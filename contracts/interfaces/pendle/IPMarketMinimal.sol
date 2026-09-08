// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IPMarketMinimal
/// @notice Minimal read slice of a Pendle `PMarket`. ONLY `readTokens` is
///         declared — the SY/PT/YT triple the `ExpirySeriesAdapter` resolves at
///         deploy (and re-checks in its realizability probe).
/// @dev    Signature verified verbatim against `pendle-core-v2-public` main
///         (2026-08-25). The tokens are returned as raw `address` (not the
///         typed `IStandardizedYield`/`IPPrincipalToken`/`IPYieldToken`
///         interfaces the real contract uses) so this file pulls in NO Pendle
///         type graph — the adapter treats them as plain addresses.
interface IPMarketMinimal {
    /// @return _SY the market's Standardized Yield token.
    /// @return _PT the market's Principal Token.
    /// @return _YT the market's Yield Token.
    function readTokens() external view returns (address _SY, address _PT, address _YT);
}
