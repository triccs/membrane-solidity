// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TileTable} from "./TileTable.sol";

/// @title TileScan — word-at-a-time tile-class scans for the race prologue
/// @notice GAS ONLY (lane w4-trial-gas, 2026-10-04, research/campaign-trials.md
///         §25.6): every race's setup scanned the whole grid byte by byte
///         (bounds-checked `tiles[i]` + three row calls) to find the crate /
///         plot / item classes, then again to seed the crate and item overlays —
///         measured ~140-320k gas per race on a 504-cell track, about half of a
///         1-tick eval race. These scans read 32 tiles per word with the exact
///         SWAR zero-byte test, so each costs ~1-2k. Results are BIT-IDENTICAL
///         to the byte loops they replace: the same three flags, and overlays
///         holding 0x01 exactly where the tile is of the class (0x00 elsewhere,
///         padding included). test/TileScan.t.sol pins them against
///         TileTable.fireable / isPlot / isPickupItem on all 256 byte values and
///         on random grids of every length 0..80 plus the shipped track sizes.
///         The class bytes come from TileTable (a class whose row is not a
///         single-byte identity would need a byte loop here again).
library TileScan {
    uint256 private constant LO7 = 0x7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f;
    uint256 private constant ONES = 0x0101010101010101010101010101010101010101010101010101010101010101;

    /// Bit 0: some tile is fireable (CRATE / NOVA_CRATE); bit 1: some tile is a
    /// PLOT; bit 2: some tile is a PICKUP_ITEM.
    function classes(bytes memory tiles) internal pure returns (uint256 found) {
        uint256 pa = uint256(TileTable.CRATE) * ONES;
        uint256 pb = uint256(TileTable.NOVA_CRATE) * ONES;
        uint256 pp = uint256(TileTable.PLOT) * ONES;
        uint256 pi = uint256(TileTable.PICKUP_ITEM) * ONES;
        assembly ("memory-safe") {
            let n := mload(tiles)
            let src := add(tiles, 0x20)
            let hiAll := not(LO7)
            for { let o := 0 } lt(o, n) { o := add(o, 0x20) } {
                let v := mload(add(src, o))
                // the tail word: bytes past the grid read as 0x00 (no class byte)
                if gt(add(o, 0x20), n) { v := and(v, not(shr(shl(3, sub(n, o)), not(0)))) }
                // exact per-byte "x == 0" in the high bit: ~(((x & 7f..) + 7f..) | x | 7f..)
                let eA := not(or(or(add(and(xor(v, pa), LO7), LO7), xor(v, pa)), LO7))
                let eB := not(or(or(add(and(xor(v, pb), LO7), LO7), xor(v, pb)), LO7))
                let eP := not(or(or(add(and(xor(v, pp), LO7), LO7), xor(v, pp)), LO7))
                let eI := not(or(or(add(and(xor(v, pi), LO7), LO7), xor(v, pi)), LO7))
                found := or(found, or(or(iszero(iszero(and(or(eA, eB), hiAll))), shl(1, iszero(iszero(and(eP, hiAll))))), shl(2, iszero(iszero(and(eI, hiAll))))))
            }
        }
    }

    /// A fresh `tiles.length * layers` byte overlay: layer l byte i is 0x01 iff
    /// tiles[i] is `a` or `b` (pass a == b for one class), else 0x00.
    function overlay(bytes memory tiles, uint8 a, uint8 b, uint256 layers) internal pure returns (bytes memory ov) {
        uint256 n = tiles.length;
        ov = new bytes(n * layers);
        uint256 pa = uint256(a) * ONES;
        uint256 pb = uint256(b) * ONES;
        assembly ("memory-safe") {
            let src := add(tiles, 0x20)
            let dst := add(ov, 0x20)
            for { let o := 0 } lt(o, n) { o := add(o, 0x20) } {
                let v := mload(add(src, o))
                let eA := not(or(or(add(and(xor(v, pa), LO7), LO7), xor(v, pa)), LO7))
                let eB := not(or(or(add(and(xor(v, pb), LO7), LO7), xor(v, pb)), LO7))
                // 0x80 per matching byte -> 0x01
                let m := shr(7, and(or(eA, eB), not(LO7)))
                // the tail word: bytes past the grid stay 0x00
                if gt(add(o, 0x20), n) { m := and(m, not(shr(shl(3, sub(n, o)), not(0)))) }
                // a partial tail word on a multi-layer overlay is overwritten by
                // the next layer's copy below (layer 0 is written first)
                mstore(add(dst, o), m)
            }
            for { let l := 1 } lt(l, layers) { l := add(l, 1) } { mcopy(add(dst, mul(l, n)), dst, n) }
        }
    }
}
