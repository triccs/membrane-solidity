// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Adapter4626Base} from "./Adapter4626Base.sol";
import {IERC4626Rate, IERC20Decimals} from "../interfaces/IERC4626Rate.sol";
import {MembraneMath} from "../lib/Math.sol";

/// @title  Erc4626UnwrapAdapter
/// @notice Concrete `Adapter4626Base` for a standard ERC-4626 yield vault
///         (sUSDS, syrupUSDC, scrvUSD, …). The share rate is
///         `convertToAssets(1 share)` normalised to 1e18 underlying-per-share;
///         the realizability probe compares it against `previewRedeem(1 share)`.
/// @dev    All params immutable via the constructor. `vault`, `shareUnit`,
///         `underlyingUnit` are set BEFORE `_initAnchor()` is called (last line
///         of the constructor) so the base's virtual rate read sees them.
contract Erc4626UnwrapAdapter is Adapter4626Base {
    /// @notice The ERC-4626 vault priced by this adapter.
    IERC4626Rate public immutable vault;

    /// @notice `10**vaultDecimals` — one whole share, in share base units.
    uint256 public immutable shareUnit;

    /// @notice `10**underlyingDecimals` — one whole underlying, in token units.
    uint256 public immutable underlyingUnit;

    error VaultConfigInvalid();

    constructor(
        address oracle_,
        address vault_,
        bytes32 underlyingDenom_,
        uint256 maxYieldPerSecondWad_,
        uint256 redeemDivergenceToleranceWad_
    ) Adapter4626Base(oracle_, underlyingDenom_, maxYieldPerSecondWad_, redeemDivergenceToleranceWad_) {
        if (vault_ == address(0)) revert VaultConfigInvalid();
        IERC4626Rate v = IERC4626Rate(vault_);
        vault = v;

        uint8 vDec = v.decimals();
        address underlying = v.asset();
        if (underlying == address(0)) revert VaultConfigInvalid();
        uint8 uDec = IERC20Decimals(underlying).decimals();

        shareUnit = 10 ** uint256(vDec);
        underlyingUnit = 10 ** uint256(uDec);

        // Explicit first-observation init — MUST be last (immutables above are
        // now readable by the virtual `_readRawRateWad`).
        _initAnchor();
    }

    /// @inheritdoc Adapter4626Base
    /// @dev rate = convertToAssets(1 share) × 1e18 / (1 underlying unit).
    function _readRawRateWad() internal view override returns (uint256 rate, bool ok) {
        try vault.convertToAssets(shareUnit) returns (uint256 assets) {
            if (assets == 0) return (0, false);
            return (MembraneMath.mulRatio(assets, ONE, underlyingUnit), true);
        } catch {
            return (0, false);
        }
    }

    /// @inheritdoc Adapter4626Base
    /// @dev previewRedeem(1 share) must be callable and within
    ///      `redeemDivergenceToleranceWad` of
    ///      convertToAssets(1 share). Both quoted in underlying token units, so
    ///      the deviation is unit-consistent without re-normalising.
    function _probeRealizable() internal view override returns (bool) {
        uint256 quoted;
        try vault.convertToAssets(shareUnit) returns (uint256 a) {
            if (a == 0) return false;
            quoted = a;
        } catch {
            return false;
        }
        try vault.previewRedeem(shareUnit) returns (uint256 realizable) {
            if (realizable == 0) return false;
            uint256 diff = realizable > quoted ? realizable - quoted : quoted - realizable;
            uint256 dev = MembraneMath.mulRatio(diff, ONE, quoted);
            return dev <= redeemDivergenceToleranceWad;
        } catch {
            return false;
        }
    }
}
