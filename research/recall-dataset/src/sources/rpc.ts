// Ethereum JSON-RPC client over global fetch (JSON-RPC 2.0; Ethereum execution API eth_call / eth_getLogs /
// eth_getBlockByNumber / eth_getCode / eth_blockNumber). Spec §7.3 and §8.1 (b): every pulled value is read at a
// pinned block, from an archive endpoint.
//
// Three client shapes, one RpcClient interface:
//   createRpcClient({ url })  one endpoint ('single'); the API the pullers and the mocked tests use.
//   clientFromEnv()           env FORK_URL or RECORDER_RPC_URL → one keyed endpoint ('keyed'; the URL holds an API key, so
//                             the client never prints it, only its host); otherwise the public pool ('public_pool') over
//                             PUBLIC_ENDPOINTS with per-endpoint limits, method routing, failover and cooldown.
//   createPublicPool()        the pool itself (tests pass mock endpoints).
// Every client can sit on a persistent response cache (createRpcCache): content-addressed by sha256(method + canonical
// params), gzip JSON, block-pinned requests only (cacheablePin), never errors, never 'latest'.
//
// NETWORK NOTE: Node's fetch ignores HTTPS_PROXY unless NODE_USE_ENV_PROXY=1. Behind the container proxy a request without
// it gets HTTP 403 "Host not in allowlist" as a text body; the client throws NonJsonResponseError and names the fix.

import { createHash } from 'node:crypto';
import { mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { gunzipSync, gzipSync } from 'node:zlib';
import { cacheRoot } from './util.ts';

export type FetchLike = (url: string, init: { method: string; headers: Record<string, string>; body: string; signal?: AbortSignal }) => Promise<{
  ok: boolean; status: number; json(): Promise<unknown>; text?(): Promise<string>;
}>;

export type ClientLabel = 'single' | 'keyed' | 'public_pool';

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
  /** Largest eth_getLogs span (blocks, inclusive) the endpoint serves; getLogs pre-splits to it. Default: no limit (halving only). */
  maxLogRange?: number;
  /** Concurrent HTTP POSTs to the endpoint. Default 1 (chunks go one after another). */
  maxConcurrent?: number;
  /** Per-POST timeout. Default RPC_TIMEOUT_MS. */
  timeoutMs?: number;
  /** Persistent response cache. Default: none. */
  cache?: RpcCache | null;
  /** Fixed chain head for the cache's finality rule (tests). Default: eth_blockNumber, read lazily. */
  head?: number;
  label?: ClientLabel;
  /** Report `url` as scheme://host only (keyed endpoints carry an API key in the path or query). */
  redactUrl?: boolean;
  now?: () => number;
  log?: (msg: string) => void;
}

/** Defaults: tuned for public archive gateways, not code-backed; override per provider. */
export const RPC_DEFAULTS = { maxBatch: 50, retries: 4, baseDelayMs: 500 } as const;

/** Per-POST timeout (a choice, not code-backed): a hung connection becomes a retryable transport error. */
export const RPC_TIMEOUT_MS = 60_000;

/**
 * JSON-RPC error codes worth retrying: -32005 (limit exceeded, EIP-1474) and -32603 (internal error). A choice, not
 * code-backed: -32000 is not retried because nodes also use it for deterministic failures (e.g. reverts).
 */
export const RETRYABLE_RPC_CODES: readonly number[] = [-32005, -32603];

/**
 * Messages that make getLogs split a range: result volume (Alchemy, Infura, QuickNode, Erigon, mevblocker "query returned
 * more than 10000 results", tenderly "Query returned more than 20000 results" in `data`) and block-range limits (drpc
 * "ranges over 10000 blocks"). Never applied to rate-limit messages (RATE_LIMIT_RE wins; "rate limit exceeded").
 */
export const TOO_MANY_RESULTS_RE =
  /too many|limited to|more than \d+ results|query returned more than|response size|limit exceeded|exceed(s|ed)? (max|the)|block range|range (is )?too (large|wide)|log response size|ranges? over \d+ blocks/i;
/** Result-volume subset of TOO_MANY_RESULTS_RE: another endpoint would refuse it too; the caller splits. */
export const RESULT_VOLUME_RE = /more than \d+ results|query returned more than|too many (logs|results)|log response size|response size|response is too big/i;
/** Block-range-limit subset: the endpoint's own cap; the pool fails over before the caller splits. */
export const RANGE_LIMIT_RE = /block range|range (is )?too (large|wide)|ranges? over \d+ blocks|exceed(s|ed)? (the )?max(imum)? block range|limited to a [\d,]+ (block )?range/i;
export const RATE_LIMIT_RE = /rate.?limit|too many requests|request limit|throughput|compute units|credits|capacity exceeded/i;
export const TRANSIENT_RE = /temporarily unavailable|timeout|timed out|try again|overloaded|bad gateway|service unavailable|gateway time/i;
/** The endpoint lacks the state or block (non-archive, lagging, or a free-plan wall): another endpoint may have it. */
export const STATE_UNAVAILABLE_RE = /unknown block|block not found|header not found|missing trie node|unknown state|pruned|historical state|state (is )?not available|free plan/i;

export class RpcError extends Error {
  code: number;
  data: unknown;
  host: string | null;
  constructor(code: number, message: string, data?: unknown, host: string | null = null) {
    super(message);
    this.name = 'RpcError';
    this.code = code;
    this.data = data;
    this.host = host;
  }
}

export class TransportError extends Error {
  status: number | null;
  /** Response body snippet (redacted), when there was one. */
  body: string | null;
  host: string | null;
  constructor(message: string, status: number | null, body: string | null = null, host: string | null = null) {
    super(message);
    this.name = 'TransportError';
    this.status = status;
    this.body = body;
    this.host = host;
  }
}

/** The body was not JSON (an HTML error page, or the container proxy's "Host not in allowlist" text). */
export class NonJsonResponseError extends TransportError {
  /** True when the body is the egress proxy's refusal: every endpoint fails the same way, so the pool stops at once. */
  proxyRefusal: boolean;
  constructor(host: string, status: number, body: string) {
    const refusal = /not in allowlist|egress/i.test(body);
    super(
      `rpc ${host}: HTTP ${status} with a non-JSON body (${JSON.stringify(body.slice(0, 160))}). ` +
        'Node\'s fetch ignores HTTPS_PROXY unless NODE_USE_ENV_PROXY=1 is set: run with NODE_USE_ENV_PROXY=1' +
        (refusal ? ' (this body is the egress proxy refusing a direct connection).' : ' if this runs behind the container proxy.'),
      status, body, host,
    );
    this.name = 'NonJsonResponseError';
    this.proxyRefusal = refusal;
  }
}

/** A getLogs span larger than the serving endpoint takes; getLogs re-chunks to `maxRange`. Never sent. */
export class RangeTooLargeError extends RpcError {
  maxRange: number;
  span: number;
  constructor(span: number, maxRange: number, host: string | null) {
    super(-32005, `rpc: block range ${span} exceeds the ${maxRange}-block limit of ${host ?? 'the endpoint'}`, { maxRange }, host);
    this.name = 'RangeTooLargeError';
    this.maxRange = maxRange;
    this.span = span;
  }
}

export interface RpcCall { method: string; params: unknown[] }

export type RpcResult = { ok: true; result: unknown } | { ok: false; error: RpcError };

export interface EndpointReport {
  host: string;
  /** JSON-RPC calls this endpoint answered (result or final error); cache hits excluded. */
  requests: number;
  posts: number;
  errors: number;
  retries: number;
  /** Calls that left this endpoint for another after a rate-limit, transient or capability error. */
  failovers: number;
  cooldowns: number;
  /** Cache hits on entries this host originally served. */
  cache_hits: number;
  /** Cacheable calls that missed the cache and this host then served (and the cache stored). */
  cache_misses: number;
}

export interface RpcReport {
  label: ClientLabel;
  endpoints: EndpointReport[];
  /** Calls passed to batch()/request(), cache hits included. */
  calls: number;
  /** uncacheable: by shape ('latest', tags, other methods), too recent (CACHE_FINALITY_DEPTH) or a null result; errors_not_cached: failed calls. */
  cache: { enabled: boolean; hits: number; misses: number; writes: number; uncacheable: number; errors_not_cached: number; write_errors: number };
}

/** Legacy counters (posts, calls, retries) plus a call that returns the provenance report. */
export type RpcStats = (() => RpcReport) & { readonly posts: number; readonly calls: number; readonly retries: number };

export interface RpcClient {
  /** As given for createRpcClient; scheme://host for keyed clients; 'public_pool' for the pool. Never holds a key. */
  readonly url: string;
  readonly label: ClientLabel;
  readonly hosts: readonly string[];
  /** Largest getLogs span any endpoint serves (Infinity = unknown: halving only). */
  readonly maxLogRange: number;
  request(method: string, params: unknown[]): Promise<unknown>;
  /** One result per call, in order; JSON-RPC errors are returned per item, transport errors throw after retries. */
  batch(calls: readonly RpcCall[]): Promise<RpcResult[]>;
  readonly stats: RpcStats;
  /** One uncached single-endpoint client per endpoint (canonical checks read the same block from two of them). */
  endpoints(): RpcClient[];
}

const defaultSleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

// ---------------------------------------------------------------------------------------------------------------
// Error text and classification
// ---------------------------------------------------------------------------------------------------------------

/** message + data + body: tenderly puts "Query returned more than 20000 results" in `data`. */
export function errorText(e: unknown): string {
  if (!(e instanceof Error)) return String(e);
  const parts = [e.message];
  if (e instanceof RpcError && e.data !== undefined && e.data !== null) parts.push(typeof e.data === 'string' ? e.data : JSON.stringify(e.data));
  if (e instanceof TransportError && e.body) parts.push(e.body);
  return parts.join(' ');
}

/** True when getLogs should split the range (result volume or a block-range cap; never a rate limit). */
export function isLogSplitError(e: unknown): boolean {
  if (e instanceof RangeTooLargeError) return true;
  if (!(e instanceof RpcError)) return false;
  const t = errorText(e);
  return !RATE_LIMIT_RE.test(t) && TOO_MANY_RESULTS_RE.test(t);
}

/**
 * final      return to the caller (a result, a revert, invalid params, too many results: another endpoint would agree)
 * transient  rate limit / overload / 5xx / network: cool the endpoint and fail over; retried in later rounds
 * capability this endpoint cannot serve it (range cap, missing state, odd 4xx): fail over, no cooldown, no rounds
 * fatal      stop everything (the egress proxy refused the connection)
 */
export type FailureClass = 'final' | 'transient' | 'capability' | 'fatal';

export function classifyFailure(e: unknown): FailureClass {
  if (e instanceof NonJsonResponseError && e.proxyRefusal) return 'fatal';
  const t = errorText(e);
  if (e instanceof TransportError) {
    if (e.status === null || e.status === 429 || e.status >= 500) return 'transient';
    if (RATE_LIMIT_RE.test(t)) return 'transient';
    return 'capability';
  }
  if (e instanceof RangeTooLargeError) return 'final';
  if (e instanceof RpcError) {
    if (e.code === 429 || RATE_LIMIT_RE.test(t)) return 'transient';
    if (RESULT_VOLUME_RE.test(t)) return 'final';
    if (RANGE_LIMIT_RE.test(t)) return 'capability';
    if (STATE_UNAVAILABLE_RE.test(t) || e.code === -32001) return 'capability';
    if (RETRYABLE_RPC_CODES.includes(e.code) || TRANSIENT_RE.test(t)) return 'transient';
    return 'final';
  }
  return 'final';
}

// ---------------------------------------------------------------------------------------------------------------
// URL handling: hosts only, keys never leave the client
// ---------------------------------------------------------------------------------------------------------------

export function hostOf(url: string): string {
  try {
    const u = new URL(url);
    return u.host || u.protocol.replace(/:$/, '') + ':' + u.pathname.replace(/^\/+/, '').split('/')[0];
  } catch {
    return 'invalid-url';
  }
}

export function redactUrl(url: string): string {
  try {
    const u = new URL(url);
    return `${u.protocol}//${u.host}`;
  } catch {
    return 'invalid-url';
  }
}

/** Removes the URL, its path and query, and any long path segment or query value (API keys) from a string. */
function makeRedactor(url: string): (s: string) => string {
  const secrets: string[] = [url];
  try {
    const u = new URL(url);
    if ((u.pathname + u.search).length > 1) secrets.push(u.pathname + u.search);
    for (const seg of u.pathname.split('/')) if (seg.length >= 12) secrets.push(seg);
    for (const v of u.searchParams.values()) if (v.length >= 8) secrets.push(v);
    if (u.username) secrets.push(u.username);
    if (u.password) secrets.push(u.password);
  } catch { /* keep the whole-URL rule only */ }
  const uniq = [...new Set(secrets)].filter((s) => s.length > 0).sort((a, b) => b.length - a.length);
  return (s: string) => uniq.reduce((acc, sec) => acc.split(sec).join('<redacted>'), s);
}

// ---------------------------------------------------------------------------------------------------------------
// Endpoints: one HTTP target, its limits and counters
// ---------------------------------------------------------------------------------------------------------------

export interface EndpointCaps {
  /** Calls per HTTP batch (1 = never batch). */
  maxBatch: number;
  /** Largest eth_getLogs span in blocks, inclusive. */
  maxLogRange: number;
  /** Concurrent POSTs. */
  maxConcurrent: number;
  /** Serves archive eth_getLogs at all. */
  logs: boolean;
}

interface Counters { requests: number; posts: number; errors: number; retries: number; failovers: number; cooldowns: number; cache_hits: number; cache_misses: number }

interface Semaphore { run<T>(fn: () => Promise<T>): Promise<T> }

function semaphore(n: number): Semaphore {
  let active = 0;
  const q: (() => void)[] = [];
  return {
    async run<T>(fn: () => Promise<T>): Promise<T> {
      if (active >= n) await new Promise<void>((r) => q.push(r)); // the releaser hands its slot over
      else active++;
      try {
        return await fn();
      } finally {
        const next = q.shift();
        if (next) next(); else active--;
      }
    },
  };
}

interface Endpoint {
  host: string;
  caps: EndpointCaps;
  counters: Counters;
  cooldownUntil: number;
  strikes: number;
  sem: Semaphore;
  send(chunk: readonly RpcCall[]): Promise<RpcResult[]>;
}

interface EndpointOptions {
  url: string; fetch: FetchLike; caps: EndpointCaps; retries: number; baseDelayMs: number; sleep: (ms: number) => Promise<void>;
  headers?: Record<string, string>; timeoutMs: number;
}

const zeroCounters = (): Counters => ({ requests: 0, posts: 0, errors: 0, retries: 0, failovers: 0, cooldowns: 0, cache_hits: 0, cache_misses: 0 });

function isEnvelope(x: unknown, batch: boolean): boolean {
  if (batch) return Array.isArray(x);
  return typeof x === 'object' && x !== null && !Array.isArray(x) && ('error' in x || 'result' in x);
}

function makeEndpoint(o: EndpointOptions): Endpoint {
  const host = hostOf(o.url);
  const redact = makeRedactor(o.url);
  const counters = zeroCounters();
  let nextId = 1;

  async function postOnce(body: unknown, isBatch: boolean): Promise<unknown> {
    counters.posts++;
    let res;
    try {
      const signal = typeof AbortSignal !== 'undefined' && 'timeout' in AbortSignal ? AbortSignal.timeout(o.timeoutMs) : undefined;
      res = await o.fetch(o.url, { method: 'POST', headers: { 'content-type': 'application/json', ...(o.headers ?? {}) }, body: JSON.stringify(body), signal });
    } catch (e) {
      throw new TransportError(`rpc ${host}: fetch failed: ${redact(String((e as Error).message ?? e))}`, null, null, host);
    }
    let parsed: unknown;
    let text: string | null = null;
    if (typeof res.text === 'function') {
      try {
        text = await res.text();
      } catch (e) {
        throw new TransportError(`rpc ${host}: body read failed: ${redact(String((e as Error).message ?? e))}`, null, null, host);
      }
      try {
        parsed = JSON.parse(text);
      } catch {
        throw new NonJsonResponseError(host, res.status, redact(text).slice(0, 400));
      }
    } else {
      if (!res.ok) throw new TransportError(`rpc ${host}: HTTP ${res.status}`, res.status, null, host);
      parsed = await res.json();
    }
    if (!res.ok) {
      // A 4xx that carries a JSON-RPC answer (mevblocker / drpc send errors as HTTP 400) is an answer, not a transport
      // failure. 429 and 5xx stay transport failures even with a JSON body (tenderly's 429 body has id 1).
      if (res.status !== 429 && res.status < 500 && isEnvelope(parsed, isBatch)) return parsed;
      const snippet = text === null ? '' : redact(text).slice(0, 300);
      throw new TransportError(`rpc ${host}: HTTP ${res.status}${snippet ? ' ' + snippet : ''}`, res.status, snippet || null, host);
    }
    return parsed;
  }

  function retryableTransport(e: unknown): boolean {
    if (!(e instanceof TransportError)) return false;
    return e.status === null || e.status === 429 || e.status >= 500;
  }

  async function send(chunk: readonly RpcCall[]): Promise<RpcResult[]> {
    let pending = chunk.map((c, i) => ({ i, c }));
    const results = new Array<RpcResult | undefined>(chunk.length);
    for (let attempt = 0; ; attempt++) {
      const ids = pending.map(() => nextId++);
      const body = pending.map((p, k) => ({ jsonrpc: '2.0', id: ids[k], method: p.c.method, params: p.c.params }));
      let raw: unknown;
      try {
        raw = await postOnce(body, true);
      } catch (e) {
        counters.errors++;
        if (attempt < o.retries && retryableTransport(e)) { counters.retries++; await o.sleep(o.baseDelayMs * 2 ** attempt); continue; }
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
          const err = new RpcError(Number(r.error.code), redact(String(r.error.message ?? '')), r.error.data, host);
          const retryable = (RETRYABLE_RPC_CODES.includes(err.code) || RATE_LIMIT_RE.test(errorText(err))) && !isLogSplitError(err);
          if (retryable && attempt < o.retries) retry.push(p);
          else results[p.i] = { ok: false, error: err };
        } else {
          results[p.i] = { ok: true, result: r.result };
        }
      });
      if (retry.length === 0) break;
      if (attempt >= o.retries) {
        for (const p of retry) results[p.i] = { ok: false, error: new RpcError(-1, `rpc ${host}: no response after retries`, undefined, host) };
        break;
      }
      counters.retries++;
      await o.sleep(o.baseDelayMs * 2 ** attempt);
      pending = retry;
    }
    return results as RpcResult[];
  }

  return { host, caps: o.caps, counters, cooldownUntil: 0, strikes: 0, sem: semaphore(Math.max(1, o.caps.maxConcurrent)), send };
}

// ---------------------------------------------------------------------------------------------------------------
// Persistent response cache (block-pinned requests only)
// ---------------------------------------------------------------------------------------------------------------

/** Blocks behind the head before a pinned request is cached: two epochs (64 slots), i.e. finalized. A choice. */
export const CACHE_FINALITY_DEPTH = 64;
/** The cache re-reads the head at most this often when a request is too recent for the known head. */
export const CACHE_HEAD_REFRESH_MS = 30_000;
export const RPC_CACHE_VERSION = 1;

const QTY_RE = /^0x[0-9a-fA-F]+$/;
const isQty = (x: unknown): x is string => typeof x === 'string' && QTY_RE.test(x);

/** Canonical JSON: object keys sorted, hex strings lower-cased (case carries no meaning in addresses, data, topics). */
export function canonicalJson(x: unknown): string {
  if (x === null || typeof x !== 'object') {
    if (typeof x === 'string' && /^0x[0-9a-fA-F]*$/.test(x)) return JSON.stringify(x.toLowerCase());
    if (typeof x === 'bigint') return JSON.stringify(x.toString());
    return JSON.stringify(x) ?? 'null';
  }
  if (Array.isArray(x)) return '[' + x.map((v) => (v === undefined ? 'null' : canonicalJson(v))).join(',') + ']';
  const o = x as Record<string, unknown>;
  const keys = Object.keys(o).filter((k) => o[k] !== undefined).sort();
  return '{' + keys.map((k) => JSON.stringify(k) + ':' + canonicalJson(o[k])).join(',') + '}';
}

export function rpcCacheKey(method: string, params: readonly unknown[]): string {
  return createHash('sha256').update(method + '\n' + canonicalJson(params)).digest('hex');
}

/**
 * The block a request is pinned to, or null when it is not cacheable by shape: eth_call / eth_getCode at a numeric block;
 * eth_getBlockByNumber at a numeric block; eth_getLogs with numeric fromBlock and toBlock (returns toBlock). Tags
 * ('latest', 'pending', 'safe', 'finalized', 'earliest'), block hashes and other methods → null.
 */
export function cacheablePin(call: RpcCall): number | null {
  const p = call.params;
  switch (call.method) {
    case 'eth_call':
    case 'eth_getCode':
      return isQty(p[1]) ? Number(BigInt(p[1])) : null;
    case 'eth_getBlockByNumber':
      return isQty(p[0]) ? Number(BigInt(p[0])) : null;
    case 'eth_getLogs': {
      const f = p[0] as { fromBlock?: unknown; toBlock?: unknown; blockHash?: unknown } | undefined;
      if (!f || f.blockHash !== undefined || !isQty(f.fromBlock) || !isQty(f.toBlock)) return null;
      return Math.max(Number(BigInt(f.fromBlock)), Number(BigInt(f.toBlock)));
    }
    default:
      return null;
  }
}

/** Results never cached: a missing block (null). */
function cacheableResult(call: RpcCall, result: unknown): boolean {
  if (result === null || result === undefined) return false;
  if (call.method === 'eth_getLogs') return Array.isArray(result);
  if (call.method === 'eth_call' || call.method === 'eth_getCode') return typeof result === 'string';
  return typeof result === 'object';
}

export interface RpcCacheEntry { result: unknown; host: string }

export interface RpcCache {
  readonly dir: string;
  get(call: RpcCall): RpcCacheEntry | null;
  put(call: RpcCall, result: unknown, host: string): boolean;
  readonly counters: { hits: number; misses: number; writes: number; write_errors: number; corrupt: number };
}

/** Default cache directory: <package>/.cache/rpc (RCD_CACHE_DIR moves .cache; RCD_RPC_CACHE_DIR moves this one). */
export function defaultRpcCacheDir(env: Record<string, string | undefined> = process.env): string {
  return env.RCD_RPC_CACHE_DIR && env.RCD_RPC_CACHE_DIR.length > 0 ? env.RCD_RPC_CACHE_DIR : join(cacheRoot(env), 'rpc');
}

export function createRpcCache(dir: string): RpcCache {
  const counters = { hits: 0, misses: 0, writes: 0, write_errors: 0, corrupt: 0 };
  const pathOf = (key: string) => join(dir, key.slice(0, 2), key + '.json.gz');
  return {
    dir,
    counters,
    get(call) {
      const key = rpcCacheKey(call.method, call.params);
      let raw: Buffer;
      try {
        raw = readFileSync(pathOf(key));
      } catch {
        return null;
      }
      try {
        const e = JSON.parse(gunzipSync(raw).toString('utf8')) as { v: number; method: string; params: string; result: unknown; host: string };
        if (e.v !== RPC_CACHE_VERSION || e.method !== call.method || e.params !== canonicalJson(call.params) || typeof e.host !== 'string') { counters.corrupt++; return null; }
        return { result: e.result, host: e.host };
      } catch {
        counters.corrupt++;
        return null;
      }
    },
    put(call, result, host) {
      const key = rpcCacheKey(call.method, call.params);
      const p = pathOf(key);
      try {
        mkdirSync(join(dir, key.slice(0, 2)), { recursive: true });
        const tmp = `${p}.${process.pid}.${Math.random().toString(36).slice(2)}.tmp`;
        writeFileSync(tmp, gzipSync(JSON.stringify({ v: RPC_CACHE_VERSION, method: call.method, params: canonicalJson(call.params), result, host })));
        renameSync(tmp, p);
        counters.writes++;
        return true;
      } catch {
        counters.write_errors++;
        return false;
      }
    },
  };
}

// ---------------------------------------------------------------------------------------------------------------
// The client: routing, failover, cooldown, cache
// ---------------------------------------------------------------------------------------------------------------

export interface PoolPolicy {
  /** Retry rounds over all endpoints after every endpoint failed transiently. */
  rounds: number;
  roundBackoffMs: number;
  /** Cooldown after a transient failure = min(max, base · 2^(strikes − 1)); 0 disables cooldowns. */
  cooldownBaseMs: number;
  cooldownMaxMs: number;
}

/**
 * Pool policy (a choice, not code-backed): no in-endpoint retries (a 429 moves the call to the next endpoint at once),
 * three rounds over the pool with 1 s, 2 s, 4 s backoff, endpoint cooldown 2 s doubling to 60 s.
 */
export const POOL_POLICY: PoolPolicy = { rounds: 3, roundBackoffMs: 1_000, cooldownBaseMs: 2_000, cooldownMaxMs: 60_000 };
const SINGLE_POLICY: PoolPolicy = { rounds: 0, roundBackoffMs: 0, cooldownBaseMs: 0, cooldownMaxMs: 0 };

interface BuildOptions {
  label: ClientLabel;
  url: string;
  endpoints: Endpoint[];
  /** method → hosts in preference order; '*' = default. Null: every call goes to endpoints[0]. */
  routes: Readonly<Record<string, readonly string[]>> | null;
  policy: PoolPolicy;
  cache: RpcCache | null;
  head?: number;
  sleep: (ms: number) => Promise<void>;
  now: () => number;
  log?: (msg: string) => void;
}

function logSpan(call: RpcCall): number | null {
  if (call.method !== 'eth_getLogs') return null;
  const f = call.params[0] as { fromBlock?: unknown; toBlock?: unknown } | undefined;
  if (!f || !isQty(f.fromBlock) || !isQty(f.toBlock)) return null;
  return Number(BigInt(f.toBlock)) - Number(BigInt(f.fromBlock)) + 1;
}

interface Item {
  call: RpcCall;
  span: number | null;
  tried: Set<Endpoint>;
  transient: boolean;
  round: number;
  notBefore: number;
  last: RpcResult | TransportError | null;
  done: boolean;
  out: { result: RpcResult; host: string | null } | null;
}

function buildClient(o: BuildOptions): RpcClient {
  const byHost = new Map(o.endpoints.map((e) => [e.host, e]));
  const resolve = (hosts: readonly string[]) => hosts.map((h) => {
    const e = byHost.get(h);
    if (!e) throw new Error(`rpc: route names unknown host ${h}`);
    return e;
  });
  const routeTable = new Map<string, Endpoint[]>();
  if (o.routes) for (const [m, hs] of Object.entries(o.routes)) routeTable.set(m, resolve(hs));
  const routeFor = (call: RpcCall): Endpoint[] => (o.routes ? routeTable.get(call.method) ?? routeTable.get('*') ?? o.endpoints : [o.endpoints[0]!]);
  const supports = (ep: Endpoint, it: Item) => (it.call.method === 'eth_getLogs' ? ep.caps.logs : true);
  const legacy = { calls: 0 };
  const cacheStats = { hits: 0, misses: 0, uncacheable: 0, errors: 0 };
  const foreignHits = new Map<string, number>();

  function cool(ep: Endpoint) {
    if (o.policy.cooldownBaseMs <= 0) return;
    ep.strikes++;
    const ms = Math.min(o.policy.cooldownMaxMs, o.policy.cooldownBaseMs * 2 ** (ep.strikes - 1));
    ep.cooldownUntil = o.now() + ms;
    ep.counters.cooldowns++;
    o.log?.(`rpc: ${ep.host} cooling down ${ms} ms (strike ${ep.strikes})`);
  }

  function finish(it: Item, result: RpcResult, host: string | null) {
    it.done = true;
    it.out = { result, host };
  }

  async function sendGroup(ep: Endpoint, its: Item[], fatal: { e: Error | null }) {
    const size = Math.max(1, ep.caps.maxBatch);
    const chunks: Item[][] = [];
    for (let i = 0; i < its.length; i += size) chunks.push(its.slice(i, i + size));
    const others = (it: Item) => routeFor(it.call).some((x) => x !== ep && !it.tried.has(x) && supports(x, it));
    await Promise.all(chunks.map((chunk) => ep.sem.run(async () => {
      if (fatal.e) return;
      let res: RpcResult[];
      try {
        res = await ep.send(chunk.map((it) => it.call));
      } catch (e) {
        const cls = classifyFailure(e);
        if (cls === 'fatal') { fatal.e = e as Error; return; }
        if (cls === 'transient') cool(ep);
        for (const it of chunk) {
          it.tried.add(ep);
          it.last = e instanceof TransportError ? e : new TransportError(String((e as Error).message ?? e), null, null, ep.host);
          if (cls === 'transient') it.transient = true;
          if (others(it)) ep.counters.failovers++;
        }
        return;
      }
      let struck = false;
      chunk.forEach((it, k) => {
        const r = res[k]!;
        if (r.ok) { ep.counters.requests++; ep.strikes = 0; finish(it, r, ep.host); return; }
        const cls = classifyFailure(r.error);
        if (cls === 'final' || cls === 'fatal') { ep.counters.requests++; finish(it, r, ep.host); return; }
        it.tried.add(ep);
        it.last = r;
        if (cls === 'transient') { it.transient = true; struck = true; }
        if (others(it)) ep.counters.failovers++;
      });
      if (struck) cool(ep);
    })));
  }

  async function route(calls: readonly RpcCall[]): Promise<{ result: RpcResult; host: string | null }[]> {
    const items: Item[] = calls.map((call) => ({
      call, span: logSpan(call), tried: new Set(), transient: false, round: 0, notBefore: 0, last: null, done: false, out: null,
    }));
    const fatal: { e: Error | null } = { e: null };
    for (let guard = 0; ; guard++) {
      const pending = items.filter((it) => !it.done);
      if (pending.length === 0) break;
      if (guard > 100_000) throw new Error('rpc: routing did not converge');
      const t = o.now();
      const groups = new Map<Endpoint, Item[]>();
      let waitUntil = Infinity;
      for (const it of pending) {
        if (it.notBefore > t) { waitUntil = Math.min(waitUntil, it.notBefore); continue; }
        const cands = routeFor(it.call).filter((ep) => !it.tried.has(ep) && supports(ep, it));
        if (cands.length === 0) {
          if (it.transient && it.round < o.policy.rounds) {
            it.round++;
            it.tried.clear();
            it.transient = false;
            it.notBefore = t + o.policy.roundBackoffMs * 2 ** (it.round - 1);
            waitUntil = Math.min(waitUntil, it.notBefore);
          } else if (it.last instanceof TransportError) {
            it.done = true; // thrown below, after the batch settles
          } else {
            const fallback: RpcResult = { ok: false, error: new RpcError(-32601, `rpc: no endpoint serves ${it.call.method}`) };
            finish(it, (it.last as RpcResult | null) ?? fallback, null);
          }
          continue;
        }
        const ready = cands.find((ep) => ep.cooldownUntil <= t);
        if (!ready) { waitUntil = Math.min(waitUntil, ...cands.map((ep) => ep.cooldownUntil)); continue; }
        if (it.span !== null && it.span > ready.caps.maxLogRange) {
          finish(it, { ok: false, error: new RangeTooLargeError(it.span, ready.caps.maxLogRange, ready.host) }, ready.host);
          continue;
        }
        const g = groups.get(ready) ?? [];
        g.push(it);
        groups.set(ready, g);
      }
      if (groups.size > 0) {
        await Promise.all([...groups].map(([ep, its]) => sendGroup(ep, its, fatal)));
        if (fatal.e) throw fatal.e;
      } else if (waitUntil < Infinity) {
        await o.sleep(Math.max(1, waitUntil - o.now()));
      }
    }
    const failed = items.find((it) => it.out === null && it.last instanceof TransportError);
    if (failed) throw failed.last as TransportError;
    return items.map((it) => it.out!);
  }

  // head for the cache's finality rule
  let head: number | null = o.head ?? null;
  let headAt = o.head !== undefined ? Infinity : -Infinity;
  async function knownHead(maxPin: number): Promise<number | null> {
    if (head !== null && maxPin <= head - CACHE_FINALITY_DEPTH) return head;
    if (o.head !== undefined) return head;
    if (o.now() - headAt < CACHE_HEAD_REFRESH_MS) return head;
    try {
      const [r] = await route([{ method: 'eth_blockNumber', params: [] }]);
      if (r!.result.ok) { head = Number(BigInt(r!.result.result as string)); headAt = o.now(); }
    } catch { /* no head: nothing is cached this time */ }
    return head;
  }

  const batch = async (calls: readonly RpcCall[]): Promise<RpcResult[]> => {
    legacy.calls += calls.length;
    const out = new Array<RpcResult>(calls.length);
    const send: { i: number; cache: boolean }[] = [];
    if (o.cache) {
      const pins = calls.map(cacheablePin);
      const maxPin = pins.reduce<number>((m, p) => (p !== null && p > m ? p : m), -1);
      const h = maxPin >= 0 ? await knownHead(maxPin) : null;
      calls.forEach((call, i) => {
        const pin = pins[i]!;
        if (pin === null || h === null || pin > h - CACHE_FINALITY_DEPTH) { cacheStats.uncacheable++; send.push({ i, cache: false }); return; }
        const hit = o.cache!.get(call);
        if (hit) {
          cacheStats.hits++;
          o.cache!.counters.hits++;
          const ep = byHost.get(hit.host);
          if (ep) ep.counters.cache_hits++; else foreignHits.set(hit.host, (foreignHits.get(hit.host) ?? 0) + 1);
          out[i] = { ok: true, result: hit.result };
          return;
        }
        send.push({ i, cache: true });
      });
    } else {
      calls.forEach((_, i) => send.push({ i, cache: false }));
    }
    if (send.length > 0) {
      const served = await route(send.map((s) => calls[s.i]!));
      served.forEach((s, k) => {
        const { i, cache } = send[k]!;
        out[i] = s.result;
        if (cache && s.result.ok && s.host !== null && cacheableResult(calls[i]!, s.result.result)) {
          cacheStats.misses++;
          o.cache!.counters.misses++;
          const ep = byHost.get(s.host);
          if (ep) ep.counters.cache_misses++;
          o.cache!.put(calls[i]!, s.result.result, s.host);
        } else if (cache) {
          if (s.result.ok) cacheStats.uncacheable++; else cacheStats.errors++;
        }
      });
    }
    return out;
  };

  const request = async (method: string, params: unknown[]): Promise<unknown> => {
    const [r] = await batch([{ method, params }]);
    if (!r!.ok) throw r!.error;
    return r!.result;
  };

  const report = (): RpcReport => {
    const endpoints: EndpointReport[] = o.endpoints.map((e) => ({ host: e.host, ...e.counters }));
    for (const [host, n] of [...foreignHits].sort()) endpoints.push({ host, ...zeroCounters(), cache_hits: n });
    return {
      label: o.label, endpoints, calls: legacy.calls,
      cache: {
        enabled: o.cache !== null, hits: cacheStats.hits, misses: cacheStats.misses, writes: o.cache?.counters.writes ?? 0,
        uncacheable: cacheStats.uncacheable, errors_not_cached: cacheStats.errors, write_errors: o.cache?.counters.write_errors ?? 0,
      },
    };
  };
  const stats = Object.defineProperties(report, {
    posts: { get: () => o.endpoints.reduce((s, e) => s + e.counters.posts, 0), enumerable: true },
    calls: { get: () => legacy.calls, enumerable: true },
    retries: { get: () => o.endpoints.reduce((s, e) => s + e.counters.retries, 0), enumerable: true },
  }) as RpcStats;

  const logEps = o.endpoints.filter((e) => e.caps.logs);
  const maxLogRange = logEps.length ? Math.max(...logEps.map((e) => e.caps.maxLogRange)) : 0;
  const endpoints = () => o.endpoints.map((e) => buildClient({
    label: 'single', url: `endpoint:${e.host}`, endpoints: [e], routes: null, policy: SINGLE_POLICY, cache: null,
    sleep: o.sleep, now: o.now, log: o.log,
  }));
  return { url: o.url, label: o.label, hosts: o.endpoints.map((e) => e.host), maxLogRange, stats, batch, request, endpoints };
}

export function createRpcClient(opts: RpcClientOptions): RpcClient {
  const f: FetchLike = opts.fetch ?? (globalThis.fetch as unknown as FetchLike);
  if (typeof f !== 'function') throw new Error('rpc: no fetch available');
  const sleep = opts.sleep ?? defaultSleep;
  const ep = makeEndpoint({
    url: opts.url, fetch: f, retries: opts.retries ?? RPC_DEFAULTS.retries, baseDelayMs: opts.baseDelayMs ?? RPC_DEFAULTS.baseDelayMs,
    sleep, headers: opts.headers, timeoutMs: opts.timeoutMs ?? RPC_TIMEOUT_MS,
    caps: { maxBatch: opts.maxBatch ?? RPC_DEFAULTS.maxBatch, maxLogRange: opts.maxLogRange ?? Infinity, maxConcurrent: opts.maxConcurrent ?? 1, logs: true },
  });
  return buildClient({
    label: opts.label ?? 'single', url: opts.redactUrl ? redactUrl(opts.url) : opts.url, endpoints: [ep], routes: null,
    policy: SINGLE_POLICY, cache: opts.cache ?? null, head: opts.head, sleep, now: opts.now ?? Date.now, log: opts.log,
  });
}

// ---------------------------------------------------------------------------------------------------------------
// The public pool (measured 2026-10-04 from this container, NODE_USE_ENV_PROXY=1)
// ---------------------------------------------------------------------------------------------------------------

export interface EndpointSpec extends EndpointCaps { url: string; note: string }

export const PUBLIC_ENDPOINTS_MEASURED_ON = '2026-10-04';

/**
 * Public archive endpoints and their limits, measured 2026-10-04 with live probes (Morpho Blue market(id) eth_call at
 * block 25,829,822; eth_getLogs on Morpho Blue CreateMarket over spans ending at head ≈ 26,120,022; all-Transfer
 * eth_getLogs over 1,000 blocks; eth_getBlockByNumber / eth_getCode at 15,000,000 and 25,829,822). Limits change
 * without notice: re-probe before trusting them, and the pool fails over when they are wrong.
 */
export const PUBLIC_ENDPOINTS: readonly EndpointSpec[] = [
  {
    url: 'https://rpc.mevblocker.io', maxBatch: 100, maxLogRange: 100_000, maxConcurrent: 4, logs: true,
    note: 'archive OK. Batches of 2…200 eth_call all answered (5 parallel batches of 100 in 1.3 s); maxBatch 100 is the ' +
      'margin. eth_getLogs 100k-block spans answered every time; 150k…2M answered intermittently, else -32603 "service ' +
      'temporarily unavailable". Volume cap: -32005 "query returned more than 10000 results. Try with this block range [a, b]".',
  },
  {
    url: 'https://mainnet.gateway.tenderly.co', maxBatch: 1, maxLogRange: 1_000_000, maxConcurrent: 16, logs: true,
    note: 'archive OK. Batches of ≤ 10 answer when idle but a batch right after other traffic gets HTTP 429 ' +
      '{-32005 "rate limit exceeded"}, so never batch; 40 parallel single calls answered (0.8 s). eth_getLogs with a topic ' +
      'filter answered spans of 1M, 2M and 5M blocks; maxLogRange 1M is the margin. Volume cap: -32602 "invalid params" ' +
      'with data "Query returned more than 20000 results. Try with this block range [a, b]".',
  },
  {
    url: 'https://eth.drpc.org', maxBatch: 3, maxLogRange: 10_000, maxConcurrent: 4, logs: false,
    note: 'archive eth_call / eth_getBlockByNumber / eth_getCode OK. Batch > 3 → HTTP 500, code 31 "Batch of more than 3 ' +
      'requests are not allowed on free plan". eth_getLogs: a 10-block span near head answered; a 1,000-block span → HTTP 400 ' +
      'code 35 "ranges over 10000 blocks are not supported on free plan"; any span at 25,829,822 or 20,000,000 → code 27 ' +
      '"Unknown state". So drpc serves no archive logs today (logs: false); maxLogRange 10,000 is its documented free cap.',
  },
];

/** Method routing (hosts in preference order): getLogs → tenderly (1M span) first; everything else, batched eth_call included → mevblocker (batch 100) first. */
export const PUBLIC_ROUTES: Readonly<Record<string, readonly string[]>> = {
  eth_getLogs: ['mainnet.gateway.tenderly.co', 'rpc.mevblocker.io'],
  '*': ['rpc.mevblocker.io', 'mainnet.gateway.tenderly.co', 'eth.drpc.org'],
};

export interface PoolOptions {
  fetch?: FetchLike;
  sleep?: (ms: number) => Promise<void>;
  now?: () => number;
  endpoints?: readonly EndpointSpec[];
  routes?: Readonly<Record<string, readonly string[]>>;
  policy?: Partial<PoolPolicy>;
  cache?: RpcCache | null;
  head?: number;
  timeoutMs?: number;
  log?: (msg: string) => void;
}

export function createPublicPool(o: PoolOptions = {}): RpcClient {
  const f: FetchLike = o.fetch ?? (globalThis.fetch as unknown as FetchLike);
  if (typeof f !== 'function') throw new Error('rpc: no fetch available');
  const sleep = o.sleep ?? defaultSleep;
  const specs = o.endpoints ?? PUBLIC_ENDPOINTS;
  const endpoints = specs.map((s) => makeEndpoint({
    url: s.url, fetch: f, retries: 0, baseDelayMs: 0, sleep, timeoutMs: o.timeoutMs ?? RPC_TIMEOUT_MS,
    caps: { maxBatch: s.maxBatch, maxLogRange: s.maxLogRange, maxConcurrent: s.maxConcurrent, logs: s.logs },
  }));
  return buildClient({
    label: 'public_pool', url: 'public_pool', endpoints, routes: o.routes ?? PUBLIC_ROUTES, policy: { ...POOL_POLICY, ...(o.policy ?? {}) },
    cache: o.cache ?? null, head: o.head, sleep, now: o.now ?? Date.now, log: o.log,
  });
}

/** Keyed endpoint defaults (a choice; providers differ): batches of 50, 4 concurrent POSTs, no pre-split of getLogs. */
export const KEYED_DEFAULTS = { maxBatch: 50, maxConcurrent: 4 } as const;

export interface ClientFromEnvOptions extends Omit<PoolOptions, 'cache'> {
  /** false disables the response cache (also env RCD_RPC_CACHE=0|off). Default: on, at defaultRpcCacheDir(env). */
  cache?: false | RpcCache;
  cacheDir?: string;
  maxBatch?: number;
  maxConcurrent?: number;
  maxLogRange?: number;
  retries?: number;
  baseDelayMs?: number;
}

/**
 * env FORK_URL (or RECORDER_RPC_URL) → one keyed endpoint, label 'keyed', `url` = scheme://host. Otherwise the public
 * pool. The keyed URL is never logged or reported; only its host.
 */
export function clientFromEnv(env: Record<string, string | undefined> = process.env, extra: ClientFromEnvOptions = {}): RpcClient {
  const off = extra.cache === false || env.RCD_RPC_CACHE === '0' || env.RCD_RPC_CACHE === 'off';
  const cache = off ? null : (extra.cache || createRpcCache(extra.cacheDir ?? defaultRpcCacheDir(env)));
  const keyed = env.FORK_URL && env.FORK_URL.length > 0 ? env.FORK_URL : env.RECORDER_RPC_URL && env.RECORDER_RPC_URL.length > 0 ? env.RECORDER_RPC_URL : null;
  if (keyed) {
    extra.log?.(`rpc: keyed endpoint ${hostOf(keyed)} (from ${env.FORK_URL ? 'FORK_URL' : 'RECORDER_RPC_URL'})`);
    return createRpcClient({
      url: keyed, fetch: extra.fetch, sleep: extra.sleep, now: extra.now, head: extra.head, timeoutMs: extra.timeoutMs, log: extra.log,
      maxBatch: extra.maxBatch ?? KEYED_DEFAULTS.maxBatch, maxConcurrent: extra.maxConcurrent ?? KEYED_DEFAULTS.maxConcurrent,
      maxLogRange: extra.maxLogRange, retries: extra.retries, baseDelayMs: extra.baseDelayMs,
      cache, label: 'keyed', redactUrl: true,
    });
  }
  extra.log?.(`rpc: public pool (${(extra.endpoints ?? PUBLIC_ENDPOINTS).map((e) => hostOf(e.url)).join(', ')})`);
  return createPublicPool({ ...extra, cache });
}

/** "keyed: host" / "public_pool: a, b, c" — safe to print. */
export function describeClient(c: RpcClient): string {
  return `${c.label}: ${c.hosts.join(', ')}`;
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

/** Runtime bytecode at a block ('0x' = no contract). */
export async function getCode(c: RpcClient, address: string, block: BlockTag): Promise<string> {
  return (await c.request('eth_getCode', [address, blockTag(block)])) as string;
}

export interface BlockHeader { number: number; timestamp: number }
export interface BlockHeaderFull extends BlockHeader { hash: string; parentHash: string }

export async function getBlock(c: RpcClient, block: BlockTag): Promise<BlockHeader> {
  const b = (await c.request('eth_getBlockByNumber', [blockTag(block), false])) as { number: string; timestamp: string } | null;
  if (!b) throw new Error(`rpc: block ${String(block)} not found`);
  return { number: hexToNumber(b.number), timestamp: hexToNumber(b.timestamp) };
}

/** Headers with hash and parentHash for many blocks; a missing block maps to null. */
export async function getBlockHeaders(c: RpcClient, blocks: readonly number[]): Promise<Map<number, BlockHeaderFull | null>> {
  const uniq = [...new Set(blocks)];
  const res = await c.batch(uniq.map((b) => ({ method: 'eth_getBlockByNumber', params: [blockTag(b), false] })));
  const out = new Map<number, BlockHeaderFull | null>();
  res.forEach((r, i) => {
    if (!r.ok) throw r.error;
    const b = r.result as { number: string; timestamp: string; hash?: string; parentHash?: string } | null;
    out.set(uniq[i]!, b ? { number: hexToNumber(b.number), timestamp: hexToNumber(b.timestamp), hash: String(b.hash ?? '').toLowerCase(), parentHash: String(b.parentHash ?? '').toLowerCase() } : null);
  });
  return out;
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

const sortLogs = (res: readonly Log[]) =>
  [...res].sort((a, b) => hexToNumber(a.blockNumber) - hexToNumber(b.blockNumber) || hexToNumber(a.logIndex) - hexToNumber(b.logIndex));

/** The split the provider suggests ("Try with this block range [0xa, 0xb]" with a = from), else null. */
function hintedSplit(e: unknown, from: number, to: number): number | null {
  const m = /\[\s*0x([0-9a-f]+)\s*,\s*0x([0-9a-f]+)\s*\]/i.exec(errorText(e));
  if (!m) return null;
  const a = parseInt(m[1]!, 16);
  const b = parseInt(m[2]!, 16);
  return a === from && b >= from && b < to ? b : null;
}

async function getLogsRange(c: RpcClient, filter: LogFilter, onSplit?: (from: number, to: number) => void): Promise<Log[]> {
  if (filter.toBlock < filter.fromBlock) return [];
  try {
    const res = (await c.request('eth_getLogs', [{
      address: filter.address, topics: filter.topics, fromBlock: blockTag(filter.fromBlock), toBlock: blockTag(filter.toBlock),
    }])) as Log[];
    return sortLogs(res);
  } catch (e) {
    if (!isLogSplitError(e) || filter.toBlock === filter.fromBlock) throw e;
    onSplit?.(filter.fromBlock, filter.toBlock);
    const span = filter.toBlock - filter.fromBlock + 1;
    if (e instanceof RangeTooLargeError && e.maxRange >= 1 && e.maxRange < span) {
      // re-chunk to the limit of the endpoint that would serve it
      const out: Log[] = [];
      for (let a = filter.fromBlock; a <= filter.toBlock; a += e.maxRange) {
        out.push(...(await getLogsRange(c, { ...filter, fromBlock: a, toBlock: Math.min(filter.toBlock, a + e.maxRange - 1) }, onSplit)));
      }
      return out;
    }
    const mid = hintedSplit(e, filter.fromBlock, filter.toBlock) ?? Math.floor((filter.fromBlock + filter.toBlock) / 2);
    const left = await getLogsRange(c, { ...filter, toBlock: mid }, onSplit);
    const right = await getLogsRange(c, { ...filter, fromBlock: mid + 1 }, onSplit);
    return [...left, ...right];
  }
}

/**
 * eth_getLogs over [fromBlock, toBlock]. Splits the range into windows of the client's maxLogRange first; then, per
 * window, splits again when the endpoint refuses (isLogSplitError): at the provider's hinted block when it gives one,
 * else in halves; to the serving endpoint's limit on RangeTooLargeError. A single block that still fails rethrows.
 * Logs come back sorted by (block, logIndex). `onSplit` sees every refused range.
 */
export async function getLogs(c: RpcClient, filter: LogFilter, onSplit?: (from: number, to: number) => void): Promise<Log[]> {
  if (filter.toBlock < filter.fromBlock) return [];
  const limit = Number.isFinite(c.maxLogRange) && c.maxLogRange >= 1 ? c.maxLogRange : Infinity;
  if (limit === Infinity || filter.toBlock - filter.fromBlock + 1 <= limit) return getLogsRange(c, filter, onSplit);
  const out: Log[] = [];
  for (let a = filter.fromBlock; a <= filter.toBlock; a += limit) {
    out.push(...(await getLogsRange(c, { ...filter, fromBlock: a, toBlock: Math.min(filter.toBlock, a + limit - 1) }, onSplit)));
  }
  return out;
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
