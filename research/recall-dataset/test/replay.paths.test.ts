// E4 oracle paths (src/replay/paths.ts): TWAP semantics, the incumbent-oracle model against Wamia's observed oracle,
// the ESA band, the capped-discount recursion, the EV-4s scenario, the tick schedule and the proxy labels.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  BASE_STEP_S, CAPPED_STEP_S, ESA_BASELINE_APR, ESA_MAX_APR, EV4S_APY_END, EV4S_RAMP_S, EV4_DURATION_S, TICK_SCHEDULE,
  buildE4Paths, buildOracleSeries, cappedApySeries, esaAt, ev4RateGrid, ev4sApy, ev4sRateGrid, fixedCurveAt, gridIndex,
  incumbentAt, largestOracleGap, maxProxy, oraclePathRows, ptToAsset, spotAt, tauYears, tickIndexes, twapLn,
  validateIncumbentModel,
} from '../src/replay/paths.ts';
import type { RateGrid } from '../src/replay/paths.ts';
import { loadWamiaBaselinePath, endOfBlockPoints } from '../src/sources/wamia.ts';
import { E4_ANCHORS, E4_PT_EXPIRY_TS } from '../src/sources/events.ts';

const points = loadWamiaBaselinePath().points;
const ev4 = ev4RateGrid(points);
const ev4s = ev4sRateGrid(points[0].impliedYield);

/** A hand grid: rate 0.1 for the first 10 steps, then 0.2. */
function stepGrid(): RateGrid {
  const ln = new Float64Array(400);
  for (let k = 0; k < ln.length; k++) ln[k] = k < 10 ? 0.1 : 0.2;
  const cum = new Float64Array(ln.length + 1);
  for (let k = 0; k < ln.length; k++) cum[k + 1] = cum[k] + ln[k] * BASE_STEP_S;
  return { event: 'EV-4', t0: 1000, stepS: BASE_STEP_S, ln, cum, observedUntilTs: null, blockAt: (t) => t };
}

test('twapLn: time-weighted mean of the rate in force, flat at the t0 rate before t0 (OracleLib.transform)', () => {
  const g = stepGrid();
  // At k = 10 the 120 s window covers steps 0..9, all at 0.1.
  assert.equal(twapLn(g, 10, 120), 0.1);
  // At k = 15 a 120 s window covers steps 5..14: five at 0.1, five at 0.2.
  assert.ok(Math.abs(twapLn(g, 15, 120) - 0.15) < 1e-15);
  // Before t0 the rate is ln[0] (PRE_EVENT_RATE_PROXY): at k = 5 a 120 s window is 5 pre-t0 steps + 5 steps, all 0.1.
  assert.ok(Math.abs(twapLn(g, 5, 120) - 0.1) < 1e-15);
  assert.throws(() => twapLn(g, 5, 100), /multiple of the grid step/);
});

test('incumbent model reproduces Wamia\'s observed Morpho oracle at every on-grid point (EV-4)', () => {
  const v = validateIncumbentModel(points, ev4);
  assert.ok(v.points >= 70, `compared ${v.points} points`);
  assert.ok(v.maxRelErr < 1e-9, `max rel err ${v.maxRelErr}`);
  // At t0 the oracle equals spot (the 900 s TWAP was flat), and spot is (1 + y)^−τ.
  assert.ok(Math.abs(incumbentAt(ev4, 0) - points[0].ptSpotPrice) < 1e-12);
  assert.ok(Math.abs(spotAt(ev4, 0) - points[0].ptSpotPrice) < 1e-12);
  assert.ok(Math.abs(spotAt(ev4, 0) - Math.pow(1 + points[0].impliedYield, -tauYears(E4_ANCHORS.t0.ts))) < 1e-12);
});

test('EV-4 grid holds the last Wamia state after its last point; blocks are exact at Wamia anchors', () => {
  const pts = endOfBlockPoints(points);
  const last = pts[pts.length - 1];
  const kEnd = gridIndex(ev4, E4_ANCHORS.t0.ts + EV4_DURATION_S);
  assert.equal(ev4.ln[kEnd], last.lnImpliedRate);
  assert.equal(ev4.observedUntilTs, last.ts);
  for (const p of pts.slice(0, 20)) assert.equal(ev4.blockAt(p.ts), p.block);
});

test('EV-4s: APY ramps linearly from the t0 value to 20.37% over 6 h, then holds; PT = (1 + r)^−τ', () => {
  const t0 = E4_ANCHORS.t0.ts;
  const apy0 = points[0].impliedYield;
  assert.equal(ev4sApy(t0, t0, apy0), apy0);
  assert.ok(Math.abs(ev4sApy(t0 + EV4S_RAMP_S / 2, t0, apy0) - (apy0 + EV4S_APY_END) / 2) < 1e-15);
  assert.equal(ev4sApy(t0 + EV4S_RAMP_S, t0, apy0), EV4S_APY_END);
  assert.equal(ev4sApy(t0 + 3 * 86_400, t0, apy0), EV4S_APY_END);
  const k = gridIndex(ev4s, t0 + EV4S_RAMP_S);
  assert.ok(Math.abs(spotAt(ev4s, k) - Math.pow(1 + EV4S_APY_END, -tauYears(t0 + EV4S_RAMP_S))) < 1e-12);
  // τ decays in real time: the held-rate price rises after the ramp.
  assert.ok(spotAt(ev4s, ev4s.ln.length - 1) > spotAt(ev4s, k));
});

test('ESA: PT→asset over the 3,600 s TWAP, unpriceable outside [1 − max·τ, 1 − baseline·τ]', () => {
  const t0 = E4_ANCHORS.t0.ts;
  const tau = (E4_PT_EXPIRY_TS - t0) / (365 * 86_400);
  const p0 = esaAt(ev4, 0, ESA_MAX_APR.membrane_esa_max15);
  assert.equal(p0.unpriceable, false);
  assert.ok(Math.abs(p0.px - ptToAsset(ev4.ln[0], t0)) < 1e-15);
  // The band edges at t0 (hand values): ceiling 1 − 0.03τ, floor15 1 − 0.15τ; spot 0.97099 sits inside.
  assert.ok(p0.px < 1 - ESA_BASELINE_APR * tau && p0.px > 1 - 0.15 * tau);
  // After the attack the 1 h TWAP falls under the 15%/yr floor and stays there (held state): unpriceable.
  const kLate = gridIndex(ev4, t0 + 3 * 3600);
  assert.equal(esaAt(ev4, kLate, ESA_MAX_APR.membrane_esa_max15).unpriceable, true);
  assert.equal(esaAt(ev4, kLate, ESA_MAX_APR.membrane_esa_max25).unpriceable, false);
  // A hand grid whose rate gives a PT above the ceiling is unpriceable too (the ceiling kills the inflation direction).
  const g = stepGrid();
  for (let k = 0; k < g.ln.length; k++) g.ln[k] = 0.001;
  g.cum.fill(0);
  for (let k = 0; k < g.ln.length; k++) g.cum[k + 1] = g.cum[k] + g.ln[k] * BASE_STEP_S;
  assert.equal(esaAt({ ...g, t0 }, 0, 0.5).unpriceable, true);
});

test('capped_discount: cap 0 freezes the t0 APY; an unbounded cap follows the 900 s TWAP APY', () => {
  const r0 = Math.expm1(ev4.ln[0]);
  const frozen = cappedApySeries(ev4, 0);
  assert.ok(frozen.every((x) => Math.abs(x - r0) < 1e-15));
  const free = cappedApySeries(ev4, Infinity);
  for (const k of [0, 50, 400, 3000]) assert.ok(Math.abs(free[k] - Math.expm1(twapLn(ev4, k, 900))) < 1e-15);
  // With a finite cap the APY moves at most cap per hour.
  const capped = cappedApySeries(ev4, 0.01);
  const m = CAPPED_STEP_S / ev4.stepS;
  for (let k = m; k < capped.length; k += 97) assert.ok(Math.abs(capped[k] - capped[k - m]) <= 0.01 + 1e-15);
});

test('fixed_curve is 1 − 0.06·τ on the flat underlying and never falls', () => {
  let prev = -Infinity;
  for (let k = 0; k < ev4s.ln.length; k += 500) {
    const p = fixedCurveAt(ev4s, k);
    assert.ok(Math.abs(p - (1 - 0.06 * tauYears(ev4s.t0 + k * ev4s.stepS))) < 1e-15);
    assert.ok(p >= prev);
    prev = p;
  }
});

test('tick schedule: one slot through the fine region, then coarser; strictly increasing, ends at the window end', () => {
  for (const g of [ev4, ev4s]) {
    const idx = tickIndexes(g);
    for (let i = 1; i < idx.length; i++) assert.ok(idx[i] > idx[i - 1]);
    const fine = TICK_SCHEDULE[g.event][0].untilS / BASE_STEP_S;
    assert.deepEqual(idx.slice(0, 5), [0, 1, 2, 3, 4]);
    assert.ok(idx.includes(fine));
    assert.equal(idx[idx.length - 1], g.ln.length - 1);
  }
  assert.equal(tickIndexes(ev4).length, 601 + (EV4_DURATION_S - 7200) / 60);
});

test('oracle_paths rows: unique per (event, oracle, block); EV-4 proxy labels by tick; gap metric', () => {
  const s = buildOracleSeries(ev4, 'incumbent');
  const rows = oraclePathRows(s);
  assert.equal(new Set(rows.map((r) => r.block)).size, rows.length);
  const lastObs = ev4.observedUntilTs as number;
  assert.ok(rows.filter((r) => r.ts <= lastObs).every((r) => r.proxy === 'none'));
  assert.ok(rows.filter((r) => r.ts > lastObs).every((r) => r.proxy === 'bound_worst'));
  assert.equal(s.path.proxy, 'bound_worst');
  const esa = buildOracleSeries(ev4, 'membrane_esa_max25');
  assert.equal(oraclePathRows(esa)[0].proxy, 'bound_best'); // first hour reads the flat pre-t0 rate
  const syn = buildOracleSeries(ev4s, 'membrane_esa_max25');
  assert.equal(syn.path.proxy, 'none');
  const fixed = buildOracleSeries(ev4, 'fixed_curve');
  assert.equal(fixed.path.proxy, 'none');
  const gap = largestOracleGap(fixed);
  assert.ok(gap.rel > 0.01 && gap.rel < 0.05);
  assert.equal(maxProxy('none', 'bound_best', 'hourly'), 'bound_best');
  assert.equal(maxProxy('bound_worst', 'bound_best'), 'bound_worst');
});

test('buildE4Paths builds all 14 paths, priced at t0', () => {
  const p = buildE4Paths(points);
  assert.equal(p.series.size, 14);
  for (const s of p.series.values()) {
    assert.equal(s.path.ticks[0].ts, E4_ANCHORS.t0.ts);
    assert.ok(s.px0 > 0.9 && s.px0 < 1);
    assert.equal(s.path.ticks[0].unpriceable, false);
  }
});
