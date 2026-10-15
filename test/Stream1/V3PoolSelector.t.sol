// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";
import {MockV3Pool, MockV3Factory, MockV3Token} from "./mocks/MockV3.sol";

/// @notice REMEDIATION (Stream 1 / Phase O): regression tests for the
///         V3PoolSelector library. Exercises the candidate-route
///         enumeration, TVL average, and observation-history gate.
contract V3PoolSelectorTest is Test {
    MockV3Factory internal factory;
    address internal asset;
    address internal weth;
    address internal usdc;
    address internal usdt;

    function setUp() public {
        asset = address(new MockV3Token());
        weth = address(new MockV3Token());
        usdc = address(new MockV3Token());
        usdt = address(new MockV3Token());
        factory = new MockV3Factory();
    }

    /// @dev Tiny helper-wrapper: libraries with memory `calldata`-style
    ///      args can't be invoked directly from a test contract — we wrap
    ///      them through a thin external dispatcher.
    function _enumerate() internal view returns (V3PoolSelector.Route[] memory) {
        address[] memory quotes = new address[](2);
        quotes[0] = usdc;
        quotes[1] = usdt;
        return V3PoolSelector.enumerateCandidateRoutes(address(factory), asset, quotes, weth);
    }

    function test_Enumerate_DirectPair() public {
        MockV3Pool pool = new MockV3Pool(asset, usdc, 100e18);
        factory.setPool(asset, usdc, 500, address(pool));

        V3PoolSelector.Route[] memory routes = _enumerate();
        assertEq(routes.length, 1);
        assertEq(routes[0].length, 1);
        assertEq(routes[0].pools[0], address(pool));
        assertEq(routes[0].fees[0], 500);
        // asset is token0 in the mock ⇒ zeroForOne = true.
        assertTrue(routes[0].zeroForOne[0]);
    }

    function test_Enumerate_TwoHopViaWeth() public {
        MockV3Pool p1 = new MockV3Pool(asset, weth, 200e18);
        MockV3Pool p2 = new MockV3Pool(weth, usdc, 300e18);
        factory.setPool(asset, weth, 3000, address(p1));
        factory.setPool(weth, usdc, 500, address(p2));

        V3PoolSelector.Route[] memory routes = _enumerate();
        // 1 direct (none) + 1 2-hop = 1
        assertEq(routes.length, 1);
        assertEq(routes[0].length, 2);
        assertEq(routes[0].pools[0], address(p1));
        assertEq(routes[0].pools[1], address(p2));
    }

    function test_RouteTvl_AveragesPerPool() public {
        MockV3Pool p1 = new MockV3Pool(asset, weth, 100);
        MockV3Pool p2 = new MockV3Pool(weth, usdc, 300);
        // H12: routeTvl now ranks by harmonic-mean TWAP liquidity over the
        // window, not spot `liquidity()`. Configure matching TWAP depth.
        p1.setHarmonicLiquidity(100, 3600);
        p2.setHarmonicLiquidity(300, 3600);
        factory.setPool(asset, weth, 3000, address(p1));
        factory.setPool(weth, usdc, 3000, address(p2));

        V3PoolSelector.Route[] memory routes = _enumerate();
        // Find the 2-hop route.
        uint256 tvl = V3PoolSelector.routeTvl(routes[0], 3600);
        assertApproxEqAbs(tvl, 200, 1); // average of TWAP depth 100 and 300
    }

    /// @notice REGRESSION (H12): route ranking must use manipulation-resistant
    ///         harmonic-mean TWAP liquidity, NOT spot `liquidity()`. A single-
    ///         block JIT mint can inflate spot liquidity to get a thin /
    ///         attacker-controlled pool ranked highest and selected as the
    ///         asset's canonical price route.
    function test_RouteTvl_H12_UsesTwapNotSpotLiquidity() public {
        // HIGH spot liquidity but LOW harmonic-mean TWAP depth — the shape a
        // JIT-liquidity attacker manufactures at the ranking block.
        MockV3Pool p = new MockV3Pool(asset, usdc, 1_000_000);
        p.setHarmonicLiquidity(50, 3600); // true TWAP depth is tiny
        factory.setPool(asset, usdc, 500, address(p));

        V3PoolSelector.Route[] memory routes = _enumerate();
        uint256 tvl = V3PoolSelector.routeTvl(routes[0], 3600);
        // Ranked by TWAP depth (~50), NOT the manipulable spot (1_000_000).
        assertApproxEqAbs(tvl, 50, 1, "routeTvl must use TWAP depth");
        assertLt(tvl, 1000, "not the inflated spot value");
    }

    function test_RouteHasMinObservationHistory_FailsOnRevert() public {
        MockV3Pool pool = new MockV3Pool(asset, usdc, 100);
        pool.setObserveRevert(true);
        factory.setPool(asset, usdc, 500, address(pool));

        V3PoolSelector.Route[] memory routes = _enumerate();
        assertEq(routes.length, 1);
        assertFalse(V3PoolSelector.routeHasMinObservationHistory(routes[0], 3600));
    }

    function test_RouteHasMinObservationHistory_PassesWhenObserveSucceeds() public {
        MockV3Pool pool = new MockV3Pool(asset, usdc, 100);
        // Default: observeReverts = false; mean tick = 0.
        factory.setPool(asset, usdc, 500, address(pool));

        V3PoolSelector.Route[] memory routes = _enumerate();
        assertTrue(V3PoolSelector.routeHasMinObservationHistory(routes[0], 3600));
    }
}
