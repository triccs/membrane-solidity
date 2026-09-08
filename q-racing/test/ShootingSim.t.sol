// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// SHOOTING SIM — the first S3 measurement (w3-shooting-world.md):
// single-column arising. Promote the certified movement star to kind 3
// (movement frozen by construction), raise ONLY the strafe-fire columns
// (nnTrainMask 0x0F0) on crate-gate content, and measure:
//   (a) does firing arise (crate-gate mean improves vs the
//       frozen-promoted baseline, which must contact-smash through)?
//   (b) is movement untouched through the full path (unseen-ladder
//       means identical before/after — guaranteed by construction,
//       verified end-to-end)?
// Prediction (p3-staging.md): far better than the ~1/5 youth lottery —
// single-column credit assignment on frozen features cannot churn.
//
// Run: FOUNDRY_PROFILE=sims forge test --match-test test_shoot_arising -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract ShootingSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[] pool;
    uint256[5] unseen;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        uno = _buildLadder(1, 0xA1, false);
        mini = _buildLadder(3, 0xB2, false);
        pool = new uint256[](6);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7), false);
        }
        uint8[5] memory nJ = [uint8(6), 7, 8, 8, 7];
        uint8[5] memory salts = [uint8(0x11), 0x22, 0x33, 0x44, 0x55];
        for (uint256 u; u < 5; u++) {
            unseen[u] = _buildLadder(nJ[u], salts[u], false);
        }
    }

    function _blank(uint8 w, uint8 h) internal pure returns (bytes memory t) {
        t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
    }

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// The measured ladder builder; when `crateGates` is true, each
    /// junction's FAST-side mouth cell is an intact crate (0xF0) — the G1
    /// "crate gates" family from w3-shooting-world.md: shoot the gate
    /// open at range, contact-smash it, or take the slow side.
    function _buildLadder(uint8 nJ, uint8 salt, bool crateGates) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            // {5,7,9}[sel] == 5 + 2*sel — same strides, no per-iteration memory
            // array (via_ir went 1 stack slot too deep on batch-cold sims builds)
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = this._paint(strides, uint8(hSum), rnd, crateGates);
    }

    function _paint(uint8[] memory strides, uint8 h, uint256 rnd, bool crateGates)
        external
        returns (uint256 id)
    {
        uint8 w = 7;
        bytes memory t = _blank(w, h);
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            if (crateGates) {
                // IN-LANE gate (G1' discriminator): the crate sits mid-stride
                // in the FAST lane — met head-on by a fast-line driver, cone-
                // ahead visible on approach. (The original junction-mouth
                // placement was off the driving line: a detour puzzle, not a
                // shoot puzzle — the class-split hypothesis.)
                if (S >= 5) {
                    _set(t, w, fx, R + S / 2, 0xF0);
                }
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // ---- helpers (measured protocol) --------------------------------------

    function trainOn(uint256 id, uint256 trk, uint32 seedBase, uint32 s0, uint32 n, uint16 mask)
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
            cfg.alphaPpm = engine.brainKind(id) == 0 ? 100_000 : 6_250;
            cfg.nnExtInputs = true;
            cfg.nnTrainMask = mask;
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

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

    function trainUntil(uint256 id, uint256 trk, uint32 seedBase, uint32 r0, uint32 cap)
        external
        returns (uint32 r)
    {
        r = r0;
        uint32 end = r0 + cap;
        while (r < end) {
            this.trainOn(id, trk, seedBase, r, 40, 0);
            r += 40;
            if (this.allFinish(id, trk)) break;
        }
    }

    function _allPool(uint256 id) internal returns (bool) {
        for (uint256 i; i < pool.length; i++) {
            if (!this.allFinish(id, pool[i])) return false;
        }
        return true;
    }

    /// Deterministic star replay (gateall seed 3 — the measured protocol).
    function _raiseStar() internal returns (bool ok) {
        uint256 starId = 90_003;
        uint32 base = 11_000 + 3 * 7919;
        for (uint8 im; im < 4 && !ok; im++) {
            engine.setBrainKind(starId, 2, base + uint32(im) * 101);
            uint32 walk = base + uint32(im) * 1_000_003;
            uint32 r = this.trainUntil(starId, rookie, walk, 0, 240);
            r = this.trainUntil(starId, uno, walk, r, 240);
            if (r > 440 || !this.allFinish(starId, uno)) continue;
            r = this.trainUntil(starId, mini, walk, r, 800);
            if (!this.allFinish(starId, mini)) continue;
            uint32 end = r + 2400;
            while (r < end) {
                this.trainOn(starId, pool[(r / 40) % 6], walk, r, 40, 0);
                r += 40;
                if (_allPool(starId)) {
                    ok = true;
                    break;
                }
            }
        }
    }

    /// R0: tiny corridor, single crate dead ahead at range 2 — fire is
    /// the obviously-best move every race; the column seeds fast.
    function _buildR0Crate() internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 8;
        bytes memory t = _blank(w, h);
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 3, 2, 0x10);
        _set(t, w, 3, 3, 0xF0);
        _set(t, w, 3, 4, 0x10);
        _set(t, w, 3, 5, 0x10);
        _set(t, w, 3, 6, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// Crate WALLS: full-width 0xF0 rows at stride midpoints (the G2
    /// family) — smash serially (slow), or shoot the line ahead while
    /// approaching (fast).
    function _buildCrateWall(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            // {5,7,9}[sel] == 5 + 2*sel — same strides, no per-iteration memory
            // array (via_ir went 1 stack slot too deep on batch-cold sims builds)
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = this._paintWall(strides, uint8(hSum), rnd);
    }

    function _paintWall(uint8[] memory strides, uint8 h, uint256 rnd) external returns (uint256 id) {
        uint8 w = 7;
        bytes memory t = _blank(w, h);
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            if (S >= 5) {
                uint256 cw = R + S / 2;
                _set(t, w, 2, cw, 0xF0);
                _set(t, w, 3, cw, 0xF0);
                _set(t, w, 4, cw, 0xF0);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// THE W3 CURRICULUM (w3-shooting-world.md rung ladder, masked
    /// 0x0F0 throughout): R0 point-blank -> gates -> mixed pool; eval
    /// on held-out G-family draws = the Trial-calibration band.
    function test_w3_curriculum() public {
        bool starOk = _raiseStar();
        console2.log("W3C star raised", starOk);
        if (!starOk) return;
        uint256 r0 = _buildR0Crate();
        uint256 g1a = _buildLadder(6, 0x71, true);
        uint256 g1b = _buildLadder(7, 0x7A, true);
        uint256 g2a = _buildCrateWall(6, 0x8E);
        uint256 g2b = _buildCrateWall(7, 0x97);
        uint256[3] memory holdout =
            [_buildLadder(7, 0x85, true), _buildCrateWall(7, 0xA8), _buildLadder(8, 0xB1, true)];
        for (uint8 k; k < 6; k++) {
            uint256 child = 54_000 + k;
            engine.promoteBrain(90_003, child, 600 + uint32(k));
            uint32 walk = 32_000 + uint32(k) * 7919;
            uint32 r;
            while (r < 160) {
                this.trainOn(child, r0, walk, r, 40, 0x0F0);
                r += 40;
            }
            while (r < 560) {
                uint256 trk = (r / 40) % 2 == 0 ? g1a : g1b;
                this.trainOn(child, trk, walk, r, 40, 0x0F0);
                r += 40;
            }
            while (r < 1360) {
                uint256 i4 = (r / 40) % 4;
                uint256 trk = i4 == 0 ? g1a : (i4 == 1 ? g2a : (i4 == 2 ? g1b : g2b));
                this.trainOn(child, trk, walk, r, 40, 0x0F0);
                r += 40;
            }
            console2.log("W3C child", k);
            for (uint256 u; u < 3; u++) {
                console2.log("  W3C holdout mean", u, this.meanX10(child, holdout[u]));
            }
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// W3 TRIAL CALIBRATION (the #21/#32 protocol): raise one strong
    /// curriculum child and one RAW child (no curriculum, flat 800), then
    /// 40 ROTATING-seed evals each on a fresh G1 draw — the band gap +
    /// grind tail sizes the W3 Trial bar.
    function test_w3_trial_calibration() public {
        bool starOk = _raiseStar();
        if (!starOk) return;
        uint256 r0 = _buildR0Crate();
        uint256 g1a = _buildLadder(6, 0x71, true);
        uint256 g1b = _buildLadder(7, 0x7A, true);
        uint256 g2a = _buildCrateWall(6, 0x8E);
        uint256 g2b = _buildCrateWall(7, 0x97);
        uint256 trial = _buildLadder(7, 0xBA, true); // fresh, never trained
        // strong: full curriculum (child-3 recipe, walk 32_000+3*7919)
        uint256 strong = 53_000;
        engine.promoteBrain(90_003, strong, 603);
        uint32 walk = 32_000 + 3 * 7919;
        uint32 r;
        while (r < 160) { this.trainOn(strong, r0, walk, r, 40, 0x0F0); r += 40; }
        while (r < 560) {
            this.trainOn(strong, (r / 40) % 2 == 0 ? g1a : g1b, walk, r, 40, 0x0F0);
            r += 40;
        }
        while (r < 1360) {
            uint256 i4 = (r / 40) % 4;
            this.trainOn(strong, i4 == 0 ? g1a : (i4 == 1 ? g2a : (i4 == 2 ? g1b : g2b)), walk, r, 40, 0x0F0);
            r += 40;
        }
        // weak: promoted, NO fire training at all (movement-only baseline)
        uint256 weak = 53_001;
        engine.promoteBrain(90_003, weak, 604);
        for (uint32 a; a < 40; a++) {
            console2.log("CAL strong attempt/mean", a, _rotEval(strong, trial, a));
        }
        for (uint32 a; a < 40; a++) {
            console2.log("CAL weak attempt/mean", a, _rotEval(weak, trial, a));
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    function _rotEval(uint256 id, uint256 trk, uint32 attempt) internal returns (uint32 mx10) {
        uint32 total;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint32 seedBase = uint32(uint256(keccak256(abi.encodePacked("w3trial", id, attempt))));
        for (uint32 rr = 0; rr < 8; rr++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4;
            cfg.seed = seedBase + rr * 977;
            cfg.nnExtInputs = true;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, cfg);
            total += fin ? steps : 100;
        }
        mx10 = total * 10 / 8;
    }

    /// PER-DRAW DIFFICULTY VARIANCE: the calibration child (611-class
    /// on holdouts) collapsed to 942+ on fresh draw 0xBA — is the
    /// crate-gate family wildly draw-variant (Trial needs multi-draw or
    /// par normalization), or did fixed-seed evals flatter? One strong
    /// child, 8 distinct fresh draws, rotating seeds, 5 attempts each.
    function test_w3_draw_variance() public {
        bool starOk = _raiseStar();
        if (!starOk) return;
        uint256 r0 = _buildR0Crate();
        uint256 g1a = _buildLadder(6, 0x71, true);
        uint256 g1b = _buildLadder(7, 0x7A, true);
        uint256 g2a = _buildCrateWall(6, 0x8E);
        uint256 g2b = _buildCrateWall(7, 0x97);
        uint256 strong = 52_000;
        engine.promoteBrain(90_003, strong, 603);
        uint32 walk = 32_000 + 3 * 7919;
        uint32 r;
        while (r < 160) { this.trainOn(strong, r0, walk, r, 40, 0x0F0); r += 40; }
        while (r < 560) {
            this.trainOn(strong, (r / 40) % 2 == 0 ? g1a : g1b, walk, r, 40, 0x0F0);
            r += 40;
        }
        while (r < 1360) {
            uint256 i4 = (r / 40) % 4;
            this.trainOn(strong, i4 == 0 ? g1a : (i4 == 1 ? g2a : (i4 == 2 ? g1b : g2b)), walk, r, 40, 0x0F0);
            r += 40;
        }
        uint8[8] memory salts = [uint8(0x85), 0xBA, 0xC7, 0xD0, 0xD9, 0xE2, 0xEB, 0xF4];
        for (uint256 d; d < 8; d++) {
            uint256 trk = _buildLadder(uint8(6 + (d % 3)), salts[d], true);
            for (uint32 a; a < 5; a++) {
                console2.log("VAR draw/attempt/mean", d, a, _rotEval(strong, trk, 100 + uint32(d) * 10 + a));
            }
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// W3 BREADTH (LAW 2 at draw-class granularity): the 4-track pool
    /// produced draw-class specialists; fund a 10-track G-pool (5 gate +
    /// 5 wall, varied salts/nJ) at 2400 races and measure the draw-pass
    /// rate across the 8 variance salts (rotating seeds, bar 750).
    function test_w3_breadth() public {
        bool starOk = _raiseStar();
        if (!starOk) return;
        uint256 r0 = _buildR0Crate();
        uint256[] memory gp = new uint256[](10);
        uint8[5] memory gs = [uint8(0x71), 0x7A, 0x33, 0x44, 0x55];
        uint8[5] memory ws = [uint8(0x8E), 0x97, 0x11, 0x22, 0xA1];
        for (uint256 i; i < 5; i++) {
            gp[i] = _buildLadder(uint8(6 + (i % 3)), gs[i], true);
            gp[5 + i] = _buildCrateWall(uint8(6 + (i % 3)), ws[i]);
        }
        for (uint8 k; k < 3; k++) {
            uint256 child = 51_000 + k;
            engine.promoteBrain(90_003, child, 500 + uint32(k));
            uint32 walk = 33_000 + uint32(k) * 7919;
            uint32 r;
            while (r < 160) { this.trainOn(child, r0, walk, r, 40, 0x0F0); r += 40; }
            while (r < 2560) {
                this.trainOn(child, gp[(r / 40) % 10], walk, r, 40, 0x0F0);
                r += 40;
            }
            uint8[8] memory evals = [uint8(0x85), 0xBA, 0xC7, 0xD0, 0xD9, 0xE2, 0xEB, 0xF4];
            for (uint256 d; d < 8; d++) {
                uint256 trk = _buildLadder(uint8(6 + (d % 3)), evals[d], true);
                uint32 best = 1000;
                for (uint32 a; a < 3; a++) {
                    uint32 mn = _rotEval(child, trk, 200 + uint32(d) * 10 + a);
                    if (mn < best) best = mn;
                }
                console2.log("BRD child/draw/best-of-3", k, d, best);
            }
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// W4 SHOOT TRIAL CALIBRATION (#32 protocol, mirrors the jump one):
    /// breadth-trained shooter vs movement-only promoted pet, 40 rotating
    /// attempts each on the 0xE2 trial track (the mastered-class draw) —
    /// converts the 650 DRAFT bar into a measured one.
    function test_shoot_trial_calibration() public {
        bool starOk = _raiseStar();
        if (!starOk) return;
        uint256 r0 = _buildR0Crate();
        uint256 g1a = _buildLadder(6, 0x71, true);
        uint256 g1b = _buildLadder(7, 0x7A, true);
        uint256 g2a = _buildCrateWall(6, 0x8E);
        uint256 g2b = _buildCrateWall(7, 0x97);
        uint256 trial = _buildLadder(8, 0xE2, true);
        // the BREADTH recipe (10-track pool, walk 33_000) — the children
        // measured mastering 0xE2 at 516-591 best-of-3 rotating
        uint256[] memory gp = new uint256[](10);
        {
            uint8[5] memory gs = [uint8(0x71), 0x7A, 0x33, 0x44, 0x55];
            uint8[5] memory ws2 = [uint8(0x8E), 0x97, 0x11, 0x22, 0xA1];
            for (uint256 i; i < 5; i++) {
                gp[i] = _buildLadder(uint8(6 + (i % 3)), gs[i], true);
                gp[5 + i] = _buildCrateWall(uint8(6 + (i % 3)), ws2[i]);
            }
        }
        g1a; g1b; g2a; g2b; // built above, part of gp via same salts
        uint256 strong = 51_000; // the breadth run's child-0 id + recipe
        engine.promoteBrain(90_003, strong, 500);
        uint32 walk = 33_000;
        uint32 r;
        while (r < 160) { this.trainOn(strong, r0, walk, r, 40, 0x0F0); r += 40; }
        while (r < 2560) {
            this.trainOn(strong, gp[(r / 40) % 10], walk, r, 40, 0x0F0);
            r += 40;
        }
        uint256 weak = 45_001;
        engine.promoteBrain(90_003, weak, 604); // movement-only
        for (uint32 a; a < 40; a++) {
            console2.log("SCAL strong attempt/mean", a, _rotEval(strong, trial, a));
        }
        for (uint32 a; a < 40; a++) {
            console2.log("SCAL weak attempt/mean", a, _rotEval(weak, trial, a));
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// GENESIS STARS (launch ops step 1): produce the three starter
    /// majors via the measured recipes and EXPORT their weights —
    /// ladder-major (the star), ring-major (venturi-heavy youth),
    /// balanced (broad M4c-style youth). Weights logged word-by-word
    /// for the on-chain import (setNNBrainWeights -> setStarterLine).
    function test_genesis_stars() public {
        // 1) LADDER-MAJOR: the measured star (gateall seed 3)
        bool ok1 = _raiseStar();
        console2.log("GSTAR ladder-major raised", ok1);
        if (ok1) _dumpBrain("GSTAR LADDER", 90_003);
        // 2) RING-MAJOR: venturi-heavy youth (rookie -> uno -> venturi pool)
        uint256 ringId = 89_000;
        bool ok2;
        {
            uint256[] memory vpool = new uint256[](4);
            vpool[0] = _buildVenturi(0x0A);
            vpool[1] = _buildVenturi(0x0B);
            vpool[2] = _buildVenturi(0x0E);
            vpool[3] = _buildVenturi(0x2D);
            uint32 base = 21_000;
            for (uint8 im; im < 4 && !ok2; im++) {
                engine.setBrainKind(ringId, 2, base + uint32(im) * 101);
                uint32 walk = base + uint32(im) * 1_000_003;
                uint32 r = this.trainUntil(ringId, rookie, walk, 0, 240);
                r = this.trainUntil(ringId, uno, walk, r, 240);
                if (r > 440 || !this.allFinish(ringId, uno)) continue;
                uint32 end = r + 3200;
                while (r < end) {
                    this.trainOn(ringId, vpool[(r / 40) % 4], walk, r, 40, 0);
                    r += 40;
                    if (r % 240 == 0) {
                        bool all = true;
                        for (uint256 i; i < 4 && all; i++) {
                            all = this.allFinish(ringId, vpool[i]);
                        }
                        if (all) { ok2 = true; break; }
                    }
                }
            }
            console2.log("GSTAR ring-major raised", ok2);
            if (ok2) {
                console2.log("GSTAR ring venturi-eval", this.meanX10(ringId, _buildVenturi(0x0C)));
                _dumpBrain("GSTAR RING", ringId);
            }
        }
        // 3) BALANCED: broad youth (6 ladders + 2 venturi, LAW-2 funded)
        uint256 balId = 88_000;
        bool ok3;
        if (false) {
            uint256[] memory bpool = new uint256[](8);
            for (uint256 i; i < 6; i++) {
                bpool[i] = pool[i];
            }
            bpool[6] = _buildVenturi(0x0A);
            bpool[7] = _buildVenturi(0x0B);
            uint32 base = 22_000;
            for (uint8 im; im < 4 && !ok3; im++) {
                engine.setBrainKind(balId, 2, base + uint32(im) * 101);
                uint32 walk = base + uint32(im) * 1_000_003;
                uint32 r = this.trainUntil(balId, rookie, walk, 0, 240);
                r = this.trainUntil(balId, uno, walk, r, 240);
                if (r > 440 || !this.allFinish(balId, uno)) continue;
                r = this.trainUntil(balId, mini, walk, r, 800);
                if (!this.allFinish(balId, mini)) continue;
                uint32 end = r + 4800;
                while (r < end) {
                    this.trainOn(balId, bpool[(r / 40) % 8], walk, r, 40, 0);
                    r += 40;
                    if (r % 240 == 0) {
                        bool all = true;
                        for (uint256 i; i < 8 && all; i++) {
                            all = this.allFinish(balId, bpool[i]);
                        }
                        if (all) { ok3 = true; break; }
                    }
                }
            }
            console2.log("GSTAR balanced raised", ok3);
            if (ok3) _dumpBrain("GSTAR BALANCED", balId);
        }
        // Trial-style verification for each on unseen ladders
        for (uint256 u; u < 2; u++) {
            if (ok1) console2.log("GSTAR ladder unseen", u, this.meanX10(90_003, unseen[u]));
            if (ok2) console2.log("GSTAR ring unseen-ladder", u, this.meanX10(ringId, unseen[u]));
            if (ok3) console2.log("GSTAR balanced unseen", u, this.meanX10(balId, unseen[u]));
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// Balanced-line hunt: the M4c broad-youth recipe at 8 imprints
    /// (the first 4-imprint attempt missed — #33b territory).
    function test_balanced_hunt() public {
        uint256 balId = 88_000;
        bool ok3;
        uint256[] memory bpool = new uint256[](8);
        for (uint256 i; i < 6; i++) {
            bpool[i] = pool[i];
        }
        bpool[6] = _buildVenturi(0x0A);
        bpool[7] = _buildVenturi(0x0B);
        uint32 base = 23_000;
        for (uint8 im; im < 8 && !ok3; im++) {
            engine.setBrainKind(balId, 2, base + uint32(im) * 101);
            uint32 walk = base + uint32(im) * 1_000_003;
            uint32 r = this.trainUntil(balId, rookie, walk, 0, 240);
            r = this.trainUntil(balId, uno, walk, r, 240);
            if (r > 440 || !this.allFinish(balId, uno)) continue;
            r = this.trainUntil(balId, mini, walk, r, 800);
            if (!this.allFinish(balId, mini)) continue;
            uint32 end = r + 4800;
            while (r < end) {
                this.trainOn(balId, bpool[(r / 40) % 8], walk, r, 40, 0);
                r += 40;
                if (r % 240 == 0) {
                    bool all = true;
                    for (uint256 i; i < 8 && all; i++) {
                        all = this.allFinish(balId, bpool[i]);
                    }
                    if (all) { ok3 = true; break; }
                }
            }
        }
        console2.log("BAL raised", ok3);
        if (ok3) {
            console2.log("BAL venturi-eval", this.meanX10(balId, _buildVenturi(0x0C)));
            for (uint256 u; u < 3; u++) {
                console2.log("BAL unseen ladder", u, this.meanX10(balId, unseen[u]));
            }
            _dumpBrain("BAL", balId);
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    function _dumpBrain(string memory tag, uint256 id) internal view {
        (uint8 kind, uint256[] memory words) = engine.getNNBrain(id);
        console2.log(tag, "kind/words", kind, words.length);
        for (uint256 i; i < words.length; i++) {
            console2.log(tag, i, words[i]);
        }
    }

    /// Venturi builder (ported): salt-varied ring, goo texture.
    function _buildVenturi(uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("venturi", salt)));
        uint8 W = 13;
        uint8 H = 13;
        bytes memory t = new bytes(uint256(W) * uint256(H));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x11));
        }
        for (uint256 x = 1; x <= 11; x++) {
            _set(t, W, x, 1, 0x10);
            _set(t, W, x, 11, 0x10);
        }
        for (uint256 y = 1; y <= 11; y++) {
            _set(t, W, 1, y, 0x10);
            _set(t, W, 11, y, 0x10);
        }
        for (uint256 y = 2; y <= 10; y++) {
            _set(t, W, 2, y, 0x12);
        }
        bool gooTop = (rnd & 1) == 1;
        if (gooTop) {
            for (uint256 y = 2; y <= 5; y++) {
                _set(t, W, 10, y, 0x12);
            }
        } else {
            for (uint256 y = 7; y <= 10; y++) {
                _set(t, W, 10, y, 0x12);
            }
        }
        uint256 sy = 5 + (rnd >> 1) % 3;
        _set(t, W, 1, sy, 0x18);
        _set(t, W, 11, 6, 0x14);
        id = tm.addTrack(W, H, t);
    }

    // ---- the measurement ---------------------------------------------------

    function test_shoot_arising() public {
        bool starOk = _raiseStar();
        console2.log("SHOOT star raised", starOk);
        if (!starOk) return;
        // crate-gate content: 2 training rungs + 1 held-out eval
        uint256 g1a = _buildLadder(6, 0x71, true);
        uint256 g1b = _buildLadder(7, 0x7A, true);
        uint256 g1eval = _buildLadder(7, 0x85, true);
        for (uint8 k; k < 4; k++) {
            uint256 child = 57_000 + k;
            engine.promoteBrain(90_003, child, 700 + uint32(k));
            // baseline: frozen promoted child (pure movement; must
            // contact-smash or detour through the gates)
            uint32 base0 = this.meanX10(child, g1eval);
            uint32 mv0 = this.meanX10(child, unseen[k]);
            // raise ONLY the fire columns on the crate rungs
            uint32 walk = 30_000 + uint32(k) * 7919;
            uint32 r;
            while (r < 800) {
                uint256 trk = (r / 40) % 2 == 0 ? g1a : g1b;
                this.trainOn(child, trk, walk, r, 40, 0x0F0);
                r += 40;
            }
            uint32 base1 = this.meanX10(child, g1eval);
            uint32 mv1 = this.meanX10(child, unseen[k]);
            console2.log("SHOOT child eval before/after", k, base0, base1);
            console2.log("  SHOOT movement before/after", k, mv0, mv1);
        }
        assertGt(uint256(1), 0, "apparatus");
    }
}
