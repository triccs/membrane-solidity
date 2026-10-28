// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";
import {CarryCloneFactoryHarness, CarryDecimalToken} from "./CuratorCarryLedger.t.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";

/// @notice Checkpoint readers and rejected vault callbacks preserve share-time history.
contract CarryLedgerShareHistoryValidationTest is Test {
    CuratorCarryLedger internal ledger;
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);

    function setUp() public {
        vm.warp(100);
        CuratorCarryLedger implementation = new CuratorCarryLedger();
        CarryCloneFactoryHarness factory = new CarryCloneFactoryHarness(address(implementation));
        CarryDecimalToken token = new CarryDecimalToken(18);
        ledger =
            CuratorCarryLedger(factory.deploy(address(this), address(token), address(this), bytes32("share-history")));
    }

    function test_InvalidInitialShareCallbacksLeaveBothHistoriesEmpty() public {
        vm.expectRevert(CuratorCarryLedger.ZeroAddress.selector);
        ledger.recordShareChange(address(0), 0, 1, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidShareState.selector, ALICE, 0, 1));
        ledger.recordShareChange(ALICE, 1, 2, 0, 1);
        // The user write precedes supply validation; this rejection must roll it back.
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidSupplyState.selector, 0, 1));
        ledger.recordShareChange(ALICE, 0, 2, 1, 3);
        assertEq(ledger.userCheckpointCount(address(0)), 0);
        assertEq(ledger.userCheckpointCount(ALICE), 0);
        assertEq(ledger.globalCheckpointCount(), 0);
        assertEq(ledger.userShareSecondsBetween(ALICE, 0, 100), 0);
        assertEq(ledger.globalShareSecondsBetween(0, 100), 0);
    }

    function test_MismatchedBeforeValuesRejectAtomicallyAndAllowCorrectRetry() public {
        ledger.recordShareChange(ALICE, 0, 10, 0, 10);
        vm.warp(110);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidShareState.selector, ALICE, 10, 9));
        ledger.recordShareChange(ALICE, 9, 7, 10, 7);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidSupplyState.selector, 10, 9));
        ledger.recordShareChange(ALICE, 10, 7, 9, 7);
        assertEq(ledger.userCheckpointCount(ALICE), 1);
        assertEq(ledger.globalCheckpointCount(), 1);
        _assertUserCheckpoint(ALICE, 0, 100, 10, 0);
        _assertGlobalCheckpoint(0, 100, 10, 0);
        assertEq(ledger.userShareSecondsBetween(ALICE, 100, 110), 100);
        assertEq(ledger.globalShareSecondsBetween(100, 110), 100);
        ledger.recordShareChange(ALICE, 10, 7, 10, 7);
        vm.warp(120);
        assertEq(ledger.userShareSecondsBetween(ALICE, 100, 120), 170);
        assertEq(ledger.globalShareSecondsBetween(100, 120), 170);
        _assertUserCheckpoint(ALICE, 1, 110, 7, 100);
        _assertGlobalCheckpoint(1, 110, 7, 100);
    }

    function test_SameTimestampCallbacksCoalesceAndConserveIndependentUserIntegrals() public {
        ledger.recordShareChange(ALICE, 0, 4, 0, 4);
        ledger.recordShareChange(ALICE, 4, 10, 4, 10);
        assertEq(ledger.userCheckpointCount(ALICE), 1);
        assertEq(ledger.globalCheckpointCount(), 1);
        _assertUserCheckpoint(ALICE, 0, 100, 10, 0);
        _assertGlobalCheckpoint(0, 100, 10, 0);
        vm.warp(110);
        ledger.recordShareChange(BOB, 0, 6, 10, 16);
        vm.warp(120);
        // Two authenticated callbacks describe a transfer at a single instant.
        ledger.recordShareChange(ALICE, 10, 7, 16, 16);
        ledger.recordShareChange(BOB, 6, 9, 16, 16);
        assertEq(ledger.globalCheckpointCount(), 3);
        _assertGlobalCheckpoint(2, 120, 16, 260);
        _assertUserCheckpoint(ALICE, 1, 120, 7, 200);
        _assertUserCheckpoint(BOB, 1, 120, 9, 60);
        vm.warp(130);
        ledger.recordShareChange(BOB, 9, 0, 16, 7);
        vm.warp(140);
        // Alice: 10*20 + 7*20. Bob: 6*10 + 9*10.
        assertEq(ledger.userShareSecondsBetween(ALICE, 100, 140), 340);
        assertEq(ledger.userShareSecondsBetween(BOB, 100, 140), 150);
        // Supply: 10*10 + 16*20 + 7*10, equal to the users' total.
        assertEq(ledger.globalShareSecondsBetween(100, 140), 490);
        assertEq(ledger.globalShareSecondsBetween(105, 125), 290);
        assertEq(ledger.userShareSecondsBetween(BOB, 100, 110), 0);
        _assertGlobalCheckpoint(3, 130, 7, 420);
        _assertUserCheckpoint(BOB, 2, 130, 0, 150);
    }

    function test_CheckpointReadersRejectIndexesOutsideTheirOwnHistory() public {
        vm.expectRevert(stdError.indexOOBError);
        ledger.globalCheckpointAt(0);
        vm.expectRevert(stdError.indexOOBError);
        ledger.userCheckpointAt(ALICE, 0);
        ledger.recordShareChange(ALICE, 0, 10, 0, 10);
        _assertGlobalCheckpoint(0, 100, 10, 0);
        _assertUserCheckpoint(ALICE, 0, 100, 10, 0);
        vm.expectRevert(stdError.indexOOBError);
        ledger.globalCheckpointAt(1);
        vm.expectRevert(stdError.indexOOBError);
        ledger.userCheckpointAt(ALICE, 1);
        vm.expectRevert(stdError.indexOOBError);
        ledger.userCheckpointAt(BOB, 0);
    }

    function _assertUserCheckpoint(address user, uint256 index, uint64 timestamp, uint256 value, uint256 cumulative)
        internal
        view
    {
        CuratorCarryLedger.IntegralCheckpoint memory point = ledger.userCheckpointAt(user, index);
        assertEq(point.timestamp, timestamp);
        assertEq(point.value, value);
        assertEq(point.cumulative, cumulative);
    }

    function _assertGlobalCheckpoint(uint256 index, uint64 timestamp, uint256 value, uint256 cumulative) internal view {
        CuratorCarryLedger.IntegralCheckpoint memory point = ledger.globalCheckpointAt(index);
        assertEq(point.timestamp, timestamp);
        assertEq(point.value, value);
        assertEq(point.cumulative, cumulative);
    }
}
