// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// W6 FARM WORLD — registration + smoke (DEFAULT profile). Owner ruling
// 2026-09-27 #10 (co-op farming GO); rebuilt 2026-10-03 on the W1 FLOW
// convention (research/campaign-trials.md s23): plot pockets east of the flow
// route's down runs, ripen 1, a pooled EVENT_COUNT Trial, W1 lineage retention.
// The world is registered through script/ContentBuilder.buildFarm (the same call
// RegisterWorlds.s.sol makes, right after WorldBuilder.build's W1-W5):
// WorldCampaign.registerWorldMode with a frozen ModeSpec (PLOT 0xD0, EVENT_COUNT
// on EV_HARVEST) with TEAM SCORING and individual credit (owner default, #47).

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldRegistry, ModeCfgLib, MS_WIN_EVENT_COUNT} from "../src/WorldRegistry.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";
import {FlowTracks} from "../script/FlowTracks.sol";

contract FarmWorldTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockUSDC usdc;
    ContentBuilder.FarmResult f;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockUSDC();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0x7EA5));
        engine.setCaller(address(wc), true);
        engine.setCaller(address(this), true);
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc); // W1..W5
        f = ContentBuilder.buildFarm(tm, wc, r.world1Id);
        usdc.mint(address(this), 1e12);
        usdc.approve(address(wc), type(uint256).max);
    }

    function test_farm_world_registered() public view {
        assertEq(f.worldId, 6, "the sixth campaign world");
        (uint256[] memory rungs, uint256 trial, bool rootable, bool live, uint32 bar, uint16 dnf, uint16 ticks) =
            wc.worldInfo(f.worldId);
        assertEq(rungs.length, 1);
        assertEq(rungs[0], f.field);
        assertEq(trial, f.trial);
        assertTrue(trial != rungs[0], "trial is never a rung");
        assertFalse(rootable, "branch-in world (W3-W5 pattern)");
        assertTrue(live);
        assertEq(bar, ContentBuilder.FARM_TRIAL_BAR_X10);
        assertGt(bar, 0);
        assertEq(dnf, 100);
        assertEq(ticks, ContentBuilder.FARM_TICKS, "the W6 tick budget");
        WorldRegistry.ModeSpec memory m = wc.worldMode(f.worldId);
        assertEq(m.winCondition, MS_WIN_EVENT_COUNT);
        assertEq(m.winEventClass, 2, "EV_HARVEST");
        assertTrue(m.winEventTeam, "TEAM scoring (team-sum tally)");
        assertEq(m.harvestReward, ContentBuilder.FARM_HARVEST_REWARD, "harvest reward");
        assertFalse(m.harvestTeam, "individual credit (owner default post-#47)");
        assertEq(m.ripenTicks, 1, "ripen 1: tend, step out, step back in");
        assertEq(m.tileClasses, hex"d0", "PLOT");
        assertFalse(m.carryEnabled);
        // the field lesson carries 2 plot pockets (FlowTracks KIND_FFIELD)
        (,,, bytes memory tiles,,) = tm.getTrack(f.field);
        uint256 plots;
        for (uint256 i; i < tiles.length; i++) if (uint8(tiles[i]) == 0xD0) plots++;
        assertEq(plots, 2);
    }

    /// Smoke: one CO-OP race — two pets under the world's frozen mode on the
    /// two-lane co-op field (ContentBuilder.farmFieldTiles, the Farm2Sim field:
    /// two starts, ten plots) — tallies harvests per car (the finish tile is an
    /// anchor; only HARVEST WORK DONE — the field emptied — finishes a car).
    function test_farm_coop_race_smoke() public {
        uint256 field = tm.addTrack(11, 8, ContentBuilder.farmFieldTiles());
        uint256[] memory ids = new uint256[](2);
        ids[0] = 0xF1;
        ids[1] = 0xF2;
        // a little co-training so the pair actually tends + harvests
        for (uint32 s; s < 300; s++) {
            QRaceEngine.RaceCfg memory t;
            t.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            t.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            t.decay = true;
            t.raceEps = new uint8[](0);
            t.seed = 0xC0 + s * 137;
            t.alphaPpm = 100_000;
            t.maxTicks = 30;
            t = ModeCfgLib.applyMode(t, wc.worldMode(f.worldId));
            engine.runRace(address(this), ids, field, t);
        }
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](2);
        cfg.raceEps[0] = 4;
        cfg.raceEps[1] = 4;
        cfg.maxTicks = 30;
        cfg.seed = 0xFA2;
        cfg = ModeCfgLib.applyMode(cfg, wc.worldMode(f.worldId));
        engine.runRace(address(this), ids, field, cfg);
        uint16[] memory h = engine.getLastRaceHarvest(address(this));
        assertEq(h.length, 2, "per-car harvest tally armed");
        assertGt(uint256(h[0]) + uint256(h[1]), 0, "the co-op pair harvests");
    }

    /// Smoke of the campaign path on the SAME tracks + mode (a rootable twin, so
    /// no certified movement bud is needed): wc.train + wc.trial score the
    /// world's OWN event class (EV_HARVEST) — the eventTally fix; before it the
    /// trial read the CARRY tally and a farm bud scored 0 forever.
    function test_farm_campaign_trial_scores_harvests() public {
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = f.field;
        // twin trial = a fresh FFIELD draw (tiles never a rung; isolates the
        // SCORING path from the transfer question the twin measures)
        (uint8 tw, uint8 th, bytes memory tt) = FlowTracks.tiles(FlowTracks.KIND_FFIELD, 7);
        uint256 twinTrial = tm.addTrack(tw, th, tt);
        uint32 twin = wc.registerWorldMode(rungs, twinTrial, true, 1, 100, ContentBuilder.FARM_TICKS, ContentBuilder.farmMode());
        uint256 pet = petNFT.mint(address(this));
        wc.budFromPet(twin, 0, pet, 0xFA);
        for (uint32 d; d < 480; d += 16) wc.train(twin, 0, 0, 16);
        (uint32 meanX10,) = wc.trial(twin, 0);
        assertGt(meanX10, 0, "a raised farm bud's Trial counts harvests");
    }

    // ---------------------------------------------- HARVEST WORK DONE (rules v1)
    // QRulesV1.fieldDone (2026-10-03, research/campaign-trials.md s23-s25): an
    // EVENT_COUNT car that harvests the field's LAST plot is done (stops like a
    // finisher, earns the finish bonus); the finish tile stays an anchor only.

    /// one random-walking car in a 1-wide corridor: start, ONE plot, road, the
    /// finish anchor. ripen 1: enter (tend), step out, step back in (harvest).
    function _corridor(bool extraUnreachablePlot) internal returns (uint256) {
        // row 1: # S D . F # [D #]   (the extra plot is walled off on every side)
        bytes memory t = extraUnreachablePlot
            ? bytes(hex"1111111111111111" hex"1118D0101411D011" hex"1111111111111111")
            : bytes(hex"111111111111" hex"1118D0101411" hex"111111111111");
        return tm.addTrack(extraUnreachablePlot ? 8 : 6, 3, t);
    }

    function _walk(uint256 track, uint256 nCars) internal returns (bool fin, uint16 steps, uint16[] memory h) {
        uint256[] memory ids = new uint256[](nCars);
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](nCars);
        for (uint256 i; i < nCars; i++) {
            ids[i] = 0xAB00 + i;
            cfg.raceEps[i] = 100; // a pure random walk
        }
        cfg.maxTicks = 100;
        cfg.seed = 0x5EED;
        cfg = ModeCfgLib.applyMode(cfg, wc.worldMode(f.worldId));
        (, fin, steps) = engine.runRace(address(this), ids, track, cfg);
        h = engine.getLastRaceHarvest(address(this));
    }

    function test_harvest_work_done_finishes_the_car() public {
        (bool fin, uint16 steps, uint16[] memory h) = _walk(_corridor(false), 1);
        assertEq(h[0], 1, "the one plot harvested");
        assertTrue(fin, "emptying the field finishes the car (HARVEST WORK DONE)");
        assertLt(steps, 100, "the race ends early: no idle tail to the tick budget");
    }

    function test_harvest_work_done_needs_the_whole_field() public {
        // the same corridor plus a walled-off plot: the field is never empty
        (bool fin, uint16 steps, uint16[] memory h) = _walk(_corridor(true), 1);
        assertEq(h[0], 1, "the reachable plot harvested");
        assertFalse(fin, "a plot left: not done; the finish tile is an anchor only");
        assertEq(steps, 100, "runs to the tick budget");
    }

    /// Shared field, two cars (co-op): only the car that harvests the LAST plot
    /// is marked done; its partner keeps running (declared, campaign-trials s25).
    function test_harvest_work_done_shared_field_only_the_harvester() public {
        // row 1: # S D S . F #   two starts beside one shared plot
        bytes memory t = hex"11111111111111" hex"1118D018101411" hex"11111111111111";
        (bool fin,, uint16[] memory h) = _walk(tm.addTrack(7, 3, t), 2);
        assertEq(uint256(h[0]) + uint256(h[1]), 1, "the one shared plot is harvested once");
        assertEq(fin, h[0] == 1, "the subject is done iff it harvested the last plot");
    }
}
