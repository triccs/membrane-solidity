// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface ICuratorCarryLedger {
    enum ReceiptSource {
        NONE,
        AUTHENTICATED_VENUE_RECEIPT,
        CONVERTED_REWARD,
        PRINCIPAL_RECOVERY,
        BOND,
        BRIDGE,
        DONATION
    }

    struct ReceiptPartition {
        uint256 principalRecovery;
        uint256 realizedYield;
        uint256 realizedLoss;
    }

    /// @notice Complete authenticated preimage committed by `receiptHash(receiptId)`.
    /// @dev Ordinary venue receipts describe an observation allocation window;
    ///      they do not prove when the venue economically earned the proceeds.
    struct Receipt {
        address venue;
        ReceiptSource source;
        uint64 earnedFrom;
        uint64 earnedTo;
        uint256 claimUnitsBefore;
        uint256 claimUnitsBurned;
        uint256 principalRecovery;
        uint256 realizedYield;
        uint256 realizedLoss;
        uint256 roundingUnclassified;
        uint256 globalShareSeconds;
        uint256 venueBasisSeconds;
    }

    struct WithdrawalFact {
        address venue;
        uint256 received;
        uint256 claimUnitsBefore;
        uint256 claimUnitsBurned;
        uint256 basisBeforeNative;
    }

    /// @notice Full preimage of one entry in an authenticated withdrawal batch.
    struct WithdrawalReceipt {
        address venue;
        uint64 observationFrom;
        uint64 observedAt;
        uint256 claimUnitsBefore;
        uint256 claimUnitsBurned;
        uint256 basisBeforeNative;
        uint256 retiredBasis;
        uint256 basisAfterNative;
        uint256 authenticatedReceived;
        uint256 donatedReceived;
        /// @notice At most one native atom whose mixed attribution is
        ///         mathematically ambiguous and is conservatively excluded.
        uint256 roundingUnclassified;
        uint256 principalRecovery;
        uint256 realizedYield;
        uint256 realizedLoss;
        uint256 globalShareSeconds;
        uint256 venueBasisSeconds;
    }

    /// @notice One policy-neutral positive-yield observation from an
    ///         authenticated withdrawal receipt. `receiptHash` commits every
    ///         field of the original `WithdrawalReceipt`; batch coordinates
    ///         provide stable provenance inside the withdrawal journal.
    struct RawObservationLot {
        address venue;
        uint64 observationFrom;
        uint32 batchEntryIndex;
        uint64 observationTo;
        uint64 withdrawalBatchId;
        uint256 amountNative;
        bytes32 receiptHash;
    }

    struct ExposureCheckpoint {
        uint64 timestamp;
        uint256 liveExposure;
        uint256 cumulativeExposureSeconds;
    }

    function implementationSelf() external view returns (address);
    function initialize(address vault_, address asset_, address registry_) external;
    function vault() external view returns (address);
    function factory() external view returns (address);
    function registry() external view returns (address);
    function asset() external view returns (address);
    function assetDecimals() external view returns (uint8);
    /// @notice Absolute power-of-ten factor; use `assetDecimals` for direction.
    function assetScale() external view returns (uint256);

    function recordVenueSupply(
        address venue,
        uint256 assetsSpent,
        uint256 claimUnitsBefore,
        uint256 claimUnitsMinted,
        uint256 basisAfterNative
    ) external;
    /// @notice Records an ordinary withdrawal as one complete, one-entry
    ///         withdrawal batch so its physical burn is committed exactly
    ///         once with the same reconstruction shape as redemption batches.
    function recordVenueWithdrawal(
        address venue,
        uint256 received,
        uint256 claimUnitsBefore,
        uint256 claimUnitsBurned,
        uint256 basisBeforeNative
    ) external returns (ReceiptPartition memory partition, uint256 retiredBasis);
    function recordVenueWithdrawalBatch(WithdrawalFact[] calldata facts)
        external
        returns (uint256[] memory realizedLosses, uint256[] memory retiredBases);
    function recordConvertedReward(address venue, uint256 received, uint64 earnedFrom, uint64 earnedTo)
        external
        returns (uint256 receiptId);
    function recordShareChange(
        address user,
        uint256 balanceBefore,
        uint256 balanceAfter,
        uint256 supplyBefore,
        uint256 supplyAfter
    ) external;
    function recordCurator(address nextCurator) external;
    function yieldComponentEligible(ReceiptSource source) external pure returns (bool);
    function receiptCount() external view returns (uint256);
    function receiptHash(uint256 receiptId) external view returns (bytes32);
    function verifyReceipt(uint256 receiptId, Receipt calldata receipt) external view returns (bool);
    function withdrawalBatchCount() external view returns (uint256);
    function withdrawalBatchHash(uint256 batchId) external view returns (bytes32);
    function verifyWithdrawalBatch(uint256 batchId, WithdrawalReceipt[] calldata receipts) external view returns (bool);
    function recordExposureCheckpoint(uint256 beforeExposure, uint256 afterExposure) external;
    function liveExposure() external view returns (uint256);
    function graceStartedAt() external view returns (uint64);
    function graceEndsAt() external view returns (uint64);
    function avoidanceEligibleExposure() external view returns (uint256);
    function maturityStateAt(uint64 timestamp)
        external
        view
        returns (uint256 live, uint256 mature, uint256 maturing, uint256 avoidanceEligible);
    function exposureCheckpointCount() external view returns (uint256);
    function exposureCheckpointAt(uint256 index) external view returns (ExposureCheckpoint memory);
    function cumulativeExposureAt(uint64 timestamp) external view returns (uint256);
    function rawObservationLotCount() external view returns (uint256);
    function firstRawObservationAfter(uint64 timestamp) external view returns (uint256);
    function rawObservationLotAt(uint256 index) external view returns (RawObservationLot memory);
    function rawObservationLots(uint256 cursor, uint256 frozenUpperExclusive, uint256 limit)
        external
        view
        returns (RawObservationLot[] memory lots, uint256 nextCursor);
    function verifyRawObservationLot(uint256 lotIndex, WithdrawalReceipt calldata receipt) external view returns (bool);
}
