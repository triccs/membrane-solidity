// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// BYTE-EXACTNESS of the gas-opt assembly kernels (research/gas-optimization.md
// §2): QBrainLib's forward / TD-step kernels vs the frozen pre-optimization
// plain-Solidity copy (test/ref/QBrainLibRef.sol, src/QBrainLib.sol at
// f609ae8a). Fuzzed over random weights (the full int16 lane range, so every
// clamp / saturation edge is reachable), random distinct active columns
// (verb-sense 28-32 and dodge 56 included), every action, mask, terminal flag,
// alpha, reward and JUMP return. The model after a TD step must be identical
// word for word; the forward outputs (q and h) must be identical.

import {Test} from "forge-std/Test.sol";
import {QBrainLib} from "../src/QBrainLib.sol";
import {QBrainLibRef} from "./ref/QBrainLibRef.sol";

contract QBrainKernelEquivTest is Test {
    function _model(uint256 seed, uint256 n, bool wide) internal pure returns (int256[] memory m) {
        m = new int256[](n);
        for (uint256 i; i < n; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            // wide: the full int16 lane range; else a trained-brain-like +-4k
            m[i] = wide ? int256(int16(uint16(r))) : int256(r % 8192) - 4096;
        }
    }

    function _copy(int256[] memory a) internal pure returns (int256[] memory b) {
        b = new int256[](a.length);
        for (uint256 i; i < a.length; i++) b[i] = a[i];
    }

    /// 1..12 distinct columns in 0..71; biased to include verb / dodge columns.
    function _active(uint256 seed) internal pure returns (uint256[] memory a) {
        uint256 n = 1 + seed % 12;
        a = new uint256[](n);
        uint256 used;
        uint256 k;
        for (uint256 t; k < n && t < 64; t++) {
            uint256 r = uint256(keccak256(abi.encode(seed, "a", t)));
            uint256 c = r % 3 == 0 ? 28 + (r >> 8) % 5 : (r % 7 == 0 ? 56 : (r >> 16) % 72);
            if ((used >> c) & 1 == 1) continue;
            used |= 1 << c;
            a[k++] = c;
        }
        assembly ("memory-safe") { mstore(a, k) }
    }

    function _mask(uint256 r) internal pure returns (uint16) {
        uint256 k = r % 7;
        if (k == 0 || k == 1) return 0;
        if (k == 2) return 0x0F;
        if (k == 3) return 0x0F0;
        if (k == 4) return 0x100;
        if (k == 5) return 0x200;
        return uint16(r >> 8);
    }

    function _eq(int256[] memory a, int256[] memory b) internal pure {
        assertEq(keccak256(abi.encode(a)), keccak256(abi.encode(b)), "model");
    }

    struct Args {
        uint8 action;
        int256 reward;
        bool terminal;
        uint32 alpha;
        uint16 mask;
        int256 ret;
        uint256[] act;
        uint256[] nxt;
    }

    function _args(uint256 seed, uint256 out) internal pure returns (Args memory x) {
        uint256 r = uint256(keccak256(abi.encode(seed, "x")));
        x.action = uint8(r % out);
        x.reward = int256((r >> 8) % 600) - 250;
        x.terminal = (r >> 20) % 4 == 0;
        uint256 ak = (r >> 24) % 4;
        x.alpha = ak == 0 ? 6250 : (ak == 1 ? 3125 : uint32((r >> 32) % 1_000_001));
        x.mask = _mask(r >> 64);
        x.ret = int256((r >> 96) % 400_000) - 100_000;
        x.act = _active(seed);
        x.nxt = _active(seed ^ 0xA5A5);
    }

    function testFuzz_forward(uint256 seed, bool wide) public pure {
        uint256[] memory act = _active(seed);
        int256[] memory m3 = _model(seed, QBrainLib.MLP9_PARAMS, wide);
        int256[9] memory q;
        int256[16] memory h;
        int256[9] memory qr;
        int256[16] memory hr;
        QBrainLib.forwardMLP9(m3, act, q, h);
        QBrainLibRef.forwardMLP9(m3, act, qr, hr);
        assertEq(keccak256(abi.encode(q, h)), keccak256(abi.encode(qr, hr)), "fwd9");
        int256[] memory m4 = _model(seed ^ 1, QBrainLib.MLP10_PARAMS, wide);
        int256[10] memory q4;
        int256[10] memory q4r;
        QBrainLib.forwardMLP10(m4, act, q4, h);
        QBrainLibRef.forwardMLP10(m4, act, q4r, hr);
        assertEq(keccak256(abi.encode(q4, h)), keccak256(abi.encode(q4r, hr)), "fwd10");
    }

    function testFuzz_td2(uint256 seed, bool wide) public pure {
        Args memory x = _args(seed, 4);
        int256[] memory a = _model(seed, QBrainLib.MLP_PARAMS, wide);
        int256[] memory b = _copy(a);
        int256[4] memory q;
        int256[16] memory h;
        // several chained steps on the same model (the reverse pass)
        for (uint256 s; s < 3; s++) {
            QBrainLib.trainStepMLP(a, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, q, h, x.mask);
            QBrainLibRef.trainStepMLP(b, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, q, h, x.mask);
            _eq(a, b);
            x = _args(uint256(keccak256(abi.encode(seed, s))), 4);
            if (s == 0) x.mask = 0;
        }
    }

    function testFuzz_td3(uint256 seed, bool wide) public pure {
        Args memory x = _args(seed, 9);
        int256[] memory a = _model(seed, QBrainLib.MLP9_PARAMS, wide);
        int256[] memory b = _copy(a);
        int256[9] memory q;
        int256[16] memory h;
        for (uint256 s; s < 3; s++) {
            QBrainLib.trainStepMLP9(a, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, q, h, x.mask, x.ret);
            QBrainLibRef.trainStepMLP9(b, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, q, h, x.mask, x.ret);
            _eq(a, b);
            x = _args(uint256(keccak256(abi.encode(seed, s))), 9);
        }
    }

    function testFuzz_td4(uint256 seed, bool wide) public pure {
        Args memory x = _args(seed, 10);
        int256[] memory a = _model(seed, QBrainLib.MLP10_PARAMS, wide);
        int256[] memory b = _copy(a);
        int256[10] memory q;
        int256[16] memory h;
        for (uint256 s; s < 3; s++) {
            QBrainLib.trainStepMLP10(a, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, q, h, x.mask);
            QBrainLibRef.trainStepMLP10(b, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, q, h, x.mask);
            _eq(a, b);
            x = _args(uint256(keccak256(abi.encode(seed, s))), 10);
        }
    }

    /// A masked JUMP lower-bound step and a masked verb-sense-only step, pinned.
    function test_td3_maskedPaths() public pure {
        for (uint256 seed; seed < 64; seed++) {
            Args memory x = _args(seed, 9);
            x.mask = 0x100;
            x.action = seed % 2 == 0 ? 8 : uint8(seed % 8);
            x.act[0] = 31; // hurdle-ahead sense active
            int256[] memory a = _model(seed, QBrainLib.MLP9_PARAMS, seed % 3 == 0);
            int256[] memory b = _copy(a);
            int256[9] memory q;
            int256[16] memory h;
            QBrainLib.trainStepMLP9(a, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, q, h, x.mask, x.ret);
            QBrainLibRef.trainStepMLP9(b, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, q, h, x.mask, x.ret);
            _eq(a, b);
        }
    }
}
