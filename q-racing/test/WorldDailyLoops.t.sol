// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldLoops, IWorldCampaignView} from "../src/WorldLoops.sol";
import {WorldRegistry, MS_WIN_EVENT_COUNT, MS_EV_DELIVER} from "../src/WorldRegistry.sol";
import {Bytes} from "../src/Bytes.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {DailyMazeSpec} from "../src/DailyMazeSpec.sol";
import {DailySpecs} from "../script/DailySpecs.sol";

/// Dailies v2 on the CAMPAIGN loop (WorldLoops): today's maze in the world's
/// style, head-to-head vs the world's ghost, tiered BYTES mint.
///
/// A bud that can finish TODAY'S maze is raised the only honest way a test can:
/// the test pre-rolls today's maze for the world on a private roller (the maze
/// is a pure function of (space, world, day)) and registers a COPY of it as the
/// world's rung. The daily itself then races the maze WorldLoops rolls — a
/// different trackId with identical tiles — so the bud is racing the real daily.
contract WorldDailyLoopsTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    WorldLoops wl;
    Bytes bytesTok;
    MockCDT cdt;
    WorldDailyMaze dm;

    address constant REV = address(0xD15);
    uint256 constant R = 40; // dailyReward
    uint256 constant T0_TS = 1_800_000_000;
    uint256 petId;

    function setUp() public {
        vm.warp(T0_TS);
        vm.roll(1000);
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        cdt = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), REV);
        bytesTok = new Bytes(address(this));
        wl = new WorldLoops(engine, IWorldCampaignView(address(wc)), bytesTok);
        engine.setCaller(address(wc), true);
        engine.setCaller(address(wl), true);
        bytesTok.setMinter(address(wl), true);
        dm = new WorldDailyMaze(tm);
        tm.setAuthor(address(dm), true);
        dm.setRoller(address(wl), true);
        wl.setDailyMaze(dm);
        petId = petNFT.mint(address(this));
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(wc), type(uint256).max);
    }

    /// Today's maze tiles for campaign world `worldId` under `s`, rolled on a
    /// private roller + TrackManager, then copied onto the live TrackManager.
    function _mazeCopy(uint32 worldId, DailyMazeSpec memory s) internal returns (uint256 copyId) {
        TrackManager tmp = new TrackManager();
        WorldDailyMaze pre = new WorldDailyMaze(tmp);
        tmp.setAuthor(address(pre), true);
        pre.setRoller(address(this), true);
        (bool ok, uint256 id) = pre.roll(1, worldId, s);
        assertTrue(ok, "today's maze rolls");
        (uint8 w, uint8 h,, bytes memory tiles,,) = tmp.getTrack(id);
        copyId = tm.addTrack(w, h, tiles);
    }

    function _rookie() internal returns (uint256 id) {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        id = tm.addTrack(w, h, tiles);
    }

    /// A racing world whose rung is a copy of today's maze.
    function _racingWorld(DailyMazeSpec memory s) internal returns (uint32 wid, uint256 rung) {
        uint32 expect = wc.worldCount() + 1;
        rung = _mazeCopy(expect, s);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        wid = wc.registerWorld(rungs, _rookie(), true);
        assertEq(wid, expect);
        wl.registerDaily(wid, R, true);
        wl.registerDailyMaze(wid, s);
    }

    function _raise(uint32 wid, uint8 slot, uint32 races) internal {
        wc.budFromPet(wid, slot, petId, uint32(0x4242 + slot));
        for (uint32 done; done < races; done += 16) wc.train(wid, slot, 0, 16);
    }

    function _todayMaze(uint32 wid) internal view returns (uint256 id) {
        bool rolled;
        bool ok;
        (rolled, ok, id) = dm.dailyOf(address(wl), wid, wl.today());
        assertTrue(rolled && ok, "rolled today");
    }

    function _w5Mode() internal pure returns (WorldRegistry.ModeSpec memory m) {
        m.winCondition = MS_WIN_EVENT_COUNT;
        m.winEventClass = MS_EV_DELIVER;
        m.carryEnabled = true;
        m.deliverReward = 40;
        m.tileClasses = hex"90a0";
    }

    function _farmMode() internal pure returns (WorldRegistry.ModeSpec memory m) {
        m.winCondition = MS_WIN_EVENT_COUNT;
        m.winEventClass = 2;
        m.winEventTeam = true;
        m.harvestReward = 25;
        m.ripenTicks = 2;
        m.tileClasses = hex"d0";
    }

    function _modeWorld(DailyMazeSpec memory s, WorldRegistry.ModeSpec memory m) internal returns (uint32 wid) {
        uint32 expect = wc.worldCount() + 1;
        uint256 rung = _mazeCopy(expect, s);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        wid = wc.registerWorldMode(rungs, _rookie(), true, 12, 100, s.maxTicks, m);
        assertEq(wid, expect);
        wl.registerDaily(wid, R, true);
        wl.registerDailyMaze(wid, s);
    }

    uint256 constant NO_GHOST = type(uint256).max;

    function _ghost(uint32 w, uint256 carId) internal {
        if (carId == NO_GHOST) wl.registerDailyGhost(w, 0, false);
        else wl.registerDailyGhost(w, carId, true);
    }

    function _bal() internal view returns (uint256) {
        return bytesTok.balanceOf(address(this));
    }

    // ============================================================ RACING

    /// The daily races TODAY'S MAZE (not a rung), rolled once and shared; a
    /// solo daily (ghost off) pays the base tier once.
    function test_daily_races_todays_maze_solo() public {
        (uint32 w, uint256 rung) = _racingWorld(DailySpecs.movement());
        _raise(w, 0, 160);
        _ghost(w, NO_GHOST);
        uint256 b0 = _bal();
        (bool a,) = wl.claimDaily(w, 0);
        assertTrue(a, "the bud raised on today's maze finishes it");
        uint256 maze = _todayMaze(w);
        assertTrue(maze != rung, "a fresh track, not the rung");
        (,, uint16 par, bytes memory tiles,,) = tm.getTrack(maze);
        (,,, bytes memory rungTiles,,) = tm.getTrack(rung);
        assertEq(keccak256(tiles), keccak256(rungTiles), "identical to the pre-rolled copy: (world, day) determinism");
        assertGt(par, 0);
        assertEq(_bal(), b0 + R, "base tier");
        wl.claimDaily(w, 0);
        assertEq(_bal(), b0 + R, "once per day");
        (, uint256 again) = wl.rollDaily(w);
        assertEq(again, maze, "stored once per (world, day)");
    }

    /// Head-to-head vs a blank ghost: finishing AHEAD pays the ghost tier,
    /// 2x the reward in total, once per day; the race is 2 cars.
    function test_beat_ghost_pays_double_once() public {
        (uint32 w,) = _racingWorld(DailySpecs.movement());
        _raise(w, 0, 160);
        wc.budFromPet(w, 2, petId, 0x999); // blank ghost
        _ghost(w, wc.budCarId(address(this), w, 2));
        uint256 b0 = _bal();
        uint256 g0 = gasleft();
        (bool a, uint16 st) = wl.claimDaily(w, 0);
        console.log("head-to-head daily claim gas (first of day, incl. the maze roll)", g0 - gasleft());
        (uint8 rank, uint16[] memory sts,) = _last();
        assertEq(sts.length, 2, "head-to-head");
        assertTrue(a);
        assertEq(rank, 0, "ahead of the ghost");
        assertEq(_bal(), b0 + 2 * R, "ghost tier = 2x in total");
        assertTrue(wl.dailyGhostClaimed(wl.today(), w, address(this)));
        assertTrue(wl.dailyClaimed(wl.today(), w, address(this)), "the ghost tier includes the base");
        // RETRY replays the identical race (block-stable seed, frozen brains)
        g0 = gasleft();
        (bool a2, uint16 st2) = wl.claimDaily(w, 0);
        console.log("head-to-head daily claim gas (maze already rolled)", g0 - gasleft());
        assertEq(a2, a);
        assertEq(st2, st, "identical replay");
        assertEq(_bal(), b0 + 2 * R, "each tier once per day");
    }

    /// Finishing BEHIND the ghost pays the base tier only; beating it later the
    /// same day pays the difference (ghost tier includes base: 2R total).
    function test_base_then_ghost_pays_difference() public {
        (uint32 w,) = _racingWorld(DailySpecs.movement());
        _raise(w, 0, 160);
        wc.budFromPet(w, 2, petId, 0x999);
        // the ghost is a clone-equal brain that is one tick faster today
        _ghost(w, wc.budCarId(address(this), w, 0));
        uint256 b0 = _bal();
        (bool a,) = wl.claimDaily(w, 0);
        (uint8 rank,,) = _last();
        assertTrue(a, "finished");
        assertEq(rank, 1, "behind the ghost");
        assertEq(_bal(), b0 + R, "base tier only");
        assertFalse(wl.dailyGhostClaimed(wl.today(), w, address(this)));
        // the owner swaps in a weaker ghost; beating it now pays only the rest
        _ghost(w, wc.budCarId(address(this), w, 2));
        wl.claimDaily(w, 0);
        assertEq(_bal(), b0 + 2 * R, "ghost tier tops up to 2R, never 3R");
    }

    /// Two DNFs: rank 0 without a finish is not a win — nothing pays.
    function test_both_dnf_pays_nothing() public {
        (uint32 w,) = _racingWorld(DailySpecs.movement());
        _raise(w, 1, 480); // this bud does not finish today's maze (measured)
        wc.budFromPet(w, 2, petId, 0x999);
        _ghost(w, wc.budCarId(address(this), w, 1));
        wl.rollDaily(w);
        uint256 b0 = _bal();
        uint256 g0 = gasleft();
        (bool a,) = wl.claimDaily(w, 2);
        console.log("head-to-head daily claim gas, both DNF (100 ticks, worst case)", g0 - gasleft());
        (uint8 rank,,) = _last();
        assertFalse(a);
        assertEq(rank, 0, "ranked first on progress");
        assertEq(_bal(), b0, "no finish, no ghost tier");
    }

    /// The daily ghost defaults to the registered WAGER ghost.
    function test_default_ghost_is_wager_ghost() public {
        (uint32 w,) = _racingWorld(DailySpecs.movement());
        wc.budFromPet(w, 2, petId, 0x999);
        uint256 g = wc.budCarId(address(this), w, 2);
        assertEq(wl.dailyGhostOf(w), 0, "no ghost: solo");
        wl.registerWorldGhost(w, g, true);
        assertEq(wl.dailyGhostOf(w), g, "the wager ghost by default");
        wl.registerDailyGhost(w, 0, false);
        assertEq(wl.dailyGhostOf(w), 0, "owner can run the daily solo");
    }

    /// A new day is a new maze (and the unrolled day falls back to the rung
    /// only if no valid maze exists — never for the shipped presets).
    function test_next_day_new_maze() public {
        (uint32 w,) = _racingWorld(DailySpecs.movement());
        (, uint256 t1) = wl.rollDaily(w);
        vm.warp(T0_TS + 1 days);
        (, uint256 t2) = wl.rollDaily(w);
        (,,, bytes memory a,,) = tm.getTrack(t1);
        (,,, bytes memory b,,) = tm.getTrack(t2);
        assertTrue(keccak256(a) != keccak256(b), "fresh maze every day");
    }

    function test_register_daily_maze_validated() public {
        (uint32 w,) = _racingWorld(DailySpecs.movement());
        DailyMazeSpec memory s = DailySpecs.delivery(); // items need carry: W1 has none
        vm.expectRevert(WorldLoops.BadMazeSpec.selector);
        wl.registerDailyMaze(w, s);
        s = DailySpecs.movement();
        s.w = 15;
        vm.expectRevert(WorldLoops.BadMazeSpec.selector);
        wl.registerDailyMaze(w, s);
        // campaign worlds may use the always-live crate / hurdle rows
        wl.registerDailyMaze(w, DailySpecs.shooting());
        wl.registerDailyMaze(w, DailySpecs.jumping());
        vm.prank(address(0xBAD));
        vm.expectRevert(WorldLoops.NotOwner.selector);
        wl.registerDailyMaze(w, s);
        vm.expectRevert(WorldLoops.DailyMazeAlreadySet.selector);
        wl.setDailyMaze(dm);
    }

    // ======================================================= MODE WORLDS

    /// W5-style DELIVERY daily (EVENT_COUNT / EV_DELIVER): the ghost tier is
    /// STRICTLY MORE deliveries than the ghost (items are shared: it is a race
    /// for them). Trained bud 2 vs blank ghost 0 -> 2R.
    function test_delivery_more_events_than_ghost() public {
        uint32 w = _modeWorld(DailySpecs.delivery(), _w5Mode());
        _raise(w, 0, 160);
        wc.budFromPet(w, 2, petId, 0x999);
        _ghost(w, wc.budCarId(address(this), w, 2));
        wl.rollDaily(w);
        uint256 b0 = _bal();
        uint256 g0 = gasleft();
        (bool a,) = wl.claimDaily(w, 0);
        console.log("delivery head-to-head daily claim gas (60 ticks, maze rolled)", g0 - gasleft());
        (, uint16[] memory dv) = engine.getLastRaceCarry(address(this));
        assertTrue(a);
        assertEq(dv.length, 2);
        assertEq(dv[0], 2, "bud delivered twice");
        assertEq(dv[1], 0, "ghost none");
        assertEq(_bal(), b0 + 2 * R, "more events than the ghost: ghost tier");
    }

    /// A blank bud vs a trained ghost: 0 deliveries — nothing.
    function test_delivery_no_event_no_pay() public {
        uint32 w = _modeWorld(DailySpecs.delivery(), _w5Mode());
        _raise(w, 0, 160);
        wc.budFromPet(w, 2, petId, 0x999);
        _ghost(w, wc.budCarId(address(this), w, 0));
        uint256 b0 = _bal();
        (bool a,) = wl.claimDaily(w, 2);
        (, uint16[] memory dv) = engine.getLastRaceCarry(address(this));
        assertFalse(a);
        assertEq(dv[0], 0);
        assertEq(dv[1], 2, "the ghost took both items");
        assertEq(_bal(), b0);
    }

    /// W6-style FARM daily (EVENT_COUNT / EV_HARVEST, per-car tallies): fewer
    /// harvests than the ghost -> base only; more -> the ghost tier.
    function test_farm_ghost_comparison() public {
        uint32 w = _modeWorld(DailySpecs.farm(), _farmMode());
        _raise(w, 0, 160);
        _raise(w, 1, 320);
        wc.budFromPet(w, 2, petId, 0x999);
        _ghost(w, wc.budCarId(address(this), w, 0));
        uint256 b0 = _bal();
        (bool a,) = wl.claimDaily(w, 0);
        uint16[] memory hv = engine.getLastRaceHarvest(address(this));
        assertTrue(a);
        assertLt(hv[0], hv[1], "fewer harvests than the ghost");
        assertEq(_bal(), b0 + R, "base only");
        _ghost(w, wc.budCarId(address(this), w, 2));
        wl.claimDaily(w, 1);
        hv = engine.getLastRaceHarvest(address(this));
        assertGt(hv[0], hv[1], "more harvests than the ghost");
        assertEq(_bal(), b0 + 2 * R, "ghost tier tops up");
    }

    /// Legacy: a world with no maze spec keeps the rung-rotation daily.
    function test_no_spec_keeps_legacy_rung_daily() public {
        uint256 rung = _rookie();
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        uint32 w = wc.registerWorld(rungs, _rookie(), true);
        wl.registerDaily(w, R, true);
        vm.expectRevert(WorldLoops.NoDailyMaze.selector);
        wl.rollDaily(w);
        _raise(w, 0, 240);
        uint256 b0 = _bal();
        (bool a,) = wl.claimDaily(w, 0);
        assertTrue(a);
        assertEq(_bal(), b0 + R);
        (bool rolled,,) = dm.dailyOf(address(wl), w, wl.today());
        assertFalse(rolled, "no maze rolled for a spec-less world");
    }

    /// (car 0 rank, per-car steps, finished flags) of the last race run for this test.
    function _last() internal view returns (uint8 rank, uint16[] memory steps, bytes memory fin) {
        (,,,, rank,,, steps, fin) = engine.getLastRace(address(this));
    }
}
