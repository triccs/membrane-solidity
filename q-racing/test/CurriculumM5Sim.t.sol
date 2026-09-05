// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// CURRICULUM M5 SIMULATION — research harness, not a regression test.
//
// THE QUESTION (movement-curriculum.md rung M5 "Signs & mirrors" — the
// CONCEPT rung): the measured GRR spine (M0-M3: rookie -> 1J -> 3J ->
// 6-track ladder pool with an all-pool graduation gate) certifies
// generalizers on the LADDER family. M4 showed that ADDING the line-spread
// family to the youth pool buys line-spread generality with no ladder cost
// (finding #16, coverage pays forward). Rung M5 is different in kind: the
// correct turn is authored into the WORLD'S language — a realm-channel
// SIGNPOST (finding #14: a certified reader scores 102/102 on mirror pairs,
// impossible for a blind pet). The junctions are flag-aliased, so the ONLY
// consistent predictor of the correct side is the ext-plane channel.
//
// Does M5 youth coverage create signpost READING the way M4 created
// line-spread generality — measured as BOTH-MIRROR competence, with no
// ladder cost?
//
// Design (two arms, 6 fresh seeds each, seed bases 11_000 + s*7919, s=30..35):
//   Arm A (baseline): the exact M0-M3 arc, final pool = 6 ladders, all-6 gate.
//   Arm B (M5):       identical arc, final pool = the same 6 ladders PLUS 2
//                     mirror/signpost realm tracks (distinct salts, opposite
//                     orientation so the channel is the only cross-track
//                     predictor), all-8 gate.
//   Up to 4 imprints per seed (re-imprint on stalled arc), gateAll each pool.
//
// Frozen eval for BOTH arms:
//   - 5 standard unseen ladders (salts 0x11,0x22,0x33,0x44,0x55; nJ 6,7,8,8,7)
//   - 2 unseen mirror PAIRS (fresh salts). Each pair is a true layout mirror:
//     the L member's correct side is left, the R member's is right, same
//     geometry otherwise. A BLIND pet (fixed turn) aces one member and pays
//     +2/junction on the other; a READER aces BOTH. We report per-mirror
//     means (kind=mirrorL / kind=mirrorR) so reading is directly visible.
//   meanX10: 8 eval races at production nerves (eps 4), DNF=100, mean*10/8.
//
// Helpers (trainOn/meanX10/allFinish/trainUntil/_allPool/_runArm/_buildLadder/
// _paint/_set) are copied VERBATIM from test/CurriculumM4Sim.t.sol so the
// recipe is identical. The mirror family (_buildSignposts/_buildMirror) is a
// salt-varied port of Gate3FinalSim's realm-channel signpost geometry: v3
// stride-7 junctions where channel 0 marks the correct corridor and the wrong
// side is a +2-tick detour jog, canonically invisible at the flag-aliased
// junction. keccak("mirror", salt) picks the layout (junction count); the
// corrLeft flag picks orientation, so same-salt L/R members are true mirrors.
//
// Run: FOUNDRY_PROFILE=sims forge test --match-test test_curriculum_m5 -vv
// Output: parseable console lines with the "M5" prefix (see logging below).

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract CurriculumM5Sim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[5] unseen; // unseen ladders, never trained on, by either arm
    // two unseen mirror PAIRS (fresh salts), each a true layout mirror:
    uint256 mEval0L; // pair 0, correct side = left
    uint256 mEval0R; // pair 0, correct side = right (mirror of mEval0L)
    uint256 mEval1L; // pair 1, correct side = left
    uint256 mEval1R; // pair 1, correct side = right (mirror of mEval1L)

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        uno = _buildLadder(1, 0xA1);
        mini = _buildLadder(3, 0xB2);
        unseen[0] = _buildLadder(6, 0x11);
        unseen[1] = _buildLadder(7, 0x22);
        unseen[2] = _buildLadder(8, 0x33);
        unseen[3] = _buildLadder(8, 0x44);
        unseen[4] = _buildLadder(7, 0x55);
        // fresh, never-trained mirror-pair eval tracks ("mirror" namespace,
        // salts 0x03/0x04 — distinct from the 0x01/0x02 training mirrors).
        mEval0L = _buildMirror(0x03, true);
        mEval0R = _buildMirror(0x03, false);
        mEval1L = _buildMirror(0x04, true);
        mEval1R = _buildMirror(0x04, false);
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

    // ---- mirror/signpost (realm-channel) family ----------------------------

    /// v3 signpost geometry generalized to nJ junctions (stride 7), copied
    /// VERBATIM from Gate3FinalSim._buildSignposts: correct corridor straight
    /// + channel-painted (ext-plane channel 0); wrong side = a 3-cell stem
    /// then a +2-tick detour jog through the outer column. Junctions are
    /// flag-aliased, so the realm channel is the ONLY predictor of the
    /// correct side. Added via addRealmTrack with the extension plane; the
    /// engine reads ext-plane bytes into NN world-channel columns when
    /// cfg.nnExtInputs is set on a realm track (finding #14).
    /// Tiles: 0x01 grass(off), 0x10 road, 0x18 start, 0x14 finish.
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

    /// Salt-varied mirror/signpost track. keccak("mirror", salt) picks the
    /// LAYOUT (junction count 2..4); corrLeft picks ORIENTATION. Because the
    /// layout is keyed on the salt ALONE, _buildMirror(s,true) and
    /// _buildMirror(s,false) are TRUE mirrors: identical geometry, correct
    /// side flipped left<->right (and the channel with it). All junctions
    /// share one side (uniform) so a blind fixed-turn pet is either all-right
    /// or all-wrong on a given member — the clean mirror-pair idiom. The
    /// "mirror" keccak prefix is a fresh salt namespace, disjoint from the
    /// "track" (ladder) and "venturi" (line-spread) families.
    function _buildMirror(uint8 salt, bool corrLeft) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("mirror", salt)));
        uint8 nJ = uint8(2 + rnd % 3); // 2..4 junctions (salt-varied layout)
        uint8[] memory cl = new uint8[](nJ);
        uint8 dir = corrLeft ? 1 : 0;
        for (uint256 j; j < nJ; j++) {
            cl[j] = dir; // uniform side -> clean mirror pair
        }
        id = _buildSignposts(nJ, cl);
    }

    function _buildPool6() internal returns (uint256[] memory pool) {
        pool = new uint256[](6);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
    }

    /// M5 pool: the same 6 ladders + 2 mirror/signpost realm tracks. Distinct
    /// salts (0x01, 0x02) with OPPOSITE orientation (one correct-left, one
    /// correct-right) so both signpost directions appear in training and the
    /// realm channel is the only consistent cross-track predictor of the
    /// correct side — the flash-card idiom that teaches READING (finding #14).
    function _buildPool8() internal returns (uint256[] memory pool) {
        pool = new uint256[](8);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
        pool[6] = _buildMirror(0x01, true); // correct-left signpost
        pool[7] = _buildMirror(0x02, false); // correct-right signpost
    }

    // ---- the arc (mirrors CurriculumM4Sim._runArm gateAll path) ------------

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
                "M5 arm=", arm,
                " seed=", vm.toString(uint256(s)),
                " graduated=", vm.toString(ok),
                " races=", vm.toString(races),
                " imprints=", vm.toString(uint256(imprints))
            )
        );
        for (uint256 u; u < 5; u++) {
            uint32 mn = ok ? this.meanX10(id, unseen[u]) : 1000;
            console2.log(
                string.concat(
                    "M5 arm=", arm,
                    " seed=", vm.toString(uint256(s)),
                    " kind=ladder u=", vm.toString(u),
                    " mean=", vm.toString(mn)
                )
            );
        }
        // Mirror pair 0: report BOTH members. A blind pet aces one and pays
        // +2/junction on the other; a reader aces both.
        uint32 p0L = ok ? this.meanX10(id, mEval0L) : 1000;
        uint32 p0R = ok ? this.meanX10(id, mEval0R) : 1000;
        uint32 p1L = ok ? this.meanX10(id, mEval1L) : 1000;
        uint32 p1R = ok ? this.meanX10(id, mEval1R) : 1000;
        console2.log(
            string.concat(
                "M5 arm=", arm, " seed=", vm.toString(uint256(s)),
                " pair=0 kind=mirrorL mean=", vm.toString(p0L)
            )
        );
        console2.log(
            string.concat(
                "M5 arm=", arm, " seed=", vm.toString(uint256(s)),
                " pair=0 kind=mirrorR mean=", vm.toString(p0R)
            )
        );
        console2.log(
            string.concat(
                "M5 arm=", arm, " seed=", vm.toString(uint256(s)),
                " pair=1 kind=mirrorL mean=", vm.toString(p1L)
            )
        );
        console2.log(
            string.concat(
                "M5 arm=", arm, " seed=", vm.toString(uint256(s)),
                " pair=1 kind=mirrorR mean=", vm.toString(p1R)
            )
        );
    }

    function test_curriculum_m5() public {
        for (uint8 s = 30; s <= 35; s++) {
            // Arm A: baseline 6-ladder pool
            uint256[] memory poolA = _buildPool6();
            uint256 idA = 65_000 + s;
            (bool okA, uint32 rA, uint8 imA) = _runArm(s, idA, poolA);
            _logArm("A", s, idA, okA, rA, imA);

            // Arm B: M5-extended 8-track pool (6 ladders + 2 mirror/signpost)
            uint256[] memory poolB = _buildPool8();
            uint256 idB = 66_000 + s;
            (bool okB, uint32 rB, uint8 imB) = _runArm(s, idB, poolB);
            _logArm("B", s, idB, okB, rB, imB);
        }
        assertGt(uint256(6), 0, "apparatus");
    }
}
