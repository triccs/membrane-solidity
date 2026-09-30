// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Parity pin for the offline engine twin (research/campaign-trials.md §5):
// a ring-line bud trained on ROOKIE then the 1J/3J ladders, eval'd on the W1
// lead-in trial and the ladders; prints per-race eval steps and the weight
// words so the twin (scratch qeng.c) can be diffed byte for byte.
import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {TrackData} from "../script/TrackData.sol";

contract TwinParitySim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256[] ids;

    function _train(uint256 a, uint256 b, uint32 from, uint32 to) internal {
        WorldRegistry.ModeSpec memory m;
        for (uint32 i = from; i < to; i++) {
            engine.runRace(address(this), ids, i % 2 == 0 ? a : b, CampaignLib.trainCfg(i, 4242, 2, m));
        }
    }

    function _ev(string memory s, uint256 t, uint32 base) internal returns (string memory) {
        WorldRegistry.ModeSpec memory m;
        for (uint32 i; i < 4; i++) {
            (, bool fin, uint16 st) = engine.runRace(address(this), ids, t, CampaignLib.trialCfg(0, 2, base + i * 977, m));
            s = string.concat(s, "|", vm.toString(fin ? st : 0));
        }
        return s;
    }

    uint256 rook;
    uint256 t6;
    uint256 j1;
    uint256 j3;

    function _tracks() internal {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rook = tm.addTrack(w, h, tiles);
    }

    function _tracks2() internal {
        t6 = WorldBuilder.buildLeadLadder(tm, 7, 0x21, 4);
    }

    function _tracks3() internal {
        j1 = WorldBuilder._buildLadder(tm, 1, 0xA1);
        j3 = WorldBuilder._buildLadder(tm, 3, 0xB2);
    }

    function test_twin() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setCaller(address(this), true);
        _tracks();
        _tracks2();
        _tracks3();
        string memory json = vm.readFile("script/data/genesis-stars.json");
        string[] memory raw = vm.parseJsonStringArray(json, ".ring.words");
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(0x57A00002, 2, 1);
        engine.setNNBrainWeights(0x57A00002, words);
        CampaignLib.bud(engine, 0x57A00002, 0xC0FFEE, 777);
        ids.push(0xC0FFEE);
        _train(rook, rook, 0, 120);
        _train(j1, j3, 120, 400);
        string memory s = _ev("EV", t6, 9000);
        s = _ev(s, j3, 5000);
        s = _ev(s, j1, 7000);
        console2.log(s);
        (, uint256[] memory ww) = engine.getNNBrain(0xC0FFEE);
        console2.log(string.concat("NNW|", vm.toString(abi.encodePacked(ww))));
    }
}
