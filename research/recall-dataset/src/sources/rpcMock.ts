// An in-process JSON-RPC endpoint for tests: a FetchLike that answers eth_call / eth_getLogs / eth_getBlockByNumber /
// eth_blockNumber from handler functions, records every request, and can inject HTTP failures. No network.

import type { FetchLike } from './rpc.ts';

export interface MockLog {
  address: string; topics: string[]; data: string; blockNumber: number; logIndex: number;
  transactionHash?: string; transactionIndex?: number;
}

export interface MockChain {
  /** Return 0x-hex, or { error } to model a revert / provider error. */
  call?(to: string, data: string, block: number | 'latest'): string | { error: { code: number; message: string } };
  /** Logs for a filter; return { error } to model "too many results". */
  logs?(f: { address?: string | string[]; topics?: (string | string[] | null)[]; fromBlock: number; toBlock: number }): MockLog[] | { error: { code: number; message: string } };
  blockTimestamp?(n: number): number;
  latest?: number;
}

export interface MockOptions {
  /** HTTP status codes to return, in order, before serving normally (e.g. [500, 429]). */
  httpFailures?: number[];
  /** Drop these many responses (by position in the next batch) to exercise per-item retries. */
  dropFirstItems?: number;
}

export interface MockHandle {
  fetch: FetchLike;
  /** Every JSON-RPC request object received, in order. */
  requests: { method: string; params: unknown[] }[];
  /** Number of HTTP POSTs, including failed ones. */
  posts: () => number;
}

const hex = (n: number) => '0x' + n.toString(16);
const num = (t: unknown): number | 'latest' => (t === 'latest' ? 'latest' : Number(BigInt(t as string)));

function topicMatch(want: string | string[] | null | undefined, got: string | undefined): boolean {
  if (want === null || want === undefined) return true;
  if (got === undefined) return false;
  const g = got.toLowerCase();
  return Array.isArray(want) ? want.some((w) => w.toLowerCase() === g) : want.toLowerCase() === g;
}

/** Filters a static log list the way a node would (address, topics with OR-arrays and nulls, block range). */
export function filterLogs(all: readonly MockLog[], f: { address?: string | string[]; topics?: (string | string[] | null)[]; fromBlock: number; toBlock: number }): MockLog[] {
  const addrs = f.address === undefined ? null : (Array.isArray(f.address) ? f.address : [f.address]).map((a) => a.toLowerCase());
  return all.filter((l) => {
    if (l.blockNumber < f.fromBlock || l.blockNumber > f.toBlock) return false;
    if (addrs && !addrs.includes(l.address.toLowerCase())) return false;
    return (f.topics ?? []).every((t, i) => topicMatch(t, l.topics[i]));
  });
}

export function createMockRpc(chain: MockChain, opts: MockOptions = {}): MockHandle {
  const requests: { method: string; params: unknown[] }[] = [];
  const failures = [...(opts.httpFailures ?? [])];
  let drop = opts.dropFirstItems ?? 0;
  let posts = 0;
  const answer = (req: { id: number; method: string; params: unknown[] }) => {
    requests.push({ method: req.method, params: req.params });
    const ok = (result: unknown) => ({ jsonrpc: '2.0', id: req.id, result });
    const err = (e: { code: number; message: string }) => ({ jsonrpc: '2.0', id: req.id, error: e });
    switch (req.method) {
      case 'eth_blockNumber':
        return ok(hex(chain.latest ?? 0));
      case 'eth_getBlockByNumber': {
        const n = num(req.params[0]);
        const b = n === 'latest' ? chain.latest ?? 0 : n;
        if (chain.latest !== undefined && b > chain.latest) return ok(null);
        return ok({ number: hex(b), timestamp: hex(chain.blockTimestamp ? chain.blockTimestamp(b) : 0) });
      }
      case 'eth_call': {
        const [tx, tag] = req.params as [{ to: string; data: string }, string];
        if (!chain.call) return err({ code: -32601, message: 'eth_call not mocked' });
        const r = chain.call(tx.to.toLowerCase(), tx.data.toLowerCase(), num(tag));
        return typeof r === 'string' ? ok(r) : err(r.error);
      }
      case 'eth_getLogs': {
        const [f] = req.params as [{ address?: string | string[]; topics?: (string | string[] | null)[]; fromBlock: string; toBlock: string }];
        if (!chain.logs) return ok([]);
        const r = chain.logs({ address: f.address, topics: f.topics, fromBlock: Number(BigInt(f.fromBlock)), toBlock: Number(BigInt(f.toBlock)) });
        if (!Array.isArray(r)) return err(r.error);
        return ok(r.map((l) => ({
          address: l.address, topics: l.topics, data: l.data, blockNumber: hex(l.blockNumber), logIndex: hex(l.logIndex),
          transactionHash: l.transactionHash ?? '0x' + l.blockNumber.toString(16).padStart(64, '0'),
          transactionIndex: hex(l.transactionIndex ?? 0), removed: false,
        })));
      }
      default:
        return err({ code: -32601, message: `method ${req.method} not mocked` });
    }
  };
  const fetch: FetchLike = async (_url, init) => {
    posts++;
    const status = failures.shift();
    if (status !== undefined) return { ok: false, status, json: async () => ({}) };
    const body = JSON.parse(init.body) as unknown;
    const reqs = (Array.isArray(body) ? body : [body]) as { id: number; method: string; params: unknown[] }[];
    let out = reqs.map(answer);
    if (drop > 0) { const d = Math.min(drop, out.length); out = out.slice(d); drop -= d; }
    return { ok: true, status: 200, json: async () => (Array.isArray(body) ? out : out[0]) };
  };
  return { fetch, requests, posts: () => posts };
}
