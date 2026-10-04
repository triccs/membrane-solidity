// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// KERNEL SIZE SIM — research harness (sims profile, lane w4-trial-gas): gas vs
// bytecode size of MLP forward-kernel variants (the shipped QBrainLib kernel is
// pinned by test/ForwardKernel.t.sol). Each holder contract calls one variant
// from three wrappers (outN 4 / 9 / 10), as QRulesV1 does.

import {Test, console2} from "forge-std/Test.sol";
import {QBrainLib} from "../src/QBrainLib.sol";

library KLoop {
    /// tight loops, no unrolling
    function fwd(int256[] memory m, uint256[] memory active, uint256 qp, uint256 hp, uint256 outN, uint256 b2Off) internal pure {
        assembly ("memory-safe") {
            let mData := add(m, 0x20)
            mcopy(hp, add(mData, 36864), 512)
            let ap := add(active, 0x20)
            for { let aEnd := add(ap, shl(5, mload(active))) } lt(ap, aEnd) { ap := add(ap, 0x20) } {
                let rp := add(mData, shl(9, mload(ap)))
                for { let o := 0 } lt(o, 512) { o := add(o, 0x20) } {
                    mstore(add(hp, o), add(mload(add(hp, o)), mload(add(rp, o))))
                }
            }
            for { let p := hp } lt(p, add(hp, 512)) { p := add(p, 0x20) } {
                let v := mload(p)
                if slt(v, 0) { mstore(p, sdiv(v, 8)) }
            }
            let stride := shl(5, outN)
            let b2p := add(mData, shl(5, b2Off))
            for { let a := 0 } lt(a, outN) { a := add(a, 1) } {
                let wp := add(add(mData, 37376), shl(5, a))
                let acc := 0
                for { let o := 0 } lt(o, 512) { o := add(o, 0x20) } {
                    acc := add(acc, mul(mload(wp), mload(add(hp, o))))
                    wp := add(wp, stride)
                }
                mstore(add(qp, shl(5, a)), add(sar(15, acc), mload(add(b2p, shl(5, a)))))
            }
        }
    }
}

library KU4 {
    /// 4x-unrolled inner loops
    function fwd(int256[] memory m, uint256[] memory active, uint256 qp, uint256 hp, uint256 outN, uint256 b2Off) internal pure {
        assembly ("memory-safe") {
            let mData := add(m, 0x20)
            mcopy(hp, add(mData, 36864), 512)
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
            for { let p := hp } lt(p, add(hp, 512)) { p := add(p, 0x20) } {
                let v := mload(p)
                if slt(v, 0) { mstore(p, sdiv(v, 8)) }
            }
            let stride := shl(5, outN)
            let b2p := add(mData, shl(5, b2Off))
            for { let a := 0 } lt(a, outN) { a := add(a, 1) } {
                let wp := add(add(mData, 37376), shl(5, a))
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
}

contract HoldShipped {
    function run(int256[] memory m2, int256[] memory m3, int256[] memory m4, uint256[] memory act) external view returns (int256 s) {
        int256[4] memory q4; int256[16] memory h; int256[9] memory q9; int256[10] memory q10;
        uint256 g = gasleft();
        QBrainLib.forwardMLP(m2, act, q4, h);
        QBrainLib.forwardMLP9(m3, act, q9, h);
        QBrainLib.forwardMLP10(m4, act, q10, h);
        s = int256(g - gasleft()) * 1e30 + q4[0] + q9[0] + q10[0];
    }
}

contract HoldLoop {
    function _w(int256[] memory m, uint256[] memory act, uint256 outN, uint256 b2) internal pure returns (int256 q0) {
        int256[10] memory q; int256[16] memory h; uint256 qp; uint256 hp;
        assembly ("memory-safe") { qp := q hp := h }
        KLoop.fwd(m, act, qp, hp, outN, b2);
        q0 = q[0];
    }
    function run(int256[] memory m2, int256[] memory m3, int256[] memory m4, uint256[] memory act) external view returns (int256) {
        uint256 g = gasleft();
        int256 r = _w(m2, act, 4, 1232) + _w(m3, act, 9, 1312) + _w(m4, act, 10, 1328);
        return int256(g - gasleft()) * 1e30 + r;
    }
}

contract HoldU4 {
    function _w(int256[] memory m, uint256[] memory act, uint256 outN, uint256 b2) internal pure returns (int256 q0) {
        int256[10] memory q; int256[16] memory h; uint256 qp; uint256 hp;
        assembly ("memory-safe") { qp := q hp := h }
        KU4.fwd(m, act, qp, hp, outN, b2);
        q0 = q[0];
    }
    function run(int256[] memory m2, int256[] memory m3, int256[] memory m4, uint256[] memory act) external view returns (int256) {
        uint256 g = gasleft();
        int256 r = _w(m2, act, 4, 1232) + _w(m3, act, 9, 1312) + _w(m4, act, 10, 1328);
        return int256(g - gasleft()) * 1e30 + r;
    }
}

contract KernelSizeSim is Test {
    function _model(uint256 n, uint256 seed) internal pure returns (int256[] memory m) {
        m = new int256[](n);
        for (uint256 i; i < n; i++) m[i] = int256(uint256(keccak256(abi.encode(seed, i))) % 65536) - 32768;
    }

    function test_sizes() public {
        int256[] memory m2 = _model(1236, 1);
        int256[] memory m3 = _model(1321, 2);
        int256[] memory m4 = _model(1338, 3);
        uint256[] memory act = QBrainLib.activeFrom(0x4321, uint32(1) << 26 | 0x55);
        HoldShipped a = new HoldShipped();
        HoldLoop b = new HoldLoop();
        HoldU4 c = new HoldU4();
        uint256 g0 = gasleft();
        int256 ra = a.run(m2, m3, m4, act);
        uint256 g1 = gasleft();
        int256 rb = b.run(m2, m3, m4, act);
        uint256 g2 = gasleft();
        int256 rc = c.run(m2, m3, m4, act);
        uint256 g3 = gasleft();
        require(ra % 1e30 == rb % 1e30 && rb % 1e30 == rc % 1e30, "variants disagree");
        console2.log("kernel gas shipped/loop/u4", uint256(ra / 1e30), uint256(rb / 1e30), uint256(rc / 1e30));
        console2.log("shipped size", address(a).code.length, "gas", g0 - g1);
        console2.log("loop    size", address(b).code.length, "gas", g1 - g2);
        console2.log("u4      size", address(c).code.length, "gas", g2 - g3);
    }
}
