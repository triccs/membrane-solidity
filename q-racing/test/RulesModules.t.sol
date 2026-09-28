// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {BrainStore} from "../src/BrainStore.sol";
import {QRaceRunner} from "../src/QRaceRunner.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";
import {imgReceive, imgSim, imgReturn, SCRIPTED_KIND} from "../src/QRaceBase.sol";

/// A hostile rules module that burns all the gas it is given.
contract GasBurnerRules {
    function loop(uint256, uint256, uint256) external view {
        uint256 x;
        while (gasleft() > 0) x++;
    }
}

/// A hostile rules module that tries to redirect the engine's brain writes to
/// another car id by editing the returned race image.
contract IdTamperRules {
    function loop(uint256, uint256 simPtr, uint256 len) external pure {
        imgReceive(len);
        QRaceEngine.Sim memory s = imgSim(simPtr);
        s.cars[0].id = 0xBEEF;
        imgReturn(len);
    }
}

/// Rules-module architecture (research/rules-modules.md): the permissionless
/// append-only registry, the per-car rules binding + write gate, the gas cap,
/// the image-tamper guard, the data-described head PROMOTE, and the SCRIPTED
/// brain kind (the first brain mod).
contract RulesModulesTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    BrainStore store;
    uint256 rookie;

    address constant PLAYER = address(0xCAFE);

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        store = engine.brainStore();
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
    }

    // ------------------------------------------------------------ helpers
    function _one(uint256 a) internal pure returns (uint256[] memory r) {
        r = new uint256[](1);
        r[0] = a;
    }

    function _two(uint256 a, uint256 b) internal pure returns (uint256[] memory r) {
        r = new uint256[](2);
        r[0] = a;
        r[1] = b;
    }

    function _train(uint32 seed) internal pure returns (QRaceEngine.RaceCfg memory c) {
        c.training = true;
        c.epsPct = 60;
        c.decay = true;
        c.raceEps = new uint8[](0);
        c.seed = seed;
        c.alphaPpm = 100_000;
    }

    function _brainHash(uint256 id) internal view returns (bytes32) {
        (uint32[] memory hs, uint32[] memory qs) = engine.getBrain(id);
        (int8[3][4] memory rt, uint32 w, uint32 l, uint32 d) = engine.getRpsBrain(id);
        (int8[8][9] memory bt,,,) = engine.getBlotBrain(id);
        (uint8 kind, uint256[] memory words) = engine.getNNBrain(id);
        return keccak256(abi.encode(hs, qs, rt, w, l, d, bt, kind, words));
    }

    function ch(bytes1 c) internal pure returns (uint8 v) {
        if (c == "#") v = 0x11; else if (c == ".") v = 0x10;
        else if (c == "S") v = 0x18; else if (c == "F") v = 0x14;
        else if (c == "C") v = 0xF0;
        else v = 0x00;
    }

    function _track3(string[6] memory rows) internal returns (uint256) {
        bytes memory t = new bytes(18);
        for (uint256 y; y < 6; y++) {
            bytes memory b = bytes(rows[y]);
            for (uint256 x; x < 3; x++) t[y * 3 + x] = bytes1(ch(b[x]));
        }
        return tm.addTrack(3, 6, t);
    }

    // ============================================================ registry
    function test_v1_is_registered_and_registry_is_permissionless() public {
        assertEq(engine.rulesCount(), 1);
        address v1 = engine.rulesModule(1);
        assertGt(v1.code.length, 0);
        // anyone can register; versions are append-only
        vm.prank(address(0xABCD));
        uint16 v2 = engine.registerRules(v1);
        assertEq(v2, 2);
        assertEq(engine.rulesModule(2), v1);
        assertEq(engine.rulesAuthor(2), address(0xABCD), "the registrant owns the version's learner slot");
        vm.expectRevert(abi.encodeWithSelector(QRaceEngine.NoCode.selector, address(0x1234)));
        engine.registerRules(address(0x1234));
        vm.expectRevert(abi.encodeWithSelector(QRaceEngine.UnknownRules.selector, uint16(3)));
        engine.runRaceRules(PLAYER, _one(1), rookie, _train(1), 3);
    }

    // ===================================================== binding + write gate
    /// THE INVARIANT: a rules version other than the one a car is bound to
    /// never writes that car's brain — and only a fresh car can be bound.
    function test_other_version_never_writes_a_v1_pet() public {
        uint16 v2 = engine.registerRules(engine.rulesModule(1)); // same rules, new version
        uint256 pet = 777;
        for (uint32 s; s < 3; s++) engine.runRace(PLAYER, _one(pet), rookie, _train(s)); // v1 learns
        (uint32 seen,,) = engine.brainStats(pet);
        assertGt(seen, 0, "v1 must train the pet");
        bytes32 before = _brainHash(pet);
        // v2 races (training, duel-capable 2-car) leave the v1 pet untouched
        for (uint32 s; s < 3; s++) {
            engine.runRaceRules(PLAYER, _one(pet), rookie, _train(100 + s), v2);
            engine.runRaceRules(PLAYER, _two(pet, 778), rookie, _train(200 + s), v2);
        }
        assertEq(_brainHash(pet), before, "v2 wrote a v1-bound brain");
        assertEq(_brainHash(778), _brainHash(type(uint256).max), "unbound car 778 is v1: v2 must not write it");

        // a FRESH bud bound to v2 trains under v2 ...
        uint256 bud = uint256(keccak256("RulesModulesTest.bud"));
        engine.bindRules(bud, v2);
        assertEq(engine.carRules(bud), v2);
        for (uint32 s; s < 3; s++) engine.runRaceRules(PLAYER, _one(bud), rookie, _train(300 + s), v2);
        (uint32 budSeen,,) = engine.brainStats(bud);
        assertGt(budSeen, 0, "v2 must train its own bud");
        // ... and is never written by v1
        bytes32 budBefore = _brainHash(bud);
        engine.runRace(PLAYER, _two(bud, pet), rookie, _train(400));
        assertEq(_brainHash(bud), budBefore, "v1 wrote a v2-bound brain");
    }

    function test_bind_rules_guards() public {
        uint16 v2 = engine.registerRules(engine.rulesModule(1));
        // only callers
        vm.prank(address(0xBAD));
        vm.expectRevert(QRaceEngine.NotAuthorized.selector);
        engine.bindRules(5, v2);
        // unknown version
        vm.expectRevert(abi.encodeWithSelector(QRaceEngine.UnknownRules.selector, uint16(9)));
        engine.bindRules(5, 9);
        // a car with any brain state cannot be (re)bound
        engine.runRace(PLAYER, _one(6), rookie, _train(1));
        vm.expectRevert(abi.encodeWithSelector(QRaceEngine.BrainNotFresh.selector, uint256(6)));
        engine.bindRules(6, v2);
        // once per car
        engine.bindRules(5, v2);
        vm.expectRevert(abi.encodeWithSelector(QRaceEngine.AlreadyBound.selector, uint256(5), v2));
        engine.bindRules(5, v2);
    }

    // =============================================== hostile-module containment
    function test_gas_cap_fails_only_the_hostile_version() public {
        uint16 bad = engine.registerRules(address(new GasBurnerRules()));
        vm.expectRevert();
        engine.runRaceRules{gas: 60_000_000}(PLAYER, _one(9), rookie, _train(1), bad);
        // v1 races are unaffected
        engine.runRace(PLAYER, _one(9), rookie, _train(1));
    }

    function test_image_tamper_cannot_redirect_writes() public {
        uint16 bad = engine.registerRules(address(new IdTamperRules()));
        vm.expectRevert(QRaceRunner.RulesTampered.selector);
        engine.runRaceRules(PLAYER, _one(9), rookie, _train(1), bad);
    }

    // ================================================== extensible action heads
    function test_generic_promote_matches_promote_and_extends() public {
        engine.setBrainKind(10, 2, 42);
        engine.promoteBrain(10, 11, 7);  // legacy 2 -> 3
        engine.promoteHeads(10, 12, 3, 7); // generic 2 -> 3
        (, uint256[] memory a) = engine.getNNBrain(11);
        (, uint256[] memory b) = engine.getNNBrain(12);
        assertEq(keccak256(abi.encode(a)), keccak256(abi.encode(b)), "generic promote 2->3 != promoteBrain");
        engine.promoteToDodge(11, 13, 7);  // legacy 3 -> 4
        engine.promoteHeads(12, 14, 4, 7); // generic 3 -> 4
        (, uint256[] memory c) = engine.getNNBrain(13);
        (, uint256[] memory d) = engine.getNNBrain(14);
        assertEq(keccak256(abi.encode(c)), keccak256(abi.encode(d)), "generic promote 3->4 != promoteToDodge");

        // a new head width registered as DATA; a kind-3 brain grows into it
        store.registerKind(5, 12);
        engine.promoteHeads(11, 15, 5, 7);
        assertEq(engine.brainKind(15), 5);
        (, uint256[] memory e) = engine.getNNBrain(15);
        assertEq(e.length, uint256(86)); // ceil((72*16 + 16 + 16*12 + 12) / 16) = ceil(1372/16)
        for (uint256 i; i < 72; i++) assertEq(e[i], a[i], "trunk W1 must be copied verbatim");
        // W2: old columns kept, new ones zero
        for (uint256 j; j < 16; j++) {
            for (uint256 k; k < 12; k++) {
                int256 got = _lane(e, 1168 + j * 12 + k);
                int256 want = k < 9 ? _lane(a, 1168 + j * 9 + k) : int256(0);
                assertEq(got, want, "head column");
            }
        }
        // registered widths are immutable
        vm.expectRevert(abi.encodeWithSelector(BrainStore.KindTaken.selector, uint8(5)));
        store.registerKind(5, 13);
        // registration is PERMISSIONLESS (owner ruling 2026-09-28): anyone may
        // claim a free kind id and becomes its registrant (codec setter)
        vm.prank(address(0xBAD));
        store.registerKind(6, 13);
        assertEq(store.kindAuthor(6), address(0xBAD));
    }

    function _lane(uint256[] memory w, uint256 idx) internal pure returns (int256) {
        return int256(int16(uint16(w[idx / 16] >> ((idx % 16) * 16))));
    }

    // ===================================================== SCRIPTED brain kind
    uint256 constant GHOST = uint256(keccak256("IG.ghost.test"));

    function _corridor() internal returns (uint256) {
        // 1-wide vertical corridor: starts (1,1),(1,2), finish (1,4)
        return _track3(["###", "#S#", "#S#", "#.#", "#F#", "###"]);
    }

    function _script(uint8 a, uint256 n) internal pure returns (bytes memory s) {
        s = new bytes(n);
        for (uint256 i; i < n; i++) s[i] = bytes1(a);
    }

    function test_scripted_register_and_validate() public {
        uint256 trk = _corridor();
        QRaceEngine.RaceCfg memory cfg;
        (bool legal, bool fin, uint16 ticks, uint16 bad) = engine.validateScript(trk, _script(1, 4), cfg);
        assertTrue(legal, "all-down is legal");
        assertTrue(fin, "reaches the finish");
        assertGt(ticks, 0);
        assertEq(bad, 0);
        // fire with no crate in cone is outside the legal set (tick 1)
        bytes memory s = _script(1, 4);
        s[0] = bytes1(uint8(5));
        (legal,,, bad) = engine.validateScript(trk, s, cfg);
        assertFalse(legal);
        assertEq(bad, 1);
        // longer than the tick budget is not legal
        cfg.maxTicks = 3;
        (legal,,,) = engine.validateScript(trk, _script(1, 4), cfg);
        assertFalse(legal);

        engine.registerScriptedCar(GHOST, _script(1, 4));
        assertEq(engine.brainKind(GHOST), SCRIPTED_KIND);
        assertEq(engine.scriptOf(GHOST), _script(1, 4));
        // immutable / guarded
        vm.expectRevert(abi.encodeWithSelector(BrainStore.ScriptedCar.selector, GHOST));
        engine.registerScriptedCar(GHOST, _script(0, 2));
        vm.expectRevert(BrainStore.BadScript.selector);
        engine.registerScriptedCar(GHOST + 1, _script(10, 2));
        vm.expectRevert(BrainStore.BadScript.selector);
        engine.registerScriptedCar(GHOST + 1, _script(1, 101));
        vm.prank(address(0xBAD));
        vm.expectRevert(QRaceEngine.NotAuthorized.selector);
        engine.registerScriptedCar(GHOST + 2, _script(1, 2));
    }

    function test_scripted_car_refuses_brain_ops() public {
        engine.registerScriptedCar(GHOST, _script(1, 4));
        vm.expectRevert(abi.encodeWithSelector(BrainStore.ScriptedCar.selector, GHOST));
        engine.setBrainKind(GHOST, 2, 1);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.ScriptedCar.selector, GHOST));
        engine.breedBrains(GHOST, GHOST, 99, 1, 0, 100);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.ScriptedCar.selector, GHOST));
        engine.breedBrains(1, 2, GHOST, 1, 0, 100);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.ScriptedCar.selector, GHOST));
        engine.resetBrain(GHOST);
        uint16 v2 = engine.registerRules(engine.rulesModule(1));
        vm.expectRevert(abi.encodeWithSelector(QRaceEngine.BrainNotFresh.selector, GHOST));
        engine.bindRules(GHOST, v2);
        // a bound car cannot become scripted
        engine.bindRules(4242, v2);
        vm.expectRevert(abi.encodeWithSelector(QRaceEngine.AlreadyBound.selector, uint256(4242), v2));
        engine.registerScriptedCar(4242, _script(1, 2));
    }

    /// A scripted car races a learned bud under the normal rules: it plays its
    /// script tick for tick (visible in the replay's lastAction nibble), it
    /// contends/duels like any car, and its brain data never changes — even in
    /// training races.
    function test_scripted_vs_learned_race() public {
        uint256 trk = _corridor();
        bytes memory script = _script(1, 6); // push DOWN every tick
        engine.registerScriptedCar(GHOST, script);
        bytes32 ghostBefore = keccak256(abi.encode(_brainHash(GHOST), engine.scriptOf(GHOST), engine.brainKind(GHOST)));
        uint256 bud = 5150;
        bool sawDuel;
        for (uint32 seed = 1; seed < 40; seed++) {
            QRaceEngine.RaceCfg memory cfg = _train(seed);
            cfg.maxTicks = 12;
            vm.recordLogs();
            engine.runRace(PLAYER, _two(bud, GHOST), trk, cfg);
            (uint16 ticks, uint8 numCars, bytes memory pbp, bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            assertEq(numCars, 2);
            // replay consistency: every turn the ghost took played script[t]
            for (uint256 t; t < ticks && t < script.length; t++) {
                uint8 prevFlags = uint8(pbp[(t * 2 + 1) * 3 + 2]);
                if (prevFlags & 1 != 0) break; // ghost already finished
                uint8 flags = uint8(pbp[((t + 1) * 2 + 1) * 3 + 2]);
                assertEq(flags >> 4, uint8(script[t]), "ghost action != script");
            }
            // any contention involving the ghost (car index 1)?
            for (uint256 e; e + 3 <= rps.length; e += 3) {
                if ((uint8(rps[e + 1]) & 0x7F) == 1 || (uint8(rps[e + 2]) & 0x7F) == 1) sawDuel = true;
            }
        }
        assertTrue(sawDuel, "the scripted car must contend with the learned car");
        assertEq(
            keccak256(abi.encode(_brainHash(GHOST), engine.scriptOf(GHOST), engine.brainKind(GHOST))),
            ghostBefore,
            "scripted car data changed"
        );
        (uint32 seen,,) = engine.brainStats(bud);
        assertGt(seen, 0, "the learned bud still trains beside the ghost");
    }

    /// The optional DUEL stream (script bytes after 0xFF) is honoured round by
    /// round: a pusher scripted to throw PAPER always beats a blocker scripted
    /// to throw ROCK (RPS single throw), and swapping the streams flips every
    /// contention — the authored choice, not the seed, decides.
    function test_scripted_duel_stream() public {
        uint256 trk = _corridor();
        bytes memory push = _script(1, 8);  // DOWN every tick (into the blocker)
        bytes memory block_ = _script(3, 8); // RIGHT into the wall: holds its cell
        uint256 pusherRock = uint256(keccak256("push.rock"));
        uint256 blockerPaper = uint256(keccak256("block.paper"));
        uint256 pusherPaper = uint256(keccak256("push.paper"));
        uint256 blockerRock = uint256(keccak256("block.rock"));
        engine.registerScriptedCar(pusherRock, bytes.concat(push, hex"ff", _script(0, 20)));
        engine.registerScriptedCar(blockerPaper, bytes.concat(block_, hex"ff", _script(1, 20)));
        engine.registerScriptedCar(pusherPaper, bytes.concat(push, hex"ff", _script(1, 20)));
        engine.registerScriptedCar(blockerRock, bytes.concat(block_, hex"ff", _script(0, 20)));
        uint256 duelsA = _duelWins(trk, pusherRock, blockerPaper, 1); // blocker (idx 1) must win all
        uint256 duelsB = _duelWins(trk, pusherPaper, blockerRock, 0); // pusher (idx 0) must win all
        assertGt(duelsA, 0, "no contention seen");
        assertGt(duelsB, 0, "no contention seen");
    }

    /// races cars (p, b) over seeds; asserts every contention was won by entrant
    /// `winner`; returns how many contentions were seen
    function _duelWins(uint256 trk, uint256 p, uint256 b, uint8 winner) internal returns (uint256 seen) {
        for (uint32 seed = 1; seed < 12; seed++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.seed = seed;
            cfg.maxTicks = 8;
            vm.recordLogs();
            engine.runRace(PLAYER, _two(p, b), trk, cfg);
            (,,, bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            for (uint256 e; e + 3 <= rps.length; e += 3) {
                assertEq(uint8(rps[e + 1]), winner, "authored duel choice ignored");
                seen++;
            }
        }
    }
}
