// Curve StableSwap-NG exit model and the generic DEX depth interface (spec §6.2 "Cooldown asset" DEX leg and
// "DEX depth (launch collateral)" rows; §6.4 slippage references; §6.2 "Chaining").
// Sources (HEAD on 2026-10-04): curvefi/stableswap-ng@911b5b45e4
//   NG  = contracts/main/CurveStableSwapNG.vy        (pool: exchange path, get_D, get_y, _dynamic_fee, _get_p)
//   NGV = contracts/main/CurveStableSwapNGViews.vy   (the `get_dy` the pool delegates to, NG:1700-1711)
// The integer math is ported exactly with bigint, so `curveGetDy` reproduces the contract to the wei for a given state.

import type { Proxy } from '../schema.ts';
import { bisectMax, bisectMin, toFixed, fromFixed } from './math.ts';

export const CURVE_SOURCE = 'curvefi/stableswap-ng@911b5b45e4';

/** `PRECISION = 10**18` (NG:159). */
export const CURVE_PRECISION = 10n ** 18n;
/** `FEE_DENOMINATOR = 10**10` (NG:168). */
export const CURVE_FEE_DENOMINATOR = 10n ** 10n;
/** `A_PRECISION = 100` (NG:176). */
export const CURVE_A_PRECISION = 100n;

// ---------------------------------------------------------------------------------------------------------------------
// Generic depth interface
// ---------------------------------------------------------------------------------------------------------------------

/**
 * A slippage-bounded exit for one asset at one block. USD amounts are the sold asset valued at the reference price
 * (`ref`: the pre-trade mid, or the venue's NAV mark, spec §6.4). Slippage is a fraction: 0.005 = 50 bps.
 * Proceeds of a sale of `usd` are usd·(1 − slippageFor(usd)); the spec §6.2 depth dollars at a limit s are
 * depthAt(s)·(1 − s).
 */
export interface DepthModel {
  id: string;
  ref: 'mid' | 'nav';
  proxy: Proxy;
  midPxUsd: number | null;
  navPxUsd: number | null;
  /** USD sellable with realized slippage ≤ sBps basis points. */
  depthAt(sBps: number): number;
  /** Realized slippage fraction of selling `usd`; null when the model cannot fill that size at all. */
  slippageFor(usd: number): number | null;
}

const PROXY_ORDER: Proxy[] = ['none', 'hourly', 'bound_best', 'bound_worst'];
/** Highest proxy of the inputs (spec §7.1: none < hourly < bound_best < bound_worst). */
export function maxProxy(...ps: Proxy[]): Proxy {
  return ps.reduce((a, b) => (PROXY_ORDER.indexOf(b) > PROXY_ORDER.indexOf(a) ? b : a), 'none' as Proxy);
}

/**
 * Chained exit (spec §6.2 "Chaining"): sell through legs in order, each leg's proceeds feed the next; slippage compounds
 * multiplicatively, 1 − Π(1 − s_k). Each leg's USD is read at that leg's own reference, so chain only legs whose
 * output and next input share a price (e.g. USDe out → USDe in).
 */
export function chainDepth(id: string, legs: DepthModel[]): DepthModel {
  if (legs.length === 0) throw new Error('chainDepth: no legs');
  const slippageFor = (usd: number): number | null => {
    let u = usd;
    let keep = 1;
    for (const leg of legs) {
      const s = leg.slippageFor(u);
      if (s === null) return null;
      keep *= 1 - s;
      u *= 1 - s;
    }
    return 1 - keep;
  };
  return {
    id, ref: legs[0].ref, proxy: maxProxy(...legs.map((l) => l.proxy)), midPxUsd: legs[0].midPxUsd, navPxUsd: legs[0].navPxUsd,
    slippageFor,
    depthAt(sBps: number): number {
      const s = sBps / 1e4;
      const hi = legs[0].depthAt(sBps); // the first leg alone already slips by its own s_1 ≤ total s
      if (!(hi > 0)) return 0;
      const ok = (u: number): boolean => { const v = slippageFor(u); return v !== null && v <= s; };
      const tiny = hi * 1e-12;
      if (!ok(tiny)) return 0;
      return bisectMax(ok, tiny, hi);
    },
  };
}

/** Numerical: the slippage search ceiling for `parallelDepth.slippageFor`. Not a modeling assumption. */
export const PARALLEL_SLIPPAGE_SEARCH_MAX = 0.9999;

/**
 * Several pools for the same pair (spec §6.2: "Σ over pools of marginal depth at s"): depthAt = Σ depthAt_k.
 * slippageFor(usd) = the smallest s with Σ depthAt_k(s) ≥ usd: the slippage of a split that keeps every pool within s,
 * an upper bound on the best split's average slippage.
 */
export function parallelDepth(id: string, pools: DepthModel[]): DepthModel {
  if (pools.length === 0) throw new Error('parallelDepth: no pools');
  const depthAt = (sBps: number): number => pools.reduce((a, p) => a + p.depthAt(sBps), 0);
  return {
    id, ref: pools[0].ref, proxy: maxProxy(...pools.map((p) => p.proxy)), midPxUsd: pools[0].midPxUsd, navPxUsd: pools[0].navPxUsd,
    depthAt,
    slippageFor(usd: number): number | null {
      if (usd <= 0) return 0;
      const s = bisectMin((x) => depthAt(x * 1e4) >= usd, 0, PARALLEL_SLIPPAGE_SEARCH_MAX);
      return s;
    },
  };
}

/**
 * Interpolation anchor for a tabulated depth curve: zero depth at zero slippage. It holds for any pool that charges a
 * fee; below the first tabulated point the curve is linear from this origin. An assumption, not read from chain.
 */
export const TABULATED_DEPTH_ORIGIN = { bps: 0, usd: 0 } as const;

/**
 * A depth curve already stored as `venue_state.depth_curve` (slippage_bps → usd). Linear between points; flat above the
 * last point (no extrapolation), where slippageFor returns null.
 */
export function tabulatedDepthModel(
  id: string, curve: Record<string, number>,
  meta: { ref: 'mid' | 'nav'; proxy: Proxy; midPxUsd: number | null; navPxUsd: number | null },
): DepthModel {
  const pts = Object.entries(curve).map(([k, v]) => ({ bps: Number(k), usd: v })).sort((a, b) => a.bps - b.bps);
  if (pts.length === 0) throw new Error(`tabulatedDepthModel ${id}: empty curve`);
  if (pts[0].bps < 0) throw new Error(`tabulatedDepthModel ${id}: negative slippage key`);
  // A stored 0 bps point replaces the assumed origin; otherwise the curve starts at TABULATED_DEPTH_ORIGIN.
  const all: { bps: number; usd: number }[] = pts[0].bps === 0 ? pts : [TABULATED_DEPTH_ORIGIN, ...pts];
  for (let k = 1; k < all.length; k++) {
    if (!Number.isFinite(all[k].usd) || all[k].usd < all[k - 1].usd) throw new Error(`tabulatedDepthModel ${id}: depth not non-decreasing at ${all[k].bps} bps`);
  }
  const last = all[all.length - 1];
  return {
    id, ...meta,
    depthAt(sBps: number): number {
      if (sBps >= last.bps) return last.usd;
      for (let k = 1; k < all.length; k++) {
        if (sBps <= all[k].bps) {
          const a = all[k - 1];
          const b = all[k];
          return a.usd + ((b.usd - a.usd) * (sBps - a.bps)) / (b.bps - a.bps);
        }
      }
      return last.usd;
    },
    slippageFor(usd: number): number | null {
      if (usd <= all[0].usd) return all[0].bps / 1e4;
      if (usd > last.usd) return null;
      for (let k = 1; k < all.length; k++) {
        if (usd <= all[k].usd) {
          const a = all[k - 1];
          const b = all[k];
          const bps = b.usd === a.usd ? a.bps : a.bps + ((b.bps - a.bps) * (usd - a.usd)) / (b.usd - a.usd);
          return bps / 1e4;
        }
      }
      return null;
    },
  };
}

// ---------------------------------------------------------------------------------------------------------------------
// StableSwap-NG integer math
// ---------------------------------------------------------------------------------------------------------------------

/** Pool state as the contract reads it. */
export interface CurveNgPool {
  /** `get_balances()` in raw token units. */
  balances: bigint[];
  /** `stored_rates()`: rate_multiplier (10^(36 − decimals)) × oracle or ERC-4626 rate / 1e18 (NG:433-468). */
  rates: bigint[];
  /** `_A()` = A × A_PRECISION, unrounded (NG:1187-1204). */
  ampPrecise: bigint;
  /** `fee()` × 1e10. */
  fee: bigint;
  /** `offpeg_fee_multiplier()` × 1e10. */
  offpegFeeMultiplier: bigint;
}

/** `_xp_mem` (NG:1209-1217): rates[i]·balances[i]/PRECISION. */
export function curveXp(p: CurveNgPool): bigint[] {
  return p.balances.map((b, k) => (p.rates[k] * b) / CURVE_PRECISION);
}

/** `get_D` (NG:1079-1125). */
export function curveGetD(xp: bigint[], amp: bigint): bigint {
  const n = BigInt(xp.length);
  let S = 0n;
  for (const x of xp) S += x;
  if (S === 0n) return 0n;
  let D = S;
  const Ann = amp * n;
  const nn = n ** n;
  for (let it = 0; it < 255; it++) {
    let D_P = D;
    for (const x of xp) D_P = (D_P * D) / x;
    D_P /= nn;
    const Dprev = D;
    D = (((Ann * S) / CURVE_A_PRECISION + D_P * n) * D) / ((((Ann - CURVE_A_PRECISION) * D) / CURVE_A_PRECISION) + (n + 1n) * D_P);
    if (D > Dprev ? D - Dprev <= 1n : Dprev - D <= 1n) return D;
  }
  throw new Error('curve get_D: did not converge');
}

/** `get_y` (NG:1009-1074): x[j] after setting x[i] = x. */
export function curveGetY(i: number, j: number, x: bigint, xp: bigint[], amp: bigint, D: bigint): bigint {
  if (i === j) throw new Error('curve get_y: same coin');
  const N = xp.length;
  if (j < 0 || j >= N || i < 0 || i >= N) throw new Error('curve get_y: index out of range');
  const n = BigInt(N);
  let S_ = 0n;
  let c = D;
  const Ann = amp * n;
  for (let k = 0; k < N; k++) {
    let _x: bigint;
    if (k === i) _x = x;
    else if (k !== j) _x = xp[k];
    else continue;
    S_ += _x;
    c = (c * D) / (_x * n);
  }
  c = (c * D * CURVE_A_PRECISION) / (Ann * n);
  const b = S_ + (D * CURVE_A_PRECISION) / Ann;
  let y = D;
  for (let it = 0; it < 255; it++) {
    const yPrev = y;
    y = (y * y + c) / (2n * y + b - D);
    if (y > yPrev ? y - yPrev <= 1n : yPrev - y <= 1n) return y;
  }
  throw new Error('curve get_y: did not converge');
}

/**
 * `_dynamic_fee` (NG:887-900; NGV:381-390): fee·m / ((m − 1)·4·xpi·xpj/(xpi + xpj)² + 1), in 1e10 units; the base fee when
 * m ≤ 1. Equal to the base fee at balance; rising toward m·fee as the pool tilts.
 */
export function curveDynamicFee(xpi: bigint, xpj: bigint, fee: bigint, mult: bigint): bigint {
  if (mult <= CURVE_FEE_DENOMINATOR) return fee;
  const xps2 = (xpi + xpj) ** 2n;
  return (mult * fee) / (((mult - CURVE_FEE_DENOMINATOR) * 4n * xpi * xpj) / xps2 + CURVE_FEE_DENOMINATOR);
}

export interface CurveDyParts { dy: bigint; dyBeforeFee: bigint; feeXp: bigint; dynamicFee: bigint; y: bigint; x: bigint }

/**
 * Output for selling `dx` raw units of coin i for coin j.
 * - `views`: `get_dy` through StableSwapNGViews (NGV:59-86), which reads `A()` = _A()/100 floored, times 100.
 * - `exchange`: the pool's own `__exchange` (NG:904-939, 972-973), with the unrounded _A(). Use this to replay a
 *   TokenExchange; they differ only while A is ramping.
 */
export function curveGetDyParts(p: CurveNgPool, i: number, j: number, dx: bigint, path: 'views' | 'exchange'): CurveDyParts {
  const xp = curveXp(p);
  const amp = path === 'views' ? (p.ampPrecise / CURVE_A_PRECISION) * CURVE_A_PRECISION : p.ampPrecise;
  const D = curveGetD(xp, amp);
  const x = xp[i] + (dx * p.rates[i]) / CURVE_PRECISION;
  const y = curveGetY(i, j, x, xp, amp, D);
  const dyRaw = xp[j] - y - 1n;
  if (dyRaw < 0n) throw new Error('curve get_dy reverts: uint underflow in xp[j] - y - 1 (dx too small)');
  const dynamicFee = curveDynamicFee((xp[i] + x) / 2n, (xp[j] + y) / 2n, p.fee, p.offpegFeeMultiplier);
  const feeXp = (dynamicFee * dyRaw) / CURVE_FEE_DENOMINATOR;
  const dy = ((dyRaw - feeXp) * CURVE_PRECISION) / p.rates[j];
  return { dy, dyBeforeFee: (dyRaw * CURVE_PRECISION) / p.rates[j], feeXp, dynamicFee, y, x };
}

export function curveGetDy(p: CurveNgPool, i: number, j: number, dx: bigint, path: 'views' | 'exchange'): bigint {
  return curveGetDyParts(p, i, j, dx, path).dy;
}

/** `_get_p` (NG:1313-1336): marginal price of coin k in coin 0, in xp terms, 1e18-scaled; p[0] = 1e18 prepended. */
export function curveSpotPricesXp(p: CurveNgPool): bigint[] {
  const xp = curveXp(p);
  const N = BigInt(xp.length);
  const amp = p.ampPrecise;
  const D = curveGetD(xp, amp);
  const ANN = amp * N;
  let Dr = D / (N ** N);
  for (const x of xp) Dr = (Dr * D) / x;
  const xp0A = (ANN * xp[0]) / CURVE_A_PRECISION;
  const out: bigint[] = [CURVE_PRECISION];
  for (let k = 1; k < xp.length; k++) out.push((CURVE_PRECISION * (xp0A + (Dr * xp[0]) / xp[k])) / (xp0A + Dr));
  return out;
}

/** No-fee marginal rate, raw units of j per raw unit of i: (p_i/p_j)·(rate_i/rate_j). The pre-trade mid of §6.4. */
export function curveMidRate(p: CurveNgPool, i: number, j: number): number {
  const ps = curveSpotPricesXp(p);
  const priceXp = Number(ps[i]) / Number(ps[j]);
  return priceXp * (Number(p.rates[i]) / Number(p.rates[j]));
}

// ---------------------------------------------------------------------------------------------------------------------
// Float wrapper and DepthModel
// ---------------------------------------------------------------------------------------------------------------------

/** Human-unit pool description (whole tokens). Every field is read from chain; none has a default. */
export interface CurvePoolSpec {
  balances: number[];
  decimals: number[];
  /** Oracle / ERC-4626 rate per coin; 1 for a plain coin (asset type 0). stored_rates = 10^(36 − dec)·rate. */
  assetRates: number[];
  /** `A()` (or _A()/100 unrounded while ramping). */
  A: number;
  /** `fee()`/1e10, e.g. 0.0004. */
  fee: number;
  /** `offpeg_fee_multiplier()`/1e10, e.g. 2. */
  offpegFeeMultiplier: number;
}

export function curvePoolFromSpec(s: CurvePoolSpec): CurveNgPool {
  const n = s.balances.length;
  if (s.decimals.length !== n || s.assetRates.length !== n) throw new Error('curve spec: array lengths differ');
  return {
    balances: s.balances.map((b, k) => toFixed(b, s.decimals[k])),
    rates: s.assetRates.map((r, k) => (10n ** BigInt(36 - s.decimals[k]) * toFixed(r, 18)) / CURVE_PRECISION),
    ampPrecise: toFixed(s.A * 100, 0),
    fee: toFixed(s.fee * 1e10, 0),
    offpegFeeMultiplier: toFixed(s.offpegFeeMultiplier * 1e10, 0),
  };
}

/**
 * Whole-token get_dy on a pool built by `curvePoolFromSpec`. Returns null when the trade cannot run: the solver does not
 * converge (the pool would revert), or dx is beyond the float→fixed conversion range. Other errors propagate.
 */
export function curveGetDyTokens(p: CurveNgPool, decimals: number[], i: number, j: number, dxTokens: number, path: 'views' | 'exchange'): number | null {
  let dx: bigint;
  try {
    dx = toFixed(dxTokens, decimals[i]);
  } catch (e) {
    if (e instanceof Error && e.message.startsWith('toFixed')) return null;
    throw e;
  }
  try {
    return fromFixed(curveGetDy(p, i, j, dx, path), decimals[j]);
  } catch (e) {
    if (e instanceof Error && /did not converge|reverts/.test(e.message)) return null;
    throw e;
  }
}

/**
 * DepthModel for selling coin i for coin j in one pool at one block. USD is the input valued at the reference:
 * mid = curveMidRate(i→j)·outPxUsd, nav = navInPxUsd (e.g. sUSDe convertToAssets × USDe price; par for USDC).
 */
export function curveDepthModel(
  id: string, s: CurvePoolSpec, i: number, j: number,
  opts: { ref: 'mid' | 'nav'; outPxUsd: number; navInPxUsd: number | null; proxy: Proxy; path: 'views' | 'exchange' },
): DepthModel {
  const pool = curvePoolFromSpec(s);
  const midTokens = curveMidRate(pool, i, j) * 10 ** (s.decimals[i] - s.decimals[j]); // j tokens per i token
  const midPxUsd = midTokens * opts.outPxUsd;
  const refInPx = opts.ref === 'mid' ? midPxUsd : opts.navInPxUsd;
  if (refInPx === null || !(refInPx > 0)) throw new Error(`curveDepthModel ${id}: nav reference needs navInPxUsd > 0`);
  const slip = (dxTokens: number): number | null => {
    const dy = curveGetDyTokens(pool, s.decimals, i, j, dxTokens, opts.path);
    if (dy === null || !(dy > 0)) return null;
    return 1 - (dy * opts.outPxUsd) / (dxTokens * refInPx);
  };
  const tiny = Math.max(10 ** -s.decimals[i] * 1e6, (s.balances[i] + s.balances[j]) * 1e-12);
  return {
    id, ref: opts.ref, proxy: opts.proxy, midPxUsd, navPxUsd: opts.navInPxUsd,
    slippageFor(usd: number): number | null {
      if (usd <= 0) return slip(tiny);
      return slip(usd / refInPx);
    },
    depthAt(sBps: number): number {
      const target = sBps / 1e4;
      const ok = (dx: number): boolean => { const v = slip(dx); return v !== null && v <= target; };
      if (!ok(tiny)) return 0;
      let hi = Math.max(tiny * 2, s.balances[j] * midTokens > 0 ? s.balances[j] / midTokens : tiny * 2);
      for (let k = 0; k < 200 && ok(hi); k++) hi *= 2;
      return bisectMax(ok, tiny, hi) * refInPx;
    },
  };
}
