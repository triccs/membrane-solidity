// Rate scenarios, SALR and the calm gap (src/replay/rates.ts, spec §4.5, §4.6, §11 Material): hand-computed values.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  A_SEED_APR, A_TRACK_SLOPE, BASE_VARIANT, DV_YIELDING_SHARE, FULL_RATE_VARIANTS, RATE_VARIANTS, aOf, aprAt, calmGapBpsYr,
  incumbentSalrBps, integrate, isDesign, makeIntegral, meanOver, membraneSalr, scenarioAllowsLeg, scenarioIntegrals, scenarioRates,
  stepSeries, variantKey,
} from '../src/replay/rates.ts';
import type { RateVariant } from '../src/replay/rates.ts';
import { SECONDS_PER_YEAR } from '../src/venues/math.ts';

const Y = SECONDS_PER_YEAR;
const v = (rate_scenario: RateVariant['rate_scenario'], ov_scenario: RateVariant['ov_scenario'] = 'ov0'): RateVariant =>
  ({ rate_scenario, stress_scenario: rate_scenario === 'MR-CARRY' ? 'off' : 'n/a', bond_scenario: 'none', ov_scenario });

test('variants: master 5 (MR-CODE + MR-DESIGN a-seed/a-track × ov0/ova), carry 6, the full carry factorial 20; legs allowed', () => {
  assert.equal(RATE_VARIANTS.master.length, 5);
  assert.equal(RATE_VARIANTS.carry.length, 6);
  assert.equal(FULL_RATE_VARIANTS.carry.length, 20);
  for (const leg of ['master', 'carry'] as const) {
    assert.equal(new Set(FULL_RATE_VARIANTS[leg].map(variantKey)).size, FULL_RATE_VARIANTS[leg].length);
    assert.equal(RATE_VARIANTS[leg][0], BASE_VARIANT[leg]);
    assert.equal(RATE_VARIANTS[leg].filter(isDesign).length, 4, 'every MR-DESIGN sibling the Material test reads');
    for (const x of RATE_VARIANTS[leg]) assert.ok(scenarioAllowsLeg(x.rate_scenario, leg));
  }
  assert.equal(scenarioAllowsLeg('MR-CODE', 'carry'), false);
  assert.equal(scenarioAllowsLeg('MR-CARRY', 'master'), false);
});

test('a(t): a-seed 1%; a-track = clamp(1% + 0.17·(y − y₀), 0, 100%); scenario debt and protocol-leg APRs', () => {
  assert.equal(aOf('MR-DESIGN-a-seed', 0.5, 0.05), A_SEED_APR);
  assert.ok(Math.abs(aOf('MR-DESIGN-a-track', 0.15, 0.05)! - (0.01 + A_TRACK_SLOPE * 0.1)) < 1e-15);
  assert.equal(aOf('MR-DESIGN-a-track', 0, 0.5), 0);
  assert.equal(aOf('MR-DESIGN-a-track', 100, 0), 1);
  assert.equal(aOf('MR-CODE', 0.1, 0.1), null);
  assert.deepEqual(scenarioRates(v('MR-CODE', 'n/a'), 0.05, 0.05), { debtApr: 0, legApr: 0 });
  assert.deepEqual(scenarioRates(v('MR-CARRY', 'ova'), 0.05, 0.05), { debtApr: 0, legApr: 0.01 });
  assert.deepEqual(scenarioRates(v('MR-DESIGN-a-seed', 'ov0'), 0.05, 0.05), { debtApr: 0.01, legApr: 0 });
  // ova: o_v = min(declared a, y): the venue pays the protocol leg and the borrower pays the rest of a.
  assert.deepEqual(scenarioRates(v('MR-DESIGN-a-seed', 'ova'), 0.05, 0.05), { debtApr: 0, legApr: 0.01 });
  const low = scenarioRates(v('MR-DESIGN-a-seed', 'ova'), 0.004, 0.05);
  assert.ok(Math.abs(low.debtApr - 0.006) < 1e-15 && Math.abs(low.legApr - 0.004) < 1e-15);
});

test('step integrals: exact prefix sums, the first APR before the series, the last after it', () => {
  const s = stepSeries([{ ts: Y / 2, apr: 0.2 }, { ts: 0, apr: 0.1 }, { ts: Y / 2, apr: 0.3 }]);
  assert.deepEqual(s.map((x) => x.apr), [0.1, 0.3]);
  assert.equal(aprAt(s, -5), 0.1);
  assert.equal(aprAt(s, Y / 2), 0.3);
  assert.ok(Math.abs(integrate(s, 0, Y) - 0.2) < 1e-15);
  assert.ok(Math.abs(integrate(s, -Y, 0) - 0.1) < 1e-15);
  assert.ok(Math.abs(integrate(s, Y, 2 * Y) - 0.3) < 1e-15);
  assert.equal(integrate(s, 5, 5), 0);
  assert.ok(Math.abs(makeIntegral(s, (a) => 2 * a)(0, Y) - 0.4) < 1e-15);
  assert.ok(Math.abs(meanOver(s, 0, Y) - 0.2) < 1e-15);
  assert.throws(() => stepSeries([]), /empty/);
});

test('Membrane SALR: equity C + claim − D marked at NAV, 95% of the claim earns y, the scenario charges debt or the leg', () => {
  // C = 100 units at NAV 1, P = D = 90, nothing called, one year at y = 5%.
  const venue = [{ ts: 0, apr: 0.05 }];
  const base = { unitsStart: 100, unitsEnd: 100, navStart: 1, navEnd: 1, claimStart: 90, claimEnd: 90, debtStart: 90, debtEnd: 90,
    changeTs: null, startTs: 0, endTs: Y };
  const yieldUsd = DV_YIELDING_SHARE * 0.05 * 90; // 4.275
  const salr = (x: RateVariant, apr = venue) => membraneSalr({ ...base, rates: scenarioIntegrals(apr, 0.05, x) });
  assert.ok(Math.abs(salr(v('MR-CODE', 'n/a')).salrBps - yieldUsd * 100) < 1e-9);
  assert.ok(Math.abs(salr(v('MR-DESIGN-a-seed', 'ov0')).salrBps - (yieldUsd - 0.9) * 100) < 1e-9);
  assert.ok(Math.abs(salr(v('MR-DESIGN-a-seed', 'ova')).salrBps - (yieldUsd - 0.9) * 100) < 1e-9);
  assert.ok(Math.abs(salr(v('MR-CARRY', 'ova')).salrBps - (yieldUsd - 0.9) * 100) < 1e-9);
  // No venue yield: the MR-CARRY leg is capped at the realized gain (0); MR-DESIGN ova pays a in full as debt.
  const zero = [{ ts: 0, apr: 0 }];
  assert.equal(salr(v('MR-CARRY', 'ova'), zero).salrBps, 0);
  assert.ok(Math.abs(salr(v('MR-DESIGN-a-seed', 'ova'), zero).salrBps - -90) < 1e-9);
  // A recall at mid-year: claim and debt fall to 0; half a year of yield on the claim; the sold units are marked.
  const r = membraneSalr({ ...base, unitsEnd: 95, claimEnd: 0, debtEnd: 0, changeTs: Y / 2, rates: scenarioIntegrals(venue, 0.05, v('MR-CODE', 'n/a')) });
  assert.ok(Math.abs(r.venueYieldUsd - yieldUsd / 2) < 1e-9);
  assert.ok(Math.abs(r.salrBps - (95 + yieldUsd / 2 - 100) * 100) < 1e-9);
  assert.throws(() => membraneSalr({ ...base, debtStart: 200, rates: scenarioIntegrals(venue, 0.05, v('MR-CODE', 'n/a')) }), /starting equity/);
  assert.equal(incumbentSalrBps(100, 98), -200);
  assert.equal(incumbentSalrBps(100, 98, 3), 100);
});

test('calm gap: (Membrane carry − incumbent loop) net yield per unit equity, bps per year, averaged over the points', () => {
  const points = [{ ts: 0, collateralApr: 0.1, borrowApr: 0.06, venueApr: 0.05 }];
  // Incumbent at L_i = 0.9: 0.1/0.1 − 0.06·0.9/0.1 = 0.46. Membrane at L = 0.9 (MR-CODE): 0.1 + 0.9·0.95·0.05 = 0.14275.
  const g = calmGapBpsYr({ equityUsd: 1, incumbentLtv: 0.9, membraneLtv: 0.9, points, y0: 0.05, variant: v('MR-CODE', 'n/a') });
  assert.ok(Math.abs(g - (0.14275 - 0.46) * 1e4) < 1e-9);
  const d = calmGapBpsYr({ equityUsd: 1, incumbentLtv: 0.9, membraneLtv: 0.9, points, y0: 0.05, variant: v('MR-DESIGN-a-seed', 'ov0') });
  assert.ok(Math.abs(g - d - 0.9 * 0.01 * 1e4) < 1e-9, 'a-seed charges 1% on the deployed debt');
  // A positive carry: borrowing above the collateral yield makes the loop lose and the carry win.
  const neg = [{ ts: 0, collateralApr: 0.03, borrowApr: 0.08, venueApr: 0.05 }];
  assert.ok(calmGapBpsYr({ equityUsd: 1, incumbentLtv: 0.8, membraneLtv: 0.8, points: neg, y0: 0.05, variant: v('MR-CODE', 'n/a') }) > 0);
  assert.throws(() => calmGapBpsYr({ equityUsd: 1, incumbentLtv: 0.8, membraneLtv: 0.8, points: [], y0: 0, variant: v('MR-CODE', 'n/a') }), /no calm points/);
});
