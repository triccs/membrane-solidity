// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  DecimalNormalizer
/// @notice REMEDIATION (Stream 1 / Phase O): tokens onboarded autonomously
///         may be 6/8/12/etc-decimal ERC20s. The protocol's internal math
///         is 18-decimal; this library normalizes external amounts onto
///         the canonical 18-decimal scale and back out at boundaries.
/// @dev    18-decimal tokens pass through unchanged (zero-cost). Tokens with
///         <18 decimals scale up; with >18 decimals scale down. Overflow on
///         scale-up is guarded by Solidity 0.8 checked arithmetic.
library DecimalNormalizer {
    /// @notice Convert a `decimalsT`-decimal amount to canonical 18-dec units.
    /// @dev    `decimalsT == 18` ⇒ identity (zero-cost branch).
    function toCanonical(uint256 amount, uint8 decimalsT) internal pure returns (uint256) {
        if (decimalsT == 18) return amount;
        if (decimalsT < 18) {
            // [STEP DN-1: scale UP]
            // WHY: 1 unit at 6 decimals = 1e12 units at 18 decimals.
            // L9: the multiply is CHECKED (outside `unchecked`) so an overflow
            // reverts rather than silently wrapping — the prior code kept it
            // inside `unchecked`, contradicting its own "let 0.8 revert" comment.
            uint256 factor = 10 ** uint256(18 - decimalsT);
            return amount * factor;
        }
        // [STEP DN-2: scale DOWN]
        // WHY: tokens >18 dec (unusual but legal). Integer division
        // truncates — acceptable because we control the boundary
        // (Disco / Collateral). Loss is at most 10^(d-18) - 1 raw units.
        uint256 down = 10 ** uint256(decimalsT - 18);
        return amount / down;
    }

    /// @notice Inverse of `toCanonical` — back to native `decimalsT`-decimal.
    function fromCanonical(uint256 canonicalAmount, uint8 decimalsT) internal pure returns (uint256) {
        if (decimalsT == 18) return canonicalAmount;
        if (decimalsT < 18) {
            uint256 down = 10 ** uint256(18 - decimalsT);
            return canonicalAmount / down;
        }
        // L9: checked multiply (reverts on overflow).
        uint256 factor = 10 ** uint256(decimalsT - 18);
        return canonicalAmount * factor;
    }
}
