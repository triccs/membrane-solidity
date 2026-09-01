// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

/// RULING 4 regression: the rps event buffer used to be sized `maxTicks * 3 * 2`
/// (2 duels/tick). The collision loop in simulateTick marks resolved[j] but NOT
/// resolved[i], so the lowest-index car in a pile-up can duel EVERY other car in
/// a single tick — the true worst case is n-1 contentions/tick, not 2. Four
/// same-policy cars livelocking onto one tile therefore wrote 3 contentions/tick
/// and overflowed the 600-byte buffer with panic 0x32, reverting the whole race
/// (reproduced by the TrackForge session, which worked around it with distinct
/// brains + try/catch). The buffer is now sized for n-1 contentions/tick. These
/// tests drive the FIXED engine directly.
contract BufferOverflowTest is Test {
    TrackManager tm;
    QRaceEngine engine;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this)); // authorise this test as a caller
    }

    function ch(bytes1 c) internal pure returns (uint8 v) {
        if (c == "#") v = 0x11; else if (c == ".") v = 0x10;
        else if (c == "S") v = 0x18; else if (c == "F") v = 0x14; else v = 0x00;
    }

    /// The maximal pile-up: one start (all four clones spawn on the SAME cell),
    /// and the greedy blank policy bounces on the walled 'up' move, so all four
    /// stay stacked and duel 3-per-tick for the full tick budget. The finish is
    /// reachable (addTrack requires it) via a route the blank policy never takes.
    function boxTrack() internal returns (uint256 id) {
        string[5] memory rows = ["#####", "#.F.#", "#.#.#", "#.S.#", "#####"];
        bytes memory t = new bytes(25);
        for (uint256 y; y < 5; y++) {
            bytes memory b = bytes(rows[y]);
            for (uint256 x; x < 5; x++) t[y * 5 + x] = bytes1(ch(b[x]));
        }
        return tm.addTrack(5, 5, t);
    }

    /// Four clones, one shared start, blank policy -> exactly 3 contentions on
    /// every tick = maxTicks*3*3 = 900 event bytes, which OVERFLOWS the old
    /// 600-byte (2-duel/tick) buffer. The race must complete, not panic.
    function test_four_clone_pileup_overflows_old_buffer() public {
        uint256 box = boxTrack();
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = uint256(keccak256("clone"));
        uint8[] memory eps = new uint8[](4); // greedy clones

        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = eps;
        cfg.seed = 0xC0FFEE;
        cfg.contentionMode = 1; // D14 merit — production tier physics
        cfg.duelGame = 1;       // D17 Lane Blotto — production venue duel
        vm.recordLogs();
        engine.runRace(address(this), ids, box, cfg); // no try/catch: old buffer panics here
        (,, , bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());

        console2.log("event bytes logged", rps.length);
        // > 600 proves the old maxTicks*3*2 buffer would have overflowed; the
        // race nonetheless completed under the n-1 sizing.
        assertGt(rps.length, 600, "pile-up must exceed the old 600-byte buffer");
    }

    /// The faithful reported case: 4 CLONES of one brain on LEGEND's clustered
    /// starts, production physics, swept over many seeds — every race completes
    /// (the old engine reverted some of these with panic 0x32).
    function test_legend_four_clones_never_revert() public {
        (uint8 w, uint8 h, bytes memory t) = TrackData.LEGEND();
        uint256 leg = tm.addTrack(w, h, t);
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = uint256(keccak256("legend-clone"));
        uint8[] memory eps = new uint8[](4);
        for (uint32 r = 0; r < 60; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = 0xDEAD0000 + r * 7919;
            cfg.contentionMode = 1;
            cfg.duelGame = 1;
            engine.runRace(address(this), ids, leg, cfg); // must not revert
        }
    }
}
