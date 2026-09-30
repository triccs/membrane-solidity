// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MirrorChapter} from "../src/MirrorChapter.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

/// M5 "Signs & mirrors" chapter — unit tests (default profile, fast).
///
/// The mirror-pair track builder is a verbatim port of Gate3FinalSim /
/// CurriculumM5Sim (_buildSignposts + a uniform-side wrapper), so the geometry
/// under test is exactly the measured signpost family: channel-painted correct
/// corridor, flag-aliased junctions, +2-tick wrong-side detour. Tabular pets
/// are used throughout: they are BLIND to the realm channel (finding #26), so a
/// tabular pet can only ever ace ONE member of a true mirror pair — the clean
/// discriminator for the both-mirrors quality gate.
contract MirrorChapterTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MirrorChapter mc;
    MockCDT cdt;
    address constant REV = address(0xD15);

    uint256 rung;       // rookie — the world's single easy curriculum rung
    uint256 trialTrack; // rookie re-added: never-trained-by-id, certifiable
    uint32 w1;          // rootable entry world
    uint256 petId;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        cdt = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), REV);
        mc = new MirrorChapter(engine, wc);
        engine.setCaller(address(wc), true);
        engine.setCaller(address(mc), true);
        engine.setGame(address(this)); // the test trains discriminating pets directly

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rung = tm.addTrack(w, h, tiles);
        (uint8 pw, uint8 ph, bytes memory pt) = TrackData.ROOKIE_PAVED();
        trialTrack = tm.addTrack(pw, ph, pt); // tile-distinct trial
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        w1 = wc.registerWorld(rungs, trialTrack, true);

        petId = petNFT.mint(address(this));
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(wc), type(uint256).max);
    }

    // ---- track builders (ported from Gate3FinalSim / CurriculumM5Sim) -------

    function _set(bytes memory t, uint256 ww, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * ww + x] = bytes1(b);
    }

    /// v3 signpost geometry generalized to nJ junctions (stride 7): correct
    /// corridor straight + channel-painted (ext-plane channel 0); wrong side =
    /// 3-cell stem then a +2-tick detour jog. Junctions flag-aliased.
    function _buildSignposts(uint8 nJ, uint8[] memory corrLeft) internal returns (uint256 id) {
        uint8 ww = 7;
        uint8 hh = uint8(4 + uint256(nJ) * 7);
        bytes memory t = new bytes(uint256(ww) * uint256(hh));
        bytes memory plane = new bytes(uint256(ww) * uint256(hh) * 2);
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, ww, 3, 1, 0x18); // start
        uint256 R = 2;
        for (uint256 j; j < nJ; j++) {
            _set(t, ww, 3, R, 0x10); // junction
            (uint256 cx, uint256 wx) = corrLeft[j] == 1 ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            uint256 ox = wx == 2 ? 1 : 5;
            for (uint256 r = R; r <= R + 6; r++) {
                _set(t, ww, cx, r, 0x10); // correct corridor
                plane[(r * ww + cx) * 2] = 0x01; // channel 0 marks it
            }
            for (uint256 r = R; r <= R + 2; r++) {
                _set(t, ww, wx, r, 0x10); // wrong stem
            }
            for (uint256 r = R + 2; r <= R + 6; r++) {
                _set(t, ww, ox, r, 0x10); // detour jog
            }
            _set(t, ww, wx, R + 6, 0x10); // jog re-entry
            _set(t, ww, 3, R + 6, 0x10); // rejoin
            R += 7;
        }
        _set(t, ww, 3, R, 0x14); // finish
        id = tm.addRealmTrack(ww, hh, t, plane);
    }

    /// A true mirror pair: identical geometry, correct side flipped L<->R (and
    /// the realm channel with it). Uniform sides -> a blind fixed-turn pet is
    /// all-right or all-wrong on a given member (the clean mirror-pair idiom).
    function _mirrorPair(uint8 nJ) internal returns (uint256 L, uint256 R) {
        uint8[] memory cl = new uint8[](nJ);
        for (uint256 j; j < nJ; j++) cl[j] = 1; // correct-left
        L = _buildSignposts(nJ, cl);
        for (uint256 j; j < nJ; j++) cl[j] = 0; // correct-right (mirror)
        R = _buildSignposts(nJ, cl);
    }

    // ---- direct engine training / probing (test is an engine caller) -------

    function trainDirect(uint256 id, uint256 trk, uint32 seedBase, uint32 s0, uint32 n) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = s0; s < s0 + n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = engine.brainKind(id) == 0 ? 100_000 : 6_250;
            cfg.nnExtInputs = true;
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    /// Gated training: drill blocks of 40 until the member FINISHES, then stop.
    /// Gating (not a fixed count) is load-bearing here — D7 charges a forward
    /// +back oscillation net +1, a positive-reward cycle that OVERtrained brains
    /// lock onto (more training => worse racing, see QRaceEngine D7), so a large
    /// fixed count DNFs even the trained member. The sims gate the same way.
    function trainUntilFinish(uint256 id, uint256 trk, uint32 seedBase, uint32 cap) external returns (uint32 r) {
        while (r < cap) {
            this.trainDirect(id, trk, seedBase, r, 40);
            r += 40;
            if (this.probeMean(id, trk) < 1000) break; // finishes: freeze here
        }
    }

    /// The same exam MirrorChapter._examMean runs (eps 4, DNF 100, 8 races,
    /// fixed seed draw), so a probe here equals passChapter's internal measure.
    function probeMean(uint256 id, uint256 trk) external returns (uint32 mx10) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint32 total;
        for (uint32 r; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4;
            cfg.seed = 70_000 + r * 977;
            cfg.nnExtInputs = true;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, cfg);
            total += fin ? steps : 100;
        }
        mx10 = total * 10 / 8;
    }

    function _twoPairs(uint256 a0, uint256 b0, uint256 a1, uint256 b1)
        internal
        pure
        returns (uint256[] memory A, uint256[] memory B)
    {
        A = new uint256[](2);
        B = new uint256[](2);
        A[0] = a0; B[0] = b0; // trainable deck
        A[1] = a1; B[1] = b1; // held-out exam pair (last index)
    }

    // ------------------------------------------------------------- tests ----

    /// Registration guards: owner-only, pair-length match, >=2 pairs, nonzero bar.
    function test_register_guards() public {
        (uint256 tL, uint256 tR) = _mirrorPair(2);
        (uint256 eL, uint256 eR) = _mirrorPair(2);
        (uint256[] memory A, uint256[] memory B) = _twoPairs(tL, tR, eL, eR);

        // owner-only
        vm.prank(address(0xBEEF));
        vm.expectRevert(MirrorChapter.NotOwner.selector);
        mc.registerChapter(w1, A, B, 200);

        // pair-length mismatch
        uint256[] memory shortB = new uint256[](1);
        shortB[0] = eR;
        vm.expectRevert(MirrorChapter.PairLenMismatch.selector);
        mc.registerChapter(w1, A, shortB, 200);

        // too few pairs (need >=2: a deck + a held-out)
        uint256[] memory oneA = new uint256[](1);
        uint256[] memory oneB = new uint256[](1);
        oneA[0] = tL; oneB[0] = tR;
        vm.expectRevert(MirrorChapter.TooFewPairs.selector);
        mc.registerChapter(w1, oneA, oneB, 200);

        // zero bar
        vm.expectRevert(MirrorChapter.ZeroBar.selector);
        mc.registerChapter(w1, A, B, 0);

        // happy path
        uint32 cid = mc.registerChapter(w1, A, B, 200);
        assertEq(cid, 1);
        (uint256[] memory gA, , uint32 bar, bool live, uint256 evalIdx) = mc.chapterInfo(cid);
        assertEq(gA.length, 2);
        assertEq(bar, 200);
        assertTrue(live);
        assertEq(evalIdx, 1, "held-out pair is the last index");
    }

    /// Alternating flash-card training on a TRAINABLE pair happy path, plus the
    /// held-out-pair-not-trainable guard.
    function test_alternating_training() public {
        (uint256 tL, uint256 tR) = _mirrorPair(2);
        (uint256 eL, uint256 eR) = _mirrorPair(2);
        (uint256[] memory A, uint256[] memory B) = _twoPairs(tL, tR, eL, eR);
        uint32 cid = mc.registerChapter(w1, A, B, 200);

        wc.budFromPet(w1, 0, petId, 4242); // tabular bud
        (,,,, uint256 carId) = wc.budInfo(address(this), w1, 0);

        // drill the trainable pair (alternating A/B per race under the hood)
        mc.trainChapter(cid, w1, 0, 0, 16);
        mc.trainChapter(cid, w1, 0, 0, 16);
        assertEq(mc.chapterRaces(address(this), cid, w1, 0), 32, "chapter-local counter advances");

        // the training actually mutated the shared bud brain
        (uint32[] memory hashes,) = engine.getBrain(carId);
        assertGt(hashes.length, 0, "flash cards populated the bud's Q-table");

        // the held-out exam pair (index 1) is NEVER trainable
        vm.expectRevert(MirrorChapter.BadPair.selector);
        mc.trainChapter(cid, w1, 0, 1, 8);

        // train cap and bad slot
        vm.expectRevert(MirrorChapter.TooManyRaces.selector);
        mc.trainChapter(cid, w1, 0, 0, 17);
        vm.expectRevert(MirrorChapter.BadSlot.selector);
        mc.trainChapter(cid, w1, 9, 0, 1);

        // no bud in an empty slot
        vm.expectRevert(MirrorChapter.NoBud.selector);
        mc.trainChapter(cid, w1, 3, 0, 1);
    }

    /// The plasticity guard: a CERTIFIED bud can never be chapter-trained
    /// (finding #19 — every post-certification TD regime destroys the
    /// certified property), mirroring WorldCampaign's own guard.
    function test_certified_bud_guard() public {
        (uint256 tL, uint256 tR) = _mirrorPair(2);
        (uint256 eL, uint256 eR) = _mirrorPair(2);
        (uint256[] memory A, uint256[] memory B) = _twoPairs(tL, tR, eL, eR);
        uint32 cid = mc.registerChapter(w1, A, B, 200);

        // raise a bud on the easy world rung and certify it
        wc.budFromPet(w1, 0, petId, 4242);
        for (uint32 done; done < 240; done += 16) {
            wc.train(w1, 0, 0, 16);
        }
        (, bool cert) = wc.trial(w1, 0);
        assertTrue(cert, "raised tabular bud certifies on the easy trial");

        vm.expectRevert(MirrorChapter.BudIsCertified.selector);
        mc.trainChapter(cid, w1, 0, 0, 1);
    }

    /// passChapter requires BOTH mirrors under the bar — if EITHER member is
    /// over, the whole pair fails. A blind tabular pet (finding #26: it cannot
    /// read the realm channel) performs ASYMMETRICALLY across a true mirror
    /// pair: the flag-aliased junctions give it no consistent cross-member
    /// signal, so one member comes out faster than the other. Placing the bar
    /// at the FASTER member's mean leaves the slower member over the bar, so the
    /// pet fails the pair — exactly the both-under-bar gate finding #14 uses to
    /// separate readers from blind pets.
    function test_pass_requires_both_mirrors() public {
        (uint256 tL, uint256 tR) = _mirrorPair(2); // trainable deck (unused here)
        (uint256 eL, uint256 eR) = _mirrorPair(2); // held-out exam pair

        wc.budFromPet(w1, 0, petId, 111);
        (,,,, uint256 id) = wc.budInfo(address(this), w1, 0);
        this.trainUntilFinish(id, eL, 700, 600); // a blind tabular pet

        uint32 a = this.probeMean(id, eL);
        uint32 b = this.probeMean(id, eR);
        // aliased -> the pet cannot make the two members equal
        assertTrue(a != b, "blind pet is asymmetric across the true mirror pair");
        uint32 lo = a < b ? a : b;
        uint32 hi = a < b ? b : a;

        (uint256[] memory A, uint256[] memory B) = _twoPairs(tL, tR, eL, eR);
        // bar = the faster member's mean: the slower member is strictly over it
        uint32 cid = mc.registerChapter(w1, A, B, lo);

        (uint32 ma, uint32 mb, bool ok) = mc.passChapter(cid, w1, 0);
        assertEq(ma, a, "exam re-measures member A identically (deterministic)");
        assertEq(mb, b, "exam re-measures member B identically (deterministic)");
        assertFalse(ok, "one member over bar => the pair fails");
        assertFalse(mc.chapterPassed(address(this), cid, w1, 0), "no passed state stored on failure");
        // exactly one member cleared the bar, the other did not
        assertTrue((ma <= lo) != (mb <= lo), "one under, one over");
        assertEq(hi > lo, true);
    }

    /// passChapter PASS path: a pet genuinely good on BOTH members of the
    /// held-out pair clears the bar, stores passed state, and emits. The pair
    /// here is a 0-junction (sign-free) mirror pair so a competent pet aces
    /// both without needing a slow-to-emerge channel reader — this isolates the
    /// contract's both-under-bar / storage / event mechanic (the reading
    /// discrimination itself is proven by test_pass_requires_both_mirrors).
    function test_pass_both_under_bar() public {
        (uint256 tL, uint256 tR) = _mirrorPair(2); // trainable deck (unused)
        (uint256 eL, uint256 eR) = _mirrorPair(0); // sign-free held-out pair

        wc.budFromPet(w1, 0, petId, 333);
        (,,,, uint256 id) = wc.budInfo(address(this), w1, 0);
        this.trainDirect(id, eL, 500, 0, 80); // learn to finish the trivial corridor

        uint32 mA = this.probeMean(id, eL);
        uint32 mB = this.probeMean(id, eR);
        assertEq(mA, mB, "identical geometry -> identical means");
        uint32 bar = mA == 0 ? 10 : mA; // both means clear this bar

        (uint256[] memory A, uint256[] memory B) = _twoPairs(tL, tR, eL, eR);
        uint32 cid = mc.registerChapter(w1, A, B, bar);

        vm.expectEmit(true, true, true, true);
        emit MirrorChapter.ChapterPassed(address(this), cid, w1, 0, mA, mB, true);
        (uint32 a, uint32 b, bool ok) = mc.passChapter(cid, w1, 0);
        assertLe(a, bar);
        assertLe(b, bar);
        assertTrue(ok, "pet good on both members passes");
        assertTrue(mc.chapterPassed(address(this), cid, w1, 0), "passed state stored");
    }
}
