// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// SOLO DAILY SKILL TARGET — DEFAULT profile (research/dailies-difficulty.md §7,
// lane ghosts-dailies 2026-10-04).
//
// WorldLoops.dailyTarget: a racing world's solo daily counts only within
// ceil(optimal x target / 10_000) ticks of the day's track (CurriculumLib.
// optimalTicks); an EVENT_COUNT world's needs >= target events. Checked on the
// campaign stack as RegisterWorlds builds it (WorldBuilder + ContentBuilder +
// DailySpecs.registerAll): the registered targets and families, the setter's
// bounds, and claimDaily on BOTH sides of the bar with a certified NN brain
// (the shipped daily ghosts' words, script/data/daily-ghosts.json).

import {Test, Vm} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldLoops, IWorldCampaignView} from "../src/WorldLoops.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {DailyMazeSpec} from "../src/DailyMazeSpec.sol";
import {CurriculumLib} from "../src/CurriculumLib.sol";
import {Bytes} from "../src/Bytes.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";
import {DailySpecs} from "../script/DailySpecs.sol";
import {GhostImport} from "../script/GhostImport.sol";

contract DailyTargetTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    MockCDT usdc;
    WorldCampaign wc;
    WorldLoops wl;
    WorldDailyMaze dm;
    Bytes bytesTok;
    WorldBuilder.BuildResult r;
    uint32[6] W;
    address constant P = address(0xB0B);
    uint32 constant DAY0 = 20_700;

    function setUp() public {
        vm.warp(uint256(DAY0) * 1 days + 3_600);
        vm.roll(1000);
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xD15));
        bytesTok = new Bytes(address(this));
        wl = new WorldLoops(engine, IWorldCampaignView(address(wc)), bytesTok);
        engine.setCaller(address(this), true);
        engine.setCaller(address(wc), true);
        engine.setCaller(address(wl), true);
        bytesTok.setMinter(address(wl), true);
        dm = new WorldDailyMaze(tm);
        tm.setAuthor(address(dm), true);
        dm.setRoller(address(wl), true);
        wl.setDailyMaze(dm);
        r = WorldBuilder.build(tm, wc);
        ContentBuilder.FarmResult memory f = ContentBuilder.buildFarm(tm, wc, r.world1Id);
        W = [r.world1Id, r.world2Id, r.world3Id, r.world4Id, r.world5Id, f.worldId];
        DailySpecs.registerAll(wl, W);
        for (uint256 i; i < 6; i++) wl.registerDaily(W[i], 10, true);
        usdc.mint(P, 1e12);
        vm.prank(P);
        usdc.approve(address(wc), type(uint256).max);
    }

    function _ghostWords(uint256 worldIdx) internal view returns (uint8 kind, uint256[] memory words) {
        GhostImport.Ghost memory g = GhostImport.parse(vm, vm.readFile(GhostImport.DATA_PATH), worldIdx);
        require(g.present, "ghost data");
        return (g.kind, g.words);
    }

    /// A bud of P in `worldId` slot 0 (rootable world) whose brain is `words`.
    function _bud(uint32 worldId, uint8 kind, uint256[] memory words) internal returns (uint256 carId) {
        uint256 pet = petNFT.mint(P);
        engine.setBrainKind(pet, kind, 1);
        engine.setNNBrainWeights(pet, words);
        vm.prank(P);
        wc.budFromPet(worldId, 0, pet, 7);
        carId = wc.budCarId(P, worldId, 0);
        engine.setNNBrainWeights(carId, words); // exactly the certified brain (budding mutates)
    }

    // ------------------------------------------------------------ registration
    function test_registerAll_sets_the_lane_targets_and_families() public view {
        assertEq(wl.dailyTarget(W[0]), 0, "W1: no target");
        assertEq(wl.dailyTarget(W[1]), DailySpecs.W2_TIME_TARGET_BPS, "W2: 1.25x time target");
        assertEq(wl.dailyTarget(W[2]), 0, "W3: no target");
        assertEq(wl.dailyTarget(W[3]), 0, "W4: no target");
        assertEq(wl.dailyTarget(W[4]), DailySpecs.W5_MIN_DELIVERIES, "W5: 2 deliveries");
        assertEq(wl.dailyTarget(W[5]), DailySpecs.W6_MIN_HARVESTS, "W6: 2 harvests");
        DailyMazeSpec memory s5 = wl.dailyMazeSpecOf(W[4]);
        assertEq(s5.w, 1, "W5 family draw");
        assertEq(s5.h, 5, "W5 family 5 (DMIX2)");
        assertEq(s5.maxTicks, 64, "W5 daily: 64 ticks");
    }

    function test_setDailyTarget_bounds() public {
        vm.expectRevert(WorldLoops.BadTarget.selector);
        wl.setDailyTarget(W[0], 9_999);
        vm.expectRevert(WorldLoops.BadTarget.selector);
        wl.setDailyTarget(W[0], 50_001);
        vm.expectRevert(WorldLoops.BadTarget.selector);
        wl.setDailyTarget(W[4], 17);
        vm.expectRevert(WorldLoops.BadWorld.selector);
        wl.setDailyTarget(999, 12_500);
        vm.prank(P);
        vm.expectRevert(WorldLoops.NotOwner.selector);
        wl.setDailyTarget(W[0], 12_500);
        wl.setDailyTarget(W[0], 10_000);
        wl.setDailyTarget(W[0], 50_000);
        wl.setDailyTarget(W[4], 16);
        wl.setDailyTarget(W[4], 0);
        assertEq(wl.dailyTarget(W[4]), 0);
    }

    // ------------------------------------------------------------ racing: time target
    /// claimDaily with a time target on a ROOTABLE copy of W2 (W2's lessons,
    /// Trial track and the W2 SPEED daily family) raced by a W1-certified
    /// brain (it ignores boost lanes, so it finishes the speed daily slower
    /// than optimal): the target exactly at its time pays, one bps tighter (a
    /// bar one tick lower) does not, and the race replays identically.
    function test_time_target_both_sides_of_the_bar() public {
        uint256[] memory rungs = new uint256[](2);
        rungs[0] = r.w2Rungs[0];
        rungs[1] = r.w2Rungs[1];
        (, uint256 trialTrack,,,,,) = wc.worldInfo(W[1]);
        uint32 w2 = wc.registerWorldFull(rungs, trialTrack, true, 600, 100, 0);
        wl.registerDailyMaze(w2, DailySpecs.venturiFamily());
        wl.registerDaily(w2, 10, true);
        (uint8 kind, uint256[] memory words) = _ghostWords(1);
        _bud(w2, kind, words);
        bool tested;
        for (uint32 k; k < 30 && !tested; k++) {
            uint32 day = DAY0 + k;
            vm.warp(uint256(day) * 1 days + 3_600);
            wl.setDailyTarget(w2, 0);
            vm.prank(P);
            (bool fin, uint16 steps) = wl.claimDaily(w2, 0);
            if (!fin) continue;
            (,, uint256 track) = dm.dailyOf(address(wl), w2, day);
            (uint8 w, uint8 h,, bytes memory tiles,, bytes memory starts) = tm.getTrack(track);
            uint16 opt = CurriculumLib.optimalTicks(w, h, tiles, starts);
            if (steps <= opt) continue; // an optimal run has no tighter bar inside the bounds
            // the TIGHTEST multiple whose bar ceil(opt x t / 1e4) is still `steps`;
            // one bps tighter, the bar is steps - 1
            uint256 tHit = (uint256(steps - 1) * 10_000) / opt + 1;
            wl.setDailyTarget(w2, uint16(tHit));
            vm.recordLogs();
            vm.prank(P);
            uint256 g0 = gasleft();
            (bool ok, uint16 s2) = wl.claimDaily(w2, 0); // the day's first TIMED claim: computes the optimal time
            g0 -= gasleft();
            emit log_named_uint("gas: first timed W2 claim of the day", g0);
            assertLt(g0, 15_000_000, "a timed claim stays under 15M gas");
            assertEq(s2, steps, "the race replays identically");
            assertTrue(ok, "a finish exactly at the bar counts");
            assertEq(wl.dailyTargetOf(w2, day, uint16(tHit)), steps, "the day's bar");
            Vm.Log[] memory logs = vm.getRecordedLogs();
            bytes32 sig = keccak256("DailyTimed(address,uint32,uint32,uint16,uint16)");
            bool timed;
            for (uint256 i; i < logs.length; i++) if (logs[i].topics[0] == sig) timed = true;
            assertTrue(timed, "DailyTimed emitted");
            uint256 tMiss = tHit - 1;
            if (tMiss < 10_000) continue;
            assertEq(wl.dailyTargetOf(w2, day, uint16(tMiss)), steps - 1, "one bps tighter: one tick lower");
            wl.setDailyTarget(w2, uint16(tMiss));
            vm.prank(P);
            (bool ok2,) = wl.claimDaily(w2, 0);
            assertFalse(ok2, "one tick over the bar does not count");
            tested = true;
        }
        assertTrue(tested, "found a day with a slower-than-optimal finish");
    }

    // ------------------------------------------------------------ EVENT_COUNT: the minimum
    /// A ROOTABLE copy of W5 (W5's lessons, Trial track and ModeSpec) so a
    /// test bud can enter it directly; the W5 daily (family 5, 64 ticks) and a
    /// 2-delivery minimum. achieved == (deliveries >= 2) on every day, and the
    /// same races at a minimum of 1 count on >= the days.
    function test_event_minimum() public {
        uint256[] memory rungs = new uint256[](2);
        rungs[0] = r.w5Rungs[0];
        rungs[1] = r.w5Rungs[1];
        (, uint256 trialTrack,,,,,) = wc.worldInfo(W[4]);
        uint32 w5 = wc.registerWorldMode(rungs, trialTrack, true, 10, 100, 64, WorldBuilder.w5Mode());
        wl.registerDailyMaze(w5, DailySpecs.deliveryFamily());
        wl.registerDaily(w5, 10, true);
        (uint8 kind, uint256[] memory words) = _ghostWords(5);
        _bud(w5, kind, words);
        uint256 two;
        uint256 gMax;
        for (uint32 k; k < 12; k++) {
            uint32 day = DAY0 + k;
            vm.warp(uint256(day) * 1 days + 3_600);
            wl.setDailyTarget(w5, 2);
            vm.prank(P);
            uint256 g0 = gasleft();
            (bool ok2,) = wl.claimDaily(w5, 0); // the day's first claim: rolls the DMIX2 track, races 64 ticks
            g0 -= gasleft();
            if (g0 > gMax) gMax = g0;
            (, uint16[] memory del) = engine.getLastRaceCarry(P);
            uint256 d0 = del.length > 0 ? del[0] : 0;
            assertEq(ok2, d0 >= 2, "minimum 2: achieved iff >= 2 deliveries");
            wl.setDailyTarget(w5, 1);
            vm.prank(P);
            (bool ok1,) = wl.claimDaily(w5, 0);
            assertEq(ok1, d0 >= 1, "minimum 1: the same race, >= 1 delivery");
            if (ok2) two++;
        }
        assertGt(two, 0, "the certified brain delivers both on some day");
        emit log_named_uint("gas: max first W5 claim of the day (roll + 64-tick race)", gMax);
        assertLt(gMax, 15_000_000, "a W5 daily claim (with the roll) stays under 15M gas");
    }
}
