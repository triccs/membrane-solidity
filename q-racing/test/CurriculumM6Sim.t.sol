// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// CURRICULUM M6 SIMULATION — research harness, not a regression test.
//
// THE QUESTION (movement-curriculum.md rung M6 "Traffic"): the measured GRR
// spine (M0-M3: rookie -> 1J -> 3J -> 6-track ladder pool with an all-pool
// graduation gate) certifies SOLO generalizers on the LADDER family. Every
// prior rung (M4 line-spread, M5 signposts) added track GEOMETRY to the youth
// pool. M6 is different in kind: it adds OCCUPANCY. The final youth pool era
// is run with a SECOND CAR on the track (a live companion) and the subject's
// opponent sense turned on (cfg.opponentSense=true + cfg.nnExtInputs=true, so
// the D12 opponent-presence flag AND the Tier-C opponent-speed columns are
// live — see raceStateHash/nnObserve). No duels are staged; the companion is
// simply a body that occupies space, jostles at contention, and must be
// navigated around (default duelGame=0, contentionMode=0 RPS-on-overlap).
//
// Does raising the youth arc's final-pool era WITH TRAFFIC produce pets that
// handle occupied space, at NO COST to solo generality?
//
// Design (two arms, 6 fresh seeds each, seed bases 11_000 + s*7919, s=30..35):
//   Arm A (baseline): the exact M0-M3 SOLO arc, final pool = 6 ladders,
//                     graduation gate = SOLO all-6 (identical to M4Sim arm A).
//   Arm T (traffic):  identical arc EXCEPT the final 6-ladder pool era runs
//                     every training race with the companion car on track and
//                     opponentSense on; graduation gate = all-6 finished WITH
//                     TRAFFIC (companion present, opponentSense on) — each arm
//                     graduates under its own training regime.
//   Up to 4 imprints per seed (re-imprint on a stalled arc), gate each pool.
//   Rookie/uno/mini rungs are SOLO for BOTH arms — only the final pool era
//   differs (companion enters exactly where M4 would add geometry).
//
// THE COMPANION. A live tabular car (kind 0), companion id 62_000+s.
//   - During arm T's final-pool TRAINING it CO-TRAINS: it is a real second
//     racer, re-seeded fresh (empty Q) at the start of each imprint, learning
//     alongside the subject with the same cfg.alphaPpm. It provides dynamic
//     traffic — a body that moves, blocks, and duels for contested tiles.
//   - For the frozen EVAL of BOTH arms it is RESET to a frozen UNTRAINED
//     tabular brain (setBrainKind(companion,0,0) -> empty Q, deterministic
//     under the eval seed). Both arms therefore face the IDENTICAL obstacle
//     in the traffic eval, so the arm-A-vs-arm-T comparison is clean and the
//     companion's arm-T learning cannot leak into the measurement.
//   NOTE: the ladder tracks have a single start cell, so the two cars begin
//   stacked on the same tile and must immediately negotiate occupied space —
//   the strongest possible traffic idiom on this family.
//
// Frozen eval for BOTH arms (5 standard unseen ladders, salts 0x11,0x22,0x33,
// 0x44,0x55; nJ 6,7,8,8,7 — never trained on by either arm):
//   (1) SOLO    — single car. Does traffic training cost solo generality?
//   (2) TRAFFIC — the frozen untrained companion present, opponentSense on,
//                 for BOTH arms. Does the traffic-trained arm finish occupied
//                 tracks better than the solo-trained arm?
//   meanX10: 8 eval races at production nerves (eps 4), DNF=100, mean*10/8;
//   the reported value is always the SUBJECT's (ids[0]) mean steps.
//
// Helpers (trainOn/meanX10/allFinish/trainUntil/_allPool/_runArm/_buildLadder/
// _paint/_set/_buildPool6) are copied VERBATIM from test/CurriculumM4Sim.t.sol
// so the baseline arm and the solo eval are bit-identical to M4's arm A. The
// traffic variants (trainOnTraffic/meanX10Traffic/allFinishTraffic/
// _allPoolTraffic/_runArmTraffic) mirror those helpers with a 2-car ids array
// and opponentSense/nnExtInputs both set.
//
// Run: FOUNDRY_PROFILE=sims forge test --match-test test_curriculum_m6 -vv
// Output: parseable console lines with the "M6" prefix (see logging below).

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract CurriculumM6Sim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[5] unseen; // unseen ladders, never trained on, by either arm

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

    function _buildPool6() internal returns (uint256[] memory pool) {
        pool = new uint256[](6);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
    }

    // ---- traffic variants (2-car ids, opponentSense + nnExtInputs on) -------

    /// trainOn with a companion car (ids[1]) on track and opponent sense on.
    /// alphaPpm keys off the SUBJECT's brainKind (verbatim with trainOn); the
    /// tabular companion co-trains under the same alpha. The subject is ids[0]
    /// so all learning/eval bookkeeping targets it (see runRace subject*).
    function trainOnTraffic(uint256 id, uint256 companion, uint256 trk, uint32 seedBase, uint32 s0, uint32 n)
        external
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = id;
        ids[1] = companion;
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
            cfg.opponentSense = true; // D12 flag 5 + Tier-C opponent-speed cols
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    /// meanX10 with a companion car present and opponent sense on. The reported
    /// value is the SUBJECT's (ids[0]) mean steps (runRace returns subject*).
    function meanX10Traffic(uint256 id, uint256 companion, uint256 trk) external returns (uint32 mx10) {
        uint32 total;
        uint256[] memory ids = new uint256[](2);
        ids[0] = id;
        ids[1] = companion;
        for (uint32 r = 0; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2);
            cfg.raceEps[0] = 4; // subject production nerves
            cfg.raceEps[1] = 4; // companion production nerves
            cfg.seed = 70_000 + r * 977;
            cfg.nnExtInputs = true;
            cfg.opponentSense = true;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, cfg);
            total += fin ? steps : 100;
        }
        mx10 = total * 10 / 8;
    }

    function allFinishTraffic(uint256 id, uint256 companion, uint256 trk) external returns (bool ok) {
        return this.meanX10Traffic(id, companion, trk) < 1000;
    }

    function _allPoolTraffic(uint256 id, uint256 companion, uint256[] memory pool) internal returns (bool) {
        for (uint256 i; i < pool.length; i++) {
            if (!this.allFinishTraffic(id, companion, pool[i])) return false;
        }
        return true;
    }

    // ---- the arcs (mirror CurriculumM4Sim._runArm gateAll path) -------------

    /// SOLO arc (arm A) — VERBATIM from CurriculumM4Sim._runArm.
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

    /// TRAFFIC arc (arm T) — identical to _runArm EXCEPT the final pool era
    /// trains with the companion on track (opponentSense on) and graduates on
    /// the WITH-TRAFFIC all-pool gate. Rookie/uno/mini stay solo. The
    /// companion is re-seeded to a fresh empty tabular brain each imprint so it
    /// starts every arc as a clean co-learning body.
    function _runArmTraffic(uint8 s, uint256 id, uint256 companion, uint256[] memory pool)
        internal
        returns (bool ok, uint32 races, uint8 imprints)
    {
        uint8 P = uint8(pool.length);
        uint32 base = 11_000 + uint32(s) * 7919;
        uint32 r;
        for (uint8 im; im < 4 && !ok; im++) {
            imprints = im + 1;
            engine.setBrainKind(id, 2, base + uint32(im) * 101);
            engine.setBrainKind(companion, 0, 0); // fresh empty tabular companion
            uint32 walk = base + uint32(im) * 1_000_003;
            r = this.trainUntil(id, rookie, walk, 0, 240); // SOLO
            r = this.trainUntil(id, uno, walk, r, 240);    // SOLO
            if (r > 440 || !this.allFinish(id, uno)) continue;
            r = this.trainUntil(id, mini, walk, r, 800);   // SOLO
            if (!this.allFinish(id, mini)) continue;
            uint32 end = r + 2400;
            while (r < end) {
                this.trainOnTraffic(id, companion, pool[(r / 40) % P], walk, r, 40); // TRAFFIC
                r += 40;
                if (_allPoolTraffic(id, companion, pool)) {
                    ok = true;
                    break;
                }
            }
        }
        races = r;
    }

    /// Log one arm: graduation summary, then SOLO eval (5 ladders) and TRAFFIC
    /// eval (same 5 ladders, frozen untrained companion present). The companion
    /// is RESET to empty here so both arms face the identical obstacle.
    function _logArm(
        string memory arm,
        uint8 s,
        uint256 id,
        uint256 companion,
        bool ok,
        uint32 races,
        uint8 imprints
    ) internal {
        console2.log(
            string.concat(
                "M6 arm=", arm,
                " seed=", vm.toString(uint256(s)),
                " graduated=", vm.toString(ok),
                " races=", vm.toString(races),
                " imprints=", vm.toString(uint256(imprints))
            )
        );
        // (1) SOLO eval — does traffic training cost solo generality?
        for (uint256 u; u < 5; u++) {
            uint32 mn = ok ? this.meanX10(id, unseen[u]) : 1000;
            console2.log(
                string.concat(
                    "M6 arm=", arm,
                    " seed=", vm.toString(uint256(s)),
                    " kind=solo u=", vm.toString(u),
                    " mean=", vm.toString(mn)
                )
            );
        }
        // (2) TRAFFIC eval — frozen UNTRAINED companion, identical for both arms.
        engine.setBrainKind(companion, 0, 0); // reset -> empty Q, deterministic
        for (uint256 u; u < 5; u++) {
            uint32 mn = ok ? this.meanX10Traffic(id, companion, unseen[u]) : 1000;
            console2.log(
                string.concat(
                    "M6 arm=", arm,
                    " seed=", vm.toString(uint256(s)),
                    " kind=traffic u=", vm.toString(u),
                    " mean=", vm.toString(mn),
                    " companion=", vm.toString(companion)
                )
            );
        }
    }

    // ---- T2 follow-up: COMPETENT (pre-trained) companion --------------------
    //
    // The M6 v1 result: an UNTRAINED companion creates NO occupied-space gap
    // (arm A traffic == solo to within noise) — a wandering body on a 7-wide
    // ladder never blocks the fast line, so traffic training had nothing to
    // buy and cost ~2-3% solo generality (opponentSense state bloat, echoing
    // D12). T2 asks the follow-up: does a COMPETENT companion — one that
    // certifiably finishes the pool, i.e. drives the same fast line the
    // subject wants — create a REAL occupied-space gap (arm A traffic >>
    // solo), and does traffic-training against it (arm T2) close that gap?
    //
    // Companion (id 62_000+s): tabular, pre-trained ONCE per seed with the
    // tabRecipe idiom (ProductRaceSim.tabRecipe: probe-and-freeze, no
    // curriculum) rotated over the SAME 6-ladder pool, gate = all-6 finish,
    // cap 2000 races. It is NEVER reset afterwards. Sequencing per seed:
    //   pretrain companion -> run arm A (solo arc; companion untouched) ->
    //   run arm T2 (traffic era vs the companion) -> eval BOTH arms.
    // CAVEAT (documented, accepted): cfg.training=true trains every car in
    // the race, so the companion keeps co-learning during arm T2's traffic
    // era (at the subject-keyed alphaPpm 6_250, 1/16th of its pre-train
    // alpha — slow drift). Evals for BOTH arms run only after arm T2 is
    // done, so both arms face the IDENTICAL final companion brain and the
    // comparison stays clean.
    //
    // 3 seeds (30-32). Arm A ids 63_000+s (re-run fresh — engine state does
    // not persist across forge tests), arm T2 ids 61_000+s. Log prefix M6T2.

    /// tabRecipe-style companion pre-training: probe-and-freeze rotating the
    /// 6-ladder pool, all-6 gate, cap 2000 races. Fresh tabular brain first.
    function _pretrainCompanion(uint256 companion, uint256[] memory pool, uint32 base)
        internal
        returns (bool ok, uint32 r)
    {
        engine.setBrainKind(companion, 0, 0); // fresh empty tabular
        uint8 P = uint8(pool.length);
        while (r < 2000) {
            this.trainOn(companion, pool[(r / 40) % P], base, r, 40);
            r += 40;
            if (_allPool(companion, pool)) {
                ok = true;
                break;
            }
        }
    }

    /// TRAFFIC arc vs the PRE-TRAINED companion — identical to _runArmTraffic
    /// EXCEPT the companion is NOT reset per imprint (it keeps its pre-trained
    /// brain, and keeps slowly co-learning during traffic races; see caveat).
    function _runArmTraffic2(uint8 s, uint256 id, uint256 companion, uint256[] memory pool)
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
            r = this.trainUntil(id, rookie, walk, 0, 240); // SOLO
            r = this.trainUntil(id, uno, walk, r, 240);    // SOLO
            if (r > 440 || !this.allFinish(id, uno)) continue;
            r = this.trainUntil(id, mini, walk, r, 800);   // SOLO
            if (!this.allFinish(id, mini)) continue;
            uint32 end = r + 2400;
            while (r < end) {
                this.trainOnTraffic(id, companion, pool[(r / 40) % P], walk, r, 40); // TRAFFIC
                r += 40;
                if (_allPoolTraffic(id, companion, pool)) {
                    ok = true;
                    break;
                }
            }
        }
        races = r;
    }

    /// T2 logging: SOLO + TRAFFIC eval vs the pre-trained companion, which is
    /// deliberately NOT reset (both arms are logged after arm T2 finished, so
    /// they face the identical companion brain).
    function _logArmT2(
        string memory arm,
        uint8 s,
        uint256 id,
        uint256 companion,
        bool ok,
        uint32 races,
        uint8 imprints
    ) internal {
        console2.log(
            string.concat(
                "M6T2 arm=", arm,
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
                    "M6T2 arm=", arm,
                    " seed=", vm.toString(uint256(s)),
                    " kind=solo u=", vm.toString(u),
                    " mean=", vm.toString(mn)
                )
            );
        }
        for (uint256 u; u < 5; u++) {
            uint32 mn = ok ? this.meanX10Traffic(id, companion, unseen[u]) : 1000;
            console2.log(
                string.concat(
                    "M6T2 arm=", arm,
                    " seed=", vm.toString(uint256(s)),
                    " kind=traffic u=", vm.toString(u),
                    " mean=", vm.toString(mn),
                    " companion=", vm.toString(companion)
                )
            );
        }
    }

    function test_curriculum_m6t2() public {
        for (uint8 s = 30; s <= 32; s++) {
            uint256 companion = 62_000 + s;
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256[] memory pool = _buildPool6();

            // (1) Pre-train the companion ONCE (seed base offset 500_009 keeps
            // its training walk disjoint from every arc walk).
            (bool okC, uint32 rC) = _pretrainCompanion(companion, pool, base + 500_009);
            console2.log(
                string.concat(
                    "M6T2 companion seed=", vm.toString(uint256(s)),
                    " certified=", vm.toString(okC),
                    " races=", vm.toString(rC),
                    " id=", vm.toString(companion)
                )
            );

            // (2) Arm A: baseline SOLO arc (fresh — state does not persist
            // across forge tests). Companion untouched here.
            uint256 idA = 63_000 + s;
            (bool okA, uint32 rA, uint8 imA) = _runArm(s, idA, pool);

            // (3) Arm T2: traffic era vs the pre-trained companion.
            uint256 idT = 61_000 + s;
            (bool okT, uint32 rT, uint8 imT) = _runArmTraffic2(s, idT, companion, pool);

            // (4) Evals AFTER both arcs: both arms face the identical final
            // companion brain (pre-trained + T2 co-learning drift).
            _logArmT2("A", s, idA, companion, okA, rA, imA);
            _logArmT2("T2", s, idT, companion, okT, rT, imT);
        }
        assertGt(uint256(3), 0, "apparatus");
    }

    function test_curriculum_m6() public {
        for (uint8 s = 30; s <= 35; s++) {
            uint256 companion = 62_000 + s;

            // Arm A: baseline SOLO 6-ladder pool (identical to M4Sim arm A).
            uint256[] memory poolA = _buildPool6();
            uint256 idA = 63_000 + s;
            (bool okA, uint32 rA, uint8 imA) = _runArm(s, idA, poolA);
            _logArm("A", s, idA, companion, okA, rA, imA);

            // Arm T: TRAFFIC final-pool era (companion + opponentSense).
            uint256[] memory poolT = _buildPool6();
            uint256 idT = 64_000 + s;
            (bool okT, uint32 rT, uint8 imT) = _runArmTraffic(s, idT, companion, poolT);
            _logArm("T", s, idT, companion, okT, rT, imT);
        }
        assertGt(uint256(6), 0, "apparatus");
    }
}
