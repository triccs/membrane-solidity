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

    // ---------------------------------------------- packed-W1 hybrid kernels
    uint256[] stored;

    /// the hybrid's effective model: W1 + b1 (params 0..1167) from the packed
    /// words, the rest from the unpacked model
    function _merge(uint256[] memory kw, int256[] memory m, uint8 kind) internal pure returns (int256[] memory r) {
        (, uint256 nW) = QBrainLib.paramsOf(kind);
        uint256[] memory w = new uint256[](nW);
        for (uint256 i; i < 73; i++) w[i] = kw[i];
        int256[] memory fromW = QBrainLib.loadWords(w, kind);
        r = _copy(m);
        for (uint256 i; i < 1168; i++) r[i] = fromW[i];
    }

    function _refFwd(int256[] memory ref, uint256[] memory act, uint8 kind)
        internal
        pure
        returns (int256[10] memory qr, int256[16] memory hr)
    {
        if (kind == 2) {
            int256[4] memory q4;
            QBrainLibRef.forwardMLP(ref, act, q4, hr);
            for (uint256 a; a < 4; a++) qr[a] = q4[a];
        } else if (kind == 3) {
            int256[9] memory q9;
            QBrainLibRef.forwardMLP9(ref, act, q9, hr);
            for (uint256 a; a < 9; a++) qr[a] = q9[a];
        } else {
            int256[10] memory q10;
            QBrainLibRef.forwardMLP10(ref, act, q10, hr);
            qr = q10;
        }
    }

    /// forwardP (race path) and forwardPU (learner, unrolled) == the reference
    function _hybridFwd(uint256[] memory w, int256[] memory m, int256[] memory ref, uint256[] memory act, uint8 kind)
        internal
        pure
    {
        (int256[10] memory qr, int256[16] memory hr) = _refFwd(ref, act, kind);
        bytes32 want = keccak256(abi.encode(qr, hr));
        (uint256 o, uint256 offB2) = QBrainLib.outOf(kind);
        int256[10] memory q;
        int256[16] memory h;
        uint256 qp;
        uint256 hp;
        assembly ("memory-safe") {
            qp := q
            hp := h
        }
        QBrainLib.forwardP(w, m, act, qp, hp, o, offB2);
        assertEq(keccak256(abi.encode(q, h)), want, "fwdP");
        for (uint256 i; i < 10; i++) q[i] = 0;
        for (uint256 i; i < 16; i++) h[i] = 0;
        QBrainLib.forwardPU(w, m, act, qp, hp, o, offB2);
        assertEq(keccak256(abi.encode(q, h)), want, "fwdPU");
    }

    function _refStep(int256[] memory ref, Args memory x, uint8 kind) internal pure {
        int256[16] memory hr;
        if (kind == 2) {
            int256[4] memory q4;
            QBrainLibRef.trainStepMLP(ref, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, q4, hr, x.mask);
        } else if (kind == 3) {
            int256[9] memory q9;
            QBrainLibRef.trainStepMLP9(ref, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, q9, hr, x.mask, x.ret);
        } else {
            int256[10] memory q10;
            QBrainLibRef.trainStepMLP10(ref, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, q10, hr, x.mask);
        }
    }

    function _stepP(uint256[] memory w, int256[] memory m, Args memory x, uint8 kind) internal pure {
        int256[10] memory q;
        int256[16] memory h;
        uint256 qp;
        uint256 hp;
        assembly ("memory-safe") {
            qp := q
            hp := h
        }
        QBrainLib.trainStepP(w, m, kind, x.act, x.action, x.reward, x.terminal, x.nxt, x.alpha, qp, hp, x.mask, x.ret);
    }

    function _hybrid(uint256 seed, bool wide, uint8 kind) internal {
        uint256 out = kind == 2 ? 4 : (kind == 3 ? 9 : 10);
        (uint256 nP, uint256 nW) = QBrainLib.paramsOf(kind);
        Args memory x = _args(seed, out);
        int256[] memory ref = _model(seed, nP, wide);
        int256[] memory m = _copy(ref);
        uint256[] memory w = QBrainLib.kernelWords(QBrainLib.packWords(m, kind), m, kind);
        _hybridFwd(w, m, ref, x.act, kind);
        // chained TD steps
        for (uint256 s; s < 4; s++) {
            _stepP(w, m, x, kind);
            _refStep(ref, x, kind);
            _eq(_merge(w, m, kind), ref);
            // the incrementally maintained kernel words == rebuilt from scratch
            assertEq(
                keccak256(abi.encode(w)),
                keccak256(abi.encode(QBrainLib.kernelWords(QBrainLib.packWords(ref, kind), ref, kind))),
                "kernel words"
            );
            x = _args(uint256(keccak256(abi.encode(seed, s))), out);
            if (s == 0) x.mask = 0;
        }
        _hybridFwd(w, m, ref, x.act, kind);
        // flush: flushP == flush of the reference model, word for word
        delete stored;
        for (uint256 i; i < nW; i++) stored.push(0);
        QBrainLib.flushP(stored, w, m, kind);
        uint256[] memory want = QBrainLib.packWords(ref, kind);
        for (uint256 i; i < want.length; i++) assertEq(stored[i], want[i], "flushP");
    }

    function testFuzz_hybrid2(uint256 seed, bool wide) public {
        _hybrid(seed, wide, 2);
    }

    function testFuzz_hybrid3(uint256 seed, bool wide) public {
        _hybrid(seed, wide, 3);
    }

    function testFuzz_hybrid4(uint256 seed, bool wide) public {
        _hybrid(seed, wide, 4);
    }

    /// activeInto (in-place decode) == activeFrom, any (hash, ext)
    function testFuzz_activeInto(uint32 hash, uint32 ext, bool zeroExt) public pure {
        if (zeroExt) ext = 0;
        uint256[] memory want = QBrainLib.activeFrom(hash, ext);
        uint256[] memory buf = new uint256[](27);
        for (uint256 i; i < 27; i++) buf[i] = 999; // stale contents must not leak
        QBrainLib.activeInto(hash, ext, buf);
        assertEq(keccak256(abi.encode(buf)), keccak256(abi.encode(want)), "activeInto");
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
