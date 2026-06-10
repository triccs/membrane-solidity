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
