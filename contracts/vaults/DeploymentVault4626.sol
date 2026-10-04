// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DeploymentVaultBase} from "./DeploymentVaultBase.sol";
import {IExternalVenue4626} from "../interfaces/IExternalVenue4626.sol";
import {VenueAdmission} from "../lib/VenueAdmission.sol";

/// @title  DeploymentVault4626
/// @notice DeploymentVault variant over a generic EXTERNAL ERC-4626 yield
///         venue (§11.8.1). One immutable venue per vault instance.
/// @dev    L0: `IExternalVenue4626` is a hand-declared boundary — pinned
///         selectors + per-venue fork conformance are mandatory gates.
///         B2: the venue's `maxWithdraw` must be an honest liquidity read —
///         it IS the recall probe (`_venueLiquid`). Morpho Vault V2 hard-codes
///         it to 0 and is refused at initialize (`VenueAdmission`).
contract DeploymentVault4626 is DeploymentVaultBase {
    IExternalVenue4626 public venue;

    error VenueAssetMismatch(address venueAsset, address vaultAsset);
    error UnsupportedVenue(address venue);

    constructor() {
        _disableInitializers();
    }

    function initialize(CoreParams calldata p, bytes calldata venueData) external initializer {
        __DeploymentVaultBase_init(p);
        address venue_ = abi.decode(venueData, (address));
        if (venue_ == address(0)) revert ZeroAddress();
        // B2: refuse a venue whose `maxWithdraw` is hard-coded to 0. Today a
        // V2 venue also fails the factory's funded probe (`maxDeposit` == 0
        // ⇒ ERC4626ExceededMaxDeposit), but only by accident of the
        // `_venueDepositCapacity` override; this makes the refusal explicit.
        if (VenueAdmission.isMorphoVaultV2(venue_)) revert UnsupportedVenue(venue_);
        address vAsset = IExternalVenue4626(venue_).asset();
        if (vAsset != p.asset) revert VenueAssetMismatch(vAsset, p.asset);
        venue = IExternalVenue4626(venue_);
    }

    // =================================================================
    // Venue hooks
    // =================================================================

    function _venueDeposit(uint256 amount) internal override {
        // A venue-cap race must degrade to leave-idle, not revert the
        // user's deposit; the base balance-deltas the ledger either way.
        try venue.deposit(amount, address(this)) {} catch {}
    }

    function _venueWithdraw(uint256 amount) internal override returns (uint256 received) {
        uint256 liquid = _venueLiquid();
        if (amount > liquid) amount = liquid;
        if (amount == 0) return 0;
        uint256 pre = IERC20(asset()).balanceOf(address(this));
        try venue.withdraw(amount, address(this), address(this)) {} catch {}
        received = IERC20(asset()).balanceOf(address(this)) - pre;
    }

    function _venueLiquid() internal view override returns (uint256) {
        uint256 maxW = venue.maxWithdraw(address(this));
        uint256 held = venue.previewRedeem(venue.balanceOf(address(this)));
        return maxW < held ? maxW : held;
    }

    function _venueTotal() internal view override returns (uint256) {
        return venue.previewRedeem(venue.balanceOf(address(this)));
    }

    function _venueSpender() internal view override returns (address) {
        return address(venue);
    }

    function _venueDepositCapacity() internal view override returns (uint256) {
        // Respect the venue's own deposit cap.
        try venue.maxDeposit(address(this)) returns (uint256 cap) {
            return cap;
        } catch {
            return 0;
        }
    }

    /// @dev Variant storage gap.
    uint256[49] private __gapVariant;
}
