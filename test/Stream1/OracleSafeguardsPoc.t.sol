// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Oracle} from "../../contracts/Oracle.sol";
import {IUniswapV3Pool} from "../../contracts/interfaces/IUniswapV3.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";
import {MockV3Pool} from "./mocks/MockV3.sol";

/// @notice PROOF-OF-CONCEPT tests for the oracle safeguard spec
///         (membrane-board `knowledge/membrane-oracle-liquidation-safeguards.md`,
///         board rulings Q26-R36 / R38 / R39). Owner decision pending —
///         see docs/OWNER-DECISIONS-2026-10-29.md §2.
///
///         EVERY test here asserts the CURRENT (vulnerable) behaviour on master
///         so the suite stays green. They WILL FLIP when the matching safeguard
///         lands; rewrite each as a regression at that point (change-control N1).
///
///         Attacker direction (N10): every PoC below is about pushing the price
///         the Oracle SERVES downward (to trigger a liquidation line or band) or
///         dropping honest routes so a manipulated one dominates. The spec makes
///         the upward direction moot via a one-sided pause (R38).
///
///         Limits: MockV3Pool returns attacker-chosen tick/liquidity cumulatives,
///         i.e. it models WHAT a V3 pool reports after manipulation, not the
///         cost of manipulating it. Costs come from R39, not from these tests.
contract OracleSafeguardsPocTest is Test {
    Oracle internal oracle;
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant MOCK_DISCO = address(0xD15C0);

    bytes32 internal constant ASSET = bytes32("WETH");
    address internal constant ASSET_ADDR = address(0x101);
    address internal constant QUOTE = address(0xC0DE);

    uint32 internal constant WINDOW = 3600;

    function setUp() public {
        // Production-shaped params: 1h fallback staleness, 5% anchor gate,
        // 10% breaker threshold (same as test/Stream1/UnifiedPricePath.t.sol).
        oracle = new Oracle(OWNER, GOV, 1 hours, 5e16, 1e17);
        vm.prank(OWNER);
        oracle.initialize(MOCK_DISCO);
        vm.warp(1_700_000_000);
    }

    // -----------------------------------------------------------------
    // helpers
    // -----------------------------------------------------------------

    function _route(address pool) internal pure returns (V3PoolSelector.Route memory r) {
        r.pools = new address[](1);
        r.fees = new uint24[](1);
        r.zeroForOne = new bool[](1);
        r.pools[0] = pool;
        r.fees[0] = 500;
        r.zeroForOne[0] = true;
        r.length = 1;
    }

    function _pool(int24 meanTick) internal returns (MockV3Pool p) {
        p = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        p.setMeanTick(meanTick, WINDOW);
    }

    function _pushRoutes(MockV3Pool[] memory pools) internal {
        V3PoolSelector.Route[] memory routes = new V3PoolSelector.Route[](pools.length);
        for (uint256 i = 0; i < pools.length; i++) {
            routes[i] = _route(address(pools[i]));
        }
        vm.prank(MOCK_DISCO);
        oracle.setRouteOracle(ASSET, routes, WINDOW);
    }

    function _addLegacy(MockV3Pool legacyPool) internal {
        Oracle.OracleSource memory src = Oracle.OracleSource({
            uniswapPool: IUniswapV3Pool(address(legacyPool)),
            twapSecs: WINDOW,
            uniswapInverted: false,
            decimals: 18,
            isUsdPar: false
        });
        vm.prank(OWNER);
        oracle.addAsset(ASSET, src);
    }

    /// @dev Cumulative ticks for a window of `WINDOW` seconds in which the pool
    ///      sat at tick 0 except for `spikeSecs` seconds at `spikeTick`
    ///      (multi-block insertion, R39).
    function _setSpike(MockV3Pool p, int24 spikeTick, uint32 spikeSecs) internal {
        p.setCumulativeTicks(0, int56(spikeTick) * int56(int32(spikeSecs)));
    }

    // =================================================================
    // Spec item 6 — single-pool legacy fallback (R39 review)
    // =================================================================

    /// @notice When the 5-route median moves > maxDeviationPct (5%) from the
    ///         hourly anchor — exactly what a genuine crash does — `getPrice`
    ///         stops serving the median and serves ONE legacy pool's TWAP
    ///         (`Oracle.sol` STEP GP-1a → GP-2). With no operator fallback set,
    ///         nothing cross-checks that pool, so whoever moves that one pool
    ///         sets the price for every route-mode consumer.
    function test_POC_R39_SinglePoolFallbackServedInCrash() public {
        MockV3Pool[] memory pools = new MockV3Pool[](5);
        for (uint256 i = 0; i < 5; i++) pools[i] = _pool(0);
        _pushRoutes(pools);
        oracle.commitMedianPrice(ASSET); // anchor = 1e18
        assertEq(oracle.lastGoodMedian(ASSET), 1e18, "anchor seeded at 1.0");

        // Legacy single pool, attacker-pushed to tick -3000 (~ -25.9%).
        MockV3Pool legacy = _pool(-3000);
        _addLegacy(legacy);

        // Genuine crash: all five routes fall ~7.7% (tick -800) inside the hour.
        for (uint256 i = 0; i < 5; i++) pools[i].setMeanTick(-800, WINDOW);
        uint256 median = oracle.getMedianRoutePrice(ASSET);
        assertLt(median, 0.93e18, "honest median is ~0.923");
        assertGt(median, 0.92e18, "honest median is ~0.923");

        (uint256 served,) = oracle.getPrice(ASSET);
        (Oracle.PriceTuple memory uv3,) = oracle.getRawPrices(ASSET);
        // CURRENT behaviour: the single legacy pool is served, not the median.
        assertEq(served, uv3.price, "getPrice serves the single legacy pool");
        assertLt(served, 0.75e18, "served price is the pushed ~0.741, not the ~0.923 median");
        assertTrue(oracle.isPriceSafe(ASSET), "and isPriceSafe reports it safe");

        // The window closes only when a permissionless commit re-anchors, at
        // most once per ANCHOR_UPDATE_INTERVAL (1h) and by at most 5%.
        vm.warp(block.timestamp + 3600);
        oracle.commitMedianPrice(ASSET); // anchor -> 0.95
        (uint256 after1h,) = oracle.getPrice(ASSET);
        assertEq(after1h, oracle.getMedianRoutePrice(ASSET), "median returns once anchor catches up");
    }

    /// @notice Same crash, but governance has seeded an operator fallback near
    ///         the true price. The legacy path then REVERTS (sources disagree):
    ///         the asset goes dark instead of serving the pushed pool. Shown so
    ///         the owner sees both shapes of item 6 on master.
    function test_POC_R39_SinglePoolFallbackWithSeededFallbackGoesDark() public {
        MockV3Pool[] memory pools = new MockV3Pool[](5);
        for (uint256 i = 0; i < 5; i++) pools[i] = _pool(0);
        _pushRoutes(pools);
        oracle.commitMedianPrice(ASSET);

        _addLegacy(_pool(-3000));
        vm.prank(GOV);
        oracle.setFallbackPrice(ASSET, 0.97e18); // first set: no jump cap applies

        for (uint256 i = 0; i < 5; i++) pools[i].setMeanTick(-800, WINDOW);
        assertFalse(oracle.isPriceSafe(ASSET), "price unavailable during the crash");
        vm.expectRevert();
        oracle.getPrice(ASSET);
    }

    // =================================================================
    // Spec item 4 — no per-observation tick clamp (R39)
    // =================================================================

    /// @notice A 1h TWAP is an arithmetic mean of ticks with no per-observation
    ///         bound. 36 s (3 mainnet blocks) at tick -10_100 inside an
    ///         otherwise flat hour moves the served price by > 1% — enough to
    ///         trip the spec's 1% pause or cross a line. A truncated oracle
    ///         would clamp each observation's tick move and cap the effect.
    ///         Shown on BOTH read paths: the route median (`_hopTwapLiq`,
    ///         V3PoolSelector.sol) and the legacy path (`_readUniswap`).
    function test_POC_R39_NoTickClampShortSpikeMovesTwapOnePct() public {
        // Route path: a single-route set (median of one).
        MockV3Pool r0 = _pool(0);
        MockV3Pool[] memory pools = new MockV3Pool[](1);
        pools[0] = r0;
        _pushRoutes(pools);
        (uint256 before,) = oracle.getPrice(ASSET);
        assertEq(before, 1e18);

        _setSpike(r0, -10_100, 36);
        (uint256 routeAfter,) = oracle.getPrice(ASSET);
        assertLt(routeAfter, 0.99e18, "route TWAP moved > 1% from a 36 s spike");
        assertGt(routeAfter, 0.989e18, "and by ~1.0% (mean tick -101)");

        // Legacy path: same arithmetic, no clamp.
        Oracle o2 = new Oracle(OWNER, GOV, 1 hours, 5e16, 1e17);
        MockV3Pool lp = _pool(0);
        Oracle.OracleSource memory src = Oracle.OracleSource({
            uniswapPool: IUniswapV3Pool(address(lp)),
            twapSecs: WINDOW,
            uniswapInverted: false,
            decimals: 18,
            isUsdPar: false
        });
        vm.prank(OWNER);
        o2.addAsset(ASSET, src);
        _setSpike(lp, -10_100, 36);
        (uint256 legacyAfter,) = o2.getPrice(ASSET);
        assertLt(legacyAfter, 0.99e18, "legacy TWAP moved > 1% from a 36 s spike");
    }

    // =================================================================
    // Spec item 5 — no spot-vs-TWAP / harmonic-mean-liquidity check (R39)
    // =================================================================

    /// @notice The read path never compares the TWAP to the pool's current
    ///         spot (`slot0`) and, with the default `minQuoteLiqUsd == 0`, never
    ///         looks at the harmonic-mean in-range liquidity it already computes.
    ///         A short deep spike that has already reverted (spot back at 1.0)
    ///         is served at full weight, through a pool whose window liquidity
    ///         was a single unit.
    function test_POC_R39_NoSpotVsTwapOrLiquidityCheck() public {
        MockV3Pool r0 = _pool(0);
        MockV3Pool[] memory pools = new MockV3Pool[](1);
        pools[0] = r0;
        _pushRoutes(pools);

        _setSpike(r0, -10_100, 36); // TWAP ~ -1.0%
        r0.setSlot0SqrtPriceX96(uint160(1 << 96)); // spot back at exactly 1.0
        r0.setHarmonicLiquidity(1, WINDOW); // 1 unit of in-range liquidity

        assertTrue(oracle.isPriceSafe(ASSET), "no spot-vs-TWAP disagreement check");
        (uint256 served,) = oracle.getPrice(ASSET);
        assertLt(served, 0.99e18, "spiked TWAP served while spot reads 1.0");
        assertEq(oracle.minQuoteLiqUsd(bytes32(uint256(uint160(QUOTE)))), 0, "liquidity floor off by default");
    }

    // =================================================================
    // Spec item 7 — minimum observation cardinality per route (R39 review)
    // =================================================================

    /// @notice The Oracle itself never checks `observationCardinality`: a route
    ///         whose `observe(3600)` reverts (what a low-cardinality pool does
    ///         once an attacker overwrites its ring buffer with one swap per
    ///         block) is silently dropped, and the median is taken over
    ///         whatever is left — down to ONE route. There is no minimum
    ///         survivor count. (LtvDisco does check MIN_OBS_CARDINALITY = 3600
    ///         at active-set ENTRY when `routeHealthGateEnabled`; the legacy
    ///         `addAsset` source and the Oracle read path do not.)
    function test_POC_R39_LowCardinalityRoutesDropOutOfMedian() public {
        // 3 routes: two honest at tick 0 (cardinality 1 — the Oracle accepts
        // them), one manipulated at tick -2000 (~ -18%).
        MockV3Pool h1 = _pool(0);
        MockV3Pool h2 = _pool(0);
        MockV3Pool bad = _pool(-2000);
        h1.setCardinality(1);
        h2.setCardinality(1);
        MockV3Pool[] memory pools = new MockV3Pool[](3);
        pools[0] = h1;
        pools[1] = bad;
        pools[2] = h2;
        _pushRoutes(pools);
        assertEq(oracle.getMedianRoutePrice(ASSET), 1e18, "median of 3 resists one bad route");

        // Attacker makes the two honest low-cardinality pools revert observe.
        h1.setObserveRevert(true);
        h2.setObserveRevert(true);
        uint256 med = oracle.getMedianRoutePrice(ASSET);
        assertLt(med, 0.82e18, "median is now the single manipulated route");
        (uint256 served,) = oracle.getPrice(ASSET);
        assertEq(served, med, "and getPrice serves it (anchor not yet seeded)");

        // Legacy source: addAsset accepts a cardinality-1 pool.
        Oracle o2 = new Oracle(OWNER, GOV, 1 hours, 5e16, 1e17);
        MockV3Pool lp = _pool(0);
        lp.setCardinality(1);
        Oracle.OracleSource memory src = Oracle.OracleSource({
            uniswapPool: IUniswapV3Pool(address(lp)),
            twapSecs: WINDOW,
            uniswapInverted: false,
            decimals: 18,
            isUsdPar: false
        });
        vm.prank(OWNER);
        o2.addAsset(ASSET, src); // no revert: no cardinality floor
        (uint256 p2,) = o2.getPrice(ASSET);
        assertEq(p2, 1e18);
    }
}
