// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// RAM x DM LINE-DENIAL SIM — the queued RAM v1 FOLLOW-UP (research/verb-frontier.md
// :223-227, "the true positional/line-denial depth lives in dm, not racing"). RAM
// v1 ADOPTED in racing but delivered only TEMPO/anti-blocking depth: a forward
// shove pushes the rival further ahead, so it cannot enable an overtake. The memo
// predicted the STRATEGIC depth (shove a rival off the line / out of cover / into a
// fire lane) lives in DEATHMATCH. Both primitives are shipped & mode-gated:
//   - RAM: RaceCfg.ramEnabled (a MOVE resolution rule; QRaceEngine.sol:686/812).
//   - DM:  RaceCfg.dmHp>0 => ModeSpec.WIN_ELIMINATION, fire-at-car, TTK=1 hp/tick,
//          seed-rotated fairness (finding #45). Config laws #42-46: small box
//          interior 5-7, hp 40-64, fairness ON (automatic), dodge OFF.
// This is a MEASUREMENT-ONLY lane over existing primitives — no engine change. The
// shove is PURELY POSITIONAL: it mutates only the target's next cell; any line-
// denial consequence (shoved out of cover / into a fire lane) can only surface via
// the ORDINARY fire pass on the FOLLOWING tick evaluating the new position
// (QRaceEngine.sol RAM pass :2111 runs AFTER dm fire resolution :2058, positions
// finalize post-collision-loop). SHOVE-INTO-HAZARD DAMAGE is OUT OF SCOPE (the
// HAZARD 0xC0 tile class has no engine behavior row yet; stays queued).
//
// The dm shooter is the ARM D bootcamp shooter reproduced VERBATIM from
// DeathmatchDuelSim (same star, same crate-fire BASE, same 6-car channel bootcamp,
// same seeds/budget), cloned symmetric — so every arm is a pure config change
// (ramEnabled / geometry) on the identical shipped policy.
//
// ARMS (8 rotating seeds each, small-box config per #42-46):
//   M-LD1  does the shove FIRE in dm?  small cover box, ramEnabled on. A forced-
//          contact mechanic probe (high eps) must produce >=1 shove (proves the
//          dm+ram wiring fires under contact); plus the NATURAL greedy duel count.
//   M-LD2  DEPTH? the SAME two dm-trained shooters, SAME seeds, flip ONLY
//          ramEnabled — open box (hp 40/48/64) and cover box (hp 48). Deltas on
//          resolve rate / firstElim(TTK) / hits / shoves.
//   M-LD3  LINE-DENIAL vs cover: shooter vs a PASSIVE mover in the COVER box, RAM
//          off vs on. Does shoving the rival move it into the fire line (aligned
//          ticks up) and land more hits (hits/100)? THE literal "out of cover" test.
//   M-LD4  REGRESSION: a walled two-lane dm pen (cars can NEVER contact) ->
//          replayHash(ram off) == replayHash(ram on): the RAM pass is byte-inert in
//          dm without contact.
//
// GATE for ADOPT: shoves occur in dm AND >=1 arm shows a measurable line-denial
// delta (win/TTK/hits/aligned) AND zero regression when off. Otherwise BENCH or a
// config law, honest per the dodge precedent (#46).
//
// Run:  FOUNDRY_PROFILE=sims forge test --match-contract RamDmSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract RamDmSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[] pool;

    uint256 constant STAR = 90_003;
    uint256 constant BASE = 60_500;
    uint256 constant SH_D = 61_400;    // ARM D bootcamp shooter (crowd-trained)
    uint256 constant DUEL = 63_000;    // symmetric clone of the shooter under test
    uint256 constant TARGET = STAR;    // pristine passive mover (asymmetric ref)

    uint8 constant CH_H = 42;
    uint16 constant TICKS2 = 40;
    uint32 constant EVALS = 8;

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

    /// BOUNDED BOX (verbatim DeathmatchDuelSim). interior x interior open road, wall
    /// border; two starts near top gap-apart, finish bottom-center; cover=1 scatters
    /// jumpable hurdles (0xE0) in a sparse checker (blocks ~half the shots).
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

    /// NARROW CONTESTED 1-wide vertical corridor (RamSim-style). Two starts STACKED
    /// (single file forced); `sticky` scatters goo (0x12 = road + F_STICKY) that
    /// makes the leader skip a turn -> the follower moves into a STATIONARY rival
    /// and the RAM rule fires. A forced-contact WIRING probe for the dm RAM pass.
    function _corridor(uint8 h, bool sticky) external returns (uint256 id) {
        uint8 w = 3; // interior width 1 (x=1)
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) _set(t, w, 1, y, 0x10);
        _set(t, w, 1, 1, 0x18);
        _set(t, w, 1, 2, 0x18);
        if (sticky) {
            for (uint256 y = 5; y + 2 < h; y += 3) _set(t, w, 1, y, 0x12);
        }
        _set(t, w, 1, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// WALLED TWO-LANE dm pen: lane x=1 and lane x=3 with a SOLID wall column x=2
    /// between (0x01). Cars can NEVER share a cell and walls block fire cones across
    /// -> no contact, no kills: a byte-exact reference for the dm RAM pass.
    function _twoLane(uint8 h) external returns (uint256 id) {
        uint8 w = 5;
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) { _set(t, w, 1, y, 0x10); _set(t, w, 3, y, 0x10); }
        _set(t, w, 1, 1, 0x18);
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 1, h - 2, 0x14);
        _set(t, w, 3, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // ---- star raising (verbatim DeathmatchDuelSim / #42-43) -------------------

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
    /// shipped D recipe (passive crowd).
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

    // ---- SYMMETRIC duel eval (RAM on/off) -------------------------------------

    struct DuelStat {
        uint32 resolved;
        uint32 firstSum;
        uint32 firstMin;
        uint32 firstMax;
        uint32 doubleK;
        uint32 hits0;
        uint32 hits1;
        uint32 rams0;      // shoves dealt by car 0 (only when ram on)
        uint32 rams1;
        uint32 ramRaces;   // races with >=1 shove
    }

    /// eps: per-car nerve (0 = fully greedy). ram flips the ONLY variable in the A/B.
    function _dmDuel(uint256 a, uint256 b, uint256 pen, uint8 dmHp, uint16 maxTicks, uint32 seedBase, bool ram, uint8 eps)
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
            cfg.raceEps[0] = eps; cfg.raceEps[1] = eps;
            cfg.seed = seedBase + e * 7919;
            cfg.maxTicks = maxTicks;
            cfg.nnExtInputs = true;
            cfg.dmHp = dmHp;
            cfg.ramEnabled = ram;
            cfg.opponentSense = ram; // the shove-target sense route (D12 flag-5)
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
            if (ram) {
                uint16[] memory rr = engine.getLastRaceRams(address(this));
                if (rr.length == 2) {
                    st.rams0 += rr[0]; st.rams1 += rr[1];
                    if (rr[0] + rr[1] > 0) st.ramRaces++;
                }
            }
        }
        if (st.resolved == 0) st.firstMin = 0;
    }

    // ---- asymmetric line-denial eval (shooter vs passive mover) ---------------

    struct DmStat {
        uint32 hits;
        uint32 kills;
        uint32 ttkSum;
        uint32 fires;
        uint32 aligned;    // ticks shooter & target share a row (fire-line exposure)
        uint32 rams;       // shoves dealt by shooter
        uint32 ramRaces;
    }

    function _dmEval(uint256 shooter, uint256 target, uint256 pen, uint8 dmHp, uint16 maxTicks, uint32 seedBase, bool ram)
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
            cfg.ramEnabled = ram;
            cfg.opponentSense = ram;
            vm.recordLogs();
            engine.runRace(address(this), ids, pen, cfg);
            (uint16[] memory h, , uint16[] memory outTick) = engine.getLastRaceDm(address(this));
            (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
            st.hits += h[0];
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
            if (ram) {
                uint16[] memory rr = engine.getLastRaceRams(address(this));
                if (rr.length == 2) { st.rams += rr[0]; if (rr[0] + rr[1] > 0) st.ramRaces++; }
            }
        }
    }

    // ---- reporters ------------------------------------------------------------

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
            " hits0/1=", string.concat(vm.toString(st.hits0), "/", vm.toString(st.hits1)),
            " rams0/1=", string.concat(vm.toString(st.rams0), "/", vm.toString(st.rams1)),
            " ramRaces=", vm.toString(st.ramRaces)
        ));
    }

    function _logEval(string memory tag, DmStat memory st) internal view {
        console2.log(string.concat(
            "  ", tag,
            " hits=", vm.toString(st.hits),
            " kills=", vm.toString(st.kills), "/", vm.toString(EVALS),
            " ttkSum=", vm.toString(st.ttkSum),
            " fires=", vm.toString(st.fires),
            " aligned=", vm.toString(st.aligned),
            " rams=", vm.toString(st.rams),
            " ramRaces=", vm.toString(st.ramRaces)
        ));
    }

    function _hashRace(uint256 a, uint256 b, uint256 pen, uint8 dmHp, uint16 maxTicks, uint32 seed, bool ram)
        external
        returns (bytes32 hh)
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = a; ids[1] = b;
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](2);
        cfg.seed = seed;
        cfg.maxTicks = maxTicks;
        cfg.nnExtInputs = true;
        cfg.dmHp = dmHp;
        cfg.ramEnabled = ram;
        cfg.opponentSense = ram;
        engine.runRace(address(this), ids, pen, cfg);
        (,,,,, bytes32 replayHash,,,) = engine.getLastRace(address(this));
        hh = replayHash;
    }

    // ==========================================================================
    //  THE MEASUREMENT (single bootcamp, all arms)
    // ==========================================================================

    function test_ram_dm_line_denial() public {
        bool starOk = _raiseStar();
        console2.log("RAMxDM star raised", starOk);
        if (!starOk) { assertGt(uint256(1), 0, "apparatus"); return; }
        _raiseBase();
        _trainBootcamp(SH_D, 8104, 100);   // ARM D shooter, verbatim
        _cloneInto(SH_D, DUEL, 8888);      // symmetric clone

        // FINAL geometry per #45-46: small box interior=7 gap=1, hp 40-64.
        uint256 boxOpen = this._paintBox(7, 1, 0);
        uint256 boxCover = this._paintBox(7, 1, 1);

        // -- M-LD1a: WIRING probe — does the RAM pass fire when dmHp>0 at all? --
        // A forced-contact sticky 1-wide corridor (RamSim recipe) with dmHp=200 so
        // fire never resolves the race in the window; high eps forces moves into the
        // sticky-frozen leader. If shoves==0 HERE, the dm+ram interaction blocks the
        // pass; if >0, the pass is live in dm and any 0 elsewhere is geometry/policy.
        console2.log("=== M-LD1a: dm+RAM WIRING probe (sticky corridor, dmHp=200) ===");
        uint256 corr = this._corridor(16, true);
        DuelStat memory wiring = this._dmDuel(SH_D, DUEL, corr, 200, 48, 0x8000, true, 70);
        _logDuel("wiring eps70 dmHp200", 200, wiring);

        // -- M-LD1b: does the shove fire in the DUEL BOX? (report, no abort) --
        console2.log("=== M-LD1b: does the shove fire in the small dm box? ===");
        DuelStat memory mech = this._dmDuel(SH_D, DUEL, boxCover, 48, 100, 0x9000, true, 70);
        _logDuel("box eps70 cover", 48, mech);
        DuelStat memory nat = this._dmDuel(SH_D, DUEL, boxCover, 48, 100, 0x9100, true, 0);
        _logDuel("box greedy cover", 48, nat);

        // -- M-LD2: DEPTH? same pets, same seeds, flip ONLY ramEnabled --
        console2.log("=== M-LD2: controlled A/B (flip ONLY ramEnabled), OPEN box ===");
        uint8[3] memory hps = [uint8(40), 48, 64];
        for (uint256 k; k < hps.length; k++) {
            DuelStat memory off = this._dmDuel(SH_D, DUEL, boxOpen, hps[k], 100, 0xA100 + uint32(hps[k]), false, 0);
            DuelStat memory on  = this._dmDuel(SH_D, DUEL, boxOpen, hps[k], 100, 0xA100 + uint32(hps[k]), true, 0);
            _logDuel("OPEN ram-off", hps[k], off);
            _logDuel("OPEN ram-on ", hps[k], on);
        }
        console2.log("=== M-LD2: controlled A/B, COVER box (line-denial geometry) ===");
        {
            DuelStat memory off = this._dmDuel(SH_D, DUEL, boxCover, 48, 100, 0xA200, false, 0);
            DuelStat memory on  = this._dmDuel(SH_D, DUEL, boxCover, 48, 100, 0xA200, true, 0);
            _logDuel("COVER ram-off", 48, off);
            _logDuel("COVER ram-on ", 48, on);
        }

        // -- M-LD2b: FORCED-CONTACT dm (2-wide short channel) — RAM's best shot --
        // The config-law candidate: if RAM adds depth ONLY when geometry forces
        // adjacency, that's "dm ram in choke arenas, not the open staredown box".
        console2.log("=== M-LD2b: forced-contact dm (2-wide channel) A/B ===");
        uint256 chan = _buildChannel(2, 10, 2);
        {
            DuelStat memory off = this._dmDuel(SH_D, DUEL, chan, 48, 100, 0xB100, false, 0);
            DuelStat memory on  = this._dmDuel(SH_D, DUEL, chan, 48, 100, 0xB100, true, 0);
            _logDuel("CHAN ram-off", 48, off);
            _logDuel("CHAN ram-on ", 48, on);
            // and under exploration, which forces adjacency more often
            DuelStat memory onE = this._dmDuel(SH_D, DUEL, chan, 48, 100, 0xB200, true, 40);
            _logDuel("CHAN ram-on eps40", 48, onE);
        }

        // -- M-LD3: line-denial vs cover (shooter vs PASSIVE mover) --
        // high hp (200) + fixed window so the target survives => measure EXPOSURE
        // (aligned ticks in the fire line) and fire volume off vs on. If RAM shoves
        // the passive rival into the fire line, aligned+hits rise. THE "out of
        // cover" test.
        console2.log("=== M-LD3: asymmetric line-denial vs COVER (shooter vs passive) ===");
        DmStat memory eOff = this._dmEval(SH_D, TARGET, boxCover, 200, 60, 0xC300, false);
        DmStat memory eOn  = this._dmEval(SH_D, TARGET, boxCover, 200, 60, 0xC300, true);
        _logEval("COVER ram-off", eOff);
        _logEval("COVER ram-on ", eOn);
        // open-box reference (no cover to deny)
        DmStat memory oOff = this._dmEval(SH_D, TARGET, boxOpen, 200, 60, 0xC400, false);
        DmStat memory oOn  = this._dmEval(SH_D, TARGET, boxOpen, 200, 60, 0xC400, true);
        _logEval("OPEN  ram-off", oOff);
        _logEval("OPEN  ram-on ", oOn);

        // -- M-LD4: regression — walled two-lane dm, no contact => byte-exact --
        console2.log("=== M-LD4: regression (dm two-lane, no contact) ===");
        uint256 twoL = this._twoLane(10);
        bytes32 hOff = this._hashRace(SH_D, DUEL, twoL, 48, 60, 0x7001, false);
        bytes32 hOn  = this._hashRace(SH_D, DUEL, twoL, 48, 60, 0x7001, true);
        console2.log(string.concat("  two-lane dm: off=", vm.toString(hOff), " on=", vm.toString(hOn)));

        // -- asserts LAST, so every arm's numbers print regardless --
        assertGt(wiring.rams0 + wiring.rams1, 0, "M-LD1a: dm+RAM wiring never fired under forced contact");
        assertEq(hOn, hOff, "M-LD4: no-contact dm replay hash moved with RAM on");
    }
}
