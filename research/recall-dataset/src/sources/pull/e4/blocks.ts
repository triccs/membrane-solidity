// E4 block grids and timestamp → block resolution, on chain.
//
// findBlockAtOrBefore: the last block with timestamp ≤ ts. It uses the post-merge slot rule (consensus specs: SECONDS_PER_SLOT
// = 12; a block's timestamp is its slot's start, and slots can be missed, so ts(b + k) ≥ ts(b) + 12·k for any k ≥ 0). From a
// slot-time estimate it needs one step down, then steps up of ⌊(target − ts)/12⌋ blocks and, when a step overshoots, a
// binary search inside it: typically 2–5 header reads, each cached (rpc.ts cache) once final.

import { getBlockHeaders, type BlockHeaderFull, type RpcClient } from '../../rpc.ts';
import { SLOT_SECONDS } from '../../util.ts';
import { E4_CALM, E4_CURVE_STEP, E4_GRID, E4_T0, E4_VAULT_WINDOW } from './config.ts';

/** Paris (the merge) activation block on Ethereum mainnet; the 12 s slot rule holds from here. */
export const MERGE_BLOCK = 15_537_394;

export interface BlockTs { block: number; ts: number }

export type HeaderReader = (blocks: readonly number[]) => Promise<Map<number, number>>;

/** Block timestamps through getBlockHeaders (throws on a missing block). */
export function headerReader(c: RpcClient): HeaderReader {
  return async (blocks) => {
    const h = await getBlockHeaders(c, blocks);
    const out = new Map<number, number>();
    for (const [b, x] of h) {
      if (!x) throw new Error(`pull e4: block ${b} not found`);
      out.set(b, x.timestamp);
    }
    return out;
  };
}

/** The last block with timestamp ≤ `target`, searched from `anchor` (any post-merge block with its timestamp). */
export async function findBlockAtOrBefore(read: HeaderReader, target: number, anchor: BlockTs): Promise<BlockTs & { reads: number }> {
  if (anchor.block < MERGE_BLOCK) throw new Error(`findBlockAtOrBefore: anchor ${anchor.block} precedes the merge`);
  const memo = new Map<number, number>([[anchor.block, anchor.ts]]);
  let reads = 0;
  const tsOf = async (b: number): Promise<number> => {
    const hit = memo.get(b);
    if (hit !== undefined) return hit;
    reads++;
    const t = (await read([b])).get(b)!;
    memo.set(b, t);
    return t;
  };
  let b = anchor.block + Math.floor((target - anchor.ts) / SLOT_SECONDS);
  if (b < MERGE_BLOCK) throw new Error(`findBlockAtOrBefore: ts ${target} precedes the merge`);
  let t = await tsOf(b);
  if (t > target) {
    b -= Math.ceil((t - target) / SLOT_SECONDS); // ts(b − k) ≤ t − 12k ≤ target
    t = await tsOf(b);
    if (t > target) throw new Error(`findBlockAtOrBefore: slot rule violated at block ${b}`);
  }
  for (;;) {
    const step = Math.floor((target - t) / SLOT_SECONDS);
    if (step === 0) return { block: b, ts: t, reads }; // ts(b + 1) ≥ t + 12 > target
    const t2 = await tsOf(b + step);
    if (t2 <= target) { b += step; t = t2; continue; }
    let lo = b;
    let hi = b + step; // ts(lo) ≤ target < ts(hi)
    while (hi - lo > 1) {
      const mid = (lo + hi) >> 1;
      if ((await tsOf(mid)) <= target) lo = mid; else hi = mid;
    }
    return { block: lo, ts: await tsOf(lo), reads };
  }
}

/** Resolves many targets with bounded concurrency (a choice: 8 searches in flight). Returns target → block. */
export async function resolveTimestamps(read: HeaderReader, targets: readonly number[], anchor: BlockTs, concurrency = 8): Promise<Map<number, BlockTs>> {
  const out = new Map<number, BlockTs>();
  const queue = [...new Set(targets)];
  const worker = async () => {
    for (let t = queue.shift(); t !== undefined; t = queue.shift()) {
      const r = await findBlockAtOrBefore(read, t, anchor);
      out.set(t, { block: r.block, ts: r.ts });
    }
  };
  await Promise.all(Array.from({ length: Math.max(1, concurrency) }, worker));
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Grids
// ---------------------------------------------------------------------------------------------------------------

export type Cadence = 'block' | 'step5' | 'hourly';

export interface GridPoint { block: number; cadence: Cadence; /** hourly points: the target ts (t0.ts + h·3,600) and h. */ target_ts: number | null; hour: number | null }

/** Per-block and every-5th-block parts of the market_state grid (block offsets from t0; no chain reads). */
export function offsetGrid(t0: number = E4_T0): GridPoint[] {
  const out: GridPoint[] = [];
  for (let d = E4_GRID.perBlockFrom; d <= E4_GRID.perBlockTo; d++) out.push({ block: t0 + d, cadence: 'block', target_ts: null, hour: null });
  const first = Math.ceil((E4_GRID.perBlockTo + 1) / E4_GRID.step) * E4_GRID.step;
  for (let d = first; d <= E4_GRID.stepTo; d += E4_GRID.step) out.push({ block: t0 + d, cadence: 'step5', target_ts: null, hour: null });
  return out;
}

/** Hourly targets after the step band: t0.ts + h·3,600 for h = 25 … 168 (to t0 + 7 days). */
export function hourlyTargets(t0Ts: number): { hour: number; ts: number }[] {
  const out: { hour: number; ts: number }[] = [];
  for (let s = E4_GRID.hourlyFromS; s <= E4_GRID.hourlyToS; s += E4_GRID.hourS) out.push({ hour: s / 3_600, ts: t0Ts + s });
  return out;
}

/** The full market_state grid: offset grid ∪ resolved hourly blocks, sorted, unique by block. */
export function marketGrid(t0: number, hourly: readonly { hour: number; ts: number; block: number }[]): GridPoint[] {
  const pts = offsetGrid(t0);
  const seen = new Set(pts.map((p) => p.block));
  const maxOffset = t0 + E4_GRID.stepTo;
  for (const h of hourly) {
    if (h.block <= maxOffset) throw new Error(`pull e4: hourly block ${h.block} (h ${h.hour}) falls inside the step band (≤ ${maxOffset})`);
    if (seen.has(h.block)) continue;
    seen.add(h.block);
    pts.push({ block: h.block, cadence: 'hourly', target_ts: h.ts, hour: h.hour });
  }
  return pts.sort((a, b) => a.block - b.block);
}

/** Calm-history targets: UTC midnights of t0's day and the `days` days before; t0.ts − h·3,600 for h = 1 … `hours`. */
export function calmTargets(t0Ts: number): { kind: 'daily' | 'hourly'; label: string; ts: number }[] {
  const day0 = Math.floor(t0Ts / 86_400) * 86_400;
  const out: { kind: 'daily' | 'hourly'; label: string; ts: number }[] = [];
  for (let d = E4_CALM.days; d >= 0; d--) {
    const ts = day0 - d * 86_400;
    out.push({ kind: 'daily', label: new Date(ts * 1000).toISOString().slice(0, 10), ts });
  }
  for (let h = E4_CALM.hours; h >= 1; h--) out.push({ kind: 'hourly', label: `t0-${h}h`, ts: t0Ts - h * 3_600 });
  return out;
}

/** Curve grid: every E4_CURVE_STEP-th block in [t0 − 300, t0 + 7,200] plus every hourly grid block. */
export function curveGrid(t0: number, grid: readonly GridPoint[]): number[] {
  const out = new Set<number>();
  for (let d = E4_GRID.perBlockFrom; d <= E4_GRID.stepTo; d += E4_CURVE_STEP) out.add(t0 + d);
  for (const p of grid) if (p.cadence === 'hourly') out.add(p.block);
  return [...out].sort((a, b) => a - b);
}

/** Vault-series blocks: the grid points in [t0 + E4_VAULT_WINDOW.from, t0 + E4_VAULT_WINDOW.to]. */
export function vaultWindowBlocks(t0: number, grid: readonly GridPoint[]): number[] {
  return grid.filter((p) => p.block >= t0 + E4_VAULT_WINDOW.from && p.block <= t0 + E4_VAULT_WINDOW.to).map((p) => p.block);
}

/** Headers (hash, parentHash, ts) for many blocks, in batches. */
export async function headersOf(c: RpcClient, blocks: readonly number[]): Promise<Map<number, BlockHeaderFull>> {
  const h = await getBlockHeaders(c, blocks);
  const out = new Map<number, BlockHeaderFull>();
  for (const [b, x] of h) {
    if (!x) throw new Error(`pull e4: block ${b} not found`);
    out.set(b, x);
  }
  return out;
}
