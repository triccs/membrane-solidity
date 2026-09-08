// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// DEATHMATCH SIM 2 — M-DM1b ENGAGEMENT CURRICULUM (research/deathmatch.md #42).
//
// Finding #42: the dm MECHANIC is perfect (100% auto-aim accuracy) but the
// crate-trained shooter UNDER-FIRES at a bare car — 6 fires / 40 aligned ticks
// (~15%) in the OPEN pen. Reward (8->20) and budget (800->1600) did NOT move it;
// the cap is the SPARSE aligned-tick training signal, not incentive.
//
// Root cause (confirmed from the engine seam): a FIRE costs the tick's move
// (the car stays put). In the side-by-side OPEN pen the two cars are only ever
// in-cone when SAME-ROW (a range-2 perpendicular shot across the gap); the
// instant the shooter fires it desyncs and the target leaves the cone. So the
// perpendicular geometry can never reinforce SUSTAINED fire-at-car. The fix is
// ENGAGEMENT GEOMETRY: a dense corridor where a rival sits on the driving line
// (forward cone, range 1..3) tick after tick, so firing is reinforced densely.
//
// ARMS (fire-at-car propensity = fires / aligned ticks, 8 rotating-seed evals in
// the SAME OPEN pen vs the pristine passive star as #42, so numbers compare):
//   A  baseline  — the #42 recipe: dm-train on the OPEN side-by-side pen. Control.
//   B  corridor  — dm-train in a dense 2-wide channel (rivals on the driving
//                  line: forward + range-1 perpendicular alignment every tick).
//   C  staged    — corridor first (dense), THEN OPEN-pen sparring (range-2,
//                  sparse) — the W1->W2 staging pattern (master dense, generalize
//                  sparse). Bridges the range-1 -> range-2 sense transfer.
//   D  bootcamp  — (only if B/C miss the gate) many sparring cars in a channel so
//                  the cone is rarely empty; eval 1v1 OPEN.
//
// All arms share the shipped phase-(a) crate fire skill (trained once into BASE,
// then cloned) so only the dm-engagement geometry differs.
//
// GATE: an arm clears when fire-at-car propensity >= 50% in the OPEN eval AND
// plain-track movement is not degraded (meanX10 on plain ladders == the star's).
//
// Then, with the best arm's shooter (M-DM2/3/5): a SYMMETRIC duel TTK sweep
// (both cars the trained policy — the real mode), the cover delta, and the
// dodge/parry verdict on real TTK data.
//
// Run:  FOUNDRY_PROFILE=sims forge test --match-contract DeathmatchCurrSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract DeathmatchCurrSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[] pool;

    uint256 constant STAR = 90_003;    // the movement star (kind 2) — reused verbatim
    uint256 constant BASE = 60_500;    // crate-fire-trained kind-3 shooter (phase a); cloned per arm
    uint256 constant SPAR = 62_000;    // throwaway sparring partner (re-promoted per arm)
    uint256 constant DUEL = 63_000;    // symmetric-duel clone of the winning shooter
    // per-arm shooter ids (clones of BASE, then arm-specific dm training)
    uint256 constant SH_A = 61_100;
    uint256 constant SH_B = 61_200;
    uint256 constant SH_C = 61_300;
    uint256 constant SH_D = 61_400;
    uint256 constant TARGET = STAR;    // pristine mover, never dm-trained (eval target)

    uint8 constant PEN_H = 24;         // eval pen height (== #42)
    uint8 constant TALL_H = 80;        // TTK pen height: a chase long enough to bracket the 30-80 band
    uint8 constant CH_H = 42;          // corridor training height (tall: no early finish in-window)
    uint16 constant TICKS1 = 20;       // M-DM1 hit-rate window (== #42)
    uint16 constant TICKS2 = 40;       // dm-train window
    uint32 constant EVALS = 8;         // eval races per cell (rotating seeds, == #42)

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

    /// EVAL PEN (verbatim #42): two 1-wide lanes at x=1,x=3 hugged by walls, a
    /// shootable gap at x=2. kind 0 OPEN / 1 COVER (hurdle gap) / 2 MAZE (crate
    /// gap). Symmetric across x=2. UNCHANGED so the propensity numbers compare.
    function _buildPen(uint8 kind) internal returns (uint256 id) {
        id = this._paintPen(kind, PEN_H);
    }

    function _paintPen(uint8 kind, uint8 h) external returns (uint256 id) {
        uint8 w = 5;
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) {
            _set(t, w, 1, y, 0x10);
            _set(t, w, 3, y, 0x10);
            _set(t, w, 2, y, 0x10);
        }
        if (kind >= 1) {
            uint8 ob = kind == 1 ? 0xE0 : 0xF0;
            for (uint256 y = 2; y + 3 < h; y++) {
                if (y % 2 == 0) _set(t, w, 2, y, ob);
            }
        }
        _set(t, w, 1, 1, 0x18);
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 1, h - 2, 0x14);
        _set(t, w, 3, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// ENGAGEMENT CORRIDOR (the M-DM1b fix): a `width`-wide open channel hugged
    /// by walls, `nStart` cars starting across the top row, finishes across the
    /// bottom. No gap wall — the cars stay laterally adjacent (dense range-1
    /// perpendicular) AND weave into the same column (forward cone, range 1..3),
    /// so a rival sits on the driving line tick after tick. A 2-wide channel lets
    /// them slip past each other (no persistent rear-end lock — the #42 single-
    /// file chase collapse). Tall, so nobody finishes inside the dm-train window.
    function _buildChannel(uint8 width, uint8 h, uint8 nStart) internal returns (uint256 id) {
        id = this._paintChannel(width, h, nStart);
    }

    function _paintChannel(uint8 width, uint8 h, uint8 nStart) external returns (uint256 id) {
        uint8 w = width + 2;
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) {
            for (uint256 x = 1; x <= width; x++) _set(t, w, x, y, 0x10);
        }
        // starts across the top interior; if more cars than width, wrap to row 2
        for (uint256 k; k < nStart; k++) {
            uint256 sx = 1 + (k % width);
            uint256 sy = 1 + (k / width);
            _set(t, w, sx, sy, 0x18);
        }
        for (uint256 x = 1; x <= width; x++) _set(t, w, x, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // ---- movement-star raising (verbatim #42 "measured protocol") -------------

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

    // ---- shooter raising ------------------------------------------------------

    /// Phase (a): promote the star, raise the base crate-fire skill (mask 0x0F0).
    /// This is the shipped #42 phase-a end state — cloned into each arm's shooter.
    function _raiseBase() internal {
        engine.promoteBrain(STAR, BASE, 909);
        uint256 r0 = _buildR0();
        uint256 g1a = _buildGate(6, 0x71);
        uint256 g1b = _buildGate(7, 0x7A);
        uint32 walk = 30_000;
        uint32 r;
        while (r < 160) { this.trainOn(BASE, r0, walk, r, 40, 0x0F0); r += 40; }
        while (r < 800) {
            this.trainOn(BASE, (r / 40) % 2 == 0 ? g1a : g1b, walk, r, 40, 0x0F0);
            r += 40;
        }
    }

    /// Clone the crate-trained BASE weights into a fresh shooter id (exact copy).
    function _cloneBase(uint256 into, uint32 seed) internal {
        (, uint256[] memory words) = engine.getNNBrain(BASE);
        engine.setBrainKind(into, 3, seed);
        engine.setNNBrainWeights(into, words);
    }

    /// dm-train `shooter` vs `spar` on `pen` for `n` races (mask 0x0F0, movement
    /// frozen, HP high so nobody dies, hitReward paid per hit).
    function _dmTrain(uint256 shooter, uint256 spar, uint256 pen, uint32 n, uint32 seedBase)
        external
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = shooter;
        ids[1] = spar;
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 6_250;
            cfg.nnExtInputs = true;
            cfg.nnTrainMask = 0x0F0;
            cfg.maxTicks = TICKS2;
            cfg.dmHp = 100;
            cfg.hitReward = 8;
            engine.runRace(address(this), ids, pen, cfg);
        }
    }

    /// dm-train `shooter` vs SEVERAL sparring cars on `pen` (arm D bootcamp).
    function _dmTrainMulti(uint256 shooter, uint256[] memory spars, uint256 pen, uint32 n, uint32 seedBase)
        external
    {
        uint256[] memory ids = new uint256[](1 + spars.length);
        ids[0] = shooter;
        for (uint256 k; k < spars.length; k++) ids[1 + k] = spars[k];
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 6_250;
            cfg.nnExtInputs = true;
            cfg.nnTrainMask = 0x0F0;
            cfg.maxTicks = TICKS2;
            cfg.dmHp = 100;
            cfg.hitReward = 8;
            engine.runRace(address(this), ids, pen, cfg);
        }
    }

    // ---- the deathmatch eval --------------------------------------------------

    struct DmStat {
        uint32 hits;
        uint32 ticks;
        uint32 kills;
        uint32 ttkSum;
        uint32 fires;
        uint32 aligned;
    }

    /// Rotating-seed dm eval: `shooter` (index 0) vs the pristine passive mover
    /// (index 1). pbp is decoded to split the MECHANIC (fires/accuracy) from the
    /// ALIGNMENT (same-row, both-alive ticks = the in-cone proxy in this pen).
    function _dmEval(uint256 shooter, uint256 target, uint256 pen, uint8 dmHp, uint16 maxTicks, uint32 seedBase)
        external
        returns (DmStat memory st)
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = shooter;
        ids[1] = target;
        for (uint32 e; e < EVALS; e++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2);
            cfg.raceEps[0] = 0;
            cfg.raceEps[1] = 0;
            cfg.seed = seedBase + e * 7919;
            cfg.maxTicks = maxTicks;
            cfg.nnExtInputs = true;
            cfg.dmHp = dmHp;
            vm.recordLogs();
            engine.runRace(address(this), ids, pen, cfg);
            (uint16[] memory h, , uint16[] memory outTick) = engine.getLastRaceDm(address(this));
            (,, uint16 ticks,,,,,,) = engine.getLastRace(address(this));
            (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
            st.hits += h[0];
            st.ticks += ticks;
            if (outTick[1] != 0) { st.kills++; st.ttkSum += outTick[1]; }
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

    /// SYMMETRIC duel eval (M-DM2, the real mode): BOTH cars run the trained
    /// policy (`shooter` vs `clone`). Reports first-elimination tick (someone
    /// dies) and per-car kills. maxTicks generous so slow (cover) matches resolve.
    struct DuelStat {
        uint32 resolved;   // races where at least one car was eliminated
        uint32 firstSum;   // sum of first-elimination ticks over resolved races
        uint32 firstMin;   // min first-elim tick seen (fastest kill)
        uint32 firstMax;   // max first-elim tick over resolved races
        uint32 doubleK;    // races where BOTH were eliminated
        uint32 hits0;      // total hits by car 0
        uint32 hits1;      // total hits by car 1
    }

    function _dmDuel(uint256 a, uint256 b, uint256 pen, uint8 dmHp, uint16 maxTicks, uint32 seedBase)
        external
        returns (DuelStat memory st)
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = a;
        ids[1] = b;
        st.firstMin = type(uint32).max;
        for (uint32 e; e < EVALS; e++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2);
            cfg.raceEps[0] = 0;
            cfg.raceEps[1] = 0;
            cfg.seed = seedBase + e * 7919;
            cfg.maxTicks = maxTicks;
            cfg.nnExtInputs = true;
            cfg.dmHp = dmHp;
            engine.runRace(address(this), ids, pen, cfg);
            (uint16[] memory h, , uint16[] memory outTick) = engine.getLastRaceDm(address(this));
            st.hits0 += h[0];
            st.hits1 += h[1];
            uint16 t0 = outTick[0];
            uint16 t1 = outTick[1];
            if (t0 != 0 || t1 != 0) {
                uint32 first;
                if (t0 == 0) first = t1;
                else if (t1 == 0) first = t0;
                else { first = t0 < t1 ? t0 : t1; st.doubleK++; }
                st.resolved++;
                st.firstSum += first;
                if (first < st.firstMin) st.firstMin = first;
                if (first > st.firstMax) st.firstMax = first;
            }
        }
        if (st.resolved == 0) st.firstMin = 0;
    }

    // ---- measurement 1: the arms ---------------------------------------------

    function test_dm_arms() public {
        bool starOk = _raiseStar();
        console2.log("DM2 star raised", starOk);
        if (!starOk) { assertGt(uint256(1), 0, "apparatus"); return; }
        _raiseBase();

        uint256 open = _buildPen(0);
        uint256 cover = _buildPen(1);
        uint256 maze = _buildPen(2);

        // movement-preservation reference: the pristine star's plain-track pace.
        uint32 starMini = this.meanX10(STAR, mini);
        uint32 starP0 = this.meanX10(STAR, pool[0]);
        console2.log("MOVE ref star meanX10 mini/pool0", starMini, starP0);

        // ---- ARM A (baseline #42 recipe): dm-train on the OPEN side-by-side pen
        _cloneBase(SH_A, 8101);
        engine.promoteBrain(STAR, SPAR, 7010);
        this._dmTrain(SH_A, SPAR, _buildPen(0), 800, 40_000);
        _reportArm("A baseline OPEN-pen dm", SH_A, open, cover, maze, starMini, starP0);

        // ---- ARM B (corridor): dm-train in a dense 2-wide channel
        _cloneBase(SH_B, 8102);
        engine.promoteBrain(STAR, SPAR, 7011);
        this._dmTrain(SH_B, SPAR, _buildChannel(2, CH_H, 2), 800, 41_000);
        _reportArm("B corridor 2-wide dm", SH_B, open, cover, maze, starMini, starP0);

        // ---- ARM C (staged): corridor 400 THEN OPEN-pen 400
        _cloneBase(SH_C, 8103);
        engine.promoteBrain(STAR, SPAR, 7012);
        this._dmTrain(SH_C, SPAR, _buildChannel(2, CH_H, 2), 400, 42_000);
        engine.promoteBrain(STAR, SPAR, 7013);
        this._dmTrain(SH_C, SPAR, _buildPen(0), 400, 42_500);
        _reportArm("C staged corridor->OPEN dm", SH_C, open, cover, maze, starMini, starP0);

        assertGt(uint256(1), 0, "apparatus");
    }

    /// Arm D bootcamp — run only if A/B/C miss the gate. Separated so the arms
    /// run stays cheap; wired the same way.
    function test_dm_arm_d() public {
        bool starOk = _raiseStar();
        if (!starOk) { assertGt(uint256(1), 0, "apparatus"); return; }
        _raiseBase();
        uint256 open = _buildPen(0);
        uint256 cover = _buildPen(1);
        uint256 maze = _buildPen(2);
        uint32 starMini = this.meanX10(STAR, mini);
        uint32 starP0 = this.meanX10(STAR, pool[0]);

        _cloneBase(SH_D, 8104);
        // 5 sparring movers in a 4-wide channel -> the cone is rarely empty
        uint256[] memory spars = new uint256[](5);
        for (uint256 k; k < 5; k++) {
            spars[k] = 64_100 + k;
            engine.promoteBrain(STAR, spars[k], uint32(7100 + k));
        }
        this._dmTrainMulti(SH_D, spars, _buildChannel(4, CH_H, 6), 800, 43_000);
        _reportArm("D bootcamp 6-car channel", SH_D, open, cover, maze, starMini, starP0);
        assertGt(uint256(1), 0, "apparatus");
    }

    function _reportArm(
        string memory tag,
        uint256 sh,
        uint256 open,
        uint256 cover,
        uint256 maze,
        uint32 starMini,
        uint32 starP0
    ) internal {
        console2.log(string.concat("=== ARM ", tag, " ==="));
        DmStat memory o = this._dmEval(sh, TARGET, open, 200, TICKS1, 0xD1A0);
        DmStat memory c = this._dmEval(sh, TARGET, cover, 200, TICKS1, 0xD1C0);
        DmStat memory m = this._dmEval(sh, TARGET, maze, 200, TICKS1, 0xD1E0);
        _logRate("OPEN ", o);
        _logRate("COVER", c);
        _logRate("MAZE ", m);
        // movement preservation: plain-track pace vs the star's
        uint32 shMini = this.meanX10(sh, mini);
        uint32 shP0 = this.meanX10(sh, pool[0]);
        console2.log(string.concat(
            "  MOVE mini star/sh ", vm.toString(starMini), "/", vm.toString(shMini),
            "  pool0 star/sh ", vm.toString(starP0), "/", vm.toString(shP0),
            "  preserved=", (shMini <= starMini && shP0 <= starP0) ? "YES" : "NO"
        ));
    }

    // ---- measurement 2: TTK sweep + cover delta on the WINNING shooter --------
    // The winning arm is set after reading test_dm_arms. Default = C (staged);
    // change WIN_* below if a different arm clears best.

    function test_dm_ttk() public {
        bool starOk = _raiseStar();
        console2.log("DM2 star raised", starOk);
        if (!starOk) { assertGt(uint256(1), 0, "apparatus"); return; }
        _raiseBase();

        // --- train the WINNING arm's shooter: ARM D bootcamp (dense-target
        // 6-car channel), reproduced verbatim from test_dm_arm_d (same seeds,
        // spar ids, budget) so this is the exact D shooter. ARM D cleared the
        // OPEN propensity gate (115%); A/B/C did not. ---
        uint256 WIN = SH_D;
        _cloneBase(WIN, 8104);
        uint256[] memory spars = new uint256[](5);
        for (uint256 k; k < 5; k++) {
            spars[k] = 64_100 + k;
            engine.promoteBrain(STAR, spars[k], uint32(7100 + k));
        }
        this._dmTrainMulti(WIN, spars, _buildChannel(4, CH_H, 6), 800, 43_000);
        // clone the trained winner into a second id for the SYMMETRIC duel
        (, uint256[] memory ww) = engine.getNNBrain(WIN);
        engine.setBrainKind(DUEL, 3, 8888);
        engine.setNNBrainWeights(DUEL, ww);

        uint256 open = _buildPen(0);
        uint256 cover = _buildPen(1);

        // ---- M-DM1 propensity of the winner (asymmetric vs passive star) ----
        console2.log("=== WINNER propensity (vs passive star, window=20) ===");
        DmStat memory o1 = this._dmEval(WIN, TARGET, open, 200, TICKS1, 0xE1A0);
        DmStat memory c1 = this._dmEval(WIN, TARGET, cover, 200, TICKS1, 0xE1C0);
        _logRate("OPEN ", o1);
        _logRate("COVER", c1);

        // ---- M-DM3 cover delta: hits/100 open vs cover, real fire volume ----
        console2.log("=== M-DM3 cover delta hits/100 OPEN vs COVER ===");
        console2.log("  OPEN/COVER", _per100(o1), _per100(c1));

        // A 24-tall pen lets a target ESCAPE by finishing (~22 ticks) before
        // enough hits land for hp>~9, and makes the symmetric duel a race not a
        // fight. Both TTK sweeps use a TALL (80) pen so the chase lasts long
        // enough to bracket the 30-80 band.
        uint256 openT = this._paintPen(0, TALL_H);
        uint256 coverT = this._paintPen(1, TALL_H);
        uint8[6] memory hps = [uint8(4), 8, 12, 16, 24, 32];

        // ---- M-DM2a ASYMMETRIC TTK (winner vs passive star): the hp->TTK curve
        // the recommendation reads off. The passive mover is a clean, aligned
        // target so real fire volume converts to eliminations. ----
        console2.log("=== M-DM2a asymmetric TTK (winner vs passive star, tall pen): hp -> kills/8 avgElimTick ===");
        for (uint256 k; k < hps.length; k++) {
            uint8 hp = hps[k];
            DmStat memory os = this._dmEval(WIN, TARGET, openT, hp, 100, 0xE300 + uint32(hp));
            DmStat memory cs = this._dmEval(WIN, TARGET, coverT, hp, 100, 0xE340 + uint32(hp));
            _logTtkAsym("OPEN ", hp, os);
            _logTtkAsym("COVER", hp, cs);
        }

        // ---- M-DM2b SYMMETRIC duel (both cars the trained policy — the real
        // mode): does a mirror match resolve by elimination? ----
        console2.log("=== M-DM2b symmetric duel (tall pen): hp -> first-elim min/avg/max, resolved/8, dblKills ===");
        for (uint256 k; k < hps.length; k++) {
            uint8 hp = hps[k];
            DuelStat memory od = this._dmDuel(WIN, DUEL, openT, hp, 100, 0xE400 + uint32(hp));
            DuelStat memory cd = this._dmDuel(WIN, DUEL, coverT, hp, 100, 0xE480 + uint32(hp));
            _logDuel("OPEN ", hp, od);
            _logDuel("COVER", hp, cd);
        }

        assertGt(uint256(1), 0, "apparatus");
    }

    function _per100(DmStat memory st) internal pure returns (uint32) {
        return st.ticks == 0 ? 0 : st.hits * 100 / st.ticks;
    }

    function _prop(DmStat memory st) internal pure returns (uint32) {
        return st.aligned == 0 ? 0 : st.fires * 100 / st.aligned;
    }

    function _logRate(string memory tag, DmStat memory st) internal pure {
        console2.log(string.concat(
            "  ", tag,
            " hits=", vm.toString(st.hits),
            " ticks=", vm.toString(st.ticks),
            " hits/100=", vm.toString(_per100(st)),
            " fires=", vm.toString(st.fires),
            " aligned=", vm.toString(st.aligned),
            " PROPENSITY(fires/aligned%)=", vm.toString(_prop(st))
        ));
    }

    function _logTtkAsym(string memory tag, uint8 hp, DmStat memory st) internal pure {
        uint32 avg = st.kills == 0 ? 0 : st.ttkSum / st.kills;
        console2.log(string.concat(
            "  hp=", vm.toString(hp), " ", tag,
            " kills=", vm.toString(st.kills), "/", vm.toString(EVALS),
            " avgElimTick=", vm.toString(avg),
            " hits/100=", vm.toString(_per100(st))
        ));
    }

    function _logDuel(string memory tag, uint8 hp, DuelStat memory st) internal pure {
        uint32 avg = st.resolved == 0 ? 0 : st.firstSum / st.resolved;
        console2.log(string.concat(
            "  hp=", vm.toString(hp), " ", tag,
            " resolved=", vm.toString(st.resolved), "/", vm.toString(EVALS),
            " firstElim min/avg/max=", vm.toString(st.firstMin), "/", vm.toString(avg), "/", vm.toString(st.firstMax),
            " dblKills=", vm.toString(st.doubleK),
            " hits0/1=", string.concat(vm.toString(st.hits0), "/", vm.toString(st.hits1))
        ));
    }
}
