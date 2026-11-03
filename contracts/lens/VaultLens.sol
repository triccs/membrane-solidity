// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {DecimalNormalizer} from "../lib/DecimalNormalizer.sol";

import {IStakedUsdeMinimal} from "../interfaces/IStakedUsdeMinimal.sol";

/// @title  IDeploymentVaultLensViews
/// @notice Minimal read slice of `contracts/vaults/DeploymentVaultBase.sol`
///         shared by every concrete DeploymentVault variant. `checkpointAt`
///         (DeploymentVaultBase.sol:788) is the minimal accessor for the
///         internal checkpoint ring buffer; `checkpointHead`/`checkpointCount`
///         (DeploymentVaultBase.sol:111-112) are its cursor. `convertToAssets`
///         and `balanceOf` are the inherited OZ ERC-4626/ERC-20 surface.
interface IDeploymentVaultLensViews {
    function checkpointHead() external view returns (uint256);
    function checkpointCount() external view returns (uint256);
    function checkpointAt(uint256 i) external view returns (uint192 rate, uint64 timestamp);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
}

/// @title  ICuratorVaultLensViews
/// @notice Minimal read slice of `contracts/vaults/CuratorVault.sol` for the
///         lender capacity + protocol-payment panels. `withdrawQueueLength`
///         is the `.length` companion the public `withdrawQueue` array getter
///         lacks (added alongside this lens); `lastSettledAssets` is the
///         HP-30/34 realized-gain snapshot baseline (CuratorVault.sol:175).
interface ICuratorVaultLensViews {
    function assetDecimals() external view returns (uint8);
    function totalAssets() external view returns (uint256);
    function instantLiquidity() external view returns (uint256);
    function lastSettledAssets() external view returns (uint256);
    function owedProtocol() external view returns (uint256);
    function registry() external view returns (address);
    function withdrawQueue(uint256 i) external view returns (address venue);
    function withdrawQueueLength() external view returns (uint256);
}

/// @title  ICuratorRegistryRateViews
/// @notice Minimal read slice of `contracts/CuratorRegistry.sol`.
///         `aprAllowance` includes the stored allowance and the live elapsed
///         segment under the current declared APR and tracked AUM.
interface ICuratorRegistryRateViews {
    function aprAllowance(address vault) external view returns (uint256 allowance);
}

/// @title  IUsdeCoolingViews
/// @notice Minimal read slice of `contracts/vaults/DeploymentVaultUSDe.sol`'s
///         cooldown bookkeeping (DeploymentVaultUSDe.sol:20-28). These are the
///         raw public fields behind the retired `pendingUnstake()` /
///         `strandedAssets()` views, which this lens re-serves.
interface IUsdeCoolingViews {
    function sUsde() external view returns (IStakedUsdeMinimal);
    function coolingAssets() external view returns (uint256);
    function cooldownStartedAt() external view returns (uint64);
    function cooldownDurationSnapshot() external view returns (uint24);
}

/// @title  VaultLens
/// @notice PORT-ONLY read-only aggregator for the vault layer (CuratorVault +
///         DeploymentVault family). Re-serves, via `eth_call`, the display
///         views moved OUT of the size-constrained vault contracts
///         (docs/LENS-MIGRATION-MAP.md, wave 1): `realizedApr`, `userDeposit`,
///         `pendingProtocolPayment`, `liquidityBands`, `pendingUnstake`,
///         `strandedAssets`.
/// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
///         from parity audits (same treatment as FrontendLens). This contract:
///           - holds NO state at all (every function takes its target
///             per-call, the `managerSkin(disco, ...)` convention),
///           - makes NO privileged / state-mutating external calls,
///           - invents NO parallel registry — it reads the canonical public
///             fields on the vaults themselves.
///         Mechanism code must NEVER depend on this contract.
contract VaultLens {
    using Math for uint256;

    /// @dev Mirrors `DeploymentVaultBase.MAX_CHECKPOINTS`
    ///      (DeploymentVaultBase.sol:69). An `internal constant` there, so it
    ///      cannot be read over ABI; a vault version that changes the ring
    ///      size needs a fresh lens deploy (lenses are redeployable by
    ///      design — mechanism contracts are not).
    uint256 internal constant MAX_CHECKPOINTS = 96;

    // -----------------------------------------------------------------
    // DeploymentVault family (any variant)
    // -----------------------------------------------------------------

    /// @notice Annualized realized share-rate growth of `vault` over the
    ///         trailing `window` seconds, from its checkpoint ring buffer.
    ///         Exact re-serve of the retired `DeploymentVaultBase.realizedApr`
    ///         (same anchor selection, same rounding).
    /// @return apr      |Δrate| annualized, WAD.
    /// @return negative true when the share rate declined over the window.
    function realizedApr(address vault, uint256 window)
        external
        view
        returns (uint256 apr, bool negative)
    {
        IDeploymentVaultLensViews v = IDeploymentVaultLensViews(vault);
        uint256 count = v.checkpointCount();
        if (count == 0) return (0, false);
        uint256 nowRate = v.convertToAssets(1e18);
        uint256 cutoff = block.timestamp > window ? block.timestamp - window : 0;
        uint256 head = v.checkpointHead();
        // Walk backward to the oldest checkpoint inside the window.
        uint192 anchorRate;
        uint64 anchorTs;
        bool found = false;
        for (uint256 i = 0; i < count; i++) {
            (uint192 r, uint64 ts) = v.checkpointAt((head + MAX_CHECKPOINTS - 1 - i) % MAX_CHECKPOINTS);
            if (ts < cutoff) break;
            anchorRate = r;
            anchorTs = ts;
            found = true;
        }
        if (!found || anchorRate == 0 || block.timestamp == anchorTs) return (0, false);
        uint256 elapsed = block.timestamp - anchorTs;
        if (nowRate >= anchorRate) {
            apr = (nowRate - anchorRate).mulDiv(365 days * 1e18, uint256(anchorRate) * elapsed);
            negative = false;
        } else {
            apr = (uint256(anchorRate) - nowRate).mulDiv(365 days * 1e18, uint256(anchorRate) * elapsed);
            negative = true;
        }
    }

    /// @notice `user`'s position in `vault`: shares held and their current
    ///         deposit-token value. Re-serve of the retired
    ///         `DeploymentVaultBase.userDeposit`.
    function userDeposit(address vault, address user)
        external
        view
        returns (uint256 shares, uint256 depositTokenValue)
    {
        IDeploymentVaultLensViews v = IDeploymentVaultLensViews(vault);
        shares = v.balanceOf(user);
        depositTokenValue = v.convertToAssets(shares);
    }

    // -----------------------------------------------------------------
    // CuratorVault
    // -----------------------------------------------------------------

    /// @notice Recognized deposit-native protocol obligation, including arrears.
    ///         Existing arrears plus realized
    ///         gain capped by the time-segmented APR allowance. Re-serve of the
    ///         retired `CuratorVault.pendingProtocolPayment` (VIEW ONLY, for UIs —
    ///         never used for ranking). This is not a liquid-funded payment or
    ///         the CDT amount received after a deposit-asset swap.
    function pendingProtocolPayment(address vault) external view returns (uint256) {
        ICuratorVaultLensViews cv = ICuratorVaultLensViews(vault);
        uint256 ta = cv.totalAssets();
        uint256 settled = cv.lastSettledAssets();
        uint256 gain = ta > settled ? ta - settled : 0;
        uint256 allowance = ICuratorRegistryRateViews(cv.registry()).aprAllowance(vault);
        uint256 current;
        if (gain != 0) {
            allowance = DecimalNormalizer.fromCanonical(allowance, cv.assetDecimals(), Math.Rounding.Floor);
            current = gain < allowance ? gain : allowance;
        }
        uint256 arrears = cv.owedProtocol();
        return current > type(uint256).max - arrears ? type(uint256).max : arrears + current;
    }

    /// @notice Withdrawal-capacity bands for `vault` (HP-39 3-band UI).
    ///         Re-serve of the retired `CuratorVault.liquidityBands`:
    ///         - `instant`: shareholder-serveable this block, capped by
    ///           liability-net `totalAssets()`.
    ///         - `coolingWithEta`: Σ venue-wide cooling over the withdraw
    ///           queue — capital with a KNOWN unlock (e.g. sUSDe cooldown).
    ///         - `structurallyIlliquid`: the remainder, floored at 0.
    /// @dev    Cooling is read from each venue's public `coolingAssets` field
    ///         (the same figure the retired venue-side `pendingUnstake()`
    ///         reported). Venues lacking the field contribute 0 without
    ///         reverting. Venue-wide cooling can over-count when the vault is
    ///         one of several depositors; the illiquid band absorbs that.
    ///         Informational only — never used in accounting.
    function liquidityBands(address vault)
        external
        view
        returns (uint256 instant, uint256 coolingWithEta, uint256 structurallyIlliquid)
    {
        ICuratorVaultLensViews cv = ICuratorVaultLensViews(vault);
        uint256 ta = cv.totalAssets();
        uint256 grossInstant = cv.instantLiquidity();
        instant = grossInstant < ta ? grossInstant : ta;
        uint256 len = cv.withdrawQueueLength();
        for (uint256 i = 0; i < len; i++) {
            coolingWithEta += _venueCooling(cv.withdrawQueue(i));
        }
        uint256 accounted = instant > type(uint256).max - coolingWithEta
            ? type(uint256).max
            : instant + coolingWithEta;
        structurallyIlliquid = ta > accounted ? ta - accounted : 0;
    }

    /// @dev Per-venue cooling amount, revert-free. The `code.length` pre-check
    ///      is LOAD-BEARING (house convention, FrontendLens.sol:581): a
    ///      staticcall to a code-less address returns success with EMPTY
    ///      returndata and the ABI decode then reverts in THIS frame — OUTSIDE
    ///      the try/catch. A venue without the field reverts inside the call
    ///      frame and is caught.
    function _venueCooling(address venue) internal view returns (uint256) {
        if (venue.code.length == 0) return 0;
        try IUsdeCoolingViews(venue).coolingAssets() returns (uint256 c) {
            return c;
        } catch {
            return 0;
        }
    }

    // -----------------------------------------------------------------
    // DeploymentVaultUSDe
    // -----------------------------------------------------------------

    /// @notice The in-flight sUSDe unstake of `vault`, if any. Re-serve of the
    ///         retired `DeploymentVaultUSDe.pendingUnstake`: `amount` is the
    ///         USDe cooling, `unlockAt` its ETA from the START-time duration
    ///         snapshot, and `claimable` whether `claimUnstake` would succeed
    ///         now (timer elapsed OR the venue-wide cooldown regime is off).
    function pendingUnstake(address vault)
        external
        view
        returns (uint256 amount, uint256 unlockAt, bool claimable)
    {
        IUsdeCoolingViews u = IUsdeCoolingViews(vault);
        amount = u.coolingAssets();
        if (amount == 0) return (0, 0, false);
        unlockAt = uint256(u.cooldownStartedAt()) + u.cooldownDurationSnapshot();
        claimable = block.timestamp >= unlockAt || u.sUsde().cooldownDuration() == 0;
    }

    /// @notice sUSDe-side capital of `vault` that is NOT yet cooling — the
    ///         still-staked position, excluding `coolingAssets`. Re-serve of
    ///         the retired `DeploymentVaultUSDe.strandedAssets`
    ///         (`previewRedeem(balanceOf)` on the venue).
    function strandedAssets(address vault) external view returns (uint256) {
        IStakedUsdeMinimal s = IUsdeCoolingViews(vault).sUsde();
        return s.previewRedeem(s.balanceOf(vault));
    }
}
