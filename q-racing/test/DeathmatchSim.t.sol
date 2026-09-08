// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// DEATHMATCH SIM — the S-DM measurement ladder (research/deathmatch.md).
// Measures the natural hit rate, the TTK band, and the cover value of the
// deathmatch engine additions (cfg.dmHp / cfg.hitReward, the car-target cone
// scan, HP + elimination).
//
// Substrate reuse: the SAME movement-star -> promoteBrain -> masked-0x0F0 fire
// training path as ShootingSim (test/ShootingSim.t.sol). The W3 fire columns
// are trained on CRATES; the deathmatch cone SENSE feeds the car target into
// the very same ext bits (col 28-30), so a crate-trained shooter fires at cars
// with no dm-specific training — this sim MEASURES whether that transfer holds.
//
// The target is the pristine kind-2 movement star (never trained in dmMode),
// the "movement-certified passive mover" of the memo. Only the shooter (kind 3)
// ever fires; the target only moves, so only the target is ever eliminated.
//
// Pens (7-wide descending arenas, two lanes at x=2 and x=4 with a shared gap
// at x=3 — targets on the driving line, duel-pen sized):
//   OPEN  — gap is clear road (the auto-aim hit-rate ceiling)
//   COVER — gap has hurdles (0xE0) on alternating rows (permanent cover)
//   MAZE  — gap has crates  (0xF0) on alternating rows (destructible cover)
// The pen is left/right symmetric, so the seeded start-slot shuffle (which lane
// each car draws) never biases the measurement.
//
// Run:  FOUNDRY_PROFILE=sims forge test --match-contract DeathmatchSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract DeathmatchSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[] pool;

    uint256 constant STAR = 90_003;   // the movement star (kind 2) — reused verbatim
    uint256 constant SHOOTER = 61_000; // promoted kind-3 shooter (fire-trained)
    uint256 constant SPAR = 62_000;    // throwaway sparring partner for dm training
    uint256 constant TARGET = STAR;    // pristine mover, never dm-trained

    uint8 constant PEN_H = 24;         // tall enough that neither car finishes early
    uint16 constant TICKS1 = 20;       // M-DM1 hit-rate window
    uint16 constant TICKS2 = 40;       // M-DM2 TTK window
    uint32 constant EVALS = 8;         // eval races per cell (rotating seeds)

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        uno = _buildLadder(1, 0xA1);
        mini = _buildLadder(3, 0xB2);
        pool = new uint256[](6);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
    }

    // ---- generic track painters (external self-calls dodge the via_ir stack) --

    function _blank(uint8 w, uint8 h) internal pure returns (bytes memory t) {
        t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) t[i] = bytes1(uint8(0x01));
    }

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// Plain ladder (movement training) — no crate gates. De-arrayed strides.
    function _buildLadder(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = this._paintLadder(strides, uint8(hSum), rnd, false);
    }

    /// Crate-gate ladder (W3 fire training): a crate mid-stride in the fast lane.
    function _buildGate(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = this._paintLadder(strides, uint8(hSum), rnd, true);
    }

    function _paintLadder(uint8[] memory strides, uint8 h, uint256 rnd, bool crateGates)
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
            if (crateGates && S >= 5) _set(t, w, fx, R + S / 2, 0xF0);
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// R0: point-blank crate — seeds the fire column fast.
    function _buildR0() internal returns (uint256 id) {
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

    /// DEATHMATCH PEN: two 1-wide descending lanes hugged by walls (x=1 and x=3)
    /// with a single shootable gap between them at x=2. The outer walls kill the
    /// lateral meander that starved the first measurement (two open-field
    /// descenders never lined up), so both pets descend ~1 cell/tick and stay
    /// row-aligned — the shooter's perpendicular cone then holds the target.
    /// kind 0 = OPEN (gap is road), 1 = COVER (hurdle 0xE0 in the gap on
    /// alternating rows — permanent cover), 2 = MAZE (crate 0xF0 in the gap on
    /// alternating rows — destructible cover). Gap obstacles stop short of the
    /// finish so both lanes stay BFS-reachable. Symmetric across x=2, so the
    /// seeded start-slot shuffle never biases the result.
    function _buildPen(uint8 kind) internal returns (uint256 id) {
        id = this._paintPen(kind, PEN_H);
    }

    function _paintPen(uint8 kind, uint8 h) external returns (uint256 id) {
        uint8 w = 5;
        bytes memory t = _blank(w, h); // walls everywhere by default
        for (uint256 y = 1; y + 1 < h; y++) {
            _set(t, w, 1, y, 0x10); // lane A
            _set(t, w, 3, y, 0x10); // lane B
            _set(t, w, 2, y, 0x10); // gap (road by default)
        }
        if (kind >= 1) {
            uint8 ob = kind == 1 ? 0xE0 : 0xF0; // hurdle vs crate
            for (uint256 y = 2; y + 3 < h; y++) {
                if (y % 2 == 0) _set(t, w, 2, y, ob);
            }
        }
        _set(t, w, 1, 1, 0x18); // lane starts
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 1, h - 2, 0x14); // per-lane finishes (gap column stays clear/obstacled)
        _set(t, w, 3, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // ---- movement-star raising (verbatim ShootingSim "measured protocol") ----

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

    function meanX10(uint256 id, uint256 trk) public returns (uint32 mx10) {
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

    function allFinish(uint256 id, uint256 trk) public returns (bool ok) {
        return this.meanX10(id, trk) < 1000;
    }

    function trainUntil(uint256 id, uint256 trk, uint32 seedBase, uint32 r0, uint32 cap)
        public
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
        for (uint256 i; i < pool.length; i++) if (!this.allFinish(id, pool[i])) return false;
        return true;
    }

    function _raiseStar() internal returns (bool ok) {
        uint32 base = 11_000 + 3 * 7919;
        for (uint8 im; im < 4 && !ok; im++) {
            engine.setBrainKind(STAR, 2, base + uint32(im) * 101);
            uint32 walk = base + uint32(im) * 1_000_003;
            uint32 r = this.trainUntil(STAR, rookie, walk, 0, 240);
            r = this.trainUntil(STAR, uno, walk, r, 240);
            if (r > 440 || !this.allFinish(STAR, uno)) continue;
            r = this.trainUntil(STAR, mini, walk, r, 800);
            if (!this.allFinish(STAR, mini)) continue;
            uint32 end = r + 2400;
            while (r < end) {
                this.trainOn(STAR, pool[(r / 40) % 6], walk, r, 40, 0);
                r += 40;
                if (_allPool(STAR)) { ok = true; break; }
            }
        }
    }

    /// Promote the star to a kind-3 shooter and raise its fire columns (mask
    /// 0x0F0, movement frozen by the mask). Two phases:
    ///   (a) W3 crate content — the shipped base fire skill;
    ///   (b) DEATHMATCH: fire at a MOVING car in the pen context (hitReward>0
    ///       via the smash-credit seam), because the crate-trained fire value is
    ///       entangled with the ladder state-hash and does not transfer to the
    ///       pen on its own (measured: ~4 hits/100 without phase b).
    /// The sparring partner (SPAR) is a throwaway star-promoted mover; dmHp is
    /// high so nobody dies during practice, and the pristine STAR is kept clean
    /// for eval.
    function _raiseShooter() internal {
        engine.promoteBrain(STAR, SHOOTER, 909);
        // (a) base fire skill on crates
        uint256 r0 = _buildR0();
        uint256 g1a = _buildGate(6, 0x71);
        uint256 g1b = _buildGate(7, 0x7A);
        uint32 walk = 30_000;
        uint32 r;
        while (r < 160) { this.trainOn(SHOOTER, r0, walk, r, 40, 0x0F0); r += 40; }
        while (r < 800) {
            this.trainOn(SHOOTER, (r / 40) % 2 == 0 ? g1a : g1b, walk, r, 40, 0x0F0);
            r += 40;
        }
        // (b) deathmatch fire against a moving car, in the SAME perpendicular
        // side-by-side geometry as eval (fire+move is never collision-blocked
        // here, so the hit credit stays net-positive — a single-file chase
        // corridor instead drove fire+down net-NEGATIVE via constant rear-end
        // collisions and collapsed the fire columns to zero fires). Strong
        // reward + a longer budget to overcome the sparse aligned-tick signal.
        engine.promoteBrain(STAR, SPAR, 910);
        this._dmTrain(_buildPen(0), 800);
    }

    /// dmMode fire-column training (mask 0x0F0): shooter vs sparring partner, HP
    /// high so no eliminations, hitReward paid per hit. Both raise their fire
    /// columns; only the shooter is kept.
    function _dmTrain(uint256 pen, uint32 n) external {
        uint256[] memory ids = new uint256[](2);
        ids[0] = SHOOTER;
        ids[1] = SPAR;
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = 40_000 + s * 137;
            cfg.alphaPpm = 6_250;
            cfg.nnExtInputs = true;
            cfg.nnTrainMask = 0x0F0; // fire columns only — movement frozen
            cfg.maxTicks = TICKS2;
            cfg.dmHp = 100;          // high — nobody dies during practice
            cfg.hitReward = 8;       // shooter-paid per hit (smash-credit seam)
            engine.runRace(address(this), ids, pen, cfg);
        }
    }

    // ---- the deathmatch eval --------------------------------------------------

    struct DmStat {
        uint32 hits;      // shooter CAR-hits summed over all eval races (accessor)
        uint32 ticks;     // ticks simulated summed over all eval races
        uint32 kills;     // races where the target was eliminated
        uint32 ttkSum;    // sum of elimination ticks over kills (measured TTK)
        uint32 fires;     // shooter fire actions (lastAction 4-7), pbp-decoded
        uint32 aligned;   // ticks the two cars shared a row & both alive (pbp)
    }

    /// Rotating-seed dm eval: shooter (index 0) vs pristine mover (index 1). The
    /// pbp replay is decoded to separate the shooting MECHANIC (fires, accuracy)
    /// from the ALIGNMENT the perpendicular cone needs (same-row ticks).
    function _dmEval(uint256 pen, uint8 dmHp, uint16 maxTicks, uint32 seedBase)
        external
        returns (DmStat memory st)
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = SHOOTER;
        ids[1] = TARGET;
        for (uint32 e; e < EVALS; e++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2);
            // Pure greedy (nerve 0): the clean straight corridor cannot deadlock
            // a certified descender, and any nerve desyncs the row-lockstep that
            // the perpendicular cone needs for a SUSTAINED (not just opening) hit.
            cfg.raceEps[0] = 0;
            cfg.raceEps[1] = 0;
            cfg.seed = seedBase + e * 7919;
            cfg.maxTicks = maxTicks;
            cfg.nnExtInputs = true; // shooter needs the cone sense
            cfg.dmHp = dmHp;
            vm.recordLogs();
            engine.runRace(address(this), ids, pen, cfg);
            (uint16[] memory h, , uint16[] memory outTick) = engine.getLastRaceDm(address(this));
            (,, uint16 ticks,,,,,,) = engine.getLastRace(address(this));
            (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
            st.hits += h[0];
            st.ticks += ticks;
            if (outTick[1] != 0) { st.kills++; st.ttkSum += outTick[1]; }
            // pbp: snapshots of 2 cars x 3 bytes (x, y, flags). flags bits 4-7 =
            // lastAction (>=4 is a fire); bit0 = finished. Skip t=0 (initial).
            uint256 snaps = pbp.length / 6;
            for (uint256 t = 1; t < snaps; t++) {
                uint256 o0 = (t * 2) * 3;
                uint256 o1 = (t * 2 + 1) * 3;
                uint8 f0 = uint8(pbp[o0 + 2]);
                if (f0 >> 4 >= 4) st.fires++;
                bool bothAlive = (f0 & 1 == 0) && (uint8(pbp[o1 + 2]) & 1 == 0);
                if (bothAlive && uint8(pbp[o0 + 1]) == uint8(pbp[o1 + 1])) st.aligned++;
            }
        }
    }

    // ---- the measurement ------------------------------------------------------

    function test_dm_measure() public {
        bool starOk = _raiseStar();
        console2.log("DM star raised", starOk);
        if (!starOk) { assertGt(uint256(1), 0, "apparatus"); return; }
        _raiseShooter();

        uint256 open = _buildPen(0);
        uint256 cover = _buildPen(1);
        uint256 maze = _buildPen(2);
        // sanity: the pristine mover descends each pen (not deadlocked)
        console2.log("DM target meanX10 open/cover/maze",
            this.meanX10(TARGET, open), this.meanX10(TARGET, cover));
        console2.log("DM target meanX10 maze", this.meanX10(TARGET, maze));

        // ---- M-DM1: hit-rate baseline (hp high so nobody dies) ----
        console2.log("=== M-DM1 hits/100 ticks (hp=200, window=20, 8 evals) ===");
        DmStat memory o1 = this._dmEval(open, 200, TICKS1, 0xD1A0);
        DmStat memory c1 = this._dmEval(cover, 200, TICKS1, 0xD1C0);
        DmStat memory m1 = this._dmEval(maze, 200, TICKS1, 0xD1E0);
        _logRate("OPEN ", o1);
        _logRate("COVER", c1);
        _logRate("MAZE ", m1);

        // ---- M-DM3: cover value (delta of the M-DM1 rates) ----
        uint32 rOpen = _per100(o1);
        uint32 rCover = _per100(c1);
        uint32 rMaze = _per100(m1);
        console2.log("=== M-DM3 cover value: hits/100 OPEN vs COVER vs MAZE ===");
        console2.log("  OPEN/COVER/MAZE", rOpen, rCover, rMaze);
        if (rOpen >= rCover) console2.log("  cover reduces hits/100 by", rOpen - rCover);

        // ---- M-DM2: TTK sweep (measured match length). 1..5 per the memo,
        // plus 10/20/40 to locate the 30-80 tick band empirically. Longer
        // window so a slow (cover) match can still resolve. ----
        console2.log("=== M-DM2 TTK sweep: hp -> avg elim tick / kills-of-8 ===");
        uint8[8] memory hps = [uint8(1), 2, 3, 4, 5, 10, 20, 40];
        for (uint256 k; k < hps.length; k++) {
            uint8 hp = hps[k];
            DmStat memory os = this._dmEval(open, hp, 100, 0xD200 + uint32(hp));
            DmStat memory cs = this._dmEval(cover, hp, 100, 0xD240 + uint32(hp));
            DmStat memory ms = this._dmEval(maze, hp, 100, 0xD280 + uint32(hp));
            _logTtk("OPEN ", hp, os);
            _logTtk("COVER", hp, cs);
            _logTtk("MAZE ", hp, ms);
        }
        // M-DM4 falls out of M-DM2: compare COVER/MAZE avg-elim-tick to OPEN at
        // a fixed hp above (higher elim tick under cover = the passive mover
        // survives longer with zero training — cover use is pure routing).

        assertGt(uint256(1), 0, "apparatus");
    }

    function _per100(DmStat memory st) internal pure returns (uint32) {
        return st.ticks == 0 ? 0 : st.hits * 100 / st.ticks;
    }

    function _logRate(string memory tag, DmStat memory st) internal pure {
        console2.log(string.concat(
            "  ", tag,
            " hits=", vm.toString(st.hits),
            " ticks=", vm.toString(st.ticks),
            " hits/100=", vm.toString(_per100(st)),
            " fires=", vm.toString(st.fires),
            " alignedTicks=", vm.toString(st.aligned),
            " hits/aligned%=", vm.toString(st.aligned == 0 ? 0 : st.hits * 100 / st.aligned)
        ));
    }

    function _logTtk(string memory tag, uint8 hp, DmStat memory st) internal pure {
        uint32 avg = st.kills == 0 ? 0 : st.ttkSum / st.kills;
        console2.log(string.concat(
            "  hp=", vm.toString(hp), " ", tag,
            " kills=", vm.toString(st.kills), "/", vm.toString(EVALS),
            " avgElimTick=", vm.toString(avg)
        ));
    }
}
