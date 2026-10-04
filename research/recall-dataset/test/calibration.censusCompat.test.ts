// Unit tests for the census_compat mechanism (src/calibration/censusCompat.ts + vendored curePath/membrane).
// Edge cases marked [membrane-app] are copied from membrane-app evm-migration @ 28c674d1
// scripts/tests/position-sim.test.ts (line numbers given), re-expressed in node:test.

import { test } from 'node:test';
import assert from 'node:assert/strict';

import { DelayTimer, cureWalk } from '../src/calibration/vendor/curePath.ts';
import {
  BORROW_LTV_GAP,
  CURE_WINDOW_SECONDS,
  LIQ_DEBT_MINIMUM_USD,
  applyDebtMinimum,
  membraneRepayValue,
} from '../src/calibration/vendor/membrane.ts';
import {
  CENSUS_BAND,
  CENSUS_DEBT_MIN_USD,
  CENSUS_DELAY_S,
  CENSUS_GAP,
  CENSUS_LT_MAX,
  CENSUS_LT_MIN,
  CENSUS_MAX_SALES,
  CENSUS_PATH_PROXY,
  ROUND_HALF,
  buildCensusInput,
  buildRatios,
  censusCompatEngine,
  censusCompatRun,
  censusPositionInit,
  censusPriceClass,
  censusSeriesFor,
  censusTickPath,
  estimateLine,
  perturbWalk,
  toEngineInput,
} from '../src/calibration/censusCompat.ts';
import { loadCensus } from '../src/calibration/censusData.ts';
import type { EvidenceRow, Oct10Prices } from '../src/calibration/censusData.ts';

const close = (a: number, b: number, msg: string, eps = 1e-6) =>
  assert.ok(Math.abs(a - b) < eps, `${msg}: got ${a}, want ${b}`);

// position-sim.test.ts:85-93
const walkBase = { line: 0.8, band: 0.04, delaySeconds: CURE_WINDOW_SECONDS, stepSeconds: 60, gap: BORROW_LTV_GAP };
const flatAfter = (r: number, n: number) => [1, ...new Array<number>(n).fill(r)];

// ------------------------------------------------------------------------------- census constants

test('census_compat constants are the census values (spec §8.2)', () => {
  close(CENSUS_BAND, 0.04, 'band 4%');
  assert.equal(CENSUS_DELAY_S, 28_800);
  close(CENSUS_GAP, 0.03, 'B = M - 3pp');
  assert.equal(CENSUS_DEBT_MIN_USD, 2000);
  assert.equal(CENSUS_MAX_SALES, 20);
  assert.equal(Math.ceil(CENSUS_DELAY_S / 60), 480, '480 grid steps');
  assert.equal(LIQ_DEBT_MINIMUM_USD, CENSUS_DEBT_MIN_USD);
});

// ------------------------------------------------------------------------------- DelayTimer

test('DelayTimer: arm → hold → sell at expiry exactly delaySteps later', () => {
  const t = new DelayTimer({ line: 0.8, band: 0.04, delaySteps: 480 });
  assert.deepEqual(t.step(0, 0.81), { kind: 'arm' });
  assert.equal(t.armed, true);
  assert.deepEqual(t.step(1, 0.81), { kind: 'hold' });
  assert.deepEqual(t.step(479, 0.83), { kind: 'hold' }, '0.83 is under the 0.832 break line');
  assert.deepEqual(t.step(480, 0.81), { kind: 'sell', reason: 'expiry' });
  assert.equal(t.armed, false, 'the sale deletes the timer');
  assert.equal(t.breaches, 1);
});

test('DelayTimer: the break test is strict and multiplicative (line x (1 + band))', () => {
  const at = new DelayTimer({ line: 0.8, band: 0.04, delaySteps: 480 });
  assert.equal(at.breakLine, 0.8 * 1.04);
  assert.deepEqual(at.step(0, 0.8 * 1.04), { kind: 'arm' }, 'exactly at the break line is still inside');
  const past = new DelayTimer({ line: 0.8, band: 0.04, delaySteps: 480 });
  assert.deepEqual(past.step(0, 0.8 * 1.04 + 1e-12), { kind: 'sell', reason: 'band' }, 'Immediate');
  assert.equal(past.breaches, 1, 'an immediate sale still counts a breach');
  assert.equal(past.armed, false);
});

test('DelayTimer: a return to <= line clears at once (save), and a later breach re-arms fresh', () => {
  const t = new DelayTimer({ line: 0.8, band: 0.04, delaySteps: 480 });
  t.step(0, 0.81);
  assert.deepEqual(t.step(5, 0.8), { kind: 'save' }, 'ltv == line is a recovery (<=)');
  assert.equal(t.firstCureIndex, 5);
  assert.equal(t.armed, false);
  assert.deepEqual(t.step(6, 0.79), { kind: 'none' });
  assert.deepEqual(t.step(10, 0.81), { kind: 'arm' }, 'fresh delay');
  assert.deepEqual(t.step(489, 0.81), { kind: 'hold' }, 'the old expiry (480) no longer binds');
  assert.deepEqual(t.step(490, 0.81), { kind: 'sell', reason: 'expiry' });
  assert.equal(t.breaches, 2);
  assert.equal(t.firstCureIndex, 5, 'firstCureIndex keeps the FIRST recovery');
});

test('DelayTimer: band break while armed sells (BrokeWindow); a position under its line after a sale is not a cure', () => {
  const t = new DelayTimer({ line: 0.8, band: 0.04, delaySteps: 480 });
  t.step(0, 0.81);
  assert.deepEqual(t.step(3, 0.9), { kind: 'sell', reason: 'band' });
  assert.deepEqual(t.step(4, 0.77), { kind: 'none' }, 'sold down to the cap: nothing armed, not a save');
  assert.equal(t.firstCureIndex, null);
});

test('DelayTimer noEarlyClear: recovery does not clear; the original expiry stands; no re-arm', () => {
  const t = new DelayTimer({ line: 0.8, band: 0.04, delaySteps: 10, noEarlyClear: true });
  t.step(0, 0.81);
  assert.deepEqual(t.step(3, 0.79), { kind: 'hold' }, 'nobody called the clear');
  assert.equal(t.firstCureIndex, 3, 'the recovery is still recorded');
  assert.deepEqual(t.step(5, 0.81), { kind: 'hold' }, 'a re-breach does not restart the timer');
  assert.deepEqual(t.step(10, 0.79), { kind: 'sell', reason: 'expiry' }, 'expiry binds even while under the line');
  assert.equal(t.breaches, 1);
});

test('DelayTimer: clearAfterSale disarms; delaySteps rounds and floors at 1', () => {
  const t = new DelayTimer({ line: 0.8, band: 0.04, delaySteps: 0.2 });
  assert.equal(t.delaySteps, 1);
  t.step(0, 0.81);
  t.clearAfterSale();
  assert.equal(t.armed, false);
  assert.equal(new DelayTimer({ line: 0.8, band: 0.04, delaySteps: 479.6 }).delaySteps, 480);
});

// ------------------------------------------------------------------------------- cureWalk [membrane-app]

test('[membrane-app :95-116] the break line is line x (1 + band), not line + band', () => {
  const inside = cureWalk({ ...walkBase, debtUsd: 831, collateralUsd: 1000, ratios: flatAfter(1, 10) });
  assert.notEqual(inside.outcome, 'sold-at-t0', '83.1% is inside a 83.2% break line');
  const outside = cureWalk({ ...walkBase, debtUsd: 835, collateralUsd: 1000, ratios: flatAfter(1, 10) });
  assert.equal(outside.outcome, 'sold-at-t0', '83.5% is past it — an additive band would have held');
});

test('[membrane-app :118-123] a breach already past the band at t0 gets no window at all', () => {
  const r = cureWalk({ ...walkBase, debtUsd: 900, collateralUsd: 1000, ratios: flatAfter(2, 600) });
  assert.equal(r.outcome, 'sold-at-t0');
  assert.equal(r.closedAtIndex, 0);
  close(r.closedUsd, membraneRepayValue(900, 1000, 0.77), 'the one-repay figure', 1e-9);
  assert.equal(r.breaches, 1);
  assert.equal(r.sales, 1);
});

test('[membrane-app :125-132] an account under its own line at t0 keeps the one-repay treatment', () => {
  const r = cureWalk({ ...walkBase, debtUsd: 700, collateralUsd: 1000, ratios: flatAfter(1, 600) });
  assert.equal(r.outcome, 'sold-immediately-unlocated-line');
  close(r.closedUsd, membraneRepayValue(700, 1000, 0.77), 'still repaid to cap', 1e-9);
  assert.equal(r.minutesToFirstCure, null);
  assert.equal(r.breaches, 0);
});

test('[membrane-app :134-138] no price series falls back to one repay, never a cure', () => {
  const r = cureWalk({ ...walkBase, debtUsd: 810, collateralUsd: 1000, ratios: null });
  assert.equal(r.outcome, 'sold-immediately-no-series');
  close(r.closedUsd, membraneRepayValue(810, 1000, 0.77), 'one repay to cap', 1e-9);
  const one = cureWalk({ ...walkBase, debtUsd: 810, collateralUsd: 1000, ratios: [1] });
  assert.equal(one.outcome, 'sold-immediately-no-series', 'a one-cell series is no series');
});

test('[membrane-app :140-151] in band and inside the window, nothing is sold', () => {
  const r = cureWalk({ ...walkBase, debtUsd: 810, collateralUsd: 1000,
    ratios: [1, ...new Array<number>(99).fill(1), ...new Array<number>(50).fill(1.2)] });
  assert.equal(r.outcome, 'cured-then-held');
  assert.equal(r.closedUsd, 0);
  assert.equal(r.closedAtIndex, null);
  assert.equal(r.minutesToFirstCure, 100);
});

test('[membrane-app :153-169] the window expires into a sale priced at THAT minute', () => {
  const r = cureWalk({ ...walkBase, debtUsd: 810, collateralUsd: 1000, ratios: flatAfter(0.99, 600) });
  assert.equal(r.outcome, 'sold-at-expiry');
  assert.equal(r.closedAtIndex, 480, '28800 s / 60 s');
  close(r.closedUsd, membraneRepayValue(810, 990, 0.77), 'sized at minute 480', 1e-9);
});

test('[membrane-app :171-180] breaking the band during the window sells at once', () => {
  const r = cureWalk({ ...walkBase, debtUsd: 810, collateralUsd: 1000,
    ratios: [1, ...new Array<number>(9).fill(1), ...new Array<number>(600).fill(0.9)] });
  assert.equal(r.outcome, 'sold-at-band');
  assert.equal(r.closedAtIndex, 10);
});

test('[membrane-app :182-192] a recovery re-arms the window — the delay is not one-shot', () => {
  const ratios = [1, ...new Array<number>(9).fill(1), ...new Array<number>(10).fill(1.2), ...new Array<number>(700).fill(1)];
  const r = cureWalk({ ...walkBase, debtUsd: 810, collateralUsd: 1000, ratios });
  assert.equal(r.outcome, 'sold-at-expiry');
  assert.equal(r.closedAtIndex, 500);
  assert.equal(r.minutesToFirstCure, 10);
  assert.equal(r.breaches, 2);
});

test('[membrane-app :194-198] a grid that ends inside an unresolved window SELLS', () => {
  const r = cureWalk({ ...walkBase, debtUsd: 810, collateralUsd: 1000, ratios: flatAfter(1, 60) });
  assert.equal(r.outcome, 'sold-at-grid-end');
  assert.equal(r.closedAtIndex, 60);
});

test('[membrane-app :200-206] an oracle gap carries the last print and does not stop the clock', () => {
  const ratios: (number | null)[] = flatAfter(0.99, 600);
  for (let i = 100; i < 200; i++) ratios[i] = null;
  const r = cureWalk({ ...walkBase, debtUsd: 810, collateralUsd: 1000, ratios });
  assert.equal(r.outcome, 'sold-at-expiry');
  assert.equal(r.closedAtIndex, 480);
});

test('[membrane-app :400-422] a repay restores the cap, so the walk can sell again; maxSales only reduces', () => {
  const ratios: number[] = [];
  for (let i = 0; i < 1200; i++) ratios.push(i < 20 ? 1 - i * 0.004 : i < 600 ? 0.93 : 0.93 - (i - 600) * 0.0004);
  const common = { ...walkBase, debtUsd: 1_000_000, collateralUsd: 1_250_000, ratios };
  const once = cureWalk({ ...common, maxSales: 1 });
  const many = cureWalk({ ...common, maxSales: 20 });
  assert.ok(many.sales >= once.sales);
  assert.ok(many.closedUsd >= once.closedUsd - 1e-6);
  assert.equal(many.closedAtIndex, once.closedAtIndex);
  assert.equal(many.outcome, once.outcome);
});

test('[membrane-app :425-445] noEarlyClear never closes less than the instant-clear model', () => {
  const ratios: number[] = [];
  for (let i = 0; i < 700; i++) ratios.push(i < 5 ? 1 - i * 0.008 : i < 60 ? 0.96 + i * 0.0006 : 1.01);
  const common = { ...walkBase, delaySeconds: 3600, debtUsd: 1_000_000, collateralUsd: 1_250_000, ratios };
  const instant = cureWalk(common);
  const never = cureWalk({ ...common, noEarlyClear: true });
  assert.ok(never.closedUsd >= instant.closedUsd - 1e-6);
});

test('cureWalk: a delay that is not a whole number of steps rounds UP to the next grid point', () => {
  const r = cureWalk({ ...walkBase, delaySeconds: 28_801, debtUsd: 810, collateralUsd: 1000, ratios: flatAfter(0.99, 600) });
  assert.equal(r.closedAtIndex, 481);
});

test('cureWalk: the sale cap stops at 20 even when the path keeps breaching', () => {
  const ratios: number[] = [1];
  for (let i = 1; i < 2000; i++) ratios.push(ratios[i - 1] * 0.995); // a slow, endless slide
  const r = cureWalk({ ...walkBase, debtUsd: 10_000_000, collateralUsd: 12_300_000, ratios, debtMinimumUsd: 0, maxSales: 20 });
  assert.equal(r.sales, 20);
});

// ------------------------------------------------------------------------------- repay + floor [membrane-app]

test('[membrane-app :95-108] membraneRepayValue is the Solidity form D(L-B)/(L(1-B)), not the Rust one', () => {
  const loan = 100_000, coll = 125_000, B = 0.77, L = loan / coll;
  const got = membraneRepayValue(loan, coll, B);
  close(got, (loan * (L - B)) / (L * (1 - B)), 'Solidity form');
  assert.ok(got > (loan * (L - B)) / L + 1, 'repays more than the Rust form');
  close((loan - got) / (coll - got), B, 'post-repay LTV lands on B');
});

test('[membrane-app :129-134] zero under the cap, all collateral when underwater (census), whole debt with no collateral', () => {
  close(membraneRepayValue(70_000, 100_000, 0.77), 0, 'under the cap');
  close(membraneRepayValue(110_000, 100_000, 0.77), 100_000, 'underwater: census repays the COLLATERAL value');
  close(membraneRepayValue(0, 100_000, 0.77), 0, 'no debt');
  close(membraneRepayValue(50_000, 0, 0.77), 50_000, 'no collateral');
});

test('[membrane-app :374-389] the debt floor and remainder guard escalate exactly as the census does', () => {
  close(applyDebtMinimum(5_000, 100_000, 2_000), 5_000, 'a normal chunk passes');
  close(applyDebtMinimum(500, 100_000, 2_000), 2_000, 'lifted to the floor');
  close(applyDebtMinimum(500, 1_500, 2_000), 1_500, 'loan under the floor: whole loan');
  close(applyDebtMinimum(500, 3_000, 2_000), 3_000, 'stranded remainder: whole loan');
  close(applyDebtMinimum(9_000, 10_000, 2_000), 10_000, 'remainder guard');
  close(applyDebtMinimum(500, 100_000, 0), 500, 'floor off');
  close(applyDebtMinimum(8_000, 10_000, 2_000), 8_000, 'remainder exactly at the floor stands (strict <)');
});

test('[membrane-app :391-397] membraneRepayValue routes through the floor; a solvent position is never escalated', () => {
  close(membraneRepayValue(1_000, 1_190, 0.77, LIQ_DEBT_MINIMUM_USD), 1_000, '$1,000 loan closed whole');
  close(membraneRepayValue(700, 10_000, 0.77, LIQ_DEBT_MINIMUM_USD), 0, 'solvent stays zero');
});

// ------------------------------------------------------------------------------- row rebuild

const files = loadCensus();
const prices: Oct10Prices = files.prices;
const find = (prefix: string, pred: (r: EvidenceRow) => boolean = () => true): EvidenceRow => {
  const r = files.evidence.cohort.find((x) => x.user.startsWith(prefix) && pred(x));
  assert.ok(r, `census row ${prefix} present`);
  return r;
};

test('symbol → series and price class follow build-evidence.ts:67-186, 286-293', () => {
  assert.equal(censusSeriesFor('wstETH', prices), prices.columns.wstethOracle);
  assert.equal(censusSeriesFor('WETH', prices), prices.columns.ethOracle);
  assert.equal(censusSeriesFor('weETH', prices), prices.columns.ethOracle, 'ETH proxy');
  assert.equal(censusSeriesFor('cbBTC', prices), prices.columns.btcOracle, 'BTC proxy');
  const flat = censusSeriesFor('USD₮0', prices);
  assert.ok(flat && flat.every((v) => v === 1) && flat.length === prices.count, 'stables are a flat 1.0 series');
  assert.equal(censusSeriesFor('AAVE', prices), null);
  assert.equal(censusSeriesFor('USDe', prices), null, 'the census does NOT price USDe (it is not in its sets)');
  assert.equal(censusPriceClass('wstETH'), 'exact');
  assert.equal(censusPriceClass('rETH'), 'proxied');
  assert.equal(censusPriceClass('DAI'), 'stableFlat');
  assert.equal(censusPriceClass('ARB'), 'unpriced');
});

test('buildRatios: index 0 is exactly 1; a stable debt leg leaves cs/pLiqC; a stable collateral leg inverts the debt leg', () => {
  const cs = [10, 11, 12, 9];
  const r = buildRatios(0, cs, [1, 1, 1, 1], 10, 1, 4);
  assert.deepEqual(r, [1, 1.1, 1.2, 0.9]);
  const inv = buildRatios(1, [1, 1, 1, 1], [5, 5, 4, 10], 1, 5, 4);
  assert.deepEqual(inv, [1, 1.25, 0.5]);
  assert.equal(buildRatios(3, cs, cs, 10, 1, 4), null, 'fewer than two cells: no series');
  assert.equal(buildRatios(0, null, cs, 10, 1, 4), null, 'unpriced collateral: no series');
  assert.equal(buildRatios(0, cs, cs, null, 1, 4), null, 'no p_liq: no series');
});

test('estimateLine: the hf line is coupled to the walk D/C on an unrebased row, so ltv0 > line iff hf < 1', () => {
  const row = find('0xa740c1');
  const l = estimateLine(row);
  assert.equal(l.source, 'hf_snapshot');
  assert.equal(l.coupled, true);
  assert.ok(l.agreesWithLiqLine);
  close(l.value, (row.healthFactor * row.snapshotDebtUsd) / row.snapshotCollateralUsd, 'hf x D / C', 1e-15);
  close(l.relErr, ROUND_HALF.hf6 / row.healthFactor, 'coupled: hf rounding only', 1e-15);
  const ltv0 = row.debtUsd / row.collateralUsd;
  assert.equal(ltv0 > l.value, row.healthFactor < 1);
  const ll = estimateLine(row, 'liqLine');
  assert.equal(ll.value, row.liqLine);
  assert.equal(ll.coupled, false);
});

test('estimateLine: a rebased row carries the snapshot cents in its relErr; a $0.00 row falls back to liqLine and is flagged missing', () => {
  const rebased = find('0x4d43aa');
  const l = estimateLine(rebased);
  assert.equal(l.coupled, false);
  assert.ok(l.relErr > ROUND_HALF.hf6 / rebased.healthFactor);
  const dust = files.evidence.cohort.find((r) => r.debtUsd === 0 && r.collateralUsd === 0);
  assert.ok(dust, 'the census has a row whose USD rounds to $0.00');
  const inp = buildCensusInput(dust, prices);
  assert.equal(inp.line.source, 'liqLine_5dp');
  assert.deepEqual(inp.missing, ['usd_below_cent']);
});

test('perturbWalk: on a coupled row the line moves with D and C; px scales every ratio after t0 only', () => {
  const inp = buildCensusInput(find('0x2b5fe212', (r) => !r.excluded), prices);
  assert.equal(inp.line.coupled, true);
  const up = perturbWalk(inp, { debt: 1 });
  close(up.line / inp.walk.line, up.debtUsd / inp.walk.debtUsd, 'line ∝ D', 1e-15);
  assert.equal(up.debtUsd, inp.walk.debtUsd + 0.005);
  const px = perturbWalk(inp, { px: 1 });
  assert.ok(px.ratios && inp.walk.ratios);
  assert.equal(px.ratios[0], 1);
  close((px.ratios[5] as number) / (inp.walk.ratios[5] as number), 1 + inp.ratioRelErr, 'scaled', 1e-15);
  const none = perturbWalk(inp, {});
  assert.deepEqual(none, inp.walk);
});

// ------------------------------------------------------------------------------- census exemplars [membrane-app]

test('[membrane-app :572-595] 0x2b5fe212 (largest included sold-at-band) reproduces exactly', () => {
  const row = find('0x2b5fe212', (r) => !r.excluded);
  const r = censusCompatRun(buildCensusInput(row, prices));
  assert.equal(r.outcome, 'sold-at-band');
  assert.equal(r.closedAtIndex, row.closedAtIndex);
  assert.equal(r.sales, row.sales);
  assert.equal(r.breaches, row.breaches);
  assert.ok(Math.abs(r.closedUsd - row.membraneClosedUsd) / row.membraneClosedUsd < 1e-5, 'closed USD within 10 ppm');
});

test('[membrane-app :597-618] 0xf83d2d61 (largest included two-sale row) reproduces exactly', () => {
  const row = find('0xf83d2d61', (r) => !r.excluded);
  const r = censusCompatRun(buildCensusInput(row, prices));
  assert.equal(row.sales, 2);
  assert.equal(r.sales, 2);
  assert.equal(r.closedAtIndex, row.closedAtIndex);
  assert.equal(r.outcome, row.outcome);
  assert.ok(Math.abs(r.closedUsd - row.membraneClosedUsd) / row.membraneClosedUsd < 1e-5);
});

test('[membrane-app :620-642] 0xa740c1 (wstETH, cured-then-held) never sells', () => {
  const row = find('0xa740c1', (r) => r.outcome === 'cured-then-held');
  const r = censusCompatRun(buildCensusInput(row, prices));
  assert.equal(r.outcome, 'cured-then-held');
  assert.equal(r.closedUsd, 0);
  assert.equal(r.sales, 0);
  assert.equal(r.breaches, row.breaches);
  assert.equal(r.minutesToFirstCure, row.minutesToFirstCure);
});

test('[membrane-app :537-570] 0x4d43aa (wstETH, rebased back under its line) is excluded', () => {
  const row = find('0x4d43aa');
  const r = censusCompatRun(buildCensusInput(row, prices));
  assert.equal(row.excluded, true);
  assert.equal(r.excluded, true);
  assert.equal(r.outcome, 'sold-immediately-unlocated-line');
});

// ------------------------------------------------------------------------------- engine views

test('censusTickPath / censusPositionInit: one tick per grid minute from t0, value = collateralUsd x ratio, E = 0', () => {
  const row = find('0xf83d2d61', (r) => !r.excluded);
  const inp = buildCensusInput(row, prices);
  const path = censusTickPath(inp);
  assert.ok(path && inp.walk.ratios);
  assert.equal(path.ticks.length, inp.walk.ratios.length);
  assert.equal(path.ticks.length, prices.count - row.t0Index);
  assert.equal(path.proxy, CENSUS_PATH_PROXY);
  assert.equal(path.ticks[0].collateralPx, 1);
  assert.equal(path.ticks[0].ts, row.t0Ts);
  assert.equal(path.ticks[7].ts - path.ticks[6].ts, 60);
  assert.equal(path.ticks[3].block, row.t0Index + 3, 'synthetic block = grid index');
  assert.equal(path.ticks[10].collateralPx, inp.walk.ratios[10]);
  const pos = censusPositionInit(inp);
  assert.equal(pos.deployedUsd, 0);
  assert.equal(pos.collateralUnits * path.ticks[10].collateralPx, inp.walk.collateralUsd * (inp.walk.ratios[10] as number));
  const unpriced = buildCensusInput(files.evidence.cohort.find((r) => !r.priced) as EvidenceRow, prices);
  assert.equal(censusTickPath(unpriced), null);
});

test('censusTickPath carries a gap forward like curePath.ts:391', () => {
  const inp = buildCensusInput(find('0xf83d2d61', (r) => !r.excluded), prices);
  const ratios = [...(inp.walk.ratios as number[])];
  ratios[4] = null as unknown as number;
  const path = censusTickPath({ ...inp, walk: { ...inp.walk, ratios } });
  assert.ok(path);
  assert.equal(path.ticks[4].collateralPx, ratios[3]);
});

test('censusCompatEngine on an engine input equals censusCompatRun', () => {
  const inp = buildCensusInput(find('0x2b5fe212', (r) => !r.excluded), prices);
  const e = toEngineInput(inp);
  assert.ok(e.path);
  assert.deepEqual(censusCompatEngine(e), censusCompatRun(inp));
});

test('every cohort row passed the census line filter 0.3 <= LT <= 0.95 (build-evidence.ts:571)', () => {
  for (const row of files.evidence.cohort) {
    const e = estimateLine(row);
    const tol = e.value * e.valueRelErr; // cents on a $231 snapshot move LT by ~2e-5
    assert.ok(e.value >= CENSUS_LT_MIN - tol && e.value <= CENSUS_LT_MAX + tol, `${row.user} LT ${e.value} ± ${tol}`);
    assert.ok(e.agreesWithLiqLine, `${row.user}: hf x D / C agrees with the published liqLine`);
  }
});
