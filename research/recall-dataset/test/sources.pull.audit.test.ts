// Audit 0.2.0 regressions in the pullers (no network: mock chains):
//   D1  a Pendle TWAP / PtTo*Rate leaf on a PT that matured before the block is 'fixed', not a market price;
//   D3  the USDe-family walk follows SY.assetInfo() when the SY's yield token has no asset();
//       a USDe market leaf decides the oracle class even beside an unclassified leaf;
//   D7  the Curve "mid" is the geometric mean of the 1-unit sell and buy prices (the fee cancels);
//   D5  per-table RPC attribution sums the stage reports; D8 the source digest names the puller's code.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { encodeAbi } from '../src/sources/abi.ts';
import { selectorOf } from '../src/sources/keccak.ts';
import { createRpcClient } from '../src/sources/rpc.ts';
import type { RpcReport } from '../src/sources/rpc.ts';
import { createMockRpc } from '../src/sources/rpcMock.ts';
import { sourceDigest, sumReports } from '../src/sources/chainStore.ts';
import { classifyNode, codeAddressConstants, describeFeeds, EXPIRED_PT_CLASS, feedLeaves } from '../src/sources/pull/e1/feeds.ts';
import type { FeedNode } from '../src/sources/pull/e1/feeds.ts';
import { classifyOracle, reachesUsde, underlyingChains } from '../src/sources/pull/e1/morphoE1.ts';
import type { OracleStructure } from '../src/sources/pull/e1/morphoE1.ts';
import { E1_TOKENS } from '../src/sources/pull/e1/config.ts';
import { usdeUsdQuotes } from '../src/sources/pull/e1/curveE1.ts';
import type { CurvePool, DepthContext, DepthPoint } from '../src/sources/pull/e1/curveE1.ts';

const BLOCK = 23_549_570;
const BLOCK_TS = 1_760_126_411;
const a = (n: number): string => '0x' + n.toString(16).padStart(40, '0');

/** A mock chain from a table address → selector → [return types, values]; anything else reverts. */
function mockClient(table: Record<string, Record<string, [string[], unknown[]]>>, code: Record<string, string> = {}) {
  const sel = new Map<string, Map<string, string>>();
  for (const [addr, fns] of Object.entries(table)) {
    const m = new Map<string, string>();
    for (const [sig, [types, vals]] of Object.entries(fns)) m.set(selectorOf(sig), encodeAbi(types, vals as never[]));
    sel.set(addr.toLowerCase(), m);
  }
  const rpc = createMockRpc({
    call(to, data) {
      const h = sel.get(to.toLowerCase())?.get(data.slice(0, 10));
      return h ?? { error: { code: 3, message: 'execution reverted' } };
    },
    code(address) { return code[address.toLowerCase()] ?? '0x6000'; },
    blockTimestamp() { return BLOCK_TS; },
    latest: BLOCK + 10_000,
  });
  return createRpcClient({ url: 'https://mock.invalid', fetch: rpc.fetch, maxBatch: 100 });
}

test('D1: classifyNode — a Pendle TWAP or rate adapter on a matured PT is fixed; before maturity it is a market price', () => {
  const live = { market: a(1), expiry: BLOCK_TS + 1, blockTs: BLOCK_TS };
  const matured = { market: a(1), expiry: BLOCK_TS, blockTs: BLOCK_TS };
  assert.equal(classifyNode('pendle_twap', null, null, live).cls, 'market');
  assert.equal(classifyNode('pendle_twap', null, null, matured).cls, EXPIRED_PT_CLASS);
  assert.equal(classifyNode('pendle_rate_adapter', 'PT eUSDe 29MAY2025 PtToSyRate adapter', null, matured).cls, 'fixed');
  assert.equal(classifyNode('pendle_rate_adapter', 'PT eUSDe 29MAY2025 PtToSyRate adapter', null, null).cls, 'market');
  // a non-Pendle node ignores a maturity
  assert.equal(classifyNode('chainlink_proxy', 'USDe / USD', null, matured).cls, 'market');
});

test('D1: codeAddressConstants reads the PUSH20 immutables of runtime code, skipping other push data', () => {
  const m = '85667e484a32d884010cf16427d90049ccf46e97';
  const o = '9a9fa8338dd5e5b2188006f1cd2ef26d921650c2';
  // PUSH32 whose data contains a 0x73 byte must not be read as a PUSH20
  const code = '0x7f' + '73'.repeat(32) + '73' + o + '6000' + '73' + m + '73' + o + '00';
  assert.deepEqual(codeAddressConstants(code), [`0x${o}`, `0x${m}`]);
});

test('D1: describeFeeds finds a rate adapter\'s Pendle market from its code and classes a matured PT fixed', async () => {
  const adapter = a(0xad);
  const oracle = a(0x0c);
  const maturedMkt = a(0x1a);
  const twap = a(0x2b);
  const liveMkt = a(0x3c);
  const c = mockClient({
    [adapter]: { 'description()': [['string'], ['PT eUSDe 29MAY2025 PtToSyRate adapter']], 'oracle()': [['address'], [oracle]], 'decimals()': [['uint8'], [18n]] },
    [maturedMkt]: { 'expiry()': [['uint256'], [BigInt(BLOCK_TS - 86_400)]], 'readTokens()': [['address', 'address', 'address'], [a(7), a(8), a(9)]] },
    [twap]: { 'description()': [['string'], ['Pendle Chainlink-compatible Oracle']], 'market()': [['address'], [liveMkt]], 'twapDuration()': [['uint32'], [900n]], 'decimals()': [['uint8'], [18n]] },
    [liveMkt]: { 'expiry()': [['uint256'], [BigInt(BLOCK_TS + 86_400)]], 'readTokens()': [['address', 'address', 'address'], [a(7), a(8), a(9)]] },
  }, { [adapter]: '0x73' + oracle.slice(2) + '73' + maturedMkt.slice(2) + '00' });
  const nodes = await describeFeeds(c, [adapter, twap], BLOCK);
  const ad = nodes.get(adapter)!;
  assert.equal(ad.type, 'pendle_rate_adapter');
  assert.equal(ad.pointers.pendle_market, maturedMkt);
  assert.equal(ad.class, 'fixed');
  assert.match(ad.class_reason, /matured/);
  const tw = nodes.get(twap)!;
  assert.equal(tw.type, 'pendle_twap');
  assert.equal(tw.class, 'market');
  assert.equal(tw.params.pendleExpiry, BLOCK_TS + 86_400);
});

test('D3: the USDe walk follows SY.assetInfo() when the yield token has no asset() (PT-tUSDe → tUSDe → USDe)', async () => {
  const pt = a(0x70);
  const sy = a(0x51);
  const tusde = a(0x7e);
  const c = mockClient({
    [pt]: { 'SY()': [['address'], [sy]] },
    [sy]: { 'yieldToken()': [['address'], [tusde]], 'assetInfo()': [['uint8', 'address', 'uint8'], [0n, E1_TOKENS.USDe, 18n]] },
  });
  const ch = (await underlyingChains(c, [pt], BLOCK)).get(pt)!;
  assert.deepEqual(ch.map((x) => x.via), ['self', 'pt_sy_yield_token', 'sy_asset_info']);
  assert.equal(ch[2]!.address, E1_TOKENS.USDe);
  assert.ok(reachesUsde(ch));
});

test('D3: one USDe-family market leaf makes the oracle market_price even beside an unclassified leaf', () => {
  const structs = new Map<string, OracleStructure>([['0xo', {
    address: '0xo', block: BLOCK, type: 'morpho_chainlink_v2', baseVault: null, baseVaultSample: null, quoteVault: null, quoteVaultSample: null,
    baseFeeds: ['0xhyb', '0xusde'], quoteFeeds: [], scaleFactor: 1n, priceRaw: 1n, primary: null, backup: null, current: null, deviationThreshold: null,
  }]]);
  const node = (address: string, cls: FeedNode['class'], sym: string | null): FeedNode => ({
    address, block: BLOCK, code_bytes: 1, implementation: null, type: cls === 'unknown' ? 'unknown' : 'chainlink_proxy', description: sym,
    decimals: 18, latest_answer_raw: null, pointers: {}, params: {}, prices_symbol: sym, class: cls, class_reason: '',
  });
  const feeds = new Map([['0xhyb', node('0xhyb', 'unknown', null)], ['0xusde', node('0xusde', 'market', 'USDe')]]);
  assert.equal(feedLeaves(feeds, '0xusde')[0]!.class, 'market');
  const r = classifyOracle('0xo', structs, feeds, new Map());
  assert.equal(r.cls, 'market_price');
  assert.match(r.reason, /also unclassified/);
});

test('D7: the Curve mid is the geometric mean of the 1-unit sell and buy prices (a symmetric fee cancels)', () => {
  // pool mid 1.0002 USDC per USDe, fee 4 bps both ways: sell 1 USDe → 1.0002·(1 − f) USDC; buy with 1 USDC → (1/1.0002)·(1 − f) USDe
  const p = 1.0002;
  const f = 0.0004;
  const pool: CurvePool = { pool: '0xp', name: 'USDe-USDC', coins: ['0xu', '0xq'], balancesRaw: [], decimals: [18, 6], u: 0, q: 1, valueUsd: null, included: true, reason: '' };
  const d: DepthPoint = {
    pool: '0xp', block: BLOCK, balancesRaw: null, getP0: null, priceOracle0: null,
    dyUnitSell: BigInt(Math.round(p * (1 - f) * 1e6)), dyUnitBuy: BigInt(Math.round(((1 - f) / p) * 1e18)), sizes: [],
    usdePerCoinRaw: null, quoteAssetPerCoinRaw: null, quoteUsdRaw: 100_000_000n, quoteUsdDecimals: 8,
  };
  const ctx: DepthContext = { pools: [pool], tokens: new Map(), vaultAsset: new Map(), feedProxy: new Map() };
  const q = usdeUsdQuotes(ctx, pool, d);
  assert.ok(Math.abs(q.sell! - p * (1 - f)) < 2e-6);
  assert.ok(Math.abs(q.buy! - p / (1 - f)) < 2e-6);
  assert.ok(Math.abs(q.mid! - p) < 2e-6, `${q.mid}`);
});

test('D5: sumReports adds the stage counters per host (a shared stage counts in every table built from it)', () => {
  const rep = (host: string, req: number, hits: number): RpcReport => ({
    label: 'public_pool', calls: req + hits,
    endpoints: [{ host, requests: req, posts: 1, errors: 0, retries: 0, failovers: 0, cooldowns: 0, cache_hits: hits, cache_misses: req }],
    cache: { enabled: true, hits, misses: req, writes: req, uncacheable: 0, errors_not_cached: 0, write_errors: 0 },
  });
  const s = sumReports([rep('a.example', 3, 10), rep('b.example', 2, 0), rep('a.example', 1, 5)]);
  const by = new Map(s.endpoints.map((e) => [e.host, e]));
  assert.equal(by.get('a.example')!.requests, 4);
  assert.equal(by.get('a.example')!.cache_hits, 15);
  assert.equal(by.get('b.example')!.requests, 2);
  assert.equal(s.cache.hits, 15);
  assert.equal(s.calls, 21);
  assert.throws(() => sumReports([]));
});

test('D8: sourceDigest covers the entry module\'s relative-import closure and changes when any file in it changes', () => {
  const root = mkdtempSync(join(tmpdir(), 'rcd-digest-'));
  mkdirSync(join(root, 'src', 'lib'), { recursive: true });
  writeFileSync(join(root, 'src', 'run.ts'), "import { x } from './lib/x.ts';\nimport type { Y } from './lib/y.ts';\nexport const z = x;\n");
  writeFileSync(join(root, 'src', 'lib', 'x.ts'), 'export const x = 1;\n');
  writeFileSync(join(root, 'src', 'lib', 'y.ts'), 'export type Y = number;\n');
  writeFileSync(join(root, 'src', 'lib', 'unused.ts'), 'export const u = 0;\n');
  const d1 = sourceDigest('src/run.ts', root);
  assert.equal(d1.files, 3);
  assert.match(d1.sha256!, /^[0-9a-f]{64}$/);
  writeFileSync(join(root, 'src', 'lib', 'unused.ts'), 'export const u = 1;\n');
  assert.equal(sourceDigest('src/run.ts', root).sha256, d1.sha256, 'a file outside the closure does not count');
  writeFileSync(join(root, 'src', 'lib', 'y.ts'), 'export type Y = string;\n');
  assert.notEqual(sourceDigest('src/run.ts', root).sha256, d1.sha256);
  assert.deepEqual(sourceDigest('src/missing.ts', root), { entry: 'src/missing.ts', sha256: null, files: null });
});
