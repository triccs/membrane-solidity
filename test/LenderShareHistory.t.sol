// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TrancheShareHistory} from "../contracts/vaults/TrancheShareHistory.sol";

contract LenderShareHistoryTest is Test {
    TrancheShareHistory internal history;
    address internal constant ALICE = address(0xA11);
    address internal constant BOB = address(0xB0B);
    address internal constant CAROL = address(0xCA1);

    function setUp() public {
        vm.warp(1 days);
        history = new TrancheShareHistory();
        history.initialize(address(this));
    }

    function test_OnlyBoundVaultCanRecordAndInitializeIsOneShot() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(TrancheShareHistory.NotVault.selector, ALICE));
        history.onShareSet(ALICE, 1, 1);

        vm.expectRevert(TrancheShareHistory.AlreadyInitialized.selector);
        history.initialize(address(this));
    }

    function test_ZeroSixAndEighteenDecimalSizedValuesRemainExact() public {
        uint256 start = 1 days;
        history.onShareSet(ALICE, 0, 0);
        history.onShareSet(ALICE, 1e6, 1e6);
        history.onShareSet(BOB, 1e18, 1e18 + 1e6);
        history.onShareSet(CAROL, 1, 1e18 + 1e6 + 1);
        assertEq(history.totalCheckpointCount(), 1, "same-block values coalesce");
        TrancheShareHistory.Checkpoint memory aliceCheckpoint = history.userCheckpointAt(ALICE, 0);
        assertEq(aliceCheckpoint.value, 1e6, "latest same-block value retained");
        assertEq(aliceCheckpoint.timestamp, start, "checkpoint starts at mutation timestamp");

        vm.warp(start + 7);
        assertEq(block.timestamp, start + 7, "warp precondition");
        assertEq(history.userIntegralAt(ALICE, 1 days), 0, "start endpoint integral");
        assertEq(history.userIntegralAt(ALICE, block.timestamp), 7e6, "endpoint integral");
        assertEq(history.userShareSeconds(CAROL, start, block.timestamp), 7, "zero-decimal-sized balance");
        assertEq(history.userShareSeconds(ALICE, start, block.timestamp), 7e6, "six-decimal-sized balance");
        assertEq(history.userShareSeconds(BOB, start, block.timestamp), 7e18, "eighteen-decimal-sized balance");
        assertEq(history.totalShareSeconds(start, block.timestamp), 7e18 + 7e6 + 7, "mixed exact total");
    }

    function test_FutureAndReversedWindowsReject() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                TrancheShareHistory.InvalidHistoryWindow.selector, block.timestamp, block.timestamp + 1, block.timestamp
            )
        );
        history.totalShareSeconds(block.timestamp, block.timestamp + 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                TrancheShareHistory.InvalidHistoryWindow.selector, block.timestamp, block.timestamp - 1, block.timestamp
            )
        );
        history.userShareSeconds(ALICE, block.timestamp, block.timestamp - 1);
    }

    function test_NoOpUpdateDoesNotAppendAndMismatchedDeltaReverts() public {
        history.onShareSet(ALICE, 1e6, 1e6);
        uint256 userCount = history.userCheckpointCount(ALICE);
        uint256 totalCount = history.totalCheckpointCount();
        skip(1 days);

        history.onShareSet(ALICE, 1e6, 1e6);
        assertEq(history.userCheckpointCount(ALICE), userCount);
        assertEq(history.totalCheckpointCount(), totalCount);
        assertEq(history.userShareSeconds(ALICE, 1 days, block.timestamp), 1e6 * 1 days);
        assertEq(history.totalShareSeconds(1 days, block.timestamp), 1e6 * 1 days);

        vm.expectRevert(abi.encodeWithSelector(TrancheShareHistory.ShareDeltaMismatch.selector, 1e6, 2e6, 1e6, 3e6));
        history.onShareSet(ALICE, 2e6, 3e6);
    }
}
