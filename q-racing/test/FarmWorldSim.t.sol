// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// W6 CO-OP FARM WORLD — TRIAL BAR MEASUREMENT (#32 grind protocol). Research
// harness, not a regression test (Sim.t.sol: excluded from the default suite).
//
// The farm world registers Farm2Sim's measured field + operating point
// (script/ContentBuilder.buildFarm). Its Trial bar is NOT in any prior
// measurement (Farm2Sim measured 2-pet co-op division of labor, not a solo
// certification bar), so this harness measures it on the REGISTERED geometry
// through the SHIPPED WorldCampaign.train / trial path, the exact protocol
// W5DeliverySim used for W5's bar:
//   INTENDED arm: a tabular bud raised on the field rung (wc.train, BUDGET
//                 races), then 40 rotating-seed Trials (trials rotate seeds
//                 per attempt — the grind).
//   BLIND arm:    an untrained bud, 40 Trials.
// meanX10 = harvests*10/8 over the 8 Trial races (HIGHER is better). The bar
// is the mid-gap of the perfect-separation window (BLIND max, INTENDED min].
//
// Run: FOUNDRY_PROFILE=sims forge test --match-contract FarmWorldSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";

contract FarmWorldSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockUSDC usdc;
    uint32 farm;
    uint256 petId;
    uint32 constant ATTEMPTS = 40;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockUSDC();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0x7EA5));
        engine.setCaller(address(wc), true);
        uint256 field = tm.addTrack(11, 8, ContentBuilder.farmFieldTiles());
        uint256 trial = tm.addTrack(11, 8, ContentBuilder.farmTrialTiles());
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = field;
        // rootable copy of the registered world (same tracks + mode) so the sim
        // can root buds directly; the bar arg is a placeholder — we read means.
        farm = wc.registerWorldMode(rungs, trial, true, 1, ContentBuilder.FARM_DNF, ContentBuilder.FARM_TICKS, ContentBuilder.farmMode());
        petId = petNFT.mint(address(this)); // tabular (kind 0) root
        usdc.mint(address(this), 1e15);
        usdc.approve(address(wc), type(uint256).max);
    }

    function _arm(string memory tag, uint8 slot, uint32 budget) internal returns (uint32 lo, uint32 hi) {
        wc.budFromPet(farm, slot, petId, uint32(0xFA00 + slot));
        for (uint32 d; d < budget; d += 16) wc.train(farm, slot, 0, 16);
        lo = type(uint32).max;
        uint32 sum;
        for (uint32 a; a < ATTEMPTS; a++) {
            (uint32 m,) = wc.trial(farm, slot);
            if (m < lo) lo = m;
            if (m > hi) hi = m;
            sum += m;
        }
        console2.log(string.concat("FARM arm=", tag, " budget=", vm.toString(uint256(budget)),
            " min=", vm.toString(uint256(lo)), " max=", vm.toString(uint256(hi)),
            " mean=", vm.toString(uint256(sum / ATTEMPTS))));
    }

    function test_farm_bar() public {
        (, uint32 blindHi) = _arm("BLIND", 0, 0);
        (uint32 i400,) = _arm("INTENDED", 1, 400);
        (uint32 i800,) = _arm("INTENDED", 2, 800);
        (uint32 i1600,) = _arm("INTENDED", 3, 1600);
        console2.log("FARM blindMax", blindHi);
        console2.log("FARM intendedMin 400/800/1600", i400, i800);
        console2.log("FARM intendedMin 1600", i1600);
        assertGt(uint256(ATTEMPTS), 0, "apparatus");
    }
}
