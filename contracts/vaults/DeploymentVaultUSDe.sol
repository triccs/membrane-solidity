// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DeploymentVaultBase} from "./DeploymentVaultBase.sol";
import {IStakedUsdeMinimal} from "../interfaces/IStakedUsdeMinimal.sol";

/// @title  DeploymentVaultUSDe
/// @notice DeploymentVault variant staking USDe into Ethena's sUSDe
///         (§11.8.1). sUSDe is ERC-4626 PLUS a cooldown regime: while
///         `cooldownDuration() > 0`, direct withdraw/redeem revert and
///         exits go `cooldownShares → wait → unstake`. Under cooldown the
///         venue reads as ILLIQUID (`_venueLiquid() == 0`) — recall and
///         withdrawals degrade to buffer-only, with no special-casing —
///         and divest walks the cooldown path via the two cranks below.
/// @dev    L0: `IStakedUsdeMinimal` is a hand-declared boundary — pinned
///         selectors + fork conformance are mandatory.
contract DeploymentVaultUSDe is DeploymentVaultBase {
    IStakedUsdeMinimal public sUsde;

    /// @notice USDe value sitting in an active unstake cooldown.
    uint256 public coolingAssets;
    uint64 public cooldownStartedAt;

    error VenueAssetMismatch(address venueAsset, address vaultAsset);
    error NothingCooling();

    event CooldownStarted(uint256 shares, uint256 assets);
    event Unstaked(uint256 received);

    constructor() {
        _disableInitializers();
    }

    function initialize(CoreParams calldata p, bytes calldata venueData) external initializer {
        __DeploymentVaultBase_init(p);
        address sUsde_ = abi.decode(venueData, (address));
        if (sUsde_ == address(0)) revert ZeroAddress();
        address vAsset = IStakedUsdeMinimal(sUsde_).asset();
        if (vAsset != p.asset) revert VenueAssetMismatch(vAsset, p.asset);
        sUsde = IStakedUsdeMinimal(sUsde_);
    }

    // =================================================================
    // Cooldown cranks (divest path while cooldownDuration() > 0)
    // =================================================================

    /// @notice Permissionless once divested (owner anytime): start the
    ///         cooldown on the vault's entire sUSDe position.
    function startCooldown() external nonReentrant {
        if (msg.sender != owner() && !divested) revert NotDivested();
        uint256 shares = sUsde.balanceOf(address(this));
        if (shares == 0) revert NothingCooling();
        uint256 assets = sUsde.cooldownShares(shares);
        coolingAssets += assets;
        cooldownStartedAt = uint64(block.timestamp);
        emit CooldownStarted(shares, assets);
        _checkInvariants();
    }

    /// @notice Permissionless: claim cooled-down USDe back to idle.
    function claimUnstake() external nonReentrant {
        if (coolingAssets == 0) revert NothingCooling();
        uint256 pre = IERC20(asset()).balanceOf(address(this));
        sUsde.unstake(address(this));
        uint256 received = IERC20(asset()).balanceOf(address(this)) - pre;
        idleLedger += received;
        coolingAssets = 0;
        emit Unstaked(received);
        _checkInvariants();
    }

    // =================================================================
    // Venue hooks
    // =================================================================

    function _venueDeposit(uint256 amount) internal override {
        try sUsde.deposit(amount, address(this)) {} catch {}
    }

    function _venueWithdraw(uint256 amount) internal override returns (uint256 received) {
        uint256 liquid = _venueLiquid();
        if (amount > liquid) amount = liquid;
        if (amount == 0) return 0; // cooldown regime: buffer-only
        uint256 pre = IERC20(asset()).balanceOf(address(this));
        try sUsde.withdraw(amount, address(this), address(this)) {} catch {}
        received = IERC20(asset()).balanceOf(address(this)) - pre;
    }

    function _venueLiquid() internal view override returns (uint256) {
        if (sUsde.cooldownDuration() > 0) return 0;
        uint256 maxW = sUsde.maxWithdraw(address(this));
        uint256 held = sUsde.previewRedeem(sUsde.balanceOf(address(this)));
        return maxW < held ? maxW : held;
    }

    function _venueTotal() internal view override returns (uint256) {
        return sUsde.previewRedeem(sUsde.balanceOf(address(this))) + coolingAssets;
    }

    function _venueSpender() internal view override returns (address) {
        return address(sUsde);
    }

    function _venueDepositCapacity() internal view override returns (uint256) {
        try sUsde.maxDeposit(address(this)) returns (uint256 cap) {
            return cap;
        } catch {
            return 0;
        }
    }

    /// @dev Variant storage gap.
    uint256[47] private __gapVariant;
}
