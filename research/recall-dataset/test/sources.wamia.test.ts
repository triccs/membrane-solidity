// Wamia E4 loaders: counts, sums, price semantics, path coverage, liquidations, venue rows. Numbers are read from the
// pinned files (.cache/wamia @ f54a161) and must not drift.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  E4_LLTV, endOfBlockPoints, LOAN_ASSET_USD, loadWamiaBaselinePath, loadWamiaForkPositions, loadWamiaLiquidations,
  loadWamiaReconciliation, mq7BorrowAnswer, PT_ASSET_USD, summarizeWamiaPositions, wamiaImpliedYieldSeries,
  wamiaLiquidatedBorrowers, wamiaOraclePathRows, wamiaPositionRows, wamiaPricePath, wamiaVenueStateRows, WAMIA_MARKETS,
} from '../src/sources/wamia.ts';
import { DEV_SALT, walletHash } from '../src/sources/util.ts';
import { E4_ANCHORS, E4_PT_EXPIRY_TS } from '../src/sources/events.ts';

const fork = loadWamiaForkPositions();
const path = loadWamiaBaselinePath();

test('fork positions: row counts, borrowers and borrow sums per market', () => {
  const s = summarizeWamiaPositions(fork);
  assert.equal(fork.positions.length, 206);
  assert.equal(s.perMarket.usdc.rows, 159);
  assert.equal(s.perMarket.usdt.rows, 47);
  assert.equal(s.perMarket.usdc.borrowers, 148);
  assert.equal(s.perMarket.usdt.borrowers, 45);
  assert.equal(s.totalBorrowers, 193);
  assert.equal(s.perMarket.usdc.borrowUsd.toFixed(6), '71104756.806953');
  assert.equal(s.perMarket.usdt.borrowUsd.toFixed(6), '5721039.838973');
  assert.equal(s.totalBorrowUsd.toFixed(2), '76825796.65');
  assert.equal(Math.round(s.perMarket.usdc.collateralPt), 84_694_483);
  assert.equal(Math.round(s.perMarket.usdt.collateralPt), 6_802_683);
  assert.equal(s.perMarket.usdc.borrowersAtLeast1k, 109);
  assert.equal(s.perMarket.usdt.borrowersAtLeast1k, 40);
});

test('MQ-7: Σ per-user borrow at t0 is $76.83M, a lower bound that rules out $52.2M as the two-market total', () => {
  const a = mq7BorrowAnswer(fork);
  assert.equal(a.block, 25_829_822);
  assert.ok(Math.abs(a.totalBorrowUsd - 76_825_796.645926) < 1e-3);
  assert.ok(a.roundingSlackUsd < 0.001);
  assert.equal(a.reported52_2mConsistent, false);
});

test('price semantics: oracle at t0 = PT spot (PT→asset), and 6/6 decimals reproduce Wamia maxBorrow exactly', () => {
  const t0 = path.points[0]!;
  assert.equal(t0.block, E4_ANCHORS.t0.block);
  assert.equal(t0.ts, E4_ANCHORS.t0.ts);
  assert.ok(Math.abs(t0.oraclePrice - t0.ptSpotPrice) < 1e-15);
  // PT spot = (1 + y)^(−τ) with the Dec 10 2026 expiry (wamia src/snapshot/pendle.ts:74-86)
  const tau = (E4_PT_EXPIRY_TS - t0.ts) / (365 * 86_400);
  assert.ok(Math.abs((1 + t0.impliedYield) ** -tau - t0.ptSpotPrice) < 1e-12);
  // maxBorrow = collateral·price/1e36·lltv: with PT and loan both 6 dp, maxBorrow/collateral = px·lltv
  for (const p of fork.positions.filter((x) => x.collateralPt > 1_000)) {
    assert.ok(Math.abs(p.maxBorrowUsd / p.collateralPt / E4_LLTV - fork.oraclePx) < 1e-6, p.user);
  }
  assert.equal(LOAN_ASSET_USD, 1);
  assert.equal(PT_ASSET_USD, 1);
});

test('LTV = borrow/(collateral·oraclePx) is consistent with Wamia HF = maxBorrow/borrow = LLTV/LTV', () => {
  // integer rounding of maxBorrow dominates dust positions; check every position with ≥ $1 of debt
  const debt = fork.positions.filter((p) => p.borrowShares > 0n && p.borrowUsd >= 1);
  assert.ok(debt.length > 150);
  for (const p of debt) {
    assert.ok(p.ltv !== null && p.healthFactor !== null);
    assert.ok(Math.abs(p.healthFactor! - E4_LLTV / p.ltv!) / p.healthFactor! < 1e-6, p.user);
  }
  const liquidatable = fork.positions.filter((p) => p.liquidatable);
  assert.equal(liquidatable.length, 0, 'no position liquidatable at t0');
  const loops = debt.filter((p) => p.borrowUsd >= 1_000);
  const hfs = loops.map((p) => p.healthFactor!).sort((a, b) => a - b);
  assert.ok(hfs[0]! >= 1.005 && hfs[0]! < 1.006, `min HF of ≥$1k loops ${hfs[0]}`); // spec §5: HF 1.006–1.03
});

test('PositionRows: one per borrower, salted hash, no raw address, EV-4/morpho fields', () => {
  const { rows, hashSalt } = wamiaPositionRows(fork, {});
  assert.equal(hashSalt, 'dev');
  assert.equal(rows.length, 193);
  const keys = new Set(rows.map((r) => r.position_key));
  assert.equal(keys.size, 193);
  const first = fork.positions.find((p) => p.borrowShares > 0n)!;
  const r = rows.find((x) => x.wallet_hash === walletHash(first.user, DEV_SALT))!;
  assert.ok(r);
  assert.equal(r.event_id, 'EV-4');
  assert.equal(r.protocol, 'morpho');
  assert.equal(r.lltv_or_lt, 0.915);
  assert.equal(r.size_usd, first.borrowUsd);
  assert.equal(r.deployed_usd, null);
  assert.equal(r.venue_id, WAMIA_MARKETS[first.market].venueId, 'venue_id = the Morpho market it borrows from');
  assert.ok(r.position_key.includes(r.venue_id));
  assert.ok(!JSON.stringify(rows).includes(first.user.slice(2)));
  const withSalt = wamiaPositionRows(fork, { RCD_SALT: 'other' });
  assert.equal(withSalt.hashSalt, 'env');
  assert.notEqual(withSalt.rows[0]!.wallet_hash, rows[0]!.wallet_hash);
});

test('baseline path: block mapping, monotone clock, coverage of the EV-4 window', () => {
  const c = path.coverage;
  assert.equal(c.points, 88);
  assert.equal(c.firstBlock, 25_829_822);
  assert.equal(c.firstTs, 1_787_632_115);
  assert.equal(c.lastTs, 1_787_635_187); // 05:19:47Z
  assert.equal(c.durationS, 3_072);
  assert.ok(c.ev4WindowShare > 0.035 && c.ev4WindowShare < 0.036, 'covers ~3.6% of the 24 h EV-4 window');
  // tx points carry their mainnet block from the replay plan
  const firstLiq = path.points.find((p) => p.txRole === 'liquidator')!;
  assert.equal(firstLiq.block, E4_ANCHORS.firstLiquidation.block);
  assert.equal(firstLiq.ts, E4_ANCHORS.firstLiquidation.ts);
  assert.equal(firstLiq.blockSource, 'replay_plan');
  const manip = path.points.filter((p) => p.txRole === 'manipulator');
  assert.equal(manip.length, 11);
  assert.equal(manip[0]!.block, E4_ANCHORS.firstManipulation.block);
  assert.equal(manip[10]!.block, E4_ANCHORS.lastManipulation.block);
  // idle ticks are estimated; on this window 12 s slots had no misses between plan anchors
  const est = path.points.filter((p) => p.blockSource === 'estimated');
  assert.equal(est.length, c.estimatedBlocks);
  for (const p of est.filter((x) => x.ts <= 1_787_633_387)) assert.equal(p.block, 25_829_822 + Math.floor((p.ts - 1_787_632_115) / 12));
  // spot and oracle lows (spec §5: PT spot −2.45% by the last manipulation, ~2.7% after)
  const t0 = path.points[0]!;
  const lastManip = manip[10]!;
  assert.ok(Math.abs(lastManip.ptSpotPrice / t0.ptSpotPrice - 1 + 0.0245) < 0.0005);
  assert.ok(Math.abs(c.spotMin.px / t0.ptSpotPrice - 1 + 0.0268) < 0.001);
  assert.ok(c.oracleMin.px < 0.9451 && c.oracleMin.px > 0.9449);
  // spec §5 says the oracle "had moved only −0.51% at the first liquidation". The path gives −0.51% at the LAST
  // MANIPULATION block (25,829,867) and −0.54% at the first liquidation block (25,829,868), where the oracle is read.
  assert.equal((lastManip.oraclePrice / t0.oraclePrice - 1).toFixed(4), '-0.0051');
  assert.equal((firstLiq.oraclePrice / t0.oraclePrice - 1).toFixed(4), '-0.0054');
});

test('PricePath and oracle_paths: end-of-block, unique blocks, USD at the named assumptions', () => {
  const eob = endOfBlockPoints(path.points);
  assert.equal(eob.length, path.coverage.uniqueBlocks);
  const pp = wamiaPricePath('usdc', path);
  assert.equal(pp.path.ticks.length, eob.length);
  assert.equal(pp.path.proxy, 'none');
  for (let i = 1; i < pp.path.ticks.length; i++) assert.ok(pp.path.ticks[i]!.block > pp.path.ticks[i - 1]!.block);
  assert.equal(pp.path.ticks[0]!.collateralPx, path.points[0]!.oraclePrice);
  assert.ok(pp.labels.some((l) => l.includes('LOAN_ASSET_USD')));
  // block 25,829,882 holds three plan txs; the tick is the last one
  const b882 = path.points.filter((p) => p.block === 25_829_882);
  assert.equal(b882.length, 3);
  assert.equal(pp.path.ticks.find((t) => t.block === 25_829_882)!.collateralPx, b882[2]!.oraclePrice);
  const rows = wamiaOraclePathRows(path);
  assert.equal(rows.length, eob.length);
  assert.equal(new Set(rows.map((r) => r.block)).size, rows.length);
  assert.ok(rows.every((r) => r.event_id === 'EV-4' && r.oracle_id === 'incumbent' && r.proxy === 'none' && !r.unpriceable));
  const y = wamiaImpliedYieldSeries(path);
  assert.ok(Math.abs(y[0]!.impliedYield - 0.10582876043473588) < 1e-15);
  assert.ok(Math.max(...y.map((p) => p.impliedYield)) > 0.213 && Math.max(...y.map((p) => p.impliedYield)) < 0.214);
  assert.ok(y.every((p) => Math.abs(p.lnImpliedRate - Math.log1p(p.impliedYield)) < 1e-15));
});

test('liquidations: 29 mainnet liquidation txs, borrower decoded for each, 20 borrowers; reconciled totals', () => {
  const l = loadWamiaLiquidations(fork);
  assert.equal(l.liquidations.length, 29);
  assert.ok(l.liquidations.every((x) => x.borrower !== null));
  const from = l.liquidations.reduce<Record<string, number>>((a, x) => { a[x.borrowerFrom!] = (a[x.borrowerFrom!] ?? 0) + 1; return a; }, {});
  assert.deepEqual(from, { marketparams_prefix_abi: 13, calldata_scan: 14, morpho_liquidate_abi: 2 });
  assert.equal(l.liquidations.filter((x) => x.market === 'usdc').length, 16);
  assert.equal(l.liquidations.filter((x) => x.market === 'usdt').length, 13);
  assert.equal(l.liquidations[0]!.block, E4_ANCHORS.firstLiquidation.block);
  assert.equal(Math.max(...l.liquidations.map((x) => x.block)), E4_ANCHORS.lastLiquidationIn3pFixture.block);
  assert.ok(l.liquidations.every((x) => x.repaidUsd === null && x.seizedPt === null && x.badDebtUsd === null));
  // the fork replay diverged: 13 of 29 liquidations reverted on anvil (all succeeded on mainnet)
  assert.equal(l.liquidations.filter((x) => x.forkReplayStatus === 'reverted').length, 13);
  const r = loadWamiaReconciliation();
  assert.equal(r.totalRepaidUsd.toFixed(6), '35906531.949202');
  assert.equal(r.perMarketRepaidUsd.usdc.toFixed(6), '35188279.705902');
  assert.equal(r.perMarketRepaidUsd.usdt.toFixed(4), '718252.2433');
  const b = wamiaLiquidatedBorrowers(l);
  assert.equal(b.length, 20);
  // repaid can't exceed the liquidated borrowers' t0 debt (plus a few minutes of interest)
  for (const m of ['usdc', 'usdt'] as const) {
    const debt = b.filter((x) => x.market === m).reduce((a, x) => a + x.debtAtT0Usd!, 0);
    assert.ok(r.perMarketRepaidUsd[m] <= debt * 1.0001, `${m}: repaid ${r.perMarketRepaidUsd[m]} vs t0 debt ${debt}`);
  }
});

test('venue_state (d): t0 only, borrow = Σ per-user borrow, supply / available / utilization null', () => {
  const { rows, labels } = wamiaVenueStateRows(fork);
  assert.equal(rows.length, 2);
  for (const r of rows) {
    assert.equal(r.block, 25_829_822);
    assert.equal(r.supply, null);
    assert.equal(r.available_liq, null);
    assert.equal(r.utilization, null);
    assert.equal(r.active, null, 'Aave reserve flags: null on a Morpho market');
    assert.equal(r.borrowing_enabled, null);
    assert.equal(r.accrued_to_treasury, null);
    assert.equal(r.proxy, 'none');
  }
  assert.ok(Math.abs(rows[0]!.borrow! + rows[1]!.borrow! - 76_825_796.645926) < 1e-3);
  assert.ok(labels.some((l) => l.includes('lower bound')));
});
