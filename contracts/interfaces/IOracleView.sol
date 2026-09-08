// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IOracleView
/// @notice Read-only slice of the collateral `Oracle` that ERC-4626 (and
///         future template) adapters consult for the UNDERLYING denomination's
///         USD price. Adapters never read a spot price directly — they route
///         the underlying leg through the EXISTING Oracle UV3/median path so
///         the wrapped-asset price stays bit-for-bit consistent with the
///         collateral oracle and inherits its safety gating.
/// @dev    Mirrors `Oracle.getPrice` / `Oracle.isPriceSafe`. Both are `view`
///         (consumers staticcall from view contexts).
interface IOracleView {
    /// @return price 1e18 USD price per whole underlying token.
    /// @return timestamp freshest source timestamp.
    function getPrice(bytes32 asset) external view returns (uint256 price, uint256 timestamp);

    /// @notice No-revert form of the safety gate: false ⇒ the underlying price
    ///         is currently unusable (breaker tripped, sources disagree, stale).
    function isPriceSafe(bytes32 asset) external view returns (bool);
}
