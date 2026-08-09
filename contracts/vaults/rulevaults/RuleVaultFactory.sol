// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CuratorVaultFactory} from "../../CuratorVaultFactory.sol";
import {LqBidderVault} from "./LqBidderVault.sol";

/// @title  LqBidderDeployer
/// @notice Holds the `LqBidderVault` creation bytecode so `RuleVaultFactory`
///         does not embed a SECOND template's init code (it already inherits
///         the `CuratorVault` init code from the base factory). Splitting the
///         deploy keeps `RuleVaultFactory` under EIP-170. CREATE2 address is a
///         deterministic function of (this deployer, salt, params). PORT-ONLY.
contract LqBidderDeployer {
    function deploy(LqBidderVault.Params calldata params, bytes32 salt)
        external
        returns (address vault)
    {
        vault = address(new LqBidderVault{salt: salt}(params));
    }

    function predict(LqBidderVault.Params calldata params, bytes32 salt)
        external
        view
        returns (address)
    {
        bytes32 initCodeHash =
            keccak256(abi.encodePacked(type(LqBidderVault).creationCode, abi.encode(params)));
        return address(
            uint160(
                uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initCodeHash)))
            )
        );
    }
}

/// @title  RuleVaultFactory  (W7 — factory recognition for rule vaults)
/// @notice A BEHAVIOR-PRESERVING SUPERSET of `CuratorVaultFactory`: it mints
///         the audited `CuratorVault` template exactly as the base factory does
///         (inherited `createCuratorVault`, byte-identical), AND mints the W7
///         `LqBidderVault` template (via the split `LqBidderDeployer`),
///         recording BOTH in the same `isCuratorVault` recognition set that
///         backs `isFactoryVault`. PORT-ONLY (N4).
///
///         ── WHY THIS EXISTS ──
///         `CuratorRegistry.list()` gates listing on `isFactoryVault(vault)`,
///         and the registry trusts exactly ONE factory (set once at
///         `initialize`, conformance-pinned to `== curatorFactory`). A
///         `LqBidderVault` (Template 2) is NOT a `CuratorVault`, so it could
///         never be listed through the base factory. Making the registry's
///         single trusted factory this SUPERSET — which still mints
///         byte-identical `CuratorVault`s for every existing curator-vault path
///         (zero behavior change; conformance equality preserved because a
///         `RuleVaultFactory` IS-A `CuratorVaultFactory`) — is the minimal seam
///         that lets a rule-based tranche wrapper ride the SAME listing +
///         payment-ranking machinery as any other curator vault, without
///         touching the frozen `CuratorRegistry`/`CuratorVault`. Listing a
///         CDT-denominated wrapper is safe: the RedemptionEngine skips
///         non-redemption-exposed (CDT) vaults, so `serveRedemption`/`slash`
///         are never invoked on it.
contract RuleVaultFactory is CuratorVaultFactory {
    /// @notice Split deployer holding the `LqBidderVault` init code (EIP-170).
    LqBidderDeployer public immutable lqDeployer;

    /// @notice Enumerable listing of LqBidder instances minted here.
    address[] public allLqBidderVaults;

    event LqBidderVaultCreated(
        address indexed vault, address indexed creator, bytes32 indexed salt
    );

    constructor(LqBidderDeployer lqDeployer_) {
        lqDeployer = lqDeployer_;
    }

    /// @notice Deterministically deploy an `LqBidderVault` (CREATE2 via the
    ///         split deployer), record it in the shared factory-recognition set
    ///         so `CuratorRegistry.list` accepts it, and enumerate it.
    ///         Permissionless — the template code is audited and immutable.
    function createLqBidderVault(LqBidderVault.Params calldata params, bytes32 salt)
        external
        returns (address vault)
    {
        vault = lqDeployer.deploy(params, salt);
        if (vault == address(0)) revert DeployFailed();

        // Shared recognition set (backs `isFactoryVault`) so the registry lists it.
        isCuratorVault[vault] = true;
        allVaults.push(vault);
        allLqBidderVaults.push(vault);

        emit LqBidderVaultCreated(vault, msg.sender, salt);
    }

    function allLqBidderVaultsLength() external view returns (uint256) {
        return allLqBidderVaults.length;
    }
}
