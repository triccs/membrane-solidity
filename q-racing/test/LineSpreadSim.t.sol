// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// LINE-SPREAD SIMULATION — research harness, not a regression test.
//
// Question: can track geometry create MULTIPLE near-optimal racing lines so
// that converged brains spread over distinct step counts / line choices,
// instead of all finding the one shared line (photo-finish-live.md appendix:
// LEGEND min-greedy = 20 for all 7 convergers; healthy-vs-healthy = coin flip)?
//
// Mechanism this design rests on (measured from source):
//  - stateHash is a 4-dir local-texture observation, <=625 states, no x/y
//    (QRaceEngine.sol:141-158). Two corridors with identical local texture are
//    the SAME state, so opposite optimal actions there contradict — symmetric
//    untextured layouts are unlearnable. Every alternate line must be
//    texture-distinct (goo/width/finish visibility) to own its Q-rows.
//  - progress reward shaping is BFS-from-finish (TrackManager.sol:77-93), so
//    strictly longer lines are dosed with -1/backward penalties near the start;
//    alternates must be near-equal in BFS length to stay attractors.
//  - training is always solo => always starts[0] (n=1 makes the D10 shuffle
//    the identity, QRaceEngine.sol:568-578). Multi-start training can be done
//    game-side by rotating single-start VARIANTS of the same track.
//
// Arms:
//  LEGEND       baseline, TrackData.LEGEND()          — expect 1 line, 1 minG.
//  VENTURI      1 start, textured 19-step north line vs 21-step south line.
//  TWIN-FROZEN  2 equidistant starts, disjoint corridors, training as-is
//               (start[0] only) — owner's-hypothesis arm, engine unchanged.
//  TWIN-ROTATE  same track, training alternates ONLY-A / ONLY-B variants.
//
// Pre-registered pass/fail (BEFORE first run):
//  VENTURI passes iff: >=2 distinct minGreedy or >=2 distinct fingerprints
//    among converged brains, AND aggregate fasterWins >= 60% over pairs with
//    gap >= 1 step, AND duds <= 5/10.
//  LEGEND expected: 1 minG value (20), 1 fingerprint, gap-0 pairs 44-53%.
//  TWIN-FROZEN expected: minG from start B elevated (>=+2 or DNF) vs start A
//    for >= half of converged brains; duel win rates ~50% regardless of gap.
//  TWIN-ROTATE expected: minG A and B both ~par(13) for converged; duds not
//    more than 2x the LEGEND arm.
//
// Run:  forge test --match-contract LineSpread -vv
// Output: parseable console lines  BRAIN / PAIR / SPREAD / GAPAGG

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

abstract contract LineSpreadBase is Test {
    TrackManager tm;
    QRaceEngine engine;

    uint16 constant BUDGET = 560;        // legend-tier reference budget
    uint16 constant DNF_STEPS = 100;     // maxTicks
    uint8 constant MEASURE_K = 15;
    uint16 constant DUEL_N = 60;
    uint32 constant CONVERGED_X10 = 400; // mean4 x10 below this = healthy

    uint256[] brainIds;
    mapping(uint256 => uint32) meanX10;
    mapping(uint256 => uint16) minG;     // primary-start min greedy steps
    mapping(uint256 => uint16) minGB;    // secondary-start (twin arms), else 0
    mapping(uint256 => uint32) fp;       // greedy line fingerprint (primary)

    function setUp() public virtual {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
    }

    // ---- ascii track builder ----------------------------------------------
    // '#'=wall 0x11  '.'=road 0x10  'S'=start 0x18  'F'=finish 0x14
    // 'g'=goo 0x12   'B'=boost 0x30
    function buildTiles(string[13] memory rows) internal pure returns (bytes memory tiles) {
        tiles = new bytes(13 * 13);
        for (uint256 y; y < 13; y++) {
            bytes memory r = bytes(rows[y]);
            require(r.length == 13, "row len");
            for (uint256 x; x < 13; x++) {
                bytes1 c = r[x];
                uint8 b;
                if (c == "#") b = 0x11;
                else if (c == ".") b = 0x10;
                else if (c == "S") b = 0x18;
                else if (c == "F") b = 0x14;
                else if (c == "g") b = 0x12;
                else if (c == "B") b = 0x30;
                else revert("bad char");
                tiles[y * 13 + x] = bytes1(b);
            }
        }
    }

    // ---- external phase helpers (fresh memory frame per call) -------------

    /// Reference schedule (FairnessSim mode 0): eps 90 -> 15, structured seeds.
    /// rotate: alternate trackA / trackB per episode (twin-rotate arm).
    function trainBrain(uint256 id, uint32 seedBase, uint256 trackA, uint256 trackB, bool rotate)
        external
    {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = 0; s < BUDGET; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 100_000;
            uint256 trk = (rotate && s % 2 == 1) ? trackB : trackA;
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    /// Mean steps over k solo races at eps 4 (DNF=100), x10.
    function measureMean(uint256 id, uint256 trackId) external returns (uint32 mx10) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint32 total;
        for (uint32 r = 0; r < MEASURE_K; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4;
            cfg.seed = 90_000 + r * 977;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trackId, cfg);
            total += fin ? steps : DNF_STEPS;
        }
        mx10 = total * 10 / MEASURE_K;
    }

    /// Min greedy steps over 5 seeds + line fingerprint (greedy, fixed seed).
    function measureGreedy(uint256 id, uint256 trackId) external returns (uint16 ming, uint32 lineFp) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        ming = 999;
        for (uint32 r = 0; r < 5; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1); // eps 0 = pure best-action
            cfg.seed = 70_000 + r * 977;
            if (r == 0) vm.recordLogs();
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trackId, cfg);
            if (fin && steps < ming) ming = steps;
            if (r == 0) lineFp = this._greedyFingerprint();
        }
    }

    /// Behind a real CALL boundary (not just a separate function) so via-ir's
    /// inliner can't re-merge it into measureGreedy's frame — an internal
    /// helper here got inlined back in, reproducing the identical stack-too-
    /// deep error despite the split. getLastRace's 9-tuple + ReplayLog.last's
    /// 4-tuple decode in the same scope as measureGreedy's loop locals is
    /// what overflowed Yul's stack.
    function _greedyFingerprint() external returns (uint32 lineFp) {
        (,,,,,,, uint16[] memory st,) = engine.getLastRace(address(this));
        (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
        lineFp = uint32(uint256(keccak256(abi.encodePacked(keccak256(pbp), st[0]))));
    }

    /// n head-to-head races at eps 4/4, alternating which brain is car 0
    /// (the D10 slot shuffle also randomizes starts per race seed).
    function duel(uint256 a, uint256 b, uint256 trackId, uint32 seedBase) external returns (uint16 winsA) {
        uint256[] memory ids = new uint256[](2);
        uint8[] memory eps = new uint8[](2);
        eps[0] = 4;
        eps[1] = 4;
        for (uint32 r = 0; r < DUEL_N; r++) {
            bool aFirst = r % 2 == 0;
            ids[0] = aFirst ? a : b;
            ids[1] = aFirst ? b : a;
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            (uint8 rank,,) = engine.runRace(address(this), ids, trackId, cfg);
            if ((rank == 0) == aFirst) winsA++;
        }
    }

    // ---- shared experiment body -------------------------------------------

    /// raceTrack: where duels happen. measureB: 0 = none (single-start arm),
    /// else the ONLY-B variant to measure secondary-start competence on.
    function runArm(
        string memory arm,
        uint8 nBrains,
        uint256 trainA,
        uint256 trainB,
        bool rotate,
        uint256 raceTrack,
        uint256 measureA,
        uint256 measureB
    ) internal {
        for (uint8 si = 0; si < nBrains; si++) {
            uint256 id = 7000 + si;
            uint32 seedBase = uint32(uint256(keccak256(abi.encode(arm, si))));
            this.trainBrain(id, seedBase, trainA, trainB, rotate);
            uint32 mx10 = this.measureMean(id, raceTrack);
            (uint16 ming, uint32 lineFp) = this.measureGreedy(id, measureA);
            uint16 mingB;
            if (measureB != 0) (mingB,) = this.measureGreedy(id, measureB);
            brainIds.push(id);
            meanX10[id] = mx10;
            minG[id] = ming;
            minGB[id] = mingB;
            fp[id] = lineFp;
            console2.log(string.concat(
                "BRAIN arm=", arm,
                " id=", vm.toString(id),
                " mx10=", vm.toString(mx10),
                " minG=", vm.toString(ming),
                measureB != 0 ? string.concat(" minGB=", vm.toString(mingB)) : "",
                " fp=", vm.toString(lineFp)
            ));
        }

        // spread stats over converged brains
        uint16[16] memory gVals;
        uint32[16] memory fVals;
        uint256 gN;
        uint256 fN;
        uint256 duds;
        for (uint256 i; i < brainIds.length; i++) {
            uint256 id = brainIds[i];
            if (meanX10[id] >= CONVERGED_X10) { duds++; continue; }
            bool seen;
            for (uint256 k; k < gN; k++) if (gVals[k] == minG[id]) seen = true;
            if (!seen) gVals[gN++] = minG[id];
            seen = false;
            for (uint256 k; k < fN; k++) if (fVals[k] == fp[id]) seen = true;
            if (!seen) fVals[fN++] = fp[id];
        }
        console2.log(string.concat(
            "SPREAD arm=", arm,
            " brains=", vm.toString(uint256(nBrains)),
            " duds=", vm.toString(duds),
            " distinctMinG=", vm.toString(gN),
            " distinctFp=", vm.toString(fN)
        ));

        // duels among converged pairs, aggregated by whole-step gap
        uint32 gapRaces;
        uint32 gapWins;
        uint32 eqRaces;
        uint32 eqWins;
        for (uint256 i; i < brainIds.length; i++) {
            for (uint256 j = i + 1; j < brainIds.length; j++) {
                uint256 a = brainIds[i];
                uint256 b = brainIds[j];
                if (meanX10[a] >= CONVERGED_X10 || meanX10[b] >= CONVERGED_X10) continue;
                if (meanX10[a] > meanX10[b]) (a, b) = (b, a); // a = faster
                uint16 gap = uint16((meanX10[b] - meanX10[a] + 5) / 10);
                uint32 sd = uint32(uint256(keccak256(abi.encode(arm, i, j))));
                uint16 w = this.duel(a, b, raceTrack, sd);
                console2.log(string.concat(
                    "PAIR arm=", arm,
                    " a=", vm.toString(a),
                    " b=", vm.toString(b),
                    " maX10=", vm.toString(meanX10[a]),
                    " mbX10=", vm.toString(meanX10[b]),
                    " aWins=", vm.toString(w),
                    " n=", vm.toString(uint256(DUEL_N))
                ));
                if (gap >= 1) { gapRaces += DUEL_N; gapWins += w; }
                else { eqRaces += DUEL_N; eqWins += w; }
            }
        }
        console2.log(string.concat(
            "GAPAGG arm=", arm,
            " gapRaces=", vm.toString(gapRaces),
            " gapFasterWins=", vm.toString(gapWins),
            " eqRaces=", vm.toString(eqRaces),
            " eqWins=", vm.toString(eqWins)
        ));
    }
}

// ---------------------------------------------------------------- baseline
contract LineSpreadLegend is LineSpreadBase {
    uint256 track;

    function setUp() public override {
        super.setUp();
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.LEGEND();
        track = tm.addTrack(w, h, tiles);
    }

    function test_lineSpread_legend() public {
        runArm("LEGEND", 6, track, track, false, track, track, 0);
    }
}

// ---------------------------------------------------------------- venturi
// One start (1,5). North line 19 steps: up x=1, right y=1, down x=11 (goo
// stripe at x=10 y=2..5 makes the descent state distinct). South line 21
// steps: down x=1, right y=11, up x=11 (plain-walled ascent = its own state).
// Goo stripe at x=2 y=2..10 gives the start/fork column a unique state so
// both fork directions are learnable. Par 19; every segment owns its Q-rows.
contract LineSpreadVenturi is LineSpreadBase {
    uint256 track;

    function rows() internal pure returns (string[13] memory r) {
        r[0]  = "#############";
        r[1]  = "#...........#";
        r[2]  = "#.g#######g.#";
        r[3]  = "#.g#######g.#";
        r[4]  = "#.g#######g.#";
        r[5]  = "#Sg#######g.#";
        r[6]  = "#.g########F#";
        r[7]  = "#.g########.#";
        r[8]  = "#.g########.#";
        r[9]  = "#.g########.#";
        r[10] = "#.g########.#";
        r[11] = "#...........#";
        r[12] = "#############";
    }

    function setUp() public override {
        super.setUp();
        track = tm.addTrack(13, 13, buildTiles(rows()));
    }

    function test_lineSpread_venturi() public {
        (,, uint16 fastest,,,) = tmTrack();
        console2.log(string.concat("TRACK arm=VENTURI par=", vm.toString(fastest)));
        runArm("VENTURI", 10, track, track, false, track, track, 0);
    }

    function tmTrack() internal view returns (uint8, uint8, uint16, bytes memory, bytes memory, bytes memory) {
        return tm.getTrack(track);
    }
}

// ---------------------------------------------------------------- twinstart
// Two equidistant starts (1,3)/(1,9), disjoint corridors meeting at the
// finish (11,6). Goo at (10,4),(10,5) makes the top descent distinct from
// the bottom ascent. Par 13 from both starts.
abstract contract LineSpreadTwinBase is LineSpreadBase {
    uint256 trackBoth;
    uint256 trackOnlyA;
    uint256 trackOnlyB;

    function twinRows() internal pure returns (string[13] memory r) {
        r[0]  = "#############";
        r[1]  = "#############";
        r[2]  = "#############";
        r[3]  = "#S..........#";
        r[4]  = "##########g.#";
        r[5]  = "##########g.#";
        r[6]  = "###########F#";
        r[7]  = "###########.#";
        r[8]  = "###########.#";
        r[9]  = "#S..........#";
        r[10] = "#############";
        r[11] = "#############";
        r[12] = "#############";
    }

    function setUp() public virtual override {
        super.setUp();
        trackBoth = tm.addTrack(13, 13, buildTiles(twinRows()));
        // twinRows() is re-called per variant: memory-array assignment aliases,
        // so editing a shared copy would leak between variants
        string[13] memory ra = twinRows();
        ra[9] = "#...........#";
        trackOnlyA = tm.addTrack(13, 13, buildTiles(ra));
        string[13] memory rb = twinRows();
        rb[3] = "#...........#";
        trackOnlyB = tm.addTrack(13, 13, buildTiles(rb));
    }
}

contract LineSpreadTwinFrozen is LineSpreadTwinBase {
    function test_lineSpread_twinFrozen() public {
        // training as production does it: on the two-start track, solo => the
        // D10 permutation is identity => always starts[0] = (1,3).
        runArm("TWINFROZEN", 6, trackBoth, trackBoth, false, trackBoth, trackOnlyA, trackOnlyB);
    }
}

contract LineSpreadTwinRotate is LineSpreadTwinBase {
    function test_lineSpread_twinRotate() public {
        // game-side start rotation: alternate single-start variants while
        // training; race on the real two-start track.
        runArm("TWINROTATE", 6, trackOnlyA, trackOnlyB, true, trackBoth, trackOnlyA, trackOnlyB);
    }
}
