// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {V3PoolSelector} from "../lib/V3PoolSelector.sol";

/// @title  Phase O — Permissionless V3-pool oracle onboarding interfaces
/// @notice REMEDIATION (Stream 1 / Phase O). Mirrors qnt
///         `onboarding_oracle_voting.qnt` cross-contract calls:
///           * Oracle.setRouteOracle    ← LtvDisco._recomputeActiveSet
///           * Collateral.maybeOnboard  ← LtvDisco._bootstrapAsset

/// @notice Oracle entry consumed by LtvDisco to push the active top-5
///         route set on every vote / unvote. Mirrors `RecomputeActive`
///         in onboarding_oracle_voting.qnt.
interface IOracleForDisco {
    function setRouteOracle(
        bytes32 asset,
        V3PoolSelector.Route[] calldata activeRoutes,
        uint32 twapSecs
    ) external;

    /// @notice Does `route` clear the quote token's USD liquidity floor
    ///         (specs/ORACLE_ROUTE_HEALTH.md §4)? Consulted at active-set
    ///         entry. Returns true when the floor is disabled for the quote.
    function routeMeetsLiquidityFloor(
        V3PoolSelector.Route calldata route,
        uint32 twapSecs
    ) external view returns (bool);

    /// @notice §14.5 — true iff `quoteToken` has a usable exogenous (legacy,
    ///         non-route-mode) USD price. A quote may only be ADDED/SWITCHED-to
    ///         when priceable, so the multi-quote median can normalize to USD.
    function quoteHasExogenousPrice(address quoteToken) external view returns (bool);

    /// @notice §14.6 — reset the median deviation anchor for `asset` after a
    ///         quote switch/add re-bases the price. LtvDisco-only.
    function resetMedianAnchor(bytes32 asset) external;
}

/// @notice Collateral entry consumed by LtvDisco at bootstrap. Mirrors
///         `RegisterAsset` in onboarding_oracle_voting.qnt.
interface ICollateralForDisco {
    function maybeOnboard(
        bytes32 asset,
        V3PoolSelector.Route calldata route,
        uint256 startingLtv,
        uint64 windowEnd
    ) external;
}
