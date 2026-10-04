// Second-endpoint cross-check (task: "cross-check a random sample of at least 20 pulled values against a second endpoint").
// Each candidate is an eth_call that produced a written value. The sample is drawn with a seeded PRNG (re-runs pick the
// same values), stratified by kind. The primary host is the host that served the cached answer (rpc.ts cache entries record
// it); the second read goes, uncached, to a different endpoint. Both the full return data and the written value are compared.
// getLogs checks re-read a filter on two endpoints and compare counts and a content hash.

import { createHash } from 'node:crypto';
import { decodeAbi, encodeCall, type AbiValue } from '../../abi.ts';
import type { ChainRow } from '../../chainStore.ts';
import { blockTag, canonicalJson, createPublicPool, getLogs, type LogFilter, type RpcCache, type RpcClient } from '../../rpc.ts';

export interface CrossCandidate {
  kind: string; table: string; block: number; to: string; sig: string; args: readonly AbiValue[]; returns: readonly string[];
  field: string; valueIndex: number; written: bigint | string | boolean;
}

/** Attempts per endpoint (a choice): public endpoints fail transiently under load (429, -32603); 2 s, 4 s backoff. */
export const CROSSCHECK_ATTEMPTS = 3;
export const CROSSCHECK_BACKOFF_MS = 2_000;

const defaultSleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

async function withRetry<T>(fn: () => Promise<T>, sleep: (ms: number) => Promise<void>, attempts = CROSSCHECK_ATTEMPTS): Promise<T> {
  for (let i = 0; ; i++) {
    try {
      return await fn();
    } catch (e) {
      if (i + 1 >= attempts) throw e;
      await sleep(CROSSCHECK_BACKOFF_MS * 2 ** i);
    }
  }
}

/**
 * getLogs re-reads (a choice, measured 2026-10-04): mevblocker answers a 14k-block LiquidationCall filter only some of the
 * time ("service temporarily unavailable"), so a log check gets more attempts, then falls back to LOG_CHUNK-block pieces.
 */
export const LOG_ATTEMPTS = 5;
export const LOG_CHUNK = 2_500;

async function logsWithFallback(ep: RpcClient, filter: LogFilter, sleep: (ms: number) => Promise<void>) {
  try {
    return await withRetry(() => getLogs(ep, filter), sleep, LOG_ATTEMPTS);
  } catch {
    const out = [];
    for (let a = filter.fromBlock; a <= filter.toBlock; a += LOG_CHUNK) {
      const f = { ...filter, fromBlock: a, toBlock: Math.min(filter.toBlock, a + LOG_CHUNK - 1) };
      out.push(...(await withRetry(() => getLogs(ep, f), sleep, LOG_ATTEMPTS)));
    }
    return out;
  }
}

/** mulberry32: a 32-bit seeded PRNG. */
export function prng(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** Round-robin over kinds (sorted), a seeded pick within each kind, until `n` or exhaustion. */
export function sampleCandidates(cands: readonly CrossCandidate[], n: number, seed: number): CrossCandidate[] {
  const rnd = prng(seed);
  const byKind = new Map<string, CrossCandidate[]>();
  for (const c of cands) byKind.set(c.kind, [...(byKind.get(c.kind) ?? []), c]);
  const kinds = [...byKind.keys()].sort();
  const out: CrossCandidate[] = [];
  while (out.length < n && kinds.some((k) => byKind.get(k)!.length > 0)) {
    for (const k of kinds) {
      const pool = byKind.get(k)!;
      if (!pool.length || out.length >= n) continue;
      out.push(pool.splice(Math.floor(rnd() * pool.length), 1)[0]!);
    }
  }
  return out;
}

export const CROSSCHECK_COLUMNS = [
  'check_id', 'kind', 'table', 'block', 'target', 'sig', 'field', 'written', 'second_value', 'primary_host', 'second_host',
  'return_data_equal', 'value_equal', 'match',
] as const;

const toStr = (v: unknown): string => (typeof v === 'bigint' ? v.toString() : typeof v === 'string' ? v.toLowerCase() : JSON.stringify(v));

/** The client's own endpoints, plus the public pool's when the client has fewer than two hosts (a keyed endpoint). */
export function secondEndpoints(client: RpcClient): RpcClient[] {
  const eps: RpcClient[] = [...client.endpoints()];
  if (new Set(eps.map((e) => e.hosts[0])).size < 2) for (const e of createPublicPool().endpoints()) if (!eps.some((x) => x.hosts[0] === e.hosts[0])) eps.push(e);
  return eps;
}

export async function crossCheck(client: RpcClient, cands: readonly CrossCandidate[], o: { n: number; seed: number; cache: RpcCache | null; sleep?: (ms: number) => Promise<void>; endpoints?: RpcClient[] }): Promise<ChainRow[]> {
  const sleep = o.sleep ?? defaultSleep;
  const sample = sampleCandidates(cands, o.n, o.seed);
  const eps = o.endpoints ?? secondEndpoints(client);
  const rows: ChainRow[] = [];
  let i = 0;
  for (const s of sample) {
    const call = { method: 'eth_call', params: [{ to: s.to, data: encodeCall(s.sig, s.args) }, blockTag(s.block)] };
    const hit = o.cache?.get(call) ?? null;
    const primaryHost = hit?.host ?? null;
    const primaryData = hit ? String(hit.result) : null;
    let secondHost: string | null = null;
    let secondData: string | null = null;
    for (const ep of eps) {
      if (ep.hosts[0] === primaryHost) continue;
      try {
        secondData = (await withRetry(() => ep.request('eth_call', call.params), sleep)) as string;
        secondHost = ep.hosts[0]!;
        break;
      } catch { /* try the next endpoint */ }
    }
    let second: unknown = null;
    if (secondData !== null) second = decodeAbi(s.returns, secondData)[s.valueIndex];
    const valueEqual = second !== null && toStr(second) === toStr(s.written);
    const dataEqual = primaryData === null || secondData === null ? null : primaryData.toLowerCase() === secondData.toLowerCase();
    rows.push({
      check_id: ++i, kind: s.kind, table: s.table, block: s.block, target: s.to.toLowerCase(), sig: s.sig, field: s.field, written: toStr(s.written),
      second_value: second === null ? null : toStr(second), primary_host: primaryHost, second_host: secondHost, return_data_equal: dataEqual,
      value_equal: valueEqual, match: valueEqual && dataEqual !== false,
    });
  }
  return rows;
}

/** The same getLogs filter on two endpoints (endpoints that serve logs): counts and sha256 of the canonical log lists. */
export async function crossCheckLogs(client: RpcClient, filter: LogFilter, label: string, checkId: number, o: { sleep?: (ms: number) => Promise<void>; endpoints?: RpcClient[] } = {}): Promise<ChainRow> {
  const sleep = o.sleep ?? defaultSleep;
  const eps = o.endpoints ?? secondEndpoints(client);
  const got: { host: string; n: number; sha: string }[] = [];
  for (const ep of eps) {
    const host = ep.hosts[0]!;
    if (got.length === 2 || got.some((g) => g.host === host)) continue;
    try {
      const logs = await logsWithFallback(ep, filter, sleep);
      const canon = logs.map((l) => canonicalJson({ a: l.address, t: l.topics, d: l.data, b: l.blockNumber, x: l.transactionHash, i: l.logIndex, ti: l.transactionIndex }));
      got.push({ host, n: logs.length, sha: createHash('sha256').update(canon.join('\n')).digest('hex') });
    } catch { /* this endpoint does not serve the range: try the next */ }
  }
  const [a, b] = got;
  return {
    check_id: checkId, kind: 'logs', table: label, block: filter.toBlock, target: Array.isArray(filter.address) ? `${filter.address.length} addresses` : (filter.address ?? '').toLowerCase(),
    sig: `eth_getLogs [${filter.fromBlock}, ${filter.toBlock}]`, field: 'count+sha256', written: a ? `${a.n}:${a.sha}` : '',
    second_value: b ? `${b.n}:${b.sha}` : null, primary_host: a?.host ?? null, second_host: b?.host ?? null,
    return_data_equal: a && b ? a.sha === b.sha : null, value_equal: !!(a && b && a.n === b.n), match: !!(a && b && a.sha === b.sha && a.n === b.n),
  };
}
