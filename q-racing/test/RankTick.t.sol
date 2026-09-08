// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Pins the steps==ticks-alive invariant (refuted-quirk regression, 2026-08-29).
//
// A "goo/collision delays cost no steps so delayed cars dead-heat clean ones"
// quirk was reported in the line-spread research and then REFUTED by this
// test's first run: applyTileEffects runs steps++ every tick a car is
// unfinished — bounces, sticky skips, and RPS collision losses all cost
// exactly one step. Ranking by steps is therefore identical to ranking by
// finish tick, and the start-cell scuffle's outcome is already visible in the
// ranks (no D8 coin flip involved).
//
// Setup: race a converged brain against ITSELF from a single shared start
// cell (VENTURI research track). Both cars run the same line; the tick-1 RPS
// duel's loser is left in place WITH a step charged, so it finishes with
// exactly winner+1 steps and must rank second deterministically.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackDataCandidates} from "../script/TrackDataCandidates.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract RankTickTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 track;
    uint256 constant BRAIN = 42;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackDataCandidates.VENTURI();
        track = tm.addTrack(w, h, tiles);
        this.train();
    }

    function train() external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = BRAIN;
        for (uint32 s = 0; s < 560; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = 0xABCD + s * 137;
            cfg.alphaPpm = 100_000;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    function test_scuffleLossCostsOneStep_andRanksSecond() public {
        uint256[] memory ids = new uint256[](2);
        ids[0] = BRAIN;
        ids[1] = BRAIN;
        uint256 checked;
        for (uint32 r = 0; r < 24; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2); // greedy both: identical lines
            cfg.seed = 500 + r * 7919;
            vm.recordLogs();
            engine.runRace(address(this), ids, track, cfg);
            (,,,,,, bytes memory rankIdx, uint16[] memory steps, bytes memory fin)
                = engine.getLastRace(address(this));
            (,, , bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            if (fin[0] == 0 || fin[1] == 0) continue;   // need both finished
            if (rps.length != 3) continue;              // exactly one duel: the start scuffle
            uint8 duelWinner = uint8(rps[1]);
            uint8 duelLoser = uint8(rps[2]);
            // the blocked tick is charged as a step: loser = winner + 1
            assertEq(steps[duelLoser], steps[duelWinner] + 1, "collision loss costs exactly one step");
            // and the ranking sees it — no dead heat, no D8 coin
            assertEq(uint8(rankIdx[0]), duelWinner, "tick-1 RPS winner ranks first");
            checked++;
        }
        assertGt(checked, 8, "not enough clean single-duel races to be conclusive");
    }
}
