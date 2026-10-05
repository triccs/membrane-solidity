// Run-length per-block series (src/sources/blockRuns.ts): the form E1M_BLOCK_READS records price() at every block in,
// and the slot-clock timestamp anchors. Round trips, the digest, and the shape checks that fail loudly.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { SLOT_S, expandRuns, priceRuns, seriesSha256, tsAnchors, tsFromAnchors } from '../src/sources/blockRuns.ts';

test('priceRuns keeps the first block of each run of equal prices; expandRuns gives the series back', () => {
  const prices = [5n, 5n, 7n, 7n, 7n, 5n, 9n];
  const runs = priceRuns(100, prices);
  assert.deepEqual(runs, [
    { block: 100, price_raw: '5' }, { block: 102, price_raw: '7' }, { block: 105, price_raw: '5' }, { block: 106, price_raw: '9' },
  ]);
  assert.deepEqual(expandRuns(runs, 100, 106), prices);
  // A longer range repeats the last run's price.
  assert.deepEqual(expandRuns(runs, 100, 108), [...prices, 9n, 9n]);
});

test('expandRuns refuses runs that do not start at the range, are out of order, repeat a price, or start past the end', () => {
  assert.throws(() => expandRuns([{ block: 101, price_raw: '1' }], 100, 105), /must start at block 100/);
  assert.throws(() => expandRuns([{ block: 100, price_raw: '1' }, { block: 100, price_raw: '2' }], 100, 105), /out of block order/);
  assert.throws(() => expandRuns([{ block: 100, price_raw: '1' }, { block: 102, price_raw: '1' }], 100, 105), /two runs with one price/);
  assert.throws(() => expandRuns([{ block: 100, price_raw: '1' }, { block: 107, price_raw: '2' }], 100, 105), /after the range end/);
});

test('seriesSha256 digests `block,price\\n` per block', () => {
  const want = createHash('sha256').update('10,3\n11,4\n').digest('hex');
  assert.equal(seriesSha256(10, [3n, 4n]), want);
  assert.notEqual(seriesSha256(11, [3n, 4n]), want);
});

test('timestamp anchors: one at the first block and after every gap other than the 12 s slot', () => {
  assert.equal(SLOT_S, 12);
  const ts = [1000, 1012, 1024, 1048, 1060, 1072];
  const a = tsAnchors(50, ts);
  assert.deepEqual(a, [{ block: 50, ts: 1000 }, { block: 53, ts: 1048 }]);
  ts.forEach((t, i) => assert.equal(tsFromAnchors(a, 50 + i), t));
  assert.throws(() => tsFromAnchors(a, 49), /before the first timestamp anchor/);
});
