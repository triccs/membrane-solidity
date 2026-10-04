// Aave v3 reserve model: rate curve, gating, the withdrawable amount and the flow rebuild.
// Expected values are hand-derived from aave-v3-origin@8305565ae3 (DefaultReserveInterestRateStrategyV2.sol:124-170;
// ReserveLogic.sol:160-165; ValidationLogic.sol:45-189; Supply/Borrow/FlashLoan/LiquidationLogic call sites).
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  aaveBorrowRate, aaveRates, aaveRateDataFromBps, aaveAvailable, aaveDvCodeProbe, aaveCanSupply, aaveCanWithdraw,
  aaveCanBorrow, aaveCanRepay, rebuildAaveReserve, aaveFlowEffect, aaveWithdrawsAboveAvailable,
} from '../src/venues/aave.ts';
import type { AaveReserveState, AaveFlow } from '../src/venues/aave.ts';
import { fillRequests } from '../src/venues/fill.ts';

const close = (a: number, b: number, tol = 1e-12) => assert.ok(Math.abs(a - b) <= tol * Math.max(1, Math.abs(b)), `${a} != ${b}`);

// base 0, slope1 4%, slope2 60%, u* 90% (bps 0 / 400 / 6000 / 9000).
const rd = aaveRateDataFromBps({ optimalUsageRatio: 9000, baseVariableBorrowRate: 0, variableRateSlope1: 400, variableRateSlope2: 6000 });

describe('rate curve', () => {
  it('below the kink: base + slope1·u/u*', () => {
    close(aaveBorrowRate(0.45, rd), 0.02);       // 0.04·0.45/0.9
    close(aaveBorrowRate(0.9, rd), 0.04);        // at the kink
  });
  it('above the kink: base + slope1 + slope2·(u − u*)/(1 − u*)', () => {
    close(aaveBorrowRate(0.95, rd), 0.34);       // 0.04 + 0.6·0.5
    close(aaveBorrowRate(1, rd), 0.64);          // 0.04 + 0.6
  });
  it('supply rate = borrow · supplyUsage · (1 − RF); deficit enters supplyUsage as unbacked', () => {
    const a = aaveRates({ virtualUnderlyingBalance: 100, totalDebt: 900, deficit: 0, reserveFactor: 0.1 }, rd);
    close(a.borrowUsageRatio, 0.9);
    close(a.borrowRate, 0.04);
    close(a.supplyRate, 0.04 * 0.9 * 0.9);
    const b = aaveRates({ virtualUnderlyingBalance: 100, totalDebt: 900, deficit: 100, reserveFactor: 0.1 }, rd);
    close(b.supplyUsageRatio, 900 / 1100);
    close(b.borrowRate, 0.04);                   // the deficit does not change borrow usage
    close(b.supplyRate, 0.04 * (900 / 1100) * 0.9);
  });
  it('zero debt returns (0, base)', () => {
    const r = aaveRates({ virtualUnderlyingBalance: 100, totalDebt: 0, deficit: 0, reserveFactor: 0.1 }, rd);
    assert.equal(r.supplyRate, 0);
    assert.equal(r.borrowRate, 0);
  });
  it('liquidityTaken prices the post-action usage', () => {
    const r = aaveRates({ virtualUnderlyingBalance: 200, totalDebt: 900, deficit: 0, reserveFactor: 0, liquidityTaken: 100 }, rd);
    close(r.borrowUsageRatio, 0.9);
  });
  it('rejects parameters the setter would reject', () => {
    assert.throws(() => aaveRateDataFromBps({ optimalUsageRatio: 9950, baseVariableBorrowRate: 0, variableRateSlope1: 1, variableRateSlope2: 2 }), /optimalUsageRatio/);
    assert.throws(() => aaveRateDataFromBps({ optimalUsageRatio: 9000, baseVariableBorrowRate: 0, variableRateSlope1: 500, variableRateSlope2: 400 }), /slope1/);
  });
});

const base: AaveReserveState = {
  virtualUnderlyingBalance: 1_000, underlyingBalance: 1_050, totalSupplied: 10_000, accruedToTreasury: 10, totalDebt: 9_000,
  deficit: 0, active: true, paused: false, frozen: false, borrowingEnabled: true, supplyCap: 0, borrowCap: 0,
};

describe('withdrawable amount and gates', () => {
  it('available = min(position, VUB); the DV code probe reads the token balance instead (B1)', () => {
    assert.equal(aaveAvailable(5_000, base), 1_000);
    assert.equal(aaveAvailable(400, base), 400);
    assert.equal(aaveDvCodeProbe(5_000, base), 1_050);   // a 50 donation lifts the probe above what withdraw pays
  });
  it('paused: nothing withdrawable; frozen: withdraw allowed, supply and borrow blocked; repay allowed', () => {
    assert.equal(aaveAvailable(5_000, { ...base, paused: true }), 0);
    const frozen = { ...base, frozen: true };
    assert.equal(aaveAvailable(5_000, frozen), 1_000);
    assert.deepEqual(aaveCanWithdraw(frozen, 10, 100), { ok: true });
    assert.deepEqual(aaveCanSupply(frozen, 10), { ok: false, reason: 'ReserveFrozen' });
    assert.deepEqual(aaveCanBorrow(frozen, 10), { ok: false, reason: 'ReserveFrozen' });
    assert.deepEqual(aaveCanRepay(frozen), { ok: true });
    assert.deepEqual(aaveCanRepay({ ...base, paused: true }), { ok: false, reason: 'ReservePaused' });
  });
  it('supply cap counts aToken supply + accruedToTreasury (10,000 + 10 + 41 > 10,050)', () => {
    const capped = { ...base, supplyCap: 10_050 };
    assert.deepEqual(aaveCanSupply(capped, 40), { ok: true });
    assert.deepEqual(aaveCanSupply(capped, 41), { ok: false, reason: 'SupplyCapExceeded' });
  });
  it('withdraw and borrow above VUB revert (uint128 underflow)', () => {
    assert.deepEqual(aaveCanWithdraw(base, 1_001, 5_000), { ok: false, reason: 'VirtualBalanceUnderflow' });
    assert.deepEqual(aaveCanBorrow(base, 1_001), { ok: false, reason: 'VirtualBalanceUnderflow' });
    assert.deepEqual(aaveCanBorrow({ ...base, borrowCap: 9_500 }, 501), { ok: false, reason: 'BorrowCapExceeded' });
  });
});

describe('flow rebuild in tx order', () => {
  const at = (block: number, txIndex: number, logIndex = 0) => ({ block, txIndex, logIndex });
  // Hand trace (VUB starts at 1,000):
  //   block 10: Supply 200 → 1,200; Withdraw 1,100 → 100; Repay with aTokens 50 → 100; FlashLoan mode 0, premium 2.5 → 102.5
  //   block 11: Supply 1,000 → 1,102.5; LiquidationCall debt +120 → 1,222.5; Repay 80 → 1,302.5; Borrow 300 → 1,002.5;
  //             FlashLoan mode 2 (no change: its Borrow event carries it) → 1,002.5; Borrow 400 → 602.5
  const flows: AaveFlow[] = [
    { ...at(11, 3), kind: 'Borrow', amount: 300 },
    { ...at(10, 2), kind: 'Repay', amount: 50, useATokens: true },
    { ...at(10, 0), kind: 'Supply', amount: 200 },
    { ...at(10, 1), kind: 'Withdraw', amount: 1_100 },
    { ...at(10, 3), kind: 'FlashLoan', amount: 5_000, premium: 2.5, interestRateMode: 0 },
    { ...at(11, 0), kind: 'Supply', amount: 1_000 },
    { ...at(11, 1), kind: 'LiquidationCall', debtToCover: 120, liquidatedCollateralAmount: 0, receiveAToken: false, isDebtReserve: true, isCollateralReserve: false },
    { ...at(11, 2), kind: 'Repay', amount: 80, useATokens: false },
    { ...at(11, 4, 0), kind: 'FlashLoan', amount: 400, premium: 0, interestRateMode: 2 },
    { ...at(11, 4, 1), kind: 'Borrow', amount: 400 },
  ];
  const r = rebuildAaveReserve(base, flows, { onViolation: 'throw' });
  it('orders by (block, txIndex, logIndex) and applies each VUB delta', () => {
    assert.deepEqual(r.trace.map((t) => t.vubAfter), [1_200, 100, 100, 102.5, 1_102.5, 1_222.5, 1_302.5, 1_002.5, 1_002.5, 602.5]);
    assert.equal(r.end.virtualUnderlyingBalance, 602.5);
    assert.equal(r.end.totalDebt, 9_000 - 50 - 120 - 80 + 300 + 400);
    assert.equal(r.end.underlyingBalance, 1_050 + 602.5 - 1_000);
  });
  it('buckets per block for the fill rule (block 10: start 1,000, in 202.5, out 1,100; block 11: in 1,200, borrows 700)', () => {
    assert.equal(r.blocks.length, 2);
    assert.deepEqual(
      { s: r.blocks[0].startLiquidity, i: r.blocks[0].inflows, w: r.blocks[0].withdraws, b: r.blocks[0].borrows, e: r.blocks[0].endLiquidity },
      { s: 1_000, i: 202.5, w: 1_100, b: 0, e: 102.5 },
    );
    assert.deepEqual(
      { s: r.blocks[1].startLiquidity, i: r.blocks[1].inflows, w: r.blocks[1].withdraws, b: r.blocks[1].borrows, e: r.blocks[1].endLiquidity },
      { s: 102.5, i: 1_200, w: 0, b: 700, e: 602.5 },
    );
    assert.equal(aaveWithdrawsAboveAvailable(r.trace).length, 0);
  });
  it('the rebuilt blocks feed the fill rule directly', () => {
    const [front] = fillRequests('front', r.blocks, [{ block: 10, usd: 2_000 }]);
    assert.equal(front.filled, 1_000);
  });
  it('a withdraw above the pre-tx VUB means missing logs: throw, or record without clamping', () => {
    const bad: AaveFlow[] = [{ ...at(1, 0), kind: 'Withdraw', amount: 1_500 }];
    assert.throws(() => rebuildAaveReserve(base, bad, { onViolation: 'throw' }), /logs incomplete/);
    const rec = rebuildAaveReserve(base, bad, { onViolation: 'record' });
    assert.equal(rec.trace[0].violation, true);
    assert.equal(rec.end.virtualUnderlyingBalance, -500);
    assert.equal(aaveWithdrawsAboveAvailable(rec.trace).length, 1);
  });
  it('liquidation on the collateral side withdraws underlying unless receiveAToken', () => {
    const e1 = aaveFlowEffect({ ...at(1, 0), kind: 'LiquidationCall', debtToCover: 10, liquidatedCollateralAmount: 11, receiveAToken: false, isDebtReserve: true, isCollateralReserve: true });
    assert.deepEqual([e1.inflow, e1.withdraw], [10, 11]);
    const e2 = aaveFlowEffect({ ...at(1, 0), kind: 'LiquidationCall', debtToCover: 10, liquidatedCollateralAmount: 11, receiveAToken: true, isDebtReserve: false, isCollateralReserve: true });
    assert.deepEqual([e2.inflow, e2.withdraw], [0, 0]);
  });
});
