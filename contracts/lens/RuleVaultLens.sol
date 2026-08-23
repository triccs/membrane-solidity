// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

/// @title  ILqBidderVaultLensViews
/// @notice Minimal read slice of
///         `contracts/vaults/rulevaults/LqBidderVault.sol`. `effectiveTiers`
///         (self-used by the `elect()` crank, so it stays on-chain) is the
///         adaptive ladder this lens derives the sale floor from; the three
///         immutables are the tranche key `trancheShares` re-serves.
interface ILqBidderVaultLensViews {
    function effectiveTiers() external view returns (uint256[] memory);
    function transmuter() external view returns (address);
    function trancheAsset() external view returns (bytes32);
    function junior() external view returns (bool);
}

/// @title  ITransmuterTrancheLensViews
/// @notice Minimal read slice of `contracts/Transmuter.sol`. `userTranches` is
///         the public per-(user, asset, junior) share-balance mapping
///         (Transmuter.sol:280).
interface ITransmuterTrancheLensViews {
    function userTranches(address user, bytes32 asset, bool junior) external view returns (uint256);
}

/// @title  IRotationStrategistLensViews
/// @notice Minimal read slice of
///         `contracts/vaults/rulevaults/RotationStrategist.sol` — the public
///         fields behind the retired `performance()` view
///         (RotationStrategist.sol:43-76).
interface IRotationStrategistLensViews {
    function vault() external view returns (address);
    function inception() external view returns (uint64);
    function inceptionSharePrice() external view returns (uint256);
    function highWaterSharePrice() external view returns (uint256);
    function lastRotate() external view returns (uint64);
    function rotateCount() external view returns (uint64);
}

/// @title  RuleVaultLens
/// @notice PORT-ONLY read-only aggregator for the rule-vault layer
///         (LqBidderVault + RotationStrategist). Re-serves, via `eth_call`,
///         the display views moved OUT of the rule-vault contracts
///         (docs/LENS-MIGRATION-MAP.md, wave 1): `saleFloorFor`,
///         `trancheShares`, `performance`. Bytes removed from LqBidderVault
///         count DOUBLE — LqBidderDeployer embeds its full creation code.
/// @dev    PORT-ONLY frontend read surface — no Rust counterpart; excluded
///         from parity audits. Stateless; every function takes its target
///         per-call (the FrontendLens `managerSkin(disco, ...)` convention).
///         Mechanism code must NEVER depend on this contract.
contract RuleVaultLens {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 365 days;

    // -----------------------------------------------------------------
    // LqBidderVault
    // -----------------------------------------------------------------

    /// @notice Minimum CDT `vault` will accept for a sale valued at
    ///         `oracleValueCdt`: `value · 100 / (100 + L)` with `L` the lowest
    ///         non-zero rung of the effective ladder. Re-serve of the retired
    ///         `LqBidderVault.saleFloorFor` (`_attemptSale` re-derives the
    ///         same formula inline on-chain). `L == 0` (no profitable tier)
    ///         degenerates to a zero-slippage floor, exactly as before.
    function saleFloorFor(address vault, uint256 oracleValueCdt) external view returns (uint256) {
        uint256[] memory eff = ILqBidderVaultLensViews(vault).effectiveTiers();
        uint256 lowest = 0;
        for (uint256 i = 0; i < eff.length; i++) {
            if (eff[i] != 0 && (lowest == 0 || eff[i] < lowest)) lowest = eff[i];
        }
        return Math.mulDiv(oracleValueCdt, 100, 100 + lowest);
    }

    /// @notice `vault`'s tranche share balance on the Transmuter. Re-serve of
    ///         the retired `LqBidderVault.trancheShares` (a convenience
    ///         wrapper over the public `userTranches` mapping).
    function trancheShares(address vault) external view returns (uint256) {
        ILqBidderVaultLensViews v = ILqBidderVaultLensViews(vault);
        return ITransmuterTrancheLensViews(v.transmuter()).userTranches(
            vault, v.trancheAsset(), v.junior()
        );
    }

    // -----------------------------------------------------------------
    // RotationStrategist
    // -----------------------------------------------------------------

    /// @notice Mirrors the retired `RotationStrategist.Performance` struct
    ///         (HP-57), field-for-field.
    struct Performance {
        uint256 netRealizedApyWad; // annualized vault share-price growth
        uint256 drawdownWad; // decline from the share-price high-water
        uint64 lastRotate;
        uint64 rotateCount;
        uint256 currentSharePrice;
    }

    /// @notice Net-realized performance of `strategist`'s vault. Re-serve of
    ///         the retired `RotationStrategist.performance`: share price via
    ///         `convertToAssets(1e18)` (0 on a reverting vault, never
    ///         over-states), APY from the inception baseline, drawdown from
    ///         the high-water mark.
    function performance(address strategist) external view returns (Performance memory p) {
        IRotationStrategistLensViews r = IRotationStrategistLensViews(strategist);
        uint256 sp = _sharePrice(r.vault());
        p.currentSharePrice = sp;
        p.lastRotate = r.lastRotate();
        p.rotateCount = r.rotateCount();

        uint256 elapsed = block.timestamp - r.inception();
        uint256 basis = r.inceptionSharePrice();
        if (elapsed > 0 && basis > 0 && sp > basis) {
            uint256 growth = ((sp - basis) * WAD) / basis;
            p.netRealizedApyWad = (growth * YEAR) / elapsed;
        }
        uint256 hw = r.highWaterSharePrice();
        if (hw > 0 && sp < hw) {
            p.drawdownWad = ((hw - sp) * WAD) / hw;
        }
    }

    /// @dev Vault share rate: assets per 1e18 shares. 0 on a reverting vault
    ///      (mirrors `RotationStrategist._vaultSharePrice`). The `code.length`
    ///      pre-check is LOAD-BEARING (house convention, FrontendLens.sol:581):
    ///      a staticcall to a code-less address succeeds with empty returndata
    ///      and the decode reverts in THIS frame, outside the catch.
    function _sharePrice(address vault) internal view returns (uint256) {
        if (vault.code.length == 0) return 0;
        try IERC4626(vault).convertToAssets(WAD) returns (uint256 v) {
            return v;
        } catch {
            return 0;
        }
    }
}
