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
    /// @notice Cooldown duration captured AT START (packs with
    ///         `cooldownStartedAt`), so `pendingUnstake` ETAs survive an
    ///         Ethena-governance change to the live `cooldownDuration()`.
    uint24 public cooldownDurationSnapshot;

    error VenueAssetMismatch(address venueAsset, address vaultAsset);
    error NothingCooling();
    /// @dev A cooldown batch is already in flight. Ethena RESETS the unlock
    ///      for the WHOLE accumulated amount on every `cooldownShares`, so a
    ///      second start would delay capital already waiting — refuse it.
    error AlreadyCooling();

    event CooldownStarted(uint256 shares, uint256 assets);
    event Unstaked(uint256 received);
    /// @notice ABI-additive companion to `CooldownStarted` carrying the
    ///         timestamps indexers need (existing events kept unchanged).
    event CooldownScheduled(uint256 assets, uint64 startedAt, uint64 unlockAt);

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
    /// @dev    Kept gated even though the withdrawal path now AUTO-starts the
    ///         cooldown on shortfall (`_onBufferShortfall`, the permissionless
    ///         no-owner-gate route the ruling asks for). This explicit crank
    ///         stays owner/divested-gated so its behaviour and tests are
    ///         unchanged; the `AlreadyCooling` guard closes the clock-reset
    ///         vector that fresh post-cooldown deposits would otherwise open.
    function startCooldown() external nonReentrant {
        if (msg.sender != owner() && !divested) revert NotDivested();
        uint256 shares = sUsde.balanceOf(address(this));
        if (shares == 0) revert NothingCooling();
        if (coolingAssets != 0) revert AlreadyCooling();
        uint256 assets = sUsde.cooldownShares(shares);
        // No `_checkInvariants()`: this crank moves sUSDe shares into cooling
        // and touches no CDT ledger/balance, so no checked invariant can move.
        _recordCooldown(shares, assets, sUsde.cooldownDuration());
    }

    /// @dev Shared cooldown bookkeeping. `dur` is the live cooldown duration,
    ///      snapshotted so ETAs stay stable against later Ethena-governance
    ///      changes.
    function _recordCooldown(uint256 shares, uint256 assets, uint24 dur) private {
        coolingAssets += assets;
        uint64 startedAt = uint64(block.timestamp);
        cooldownStartedAt = startedAt;
        cooldownDurationSnapshot = dur;
        emit CooldownStarted(shares, assets);
        emit CooldownScheduled(assets, startedAt, startedAt + dur);
    }

    /// @dev AUTOSTART (owner ruling): when a withdrawal's buffer refill finds
    ///      the venue illiquid (cooldown regime on), kick off the unstake in
    ///      the same tx. Best-effort — every precondition degrades to a NO-OP
    ///      (already cooling = clock-reset guard, regime off, nothing staked),
    ///      and the only revert source (`cooldownShares`) is try/caught, so the
    ///      user's withdrawal is never reverted.
    function _onBufferShortfall(uint256) internal override {
        if (coolingAssets != 0) return; // clock-reset guard (AlreadyCooling)
        uint24 dur = sUsde.cooldownDuration();
        if (dur == 0) return; // regime off: nothing to do
        uint256 shares = sUsde.balanceOf(address(this));
        if (shares == 0) return;
        try sUsde.cooldownShares(shares) returns (uint256 assets) {
            _recordCooldown(shares, assets, dur);
        } catch {}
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

    /// @dev USDe value of the still-STAKED sUSDe position (excludes cooling).
    ///      Shared by `_venueLiquid`, `_venueTotal` and `strandedAssets`.
    function _stakedAssets() private view returns (uint256) {
        return sUsde.previewRedeem(sUsde.balanceOf(address(this)));
    }

    function _venueLiquid() internal view override returns (uint256) {
        if (sUsde.cooldownDuration() > 0) return 0;
        uint256 maxW = sUsde.maxWithdraw(address(this));
        uint256 held = _stakedAssets();
        return maxW < held ? maxW : held;
    }

    function _venueTotal() internal view override returns (uint256) {
        return _stakedAssets() + coolingAssets;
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

    // =================================================================
    // Visibility (additive views — the 3-band withdrawal-capacity UI)
    // =================================================================

    /// @notice The in-flight unstake, if any. `amount` is the USDe cooling,
    ///         `unlockAt` its ETA from the START-time duration snapshot, and
    ///         `claimable` whether `claimUnstake` would succeed now (true once
    ///         the timer elapses OR the venue-wide cooldown regime is off).
    function pendingUnstake()
        external
        view
        returns (uint256 amount, uint256 unlockAt, bool claimable)
    {
        amount = coolingAssets;
        if (amount == 0) return (0, 0, false);
        unlockAt = uint256(cooldownStartedAt) + cooldownDurationSnapshot;
        claimable = block.timestamp >= unlockAt || sUsde.cooldownDuration() == 0;
    }

    /// @notice sUSDe-side capital that is NOT yet cooling — the still-staked
    ///         position (`previewRedeem(balanceOf)`), excluding `coolingAssets`.
    ///         Under the cooldown regime this is the capital a withdrawal has
    ///         not yet auto-started (trends to 0 given A1); with the regime off
    ///         the same figure is liquid, read separately via `_venueLiquid`
    ///         for the 3-band UI.
    function strandedAssets() external view returns (uint256) {
        return _stakedAssets();
    }

    /// @dev Variant storage gap. `cooldownDurationSnapshot` packs into the
    ///      `cooldownStartedAt` slot, so the gap is unchanged.
    uint256[47] private __gapVariant;
}
