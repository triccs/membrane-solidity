// The public pool (rpc.ts createPublicPool / clientFromEnv without a key) against three mock endpoints that carry the
// real hosts and the limits measured on 2026-10-04 (PUBLIC_ENDPOINTS). Routing, failover, cooldown, range splitting,
// non-JSON bodies and URL redaction. No network.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  createPublicPool, createRpcClient, ethCall, ethCallBatch, getBlockNumber, getLogs, hostOf, NonJsonResponseError, PUBLIC_ENDPOINTS,
  PUBLIC_ROUTES, RangeTooLargeError, RpcError, TransportError, classifyFailure, isLogSplitError, type EndpointSpec, type FetchLike,
} from '../src/sources/rpc.ts';
import { createMockNetwork, createMockRpc, filterLogs, PROXY_REFUSAL, TENDERLY_RATE_LIMIT, type MockChain, type MockLog, type MockOptions } from '../src/sources/rpcMock.ts';
import { encodeAbi } from '../src/sources/abi.ts';

const MEV = 'rpc.mevblocker.io';
const TEN = 'mainnet.gateway.tenderly.co';
const DRPC = 'eth.drpc.org';
const SPECS: EndpointSpec[] = PUBLIC_ENDPOINTS.map((e) => ({ ...e, url: 'mock://' + hostOf(e.url) }));

function clock() {
  let t = 1_000_000;
  const sleeps: number[] = [];
  return { now: () => t, sleep: async (ms: number) => { sleeps.push(ms); t += ms; }, advance: (ms: number) => { t += ms; }, sleeps };
}

const word = (n: bigint) => encodeAbi(['uint256'], [n]);
const callChain: MockChain = { latest: 30_000_000, call: (_to, data) => word(BigInt('0x' + (data.slice(2) || '0'))), blockTimestamp: (n) => n * 12 };

function net(opts: Partial<Record<'mev' | 'ten' | 'drpc', MockOptions>> = {}, chain: MockChain = callChain) {
  const mev = createMockRpc(chain, opts.mev);
  const ten = createMockRpc(chain, { maxBatch: 1, ...opts.ten });
  const drpc = createMockRpc(chain, { maxBatch: 3, batchRejection: { status: 500, body: '[{"id":1,"jsonrpc":"2.0","error":{"code":31,"message":"Batch of more than 3 requests are not allowed on free plan"}}]' }, ...opts.drpc });
  const fetch = createMockNetwork({ [MEV]: mev, [TEN]: ten, [DRPC]: drpc });
  return { mev, ten, drpc, fetch };
}

function pool(fetch: FetchLike, k = clock(), extra: { log?: (m: string) => void } = {}) {
  return createPublicPool({ fetch, endpoints: SPECS, sleep: k.sleep, now: k.now, log: extra.log });
}

const reqs = (n: number) => Array.from({ length: n }, (_, i) => ({ to: '0x00000000000000000000000000000000000000aa', data: '0x' + (i + 1).toString(16).padStart(8, '0') }));

test('measured limits are recorded: routes and caps as probed on 2026-10-04', () => {
  const by = Object.fromEntries(PUBLIC_ENDPOINTS.map((e) => [hostOf(e.url), e]));
  assert.deepEqual([by[MEV]!.maxBatch, by[TEN]!.maxBatch, by[DRPC]!.maxBatch], [100, 1, 3]);
  assert.deepEqual([by[MEV]!.maxLogRange, by[TEN]!.maxLogRange, by[DRPC]!.maxLogRange], [100_000, 1_000_000, 10_000]);
  assert.equal(by[DRPC]!.logs, false); // archive getLogs refused by drpc on the probe day
  assert.deepEqual(PUBLIC_ROUTES.eth_getLogs, [TEN, MEV]);
  assert.deepEqual(PUBLIC_ROUTES['*'], [MEV, TEN, DRPC]);
});

test('routing: batched eth_call goes to mevblocker in batches of 100; getLogs goes to tenderly; drpc idle', async () => {
  const n = net({}, { ...callChain, logs: () => [] });
  const c = pool(n.fetch);
  const res = await ethCallBatch(c, reqs(250), 25_000_000);
  res.forEach((r, i) => { assert.ok(r.ok); assert.equal(BigInt(r.result as string), BigInt(i + 1)); });
  assert.deepEqual(n.mev.postSizes, [100, 100, 50]);
  await getLogs(c, { address: '0x00000000000000000000000000000000000000aa', fromBlock: 20_000_000, toBlock: 20_500_000 });
  assert.deepEqual(n.ten.requests.map((r) => r.method), ['eth_getLogs']);
  assert.equal(n.drpc.posts(), 0);
  const rep = c.stats();
  assert.equal(rep.label, 'public_pool');
  assert.deepEqual(rep.endpoints.map((e) => [e.host, e.requests]), [[MEV, 250], [TEN, 1], [DRPC, 0]]);
  assert.equal(c.stats.posts, 4);
  assert.equal(c.maxLogRange, 1_000_000);
});

test('failover: HTTP 429 on mevblocker moves the batch to tenderly as single calls and cools mevblocker', async () => {
  const k = clock();
  const logs: string[] = [];
  const n = net({ mev: { failPost: (p) => (p === 0 ? TENDERLY_RATE_LIMIT : null) } });
  const c = pool(n.fetch, k, { log: (m) => logs.push(m) });
  const res = await ethCallBatch(c, reqs(5), 25_000_000);
  assert.ok(res.every((r) => r.ok));
  assert.equal(n.mev.posts(), 1);
  assert.deepEqual(n.ten.postSizes, [1, 1, 1, 1, 1]); // never batched on tenderly
  const mevRep = c.stats().endpoints.find((e) => e.host === MEV)!;
  assert.equal(mevRep.cooldowns, 1);
  assert.equal(mevRep.failovers, 5);
  assert.ok(logs.some((l) => l.includes(MEV) && l.includes('cooling')));
  assert.ok(!logs.some((l) => l.includes('mock://')), 'logs carry hosts, not URLs');
  // still cooling: the next call skips mevblocker
  await ethCall(c, reqs(1)[0]!, 25_000_000);
  assert.equal(n.mev.posts(), 1);
  // after the cooldown, mevblocker serves again
  k.advance(60_000);
  await ethCall(c, reqs(1)[0]!, 25_000_000);
  assert.equal(n.mev.posts(), 2);
});

test('failover: one item rate-limited inside a mevblocker batch is re-sent to tenderly; reverts are not failed over', async () => {
  const n = net({
    mev: { itemError: (r) => ((r.params[0] as { data: string }).data.endsWith('03') ? { code: -32005, message: 'rate limit exceeded' } : null) },
  }, {
    ...callChain,
    call: (_to, data) => (data.endsWith('04') ? { error: { code: 3, message: 'execution reverted' } } : word(BigInt('0x' + data.slice(2)))),
  });
  const c = pool(n.fetch);
  const res = await ethCallBatch(c, reqs(5), 25_000_000);
  assert.ok(res[2]!.ok && BigInt(res[2]!.result as string) === 3n);
  assert.ok(!res[3]!.ok && res[3]!.error.code === 3);
  assert.equal(n.ten.requests.length, 1); // only the rate-limited item; the revert stayed final
});

test('failover: a 4xx carrying a JSON-RPC error (mevblocker "Unknown block") is an answer; the pool tries tenderly', async () => {
  const n = net({ mev: { failPost: () => ({ status: 400, body: '{"jsonrpc":"2.0","id":1,"error":{"code":3,"message":"Unknown block"}}' }) } });
  const c = pool(n.fetch);
  // the mock answers every POST with id 1; a single call gets id 1 on a fresh endpoint
  const v = await ethCall(c, reqs(1)[0]!, 25_000_000);
  assert.equal(BigInt(v), 1n);
  assert.equal(n.mev.posts(), 1);
  assert.equal(n.ten.posts(), 1);
  assert.equal(c.stats().endpoints.find((e) => e.host === MEV)!.cooldowns, 0); // capability, not a rate limit
});

test('failover: every endpoint failing transiently → rounds with backoff, then the TransportError is thrown', async () => {
  const k = clock();
  const fail = { failPost: () => ({ status: 503, body: '<html>503 Service Unavailable</html>' }) };
  const n = net({ mev: fail, ten: fail, drpc: fail });
  const c = pool(n.fetch, k);
  await assert.rejects(getBlockNumber(c), (e: unknown) => e instanceof TransportError && e.status === 503);
  // 1 + 3 rounds over 3 endpoints
  assert.equal(n.mev.posts() + n.ten.posts() + n.drpc.posts(), 12);
  assert.ok(k.sleeps.length >= 3);
});

test('non-JSON: the proxy refusal stops at once and names NODE_USE_ENV_PROXY=1; an HTML 502 fails over', async () => {
  const n = net({ mev: { failPost: () => PROXY_REFUSAL } });
  const c = pool(n.fetch);
  await assert.rejects(getBlockNumber(c), (e: unknown) => e instanceof NonJsonResponseError && e.proxyRefusal && /NODE_USE_ENV_PROXY=1/.test(e.message));
  assert.equal(n.ten.posts() + n.drpc.posts(), 0);
  const n2 = net({ mev: { failPost: () => ({ status: 502, body: '<html>Bad Gateway</html>' }) } });
  const c2 = pool(n2.fetch);
  assert.equal(await getBlockNumber(c2), 30_000_000);
  assert.equal(n2.ten.posts(), 1);
  // a single client throws the same error type with the hint
  const m = createMockRpc({}, { failPost: () => PROXY_REFUSAL });
  const s = createRpcClient({ url: 'https://rpc.example.invalid', fetch: m.fetch, retries: 3, sleep: async () => {} });
  await assert.rejects(getBlockNumber(s), /non-JSON body.*NODE_USE_ENV_PROXY=1/s);
  assert.equal(m.posts(), 1); // not retried
});

function logChain(all: MockLog[]): MockChain {
  return { ...callChain, logs: (f) => filterLogs(all, f) };
}
const AA = '0x00000000000000000000000000000000000000aa';
const mkLogs = (blocks: number[]) => blocks.map((b, i) => ({ address: AA, topics: ['0x' + '11'.repeat(32)], data: '0x', blockNumber: b, logIndex: i % 3 }));

test('getLogs: pre-splits to the 1M-block tenderly limit', async () => {
  const all = mkLogs([18_000_000, 18_999_999, 19_000_000, 20_400_000]);
  const n = net({}, logChain(all));
  const c = pool(n.fetch);
  const logs = await getLogs(c, { address: AA, fromBlock: 18_000_000, toBlock: 20_500_000 });
  assert.equal(logs.length, 4);
  const spans = n.ten.requests.map((r) => {
    const f = r.params[0] as { fromBlock: string; toBlock: string };
    return [Number(BigInt(f.fromBlock)), Number(BigInt(f.toBlock))];
  });
  assert.deepEqual(spans, [[18_000_000, 18_999_999], [19_000_000, 19_999_999], [20_000_000, 20_500_000]]);
});

test('getLogs: tenderly unavailable → mevblocker serves, re-chunked to its 100k limit; every log once, sorted', async () => {
  const blocks = Array.from({ length: 30 }, (_, i) => 20_000_000 + i * 16_661);
  const all = mkLogs(blocks);
  const n = net({ ten: { itemError: () => ({ code: -32603, message: 'service temporarily unavailable' }) } }, logChain(all));
  const c = pool(n.fetch);
  const splits: [number, number][] = [];
  const logs = await getLogs(c, { address: AA, fromBlock: 20_000_000, toBlock: 20_499_999 }, (a, b) => splits.push([a, b]));
  assert.deepEqual(logs.map((l) => Number(BigInt(l.blockNumber))), blocks);
  assert.deepEqual(splits[0], [20_000_000, 20_499_999]);
  const mevSpans = n.mev.requests.filter((r) => r.method === 'eth_getLogs').map((r) => {
    const f = r.params[0] as { fromBlock: string; toBlock: string };
    return Number(BigInt(f.toBlock)) - Number(BigInt(f.fromBlock)) + 1;
  });
  assert.ok(mevSpans.length === 5 && mevSpans.every((s) => s <= 100_000), JSON.stringify(mevSpans));
  assert.equal(n.drpc.posts(), 0); // drpc serves no archive logs
});

test('getLogs: "too many results" (tenderly -32602 with data) splits at the hinted block and is not failed over', async () => {
  const blocks = Array.from({ length: 40 }, (_, i) => 1_000 + i * 5);
  const all = mkLogs(blocks);
  const hinted = (f: { fromBlock: number; toBlock: number }) => ({
    code: -32602, message: 'invalid params',
    data: `Query returned more than 10 results. Try with this block range [0x${f.fromBlock.toString(16)}, 0x${(f.fromBlock + 40).toString(16)}].`,
  });
  const ten = createMockRpc({ logs: (f) => { const h = filterLogs(all, f); return h.length > 10 ? { error: hinted(f) } : h; } });
  const mev = createMockRpc({ logs: (f) => filterLogs(all, f) });
  const drpc = createMockRpc({});
  const c = pool(createMockNetwork({ [MEV]: mev, [TEN]: ten, [DRPC]: drpc }));
  const splits: [number, number][] = [];
  const logs = await getLogs(c, { address: AA, fromBlock: 1_000, toBlock: 1_300 }, (a, b) => splits.push([a, b]));
  assert.equal(logs.length, 40);
  assert.equal(mev.requests.length, 0);
  // the first split takes the provider's hint: [1000, 1040] then [1041, 1300]
  const first = ten.requests[1]!.params[0] as { fromBlock: string; toBlock: string };
  assert.deepEqual([Number(BigInt(first.fromBlock)), Number(BigInt(first.toBlock))], [1_000, 1_040]);
  assert.ok(splits.length >= 2);
});

test('getLogs: a range cap error (drpc-style "ranges over N blocks") fails over first, then splits when no endpoint takes it', async () => {
  const all = mkLogs([500, 9_000, 15_000]);
  const cap = { maxLogRange: 5_000, logRangeError: { code: 35, message: 'ranges over 5000 blocks are not supported on free plan' } };
  const n = net({ ten: cap, mev: cap }, logChain(all));
  const c = pool(n.fetch);
  const logs = await getLogs(c, { address: AA, fromBlock: 1, toBlock: 20_000 });
  assert.equal(logs.length, 3);
  assert.ok(n.mev.requests.length > 0 && n.ten.requests.length > 0);
});

test('RangeTooLargeError: a span above every endpoint limit is refused without a request', async () => {
  const n = net();
  const c = pool(n.fetch);
  await assert.rejects(c.request('eth_getLogs', [{ fromBlock: '0x1', toBlock: '0x' + (3_000_000).toString(16) }]), (e: unknown) => e instanceof RangeTooLargeError && e.maxRange === 1_000_000);
  assert.equal(n.ten.posts() + n.mev.posts(), 0);
});

test('concurrency: no endpoint sees more parallel POSTs than its cap', async () => {
  const inflight = new Map<string, number>();
  const peak = new Map<string, number>();
  const n = net({ mev: { failPost: (p) => (p === 0 ? TENDERLY_RATE_LIMIT : null) } });
  const wrapped: FetchLike = async (url, init) => {
    const h = new URL(url).host;
    inflight.set(h, (inflight.get(h) ?? 0) + 1);
    peak.set(h, Math.max(peak.get(h) ?? 0, inflight.get(h)!));
    await new Promise((r) => setImmediate(r));
    try { return await n.fetch(url, init); } finally { inflight.set(h, inflight.get(h)! - 1); }
  };
  const c = pool(wrapped);
  const res = await ethCallBatch(c, reqs(1_000), 25_000_000);
  assert.ok(res.every((r) => r.ok));
  assert.ok((peak.get(MEV) ?? 0) <= 4);
  assert.ok((peak.get(TEN) ?? 0) <= 16 && (peak.get(TEN) ?? 0) > 1, `tenderly peak ${peak.get(TEN)}`);
});

test('classification: rate limits are never "too many results"; volume errors are final; caps are capability', () => {
  assert.equal(classifyFailure(new RpcError(-32005, 'rate limit exceeded')), 'transient');
  assert.equal(isLogSplitError(new RpcError(-32005, 'rate limit exceeded')), false);
  assert.equal(classifyFailure(new RpcError(-32005, 'query returned more than 10000 results. Try with this block range [0x1, 0x2].')), 'final');
  assert.equal(classifyFailure(new RpcError(-32602, 'invalid params', 'Query returned more than 20000 results')), 'final');
  assert.equal(isLogSplitError(new RpcError(-32602, 'invalid params', 'Query returned more than 20000 results')), true);
  assert.equal(classifyFailure(new RpcError(35, 'ranges over 10000 blocks are not supported on free plan')), 'capability');
  assert.equal(classifyFailure(new RpcError(27, 'Unknown state. First available state is 1')), 'capability');
  assert.equal(classifyFailure(new RpcError(-32603, 'service temporarily unavailable')), 'transient');
  assert.equal(classifyFailure(new RpcError(3, 'execution reverted')), 'final');
  assert.equal(classifyFailure(new RpcError(-32602, 'invalid params')), 'final');
  assert.equal(classifyFailure(new TransportError('x', 429)), 'transient');
  assert.equal(classifyFailure(new TransportError('x', 503)), 'transient');
  assert.equal(classifyFailure(new TransportError('x', null)), 'transient');
  assert.equal(classifyFailure(new TransportError('x', 401)), 'capability');
  assert.equal(classifyFailure(new NonJsonResponseError('h', 403, PROXY_REFUSAL.body)), 'fatal');
});

test('keyed endpoint: the URL key never appears in errors, url, hosts or stats', async () => {
  const KEY = 'sk_live_0123456789abcdef';
  const url = `https://eth.keyed.invalid/v2/${KEY}`;
  const failing: FetchLike = async () => { throw new Error(`connect ECONNREFUSED ${url}`); };
  const c = createRpcClient({ url, fetch: failing, retries: 0, label: 'keyed', redactUrl: true });
  await assert.rejects(getBlockNumber(c), (e: unknown) => e instanceof TransportError && !e.message.includes(KEY) && e.message.includes('<redacted>'));
  assert.equal(c.url, 'https://eth.keyed.invalid');
  assert.ok(!JSON.stringify(c.stats()).includes(KEY));
  const echo: FetchLike = async () => ({ ok: true, status: 200, json: async () => ({}), text: async () => `{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"bad key ${KEY}"}}` });
  const c2 = createRpcClient({ url, fetch: echo, retries: 0, redactUrl: true });
  await assert.rejects(getBlockNumber(c2), (e: unknown) => e instanceof RpcError && !e.message.includes(KEY));
});
