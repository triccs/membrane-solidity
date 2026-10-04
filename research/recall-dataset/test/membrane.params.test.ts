// Deploy parameters and config factory (values read from source; see the citations in src/membrane/params.ts).
import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
  makeConfig, immediateThreshold, isInstantMode, effectiveGap, effectiveDebtMinimum, banSecondsFor, stipendAtBasefee,
  WINDOW_PRESETS, LIQ_FEE_DEPLOY, LIQ_DEBT_MINIMUM_DEPLOY, STIPEND_REF_USD, CHUNK_GAS_MULT, FEE_RAMP_CAP, BORROW_LTV_GAP,
  LIQUIDATION_DELAY_S, BAN_S_MASTER, BAN_S_CARRY, W_OWNER_DELAYED, W_AUTONOMOUS,
} from '../src/membrane/params.ts';

test('master deploy values', () => {
  assert.equal(LIQ_FEE_DEPLOY, 0.01);              // DeployFullSystem.s.sol:198
  assert.equal(LIQ_DEBT_MINIMUM_DEPLOY, 2000);     // DeployFullSystem.s.sol:486
  assert.equal(STIPEND_REF_USD, 20);               // LiquidationEngine.sol:447
  assert.equal(CHUNK_GAS_MULT, 50);                // LiquidationEngine.sol:454
  assert.equal(FEE_RAMP_CAP, 0.2);                 // LiquidationEngine.sol:440
  assert.equal(BORROW_LTV_GAP, 0.03);              // Constants.sol:39
  assert.equal(LIQUIDATION_DELAY_S, 28_800);       // DeployFullSystem.s.sol:199
  assert.equal(BAN_S_MASTER, 86_400);              // Cdp.sol:249
  assert.equal(BAN_S_CARRY, 43_200);               // carry Cdp.sol:285
  assert.equal(stipendAtBasefee(5), 20);
  assert.equal(stipendAtBasefee(0), 0);
  assert.equal(stipendAtBasefee(50), 200);
});

test('makeConfig: code defaults, required fields, ban by return leg', () => {
  const m = makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 12, kExpS: 12 });
  assert.equal(m.w, 0);
  assert.equal(m.gap, 0.03);
  assert.equal(m.liqFee, 0.01);
  assert.equal(m.liqDebtMinimum, 2000);
  assert.equal(m.stipendUsd, 20);
  assert.equal(m.delayS, 28_800);
  assert.equal(m.rampCap, 0.2);
  assert.equal(m.policy, 'baseline');
  assert.equal(m.banS, 86_400);
  const c = makeConfig({ windowClass: 'delayed_w95', M: 0.4, returnLeg: 'carry', tm: 'TM-launch-1', kFirstS: 60, kExpS: 3600 });
  assert.equal(c.banS, 43_200);
  assert.equal(c.w, W_AUTONOMOUS);
  assert.throws(() => makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 12 } as never), /kExpS/);
  assert.throws(() => makeConfig({ windowClass: 'no_delay', M: 0.96, w: 0.04, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 1, kExpS: 1 }), /w = 0/);
  assert.throws(() => makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: 'dex_nonusdc', tm: 'TM-unbound', kFirstS: 1, kExpS: 1 }));
});

test('window presets: T = M(1 + w); instant classes use T = M', () => {
  const d4 = makeConfig({ windowClass: 'delayed_w04', M: 0.9, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
  assert.equal(d4.w, W_OWNER_DELAYED);
  assert.ok(Math.abs(immediateThreshold(d4) - 0.936) < 1e-12);
  assert.equal(isInstantMode(d4), false);
  const d95 = makeConfig({ windowClass: 'delayed_w95', M: 0.6, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
  assert.ok(Math.abs(immediateThreshold(d95) - 1.17) < 1e-12);
  const opt = makeConfig({ windowClass: 'delayed_optin_instant', M: 0.9, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
  assert.equal(isInstantMode(opt), true);
  assert.equal(immediateThreshold(opt), 0.9);
  for (const p of Object.values(WINDOW_PRESETS)) assert.match(p.source, /\.sol:\d+/);
});

test('F2 gap and dMin', () => {
  const f2 = makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0, policy: 'restore_gap_scaled' });
  assert.ok(Math.abs(effectiveGap(f2) - 0.01) < 1e-15);
  const f2b = { ...f2, M: 0.8 };
  assert.equal(effectiveGap(f2b), 0.03);
  assert.equal(effectiveDebtMinimum(f2), 2000);                   // max(2000, 50·20)
  assert.equal(effectiveDebtMinimum({ ...f2, stipendUsd: 100 }), 5000);
  assert.equal(banSecondsFor('master'), 86_400);
});
