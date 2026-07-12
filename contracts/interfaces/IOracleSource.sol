// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IOracleSource
/// @notice Pluggable price-source adapter. Lets new oracle source TYPES be
///         onboarded behind a uniform interface (Uniswap V3 today, Curve
///         stableswap / others later) without touching the consumers.
/// @dev    `canBePrimary()` encodes the protocol policy that LP sources are
///         primary and Chainlink-style feeds are NEVER a standalone source —
///         they may only route to USD or boost a median that already has at
///         least one primary (LP) survivor.
///
///         sourceKind discriminators: 0=UniswapV3, 1=Chainlink, 2=Curve(future).
interface IOracleSource {
    /// @notice Read the 1e18-fixed-point price for `asset`.
    /// @return price 18-decimal price in the source's quote denomination.
    /// @return ok    false ⇒ source unavailable (short history, broken pool,
    ///               stale/invalid feed). Consumers MUST treat `ok=false` as
    ///               "skip", never as a zero price.
    function readPrice(bytes32 asset) external view returns (uint256 price, bool ok);

    /// @notice 0=UniswapV3, 1=Chainlink, 2=Curve (future), ...
    function sourceKind() external view returns (uint8);

    /// @notice true for LP sources (UniV3/Curve); false for Chainlink-style
    ///         feeds, which can never be a primary source.
    function canBePrimary() external view returns (bool);
}
