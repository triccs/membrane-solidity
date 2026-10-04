// Typed eth_call batching across many blocks: one RpcClient.batch per chunk, so the client's per-endpoint batching,
// concurrency, failover and response cache (src/sources/rpc.ts) apply to the whole series. Every call is pinned to its
// own block (spec §8.1: every pulled value is block-pinned).

import { decodeAbi, encodeCall } from '../../abi.ts';
import { blockTag, type RpcClient } from '../../rpc.ts';
import type { TypedCall, TypedResult } from '../common.ts';

export interface BlockCall extends TypedCall { block: number }

/** Calls per client.batch() (a choice: bounds memory and lets the caller log progress; the client chunks further). */
export const CALL_CHUNK = 2_000;

export async function callAt(c: RpcClient, calls: readonly BlockCall[], onProgress?: (done: number, total: number) => void): Promise<TypedResult[]> {
  const out: TypedResult[] = [];
  for (let i = 0; i < calls.length; i += CALL_CHUNK) {
    const chunk = calls.slice(i, i + CALL_CHUNK);
    const res = await c.batch(chunk.map((x) => ({ method: 'eth_call', params: [{ to: x.to, data: encodeCall(x.sig, x.args ?? []) }, blockTag(x.block)] })));
    res.forEach((r, k) => {
      const call = chunk[k]!;
      if (!r.ok) { out.push({ ok: false, error: r.error }); return; }
      const hex = r.result as string;
      if (typeof hex !== 'string' || hex === '0x') { out.push({ ok: false, error: new Error(`empty return from ${call.sig} at ${call.block}`) }); return; }
      try {
        out.push({ ok: true, values: decodeAbi(call.returns, hex) });
      } catch (e) {
        out.push({ ok: false, error: e as Error });
      }
    });
    onProgress?.(Math.min(calls.length, i + CALL_CHUNK), calls.length);
  }
  return out;
}

/** The first return value as bigint, or throw with context. */
export function big(r: TypedResult | undefined, what: string): bigint {
  if (!r || !r.ok) throw new Error(`pull e4: ${what} failed: ${r && !r.ok ? r.error.message.slice(0, 160) : 'missing'}`);
  return r.values[0] as bigint;
}

/** The first return value as bigint, or null when the call failed. */
export function bigOrNull(r: TypedResult | undefined): bigint | null {
  return r && r.ok ? (r.values[0] as bigint) : null;
}

/** Groups calls per block: `build(block)` returns the calls for one block; results come back per block in the same order. */
export async function callPerBlock<T>(c: RpcClient, blocks: readonly number[], build: (block: number) => TypedCall[], decode: (block: number, res: TypedResult[]) => T,
  onProgress?: (done: number, total: number) => void): Promise<T[]> {
  const per = blocks.map((b) => build(b));
  const flat: BlockCall[] = [];
  per.forEach((cs, i) => { for (const x of cs) flat.push({ ...x, block: blocks[i]! }); });
  const res = await callAt(c, flat, onProgress);
  const out: T[] = [];
  let p = 0;
  per.forEach((cs, i) => {
    out.push(decode(blocks[i]!, res.slice(p, p + cs.length)));
    p += cs.length;
  });
  return out;
}
