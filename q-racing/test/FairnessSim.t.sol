// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// FAIRNESS SIMULATION — research harness, not a regression test.
//
// Question: in a Wagers-style head-to-head (2-car, raceEps per car), how does
// the stronger brain's win rate depend on the gap in skill (mean steps under
// race eps), and what does randomness — symmetric (weather-like, both cars)
// vs asymmetric (handicap, stronger car only) — do to that curve?
//
// v2: LEGEND track (13x13, par 18). The rookie track collapsed skill to a
// binary (all converged brains = 11 greedy steps, everything else DNF); the
// big track leaves room for suboptimal-but-finishing policies, so brains
// spread over a range of mean step counts.
//
// Run:  forge test --match-contract FairnessSim -vv
// Output: parseable console lines  BRAIN / GAP / SYM / HCAP

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract FairnessSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 track;

    // v3 cohorts: skill on a track is BIMODAL under the reference schedule
    // (v2 finding: every converged brain lands at ~the same speed, the rest
    // are duds). Mid-skill brains must be manufactured: train under
    // permanently high exploration so they converge to suboptimal-but-
    // finishing paths. mode: 0 = reference schedule 90->15 decay;
    // 1 = fixed eps 45 no decay; 2 = fixed eps 60 no decay.
    uint16[3] BUDGETS = [uint16(560), 160, 100];
    uint8[3] MODES = [uint8(0), 1, 2];
    uint8 constant SEEDS_PER_COHORT = 6;
    uint16 constant DNF_STEPS = 100; // maxTicks — what a non-finish costs you

    uint256[] brainIds;
    mapping(uint256 => uint32) meanX10; // mean steps at eps 4, x10 (DNF counts 100)
    mapping(uint256 => uint16) minGreedy; // min greedy-solo steps, 999 if none finish

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.LEGEND();
        track = tm.addTrack(w, h, tiles);
    }

    // ---- external phase helpers (fresh memory frame each call) ------------

    /// Reference training loop (QRace.t.sol / README finding #3: structured
    /// seed walk seedBase + s*137 converges better than random seeds).
    function trainBrain(uint256 id, uint16 budget, uint32 seedBase, uint8 mode) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = 0; s < budget; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            if (mode == 0) {
                uint256 drop = uint256(s) * 8 / 10;
                cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
                cfg.decay = true;
            } else {
                cfg.epsPct = mode == 1 ? 45 : 60;
                cfg.decay = false;
            }
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 100_000;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    /// Skill under race conditions: mean steps over k solo races at eps 4
    /// (DNF = 100), x10 for precision. Also min greedy steps for reference.
    function measure(uint256 id, uint8 k) external returns (uint32 mx10, uint16 ming) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint32 total;
        for (uint32 r = 0; r < k; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4;
            cfg.seed = 90_000 + r * 977;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, track, cfg);
            total += fin ? steps : DNF_STEPS;
        }
        mx10 = total * 10 / k;
        ming = 999;
        for (uint32 r = 0; r < 5; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1); // eps 0 = pure best-action
            cfg.seed = 70_000 + r * 977;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, track, cfg);
            if (fin && steps < ming) ming = steps;
        }
    }

    /// n head-to-head races, alternating which brain is car 0.
    /// Returns wins for brain `a` (the one intended to be faster).
    function duel(uint256 a, uint256 b, uint8 epsA, uint8 epsB, uint16 n, uint32 seedBase)
        external
        returns (uint16 winsA)
    {
        uint256[] memory ids = new uint256[](2);
        uint8[] memory eps = new uint8[](2);
        for (uint32 r = 0; r < n; r++) {
            bool aFirst = r % 2 == 0;
            ids[0] = aFirst ? a : b;
            ids[1] = aFirst ? b : a;
            eps[0] = aFirst ? epsA : epsB;
            eps[1] = aFirst ? epsB : epsA;
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            (uint8 rank,,) = engine.runRace(address(this), ids, track, cfg);
            if ((rank == 0) == aFirst) winsA++;
        }
    }

    // ---- the experiment ----------------------------------------------------

    function test_fairness_window() public {
        // 1) build + measure population
        uint256 firstConverged;
        uint256 firstDud;
        for (uint8 bi = 0; bi < BUDGETS.length; bi++) {
            for (uint8 si = 0; si < SEEDS_PER_COHORT; si++) {
                uint256 id = 1000 * (uint256(bi) + 1) + si;
                uint32 seedBase = uint32(uint256(keccak256(abi.encode(bi, si))));
                this.trainBrain(id, BUDGETS[bi], seedBase, MODES[bi]);
                (uint32 mx10, uint16 ming) = this.measure(id, 25);
                brainIds.push(id);
                meanX10[id] = mx10;
                minGreedy[id] = ming;
                if (mx10 < 250 && firstConverged == 0) firstConverged = id;
                if (mx10 == DNF_STEPS * 10 && firstDud == 0) firstDud = id;
                console2.log(string.concat(
                    "BRAIN id=", vm.toString(id),
                    " budget=", vm.toString(BUDGETS[bi]),
                    " mode=", vm.toString(MODES[bi]),
                    " mean4x10=", vm.toString(mx10),
                    " minGreedy=", vm.toString(ming)
                ));
            }
        }

        // converged vs dud: the top of the win-rate curve
        if (firstConverged != 0 && firstDud != 0) {
            uint16 w = this.duel(firstConverged, firstDud, 4, 4, 100, 0xC0DE);
            console2.log(string.concat("CVD races=100 fasterWins=", vm.toString(w)));
        }

        // 2) baseline win% vs gap (gap = whole-step difference in mean steps
        //    at eps 4), capped pairs per bucket, 100 races each at eps 4/4.
        uint16 MAXGAP = 12;
        uint8 CAP = 5;
        uint16 R = 100;
        uint256[13] memory repA;
        uint256[13] memory repB;
        uint16[13] memory gapRaces;
        uint16[13] memory gapWins;
        uint8[13] memory pairCount;

        for (uint256 i = 0; i < brainIds.length; i++) {
            for (uint256 j = 0; j < brainIds.length; j++) {
                if (i == j) continue;
                uint32 ma = meanX10[brainIds[i]];
                uint32 mb = meanX10[brainIds[j]];
                if (mb < ma) continue;                 // a must be faster-or-equal
                if (j < i && ma == mb) continue;       // count equal pairs once
                uint16 gap = uint16((mb - ma + 5) / 10);
                if (gap > MAXGAP) continue;
                if (pairCount[gap] >= CAP) continue;
                if (pairCount[gap] == 0) { repA[gap] = brainIds[i]; repB[gap] = brainIds[j]; }
                pairCount[gap]++;
                uint32 sd = uint32(uint256(keccak256(abi.encode("base", i, j))));
                uint16 w = this.duel(brainIds[i], brainIds[j], 4, 4, R, sd);
                gapRaces[gap] += R;
                gapWins[gap] += w;
                console2.log(string.concat(
                    "PAIR a=", vm.toString(brainIds[i]),
                    " b=", vm.toString(brainIds[j]),
                    " maX10=", vm.toString(ma),
                    " mbX10=", vm.toString(mb),
                    " aWins=", vm.toString(w)
                ));
            }
        }
        for (uint16 g = 0; g <= MAXGAP; g++) {
            if (gapRaces[g] == 0) continue;
            console2.log(string.concat(
                "GAP gap=", vm.toString(g),
                " races=", vm.toString(gapRaces[g]),
                " fasterWins=", vm.toString(gapWins[g])
            ));
        }

        // 3) symmetric randomness (weather-like): both cars share eps
        uint8[5] memory symEps = [uint8(0), 4, 8, 12, 16];
        for (uint16 g = 1; g <= 8; g++) {
            if (repA[g] == 0) continue;
            for (uint8 e = 0; e < symEps.length; e++) {
                uint32 sd = uint32(uint256(keccak256(abi.encode("sym", g, e))));
                uint16 w = this.duel(repA[g], repB[g], symEps[e], symEps[e], R, sd);
                console2.log(string.concat(
                    "SYM gap=", vm.toString(g),
                    " eps=", vm.toString(symEps[e]),
                    " races=", vm.toString(R),
                    " fasterWins=", vm.toString(w)
                ));
            }
        }

        // 4) asymmetric handicap: weaker stays at 4, stronger gets 4+h
        uint8[6] memory hcap = [uint8(0), 2, 4, 6, 8, 12];
        for (uint16 g = 1; g <= 8; g++) {
            if (repA[g] == 0) continue;
            for (uint8 h = 0; h < hcap.length; h++) {
                uint32 sd = uint32(uint256(keccak256(abi.encode("hcap", g, h))));
                uint16 w = this.duel(repA[g], repB[g], 4 + hcap[h], 4, R, sd);
                console2.log(string.concat(
                    "HCAP gap=", vm.toString(g),
                    " h=", vm.toString(hcap[h]),
                    " races=", vm.toString(R),
                    " fasterWins=", vm.toString(w)
                ));
            }
        }
    }
}
