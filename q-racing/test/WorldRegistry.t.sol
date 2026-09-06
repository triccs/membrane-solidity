// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {PetLens, IPetLens} from "../src/PetLens.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Workshop, IPocketGP} from "../src/Workshop.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {TrackData} from "../script/TrackData.sol";

contract WorldRegistryTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PocketGP game;
    Bytes token;
    MockCDT cdt;
    Workshop shop;
    WorldRegistry reg;

    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address constant REV = address(0xD15); // revenue distributor sink

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        cdt = new MockCDT();
        game = new PocketGP(engine, tm, IERC20(address(cdt)));
        engine.setGame(address(game));
        tm.setGame(address(game));
        token = new Bytes(address(game));
        game.setToken(token);
        PetNFT petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        PetLens lens = new PetLens(game, petNFT);
        Standings standings = new Standings();
        standings.setWriter(address(game), true);
        game.setStandings(standings);
        shop = new Workshop(tm, engine, IPocketGP(address(game)), token, IPetLens(address(lens)));
        tm.setAuthor(address(shop), true);
        engine.setCaller(address(shop), true);

        reg = new WorldRegistry(shop, IERC20(address(cdt)), REV);

        vm.warp(1_800_000_000);

        // fund + approve the registration fee for both players
        cdt.mint(alice, 1000 ether);
        cdt.mint(bob, 1000 ether);
        vm.prank(alice);
        cdt.approve(address(reg), type(uint256).max);
        vm.prank(bob);
        cdt.approve(address(reg), type(uint256).max);
    }

    /// Publish a fresh compliant track (QMGOO clears every publish gate) as
    /// `who`, returning its canonical trackId.
    function _publishAs(address who) internal returns (uint256 trackId) {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.QMGOO();
        vm.prank(who);
        uint256 idx = shop.publish(w, h, tiles, bytes32("t"));
        (Workshop.Entry memory e,) = shop.get(idx);
        return e.trackId;
    }

    // ---- happy path: publish, register, read back the spec ------------------
    function test_permissionless_register_happy_path() public {
        uint256 rung0 = _publishAs(alice);
        uint256 rung1 = _publishAs(alice);
        uint256 trial = _publishAs(alice);

        uint256[] memory rungs = new uint256[](2);
        rungs[0] = rung0;
        rungs[1] = rung1;

        vm.prank(alice);
        uint32 worldId = reg.registerWorld(rungs, trial, 650, 100, 0, "Alice World");
        assertEq(worldId, 1);
        assertEq(reg.worldCount(), 1);

        (
            address creator,
            uint256[] memory rungTracks,
            uint256 trialTrack,
            uint32 barX10,
            uint16 dnf,
            uint16 maxTicks,
            uint64 registeredAt,
            string memory name
        ) = reg.worldSpec(worldId);
        assertEq(creator, alice);
        assertEq(rungTracks.length, 2);
        assertEq(rungTracks[0], rung0);
        assertEq(rungTracks[1], rung1);
        assertEq(trialTrack, trial);
        assertEq(barX10, 650);
        assertEq(dnf, 100);
        assertEq(maxTicks, 0);
        assertEq(registeredAt, uint64(block.timestamp));
        assertEq(name, "Alice World");
    }

    // ---- non-publisher revert: cannot use someone else's tracks ------------
    function test_register_with_foreign_tracks_reverts() public {
        uint256 aliceRung = _publishAs(alice);
        uint256 aliceTrial = _publishAs(alice);

        uint256[] memory rungs = new uint256[](1);
        rungs[0] = aliceRung;

        // bob did not publish these tracks -> NotPublisher(trialTrack) (trial
        // checked first)
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.NotPublisher.selector, aliceTrial));
        reg.registerWorld(rungs, aliceTrial, 650, 100, 0, "Stolen");

        // and if bob owns the trial but a rung is alice's, the rung is flagged
        uint256 bobTrial = _publishAs(bob);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.NotPublisher.selector, aliceRung));
        reg.registerWorld(rungs, bobTrial, 650, 100, 0, "MixedOwnership");
    }

    // ---- trial-in-rungs revert ---------------------------------------------
    function test_trial_in_rungs_reverts() public {
        uint256 rung0 = _publishAs(alice);
        uint256 trial = _publishAs(alice);

        uint256[] memory rungs = new uint256[](2);
        rungs[0] = rung0;
        rungs[1] = trial; // trial also listed as a rung

        vm.prank(alice);
        vm.expectRevert(WorldRegistry.TrialInRungs.selector);
        reg.registerWorld(rungs, trial, 650, 100, 0, "SelfTrial");
    }

    // ---- bounds: empty and > MAX_RUNGS -------------------------------------
    function test_rung_count_bounds_revert() public {
        // empty (below MIN_RUNGS) — checked before any Workshop lookup, so dummy
        // ids are fine
        uint256[] memory empty = new uint256[](0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.BadRungCount.selector, uint256(0)));
        reg.registerWorld(empty, 0, 650, 100, 0, "Empty");

        // 13 rungs (above MAX_RUNGS = 12) — bounds reject before publisher checks
        uint256[] memory tooMany = new uint256[](13);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.BadRungCount.selector, uint256(13)));
        reg.registerWorld(tooMany, 999, 650, 100, 0, "TooMany");
    }

    // ---- bad trial spec: zero bar / zero DNF -------------------------------
    function test_bad_trial_spec_reverts() public {
        uint256 rung0 = _publishAs(alice);
        uint256 trial = _publishAs(alice);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung0;

        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadTrialSpec.selector);
        reg.registerWorld(rungs, trial, 0, 100, 0, "ZeroBar");

        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadTrialSpec.selector);
        reg.registerWorld(rungs, trial, 650, 0, 0, "ZeroDnf");
    }

    // ---- no fee (OWNER RULING 2026-09-06): registration charges nothing ------
    function test_registration_charges_no_fee() public {
        uint256 rung0 = _publishAs(alice);
        uint256 trial = _publishAs(alice);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung0;

        uint256 aliceBefore = cdt.balanceOf(alice);
        assertEq(cdt.balanceOf(REV), 0);
        vm.prank(alice);
        reg.registerWorld(rungs, trial, 650, 100, 0, "NoFee");
        assertEq(cdt.balanceOf(REV), 0, "no fee routed to RevenueDistributor");
        assertEq(cdt.balanceOf(alice), aliceBefore, "registrant CDT untouched");
    }

    /// Registration needs no CDT and no allowance now — an unfunded, never-approved
    /// account can still register worlds built from its own published tracks. The
    /// anti-squat property rides the Workshop publish gates, not a fee.
    function test_register_without_cdt_or_approval_succeeds() public {
        address carol = address(0xCA401); // no CDT minted, never approves reg
        uint256 rung0 = _publishAs(carol);
        uint256 trial = _publishAs(carol);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung0;
        vm.prank(carol);
        uint32 worldId = reg.registerWorld(rungs, trial, 650, 100, 0, "NoCdt");
        assertEq(worldId, 1);
        assertEq(cdt.balanceOf(carol), 0, "no CDT required");
    }

    // ---- name + creator surface in the event -------------------------------
    function test_event_carries_name_and_creator() public {
        uint256 rung0 = _publishAs(alice);
        uint256 trial = _publishAs(alice);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung0;

        vm.expectEmit(true, true, false, true, address(reg));
        emit WorldRegistry.WorldRegistered(1, alice, "Named World", 1, trial);
        vm.prank(alice);
        reg.registerWorld(rungs, trial, 650, 100, 0, "Named World");
    }

    // ---- trial-integrity disclosure: freshness signal ----------------------
    function test_creator_advantage_warning_freshness() public {
        // trial published and world registered the SAME day -> no warning
        uint256 rungA = _publishAs(alice);
        uint256 trialA = _publishAs(alice);
        uint256[] memory rungsA = new uint256[](1);
        rungsA[0] = rungA;
        vm.prank(alice);
        uint32 fresh = reg.registerWorld(rungsA, trialA, 650, 100, 0, "Fresh");
        (bool warnFresh,,) = reg.creatorAdvantageWarning(fresh);
        assertFalse(warnFresh, "same-day trial -> no advantage warning");

        // trial published, then a day passes before registration -> warning
        uint256 rungB = _publishAs(bob);
        uint256 trialB = _publishAs(bob);
        skip(1 days);
        uint256[] memory rungsB = new uint256[](1);
        rungsB[0] = rungB;
        vm.prank(bob);
        uint32 stale = reg.registerWorld(rungsB, trialB, 650, 100, 0, "Stale");
        (bool warnStale, uint64 pub, uint64 regAt) = reg.creatorAdvantageWarning(stale);
        assertTrue(warnStale, "trial published a day earlier -> advantage warning");
        assertLt(pub, regAt);
        assertEq(reg.trialTrackOf(stale), trialB);
    }

    function test_worldSpec_unknown_reverts() public {
        vm.expectRevert(WorldRegistry.NoWorld.selector);
        reg.worldSpec(42);
    }
}
