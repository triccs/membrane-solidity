// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

/// @title  UpgradeDelay
/// @notice UUPS upgrade gate for creator-owned DeploymentVaults:
///         announce → 2-day delay → execute, with a one-way
///         `renounceUpgrade()` that makes the vault permanently immutable.
/// @dev    Spec: specs/AUTONOMOUS_COLLATERAL.md §11.8.1. The delay is the
///         depositor-protection half of the trust model: withdrawals are
///         NEVER pausable, so any depositor who distrusts an announced
///         implementation has the full window to exit before it can
///         execute. A cancelled or replaced announcement restarts the
///         clock.
abstract contract UpgradeDelay is Initializable, UUPSUpgradeable, OwnableUpgradeable {
    /// @notice Announce→execute delay. Constant (not owner-tunable): a
    ///         tunable delay would let a hostile owner shrink the exit
    ///         window in the same breath as a hostile upgrade.
    uint256 public constant UPGRADE_DELAY = 2 days;

    address public pendingImplementation;
    uint64 public upgradeExecutableAt;
    bool public upgradesRenounced;

    event UpgradeAnnounced(address indexed implementation, uint64 executableAt);
    event UpgradeCancelled(address indexed implementation);
    event UpgradesRenounced();

    error UpgradesDisabled();
    error UpgradeNotAnnounced();
    error UpgradeDelayNotElapsed(uint64 executableAt);
    error ZeroImplementation();

    // solhint-disable-next-line func-name-mixedcase
    function __UpgradeDelay_init(address owner_) internal onlyInitializing {
        __Ownable_init(owner_);
        // UUPSUpgradeable (OZ v5) is stateless — no initializer to call.
    }

    /// @notice Owner: announce `implementation` as the upgrade target.
    ///         Re-announcing (same or different target) restarts the clock.
    function announceUpgrade(address implementation) external onlyOwner {
        if (upgradesRenounced) revert UpgradesDisabled();
        if (implementation == address(0)) revert ZeroImplementation();
        pendingImplementation = implementation;
        upgradeExecutableAt = uint64(block.timestamp + UPGRADE_DELAY);
        emit UpgradeAnnounced(implementation, upgradeExecutableAt);
    }

    /// @notice Owner: withdraw the pending announcement.
    function cancelUpgrade() external onlyOwner {
        emit UpgradeCancelled(pendingImplementation);
        delete pendingImplementation;
        delete upgradeExecutableAt;
    }

    /// @notice Owner: PERMANENTLY disable upgrades — the vault becomes
    ///         immutable at the current implementation. One-way.
    function renounceUpgrade() external onlyOwner {
        upgradesRenounced = true;
        delete pendingImplementation;
        delete upgradeExecutableAt;
        emit UpgradesRenounced();
    }

    /// @dev UUPS hook: only the announced implementation, only after the
    ///      delay, never after renounce. Consumes the announcement so a
    ///      single announce authorizes exactly one upgrade.
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {
        if (upgradesRenounced) revert UpgradesDisabled();
        address pending = pendingImplementation;
        if (pending == address(0) || newImplementation != pending) {
            revert UpgradeNotAnnounced();
        }
        if (block.timestamp < upgradeExecutableAt) {
            revert UpgradeDelayNotElapsed(upgradeExecutableAt);
        }
        delete pendingImplementation;
        delete upgradeExecutableAt;
    }

    /// @dev Reserved storage gap (upgradeable base).
    uint256[46] private __gap;
}
