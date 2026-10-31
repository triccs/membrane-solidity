// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IBridgeRecoveryLedger} from "./IBridgeRecoveryLedger.sol";

/// @notice Custody-free historical funding allocation facts, never withdrawable claims.
interface IBridgeFundingReconciler {
    struct Job {
        uint256 lotId;
        IBridgeRecoveryLedger.RecoveryLot snapshot;
        uint256 historicalOwnerPrefix;
        uint256 fundedFrom;
        uint256 reserveFrom;
        uint256 cursor;
        uint256 weightSum;
        uint256 stagedCreditSum;
        bool isSealed;
    }

    error InvalidLedgerBinding();
    error BindingChanged();
    error UnknownJob(uint256 jobId);
    error JobAlreadySealed(uint256 jobId);
    error ActiveJobExists(uint256 lotId, uint256 jobId);
    error NoNewFunding(uint256 lotId, uint256 funded, uint256 previouslySealed);
    error InvalidSnapshot(uint256 lotId);
    error SnapshotChanged(uint256 lotId);
    error FundingRetreat(uint256 lotId, uint256 observed, uint256 required);
    error InvalidPage(uint256 count, uint256 remaining);
    error UnexpectedCursor(uint256 provided, uint256 required);
    error InvalidHistoricalOwner(uint256 index);
    error DuplicateHistoricalOwner(uint256 jobId, address owner);
    error WeightExceedsDenominator(address owner, uint256 weight, uint256 denominator);
    error WeightSumExceedsDenominator(uint256 jobId);
    error CreditSumExceedsAvailable(uint256 jobId);
    error IncompleteJob(uint256 jobId);
    error JobNotSealed(uint256 jobId);
    error OwnerNotProcessed(uint256 jobId, address owner);

    event ReconciliationStarted(
        uint256 indexed jobId,
        uint256 indexed lotId,
        uint256 fundedFrom,
        uint256 fundedTo,
        uint256 reserveFrom,
        uint256 historicalOwnerPrefix
    );
    /// @dev This event describes staging only; allocation facts require a sealed job.
    event ReconciliationPageStaged(
        uint256 indexed jobId,
        uint256 previousCursor,
        uint256 nextCursor,
        uint256 stagedWeightSum,
        uint256 stagedCreditSum
    );
    event ReconciliationSealed(
        uint256 indexed jobId, uint256 indexed lotId, uint256 fundedTo, uint256 allocatedDelta, uint256 reservedNative
    );

    function MAX_OWNERS_PER_CALL() external view returns (uint256);
    function ledger() external view returns (IBridgeRecoveryLedger);
    function ledgerFactory() external view returns (address);
    function vault() external view returns (address);
    function authorizedRecorder() external view returns (address);
    function jobCount() external view returns (uint256);
    function activeJob(uint256 lotId) external view returns (uint256);

    /// @notice Snapshot the latest actual ledger funding for a lot, with no caller-selected amount.
    function start(uint256 lotId) external returns (uint256 jobId);

    /// @notice Stage the next 1..32 consecutive canonical historical owners.
    /// @dev expectedCursor rejects stale/replayed page requests; no caller owner list is accepted.
    function process(uint256 jobId, uint256 expectedCursor, uint256 count) external returns (uint256 nextCursor);

    /// @notice Commit only after every prefix owner and the full share denominator reconcile.
    function seal(uint256 jobId) external returns (uint256 reservedNative);

    /// @notice Per-lot funding reconciled through sealed jobs and its unallocated atom residue.
    /// @dev Residue is a no-custody source fact, never spendable cash or current-owner inventory.
    function lotState(uint256 lotId) external view returns (uint256 sealedFundedNative, uint256 reservedNative);

    /// @notice Job snapshots and staging progress; these values never authorize a payout.
    function jobProgress(uint256 jobId) external view returns (Job memory);

    /// @notice Approved historical funding-allocation delta for one sealed job.
    /// @dev Reverts for any unsealed job or owner not processed in that job, including zero address.
    ///      A processed zero-weight/zero-credit owner returns zero. No transfer or claim is created.
    function ownerAllocation(uint256 jobId, address owner) external view returns (uint256 creditNative);
}
