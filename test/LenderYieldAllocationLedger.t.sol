// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {SacrificeLedger} from "../contracts/SacrificeLedger.sol";
import {ILenderYieldAllocationLedger} from "../contracts/interfaces/ILenderYieldAllocationLedger.sol";
import {IPairedRevenueCreditLedger} from "../contracts/interfaces/IPairedRevenueCreditLedger.sol";
import {LenderYieldAllocationLedger} from "../contracts/vaults/LenderYieldAllocationLedger.sol";
import {PairedRevenueCreditLedger} from "../contracts/vaults/PairedRevenueCreditLedger.sol";

contract LenderAllocationFactoryHarness {
    address public immutable lenderYieldAllocationLedgerImplementation;
    address public immutable pairedRevenueCreditLedgerImplementation;

    constructor(address allocationImplementation_, address creditImplementation_) {
        lenderYieldAllocationLedgerImplementation = allocationImplementation_;
        pairedRevenueCreditLedgerImplementation = creditImplementation_;
    }

    function deployAllocation(address vault, address history, bytes32 salt)
        external
        returns (LenderYieldAllocationLedger ledger)
    {
        ledger = LenderYieldAllocationLedger(Clones.cloneDeterministic(lenderYieldAllocationLedgerImplementation, salt));
        ledger.initialize(vault, history);
    }

    function deployCredit(address authority, bytes32 salt) external returns (PairedRevenueCreditLedger ledger) {
        ledger = PairedRevenueCreditLedger(Clones.cloneDeterministic(pairedRevenueCreditLedgerImplementation, salt));
        ledger.initialize(authority);
    }

    function predictAllocation(bytes32 salt) external view returns (address) {
        return Clones.predictDeterministicAddress(lenderYieldAllocationLedgerImplementation, salt, address(this));
    }
}

contract LenderAllocationVaultHarness {
    address public immutable coordinator;
    LenderYieldAllocationLedger public ledger;

    error NotCoordinator(address caller);
    error AlreadyBound();

    constructor(address coordinator_) {
        coordinator = coordinator_;
    }

    modifier onlyCoordinator() {
        if (msg.sender != coordinator) revert NotCoordinator(msg.sender);
        _;
    }

    function bind(LenderYieldAllocationLedger ledger_) external onlyCoordinator {
        if (address(ledger) != address(0)) revert AlreadyBound();
        ledger = ledger_;
    }

    function recordLiability(
        bytes32 liabilityKey,
        bytes32 trancheAsset,
        uint64 earningFrom,
        uint64 earningTo,
        uint256 totalDue
    ) external onlyCoordinator returns (uint256 liabilityId, bool created) {
        return ledger.recordLiability(liabilityKey, trancheAsset, earningFrom, earningTo, totalDue);
    }

    function recordFunding(uint256 liabilityId, bytes32 settlementKey, bytes32 consumptionId, uint256 amountNative)
        external
        onlyCoordinator
        returns (uint256 fundingId, bool applied)
    {
        return ledger.recordFunding(liabilityId, settlementKey, consumptionId, amountNative);
    }

    function materialize(address user, uint256 maxLots)
        external
        onlyCoordinator
        returns (uint256 newlyClaimableNative, uint256 nextCursor)
    {
        return ledger.materializeUser(user, maxLots);
    }
}

/// @dev Test-only composition seam. Production code never consumes a credit or
///      calls the allocation ledger in this dormant slice.
contract LenderAllocationCoordinatorHarness {
    PairedRevenueCreditLedger public creditLedger;

    error AlreadyInitialized();
    error ForcedFailure();
    error WrongOrigin(address expected, address actual);

    function initialize(PairedRevenueCreditLedger creditLedger_) external {
        if (address(creditLedger) != address(0)) revert AlreadyInitialized();
        creditLedger = creditLedger_;
    }

    function bindVault(LenderAllocationVaultHarness vault, LenderYieldAllocationLedger ledger) external {
        vault.bind(ledger);
    }

    function recordCredit(address originVault, bytes32 settlementKey, uint256 amountNative) external returns (bool) {
        return creditLedger.recordCredit(originVault, settlementKey, amountNative);
    }

    function recordLiability(
        LenderAllocationVaultHarness vault,
        bytes32 liabilityKey,
        bytes32 trancheAsset,
        uint64 earningFrom,
        uint64 earningTo,
        uint256 totalDue
    ) external returns (uint256 liabilityId, bool created) {
        return vault.recordLiability(liabilityKey, trancheAsset, earningFrom, earningTo, totalDue);
    }

    function settle(
        LenderAllocationVaultHarness originVault,
        uint256 liabilityId,
        bytes32 settlementKey,
        bytes32 consumptionId,
        uint256 amountNative,
        bool forceFailureAfterConsume
    ) external returns (uint256 fundingId, bool applied) {
        LenderYieldAllocationLedger allocation = originVault.ledger();
        address boundOrigin = allocation.vault();
        if (boundOrigin != address(originVault)) {
            revert WrongOrigin(address(originVault), boundOrigin);
        }

        allocation.preflightFunding(liabilityId, settlementKey, consumptionId, amountNative);
        creditLedger.consumeCredit(address(originVault), settlementKey, consumptionId, amountNative);
        if (forceFailureAfterConsume) revert ForcedFailure();
        return originVault.recordFunding(liabilityId, settlementKey, consumptionId, amountNative);
    }

    function materialize(LenderAllocationVaultHarness vault, address user, uint256 maxLots)
        external
        returns (uint256 newlyClaimableNative, uint256 nextCursor)
    {
        return vault.materialize(user, maxLots);
    }
}

contract LenderYieldAllocationLedgerTest is Test {
    uint256 internal constant SCALE = 1e36;
    bytes32 internal constant ASSET = bytes32("USDC");
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant STRANGER = address(0xBAD);

    SacrificeLedger internal history;
    LenderYieldAllocationLedger internal implementation;
    PairedRevenueCreditLedger internal creditImplementation;
    LenderAllocationFactoryHarness internal factory;
    LenderAllocationCoordinatorHarness internal coordinator;
    PairedRevenueCreditLedger internal credit;
    LenderAllocationVaultHarness internal vaultA;
    LenderAllocationVaultHarness internal vaultB;
    LenderYieldAllocationLedger internal ledgerA;
    LenderYieldAllocationLedger internal ledgerB;

    function setUp() public {
        vm.warp(100);
        history = new SacrificeLedger();
        history.initialize(address(this), address(1));
        implementation = new LenderYieldAllocationLedger();
        creditImplementation = new PairedRevenueCreditLedger();
        factory = new LenderAllocationFactoryHarness(address(implementation), address(creditImplementation));
        coordinator = new LenderAllocationCoordinatorHarness();
        credit = factory.deployCredit(address(coordinator), bytes32("paired-credit"));
        coordinator.initialize(credit);

        (vaultA, ledgerA) = _deployVault(bytes32("allocation-a"));
        (vaultB, ledgerB) = _deployVault(bytes32("allocation-b"));
    }

    function _deployVault(bytes32 salt)
        internal
        returns (LenderAllocationVaultHarness vault, LenderYieldAllocationLedger ledger)
    {
        vault = new LenderAllocationVaultHarness(address(coordinator));
        ledger = factory.deployAllocation(address(vault), address(history), salt);
        coordinator.bindVault(vault, ledger);
    }

    function _setBoth(address user, uint256 shares) internal {
        history.onVtSet(user, ASSET, true, shares);
        history.onVtSet(user, ASSET, false, shares);
    }

    function _transferBoth(address from, address to, uint256 shares) internal {
        history.onTransfer(from, to, ASSET, true, shares);
        history.onTransfer(from, to, ASSET, false, shares);
    }

    function _liability(LenderAllocationVaultHarness vault, bytes32 key, uint64 from, uint64 to, uint256 due)
        internal
        returns (uint256 liabilityId)
    {
        (liabilityId,) = coordinator.recordLiability(vault, key, ASSET, from, to, due);
    }

    function _creditAndSettle(
        LenderAllocationVaultHarness vault,
        uint256 liabilityId,
        bytes32 settlement,
        bytes32 consumption,
        uint256 amount
    ) internal returns (uint256 fundingId, bool applied) {
        coordinator.recordCredit(address(vault), settlement, amount);
        return coordinator.settle(vault, liabilityId, settlement, consumption, amount, false);
    }

    function _recordCredit(LenderAllocationVaultHarness vault, bytes32 settlement, uint256 amount) internal {
        coordinator.recordCredit(address(vault), settlement, amount);
    }

    function _settle(
        LenderAllocationVaultHarness vault,
        uint256 liabilityId,
        bytes32 settlement,
        bytes32 consumption,
        uint256 amount
    ) internal returns (uint256 fundingId, bool applied) {
        return coordinator.settle(vault, liabilityId, settlement, consumption, amount, false);
    }

    function test_DeterministicCloneInitializationAndVaultOnlyMutation() public {
        assertEq(address(ledgerA), factory.predictAllocation(bytes32("allocation-a")));
        assertEq(address(ledgerA).code.length, 45, "not EIP-1167 runtime");
        assertEq(ledgerA.implementationSelf(), address(implementation));
        assertEq(ledgerA.factory(), address(factory));
        assertEq(ledgerA.vault(), address(vaultA));
        assertEq(ledgerA.historySource(), address(history));

        vm.expectRevert(LenderYieldAllocationLedger.DirectImplementationCall.selector);
        implementation.initialize(address(vaultA), address(history));
        vm.expectRevert(LenderYieldAllocationLedger.AlreadyInitialized.selector);
        ledgerA.initialize(address(vaultA), address(history));

        LenderYieldAllocationLedger foreign = LenderYieldAllocationLedger(Clones.clone(address(implementation)));
        vm.expectRevert(LenderYieldAllocationLedger.UnauthorizedFactory.selector);
        foreign.initialize(address(vaultA), address(history));

        vm.expectRevert(LenderYieldAllocationLedger.ZeroAddress.selector);
        factory.deployAllocation(address(0), address(history), bytes32("zero-vault"));
        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.NotContract.selector, STRANGER));
        factory.deployAllocation(address(vaultA), STRANGER, bytes32("eoa-history"));

        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.NotVault.selector, STRANGER));
        ledgerA.recordLiability(bytes32("unauthorized"), ASSET, 1, 2, 1);
    }

    function test_LiabilityRoundingAssignsSeniorComplementForD1D2D4D5() public {
        uint256[4] memory dues = [uint256(1), uint256(2), uint256(4), uint256(5)];
        uint256[4] memory juniors = [uint256(0), uint256(1), uint256(3), uint256(4)];
        uint256[4] memory seniors = [uint256(1), uint256(1), uint256(1), uint256(1)];
        for (uint256 i; i < dues.length; ++i) {
            uint256 id = _liability(vaultA, keccak256(abi.encode("rounding", i)), 1, 2, dues[i]);
            ILenderYieldAllocationLedger.Liability memory facts = ledgerA.liability(id);
            assertEq(facts.juniorDue, juniors[i]);
            assertEq(facts.seniorDue, seniors[i]);
            assertEq(facts.juniorDue + facts.seniorDue, dues[i]);
        }

        (
            uint256 due,
            uint256 funded,
            uint256 outstanding,
            uint256 juniorDue,
            uint256 juniorFunded,
            uint256 seniorDue,
            uint256 seniorFunded,
            bool conserved
        ) = ledgerA.liabilityConservation();
        assertEq(due, 12);
        assertEq(funded, 0);
        assertEq(outstanding, 12);
        assertEq(juniorDue, 8);
        assertEq(juniorFunded, 0);
        assertEq(seniorDue, 4);
        assertEq(seniorFunded, 0);
        assertTrue(conserved);
    }

    function test_CumulativePrefixesMakeOneShotAndPartitionedFundingEquivalent() public {
        _setBoth(ALICE, 1);
        vm.warp(110);
        uint256 oneShot = _liability(vaultA, bytes32("one-shot"), 100, 110, 5);
        uint256 partitioned = _liability(vaultA, bytes32("partitioned"), 100, 110, 5);

        _creditAndSettle(vaultA, oneShot, bytes32("one-shot-source"), bytes32("one-shot-use"), 5);
        _recordCredit(vaultA, bytes32("partition-source"), 5);
        for (uint256 prefix = 1; prefix <= 5; ++prefix) {
            _settle(vaultA, partitioned, bytes32("partition-source"), keccak256(abi.encode("partition-use", prefix)), 1);
            ILenderYieldAllocationLedger.Liability memory prefixFacts = ledgerA.liability(partitioned);
            uint256 expectedJunior = (prefix * 80) / 100;
            if (expectedJunior > 4) expectedJunior = 4;
            assertEq(prefixFacts.juniorFunded, expectedJunior);
            assertEq(prefixFacts.seniorFunded, prefix - expectedJunior);
        }

        ILenderYieldAllocationLedger.Liability memory one = ledgerA.liability(oneShot);
        ILenderYieldAllocationLedger.Liability memory many = ledgerA.liability(partitioned);
        assertEq(one.juniorFunded, 4);
        assertEq(one.seniorFunded, 1);
        assertEq(many.juniorFunded, one.juniorFunded);
        assertEq(many.seniorFunded, one.seniorFunded);
        assertEq(ledgerA.lotCount(), 7, "one-shot has two lots; each prefix has one");
    }

    function test_HistoricalIntervalsOverrideIdenticalCurrentOwnership() public {
        _setBoth(ALICE, 4);
        vm.warp(110);
        _transferBoth(ALICE, BOB, 3);
        vm.warp(120);
        _transferBoth(BOB, ALICE, 2);
        vm.warp(130);

        (uint256 aliceNow, uint256 totalNow) = history.historyBalances(ALICE, ASSET, true);
        (uint256 bobNow,) = history.historyBalances(BOB, ASSET, true);
        assertEq(aliceNow, 3);
        assertEq(bobNow, 1);
        assertEq(totalNow, 4);

        uint256 first = _liability(vaultA, bytes32("history-first"), 100, 110, 10);
        uint256 second = _liability(vaultA, bytes32("history-second"), 110, 120, 10);
        _creditAndSettle(vaultA, first, bytes32("history-source-1"), bytes32("history-use-1"), 10);
        _creditAndSettle(vaultA, second, bytes32("history-source-2"), bytes32("history-use-2"), 10);

        coordinator.materialize(vaultA, ALICE, 32);
        coordinator.materialize(vaultA, BOB, 32);
        ILenderYieldAllocationLedger.UserAccount memory alice = ledgerA.userAccount(ALICE);
        ILenderYieldAllocationLedger.UserAccount memory bob = ledgerA.userAccount(BOB);
        assertEq(alice.claimableNative, 12);
        assertEq(alice.remainderScaled, SCALE / 2);
        assertEq(bob.claimableNative, 7);
        assertEq(bob.remainderScaled, SCALE / 2);
        assertEq(ledgerA.totalMaterializedNative(), 20);
        assertEq(ledgerA.totalMaterializedFraction(), 0);
    }

    function test_ExitWipeLateEntryAndReentryPreserveIntervalOwnership() public {
        _setBoth(ALICE, 1);
        vm.warp(110);
        history.onLoss(ASSET, true, 100, 100);
        history.onLoss(ASSET, false, 100, 100);
        _setBoth(ALICE, 0);
        _setBoth(BOB, 1);
        vm.warp(120);
        _setBoth(ALICE, 1);
        vm.warp(130);

        uint256 beforeExit = _liability(vaultA, bytes32("before-exit"), 100, 110, 5);
        uint256 whileExited = _liability(vaultA, bytes32("while-exited"), 110, 120, 5);
        _creditAndSettle(vaultA, beforeExit, bytes32("exit-source-1"), bytes32("exit-use-1"), 5);
        _creditAndSettle(vaultA, whileExited, bytes32("exit-source-2"), bytes32("exit-use-2"), 5);

        coordinator.materialize(vaultA, ALICE, 32);
        coordinator.materialize(vaultA, BOB, 32);
        assertEq(ledgerA.userAccount(ALICE).claimableNative, 5, "exiter keeps earned interval only");
        assertEq(ledgerA.userAccount(BOB).claimableNative, 5, "late entrant gets later interval only");
        assertEq(ledgerA.userAccount(ALICE).remainderScaled, 0);
        assertEq(ledgerA.userAccount(BOB).remainderScaled, 0);
    }

    function test_PreflightChecksBothNonzeroTranchesBeforeCreditConsumption() public {
        history.onVtSet(ALICE, ASSET, true, 1);
        vm.warp(110);
        uint256 liabilityId = _liability(vaultA, bytes32("missing-senior"), 100, 110, 5);
        bytes32 settlement = bytes32("missing-senior-source");
        bytes32 consumption = bytes32("missing-senior-use");
        _recordCredit(vaultA, settlement, 5);

        vm.expectRevert(
            abi.encodeWithSelector(LenderYieldAllocationLedger.EmptyHistory.selector, ASSET, false, 100, 110)
        );
        coordinator.settle(vaultA, liabilityId, settlement, consumption, 5, false);

        (, uint256 outstanding) = credit.creditOf(address(vaultA), settlement);
        assertEq(outstanding, 5, "preflight failure cannot consume source credit");
        assertEq(credit.consumptionFacts(consumption), bytes32(0));
        assertEq(ledgerA.fundingCount(), 0);
        assertEq(ledgerA.lotCount(), 0, "junior preflight did not append before senior failure");
    }

    function test_ZeroHistoryRevertsBeforeCreditConsumption() public {
        vm.warp(110);
        uint256 liabilityId = _liability(vaultA, bytes32("zero-history"), 100, 110, 1);
        bytes32 settlement = bytes32("zero-history-source");
        bytes32 consumption = bytes32("zero-history-use");
        _recordCredit(vaultA, settlement, 1);

        vm.expectRevert(
            abi.encodeWithSelector(LenderYieldAllocationLedger.EmptyHistory.selector, ASSET, false, 100, 110)
        );
        coordinator.settle(vaultA, liabilityId, settlement, consumption, 1, false);
        (, uint256 outstanding) = credit.creditOf(address(vaultA), settlement);
        assertEq(outstanding, 1);
        assertEq(credit.totalConsumedNative(), 0);
    }

    function test_ForcedFailureAfterCreditConsumptionRollsBackWholeTransaction() public {
        _setBoth(ALICE, 1);
        vm.warp(110);
        uint256 liabilityId = _liability(vaultA, bytes32("atomic"), 100, 110, 5);
        bytes32 settlement = bytes32("atomic-source");
        bytes32 consumption = bytes32("atomic-use");
        _recordCredit(vaultA, settlement, 5);

        vm.expectRevert(LenderAllocationCoordinatorHarness.ForcedFailure.selector);
        coordinator.settle(vaultA, liabilityId, settlement, consumption, 5, true);
        (, uint256 outstanding) = credit.creditOf(address(vaultA), settlement);
        assertEq(outstanding, 5);
        assertEq(credit.totalConsumedNative(), 0);
        assertEq(credit.consumptionFacts(consumption), bytes32(0));
        assertEq(ledgerA.fundingCount(), 0);
        assertEq(ledgerA.totalFundedNative(), 0);

        _settle(vaultA, liabilityId, settlement, consumption, 5);
        assertEq(credit.totalConsumedNative(), 5);
        assertEq(ledgerA.totalFundedNative(), 5);
    }

    function test_SameSettlementKeyUnderTwoOriginsRemainsExact() public {
        _setBoth(ALICE, 1);
        vm.warp(110);
        uint256 liabilityA = _liability(vaultA, bytes32("origin-a"), 100, 110, 5);
        uint256 liabilityB = _liability(vaultB, bytes32("origin-b"), 100, 110, 5);
        bytes32 sharedSettlement = bytes32("shared-settlement");
        _recordCredit(vaultA, sharedSettlement, 5);
        _recordCredit(vaultB, sharedSettlement, 5);
        _settle(vaultA, liabilityA, sharedSettlement, bytes32("consume-a"), 5);
        _settle(vaultB, liabilityB, sharedSettlement, bytes32("consume-b"), 5);

        (, uint256 outstandingA) = credit.creditOf(address(vaultA), sharedSettlement);
        (, uint256 outstandingB) = credit.creditOf(address(vaultB), sharedSettlement);
        assertEq(outstandingA, 0);
        assertEq(outstandingB, 0);
        assertEq(ledgerA.fundingRecord(0).originVault, address(vaultA));
        assertEq(ledgerB.fundingRecord(0).originVault, address(vaultB));
        assertEq(ledgerA.fundingRecord(0).settlementKey, sharedSettlement);
        assertEq(ledgerB.fundingRecord(0).settlementKey, sharedSettlement);
    }

    function test_ReplayConflictAndOverfundingCannotConsumeMoreCredit() public {
        _setBoth(ALICE, 1);
        vm.warp(110);
        bytes32 liabilityKey = bytes32("replay-liability");
        uint256 liabilityId = _liability(vaultA, liabilityKey, 100, 110, 5);
        (uint256 replayed, bool created) = coordinator.recordLiability(vaultA, liabilityKey, ASSET, 100, 110, 5);
        assertEq(replayed, liabilityId);
        assertFalse(created);
        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.LiabilityKeyConflict.selector, liabilityKey));
        coordinator.recordLiability(vaultA, liabilityKey, ASSET, 100, 110, 4);

        bytes32 settlement = bytes32("replay-source");
        bytes32 consumption = bytes32("replay-use");
        _recordCredit(vaultA, settlement, 6);
        (uint256 fundingId, bool applied) = _settle(vaultA, liabilityId, settlement, consumption, 5);
        assertEq(fundingId, 0);
        assertTrue(applied);
        (fundingId, applied) = _settle(vaultA, liabilityId, settlement, consumption, 5);
        assertEq(fundingId, 0);
        assertFalse(applied);

        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.ConsumptionConflict.selector, consumption));
        coordinator.settle(vaultA, liabilityId, settlement, consumption, 4, false);

        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.Overfunding.selector, 1, 0));
        coordinator.settle(vaultA, liabilityId, settlement, bytes32("overfund-use"), 1, false);
        (, uint256 outstanding) = credit.creditOf(address(vaultA), settlement);
        assertEq(outstanding, 1);
        assertEq(credit.totalConsumedNative(), 5);
        assertEq(ledgerA.totalFundedNative(), 5);
        assertEq(ledgerA.fundingCount(), 1);
    }

    function test_FractionalCarryAndIrreducibleResidueAreExplicit() public {
        _setBoth(ALICE, 1);
        _setBoth(BOB, 2);
        vm.warp(101);
        uint256 liabilityId = _liability(vaultA, bytes32("fractions"), 100, 101, 5);
        bytes32 settlement = bytes32("fraction-source");
        _recordCredit(vaultA, settlement, 5);
        for (uint256 i; i < 5; ++i) {
            _settle(vaultA, liabilityId, settlement, keccak256(abi.encode("fraction-use", i)), 1);
        }
        assertEq(ledgerA.lotCount(), 5);

        coordinator.materialize(vaultA, ALICE, 32);
        coordinator.materialize(vaultA, BOB, 32);
        ILenderYieldAllocationLedger.UserAccount memory alice = ledgerA.userAccount(ALICE);
        ILenderYieldAllocationLedger.UserAccount memory bob = ledgerA.userAccount(BOB);
        assertEq(alice.claimableNative, 1);
        assertEq(alice.remainderScaled, (2 * SCALE - 5) / 3);
        assertEq(bob.claimableNative, 3);
        assertEq(bob.remainderScaled, (SCALE - 10) / 3);

        (
            uint256 funded,
            uint256 indexedNative,
            uint256 indexedFraction,
            uint256 unallocatedNative,
            uint256 unallocatedFraction,
            uint256 materializedNative,
            uint256 materializedFraction,
            bool conserved,
            bool materializedWithinIndexed
        ) = ledgerA.distributionConservation();
        assertEq(funded, 5);
        assertEq(indexedNative, 4);
        assertEq(indexedFraction, SCALE - 5);
        assertEq(unallocatedNative, 0);
        assertEq(unallocatedFraction, 5);
        assertEq(materializedNative, indexedNative);
        assertEq(materializedFraction, indexedFraction);
        assertTrue(conserved);
        assertTrue(materializedWithinIndexed);
    }

    function test_BoundedCursorMatchesSinglePageMaterialization() public {
        _setBoth(ALICE, 1);
        _setBoth(BOB, 2);
        vm.warp(101);
        uint256 liabilityA = _liability(vaultA, bytes32("bounded-a"), 100, 101, 5);
        uint256 liabilityB = _liability(vaultB, bytes32("bounded-b"), 100, 101, 5);
        bytes32 sharedSettlement = bytes32("bounded-source");
        _recordCredit(vaultA, sharedSettlement, 5);
        _recordCredit(vaultB, sharedSettlement, 5);
        for (uint256 i; i < 5; ++i) {
            _settle(vaultA, liabilityA, sharedSettlement, keccak256(abi.encode("bounded-a-use", i)), 1);
            _settle(vaultB, liabilityB, sharedSettlement, keccak256(abi.encode("bounded-b-use", i)), 1);
        }

        (uint256 previewClaim, uint256 previewRemainder, uint256 previewCursor) = ledgerA.previewUser(ALICE, 32);
        assertEq(previewCursor, 5);
        coordinator.materialize(vaultA, ALICE, 32);
        coordinator.materialize(vaultB, ALICE, 2);
        coordinator.materialize(vaultB, ALICE, 2);
        coordinator.materialize(vaultB, ALICE, 2);

        ILenderYieldAllocationLedger.UserAccount memory onePage = ledgerA.userAccount(ALICE);
        ILenderYieldAllocationLedger.UserAccount memory bounded = ledgerB.userAccount(ALICE);
        assertEq(onePage.cursor, 5);
        assertEq(bounded.cursor, 5);
        assertEq(onePage.claimableNative, previewClaim);
        assertEq(onePage.remainderScaled, previewRemainder);
        assertEq(bounded.claimableNative, onePage.claimableNative);
        assertEq(bounded.remainderScaled, onePage.remainderScaled);

        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.InvalidPageSize.selector, 0));
        coordinator.materialize(vaultA, BOB, 0);
        vm.expectRevert(abi.encodeWithSelector(LenderYieldAllocationLedger.InvalidPageSize.selector, 33));
        ledgerA.previewUser(BOB, 33);
    }

    function testFuzz_CumulativeFundingSplitIsPartitionInvariant(uint96 dueSeed, uint96 firstSeed) public {
        uint256 due = bound(uint256(dueSeed), 1, type(uint96).max);
        uint256 first = bound(uint256(firstSeed), 1, due);
        _setBoth(ALICE, 1);
        vm.warp(110);

        uint256 oneShot = _liability(vaultA, bytes32("fuzz-one-shot"), 100, 110, due);
        uint256 partitioned = _liability(vaultB, bytes32("fuzz-partitioned"), 100, 110, due);
        _creditAndSettle(vaultA, oneShot, bytes32("fuzz-one-source"), bytes32("fuzz-one-use"), due);

        bytes32 partitionSource = bytes32("fuzz-partition-source");
        _recordCredit(vaultB, partitionSource, due);
        _settle(vaultB, partitioned, partitionSource, bytes32("fuzz-first-use"), first);
        ILenderYieldAllocationLedger.Liability memory prefix = ledgerB.liability(partitioned);
        assertEq(prefix.juniorFunded, (first * 80) / 100);
        assertEq(prefix.seniorFunded, first - prefix.juniorFunded);

        if (first < due) {
            _settle(vaultB, partitioned, partitionSource, bytes32("fuzz-second-use"), due - first);
        }

        ILenderYieldAllocationLedger.Liability memory one = ledgerA.liability(oneShot);
        ILenderYieldAllocationLedger.Liability memory many = ledgerB.liability(partitioned);
        assertEq(many.fundedNative, due);
        assertEq(many.juniorFunded, one.juniorFunded);
        assertEq(many.seniorFunded, one.seniorFunded);
    }

    function testFuzz_HistoricalAllocationConservesIndexedAndResidue(
        uint96 dueSeed,
        uint64 aliceSharesSeed,
        uint64 bobSharesSeed
    ) public {
        uint256 due = bound(uint256(dueSeed), 1, type(uint96).max);
        uint256 aliceShares = bound(uint256(aliceSharesSeed), 1, type(uint64).max);
        uint256 bobShares = bound(uint256(bobSharesSeed), 1, type(uint64).max);
        _setBoth(ALICE, aliceShares);
        _setBoth(BOB, bobShares);
        vm.warp(101);

        uint256 liabilityId = _liability(vaultA, bytes32("fuzz-conservation"), 100, 101, due);
        _creditAndSettle(
            vaultA, liabilityId, bytes32("fuzz-conservation-source"), bytes32("fuzz-conservation-use"), due
        );

        coordinator.materialize(vaultA, ALICE, 32);
        coordinator.materialize(vaultA, BOB, 32);
        (
            uint256 funded,
            uint256 indexedNative,
            uint256 indexedFraction,
            uint256 unallocatedNative,
            uint256 unallocatedFraction,
            uint256 materializedNative,
            uint256 materializedFraction,
            bool conserved,
            bool materializedWithinIndexed
        ) = ledgerA.distributionConservation();

        assertEq(funded, due);
        assertTrue(conserved);
        assertTrue(materializedWithinIndexed);
        assertEq(materializedNative, indexedNative);
        assertEq(materializedFraction, indexedFraction);
        uint256 fractionSum = indexedFraction + unallocatedFraction;
        uint256 carry = fractionSum >= SCALE ? 1 : 0;
        if (carry != 0) fractionSum -= SCALE;
        assertEq(indexedNative + unallocatedNative + carry, funded);
        assertEq(fractionSum, 0);
    }
}
