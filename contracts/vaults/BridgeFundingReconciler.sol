// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IBridgeRecoveryLedger} from "../interfaces/IBridgeRecoveryLedger.sol";
import {IBridgeFundingReconciler} from "../interfaces/IBridgeFundingReconciler.sol";

/// @notice Paged source-funding facts; no physical asset accounting or transfer functions.
/// @dev Deployment must independently authenticate the canonical ledger, factory,
///      vault and authorized recorder/kernel. Code-bearing self-reported identities
///      pin this standalone draft's binding; they do not authenticate protocol provenance.
///      Requires the production ledger's append-only owner index from initialization.
contract BridgeFundingReconciler is IBridgeFundingReconciler {
    uint256 public constant override MAX_OWNERS_PER_CALL = 32;

    IBridgeRecoveryLedger public immutable override ledger;
    address public immutable override ledgerFactory;
    address public immutable override vault;
    address public immutable override authorizedRecorder;

    uint256 public override jobCount;
    mapping(uint256 lotId => uint256 jobId) public override activeJob;
    mapping(uint256 lotId => uint256 fundedNative) private _sealedFunding;
    mapping(uint256 lotId => uint256 reservedNative) private _reserves;
    mapping(uint256 jobId => Job) private _jobs;
    mapping(uint256 jobId => mapping(address owner => bool)) private _processed;
    mapping(uint256 jobId => mapping(address owner => uint256 creditNative)) private _stagedCredits;

    constructor(address ledger_) {
        if (ledger_ == address(0) || ledger_.code.length == 0) revert InvalidLedgerBinding();
        IBridgeRecoveryLedger bound = IBridgeRecoveryLedger(ledger_);
        if (!bound.initialized()) revert InvalidLedgerBinding();
        address factory_ = bound.factory();
        address vault_ = bound.vault();
        address recorder_ = bound.authorized();
        if (
            factory_ == address(0) || factory_.code.length == 0 || vault_ == address(0) || vault_.code.length == 0
                || recorder_ == address(0) || recorder_.code.length == 0
        ) revert InvalidLedgerBinding();
        ledger = bound;
        ledgerFactory = factory_;
        vault = vault_;
        authorizedRecorder = recorder_;
    }

    function start(uint256 lotId) external override returns (uint256 jobId) {
        _validateBinding();
        uint256 active = activeJob[lotId];
        if (active != 0) revert ActiveJobExists(lotId, active);
        IBridgeRecoveryLedger.RecoveryLot memory snapshot = ledger.recoveryLot(lotId);
        uint256 prefix = ledger.lotHistoricalOwnerCount(lotId);
        uint256 from = _sealedFunding[lotId];
        uint256 reserve = _reserves[lotId];
        if (
            snapshot.sourceKey == bytes32(0) || snapshot.ownershipEpoch == 0 || snapshot.ownershipCheckpointId == 0
                || snapshot.totalSharesAtCheckpoint == 0 || snapshot.debitedNative == 0
                || snapshot.fundedNative > snapshot.debitedNative || prefix == 0
                || prefix > ledger.historicalOwnerCount() || reserve > from
        ) revert InvalidSnapshot(lotId);
        if (snapshot.fundedNative < from) revert FundingRetreat(lotId, snapshot.fundedNative, from);
        if (snapshot.fundedNative == from) revert NoNewFunding(lotId, snapshot.fundedNative, from);

        jobId = jobCount + 1;
        jobCount = jobId;
        _jobs[jobId] = Job({
            lotId: lotId,
            snapshot: snapshot,
            historicalOwnerPrefix: prefix,
            fundedFrom: from,
            reserveFrom: reserve,
            cursor: 0,
            weightSum: 0,
            stagedCreditSum: 0,
            isSealed: false
        });
        activeJob[lotId] = jobId;
        emit ReconciliationStarted(jobId, lotId, from, snapshot.fundedNative, reserve, prefix);
    }

    function process(uint256 jobId, uint256 expectedCursor, uint256 count)
        external
        override
        returns (uint256 nextCursor)
    {
        Job storage job = _openJob(jobId);
        _validateSnapshot(jobId, job);
        uint256 cursor = job.cursor;
        if (expectedCursor != cursor) revert UnexpectedCursor(expectedCursor, cursor);
        uint256 remaining = job.historicalOwnerPrefix - cursor;
        if (count == 0 || count > MAX_OWNERS_PER_CALL || count > remaining) revert InvalidPage(count, remaining);
        nextCursor = cursor + count;
        uint256 denominator = job.snapshot.totalSharesAtCheckpoint;
        // reserveFrom <= fundedFrom implies this sum cannot exceed snapshot funding.
        uint256 available = job.reserveFrom + (job.snapshot.fundedNative - job.fundedFrom);
        uint256 weightSum = job.weightSum;
        uint256 creditSum = job.stagedCreditSum;
        for (uint256 i = cursor; i < nextCursor; ++i) {
            address owner = ledger.historicalOwnerAt(i);
            if (owner == address(0)) revert InvalidHistoricalOwner(i);
            if (_processed[jobId][owner]) revert DuplicateHistoricalOwner(jobId, owner);
            uint256 weight = ledger.ownerSharesAtLot(job.lotId, owner);
            if (weight > denominator) revert WeightExceedsDenominator(owner, weight, denominator);
            if (weight > denominator - weightSum) revert WeightSumExceedsDenominator(jobId);
            uint256 credit = Math.mulDiv(job.snapshot.fundedNative, weight, denominator)
                - Math.mulDiv(job.fundedFrom, weight, denominator);
            if (credit > available - creditSum) revert CreditSumExceedsAvailable(jobId);
            _processed[jobId][owner] = true;
            _stagedCredits[jobId][owner] = credit;
            weightSum += weight;
            creditSum += credit;
        }
        job.cursor = nextCursor;
        job.weightSum = weightSum;
        job.stagedCreditSum = creditSum;
        emit ReconciliationPageStaged(jobId, cursor, nextCursor, weightSum, creditSum);
    }

    function seal(uint256 jobId) external override returns (uint256 reservedNative) {
        Job storage job = _openJob(jobId);
        _validateSnapshot(jobId, job);
        if (job.cursor != job.historicalOwnerPrefix || job.weightSum != job.snapshot.totalSharesAtCheckpoint) {
            revert IncompleteJob(jobId);
        }
        uint256 available = job.reserveFrom + (job.snapshot.fundedNative - job.fundedFrom);
        if (job.stagedCreditSum > available) revert CreditSumExceedsAvailable(jobId);
        reservedNative = available - job.stagedCreditSum;
        _sealedFunding[job.lotId] = job.snapshot.fundedNative;
        _reserves[job.lotId] = reservedNative;
        activeJob[job.lotId] = 0;
        job.isSealed = true;
        emit ReconciliationSealed(jobId, job.lotId, job.snapshot.fundedNative, job.stagedCreditSum, reservedNative);
    }

    function lotState(uint256 lotId)
        external
        view
        override
        returns (uint256 sealedFundedNative, uint256 reservedNative)
    {
        ledger.recoveryLot(lotId);
        return (_sealedFunding[lotId], _reserves[lotId]);
    }

    function jobProgress(uint256 jobId) external view override returns (Job memory) {
        return _job(jobId);
    }

    function ownerAllocation(uint256 jobId, address owner) external view override returns (uint256 creditNative) {
        Job storage job = _job(jobId);
        if (!job.isSealed) revert JobNotSealed(jobId);
        if (!_processed[jobId][owner]) revert OwnerNotProcessed(jobId, owner);
        return _stagedCredits[jobId][owner];
    }

    function _validateBinding() private view {
        if (
            address(ledger).code.length == 0 || ledgerFactory.code.length == 0 || vault.code.length == 0
                || authorizedRecorder.code.length == 0 || !ledger.initialized() || ledger.factory() != ledgerFactory
                || ledger.vault() != vault || ledger.authorized() != authorizedRecorder
        ) revert BindingChanged();
    }

    function _validateSnapshot(uint256 jobId, Job storage job) private view {
        _validateBinding();
        uint256 lotId = job.lotId;
        IBridgeRecoveryLedger.RecoveryLot memory current = ledger.recoveryLot(lotId);
        IBridgeRecoveryLedger.RecoveryLot storage snapshot = job.snapshot;
        if (
            current.sourceKey != snapshot.sourceKey || current.ownershipEpoch != snapshot.ownershipEpoch
                || current.ownershipCheckpointId != snapshot.ownershipCheckpointId
                || current.totalSharesAtCheckpoint != snapshot.totalSharesAtCheckpoint
                || current.debitedNative != snapshot.debitedNative
                || ledger.lotHistoricalOwnerCount(lotId) != job.historicalOwnerPrefix
                || ledger.historicalOwnerCount() < job.historicalOwnerPrefix || _sealedFunding[lotId] != job.fundedFrom
                || _reserves[lotId] != job.reserveFrom || activeJob[lotId] != jobId || job.reserveFrom > job.fundedFrom
        ) revert SnapshotChanged(lotId);
        if (current.fundedNative < snapshot.fundedNative) {
            revert FundingRetreat(lotId, current.fundedNative, snapshot.fundedNative);
        }
        if (current.fundedNative > current.debitedNative) revert InvalidSnapshot(lotId);
    }

    function _job(uint256 jobId) private view returns (Job storage job) {
        if (jobId == 0 || jobId > jobCount) revert UnknownJob(jobId);
        return _jobs[jobId];
    }

    function _openJob(uint256 jobId) private view returns (Job storage job) {
        job = _job(jobId);
        if (job.isSealed) revert JobAlreadySealed(jobId);
    }
}
