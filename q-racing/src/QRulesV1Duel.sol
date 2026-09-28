// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {pseudoRandom, mixSeed, MAX_Q, MIN_Q} from "./QRaceBase.sol";

/// @title QRulesV1Duel — rules v1 collision duel (RPS / Lane Blotto), PURE
/// @notice The duel minigames (D3 single-throw RPS, D16 best-of-3, D17 Lane
///         Blotto) of rules version 1, moved VERBATIM from QRaceEngine and made
///         PURE for the rules-module design (research/rules-modules.md): the
///         rules module runs under STATICCALL, so a duel cannot write the duel
///         brains in place any more. Instead each side's whole duel brain rides
///         in a packed 7-word ENTRY (the module's per-race duel overlay, loaded
///         once per car from BrainStore.duelBrain); every read/learn below hits
///         the entry exactly where the old code hit rpsQ/blotQ storage, and the
///         engine commits the dirty rows + the win/loss/draw deltas afterwards
///         (BrainStore.commitDuels). Same reads, same writes, same order: when
///         both sides are the SAME car id the two sides share ONE entry, so
///         side B sees side A's learn exactly as it saw the storage write.
///
///         ENTRY layout (words): [0] car id, [1] dirty bits (0-3 RPS states,
///         8-16 Blotto states), [2] RPS brain (state s, throw k at bit
///         s*24+k*8), [3..5] Blotto brain (state s in word 3+s/3 at bit
///         (s%3)*64+k*8), [6] record deltas (wins | losses<<32 | draws<<64).
///
///         `opts` bit layout: bits 0-7 duelGame (1 = Lane Blotto, else RPS),
///         bit 8 bo3Duels, bits 16-23 forceA, 24-31 forceB (0 = none, else
///         action+1), bit 32/33 random A/B, 34/35 freeze A/B, 36/37 noLearn A/B,
///         bit 38/39 SCRIPTED A/B (a scripted car's per-ROUND authored choice:
///         15 nibbles of choice+1 at bits 96-155 (A) / 160-219 (B); it never
///         learns), plus the per-call context (see duel).
library QRulesV1Duel {
    /// RPS brain: state 0..2 = opponent's previous throw, 3 = no history;
    /// action 0 rock, 1 paper, 2 scissors.
    int256 internal constant RPS_ALPHA_PPM = 250_000;   // 0.25 — few samples, learn fast

    /// --- D17: Lane Blotto duel brain ----------------------------------
    /// 8 preset splits of 6 power across lanes L0/L1/L2, packed 3 nibbles
    /// per action (L0 | L1<<4 | L2<<8), action k at bit k*12:
    ///   0:(0,6,0) 1:(1,4,1) 2:(1,5,0) 3:(2,0,4)
    ///   4:(2,4,0) 5:(3,1,2) 6:(4,2,0) 7:(6,0,0)
    /// Menu found by exhaustive search over all C(28,8) split menus: max
    /// best-response edge vs uniform (+0.625/round) subject to NO action
    /// that never loses (the first hand menu had one — meta collapse) and
    /// >=2 dominated "trap" splits for random play to waste.
    /// State 0..7 = opponent's last split, 8 = first round of a duel.
    uint96 internal constant BLOT_SPLITS = 0x006024213042402051141060;

    /// One duel's mutable context. `ea`/`eb` are the two sides' entries
    /// (the SAME array when both sides are one car id).
    struct Duel {
        uint256[7] ea;
        uint256[7] eb;
        uint8 lastA;
        uint8 lastB;
        uint256 opts;
        uint256 rounds; // rounds played so far in this duel
    }

    /// Run one duel between side A (the lower car index) and side B. `opts`
    /// additionally carries the call context (kept in ONE word to keep the
    /// caller's stack shallow): bits 40-71 seed, 72-79 side A's duel memory
    /// (Car.rpsLastOpp), 80-87 side B's, bit 88 = both sides are the SAME car
    /// id (the entries alias). Returns res = aWins | newLastA<<8 | newLastB<<16
    /// and the updated entries (eb2 == ea2 when aliased).
    function duel(uint256[7] memory ea, uint256[7] memory eb, uint256 opts)
        external pure returns (uint256 res, uint256[7] memory ea2, uint256[7] memory eb2)
    {
        Duel memory d;
        d.ea = ea;
        d.eb = (opts >> 88) & 1 == 1 ? d.ea : eb; // alias: one car id, one brain
        d.lastA = uint8(opts >> 72);
        d.lastB = uint8(opts >> 80);
        d.opts = opts;
        bool aWins = rpsDuel(d, uint32(opts >> 40));
        res = (aWins ? 1 : 0) | (uint256(d.lastA) << 8) | (uint256(d.lastB) << 16) | (d.rounds << 24);
        return (res, d.ea, d.eb);
    }

    // --------------------------------------------------- packed row access
    // A duel-brain ROW is read as one packed word (RPS: 3 int8 lanes of 8
    // bits; Blotto: 8 int8 lanes) exactly where the old code read the int8[3]
    // / int8[8] storage slot; lane k is the old q[k].
    function _rpsRowW(uint256[7] memory e, uint8 state) internal pure returns (uint256) {
        unchecked { return (e[2] >> (uint256(state) * 24)) & 0xFFFFFF; }
    }
    function _blotRowW(uint256[7] memory e, uint8 state) internal pure returns (uint256) {
        unchecked { return (e[3 + state / 3] >> (uint256(state % 3) * 64)) & type(uint64).max; }
    }
    /// int8 lane k of a row word
    function _lane(uint256 row, uint256 k) internal pure returns (int256) {
        unchecked { return int256(int8(uint8(row >> (k * 8)))); }
    }
    /// argmax over `n` lanes with the old seeded tie-break: best = first max
    /// (strict >), ties = every lane equal to it in ascending order, a single
    /// tie returns best, else the pseudoRandom(seed + 2, #ties)-th tie.
    function _bestLane(uint256 row, uint256 n, uint32 seed) internal pure returns (uint8) {
        unchecked {
            uint256 best;
            for (uint256 i = 1; i < n; i++) if (_lane(row, i) > _lane(row, best)) best = i;
            int256 bv = _lane(row, best);
            uint256 cnt;
            for (uint256 i; i < n; i++) if (_lane(row, i) == bv) cnt++;
            if (cnt == 1) return uint8(best);
            uint256 r = pseudoRandom(seed + 2, uint32(cnt));
            for (uint256 i; i < n; i++) {
                if (_lane(row, i) != bv) continue;
                if (r == 0) return uint8(i);
                r--;
            }
            return 0; // unreachable
        }
    }
    /// the old rpsLearn/blotLearn TD rule on lane `action`, row word in/out
    function _learnLane(uint256 row, uint8 action, int256 reward) internal pure returns (uint256) {
        int256 old = _lane(row, action);
        int256 v = old + (RPS_ALPHA_PPM * (reward * 100 - old)) / 1e6;
        if (v > MAX_Q) v = MAX_Q;
        if (v < MIN_Q) v = MIN_Q;
        uint256 sh = uint256(action) * 8;
        return (row & ~(uint256(0xFF) << sh)) | (uint256(uint8(int8(v))) << sh);
    }
    /// record deltas: 0 wins, 1 losses, 2 draws (uint32 lanes)
    function _count(uint256[7] memory e, uint256 which) internal pure {
        unchecked { e[6] += uint256(1) << (32 * which); }
    }

    /// D17 knob readers (side 0 = A, 1 = B).
    function _force(Duel memory d, uint256 side) internal pure returns (uint8) {
        // SCRIPTED side (bit 38/39): this round's authored choice+1, a nibble
        // of the 15-round choice word at bit 96 (A) / 160 (B)
        if ((d.opts >> (38 + side)) & 1 == 1) return uint8((d.opts >> (96 + 64 * side + 4 * d.rounds)) & 0xF);
        return uint8(d.opts >> (16 + 8 * side));
    }
    function _knob(Duel memory d, uint256 k, uint256 side) internal pure returns (bool) {
        return (d.opts >> (32 + 2 * k + side)) & 1 == 1; // k: 0 random, 1 freeze, 2 noLearn
    }

    // ------------------------------------------------------------- collisions
    /// D17 harness-aware RPS throw for `side` in `state`: epsilon-greedy over
    /// its RPS brain (explore 20% of the time so a brain cannot get stuck
    /// always throwing rock), argmax with the pre-D17 seeded tie-break. On the
    /// race path every knob is zero and this is exactly the old rpsThrow.
    function _rpsPick(Duel memory d, uint256 side, uint8 state, uint32 seed) internal pure returns (uint8) {
        if (_force(d, side) != 0) return _force(d, side) - 1;
        if (_knob(d, 0, side)) return uint8(pseudoRandom(seed + 1, 3));
        uint256 row = _rpsRowW(side == 0 ? d.ea : d.eb, state);
        if (_knob(d, 1, side)) return _bestLane(row, 3, seed);
        if (pseudoRandom(seed, 100) < 20) return uint8(pseudoRandom(seed + 1, 3));
        return _bestLane(row, 3, seed);
    }

    /// D17: a side under any harness knob plays but does not learn
    function _learns(Duel memory d, uint256 side) internal pure returns (bool) {
        return _force(d, side) == 0 && !_knob(d, 0, side) && !_knob(d, 1, side) && !_knob(d, 2, side);
    }

    function rpsLearn(uint256[7] memory e, uint8 state, uint8 action, int256 reward) internal pure {
        unchecked {
            uint256 sh = uint256(state) * 24;
            uint256 row = _learnLane((e[2] >> sh) & 0xFFFFFF, action, reward);
            e[2] = (e[2] & ~(uint256(0xFFFFFF) << sh)) | (row << sh);
            e[1] |= uint256(1) << state;
        }
    }

    /// One RPS round: both throw, both learn, both remember the other's throw.
    /// Returns 1 if A took the round, 2 if B did, 0 on a draw.
    function rpsRound(Duel memory d, uint32 seed) internal pure returns (uint8 outcome) {
        uint8 ta = _rpsPick(d, 0, d.lastA, seed);
        uint8 tb = _rpsPick(d, 1, d.lastB, mixSeed(seed, 0x9e37));

        int256 ra; int256 rb;
        if (ta == tb) { ra = 0; rb = 0; _count(d.ea, 2); _count(d.eb, 2); }
        else if ((ta + 3 - tb) % 3 == 1) { ra = 1; rb = -1; outcome = 1; _count(d.ea, 0); _count(d.eb, 1); }
        else { ra = -1; rb = 1; outcome = 2; _count(d.eb, 0); _count(d.ea, 1); }

        if (_learns(d, 0)) rpsLearn(d.ea, d.lastA, ta, ra);
        if (_learns(d, 1)) rpsLearn(d.eb, d.lastB, tb, rb);
        // each remembers what the other just threw
        d.lastA = tb;
        d.lastB = ta;
        d.rounds++;
    }

    // --------------------------------------------------- D17: Lane Blotto
    /// points action `a` puts on lane `l` (0..2)
    function blotLane(uint8 a, uint8 l) internal pure returns (uint8) {
        return uint8((BLOT_SPLITS >> (uint256(a) * 12 + uint256(l) * 4)) & 0xF);
    }

    /// harness-aware split pick: 15% explore (sim-tuned; 20% overpays the
    /// explore tax with 8 actions), else argmax with seeded tie-break
    function _blotPick(Duel memory d, uint256 side, uint8 state, uint32 seed) internal pure returns (uint8) {
        if (_force(d, side) != 0) return _force(d, side) - 1;
        if (_knob(d, 0, side)) return uint8(pseudoRandom(seed + 1, 8));
        uint256 row = _blotRowW(side == 0 ? d.ea : d.eb, state);
        if (_knob(d, 1, side)) return _bestLane(row, 8, seed);
        if (pseudoRandom(seed, 100) < 15) return uint8(pseudoRandom(seed + 1, 8));
        return _bestLane(row, 8, seed);
    }

    /// same TD rule as rpsLearn, on the 8-wide Blotto row
    function blotLearn(uint256[7] memory e, uint8 state, uint8 action, int256 reward) internal pure {
        unchecked {
            uint256 wi = 3 + state / 3;
            uint256 sh = uint256(state % 3) * 64;
            uint256 row = _learnLane((e[wi] >> sh) & type(uint64).max, action, reward);
            e[wi] = (e[wi] & ~(uint256(type(uint64).max) << sh)) | (row << sh);
            e[1] |= uint256(1) << (8 + state);
        }
    }

    /// One Blotto round: both split, strictly-more points takes a lane, more
    /// lanes taken wins. 1 = A took the round, 2 = B, 0 = drawn round.
    /// Counters and duel memories mirror rpsRound (the duel record is shared).
    function blotRound(Duel memory d, uint32 seed) internal pure returns (uint8 outcome) {
        uint8 ta = _blotPick(d, 0, d.lastA, seed);
        uint8 tb = _blotPick(d, 1, d.lastB, mixSeed(seed, 0x9e37));

        uint8 wa; uint8 wb;
        for (uint8 l; l < 3; l++) {
            uint8 la = blotLane(ta, l);
            uint8 lb = blotLane(tb, l);
            if (la > lb) wa++;
            else if (lb > la) wb++;
        }
        int256 ra;
        if (wa > wb) { ra = 1; outcome = 1; _count(d.ea, 0); _count(d.eb, 1); }
        else if (wb > wa) { ra = -1; outcome = 2; _count(d.eb, 0); _count(d.ea, 1); }
        else { _count(d.ea, 2); _count(d.eb, 2); }

        if (_learns(d, 0)) blotLearn(d.ea, d.lastA, ta, ra);
        if (_learns(d, 1)) blotLearn(d.eb, d.lastB, tb, -ra);
        d.lastA = tb;
        d.lastB = ta;
        d.rounds++;
    }

    /// Lane Blotto duel: first to 3 decisive rounds, drawn rounds re-throw,
    /// 15-round cap then seeded coin. Owner raised the cap from 12 on
    /// 2026-08-30: at 12, ~30% of converged-vs-converged duels hit the cap
    /// coin (far less for mixed-experience pairs); 15 halves that per sim at
    /// ~3 extra rounds' worst-case gas. Beyond 15 is diminishing returns —
    /// surviving duels are genuinely dead even, which is what the coin is for.
    function blotDuel(Duel memory d, uint32 seed) internal pure returns (bool aWins) {
        uint8 wa; uint8 wb;
        for (uint8 rnd; rnd < 15 && wa < 3 && wb < 3; rnd++) {
            uint8 o = blotRound(d, mixSeed(seed, uint32(rnd) * 0x51ed + 1));
            if (o == 1) wa++;
            else if (o == 2) wb++;
        }
        return wa == wb ? pseudoRandom(seed, 2) == 0 : wa > wb;
    }

    /// A duel both cars can actually get better at. Returns true if A wins.
    /// Legacy: one round, a drawn throw settles the duel by seeded coin.
    /// D16 (bo3Duels): first to 2 decisive rounds, draws re-throw.
    /// D17 (duelGame=1): Lane Blotto, first to 3 decisive rounds.
    function rpsDuel(Duel memory d, uint32 seed) internal pure returns (bool aWins) {
        if (uint8(d.opts) == 1) return blotDuel(d, seed);
        if ((d.opts >> 8) & 1 == 0) {
            uint8 o = rpsRound(d, seed);
            return o == 0 ? pseudoRandom(seed, 2) == 0 : o == 1;
        }
        uint8 wa; uint8 wb;
        for (uint8 rnd; rnd < 7 && wa < 2 && wb < 2; rnd++) {
            uint8 o = rpsRound(d, mixSeed(seed, uint32(rnd) * 0x51ed + 1));
            if (o == 1) wa++;
            else if (o == 2) wb++;
        }
        return wa == wb ? pseudoRandom(seed, 2) == 0 : wa > wb;
    }
}
