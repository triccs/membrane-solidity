// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IBridgeRecoveryLedger} from "../contracts/interfaces/IBridgeRecoveryLedger.sol";
import {IBridgeFundingReconciler} from "../contracts/interfaces/IBridgeFundingReconciler.sol";
import {BridgeRecoveryLedger} from "../contracts/vaults/BridgeRecoveryLedger.sol";
import {BridgeFundingReconciler} from "../contracts/vaults/BridgeFundingReconciler.sol";
import {BridgeRecoveryFactory, BridgeRecoveryAuthority, BridgeRecoveryVault} from "./BridgeRecoveryLedger.t.sol";

contract R46BridgeFundingReconcilerTest is Test {
    address internal constant A = address(0xA11CE);
    address internal constant B = address(0xB0B);
    address internal constant C = address(0xCAFE);
    address internal constant D = address(0xD00D);
    BridgeRecoveryLedger internal implementation;
    BridgeRecoveryFactory internal factory;
    BridgeRecoveryAuthority internal authority;
    BridgeRecoveryVault internal vault;
    BridgeRecoveryLedger internal ledger;
    BridgeFundingReconciler internal reconciler;

    function setUp() public {
        implementation = new BridgeRecoveryLedger();
        factory = new BridgeRecoveryFactory(address(implementation));
        authority = new BridgeRecoveryAuthority();
        vault = new BridgeRecoveryVault();
        ledger = factory.deploy(address(vault), address(authority));
        reconciler = new BridgeFundingReconciler(address(ledger));
    }

    function test_ConstructorPinsRealCloneAndRejectsInvalidBindings() public {
        assertEq(address(reconciler.ledger()), address(ledger));
        assertEq(reconciler.ledgerFactory(), address(factory));
        assertEq(reconciler.vault(), address(vault));
        assertEq(reconciler.authorizedRecorder(), address(authority));
        vm.expectRevert(IBridgeFundingReconciler.InvalidLedgerBinding.selector);
        new BridgeFundingReconciler(address(0));
        vm.expectRevert(IBridgeFundingReconciler.InvalidLedgerBinding.selector);
        new BridgeFundingReconciler(A);
        vm.expectRevert(IBridgeFundingReconciler.InvalidLedgerBinding.selector);
        new BridgeFundingReconciler(address(implementation));
        address uninitialized = Clones.clone(address(implementation));
        vm.expectRevert(IBridgeFundingReconciler.InvalidLedgerBinding.selector);
        new BridgeFundingReconciler(uninitialized);
    }

    function test_ThreeEqualOwnersReleasePreviouslyReservedAtomsExactly() public {
        uint256 lot = _equalLot("three", 3, false);
        authority.fundSource(ledger, "fund-two", "three", 2);
        uint256 first = reconciler.start(lot);
        _processAndAssert(reconciler, first, 0, 3, 3, 0);
        assertEq(reconciler.seal(first), 2);
        assertEq(reconciler.ownerAllocation(first, A), 0);
        assertEq(reconciler.ownerAllocation(first, B), 0);
        assertEq(reconciler.ownerAllocation(first, C), 0);
        _state(lot, 2, 2);
        authority.fundSource(ledger, "fund-third", "three", 1);
        uint256 second = reconciler.start(lot);
        _processAndAssert(reconciler, second, 0, 1, 1, 1);
        _processAndAssert(reconciler, second, 1, 2, 3, 3);
        assertEq(reconciler.seal(second), 0);
        assertEq(reconciler.ownerAllocation(second, A), 1);
        assertEq(reconciler.ownerAllocation(second, B), 1);
        assertEq(reconciler.ownerAllocation(second, C), 1);
        _state(lot, 3, 0);
        assertEq(ledger.recoveryBackingNative(), 3);
        assertEq(address(ledger).balance, 0);
        assertEq(address(reconciler).balance, 0);
    }

    function test_ThreeSuccessiveJobsAccumulateThenReleaseResidue() public {
        uint256 lot = _equalLot("three-jobs", 3, false);
        uint256[3] memory weights = [uint256(1), 1, 1];
        authority.fundSource(ledger, "one", "three-jobs", 1);
        uint256 first = _runBoundedJob(reconciler, lot, 0, 1, weights, 1);
        _state(lot, 1, 1);
        authority.fundSource(ledger, "two", "three-jobs", 1);
        uint256 second = _runBoundedJob(reconciler, lot, 1, 2, weights, 2);
        _state(lot, 2, 2);
        authority.fundSource(ledger, "three", "three-jobs", 1);
        uint256 third = _runBoundedJob(reconciler, lot, 2, 3, weights, 1);
        _state(lot, 3, 0);
        for (uint256 i; i < 3; ++i) {
            assertEq(reconciler.ownerAllocation(first, _owner(i)), 0);
            assertEq(reconciler.ownerAllocation(second, _owner(i)), 0);
            assertEq(reconciler.ownerAllocation(third, _owner(i)), 1);
        }
    }

    function test_PagePartitionEquivalenceUsesExactKnownAllocations() public {
        _shares("a", A, 2, 2);
        _shares("b", B, 3, 5);
        _shares("c", C, 5, 10);
        (, uint256 lot) = authority.debit(ledger, "partition", 17, false);
        authority.fundSource(ledger, "fund", "partition", 13);
        BridgeFundingReconciler other = new BridgeFundingReconciler(address(ledger));
        uint256 first = reconciler.start(lot);
        uint256 second = other.start(lot);
        _processAndAssert(reconciler, first, 0, 3, 10, 11);
        _processAndAssert(other, second, 0, 1, 2, 2);
        _processAndAssert(other, second, 1, 2, 10, 11);
        assertEq(reconciler.seal(first), 2);
        assertEq(other.seal(second), 2);
        assertEq(reconciler.ownerAllocation(first, A), 2);
        assertEq(reconciler.ownerAllocation(first, B), 3);
        assertEq(reconciler.ownerAllocation(first, C), 6);
        _sameAllocations(reconciler, first, other, second);
    }

    function test_StagingIsNotApprovedAndSealRequiresCompletePrefix() public {
        uint256 lot = _equalLot("staging", 3, false);
        authority.fundSource(ledger, "fund", "staging", 3);
        uint256 job = reconciler.start(lot);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.JobNotSealed.selector, job));
        reconciler.ownerAllocation(job, A);
        _processAndAssert(reconciler, job, 0, 1, 1, 1);
        assertEq(reconciler.jobProgress(job).stagedCreditSum, 1);
        _state(lot, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.IncompleteJob.selector, job));
        reconciler.seal(job);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.JobNotSealed.selector, job));
        reconciler.ownerAllocation(job, A);
        _processAndAssert(reconciler, job, 1, 2, 3, 3);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.JobNotSealed.selector, job));
        reconciler.ownerAllocation(job, A);
        reconciler.seal(job);
        assertEq(reconciler.ownerAllocation(job, A), 1);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.OwnerNotProcessed.selector, job, D));
        reconciler.ownerAllocation(job, D);
    }

    function test_ExactOnceActiveConflictAndPermissionlessProgress() public {
        uint256 lot = _equalLot("once", 3, false);
        authority.fundSource(ledger, "fund", "once", 3);
        vm.prank(D);
        uint256 job = reconciler.start(lot);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.ActiveJobExists.selector, lot, job));
        reconciler.start(lot);
        vm.prank(A);
        reconciler.process(job, 0, 3);
        _assertPage(reconciler, job, 3, 3, 3, 0, 0);
        vm.prank(B);
        reconciler.seal(job);
        assertEq(reconciler.activeJob(lot), 0);
        _state(lot, 3, 0);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.JobAlreadySealed.selector, job));
        reconciler.seal(job);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.JobAlreadySealed.selector, job));
        reconciler.process(job, 0, 3);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.NoNewFunding.selector, lot, 3, 3));
        reconciler.start(lot);
        assertEq(reconciler.jobCount(), 1);
        assertEq(reconciler.ownerAllocation(job, A), 1);
    }

    function test_PrewriteBadPagesAndStaleCursorLeaveStateUnchanged() public {
        uint256 lot = _equalLot("pages", 3, false);
        authority.fundSource(ledger, "fund", "pages", 3);
        uint256 job = reconciler.start(lot);
        bytes32 before = _progressHash(job);
        _badPage(job, 0, 0, 3);
        assertEq(_progressHash(job), before);
        _badPage(job, 0, 33, 3);
        assertEq(_progressHash(job), before);
        _badPage(job, 0, 4, 3);
        assertEq(_progressHash(job), before);
        _processAndAssert(reconciler, job, 0, 2, 2, 2);
        before = _progressHash(job);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.UnexpectedCursor.selector, 0, 2));
        reconciler.process(job, 0, 1);
        assertEq(_progressHash(job), before);
        _badPage(job, 2, 2, 1);
        assertEq(_progressHash(job), before);
        _processAndAssert(reconciler, job, 2, 1, 3, 3);
        _badPage(job, 3, 1, 0);
        reconciler.seal(job);
        assertEq(reconciler.ownerAllocation(job, A), 1);
        assertEq(reconciler.ownerAllocation(job, B), 1);
        assertEq(reconciler.ownerAllocation(job, C), 1);
    }

    function test_FortyOwnerPrefixIndependentlyEnforcesThirtyTwoPageCap() public {
        for (uint256 i; i < 40; ++i) {
            _shares(bytes32(i + 1), address(uint160(0x1000 + i)), 1, i + 1);
        }
        (, uint256 lot) = authority.debit(ledger, "many", 40, false);
        authority.fundSource(ledger, "fund", "many", 40);
        uint256 job = reconciler.start(lot);
        _badPage(job, 0, 33, 40);
        _processAndAssert(reconciler, job, 0, 32, 32, 32);
        _processAndAssert(reconciler, job, 32, 8, 40, 40);
        assertEq(reconciler.seal(job), 0);
        assertEq(reconciler.ownerAllocation(job, address(0x1000)), 1);
        assertEq(reconciler.ownerAllocation(job, address(0x1027)), 1);
    }

    function test_InterleavedLotsKeepDistinctWeightsSnapshotsAndReserves() public {
        uint256 firstLot = _equalLot("first", 9, false);
        _shares("a-new", A, 2, 4);
        _shares("b-new", B, 3, 6);
        _shares("c-new", C, 5, 10);
        (, uint256 secondLot) = authority.debit(ledger, "second", 17, false);
        authority.fundSource(ledger, "first-2", "first", 2);
        authority.fundSource(ledger, "second-4", "second", 4);
        uint256 first = reconciler.start(firstLot);
        uint256 second = reconciler.start(secondLot);
        _processAndAssert(reconciler, first, 0, 1, 1, 0);
        authority.fundSource(ledger, "first-3", "first", 1);
        _processAndAssert(reconciler, second, 0, 2, 5, 1);
        authority.fundSource(ledger, "second-7", "second", 3);
        _processAndAssert(reconciler, first, 1, 2, 3, 0);
        bytes32 secondProgress = _progressHash(second);
        assertEq(reconciler.seal(first), 2);
        assertEq(_progressHash(second), secondProgress);
        _state(firstLot, 2, 2);
        _state(secondLot, 0, 0);
        _processAndAssert(reconciler, second, 2, 1, 10, 3);
        assertEq(reconciler.seal(second), 1);
        uint256[3] memory firstWeights = [uint256(1), 1, 1];
        uint256[3] memory secondWeights = [uint256(2), 3, 5];
        _assertBoundedDeltas(reconciler, first, 0, 2, firstWeights);
        _assertBoundedDeltas(reconciler, second, 0, 4, secondWeights);
        _state(firstLot, 2, 2);
        _state(secondLot, 4, 1);

        uint256 third = reconciler.start(firstLot); // snapshot3, previous sealed2/residue2
        uint256 fourth = reconciler.start(secondLot); // snapshot7, previous sealed4/residue1
        _processAndAssert(reconciler, fourth, 0, 1, 2, 1);
        authority.fundSource(ledger, "first-6", "first", 3);
        _processAndAssert(reconciler, third, 0, 2, 2, 2);
        _processAndAssert(reconciler, fourth, 1, 2, 10, 3);
        authority.fundSource(ledger, "second-10", "second", 3);
        _processAndAssert(reconciler, third, 2, 1, 3, 3);
        bytes32 fourthProgress = _progressHash(fourth);
        assertEq(reconciler.seal(third), 0);
        assertEq(_progressHash(fourth), fourthProgress);
        _state(firstLot, 3, 0);
        _state(secondLot, 4, 1);
        assertEq(reconciler.seal(fourth), 1);
        _assertBoundedDeltas(reconciler, third, 2, 3, firstWeights);
        _assertBoundedDeltas(reconciler, fourth, 4, 7, secondWeights);
        _state(firstLot, 3, 0);
        _state(secondLot, 7, 1);

        // Growth during the preceding jobs remains available to later jobs only.
        uint256 fifth = _runBoundedJob(reconciler, firstLot, 3, 6, firstWeights, 1);
        _state(secondLot, 7, 1);
        uint256 sixth = _runBoundedJob(reconciler, secondLot, 7, 10, secondWeights, 2);
        assertEq(reconciler.ownerAllocation(fifth, A), 1);
        assertEq(reconciler.ownerAllocation(sixth, C), 2);
        _state(firstLot, 6, 0);
        _state(secondLot, 10, 0);
    }

    function test_LaterEpochOwnersAndFundingGrowthDoNotResetSnapshot() public {
        uint256 lot = _equalLot("old", 6, true);
        authority.fundSource(ledger, "first-funding", "old", 2);
        uint256 first = reconciler.start(lot);
        _processAndAssert(reconciler, first, 0, 1, 1, 0);
        _shares("new-epoch", D, 9, 9);
        authority.debit(ledger, "new-lot", 9, false);
        authority.fundSource(ledger, "growth", "old", 1);
        assertEq(ledger.historicalOwnerCount(), 4);
        assertEq(reconciler.jobProgress(first).historicalOwnerPrefix, 3);
        assertEq(reconciler.jobProgress(first).snapshot.fundedNative, 2);
        _processAndAssert(reconciler, first, 1, 2, 3, 0);
        assertEq(reconciler.seal(first), 2);
        _state(lot, 2, 2);
        uint256 second = reconciler.start(lot);
        assertEq(reconciler.jobProgress(second).snapshot.fundedNative, 3);
        _processAndAssert(reconciler, second, 0, 3, 3, 3);
        assertEq(reconciler.seal(second), 0);
        _state(lot, 3, 0);
        assertEq(reconciler.ownerAllocation(second, A), 1);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.OwnerNotProcessed.selector, second, D));
        reconciler.ownerAllocation(second, D);
    }

    function test_ZeroWeightHistoricalOwnerIsProcessedOnceAndReturnsZero() public {
        _shares("old-a", A, 1, 1);
        _shares("a-exit", A, 0, 0);
        _shares("b", B, 1, 1);
        _shares("c", C, 1, 2);
        (, uint256 lot) = authority.debit(ledger, "zero-weight", 2, false);
        authority.fundSource(ledger, "fund", "zero-weight", 2);
        uint256 job = reconciler.start(lot);
        _processAndAssert(reconciler, job, 0, 1, 0, 0);
        assertEq(reconciler.jobProgress(job).cursor, 1);
        assertEq(reconciler.jobProgress(job).weightSum, 0);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.UnexpectedCursor.selector, 0, 1));
        reconciler.process(job, 0, 1);
        _processAndAssert(reconciler, job, 1, 2, 2, 2);
        assertEq(reconciler.seal(job), 0);
        assertEq(reconciler.ownerAllocation(job, A), 0);
        assertEq(reconciler.ownerAllocation(job, B), 1);
        assertEq(reconciler.ownerAllocation(job, C), 1);
    }

    function test_UnknownLotsJobsNoFundingAndUnauthorizedLedgerFactsReject() public {
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.InvalidLotId.selector, 1));
        reconciler.start(1);
        assertEq(reconciler.jobCount(), 0);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.UnknownJob.selector, 0));
        reconciler.process(0, 0, 1);
        uint256 lot = _equalLot("unfunded", 3, false);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.NoNewFunding.selector, lot, 0, 0));
        reconciler.start(lot);
        assertEq(reconciler.jobCount(), 0);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.NotAuthorized.selector, address(this)));
        ledger.recordSourceBridgeRecoveryFunding("not-authorized", "unfunded", 3);
        assertEq(ledger.recoveryLot(lot).fundedNative, 0);
        _state(lot, 0, 0);
    }

    function test_FullUint256PrecisionAndReserveRelease() public {
        uint256 maximum = type(uint256).max;
        _shares("large", A, maximum - 1, maximum - 1);
        _shares("atom", B, 1, maximum);
        (, uint256 lot) = authority.debit(ledger, "full-width", maximum, false);
        authority.fundSource(ledger, "almost-full", "full-width", maximum - 1);
        uint256 first = reconciler.start(lot);
        _processAndAssert(reconciler, first, 0, 2, maximum, maximum - 2);
        assertEq(reconciler.seal(first), 1);
        assertEq(reconciler.ownerAllocation(first, A), maximum - 2);
        assertEq(reconciler.ownerAllocation(first, B), 0);
        authority.fundSource(ledger, "last-atom", "full-width", 1);
        uint256 second = reconciler.start(lot);
        _processAndAssert(reconciler, second, 0, 2, maximum, 2);
        assertEq(reconciler.seal(second), 0);
        assertEq(reconciler.ownerAllocation(second, A), 1);
        assertEq(reconciler.ownerAllocation(second, B), 1);
        _state(lot, maximum, 0);
        assertEq(ledger.recoveryBackingNative(), maximum);
    }

    function testFuzz_PagePartitionsProduceIdenticalSealedFacts(
        uint96 aSeed,
        uint96 bSeed,
        uint96 cSeed,
        uint128 fundingSeed,
        uint8 pageSeed
    ) public {
        uint256[3] memory weights = [uint256(aSeed) + 1, uint256(bSeed) + 1, uint256(cSeed) + 1];
        uint256 total = weights[0] + weights[1] + weights[2];
        // F0=S+1 guarantees positive prior allocations for every owner and reserve0=1.
        uint256 from = total + 1;
        uint256 to = from + uint256(fundingSeed) + 1;
        uint256 lot = _weightedLot(weights[0], weights[1], weights[2], to);
        authority.fundSource(ledger, "initial", "weighted", from);
        BridgeFundingReconciler other = new BridgeFundingReconciler(address(ledger));
        uint256 firstInitial = _runBoundedJob(reconciler, lot, 0, from, weights, 3);
        uint256 otherInitial = _runBoundedJob(other, lot, 0, from, weights, 1 + uint256(pageSeed) % 2);
        assertEq(reconciler.ownerAllocation(firstInitial, A), weights[0]);
        assertEq(other.ownerAllocation(otherInitial, C), weights[2]);
        _state(lot, from, 1);
        authority.fundSource(ledger, "later", "weighted", to - from);
        uint256 first = _runBoundedJob(reconciler, lot, from, to, weights, 3);
        uint256 second = _runBoundedJob(other, lot, from, to, weights, 1 + uint256(pageSeed) % 2);
        _sameAllocations(reconciler, first, other, second);
        // Both job deltas for EVERY owner have already been independently checked.
        for (uint256 i; i < 3; ++i) {
            address owner = _owner(i);
            assertEq(
                reconciler.ownerAllocation(firstInitial, owner) + reconciler.ownerAllocation(first, owner),
                _boundedTarget(to, weights[i], total)
            );
        }
    }

    function testFuzz_CumulativeFundingPreservesExactTargetsAndSourceResidue(
        uint32 aSeed,
        uint32 bSeed,
        uint32 cSeed,
        uint96 fundingSeed,
        uint96 firstSeed
    ) public {
        uint256[3] memory weights = [uint256(aSeed) + 1, uint256(bSeed) + 1, uint256(cSeed) + 1];
        uint256 finalFunding = uint256(fundingSeed) + 3;
        uint256 firstFunding = bound(uint256(firstSeed), 1, finalFunding - 2);
        uint256 secondFunding = firstFunding + 1 + (uint256(firstSeed) >> 32) % (finalFunding - firstFunding - 1);
        uint256 lot = _weightedLot(weights[0], weights[1], weights[2], finalFunding);
        authority.fundSource(ledger, "first", "weighted", firstFunding);
        uint256 first = _runBoundedJob(reconciler, lot, 0, firstFunding, weights, 1);
        authority.fundSource(ledger, "second", "weighted", secondFunding - firstFunding);
        uint256 second = _runBoundedJob(reconciler, lot, firstFunding, secondFunding, weights, 2);
        authority.fundSource(ledger, "third", "weighted", finalFunding - secondFunding);
        uint256 third = _runBoundedJob(reconciler, lot, secondFunding, finalFunding, weights, 1);
        uint256 total = weights[0] + weights[1] + weights[2];
        uint256 allocated;
        for (uint256 i; i < 3; ++i) {
            address owner = _owner(i);
            uint256 cumulative = reconciler.ownerAllocation(first, owner) + reconciler.ownerAllocation(second, owner)
                + reconciler.ownerAllocation(third, owner);
            assertEq(cumulative, _boundedTarget(finalFunding, weights[i], total));
            allocated += cumulative;
        }
        (uint256 sealedFunding, uint256 reserve) = reconciler.lotState(lot);
        assertEq(sealedFunding, finalFunding);
        assertEq(allocated + reserve, finalFunding);
    }

    function _processAndAssert(
        BridgeFundingReconciler target,
        uint256 job,
        uint256 cursor,
        uint256 count,
        uint256 expectedWeightSum,
        uint256 expectedStagedSum
    ) internal {
        IBridgeFundingReconciler.Job memory before = target.jobProgress(job);
        assertEq(before.cursor, cursor);
        (uint256 fundedBefore, uint256 reserveBefore) = target.lotState(before.lotId);
        assertEq(target.process(job, cursor, count), cursor + count);
        _assertPage(target, job, cursor + count, expectedWeightSum, expectedStagedSum, fundedBefore, reserveBefore);
        IBridgeFundingReconciler.Job memory afterPage = target.jobProgress(job);
        assertEq(keccak256(abi.encode(afterPage.snapshot)), keccak256(abi.encode(before.snapshot)));
        assertEq(afterPage.historicalOwnerPrefix, before.historicalOwnerPrefix);
        assertEq(afterPage.fundedFrom, before.fundedFrom);
        assertEq(afterPage.reserveFrom, before.reserveFrom);
    }

    function _assertPage(
        BridgeFundingReconciler target,
        uint256 job,
        uint256 expectedCursor,
        uint256 expectedWeightSum,
        uint256 expectedStagedSum,
        uint256 expectedSealedFunding,
        uint256 expectedSealedReserve
    ) internal view {
        IBridgeFundingReconciler.Job memory progress = target.jobProgress(job);
        assertEq(progress.cursor, expectedCursor);
        assertEq(progress.weightSum, expectedWeightSum);
        assertEq(progress.stagedCreditSum, expectedStagedSum);
        assertLe(progress.cursor, progress.historicalOwnerPrefix);
        assertLe(progress.weightSum, progress.snapshot.totalSharesAtCheckpoint);
        uint256 budget = progress.reserveFrom + (progress.snapshot.fundedNative - progress.fundedFrom);
        assertLe(progress.stagedCreditSum, budget);
        assertTrue(!progress.isSealed);
        assertEq(target.activeJob(progress.lotId), job);
        (uint256 funding, uint256 reserve) = target.lotState(progress.lotId);
        assertEq(funding, expectedSealedFunding);
        assertEq(reserve, expectedSealedReserve);
    }

    function _runBoundedJob(
        BridgeFundingReconciler target,
        uint256 lot,
        uint256 from,
        uint256 to,
        uint256[3] memory weights,
        uint256 firstPageCount
    ) internal returns (uint256 job) {
        uint256 total = weights[0] + weights[1] + weights[2];
        uint256 expectedReserveFrom = _boundedReserve(from, weights);
        (uint256 sealedFunding, uint256 sealedReserve) = target.lotState(lot);
        assertEq(sealedFunding, from);
        assertEq(sealedReserve, expectedReserveFrom);
        job = target.start(lot);
        IBridgeFundingReconciler.Job memory initial = target.jobProgress(job);
        assertEq(initial.fundedFrom, from);
        assertEq(initial.reserveFrom, expectedReserveFrom);
        assertEq(initial.snapshot.fundedNative, to);
        assertEq(initial.snapshot.totalSharesAtCheckpoint, total);
        assertEq(initial.historicalOwnerPrefix, 3);
        _assertPage(target, job, 0, 0, 0, from, expectedReserveFrom);
        _processAndAssert(
            target,
            job,
            0,
            firstPageCount,
            _prefixWeight(weights, firstPageCount),
            _boundedStaged(from, to, weights, firstPageCount)
        );
        if (firstPageCount < 3) {
            _processAndAssert(
                target, job, firstPageCount, 3 - firstPageCount, total, _boundedStaged(from, to, weights, 3)
            );
        }
        uint256 expectedReserveTo = _boundedReserve(to, weights);
        assertEq(target.seal(job), expectedReserveTo);
        (sealedFunding, sealedReserve) = target.lotState(lot);
        assertEq(sealedFunding, to);
        assertEq(sealedReserve, expectedReserveTo);
        assertEq(target.activeJob(lot), 0);
        assertTrue(target.jobProgress(job).isSealed);
        _assertBoundedDeltas(target, job, from, to, weights);
    }

    function _assertBoundedDeltas(
        BridgeFundingReconciler target,
        uint256 job,
        uint256 from,
        uint256 to,
        uint256[3] memory weights
    ) internal view {
        uint256 total = weights[0] + weights[1] + weights[2];
        for (uint256 i; i < 3; ++i) {
            uint256 expected = _boundedTarget(to, weights[i], total) - _boundedTarget(from, weights[i], total);
            assertEq(target.ownerAllocation(job, _owner(i)), expected);
        }
    }

    /// @dev Independent oracle: partition fuzz products fit <2^225; cumulative fuzz products fit <2^129.
    ///      The hardcoded full-uint256 test intentionally does not use this bounded-width oracle.
    function _boundedTarget(uint256 funding, uint256 weight, uint256 denominator) internal pure returns (uint256) {
        return funding * weight / denominator;
    }

    function _boundedReserve(uint256 funding, uint256[3] memory weights) internal pure returns (uint256) {
        uint256 total = weights[0] + weights[1] + weights[2];
        uint256 allocated;
        for (uint256 i; i < 3; ++i) {
            allocated += _boundedTarget(funding, weights[i], total);
        }
        return funding - allocated;
    }

    function _boundedStaged(uint256 from, uint256 to, uint256[3] memory weights, uint256 count)
        internal
        pure
        returns (uint256 staged)
    {
        uint256 total = weights[0] + weights[1] + weights[2];
        for (uint256 i; i < count; ++i) {
            staged += _boundedTarget(to, weights[i], total) - _boundedTarget(from, weights[i], total);
        }
    }

    function _prefixWeight(uint256[3] memory weights, uint256 count) internal pure returns (uint256 sum) {
        for (uint256 i; i < count; ++i) {
            sum += weights[i];
        }
    }

    function _owner(uint256 index) internal pure returns (address) {
        address[3] memory owners = [A, B, C];
        return owners[index];
    }

    function _equalLot(bytes32 source, uint256 debit, bool close) internal returns (uint256 lot) {
        _shares("a", A, 1, 1);
        _shares("b", B, 1, 2);
        _shares("c", C, 1, 3);
        (, lot) = authority.debit(ledger, source, debit, close);
    }

    function _weightedLot(uint256 a, uint256 b, uint256 c, uint256 debit) internal returns (uint256 lot) {
        _shares("a", A, a, a);
        _shares("b", B, b, a + b);
        _shares("c", C, c, a + b + c);
        (, lot) = authority.debit(ledger, "weighted", debit, false);
    }

    function _shares(bytes32 key, address owner, uint256 shares, uint256 total) internal {
        authority.change(ledger, key, owner, shares, total);
    }

    function _state(uint256 lot, uint256 funded, uint256 reserve) internal view {
        (uint256 actualFunding, uint256 actualReserve) = reconciler.lotState(lot);
        assertEq(actualFunding, funded);
        assertEq(actualReserve, reserve);
    }

    function _progressHash(uint256 job) internal view returns (bytes32) {
        return keccak256(abi.encode(reconciler.jobProgress(job)));
    }

    function _badPage(uint256 job, uint256 cursor, uint256 count, uint256 remaining) internal {
        bytes32 before = _progressHash(job);
        IBridgeFundingReconciler.Job memory progress = reconciler.jobProgress(job);
        (uint256 sealedFunding, uint256 sealedReserve) = reconciler.lotState(progress.lotId);
        vm.expectRevert(abi.encodeWithSelector(IBridgeFundingReconciler.InvalidPage.selector, count, remaining));
        reconciler.process(job, cursor, count);
        assertEq(_progressHash(job), before);
        _state(progress.lotId, sealedFunding, sealedReserve);
        assertEq(reconciler.activeJob(progress.lotId), job);
    }

    function _sameAllocations(
        BridgeFundingReconciler first,
        uint256 firstJob,
        BridgeFundingReconciler second,
        uint256 secondJob
    ) internal view {
        assertEq(first.ownerAllocation(firstJob, A), second.ownerAllocation(secondJob, A));
        assertEq(first.ownerAllocation(firstJob, B), second.ownerAllocation(secondJob, B));
        assertEq(first.ownerAllocation(firstJob, C), second.ownerAllocation(secondJob, C));
    }
}
