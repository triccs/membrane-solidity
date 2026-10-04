// Minimal Ethereum JSON-RPC client over global fetch (JSON-RPC 2.0 spec; Ethereum execution API eth_call /
// eth_getLogs / eth_getBlockByNumber / eth_blockNumber). Batching, retries with exponential backoff, eth_call at a
// block, eth_getLogs with range halving when a provider refuses a range, and block-by-timestamp binary search.
// The endpoint is env FORK_URL (an archive node). Nothing here runs in this container (no RPC egress); the tests
// drive it with a mock fetch.

export type FetchLike = (url: string, init: { method: string; headers: Record<string, string>; body: string }) => Promise<{
  ok: boolean; status: number; json(): Promise<unknown>; text?(): Promise<string>;
}>;

export interface RpcClientOptions {
  url: string;
  fetch?: FetchLike;
  /** Requests per HTTP batch. */
  maxBatch?: number;
  /** Retries after the first attempt, for transport errors, HTTP 429/5xx and retryable JSON-RPC codes. */
  retries?: number;
  /** Backoff = baseDelayMs · 2^attempt. */
  baseDelayMs?: number;
  sleep?: (ms: number) => Promise<void>;
  headers?: Record<string, string>;
}

/** Defaults: tuned for public archive gateways, not code-backed; override per provider. */
export const RPC_DEFAULTS = { maxBatch: 50, retries: 4, baseDelayMs: 500 } as const;

/**
 * JSON-RPC error codes worth retrying: -32005 (limit exceeded, EIP-1474) and -32603 (internal error). A choice, not
 * code-backed: -32000 is not retried because nodes also use it for deterministic failures (e.g. reverts).
 */
export const RETRYABLE_RPC_CODES: readonly number[] = [-32005, -32603];

/** Messages providers use when an eth_getLogs range returns too much (Alchemy, Infura, QuickNode, Erigon, drpc). */
export const TOO_MANY_RESULTS_RE =
  /too many|limited to|more than \d+ results|query returned more than|response size|limit exceeded|exceed(s|ed)? (max|the)|block range|range (is )?too (large|wide)|log response size/i;

export class RpcError extends Error {
  code: number;
  data: unknown;
  constructor(code: number, message: string, data?: unknown) {
    super(message);
    this.name = 'RpcError';
    this.code = code;
    this.data = data;
  }
}

export class TransportError extends Error {
  status: number | null;
  constructor(message: string, status: number | null) {
    super(message);
    this.name = 'TransportError';
    this.status = status;
  }
}

export interface RpcCall { method: string; params: unknown[] }

export type RpcResult = { ok: true; result: unknown } | { ok: false; error: RpcError };

export interface RpcClient {
  readonly url: string;
  request(method: string, params: unknown[]): Promise<unknown>;
  /** One result per call, in order; JSON-RPC errors are returned per item, transport errors throw after retries. */
  batch(calls: readonly RpcCall[]): Promise<RpcResult[]>;
  /** Number of HTTP POSTs sent (for tests and rate accounting). */
  readonly stats: { posts: number; calls: number; retries: number };
}

const defaultSleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

export function createRpcClient(opts: RpcClientOptions): RpcClient {
  const f: FetchLike = opts.fetch ?? (globalThis.fetch as unknown as FetchLike);
  if (typeof f !== 'function') throw new Error('rpc: no fetch available');
  const maxBatch = opts.maxBatch ?? RPC_DEFAULTS.maxBatch;
  const retries = opts.retries ?? RPC_DEFAULTS.retries;
  const baseDelay = opts.baseDelayMs ?? RPC_DEFAULTS.baseDelayMs;
  const sleep = opts.sleep ?? defaultSleep;
  const stats = { posts: 0, calls: 0, retries: 0 };
  let nextId = 1;

  async function postOnce(body: unknown): Promise<unknown> {
    stats.posts++;
    let res;
    try {
      res = await f(opts.url, { method: 'POST', headers: { 'content-type': 'application/json', ...(opts.headers ?? {}) }, body: JSON.stringify(body) });
    } catch (e) {
      throw new TransportError(`rpc: fetch failed: ${(e as Error).message}`, null);
    }
    if (!res.ok) throw new TransportError(`rpc: HTTP ${res.status}`, res.status);
    return res.json();
  }

  function retryableTransport(e: unknown): boolean {
    if (!(e instanceof TransportError)) return false;
    return e.status === null || e.status === 429 || e.status >= 500;
  }

  async function sendChunk(chunk: readonly RpcCall[]): Promise<RpcResult[]> {
    let pending = chunk.map((c, i) => ({ i, c }));
    const results = new Array<RpcResult | undefined>(chunk.length);
    for (let attempt = 0; ; attempt++) {
      const ids = pending.map(() => nextId++);
      const body = pending.map((p, k) => ({ jsonrpc: '2.0', id: ids[k], method: p.c.method, params: p.c.params }));
      let raw: unknown;
      try {
        raw = await postOnce(body);
      } catch (e) {
        if (attempt < retries && retryableTransport(e)) { stats.retries++; await sleep(baseDelay * 2 ** attempt); continue; }
        throw e;
      }
      const arr = Array.isArray(raw) ? raw : [raw];
      const byId = new Map<number, { result?: unknown; error?: { code: number; message: string; data?: unknown } }>();
      for (const r of arr as ({ id: number; result?: unknown; error?: { code: number; message: string; data?: unknown } } | null)[]) {
        if (r && typeof r === 'object' && typeof r.id === 'number') byId.set(r.id, r);
      }
      const retry: typeof pending = [];
      pending.forEach((p, k) => {
        const r = byId.get(ids[k]!);
        if (!r) { retry.push(p); return; }
        if (r.error) {
          const err = new RpcError(r.error.code, r.error.message, r.error.data);
          if (RETRYABLE_RPC_CODES.includes(r.error.code) && !TOO_MANY_RESULTS_RE.test(r.error.message) && attempt < retries) retry.push(p);
          else results[p.i] = { ok: false, error: err };
        } else {
          results[p.i] = { ok: true, result: r.result };
        }
      });
      if (retry.length === 0) break;
      if (attempt >= retries) {
        for (const p of retry) results[p.i] = { ok: false, error: new RpcError(-1, 'rpc: no response after retries') };
        break;
      }
      stats.retries++;
      await sleep(baseDelay * 2 ** attempt);
      pending = retry;
    }
    return results as RpcResult[];
  }

  const batch = async (calls: readonly RpcCall[]): Promise<RpcResult[]> => {
    stats.calls += calls.length;
    const out: RpcResult[] = [];
    for (let i = 0; i < calls.length; i += maxBatch) out.push(...(await sendChunk(calls.slice(i, i + maxBatch))));
    return out;
  };
  const request = async (method: string, params: unknown[]): Promise<unknown> => {
    const [r] = await batch([{ method, params }]);
    if (!r!.ok) throw r!.error;
    return r!.result;
  };
  return { url: opts.url, stats, batch, request };
}

/** Client on env FORK_URL; throws when unset (no silent fallback to a public endpoint). */
export function clientFromEnv(env: Record<string, string | undefined> = process.env, extra: Partial<RpcClientOptions> = {}): RpcClient {
  const url = env.FORK_URL;
  if (!url) throw new Error('rpc: FORK_URL is not set (an archive RPC endpoint is required for pulls)');
  return createRpcClient({ ...extra, url });
}

// ---------------------------------------------------------------------------------------------------------------
// Ethereum helpers
// ---------------------------------------------------------------------------------------------------------------

export type BlockTag = number | 'latest';

export function blockTag(b: BlockTag): string {
  return b === 'latest' ? 'latest' : '0x' + b.toString(16);
}

export function hexToNumber(h: unknown): number {
  if (typeof h !== 'string' || !h.startsWith('0x')) throw new Error(`rpc: expected hex quantity, got ${String(h)}`);
  return Number(BigInt(h));
}

export interface EthCallReq { to: string; data: string }

export async function ethCall(c: RpcClient, req: EthCallReq, block: BlockTag): Promise<string> {
  return (await c.request('eth_call', [{ to: req.to, data: req.data }, blockTag(block)])) as string;
}

/** Batched eth_call at one block; a reverted call comes back as { ok: false }. */
export async function ethCallBatch(c: RpcClient, reqs: readonly EthCallReq[], block: BlockTag): Promise<RpcResult[]> {
  return c.batch(reqs.map((r) => ({ method: 'eth_call', params: [{ to: r.to, data: r.data }, blockTag(block)] })));
}

export async function getBlockNumber(c: RpcClient): Promise<number> {
  return hexToNumber(await c.request('eth_blockNumber', []));
}

export interface BlockHeader { number: number; timestamp: number }

export async function getBlock(c: RpcClient, block: BlockTag): Promise<BlockHeader> {
  const b = (await c.request('eth_getBlockByNumber', [blockTag(block), false])) as { number: string; timestamp: string } | null;
  if (!b) throw new Error(`rpc: block ${String(block)} not found`);
  return { number: hexToNumber(b.number), timestamp: hexToNumber(b.timestamp) };
}

/** Timestamps of many blocks in batched requests. */
export async function getBlockTimestamps(c: RpcClient, blocks: readonly number[]): Promise<Map<number, number>> {
  const uniq = [...new Set(blocks)];
  const res = await c.batch(uniq.map((b) => ({ method: 'eth_getBlockByNumber', params: [blockTag(b), false] })));
  const out = new Map<number, number>();
  res.forEach((r, i) => {
    if (!r.ok) throw r.error;
    const b = r.result as { timestamp: string } | null;
    if (!b) throw new Error(`rpc: block ${uniq[i]} not found`);
    out.set(uniq[i]!, hexToNumber(b.timestamp));
  });
  return out;
}

export interface LogFilter {
  address?: string | string[];
  topics?: (string | string[] | null)[];
  fromBlock: number;
  toBlock: number;
}

export interface Log {
  address: string; topics: string[]; data: string; blockNumber: string; transactionHash: string;
  transactionIndex: string; logIndex: string; removed?: boolean;
}

/**
 * eth_getLogs over [fromBlock, toBlock]; when the provider refuses the range (TOO_MANY_RESULTS_RE), halves it and
 * recurses. A single block that still fails rethrows. Logs come back sorted by (block, logIndex).
 */
export async function getLogs(c: RpcClient, filter: LogFilter, onSplit?: (from: number, to: number) => void): Promise<Log[]> {
  if (filter.toBlock < filter.fromBlock) return [];
  try {
    const res = (await c.request('eth_getLogs', [{
      address: filter.address, topics: filter.topics, fromBlock: blockTag(filter.fromBlock), toBlock: blockTag(filter.toBlock),
    }])) as Log[];
    return [...res].sort((a, b) => hexToNumber(a.blockNumber) - hexToNumber(b.blockNumber) || hexToNumber(a.logIndex) - hexToNumber(b.logIndex));
  } catch (e) {
    const msg = (e as Error).message ?? '';
    if (!(e instanceof RpcError) || !TOO_MANY_RESULTS_RE.test(msg) || filter.toBlock === filter.fromBlock) throw e;
    const mid = Math.floor((filter.fromBlock + filter.toBlock) / 2);
    onSplit?.(filter.fromBlock, filter.toBlock);
    const left = await getLogs(c, { ...filter, toBlock: mid }, onSplit);
    const right = await getLogs(c, { ...filter, fromBlock: mid + 1 }, onSplit);
    return [...left, ...right];
  }
}

/**
 * The last block with timestamp ≤ ts, by binary search over [lo, hi] (default [1, latest]). Matches
 * `cast find-block`'s purpose (spec §5 :616-617); returns lo − 1 semantics never: throws if ts precedes block lo.
 */
export async function findBlockByTimestamp(c: RpcClient, ts: number, range: { lo?: number; hi?: number } = {}): Promise<BlockHeader> {
  let lo = range.lo ?? 1;
  let hi = range.hi ?? (await getBlockNumber(c));
  const cache = new Map<number, number>();
  const tsOf = async (n: number) => {
    const hit = cache.get(n);
    if (hit !== undefined) return hit;
    const t = (await getBlock(c, n)).timestamp;
    cache.set(n, t);
    return t;
  };
  if ((await tsOf(lo)) > ts) throw new Error(`rpc: ts ${ts} precedes block ${lo}`);
  if ((await tsOf(hi)) <= ts) return { number: hi, timestamp: await tsOf(hi) };
  // invariant: ts(lo) <= ts < ts(hi)
  while (hi - lo > 1) {
    const mid = Math.floor((lo + hi) / 2);
    if ((await tsOf(mid)) <= ts) lo = mid; else hi = mid;
  }
  return { number: lo, timestamp: await tsOf(lo) };
}
