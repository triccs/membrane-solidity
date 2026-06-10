// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SystemDiscounts} from "../contracts/SystemDiscounts.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

contract SystemDiscountsTest is Test {
    SystemDiscounts internal discounts;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant CAROL = address(0x3333);

    uint256 internal constant ONE = 1e18;
    uint256 internal constant THIRTY_PCT = 3e17; // 30%
    uint256 internal constant FIFTY_PCT = 5e17; // 50%

    function setUp() public {
        discounts = new SystemDiscounts(OWNER, GOV);
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    function test_Constructor_HappyPath() public view {
        assertEq(discounts.owner(), OWNER);
        assertEq(discounts.governance(), GOV);
        // Constructor flips `_initialized = true` directly (Phase O Stream 7
        // — no cross-organ wiring remains after the MBRN-curve deletion).
        assertTrue(discounts.isInitialized());
    }

    function test_RenounceOwnership_BlocksSetters() public {
        // Constructor already initialized; renounce should succeed.
        vm.prank(OWNER);
        discounts.renounceOwnership();
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        discounts.setDiscountPeriod(uint64(block.timestamp), 1, 1e17);
    }

    // -----------------------------------------------------------------
    // setDiscountPeriod  — OQ#6 confirmation: hours * 3600 NOT * 60
    // -----------------------------------------------------------------

    function test_SetDiscountPeriod_HoursTo3600Conversion() public {
        // OQ#6: 1 hour duration -> 3600 seconds (Solidity port intent),
        // NOT 60 seconds (the Rust bug at contracts.rs:330).
        uint64 startTime = uint64(block.timestamp);
        vm.prank(OWNER);
        discounts.setDiscountPeriod(startTime, 1, 5e17 /* 50% */ );

        (uint64 storedStart, uint64 storedEnd, uint256 storedDisc) = discounts.timedPeriod();
        assertEq(storedStart, startTime);
        assertEq(storedEnd, startTime + 3600);
        assertEq(storedDisc, 5e17);
    }

    function test_SetDiscountPeriod_MultipleHoursTo3600Conversion() public {
        uint64 startTime = uint64(block.timestamp);
        vm.prank(OWNER);
        discounts.setDiscountPeriod(startTime, 24, 1e17);
        (, uint64 storedEnd,) = discounts.timedPeriod();
        assertEq(storedEnd, startTime + 24 * 3600);
    }

    function test_SetDiscountPeriod_StartTimeZeroDefaultsToBlockTimestamp() public {
        vm.warp(1_700_000_000);
        vm.prank(OWNER);
        discounts.setDiscountPeriod(0, 2, 1e17);
        (uint64 storedStart, uint64 storedEnd,) = discounts.timedPeriod();
        assertEq(storedStart, 1_700_000_000);
        assertEq(storedEnd, 1_700_000_000 + 7200);
    }

    function test_SetDiscountPeriod_NonOwnerReverts() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        discounts.setDiscountPeriod(0, 1, 1e17);
    }

    function test_SetDiscountPeriod_RejectsZeroDuration() public {
        vm.prank(OWNER);
        vm.expectRevert(SystemDiscounts.ZeroDuration.selector);
        discounts.setDiscountPeriod(0, 0, 1e17);
    }

    function test_SetDiscountPeriod_RejectsDiscountAboveOne() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(SystemDiscounts.TimedDiscountAboveOne.selector, ONE + 1));
        discounts.setDiscountPeriod(0, 1, ONE + 1);
    }

    // -----------------------------------------------------------------
    // clearDiscountPeriod
    // -----------------------------------------------------------------

    function test_ClearDiscountPeriod_HappyPathAfterExpiry() public {
        uint64 start = uint64(block.timestamp);
        vm.prank(OWNER);
        discounts.setDiscountPeriod(start, 1 /* 1 hour = 3600 s */, 5e17);

        // Past end_time — clearable.
        vm.warp(start + 3600 + 1);
        // Permissionless — anyone can call.
        vm.prank(BOB);
        discounts.clearDiscountPeriod();

        (uint64 storedStart, uint64 storedEnd, uint256 storedDisc) = discounts.timedPeriod();
        assertEq(storedStart, 0);
        assertEq(storedEnd, 0);
        assertEq(storedDisc, 0);
    }

    function test_ClearDiscountPeriod_RevertsIfNoActivePeriod() public {
        vm.prank(BOB);
        vm.expectRevert(SystemDiscounts.NoActivePeriod.selector);
        discounts.clearDiscountPeriod();
    }

    function test_ClearDiscountPeriod_RevertsIfNotExpired() public {
        uint64 start = uint64(block.timestamp);
        uint64 endTime = start + 3600;
        uint64 inside = start + 100;
        vm.prank(OWNER);
        discounts.setDiscountPeriod(start, 1, 5e17);

        // Inside the window — must revert.
        vm.warp(inside);
        vm.prank(BOB);
        vm.expectRevert(
            abi.encodeWithSelector(SystemDiscounts.PeriodNotExpired.selector, inside, endTime)
        );
        discounts.clearDiscountPeriod();

        // Exactly at end_time — also reverts (boundary: nowTs <= endTime).
        vm.warp(endTime);
        vm.prank(BOB);
        vm.expectRevert(
            abi.encodeWithSelector(SystemDiscounts.PeriodNotExpired.selector, endTime, endTime)
        );
        discounts.clearDiscountPeriod();
    }

    // -----------------------------------------------------------------
    // getDiscountFor — one-tier lookup (timed window only)
    // -----------------------------------------------------------------

    function test_GetDiscountFor_NoTimedPeriodReturnsZero() public view {
        // No timed window set — every user gets zero. The prior MBRN
        // linear curve is removed (Phase O Stream 7) and the per-user
        // static-discount tier was removed earlier (Phase O Stream 3.D).
        assertEq(discounts.getDiscountFor(ALICE), 0);
        assertEq(discounts.getDiscountFor(BOB), 0);
        assertEq(discounts.getDiscountFor(CAROL), 0);
    }

    function test_GetDiscountFor_TimedWindowAppliesUniformly() public {
        uint64 start = uint64(block.timestamp);
        vm.prank(OWNER);
        discounts.setDiscountPeriod(start, 1, FIFTY_PCT);

        // Every user gets the same timed-window discount.
        assertEq(discounts.getDiscountFor(ALICE), FIFTY_PCT);
        assertEq(discounts.getDiscountFor(BOB), FIFTY_PCT);
        assertEq(discounts.getDiscountFor(CAROL), FIFTY_PCT);
    }

    function test_GetDiscountFor_AfterExpiryReturnsZero() public {
        // Phase O Stream 7: after the timed window expires there is NO
        // MBRN-curve fallback. The discount is purely zero. (Previously
        // a user with a large MBRN stake would have inherited the
        // `maxDiscount` here.)
        uint64 start = uint64(block.timestamp);
        vm.prank(OWNER);
        discounts.setDiscountPeriod(start, 1, FIFTY_PCT);

        // Past expiry.
        vm.warp(start + 3601);
        assertEq(discounts.getDiscountFor(ALICE), 0);
        assertEq(discounts.getDiscountFor(BOB), 0);
    }

    function test_GetDiscountFor_TimedPeriodFutureNotYetActive() public {
        // Period scheduled for the future — current call must return zero.
        uint64 futureStart = uint64(block.timestamp + 1 days);
        vm.prank(OWNER);
        discounts.setDiscountPeriod(futureStart, 1, FIFTY_PCT);

        assertEq(discounts.getDiscountFor(ALICE), 0);
    }

    function test_GetDiscountFor_AtWindowBoundaries() public {
        uint64 start = uint64(block.timestamp);
        vm.prank(OWNER);
        discounts.setDiscountPeriod(start, 1, THIRTY_PCT);

        // At start — inside.
        assertEq(discounts.getDiscountFor(ALICE), THIRTY_PCT);
        // At endTime — still inside (inclusive upper bound).
        vm.warp(start + 3600);
        assertEq(discounts.getDiscountFor(ALICE), THIRTY_PCT);
        // One past end — outside.
        vm.warp(start + 3601);
        assertEq(discounts.getDiscountFor(ALICE), 0);
    }

    // -----------------------------------------------------------------
    // _applyConfigChange via timelock — no fields remain
    // -----------------------------------------------------------------

    function test_ConfigChange_AnyFieldReverts() public {
        // All previously-timelocked fields (maxDiscount, ratioOfMbrnSupplyAtMaxDiscount)
        // are deleted with the MBRN curve. Every config-change attempt now
        // reverts UnknownConfigField.
        bytes32 fid = bytes32("discounts.max_discount");
        vm.prank(OWNER);
        discounts.requestConfigChange(fid, abi.encode(uint256(5e17)));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert(abi.encodeWithSelector(SystemDiscounts.UnknownConfigField.selector, fid));
        discounts.executeConfigChange(fid);
    }

    function test_ConfigChange_RatioFieldReverts() public {
        bytes32 fid = bytes32("discounts.ratio_at_max");
        vm.prank(OWNER);
        discounts.requestConfigChange(fid, abi.encode(uint256(5e16)));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert(abi.encodeWithSelector(SystemDiscounts.UnknownConfigField.selector, fid));
        discounts.executeConfigChange(fid);
    }

    function test_ConfigChange_UnknownFieldReverts() public {
        bytes32 fid = bytes32("unknown.field");
        vm.prank(OWNER);
        discounts.requestConfigChange(fid, abi.encode(uint256(0)));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert(abi.encodeWithSelector(SystemDiscounts.UnknownConfigField.selector, fid));
        discounts.executeConfigChange(fid);
    }
}
