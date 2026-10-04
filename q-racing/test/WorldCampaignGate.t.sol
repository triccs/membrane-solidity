// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// THE PROBE-GATED CURRICULUM — regression pins (default profile).
//
// Owner rulings 2026-09-30 (research/campaign-trials.md §4): a rung graduates on
// an eval-only PROBE of fresh family draws scored per race against a multiple of
// each draw's optimal time (+ review races over the graduated rungs); a graduated
// rung is locked; later-rung training rehearses graduated rungs 1 in 4 at half
// alpha; the pooled Trial certifies on >= 7 of 8 draws within 1.3x optimal.
//
// The bud is an NN (kind 2) — a W1-certified brain from the engine twin
// (test/fixtures/gate-nn.json), budded on chain with seed 1. EVERY expected value
// below (probe steps and bars, graduation, the post-training weight hash, the
// Trial) was computed by the byte-exact offline twin of this contract
// (research/campaign-trials.md §5), so this file pins contract == twin.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {WorldFamilyGen} from "../src/WorldFamilyGen.sol";

contract WorldCampaignGateTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockUSDC usdc;
    WorldBuilder.BuildResult r;
    uint256 pet;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockUSDC();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xD15));
        engine.setCaller(address(this), true);
        engine.setCaller(address(wc), true);
        r = WorldBuilder.build(tm, wc);
        usdc.mint(address(this), 1_000e6);
        usdc.approve(address(wc), type(uint256).max);
        pet = petNFT.mint(address(this));
        string memory json = vm.readFile("test/fixtures/gate-nn.json");
        string[] memory raw = vm.parseJsonStringArray(json, ".words");
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(pet, 2, 1);
        engine.setNNBrainWeights(pet, words);
        wc.budFromPet(r.world1Id, 0, pet, 1);
    }

    function _wh() internal view returns (bytes32) {
        (, uint256[] memory w) = engine.getNNBrain(wc.budCarId(address(this), r.world1Id, 0));
        return keccak256(abi.encodePacked(w));
    }

    function _eq(uint16[] memory a, uint16[14] memory b, uint256 n) internal pure {
        assertEq(a.length, n, "races run");
        for (uint256 i; i < n; i++) assertEq(a[i], b[i]);
    }

    function test_gate_end_to_end() public {
        uint32 w1 = r.world1Id;
        assertEq(_wh(), 0x30e40fcc589039f389bbdf773cb29f1876adaaa2bfac05f19c518d5761df227d, "bud == twin bud");

        // rung 1 is locked until rung 0 graduates: training refused ...
        vm.expectRevert(WorldCampaign.RungLocked.selector);
        wc.train(w1, 0, 1, 1);
        // ... and a probe of it may pass but never graduates it
        (bool ok, bool gr, uint16[] memory st, uint16[] memory bars) = wc.probe(w1, 0, 1);
        assertTrue(ok);
        assertFalse(gr, "locked rung never graduates");
        _eq(st, [uint16(26), 28, 30, 32, 32, 30, 0, 0, 0, 0, 0, 0, 0, 0], 6);
        _eq(bars, [uint16(29), 30, 32, 33, 33, 32, 0, 0, 0, 0, 0, 0, 0, 0], 6);

        // rung 0 graduates on its probe (6 fresh TURNS draws, greedy, <= 1.5x opt)
        (ok, gr, st, bars) = wc.probe(w1, 0, 0);
        assertTrue(ok && gr);
        _eq(st, [uint16(29), 30, 25, 17, 22, 23, 0, 0, 0, 0, 0, 0, 0, 0], 6);
        _eq(bars, [uint16(44), 45, 38, 26, 33, 35, 0, 0, 0, 0, 0, 0, 0, 0], 6);
        (uint64 grad, uint64 trainable, uint32 probes) = wc.rungState(address(this), w1, 0);
        assertEq(grad, 1);
        assertEq(trainable, 2, "rung 1 unlocked, rung 0 locked");
        assertEq(probes, 2);

        // a graduated rung never trains again (stop before overfitting)
        vm.expectRevert(WorldCampaign.RungGraduated.selector);
        wc.train(w1, 0, 0, 1);

        // training rung 1 REHEARSES rung 0 (race 4 of every 4) at the halved
        // alpha: the weights equal the twin's rehearsing run, not the
        // counterfactual 0x6687ab9e... of a rehearsal-free run
        wc.train(w1, 0, 1, 4);
        assertEq(_wh(), 0x38682ac7945f3f4bf5d374a6a8c294502803f7e9f227f532d5931e4d40d082d3, "rehearsal pin");

        // rung 1 graduates; its probe now REVIEWS rung 0 (8 more races)
        (ok, gr, st,) = wc.probe(w1, 0, 1);
        assertTrue(ok && gr);
        _eq(st, [uint16(26), 28, 30, 32, 32, 30, 31, 29, 30, 25, 17, 22, 23, 27], 14);
        (ok, gr, st,) = wc.probe(w1, 0, 2);
        assertTrue(ok && gr);
        _eq(st, [uint16(18), 18, 20, 32, 20, 18, 28, 22, 28, 27, 32, 29, 30, 25], 14);
        (grad, trainable,) = wc.rungState(address(this), w1, 0);
        assertEq(grad, 7);
        assertEq(trainable, 0);

        // the POOLED Trial: 8 fresh W1-family draws, all 8 within 1.3x optimal
        (uint32 mean, bool cert) = wc.trial(w1, 0);
        assertTrue(cert);
        assertEq(mean, 461);
        vm.expectRevert(WorldCampaign.BudIsCertified.selector);
        wc.train(w1, 0, 1, 1);
    }

    /// PROMOTION into a verb world: the budded brain is kind 3 (movement trunk
    /// and columns byte-exact, verb columns 0) and trains with the world's
    /// head-only mask. W3/W4 root from a CERTIFIED bud.
    function test_promotion_into_verb_worlds() public {
        uint32 w1 = r.world1Id;
        for (uint256 k; k < 3; k++) {
            (, bool g,,) = wc.probe(w1, 0, k);
            assertTrue(g, "graduates without training");
        }
        (, bool cert) = wc.trial(w1, 0);
        assertTrue(cert, "the fixture bud certifies W1 without training");
        wc.budFromBud(r.world3Id, 0, w1, 0, 7);
        wc.budFromBud(r.world4Id, 0, w1, 0, 8);
        uint256 c3 = wc.budCarId(address(this), r.world3Id, 0);
        uint256 c4 = wc.budCarId(address(this), r.world4Id, 0);
        assertEq(engine.brainKind(c3), 3, "W3 bud promoted");
        assertEq(engine.brainKind(c4), 3, "W4 bud promoted");
        // head-only training runs (JUMP column / strafe-fire columns)
        wc.train(r.world3Id, 0, 0, 2);
        wc.train(r.world4Id, 0, 0, 2);
        (,, uint32 races,,) = wc.budInfo(address(this), r.world3Id, 0);
        assertEq(races, 2);
    }

    function test_gate_admin_guards() public {
        uint32 w5 = r.world5Id; // EVENT_COUNT delivery world
        // no bud -> NoBud before anything else
        vm.expectRevert(WorldCampaign.NoBud.selector);
        wc.probe(w5, 0, 0);
        // an ungated (legacy registerWorld) world refuses probes
        uint256[] memory one = new uint256[](1);
        one[0] = r.w1Rungs[0];
        uint32 legacy = wc.registerWorld(one, r.jumpR0, true);
        wc.budFromPet(legacy, 0, pet, 7);
        vm.expectRevert(WorldCampaign.NotGated.selector);
        wc.probe(legacy, 0, 0);
        uint256[][] memory pools = new uint256[][](3);
        vm.expectRevert(WorldCampaign.AlreadySet.selector);
        wc.setCurriculum(r.world1Id, pools, new uint64[](0), WorldBuilder.gate());
        vm.expectRevert(WorldCampaign.AlreadySet.selector);
        wc.setTrialPool(r.world1Id, new uint256[](1), 13_000, 7);
        vm.expectRevert(WorldCampaign.AlreadySet.selector);
        wc.setBrainSpec(r.world3Id, 3, 0x100);
        // a pool per rung (W5 has 3 rungs, so 4 pools is the wrong count);
        // EVENT_COUNT worlds take the gate
        // (test_event_count_gate) and, since 2026-10-03, a POOLED event Trial
        // (test_event_count_trial_pool) — W5's is set once, at build
        uint256[][] memory p5 = new uint256[][](4);
        for (uint256 i; i < 4; i++) p5[i] = new uint256[](1);
        vm.expectRevert(WorldCampaign.BadWorld.selector);
        wc.setCurriculum(w5, p5, new uint64[](0), WorldBuilder.gate());
        uint256[] memory one5 = new uint256[](1);
        one5[0] = r.w1Rungs[1];
        vm.expectRevert(WorldCampaign.AlreadySet.selector);
        wc.setTrialPool(w5, one5, 1, 6);
        // non-owner
        vm.prank(address(0xBEEF));
        vm.expectRevert(WorldCampaign.NotOwner.selector);
        wc.setBrainSpec(w5, 3, 0x100);
    }

    // ------------------------------------------------ owner rulings 2026-10-02
    /// #2: a gated world's Trial is LOCKED until every rung graduated.
    function test_trial_locked_until_every_rung_graduates() public {
        uint32 w1 = r.world1Id;
        vm.expectRevert(WorldCampaign.TrialLocked.selector);
        wc.trial(w1, 0);
        for (uint256 k; k < 2; k++) {
            (, bool g,,) = wc.probe(w1, 0, k);
            assertTrue(g);
        }
        (,,,,, bool open,) = wc.lineageOf(address(this), w1, 0);
        assertFalse(open, "2 of 3 rungs: still locked");
        vm.expectRevert(WorldCampaign.TrialLocked.selector);
        wc.trial(w1, 0);
        wc.probe(w1, 0, 2);
        (,,,,, open,) = wc.lineageOf(address(this), w1, 0);
        assertTrue(open);
        (uint32 mean, bool cert) = wc.trial(w1, 0);
        assertTrue(cert);
        assertEq(mean, 461, "== the unlocked twin Trial");
        // a LEGACY (ungated) world keeps the always-open Trial
        uint256[] memory one = new uint256[](1);
        one[0] = r.w1Rungs[0];
        uint32 legacy = wc.registerWorld(one, r.jumpR0, true);
        wc.budFromPet(legacy, 0, pet, 3);
        wc.trial(legacy, 0);
    }

    /// The stop rule (design audit #4): at most PROBE_DUE races on a rung
    /// between probes of it; a probe of that rung re-opens training.
    function test_stop_rule_probe_due() public {
        uint32 w1 = r.world1Id;
        wc.train(w1, 0, 0, 8);
        wc.train(w1, 0, 0, 8);
        vm.expectRevert(WorldCampaign.ProbeDue.selector);
        wc.train(w1, 0, 0, 1);
        (,,,,,, uint16 since) = wc.lineageOf(address(this), w1, 0);
        assertEq(since, 16);
        (bool ok, bool gr, uint16[] memory st,) = wc.probe(w1, 0, 0);
        assertTrue(ok && gr, "twin: the 16-race bud graduates TURNS");
        assertEq(st.length, 6);
        (,,,,,, since) = wc.lineageOf(address(this), w1, 0);
        assertEq(since, 0, "probe resets the counter");
        wc.train(w1, 0, 1, 16);
        vm.expectRevert(WorldCampaign.ProbeDue.selector);
        wc.train(w1, 0, 1, 1);
        // probing ANOTHER rung does not reset it
        wc.probe(w1, 0, 2);
        vm.expectRevert(WorldCampaign.ProbeDue.selector);
        wc.train(w1, 0, 1, 1);
        wc.probe(w1, 0, 1);
        (,,,,,, since) = wc.lineageOf(address(this), w1, 0);
        assertEq(since, 0);
    }

    function _certifyW1() internal {
        for (uint256 k; k < 3; k++) wc.probe(r.world1Id, 0, k);
        (, bool cert) = wc.trial(r.world1Id, 0);
        assertTrue(cert);
    }

    /// #3: LINEAGE. A W1-certified bud branching into W2 records W1; training
    /// replays W1 lessons 1 in priorEvery; retain() races fresh W1 probe-pool
    /// draws within W1's probe bar; the Trial stays locked until every lineage
    /// world is retained. Steps, bars and the weight hash are the twin's
    /// (scratch cw/pins.py): this pins contract == twin for the new mechanism.
    function test_lineage_prior_rehearsal_and_retain_w1_to_w2() public {
        uint32 w1 = r.world1Id;
        uint32 w2 = r.world2Id;
        (,,, uint8 rr,,,) = wc.lineageOf(address(this), w2, 0);
        if (rr == 0) wc.setRetention(w2, WorldBuilder.W2_PRIOR_EVERY, 8);
        _certifyW1();
        wc.budFromBud(w2, 0, w1, 0, 7);
        (uint64 lin, uint64 ret, uint8 pe, uint8 rr2,,,) = wc.lineageOf(address(this), w2, 0);
        assertEq(lin, uint64(1) << w1);
        assertEq(ret, 0);
        assertEq(pe, WorldBuilder.W2_PRIOR_EVERY);
        assertEq(rr2, 8);
        // a fresh bud of a W1-certified brain still drives W1: passes, but is
        // not RECORDED (its W2 rungs have not graduated: weights may change)
        (bool ok, bool rec, uint16[] memory st, uint16[] memory bars) = wc.retain(w2, 0, w1);
        assertTrue(ok);
        assertFalse(rec);
        uint16[8] memory es = [uint16(27), 32, 36, 30, 34, 20, 22, 28];
        uint16[8] memory eb = [uint16(41), 33, 54, 45, 35, 30, 33, 30];
        assertEq(st.length, 8);
        for (uint256 i; i < 8; i++) {
            assertEq(st[i], es[i]);
            assertEq(bars[i], eb[i]);
        }
        vm.expectRevert(WorldCampaign.TrialLocked.selector);
        wc.trial(w2, 0);
        // 16 W2 SPEED races (2026-10-02 content, priorEvery 8): races 0/8 replay
        // W1 lessons (twin weight hash, scratch w26/pins.js, which reproduces the
        // venturi-era pins 0xa91abd6c... byte-exact)
        wc.train(w2, 0, 0, 16);
        (, uint256[] memory wts) = engine.getNNBrain(wc.budCarId(address(this), w2, 0));
        assertEq(keccak256(abi.encodePacked(wts)), 0x2beb5c15e3cb0deeccfcf0842843432c157cbce015f9c0db3bb21866ca8b90c9);
        // ... and 16 high-epsilon races in, the first W1 draw DNFs (retention is
        // earned back by graduation: KEEP retain(W1) 97%, campaign-trials.md §16)
        (ok, rec, st, bars) = wc.retain(w2, 0, w1);
        assertFalse(ok || rec);
        assertEq(st.length, 1);
        assertEq(st[0], 0);
        assertEq(bars[0], 44);
        // only lineage worlds can be retained; retention needs an armed world
        vm.expectRevert(WorldCampaign.BadWorld.selector);
        wc.retain(w2, 0, w2);
        vm.expectRevert(WorldCampaign.NotGated.selector);
        wc.retain(w1, 0, w1);
    }

    /// #3: a retention pass is RECORDED once every rung graduated, and only
    /// then does the Trial open. A one-rung gated world on W1 flow content (its
    /// rung = the retired J1 lesson, its pool = W1's J3 probe draws) that a
    /// W1-certified bud graduates without training.
    function test_retain_records_and_unlocks_the_trial() public {
        uint32 w1 = r.world1Id;
        _certifyW1();
        uint256[] memory rung = new uint256[](1);
        rung[0] = r.w1Rungs[0];
        uint256[] memory j3 = wc.probePoolOf(w1, 1);
        uint256[][] memory pools = new uint256[][](1);
        pools[0] = new uint256[](j3.length);
        for (uint256 i; i < j3.length; i++) pools[0][i] = j3[i] >> 16;
        uint256 trialTrack = wc.trialPoolOf(w1)[0] >> 16;
        uint32 nw = wc.registerWorldFull(rung, trialTrack, false, 1000, 100, 0);
        wc.setCurriculum(nw, pools, new uint64[](0), WorldBuilder.gate());
        vm.expectRevert(WorldCampaign.BadWorld.selector);
        wc.setRetention(nw, 0, 0);
        wc.setRetention(nw, 0, 8);
        vm.expectRevert(WorldCampaign.AlreadySet.selector);
        wc.setRetention(nw, 0, 8);
        wc.budFromBud(nw, 0, w1, 0, 11);
        (, bool g,,) = wc.probe(nw, 0, 0);
        assertTrue(g, "W1-certified: graduates the J3 rung untrained");
        (,,,,, bool open,) = wc.lineageOf(address(this), nw, 0);
        assertFalse(open, "graduated but W1 not retained");
        vm.expectRevert(WorldCampaign.TrialLocked.selector);
        wc.trial(nw, 0);
        (bool ok, bool rec,,) = wc.retain(nw, 0, w1);
        assertTrue(ok && rec);
        (, uint64 ret,,,, bool open2,) = wc.lineageOf(address(this), nw, 0);
        assertEq(ret, uint64(1) << w1);
        assertTrue(open2);
        wc.trial(nw, 0);
    }

    /// Design audit #2: the gate on an EVENT_COUNT world (W5 Delivery). Pools
    /// are fresh WorldFamilyGen delivery draws (tile-checked, packed with 0);
    /// a probe race passes on events >= the gate's per-race minimum
    /// (probeMultBps on an EVENT_COUNT world); locks, the stop rule and the
    /// Trial lock apply unchanged. Mechanism only: arming W5/W6 needs a measured
    /// minimum (content lane).
    function test_event_count_gate() public {
        // the shipped W5 is gated by WorldBuilder._gateW5 (2026-10-02 content
        // lane, campaign-trials.md s18): set-once, minimum = W5_MIN_DELIVERIES
        (uint256[] memory rungs, uint256 trial5,,,,,) = wc.worldInfo(r.world5Id);
        (WorldCampaign.Gate memory g5,,,,,) = wc.gateInfo(r.world5Id);
        assertEq(g5.probeMultBps, WorldBuilder.W5_MIN_DELIVERIES);
        // the mechanism on a fresh EVENT_COUNT world with W5's rungs + mode
        uint32 w5 = wc.registerWorldMode(rungs, trial5, false, 14, 100, 44, wc.worldMode(r.world5Id));
        uint256[][] memory pools = new uint256[][](rungs.length);
        uint32 seed = 1;
        for (uint256 i; i < rungs.length; i++) {
            pools[i] = new uint256[](2);
            for (uint256 k; k < 2; k++) {
                (bytes memory t, uint8 w, uint8 h, bool ok) = WorldFamilyGen.generate(WorldFamilyGen.FAM_DELIVERY, seed++);
                assertTrue(ok);
                pools[i][k] = tm.addTrack(w, h, t);
            }
        }
        WorldCampaign.Gate memory g = WorldBuilder.gate();
        g.probeMultBps = 0;
        vm.expectRevert(WorldCampaign.BadWorld.selector);
        wc.setCurriculum(w5, pools, new uint64[](0), g);
        g.probeMultBps = 1; // >= 1 delivery per probe race
        wc.setCurriculum(w5, pools, new uint64[](0), g);
        vm.expectRevert(WorldCampaign.AlreadySet.selector);
        wc.setCurriculum(r.world5Id, pools, new uint64[](0), g);
        uint256[] memory p0 = wc.probePoolOf(w5, 0);
        assertEq(p0[0] & 0xFFFF, 0, "event pools carry no optimal time");
        _certifyW1();
        wc.budFromBud(w5, 0, r.world1Id, 0, 5);
        vm.expectRevert(WorldCampaign.TrialLocked.selector);
        wc.trial(w5, 0);
        vm.expectRevert(WorldCampaign.RungLocked.selector);
        wc.train(w5, 0, 1, 1);
        wc.train(w5, 0, 0, 16);
        vm.expectRevert(WorldCampaign.ProbeDue.selector);
        wc.train(w5, 0, 0, 1);
        (bool passed,, uint16[] memory st, uint16[] memory bars) = wc.probe(w5, 0, 0);
        bool all = true;
        for (uint256 i; i < st.length; i++) {
            assertEq(bars[i], 1, "bar = the event minimum");
            if (st[i] < 1) all = false;
        }
        assertEq(passed, all && st.length == g.probeRaces, "passes iff every race delivered");
        wc.train(w5, 0, 0, 16); // the probe re-opened training
    }

    /// The POOLED EVENT_COUNT Trial (2026-10-03, W5 / W6 on the flow convention,
    /// research/campaign-trials.md s22): setTrialPool on an EVENT_COUNT world takes
    /// the per-race MINIMUM event count (refusing 0), packs the draws without an
    /// optimal time, and a Trial race counts toward `need` iff it scored >= the
    /// minimum.
    function test_event_count_trial_pool() public {
        (uint256[] memory rungs,,,,,,) = wc.worldInfo(r.world5Id);
        uint256[] memory tp = wc.trialPoolOf(r.world5Id);
        assertEq(tp.length, 16);
        assertEq(tp[0] & 0xFFFF, 0, "event Trial pools carry no optimal time");
        // a legacy (ungated, rootable) EVENT_COUNT twin: its Trial is open
        uint32 w = wc.registerWorldMode(rungs, tp[0] >> 16, true, 10, 100, 44, wc.worldMode(r.world5Id));
        uint256[] memory draws = new uint256[](4);
        for (uint256 k; k < 4; k++) draws[k] = tp[k] >> 16;
        vm.expectRevert(WorldCampaign.BadWorld.selector);
        wc.setTrialPool(w, draws, 0, 6); // a minimum of 0 events is refused
        wc.setTrialPool(w, draws, 1, 1);
        (, uint256 len, uint16 mult, uint8 need,,) = wc.gateInfo(w);
        assertEq(len, 4);
        assertEq(mult, 1);
        assertEq(need, 1);
        wc.budFromPet(w, 0, pet, 3);
        (uint32 meanX10, bool cert) = wc.trial(w, 0);
        // need 1, one item a draw: certified iff some race delivered it
        assertEq(cert, meanX10 > 0, "pooled event verdict");
    }

    /// Skill stacking guard: a world can restrict which certified worlds may
    /// bud into it (W3/W4 accept W1 sources only until a W2 lineage carries W1).
    function test_sources_mask() public {
        _certifyW1();
        uint32 w4 = r.world4Id;
        (,,,, uint64 src,,) = wc.lineageOf(address(this), w4, 0);
        wc.setSources(w4, uint64(1) << r.world2Id);
        vm.expectRevert(WorldCampaign.SourceNotAllowed.selector);
        wc.budFromBud(w4, 0, r.world1Id, 0, 8);
        wc.setSources(w4, uint64(1) << r.world1Id);
        wc.budFromBud(w4, 0, r.world1Id, 0, 8);
        vm.prank(address(0xBEEF));
        vm.expectRevert(WorldCampaign.NotOwner.selector);
        wc.setSources(w4, src);
    }
}
