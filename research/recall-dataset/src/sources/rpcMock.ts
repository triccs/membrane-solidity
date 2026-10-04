// An in-process JSON-RPC endpoint for tests: a FetchLike that answers eth_call / eth_getLogs / eth_getBlockByNumber /
// eth_getCode / eth_blockNumber / eth_chainId from handler functions, records every request, and can inject failures the
// public endpoints really produce (rpc.ts PUBLIC_ENDPOINTS notes): HTTP errors, a 429 on oversized batches, per-item
// rate limits, getLogs range caps and result-volume caps, and non-JSON bodies. createMockNetwork routes one fetch to
// several mocks by host, for pool tests. No network.

import type { FetchLike } from './rpc.ts';

export interface MockLog {
  address: string; topics: string[]; data: string; blockNumber: number; logIndex: number;
  transactionHash?: string; transactionIndex?: number;
}

export interface MockChain {
  /** Return 0x-hex, or { error } to model a revert / provider error. */
  call?(to: string, data: string, block: number | 'latest'): string | { error: { code: number; message: string; data?: unknown } };
  /** Logs for a filter; return { error } to model "too many results". */
  logs?(f: { address?: string | string[]; topics?: (string | string[] | null)[]; fromBlock: number; toBlock: number }): MockLog[] | { error: { code: number; message: string; data?: unknown } };
  blockTimestamp?(n: number): number;
  /** Block hash (default: the block number padded to 32 bytes). */
  blockHash?(n: number): string;
  /** Runtime code at a block (default '0x'). */
  code?(address: string, block: number | 'latest'): string;
  latest?: number;
  chainId?: number;
}

export interface MockFailure { status: number; body: string }

export interface MockOptions {
  /** HTTP status codes to return, in order, before serving normally (e.g. [500, 429]). */
  httpFailures?: number[];
  /** Drop these many responses (by position in the next batch) to exercise per-item retries. */
  dropFirstItems?: number;
  /** A batch with more items fails as a whole with `batchRejection` (default HTTP 429, tenderly's rate-limit body). */
  maxBatch?: number;
  batchRejection?: MockFailure;
  /** eth_getLogs spans (inclusive) above this get `logRangeError` per item. */
  maxLogRange?: number;
  logRangeError?: { code: number; message: string; data?: unknown };
  /** More logs than this in one answer → `resultVolumeError` per item. */
  maxLogResults?: number;
  resultVolumeError?: { code: number; message: string; data?: unknown };
  /** Called per POST (0-based); a non-null return replaces the response. */
  failPost?(post: number, requests: readonly { method: string; params: unknown[] }[]): MockFailure | null;
  /** Called per request item; a non-null return is sent as that item's JSON-RPC error. */
  itemError?(req: { method: string; params: unknown[] }, post: number): { code: number; message: string; data?: unknown } | null;
  /** Omit text() from responses (the legacy FetchLike shape: json() only). */
  jsonOnly?: boolean;
}

export interface MockHandle {
  fetch: FetchLike;
  /** Every JSON-RPC request object received, in order. */
  requests: { method: string; params: unknown[] }[];
  /** Number of HTTP POSTs, including failed ones. */
  posts: () => number;
  /** Size of every POST (1 for a single call or a batch of one). */
  postSizes: number[];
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

/** tenderly's 429 body (PUBLIC_ENDPOINTS note). */
export const TENDERLY_RATE_LIMIT: MockFailure = { status: 429, body: '{"id":1,"jsonrpc":"2.0","error":{"code":-32005,"message":"rate limit exceeded"}}' };
/** The container proxy's answer when Node's fetch bypasses it (no NODE_USE_ENV_PROXY=1). */
export const PROXY_REFUSAL: MockFailure = { status: 403, body: 'Host not in allowlist: example.invalid. Add this host to your network egress settings to allow access.' };

export function createMockRpc(chain: MockChain, opts: MockOptions = {}): MockHandle {
  const requests: { method: string; params: unknown[] }[] = [];
  const postSizes: number[] = [];
  const failures = [...(opts.httpFailures ?? [])];
  let drop = opts.dropFirstItems ?? 0;
  let posts = 0;
  const answer = (req: { id: number; method: string; params: unknown[] }, post: number) => {
    requests.push({ method: req.method, params: req.params });
    const ok = (result: unknown) => ({ jsonrpc: '2.0', id: req.id, result });
    const err = (e: { code: number; message: string; data?: unknown }) => ({ jsonrpc: '2.0', id: req.id, error: e });
    const injected = opts.itemError?.({ method: req.method, params: req.params }, post);
    if (injected) return err(injected);
    switch (req.method) {
      case 'eth_chainId':
        return ok(hex(chain.chainId ?? 1));
      case 'eth_blockNumber':
        return ok(hex(chain.latest ?? 0));
      case 'eth_getBlockByNumber': {
        const n = num(req.params[0]);
        const b = n === 'latest' ? chain.latest ?? 0 : n;
        if (chain.latest !== undefined && b > chain.latest) return ok(null);
        const h = (k: number) => (chain.blockHash ? chain.blockHash(k) : '0x' + k.toString(16).padStart(64, '0'));
        return ok({ number: hex(b), timestamp: hex(chain.blockTimestamp ? chain.blockTimestamp(b) : 0), hash: h(b), parentHash: h(Math.max(0, b - 1)) });
      }
      case 'eth_getCode': {
        const [a, tag] = req.params as [string, string];
        return ok(chain.code ? chain.code(a.toLowerCase(), num(tag)) : '0x');
      }
      case 'eth_call': {
        const [tx, tag] = req.params as [{ to: string; data: string }, string];
        if (!chain.call) return err({ code: -32601, message: 'eth_call not mocked' });
        const r = chain.call(tx.to.toLowerCase(), tx.data.toLowerCase(), num(tag));
        return typeof r === 'string' ? ok(r) : err(r.error);
      }
      case 'eth_getLogs': {
        const [f] = req.params as [{ address?: string | string[]; topics?: (string | string[] | null)[]; fromBlock: string; toBlock: string }];
        const fromBlock = Number(BigInt(f.fromBlock));
        const toBlock = Number(BigInt(f.toBlock));
        if (opts.maxLogRange !== undefined && toBlock - fromBlock + 1 > opts.maxLogRange) {
          return err(opts.logRangeError ?? { code: 35, message: `ranges over ${opts.maxLogRange} blocks are not supported on free plan` });
        }
        if (!chain.logs) return ok([]);
        const r = chain.logs({ address: f.address, topics: f.topics, fromBlock, toBlock });
        if (!Array.isArray(r)) return err(r.error);
        if (opts.maxLogResults !== undefined && r.length > opts.maxLogResults) {
          return err(opts.resultVolumeError ?? { code: -32005, message: `query returned more than ${opts.maxLogResults} results` });
        }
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
  const respond = (status: number, body: string) => ({
    ok: status >= 200 && status < 300, status,
    json: async () => JSON.parse(body) as unknown,
    ...(opts.jsonOnly ? {} : { text: async () => body }),
  });
  const fetch: FetchLike = async (_url, init) => {
    const post = posts++;
    const status = failures.shift();
    if (status !== undefined) return { ok: false, status, json: async () => ({}) };
    const body = JSON.parse(init.body) as unknown;
    const reqs = (Array.isArray(body) ? body : [body]) as { id: number; method: string; params: unknown[] }[];
    postSizes.push(reqs.length);
    const forced = opts.failPost?.(post, reqs.map((r) => ({ method: r.method, params: r.params })));
    if (forced) return respond(forced.status, forced.body);
    if (opts.maxBatch !== undefined && reqs.length > opts.maxBatch) {
      const rej = opts.batchRejection ?? TENDERLY_RATE_LIMIT;
      return respond(rej.status, rej.body);
    }
    let out = reqs.map((r) => answer(r, post));
    if (drop > 0) { const d = Math.min(drop, out.length); out = out.slice(d); drop -= d; }
    return respond(200, JSON.stringify(Array.isArray(body) ? out : out[0]));
  };
  return { fetch, requests, posts: () => posts, postSizes };
}

/** One FetchLike over several mocks, dispatched by URL host (e.g. 'mock://mev' → handles.mev). */
export function createMockNetwork(handles: Readonly<Record<string, MockHandle>>): FetchLike {
  return async (url, init) => {
    const host = new URL(url).host;
    const h = handles[host];
    if (!h) throw new Error(`mock network: no endpoint for host ${host}`);
    return h.fetch(url, init);
  };
}
