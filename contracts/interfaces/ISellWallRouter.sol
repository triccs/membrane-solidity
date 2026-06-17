// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  ISellWallRouter
/// @notice Pluggable "sell wall" backend for liquidation step 5. The CDP sends
///         leftover collateral to the router and the router swaps it to CDT
///         (e.g. via a Uniswap V3 SwapRouter adapter) and returns the CDT to the
///         caller. Keeping this behind an interface keeps the CDP DEX-agnostic;
///         the concrete V3 adapter is a separate contract wired at deploy.
/// @dev    PORT NOTE: net-new. Mirrors the Rust sell-wall path
///         (`Collateral::AuthorizedSellCollateral` → chain_proxy `ExecuteSwaps`),
///         which the EVM port realizes via this adapter instead of the Osmosis
///         proxy. Default `address(0)` on the CDP ⇒ sell wall skipped (leftover
///         debt falls through to the bad-debt cascade).
interface ISellWallRouter {
    /// @notice Swap the `amountIn` of `tokenIn` the caller has just transferred
    ///         to this router into CDT and send the CDT back to the caller.
    /// @dev    The CALLER (CDP) transfers `amountIn` of `tokenIn` to the router
    ///         immediately before this call (no allowance needed). The router
    ///         MUST send the resulting CDT to `msg.sender`. The CDP bounds
    ///         slippage in aggregate against its oracle, so per-call `minCdtOut`
    ///         may be 0; the router MAY also enforce its own bound.
    /// @return cdtOut CDT delivered to the caller.
    function sellToCdt(address tokenIn, uint256 amountIn, uint256 minCdtOut) external returns (uint256 cdtOut);
}
