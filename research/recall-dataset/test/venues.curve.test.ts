// Curve StableSwap-NG integer math (stableswap-ng@911b5b45e4) and the generic depth combinators.
// No TokenExchange amounts or pool A/fee reads are in the offline cache (Wamia records only reUSD/USDC balances and
// stored_rates at block 25829822, config/addresses.json), so these checks are hand-derived and invariant-derived.
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  curveGetD, curveGetY, curveXp, curveDynamicFee, curveGetDy, curveGetDyParts, curveMidRate, curvePoolFromSpec,
  curveDepthModel, chainDepth, parallelDepth, tabulatedDepthModel, maxProxy, CURVE_FEE_DENOMINATOR,
} from '../src/venues/curve.ts';
import type { CurveNgPool, CurvePoolSpec } from '../src/venues/curve.ts';

const E18 = 10n ** 18n;
const close = (a: number, b: number, tol = 1e-12) => assert.ok(Math.abs(a - b) <= tol * Math.max(1, Math.abs(b)), `${a} != ${b}`);

// USDC/USDT style: both 6 decimals, stored_rates = 10^(36−6) = 1e30.
const pool6 = (b0: bigint, b1: bigint, A: bigint, fee: bigint, mult: bigint): CurveNgPool => ({
  balances: [b0 * 10n ** 6n, b1 * 10n ** 6n], rates: [10n ** 30n, 10n ** 30n], ampPrecise: A * 100n, fee, offpegFeeMultiplier: mult,
});

describe('get_D solves the StableSwap invariant', () => {
  it('balanced: D = Σx', () => {
    assert.equal(curveGetD([1_000n * E18, 1_000n * E18], 200n * 100n), 2_000n * E18);
  });
  it('imbalanced 1.5M / 0.5M, A = 100: matches a float Newton solve of A·n·S + D = A·n·D + D³/(4·x0·x1)', () => {
    const x0 = 1_500_000;
    const x1 = 500_000;
    const Ann = 100 * 2;
    let Df = x0 + x1;
    for (let k = 0; k < 100; k++) {
      const f = Ann * (x0 + x1) + Df - Ann * Df - Df ** 3 / (4 * x0 * x1);
      const fp = 1 - Ann - (3 * Df ** 2) / (4 * x0 * x1);
      Df -= f / fp;
    }
    const D = curveGetD([1_500_000n * E18, 500_000n * E18], 100n * 100n);
    close(Number(D) / 1e18, Df, 1e-12);
  });
  it('get_y keeps D: setting x[i] = x and solving for x[j] returns to the same invariant', () => {
    const xp = [1_500_000n * E18, 500_000n * E18];
    const amp = 100n * 100n;
    const D = curveGetD(xp, amp);
    const x = xp[0] + 10_000n * E18;
    const y = curveGetY(0, 1, x, xp, amp, D);
    const D2 = curveGetD([x, y], amp);
    assert.ok(D2 - D <= 2n && D - D2 <= 2n, `${D} vs ${D2}`);
  });
});

describe('dynamic off-peg fee', () => {
  it('at balance: the base fee', () => {
    assert.equal(curveDynamicFee(1n * E18, 1n * E18, 4_000_000n, 20_000_000_000n), 4_000_000n);
  });
  it('xp_i = 3·xp_j, fee 0.04%, multiplier 2: 2e10·4e6/((1e10)·4·3/16 + 1e10) = 8e16/1.75e10 → 4,571,428', () => {
    assert.equal(curveDynamicFee(3n * E18, 1n * E18, 4_000_000n, 20_000_000_000n), 4_571_428n);
  });
  it('multiplier ≤ 1 returns the base fee', () => {
    assert.equal(curveDynamicFee(3n * E18, 1n * E18, 4_000_000n, CURVE_FEE_DENOMINATOR), 4_000_000n);
  });
  it('get_dy = (dy − fee(dy))·1e18/rate, fee computed at the averaged pre/post balances', () => {
    const p = pool6(1_200_000n, 800_000n, 200n, 4_000_000n, 20_000_000_000n);
    const parts = curveGetDyParts(p, 0, 1, 50_000n * 10n ** 6n, 'exchange');
    const xp = curveXp(p);
    const dyRaw = xp[1] - parts.y - 1n;
    const expectFee = curveDynamicFee((xp[0] + parts.x) / 2n, (xp[1] + parts.y) / 2n, 4_000_000n, 20_000_000_000n);
    assert.equal(parts.dynamicFee, expectFee);
    assert.equal(parts.dy, ((dyRaw - (expectFee * dyRaw) / CURVE_FEE_DENOMINATOR) * E18) / 10n ** 30n);
    assert.ok(parts.dynamicFee > 4_000_000n, 'pool is off balance, so the fee is above base');
  });
});

describe('get_dy', () => {
  const bal = pool6(1_000_000n, 1_000_000n, 1_000n, 1_000_000n, 20_000_000_000n);
  it('symmetric on a balanced pool with equal rates', () => {
    for (const dx of [1n, 1_000n, 100_000n, 900_000n]) {
      const d = dx * 10n ** 6n;
      assert.equal(curveGetDy(bal, 0, 1, d, 'views'), curveGetDy(bal, 1, 0, d, 'views'));
    }
  });
  it('a small trade on a balanced pool loses about the base fee (1 bp) and nothing to curvature at A = 1,000', () => {
    const dy = Number(curveGetDy(bal, 0, 1, 1_000n * 10n ** 6n, 'views')) / 1e6;
    close(dy, 1_000 * (1 - 0.0001), 1e-6);
  });
  it('views floors A to an integer (A() = _A()/100); exchange uses the unrounded _A() — they differ only mid-ramp', () => {
    const ramp: CurveNgPool = { ...pool6(1_500_000n, 500_000n, 0n, 1_000_000n, 20_000_000_000n), ampPrecise: 12_345n };
    const dx = 100_000n * 10n ** 6n;
    assert.notEqual(curveGetDy(ramp, 0, 1, dx, 'views'), curveGetDy(ramp, 0, 1, dx, 'exchange'));
    const flat: CurveNgPool = { ...ramp, ampPrecise: 12_300n };
    assert.equal(curveGetDy(flat, 0, 1, dx, 'views'), curveGetDy(flat, 0, 1, dx, 'exchange'));
    assert.equal(curveGetDy(flat, 0, 1, dx, 'views'), curveGetDy(ramp, 0, 1, dx, 'views'));
  });
  it('rates: an 18-dec coin with oracle rate 1.0968 trades at its rate against a 6-dec coin when balanced in value', () => {
    const spec: CurvePoolSpec = { balances: [1_000_000 / 1.0968, 1_000_000], decimals: [18, 6], assetRates: [1.0968, 1], A: 2_000, fee: 0, offpegFeeMultiplier: 1 };
    const p = curvePoolFromSpec(spec);
    close(curveMidRate(p, 0, 1) * 10 ** (18 - 6), 1.0968, 1e-9);
  });
  it('mid = the no-fee marginal rate: matches dy/dx of a tiny fee-free trade on an imbalanced pool', () => {
    const p = pool6(1_500_000n, 500_000n, 100n, 0n, CURVE_FEE_DENOMINATOR);
    const dx = 10n ** 6n; // 1 token
    const dy = Number(curveGetDy(p, 0, 1, dx, 'exchange'));
    close(curveMidRate(p, 0, 1), dy / Number(dx), 1e-5);
  });
});

describe('depth models', () => {
  const spec: CurvePoolSpec = { balances: [10_000_000, 10_000_000], decimals: [6, 6], assetRates: [1, 1], A: 1_000, fee: 0.0001, offpegFeeMultiplier: 2 };
  const dm = curveDepthModel('usdc-usdt', spec, 0, 1, { ref: 'mid', outPxUsd: 1, navInPxUsd: 1, proxy: 'none', path: 'views' });
  it('mid of a balanced pool is 1; a tiny sale slips by about the 1 bp fee', () => {
    close(dm.midPxUsd!, 1, 1e-12);
    close(dm.slippageFor(1_000)!, 0.0001, 1e-3);
  });
  it('no depth below the fee; depth grows with s; depthAt(slippageFor(usd)) round-trips', () => {
    assert.equal(dm.depthAt(0.5), 0);
    const d10 = dm.depthAt(10);
    const d50 = dm.depthAt(50);
    assert.ok(d10 > 0 && d50 > d10, `${d10} ${d50}`);
    close(dm.slippageFor(d50)!, 0.005, 1e-6);
  });
  it('nav reference needs a nav price', () => {
    assert.throws(() => curveDepthModel('x', spec, 0, 1, { ref: 'nav', outPxUsd: 1, navInPxUsd: null, proxy: 'none', path: 'views' }), /navInPxUsd/);
  });
  const tab = tabulatedDepthModel('tab', { 10: 1e6, 50: 5e6, 200: 1e7 }, { ref: 'nav', proxy: 'hourly', midPxUsd: null, navPxUsd: 1 });
  it('tabulated: linear between points, from the (0, 0) origin, flat and unfillable above the last point', () => {
    close(tab.depthAt(30), 3e6);
    close(tab.depthAt(5), 0.5e6);
    close(tab.depthAt(500), 1e7);
    close(tab.slippageFor(3e6)!, 0.003);
    assert.equal(tab.slippageFor(2e7), null);
    assert.throws(() => tabulatedDepthModel('bad', { 10: 5, 50: 4 }, { ref: 'nav', proxy: 'none', midPxUsd: null, navPxUsd: 1 }), /non-decreasing/);
  });
  it('a stored 0 bps point replaces the assumed origin', () => {
    const t0 = tabulatedDepthModel('t0', { 0: 1e5, 10: 1e6 }, { ref: 'mid', proxy: 'none', midPxUsd: 1, navPxUsd: null });
    assert.equal(t0.depthAt(0), 1e5);
    assert.equal(t0.slippageFor(5e4), 0);
    close(t0.depthAt(5), 5.5e5);
  });
  it('chain: slippage compounds 1 − (1 − s1)(1 − s2); proxy is the worst leg', () => {
    const leg2 = tabulatedDepthModel('leg2', { 10: 2e6, 100: 2e7 }, { ref: 'nav', proxy: 'bound_worst', midPxUsd: null, navPxUsd: 1 });
    const ch = chainDepth('chain', [tab, leg2]);
    const s1 = tab.slippageFor(3e6)!;
    const s2 = leg2.slippageFor(3e6 * (1 - s1))!;
    close(ch.slippageFor(3e6)!, 1 - (1 - s1) * (1 - s2));
    assert.equal(ch.proxy, 'bound_worst');
    close(ch.slippageFor(ch.depthAt(40))!, 0.004, 1e-9);
  });
  it('parallel: depth adds; slippageFor is the smallest s whose summed depth covers the sale', () => {
    const par = parallelDepth('par', [tab, tab]);
    close(par.depthAt(30), 6e6);
    close(par.slippageFor(6e6)!, 0.003, 1e-9);
    assert.equal(maxProxy('none', 'hourly', 'bound_best'), 'bound_best');
  });
});
