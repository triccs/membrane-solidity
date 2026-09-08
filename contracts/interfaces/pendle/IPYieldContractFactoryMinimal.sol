// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  IPYieldContractFactoryMinimal
/// @notice Minimal read slice of a Pendle `YieldContractFactory`. ONLY `isPT`
///         is declared — the authenticity predicate the `ExpirySeriesAdapter`
///         `isMember` machinery checks against the deploy-verified factory
///         allowlist.
/// @dev    Signature verified verbatim against `pendle-core-v2-public` main
///         (2026-08-25). As with the PT's `SY()`/`factory()`, this selector is
///         invoked by low-level staticcall inside `isMember` (R10(iii)), NOT
///         through this typed interface; the interface documents the shape.
interface IPYieldContractFactoryMinimal {
    /// @return true iff `pt` was minted by this factory as a genuine PT.
    function isPT(address pt) external view returns (bool);
}
