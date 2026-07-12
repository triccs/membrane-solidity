// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IOracleSource} from "../interfaces/IOracleSource.sol";
import {V3PoolSelector} from "../lib/V3PoolSelector.sol";

/// @title  UniswapV3Adapter
/// @notice IOracleSource adapter over Uniswap V3 TWAP routes. Wraps the
///         existing `V3PoolSelector.getRouteTwap` primitive — it does NOT
///         re-implement tick math, so it stays bit-for-bit consistent with
///         the collateral oracle's route pricing.
/// @dev    Two entry points:
///         - `readRoute(route, secondsAgo)`: the route-level read used by the
///           CDT oracle, which sources its routes from Disco vote selection.
///         - `readPrice(asset)`: the generic IOracleSource read, backed by an
///           optional admin-registered per-asset route (for non-voted assets).
///         This is a PRIMARY source (`canBePrimary() == true`).
contract UniswapV3Adapter is IOracleSource {
    uint8 internal constant KIND = 0; // UniswapV3

    /// @notice Admin may register per-asset routes for the generic read path.
    address public immutable admin;

    struct AssetRoute {
        V3PoolSelector.Route route;
        uint32 twapSecs;
        bool configured;
    }

    mapping(bytes32 => AssetRoute) internal _assetRoute;

    error NotAdmin();
    error ZeroAddress();

    event AssetRouteSet(bytes32 indexed asset, uint32 twapSecs, uint8 routeLength);

    constructor(address admin_) {
        if (admin_ == address(0)) revert ZeroAddress();
        admin = admin_;
    }

    /// @notice Register a route + TWAP window for the generic `readPrice` path.
    function setAssetRoute(bytes32 asset, V3PoolSelector.Route calldata route, uint32 twapSecs) external {
        if (msg.sender != admin) revert NotAdmin();
        AssetRoute storage ar = _assetRoute[asset];
        ar.route = route;
        ar.twapSecs = twapSecs;
        ar.configured = true;
        emit AssetRouteSet(asset, twapSecs, route.length);
    }

    /// @notice Price a specific route over `secondsAgo` seconds of TWAP.
    /// @return price 1e18 quote-per-asset; `ok=false` when the route is broken
    ///         or lacks sufficient observation history (getRouteTwap == 0).
    function readRoute(V3PoolSelector.Route memory route, uint32 secondsAgo)
        public
        view
        returns (uint256 price, bool ok)
    {
        price = V3PoolSelector.getRouteTwap(route, secondsAgo);
        ok = price != 0;
    }

    /// @inheritdoc IOracleSource
    function readPrice(bytes32 asset) external view returns (uint256 price, bool ok) {
        AssetRoute storage ar = _assetRoute[asset];
        if (!ar.configured) return (0, false);
        return readRoute(ar.route, ar.twapSecs);
    }

    /// @inheritdoc IOracleSource
    function sourceKind() external pure returns (uint8) {
        return KIND;
    }

    /// @inheritdoc IOracleSource
    function canBePrimary() external pure returns (bool) {
        return true;
    }
}
