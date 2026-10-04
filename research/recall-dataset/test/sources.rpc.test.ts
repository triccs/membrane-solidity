import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  clientFromEnv, createRpcClient, ethCall, ethCallBatch, findBlockByTimestamp, getBlock, getBlockNumber, getBlockTimestamps,
  getLogs, RpcError, TransportError, TOO_MANY_RESULTS_RE,
} from '../src/sources/rpc.ts';
import { createMockRpc, filterLogs, type MockLog } from '../src/sources/rpcMock.ts';
import { encodeAbi, encodeCall } from '../src/sources/abi.ts';
import { FN } from '../src/sources/pull/selectors.ts';

function sleeper() {
  const sleeps: number[] = [];
  return { sleeps, sleep: async (ms: number) => { sleeps.push(ms); } };
}

test('batch: splits into chunks of maxBatch and keeps result order', async () => {
  const m = createMockRpc({ call: (_to, data) => encodeAbi(['uint256'], [BigInt('0x' + data.slice(-8))]) });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch, maxBatch: 3 });
  const reqs = Array.from({ length: 7 }, (_, i) => ({ to: '0x0000000000000000000000000000000000000001', data: '0x' + i.toString(16).padStart(8, '0') }));
  const res = await ethCallBatch(c, reqs, 100);
  assert.equal(m.posts(), 3); // 3 + 3 + 1
  assert.equal(c.stats.calls, 7);
  res.forEach((r, i) => { assert.ok(r.ok); assert.equal(BigInt(r.result as string), BigInt(i)); });
  // block tag is hex
  assert.deepEqual(m.requests[0]!.params[1], '0x64');
});

test('retries: HTTP 500 then 429 are retried with exponential backoff, then succeed', async () => {
  const m = createMockRpc({ latest: 42 }, { httpFailures: [500, 429] });
  const s = sleeper();
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch, retries: 3, baseDelayMs: 100, sleep: s.sleep });
  assert.equal(await getBlockNumber(c), 42);
  assert.deepEqual(s.sleeps, [100, 200]);
  assert.equal(m.posts(), 3);
  assert.equal(c.stats.retries, 2);
});

test('retries: gives up after `retries` and throws TransportError; 4xx other than 429 is not retried', async () => {
  const m = createMockRpc({ latest: 1 }, { httpFailures: [503, 503, 503] });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch, retries: 2, baseDelayMs: 1, sleep: sleeper().sleep });
  await assert.rejects(getBlockNumber(c), (e: unknown) => e instanceof TransportError && e.status === 503);
  assert.equal(m.posts(), 3);
  const m2 = createMockRpc({ latest: 1 }, { httpFailures: [400] });
  const c2 = createRpcClient({ url: 'mock://', fetch: m2.fetch, retries: 5, baseDelayMs: 1, sleep: sleeper().sleep });
  await assert.rejects(getBlockNumber(c2), TransportError);
  assert.equal(m2.posts(), 1);
});

test('retries: a missing item in a batch response is re-requested', async () => {
  const m = createMockRpc({ latest: 9, blockTimestamp: (n) => 1000 + n }, { dropFirstItems: 1 });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch, retries: 2, baseDelayMs: 1, sleep: sleeper().sleep });
  const ts = await getBlockTimestamps(c, [1, 2, 3]);
  assert.deepEqual([...ts.entries()], [[1, 1001], [2, 1002], [3, 1003]]);
  assert.equal(m.posts(), 2);
});

test('JSON-RPC errors: retryable code retried; revert returned per item; request() throws RpcError', async () => {
  let n = 0;
  const m = createMockRpc({
    call: (to) => {
      if (to.endsWith('01')) { n++; return n === 1 ? { error: { code: -32005, message: 'rate limited' } } : encodeAbi(['uint256'], [5n]); }
      return { error: { code: 3, message: 'execution reverted' } };
    },
  });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch, retries: 2, baseDelayMs: 1, sleep: sleeper().sleep });
  const [a, b] = await ethCallBatch(c, [
    { to: '0x0000000000000000000000000000000000000001', data: '0x' },
    { to: '0x0000000000000000000000000000000000000002', data: '0x' },
  ], 'latest');
  assert.ok(a!.ok && BigInt(a!.result as string) === 5n);
  assert.ok(!b!.ok && b!.error.code === 3);
  await assert.rejects(ethCall(c, { to: '0x0000000000000000000000000000000000000002', data: '0x' }, 1), RpcError);
});

test('getLogs: halves the range on "too many results" and returns every log once, sorted', async () => {
  const all: MockLog[] = Array.from({ length: 40 }, (_, i) => ({
    address: '0x00000000000000000000000000000000000000aa', topics: ['0x' + '11'.repeat(32)], data: '0x', blockNumber: 1000 + i * 3, logIndex: i % 2,
  }));
  const ranges: [number, number][] = [];
  const m = createMockRpc({
    logs: (f) => {
      ranges.push([f.fromBlock, f.toBlock]);
      const hits = filterLogs(all, f);
      return hits.length > 10 ? { error: { code: -32005, message: 'query returned more than 10000 results' } } : [...hits].reverse();
    },
  });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch, retries: 0 });
  const splits: [number, number][] = [];
  const logs = await getLogs(c, { address: '0x00000000000000000000000000000000000000aa', fromBlock: 1000, toBlock: 1200 }, (a, b) => splits.push([a, b]));
  assert.equal(logs.length, 40);
  const blocks = logs.map((l) => Number(BigInt(l.blockNumber)));
  assert.deepEqual(blocks, [...blocks].sort((x, y) => x - y));
  assert.ok(splits.length >= 3);
  assert.deepEqual(splits[0], [1000, 1200]);
  // non-range errors are not split
  const m2 = createMockRpc({ logs: () => ({ error: { code: -32602, message: 'invalid params' } }) });
  const c2 = createRpcClient({ url: 'mock://', fetch: m2.fetch, retries: 0 });
  await assert.rejects(getLogs(c2, { fromBlock: 1, toBlock: 100 }), /invalid params/);
  // a single block that still overflows rethrows
  const m3 = createMockRpc({ logs: () => ({ error: { code: -32005, message: 'Log response size exceeded' } }) });
  const c3 = createRpcClient({ url: 'mock://', fetch: m3.fetch, retries: 0 });
  await assert.rejects(getLogs(c3, { fromBlock: 5, toBlock: 8 }), /exceeded/);
});

test('TOO_MANY_RESULTS_RE recognises common provider messages', () => {
  for (const msg of ['query returned more than 10000 results', 'Log response size exceeded.', 'block range is too wide',
    'eth_getLogs is limited to a 10,000 range', 'exceed maximum block range: 5000', 'too many logs']) {
    assert.ok(TOO_MANY_RESULTS_RE.test(msg), msg);
  }
  assert.ok(!TOO_MANY_RESULTS_RE.test('execution reverted'));
});

test('findBlockByTimestamp: last block with ts ≤ target, on a chain with missed slots', async () => {
  // block n has ts 1000 + 12n, except blocks ≥ 50 are shifted by one missed slot (+12 s)
  const tsOf = (n: number) => 1000 + 12 * n + (n >= 50 ? 12 : 0);
  const m = createMockRpc({ latest: 200, blockTimestamp: tsOf });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  assert.equal((await findBlockByTimestamp(c, tsOf(77))).number, 77);
  assert.equal((await findBlockByTimestamp(c, tsOf(77) + 11)).number, 77);
  assert.equal((await findBlockByTimestamp(c, tsOf(49) + 13)).number, 49); // inside the missed slot
  assert.equal((await findBlockByTimestamp(c, 10_000_000)).number, 200);
  assert.equal((await findBlockByTimestamp(c, tsOf(10), { lo: 5, hi: 20 })).number, 10);
  await assert.rejects(findBlockByTimestamp(c, 0, { lo: 1 }), /precedes/);
  const before = m.posts();
  await findBlockByTimestamp(c, tsOf(123));
  const used = m.posts() - before;
  assert.ok(used <= 3 + Math.ceil(Math.log2(200)), `one search used ${used} posts`);
});

test('getBlock and clientFromEnv (keyed when FORK_URL / RECORDER_RPC_URL is set, else the public pool)', async () => {
  const m = createMockRpc({ latest: 10, blockTimestamp: (n) => n * 12 });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  assert.deepEqual(await getBlock(c, 5), { number: 5, timestamp: 60 });
  await assert.rejects(getBlock(c, 11), /not found/);
  const pool = clientFromEnv({}, { fetch: m.fetch, cache: false });
  assert.equal(pool.label, 'public_pool');
  assert.deepEqual(pool.hosts, ['rpc.mevblocker.io', 'mainnet.gateway.tenderly.co', 'eth.drpc.org']);
  const env = clientFromEnv({ FORK_URL: 'http://archive.invalid/v2/SECRETKEY0123456789' }, { fetch: m.fetch, cache: false });
  assert.equal(env.label, 'keyed');
  assert.equal(env.url, 'http://archive.invalid'); // the key never leaves the client
  assert.deepEqual(env.hosts, ['archive.invalid']);
  assert.equal(await getBlockNumber(env), 10);
  const rec = clientFromEnv({ RECORDER_RPC_URL: 'https://rec.invalid/k' }, { fetch: m.fetch, cache: false });
  assert.equal(rec.label, 'keyed');
  assert.deepEqual(rec.hosts, ['rec.invalid']);
});

test('eth_call payload carries the encoded calldata and block tag', async () => {
  const m = createMockRpc({ call: () => encodeAbi(['uint256'], [1n]) });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const data = encodeCall(FN.balanceOf.sig, ['0x00000000000000000000000000000000000000bb']);
  await ethCall(c, { to: '0x00000000000000000000000000000000000000cc', data }, 25_829_822);
  const [tx, tag] = m.requests[0]!.params as [{ to: string; data: string }, string];
  assert.equal(tx.data, '0x70a08231' + '00'.repeat(12) + '00'.repeat(19) + 'bb');
  assert.equal(tag, '0x18a21be'); // 25,829,822
});

test('client methods work when destructured (no `this` binding)', async () => {
  const m = createMockRpc({ latest: 7 });
  const { request, batch } = createRpcClient({ url: 'mock://', fetch: m.fetch });
  assert.equal(await request('eth_blockNumber', []), '0x7');
  const [r] = await batch([{ method: 'eth_blockNumber', params: [] }]);
  assert.ok(r!.ok);
});
