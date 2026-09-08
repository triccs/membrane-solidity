// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";

import {DiscoVault} from "./vaults/DiscoVault.sol";

/// @title  DiscoVaultFactory
/// @notice CREATE2 factory for the `DiscoVault` family template (S5,
///         wrapped-family consolidation, doc §6) — the exact
///         `VenueVaultFactory` shape over the second template. Standalone
///         rather than folded into `RuleVaultFactory` (140 B from EIP-170; it
///         cannot absorb a second embedded init code) — the registry now
///         accepts multiple approved factories (`CuratorRegistry.addFactory`),
///         so a per-template factory is the composable unit. PORT-ONLY.
///
///         Constructor-based, not clone/UUPS, for the same reason as
///         `VenueVaultFactory`: all wiring is immutable, CREATE2 pins the
///         audited template bytecode, and there is no post-deploy state to
///         probe.
/// @dev    `isFactoryVault` is the alias the committed
///         `CuratorRegistry.IFactoryView` getter consumes.
contract DiscoVaultFactory {
    /// @notice Recognition set — true iff `vault` was minted by this factory.
    mapping(address => bool) public isDiscoVault;

    /// @notice Enumerable listing of every minted vault.
    address[] public allVaults;

    error DeployFailed();

    event DiscoVaultCreated(
        address indexed vault,
        address indexed creator,
        bytes32 indexed salt,
        DiscoVault.CoreParams params
    );

    /// @notice Deterministically deploy a `DiscoVault` from `params` at `salt`
    ///         (CREATE2), record recognition, and emit the full constructor
    ///         args. Permissionless — the template code is audited and
    ///         immutable, so instantiation carries no protocol authority.
    function createDiscoVault(DiscoVault.CoreParams calldata params, bytes32 salt)
        external
        returns (address vault)
    {
        vault = address(new DiscoVault{salt: salt}(params));
        if (vault == address(0)) revert DeployFailed();

        isDiscoVault[vault] = true;
        allVaults.push(vault);

        emit DiscoVaultCreated(vault, msg.sender, salt, params);
    }

    /// @notice Alias consumed by `CuratorRegistry.IFactoryView`.
    function isFactoryVault(address vault) external view returns (bool) {
        return isDiscoVault[vault];
    }

    /// @notice Counterfactual address for `(params, salt)` — init-code hash
    ///         binds the audited template bytecode + the exact args.
    function predictDiscoVault(DiscoVault.CoreParams calldata params, bytes32 salt)
        external
        view
        returns (address)
    {
        bytes32 initCodeHash =
            keccak256(abi.encodePacked(type(DiscoVault).creationCode, abi.encode(params)));
        return Create2.computeAddress(salt, initCodeHash, address(this));
    }

    function allVaultsLength() external view returns (uint256) {
        return allVaults.length;
    }
}
