// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {BrainStore, ILearner, IBrainKindOps} from "../src/BrainStore.sol";
import {TDLearner} from "../src/TDLearner.sol";
import {TrackData} from "../script/TrackData.sol";
import {imgReceive, imgSim, LEARNER_LEARN_SEL, LearnerFailed, pseudoRandom, mixSeed} from "../src/QRaceBase.sol";

/// A v2 LEARNER (pure/view, BrainStore.setLearner): instead of TD it returns a
/// diff that bumps extension word 0 of every WRITABLE car — visible proof of
/// which learner ran and which cars it touched.
contract StampLearner is ILearner {
    function learn(address store, uint256 simPtr, uint256 len) external view returns (uint256[] memory diff) {
        imgReceive(len);
        QRaceEngine.Sim memory s = imgSim(simPtr);
        diff = new uint256[](3 * s.cars.length);
        uint256 d;
        for (uint256 i; i < s.cars.length; i++) {
            if (!s.writable[i]) continue;
            uint256 id = s.cars[i].id;
            diff[d] = id;
            diff[d + 1] = uint256(3) << 248; // DIFF_EXT, key 0
            diff[d + 2] = BrainStore(store).extWord(id, 0) + 1;
            d += 3;
        }
        assembly ("memory-safe") { mstore(diff, d) }
    }
}

/// A HOSTILE learner: ignores the write gate and emits writes for every car it
/// was told about (a v1 pet, other versions' buds, a same-version bud outside
/// the race), for every car of the race, plus garbage tags / keys.
contract HostileLearner is ILearner {
    uint256[] internal targets;

    constructor(uint256[] memory t) {
        targets = t;
    }

    function learn(address, uint256 simPtr, uint256 len) external view returns (uint256[] memory diff) {
        imgReceive(len);
        QRaceEngine.Sim memory s = imgSim(simPtr);
        uint256 m = targets.length + s.cars.length;
        diff = new uint256[](m * 15);
        uint256 d;
        for (uint256 j; j < m; j++) {
            uint256 id = j < targets.length ? targets[j] : s.cars[j - targets.length].id;
            uint256[5] memory tk = [
                uint256(1) << 248 | 0x1234,            // Q row
                uint256(2) << 248 | 0,                 // NN word 0
                uint256(3) << 248 | 7,                 // ext 7
                uint256(9) << 248 | 1,                 // unknown tag
                uint256(1) << 248 | (uint256(1) << 40) // Q key out of uint32 range
            ];
            for (uint256 k; k < 5; k++) {
                diff[d] = id;
                diff[d + 1] = tk[k];
                diff[d + 2] = 0x7F7F7F7F;
                d += 3;
            }
        }
    }
}

/// Gas bomb: burns every unit of gas it is given.
contract BombLearner is ILearner {
    function learn(address, uint256, uint256) external pure returns (uint256[] memory) {
        uint256 x;
        while (true) x++;
        return new uint256[](x);
    }
}

/// Returndata bomb: returns ~1 MiB.
contract FatLearner is ILearner {
    function learn(address, uint256, uint256) external pure returns (uint256[] memory diff) {
        diff = new uint256[](32_768);
    }
}

/// A PURE codec for a registered 12-wide MLP kind (86 int16-lane words): init =
/// deterministic words from the seed; breed = copy of parent A (mutatePct 0
/// exact), with a seed flip when mutating.
contract Mlp12Ops is IBrainKindOps {
    uint256 constant WORDS = 86; // ceil((72*16 + 16 + 16*12 + 12) / 16)

    function init(address, uint256, uint8 kind, uint32 seed) external pure returns (uint256[] memory w) {
        w = new uint256[](WORDS);
        for (uint256 i; i < WORDS; i++) w[i] = uint256(keccak256(abi.encode(seed, kind, i)));
    }

    function breed(address store, uint256 a, uint256, uint256, uint8, uint32 seed, uint8 mutatePct)
        external
        view
        returns (uint256[] memory w)
    {
        (, w) = BrainStore(store).getNNBrain(a);
        if (mutatePct != 0) w[0] ^= seed;
    }
}

contract BombOps is IBrainKindOps {
    function init(address, uint256, uint8, uint32) external pure returns (uint256[] memory) {
        uint256 x;
        while (true) x++;
        return new uint256[](x);
    }

    function breed(address, uint256, uint256, uint256, uint8, uint32, uint8) external pure returns (uint256[] memory) {
        return new uint256[](0);
    }
}

/// BrainStore future-proofing (research/rules-modules.md §4a/§4b): a rules
/// version >= 2 can bring its own LEARNER and a registered brain kind its own
/// CODEC — both PERMISSIONLESS (the version's / kind's registrant), set-once,
/// codehash-pinned, PURE/VIEW (STATICCALLed, gas-capped), and applied by the
/// store only to cars bound to that version (never a v1/core brain).
contract BrainStorePlugTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    BrainStore store;
    uint256 rookie;
    address constant PLAYER = address(0xCAFE);
    address constant AUTHOR = address(0xA11CE); // a third-party rules/learner author
    address constant BAD = address(0xBAD);

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        store = engine.brainStore();
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
    }

    function _one(uint256 a) internal pure returns (uint256[] memory r) {
        r = new uint256[](1);
        r[0] = a;
    }

    function _train(uint32 seed) internal pure returns (QRaceEngine.RaceCfg memory c) {
        c.training = true;
        c.epsPct = 60;
        c.decay = true;
        c.raceEps = new uint8[](0);
        c.seed = seed;
        c.alphaPpm = 100_000;
    }

    function _tab(uint256 id) internal view returns (bytes32) {
        (uint32[] memory hs, uint32[] memory qs) = engine.getBrain(id);
        return keccak256(abi.encode(hs, qs));
    }

    function _nnHash(uint256 id) internal view returns (bytes32) {
        (uint8 k, uint256[] memory w) = engine.getNNBrain(id);
        return keccak256(abi.encode(k, w));
    }

    /// a third party registers a clone of v1's rules as a new version
    function _thirdPartyVersion() internal returns (uint16 v) {
        address m = engine.rulesModule(1);
        vm.prank(AUTHOR);
        v = engine.registerRules(m);
    }

    function _setLearner(uint16 v, address l) internal {
        vm.prank(AUTHOR);
        store.setLearner(v, l);
    }

    function test_learner_selector_matches_runner_constant() public pure {
        assertEq(uint256(uint32(ILearner.learn.selector)), LEARNER_LEARN_SEL);
    }

    /// PERMISSIONLESS registration: the rules version's author (whoever
    /// registered the module) sets its learner — no owner involved, nobody else
    /// can front-run the slot; set-once; v1 is never replaceable.
    function test_learner_registration_permissionless_set_once() public {
        uint16 v2 = _thirdPartyVersion();
        assertEq(engine.rulesAuthor(v2), AUTHOR);
        assertEq(engine.rulesAuthor(1), address(this), "v1's author = the engine deployer");
        address l = address(new StampLearner());

        vm.prank(BAD);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.NotRulesAuthor.selector, v2));
        store.setLearner(v2, l);
        // the store owner has no special power over a third party's version
        vm.expectRevert(abi.encodeWithSelector(BrainStore.NotRulesAuthor.selector, v2));
        store.setLearner(v2, l);
        // an unregistered version has no author
        vm.prank(AUTHOR);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.NotRulesAuthor.selector, uint16(99)));
        store.setLearner(99, l);
        // v1's learner is the linked BrainLearner, forever (even for its author)
        vm.expectRevert(abi.encodeWithSelector(BrainStore.LearnerSet.selector, uint16(1)));
        store.setLearner(1, l);
        vm.prank(AUTHOR);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.NoCode.selector, address(0x1234)));
        store.setLearner(v2, address(0x1234));

        _setLearner(v2, l);
        assertEq(store.learnerOf(v2), l);
        assertEq(store.learnerHash(v2), l.codehash, "codehash pinned");
        assertEq(store.learnerFor(v2), l);
        address l2 = address(new StampLearner());
        vm.prank(AUTHOR);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.LearnerSet.selector, v2));
        store.setLearner(v2, l2); // SET-ONCE: v2's learning semantics are final
        assertEq(store.learnerFor(1), address(0));
    }

    /// The registered learner runs for (and only for) its version's TRAINING
    /// races and only lands on cars bound to it; v1 and a version without a
    /// learner keep the linked BrainLearner (TD) byte-exact.
    function test_registered_learner_trains_its_version_only() public {
        uint16 v2 = _thirdPartyVersion();
        uint16 v3 = _thirdPartyVersion();
        _setLearner(v2, address(new StampLearner()));

        uint256 pet = 7; // v1
        uint256 bud2 = uint256(keccak256("plug.bud2"));
        uint256 bud3 = uint256(keccak256("plug.bud3"));
        engine.bindRules(bud2, v2);
        engine.bindRules(bud3, v3);

        engine.runRace(PLAYER, _one(pet), rookie, _train(1));
        (uint32 seen,,) = engine.brainStats(pet);
        assertGt(seen, 0, "v1 races keep the linked TD learner");
        assertEq(store.extWord(pet, 0), 0);

        engine.runRaceRules(PLAYER, _one(bud2), rookie, _train(2), v2);
        assertEq(store.extWord(bud2, 0), 1, "v2's registered learner ran");
        (seen,,) = engine.brainStats(bud2);
        assertEq(seen, 0, "and replaced the TD pass for v2");

        // mixed field under v2: the v1 pet is NOT writable
        bytes32 petBefore = _tab(pet);
        uint256[] memory ids = new uint256[](2);
        ids[0] = bud2;
        ids[1] = pet;
        engine.runRaceRules(PLAYER, ids, rookie, _train(3), v2);
        assertEq(store.extWord(bud2, 0), 2);
        assertEq(store.extWord(pet, 0), 0, "a v2 learner never touches a v1 brain");
        assertEq(_tab(pet), petBefore);

        // a non-training v2 race never calls the learner
        QRaceEngine.RaceCfg memory ev = _train(4);
        ev.training = false;
        engine.runRaceRules(PLAYER, _one(bud2), rookie, ev, v2);
        assertEq(store.extWord(bud2, 0), 2);

        // a version without a registered learner falls back to BrainLearner
        engine.runRaceRules(PLAYER, _one(bud3), rookie, _train(4), v3);
        (seen,,) = engine.brainStats(bud3);
        assertGt(seen, 0, "no learner registered -> the linked TD learner");
        assertEq(store.extWord(bud3, 0), 0);
    }

    /// SAFE BY CONSTRUCTION: a learner that ignores the write gate and emits
    /// writes for a v1 pet, another version's buds (in and out of the race), a
    /// same-version bud outside the race, plus garbage tags/keys — only the
    /// in-race v2 bud is written, and only through valid records.
    function test_hostile_learner_cannot_write_core_or_other_versions() public {
        uint16 v2 = _thirdPartyVersion();
        uint16 v3 = _thirdPartyVersion();
        uint256 pet = 7;          // v1 pet (tabular)
        uint256 nnPet = 8;        // v1 pet (NN)
        uint256 bud2 = uint256(keccak256("h.bud2"));
        uint256 away2 = uint256(keccak256("h.away2")); // v2, not in the race
        uint256 bud3 = uint256(keccak256("h.bud3"));   // v3, in the race
        uint256 away3 = uint256(keccak256("h.away3")); // v3, not in the race
        engine.bindRules(bud2, v2);
        engine.bindRules(away2, v2);
        engine.bindRules(bud3, v3);
        engine.bindRules(away3, v3);
        engine.runRace(PLAYER, _one(pet), rookie, _train(1));
        engine.setBrainKind(nnPet, 2, 5);
        engine.runRace(PLAYER, _one(nnPet), rookie, _train(2));
        engine.runRaceRules(PLAYER, _one(away2), rookie, _train(3), v2); // TD (no learner yet)
        engine.runRaceRules(PLAYER, _one(bud3), rookie, _train(4), v3);
        engine.runRaceRules(PLAYER, _one(away3), rookie, _train(5), v3);

        uint256[] memory targets = new uint256[](5);
        targets[0] = pet;
        targets[1] = nnPet;
        targets[2] = away2;
        targets[3] = away3;
        targets[4] = bud3;
        _setLearner(v2, address(new HostileLearner(targets)));

        bytes32[5] memory before =
            [_tab(pet), _nnHash(nnPet), _tab(away2), _tab(bud3), _tab(away3)];
        uint256[] memory ids = new uint256[](4);
        ids[0] = bud2;
        ids[1] = pet;
        ids[2] = nnPet;
        ids[3] = bud3;
        engine.runRaceRules(PLAYER, ids, rookie, _train(6), v2);

        assertEq(_tab(pet), before[0], "v1 tabular pet untouched");
        assertEq(_nnHash(nnPet), before[1], "v1 NN pet untouched");
        assertEq(_tab(away2), before[2], "same-version bud outside the race untouched");
        assertEq(_tab(bud3), before[3], "another version's bud (in the race) untouched");
        assertEq(_tab(away3), before[4], "another version's bud untouched");
        uint256[5] memory all = [pet, nnPet, away2, bud3, away3];
        for (uint256 i; i < 5; i++) assertEq(store.extWord(all[i], 7), 0, "no ext write outside the version");
        // the in-race v2 bud got exactly the valid records
        assertEq(store.qWord(bud2, 0x1234), (1 << 32) | 0x7F7F7F7F, "Q record applied (seen bit set)");
        assertEq(store.extWord(bud2, 7), 0x7F7F7F7F, "ext record applied");
        (uint32[] memory hs,) = engine.getBrain(bud2);
        assertEq(hs.length, 1, "out-of-range Q key and unknown tag skipped");

        // nobody but the engine (a writer) can apply a diff
        uint256[] memory d = new uint256[](3);
        d[0] = pet;
        d[1] = uint256(1) << 248 | 1;
        vm.prank(BAD);
        vm.expectRevert(BrainStore.NotWriter.selector);
        store.applyLearned(v2, _one(pet), d);
        // and even the writer cannot land a v2 diff on a v1 car
        vm.prank(address(engine));
        store.applyLearned(v2, _one(pet), d);
        assertEq(_tab(pet), before[0]);
    }

    /// A gas-bombing / returndata-bombing learner fails only its OWN version's
    /// training races (LearnerFailed); v1, other versions and its own
    /// non-training races are unaffected.
    function test_gas_bomb_learner_fails_only_its_world() public {
        uint16 v2 = _thirdPartyVersion();
        uint16 v3 = _thirdPartyVersion();
        uint16 v4 = _thirdPartyVersion();
        address bomb = address(new BombLearner());
        address fat = address(new FatLearner());
        _setLearner(v2, bomb);
        _setLearner(v4, fat);
        uint256 bud2 = uint256(keccak256("g.bud2"));
        uint256 bud3 = uint256(keccak256("g.bud3"));
        uint256 bud4 = uint256(keccak256("g.bud4"));
        engine.bindRules(bud2, v2);
        engine.bindRules(bud3, v3);
        engine.bindRules(bud4, v4);

        uint256 g = gasleft();
        vm.expectRevert(abi.encodeWithSelector(LearnerFailed.selector, bomb));
        engine.runRaceRules(PLAYER, _one(bud2), rookie, _train(1), v2);
        g -= gasleft();
        assertLt(g, 45_000_000, "bounded by the learner gas cap");
        vm.expectRevert(abi.encodeWithSelector(LearnerFailed.selector, fat));
        engine.runRaceRules(PLAYER, _one(bud4), rookie, _train(1), v4);

        QRaceEngine.RaceCfg memory ev = _train(2);
        ev.training = false;
        engine.runRaceRules(PLAYER, _one(bud2), rookie, ev, v2); // eval races still run
        engine.runRace(PLAYER, _one(7), rookie, _train(3));      // v1 trains
        engine.runRaceRules(PLAYER, _one(bud3), rookie, _train(4), v3); // v3 trains
        (uint32 s1,,) = engine.brainStats(7);
        (uint32 s3,,) = engine.brainStats(bud3);
        assertGt(s1, 0);
        assertGt(s3, 0);
    }

    /// v1's learning rule on the PERMISSIONLESS path: TDLearner (BrainLearner
    /// re-expressed as a view learner returning a diff), registered for a clone
    /// of v1 in a second engine, trains the SAME car id (a race's exploration
    /// is seeded per car id) BYTE-IDENTICALLY to the linked BrainLearner on the
    /// same races — tabular and NN (kind 2), solo and in a 2-car field. Logs
    /// the gas of both paths per training race (research/rules-modules.md §4b).
    function test_td_learner_parity_and_gas() public {
        QRaceEngine e2 = new QRaceEngine(tm);
        e2.setGame(address(this));
        vm.prank(AUTHOR);
        uint16 v2 = e2.registerRules(e2.rulesModule(1));
        address tdl = address(new TDLearner());
        vm.prank(AUTHOR);
        e2.brainStore().setLearner(v2, tdl);

        uint256[] memory ids = new uint256[](2);
        ids[0] = 1001; // tabular
        ids[1] = 1002; // tabular (2-car field)
        uint256 nn = 2001;
        for (uint256 i; i < 2; i++) e2.bindRules(ids[i], v2);
        e2.bindRules(nn, v2);
        engine.setBrainKind(nn, 2, 77);
        e2.setBrainKind(nn, 2, 77);

        // e3: the same v2 clone WITHOUT a learner (in-place BrainLearner
        // fallback) — isolates the learner path from the v>=2 module overhead
        QRaceEngine e3 = new QRaceEngine(tm);
        e3.setGame(address(this));
        e3.bindRules(ids[0], e3.registerRules(e3.rulesModule(1)));

        uint256 gIn;
        uint256 gSt;
        uint256 gV2;
        uint256 races = 12;
        for (uint32 r; r < races; r++) {
            uint256 g = gasleft();
            engine.runRace(PLAYER, _one(ids[0]), rookie, _train(100 + r));
            gIn += g - gasleft();
            g = gasleft();
            e2.runRaceRules(PLAYER, _one(ids[0]), rookie, _train(100 + r), v2);
            gSt += g - gasleft();
            g = gasleft();
            e3.runRaceRules(PLAYER, _one(ids[0]), rookie, _train(100 + r), 2);
            gV2 += g - gasleft();
            _sameTab(e2, ids[0]);
        }
        console2.log("tabular solo: in-place gas/race", gIn / races);
        console2.log("tabular solo: static   gas/race", gSt / races);
        console2.log("tabular solo: v2 in-place fallback gas/race", gV2 / races);

        gIn = 0;
        gSt = 0;
        races = 6;
        for (uint32 r; r < races; r++) {
            uint256 g = gasleft();
            engine.runRace(PLAYER, ids, rookie, _train(300 + r));
            gIn += g - gasleft();
            g = gasleft();
            e2.runRaceRules(PLAYER, ids, rookie, _train(300 + r), v2);
            gSt += g - gasleft();
            _sameTab(e2, ids[0]);
            _sameTab(e2, ids[1]);
        }
        console2.log("tabular 2-car: in-place gas/race", gIn / races);
        console2.log("tabular 2-car: static   gas/race", gSt / races);

        gIn = 0;
        gSt = 0;
        for (uint32 r; r < races; r++) {
            uint256 g = gasleft();
            engine.runRace(PLAYER, _one(nn), rookie, _train(200 + r));
            gIn += g - gasleft();
            g = gasleft();
            e2.runRaceRules(PLAYER, _one(nn), rookie, _train(200 + r), v2);
            gSt += g - gasleft();
            (uint8 k1, uint256[] memory w1) = engine.getNNBrain(nn);
            (uint8 k2, uint256[] memory w2) = e2.getNNBrain(nn);
            assertEq(k1, k2);
            assertEq(keccak256(abi.encode(w1)), keccak256(abi.encode(w2)), "static TD == in-place TD (NN kind 2)");
        }
        console2.log("NN kind 2: in-place gas/race", gIn / races);
        console2.log("NN kind 2: static   gas/race", gSt / races);
    }

    function _sameTab(QRaceEngine e2, uint256 id) internal view {
        (uint32[] memory h1, uint32[] memory q1) = engine.getBrain(id);
        (uint32[] memory h2, uint32[] memory q2) = e2.getBrain(id);
        assertGt(h1.length, 0);
        assertEq(keccak256(abi.encode(h1, q1)), keccak256(abi.encode(h2, q2)), "static TD == in-place TD (tabular)");
    }

    /// A NEW brain kind (a 12-wide head, kind 5) — registered PERMISSIONLESSLY
    /// with a PURE codec — is first-class on buds of a version >= 2: set /
    /// reset / bud (setBrainKind + breedBrains, i.e. CampaignLib.bud) / exact
    /// clone / weight import all work. It can never be put on a v1/core brain.
    function test_kind_ops_make_a_new_kind_first_class() public {
        uint16 v2 = _thirdPartyVersion();
        vm.prank(AUTHOR);
        store.registerKind(5, 12);
        assertEq(store.kindAuthor(5), AUTHOR);
        uint256 a = uint256(keccak256("k.a"));
        uint256 child = uint256(keccak256("k.child"));
        engine.bindRules(a, v2);
        engine.bindRules(child, v2);
        vm.expectRevert(bytes("kind"));
        engine.setBrainKind(a, 5, 1); // no codec yet
        address ops = address(new Mlp12Ops());
        vm.prank(BAD);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.NotKindAuthor.selector, uint8(5)));
        store.setKindOps(5, ops);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.NotKindAuthor.selector, uint8(5)));
        store.setKindOps(5, ops); // the store owner has no special power either
        vm.prank(AUTHOR);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.KindOpsSet.selector, uint8(6)));
        store.setKindOps(6, ops); // unregistered kind
        vm.prank(AUTHOR);
        store.setKindOps(5, ops);
        assertEq(store.kindOpsHash(5), ops.codehash);
        vm.prank(AUTHOR);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.KindOpsSet.selector, uint8(5)));
        store.setKindOps(5, ops);

        // never on a core (v1) brain
        vm.expectRevert(abi.encodeWithSelector(BrainStore.CoreBrain.selector, uint256(100)));
        engine.setBrainKind(100, 5, 1);

        engine.setBrainKind(a, 5, 42);
        (uint8 k, uint256[] memory wa) = engine.getNNBrain(a);
        assertEq(k, 5);
        assertEq(wa.length, 86);
        assertEq(wa[3], uint256(keccak256(abi.encode(uint32(42), uint8(5), uint256(3)))));

        // bud = setBrainKind(child, kind) + breedBrains (the CampaignLib.bud path)
        engine.setBrainKind(child, 5, 9);
        engine.breedBrains(a, a, child, 9, 0, 100);
        (, uint256[] memory wc) = engine.getNNBrain(child);
        assertEq(keccak256(abi.encode(wc)), keccak256(abi.encode(wa)), "mutatePct 0 = exact clone");
        engine.breedBrains(a, a, child, 9, 15, 100);
        (, wc) = engine.getNNBrain(child);
        assertTrue(wc[0] != wa[0], "mutation goes through the codec");

        // reset = deterministic re-init from the stored seed
        uint256[] memory imported = new uint256[](86);
        imported[0] = 1;
        engine.setNNBrainWeights(a, imported);
        (, uint256[] memory wi) = engine.getNNBrain(a);
        assertEq(wi[0], 1);
        vm.expectRevert(bytes("len"));
        engine.setNNBrainWeights(a, new uint256[](84));
        engine.resetBrain(a);
        (, uint256[] memory wr) = engine.getNNBrain(a);
        assertEq(keccak256(abi.encode(wr)), keccak256(abi.encode(wa)), "reset re-inits from the seed");
    }

    /// Kind registration is permissionless and set-once per id; a hostile
    /// (gas-bombing) codec only fails its own kind's operations.
    function test_kind_registration_permissionless_and_bomb_codec() public {
        uint16 v2 = _thirdPartyVersion();
        vm.prank(BAD);
        store.registerKind(6, 13);
        assertEq(store.kindAuthor(6), BAD);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.KindTaken.selector, uint8(6)));
        store.registerKind(6, 14);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.KindTaken.selector, uint8(4)));
        store.registerKind(4, 14);
        address bomb = address(new BombOps());
        vm.prank(BAD);
        store.setKindOps(6, bomb);
        uint256 x = uint256(keccak256("k.x"));
        engine.bindRules(x, v2);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.KindOpsFailed.selector, uint8(6)));
        engine.setBrainKind(x, 6, 1);
        engine.setBrainKind(x, 2, 1); // the car itself is fine
        assertEq(engine.brainKind(x), 2);
    }

    // ================================ duel brains are inherited (2026-09-28)
    function _rows(uint256 id) internal view returns (uint256[13] memory r) {
        (uint256 rps, uint256[3] memory blot) = store.duelBrain(id);
        for (uint256 s; s < 4; s++) r[s] = (rps >> (s * 24)) & 0xFFFFFF;
        for (uint256 s; s < 9; s++) r[4 + s] = (blot[s / 3] >> ((s % 3) * 64)) & type(uint64).max;
    }

    /// The duel-row source/keep rolls of BrainStore._inheritDuel (the spec,
    /// restated so the test pins the exact rule): coin 0xD0E1 picks A/B, keep
    /// 0xD0E3 drops a row (-> blank) with p = 1 - inheritPct/100.
    function _duelSrcA(uint32 seed, uint8 r) internal pure returns (bool) {
        return pseudoRandom(mixSeed(seed ^ 0xD0E1, r), 2) == 0;
    }

    function _duelKeep(uint32 seed, uint8 r, uint8 inh) internal pure returns (bool) {
        return inh >= 100 || pseudoRandom(mixSeed(seed ^ 0xD0E3, r), 100) < inh;
    }

    /// Owner ruling 2026-09-28 "buds and clones copy DUEL brains too" +
    /// 2026-09-29 "duel inheritance also drops rows for young brains":
    /// an exact clone (inheritPct 100, mutatePct 0) copies both duel brains
    /// byte-exact (tabular AND NN, overwriting the child's old duel brain); a
    /// two-parent bud takes each KEPT duel row whole from A or B (seeded coin;
    /// both parents contribute) and a DROPPED row (p = 1 - inheritPct/100,
    /// the movement brain's young-brain discount) is BLANK — for NN kinds too;
    /// with mutation every kept row is its source row with at most one action
    /// moved by <= 10. The win/loss/draw record is not inherited.
    function test_breed_inherits_duel_brains() public {
        uint256 pa = 31;
        uint256 pb = 32;
        for (uint32 i; i < 30; i++) {
            engine.duelOnce(pa, 99, 100 + i, uint8(i % 2), true, 2, 0, 0, 0, 0);
            engine.duelOnce(pb, 99, 900 + i, uint8(i % 2), true, 2, 0, 0, 0, 0);
        }
        uint256[13] memory ra = _rows(pa);
        uint256[13] memory rb = _rows(pb);
        // exact clone (tabular), onto a child that already had a duel brain
        engine.duelOnce(40, 99, 5, 1, true, 2, 0, 0, 0, 0);
        engine.breedBrains(pa, pa, 40, 7, 0, 100);
        assertEq(keccak256(abi.encode(_rows(40))), keccak256(abi.encode(ra)), "exact clone == source (old brain overwritten)");
        // exact clone of an NN car copies the duel brain too
        engine.setBrainKind(pa + 100, 2, 3);
        engine.setBrainKind(41, 2, 3);
        for (uint32 i; i < 10; i++) engine.duelOnce(pa + 100, 99, 50 + i, 1, true, 2, 0, 0, 0, 0);
        engine.breedBrains(pa + 100, pa + 100, 41, 9, 0, 100);
        assertEq(keccak256(abi.encode(_rows(41))), keccak256(abi.encode(_rows(pa + 100))), "NN exact clone copies duel");
        // two-parent YOUNG bud (inheritPct 40), no mutation: every kept row
        // whole from its coin parent, every dropped row blank; both happen
        uint32 sd = 0xC0FFEE;
        engine.breedBrains(pa, pb, 42, sd, 0, 40);
        uint256[13] memory rc = _rows(42);
        uint256 fromA;
        uint256 fromB;
        uint256 dropped;
        for (uint8 r; r < 13; r++) {
            if (!_duelKeep(sd, r, 40)) {
                assertEq(rc[r], 0, "dropped row is blank");
                dropped++;
                continue;
            }
            assertEq(rc[r], _duelSrcA(sd, r) ? ra[r] : rb[r], "kept row == its coin parent's row");
            if (rc[r] == ra[r] && ra[r] != rb[r]) fromA++;
            if (rc[r] == rb[r] && ra[r] != rb[r]) fromB++;
        }
        assertGt(fromA, 0, "A contributes");
        assertGt(fromB, 0, "B contributes");
        assertGt(dropped, 0, "young bud drops rows");
        assertLt(dropped, 13, "young bud keeps rows");
        // a drop OVERWRITES: re-breeding onto 40 (a full clone) blanks its dropped rows
        engine.breedBrains(pa, pb, 40, sd, 0, 40);
        assertEq(keccak256(abi.encode(_rows(40))), keccak256(abi.encode(rc)), "drop resets an old row to blank");
        (,, uint32 wins, uint32 losses, uint32 draws) = _rec(42);
        (,, uint32 wa,,) = _rec(pa);
        assertGt(wa, 0);
        assertEq(uint256(wins) + losses + draws, 0, "the duel RECORD is not inherited");
        // NN young bud (kind 2, the Breeding.INHERIT_PCT 40 path): the SAME
        // duel-row drop applies even though the NN movement brain ignores it
        engine.setBrainKind(pb + 100, 2, 4);
        engine.setBrainKind(44, 2, 5);
        for (uint32 i; i < 30; i++) engine.duelOnce(pb + 100, 99, 70 + i, uint8(i % 2), true, 2, 0, 0, 0, 0);
        engine.breedBrains(pa + 100, pb + 100, 44, sd, 15, 40);
        uint256[13] memory rn = _rows(44);
        for (uint8 r; r < 13; r++) {
            if (!_duelKeep(sd, r, 40)) assertEq(rn[r], 0, "NN young bud: dropped duel row blank");
        }
        // mutation 100%, full inheritance: each row = its coin row with ONE action nudged <= 10
        engine.breedBrains(pa, pb, 43, sd, 100, 100);
        uint256[13] memory rm = _rows(43);
        for (uint8 r; r < 13; r++) {
            uint256 src = _duelSrcA(sd, r) ? ra[r] : rb[r];
            uint256 diffBytes;
            for (uint256 k; k < (r < 4 ? 3 : 8); k++) {
                int256 x = int8(uint8(rm[r] >> (k * 8)));
                int256 y = int8(uint8(src >> (k * 8)));
                if (x != y) {
                    diffBytes++;
                    assertLe(x > y ? x - y : y - x, 10, "nudge <= 10");
                }
            }
            assertLe(diffBytes, 1, "one action per row");
        }
    }

    function _rec(uint256 id) internal view returns (uint256, uint256, uint32, uint32, uint32) {
        (, uint32 w, uint32 l, uint32 d) = store.getRpsBrain(id);
        return (0, 0, w, l, d);
    }
}
