// Morpho Blue liquidation (morpho-blue@8e26ca6a8d Morpho.sol:347-417, 527-539; ConstantsLib.sol; SharesMathLib.sol).
// Raw-unit expectations were computed independently in Python with the same integer formulas (values inline).
// Real data: Wamia's health reads of both E4 markets at fork block 25829822 (.cache/wamia @ f54a161).
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, existsSync } from 'node:fs';
import {
  liquidationIncentiveFactor, liquidationIncentiveFactorWad, liquidateRaw, isHealthyRaw, maxBorrowRaw, borrowedAssetsRaw,
  morphoRuleLiquidator, morphoLiquidateUsd, morphoHealthFactor, observedMorphoLiquidationLoss,
} from '../src/incumbents/morphoBlue.ts';
import type { MorphoMarketRaw, MorphoPositionRaw } from '../src/incumbents/morphoBlue.ts';
import type { Tick } from '../src/common/contracts.ts';
import { SECONDS_PER_YEAR } from '../src/venues/math.ts';

const close = (a: number, b: number, tol = 1e-12) => assert.ok(Math.abs(a - b) <= tol * Math.max(1, Math.abs(b)), `${a} != ${b}`);
const LLTV = 915n * 10n ** 15n;

describe('liquidation incentive factor', () => {
  it('LLTV 91.5% → 1/(0.3·0.915 + 0.7) = 1.026167, i.e. the spec’s 261.7 bps', () => {
    close(liquidationIncentiveFactor(0.915), 1.0261672652642382);
    assert.equal(((liquidationIncentiveFactor(0.915) - 1) * 1e4).toFixed(1), '261.7');
  });
  it('WAD form with the contract rounding: 1e36 / 0.9745e18 = 1026167265264238070', () => {
    assert.equal(liquidationIncentiveFactorWad(LLTV), 1_026_167_265_264_238_070n);
  });
  it('capped at 1.15 for low LLTV (LLTV 0.5 → 1/0.85 = 1.176 → 1.15)', () => {
    assert.equal(liquidationIncentiveFactor(0.5), 1.15);
    assert.equal(liquidationIncentiveFactorWad(5n * 10n ** 17n), 115n * 10n ** 16n);
  });
});

// Market: 1,000,000 USDC (6 dec) borrowed against 1e18 shares (1e6 shares per unit); 2,000,000 supplied.
// Position: 1,000 PT (18 dec), 900 USDC debt (9e14 shares). Oracle 0.9 USDC per PT → price = 0.9·1e36·1e6/1e18 = 9e23.
const mk: MorphoMarketRaw = { totalSupplyAssets: 2n * 10n ** 12n, totalSupplyShares: 2n * 10n ** 18n, totalBorrowAssets: 10n ** 12n, totalBorrowShares: 10n ** 18n };
const pos: MorphoPositionRaw = { collateral: 1_000n * 10n ** 18n, borrowShares: 9n * 10n ** 14n };
const PX = 9n * 10n ** 23n;

describe('exact liquidate', () => {
  it('health: maxBorrow = 1,000·0.9·0.915 = 823.5 USDC < borrowed 900 → liquidatable', () => {
    assert.equal(maxBorrowRaw(pos, PX, LLTV), 823_500_000n);
    assert.equal(borrowedAssetsRaw(pos, mk), 900_000_000n);
    assert.equal(isHealthyRaw(pos, mk, PX, LLTV), false);
  });
  it('repay half the shares: assets 450 USDC, seized = 450·LIF/0.9 = 513.0836… PT, repaid 450 USDC', () => {
    const r = liquidateRaw(mk, pos, LLTV, PX, 0n, 45n * 10n ** 13n);
    assert.ok(r.ok);
    assert.equal(r.seizedAssets, 513_083_632_222_222_222_222n);
    assert.equal(r.repaidAssets, 450_000_000n);
    assert.equal(r.badDebtAssets, 0n);
  });
  it('repaying all 900 USDC would seize 1,026.17 PT > 1,000 held → reverts (uint128 underflow)', () => {
    const r = liquidateRaw(mk, pos, LLTV, PX, 0n, 9n * 10n ** 14n);
    assert.deepEqual(r, { ok: false, reason: 'UNDERFLOW' });
  });
  it('seize all 1,000 PT: repaid = ceil(900/LIF) → 877.050001 USDC; the rest (22.949999) is realized as bad debt', () => {
    const r = liquidateRaw(mk, pos, LLTV, PX, 1_000n * 10n ** 18n, 0n);
    assert.ok(r.ok);
    assert.equal(r.repaidShares, 877_050_001_000_000n);
    assert.equal(r.repaidAssets, 877_050_001n);
    assert.equal(r.badDebtShares, 22_949_999_000_000n);
    assert.equal(r.badDebtAssets, 22_949_999n);
    assert.equal(r.position.collateral, 0n);
    assert.equal(r.position.borrowShares, 0n);
    assert.equal(r.market.totalBorrowAssets, 999_100_000_000n);   // 1e12 − 900e6
    assert.equal(r.market.totalSupplyAssets, 1_999_977_050_001n); // suppliers absorb the bad debt
  });
  it('rejects a healthy position and inconsistent input', () => {
    assert.deepEqual(liquidateRaw(mk, pos, LLTV, 10n ** 24n, 1n, 0n), { ok: false, reason: 'HEALTHY_POSITION' });
    assert.deepEqual(liquidateRaw(mk, pos, LLTV, PX, 1n, 1n), { ok: false, reason: 'INCONSISTENT_INPUT' });
  });
});

const tick = (block: number, ts: number, px: number, marketPx: number | null = null): Tick => ({ block, ts, collateralPx: px, marketPx });

describe('rule-based liquidator (synthetic paths, spec §8.2)', () => {
  it('full close at the first tick with HF < 1: 1,000 units, debt 900, LLTV 0.915; price 1.00 → 0.98', () => {
    const ticks = [tick(1, 0, 1.0), tick(2, 12, 0.98, 0.975), tick(3, 24, 0.97)];
    close(morphoHealthFactor(1_000, 900, 1.0, 0.915), 1.0166666666666666);   // healthy
    const r = morphoRuleLiquidator(ticks, { collateralUnits: 1_000, debtUsd: 900 }, { lltv: 0.915, mode: { kind: 'full' }, accrual: { kind: 'none' } });
    assert.equal(r.events.length, 1);
    assert.deepEqual(r.firstLiquidation, { block: 2, ts: 12 });
    const e = r.events[0];
    close(e.repaidUsd, 900);
    close(e.seizedUnits, (900 * 1.0261672652642382) / 0.98);
    close(e.bonusCostOracleUsd, 900 * 0.0261672652642382, 1e-10); // repaid·(LIF − 1) = 23.55
    close(e.borrowerLossMarketUsd!, e.seizedUnits * 0.975 - 900);
    assert.equal(e.badDebtUsd, 0);
    close(r.end.collateralUnits, 1_000 - e.seizedUnits);
  });
  it('collateral exhausted at 0.85: seize all, repay 850/LIF, bad debt = 900 − that; borrower loss = C − D = −50', () => {
    const r = morphoLiquidateUsd(1_000, 900, 0.85, 0.915, Infinity);
    close(r.repaidUsd, 850 / 1.0261672652642382);
    close(r.badDebtUsd, 900 - 850 / 1.0261672652642382);
    const loss = observedMorphoLiquidationLoss({ seizedUnits: r.seizedUnits, repaidUsd: r.repaidUsd, badDebtUsd: r.badDebtUsd }, 0.85);
    close(loss.borrowerLossUsd, -50, 1e-10);
  });
  it('partial mode repays the stated fraction at each tick while HF < 1', () => {
    const ticks = [tick(1, 0, 0.98), tick(2, 12, 0.98)];
    const r = morphoRuleLiquidator(ticks, { collateralUnits: 1_000, debtUsd: 900 }, { lltv: 0.915, mode: { kind: 'fraction', fraction: 0.5 }, accrual: { kind: 'none' } });
    close(r.events[0].repaidUsd, 450);
    // after: col 1000 − 450·LIF/0.98, debt 450 → HF = (528.80·0.98·0.915)/450 = 1.0537 → no second call
    assert.equal(r.events.length, 1);
  });
  it('debt accrues along a borrow-rate path with Morpho’s Taylor compounding (debt 900, 20% APR, 1 day)', () => {
    const ticks = [tick(1, 0, 1.2), tick(2, 86_400, 1.2)];
    const r = morphoRuleLiquidator(ticks, { collateralUnits: 1_000, debtUsd: 900 }, { lltv: 0.915, mode: { kind: 'full' }, accrual: { kind: 'rate_path', steps: [{ ts: 0, apr: 0.2 }] } });
    const x = (0.2 * 86_400) / SECONDS_PER_YEAR;
    close(r.end.debtUsd, 900 * (1 + x + x * x / 2 + x ** 3 / 6));
    close(r.interestUsd, r.end.debtUsd - 900);
  });
});

describe('Wamia E4 health reads replay Morpho’s _isHealthy math (fork block 25829822)', () => {
  const root = new URL('../.cache/wamia/', import.meta.url);
  const files = ['fixtures/health-usdc-forkblock.json', 'fixtures/health-usdt-forkblock.json', 'results/baseline-historical/timeseries.json'];
  const have = files.every((f) => existsSync(new URL(f, root)));
  it('maxBorrow = collateral·oracle·LLTV within the two floor roundings; HF = maxBorrow/borrowAssets; flag = maxBorrow < borrowAssets', { skip: have ? false : 'Wamia cache not fetched (scripts/fetch-sources.sh)' }, () => {
    const t0 = (JSON.parse(readFileSync(new URL(files[2], root), 'utf8')) as { label: string; oraclePrice: number }[]).find((r) => r.label === 't0')!;
    let n = 0;
    for (const f of files.slice(0, 2)) {
      const rows = JSON.parse(readFileSync(new URL(f, root), 'utf8')) as { collateral: string; borrowAssets: string; maxBorrow: string; liquidatable: boolean; healthFactor: number }[];
      for (const r of rows) {
        const col = Number(r.collateral);
        const mb = Number(r.maxBorrow);
        const ba = Number(r.borrowAssets);
        if (col === 0) continue;
        const pred = col * t0.oraclePrice * 0.915;
        assert.ok(pred - mb >= -1e-3 && pred - mb <= 2 + 1e-3, `maxBorrow ${mb} vs ${pred}`);   // floor then floor: 0 ≤ pred − mb < 2
        if (ba > 0) {
          assert.equal(r.healthFactor, mb / ba);
          assert.equal(r.liquidatable, mb < ba);
          // the float HF differs from the on-chain one only by the two floors on maxBorrow: < 2 units of debt
          const hf = morphoHealthFactor(col, ba, t0.oraclePrice, 0.915);
          assert.ok(hf - r.healthFactor >= -1e-12 && hf - r.healthFactor <= (2 + 1e-3) / ba, `HF ${hf} vs ${r.healthFactor}`);
        }
        n++;
      }
    }
    assert.ok(n > 150, `only ${n} rows`);
  });
});
