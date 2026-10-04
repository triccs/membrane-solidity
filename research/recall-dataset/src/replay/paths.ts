// E4 oracle paths on EV-4 (the real path, from the chain pull) and EV-4s (the synthetic repricing): spec §5 (E4 row,
// event windows), §11 step 4 (the oracle set), §7.1 `oracle_paths`.
//
// One Pendle state variable drives every model oracle: the market's lnImpliedRate. PT→asset = e^{−lnRate·τ/yr}
// (= (1 + APY)^{−τ}), τ = expiry − t, yr = 365 d (pendle-finance/pendle-core-v2-public@87685c89d0:
// contracts/oracles/PtYtLpOracle/PendlePYOracleLib.sol:65-76; MarketMathCore.sol:316-324). A TWAP of d seconds is the
// time-weighted mean of lnImpliedRate over [t − d, t] (PendlePYOracleLib.sol:96-107), where the cumulative accrues the
// rate in force since the previous observation (core/Market/OracleLib.sol:16-26): the rate set by block b's trades is in
// force from b's timestamp on.
//
// The rate path (EV-4): every UpdateImpliedRate log since the market's deployment (data/chain/e4/pendle_implied_rate),
// the last log of each block setting the block's end-of-block rate. It covers the pre-event history the 3,600 s TWAPs
// read and the whole EV-4 window (no held state). Checked against the pulled readState/observe values at every grid block
// (PathValidation).
//
// Oracles (spec §11 step 4; `OracleId` in src/schema.ts):
//   incumbent            EV-4: the market oracle's observed price() at every tick (data/chain/e4/oracle). The model
//                        min(900 s TWAP PT→asset, 1 − 6%·τ) is checked against it (PathValidation.incumbentModel).
//                        EV-4s: the model on the synthetic path.
//   fixed_curve          underlying 3,600 s TWAP × (1 − 0.06·τ).
//   membrane_esa_maxNN   PT→asset over a 3,600 s TWAP × underlying, served only inside the band [1 − max·τ, 1 − baseline·τ];
//                        outside it the asset is UNPRICEABLE (contracts/oracle/ExpirySeriesAdapter.sol:17-50; ESA-R1/R2).
//                        Band parameters are the spec's interim values (OQ-7).
//   capped_discount_*    underlying × (1 + r_t)^{−τ}, r_t = r_{t−1h} + clip(r900_t − r_{t−1h}, ±cap), r900 the 900 s TWAP APY;
//                        the cap is the largest (p99: the 99th percentile) absolute hourly change of r900 over the 30
//                        days before 2026-08-24 (CALM_CAP_WINDOW), from the same rate logs.
// Underlying (EV-4): the market value of one PT accounting-asset unit = the 3,600 s TWAP of Curve reUSD/USDC's
// rate-adjusted EMA price, reUSD market / NAV (data/chain/e4/curve_state `reusd_market_over_nav`, sampled every 25 blocks
// then hourly): the spec's "SY.exchangeRate × TWAP(price_oracle(0))" per asset unit, since PT→asset already carries the
// exchange rate. EV-4s: held at its t0 value (spec §11 step 4: "reUSD price and SY.exchangeRate stay at t0").
//
// Ticks: EV-4 = every pulled grid block in [t0, t0 + 24 h] (every block for 2 h, every 5th block after: exact block
// numbers and timestamps). EV-4s = TICK_SCHEDULE_EV4S on the synthetic clock (12 s slots; blocks are slot estimates).

import type { PricePath, Tick } from '../common/contracts.ts';
import type { OracleId, OraclePathRow, Proxy } from '../schema.ts';
import { PROVENANCE_LABELS } from '../schema.ts';
import { E4_ANCHORS, E4_CHAIN_ANCHORS, E4_PT_EXPIRY_TS, EV4S_DURATION_S } from '../sources/events.ts';
import { SLOT_SECONDS } from '../sources/util.ts';
import { PENDLE_IMPLIED_RATE_TIME } from '../venues/pendle.ts';
import { ONE_BLOCK_S } from '../membrane/params.ts';
import type { E4Block, E4CurveState, E4Oracle, E4PendleImpliedRate, E4PendleState } from '../sources/chain.ts';
import { units } from '../sources/chain.ts';

// ---------------------------------------------------------------------------------------------------------------
// Named constants (each cited or a labeled modeling assumption)
// ---------------------------------------------------------------------------------------------------------------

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
/** Underlying TWAP (spec §11 step 4: "the 3,600 s TWAP of Curve reUSD/USDC price_oracle(0)"). */
export const UNDERLYING_TWAP_S = 3600;
/** capped_discount: the 900 s TWAP feeding r900 and the one-hour recursion step (spec §11 step 4 (3)). */
export const CAPPED_R900_TWAP_S = 900;
export const CAPPED_STEP_S = 3600;
/** Calm window of the cap (spec §11 step 4 (3)): the 30 days before 2026-08-24 00:00Z. */
export const CALM_CAP_WINDOW = { fromTs: 1_784_937_600, toTs: 1_787_529_600 } as const;
/**
 * ASSUMPTION: the calm-window cap is computed WITHOUT the spec's filter "excluding hours with a single swap above 1% of
 * pool TVL": swaps were pulled only for t0 ± 7,200 blocks, not for the 30 calm days. Unfiltered hourly moves are at
 * least as large as filtered ones, so the cap is an upper bound: the capped oracle follows the dip at least as fast as
 * the spec's would (more breaches) → bound_worst.
 */
export const CAPPED_CAP_UNFILTERED = 'calm_cap_without_swap_size_filter' as const;
export const CAPPED_CAP_PROXY_SIDE: Proxy = 'bound_worst';
/**
 * ASSUMPTION: the capped recursion starts CAPPED_WARMUP_S before t0 with r = r900 (an oracle already running); before
 * that r_t = r900_t. The recursion forgets its start within a few hours whenever |Δr900| < cap per hour.
 */
export const CAPPED_WARMUP_S = 86_400;
/** ASSUMPTION: the PT's accounting asset (USDC) is worth $1 (sources/pull/morpho.ts LOAN_TOKEN_USD; PT_ASSET_USD). */
export const PT_ASSET_USD = 1;
/** ASSUMPTION: USDC/USDT, the loan tokens, are worth $1. */
export const LOAN_ASSET_USD = 1;

/** EV-4s scenario (spec §11 step 4): APY end, ramp length, duration. */
export const EV4S_APY_END = 0.2037;
export const EV4S_RAMP_S = 6 * 3600;
/** EV-4s synthetic rate grid step: one slot. */
export const EV4S_STEP_S = ONE_BLOCK_S;
/** EV-4 window: t0 → t0 + 24 h (spec §5; sources/events.ts E4_CHAIN_ANCHORS.ev4End). */
export const EV4_DURATION_S = 86_400;

/**
 * EV-4s keeper-clock tick schedule (MODELING CHOICE): one slot through the 6 h ramp plus 1 h, 60 s to 48 h, 600 s to
 * 7 d. EV-4 ticks are the pulled grid blocks (one block for 2 h, every 5th block to 24 h).
 */
export const TICK_SCHEDULE_EV4S: ReadonlyArray<{ untilS: number; stepS: number }> = [
  { untilS: EV4S_RAMP_S + 3600, stepS: ONE_BLOCK_S }, { untilS: 48 * 3600, stepS: 60 }, { untilS: EV4S_DURATION_S, stepS: 600 },
];
/** Seconds after t0 from which a tick is "coarse" (step > one block): EV-4 grid every block to t0 + 600 blocks. */
export const COARSE_FROM_S: Readonly<Record<'EV-4' | 'EV-4s', number>> = { 'EV-4': 7200, 'EV-4s': EV4S_RAMP_S + 3600 };
export function coarseFromS(ev: 'EV-4' | 'EV-4s'): number {
  return COARSE_FROM_S[ev];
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
  return PROXY_ORDER[i]!;
}

// ---------------------------------------------------------------------------------------------------------------
// Piecewise-constant series with an exact integral
// ---------------------------------------------------------------------------------------------------------------

/** A value in force from each change time on (before the first change: the first value). */
export interface StepPath {
  ts: Float64Array;
  v: Float64Array;
  /** cum[k] = ∫_{ts[0]}^{ts[k]} v ds. */
  cum: Float64Array;
}

export function makeStepPath(points: readonly { ts: number; v: number }[]): StepPath {
  const s = [...points].sort((a, b) => a.ts - b.ts);
  const ts: number[] = [];
  const v: number[] = [];
  for (const p of s) {
    if (!Number.isFinite(p.v)) throw new Error('StepPath: non-finite value');
    if (ts.length && ts[ts.length - 1] === p.ts) v[v.length - 1] = p.v;
    else { ts.push(p.ts); v.push(p.v); }
  }
  if (ts.length === 0) throw new Error('StepPath: empty');
  const cum = new Float64Array(ts.length);
  for (let k = 1; k < ts.length; k++) cum[k] = cum[k - 1]! + v[k - 1]! * (ts[k]! - ts[k - 1]!);
  return { ts: Float64Array.from(ts), v: Float64Array.from(v), cum };
}

function idxAt(p: StepPath, t: number): number {
  if (t < p.ts[0]!) return -1;
  let lo = 0;
  let hi = p.ts.length - 1;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (p.ts[mid]! <= t) lo = mid; else hi = mid - 1;
  }
  return lo;
}

/** Value in force at t (a change at exactly t is in force: the end-of-block state). */
export function valueAt(p: StepPath, t: number): number {
  const k = idxAt(p, t);
  return k < 0 ? p.v[0]! : p.v[k]!;
}

/** ∫_{ts[0]}^{t} v ds (negative before ts[0], at the first value). */
export function cumAt(p: StepPath, t: number): number {
  const k = idxAt(p, t);
  if (k < 0) return -p.v[0]! * (p.ts[0]! - t);
  return p.cum[k]! + p.v[k]! * (t - p.ts[k]!);
}

/** Time-weighted mean over [t − d, t]. */
export function twap(p: StepPath, t: number, d: number): number {
  if (!(d > 0)) throw new Error('twap: duration must be > 0');
  return (cumAt(p, t) - cumAt(p, t - d)) / d;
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
// Rate paths from the chain
// ---------------------------------------------------------------------------------------------------------------

/** lnImpliedRate path from the UpdateImpliedRate logs (the last log of a block sets its end-of-block rate). */
export function ratePathFromLogs(logs: readonly E4PendleImpliedRate[]): StepPath {
  const byBlock = new Map<number, E4PendleImpliedRate>();
  for (const l of logs) {
    const prev = byBlock.get(l.block);
    if (!prev || l.log_index > prev.log_index) byBlock.set(l.block, l);
  }
  return makeStepPath([...byBlock.values()].map((l) => ({ ts: l.ts, v: units(l.ln_rate_raw, 18) })));
}

/** The EV-4s APY at time t (spec §11 step 4): linear ramp from the t0 APY to EV4S_APY_END over EV4S_RAMP_S, then flat. */
export function ev4sApy(t: number, t0: number, apy0: number): number {
  const f = Math.min(1, Math.max(0, (t - t0) / EV4S_RAMP_S));
  return apy0 + (EV4S_APY_END - apy0) * f;
}

/** EV-4s rate path: the real rate before t0, then the ramp on a one-slot step, held after the ramp. */
export function ev4sRatePath(real: StepPath, t0: number): StepPath {
  const apy0 = Math.expm1(valueAt(real, t0));
  const pts: { ts: number; v: number }[] = [];
  for (let k = 0; k < real.ts.length && real.ts[k]! < t0; k++) pts.push({ ts: real.ts[k]!, v: real.v[k]! });
  for (let t = t0; t <= t0 + EV4S_RAMP_S; t += EV4S_STEP_S) pts.push({ ts: t, v: Math.log1p(ev4sApy(t, t0, apy0)) });
  return makeStepPath(pts);
}

/** Underlying (reUSD market / NAV per asset unit) step path from curve_state. */
export function underlyingPath(rows: readonly E4CurveState[]): StepPath {
  return makeStepPath(rows.map((r) => ({ ts: r.ts, v: r.reusd_market_over_nav })));
}

// ---------------------------------------------------------------------------------------------------------------
// Oracle formulas
// ---------------------------------------------------------------------------------------------------------------

export interface OraclePoint { px: number; unpriceable: boolean }

/** The market-creator oracle model: min(900 s TWAP PT→asset, 1 − 6%·τ), loan tokens per PT. */
export function incumbentModel(rate: StepPath, t: number): number {
  return Math.min(ptToAsset(twap(rate, t, INCUMBENT_TWAP_S), t), 1 - INCUMBENT_LINEAR_APR * tauYears(t));
}

export function fixedCurve(under: number, t: number): number {
  return under * (1 - FIXED_CURVE_APR * tauYears(t));
}

/** ESA: PT→asset over the 3,600 s TWAP × underlying, unpriceable outside [1 − max·τ, 1 − baseline·τ] (ExpirySeriesAdapter.sol:21-31). */
export function esa(rate: StepPath, under: number, t: number, maxApr: number): OraclePoint {
  const tau = tauYears(t);
  const r = ptToAsset(twap(rate, t, ESA_TWAP_S), t);
  return { px: r * under, unpriceable: r < 1 - maxApr * tau || r > 1 - ESA_BASELINE_APR * tau };
}

/** r900 (900 s TWAP implied APY) at t. */
export function r900(rate: StepPath, t: number): number {
  return Math.expm1(twap(rate, t, CAPPED_R900_TWAP_S));
}

/** The capped recursion r_t (spec §11 step 4 (3)), memoized; before `warmStart` r_t = r900_t. */
export function cappedApy(rate: StepPath, cap: number, warmStart: number, memo: Map<number, number> = new Map()): (t: number) => number {
  const f = (t: number): number => {
    if (t < warmStart) return r900(rate, t);
    const hit = memo.get(t);
    if (hit !== undefined) return hit;
    // Iterate down to the warm-up start, then back up (no recursion depth limit).
    const chain: number[] = [];
    let s = t;
    while (s >= warmStart && !memo.has(s)) { chain.push(s); s -= CAPPED_STEP_S; }
    let prev = s >= warmStart ? memo.get(s)! : r900(rate, s);
    for (let k = chain.length - 1; k >= 0; k--) {
      const ts = chain[k]!;
      const r = prev + Math.max(-cap, Math.min(cap, r900(rate, ts) - prev));
      memo.set(ts, r);
      prev = r;
    }
    return memo.get(t)!;
  };
  return f;
}

/** Hourly r900 changes over the calm window → { max, p99 } caps (spec §11 step 4 (3)). */
export function calmCaps(rate: StepPath, window: { fromTs: number; toTs: number } = CALM_CAP_WINDOW): { max: number; p99: number; hours: number } {
  const d: number[] = [];
  let prev = r900(rate, window.fromTs);
  for (let t = window.fromTs + CAPPED_STEP_S; t <= window.toTs; t += CAPPED_STEP_S) {
    const r = r900(rate, t);
    d.push(Math.abs(r - prev));
    prev = r;
  }
  if (d.length === 0) throw new Error('calmCaps: empty window');
  const s = [...d].sort((a, b) => a - b);
  const p99 = s[Math.min(s.length - 1, Math.ceil(0.99 * s.length) - 1)]!;
  return { max: s[s.length - 1]!, p99, hours: d.length };
}

// ---------------------------------------------------------------------------------------------------------------
// Paths
// ---------------------------------------------------------------------------------------------------------------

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

export interface PathValidation {
  /** EV-4: the incumbent model vs the observed oracle at every tick. */
  incumbentModel: { points: number; maxRelErr: number; worstBlock: number | null };
  /** EV-4: the rate path's end-of-block rate and TWAPs vs the pulled readState / observe at every pendle_state row. */
  rateVsReadState: { points: number; maxAbsLnErr: number };
  twap900VsObserve: { points: number; maxAbsLnErr: number };
  twap3600VsObserve: { points: number; maxAbsLnErr: number };
  /** EV-4: Pendle spot from the rate path vs the pulled pt_px_spot. */
  spotVsPull: { points: number; maxRelErr: number };
}

export interface E4Paths {
  rate: Record<E4Event, StepPath>;
  underlying: StepPath;
  series: Map<string, OracleSeries>;
  /** NAV mark of PT per event (spec §6.4: the replay's oracle mark for PT; the market oracle's on both sides). */
  nav: Record<E4Event, { ts: Float64Array; px: Float64Array }>;
  caps: { max: number; p99: number; hours: number };
  validation: PathValidation;
  ticks: Record<E4Event, { block: number; ts: number }[]>;
  apy0: number;
}

export function seriesKey(ev: E4Event, oracle: OracleId): string {
  return `${ev}|${oracle}`;
}

/** EV-4s ticks on the synthetic clock (slot-estimated blocks). */
export function ev4sTicks(t0: number, b0: number): { block: number; ts: number }[] {
  const out: { block: number; ts: number }[] = [];
  let prev: number | null = null;
  for (const seg of TICK_SCHEDULE_EV4S) {
    for (let t = prev === null ? 0 : prev + seg.stepS; t <= seg.untilS; t += seg.stepS) {
      out.push({ block: b0 + Math.floor(t / SLOT_SECONDS), ts: t0 + t });
    }
    prev = seg.untilS;
  }
  return out;
}

export interface E4PathInputs {
  blocks: readonly E4Block[];
  impliedRate: readonly E4PendleImpliedRate[];
  pendleState: readonly E4PendleState[];
  oracle: readonly E4Oracle[];
  curve: readonly E4CurveState[];
}

/** Build every E4 oracle path from the chain tables. */
export function buildE4Paths(inp: E4PathInputs, oracles: readonly OracleId[] = E4_ORACLES): E4Paths {
  const t0 = E4_ANCHORS.t0.ts;
  const b0 = E4_ANCHORS.t0.block;
  const ev4EndTs = E4_CHAIN_ANCHORS.ev4End.ts;
  const real = ratePathFromLogs(inp.impliedRate);
  const synth = ev4sRatePath(real, t0);
  const rate: Record<E4Event, StepPath> = { 'EV-4': real, 'EV-4s': synth };
  const under = underlyingPath(inp.curve);
  const under0 = twap(under, t0, UNDERLYING_TWAP_S);
  const caps = calmCaps(real);
  const pendleAt = new Map(inp.pendleState.map((r) => [r.block, r]));
  const oracleAt = new Map(inp.oracle.map((r) => [r.block, r]));
  const ev4Ticks = inp.blocks.filter((b) => b.ts >= t0 && b.ts <= ev4EndTs).map((b) => ({ block: b.block, ts: b.ts }))
    .sort((a, b) => a.block - b.block);
  if (ev4Ticks[0]?.block !== b0) throw new Error('buildE4Paths: EV-4 ticks do not start at t0');
  if (ev4Ticks[ev4Ticks.length - 1]!.block !== E4_CHAIN_ANCHORS.ev4End.block) throw new Error('buildE4Paths: EV-4 ticks do not end at the EV-4 end block');
  const ticks: Record<E4Event, { block: number; ts: number }[]> = { 'EV-4': ev4Ticks, 'EV-4s': ev4sTicks(t0, b0) };

  // ---- validation against the pulled readState / observe / oracle ----
  const v: PathValidation = {
    incumbentModel: { points: 0, maxRelErr: 0, worstBlock: null },
    rateVsReadState: { points: 0, maxAbsLnErr: 0 }, twap900VsObserve: { points: 0, maxAbsLnErr: 0 },
    twap3600VsObserve: { points: 0, maxAbsLnErr: 0 }, spotVsPull: { points: 0, maxRelErr: 0 },
  };
  for (const r of inp.pendleState) {
    if (r.ts < t0 || r.ts > ev4EndTs) continue;
    const upd = (o: { points: number; maxAbsLnErr: number }, a: number, b: number): void => { o.points++; o.maxAbsLnErr = Math.max(o.maxAbsLnErr, Math.abs(a - b)); };
    upd(v.rateVsReadState, valueAt(real, r.ts), units(r.last_ln_implied_rate_raw, 18));
    upd(v.twap900VsObserve, twap(real, r.ts, 900), units(r.ln_twap_900_raw, 18));
    upd(v.twap3600VsObserve, twap(real, r.ts, 3600), units(r.ln_twap_3600_raw, 18));
    v.spotVsPull.points++;
    v.spotVsPull.maxRelErr = Math.max(v.spotVsPull.maxRelErr, Math.abs(ptToAsset(valueAt(real, r.ts), r.ts) / r.pt_px_spot - 1));
  }
  for (const tk of ev4Ticks) {
    const o = oracleAt.get(tk.block);
    if (!o) throw new Error(`buildE4Paths: no oracle row at block ${tk.block}`);
    const m = incumbentModel(real, tk.ts);
    const e = Math.abs(m / o.price - 1);
    v.incumbentModel.points++;
    if (e > v.incumbentModel.maxRelErr) { v.incumbentModel.maxRelErr = e; v.incumbentModel.worstBlock = tk.block; }
  }

  // ---- oracle series ----
  const series = new Map<string, OracleSeries>();
  const nav = {} as E4Paths['nav'];
  for (const ev of E4_EVENTS) {
    const rp = rate[ev];
    const capFns: Partial<Record<OracleId, (t: number) => number>> = {
      capped_discount_max: cappedApy(rp, caps.max, t0 - CAPPED_WARMUP_S),
      capped_discount_p99: cappedApy(rp, caps.p99, t0 - CAPPED_WARMUP_S),
    };
    const underAt = (t: number): number => (ev === 'EV-4' ? twap(under, t, UNDERLYING_TWAP_S) : under0);
    for (const oracle of oracles) {
      const tks: Tick[] = [];
      const tickProxy: Proxy[] = [];
      for (const tk of ticks[ev]) {
        let px: number;
        let unp = false;
        switch (oracle) {
          case 'incumbent':
            px = ev === 'EV-4' ? oracleAt.get(tk.block)!.price * LOAN_ASSET_USD : incumbentModel(rp, tk.ts) * LOAN_ASSET_USD;
            break;
          case 'fixed_curve': px = fixedCurve(underAt(tk.ts), tk.ts) * PT_ASSET_USD; break;
          case 'membrane_esa_max15': case 'membrane_esa_max25': case 'membrane_esa_max50': {
            const o = esa(rp, underAt(tk.ts), tk.ts, ESA_MAX_APR[oracle]);
            px = o.px * PT_ASSET_USD;
            unp = o.unpriceable;
            break;
          }
          case 'capped_discount_max': case 'capped_discount_p99':
            px = underAt(tk.ts) * Math.pow(1 + capFns[oracle]!(tk.ts), -tauYears(tk.ts)) * PT_ASSET_USD;
            break;
          default: throw new Error(`buildE4Paths: oracle ${oracle} is not built for E4`);
        }
        let mkt: number;
        if (ev === 'EV-4') {
          const ps = pendleAt.get(tk.block);
          if (!ps) throw new Error(`buildE4Paths: no pendle_state row at block ${tk.block}`);
          mkt = ps.pt_px_spot * PT_ASSET_USD;
        } else {
          mkt = ptToAsset(valueAt(rp, tk.ts), tk.ts) * PT_ASSET_USD;
        }
        tks.push({ block: tk.block, ts: tk.ts, collateralPx: px, marketPx: mkt, unpriceable: unp });
        tickProxy.push(oracle.startsWith('capped_discount') ? CAPPED_CAP_PROXY_SIDE : 'none');
      }
      const labels: string[] = [`oracle_model:${oracle}`];
      if (ev === 'EV-4') {
        labels.push('ev4_source:chain_pull');
        if (oracle === 'incumbent') labels.push('incumbent:observed_oracle_price');
        else labels.push('underlying:curve_reusd_market_over_nav_twap3600');
      } else {
        labels.push('ev4s_synthetic_repricing', PROVENANCE_LABELS.slot_estimated, 'underlying:held_at_t0');
      }
      if (oracle.startsWith('capped_discount')) labels.push(`capped_cap:${oracle === 'capped_discount_max' ? caps.max : caps.p99}`, CAPPED_CAP_UNFILTERED);
      if (oracle.startsWith('membrane_esa')) labels.push('esa_upward_growth_clamp_not_modeled');
      series.set(seriesKey(ev, oracle), {
        event: ev, oracleId: oracle, path: { id: `${ev}:${oracle}`, ticks: tks, proxy: maxProxy(...tickProxy), proxyErrUsd: null },
        tickProxy, px0: tks[0]!.collateralPx, labels,
      });
    }
    const inc = series.get(seriesKey(ev, 'incumbent'));
    const navTicks = inc ? inc.path.ticks : ticks[ev].map((tk) => ({ ts: tk.ts, collateralPx: ev === 'EV-4' ? oracleAt.get(tk.block)!.price : incumbentModel(rp, tk.ts) }));
    nav[ev] = { ts: Float64Array.from(navTicks.map((t) => t.ts)), px: Float64Array.from(navTicks.map((t) => t.collateralPx)) };
  }
  return { rate, underlying: under, series, nav, caps, validation: v, ticks, apy0: Math.expm1(valueAt(real, t0)) };
}

/** NAV mark at ts (the last mark at or before ts). */
export function navAt(n: { ts: Float64Array; px: Float64Array }, ts: number): number {
  let lo = 0;
  let hi = n.ts.length - 1;
  if (ts <= n.ts[0]!) return n.px[0]!;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (n.ts[mid]! <= ts) lo = mid; else hi = mid - 1;
  }
  return n.px[lo]!;
}

/** oracle_paths rows (PK event_id, oracle_id, block): one per tick. */
export function oraclePathRows(s: OracleSeries): OraclePathRow[] {
  return s.path.ticks.map((t, i) => ({
    event_id: s.event, oracle_id: s.oracleId, block: t.block, ts: t.ts, price_usd: t.collateralPx,
    market_px_usd: t.marketPx, unpriceable: t.unpriceable === true, proxy: s.tickProxy[i]!,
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
