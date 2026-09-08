// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// CURRICULUM M7 SIMULATION — research harness, not a regression test.
//
// THE QUESTION (movement-curriculum.md rung M7 "Starts & symmetry":
// position-independent competence via multi-start rotation). The measured GRR
// spine (M0-M3: rookie -> 1J -> 3J -> 6-ladder pool with an all-pool gate)
// trains and EVALS every ladder from ONE fixed start cell (x=3, row 1). Does
// that youth breed a brain that only knows how to drive from that entry point?
//
// Engine facts that shape this experiment (verified in src/QRaceEngine.sol):
//   * Ladders are SINGLE-START (numStarts=1). The D13 training start-rotation
//     (QRaceEngine.sol:1112-1121) only fires when numStarts>1 AND the track is
//     equidistantStarts AND training==true; and eval races (meanX10) set
//     training=false, so startOff=0 and the solo car ALWAYS begins at
//     starts[0]. => Neither training nor eval varies a solo ladder's start by
//     seed. Start variety therefore has to be AUTHORED into the track data.
//   * stateHash (QRaceEngine.sol:292) is pure LOCAL texture (4 neighbour flags
//     at lookahead=speed), never absolute x/y; the ladder background 0x01 is
//     F_WALL. So moving the single 0x18 start cell to a different column / row
//     changes the car's ENTRY sequence of local textures without touching the
//     junction bodies — a genuine, position-only perturbation.
//
// Design (two arms, 6 fresh seeds each, seed bases 11_000 + s*7919, s=30..35):
//   Arm A (baseline): exact M0-M3 arc, final pool = the 6 standard ladders
//                     (_buildPool6, start x=3 row 1), all-6 gate — identical to
//                     CurriculumM4Sim arm A.
//   Arm S (starts):   identical arc, but the final pool's 6 ladders are the
//                     SAME 6 bodies re-authored with VARIED START POSITIONS —
//                     per-track (sx in {2,3,4}, srow in {1,2}) drawn from a
//                     fresh keccak("m7track", salt) so salt bookkeeping is
//                     independent of the ladder-body keccak("track", salt).
//                     All-6 finish gate as usual.
//
// Frozen eval for BOTH arms (production nerves eps=4, DNF=100, mean*10/8):
//   (1) kind=std     : the 5 standard unseen ladders AS-IS (start x=3 row 1;
//                      salts 0x11/0x22/0x33/0x44/0x55, nJ 6/7/8/8/7). Does
//                      start-variety youth COST standard-start generality?
//   (2) kind=shifted : the SAME 5 unseen bodies RE-AUTHORED with shifted starts
//                      — x=2 (row 1) and x=4 (row 1) variants, 10 evals. Does
//                      arm S handle novel start positions better than arm A?
//
// Helpers (trainOn/meanX10/allFinish/trainUntil/_buildLadder/_paint/_set and
// the arc _runArm) are copied VERBATIM from test/CurriculumM4Sim.t.sol so the
// recipe is identical; _paintAt/_buildLadderStart add the relocated start.
//
// Run: FOUNDRY_PROFILE=sims forge test --match-test test_curriculum_m7 -vv
// Output: parseable console lines with the "M7" prefix (see logging below).

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract CurriculumM7Sim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[5] unseen; // standard unseen ladders (start x=3 row 1), never trained
    uint256[5] unseenX2; // same 5 bodies, start relocated to x=2 row 1
    uint256[5] unseenX4; // same 5 bodies, start relocated to x=4 row 1

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        uno = _buildLadder(1, 0xA1);
        mini = _buildLadder(3, 0xB2);
        uint8[5] memory nJs = [uint8(6), 7, 8, 8, 7];
        uint8[5] memory salts = [uint8(0x11), 0x22, 0x33, 0x44, 0x55];
        for (uint256 i; i < 5; i++) {
            unseen[i] = _buildLadder(nJs[i], salts[i]);
            unseenX2[i] = _buildLadderStart(nJs[i], salts[i], 2, 1);
            unseenX4[i] = _buildLadderStart(nJs[i], salts[i], 4, 1);
        }
    }

    // ---- helpers copied VERBATIM from CurriculumM4Sim.t.sol -----------------

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// Varied speed ladder with keccak-derived per-track strides and
    /// fast-side pattern (salt makes each track a genuinely different
    /// layout of the same complexity idioms).
    function _buildLadder(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            // {5,7,9}[sel] == 5 + 2*sel — same strides, no per-iteration memory
            // array (via_ir went 1 stack slot too deep on batch-cold sims builds)
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = _paint(strides, uint8(hSum), rnd);
    }

    function _paint(uint8[] memory strides, uint8 h, uint256 rnd) internal returns (uint256 id) {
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
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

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
            cfg.alphaPpm = engine.brainKind(id) == 0 ? 100_000 : 6_250;
            cfg.nnExtInputs = true;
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
            cfg.raceEps[0] = 4; // production nerves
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

    /// Gated rung: train until the graduation probe passes or cap.
    function trainUntil(uint256 id, uint256 trk, uint32 seedBase, uint32 r0, uint32 cap)
        external
        returns (uint32 r)
    {
        r = r0;
        uint32 end = r0 + cap;
        while (r < end) {
            this.trainOn(id, trk, seedBase, r, 40);
            r += 40;
            if (this.allFinish(id, trk)) break;
        }
    }

    function _allPool(uint256 id, uint256[] memory pool) internal returns (bool) {
        for (uint256 i; i < pool.length; i++) {
            if (!this.allFinish(id, pool[i])) return false;
        }
        return true;
    }

    // ---- start-variety builders (M7-specific) ------------------------------

    /// SAME ladder body as _buildLadder(nJ, salt) — identical keccak("track",
    /// salt) strides and fast-side pattern — but the single 0x18 start cell is
    /// placed at (sx, srow) instead of (3, 1). srow in {1,2} and sx in {2,3,4}
    /// are the only combinations guaranteed to land on an open corridor cell
    /// (row 1 pre-junction: only x=3 is open at row 1, but the down-neighbour
    /// at row 2 = junction-top R has x=2,3,4 all open, so any sx in {2,3,4}
    /// connects; row 2 = junction top has x=2,3,4 open directly). Everything
    /// else is byte-identical to _buildLadder, so only the ENTRY point moves.
    function _buildLadderStart(uint8 nJ, uint8 salt, uint8 sx, uint8 srow) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            // {5,7,9}[sel] == 5 + 2*sel — same strides, no per-iteration memory
            // array (via_ir went 1 stack slot too deep on batch-cold sims builds)
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = _paintAt(strides, uint8(hSum), rnd, sx, srow);
    }

    /// _paint with a relocated start. The junction bodies are painted first,
    /// then the start is stamped LAST so a deeper start (srow=2) overwrites the
    /// junction-top/lane cell it lands on and always wins. (3,1) is left as
    /// F_WALL background unless sx=3,srow=1, in which case this is byte-for-byte
    /// _paint's output.)
    function _paintAt(uint8[] memory strides, uint8 h, uint256 rnd, uint8 sx, uint8 srow)
        internal
        returns (uint256 id)
    {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sxL) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sxL, r, 0x10);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14); // finish (bottom centre)
        _set(t, w, sx, srow, 0x18); // relocated start, stamped last so it wins
        id = tm.addTrack(w, h, t);
    }

    function _buildPool6() internal returns (uint256[] memory pool) {
        pool = new uint256[](6);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
    }

    /// Arm S youth pool: the SAME 6 ladder bodies as _buildPool6, each with a
    /// keccak("m7track", salt)-derived start offset (sx in {2,3,4}, srow in
    /// {1,2}). Fresh prefix keeps salt bookkeeping independent of the body salt.
    function _buildPool6Varied() internal returns (uint256[] memory pool) {
        pool = new uint256[](6);
        for (uint256 i; i < 6; i++) {
            uint8 salt = uint8(0x60 + i * 7);
            uint8 nJ = uint8(6 + (i % 3));
            uint256 rp = uint256(keccak256(abi.encodePacked("m7track", salt)));
            uint8 sx = uint8(2 + (rp % 3)); // {2,3,4}
            uint8 srow = uint8(1 + ((rp >> 8) & 1)); // {1,2}
            pool[i] = _buildLadderStart(nJ, salt, sx, srow);
        }
    }

    // ---- the arc (copied VERBATIM from CurriculumM4Sim._runArm) -------------

    /// One seed's full M0-M3 arc into the given final pool (all-pool gate),
    /// up to 4 imprints. Returns graduation, cumulative races in the final
    /// imprint, and imprints used.
    function _runArm(uint8 s, uint256 id, uint256[] memory pool)
        internal
        returns (bool ok, uint32 races, uint8 imprints)
    {
        uint8 P = uint8(pool.length);
        uint32 base = 11_000 + uint32(s) * 7919;
        uint32 r;
        for (uint8 im; im < 4 && !ok; im++) {
            imprints = im + 1;
            engine.setBrainKind(id, 2, base + uint32(im) * 101);
            uint32 walk = base + uint32(im) * 1_000_003;
            r = this.trainUntil(id, rookie, walk, 0, 240);
            r = this.trainUntil(id, uno, walk, r, 240);
            if (r > 440 || !this.allFinish(id, uno)) continue;
            r = this.trainUntil(id, mini, walk, r, 800);
            if (!this.allFinish(id, mini)) continue;
            uint32 end = r + 2400;
            while (r < end) {
                this.trainOn(id, pool[(r / 40) % P], walk, r, 40);
                r += 40;
                if (_allPool(id, pool)) {
                    ok = true;
                    break;
                }
            }
        }
        races = r;
    }

    function _logArm(string memory arm, uint8 s, uint256 id, bool ok, uint32 races, uint8 imprints)
        internal
    {
        console2.log(
            string.concat(
                "M7 arm=", arm,
                " seed=", vm.toString(uint256(s)),
                " graduated=", vm.toString(ok),
                " races=", vm.toString(races),
                " imprints=", vm.toString(uint256(imprints))
            )
        );
        // (1) standard unseen ladders, start x=3 row 1
        for (uint256 u; u < 5; u++) {
            uint32 mn = ok ? this.meanX10(id, unseen[u]) : 1000;
            console2.log(
                string.concat(
                    "M7 arm=", arm,
                    " seed=", vm.toString(uint256(s)),
                    " kind=std u=", vm.toString(u),
                    " mean=", vm.toString(mn)
                )
            );
        }
        // (2) shifted-start variants: x=2 (even u) and x=4 (odd u), 10 evals
        for (uint256 i; i < 5; i++) {
            uint32 m2 = ok ? this.meanX10(id, unseenX2[i]) : 1000;
            console2.log(
                string.concat(
                    "M7 arm=", arm,
                    " seed=", vm.toString(uint256(s)),
                    " kind=shifted u=", vm.toString(i * 2),
                    " mean=", vm.toString(m2)
                )
            );
            uint32 m4 = ok ? this.meanX10(id, unseenX4[i]) : 1000;
            console2.log(
                string.concat(
                    "M7 arm=", arm,
                    " seed=", vm.toString(uint256(s)),
                    " kind=shifted u=", vm.toString(i * 2 + 1),
                    " mean=", vm.toString(m4)
                )
            );
        }
    }

    function test_curriculum_m7() public {
        for (uint8 s = 30; s <= 35; s++) {
            // Arm A: baseline 6-ladder pool, fixed start x=3 row 1
            uint256[] memory poolA = _buildPool6();
            uint256 idA = 59_000 + s;
            (bool okA, uint32 rA, uint8 imA) = _runArm(s, idA, poolA);
            _logArm("A", s, idA, okA, rA, imA);

            // Arm S: start-varied 6-ladder pool (same bodies, varied entry)
            uint256[] memory poolS = _buildPool6Varied();
            uint256 idS = 60_000 + s;
            (bool okS, uint32 rS, uint8 imS) = _runArm(s, idS, poolS);
            _logArm("S", s, idS, okS, rS, imS);
        }
        assertGt(uint256(6), 0, "apparatus");
    }
}
