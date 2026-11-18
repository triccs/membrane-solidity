// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title  DecimalNormalizer
/// @notice REMEDIATION (Stream 1 / Phase O): tokens onboarded autonomously
///         may be 6/8/12/etc-decimal ERC20s. The protocol's internal math
///         is 18-decimal; this library normalizes external amounts onto
///         the canonical 18-decimal scale and back out at boundaries.
/// @dev    18-decimal tokens pass through unchanged. Decimal metadata is
///         accepted through 77, the largest base-10 exponent representable by
///         uint256. Conversions that divide require an explicit rounding
///         direction; conversions that multiply remain exact or revert on
///         overflow under Solidity 0.8 checked arithmetic.
library DecimalNormalizer {
    uint8 internal constant CANONICAL_DECIMALS = 18;
    uint8 internal constant MAX_DECIMALS = 77;

    error InvalidDecimals(uint8 decimals);

    /// @notice Absolute power-of-ten conversion factor for `decimalsT`.
    /// @dev Direction is intentionally not encoded in the factor. Callers must
    ///      retain `decimalsT` and use the conversion helpers below.
    function scale(uint8 decimalsT) internal pure returns (uint256) {
        if (decimalsT > MAX_DECIMALS) revert InvalidDecimals(decimalsT);
        uint8 delta = decimalsT > CANONICAL_DECIMALS ? decimalsT - CANONICAL_DECIMALS : CANONICAL_DECIMALS - decimalsT;
        return 10 ** uint256(delta);
    }

    /// @notice Convert a `decimalsT`-decimal amount to canonical 18-dec units.
    /// @dev    `decimalsT == 18` ⇒ identity (zero-cost branch).
    function toCanonical(uint256 amount, uint8 decimalsT) internal pure returns (uint256) {
        return toCanonical(amount, decimalsT, Math.Rounding.Floor);
    }

    /// @notice Convert native units to canonical units with explicit rounding.
    function toCanonical(uint256 amount, uint8 decimalsT, Math.Rounding rounding) internal pure returns (uint256) {
        if (decimalsT > MAX_DECIMALS) revert InvalidDecimals(decimalsT);
        if (decimalsT == CANONICAL_DECIMALS) return amount;
        if (decimalsT < CANONICAL_DECIMALS) {
            // [STEP DN-1: scale UP]
            // WHY: 1 unit at 6 decimals = 1e12 units at 18 decimals.
            // L9: the multiply is CHECKED (outside `unchecked`) so an overflow
            // reverts rather than silently wrapping — the prior code kept it
            // inside `unchecked`, contradicting its own "let 0.8 revert" comment.
            uint256 factor = 10 ** uint256(CANONICAL_DECIMALS - decimalsT);
            return amount * factor;
        }
        // [STEP DN-2: scale DOWN]
        // WHY: tokens >18 dec (unusual but legal). Integer division
        // truncates — acceptable because we control the boundary
        // (Disco / Collateral). Loss is at most 10^(d-18) - 1 raw units.
        uint256 down = 10 ** uint256(decimalsT - CANONICAL_DECIMALS);
        return Math.mulDiv(amount, 1, down, rounding);
    }

    /// @notice Inverse of `toCanonical` — back to native `decimalsT`-decimal.
    function fromCanonical(uint256 canonicalAmount, uint8 decimalsT) internal pure returns (uint256) {
        return fromCanonical(canonicalAmount, decimalsT, Math.Rounding.Floor);
    }

    /// @notice Convert canonical units to native units with explicit rounding.
    function fromCanonical(uint256 canonicalAmount, uint8 decimalsT, Math.Rounding rounding)
        internal
        pure
        returns (uint256)
    {
        if (decimalsT > MAX_DECIMALS) revert InvalidDecimals(decimalsT);
        if (decimalsT == CANONICAL_DECIMALS) return canonicalAmount;
        if (decimalsT < CANONICAL_DECIMALS) {
            uint256 down = 10 ** uint256(CANONICAL_DECIMALS - decimalsT);
            return Math.mulDiv(canonicalAmount, 1, down, rounding);
        }
        // L9: checked multiply (reverts on overflow).
        uint256 factor = 10 ** uint256(decimalsT - CANONICAL_DECIMALS);
        return canonicalAmount * factor;
    }

    /// @notice Whether `nativeAmount` maps to an exact canonical integer.
    function isCanonicalRepresentable(uint256 nativeAmount, uint8 decimalsT) internal pure returns (bool) {
        uint256 canonical = toCanonical(nativeAmount, decimalsT, Math.Rounding.Floor);
        return fromCanonical(canonical, decimalsT, Math.Rounding.Floor) == nativeAmount;
    }
}
