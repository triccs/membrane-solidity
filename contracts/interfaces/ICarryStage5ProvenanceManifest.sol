// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Verifier-only preview of the factory surface required by a future
///         atomic Stage-5 deployment. This interface does not activate it.
interface ICarryStage5FactoryView {
    function isFactoryVault(address vault) external view returns (bool);

    function carryLedgerImplementation() external view returns (address);
    function pendingUserYieldLedgerImplementation() external view returns (address);
    function yieldLiabilityLedgerImplementation() external view returns (address);
    function keeperExecutionReserveLedgerImplementation() external view returns (address);
    function lenderYieldAllocationLedgerImplementation() external view returns (address);
    function bridgeRecoveryLedgerImplementation() external view returns (address);

    function carryLedgerOf(address vault) external view returns (address);
    function pendingUserYieldLedgerOf(address vault) external view returns (address);
    function yieldLiabilityLedgerOf(address vault) external view returns (address);
    function keeperExecutionReserveLedgerOf(address vault) external view returns (address);
    function lenderYieldAllocationLedgerOf(address vault) external view returns (address);
    function bridgeRecoveryLedgerOf(address vault) external view returns (address);
    function bondEscrowOf(address vault) external view returns (address);
    function liabilityAuthorityOf(address vault) external view returns (address);
    function liabilityAuthorityCodehashOf(address vault) external view returns (bytes32);
}

interface ICarryStage5CreditFactoryView {
    function pairedRevenueCreditLedgerImplementation() external view returns (address);
}

interface ICarryStage5ProvenanceManifest {
    struct Status {
        bool factoryCodehash;
        bool factoryRecognizesVault;
        bool carryImplementation;
        bool pendingImplementation;
        bool liabilityImplementation;
        bool keeperImplementation;
        bool allocationImplementation;
        bool carryCodehash;
        bool pendingCodehash;
        bool liabilityCodehash;
        bool keeperCodehash;
        bool allocationCodehash;
        bool carryIdentity;
        bool pendingIdentity;
        bool liabilityIdentity;
        bool keeperIdentity;
        bool allocationIdentity;
        bool carryInitialized;
        bool pendingInitialized;
        bool liabilityInitialized;
        bool keeperInitialized;
        bool allocationInitialized;
        bool pendingCarryLink;
        bool liabilityCarryLink;
        bool keeperCarryLink;
        bool carryAsset;
        bool carryRegistry;
        bool liabilityAsset;
        bool liabilityAuthority;
        bool liabilityAuthorityCodehash;
        bool allocationHistory;
        bool vaultDrawTracker;
        bool vaultPairedAsset;
        bool registryCodehash;
        bool registryFactoryBinding;
        bool registryTransmuterBinding;
        bool transmuterCodehash;
        bool historyCodehash;
        bool transmuterHistoryBinding;
        bool historyTransmuterBinding;
        bool creditLedgerCodehash;
        bool creditFactoryCodehash;
        bool creditImplementationCodehash;
        bool creditAuthorityCodehash;
        bool creditFactory;
        bool creditImplementation;
        bool creditAuthority;
        bool creditInitialized;
        bool recoveryImplementation;
        bool recoveryCodehash;
        bool recoveryIdentity;
        bool recoveryInitialized;
        bool recoveryEscrowLink;
        bool escrowVaultLink;
        bool escrowRegistryLink;
        bool escrowAssetLink;
        bool escrowRecoveryLink;
        bool valid;
    }

    function verify(address vault) external view returns (Status memory status);
}
