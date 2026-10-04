// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// FORWARD KERNEL PIN (lane w4-trial-gas, 2026-10-04, research/campaign-trials.md
// §26): QBrainLib's MLP forward passes (kinds 2 / 3 / 4) now share ONE unrolled
// assembly kernel. The pre-change kernels are kept VERBATIM below (RefKernels:
// the kind-2 assembly loop and the kind-3 / kind-4 plain-Solidity references,
// constants inlined) and the shipped kernel must equal them bit for bit — every
// q column AND every post-activation hidden unit — on random int16 models and
// observations, plus the edge cases (no active row, the widest 27-column
// observation, duplicate columns, saturated and non-positive int16 weights).

import {Test} from "forge-std/Test.sol";
import {QBrainLib} from "../src/QBrainLib.sol";

library RefKernels {
    /// MLP forward, assembly kernel: h = ReLU(b1 + sum of active W1 rows),
    /// q = b2 + (W2 . h) >> 7. Operands are int8-envelope-bounded so modular
    /// add/mul cannot wrap (|active| <= ~10 rows). Byte offsets are param
    /// offsets * 32; W1 row stride = 16*32 = 512.
    function forwardMLP(
        int256[] memory m,
        uint256[] memory active,
        int256[4] memory q,
        int256[16] memory h
    ) internal pure {
        assembly ("memory-safe") {
            let mData := add(m, 0x20)
            let b1p := add(mData, 36864) // OFF_B1*32

            // h := b1
            for { let off := 0 } lt(off, 512) { off := add(off, 0x20) } {
                mstore(add(h, off), mload(add(b1p, off)))
            }
            // h += each active column's W1 row
            let nA := mload(active)
            let aData := add(active, 0x20)
            for { let i := 0 } lt(i, nA) { i := add(i, 1) } {
                let rp := add(mData, mul(mload(add(aData, shl(5, i))), 512))
                for { let off := 0 } lt(off, 512) { off := add(off, 0x20) } {
                    mstore(add(h, off), add(mload(add(h, off)), mload(add(rp, off))))
                }
            }
            // Leaky ReLU (negative slope 1/8). A hard ReLU let early
            // negative TD sweeps (LEGEND's leave-tile charges) kill every
            // hidden unit permanently — the net collapsed to its output bias
            // (measured: flat q-rows, NNParitySim diag 2026-09-03).
            for { let off := 0 } lt(off, 512) { off := add(off, 0x20) } {
                let v := mload(add(h, off))
                if slt(v, 0) { mstore(add(h, off), sdiv(v, 8)) }
            }

            let w2p := add(mData, 37376) // OFF_W2*32
            let b2p := add(mData, 39424) // OFF_B2*32
            for { let a := 0 } lt(a, 4) { a := add(a, 1) } {
                let wp := add(w2p, shl(5, a))
                let acc := 0
                for { let off := 0 } lt(off, 512) { off := add(off, 0x20) } {
                    acc := add(acc, mul(mload(add(wp, shl(2, off))), mload(add(h, off))))
                }
                // Q8.8: w2 and h are both xSUB, so acc is xSUB^2; sar 15
                // (= 7 + 8) keeps q in q-units x SUB alongside b2 (xSUB)
                mstore(add(q, shl(5, a)), add(sar(15, acc), mload(add(b2p, shl(5, a)))))
            }
        }
    }

    /// kind-3 MLP forward (OUT=9), PLAIN SOLIDITY reference kernel. Identical
    /// Q8.8 math to forwardMLP — b1 add, active-column W1 rows, leaky ReLU 1/8
    /// (integer div toward zero, matching the assembly sdiv), then per-action
    /// q = b2 + (W2col . h) >> 15 — just widened to 9 outputs and the kind-3
    /// offsets/stride. The kind-2 assembly's byte-literal offsets don't
    /// transfer; correctness + testability first, an assembly gas pass is a
    /// later optimization once W3 content proves out (research/p3-staging.md S2).
    function forwardMLP9(
        int256[] memory m,
        uint256[] memory active,
        int256[9] memory q,
        int256[16] memory h
    ) internal pure {
        unchecked {
            for (uint256 j; j < 16; ++j) h[j] = m[1152 + j]; // b1 (frozen 0)
            for (uint256 i; i < active.length; ++i) {
                uint256 r = active[i] * 16;
                for (uint256 j; j < 16; ++j) h[j] += m[r + j];
            }
            // Leaky ReLU (negative slope 1/8); `/ 8` truncates toward zero, the
            // exact semantics of the kind-2 kernel's sdiv.
            for (uint256 j; j < 16; ++j) if (h[j] < 0) h[j] = h[j] / 8;
            for (uint256 a; a < 9; ++a) {
                int256 acc;
                for (uint256 j; j < 16; ++j) acc += m[1168 + j * 9 + a] * h[j];
                // Q8.8: W2 and h both xSUB, so acc is xSUB^2; >>15 (= 7 + 8)
                // keeps q at q-units x SUB alongside b2 (xSUB). >> on int256 is
                // arithmetic (SAR), matching the kind-2 assembly.
                q[a] = (acc >> 15) + m[1312 + a];
            }
        }
    }

    /// kind-4 MLP forward (OUT=10) — plain-Solidity twin of forwardMLP9, widened
    /// to 10 outputs with the kind-4 offsets/stride. Identical Q8.8 math.
    function forwardMLP10(
        int256[] memory m,
        uint256[] memory active,
        int256[10] memory q,
        int256[16] memory h
    ) internal pure {
        unchecked {
            for (uint256 j; j < 16; ++j) h[j] = m[1152 + j]; // b1 (frozen 0)
            for (uint256 i; i < active.length; ++i) {
                uint256 r = active[i] * 16;
                for (uint256 j; j < 16; ++j) h[j] += m[r + j];
            }
            for (uint256 j; j < 16; ++j) if (h[j] < 0) h[j] = h[j] / 8; // leaky ReLU 1/8
            for (uint256 a; a < 10; ++a) {
                int256 acc;
                for (uint256 j; j < 16; ++j) acc += m[1168 + j * 10 + a] * h[j];
                q[a] = (acc >> 15) + m[1328 + a];
            }
        }
    }

}

contract ForwardKernelTest is Test {
    /// xorshift-filled int16 model (the lane width the brain words unpack to)
    function _model(uint256 n, uint256 seed, uint256 mode) internal pure returns (int256[] memory m) {
        m = new int256[](n);
        uint256 x = uint256(keccak256(abi.encode(seed))) | 1;
        for (uint256 i; i < n; i++) {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            int256 v = int256(x & 0xFFFF) - 32768;
            if (mode == 1) v = (x >> 20) & 1 == 0 ? int256(32767) : int256(-32768); // saturated
            else if (mode == 2) v = -int256((x >> 20) & 0x3FFF); // all <= 0: the leaky branch everywhere
            m[i] = v;
        }
    }

    function _check(uint256 t, uint256 mode, uint256[] memory active) internal pure {
        int256[] memory m2 = _model(1236, t, mode);
        int256[] memory m3 = _model(1321, t + 1, mode);
        int256[] memory m4 = _model(1338, t + 2, mode);
        {
            int256[4] memory q;
            int256[16] memory h;
            int256[4] memory rq;
            int256[16] memory rh;
            QBrainLib.forwardMLP(m2, active, q, h);
            RefKernels.forwardMLP(m2, active, rq, rh);
            for (uint256 a; a < 4; a++) require(q[a] == rq[a], "k2 q");
            for (uint256 j; j < 16; j++) require(h[j] == rh[j], "k2 h");
        }
        {
            int256[9] memory q;
            int256[16] memory h;
            int256[9] memory rq;
            int256[16] memory rh;
            QBrainLib.forwardMLP9(m3, active, q, h);
            RefKernels.forwardMLP9(m3, active, rq, rh);
            for (uint256 a; a < 9; a++) require(q[a] == rq[a], "k3 q");
            for (uint256 j; j < 16; j++) require(h[j] == rh[j], "k3 h");
        }
        {
            int256[10] memory q;
            int256[16] memory h;
            int256[10] memory rq;
            int256[16] memory rh;
            QBrainLib.forwardMLP10(m4, active, q, h);
            RefKernels.forwardMLP10(m4, active, rq, rh);
            for (uint256 a; a < 10; a++) require(q[a] == rq[a], "k4 q");
            for (uint256 j; j < 16; j++) require(h[j] == rh[j], "k4 h");
        }
    }

    /// Random observations through the real decoder (flags-only, ext senses,
    /// WORK / HOLD bits), random / saturated / non-positive models.
    function test_kernel_equals_reference() public pure {
        for (uint256 t; t < 48; t++) {
            uint256 r = uint256(keccak256(abi.encode("obs", t)));
            uint32 hash = uint32(r) & 0x1FFFF;
            uint32 ext = t % 3 == 0 ? 0 : uint32(r >> 32) & 0x0FFFFFFF;
            _check(t, t % 3, QBrainLib.activeFrom(hash, ext));
        }
    }

    /// Edge cases: the empty, widest and duplicate-column active lists.
    function test_kernel_edges() public pure {
        uint256[] memory none = new uint256[](0);
        uint256[] memory wide = new uint256[](27);
        for (uint256 i; i < 27; i++) wide[i] = (i * 5 + 3) % 72;
        uint256[] memory dup = new uint256[](6);
        for (uint256 i; i < 6; i++) dup[i] = 71;
        for (uint256 mode; mode < 3; mode++) {
            _check(100 + mode, mode, none);
            _check(200 + mode, mode, wide);
            _check(300 + mode, mode, dup);
        }
    }
}
