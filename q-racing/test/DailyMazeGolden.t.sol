// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {DailyMaze} from "../src/DailyMaze.sol";
import {MazeGen, Learnability} from "../src/MazeGen.sol";

/// REGRESSION PIN — the PocketGP shared daily maze is byte-identical across the
/// world-dailies change (2026-09-28). The world-dailies generator
/// (src/WorldMazeGen.sol) REUSES MazeGen's carve/braid/open/start/finish
/// passes (their visibility went private -> internal, nothing else), so this
/// suite pins, with digests captured on the pre-change code:
///   * MazeGen.generate(11, 11, seed) for 8 days x 6 attempts (the exact seeds
///     DailyMaze.rollDailyMaze derives) + their Learnability.aliasPct;
///   * DailyMaze.rollDailyMaze end-to-end for the same 8 days (the stored
///     track's tiles, par and the recorded alias).
contract DailyMazeGoldenTest is Test {
    uint32 constant DAY0 = 20_700; // 2026-09-04 (any fixed day works)
    uint256 constant DAYS = 8;

    /// Captured 2026-09-28 on the pre-change MazeGen (commit 3d52fc3a).
    bytes32 constant GOLDEN_GEN = 0xbc434ae690b863d0a487c6a7ba61f5f5fec648bf5b3d095c04e043bcfb7b338b;
    bytes32 constant GOLDEN_ROLL = 0x91e089760b6c7790f882ad4785717dec3b4eb33a4c418f31ab797e5d9a4fa6da;

    function _genDigest() internal pure returns (bytes32 h) {
        for (uint32 d = DAY0; d < DAY0 + DAYS; d++) {
            for (uint256 attempt; attempt < 6; attempt++) {
                uint32 seed = uint32(uint256(keccak256(abi.encodePacked("maze-runners-daily", d, attempt))));
                bytes memory t = MazeGen.generate(11, 11, seed);
                h = keccak256(abi.encodePacked(h, keccak256(t), Learnability.aliasPct(t, 11, 11)));
            }
        }
    }

    function _rollDigest() internal returns (bytes32 h) {
        TrackManager tm = new TrackManager();
        DailyMaze dm = new DailyMaze(tm);
        tm.setAuthor(address(dm), true);
        for (uint32 d = DAY0; d < DAY0 + DAYS; d++) {
            vm.warp(uint256(d) * 1 days + 3_600);
            uint256 id = dm.rollDailyMaze();
            (uint8 w, uint8 hh, uint16 par, bytes memory tiles,,) = tm.getTrack(id);
            h = keccak256(abi.encodePacked(h, w, hh, par, keccak256(tiles), dm.lastDailyAlias()));
        }
    }

    function test_mazegen_generate_unchanged() public pure {
        assertEq(_genDigest(), GOLDEN_GEN, "MazeGen.generate + aliasPct byte-identical");
    }

    function test_pocketgp_daily_roll_unchanged() public {
        assertEq(_rollDigest(), GOLDEN_ROLL, "DailyMaze.rollDailyMaze byte-identical");
    }
}
