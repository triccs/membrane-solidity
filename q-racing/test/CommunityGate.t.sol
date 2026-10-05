// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommunityBase} from "./CommunityCampaign.t.sol";
import {IGMiniTrial} from "./IGMiniTrial.sol";
import {WorldRegistry, IFamilyDraws} from "../src/WorldRegistry.sol";
import {CommunityCampaign} from "../src/CommunityCampaign.sol";
import {InvertedGhost} from "../src/InvertedGhost.sol";
import {FamilyTracks} from "../src/FamilyTracks.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {CurriculumLib} from "../src/CurriculumLib.sol";
import {Workshop} from "../src/Workshop.sol";
import {FlowTracks} from "../script/FlowTracks.sol";
import {WorldFamilyGen} from "../src/WorldFamilyGen.sol";
import {CurriculumGate, ICurriculumArm} from "../src/CurriculumGate.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// THE PROBE-GATED CURRICULUM ON COMMUNITY + IG-ENTRY WORLDS (owner rulings
/// 2026-10-03 B + 2026-10-04; research/inverted-ghost.md §12-§13): FamilyTracks
/// draws as rungs, canonical family probe pools, the gate ARMED AT
/// REGISTRATION (mandatory on IG entries, opt-in via registerWorldFull) and the
/// campaign's gate semantics (graduation lock, in-order rungs, the stop rule,
/// rehearsal + alpha drop, the Trial lock), plus SELF rungs (held-out seeds on a
/// fixed Workshop track). The end-to-end test runs a Genesis NN starter (kind 2)
/// through the §12 IG entry exactly as the twin's held-out run (line 1, seed
/// 700: 240 races, one life).
contract CommunityGateTest is CommunityBase {
    uint16 constant FLOW = 256; // family 1 << 8
    uint8 constant TURNS = 0;
    uint8 constant J3 = 2;
    uint8 constant GOO = 3;

    function _gate() internal pure returns (CurriculumGate memory) {
        // the campaign's measured gate (WorldBuilder.gate())
        return CurriculumGate(6, 8, 0, 4, 15_000, 3_125);
    }

    /// registerWorldFull: racing (all-zero ModeSpec), no dailies, curriculum (f, g).
    function _full(uint256[] memory rungs, uint256 trial, string memory name, uint16[] memory f, CurriculumGate memory g)
        internal
        returns (uint32)
    {
        WorldRegistry.ModeSpec memory none;
        WorldRegistry.DailiesTerms memory off;
        return reg.registerWorldFull(rungs, trial, 400, 100, 60, name, none, off, f, g);
    }

    function _w1Rungs() internal returns (uint256[] memory rungs) {
        rungs = new uint256[](3);
        rungs[0] = fam.draw(1, TURNS, 16);
        rungs[1] = fam.draw(1, J3, 25);
        rungs[2] = fam.draw(1, GOO, 9);
    }

    function _fams() internal pure returns (uint16[] memory f) {
        f = new uint16[](3);
        (f[0], f[1], f[2]) = (FLOW | TURNS, FLOW | J3, FLOW | GOO);
    }

    function _pools() internal {
        fam.buildPool(1, TURNS);
        fam.buildPool(1, J3);
        fam.buildPool(1, GOO);
    }

    // ------------------------------------------------------- FamilyTracks
    function test_family_draws_pools_and_registry_rungs() public {
        uint256 id = fam.draw(1, TURNS, 16);
        (uint8 w, uint8 h,, bytes memory tiles,,) = tm.getTrack(id);
        (uint8 fw, uint8 fh, bytes memory ft) = FlowTracks.tiles(TURNS, 16);
        assertEq(keccak256(abi.encodePacked(w, h, tiles)), keccak256(abi.encodePacked(fw, fh, ft)), "the W1 TURNS lesson, tile for tile");
        uint256 n0 = tm.trackCount();
        assertEq(fam.draw(1, TURNS, 16), id, "cached");
        assertEq(tm.trackCount(), n0, "no second registration");
        assertTrue(fam.isDraw(id));
        (bool ex, uint8 f, uint8 k, uint32 s) = fam.drawOf(id);
        assertTrue(ex);
        assertEq(f, 1);
        assertEq(k, TURNS);
        assertEq(s, 16);
        vm.expectRevert(abi.encodeWithSelector(FamilyTracks.BadFamily.selector, uint8(1), uint8(5)));
        fam.draw(1, 5, 0); // a hurdle kind is not FLOW
        vm.expectRevert(abi.encodeWithSelector(FamilyTracks.BadFamily.selector, uint8(5), uint8(1)));
        fam.draw(5, 1, 0); // delivery takes kind 0
        vm.expectRevert(abi.encodeWithSelector(FamilyTracks.BadFamily.selector, uint8(7), uint8(0)));
        fam.draw(7, 0, 0);

        // canonical pool: 8 tile-distinct draws from seed 100, built once
        uint256[] memory pool = fam.buildPool(1, TURNS);
        assertEq(pool.length, 8);
        for (uint256 i; i < 8; i++) {
            for (uint256 j; j < i; j++) {
                assertTrue(CurriculumLib.tileHash(tm, pool[i]) != CurriculumLib.tileHash(tm, pool[j]), "distinct");
            }
        }
        (, uint256 first) = fam.drawIdOf(1, TURNS, 100);
        assertEq(pool[0], first, "pool = draws from POOL_SEED0");
        n0 = tm.trackCount();
        uint256[] memory again = fam.buildPool(1, TURNS);
        assertEq(again.length, 8);
        assertEq(again[7], pool[7]);
        assertEq(tm.trackCount(), n0, "idempotent");
        assertEq(fam.poolOf(1, J3).length, 0, "unbuilt");
        assertEq(fam.buildPool(1, 1).length, 6, "a family with fewer layouts keeps what exists (FLOW J1: 6)");

        // the registry accepts draws as RUNGS from anyone (public content)...
        uint256 trial = _publish(bob, 20);
        uint256[] memory rungs = _w1Rungs();
        vm.prank(bob);
        uint32 world = reg.registerWorld(rungs, trial, 400, 100, 60, "bob's family world");
        (, uint256[] memory got,,,,,,) = reg.worldSpec(world);
        assertEq(got[2], rungs[2]);
        // ...but not a track that is neither a draw nor the registrant's own
        uint256 alien = _publish(alice, 21);
        uint256[] memory bad = _one(alien);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.NotPublisher.selector, alien));
        reg.registerWorld(bad, trial, 400, 100, 60, "stolen");
        (uint8 tw, uint8 th, bytes memory tt) = FlowTracks.tiles(GOO, 50);
        uint256 raw = tm.addTrack(tw, th, tt); // registered, but not through FamilyTracks
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.NotPublisher.selector, raw));
        reg.registerWorld(_one(raw), trial, 400, 100, 60, "raw");
        vm.expectRevert(WorldRegistry.NotDeployer.selector);
        reg.setFamilyTracks(IFamilyDraws(address(fam))); // set-once
    }

    /// Integration 2026-10-04: DELIVERY / FARM expose the W5 / W6 flow-convention
    /// kinds (FlowTracks 22-26, campaign-trials.md §23-§24) besides kind 0 (the
    /// daily-maze family): (DELIVERY, DSLOW, 0) is the W5 DSLOW lesson tile for
    /// tile (WorldBuilder W5_SLOW_SEED 0), (FARM, FFIELD, 0) the W6 field lesson
    /// (ContentBuilder FARM_FIELD_SEED 0); kind 0 stays WorldFamilyGen.generate.
    function test_family_w5_w6_flow_kinds() public {
        uint8[5] memory fams = [5, 5, 5, 6, 6];
        uint8[5] memory kinds = [
            FlowTracks.KIND_DSLOW, FlowTracks.KIND_DLANE, FlowTracks.KIND_DTRIAL, FlowTracks.KIND_FFIELD, FlowTracks.KIND_FTRIAL
        ];
        for (uint256 i; i < 5; i++) {
            assertTrue(fam.validKind(fams[i], kinds[i]));
            uint256 id = fam.draw(fams[i], kinds[i], 0);
            (uint8 w, uint8 h,, bytes memory tiles,,) = tm.getTrack(id);
            (uint8 fw, uint8 fh, bytes memory ft) = FlowTracks.tiles(kinds[i], 0);
            assertEq(keccak256(abi.encodePacked(w, h, tiles)), keccak256(abi.encodePacked(fw, fh, ft)), "the W5 / W6 lesson, tile for tile");
        }
        assertEq(fam.buildPool(5, FlowTracks.KIND_DSLOW).length, 8, "a full W5 probe pool");
        // kind 0 is still the daily-maze family (a DTRIAL draw of a hashed seed)
        (uint8 dw, uint8 dh, bytes memory dt) = fam.tilesOf(5, 0, 7);
        (bytes memory gt, uint8 gw, uint8 gh,) = WorldFamilyGen.generate(5, 7);
        assertEq(keccak256(abi.encodePacked(dw, dh, dt)), keccak256(abi.encodePacked(gw, gh, gt)), "kind 0 = WorldFamilyGen");
        // the kinds stay per family
        assertFalse(fam.validKind(5, FlowTracks.KIND_FFIELD));
        assertFalse(fam.validKind(6, FlowTracks.KIND_DSLOW));
        assertFalse(fam.validKind(6, 1));
        vm.expectRevert(abi.encodeWithSelector(FamilyTracks.BadFamily.selector, uint8(6), FlowTracks.KIND_DTRIAL));
        fam.draw(6, FlowTracks.KIND_DTRIAL, 0);
        vm.expectRevert(abi.encodeWithSelector(FamilyTracks.BadFamily.selector, uint8(1), FlowTracks.KIND_DSLOW));
        fam.draw(1, FlowTracks.KIND_DSLOW, 0);
    }

    // -------------------------------------------------------- arm guards
    /// The gate is armed INSIDE the registration tx (owner ruling 2026-10-04):
    /// the same bounds as before (BadGate / NoPool), a revert unwinds the whole
    /// registration, only the registry may arm, an IG entry cannot register
    /// ungated, and a plain world may opt out (probeRaces 0, no families).
    function test_gate_armed_at_registration_guards() public {
        uint256 trial = _publish(alice, 20);
        uint256[] memory rungs = _w1Rungs();
        fam.buildPool(1, TURNS);
        fam.buildPool(1, J3);
        uint16[] memory f = _fams();
        CurriculumGate memory g = _gate();
        uint32 n0 = reg.worldCount();

        uint16[] memory two = new uint16[](2);
        vm.startPrank(alice);
        vm.expectRevert(CommunityCampaign.BadGate.selector);
        _full(rungs, trial, "gated", two, g);
        CurriculumGate memory bg = _gate();
        bg.probeMultBps = 9_999; // below the optimal time
        vm.expectRevert(CommunityCampaign.BadGate.selector);
        _full(rungs, trial, "gated", f, bg);
        bg = _gate();
        bg.alphaAfterPpm = 6_251; // above the youth alpha
        vm.expectRevert(CommunityCampaign.BadGate.selector);
        _full(rungs, trial, "gated", f, bg);
        bg = _gate();
        bg.probeRaces = 17;
        vm.expectRevert(CommunityCampaign.BadGate.selector);
        _full(rungs, trial, "gated", f, bg);
        bg.probeRaces = 0; // families without a gate
        vm.expectRevert(WorldRegistry.BadCurriculum.selector);
        _full(rungs, trial, "gated", f, bg);
        vm.expectRevert(abi.encodeWithSelector(CommunityCampaign.NoPool.selector, FLOW | GOO));
        _full(rungs, trial, "gated", f, g); // GOO's pool is not built yet
        vm.stopPrank();
        assertEq(reg.worldCount(), n0, "a refused curriculum unwinds the registration");
        fam.buildPool(1, GOO);
        vm.prank(alice);
        uint32 w = _full(rungs, trial, "gated", f, g);

        // only the registry arms, once
        vm.prank(alice);
        vm.expectRevert(CommunityCampaign.NotRegistry.selector);
        cc.armAtRegistration(w, f, g);
        vm.prank(address(reg));
        vm.expectRevert(CommunityCampaign.AlreadySet.selector);
        cc.armAtRegistration(w, f, g);
        vm.expectRevert(WorldRegistry.NotDeployer.selector);
        reg.setCurriculumArm(ICurriculumArm(address(cc))); // set-once

        (CurriculumGate memory sg, uint16[] memory sf, uint64 selfMask) = cc.curriculumOf(w);
        assertEq(sg.probeRaces, 6);
        assertEq(sf[2], FLOW | GOO);
        assertEq(selfMask, 0);
        // THE TILE GUARD: GOO 9's tiles recur in the canonical GOO pool -> dropped
        assertEq(cc.probePoolOf(w, 0).length, 8);
        assertEq(cc.probePoolOf(w, 2).length, 7, "the pool draw equal to the GOO rung is dropped");
        uint256[] memory gp = cc.probePoolOf(w, 2);
        bytes32 rh = CurriculumLib.tileHash(tm, rungs[2]);
        for (uint256 i; i < gp.length; i++) {
            assertTrue(CurriculumLib.tileHash(tm, gp[i] >> 16) != rh, "no probe re-runs a rung");
            (uint8 pw, uint8 ph,, bytes memory pt,, bytes memory ps) = tm.getTrack(gp[i] >> 16);
            assertEq(uint16(gp[i]), CurriculumLib.optimalTicks(pw, ph, pt, ps), "packed with its optimal time");
        }

        // an IG ENTRY cannot register ungated (the gate is mandatory there)
        uint256 t3 = _publish(carol, 22);
        vm.prank(carol);
        uint32 o = reg.registerOpenWorld(t3, 400, 100, 60, "open");
        CurriculumGate memory none;
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadCurriculum.selector);
        reg.registerEntryWorld(o, rungs, "ungated", new uint16[](0), none);
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadCurriculum.selector);
        reg.registerEntryWorld(o, rungs, "ungated", f, none);
        vm.prank(alice);
        uint32 e = reg.registerEntryWorld(o, rungs, "gated entry", f, g);
        (sg,,) = cc.curriculumOf(e);
        assertEq(sg.probeRaces, 6, "armed in the registration tx");

        // a registry with no arming hook refuses gated registrations
        WorldRegistry bare = new WorldRegistry(shop, IERC20(address(0)), address(0));
        uint256[] memory own = _one(_publish(alice, 23));
        WorldRegistry.ModeSpec memory ms;
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadCurriculum.selector);
        bare.registerWorldFull(own, trial, 400, 100, 60, "x", ms, _noDailies(), new uint16[](1), g);

        // an UNGATED plain world (opt-out) is unchanged: any rung, any count, the Trial open
        uint256 t2 = _publish(alice, 21);
        vm.prank(alice);
        uint32 w2 = _full(rungs, t2, "ungated", new uint16[](0), none);
        uint256 pet = _pet(bob, rungs[0], 1);
        vm.prank(bob);
        cc.budFromPet(w2, 0, pet, 1);
        vm.prank(bob);
        cc.train(w2, 0, 2, 16);
        vm.prank(bob);
        cc.train(w2, 0, 2, 16);
        (uint64 grad, uint64 trainable,,,, bool open) = cc.rungState(bob, w2, 0);
        assertEq(grad, 0);
        assertEq(trainable, 0);
        assertTrue(open);
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.NotGated.selector);
        cc.probe(w2, 0, 0);
    }

    function _noDailies() internal pure returns (WorldRegistry.DailiesTerms memory d) {}

    /// THE FRONT-RUN GRIEF IS GONE (the reason for the 2026-10-04 ruling): with
    /// a separate arm tx, anyone could bud and train ONE race on a fresh entry
    /// before its creator armed it, and the arm then reverted WorldInPlay —
    /// the entry stayed ungated forever. Now the entry is gated from its first
    /// block: the very first bud is under the stop rule and the Trial lock.
    function test_entry_gated_from_its_first_block() public {
        uint256 t = _publish(carol, 20);
        vm.prank(carol);
        uint32 o = reg.registerOpenWorld(t, 400, 100, 60, "boss");
        uint256[] memory rungs = _w1Rungs();
        _pools();
        vm.prank(alice);
        uint32 e = reg.registerEntryWorld(o, rungs, "A", _fams(), _gate());
        // the griefer acts in the very next tx
        uint256 pet = _pet(bob, rungs[0], 1);
        vm.startPrank(bob);
        cc.budFromPet(e, 0, pet, 1);
        vm.expectRevert(CommunityCampaign.TrialLocked.selector);
        cc.commitGhostTrial(e, 0);
        vm.expectRevert(CommunityCampaign.RungLocked.selector);
        cc.train(e, 0, 2, 1);
        cc.train(e, 0, 0, 16);
        vm.expectRevert(CommunityCampaign.ProbeDue.selector);
        cc.train(e, 0, 0, 1);
        vm.stopPrank();
        (CurriculumGate memory sg,,) = cc.curriculumOf(e);
        assertEq(sg.probeRaces, 6, "still gated");
    }

    // ------------------------------------------------------------- SELF
    /// A SELF rung (a fixed Workshop track, no family): its pool is the rung
    /// itself, probed on held-out seeds; passing locks it (stop before
    /// overfitting), and the Trial opens.
    function test_self_rung_probe_locks_and_opens_the_trial() public {
        uint256 rung = _publish(alice, 0);
        uint256 trial = _publish(alice, 20);
        CurriculumGate memory g = _gate();
        g.probeMultBps = 50_000; // 5.00x of QMGOO's optimum (the IGBase calibration)
        vm.prank(alice);
        uint32 w = _full(_one(rung), trial, "self", new uint16[](1), g);
        (,, uint64 selfMask) = cc.curriculumOf(w);
        assertEq(selfMask, 1);
        uint256[] memory pool = cc.probePoolOf(w, 0);
        assertEq(pool.length, 1);
        assertEq(pool[0] >> 16, rung, "SELF: the rung track itself");

        uint256 pet = _pet(bob, rung, 64);
        vm.prank(bob);
        cc.budFromPet(w, 0, pet, 3);
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.TrialLocked.selector);
        cc.trial(w, 0);
        bool gr;
        for (uint256 k; k < 6 && !gr; k++) {
            _train(bob, w, 0, 16); // trains 16, then probes (the gated helper)
            (uint64 gm,,,,,) = cc.rungState(bob, w, 0);
            gr = gm & 1 != 0;
        }
        assertTrue(gr, "the raised bud graduates its SELF rung");
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.RungGraduated.selector);
        cc.train(w, 0, 0, 1);
        (uint64 grad,,,,, bool open) = cc.rungState(bob, w, 0);
        assertEq(grad, 1);
        assertTrue(open);
        vm.prank(bob);
        cc.trial(w, 0); // opens (pass or not)
    }

    // ------------------------------------------- IG entry: public family rungs
    /// Family draws are public content: two entries using the same draws both
    /// enroll (no CopiedRung); the copy guard still covers Workshop rungs and
    /// the trial.
    function test_entries_share_family_rungs() public {
        uint256 t = _publish(carol, 20);
        vm.prank(carol);
        uint32 o = reg.registerOpenWorld(t, 400, 100, 60, "boss");
        InvertedGhost.GhostSpec memory s;
        s.multipleBps = 50_000;
        InvertedGhost.Terms memory terms;
        vm.prank(carol);
        ig.postChallenge(o, s, terms);
        uint256[] memory rungs = _w1Rungs();
        _pools();
        vm.prank(alice);
        uint32 a = reg.registerEntryWorld(o, rungs, "A", _fams(), _gate());
        vm.prank(dave);
        uint32 d = reg.registerEntryWorld(o, rungs, "D", _fams(), _gate());
        ig.enroll(a);
        ig.enroll(d);
        assertTrue(ig.enrolled(d) && !ig.copied(a) && !ig.copied(d), "public draws claim nothing");
    }

    // ------------------------------------------------- end to end (NN, §12)
    function _founder(uint256 line) internal returns (uint256 carId) {
        string[3] memory names = ["ladder", "ring", "balanced"];
        carId = 0x57A00001 + line;
        string memory json = vm.readFile("script/data/genesis-stars.json");
        string[] memory raw = vm.parseJsonStringArray(json, string.concat(".", names[line], ".words"));
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(carId, 2, 1);
        engine.setNNBrainWeights(carId, words);
    }

    /// The §12 IG (world 1) + GATED entry (world 2), a Genesis ring-line
    /// starter (seed 700) under the documented protocol — the twin's held-out
    /// run: rung races 16 / 176 / 48 (240), one life. Then the ghost trial.
    function test_gated_ig_entry_end_to_end_nn() public {
        (uint8 tw, uint8 th, bytes memory tt) = IGMiniTrial.tiles();
        vm.prank(carol);
        uint256 idx = shop.publish(tw, th, tt, bytes32("ig mini trial"));
        (Workshop.Entry memory e,) = shop.get(idx);
        vm.prank(carol);
        uint32 o = reg.registerOpenWorld(e.trackId, 400, 100, 100, "IG");
        InvertedGhost.GhostSpec memory s;
        s.multipleBps = 13_000;
        InvertedGhost.Terms memory terms;
        vm.prank(carol);
        ig.postChallenge(o, s, terms);
        (uint16 best,, uint16 bar) = ig.ghostDifficulty(o);
        assertEq(best, 20, "the mini-trial's optimal time");
        assertEq(bar, 26, "1.30x");
        _pools();
        uint256[] memory rungs = _w1Rungs(); // (draw first: a prank binds the NEXT external call)
        uint16[] memory f = _fams();
        CurriculumGate memory g = _gate();
        vm.prank(alice);
        uint32 entry = reg.registerEntryWorld(o, rungs, "W1 lessons, gated", f, g); // armed in this tx
        assertEq(entry, 2);
        ig.enroll(entry);

        address p = address(uint160(uint256(keccak256(abi.encodePacked("IGGate.player", uint256(1), uint256(700))))));
        uint256 pet = petNFT.mint(p);
        CampaignLib.bud(engine, _founder(1), pet, uint32(uint256(keccak256(abi.encodePacked("PathSim.genesis", uint256(1), uint256(700))))));
        bytes32 petBefore = _brainHash(pet);
        vm.prank(p);
        cc.budFromPet(entry, 0, pet, uint32(uint256(keccak256(abi.encodePacked("IGGate.walk", uint32(2), uint256(1), uint256(700), uint256(0))))));

        // THE LOCKS before anything graduated
        vm.startPrank(p);
        vm.expectRevert(CommunityCampaign.TrialLocked.selector);
        cc.commitGhostTrial(entry, 0);
        vm.expectRevert(CommunityCampaign.RungLocked.selector);
        cc.train(entry, 0, 1, 16);
        cc.train(entry, 0, 0, 16);
        vm.expectRevert(CommunityCampaign.ProbeDue.selector); // the stop rule: 16 since the last probe
        cc.train(entry, 0, 0, 1);
        vm.stopPrank();

        uint32[3] memory want = [uint32(16), 176, 48];
        uint32 spent;
        for (uint256 r; r < 3; r++) {
            uint32 onRung = r == 0 ? 16 : 0;
            bool gr;
            if (r == 0) {
                vm.prank(p);
                (, gr,,) = cc.probe(entry, 0, 0);
            }
            while (!gr) {
                vm.prank(p);
                cc.train(entry, 0, r, 16);
                onRung += 16;
                vm.prank(p);
                (, gr,,) = cc.probe(entry, 0, r);
                assertLe(onRung, 800, "within the cap");
            }
            assertEq(onRung, want[r], "the twin's race count");
            spent += onRung;
            (uint64 grad, uint64 trainable,,,,) = cc.rungState(p, entry, 0);
            assertEq(grad, uint64((1 << (r + 1)) - 1), "graduated in order");
            if (r < 2) assertEq(trainable, uint64(1 << (r + 1)), "only the next rung trains");
            vm.prank(p);
            vm.expectRevert(CommunityCampaign.RungGraduated.selector); // locked: stop before overfitting
            cc.train(entry, 0, r, 1);
        }
        assertEq(spent, 240);

        // every rung graduated -> the ghost trial opens; free retries
        bool cert;
        for (uint256 a; a < 5 && !cert; a++) {
            vm.prank(p);
            cc.commitGhostTrial(entry, 0);
            (,, uint64 tb,,) = cc.budDetail(p, entry, 0);
            vm.roll(uint256(tb) + 1);
            (,,, cert) = cc.settleGhostTrial(p, entry, 0);
        }
        assertTrue(cert, "the gated NN bud beats the TIME_BAR ghost");
        (,,,,,,,, uint32 we, address wp,,) = ig.challengeInfo(o);
        assertEq(we, entry, "the gated entry wins the IG");
        assertEq(wp, p);
        assertEq(_brainHash(pet), petBefore, "the pet's own brain was never written");
    }
}
