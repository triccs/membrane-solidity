// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Dormant amount-authoritative journal for one CuratorVault's native-
///         asset lender-yield obligation.
/// @dev Recognition amounts must already reflect the production gain cap,
///      APR-allowance carry, native-decimal conversion, and saturation rules.
///      This interface deliberately contains no independent rate, exposure,
///      interval, curator-tenure, custody, payment-priority, or activation logic.
interface ICuratorYieldLiabilityLedger {
    struct RecognitionInput {
        /// @notice Permanent exact-once source for this recognition fact.
        bytes32 sourceKey;
        /// @notice Exact native liability-asset amount recognized upstream.
        uint256 recognizedNative;
    }

    struct Liability {
        bytes32 sourceKey;
        uint256 recognizedNative;
    }

    struct FundingInput {
        /// @notice Permanent exact-once source for the proven physical debit.
        bytes32 sourceKey;
        /// @notice Exact native liability-asset balance debit proved upstream.
        uint256 actualDebitNative;
    }

    struct FundingRecord {
        bytes32 sourceKey;
        uint256 actualDebitNative;
    }

    struct CancellationInput {
        /// @notice Permanent exact-once source for the cancellation decision.
        bytes32 sourceKey;
        /// @notice Exact recognized, unfunded native amount cancelled upstream.
        uint256 cancelledNative;
    }

    struct CancellationRecord {
        bytes32 sourceKey;
        uint256 cancelledNative;
    }

    function implementationSelf() external view returns (address);
    function initialize(address vault_, address carryLedger_, address authorized_, address liabilityAsset_) external;

    function vault() external view returns (address);
    function factory() external view returns (address);
    function carryLedger() external view returns (address);
    function authorized() external view returns (address);
    function liabilityAsset() external view returns (address);

    function liabilityCount() external view returns (uint256);
    function fundingCount() external view returns (uint256);
    function cancellationCount() external view returns (uint256);
    /// @notice Sole current vault-level lender obligation.
    /// @dev Recognition adds to this scalar; exact funding and cancellation
    ///      subtract from it. Historical records are not lifetime totals.
    function lenderYieldDue() external view returns (uint256);

    function liability(uint256 liabilityId) external view returns (Liability memory);
    function fundingRecord(uint256 fundingId) external view returns (FundingRecord memory);
    function cancellationRecord(uint256 cancellationId) external view returns (CancellationRecord memory);
    function recognitionSourceUsed(bytes32 sourceKey) external view returns (bool);
    function fundingSourceUsed(bytes32 sourceKey) external view returns (bool);
    function cancellationSourceUsed(bytes32 sourceKey) external view returns (bool);

    function recordRecognitions(uint256 expectedNextLiabilityId, RecognitionInput[] calldata inputs, uint256 maxLots)
        external
        returns (uint256 firstLiabilityId, uint256 processed, uint256 recognizedAdded);

    function recordFunding(uint256 expectedNextFundingId, FundingInput[] calldata inputs, uint256 maxLots)
        external
        returns (uint256 firstFundingId, uint256 processed, uint256 fundedAdded);

    /// @notice Journals already-selected cancellation facts only.
    /// @dev This does not restore an upstream consumed APR allowance and does
    ///      not choose protocol-versus-curator cancellation priority.
    function recordCancellations(
        uint256 expectedNextCancellationId,
        CancellationInput[] calldata inputs,
        uint256 maxLots
    ) external returns (uint256 firstCancellationId, uint256 processed, uint256 cancelledAdded);
}
