// E1 block clock: the window's headers (every block, read on chain), the census window resolved by timestamp, and the
// depth grid (spec §5 E1; task: 1-minute blocks for the first 3 h, then 10-minute blocks). The block "in force" at a
// clock tick is the last block with ts ≤ tick (the census's minute-start-in-force rule, spec §7.2).

import { findBlockByTimestamp, getBlockHeaders, type BlockHeaderFull, type RpcClient } from '../../rpc.ts';
import { DEPTH_GRID } from './config.ts';

/** Headers per getBlockHeaders call (a choice: bounds one batch; the client splits it per endpoint). */
export const HEADER_CHUNK = 1_000;

export async function pullHeaders(c: RpcClient, blocks: readonly number[], onProgress?: (done: number, total: number) => void): Promise<Map<number, BlockHeaderFull>> {
  const uniq = [...new Set(blocks)].sort((a, b) => a - b);
  const out = new Map<number, BlockHeaderFull>();
  for (let i = 0; i < uniq.length; i += HEADER_CHUNK) {
    const part = uniq.slice(i, i + HEADER_CHUNK);
    const got = await getBlockHeaders(c, part);
    for (const b of part) {
      const h = got.get(b);
      if (!h) throw new Error(`pull e1: block ${b} not found`);
      out.set(b, h);
    }
    onProgress?.(Math.min(uniq.length, i + HEADER_CHUNK), uniq.length);
  }
  return out;
}

export function range(from: number, to: number): number[] {
  const out: number[] = [];
  for (let b = from; b <= to; b++) out.push(b);
  return out;
}

/** Search bounds for timestamp lookups around E1 (a choice: ± 20,000 blocks ≈ ± 2.8 days at 12 s; checked by findBlockByTimestamp). */
export const TS_SEARCH_BOUNDS = { lo: 23_529_570, hi: 23_572_570 } as const;

/** First block with ts ≥ start and last block with ts ≤ end. */
export async function resolveTsWindow(c: RpcClient, ts: { start: number; end: number }): Promise<{ fromBlock: number; toBlock: number; fromTs: number; toTs: number }> {
  const before = await findBlockByTimestamp(c, ts.start - 1, TS_SEARCH_BOUNDS);
  const last = await findBlockByTimestamp(c, ts.end, TS_SEARCH_BOUNDS);
  if (before.number <= TS_SEARCH_BOUNDS.lo || last.number >= TS_SEARCH_BOUNDS.hi) throw new Error('pull e1: timestamp window outside the search bounds');
  const first = (await getBlockHeaders(c, [before.number + 1])).get(before.number + 1);
  if (!first || first.timestamp < ts.start) throw new Error(`pull e1: block ${before.number + 1} does not start the window at ${ts.start}`);
  return { fromBlock: before.number + 1, toBlock: last.number, fromTs: first.timestamp, toTs: last.timestamp };
}

/** The last block with ts ≤ t among `sorted` (ascending), or null when every block is later. */
export function blockAtOrBefore(sorted: readonly { block: number; ts: number }[], t: number): { block: number; ts: number } | null {
  let lo = 0;
  let hi = sorted.length - 1;
  if (hi < 0 || sorted[0]!.ts > t) return null;
  while (lo < hi) {
    const mid = Math.ceil((lo + hi) / 2);
    if (sorted[mid]!.ts <= t) lo = mid; else hi = mid - 1;
  }
  return sorted[lo]!;
}

export type GridKind = 'start' | '1m' | '10m' | 'end';
export interface GridPoint { block: number; ts: number; kind: GridKind; tick_ts: number | null }

/**
 * Depth grid over [window.from, window.to]: the first block, then the block in force at each minute tick
 * (nominalStart + 60 k, k = 1 … 180), then at each 10-minute tick to the window end, then the last block. Ticks that resolve
 * to a block already in the grid are dropped (the first kind wins).
 */
export function depthGrid(headers: ReadonlyMap<number, { timestamp: number }>, window: { fromBlock: number; toBlock: number }, nominalStart: number): GridPoint[] {
  const sorted = [...headers.entries()].filter(([b]) => b >= window.fromBlock && b <= window.toBlock)
    .map(([block, h]) => ({ block, ts: h.timestamp })).sort((a, b) => a.block - b.block);
  if (sorted.length === 0) throw new Error('pull e1: no headers in the window');
  const first = sorted[0]!;
  const last = sorted[sorted.length - 1]!;
  const out: GridPoint[] = [{ block: first.block, ts: first.ts, kind: 'start', tick_ts: null }];
  const seen = new Set([first.block]);
  const push = (t: number, kind: GridKind) => {
    const b = blockAtOrBefore(sorted, t);
    if (!b || seen.has(b.block)) return;
    seen.add(b.block);
    out.push({ block: b.block, ts: b.ts, kind, tick_ts: t });
  };
  for (let t = nominalStart + DEPTH_GRID.minuteStepS; t <= nominalStart + DEPTH_GRID.minuteSpanS && t <= last.ts; t += DEPTH_GRID.minuteStepS) push(t, '1m');
  for (let t = nominalStart + DEPTH_GRID.minuteSpanS + DEPTH_GRID.coarseStepS; t <= last.ts; t += DEPTH_GRID.coarseStepS) push(t, '10m');
  if (!seen.has(last.block)) out.push({ block: last.block, ts: last.ts, kind: 'end', tick_ts: null });
  return out.sort((a, b) => a.block - b.block);
}
