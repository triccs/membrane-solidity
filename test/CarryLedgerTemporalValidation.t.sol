// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CarryCloneFactoryHarness, CarryDecimalToken} from "./CuratorCarryLedger.t.sol";
import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";

/// @notice Public temporal-boundary checks, independent of maturity-tree representation.
contract CarryLedgerTemporalValidationTest is Test {
    CuratorCarryLedger internal ledger;
    address internal constant CURATOR = address(0xCA);
    address internal constant VENUE = address(0xBEE1);

    function setUp() public {
        vm.warp(100);
        CuratorCarryLedger implementation = new CuratorCarryLedger();
        CarryCloneFactoryHarness factory = new CarryCloneFactoryHarness(address(implementation));
        CarryDecimalToken token = new CarryDecimalToken(18);
        ledger = CuratorCarryLedger(factory.deploy(address(this), address(token), address(this), bytes32("temporal")));
    }

    // InvalidInterval is the public rejection contract, not an arithmetic panic.
    function test_RewardIntervalsRejectReverseAndFutureWithoutJournalMutation() public {
        ledger.recordShareChange(address(this), 0, 3, 0, 3);
        vm.warp(120);
        ledger.recordConvertedReward(VENUE, 9, 100, 110);
        bytes32 existingReceipt = ledger.receiptHash(0);

        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidInterval.selector, uint64(115), uint64(110)));
        ledger.recordConvertedReward(VENUE, 7, 115, 110);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidInterval.selector, uint64(110), uint64(121)));
        ledger.recordConvertedReward(VENUE, 7, 110, 121);

        assertEq(ledger.receiptCount(), 1);
        assertEq(ledger.receiptHash(0), existingReceipt);
        assertEq(ledger.receiptHash(1), bytes32(0));
        assertEq(ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.CONVERTED_REWARD), 9);
        assertEq(ledger.globalShareSecondsBetween(100, 120), 60);
        // A valid boundary remains usable after both rejections.
        assertEq(ledger.recordConvertedReward(VENUE, 1, 120, 120), 1);
        assertEq(ledger.receiptCount(), 2);
    }

    function test_RepeatedCuratorCallbackPreservesOpenTenureAndReceiptCount() public {
        ledger.recordCurator(address(0));
        assertEq(ledger.curatorTenureCount(), 0);
        ledger.recordCurator(CURATOR);
        vm.warp(130);
        ledger.recordCurator(CURATOR);
        ledger.recordCurator(CURATOR);
        assertEq(ledger.currentCurator(), CURATOR);
        assertEq(ledger.curatorTenureCount(), 1);
        CuratorCarryLedger.CuratorTenure memory tenure = ledger.curatorTenureAt(0);
        assertEq(tenure.startedAt, 100);
        assertEq(tenure.endedAt, 0);
        assertEq(ledger.receiptCount(), 0);
        ledger.recordCurator(address(0));
        ledger.recordCurator(address(0));
        assertEq(ledger.curatorTenureCount(), 1);
        tenure = ledger.curatorTenureAt(0);
        assertEq(tenure.endedAt, 130);
        assertEq(ledger.receiptCount(), 0);
    }

    function test_FutureExposureQueryRejectsWithoutChangingKnownTimeIntegral() public {
        ledger.recordExposureCheckpoint(0, 7);
        vm.warp(110);
        ledger.recordExposureCheckpoint(7, 3);
        vm.warp(120);
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidInterval.selector, uint64(120), uint64(121)));
        ledger.cumulativeExposureAt(121);
        assertEq(ledger.exposureCheckpointCount(), 2);
        assertEq(ledger.liveExposure(), 3);
        assertEq(ledger.cumulativeExposureAt(99), 0);
        assertEq(ledger.cumulativeExposureAt(105), 35);
        assertEq(ledger.cumulativeExposureAt(120), 100); // 7*10 + 3*10
    }

    function test_MaturityQueryRejectsBeforeLatestCheckpointAndFuture() public {
        ledger.recordExposureCheckpoint(0, 700);
        vm.warp(100 + 1 days);
        ledger.recordExposureCheckpoint(700, 1400);
        vm.warp(100 + 2 days);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorCarryLedger.InvalidInterval.selector, uint64(100 + 1 days), uint64(100))
        );
        ledger.maturityStateAt(100);
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorCarryLedger.InvalidInterval.selector, uint64(100 + 2 days), uint64(101 + 2 days)
            )
        );
        ledger.maturityStateAt(uint64(101 + 2 days));
        assertEq(ledger.exposureCheckpointCount(), 2);
        assertEq(ledger.liveExposure(), 1400);
        (uint256 live, uint256 mature, uint256 maturing, uint256 eligible) =
            ledger.maturityStateAt(uint64(100 + 2 days));
        assertEq(live, 1400);
        assertEq(mature, 0);
        assertEq(maturing, 1400);
        // Two equal draws aged two days and one day in the seven-day ramp.
        assertEq(eligible, 300);
        assertEq(ledger.avoidanceEligibleExposure(), eligible);
        assertEq(ledger.cumulativeExposureAt(uint64(100 + 2 days)), 2100 * 1 days);
    }

    function test_NonexistentRawObservationCannotVerify() public {
        ICuratorCarryLedger.WithdrawalReceipt memory receipt;
        assertFalse(ledger.verifyRawObservationLot(0, receipt));
        assertFalse(ledger.verifyRawObservationLot(type(uint256).max, receipt));
        assertEq(ledger.rawObservationLotCount(), 0);
        assertEq(ledger.withdrawalBatchCount(), 0);
        assertEq(ledger.receiptCount(), 0);
    }
}
