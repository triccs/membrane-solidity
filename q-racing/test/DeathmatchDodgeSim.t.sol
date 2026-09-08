// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// DEATHMATCH SIM 4 — S-DM2: DODGE verb (kind-4) + entrant-order FAIRNESS
// (research/deathmatch.md finding #45 flipped the dodge gate to WARRANTED).
//
// Finding #45 (DeathmatchDuelSim): a SMALL bounded box (interior 5-7) resolves the
// symmetric duel 8/8, but degenerately — hits land EVERY tick (1 hp/tick, the max
// rate), ZERO maneuvering, cover inert, and the fire path resolves in CAR-INDEX
// order so entrant 0 wins every mirror duel. This file measures two fixes:
//
//   A. FAIRNESS — the fire-resolution pass now runs in a per-tick SEED-DERIVED
//      order (QRaceEngine.simulateTick), so the killing hit is no longer owned by
//      entrant 0. Measured with NO dodge (arm 0): the win split should stop being
//      8/0. TTK should still be ~1 hp/tick.
//   B. DODGE (action 9, kind-4) — negate all incoming hits the tick it is played,
//      then a 1-tick STUN (the mandatory tradeoff). Legal ONLY when threatened
//      (an enemy has YOU in its cone), sensed on Tier-C col 56. Trained from the
//      ARM-D bootcamp shooter via promoteToDodge + a masked (0x200) dodge curriculum.
//
// M-DM6 arms (8 rotating seeds, small box):
//   arm 0  fairness alone (kind-3 vs kind-3)      — win split, TTK
//   arm 1  both cars dodge-trained (kind-4)       — dodge used? TTK stretch?
//                                                    still resolves? maneuvering?
//   arm 2  dodge-trained (k4) vs dodge-naive (k3) — is dodge an advantage?
//
// The shooter is ARM D reproduced verbatim from DeathmatchDuelSim (same star, base,
// 6-car channel bootcamp, same seeds/budget). Run:
//   FOUNDRY_PROFILE=sims forge test --match-contract DeathmatchDodgeSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract DeathmatchDodgeSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[] pool;

    uint256 constant STAR = 90_003;
    uint256 constant BASE = 60_500;
    uint256 constant SH_D = 61_400;    // ARM D bootcamp shooter (kind 3)
    uint256 constant DUEL = 63_000;    // kind-3 mirror clone (arm 0)
    uint256 constant DODGER = 62_000;  // kind-4 dodge-trained (break-even reward)
    uint256 constant DODGER2 = 62_100; // kind-4 dodge-trained mirror (arm 1)
    uint256 constant DODGER_B = 62_200;  // kind-4 dodge, stun NOT back-pressed (arm 1b)
    uint256 constant DODGER_B2 = 62_300; // arm 1b mirror
    uint256 constant TARGET = STAR;    // pristine passive mover (asymmetric ref)

    uint8 constant CH_H = 42;
    uint16 constant TICKS1 = 20;
    uint16 constant TICKS2 = 40;
    uint32 constant EVALS = 8;

    // dodge training hyperparameters
    uint8 constant TRAIN_HP = 12;
    int16 constant HIT_REWARD = 8;
    int16 constant HIT_PENALTY = 16;   // avoiding damage worth 2x dealing it
    uint32 constant DODGE_BUDGET = 900;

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
        for (uint256 i; i < 6; i++) pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
    }

    // ---- track painters (verbatim from DeathmatchDuelSim) ---------------------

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
        for (uint256 j; j < nJ; j++) { strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3)); hSum += strides[j]; }
        id = this._paintLadder(strides, uint8(hSum), rnd, false);
    }
    function _buildGate(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) { strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3)); hSum += strides[j]; }
        id = this._paintLadder(strides, uint8(hSum), rnd, true);
    }
    function _paintLadder(uint8[] memory strides, uint8 h, uint256 rnd, bool crateGates)
        external returns (uint256 id)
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
            for (uint256 r = R; r <= R + S - 2; r++) { _set(t, w, fx, r, 0x20); _set(t, w, sx, r, 0x10); }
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
        uint8 w = 7; uint8 h = 8;
        bytes memory t = _blank(w, h);
        _set(t, w, 3, 1, 0x18); _set(t, w, 3, 2, 0x10); _set(t, w, 3, 3, 0xF0);
        _set(t, w, 3, 4, 0x10); _set(t, w, 3, 5, 0x10); _set(t, w, 3, 6, 0x14);
        id = tm.addTrack(w, h, t);
    }
    /// EVAL PEN (verbatim #42/#43): two 1-wide lanes at x=1,x=3, gap at x=2.
    function _paintPen(uint8 kind, uint8 h) external returns (uint256 id) {
        uint8 w = 5;
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) { _set(t, w, 1, y, 0x10); _set(t, w, 3, y, 0x10); _set(t, w, 2, y, 0x10); }
        if (kind >= 1) {
            uint8 ob = kind == 1 ? 0xE0 : 0xF0;
            for (uint256 y = 2; y + 3 < h; y++) if (y % 2 == 0) _set(t, w, 2, y, ob);
        }
        _set(t, w, 1, 1, 0x18); _set(t, w, 3, 1, 0x18);
        _set(t, w, 1, h - 2, 0x14); _set(t, w, 3, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }
    function _buildChannel(uint8 width, uint8 h, uint8 nStart) internal returns (uint256 id) {
        id = this._paintChannel(width, h, nStart);
    }
    function _paintChannel(uint8 width, uint8 h, uint8 nStart) external returns (uint256 id) {
        uint8 w = width + 2;
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) for (uint256 x = 1; x <= width; x++) _set(t, w, x, y, 0x10);
        for (uint256 k; k < nStart; k++) { uint256 sx = 1 + (k % width); uint256 sy = 1 + (k / width); _set(t, w, sx, sy, 0x18); }
        for (uint256 x = 1; x <= width; x++) _set(t, w, x, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }
    /// BOUNDED BOX (arms): interior x interior open road hugged by walls; two starts
    /// near the top, `gap` apart, symmetric about center; finish at bottom-center.
    function _paintBox(uint8 interior, uint8 gap, uint8 cover) external returns (uint256 id) {
        uint8 w = interior + 2; uint8 h = interior + 2;
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) for (uint256 x = 1; x + 1 < w; x++) _set(t, w, x, y, 0x10);
        if (cover == 1) {
            for (uint256 y = 3; y + 3 < h; y++) for (uint256 x = 2; x + 2 < w; x++) if ((x + y) % 2 == 0) _set(t, w, x, y, 0xE0);
        }
        uint256 cx = w / 2; uint256 g = gap;
        _set(t, w, cx - g, 1, 0x18); _set(t, w, cx + g, 1, 0x18); _set(t, w, cx, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // ---- star raising (verbatim) ----------------------------------------------

    function trainOn(uint256 id, uint256 trk, uint32 seedBase, uint32 s0, uint32 n, uint16 mask) external {
        uint256[] memory ids = new uint256[](1); ids[0] = id;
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
        uint256[] memory ids = new uint256[](1); ids[0] = id;
        for (uint32 r = 0; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1); cfg.raceEps[0] = 4;
            cfg.seed = 70_000 + r * 977; cfg.nnExtInputs = true;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, cfg);
            total += fin ? steps : 100;
        }
        mx10 = total * 10 / 8;
    }
    function allFinish(uint256 id, uint256 trk) public returns (bool ok) { return this.meanX10(id, trk) < 1000; }
    function trainUntil(uint256 id, uint256 trk, uint32 seedBase, uint32 r0, uint32 cap) public returns (uint32 r) {
        r = r0; uint32 end = r0 + cap;
        while (r < end) { this.trainOn(id, trk, seedBase, r, 40, 0); r += 40; if (this.allFinish(id, trk)) break; }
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
            while (r < end) { this.trainOn(STAR, pool[(r / 40) % 6], walk, r, 40, 0); r += 40; if (_allPool(STAR)) { ok = true; break; } }
        }
    }
    /// Phase (a): promote star, raise crate-fire skill (mask 0x0F0) -> BASE (kind 3).
    function _raiseBase() internal {
        engine.promoteBrain(STAR, BASE, 909);
        uint256 r0 = _buildR0();
        uint256 g1a = _buildGate(6, 0x71);
        uint256 g1b = _buildGate(7, 0x7A);
        uint32 walk = 30_000; uint32 r;
        while (r < 160) { this.trainOn(BASE, r0, walk, r, 40, 0x0F0); r += 40; }
        while (r < 800) { this.trainOn(BASE, (r / 40) % 2 == 0 ? g1a : g1b, walk, r, 40, 0x0F0); r += 40; }
    }
    function _cloneBase(uint256 into, uint32 seed) internal {
        (, uint256[] memory words) = engine.getNNBrain(BASE);
        engine.setBrainKind(into, 3, seed);
        engine.setNNBrainWeights(into, words);
    }
    /// dm-train vs 5 PASSIVE spars in a 6-car channel (ARM D bootcamp, verbatim).
    function _dmTrainMulti(uint256 shooter, uint256[] memory spars, uint256 pen, uint32 n, uint32 seedBase, uint8 hp)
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
            cfg.decay = true; cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137; cfg.alphaPpm = 6_250;
            cfg.nnExtInputs = true; cfg.nnTrainMask = 0x0F0;
            cfg.maxTicks = TICKS2; cfg.dmHp = hp; cfg.hitReward = HIT_REWARD;
            engine.runRace(address(this), ids, pen, cfg);
        }
    }
    function _trainBootcamp(uint256 shooter, uint32 cloneSeed, uint8 trainHp) internal {
        _cloneBase(shooter, cloneSeed);
        uint256[] memory spars = new uint256[](5);
        for (uint256 k; k < 5; k++) { spars[k] = 64_100 + k; engine.promoteBrain(STAR, spars[k], uint32(7100 + k)); }
        this._dmTrainMulti(shooter, spars, _buildChannel(4, CH_H, 6), 800, 43_000, trainHp);
    }
    function _cloneK3(uint256 from, uint256 into, uint32 seed) internal {
        (, uint256[] memory ww) = engine.getNNBrain(from);
        engine.setBrainKind(into, 3, seed);
        engine.setNNBrainWeights(into, ww);
    }
    function _cloneK4(uint256 from, uint256 into, uint32 seed) internal {
        (, uint256[] memory ww) = engine.getNNBrain(from);
        engine.setBrainKind(into, 4, seed);
        engine.setNNBrainWeights(into, ww);
    }

    /// DODGE curriculum: promote the kind-3 bootcamp shooter to kind-4, then train
    /// ONLY the dodge column (mask 0x200) in a small box vs a shooting kind-3
    /// opponent (SH_D). Under mask 0x200 the kind-3 opponent's every step is a
    /// no-op (no bit-9 action) so it stays frozen and just SHOOTS, creating the
    /// threats the dodger learns against. hitPenalty arms the took-hit / dodged
    /// credit that makes dodge learnable.
    function _trainDodge(uint256 dodger, uint256 opp, uint256 box, uint32 n, uint32 seedBase, uint8 hp, bool noHist)
        external
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = dodger; ids[1] = opp;
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true; cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137; cfg.alphaPpm = 6_250;
            cfg.nnExtInputs = true; cfg.nnTrainMask = 0x0200;
            cfg.maxTicks = TICKS2; cfg.dmHp = hp;
            cfg.hitReward = HIT_REWARD; cfg.hitPenalty = HIT_PENALTY;
            cfg.dmStunNoHist = noHist;
            engine.runRace(address(this), ids, box, cfg);
        }
    }

    // ---- asymmetric propensity eval (fire preserved?) -------------------------
    struct DmStat { uint32 hits; uint32 ticks; uint32 fires; uint32 aligned; }
    function _dmEval(uint256 shooter, uint256 target, uint256 pen, uint8 dmHp, uint16 maxTicks, uint32 seedBase)
        external returns (DmStat memory st)
    {
        uint256[] memory ids = new uint256[](2); ids[0] = shooter; ids[1] = target;
        for (uint32 e; e < EVALS; e++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2); cfg.seed = seedBase + e * 7919;
            cfg.maxTicks = maxTicks; cfg.nnExtInputs = true; cfg.dmHp = dmHp;
            vm.recordLogs();
            engine.runRace(address(this), ids, pen, cfg);
            (uint16[] memory h, ,) = engine.getLastRaceDm(address(this));
            (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
            st.hits += h[0]; st.ticks += maxTicks;
            uint256 snaps = pbp.length / 6;
            for (uint256 t = 1; t < snaps; t++) {
                uint256 o0 = (t * 2) * 3; uint256 o1 = (t * 2 + 1) * 3;
                uint8 f0 = uint8(pbp[o0 + 2]);
                if (f0 >> 4 >= 4 && f0 >> 4 <= 7) st.fires++;
                bool bothAlive = (f0 & 1 == 0) && (uint8(pbp[o1 + 2]) & 1 == 0);
                if (bothAlive && uint8(pbp[o0 + 1]) == uint8(pbp[o1 + 1])) st.aligned++;
            }
        }
    }
    function _per100(DmStat memory st) internal pure returns (uint32) { return st.ticks == 0 ? 0 : st.hits * 100 / st.ticks; }

    // ---- SYMMETRIC / asymmetric duel eval with win split + dodge usage --------
    struct DuelStat {
        uint32 resolved; uint32 firstSum; uint32 firstMin; uint32 firstMax; uint32 doubleK;
        uint32 win0; uint32 win1; uint32 hits0; uint32 hits1;
        uint32 dodge0; uint32 dodge1; uint32 liveTicks; uint32 alignFlips;
    }
    function _dmDuel(uint256 a, uint256 b, uint256 box, uint8 dmHp, uint16 maxTicks, uint32 seedBase)
        external returns (DuelStat memory st)
    {
        delete duelFirsts;
        uint256[] memory ids = new uint256[](2); ids[0] = a; ids[1] = b;
        st.firstMin = type(uint32).max;
        for (uint32 e; e < EVALS; e++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2); cfg.seed = seedBase + e * 7919;
            cfg.maxTicks = maxTicks; cfg.nnExtInputs = true; cfg.dmHp = dmHp;
            vm.recordLogs();
            engine.runRace(address(this), ids, box, cfg);
            (uint16[] memory h, , uint16[] memory outTick) = engine.getLastRaceDm(address(this));
            (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
            st.hits0 += h[0]; st.hits1 += h[1];
            uint16 t0 = outTick[0]; uint16 t1 = outTick[1];
            if (t0 != 0 && t1 == 0) st.win1++;         // car0 died -> car1 wins
            else if (t1 != 0 && t0 == 0) st.win0++;    // car1 died -> car0 wins
            if (t0 != 0 || t1 != 0) {
                uint32 first;
                if (t0 == 0) first = t1; else if (t1 == 0) first = t0; else { first = t0 < t1 ? t0 : t1; st.doubleK++; }
                st.resolved++; st.firstSum += first;
                if (first < st.firstMin) st.firstMin = first;
                if (first > st.firstMax) st.firstMax = first;
                duelFirsts.push(uint16(first));
            }
            // dodge usage + maneuvering (alignment flips) from pbp
            uint256 snaps = pbp.length / 6;
            bool prevAligned; bool havePrev;
            for (uint256 t = 1; t < snaps; t++) {
                uint256 o0 = (t * 2) * 3; uint256 o1 = (t * 2 + 1) * 3;
                uint8 f0 = uint8(pbp[o0 + 2]); uint8 f1 = uint8(pbp[o1 + 2]);
                bool bothLive = (f0 & 1) == 0 && (f1 & 1) == 0;
                if (!bothLive) continue;
                st.liveTicks++;
                if (f0 >> 4 == 9) st.dodge0++;
                if (f1 >> 4 == 9) st.dodge1++;
                bool aligned = uint8(pbp[o0 + 1]) == uint8(pbp[o1 + 1]);
                if (havePrev && aligned != prevAligned) st.alignFlips++;
                prevAligned = aligned; havePrev = true;
            }
        }
        if (st.resolved == 0) st.firstMin = 0;
    }

    function _logDuel(string memory tag, uint8 hp, DuelStat memory st) internal view {
        uint32 avg = st.resolved == 0 ? 0 : st.firstSum / st.resolved;
        console2.log(string.concat(
            "  hp=", vm.toString(hp), " ", tag,
            " resolved=", vm.toString(st.resolved), "/", vm.toString(EVALS),
            " win0/1=", string.concat(vm.toString(st.win0), "/", vm.toString(st.win1)),
            " firstElim min/avg/max=", string.concat(vm.toString(st.firstMin), "/", vm.toString(avg), "/", vm.toString(st.firstMax)),
            " dbl=", vm.toString(st.doubleK),
            " dodge0/1=", string.concat(vm.toString(st.dodge0), "/", vm.toString(st.dodge1)),
            " liveTicks=", vm.toString(st.liveTicks),
            " alignFlips=", vm.toString(st.alignFlips),
            " hits0/1=", string.concat(vm.toString(st.hits0), "/", vm.toString(st.hits1))
        ));
    }

    // ==========================================================================
    // FAST correctness probe (no star raise): promote3to4 + forwardMLP10 must
    // preserve every kind-3 movement argmax exactly. Uses a random kind-3 brain
    // and compares the movement (cols 0-3) argmax of nnQRow9 vs nnQRow10 across
    // many hashes. Argmax is invariant to the (span-scoped) quantization step, so
    // if promote/forward are exact these must match on every state.
    // ==========================================================================
    function _argmax4(int8[9] memory q) internal pure returns (uint8 bi) {
        int8 b = q[0]; bi = 0;
        for (uint8 a = 1; a < 4; a++) if (q[a] > b) { b = q[a]; bi = a; }
    }
    function _argmax4b(int8[10] memory q) internal pure returns (uint8 bi) {
        int8 b = q[0]; bi = 0;
        for (uint8 a = 1; a < 4; a++) if (q[a] > b) { b = q[a]; bi = a; }
    }
    function test_kind4_promote_exact() public {
        // build a NON-trivial kind-3 brain (random init), snapshot its 9-wide rows,
        // promote to kind-4, and check movement argmax parity over many hashes.
        uint256 K3 = 77_001; uint256 K4 = 77_002;
        engine.setBrainKind(K3, 3, 0xC0FFEE);
        engine.promoteToDodge(K3, K4, 0xBEEF);
        uint256 mism;
        for (uint32 s; s < 400; s++) {
            uint32 hash = uint32(uint256(keccak256(abi.encodePacked("h", s))));
            int8[9] memory q9 = engine.nnQRow9(K3, hash);
            int8[10] memory q10 = engine.nnQRow10(K4, hash);
            // movement argmax is span-invariant, so it must match exactly if
            // promote3to4 + forwardMLP10 preserve the kind-3 movement policy.
            if (_argmax4(q9) != _argmax4b(q10)) mism++;
        }
        console2.log("kind4 promote movement argmax mismatches / 400", mism);
        assertEq(mism, 0, "promote3to4/forwardMLP10 not exact");
    }

    // ==========================================================================
    // M-DM6 — one long run: raise apparatus once, then arms 0/1/2.
    // ==========================================================================
    function test_dm6_all() public {
        bool starOk = _raiseStar();
        console2.log("SDM2 star raised", starOk);
        if (!starOk) { assertGt(uint256(1), 0, "apparatus"); return; }
        _raiseBase();
        _trainBootcamp(SH_D, 8104, 100);           // ARM D shooter (kind 3), verbatim
        _cloneK3(SH_D, DUEL, 8888);                // kind-3 mirror

        uint8[5] memory hps = [uint8(16), 32, 48, 64, 80];
        uint8 BOX = 7; uint8 GAP = 1;
        uint256 box = this._paintBox(BOX, GAP, 0);

        // ---- ARM 0: FAIRNESS alone (no dodge, kind-3 vs kind-3) ----
        console2.log("=== ARM 0: fairness fix, no dodge (kind-3 mirror), box int=7 ===");
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory s = this._dmDuel(SH_D, DUEL, box, hps[k], 100, 0xA000 + uint32(hps[k]));
            _logDuel("arm0", hps[k], s);
        }

        // ---- DODGE training: promote SH_D -> kind-4 DODGER, train dodge column ----
        // movement/fire preservation reference (before dodge training)
        uint32 preMini = this.meanX10(SH_D, mini);
        uint256 openPen = this._paintPen(0, 24);
        DmStat memory preFire = this._dmEval(SH_D, TARGET, openPen, 200, TICKS1, 0xF000);
        engine.promoteToDodge(SH_D, DODGER, 5501);
        // promote-exactness on the real shooter: untrained kind-4 must match kind-3
        uint32 promMini = this.meanX10(DODGER, mini);
        uint256 trainBox = this._paintBox(BOX, GAP, 0);
        this._trainDodge(DODGER, DUEL, trainBox, DODGE_BUDGET, 51_000, TRAIN_HP, false);
        _cloneK4(DODGER, DODGER2, 5502);           // dodge-trained mirror

        // preservation AFTER (kind-4 dodger on plain track + fire propensity)
        uint32 postMini = this.meanX10(DODGER, mini);
        DmStat memory postFire = this._dmEval(DODGER, TARGET, openPen, 200, TICKS1, 0xF000);
        console2.log(string.concat(
            "MOVE/FIRE preserve: mini SH_D/promoted/trained=",
            string.concat(vm.toString(preMini), "/", vm.toString(promMini), "/", vm.toString(postMini)),
            "  OPEN fire hits/100 pre/post=", vm.toString(_per100(preFire)), "/", vm.toString(_per100(postFire)),
            "  moveOK=", (postMini <= preMini * 11 / 10) ? "YES" : "NO"
        ));

        // ---- ARM 1: both dodge-trained kind-4 (break-even reward: stun penalized) ----
        console2.log("=== ARM 1: dodge-trained kind-4 mirror (stun back-pressed), box int=7 ===");
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory s = this._dmDuel(DODGER, DODGER2, box, hps[k], 100, 0xB000 + uint32(hps[k]));
            _logDuel("arm1", hps[k], s);
        }

        // ---- ARM 1b: dodge trained WITHOUT stun back-pressure (knife-edge) ----
        engine.promoteToDodge(SH_D, DODGER_B, 5601);
        this._trainDodge(DODGER_B, DUEL, trainBox, DODGE_BUDGET, 52_000, TRAIN_HP, true);
        _cloneK4(DODGER_B, DODGER_B2, 5602);
        console2.log("=== ARM 1b: dodge-trained kind-4 mirror (stun NOT back-pressed), box int=7 ===");
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory s = this._dmDuel(DODGER_B, DODGER_B2, box, hps[k], 100, 0xB800 + uint32(hps[k]));
            _logDuel("arm1b", hps[k], s);
        }

        // ---- ARM 2: dodge-trained (k4) vs dodge-naive (k3 SH_D) ----
        console2.log("=== ARM 2: dodge-trained k4 (car0) vs dodge-naive k3 (car1) ===");
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory s = this._dmDuel(DODGER, SH_D, box, hps[k], 100, 0xC000 + uint32(hps[k]));
            _logDuel("arm2", hps[k], s);
        }

        assertGt(uint256(1), 0, "apparatus");
    }
}
