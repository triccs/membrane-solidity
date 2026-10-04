// The persistent RPC response cache (rpc.ts createRpcCache): content-addressed keys over canonical params, block-pinned
// requests only (never 'latest', never within CACHE_FINALITY_DEPTH of the head, never an error), per-endpoint
// provenance counters. Each test uses its own temp directory. No network.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { gunzipSync } from 'node:zlib';
import {
  CACHE_FINALITY_DEPTH, cacheablePin, canonicalJson, clientFromEnv, createPublicPool, createRpcCache, createRpcClient, ethCall, getBlockNumber,
  getBlockTimestamps, getLogs, hostOf, PUBLIC_ENDPOINTS, rpcCacheKey,
} from '../src/sources/rpc.ts';
import { createMockNetwork, createMockRpc, filterLogs } from '../src/sources/rpcMock.ts';
import { encodeAbi } from '../src/sources/abi.ts';

const tmp = () => mkdtempSync(join(tmpdir(), 'rcd-rpc-cache-'));
const files = (dir: string) => readdirSync(dir, { recursive: true }).map(String).filter((f) => f.endsWith('.json.gz'));
const A = '0x00000000000000000000000000000000000000aa';
const HEAD = 1_000;
const word = (n: bigint) => encodeAbi(['uint256'], [n]);

test('rpcCacheKey: canonical over key order and hex case; differs by block, method and params', () => {
  const a = rpcCacheKey('eth_call', [{ to: '0xAbCd000000000000000000000000000000000001', data: '0x70A08231' }, '0x10']);
  const b = rpcCacheKey('eth_call', [{ data: '0x70a08231', to: '0xabcd000000000000000000000000000000000001' }, '0x10']);
  assert.equal(a, b);
  assert.match(a, /^[0-9a-f]{64}$/);
  assert.notEqual(a, rpcCacheKey('eth_call', [{ to: '0xabcd000000000000000000000000000000000001', data: '0x70a08231' }, '0x11']));
  assert.notEqual(a, rpcCacheKey('eth_getCode', [{ to: '0xabcd000000000000000000000000000000000001', data: '0x70a08231' }, '0x10']));
  // undefined fields drop out (getLogs without address); null topics stay
  assert.equal(canonicalJson([{ address: undefined, topics: ['0xAA', null], fromBlock: '0x1' }]), '[{"fromBlock":"0x1","topics":["0xaa",null]}]');
});

test('cacheablePin: numeric blocks only; tags, hashes and other methods are not cacheable', () => {
  const call = (method: string, params: unknown[]) => cacheablePin({ method, params });
  assert.equal(call('eth_call', [{ to: A, data: '0x' }, '0x64']), 100);
  assert.equal(call('eth_call', [{ to: A, data: '0x' }, 'latest']), null);
  assert.equal(call('eth_call', [{ to: A, data: '0x' }, 'finalized']), null);
  assert.equal(call('eth_call', [{ to: A, data: '0x' }, { blockHash: '0x' + '11'.repeat(32) }]), null);
  assert.equal(call('eth_getCode', [A, '0x10']), 16);
  assert.equal(call('eth_getCode', [A, 'latest']), null);
  assert.equal(call('eth_getBlockByNumber', ['0x20', false]), 32);
  assert.equal(call('eth_getBlockByNumber', ['latest', false]), null);
  assert.equal(call('eth_getLogs', [{ fromBlock: '0x10', toBlock: '0x20' }]), 32);
  assert.equal(call('eth_getLogs', [{ fromBlock: '0x10', toBlock: 'latest' }]), null);
  assert.equal(call('eth_getLogs', [{ blockHash: '0x' + '11'.repeat(32) }]), null);
  assert.equal(call('eth_blockNumber', []), null);
  assert.equal(call('eth_getBalance', [A, '0x10']), null);
});

function cachedClient(dir: string, chain: Parameters<typeof createMockRpc>[0] = {}) {
  const m = createMockRpc({ latest: HEAD, blockTimestamp: (n) => n * 12, call: (_t, data) => word(BigInt(data.length)), ...chain });
  const c = createRpcClient({ url: 'mock://node', fetch: m.fetch, cache: createRpcCache(dir), head: HEAD });
  return { m, c };
}

test('eth_call at a finalized block: miss, then a hit with no request; a second client on the same dir hits too', async () => {
  const dir = tmp();
  const { m, c } = cachedClient(dir);
  const old = HEAD - CACHE_FINALITY_DEPTH;
  const v1 = await ethCall(c, { to: A, data: '0x1234' }, old);
  assert.equal(m.posts(), 1);
  const v2 = await ethCall(c, { to: A, data: '0x1234' }, old);
  assert.equal(v2, v1);
  assert.equal(m.posts(), 1);
  assert.equal(files(dir).length, 1);
  const entry = JSON.parse(gunzipSync(readFileSync(join(dir, files(dir)[0]!))).toString('utf8'));
  assert.equal(entry.host, 'node');
  assert.equal(entry.method, 'eth_call');
  const { m: m2, c: c2 } = cachedClient(dir);
  assert.equal(await ethCall(c2, { to: A, data: '0x1234' }, old), v1);
  assert.equal(m2.posts(), 0);
  const rep = c.stats();
  assert.deepEqual([rep.cache.hits, rep.cache.misses, rep.cache.writes], [1, 1, 1]);
  assert.deepEqual([rep.endpoints[0]!.cache_hits, rep.endpoints[0]!.cache_misses, rep.endpoints[0]!.requests], [1, 1, 1]);
});

test('never cached: "latest", blocks within the finality depth, errors, null blocks', async () => {
  const dir = tmp();
  const { m, c } = cachedClient(dir, {
    call: (_t, data, block) => (data === '0xdead' ? { error: { code: 3, message: 'execution reverted' } } : word(BigInt(block === 'latest' ? 7 : block))),
  });
  for (let i = 0; i < 2; i++) await ethCall(c, { to: A, data: '0x01' }, 'latest');
  for (let i = 0; i < 2; i++) await ethCall(c, { to: A, data: '0x01' }, HEAD - CACHE_FINALITY_DEPTH + 1);
  for (let i = 0; i < 2; i++) await assert.rejects(ethCall(c, { to: A, data: '0xdead' }, 10));
  for (let i = 0; i < 2; i++) assert.equal(await c.request('eth_getBlockByNumber', ['0x' + (HEAD + 5).toString(16), false]), null);
  assert.equal(m.posts(), 8);
  assert.equal(files(dir).length, 0);
  const rep = c.stats();
  assert.equal(rep.cache.hits, 0);
  assert.equal(rep.cache.errors_not_cached, 2);
  assert.ok(rep.cache.uncacheable >= 6);
});

test('getLogs and block headers at finalized blocks are cached; a range reaching the recent head is not', async () => {
  const dir = tmp();
  const logs = [{ address: A, topics: ['0x' + '22'.repeat(32)], data: '0x', blockNumber: 50, logIndex: 0 }];
  const { m, c } = cachedClient(dir, { logs: (f) => filterLogs(logs, f) });
  for (let i = 0; i < 2; i++) assert.equal((await getLogs(c, { address: A, fromBlock: 1, toBlock: 100 })).length, 1);
  for (let i = 0; i < 2; i++) await getLogs(c, { address: A, fromBlock: 1, toBlock: HEAD });
  for (let i = 0; i < 2; i++) assert.deepEqual([...(await getBlockTimestamps(c, [10, 20]))], [[10, 120], [20, 240]]);
  // getLogs 1 + recent 2 + headers 1 (one batch POST, then two hits)
  assert.equal(m.posts(), 4);
  assert.equal(files(dir).length, 3);
});

test('the head is read lazily (eth_blockNumber once) when not given', async () => {
  const dir = tmp();
  const m = createMockRpc({ latest: HEAD, call: () => word(1n) });
  const c = createRpcClient({ url: 'mock://node', fetch: m.fetch, cache: createRpcCache(dir) });
  await ethCall(c, { to: A, data: '0x01' }, 100);
  await ethCall(c, { to: A, data: '0x02' }, 100);
  await ethCall(c, { to: A, data: '0x01' }, 100);
  assert.deepEqual(m.requests.map((r) => r.method), ['eth_blockNumber', 'eth_call', 'eth_call']);
  // 'latest' alone needs no head
  const m2 = createMockRpc({ latest: HEAD, call: () => word(1n) });
  const c2 = createRpcClient({ url: 'mock://node', fetch: m2.fetch, cache: createRpcCache(tmp()) });
  await getBlockNumber(c2);
  await ethCall(c2, { to: A, data: '0x01' }, 'latest');
  assert.deepEqual(m2.requests.map((r) => r.method), ['eth_blockNumber', 'eth_call']);
});

test('a corrupt or mismatched cache file is a miss and is rewritten', async () => {
  const dir = tmp();
  const { m, c } = cachedClient(dir);
  await ethCall(c, { to: A, data: '0x1234' }, 10);
  const f = join(dir, files(dir)[0]!);
  writeFileSync(f, 'not gzip');
  await ethCall(c, { to: A, data: '0x1234' }, 10);
  assert.equal(m.posts(), 2);
  await ethCall(c, { to: A, data: '0x1234' }, 10);
  assert.equal(m.posts(), 2);
});

test('pool + cache: hits are attributed to the host that served the entry; clientFromEnv honours cache:false and RCD_RPC_CACHE=off', async () => {
  const dir = tmp();
  const handles = Object.fromEntries(PUBLIC_ENDPOINTS.map((e) => [hostOf(e.url), createMockRpc({ latest: HEAD, call: () => word(9n) })]));
  const specs = PUBLIC_ENDPOINTS.map((e) => ({ ...e, url: 'mock://' + hostOf(e.url) }));
  const fetch = createMockNetwork(handles);
  const p1 = createPublicPool({ fetch, endpoints: specs, cache: createRpcCache(dir), head: HEAD });
  await ethCall(p1, { to: A, data: '0x01' }, 10);
  const p2 = createPublicPool({ fetch, endpoints: specs, cache: createRpcCache(dir), head: HEAD });
  await ethCall(p2, { to: A, data: '0x01' }, 10);
  const r2 = p2.stats();
  assert.equal(r2.endpoints.find((e) => e.host === 'rpc.mevblocker.io')!.cache_hits, 1);
  assert.equal(r2.endpoints.reduce((s, e) => s + e.requests, 0), 0);
  // a keyed client reading a pool-written entry reports the original host as a separate row
  const km = createMockRpc({ latest: HEAD });
  const k = clientFromEnv({ FORK_URL: 'https://keyed.invalid/KEY123456789012' }, { fetch: km.fetch, cacheDir: dir, head: HEAD });
  await ethCall(k, { to: A, data: '0x01' }, 10);
  assert.equal(km.posts(), 0);
  assert.deepEqual(k.stats().endpoints.map((e) => [e.host, e.cache_hits]), [['keyed.invalid', 0], ['rpc.mevblocker.io', 1]]);
  const off1 = clientFromEnv({}, { fetch, endpoints: specs, cache: false });
  const off2 = clientFromEnv({ RCD_RPC_CACHE: 'off' }, { fetch, endpoints: specs, cacheDir: dir });
  for (const c of [off1, off2]) {
    await ethCall(c, { to: A, data: '0x01' }, 10);
    assert.equal(c.stats().cache.enabled, false);
  }
});
