// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Oracle} from "../../contracts/Oracle.sol";
import {IUniswapV3Pool} from "../../contracts/interfaces/IUniswapV3.sol";
import {
    V3PoolSelector,
    IUniswapV3PoolMinimal,
    IUniswapV3Factory
} from "../../contracts/lib/V3PoolSelector.sol";
import {MockV3Pool, MockV3Factory, MockV3Token} from "./mocks/MockV3.sol";
import {MockUniswapPool} from "../Oracle.t.sol";

/// @notice Harness exposing the `internal` V3PoolSelector route-health helpers
///         so they can be unit-tested directly (specs/ORACLE_ROUTE_HEALTH.md
///         §4/§5). Library internal funcs inline into this contract.
contract RHHarness {
    function evalRoute(V3PoolSelector.Route memory r, uint32 s)
        external view returns (V3PoolSelector.RouteEval memory)
    {
        return V3PoolSelector.evalRoute(r, s);
    }

    function minCardinality(V3PoolSelector.Route memory r) external view returns (uint16) {
        return V3PoolSelector.routeMinCardinality(r);
    }

    function isCanonical(address f, V3PoolSelector.Route memory r) external view returns (bool) {
        return V3PoolSelector.routeIsCanonical(f, r);
    }
}

/// @notice Tests for the Disco-route oracle-health gate: the §4 USD liquidity
///         floor (drop-with-fallback), §5 maturity/authenticity, the L0
///         external-boundary conformance, and the decoupling of price from
///         liquidity (back-compat when no floor is set).
contract RouteHealthTest is Test {
    Oracle internal oracle;
    RHHarness internal harness;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant MOCK_DISCO = address(0xD15C0);

    bytes32 internal constant ASSET_ID = bytes32("OSMO");
    uint32 internal constant TWAP = 3600;

    address internal asset;
    address internal quote;
    bytes32 internal quoteId;

    MockUniswapPool internal quotePool; // legacy source for the quote token
    MockV3Pool internal routePool; // the asset/quote route pool

    event RouteDroppedLowLiquidity(
        bytes32 indexed asset, uint8 routeIndex, uint256 liquidityUsd, uint256 floorUsd
    );
    event MedianDegraded(bytes32 indexed asset, uint8 survivors, uint8 total, bool fellBackToLegacy);

    function setUp() public {
        asset = address(new MockV3Token());
        quote = address(new MockV3Token());
        quoteId = bytes32(uint256(uint160(quote)));
        oracle = new Oracle(OWNER, GOV, 1 hours, 5e16, 1e17);
        vm.prank(OWNER);
        oracle.initialize(MOCK_DISCO);
        harness = new RHHarness();

        // Legacy, exogenous price for the quote token: tick 0 ⇒ 1e18.
        quotePool = new MockUniswapPool();
        quotePool.setMeanTick(0, TWAP);
        Oracle.OracleSource memory qsrc = Oracle.OracleSource({
            uniswapPool: IUniswapV3Pool(address(quotePool)),
            twapSecs: TWAP,
            uniswapInverted: false,
            decimals: 18,
            isUsdPar: false
        });
        vm.prank(OWNER);
        oracle.addAsset(quoteId, qsrc);

        // Route pool: asset == token0 (zeroForOne == true) ⇒ trusted = token1 = quote.
        routePool = new MockV3Pool(asset, quote, 1);
        routePool.setMeanTick(0, TWAP); // price 1e18; sqrtP = 2^96 ⇒ reserve == L
        routePool.setCardinality(60000);
    }

    function _route(address pool, bool zeroForOne)
        internal pure returns (V3PoolSelector.Route memory r)
    {
        r.pools = new address[](1);
        r.fees = new uint24[](1);
        r.zeroForOne = new bool[](1);
        r.pools[0] = pool;
        r.fees[0] = 500;
        r.zeroForOne[0] = zeroForOne;
        r.length = 1;
    }

    function _pushOne(MockV3Pool p) internal {
        V3PoolSelector.Route[] memory routes = new V3PoolSelector.Route[](1);
        routes[0] = _route(address(p), true);
        vm.prank(MOCK_DISCO);
        oracle.setRouteOracle(ASSET_ID, routes, TWAP);
    }

    // =================================================================
    // L0 — external-boundary conformance (pinned selectors)
    // Pins the hand-declared IUniswapV3PoolMinimal / IUniswapV3Factory call
    // signatures against the canonical Uniswap V3 ABI. Arg drift changes the
    // selector and fails here. (Return-shape drift — e.g. dropping the
    // secondsPerLiquidity array — is only caught by the fork test below.)
    // =================================================================

    function test_ISwap_AbiMatches_PoolMinimal() public pure {
        assertEq(IUniswapV3PoolMinimal.observe.selector, bytes4(keccak256("observe(uint32[])")));
        assertEq(IUniswapV3PoolMinimal.slot0.selector, bytes4(keccak256("slot0()")));
        assertEq(IUniswapV3PoolMinimal.liquidity.selector, bytes4(keccak256("liquidity()")));
        assertEq(IUniswapV3PoolMinimal.token0.selector, bytes4(keccak256("token0()")));
        assertEq(IUniswapV3PoolMinimal.token1.selector, bytes4(keccak256("token1()")));
    }

    function test_IFactory_AbiMatches_GetPool() public pure {
        assertEq(
            IUniswapV3Factory.getPool.selector,
            bytes4(keccak256("getPool(address,address,uint24)"))
        );
    }

    /// @dev Live-ABI conformance: decodes BOTH observe() return arrays against
    ///      the real canonical pool. Skipped without FORK_URL.
    function test_Observe_ForkConformance() public {
        string memory rpc = vm.envOr("FORK_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        // USDC/WETH 0.05% — canonical, deep, mature.
        address pool = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
        uint32[] memory ago = new uint32[](2);
        ago[0] = TWAP;
        ago[1] = 0;
        (int56[] memory tc, uint160[] memory spl) = IUniswapV3PoolMinimal(pool).observe(ago);
        assertEq(tc.length, 2);
        assertEq(spl.length, 2); // the field we rely on for harmonic liquidity
        (, , , uint16 card, , , ) = IUniswapV3PoolMinimal(pool).slot0();
        assertGt(card, 0);
    }

    // =================================================================
    // Library: price ⟂ liquidity decoupling + harmonic-mean formula
    // =================================================================

    function test_EvalRoute_PriceValid_WhenLiquidityUnknown() public {
        // splDelta == 0 (default mock) ⇒ depth unknown, but the TWAP price is
        // still valid (back-compat: routes price when no floor is set).
        routePool.setMeanTick(0, TWAP);
        V3PoolSelector.RouteEval memory e = harness.evalRoute(_route(address(routePool), true), TWAP);
        assertEq(e.price18, 1e18, "price independent of liquidity");
        assertEq(e.trustedReserveRaw, 0, "reserve 0 when splDelta==0");
        assertEq(e.trustedToken, quote, "trusted = non-asset token (token1)");
    }

    function test_EvalRoute_TrustedToken_OrientationFlips() public {
        // zeroForOne == false ⇒ asset is token1 ⇒ trusted is token0 (== asset addr here).
        MockV3Pool p = new MockV3Pool(quote, asset, 1); // token0=quote, token1=asset
        p.setMeanTick(0, TWAP);
        V3PoolSelector.RouteEval memory e = harness.evalRoute(_route(address(p), false), TWAP);
        assertEq(e.trustedToken, quote, "trusted = token0 when asset is token1");
    }

    function test_EvalRoute_HarmonicLiquidity_AtTickZero_EqualsL() public {
        // At tick 0, sqrtP == 2^96 ⇒ trusted-side reserve == harmonic-mean L.
        uint128 L = 1000e18;
        routePool.setHarmonicLiquidity(L, TWAP);
        V3PoolSelector.RouteEval memory e = harness.evalRoute(_route(address(routePool), true), TWAP);
        // integer rounding in the reverse mapping ⇒ allow a tiny tolerance.
        assertApproxEqRel(e.trustedReserveRaw, uint256(L), 1e12); // within 1e-6
    }

    function test_EvalRoute_MissingTokenMetadata_PriceZero() public {
        MockV3Pool p = new MockV3Pool(asset, address(0xC0DE), 1);
        p.setMeanTick(0, TWAP);
        V3PoolSelector.RouteEval memory e = harness.evalRoute(_route(address(p), true), TWAP);
        assertEq(e.price18, 0);
    }

    function test_EvalRoute_BrokenObserve_PriceZero() public {
        routePool.setObserveRevert(true);
        V3PoolSelector.RouteEval memory e = harness.evalRoute(_route(address(routePool), true), TWAP);
        assertEq(e.price18, 0);
    }

    // =================================================================
    // Library: maturity (cardinality) + authenticity (factory)
    // =================================================================

    function test_MinCardinality_TakesMinAcrossHops() public {
        MockV3Pool a = new MockV3Pool(asset, quote, 1);
        MockV3Pool b = new MockV3Pool(quote, address(0xBEEF), 1);
        a.setCardinality(50000);
        b.setCardinality(7000);
        V3PoolSelector.Route memory r;
        r.pools = new address[](2);
        r.fees = new uint24[](2);
        r.zeroForOne = new bool[](2);
        r.pools[0] = address(a);
        r.pools[1] = address(b);
        r.fees[0] = 500;
        r.fees[1] = 500;
        r.zeroForOne[0] = true;
        r.zeroForOne[1] = true;
        r.length = 2;
        assertEq(harness.minCardinality(r), 7000);
    }

    function test_MinCardinality_FailsClosed_OnSlot0Revert() public {
        routePool.setSlot0Reverts(true);
        assertEq(harness.minCardinality(_route(address(routePool), true)), 0);
    }

    function test_IsCanonical_TrueWhenFactoryAgrees() public {
        MockV3Factory factory = new MockV3Factory();
        factory.setPool(asset, quote, 500, address(routePool));
        assertTrue(harness.isCanonical(address(factory), _route(address(routePool), true)));
    }

    function test_IsCanonical_FalseWhenFactoryDisagrees() public {
        MockV3Factory factory = new MockV3Factory();
        // factory returns a DIFFERENT address than the route pool ⇒ not canonical.
        factory.setPool(asset, quote, 500, address(0xDEAD));
        assertFalse(harness.isCanonical(address(factory), _route(address(routePool), true)));
    }

    function test_IsCanonical_FalseWhenFactoryZero() public {
        assertFalse(harness.isCanonical(address(0), _route(address(routePool), true)));
    }

    // =================================================================
    // Oracle: USD floor — disabled (back-compat), survive, drop-with-fallback
    // =================================================================

    function test_Floor_Disabled_RoutePricesWithoutLiquidity() public {
        // floor == 0 ⇒ survival depends only on a non-zero TWAP.
        _pushOne(routePool); // splDelta default 0 ⇒ depth unknown
        assertEq(oracle.getMedianRoutePrice(ASSET_ID), 1e18);
    }

    function test_Floor_Enabled_AboveFloor_Survives() public {
        routePool.setHarmonicLiquidity(1000e18, TWAP); // usd ≈ 1000e18 at tick 0
        vm.prank(GOV);
        oracle.setMinQuoteLiqUsd(quoteId, 500e18);
        _pushOne(routePool);
        assertEq(oracle.getMedianRoutePrice(ASSET_ID), 1e18);
    }

    function test_Floor_Enabled_BelowFloor_Drops_NoSurvivors() public {
        routePool.setHarmonicLiquidity(1000e18, TWAP);
        vm.prank(GOV);
        oracle.setMinQuoteLiqUsd(quoteId, 5000e18); // floor above the route's depth
        _pushOne(routePool);
        vm.expectRevert(abi.encodeWithSelector(Oracle.NoRouteSurvivors.selector, ASSET_ID));
        oracle.getMedianRoutePrice(ASSET_ID);
    }

    function test_Floor_Enabled_UnpriceableQuote_FailsClosed() public {
        // Quote with NO exogenous source ⇒ cannot value depth ⇒ drop when floor set.
        address rogueQuote = address(new MockV3Token());
        bytes32 rogueId = bytes32(uint256(uint160(rogueQuote)));
        MockV3Pool p = new MockV3Pool(asset, rogueQuote, 1);
        p.setMeanTick(0, TWAP);
        p.setHarmonicLiquidity(1000e18, TWAP);
        vm.prank(GOV);
        oracle.setMinQuoteLiqUsd(rogueId, 1); // tiny floor, but quote unpriceable
        _pushOne(p);
        vm.expectRevert(abi.encodeWithSelector(Oracle.NoRouteSurvivors.selector, ASSET_ID));
        oracle.getMedianRoutePrice(ASSET_ID);
    }

    function test_DropWithFallback_GetPriceFallsBackToLegacy() public {
        // Asset also has a legacy source. When the only route drops for low
        // liquidity, getPrice does NOT revert — it falls back to legacy (§6).
        MockUniswapPool assetLegacy = new MockUniswapPool();
        assetLegacy.setMeanTick(0, TWAP); // legacy price 1e18
        Oracle.OracleSource memory asrc = Oracle.OracleSource({
            uniswapPool: IUniswapV3Pool(address(assetLegacy)),
            twapSecs: TWAP,
            uniswapInverted: false,
            decimals: 18,
            isUsdPar: false
        });
        vm.prank(OWNER);
        oracle.addAsset(ASSET_ID, asrc);

        routePool.setHarmonicLiquidity(1000e18, TWAP);
        vm.prank(GOV);
        oracle.setMinQuoteLiqUsd(quoteId, 5000e18); // forces the route to drop
        _pushOne(routePool);

        (uint256 price, ) = oracle.getPrice(ASSET_ID);
        assertEq(price, 1e18, "fell back to legacy, no revert");
    }

    // =================================================================
    // Oracle: commitMedianPrice observability heartbeat (§7)
    // =================================================================

    function test_CommitMedianPrice_EmitsDropAndDegraded() public {
        MockV3Pool deep = routePool; // above floor
        MockV3Pool thin = new MockV3Pool(asset, quote, 1);
        thin.setMeanTick(0, TWAP);
        thin.setCardinality(60000);
        deep.setHarmonicLiquidity(1000e18, TWAP);
        thin.setHarmonicLiquidity(10e18, TWAP);

        V3PoolSelector.Route[] memory routes = new V3PoolSelector.Route[](2);
        routes[0] = _route(address(deep), true);
        routes[1] = _route(address(thin), true);
        vm.prank(MOCK_DISCO);
        oracle.setRouteOracle(ASSET_ID, routes, TWAP);

        vm.prank(GOV);
        oracle.setMinQuoteLiqUsd(quoteId, 500e18); // deep survives, thin drops

        // route index 1 (thin) dropped; survivors 1 of 2; not all-dropped.
        vm.expectEmit(true, false, false, false);
        emit RouteDroppedLowLiquidity(ASSET_ID, 1, 0, 0);
        vm.expectEmit(true, false, false, true);
        emit MedianDegraded(ASSET_ID, 1, 2, false);
        uint256 med = oracle.commitMedianPrice(ASSET_ID);
        assertEq(med, 1e18);
    }
}
