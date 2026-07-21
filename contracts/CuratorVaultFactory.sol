// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";

import {CuratorVault} from "./vaults/CuratorVault.sol";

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
///         template IS the deployed code — CREATE2 fixes the creation bytecode,
///         so every instance is byte-identical to the audited `CuratorVault`.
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

    /// @notice Deterministically deploy a `CuratorVault` from `params` at `salt`
    ///         (CREATE2), record recognition, and emit the full constructor
    ///         args. Permissionless — the template code is audited and immutable,
    ///         so instantiation carries no protocol authority (mirrors the
    ///         DeploymentVaultFactory trust model).
    function createCuratorVault(CuratorVault.CoreParams calldata params, bytes32 salt)
        external
        returns (address vault)
    {
        vault = address(new CuratorVault{salt: salt}(params));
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
        bytes32 initCodeHash =
            keccak256(abi.encodePacked(type(CuratorVault).creationCode, abi.encode(params)));
        return Create2.computeAddress(salt, initCodeHash, address(this));
    }

    function allVaultsLength() external view returns (uint256) {
        return allVaults.length;
    }
}
