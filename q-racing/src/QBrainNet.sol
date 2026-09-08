// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// NEURAL BRAIN SPIKE (Stage 0) — research artifact, NOT wired into QRaceEngine.
//
// Question under measurement: can the tabular brain (QRaceEngine.qTable,
// packed int8[4] per visited state, <=2401 states) evolve into a small
// quantized MLP without blowing the 24M self-imposed race budget
// (test/TrackCeiling.t.sol)? This contract is the kernel that produces the
// three numbers everything else hinges on: gas per forward pass, gas per
// TD training step, and gas for full weight I/O (load + flush).
//
// Model — same sensor alphabet as the engine (stateHash/raceStateHash):
//   input   4 dirs (U D L R) x 7 flag values (Wall=0 Sticky=1 Boost=2
//           Finish=3 Normal=4 Opponent=5 Paint=6), one-hot -> 28 inputs,
//           exactly 4 hot. Layer 1 therefore needs no matmul: it is the sum
//           of 4 weight rows + bias.
//   hidden  16 neurons, ReLU
//   output  4 Q-values, one per action (same U D L R order as dirDelta)
//
// Storage: 532 int8 params (W1 448 + b1 16 + W2 64 + b2 4) packed 32/word
// into 17 CONTIGUOUS words — a whole brain is smaller than one 2401-state
// tabular brain, and fits a single MIP-8 4KB page ~7x over.
//
// Arithmetic: weights int8 [-128,127]; activations/Q int256 in memory.
// Q-values live in "q units" (unnormalized — used only for argmax and TD
// targets; calibration to the engine's int8 Q range is a Stage-1 concern).
// TD(0) mirrors applyQUpdates semantics: Q += alpha*(r + gamma*maxQ' - Q)
// with alphaPpm / GAMMA_PPM in ppm, updates clamped so the in-memory model
// never leaves the int8 envelope the flush would impose.
contract QBrainNet {
    uint256 internal constant HID = 16;
    uint256 internal constant OUT = 4;
    uint256 internal constant N_PARAMS = 532;
    uint256 internal constant N_WORDS = 17; // ceil(532/32)

    uint256 internal constant OFF_W1 = 0; // [input i][hidden j] -> i*HID + j
    uint256 internal constant OFF_B1 = 448;
    uint256 internal constant OFF_W2 = 464; // [hidden j][action a] -> j*OUT + a
    uint256 internal constant OFF_B2 = 528;

    int256 internal constant GAMMA_PPM = 900_000; // matches QRaceEngine
    int256 internal constant STEP_CLAMP = 32; // max per-param move per update

    uint256[N_WORDS] internal packedW;

    // ------------------------------------------------------------------
    // weight I/O
    // ------------------------------------------------------------------

    /// Seed small random weights in [-8,7] (brain-mint analogue).
    function initWeights(uint32 seed) external returns (uint256 gasUsed) {
        uint256 g0 = gasleft();
        unchecked {
            for (uint256 w; w < N_WORDS; ++w) {
                uint256 r = uint256(keccak256(abi.encodePacked(seed, w)));
                uint256 word;
                for (uint256 k; k < 32; ++k) {
                    // map byte -> int8 in [-8,7], repack as two's complement byte
                    int8 v = int8(uint8((r >> (k * 8)) & 0x0F)) - 8;
                    word |= uint256(uint8(v)) << (k * 8);
                }
                packedW[w] = word;
            }
        }
        gasUsed = g0 - gasleft();
    }

    /// Unpack all 532 int8 params into one memory array (17 SLOADs).
    function _load() internal view returns (int256[] memory m) {
        m = new int256[](N_PARAMS);
        assembly ("memory-safe") {
            let p := add(m, 0x20)
            let remaining := 532
            for { let w := 0 } lt(w, 17) { w := add(w, 1) } {
                let word := sload(add(packedW.slot, w))
                let n := 32
                if lt(remaining, 32) { n := remaining }
                remaining := sub(remaining, n)
                for { let k := 0 } lt(k, n) { k := add(k, 1) } {
                    mstore(p, signextend(0, word)) // sign-extend low byte
                    word := shr(8, word)
                    p := add(p, 0x20)
                }
            }
        }
    }

    /// Clamp to int8 and repack (17 SSTOREs).
    function _flush(int256[] memory m) internal {
        assembly ("memory-safe") {
            let p := add(m, 0x20)
            let remaining := 532
            for { let w := 0 } lt(w, 17) { w := add(w, 1) } {
                let word := 0
                let shift := 0
                let n := 32
                if lt(remaining, 32) { n := remaining }
                remaining := sub(remaining, n)
                for { let k := 0 } lt(k, n) { k := add(k, 1) } {
                    let v := mload(p)
                    if sgt(v, 127) { v := 127 }
                    if slt(v, sub(0, 128)) { v := sub(0, 128) }
                    word := or(word, shl(shift, and(v, 0xff)))
                    shift := add(shift, 8)
                    p := add(p, 0x20)
                }
                sstore(add(packedW.slot, w), word)
            }
        }
    }

    // ------------------------------------------------------------------
    // forward / train kernels (caller provides scratch buffers so a race
    // loop pays zero allocation per decision)
    // ------------------------------------------------------------------

    /// Assembly kernel: pointer-walking MAC loops, no bounds checks.
    /// All operands are int8-envelope-bounded (|w|<=128, h<=~640) so the
    /// modular add/mul can never wrap. Byte-offset constants below are
    /// OFF_* * 32 (one memory word per param in the unpacked model).
    function _forward(
        int256[] memory m,
        uint8[4] memory flags,
        int256[4] memory q,
        int256[16] memory h
    ) internal pure {
        assembly ("memory-safe") {
            let mData := add(m, 0x20) // skip dynamic-array length word
            // hot layer-1 rows: OFF_W1 = 0, row stride = HID*32 = 512 bytes
            let r0 := add(mData, mul(mload(flags), 512))
            let r1 := add(mData, mul(add(7, mload(add(flags, 0x20))), 512))
            let r2 := add(mData, mul(add(14, mload(add(flags, 0x40))), 512))
            let r3 := add(mData, mul(add(21, mload(add(flags, 0x60))), 512))
            let b1p := add(mData, 14336) // OFF_B1*32

            for { let off := 0 } lt(off, 512) { off := add(off, 0x20) } {
                let acc :=
                    add(
                        add(
                            add(mload(add(b1p, off)), mload(add(r0, off))),
                            add(mload(add(r1, off)), mload(add(r2, off)))
                        ),
                        mload(add(r3, off))
                    )
                if slt(acc, 0) { acc := 0 } // ReLU
                mstore(add(h, off), acc)
            }

            let w2p := add(mData, 14848) // OFF_W2*32, layout [j][a], a-stride 32, j-stride 128
            let b2p := add(mData, 16896) // OFF_B2*32
            for { let a := 0 } lt(a, 4) { a := add(a, 1) } {
                let wp := add(w2p, shl(5, a))
                let acc := 0
                for { let off := 0 } lt(off, 512) { off := add(off, 0x20) } {
                    // w2 index walks j at stride 128 bytes (OUT*32)
                    acc := add(acc, mul(mload(add(wp, shl(2, off))), mload(add(h, off))))
                }
                mstore(add(q, shl(5, a)), add(sar(7, acc), mload(add(b2p, shl(5, a)))))
            }
        }
    }

    /// One TD(0) step, in-memory. terminal => no bootstrap term.
    /// q/h are scratch; on return they hold the forward pass of `flags`.
    function _trainStep(
        int256[] memory m,
        uint8[4] memory flags,
        uint8 action,
        int256 reward,
        bool terminal,
        uint8[4] memory nextFlags,
        uint32 alphaPpm,
        int256[4] memory q,
        int256[16] memory h
    ) internal pure {
        int256 target = reward;
        if (!terminal) {
            _forward(m, nextFlags, q, h); // scratch reused for bootstrap pass
            int256 mx = q[0];
            for (uint256 a = 1; a < OUT; ++a) {
                if (q[a] > mx) mx = q[a];
            }
            target += (GAMMA_PPM * mx) / 1e6;
        }
        _forward(m, flags, q, h);

        unchecked {
            int256 delta = target - q[uint256(action)];
            int256 upd = (int256(uint256(alphaPpm)) * delta) / 1e6; // step in q units

            _bump(m, OFF_B2 + uint256(action), upd);
            uint256 r0 = OFF_W1 + uint256(flags[0]) * HID;
            uint256 r1 = OFF_W1 + (7 + uint256(flags[1])) * HID;
            uint256 r2 = OFF_W1 + (14 + uint256(flags[2])) * HID;
            uint256 r3 = OFF_W1 + (21 + uint256(flags[3])) * HID;
            for (uint256 j; j < HID; ++j) {
                if (h[j] == 0) continue; // ReLU gate: no grad through dead units
                uint256 w2Idx = OFF_W2 + j * OUT + uint256(action);
                int256 w2 = m[w2Idx]; // pre-update value for the hidden grad
                _bump(m, w2Idx, (upd * h[j]) >> 7);
                int256 hupd = (int256(uint256(alphaPpm)) * ((delta * w2) >> 7)) / 1e6;
                if (hupd == 0) continue;
                _bump(m, OFF_B1 + j, hupd);
                _bump(m, r0 + j, hupd);
                _bump(m, r1 + j, hupd);
                _bump(m, r2 + j, hupd);
                _bump(m, r3 + j, hupd);
            }
        }
    }

    /// Clamped in-place weight update, keeping params inside the int8 envelope.
    function _bump(int256[] memory m, uint256 idx, int256 step) private pure {
        if (step > STEP_CLAMP) step = STEP_CLAMP;
        else if (step < -STEP_CLAMP) step = -STEP_CLAMP;
        int256 v = m[idx] + step;
        if (v > 127) v = 127;
        else if (v < -128) v = -128;
        m[idx] = v;
    }

    // ------------------------------------------------------------------
    // gas probes (gasleft-delta convention, same as script/GasProbe.s.sol).
    // Synthetic states are generated OUTSIDE the timed windows so the
    // numbers are the pure kernel cost.
    // ------------------------------------------------------------------

    function probeLoad() external view returns (uint256 gasUsed) {
        uint256 g0 = gasleft();
        int256[] memory m = _load();
        gasUsed = g0 - gasleft();
        // keep m alive so the optimizer can't elide the load
        require(m.length == N_PARAMS, "load");
    }

    /// Load once, then run `reps` forwards over varied precomputed states.
    function probeForward(uint16 reps, uint32 seed)
        external
        view
        returns (uint256 loadGas, uint256 fwdGas, int256 qCheck)
    {
        uint8[4][] memory st = new uint8[4][](reps);
        for (uint256 i; i < reps; ++i) {
            st[i] = _randFlags(uint256(keccak256(abi.encodePacked(seed, i))));
        }
        int256[4] memory q;
        int256[16] memory h;

        uint256 g0 = gasleft();
        int256[] memory m = _load();
        loadGas = g0 - gasleft();

        int256 acc;
        g0 = gasleft();
        for (uint256 i; i < reps; ++i) {
            _forward(m, st[i], q, h);
            acc += q[i % OUT];
        }
        fwdGas = g0 - gasleft();
        qCheck = acc; // anti-elision + determinism witness
    }

    /// Load, run `steps` NON-terminal TD steps (both forwards, the real
    /// racing shape) over precomputed states, flush. applyQUpdates analogue.
    function probeTrainRace(uint16 steps, uint32 seed, uint32 alphaPpm)
        external
        returns (uint256 loadGas, uint256 trainGas, uint256 flushGas)
    {
        uint8[4][] memory st = new uint8[4][](steps + 1);
        for (uint256 i; i <= steps; ++i) {
            st[i] = _randFlags(uint256(keccak256(abi.encodePacked(seed, i))));
        }
        int256[4] memory q;
        int256[16] memory h;

        uint256 g0 = gasleft();
        int256[] memory m = _load();
        loadGas = g0 - gasleft();

        g0 = gasleft();
        for (uint256 i; i < steps; ++i) {
            _trainStep(
                m, st[i], uint8(i % 4), _flagReward(st[i][i % 4]), false, st[i + 1], alphaPpm, q, h
            );
        }
        trainGas = g0 - gasleft();

        g0 = gasleft();
        _flush(m);
        flushGas = g0 - gasleft();
    }

    /// Storage-persisted training (for the learning sanity check).
    /// Terminal single-step episodes: reward keyed to the chosen direction's flag.
    function trainSynthetic(uint32 steps, uint32 seed, uint32 alphaPpm) external {
        int256[] memory m = _load();
        int256[4] memory q;
        int256[16] memory h;
        uint8[4] memory noNext;
        for (uint256 i; i < steps; ++i) {
            uint256 r = uint256(keccak256(abi.encodePacked(seed, i, uint8(0x77))));
            uint8[4] memory flags = _randFlags(r);
            uint8 action = uint8(r % 4); // random behavior policy (off-policy OK)
            _trainStep(
                m, flags, action, _flagReward(flags[uint256(action)]), true, noNext, alphaPpm, q, h
            );
        }
        _flush(m);
    }

    /// Greedy-policy accuracy on the synthetic task: does argmax-Q pick a
    /// direction whose flag has the best available reward?
    function evalGreedyAccuracy(uint32 trials, uint32 seed)
        external
        view
        returns (uint256 correct)
    {
        int256[] memory m = _load();
        int256[4] memory q;
        int256[16] memory h;
        for (uint256 i; i < trials; ++i) {
            uint8[4] memory flags =
                _randFlags(uint256(keccak256(abi.encodePacked(seed, i, uint8(0xEE)))));
            _forward(m, flags, q, h);
            uint256 best;
            for (uint256 a = 1; a < OUT; ++a) {
                if (q[a] > q[best]) best = a;
            }
            int256 mx = _flagReward(flags[0]);
            for (uint256 d = 1; d < 4; ++d) {
                int256 r = _flagReward(flags[d]);
                if (r > mx) mx = r;
            }
            if (_flagReward(flags[best]) == mx) ++correct;
        }
    }

    // ------------------------------------------------------------------
    // synthetic task helpers. Big reward magnitudes so int-division
    // learning steps stay >= 1 through both layers.
    // ------------------------------------------------------------------

    function _flagReward(uint8 flag) internal pure returns (int256) {
        if (flag == 3) return 1000; // Finish
        if (flag == 2) return 300; // Boost
        if (flag == 0) return -1000; // Wall
        if (flag == 1) return -300; // Sticky
        return 0; // Normal / Opponent / Paint
    }

    function _randFlags(uint256 r) internal pure returns (uint8[4] memory flags) {
        unchecked {
            for (uint256 d; d < 4; ++d) {
                flags[d] = uint8((r >> (d * 8)) % 7);
            }
        }
    }
}
