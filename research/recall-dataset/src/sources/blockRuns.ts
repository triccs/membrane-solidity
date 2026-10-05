// Run-length form of a per-block chain series (pure; no RPC): price() at every block stored as runs of equal values, block
// timestamps stored as anchors on the 12 s slot clock. Written by src/sources/pull/e1/morphoBlockPrices.ts (the reader)
// and read by src/replay/e1morpho.ts E1M_BLOCK_READS (the build), which re-expands the runs and checks their sha256.

import { createHash } from 'node:crypto';

/** One run of equal prices: price_raw holds from `block` up to the next run's block − 1 (or the range end). */
export interface PriceRun { block: number; price_raw: string }
/** Block timestamp anchors: ts(b) = anchor.ts + SLOT_S · (b − anchor.block) up to the next anchor (a missed slot starts one). */
export interface TsAnchor { block: number; ts: number }

/** Post-merge Ethereum slot time (s): consecutive blocks are SLOT_S apart unless a slot is missed (then an anchor). */
export const SLOT_S = 12;

/** The run-length form of a per-block series. `prices[i]` is price() at block `from + i`. */
export function priceRuns(from: number, prices: readonly bigint[]): PriceRun[] {
  const runs: PriceRun[] = [];
  prices.forEach((p, i) => {
    if (i === 0 || p !== prices[i - 1]) runs.push({ block: from + i, price_raw: p.toString() });
  });
  return runs;
}

/** Expand runs back to one price per block of [from, to]. Throws when the runs do not start at `from`. */
export function expandRuns(runs: readonly PriceRun[], from: number, to: number): bigint[] {
  if (runs.length === 0 || runs[0]!.block !== from) throw new Error(`blockRuns: runs must start at block ${from}`);
  for (let i = 1; i < runs.length; i++) {
    if (!(runs[i]!.block > runs[i - 1]!.block)) throw new Error(`blockRuns: runs out of block order at ${runs[i]!.block}`);
    if (runs[i]!.price_raw === runs[i - 1]!.price_raw) throw new Error(`blockRuns: two runs with one price at ${runs[i]!.block}`);
  }
  if (runs[runs.length - 1]!.block > to) throw new Error(`blockRuns: a run starts after the range end ${to}`);
  const out: bigint[] = [];
  let k = 0;
  for (let b = from; b <= to; b++) {
    while (k + 1 < runs.length && runs[k + 1]!.block <= b) k++;
    out.push(BigInt(runs[k]!.price_raw));
  }
  return out;
}

/** sha256 over `block,price_raw\n` for every block of the series: the digest E1M_BLOCK_READS records. */
export function seriesSha256(from: number, prices: readonly bigint[]): string {
  const h = createHash('sha256');
  prices.forEach((p, i) => h.update(`${from + i},${p.toString()}\n`));
  return h.digest('hex');
}

/** Anchors of a per-block timestamp series (`ts[i]` is block `from + i`): the first block and every block after a gap ≠ SLOT_S. */
export function tsAnchors(from: number, ts: readonly number[]): TsAnchor[] {
  const out: TsAnchor[] = [];
  ts.forEach((t, i) => {
    if (i === 0 || t - ts[i - 1]! !== SLOT_S) out.push({ block: from + i, ts: t });
  });
  return out;
}

/** Timestamp of block `b` from anchors (b must be ≥ the first anchor). */
export function tsFromAnchors(anchors: readonly TsAnchor[], b: number): number {
  let a: TsAnchor | null = null;
  for (const x of anchors) if (x.block <= b) a = x;
  if (a === null) throw new Error(`blockRuns: block ${b} is before the first timestamp anchor`);
  return a.ts + SLOT_S * (b - a.block);
}
