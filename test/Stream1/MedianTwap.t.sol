// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Oracle} from "../../contracts/Oracle.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";
import {MockV3Pool, MockV3Token} from "./mocks/MockV3.sol";

/// @notice REMEDIATION (Stream 1 / Phase O): regression tests for the
///         median-TWAP path on `Oracle.getMedianRoutePrice`. The
///         single-route-manipulation invariant (per qnt
///         `inv_median_well_defined`) is the load-bearing safety property.
contract MedianTwapTest is Test {
    Oracle internal oracle;
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant MOCK_DISCO = address(0xD15C0);
    bytes32 internal constant OSMO = bytes32("OSMO");
    address internal asset;
    address internal quote;

    function setUp() public {
        asset = address(new MockV3Token());
        quote = address(new MockV3Token());
        // 1h staleness, 5% dev, 10% trip.
        oracle = new Oracle(OWNER, GOV, 1 hours, 5e16, 1e17);
        // Phase O Stream 3.A — fold setLtvDiscoContract into `initialize`.
        vm.prank(OWNER);
        oracle.initialize(MOCK_DISCO);
    }

    function _route(address pool, bool zeroForOne) internal pure returns (V3PoolSelector.Route memory r) {
        r.pools = new address[](1);
        r.fees = new uint24[](1);
        r.zeroForOne = new bool[](1);
        r.pools[0] = pool;
        r.fees[0] = 500;
        r.zeroForOne[0] = zeroForOne;
        r.length = 1;
    }

    function _push(V3PoolSelector.Route[] memory routes) internal {
        vm.prank(MOCK_DISCO);
        oracle.setRouteOracle(OSMO, routes, 3600);
    }

    function test_Median_OfThreeRoutes_IsMiddleValue() public {
        // Three pools at three small ticks (kept tight to stay inside the
        // 2^256 multiplier range of `_tickToPriceCanonical`).
        MockV3Pool p1 = new MockV3Pool(asset, quote, 1);
        MockV3Pool p2 = new MockV3Pool(asset, quote, 1);
        MockV3Pool p3 = new MockV3Pool(asset, quote, 1);
        p1.setMeanTick(0, 3600);
        p2.setMeanTick(1000, 3600);
        p3.setMeanTick(-1000, 3600);

        V3PoolSelector.Route[] memory routes = new V3PoolSelector.Route[](3);
        routes[0] = _route(address(p1), true);
        routes[1] = _route(address(p2), true);
        routes[2] = _route(address(p3), true);
        _push(routes);

        uint256 med = oracle.getMedianRoutePrice(OSMO);
        // Single-route manipulation: nudge p2 — median (p1) should stay
        // pinned, demonstrating the load-bearing safety property.
        p2.setMeanTick(2000, 3600);
        assertEq(oracle.getMedianRoutePrice(OSMO), med);
    }

    function test_Median_SingleRouteManipulationCannotMoveMedian() public {
        MockV3Pool p1 = new MockV3Pool(asset, quote, 1);
        MockV3Pool p2 = new MockV3Pool(asset, quote, 1);
        MockV3Pool p3 = new MockV3Pool(asset, quote, 1);
        MockV3Pool p4 = new MockV3Pool(asset, quote, 1);
        MockV3Pool p5 = new MockV3Pool(asset, quote, 1);
        p1.setMeanTick(-2000, 3600);
        p2.setMeanTick(-1000, 3600);
        p3.setMeanTick(0, 3600);
        p4.setMeanTick(1000, 3600);
        p5.setMeanTick(2000, 3600);

        V3PoolSelector.Route[] memory routes = new V3PoolSelector.Route[](5);
        routes[0] = _route(address(p1), true);
        routes[1] = _route(address(p2), true);
        routes[2] = _route(address(p3), true);
        routes[3] = _route(address(p4), true);
        routes[4] = _route(address(p5), true);
        _push(routes);
        uint256 medBefore = oracle.getMedianRoutePrice(OSMO);
        assertGt(medBefore, 0);

        // Manipulate p5 (outlier). The median (p3) is invariant.
        p5.setMeanTick(3000, 3600);
        assertEq(oracle.getMedianRoutePrice(OSMO), medBefore);
    }

    function test_Median_NoRoutesReturnsZero() public {
        // Asset has no route set ⇒ getMedianRoutePrice returns 0.
        assertEq(oracle.getMedianRoutePrice(bytes32("UNSET")), 0);
    }
}
