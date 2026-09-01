// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

/// Differential trace vs the JS reference engine (scratchpad/game/diff-trace.js).
/// Same track, same seed, fixed epsilon 50%, no decay, alpha 0.1.
contract DiffTest is Test {
    function test_dump_trace() public {
        TrackManager tm = new TrackManager();
        QRaceEngine engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 id = tm.addTrack(w, h, tiles);

        uint256[] memory ids = new uint256[](1);
        ids[0] = 777;
        QRaceEngine.RaceCfg memory cfg;
        cfg.training = true;
        cfg.epsPct = 50;
        cfg.decay = false;
        cfg.raceEps = new uint8[](0);
        cfg.seed = 4242;
        cfg.alphaPpm = 100_000;
        vm.recordLogs();
        engine.runRace(address(0xBEEF), ids, id, cfg);

        (,, uint16 ticks,,,,,,) = engine.getLastRace(address(0xBEEF));
        (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
        string memory line = "TRACE ";
        for (uint256 i; i <= ticks; i++) {
            line = string.concat(line, vm.toString(uint8(pbp[i * 3])), ",", vm.toString(uint8(pbp[i * 3 + 1])), ";");
        }
        console2.log(line);
        console2.log("ticks", ticks);

        (uint32[] memory hashes, uint32[] memory q) = engine.getBrain(777);
        for (uint256 i; i < hashes.length; i++) {
            console2.log(string.concat("Q ", vm.toString(hashes[i]), " ", vm.toString(q[i])));
        }
    }
}
