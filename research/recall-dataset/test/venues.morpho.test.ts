// Morpho exit models and AdaptiveCurveIrm. Expected values are hand-derived from the cited sources:
// metamorpho-v1.1@3b17547ee4 MetaMorphoV1_1.sol:828-895; vault-v2@30ca75f6ab VaultV2.sol:707-798;
// morpho-blue-irm@b9a580635f AdaptiveCurveIrm.sol:76-149, ConstantsLib.sol:10-32, ExpLib.sol:25-48.
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  morphoMarketAvailable, metaMorphoReachable, metaMorphoMaxWithdraw, metaMorphoWithdraw, rebuildMorphoMarket,
  vaultV2Exit, VAULT_V2_MEMBRANE_REACHABLE, morphoWExp, irmErr, irmCurve, irmBorrowRate, irmRatePath, IRM, morphoSupplyRate,
} from '../src/venues/morpho.ts';
import type { QueueEntry, MorphoFlow } from '../src/venues/morpho.ts';
import { SECONDS_PER_YEAR } from '../src/venues/math.ts';

const close = (a: number, b: number, tol = 1e-12) => assert.ok(Math.abs(a - b) <= tol * Math.max(1, Math.abs(b)), `${a} != ${b}`);

describe('market and MetaMorpho queue walk', () => {
  // m1: vault supplies 300 into a market with 1,000 supplied / 900 borrowed → withdrawable min(300, 100) = 100
  // m2: vault supplies 500 into 2,000 / 1,000 → 500;  idle: vault supplies 200 into 200 / 0 → 200
  const queue: QueueEntry[] = [
    { marketId: 'm1', vaultSupplyAssets: 300, market: { totalSupplyAssets: 1_000, totalBorrowAssets: 900 } },
    { marketId: 'm2', vaultSupplyAssets: 500, market: { totalSupplyAssets: 2_000, totalBorrowAssets: 1_000 } },
    { marketId: 'idle', vaultSupplyAssets: 200, market: { totalSupplyAssets: 200, totalBorrowAssets: 0 } },
  ];
  it('market available = supply − borrow, capped by the singleton balance when given', () => {
    assert.equal(morphoMarketAvailable({ totalSupplyAssets: 1_000, totalBorrowAssets: 900 }), 100);
    assert.equal(morphoMarketAvailable({ totalSupplyAssets: 1_000, totalBorrowAssets: 900 }, 40), 40);
  });
  it('reachable = Σ min(vault supply_i, available_i) = 100 + 500 + 200', () => {
    assert.equal(metaMorphoReachable(queue), 800);
    assert.equal(metaMorphoMaxWithdraw(1_000, queue), 800);
    assert.equal(metaMorphoMaxWithdraw(600, queue), 600);
  });
  it('withdraw walks the queue in order and mutates state for the next claimant', () => {
    const r = metaMorphoWithdraw(queue, 700);
    assert.equal(r.ok, true);
    assert.deepEqual(r.perMarket, [{ marketId: 'm1', withdrawn: 100 }, { marketId: 'm2', withdrawn: 500 }, { marketId: 'idle', withdrawn: 100 }]);
    assert.equal(metaMorphoReachable(r.after), 100);
  });
  it('all or nothing: 900 > 800 reverts NotEnoughLiquidity and nothing moves', () => {
    const r = metaMorphoWithdraw(queue, 900);
    assert.equal(r.ok, false);
    assert.equal(r.total, 0);
    assert.equal(metaMorphoReachable(r.after), 800);
  });
  it('a reverting market is skipped (try/catch)', () => {
    const q2 = queue.map((e) => (e.marketId === 'm2' ? { ...e, reverts: true } : e));
    assert.equal(metaMorphoReachable(q2), 300);
  });
});

describe('market flow rebuild', () => {
  const at = (block: number, txIndex: number) => ({ block, txIndex, logIndex: 0 });
  it('Supply/Repay/Liquidate add, Withdraw/Borrow take; bad debt and interest leave liquidity unchanged', () => {
    const flows: MorphoFlow[] = [
      { ...at(1, 0), kind: 'Withdraw', assets: 60 },
      { ...at(1, 1), kind: 'Liquidate', repaidAssets: 30, badDebtAssets: 5 },
      { ...at(1, 2), kind: 'AccrueInterest', interest: 7 },
      { ...at(2, 0), kind: 'Supply', assets: 100 },
      { ...at(2, 1), kind: 'Borrow', assets: 150 },
      { ...at(2, 2), kind: 'Repay', assets: 20 },
    ];
    const r = rebuildMorphoMarket({ totalSupplyAssets: 1_000, totalBorrowAssets: 900 }, flows);
    // block 1: 100 − 60 + 30 = 70; block 2: 70 + 100 − 150 + 20 = 40
    assert.deepEqual(r.blocks.map((b) => [b.startLiquidity, b.inflows, b.withdraws, b.borrows, b.endLiquidity]), [[100, 30, 60, 0, 70], [70, 120, 0, 150, 40]]);
    assert.equal(r.end.totalSupplyAssets, 1_000 - 60 - 5 + 7 + 100);
  });
  it('a borrow above available liquidity means missing logs', () => {
    assert.throws(() => rebuildMorphoMarket({ totalSupplyAssets: 1_000, totalBorrowAssets: 900 }, [{ ...at(1, 0), kind: 'Borrow', assets: 101 }]), /Borrow/);
  });
});

describe('Vault V2', () => {
  const s = {
    idle: 100, liquidityAdapterLiquidity: 200,
    otherAdapters: [{ id: 'A', liquidity: 500, forceDeallocatePenalty: 0.02 }, { id: 'B', liquidity: 1_000, forceDeallocatePenalty: 0.01 }],
  };
  it('Membrane reaches 0: maxWithdraw is hard-coded to 0 (B2)', () => {
    assert.equal(VAULT_V2_MEMBRANE_REACHABLE, 0);
  });
  it('below the penalty: idle + liquidity adapter = 300', () => {
    const r = vaultV2Exit(1_000, s, { allowForceDeallocate: false, order: 'as_given', maxPenalty: 0.02 });
    assert.equal(r.received, 300);
  });
  it('force-deallocate, lowest penalty first: d = min(1,000, 700/1.01) = 693.07, penalty 6.93', () => {
    const r = vaultV2Exit(1_000, s, { allowForceDeallocate: true, order: 'lowest_penalty_first', maxPenalty: 0.02 });
    close(r.viaForceDeallocate, 700 / 1.01);
    close(r.penalty, (700 / 1.01) * 0.01);
    close(r.consumed, 1_000);
  });
  it('force-deallocate as given: A 500 (pen 10), then B 190/1.01', () => {
    const r = vaultV2Exit(1_000, s, { allowForceDeallocate: true, order: 'as_given', maxPenalty: 0.02 });
    close(r.viaForceDeallocate, 500 + 190 / 1.01);
    close(r.penalty, 10 + (190 / 1.01) * 0.01);
    close(r.consumed, 1_000);
  });
  it('rejects a penalty above the 2% cap', () => {
    assert.throws(() => vaultV2Exit(1, { idle: 0, liquidityAdapterLiquidity: 0, otherAdapters: [{ id: 'x', liquidity: 1, forceDeallocatePenalty: 0.03 }] }, { allowForceDeallocate: true, order: 'as_given', maxPenalty: 1 }), /2%/);
  });
});

describe('AdaptiveCurveIrm', () => {
  it('constants: steepness 4, target 90%, speed 50/yr, initial 4%, bounds 0.1%–200%', () => {
    assert.equal(IRM.CURVE_STEEPNESS, 4);
    assert.equal(IRM.TARGET_UTILIZATION, 0.9);
    close(IRM.ADJUSTMENT_SPEED_PER_S * SECONDS_PER_YEAR, 50);
  });
  it('curve: u = 0.9 → r; u = 1 → 4r; u = 0 → r/4; u = 0.45 → 0.625r', () => {
    close(irmCurve(0.04, irmErr(0.9)), 0.04);
    close(irmCurve(0.04, irmErr(1)), 0.16);
    close(irmCurve(0.04, irmErr(0)), 0.01);
    close(irmCurve(0.04, irmErr(0.45)), 0.025);
  });
  it('wExp follows the source approximation: wExp(1) = 2·(1 + r + r²/2), r = 1 − ln2 = 2.70786429…', () => {
    const r = 1 - 0.693147180559945309;
    close(morphoWExp(1), 2 * (1 + r + (r * r) / 2));
    close(morphoWExp(1), 2.70786429167842, 1e-13);
    close(morphoWExp(0.5), 1.6510114722383655, 1e-13); // q = 1, r = 0.5 − ln2
    assert.equal(morphoWExp(-50), 0);                     // below ln(1e-18)
  });
  it('first interaction: rate at target = 4%, curve applied', () => {
    const r = irmBorrowRate(1, 0, 0);
    close(r.endRateAtTarget, 0.04);
    close(r.avgBorrowRate, 0.16);
  });
  it('u = 100% for yr/50: rateAtTarget × wExp(1); avg = curve((start + end + 2·mid)/4)', () => {
    const r = irmBorrowRate(1, 0.04, SECONDS_PER_YEAR / 50);
    const end = 0.04 * morphoWExp(1);
    const mid = 0.04 * morphoWExp(0.5);
    close(r.endRateAtTarget, end);
    close(r.avgBorrowRate, 4 * ((0.04 + end + 2 * mid) / 4));
  });
  it('rate at target is clamped to [0.1%, 200%]', () => {
    close(irmBorrowRate(1, 0.04, SECONDS_PER_YEAR).endRateAtTarget, 2);
    close(irmBorrowRate(0, 0.04, SECONDS_PER_YEAR).endRateAtTarget, 0.001);
  });
  it('rate path: each step accrues over the previous interval at the previous utilization', () => {
    const p = irmRatePath(0.04, 0, 0.9, [{ ts: 3_600, utilization: 1 }, { ts: 7_200, utilization: 1 }]);
    close(p[0].avgBorrowRate, 0.04);                 // u = 0.9 held for the first hour: err = 0
    assert.ok(p[1].avgBorrowRate > 0.16);            // u = 1 for the second hour: above 4·4% and rising
    close(p[1].rateAtTarget, 0.04 * morphoWExp(50 * 3_600 / SECONDS_PER_YEAR));
  });
  it('supply rate = borrow · u · (1 − fee)', () => {
    close(morphoSupplyRate(0.1, 0.9, 0.1), 0.081);
  });
});
