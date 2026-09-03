// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// CURRICULUM SIMULATION — research harness, not a regression test.
//
// Gate-3 frontier #1 (research/neural-brain-v1.md verdict): NN convergence
// collapses on long/corridor tracks (G5 direct training: 1/12 finishers,
// best 460, vs tabular 45.0 flat 12/12). Hypothesis: the MLP can converge
// on corridor ladders if it arrives with prior structure — train short
// tracks first, then transfer. Same brain, same total budget as the G5
// direct baseline (2000 races), same seeds/metric — only the SCHEDULE of
// tracks differs:
//   phase 1: ROOKIE          200 races (open, trivially convergent)
//   phase 2: 3-junction mini  600 races (same corridor idiom, short)
//   phase 3: full G5 ladder  1200 races (target; probed every 40)
// Success bar: finishers >= 6/12 (vs direct 1/12) validates curriculum as
// the convergence rescue; bestMean near tabular's 450 ceiling or below
// tells whether transfer also buys line quality.
//
// Run: FOUNDRY_PROFILE=sims forge test --match-contract CurriculumSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract CurriculumSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 mini;
    uint256 target;

    uint8 constant SEEDS = 12;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        mini = _buildLadder3();
        target = _buildLadder8();
    }

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// Same construction as CapabilityGapSim._buildVariedSpeedLadder.
    function _buildLadder(uint8 nJ, uint8[] memory strides, uint8[] memory fastLeft)
        internal
        returns (uint256 id)
    {
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) hSum += strides[j];
        uint8 w = 7;
        uint8 h = uint8(hSum);
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < nJ; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            (uint256 fx, uint256 sx) =
                fastLeft[j] == 1 ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    function _buildLadder3() internal returns (uint256) {
        uint8[] memory s = new uint8[](3);
        s[0] = 7; s[1] = 5; s[2] = 9;
        uint8[] memory f = new uint8[](3);
        f[0] = 1; f[1] = 0; f[2] = 0;
        return _buildLadder(3, s, f);
    }

    function _buildLadder8() internal returns (uint256) {
        uint8[] memory s = new uint8[](8);
        s[0] = 7; s[1] = 5; s[2] = 9; s[3] = 5; s[4] = 7; s[5] = 9; s[6] = 5; s[7] = 7;
        uint8[] memory f = new uint8[](8);
        f[0] = 1; f[1] = 0; f[2] = 0; f[3] = 1; f[4] = 0; f[5] = 1; f[6] = 1; f[7] = 0;
        return _buildLadder(8, s, f);
    }

    /// Train n races on trk, continuing the pet's global race counter s0
    /// (keeps the seed walk and eps schedule continuous across phases).
    function trainOn(uint256 id, uint256 trk, uint32 seedBase, uint32 s0, uint32 n) external {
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
            cfg.alphaPpm = 12_500;
            cfg.nnExtInputs = true;
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    function greedyMeanX10(uint256 id, uint256 trk) external returns (uint32 mx10) {
        uint32 total;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 r = 0; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.seed = 70_000 + r * 977;
            cfg.nnExtInputs = true;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, cfg);
            total += fin ? steps : 100;
        }
        mx10 = total * 10 / 8;
    }

    function test_curriculum_mlp() public {
        uint8 finishers;
        uint32 sumBest;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919; // same cohort as G5 direct
            uint256 id = 80_000 + s;
            engine.setBrainKind(id, 2, base);
            this.trainOn(id, rookie, base, 0, 200); // phase 1
            this.trainOn(id, mini, base, 200, 600); // phase 2
            uint32 best = 1000;
            uint16 bestAt;
            for (uint16 c = 0; c < 30; c++) { // phase 3: 1200 in 40-chunks
                this.trainOn(id, target, base, 800 + uint32(c) * 40, 40);
                uint32 m = this.greedyMeanX10(id, target);
                if (m < best) {
                    best = m;
                    bestAt = 800 + (c + 1) * 40;
                }
            }
            if (best < 1000) {
                finishers++;
                sumBest += best;
            }
            console2.log("CURR seed", s);
            console2.log("  bestMeanX10/atRace", best, bestAt);
        }
        console2.log("CURR SUMMARY finishers/12", finishers);
        if (finishers > 0) {
            console2.log("  avg bestMeanX10", sumBest / finishers);
        }
        console2.log("  (direct-training baseline: 1/12, best 460 - G5NN)");
        assertGt(uint256(SEEDS), 0, "apparatus");
    }
}
