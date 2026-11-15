// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

import {TrancheVault} from "./vaults/TrancheVault.sol";
import {IShareTimeLedger} from "./interfaces/IShareTimeLedger.sol";

/// @title  TrancheVaultFactory
/// @notice CREATE2 factory for the `TrancheVault` family template (S6, the FINAL
///         stage of the wrapped-family consolidation, doc §6) — the exact
///         `DiscoVaultFactory`/`VenueVaultFactory` shape over the third template.
///         Standalone rather than folded into `RuleVaultFactory` (which is a few
///         hundred bytes from EIP-170 and cannot absorb another embedded init
///         code); the registry accepts multiple approved factories
///         (`CuratorRegistry.addFactory`), so a per-template factory is the
///         composable unit. PORT-ONLY.
///
///         Constructor-based, not clone/UUPS, for the same reason as its
///         siblings: all wiring is immutable, CREATE2 pins the audited template
///         bytecode, and there is no post-deploy state to probe.
/// @dev    `isFactoryVault` is the alias the committed
///         `CuratorRegistry.IFactoryView` getter consumes.
contract TrancheVaultFactory {
    /// @notice External implementation keeps history logic out of every
    ///         TrancheVault's creation code. Each vault receives one
    ///         deterministic EIP-1167 clone.
    address public immutable shareHistoryImplementation;

    /// @notice Recognition set — true iff `vault` was minted by this factory.
    mapping(address => bool) public isTrancheVault;
    mapping(address => address) public shareHistoryOf;

    /// @notice Enumerable listing of every minted vault.
    address[] public allVaults;

    error DeployFailed();
    error InvalidImplementation(address implementation);

    event TrancheVaultCreated(
        address indexed vault, address indexed creator, bytes32 indexed salt, TrancheVault.CoreParams params
    );

    constructor(address shareHistoryImplementation_) {
        if (shareHistoryImplementation_.code.length == 0) {
            revert InvalidImplementation(shareHistoryImplementation_);
        }
        shareHistoryImplementation = shareHistoryImplementation_;
    }

    /// @notice Deterministically deploy a `TrancheVault` from `params` at `salt`
    ///         (CREATE2), record recognition, and emit the full constructor
    ///         args. Permissionless — the template code is audited and immutable,
    ///         so instantiation carries no protocol authority.
    function createTrancheVault(TrancheVault.CoreParams calldata params, bytes32 salt)
        external
        returns (address vault)
    {
        vault = address(new TrancheVault{salt: salt}(params));
        if (vault == address(0)) revert DeployFailed();

        bytes32 historySalt = _historySalt(vault);
        address history = Clones.cloneDeterministic(shareHistoryImplementation, historySalt);
        IShareTimeLedger(history).initialize(vault);
        shareHistoryOf[vault] = history;
        TrancheVault(vault).setShareHistory(history);

        isTrancheVault[vault] = true;
        allVaults.push(vault);

        emit TrancheVaultCreated(vault, msg.sender, salt, params);
    }

    /// @notice Alias consumed by `CuratorRegistry.IFactoryView`.
    function isFactoryVault(address vault) external view returns (bool) {
        return isTrancheVault[vault];
    }

    /// @notice Counterfactual address for `(params, salt)` — init-code hash binds
    ///         the audited template bytecode + the exact args.
    function predictTrancheVault(TrancheVault.CoreParams calldata params, bytes32 salt)
        external
        view
        returns (address)
    {
        bytes32 initCodeHash = keccak256(abi.encodePacked(type(TrancheVault).creationCode, abi.encode(params)));
        return Create2.computeAddress(salt, initCodeHash, address(this));
    }

    function allVaultsLength() external view returns (uint256) {
        return allVaults.length;
    }

    function predictShareHistory(address vault) external view returns (address) {
        return Clones.predictDeterministicAddress(shareHistoryImplementation, _historySalt(vault), address(this));
    }

    function _historySalt(address vault) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("TRANCHE_SHARE_HISTORY_V1", vault));
    }
}
