// sUSDe cooldown leg (StakedUSDeV2.sol @ bbp-public-assets f3e56d5f06; DeploymentVaultUSDe.sol:143-148 @ 32056e97) and the
// SaleModel factory over any DepthModel. Hand-derived values.
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { susdeCooldownLeg, susdeDvVenueLiquid, saleModelFromDepth, SUSDE_MAX_COOLDOWN_S } from '../src/venues/cooldown.ts';
import { tabulatedDepthModel } from '../src/venues/curve.ts';

const DAY = 86_400;

describe('sUSDe cooldown leg', () => {
  it('cooldown off: ERC-4626 withdraw pays at once', () => {
    assert.deepEqual(susdeCooldownLeg(1_000, 0, 100, 100), { availableAtTs: 100, deliverableByHorizon: 1_000, instant: true });
  });
  it('cooldown 1 day, call horizon 8h: 0 inside the horizon; full at t + cooldown', () => {
    const leg = susdeCooldownLeg(1_000, DAY, 0, 8 * 3_600);
    assert.equal(leg.deliverableByHorizon, 0);
    assert.equal(leg.availableAtTs, DAY);
    assert.equal(susdeCooldownLeg(1_000, DAY, 0, DAY).deliverableByHorizon, 1_000);
  });
  it('7-day cooldown (EV-1) returns 0 inside any event window of this set', () => {
    assert.equal(susdeCooldownLeg(1_000, 7 * DAY, 0, 6 * DAY).deliverableByHorizon, 0);
  });
  it('rejects a cooldown above MAX_COOLDOWN_DURATION (90 days)', () => {
    assert.equal(SUSDE_MAX_COOLDOWN_S, 90 * DAY);
    assert.throws(() => susdeCooldownLeg(1, 91 * DAY, 0, 0), /90 days/);
  });
  it('Membrane DV probe: 0 whenever the cooldown is on, else min(maxWithdraw, staked assets)', () => {
    assert.equal(susdeDvVenueLiquid(DAY, 500, 400), 0);
    assert.equal(susdeDvVenueLiquid(0, 500, 400), 400);
  });
});

describe('SaleModel from a DepthModel', () => {
  const curve = { 10: 1e6, 50: 5e6, 200: 1e7 };
  const model = tabulatedDepthModel('susde-dex', curve, { ref: 'nav', proxy: 'bound_worst', midPxUsd: null, navPxUsd: 1.2 });
  it('discount(block, usd) = the model slippage for that size (3e6 → 30 bps)', () => {
    const sm = saleModelFromDepth(() => model, { ref: 'nav', onUnfillable: { kind: 'throw' } });
    assert.ok(Math.abs(sm.discount(1, 3e6)! - 0.003) < 1e-15);
  });
  it('an unfillable sale throws, or takes the stated discount and is listed for reporting', () => {
    const strict = saleModelFromDepth(() => model, { ref: 'nav', onUnfillable: { kind: 'throw' } });
    assert.throws(() => strict.discount(7, 2e7), /cannot fill/);
    const priced = saleModelFromDepth(() => model, { ref: 'nav', onUnfillable: { kind: 'discount', discount: 0.2, label: 'test' } });
    assert.equal(priced.discount(7, 2e7), 0.2);
    assert.deepEqual(priced.unfillable(), [{ block: 7, usd: 2e7 }]);
  });
  it('refuses a model whose reference differs from the one the engine values X at', () => {
    const sm = saleModelFromDepth(() => model, { ref: 'mid', onUnfillable: { kind: 'throw' } });
    assert.throws(() => sm.discount(1, 1), /ref nav/);
  });
});
