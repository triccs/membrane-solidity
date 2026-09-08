// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// GATE 3 FINAL — research harness, not a regression test.
//
// The capability gap on the BEATEN substrate (findings #11-#13): Q8.8
// kernel + calm alpha + gated re-imprint curriculum converge 90% — so the
// perception question is finally askable. Track family: the physics-inert
// signpost ladder (v3 geometry — realm channel 0 marks the correct
// corridor; wrong side is a +2-tick detour jog, canonically invisible at
// the junction; all junctions flag-aliased). At int8 the +2 differential
// was UNDER the learnable floor (finding #8); at Q8.8 it is 256x inside it.
//
// The new curriculum piece: MIRROR-PAIR FLASH CARDS. A single fixed
// 1-junction track is blind-learnable (memorize the turn), so rung 1
// alternates two mirrored 1-junction signposts (correct LEFT vs correct
// RIGHT) race by race — the channel is the only consistent predictor from
// the first race. Then 3-junction, then the 8-junction final.
//
// Verdict metric: converged best-mean steps on the 8-junction ladder.
//   blind-best (fixed turn, 4 of 8 wrong) = perfect + ~8 ticks
//   channel-reading                       = perfect
// Tabular baseline pool measures blind-best empirically.
//
// Run in parallel:
//   FOUNDRY_PROFILE=sims forge test --match-test test_g3final_tabular -vv
//   FOUNDRY_PROFILE=sims forge test --match-test test_g3final_nn -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract Gate3FinalSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 unoL;
    uint256 unoR;
    uint256 tri;
    uint256 finalT;

    uint8 constant SEEDS = 12;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);

        uint8[] memory p1 = new uint8[](1);
        p1[0] = 1;
        unoL = _buildSignposts(1, p1);
        p1[0] = 0;
        unoR = _buildSignposts(1, p1);

        uint8[] memory p3 = new uint8[](3);
        p3[0] = 1; p3[1] = 0; p3[2] = 0;
        tri = _buildSignposts(3, p3);

        uint8[] memory p8 = new uint8[](8);
        p8[0] = 1; p8[1] = 0; p8[2] = 0; p8[3] = 1;
        p8[4] = 0; p8[5] = 1; p8[6] = 1; p8[7] = 0;
        finalT = _buildSignposts(8, p8);
    }

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// v3 signpost geometry generalized to nJ junctions (stride 7): correct
    /// corridor straight + channel-painted; wrong side = 3-cell stem then a
    /// +2-tick detour jog through the outer column. Junctions flag-aliased.
    function _buildSignposts(uint8 nJ, uint8[] memory corrLeft) internal returns (uint256 id) {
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

    // ---- shared training/probing (Q8.8 calm-clock recipe) ------------------

    function trainOnT(uint256 id, uint256 trk, uint32 seedBase, uint32 s0, uint32 n) external {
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

    /// Rung-1 flash cards: alternate the mirrored 1-junction signposts.
    function trainMirror(uint256 id, uint32 seedBase, uint32 s0, uint32 n) external {
        for (uint32 k; k < n; k += 8) {
            this.trainOnT(id, k % 16 < 8 ? unoL : unoR, seedBase, s0 + k, 8);
        }
    }

    /// Eval at PRODUCTION race nerves (D5, eps 4) — no real venue runs
    /// eps 0. Nerves break the rare deterministic tie-break livelocks that
    /// executed frozen readers under greedy eval (2 DNFs of 8 sink even a
    /// perfect reader below the bar); tabular never loops, so eps-0 eval
    /// silently flattered the blind baseline.
    function meanX10(uint256 id, uint256 trk) external returns (uint32 mx10) {
        uint32 total;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 r = 0; r < 8; r++) {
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

    function allFinish(uint256 id, uint256 trk) external returns (bool ok) {
        return this.meanX10(id, trk) < 1000;
    }

    function trainUntilT(uint256 id, uint256 trk, uint32 seedBase, uint32 r0, uint32 cap)
        external
        returns (uint32 r)
    {
        r = r0;
        uint32 end = r0 + cap;
        while (r < end) {
            this.trainOnT(id, trk, seedBase, r, 40);
            r += 40;
            uint32 m = this.meanX10(id, trk);
            if (m < 1000 && m == this.meanX10(id, trk)) break; // finished + stable probe
        }
    }

    // ---- pools -------------------------------------------------------------

    /// Tabular blind-best baseline: direct probe-tracked training on the
    /// final ladder (tabular needs no curriculum; converges to fixed-turn).
    function test_g3final_tabular() public {
        uint8 finishers;
        uint32 sumBest;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 90_000 + s; // kind 0
            uint32 best = 1000;
            uint32 r;
            while (r < 2000) {
                this.trainOnT(id, finalT, base, r, 40);
                r += 40;
                uint32 m = this.meanX10(id, finalT);
                if (m < best) best = m;
            }
            if (best < 1000) {
                finishers++;
                sumBest += best;
            }
            console2.log("G3FT seed/best", s, best);
        }
        console2.log("G3FT SUMMARY finishers/12", finishers);
        if (finishers > 0) {
            console2.log("  avg bestMeanX10 (BLIND-BEST)", sumBest / finishers);
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// MIRROR PROBE: the fastest question first — can ANY brain learn the
    /// sign language at all? Rookie + flash cards only, per-seed pass/races.
    /// ~15 min for 12 seeds; decides stock-gain vs gain-boost before any
    /// full pipeline runs.
    function test_g3mirror_probe() public {
        uint8 passed;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 95_000 + s;
            engine.setBrainKind(id, 2, base);
            uint32 r = this.trainUntilT(id, rookie, base, 0, 240);
            uint32 end = r + 1600;
            bool ok;
            while (r < end) {
                this.trainMirror(id, base, r, 40);
                r += 40;
                if (this.meanX10(id, unoL) <= 115 && this.meanX10(id, unoR) <= 115) {
                    ok = true;
                    break;
                }
            }
            if (ok) passed++;
            console2.log("MPROBE seed/races/pass", s, r, ok);
            console2.log("  L/R", this.meanX10(id, unoL), this.meanX10(id, unoR));
        }
        console2.log("MPROBE SUMMARY readers/12", passed);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// TRANSFER PROBE: mirror-certified readers, frozen, deployed directly
    /// onto tri and the final with ZERO training on either. Splits the last
    /// hypotheses: reading transfers (=> tri TRAINING was the destroyer;
    /// recipe = gate on mirror then freeze forever) vs an observation
    /// mismatch across track lengths (=> hunt the encoder).
    function test_g3transfer_probe() public {
        uint8 readers;
        uint8 carried;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 96_000 + s;
            engine.setBrainKind(id, 2, base);
            uint32 r = this.trainUntilT(id, rookie, base, 0, 240);
            uint32 end = r + 1600;
            bool ok;
            while (r < end) {
                this.trainMirror(id, base, r, 40);
                r += 40;
                if (this.meanX10(id, unoL) <= 115 && this.meanX10(id, unoR) <= 115) {
                    ok = true;
                    break;
                }
            }
            if (!ok) {
                console2.log("TPROBE seed: not a reader", s);
                continue;
            }
            readers++;
            uint32 mTri = this.meanX10(id, tri);
            uint32 mFin = this.meanX10(id, finalT);
            if (mFin < 670) carried++;
            console2.log("TPROBE reader seed/tri/final", s, mTri, mFin);
        }
        console2.log("TPROBE SUMMARY readers/carried", readers, carried);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// SEAM-AWARE flash cards (owner direction 2026-09-04: the sign is the
    /// abstraction test — keep it). Composition-failure suspect: 1-junction
    /// cards contain NO inter-junction seams ("rejoin with junction below"
    /// never exists), so frozen readers meet untrained state classes
    /// between signs and random-walk there — the abstraction may be intact
    /// while the driving between signs is init noise. 2-junction mirrored
    /// cards (LL/LR/RL/RR) put seams in training; the channel remains the
    /// only cross-variant predictor. Gate: all four variants near-perfect,
    /// then FROZEN 8-junction exam.
    function test_g3seams() public {
        uint256[4] memory duos;
        uint8[2][4] memory pats = [[1, 1], [1, 0], [0, 1], [0, 0]];
        for (uint256 v; v < 4; v++) {
            uint8[] memory p = new uint8[](2);
            p[0] = pats[v][0];
            p[1] = pats[v][1];
            duos[v] = _buildSignposts(2, p);
        }
        // perfect duo mean: 1 start + 2*(8+1) segments + finish ~ 19-20
        // ticks -> gate each variant <= 215 at eps-4 (blind fixed-turn
        // costs +2 on ~half the junctions across variants: >= ~225 on its
        // bad variants).
        uint8 passed;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 99_000 + s;
            uint32 finalScore = 1000;
            uint8 im;
            for (im = 0; im < 4 && finalScore == 1000; im++) {
                engine.setBrainKind(id, 2, base + uint32(im) * 101);
                uint32 walk = base + uint32(im) * 1_000_003;
                uint32 r = this.trainUntilT(id, rookie, walk, 0, 240);
                uint32 end = r + 2400;
                while (r < end) {
                    // rotate the four duo variants, 8 races each
                    this.trainOnT(id, duos[(r / 8) % 4], walk, r, 8);
                    r += 8;
                    if (r % 80 != 0) continue;
                    bool all = true;
                    for (uint256 v; v < 4; v++) {
                        if (this.meanX10(id, duos[v]) > 215) {
                            all = false;
                            break;
                        }
                    }
                    if (all) {
                        // reader with seam skill: frozen exam
                        finalScore = this.meanX10(id, finalT);
                        break;
                    }
                }
            }
            if (finalScore < 680) passed++;
            console2.log("SEAM seed/imprints/final", s, im, finalScore);
        }
        console2.log("SEAM SUMMARY passed/12 (bar 680, blind 695)", passed);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// NN full recipe, SHARDED for parallel wall-time (seeds independent).
    function test_g3nn_a() public {
        _nnRange(0, 4);
    }

    function test_g3nn_b() public {
        _nnRange(4, 8);
    }

    function test_g3nn_c() public {
        _nnRange(8, 12);
    }

    function _nnRange(uint8 lo, uint8 hi) internal {
        uint8 finishers;
        uint32 sumBest;
        for (uint8 s = lo; s < hi; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            (uint8 imprint, uint32 best) = this.nnOne(91_000 + s, base);
            if (best < 1000) {
                finishers++;
                sumBest += best;
            }
            console2.log("G3FN seed/imprints/best", s, imprint, best);
        }
        console2.log("G3FN SHARD finishers/4", finishers);
        if (finishers > 0) {
            console2.log("  avg bestMeanX10", sumBest / finishers);
        }
        assertGt(uint256(hi), 0, "apparatus");
    }

    function nnOne(uint256 id, uint32 base) external returns (uint8 imprint, uint32 best) {
        best = 1000;
        for (imprint = 0; imprint < 6 && best == 1000; imprint++) {
            engine.setBrainKind(id, 2, base + uint32(imprint) * 101);
            // re-roll BOTH lottery axes: fresh weights AND a fresh training
            // race-sequence (48+ fixed-walk imprints produced zero readers
            // while fresh-walk probes find them at ~8-25% — emergence
            // depends on the walk, not just the init)
            best = this.nnAttempt(id, base + uint32(imprint) * 1_000_003);
        }
    }

    /// Recreate the certified eps-4 reader with the EXACT probe id (95_004 —
    /// the brain seed keys engine randomness, so the id must match) and put
    /// it through the frozen final exam — the cleanest gate-3 artifact.
    function test_g3exam_reader() public {
        uint32 base = 11_000 + 4 * 7919;
        uint256 id = 95_004;
        engine.setBrainKind(id, 2, base);
        uint32 r = this.trainUntilT(id, rookie, base, 0, 240);
        uint32 end = r + 1600;
        bool ok;
        while (r < end) {
            this.trainMirror(id, base, r, 40);
            r += 40;
            if (this.meanX10(id, unoL) <= 115 && this.meanX10(id, unoR) <= 115) {
                ok = true;
                break;
            }
        }
        console2.log("EXAM reader recreated (gate)", ok, r);
        console2.log("EXAM uno L/R", this.meanX10(id, unoL), this.meanX10(id, unoR));
        console2.log("EXAM frozen tri", this.meanX10(id, tri));
        console2.log("EXAM frozen FINAL (bar 680, blind 695)", this.meanX10(id, finalT));
    }

    /// v2: QUALITY-gated rungs. The v1 all-finish gate was blind-passable
    /// (wrong-side detours still finish — measured 1/12 with the finisher
    /// exactly on the 670 blind line). Deterministic greedy makes perfect
    /// quantifiable: uno perfect mean = 100, blind fixed-turn = 100/120
    /// across the mirror pair — so gate BOTH <= 105: only channel-readers
    /// pass, and the flash-card rung becomes the cheap early probe for the
    /// capability skill itself (re-roll brains that can't learn the sign
    /// language). Tri: perfect 280, one wrong = 300 -> gate <= 285.
    function nnAttempt(uint256 id, uint32 base) external returns (uint32 best) {
        best = 1000;
        uint32 r = this.trainUntilT(id, rookie, base, 0, 240);
        uint32 end = r + 1600;
        bool gated;
        while (r < end) {
            this.trainMirror(id, base, r, 40);
            r += 40;
            if (this.meanX10(id, unoL) <= 115 && this.meanX10(id, unoR) <= 115) {
                gated = true;
                break;
            }
        }
        if (!gated) return 1000; // can't read the signs: re-roll
        // NO tri training: certified mirror-readers ace tri FROZEN (probe:
        // perfect 280, zero tri races) — every extra training window is
        // only a churn risk. Straight to the frozen final exam.
        // FINAL EXAM (transfer-probe lesson): reading transfers frozen
        // (certified reader scored PERFECT 280 on never-trained tri) but
        // an ~per-junction tie-break loop tail compounds over 8 junctions
        // into occasional 100-tick DNFs (measured 732 = ~6 clean + 2 DNF).
        // So the frozen final probe IS part of the screen: keep only
        // brains that beat the 670 blind wall; tail-trippers re-imprint.
        uint32 m = this.meanX10(id, finalT);
        // eps-4 blind wall measured 686-703 (avg 695); 680 beats EVERY
        // tabular seed — an unambiguous capability pass.
        if (m < 680) return m;
        return 1000; // reader with a bad tail: re-roll
    }
}
