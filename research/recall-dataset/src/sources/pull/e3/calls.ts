// Multi-block call helpers for the E3 pull. The shared `callMany` (pull/common.ts) pins one block per batch; the E3
// series read the same few functions at thousands of blocks, so these helpers put many (call, block) pairs into one
// client.batch() (the pool chunks it per endpoint: mevblocker 100 per POST, 4 POSTs in flight; rpc.ts PUBLIC_ENDPOINTS).
// Every call carries its own block tag, so every value stays block-pinned and cacheable (rpc.ts cacheablePin).

import { decodeAbi, encodeCall, type AbiValue } from '../../abi.ts';
import { blockTag, getBlock, getBlockHeaders, type RpcClient, type RpcCall } from '../../rpc.ts';
import type { TypedCall, TypedResult } from '../common.ts';

export interface PinnedCall extends TypedCall { block: number }

/** Calls processed per client.batch() (a choice: bounds memory and gives progress points; not code-backed). */
export const E3_BATCH_CALLS = 4_000;

/** Encodes, batches (each call at its own block) and decodes; a revert or undecodable answer is { ok: false }. */
export async function callAt(c: RpcClient, calls: readonly PinnedCall[], o: { progress?: (done: number, total: number) => void } = {}): Promise<TypedResult[]> {
  const out: TypedResult[] = new Array(calls.length);
  for (let i = 0; i < calls.length; i += E3_BATCH_CALLS) {
    const part = calls.slice(i, i + E3_BATCH_CALLS);
    const rpc: RpcCall[] = part.map((x) => ({ method: 'eth_call', params: [{ to: x.to, data: encodeCall(x.sig, x.args ?? []) }, blockTag(x.block)] }));
    const res = await c.batch(rpc);
    res.forEach((r, k) => {
      const call = part[k]!;
      if (!r.ok) { out[i + k] = { ok: false, error: r.error }; return; }
      const hex = r.result;
      if (typeof hex !== 'string' || hex === '0x') { out[i + k] = { ok: false, error: new Error(`empty return from ${call.sig} at ${call.block}`) }; return; }
      try {
        out[i + k] = { ok: true, values: decodeAbi(call.returns, hex) };
      } catch (e) {
        out[i + k] = { ok: false, error: e as Error };
      }
    });
    o.progress?.(Math.min(calls.length, i + E3_BATCH_CALLS), calls.length);
  }
  return out;
}

/** Throws with the call's description when it failed. */
export function mustAt(r: TypedResult, what: string): AbiValue[] {
  if (!r.ok) throw new Error(`e3 pull: ${what} failed: ${r.error.message}`);
  return r.values;
}

/** Block timestamps for many blocks (eth_getBlockByNumber, batched in E3_BATCH_CALLS chunks). Throws on a missing block. */
export async function blockTimes(c: RpcClient, blocks: readonly number[]): Promise<Map<number, number>> {
  const uniq = [...new Set(blocks)];
  const out = new Map<number, number>();
  for (let i = 0; i < uniq.length; i += E3_BATCH_CALLS) {
    const h = await getBlockHeaders(c, uniq.slice(i, i + E3_BATCH_CALLS));
    for (const [n, hdr] of h) {
      if (!hdr) throw new Error(`e3 pull: block ${n} not found`);
      out.set(n, hdr.timestamp);
    }
  }
  return out;
}

/** Post-merge slot time (EIP-3675 / consensus spec SECONDS_PER_SLOT = 12). Used only to bracket a binary search. */
export const SLOT_SECONDS = 12;

/**
 * The last block with timestamp ≤ ts (the state in force at ts), by binary search inside a bracket estimated from an
 * anchor block at SLOT_SECONDS per block. The bracket is checked on chain and widened until it holds, so the slot
 * estimate never decides the answer.
 */
export async function blockAtOrBefore(c: RpcClient, ts: number, anchor: { block: number; ts: number }): Promise<{ number: number; timestamp: number }> {
  const tsOf = async (n: number) => (await getBlock(c, n)).timestamp;
  const est = anchor.block + Math.floor((ts - anchor.ts) / SLOT_SECONDS);
  let pad = 64 + Math.ceil(Math.abs(ts - anchor.ts) / SLOT_SECONDS / 50);
  let lo = Math.max(1, est - pad);
  let hi = est + pad;
  for (let guard = 0; ; guard++) {
    if (guard > 40) throw new Error(`e3 pull: could not bracket ts ${ts}`);
    const [tl, th] = await Promise.all([tsOf(lo), tsOf(hi)]);
    if (tl <= ts && th > ts) break;
    pad *= 2;
    if (tl > ts) lo = Math.max(1, est - pad);
    if (th <= ts) hi = est + pad;
  }
  // invariant: ts(lo) <= ts < ts(hi)
  let tlo = await tsOf(lo);
  while (hi - lo > 1) {
    const mid = Math.floor((lo + hi) / 2);
    const t = await tsOf(mid);
    if (t <= ts) { lo = mid; tlo = t; } else hi = mid;
  }
  return { number: lo, timestamp: tlo };
}

/** First block at which `address` has code (binary search on eth_getCode over [lo, hi]); throws when it has none at hi. */
export async function deployBlock(c: RpcClient, address: string, lo: number, hi: number): Promise<number> {
  const has = async (b: number) => {
    const code = (await c.request('eth_getCode', [address, blockTag(b)])) as string;
    return typeof code === 'string' && code.length > 2;
  };
  if (!(await has(hi))) throw new Error(`e3 pull: ${address} has no code at ${hi}`);
  if (await has(lo)) return lo;
  while (hi - lo > 1) {
    const mid = Math.floor((lo + hi) / 2);
    if (await has(mid)) hi = mid; else lo = mid;
  }
  return hi;
}

/** Runs `fn` over items with at most `limit` in flight; results in input order. */
export async function mapLimit<T, R>(items: readonly T[], limit: number, fn: (x: T, i: number) => Promise<R>): Promise<R[]> {
  const out: R[] = new Array(items.length);
  let next = 0;
  const worker = async () => {
    for (;;) {
      const i = next++;
      if (i >= items.length) return;
      out[i] = await fn(items[i]!, i);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return out;
}

/** Ray (1e27) or wad-scaled integer → float, exact to ~1e-15 relative. */
export function scaled(raw: bigint, decimals: number): number {
  const base = 10n ** BigInt(decimals);
  const neg = raw < 0n;
  const a = neg ? -raw : raw;
  const v = Number(a / base) + Number(a % base) / Number(base);
  return neg ? -v : v;
}

/** Deterministic PRNG (mulberry32) for reproducible samples. */
export function rng(seed: number): () => number {
  let s = seed >>> 0;
  return () => {
    s = (s + 0x6d2b79f5) >>> 0;
    let t = s;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
