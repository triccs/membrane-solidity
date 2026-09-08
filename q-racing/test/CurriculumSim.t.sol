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

    /// GATED curriculum (the DIAGC fix): fixed-length phases undertrain at
    /// the calm alpha — 6/12 seeds failed ROOKIE at 200 races, while every
    /// seed that truly climbed the 1-junction rung carried to ~450 on the
    /// target. So: gate each rung on the graduation probe (all-8 greedy
    /// finish) before advancing — trainBatch's probe-and-freeze as
    /// curriculum pacing. Caps per rung; target phase probed per chunk.
    function test_curriculum_gated() public {
        uint256 uno = _buildLadder1();
        uint8 finishers;
        uint32 sumBest;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 84_000 + s;
            engine.setBrainKind(id, 2, base);
            uint32 r = this.trainUntil(id, rookie, base, 0, 600);
            uint32 rRook = r;
            r = this.trainUntil(id, uno, base, r, 600);
            uint32 rUno = r;
            r = this.trainUntil(id, mini, base, r, 800);
            uint32 rMini = r;
            uint32 best = 1000;
            for (uint16 c = 0; c < 40; c++) {
                if (r >= 3600) break;
                this.trainOnA(id, target, base, r, 40, 6_250);
                r += 40;
                uint32 m = this.greedyMeanX10(id, target);
                if (m < best) best = m;
            }
            if (best < 1000) {
                finishers++;
                sumBest += best;
            }
            console2.log("GATED seed", s);
            console2.log("  rung races rook/uno/mini", rRook, rUno - rRook, rMini - rUno);
            console2.log("  target best / total races", best, r);
        }
        console2.log("GATED SUMMARY finishers/12", finishers);
        if (finishers > 0) {
            console2.log("  avg bestMeanX10", sumBest / finishers);
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// Train on trk in 40-race chunks until the graduation probe passes
    /// (all 8 greedy races finish) or the rung cap is exhausted.
    function trainUntil(uint256 id, uint256 trk, uint32 seedBase, uint32 r0, uint32 cap)
        external
        returns (uint32 r)
    {
        return this.trainUntilA(id, trk, seedBase, r0, cap, 6_250);
    }

    function trainUntilA(uint256 id, uint256 trk, uint32 seedBase, uint32 r0, uint32 cap, uint32 alpha)
        external
        returns (uint32 r)
    {
        r = r0;
        uint32 end = r0 + cap;
        while (r < end) {
            this.trainOnA(id, trk, seedBase, r, 40, alpha);
            r += 40;
            if (this.greedyAllFinish(id, trk)) break;
        }
    }

    /// GATED-RR: re-imprint on slow rungs. GATED/GXL data shows a perfect
    /// split — fast early rungs (rookie+uno gated quickly) predicted target
    /// success 4/4; slow rungs 0/7. So apply the product's probation rule
    /// with the now-CALIBRATED signal: if rookie+uno don't gate within 480
    /// races, re-imprint (fresh weights) and retry, up to 3 imprints.
    function test_curriculum_rr() public {
        uint256 uno = _buildLadder1();
        uint8 finishers;
        uint32 sumBest;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 87_000 + s;
            uint32 r;
            uint8 imprint;
            for (imprint = 0; imprint < 3; imprint++) {
                engine.setBrainKind(id, 2, base + uint32(imprint) * 101); // fresh weights
                r = this.trainUntilA(id, rookie, base, 0, 240, 6_250);
                r = this.trainUntilA(id, uno, base, r, 240, 6_250);
                if (r <= 440 && this.greedyAllFinish(id, uno)) break; // fast brain
            }
            r = this.trainUntilA(id, mini, base, r, 800, 6_250);
            uint32 rRungs = r;
            uint32 best = 1000;
            uint32 tEnd = r + 2000;
            while (r < tEnd) {
                this.trainOnA(id, target, base, r, 40, 6_250);
                r += 40;
                uint32 m = this.greedyMeanX10(id, target);
                if (m < best) best = m;
            }
            if (best < 1000) {
                finishers++;
                sumBest += best;
            }
            console2.log("GRR seed", s);
            console2.log("  imprints/rungs/best", imprint, rRungs, best);
        }
        console2.log("GRR SUMMARY finishers/12", finishers);
        if (finishers > 0) {
            console2.log("  avg bestMeanX10", sumBest / finishers);
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// GRR-v2: the full product-faithful loop. GRR (8/12) left two failure
    /// modes: imprint attempts exhausted (raise 3->5) and fast-rung brains
    /// stalling at the target (extend re-imprint to ANY stalled stage — a
    /// player re-imprints a pet that stops progressing, wherever it stops).
    function test_curriculum_rr2() public {
        _rrPool(12, 88_000, "GRR2");
    }

    /// 20-seed run of the GRR recipe for a tight success-rate estimate.
    function test_curriculum_rr20() public {
        _rrPool(20, 89_000, "GRR20");
    }

    uint256 internal unoTrack;

    function _rrPool(uint8 nSeeds, uint256 idBase, string memory tag) internal {
        unoTrack = _buildLadder1();
        uint8 finishers;
        uint32 sumBest;
        for (uint8 s = 0; s < nSeeds; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            (uint8 imprint, uint32 best) = this.rrOne(idBase + s, base);
            if (best < 1000) {
                finishers++;
                sumBest += best;
            }
            console2.log(string.concat(tag, " seed=", vm.toString(s)));
            console2.log("  imprints/best", imprint, best);
        }
        console2.log(string.concat(tag, " SUMMARY finishers/"), nSeeds, finishers);
        if (finishers > 0) {
            console2.log("  avg bestMeanX10", sumBest / finishers);
        }
        assertGt(uint256(nSeeds), 0, "apparatus");
    }

    function rrOne(uint256 id, uint32 base) external returns (uint8 imprint, uint32 best) {
        best = 1000;
        for (imprint = 0; imprint < 5 && best == 1000; imprint++) {
            engine.setBrainKind(id, 2, base + uint32(imprint) * 101);
            best = this.rrAttempt(id, base);
        }
    }

    function rrAttempt(uint256 id, uint32 base) external returns (uint32 best) {
        best = 1000;
        uint32 r = this.trainUntilA(id, rookie, base, 0, 240, 6_250);
        r = this.trainUntilA(id, unoTrack, base, r, 240, 6_250);
        if (r > 440 || !this.greedyAllFinish(id, unoTrack)) return 1000; // slow start: re-roll
        r = this.trainUntilA(id, mini, base, r, 800, 6_250);
        if (!this.greedyAllFinish(id, mini)) return 1000; // stalled mid: re-roll
        uint32 tEnd = r + 2400;
        while (r < tEnd) {
            this.trainOnA(id, target, base, r, 40, 6_250);
            r += 40;
            uint32 m = this.greedyMeanX10(id, target);
            if (m < best) best = m;
        }
        // no target finish at all: caller re-rolls
    }

    /// GATED-XL: the GATED run's 6 failures all traced to exhausted budgets
    /// (rung caps hit, or 8-junction target undertrained at the calm clock).
    /// Same mechanism, roomier gates. And GATED-FAST: stock alpha at Q8.8 —
    /// does gate-pacing absorb the fast clock's churn (probe catches
    /// goodness whenever it appears)?
    function test_curriculum_gatedXL() public {
        _gatedPool(6_250, 800, 800, 1200, 3000, 85_000, "GXL");
    }

    function test_curriculum_gatedFast() public {
        _gatedPool(12_500, 600, 600, 800, 1600, 86_000, "GFAST");
    }

    function _gatedPool(
        uint32 alpha,
        uint32 capR,
        uint32 capU,
        uint32 capM,
        uint32 capT,
        uint256 idBase,
        string memory tag
    ) internal {
        uint256 uno = _buildLadder1();
        uint8 finishers;
        uint32 sumBest;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = idBase + s;
            engine.setBrainKind(id, 2, base);
            uint32 r = this.trainUntilA(id, rookie, base, 0, capR, alpha);
            r = this.trainUntilA(id, uno, base, r, capU, alpha);
            r = this.trainUntilA(id, mini, base, r, capM, alpha);
            uint32 rRungs = r;
            uint32 best = 1000;
            uint32 tEnd = r + capT;
            while (r < tEnd) {
                this.trainOnA(id, target, base, r, 40, alpha);
                r += 40;
                uint32 m = this.greedyMeanX10(id, target);
                if (m < best) best = m;
            }
            if (best < 1000) {
                finishers++;
                sumBest += best;
            }
            console2.log(string.concat(tag, " seed=", vm.toString(s)));
            console2.log("  rungs/total/best", rRungs, r, best);
        }
        console2.log(string.concat(tag, " SUMMARY finishers/12"), finishers);
        if (finishers > 0) {
            console2.log("  avg bestMeanX10", sumBest / finishers);
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    function greedyAllFinish(uint256 id, uint256 trk) external returns (bool ok) {
        ok = true;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 p = 0; p < 8; p++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.seed = 70_000 + p * 977;
            cfg.nnExtInputs = true;
            (, bool fin,) = engine.runRace(address(this), ids, trk, cfg);
            if (!fin) ok = false;
        }
    }

    /// DIAGNOSTIC 4-phase curriculum with per-phase probes: does the failure
    /// live at the mini rung (seeds never learn 3 junctions) or at transfer?
    /// Finer ramp: rookie -> 1-junction -> 3-junction -> 8-junction target.
    function test_curriculum_diag() public {
        uint256 uno = _buildLadder1();
        uint8 finishers;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 83_000 + s;
            engine.setBrainKind(id, 2, base);
            this.trainOnA(id, rookie, base, 0, 200, 6_250);
            uint32 pRook = this.greedyMeanX10(id, rookie);
            this.trainOnA(id, uno, base, 200, 240, 6_250);
            uint32 pUno = this.greedyMeanX10(id, uno);
            this.trainOnA(id, mini, base, 440, 560, 6_250);
            uint32 pMini = this.greedyMeanX10(id, mini);
            uint32 best = 1000;
            for (uint16 c = 0; c < 25; c++) {
                this.trainOnA(id, target, base, 1000 + uint32(c) * 40, 40, 6_250);
                uint32 m = this.greedyMeanX10(id, target);
                if (m < best) best = m;
            }
            if (best < 1000) finishers++;
            console2.log("DIAGC seed", s);
            console2.log("  rookie/uno/mini", pRook, pUno, pMini);
            console2.log("  target best", best);
        }
        console2.log("DIAGC SUMMARY finishers/12", finishers);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    function _buildLadder1() internal returns (uint256) {
        uint8[] memory s = new uint8[](1);
        s[0] = 7;
        uint8[] memory f = new uint8[](1);
        f[0] = 1;
        return _buildLadder(1, s, f);
    }

    /// Curriculum x Q8.8 + alpha 6250 combo (finding #11 iteration 2):
    /// curriculum tripled corridor convergence at stock arithmetic; the
    /// calmed Q8.8 kernel recovers LEGEND at alpha 6250. Do they compose?
    function test_curriculum_a6250() public {
        uint8 finishers;
        uint32 sumBest;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 82_000 + s;
            engine.setBrainKind(id, 2, base);
            this.trainOnA(id, rookie, base, 0, 200, 6_250);
            this.trainOnA(id, mini, base, 200, 600, 6_250);
            uint32 best = 1000;
            uint16 bestAt;
            for (uint16 c = 0; c < 30; c++) {
                this.trainOnA(id, target, base, 800 + uint32(c) * 40, 40, 6_250);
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
            console2.log("CURRA seed", s);
            console2.log("  bestMeanX10/atRace", best, bestAt);
        }
        console2.log("CURRA SUMMARY finishers/12", finishers);
        if (finishers > 0) {
            console2.log("  avg bestMeanX10", sumBest / finishers);
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    function trainOnA(uint256 id, uint256 trk, uint32 seedBase, uint32 s0, uint32 n, uint32 alpha)
        external
    {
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
            cfg.alphaPpm = alpha;
            cfg.nnExtInputs = true;
            engine.runRace(address(this), ids, trk, cfg);
        }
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
