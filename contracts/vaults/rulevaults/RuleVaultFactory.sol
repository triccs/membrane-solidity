// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CuratorVaultFactory} from "../../CuratorVaultFactory.sol";
import {LqBidderVault} from "./LqBidderVault.sol";

/// @title  LqBidderDeployer
/// @notice Holds the `LqBidderVault` creation bytecode so `RuleVaultFactory`
///         does not embed a template's init code. The inherited curator path
///         likewise reads its immutable init-code store. Splitting the
///         deploy keeps `RuleVaultFactory` under EIP-170. CREATE2 address is a
///         deterministic function of (this deployer, salt, params). PORT-ONLY.
contract LqBidderDeployer {
    function deploy(LqBidderVault.Params calldata params, bytes32 salt) external returns (address vault) {
        vault = address(new LqBidderVault{salt: salt}(params));
    }

    function predict(LqBidderVault.Params calldata params, bytes32 salt) external view returns (address) {
        bytes32 initCodeHash = keccak256(abi.encodePacked(type(LqBidderVault).creationCode, abi.encode(params)));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initCodeHash)))));
    }
}

/// @title  RuleVaultFactory  (W7 — factory recognition for rule vaults)
/// @notice A BEHAVIOR-PRESERVING SUPERSET of `CuratorVaultFactory`: it mints
///         the audited `CuratorVault` template exactly as the base factory does
///         (inherited stored-initcode CREATE2 path), AND mints the W7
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

    event LqBidderVaultCreated(address indexed vault, address indexed creator, bytes32 indexed salt);

    constructor(
        LqBidderDeployer lqDeployer_,
        address deploymentVaultFactory_,
        address curatorIncentiveFacet_,
        address initCodeStore_,
        address initCodeStoreTail_,
        address carryLedgerImplementation_,
        address bridgeRecoveryLedgerImplementation_,
        address keeperExecutionReserveLedgerImplementation_
    )
        CuratorVaultFactory(
            deploymentVaultFactory_,
            curatorIncentiveFacet_,
            initCodeStore_,
            initCodeStoreTail_,
            carryLedgerImplementation_,
            bridgeRecoveryLedgerImplementation_,
            keeperExecutionReserveLedgerImplementation_
        )
    {
        lqDeployer = lqDeployer_;
    }

    /// @notice Deterministically deploy an `LqBidderVault` (CREATE2 via the
    ///         split deployer), record it in the shared factory-recognition set
    ///         so `CuratorRegistry.list` accepts it, and enumerate it.
    ///         Permissionless — the template code is audited and immutable.
    function createLqBidderVault(LqBidderVault.Params calldata params, bytes32 salt) external returns (address vault) {
        // EIP-170: forward this call's ABI-encoded arguments to the split
        // deployer VERBATIM. `LqBidderDeployer.deploy(Params,bytes32)` has an
        // IDENTICAL parameter list, so `msg.data[4:]` is already a valid
        // argument encoding for it — while `lqDeployer.deploy(params, salt)`
        // made solc emit a full re-encoder for a `Params` struct with four
        // dynamic members (two strings, two uint256[]) to produce a
        // byte-identical result. Reverts are bubbled with their original data,
        // so a failing deploy is observationally unchanged.
        //
        // ⚠️ THE COUPLING, and what detects a break in it. `.selector` is typed,
        // so a RENAME cannot silently drift. What is NOT type-checked is the
        // ARGUMENT ENCODING: this assumes `createLqBidderVault`'s parameter list
        // and `LqBidderDeployer.deploy`'s are identical. Change either signature
        // alone and this still COMPILES while forwarding a garbled argument
        // block — the same arity/order-drift class the selector gate records as
        // SC-6, and one that gate cannot see through a raw `call`.
        // The detector is `test/RuleVaultFactory.t.sol`'s param-validation tests
        // (`RejectsZeroCdt`, `RejectsEmptyLadder`, `RejectsLadderLengthMismatch`):
        // they decode these params downstream, so a mis-encoding fails them.
        // That coverage is currently incidental — if those tests are ever
        // weakened, this forward loses its only guard.
        //
        // One deliberate behavioural difference: a CODE-LESS `lqDeployer` used to
        // revert on solc's extcodesize precheck; it now reverts inside
        // `abi.decode` on empty returndata. Both revert — only the error differs,
        // and `lqDeployer` is a constructor immutable exercised by both deploy sims.
        (bool ok, bytes memory ret) =
            address(lqDeployer).call(bytes.concat(LqBidderDeployer.deploy.selector, msg.data[4:]));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        vault = abi.decode(ret, (address));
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
