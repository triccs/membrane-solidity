// SALR accounting (spec §4.5) and the clean-story Material test (spec §11). Hand-derived numbers.
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  salrBps, incumbentEquity, membraneEquity, accrueOnPath, incumbentSalr, membraneSalr, calmGapBpsYr,
  materialMarginBps, materialPasses, unwindCostUsd,
} from '../src/incumbents/salr.ts';
import { tabulatedDepthModel } from '../src/venues/curve.ts';
import { SECONDS_PER_YEAR } from '../src/venues/math.ts';

const close = (a: number, b: number, tol = 1e-12) => assert.ok(Math.abs(a - b) <= tol * Math.max(1, Math.abs(b)), `${a} != ${b}`);
const YR = SECONDS_PER_YEAR;

describe('SALR from equity marks', () => {
  it('(equity_end − equity_start + cash out)/equity_start × 1e4', () => {
    close(salrBps(100_000, 99_000, 0), -100);
    close(salrBps(100_000, 99_000, 500), -50);
    assert.throws(() => salrBps(0, 1, 0), /equity_start/);
  });
  it('equity: C − D at NAV for the loop; C + claim(P) − D for Membrane', () => {
    close(incumbentEquity(1_000_000, 1.2, 1_100_000), 100_000);
    close(membraneEquity(100_000, 1.2, 95_000, 110_000), 105_000);
  });
});

describe('accrual along a rate path', () => {
  it('1,000,000 at 10% for one year: linear 100,000; Aave compounded 1 + x + x²/2 + x³/6 → 105,166.67; continuous 105,170.92', () => {
    const steps = [{ ts: 0, apr: 0.1 }];
    close(accrueOnPath(1_000_000, steps, 0, YR, 'linear'), 100_000, 1e-10);
    close(accrueOnPath(1_000_000, steps, 0, YR, 'aave_compounded'), 1_000_000 * (0.1 + 0.005 + 0.1 ** 3 / 6), 1e-10);
    close(accrueOnPath(1_000_000, steps, 0, YR, 'continuous'), 1_000_000 * (Math.exp(0.1) - 1), 1e-10);
  });
  it('a rate spike counts: 5% for 3 days then 14% for 4 days (E3-style), compounded per step', () => {
    const steps = [{ ts: 0, apr: 0.05 }, { ts: 3 * 86_400, apr: 0.14 }];
    const g = (apr: number, d: number) => { const x = (apr * d * 86_400) / YR; return 1 + x + x * x / 2 + x ** 3 / 6; };
    close(accrueOnPath(1_000_000, steps, 0, 7 * 86_400, 'aave_compounded'), 1_000_000 * (g(0.05, 3) * g(0.14, 4) - 1), 1e-10);
  });
  it('refuses a window that starts before the first rate step (no default rate)', () => {
    assert.throws(() => accrueOnPath(1, [{ ts: 10, apr: 0.1 }], 0, 20, 'linear'), /no rate step/);
  });
});

describe('component breakdown and reconciliation', () => {
  it('incumbent loop: +300 yield − 900 borrow − 250 liquidation − 150 unwind on 100,000 equity = −100 bps; residual 0 against the marks', () => {
    const b = incumbentSalr(
      { collateralYieldUsd: 300, borrowCostUsd: 900, liquidationLossUsd: 250, unwindCostUsd: 150, markToNavUsd: 0 },
      100_000, { equityEndUsd: 99_000, netCashOutUsd: 0 },
    );
    close(b.salrBps, -100);
    close(b.componentsBps.borrowCost, -90);
    close(b.residualBps!, 0);
  });
  it('a missing component shows up as residual instead of being absorbed', () => {
    const b = incumbentSalr(
      { collateralYieldUsd: 300, borrowCostUsd: 900, liquidationLossUsd: 0, unwindCostUsd: 150, markToNavUsd: 0 },
      100_000, { equityEndUsd: 99_000, netCashOutUsd: 0 },
    );
    close(b.residualBps!, -25);
  });
  it('Membrane carry: forgone carry is a memo line, not added', () => {
    const b = membraneSalr(
      { collateralYieldUsd: 200, venueYieldUsd: 120, borrowCostUsd: 20, liquidationLossUsd: 0, unwindCostUsd: 0, markToNavUsd: 0, forgoneCarryUsd: 80 },
      100_000,
    );
    close(b.salrBps, 30);
    close(b.forgoneCarryBps, 8);
    assert.equal(b.residualBps, null);
  });
  it('unwind cost from a depth model: size × slippage; null when the model cannot fill', () => {
    const dm = tabulatedDepthModel('t', { 10: 1e6, 50: 5e6 }, { ref: 'nav', proxy: 'none', midPxUsd: null, navPxUsd: 1 });
    close(unwindCostUsd(dm, 3e6)!, 3e6 * 0.003);
    assert.equal(unwindCostUsd(dm, 1e7), null);
  });
});

describe('clean-story Material test: ΔSALR + calm_gap·h/365 > 0 in both MR-DESIGN siblings', () => {
  it('calm gap: (membrane net − incumbent net) / equity in bps per year', () => {
    close(calmGapBpsYr(9_000, 7_000, 100_000), 200);
  });
  it('seed −30 + 200·73/365 = +10 passes; track −60 + 40 = −20 fails → the cell fails', () => {
    close(materialMarginBps({ deltaSalrBps: -30, calmGapBpsYr: 200, holdingDaysMedian: 73 }), 10);
    const r = materialPasses(
      { deltaSalrBps: -30, calmGapBpsYr: 200, holdingDaysMedian: 73 },
      { deltaSalrBps: -60, calmGapBpsYr: 200, holdingDaysMedian: 73 },
    );
    assert.equal(r.pass, false);
    close(r.seedMarginBps, 10);
    close(r.trackMarginBps, -20);
  });
  it('a margin of exactly 0 is not Material (strict >)', () => {
    assert.equal(materialPasses({ deltaSalrBps: -40, calmGapBpsYr: 200, holdingDaysMedian: 73 }, { deltaSalrBps: 5, calmGapBpsYr: 0, holdingDaysMedian: 10 }).pass, false);
  });
});
