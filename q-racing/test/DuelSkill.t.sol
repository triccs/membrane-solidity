// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// DUEL SKILL vs LUCK — measures the coin-flip share of RPS duels under the
// legacy single-throw format vs D16 best-of-3.
//
// Legacy structural fact under measurement: a drawn throw (ta == tb) settles
// the ENTIRE duel by seeded coin (QRaceEngine.rpsDuel legacy path). Random
// play draws 1/3 of throws, so ~1/3 of duels carry zero skill content.
// Under D16 a drawn round re-throws — the coin survives only at the 7-round
// cap (a 1-1 or 0-0 exhaustion, vanishingly rare) — and both brains get
// per-round learning, so records grow faster per duel.
//
// Measurement trick: rpsDraws increments once per drawn THROW per car, so in
// legacy mode coinDecidedDuels == sum(draws)/2 exactly. Duel count comes from
// the rps event stream (3 bytes/event, one event per duel regardless of
// rounds).
//
// Run:  forge test --match-contract DuelSkill -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract DuelSkillTest is Test {
    TrackManager tm;
    uint256 constant NRACES = 60;

    function runArm(bool bo3) internal returns (uint256 duels, uint256 drawnThrows, uint256 throwsTotal) {
        // fresh engine per arm so RPS brains/counters start blank and paired
        // seeds see identical navigation
        tm = new TrackManager();
        QRaceEngine engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 track = tm.addTrack(w, h, tiles);

        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = 300 + i;
        for (uint32 r; r < NRACES; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](4);
            for (uint256 k; k < 4; k++) cfg.raceEps[k] = 20; // sloppy -> collisions
            cfg.seed = 4242 + r * 977;
            cfg.bo3Duels = bo3;
            vm.recordLogs();
            engine.runRace(address(0xBEEF), ids, track, cfg);
            (,, , bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            duels += rps.length / 3;
        }
        for (uint256 i; i < 4; i++) {
            (, uint32 wi, uint32 li, uint32 di) = engine.getRpsBrain(300 + i);
            drawnThrows += di;
            throwsTotal += wi + li + di;
        }
        drawnThrows /= 2; // each drawn throw counts once per car
        throwsTotal /= 2; // each round counts once per car
    }

    function test_coin_share_single_vs_bo3() public {
        (uint256 d1, uint256 draws1, uint256 t1) = runArm(false);
        console2.log(string.concat(
            "SINGLE duels=", vm.toString(d1),
            " coinDecided=", vm.toString(draws1),
            " throwsPerDuel(x100)=", vm.toString(d1 == 0 ? 0 : t1 * 100 / d1)
        ));
        (uint256 d2, uint256 draws2, uint256 t2) = runArm(true);
        console2.log(string.concat(
            "BO3 duels=", vm.toString(d2),
            " drawnThrows=", vm.toString(draws2), " (re-thrown, none decide)",
            " throwsPerDuel(x100)=", vm.toString(d2 == 0 ? 0 : t2 * 100 / d2)
        ));

        assertGt(d1, 100, "need a real duel sample");
        // legacy: drawn throws each decided a duel by coin — expect ~1/3
        assertGt(draws1 * 100 / d1, 15, "legacy coin share should be substantial (~33%)");
        // bo3: a duel takes first-to-2 decisive rounds, so >2 throws/duel on
        // average; per-duel learning is strictly richer than single-throw
        assertGt(t2 * 100 / d2, 200, "bo3 must average >2 throws per duel");
    }
}
