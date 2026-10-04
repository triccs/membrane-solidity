// E4 oracle paths (src/replay/paths.ts) on the chain pull: exact step-path integrals and TWAPs, the oracle formulas, the
// EV-4s scenario, the capped recursion, and the built paths against the pulled oracle / readState / observe values.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  CAPPED_STEP_S, ESA_BASELINE_APR, ESA_MAX_APR, EV4S_APY_END, EV4S_RAMP_S, FIXED_CURVE_APR, INCUMBENT_LINEAR_APR, E4_ORACLES,
  calmCaps, cappedApy, cumAt, esa, ev4sApy, ev4sRatePath, ev4sTicks, fixedCurve, incumbentModel, largestOracleGap, makeStepPath,
  maxProxy, oraclePathRows, ptToAsset, r900, seriesKey, tauYears, twap, valueAt,
} from '../src/replay/paths.ts';
import { loadE4Inputs } from '../src/replay/e4.ts';
import { E4_CHAIN_ANCHORS, E4_PT_EXPIRY_TS } from '../src/sources/events.ts';

const T = 1_787_000_000;

test('step path: last value at a duplicate ts wins; values and integrals are exact; TWAP over [t − d, t]', () => {
  const p = makeStepPath([{ ts: T + 100, v: 0.2 }, { ts: T, v: 0.1 }, { ts: T + 100, v: 0.3 }]);
  assert.deepEqual([...p.ts], [T, T + 100]);
  assert.equal(valueAt(p, T - 50), 0.1); // before the first change: the first value
  assert.equal(valueAt(p, T + 99), 0.1);
  assert.equal(valueAt(p, T + 100), 0.3); // a change at exactly t is in force (end-of-block state)
  assert.ok(Math.abs(cumAt(p, T + 150) - (0.1 * 100 + 0.3 * 50)) < 1e-12);
  assert.ok(Math.abs(cumAt(p, T - 10) - -1) < 1e-12);
  assert.ok(Math.abs(twap(p, T + 150, 100) - (0.1 * 50 + 0.3 * 50) / 100) < 1e-15);
  assert.throws(() => twap(p, T, 0), /duration/);
  assert.throws(() => makeStepPath([]), /empty/);
  assert.throws(() => makeStepPath([{ ts: T, v: NaN }]), /non-finite/);
});

test('PT→asset = e^(−ln·τ) to the PT-reUSD expiry; par at and after expiry', () => {
  assert.equal(ptToAsset(0.1, E4_PT_EXPIRY_TS), 1);
  assert.equal(tauYears(E4_PT_EXPIRY_TS + 1), 0);
  const t = E4_PT_EXPIRY_TS - 365 * 86_400;
  assert.ok(Math.abs(tauYears(t) - 1) < 1e-15);
  assert.ok(Math.abs(ptToAsset(Math.log(1.1), t) - 1 / 1.1) < 1e-15);
});

test('oracle formulas: incumbent = min(900 s TWAP, 1 − 6%·τ); fixed curve; ESA band [1 − max·τ, 1 − 3%·τ]', () => {
  const t0 = E4_CHAIN_ANCHORS.t0.ts;
  const tau = tauYears(t0);
  const flat = makeStepPath([{ ts: t0 - 86_400, v: Math.log(1.1) }]);
  assert.ok(Math.abs(incumbentModel(flat, t0) - Math.min(Math.pow(1.1, -tau), 1 - INCUMBENT_LINEAR_APR * tau)) < 1e-15);
  const low = makeStepPath([{ ts: t0 - 86_400, v: Math.log(1.001) }]);
  assert.ok(Math.abs(incumbentModel(low, t0) - (1 - INCUMBENT_LINEAR_APR * tau)) < 1e-15, 'the linear cap binds at a low rate');
  assert.ok(Math.abs(fixedCurve(0.99, t0) - 0.99 * (1 - FIXED_CURVE_APR * tau)) < 1e-15);
  // ESA: inside the band at 10% (between 3% and 15% discount rates) …
  const e = esa(flat, 1, t0, ESA_MAX_APR.membrane_esa_max15);
  assert.equal(e.unpriceable, false);
  assert.ok(Math.abs(e.px - Math.pow(1.1, -tau)) < 1e-15);
  // … above the band at 0.1% (r > 1 − 3%·τ) and below the 15% floor at 30% APY.
  assert.equal(esa(low, 1, t0, ESA_MAX_APR.membrane_esa_max50).unpriceable, true);
  const hi = makeStepPath([{ ts: t0 - 86_400, v: Math.log(1.3) }]);
  assert.equal(esa(hi, 1, t0, ESA_MAX_APR.membrane_esa_max15).unpriceable, true);
  assert.equal(esa(hi, 1, t0, ESA_MAX_APR.membrane_esa_max50).unpriceable, false);
  assert.ok(Math.pow(1.3, -tau) < 1 - ESA_BASELINE_APR * tau);
});

test('EV-4s: APY ramps linearly from the t0 APY to 20.37% over 6 h, then holds; the real rate before t0', () => {
  const t0 = E4_CHAIN_ANCHORS.t0.ts;
  const real = makeStepPath([{ ts: t0 - 7200, v: Math.log(1.08) }, { ts: t0 - 60, v: Math.log(1.1) }]);
  const apy0 = 0.1;
  assert.ok(Math.abs(ev4sApy(t0 + EV4S_RAMP_S / 2, t0, apy0) - (apy0 + EV4S_APY_END) / 2) < 1e-15);
  assert.equal(ev4sApy(t0 + 3 * 86_400, t0, apy0), EV4S_APY_END);
  const s = ev4sRatePath(real, t0);
  assert.equal(valueAt(s, t0 - 3600), Math.log(1.08));
  assert.ok(Math.abs(valueAt(s, t0) - Math.log(1.1)) < 1e-15);
  assert.ok(Math.abs(valueAt(s, t0 + 86_400) - Math.log1p(EV4S_APY_END)) < 1e-15);
  const ticks = ev4sTicks(t0, E4_CHAIN_ANCHORS.t0.block);
  for (let i = 1; i < ticks.length; i++) assert.ok(ticks[i]!.ts > ticks[i - 1]!.ts && ticks[i]!.block >= ticks[i - 1]!.block);
  assert.equal(ticks[0]!.ts, t0);
  const last = ticks[ticks.length - 1]!.ts;
  assert.ok(last <= t0 + 7 * 86_400 && last > t0 + 7 * 86_400 - 3600, `last EV-4s tick ${last - t0} s after t0`);
});

test('capped recursion: cap 0 freezes the warm-start APY; an unbounded cap follows r900; a finite cap bounds the hourly move', () => {
  const t0 = E4_CHAIN_ANCHORS.t0.ts;
  const rate = makeStepPath([{ ts: t0 - 10 * 86_400, v: Math.log(1.1) }, { ts: t0, v: Math.log(1.2) }, { ts: t0 + 7200, v: Math.log(1.05) }]);
  const warm = t0 - 86_400;
  const frozen = cappedApy(rate, 0, warm);
  for (const t of [t0, t0 + 3600, t0 + 5 * 3600]) assert.ok(Math.abs(frozen(t) - 0.1) < 1e-12);
  const free = cappedApy(rate, Infinity, warm);
  for (const t of [t0 + 3600, t0 + 3 * 3600]) assert.ok(Math.abs(free(t) - r900(rate, t)) < 1e-15);
  const c = cappedApy(rate, 0.01, warm);
  for (let t = t0; t < t0 + 10 * 3600; t += CAPPED_STEP_S) assert.ok(Math.abs(c(t + CAPPED_STEP_S) - c(t)) <= 0.01 + 1e-15);
  // calm caps: the largest and p99 hourly r900 change over a window.
  const caps = calmCaps(rate, { fromTs: t0 - 5 * 3600, toTs: t0 + 5 * 3600 });
  assert.equal(caps.hours, 10);
  assert.ok(Math.abs(caps.max - 0.15) < 1e-12); // 20% → 5% between t0 + 2 h and t0 + 3 h
  assert.equal(maxProxy('none', 'bound_best', 'hourly'), 'bound_best');
  assert.equal(maxProxy('bound_worst', 'bound_best'), 'bound_worst');
});

const inputs = loadE4Inputs();
const paths = inputs.paths;

test('built EV-4 paths reproduce the chain: observed oracle, readState rate, observe() TWAPs, Pendle spot', () => {
  const v = paths.validation;
  assert.ok(v.incumbentModel.points >= 1900 && v.incumbentModel.maxRelErr < 1e-9, JSON.stringify(v.incumbentModel));
  assert.ok(v.rateVsReadState.points >= 1900 && v.rateVsReadState.maxAbsLnErr < 1e-12);
  assert.ok(v.twap900VsObserve.points >= 1900 && v.twap900VsObserve.maxAbsLnErr < 1e-9);
  assert.ok(v.twap3600VsObserve.points >= 1900 && v.twap3600VsObserve.maxAbsLnErr < 1e-9);
  assert.ok(v.spotVsPull.points >= 1900 && v.spotVsPull.maxRelErr < 1e-9);
  // Calm caps from the rate logs: 720 hourly points; the max sits above the p99.
  assert.equal(paths.caps.hours, 720);
  assert.ok(paths.caps.max > paths.caps.p99 && paths.caps.p99 > 0 && paths.caps.max < 0.01);
  assert.ok(paths.apy0 > 0.09 && paths.apy0 < 0.12);
});

test('every (event, oracle) path exists, starts at t0, and writes one oracle_paths row per block', () => {
  assert.equal(paths.series.size, 2 * E4_ORACLES.length);
  for (const ev of ['EV-4', 'EV-4s'] as const) {
    for (const o of E4_ORACLES) {
      const s = paths.series.get(seriesKey(ev, o));
      assert.ok(s, `${ev} ${o}`);
      assert.equal(s.path.ticks[0]!.ts, E4_CHAIN_ANCHORS.t0.ts);
      assert.equal(s.path.ticks[0]!.block, E4_CHAIN_ANCHORS.t0.block);
      assert.ok(s.px0 > 0.95 && s.px0 < 1);
      const rows = oraclePathRows(s);
      assert.equal(new Set(rows.map((r) => r.block)).size, rows.length);
      for (let i = 1; i < s.path.ticks.length; i++) assert.ok(s.path.ticks[i]!.ts > s.path.ticks[i - 1]!.ts);
      // capped_discount paths carry the calm-cap proxy side; the others are exact on EV-4.
      assert.equal(s.path.proxy, o.startsWith('capped_discount') ? 'bound_worst' : 'none', `${ev} ${o}`);
    }
  }
  // EV-4 ticks are the pulled grid blocks (t0 … t0 + 24 h); EV-4s runs to t0 + 7 d.
  const ev4 = paths.series.get(seriesKey('EV-4', 'incumbent'))!;
  assert.equal(ev4.path.ticks.length, paths.ticks['EV-4'].length);
  assert.ok(ev4.path.ticks[ev4.path.ticks.length - 1]!.ts <= E4_CHAIN_ANCHORS.ev4End.ts);
  const ev4s = paths.series.get(seriesKey('EV-4s', 'incumbent'))!;
  assert.ok(ev4s.path.ticks[ev4s.path.ticks.length - 1]!.ts >= E4_CHAIN_ANCHORS.t0.ts + 7 * 86_400 - 3600);
  // The dip: the market oracle fell ~2% below Pendle spot at the worst tick; fixed_curve sits ~4% away.
  const g = largestOracleGap(ev4);
  assert.ok(g.rel > 0.01 && g.rel < 0.03, `${g.rel}`);
  assert.ok(largestOracleGap(paths.series.get(seriesKey('EV-4', 'fixed_curve'))!).rel > g.rel);
});
