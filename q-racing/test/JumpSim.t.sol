// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// JUMP SIM — W4's arising measurement (mirror of ShootingSim): promote
// the star to kind 3, raise ONLY the JUMP column (nnTrainMask 0x100) on
// HURDLE content — ladders with full wall rows mid-corridor that ONLY a
// 2-cell jump crosses (movement-only pets DNF: the eval discriminates
// hard). Measures (a) jump arising, (b) movement preservation end-to-end.
//
// Run: FOUNDRY_PROFILE=sims forge test --match-test test_jump_arising -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {QBrainLib} from "../src/QBrainLib.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";
import {Vm} from "forge-std/Vm.sol";

contract JumpSim is Test {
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

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// The measured ladder builder; when `hurdles` is true, a full WALL
    /// row spans all three lanes at each stride midpoint — crossable ONLY
    /// by a 2-cell jump (heading down clears it: hop from the row above
    /// to the row below). The W4 hurdle family.
    function _buildLadder(uint8 nJ, uint8 salt, bool hurdles) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            // {5,7,9}[sel] == 5 + 2*sel — arithmetic instead of a per-iteration
            // memory array literal: byte-identical strides, one live memory
            // pointer fewer (via_ir went exactly 1 stack slot too deep here on
            // a cold sims build after the autopsy helpers grew the contract).
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = this._paint(strides, uint8(hSum), rnd, hurdles);
    }

    function _paint(uint8[] memory strides, uint8 h, uint256 rnd, bool hurdles)
        external
        returns (uint256 id)
    {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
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
            if (hurdles && S >= 5) {
                // FULL HURDLE row (0xE0, owner ruling 2026-09-05): jump-
                // required geometry — only a jump crosses a hurdle; walls
                // stay absolute. Requires S2.1 (jump-aware BFS/progress
                // edges over hurdle tiles) to validate and to give the
                // reward gradient past the hurdle. Movement-only pets
                // CANNOT finish -> the eval discriminates hard.
                uint256 hr = R + S / 2;
                _set(t, w, 2, hr, 0xE0);
                _set(t, w, 3, hr, 0xE0);
                _set(t, w, 4, hr, 0xE0);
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

    // ---- the measurement ---------------------------------------------------

    /// R0: a tiny corridor with ONE full hurdle row two cells from the
    /// start — the hurdle is unavoidable, jump exploration is constant,
    /// and the column seeds in a handful of races.
    function _buildR0() internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 3, 2, 0x10);
        _set(t, w, 2, 3, 0xE0);
        _set(t, w, 3, 3, 0xE0);
        _set(t, w, 4, 3, 0xE0);
        _set(t, w, 3, 4, 0x10);
        _set(t, w, 3, 5, 0x10);
        _set(t, w, 3, 6, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // ---- autopsy helpers ---------------------------------------------------

    uint256 constant OFF9_W2 = 1168;
    uint256 constant OUT9 = 9;
    uint256 constant MLP9_PARAMS = 1321;

    function _lane(uint256[] memory w, uint256 idx) internal pure returns (int256) {
        return int256(int16(uint16(w[idx / 16] >> ((idx % 16) * 16))));
    }

    function _unpack(uint256[] memory w) internal pure returns (int256[] memory m) {
        m = new int256[](MLP9_PARAMS);
        for (uint256 i; i < MLP9_PARAMS; i++) m[i] = _lane(w, i);
    }

    /// forward the child's model at an exact (hash, ext) observation
    function _qu9At(uint256 id, uint32 hash, uint32 ext) internal view returns (int256[9] memory qu) {
        (, uint256[] memory w) = engine.getNNBrain(id);
        int256[] memory m = _unpack(w);
        uint256[] memory active = QBrainLib.activeFrom(hash, ext);
        int256[16] memory h;
        QBrainLib.forwardMLP9(m, active, qu, h);
    }

    function _printQu(string memory tag, int256[9] memory qu) internal view {
        console2.log(tag);
        for (uint256 a; a < 9; a++) {
            console2.log(string.concat("  qu[", vm.toString(a), "] = ", vm.toString(qu[a])));
        }
    }

    /// count act==8 nibbles in one recorded training race at fixed eps
    function probeJumpCount(uint256 id, uint256 trk, uint8 eps, uint32 seed)
        external returns (uint256 jumps, uint256 ticks)
    {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        QRaceEngine.RaceCfg memory cfg;
        cfg.training = true;
        cfg.epsPct = eps;
        cfg.raceEps = new uint8[](0);
        cfg.seed = seed;
        cfg.alphaPpm = 6_250;
        cfg.nnExtInputs = true;
        cfg.nnTrainMask = 0x100;
        vm.recordLogs();
        engine.runRace(address(this), ids, trk, cfg);
        (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
        ticks = pbp.length / 3 - 1;
        for (uint256 t = 1; t <= ticks; t++) {
            if (uint8(pbp[t * 3 + 2]) >> 4 == 8) jumps++;
        }
    }

    /// MIXED content: ladder where alternating strides carry an in-lane
    /// crate (fast lane, mid-stride — the finding-#37 content law) or a
    /// full hurdle row — both verbs on one track.
    function _buildMixed(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = this._paintMix(strides, uint8(hSum), rnd);
    }

    function _paintMix(uint8[] memory strides, uint8 h, uint256 rnd) external returns (uint256 id) {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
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
                if (j % 2 == 0) {
                    _set(t, w, fx, R + S / 2, 0xF0); // in-lane crate stride
                } else {
                    uint256 hr = R + S / 2; // full hurdle row stride
                    _set(t, w, 2, hr, 0xE0);
                    _set(t, w, 3, hr, 0xE0);
                    _set(t, w, 4, hr, 0xE0);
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

    function _buildR0Crate() internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 3, 2, 0x10);
        _set(t, w, 3, 3, 0xF0);
        _set(t, w, 3, 4, 0x10);
        _set(t, w, 3, 5, 0x10);
        _set(t, w, 3, 6, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// ONE WORLD, ALL VERBS (owner question 2026-09-05): train fire AND
    /// jump together (mask 0x1F0) on mixed content — compare against the
    /// solo-trained bands (fire 508-717, jump 760-855) on pure-family
    /// evals plus mixed evals. Movement check as always.
    function test_combined_verbs() public {
        bool starOk = _raiseStar();
        console2.log("CMB star raised", starOk);
        if (!starOk) return;
        uint256 r0c = _buildR0Crate();
        uint256 r0h = _buildR0();
        uint256 mixA = _buildMixed(6, 0x71);
        uint256 mixB = _buildMixed(7, 0x7A);
        uint256 evC = _buildMixed(8, 0xC7); // crate-heavy? mixed evals:
        uint256 evH = _buildLadder(7, 0x85, true); // hurdle-only ladder
        uint256 evM = _buildMixed(7, 0xD0);
        for (uint8 k; k < 3; k++) {
            uint256 child = 50_000 + k;
            engine.promoteBrain(90_003, child, 400 + uint32(k));
            uint32 walk = 34_000 + uint32(k) * 7919;
            uint32 r;
            while (r < 120) { this.trainOn(child, r0c, walk, r, 40, 0x1F0); r += 40; }
            while (r < 240) { this.trainOn(child, r0h, walk, r, 40, 0x1F0); r += 40; }
            while (r < 1840) {
                this.trainOn(child, (r / 40) % 2 == 0 ? mixA : mixB, walk, r, 40, 0x1F0);
                r += 40;
            }
            console2.log("CMB child", k);
            console2.log("  CMB mixed-eval C", this.meanX10(child, evC));
            console2.log("  CMB hurdle-eval H", this.meanX10(child, evH));
            console2.log("  CMB mixed-eval M", this.meanX10(child, evM));
            console2.log("  CMB movement", this.meanX10(child, unseen[k]));
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// SEQUENTIAL-THEN-COMPOSE (the structure question): train fire
    /// solo (0x0F0, crate content) THEN jump solo (0x100, hurdle
    /// content) on the same brain — frozen columns mean neither step can
    /// touch the other — then eval on MIXED gauntlets zero-shot. If the
    /// verbs compose, the campaign is sequential worlds + a mixed
    /// capstone Trial.
    function test_sequential_compose() public {
        bool starOk = _raiseStar();
        console2.log("SEQ star raised", starOk);
        if (!starOk) return;
        uint256 r0c = _buildR0Crate();
        uint256 r0h = _buildR0();
        uint256 crA = _buildLadder(6, 0x71, false); // plain? need crate ladders:
        crA = _buildCrateLadder(6, 0x71);
        uint256 crB = _buildCrateLadder(7, 0x7A);
        uint256 huA = _buildLadder(6, 0x33, true);
        uint256 huB = _buildLadder(7, 0x44, true);
        uint256 evC = _buildMixed(8, 0xC7);
        uint256 evM = _buildMixed(7, 0xD0);
        uint256 evM2 = _buildMixed(6, 0xD9);
        for (uint8 k; k < 3; k++) {
            uint256 child = 49_000 + k;
            engine.promoteBrain(90_003, child, 300 + uint32(k));
            uint32 walk = 35_000 + uint32(k) * 7919;
            // phase 1: fire solo
            uint32 r;
            while (r < 120) { this.trainOn(child, r0c, walk, r, 40, 0x0F0); r += 40; }
            while (r < 920) {
                this.trainOn(child, (r / 40) % 2 == 0 ? crA : crB, walk, r, 40, 0x0F0);
                r += 40;
            }
            // phase 2: jump solo (fire columns now frozen too)
            while (r < 1040) { this.trainOn(child, r0h, walk, r, 40, 0x100); r += 40; }
            while (r < 1840) {
                this.trainOn(child, (r / 40) % 2 == 0 ? huA : huB, walk, r, 40, 0x100);
                r += 40;
            }
            console2.log("SEQ child", k);
            console2.log("  SEQ mixed C/M/M2", this.meanX10(child, evC), this.meanX10(child, evM), this.meanX10(child, evM2));
            console2.log("  SEQ movement", this.meanX10(child, unseen[k]));
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// JUMP TRIAL CALIBRATION (the #32 grind protocol): funded strong
    /// jumper vs movement-only promoted pet, 40 rotating-seed attempts
    /// each on the 0xBA trial track (the mastered-class eval) — sizes
    /// the W-jump bar (draft 550).
    function test_jump_trial_calibration() public {
        bool starOk = _raiseStar();
        if (!starOk) return;
        uint256 r0 = _buildR0();
        uint256 h1a = _buildLadder(6, 0x71, true);
        uint256 h1b = _buildLadder(7, 0x7A, true);
        uint256 h1c = _buildLadder(8, 0x33, true);
        uint256 trial = _buildLadder(6, 0xBA, true);
        uint256 strong = 46_000;
        engine.promoteBrain(90_003, strong, 100);
        uint32 walk = 37_000;
        uint32 r;
        while (r < 240) { this.trainOn(strong, r0, walk, r, 40, 0x100); r += 40; }
        while (r < 1840) {
            uint256 i3 = (r / 40) % 3;
            this.trainOn(strong, i3 == 0 ? h1a : (i3 == 1 ? h1b : h1c), walk, r, 40, 0x100);
            r += 40;
        }
        uint256 weak = 46_001;
        engine.promoteBrain(90_003, weak, 101); // movement-only, never jump-trained
        for (uint32 a; a < 40; a++) {
            console2.log("JCAL strong attempt/mean", a, _rotEvalJ(strong, trial, a));
        }
        for (uint32 a; a < 40; a++) {
            console2.log("JCAL weak attempt/mean", a, _rotEvalJ(weak, trial, a));
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    function _rotEvalJ(uint256 id, uint256 trk, uint32 attempt) internal returns (uint32 mx10) {
        uint32 total;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint32 seedBase = uint32(uint256(keccak256(abi.encodePacked("jtrial", id, attempt))));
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

    /// W4 FUNDED: the jump curriculum at doubled ladder budget (LAW 2)
    /// — R0 240 races then 1600 hurdle-ladder races (was 800). Does
    /// funding convert 760-855 into a Trial-grade band?
    function test_jump_funded() public {
        bool starOk = _raiseStar();
        console2.log("JF star raised", starOk);
        if (!starOk) return;
        uint256 r0 = _buildR0();
        uint256 h1a = _buildLadder(6, 0x71, true);
        uint256 h1b = _buildLadder(7, 0x7A, true);
        uint256 h1c = _buildLadder(8, 0x33, true);
        uint256 h1eval = _buildLadder(7, 0x85, true);
        uint256 h1eval2 = _buildLadder(6, 0xBA, true);
        for (uint8 k; k < 3; k++) {
            uint256 child = 47_000 + k;
            engine.promoteBrain(90_003, child, 100 + uint32(k));
            uint32 walk = 37_000 + uint32(k) * 7919;
            uint32 r;
            while (r < 240) { this.trainOn(child, r0, walk, r, 40, 0x100); r += 40; }
            while (r < 1840) {
                uint256 i3 = (r / 40) % 3;
                this.trainOn(child, i3 == 0 ? h1a : (i3 == 1 ? h1b : h1c), walk, r, 40, 0x100);
                r += 40;
            }
            console2.log("JF child evals", k, this.meanX10(child, h1eval), this.meanX10(child, h1eval2));
            console2.log("  JF movement", this.meanX10(child, unseen[k]));
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// CAPSTONE POLISH: sequential solo phases (as test_sequential_
    /// compose) THEN a funded mixed-polish phase (0x1F0, both columns
    /// start competent) — does polish convert mixed-gauntlet competence?
    function test_capstone_polish() public {
        bool starOk = _raiseStar();
        console2.log("CAP star raised", starOk);
        if (!starOk) return;
        uint256 r0c = _buildR0Crate();
        uint256 r0h = _buildR0();
        uint256 crA = _buildCrateLadder(6, 0x71);
        uint256 crB = _buildCrateLadder(7, 0x7A);
        uint256 huA = _buildLadder(6, 0x33, true);
        uint256 huB = _buildLadder(7, 0x44, true);
        uint256 mixA = _buildMixed(6, 0x8E);
        uint256 mixB = _buildMixed(7, 0x97);
        uint256 evC = _buildMixed(8, 0xC7);
        uint256 evM = _buildMixed(7, 0xD0);
        uint256 evM2 = _buildMixed(6, 0xD9);
        for (uint8 k; k < 3; k++) {
            uint256 child = 48_000 + k;
            engine.promoteBrain(90_003, child, 200 + uint32(k));
            uint32 walk = 36_000 + uint32(k) * 7919;
            uint32 r;
            while (r < 120) { this.trainOn(child, r0c, walk, r, 40, 0x0F0); r += 40; }
            while (r < 920) {
                this.trainOn(child, (r / 40) % 2 == 0 ? crA : crB, walk, r, 40, 0x0F0);
                r += 40;
            }
            while (r < 1040) { this.trainOn(child, r0h, walk, r, 40, 0x100); r += 40; }
            while (r < 1840) {
                this.trainOn(child, (r / 40) % 2 == 0 ? huA : huB, walk, r, 40, 0x100);
                r += 40;
            }
            // pre-polish mixed baseline
            uint32 pre = this.meanX10(child, evM2);
            // CAPSTONE: mixed polish, both verb columns + senses train
            while (r < 2640) {
                this.trainOn(child, (r / 40) % 2 == 0 ? mixA : mixB, walk, r, 40, 0x1F0);
                r += 40;
            }
            console2.log("CAP child pre-polish evM2", k, pre);
            console2.log("  CAP post C/M/M2", this.meanX10(child, evC), this.meanX10(child, evM), this.meanX10(child, evM2));
            console2.log("  CAP movement", this.meanX10(child, unseen[k]));
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    /// In-lane crate ladder (the finding-#37 content law): crate
    /// mid-stride in the fast lane.
    function _buildCrateLadder(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = this._paintCrate(strides, uint8(hSum), rnd);
    }

    function _paintCrate(uint8[] memory strides, uint8 h, uint256 rnd) external returns (uint256 id) {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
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
                _set(t, w, fx, R + S / 2, 0xF0);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// DEBUG: does mask-0x100 training change the jump column AT ALL?
    /// v2 and v3 evals were identical to the digit across different
    /// training walks — suspicion: column 8 never receives credit.
    function test_jump_column_debug() public {
        bool starOk = _raiseStar();
        if (!starOk) return;
        uint256 r0 = _buildR0();
        uint256 child = 55_000;
        engine.promoteBrain(90_003, child, 999);
        (, uint256[] memory before) = engine.getNNBrain(child);
        this.trainOn(child, r0, 40_000, 0, 120, 0x100);
        (, uint256[] memory afterW) = engine.getNNBrain(child);
        uint256 diffs;
        for (uint256 i; i < before.length; i++) {
            if (before[i] != afterW[i]) diffs++;
        }
        console2.log("DBG words changed of", diffs, before.length);

        // AUTOPSY 1: which PARAMS changed — are they all column 8?
        uint256 nonJumpChanged;
        for (uint256 p; p < MLP9_PARAMS; p++) {
            if (_lane(before, p) != _lane(afterW, p)) {
                bool isJumpCol = p >= OFF9_W2 && p < OFF9_W2 + 144 && (p - OFF9_W2) % OUT9 == 8;
                if (!isJumpCol) {
                    nonJumpChanged++;
                    console2.log("DBG NON-JUMP param changed", p);
                }
            }
        }
        console2.log("DBG non-jump params changed", nonJumpChanged);
        // jump-column lanes before/after
        for (uint256 j; j < 16; j++) {
            uint256 p = OFF9_W2 + j * OUT9 + 8;
            console2.log(string.concat("DBG jumpW2 j", vm.toString(j), " ",
                vm.toString(_lane(before, p)), " -> ", vm.toString(_lane(afterW, p))));
        }

        // AUTOPSY 2: qu at the HURDLE DECISION obs (3,2): hash U=Normal(4),
        // D=wall(hurdle), L/R wall -> 0x0004; ext = TierA present, all buckets 0.
        uint32 extA = uint32(1) << 26;
        _printQu("DBG qu at (3,2) pre-hurdle obs (hash 0x0004):", _qu9At(child, 0x0004, extA));
        // and the POST-jump obs (3,4): U=wall(hurdle), D=road -> 0x0040
        _printQu("DBG qu at (3,4) post-jump obs (hash 0x0040):", _qu9At(child, 0x0040, extA));

        // AUTOPSY 3: is jump actually taken while training? (eps 90 probe)
        (uint256 j90, uint256 t90) = this.probeJumpCount(child, r0, 90, 123_456);
        console2.log("DBG probe eps90 jumps/ticks", j90, t90);
        (uint256 j15, uint256 t15) = this.probeJumpCount(child, r0, 15, 123_457);
        console2.log("DBG probe eps15 jumps/ticks", j15, t15);

        // also: can the child finish R0 at all right now?
        console2.log("DBG r0 mean after 120 R0 races", this.meanX10(child, r0));
        // DISCRIMINATOR: same training but CALM exploration from the
        // start (s0 offset puts eps at the 15 floor immediately). If the
        // column goes positive now, eps-90 was poisoning the jump value
        // through chaotic post-jump trajectories (relocating verbs
        // bootstrap through what follows them).
        uint256 child2 = 55_001;
        engine.promoteBrain(90_003, child2, 998);
        this.trainOn(child2, r0, 41_000, 200, 120, 0x100);
        console2.log("DBG calm-eps r0 mean after 120", this.meanX10(child2, r0));
        (, uint256[] memory w2) = engine.getNNBrain(child2);
        for (uint256 j; j < 16; j++) {
            uint256 p = OFF9_W2 + j * OUT9 + 8;
            console2.log(string.concat("DBG calm jumpW2 j", vm.toString(j), " = ", vm.toString(_lane(w2, p))));
        }
        _printQu("DBG calm qu at (3,2):", _qu9At(child2, 0x0004, extA));
        assertGt(uint256(1), 0, "apparatus");
    }

    function test_jump_arising() public {
        bool starOk = _raiseStar();
        console2.log("JUMP star raised", starOk);
        if (!starOk) return;
        // hurdle content: 2 training rungs + 1 held-out eval
        uint256 r0 = _buildR0();
        uint256 h1a = _buildLadder(6, 0x71, true);
        uint256 h1b = _buildLadder(7, 0x7A, true);
        uint256 h1eval = _buildLadder(7, 0x85, true);
        for (uint8 k; k < 4; k++) {
            uint256 child = 56_000 + k;
            engine.promoteBrain(90_003, child, 800 + uint32(k));
            // baseline: frozen promoted child (movement-only pets cannot
            // cross a full hurdle row -> expect DNF-heavy)
            uint32 base0 = this.meanX10(child, h1eval);
            uint32 mv0 = this.meanX10(child, unseen[k]);
            // raise ONLY the JUMP column: R0 single-hurdle rung FIRST
            // (w4-jumping-world.md — jump-required progress is
            // all-or-nothing, so the column must be seeded where the
            // hurdle is unavoidable and exploration constant), THEN the
            // hurdle-ladder rungs.
            uint32 walk = 31_000 + uint32(k) * 7919;
            uint32 r;
            while (r < 240) {
                this.trainOn(child, r0, walk, r, 40, 0x100);
                r += 40;
            }
            while (r < 1040) {
                uint256 trk = (r / 40) % 2 == 0 ? h1a : h1b;
                this.trainOn(child, trk, walk, r, 40, 0x100);
                r += 40;
            }
            uint32 base1 = this.meanX10(child, h1eval);
            uint32 mv1 = this.meanX10(child, unseen[k]);
            console2.log("JUMP child eval before/after", k, base0, base1);
            console2.log("  JUMP movement before/after", k, mv0, mv1);
        }
        assertGt(uint256(1), 0, "apparatus");
    }
}
