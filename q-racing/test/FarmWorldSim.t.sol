// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// W6 CO-OP FARM WORLD — TRIAL BAR MEASUREMENT (#32 grind protocol). Research
// harness, not a regression test (Sim.t.sol: excluded from the default suite).
//
// v2 (2026-09-27 owner follow-up: v1 was one bud per arm): >=5 buds (seeds) per
// arm/budget, 40 rotating-seed Trials per bud, on the REGISTERED geometry through
// the SHIPPED WorldCampaign.train / trial path (the W5DeliverySim protocol):
//   INTENDED  — raised on the registered field rung for BUDGET races
//               (budgets 200 / 400 / 800 / 1600, one test per budget)
//   BLIND     — untrained bud (empty brain)
//   MEMORIZER — raised 800 races on a ONE-LANE field (left lane x=2 only,
//               the other lane walled): it learns one fixed route; the trial's
//               lanes are at x=1/x=9, so the route does not transfer
// meanX10 = harvests*10/8 over the 8 Trial races (HIGHER is better). Per bud:
//   "FARM2 arm=.. budget=.. seed=.. min=.. max=.. mean=.."
// The bar is placed in the separation window (max over BLIND+MEMORIZER bud
// maxima, min over non-collapsed INTENDED bud minima]; collapsed raises (a bud
// whose 40-attempt MEAN is at blind level) are counted separately — a failed
// raise failing its Trial is correct behaviour, not overlap.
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
    uint32 farm;   // registered geometry (rootable twin)
    uint32 memo;   // one-lane memorizer world, same trial track
    uint256 petId;
    uint32 constant ATTEMPTS = 40;
    uint8 constant SEEDS = 5;

    function _oneLane() internal pure returns (bytes memory t) {
        t = ContentBuilder.farmFieldTiles();
        for (uint256 y = 2; y <= 6; y++) t[y * 11 + 8] = bytes1(uint8(0x11)); // wall the right lane
    }

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockUSDC();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0x7EA5));
        engine.setCaller(address(wc), true);
        uint256 field = tm.addTrack(11, 8, ContentBuilder.farmFieldTiles());
        uint256 trial = tm.addTrack(11, 8, ContentBuilder.farmTrialTiles());
        uint256 lane = tm.addTrack(11, 8, _oneLane());
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = field;
        farm = wc.registerWorldMode(rungs, trial, true, 1, ContentBuilder.FARM_DNF, ContentBuilder.FARM_TICKS, ContentBuilder.farmMode());
        rungs[0] = lane;
        memo = wc.registerWorldMode(rungs, trial, true, 1, ContentBuilder.FARM_DNF, ContentBuilder.FARM_TICKS, ContentBuilder.farmMode());
        petId = petNFT.mint(address(this)); // tabular (kind 0) root
        usdc.mint(address(this), 1e15);
        usdc.approve(address(wc), type(uint256).max);
    }

    function _bud(string memory tag, uint32 world, uint8 slot, uint32 budget) internal {
        wc.budFromPet(world, slot, petId, uint32(0xFA00) + uint32(slot) * 7919 + budget);
        for (uint32 d; d < budget; d += 16) wc.train(world, slot, 0, 16);
        uint32 lo = type(uint32).max;
        uint32 hi;
        uint32 sum;
        for (uint32 a; a < ATTEMPTS; a++) {
            (uint32 m,) = wc.trial(world, slot);
            if (m < lo) lo = m;
            if (m > hi) hi = m;
            sum += m;
        }
        console2.log(string.concat("FARM2 arm=", tag, " budget=", vm.toString(uint256(budget)),
            " seed=", vm.toString(uint256(slot)), " min=", vm.toString(uint256(lo)),
            " max=", vm.toString(uint256(hi)), " mean=", vm.toString(uint256(sum / ATTEMPTS))));
    }

    function _intended(uint32 budget) internal {
        for (uint8 s; s < SEEDS; s++) _bud("INTENDED", farm, s, budget);
    }

    function test_farm_blind() public { for (uint8 s; s < SEEDS; s++) _bud("BLIND", farm, s, 0); }
    function test_farm_memorizer() public { for (uint8 s; s < SEEDS; s++) _bud("MEMORIZER", memo, s, 800); }
    function test_farm_i200() public { _intended(200); }
    function test_farm_i400() public { _intended(400); }
    function test_farm_i800() public { _intended(800); }
    function test_farm_i1600() public { _intended(1600); }
}
