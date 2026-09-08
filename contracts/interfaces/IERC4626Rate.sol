// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IERC4626Rate
/// @notice Minimal hand-declared ERC-4626 read surface used by the oracle
///         unwrap adapters: the share→asset conversion (`convertToAssets`) and
///         the realizability probe (`previewRedeem`), plus decimals metadata.
/// @dev    L0 BOUNDARY (formal-verification skill): UNVERIFIED ASSUMPTION about
///         a contract we do not own. Signatures copied verbatim from EIP-4626.
///         Every read through it is try/catch'd in the adapter — a reverting
///         `previewRedeem`/`convertToAssets` marks the price UNSAFE, never a
///         zero/garbage value.
interface IERC4626Rate {
    /// @notice Underlying asset token address.
    function asset() external view returns (address);

    /// @notice Vault share decimals.
    function decimals() external view returns (uint8);

    /// @notice Idealised assets returned for `shares` at the current exchange
    ///         rate (ignores fees/slippage). The pricing rate.
    function convertToAssets(uint256 shares) external view returns (uint256 assets);

    /// @notice Assets a redeemer would ACTUALLY receive for `shares` right now
    ///         (net of exit fee / rounding). The realizability probe — must
    ///         track `convertToAssets` within `redeemDivergenceToleranceWad` or
    ///         the price is unsafe.
    function previewRedeem(uint256 shares) external view returns (uint256 assets);
}

/// @notice `decimals()` slice of the underlying ERC-20 (to normalise the
///         share rate to 1e18 regardless of underlying token decimals).
interface IERC20Decimals {
    function decimals() external view returns (uint8);
}
