// Cross-check of pulled values against a second endpoint (task rule: a random sample of ≥ 20 values). Each sample names
// the eth_call that produced a stored value; the cache records which host served it; the call is re-sent, uncached, to
// a different endpoint and the decoded answer is compared exactly with the stored value.

import { decodeAbi, encodeCall, type AbiValue } from '../../abi.ts';
import { blockTag, createRpcCache, defaultRpcCacheDir, type RpcCache, type RpcClient, type RpcCall } from '../../rpc.ts';
import type { PinnedCall } from './calls.ts';

export interface CrossSample {
  table: string; column: string; key: string;
  call: PinnedCall;
  /** Index into the decoded return tuple, then an optional index into a nested tuple. */
  pick: readonly number[];
  stored: bigint;
}

export interface CrossResult {
  table: string; column: string; key: string; block: number; to: string; sig: string;
  stored: bigint; served_by: string | null; checked_on: string; checked: bigint | null; match: boolean; error: string | null;
}

const toRpc = (x: PinnedCall): RpcCall => ({ method: 'eth_call', params: [{ to: x.to, data: encodeCall(x.sig, x.args ?? []) }, blockTag(x.block)] });

function pickValue(values: AbiValue[], pick: readonly number[]): bigint {
  let v: AbiValue = values;
  for (const i of pick) v = (v as AbiValue[])[i]!;
  if (typeof v !== 'bigint') throw new Error('cross-check: picked value is not an integer');
  return v;
}

/** Re-reads each sample on an endpoint other than the one that served it (uncached single-endpoint clients). */
export async function crossCheck(c: RpcClient, samples: readonly CrossSample[], o: { cache?: RpcCache | null; prefer?: readonly string[] } = {}): Promise<CrossResult[]> {
  const cache = o.cache === undefined ? createRpcCache(defaultRpcCacheDir()) : o.cache;
  const eps = c.endpoints();
  const byHost = new Map(eps.map((e) => [e.hosts[0]!, e]));
  const prefer = o.prefer ?? ['mainnet.gateway.tenderly.co', 'rpc.mevblocker.io', 'eth.drpc.org'];
  const out: CrossResult[] = [];
  for (const s of samples) {
    const call = toRpc(s.call);
    const servedBy = cache?.get(call)?.host ?? null;
    const host = prefer.find((h) => h !== servedBy && byHost.has(h)) ?? [...byHost.keys()].find((h) => h !== servedBy);
    if (!host) throw new Error('cross-check: no second endpoint');
    let checked: bigint | null = null;
    let error: string | null = null;
    try {
      const [r] = await byHost.get(host)!.batch([call]);
      if (!r!.ok) throw r!.error;
      checked = pickValue(decodeAbi(s.call.returns, r!.result as string), s.pick);
    } catch (e) {
      error = (e as Error).message.slice(0, 160);
    }
    out.push({
      table: s.table, column: s.column, key: s.key, block: s.call.block, to: s.call.to.toLowerCase(), sig: s.call.sig,
      stored: s.stored, served_by: servedBy, checked_on: host, checked, match: checked !== null && checked === s.stored, error,
    });
  }
  return out;
}
