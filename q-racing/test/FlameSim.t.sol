// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// FIXED-COST SIM — research harness (sims profile, lane w4-trial-gas): where a
// kind-2 eval race's per-race overhead goes (forge --flamegraph runs out of
// memory decoding a race). Minimal setup: one engine, a W5 DTRIAL draw, a W1
// TRIAL draw and ROOKIE, a founder brain; 1-tick races in variants, cold and
// warm, plus the bare reads they make.
//   FIX|label|gas

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {FlowTracks} from "../script/FlowTracks.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {TrackData} from "../script/TrackData.sol";

contract FlameSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 w5trk;
    uint256 w5trk2;
    uint256 w1trk;
    uint256 rookie;
    uint256 car = 0xA11CE;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setCaller(address(this), true);
        w5trk = FlowTracks.add(tm, FlowTracks.KIND_DTRIAL, 1003);
        w5trk2 = FlowTracks.add(tm, FlowTracks.KIND_DTRIAL, 1004);
        w1trk = FlowTracks.add(tm, FlowTracks.KIND_TRIAL, 1003);
        (uint8 w, uint8 h, bytes memory t) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, t);
        string memory json = vm.readFile("script/data/genesis-stars.json");
        string[] memory raw = vm.parseJsonStringArray(json, ".ladder.words");
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(car, 2, 1);
        engine.setNNBrainWeights(car, words);
    }

    function _go(string memory label, uint256 trk, WorldRegistry.ModeSpec memory m, uint16 ticks) internal {
        QRaceEngine.RaceCfg memory cfg = CampaignLib.trialCfg(ticks, 2, 77, m);
        cfg.raceEps[0] = 0;
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        uint256 g0 = gasleft();
        engine.runRace(address(this), ids, trk, cfg);
        console2.log(string.concat("FIX|", label, "|", vm.toString(g0 - gasleft())));
    }

    function test_fixed_parts() public {
        WorldRegistry.ModeSpec memory none;
        WorldRegistry.ModeSpec memory w5 = WorldBuilder.w5Mode();
        (uint8 w, uint8 h,, bytes memory tiles,,) = tm.getTrack(w5trk);
        console2.log(string.concat("FIX|w5 track cells|", vm.toString(uint256(w) * h), " tiles ", vm.toString(tiles.length)));
        uint256 g0 = gasleft();
        tm.getTrack(w5trk2);
        console2.log(string.concat("FIX|getTrack cold w5|", vm.toString(g0 - gasleft())));
        g0 = gasleft();
        tm.getTrack(w5trk2);
        console2.log(string.concat("FIX|getTrack warm w5|", vm.toString(g0 - gasleft())));
        g0 = gasleft();
        engine.getNNBrain(car);
        console2.log(string.concat("FIX|getNNBrain cold|", vm.toString(g0 - gasleft())));
        _go("race1 w5 carry cold-track", w5trk, w5, 1);
        _go("race1 w5 carry warm", w5trk, w5, 1);
        _go("race1 w5 nomode warm", w5trk, none, 1);
        _go("race1 w1 nomode cold-track", w1trk, none, 1);
        _go("race1 w1 nomode warm", w1trk, none, 1);
        _go("race1 rookie warm-ish", rookie, none, 1);
        _go("race1 rookie warm", rookie, none, 1);
        _go("race2 w5 carry warm", w5trk, w5, 2);
        _go("race10 w5 carry warm", w5trk, w5, 10);
        _go("race44 w5 carry warm", w5trk, w5, 44);
        _go("race44 w5 nomode warm", w5trk, none, 44);
        g0 = gasleft();
        engine.getLastRaceCarry(address(this));
        console2.log(string.concat("FIX|getLastRaceCarry|", vm.toString(g0 - gasleft())));
    }

    /// Two 1-tick W5 carry races (cold, then warm) — the --decode-internal
    /// target (forge test --decode-internal -vvvv --match-test test_one).
    function test_one() public {
        WorldRegistry.ModeSpec memory w5 = WorldBuilder.w5Mode();
        _go("one cold", w5trk, w5, 1);
        _go("one warm", w5trk, w5, 1);
    }
}
