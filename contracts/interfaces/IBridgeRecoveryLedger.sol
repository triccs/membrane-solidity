// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IBridgeRecoveryLedger
/// @notice Dormant no-custody facts for historical lender-bridge recovery.
/// @dev Allocation order, custody excess, atom residue, cooldown, and payout
///      policy are deliberately outside this interface.
interface IBridgeRecoveryLedger {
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

    /// @notice Record already-authenticated allocations to named recovery lots.
    /// @dev The caller supplies allocations; this ledger does not choose their
    ///      order or decide how a physical contribution handles any excess.
    function recordBridgeRecoveryFunding(
        bytes32 repaymentKey,
        FundingAllocation[] calldata allocations,
        uint256 maxLots
    ) external returns (bool applied, uint256 fundedNative);

    function recoveryLot(uint256 lotId) external view returns (RecoveryLot memory);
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
