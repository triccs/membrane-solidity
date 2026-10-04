// Carry AUM coverage (spec §4.4, OQ-5): ordinary bond and lender bridge per carry line. Hand-derived values.
import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
  CARRY_BRIDGE_RATE_UNBOOTSTRAPPED, CARRY_ORDINARY_BOND_FRACTION, carryBondRequiredUsd, carryBridgeRequiredUsd,
  carryCoverageRequired,
} from '../src/membrane/carryCoverage.ts';
import { syntheticTrackedAumUsd } from '../src/membrane/curatorVault.ts';

const close = (a: number, b: number, tol: number): void => assert.ok(Math.abs(a - b) <= tol, `expected ${b} ± ${tol}, got ${a}`);

test('code constants (carry @ 236cdf97): MAX_PHI_WAD 5e14 = 0.05%; genesis avoidance rate 1e16 = 1%', () => {
  assert.equal(CARRY_ORDINARY_BOND_FRACTION, 5e14 / 1e18);
  assert.equal(CARRY_BRIDGE_RATE_UNBOOTSTRAPPED, 1e16 / 1e18);
});

test('§4.4 at the 100,000 cap: bond = 50 (the spec\'s "≥ 50"), bridge = 100,000 × 1% × 14/365 = 38.36', () => {
  assert.equal(carryBondRequiredUsd(100_000), 50);
  close(carryBridgeRequiredUsd(100_000, 0.01), 38.356164, 1e-6);
  const c = carryCoverageRequired(100_000);
  assert.equal(c.bondRequiredUsd, 50);
  close(c.bridgeRequiredUsd, (100_000 * 0.01 * 14) / 365, 1e-12);
  assert.equal(c.bridgeExposureUsd, 100_000, 'exposure = tracked AUM (upper bound, named assumption)');
  assert.ok(c.labels.includes('carry_bridge_exposure:tracked_aum_upper_bound'));
  // a live rate (e.g. 5%) scales the bridge linearly; zero AUM needs nothing
  close(carryCoverageRequired(100_000, 0.05).bridgeRequiredUsd, 191.780822, 1e-6);
  assert.equal(carryCoverageRequired(0).bondRequiredUsd, 0);
  assert.throws(() => carryBondRequiredUsd(-1));
});

test('tracked AUM of the synthetic vault = Σ less its idle buffer: b0 → Σ, b5 → 0.95·Σ', () => {
  const deps = [{ principalUsd: 1_000_000 }, ...Array.from({ length: 9 }, () => ({ principalUsd: 200_000 }))];
  assert.equal(syntheticTrackedAumUsd(deps, 'b0'), 2_800_000);
  close(syntheticTrackedAumUsd(deps, 'b5'), 2_660_000, 1e-6);
  // a 10x E4-size line: bond 0.05% × 2.8M = 1,400; bridge 2.8M × 1% × 14/365 = 1,073.97
  const c = carryCoverageRequired(syntheticTrackedAumUsd(deps, 'b0'));
  close(c.bondRequiredUsd, 1400, 1e-9);
  close(c.bridgeRequiredUsd, 1073.972603, 1e-6);
});
