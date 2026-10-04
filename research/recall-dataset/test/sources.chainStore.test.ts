// chainStore.ts: deterministic JSONL tables under data/chain/<event>/, gzip above the threshold, provenance merge with
// hosts only, read-back and sha256 verification, and the two-endpoint canonical check. Temp directories; no network.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  canonicalCheck, chainDir, CHAIN_DATA_ROOT, compareValues, diffReport, gitInfo, PACKAGE_ROOT, readChainProvenance, readChainTable,
  renderChainTable, writeChainTable, type ChainRow, type ChainTableMeta,
} from '../src/sources/chainStore.ts';
import { createPublicPool, createRpcClient, hostOf, PUBLIC_ENDPOINTS } from '../src/sources/rpc.ts';
import { createMockNetwork, createMockRpc } from '../src/sources/rpcMock.ts';

const tmpEvent = (event = 'e4') => chainDir(event, mkdtempSync(join(tmpdir(), 'rcd-chain-')));
const meta = (o: Partial<ChainTableMeta> = {}): ChainTableMeta => ({
  sortKey: 'block', blocks: { from: 100, to: 200 }, puller: 'src/sources/pull/metamorpho.ts', created_at: '2026-10-04T00:00:00.000Z',
  git: { head: 'abc123', src_dirty: false }, ...o,
});

test('chainDir: data/chain/<event> under the package; rejects path-like names', () => {
  assert.equal(chainDir('e4'), join(CHAIN_DATA_ROOT, 'e4'));
  assert.ok(CHAIN_DATA_ROOT.startsWith(PACKAGE_ROOT));
  assert.throws(() => chainDir('../x'), /bad event/);
});

test('round trip: rows sorted by the key, keys in a fixed order, bigint as decimal string, byte-identical rewrite', () => {
  const dir = tmpEvent();
  const rows = [
    { block: 300n, vault: '0xb', assets: 2n ** 130n, meta: { z: 1, a: null } },
    { block: 100, vault: '0xa', assets: 5n, meta: { z: 2, a: 'x' } },
    { block: 200, vault: '0xc', assets: 0n, meta: { z: 3, a: true } },
  ];
  const e = writeChainTable(dir, 'vaults', rows, meta());
  assert.equal(e.file, 'vaults.jsonl');
  assert.equal(e.rows, 3);
  const text = readFileSync(join(dir, 'vaults.jsonl'), 'utf8');
  assert.equal(text.split('\n')[0], '{"assets":"5","block":100,"meta":{"a":"x","z":2},"vault":"0xa"}');
  const back = readChainTable(dir, 'vaults', { verify: true });
  assert.deepEqual(back.map((r) => r.block), [100, 200, '300']);
  assert.equal(back[2]!.assets, (2n ** 130n).toString());
  // the same rows in another order write the same bytes and hash
  const e2 = writeChainTable(dir, 'vaults', [...rows].reverse(), meta());
  assert.equal(e2.sha256, e.sha256);
  assert.equal(readFileSync(join(dir, 'vaults.jsonl'), 'utf8'), text);
  // explicit column order
  writeChainTable(dir, 'cols', [{ b: 1, a: 2 }], meta({ sortKey: 'b', columns: ['b', 'a'] }));
  assert.equal(readFileSync(join(dir, 'cols.jsonl'), 'utf8'), '{"b":1,"a":2}\n');
});

test('no silent defaults: undefined, NaN, missing sort key, duplicate key, column mismatch all throw', () => {
  const dir = tmpEvent();
  assert.throws(() => writeChainTable(dir, 't', [{ block: 1, x: undefined } as unknown as ChainRow], meta()), /undefined; write null/);
  assert.throws(() => writeChainTable(dir, 't', [{ block: 1, x: Number.NaN }], meta()), /NaN/);
  assert.throws(() => writeChainTable(dir, 't', [{ x: 1 }], meta()), /no sort key/);
  assert.throws(() => writeChainTable(dir, 't', [{ block: 1 }, { block: 1n }], meta()), /duplicate sort key/);
  assert.doesNotThrow(() => writeChainTable(dir, 't', [{ block: 1 }, { block: 1n }], meta({ allowDuplicateKeys: true })));
  assert.throws(() => writeChainTable(dir, 't', [{ block: 1, y: 2 }], meta({ columns: ['block', 'x'] })), /columns differ/);
  assert.throws(() => writeChainTable(dir, 't', [], meta({ created_at: 'yesterday' })), /created_at/);
  assert.throws(() => writeChainTable(dir, 't', [], meta({ blocks: { from: 5, to: 4 } })), /block range/);
  assert.throws(() => writeChainTable(dir, '../t', [], meta()), /bad table name/);
});

test('composite sort keys and the value order (numbers exact across bigint, strings by code unit)', () => {
  assert.ok(compareValues(2n ** 64n, 2 ** 53) > 0);
  assert.equal(compareValues(10n, 10), 0);
  assert.ok(compareValues(null, 0) < 0);
  assert.ok(compareValues('B', 'a') < 0);
  const { text } = renderChainTable([{ v: '0xb', b: 2 }, { v: '0xa', b: 2 }, { v: '0xz', b: 1 }], { sortKey: ['b', 'v'] });
  assert.deepEqual(text.trim().split('\n').map((l) => JSON.parse(l).v), ['0xz', '0xa', '0xb']);
});

test('gzip above the threshold; the stale plain file is removed; provenance sha is of the uncompressed text', () => {
  const dir = tmpEvent();
  const small = [{ block: 1, s: 'x' }];
  writeChainTable(dir, 'big', small, meta());
  assert.ok(existsSync(join(dir, 'big.jsonl')));
  const rows = Array.from({ length: 200 }, (_, i) => ({ block: i, s: 'y'.repeat(100) }));
  const e = writeChainTable(dir, 'big', rows, meta({ gzipThresholdBytes: 1_000 }));
  assert.equal(e.file, 'big.jsonl.gz');
  assert.ok(e.gzip && e.bytes > 1_000);
  assert.ok(!existsSync(join(dir, 'big.jsonl')));
  const back = readChainTable(dir, 'big', { verify: true });
  assert.equal(back.length, 200);
  const { text } = renderChainTable(rows, { sortKey: 'block' });
  assert.equal(e.bytes, Buffer.byteLength(text));
  writeFileSync(join(dir, 'big.jsonl'), '{}\n');
  assert.throws(() => readChainTable(dir, 'big'), /both/);
});

test('provenance.json: merged per table, sorted, hosts only, request counts and cache hits from the client report', async () => {
  const dir = tmpEvent('e3');
  const m = createMockRpc({ latest: 10 });
  const c = createRpcClient({ url: 'https://eth.keyed.invalid/v2/APIKEY0123456789', fetch: m.fetch, label: 'keyed', redactUrl: true });
  const before = c.stats();
  await c.request('eth_blockNumber', []);
  const rep = diffReport(before, c.stats());
  writeChainTable(dir, 'b_table', [{ block: 1 }], meta({ rpc: rep, labels: { usd: 'assumption LOAN_TOKEN_USD=1' }, notes: ['n1'] }));
  writeChainTable(dir, 'a_table', [{ block: 2 }], meta({ endpoints: ['https://x.invalid/path?key=1', 'y.invalid'], requests: { 'y.invalid': 3 }, cache_hits: 7 }));
  const raw = readFileSync(join(dir, 'provenance.json'), 'utf8');
  assert.ok(!raw.includes('APIKEY') && !raw.includes('/path'));
  const prov = readChainProvenance(dir)!;
  assert.equal(prov.event, 'e3');
  assert.deepEqual(Object.keys(prov.tables), ['a_table', 'b_table']);
  const b = prov.tables.b_table!;
  assert.deepEqual(b.endpoints, ['eth.keyed.invalid']);
  assert.deepEqual(b.requests, { 'eth.keyed.invalid': 1 });
  assert.equal(b.client_label, 'keyed');
  assert.equal(b.git_head, 'abc123');
  assert.equal(b.puller, 'src/sources/pull/metamorpho.ts');
  assert.deepEqual(b.blocks, { from: 100, to: 200 });
  assert.deepEqual(b.labels, { usd: 'assumption LOAN_TOKEN_USD=1' });
  const a = prov.tables.a_table!;
  assert.deepEqual(a.endpoints, ['x.invalid', 'y.invalid']);
  assert.equal(a.cache_hits, 7);
  assert.throws(() => writeChainTable(dir, 'c', [], meta({ endpoints: ['not a host/abc'] })), /not a host/);
  // rewriting one table keeps the other
  writeChainTable(dir, 'b_table', [{ block: 3 }], meta());
  assert.deepEqual(Object.keys(readChainProvenance(dir)!.tables), ['a_table', 'b_table']);
});

test('gitInfo reads the package HEAD (or nulls outside git)', () => {
  const g = gitInfo();
  assert.ok(g.head === null || /^[0-9a-f]{40}$/.test(g.head));
  assert.deepEqual(gitInfo(mkdtempSync(join(tmpdir(), 'rcd-nogit-'))), { head: null, src_dirty: null });
});

test('canonicalCheck: hashes from two endpoints; a differing or missing block is a mismatch', async () => {
  const specs = PUBLIC_ENDPOINTS.map((e) => ({ ...e, url: 'mock://' + hostOf(e.url) }));
  const fork = (n: number) => '0x' + (n === 15 ? 'ff' : '00').repeat(31) + n.toString(16).padStart(2, '0');
  const handles = {
    'rpc.mevblocker.io': createMockRpc({ latest: 100 }),
    'mainnet.gateway.tenderly.co': createMockRpc({ latest: 100, blockHash: fork }),
    'eth.drpc.org': createMockRpc({ latest: 100 }),
  };
  const pool = createPublicPool({ fetch: createMockNetwork(handles), endpoints: specs });
  const r = await canonicalCheck(pool, [10, 15, 15, 20]);
  assert.deepEqual(r.endpoints, ['rpc.mevblocker.io', 'mainnet.gateway.tenderly.co']);
  assert.equal(r.blocks, 3);
  assert.deepEqual(r.mismatches.map((x) => x.block), [15]);
  // a single-endpoint client is paired with a public endpoint
  const solo = createRpcClient({ url: 'mock://rpc.mevblocker.io', fetch: createMockNetwork(handles) });
  const r2 = await canonicalCheck(solo, [10, 101], { fetch: createMockNetwork(handles) });
  assert.deepEqual(r2.endpoints, ['rpc.mevblocker.io', 'mainnet.gateway.tenderly.co']);
  assert.deepEqual(r2.mismatches.map((x) => x.block), [101]); // past head on both: missing is a mismatch
  // fewer than two answering endpoints throws
  const dead = createMockNetwork({ 'rpc.mevblocker.io': createMockRpc({ latest: 100 }, { httpFailures: Array(50).fill(400) }) });
  await assert.rejects(canonicalCheck(createRpcClient({ url: 'mock://rpc.mevblocker.io', fetch: dead, retries: 0 }), [1], {
    extra: [createRpcClient({ url: 'mock://rpc.mevblocker.io', fetch: dead, retries: 0 })], fetch: dead,
  }), /needs two endpoints/);
});
