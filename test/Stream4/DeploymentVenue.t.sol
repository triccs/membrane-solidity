// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Stream4Fixture, HonestVenue, EmptyVenue, RevertViewVenue} from "./Stream4Fixture.t.sol";
import {Cdp} from "../../contracts/Cdp.sol";

/// @notice REMEDIATION (Stream 4 / DV-1, DV-2, DV-4): registration +
///         deregistration + ownership + per-position cap + reject-on-empty
///         + reject-on-banned coverage.
contract DeploymentVenueTest is Stream4Fixture {
    HonestVenue internal v1;
    HonestVenue internal v2;
    HonestVenue internal v3;
    HonestVenue internal v4;

    uint256 internal pid;

    function setUp() public override {
        super.setUp();
        v1 = new HonestVenue(cdt);
        v2 = new HonestVenue(cdt);
        v3 = new HonestVenue(cdt);
        v4 = new HonestVenue(cdt);
        // Fund the venues so the registration probe (retrievableCdt) sees
        // non-zero. The funding amount doesn't matter — DV-4 only checks
        // `> 0`.
        v1.fund(ALICE, 100e18);
        v2.fund(ALICE, 100e18);
        v3.fund(ALICE, 100e18);
        v4.fund(ALICE, 100e18);

        pid = _openPositionWithDebt(ALICE, 1000e18, 100e18);
    }

    // ---------------------------------------------------------------
    // PROPOSAL N4 (gas) — the `venueCount` contract
    //
    // `LiquidationEngine._step1_5_venueRecall` now SKIPS its `getDeployedTo`
    // external call when the step-1 accrual reported `venueCount == 0`. That
    // is only neutral while `accrueAndReadDebt`'s 4th return is EXACTLY
    // `getDeployedTo(positionId).length`. These tests pin that equality on the
    // real `Cdp` — including the two shapes where the ACCRUAL's
    // `venueRecallAmount` is 0 but the venue list is NOT empty, which is
    // precisely why the gate cannot be on the amount.
    // ---------------------------------------------------------------

    function test_N4_VenueCount_MirrorsGetDeployedToLength() public {
        vm.prank(address(mEngine));
        (,,, uint256 vc0) = cdp.accrueAndReadDebt(pid, ALICE);
        assertEq(vc0, cdp.getDeployedTo(pid).length, "no venues: count == list length");
        assertEq(vc0, 0);

        vm.startPrank(ALICE);
        cdp.registerDeploymentVenue(pid, address(v1), 100e18);
        cdp.registerDeploymentVenue(pid, address(v2), 100e18);
        vm.stopPrank();

        vm.prank(address(mEngine));
        (,,, uint256 vc2) = cdp.accrueAndReadDebt(pid, ALICE);
        assertEq(vc2, cdp.getDeployedTo(pid).length, "two venues: count == list length");
        assertEq(vc2, 2);

        vm.prank(ALICE);
        cdp.deregisterDeploymentVenue(pid, address(v1));
        vm.prank(address(mEngine));
        (,,, uint256 vc1) = cdp.accrueAndReadDebt(pid, ALICE);
        assertEq(vc1, cdp.getDeployedTo(pid).length, "after deregister: count == list length");
        assertEq(vc1, 1);
    }

    /// @notice THE REASON THE GATE IS ON THE COUNT, NOT THE AMOUNT. A venue
    ///         whose `retrievableCdt` REVERTS is swallowed by
    ///         `_retrievableVenueCdt`'s `catch {}` and contributes 0, so the
    ///         accrual reports `venueRecallAmount == 0` on a position that
    ///         still has a venue the engine must visit and BAN. Gating step
    ///         1.5 on the amount would silently drop that ban (a CDP storage
    ///         write) — gating on the count keeps it.
    function test_N4_RevertingVenue_ZeroRecallAmountButNonZeroCount() public {
        // Registration rejects a reverting venue, so register an honest one
        // and then make it revert (a venue that bricks AFTER registration is
        // exactly the live case `markVenueLiquidationFailed` exists for).
        vm.prank(ALICE);
        cdp.registerDeploymentVenue(pid, address(v1), 100e18);
        vm.mockCallRevert(address(v1), abi.encodeWithSignature("retrievableCdt(address)"), "brick");

        vm.prank(address(mEngine));
        (,, uint256 vra, uint256 vc) = cdp.accrueAndReadDebt(pid, ALICE);
        assertEq(vra, 0, "reverting venue contributes nothing to the recall estimate");
        assertEq(vc, 1, "but the position still HAS a venue");
        assertEq(vc, cdp.getDeployedTo(pid).length);
    }

    /// @notice Same divergence via an honest-but-EMPTY venue: nothing to
    ///         recall (`venueRecallAmount == 0`) while the list is non-empty.
    function test_N4_EmptyVenue_ZeroRecallAmountButNonZeroCount() public {
        HonestVenue drained = new HonestVenue(cdt);
        drained.fund(ALICE, 1e18); // non-zero so registration's probe passes
        vm.prank(ALICE);
        cdp.registerDeploymentVenue(pid, address(drained), 1e18);
        drained.fund(ALICE, 0); // now reports zero retrievable

        vm.prank(address(mEngine));
        (,, uint256 vra, uint256 vc) = cdp.accrueAndReadDebt(pid, ALICE);
        assertEq(vra, 0, "empty venue: nothing retrievable");
        assertEq(vc, 1, "but the venue is still registered");
    }

    function test_Register_HappyPath() public {
        vm.prank(ALICE);
        cdp.registerDeploymentVenue(pid, address(v1), 100e18);
        assertEq(cdp.deployedToLength(pid), 1);
        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        assertEq(list[0].venue, address(v1));
        assertEq(list[0].deployedAmount, 100e18);
    }

    function test_Register_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(Cdp.NotPositionOwner.selector);
        cdp.registerDeploymentVenue(pid, address(v1), 100e18);
    }

    function test_Register_RejectsZeroAddress() public {
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.registerDeploymentVenue(pid, address(0), 100e18);
    }

    function test_Register_RejectsUnknownPosition() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFound.selector, uint256(9999)));
        cdp.registerDeploymentVenue(9999, address(v1), 100e18);
    }

    function test_Register_RejectsDuplicateVenue() public {
        vm.startPrank(ALICE);
        cdp.registerDeploymentVenue(pid, address(v1), 100e18);
        vm.expectRevert(abi.encodeWithSelector(Cdp.VenueAlreadyRegistered.selector, address(v1)));
        cdp.registerDeploymentVenue(pid, address(v1), 100e18);
        vm.stopPrank();
    }

    function test_Register_RejectsAtMaxCap() public {
        vm.startPrank(ALICE);
        cdp.registerDeploymentVenue(pid, address(v1), 1e18);
        cdp.registerDeploymentVenue(pid, address(v2), 1e18);
        cdp.registerDeploymentVenue(pid, address(v3), 1e18);
        vm.expectRevert(abi.encodeWithSelector(Cdp.TooManyDeploymentVenues.selector, uint8(3)));
        cdp.registerDeploymentVenue(pid, address(v4), 1e18);
        vm.stopPrank();
    }

    function test_Register_RejectsEmptyVenue() public {
        EmptyVenue empty = new EmptyVenue();
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.VenueHasNoFunds.selector, address(empty)));
        cdp.registerDeploymentVenue(pid, address(empty), 100e18);
    }

    function test_Register_RejectsRevertingVenue() public {
        RevertViewVenue bad = new RevertViewVenue();
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.VenueHasNoFunds.selector, address(bad)));
        cdp.registerDeploymentVenue(pid, address(bad), 100e18);
    }

    function test_Register_RejectsGloballyBanned() public {
        // Pre-bake a global ban for v1, then registration must reject it.
        uint64 bannedUntil = uint64(block.timestamp + 1 days);
        vm.prank(address(mEngine));
        cdp.markVenueLiquidationFailed(pid, address(v1));
        // markVenueLiquidationFailed sets ban := now + VENUE_BAN_DURATION
        assertEq(cdp.globalVenueBannedUntil(address(v1)), bannedUntil);

        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(Cdp.VenueGloballyBanned.selector, address(v1), bannedUntil)
        );
        cdp.registerDeploymentVenue(pid, address(v1), 100e18);
    }

    function test_Register_AcceptsAfterBanExpiry() public {
        // Trigger ban, then warp past it and re-register.
        vm.prank(address(mEngine));
        cdp.markVenueLiquidationFailed(pid, address(v1));
        vm.warp(block.timestamp + 1 days + 1);

        vm.prank(ALICE);
        cdp.registerDeploymentVenue(pid, address(v1), 100e18);
        assertEq(cdp.deployedToLength(pid), 1);
    }

    function test_Deregister_HappyPath() public {
        vm.startPrank(ALICE);
        cdp.registerDeploymentVenue(pid, address(v1), 100e18);
        cdp.registerDeploymentVenue(pid, address(v2), 100e18);
        cdp.deregisterDeploymentVenue(pid, address(v1));
        vm.stopPrank();

        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        assertEq(list.length, 1);
        assertEq(list[0].venue, address(v2));
    }

    function test_Deregister_OnlyOwner() public {
        vm.prank(ALICE);
        cdp.registerDeploymentVenue(pid, address(v1), 100e18);
        vm.prank(BOB);
        vm.expectRevert(Cdp.NotPositionOwner.selector);
        cdp.deregisterDeploymentVenue(pid, address(v1));
    }

    function test_Deregister_RejectsUnknownVenue() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.VenueNotRegistered.selector, address(v2)));
        cdp.deregisterDeploymentVenue(pid, address(v2));
    }

    function test_Constants_AreLockedDesign() public view {
        assertEq(cdp.MAX_DEPLOYMENT_VENUES_PER_POSITION(), 3);
        assertEq(cdp.VENUE_VIEW_GAS_LIMIT(), 150_000);
        assertEq(cdp.VENUE_CALL_GAS_LIMIT(), 500_000);
        assertEq(cdp.VENUE_LIQ_MIN_RESERVE_GAS(), 300_000);
        assertEq(cdp.VENUE_BAN_DURATION(), 1 days);
    }

    function test_OnlyEngine_CanApplyRecall() public {
        vm.prank(BOB);
        vm.expectRevert(Cdp.NotEngine.selector);
        cdp.applyVenueRecall(pid, address(v1), 10e18);
    }

    function test_OnlyEngine_CanMarkFailed() public {
        vm.prank(BOB);
        vm.expectRevert(Cdp.NotEngine.selector);
        cdp.markVenueLiquidationFailed(pid, address(v1));
    }
}
