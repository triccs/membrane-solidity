// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IBridgeRecoveryLedger
/// @notice No-custody facts and notice clocks for historical lender-bridge recovery.
/// @dev Source-authenticated funds serve their linked loss lot; unattributed
///      funds serve outstanding lots oldest first. Custody excess, atom residue,
///      and payout policy remain outside this interface. Notices track time only.
interface IBridgeRecoveryLedger {
    enum NoticeClockState {
        None,
        CoolingDown,
        Open,
        Expired
    }

    /// @dev Open means the clock is inside its window, never that payout is eligible.
    struct RecoveryNotice {
        uint64 requestedAt;
        uint64 readyAt;
        uint64 expiresAt;
        uint256 historicalCapNative;
        NoticeClockState clockState;
    }

    event RecoveryNoticeRequested(
        uint256 indexed lotId,
        address indexed owner,
        uint256 historicalCapNative,
        uint64 requestedAt,
        uint64 readyAt,
        uint64 expiresAt
    );
    error NoHistoricalRecoveryEntitlement(uint256 lotId, address owner);

    /// @notice Start or renew your lot-specific notice, including before funding.
    /// @dev An active notice cannot be reset. Expired notices require a fresh cooldown.
    ///      No asset reservation, claim debit or payout occurs.
    function requestRecoveryNotice(uint256 lotId) external returns (uint64 readyAt, uint64 expiresAt);

    /// @notice Clock-only status; never a statement of physical payout eligibility.
    function recoveryNotice(uint256 lotId, address owner) external view returns (RecoveryNotice memory);

    struct OwnerCheckpoint {
        uint256 checkpointId;
        uint256 shares;
    }

    struct RecoveryLot {
        bytes32 sourceKey;
        uint256 ownershipEpoch;
        uint256 ownershipCheckpointId;
        uint256 totalSharesAtCheckpoint;
        uint256 debitedNative;
        uint256 fundedNative;
    }

    struct FundingAllocation {
        uint256 lotId;
        uint256 amountNative;
    }

    event Initialized(address indexed factory, address indexed vault, address indexed authorized);
    event OwnershipChanged(
        bytes32 indexed mutationKey,
        uint256 indexed ownershipEpoch,
        address indexed owner,
        uint256 checkpointId,
        uint256 previousOwnerShares,
        uint256 nextOwnerShares,
        uint256 previousTotalShares,
        uint256 nextTotalShares
    );
    event OwnershipEpochClosed(uint256 indexed ownershipEpoch, uint256 indexed closingCheckpointId);
    event RecoveryLotRecorded(
        uint256 indexed lotId,
        bytes32 indexed sourceKey,
        uint256 indexed ownershipEpoch,
        uint256 ownershipCheckpointId,
        uint256 totalSharesAtCheckpoint,
        uint256 debitedNative,
        bool closesOwnershipEpoch
    );
    event ZeroDebitRecorded(bytes32 indexed sourceKey);
    event RecoveryFundingRecorded(
        bytes32 indexed repaymentKey, uint256 fundedNative, uint256 remainingRecoveryDue, uint256 recoveryBacking
    );
    event SourceRecoveryFundingRecorded(
        bytes32 indexed repaymentKey, bytes32 indexed sourceKey, uint256 indexed lotId, uint256 fundedNative
    );

    error AlreadyInitialized();
    error DirectImplementationCall();
    error UnauthorizedFactory();
    error ZeroAddress();
    error NotContract(address account);
    error NotAuthorized(address caller);
    error InvalidIdentity();
    error InvalidAmount();
    error InvalidMaxLots(uint256 maxLots);
    error InvalidLotCount(uint256 count, uint256 maxLots);
    error InvalidLotId(uint256 lotId);
    error OwnershipMutationConflict(bytes32 mutationKey);
    error DebitSourceConflict(bytes32 sourceKey);
    error RepaymentConflict(bytes32 repaymentKey);
    error InvalidOwnershipDelta(
        uint256 previousOwnerShares, uint256 nextOwnerShares, uint256 previousTotalShares, uint256 nextTotalShares
    );
    error MissingOwnership();
    error ZeroDebitCannotCloseEpoch();
    error LotFundingExceedsDebit(uint256 lotId, uint256 requested, uint256 remaining);
    error FundingExceedsRecoveryDue(uint256 requested, uint256 recoveryDue);
    error InvalidSourceKey(bytes32 sourceKey);
    error FundingOutOfOrder(uint256 requestedLotId, uint256 expectedHead);
    error IncompleteHeadFunding(uint256 lotId, uint256 requested, uint256 remaining);

    function MAX_LOTS_PER_CALL() external view returns (uint256);
    function implementationSelf() external view returns (address);
    function factory() external view returns (address);
    function vault() external view returns (address);
    function authorized() external view returns (address);
    function initialized() external view returns (bool);

    function ownershipEpoch() external view returns (uint256);
    function ownershipCheckpointCount() external view returns (uint256);
    function currentTotalShares() external view returns (uint256);
    function lotCount() external view returns (uint256);
    function recoveryDueNative() external view returns (uint256);
    function recoveryBackingNative() external view returns (uint256);
    function outstandingLotHead() external view returns (uint256);
    function outstandingLotTail() external view returns (uint256);

    error InvalidHistoricalOwnerIndex(uint256 index, uint256 count);

    /// @notice Number of unique owners ever recorded with positive shares.
    /// @dev Automatic historical index, not admission or payout eligibility.
    function historicalOwnerCount() external view returns (uint256);

    /// @notice Owner at a zero-based position in the append-only historical index.
    function historicalOwnerAt(uint256 index) external view returns (address);

    /// @notice Immutable historical-index prefix length captured by a positive loss lot.
    /// @dev Entries may have zero weight in this lot. Consumers must bound their
    ///      own pages and obtain weights through ownerSharesAtLot. Complete only
    ///      for ledgers recording this index from initialization; no migration.
    function lotHistoricalOwnerCount(uint256 lotId) external view returns (uint256);

    function initialize(address vault_, address authorized_) external;

    function recordBridgeOwnershipChange(
        bytes32 mutationKey,
        address owner,
        uint256 nextOwnerShares,
        uint256 nextTotalShares
    ) external returns (bool applied, uint256 checkpointId);

    function recordBridgeDebit(bytes32 sourceKey, uint256 debitedNative, bool closesOwnershipEpoch)
        external
        returns (bool applied, uint256 lotId);

    /// @notice Record unattributed funds against the oldest outstanding loss lots.
    /// @dev Every allocation must name the current head. Every nonfinal entry
    ///      must fund that head completely before proceeding to the next lot.
    ///      maxLots bounds fresh calls but is not part of the repayment facts.
    function recordBridgeRecoveryFunding(
        bytes32 repaymentKey,
        FundingAllocation[] calldata allocations,
        uint256 maxLots
    ) external returns (bool applied, uint256 fundedNative);

    /// @notice Record already-authenticated source proceeds against only their linked lot.
    /// @dev The authorized caller must authenticate custody and source provenance.
    ///      Source and unattributed funding share the repayment-key namespace;
    ///      exact replays are inert even when the outstanding queue has changed.
    function recordSourceBridgeRecoveryFunding(bytes32 repaymentKey, bytes32 sourceKey, uint256 amountNative)
        external
        returns (bool applied, uint256 fundedNative);

    function recoveryLot(uint256 lotId) external view returns (RecoveryLot memory);
    /// @notice Outstanding queue neighbors. Both a sole outstanding lot and a
    ///         fully funded known lot return (0, 0); inspect lot funding to distinguish.
    function outstandingLotLinks(uint256 lotId) external view returns (uint256 previousLotId, uint256 nextLotId);
    function lotIdForSource(bytes32 sourceKey) external view returns (uint256);
    function debitSourceUsed(bytes32 sourceKey) external view returns (bool);
    function currentOwnerShares(address owner) external view returns (uint256);
    function ownerSharesAtLot(uint256 lotId, address owner) external view returns (uint256);
    function ownerFundedTarget(uint256 lotId, address owner) external view returns (uint256);
    function ownerFundedTargets(address owner, uint256[] calldata lotIds, uint256 maxLots)
        external
        view
        returns (uint256[] memory targets);
}
