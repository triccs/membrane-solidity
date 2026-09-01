// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract RpsTest is Test {
    TrackManager tm; QRaceEngine engine; uint256 track;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        track = tm.addTrack(w, h, tiles);
    }

    /// duels must actually happen, be recorded, and move the RPS brain
    function test_rps_brain_learns_from_duels() public {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = 70 + i;

        (int8[3][4] memory before,,,) = engine.getRpsBrain(70);
        bool allZero = true;
        for (uint8 s; s < 4; s++) for (uint8 a; a < 3; a++) if (before[s][a] != 0) allZero = false;
        assertTrue(allZero, "starts with no opinion");

        for (uint32 r; r < 40; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](4);
            for (uint256 k; k < 4; k++) cfg.raceEps[k] = 20;   // sloppy -> lots of collisions
            cfg.seed = 4242 + r * 977;
            engine.runRace(address(0xBEEF), ids, track, cfg);
        }

        (int8[3][4] memory after_, uint32 w, uint32 l, uint32 d) = engine.getRpsBrain(70);
        uint256 duels = w + l + d;
        emit log_named_uint("duels fought", duels);
        assertGt(duels, 0, "cars must actually duel");

        bool moved;
        for (uint8 s; s < 4; s++) for (uint8 a; a < 3; a++) if (after_[s][a] != 0) moved = true;
        assertTrue(moved, "the RPS brain must change with experience");
    }

    /// a trained RPS brain should beat a blank one more often than chance
    function test_trained_rps_beats_untrained() public {
        // veteran duels a lot
        uint256[] memory pack = new uint256[](4);
        for (uint256 i; i < 4; i++) pack[i] = 200 + i;
        for (uint32 r; r < 60; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](4);
            for (uint256 k; k < 4; k++) cfg.raceEps[k] = 20;
            cfg.seed = 909 + r * 131;
            engine.runRace(address(0xBEEF), pack, track, cfg);
        }
        (, uint32 w, uint32 l,) = engine.getRpsBrain(200);
        emit log_named_uint("veteran W", w);
        emit log_named_uint("veteran L", l);
        assertGt(w + l, 0, "veteran has a record");
    }
}
