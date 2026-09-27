// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// 8-PET VENUES — registered content + paid 8-entrant tournaments (DEFAULT
// profile). Owner rulings 2026-09-27 #7/#8: 8-pet races GO; paid 8-pet races =
// BYTES entry, pooled prize to places (8 -> top 3) = a WagerEscrow tournament
// with 8 entrants. The venues (GOOWEAVE / BOOSTGLIDE / PAIRMERGE, finding #31)
// are registered through script/ContentBuilder.buildVenues — the same builder
// RegisterWorlds.s.sol calls — which also writes each venue's MEASURED
// operating point (maxTicks, merit-priority contention, Lane Blotto) as a
// write-once WagerEscrow venue preset. PAIRMERGE is only gas-safe at maxTicks
// 60 (14.0M dud grind vs >15M at 100) — the preset enforces it on every pot.

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {Bytes} from "../src/Bytes.sol";
import {WagerEscrow, IWorkshopPublisher, IWorldRegistryView} from "../src/WagerEscrow.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";

contract NoPublisher {
    function publisherOf(uint256) external pure returns (address, uint64, bool) {
        return (address(0), 0, false);
    }
}

contract NoWorlds {
    function worldSpec(uint32) external pure returns (address) {
        return address(0);
    }
}

contract EightPetVenuesTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    Bytes token;
    WagerEscrow escrow;
    ContentBuilder.VenueResult v;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        token = new Bytes(address(this));
        escrow = new WagerEscrow(
            engine, token, IWorkshopPublisher(address(new NoPublisher())), IWorldRegistryView(address(new NoWorlds()))
        );
        engine.setCaller(address(escrow), true);
        engine.setCaller(address(this), true);
        token.setMinter(address(escrow), true);
        v = ContentBuilder.buildVenues(tm, escrow);
        vm.roll(1000);
        vm.warp(1_800_000_000);
    }

    function test_venues_registered_with_measured_presets() public view {
        uint256[3] memory ids = [v.gooweave, v.boostglide, v.pairmerge];
        uint16[3] memory ticks = [uint16(100), 100, 60];
        for (uint256 i; i < 3; i++) {
            (,,,,, bytes memory starts) = tm.getTrack(ids[i]);
            assertEq(starts.length / 2, 8, "8 start slots");
            assertTrue(tm.equidistantStarts(ids[i]), "equidistant starts (fair 8-pet field)");
            (uint16 mt, uint8 cm, uint8 dg, bool set) = escrow.venues(ids[i]);
            assertTrue(set);
            assertEq(mt, ticks[i], "measured venue tick cap");
            assertEq(cm, 1, "merit-priority contention (as measured)");
            assertEq(dg, 1, "Lane Blotto (as measured)");
        }
    }

    function test_venue_preset_writeOnce_ownerOnly() public {
        vm.expectRevert(WagerEscrow.VenueSet.selector);
        escrow.registerVenue(v.pairmerge, 100, 0, 0);
        vm.prank(address(0xBEEF));
        vm.expectRevert(WagerEscrow.NotOwner.selector);
        escrow.registerVenue(0, 60, 1, 1);
    }

    /// Solo D13-rotated tabular training (EightPetVenueSim._train).
    function _train(uint256 track, uint256 id, uint16 budget, uint32 seedBase) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = 0; s < budget; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 100_000;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    /// One 8-entrant paid tournament on `track`: 8 wallets x 10 BYTES entry,
    /// 4 venue-trained brains (100 races each, the measured learnability
    /// budget) + 4 untrained. Creator content is base/protocol => rake 0
    /// (owner ruling 2026-09-27: rake only to creators). Asserts the venue
    /// preset froze into the content, the pot conserves, exactly 3 places paid.
    function _tour(uint256 track, uint16 wantTicks) internal returns (uint256 gasSettle) {
        address[8] memory es;
        for (uint256 i; i < 8; i++) {
            es[i] = address(uint160(0xE100 + i));
            token.mint(es[i], 100);
        }
        uint256[8] memory cars;
        for (uint256 i; i < 8; i++) {
            cars[i] = uint256(keccak256(abi.encodePacked("venue-entrant", track, i)));
            if (i < 4) _train(track, cars[i], 100, uint32(7_000 + i * 331));
        }

        WagerEscrow.Content memory c;
        c.trackId = track;
        c.maxTicks = 0;        // creator "forgot" the cap: the preset must win
        c.contentionMode = 0;  // ditto
        uint256 tid = escrow.createTournament(c, 10, 8);
        WagerEscrow.Content memory frozen = escrow.getTournamentContent(tid);
        assertEq(frozen.maxTicks, wantTicks, "venue tick cap frozen into the pot");
        assertEq(frozen.contentionMode, 1, "measured contention frozen into the pot");
        assertEq(frozen.duelGame, 1, "Lane Blotto frozen into the pot");

        for (uint256 i; i < 8; i++) {
            vm.prank(es[i]);
            escrow.enterTournament(tid, cars[i], keccak256(abi.encodePacked("c", i)));
        }
        escrow.startTournament(tid);
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        vm.roll(uint256(tb) + 1);
        uint256 g0 = gasleft();
        escrow.settleTournament(tid);
        gasSettle = g0 - gasleft();

        (,,,, WagerEscrow.Status st,,,) = escrow.getTournament(tid);
        assertEq(uint8(st), uint8(WagerEscrow.Status.Settled), "settled");
        uint256 paid;
        uint256 paidCount;
        for (uint256 i; i < 8; i++) {
            uint256 gain = token.balanceOf(es[i]) - 90;
            paid += gain;
            if (gain > 0) paidCount++;
        }
        assertEq(paidCount, 3, "8 entrants -> top 3 paid");
        assertEq(paid, 79, "pot 80, rake 0: 40 + 26 + 13 (1 dust unminted)");
        (,, uint16 ticks,,,,,,) = engine.getLastRace(address(escrow));
        assertLe(ticks, wantTicks, "race ran inside the venue tick cap");
        console2.log("settleTournament gas (8 tabular entrants)", gasSettle);
    }

    function test_tournament8_gooweave() public {
        uint256 g = _tour(v.gooweave, 100);
        assertLt(g, 15_000_000, "under the finding-#31 15M venue gas bar");
    }

    function test_tournament8_boostglide() public {
        uint256 g = _tour(v.boostglide, 100);
        assertLt(g, 15_000_000, "under the finding-#31 15M venue gas bar");
    }

    function test_tournament8_pairmerge() public {
        uint256 g = _tour(v.pairmerge, 60);
        assertLt(g, 15_000_000, "under the finding-#31 15M venue gas bar");
    }

    /// MEASUREMENT (not a bar): finding #31 measured TABULAR fields only. The
    /// Genesis starters are NN (kind 2), so log the 8-NN-entrant settle gas on
    /// each venue at its preset cap — the number the owner needs before NN
    /// 8-pet pots go live (a settle above the chain's block gas limit could
    /// never execute, and a Locked tournament has no refund path).
    function test_nnField_settleGas_measured() public {
        uint256[3] memory tr = [v.gooweave, v.boostglide, v.pairmerge];
        for (uint256 k; k < 3; k++) {
            address[8] memory es;
            for (uint256 i; i < 8; i++) {
                es[i] = address(uint160(0xC100 + k * 16 + i));
                token.mint(es[i], 100);
            }
            WagerEscrow.Content memory c;
            c.trackId = tr[k];
            uint256 tid = escrow.createTournament(c, 10, 8);
            for (uint256 i; i < 8; i++) {
                uint256 car = uint256(keccak256(abi.encodePacked("nn-entrant", k, i)));
                engine.setBrainKind(car, 2, uint32(0x900 + i));
                vm.prank(es[i]);
                escrow.enterTournament(tid, car, bytes32(i));
            }
            escrow.startTournament(tid);
            (,,,,, uint64 tb,,) = escrow.getTournament(tid);
            vm.roll(uint256(tb) + 1);
            uint256 g0 = gasleft();
            escrow.settleTournament(tid);
            uint256 g = g0 - gasleft();
            (,, uint16 ticks,,,,,,) = engine.getLastRace(address(escrow));
            console2.log("NN 8-entrant settle gas, venue", k, g);
            console2.log("  ticks", ticks);
        }
    }

    /// ALTERNATIVE WITHOUT ENGINE CHANGES (evaluated, not shipped): split the 8
    /// into two 4-car HEATS (+ a 4-car final), one heat per tx. Measures the
    /// worst-case per-tx gas of a 4-untrained-NN heat at each venue's cap.
    function test_nnHeat4_settleGas_measured() public {
        uint256[3] memory tr = [v.gooweave, v.boostglide, v.pairmerge];
        for (uint256 k; k < 3; k++) {
            address[4] memory es;
            for (uint256 i; i < 4; i++) {
                es[i] = address(uint160(0xC900 + k * 16 + i));
                token.mint(es[i], 100);
            }
            WagerEscrow.Content memory c;
            c.trackId = tr[k];
            uint256 tid = escrow.createTournament(c, 10, 4);
            for (uint256 i; i < 4; i++) {
                uint256 car = uint256(keccak256(abi.encodePacked("nn-heat", k, i)));
                engine.setBrainKind(car, 2, uint32(0xA00 + i));
                vm.prank(es[i]);
                escrow.enterTournament(tid, car, bytes32(i));
            }
            escrow.startTournament(tid);
            (,,,,, uint64 tb,,) = escrow.getTournament(tid);
            vm.roll(uint256(tb) + 1);
            uint256 g0 = gasleft();
            escrow.settleTournament(tid);
            console2.log("NN 4-car heat settle gas, venue", k, g0 - gasleft());
        }
    }

    /// Worst case the measurement flagged: 8 untrained, nervous brains grind
    /// the full tick cap. PAIRMERGE must stay under the 15M bar ONLY because
    /// the preset caps it at 60 (the creator asked for 100 here).
    function test_pairmerge_dudGrind_capped() public {
        address[8] memory es;
        for (uint256 i; i < 8; i++) {
            es[i] = address(uint160(0xD100 + i));
            token.mint(es[i], 100);
        }
        WagerEscrow.Content memory c;
        c.trackId = v.pairmerge;
        c.maxTicks = 100;
        uint256 tid = escrow.createTournament(c, 10, 8);
        for (uint256 i; i < 8; i++) {
            vm.prank(es[i]);
            escrow.enterTournament(tid, uint256(keccak256(abi.encodePacked("dud", i))), bytes32(i));
        }
        escrow.startTournament(tid);
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        vm.roll(uint256(tb) + 1);
        uint256 g0 = gasleft();
        escrow.settleTournament(tid);
        uint256 g = g0 - gasleft();
        console2.log("PAIRMERGE 8-dud settle gas at preset 60", g);
        assertLt(g, 15_000_000, "dud grind bounded by the preset tick cap");
    }
}
