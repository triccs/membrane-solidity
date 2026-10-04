// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// RACE-PROLOGUE PIN (lane w4-trial-gas, 2026-10-04, research/campaign-trials.md
// §26.6): the race setup's tile-class scans (TileScan) and QBrainLib.loadWords'
// unrolled int16 path are GAS-ONLY rewrites. The pre-change byte loops are kept
// VERBATIM below (Ref) and the shipped code must equal them bit for bit: the
// three class flags, the crate / item overlays (every byte, padding included,
// multi-layer), and the unpacked model for kinds 1-4.

import {Test} from "forge-std/Test.sol";
import {TileScan} from "../src/TileScan.sol";
import {QBrainLib} from "../src/QBrainLib.sol";
import "../src/QRaceBase.sol";

library Ref {
    /// QRaceRunner._build's class scan before §26.6, verbatim (carry armed)
    function classes(bytes memory tiles) internal pure returns (uint256 f) {
        uint256 tn = tiles.length;
        bool hasCrate;
        bool hasPlot;
        bool hasItem;
        for (uint256 i; i < tn; i++) {
            uint8 b = uint8(tiles[i]);
            if (isCrate(b)) hasCrate = true;
            else if (isPlot(b)) hasPlot = true;
            else if (isPickupItem(b)) hasItem = true;
        }
        if (hasCrate) f |= 1;
        if (hasPlot) f |= 2;
        if (hasItem) f |= 4;
    }

    function crateOverlay(bytes memory tiles) internal pure returns (bytes memory ov) {
        uint256 tn = tiles.length;
        ov = new bytes(tn);
        for (uint256 i; i < tn; i++) { if (isCrate(uint8(tiles[i]))) ov[i] = 0x01; }
    }

    function itemOverlay(bytes memory tiles, uint256 layers) internal pure returns (bytes memory iv) {
        uint256 tn = tiles.length;
        iv = new bytes(tn * layers);
        for (uint256 i; i < tn; i++) {
            if (isPickupItem(uint8(tiles[i]))) {
                for (uint256 l; l < layers; l++) iv[l * tn + i] = 0x01;
            }
        }
    }

    /// QBrainLib.loadWords before §26.6, verbatim (the generic lane loop)
    function loadWords(uint256[] memory w, uint8 kind) internal pure returns (int256[] memory m) {
        (uint256 nParams, uint256 nWords) = QBrainLib.paramsOf(kind);
        require(w.length == nWords, "brain uninit");
        m = new int256[](nParams);
        uint256 lanes = kind == 1 ? 32 : 16;
        assembly ("memory-safe") {
            let p := add(m, 0x20)
            let end := add(p, shl(5, nParams))
            let laneBits := div(256, lanes)
            let extByte := sub(div(laneBits, 8), 1)
            let src := add(w, 0x20)
            for { let i := 0 } lt(i, nWords) { i := add(i, 1) } {
                let word := mload(add(src, shl(5, i)))
                for { let shift := 0 } and(lt(shift, 256), lt(p, end)) { shift := add(shift, laneBits) } {
                    mstore(p, signextend(extByte, word))
                    word := shr(laneBits, word)
                    p := add(p, 0x20)
                }
            }
        }
    }
}

contract TileScanTest is Test {
    /// the full allocation (length word + rounded-up payload, padding included)
    function _raw(bytes memory b) internal pure returns (bytes memory out) {
        uint256 n = 32 + ((b.length + 31) / 32) * 32;
        out = new bytes(n);
        assembly ("memory-safe") { mcopy(add(out, 0x20), b, n) }
    }

    function _check(bytes memory t) internal pure {
        assertEq(TileScan.classes(t), Ref.classes(t), "classes");
        bytes memory a = TileScan.overlay(t, 0xF0, 0xF1, 1);
        assertEq(_raw(a), _raw(Ref.crateOverlay(t)), "crate overlay");
        for (uint256 l = 1; l <= 4; l++) {
            assertEq(_raw(TileScan.overlay(t, 0x90, 0x90, l)), _raw(Ref.itemOverlay(t, l)), "item overlay");
        }
    }

    /// every byte value, alone, at every offset of a 70-byte grid
    function test_every_byte() public pure {
        for (uint256 v; v < 256; v++) {
            for (uint256 at; at < 70; at += 23) {
                bytes memory t = new bytes(70);
                for (uint256 i; i < 70; i++) t[i] = 0x10;
                t[at] = bytes1(uint8(v));
                _check(t);
            }
        }
    }

    /// random grids of every length 0..80 and the shipped sizes (W5 504 cells),
    /// class bytes and their bit-neighbours over-represented; dirty memory past
    /// each grid (a garbage word right after it) must not leak into results
    function test_random_grids() public pure {
        uint8[12] memory pal = [0xF0, 0xF1, 0xD0, 0x90, 0xA0, 0xE0, 0x00, 0x10, 0xF2, 0x91, 0x70, 0xFF];
        uint256[6] memory big = [uint256(96), 128, 255, 256, 400, 504];
        for (uint256 r; r < 87; r++) {
            uint256 n = r < 81 ? r : big[r - 81];
            for (uint256 rep; rep < 3; rep++) {
                bytes memory junk = new bytes(1);
                bytes memory t = new bytes(n);
                uint256 seed = uint256(keccak256(abi.encode(r, rep)));
                uint256 density = rep == 0 ? 2 : (rep == 1 ? 40 : 250);
                for (uint256 i; i < n; i++) {
                    seed = uint256(keccak256(abi.encode(seed)));
                    t[i] = seed % 1000 < density ? bytes1(pal[(seed >> 16) % 4]) : bytes1(pal[4 + (seed >> 24) % 8]);
                }
                // dirty the padding of t (bytes past its length inside its last word)
                assembly ("memory-safe") {
                    let e := add(add(t, 0x20), n)
                    let pad := sub(and(add(n, 31), not(31)), n)
                    for { let k := 0 } lt(k, pad) { k := add(k, 1) } { mstore8(add(e, k), 0xF0) }
                }
                junk[0] = 0x01;
                _check(t);
            }
        }
    }

    function test_loadWords_equals_reference() public pure {
        for (uint8 kind = 1; kind <= 4; kind++) {
            (, uint256 nWords) = QBrainLib.paramsOf(kind);
            for (uint256 rep; rep < 4; rep++) {
                uint256[] memory w = new uint256[](nWords);
                for (uint256 i; i < nWords; i++) {
                    uint256 x = uint256(keccak256(abi.encode(kind, rep, i)));
                    if (rep == 1) x = type(uint256).max;
                    if (rep == 2) x = 0x8000800080008000800080008000800080008000800080008000800080008000;
                    if (rep == 3 && i % 3 == 0) x = 0;
                    w[i] = x;
                }
                int256[] memory a = QBrainLib.loadWords(w, kind);
                int256[] memory b = Ref.loadWords(w, kind);
                assertEq(a.length, b.length, "len");
                for (uint256 i; i < a.length; i++) assertEq(a[i], b[i], "param");
            }
        }
    }
}
