// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BridgeRecoveryLedgerTest} from "./BridgeRecoveryLedger.t.sol";
import {IBridgeRecoveryLedger} from "../contracts/interfaces/IBridgeRecoveryLedger.sol";
import {CarryWithdrawalWindow} from "../contracts/lib/CarryWithdrawalWindow.sol";

/// @notice Exercises the production notice API with the existing real ledger fixture.
/// @dev Authority fixtures record facts only. No physical custody, payout, live
/// aggregate floor or claim-debit behavior is established by these tests.
contract T41ProductionRecoveryNoticeTest is BridgeRecoveryLedgerTest {
    function _request(uint256 lot, address owner) internal returns (uint64 ready, uint64 expiry) {
        vm.prank(owner);
        return ledger.requestRecoveryNotice(lot);
    }

    function _state(uint256 lot, address owner, IBridgeRecoveryLedger.NoticeClockState expected) internal view {
        assertEq(uint256(ledger.recoveryNotice(lot, owner).clockState), uint256(expected));
    }

    function test_NoticeHistoricalOwnersAndLotsRemainIndependent() public {
        (, uint256 first) = authority.debit(ledger, bytes32("first"), 100, false);
        authority.change(ledger, bytes32("b-adds"), OWNER_B, 140, 200);
        (, uint256 second) = authority.debit(ledger, bytes32("second"), 100, true);
        authority.change(ledger, bytes32("successor"), SUCCESSOR, 99, 99);
        _state(first, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.None);
        _request(first, OWNER_A);
        vm.warp(block.timestamp + 1 days);
        _request(first, OWNER_B);
        _request(second, OWNER_A);
        _request(second, OWNER_B);
        assertEq(ledger.recoveryNotice(first, OWNER_A).historicalCapNative, 60);
        assertEq(ledger.recoveryNotice(first, OWNER_B).historicalCapNative, 40);
        assertEq(ledger.recoveryNotice(second, OWNER_A).historicalCapNative, 30);
        assertEq(ledger.recoveryNotice(second, OWNER_B).historicalCapNative, 70);
        assertEq(ledger.recoveryNotice(first, OWNER_B).readyAt, ledger.recoveryNotice(first, OWNER_A).readyAt + 1 days);
        assertEq(ledger.currentOwnerShares(OWNER_A), 0);
        vm.expectRevert(
            abi.encodeWithSelector(IBridgeRecoveryLedger.NoHistoricalRecoveryEntitlement.selector, first, SUCCESSOR)
        );
        _request(first, SUCCESSOR);
        _state(second, SUCCESSOR, IBridgeRecoveryLedger.NoticeClockState.None);
    }

    function test_NoticeRejectsUnknownZeroAndRoundedEntitlement() public {
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.InvalidLotId.selector, 0));
        _request(0, OWNER_A);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.InvalidLotId.selector, 1));
        ledger.recoveryNotice(1, OWNER_A);
        (, uint256 lot) = authority.debit(ledger, bytes32("one-atom"), 1, false);
        vm.expectRevert(
            abi.encodeWithSelector(IBridgeRecoveryLedger.NoHistoricalRecoveryEntitlement.selector, lot, OWNER_A)
        );
        _request(lot, OWNER_A); // 1 * 60 / 100 rounds to zero.
        vm.expectRevert(
            abi.encodeWithSelector(IBridgeRecoveryLedger.NoHistoricalRecoveryEntitlement.selector, lot, SUCCESSOR)
        );
        _request(lot, SUCCESSOR);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.None);
    }

    function test_NoticeExactBoundariesNoResetAndRenewal() public {
        (, uint256 lot) = authority.debit(ledger, bytes32("clock"), 100, false);
        uint256 start = block.timestamp;
        (uint64 ready, uint64 expiry) = _request(lot, OWNER_A);
        assertEq(ready, start + 14 days);
        assertEq(expiry, start + 16 days);
        assertEq(ledger.recoveryNotice(lot, OWNER_A).requestedAt, start);
        vm.warp(ready - 1);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.CoolingDown);
        vm.expectRevert(abi.encodeWithSelector(CarryWithdrawalWindow.RequestAlreadyActive.selector, ready, expiry, 60));
        _request(lot, OWNER_A);
        vm.warp(ready);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.Open);
        vm.expectRevert(abi.encodeWithSelector(CarryWithdrawalWindow.RequestAlreadyActive.selector, ready, expiry, 60));
        _request(lot, OWNER_A);
        vm.warp(expiry - 1);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.Open);
        vm.warp(expiry);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.Expired);
        (uint64 renewedReady, uint64 renewedExpiry) = _request(lot, OWNER_A);
        assertEq(renewedReady, uint256(expiry) + 14 days);
        assertEq(renewedExpiry, uint256(expiry) + 16 days);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.CoolingDown);
    }

    function test_NoticeFundingInsideWindowDoesNotResetClockOrAuthorizePayment() public {
        bytes32 source = bytes32("inside");
        (, uint256 lot) = authority.debit(ledger, source, 100, true);
        (uint64 ready, uint64 expiry) = _request(lot, OWNER_A);
        assertEq(ledger.ownerFundedTarget(lot, OWNER_A), 0);
        vm.warp(ready);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.Open); // Even unfunded.
        authority.fundSource(ledger, bytes32("inside-funding"), source, 40);
        assertEq(ledger.ownerFundedTarget(lot, OWNER_A), 24);
        assertEq(ledger.recoveryNotice(lot, OWNER_A).historicalCapNative, 60);
        assertEq(ledger.recoveryNotice(lot, OWNER_A).readyAt, ready);
        assertEq(ledger.recoveryNotice(lot, OWNER_A).expiresAt, expiry);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.Open);
        assertEq(address(ledger).balance, 0, "clock/fact journal holds no physical recovery");
    }

    function test_NoticeFundingBeforeMaturityAndFundingReplayCannotResetClock() public {
        bytes32 source = bytes32("early");
        (, uint256 lot) = authority.debit(ledger, source, 100, false);
        (uint64 ready, uint64 expiry) = _request(lot, OWNER_A);
        vm.warp(ready - 1);
        authority.fundSource(ledger, bytes32("early-funding"), source, 40);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.CoolingDown);
        (bool applied, uint256 amount) = authority.fundSource(ledger, bytes32("early-funding"), source, 40);
        assertFalse(applied);
        assertEq(amount, 0);
        assertEq(ledger.recoveryBackingNative(), 40);
        assertEq(ledger.recoveryNotice(lot, OWNER_A).readyAt, ready);
        assertEq(ledger.recoveryNotice(lot, OWNER_A).expiresAt, expiry);
        vm.warp(ready);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.Open);
    }

    function test_NoticeLateFundingRequiresRenewalAndFreshCooldown() public {
        bytes32 source = bytes32("late");
        (, uint256 lot) = authority.debit(ledger, source, 100, false);
        (, uint64 expiry) = _request(lot, OWNER_A);
        vm.warp(expiry);
        authority.fundSource(ledger, bytes32("late-funding"), source, 100);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.Expired);
        assertEq(ledger.ownerFundedTarget(lot, OWNER_A), 60);
        (uint64 ready,) = _request(lot, OWNER_A);
        vm.warp(ready - 1);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.CoolingDown);
        vm.warp(ready);
        _state(lot, OWNER_A, IBridgeRecoveryLedger.NoticeClockState.Open);
    }

    function test_NoticeCannotChangeJournalsAssetsOrFactAuthentication() public {
        bytes32 source = bytes32("facts");
        (, uint256 lot) = authority.debit(ledger, source, 100, false);
        bytes32 beforeFacts = _facts(lot);
        vm.deal(address(ledger), 7); // Forced native balance does not create custody accounting.
        _request(lot, OWNER_A);
        assertEq(_facts(lot), beforeFacts);
        assertEq(address(ledger).balance, 7);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.NotAuthorized.selector, OWNER_A));
        vm.prank(OWNER_A);
        ledger.recordSourceBridgeRecoveryFunding(bytes32("unauthorized"), source, 1);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.NotAuthorized.selector, OWNER_A));
        vm.prank(OWNER_A);
        ledger.recordBridgeOwnershipChange(bytes32("unauthorized"), OWNER_A, 0, 40);
        (bool applied, uint256 replayLot) = authority.debit(ledger, source, 100, false);
        assertFalse(applied);
        assertEq(replayLot, lot);
        assertEq(_facts(lot), beforeFacts);
        assertEq(ledger.recoveryNotice(lot, OWNER_A).historicalCapNative, 60);
    }

    function _facts(uint256 lot) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                ledger.recoveryLot(lot),
                ledger.recoveryDueNative(),
                ledger.recoveryBackingNative(),
                ledger.currentTotalShares(),
                ledger.ownershipEpoch(),
                ledger.ownershipCheckpointCount(),
                ledger.lotCount(),
                ledger.outstandingLotHead(),
                ledger.outstandingLotTail(),
                ledger.currentOwnerShares(OWNER_A),
                ledger.currentOwnerShares(OWNER_B)
            )
        );
    }
}
