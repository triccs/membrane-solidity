// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IBridgeRecoveryLedger} from "../contracts/interfaces/IBridgeRecoveryLedger.sol";
import {BridgeRecoveryLedger} from "../contracts/vaults/BridgeRecoveryLedger.sol";

contract BridgeRecoveryVault {}

contract BridgeRecoveryAuthority {
    function change(
        IBridgeRecoveryLedger ledger,
        bytes32 mutationKey,
        address owner,
        uint256 nextOwnerShares,
        uint256 nextTotalShares
    ) external returns (bool, uint256) {
        return ledger.recordBridgeOwnershipChange(mutationKey, owner, nextOwnerShares, nextTotalShares);
    }

    function debit(IBridgeRecoveryLedger ledger, bytes32 sourceKey, uint256 amount, bool closesEpoch)
        external
        returns (bool, uint256)
    {
        return ledger.recordBridgeDebit(sourceKey, amount, closesEpoch);
    }

    function fund(
        IBridgeRecoveryLedger ledger,
        bytes32 repaymentKey,
        IBridgeRecoveryLedger.FundingAllocation[] calldata allocations,
        uint256 maxLots
    ) external returns (bool, uint256) {
        return ledger.recordBridgeRecoveryFunding(repaymentKey, allocations, maxLots);
    }

    function fundSource(IBridgeRecoveryLedger ledger, bytes32 repaymentKey, bytes32 sourceKey, uint256 amount)
        external
        returns (bool, uint256)
    {
        return ledger.recordSourceBridgeRecoveryFunding(repaymentKey, sourceKey, amount);
    }
}

contract BridgeRecoveryFactory {
    address public immutable bridgeRecoveryLedgerImplementation;

    constructor(address implementation_) {
        bridgeRecoveryLedgerImplementation = implementation_;
    }

    function deploy(address vault, address authorized) external returns (BridgeRecoveryLedger ledger) {
        ledger = BridgeRecoveryLedger(Clones.clone(bridgeRecoveryLedgerImplementation));
        ledger.initialize(vault, authorized);
    }
}

contract BridgeRecoveryLedgerTest is Test {
    address internal constant OWNER_A = address(0xA11CE);
    address internal constant OWNER_B = address(0xB0B);
    address internal constant SUCCESSOR = address(0xCAFE);

    BridgeRecoveryLedger internal implementation;
    BridgeRecoveryFactory internal factory;
    BridgeRecoveryAuthority internal authority;
    BridgeRecoveryVault internal vault;
    BridgeRecoveryLedger internal ledger;

    function setUp() public {
        implementation = new BridgeRecoveryLedger();
        factory = new BridgeRecoveryFactory(address(implementation));
        authority = new BridgeRecoveryAuthority();
        vault = new BridgeRecoveryVault();
        ledger = factory.deploy(address(vault), address(authority));
        _change(ledger, bytes32("owner-a"), OWNER_A, 60, 60);
        _change(ledger, bytes32("owner-b"), OWNER_B, 40, 100);
    }

    function test_InitializationPinsCloneAuthorityAndRejectsImplementationCall() public {
        assertEq(ledger.factory(), address(factory));
        assertEq(ledger.vault(), address(vault));
        assertEq(ledger.authorized(), address(authority));
        assertEq(ledger.ownershipEpoch(), 1);

        vm.expectRevert(IBridgeRecoveryLedger.DirectImplementationCall.selector);
        implementation.initialize(address(vault), address(authority));
    }

    function test_SourceKeyedLotSnapshotsExactOwnership() public {
        (, uint256 lotId) = authority.debit(ledger, bytes32("debit-one"), 25, false);
        IBridgeRecoveryLedger.RecoveryLot memory lot = ledger.recoveryLot(lotId);

        assertEq(lot.sourceKey, bytes32("debit-one"));
        assertEq(lot.ownershipEpoch, 1);
        assertEq(lot.ownershipCheckpointId, 2);
        assertEq(lot.totalSharesAtCheckpoint, 100);
        assertEq(lot.debitedNative, 25);
        assertEq(ledger.ownerSharesAtLot(lotId, OWNER_A), 60);
        assertEq(ledger.ownerSharesAtLot(lotId, OWNER_B), 40);
        assertEq(ledger.recoveryDueNative(), 25);
        assertEq(ledger.recoveryBackingNative(), 0);
    }

    function test_FullDepletionClosesEpochWithoutErasingHistoricalOwners() public {
        (, uint256 lotId) = authority.debit(ledger, bytes32("full-debit"), 100, true);

        assertEq(ledger.ownershipEpoch(), 2);
        assertEq(ledger.currentTotalShares(), 0);
        assertEq(ledger.currentOwnerShares(OWNER_A), 0);
        assertEq(ledger.ownerSharesAtLot(lotId, OWNER_A), 60);
        assertEq(ledger.ownerSharesAtLot(lotId, OWNER_B), 40);

        _change(ledger, bytes32("successor-refill"), SUCCESSOR, 50, 50);
        assertEq(ledger.currentOwnerShares(SUCCESSOR), 50);
        assertEq(ledger.currentTotalShares(), 50);
        assertEq(ledger.recoveryDueNative(), 100, "refill changed historical deficit");
        assertEq(ledger.recoveryBackingNative(), 0, "refill funded historical recovery");
        assertEq(ledger.ownerSharesAtLot(lotId, SUCCESSOR), 0, "successor captured historical lot");
        assertEq(ledger.ownerSharesAtLot(lotId, OWNER_A), 60, "refill changed closed checkpoint");
    }

    function test_DifferentLotsKeepTheirOwnOwnershipCheckpoints() public {
        (, uint256 first) = authority.debit(ledger, bytes32("first"), 10, false);
        _change(ledger, bytes32("b-adds"), OWNER_B, 140, 200);
        (, uint256 second) = authority.debit(ledger, bytes32("second"), 20, false);

        assertEq(ledger.ownerSharesAtLot(first, OWNER_A), 60);
        assertEq(ledger.ownerSharesAtLot(first, OWNER_B), 40);
        assertEq(ledger.ownerSharesAtLot(second, OWNER_A), 60);
        assertEq(ledger.ownerSharesAtLot(second, OWNER_B), 140);
        assertEq(ledger.recoveryLot(first).totalSharesAtCheckpoint, 100);
        assertEq(ledger.recoveryLot(second).totalSharesAtCheckpoint, 200);
    }

    function test_ShareBurnsCheckpointAndWithdrawalClosurePreserveEarlierLot() public {
        (, uint256 first) = authority.debit(ledger, bytes32("before-burn"), 10, false);
        _change(ledger, bytes32("a-burn"), OWNER_A, 30, 70);
        (, uint256 second) = authority.debit(ledger, bytes32("after-burn"), 10, false);

        assertEq(ledger.ownerSharesAtLot(first, OWNER_A), 60);
        assertEq(ledger.ownerSharesAtLot(second, OWNER_A), 30);
        assertEq(ledger.ownerSharesAtLot(second, OWNER_B), 40);

        _change(ledger, bytes32("a-exit"), OWNER_A, 0, 40);
        _change(ledger, bytes32("b-exit"), OWNER_B, 0, 0);
        assertEq(ledger.ownershipEpoch(), 2);
        assertEq(ledger.currentTotalShares(), 0);
        assertEq(ledger.ownerSharesAtLot(first, OWNER_A), 60);
        assertEq(ledger.ownerSharesAtLot(second, OWNER_A), 30);
    }

    function test_ZeroDebitConsumesIdentityWithoutCreatingEntitlement() public {
        (bool applied, uint256 lotId) = authority.debit(ledger, bytes32("empty"), 0, false);
        assertTrue(applied);
        assertEq(lotId, 0);
        assertTrue(ledger.debitSourceUsed(bytes32("empty")));
        assertEq(ledger.lotCount(), 0);
        assertEq(ledger.recoveryDueNative(), 0);

        (applied, lotId) = authority.debit(ledger, bytes32("empty"), 0, false);
        assertFalse(applied);
        assertEq(lotId, 0);

        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.DebitSourceConflict.selector, bytes32("empty")));
        authority.debit(ledger, bytes32("empty"), 1, false);
    }

    function test_ReplaysReturnOriginalCheckpointAndConflictsReject() public {
        (bool applied, uint256 firstCheckpoint) = authority.change(ledger, bytes32("later"), OWNER_A, 70, 110);
        assertTrue(applied);
        _change(ledger, bytes32("later-two"), OWNER_B, 50, 120);

        uint256 replayedCheckpoint;
        (applied, replayedCheckpoint) = authority.change(ledger, bytes32("later"), OWNER_A, 70, 110);
        assertFalse(applied);
        assertEq(replayedCheckpoint, firstCheckpoint);

        vm.expectRevert(
            abi.encodeWithSelector(IBridgeRecoveryLedger.OwnershipMutationConflict.selector, bytes32("later"))
        );
        authority.change(ledger, bytes32("later"), OWNER_A, 71, 111);
    }

    function test_NoOpOwnershipMutationCannotCreateCheckpointOrCloseEmptyEpoch() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                IBridgeRecoveryLedger.InvalidOwnershipDelta.selector,
                uint256(60),
                uint256(60),
                uint256(100),
                uint256(100)
            )
        );
        authority.change(ledger, bytes32("noop"), OWNER_A, 60, 100);
        assertEq(ledger.ownershipCheckpointCount(), 2);
        assertEq(ledger.ownershipEpoch(), 1);
    }

    function test_RecoveryFundingChangesNoLiveShares() public {
        (, uint256 lotId) = authority.debit(ledger, bytes32("debit"), 40, false);
        uint256 epochBefore = ledger.ownershipEpoch();
        uint256 checkpointBefore = ledger.ownershipCheckpointCount();
        uint256 totalSharesBefore = ledger.currentTotalShares();

        IBridgeRecoveryLedger.FundingAllocation[] memory inputs = _one(lotId, 15);
        (bool applied, uint256 funded) = authority.fund(ledger, bytes32("repay"), inputs, 1);

        assertTrue(applied);
        assertEq(funded, 15);
        assertEq(ledger.recoveryDueNative(), 25);
        assertEq(ledger.recoveryBackingNative(), 15);
        assertEq(ledger.recoveryLot(lotId).fundedNative, 15);
        assertEq(ledger.ownershipEpoch(), epochBefore);
        assertEq(ledger.ownershipCheckpointCount(), checkpointBefore);
        assertEq(ledger.currentTotalShares(), totalSharesBefore);
        assertEq(ledger.currentOwnerShares(OWNER_A), 60);
        assertEq(ledger.currentOwnerShares(OWNER_B), 40);
    }

    function test_CumulativeFundedTargetsDoNotDependOnInstallmentCount() public {
        (, uint256 lotId) = authority.debit(ledger, bytes32("debit"), 7, false);
        authority.fund(ledger, bytes32("repay-1"), _one(lotId, 1), 1);
        authority.fund(ledger, bytes32("repay-2"), _one(lotId, 2), 1);
        authority.fund(ledger, bytes32("repay-3"), _one(lotId, 4), 1);

        assertEq(ledger.recoveryLot(lotId).fundedNative, 7);
        assertEq(ledger.ownerFundedTarget(lotId, OWNER_A), 4);
        assertEq(ledger.ownerFundedTarget(lotId, OWNER_B), 2);
        assertEq(ledger.ownerFundedTarget(lotId, OWNER_A), Math.mulDiv(uint256(7), uint256(60), uint256(100)));
        assertLe(
            ledger.ownerFundedTarget(lotId, OWNER_A) + ledger.ownerFundedTarget(lotId, OWNER_B),
            7,
            "neutral atom was assigned"
        );
    }

    function test_UnattributedFundingIsOldestHeadFifoAndCrossesOnlyCompletedLots() public {
        (, uint256 first) = authority.debit(ledger, bytes32("first"), 10, false);
        (, uint256 second) = authority.debit(ledger, bytes32("second"), 20, false);
        assertEq(ledger.outstandingLotHead(), first);
        assertEq(ledger.outstandingLotTail(), second);

        (bool applied, uint256 funded) = authority.fund(ledger, bytes32("partial"), _one(first, 4), 1);
        assertTrue(applied);
        assertEq(funded, 4);
        assertEq(ledger.recoveryLot(first).fundedNative, 4);
        assertEq(ledger.recoveryLot(second).fundedNative, 0);
        assertEq(ledger.recoveryDueNative(), 26);

        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.FundingOutOfOrder.selector, second, first));
        authority.fund(ledger, bytes32("cannot-skip"), _one(second, 5), 1);
        assertEq(ledger.recoveryLot(first).fundedNative, 4);
        assertEq(ledger.recoveryLot(second).fundedNative, 0);
        assertEq(ledger.recoveryBackingNative(), 4);

        IBridgeRecoveryLedger.FundingAllocation[] memory incompleteCrossing =
            new IBridgeRecoveryLedger.FundingAllocation[](2);
        incompleteCrossing[0] = IBridgeRecoveryLedger.FundingAllocation(first, 5);
        incompleteCrossing[1] = IBridgeRecoveryLedger.FundingAllocation(second, 5);
        vm.expectRevert(
            abi.encodeWithSelector(IBridgeRecoveryLedger.IncompleteHeadFunding.selector, first, uint256(5), uint256(6))
        );
        authority.fund(ledger, bytes32("partial-crossing"), incompleteCrossing, 2);
        assertEq(ledger.recoveryLot(first).fundedNative, 4, "failed page partially funded head");
        assertEq(ledger.recoveryLot(second).fundedNative, 0, "failed page funded successor");

        IBridgeRecoveryLedger.FundingAllocation[] memory crossing = new IBridgeRecoveryLedger.FundingAllocation[](2);
        crossing[0] = IBridgeRecoveryLedger.FundingAllocation(first, 6);
        crossing[1] = IBridgeRecoveryLedger.FundingAllocation(second, 7);
        (applied, funded) = authority.fund(ledger, bytes32("cross"), crossing, 2);
        assertTrue(applied);
        assertEq(funded, 13);
        assertEq(ledger.recoveryLot(first).fundedNative, 10);
        assertEq(ledger.recoveryLot(second).fundedNative, 7);
        assertEq(ledger.outstandingLotHead(), second);
        assertEq(ledger.outstandingLotTail(), second);
        assertEq(ledger.recoveryDueNative() + ledger.recoveryBackingNative(), 30);
    }

    function test_LaterAllocationFailureRollsBackUnlinkAndLeavesRepaymentKeyReusable() public {
        (, uint256 first) = authority.debit(ledger, bytes32("rollback-first"), 10, false);
        (, uint256 second) = authority.debit(ledger, bytes32("rollback-second"), 20, false);
        IBridgeRecoveryLedger.FundingAllocation[] memory allocations = new IBridgeRecoveryLedger.FundingAllocation[](2);
        allocations[0] = IBridgeRecoveryLedger.FundingAllocation(first, 10);
        allocations[1] = IBridgeRecoveryLedger.FundingAllocation(second, 21);

        vm.expectRevert(
            abi.encodeWithSelector(
                IBridgeRecoveryLedger.LotFundingExceedsDebit.selector, second, uint256(21), uint256(20)
            )
        );
        authority.fund(ledger, bytes32("atomic-page"), allocations, 2);
        assertEq(ledger.recoveryLot(first).fundedNative, 0);
        assertEq(ledger.recoveryLot(second).fundedNative, 0);
        assertEq(ledger.recoveryDueNative(), 30);
        assertEq(ledger.recoveryBackingNative(), 0);
        assertEq(ledger.outstandingLotHead(), first);
        assertEq(ledger.outstandingLotTail(), second);
        (uint256 previous, uint256 next) = ledger.outstandingLotLinks(first);
        assertEq(previous, 0);
        assertEq(next, second);
        (previous, next) = ledger.outstandingLotLinks(second);
        assertEq(previous, first);
        assertEq(next, 0);

        allocations[1] = IBridgeRecoveryLedger.FundingAllocation(second, 5);
        (bool applied, uint256 funded) = authority.fund(ledger, bytes32("atomic-page"), allocations, 2);
        assertTrue(applied);
        assertEq(funded, 15);
        assertEq(ledger.recoveryLot(first).fundedNative, 10);
        assertEq(ledger.recoveryLot(second).fundedNative, 5);
    }

    function test_SourceFundingUnlinksMiddleTailAndHeadInConstantTimeOrder() public {
        (, uint256 first) = authority.debit(ledger, bytes32("source-first"), 10, false);
        (, uint256 middle) = authority.debit(ledger, bytes32("source-middle"), 20, false);
        (, uint256 tail) = authority.debit(ledger, bytes32("source-tail"), 30, false);

        (bool applied, uint256 funded) =
            authority.fundSource(ledger, bytes32("fund-middle"), bytes32("source-middle"), 20);
        assertTrue(applied);
        assertEq(funded, 20);
        assertEq(ledger.outstandingLotHead(), first);
        assertEq(ledger.outstandingLotTail(), tail);
        (uint256 previous, uint256 next) = ledger.outstandingLotLinks(first);
        assertEq(previous, 0);
        assertEq(next, tail);
        (previous, next) = ledger.outstandingLotLinks(tail);
        assertEq(previous, first);
        assertEq(next, 0);

        (applied, funded) = authority.fundSource(ledger, bytes32("fund-middle"), bytes32("source-middle"), 20);
        assertFalse(applied, "removed source repayment replay was not inert");
        assertEq(funded, 0);
        (previous, next) = ledger.outstandingLotLinks(middle);
        assertEq(previous, 0);
        assertEq(next, 0);

        authority.fundSource(ledger, bytes32("fund-tail"), bytes32("source-tail"), 30);
        assertEq(ledger.outstandingLotHead(), first);
        assertEq(ledger.outstandingLotTail(), first);
        authority.fundSource(ledger, bytes32("fund-first"), bytes32("source-first"), 10);
        assertEq(ledger.outstandingLotHead(), 0);
        assertEq(ledger.outstandingLotTail(), 0);
        assertEq(ledger.recoveryDueNative(), 0);
        assertEq(ledger.recoveryBackingNative(), 60);

        vm.expectRevert(
            abi.encodeWithSelector(
                IBridgeRecoveryLedger.LotFundingExceedsDebit.selector, first, uint256(11), uint256(0)
            )
        );
        authority.fundSource(ledger, bytes32("overfund-first"), bytes32("source-first"), 11);
        assertEq(ledger.recoveryBackingNative(), 60);

        (, uint256 appended) = authority.debit(ledger, bytes32("after-empty"), 4, false);
        assertEq(ledger.outstandingLotHead(), appended);
        assertEq(ledger.outstandingLotTail(), appended);
        authority.fundSource(ledger, bytes32("fund-after-empty"), bytes32("after-empty"), 4);
        assertEq(ledger.outstandingLotHead(), 0);
        assertEq(ledger.outstandingLotTail(), 0);
        assertEq(ledger.recoveryBackingNative(), 64);
    }

    function test_ReplayedFifoFactSurvivesQueueChangesAndDoesNotRefund() public {
        (, uint256 first) = authority.debit(ledger, bytes32("replay-first"), 5, false);
        (, uint256 second) = authority.debit(ledger, bytes32("replay-second"), 7, false);
        IBridgeRecoveryLedger.FundingAllocation[] memory original = _one(first, 5);
        (bool applied, uint256 funded) = authority.fund(ledger, bytes32("fifo-replay"), original, 1);
        assertTrue(applied);
        assertEq(funded, 5);
        assertEq(ledger.outstandingLotHead(), second);

        (applied, funded) = authority.fund(ledger, bytes32("fifo-replay"), original, 0);
        assertFalse(applied);
        assertEq(funded, 0);
        assertEq(ledger.recoveryLot(first).fundedNative, 5);
        assertEq(ledger.recoveryLot(second).fundedNative, 0);
        assertEq(ledger.recoveryBackingNative(), 5);
    }

    function test_SourceFundingRejectsZeroDebitAndCrossRouteKeyConflict() public {
        authority.debit(ledger, bytes32("zero-source"), 0, false);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.InvalidSourceKey.selector, bytes32("zero-source")));
        authority.fundSource(ledger, bytes32("zero-fund"), bytes32("zero-source"), 1);
        assertEq(ledger.recoveryBackingNative(), 0);

        (, uint256 lotId) = authority.debit(ledger, bytes32("route-source"), 8, false);
        authority.fund(ledger, bytes32("shared-key"), _one(lotId, 3), 1);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.RepaymentConflict.selector, bytes32("shared-key")));
        authority.fundSource(ledger, bytes32("shared-key"), bytes32("route-source"), 8);
        assertEq(ledger.recoveryLot(lotId).fundedNative, 3);
        assertEq(ledger.recoveryBackingNative(), 3);
    }

    function test_MixedFundingConservesAggregateAndKeepsSuccessorOutsideHistoricalLots() public {
        (, uint256 first) = authority.debit(ledger, bytes32("conserve-first"), 11, false);
        (, uint256 second) = authority.debit(ledger, bytes32("conserve-second"), 13, false);
        (, uint256 third) = authority.debit(ledger, bytes32("conserve-third"), 17, false);
        authority.fundSource(ledger, bytes32("source-second"), bytes32("conserve-second"), 5);
        authority.fund(ledger, bytes32("fifo-first"), _one(first, 7), 1);
        authority.fundSource(ledger, bytes32("source-third"), bytes32("conserve-third"), 17);
        authority.fund(ledger, bytes32("fifo-first-rest"), _one(first, 4), 1);
        authority.fund(ledger, bytes32("fifo-second-rest"), _one(second, 8), 1);

        uint256 lotTotal = ledger.recoveryLot(first).debitedNative + ledger.recoveryLot(second).debitedNative
            + ledger.recoveryLot(third).debitedNative;
        uint256 fundedTotal = ledger.recoveryLot(first).fundedNative + ledger.recoveryLot(second).fundedNative
            + ledger.recoveryLot(third).fundedNative;
        assertEq(fundedTotal, ledger.recoveryBackingNative());
        assertEq(lotTotal, ledger.recoveryDueNative() + ledger.recoveryBackingNative());

        _change(ledger, bytes32("conservation-successor"), SUCCESSOR, 25, 125);
        assertEq(ledger.currentOwnerShares(SUCCESSOR), 25);
        assertEq(ledger.ownerSharesAtLot(first, SUCCESSOR), 0);
        assertEq(ledger.ownerSharesAtLot(second, SUCCESSOR), 0);
        assertEq(ledger.ownerSharesAtLot(third, SUCCESSOR), 0);
        assertEq(ledger.recoveryDueNative() + ledger.recoveryBackingNative(), lotTotal);
    }

    function test_UnattributedFundingAdvancesPastManySourceCompletedHistoricalLots() public {
        uint256 first;
        for (uint256 i = 1; i <= 40; ++i) {
            bytes32 sourceKey = keccak256(abi.encode("stress-source", i));
            (, uint256 lotId) = authority.debit(ledger, sourceKey, 1, false);
            if (i == 1) {
                first = lotId;
            } else {
                authority.fundSource(ledger, keccak256(abi.encode("stress-funding", i)), sourceKey, 1);
            }
        }

        assertEq(ledger.lotCount(), 40);
        assertEq(ledger.outstandingLotHead(), first);
        assertEq(ledger.outstandingLotTail(), first);
        assertEq(ledger.recoveryDueNative(), 1);
        assertEq(ledger.recoveryBackingNative(), 39);

        authority.fund(ledger, bytes32("stress-oldest-fifo"), _one(first, 1), 1);
        assertEq(ledger.outstandingLotHead(), 0);
        assertEq(ledger.outstandingLotTail(), 0);
        assertEq(ledger.recoveryDueNative(), 0);
        assertEq(ledger.recoveryBackingNative(), 40);
    }

    function test_FundingReplayIsIdempotentAndConflictRejects() public {
        (, uint256 lotId) = authority.debit(ledger, bytes32("debit"), 20, false);
        IBridgeRecoveryLedger.FundingAllocation[] memory inputs = _one(lotId, 5);
        (bool applied,) = authority.fund(ledger, bytes32("repay"), inputs, 1);
        assertTrue(applied);

        uint256 funded;
        (applied, funded) = authority.fund(ledger, bytes32("repay"), inputs, 1);
        assertFalse(applied);
        assertEq(funded, 0);
        assertEq(ledger.recoveryBackingNative(), 5);

        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.RepaymentConflict.selector, bytes32("repay")));
        authority.fund(ledger, bytes32("repay"), _one(lotId, 6), 1);
    }

    function test_BoundedLotPagesAndInvalidIdsReject() public {
        (, uint256 lotId) = authority.debit(ledger, bytes32("debit"), 10, false);
        authority.fund(ledger, bytes32("repay"), _one(lotId, 5), 1);
        uint256[] memory ids = new uint256[](1);
        ids[0] = lotId;
        uint256[] memory targets = ledger.ownerFundedTargets(OWNER_A, ids, 1);
        assertEq(targets.length, 1);
        assertEq(targets[0], 3);

        uint256[] memory tooMany = new uint256[](33);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.InvalidLotCount.selector, 33, 32));
        ledger.ownerFundedTargets(OWNER_A, tooMany, 32);

        ids[0] = 2;
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.InvalidLotId.selector, 2));
        ledger.ownerFundedTargets(OWNER_A, ids, 1);
    }

    function test_UnauthorizedMutationsReject() public {
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.NotAuthorized.selector, address(this)));
        ledger.recordBridgeOwnershipChange(bytes32("no"), OWNER_A, 61, 101);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.NotAuthorized.selector, address(this)));
        ledger.recordBridgeDebit(bytes32("no"), 1, false);
        vm.expectRevert(abi.encodeWithSelector(IBridgeRecoveryLedger.NotAuthorized.selector, address(this)));
        ledger.recordBridgeRecoveryFunding(bytes32("no"), _one(1, 1), 1);
    }

    function test_LargeFundedTargetUsesFullPrecision() public {
        BridgeRecoveryLedger target = factory.deploy(address(new BridgeRecoveryVault()), address(authority));
        uint256 a = type(uint256).max / 3;
        uint256 b = type(uint256).max / 3;
        uint256 total = a + b;
        _change(target, bytes32("a"), OWNER_A, a, a);
        _change(target, bytes32("b"), OWNER_B, b, total);
        uint256 amount = type(uint256).max / 2;
        (, uint256 lotId) = authority.debit(target, bytes32("large"), amount, false);
        authority.fund(target, bytes32("large-fund"), _one(lotId, amount), 1);
        assertEq(target.ownerFundedTarget(lotId, OWNER_A), Math.mulDiv(amount, a, total));
    }

    function testFuzz_FragmentedFundingMatchesCumulativeFormula(
        uint96 rawA,
        uint96 rawB,
        uint96 rawDebit,
        uint96 rawFirst
    ) public {
        uint256 sharesA = bound(uint256(rawA), 1, type(uint96).max);
        uint256 sharesB = bound(uint256(rawB), 1, type(uint96).max);
        uint256 debit = bound(uint256(rawDebit), 1, type(uint96).max);
        uint256 first = bound(uint256(rawFirst), 0, debit);
        BridgeRecoveryLedger target = factory.deploy(address(new BridgeRecoveryVault()), address(authority));
        _change(target, bytes32("fuzz-a"), OWNER_A, sharesA, sharesA);
        _change(target, bytes32("fuzz-b"), OWNER_B, sharesB, sharesA + sharesB);
        (, uint256 lotId) = authority.debit(target, bytes32("fuzz-debit"), debit, false);
        if (first != 0) authority.fund(target, bytes32("fuzz-first"), _one(lotId, first), 1);
        if (first != debit) authority.fund(target, bytes32("fuzz-rest"), _one(lotId, debit - first), 1);

        assertEq(target.recoveryLot(lotId).fundedNative, debit);
        assertEq(target.ownerFundedTarget(lotId, OWNER_A), Math.mulDiv(debit, sharesA, sharesA + sharesB));
        assertEq(target.ownerFundedTarget(lotId, OWNER_B), Math.mulDiv(debit, sharesB, sharesA + sharesB));
    }

    function _change(BridgeRecoveryLedger target, bytes32 key, address owner, uint256 ownerShares, uint256 totalShares)
        internal
    {
        authority.change(target, key, owner, ownerShares, totalShares);
    }

    function _one(uint256 lotId, uint256 amount)
        internal
        pure
        returns (IBridgeRecoveryLedger.FundingAllocation[] memory inputs)
    {
        inputs = new IBridgeRecoveryLedger.FundingAllocation[](1);
        inputs[0] = IBridgeRecoveryLedger.FundingAllocation(lotId, amount);
    }
}
