// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";

import {CuratorVault} from "./vaults/CuratorVault.sol";

/// @notice Runtime container for the exact `CuratorVault` creation bytecode.
/// @dev The factory copies this code when constructing CREATE2 initcode, keeping
///      the template out of the factory runtime while preserving its deployer
///      address and deterministic addresses.
contract CuratorVaultInitCodeStore {
    constructor() {
        bytes memory initCode = type(CuratorVault).creationCode;
        assembly ("memory-safe") {
            return(add(initCode, 0x20), mload(initCode))
        }
    }
}

/// @title  CuratorVaultFactory
/// @notice Curator-layer instantiation (docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md
///         HP-52 template model): a trivial CREATE2 factory that deploys
///         `CuratorVault` instances and records recognition, so
///         `CuratorRegistry.list()` can gate listing on factory-minted vaults.
///         PORT-ONLY — no Rust analogue.
///
///         ── WHY CONSTRUCTOR-BASED, NOT THE CLONE/UUPS FACTORY SHAPE ──
///         The existing `DeploymentVaultFactory` mints ERC-1967 *proxies* over
///         an owner-registered implementation and runs a FUNDED CONFORMANCE
///         PROBE (deposit→venue→withdraw round-trip + permanent dead shares) —
///         that probe exists to catch a mis-`initialize`d proxy and to harden
///         the upgradeable instance. `CuratorVault` (committed be35557) is a
///         plain CONSTRUCTOR-deployed contract: all wiring (cdt, registry,
///         drawTracker, revenueDistributor, timelock, bufferTarget) is
///         `immutable`, set once in the constructor, with NO `initialize` step
///         and NO upgrade path (no proxy, no UUPS, no clone). The audited
///         template IS the deployed code. Its exact creation bytecode lives in
///         an immutable runtime store; the factory copies it and appends the
///         constructor arguments before CREATE2, so every instance remains
///         byte-identical while the factory runtime stays below EIP-170.
///         There is therefore no post-deploy state to probe: constructor
///         immutability + the template audit already cover what the
///         `DeploymentVaultFactory` probe covers for its proxies. The
///         MetaMorpho-style factory shape (this file) is the scaffold-consistent
///         resolution (docs/W2-SCAFFOLD.md M2): the registry's `IFactoryView`
///         gate points at THIS factory rather than the clone factory, because
///         curator vaults are constructor-based.
/// @dev    `isFactoryVault` is an ALIAS of `isCuratorVault` so the committed
///         `CuratorRegistry.IFactoryView` interface (getter `isFactoryVault`)
///         can consume this factory unchanged. Deploy wiring: pass this
///         factory's address as `CuratorRegistry.initialize(..., vaultFactory_,
///         ...)`.
contract CuratorVaultFactory {
    /// @notice Immutable runtime container for the audited vault initcode.
    CuratorVaultInitCodeStore public immutable curatorVaultInitCodeStore;

    /// @notice Recognition set — true iff `vault` was minted by this factory.
    mapping(address => bool) public isCuratorVault;

    /// @notice Enumerable listing of every minted vault.
    address[] public allVaults;

    error DeployFailed();

    event CuratorVaultCreated(
        address indexed vault,
        address indexed creator,
        bytes32 indexed salt,
        CuratorVault.CoreParams params
    );

    constructor() {
        curatorVaultInitCodeStore = new CuratorVaultInitCodeStore();
    }

    /// @notice Deterministically deploy a `CuratorVault` from `params` at `salt`
    ///         (CREATE2), record recognition, and emit the full constructor
    ///         args. Permissionless — the template code is audited and immutable,
    ///         so instantiation carries no protocol authority (mirrors the
    ///         DeploymentVaultFactory trust model).
    function createCuratorVault(CuratorVault.CoreParams calldata params, bytes32 salt)
        external
        returns (address vault)
    {
        bytes memory initCode = _curatorVaultInitCode(params);
        assembly ("memory-safe") {
            vault := create2(0, add(initCode, 0x20), mload(initCode), salt)
        }
        if (vault == address(0)) revert DeployFailed();

        isCuratorVault[vault] = true;
        allVaults.push(vault);

        emit CuratorVaultCreated(vault, msg.sender, salt, params);
    }

    /// @notice Alias consumed by `CuratorRegistry.IFactoryView` — see contract
    ///         NatSpec. Returns the same bit as `isCuratorVault`.
    function isFactoryVault(address vault) external view returns (bool) {
        return isCuratorVault[vault];
    }

    /// @notice Counterfactual address for `(params, salt)` — the CREATE2 address
    ///         this factory WOULD deploy, without deploying. Init-code hash binds
    ///         the audited template bytecode + the exact constructor args.
    function predictCuratorVault(CuratorVault.CoreParams calldata params, bytes32 salt)
        external
        view
        returns (address)
    {
        bytes32 initCodeHash = keccak256(_curatorVaultInitCode(params));
        return Create2.computeAddress(salt, initCodeHash, address(this));
    }

    function _curatorVaultInitCode(CuratorVault.CoreParams calldata params)
        internal
        view
        returns (bytes memory initCode)
    {
        address store = address(curatorVaultInitCodeStore);
        uint256 templateLength = store.code.length;
        bytes memory encodedParams = abi.encode(params);
        initCode = new bytes(templateLength + encodedParams.length);
        assembly ("memory-safe") {
            extcodecopy(store, add(initCode, 0x20), 0, templateLength)
        }
        uint256 destination;
        assembly ("memory-safe") {
            destination := add(add(initCode, 0x20), templateLength)
        }
        for (uint256 i = 0; i < encodedParams.length; i += 0x20) {
            assembly ("memory-safe") {
                mstore(add(destination, i), mload(add(add(encodedParams, 0x20), i)))
            }
        }
    }

    function allVaultsLength() external view returns (uint256) {
        return allVaults.length;
    }
}
