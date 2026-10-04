// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// GAS PROFILE SIM — research harness (sims profile; research/gas-optimization.md).
// Measures the gas of the training / eval race hot path on the REAL product
// content (WorldBuilder worlds, Genesis founder weights):
//   PRODUCT|label|gas            WorldCampaign.train / probe / trial calls
//   RACE|label|kind|cars|train|ticks|gas   engine-direct races (QRaceEngine.runRace[Rules])
// Engine-direct races use the campaign's own cfg builders (CampaignLib.trainCfg /
// trialCfg + the world's ModeSpec and trainMask), so they are the races
// WorldCampaign.train/probe run, minus the campaign bookkeeping.
// Env: GP_RACES (8) races per engine-direct row.

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";

contract GasProfileSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockUSDC usdc;
    WorldBuilder.BuildResult r;
    string json;
    uint256 nRaces;
    uint32 world6Id;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockUSDC();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xD15));
        engine.setCaller(address(this), true);
        engine.setCaller(address(wc), true);
        r = WorldBuilder.build(tm, wc);
        world6Id = ContentBuilder.buildFarm(tm, wc, r.world1Id).worldId;
        json = vm.readFile("script/data/genesis-stars.json");
        nRaces = vm.envOr("GP_RACES", uint256(8));
    }

    function _founder(uint256 line) internal returns (uint256 carId) {
        string[3] memory names = ["ladder", "ring", "balanced"];
        carId = 0x57A00001 + line;
        if (engine.brainKind(carId) != 0) return carId;
        string[] memory raw = vm.parseJsonStringArray(json, string.concat(".", names[line], ".words"));
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(carId, 2, 1);
        engine.setNNBrainWeights(carId, words);
    }

    function _log(string memory a, uint256 g) internal pure {
        console2.log(string.concat("PRODUCT|", a, "|", vm.toString(g)));
    }

    /// W1 product path: bud a starter, train(1) x n (per-race), train(16), probe.
    function test_product_w1() public {
        address p = address(0xBEEF);
        uint256 petId = petNFT.mint(p);
        CampaignLib.bud(engine, _founder(0), petId, 77);
        usdc.mint(p, 1_000e6);
        vm.prank(p);
        usdc.approve(address(wc), type(uint256).max);
        vm.prank(p);
        wc.budFromPet(r.world1Id, 0, petId, 1234);
        uint256 g;
        for (uint256 k; k < 4; k++) {
            g = gasleft();
            vm.prank(p);
            wc.train(r.world1Id, 0, 0, 1);
            _log("W1.train1", g - gasleft());
        }
        vm.prank(p);
        wc.probe(r.world1Id, 0, 0); // reset the stop rule
        g = gasleft();
        vm.prank(p);
        wc.train(r.world1Id, 0, 0, 16);
        _log("W1.train16", g - gasleft());
        g = gasleft();
        vm.prank(p);
        (bool ok,, uint16[] memory st,) = wc.probe(r.world1Id, 0, 0);
        _log(string.concat("W1.probe.n", vm.toString(st.length), ok ? ".pass" : ".fail"), g - gasleft());
    }

    /// Engine-direct rows: (world, kind, cars, training).
    function test_races() public {
        _rows(r.world1Id, 2, 1, "W1");
        _rows(r.world1Id, 0, 1, "W1");
        _rows(r.world1Id, 2, 4, "W1");
        _rows(r.world2Id, 2, 1, "W2");
        _rows(r.world3Id, 3, 1, "W3");
        _rows(r.world4Id, 3, 1, "W4");
        _rows(r.world5Id, 2, 1, "W5");
        _rows(world6Id, 2, 1, "W6");
    }

    function _car(uint256 tag, uint8 kind, uint256 i) internal returns (uint256 id) {
        id = 0xCA000000 + tag * 16 + i;
        if (kind == 0) return id;
        uint256 f = _founder(i % 3);
        engine.setBrainKind(id, 2, uint32(id));
        engine.breedBrains(f, f, id, uint32(id), 15, 100);
        if (kind == 3) {
            uint256 id3 = id + 0x1000000;
            engine.promoteHeads(id, id3, 3, uint32(id));
            id = id3;
        }
    }

    uint256 tagN;

    /// one row only (for -vvvv traces): GP_WORLD (1..4), GP_KIND, GP_CARS
    function test_one() public {
        uint256 w = vm.envOr("GP_WORLD", uint256(1));
        uint32[5] memory ids = [uint32(0), r.world1Id, r.world2Id, r.world3Id, r.world4Id];
        _rows(ids[w], uint8(vm.envOr("GP_KIND", uint256(2))), vm.envOr("GP_CARS", uint256(1)), "ONE");
    }

    function _rows(uint32 w, uint8 kind, uint256 nCars, string memory wl) internal {
        (uint256[] memory rungs,,,,,,) = wc.worldInfo(w);
        WorldRegistry.ModeSpec memory m = wc.worldMode(w);
        (,,,,, uint16 mask) = wc.gateInfo(w);
        uint256[] memory ids = new uint256[](nCars);
        tagN++;
        for (uint256 i; i < nCars; i++) ids[i] = _car(tagN, kind, i);
        uint256 trk = rungs[rungs.length > 1 ? 1 : 0];
        for (uint256 t; t < 2; t++) {
            bool training = t == 0;
            uint256 tot;
            uint256 ticksTot;
            for (uint256 k; k < nRaces; k++) {
                QRaceEngine.RaceCfg memory cfg;
                if (training) {
                    cfg = CampaignLib.trainCfg(uint32(k * 7), 99, kind, m);
                    if (kind >= 3) cfg.nnTrainMask = mask;
                } else {
                    cfg = CampaignLib.trialCfg(0, kind, uint32(1000 + k), m);
                    if (nCars > 1) {
                        cfg.raceEps = new uint8[](nCars);
                        cfg.raceEps[0] = 5;
                    }
                }
                uint256 g = gasleft();
                CampaignLib.race(engine, CampaignLib.rulesOf(m), address(this), ids, trk, cfg);
                uint256 used = g - gasleft();
                (,, uint16 ticks,,,,,,) = engine.getLastRace(address(this));
                tot += used;
                ticksTot += ticks;
                console2.log(
                    string.concat(
                        "RACE|", wl, "|", vm.toString(kind), "|", vm.toString(nCars), "|", training ? "1" : "0", "|",
                        vm.toString(ticks), "|", vm.toString(used)
                    )
                );
            }
            console2.log(
                string.concat(
                    "MEAN|", wl, "|k", vm.toString(kind), "|c", vm.toString(nCars), training ? "|train|" : "|eval|",
                    vm.toString(ticksTot / nRaces), "|", vm.toString(tot / nRaces)
                )
            );
        }
    }
}
