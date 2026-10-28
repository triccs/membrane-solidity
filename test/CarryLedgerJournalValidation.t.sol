// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ICuratorCarryLedger} from "../contracts/interfaces/ICuratorCarryLedger.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {CarryCloneFactoryHarness, CarryDecimalToken} from "./CuratorCarryLedger.t.sol";

/// @notice Authorized vault-fact rejection must preserve the complete existing journal.
/// @dev Uses the real clone and public journal entrypoints, without injected storage.
contract CarryLedgerJournalValidationTest is Test {
    address internal constant VENUE = address(0xBEE1);
    address internal constant OTHER_VENUE = address(0xBEE2);
    address internal constant ALICE = address(0xA11CE);
    CuratorCarryLedger internal ledger;

    function setUp() public {
        vm.warp(100);
        CuratorCarryLedger implementation = new CuratorCarryLedger();
        CarryCloneFactoryHarness factory = new CarryCloneFactoryHarness(address(implementation));
        CarryDecimalToken asset = new CarryDecimalToken(18);
        ledger = CuratorCarryLedger(factory.deploy(address(this), address(asset), address(this), bytes32("journal")));
        assertEq(ledger.vault(), address(this));
        assertEq(ledger.registry(), address(this));
        assertEq(ledger.assetDecimals(), 18);
        assertEq(address(ledger).code.length, 45);

        // Modern withdrawals populate batch/raw-lot history, not the legacy receipt journal.
        ledger.recordShareChange(ALICE, 0, 100, 0, 100);
        ledger.recordVenueSupply(VENUE, 100, 0, 100, 100);
        vm.warp(110);
        (ICuratorCarryLedger.ReceiptPartition memory part, uint256 retired) =
            ledger.recordVenueWithdrawal(VENUE, 22, 100, 20, 100);
        assertEq(retired, 20);
        assertEq(part.principalRecovery, 20);
        assertEq(part.realizedYield, 2);
        assertEq(part.realizedLoss, 0);
        _assertVenue(VENUE, 80, 0, 80);
        assertEq(ledger.receiptCount(), 0, "modern withdrawal appended legacy receipt");
        assertEq(ledger.withdrawalBatchCount(), 1);
        assertEq(ledger.rawObservationLotCount(), 1);
        ICuratorCarryLedger.RawObservationLot memory observed = ledger.rawObservationLotAt(0);
        assertEq(observed.venue, VENUE);
        assertEq(observed.amountNative, 2);
        assertEq(observed.withdrawalBatchId, 0);
        assertEq(ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT), 2);

        // Explicitly seed the independent legacy journal through its authenticated public hook.
        uint256 rewardId = ledger.recordConvertedReward(OTHER_VENUE, 3, 100, 110);
        assertEq(rewardId, 0);
        ICuratorCarryLedger.Receipt memory reward = ICuratorCarryLedger.Receipt({
            venue: OTHER_VENUE,
            source: ICuratorCarryLedger.ReceiptSource.CONVERTED_REWARD,
            earnedFrom: 100,
            earnedTo: 110,
            claimUnitsBefore: 0,
            claimUnitsBurned: 0,
            principalRecovery: 0,
            realizedYield: 3,
            realizedLoss: 0,
            roundingUnclassified: 0,
            globalShareSeconds: 1000,
            venueBasisSeconds: 0
        });
        assertTrue(ledger.verifyReceipt(0, reward), "converted reward preimage differs");
        assertEq(ledger.receiptCount(), 1);
        assertEq(ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.CONVERTED_REWARD), 3);
        assertEq(ledger.withdrawalBatchCount(), 1, "legacy reward appended withdrawal batch");
        assertEq(ledger.rawObservationLotCount(), 1, "legacy reward appended raw yield lot");
        vm.warp(120);
    }

    function test_ZeroVenueSupplyRejectsWithoutJournalMutation() public {
        bytes32 beforeState = _journalState();
        vm.expectRevert(CuratorCarryLedger.ZeroAddress.selector);
        ledger.recordVenueSupply(address(0), 7, 0, 3, 7);
        assertEq(_journalState(), beforeState, "zero venue changed journal");

        ledger.recordVenueSupply(OTHER_VENUE, 7, 0, 3, 7);
        _assertVenue(OTHER_VENUE, 3, 0, 7);
        assertEq(ledger.receiptCount(), 1, "successful supply invented receipt");
    }

    function test_FailedMintRejectsChangedBasisAndRetainsPriorJournal() public {
        bytes32 beforeState = _journalState();
        // Ten newly observed donated units and elapsed checkpoint writes must roll back.
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidBasis.selector, VENUE, 80, 81));
        ledger.recordVenueSupply(VENUE, 7, 90, 0, 81);
        assertEq(_journalState(), beforeState, "failed mint rejection changed journal");

        ledger.recordVenueSupply(VENUE, 7, 90, 0, 80);
        _assertVenue(VENUE, 80, 10, 80);
        assertEq(ledger.receiptCount(), 2);
        assertEq(ledger.withdrawalBatchCount(), 1);
        assertEq(ledger.rawObservationLotCount(), 1);
        ICuratorCarryLedger.Receipt memory loss = ICuratorCarryLedger.Receipt({
            venue: VENUE,
            source: ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT,
            earnedFrom: 120,
            earnedTo: 120,
            claimUnitsBefore: 0,
            claimUnitsBurned: 0,
            principalRecovery: 0,
            realizedYield: 0,
            realizedLoss: 7,
            roundingUnclassified: 0,
            globalShareSeconds: 0,
            venueBasisSeconds: 0
        });
        assertTrue(ledger.verifyReceipt(1, loss), "failed-mint loss fact missing");
    }

    function test_SuccessfulMintRejectsIncorrectBasisIncreaseAtomically() public {
        bytes32 beforeState = _journalState();
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidBasis.selector, VENUE, 87, 86));
        ledger.recordVenueSupply(VENUE, 7, 90, 3, 86);
        assertEq(_journalState(), beforeState, "mint rejection retained donation or authentic units");

        ledger.recordVenueSupply(VENUE, 7, 90, 3, 87);
        _assertVenue(VENUE, 83, 10, 87);
        assertEq(ledger.receiptCount(), 1);
        assertEq(ledger.withdrawalBatchCount(), 1);
        assertEq(ledger.rawObservationLotCount(), 1);
    }

    function test_FirstMintBasisRejectionRollsBackNewVenueBaselines() public {
        bytes32 beforeState = _journalState();
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidBasis.selector, OTHER_VENUE, 7, 6));
        ledger.recordVenueSupply(OTHER_VENUE, 7, 5, 3, 6);
        assertEq(_journalState(), beforeState, "new venue checkpoint or earning baseline persisted");

        ledger.recordVenueSupply(OTHER_VENUE, 7, 5, 3, 7);
        _assertVenue(OTHER_VENUE, 3, 5, 7);
        CuratorCarryLedger.VenueFacts memory facts = _facts(OTHER_VENUE);
        assertEq(facts.earningFrom, 120);
        assertEq(facts.lastCheckpointAt, 120);
        assertEq(ledger.receiptCount(), 1);
    }

    function test_PhysicalClaimsBelowTrackedRejectBothFactEntrypoints() public {
        bytes32 beforeState = _journalState();
        bytes memory expected = abi.encodeWithSelector(CuratorCarryLedger.InvalidClaimUnits.selector, VENUE, 80, 79);
        vm.expectRevert(expected);
        ledger.recordVenueSupply(VENUE, 0, 79, 0, 80);
        assertEq(_journalState(), beforeState, "supply accepted missing physical backing");
        vm.expectRevert(expected);
        ledger.recordVenueWithdrawal(VENUE, 1, 79, 1, 80);
        assertEq(_journalState(), beforeState, "withdrawal accepted missing physical backing");

        (ICuratorCarryLedger.ReceiptPartition memory part, uint256 retired) =
            ledger.recordVenueWithdrawal(VENUE, 1, 80, 1, 80);
        assertEq(retired, 1);
        assertEq(part.principalRecovery, 1);
        assertEq(part.realizedYield, 0);
        assertEq(part.realizedLoss, 0);
        _assertVenue(VENUE, 79, 0, 79);
        assertEq(ledger.withdrawalBatchCount(), 2);
    }

    function test_OverburnPhysicalClaimsRejectsAndValidFullBurnCloses() public {
        bytes32 beforeState = _journalState();
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidClaimUnits.selector, VENUE, 90, 91));
        ledger.recordVenueWithdrawal(VENUE, 90, 90, 91, 80);
        assertEq(_journalState(), beforeState, "overburn retained donation sync or journal changes");

        (ICuratorCarryLedger.ReceiptPartition memory part, uint256 retired) =
            ledger.recordVenueWithdrawal(VENUE, 90, 90, 90, 80);
        assertEq(retired, 80);
        assertEq(part.principalRecovery, 80);
        assertEq(part.realizedYield, 0, "donated proceeds became authentic yield");
        assertEq(part.realizedLoss, 0);
        _assertVenue(VENUE, 0, 0, 0);
        assertEq(ledger.receiptCount(), 1, "modern full withdrawal appended legacy receipt");
        assertEq(ledger.withdrawalBatchCount(), 2);
        assertEq(ledger.rawObservationLotCount(), 1, "donated proceeds created yield lot");
        assertEq(ledger.rawObservationLotAt(0).amountNative, 2, "existing raw yield changed");
        assertEq(ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT), 2);
        assertEq(ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.CONVERTED_REWARD), 3);
    }

    function _facts(address venue) internal view returns (CuratorCarryLedger.VenueFacts memory facts) {
        (bool ok, bytes memory encoded) =
            address(ledger).staticcall(abi.encodeWithSignature("venueFacts(address)", venue));
        require(ok, "public venue facts getter failed");
        facts = abi.decode(encoded, (CuratorCarryLedger.VenueFacts));
    }

    function _assertVenue(address venue, uint256 authentic, uint256 donated, uint256 basis) internal view {
        CuratorCarryLedger.VenueFacts memory facts = _facts(venue);
        assertEq(facts.authenticClaimUnits, authentic);
        assertEq(facts.donatedClaimUnits, donated);
        assertEq(facts.remainingBasis, basis);
    }

    function _journalState() internal view returns (bytes32 state) {
        uint256 receipts = ledger.receiptCount();
        uint256 batches = ledger.withdrawalBatchCount();
        uint256 lots = ledger.rawObservationLotCount();
        state = keccak256(
            abi.encode(
                _facts(VENUE),
                _facts(OTHER_VENUE),
                _facts(address(0)),
                receipts,
                batches,
                lots,
                ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.AUTHENTICATED_VENUE_RECEIPT),
                ledger.eligibleYieldBySource(ICuratorCarryLedger.ReceiptSource.CONVERTED_REWARD)
            )
        );
        // Include existing commitments and the next, still-unused identity in each journal.
        for (uint256 i; i <= receipts; ++i) {
            state = keccak256(abi.encode(state, ledger.receiptHash(i)));
        }
        for (uint256 i; i <= batches; ++i) {
            state = keccak256(abi.encode(state, ledger.withdrawalBatchHash(i)));
        }
        for (uint256 i; i < lots; ++i) {
            state = keccak256(abi.encode(state, ledger.rawObservationLotAt(i)));
        }
    }
}
