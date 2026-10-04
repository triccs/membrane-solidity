// Core USDC utilization at every state-changing block, and the EV-3 end rule (spec §5 "Event windows"; constants.ts
// EV3_END_RUN_S states the reading).
//
// Why event-driven reads are exact: every change to a reserve's totals emits ReserveDataUpdated (AAVE/interfaces/
// IPool.sol:147-154; ReserveLogic.updateInterestRatesAndVirtualBalance runs on supply, withdraw, borrow, repay,
// liquidation, flash loan, deficit cover and rate-data changes). Between two such blocks the virtual balance is fixed and
// the debt grows only by interest, so utilization only drifts UP. A block whose utilization is below optimal is followed
// by an upper-bound check on that drift (debt × 2·r·Δt / year, r = the block's variable borrow rate; ≥ the compounded
// growth for r·Δt/year ≤ 1); when the bound reaches optimal, the state is read on chain at the block before the next
// change ('pre_event'), so the rule never rests on the bound alone.

import type { RpcClient } from '../../rpc.ts';
import { RAY } from '../common.ts';
import {
  belowOptimal, borrowUsageRatio, decodeInterestRateDataBps, decodeReserveData, pullReserveUpdateBlocks, RESERVE_DATA_LEGACY,
  type ReserveUpdateBlock,
} from '../aave.ts';
import { FN } from '../selectors.ts';
import { blockAtOrBefore, blockTimes, callAt, mustAt } from './calls.ts';
import { EV3_END_RUN_S, EV3_SCAN_CHUNK_BLOCKS, EV3_SCAN_MAX_BLOCKS, SECONDS_PER_YEAR } from './constants.ts';

export type UtilPointKind = 'event' | 'pre_event' | 'frontier' | 'run_end_check';

export interface UtilPoint {
  block: number; ts: number; kind: UtilPointKind;
  /** ReserveDataUpdated logs in the block (null for non-event reads). */
  rdu_count: number | null; tx_index_min: number | null; tx_index_max: number | null;
  debt_raw: bigint; vub_raw: bigint; utilization: number; optimal_bps: number; below: boolean;
  strategy: string; variable_borrow_rate_ray: bigint; liquidity_rate_ray: bigint; last_update_ts: number;
  /** The block's last ReserveDataUpdated variableBorrowRate equals getReserveData's (null for non-event reads). */
  rdu_rate_match: boolean | null;
}

export interface UtilRef { pool: string; asset: string; variableDebtToken: string }

/** Utilization reads at `blocks` (3 Pool/token calls + the IR strategy + a header per block, all batched). */
export async function readUtilAt(c: RpcClient, ref: UtilRef, blocks: readonly number[], kind: UtilPointKind, rdu?: ReadonlyMap<number, ReserveUpdateBlock>): Promise<UtilPoint[]> {
  const bs = [...new Set(blocks)].sort((a, b) => a - b);
  if (bs.length === 0) return [];
  const r1 = await callAt(c, bs.flatMap((b) => [
    { to: ref.pool, sig: FN.getReserveData.sig, args: [ref.asset], returns: [RESERVE_DATA_LEGACY], block: b },
    { to: ref.pool, sig: FN.getVirtualUnderlyingBalance.sig, args: [ref.asset], returns: ['uint128'], block: b },
    { to: ref.variableDebtToken, sig: FN.totalSupply.sig, returns: ['uint256'], block: b },
  ]));
  const reserves = bs.map((b, i) => {
    const rd = decodeReserveData(mustAt(r1[i * 3]!, `getReserveData at ${b}`));
    if (rd.variableDebtTokenAddress.toLowerCase() !== ref.variableDebtToken.toLowerCase()) throw new Error(`e3 util: variable debt token changed at ${b}`);
    return rd;
  });
  const r2 = await callAt(c, bs.map((b, i) => ({
    to: reserves[i]!.interestRateStrategyAddress, sig: FN.getInterestRateDataBps.sig, args: [ref.asset], returns: ['(uint16,uint32,uint32,uint32)'], block: b,
  })));
  const ts = await blockTimes(c, bs);
  return bs.map((b, i) => {
    const rd = reserves[i]!;
    const vub = mustAt(r1[i * 3 + 1]!, `getVirtualUnderlyingBalance at ${b}`)[0] as bigint;
    const debt = mustAt(r1[i * 3 + 2]!, `variableDebt.totalSupply at ${b}`)[0] as bigint;
    const ir = decodeInterestRateDataBps(mustAt(r2[i]!, `getInterestRateDataBps at ${b}`));
    const u = rdu?.get(b);
    return {
      block: b, ts: ts.get(b)!, kind, rdu_count: u?.count ?? null, tx_index_min: u?.txIndexMin ?? null, tx_index_max: u?.txIndexMax ?? null,
      debt_raw: debt, vub_raw: vub, utilization: borrowUsageRatio(debt, vub), optimal_bps: ir.optimalUsageRatioBps,
      below: belowOptimal(debt, vub, ir.optimalUsageRatioBps), strategy: rd.interestRateStrategyAddress.toLowerCase(),
      variable_borrow_rate_ray: rd.currentVariableBorrowRate, liquidity_rate_ray: rd.currentLiquidityRate, last_update_ts: rd.lastUpdateTimestamp,
      rdu_rate_match: u ? u.lastVariableBorrowRate === rd.currentVariableBorrowRate : null,
    };
  });
}

/** True when interest drift from `p` until `untilTs` could lift utilization to optimal (upper bound; see the header). */
export function driftMayCross(p: Pick<UtilPoint, 'ts' | 'debt_raw' | 'vub_raw' | 'optimal_bps' | 'variable_borrow_rate_ray'>, untilTs: number): boolean {
  const dt = BigInt(Math.max(0, untilTs - p.ts));
  const growth = (p.debt_raw * p.variable_borrow_rate_ray * dt * 2n) / (SECONDS_PER_YEAR * RAY) + 1n;
  return !belowOptimal(p.debt_raw + growth, p.vub_raw, p.optimal_bps);
}

export type EndRuleResult =
  | {
    status: 'resolved'; onset: UtilPoint; end: UtilPoint; run_until_ts: number; run_last_point: UtilPoint | null; broken_runs: number; checked_points: number;
    /** Excursions above optimal shorter than the tolerance inside the qualifying run (0 under the strict rule). */
    ignored_excursions: number; longest_ignored_s: number; tolerance_s: number;
  }
  | { status: 'need_more'; onset: UtilPoint | null; candidate: UtilPoint | null; broken_runs: number }
  | { status: 'need_block_at_ts'; ts: number; onset: UtilPoint; candidate: UtilPoint };

/**
 * The EV-3 end rule over points sorted by block (event and confirmation reads). `frontier` is the last block the scan
 * covered (its ts bounds what "no change after the last point" can prove).
 *
 * `toleranceS` = 0 (default) is the spec's strict rule: any point at or above optimal inside the 24 h breaks the run.
 * With toleranceS > 0 (the labeled fallback, constants.ts EV3_END_FALLBACK_TOLERANCE_S) an excursion above optimal
 * breaks the run only when it lasts ≥ toleranceS, measured from its first point at or above optimal to the next point
 * below (state-changing blocks, so ± one inter-event interval).
 */
export function resolveEndRule(points: readonly UtilPoint[], o: { startBlock: number; frontier: { block: number; ts: number }; runS?: number; settledTs?: ReadonlySet<number>; toleranceS?: number }): EndRuleResult {
  const runS = o.runS ?? EV3_END_RUN_S;
  const tol = o.toleranceS ?? 0;
  const pts = points.filter((p) => p.block >= o.startBlock);
  const onsetIdx = pts.findIndex((p) => !p.below);
  if (onsetIdx < 0) return { status: 'need_more', onset: null, candidate: null, broken_runs: 0 };
  const onset = pts[onsetIdx]!;
  let broken = 0;
  let j = onsetIdx + 1;
  for (;;) {
    while (j < pts.length && !pts[j]!.below) j++;
    if (j >= pts.length) return { status: 'need_more', onset, candidate: null, broken_runs: broken };
    const cand = pts[j]!;
    const until = cand.ts + runS;
    let k = j + 1;
    let resumeAt = -1;
    let ignored = 0;
    let longestIgnored = 0;
    while (k < pts.length && pts[k]!.ts <= until) {
      if (pts[k]!.below) { k++; continue; }
      if (tol <= 0) { resumeAt = k + 1; break; }
      let e = k;
      while (e < pts.length && !pts[e]!.below) e++;
      const dur = (e < pts.length ? pts[e]!.ts : o.frontier.ts) - pts[k]!.ts;
      if (dur >= tol) { resumeAt = e; break; }
      if (e >= pts.length) return { status: 'need_more', onset, candidate: cand, broken_runs: broken };
      ignored++;
      longestIgnored = Math.max(longestIgnored, dur);
      k = e;
    }
    if (resumeAt >= 0) { broken++; j = resumeAt; continue; }
    const done = (last: UtilPoint | null): EndRuleResult => ({
      status: 'resolved', onset, end: cand, run_until_ts: until, run_last_point: last, broken_runs: broken, checked_points: k - j,
      ignored_excursions: ignored, longest_ignored_s: longestIgnored, tolerance_s: tol,
    });
    if (k < pts.length) {
      const next = pts[k]!;
      const last = pts[k - 1]!;
      // Strict rule: a confirmation read after `until` that is above optimal means the drift crossed between `last` and
      // it, maybe before `until`. Read the last block at or before `until` (drift only rises, so that read settles it).
      const settled = last.kind === 'run_end_check' || (o.settledTs?.has(until) ?? false);
      if (tol <= 0 && !next.below && next.kind !== 'event' && !settled) return { status: 'need_block_at_ts', ts: until, onset, candidate: cand };
      return done(last);
    }
    if (o.frontier.ts > until) return done(pts[k - 1] ?? null);
    return { status: 'need_more', onset, candidate: cand, broken_runs: broken };
  }
}

export interface Ev3ScanResult {
  /** Every point read (to the end + pad when resolved; to the scan cap when not). */
  points: UtilPoint[];
  /** The strict rule's outcome: resolved, or need_more when EV3_SCAN_MAX_BLOCKS passed without a qualifying run. */
  rule: EndRuleResult;
  scanned: { from: number; to: number; to_ts: number };
  pre_event_reads: number;
}

/**
 * Scans [from, …] in EV3_SCAN_CHUNK_BLOCKS chunks until the end rule resolves, then on to `padAfterEnd` blocks past the
 * end (the table window). Confirmation reads are added wherever the drift bound reaches optimal.
 */
export async function scanEv3(c: RpcClient, ref: UtilRef, o: { from: number; startBlock: number; padAfterEnd: number; maxBlocks?: number; log?: (m: string) => void }): Promise<Ev3ScanResult> {
  const byBlock = new Map<number, UtilPoint>();
  let scannedTo = o.from - 1;
  const extendTo = async (target: number) => {
    while (scannedTo < target) {
      const a = scannedTo + 1;
      const b = Math.min(target, a + EV3_SCAN_CHUNK_BLOCKS - 1);
      const rdu = await pullReserveUpdateBlocks(c, ref.pool, ref.asset, a, b);
      for (const p of await readUtilAt(c, ref, [...rdu.keys()], 'event', rdu)) byBlock.set(p.block, p);
      scannedTo = b;
      o.log?.(`e3 util: scanned to ${b} (${byBlock.size} points)`);
    }
  };
  const frontierTs = async () => (await blockTimes(c, [scannedTo])).get(scannedTo)!;
  let preReads = 0;
  const settledTs = new Set<number>();
  const confirmDrift = async (toTs: number) => {
    const pts = [...byBlock.values()].sort((a, b) => a.block - b.block);
    const need: number[] = [];
    for (let i = 0; i < pts.length; i++) {
      const p = pts[i]!;
      if (!p.below) continue;
      const nextBlock = i + 1 < pts.length ? pts[i + 1]!.block : scannedTo + 1;
      const nextTs = i + 1 < pts.length ? pts[i + 1]!.ts : toTs;
      const at = nextBlock - 1;
      if (at <= p.block || byBlock.has(at)) continue;
      if (driftMayCross(p, nextTs)) need.push(at);
    }
    if (need.length) {
      const kindOf = (b: number) => (b === scannedTo ? 'frontier' : 'pre_event');
      for (const p of await readUtilAt(c, ref, need.filter((b) => b !== scannedTo), 'pre_event')) byBlock.set(p.block, p);
      if (need.includes(scannedTo)) for (const p of await readUtilAt(c, ref, [scannedTo], kindOf(scannedTo))) byBlock.set(p.block, p);
      preReads += need.length;
    }
  };
  await extendTo(o.startBlock + 7 * EV3_SCAN_CHUNK_BLOCKS);
  for (;;) {
    const fts = await frontierTs();
    await confirmDrift(fts);
    const pts = [...byBlock.values()].sort((a, b) => a.block - b.block);
    const r = resolveEndRule(pts, { startBlock: o.startBlock, frontier: { block: scannedTo, ts: fts }, settledTs });
    if (r.status === 'resolved') {
      if (scannedTo < r.end.block + o.padAfterEnd) {
        await extendTo(r.end.block + o.padAfterEnd);
        continue; // re-check: the extension can only add points after the run, which cannot change it, but drift reads may land inside
      }
      return { points: pts.filter((p) => p.block <= r.end.block + o.padAfterEnd), rule: r, scanned: { from: o.from, to: scannedTo, to_ts: fts }, pre_event_reads: preReads };
    }
    if (r.status === 'need_block_at_ts') {
      const b = await blockAtOrBefore(c, r.ts, { block: r.candidate.block, ts: r.candidate.ts });
      // An event block already read there settles it as is; otherwise read the block.
      if (!byBlock.has(b.number)) for (const p of await readUtilAt(c, ref, [b.number], 'run_end_check')) byBlock.set(p.block, p);
      settledTs.add(r.ts);
      preReads++;
      continue;
    }
    if (scannedTo - o.startBlock >= (o.maxBlocks ?? EV3_SCAN_MAX_BLOCKS)) {
      o.log?.(`e3 util: strict end rule unresolved ${scannedTo - o.startBlock} blocks after start (cap)`);
      return { points: pts, rule: r, scanned: { from: o.from, to: scannedTo, to_ts: fts }, pre_event_reads: preReads };
    }
    await extendTo(Math.min(scannedTo + 7 * EV3_SCAN_CHUNK_BLOCKS, o.startBlock + (o.maxBlocks ?? EV3_SCAN_MAX_BLOCKS)));
  }
}

/** Per UTC day over points sorted by block: time at or above optimal, time-weighted utilization, max utilization, min VUB. */
export function dailyUtilization(points: readonly UtilPoint[], untilTs: number): Record<string, unknown>[] {
  const out = new Map<string, { day: string; seconds: number; above_s: number; util_s: number; max_utilization: number; min_vub_raw: bigint | null; points: number }>();
  for (let i = 0; i < points.length; i++) {
    const p = points[i]!;
    const endTs = i + 1 < points.length ? points[i + 1]!.ts : untilTs;
    let t = p.ts;
    while (t < endTs) {
      const dayStart = Math.floor(t / 86_400) * 86_400;
      const segEnd = Math.min(endTs, dayStart + 86_400);
      const day = new Date(dayStart * 1000).toISOString().slice(0, 10);
      const e = out.get(day) ?? { day, seconds: 0, above_s: 0, util_s: 0, max_utilization: 0, min_vub_raw: null, points: 0 };
      const dt = segEnd - t;
      e.seconds += dt;
      if (!p.below) e.above_s += dt;
      e.util_s += p.utilization * dt;
      e.max_utilization = Math.max(e.max_utilization, p.utilization);
      e.min_vub_raw = e.min_vub_raw === null || p.vub_raw < e.min_vub_raw ? p.vub_raw : e.min_vub_raw;
      if (t === p.ts) e.points++;
      out.set(day, e);
      t = segEnd;
    }
  }
  return [...out.values()].map((e) => ({
    day: e.day, seconds: e.seconds, above_optimal_s: e.above_s, above_optimal_share: e.seconds ? e.above_s / e.seconds : null,
    utilization_tw: e.seconds ? e.util_s / e.seconds : null, max_utilization: e.max_utilization, min_vub_raw: e.min_vub_raw, points: e.points,
  }));
}
