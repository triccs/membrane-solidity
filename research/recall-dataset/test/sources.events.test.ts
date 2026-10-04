// Event registry and block clock (spec §5 :606-624).

import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  ADDRESS_KIT_TODO, allEventRows, E1_ANCHORS, E2_ANCHORS, E3_ANCHORS, E4_ADDRESSES, E4_ANCHORS, E4_PT_EXPIRY_TS, E4_PULL_RANGE,
  EVENT_VALUE_TIERS, EVENTS, EV4S_END_BLOCK_ESTIMATE, eventRow, slotEstimatedEventBlocks,
} from '../src/sources/events.ts';
import { PROVENANCE_LABELS } from '../src/schema.ts';
import { BlockClock, toUnits, median, walletHash, resolveSalt, DEV_SALT } from '../src/sources/util.ts';

test('five events with the spec §5 windows, classes and paths', () => {
  const rows = allEventRows();
  assert.deepEqual(rows.map((r) => r.event_id), ['EV-1', 'EV-2', 'EV-3', 'EV-4', 'EV-4s']);
  assert.deepEqual(rows.map((r) => r.class), ['wick', 'venue_freeze', 'util_lock', 'oracle_dip', 'oracle_dip']);
  assert.deepEqual(rows.map((r) => r.path), ['real', 'real', 'real', 'real', 'synthetic_repricing']);
  assert.deepEqual([EVENTS['EV-1'].start_block, EVENTS['EV-1'].end_block], [23_549_570, 23_552_570]);
  assert.deepEqual([EVENTS['EV-2'].start_block, EVENTS['EV-2'].end_block], [23_708_340, 23_787_130]);
  assert.deepEqual([EVENTS['EV-3'].start_block, EVENTS['EV-3'].end_block], [24_909_750, 25_026_270]);
  assert.deepEqual([EVENTS['EV-4'].start_block, EVENTS['EV-4'].end_block], [25_829_822, 25_837_000]);
  assert.equal(EVENTS['EV-4s'].start_block, 25_829_822);
  assert.equal(EVENTS['EV-4s'].end_block, EV4S_END_BLOCK_ESTIMATE);
  assert.equal(EV4S_END_BLOCK_ESTIMATE, 25_829_822 + 50_400);
  // timestamps
  const iso = (t: number) => new Date(t * 1000).toISOString();
  assert.equal(iso(EVENTS['EV-1'].start_ts), '2025-10-10T20:00:00.000Z');
  assert.equal(iso(EVENTS['EV-1'].end_ts), '2025-10-11T06:00:00.000Z');
  assert.equal(iso(EVENTS['EV-2'].start_ts), '2025-11-02T00:00:00.000Z');
  assert.equal(iso(EVENTS['EV-2'].end_ts), '2025-11-12T23:59:00.000Z');
  assert.equal(iso(EVENTS['EV-3'].start_ts), '2026-04-18T17:35:00.000Z');
  assert.equal(iso(EVENTS['EV-4'].start_ts), '2026-08-25T04:28:35.000Z');
  assert.equal(EVENTS['EV-4'].end_ts - EVENTS['EV-4'].start_ts, 86_400);
  assert.equal(EVENTS['EV-4s'].end_ts - EVENTS['EV-4s'].start_ts, 7 * 86_400);
  assert.deepEqual(EVENTS['EV-2'].chain_ids, [1, 42161, 9745, 43114, 146]);
  for (const r of rows) assert.ok(r.start_ts < r.end_ts && r.start_block < r.end_block, r.event_id);
});

test('estimated values are flagged, in the tier table and in notes', () => {
  assert.equal(EVENT_VALUE_TIERS['EV-3'].end_block, 'rule_unresolved');
  assert.equal(EVENT_VALUE_TIERS['EV-4'].start_block, 'exact');
  assert.equal(EVENT_VALUE_TIERS['EV-4'].end_block, 'estimated');
  assert.equal(EVENT_VALUE_TIERS['EV-2'].start_block, 'estimated');
  for (const id of ['EV-1', 'EV-2', 'EV-3', 'EV-4', 'EV-4s'] as const) {
    const t = EVENT_VALUE_TIERS[id];
    if (Object.values(t).some((v) => v !== 'exact')) assert.match(EVENTS[id].notes, /estimated|UPPER BOUND/, id);
  }
  assert.ok(ADDRESS_KIT_TODO.length >= 3);
});

test('anchors: E4 times match their blocks at 12 s slots; E2/E3 anchors are estimates', () => {
  const a = E4_ANCHORS;
  for (const k of ['firstManipulation', 'lastManipulation', 'firstLiquidation', 'lastLiquidationIn3pFixture', 'lastLiquidationReported'] as const) {
    assert.equal(a[k].block - a.t0.block, (a[k].ts - a.t0.ts) / 12, k);
  }
  assert.equal(new Date(a.firstLiquidation.ts * 1000).toISOString(), '2026-08-25T04:37:47.000Z');
  assert.equal(new Date(a.lastLiquidationReported.ts * 1000).toISOString(), '2026-08-25T04:51:23.000Z');
  assert.ok(Object.values(E3_ANCHORS).every((x) => x.tier === 'estimated'));
  assert.ok(Object.values(E2_ANCHORS).every((x) => x.tier === 'estimated'));
  assert.equal(E1_ANCHORS.ethLow.block, 23_549_973);
  assert.deepEqual(E4_PULL_RANGE, { fromBlock: 25_822_650, toBlock: 25_837_000, tier: 'estimated' });
  assert.equal(new Date(E4_PT_EXPIRY_TS * 1000).toISOString(), '2026-12-10T00:00:00.000Z');
  assert.match(E4_ADDRESSES.marketUsdc, /^0x[0-9a-f]{64}$/);
  // eventRow returns a copy
  const r = eventRow('EV-2');
  r.chain_ids.push(999);
  assert.equal(EVENTS['EV-2'].chain_ids.length, 5);
});

test('BlockClock: exact at anchors, interpolated between, extrapolated outside', () => {
  const c = new BlockClock([{ block: 100, ts: 1_000, source: 'a' }, { block: 110, ts: 1_132, source: 'b' }]);
  assert.deepEqual(c.blockAt(1_000), { block: 100, estimated: false });
  assert.deepEqual(c.blockAt(1_132), { block: 110, estimated: false });
  assert.deepEqual(c.blockAt(1_066), { block: 105, estimated: true });
  assert.deepEqual(c.blockAt(1_131), { block: 109, estimated: true });
  assert.deepEqual(c.blockAt(1_132 + 25), { block: 112, estimated: true });
  assert.deepEqual(c.blockAt(1_000 - 13), { block: 98, estimated: true });
  assert.deepEqual(c.tsAt(105), { ts: 1_066, estimated: true });
  assert.deepEqual(c.tsAt(110), { ts: 1_132, estimated: false });
  assert.throws(() => new BlockClock([]));
  assert.throws(() => new BlockClock([{ block: 1, ts: 10, source: '' }, { block: 2, ts: 5, source: '' }]));
});

test('util: toUnits, median, salted wallet hash', () => {
  assert.equal(toUnits(123_456_789n, 6), 123.456789);
  assert.equal(toUnits('-1500000', 6), -1.5);
  assert.equal(toUnits(10n ** 30n + 5n, 18), 1e12 + 5e-18);
  assert.equal(median([]), null);
  assert.equal(median([3, 1, 2]), 2);
  assert.equal(median([4, 1, 2, 3]), 2.5);
  const a = walletHash('0xAbC0000000000000000000000000000000000001', 's');
  assert.equal(a, walletHash('0xabc0000000000000000000000000000000000001', 's'));
  assert.notEqual(a, walletHash('0xabc0000000000000000000000000000000000001', 't'));
  assert.match(a, /^[0-9a-f]{64}$/);
  assert.deepEqual(resolveSalt({}), { salt: DEV_SALT, source: 'dev' });
  assert.deepEqual(resolveSalt({ RCD_SALT: 'x' }), { salt: 'x', source: 'env' });
});

test('slot-estimated event blocks carry the provenance label, not a proxy level (spec §7.1 has none for it)', () => {
  // Blocks estimated from the 12 s slot time (tier 'estimated'); E1's are kaskad's own pulled range (exact).
  assert.deepEqual(slotEstimatedEventBlocks(), ['EV-2.start_block', 'EV-2.end_block', 'EV-3.start_block', 'EV-4.end_block', 'EV-4s.end_block']);
  assert.equal(PROVENANCE_LABELS.slot_estimated, 'provenance:slot_estimated');
  assert.equal(EVENTS['EV-4s'].end_block, EV4S_END_BLOCK_ESTIMATE);
});
