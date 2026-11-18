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

    /// @notice Q83 — the max LTV Collateral reports for `asset` right now.
    ///         LtvDisco reads it ONCE, when an asset first gets (or regains)
    ///         a Disco reading, to seed the rate-limited reading at the value
    ///         the asset already had (`temp_ltv` while Disco reports 0), so
    ///         the first stake cannot jump the asset's LTV.
    function currentMaxLTV(bytes32 asset) external view returns (uint256);

    /// @notice Q83 — Collateral's asset record (the auto-getter of its public
    ///         `assets` mapping). LtvDisco reads `denom` (zero = Collateral
    ///         does not know the asset) and `onboarding_window_end`: inside
    ///         that window Collateral ignores Disco, so Disco holds its
    ///         rate-limited reading until the window ends.
    function assets(bytes32 asset)
        external
        view
        returns (
            bytes32 denom,
            uint256 temp_ltv,
            uint256 max_threshold_to_delay,
            address oracle_source,
            bool enabled,
            uint64 onboarding_window_end,
            uint256 max_ltv_cap // Q89 merge: `master`'s AssetParams ends with the immutable LTV cap
        );
}
