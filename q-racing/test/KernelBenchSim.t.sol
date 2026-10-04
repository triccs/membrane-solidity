// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// KERNEL MICRO-BENCH — research harness (sims profile; research/gas-optimization.md):
// gas of one QBrainLib kernel call on a random model, 9 active columns.

import {Test, console2} from "forge-std/Test.sol";
import {QBrainLib} from "../src/QBrainLib.sol";

contract KernelBenchSim is Test {
    function _model(uint256 n) internal pure returns (int256[] memory m) {
        m = new int256[](n);
        for (uint256 i; i < n; i++) m[i] = int256(uint256(keccak256(abi.encode(i))) % 8192) - 4096;
    }

    function test_bench() public {
        uint256[] memory act = new uint256[](9);
        uint256[9] memory cols = [uint256(4), 11, 18, 25, 36, 41, 46, 51, 53];
        for (uint256 i; i < 9; i++) act[i] = cols[i];
        int256[] memory m2 = _model(QBrainLib.MLP_PARAMS);
        int256[] memory m3 = _model(QBrainLib.MLP9_PARAMS);
        int256[4] memory q;
        int256[9] memory q9;
        int256[16] memory h;
        uint256 g = gasleft();
        QBrainLib.forwardMLP(m2, act, q, h);
        console2.log("fwd2", g - gasleft());
        g = gasleft();
        QBrainLib.forwardMLP9(m3, act, q9, h);
        console2.log("fwd9", g - gasleft());
        g = gasleft();
        QBrainLib.trainStepMLP(m2, act, 1, 5, false, act, 6250, q, h, 0);
        console2.log("td2", g - gasleft());
        g = gasleft();
        QBrainLib.trainStepMLP9(m3, act, 1, 5, false, act, 6250, q9, h, 0, 0);
        console2.log("td3.full", g - gasleft());
        g = gasleft();
        QBrainLib.trainStepMLP9(m3, act, 8, 5, false, act, 6250, q9, h, 0x100, 0);
        console2.log("td3.jump", g - gasleft());
        g = gasleft();
        uint256[] memory a = QBrainLib.activeFrom(0x4444, (uint32(1) << 26) | 0x55);
        console2.log("activeFrom", g - gasleft(), a.length);
    }

    function test_benchP() public {
        uint256[] memory act = new uint256[](9);
        uint256[9] memory cols = [uint256(4), 11, 18, 25, 36, 41, 46, 51, 53];
        for (uint256 i; i < 9; i++) act[i] = cols[i];
        int256[] memory m2 = _model(QBrainLib.MLP_PARAMS);
        uint256[] memory w2 = QBrainLib.kernelWords(QBrainLib.packWords(m2, 2), m2, 2);
        int256[10] memory q;
        int256[16] memory h;
        uint256 qp;
        uint256 hp;
        assembly ("memory-safe") {
            qp := q
            hp := h
        }
        uint256 g = gasleft();
        QBrainLib.forwardP(w2, m2, act, qp, hp, 4, 1232);
        console2.log("fwdP2", g - gasleft());
        g = gasleft();
        for (uint256 r; r < 10; r++) QBrainLib.forwardPU(w2, m2, act, qp, hp, 4, 1232);
        console2.log("fwdP2.x10", g - gasleft());
        uint256[] memory act4 = new uint256[](4);
        for (uint256 i; i < 4; i++) act4[i] = cols[i];
        g = gasleft();
        for (uint256 r; r < 10; r++) QBrainLib.forwardP(w2, m2, act4, qp, hp, 4, 1232);
        console2.log("fwdP2.4rows.x10", g - gasleft());
        g = gasleft();
        uint256 z;
        assembly ("memory-safe") {
            for { let i := 0 } lt(i, 1000) { i := add(i, 1) } { z := add(z, mload(add(hp, shl(5, and(i, 15))))) }
        }
        console2.log("emptyloop.x1000", g - gasleft(), z);
        g = gasleft();
        QBrainLib.trainStepP(w2, m2, 2, act, 1, 5, false, act, 6250, qp, hp, 0, 0);
        console2.log("tdP2", g - gasleft());
        g = gasleft();
        QBrainLib.trainStepP(w2, m2, 2, act, 1, 5, true, act, 6250, qp, hp, 0, 0);
        console2.log("tdP2.terminal", g - gasleft());
    }
}
