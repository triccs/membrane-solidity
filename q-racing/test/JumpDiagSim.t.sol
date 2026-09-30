// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// W3 diagnostic (research harness): a W1-certified NN (test/fixtures/gate-nn.json)
// promoted to kind 3 and raised JUMP-head-only (mask 0x100) on the W3 R0 corridor;
// eval (greedy) on R0 and on HJ1 flow draws after each block.
import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {FlowTracks} from "../script/FlowTracks.sol";

contract JumpDiagSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256[] ids;
    uint256 r0;
    uint256[4] hj;
    uint256[4] w1t;

    uint8 evEps;

    function _ev(uint256 t, uint32 seed) internal returns (uint16) {
        WorldRegistry.ModeSpec memory m;
        QRaceEngine.RaceCfg memory cfg = CampaignLib.trialCfg(0, 3, seed, m);
        cfg.raceEps[0] = evEps;
        (, bool fin, uint16 st) = engine.runRace(address(this), ids, t, cfg);
        return fin ? st : 0;
    }

    function test_jump() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setCaller(address(this), true);
        r0 = WorldBuilder._buildR0Hurdle(tm);
        for (uint256 i; i < 4; i++) hj[i] = FlowTracks.add(tm, uint8(vm.envOr("JD_KIND", uint256(5))), 100 + i);
        for (uint256 i; i < 4; i++) w1t[i] = FlowTracks.add(tm, FlowTracks.KIND_TRIAL, 1000 + i);
        uint256 lesson = vm.envOr("JD_TRAIN_HJ", uint256(0)) == 1 ? hj[0] : r0;
        string memory json = vm.readFile("test/fixtures/gate-nn.json");
        string[] memory raw = vm.parseJsonStringArray(json, ".words");
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(0xB0, 2, 1);
        engine.setNNBrainWeights(0xB0, words);
        engine.promoteHeads(0xB0, 0xB0, 3, 1);
        ids.push(0xB0);
        WorldRegistry.ModeSpec memory m;
        uint16 mask = uint16(vm.envOr("JD_MASK", uint256(0x100)));
        {
            string memory s0 = "W1 before:";
            for (uint256 k; k < 4; k++) s0 = string.concat(s0, " ", vm.toString(_ev(w1t[k], 5 + uint32(k))));
            console2.log(s0);
        }
        for (uint32 blk; blk < uint32(vm.envOr("JD_BLOCKS", uint256(12))); blk++) {
            for (uint32 i = blk * 32; i < blk * 32 + 32; i++) {
                QRaceEngine.RaceCfg memory cfg = CampaignLib.trainCfg(i, 777, 3, m);
                cfg.nnTrainMask = mask;
                engine.runRace(address(this), ids, lesson, cfg);
            }
            string memory s = string.concat("BLK|", vm.toString(blk), "|r0 ", vm.toString(_ev(r0, 5)), "|hj");
            for (uint256 k; k < 4; k++) s = string.concat(s, " ", vm.toString(_ev(hj[k], 5 + uint32(k))));
            s = string.concat(s, "|w1");
            for (uint256 k; k < 4; k++) s = string.concat(s, " ", vm.toString(_ev(w1t[k], 5 + uint32(k))));
            evEps = 4;
            s = string.concat(s, "|eps4 r0 ", vm.toString(_ev(r0, 9)), " hj ", vm.toString(_ev(hj[0], 9)));
            evEps = 0;
            console2.log(s);
        }
    }
}
