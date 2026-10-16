// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CarryWithdrawalWindow} from "../contracts/lib/CarryWithdrawalWindow.sol";
import {BridgeRecoveryLedger} from "../contracts/vaults/BridgeRecoveryLedger.sol";
import {CarryWithdrawalWindowHarness} from "./CarryWithdrawalWindow.t.sol";
import {BridgeRecoveryFactory, BridgeRecoveryAuthority, BridgeRecoveryVault} from "./BridgeRecoveryLedger.t.sol";

/// @notice T41 clock + dormant journal composition, never production payout eligibility.
/// @dev Funding here records authorized journal facts only. No token custody,
/// physical claim debit, aggregate live bridge floor, or payout is implemented.
/// Window.consume consumes only a test clock snapshot, never a ledger claim.
contract T41RecoveryNoticeTimingTest is Test {
    address internal constant HISTORICAL_OWNER = address(0xA11CE);
    bytes32 internal constant SOURCE = bytes32("historical-loss");
    uint256 internal constant CLAIM = 100;

    CarryWithdrawalWindowHarness internal window;
    BridgeRecoveryLedger internal ledger;
    BridgeRecoveryAuthority internal authority;
    uint256 internal lotId;

    function setUp() public {
        vm.warp(1_800_000_000);
        window = new CarryWithdrawalWindowHarness();
        BridgeRecoveryLedger implementation = new BridgeRecoveryLedger();
        BridgeRecoveryFactory factory = new BridgeRecoveryFactory(address(implementation));
        authority = new BridgeRecoveryAuthority();
        ledger = factory.deploy(address(new BridgeRecoveryVault()), address(authority));
        authority.change(ledger, bytes32("historical-owner"), HISTORICAL_OWNER, CLAIM, CLAIM);
        (, lotId) = authority.debit(ledger, SOURCE, CLAIM, true);
        assertEq(ledger.currentOwnerShares(HISTORICAL_OWNER), 0, "loss closed live ownership epoch");
        assertEq(ledger.ownerSharesAtLot(lotId, HISTORICAL_OWNER), CLAIM, "real historical owner snapshot");
    }

    function _notice() internal returns (uint64 unlock, uint64 expiry) {
        // One owner owns this entire lot. This is a historical notice amount,
        // deliberately distinct from the currently funded journal target.
        uint256 historicalAmount = ledger.recoveryLot(lotId).debitedNative;
        assertEq(historicalAmount, CLAIM);
        assertEq(ledger.ownerFundedTarget(lotId, HISTORICAL_OWNER), 0, "notice begins unfunded");
        return window.request(historicalAmount);
    }

    function _fund(uint256 amount) internal {
        authority.fundSource(ledger, bytes32("recovery-funding"), SOURCE, amount);
        assertEq(ledger.recoveryBackingNative(), amount, "journal funding is recorded");
        assertEq(ledger.ownerFundedTarget(lotId, HISTORICAL_OWNER), amount, "single owner journal target");
    }

    function test_T41_UnfundedNoticeMaturesWithZeroClockEligibility() public {
        (uint64 unlock,) = _notice();
        vm.warp(unlock);
        uint256 target = ledger.ownerFundedTarget(lotId, HISTORICAL_OWNER);
        assertEq(window.executable(target), 0);
        vm.expectRevert(abi.encodeWithSelector(CarryWithdrawalWindow.AmountExceedsExecutable.selector, 1, 0));
        window.consume(1, target);
        (uint256 remaining,,) = window.state();
        assertEq(remaining, CLAIM, "unfunded attempt leaves notice intact");
        assertEq(ledger.recoveryBackingNative(), 0, "notice creates no recovered journal backing");
    }

    function test_T41_FundingDuringNoticeCannotBypassCooldown() public {
        (uint64 unlock,) = _notice();
        vm.warp(uint256(unlock) - 1);
        _fund(40);
        uint256 target = ledger.ownerFundedTarget(lotId, HISTORICAL_OWNER);
        assertEq(window.executable(target), 0);
        vm.expectRevert(
            abi.encodeWithSelector(CarryWithdrawalWindow.CooldownNotElapsed.selector, block.timestamp, unlock)
        );
        window.consume(1, target);
        vm.warp(unlock);
        assertEq(window.executable(target), 40, "funding does not restart the existing clock");
    }

    function test_T41_FundingInsideWindowAllowsOnlyFundedClockAmount() public {
        (, uint64 expiry) = _notice();
        vm.warp(uint256(expiry) - 1);
        assertLt(block.timestamp, expiry);
        _fund(40);
        uint256 target = ledger.ownerFundedTarget(lotId, HISTORICAL_OWNER);
        assertEq(window.executable(target), 40);
        vm.expectRevert(abi.encodeWithSelector(CarryWithdrawalWindow.AmountExceedsExecutable.selector, 41, 40));
        window.consume(41, target);
        assertEq(window.consume(40, target), 60, "clock-only consumption respects partial funding");
        assertEq(ledger.ownerFundedTarget(lotId, HISTORICAL_OWNER), 40, "clock is not a physical claim debit");
        assertEq(ledger.recoveryBackingNative(), 40, "no journal backing or assets paid out");
    }

    function test_T41_FundingAtExpiryRequiresRenewedNoticeAndCooldown() public {
        (, uint64 expiry) = _notice();
        vm.warp(expiry);
        _fund(CLAIM);
        uint256 target = ledger.ownerFundedTarget(lotId, HISTORICAL_OWNER);
        assertEq(window.executable(target), 0, "half-open execution window excludes exact expiry");
        vm.expectRevert(abi.encodeWithSelector(CarryWithdrawalWindow.ExecutionWindowExpired.selector, expiry, expiry));
        window.consume(1, target);
        (uint64 newUnlock, uint64 newExpiry) = window.request(CLAIM);
        assertEq(newUnlock, uint256(expiry) + 14 days);
        assertEq(newExpiry, uint256(newUnlock) + 2 days);
        assertEq(window.executable(target), 0, "late funding cannot inherit expired maturity");
        vm.warp(newUnlock);
        assertEq(window.executable(target), CLAIM);
        assertEq(window.consume(CLAIM, target), 0, "renewed clock can be consumed at maturity");
        assertEq(ledger.ownerFundedTarget(lotId, HISTORICAL_OWNER), CLAIM, "no physical recovery claim consumed");
    }
}
