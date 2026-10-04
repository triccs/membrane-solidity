// Looper filter and position clustering (spec §11 step 3, docs/RESEARCH-RECALL-COVERAGE-DATASET.md:1115-1125).
//
//   - Looper: collateral in the USD-yielding set (sUSDe, USDe, sUSDS, scrvUSD, syrupUSDC, PT-*; plus syrupUSDT, sDAI and
//     eUSDe, USD_YIELDING_BEYOND_SPEC_COLLATERAL) and debt in
//     {USDC, USDT, USDS, DAI}, with debt ≥ $1,000 at the start block; size_usd = debt (:1118-1119).
//   - Cluster key = (event, protocol, collateral, debt asset, venue, LTV band, size band) (:1120).
//   - LTV band = buffer to the liquidation line d = LLTV_or_LT − LTV, edges [0,1pp), [1,2pp), [2,5pp), [5pp,∞)
//     (:1120-1121). Size band = debt in [1k,10k), [10k,100k), [100k,1M), [1M,10M), ≥10M (:1121-1122).
//   - Clusters with fewer than 3 positions merge into (protocol, collateral, other) (:1122-1123).
//   - holding_days = close_ts − open_ts for same-cluster positions closed in the 365 days before the start block;
//     the median uses closed positions only (:1124-1125).

import type { PositionRow } from '../schema.ts';
import { median } from './util.ts';

/**
 * DEPRECATED: PositionRow carries `venue_id` itself now. The wrapper is kept only so callers that still build
 * `{ row, venue_id }` items (src/sources/pull/morpho.ts) keep working; clusterPositions accepts both and takes the
 * wrapper's venue_id. Remove once no caller builds it.
 */
export interface PositionWithVenue { row: PositionRow; venue_id: string }

/** A PositionRow, or a deprecated wrapper, normalized to a PositionRow whose venue_id is set. */
export function asPositionRow(p: PositionRow | PositionWithVenue): PositionRow {
  if ('row' in p && typeof (p as PositionWithVenue).row === 'object') {
    const w = p as PositionWithVenue;
    return { ...w.row, venue_id: w.venue_id };
  }
  const r = p as PositionRow;
  if (typeof r.venue_id !== 'string' || r.venue_id === '') throw new Error(`clusters: ${r.position_key} has no venue_id`);
  return r;
}

/** cluster_id placeholder before clustering. */
export const UNCLUSTERED = 'unclustered';

/** The spec §11 step 3 set (spec :1118). */
export const USD_YIELDING_SPEC_COLLATERAL: readonly string[] = ['sUSDe', 'USDe', 'sUSDS', 'scrvUSD', 'syrupUSDC'];
/**
 * USD-yielding collateral the spec's lists do not name (audit 0.2.0): syrupUSDT (the USDT twin of syrupUSDC), sDAI (Sky
 * savings DAI) and eUSDe (Ethena's USDe wrapper). The E3 puller discovers them (sources/pull/e3/constants.ts
 * USD_YIELDING_BEYOND_SPEC, the same list; a test pins the two equal) and the looper filter accepts them, so discovery,
 * clustering and scoring agree. Rows built on them are labeled; the inclusion is a spec-change request.
 */
export const USD_YIELDING_BEYOND_SPEC_COLLATERAL: readonly string[] = ['syrupUSDT', 'sDAI', 'eUSDe'];
export const USD_YIELDING_COLLATERAL: readonly string[] = [...USD_YIELDING_SPEC_COLLATERAL, ...USD_YIELDING_BEYOND_SPEC_COLLATERAL];
/** "PT-*" (spec :1118) read literally: any symbol starting with "PT-". */
export const PT_PREFIX = 'PT-';
export const USD_DEBT: readonly string[] = ['USDC', 'USDT', 'USDS', 'DAI'];
export const LOOPER_MIN_DEBT_USD = 1_000;
export const MIN_CLUSTER_SIZE = 3;
export const HOLDING_LOOKBACK_S = 365 * 86_400;

export function isUsdYieldingCollateral(symbol: string): boolean {
  return USD_YIELDING_COLLATERAL.includes(symbol) || symbol.startsWith(PT_PREFIX);
}

export type LooperReject = 'collateral_not_usd_yielding' | 'debt_not_usd' | 'debt_below_min';

export function looperReject(r: PositionRow): LooperReject | null {
  if (!isUsdYieldingCollateral(r.collateral)) return 'collateral_not_usd_yielding';
  if (!USD_DEBT.includes(r.debt_asset)) return 'debt_not_usd';
  if (!(r.size_usd >= LOOPER_MIN_DEBT_USD)) return 'debt_below_min';
  return null;
}

export function isLooper(r: PositionRow): boolean {
  return looperReject(r) === null;
}

export type LtvBand = 'd<0' | 'd0-1pp' | 'd1-2pp' | 'd2-5pp' | 'd5pp+';

/**
 * Band of d = lltv − ltv. 'd<0' (already past the line at the start block) is NOT in the spec's edges; it is kept
 * as its own labeled band rather than folded into [0,1pp). d is rounded to 1e-12 so 0.915 − 0.905 lands in [1,2pp).
 */
export function ltvBand(lltv: number, ltv: number): LtvBand {
  const d = Math.round((lltv - ltv) * 1e12) / 1e12;
  if (d < 0) return 'd<0';
  if (d < 0.01) return 'd0-1pp';
  if (d < 0.02) return 'd1-2pp';
  if (d < 0.05) return 'd2-5pp';
  return 'd5pp+';
}

export type SizeBand = 's1k-10k' | 's10k-100k' | 's100k-1m' | 's1m-10m' | 's10m+';

/** Size band of the debt; null below $1,000 (not a looper). */
export function sizeBand(debtUsd: number): SizeBand | null {
  if (!(debtUsd >= 1_000)) return null;
  if (debtUsd < 10_000) return 's1k-10k';
  if (debtUsd < 100_000) return 's10k-100k';
  if (debtUsd < 1_000_000) return 's100k-1m';
  if (debtUsd < 10_000_000) return 's1m-10m';
  return 's10m+';
}

/** Full key; '/'-separated so it never collides with cellKey's '|' joiner. */
export function clusterKey(p: PositionRow | PositionWithVenue): string {
  const r = asPositionRow(p);
  const sb = sizeBand(r.size_usd);
  if (sb === null) throw new Error(`clusters: ${r.position_key} below the size floor`);
  return [r.event_id, r.protocol, r.collateral, r.debt_asset, r.venue_id, ltvBand(r.lltv_or_lt, r.ltv), sb].join('/');
}

export function otherClusterKey(r: PositionRow): string {
  return [r.event_id, r.protocol, r.collateral, 'other'].join('/');
}

export interface ClusterSummary {
  cluster_id: string;
  merged: boolean;
  /** True when even the merged "other" cluster has fewer than MIN_CLUSTER_SIZE members. */
  undersized: boolean;
  n: number;
  debtUsd: number;
  ltvMedian: number;
  /** Source keys folded into this cluster (one per original key). */
  sourceKeys: string[];
  holding_days_median: number | null;
  holdingSample: number;
}

export interface ClusterResult {
  /** Clustered looper rows, input order, cluster_id set; each row's venue_id is the venue it borrows from. */
  rows: PositionRow[];
  clusters: ClusterSummary[];
  excluded: { row: PositionRow; reason: LooperReject }[];
}

/** holding_days of one position; null unless both open_ts and close_ts are known. */
export function holdingDays(r: Pick<PositionRow, 'open_ts' | 'close_ts'>): number | null {
  if (r.open_ts === null || r.close_ts === null) return null;
  if (r.close_ts < r.open_ts) throw new Error('clusters: close_ts before open_ts');
  return (r.close_ts - r.open_ts) / 86_400;
}

/** Median holding days over positions closed in [startTs − 365 d, startTs]; null when none qualify. */
export function medianHoldingDays(closed: readonly Pick<PositionRow, 'open_ts' | 'close_ts'>[], startTs: number): { median: number | null; n: number } {
  const xs: number[] = [];
  for (const r of closed) {
    const h = holdingDays(r);
    if (h === null) continue;
    if (r.close_ts! > startTs || r.close_ts! < startTs - HOLDING_LOOKBACK_S) continue;
    xs.push(h);
  }
  return { median: median(xs), n: xs.length };
}

export interface ClusterOptions {
  minClusterSize?: number;
  /** Historical (closed) positions, already carrying the same cluster_id scheme (assign with clusterKey). */
  closedHistory?: readonly PositionRow[];
  /** events.start_ts per event, for the holding-days lookback. */
  startTsByEvent?: Readonly<Record<string, number>>;
}

/**
 * Filters to loopers, keys (with each row's venue_id), merges small clusters, and returns rows with cluster_id set.
 * Input order preserved. Accepts the deprecated `{ row, venue_id }` wrapper too (see PositionWithVenue).
 */
export function clusterPositions(items: readonly (PositionRow | PositionWithVenue)[], opts: ClusterOptions = {}): ClusterResult {
  const minSize = opts.minClusterSize ?? MIN_CLUSTER_SIZE;
  const excluded: ClusterResult['excluded'] = [];
  const kept: { p: PositionRow; key: string }[] = [];
  for (const item of items) {
    const p = asPositionRow(item);
    const why = looperReject(p);
    if (why) { excluded.push({ row: p, reason: why }); continue; }
    kept.push({ p, key: clusterKey(p) });
  }
  const count = new Map<string, number>();
  for (const k of kept) count.set(k.key, (count.get(k.key) ?? 0) + 1);
  const finalKey = (k: { p: PositionRow; key: string }) => ((count.get(k.key) ?? 0) < minSize ? otherClusterKey(k.p) : k.key);

  const rows: PositionRow[] = [];
  const groups = new Map<string, { rows: PositionRow[]; sourceKeys: Set<string>; merged: boolean }>();
  for (const k of kept) {
    const id = finalKey(k);
    const row = { ...k.p, cluster_id: id };
    rows.push(row);
    const g = groups.get(id) ?? { rows: [], sourceKeys: new Set<string>(), merged: id !== k.key };
    g.rows.push(row);
    g.sourceKeys.add(k.key);
    groups.set(id, g);
  }
  const clusters: ClusterSummary[] = [...groups.entries()].map(([id, g]) => {
    const ev = g.rows[0]!.event_id;
    const startTs = opts.startTsByEvent?.[ev];
    const hist = opts.closedHistory && startTs !== undefined
      ? medianHoldingDays(opts.closedHistory.filter((r) => r.cluster_id === id), startTs)
      : { median: null, n: 0 };
    return {
      cluster_id: id,
      merged: g.merged,
      undersized: g.rows.length < minSize,
      n: g.rows.length,
      debtUsd: g.rows.reduce((a, r) => a + r.size_usd, 0),
      ltvMedian: median(g.rows.map((r) => r.ltv)) as number,
      sourceKeys: [...g.sourceKeys].sort(),
      holding_days_median: hist.median,
      holdingSample: hist.n,
    };
  }).sort((a, b) => b.debtUsd - a.debtUsd);
  return { rows, clusters, excluded };
}
