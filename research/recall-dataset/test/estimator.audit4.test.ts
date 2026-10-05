// Regression tests for the fourth estimator audit (2026-10-05). Each case is the auditor's repro input; each assertion
// fails on estimator 1.0.0 and passes on 1.1.0. The text assertions check that a conclusion states the mechanism the
// run actually used (the claim standard: claim, how/why, evidence, what would refute it, scope).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

import { PRESETS_PATH } from '../estimator/build-presets.ts';
// @ts-ignore: plain JavaScript module
import * as est from '../estimator/estimator.js';

const presets: any[] = est.resolvePresets(JSON.parse(readFileSync(PRESETS_PATH, 'utf8')));
const byId = (id: string): any => presets.find((p) => p.id === id);
const exampleOf = (p: any): any => { const { note: _n, ...x } = p.example; return x; };
const concl = (o: any, id: string): any => o.conclusions.find((c: any) => c.id === id);
const allText = (o: any): string => [...o.why, ...o.conclusions.flatMap((c: any) => [c.claim, c.how, c.evidence, c.refute, c.scope])].join('\n');

test('A1: estimate() with explicit DV buffers or CuratorVault idle builds the no-recall counterfactual (it threw "exceed P (0)")', () => {
  const base = { collateralUsd: 1_000_000, ltv: 0.95, windowClass: 'no_delay', M: 0.96, price: { dropPct: 2, atS: 60 } };
  for (const extra of [{ dv: { usdcIdleUsd: 23_750, cdtBufferUsd: 23_750 } }, { cvUsdcIdleUsd: 1000 }]) {
    const o = est.estimate({ ...base, ...extra });
    assert.equal(o.membrane.summary.outcome, 'cured');
    assert.ok(o.counterfactuals.noRecall, 'noRecall counterfactual present');
    assert.equal(o.counterfactuals.noRecall.recalledUsd, 0);
  }
});

test('A2: a run above ~125k ticks does not overflow the stack (Math.min spread); the E3 preset runs at block resolution', () => {
  const r = est.resolveInput({ collateralUsd: 1e6, ltv: 0.9, price: { dropPct: 2, atS: 60 }, clock: { tickS: 1, horizonS: 300_000 } });
  assert.equal(r.ticks.length, 300_001);
  assert.equal(r.minPx, 0.98);
  const o = est.estimate({ collateralUsd: 1e6, ltv: 0.5, deployedUsd: 0, price: { dropPct: 2, atS: 60 }, clock: { tickS: 1, horizonS: 300_000 } }, { counterfactuals: false });
  assert.match(concl(o, 'incumbent_morpho').evidence, /lowest HF/);
  const e3 = byId('E3-USDe');
  const o3 = est.estimate(est.withPreset(e3, { ...exampleOf(e3), clock: { tickS: 12 } }), { counterfactuals: false });
  assert.ok(o3.input.clock.ticks > 150_000);
});

test('A3: incumbent cost is seized − repaid gross of bad debt; no negative number is called an incentive or a bonus', () => {
  const o = est.estimate({ collateralUsd: 1e6, ltv: 0.9, deployedUsd: 0, price: { path: [{ t: 0, pxRatio: 1 }, { t: 60, pxRatio: 0.85 }] }, clock: { tickS: 12, horizonS: 120 } });
  const m = o.incumbent.morpho.totals;
  assert.ok(m.badDebtUsd > 70_000 && m.borrowerLossOracleUsd < 0, 'the case is an underwater close');
  const mc = concl(o, 'incumbent_morpho').claim;
  assert.match(mc, /incentive \(seized − repaid, LIF 1\.026167\) costs the borrower \$21,675/);
  assert.match(mc, /\$71,675 of debt is left unpaid as bad debt/);
  const bc = concl(o, 'borrower_cost').claim;
  assert.match(bc, /Morpho: \$21,675 incentive \(seized − repaid\) on \$828,325 repaid; bad debt \$71,675/);
  assert.match(bc, /Aave: \$32,692 bonus \(seized − repaid\) on \$817,308 repaid; bad debt \$82,692/);
  for (const id of ['incumbent_morpho', 'incumbent_aave', 'borrower_cost']) assert.doesNotMatch(concl(o, id).claim, /−\$/, `${id} quotes a negative dollar amount`);
  assert.doesNotMatch(o.why.join('\n'), /(incentive|bonus)[^$]*−\$/);
});

test('A4: the cure refutation states what a shortfall does from a re-run (here a lock), not an assumed sale', () => {
  const base = { collateralUsd: 1e6, debtUsd: 950_000, windowClass: 'no_delay', M: 0.96, sale: { discountPct: 0.5 },
    price: { path: [{ t: 0, pxRatio: 1 }, { t: 60, pxRatio: 0.95 / 0.98 }] }, clock: { tickS: 12, horizonS: 180 } };
  const o = est.estimate(base);
  assert.equal(o.membrane.summary.outcome, 'cured');
  const ref = concl(o, 'cure').refute;
  assert.doesNotMatch(ref, /would sell instead/);
  assert.match(ref, /delivering \$0, it reverts LiquidationRaisedLtv/);
  assert.match(ref, /lock band 0\.9751/);
  // the re-run the text quotes agrees with full runs that deliver less than R_cure
  for (const E of [0, 1000, 5000]) {
    const o2 = est.estimate({ ...base, returnLeg: 'carry', deployedUsd: E / 0.95, dv: { usdcIdleUsd: 0, cdtBufferUsd: 0 } }, { counterfactuals: false });
    assert.equal(o2.membrane.calls[0].kind, 'raised_ltv_revert');
  }
  assert.equal(o.counterfactuals.noRecall.outcome, 'locked');
});

test('A5: a breach with no call says why: the clock ended (no tick at t_breach + k_first) versus a recovered wick', () => {
  const clockEnd = est.estimate({ collateralUsd: 1e6, ltv: 0.89, windowClass: 'delayed_w04', price: { dropPct: 2, atS: 60 }, clock: { tickS: 0 } });
  assert.equal(clockEnd.membrane.summary.outcome, 'no_call');
  const b = concl(clockEnd, 'breach').claim;
  assert.match(b, /the clock ends, not the price/);
  assert.doesNotMatch(b, /recovered wick/);
  const wick = est.estimate({ collateralUsd: 1e6, ltv: 0.89, windowClass: 'delayed_w04',
    price: { path: [{ t: 0, pxRatio: 1 }, { t: 60, pxRatio: 0.89 / 0.905 }, { t: 72, pxRatio: 1 }] }, clock: { tickS: 12, horizonS: 600 } });
  assert.equal(wick.membrane.summary.outcome, 'no_call');
  assert.match(concl(wick, 'breach').claim, /recovered wick/);
  assert.equal(wick.membrane.summary.firstBreachT, 60);
});

test('A6: a lock followed by a price recovery is labelled locked_recovered and the text says the price recovered', () => {
  const o = est.estimate({ collateralUsd: 1e6, debtUsd: 950_000, windowClass: 'no_delay', M: 0.96, deployedUsd: 0, sale: { discountPct: 0 },
    price: { path: [{ t: 0, pxRatio: 1 }, { t: 60, pxRatio: 950_000 / (1e6 * 0.985) }, { t: 600, pxRatio: 1 }] }, clock: { tickS: 12, horizonS: 1200 } });
  assert.equal(o.membrane.summary.outcome, 'locked_recovered');
  const c = concl(o, 'monotone_lock').claim;
  assert.match(c, /until the price recovered to L ≤ M at t = 10m00s/);
  assert.doesNotMatch(c, /stayed above M/);
});

test('A7: a recall-only cure that the monotone check reverts is explained as a cure whose fee exceeds E/L', () => {
  const o = est.estimate({ collateralUsd: 1e6, debtUsd: 960_010, windowClass: 'no_delay', M: 0.96, returnLeg: 'carry', deployedUsd: 12 / 0.95,
    dv: { usdcIdleUsd: 0, cdtBufferUsd: 0 }, price: { path: [{ t: 0, pxRatio: 1 }] }, clock: { tickS: 12, horizonS: 120 } });
  assert.equal(o.membrane.calls[0].lane, 'recall_only');
  const k = concl(o, 'monotone_lock');
  assert.match(k.claim, /The recall-only cure at t = 12s reverted LiquidationRaisedLtv/);
  assert.match(k.claim, /exceeds E\/L = \$12\.50/);
  assert.doesNotMatch(k.claim, /Every sale attempt/);
  assert.doesNotMatch(k.evidence, /sale target n\/a/);
});

test('A8: the lock band accounts for the 20% ramp cap: at M = 0.5 it is 1/(1.21), and sales below it commit', () => {
  assert.equal(est.lockBandLtv(0.96, 0.01, 0.2), 1.96 / 2.01);
  assert.ok(Math.abs(est.lockBandLtv(0.5, 0.01, 0.2) - 1 / 1.21) < 1e-12);
  assert.ok(Math.abs(est.lockBandLtv(1.755, 0.01, 0.2) - 1 / 1.01) < 1e-12, 'ref above 1/(1 + liqFee): ramp 0, band 1/(1 + liqFee)');
  const run = (L: number): any => est.estimate({ collateralUsd: 1e6, ltv: 0.45, windowClass: 'no_delay', M: 0.5, deployedUsd: 0, sale: { discountPct: 0 },
    price: { path: [{ t: 0, pxRatio: 1 }, { t: 60, pxRatio: 0.45 / L }] }, clock: { tickS: 12, horizonS: 120 } });
  const lo = run(0.80);
  assert.ok(Math.abs(lo.input.lockBandLtv - 1 / 1.21) < 1e-12);
  assert.equal(lo.membrane.calls[0].kind, 'sell');
  const hi = run(0.83);
  assert.equal(hi.membrane.calls[0].kind, 'raised_ltv_revert');
  assert.match(concl(hi, 'monotone_lock').how, /L = 0\.8264 \(= 1\/\(1 \+ rampCap \+ liqFee\)/);
});

test('A9: a cure that lands above M after its fee says so, with the next episode X in dollars; no negative distance', () => {
  const o = est.estimate({ collateralUsd: 1e6, debtUsd: 960_100, windowClass: 'no_delay', M: 0.96, returnLeg: 'carry',
    dv: { usdcIdleUsd: 0, cdtBufferUsd: 0 }, venue: { liquidUsd: 110 }, price: { path: [{ t: 0, pxRatio: 1 }] }, clock: { tickS: 12, horizonS: 120 } });
  const c = concl(o, 'cure');
  assert.match(c.claim, /landing LTV 0\.96002 is above M = 0\.9600/);
  assert.match(c.claim, /a sale of X = \$428,709/);
  assert.doesNotMatch(c.claim, /Membrane sold \$0 of collateral \(X = \$0\)/);
  assert.match(concl(o, 'later_episodes').claim, /sold X = \$428,709/);
  const v = est.estimate({ collateralUsd: 1e6, debtUsd: 959_900, windowClass: 'no_delay', M: 0.96, returnLeg: 'carry',
    dv: { usdcIdleUsd: 0, cdtBufferUsd: 0 }, venue: { liquidUsd: 110 }, price: { path: [{ t: 0, pxRatio: 1 }, { t: 60, pxRatio: 0.9998 }] }, clock: { tickS: 12, horizonS: 180 } });
  assert.doesNotMatch(allText(v), /-0\.00%|−0\.00% of price/);
});

test('A10: withPreset replaces a preset form when the caller gives a competing one (venue, sale, price)', () => {
  const m = byId('E3-member-sUSDe+USDe');
  const kept = est.estimate(est.withPreset(m, exampleOf(m)));
  const frozen = est.estimate(est.withPreset(m, { ...exampleOf(m), venue: { liquidUsd: 0 } }));
  assert.equal(frozen.input.venue, 'constant $0.00');
  assert.ok(Math.abs(frozen.membrane.summary.recalledUsd - kept.counterfactuals.zeroVenue.recalledUsd) < 1e-6);
  const e4 = byId('E4');
  assert.equal(est.estimate(est.withPreset(e4, { ...exampleOf(e4), sale: { discountPct: 5 } })).input.sale, 'constant 5.00%');
  const pr = est.withPreset(e4, { ...exampleOf(e4), price: { dropPct: 10, atS: 60 } });
  assert.equal(pr.price.path, undefined);
  assert.equal(pr.price.incumbentPath, undefined);
  assert.ok(Array.isArray(est.withPreset(e4, { venue: { shareOfVenue: 0.5 } }).venue.series), 'a non-form override keeps the series');
});

test('A11: the two-point venue switch and the breach conclusion use the first episode breach, not an earlier wick', () => {
  const mk = (withWick: boolean): any => ({ collateralUsd: 1e6, ltv: 0.89, windowClass: 'delayed_w04', M: 0.9, dv: { usdcIdleUsd: 0, cdtBufferUsd: 0 },
    price: { path: [{ t: 0, pxRatio: 1 }, ...(withWick ? [{ t: 60, pxRatio: 0.89 / 0.905 }, { t: 72, pxRatio: 1 }] : []), { t: 3600, pxRatio: 0.89 / 0.905 }] },
    venue: { atBreachUsd: 0, atExpiryUsd: 10_000_000 }, clock: { tickS: 12 } });
  const w = est.estimate(mk(true), { counterfactuals: false });
  const n = est.estimate(mk(false), { counterfactuals: false });
  const cureT = (o: any): number => o.membrane.calls.find((c: any) => c.kind === 'cure').t;
  assert.equal(cureT(w), 32_412);
  assert.equal(cureT(w), cureT(n));
  assert.equal(w.membrane.summary.breachT, 3600);
  assert.equal(w.membrane.summary.firstBreachT, 60);
  const b = concl(w, 'breach').claim;
  assert.match(b, /breaches M = 0\.9000 at t = 1h00m00s/);
  assert.match(b, /An earlier breach at t = 1m00s recovered before a keeper call/);
});

test('A12: inputs that used to pass validation and give silent wrong results are refused', () => {
  const ok = { collateralUsd: 1e6, ltv: 0.9, price: { dropPct: 5, atS: 60 } };
  const bad: [Record<string, unknown>, RegExp][] = [
    [{ price: { dropPct: 5, atS: -10 } }, /atS/],
    [{ incumbent: { morpho: { lltv: 0.915, fraction: -0.5 } } }, /fraction/],
    [{ incumbent: { morpho: { lltv: 0.915, fraction: 0 } } }, /fraction/],
    [{ incumbent: { borrowAprPct: [] } }, /borrowAprPct/],
    [{ incumbent: { borrowAprPct: [{ t: 0, aprPct: -500 }] } }, /borrowAprPct/],
    [{ incumbent: { borrowAprPct: [{ t: 0, aprPct: NaN }] } }, /borrowAprPct/],
    [{ price: { path: [{ t: 0, pxRatio: 1 }, { t: 60, pxRatio: 0 }, { t: 120, pxRatio: 1 }] } }, /pxRatio/],
    [{ deployedUsd: Infinity }, /deployedUsd/],
    [{ params: { chunkGasMult: NaN } }, /chunkGasMult/],
    [{ sale: { refuseWindows: [{ fromS: 'a', toS: 'b' }] } }, /refuseWindows/],
    [{ price: { path: [{ t: 0, pxRatio: 1, mktRatio: 0 }] } }, /mktRatio/],
  ];
  for (const [over, re] of bad) assert.throws(() => est.estimate({ ...ok, ...over }), re, JSON.stringify(over));
  assert.equal(est.estimate({ ...ok, incumbent: { morpho: { lltv: 0.915, fraction: 1 } } }).incumbent.morpho.liquidated, true);
});

test('A13: the open conclusion names the sell-wall refusal and re-runs it; later episodes carry X and fees in dollars', () => {
  const o = est.estimate({ collateralUsd: 1e6, ltv: 0.95, deployedUsd: 0, windowClass: 'no_delay', M: 0.96,
    price: { path: [{ t: 0, pxRatio: 1 }, { t: 60, pxRatio: 0.98 }] }, sale: { discountPct: 0.5, refuseWindows: [{ fromS: 0, toS: 1e9 }] }, clock: { tickS: 12, horizonS: 600 } });
  assert.equal(o.membrane.summary.outcome, 'open');
  const c = concl(o, 'open');
  assert.match(c.claim, /sell wall refused every sale/);
  assert.match(c.how, /Cdp\.sol:5321/);
  assert.match(c.refute, /it sells X = \$551,429/);
  assert.doesNotMatch(c.refute, /may close it/);
});

test('A14: the sale text names the class, the retry, the full-close rule and the incumbent HF with interest', () => {
  const optin = est.estimate({ collateralUsd: 1e6, ltv: 0.85, windowClass: 'delayed_optin_instant', M: 0.9, deployedUsd: 0, price: { dropPct: 6, atS: 60 }, clock: { tickS: 12, horizonS: 240 } });
  assert.match(concl(optin, 'sale').claim, /the delayed class in opt-in instant mode/);
  assert.doesNotMatch(concl(optin, 'sale').claim + concl(optin, 'sale').how, /no-delay class/);
  const retry = est.estimate({ collateralUsd: 1e6, debtUsd: 950_000, windowClass: 'no_delay', M: 0.96, deployedUsd: 0, sale: { discountPct: 0 },
    price: { path: [{ t: 0, pxRatio: 1 }, { t: 60, pxRatio: 0.95 / 0.985 }, { t: 300, pxRatio: 0.95 / 0.9655 }] }, clock: { tickS: 12, horizonS: 600 } });
  const how = concl(retry, 'sale').how;
  assert.match(how, /this sale is a retry call at t = 5m00s; the earlier call \(t = 1m12s raised_ltv_revert LiquidationRaisedLtv\) did not sell/);
  assert.doesNotMatch(how, /sells in the first call/);
  const fc = est.estimate({ collateralUsd: 1e6, ltv: 0.9, deployedUsd: 0, price: { dropPct: 15, atS: 60 }, clock: { tickS: 12, horizonS: 240 } });
  assert.doesNotMatch(concl(fc, 'full_close').how, /monotone check passes/);
  assert.match(concl(fc, 'full_close').how, /skips the monotone check/);
  const hf = est.estimate({ collateralUsd: 1e6, ltv: 0.9, deployedUsd: 0, price: { path: [{ t: 0, pxRatio: 1 }] }, clock: { tickS: 3600, horizonS: 86400 * 30 }, incumbent: { borrowAprPct: 20, aave: false } });
  const mo = concl(hf, 'incumbent_morpho');
  assert.match(mo.evidence, /lowest HF on the path, with the debt accrued at constant 20%\/yr, is 1\.0001/);
  assert.match(mo.refute, /below 0\.999909 by the horizon/);
});
