// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IPPrincipalTokenMinimal
/// @notice Minimal read slice of a Pendle `PrincipalToken` (PT). ONLY the four
///         views the `ExpirySeriesAdapter` and its `isMember` machinery predicate
///         consume are declared.
/// @dev    Signatures verified verbatim against `pendle-core-v2-public` main
///         (2026-08-25). `SY()` and `factory()` are used by the low-level
///         `isMember` staticcall discipline (their selectors are hashed there,
///         NOT called through this interface — see the R10(iii) note in
///         `ExpirySeriesAdapter`); `expiry()` and `isExpired()` drive the band /
///         redemption split in `_readRawRateWad`.
interface IPPrincipalTokenMinimal {
    /// @return the SY this PT redeems into.
    function SY() external view returns (address);

    /// @return the Pendle yield-contract factory that minted this PT.
    function factory() external view returns (address);

    /// @return the PT maturity timestamp (seconds).
    function expiry() external view returns (uint256);

    /// @return true once `block.timestamp >= expiry()`.
    function isExpired() external view returns (bool);
}
