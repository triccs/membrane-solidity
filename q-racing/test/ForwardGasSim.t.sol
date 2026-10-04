// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// FORWARD GAS SIM — research harness (sims profile, lane w4-trial-gas): the
// per-call gas of the kind-3 forward kernel vs the kind-2 assembly kernel, and
// candidate assembly kernels checked bit-for-bit against the references.

import {Test, console2} from "forge-std/Test.sol";
import {QBrainLib} from "../src/QBrainLib.sol";

library Cand {
    /// Generic MLP forward: h = leaky(b1 + sum of active W1 rows) (16 hidden),
    /// q[a] = (sum_j W2[j][a] * h[j]) >> 15 + b2[a] for a < outN. W2 row-major
    /// at param 1168 (j * outN + a); b2 at `b2Off` params. Hidden loop unrolled.
    function forwardN(int256[] memory m, uint256[] memory active, uint256 qPtr, uint256 hPtr, uint256 outN, uint256 b2Off)
        internal
        pure
    {
        assembly ("memory-safe") {
            let mData := add(m, 0x20)
            // h := b1 (param 1152 = byte 36864)
            let b1p := add(mData, 36864)
            mcopy(hPtr, b1p, 512)
            let nA := mload(active)
            let aData := add(active, 0x20)
            let aEnd := add(aData, shl(5, nA))
            for { let ap := aData } lt(ap, aEnd) { ap := add(ap, 0x20) } {
                let rp := add(mData, shl(9, mload(ap)))
                mstore(hPtr, add(mload(hPtr), mload(rp)))
                mstore(add(hPtr, 0x20), add(mload(add(hPtr, 0x20)), mload(add(rp, 0x20))))
                mstore(add(hPtr, 0x40), add(mload(add(hPtr, 0x40)), mload(add(rp, 0x40))))
                mstore(add(hPtr, 0x60), add(mload(add(hPtr, 0x60)), mload(add(rp, 0x60))))
                mstore(add(hPtr, 0x80), add(mload(add(hPtr, 0x80)), mload(add(rp, 0x80))))
                mstore(add(hPtr, 0xa0), add(mload(add(hPtr, 0xa0)), mload(add(rp, 0xa0))))
                mstore(add(hPtr, 0xc0), add(mload(add(hPtr, 0xc0)), mload(add(rp, 0xc0))))
                mstore(add(hPtr, 0xe0), add(mload(add(hPtr, 0xe0)), mload(add(rp, 0xe0))))
                mstore(add(hPtr, 0x100), add(mload(add(hPtr, 0x100)), mload(add(rp, 0x100))))
                mstore(add(hPtr, 0x120), add(mload(add(hPtr, 0x120)), mload(add(rp, 0x120))))
                mstore(add(hPtr, 0x140), add(mload(add(hPtr, 0x140)), mload(add(rp, 0x140))))
                mstore(add(hPtr, 0x160), add(mload(add(hPtr, 0x160)), mload(add(rp, 0x160))))
                mstore(add(hPtr, 0x180), add(mload(add(hPtr, 0x180)), mload(add(rp, 0x180))))
                mstore(add(hPtr, 0x1a0), add(mload(add(hPtr, 0x1a0)), mload(add(rp, 0x1a0))))
                mstore(add(hPtr, 0x1c0), add(mload(add(hPtr, 0x1c0)), mload(add(rp, 0x1c0))))
                mstore(add(hPtr, 0x1e0), add(mload(add(hPtr, 0x1e0)), mload(add(rp, 0x1e0))))
            }
            // leaky ReLU 1/8 (sdiv truncates toward zero, as Solidity's `/`)
            for { let p := hPtr } lt(p, add(hPtr, 512)) { p := add(p, 0x20) } {
                let v := mload(p)
                if slt(v, 0) { mstore(p, sdiv(v, 8)) }
            }
            let w2p := add(mData, 37376) // param 1168
            let b2p := add(mData, shl(5, b2Off))
            let stride := shl(5, outN)
            for { let a := 0 } lt(a, outN) { a := add(a, 1) } {
                let wp := add(w2p, shl(5, a))
                let acc := mul(mload(wp), mload(hPtr))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x20))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x40))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x60))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x80))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0xa0))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0xc0))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0xe0))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x100))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x120))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x140))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x160))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x180))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x1a0))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x1c0))))
                wp := add(wp, stride)
                acc := add(acc, mul(mload(wp), mload(add(hPtr, 0x1e0))))
                mstore(add(qPtr, shl(5, a)), add(sar(15, acc), mload(add(b2p, shl(5, a)))))
            }
        }
    }

    function forward9(int256[] memory m, uint256[] memory active, int256[9] memory q, int256[16] memory h) internal pure {
        uint256 qp;
        uint256 hp;
        assembly ("memory-safe") {
            qp := q
            hp := h
        }
        forwardN(m, active, qp, hp, 9, 1312);
    }

    function forward4(int256[] memory m, uint256[] memory active, int256[4] memory q, int256[16] memory h) internal pure {
        uint256 qp;
        uint256 hp;
        assembly ("memory-safe") {
            qp := q
            hp := h
        }
        forwardN(m, active, qp, hp, 4, 1232);
    }
}

contract ForwardGasSim is Test {
    function _model(uint256 n, uint256 seed) internal pure returns (int256[] memory m) {
        m = new int256[](n);
        for (uint256 i; i < n; i++) m[i] = int256(uint256(keccak256(abi.encode(seed, i))) % 65536) - 32768;
    }

    function test_forward_gas() public view {
        int256[] memory m3 = _model(1321, 1);
        int256[] memory m2 = _model(1236, 1);
        uint256[] memory active = QBrainLib.activeFrom(0x4321, uint32(1) << 26 | 0x55);
        int256[9] memory q9;
        int256[16] memory h9;
        int256[9] memory c9;
        int256[16] memory ch9;
        int256[4] memory q4;
        int256[16] memory h4;
        int256[4] memory c4;
        int256[16] memory ch4;
        uint256 g0 = gasleft();
        QBrainLib.forwardMLP9(m3, active, q9, h9);
        uint256 g1 = gasleft();
        QBrainLib.forwardMLP(m2, active, q4, h4);
        uint256 g2 = gasleft();
        Cand.forward9(m3, active, c9, ch9);
        uint256 g3 = gasleft();
        Cand.forward4(m2, active, c4, ch4);
        uint256 g4 = gasleft();
        console2.log("active", active.length);
        console2.log("forwardMLP9 ref", g0 - g1);
        console2.log("forwardMLP  ref", g1 - g2);
        console2.log("cand9", g2 - g3);
        console2.log("cand4", g3 - g4);
    }

    /// The candidate equals the references on random models / observations.
    function test_forward_equal() public pure {
        for (uint256 t; t < 300; t++) {
            int256[] memory m3 = _model(1321, t);
            int256[] memory m2 = _model(1236, t + 7);
            uint32 hash = uint32(uint256(keccak256(abi.encode("h", t))));
            uint32 ext = uint32(uint256(keccak256(abi.encode("e", t)))) & 0x0FFFFFFF;
            if (t % 3 == 0) ext = 0;
            uint256[] memory active = QBrainLib.activeFrom(hash & 0x1FFFF, ext & ~uint32(1 << 28));
            int256[9] memory q9;
            int256[16] memory h9;
            int256[9] memory c9;
            int256[16] memory ch9;
            QBrainLib.forwardMLP9(m3, active, q9, h9);
            Cand.forward9(m3, active, c9, ch9);
            for (uint256 a; a < 9; a++) require(q9[a] == c9[a], "q9");
            for (uint256 j; j < 16; j++) require(h9[j] == ch9[j], "h9");
            int256[4] memory q4;
            int256[16] memory h4;
            int256[4] memory c4;
            int256[16] memory ch4;
            QBrainLib.forwardMLP(m2, active, q4, h4);
            Cand.forward4(m2, active, c4, ch4);
            for (uint256 a; a < 4; a++) require(q4[a] == c4[a], "q4");
            for (uint256 j; j < 16; j++) require(h4[j] == ch4[j], "h4");
        }
    }
}
