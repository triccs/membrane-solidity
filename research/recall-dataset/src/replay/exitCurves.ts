// exit_curves (spec §7.1, §7.2 build_exit_curve): what an external venue returns to a Membrane position over a window,
// from the pulled liquidity and depth.
//
// Par-exit venues (Morpho markets, MetaMorpho vaults, Aave reserves; spec §6.4 "labeled par and show one value"):
// slippage_bps 0, slippage_ref nav. A DV that needs `aggregate_need_usd` requests its remaining need at every series
// row from start_block on; returnable_usd = what the §6.3 fill bound (`fill_rule`) let it withdraw by start + window_s
// (liquidity.ts exitCurve). One position holds the whole need (membrane_position_usd = aggregate_need_usd).
// AMM venues (the Pendle PT market, the reUSD/USDC Curve pool): returnable_usd = min(need, the depth at slippage s) at
// the last pulled block at or before start + window_s, against mid and against NAV (spec §6.4), one sale on that
// block's observed state (amm_recovery = full).

import type { FillBound } from '../common/contracts.ts';
import type { EventId, ExitCurveRow, Proxy } from '../schema.ts';
import { curveGetDyTokens, curveMidRate, curvePoolFromSpec } from '../venues/curve.ts';
import { bisectMax } from '../venues/math.ts';
import { PENDLE_AMM_ONLY_PROXY, pendleDepthAtSlippage } from '../venues/pendle.ts';
import type { PendleMarketState } from '../venues/pendle.ts';
import { units } from '../sources/chain.ts';
import type { E4CurveState } from '../sources/chain.ts';
import { exitCurve } from './liquidity.ts';
import type { VenueSeries } from './liquidity.ts';

/** Columns of the `exit_curves` table (spec §7.1 order). */
export const EXIT_CURVE_COLUMNS: readonly (keyof ExitCurveRow)[] = [
  'venue_id', 'event_id', 'start_block', 'window_s', 'slippage_bps', 'slippage_ref', 'aggregate_need_usd', 'fill_rule',
  'amm_recovery', 'membrane_position_usd', 'returnable_usd', 'transmuter_fee_bps', 'proxy', 'proxy_err_usd',
];

/** Aggregate needs (USD) the curves are built for (MODELING CHOICE: a 1x position, a large position, a 10x-type draw). */
export const EXIT_NEEDS_USD: readonly number[] = [100_000, 1_000_000, 10_000_000];
/** E3 adds a $100M need (the Core USDC reserve held billions). */
export const EXIT_NEEDS_USD_E3: readonly number[] = [...EXIT_NEEDS_USD, 100_000_000];
/** Slippage levels for AMM venues (spec §6.4). */
export const AMM_SLIPPAGE_BPS: readonly number[] = [10, 50, 200];
export const FILL_RULES: readonly FillBound[] = ['front', 'prorata', 'back'];

export interface ParCurveSpec {
  series: VenueSeries;
  event: EventId;
  startBlock: number;
  windowsS: readonly number[];
  needs: readonly number[];
  heldProxy: Proxy;
}

/** Par-exit curves for one venue, every fill rule and need. */
export function parExitCurves(c: ParCurveSpec): ExitCurveRow[] {
  const out: ExitCurveRow[] = [];
  // Start at the first series row at or after the requested block (rows exist only where state was pulled).
  const start = c.series.rows.find((r) => r.block >= c.startBlock);
  if (!start) throw new Error(`parExitCurves: no row of ${c.series.venueId} at or after ${c.startBlock}`);
  for (const rule of FILL_RULES) for (const need of c.needs) {
    for (const p of exitCurve(c.series, rule, start.block, need, c.windowsS)) {
      out.push({
        venue_id: c.series.venueId, event_id: c.event, start_block: start.block, window_s: p.windowS, slippage_bps: 0,
        slippage_ref: 'nav', aggregate_need_usd: need, fill_rule: rule, amm_recovery: null, membrane_position_usd: need,
        returnable_usd: p.returnableUsd, transmuter_fee_bps: null, proxy: p.usedAfterLastRow ? c.heldProxy : c.series.proxy,
        proxy_err_usd: null,
      });
    }
  }
  return out;
}

/** The last row with ts ≤ `ts` on a ts-sorted list. */
function blockAtTs<T extends { block: number; ts: number }>(rows: readonly T[], ts: number): T | null {
  let lo = 0;
  let hi = rows.length - 1;
  if (rows.length === 0 || rows[0]!.ts > ts) return null;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (rows[mid]!.ts <= ts) lo = mid; else hi = mid - 1;
  }
  return rows[lo]!;
}

/** Pendle PT depth curves (spec §6.2 closed form; AMM only → bound_worst). `navPx(block)`: the oracle's PT→asset. */
export function pendleExitCurves(o: {
  venueId: string; event: EventId; startBlock: number; startTs: number; windowsS: readonly number[]; needs: readonly number[];
  states: readonly { block: number; ts: number; state: PendleMarketState }[]; navPx: (block: number) => number | null; assetUsd: number;
}): ExitCurveRow[] {
  const out: ExitCurveRow[] = [];
  const st = [...o.states].sort((a, b) => a.block - b.block);
  for (const w of o.windowsS) {
    const s = blockAtTs(st, o.startTs + w);
    if (!s) continue;
    for (const ref of ['mid', 'nav'] as const) {
      const nav = ref === 'nav' ? o.navPx(s.block) : undefined;
      if (ref === 'nav' && (nav === null || nav === undefined)) continue;
      for (const bps of AMM_SLIPPAGE_BPS) {
        const d = pendleDepthAtSlippage(s.state, s.ts, bps / 1e4, ref, o.assetUsd, nav ?? undefined);
        for (const need of o.needs) {
          out.push({
            venue_id: o.venueId, event_id: o.event, start_block: o.startBlock, window_s: w, slippage_bps: bps, slippage_ref: ref,
            aggregate_need_usd: need, fill_rule: 'back', amm_recovery: 'full', membrane_position_usd: need,
            returnable_usd: Math.min(need, d.usdAtRef), transmuter_fee_bps: null, proxy: PENDLE_AMM_ONLY_PROXY, proxy_err_usd: null,
          });
        }
      }
    }
  }
  return out;
}

/** reUSD → USDC on the Curve stableswap-ng pool (balances, A, fee, offpeg multiplier, stored rates read per block). */
export function curveExitCurves(o: {
  venueId: string; event: EventId; startBlock: number; startTs: number; windowsS: readonly number[]; needs: readonly number[];
  rows: readonly E4CurveState[]; reusdDecimals: number; usdcDecimals: number; usdcUsd: number;
}): ExitCurveRow[] {
  const out: ExitCurveRow[] = [];
  const rs = [...o.rows].sort((a, b) => a.block - b.block);
  for (const w of o.windowsS) {
    const at = blockAtTs(rs, o.startTs + w);
    if (!at) continue;
    const spec = {
      balances: [at.balance_reusd, at.balance_usdc], decimals: [o.reusdDecimals, o.usdcDecimals],
      assetRates: [units(at.stored_rate_reusd_raw, 18), 1], A: Number(at.A_precise) / 100, fee: Number(at.fee_1e10) / 1e10,
      offpegFeeMultiplier: Number(at.offpeg_fee_multiplier_1e10) / 1e10,
    };
    const pool = curvePoolFromSpec(spec);
    const midTokens = curveMidRate(pool, 0, 1) * 10 ** (spec.decimals[0]! - spec.decimals[1]!);
    for (const ref of ['mid', 'nav'] as const) {
      const refPx = ref === 'mid' ? midTokens * o.usdcUsd : at.reusd_nav_usdc * o.usdcUsd;
      for (const bps of AMM_SLIPPAGE_BPS) {
        const depth = curveDepthTokens(pool, spec.decimals, refPx, o.usdcUsd, bps / 1e4) * refPx;
        for (const need of o.needs) {
          out.push({
            venue_id: o.venueId, event_id: o.event, start_block: o.startBlock, window_s: w, slippage_bps: bps, slippage_ref: ref,
            aggregate_need_usd: need, fill_rule: 'back', amm_recovery: 'full', membrane_position_usd: need,
            returnable_usd: Math.min(need, depth), transmuter_fee_bps: null, proxy: 'none', proxy_err_usd: null,
          });
        }
      }
    }
  }
  return out;
}

/** Smallest reUSD sale the depth search starts from (whole tokens): one token (the pull's own get_dy probe size). */
export const CURVE_DEPTH_MIN_TOKENS = 1;

/**
 * Largest reUSD sale (whole tokens) whose slippage against `refPx` is ≤ s, on one pool state (exact get_dy, bisection).
 * venues/curve.ts curveDepthModel starts its search below the output token's decimals for a 18 → 6 decimals pool and
 * reads 0; this search starts at CURVE_DEPTH_MIN_TOKENS.
 */
export function curveDepthTokens(pool: ReturnType<typeof curvePoolFromSpec>, decimals: number[], refPx: number, outPx: number, s: number): number {
  const slip = (dx: number): number | null => {
    const dy = curveGetDyTokens(pool, decimals, 0, 1, dx, 'views');
    return dy === null || !(dy > 0) ? null : 1 - (dy * outPx) / (dx * refPx);
  };
  const ok = (dx: number): boolean => { const v = slip(dx); return v !== null && v <= s; };
  if (!ok(CURVE_DEPTH_MIN_TOKENS)) return 0;
  let hi = CURVE_DEPTH_MIN_TOKENS * 2;
  for (let k = 0; k < 80 && ok(hi); k++) hi *= 2;
  return bisectMax(ok, CURVE_DEPTH_MIN_TOKENS, hi);
}
