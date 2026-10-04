// Aave v3.3+ liquidation (aave-v3-origin@8305565ae3 LiquidationLogic.sol:43-64, 166-460, 583-625; GenericLogic.sol:126-164;
// ValidationLogic.sol:32, 281-284). Hand-derived numbers; collateral and debt at $1 unless stated; bonus 105%, fee 10%.
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  aaveHealthFactor, aaveLiquidationCall, aaveMaxNonRevertingCover, aaveRuleLiquidator, observedAaveLiquidationLoss,
  AAVE_DEFAULT_CLOSE_FACTOR, AAVE_CLOSE_FACTOR_HF_THRESHOLD, AAVE_MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD_USD, AAVE_MIN_LEFTOVER_BASE_USD,
} from '../src/incumbents/aaveV3.ts';
import type { AavePosition } from '../src/incumbents/aaveV3.ts';

const close = (a: number, b: number, tol = 1e-12) => assert.ok(Math.abs(a - b) <= tol * Math.max(1, Math.abs(b)), `${a} != ${b}`);

const col = (units: number, lt: number, inEMode = false) => ({ asset: 'sUSDe', units, px: 1, lt, liquidationBonus: 1.05, liquidationProtocolFee: 0.1, inEMode });
const pos = (c: number, lt: number, debt: number): AavePosition => ({ collaterals: [col(c, lt)], debts: [{ asset: 'USDC', units: debt, px: 1 }], eMode: null });

describe('constants read from LiquidationLogic', () => {
  it('close factor 50%, HF threshold 0.95, $2,000 base threshold, $1,000 leftover', () => {
    assert.equal(AAVE_DEFAULT_CLOSE_FACTOR, 0.5);
    assert.equal(AAVE_CLOSE_FACTOR_HF_THRESHOLD, 0.95);
    assert.equal(AAVE_MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD_USD, 2000);
    assert.equal(AAVE_MIN_LEFTOVER_BASE_USD, 1000);
  });
});

describe('close-factor branches', () => {
  it('HF 0.9677 > 0.95, both sides ≥ $2,000 → 50% of total debt (4,650 of 9,300); seize 4,882.5, fee 23.25', () => {
    const r = aaveLiquidationCall(pos(10_000, 0.9, 9_300), 'sUSDe', 'USDC', Infinity);
    assert.ok(r.ok);
    assert.equal(r.closeFactorApplied, 0.5);
    close(r.actualDebtToLiquidate, 4_650);
    close(r.collateralToLiquidator + r.protocolFeeUnits, 4_882.5);
    close(r.protocolFeeUnits, 23.25);           // (4,882.5 − 4,882.5/1.05)·10%
    close(r.collateralToLiquidator, 4_859.25);
  });
  it('HF exactly 0.95 → 100% (the threshold is inclusive: 50% only when HF > 0.95)', () => {
    const p = pos(7_600, 0.75, 6_000);
    assert.equal(aaveHealthFactor(p), 0.95);
    const r = aaveLiquidationCall(p, 'sUSDe', 'USDC', Infinity);
    assert.ok(r.ok);
    assert.equal(r.closeFactorApplied, 1);
    close(r.actualDebtToLiquidate, 6_000);
    close(r.protocolFeeUnits, 30);
  });
  it('HF 0.94 → 100%', () => {
    const r = aaveLiquidationCall(pos(7_520, 0.75, 6_000), 'sUSDe', 'USDC', Infinity);
    assert.ok(r.ok);
    assert.equal(r.closeFactorApplied, 1);
  });
  it('collateral side below $2,000 → 100% even with HF 0.964', () => {
    const r = aaveLiquidationCall(pos(1_500, 0.9, 1_400), 'sUSDe', 'USDC', Infinity);
    assert.ok(r.ok);
    assert.equal(r.closeFactorApplied, 1);
    close(r.actualDebtToLiquidate, 1_400);
    close(r.collateralToLiquidator, 1_463);     // 1,470 seized − 7 fee
  });
  it('50% applies to total debt: a reserve holding ≤ half the debt is liquidatable in full', () => {
    // debts 3,000 USDC + 5,000 USDT = 8,000; collateral 8,500 at LT 0.9 → HF 0.95625; half of total = 4,000
    const p: AavePosition = { collaterals: [col(8_500, 0.9)], debts: [{ asset: 'USDC', units: 3_000, px: 1 }, { asset: 'USDT', units: 5_000, px: 1 }], eMode: null };
    const a = aaveLiquidationCall(p, 'sUSDe', 'USDC', Infinity);
    const b = aaveLiquidationCall(p, 'sUSDe', 'USDT', Infinity);
    assert.ok(a.ok && b.ok);
    close(a.maxLiquidatableDebtUnits, 3_000);
    close(b.maxLiquidatableDebtUnits, 4_000);
  });
  it('the dust rule is per reserve: 3,500 of a 4,000 USDT reserve would leave $500 of that debt → MustNotLeaveDust', () => {
    const p: AavePosition = { collaterals: [col(7_500, 0.9)], debts: [{ asset: 'USDC', units: 3_000, px: 1 }, { asset: 'USDT', units: 4_000, px: 1 }], eMode: null };
    assert.deepEqual(aaveLiquidationCall(p, 'sUSDe', 'USDT', Infinity), { ok: false, reason: 'MustNotLeaveDust' });
  });
  it('HF ≥ 1 reverts HealthFactorNotBelowThreshold', () => {
    assert.deepEqual(aaveLiquidationCall(pos(10_000, 0.9, 8_000), 'sUSDe', 'USDC', Infinity), { ok: false, reason: 'HealthFactorNotBelowThreshold' });
  });
});

describe('collateral cap, bad debt and dust', () => {
  it('collateral short: seize all 1,000; debt covered 1,000/1.05; the rest becomes deficit', () => {
    const r = aaveLiquidationCall(pos(1_000, 0.9, 1_000), 'sUSDe', 'USDC', Infinity);
    assert.ok(r.ok);
    close(r.actualDebtToLiquidate, 1_000 / 1.05);
    close(r.protocolFeeUnits, (1_000 - 1_000 / 1.05) * 0.1);
    assert.equal(r.hasNoCollateralLeft, true);
    close(r.deficitUsd, 1_000 - 1_000 / 1.05);
    assert.equal(r.after.debts[0].units, 0);
  });
  it('a 50% call that leaves < $1,000 collateral reverts MustNotLeaveDust; the largest passing cover leaves exactly $1,000', () => {
    const p = pos(2_002.1, 0.95, 2_000);        // HF 0.95099… > 0.95, both sides ≥ $2,000 → 50% → 1,000 → leftover 952.1
    assert.deepEqual(aaveLiquidationCall(p, 'sUSDe', 'USDC', Infinity), { ok: false, reason: 'MustNotLeaveDust' });
    const cover = aaveMaxNonRevertingCover(p, 'sUSDe', 'USDC')!;
    close(cover, (2_002.1 - 1_000) / 1.05, 1e-9);
    const r = aaveLiquidationCall(p, 'sUSDe', 'USDC', cover);
    assert.ok(r.ok);
    close(r.after.collaterals[0].units, 1_000, 1e-9);
  });
});

describe('e-mode as an input', () => {
  it('the e-mode LT and bonus replace the reserve values for a collateral in the category bitmap', () => {
    const p: AavePosition = { collaterals: [col(10_000, 0.8, true)], debts: [{ asset: 'USDC', units: 9_000, px: 1 }], eMode: { categoryId: 2, lt: 0.93, liquidationBonus: 1.01 } };
    close(aaveHealthFactor(p), 9_300 / 9_000);
    const q = { ...p, debts: [{ asset: 'USDC', units: 9_500, px: 1 }] };   // HF 0.9789
    const r = aaveLiquidationCall(q, 'sUSDe', 'USDC', Infinity);
    assert.ok(r.ok);
    close(r.collateralToLiquidator + r.protocolFeeUnits, 4_750 * 1.01);
    const outside = { ...q, collaterals: [col(10_000, 0.8, false)] };
    close(aaveHealthFactor(outside), 8_000 / 9_500);
  });
});

describe('rule-based liquidator', () => {
  const cfg = (maxCallsPerTick: number) => ({
    collateral: { asset: 'sUSDe', lt: 0.9, liquidationBonus: 1.05, liquidationProtocolFee: 0.1, inEMode: false },
    debtAsset: 'USDC', eMode: null, maxCallsPerTick, accrual: { kind: 'none' as const },
  });
  const ticks = [{ block: 1, ts: 0, collateralPx: 1, marketPx: 0.99 }];
  it('one call per tick: the 50% call above', () => {
    const r = aaveRuleLiquidator(ticks, { collateralUnits: 10_000, debtUsd: 9_300 }, cfg(1));
    assert.equal(r.events.length, 1);
    close(r.totals.repaidUsd, 4_650);
    close(r.totals.protocolFeeUsd, 23.25);
    close(r.totals.borrowerLossOracleUsd, 232.5);   // 4,882.5 seized − 4,650 repaid
    close(r.totals.borrowerLossMarketUsd!, 4_882.5 * 0.99 - 4_650);
  });
  it('repeated calls until HF ≥ 1: 4,650 then 2,325 (HF 0.9905 → 1.036)', () => {
    const r = aaveRuleLiquidator(ticks, { collateralUnits: 10_000, debtUsd: 9_300 }, cfg(10));
    assert.equal(r.events.length, 2);
    close(r.events[1].repaidUsd, 2_325);
    close(r.end.debtUsd, 2_325);
    close(r.end.collateralUnits, 10_000 - 4_882.5 - 2_441.25);
  });
  it('requires an explicit calls-per-tick choice', () => {
    assert.throws(() => aaveRuleLiquidator(ticks, { collateralUnits: 1, debtUsd: 1 }, cfg(0)), /maxCallsPerTick/);
  });
});

describe('observed LiquidationCall loss', () => {
  it('the event amount excludes the protocol fee: 4,859.25 → 4,882.5 seized, loss 232.5', () => {
    const r = observedAaveLiquidationLoss({ debtToCover: 4_650, liquidatedCollateralAmount: 4_859.25 }, 1, 1.05, 0.1);
    close(r.seizedUnits, 4_882.5);
    close(r.protocolFeeUnits, 23.25);
    close(r.borrowerLossUsd, 232.5);
  });
});
