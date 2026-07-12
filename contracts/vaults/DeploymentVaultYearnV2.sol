// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DeploymentVaultBase} from "./DeploymentVaultBase.sol";
import {IYearnV2VaultMinimal} from "../interfaces/IYearnV2VaultMinimal.sol";

/// @title  DeploymentVaultYearnV2
/// @notice DeploymentVault variant over a Yearn V2 vault (§11.8.1). Yearn
///         V2 is share-denominated (NOT 4626): value = shares ×
///         `pricePerShare` / 10^decimals, and withdrawals convert the
///         requested underlying amount into shares (rounded UP, capped).
///
///         Liquidity is read conservatively as the yVault's IDLE funds
///         (`underlying.balanceOf(yVault)`): withdrawing beyond idle
///         forces strategy unwinds with potential loss — the same
///         philosophy as the Aave reserve-liquidity read. Recall and
///         `maxWithdraw` therefore degrade to buffer+idle when the yVault
///         is fully deployed into strategies.
/// @dev    Yearn V3 vaults ARE ERC-4626 — use `DeploymentVault4626`
///         (implId "erc4626") for those; this variant (implId "yearn-v2")
///         is only for the Vyper V2 API. L0: `IYearnV2VaultMinimal` is a
///         hand-declared boundary — pinned selectors + fork conformance
///         are mandatory gates.
contract DeploymentVaultYearnV2 is DeploymentVaultBase {
    IYearnV2VaultMinimal public yVault;

    /// @notice 10 ** yVault.decimals() — pricePerShare scale, cached.
    uint256 public ppsScale;

    error VenueAssetMismatch(address venueAsset, address vaultAsset);

    constructor() {
        _disableInitializers();
    }

    function initialize(CoreParams calldata p, bytes calldata venueData) external initializer {
        __DeploymentVaultBase_init(p);
        address yVault_ = abi.decode(venueData, (address));
        if (yVault_ == address(0)) revert ZeroAddress();
        address want = IYearnV2VaultMinimal(yVault_).token();
        if (want != p.asset) revert VenueAssetMismatch(want, p.asset);
        yVault = IYearnV2VaultMinimal(yVault_);
        ppsScale = 10 ** IYearnV2VaultMinimal(yVault_).decimals();
    }

    // =================================================================
    // Venue hooks
    // =================================================================

    function _venueDeposit(uint256 amount) internal override {
        // Deposit-limit races degrade to leave-idle (the base
        // balance-deltas the ledger either way).
        try yVault.deposit(amount) {} catch {}
    }

    function _venueWithdraw(uint256 amount) internal override returns (uint256 received) {
        uint256 liquid = _venueLiquid();
        if (amount > liquid) amount = liquid;
        if (amount == 0) return 0;
        uint256 pps = yVault.pricePerShare();
        if (pps == 0) return 0;
        // Underlying → shares, rounded UP (never under-withdraw), capped
        // at our share balance. Delivery is balance-delta measured.
        uint256 shares = (amount * ppsScale + pps - 1) / pps;
        uint256 bal = yVault.balanceOf(address(this));
        if (shares > bal) shares = bal;
        if (shares == 0) return 0;
        uint256 pre = IERC20(asset()).balanceOf(address(this));
        try yVault.withdraw(shares, address(this)) {} catch {}
        received = IERC20(asset()).balanceOf(address(this)) - pre;
    }

    function _venueLiquid() internal view override returns (uint256) {
        // Conservative: only the yVault's idle underlying is loss-free
        // liquid; beyond that, withdrawals unwind strategies.
        uint256 position = _venueTotal();
        uint256 idle = IERC20(asset()).balanceOf(address(yVault));
        return position < idle ? position : idle;
    }

    function _venueTotal() internal view override returns (uint256) {
        return (yVault.balanceOf(address(this)) * yVault.pricePerShare()) / ppsScale;
    }

    function _venueSpender() internal view override returns (address) {
        return address(yVault);
    }

    function _venueDepositCapacity() internal view override returns (uint256) {
        try yVault.availableDepositLimit() returns (uint256 cap) {
            return cap;
        } catch {
            return 0; // fail-closed, same as the 4626 variant
        }
    }

    /// @dev Variant storage gap.
    uint256[47] private __gapVariant;
}
