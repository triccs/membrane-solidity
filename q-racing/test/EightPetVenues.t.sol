// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// 8-PET VENUES — registered content + paid 8-entrant tournaments (DEFAULT
// profile). Owner rulings 2026-09-27 #7/#8: paid 8-pet events = BYTES entry,
// pooled prize to places (8 -> top 3) = a WagerEscrow tournament with 8
// entrants — since 2026-09-28 a single-elimination BRACKET of 1v1 races; the
// 8-car race itself is kept only as a gas BENCHMARK (engine-direct). The venues (GOOWEAVE / BOOSTGLIDE / PAIRMERGE, finding #31)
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
import {OpenFieldGate} from "./OpenFieldGate.sol";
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
            engine, token, IWorkshopPublisher(address(new NoPublisher())), IWorldRegistryView(address(new NoWorlds())), new OpenFieldGate()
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

    /// Settle a bracket round by round; returns the largest single settleMatch gas.
    function _settleBracket(uint256 tid) internal returns (uint256 maxGas, uint256 matches) {
        for (uint256 guard; guard < 8; guard++) {
            (,,,, WagerEscrow.Status st, uint64 tb,,) = escrow.getTournament(tid);
            if (st != WagerEscrow.Status.Locked) return (maxGas, matches);
            vm.roll(uint256(tb) + 1);
            WagerEscrow.Match[] memory ms = escrow.getMatches(tid);
            for (uint8 k; k < ms.length; k++) {
                if (ms[k].done) continue;
                uint256 g0 = gasleft();
                escrow.settleMatch(tid, k);
                uint256 g = g0 - gasleft();
                if (g > maxGas) maxGas = g;
                matches++;
            }
        }
        revert("bracket did not finish");
    }

    /// One 8-entrant paid tournament on `track` — a single-elimination BRACKET
    /// of 1v1 races (owner ruling 2026-09-28): 8 wallets x 10 BYTES entry, 4
    /// venue-trained brains (100 races each) + 4 untrained; 7 elimination
    /// matches + the 3rd-place match. Creator content is base/protocol =>
    /// rake 0. Asserts the venue preset froze into the content, exactly 3
    /// places paid, and every match ran inside the venue tick cap.
    function _tour(uint256 track, uint16 wantTicks) internal returns (uint256 maxMatchGas) {
        address[8] memory es;
        for (uint256 i; i < 8; i++) {
            es[i] = address(uint160(0xE100 + i));
            token.mint(es[i], 100);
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
            uint256 car = uint256(keccak256(abi.encodePacked("venue-entrant", track, i)));
            if (i < 4) _train(track, car, 100, uint32(7_000 + i * 331));
            vm.prank(es[i]);
            escrow.enterTournament(tid, car, keccak256(abi.encodePacked("c", i)));
        }
        escrow.startTournament(tid);
        uint256 matches;
        (maxMatchGas, matches) = _settleBracket(tid);
        assertEq(matches, 8, "7 elimination matches + the 3rd-place match");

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
        assertEq(paid, 79, "pot 80, rake 0, tips 0 at this pot size: 40 + 26 + 13 (1 dust unminted)");
        (,, uint16 ticks,,,,,,) = engine.getLastRace(address(escrow));
        assertLe(ticks, wantTicks, "matches ran inside the venue tick cap");
        console2.log("max settleMatch gas (8-entrant bracket)", maxMatchGas);
    }

    function test_tournament8_gooweave() public {
        assertLt(_tour(v.gooweave, 100), 15_000_000, "every match under the 15M venue gas bar");
    }

    function test_tournament8_boostglide() public {
        assertLt(_tour(v.boostglide, 100), 15_000_000, "every match under the 15M venue gas bar");
    }

    function test_tournament8_pairmerge() public {
        assertLt(_tour(v.pairmerge, 60), 15_000_000, "every match under the 15M venue gas bar");
    }

    // ------------------------------------------------ 8-car race BENCHMARKS
    // Tournaments no longer run N-car races; the owner keeps the numbers. These
    // drive the engine directly with the venue's preset operating point.

    function _venueCfg(uint256 track, uint8 n) internal view returns (QRaceEngine.RaceCfg memory cfg) {
        (uint16 mt, uint8 cm, uint8 dg,) = escrow.venues(track);
        cfg.raceEps = new uint8[](n);
        for (uint8 i; i < n; i++) cfg.raceEps[i] = 4;
        cfg.maxTicks = mt;
        cfg.contentionMode = cm;
        cfg.duelGame = dg;
        cfg.noLearnMask = uint8((uint256(1) << n) - 1);
        cfg.seed = 0xBE7C;
    }

    function _nnField(uint256 salt, uint8 n) internal returns (uint256[] memory ids) {
        ids = new uint256[](n);
        for (uint256 i; i < n; i++) {
            ids[i] = uint256(keccak256(abi.encodePacked("nn-entrant", salt, i)));
            engine.setBrainKind(ids[i], 2, uint32(0x900 + i));
        }
    }

    /// MEASUREMENT (not a bar): one 8-untrained-NN race per venue, one-shot and
    /// resumable (20-tick chunks, the largest chunk logged), and one NN 1v1
    /// bracket-style match for comparison.
    function test_nnField_raceGas_benchmark() public {
        uint256[3] memory tr = [v.gooweave, v.boostglide, v.pairmerge];
        for (uint256 k; k < 3; k++) {
            uint256[] memory ids = _nnField(k, 8);
            QRaceEngine.RaceCfg memory cfg = _venueCfg(tr[k], 8);
            cfg.nnExtInputs = true;
            uint256 g0 = gasleft();
            engine.runRace(address(this), ids, tr[k], cfg);
            console2.log("NN 8-car one-shot race gas, venue", k, g0 - gasleft());
            uint256 raceId = engine.beginRace(address(this), ids, tr[k], cfg);
            uint256 maxChunk;
            bool done;
            while (!done) {
                g0 = gasleft();
                done = engine.stepRace(raceId, 20);
                if (g0 - gasleft() > maxChunk) maxChunk = g0 - gasleft();
            }
            engine.finishRace(raceId);
            console2.log("  largest 20-tick chunk", maxChunk);
            uint256[] memory two = new uint256[](2);
            two[0] = ids[0];
            two[1] = ids[1];
            QRaceEngine.RaceCfg memory c2 = _venueCfg(tr[k], 2);
            c2.nnExtInputs = true;
            g0 = gasleft();
            engine.runRace(address(this), two, tr[k], c2);
            console2.log("  NN 1v1 match race gas", g0 - gasleft());
        }
    }

    /// Worst case the 2026-09-27 measurement flagged: 8 untrained, nervous
    /// brains grind the full tick cap. PAIRMERGE stays under the 15M bar ONLY
    /// because its preset caps it at 60.
    function test_pairmerge_dudGrind_capped() public {
        uint256[] memory ids = new uint256[](8);
        for (uint256 i; i < 8; i++) ids[i] = uint256(keccak256(abi.encodePacked("dud", i)));
        QRaceEngine.RaceCfg memory cfg = _venueCfg(v.pairmerge, 8);
        uint256 g0 = gasleft();
        engine.runRace(address(this), ids, v.pairmerge, cfg);
        uint256 g = g0 - gasleft();
        console2.log("PAIRMERGE 8-dud race gas at preset 60", g);
        assertLt(g, 15_000_000, "dud grind bounded by the preset tick cap");
    }
}
