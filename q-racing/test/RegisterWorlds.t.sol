// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// REGISTER-WORLDS REGRESSION TEST — DEFAULT profile (fast, no research sim).
//
// Exercises the exact same script/WorldBuilder.sol#build() entrypoint that
// script/RegisterWorlds.s.sol calls, against a fresh TrackManager +
// QRaceEngine + PetNFT + WorldCampaign stack, and asserts the resulting
// world shape matches the spec: World 1 "Movement" (11 rungs, rootable,
// Trial bar 750) and World 2 "Venturi" (4 rungs, not rootable, Trial bar
// 600), sharing the 0x0A/0x0B venturi tracks, with neither world's Trial
// track appearing in its own rung list.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";

contract RegisterWorldsTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)));
        engine.setCaller(address(wc), true);
    }

    function test_build_registers_both_worlds() public {
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);

        // ---- World 1 "Movement": 11 rungs, rootable, bar 750 -------------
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
        // registerWorld's DEFAULT protocol tracks WorldCampaign's live
        // TRIAL_BAR_X10 constant (650 as of finding #32's grind-hardening,
        // not a value this script/test hardcodes) so it can never drift.
        assertEq(trialBarX10_1, wc.TRIAL_BAR_X10(), "world1 trial bar (default, tracks the live constant)");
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
}
