// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// NEURAL BRAIN KERNELS (v1) — shared by QRaceEngine (production brains) and
/// research harnesses. The Stage-0 spike (QBrainNet.sol) is a FROZEN
/// measurement artifact at the old 28-column layout; this library is the
/// production version and the only one the engine links.
///
/// INPUT LAYOUT v2 (N_IN = 56 columns) — the sensor ABI. The kernels are
/// column-modular: the encoder hands them a LIST OF ACTIVE COLUMNS and each
/// active column contributes its weight row. New senses (and realm world
/// channels) plug in by activating more columns — kernels never change.
///
///   cols  0..27  canonical flags: dir*7 + flag one-hot, dirs U D L R
///                (dirDelta order), flags Wall=0 Sticky=1 Boost=2 Finish=3
///                Normal=4 Opponent=5 Paint=6. Decoded from the engine's
///                4-nibble state hash; exactly 4 active. ACTIVE IN v1.
///   cols 28..35  world channels: dir*2 + k, k in {0,1}. Realm-owned
///                (on-chain realms feed them from the track extension
///                plane). INACTIVE until the realms task defines encoding.
///   cols 36..51  Tier A tile speed: dir*4 + bucket({1},{2},{3},{>=4}) of the
///                raw tile speed nibble per direction. INACTIVE until Tier A.
///   cols 52..55  Tier A own speed: same 4 buckets. INACTIVE until Tier A.
///   cols 56..71  Tier C opponent speed: dir*4 + bucket of the sensed
///                opponent's speed (only meaningful when that dir's flag is
///                Opponent=5). INACTIVE until the Tier C experiment.
///                Shared by construction-exclusive senses (see activeFromHash):
///                col 56 DODGE-THREAT (kind-4 dm), col 57 HOLD (carry holding
///                bit), cols 59/63/67/71 WORK ahead U/D/L/R (route flag 7).
///
/// BRAIN KINDS:
///   1 = linear head:  Q(s,a) = b[a] + sum_active W[c][a]   (292 params,  10 words)
///   2 = MLP:          72 -> 16 hidden (ReLU) -> 4          (1236 params, 39 words)
///   3 = MLP (OUT=9):  72 -> 16 hidden (ReLU) -> 9          (1321 params, 83 words)
///                     COMPOSITE verbs: movement 0..3, move-and-FIRE 4..7 (cone
///                     auto-aim on the pre-move heading, THEN move a-4), JUMP 8
///                     (hurdle hop along heading); the P3 skill-stacking
///                     substrate (research/p3-staging.md S2). W1 identical to
///                     kind 2 so kind-2 brains PROMOTE losslessly.
///
/// ARITHMETIC: weights int8 [-128,127] packed 32/word; activations int256 in
/// memory. Q lives in "q units" = engine reward units * QSCALE; QSCALE keeps
/// integer layer-1 gradient steps >= 1 (Stage-0 measured stall below reward
/// magnitude ~1000 at alpha 0.1). Action selection sees qUnits/QSCALE clamped
/// to the engine's int8 Q-row convention. TD(0) mirrors applyQUpdates
/// semantics (alphaPpm, GAMMA_PPM), updates clamped to the int8 envelope.
library QBrainLib {
    uint256 internal constant N_IN = 72;
    uint256 internal constant HID = 16;
    uint256 internal constant OUT = 4;

    // column-group bases (the sensor ABI — research/sensor-abi-v1.md)
    uint256 internal constant COL_FLAGS = 0; // 28: dir*7 + flag
    uint256 internal constant COL_WORLD = 28; // 8: dir*2 + k (realm channels)

    // S2.2/S2.3 (2026-09-05): on CANONICAL tracks the engine feeds kind-3 verb
    // senses into world-channel columns 28-32 — cone-crate target range 1/2/3
    // in 28-30 and the hurdle-ahead senses in 31 (range 1 = the jump-legality
    // intermediate) and 32 (range 2, approach) — see QRaceEngine.nnObserve;
    // realms keep owning 28-35 via the ext plane. These are the ONLY W1 rows
    // that train under a nonzero nnTrainMask (see trainStepMLP9).
    uint256 internal constant W1_VERB_LO = 28;
    uint256 internal constant W1_VERB_HI = 32;
    uint256 internal constant COL_TILESPD = 36; // 16: dir*4 + speed bucket
    uint256 internal constant COL_OWNSPD = 52; // 4: own speed bucket
    uint256 internal constant COL_OPPSPD = 56; // 16: dir*4 + opponent speed bucket

    // linear layout: W[col c][action a] -> c*4 + a, then b[a] at OFF_LB + a.
    uint256 internal constant LIN_PARAMS = 292; // 72*4 + 4
    uint256 internal constant LIN_WORDS = 10;
    uint256 internal constant OFF_LB = 288;

    // mlp layout: W1[col c][hidden j] -> c*16 + j; b1; W2[j][a] -> j*4 + a; b2.
    // MLP params are Q8.8 FIXED POINT (int16 = int8-equivalent x SUB): same
    // representational envelope as int8 (so no QSCALE-64-style saturation),
    // but updates accumulate at 1/256 resolution — finding #10's verdict was
    // that int8 step-flooring starves credit assignment on long corridors;
    // this drops the learnable-differential floor 256x. Packed 16 per word.
    uint256 internal constant MLP_PARAMS = 1236; // 72*16 + 16 + 16*4 + 4
    uint256 internal constant MLP_WORDS = 78; // ceil(1236/16), int16 lanes
    uint256 internal constant OFF_B1 = 1152;
    uint256 internal constant OFF_W2 = 1168;
    uint256 internal constant OFF_B2 = 1232;
    int256 internal constant SUB = 256; // Q8.8 sub-resolution factor

    // kind-3 MLP layout (OUT=9 COMPOSITE verbs, owner 2026-09-04: exclusive
    // verbs can't make a shooter — fire must be CONCURRENT with movement). W1
    // IDENTICAL to kind 2 (72x16=1152), b1 16, W2 16x9=144, b2 9 -> 1321 params,
    // 83 int16 words. Action columns: 0..3 movement d (as kind 2); 4..7
    // move-and-FIRE (cone auto-aim on the pre-move heading, THEN move d = a-4);
    // 8 = JUMP over a hurdle along heading (research/p3-staging.md S2, owner
    // rulings 2026-09-05). Same Q8.8 math and lane packing
    // as kind 2; only OUT widens. W2[j][a] -> OFF9_W2 + j*OUT9 + a (row-major).
    uint256 internal constant OUT9 = 9;
    uint256 internal constant MLP9_PARAMS = 1321; // 72*16 + 16 + 16*9 + 9
    uint256 internal constant MLP9_WORDS = 83; // ceil(1321/16), int16 lanes
    uint256 internal constant OFF9_B1 = 1152;
    uint256 internal constant OFF9_W2 = 1168;
    uint256 internal constant OFF9_B2 = 1312;

    // kind-4 MLP layout (OUT=10 COMPOSITE verbs — kind 3 + DODGE at column 9;
    // S-DM2, research/deathmatch.md finding #45 WARRANTED). KIND DECISION
    // (2026-09-05): a NEW kind, not a widened kind 3. Widening OUT9 9->10 would
    // change MLP9_PARAMS (1321->1338), MLP9_WORDS (83->84) AND the W2 row-major
    // stride (j*OUT9), so every already-stored 83-word kind-3 brain would fail
    // load()'s `require(w.length == nWords)` and its packed bytes would decode
    // under the wrong stride — NOT byte-exact. Kind 4 leaves every kind-3 brain
    // (kind field = 3, 83 words) loadable and byte-identical; promote3to4 grows a
    // certified shooter into a dodge-capable bud (zero-init column 9). Action
    // columns: 0..3 movement, 4..7 move-and-FIRE, 8 JUMP (all as kind 3), 9 DODGE
    // (negate incoming hits this tick, 1-tick stun next tick; see QRaceEngine).
    // Same Q8.8 math + lane packing as kinds 2/3; only OUT widens 9->10.
    uint256 internal constant OUT10 = 10;
    uint256 internal constant MLP10_PARAMS = 1338; // 72*16 + 16 + 16*10 + 10
    uint256 internal constant MLP10_WORDS = 84; // ceil(1338/16), int16 lanes
    uint256 internal constant OFF10_B1 = 1152;
    uint256 internal constant OFF10_W2 = 1168;
    uint256 internal constant OFF10_B2 = 1328;
    // The DODGE-THREAT sense (S-DM2): one reserved Tier-C column (verb-frontier
    // "inbound-shot"). Col 56 (COL_OPPSPD+0) carries "an enemy car has YOU in its
    // cone this tick"; it is activated only for kind-4 cars in dmMode and only
    // when opponent-speed sensing (tierC) is OFF (dodge duels run opponentSense
    // off), so it never collides with the opponent-speed decode of cols 56-71.
    // Carried by ext bit 28 (EXT_DMTHREAT) so activeFrom emits col 56.
    uint256 internal constant W1_DODGE_COL = 56;
    uint32 internal constant EXT_DMTHREAT = uint32(1) << 28;
    // WORK / HOLD senses (see activeFromHash). FLAG_WORK is the route-nibble
    // value the plot / carry "work ahead" sense writes (QRulesV1.raceStateHash);
    // COL_WORK + d*4 is its per-direction column (the flag-5-only Tier-C
    // bucket-3 slot of the same direction); HOLD_BIT is QRulesV1.CARRY_HOLD_BIT.
    uint256 internal constant FLAG_WORK = 7;
    uint256 internal constant COL_WORK = 59;
    uint256 internal constant W1_HOLD_COL = 57;
    uint32 internal constant HOLD_BIT = uint32(1) << 16;

    int256 internal constant GAMMA_PPM = 900_000; // matches QRaceEngine
    /// Max per-param move per TD step. Must be SMALL relative to the int8
    /// range: the reverse pass applies ~100 correlated sequential updates per
    /// training race to SHARED weights (unlike tabular's independent cells),
    /// and at clamp 32 each race could drag any weight across a quarter of
    /// its range — measured outcome was trajectory-dominance collapse to a
    /// constant action (NNParitySim b560, 2026-09-03). At 4, a 560-race
    /// budget still allows ~50 full range traversals, but no single episode
    /// can overwrite the policy.
    int256 internal constant STEP_CLAMP = 4;
    /// Q-units per engine reward unit, PER KIND. The MLP needs the x16 blowup
    /// so layer-1 gradient steps (attenuated by w2 >> 7) stay >= 1 integer
    /// (Stage-0 stall finding); its W2.h term keeps the representable range
    /// at ~±640 reward units despite the scale. The linear head has unit
    /// gradients (no stall) and only 5 clamped int8 terms of range (±635
    /// q-units) — scaling it x16 crushed that to ±40 reward units and every
    /// seed saturated into a random walk (measured: 4/4 duds, NNParitySim
    /// 2026-09-03). Linear therefore trains in RAW reward units.
    int256 internal constant QSCALE_LIN = 1;
    int256 internal constant QSCALE_MLP = 16;

    function qscaleOf(uint8 kind) internal pure returns (int256) {
        return kind == 1 ? QSCALE_LIN : QSCALE_MLP;
    }

    // ------------------------------------------------------------------
    // weight I/O
    // ------------------------------------------------------------------

    function paramsOf(uint8 kind) internal pure returns (uint256 nParams, uint256 nWords) {
        if (kind == 1) return (LIN_PARAMS, LIN_WORDS);
        if (kind == 2) return (MLP_PARAMS, MLP_WORDS);
        if (kind == 3) return (MLP9_PARAMS, MLP9_WORDS);
        if (kind == 4) return (MLP10_PARAMS, MLP10_WORDS);
        revert("kind");
    }

    /// (Re)initialize a packed brain with small random weights in [-8,7]
    /// (int8-equivalent units; MLP stores them x SUB in int16 lanes).
    function initModel(uint256[] storage w, uint8 kind, uint32 seed) internal {
        (, uint256 nWords) = paramsOf(kind);
        while (w.length > nWords) w.pop();
        while (w.length < nWords) w.push(0);
        unchecked {
            for (uint256 i; i < nWords; ++i) {
                uint256 r = uint256(keccak256(abi.encodePacked(seed, kind, i)));
                uint256 word;
                if (kind == 1) {
                    for (uint256 k; k < 32; ++k) {
                        int8 v = int8(uint8((r >> (k * 8)) & 0x0F)) - 8;
                        word |= uint256(uint8(v)) << (k * 8);
                    }
                } else {
                    for (uint256 k; k < 16; ++k) {
                        int16 v = (int16(int8(uint8((r >> (k * 8)) & 0x0F))) - 8) * int16(int256(SUB));
                        word |= uint256(uint16(v)) << (k * 16);
                    }
                }
                w[i] = word;
            }
        }
        // Biases are FROZEN AT ZERO, permanently. With exactly-4-hot one-hot
        // inputs a bias adds no representational power (any constant is
        // absorbable into a direction's 7 columns), but a trainable bias
        // receives a gradient on EVERY step while a weight column only
        // updates when its flag is active (~18x rarer) — measured outcome
        // was a bias-dominated net that ignored its inputs and played one
        // constant action (NNParitySim b560, 2026-09-03).
        if (kind == 1) {
            _zeroRange(w, OFF_LB, LIN_PARAMS);
        } else if (kind == 2) {
            _zeroRange16(w, OFF_B1, OFF_W2);
            _zeroRange16(w, OFF_B2, MLP_PARAMS);
            _structuredW1(w, seed, kind);
        } else if (kind == 3) {
            // kind 3 (OUT=9): identical W1 structured init and frozen biases;
            // the FIVE NEW action columns (strafe-fire 4..7, JUMP 8) are born at
            // ZERO. Additive skill-stacking: new verbs are learned from a clean
            // slate and never inherit movement's noise (research/p3-staging.md
            // S2). The movement columns 0..3 keep their small-random init.
            _zeroRange16(w, OFF9_B1, OFF9_W2);
            _zeroRange16(w, OFF9_B2, MLP9_PARAMS);
            _structuredW1(w, seed, kind);
            unchecked {
                for (uint256 j; j < HID; ++j) {
                    for (uint256 a = 4; a < OUT9; ++a) _zero16(w, OFF9_W2 + j * OUT9 + a);
                }
            }
        } else {
            // kind 4 (OUT=10): same structured W1 + frozen biases; the SIX new
            // action columns (strafe-fire 4..7, JUMP 8, DODGE 9) born at ZERO.
            _zeroRange16(w, OFF10_B1, OFF10_W2);
            _zeroRange16(w, OFF10_B2, MLP10_PARAMS);
            _structuredW1(w, seed, kind);
            unchecked {
                for (uint256 j; j < HID; ++j) {
                    for (uint256 a = 4; a < OUT10; ++a) _zero16(w, OFF10_W2 + j * OUT10 + a);
                }
            }
        }
    }

    /// Structured diversity (GRR finding: random init yields only a ~20%
    /// viable-imprint rate — most brains are born without usable directional
    /// features). Unit j is born ATTENDING to direction j%4: its 7 flag columns
    /// for that direction get double-range weights, so diverse direction-reading
    /// features exist from race one instead of having to emerge from noise.
    /// Shared verbatim by kind 2 and kind 3 (identical W1 layout); `kind` enters
    /// the keccak so a fresh kind-3 brain's features differ from a kind-2 one.
    function _structuredW1(uint256[] storage w, uint32 seed, uint8 kind) private {
        unchecked {
            for (uint256 j; j < HID; ++j) {
                uint256 dir = j % 4;
                uint256 rr = uint256(keccak256(abi.encodePacked(seed, kind, uint8(0xD1), j)));
                for (uint256 f; f < 7; ++f) {
                    uint256 p = (dir * 7 + f) * HID + j;
                    int256 v = ((int256(uint256(uint8(rr >> (f * 8)))) % 32) - 16) * SUB;
                    w[p / 16] = (w[p / 16] & ~(uint256(0xFFFF) << ((p % 16) * 16)))
                        | (uint256(uint16(int16(v))) << ((p % 16) * 16));
                }
            }
        }
    }

    function _zero16(uint256[] storage w, uint256 p) private {
        w[p / 16] &= ~(uint256(0xFFFF) << ((p % 16) * 16));
    }

    function _zeroRange(uint256[] storage w, uint256 from, uint256 to) private {
        for (uint256 p = from; p < to; ++p) {
            w[p / 32] &= ~(uint256(0xFF) << ((p % 32) * 8));
        }
    }

    function _zeroRange16(uint256[] storage w, uint256 from, uint256 to) private {
        for (uint256 p = from; p < to; ++p) {
            w[p / 16] &= ~(uint256(0xFFFF) << ((p % 16) * 16));
        }
    }

    /// Unpack a packed brain into one memory array of int256 params.
    /// Linear = int8 byte lanes; MLP = int16 Q8.8 lanes.
    function load(uint256[] storage w, uint8 kind) internal view returns (int256[] memory m) {
        (uint256 nParams, uint256 nWords) = paramsOf(kind);
        require(w.length == nWords, "brain uninit");
        m = new int256[](nParams);
        uint256 lanes = kind == 1 ? 32 : 16;
        assembly ("memory-safe") {
            let p := add(m, 0x20)
            let remaining := nParams
            let laneBits := div(256, lanes)
            let extByte := sub(div(laneBits, 8), 1) // signextend arg: 0 for int8, 1 for int16
            mstore(0x00, w.slot)
            let dataSlot := keccak256(0x00, 0x20) // dynamic-array data location
            for { let i := 0 } lt(i, nWords) { i := add(i, 1) } {
                let word := sload(add(dataSlot, i))
                let n := lanes
                if lt(remaining, lanes) { n := remaining }
                remaining := sub(remaining, n)
                for { let k := 0 } lt(k, n) { k := add(k, 1) } {
                    mstore(p, signextend(extByte, word))
                    word := shr(laneBits, word)
                    p := add(p, 0x20)
                }
            }
        }
    }

    /// MEMORY twin of `load` (BrainStore split, 2026-09-27): unpack packed
    /// words already fetched from the BrainStore (race path). Identical lanes,
    /// identical sign extension, identical "brain uninit" length guard.
    function loadWords(uint256[] memory w, uint8 kind) internal pure returns (int256[] memory m) {
        (uint256 nParams, uint256 nWords) = paramsOf(kind);
        require(w.length == nWords, "brain uninit");
        m = new int256[](nParams);
        uint256 lanes = kind == 1 ? 32 : 16;
        assembly ("memory-safe") {
            let p := add(m, 0x20)
            let end := add(p, shl(5, nParams))
            let laneBits := div(256, lanes)
            let extByte := sub(div(laneBits, 8), 1)
            let src := add(w, 0x20)
            let i := 0
            // GAS (lane w4-trial-gas, research/campaign-trials.md §26.6): int16
            // lanes (kinds 2/3/4) unpack every FULL word with constant shifts
            // (~150k -> ~25k gas a race for a kind-2 brain); the tail word and
            // kind 1's int8 lanes take the generic loop below. Same lanes, same
            // sign extension, same order (test/TileScan.t.sol pins it).
            if eq(lanes, 16) {
                for {} iszero(gt(add(p, 0x200), end)) { p := add(p, 0x200) } {
                    let word := mload(add(src, shl(5, i)))
                    i := add(i, 1)
                    mstore(p, signextend(1, word))
                    mstore(add(p, 0x20), signextend(1, shr(16, word)))
                    mstore(add(p, 0x40), signextend(1, shr(32, word)))
                    mstore(add(p, 0x60), signextend(1, shr(48, word)))
                    mstore(add(p, 0x80), signextend(1, shr(64, word)))
                    mstore(add(p, 0xa0), signextend(1, shr(80, word)))
                    mstore(add(p, 0xc0), signextend(1, shr(96, word)))
                    mstore(add(p, 0xe0), signextend(1, shr(112, word)))
                    mstore(add(p, 0x100), signextend(1, shr(128, word)))
                    mstore(add(p, 0x120), signextend(1, shr(144, word)))
                    mstore(add(p, 0x140), signextend(1, shr(160, word)))
                    mstore(add(p, 0x160), signextend(1, shr(176, word)))
                    mstore(add(p, 0x180), signextend(1, shr(192, word)))
                    mstore(add(p, 0x1a0), signextend(1, shr(208, word)))
                    mstore(add(p, 0x1c0), signextend(1, shr(224, word)))
                    mstore(add(p, 0x1e0), signextend(1, shr(240, word)))
                }
            }
            for {} lt(i, nWords) { i := add(i, 1) } {
                let word := mload(add(src, shl(5, i)))
                for { let shift := 0 } and(lt(shift, 256), lt(p, end)) { shift := add(shift, laneBits) } {
                    mstore(p, signextend(extByte, word))
                    word := shr(laneBits, word)
                    p := add(p, 0x20)
                }
            }
        }
    }

    /// MEMORY twin of `flush`: clamp + repack into fresh words (the race path
    /// hands them to BrainStore.commitNN). Same packing as flush, bit for bit.
    function packWords(int256[] memory m, uint8 kind) internal pure returns (uint256[] memory w) {
        (uint256 nParams, uint256 nWords) = paramsOf(kind);
        w = new uint256[](nWords);
        uint256 lanes = kind == 1 ? 32 : 16;
        assembly ("memory-safe") {
            let p := add(m, 0x20)
            let end := add(p, shl(5, nParams))
            let laneBits := div(256, lanes)
            let hi := sub(shl(sub(laneBits, 1), 1), 1)
            let dst := add(w, 0x20)
            for { let i := 0 } lt(i, nWords) { i := add(i, 1) } {
                let word := 0
                for { let shift := 0 } and(lt(shift, 256), lt(p, end)) { shift := add(shift, laneBits) } {
                    let v := mload(p)
                    if sgt(v, hi) { v := hi }
                    if slt(v, not(hi)) { v := not(hi) }
                    word := or(word, shl(shift, and(v, add(add(hi, hi), 1))))
                    p := add(p, 0x20)
                }
                mstore(add(dst, shl(5, i)), word)
            }
        }
    }

    /// Clamp to the lane envelope and repack into storage.
    /// Linear = int8 byte lanes; MLP = int16 Q8.8 lanes.
    function flush(uint256[] storage w, int256[] memory m, uint8 kind) internal {
        (uint256 nParams, uint256 nWords) = paramsOf(kind);
        require(w.length == nWords, "brain uninit");
        uint256 lanes = kind == 1 ? 32 : 16;
        // Stack-lean form (EIP-170 split, 2026-09-27): inlined into the race
        // runner's frame the old 13-local block hit via-IR "stack too deep".
        // Identical packing: a word takes lanes until 256 bits or the params
        // run out (== the old n = min(lanes, remaining)); lo = not(hi) is
        // -2^(b-1) and mask = 2*hi+1 is 2^b-1, exactly the old lo / mask.
        assembly ("memory-safe") {
            let p := add(m, 0x20)
            let end := add(p, shl(5, nParams))
            let laneBits := div(256, lanes)
            let hi := sub(shl(sub(laneBits, 1), 1), 1) // 127 / 32767
            mstore(0x00, w.slot)
            let dataSlot := keccak256(0x00, 0x20)
            for { let i := 0 } lt(i, nWords) { i := add(i, 1) } {
                let word := 0
                for { let shift := 0 } and(lt(shift, 256), lt(p, end)) { shift := add(shift, laneBits) } {
                    let v := mload(p)
                    if sgt(v, hi) { v := hi }
                    if slt(v, not(hi)) { v := not(hi) } // lo = -128 / -32768
                    word := or(word, shl(shift, and(v, add(add(hi, hi), 1))))
                    p := add(p, 0x20)
                }
                sstore(add(dataSlot, i), word)
            }
        }
    }

    // ------------------------------------------------------------------
    // observation encoders — each returns the active-column list. The
    // array is allocated at the max width a caller might extend it to;
    // length prefix carries the live count.
    // ------------------------------------------------------------------

    /// v1 encoder: the engine's 4-nibble state hash IS the observation —
    /// one flag per direction, one active column each.
    /// (raceStateHash overlays Opponent=5 before hashing, so NN brains see
    /// exactly what tabular brains see.)
    ///
    /// WORK + HOLD SENSES (2026-09-30, research/dailies-difficulty.md §1.5 fix).
    /// The plot / carry "work ahead" sense writes flag value 7 into a route
    /// nibble, but the one-hot above has room for flags 0..6 per direction:
    /// the old decode `d*7 + 7` aliased onto the NEXT direction's WALL column
    /// (d = 3: world column 28) and lost its own. Flag 7 now decodes to TWO
    /// columns: the direction's Normal (road) column d*7+4 — work tiles are
    /// drivable road, so a brain that never met the sense degrades to "road" —
    /// plus a dedicated per-direction WORK column COL_WORK + d*4 (59/63/67/71).
    /// The WORK column is the Tier-C "opponent at speed bucket >=4" slot of the
    /// SAME direction, which the decoder emits only when that direction's flag
    /// is 5 (Opponent): flag 5 and flag 7 are exclusive per nibble, so the two
    /// senses are never active together — collision-free by construction.
    /// The CARRY holding bit (hash bit 16, QRulesV1.CARRY_HOLD_BIT — the same
    /// bit tabular brains key on) lights W1_HOLD_COL (57, the slot reserved by
    /// research/w5-delivery-world.md (e)). Hashes without flag 7 or bit 16
    /// decode to exactly the old 4 columns in the old order, so every brain on
    /// a plot-free / carry-free track is byte-identical (tabular hashing is
    /// untouched: this is decode only).
    function activeFromHash(uint32 hash) internal pure returns (uint256[] memory active) {
        active = new uint256[](9);
        uint256 n;
        unchecked {
            for (uint256 d; d < 4; ++d) {
                uint256 flag = (hash >> (d * 4)) & 0xF;
                if (flag == FLAG_WORK) {
                    active[n++] = COL_FLAGS + d * 7 + 4;
                    active[n++] = COL_WORK + d * 4;
                } else {
                    active[n++] = COL_FLAGS + d * 7 + flag;
                }
            }
            if (hash & HOLD_BIT != 0) active[n++] = W1_HOLD_COL;
        }
        assembly ("memory-safe") {
            mstore(active, n)
        }
    }

    // ext observation word layout (research/sensor-abi-v1.md):
    //   bits 0-7   Tier A tile-speed buckets (2b x 4 dirs)
    //   bits 8-9   Tier A own-speed bucket
    //   bits 10-17 world channel active bits (dir*2 + k)
    //   bits 18-25 Tier C opponent-speed buckets (2b x 4 dirs)
    //   bit 26     Tier A present   bit 27  Tier C present
    uint32 internal constant EXT_TIERA = uint32(1) << 26;
    uint32 internal constant EXT_TIERC = uint32(1) << 27;

    /// Full decoder: canonical flag columns always; extended columns per the
    /// ext word. ext == 0 is bit-exact the v1 flags-only observation.
    function activeFrom(uint32 hash, uint32 ext) internal pure returns (uint256[] memory active) {
        if (ext == 0) return activeFromHash(hash);
        active = new uint256[](27); // 4 flags + 4 work + 4 tilespd + 1 ownspd + 8 world + 4 oppspd + 1 dm-threat + 1 hold
        uint256 n;
        unchecked {
            for (uint256 d; d < 4; ++d) {
                uint256 flag = (hash >> (d * 4)) & 0xF;
                if (flag == FLAG_WORK) {
                    active[n++] = COL_FLAGS + d * 7 + 4;
                    active[n++] = COL_WORK + d * 4; // exclusive with the flag-5 Tier-C decode below
                } else {
                    active[n++] = COL_FLAGS + d * 7 + flag;
                }
                if (ext & EXT_TIERA != 0 && flag != 0) {
                    active[n++] = COL_TILESPD + d * 4 + ((ext >> (d * 2)) & 3);
                }
                if (ext & (uint32(1) << (10 + d * 2)) != 0) active[n++] = COL_WORLD + d * 2;
                if (ext & (uint32(1) << (11 + d * 2)) != 0) active[n++] = COL_WORLD + d * 2 + 1;
                if (ext & EXT_TIERC != 0 && flag == 5) {
                    active[n++] = COL_OPPSPD + d * 4 + ((ext >> (18 + d * 2)) & 3);
                }
            }
            if (ext & EXT_TIERA != 0) active[n++] = COL_OWNSPD + ((ext >> 8) & 3);
            // S-DM2 DODGE-THREAT sense: an enemy has YOU in its cone this tick.
            // Set only for kind-4 dm cars (see QRaceEngine.nnObserve); never set
            // on any legacy/kind-3 path, so this is byte-exact off.
            if (ext & EXT_DMTHREAT != 0) active[n++] = W1_DODGE_COL; // col 56
            // HOLD sense (col 57 = Tier-C dir-0 bucket 1). Skipped only when the
            // Tier-C decode above already emitted col 57 this tick (an opponent
            // at speed 2 in direction UP while holding): never a duplicate row.
            if (hash & HOLD_BIT != 0) {
                bool dup = ext & EXT_TIERC != 0 && hash & 0xF == 5 && (ext >> 18) & 3 == 1;
                if (!dup) active[n++] = W1_HOLD_COL;
            }
        }
        assembly ("memory-safe") {
            mstore(active, n)
        }
    }

    /// activeFrom, decoded IN PLACE into a caller buffer of capacity >= 27
    /// (gas-opt 2026-10-04: the learner's reverse pass reuses two buffers
    /// instead of allocating one list per step). Same columns, same order, for
    /// every (hash, ext) — ext == 0 included (activeFromHash's order: the flag
    /// / WORK columns, then HOLD, the dup test being false without Tier C).
    function activeInto(uint32 hash, uint32 ext, uint256[] memory buf) internal pure {
        assembly ("memory-safe") {
            let p := add(buf, 0x20)
            let n := 0
            let tierA := iszero(iszero(and(ext, 0x4000000))) // EXT_TIERA (bit 26)
            let tierC := iszero(iszero(and(ext, 0x8000000))) // EXT_TIERC (bit 27)
            for { let d := 0 } lt(d, 4) { d := add(d, 1) } {
                let flag := and(shr(shl(2, d), hash), 0xF)
                switch eq(flag, 7) // FLAG_WORK: road column + the direction's WORK column
                case 1 {
                    mstore(add(p, shl(5, n)), add(mul(d, 7), 4))
                    mstore(add(p, shl(5, add(n, 1))), add(59, shl(2, d))) // COL_WORK + d*4
                    n := add(n, 2)
                }
                default {
                    mstore(add(p, shl(5, n)), add(mul(d, 7), flag)) // COL_FLAGS + d*7 + flag
                    n := add(n, 1)
                }
                if and(tierA, iszero(iszero(flag))) { // COL_TILESPD + d*4 + bucket
                    mstore(add(p, shl(5, n)), add(add(36, shl(2, d)), and(shr(shl(1, d), ext), 3)))
                    n := add(n, 1)
                }
                if and(shr(add(10, shl(1, d)), ext), 1) { // COL_WORLD + d*2
                    mstore(add(p, shl(5, n)), add(28, shl(1, d)))
                    n := add(n, 1)
                }
                if and(shr(add(11, shl(1, d)), ext), 1) { // COL_WORLD + d*2 + 1
                    mstore(add(p, shl(5, n)), add(29, shl(1, d)))
                    n := add(n, 1)
                }
                if and(tierC, eq(flag, 5)) { // COL_OPPSPD + d*4 + bucket
                    mstore(add(p, shl(5, n)), add(add(56, shl(2, d)), and(shr(add(18, shl(1, d)), ext), 3)))
                    n := add(n, 1)
                }
            }
            if tierA { // COL_OWNSPD + bucket
                mstore(add(p, shl(5, n)), add(52, and(shr(8, ext), 3)))
                n := add(n, 1)
            }
            if and(ext, 0x10000000) { // EXT_DMTHREAT -> W1_DODGE_COL
                mstore(add(p, shl(5, n)), 56)
                n := add(n, 1)
            }
            if and(hash, 0x10000) { // HOLD_BIT -> W1_HOLD_COL unless Tier C already emitted it
                if iszero(and(and(tierC, eq(and(hash, 0xF), 5)), eq(and(shr(18, ext), 3), 1))) {
                    mstore(add(p, shl(5, n)), 57)
                    n := add(n, 1)
                }
            }
            mstore(buf, n)
        }
    }

    // ------------------------------------------------------------------
    // forward kernels (column-modular)
    // ------------------------------------------------------------------

    /// Linear head: q[a] = b[a] + sum over active columns of W[c][a].
    function forwardLinear(int256[] memory m, uint256[] memory active)
        internal
        pure
        returns (int256[4] memory q)
    {
        unchecked {
            for (uint256 a; a < OUT; ++a) {
                q[a] = m[OFF_LB + a];
            }
            for (uint256 i; i < active.length; ++i) {
                uint256 r = active[i] * 4;
                q[0] += m[r];
                q[1] += m[r + 1];
                q[2] += m[r + 2];
                q[3] += m[r + 3];
            }
        }
    }

    /// MLP forward (kind 2), assembly kernel: h = ReLU(b1 + sum of active W1
    /// rows), q = b2 + (W2 . h) >> 7. Operands are int8-envelope-bounded so
    /// modular add/mul cannot wrap (|active| <= ~10 rows). See `_mlpForward`.
    function forwardMLP(
        int256[] memory m,
        uint256[] memory active,
        int256[4] memory q,
        int256[16] memory h
    ) internal pure {
        uint256 qp;
        uint256 hp;
        assembly ("memory-safe") {
            qp := q
            hp := h
        }
        _mlpForward(m, active, qp, hp, OUT, OFF_B2);
    }

    /// kind-3 MLP forward (OUT=9): the kind-2 kernel widened to 9 outputs with
    /// the kind-3 offsets/stride. Identical Q8.8 math — b1 add, active-column
    /// W1 rows, leaky ReLU 1/8 (sdiv: truncation toward zero), then per-action
    /// q = b2 + (W2col . h) >> 15.
    /// GAS (2026-10-04, lane w4-trial-gas, research/campaign-trials.md §26):
    /// this was a plain-Solidity reference kernel (bounds-checked loops,
    /// ~84k gas per call, ~2/3 of a kind-3 tick); the shared assembly kernel
    /// is ~17k and BIT-IDENTICAL (test/ForwardKernel.t.sol pins q and h
    /// against the reference on random models and observations).
    /// MERGE (lane/rulings-1004, 2026-10-04): lane/gas-opt had independently
    /// replaced this with a non-unrolled shared kernel (_fwdN); the 4x-unrolled
    /// _mlpForward below is the faster of the two and is kept. Both are pinned
    /// byte-exact against the frozen reference (test/QBrainKernelEquiv.t.sol).
    function forwardMLP9(
        int256[] memory m,
        uint256[] memory active,
        int256[9] memory q,
        int256[16] memory h
    ) internal pure {
        uint256 qp;
        uint256 hp;
        assembly ("memory-safe") {
            qp := q
            hp := h
        }
        _mlpForward(m, active, qp, hp, OUT9, OFF9_B2);
    }

    /// kind-4 MLP forward (OUT=10) — forwardMLP9 widened to 10 outputs with the
    /// kind-4 offsets/stride. Identical Q8.8 math, the same shared kernel.
    function forwardMLP10(
        int256[] memory m,
        uint256[] memory active,
        int256[10] memory q,
        int256[16] memory h
    ) internal pure {
        uint256 qp;
        uint256 hp;
        assembly ("memory-safe") {
            qp := q
            hp := h
        }
        _mlpForward(m, active, qp, hp, OUT10, OFF10_B2);
    }

    /// The shared MLP forward kernel (kinds 2/3/4: W1 at param 0 (row c = 16
    /// hidden lanes at c * 16), b1 at OFF_B1 (= OFF9_B1 = OFF10_B1), W2
    /// row-major at OFF_W2 (= OFF9_W2 = OFF10_W2: W2[j][a] at j * outN + a), b2
    /// at `b2Off`). Writes h[0..16) (post-activation) at `hp` and q[0..outN) at
    /// `qp`. The hidden-lane adds and the 16-term dot products are unrolled 4x
    /// (full unrolling cost ~1.1 KB of QRulesV1's EIP-170 budget for ~3k gas a
    /// call). Byte offsets are param offsets * 32; a W1 row is 512 bytes.
    function _mlpForward(int256[] memory m, uint256[] memory active, uint256 qp, uint256 hp, uint256 outN, uint256 b2Off)
        private
        pure
    {
        assembly ("memory-safe") {
            let mData := add(m, 0x20)
            // h := b1 (OFF_B1 * 32 = 36864)
            mcopy(hp, add(mData, 36864), 512)
            // h += each active column's W1 row
            let ap := add(active, 0x20)
            for { let aEnd := add(ap, shl(5, mload(active))) } lt(ap, aEnd) { ap := add(ap, 0x20) } {
                let rp := add(mData, shl(9, mload(ap)))
                for { let o := 0 } lt(o, 512) { o := add(o, 0x80) } {
                    let x := add(hp, o)
                    let y := add(rp, o)
                    mstore(x, add(mload(x), mload(y)))
                    mstore(add(x, 0x20), add(mload(add(x, 0x20)), mload(add(y, 0x20))))
                    mstore(add(x, 0x40), add(mload(add(x, 0x40)), mload(add(y, 0x40))))
                    mstore(add(x, 0x60), add(mload(add(x, 0x60)), mload(add(y, 0x60))))
                }
            }
            // Leaky ReLU (negative slope 1/8). A hard ReLU let early
            // negative TD sweeps (LEGEND's leave-tile charges) kill every
            // hidden unit permanently — the net collapsed to its output bias
            // (measured: flat q-rows, NNParitySim diag 2026-09-03).
            for { let p := hp } lt(p, add(hp, 512)) { p := add(p, 0x20) } {
                let v := mload(p)
                if slt(v, 0) { mstore(p, sdiv(v, 8)) }
            }
            // q[a] := b2[a] + (sum_j W2[j][a] * h[j]) >> 15 — Q8.8: W2 and h
            // are both xSUB, so acc is xSUB^2; sar 15 (= 7 + 8) keeps q in
            // q-units x SUB alongside b2 (xSUB)
            let stride := shl(5, outN)
            let b2p := add(mData, shl(5, b2Off))
            for { let a := 0 } lt(a, outN) { a := add(a, 1) } {
                let wp := add(add(mData, 37376), shl(5, a)) // OFF_W2 * 32 + a
                let acc := 0
                for { let o := hp } lt(o, add(hp, 512)) { o := add(o, 0x80) } {
                    acc := add(acc, mul(mload(wp), mload(o)))
                    wp := add(wp, stride)
                    acc := add(acc, mul(mload(wp), mload(add(o, 0x20))))
                    wp := add(wp, stride)
                    acc := add(acc, mul(mload(wp), mload(add(o, 0x40))))
                    wp := add(wp, stride)
                    acc := add(acc, mul(mload(wp), mload(add(o, 0x60))))
                    wp := add(wp, stride)
                }
                mstore(add(qp, shl(5, a)), add(sar(15, acc), mload(add(b2p, shl(5, a)))))
            }
        }
    }

    /// Collapse q-units into the engine's int8 Q-row convention (cache,
    /// bestTie/epsPick) — RELATIVE and rank-preserving: best action pins to
    /// 127, others sit (qmax - q)/scale below it. An absolute clamp is wrong
    /// here: trained values exceed 127 display units precisely at the states
    /// the brain knows best, so multiple good actions would saturate equal
    /// and the seeded tie-break would coin-flip the learned policy
    /// (measured: contributed to 4/4 greedy duds, NNParitySim 2026-09-03).
    /// Action choice only ever uses relative order, so this is lossless for
    /// argmax up to scale-resolution ties.
    /// Quantization is ADAPTIVE per row: the row's actual span maps onto the
    /// int8 range (step = ceil(span/255), min 1), because trained action
    /// preferences can be just a few q-units apart — a fixed qscale step
    /// rendered every row flat 127x4 and bestTie coin-flipped the whole
    /// policy (measured, NNParitySim diag 2026-09-03).
    function toQRow(int256[4] memory qu, uint8) internal pure returns (int8[4] memory q) {
        int256 mx = qu[0];
        int256 mn = qu[0];
        for (uint256 a = 1; a < 4; ++a) {
            if (qu[a] > mx) mx = qu[a];
            else if (qu[a] < mn) mn = qu[a];
        }
        int256 span = mx - mn;
        int256 step = span > 255 ? (span + 254) / 255 : int256(1);
        unchecked {
            for (uint256 a; a < 4; ++a) {
                int256 d = (mx - qu[a]) / step; // 0..255
                q[a] = int8(int256(127) - (d > 255 ? int256(255) : d));
            }
        }
    }

    /// kind-3 (OUT=9) twin of toQRow — same adaptive relative quantization,
    /// restricted to the LEGAL action set (bit a of `legal` => action a is
    /// selectable this decision; see QRaceEngine.legalMask9). The span/step are
    /// computed over legal columns ONLY and illegal columns pin to -128. This is
    /// load-bearing for the S2 stacking guarantee, not cosmetics: if an illegal
    /// column's q entered the span, fire-column training would shift the
    /// quantization step on crate-free tracks and could re-merge/split movement
    /// ties — changing plain-track behavior without the column ever being
    /// selectable (the ShootingSim degradation channel). With the span
    /// legality-scoped, columns outside the legal set are provably inert to
    /// selection.
    function toQRow9(int256[9] memory qu, uint16 legal) internal pure returns (int8[9] memory q) {
        int256 mx = type(int256).min;
        int256 mn = type(int256).max;
        for (uint256 a; a < 9; ++a) {
            if (legal & (uint16(1) << a) == 0) continue;
            if (qu[a] > mx) mx = qu[a];
            if (qu[a] < mn) mn = qu[a];
        }
        int256 span = mx - mn;
        int256 step = span > 255 ? (span + 254) / 255 : int256(1);
        unchecked {
            for (uint256 a; a < 9; ++a) {
                if (legal & (uint16(1) << a) == 0) { q[a] = -128; continue; }
                int256 d = (mx - qu[a]) / step; // 0..255
                q[a] = int8(int256(127) - (d > 255 ? int256(255) : d));
            }
        }
    }

    /// kind-4 (OUT=10) twin of toQRow9 — same adaptive relative quantization,
    /// span/step over the LEGAL set only, illegal columns pinned to -128.
    function toQRow10(int256[10] memory qu, uint16 legal) internal pure returns (int8[10] memory q) {
        int256 mx = type(int256).min;
        int256 mn = type(int256).max;
        for (uint256 a; a < 10; ++a) {
            if (legal & (uint16(1) << a) == 0) continue;
            if (qu[a] > mx) mx = qu[a];
            if (qu[a] < mn) mn = qu[a];
        }
        int256 span = mx - mn;
        int256 step = span > 255 ? (span + 254) / 255 : int256(1);
        unchecked {
            for (uint256 a; a < 10; ++a) {
                if (legal & (uint16(1) << a) == 0) { q[a] = -128; continue; }
                int256 d = (mx - qu[a]) / step; // 0..255
                q[a] = int8(int256(127) - (d > 255 ? int256(255) : d));
            }
        }
    }

    // ------------------------------------------------------------------
    // TD(0) kernels — reward arrives in ENGINE units; scaled here
    // ------------------------------------------------------------------

    /// Linear TD step. dQ/dW = 1 on the active columns + bias.
    function trainStepLinear(
        int256[] memory m,
        uint256[] memory active,
        uint8 action,
        int256 reward,
        bool terminal,
        uint256[] memory nextActive,
        uint32 alphaPpm
    ) internal pure {
        int256 target = reward * QSCALE_LIN;
        if (!terminal) {
            int256[4] memory qn = forwardLinear(m, nextActive);
            int256 mx = qn[0];
            for (uint256 a = 1; a < 4; ++a) {
                if (qn[a] > mx) mx = qn[a];
            }
            target += (GAMMA_PPM * mx) / 1e6;
        }
        int256[4] memory q = forwardLinear(m, active);
        unchecked {
            int256 upd = (int256(uint256(alphaPpm)) * (target - q[uint256(action)])) / 1e6;
            // bias frozen at 0 (see initModel)
            for (uint256 i; i < active.length; ++i) {
                _bump(m, active[i] * 4 + uint256(action), upd);
            }
        }
    }

    /// MLP TD step. q/h are caller scratch.
    ///
    /// nnTrainMask (S2, research/p3-staging.md) generalizes the old nnHeadOnly
    /// bool per ACTION COLUMN:
    ///   mask == 0   : legacy FULL TD — this action's W2 column trains AND W1
    ///                 features train. Byte-identical to the pre-S2 default.
    ///   mask != 0   : W1/features are FROZEN, and ONLY an action whose bit is
    ///                 set trains its W2 column (others are a no-op step). The
    ///                 headOnly=true equivalent is 0x0F (all four movement bits).
    /// Immutable-by-construction beats the plasticity law: frozen features +
    /// frozen non-target columns cannot cannibalize a converged brain. uint16 so
    /// kind 3's 9 columns (up to bit 8, JUMP) all address a bit.
    function trainStepMLP(
        int256[] memory m,
        uint256[] memory active,
        uint8 action,
        int256 reward,
        bool terminal,
        uint256[] memory nextActive,
        uint32 alphaPpm,
        int256[4] memory q,
        int256[16] memory h,
        uint16 mask
    ) internal pure {
        // Q8.8: q from forwardMLP is q-units x SUB, so the target joins at
        // the same scale. Delta (and thus every update) carries the extra
        // xSUB — that is the whole point: credit that used to floor to zero
        // now accumulates in the residual byte.
        //
        // GAS-OPT (2026-10-04): a masked-out column trains nothing this step
        // (W1 also frozen), so its two forward passes — whose only effect was
        // the caller's q/h scratch, rewritten before any read — are skipped.
        if (mask != 0 && (mask & (uint16(1) << action)) == 0) return;
        int256 target = reward * QSCALE_MLP * SUB;
        if (!terminal) {
            forwardMLP(m, nextActive, q, h); // scratch reused for bootstrap pass
            int256 mx = q[0];
            for (uint256 a = 1; a < 4; ++a) {
                if (q[a] > mx) mx = q[a];
            }
            target += (GAMMA_PPM * mx) / 1e6;
        }
        forwardMLP(m, active, q, h);

        unchecked {
            int256 delta = target - q[uint256(action)];
            int256 upd = (int256(uint256(alphaPpm)) * delta) / 1e6;
            // b2 / b1 frozen at 0 (see initModel). Per hidden unit j (assembly,
            // _tdUpd): W2[j][action] += clamp((upd * h[j]) >> 15) — dq/dW2 =
            // h >> 15 in Q8.8 (upd and h both xSUB) — and, unless the features
            // are frozen (mask != 0: TD reduces to linear updates on a fixed
            // basis, the regime that cannot destroy learned representations,
            // finding #19), every active W1 row's unit j moves by the hidden grad
            // hupd = alpha * ((delta * w2_pre) >> 11) / 1e6 (>>11 = the >>3
            // per-layer LR boost + 8), / 8 in the leaky-ReLU negative region
            // (h[j] <= 0), skipped when 0. Every bump is the _bump16 clamp.
            _tdUpd(m, active, action, upd, delta, h, OUT, alphaPpm, mask != 0 ? W1_NONE : W1_ALL, STEP_CLAMP * SUB, 0);
        }
    }

    // _tdUpd W1 modes: which W1 rows take the hidden gradient.
    uint256 private constant W1_ALL = 0;    // every active row, hupd, STEP_CLAMP
    uint256 private constant W1_NONE = 1;   // none (kind-2 frozen features)
    uint256 private constant W1_VERB = 2;   // verb-sense rows 28..32, vupd (x8), masked clamp
    uint256 private constant W1_VERB_DODGE = 3; // verb-sense rows + col 56 (kind 4)
    uint256 private constant W1_SENSE_ONLY = 4; // W1_VERB with NO W2 step (_senseRowsOnly)

    /// The TD step's weight updates (shared by every MLP kind; assembly,
    /// byte-exact with the reference kernels' per-unit loops). For each hidden
    /// unit j in order: read w2 = W2[j][action] (PRE-update), bump it by
    /// (upd * h[j]) >> 15 under `clampW2` (skipped in W1_SENSE_ONLY), then the
    /// W1 rows per `w1Mode`:
    ///   W1_ALL       hupd = sdiv(alpha * ((delta * w2) >> 11), 1e6), sdiv 8 when
    ///                h[j] <= 0, skip when 0; every active row, STEP_CLAMP*SUB.
    ///   W1_VERB(_DODGE) / W1_SENSE_ONLY
    ///                vupd = sdiv(8 * alpha * ((delta * w2) >> 11), 1e6), sdiv 8
    ///                when h[j] <= 0, skip when 0; only active cols in
    ///                [W1_VERB_LO, W1_VERB_HI] (+ W1_DODGE_COL), clamp `clampW1`.
    /// A bump clamps the step to [-c, c], adds, then saturates to int16 — the
    /// exact _bump16 / _bump16c order. W1 and W2 indices are disjoint, so the
    /// per-unit order is the reference order. All products are bounded far
    /// inside int256 (int16 weights, |delta| < 2^60), so mul/add cannot wrap.
    function _tdUpd(
        int256[] memory m,
        uint256[] memory active,
        uint256 action,
        int256 upd,
        int256 delta,
        int256[16] memory h,
        uint256 out,
        uint32 alphaPpm,
        uint256 w1Mode,
        int256 clampW2,
        int256 clampW1
    ) private pure {
        assembly ("memory-safe") {
            function bump(p, step, c) {
                switch sgt(step, c)
                case 1 { step := c }
                default { if slt(step, sub(0, c)) { step := sub(0, c) } }
                let v := add(mload(p), step)
                switch sgt(v, 32767)
                case 1 { v := 32767 }
                default { if slt(v, sub(0, 32768)) { v := sub(0, 32768) } }
                mstore(p, v)
            }
            let mData := add(m, 0x20)
            let nA := mload(active)
            let aData := add(active, 0x20)
            let aEnd := add(aData, shl(5, nA))
            let alpha := alphaPpm
            let w2p := add(mData, shl(5, add(1168, action))) // OFF_W2 + action
            let stride := shl(5, out)
            for { let j := 0 } lt(j, 16) { j := add(j, 1) } {
                let w2 := mload(w2p)
                let hj := mload(add(h, shl(5, j)))
                if iszero(eq(w1Mode, 4)) { bump(w2p, sar(15, mul(upd, hj)), clampW2) }
                w2p := add(w2p, stride)
                switch w1Mode
                case 0 {
                    let hupd := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { hupd := sdiv(hupd, 8) }
                    if hupd {
                        let jOff := add(mData, shl(5, j))
                        for { let ap := aData } lt(ap, aEnd) { ap := add(ap, 0x20) } {
                            bump(add(jOff, shl(9, mload(ap))), hupd, 1024)
                        }
                    }
                }
                case 1 {}
                default {
                    let vupd := sdiv(mul(8, mul(alpha, sar(11, mul(delta, w2)))), 1000000)
                    if iszero(sgt(hj, 0)) { vupd := sdiv(vupd, 8) }
                    if vupd {
                        let jOff := add(mData, shl(5, j))
                        let dodge := eq(w1Mode, 3)
                        for { let ap := aData } lt(ap, aEnd) { ap := add(ap, 0x20) } {
                            let c := mload(ap)
                            // c in [W1_VERB_LO=28, W1_VERB_HI=32], or W1_DODGE_COL (56) for kind 4
                            if or(and(iszero(lt(c, 28)), iszero(gt(c, 32))), and(dodge, eq(c, 56))) {
                                bump(add(jOff, shl(9, c)), vupd, clampW1)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Does `active` hold a verb-sense column (W1_VERB_LO..W1_VERB_HI)?
    function _anyVerb(uint256[] memory active) private pure returns (bool any) {
        for (uint256 i; i < active.length; ++i) {
            if (active[i] >= W1_VERB_LO && active[i] <= W1_VERB_HI) return true;
        }
    }

    /// kind-3 (OUT=9) TD step — plain Solidity twin of trainStepMLP with the
    /// same math and identical nnTrainMask semantics, widened to 9 columns.
    /// W3 raising uses mask 0x0F0 (the four strafe-fire columns); W4 uses 0x100
    /// (JUMP). Movement columns 0-3 sit at bits 0-3 and are frozen under both.
    ///
    /// BOOTSTRAP NOTE (legal-action masking, 2026-09-05): action SELECTION is
    /// legality-masked in the engine (QRaceEngine.legalMask9), but the TD
    /// target's bootstrap max below runs over ALL 9 columns. Legality at the
    /// next history state is NOT reconstructible here: the training history
    /// stores (hash, ext, action, tile) — not position, heading, or the tick's
    /// crate-overlay state, which the legality scan needs. Bootstrapping over
    /// all 9 is acceptable because (a) it is the standard optimistic Q target —
    /// an upper bound on the legal max, biasing values at most mildly upward;
    /// (b) under masked training (mask != 0, the only shipped kind-3 regime)
    /// every unmasked column is FROZEN, so any overestimate perturbs only the
    /// masked columns' targets, never the protected skills; and (c) a fresh /
    /// promoted brain's new columns are zero, so the early max is dominated by
    /// the trained movement columns anyway.
    ///
    /// LOWER-BOUND JUMP TARGET (2026-10-03, research/campaign-trials.md §22):
    /// `ret` is the realised discounted return of the race from this step
    /// (returnStep, accumulated by the reverse pass at the target's own scale
    /// and rounding). Under a mask, a masked-in JUMP step (action 8) trains
    /// toward max(TD target, ret). In a solo race the dynamics are
    /// deterministic, so a realised return is a lower bound on Q*(s, a)
    /// (optimality tightening). JUMP needs it because its bootstrap reads the
    /// FROZEN movement heads at the landing cell — a 2-cell relocation the
    /// movement net never made, whose observation (hurdle behind, corridor
    /// ahead) is aliased with a W1 start cell and valued at ~45-60 reward units
    /// whatever the true return — so the JUMP target was capped at a tie with
    /// the movement values at the pre-hurdle cell (W3 certified 59-75% per
    /// line). The move-and-fire columns are NOT lower-bounded: their next state
    /// is an ordinary driving state whose frozen value is sound, and returns
    /// that exploratory moves improved over-value firing (W4 measured worse,
    /// §22.6). Frozen columns and mask == 0 are unchanged (movement byte-exact).
    function trainStepMLP9(
        int256[] memory m,
        uint256[] memory active,
        uint8 action,
        int256 reward,
        bool terminal,
        uint256[] memory nextActive,
        uint32 alphaPpm,
        int256[9] memory q,
        int256[16] memory h,
        uint16 mask,
        int256 ret
    ) internal pure {
        // GAS-OPT (2026-10-04): a masked-out step with no verb-sense row active
        // is a no-op (_senseRowsOnly returns at once), so its two forward
        // passes — whose only effect was the caller's q/h scratch, rewritten
        // before any read — are skipped. Byte-exact.
        bool maskedOut = mask != 0 && (mask & (uint16(1) << action)) == 0;
        if (maskedOut && !_anyVerb(active)) return;
        int256 target = reward * QSCALE_MLP * SUB;
        if (!terminal) {
            forwardMLP9(m, nextActive, q, h);
            int256 mx = q[0];
            for (uint256 a = 1; a < 9; ++a) {
                if (q[a] > mx) mx = q[a];
            }
            target += (GAMMA_PPM * mx) / 1e6;
        }
        forwardMLP9(m, active, q, h);

        unchecked {
            if (maskedOut) {
                _senseRowsOnly(m, active, action, target - q[uint256(action)], alphaPpm, h);
                return;
            }
            bool featuresFrozen = mask != 0;
            if (featuresFrozen && action == 8 && ret > target) target = ret; // lower-bound JUMP target
            int256 delta = target - q[uint256(action)];
            int256 upd = (int256(uint256(alphaPpm)) * delta) / 1e6;
            // MASKED-ALPHA x8 (JumpSim fix, 2026-09-05). The protocol alpha
            // (6,250 ppm) was tuned for FULL-network stability, where W1 churn
            // is the risk and movement columns collect ~100 samples per race.
            // A masked rare-verb column collects 1-3 (the verb is legal at 1-2
            // states and a successful use ends the race soon after), so its
            // per-race learning budget is ~50x smaller — measured: the jump
            // column crawled to 38k over 120 calm R0 races against a ~55k
            // frozen argmax bar, never converting. On a FROZEN basis this is
            // plain LMS: x8 keeps the per-sample move at ~delta/80 (far under
            // the 2*delta stability bound) and restores a usable rate. Full TD
            // (mask==0) is untouched.
            if (featuresFrozen) upd *= 8;

            // MASKED-STEP CLAMP x4 (JumpSim fix, 2026-09-05). STEP_CLAMP=4 was
            // calibrated against full-network TD collapse: ~100 correlated
            // updates/race dragging SHARED weights (trajectory dominance,
            // NNParitySim b560). Masked kind-3 training is the opposite regime:
            // a single column on a FROZEN basis, sampled only 1-3 times per
            // race (rare-verb states end races quickly), competing in the
            // argmax against frozen movement values. At clamp 4 the column
            // crawls ~300 qu/sample toward a ~170k target and cannot cross the
            // ~55k frozen competition within a curriculum budget (measured:
            // 27k after 120 calm R0 races, JumpSim). x4 restores a usable
            // rate; the collapse mechanism (shared-weight churn) cannot
            // operate on a single-column fixed-basis update, and 16 stays 2x
            // below the measured collapse clamp (32). mask==0 full TD keeps
            // the legacy clamp everywhere.
            int256 clampQ = (featuresFrozen ? int256(4) * STEP_CLAMP : STEP_CLAMP) * SUB;

            // Per unit j (assembly, _tdUpd): W2[j][action] += clampQ((upd*h[j])>>15);
            // then under a mask the verb-sense W1 rows (S2.2, 2026-09-05: the W1
            // ROWS of the cone-crate / hurdle sense columns W1_VERB_LO..HI train
            // alongside the masked head columns — and only those rows. Safe by
            // the record: the movement star was raised exclusively on canonical
            // tracks where cols 28-35 were never active, so these rows are frozen
            // init noise with ZERO influence on movement, and they only activate
            // at verb states. Necessary: with W1 fully frozen, fire value is a
            // per-texture statistic. Same masked alpha x8 / clamp x4 regime:
            // vupd = 8 * alpha * ((delta * w2) >> 11) / 1e6), else (full TD) every
            // active W1 row by hupd under the legacy STEP_CLAMP.
            _tdUpd(m, active, action, upd, delta, h, OUT9, alphaPpm, featuresFrozen ? W1_VERB : W1_ALL, clampQ, clampQ);
        }
    }

    /// One reverse-pass step of the realised discounted return, at the MLP TD
    /// target's scale and rounding: ret_i = r_i x QSCALE x SUB + GAMMA x ret_{i+1}
    /// (the bootstrap term drops at the terminal step, as in the TD target).
    function returnStep(int256 reward, bool terminal, int256 retNext) internal pure returns (int256) {
        int256 r = reward * QSCALE_MLP * SUB;
        return terminal ? r : r + (GAMMA_PPM * retNext) / 1e6;
    }

    /// kind-4 (OUT=10) TD step — plain-Solidity twin of trainStepMLP9, widened to
    /// 10 columns. Identical nnTrainMask semantics, masked alpha x8 / clamp x4,
    /// and aligned-credit contract. Dodge raising uses mask 0x200 (column 9).
    /// The trainable-W1 sense columns under a mask are the kind-3 cone/hurdle rows
    /// (28..32) PLUS the dodge-threat row (col 56): both are dm-only senses that
    /// are inert on movement (never active on plain tracks), so training them
    /// cannot move any preserved skill (the S2.2 argument, extended to col 56).
    function trainStepMLP10(
        int256[] memory m,
        uint256[] memory active,
        uint8 action,
        int256 reward,
        bool terminal,
        uint256[] memory nextActive,
        uint32 alphaPpm,
        int256[10] memory q,
        int256[16] memory h,
        uint16 mask
    ) internal pure {
        // GAS-OPT (2026-10-04): a masked-out step trains nothing, so its two
        // forward passes (q/h scratch only) are skipped. Byte-exact.
        if (mask != 0 && (mask & (uint16(1) << action)) == 0) return;
        int256 target = reward * QSCALE_MLP * SUB;
        if (!terminal) {
            forwardMLP10(m, nextActive, q, h);
            int256 mx = q[0];
            for (uint256 a = 1; a < 10; ++a) {
                if (q[a] > mx) mx = q[a];
            }
            target += (GAMMA_PPM * mx) / 1e6;
        }
        forwardMLP10(m, active, q, h);

        unchecked {
            bool featuresFrozen = mask != 0;
            int256 delta = target - q[uint256(action)];
            int256 upd = (int256(uint256(alphaPpm)) * delta) / 1e6;
            if (featuresFrozen) upd *= 8; // MASKED-ALPHA x8 (JumpSim)
            int256 clampQ = (featuresFrozen ? int256(4) * STEP_CLAMP : STEP_CLAMP) * SUB;
            // trainStepMLP9's update, widened to 10 columns; the masked W1 rows
            // are the verb-sense rows PLUS the dodge-threat row (col 56).
            _tdUpd(m, active, action, upd, delta, h, OUT10, alphaPpm, featuresFrozen ? W1_VERB_DODGE : W1_ALL, clampQ, clampQ);
        }
    }

    /// _bump16 with an explicit per-step clamp (Q8.8 lanes) — the masked
    /// VERB-SENSE ROWS LEARN FROM EVERY ACTION (2026-09-30, W3 NN fix). Under a
    /// head mask a FROZEN (unmasked) action's TD step used to be dropped, so at a
    /// verb state — a hurdle dead end, a crate in the cone — the frozen movement
    /// heads kept the value the W1 driver assigns to a road it never met there
    /// (measured 118-132k at the W3 R0 hurdle vs the JUMP head's true ~106k:
    /// the bud never jumps). The movement W2 columns and every other W1 row stay
    /// frozen; only the verb-sense W1 rows (cols W1_VERB_LO..W1_VERB_HI, active
    /// ONLY at verb states — never on a hurdle / crate-free track, so W1 driving
    /// is byte-exact) take the frozen action's TD error, through that action's
    /// fixed W2 column, at the masked alpha / clamp. The verb states' movement
    /// values then fall to their true (bump / DNF) return and the trained verb
    /// can win the argmax. A step with no verb-sense row active is a no-op.
    function _senseRowsOnly(
        int256[] memory m,
        uint256[] memory active,
        uint8 action,
        int256 delta,
        uint32 alphaPpm,
        int256[16] memory h
    ) private pure {
        if (!_anyVerb(active)) return;
        // per unit j: vupd from the FIXED W2[j][action] (no W2 step), bumped
        // into the active verb-sense rows under the masked clamp (4 x STEP_CLAMP)
        _tdUpd(m, active, action, 0, delta, h, OUT9, alphaPpm, W1_SENSE_ONLY, 0, int256(4) * STEP_CLAMP * SUB);
    }

    /// Clamped in-place update keeping params inside the int8 envelope
    /// (linear head lanes).
    function _bump(int256[] memory m, uint256 idx, int256 step) private pure {
        if (step > STEP_CLAMP) step = STEP_CLAMP;
        else if (step < -STEP_CLAMP) step = -STEP_CLAMP;
        int256 v = m[idx] + step;
        if (v > 127) v = 127;
        else if (v < -128) v = -128;
        m[idx] = v;
    }

    // (The Q8.8 _bump16 / _bump16c helpers — clamp the step to STEP_CLAMP*SUB
    // or the masked clamp, add, saturate to int16 — live inside _tdUpd's
    // assembly `bump` since the 2026-10-04 gas pass; same bounds, same order.)

    // ------------------------------------------------------------------
    // PACKED-W1 HYBRID KERNELS (gas-opt, 2026-10-04; research/gas-
    // optimization.md §2). The v1 race path (QRulesV1) and v1 learner
    // (BrainLearner) for MLP kinds 2-4. W1 row c is EXACTLY storage word c
    // (16 int16 lanes, lane j = hidden unit j) and b1 is word 72, so the
    // hidden pre-activation is a SIMD sum of packed words: each word is
    // sign-biased (x ^ 0x8000 per lane = x + 32768, unsigned) and split into
    // even / odd lanes widened to 32 bits, so <= 28 rows sum without any
    // carry crossing a lane (28 x 65535 < 2^32); the bias is removed per unit.
    // W2 / b2 stay in the unpacked int256 model (the output layer is a dot
    // product per action either way). The learner trains W1 rows in the packed
    // words with a SIMD saturating add (same per-lane clamp-then-saturate as
    // the scalar bump, lanes independent) and W2 in the unpacked model, then
    // flushes words 0..72 from the packed rows and the rest from the model.
    // Byte-exact with forwardMLP / forwardMLP9 / forwardMLP10 and trainStepMLP /
    // 9 / 10 on the equivalent unpacked model (test/QBrainKernelEquiv.t.sol).
    // ------------------------------------------------------------------

    uint256 private constant LANE_SIGN = 0x8000800080008000800080008000800080008000800080008000800080008000;
    uint256 private constant LO16_OF32 = 0x0000ffff0000ffff0000ffff0000ffff0000ffff0000ffff0000ffff0000ffff;
    uint256 private constant ONE_OF32 = 0x0000000100000001000000010000000100000001000000010000000100000001;
    uint256 private constant W1_WORDS = 73; // W1 rows 0..71 + b1

    /// (OUT, b2 offset) of MLP kind 2 / 3 / 4.
    function outOf(uint8 kind) internal pure returns (uint256 out, uint256 offB2) {
        if (kind == 2) return (OUT, OFF_B2);
        if (kind == 3) return (OUT9, OFF9_B2);
        return (OUT10, OFF10_B2);
    }

    /// Hybrid forward: h from the packed W1 rows `w` (+ b1 word), leaky ReLU,
    /// q[a] = (W2col_a . h) >> 15 + b2[a] from the unpacked model `m`. `q` / `h`
    /// are memory pointers to int256[out] / int256[16] scratch.
    function forwardP(uint256[] memory w, int256[] memory m, uint256[] memory active, uint256 q, uint256 h, uint256 out, uint256 offB2)
        internal
        pure
    {
        assembly ("memory-safe") {
            let wData := add(w, 0x20)
            let t := xor(mload(add(wData, 2304)), LANE_SIGN) // word 72 = b1
            let accE := and(t, LO16_OF32)
            let accO := and(shr(16, t), LO16_OF32)
            let ap := add(active, 0x20)
            let aEnd := add(ap, shl(5, mload(active)))
            for {} lt(ap, aEnd) { ap := add(ap, 0x20) } {
                t := xor(mload(add(wData, shl(5, mload(ap)))), LANE_SIGN)
                accE := add(accE, and(t, LO16_OF32))
                accO := add(accO, and(shr(16, t), LO16_OF32))
            }
            let bias := shl(15, add(mload(active), 1)) // rows x 32768
            for { let k := 0 } lt(k, 8) { k := add(k, 1) } {
                let e := sub(and(shr(shl(5, k), accE), 0xffffffff), bias)
                if slt(e, 0) { e := sdiv(e, 8) } // leaky ReLU 1/8
                mstore(add(h, shl(6, k)), e) // h[2k]
                let o := sub(and(shr(shl(5, k), accO), 0xffffffff), bias)
                if slt(o, 0) { o := sdiv(o, 8) }
                mstore(add(h, add(shl(6, k), 0x20)), o) // h[2k+1]
            }
            // Output layer on the SPREAD W2 (see kernelWords): per unit j one
            // multiply per 4 actions — lane (j, a) holds W2[j][a] + 2^15 in 64
            // bits, times hb_j = h_j + 2^20 (>= 0: |h| < 2^20). Exactly
            //   lane_a = sum_j W2[j][a]*h_j + 2^20*colsum_a + 2^15*sum_j h_j + 16*2^35
            // (every term < 2^41: no carry crosses a 64-bit lane), so the
            // reference's sum_j W2[j][a]*h_j is recovered exactly.
            let g := shr(2, add(out, 3))
            let sp := add(wData, 2336) // word 73
            let accs := mload(0x40) // scratch: g accumulators (not allocated)
            for { let k := 0 } lt(k, g) { k := add(k, 1) } { mstore(add(accs, shl(5, k)), 0) }
            let hsum := 0
            for { let j := 0 } lt(j, 16) { j := add(j, 1) } {
                let hj := mload(add(h, shl(5, j)))
                hsum := add(hsum, hj)
                let hb := add(hj, 0x100000)
                for { let k := 0 } lt(k, g) { k := add(k, 1) } {
                    let ap2 := add(accs, shl(5, k))
                    mstore(ap2, add(mload(ap2), mul(mload(sp), hb)))
                    sp := add(sp, 0x20)
                }
            }
            // sp now points at the colsum words
            let corr := add(shl(15, hsum), 0x8000000000) // 2^15*sum h + 16*2^35 (= 2^39)
            let b2p := add(add(m, 0x20), shl(5, offB2))
            for { let a := 0 } lt(a, out) { a := add(a, 1) } {
                let lane := and(shr(shl(6, and(a, 3)), mload(add(accs, shl(3, and(a, not(3)))))), 0xffffffffffffffff)
                let dot := sub(sub(lane, shl(20, mload(add(sp, shl(5, a))))), corr)
                mstore(add(q, shl(5, a)), add(sar(15, dot), mload(add(b2p, shl(5, a)))))
            }
        }
    }

    /// The v1 KERNEL WORDS of an MLP brain (Car.modelW): words 0..72 = the
    /// stored packed W1 rows + b1 (16 int16 lanes / word, untouched); then the
    /// SPREAD W2 — for unit j and action group k (4 actions), word
    /// 73 + j*G + k holds W2[j][4k+l] + 2^15 in 64-bit lane l (G = ceil(out/4));
    /// then colsum_a = sum_j W2[j][a] (int256) at 73 + 16*G + a. Built from the
    /// stored words + the unpacked model at race setup; forwardP reads it, the
    /// learner keeps it in step with every W2 bump.
    function kernelWords(uint256[] memory words, int256[] memory m, uint8 kind) internal pure returns (uint256[] memory kw) {
        (uint256 out,) = outOf(kind);
        uint256 g = (out + 3) / 4;
        kw = new uint256[](73 + 16 * g + out);
        assembly ("memory-safe") {
            let src := add(words, 0x20)
            let dst := add(kw, 0x20)
            for { let i := 0 } lt(i, 73) { i := add(i, 1) } { mstore(add(dst, shl(5, i)), mload(add(src, shl(5, i)))) }
            let w2 := add(add(m, 0x20), 37376) // OFF_W2
            let sp := add(dst, 2336)
            let cs := add(sp, shl(9, g)) // 16 * g words later
            for { let j := 0 } lt(j, 16) { j := add(j, 1) } {
                for { let a := 0 } lt(a, out) { a := add(a, 1) } {
                    let v := mload(add(w2, shl(5, add(mul(j, out), a))))
                    let p := add(sp, shl(5, add(mul(j, g), shr(2, a))))
                    mstore(p, or(mload(p), shl(shl(6, and(a, 3)), add(v, 32768))))
                    let c := add(cs, shl(5, a))
                    mstore(c, add(mload(c), v))
                }
            }
        }
    }

    /// Typed forwardP entries: == forwardMLP / forwardMLP9 / forwardMLP10 on the
    /// equivalent unpacked model (the race path; `w` = Car.modelW).
    function forwardP4(uint256[] memory w, int256[] memory m, uint256[] memory active, int256[4] memory q, int256[16] memory h)
        internal
        pure
    {
        uint256 qp;
        uint256 hp;
        assembly ("memory-safe") {
            qp := q
            hp := h
        }
        forwardP(w, m, active, qp, hp, OUT, OFF_B2);
    }

    /// kind 3 / kind 4 race-path forward into a 10-wide row (kind 3 fills
    /// q[0..8] — q[9] is left untouched; == forwardMLP9 / forwardMLP10).
    function forwardPV(
        uint256[] memory w,
        int256[] memory m,
        uint256[] memory active,
        int256[10] memory q,
        int256[16] memory h,
        uint8 kind
    ) internal pure {
        uint256 qp;
        uint256 hp;
        assembly ("memory-safe") {
            qp := q
            hp := h
        }
        if (kind == 3) forwardP(w, m, active, qp, hp, OUT9, OFF9_B2);
        else forwardP(w, m, active, qp, hp, OUT10, OFF10_B2);
    }

    /// Hybrid TD step for MLP kinds 2/3/4: trainStepMLP (kind 2), trainStepMLP9
    /// (kind 3, incl. the masked verb-sense rows and the lower-bound JUMP target
    /// `ret`) and trainStepMLP10 (kind 4), with W1 in the packed words `w` and
    /// W2 in `m`. `q` / `h` are scratch pointers (int256[out] / int256[16]).
    function trainStepP(
        uint256[] memory w,
        int256[] memory m,
        uint8 kind,
        uint256[] memory active,
        uint8 action,
        int256 reward,
        bool terminal,
        uint256[] memory nextActive,
        uint32 alphaPpm,
        uint256 q,
        uint256 h,
        uint16 mask,
        int256 ret
    ) internal pure {
        (uint256 out, uint256 offB2) = outOf(kind);
        bool maskedOut = mask != 0 && (mask & (uint16(1) << action)) == 0;
        // masked-out: kinds 2 / 4 train nothing; kind 3 trains only its verb-sense
        // rows, and only when one is active (the reference's forwards are scratch)
        if (maskedOut && (kind != 3 || !_anyVerb(active))) return;
        int256 target = reward * QSCALE_MLP * SUB;
        // the bootstrap forward (next state; skipped at the terminal step) then
        // the current state's — ONE forwardPU call site (code size)
        for (uint256 pass = terminal ? 1 : 0; pass < 2; pass++) {
            forwardPU(w, m, pass == 0 ? nextActive : active, q, h, out, offB2);
            if (pass == 0) {
                int256 mx;
                assembly ("memory-safe") {
                    mx := mload(q)
                    for { let a := 1 } lt(a, out) { a := add(a, 1) } {
                        let v := mload(add(q, shl(5, a)))
                        if sgt(v, mx) { mx := v }
                    }
                }
                target += (GAMMA_PPM * mx) / 1e6;
            }
        }
        int256 qa;
        {
            bool oob = action >= out;
            assembly ("memory-safe") {
                if oob { // the reference's q[action] bounds check: Panic(0x32)
                    mstore(0, shl(224, 0x4e487b71))
                    mstore(4, 0x32)
                    revert(0, 0x24)
                }
                qa := mload(add(q, shl(5, action)))
            }
        }
        unchecked {
            int256 upd;
            int256 delta;
            uint256 mode;
            int256 clampW2 = STEP_CLAMP * SUB;
            int256 clampW1;
            if (maskedOut) {
                // kind 3 _senseRowsOnly: verb rows only, fixed W2 column, masked clamp
                delta = target - qa;
                mode = W1_SENSE_ONLY;
                clampW2 = 0;
                clampW1 = int256(4) * STEP_CLAMP * SUB;
            } else {
                bool frozen = mask != 0;
                if (kind == 3 && frozen && action == 8 && ret > target) target = ret; // lower-bound JUMP target
                delta = target - qa;
                upd = (int256(uint256(alphaPpm)) * delta) / 1e6;
                if (kind == 2) {
                    mode = frozen ? W1_NONE : W1_ALL;
                } else {
                    if (frozen) upd *= 8; // MASKED-ALPHA x8
                    clampW2 = (frozen ? int256(4) * STEP_CLAMP : STEP_CLAMP) * SUB; // MASKED-STEP CLAMP x4
                    clampW1 = clampW2;
                    mode = frozen ? (kind == 3 ? W1_VERB : W1_VERB_DODGE) : W1_ALL;
                }
            }
            _tdUpdPU(w, m, active, action, upd, delta, h, out, alphaPpm, mode, clampW2, clampW1);
        }
    }

    /// _tdUpd with W1 in packed words (implemented UNROLLED as _tdUpdPU below).
    /// Per unit j in order: w2 = W2[j][action] (pre-update) in `m`, its bump
    /// (skipped in W1_SENSE_ONLY) kept in step in the kernel words' spread lane
    /// and colsum, then unit j's clamped W1 step s_j (hupd / vupd exactly as
    /// _tdUpd, 0 when skipped) goes into lane j of a step vector. The vector is
    /// then added to every selected active row with a per-lane saturating add
    /// (8 x 32-bit lanes: biased x + s + 65536 in 61440..135167, no carry out of
    /// a lane; >= 2^17 saturates to 65535, < 2^16 to 0) — W1 lanes are
    /// independent and W1 / W2 disjoint, so this equals the reference's
    /// j-outer / row-inner bump order (a duplicated row gets the vector twice,
    /// lane by lane the same as two sequential bumps).

    /// forwardP, UNROLLED (learner only — QRulesV1 keeps the compact loop form
    /// for code size): the same row sums, the same per-unit unpack / leaky ReLU
    /// and the same spread-W2 dot products, straight-line per hidden unit. The
    /// blocks between the GEN markers are generated by
    /// scripts/gen-qbrain-unroll.py — edit the generator, not the expansion.
    /// trainStepP calls it from ONE site (a two-pass loop) so it is emitted once.
    function forwardPU(uint256[] memory w, int256[] memory m, uint256[] memory active, uint256 q, uint256 h, uint256 out, uint256 offB2)
        internal
        pure
    {
        assembly ("memory-safe") {
            let wData := add(w, 0x20)
            let t := xor(mload(add(wData, 2304)), LANE_SIGN) // word 72 = b1
            let accE := and(t, LO16_OF32)
            let accO := and(shr(16, t), LO16_OF32)
            let ap := add(active, 0x20)
            let aEnd := add(ap, shl(5, mload(active)))
            for {} lt(ap, aEnd) { ap := add(ap, 0x20) } {
                t := xor(mload(add(wData, shl(5, mload(ap)))), LANE_SIGN)
                accE := add(accE, and(t, LO16_OF32))
                accO := add(accO, and(shr(16, t), LO16_OF32))
            }
            let bias := shl(15, add(mload(active), 1)) // rows x 32768
            // <<GEN-FWD>>
            {
                let e := sub(and(shr(0, accE), 0xffffffff), bias)
                if slt(e, 0) { e := sdiv(e, 8) }
                mstore(add(h, 0), e)
                let o := sub(and(shr(0, accO), 0xffffffff), bias)
                if slt(o, 0) { o := sdiv(o, 8) }
                mstore(add(h, 32), o)
            }
            {
                let e := sub(and(shr(32, accE), 0xffffffff), bias)
                if slt(e, 0) { e := sdiv(e, 8) }
                mstore(add(h, 64), e)
                let o := sub(and(shr(32, accO), 0xffffffff), bias)
                if slt(o, 0) { o := sdiv(o, 8) }
                mstore(add(h, 96), o)
            }
            {
                let e := sub(and(shr(64, accE), 0xffffffff), bias)
                if slt(e, 0) { e := sdiv(e, 8) }
                mstore(add(h, 128), e)
                let o := sub(and(shr(64, accO), 0xffffffff), bias)
                if slt(o, 0) { o := sdiv(o, 8) }
                mstore(add(h, 160), o)
            }
            {
                let e := sub(and(shr(96, accE), 0xffffffff), bias)
                if slt(e, 0) { e := sdiv(e, 8) }
                mstore(add(h, 192), e)
                let o := sub(and(shr(96, accO), 0xffffffff), bias)
                if slt(o, 0) { o := sdiv(o, 8) }
                mstore(add(h, 224), o)
            }
            {
                let e := sub(and(shr(128, accE), 0xffffffff), bias)
                if slt(e, 0) { e := sdiv(e, 8) }
                mstore(add(h, 256), e)
                let o := sub(and(shr(128, accO), 0xffffffff), bias)
                if slt(o, 0) { o := sdiv(o, 8) }
                mstore(add(h, 288), o)
            }
            {
                let e := sub(and(shr(160, accE), 0xffffffff), bias)
                if slt(e, 0) { e := sdiv(e, 8) }
                mstore(add(h, 320), e)
                let o := sub(and(shr(160, accO), 0xffffffff), bias)
                if slt(o, 0) { o := sdiv(o, 8) }
                mstore(add(h, 352), o)
            }
            {
                let e := sub(and(shr(192, accE), 0xffffffff), bias)
                if slt(e, 0) { e := sdiv(e, 8) }
                mstore(add(h, 384), e)
                let o := sub(and(shr(192, accO), 0xffffffff), bias)
                if slt(o, 0) { o := sdiv(o, 8) }
                mstore(add(h, 416), o)
            }
            {
                let e := sub(and(shr(224, accE), 0xffffffff), bias)
                if slt(e, 0) { e := sdiv(e, 8) }
                mstore(add(h, 448), e)
                let o := sub(and(shr(224, accO), 0xffffffff), bias)
                if slt(o, 0) { o := sdiv(o, 8) }
                mstore(add(h, 480), o)
            }
            let sp := add(wData, 2336) // word 73: the spread W2
            let hsum := 0
            let a0 := 0
            let a1 := 0
            let a2 := 0
            switch out
            case 4 {
                { // unit 0
                    let hj := mload(add(h, 0))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 0)), hb))
                }
                { // unit 1
                    let hj := mload(add(h, 32))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 32)), hb))
                }
                { // unit 2
                    let hj := mload(add(h, 64))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 64)), hb))
                }
                { // unit 3
                    let hj := mload(add(h, 96))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 96)), hb))
                }
                { // unit 4
                    let hj := mload(add(h, 128))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 128)), hb))
                }
                { // unit 5
                    let hj := mload(add(h, 160))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 160)), hb))
                }
                { // unit 6
                    let hj := mload(add(h, 192))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 192)), hb))
                }
                { // unit 7
                    let hj := mload(add(h, 224))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 224)), hb))
                }
                { // unit 8
                    let hj := mload(add(h, 256))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 256)), hb))
                }
                { // unit 9
                    let hj := mload(add(h, 288))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 288)), hb))
                }
                { // unit 10
                    let hj := mload(add(h, 320))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 320)), hb))
                }
                { // unit 11
                    let hj := mload(add(h, 352))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 352)), hb))
                }
                { // unit 12
                    let hj := mload(add(h, 384))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 384)), hb))
                }
                { // unit 13
                    let hj := mload(add(h, 416))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 416)), hb))
                }
                { // unit 14
                    let hj := mload(add(h, 448))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 448)), hb))
                }
                { // unit 15
                    let hj := mload(add(h, 480))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 480)), hb))
                }
                sp := add(sp, 512)
            }
            default {
                { // unit 0
                    let hj := mload(add(h, 0))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 0)), hb))
                    a1 := add(a1, mul(mload(add(sp, 32)), hb))
                    a2 := add(a2, mul(mload(add(sp, 64)), hb))
                }
                { // unit 1
                    let hj := mload(add(h, 32))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 96)), hb))
                    a1 := add(a1, mul(mload(add(sp, 128)), hb))
                    a2 := add(a2, mul(mload(add(sp, 160)), hb))
                }
                { // unit 2
                    let hj := mload(add(h, 64))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 192)), hb))
                    a1 := add(a1, mul(mload(add(sp, 224)), hb))
                    a2 := add(a2, mul(mload(add(sp, 256)), hb))
                }
                { // unit 3
                    let hj := mload(add(h, 96))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 288)), hb))
                    a1 := add(a1, mul(mload(add(sp, 320)), hb))
                    a2 := add(a2, mul(mload(add(sp, 352)), hb))
                }
                { // unit 4
                    let hj := mload(add(h, 128))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 384)), hb))
                    a1 := add(a1, mul(mload(add(sp, 416)), hb))
                    a2 := add(a2, mul(mload(add(sp, 448)), hb))
                }
                { // unit 5
                    let hj := mload(add(h, 160))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 480)), hb))
                    a1 := add(a1, mul(mload(add(sp, 512)), hb))
                    a2 := add(a2, mul(mload(add(sp, 544)), hb))
                }
                { // unit 6
                    let hj := mload(add(h, 192))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 576)), hb))
                    a1 := add(a1, mul(mload(add(sp, 608)), hb))
                    a2 := add(a2, mul(mload(add(sp, 640)), hb))
                }
                { // unit 7
                    let hj := mload(add(h, 224))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 672)), hb))
                    a1 := add(a1, mul(mload(add(sp, 704)), hb))
                    a2 := add(a2, mul(mload(add(sp, 736)), hb))
                }
                { // unit 8
                    let hj := mload(add(h, 256))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 768)), hb))
                    a1 := add(a1, mul(mload(add(sp, 800)), hb))
                    a2 := add(a2, mul(mload(add(sp, 832)), hb))
                }
                { // unit 9
                    let hj := mload(add(h, 288))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 864)), hb))
                    a1 := add(a1, mul(mload(add(sp, 896)), hb))
                    a2 := add(a2, mul(mload(add(sp, 928)), hb))
                }
                { // unit 10
                    let hj := mload(add(h, 320))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 960)), hb))
                    a1 := add(a1, mul(mload(add(sp, 992)), hb))
                    a2 := add(a2, mul(mload(add(sp, 1024)), hb))
                }
                { // unit 11
                    let hj := mload(add(h, 352))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 1056)), hb))
                    a1 := add(a1, mul(mload(add(sp, 1088)), hb))
                    a2 := add(a2, mul(mload(add(sp, 1120)), hb))
                }
                { // unit 12
                    let hj := mload(add(h, 384))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 1152)), hb))
                    a1 := add(a1, mul(mload(add(sp, 1184)), hb))
                    a2 := add(a2, mul(mload(add(sp, 1216)), hb))
                }
                { // unit 13
                    let hj := mload(add(h, 416))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 1248)), hb))
                    a1 := add(a1, mul(mload(add(sp, 1280)), hb))
                    a2 := add(a2, mul(mload(add(sp, 1312)), hb))
                }
                { // unit 14
                    let hj := mload(add(h, 448))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 1344)), hb))
                    a1 := add(a1, mul(mload(add(sp, 1376)), hb))
                    a2 := add(a2, mul(mload(add(sp, 1408)), hb))
                }
                { // unit 15
                    let hj := mload(add(h, 480))
                    hsum := add(hsum, hj)
                    let hb := add(hj, 0x100000)
                    a0 := add(a0, mul(mload(add(sp, 1440)), hb))
                    a1 := add(a1, mul(mload(add(sp, 1472)), hb))
                    a2 := add(a2, mul(mload(add(sp, 1504)), hb))
                }
                sp := add(sp, 1536)
            }
            // <</GEN-FWD>>
            // sp now points at the colsum words
            let corr := add(shl(15, hsum), 0x8000000000) // 2^15*sum h + 16*2^35 (= 2^39)
            let b2p := add(add(m, 0x20), shl(5, offB2))
            for { let a := 0 } lt(a, out) { a := add(a, 1) } {
                let acc := a0
                if eq(shr(2, a), 1) { acc := a1 }
                if eq(shr(2, a), 2) { acc := a2 }
                let lane := and(shr(shl(6, and(a, 3)), acc), 0xffffffffffffffff)
                let dot := sub(sub(lane, shl(20, mload(add(sp, shl(5, a))))), corr)
                mstore(add(q, shl(5, a)), add(sar(15, dot), mload(add(b2p, shl(5, a)))))
            }
        }
    }

    /// _tdUpdP's weight updates (see its doc above). W1_ALL — every full-TD
    /// step of every kind — runs UNROLLED per hidden unit (generated block);
    /// the masked modes (W1_NONE / W1_VERB / W1_VERB_DODGE / W1_SENSE_ONLY,
    /// rare per race) run the compact per-unit loop. One call site.
    function _tdUpdPU(
        uint256[] memory w,
        int256[] memory m,
        uint256[] memory active,
        uint256 action,
        int256 upd,
        int256 delta,
        uint256 h,
        uint256 out,
        uint32 alphaPpm,
        uint256 w1Mode,
        int256 clampW2,
        int256 clampW1
    ) private pure {
        assembly ("memory-safe") {
            function clampS(step, c) -> r {
                r := step
                if sgt(r, c) { r := c }
                if slt(r, sub(0, c)) { r := sub(0, c) }
            }
            // 8 x 32-bit lanes: xh = biased int16 (0..65535), sh = step + 65536
            function satAdd(xh, sh) -> r {
                let l := add(xh, sh) // 61440 .. 135167, no carry out of a lane
                let b17 := and(shr(17, l), ONE_OF32) // >= 2^17: saturate to 65535
                let normal := and(and(shr(16, l), ONE_OF32), xor(b17, ONE_OF32))
                r := or(and(and(l, LO16_OF32), mul(normal, 0xffff)), mul(b17, 0xffff))
            }
            let alpha := alphaPpm
            let w2p := add(add(m, 0x20), shl(5, add(1168, action))) // OFF_W2 + action
            let stride := shl(5, out)
            let sE := 0
            let sO := 0
            let any := 0
            // kernel words: spread lane (j, action) at word 73 + j*G + action/4,
            // lane action%4 (64 bits); colsum_action at word 73 + 16*G + action
            let gW := shr(2, add(out, 3))
            let spStride := shl(5, gW)
            let laneSh := shl(6, and(action, 3))
            let spp := add(add(w, 0x20), shl(5, add(73, shr(2, action))))
            let csp := add(add(w, 0x20), shl(5, add(add(73, shl(4, gW)), action)))
            switch w1Mode
            case 0 {
                // <<GEN-TDUPD>>
                { // unit 0
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 0))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sE := or(sE, shl(0, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 1
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 32))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sO := or(sO, shl(0, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 2
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 64))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sE := or(sE, shl(32, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 3
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 96))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sO := or(sO, shl(32, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 4
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 128))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sE := or(sE, shl(64, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 5
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 160))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sO := or(sO, shl(64, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 6
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 192))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sE := or(sE, shl(96, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 7
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 224))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sO := or(sO, shl(96, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 8
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 256))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sE := or(sE, shl(128, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 9
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 288))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sO := or(sO, shl(128, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 10
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 320))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sE := or(sE, shl(160, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 11
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 352))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sO := or(sO, shl(160, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 12
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 384))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sE := or(sE, shl(192, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 13
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 416))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sO := or(sO, shl(192, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 14
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 448))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sE := or(sE, shl(224, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                { // unit 15
                    let w2 := mload(w2p)
                    let hj := mload(add(h, 480))
                    let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                    if iszero(eq(v, w2)) {
                        mstore(w2p, v)
                        let d := sub(v, w2)
                        mstore(spp, add(mload(spp), shl(laneSh, d)))
                        mstore(csp, add(mload(csp), d))
                    }
                    let g := sdiv(mul(alpha, sar(11, mul(delta, w2))), 1000000)
                    if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                    g := clampS(g, 1024)
                    if g { any := 1 }
                    sO := or(sO, shl(224, add(g, 65536)))
                }
                w2p := add(w2p, stride)
                spp := add(spp, spStride)
                // <</GEN-TDUPD>>
            }
            default {
                let c1 := clampW1
                for { let j := 0 } lt(j, 16) { j := add(j, 1) } {
                    let w2 := mload(w2p)
                    let hj := mload(add(h, shl(5, j)))
                    if iszero(eq(w1Mode, 4)) {
                        let v := add(w2, clampS(sar(15, mul(upd, hj)), clampW2))
                        if sgt(v, 32767) { v := 32767 }
                        if slt(v, sub(0, 32768)) { v := sub(0, 32768) }
                        if iszero(eq(v, w2)) {
                            mstore(w2p, v)
                            let d := sub(v, w2)
                            mstore(spp, add(mload(spp), shl(laneSh, d))) // lane holds w + 2^15 > 0: no borrow
                            mstore(csp, add(mload(csp), d))
                        }
                    }
                    w2p := add(w2p, stride)
                    spp := add(spp, spStride)
                    if gt(w1Mode, 1) { // W1_VERB / W1_VERB_DODGE / W1_SENSE_ONLY (W1_NONE: no W1 step)
                        let g := sdiv(mul(8, mul(alpha, sar(11, mul(delta, w2)))), 1000000)
                        if iszero(sgt(hj, 0)) { g := sdiv(g, 8) }
                        g := clampS(g, c1)
                        if g { any := 1 }
                        let lane := add(g, 65536)
                        switch and(j, 1)
                        case 0 { sE := or(sE, shl(shl(4, j), lane)) } // even j: 32-bit lane j/2
                        default { sO := or(sO, shl(shl(4, sub(j, 1)), lane)) } // odd j: lane (j-1)/2
                    }
                }
            }
            if any {
                let wData := add(w, 0x20)
                let ap := add(active, 0x20)
                let aEnd := add(ap, shl(5, mload(active)))
                let all := iszero(w1Mode)
                let dodge := eq(w1Mode, 3)
                for {} lt(ap, aEnd) { ap := add(ap, 0x20) } {
                    let c := mload(ap)
                    // W1_ALL: every row; else verb-sense cols 28..32 (+ col 56 for kind 4)
                    if or(all, or(and(iszero(lt(c, 28)), iszero(gt(c, 32))), and(dodge, eq(c, 56)))) {
                        let p := add(wData, shl(5, c))
                        let x := xor(mload(p), LANE_SIGN)
                        let rE := satAdd(and(x, LO16_OF32), sE)
                        let rO := satAdd(and(shr(16, x), LO16_OF32), sO)
                        mstore(p, xor(or(rE, shl(16, rO)), LANE_SIGN))
                    }
                }
            }
        }
    }

    /// Hybrid flush: storage words 0..72 = the packed W1 rows + b1 as trained,
    /// words 73.. = W2 / b2 repacked (clamped) from the model — bit for bit
    /// `flush` of the equivalent unpacked model.
    function flushP(uint256[] storage dst, uint256[] memory w, int256[] memory m, uint8 kind) internal {
        (uint256 nParams, uint256 nWords) = paramsOf(kind);
        require(dst.length == nWords, "brain uninit");
        assembly ("memory-safe") {
            mstore(0x00, dst.slot)
            let dataSlot := keccak256(0x00, 0x20)
            let wData := add(w, 0x20)
            for { let i := 0 } lt(i, 73) { i := add(i, 1) } {
                sstore(add(dataSlot, i), mload(add(wData, shl(5, i))))
            }
            let p := add(add(m, 0x20), 37376) // param 1168 = word 73 lane 0
            let end := add(add(m, 0x20), shl(5, nParams))
            for { let i := 73 } lt(i, nWords) { i := add(i, 1) } {
                let word := 0
                for { let shift := 0 } and(lt(shift, 256), lt(p, end)) { shift := add(shift, 16) } {
                    let v := mload(p)
                    if sgt(v, 32767) { v := 32767 }
                    if slt(v, not(32767)) { v := not(32767) }
                    word := or(word, shl(shift, and(v, 0xffff)))
                    p := add(p, 0x20)
                }
                sstore(add(dataSlot, i), word)
            }
        }
    }

    // ------------------------------------------------------------------
    // breeding — weight-space crossover is meaningless (permutation
    // symmetry), so NN breeding is UNIT-GRANULAR: the child takes whole
    // hidden neurons (MLP) or whole input columns (linear) from one parent
    // or the other, then mutates. Deterministic in (parents, seed), same
    // spirit as the tabular row crossover.
    // ------------------------------------------------------------------

    function breed(
        int256[] memory a,
        int256[] memory b,
        uint8 kind,
        uint32 seed,
        uint8 mutatePct
    ) internal pure returns (int256[] memory child) {
        if (kind == 1) return _breedLinear(a, b, seed, mutatePct);
        if (kind == 2) return _breedMLP(a, b, seed, mutatePct);
        if (kind == 3) return _breedMLP9(a, b, seed, mutatePct);
        return _breedMLP10(a, b, seed, mutatePct);
    }

    /// PROMOTE (research/p3-staging.md S2): grow a converged kind-2 movement
    /// brain into a kind-3 (strafe-fire/JUMP) bud. W1 copied VERBATIM, the four
    /// movement W2 columns copied into the 9-wide layout, the five new columns
    /// (strafe-fire 4..7, JUMP 8) and every bias ZERO. Movement argmax is
    /// preserved EXACTLY: for a<4, q[a] = (W2col_a . h)>>15 + 0 is byte-identical
    /// to the kind-2 forward pass (same W1 => same h; same movement columns; b2
    /// zero on both). Only the new columns are added, at 0.
    /// (A fire-column init — fire columns born as copies of the movement
    /// columns — was measured and RETIRED, research/campaign-trials.md §22.9:
    /// untolled, an untrained bud inherits shooting (25/30 untrained W4 buds
    /// certified through the gate); tolled so the verb stays learned, it no
    /// longer beats the zero init on W4.)
    function promote(int256[] memory src2) internal pure returns (int256[] memory dst) {
        dst = new int256[](MLP9_PARAMS);
        unchecked {
            for (uint256 i; i < OFF_B1; ++i) dst[i] = src2[i]; // W1 (0..1151)
            for (uint256 j; j < HID; ++j) {
                for (uint256 a; a < 4; ++a) {
                    dst[OFF9_W2 + j * OUT9 + a] = src2[OFF_W2 + j * OUT + a];
                }
                // columns 4..8 (strafe-fire, JUMP) stay 0
            }
            // b1, b2 stay 0
        }
    }

    /// PROMOTE3->4 (S-DM2): grow a converged kind-3 shooter into a kind-4
    /// (dodge-capable) bud. W1 copied VERBATIM, the nine kind-3 action W2 columns
    /// (movement 0..3, strafe-fire 4..7, JUMP 8) copied into the 10-wide layout,
    /// the new DODGE column 9 and every bias ZERO. Every kind-3 argmax is
    /// preserved EXACTLY (same W1 => same h; same columns 0..8; b2 zero on both);
    /// only column 9 is added, at 0, so the dodge verb starts inert and trains in.
    function promote3to4(int256[] memory src3) internal pure returns (int256[] memory dst) {
        dst = new int256[](MLP10_PARAMS);
        unchecked {
            for (uint256 i; i < OFF9_B1; ++i) dst[i] = src3[i]; // W1 (0..1151)
            for (uint256 j; j < HID; ++j) {
                for (uint256 a; a < OUT9; ++a) {
                    dst[OFF10_W2 + j * OUT10 + a] = src3[OFF9_W2 + j * OUT9 + a];
                }
                // column 9 (DODGE) stays 0
            }
            // b1, b2 stay 0
        }
    }

    // ------------------------------------------------------------------
    // EXTENSIBLE ACTION HEADS (rules-modules design, research/rules-modules.md)
    // An MLP brain is a TRUNK (W1: N_IN x HID, b1: HID) plus an ACTION HEAD
    // (W2: HID x out, b2: out); the only thing that distinguishes kinds 2/3/4
    // is the head width `out` (4 / 9 / 10). The layout is therefore fully
    // described by `out` — mlpParams(out) — and PROMOTE generalizes to "copy
    // the trunk + every existing head column, add new columns at ZERO", which
    // preserves every existing argmax exactly (the 2->3 / 3->4 proofs above).
    // A future rules version that adds an action column registers a new kind
    // with its width in BrainStore (data, not code) and promotes brains into it.
    // ------------------------------------------------------------------

    /// Param count of an MLP brain with an `out`-wide action head.
    function mlpParams(uint256 out) internal pure returns (uint256) {
        return N_IN * HID + HID + HID * out + out;
    }

    /// Generic PROMOTE: trunk (W1) copied VERBATIM, head columns 0..fromOut-1
    /// copied into the toOut-wide layout, new columns fromOut..toOut-1 and every
    /// bias ZERO. promoteHeads(src, 4, 9) == promote(src) and
    /// promoteHeads(src, 9, 10) == promote3to4(src), element for element.
    function promoteHeads(int256[] memory src, uint256 fromOut, uint256 toOut)
        internal pure returns (int256[] memory dst)
    {
        require(toOut > fromOut && src.length == mlpParams(fromOut), "heads");
        dst = new int256[](mlpParams(toOut));
        uint256 w2From = N_IN * HID + HID;
        unchecked {
            for (uint256 i; i < N_IN * HID; ++i) dst[i] = src[i]; // trunk W1
            for (uint256 j; j < HID; ++j) {
                for (uint256 a; a < fromOut; ++a) {
                    dst[w2From + j * toOut + a] = src[w2From + j * fromOut + a];
                }
            }
            // b1, new head columns, b2 stay 0
        }
    }

    function _breedLinear(int256[] memory a, int256[] memory b, uint32 seed, uint8 mutatePct)
        private
        pure
        returns (int256[] memory child)
    {
        child = new int256[](LIN_PARAMS);
        unchecked {
            for (uint256 i; i < N_IN; ++i) {
                int256[] memory src = _roll(seed, uint32(i), 2) == 0 ? a : b;
                for (uint256 k; k < 4; ++k) {
                    child[i * 4 + k] = src[i * 4 + k];
                }
                _maybeMutate(child, i * 4, 4, seed, uint32(i), mutatePct);
            }
            for (uint256 k; k < 4; ++k) {
                child[OFF_LB + k] = (_roll(seed, uint32(1000 + k), 2) == 0 ? a : b)[OFF_LB + k];
            }
        }
    }

    function _breedMLP(int256[] memory a, int256[] memory b, uint32 seed, uint8 mutatePct)
        private
        pure
        returns (int256[] memory child)
    {
        child = new int256[](MLP_PARAMS);
        unchecked {
            for (uint256 j; j < HID; ++j) {
                // whole hidden unit j: its W1 column, b1[j], its W2 row
                int256[] memory src = _roll(seed, uint32(j), 2) == 0 ? a : b;
                for (uint256 i; i < N_IN; ++i) {
                    child[i * HID + j] = src[i * HID + j];
                }
                child[OFF_B1 + j] = src[OFF_B1 + j];
                for (uint256 k; k < 4; ++k) {
                    child[OFF_W2 + j * 4 + k] = src[OFF_W2 + j * 4 + k];
                }
                // mutation: with p=mutatePct%, nudge one of this unit's W2
                // outputs by +-10 int8-equivalents (x SUB in Q8.8 lanes)
                _maybeMutate16(child, OFF_W2 + j * 4, 4, seed, uint32(100 + j), mutatePct);
            }
            for (uint256 k; k < 4; ++k) {
                child[OFF_B2 + k] = (_roll(seed, uint32(2000 + k), 2) == 0 ? a : b)[OFF_B2 + k];
            }
        }
    }

    /// kind-3 (OUT=9) breeding — same unit-granular crossover as _breedMLP:
    /// each child hidden unit is taken WHOLE (its W1 column, b1, and full 9-wide
    /// W2 row) from one parent, then one of the 9 W2 outputs may mutate. All
    /// action columns (movement + strafe-fire + JUMP) travel together per neuron.
    function _breedMLP9(int256[] memory a, int256[] memory b, uint32 seed, uint8 mutatePct)
        private
        pure
        returns (int256[] memory child)
    {
        child = new int256[](MLP9_PARAMS);
        unchecked {
            for (uint256 j; j < HID; ++j) {
                int256[] memory src = _roll(seed, uint32(j), 2) == 0 ? a : b;
                for (uint256 i; i < N_IN; ++i) {
                    child[i * HID + j] = src[i * HID + j];
                }
                child[OFF9_B1 + j] = src[OFF9_B1 + j];
                for (uint256 k; k < OUT9; ++k) {
                    child[OFF9_W2 + j * OUT9 + k] = src[OFF9_W2 + j * OUT9 + k];
                }
                _maybeMutate16(child, OFF9_W2 + j * OUT9, OUT9, seed, uint32(100 + j), mutatePct);
            }
            for (uint256 k; k < OUT9; ++k) {
                child[OFF9_B2 + k] = (_roll(seed, uint32(2000 + k), 2) == 0 ? a : b)[OFF9_B2 + k];
            }
        }
    }

    /// kind-4 (OUT=10) breeding — unit-granular crossover, same as _breedMLP9,
    /// widened to the 10-wide W2 row (all action columns, incl. DODGE, travel
    /// together per neuron).
    function _breedMLP10(int256[] memory a, int256[] memory b, uint32 seed, uint8 mutatePct)
        private
        pure
        returns (int256[] memory child)
    {
        child = new int256[](MLP10_PARAMS);
        unchecked {
            for (uint256 j; j < HID; ++j) {
                int256[] memory src = _roll(seed, uint32(j), 2) == 0 ? a : b;
                for (uint256 i; i < N_IN; ++i) {
                    child[i * HID + j] = src[i * HID + j];
                }
                child[OFF10_B1 + j] = src[OFF10_B1 + j];
                for (uint256 k; k < OUT10; ++k) {
                    child[OFF10_W2 + j * OUT10 + k] = src[OFF10_W2 + j * OUT10 + k];
                }
                _maybeMutate16(child, OFF10_W2 + j * OUT10, OUT10, seed, uint32(100 + j), mutatePct);
            }
            for (uint256 k; k < OUT10; ++k) {
                child[OFF10_B2 + k] = (_roll(seed, uint32(2000 + k), 2) == 0 ? a : b)[OFF10_B2 + k];
            }
        }
    }

    function _maybeMutate(
        int256[] memory m,
        uint256 base,
        uint256 span,
        uint32 seed,
        uint32 salt,
        uint8 mutatePct
    ) private pure {
        unchecked {
            if (mutatePct == 0) return;
            uint32 ms = uint32(uint256(keccak256(abi.encodePacked(seed ^ 0xBEEF, salt))));
            if (ms % 100 >= mutatePct) return;
            uint256 idx = base + ((ms >> 8) % span);
            int256 v = m[idx] + int256(uint256((ms >> 16) % 21)) - 10;
            if (v > 127) v = 127;
            else if (v < -128) v = -128;
            m[idx] = v;
        }
    }

    function _maybeMutate16(
        int256[] memory m,
        uint256 base,
        uint256 span,
        uint32 seed,
        uint32 salt,
        uint8 mutatePct
    ) private pure {
        unchecked {
            if (mutatePct == 0) return;
            uint32 ms = uint32(uint256(keccak256(abi.encodePacked(seed ^ 0xBEEF, salt))));
            if (ms % 100 >= mutatePct) return;
            uint256 idx = base + ((ms >> 8) % span);
            int256 v = m[idx] + (int256(uint256((ms >> 16) % 21)) - 10) * SUB;
            if (v > 32767) v = 32767;
            else if (v < -32768) v = -32768;
            m[idx] = v;
        }
    }

    function _roll(uint32 seed, uint32 salt, uint32 n) private pure returns (uint32) {
        return uint32(uint256(keccak256(abi.encodePacked(seed, salt)))) % n;
    }
}
