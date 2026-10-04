// Looper filter and position clustering (spec §11 step 3, docs/RESEARCH-RECALL-COVERAGE-DATASET.md:1115-1125).
//
//   - Looper: collateral in the USD-yielding set (sUSDe, USDe, sUSDS, scrvUSD, syrupUSDC, PT-*) and debt in
//     {USDC, USDT, USDS, DAI}, with debt ≥ $1,000 at the start block; size_usd = debt (:1118-1119).
//   - Cluster key = (event, protocol, collateral, debt asset, venue, LTV band, size band) (:1120).
//   - LTV band = buffer to the liquidation line d = LLTV_or_LT − LTV, edges [0,1pp), [1,2pp), [2,5pp), [5pp,∞)
//     (:1120-1121). Size band = debt in [1k,10k), [10k,100k), [100k,1M), [1M,10M), ≥10M (:1121-1122).
//   - Clusters with fewer than 3 positions merge into (protocol, collateral, other) (:1122-1123).
//   - holding_days = close_ts − open_ts for same-cluster positions closed in the 365 days before the start block;
//     the median uses closed positions only (:1124-1125).

import type { PositionRow } from '../schema.ts';
import { median } from './util.ts';

/** A position plus the venue it borrows from (the positions table has no venue column; see shared-change request). */
export interface PositionWithVenue { row: PositionRow; venue_id: string }

/** cluster_id placeholder before clustering. */
export const UNCLUSTERED = 'unclustered';

export const USD_YIELDING_COLLATERAL: readonly string[] = ['sUSDe', 'USDe', 'sUSDS', 'scrvUSD', 'syrupUSDC'];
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
export function clusterKey(p: PositionWithVenue): string {
  const r = p.row;
  const sb = sizeBand(r.size_usd);
  if (sb === null) throw new Error(`clusters: ${r.position_key} below the size floor`);
  return [r.event_id, r.protocol, r.collateral, r.debt_asset, p.venue_id, ltvBand(r.lltv_or_lt, r.ltv), sb].join('/');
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
  rows: PositionRow[];
  /** venue per clustered row, same order as rows. */
  venues: string[];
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

/** Filters to loopers, keys, merges small clusters, and returns rows with cluster_id set. Input order preserved. */
export function clusterPositions(items: readonly PositionWithVenue[], opts: ClusterOptions = {}): ClusterResult {
  const minSize = opts.minClusterSize ?? MIN_CLUSTER_SIZE;
  const excluded: ClusterResult['excluded'] = [];
  const kept: { p: PositionWithVenue; key: string }[] = [];
  for (const p of items) {
    const why = looperReject(p.row);
    if (why) { excluded.push({ row: p.row, reason: why }); continue; }
    kept.push({ p, key: clusterKey(p) });
  }
  const count = new Map<string, number>();
  for (const k of kept) count.set(k.key, (count.get(k.key) ?? 0) + 1);
  const finalKey = (k: { p: PositionWithVenue; key: string }) => ((count.get(k.key) ?? 0) < minSize ? otherClusterKey(k.p.row) : k.key);

  const rows: PositionRow[] = [];
  const venues: string[] = [];
  const groups = new Map<string, { rows: PositionRow[]; sourceKeys: Set<string>; merged: boolean }>();
  for (const k of kept) {
    const id = finalKey(k);
    const row = { ...k.p.row, cluster_id: id };
    rows.push(row);
    venues.push(k.p.venue_id);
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
  return { rows, venues, clusters, excluded };
}
