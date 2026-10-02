// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// M5 vs THE FLOW W1 — research harness (sims profile), design-vs-implementation
// audit #3 / research/campaign-trials.md §9.4 + §12 (pre-registered there).
//
// The shipped M5 "Signs & mirrors" chapter (ContentBuilder.buildM5, MirrorChapter)
// is registered on the GATED flow W1 exactly as RegisterWorlds does. 24 W1-
// CERTIFIED NN brains from the byte-exact twin (test/fixtures/w1-certified-nn.json:
// 8 per Genesis starter line, the shipped-gate confirmation run) are loaded as
// pets and budded into W1. Per brain, two slots:
//   slot 0 CONTROL: the M5 exam untrained, then a probe of every W1 rung;
//   slot 1 DRILLED: 64 M5 flash-card races (MirrorChapter.trainChapter: full
//          eps arc, full alpha, no locks: it trains AROUND the gate), the exam,
//          then a probe of every W1 rung.
// Output: M5|line|seed|slot|meanA|meanB|passed|w1probes(4 bits)
//
// Run: FOUNDRY_PROFILE=sims forge test --offline --match-path test/M5FlowSim.t.sol -vv
//
// RESULT (2026-10-02, §12): exam 1/24 untrained, 0/24 drilled; W1 retention
// 22/24 control -> 5/24 drilled  =>  M5 RETIRED on gated worlds: MirrorChapter
// now refuses them (test_m5_refused_on_gated_w1). The measurement itself needs
// the pre-retirement MirrorChapter: it runs only with M5_LEGACY=1 on that
// revision (git show 3ccca378:q-racing/src/MirrorChapter.sol).

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MirrorChapter} from "../src/MirrorChapter.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";

contract M5FlowSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MirrorChapter mc;
    MockUSDC usdc;
    WorldBuilder.BuildResult r;
    uint32 cid;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockUSDC();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xD15));
        mc = new MirrorChapter(engine, wc);
        engine.setCaller(address(this), true);
        engine.setCaller(address(wc), true);
        engine.setCaller(address(mc), true);
        r = WorldBuilder.build(tm, wc);
        usdc.mint(address(this), 1e15);
        usdc.approve(address(wc), type(uint256).max);
    }

    function _w1Probes(uint8 slot) internal returns (uint256 bits) {
        for (uint256 k; k < 4; k++) {
            (bool ok,,,) = wc.probe(r.world1Id, slot, k);
            if (ok) bits |= 1 << k;
        }
    }

    function test_m5_refused_on_gated_w1() public {
        vm.expectRevert(MirrorChapter.GatedWorld.selector);
        this.buildM5Ext();
    }

    function buildM5Ext() external {
        cid = ContentBuilder.buildM5(tm, mc, r.world1Id).chapterId;
    }

    function test_m5_on_flow_w1() public {
        if (!vm.envOr("M5_LEGACY", false)) vm.skip(true);
        cid = ContentBuilder.buildM5(tm, mc, r.world1Id).chapterId;
        string memory json = vm.readFile("test/fixtures/w1-certified-nn.json");
        uint256 n = vm.envOr("M5_N", uint256(24));
        uint32 drill = uint32(vm.envOr("M5_DRILL", uint256(64)));
        for (uint256 i; i < n; i++) {
            string memory k = string.concat(".brains[", vm.toString(i), "]");
            string[] memory raw = vm.parseJsonStringArray(json, string.concat(k, ".words"));
            uint256[] memory words = new uint256[](raw.length);
            for (uint256 j; j < raw.length; j++) words[j] = vm.parseUint(raw[j]);
            uint256 pet = petNFT.mint(address(this));
            engine.setBrainKind(pet, 2, 1);
            engine.setNNBrainWeights(pet, words);
            uint256 line = vm.parseJsonUint(json, string.concat(k, ".line"));
            uint256 s = vm.parseJsonUint(json, string.concat(k, ".s"));
            for (uint8 slot; slot < 2; slot++) {
                wc.budFromPet(r.world1Id, slot, pet, uint32(1000 + i));
                if (slot == 1) {
                    for (uint32 d; d < drill; d += 16) mc.trainChapter(cid, r.world1Id, slot, 0, 16);
                }
                (uint32 a, uint32 b, bool passed) = mc.passChapter(cid, r.world1Id, slot);
                uint256 bits = _w1Probes(slot);
                console2.log(
                    string.concat(
                        "M5|", vm.toString(line), "|", vm.toString(s), "|", vm.toString(slot), "|", vm.toString(a), "|",
                        vm.toString(b), "|", passed ? "1" : "0", "|", vm.toString(bits)
                    )
                );
            }
        }
    }
}
