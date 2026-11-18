// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {KeeperExecutionReserveLedger} from "../contracts/vaults/KeeperExecutionReserveLedger.sol";

contract KeeperReserveAsset {
    function decimals() external pure returns (uint8) {
        return 6;
    }
}

contract KeeperReserveFactory {
    address public immutable carryLedgerImplementation;
    address public immutable keeperExecutionReserveLedgerImplementation;

    constructor(address c, address k) {
        carryLedgerImplementation = c;
        keeperExecutionReserveLedgerImplementation = k;
    }

    function deployCarry(address vault, address asset, bytes32 salt) external returns (address a) {
        a = Clones.cloneDeterministic(carryLedgerImplementation, salt);
        ICuratorCarryLedger(a).initialize(vault, asset, vault);
    }

    function deployKeeper(address vault, address carry, bytes32 salt) external returns (address a) {
        a = Clones.cloneDeterministic(keeperExecutionReserveLedgerImplementation, salt);
        KeeperExecutionReserveLedger(a).initialize(vault, carry);
    }
}

contract KeeperExecutionReserveLedgerTest is Test {
    KeeperExecutionReserveLedger internal ledger;
    CuratorCarryLedger internal carry;
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    address constant SPONSOR = address(0x5150);
    uint256 internal nonce;
    bytes32 constant TICKET = bytes32("ticket");
    bytes32 constant EXEC = bytes32("execution");

    function setUp() public {
        KeeperReserveFactory factory =
            new KeeperReserveFactory(address(new CuratorCarryLedger()), address(new KeeperExecutionReserveLedger()));
        KeeperReserveAsset asset = new KeeperReserveAsset();
        carry = CuratorCarryLedger(factory.deployCarry(address(this), address(asset), bytes32("carry")));
        ledger = KeeperExecutionReserveLedger(factory.deployKeeper(address(this), address(carry), bytes32("reserve")));
        carry.recordCurator(ALICE);
    }

    function _fund(address contributor, uint256 tenure, uint256 amount) internal {
        ledger.recordContribution(bytes32(++nonce), contributor, tenure, amount);
    }

    function _spend(bytes32 ticket, bytes32 exec, uint256 amount) internal {
        ledger.lockBudget(ticket, exec, amount);
        ledger.debitExecution(ticket, exec, amount);
    }

    function _withdraw(uint256 tenure, uint256 shares, uint256 amount) internal {
        ledger.requestWithdrawal(tenure, shares);
        vm.warp(block.timestamp + 14 days);
        ledger.executeWithdrawal(bytes32(++nonce), tenure, amount);
    }

    function _conserved() internal view {
        (uint256 funded, uint256 available, uint256 spent, uint256 withdrawn, bool yes) = ledger.conservation();
        assertTrue(yes);
        assertEq(funded, available + spent + withdrawn);
    }

    function test_SponsorshipBelongsToActiveTenureAndSuccessionPreservesOwnership() public {
        _fund(SPONSOR, 0, 60);
        assertEq(ledger.tenureShares(0), 60);
        assertEq(ledger.contributedBy(SPONSOR), 60);
        carry.recordCurator(BOB);
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutionReserveLedger.InvalidTenure.selector, 0));
        ledger.recordContribution(bytes32("wrong"), SPONSOR, 0, 1);
        _fund(ALICE, 1, 40);
        assertEq(ledger.tenureShares(0), 60);
        assertEq(ledger.tenureShares(1), 40);
        assertEq(ledger.contributedBy(ALICE), 40);
        _conserved();
    }

    function test_ProductiveSpendRevaluesBothOrdersAndCooldownExposure() public {
        _fund(ALICE, 0, 60);
        carry.recordCurator(BOB);
        _fund(BOB, 1, 40);
        ledger.requestWithdrawal(0, 60);
        ledger.requestWithdrawal(1, 40);
        _spend(TICKET, EXEC, 25);
        assertEq(ledger.tenureValue(0), 45);
        assertEq(ledger.tenureValue(1), 30);
        assertEq(ledger.executionOwnerLoss(TICKET, EXEC, 0), 15);
        assertEq(ledger.executionOwnerLoss(TICKET, EXEC, 1), 10);
        vm.warp(block.timestamp + 14 days);
        ledger.executeWithdrawal(bytes32("alice"), 0, 45);
        ledger.executeWithdrawal(bytes32("bob"), 1, 30);
        assertEq(ledger.availableNative(), 0);
        _conserved();
    }

    function test_ReverseOwnerOrderAndBudgetIsolation() public {
        _fund(ALICE, 0, 60);
        carry.recordCurator(BOB);
        _fund(BOB, 1, 40);
        ledger.requestWithdrawal(0, 60);
        ledger.requestWithdrawal(1, 40);
        ledger.lockBudget(TICKET, EXEC, 25);
        vm.expectRevert(
            abi.encodeWithSelector(KeeperExecutionReserveLedger.UnfundedBudget.selector, bytes32("other"), EXEC)
        );
        ledger.debitExecution(bytes32("other"), EXEC, 25);
        ledger.debitExecution(TICKET, EXEC, 25);
        vm.warp(block.timestamp + 14 days);
        ledger.executeWithdrawal(bytes32("bob"), 1, 30);
        ledger.executeWithdrawal(bytes32("alice"), 0, 45);
        assertEq(ledger.availableNative(), 0);
        _conserved();
    }

    function test_FloorIncreaseDisableAndLocks() public {
        _fund(ALICE, 0, 100);
        ledger.configureReserve(true, 20);
        ledger.lockBudget(TICKET, EXEC, 30);
        ledger.requestWithdrawal(0, 100);
        vm.warp(block.timestamp + 14 days);
        ledger.configureReserve(true, 60);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalExceedsExcess.selector);
        ledger.executeWithdrawal(bytes32("too-much"), 0, 20);
        ledger.configureReserve(false, 60);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalExceedsExcess.selector);
        ledger.executeWithdrawal(bytes32("locked"), 0, 71);
        ledger.executeWithdrawal(bytes32("unlocked"), 0, 70);
        assertEq(ledger.availableNative(), 30);
        assertEq(ledger.totalLockedNative(), 30);
        _conserved();
    }

    function test_HalfOpenWindowBoundariesAndRenewal() public {
        _fund(ALICE, 0, 100);
        ledger.requestWithdrawal(0, 100);
        vm.warp(block.timestamp + 14 days - 1);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalUnavailable.selector);
        ledger.executeWithdrawal(bytes32("early"), 0, 1);
        vm.warp(block.timestamp + 2 days + 1);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalUnavailable.selector);
        ledger.executeWithdrawal(bytes32("late"), 0, 1);
        ledger.requestWithdrawal(0, 100);
        vm.warp(30 days + 1);
        ledger.executeWithdrawal(bytes32("on-time"), 0, 1);
        _conserved();
    }

    function test_PartialWithdrawalKeepsRemainderWindowAndExcludesLaterFunding() public {
        _fund(ALICE, 0, 100);
        ledger.requestWithdrawal(0, 60);
        _fund(SPONSOR, 0, 40);
        vm.warp(14 days + 1);
        ledger.executeWithdrawal(bytes32("first"), 0, 25);
        (uint256 remaining, uint64 requestedAt) = ledger.withdrawalRequest(0);
        assertEq(remaining, 35);
        assertEq(requestedAt, 1);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalExceedsOwner.selector);
        ledger.executeWithdrawal(bytes32("new-funding"), 0, 36);
        vm.warp(16 days);
        ledger.executeWithdrawal(bytes32("second"), 0, 35);
        assertEq(ledger.tenureShares(0), 80);
        (remaining,) = ledger.withdrawalRequest(0);
        assertEq(remaining, 0);
        _conserved();
    }

    function test_LaterFundingCannotLiftMatureRequestThroughMintRounding() public {
        _fund(ALICE, 0, 5);
        _spend(TICKET, EXEC, 2);
        ledger.requestWithdrawal(0, 3); // Three shares are initially worth one native unit.
        _fund(SPONSOR, 0, 1); // Floor-minted share would make the old shares worth two.
        vm.warp(14 days + 1);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalExceedsOwner.selector);
        ledger.executeWithdrawal(bytes32("later-funded"), 0, 2);
        ledger.executeWithdrawal(bytes32("original-cap"), 0, 1);
        _conserved();
    }

    function test_OddUnitRoundingAndHistoricalOwnershipSurviveDepletion() public {
        _fund(ALICE, 0, 2);
        carry.recordCurator(BOB);
        _fund(SPONSOR, 1, 1);
        _spend(TICKET, EXEC, 1);
        assertEq(ledger.executionOwnerLoss(TICKET, EXEC, 0), 0);
        assertEq(ledger.executionOwnerLoss(TICKET, EXEC, 1), 0); // neutral atom
        assertEq(ledger.availableNative(), 2);
        ledger.requestWithdrawal(0, 2);
        vm.warp(block.timestamp + 14 days);
        ledger.executeWithdrawal(bytes32("rounded"), 0, 1); // ceil(1*3/2) = 2 shares
        assertEq(ledger.tenureShares(0), 0);
        assertEq(ledger.tenureShares(1), 1);
        assertEq(ledger.availableNative(), 1);
        _conserved();
    }

    function test_FullDepletionKeepsHistoryAndRefillStartsNewEpoch() public {
        _fund(ALICE, 0, 60);
        carry.recordCurator(BOB);
        _fund(BOB, 1, 40);
        _spend(TICKET, EXEC, 100);
        assertEq(ledger.shareEpoch(), 1);
        assertEq(ledger.executionOwnerLoss(TICKET, EXEC, 0), 60);
        assertEq(ledger.executionOwnerLoss(TICKET, EXEC, 1), 40);
        _fund(SPONSOR, 1, 10);
        assertEq(ledger.tenureShares(0), 0);
        assertEq(ledger.tenureShares(1), 10);
        assertEq(ledger.executionOwnerLoss(TICKET, EXEC, 0), 60);
        _conserved();
    }

    function test_ReplayConflictAndOwnerlessPathReject() public {
        _fund(ALICE, 0, 10);
        assertFalse(ledger.recordContribution(bytes32(uint256(1)), ALICE, 0, 10));
        vm.expectRevert(
            abi.encodeWithSelector(KeeperExecutionReserveLedger.ContributionConflict.selector, bytes32(uint256(1)))
        );
        ledger.recordContribution(bytes32(uint256(1)), ALICE, 0, 9);
        vm.expectRevert(KeeperExecutionReserveLedger.OwnerlessWithdrawalDisabled.selector);
        ledger.recordWithdrawal(bytes32("old"), 1);
        assertTrue(ledger.lockBudget(TICKET, EXEC, 5));
        assertFalse(ledger.lockBudget(TICKET, EXEC, 5));
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutionReserveLedger.BudgetConflict.selector, TICKET, EXEC));
        ledger.lockBudget(TICKET, EXEC, 6);
        assertTrue(ledger.debitExecution(TICKET, EXEC, 5));
        assertFalse(ledger.debitExecution(TICKET, EXEC, 5));
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutionReserveLedger.ExecutionConflict.selector, TICKET, EXEC));
        ledger.debitExecution(TICKET, EXEC, 4);
        _conserved();
    }

    function test_WithdrawalReplayBindsTenureAndBudgetReleaseIsExactOnce() public {
        _fund(ALICE, 0, 10);
        carry.recordCurator(BOB);
        _fund(BOB, 1, 10);
        ledger.requestWithdrawal(0, 10);
        ledger.requestWithdrawal(1, 10);
        vm.warp(block.timestamp + 14 days);
        assertTrue(ledger.executeWithdrawal(bytes32("w"), 0, 5));
        assertFalse(ledger.executeWithdrawal(bytes32("w"), 0, 5));
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutionReserveLedger.WithdrawalConflict.selector, bytes32("w")));
        ledger.executeWithdrawal(bytes32("w"), 1, 5);
        assertTrue(ledger.lockBudget(TICKET, EXEC, 3));
        assertTrue(ledger.releaseBudget(TICKET, EXEC));
        assertFalse(ledger.releaseBudget(TICKET, EXEC));
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutionReserveLedger.UnfundedBudget.selector, TICKET, EXEC));
        ledger.debitExecution(TICKET, EXEC, 3);
        _conserved();
    }

    function testFuzz_MixedSponsorshipAndProductiveSpendingConserveTenureShares(uint256 seed) public {
        uint256 aliceFunding = bound(seed, 100, 1000);
        _fund(SPONSOR, 0, aliceFunding);
        carry.recordCurator(BOB);
        uint256 bobFunding = bound(uint256(keccak256(abi.encode(seed, uint256(0)))), 100, 1000);
        _fund(BOB, 1, bobFunding);

        uint256 expectedFunded = aliceFunding + bobFunding;
        uint256 expectedSpent;
        for (uint256 i; i < 8; ++i) {
            uint256 entropy = uint256(keccak256(abi.encode(seed, i)));
            if (i % 2 == 0) {
                uint256 amount = bound(entropy, 1, 100);
                _fund(i % 4 == 0 ? SPONSOR : BOB, 1, amount);
                expectedFunded += amount;
            } else {
                uint256 amount = bound(entropy, 1, ledger.availableNative() / 3);
                uint256 aliceShares = ledger.tenureShares(0);
                uint256 bobShares = ledger.tenureShares(1);
                uint256 supply = ledger.totalShares();
                bytes32 ticket = bytes32(i + 1);
                bytes32 execution = bytes32(i + 100);
                _spend(ticket, execution, amount);
                expectedSpent += amount;
                assertEq(ledger.executionOwnerLoss(ticket, execution, 0), amount * aliceShares / supply);
                assertEq(ledger.executionOwnerLoss(ticket, execution, 1), amount * bobShares / supply);
            }

            uint256 available = ledger.availableNative();
            assertEq(ledger.totalContributedNative(), expectedFunded);
            assertEq(ledger.totalSpentNative(), expectedSpent);
            assertEq(available + expectedSpent, expectedFunded);
            assertEq(ledger.tenureShares(0) + ledger.tenureShares(1), ledger.totalShares());
            uint256 attributed = ledger.tenureValue(0) + ledger.tenureValue(1);
            assertLe(attributed, available);
            assertLe(available - attributed, 1); // At most one native atom is neutral rounding residue.
            _conserved();
        }
    }

    function testFuzz_LaterFundingCannotRaiseOriginalNativeRequestCap(uint96 laterFunding) public {
        uint256 added = bound(uint256(laterFunding), 1, 1000);
        _fund(ALICE, 0, 5);
        _spend(TICKET, EXEC, 2);
        ledger.requestWithdrawal(0, 3); // Initially one native unit, despite three requested shares.
        (, uint64 requestedAt) = ledger.withdrawalRequest(0);
        _fund(SPONSOR, 0, added);
        vm.warp(requestedAt + 14 days);

        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalExceedsOwner.selector);
        ledger.executeWithdrawal(bytes32("raised-cap"), 0, 2);
        assertTrue(ledger.executeWithdrawal(bytes32("original-cap"), 0, 1));
        (uint256 remaining, uint64 timestamp) = ledger.withdrawalRequest(0);
        assertEq(remaining, 1);
        assertEq(timestamp, requestedAt);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalExceedsOwner.selector);
        ledger.executeWithdrawal(bytes32("new-funds"), 0, 1);
        _conserved();
    }

    function testFuzz_PartialRequestConsumesOriginalSharesAndExpires(uint96 sponsorship, uint96 firstAmount) public {
        uint256 added = bound(uint256(sponsorship), 1, 1000);
        uint256 first = bound(uint256(firstAmount), 1, 20);
        _fund(ALICE, 0, 200);
        _spend(TICKET, EXEC, 50);
        ledger.requestWithdrawal(0, 100); // Original native cap is 75.
        (, uint64 requestedAt) = ledger.withdrawalRequest(0);
        _fund(SPONSOR, 0, added);
        uint256 supplyBefore = ledger.totalShares();
        uint256 ownerSharesBefore = ledger.tenureShares(0);
        uint256 availableBefore = ledger.availableNative();
        uint256 expectedBurn = (first * supplyBefore + availableBefore - 1) / availableBefore;

        vm.warp(requestedAt + 14 days);
        ledger.executeWithdrawal(bytes32("first-part"), 0, first);
        (uint256 remaining, uint64 timestamp) = ledger.withdrawalRequest(0);
        assertEq(remaining, 100 - expectedBurn);
        assertEq(timestamp, requestedAt);
        assertEq(ledger.tenureShares(0), ownerSharesBefore - expectedBurn);
        assertEq(ledger.totalWithdrawnNative(), first);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalExceedsOwner.selector);
        ledger.executeWithdrawal(bytes32("cap-bypass"), 0, 76 - first);

        ledger.executeWithdrawal(bytes32("second-part"), 0, 1);
        (remaining, timestamp) = ledger.withdrawalRequest(0);
        assertLt(remaining, 100 - expectedBurn);
        assertEq(timestamp, requestedAt);
        vm.warp(requestedAt + 16 days);
        vm.expectRevert(KeeperExecutionReserveLedger.WithdrawalUnavailable.selector);
        ledger.executeWithdrawal(bytes32("expired-part"), 0, 1);
        _conserved();
    }

    function testFuzz_SuccessionDoesNotReviveHistoricalOwnershipAfterDepletion(
        uint96 aliceFunding,
        uint96 bobFunding,
        uint96 refill
    ) public {
        uint256 aliceAmount = bound(uint256(aliceFunding), 1, 1000);
        uint256 bobAmount = bound(uint256(bobFunding), 1, 1000);
        uint256 refillAmount = bound(uint256(refill), 1, 1000);
        _fund(ALICE, 0, aliceAmount);
        carry.recordCurator(BOB);
        _fund(SPONSOR, 1, bobAmount);
        _spend(TICKET, EXEC, aliceAmount + bobAmount);
        assertEq(ledger.shareEpoch(), 1);
        assertEq(ledger.executionOwnerLoss(TICKET, EXEC, 0), aliceAmount);
        assertEq(ledger.executionOwnerLoss(TICKET, EXEC, 1), bobAmount);
        assertEq(ledger.tenureShares(0), 0);

        _fund(SPONSOR, 1, refillAmount);
        assertEq(ledger.tenureShares(0), 0);
        assertEq(ledger.tenureShares(1), refillAmount);
        bytes32 secondTicket = bytes32("second-ticket");
        bytes32 secondExecution = bytes32("second-execution");
        _spend(secondTicket, secondExecution, refillAmount);
        assertEq(ledger.shareEpoch(), 2);
        assertEq(ledger.executionOwnerLoss(secondTicket, secondExecution, 0), 0);
        assertEq(ledger.executionOwnerLoss(secondTicket, secondExecution, 1), refillAmount);
        assertEq(ledger.executionOwnerLoss(TICKET, EXEC, 0), aliceAmount);
        assertEq(ledger.executionOwnerLoss(TICKET, EXEC, 1), bobAmount);
        assertEq(ledger.availableNative(), 0);
        _conserved();
    }
}
