// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneMath} from "./Math.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

// -----------------------------------------------------------------
// Minimal interfaces (file-level, not nested in the library — Solidity
// forbids nested contract/interface declarations inside libraries).
//
// WHY: declared in this file so Stream 1 does not add new top-level
// files for the external dep. The Oracle already pulls IUniswapV3Pool
// from contracts/interfaces/IUniswapV3.sol; we additionally need
// `liquidity()` (TVL proxy), `token0/token1` (orientation), and the
// `observe` history-length gate — all documented on the v3-core
// IUniswapV3PoolState interface.
// -----------------------------------------------------------------

interface IUniswapV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface IUniswapV3PoolMinimal {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function liquidity() external view returns (uint128);
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128);
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        );
}

/// @title  V3PoolSelector
/// @notice REMEDIATION (Stream 1 / Phase O): permissionless onboarding picks
///         an oracle route from Uniswap V3 pools. This library enumerates
///         candidate 1-hop and 2-hop routes for `(asset, quote)`, computes
///         per-route TVL and TWAP, and gates routes by minimum observation
///         history.
/// @dev    Mirrors quint/solidity_lift/onboarding_oracle_voting.qnt — the
///         `Route` type, `route_tvl`, and the 2-hop bound. Pool reads use
///         local minimal interfaces so the heavy uniswap-v3-core dep tree
///         does not leak into the build.
library V3PoolSelector {
    // -----------------------------------------------------------------
    // Types
    // -----------------------------------------------------------------

    /// @notice Mirrors the Quint `Route` shape: a list of up to 2 hops.
    /// @param  pools       per-hop pool address
    /// @param  fees        per-hop fee tier (e.g. 500, 3000, 10_000)
    /// @param  zeroForOne  true iff the asset is token0 in this hop (per-hop)
    /// @param  length      1 (direct) or 2 (asset→WETH→quote)
    struct Route {
        address[] pools;
        uint24[] fees;
        bool[] zeroForOne;
        uint8 length;
    }

    /// @notice Canonical fee tiers we enumerate. The mainnet V3 factory
    ///         supports 100/500/3000/10000 — we include the lower-fee tiers
    ///         even though they were enabled by governance later; an empty
    ///         (zero) `getPool` reply is a non-issue.
    uint24 internal constant FEE_LOWEST = 100;
    uint24 internal constant FEE_LOW = 500;
    uint24 internal constant FEE_MEDIUM = 3000;
    uint24 internal constant FEE_HIGH = 10_000;

    // -----------------------------------------------------------------
    // Enumeration — direct pairs and 2-hop via WETH
    // -----------------------------------------------------------------

    /// @notice Enumerate candidate routes for `asset`:
    ///         * 1-hop: `(asset, quote)` across the 4 fee tiers, for every
    ///           `quote` in `quoteTokens`.
    ///         * 2-hop: `(asset, WETH, quote)` — only when `quote != WETH`.
    /// @dev    Mirrors quint/solidity_lift/onboarding_oracle_voting.qnt
    ///         action `RegisterAsset` candidate set. Routes returned here
    ///         are unfiltered; callers gate by `routeHasMinObservationHistory`
    ///         then rank by `routeTvl`.
    /// @param  factory      UniswapV3Factory
    /// @param  asset        asset to onboard
    /// @param  quoteTokens  reference quote tokens (e.g. USDC, USDT, DAI)
    /// @param  weth         WETH address used for 2-hop bridging
    /// @dev Enumeration context threaded through the append helpers below.
    ///      WHY a struct: the monolithic enumerate function's frame
    ///      (quoteTokens/weth/asset/q/f1/f2/n + route buffers) overflows the
    ///      Yul stack under coverage instrumentation even with
    ///      `--ir-minimum` ("Variable expr_*_mpos is 1 too deep"). Boxing
    ///      the shared state into one memory pointer keeps every helper
    ///      frame shallow; behavior is unchanged.
    struct EnumCtx {
        IUniswapV3Factory fac;
        address asset;
        address weth;
        uint24[4] fees;
        Route[] buf;
        uint256 n;
    }

    function enumerateCandidateRoutes(
        address factory,
        address asset,
        address[] memory quoteTokens,
        address weth
    ) internal view returns (Route[] memory routes) {
        // [STEP CR-1: size the buffer up front.]
        // WHY: solidity dynamic-memory arrays are fixed at instantiation;
        // we over-allocate to the max matrix then shrink in CR-4.
        EnumCtx memory ctx;
        ctx.fac = IUniswapV3Factory(factory);
        ctx.asset = asset;
        ctx.weth = weth;
        ctx.fees = [FEE_LOWEST, FEE_LOW, FEE_MEDIUM, FEE_HIGH];
        ctx.buf = new Route[](
            quoteTokens.length * ctx.fees.length // 1-hop
                + quoteTokens.length * ctx.fees.length * ctx.fees.length // 2-hop matrix
        );
        // [/STEP CR-1]

        _appendDirectRoutes(ctx, quoteTokens); // [STEP CR-2]
        _appendTwoHopRoutes(ctx, quoteTokens); // [STEP CR-3]

        // [STEP CR-4: shrink to actual count.]
        routes = new Route[](ctx.n);
        for (uint256 i = 0; i < ctx.n; i++) {
            routes[i] = ctx.buf[i];
        }
        // [/STEP CR-4]
    }

    /// @dev [STEP CR-2: direct pairs] `(asset, quote)` across the 4 fee tiers.
    function _appendDirectRoutes(EnumCtx memory ctx, address[] memory quoteTokens) private view {
        for (uint256 q = 0; q < quoteTokens.length; q++) {
            address quote = quoteTokens[q];
            if (quote == address(0) || quote == ctx.asset) continue;
            for (uint256 f = 0; f < ctx.fees.length; f++) {
                address pool = ctx.fac.getPool(ctx.asset, quote, ctx.fees[f]);
                if (pool == address(0)) continue;
                // WHY: per-hop zeroForOne — true iff `asset` is the token0
                // side of the pool. The TWAP math in Oracle uses this to
                // decide whether to invert the tick→price reading.
                bool isAssetToken0 = IUniswapV3PoolMinimal(pool).token0() == ctx.asset;

                ctx.buf[ctx.n].pools = _single(pool);
                ctx.buf[ctx.n].fees = _singleFee(ctx.fees[f]);
                ctx.buf[ctx.n].zeroForOne = _singleBool(isAssetToken0);
                ctx.buf[ctx.n].length = 1;
                ctx.n++;
            }
        }
    }

    /// @dev [STEP CR-3: 2-hop via WETH] `(asset, WETH, quote)`; 2-hop max per
    ///      spec §7 / Quint `hop_count_ok`.
    function _appendTwoHopRoutes(EnumCtx memory ctx, address[] memory quoteTokens) private view {
        if (ctx.weth == address(0) || ctx.weth == ctx.asset) return;
        for (uint256 q = 0; q < quoteTokens.length; q++) {
            address quote = quoteTokens[q];
            if (quote == address(0) || quote == ctx.asset || quote == ctx.weth) continue;

            for (uint256 f1 = 0; f1 < ctx.fees.length; f1++) {
                address pool1 = ctx.fac.getPool(ctx.asset, ctx.weth, ctx.fees[f1]);
                if (pool1 == address(0)) continue;
                bool isAssetToken0 = IUniswapV3PoolMinimal(pool1).token0() == ctx.asset;

                _appendSecondHops(ctx, quote, pool1, ctx.fees[f1], isAssetToken0);
            }
        }
    }

    /// @dev [STEP CR-3 inner] second hop `(WETH, quote)` across the 4 fee tiers.
    function _appendSecondHops(
        EnumCtx memory ctx,
        address quote,
        address pool1,
        uint24 fee1,
        bool isAssetToken0
    ) private view {
        for (uint256 f2 = 0; f2 < ctx.fees.length; f2++) {
            address pool2 = ctx.fac.getPool(ctx.weth, quote, ctx.fees[f2]);
            if (pool2 == address(0)) continue;
            bool isWethToken0 = IUniswapV3PoolMinimal(pool2).token0() == ctx.weth;

            ctx.buf[ctx.n].pools = _pair(pool1, pool2);
            ctx.buf[ctx.n].fees = _pairFee(fee1, ctx.fees[f2]);
            ctx.buf[ctx.n].zeroForOne = _pairBool(isAssetToken0, isWethToken0);
            ctx.buf[ctx.n].length = 2;
            ctx.n++;
        }
    }

    // -----------------------------------------------------------------
    // TVL — averaged per-pool liquidity proxy
    // -----------------------------------------------------------------

    /// @notice Returns the route's TVL as the AVERAGE of per-pool
    ///         harmonic-mean TWAP liquidity across hops.
    /// @dev    H12: ranks by the manipulation-resistant harmonic-mean in-range
    ///         liquidity over `secondsAgo` (the same measure `evalRoute`/
    ///         `_hopTwapLiq` use for the §4 trusted-reserve floor), NOT the spot
    ///         `liquidity()` reading. Spot liquidity can be inflated within a
    ///         single block via a JIT mint/burn, which let an attacker get a
    ///         thin or attacker-controlled pool ranked highest and selected as
    ///         the asset's canonical price route — after which its (thin, and
    ///         thus cheaply-manipulable) TWAP becomes the price feed. Averaging
    ///         over the TWAP window neutralizes the single-block inflation.
    ///         A hop with unreadable price (`hopPx == 0`) or zero TWAP depth
    ///         ranks the route at/near 0. Returns 0 for empty/malformed routes.
    function routeTvl(Route memory route, uint32 secondsAgo) internal view returns (uint256) {
        if (route.length == 0 || secondsAgo == 0) return 0;
        uint256 sum;
        for (uint8 i = 0; i < route.length; i++) {
            address pool = route.pools[i];
            if (pool == address(0)) return 0;
            (uint256 hopPx, uint128 harmonicLiq,) = _hopTwapLiq(pool, secondsAgo, route.zeroForOne[i]);
            if (hopPx == 0) return 0; // unreadable hop ⇒ not a valid route
            sum += uint256(harmonicLiq);
        }
        return sum / route.length;
    }

    // -----------------------------------------------------------------
    // Observation history — TWAP availability gate
    // -----------------------------------------------------------------

    /// @notice True iff every pool in the route has enough observation
    ///         history to support an `observe([secondsAgo, 0])` call.
    /// @dev    We probe with a single try/observe; if the pool reverts (OLD
    ///         error) we fail closed for the route. This matches Oracle's
    ///         existing `_readUniswap` pattern.
    function routeHasMinObservationHistory(Route memory route, uint32 minSecs)
        internal
        view
        returns (bool)
    {
        if (route.length == 0) return false;
        uint32[] memory ago = new uint32[](2);
        ago[0] = minSecs;
        ago[1] = 0;

        for (uint8 i = 0; i < route.length; i++) {
            address pool = route.pools[i];
            if (pool == address(0)) return false;
            try IUniswapV3PoolMinimal(pool).observe(ago) returns (int56[] memory, uint160[] memory) {
                // pool has at least `minSecs` of history.
            } catch {
                return false;
            }
        }
        return true;
    }

    // -----------------------------------------------------------------
    // TWAP — per-route price
    // -----------------------------------------------------------------

    /// @notice Compute the route's TWAP as the product of per-hop TWAPs.
    /// @dev    Returns price scaled to 18 decimals. For each hop we compute
    ///         the geometric mean tick over `secondsAgo` and convert tick
    ///         → price. The 2-hop composition is `p1 * p2 / 1e18`. Returns
    ///         0 on any failure so the caller can drop the route (matches
    ///         median's "ignore zero" semantics in the Quint module).
    function getRouteTwap(Route memory route, uint32 secondsAgo) internal view returns (uint256) {
        if (route.length == 0 || secondsAgo == 0) return 0;

        uint256 acc = 1e18;
        for (uint8 i = 0; i < route.length; i++) {
            uint256 hopPx = _hopTwap(route.pools[i], secondsAgo, route.zeroForOne[i]);
            if (hopPx == 0) return 0;
            // [STEP RT-1: compose via 1e18 fixed-point multiplication.]
            // WHY: each `hopPx` is already in 18-decimal canonical units.
            // acc starts at 1e18 ⇒ after first hop, acc = hopPx; after
            // second hop, acc = (hopPx1 * hopPx2) / 1e18.
            acc = _tryMulRatio(acc, hopPx, 1e18);
            if (acc == 0) return 0;
            // [/STEP RT-1]
        }
        return acc;
    }

    // -----------------------------------------------------------------
    // Route health evaluation — TWAP + manipulation-cost depth
    // (specs/ORACLE_ROUTE_HEALTH.md §4)
    // -----------------------------------------------------------------

    /// @notice Per-route evaluation used by the Oracle survivor scan and the
    ///         LtvDisco entry gate. Bundles the route TWAP with the
    ///         hop[0] trusted-side virtual reserve — the quote/bridge-token
    ///         depth that sets the cost of manipulating this route's price.
    /// @param  price18           route TWAP (18-dec); 0 iff any hop is unreadable
    /// @param  trustedToken      hop[0]'s NON-asset token (the quote or bridge)
    /// @param  trustedReserveRaw hop[0] trusted-side virtual reserve at the
    ///                           TWAP price, in `trustedToken` native units.
    ///                           The caller values this in USD via the trusted
    ///                           token's own (exogenous) oracle and compares it
    ///                           to the per-quote-token floor — the asset's own
    ///                           manipulable price never enters the gate (§4).
    struct RouteEval {
        uint256 price18;
        address trustedToken;
        uint256 trustedReserveRaw;
    }

    /// @notice Evaluate `route` over `secondsAgo`: route TWAP (all hops) plus
    ///         hop[0]'s trusted-side depth, derived from the **harmonic-mean
    ///         in-range liquidity** over the window (manipulation-resistant —
    ///         not flash-inflatable spot liquidity) priced at the **TWAP**
    ///         sqrtPrice (manipulation-resistant by construction).
    /// @dev    Rides the SAME `observe()` call that yields the TWAP — the
    ///         `secondsPerLiquidityCumulativeX128` array is already returned and
    ///         was previously discarded. Returns `price18 == 0` on ANY hop
    ///         failure so the caller's survivor filter drops the route.
    ///         The trusted-side reserve uses hop[0] (asset-proximal); for a
    ///         2-hop `asset→WETH→quote` route the bridge↔quote leg is a
    ///         canonical major pair assumed deep — documented limitation (§4).
    function evalRoute(Route memory route, uint32 secondsAgo)
        internal
        view
        returns (RouteEval memory e)
    {
        if (route.length == 0 || secondsAgo == 0) return e; // price18 == 0

        uint256 acc = 1e18;
        for (uint8 i = 0; i < route.length; i++) {
            (uint256 hopPx, uint128 harmonicLiq, int24 meanTick) =
                _hopTwapLiq(route.pools[i], secondsAgo, route.zeroForOne[i]);
            // Fail closed on PRICE only: an unreadable hop ⇒ the route is not a
            // survivor at all. Liquidity (`harmonicLiq`) is INDEPENDENT — a
            // zero seconds-per-liquidity delta leaves the price valid and only
            // zeroes the depth, so the route still prices when no floor applies
            // (back-compat) but fails the floor closed when one does (§4).
            if (hopPx == 0) {
                e.price18 = 0;
                e.trustedReserveRaw = 0;
                return e;
            }
            acc = _tryMulRatio(acc, hopPx, 1e18);
            if (acc == 0) {
                e.price18 = 0;
                e.trustedReserveRaw = 0;
                return e;
            }

            if (i == 0) {
                // [STEP ER-1: hop[0] trusted-side virtual reserve.]
                // sqrtP is the pool-convention sqrtPrice(token1/token0) at the
                // TWAP mean tick — NOT the asset-oriented price. Virtual
                // reserves at sqrtP: reserve1 = L·sqrtP/2^96, reserve0 =
                // L·2^96/sqrtP. The trusted token is the non-asset side:
                // asset==token0 (zeroForOne[0]==true) ⇒ trusted is token1.
                // `trustedReserveRaw` stays 0 when liquidity is unknown
                // (splDelta == 0) ⇒ the floor check fails closed.
                bool assetIsToken0 = route.zeroForOne[0];
                e.trustedToken = assetIsToken0
                    ? IUniswapV3PoolMinimal(route.pools[0]).token1()
                    : IUniswapV3PoolMinimal(route.pools[0]).token0();
                if (harmonicLiq > 0) {
                    uint160 sqrtP = _getSqrtRatioAtTick(meanTick);
                    e.trustedReserveRaw = assetIsToken0
                        ? MembraneMath.mulRatio(uint256(harmonicLiq), uint256(sqrtP), 1 << 96)
                        : MembraneMath.mulRatio(uint256(harmonicLiq), 1 << 96, uint256(sqrtP));
                }
                // [/STEP ER-1]
            }
        }
        e.price18 = acc;
    }

    /// @dev Like `_hopTwap` but ALSO returns the harmonic-mean in-range
    ///      liquidity over the window and the raw mean tick. Returns
    ///      `(0, 0, 0)` on observe failure, and `(price, 0, tick)` when the
    ///      seconds-per-liquidity delta is zero (so the caller fails the route
    ///      closed rather than dividing by zero). Mirrors Uniswap
    ///      `OracleLibrary.consult`'s harmonic-mean-liquidity formula.
    function _hopTwapLiq(address pool, uint32 secondsAgo, bool assetIsToken0)
        private
        view
        returns (uint256 price, uint128 harmonicLiq, int24 meanTick)
    {
        uint32[] memory ago = new uint32[](2);
        ago[0] = secondsAgo;
        ago[1] = 0;
        try IUniswapV3PoolMinimal(pool).observe(ago) returns (
            int56[] memory tickCumulatives, uint160[] memory secondsPerLiqX128
        ) {
            if (tickCumulatives.length < 2 || secondsPerLiqX128.length < 2) return (0, 0, 0);

            int56 delta = tickCumulatives[1] - tickCumulatives[0];
            meanTick = int24(delta / int56(int32(secondsAgo)));
            if (delta < 0 && (delta % int56(int32(secondsAgo)) != 0)) {
                meanTick--;
            }
            price = _tickToPriceCanonical(pool, meanTick, assetIsToken0);
            if (price == 0) return (0, 0, meanTick);

            // [STEP HL-1: harmonic-mean liquidity = (secondsAgo << 128) / Δspl.]
            // Δspl is intentionally computed with wrapping uint160 subtraction —
            // V3 accumulates secondsPerLiquidityCumulativeX128 modulo 2^160.
            uint160 splDelta;
            unchecked {
                splDelta = secondsPerLiqX128[1] - secondsPerLiqX128[0];
            }
            if (splDelta == 0) return (price, 0, meanTick); // FAIL-CLOSED div-by-zero guard
            harmonicLiq = uint128((uint256(secondsAgo) << 128) / uint256(splDelta));
            // [/STEP HL-1]
        } catch {
            return (0, 0, 0);
        }
    }

    // -----------------------------------------------------------------
    // Maturity & authenticity gates (entry-only; §5)
    // -----------------------------------------------------------------

    /// @notice Minimum `observationCardinality` across the route's hops — a
    ///         non-forgeable lower bound on the number of distinct blocks each
    ///         pool has been observed across (cardinality advances ≤ once per
    ///         block, on writes only). Used as the "pool isn't freshly spun
    ///         up" maturity proof (§5). Returns 0 if any hop reverts on
    ///         `slot0()` (fail closed).
    function routeMinCardinality(Route memory route) internal view returns (uint16 minCard) {
        if (route.length == 0) return 0;
        minCard = type(uint16).max;
        for (uint8 i = 0; i < route.length; i++) {
            try IUniswapV3PoolMinimal(route.pools[i]).slot0() returns (
                uint160, int24, uint16, uint16 observationCardinality, uint16, uint8, bool
            ) {
                if (observationCardinality < minCard) minCard = observationCardinality;
            } catch {
                return 0;
            }
        }
    }

    /// @notice True iff every hop's pool is the canonical CREATE2 pool the V3
    ///         `factory` returns for that hop's `(token0, token1, fee)` —
    ///         rejects a contract that merely mimics `IUniswapV3Pool` and
    ///         returns attacker-chosen `observe()` data (§5). Fails closed on
    ///         any read revert or `factory == address(0)`.
    function routeIsCanonical(address factory, Route memory route) internal view returns (bool) {
        if (factory == address(0) || route.length == 0) return false;
        for (uint8 i = 0; i < route.length; i++) {
            address pool = route.pools[i];
            if (pool == address(0)) return false;
            try IUniswapV3PoolMinimal(pool).token0() returns (address t0) {
                try IUniswapV3PoolMinimal(pool).token1() returns (address t1) {
                    address canonical =
                        IUniswapV3Factory(factory).getPool(t0, t1, route.fees[i]);
                    if (canonical != pool) return false;
                } catch {
                    return false;
                }
            } catch {
                return false;
            }
        }
        return true;
    }

    /// @notice The route's TERMINAL quote token — the pricing denomination
    ///         (specs/ORACLE_ROUTE_HEALTH.md §14.2). It is the non-input token
    ///         of the LAST hop: for a 1-hop `asset→quote` route the non-asset
    ///         side; for a 2-hop `asset→WETH→quote` route the non-WETH side of
    ///         hop[1] (i.e. the final quote, NOT the WETH bridge). Distinct
    ///         from `evalRoute`'s hop[0] `trustedToken` used by the §4 floor.
    function routeTerminalQuote(Route memory route) internal view returns (address) {
        if (route.length == 0) return address(0);
        uint8 last = route.length - 1;
        address pool = route.pools[last];
        // zeroForOne[last] is true iff the hop's INPUT token (asset for hop0,
        // WETH for hop1) is token0 ⇒ the quote is the other side.
        return route.zeroForOne[last]
            ? IUniswapV3PoolMinimal(pool).token1()
            : IUniswapV3PoolMinimal(pool).token0();
    }

    // -----------------------------------------------------------------
    // Volatility proxy — |spot − twap| / twap on the first hop
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (Phase O.1.A): per-route volatility proxy used by
    ///         `LtvDisco.projectedStartingLtv` to rank candidate routes.
    ///         Reads the first hop's spot price from `slot0()`, compares
    ///         against the route's TWAP over `twapSecs`, and returns the
    ///         relative deviation in 1e18 fixed-point.
    /// @dev    For multi-hop routes, only the first hop is sampled — it is
    ///         the bottleneck in price discovery (the second hop normalizes
    ///         the bridge token to the quote, so its volatility is a
    ///         second-order effect). Result is capped at 1e18 (=100%); a
    ///         broken pool or zero TWAP returns the cap (max volatility ⇒
    ///         score collapses to zero in the caller).
    /// @param  r          route to score
    /// @param  twapSecs   TWAP window — must match `ROUTE_TWAP_SECS` in
    ///                    LtvDisco so the comparison is apples-to-apples.
    function routeVolProxy(Route memory r, uint32 twapSecs) internal view returns (uint256) {
        if (r.length == 0 || twapSecs == 0) return 1e18;
        address pool = r.pools[0];
        if (pool == address(0)) return 1e18;

        // [STEP VP-1: read TWAP via the existing _hopTwap helper.]
        // WHY: a route may have a broken second hop; we only need the first
        // hop's TWAP for the proxy, so we bypass `getRouteTwap` (which
        // composes both hops).
        uint256 twap = _hopTwap(pool, twapSecs, r.zeroForOne[0]);
        if (twap == 0) return 1e18;
        // [/STEP VP-1]

        // [STEP VP-2: read spot via slot0().sqrtPriceX96 → price.]
        // WHY: slot0 returns the current pool tick (sqrt-encoded); the
        // current tick is the spot. We square the X96 ratio to get the raw
        // token1/token0 price, scale to 1e18, and optionally invert per the
        // hop's orientation flag (`zeroForOne[0]` means asset is token0;
        // in that case we don't invert).
        uint256 spot;
        try IUniswapV3PoolMinimal(pool).slot0() returns (
            uint160 sqrtPriceX96,
            int24,
            uint16,
            uint16,
            uint16,
            uint8,
            bool
        ) {
            if (sqrtPriceX96 == 0) return 1e18;
            spot = _sqrtToPriceCanonical(pool, sqrtPriceX96, r.zeroForOne[0]);
        } catch {
            return 1e18;
        }
        if (spot == 0) return 1e18;
        // [/STEP VP-2]

        // [STEP VP-3: |spot - twap| × 1e18 / twap, capped at 1e18.]
        uint256 diff = spot > twap ? spot - twap : twap - spot;
        uint256 dev = diff >= twap ? 1e18 : MembraneMath.mulRatio(diff, 1e18, twap);
        if (dev > 1e18) dev = 1e18;
        return dev;
        // [/STEP VP-3]
    }

    // -----------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------

    function _hopTwap(address pool, uint32 secondsAgo, bool assetIsToken0) private view returns (uint256) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = secondsAgo;
        ago[1] = 0;
        try IUniswapV3PoolMinimal(pool).observe(ago) returns (
            int56[] memory tickCumulatives, uint160[] memory
        ) {
            if (tickCumulatives.length < 2) return 0;
            int56 delta = tickCumulatives[1] - tickCumulatives[0];
            int24 meanTick = int24(delta / int56(int32(secondsAgo)));
            if (delta < 0 && (delta % int56(int32(secondsAgo)) != 0)) {
                meanTick--;
            }
            return _tickToPriceCanonical(pool, meanTick, assetIsToken0);
        } catch {
            return 0;
        }
    }

    /// @dev Whole-output-token / whole-input-token price, scaled by 1e18.
    ///      Pool ticks encode native atomic units, so decimal adjustment must
    ///      precede rounding (including inversion of a sub-wei atomic ratio).
    function _tickToPriceCanonical(address pool, int24 tick, bool inputIsToken0)
        private view returns (uint256)
    {
        if (tick < -887_272 || tick > 887_272) return 0;
        return _sqrtToPriceCanonical(pool, _getSqrtRatioAtTick(tick), inputIsToken0);
    }

    function _sqrtToPriceCanonical(address pool, uint160 sqrtP, bool inputIsToken0)
        private view returns (uint256)
    {
        (bool ok0, uint256 token0) = _readWord(pool, IUniswapV3PoolMinimal.token0.selector);
        (bool ok1, uint256 token1) = _readWord(pool, IUniswapV3PoolMinimal.token1.selector);
        if (!ok0 || !ok1 || token0 > type(uint160).max || token1 > type(uint160).max) return 0;
        (ok0, token0) = _readWord(address(uint160(token0)), IERC20Metadata.decimals.selector);
        (ok1, token1) = _readWord(address(uint160(token1)), IERC20Metadata.decimals.selector);
        if (!ok0 || !ok1 || token0 > type(uint8).max || token1 > type(uint8).max || sqrtP == 0) return 0;
        int256 exponent = inputIsToken0
            ? int256(18 + token0) - int256(token1)
            : int256(18 + token1) - int256(token0);
        return _scaledSqrtRatio(sqrtP, !inputIsToken0, exponent);
    }

    /// @dev A metadata getter normally needs a few storage reads; 50k gas
    ///      also allows common proxy/delegatecall implementations, while a
    ///      hostile getter can consume at most this fixed budget per call.
    ///      ERC20 decimals() and V3 token0()/token1() each return one ABI word.
    ///      Copy only that word and reject noncanonical return lengths, so a
    ///      return-data bomb cannot force allocation/copying in the caller.
    function _readWord(address target, bytes4 selector) private view returns (bool ok, uint256 word) {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            ok := staticcall(50000, target, ptr, 4, ptr, 32)
            ok := and(ok, eq(returndatasize(), 32))
            word := mload(ptr)
        }
        if (!ok) word = 0;
    }

    /// @dev Exact floor of (sqrtP^2 / 2^192), or its reciprocal, times
    ///      10^exponent. The square and fractional remainder retain 512 bits;
    ///      decimal digits are expanded BEFORE the single final rounding.
    ///      All uint8 decimal values are supported. Only a zero-rounded or
    ///      uint256-unrepresentable price returns 0. No saturation or powers
    ///      of ten that could overflow for large metadata values are used.
    function _scaledSqrtRatio(uint160 sqrtP, bool invert, int256 exponent)
        private pure returns (uint256 q)
    {
        (uint256 squareHi, uint256 squareLo) = _fullProduct(sqrtP, sqrtP);
        uint256 denHi;
        uint256 denLo;
        uint256 remHi;
        uint256 remLo;
        if (invert) {
            denHi = squareHi;
            denLo = squareLo;
            if (denHi == 0) {
                q = (1 << 192) / denLo;
                remLo = (1 << 192) % denLo;
            } else {
                remLo = 1 << 192;
            }
        } else {
            denLo = 1 << 192;
            q = (squareHi << 64) | (squareLo >> 192);
            remLo = squareLo & ((1 << 192) - 1);
        }
        // floor(floor(x) / 10^n) == floor(x / 10^n).
        while (exponent < 0 && q != 0) {
            q /= 10;
            ++exponent;
        }
        if (exponent < 0) return 0;
        for (int256 i = 0; i < exponent; ++i) {
            if (q > type(uint256).max / 10) return 0;
            uint256 digit;
            if (denHi == 0) {
                digit = MembraneMath.mulRatio(remLo, 10, denLo);
                remLo = mulmod(remLo, 10, denLo);
            } else {
                // rem < denominator <= 320 bits; multiplying by 10 fits 512.
                (uint256 carry, uint256 low) = _fullProduct(remLo, 10);
                remHi = remHi * 10 + carry;
                remLo = low;
                while (remHi > denHi || (remHi == denHi && remLo >= denLo)) {
                    unchecked {
                        remHi = remHi - denHi - (remLo < denLo ? 1 : 0);
                        remLo -= denLo;
                    }
                    ++digit; // quotient digit is at most 9
                }
            }
            q *= 10;
            if (q > type(uint256).max - digit) return 0;
            q += digit;
        }
    }

    function _fullProduct(uint256 a, uint256 b) private pure returns (uint256 hi, uint256 lo) {
        assembly ("memory-safe") {
            let mm := mulmod(a, b, not(0))
            lo := mul(a, b)
            hi := sub(sub(mm, lo), lt(mm, lo))
        }
    }

    /// @dev mulDiv with an explicit overflow guard: invalid prices must be
    ///      dropped, rather than reverting an entire oracle survivor scan.
    function _tryMulRatio(uint256 a, uint256 b, uint256 denominator) private pure returns (uint256) {
        (uint256 hi,) = _fullProduct(a, b);
        if (denominator == 0 || hi >= denominator) return 0;
        return MembraneMath.mulRatio(a, b, denominator);
    }

    function _getSqrtRatioAtTick(int24 tick) private pure returns (uint160 sqrtRatioX96) {
        unchecked {
            uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
            uint256 ratio = absTick & 0x1 != 0 ? 0xfffcb933bd6fad37aa2d162d1a594001 : 0x100000000000000000000000000000000;
            if (absTick & 0x2 != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
            if (absTick & 0x4 != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
            if (absTick & 0x8 != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
            if (absTick & 0x10 != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
            if (absTick & 0x20 != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
            if (absTick & 0x40 != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
            if (absTick & 0x80 != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
            if (absTick & 0x100 != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
            if (absTick & 0x200 != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
            if (absTick & 0x400 != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
            if (absTick & 0x800 != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
            if (absTick & 0x1000 != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
            if (absTick & 0x2000 != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
            if (absTick & 0x4000 != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
            if (absTick & 0x8000 != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
            if (absTick & 0x10000 != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
            if (absTick & 0x20000 != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
            if (absTick & 0x40000 != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
            if (absTick & 0x80000 != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;
            if (tick > 0) ratio = type(uint256).max / ratio;
            sqrtRatioX96 = uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
        }
    }

    // -----------------------------------------------------------------
    // Tiny array constructors (Solidity has no literal array syntax in
    // memory). Kept private — purely for `enumerateCandidateRoutes`.
    // -----------------------------------------------------------------

    function _single(address a) private pure returns (address[] memory r) {
        r = new address[](1);
        r[0] = a;
    }

    function _pair(address a, address b) private pure returns (address[] memory r) {
        r = new address[](2);
        r[0] = a;
        r[1] = b;
    }

    function _singleFee(uint24 a) private pure returns (uint24[] memory r) {
        r = new uint24[](1);
        r[0] = a;
    }

    function _pairFee(uint24 a, uint24 b) private pure returns (uint24[] memory r) {
        r = new uint24[](2);
        r[0] = a;
        r[1] = b;
    }

    function _singleBool(bool a) private pure returns (bool[] memory r) {
        r = new bool[](1);
        r[0] = a;
    }

    function _pairBool(bool a, bool b) private pure returns (bool[] memory r) {
        r = new bool[](2);
        r[0] = a;
        r[1] = b;
    }
}
