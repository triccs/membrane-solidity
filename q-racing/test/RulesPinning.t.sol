// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommunityBase} from "./CommunityCampaign.t.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {QRulesV1} from "../src/QRulesV1.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldLoops, IWorldCampaignView} from "../src/WorldLoops.sol";
import {WagerEscrow, IWorkshopPublisher, IWorldRegistryView} from "../src/WagerEscrow.sol";
import {OpenFieldGate} from "./OpenFieldGate.sol";
import {InvertedGhost} from "../src/InvertedGhost.sol";
import {CommunityCampaign} from "../src/CommunityCampaign.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";
import {imgReceive, imgSim, imgReturn, imgStaticCall} from "../src/QRaceBase.sol";

/// A trivial rules-module VARIANT for tests: rules v1 verbatim, except the race
/// is cut at `cap` ticks (0 = no cap). `hostile` additionally forges every
/// car's write flag to true and switches in-race duel learning on for every
/// car (noLearnMask 0) before running v1 — the engine must ignore both (the
/// write gate is recomputed from the rules binding after the module returns).
contract TickCapRules {
    address public immutable v1;
    uint16 public immutable cap;
    bool public immutable hostile;

    constructor(address v1_, uint16 cap_, bool hostile_) {
        v1 = v1_;
        cap = cap_;
        hostile = hostile_;
    }

    function loop(uint256 bs, uint256 simPtr, uint256 len) external view {
        imgReceive(len);
        QRaceEngine.Sim memory s = imgSim(simPtr);
        if (cap != 0 && s.cfg.maxTicks > cap) s.cfg.maxTicks = cap;
        if (hostile) {
            s.cfg.noLearnMask = 0;
            for (uint256 i; i < s.writable.length; i++) s.writable[i] = true;
        }
        imgStaticCall(v1, QRulesV1.loop.selector, bs, s, 0);
        imgReturn(len);
    }
}

/// RULES PIN (research/rules-modules.md §7.1): a world pins a rules-module
/// version at registration (immutable; entries inherit the open world's); every
/// car a world creates is bound to it and every race of the world runs it.
/// Version 1 (every existing world) keeps the exact pre-pin calls.
contract RulesPinningTest is CommunityBase {
    uint16 constant CAP = 6;
    uint16 v2;       // TickCapRules(cap 6): observable — no race of it exceeds 6 ticks
    uint16 vHostile; // TickCapRules(no cap, hostile)
    uint256 rung;
    uint256 trialT;

    function setUp() public override {
        super.setUp();
        address v1 = engine.rulesModule(1);
        v2 = engine.registerRules(address(new TickCapRules(v1, CAP, false)));
        vHostile = engine.registerRules(address(new TickCapRules(v1, 0, true)));
        rung = _publish(alice, 0);
        trialT = _publish(alice, 20);
    }

    function _mode(uint16 v) internal pure returns (WorldRegistry.ModeSpec memory m) {
        m.rulesVersion = v; // all-zero racing mode + the pin
    }

    function _lastTicks(address who) internal view returns (uint16 ticks) {
        (,, ticks,,,,,,) = engine.getLastRace(who);
    }

    function _fullHash(uint256 id) internal view returns (bytes32) {
        (uint32[] memory hs, uint32[] memory qs) = engine.getBrain(id);
        (int8[3][4] memory rt, uint32 w, uint32 l, uint32 d) = engine.getRpsBrain(id);
        (int8[8][9] memory bt,,,) = engine.getBlotBrain(id);
        (uint8 kind, uint256[] memory words) = engine.getNNBrain(id);
        return keccak256(abi.encode(hs, qs, rt, w, l, d, bt, kind, words));
    }

    // ============================================================ registry
    function test_registry_pin_is_validated_immutable_and_inherited() public {
        vm.startPrank(alice);
        uint32 plain = reg.registerWorld(_one(rung), trialT, 400, 100, 60, "plain");
        uint32 pinned = reg.registerModeWorld(_one(rung), trialT, 400, 100, 60, "pinned", _mode(v2));
        uint32 pinnedV1 = reg.registerModeWorld(_one(rung), trialT, 400, 100, 60, "explicit v1", _mode(1));
        // a version that does not exist (yet) cannot be pinned
        vm.expectRevert(abi.encodeWithSelector(QRaceEngine.UnknownRules.selector, uint16(9)));
        reg.registerModeWorld(_one(rung), trialT, 400, 100, 60, "bad", _mode(9));
        vm.stopPrank();
        assertEq(reg.worldRules(plain), 1, "unpinned world = v1");
        assertEq(reg.worldRules(pinnedV1), 1);
        assertEq(reg.worldRules(pinned), v2);
        (, WorldRegistry.ModeSpec memory m) = reg.worldModeSpec(pinned);
        assertEq(m.rulesVersion, v2, "the pin is part of the frozen ModeSpec");

        // open world pinned to v2 -> its entries inherit the pin verbatim
        uint256 ot = _publish(carol, 21);
        vm.prank(carol);
        uint32 open = reg.registerOpenModeWorld(ot, 400, 100, 60, "open v2", _mode(v2));
        uint256 et = _publish(dave, 22);
        vm.prank(dave);
        uint32 entry = _regEntry(open, _one(et), "entry");
        assertEq(reg.worldRules(open), v2);
        assertEq(reg.worldRules(entry), v2, "entry inherits the open world's version");
    }

    // ================================================== community campaign
    /// A world pinned to v2 runs v2 for its buds (bound at budding; train,
    /// trial and the community daily all run v2); the same content pinned to
    /// nothing is untouched v1; the pet enters only as a bud and is never written.
    function test_cc_v2_world_runs_v2_for_its_buds_v1_world_unaffected() public {
        vm.startPrank(alice);
        uint32 w1 = reg.registerWorld(_one(rung), trialT, 400, 100, 60, "v1 world");
        WorldRegistry.DailiesTerms memory d; // free dailies (pot 0) — exercises the daily race
        d.enabled = true;
        d.claimBps = 100;
        d.budgetBps = 1_000;
        uint32 w2 = reg.registerWorldFull(_one(rung), trialT, 400, 100, 60, "v2 world", _mode(v2), d, new uint16[](0), _noGate());
        vm.stopPrank();

        uint256 pet = _pet(bob, rung, 16);
        bytes32 petBefore = _fullHash(pet);
        vm.startPrank(bob);
        cc.budFromPet(w1, 0, pet, 11);
        cc.budFromPet(w2, 0, pet, 11);
        vm.stopPrank();
        uint256 bud1 = cc.budCarId(bob, w1, 0);
        uint256 bud2 = cc.budCarId(bob, w2, 0);
        assertEq(engine.carRules(bud1), 1, "v1 world: bud unbound (v1)");
        assertEq(engine.carRules(bud2), v2, "v2 world: bud bound to the world's version");

        bytes32 b2 = _fullHash(bud2);
        vm.prank(bob);
        cc.train(w2, 0, 0, 2);
        assertLe(_lastTicks(bob), CAP, "v2 world trains under v2");
        assertTrue(_fullHash(bud2) != b2, "v2 trains its own bud");
        vm.prank(bob);
        cc.train(w1, 0, 0, 2);
        assertGt(_lastTicks(bob), CAP, "v1 world still runs v1");

        vm.prank(bob);
        cc.trial(w2, 0);
        assertLe(_lastTicks(bob), CAP, "v2 world trials under v2");
        vm.prank(bob);
        loops.claimDaily(w2, 0);
        assertLe(_lastTicks(bob), CAP, "v2 world daily under v2");

        // a v2-bound bud is never written by a v1 race
        b2 = _fullHash(bud2);
        engine.runRace(address(this), _one(bud2), rung, CampaignLib.trainCfg(0, 1, 0, _mode(0)));
        assertEq(_fullHash(bud2), b2, "v1 wrote a v2-bound bud");

        // rebirth into the same world-keyed id keeps the binding (no re-bind)
        vm.prank(bob);
        cc.budFromPet(w2, 0, pet, 12);
        assertEq(engine.carRules(bud2), v2);
        assertEq(_fullHash(pet), petBefore, "the pet is never written");
    }

    /// Inverted Ghost on a v2 open world: the entry inherits v2, the BRAIN ghost
    /// clone and the buds are bound to v2, and the ghost trial runs v2.
    function test_ig_v2_open_world_binds_ghost_and_buds() public {
        uint256 ot = _publish(carol, 21);
        vm.prank(carol);
        uint32 open = reg.registerOpenModeWorld(ot, 400, 100, 60, "open v2", _mode(v2));
        uint256 carolPet = petNFT.mint(carol);
        InvertedGhost.GhostSpec memory s;
        s.kind = 2; // BRAIN
        s.petId = carolPet;
        InvertedGhost.Terms memory t;
        vm.prank(carol);
        ig.postChallenge(open, s, t);
        uint256 ghost = ig.ghostCarIdOf(open);
        assertEq(engine.carRules(ghost), v2, "BRAIN clone bound to the world's version");

        vm.prank(alice);
        uint32 entry = _regEntry(open, _one(rung), "entry");
        ig.enroll(entry);
        uint256 pet = _pet(bob, rung, 8);
        vm.prank(bob);
        cc.budFromPet(entry, 0, pet, 5);
        assertEq(engine.carRules(cc.budCarId(bob, entry, 0)), v2);
        // The entry's MANDATORY probe gate (armed at registration, 2026-10-04)
        // races under the world's version too: a probe of the v2 entry is cut
        // at CAP ticks — so no race of this world can finish (the rung's
        // optimum exceeds CAP), no rung graduates, and the ghost Trial stays
        // LOCKED (the gate is checked before the trial races).
        vm.prank(bob);
        (bool passed,,,) = cc.probe(entry, 0, 0);
        assertFalse(passed, "a CAP-tick race cannot finish the rung");
        assertLe(_lastTicks(bob), CAP, "the entry's probe runs the world's version");
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.TrialLocked.selector);
        cc.commitGhostTrial(entry, 0);
    }

    // ================================================ WorldCampaign + loops
    WorldCampaign wc;
    WorldLoops wl;
    MockUSDC usdc;

    function _campaign() internal {
        usdc = new MockUSDC();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xFEE));
        wl = new WorldLoops(engine, IWorldCampaignView(address(wc)), bytesTok);
        engine.setCaller(address(wc), true);
        engine.setCaller(address(wl), true);
        bytesTok.setMinter(address(wl), true);
        usdc.mint(bob, 100e6);
        vm.prank(bob);
        usdc.approve(address(wc), type(uint256).max);
    }

    function test_world_campaign_v2_world_binds_and_races_v2() public {
        _campaign();
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 r = tm.addTrack(w, h, tiles);
        (uint8 pw, uint8 ph, bytes memory pt) = TrackData.ROOKIE_PAVED();
        uint256 tr = tm.addTrack(pw, ph, pt); // tile-distinct trial
        uint32 world = wc.registerWorldMode(_one(r), tr, true, 650, 100, 0, _mode(v2));
        uint32 plain = wc.registerWorld(_one(r), tr, true);
        assertEq(wc.worldRules(world), v2);
        assertEq(wc.worldRules(plain), 1);
        vm.expectRevert(abi.encodeWithSelector(QRaceEngine.UnknownRules.selector, uint16(9)));
        wc.registerWorldMode(_one(r), tr, true, 650, 100, 0, _mode(9));

        uint256 pet = petNFT.mint(bob);
        vm.startPrank(bob);
        wc.budFromPet(world, 0, pet, 3);
        wc.budFromPet(plain, 0, pet, 3);
        (,,,, uint256 bud) = wc.budInfo(bob, world, 0);
        assertEq(engine.carRules(bud), v2);
        wc.train(world, 0, 0, 1);
        assertLe(_lastTicks(bob), CAP, "WorldCampaign.train runs the pinned version");
        wc.trial(world, 0);
        assertLe(_lastTicks(bob), CAP, "WorldCampaign.trial runs the pinned version");
        wc.train(plain, 0, 0, 1);
        assertGt(_lastTicks(bob), CAP, "the unpinned world is untouched v1");
        vm.stopPrank();
    }

    /// THE INVARIANT END TO END: a HOSTILE v2 world (its module forges every
    /// write flag and switches duel learning on) runs a WorldLoops ghost wager in
    /// which the owner's ghost is a v1-bound, trained brain. The ghost — and the
    /// pet the bud came from — come out byte-identical; only the v2-bound frozen
    /// clone could have been written.
    function test_hostile_v2_cannot_write_v1_brain_through_the_campaign() public {
        _campaign();
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 r = tm.addTrack(w, h, tiles);
        (uint8 pw, uint8 ph, bytes memory pt) = TrackData.ROOKIE_PAVED();
        uint256 tr = tm.addTrack(pw, ph, pt); // tile-distinct trial
        uint32 world = wc.registerWorldMode(_one(r), tr, true, 650, 100, 0, _mode(vHostile));

        // the owner's ghost: a v1 car with a trained movement brain + duel history
        uint256 ghost = uint256(keccak256("RulesPinning.v1ghost"));
        uint256[] memory pair = new uint256[](2);
        pair[0] = ghost;
        pair[1] = uint256(keccak256("RulesPinning.sparring"));
        for (uint32 i; i < 24; i++) {
            QRaceEngine.RaceCfg memory c = CampaignLib.trainCfg(i, 99, 0, _mode(0));
            c.duelGame = 1;
            engine.runRace(address(this), pair, tr, c);
        }
        assertEq(engine.carRules(ghost), 1);
        wl.registerDailyGhost(world, ghost, true);
        bytes32 ghostBefore = _fullHash(ghost);

        uint256 pet = _pet(bob, r, 16);
        bytes32 petBefore = _fullHash(pet);
        vm.startPrank(bob);
        wc.budFromPet(world, 0, pet, 7);
        wc.train(world, 0, 0, 16);
        vm.stopPrank();
        bytesTok.mint(bob, 1000);
        wl.registerDaily(world, 10, true); // the max stake is the daily reward (2026-10-03)

        uint256 t0 = block.timestamp; // via_ir: never re-read block.timestamp across vm.warp
        for (uint256 k; k < 4; k++) {
            vm.prank(bob);
            wl.commitDailyWager(world, 0, 10);
            (,,, uint64 tb,,,,,) = wl.dailyWagers(bob);
            vm.roll(uint256(tb) + 1);
            vm.setBlockhash(tb, keccak256(abi.encode("seed", k)));
            wl.settleDailyWager(bob);
            vm.warp(t0 + (k + 1) * 1 days); // one attempt per wallet per world per day
        }
        uint256 frozen = wl.dailyWagerCarId(bob, vHostile);
        assertEq(engine.carRules(frozen), vHostile, "the frozen clone is bound to the world's version");
        assertTrue(frozen != wl.dailyWagerCarId(bob, 1), "a pinned world never reuses the v1 clone slot");
        assertEq(_fullHash(ghost), ghostBefore, "a hostile v2 module wrote a v1-bound ghost");
        assertEq(_fullHash(pet), petBefore, "a hostile v2 module wrote the pet");
    }

    // ============================================================ wager escrow
    /// Wager content on a pinned world: the frozen clones are bound to the
    /// world's version and every race — the 1v1 and each bracket match — runs
    /// it (TickCap v2: no race exceeds 6 ticks).
    function test_wager_escrow_content_world_runs_its_version() public {
        WagerEscrow esc = new WagerEscrow(
            engine, bytesTok, IWorkshopPublisher(address(shop)), IWorldRegistryView(address(reg)), new OpenFieldGate()
        );
        engine.setCaller(address(esc), true);
        bytesTok.setMinter(address(esc), true);
        vm.prank(alice);
        uint32 w2 = reg.registerModeWorld(_one(rung), trialT, 400, 100, 60, "v2 world", _mode(v2));

        WagerEscrow.Content memory c;
        c.trackId = rung;
        c.worldId = w2;
        c.maxTicks = 40;
        uint256 pb = _pet(bob, rung, 4);
        uint256 pd = _pet(dave, rung, 4);

        // bracket tournament (2 entrants = the final)
        vm.prank(alice);
        uint256 tid = esc.createTournament(c, 10, 2);
        vm.prank(bob);
        esc.enterTournament(tid, pb, bytes32(uint256(1)));
        vm.prank(dave);
        esc.enterTournament(tid, pd, bytes32(uint256(2)));
        (,, uint256 f0) = esc.getTourEntrant(tid, 0);
        assertEq(engine.carRules(f0), v2, "tournament clone bound to the content world's version");
        vm.prank(alice);
        esc.startTournament(tid);
        (,,,,, uint64 tb,,) = esc.getTournament(tid);
        vm.roll(uint256(tb) + 1);
        esc.settleMatch(tid, 0);
        (,,,, WagerEscrow.Status st,,,) = esc.getTournament(tid);
        assertEq(uint256(st), uint256(WagerEscrow.Status.Settled));
        assertLe(_lastTicks(address(esc)), CAP, "the bracket match ran the pinned version");

        // single-tx 1v1
        bytes32 sa = keccak256("a");
        bytes32 sb = keccak256("b");
        vm.prank(bob);
        uint256 id = esc.propose(c, 10, address(0), pb, keccak256(abi.encodePacked(sa)));
        vm.prank(dave);
        esc.accept(id, pd, keccak256(abi.encodePacked(sb)));
        (,, uint256 fa,) = esc.getWagerCars(id);
        assertEq(engine.carRules(fa), v2);
        vm.prank(bob);
        esc.reveal(id, sa);
        vm.prank(dave);
        esc.reveal(id, sb);
        (,,,,,,, uint64 wtb,,) = esc.getWager(id);
        vm.roll(uint256(wtb) + 1);
        esc.settle(id);
        assertLe(_lastTicks(address(esc)), CAP, "the 1v1 ran the pinned version");
    }

    /// engine.beginRaceRules: the chunked race runs the pinned version (a v1-code
    /// module registered as a new version) chunk by chunk and ends exactly as
    /// the one-shot runRaceRules; a hostile module version is rejected per chunk
    /// only via its own gas cap / tamper checks (unchanged).
    function test_resumable_race_under_a_pinned_version() public {
        uint16 vSame = engine.registerRules(engine.rulesModule(1));
        uint256[] memory ids = new uint256[](2);
        ids[0] = _pet(bob, rung, 8);
        ids[1] = _pet(dave, rung, 8);
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](2);
        cfg.seed = 77;
        cfg.maxTicks = 40;
        (uint8 r1, bool f1, uint16 s1) = engine.runRaceRules(address(0xA), ids, rung, cfg, vSame);
        (,,,,, bytes32 h1,,,) = engine.getLastRace(address(0xA));
        uint256 raceId = engine.beginRaceRules(address(0xB), ids, rung, cfg, vSame);
        uint256 chunks;
        while (!engine.stepRace(raceId, 7)) chunks++;
        (uint8 r2, bool f2, uint16 s2) = engine.finishRace(raceId);
        (,,,,, bytes32 h2,,,) = engine.getLastRace(address(0xB));
        assertGt(chunks, 0);
        assertEq(r1, r2);
        assertEq(f1, f2);
        assertEq(s1, s2);
        assertEq(h1, h2, "chunked == one-shot under the pinned version");
        vm.expectRevert(abi.encodeWithSelector(QRaceEngine.UnknownRules.selector, uint16(99)));
        engine.beginRaceRules(address(0xB), ids, rung, cfg, 99);
    }
}
