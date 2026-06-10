// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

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
    function enumerateCandidateRoutes(
        address factory,
        address asset,
        address[] memory quoteTokens,
        address weth
    ) internal view returns (Route[] memory routes) {
        // [STEP CR-1: count valid routes first so we can size the array.]
        // WHY: solidity dynamic-memory arrays are fixed at instantiation;
        // we count then fill in two passes to avoid an unbounded push.
        uint24[4] memory fees = [FEE_LOWEST, FEE_LOW, FEE_MEDIUM, FEE_HIGH];

        uint256 maxRoutes = quoteTokens.length * fees.length // 1-hop
            + quoteTokens.length * fees.length * fees.length; // 2-hop matrix

        Route[] memory buf = new Route[](maxRoutes);
        uint256 n = 0;

        IUniswapV3Factory fac = IUniswapV3Factory(factory);

        // [STEP CR-2: direct pairs.]
        for (uint256 q = 0; q < quoteTokens.length; q++) {
            address quote = quoteTokens[q];
            if (quote == address(0) || quote == asset) continue;
            for (uint256 f = 0; f < fees.length; f++) {
                address pool = fac.getPool(asset, quote, fees[f]);
                if (pool == address(0)) continue;
                // WHY: per-hop zeroForOne — true iff `asset` is the token0
                // side of the pool. The TWAP math in Oracle uses this to
                // decide whether to invert the tick→price reading.
                bool isAssetToken0 = IUniswapV3PoolMinimal(pool).token0() == asset;

                buf[n].pools = _single(pool);
                buf[n].fees = _singleFee(fees[f]);
                buf[n].zeroForOne = _singleBool(isAssetToken0);
                buf[n].length = 1;
                n++;
            }
        }
        // [/STEP CR-2]

        // [STEP CR-3: 2-hop via WETH.]
        // WHY: 2-hop max per spec §7 / Quint `hop_count_ok`.
        if (weth != address(0) && weth != asset) {
            for (uint256 q = 0; q < quoteTokens.length; q++) {
                address quote = quoteTokens[q];
                if (quote == address(0) || quote == asset || quote == weth) continue;

                for (uint256 f1 = 0; f1 < fees.length; f1++) {
                    address pool1 = fac.getPool(asset, weth, fees[f1]);
                    if (pool1 == address(0)) continue;
                    bool isAssetToken0 = IUniswapV3PoolMinimal(pool1).token0() == asset;

                    for (uint256 f2 = 0; f2 < fees.length; f2++) {
                        address pool2 = fac.getPool(weth, quote, fees[f2]);
                        if (pool2 == address(0)) continue;
                        bool isWethToken0 = IUniswapV3PoolMinimal(pool2).token0() == weth;

                        buf[n].pools = _pair(pool1, pool2);
                        buf[n].fees = _pairFee(fees[f1], fees[f2]);
                        buf[n].zeroForOne = _pairBool(isAssetToken0, isWethToken0);
                        buf[n].length = 2;
                        n++;
                    }
                }
            }
        }
        // [/STEP CR-3]

        // [STEP CR-4: shrink to actual count.]
        routes = new Route[](n);
        for (uint256 i = 0; i < n; i++) {
            routes[i] = buf[i];
        }
        // [/STEP CR-4]
    }

    // -----------------------------------------------------------------
    // TVL — averaged per-pool liquidity proxy
    // -----------------------------------------------------------------

    /// @notice Returns the route's TVL as the AVERAGE of per-pool
    ///         `liquidity()` readings across hops.
    /// @dev    Average (not min, not product) per the prompt spec
    ///         (`routeTvl(route) → uint256 — average of per-pool TVLs`).
    ///         A 2-hop route with one shallow leg will rank below a
    ///         direct route with deep liquidity, which is what we want.
    ///         Returns 0 for empty / malformed routes (defensive).
    function routeTvl(Route memory route) internal view returns (uint256) {
        if (route.length == 0) return 0;
        uint256 sum;
        for (uint8 i = 0; i < route.length; i++) {
            address pool = route.pools[i];
            if (pool == address(0)) return 0;
            sum += uint256(IUniswapV3PoolMinimal(pool).liquidity());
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
            acc = (acc * hopPx) / 1e18;
            // [/STEP RT-1]
        }
        return acc;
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
            uint256 priceX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
            uint256 raw = _mulRatio(priceX192, 1e18, 1 << 192);
            // Mirror the hop_twap orientation: if assetIsToken0 ⇒ no invert.
            bool invert = !r.zeroForOne[0];
            if (invert && raw > 0) {
                raw = _mulRatio(1e18, 1e18, raw);
            }
            spot = raw;
        } catch {
            return 1e18;
        }
        if (spot == 0) return 1e18;
        // [/STEP VP-2]

        // [STEP VP-3: |spot - twap| × 1e18 / twap, capped at 1e18.]
        uint256 diff = spot > twap ? spot - twap : twap - spot;
        uint256 dev = (diff * 1e18) / twap;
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
            return _tickToPriceCanonical(meanTick, !assetIsToken0);
        } catch {
            return 0;
        }
    }

    /// @dev Tick → 18-decimal price. Verbatim port of Uniswap V3's
    ///      TickMath logic — same constants as Oracle._getSqrtRatioAtTick.
    function _tickToPriceCanonical(int24 tick, bool invert) private pure returns (uint256) {
        int24 MIN_TICK = -887_272;
        int24 MAX_TICK = 887_272;
        if (tick < MIN_TICK || tick > MAX_TICK) return 0;

        uint160 sqrtRatioX96 = _getSqrtRatioAtTick(tick);
        uint256 priceX192 = uint256(sqrtRatioX96) * uint256(sqrtRatioX96);
        // Pure ratio (no decimal adjustment) — we treat both legs as already
        // canonical from the Oracle's perspective; decimal normalization
        // happens at the boundary (DecimalNormalizer).
        uint256 raw = _mulRatio(priceX192, 1e18, 1 << 192);
        if (invert && raw > 0) {
            raw = _mulRatio(1e18, 1e18, raw);
        }
        return raw;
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

    /// @dev mulDiv helper — same semantics as MembraneMath.mulRatio. Pure.
    function _mulRatio(uint256 a, uint256 b, uint256 denominator) private pure returns (uint256) {
        // unchecked div — Solidity 0.8 reverts on div-by-zero naturally;
        // for the 1<<192 denominator path that cannot happen.
        return (a * b) / denominator;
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
