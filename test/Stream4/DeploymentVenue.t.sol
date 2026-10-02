// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Stream4Fixture, HonestVenue} from "./Stream4Fixture.t.sol";
import {Cdp} from "../../contracts/Cdp.sol";

/// @notice Allocator-authored deployment pointers, their per-position bound,
///         and their engine-only recall controls.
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
        pid = _openPositionWithDebt(ALICE, 1000e18, 100e18);
    }

    function test_Bind_HappyPath() public {
        _bindVenue(pid, ALICE, address(v1), 100e18);
        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        assertEq(list.length, 1);
        assertEq(list[0].venue, address(v1));
        assertEq(list[0].deployedAmount, 100e18);
    }

    function test_Bind_OnlyAllocator() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Cdp.NotCuratorAllocator.selector, BOB));
        cdp.bindCuratorAllocation(pid, ALICE, address(v1), ALICE);
    }

    function test_Bind_RejectsUnknownPosition() public {
        s4Allocator.setPrincipal(ALICE, address(v1), 100e18);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFound.selector, uint256(9999)));
        s4Allocator.bind(9999, ALICE, address(v1), ALICE);
    }

    function test_Bind_RejectsWrongPositionOwner() public {
        s4Allocator.setPrincipal(BOB, address(v1), 100e18);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFound.selector, pid));
        s4Allocator.bind(pid, BOB, address(v1), BOB);
    }

    function test_Bind_RejectsUnauthorizedOperator() public {
        s4Allocator.setPrincipal(ALICE, address(v1), 100e18);
        vm.expectRevert(Cdp.NotPositionOwner.selector);
        s4Allocator.bind(pid, ALICE, address(v1), BOB);
    }

    function test_Bind_RebindUpdatesInsteadOfDuplicating() public {
        _bindVenue(pid, ALICE, address(v1), 100e18);
        _bindVenue(pid, ALICE, address(v1), 75e18);
        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        assertEq(list.length, 1);
        assertEq(list[0].deployedAmount, 75e18);
    }

    function test_Bind_RejectsAtMaxCap() public {
        _bindVenue(pid, ALICE, address(v1), 1e18);
        _bindVenue(pid, ALICE, address(v2), 1e18);
        _bindVenue(pid, ALICE, address(v3), 1e18);
        s4Allocator.setPrincipal(ALICE, address(v4), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(Cdp.TooManyDeploymentVenues.selector, uint8(3))
        );
        s4Allocator.bind(pid, ALICE, address(v4), ALICE);
    }

    function test_Bind_RejectsZeroMeasuredPrincipal() public {
        vm.expectRevert(abi.encodeWithSelector(Cdp.VenueHasNoFunds.selector, address(v1)));
        s4Allocator.bind(pid, ALICE, address(v1), ALICE);
    }

    function test_Bind_RejectsGloballyBanned() public {
        uint64 bannedUntil = uint64(block.timestamp + 12 hours);
        vm.prank(address(mEngine));
        cdp.markVenueLiquidationFailed(pid, address(v1));
        assertEq(cdp.globalVenueBannedUntil(address(v1)), bannedUntil);

        s4Allocator.setPrincipal(ALICE, address(v1), 100e18);
        vm.expectRevert(
            abi.encodeWithSelector(Cdp.VenueGloballyBanned.selector, address(v1), bannedUntil)
        );
        s4Allocator.bind(pid, ALICE, address(v1), ALICE);
    }

    function test_Bind_AcceptsAfterBanExpiry() public {
        vm.prank(address(mEngine));
        cdp.markVenueLiquidationFailed(pid, address(v1));
        skip(12 hours + 1);
        _bindVenue(pid, ALICE, address(v1), 100e18);
        assertEq(cdp.deployedToLength(pid), 1);
    }

    function test_Sync_UpdatesAndZeroRemovesPointer() public {
        _bindVenue(pid, ALICE, address(v1), 100e18);
        s4Allocator.setPrincipal(ALICE, address(v1), 40e18);
        s4Allocator.sync(pid, ALICE, address(v1));
        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        assertEq(list[0].deployedAmount, 40e18);

        s4Allocator.setPrincipal(ALICE, address(v1), 0);
        s4Allocator.sync(pid, ALICE, address(v1));
        assertEq(cdp.deployedToLength(pid), 0);
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(v1)), 0);
    }

    function test_Sync_OnlyAllocator() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Cdp.NotCuratorAllocator.selector, BOB));
        cdp.syncCuratorPrincipal(pid, ALICE, address(v1));
    }

    function test_Constants_AreLockedDesign() public view {
        assertEq(cdp.MAX_DEPLOYMENT_VENUES_PER_POSITION(), 3);
        assertEq(cdp.VENUE_VIEW_GAS_LIMIT(), 150_000);
        assertEq(cdp.VENUE_CALL_GAS_LIMIT(), 1_200_000);
        assertEq(cdp.VENUE_LIQ_MIN_RESERVE_GAS(), 300_000);
        assertEq(cdp.VENUE_BAN_DURATION(), 12 hours);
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
