// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// DEATHMATCH SIM 3 — M-DM1c SYMMETRIC ENGAGEMENT (research/deathmatch.md #43).
//
// Finding #43: the ARM-D bootcamp shooter fires-at-car (115% propensity, hits/100
// = 28 asymmetric) and the mechanic CAN kill (asymmetric TTK ~= 1.0*hp OPEN,
// 2.0*hp COVER). But the REAL mode — a SYMMETRIC 1v1 (both cars the trained
// policy) — resolves 0/8 at every hp (4..32): two mirror shooters DISENGAGE after
// the opening exchange. The next gate is SUSTAINED MUTUAL ENGAGEMENT.
//
// This file (a) DIAGNOSES why symmetric duels disengage (decode replays: racing to
// finish / row-desync / active avoidance), then runs the arms that produce
// sustained mutual engagement:
//   E  no-finish arena  — the race's finish/progress pull is the suspected
//                         disengager. TrackManager REQUIRES a reachable finish
//                         (addTrack reverts "no finish" / "start unreachable"), so
//                         "no-finish" = a bounded box where finishing is
//                         maxTicks-irrelevant (large box; combat resolves first).
//   F  shooter-vs-shooter dm-training — arm D trained vs a PASSIVE crowd; retrain
//                         the D bootcamp with dm DAMAGE ON so holding the lock is
//                         credited. Movement-preservation check required.
//   G  bounded pen       — a SMALL closed arena where cone alignment is frequent
//                         BY CONSTRUCTION (geometry forces engagement).
// Combinations (E+F etc.) only if singles fail.
//
// GATE: >= 6/8 symmetric 1v1s resolve (one car eliminated) within 100 ticks at
// SOME hp. Report the resolution-tick distribution.
//
// The shooter is ARM D reproduced verbatim from DeathmatchCurrSim (same star,
// same crate-fire BASE, same 6-car 4-wide channel bootcamp, same seeds/budget),
// so arms E/G are pure eval-geometry changes on the identical trained policy.
//
// Run:  FOUNDRY_PROFILE=sims forge test --match-contract DeathmatchDuelSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract DeathmatchDuelSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[] pool;

    uint256 constant STAR = 90_003;
    uint256 constant BASE = 60_500;
    uint256 constant SH_D = 61_400;    // ARM D bootcamp shooter (crowd-trained)
    uint256 constant SH_F = 61_500;    // ARM F shooter (dm-damage-on bootcamp)
    uint256 constant DUEL = 63_000;    // symmetric clone of the shooter under test
    uint256 constant TARGET = STAR;    // pristine passive mover (asymmetric ref)

    uint8 constant PEN_H = 24;
    uint8 constant TALL_H = 80;
    uint8 constant CH_H = 42;
    uint16 constant TICKS1 = 20;
    uint16 constant TICKS2 = 40;
    uint32 constant EVALS = 8;

    // storage-backed duel result collector (via_ir stack relief)
    uint16[] duelFirsts;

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

    // ---- track painters (external self-calls dodge the via_ir stack) ----------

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

    /// EVAL PEN (verbatim #42/#43): two 1-wide lanes at x=1,x=3, gap at x=2.
    /// kind 0 OPEN / 1 COVER (hurdle gap) / 2 MAZE (crate gap).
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

    function _buildChannel(uint8 width, uint8 h, uint8 nStart) internal returns (uint256 id) {
        id = this._paintChannel(width, h, nStart);
    }

    function _paintChannel(uint8 width, uint8 h, uint8 nStart) external returns (uint256 id) {
        uint8 w = width + 2;
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) {
            for (uint256 x = 1; x <= width; x++) _set(t, w, x, y, 0x10);
        }
        for (uint256 k; k < nStart; k++) {
            uint256 sx = 1 + (k % width);
            uint256 sy = 1 + (k / width);
            _set(t, w, sx, sy, 0x18);
        }
        for (uint256 x = 1; x <= width; x++) _set(t, w, x, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// BOUNDED BOX (arms E/G). `interior` x `interior` open road hugged by walls.
    /// Two starts near the top interior, `gap` apart, symmetric about center; a
    /// single finish at bottom-center. cover=1 scatters hurdles (0xE0, jumpable so
    /// BFS still validates) in a sparse checker across the middle so ~half the
    /// side/forward shots are blocked (the M-DM3 cover geometry). A SMALL box (G)
    /// makes both cars almost always within cone range; a LARGE box (E) makes the
    /// finish maxTicks-irrelevant so combat, not the finish line, ends the match.
    function _paintBox(uint8 interior, uint8 gap, uint8 cover) external returns (uint256 id) {
        uint8 w = interior + 2;
        uint8 h = interior + 2;
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) {
            for (uint256 x = 1; x + 1 < w; x++) _set(t, w, x, y, 0x10);
        }
        if (cover == 1) {
            for (uint256 y = 3; y + 3 < h; y++) {
                for (uint256 x = 2; x + 2 < w; x++) {
                    if ((x + y) % 2 == 0) _set(t, w, x, y, 0xE0);
                }
            }
        }
        uint256 cx = w / 2;
        uint256 g = gap;
        _set(t, w, cx - g, 1, 0x18);
        _set(t, w, cx + g, 1, 0x18);
        _set(t, w, cx, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // ---- star raising (verbatim #42/#43) --------------------------------------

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

    /// Phase (a): promote the star, raise the base crate-fire skill (mask 0x0F0).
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

    function _cloneBase(uint256 into, uint32 seed) internal {
        (, uint256[] memory words) = engine.getNNBrain(BASE);
        engine.setBrainKind(into, 3, seed);
        engine.setNNBrainWeights(into, words);
    }

    /// dm-train vs SEVERAL sparring cars (arm D bootcamp). dmDamage=false keeps the
    /// spars passive (D recipe); dmDamage=true lets them shoot back (arm F).
    function _dmTrainMulti(
        uint256 shooter,
        uint256[] memory spars,
        uint256 pen,
        uint32 n,
        uint32 seedBase,
        uint8 hp
    ) external {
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
            cfg.dmHp = hp;
            cfg.hitReward = 8;
            engine.runRace(address(this), ids, pen, cfg);
        }
    }

    /// Reproduce the ARM D bootcamp shooter (verbatim seeds/budget). hp=100 = the
    /// shipped D recipe (passive crowd); hp lower = arm F (damage on).
    function _trainBootcamp(uint256 shooter, uint32 cloneSeed, uint8 trainHp) internal {
        _cloneBase(shooter, cloneSeed);
        uint256[] memory spars = new uint256[](5);
        for (uint256 k; k < 5; k++) {
            spars[k] = 64_100 + k;
            engine.promoteBrain(STAR, spars[k], uint32(7100 + k));
        }
        this._dmTrainMulti(shooter, spars, _buildChannel(4, CH_H, 6), 800, 43_000, trainHp);
    }

    function _cloneInto(uint256 from, uint256 into, uint32 seed) internal {
        (, uint256[] memory ww) = engine.getNNBrain(from);
        engine.setBrainKind(into, 3, seed);
        engine.setNNBrainWeights(into, ww);
    }

    // ---- asymmetric propensity/TTK eval (vs passive star) ---------------------

    struct DmStat {
        uint32 hits;
        uint32 ticks;
        uint32 kills;
        uint32 ttkSum;
        uint32 fires;
        uint32 aligned;
    }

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
            cfg.seed = seedBase + e * 7919;
            cfg.maxTicks = maxTicks;
            cfg.nnExtInputs = true;
            cfg.dmHp = dmHp;
            vm.recordLogs();
            engine.runRace(address(this), ids, pen, cfg);
            (uint16[] memory h, , uint16[] memory outTick) = engine.getLastRaceDm(address(this));
            (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
            st.hits += h[0];
            st.ticks += maxTicks; // window-normalized like #43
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

    // ---- SYMMETRIC duel eval (the real mode) ----------------------------------

    struct DuelStat {
        uint32 resolved;
        uint32 firstSum;
        uint32 firstMin;
        uint32 firstMax;
        uint32 doubleK;
        uint32 hits0;
        uint32 hits1;
    }

    function _dmDuel(uint256 a, uint256 b, uint256 pen, uint8 dmHp, uint16 maxTicks, uint32 seedBase)
        external
        returns (DuelStat memory st)
    {
        delete duelFirsts;
        uint256[] memory ids = new uint256[](2);
        ids[0] = a;
        ids[1] = b;
        st.firstMin = type(uint32).max;
        for (uint32 e; e < EVALS; e++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2);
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
                duelFirsts.push(uint16(first));
            }
        }
        if (st.resolved == 0) st.firstMin = 0;
    }

    // ---- DIAGNOSIS: why does a symmetric duel disengage? ----------------------
    // Decode the pbp of the symmetric duel in the EXACT M-DM2b geometry (OPEN tall
    // lane pen). Per race, classify: did the cars (a) FINISH (bit0) — win-cond
    // pulls them to the line; (b) DESYNC in y (rows diverge, never re-align in the
    // straight lane); or (c) actively avoid. Also dump the first ticks of race 0.

    struct DiagStat {
        uint32 alignedTicks;
        uint32 lastAligned;
        uint32 firstDesync;
        uint32 fin0Tick;
        uint32 fin1Tick;
        uint32 finalY0;
        uint32 finalY1;
        uint32 out0;
        uint32 out1;
        uint32 hits0;
        uint32 hits1;
    }

    function _diagnose(uint256 a, uint256 b, uint256 pen, uint8 dmHp, uint16 maxTicks, uint32 seedBase)
        external
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = a;
        ids[1] = b;
        for (uint32 e; e < EVALS; e++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2);
            cfg.seed = seedBase + e * 7919;
            cfg.maxTicks = maxTicks;
            cfg.nnExtInputs = true;
            cfg.dmHp = dmHp;
            vm.recordLogs();
            engine.runRace(address(this), ids, pen, cfg);
            (uint16[] memory h, , uint16[] memory outTick) = engine.getLastRaceDm(address(this));
            (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
            DiagStat memory d;
            d.out0 = outTick[0];
            d.out1 = outTick[1];
            d.hits0 = h[0];
            d.hits1 = h[1];
            bool desynced;
            uint256 snaps = pbp.length / 6;
            for (uint256 t = 1; t < snaps; t++) {
                uint256 o0 = (t * 2) * 3;
                uint256 o1 = (t * 2 + 1) * 3;
                uint8 y0 = uint8(pbp[o0 + 1]);
                uint8 y1 = uint8(pbp[o1 + 1]);
                uint8 f0 = uint8(pbp[o0 + 2]);
                uint8 f1 = uint8(pbp[o1 + 2]);
                if (d.fin0Tick == 0 && (f0 & 1) != 0) d.fin0Tick = uint32(t);
                if (d.fin1Tick == 0 && (f1 & 1) != 0) d.fin1Tick = uint32(t);
                bool bothLive = (f0 & 1) == 0 && (f1 & 1) == 0;
                if (bothLive && y0 == y1) {
                    d.alignedTicks++;
                    d.lastAligned = uint32(t);
                } else if (bothLive && !desynced && t > 1) {
                    d.firstDesync = uint32(t);
                    desynced = true;
                }
                d.finalY0 = y0;
                d.finalY1 = y1;
                // dump the opening of race 0 to SEE the desync mechanism
                if (e == 0 && t <= 24) {
                    console2.log(string.concat(
                        "    t=", vm.toString(t),
                        " y0/y1=", vm.toString(y0), "/", vm.toString(y1),
                        " act0/1=", vm.toString(uint8(f0 >> 4)), "/", vm.toString(uint8(f1 >> 4)),
                        " hitFlag0/1=", vm.toString(uint8((f0 >> 3) & 1)), "/", vm.toString(uint8((f1 >> 3) & 1)),
                        " fin0/1=", vm.toString(uint8(f0 & 1)), "/", vm.toString(uint8(f1 & 1))
                    ));
                }
            }
            console2.log(string.concat(
                "  seed#", vm.toString(e),
                " aligned=", vm.toString(d.alignedTicks),
                " lastAlign=", vm.toString(d.lastAligned),
                " firstDesync=", vm.toString(d.firstDesync),
                " finY0/1=", string.concat(vm.toString(d.finalY0), "/", vm.toString(d.finalY1)),
                " fin0/1@=", string.concat(vm.toString(d.fin0Tick), "/", vm.toString(d.fin1Tick)),
                " out0/1@=", string.concat(vm.toString(d.out0), "/", vm.toString(d.out1)),
                " hits0/1=", string.concat(vm.toString(d.hits0), "/", vm.toString(d.hits1))
            ));
        }
    }

    // ---- reporters ------------------------------------------------------------

    function _per100(DmStat memory st) internal pure returns (uint32) {
        return st.ticks == 0 ? 0 : st.hits * 100 / st.ticks;
    }

    function _logDuel(string memory tag, uint8 hp, DuelStat memory st) internal view {
        uint32 avg = st.resolved == 0 ? 0 : st.firstSum / st.resolved;
        string memory dist = "";
        for (uint256 i; i < duelFirsts.length; i++) {
            dist = string.concat(dist, i == 0 ? "" : ",", vm.toString(duelFirsts[i]));
        }
        console2.log(string.concat(
            "  hp=", vm.toString(hp), " ", tag,
            " resolved=", vm.toString(st.resolved), "/", vm.toString(EVALS),
            " firstElim min/avg/max=", vm.toString(st.firstMin), "/", vm.toString(avg), "/", vm.toString(st.firstMax),
            " dbl=", vm.toString(st.doubleK),
            " firsts=[", dist, "]",
            " hits0/1=", string.concat(vm.toString(st.hits0), "/", vm.toString(st.hits1))
        ));
    }

    // ---- RUN 1: diagnosis + ARM E (large box) + ARM G (small box) -------------

    function test_dm_diagnose_and_boxes() public {
        bool starOk = _raiseStar();
        console2.log("DM3 star raised", starOk);
        if (!starOk) { assertGt(uint256(1), 0, "apparatus"); return; }
        _raiseBase();
        _trainBootcamp(SH_D, 8104, 100);            // ARM D shooter, verbatim
        _cloneInto(SH_D, DUEL, 8888);               // symmetric clone

        // -- DIAGNOSIS: symmetric duel in the M-DM2b OPEN tall lane pen (hp=8) --
        console2.log("=== DIAGNOSIS: symmetric duel, OPEN tall lane pen, hp=8 ===");
        uint256 laneT = this._paintPen(0, TALL_H);
        this._diagnose(SH_D, DUEL, laneT, 8, 100, 0xD1A0);

        uint8[6] memory hps = [uint8(4), 8, 12, 16, 24, 32];

        // -- ARM G: SMALL bounded box (interior 5, starts 2 apart) --
        console2.log("=== ARM G small box interior=5 gap=1 (symmetric duel) ===");
        uint256 boxG = this._paintBox(5, 1, 0);
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory s = this._dmDuel(SH_D, DUEL, boxG, hps[k], 100, 0xB100 + uint32(hps[k]));
            _logDuel("boxG", hps[k], s);
        }

        // -- ARM E: LARGE bounded box (interior 11) — finish maxTicks-irrelevant --
        console2.log("=== ARM E large box interior=11 gap=2 (symmetric duel) ===");
        uint256 boxE = this._paintBox(11, 2, 0);
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory s = this._dmDuel(SH_D, DUEL, boxE, hps[k], 100, 0xB200 + uint32(hps[k]));
            _logDuel("boxE", hps[k], s);
        }

        // -- mid box (interior 7) for reference --
        console2.log("=== mid box interior=7 gap=1 (symmetric duel) ===");
        uint256 boxM = this._paintBox(7, 1, 0);
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory s = this._dmDuel(SH_D, DUEL, boxM, hps[k], 100, 0xB300 + uint32(hps[k]));
            _logDuel("boxM", hps[k], s);
        }

        assertGt(uint256(1), 0, "apparatus");
    }

    // ---- RUN 2: ARM F (dm-damage-on bootcamp) — only if E/G miss the gate ------

    function test_dm_arm_f() public {
        bool starOk = _raiseStar();
        console2.log("DM3 star raised", starOk);
        if (!starOk) { assertGt(uint256(1), 0, "apparatus"); return; }
        _raiseBase();

        // movement-preservation reference (pristine star)
        uint32 starMini = this.meanX10(STAR, mini);
        uint32 starP0 = this.meanX10(STAR, pool[0]);
        console2.log("MOVE ref star meanX10 mini/pool0", starMini, starP0);

        // ARM F: same bootcamp but dm DAMAGE ON during training (spars shoot back,
        // low hp so re-engagement / holding the lock gets credited).
        _trainBootcamp(SH_F, 8105, 12);
        _cloneInto(SH_F, DUEL, 8889);

        // movement-preservation check
        uint32 fMini = this.meanX10(SH_F, mini);
        uint32 fP0 = this.meanX10(SH_F, pool[0]);
        console2.log(string.concat(
            "MOVE F mini star/sh ", vm.toString(starMini), "/", vm.toString(fMini),
            "  pool0 star/sh ", vm.toString(starP0), "/", vm.toString(fP0),
            "  preserved=", (fMini <= starMini * 11 / 10 && fP0 <= starP0 * 11 / 10) ? "YES" : "NO"
        ));

        // asymmetric propensity sanity (did F keep fire-at-car?)
        uint256 laneEval = this._paintPen(0, PEN_H);
        DmStat memory o = this._dmEval(SH_F, TARGET, laneEval, 200, TICKS1, 0xF1A0);
        console2.log(string.concat(
            "  ARM F OPEN propensity hits/100=", vm.toString(_per100(o)),
            " fires=", vm.toString(o.fires), " aligned=", vm.toString(o.aligned)
        ));

        uint8[6] memory hps = [uint8(4), 8, 12, 16, 24, 32];

        // symmetric duel: OPEN tall lane (does F hold the lock the lane geometry
        // starves?) and the small box (does F + geometry over-resolve?)
        console2.log("=== ARM F symmetric duel, OPEN tall lane pen ===");
        uint256 laneT = this._paintPen(0, TALL_H);
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory s = this._dmDuel(SH_F, DUEL, laneT, hps[k], 100, 0xF400 + uint32(hps[k]));
            _logDuel("F-lane", hps[k], s);
        }
        console2.log("=== ARM F symmetric duel, small box interior=5 ===");
        uint256 boxG = this._paintBox(5, 1, 0);
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory s = this._dmDuel(SH_F, DUEL, boxG, hps[k], 100, 0xF500 + uint32(hps[k]));
            _logDuel("F-boxG", hps[k], s);
        }

        assertGt(uint256(1), 0, "apparatus");
    }

    // ---- RUN 3: FINAL — hp sweep + cover delta in the winning geometry ---------
    // Filled in after run 1 identifies the winning box size. Uses ARM D shooter.

    function test_dm_final() public {
        bool starOk = _raiseStar();
        console2.log("DM3 star raised", starOk);
        if (!starOk) { assertGt(uint256(1), 0, "apparatus"); return; }
        _raiseBase();
        _trainBootcamp(SH_D, 8104, 100);
        _cloneInto(SH_D, DUEL, 8888);

        // WINNING geometry (run 1): a small bounded box resolves 8/8 at every hp
        // (int=5 and int=7 both). int=7 is chosen for the FINAL because it has room
        // for a real hurdle field (M-DM3 cover) while still resolving 8/8 open.
        uint8 WIN_INT = 7;
        uint8 WIN_GAP = 1;

        // hp sweep bracketing the 30-80 tick band (OPEN TTK ~= 1*hp from run 1)
        uint8[8] memory hps = [uint8(8), 16, 24, 32, 40, 48, 64, 80];

        console2.log("=== FINAL hp sweep, OPEN box (symmetric duel) ===");
        uint256 boxOpen = this._paintBox(WIN_INT, WIN_GAP, 0);
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory s = this._dmDuel(SH_D, DUEL, boxOpen, hps[k], 100, 0xC100 + uint32(hps[k]));
            _logDuel("OPEN ", hps[k], s);
        }

        console2.log("=== FINAL hp sweep, COVER box (symmetric duel) M-DM3 ===");
        uint256 boxCover = this._paintBox(WIN_INT, WIN_GAP, 1);
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory s = this._dmDuel(SH_D, DUEL, boxCover, hps[k], 100, 0xC200 + uint32(hps[k]));
            _logDuel("COVER", hps[k], s);
        }

        // M-DM3 cover delta in the box (asymmetric hits/100, real fire volume)
        console2.log("=== M-DM3 cover delta (asymmetric vs passive star, box) ===");
        DmStat memory o = this._dmEval(SH_D, TARGET, boxOpen, 200, 40, 0xC300);
        DmStat memory c = this._dmEval(SH_D, TARGET, boxCover, 200, 40, 0xC340);
        console2.log(string.concat(
            "  OPEN hits/100=", vm.toString(_per100(o)),
            "  COVER hits/100=", vm.toString(_per100(c))
        ));

        assertGt(uint256(1), 0, "apparatus");
    }
}
