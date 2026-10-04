// E4 oracle paths on EV-4 (the real path) and EV-4s (the synthetic repricing): spec §5 (E4 row, event windows),
// §11 step 4 (the oracle set), §7.1 `oracle_paths`.
//
// One Pendle state variable drives every oracle: the market's lnImpliedRate. Each PT price below is
// PT→asset = e^{−lnRate·τ/yr} (= (1 + APY)^{−τ}), τ = expiry − t, yr = 365 d
// (pendle-finance/pendle-core-v2-public@87685c89d0: contracts/oracles/PtYtLpOracle/PendlePYOracleLib.sol:65-76
// `getPtToAssetRateRaw` = 1 / _getExchangeRateFromImpliedRate(twapLnRate, timeToExpiry); MarketMathCore.sol:316-324).
// A TWAP of d seconds is the time-weighted mean of lnImpliedRate over [t − d, t] (PendlePYOracleLib.sol:96-107
// `(cum[now] − cum[now − d]) / d`), where the cumulative accrues the rate in force since the previous observation
// (core/Market/OracleLib.sol:16-26 `transform`). So the rate set by the trades of block b accrues from b's timestamp on.
//
// Oracles (spec §11 step 4; `OracleId` in src/schema.ts):
//   incumbent            the Morpho markets' market-creator oracle: min(900 s TWAP PT→asset, 1 − 6%·τ) [spec §5 L].
//                        On EV-4 this model is checked against Wamia's observed `oraclePrice` at every replayed point
//                        (validateIncumbentModel); the tests pin the agreement.
//   fixed_curve          underlying 3,600 s TWAP × (1 − 0.06·τ). The underlying is held flat (reUSD flat, spec §11 step 4).
//   membrane_esa_maxNN   Membrane's ExpirySeriesAdapter: PT→asset over a 3,600 s TWAP × underlying, served only inside
//                        the band [1 − max·τ, 1 − baseline·τ]; outside it the asset is UNPRICEABLE (borrows and
//                        liquidations halt) (contracts/oracle/ExpirySeriesAdapter.sol:17-50; ESA-R1/R2 in
//                        docs/EXPIRY-SERIES-ADAPTER-DESIGN.md:19-41). Band parameters are the spec's interim values
//                        (OQ-7): twapDuration 3600, baseline 3%/yr, max ∈ {15, 25, 50}%/yr.
//   capped_discount_*    underlying × (1 + r_t)^{−τ}, r_t = r_{t−1h} + clip(r900_t − r_{t−1h}, ±cap), r900 = the 900 s TWAP
//                        implied APY (spec §11 step 4 (3)). The cap needs 30 days of calm history, which is not offline:
//                        CAPPED_CAP_PROXY below.
//
// Paths:
//   EV-4   Wamia's anvil replay of the real attack (sources/wamia.ts), end-of-block states, t0 04:28:35Z → 05:19:47Z
//          (3.6% of the 24 h window). After Wamia's last point the Pendle state is HELD (HOLD_LAST_STATE, labeled).
//   EV-4s  implied APY ramps linearly from its t0 value (10.58%) to 20.37% over 6 h, then holds to t0 + 7 d; reUSD and
//          SY.exchangeRate stay at t0; PT = (1 + r)^{−τ} with τ decaying in real time (spec §11 step 4).
// Before t0 every TWAP reads the t0 rate (PRE_EVENT_RATE_PROXY). On EV-4s that is the scenario's own definition.

import type { PricePath, Tick } from '../common/contracts.ts';
import type { OracleId, OraclePathRow, Proxy } from '../schema.ts';
import { E4_ANCHORS, E4_PT_EXPIRY_TS, EV4S_DURATION_S } from '../sources/events.ts';
import { LOAN_ASSET_USD, PT_ASSET_USD, loadWamiaBaselinePath, endOfBlockPoints } from '../sources/wamia.ts';
import type { WamiaPathPoint } from '../sources/wamia.ts';
import { BlockClock, SLOT_SECONDS } from '../sources/util.ts';
import { PENDLE_IMPLIED_RATE_TIME } from '../venues/pendle.ts';
import { ONE_BLOCK_S } from '../membrane/params.ts';

// ---------------------------------------------------------------------------------------------------------------
// Named constants (each either cited or a labeled modeling assumption)
// ---------------------------------------------------------------------------------------------------------------

/** Base grid step: one Ethereum slot (ONE_BLOCK_S, src/membrane/params.ts). Every TWAP integrates on this grid. */
export const BASE_STEP_S = ONE_BLOCK_S;

/** The market-creator oracle's TWAP leg: 900 s Pendle TWAP (spec §5 E4 row [L]; §11 step 4 (1)). */
export const INCUMBENT_TWAP_S = 900;
/** The market-creator oracle's linear leg: 6%/yr discount to maturity (spec §5 [L]; §11 step 4 (1)). */
export const INCUMBENT_LINEAR_APR = 0.06;
/** fixed_curve: the market's own 6%/yr leg on the underlying TWAP (spec §11 step 4 (2)). */
export const FIXED_CURVE_APR = 0.06;
/** ESA band and TWAP, interim until OQ-7 (spec §11 step 4 (0)). */
export const ESA_TWAP_S = 3600;
export const ESA_BASELINE_APR = 0.03;
export const ESA_MAX_APR: Readonly<Record<'membrane_esa_max15' | 'membrane_esa_max25' | 'membrane_esa_max50', number>> = {
  membrane_esa_max15: 0.15, membrane_esa_max25: 0.25, membrane_esa_max50: 0.5,
};
/** capped_discount: the 900 s TWAP feeding r900 and the one-hour recursion step (spec §11 step 4 (3)). */
export const CAPPED_R900_TWAP_S = 900;
export const CAPPED_STEP_S = 3600;

/**
 * ASSUMPTION (calm history is not offline; spec §11 step 4 (3) sets the cap from the largest hourly implied-APY move in
 * the 30 days before 2026-08-24, and p99 as a sensitivity). Placeholder caps in APY points per hour. A larger true cap
 * lets the oracle follow the dip faster (more breaches, earlier), so these paths are labeled `bound_best`.
 */
export const CAPPED_CAP_PROXY: Readonly<Record<'capped_discount_max' | 'capped_discount_p99', number>> = {
  capped_discount_max: 0.01,
  capped_discount_p99: 0.0025,
};
export const CAPPED_CAP_PROXY_SIDE: Proxy = 'bound_best';

/**
 * ASSUMPTION: before t0 every TWAP reads the t0 lnImpliedRate. Evidence for the last 900 s: Wamia's oracle reading at t0
 * equals Pendle spot to 1e-15 (the 900 s TWAP was flat). The earlier 2,700 s of a 3,600 s window are unobserved; a
 * pre-event rise in implied yield would lower the TWAP, so on the real path (EV-4) the first-hour ticks of the 3,600 s
 * oracles are labeled `bound_best`. On EV-4s the flat pre-history is part of the scenario (no proxy).
 */
export const PRE_EVENT_RATE_PROXY = 'flat_at_t0' as const;
export const PRE_EVENT_RATE_PROXY_SIDE: Proxy = 'bound_best';

/**
 * ASSUMPTION: after Wamia's last point (t0 + 3,072 s) the Pendle state (lnImpliedRate) is held to the EV-4 end; τ keeps
 * decaying. Reports say only the PT/YT market moved (spec §5 [L]); a recovery would lower breach counts, so these ticks
 * are labeled `bound_worst`.
 */
export const HOLD_LAST_STATE = 'hold_last_pendle_state' as const;
export const HOLD_LAST_STATE_SIDE: Proxy = 'bound_worst';

/** ASSUMPTION: the underlying (the PT's accounting asset, reUSD-backed) is worth PT_ASSET_USD = $1 and flat on both paths
 *  (spec §11 step 4: "reUSD price and SY.exchangeRate stay at t0"; sources/wamia.ts PT_ASSET_USD). */
export const UNDERLYING_USD = PT_ASSET_USD;

/** EV-4s scenario (spec §11 step 4): APY end, ramp length, and duration (EV4S_DURATION_S, sources/events.ts). */
export const EV4S_APY_END = 0.2037;
export const EV4S_RAMP_S = 6 * 3600;
/** EV-4 window length: t0 → t0 + 24 h (spec §5 event windows; sources/events.ts EV-4 row). */
export const EV4_DURATION_S = 86_400;

/**
 * Keeper-clock tick schedule (MODELING CHOICE, not a contract value). The engine evaluates keeper calls only on ticks.
 * One-slot ticks cover the attack plus the longest k_first (600 s) on EV-4 and the 6 h ramp plus 1 h on EV-4s; after that
 * the price only drifts (τ decay on a held rate), so ticks thin to 60 s and, on EV-4s after 48 h, to 600 s. A call that
 * lands on a coarse tick is counted in the replay labels (`coarse_tick_call`).
 */
export const TICK_SCHEDULE: Readonly<Record<'EV-4' | 'EV-4s', ReadonlyArray<{ untilS: number; stepS: number }>>> = {
  'EV-4': [{ untilS: 2 * 3600, stepS: ONE_BLOCK_S }, { untilS: EV4_DURATION_S, stepS: 60 }],
  'EV-4s': [{ untilS: EV4S_RAMP_S + 3600, stepS: ONE_BLOCK_S }, { untilS: 48 * 3600, stepS: 60 }, { untilS: EV4S_DURATION_S, stepS: 600 }],
};
/** Seconds after t0 from which a tick is "coarse" (step > one slot). */
export function coarseFromS(ev: 'EV-4' | 'EV-4s'): number {
  return TICK_SCHEDULE[ev][0].untilS;
}

export const E4_EVENTS = ['EV-4', 'EV-4s'] as const;
export type E4Event = (typeof E4_EVENTS)[number];

export const E4_ORACLES: readonly OracleId[] = [
  'incumbent', 'fixed_curve', 'membrane_esa_max15', 'membrane_esa_max25', 'membrane_esa_max50',
  'capped_discount_max', 'capped_discount_p99',
];

const PROXY_ORDER: readonly Proxy[] = ['none', 'hourly', 'bound_best', 'bound_worst'];
/** Highest proxy (spec §7.1: none < hourly < bound_best < bound_worst). */
export function maxProxy(...ps: Proxy[]): Proxy {
  let i = 0;
  for (const p of ps) i = Math.max(i, PROXY_ORDER.indexOf(p));
  return PROXY_ORDER[i];
}

// ---------------------------------------------------------------------------------------------------------------
// The rate grid
// ---------------------------------------------------------------------------------------------------------------

/** lnImpliedRate on a regular grid g_k = t0 + k·step; `ln[k]` is the end-of-block state at g_k (in force over (g_k, g_k+1]). */
export interface RateGrid {
  event: E4Event;
  t0: number;
  stepS: number;
  ln: Float64Array;
  /** cum[k] = Σ_{j<k} ln[j]·step (cum[0] = 0); before t0 the rate is ln[0] (PRE_EVENT_RATE_PROXY). */
  cum: Float64Array;
  /** Last timestamp backed by observed data (EV-4: Wamia's last point); null for the synthetic path. */
  observedUntilTs: number | null;
  /** Block numbers of the grid (exact at Wamia anchors on EV-4, slot estimates elsewhere). */
  blockAt: (ts: number) => number;
}

function finishGrid(event: E4Event, t0: number, stepS: number, ln: Float64Array, observedUntilTs: number | null,
  blockAt: (ts: number) => number): RateGrid {
  const cum = new Float64Array(ln.length + 1);
  for (let k = 0; k < ln.length; k++) cum[k + 1] = cum[k] + ln[k] * stepS;
  return { event, t0, stepS, ln, cum, observedUntilTs, blockAt };
}

/** EV-4 grid from Wamia's end-of-block points; each point's state takes effect at the first grid time ≥ its ts. */
export function ev4RateGrid(points: readonly WamiaPathPoint[] = loadWamiaBaselinePath().points): RateGrid {
  const pts = endOfBlockPoints(points);
  const t0 = E4_ANCHORS.t0.ts;
  if (pts[0].ts !== t0) throw new Error('ev4RateGrid: Wamia path does not start at t0');
  const n = EV4_DURATION_S / BASE_STEP_S + 1;
  const ln = new Float64Array(n);
  let j = 0;
  for (let k = 0; k < n; k++) {
    const t = t0 + k * BASE_STEP_S;
    while (j + 1 < pts.length && pts[j + 1].ts <= t) j++;
    ln[k] = pts[j].lnImpliedRate;
  }
  const clock = new BlockClock(pts.map((p) => ({ block: p.block, ts: p.ts, source: 'wamia' })));
  return finishGrid('EV-4', t0, BASE_STEP_S, ln, pts[pts.length - 1].ts, (ts) => clock.blockAt(ts).block);
}

/** The EV-4s APY at time t (spec §11 step 4): linear ramp from the t0 APY to EV4S_APY_END over EV4S_RAMP_S, then flat. */
export function ev4sApy(t: number, t0: number, apy0: number): number {
  const f = Math.min(1, Math.max(0, (t - t0) / EV4S_RAMP_S));
  return apy0 + (EV4S_APY_END - apy0) * f;
}

/** EV-4s grid; the t0 APY is Wamia's t0 reading (10.583%, the spec's "10.58%"). Blocks are slot estimates. */
export function ev4sRateGrid(apy0: number = loadWamiaBaselinePath().points[0].impliedYield): RateGrid {
  const t0 = E4_ANCHORS.t0.ts;
  const n = EV4S_DURATION_S / BASE_STEP_S + 1;
  const ln = new Float64Array(n);
  for (let k = 0; k < n; k++) ln[k] = Math.log1p(ev4sApy(t0 + k * BASE_STEP_S, t0, apy0));
  const b0 = E4_ANCHORS.t0.block;
  return finishGrid('EV-4s', t0, BASE_STEP_S, ln, null, (ts) => b0 + Math.floor((ts - t0) / SLOT_SECONDS));
}

/** Grid index of time t (t on the grid). */
export function gridIndex(g: RateGrid, t: number): number {
  const k = (t - g.t0) / g.stepS;
  if (!Number.isInteger(k) || k < 0 || k >= g.ln.length) throw new Error(`gridIndex: ${t} not on the ${g.event} grid`);
  return k;
}

/** ∫_{t0}^{g_k} ln ds, extended before t0 at the t0 rate. */
function cumAt(g: RateGrid, k: number): number {
  return k >= 0 ? g.cum[k] : k * g.stepS * g.ln[0];
}

/** Time-weighted mean lnImpliedRate over [g_k − d, g_k] (d a multiple of the grid step). */
export function twapLn(g: RateGrid, k: number, durS: number): number {
  const m = durS / g.stepS;
  if (!Number.isInteger(m) || m <= 0) throw new Error(`twapLn: ${durS} s is not a multiple of the grid step`);
  return (cumAt(g, k) - cumAt(g, k - m)) / durS;
}

/** Years to the PT-reUSD maturity (Pendle IMPLIED_RATE_TIME = 365 d). */
export function tauYears(t: number): number {
  return Math.max(0, E4_PT_EXPIRY_TS - t) / PENDLE_IMPLIED_RATE_TIME;
}

/** PT→asset at a lnImpliedRate (PendlePYOracleLib.sol:65-76). */
export function ptToAsset(ln: number, t: number): number {
  return Math.exp(-ln * tauYears(t));
}

// ---------------------------------------------------------------------------------------------------------------
// Oracle formulas
// ---------------------------------------------------------------------------------------------------------------

export interface OraclePoint { px: number; unpriceable: boolean }

/** Pendle spot PT→asset at g_k (the market price a sale trades against). */
export function spotAt(g: RateGrid, k: number): number {
  return ptToAsset(g.ln[k], g.t0 + k * g.stepS);
}

/** The market-creator oracle: min(900 s TWAP PT→asset, 1 − 6%·τ), loan tokens per PT. */
export function incumbentAt(g: RateGrid, k: number): number {
  const t = g.t0 + k * g.stepS;
  const twap = ptToAsset(twapLn(g, k, INCUMBENT_TWAP_S), t);
  const linear = 1 - INCUMBENT_LINEAR_APR * tauYears(t);
  return Math.min(twap, linear);
}

export function fixedCurveAt(g: RateGrid, k: number): number {
  return UNDERLYING_USD * (1 - FIXED_CURVE_APR * tauYears(g.t0 + k * g.stepS));
}

/** ESA: PT→asset over the 3,600 s TWAP, unpriceable outside [1 − max·τ, 1 − baseline·τ] (ExpirySeriesAdapter.sol:21-31). */
export function esaAt(g: RateGrid, k: number, maxApr: number): OraclePoint {
  const t = g.t0 + k * g.stepS;
  const tau = tauYears(t);
  const rate = ptToAsset(twapLn(g, k, ESA_TWAP_S), t);
  const floor = 1 - maxApr * tau;
  const ceiling = 1 - ESA_BASELINE_APR * tau;
  return { px: rate * UNDERLYING_USD, unpriceable: rate < floor || rate > ceiling };
}

/** capped_discount r_t on the whole grid (spec §11 step 4 (3)); r before t0 = the t0 APY (PRE_EVENT_RATE_PROXY). */
export function cappedApySeries(g: RateGrid, cap: number): Float64Array {
  const m = CAPPED_STEP_S / g.stepS;
  const r = new Float64Array(g.ln.length);
  const r0 = Math.expm1(g.ln[0]);
  for (let k = 0; k < g.ln.length; k++) {
    const r900 = Math.expm1(twapLn(g, k, CAPPED_R900_TWAP_S));
    const prev = k - m >= 0 ? r[k - m] : r0;
    r[k] = prev + Math.max(-cap, Math.min(cap, r900 - prev));
  }
  return r;
}

// ---------------------------------------------------------------------------------------------------------------
// Validation of the incumbent model against Wamia's observed oracle
// ---------------------------------------------------------------------------------------------------------------

export interface IncumbentValidation {
  points: number;
  maxAbsErr: number;
  maxRelErr: number;
  worst: { label: string; ts: number; observed: number; model: number } | null;
}

/**
 * Compare the incumbent model on the EV-4 grid with Wamia's `oraclePrice` at every Wamia point (state at the point's
 * grid time). Agreement validates the TWAP semantics, the pre-t0 flat rate for the 900 s leg, and the min() shape.
 */
export function validateIncumbentModel(points: readonly WamiaPathPoint[] = loadWamiaBaselinePath().points,
  g: RateGrid = ev4RateGrid(points)): IncumbentValidation {
  let maxAbs = 0;
  let maxRel = 0;
  let worst: IncumbentValidation['worst'] = null;
  let n = 0;
  for (const p of endOfBlockPoints(points)) {
    const k = Math.ceil((p.ts - g.t0) / g.stepS);
    if (k < 0 || k >= g.ln.length) continue;
    // A point off the 12 s grid takes effect at the next grid time; compare there only when on-grid.
    if (g.t0 + k * g.stepS !== p.ts) continue;
    const model = incumbentAt(g, k);
    const err = Math.abs(model - p.oraclePrice);
    n++;
    if (err > maxAbs) { maxAbs = err; worst = { label: p.label, ts: p.ts, observed: p.oraclePrice, model }; }
    maxRel = Math.max(maxRel, err / p.oraclePrice);
  }
  return { points: n, maxAbsErr: maxAbs, maxRelErr: maxRel, worst };
}

// ---------------------------------------------------------------------------------------------------------------
// Paths
// ---------------------------------------------------------------------------------------------------------------

/** Grid indexes of the keeper ticks (TICK_SCHEDULE). */
export function tickIndexes(g: RateGrid): number[] {
  const out: number[] = [];
  let prevUntil: number | null = null;
  for (const seg of TICK_SCHEDULE[g.event]) {
    if (seg.stepS % g.stepS !== 0 || seg.untilS % seg.stepS !== 0) throw new Error('tickIndexes: schedule off the grid');
    for (let t = prevUntil === null ? 0 : prevUntil + seg.stepS; t <= seg.untilS; t += seg.stepS) {
      const k = t / g.stepS;
      if (k >= g.ln.length) return out;
      out.push(k);
    }
    prevUntil = seg.untilS;
  }
  return out;
}

export interface OracleSeries {
  event: E4Event;
  oracleId: OracleId;
  path: PricePath;
  /** Proxy label of each tick (same order as path.ticks). */
  tickProxy: Proxy[];
  /** Price on the oracle at t0 (the Membrane counterpart is sized at it). */
  px0: number;
  labels: string[];
}

function oracleProxyAt(g: RateGrid, oracle: OracleId, t: number): Proxy {
  let p: Proxy = 'none';
  if (g.event === 'EV-4') {
    if (g.observedUntilTs !== null && t > g.observedUntilTs && oracle !== 'fixed_curve') p = maxProxy(p, HOLD_LAST_STATE_SIDE);
    const usesHourTwap = oracle.startsWith('membrane_esa') || oracle.startsWith('capped_discount');
    if (usesHourTwap && t < g.t0 + ESA_TWAP_S) p = maxProxy(p, PRE_EVENT_RATE_PROXY_SIDE);
  }
  if (oracle.startsWith('capped_discount')) p = maxProxy(p, CAPPED_CAP_PROXY_SIDE);
  return p;
}

/** Build one oracle path on a grid (ticks at tickIndexes). marketPx = Pendle spot × UNDERLYING_USD. */
export function buildOracleSeries(g: RateGrid, oracle: OracleId): OracleSeries {
  const idx = tickIndexes(g);
  let capped: Float64Array | null = null;
  if (oracle === 'capped_discount_max' || oracle === 'capped_discount_p99') capped = cappedApySeries(g, CAPPED_CAP_PROXY[oracle]);
  const pointAt = (k: number): OraclePoint => {
    const t = g.t0 + k * g.stepS;
    switch (oracle) {
      case 'incumbent': return { px: incumbentAt(g, k) * LOAN_ASSET_USD, unpriceable: false };
      case 'fixed_curve': return { px: fixedCurveAt(g, k), unpriceable: false };
      case 'membrane_esa_max15': case 'membrane_esa_max25': case 'membrane_esa_max50':
        return esaAt(g, k, ESA_MAX_APR[oracle]);
      case 'capped_discount_max': case 'capped_discount_p99':
        return { px: UNDERLYING_USD * Math.pow(1 + (capped as Float64Array)[k], -tauYears(t)), unpriceable: false };
      default: throw new Error(`buildOracleSeries: oracle ${oracle} is not built for E4`);
    }
  };
  const ticks: Tick[] = [];
  const tickProxy: Proxy[] = [];
  for (const k of idx) {
    const t = g.t0 + k * g.stepS;
    const o = pointAt(k);
    ticks.push({ block: g.blockAt(t), ts: t, collateralPx: o.px, marketPx: spotAt(g, k) * UNDERLYING_USD, unpriceable: o.unpriceable });
    tickProxy.push(oracleProxyAt(g, oracle, t));
  }
  const pathProxy = maxProxy(...tickProxy);
  const labels: string[] = [`oracle_model:${oracle}`];
  if (g.event === 'EV-4') labels.push('ev4_source:wamia_fork_replay_3p', `ev4_after_last_wamia_point:${HOLD_LAST_STATE}`);
  else labels.push('ev4s_synthetic_repricing');
  if (oracle !== 'fixed_curve') labels.push(`pre_event_rate:${PRE_EVENT_RATE_PROXY}`);
  if (oracle.startsWith('capped_discount')) labels.push(`capped_cap_proxy:${CAPPED_CAP_PROXY[oracle as 'capped_discount_max']}`);
  if (oracle.startsWith('membrane_esa')) labels.push('esa_upward_growth_clamp_not_modeled');
  labels.push(`underlying_usd:${UNDERLYING_USD}`);
  return {
    event: g.event, oracleId: oracle,
    path: { id: `${g.event}:${oracle}`, ticks, proxy: pathProxy, proxyErrUsd: null },
    tickProxy, px0: ticks[0].collateralPx, labels,
  };
}

/** oracle_paths rows (PK event_id, oracle_id, block): one per tick. */
export function oraclePathRows(s: OracleSeries): OraclePathRow[] {
  return s.path.ticks.map((t, i) => ({
    event_id: s.event, oracle_id: s.oracleId, block: t.block, ts: t.ts, price_usd: t.collateralPx,
    market_px_usd: t.marketPx, unpriceable: t.unpriceable === true, proxy: s.tickProxy[i],
  }));
}

/** Largest |oracle − market| / market over a path's priceable ticks (spec §11 step 4: "the largest gap"). */
export function largestOracleGap(s: OracleSeries): { rel: number; ts: number | null } {
  let best = 0;
  let ts: number | null = null;
  for (const t of s.path.ticks) {
    if (t.unpriceable || t.marketPx === null) continue;
    const g = Math.abs(t.collateralPx - t.marketPx) / t.marketPx;
    if (g > best) { best = g; ts = t.ts; }
  }
  return { rel: best, ts };
}

export interface E4Paths {
  grids: Record<E4Event, RateGrid>;
  series: Map<string, OracleSeries>;
  validation: IncumbentValidation;
}

export function seriesKey(ev: E4Event, oracle: OracleId): string {
  return `${ev}|${oracle}`;
}

/** All E4 oracle paths (EV-4 and EV-4s × E4_ORACLES) and the incumbent-model validation. */
export function buildE4Paths(points: readonly WamiaPathPoint[] = loadWamiaBaselinePath().points,
  oracles: readonly OracleId[] = E4_ORACLES): E4Paths {
  const grids: Record<E4Event, RateGrid> = { 'EV-4': ev4RateGrid(points), 'EV-4s': ev4sRateGrid(points[0].impliedYield) };
  const series = new Map<string, OracleSeries>();
  for (const ev of E4_EVENTS) for (const o of oracles) series.set(seriesKey(ev, o), buildOracleSeries(grids[ev], o));
  return { grids, series, validation: validateIncumbentModel(points, grids['EV-4']) };
}
