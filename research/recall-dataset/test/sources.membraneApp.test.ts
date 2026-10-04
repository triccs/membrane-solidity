// membrane-app oct10 loaders (.cache/membrane-app @ 28c674d): grid contract (spec §7.2), carried flags, nulls,
// measured extremes (README "Measured extremes"), census counts (spec §8.1), symbol mapping and the tick path.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  buildOct10PricePath, buildOct10TickPath, freshPrintCounts, HELD_AT_ONE, indexOfTs, loadOct10Evidence, loadOct10Manifest,
  loadOct10Protocols, loadOct10Series, nullCounts, oct10BlockClock, oct10OracleResidual, ORACLE_COLUMNS, priceAt,
  SYMBOL_TO_SERIES, tsOfIndex,
} from '../src/sources/membraneApp.ts';

const s = loadOct10Series();

test('grid: startTs 1760054400, 60 s, 2880 minutes; minute i ↔ startTs + 60·i', () => {
  assert.equal(s.startTs, 1_760_054_400);
  assert.equal(s.stepSeconds, 60);
  assert.equal(s.count, 2_880);
  assert.equal(tsOfIndex(0), 1_760_054_400);
  assert.equal(tsOfIndex(2_879), Date.parse('2025-10-11T23:59:00Z') / 1000);
  assert.equal(indexOfTs(1_760_054_400 + 59), 0);
  assert.equal(indexOfTs(1_760_054_400 + 60), 1);
  assert.equal(indexOfTs(1_760_054_399), null);
  assert.equal(indexOfTs(tsOfIndex(2_880)), null);
  assert.equal(s.meta.oracleSemantics, 'minute-start-in-force');
});

test('columns, carried flags and nulls', () => {
  assert.deepEqual(Object.keys(s.columns).sort(), ['btcOracle', 'btcSpot', 'btcSpotLow', 'ethOracle', 'ethSpot', 'ethSpotLow',
    'stethEthOracle', 'usdeOnchain', 'usdeSpot', 'usdeSpotLow', 'wstethOracle'].sort());
  assert.deepEqual(Object.keys(s.carried).sort(), [...ORACLE_COLUMNS].sort());
  // README caveat 0: fresh prints 183 ETH / 118 BTC / 22 stETH (wsteth follows ETH)
  assert.deepEqual(freshPrintCounts(s), { ethOracle: 183, btcOracle: 118, stethEthOracle: 22, wstethOracle: 183 });
  for (const col of ORACLE_COLUMNS) assert.equal(s.carried[col]![0], 1, `${col} minute 0 is carried by definition`);
  // carried[i] = 1 ⇒ the cell equals the previous minute's cell
  for (const col of ORACLE_COLUMNS) {
    const v = s.columns[col]!;
    for (let i = 1; i < s.count; i++) if (s.carried[col]![i] === 1) assert.equal(v[i], v[i - 1], `${col}[${i}]`);
  }
  assert.ok(Object.values(nullCounts(s)).every((n) => n === 0), 'this commit has no gaps');
  // wstethOracle = ethOracle × 1.215989 (meta.wstethSemantics), not stethEth × eth
  // (cells are stored to the cent, so compare after rounding)
  for (let i = 0; i < s.count; i++) {
    assert.ok(Math.abs(s.columns.wstethOracle![i]! - s.columns.ethOracle![i]! * 1.215989) <= 0.005 + 1e-9, `minute ${i}`);
  }
});

test('measured extremes match the dataset README', () => {
  const low = (c: string) => {
    let m = Infinity; let at = -1;
    s.columns[c]!.forEach((v, i) => { if (v !== null && v < m) { m = v; at = i; } });
    return [m, new Date(tsOfIndex(at) * 1000).toISOString().slice(0, 16)];
  };
  assert.deepEqual(low('ethOracle'), [3464.4, '2025-10-10T21:21']);
  assert.deepEqual(low('btcOracle'), [105157.16, '2025-10-10T21:24']);
  assert.deepEqual(low('ethSpot'), [3488.88, '2025-10-10T21:20']);
  assert.deepEqual(low('usdeSpot'), [0.6651, '2025-10-10T21:43']);
  assert.deepEqual(low('usdeOnchain'), [0.99683, '2025-10-10T22:56']);
});

test('priceAt forward-fills on read and never fills storage', () => {
  const col = [null, 2, null, null, 5, null];
  assert.equal(priceAt(col, 0), null);
  assert.equal(priceAt(col, 3), 2);
  assert.equal(priceAt(col, 5), 5);
  assert.equal(priceAt(col, 99), 5);
  assert.deepEqual(col, [null, 2, null, null, 5, null]);
});

test('symbol → series map is membrane-app scenario.ts verbatim; unpriced symbols are reported', () => {
  assert.deepEqual(SYMBOL_TO_SERIES, { WETH: 'ethOracle', ETH: 'ethOracle', WBTC: 'btcOracle', cbBTC: 'btcOracle', USDe: 'usdeSpot', wstETH: 'wstethOracle' });
  assert.deepEqual(HELD_AT_ONE, ['USDC', 'USDT', 'DAI', 'USDS', 'GHO', 'sDAI', 'sUSDS']);
  const { path, unpriced } = buildOct10PricePath(s, loadOct10Manifest(), ['WETH', 'USDC', 'sUSDe', 'USDe', 'WETH']);
  assert.deepEqual(Object.keys(path.series), ['WETH', 'USDC', 'USDe']);
  assert.deepEqual(unpriced, ['sUSDe']);
  assert.equal(path.series.WETH, s.columns.ethOracle);
  assert.ok(path.series.USDC!.every((v) => v === 1));
  assert.equal(path.provenance.kind, 'dataset');
});

test('tick path: WETH/USDC over the grid, blocks interpolated and monotone, marketPx from spot', () => {
  const t = buildOct10TickPath('WETH', 'USDC');
  assert.equal(t.path.ticks.length, 2_880);
  assert.deepEqual(t.unpriced, []);
  assert.equal(t.carriedMinutes, 2_880 - 183);
  for (let i = 1; i < t.path.ticks.length; i++) {
    assert.ok(t.path.ticks[i]!.block > t.path.ticks[i - 1]!.block);
    assert.equal(t.path.ticks[i]!.ts - t.path.ticks[i - 1]!.ts, 60);
  }
  const i2121 = indexOfTs(Date.parse('2025-10-10T21:21:00Z') / 1000)!;
  assert.equal(t.path.ticks[i2121]!.collateralPx, 3464.4);
  assert.equal(t.path.ticks[i2121]!.marketPx, s.columns.ethSpot![i2121]);
  // a block between kaskad anchors (first Aave liquidation 23,549,836 @ 20:53:23Z and ETH low 23,549,973 @ 21:20:59Z)
  const clock = oct10BlockClock();
  assert.deepEqual(clock.blockAt(1_760_129_603), { block: 23_549_836, estimated: false });
  const b = clock.blockAt(Date.parse('2025-10-10T21:00:00Z') / 1000);
  assert.ok(b.estimated && b.block > 23_549_836 && b.block < 23_549_973);
  // unpriced pair
  const u = buildOct10TickPath('sUSDe', 'USDC');
  assert.equal(u.path.ticks.length, 0);
  assert.deepEqual(u.unpriced, ['sUSDe']);
  // USDe is priced from Binance spot and labeled
  const e = buildOct10TickPath('USDe', 'USDT', { fromIndex: 1_300, toIndex: 1_310 });
  assert.equal(e.path.ticks.length, 11);
  assert.ok(e.labels.some((l) => l.includes('usdeSpot')));
  assert.equal(e.path.ticks[0]!.marketPx, s.columns.usdeOnchain![1_300]);
});

test('protocols.json: params at block 23,543,615; Aave reserves listed; measured repay distributions', () => {
  const p = loadOct10Protocols();
  assert.equal(p.readBlock, 23_543_615);
  assert.equal(p.readBlockTimestamp, 1_760_054_399);
  assert.deepEqual(Object.keys(p.aaveV3.reserves).sort(), ['USDC', 'USDT', 'WBTC', 'WETH', 'wstETH']);
  assert.equal(Object.keys(p.morphoBlue.markets).length, 129);
  assert.equal(p.measuredLiquidations.aaveV3!.events, 3_111);
  assert.equal(p.measuredLiquidations.morphoBlue!.events, 886);
  assert.equal(p.aaveV3.reserves.WETH!.liquidationThresholdPct, 83);
});

test('evidence.json: 2,350 cohort rows, 1,751 included; USDe-family census = 2 accounts, $19.9K Aave-closed', () => {
  const e = loadOct10Evidence();
  assert.equal(e.cohort.length, 2_350);
  assert.equal(e.cohort.filter((r) => !r.excluded).length, 1_751);
  assert.equal(e.meta.accounts, 1_751);
  assert.equal(e.meta.sourceEvents, 3_111);
  const usde = e.cohort.filter((r) => r.collSymbol === 'USDe' || r.collSymbol === 'sUSDe');
  assert.equal(usde.length, 2);
  assert.equal(Math.round(usde.reduce((a, r) => a + r.aaveClosedUsd, 0) / 100) / 10, 19.9e3 / 1000);
  // every row's t0Index is on the grid and t0Ts = startTs + 60·t0Index
  for (const r of e.cohort) assert.equal(r.t0Ts, tsOfIndex(r.t0Index));
  const resid = oct10OracleResidual(e);
  assert.equal(resid.points, 107);
  assert.equal(resid.exactMatches, 0);
  assert.equal(resid.medianAbs, 0.008147);
});
