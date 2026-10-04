// CuratorVault + Transmuter return-leg tests (spec §4.2, §6.1, §3.3; B7, B15, B16). Values derived by hand.
import { test } from 'node:test';
import assert from 'node:assert/strict';

import type { Tick } from '../src/common/contracts.ts';
import {
  CuratorVault, DV_OVER_ASK, buildSyntheticCuratorVault, syntheticVaultId, SYNTHETIC_CARRY_FEE_LIABILITIES_USD,
} from '../src/membrane/curatorVault.ts';
import type { ExternalLiquidityFn, QueueEntryInit } from '../src/membrane/curatorVault.ts';
import { makeTransmuter, publicFeeRate } from '../src/membrane/transmuter.ts';
import { makeConfig } from '../src/membrane/params.ts';
import { initEngineState, liquidateCall } from '../src/membrane/engine.ts';
import { constantSale } from '../src/membrane/mocks.ts';

const close = (a: number, b: number, tol: number, msg?: string): void => {
  assert.ok(Math.abs(a - b) <= tol, `${msg ?? ''} expected ${b} ± ${tol}, got ${a}`);
};
const unlimited: ExternalLiquidityFn = (_b, r) => r;
const frozen: ExternalLiquidityFn = () => 0;

function vault(leg: 'master' | 'carry', opts: {
  owners?: { owner: string; principalUsd: number }[]; dvIdle?: number; dvCdt?: number; pos?: number; ext?: ExternalLiquidityFn;
  cvIdle?: number; cvCdt?: number; tm?: ReturnType<typeof makeTransmuter>; policy?: 'baseline' | 'probe_fixed';
  probeLiq?: QueueEntryInit['probeLiquidity']; extraEntry?: boolean; gas?: 'all_entries' | 'buffer_only_multi';
} = {}): CuratorVault {
  const owners = opts.owners ?? [{ owner: 'a', principalUsd: 10_000 }];
  const sigma = owners.reduce((s, o) => s + o.principalUsd, 0);
  const queue: QueueEntryInit[] = [{
    id: 'dv', kind: 'dv', usdcIdle: opts.dvIdle ?? 250, cdtBuffer: opts.dvCdt ?? 250,
    externalPositionUsd: opts.pos ?? 9500, externalLiquidity: opts.ext ?? unlimited, probeLiquidity: opts.probeLiq,
    overAsk: DV_OVER_ASK,
  }];
  if (opts.extraEntry) {
    queue.push({ id: 'dv2', kind: 'dv', usdcIdle: 0, cdtBuffer: 0, externalPositionUsd: 0, externalLiquidity: unlimited, overAsk: DV_OVER_ASK });
  }
  return new CuratorVault({
    id: 'cv', returnLeg: leg, policy: opts.policy ?? 'baseline', transmuter: opts.tm ?? makeTransmuter('TM-unbound', sigma),
    owners, cvUsdcIdle: opts.cvIdle ?? 0, cvCdtBuffer: opts.cvCdt ?? 0, queue, probeGasBound: opts.gas ?? 'all_entries',
    carryFeeLiabilitiesUsd: leg === 'carry' ? SYNTHETIC_CARRY_FEE_LIABILITIES_USD : undefined,
  });
}

test('probe: min(principal, buffer + min(0.95·min(Ĝ, room), TM CDT − escrow)) — the 5% haircut on both legs (B15)', () => {
  for (const leg of ['master', 'carry'] as const) {
    const v = vault(leg);
    // Ĝ = 0 idle + DV maxWithdraw (250 idle + 250 CDT + 9500 venue) = 10,000 → 0.95·10,000 = 9,500
    assert.equal(v.probe(1, 'a'), 9500, leg);
    assert.equal(v.probe(1, 'nobody'), 0);
  }
});

test('return leg: master charges the 1% usage fee at u = 0, carry charges nothing', () => {
  const m = vault('master');
  const pm = m.pull(1, 'a', 9500);
  // gathered 9,500 USDC (DV idle 250 + venue 9,250); fee 1% = 95; delivered 9,405
  close(pm.converted, 9500, 1e-9);
  close(pm.transmuterFee, 95, 1e-9);
  close(pm.delivered, 9405, 1e-9);
  assert.equal(pm.strandedCdt, 0);
  const c = vault('carry');
  const pc = c.pull(1, 'a', 9500);
  assert.equal(pc.transmuterFee, 0);
  close(pc.delivered, 9500, 1e-9);
});

test('share burn on the pre-fee value; depositPrincipal debited pro rata to shares burned', () => {
  const v = vault('master', { owners: [{ owner: 'a', principalUsd: 6000 }, { owner: 'b', principalUsd: 4000 }] });
  v.pull(1, 'a', 2000);
  // valueSpent 2,000 (pre-fee) → burn 2,000·10,000/10,000 = 2,000 shares; principal 6,000 − 6,000·2,000/6,000
  const a = v.owner('a');
  close(a.shares, 4000, 1e-9);
  close(a.principalUsd, 4000, 1e-9);
  close(v.totalSupply(), 8000, 1e-9);
  close(v.totalAssets(), 8000, 1e-9);
  // b's claim is untouched by a's fee: 4,000·8,000/8,000
  close(v.owner('b').claimUsd, 4000, 1e-9);
});

test('TM-launch-10 (master): u updates after each conversion; fee = 1% + 4%·u²', () => {
  const tm = makeTransmuter('TM-launch-10', 10_000);
  assert.equal(tm.lpDeposited, 100_000);
  assert.equal(tm.cdtInventory, 100_000);
  const v = vault('master', { tm });
  v.pull(1, 'a', 9500);
  // swapped-in += 9,500 − 95 = 9,405 → u = 0.09405
  close(tm.lpSwappedIn, 9405, 1e-9);
  close(publicFeeRate(tm), 0.01 + 0.04 * 0.09405 ** 2, 1e-12);
  close(tm.cdtInventory, 100_000 - 9405, 1e-9);
});

test('TM-launch-1 (carry): inventory binds, no LP floor or accumulator', () => {
  const tm = makeTransmuter('TM-launch-1', 10_000);
  const v = vault('carry', { tm });
  const p = v.pull(1, 'a', 9500);
  close(p.delivered, 9500, 1e-9);
  assert.equal(tm.lpSwappedIn, 0, 'recall does not consume the public LP budget on carry');
  close(tm.cdtInventory, 500, 1e-9);
});

test('B15: carry probe reads the public LP room — 0 room reads buffer-only — unless probe_fixed', () => {
  const tm = makeTransmuter('TM-launch-1', 10_000);
  tm.lpSwappedIn = tm.lpDeposited; // the public path used up the lifetime budget
  const v = vault('carry', { tm, cvCdt: 0 });
  assert.equal(v.probe(1, 'a'), 0);
  const tm2 = makeTransmuter('TM-launch-1', 10_000);
  tm2.lpSwappedIn = tm2.lpDeposited;
  const f = vault('carry', { tm: tm2, policy: 'probe_fixed' });
  // fixed probe: no haircut, no public room, DV CDT buffer excluded: 250 idle + 9,500 venue = 9,750
  close(f.probe(1, 'a'), 9750, 1e-9);
});

test('probe_fixed (master): haircut = live fee, DV CDT buffer excluded (B7 in the probe)', () => {
  const v = vault('master', { policy: 'probe_fixed' });
  close(v.probe(1, 'a'), 0.99 * 9750, 1e-9);
});

test('gas bound buffer_only_multi: with more than one queue entry the probe is the CDT buffer alone', () => {
  const v = vault('master', { extraEntry: true, gas: 'buffer_only_multi', cvCdt: 0 });
  assert.equal(v.probe(1, 'a'), 0);
});

test('B7: DV CDT paid to a USDC vault is stranded; it lowers totalAssets and a second claimant gets nothing', () => {
  const owners = [{ owner: 'a', principalUsd: 1000 }, { owner: 'b', principalUsd: 1000 }];
  const v = vault('master', { owners, dvIdle: 50, dvCdt: 50, pos: 1900, ext: frozen });
  assert.equal(v.probe(5, 'a'), 95); // Ĝ = 50 + 50 + 0 → 0.95·100
  const pa = v.pull(5, 'a', 60);
  // DV pays 50 USDC idle, then 10 of CDT that the vault does not credit
  close(pa.strandedCdt, 10, 1e-9);
  close(pa.converted, 50, 1e-9);
  close(pa.delivered, 49.5, 1e-9);
  close(v.totalAssets(), 2000 - 50 - 10, 1e-9);
  v.commit();
  // b's probe still counts the remaining 40 of DV CDT: 0.95·40 = 38 …
  close(v.probe(5, 'b'), 38, 1e-9);
  const pb = v.pull(5, 'b', 38);
  // … but all of it is paid in CDT → stranded, delivered 0 (a zero-delta ban at the engine)
  assert.equal(pb.delivered, 0);
  close(pb.strandedCdt, 38, 1e-9);
  close(v.strandedTotalUsd(), 48, 1e-9);
  // Control: same vault with the DV buffer all in USDC
  const c = vault('master', { owners, dvIdle: 100, dvCdt: 0, pos: 1900, ext: frozen });
  c.pull(5, 'a', 60); c.commit();
  const cb = c.pull(5, 'b', c.probe(5, 'b'));
  close(cb.delivered, 38 * 0.99, 1e-9);
  // b's claim fell by its share of the stranded loss: shares 1000·TA/supply = 1000·(1940 − 38)/1950
  close(v.owner('b').claimUsd, (1000 * (1940 - 38)) / 1950, 1e-9);
});

test('B7 at the engine: a DV liquid only in CDT causes a zero-delta ban', () => {
  const v = vault('master', { owners: [{ owner: 'a', principalUsd: 1000 }], dvIdle: 0, dvCdt: 50, pos: 950, ext: frozen });
  const cfg = makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
  const st = initEngineState({ owner: 'a', collateralUnits: 100_000, debtUsd: 97_000, deployedUsd: 1000 }, ['cv']);
  const tk: Tick = { block: 9, ts: 900, collateralPx: 1, marketPx: 1 };
  const o = liquidateCall(st, tk, cfg, [v], constantSale(0));
  assert.equal(o.venues[0].ban, 'zero_delta');
  assert.equal(st.bans.get('cv'), 900 + 86_400);
  close(o.strandedCdt, 47.5, 1e-9); // probe 0.95·50 → ask 47.5, all paid as CDT
});

test('B1: a code probe above real liquidity over-asks; the fixed-amount withdraw reverts → 0 and the DV pays CDT', () => {
  // Real venue liquidity 100; the code probe (balanceOf(aToken)) reports 1,000. The DV caps at its view (1,000),
  // the withdraw of 1,000 > 100 reverts in try/catch (DeploymentVaultAaveV3.sol:43-50) → 0.
  const aave: ExternalLiquidityFn = (_b, r) => Math.min(r, 100);
  const v = vault('master', { dvIdle: 0, dvCdt: 250, pos: 9750, ext: aave, probeLiq: () => 1000 });
  const ask = v.probe(1, 'a'); // 0.95·(0 + 250 + 1000) = 1187.5
  close(ask, 1187.5, 1e-9);
  const p = v.pull(1, 'a', ask);
  assert.equal(p.delivered, 0);
  close(p.strandedCdt, 250, 1e-9);
  // probe_fixed reads the execution function: 0.99·100 = 99 (DV CDT excluded)
  const f = vault('master', { dvIdle: 0, dvCdt: 250, pos: 9750, ext: aave, probeLiq: () => 1000, policy: 'probe_fixed' });
  close(f.probe(1, 'a'), 99, 1e-9);
  close(f.pull(1, 'a', 99).delivered, 99 * 0.99, 1e-9);
});

test('first-come within a block: the cumulative venue seam shrinks for the next claimant; it resets next block', () => {
  const capped: ExternalLiquidityFn = (_b, r) => Math.min(r, 1000);
  const owners = [{ owner: 'a', principalUsd: 5000 }, { owner: 'b', principalUsd: 5000 }];
  const v = vault('carry', { owners, dvIdle: 0, dvCdt: 0, pos: 10_000, ext: capped });
  close(v.probe(7, 'a'), 950, 1e-9);
  close(v.pull(7, 'a', 950).delivered, 950, 1e-9);
  v.commit();
  close(v.probe(7, 'b'), 0.95 * 50, 1e-9, 'only 50 of the block’s 1,000 left');
  close(v.probe(8, 'b'), 950, 1e-9, 'next block');
});

test('conversion failure: master catches it (buffer only), carry reverts the whole recall (B16)', () => {
  const tmM = makeTransmuter('TM-unbound', 10_000);
  tmM.refuseAt = () => true;
  const m = vault('master', { tm: tmM, cvCdt: 100 });
  const pm = m.pull(1, 'a', 5000);
  assert.equal(pm.reverted, false);
  close(pm.delivered, 100, 1e-9, 'buffer only');
  assert.equal(pm.converted, 0);
  // the drained USDC stays in the vault's idle
  close(m.state.cvIdle, 4900, 1e-9);
  const tmC = makeTransmuter('TM-unbound', 10_000);
  tmC.refuseAt = () => true;
  const c = vault('carry', { tm: tmC, cvCdt: 100 });
  const before = JSON.stringify({ e: c.entry('dv'), o: c.owner('a') });
  const pc = c.pull(1, 'a', 5000);
  assert.equal(pc.reverted, true);
  assert.equal(pc.delivered, 0);
  assert.equal(JSON.stringify({ e: c.entry('dv'), o: c.owner('a') }), before, 'state untouched');
});

test('rollback restores owners, queue and Transmuter counters; commit keeps them', () => {
  const tm = makeTransmuter('TM-launch-10', 10_000);
  const v = vault('master', { tm });
  const snap = JSON.stringify({ a: v.owner('a'), e: v.entry('dv'), tm: { s: tm.lpSwappedIn, i: tm.cdtInventory } });
  v.pull(1, 'a', 3000);
  v.pull(1, 'a', 2000);
  assert.equal(v.pendingPulls(), 2);
  v.rollback();
  assert.equal(JSON.stringify({ a: v.owner('a'), e: v.entry('dv'), tm: { s: tm.lpSwappedIn, i: tm.cdtInventory } }), snap);
  v.pull(1, 'a', 3000);
  v.commit();
  v.rollback();
  close(v.owner('a').principalUsd, 7000, 1e-9);
});

test('synthetic vault (§6.1): Σ = P + (N − 1)·P_med; DV 2.5% USDC idle, 2.5% CDT, 95% external; b5 holds 5% idle', () => {
  const depositors = [{ owner: 's', principalUsd: 1000 }, ...Array.from({ length: 9 }, (_, i) => ({ owner: `c${i}`, principalUsd: 500 }))];
  const v0 = buildSyntheticCuratorVault({ clusterId: 'k1', venueId: 'aave-usdc', variant: 'b0', depositors, returnLeg: 'master',
    policy: 'baseline', tm: 'TM-launch-1', externalLiquidity: unlimited, entryKind: 'dv' });
  assert.equal(v0.id, syntheticVaultId('k1', 'aave-usdc', 'b0'));
  assert.equal(v0.id, 'cv-syn-k1-aave-usdc-b0');
  const e = v0.entry('dv-aave-usdc');
  close(e.usdcIdle, 0.025 * 5500, 1e-9);
  close(e.cdtBuffer, 0.025 * 5500, 1e-9);
  close(e.positionUsd, 0.95 * 5500, 1e-9);
  close(v0.totalAssets(), 5500, 1e-9);
  assert.equal(v0.transmuter.lpDeposited, 5500);
  const v5 = buildSyntheticCuratorVault({ clusterId: 'k1', venueId: 'aave-usdc', variant: 'b5', depositors, returnLeg: 'carry',
    policy: 'baseline', tm: 'TM-unbound', externalLiquidity: unlimited, entryKind: 'dv' });
  close(v5.state.cvIdle, 275, 1e-9);
  close(v5.entry('dv-aave-usdc').positionUsd, 0.95 * 5225, 1e-9);
});

test('onExternalCommit fires only for committed external withdrawals (not probes, dry runs or rollbacks)', () => {
  const seen: [number, number][] = [];
  const v = new CuratorVault({
    id: 'cv', returnLeg: 'carry', policy: 'baseline', transmuter: makeTransmuter('TM-unbound', 1000),
    owners: [{ owner: 'a', principalUsd: 1000 }], cvUsdcIdle: 0, cvCdtBuffer: 0, probeGasBound: 'all_entries',
    carryFeeLiabilitiesUsd: 0,
    queue: [{ id: 'dv', kind: 'dv', usdcIdle: 0, cdtBuffer: 0, externalPositionUsd: 1000, externalLiquidity: unlimited,
      overAsk: DV_OVER_ASK, onExternalCommit: (b, usd) => { seen.push([b, usd]); } }],
  });
  v.probe(3, 'a');
  v.pull(3, 'a', 400);
  v.rollback();
  assert.deepEqual(seen, []);
  v.pull(4, 'a', 300);
  v.commit();
  assert.deepEqual(seen, [[4, 300]]);
});

test('audit 0.2.0 R1: a sub-unit USDC residue is not a delivery — the engine bans, as the contract would', () => {
  // The vault's idle USDC holds a float residue (3.6e-12, the 10x-last case after the clones drained it) and the DV is
  // liquid only in CDT. On chain the residue is 0 USDC units: nothing converts, delta = 0, the vault is banned (§3.4).
  const v = vault('master', { owners: [{ owner: 'a', principalUsd: 1000 }], dvIdle: 0, dvCdt: 50, pos: 950, ext: frozen, cvIdle: 3.6e-12 });
  const p = v.pull(9, 'a', 47.5);
  assert.equal(p.delivered, 0);
  assert.equal(p.transmuterFee, 0);
  v.rollback();
  const cfg = makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
  const st = initEngineState({ owner: 'a', collateralUnits: 100_000, debtUsd: 97_000, deployedUsd: 1000 }, ['cv']);
  const o = liquidateCall(st, { block: 9, ts: 900, collateralPx: 1, marketPx: 1 }, cfg, [v], constantSale(0));
  assert.equal(o.venues[0].ban, 'zero_delta');
  assert.equal(o.recallPulled, 0);
  assert.equal(st.bans.get('cv'), 900 + 86_400);
});

test('audit 0.2.0 R1: a float-noise remainder strands no DV CDT (USDC moves in whole units)', () => {
  // The DV pays the whole ask from USDC idle up to 1e-13 of noise: the CDT-buffer fallback must not strand that noise.
  const v = vault('master', { owners: [{ owner: 'a', principalUsd: 1000 }], dvIdle: 500 - 1e-13, dvCdt: 50, pos: 450, ext: frozen });
  const p = v.pull(9, 'a', 500);
  assert.equal(p.strandedCdt, 0);
  close(p.converted, 500, 1e-9);
});
