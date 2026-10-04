// §11 step 3 clustering: looper filter, LTV and size bands at their edges, small-cluster merge, holding days.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import type { PositionRow } from '../src/schema.ts';
import {
  asPositionRow, clusterKey, clusterPositions, holdingDays, isLooper, looperReject, ltvBand, medianHoldingDays, sizeBand,
  UNCLUSTERED, type PositionWithVenue,
} from '../src/sources/clusters.ts';
import { loadWamiaForkPositions, wamiaPositionRows } from '../src/sources/wamia.ts';
import { EVENTS } from '../src/sources/events.ts';

function row(o: Partial<PositionRow> & { k: string }): PositionRow {
  return {
    position_key: o.k, event_id: o.event_id ?? 'EV-3', protocol: o.protocol ?? 'aave', chain_id: 1,
    venue_id: o.venue_id ?? 'aave-v3:1:usdc', wallet_hash: o.k,
    collateral: o.collateral ?? 'sUSDe', debt_asset: o.debt_asset ?? 'USDC', ltv: o.ltv ?? 0.9, lltv_or_lt: o.lltv_or_lt ?? 0.95,
    size_usd: o.size_usd ?? 50_000, deployed_usd: null, cluster_id: UNCLUSTERED, open_ts: o.open_ts ?? null, close_ts: o.close_ts ?? null,
  };
}
/** A row on `venue` (PositionRow.venue_id carries the venue; the cluster key reads it). */
const pv = (r: PositionRow, venue = 'aave-v3:1:usdc'): PositionRow => ({ ...r, venue_id: venue });

test('looper filter: USD-yielding collateral (incl. PT-*), USD debt, debt ≥ $1,000', () => {
  assert.ok(isLooper(row({ k: 'a' })));
  assert.ok(isLooper(row({ k: 'b', collateral: 'PT-reUSD-10DEC2026', debt_asset: 'USDT' })));
  assert.ok(isLooper(row({ k: 'c', collateral: 'syrupUSDC', debt_asset: 'DAI', size_usd: 1_000 })));
  assert.equal(looperReject(row({ k: 'd', collateral: 'WETH' })), 'collateral_not_usd_yielding');
  assert.equal(looperReject(row({ k: 'e', debt_asset: 'WETH' })), 'debt_not_usd');
  assert.equal(looperReject(row({ k: 'f', debt_asset: 'GHO' })), 'debt_not_usd');
  assert.equal(looperReject(row({ k: 'g', size_usd: 999.99 })), 'debt_below_min');
  assert.equal(looperReject(row({ k: 'h', collateral: 'USDC' })), 'collateral_not_usd_yielding');
});

test('LTV band edges by buffer d = LLTV − LTV: [0,1pp) [1,2pp) [2,5pp) [5pp,∞), plus labeled d<0', () => {
  assert.equal(ltvBand(0.915, 0.915), 'd0-1pp');
  assert.equal(ltvBand(0.915, 0.9051), 'd0-1pp');
  assert.equal(ltvBand(0.915, 0.905), 'd1-2pp'); // 0.915 − 0.905 = 0.010000000000000009 in floats
  assert.equal(ltvBand(0.92, 0.91), 'd1-2pp');
  assert.equal(ltvBand(0.915, 0.895), 'd2-5pp');
  assert.equal(ltvBand(0.95, 0.90), 'd5pp+');
  assert.equal(ltvBand(0.95, 0.9001), 'd2-5pp');
  assert.equal(ltvBand(0.915, 0.92), 'd<0');
});

test('size band edges: [1k,10k) [10k,100k) [100k,1M) [1M,10M) ≥10M; below $1k → null', () => {
  assert.equal(sizeBand(999), null);
  assert.equal(sizeBand(1_000), 's1k-10k');
  assert.equal(sizeBand(9_999.99), 's1k-10k');
  assert.equal(sizeBand(10_000), 's10k-100k');
  assert.equal(sizeBand(100_000), 's100k-1m');
  assert.equal(sizeBand(1_000_000), 's1m-10m');
  assert.equal(sizeBand(10_000_000), 's10m+');
});

test('clusters with fewer than 3 positions merge into (event, protocol, collateral, other)', () => {
  const items = [
    ...[1, 2, 3].map((i) => pv(row({ k: `big${i}`, ltv: 0.94, size_usd: 50_000 }))), // d = 1pp → 3 members
    pv(row({ k: 'lone1', ltv: 0.80, size_usd: 50_000 })),
    pv(row({ k: 'lone2', ltv: 0.80, size_usd: 5_000 })),
    pv(row({ k: 'otherVenue', ltv: 0.94, size_usd: 50_000 }), 'aave-v3:1:usdt'),
    pv(row({ k: 'notLooper', collateral: 'WETH' })),
  ];
  const r = clusterPositions(items);
  assert.equal(r.rows.length, 6);
  assert.equal(r.excluded.length, 1);
  assert.equal(r.excluded[0]!.reason, 'collateral_not_usd_yielding');
  const ids = Object.fromEntries(r.rows.map((x) => [x.position_key, x.cluster_id]));
  assert.equal(ids.big1, 'EV-3/aave/sUSDe/USDC/aave-v3:1:usdc/d1-2pp/s10k-100k');
  assert.equal(ids.big1, ids.big3);
  assert.equal(ids.lone1, 'EV-3/aave/sUSDe/other');
  assert.equal(ids.lone2, 'EV-3/aave/sUSDe/other');
  assert.equal(ids.otherVenue, 'EV-3/aave/sUSDe/other');
  const other = r.clusters.find((c) => c.cluster_id.endsWith('/other'))!;
  assert.equal(other.n, 3);
  assert.equal(other.merged, true);
  assert.equal(other.undersized, false);
  assert.equal(other.sourceKeys.length, 3);
  const big = r.clusters.find((c) => !c.merged)!;
  assert.equal(big.n, 3);
  assert.equal(r.rows.find((x) => x.position_key === 'otherVenue')!.venue_id, 'aave-v3:1:usdt', 'rows keep their venue_id');
  // an "other" cluster that is still small is flagged, not dropped
  const r2 = clusterPositions([pv(row({ k: 'x' }))]);
  assert.equal(r2.clusters[0]!.undersized, true);
  assert.throws(() => clusterKey(pv(row({ k: 'tiny', size_usd: 10 }))));
});

test('venue_id is part of the cluster key; the deprecated { row, venue_id } wrapper clusters identically', () => {
  const rows = [1, 2, 3].map((i) => row({ k: `w${i}`, ltv: 0.94 }));
  const wrapped: PositionWithVenue[] = rows.map((r) => ({ row: { ...r, venue_id: 'ignored' }, venue_id: r.venue_id }));
  const a = clusterPositions(rows);
  const b = clusterPositions(wrapped);
  assert.deepEqual(a.rows.map((x) => [x.cluster_id, x.venue_id]), b.rows.map((x) => [x.cluster_id, x.venue_id]));
  assert.equal(asPositionRow(wrapped[0]!).venue_id, 'aave-v3:1:usdc', 'the wrapper\'s venue_id wins');
  assert.notEqual(clusterKey(row({ k: 'u', venue_id: 'aave-v3:1:usdt' })), clusterKey(row({ k: 'u' })));
  assert.throws(() => clusterPositions([{ ...rows[0]!, venue_id: '' }]), /no venue_id/);
});

test('holding days: null unless open and close are known; median over positions closed in the 365 d before start', () => {
  assert.equal(holdingDays({ open_ts: null, close_ts: 5 }), null);
  assert.equal(holdingDays({ open_ts: 0, close_ts: 86_400 * 3 }), 3);
  assert.throws(() => holdingDays({ open_ts: 10, close_ts: 5 }));
  const start = 400 * 86_400;
  const closed = [
    { open_ts: 0, close_ts: 10 * 86_400 }, // closed 390 d before start → outside the lookback
    { open_ts: 100 * 86_400, close_ts: 110 * 86_400 }, // 10 d
    { open_ts: 200 * 86_400, close_ts: 230 * 86_400 }, // 30 d
    { open_ts: 300 * 86_400, close_ts: 350 * 86_400 }, // 50 d
    { open_ts: 390 * 86_400, close_ts: null },
    { open_ts: 395 * 86_400, close_ts: 401 * 86_400 }, // after start → excluded
  ];
  assert.deepEqual(medianHoldingDays(closed, start), { median: 30, n: 3 });
  const hist = closed.map((c, i) => ({ ...row({ k: `h${i}`, ltv: 0.94 }), ...c, cluster_id: 'EV-3/aave/sUSDe/USDC/aave-v3:1:usdc/d1-2pp/s10k-100k' }));
  const r = clusterPositions([1, 2, 3].map((i) => pv(row({ k: `p${i}`, ltv: 0.94 }))), { closedHistory: hist, startTsByEvent: { 'EV-3': start } });
  assert.equal(r.clusters[0]!.holding_days_median, 30);
  assert.equal(r.clusters[0]!.holdingSample, 3);
  assert.equal(clusterPositions([1, 2, 3].map((i) => pv(row({ k: `q${i}`, ltv: 0.94 })))).clusters[0]!.holding_days_median, null);
});

test('E4 Wamia positions: 149 loopers ≥ $1k in 15 clusters, the merged "other" cluster holds the largest debt', () => {
  const { rows } = wamiaPositionRows(loadWamiaForkPositions(), {});
  const r = clusterPositions(rows, { startTsByEvent: { 'EV-4': EVENTS['EV-4'].start_ts } });
  assert.equal(r.rows.length, 149);
  assert.equal(r.excluded.length, 44);
  assert.ok(r.excluded.every((e) => e.reason === 'debt_below_min'));
  assert.equal(r.clusters.length, 15);
  assert.ok(r.clusters.every((c) => c.n >= 3));
  assert.equal(r.clusters[0]!.cluster_id, 'EV-4/morpho/PT-reUSD-10DEC2026/other');
  assert.equal(r.clusters[0]!.n, 19);
  const total = r.clusters.reduce((a, c) => a + c.debtUsd, 0);
  assert.equal(total.toFixed(2), r.rows.reduce((a, x) => a + x.size_usd, 0).toFixed(2));
  assert.ok(r.clusters.every((c) => c.holding_days_median === null), 'open/close unknown offline');
});

test('audit 0.2.0: the looper filter and the E3 discovery share one USD-yielding set (syrupUSDT, sDAI, eUSDe beyond the spec list)', async () => {
  const c = await import('../src/sources/clusters.ts');
  const p = await import('../src/sources/pull/e3/constants.ts');
  assert.deepEqual([...c.USD_YIELDING_BEYOND_SPEC_COLLATERAL], [...p.USD_YIELDING_BEYOND_SPEC]);
  assert.deepEqual([...c.USD_YIELDING_SPEC_COLLATERAL], [...p.USD_YIELDING_SPEC_LIST]);
  for (const s of ['syrupUSDT', 'sDAI', 'eUSDe', 'sUSDe', 'PT-sUSDE-7MAY2026']) assert.ok(c.isUsdYieldingCollateral(s) && p.isUsdYielding(s), s);
  for (const s of ['USDC', 'DAI', 'WETH']) assert.ok(!c.isUsdYieldingCollateral(s) && !p.isUsdYielding(s), s);
});
