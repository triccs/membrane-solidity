// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// X-AFF — AFFORDANCE GENERALIZATION (research/l2-rules-as-data.md, ruling 2+3):
// the load-bearing verification for the L2 "rules as data" architecture.
//
// Claim under test: the shipped FIRE senses are AFFORDANCE-shaped, not
// identity-shaped. The cone sense says "a fireable target is in the cone,"
// never "a CRATE is in the cone" — every crate-byte consumer routes through
// isCrate/isFireable, and the sense encoder lights cols 28-30 on RANGE, never
// on the tile's identity. Consequence, BY CONSTRUCTION: a brain that only ever
// trained on 0xF0 crates must engage a NOVEL fireable class (0xF1, the NOVA
// crate) IDENTICALLY, with zero retraining.
//
// Because NO code path reads the raw crate byte (only the isFireable predicate,
// the derived stateHash flag, and the coneTarget RANGE), the prediction is not
// merely statistical parity — it is a BYTE-IDENTICAL replay per seed. This
// harness asserts exactly that (replayHash equality) AND reports the decoded
// engagement table (fires / smashes / finish ticks) per arm.
//
// Substrate reuse: the ShootingSim movement-star -> promoteBrain -> masked-0x0F0
// fire-training recipe, plus its pbp fire decoding (lastAction 4-7 = fire,
// flags bit3 = crate smash).
//
// Run: FOUNDRY_PROFILE=sims forge test --match-contract XAffSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract XAffSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[] pool;

    uint8 constant CRATE = 0xF0;
    uint8 constant NOVA = 0xF1;

    struct Arm {
        uint32 fires;       // ticks the subject chose a fire action (lastAction 4-7)
        uint32 smashes;     // ticks the subject destroyed a fireable (flags bit3)
        uint32 finishTicks; // sum over 8 seeds of (finished ? steps : 100)
        uint32 finishes;    // races finished (of 8)
        uint32 minFin;      // min per-seed finish metric (spread floor)
        uint32 maxFin;      // max per-seed finish metric (spread ceiling)
    }

    // storage-backed results (de-stack the eval loop under via_ir): slot 0=F0,
    // 1=F1, 2=MIX.
    uint256[3] evalTracks;
    Arm[3] armStore;
    bytes32[8][3] hashStore;
    uint256 shooterId;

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
    }

    // ---- track machinery (ported from ShootingSim) ------------------------

    function _blank(uint8 w, uint8 h) internal pure returns (bytes memory t) {
        t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) t[i] = bytes1(uint8(0x01));
    }

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// Movement ladder (no crates) — the star-raising substrate.
    function _buildLadder(uint8 nJ, uint8 salt, bool crateGates) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        // crateGates ladders always use the ORIGINAL 0xF0 byte (training set)
        id = this._paintByte(strides, uint8(hSum), rnd, crateGates ? CRATE : 0, crateGates ? CRATE : 0);
    }

    /// The byte-parametrized ladder painter: geometry is a pure function of
    /// (strides, rnd), so the SAME salt yields IDENTICAL geometry for any crate
    /// byte pair. byteA==0 means "no crates" (movement ladder). For crate
    /// ladders each in-lane gate uses byteA on even junctions, byteB on odd
    /// (byteA==byteB => a single-class track; A!=B => the MIXED arm).
    function _paintByte(uint8[] memory strides, uint8 h, uint256 rnd, uint8 byteA, uint8 byteB)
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
            if (byteA != 0 && S >= 5) {
                // in-lane gate on the driving line, met head-on
                _set(t, w, fx, R + S / 2, (j % 2 == 0) ? byteA : byteB);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// Crate WALLS (G2 family) — full-width crate rows at stride midpoints.
    function _buildCrateWall(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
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
                _set(t, w, 2, cw, CRATE);
                _set(t, w, 3, cw, CRATE);
                _set(t, w, 4, cw, CRATE);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// Point-blank R0: single fireable dead ahead at range 2, byte-parametrized.
    function _buildR0(uint8 crateByte) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 8;
        bytes memory t = _blank(w, h);
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 3, 2, 0x10);
        _set(t, w, 3, 3, crateByte);
        _set(t, w, 3, 4, 0x10);
        _set(t, w, 3, 5, 0x10);
        _set(t, w, 3, 6, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // ---- training / eval protocol (ported from ShootingSim) ---------------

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

    /// Certified movement star (kind 2, id 90_003) — the gateall-seed-3 recipe.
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
                if (_allPool(starId)) { ok = true; break; }
            }
        }
    }

    /// Train a fire brain on ORDINARY 0xF0 crates ONLY (never sees 0xF1). The
    /// strong W3 curriculum (R0 point-blank -> gate ladders -> gate+wall mix),
    /// masked 0x0F0 throughout so movement stays frozen. Externalised to keep
    /// its many locals off the test function's stack (via_ir).
    function _trainShooter() external returns (uint256 shooter) {
        uint256 r0 = _buildR0(CRATE);
        uint256 g1a = _buildLadder(6, 0x71, true);
        uint256 g1b = _buildLadder(7, 0x7A, true);
        uint256 g2a = _buildCrateWall(6, 0x8E);
        uint256 g2b = _buildCrateWall(7, 0x97);
        shooter = 60_003;
        engine.promoteBrain(90_003, shooter, 603); // kind 3, movement frozen
        uint32 walk = 32_000 + 3 * 7919;
        uint32 r;
        while (r < 160) { this.trainOn(shooter, r0, walk, r, 40, 0x0F0); r += 40; }
        while (r < 560) {
            this.trainOn(shooter, (r / 40) % 2 == 0 ? g1a : g1b, walk, r, 40, 0x0F0);
            r += 40;
        }
        while (r < 1360) {
            uint256 i4 = (r / 40) % 4;
            this.trainOn(shooter, i4 == 0 ? g1a : (i4 == 1 ? g2a : (i4 == 2 ? g1b : g2b)), walk, r, 40, 0x0F0);
            r += 40;
        }
    }

    /// Build the three paired eval tracks from a FRESH salt (never trained):
    /// identical geometry, slot 0 = 0xF0, slot 1 = 0xF1, slot 2 = mixed.
    function _buildEvalTracks(uint8 salt) external {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8 nJ = 7;
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        evalTracks[0] = this._paintByte(strides, uint8(hSum), rnd, CRATE, CRATE);
        evalTracks[1] = this._paintByte(strides, uint8(hSum), rnd, NOVA, NOVA);
        evalTracks[2] = this._paintByte(strides, uint8(hSum), rnd, CRATE, NOVA);
    }

    /// 8 rotating-seed evals on evalTracks[slot]; decodes the pbp for
    /// fires/smashes and records the per-seed replayHash into storage so the
    /// caller can assert byte-identity across arms. Single-car field => pbp is
    /// snaps x 3 bytes {x,y,flags}. Writes armStore[slot], hashStore[slot].
    function armEval(uint256 id, uint256 slot, uint32 seedBase) external {
        uint256 trk = evalTracks[slot];
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        Arm memory a;
        a.minFin = type(uint32).max;
        for (uint32 r = 0; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4;
            cfg.seed = seedBase + r * 977;
            cfg.nnExtInputs = true;
            vm.recordLogs();
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, cfg);
            (,,,,, bytes32 rh,,,) = engine.getLastRace(address(this));
            hashStore[slot][r] = rh;
            (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
            uint256 snaps = pbp.length / 3;
            for (uint256 t = 1; t < snaps; t++) {
                uint8 f = uint8(pbp[t * 3 + 2]);
                uint8 la = f >> 4;
                if (la >= 4 && la <= 7) a.fires++;
                if (f & 8 != 0) a.smashes++;
            }
            uint32 fm = fin ? steps : 100;
            a.finishTicks += fm;
            if (fin) a.finishes++;
            if (fm < a.minFin) a.minFin = fm;
            if (fm > a.maxFin) a.maxFin = fm;
        }
        armStore[slot] = a;
    }

    // ---- the measurement ---------------------------------------------------

    function test_xaff_fire_affordance() public {
        bool starOk = _raiseStar();
        console2.log("XAFF star raised", starOk);
        if (!starOk) return;

        shooterId = this._trainShooter();
        console2.log("XAFF shooter trained (0xF0 only), id", shooterId);

        this._buildEvalTracks(0xC3); // 0xC3 never appeared in training
        uint32 eseed = uint32(uint256(keccak256("xaff-eval")));
        this.armEval(shooterId, 0, eseed);
        this.armEval(shooterId, 1, eseed);
        this.armEval(shooterId, 2, eseed);

        _report("0xF0 (crate)", 0);
        _report("0xF1 (NOVA) ", 1);
        _report("MIXED F0/F1", 2);

        // --- byte-identity: the affordance claim in its strongest form ---
        bool idF1 = true;
        bool idMix = true;
        for (uint256 k; k < 8; k++) {
            if (hashStore[1][k] != hashStore[0][k]) idF1 = false;
            if (hashStore[2][k] != hashStore[0][k]) idMix = false;
        }
        console2.log("XAFF replayHash F0==F1 (all 8 seeds)", idF1);
        console2.log("XAFF replayHash F0==MIX (all 8 seeds)", idMix);

        // --- engagement parity (the measured claim) ---
        Arm memory f0 = armStore[0];
        Arm memory f1 = armStore[1];
        Arm memory mx = armStore[2];
        assertEq(f1.fires, f0.fires, "PARITY FAIL: fires (0xF1 vs 0xF0)");
        assertEq(f1.smashes, f0.smashes, "PARITY FAIL: smashes (0xF1 vs 0xF0)");
        assertEq(f1.finishTicks, f0.finishTicks, "PARITY FAIL: finishTicks (0xF1 vs 0xF0)");
        assertEq(mx.fires, f0.fires, "PARITY FAIL: fires (mixed vs 0xF0)");
        assertEq(mx.smashes, f0.smashes, "PARITY FAIL: smashes (mixed vs 0xF0)");
        assertEq(mx.finishTicks, f0.finishTicks, "PARITY FAIL: finishTicks (mixed vs 0xF0)");

        // Byte-identity is the strongest form of the claim. If it breaks, the
        // raw tile byte has leaked into the sense encoder or a seed input.
        assertTrue(idF1, "LEAK: F1 replay diverges from F0 (identity leakage)");
        assertTrue(idMix, "LEAK: mixed replay diverges from F0 (identity leakage)");

        // The shooter must actually ENGAGE (else parity is trivially 0==0).
        assertGt(f0.smashes, 0, "shooter never smashed a crate on the eval track");
    }

    function _report(string memory tag, uint256 slot) internal view {
        Arm memory a = armStore[slot];
        console2.log(
            string.concat(
                "XAFF ", tag,
                " fires=", vm.toString(a.fires),
                " smashes=", vm.toString(a.smashes)
            )
        );
        console2.log(
            string.concat(
                "     finishMeanX10=", vm.toString(a.finishTicks * 10 / 8),
                " finishes=", vm.toString(a.finishes),
                " spread=[", vm.toString(a.minFin), ",", vm.toString(a.maxFin), "]"
            )
        );
    }
}
