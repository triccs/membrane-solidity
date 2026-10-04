// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "../src/TrackManager.sol";
import {WorldBuilder} from "./WorldBuilder.sol";
import {WorldCampaign} from "../src/WorldCampaign.sol";
import {MirrorChapter} from "../src/MirrorChapter.sol";
import {WagerEscrow} from "../src/WagerEscrow.sol";
import {WorldRegistry, MS_WIN_EVENT_COUNT} from "../src/WorldRegistry.sol";
import {FlowTracks} from "./FlowTracks.sol";

/// @title ContentBuilder — the 2026-09-27 owner-ruled content, as registrable data
/// @notice Companion to script/WorldBuilder.sol (same split: a LIBRARY whose
///         internal functions run with the CALLER's msg.sender, shared by
///         script/RegisterWorlds.s.sol and the regression tests so the deploy
///         artifact and its tests can never diverge). Three content packs:
///
///   1. M5 "Signs & mirrors" CHAPTER (owner ruling #4, finding #26 /
///      movement-curriculum.md M5) — registered on MirrorChapter, BOUND to W1.
///      Deck pair 0 = Gate3FinalSim's 1-junction flash-card pair (unoL/unoR —
///      the pair finding #14's 102/102 readers were certified on); deck pairs
///      1-2 = CurriculumM5Sim's "mirror" family (salts 0x01, 0x02 — the two
///      M5-pool signposts, each completed to a TRUE mirror pair); the held-out
///      EXAM pair (last index) = a fresh-id 1-junction pair. Quality bar 115 —
///      MEASURED on exactly the 1J geometry (Gate3 test_g3mirror_probe: readers
///      102/102, blind ~102/~120). NO bar is claimed for the multi-junction
///      mirror family: finding #14 measured that reading does NOT compose past
///      1 junction and #26 found 0/6 readers there, so those pairs are
///      trainable deck content only, never the exam.
///   2. 8-PET VENUES (owner rulings #7/#8, finding #31, EightPetVenueSim):
///      GOOWEAVE, BOOSTGLIDE, PAIRMERGE (v2) byte-identical, with their
///      MEASURED operating point registered as WagerEscrow venue presets:
///      contentionMode 1 (merit-priority) + duelGame 1 (Lane Blotto) — the
///      sim's _evalCfg — and maxTicks 100 for A/B (worst-case 8-dud grind
///      12.6-14.1M) vs 60 for PAIRMERGE (14.0M; >15M at 100). Paid 8-pet races
///      = a WagerEscrow tournament on these tracks (BYTES entry, pot to top 3
///      at n>=7); nothing is registered anywhere FREE modes live.
///   3. FARM world W6 (owner ruling #10, research/coop-farming.md; rebuilt
///      2026-10-03 on the W1 FLOW convention, research/campaign-trials.md s23):
///      plots in 1-cell pockets EAST of the flow route's down runs (FlowTracks
///      KIND_FFIELD lesson + probe pool, KIND_FTRIAL pooled Trial), ripenTicks 1
///      (tend, step out, the plot is ripe and lit, step back in, harvest).
///      EVENT_COUNT on EV_HARVEST with TEAM SCORING (winEventTeam = team-sum
///      tally) and INDIVIDUAL credit (harvestTeam = false — owner ruling
///      2026-09-06 post-#47). The 2026-09-27 two-lane field (farmFieldTiles /
///      farmTrialTiles below, kept for the tests that race it) cost certified
///      buds W1 (1/60 kept, s19).
library ContentBuilder {
    // ------------------------------------------------------------ constants
    uint32 internal constant M5_QUALITY_BAR_X10 = 115; // MEASURED, 1J pair (finding #14)

    uint16 internal constant VENUE_TICKS_AB = 100;       // GOOWEAVE / BOOSTGLIDE (measured at 100)
    uint16 internal constant VENUE_TICKS_PAIRMERGE = 60; // PAIRMERGE elite tier (finding #31)
    uint8 internal constant VENUE_CONTENTION = 1;        // merit-priority (EightPetVenueSim._evalCfg)
    uint8 internal constant VENUE_DUEL = 1;              // Lane Blotto (EightPetVenueSim._evalCfg)

    /// W6 operating point (2026-10-03, research/campaign-trials.md s23): harvest
    /// reward (MEASURED on the flow pockets, calibration), ripen 1 tick (a pocket
    /// is tended on entry, ripe one tick later — the bud steps out and back in),
    /// a 44-tick budget (the Trial family's oracle work time is <= 39 ticks).
    int16 internal constant FARM_HARVEST_REWARD = 60;
    uint8 internal constant FARM_RIPEN = 1;
    uint16 internal constant FARM_TICKS = 44;
    uint16 internal constant FARM_DNF = 100;          // unused by EVENT_COUNT scoring; nonzero by contract
    /// The legacy single-track bar (unused once the pooled Trial is armed).
    uint32 internal constant FARM_TRIAL_BAR_X10 = 10;
    /// Per-race minimum harvests (probe races AND pooled Trial races): every
    /// draw has TWO pockets, so a race passes only if it harvested both.
    uint16 internal constant FARM_MIN_HARVESTS = 2;
    uint8 internal constant FARM_TRIAL_NEED = 6;
    uint256 internal constant FARM_FIELD_SEED = 0;
    uint8 internal constant FARM_PRIOR_EVERY = 8;
    uint8 internal constant FARM_RETAIN_RACES = 8;

    struct M5Result {
        uint256[4] pairsA; // [uno, mirror 0x01, mirror 0x02, EXAM uno']
        uint256[4] pairsB;
        uint32 chapterId;
    }

    struct VenueResult {
        uint256 gooweave;
        uint256 boostglide;
        uint256 pairmerge;
    }

    struct FarmResult {
        uint256 field;      // rung: the KIND_FFIELD lesson
        uint256 trial;      // the pooled Trial's first draw (the legacy single trial track)
        uint256 trialDraws; // pooled Trial size (KIND_FTRIAL draws no rung has)
        uint32 worldId;
    }

    // ================================================================ M5
    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) private pure {
        t[y * w + x] = bytes1(b);
    }

    /// Byte-for-byte port of Gate3FinalSim/CurriculumM5Sim._buildSignposts.
    function _buildSignposts(TrackManager tm, uint8 nJ, uint8[] memory corrLeft) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = uint8(4 + uint256(nJ) * 7);
        bytes memory t = new bytes(uint256(w) * uint256(h));
        bytes memory plane = new bytes(uint256(w) * uint256(h) * 2);
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18); // start
        uint256 R = 2;
        for (uint256 j; j < nJ; j++) {
            _set(t, w, 3, R, 0x10); // junction
            (uint256 cx, uint256 wx) = corrLeft[j] == 1 ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            uint256 ox = wx == 2 ? 1 : 5;
            for (uint256 r = R; r <= R + 6; r++) {
                _set(t, w, cx, r, 0x10); // correct corridor
                plane[(r * w + cx) * 2] = 0x01; // channel 0 marks it
            }
            for (uint256 r = R; r <= R + 2; r++) {
                _set(t, w, wx, r, 0x10); // wrong stem
            }
            for (uint256 r = R + 2; r <= R + 6; r++) {
                _set(t, w, ox, r, 0x10); // detour jog
            }
            _set(t, w, wx, R + 6, 0x10); // jog re-entry
            _set(t, w, 3, R + 6, 0x10); // rejoin
            R += 7;
        }
        _set(t, w, 3, R, 0x14); // finish
        id = tm.addRealmTrack(w, h, t, plane);
    }

    /// Byte-for-byte port of CurriculumM5Sim._buildMirror.
    function _buildMirror(TrackManager tm, uint8 salt, bool corrLeft) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("mirror", salt)));
        uint8 nJ = uint8(2 + rnd % 3);
        uint8[] memory cl = new uint8[](nJ);
        uint8 dir = corrLeft ? 1 : 0;
        for (uint256 j; j < nJ; j++) {
            cl[j] = dir;
        }
        id = _buildSignposts(tm, nJ, cl);
    }

    /// Gate3FinalSim's 1-junction flash-card pair (unoL correct-left, unoR
    /// correct-right).
    function _uno(TrackManager tm) internal returns (uint256 L, uint256 R) {
        uint8[] memory p1 = new uint8[](1);
        p1[0] = 1;
        L = _buildSignposts(tm, 1, p1);
        p1[0] = 0;
        R = _buildSignposts(tm, 1, p1);
    }

    /// Build the M5 mirror tracks and register the chapter on `mc`, bound to
    /// `world1Id` (W1 "Movement"). Caller must own TrackManager authoring and
    /// the MirrorChapter.
    function buildM5(TrackManager tm, MirrorChapter mc, uint32 world1Id) internal returns (M5Result memory r) {
        (r.pairsA[0], r.pairsB[0]) = _uno(tm);
        r.pairsA[1] = _buildMirror(tm, 0x01, true);
        r.pairsB[1] = _buildMirror(tm, 0x01, false);
        r.pairsA[2] = _buildMirror(tm, 0x02, true);
        r.pairsB[2] = _buildMirror(tm, 0x02, false);
        (r.pairsA[3], r.pairsB[3]) = _uno(tm); // held-out EXAM pair (fresh ids)
        uint256[] memory A = new uint256[](4);
        uint256[] memory B = new uint256[](4);
        for (uint256 i; i < 4; i++) {
            A[i] = r.pairsA[i];
            B[i] = r.pairsB[i];
        }
        r.chapterId = mc.registerChapter(world1Id, A, B, M5_QUALITY_BAR_X10);
    }

    // ============================================================ venues
    function _ch(bytes1 c) private pure returns (uint8 v) {
        if (c == "#") v = 0x11;         // wall
        else if (c == ".") v = 0x10;    // road
        else if (c == "S") v = 0x18;    // start
        else if (c == "F") v = 0x14;    // finish
        else if (c == "g") v = 0x12;    // goo (sticky)
        else if (c == "B") v = 0x30;    // boost (speed 3)
        else if (c == "p") v = 0x00;    // paint
        else if (c == "D") v = 0xD0;    // PLOT (farm)
        else revert("bad char");
    }

    function _grid(uint8 w, string[] memory r) private pure returns (bytes memory tiles) {
        tiles = new bytes(uint256(w) * r.length);
        for (uint256 y; y < r.length; y++) {
            bytes memory b = bytes(r[y]);
            require(b.length == w, "rowlen");
            for (uint256 x; x < w; x++) tiles[y * w + x] = bytes1(_ch(b[x]));
        }
    }

    /// Byte-identical to EightPetVenueSim._gooweave.
    function gooweaveTiles() internal pure returns (bytes memory) {
        string[] memory r = new string[](15);
        r[0]  = "#################";
        r[1]  = "#.S.#.S.#.S.#.S.#";
        r[2]  = "#.g.#.g.#.g.#.g.#";
        r[3]  = "#.g.#.g.#.g.#.g.#";
        r[4]  = "#.g.#.g.#.g.#.g.#";
        r[5]  = "#.g.#.g.#.g.#.g.#";
        r[6]  = "#...............#";
        r[7]  = "#FFFFFFFFFFFFFFF#";
        r[8]  = "#ppppppppppppppp#";
        r[9]  = "#pgp#pgp#pgp#pgp#";
        r[10] = "#pgp#pgp#pgp#pgp#";
        r[11] = "#pgp#pgp#pgp#pgp#";
        r[12] = "#pgp#pgp#pgp#pgp#";
        r[13] = "#pSp#pSp#pSp#pSp#";
        r[14] = "#################";
        return _grid(17, r);
    }

    /// Byte-identical to EightPetVenueSim._boostglide.
    function boostglideTiles() internal pure returns (bytes memory) {
        string[] memory r = new string[](15);
        r[0]  = "#################";
        r[1]  = "#.S.#.S.#.S.#.S.#";
        r[2]  = "#...#...#...#...#";
        r[3]  = "#...#...#...#...#";
        r[4]  = "#B#.#B#.#B#.#B#.#";
        r[5]  = "#...#...#...#...#";
        r[6]  = "#...............#";
        r[7]  = "#FFFFFFFFFFFFFFF#";
        r[8]  = "#ppppppppppppppp#";
        r[9]  = "#ppp#ppp#ppp#ppp#";
        r[10] = "#B#p#B#p#B#p#B#p#";
        r[11] = "#ppp#ppp#ppp#ppp#";
        r[12] = "#ppp#ppp#ppp#ppp#";
        r[13] = "#pSp#pSp#pSp#pSp#";
        r[14] = "#################";
        return _grid(17, r);
    }

    /// Byte-identical to EightPetVenueSim._pairmerge (v2, 3-wide merge boxes).
    function pairmergeTiles() internal pure returns (bytes memory) {
        string[] memory r = new string[](12);
        r[0]  = "#################";
        r[1]  = "#S#S#S#S#S#S#S#S#";
        r[2]  = "#.#.#.#.#.#.#.#.#";
        r[3]  = "#...#...#...#...#";
        r[4]  = "#...#...#...#...#";
        r[5]  = "#gg.#gg.#gg.#gg.#";
        r[6]  = "#...#...#...#...#";
        r[7]  = "#.gg#.gg#.gg#.gg#";
        r[8]  = "#...#...#...#...#";
        r[9]  = "#...#...#...#...#";
        r[10] = "#FFF#FFF#FFF#FFF#";
        r[11] = "#################";
        return _grid(17, r);
    }

    /// Add the three measured 8-start venues and register their measured
    /// operating points as write-once WagerEscrow venue presets. Caller must
    /// own TrackManager authoring and the WagerEscrow.
    function buildVenues(TrackManager tm, WagerEscrow escrow) internal returns (VenueResult memory v) {
        v.gooweave = tm.addTrack(17, 15, gooweaveTiles());
        v.boostglide = tm.addTrack(17, 15, boostglideTiles());
        v.pairmerge = tm.addTrack(17, 12, pairmergeTiles());
        escrow.registerVenue(v.gooweave, VENUE_TICKS_AB, VENUE_CONTENTION, VENUE_DUEL);
        escrow.registerVenue(v.boostglide, VENUE_TICKS_AB, VENUE_CONTENTION, VENUE_DUEL);
        escrow.registerVenue(v.pairmerge, VENUE_TICKS_PAIRMERGE, VENUE_CONTENTION, VENUE_DUEL);
    }

    // ============================================================== farm
    /// Byte-identical to Farm2Sim.rows(): two 1-wide dead-end plot lanes (x=2,
    /// x=8) off a top corridor; starts x=4,6; finish x=5 is a BFS anchor only.
    function farmFieldTiles() internal pure returns (bytes memory) {
        string[] memory r = new string[](8);
        r[0] = "###########";
        r[1] = "#...SFS...#";
        r[2] = "##D#####D##";
        r[3] = "##D#####D##";
        r[4] = "##D#####D##";
        r[5] = "##D#####D##";
        r[6] = "##D#####D##";
        r[7] = "###########";
        return _grid(11, r);
    }

    /// Trial field (fresh geometry, never a rung): the same shuttle idiom with
    /// the lanes moved to the OUTER columns (x=1, x=9) — a memorized "go to
    /// column 2/8" route finds wall; the plot-reading shuttle transfers.
    function farmTrialTiles() internal pure returns (bytes memory) {
        string[] memory r = new string[](8);
        r[0] = "###########";
        r[1] = "#...SFS...#";
        r[2] = "#D#######D#";
        r[3] = "#D#######D#";
        r[4] = "#D#######D#";
        r[5] = "#D#######D#";
        r[6] = "#D#######D#";
        r[7] = "###########";
        return _grid(11, r);
    }

    function farmMode() internal pure returns (WorldRegistry.ModeSpec memory m) {
        m.winCondition = MS_WIN_EVENT_COUNT;
        m.winEventClass = 2;        // QRaceEngine EV_HARVEST
        m.winEventTeam = true;      // TEAM scoring: team-sum harvest tally
        m.harvestReward = FARM_HARVEST_REWARD;
        m.harvestTeam = false;      // INDIVIDUAL credit (owner default post-#47)
        m.ripenTicks = FARM_RIPEN;
        m.tileClasses = hex"d0";    // PLOT
    }

    /// Build the farm tracks and register the farm world W6 (not rootable — buds
    /// branch in from a certified W1 bud: sources = W1), gate it (8 fresh
    /// KIND_FFIELD probe draws, >= FARM_MIN_HARVESTS each), pool its Trial (16
    /// KIND_FTRIAL draws, 6 of 8 races with >= FARM_MIN_HARVESTS) and arm W1
    /// lineage retention (1 race in 8 replays a W1 lesson, the Trial needs 8
    /// fresh W1 draws within the W1 probe bar). research/campaign-trials.md s23.
    function buildFarm(TrackManager tm, WorldCampaign wc, uint32 world1Id) internal returns (FarmResult memory f) {
        (uint8 w, uint8 h, bytes memory t) = FlowTracks.tiles(FlowTracks.KIND_FFIELD, FARM_FIELD_SEED);
        f.field = tm.addTrack(w, h, t);
        bytes32[] memory trained = new bytes32[](1);
        trained[0] = FlowTracks.hashOf(w, h, t);
        uint256[][] memory pools = new uint256[][](1);
        pools[0] = FlowTracks.distinctPool(
            tm, FlowTracks.KIND_FFIELD, WorldBuilder.PROBE_SEED0, WorldBuilder.PROBE_POOL, trained, 64
        );
        uint256[] memory trial = FlowTracks.distinctPool(
            tm, FlowTracks.KIND_FTRIAL, WorldBuilder.TRIAL_SEED0, WorldBuilder.TRIAL_POOL, trained, 64
        );
        f.trial = trial[0];
        f.trialDraws = trial.length;
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = f.field;
        f.worldId = wc.registerWorldMode(rungs, f.trial, false, FARM_TRIAL_BAR_X10, FARM_DNF, FARM_TICKS, farmMode());
        WorldCampaign.Gate memory g = WorldBuilder.gate();
        g.probeMultBps = FARM_MIN_HARVESTS;
        wc.setCurriculum(f.worldId, pools, new uint64[](0), g);
        wc.setTrialPool(f.worldId, trial, FARM_MIN_HARVESTS, FARM_TRIAL_NEED);
        wc.setRetention(f.worldId, FARM_PRIOR_EVERY, FARM_RETAIN_RACES);
        wc.setSources(f.worldId, uint64(1) << world1Id);
    }
}
