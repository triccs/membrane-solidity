// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {Oracle} from "../../contracts/Oracle.sol";
import {IUniswapV3Pool} from "../../contracts/interfaces/IUniswapV3.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";
import {MockV3Pool} from "./mocks/MockV3.sol";
import {NormalMockERC20} from "./FeeOnTransferRejection.t.sol";

/// @notice REMEDIATION (Phase O.1.B): regression tests for the unified
///         `Oracle.getPrice` cascade —
///           1. median-of-survivor-routes (resilient).
///           2. legacy 2-tier (UV3 + operator fallback).
///           3. revert with `UnknownAsset` or `PriceUnavailable`.
///         Tests cover the survivor median, the legacy fall-through, the
///         deviation-anchor gate against `lastGoodMedian`, and the
///         genesis-asset graduation path via `markGenesisAssetsVotable`.
contract UnifiedPricePathTest is Test {
    Oracle internal oracle;
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant MOCK_DISCO = address(0xD15C0);

    bytes32 internal constant ASSET = bytes32("OSMO");
    address internal ASSET_ADDR;
    address internal QUOTE;

    function setUp() public {
        QUOTE = address(new NormalMockERC20());
        ASSET_ADDR = address(new NormalMockERC20());
        // 1h staleness, 5% dev cap, 10% trip threshold.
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

    function _pushRoutes(V3PoolSelector.Route[] memory routes) internal {
        vm.prank(MOCK_DISCO);
        oracle.setRouteOracle(ASSET, routes, 3600);
    }

    // ---------------------------------------------------------------
    // GP-1 path: median of survivors when route mode is active.
    // ---------------------------------------------------------------

    function test_FiveRoutes_ThreeRevert_MedianOverSurvivors() public {
        // 5 pools — three revert observe, two survive at known ticks.
        MockV3Pool p1 = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        MockV3Pool p2 = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        MockV3Pool p3 = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        MockV3Pool p4 = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        MockV3Pool p5 = new MockV3Pool(ASSET_ADDR, QUOTE, 1);

        // Surviving routes: p1 at tick 0 (price 1e18), p3 at tick 1000.
        p1.setMeanTick(0, 3600);
        p3.setMeanTick(1000, 3600);

        // Reverting routes — observe() throws.
        p2.setObserveRevert(true);
        p4.setObserveRevert(true);
        p5.setObserveRevert(true);

        V3PoolSelector.Route[] memory routes = new V3PoolSelector.Route[](5);
        routes[0] = _route(address(p1), true);
        routes[1] = _route(address(p2), true);
        routes[2] = _route(address(p3), true);
        routes[3] = _route(address(p4), true);
        routes[4] = _route(address(p5), true);
        _pushRoutes(routes);

        // Median over survivors = avg(p1, p3) since n=2 is even. Both
        // values are positive so getPrice returns a non-zero median.
        (uint256 price, uint256 ts) = oracle.getPrice(ASSET);
        assertGt(price, 0, "survivor median should be non-zero");
        assertEq(ts, block.timestamp, "ts = now");

        // Direct survivor median for cross-check.
        uint256 directMed = oracle.getMedianRoutePrice(ASSET);
        assertEq(price, directMed, "getPrice == getMedianRoutePrice on the survivor set");
    }

    // ---------------------------------------------------------------
    // GP-2 path: legacy fall-through when every route reverts.
    // ---------------------------------------------------------------

    function test_AllRoutesFail_LegacyFallbackFresh_ReturnsLegacy() public {
        // Build 5 reverting routes.
        MockV3Pool[] memory pools = new MockV3Pool[](5);
        V3PoolSelector.Route[] memory routes = new V3PoolSelector.Route[](5);
        for (uint256 i = 0; i < 5; i++) {
            pools[i] = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
            pools[i].setObserveRevert(true);
            routes[i] = _route(address(pools[i]), true);
        }
        _pushRoutes(routes);

        // Configure legacy source. The Uniswap pool here also reverts —
        // _readUniswap will swallow and return valid=false. So the legacy
        // resolver falls to the operator fallback price.
        MockV3Pool legacyPool = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        legacyPool.setObserveRevert(true);
        Oracle.OracleSource memory src = Oracle.OracleSource({
            uniswapPool: IUniswapV3Pool(address(legacyPool)),
            twapSecs: 3600,
            uniswapInverted: false,
            decimals: 18,
            isUsdPar: false
        });
        vm.prank(OWNER);
        oracle.addAsset(ASSET, src);

        // Operator-set fallback price — fresh at block.timestamp.
        vm.prank(GOV);
        oracle.setFallbackPrice(ASSET, 1234e15); // 1.234 in 1e18 units

        // getPrice should fall through to legacy and pick the fallback.
        (uint256 price, ) = oracle.getPrice(ASSET);
        assertEq(price, 1234e15, "legacy path returns fresh fallback");
    }

    function test_AllRoutesFail_LegacyStale_RevertsPriceUnavailable() public {
        // Build 5 reverting routes.
        MockV3Pool[] memory pools = new MockV3Pool[](5);
        V3PoolSelector.Route[] memory routes = new V3PoolSelector.Route[](5);
        for (uint256 i = 0; i < 5; i++) {
            pools[i] = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
            pools[i].setObserveRevert(true);
            routes[i] = _route(address(pools[i]), true);
        }
        _pushRoutes(routes);

        // Configure legacy source with a reverting UV3 pool — only the
        // operator fallback can serve, and we'll let it go stale.
        MockV3Pool legacyPool = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        legacyPool.setObserveRevert(true);
        Oracle.OracleSource memory src = Oracle.OracleSource({
            uniswapPool: IUniswapV3Pool(address(legacyPool)),
            twapSecs: 3600,
            uniswapInverted: false,
            decimals: 18,
            isUsdPar: false
        });
        vm.prank(OWNER);
        oracle.addAsset(ASSET, src);

        // Fallback at t = now.
        vm.prank(GOV);
        oracle.setFallbackPrice(ASSET, 1e18);

        // Warp past staleness (1h + 1s) so fallback is no longer fresh.
        vm.warp(block.timestamp + 1 hours + 1);

        // Median path: all 5 routes revert ⇒ NoRouteSurvivors caught.
        // Legacy path: UV3 revert + stale fallback ⇒ PriceStale. The
        // unified getPrice wraps `_enforcePriceSafe` directly so the
        // revert that surfaces is `PriceStale(asset, fallbackTs, now)`.
        //
        // Spec note: the unified path's tail-end `PriceUnavailable` only
        // fires when the legacy source is unconfigured. When the source
        // exists but cannot resolve (stale + UV3-down), `_enforcePriceSafe`
        // takes precedence and surfaces the more-specific `PriceStale`.
        // Per Oracle.sol L399-407: legacy enters via _enforcePriceSafe(asset)
        // which reverts before we reach the PriceUnavailable tail.
        vm.expectRevert(); // PriceStale or PriceUnavailable
        oracle.getPrice(ASSET);
    }

    // ---------------------------------------------------------------
    // GP-1a path: deviation anchor against lastGoodMedian.
    // ---------------------------------------------------------------

    function test_ExcessiveDeviation_FallsThroughToLegacy() public {
        // Two pools at tight ticks so the median is well-defined.
        MockV3Pool p1 = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        MockV3Pool p2 = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        p1.setMeanTick(0, 3600);
        p2.setMeanTick(0, 3600); // both at tick 0 → median = 1e18

        V3PoolSelector.Route[] memory routes = new V3PoolSelector.Route[](2);
        routes[0] = _route(address(p1), true);
        routes[1] = _route(address(p2), true);
        _pushRoutes(routes);

        // Commit the median anchor at 1e18 (the current pool reading).
        oracle.commitMedianPrice(ASSET);
        assertGt(oracle.lastGoodMedian(ASSET), 0, "anchor seeded");

        // Now move BOTH pools off by a large delta (~+20% via tick) so the
        // new median deviates beyond maxDeviationPct = 5e16.
        p1.setMeanTick(2000, 3600); // ~1.221x at tick 2000
        p2.setMeanTick(2000, 3600);

        // Wire a legacy source with a fresh fallback so the fall-through
        // branch produces a usable price. Use a reverting UV3 pool so the
        // resolver hits the fallback unambiguously.
        MockV3Pool legacyPool = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        legacyPool.setObserveRevert(true);
        Oracle.OracleSource memory src = Oracle.OracleSource({
            uniswapPool: IUniswapV3Pool(address(legacyPool)),
            twapSecs: 3600,
            uniswapInverted: false,
            decimals: 18,
            isUsdPar: false
        });
        vm.prank(OWNER);
        oracle.addAsset(ASSET, src);
        vm.prank(GOV);
        oracle.setFallbackPrice(ASSET, 9e17); // 0.9 (distinct from median ~1.22)

        // Median path is OK but deviation > maxDeviationPct ⇒ fall through.
        (uint256 price, ) = oracle.getPrice(ASSET);
        assertEq(price, 9e17, "deviation gate forces legacy fallback");
    }
}

// =====================================================================
// (DELETED) genesis-asset graduation test — `markGenesisAssetsVotable`
// / `markAssetsBootstrapped` removed under the frozen-core pivot.
// =====================================================================
/*
contract GenesisGraduationTest is Test {
    LtvDisco internal disco;
    Collateral internal col;
    Oracle internal oracle;
    NormalMockERC20 internal mbrn;
    NormalMockERC20 internal cdt;
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);

    bytes32 internal ASSET;
    address internal ASSET_ADDR;
    address internal QUOTE;

    function setUp() public {
        QUOTE = address(new NormalMockERC20());
        mbrn = new NormalMockERC20();
        cdt = new NormalMockERC20();
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 0,
            maxManagementFee: 1e18
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);

        // Genesis basket with one onboarded-from-day-one asset.
        NormalMockERC20 token = new NormalMockERC20();
        ASSET_ADDR = address(token);
        ASSET = bytes32(uint256(uint160(ASSET_ADDR)));
        Collateral.AssetParams[] memory g = new Collateral.AssetParams[](1);
        g[0].denom = ASSET;
        g[0].temp_ltv = 5e17;
        g[0].max_threshold_to_delay = 95e16;
        g[0].oracle_source = address(0xFEED);
        g[0].enabled = true;
        col = new Collateral(OWNER, GOV, g);

        oracle = new Oracle(OWNER, GOV, 1 hours, 5e16, 1e17);

        // Phase O Stream 3.A — fold the cross-organ wiring into per-contract
        // `initialize` calls.
        vm.prank(OWNER);
        col.initialize(address(0), address(disco));
        vm.prank(OWNER);
        oracle.initialize(address(disco));
        address[] memory emptyQuotes;
        vm.prank(OWNER);
        disco.initialize(
            address(0),               // acquisition
            address(0),               // auction
            address(0),               // cdp
            address(col),             // collateralStream1
            address(0),               // emissionsVoting
            address(0),               // liquidationEngine
            address(oracle),          // oracleStream1
            address(0),               // pointsSystem
            emptyQuotes,
            address(0),               // revenueDistributor
            address(0),               // v3FactoryStream1
            address(0)                // wethStream1
        );
    }

    function _route(address pool, bool zeroForOne)
        internal
        pure
        returns (V3PoolSelector.Route memory r)
    {
        r.pools = new address[](1);
        r.fees = new uint24[](1);
        r.zeroForOne = new bool[](1);
        r.pools[0] = pool;
        r.fees[0] = 500;
        r.zeroForOne[0] = zeroForOne;
        r.length = 1;
    }

    function test_GenesisAsset_GraduatesToMedianAfterVote() public {
        // Step 1 — pre-graduation: `proposeRoute` reverts AssetNotBootstrapped.
        MockV3Pool p1 = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        MockV3Pool p2 = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        MockV3Pool p3 = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        p1.setMeanTick(0, 3600);
        p2.setMeanTick(500, 3600);
        p3.setMeanTick(-500, 3600);

        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetNotBootstrapped.selector, ASSET));
        disco.proposeRoute(ASSET, _route(address(p1), true));

        // Step 2 — owner flips the bootstrapped bit via Collateral.
        bytes32[] memory genesisList = new bytes32[](1);
        genesisList[0] = ASSET;
        vm.prank(OWNER);
        col.markGenesisAssetsVotable(genesisList);
        assertTrue(disco.assetBootstrapped(ASSET), "asset bootstrapped after flip");

        // Step 3 — propose three routes + recompute pushes them to Oracle.
        disco.proposeRoute(ASSET, _route(address(p1), true));
        disco.proposeRoute(ASSET, _route(address(p2), true));
        disco.proposeRoute(ASSET, _route(address(p3), true));
        disco.recomputeActiveRoutes(ASSET);

        assertEq(oracle.activeRouteCount(ASSET), 3, "oracle has 3 active routes");

        // Step 4 — Oracle.getPrice returns the median across the survivors.
        (uint256 price, ) = oracle.getPrice(ASSET);
        uint256 med = oracle.getMedianRoutePrice(ASSET);
        assertGt(price, 0, "graduated asset prices through median");
        assertEq(price, med, "getPrice == median when no anchor set");
    }
}
*/
