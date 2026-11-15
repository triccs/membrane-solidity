// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ICarryStage5CreditFactoryView,
    ICarryStage5FactoryView,
    ICarryStage5ProvenanceManifest
} from "../interfaces/ICarryStage5ProvenanceManifest.sol";

/// @title CarryStage5ProvenanceManifest
/// @notice Read-only, no-custody verifier for a complete dormant Stage-5
///         satellite graph. It constructs and calls no mutating component.
contract CarryStage5ProvenanceManifest is ICarryStage5ProvenanceManifest {
    uint256 private constant CALL_GAS = 50_000;

    bytes4 private constant IMPLEMENTATION_SELF = bytes4(keccak256("implementationSelf()"));
    bytes4 private constant FACTORY = bytes4(keccak256("factory()"));
    bytes4 private constant VAULT = bytes4(keccak256("vault()"));
    bytes4 private constant CARRY_LEDGER = bytes4(keccak256("carryLedger()"));
    bytes4 private constant LIABILITY_ASSET = bytes4(keccak256("liabilityAsset()"));
    bytes4 private constant ASSET = bytes4(keccak256("asset()"));
    bytes4 private constant REGISTRY = bytes4(keccak256("registry()"));
    bytes4 private constant DRAW_TRACKER = bytes4(keccak256("drawTracker()"));
    bytes4 private constant VAULT_FACTORY = bytes4(keccak256("vaultFactory()"));
    bytes4 private constant HISTORY_SOURCE = bytes4(keccak256("historySource()"));
    bytes4 private constant SACRIFICE_LEDGER = bytes4(keccak256("sacrificeLedger()"));
    bytes4 private constant TRANSMUTER = bytes4(keccak256("transmuter()"));
    bytes4 private constant PAIRED_ASSET = bytes4(keccak256("pairedAsset()"));
    bytes4 private constant BRIDGE_RECOVERY_LEDGER = bytes4(keccak256("bridgeRecoveryLedger()"));
    bytes4 private constant AUTHORITY = bytes4(keccak256("authority()"));
    bytes4 private constant AUTHORIZED = bytes4(keccak256("authorized()"));
    bytes4 private constant INITIALIZED = bytes4(keccak256("initialized()"));

    address public immutable primaryFactory;
    address public immutable canonicalTransmuter;
    address public immutable canonicalHistory;
    address public immutable canonicalRegistry;
    address public immutable pairedCreditLedger;
    address public immutable pairedCreditFactory;
    address public immutable pairedCreditImplementation;
    address public immutable pairedCreditAuthority;
    address public immutable carryImplementation;
    address public immutable pendingImplementation;
    address public immutable liabilityImplementation;
    address public immutable keeperImplementation;
    address public immutable allocationImplementation;
    address public immutable recoveryImplementation;

    bytes32 public immutable primaryFactoryCodehash;
    bytes32 public immutable canonicalTransmuterCodehash;
    bytes32 public immutable canonicalHistoryCodehash;
    bytes32 public immutable canonicalRegistryCodehash;
    bytes32 public immutable pairedCreditLedgerCodehash;
    bytes32 public immutable pairedCreditFactoryCodehash;
    bytes32 public immutable pairedCreditImplementationCodehash;
    bytes32 public immutable pairedCreditAuthorityCodehash;
    bytes32 public immutable carryImplementationCodehash;
    bytes32 public immutable pendingImplementationCodehash;
    bytes32 public immutable liabilityImplementationCodehash;
    bytes32 public immutable keeperImplementationCodehash;
    bytes32 public immutable allocationImplementationCodehash;
    bytes32 public immutable recoveryImplementationCodehash;

    bytes32 public immutable carryCloneCodehash;
    bytes32 public immutable pendingCloneCodehash;
    bytes32 public immutable liabilityCloneCodehash;
    bytes32 public immutable keeperCloneCodehash;
    bytes32 public immutable allocationCloneCodehash;
    bytes32 public immutable recoveryCloneCodehash;

    error InvalidProvenance(address account);
    error InvalidBinding(address account, bytes4 selector, address expected);

    constructor(
        address primaryFactory_,
        address canonicalTransmuter_,
        address canonicalHistory_,
        address canonicalRegistry_,
        address pairedCreditLedger_,
        address pairedCreditFactory_,
        address pairedCreditImplementation_,
        address pairedCreditAuthority_,
        address carryImplementation_,
        address pendingImplementation_,
        address liabilityImplementation_,
        address keeperImplementation_,
        address allocationImplementation_,
        address recoveryImplementation_
    ) {
        _requireContract(primaryFactory_);
        _requireContract(canonicalTransmuter_);
        _requireContract(canonicalHistory_);
        _requireContract(canonicalRegistry_);
        _requireContract(pairedCreditLedger_);
        _requireContract(pairedCreditFactory_);
        _requireContract(pairedCreditImplementation_);
        _requireContract(pairedCreditAuthority_);
        _requireContract(carryImplementation_);
        _requireContract(pendingImplementation_);
        _requireContract(liabilityImplementation_);
        _requireContract(keeperImplementation_);
        _requireContract(allocationImplementation_);
        _requireContract(recoveryImplementation_);

        _requireAddress(carryImplementation_, IMPLEMENTATION_SELF, carryImplementation_);
        _requireAddress(pendingImplementation_, IMPLEMENTATION_SELF, pendingImplementation_);
        _requireAddress(liabilityImplementation_, IMPLEMENTATION_SELF, liabilityImplementation_);
        _requireAddress(keeperImplementation_, IMPLEMENTATION_SELF, keeperImplementation_);
        _requireAddress(allocationImplementation_, IMPLEMENTATION_SELF, allocationImplementation_);
        _requireAddress(recoveryImplementation_, IMPLEMENTATION_SELF, recoveryImplementation_);
        _requireAddress(pairedCreditImplementation_, IMPLEMENTATION_SELF, pairedCreditImplementation_);
        _requireAddress(canonicalTransmuter_, SACRIFICE_LEDGER, canonicalHistory_);
        _requireAddress(canonicalHistory_, TRANSMUTER, canonicalTransmuter_);
        _requireAddress(canonicalRegistry_, VAULT_FACTORY, primaryFactory_);
        _requireAddress(canonicalRegistry_, TRANSMUTER, canonicalTransmuter_);
        _requireAddress(pairedCreditLedger_, FACTORY, pairedCreditFactory_);
        _requireAddress(pairedCreditLedger_, IMPLEMENTATION_SELF, pairedCreditImplementation_);
        _requireAddress(pairedCreditLedger_, AUTHORITY, pairedCreditAuthority_);
        _requireAddress(
            pairedCreditFactory_,
            ICarryStage5CreditFactoryView.pairedRevenueCreditLedgerImplementation.selector,
            pairedCreditImplementation_
        );
        _requireAddress(
            primaryFactory_, ICarryStage5FactoryView.carryLedgerImplementation.selector, carryImplementation_
        );
        _requireAddress(
            primaryFactory_,
            ICarryStage5FactoryView.pendingUserYieldLedgerImplementation.selector,
            pendingImplementation_
        );
        _requireAddress(
            primaryFactory_,
            ICarryStage5FactoryView.yieldLiabilityLedgerImplementation.selector,
            liabilityImplementation_
        );
        _requireAddress(
            primaryFactory_,
            ICarryStage5FactoryView.keeperExecutionReserveLedgerImplementation.selector,
            keeperImplementation_
        );
        _requireAddress(
            primaryFactory_,
            ICarryStage5FactoryView.lenderYieldAllocationLedgerImplementation.selector,
            allocationImplementation_
        );
        _requireAddress(
            primaryFactory_,
            ICarryStage5FactoryView.bridgeRecoveryLedgerImplementation.selector,
            recoveryImplementation_
        );
        bytes32 expectedCreditCloneCodehash = _cloneRuntimeCodehash(pairedCreditImplementation_);
        if (pairedCreditLedger_.codehash != expectedCreditCloneCodehash) {
            revert InvalidProvenance(pairedCreditLedger_);
        }

        primaryFactory = primaryFactory_;
        canonicalTransmuter = canonicalTransmuter_;
        canonicalHistory = canonicalHistory_;
        canonicalRegistry = canonicalRegistry_;
        pairedCreditLedger = pairedCreditLedger_;
        pairedCreditFactory = pairedCreditFactory_;
        pairedCreditImplementation = pairedCreditImplementation_;
        pairedCreditAuthority = pairedCreditAuthority_;
        carryImplementation = carryImplementation_;
        pendingImplementation = pendingImplementation_;
        liabilityImplementation = liabilityImplementation_;
        keeperImplementation = keeperImplementation_;
        allocationImplementation = allocationImplementation_;
        recoveryImplementation = recoveryImplementation_;

        primaryFactoryCodehash = primaryFactory_.codehash;
        canonicalTransmuterCodehash = canonicalTransmuter_.codehash;
        canonicalHistoryCodehash = canonicalHistory_.codehash;
        canonicalRegistryCodehash = canonicalRegistry_.codehash;
        pairedCreditLedgerCodehash = expectedCreditCloneCodehash;
        pairedCreditFactoryCodehash = pairedCreditFactory_.codehash;
        pairedCreditImplementationCodehash = pairedCreditImplementation_.codehash;
        pairedCreditAuthorityCodehash = pairedCreditAuthority_.codehash;
        carryImplementationCodehash = carryImplementation_.codehash;
        pendingImplementationCodehash = pendingImplementation_.codehash;
        liabilityImplementationCodehash = liabilityImplementation_.codehash;
        keeperImplementationCodehash = keeperImplementation_.codehash;
        allocationImplementationCodehash = allocationImplementation_.codehash;
        recoveryImplementationCodehash = recoveryImplementation_.codehash;

        carryCloneCodehash = _cloneRuntimeCodehash(carryImplementation_);
        pendingCloneCodehash = _cloneRuntimeCodehash(pendingImplementation_);
        liabilityCloneCodehash = _cloneRuntimeCodehash(liabilityImplementation_);
        keeperCloneCodehash = _cloneRuntimeCodehash(keeperImplementation_);
        allocationCloneCodehash = _cloneRuntimeCodehash(allocationImplementation_);
        recoveryCloneCodehash = _cloneRuntimeCodehash(recoveryImplementation_);
    }

    function verify(address vault_) external view override returns (Status memory s) {
        s.factoryCodehash = primaryFactory.codehash == primaryFactoryCodehash;
        s.factoryRecognizesVault = _readBoolArg(primaryFactory, ICarryStage5FactoryView.isFactoryVault.selector, vault_);

        s.carryImplementation = _sameAddressAndCode(
            primaryFactory,
            ICarryStage5FactoryView.carryLedgerImplementation.selector,
            carryImplementation,
            carryImplementationCodehash
        );
        s.pendingImplementation = _sameAddressAndCode(
            primaryFactory,
            ICarryStage5FactoryView.pendingUserYieldLedgerImplementation.selector,
            pendingImplementation,
            pendingImplementationCodehash
        );
        s.liabilityImplementation = _sameAddressAndCode(
            primaryFactory,
            ICarryStage5FactoryView.yieldLiabilityLedgerImplementation.selector,
            liabilityImplementation,
            liabilityImplementationCodehash
        );
        s.keeperImplementation = _sameAddressAndCode(
            primaryFactory,
            ICarryStage5FactoryView.keeperExecutionReserveLedgerImplementation.selector,
            keeperImplementation,
            keeperImplementationCodehash
        );
        s.allocationImplementation = _sameAddressAndCode(
            primaryFactory,
            ICarryStage5FactoryView.lenderYieldAllocationLedgerImplementation.selector,
            allocationImplementation,
            allocationImplementationCodehash
        );
        s.recoveryImplementation = _sameAddressAndCode(
            primaryFactory,
            ICarryStage5FactoryView.bridgeRecoveryLedgerImplementation.selector,
            recoveryImplementation,
            recoveryImplementationCodehash
        );

        address carry = _readAddressArg(primaryFactory, ICarryStage5FactoryView.carryLedgerOf.selector, vault_);
        address pending =
            _readAddressArg(primaryFactory, ICarryStage5FactoryView.pendingUserYieldLedgerOf.selector, vault_);
        address liability =
            _readAddressArg(primaryFactory, ICarryStage5FactoryView.yieldLiabilityLedgerOf.selector, vault_);
        address keeper =
            _readAddressArg(primaryFactory, ICarryStage5FactoryView.keeperExecutionReserveLedgerOf.selector, vault_);
        address allocation =
            _readAddressArg(primaryFactory, ICarryStage5FactoryView.lenderYieldAllocationLedgerOf.selector, vault_);
        address recovery =
            _readAddressArg(primaryFactory, ICarryStage5FactoryView.bridgeRecoveryLedgerOf.selector, vault_);
        address escrow = _readAddressArg(primaryFactory, ICarryStage5FactoryView.bondEscrowOf.selector, vault_);

        s.carryCodehash = carry != address(0) && carry.codehash == carryCloneCodehash;
        s.pendingCodehash = pending != address(0) && pending.codehash == pendingCloneCodehash;
        s.liabilityCodehash = liability != address(0) && liability.codehash == liabilityCloneCodehash;
        s.keeperCodehash = keeper != address(0) && keeper.codehash == keeperCloneCodehash;
        s.allocationCodehash = allocation != address(0) && allocation.codehash == allocationCloneCodehash;
        s.recoveryCodehash = recovery != address(0) && recovery.codehash == recoveryCloneCodehash;

        s.carryIdentity = _ledgerIdentity(carry, carryImplementation, vault_);
        s.pendingIdentity = _ledgerIdentity(pending, pendingImplementation, vault_);
        s.liabilityIdentity = _ledgerIdentity(liability, liabilityImplementation, vault_);
        s.keeperIdentity = _ledgerIdentity(keeper, keeperImplementation, vault_);
        s.allocationIdentity = _ledgerIdentity(allocation, allocationImplementation, vault_);
        s.recoveryIdentity = _ledgerIdentity(recovery, recoveryImplementation, vault_);
        s.carryInitialized = _readBool(carry, INITIALIZED);
        s.pendingInitialized = _readBool(pending, INITIALIZED);
        s.liabilityInitialized = _readBool(liability, INITIALIZED);
        s.keeperInitialized = _readBool(keeper, INITIALIZED);
        s.allocationInitialized = _readBool(allocation, INITIALIZED);
        s.recoveryInitialized = _readBool(recovery, INITIALIZED);
        s.recoveryEscrowLink = escrow != address(0) && _readAddress(recovery, AUTHORIZED) == escrow;
        s.escrowVaultLink = escrow != address(0) && escrow.code.length != 0 && _readAddress(escrow, VAULT) == vault_;
        s.escrowRegistryLink = escrow != address(0) && _readAddress(escrow, REGISTRY) == canonicalRegistry;
        s.pendingCarryLink =
            carry != address(0) && pending != address(0) && _readAddress(pending, CARRY_LEDGER) == carry;
        s.liabilityCarryLink =
            carry != address(0) && liability != address(0) && _readAddress(liability, CARRY_LEDGER) == carry;
        s.keeperCarryLink = carry != address(0) && keeper != address(0) && _readAddress(keeper, CARRY_LEDGER) == carry;
        address vaultAsset = _readAddress(vault_, ASSET);
        s.escrowAssetLink =
            escrow != address(0) && vaultAsset != address(0) && _readAddress(escrow, PAIRED_ASSET) == vaultAsset;
        s.escrowRecoveryLink = recovery != address(0) && _readAddress(escrow, BRIDGE_RECOVERY_LEDGER) == recovery;
        s.carryAsset = vaultAsset != address(0) && _readAddress(carry, ASSET) == vaultAsset;
        address vaultRegistry = _readAddress(vault_, REGISTRY);
        s.carryRegistry = vaultRegistry == canonicalRegistry && _readAddress(carry, REGISTRY) == canonicalRegistry;
        s.liabilityAsset = vaultAsset != address(0) && _readAddress(liability, LIABILITY_ASSET) == vaultAsset;
        address expectedLiabilityAuthority =
            _readAddressArg(primaryFactory, ICarryStage5FactoryView.liabilityAuthorityOf.selector, vault_);
        s.liabilityAuthority = expectedLiabilityAuthority != address(0) && expectedLiabilityAuthority.code.length != 0
            && _readAddress(liability, AUTHORIZED) == expectedLiabilityAuthority;
        bytes32 expectedLiabilityAuthorityCodehash =
            _readBytes32Arg(primaryFactory, ICarryStage5FactoryView.liabilityAuthorityCodehashOf.selector, vault_);
        s.liabilityAuthorityCodehash = expectedLiabilityAuthorityCodehash != bytes32(0)
            && expectedLiabilityAuthority.codehash == expectedLiabilityAuthorityCodehash;
        s.allocationHistory = _readAddress(allocation, HISTORY_SOURCE) == canonicalHistory;
        s.vaultDrawTracker = _readAddress(vault_, DRAW_TRACKER) == canonicalTransmuter;
        s.vaultPairedAsset = vaultAsset != address(0) && _readAddress(canonicalTransmuter, PAIRED_ASSET) == vaultAsset;

        s.transmuterCodehash = canonicalTransmuter.codehash == canonicalTransmuterCodehash;
        s.historyCodehash = canonicalHistory.codehash == canonicalHistoryCodehash;
        s.registryCodehash = canonicalRegistry.codehash == canonicalRegistryCodehash;
        s.registryFactoryBinding = _readAddress(canonicalRegistry, VAULT_FACTORY) == primaryFactory;
        s.registryTransmuterBinding = _readAddress(canonicalRegistry, TRANSMUTER) == canonicalTransmuter;
        s.transmuterHistoryBinding = _readAddress(canonicalTransmuter, SACRIFICE_LEDGER) == canonicalHistory;
        s.historyTransmuterBinding = _readAddress(canonicalHistory, TRANSMUTER) == canonicalTransmuter;

        s.creditLedgerCodehash = pairedCreditLedger.codehash == pairedCreditLedgerCodehash;
        s.creditFactoryCodehash = pairedCreditFactory.codehash == pairedCreditFactoryCodehash;
        s.creditImplementationCodehash = pairedCreditImplementation.codehash == pairedCreditImplementationCodehash;
        s.creditAuthorityCodehash = pairedCreditAuthority.codehash == pairedCreditAuthorityCodehash;
        s.creditFactory = _readAddress(pairedCreditLedger, FACTORY) == pairedCreditFactory;
        s.creditImplementation = _readAddress(pairedCreditLedger, IMPLEMENTATION_SELF) == pairedCreditImplementation
            && _readAddress(
                    pairedCreditFactory, ICarryStage5CreditFactoryView.pairedRevenueCreditLedgerImplementation.selector
                ) == pairedCreditImplementation;
        s.creditAuthority = _readAddress(pairedCreditLedger, AUTHORITY) == pairedCreditAuthority;
        s.creditInitialized = _readBool(pairedCreditLedger, INITIALIZED);

        s.valid = s.factoryCodehash && s.factoryRecognizesVault && s.carryImplementation && s.pendingImplementation
            && s.liabilityImplementation && s.keeperImplementation && s.allocationImplementation && s.carryCodehash
            && s.pendingCodehash && s.liabilityCodehash && s.keeperCodehash && s.allocationCodehash && s.carryIdentity
            && s.pendingIdentity && s.liabilityIdentity && s.keeperIdentity && s.allocationIdentity
            && s.carryInitialized && s.pendingInitialized && s.liabilityInitialized && s.keeperInitialized
            && s.allocationInitialized && s.pendingCarryLink && s.liabilityCarryLink && s.keeperCarryLink
            && s.carryAsset && s.carryRegistry && s.liabilityAsset && s.liabilityAuthority
            && s.liabilityAuthorityCodehash && s.allocationHistory && s.vaultDrawTracker && s.vaultPairedAsset
            && s.registryCodehash && s.registryFactoryBinding && s.registryTransmuterBinding && s.transmuterCodehash
            && s.historyCodehash && s.transmuterHistoryBinding && s.historyTransmuterBinding && s.creditLedgerCodehash
            && s.creditFactoryCodehash && s.creditImplementationCodehash && s.creditAuthorityCodehash && s.creditFactory
            && s.creditImplementation && s.creditAuthority && s.creditInitialized && s.recoveryImplementation
            && s.recoveryCodehash && s.recoveryIdentity && s.recoveryInitialized && s.recoveryEscrowLink
            && s.escrowVaultLink && s.escrowRegistryLink && s.escrowAssetLink && s.escrowRecoveryLink;
    }

    function _ledgerIdentity(address ledger, address implementation, address vault_) private view returns (bool) {
        return _readAddress(ledger, IMPLEMENTATION_SELF) == implementation
            && _readAddress(ledger, FACTORY) == primaryFactory && _readAddress(ledger, VAULT) == vault_;
    }

    function _sameAddressAndCode(address target, bytes4 selector, address expected, bytes32 expectedCodehash)
        private
        view
        returns (bool)
    {
        return _readAddress(target, selector) == expected && expected.codehash == expectedCodehash;
    }

    function _requireContract(address account) private view {
        if (account == address(0) || account.code.length == 0) revert InvalidProvenance(account);
    }

    function _requireAddress(address target, bytes4 selector, address expected) private view {
        if (_readAddress(target, selector) != expected) revert InvalidBinding(target, selector, expected);
    }

    function _readAddress(address target, bytes4 selector) private view returns (address value) {
        (bool ok, bytes32 word) = _staticcall32(target, abi.encodePacked(selector));
        if (ok && uint256(word) <= type(uint160).max) value = address(uint160(uint256(word)));
    }

    function _readAddressArg(address target, bytes4 selector, address arg) private view returns (address value) {
        (bool ok, bytes32 word) = _staticcall32(target, abi.encodeWithSelector(selector, arg));
        if (ok && uint256(word) <= type(uint160).max) value = address(uint160(uint256(word)));
    }

    function _readBoolArg(address target, bytes4 selector, address arg) private view returns (bool value) {
        (bool ok, bytes32 word) = _staticcall32(target, abi.encodeWithSelector(selector, arg));
        value = ok && uint256(word) == 1;
    }

    function _readBool(address target, bytes4 selector) private view returns (bool value) {
        (bool ok, bytes32 word) = _staticcall32(target, abi.encodePacked(selector));
        value = ok && uint256(word) == 1;
    }

    function _readBytes32Arg(address target, bytes4 selector, address arg) private view returns (bytes32 value) {
        (bool ok, bytes32 word) = _staticcall32(target, abi.encodeWithSelector(selector, arg));
        if (ok) value = word;
    }

    function _staticcall32(address target, bytes memory input) private view returns (bool ok, bytes32 word) {
        assembly ("memory-safe") {
            ok := staticcall(CALL_GAS, target, add(input, 0x20), mload(input), 0, 0)
            if and(ok, eq(returndatasize(), 0x20)) {
                returndatacopy(0, 0, 0x20)
                word := mload(0)
            }
            ok := and(ok, eq(returndatasize(), 0x20))
        }
    }

    function _cloneRuntimeCodehash(address implementation) private pure returns (bytes32) {
        return
            keccak256(abi.encodePacked(hex"363d3d373d3d3d363d73", implementation, hex"5af43d82803e903d91602b57fd5bf3"));
    }
}
