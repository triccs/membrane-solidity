// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// L7 kill tests for the money-paths-2 Oracle campaign
// (scripts/targeted-mut-oracle.sh, docs/MUT2-MONEY-PATHS-REPORT.md).
// The pre-existing suite pins several price paths only with `assertGt(p, 0)`
// (6-decimal scaling, negative-tick rounding). These tests pin VALUES and the
// fail-closed behaviour of the circuit breaker and the median anchor.

import {Test} from "forge-std/Test.sol";
import {Oracle} from "../contracts/Oracle.sol";
import {IUniswapV3Pool} from "../contracts/interfaces/IUniswapV3.sol";
import {V3PoolSelector} from "../contracts/lib/V3PoolSelector.sol";
import {MockV3Pool} from "./Stream1/mocks/MockV3.sol";

/// @dev Legacy-tier pool whose tick cumulatives are set directly, so a
///      non-integral mean tick (remainder != 0) can be driven.
contract KillCumPool is IUniswapV3Pool {
    int56 internal c0;
    int56 internal c1;

    function setCumulatives(int56 a, int56 b) external {
        c0 = a;
        c1 = b;
    }

    function setMeanTick(int24 t, uint32 w) external {
        c0 = 0;
        c1 = int56(t) * int56(int32(w));
    }

    function observe(uint32[] calldata)
        external
        view
        override
        returns (int56[] memory tc, uint160[] memory spl)
    {
        tc = new int56[](2);
        tc[0] = c0;
        tc[1] = c1;
        spl = new uint160[](2);
    }

    function slot0() external pure override returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (0, 0, 0, 0, 0, 0, true);
    }
}

contract OracleMoneyPathKillTest is Test {
    Oracle internal oracle;
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant DISCO = address(0xD15C0);
    uint32 internal constant TW = 3600;

    bytes32 internal constant K = bytes32("KILL");
    address internal constant ASSET_ADDR = address(0x101);
    address internal constant QUOTE = address(0xC0DE);
    bytes32 internal constant QUOTE_KEY = bytes32(uint256(uint160(QUOTE)));

    uint256 internal ts;

    function setUp() public {
        ts = 1_700_000_000;
        vm.warp(ts);
        // staleness 1h, max-dev 5%, trip 10%
        oracle = new Oracle(OWNER, GOV, 1 hours, 5e16, 1e17);
        vm.prank(OWNER);
        oracle.initialize(DISCO);
    }

    function _legacy(bytes32 key, int24 tick, uint8 dec) internal returns (KillCumPool pool) {
        pool = new KillCumPool();
        pool.setMeanTick(tick, TW);
        Oracle.OracleSource memory src = Oracle.OracleSource({
            uniswapPool: IUniswapV3Pool(address(pool)),
            twapSecs: TW,
            uniswapInverted: false,
            decimals: dec,
            isUsdPar: false
        });
        vm.prank(OWNER);
        oracle.addAsset(key, src);
    }

    function _route(address pool) internal pure returns (V3PoolSelector.Route memory r) {
        r.pools = new address[](1);
        r.fees = new uint24[](1);
        r.zeroForOne = new bool[](1);
        r.pools[0] = pool;
        r.fees[0] = 500;
        r.zeroForOne[0] = true;
        r.length = 1;
    }

    function _routes(bytes32 key, MockV3Pool[] memory pools) internal {
        V3PoolSelector.Route[] memory rs = new V3PoolSelector.Route[](pools.length);
        for (uint256 i = 0; i < pools.length; i++) {
            rs[i] = _route(address(pools[i]));
        }
        vm.prank(DISCO);
        oracle.setRouteOracle(key, rs, TW);
    }

    function _pool(int24 tick) internal returns (MockV3Pool p) {
        p = new MockV3Pool(ASSET_ADDR, QUOTE, 1);
        p.setMeanTick(tick, TW);
    }

    function _one(bytes32 key, int24 tick) internal returns (MockV3Pool p) {
        p = _pool(tick);
        MockV3Pool[] memory ps = new MockV3Pool[](1);
        ps[0] = p;
        _routes(key, ps);
    }

    function _tripLegacy(bytes32 key) internal returns (KillCumPool pool) {
        pool = _legacy(key, 1500, 18); // ~16% above 1.0
        vm.prank(GOV);
        oracle.setFallbackPrice(key, 1e18);
        oracle.tripCircuitBreaker(key, 0);
        assertTrue(oracle.circuitBreaker(key), "precondition: breaker tripped");
    }

    // ------------------------------------------------------------------
    // Circuit breaker
    // ------------------------------------------------------------------

    /// @notice Kills OR01 (getPrice's top-level breaker gate dropped). With a
    ///         route set present, the median path returns BEFORE the legacy
    ///         tier's own breaker check - so the top gate is the only thing
    ///         that stops a tripped asset from pricing.
    function test_Kill_TrippedBreaker_BlocksRouteMedianPrice() public {
        _tripLegacy(K);
        _one(K, 0);
        vm.expectRevert(abi.encodeWithSelector(Oracle.CircuitBreakerTripped.selector, K));
        oracle.getPrice(K);
    }

    /// @notice Kills OR11 (isPriceSafe's breaker check dropped). A tripped
    ///         breaker stays latched until governance resets it, even after
    ///         the two tiers agree again.
    function test_Kill_TrippedBreaker_StaysUnsafeAfterSourcesReconverge() public {
        KillCumPool pool = _tripLegacy(K);
        pool.setMeanTick(0, TW); // UV3 back to 1.0 == fallback
        assertFalse(oracle.isPriceSafe(K), "breaker latched: unsafe");
    }

    /// @notice Kills OR15 (trip threshold loosened to half). A ~7.2% move
    ///         (tick 700) is above max deviation (5%) but below the 10% trip
    ///         threshold: the permissionless trip must refuse it.
    function test_Kill_Trip_BelowThreshold_Reverts() public {
        KillCumPool pool = _legacy(K, 0, 18);
        vm.prank(GOV);
        oracle.setFallbackPrice(K, 1e18);
        pool.setMeanTick(700, TW);
        vm.expectPartialRevert(Oracle.DeviationBelowTripThreshold.selector);
        oracle.tripCircuitBreaker(K, 0);
        assertFalse(oracle.circuitBreaker(K), "not tripped");
    }

    // ------------------------------------------------------------------
    // Route median anchor (isPriceSafe / commitMedianPrice)
    // ------------------------------------------------------------------

    /// @notice Kills OR13 (isPriceSafe treats any median as safe). A median
    ///         that jumped 20% away from the committed anchor, with no legacy
    ///         tier, is NOT safe - getPrice reverts for it, so isPriceSafe
    ///         must agree.
    function test_Kill_MedianOutsideAnchorBand_IsUnsafe() public {
        MockV3Pool p = _one(K, 0);
        oracle.commitMedianPrice(K); // anchor = 1.0
        p.setMeanTick(1823, TW); // ~1.20
        assertFalse(oracle.isPriceSafe(K), "median outside the anchor band is unsafe");
        vm.expectRevert();
        oracle.getPrice(K);
    }

    /// @notice Kills OR28 (anchor jumps straight to the new median) and OR29
    ///         (anchor updates without the 1h interval). An out-of-band median
    ///         moves the anchor by at most maxDeviationPct per committed hour.
    function test_Kill_AnchorStepBoundedAndRateLimited() public {
        MockV3Pool p = _one(K, 0);
        oracle.commitMedianPrice(K);
        uint256 a0 = oracle.lastGoodMedian(K);
        assertEq(a0, 1e18, "first commit seeds the anchor");

        p.setMeanTick(1823, TW); // ~1.20
        oracle.commitMedianPrice(K); // same hour: no anchor move
        assertEq(oracle.lastGoodMedian(K), a0, "anchor rate-limited to once per interval");

        ts += 3600;
        vm.warp(ts);
        oracle.commitMedianPrice(K);
        assertEq(oracle.lastGoodMedian(K), a0 + a0 * 5 / 100, "anchor steps by exactly maxDeviationPct");
    }

    // ------------------------------------------------------------------
    // Route median math
    // ------------------------------------------------------------------

    /// @notice Kills OR26 (even-count median takes the upper middle). With
    ///         two survivors the median is their mean.
    function test_Kill_EvenMedian_IsMeanOfMiddlePair() public {
        MockV3Pool[] memory ps = new MockV3Pool[](2);
        ps[0] = _pool(0);
        ps[1] = _pool(1000);
        _routes(K, ps);
        uint256 a = _single(0);
        uint256 b = _single(1000);
        assertEq(oracle.getMedianRoutePrice(K), (a + b) / 2, "mean of the middle pair");
    }

    function _single(int24 tick) internal returns (uint256) {
        bytes32 key = keccak256(abi.encode("single", tick));
        _one(key, tick);
        return oracle.getMedianRoutePrice(key);
    }

    /// @notice Kills OR24 (terminal-quote normalization dropped) and OR25
    ///         (quote with its OWN route set used as an exogenous price). A
    ///         route quoted in token Q is multiplied by Q's USD price only when
    ///         Q is priced exogenously (legacy tier), never through another
    ///         route median.
    function test_Kill_RouteNormalizedByExogenousQuotePrice() public {
        _legacy(QUOTE_KEY, 6932, 18); // quote token ~2.0 USD
        (uint256 qPx,) = oracle.getPrice(QUOTE_KEY);
        _one(K, 0); // 1 asset = 1 quote
        assertEq(oracle.getMedianRoutePrice(K), qPx, "asset priced at 1 quote = quote's USD price");

        // Now give the quote a route set of its own (priced at ~2.0 against
        // an unpriced token Q2): it is no longer exogenous, so the asset
        // falls back to the raw 1e18 quote ratio instead of being scaled by
        // the quote's own route median.
        MockV3Pool qp = new MockV3Pool(QUOTE, address(0xC0DE2), 1);
        qp.setMeanTick(6932, TW);
        MockV3Pool[] memory qps = new MockV3Pool[](1);
        qps[0] = qp;
        _routes(QUOTE_KEY, qps);
        assertGt(oracle.getMedianRoutePrice(QUOTE_KEY), 1.9e18, "precondition: quote's own median ~2.0");
        assertEq(oracle.getMedianRoutePrice(K), 1e18, "endogenous quote: raw price, no normalization");
    }

    // ------------------------------------------------------------------
    // Legacy TWAP tick math
    // ------------------------------------------------------------------

    /// @notice Kills OR20 (negative non-integral mean tick rounded UP). Uniswap
    ///         rounds the mean tick toward -infinity: cumulative delta -1 over
    ///         3600 s is mean tick -1, not 0.
    function test_Kill_NegativeFractionalTick_RoundsDown() public {
        KillCumPool pool = _legacy(K, 0, 18);
        pool.setCumulatives(0, -1);
        (uint256 p,) = oracle.getPrice(K);
        KillCumPool ref = _legacy(bytes32("REF"), -1, 18);
        ref;
        (uint256 pRef,) = oracle.getPrice(bytes32("REF"));
        assertEq(p, pRef, "mean tick floors to -1");
        assertLt(p, 1e18, "strictly below par");
    }

    /// @notice Kills OR22 (sub-18 decimals scaled DOWN). A 6-decimal asset at
    ///         tick 0 (1 raw unit : 1 raw unit) is worth 1e12 per 1e18 unit.
    function test_Kill_SixDecimalAsset_ScaledUp() public {
        _legacy(K, 0, 6);
        (uint256 p,) = oracle.getPrice(K);
        assertEq(p, 1e30, "6-dec asset at tick 0 = 1e30");
    }
}
