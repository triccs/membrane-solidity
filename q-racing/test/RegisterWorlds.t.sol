// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// REGISTER-WORLDS REGRESSION TEST — DEFAULT profile (fast, no research sim).
//
// Exercises the exact same script/WorldBuilder.sol#build() entrypoint that
// script/RegisterWorlds.s.sol calls, against a fresh TrackManager +
// QRaceEngine + PetNFT + WorldCampaign stack, and asserts the resulting
// world shape matches the spec: World 1 "Movement" (11 rungs, rootable,
// the lead-in Trial, bar 700 MEASURED 2026-09-28) and World 2 "Venturi" (4 rungs, not rootable, Trial bar
// 600), sharing the 0x0A/0x0B venturi tracks, with neither world's Trial
// track appearing in its own rung list. test_build_registers_verb_worlds
// covers the two new-VERB worlds: World 3 "Jumping" (4 rungs, not rootable,
// bar 600 MEASURED) and World 4 "Shooting" (5 rungs, not rootable, bar 700
// DRAFT), all-new tracks, verb-tile spot-checks (0xE0 hurdle / 0xF0 crate).

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {WorldRegistry, MS_WIN_EVENT_COUNT, MS_EV_DELIVER} from "../src/WorldRegistry.sol";
import {WorldLoops, IWorldCampaignView} from "../src/WorldLoops.sol";
import {Bytes} from "../src/Bytes.sol";
import {CampaignLib} from "../src/CampaignLib.sol";

contract RegisterWorldsTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockCDT cdt;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        cdt = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), address(0xD15));
        engine.setCaller(address(wc), true);
    }

    /// W1's Trial is the 0x21 7J ladder behind the 4-cell lead-in corridor
    /// (WorldBuilder.buildLeadLadder): goo | start | 4 road cells on row 1,
    /// the drop, then the ladder byte-identical to _buildLadder(7, 0x21)
    /// shifted 2 columns right; time-optimal finish 37 ticks (the bare
    /// ladder: 33).
    function test_w1_trial_is_the_lead_in_ladder() public {
        uint256 trial = WorldBuilder.build(tm, wc).trial1;
        _checkLeadIn(trial);
        _checkLadderBody(trial, WorldBuilder._buildLadder(tm, 7, 0x21));
    }

    function _checkLeadIn(uint256 trial) internal view {
        (uint8 w, uint8 h,, bytes memory t,, bytes memory starts) = tm.getTrack(trial);
        assertEq(w, 9);
        assertEq(h, 54);
        assertEq(uint8(t[1 * 9 + 1]), 0x12, "goo behind the start");
        assertEq(uint8(t[1 * 9 + 2]), 0x18, "start");
        for (uint256 x = 3; x <= 5; x++) assertEq(uint8(t[1 * 9 + x]), 0x10, "lead-in corridor");
        assertEq(uint8(t[2 * 9 + 5]), 0x10, "the drop");
        assertEq(starts.length, 2, "one start");
        assertEq(CampaignLib.optimalTicks(w, h, t, starts), 37, "time-optimal finish");
    }

    /// rows 2.. of the bare ladder == rows 3.. of the lead-in trial, 2 columns right
    function _checkLadderBody(uint256 trial, uint256 bare) internal view {
        (,, , bytes memory t,,) = tm.getTrack(trial);
        (uint8 bw, uint8 bh,, bytes memory b,, bytes memory bs) = tm.getTrack(bare);
        for (uint256 y = 2; y < bh; y++) {
            for (uint256 x; x < bw; x++) assertEq(t[(y + 1) * 9 + x + 2], b[y * bw + x], "ladder body");
        }
        assertEq(CampaignLib.optimalTicks(bw, bh, b, bs), 33, "the bare ladder: 33 (= the BFS script)");
    }

    function test_build_registers_both_worlds() public {
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);

        // ---- World 1 "Movement": 11 rungs, rootable, bar 700 -------------
        (
            uint256[] memory rungs1,
            uint256 trialTrack1,
            bool rootable1,
            bool live1,
            uint32 trialBarX10_1,
            uint16 trialDnf1,
            uint16 trialMaxTicks1
        ) = wc.worldInfo(r.world1Id);
        assertEq(rungs1.length, 11, "world1 rung count");
        assertTrue(rootable1, "world1 rootable");
        assertTrue(live1, "world1 live");
        // W1 luck-proofing (2026-09-28, research/inverted-ghost.md §11): the
        // lead-in trial carries its own MEASURED bar.
        assertEq(trialBarX10_1, WorldBuilder.W1_TRIAL_BAR_X10, "world1 trial bar (lead-in trial, measured)");
        assertEq(trialBarX10_1, 700);
        assertEq(trialDnf1, 100, "world1 trial dnf (default)");
        assertEq(trialMaxTicks1, 0, "world1 trial maxTicks (engine default)");
        assertEq(trialTrack1, r.trial1, "world1 trial track id");

        // exact rung order: ROOKIE, 1J, 3J, 6-ladder pool, venturi 0xA/0xB
        assertEq(rungs1[0], r.rookie);
        assertEq(rungs1[1], r.t1j);
        assertEq(rungs1[2], r.t3j);
        for (uint256 i; i < 6; i++) {
            assertEq(rungs1[3 + i], r.pool[i]);
        }
        assertEq(rungs1[9], r.venturiA);
        assertEq(rungs1[10], r.venturiB);

        // ---- World 2 "Venturi": 4 rungs, not rootable, bar 600 -----------
        (
            uint256[] memory rungs2,
            uint256 trialTrack2,
            bool rootable2,
            bool live2,
            uint32 trialBarX10_2,
            uint16 trialDnf2,
            uint16 trialMaxTicks2
        ) = wc.worldInfo(r.world2Id);
        assertEq(rungs2.length, 4, "world2 rung count");
        assertFalse(rootable2, "world2 not rootable");
        assertTrue(live2, "world2 live");
        assertEq(trialBarX10_2, 600, "world2 trial bar (W2D)");
        assertEq(trialDnf2, 100, "world2 trial dnf");
        assertEq(trialMaxTicks2, 0, "world2 trial maxTicks (engine default)");
        assertEq(trialTrack2, r.trial2, "world2 trial track id");

        assertEq(rungs2[0], r.venturiA);
        assertEq(rungs2[1], r.venturiB);
        assertEq(rungs2[2], r.venturiE);
        assertEq(rungs2[3], r.venturi2D);

        // ---- shared venturi tracks: identical trackId across both worlds --
        assertEq(rungs1[9], rungs2[0], "venturi 0x0A shared trackId (world1 rung9 == world2 rung0)");
        assertEq(rungs1[10], rungs2[1], "venturi 0x0B shared trackId (world1 rung10 == world2 rung1)");

        // ---- trial tracks are never members of their own world's rungs ---
        for (uint256 i; i < rungs1.length; i++) {
            assertTrue(rungs1[i] != trialTrack1, "world1 trial must not be a rung");
        }
        for (uint256 i; i < rungs2.length; i++) {
            assertTrue(rungs2[i] != trialTrack2, "world2 trial must not be a rung");
        }

        // world ids are distinct
        assertTrue(r.world1Id != r.world2Id, "distinct world ids");
    }

    /// True if track `id`'s tiles contain at least one byte equal to `b`.
    function _tilesContain(uint256 id, uint8 b) internal view returns (bool) {
        (,,, bytes memory tiles,,) = tm.getTrack(id);
        for (uint256 i; i < tiles.length; i++) {
            if (uint8(tiles[i]) == b) return true;
        }
        return false;
    }

    function test_build_registers_verb_worlds() public {
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);

        // ---- World 3 "Jumping": 4 rungs, not rootable, bar 600 MEASURED ---
        (
            uint256[] memory rungs3,
            uint256 trialTrack3,
            bool rootable3,
            bool live3,
            uint32 trialBarX10_3,
            uint16 trialDnf3,
            uint16 trialMaxTicks3
        ) = wc.worldInfo(r.world3Id);
        assertEq(rungs3.length, 4, "world3 rung count");
        assertFalse(rootable3, "world3 not rootable");
        assertTrue(live3, "world3 live");
        assertEq(trialBarX10_3, 600, "world3 trial bar (600 MEASURED: funded 395-552 pass 40/40, promoted flat 1000)");
        assertEq(trialDnf3, 100, "world3 trial dnf");
        assertEq(trialMaxTicks3, 0, "world3 trial maxTicks (engine default)");
        assertEq(trialTrack3, r.jumpTrial, "world3 trial track id");

        // exact rung order: R0 hurdle, then the 3-track hurdle-ladder rotation
        assertEq(rungs3[0], r.jumpR0);
        assertEq(rungs3[1], r.hurdle71);
        assertEq(rungs3[2], r.hurdle7A);
        assertEq(rungs3[3], r.hurdle33);

        // ---- World 4 "Shooting": 5 rungs, not rootable, bar 700 DRAFT -----
        (
            uint256[] memory rungs4,
            uint256 trialTrack4,
            bool rootable4,
            bool live4,
            uint32 trialBarX10_4,
            uint16 trialDnf4,
            uint16 trialMaxTicks4
        ) = wc.worldInfo(r.world4Id);
        assertEq(rungs4.length, 5, "world4 rung count");
        assertFalse(rootable4, "world4 not rootable");
        assertTrue(live4, "world4 live");
        assertEq(trialBarX10_4, 700, "world4 trial bar (700 DRAFT)");
        assertEq(trialDnf4, 100, "world4 trial dnf");
        assertEq(trialMaxTicks4, 0, "world4 trial maxTicks (engine default)");
        assertEq(trialTrack4, r.shootTrial, "world4 trial track id");

        // exact rung order: R0 crate, 2 in-lane crate ladders, 2 crate walls
        assertEq(rungs4[0], r.crateR0);
        assertEq(rungs4[1], r.crate71);
        assertEq(rungs4[2], r.crate7A);
        assertEq(rungs4[3], r.wall8E);
        assertEq(rungs4[4], r.wall97);

        // ---- trial tracks are never members of their own world's rungs ---
        for (uint256 i; i < rungs3.length; i++) {
            assertTrue(rungs3[i] != trialTrack3, "world3 trial must not be a rung");
        }
        for (uint256 i; i < rungs4.length; i++) {
            assertTrue(rungs4[i] != trialTrack4, "world4 trial must not be a rung");
        }

        // ---- W3/W4 tracks are all NEW: no sharing with W1/W2 or each other,
        //      and the same-salt (0x71/0x7A) ladders are distinct trackIds ----
        (uint256[] memory rungs1,,,,,,) = wc.worldInfo(r.world1Id);
        (uint256[] memory rungs2,,,,,,) = wc.worldInfo(r.world2Id);
        for (uint256 a; a < rungs3.length; a++) {
            for (uint256 b; b < rungs1.length; b++) assertTrue(rungs3[a] != rungs1[b], "W3 vs W1");
            for (uint256 b; b < rungs2.length; b++) assertTrue(rungs3[a] != rungs2[b], "W3 vs W2");
            for (uint256 b; b < rungs4.length; b++) assertTrue(rungs3[a] != rungs4[b], "W3 vs W4");
        }
        assertTrue(r.hurdle71 != r.crate71, "0x71 hurdle vs crate distinct");
        assertTrue(r.hurdle7A != r.crate7A, "0x7A hurdle vs crate distinct");

        // ---- tile spot-checks: a W3 rung carries the hurdle byte 0xE0,
        //      a W4 rung carries the crate byte 0xF0 --------------------------
        assertTrue(_tilesContain(rungs3[1], 0xE0), "W3 hurdle rung has 0xE0");
        assertTrue(_tilesContain(rungs4[1], 0xF0), "W4 crate rung has 0xF0");
        // and the R0 corridors carry their verb tiles
        assertTrue(_tilesContain(rungs3[0], 0xE0), "W3 R0 has 0xE0");
        assertTrue(_tilesContain(rungs4[0], 0xF0), "W4 R0 has 0xF0");

        assertTrue(r.world3Id != r.world4Id, "distinct verb world ids");
    }

    /// World 5 "Delivery" (the CARRY-verb EVENT_COUNT world) + its WorldLoops
    /// go-live wiring (campaign-launch-runbook.md step 4): the daily registers,
    /// the wagered ghost is REFUSED in code (racing-only at launch — a
    /// FINISH_ORDER-ranked settle duel must never score a delivery world).
    function test_build_registers_delivery_world_and_loops_wiring() public {
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);

        // ---- World 5 "Delivery": 3 rungs, not rootable, bar 12 MEASURED ----
        (
            uint256[] memory rungs5,
            uint256 trialTrack5,
            bool rootable5,
            bool live5,
            uint32 trialBarX10_5,
            uint16 trialDnf5,
            uint16 trialMaxTicks5
        ) = wc.worldInfo(r.world5Id);
        assertEq(rungs5.length, 5, "world5 rung count (R0 + 4 lane ladders, 2026-09-30)");
        assertFalse(rootable5, "world5 not rootable");
        assertTrue(live5, "world5 live");
        assertEq(trialBarX10_5, 14, "world5 trial bar (14, NN #32 grind 2026-09-30: deliveries, HIGHER is better)");
        assertEq(trialDnf5, 100, "world5 trial dnf");
        assertEq(trialMaxTicks5, 44, "world5 trial maxTicks (CarrySim TICKS)");
        assertEq(trialTrack5, r.w5Trial, "world5 trial track id");

        // exact rung order: R0 porter corridor, then the four NN-curriculum lane
        // ladders (research/dailies-difficulty.md §5.2); R1 / R2 / the old Trial
        // are built but no longer registered
        assertEq(rungs5[0], r.w5R0);
        for (uint256 i; i < 4; i++) assertEq(rungs5[1 + i], r.w5Lane[i]);
        assertTrue(r.w5TrialV0 != trialTrack5, "the old delivery-run Trial is retired");
        for (uint256 i; i < rungs5.length; i++) {
            assertTrue(rungs5[i] != trialTrack5, "world5 trial must not be a rung");
        }

        // the CARRY tiles (ITEM 0x90 / DEPOT 0xA0) are on the artifact tracks
        assertTrue(_tilesContain(rungs5[0], 0x90), "W5 R0 has ITEM 0x90");
        assertTrue(_tilesContain(rungs5[0], 0xA0), "W5 R0 has DEPOT 0xA0");
        assertTrue(_tilesContain(trialTrack5, 0x90), "W5 trial has ITEM 0x90");
        assertTrue(_tilesContain(trialTrack5, 0xA0), "W5 trial has DEPOT 0xA0");

        // the frozen creator mode is the CARRY EVENT_COUNT spec
        WorldRegistry.ModeSpec memory m = wc.worldMode(r.world5Id);
        assertEq(m.winCondition, MS_WIN_EVENT_COUNT, "world5 wins by EVENT_COUNT");
        assertEq(m.winEventClass, MS_EV_DELIVER, "world5 tallies EV_DELIVER");
        assertTrue(m.carryEnabled, "world5 carry armed");
        assertEq(m.deliverReward, int16(40), "world5 deliver reward (DREWARD)");

        // ---- WorldLoops step-4 wiring: daily registrable; wagered ghost
        //      REFUSED in code (racing-only at launch, runbook ruling) --------
        WorldLoops wl = new WorldLoops(engine, IWorldCampaignView(address(wc)), new Bytes(address(this)));
        wl.registerDaily(r.world5Id, 40, true);
        assertTrue(wl.dailyLive(r.world5Id), "W5 daily registers");
        vm.expectRevert(WorldLoops.ModeGhostUnsupported.selector);
        wl.registerWorldGhost(r.world5Id, 1, true);
        assertFalse(wl.worldGhostLive(r.world5Id), "W5 wagering stays closed");
        // the racing worlds' ghost registration is untouched by the guard
        wl.registerWorldGhost(r.world1Id, 1, true);
        assertTrue(wl.worldGhostLive(r.world1Id), "W1 ghost registers");
    }
}
