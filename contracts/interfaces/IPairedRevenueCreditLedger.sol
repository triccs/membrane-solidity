// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IPairedRevenueCreditLedger
/// @notice No-custody source accounting for paired-asset revenue awaiting a
///         future, separately approved allocation and consumption policy.
interface IPairedRevenueCreditLedger {
    struct Credit {
        uint256 creditedNative;
        uint256 consumedNative;
    }

    function implementationSelf() external view returns (address);
    function factory() external view returns (address);
    function authority() external view returns (address);
    function initialized() external view returns (bool);

    function totalCreditedNative() external view returns (uint256);
    function totalConsumedNative() external view returns (uint256);
    function totalOutstandingNative() external view returns (uint256);
    function outstandingByOrigin(address originVault) external view returns (uint256);

    function initialize(address authority_) external;

    function recordCredit(address originVault, bytes32 settlementKey, uint256 amountNative)
        external
        returns (bool applied);

    function consumeCredit(
        address originVault,
        bytes32 settlementKey,
        bytes32 consumptionId,
        uint256 amountNative
    ) external returns (bool applied);

    function creditOf(address originVault, bytes32 settlementKey)
        external
        view
        returns (Credit memory credit, uint256 outstandingNative);

    function consumptionFacts(bytes32 consumptionId) external view returns (bytes32);

    function conservation()
        external
        view
        returns (
            uint256 creditedNative,
            uint256 consumedNative,
            uint256 outstandingNative,
            bool conserved
        );
}
