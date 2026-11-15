// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Dormant, no-custody allocation of one vault's funded lender yield
///         to historical junior and senior tranche ownership.
interface ILenderYieldAllocationLedger {
    struct Liability {
        bytes32 liabilityKey;
        bytes32 trancheAsset;
        uint64 earningFrom;
        uint64 earningTo;
        uint256 totalDue;
        uint256 juniorDue;
        uint256 seniorDue;
        uint256 fundedNative;
        uint256 juniorFunded;
        uint256 seniorFunded;
    }

    struct FundingRecord {
        address originVault;
        bytes32 settlementKey;
        bytes32 consumptionId;
        uint256 liabilityId;
        uint256 amountNative;
        uint256 juniorDelta;
        uint256 seniorDelta;
        uint256 juniorLotId;
        uint256 seniorLotId;
    }

    struct AllocationLot {
        uint256 liabilityId;
        uint256 fundingId;
        bytes32 trancheAsset;
        bool junior;
        uint64 earningFrom;
        uint64 earningTo;
        uint256 amountNative;
        uint256 totalShareSeconds;
        uint256 indexWhole;
        uint256 indexFraction;
        uint256 indexedNative;
        uint256 indexedFraction;
        uint256 unallocatedNative;
        uint256 unallocatedFraction;
    }

    struct FundingPreview {
        bool replay;
        uint256 fundingId;
        uint256 cumulativeFundedAfter;
        uint256 juniorFundedAfter;
        uint256 seniorFundedAfter;
        uint256 juniorDelta;
        uint256 seniorDelta;
        uint256 juniorShareSeconds;
        uint256 seniorShareSeconds;
    }

    struct UserAccount {
        uint256 cursor;
        uint256 claimableNative;
        uint256 remainderScaled;
    }

    function implementationSelf() external view returns (address);
    function factory() external view returns (address);
    function vault() external view returns (address);
    function historySource() external view returns (address);
    function initialized() external view returns (bool);

    function liabilityCount() external view returns (uint256);
    function fundingCount() external view returns (uint256);
    function lotCount() external view returns (uint256);
    function totalLiabilityNative() external view returns (uint256);
    function totalFundedNative() external view returns (uint256);
    /// @dev Junior aggregates retain per-liability rounding; senior aggregates
    ///      are exact complements of the corresponding all-tranche totals.
    function totalJuniorDue() external view returns (uint256);
    function totalSeniorDue() external view returns (uint256);
    function totalJuniorFunded() external view returns (uint256);
    function totalSeniorFunded() external view returns (uint256);
    function totalIndexedNative() external view returns (uint256);
    function totalIndexedFraction() external view returns (uint256);
    function totalUnallocatedNative() external view returns (uint256);
    function totalUnallocatedFraction() external view returns (uint256);
    function totalMaterializedNative() external view returns (uint256);
    function totalMaterializedFraction() external view returns (uint256);

    function initialize(address vault_, address historySource_) external;

    function recordLiability(
        bytes32 liabilityKey,
        bytes32 trancheAsset,
        uint64 earningFrom,
        uint64 earningTo,
        uint256 totalDue
    ) external returns (uint256 liabilityId, bool created);

    function preflightFunding(uint256 liabilityId, bytes32 settlementKey, bytes32 consumptionId, uint256 amountNative)
        external
        view
        returns (FundingPreview memory preview);

    function recordFunding(uint256 liabilityId, bytes32 settlementKey, bytes32 consumptionId, uint256 amountNative)
        external
        returns (uint256 fundingId, bool applied);

    function materializeUser(address user, uint256 maxLots)
        external
        returns (uint256 newlyClaimableNative, uint256 nextCursor);

    function previewUser(address user, uint256 maxLots)
        external
        view
        returns (uint256 claimableNativeAfter, uint256 remainderScaledAfter, uint256 nextCursor);

    /// @dev Split fields are reconstructed from totalDue and fundedNative.
    function liability(uint256 liabilityId) external view returns (Liability memory);
    /// @dev originVault is reconstructed from the ledger's immutable vault
    ///      binding; split deltas and tranche lot IDs are reconstructed from the
    ///      funding prefix while preserving this legacy tuple exactly.
    function fundingRecord(uint256 fundingId) external view returns (FundingRecord memory);
    /// @dev Distribution-result fields are reconstructed from the retained lot
    ///      basis while preserving this legacy tuple exactly.
    function allocationLot(uint256 lotId) external view returns (AllocationLot memory);
    function userAccount(address user) external view returns (UserAccount memory);
    function liabilityForKey(bytes32 liabilityKey) external view returns (bool exists, uint256 liabilityId);
    function fundingForConsumption(bytes32 consumptionId)
        external
        view
        returns (bool exists, uint256 fundingId, bytes32 factsHash);

    function liabilityConservation()
        external
        view
        returns (
            uint256 dueNative,
            uint256 fundedNative,
            uint256 outstandingNative,
            uint256 juniorDue,
            uint256 juniorFunded,
            uint256 seniorDue,
            uint256 seniorFunded,
            bool conserved
        );

    function distributionConservation()
        external
        view
        returns (
            uint256 fundedNative,
            uint256 indexedNative,
            uint256 indexedFraction,
            uint256 unallocatedNative,
            uint256 unallocatedFraction,
            uint256 materializedNative,
            uint256 materializedFraction,
            bool conserved,
            bool materializedWithinIndexed
        );
}
