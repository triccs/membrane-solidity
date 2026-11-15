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
