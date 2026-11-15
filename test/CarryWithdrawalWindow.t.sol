// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CarryWithdrawalWindow} from "../contracts/lib/CarryWithdrawalWindow.sol";

contract CarryWithdrawalWindowHarness {
    using CarryWithdrawalWindow for CarryWithdrawalWindow.State;

    CarryWithdrawalWindow.State private _window;

    function request(uint256 eligibleAmount) external returns (uint64 unlockTime, uint64 expiryTime) {
        return _window.request(eligibleAmount);
    }

    function consume(uint256 amount, uint256 currentEligibleExcess) external returns (uint256 remainingSnapshot) {
        return _window.consume(amount, currentEligibleExcess);
    }

    function executable(uint256 currentEligibleExcess) external view returns (uint256) {
        return _window.executable(currentEligibleExcess);
    }

    function capTo(uint256 currentEligibleAmount) external returns (uint256) {
        return _window.capTo(currentEligibleAmount);
    }

    function cleanupExpired() external returns (bool) {
        return _window.cleanupExpired();
    }

    function state() external view returns (uint256 remaining, uint64 unlockTime, uint64 expiryTime) {
        remaining = _window.remaining;
        unlockTime = _window.unlockTime;
        expiryTime = _window.expiryTimeOf();
    }
}

contract CarryWithdrawalWindowTest is Test {
    uint256 internal constant COOLDOWN = 14 days;
    uint256 internal constant EXECUTION_WINDOW = 2 days;
    uint256 internal constant START = 1_800_000_000;

    CarryWithdrawalWindowHarness internal window;

    function setUp() public {
        vm.warp(START);
        window = new CarryWithdrawalWindowHarness();
    }

    function test_RequestSnapshotsAmountAndExactTimes() public {
        (uint64 unlockTime, uint64 expiryTime) = window.request(100 ether);
        (uint256 remaining, uint64 storedUnlock, uint64 storedExpiry) = window.state();

        assertEq(remaining, 100 ether);
        assertEq(unlockTime, START + COOLDOWN);
        assertEq(expiryTime, START + COOLDOWN + EXECUTION_WINDOW);
        assertEq(storedUnlock, unlockTime);
        assertEq(storedExpiry, expiryTime);
    }

    function test_RequestRejectsZeroAmount() public {
        vm.expectRevert(CarryWithdrawalWindow.ZeroRequestAmount.selector);
        window.request(0);
    }

    function test_RequestRejectsActiveOverwriteDuringCooldown() public {
        (uint64 unlockTime, uint64 expiryTime) = window.request(100 ether);

        vm.expectRevert(
            abi.encodeWithSelector(
                CarryWithdrawalWindow.RequestAlreadyActive.selector, unlockTime, expiryTime, 100 ether
            )
        );
        window.request(200 ether);
    }

    function test_RequestRejectsActiveOverwriteDuringExecutionWindow() public {
        (uint64 unlockTime, uint64 expiryTime) = window.request(100 ether);
        vm.warp(uint256(expiryTime) - 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                CarryWithdrawalWindow.RequestAlreadyActive.selector, unlockTime, expiryTime, 100 ether
            )
        );
        window.request(200 ether);
    }

    function test_RequestAtExactExpiryStartsFreshCooldownWithoutCleanup() public {
        (, uint64 oldExpiry) = window.request(100 ether);
        vm.warp(oldExpiry);

        (uint64 newUnlock, uint64 newExpiry) = window.request(200 ether);
        (uint256 remaining,,) = window.state();

        assertEq(remaining, 200 ether);
        assertEq(newUnlock, uint256(oldExpiry) + COOLDOWN);
        assertEq(newExpiry, uint256(oldExpiry) + COOLDOWN + EXECUTION_WINDOW);
    }

    function test_RequestRejectsTimestampThatCannotFitCooldownAndWindow() public {
        uint256 latestSafeStart = uint256(type(uint64).max) - COOLDOWN - EXECUTION_WINDOW;
        vm.warp(latestSafeStart + 1);

        vm.expectRevert(abi.encodeWithSelector(CarryWithdrawalWindow.TimestampOverflow.selector, latestSafeStart + 1));
        window.request(1);
    }

    function test_RequestAcceptsLatestSafeTimestamp() public {
        uint256 latestSafeStart = uint256(type(uint64).max) - COOLDOWN - EXECUTION_WINDOW;
        vm.warp(latestSafeStart);

        (, uint64 expiryTime) = window.request(1);
        assertEq(expiryTime, type(uint64).max);
    }

    function test_ConsumeRejectsWithoutRequest() public {
        vm.expectRevert(CarryWithdrawalWindow.NoWithdrawalRequest.selector);
        window.consume(1, 1);
    }

    function test_ConsumeRejectsZeroAmount() public {
        (uint64 unlockTime,) = window.request(100 ether);
        vm.warp(unlockTime);

        vm.expectRevert(CarryWithdrawalWindow.ZeroExecutionAmount.selector);
        window.consume(0, 100 ether);
    }

    function test_ConsumeRejectsBeforeExactUnlock() public {
        (uint64 unlockTime,) = window.request(100 ether);
        vm.warp(uint256(unlockTime) - 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                CarryWithdrawalWindow.CooldownNotElapsed.selector, uint256(unlockTime) - 1, unlockTime
            )
        );
        window.consume(1 ether, 100 ether);
    }

    function test_ConsumeAcceptsExactUnlockBoundary() public {
        (uint64 unlockTime,) = window.request(100 ether);
        vm.warp(unlockTime);

        assertEq(window.consume(1 ether, 100 ether), 99 ether);
    }

    function test_ConsumeAcceptsLastSecondBeforeExpiry() public {
        (, uint64 expiryTime) = window.request(100 ether);
        vm.warp(uint256(expiryTime) - 1);

        assertEq(window.consume(1 ether, 100 ether), 99 ether);
    }

    function test_ConsumeRejectsAtExactExpiryBoundary() public {
        (, uint64 expiryTime) = window.request(100 ether);
        vm.warp(expiryTime);

        vm.expectRevert(
            abi.encodeWithSelector(CarryWithdrawalWindow.ExecutionWindowExpired.selector, expiryTime, expiryTime)
        );
        window.consume(1 ether, 100 ether);
    }

    function test_LaterCapitalDoesNotInheritCooldownSnapshot() public {
        (uint64 unlockTime,) = window.request(100 ether);
        vm.warp(unlockTime);

        assertEq(window.executable(250 ether), 100 ether);
        vm.expectRevert(
            abi.encodeWithSelector(CarryWithdrawalWindow.AmountExceedsExecutable.selector, 101 ether, 100 ether)
        );
        window.consume(101 ether, 250 ether);
    }

    function test_LiveFloorCapsCurrentExecutionWithoutChangingSnapshot() public {
        (uint64 unlockTime,) = window.request(100 ether);
        vm.warp(unlockTime);

        assertEq(window.executable(40 ether), 40 ether);
        vm.expectRevert(
            abi.encodeWithSelector(CarryWithdrawalWindow.AmountExceedsExecutable.selector, 41 ether, 40 ether)
        );
        window.consume(41 ether, 40 ether);
    }

    function test_SlashCapPersistsAndLaterFundingCannotRestoreEligibility() public {
        (uint64 unlockTime,) = window.request(100 ether);

        assertEq(window.capTo(40 ether), 40 ether);
        assertEq(window.capTo(100 ether), 40 ether, "later funding cannot raise the old snapshot");

        vm.warp(unlockTime);
        assertEq(window.executable(100 ether), 40 ether);
        assertEq(window.consume(40 ether, 100 ether), 0);
    }

    function test_TemporaryFloorCapDoesNotPermanentlyRelockRemainder() public {
        (uint64 unlockTime,) = window.request(100 ether);
        vm.warp(unlockTime);

        assertEq(window.consume(20 ether, 40 ether), 80 ether);
        assertEq(window.executable(100 ether), 80 ether, "a later floor decrease restores only original eligibility");
    }

    function test_ZeroCapClearsRequestAndRequiresFreshCooldown() public {
        window.request(100 ether);
        assertEq(window.capTo(0), 0);

        (uint256 remaining, uint64 unlockTime, uint64 expiryTime) = window.state();
        assertEq(remaining, 0);
        assertEq(unlockTime, 0);
        assertEq(expiryTime, 0);

        (uint64 freshUnlock,) = window.request(25 ether);
        assertEq(freshUnlock, block.timestamp + COOLDOWN);
        assertEq(window.executable(25 ether), 0);
    }

    function test_PartialConsumptionReducesRemainingWithinSameWindow() public {
        (uint64 unlockTime,) = window.request(100 ether);
        vm.warp(unlockTime);

        assertEq(window.consume(30 ether, 100 ether), 70 ether);
        assertEq(window.executable(100 ether), 70 ether);
        assertEq(window.consume(20 ether, 100 ether), 50 ether);

        (uint256 remaining,,) = window.state();
        assertEq(remaining, 50 ether);
    }

    function test_FullConsumptionClearsStateAndRequiresNewCooldown() public {
        (uint64 unlockTime,) = window.request(100 ether);
        vm.warp(unlockTime);
        assertEq(window.consume(100 ether, 100 ether), 0);

        (uint256 remaining, uint64 storedUnlock, uint64 storedExpiry) = window.state();
        assertEq(remaining, 0);
        assertEq(storedUnlock, 0);
        assertEq(storedExpiry, 0);

        (uint64 newUnlock,) = window.request(50 ether);
        assertEq(newUnlock, uint256(unlockTime) + COOLDOWN);
        assertEq(window.executable(50 ether), 0);
    }

    function test_ExpiryMakesRemainderIneligibleWithoutCleanup() public {
        (, uint64 expiryTime) = window.request(100 ether);
        vm.warp(expiryTime);

        assertEq(window.executable(type(uint256).max), 0);
        (uint256 staleRemaining,,) = window.state();
        assertEq(staleRemaining, 100 ether);
    }

    function test_CleanupCannotDeleteLiveRequest() public {
        (uint64 unlockTime,) = window.request(100 ether);
        vm.warp(unlockTime);

        assertFalse(window.cleanupExpired());
        (uint256 remaining,,) = window.state();
        assertEq(remaining, 100 ether);
    }

    function test_PermissionlessCleanupDeletesAtExactExpiry() public {
        (, uint64 expiryTime) = window.request(100 ether);
        vm.warp(expiryTime);

        vm.prank(address(0xB0B));
        assertTrue(window.cleanupExpired());
        (uint256 remaining, uint64 unlockTime, uint64 storedExpiry) = window.state();
        assertEq(remaining, 0);
        assertEq(unlockTime, 0);
        assertEq(storedExpiry, 0);
    }

    /// @dev Negative control: an inclusive-end predicate would admit an execution
    ///      at the exact expiry timestamp, while the production state machine rejects it.
    function test_NegativeControl_InclusiveExpiryWouldExtendWindow() public {
        (uint64 unlockTime, uint64 expiryTime) = window.request(100 ether);
        vm.warp(expiryTime);

        assertTrue(block.timestamp >= unlockTime && block.timestamp <= expiryTime);
        assertEq(window.executable(100 ether), 0);
    }

    function testFuzz_ExecutableIsMinimumOfSnapshotAndLiveExcess(uint128 snapshot, uint128 liveExcess) public {
        vm.assume(snapshot > 0);
        (uint64 unlockTime,) = window.request(snapshot);
        vm.warp(unlockTime);

        uint256 expected = liveExcess < snapshot ? liveExcess : snapshot;
        assertEq(window.executable(liveExcess), expected);
    }

    function testFuzz_PartialConsumptionPreservesExactRemainder(uint128 snapshot, uint128 liveExcess, uint128 requested)
        public
    {
        snapshot = uint128(bound(snapshot, 1, type(uint128).max));
        liveExcess = uint128(bound(liveExcess, 1, snapshot));
        requested = uint128(bound(requested, 1, liveExcess));

        (uint64 unlockTime,) = window.request(snapshot);
        vm.warp(unlockTime);

        assertEq(window.consume(requested, liveExcess), uint256(snapshot) - requested);
        (uint256 remaining,,) = window.state();
        assertEq(remaining, uint256(snapshot) - requested);
    }
}
