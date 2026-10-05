// Engine tests. Every expected value is derived by hand (shown) or taken from the Solidity tests named.
import { test } from 'node:test';
import assert from 'node:assert/strict';

import type { MembraneConfig, Tick } from '../src/common/contracts.ts';
import { makeConfig, LIQ_DEBT_MINIMUM_LIBRARY } from '../src/membrane/params.ts';
import { initEngineState, liquidateCall, repayQuantities, rLiq, recallToBTarget, recallToCureSize, RECALL_TO_B_SIZING } from '../src/membrane/engine.ts';
import { FixedVenue, constantSale } from '../src/membrane/mocks.ts';
import { CuratorVault } from '../src/membrane/curatorVault.ts';
import { makeTransmuter } from '../src/membrane/transmuter.ts';

const close = (a: number, b: number, tol: number, msg?: string): void => {
  assert.ok(Math.abs(a - b) <= tol, `${msg ?? ''} expected ${b} ± ${tol}, got ${a}`);
};
const tick = (ts: number, px = 1, block = ts): Tick => ({ block, ts, collateralPx: px, marketPx: px });

function noDelay96(over: Partial<MembraneConfig> = {}): MembraneConfig {
  return makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 60, kExpS: 3600, ...over });
}

// ---------------------------------------------------------------------------------------------------------
// §4.3 worked example: no-delay, M = 96%, B = 93%, C = $1,000,000, D = $962,000.
// ---------------------------------------------------------------------------------------------------------

test('§4.3 worked example: E = $1,000 → code-form X ≈ $442,318, consistent $442,857', () => {
  const cfg = noDelay96();
  const v = new FixedVenue({ id: 'cv', balance: 1000 });
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 1000 }, ['cv']);
  const o = liquidateCall(st, tick(100), cfg, [v], constantSale(0));
  // L′ = 961,000/1e6 = 0.961; code form = D_pre·(L′ − B)/(L′(1 − B)) − E = 962,000·0.031/(0.961·0.07) − 1,000
  const code = (962_000 * 0.031) / (0.961 * 0.07) - 1000;
  assert.equal(o.kind, 'sell');
  assert.equal(o.E, 1000);
  close(o.X, code, 1e-6);
  close(o.X, 442_318, 1);
  // consistent = (D − E − B·C)/(1 − B) = (961,000 − 930,000)/0.07
  close(o.Xconsistent, 31_000 / 0.07, 1e-6);
  close(o.Xconsistent, 442_857, 1);
  // The spec's bound: total haircut per repaid dollar ≤ (1 + E/X)/L_pre − 1 ≈ 4.2%; fees use ~1.1%, d = 0 passes.
  assert.ok(o.monotone.checked && o.monotone.passed);
});

test('§4.3 worked example: E ≥ $2,000 cures (X = 0), E = 0 → X = $457,143', () => {
  const cfg = noDelay96();
  for (const e of [2000, 32_000, 962_000]) {
    const v = new FixedVenue({ id: 'cv', balance: e });
    const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: e }, ['cv']);
    const o = liquidateCall(st, tick(100), cfg, [v], constantSale(0));
    assert.equal(o.kind, 'cure', `E=${e}`);
    assert.equal(o.X, 0);
    assert.equal(o.E, e);
    assert.equal(st.debtUsd, 962_000 - e);
  }
  const st0 = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 0 }, []);
  const o0 = liquidateCall(st0, tick(100), cfg, [], constantSale(0));
  // (D − B·C)/(1 − B) = 32,000/0.07
  close(o0.X, 32_000 / 0.07, 1e-6);
  close(o0.X, 457_143, 1);
  close(o0.Xconsistent, 457_143, 1);
});

test('§4.3: the recall pulls up to the whole debt even when it only needs R_cure', () => {
  const cfg = noDelay96();
  const v = new FixedVenue({ id: 'cv', balance: 5_000_000 });
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 962_000 }, ['cv']);
  const o = liquidateCall(st, tick(1), cfg, [v], constantSale(0));
  assert.deepEqual(v.asks, [962_000]);                    // LiquidationEngine.sol:1320,1452-1454
  assert.equal(o.kind, 'cure');
  assert.equal(o.E, 962_000);
  assert.equal(st.debtUsd, 0);
});

// ---------------------------------------------------------------------------------------------------------
// test/Stream4/VenueRecall_InstantLane.t.sol under that fixture's parameters: M = 90%, B = 87%, liqFee 5%,
// liqDebtMinimum = 100 (library default), basefee 0 ⇒ stipend 0, C = 1000 @ $1, D = 950.
// ---------------------------------------------------------------------------------------------------------

function stream4Cfg(windowClass: 'no_delay' | 'delayed_w04'): MembraneConfig {
  return makeConfig({ windowClass, M: 0.9, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0,
    liqFee: 0.05, liqDebtMinimum: LIQ_DEBT_MINIMUM_LIBRARY, stipendUsd: 0 });
}

test('InstantLane.t.sol:286-306 — whole debt 950 recalled, fees on the 615.4 target', () => {
  const v = new FixedVenue({ id: 'venue', balance: 950 });
  const st = initEngineState({ owner: 'p', collateralUnits: 1000, debtUsd: 950, deployedUsd: 950 }, ['venue']);
  const o = liquidateCall(st, tick(1), stream4Cfg('no_delay'), [v], constantSale(0));
  assert.equal(o.kind, 'cure');
  assert.equal(o.lane, 'recall_only');
  assert.equal(o.E, 950, 'whole debt recalled');
  // target = 950·(0.95 − 0.87)/(0.95·0.13) = 615.3846 (test :292-298); ramp = (0.95 − 0.90)/0.95 (:300)
  const target = (950 * 0.08) / (0.95 * 0.13);
  close(target, 615.3846, 1e-4);
  close(o.fees!.baseUsd, target, 1e-9);
  const ramp = 0.05 / 0.95;
  const callerFee = target * ramp;
  const protoFee = target * 0.05;
  close(o.fees!.keeperRampUsd, callerFee, 1e-9);
  assert.equal(o.fees!.stipendUsd, 0);
  close(o.fees!.protocolUsd, protoFee, 1e-9);
  close(st.collateralUnits, 1000 - callerFee - protoFee, 1e-9, 'remaining collateral');
  close(st.collateralUnits, 936.842, 1e-3);
  assert.equal(st.debtUsd, 0);
  assert.equal(st.timerStartTs, null, 'no timer armed');
});

test('InstantLane.t.sol:85-121,182-204 — recall 500 cures; fee on the recall (zero window and delayed alike)', () => {
  for (const wc of ['no_delay', 'delayed_w04'] as const) {
    const v = new FixedVenue({ id: 'venue', balance: 500 });
    const st = initEngineState({ owner: 'p', collateralUnits: 1000, debtUsd: 950, deployedUsd: 500 }, ['venue']);
    const o = liquidateCall(st, tick(1), stream4Cfg(wc), [v], constantSale(0));
    // _expectedFees (:65-72): caller = 500·(0.95 − 0.90)/0.95, proto = 500·5%
    assert.equal(o.kind, 'cure', wc);
    close(st.collateralUnits, 1000 - 500 * (0.05 / 0.95) - 25, 1e-9, wc);
    assert.equal(st.timerStartTs, null, `${wc}: no timer on a healthy position`);
  }
});

test('VenueRecall_Partial.t.sol:25-39 — ask 500, venue cap 200 → 200 applied, no ban', () => {
  // Fixture: debt 500, venue reports 1000, delivers ≤ 200 per call; M 70%, borrow LTV 70%, window 95%.
  const cfg = makeConfig({ windowClass: 'delayed_w95', M: 0.7, gap: 0, returnLeg: 'master', tm: 'TM-unbound',
    kFirstS: 0, kExpS: 0, liqFee: 0.05, liqDebtMinimum: LIQ_DEBT_MINIMUM_LIBRARY, stipendUsd: 0 });
  const v = new FixedVenue({ id: 'pv', balance: 1000, perCallCap: 200 });
  const st = initEngineState({ owner: 'p', collateralUnits: 1000, debtUsd: 750, deployedUsd: 1000 }, ['pv']);
  const st2 = { ...st, debtUsd: 500, collateralUnits: 700 }; // L = 0.714 > 0.7
  const o = liquidateCall(st2, tick(1), cfg, [v], constantSale(0));
  assert.deepEqual(v.asks, [500], 'engine asked min(retrievable 1000, debt 500)');
  assert.equal(o.venues[0].applied, 200, 'applied delta = actual transfer');
  assert.equal(o.venues[0].ban, null, 'partial payment is not failure');
  assert.equal(o.banned, false);
  assert.deepEqual(st2.deployedTo, ['pv']);
  assert.equal(o.E, 200);
});

// ---------------------------------------------------------------------------------------------------------
// Monotone check (Cdp.sol:2474-2500; spec §3.2, OQ-12)
// ---------------------------------------------------------------------------------------------------------

test('monotone lock-up: no-delay M = 96%, liqFee 1%, stipend 0, d = 0 — reverts above L = 1.96/2.01', () => {
  // E = 0: post ≤ pre ⇔ L(1 + ramp + liqFee) ≤ 1 with ramp = (L − M)/L ⇔ L ≤ (1 + M)/(2 + liqFee) = 0.975124
  const cfg = noDelay96({ stipendUsd: 0 });
  const bound = 1.96 / 2.01;
  close(bound, 0.975124, 1e-6);
  const run = (L: number) => {
    const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: L * 1_000_000, deployedUsd: 0 }, []);
    return { o: liquidateCall(st, tick(1), cfg, [], constantSale(0)), st };
  };
  const ok = run(0.975);
  assert.equal(ok.o.kind, 'sell');
  assert.ok(ok.o.landingLtv! < 0.975);
  const bad = run(0.9753);
  assert.equal(bad.o.kind, 'raised_ltv_revert');
  assert.equal(bad.o.reverted, true);
  assert.equal(bad.st.debtUsd, 0.9753 * 1_000_000, 'position untouched');
  assert.equal(bad.st.collateralUnits, 1_000_000);
  // L ≥ 100%: the seize-all close skips the check.
  const full = run(1.01);
  assert.equal(full.o.kind, 'full_close');
  assert.ok(full.o.badDebtUsd > 0);
  assert.equal(full.st.closed, true);
});

test('LiquidationRaisedLtv rolls back the recall and the bans written in the call', () => {
  const cfg = noDelay96({ stipendUsd: 0 });
  const silent = new FixedVenue({ id: 's', balance: 0, reported: 100, silent: true });
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 980_000, deployedUsd: 0 }, ['s']);
  const o = liquidateCall(st, tick(1), cfg, [silent], constantSale(0));
  assert.equal(o.kind, 'raised_ltv_revert');
  assert.equal(o.venues[0].ban, 'zero_delta');
  assert.equal(o.banned, false, 'ban rolled back with the call');
  assert.equal(st.bans.size, 0);
  assert.deepEqual(st.deployedTo, ['s'], 'pointer restored');
});

// ---------------------------------------------------------------------------------------------------------
// Landing LTV (spec §4.3, B13): M = 96%, L = 96.2%, deploy fees, discount 0.5% / 2%.
// ---------------------------------------------------------------------------------------------------------

test('landing LTV at M = 96%, L = 96.2%: discount 0.5% → ~94.4%, 2% → ~95.7%', () => {
  // X = 32,000/0.07 = 457,142.86; fees = (0.002/0.962 + 1%)·X + $20 = 5,541.84
  // d = 0.5%: D' = 962,000 − 0.995·X = 507,142.86; C' = 1e6 − X − fees = 537,315.30 → 0.94385
  // d = 2%:   D' = 962,000 − 0.98·X  = 514,000.00                                → 0.95660
  const X = 32_000 / 0.07;
  const fees = (0.002 / 0.962 + 0.01) * X + 20;
  const Cp = 1_000_000 - X - fees;
  const cfg = noDelay96();
  for (const [d, want] of [[0.005, (962_000 - 0.995 * X) / Cp], [0.02, (962_000 - 0.98 * X) / Cp]] as const) {
    const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 0 }, []);
    const o = liquidateCall(st, tick(1), cfg, [], constantSale(d));
    assert.equal(o.kind, 'sell');
    close(o.landingLtv!, want, 1e-9);
    close(o.liqDiscountUsd, X * d, 1e-6);
    close(o.fees!.keeperRampUsd + o.fees!.stipendUsd + o.fees!.protocolUsd, fees, 1e-6);
  }
  const lo = (962_000 - 0.995 * X) / Cp;
  const hi = (962_000 - 0.98 * X) / Cp;
  close(lo, 0.944, 0.0005);
  close(hi, 0.9566, 0.0005);
});

// ---------------------------------------------------------------------------------------------------------
// Delayed class: TimerActive under baseline vs commit_partial_recall_unpaid / _paid (spec §3.2, §4.1, §8.2, OQ-2)
// ---------------------------------------------------------------------------------------------------------

function delayed04(policy: MembraneConfig['policy']): MembraneConfig {
  return makeConfig({ windowClass: 'delayed_w04', M: 0.9, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0, policy });
}

test('delayed: a TimerActive call rolls back its recall under baseline and keeps it under commit_partial_recall_unpaid', () => {
  for (const policy of ['baseline', 'commit_partial_recall_unpaid'] as const) {
    const cfg = delayed04(policy); // T = 0.936
    const v = new FixedVenue({ id: 'cv', balance: 0 });
    const st = initEngineState({ owner: 'a', collateralUnits: 1000, debtUsd: 920, deployedUsd: 30 }, ['cv']);
    const arm = liquidateCall(st, tick(0), cfg, [v], constantSale(0));      // L 0.92 in (M, T]
    assert.equal(arm.kind, 'arm');
    assert.equal(st.timerStartTs, 0);
    v.balance = 30;
    // 1h later the price falls to 0.97: L = 920/970 = 0.9485 > T; recall 30 → L′ = 890/970 = 0.9175 ∈ (M, T]
    const o = liquidateCall(st, tick(3600, 0.97), cfg, [v], constantSale(0));
    assert.equal(o.lane, 'TimerActive');
    assert.equal(o.kind, policy === 'baseline' ? 'timer_active' : 'partial_recall');
    assert.equal(o.recallPulled, 30);
    if (policy === 'baseline') {
      assert.equal(o.reverted, true);
      assert.equal(o.revertReason, 'TimerActive');
      assert.equal(o.rolledBack, 30);
      assert.equal(o.E, 0);
      assert.equal(v.balance, 30, 'venue funds restored');
      assert.equal(st.debtUsd, 920);
    } else {
      assert.equal(o.reverted, false);
      assert.equal(o.E, 30);
      assert.equal(o.rolledBack, 0);
      assert.equal(v.balance, 0);
      assert.equal(st.debtUsd, 890);
      assert.equal(st.collateralUnits, 1000, 'keeper unpaid, nothing seized');
      assert.equal(o.fees, null);
      assert.ok(o.labels.includes('counterfactual:commit_partial_recall_unpaid'));
    }
    assert.equal(st.timerStartTs, 0, 'timer unchanged');
  }
});

test('commit_partial_recall_paid: the kept recall pays E·(ramp + liqFee) from collateral, ramp at the raw pre-recall L, no stipend', () => {
  const cfg = delayed04('commit_partial_recall_paid'); // M 0.9, T 0.936, liqFee 1%, stipend $20 (not charged here)
  const v = new FixedVenue({ id: 'cv', balance: 0 });
  const st = initEngineState({ owner: 'a', collateralUnits: 1000, debtUsd: 920, deployedUsd: 30 }, ['cv']);
  assert.equal(liquidateCall(st, tick(0), cfg, [v], constantSale(0)).kind, 'arm');
  v.balance = 30;
  const o = liquidateCall(st, tick(3600, 0.97), cfg, [v], constantSale(0));
  // L = 920/970; ramp = (L − M)/L = 1 − 0.9·970/920 = 47/920 = 5.1087% (< 20% cap); base = E = 30.
  // keeper = 30·47/920 = 1.532609; protocol = 30·1% = 0.30; stipend 0; total 1.832609 USD = 1.889288 units at 0.97.
  assert.equal(o.kind, 'partial_recall');
  assert.equal(o.reverted, false);
  assert.equal(o.E, 30);
  close(o.fees!.rampRate, 47 / 920, 1e-12);
  close(o.fees!.keeperRampUsd, (30 * 47) / 920, 1e-9);
  close(o.fees!.protocolUsd, 0.3, 1e-12);
  assert.equal(o.fees!.stipendUsd, 0);
  close(o.fees!.baseUsd, 30, 1e-12);
  close(st.collateralUnits, 1000 - (30 * (47 / 920 + 0.01)) / 0.97, 1e-9);
  assert.equal(st.debtUsd, 890);
  assert.equal(st.timerStartTs, 0, 'timer unchanged');
  // The call only lowers LTV: 920/970 = 0.94845 → 890/(998.1107·0.97) = 0.91927.
  close(o.landingLtv!, 890 / (st.collateralUnits * 0.97), 1e-12);
  assert.ok(o.landingLtv! < 920 / 970 && o.monotone.passed && !o.monotone.checked);
  // With nothing to recall the call reverts TimerActive as in code (no fee on an empty call).
  const empty = liquidateCall(st, tick(7200, 0.97), cfg, [v], constantSale(0));
  assert.equal(empty.kind, 'timer_active');
  assert.equal(empty.reverted, true);
  assert.equal(empty.fees, null);
});

test('delayed: break (L′ > T) sells with the ramp from T; expiry sells with stipend only; 2×delay amnesty re-arms', () => {
  const cfg = delayed04('baseline');
  const T = 0.9 * 1.04;
  // Break: armed at 0, L′ = 0.95 > T at 1h.
  const st = initEngineState({ owner: 'a', collateralUnits: 100_000, debtUsd: 92_000, deployedUsd: 0 }, []);
  assert.equal(liquidateCall(st, tick(0), cfg, [], constantSale(0)).kind, 'arm');
  const brk = liquidateCall(st, tick(3600, 92_000 / 95_000), cfg, [], constantSale(0));
  assert.equal(brk.lane, 'BrokeWindow');
  assert.equal(brk.kind, 'sell');
  close(brk.fees!.rampRate, (0.95 - T) / 0.95, 1e-9);
  assert.equal(st.timerStartTs, null);
  // Expiry: armed at 0, still in band at 8h + 1s → DelayExpired, ramp 0 (L′ < T), stipend $20 only.
  const st2 = initEngineState({ owner: 'b', collateralUnits: 100_000, debtUsd: 92_000, deployedUsd: 0 }, []);
  liquidateCall(st2, tick(0), cfg, [], constantSale(0));
  const exp = liquidateCall(st2, tick(28_801), cfg, [], constantSale(0));
  assert.equal(exp.lane, 'DelayExpired');
  assert.equal(exp.fees!.rampRate, 0);
  close(exp.fees!.stipendUsd, 20, 1e-9);
  // Amnesty: a call at ≥ t_arm + 16h clears the stale timer and re-arms (in band).
  const st3 = initEngineState({ owner: 'c', collateralUnits: 100_000, debtUsd: 92_000, deployedUsd: 0 }, []);
  liquidateCall(st3, tick(0), cfg, [], constantSale(0));
  const re = liquidateCall(st3, tick(57_600), cfg, [], constantSale(0));
  assert.equal(re.kind, 'arm');
  assert.equal(re.timer.amnesty, true);
  assert.equal(st3.timerStartTs, 57_600);
});

test('delayed w95: T = 1.95·M; above M > 51.3% an insolvent position below T only arms the timer (B12)', () => {
  // M = 0.4: T = 0.78, so L = 1.05 is past T → Immediate (full close at L ≥ 1).
  const cfg = makeConfig({ windowClass: 'delayed_w95', M: 0.4, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
  const st = initEngineState({ owner: 'a', collateralUnits: 1000, debtUsd: 1050, deployedUsd: 0 }, []);
  assert.equal(liquidateCall(st, tick(0), cfg, [], constantSale(0)).lane, 'Immediate');
  // M = 0.6: T = 1.17 > 1.05 → the insolvent position only arms the 8h timer.
  const cfg2 = makeConfig({ windowClass: 'delayed_w95', M: 0.6, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
  const st2 = initEngineState({ owner: 'b', collateralUnits: 1000, debtUsd: 1050, deployedUsd: 0 }, []);
  assert.equal(liquidateCall(st2, tick(0), cfg2, [], constantSale(0)).kind, 'arm');
});

// ---------------------------------------------------------------------------------------------------------
// Bans (spec §3.4)
// ---------------------------------------------------------------------------------------------------------

test('bans: zero retrievable skips without a ban; zero delta bans 24h + pointer removed on every line (carry too); carry_ban_12h: 12h, pointer kept', () => {
  const lines = [
    { leg: 'master', policy: 'baseline', banS: 86_400, kept: false },
    { leg: 'carry', policy: 'baseline', banS: 86_400, kept: false },        // spec §3.3: a carry line runs master's ban
    { leg: 'carry', policy: 'carry_ban_12h', banS: 43_200, kept: true },    // spec §3.4: the Carry ban as a sensitivity
  ] as const;
  for (const { leg, policy, banS, kept } of lines) {
    const cfg = makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: leg, policy, tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
    const empty = new FixedVenue({ id: 'empty', balance: 0 });
    const silent = new FixedVenue({ id: 'silent', balance: 0, reported: 50, silent: true });
    const good = new FixedVenue({ id: 'good', balance: 10_000 });
    const st = initEngineState({ owner: 'a', collateralUnits: 100_000, debtUsd: 96_500, deployedUsd: 10_000 }, ['empty', 'silent', 'good']);
    const o = liquidateCall(st, tick(1000), cfg, [empty, silent, good], constantSale(0));
    assert.equal(o.venues[0].skip, 'zero_retrievable');
    assert.equal(o.venues[0].ban, null);
    assert.equal(o.venues[1].ban, 'zero_delta');
    assert.equal(o.venues[2].applied, 10_000);
    assert.equal(o.kind, 'cure');
    assert.equal(o.banned, true);
    assert.equal(st.bans.get('silent'), 1000 + banS);
    assert.equal(o.venues[1].pointerRemoved, !kept);
    assert.deepEqual(st.deployedTo, kept ? ['empty', 'silent', 'good'] : ['empty', 'good']);
    assert.equal(st.bans.has('empty'), false);
  }
});

test('master pointer removal is swap-and-pop (Cdp.sol:3516-3524): banning the head moves the tail into its slot', () => {
  const cfg = noDelay96();
  const a = new FixedVenue({ id: 'a', balance: 0, reported: 10, silent: true });
  const b = new FixedVenue({ id: 'b', balance: 0 });
  const c = new FixedVenue({ id: 'c', balance: 0 });
  const st = initEngineState({ owner: 'o', collateralUnits: 100_000, debtUsd: 96_500, deployedUsd: 0 }, ['a', 'b', 'c']);
  liquidateCall(st, tick(1), cfg, [a, b, c], constantSale(0));
  assert.deepEqual(st.deployedTo, ['c', 'b']);
});

test('a retrievableCdt view that reverts bans the venue (LiquidationEngine.sol:1437-1443); nothing is asked of it', () => {
  for (const policy of ['baseline', 'carry_ban_12h'] as const) {
    const cfg = makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: 'carry', policy, tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
    const bad = new FixedVenue({ id: 'bad', balance: 5_000, viewRevert: true });
    const good = new FixedVenue({ id: 'good', balance: 10_000 });
    const st = initEngineState({ owner: 'a', collateralUnits: 100_000, debtUsd: 96_500, deployedUsd: 15_000 }, ['bad', 'good']);
    const o = liquidateCall(st, tick(50), cfg, [bad, good], constantSale(0));
    assert.equal(o.venues[0].probe, null);
    assert.equal(o.venues[0].ban, 'view_revert');
    assert.deepEqual(bad.asks, [], 'a reverting view is never followed by a call');
    assert.equal(o.venues[1].applied, 10_000);
    assert.equal(o.kind, 'cure');
    assert.equal(o.banned, true);
    assert.equal(o.conversionRevertBan, false, 'a view revert is not a conversion failure');
    assert.equal(st.bans.get('bad'), 50 + (policy === 'baseline' ? 86_400 : 43_200));
    assert.deepEqual(st.deployedTo, policy === 'baseline' ? ['good'] : ['bad', 'good']);
  }
  // In a call that reverts (LiquidationRaisedLtv), the view-revert ban rolls back with it (spec §3.4).
  const cfg = noDelay96({ stipendUsd: 0 });
  const bad = new FixedVenue({ id: 'bad', balance: 0, viewRevert: true });
  const st = initEngineState({ owner: 'b', collateralUnits: 100_000, debtUsd: 98_000, deployedUsd: 0 }, ['bad']);
  const o = liquidateCall(st, tick(60), cfg, [bad], constantSale(0)); // L = 98% in the 96% lock band
  assert.equal(o.revertReason, 'LiquidationRaisedLtv');
  assert.equal(st.bans.has('bad'), false);
  assert.deepEqual(st.deployedTo, ['bad']);
});

test('bans are global: a second position on the same venue skips it while banned', () => {
  const cfg = noDelay96();
  const bans = new Map<string, number>();
  const silent = new FixedVenue({ id: 'v', balance: 0, reported: 50, silent: true });
  const a = initEngineState({ owner: 'a', collateralUnits: 100_000, debtUsd: 96_500, deployedUsd: 0 }, ['v'], bans);
  const b = initEngineState({ owner: 'b', collateralUnits: 100_000, debtUsd: 96_500, deployedUsd: 0 }, ['v'], bans);
  liquidateCall(a, tick(10), cfg, [silent], constantSale(0));
  assert.equal(bans.get('v'), 10 + 86_400);
  const ob = liquidateCall(b, tick(20), cfg, [silent], constantSale(0));
  assert.equal(ob.venues[0].skip, 'banned');
  assert.deepEqual(silent.asks, [50], 'b never reached the venue');
});

test('a venue call that reverts bans the venue and flags conversion_revert_ban (1 day on a carry line, 12h under carry_ban_12h)', () => {
  for (const [policy, banS] of [['baseline', 86_400], ['carry_ban_12h', 43_200]] as const) {
    const cfg = makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: 'carry', policy, tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
    const r = new FixedVenue({ id: 'r', balance: 100, revert: true });
    const st = initEngineState({ owner: 'a', collateralUnits: 100_000, debtUsd: 96_500, deployedUsd: 100 }, ['r']);
    const o = liquidateCall(st, tick(5), cfg, [r], constantSale(0));
    assert.equal(o.venues[0].ban, 'call_revert');
    assert.equal(o.conversionRevertBan, true);
    assert.equal(st.bans.get('r'), 5 + banS);
  }
});

// ---------------------------------------------------------------------------------------------------------
// Repay target, fees and policies
// ---------------------------------------------------------------------------------------------------------

test('repayQuantities: dMin three-branch rule (LiquidationEngine.sol:2721-2729)', () => {
  // above dMin: the formula, 10,000·0.031/(0.961·0.07) = 4,608.29
  close(repayQuantities(10_000, 0.961, 0.93, 2000), (10_000 * 0.031) / (0.961 * 0.07), 1e-9);
  // R_liq = 1,843 < dMin and D − dMin = 2,000 ≥ dMin: repay dMin
  assert.equal(repayQuantities(4000, 0.961, 0.93, 2000), 2000);
  // D < 2·dMin: repay all
  assert.equal(repayQuantities(3000, 0.961, 0.93, 2000), 3000);
  // D < dMin: repay all
  assert.equal(repayQuantities(1500, 0.961, 0.93, 2000), 1500);
  // L ≥ 1: all of D
  assert.equal(repayQuantities(1000, 1.2, 0.93, 0), 1000);
  // consistent form equals (D − B·C)/(1 − B)
  close(rLiq(962_000, 1_000_000, 0.93, 0), 32_000 / 0.07, 1e-6);
});

test('cure fee base with the deploy 2,000 minimum: D < 4,000 is billed on min(D, E)', () => {
  // D = 3,000, C = 3,100 (L 0.9677); R_liq < 2000 → D − 2000 < 2000 → repay all → base = min(3000, E)
  const cfg = noDelay96({ stipendUsd: 0 });
  const v = new FixedVenue({ id: 'v', balance: 3000 });
  const st = initEngineState({ owner: 'a', collateralUnits: 3100, debtUsd: 3000, deployedUsd: 3000 }, ['v']);
  const o = liquidateCall(st, tick(1), cfg, [v], constantSale(0));
  assert.equal(o.kind, 'cure');
  close(o.fees!.baseUsd, 3000, 1e-9);
});

test('restore_gap_scaled (F2) restores to B = M − min(3pp, (1 − M)/4) = 95% at M = 96%', () => {
  const cfg = noDelay96({ policy: 'restore_gap_scaled', stipendUsd: 0, liqFee: 0 });
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 0 }, []);
  const o = liquidateCall(st, tick(1), cfg, [], constantSale(0));
  close(o.B, 0.95, 1e-12);
  close(o.X, 12_000 / 0.05, 1e-6); // (D − 0.95·C)/(1 − 0.95)
});

test('restore_to_M_nodelay (F1) sizes the sale with fees to land at M (d = 0)', () => {
  const cfg = noDelay96({ policy: 'restore_to_M_nodelay' });
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 0 }, []);
  const o = liquidateCall(st, tick(1), cfg, [], constantSale(0));
  assert.equal(o.kind, 'sell');
  close(o.landingLtv!, 0.96, 1e-9);
  // X = (D − M·C + M·s)/(1 − M(1 + φ)), φ = 0.002/0.962 + 1%: (2,000 + 19.2)/(1 − 0.96·1.012079) = 71,088
  const phi = 0.002 / 0.962 + 0.01;
  close(o.X, (2000 + 0.96 * 20) / (1 - 0.96 * (1 + phi)), 1e-6);
  assert.ok(o.X < 457_143 / 6, 'F1 sells ~6x less collateral than the restore-to-B sale');
});

test('recall_to_cure and recall_to_B size the ask; recall_to_cure lands at M after the cure-lane fees', () => {
  const v = new FixedVenue({ id: 'v', balance: 1_000_000 });
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 962_000 }, ['v']);
  const o = liquidateCall(st, tick(1), noDelay96({ policy: 'recall_to_cure' }), [v], constantSale(0));
  assert.equal(o.kind, 'cure');
  close(st.debtUsd / st.collateralUnits, 0.96, 1e-9);
  const v2 = new FixedVenue({ id: 'v', balance: 1_000_000 });
  const st2 = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 962_000 }, ['v']);
  liquidateCall(st2, tick(1), noDelay96({ policy: 'recall_to_B' }), [v2], constantSale(0));
  assert.equal(v2.asks.length, 1);
  close(v2.asks[0], 32_000, 1e-6); // D − B·C
});

test('fee cap: caller + protocol above C → caller min(1%, C/base), protocol 0', () => {
  // Deep insolvency on the no-delay class: base = min(D, C) = C; ramp 20% + liqFee 5% < 100%, so no cap.
  // Force the cap with a stipend larger than C.
  const cfg = noDelay96({ stipendUsd: 5000, liqFee: 0.01, chunkGasMult: 0, liqDebtMinimum: 0 });
  const st = initEngineState({ owner: 'a', collateralUnits: 4000, debtUsd: 3900, deployedUsd: 0 }, []);
  const o = liquidateCall(st, tick(1), cfg, [], constantSale(0));
  assert.equal(o.fees!.feeCapHit, true);
  assert.equal(o.fees!.protocolUsd, 0);
  close(o.fees!.keeperRampUsd + o.fees!.stipendUsd, 0.01 * o.fees!.baseUsd, 1e-9);
});

test('noop: L ≤ M, unpriceable tick, zero debt', () => {
  const cfg = noDelay96();
  const st = initEngineState({ owner: 'a', collateralUnits: 1000, debtUsd: 950, deployedUsd: 0 }, []);
  assert.equal(liquidateCall(st, tick(1), cfg, [], constantSale(0)).noopReason, 'not_liquidatable');
  const st2 = initEngineState({ owner: 'a', collateralUnits: 1000, debtUsd: 990, deployedUsd: 0 }, []);
  assert.equal(liquidateCall(st2, { block: 1, ts: 1, collateralPx: 1, marketPx: 1, unpriceable: true }, cfg, [], constantSale(0)).noopReason, 'unpriceable');
  assert.equal(st2.debtUsd, 990);
});

test('dryRun simulates without touching state or venues', () => {
  const cfg = noDelay96();
  const v = new FixedVenue({ id: 'v', balance: 5000 });
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 5000 }, ['v']);
  const o = liquidateCall(st, tick(1), cfg, [v], constantSale(0), { dryRun: true });
  assert.equal(o.kind, 'cure');
  assert.equal(o.E, 5000);
  assert.equal(v.balance, 5000);
  assert.equal(st.debtUsd, 962_000);
  assert.equal(st.collateralUnits, 1_000_000);
});

test('spec cross-checks: OQ-15 sale share of C, B13 landing at M = 88%, OQ-12 lock band at 88% and 96%', () => {
  const lockBand = (M: number): number => {
    const cfg = makeConfig({ windowClass: 'no_delay', M, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0, stipendUsd: 0 });
    let lo = M, hi = 1;
    for (let i = 0; i < 60; i++) {
      const mid = (lo + hi) / 2;
      const st = initEngineState({ owner: 'a', collateralUnits: 1e6, debtUsd: mid * 1e6, deployedUsd: 0 }, []);
      if (liquidateCall(st, tick(1), cfg, [], constantSale(0)).kind === 'sell') lo = mid; else hi = mid;
    }
    return lo;
  };
  close(lockBand(0.88), 1.88 / 2.01, 1e-9);   // OQ-12: 93.5%
  close(lockBand(0.96), 1.96 / 2.01, 1e-9);   // OQ-12: 97.5%
  const at = (M: number, d: number) => {
    const cfg = makeConfig({ windowClass: 'no_delay', M, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
    const st = initEngineState({ owner: 'a', collateralUnits: 1e6, debtUsd: (M + 0.002) * 1e6, deployedUsd: 0 }, []);
    return liquidateCall(st, tick(1), cfg, [], constantSale(d));
  };
  close(at(0.88, 0).X / 1e6, 0.213, 0.0005);   // OQ-15: 21.3% of C at 88% (breach at M + 0.2pp, E = 0)
  close(at(0.96, 0).X / 1e6, 0.457, 0.0005);   // OQ-15: 45.7% at 96%
  close(at(0.88, 0.005).landingLtv!, 0.854, 0.0005); // §4.3: 85.4–85.8% at M = 88%
  close(at(0.88, 0.02).landingLtv!, 0.858, 0.0005);
});

// ---------------------------------------------------------------------------------------------------------
// recall_to_B: the owner's direction of 2026-10-05 (spec OQ-18, §8.2 "Recall sizing"), NOT BUILT. Master today sends every
// venue min(retrievable, D − repaid) (LiquidationEngine.sol:1314-1320, :1451-1454); recall_to_B sends
// min(retrievable, (D − B·C) − repaid) at the call's pre-recall state, pre-fee and without the dMin floor
// (engine.ts RECALL_TO_B_SIZING; OQ-18 (a), (b) open). Everything after Step 1.5 is master's. Hand-derived numbers on the
// §4.3 worked example: no-delay, M = 96%, B = 93%, C = $1,000,000, D = $962,000, liqFee 1%, stipend $20.
// ---------------------------------------------------------------------------------------------------------

/** ramp at L = 0.962, ref M = 0.96: (0.962 − 0.96)/0.962 (LiquidationEngine.sol:1821-1830). */
const RAMP_962 = 0.002 / 0.962;

test('recall_to_B ask on the worked example: $32,000 = D − B·C; it lands at B before fees and cures on the recall-only lane', () => {
  assert.equal(RECALL_TO_B_SIZING, 'pre_fee_no_dmin');
  close(recallToBTarget(962_000, 1_000_000, 0.93), 32_000, 1e-9);
  const v = new FixedVenue({ id: 'v', balance: 1_000_000 });
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 962_000 }, ['v']);
  const o = liquidateCall(st, tick(1), noDelay96({ policy: 'recall_to_B' }), [v], constantSale(0));
  close(o.recallTarget, 32_000, 1e-9);
  assert.equal(v.asks.length, 1);
  close(v.asks[0]!, 32_000, 1e-9);                       // min(retrievable 1,000,000, 32,000 − 0)
  close(o.E, 32_000, 1e-9);
  close(o.ltvPostRecall, 0.93, 1e-12);                   // (962,000 − 32,000)/1,000,000 = B, before fees
  assert.equal(o.lane, 'recall_only');                   // L′ = 0.93 ≤ M (LiquidationEngine.sol:1603-1657)
  assert.equal(o.kind, 'cure');
  assert.equal(o.X, 0);
  // fee base min(R_liq at the pre-recall LTV, E) (:1653-1654): R_liq = 32,000/0.07 = $457,142.86 > E, so the base is E.
  close(o.fees!.baseUsd, 32_000, 1e-9);
  close(o.fees!.keeperRampUsd, 32_000 * RAMP_962, 1e-9);  // $66.53
  close(o.fees!.stipendUsd, 20, 1e-12);
  close(o.fees!.protocolUsd, 320, 1e-9);                 // liqFee 1% × 32,000
  const fee = 32_000 * RAMP_962 + 20 + 320;              // $406.53, from collateral
  close(o.landingLtv!, 930_000 / (1_000_000 - fee), 1e-12); // 0.930378: above B by the fees only
  assert.ok(o.monotone.checked && o.monotone.passed);
  close(st.debtUsd, 930_000, 1e-9);
  assert.ok(o.labels.includes('recall_to_B_sizing:pre_fee_no_dmin') && o.labels.includes('owner_direction_2026-10-05_not_built'));
  // baseline (master today) on the same venue: the ask is the whole debt, the fee base is R_liq = $457,142.86.
  const v0 = new FixedVenue({ id: 'v', balance: 1_000_000 });
  const s0 = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 962_000 }, ['v']);
  const b = liquidateCall(s0, tick(1), noDelay96(), [v0], constantSale(0));
  assert.deepEqual(v0.asks, [962_000]);
  assert.equal(b.kind, 'cure');
  close(b.fees!.baseUsd, 32_000 / 0.07, 1e-6);
  const fee0 = (32_000 / 0.07) * (RAMP_962 + 0.01) + 20; // $5,541.85
  close(b.fees!.keeperRampUsd + b.fees!.stipendUsd + b.fees!.protocolUsd, fee0, 1e-6);
  assert.ok(fee0 / fee > 13, 'the full-debt ask pays ~13.6x the to-B fee on this breach');
  assert.equal(s0.debtUsd, 0);                           // de-levered, not restored (spec §14)
});

test('recall_to_B on master: the Transmuter fee is f(u) × the converted USDC only; a single venue lands above B by that fee', () => {
  // CuratorVault with 2,000 CDT buffer (fee-free, :1609-1610) and 1,000,000 USDC idle; TM-unbound: u = 0, f = usage_fee 1%.
  const mk = (leg: 'master' | 'carry', policy: 'baseline' | 'recall_to_B'): CuratorVault => new CuratorVault({
    id: 'cv', returnLeg: leg, policy, transmuter: makeTransmuter('TM-unbound', 1), owners: [{ owner: 'a', principalUsd: 962_000 }],
    cvUsdcIdle: 1_000_000, cvCdtBuffer: 2_000, queue: [], probeGasBound: 'all_entries',
    carryFeeLiabilitiesUsd: leg === 'carry' ? 0 : undefined,
  });
  const cv = mk('master', 'recall_to_B');
  // retrievableCdt = min(principal 962,000, 2,000 + 0.95 × 1,000,000) = 952,000 (CuratorVault.sol:1398-1404, 1546-1551)
  assert.equal(cv.probe(1, 'a'), 952_000);
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 962_000 }, ['cv']);
  const o = liquidateCall(st, tick(1), noDelay96({ policy: 'recall_to_B' }), [cv], constantSale(0));
  // ask 32,000: 2,000 from the CDT buffer, 30,000 USDC converted at 1% → 29,700 CDT; E = 31,700
  close(cv.lastPull!.ask, 32_000, 1e-9);
  close(o.transmuterFee, 300, 1e-9);                     // 1% × 30,000 converted, nothing on the 2,000 buffer
  close(o.E, 31_700, 1e-9);
  close(o.ltvPostRecall, 0.9303, 1e-12);                 // above B = 0.93 by the Transmuter fee (pre-fee ask, OQ-18 (a))
  assert.equal(o.kind, 'cure');
  close(o.fees!.baseUsd, 31_700, 1e-9);
  // carry: fee-free conversion (carry Transmuter.sol:2286-2322), so E = the ask and L′ = B exactly
  const cc = mk('carry', 'recall_to_B');
  const sc = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 962_000 }, ['cv']);
  const oc = liquidateCall(sc, tick(1), noDelay96({ policy: 'recall_to_B', returnLeg: 'carry' }), [cc], constantSale(0));
  close(oc.E, 32_000, 1e-9);
  assert.equal(oc.transmuterFee, 0);
  close(oc.ltvPostRecall, 0.93, 1e-12);
  // baseline on master: ask min(952,000, 962,000) = 952,000 → 2,000 buffer + 950,000 converted → fee $9,500, E = $942,500
  const cb = mk('master', 'baseline');
  const sb = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 962_000 }, ['cv']);
  const ob = liquidateCall(sb, tick(1), noDelay96(), [cb], constantSale(0));
  close(ob.transmuterFee, 9_500, 1e-6);
  close(ob.E, 942_500, 1e-6);
  // P left deployed (the owner's claim): 1,002,000 − 32,000 = 970,000 under recall_to_B; 1,002,000 − 952,000 = 50,000 under baseline
  close(cv.owner('a').claimUsd, 970_000, 1e-6);
  close(cb.owner('a').claimUsd, 50_000, 1e-6);
});

test('recall_to_B across two venues in deployedTo[] order: the ask continues with the remainder (LiquidationEngine.sol:1452-1453)', () => {
  const v1 = new FixedVenue({ id: 'v1', balance: 20_000 });
  const v2 = new FixedVenue({ id: 'v2', balance: 1_000_000 });
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 962_000 }, ['v1', 'v2']);
  const o = liquidateCall(st, tick(1), noDelay96({ policy: 'recall_to_B' }), [v1, v2], constantSale(0));
  assert.deepEqual(v1.asks, [20_000]);
  close(v2.asks[0]!, 12_000, 1e-9);                      // 32,000 − 20,000
  close(o.E, 32_000, 1e-9);
  assert.equal(o.kind, 'cure');
  const w1 = new FixedVenue({ id: 'v1', balance: 20_000 });
  const w2 = new FixedVenue({ id: 'v2', balance: 1_000_000 });
  const s0 = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 962_000 }, ['v1', 'v2']);
  liquidateCall(s0, tick(1), noDelay96(), [w1, w2], constantSale(0));
  assert.deepEqual([w1.asks, w2.asks], [[20_000], [942_000]]);
});

test('recall_to_B at a venue that delivers less than R_cure: the same call as baseline (same E, the sale by master\'s rule, code and consistent X)', () => {
  const run = (policy: 'baseline' | 'recall_to_B') => {
    const v = new FixedVenue({ id: 'v', balance: 1000 });
    const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 1000 }, ['v']);
    return liquidateCall(st, tick(1), noDelay96({ policy }), [v], constantSale(0));
  };
  const b = run('baseline');
  const t = run('recall_to_B');
  assert.equal(t.kind, 'sell');
  assert.equal(t.E, 1000);                               // min(retrievable 1,000, 32,000) = min(1,000, 962,000)
  close(t.X, (962_000 * 0.031) / (0.961 * 0.07) - 1000, 1e-6); // code form, pre-recall D (LiquidationEngine.sol:1748-1761)
  close(t.Xconsistent, 31_000 / 0.07, 1e-6);             // consistent form R_liq(D − E, C): the proposed R19 fix
  for (const k of ['X', 'Xconsistent', 'E', 'landingLtv', 'badDebtUsd'] as const) assert.equal(t[k], b[k], k);
  assert.deepEqual({ ...t.fees, transmuterUsd: 0 }, { ...b.fees, transmuterUsd: 0 });
});

test('recall_to_B on a small position: the stipend from collateral exceeds E·C/D, so the curing recall reverts LiquidationRaisedLtv (baseline cures)', () => {
  // C = $500, D = $481 (L = 0.962). Ask = 481 − 0.93 × 500 = $16. Cure lane: base = min(R_liq, E) = 16 (R_liq = D = 481 under
  // the dMin rule, D < 2,000). Fees = 16 × (ramp + 1%) + $20 = $20.19 from collateral, so D/C goes 0.962 → 465/479.81 = 0.9691:
  // raised (Cdp.sol:2494-2499); the call reverts with its recall. The revert holds while (φE + s)·D > E·C.
  const v = new FixedVenue({ id: 'v', balance: 10_000 });
  const st = initEngineState({ owner: 'a', collateralUnits: 500, debtUsd: 481, deployedUsd: 481 }, ['v']);
  const o = liquidateCall(st, tick(1), noDelay96({ policy: 'recall_to_B' }), [v], constantSale(0));
  close(o.recallPulled, 16, 1e-9);
  assert.equal(o.lane, 'recall_only');
  assert.equal(o.kind, 'raised_ltv_revert');
  assert.equal(o.revertReason, 'LiquidationRaisedLtv');
  close(o.rolledBack, 16, 1e-9);
  const fee = 16 * (RAMP_962 + 0.01) + 20;
  close(o.monotone.post!, 465 / (500 - fee), 1e-12);
  assert.equal(st.debtUsd, 481);
  assert.equal(v.balance, 10_000);                       // the recall rolled back
  const v0 = new FixedVenue({ id: 'v', balance: 10_000 });
  const s0 = initEngineState({ owner: 'a', collateralUnits: 500, debtUsd: 481, deployedUsd: 481 }, ['v']);
  const b = liquidateCall(s0, tick(1), noDelay96(), [v0], constantSale(0));
  assert.equal(b.kind, 'cure');                          // E = D: debt 0 after fees, the LTV falls
  assert.equal(s0.debtUsd, 0);
});

test('recall_to_B, delayed class: arm on a partial recall, then a mid-window call that does not cure reverts TimerActive (unchanged)', () => {
  const cfg = makeConfig({ windowClass: 'delayed_w04', M: 0.9, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 12, kExpS: 3600, policy: 'recall_to_B' });
  // C = 1,000,000, D = 905,000, B = 0.87 → ask 35,000; the venue holds 1,000 → E = 1,000, L′ = 0.904 ∈ (M, T = 0.936]: arm
  const v = new FixedVenue({ id: 'v', balance: 1000 });
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 905_000, deployedUsd: 905_000 }, ['v']);
  const a = liquidateCall(st, tick(100), cfg, [v], constantSale(0));
  close(a.recallTarget, 35_000, 1e-9);
  assert.equal(a.kind, 'arm');
  assert.equal(a.E, 1000);
  v.balance = 1000;
  const m = liquidateCall(st, tick(3700), cfg, [v], constantSale(0));
  close(m.recallTarget, 904_000 - 870_000, 1e-9);
  assert.equal(m.kind, 'timer_active');
  assert.equal(m.revertReason, 'TimerActive');
  assert.equal(m.rolledBack, 1000);
  assert.equal(st.debtUsd, 904_000);
});

// ---------------------------------------------------------------------------------------------------------
// Audit 5 regressions: what the pre-fee to-B ask and the to-cure ask do once the fees leave collateral
// ---------------------------------------------------------------------------------------------------------

test('recall_to_B on a small position in the above-M band: the cure commits, lands at B·C/(C − fees) > M, and the next call at the same price reverts LiquidationRaisedLtv', () => {
  // M = 0.88, B = 0.85, C = $580, D = $510.98 (L = 0.881). Ask = D − B·C = $17.98 (fee-free venue: E = the ask), L′ = 0.85 ≤ M:
  // the recall-only lane commits (the cure test is before the fees, LiquidationEngine.sol:1623). Fees = 17.98 × (ramp + 1%) + $20 =
  // $20.20 > C(M − B)/M = $19.77, so the landing 493/(580 − 20.20) = 0.88067 is ABOVE M; it still commits because the fees are
  // below C(L − B)/L = $20.39 (the monotone check, Cdp.sol:2494-2499). The edges: commit but land above M while
  // L·fees/(L − B) ≤ C < M·fees/(M − B); with fees ≥ the $20 stipend the upper edge is M·20/(M − B) = $586.67 at M = 0.88.
  const cfg = (policy: 'recall_to_B' | 'baseline') => makeConfig({ windowClass: 'no_delay', M: 0.88, returnLeg: 'carry', tm: 'TM-unbound', kFirstS: 0, kExpS: 0, policy });
  const v = new FixedVenue({ id: 'v', balance: 10_000 });
  const st = initEngineState({ owner: 'a', collateralUnits: 580, debtUsd: 510.98, deployedUsd: 510.98 }, ['v']);
  const o1 = liquidateCall(st, tick(1), cfg('recall_to_B'), [v], constantSale(0));
  close(o1.E, 510.98 - 0.85 * 580, 1e-9);
  close(o1.ltvPostRecall, 0.85, 1e-12);
  assert.equal(o1.kind, 'cure');
  const f1 = o1.fees!.keeperRampUsd + o1.fees!.stipendUsd + o1.fees!.protocolUsd;
  assert.ok(f1 > 580 * (0.88 - 0.85) / 0.88 && f1 <= 580 * (510.98 / 580 - 0.85) / (510.98 / 580), 'fees inside the band');
  close(o1.landingLtv!, (0.85 * 580) / (580 - f1), 1e-12);
  assert.ok(o1.landingLtv! > 0.88, `lands above M (${o1.landingLtv})`);
  // the same price on the next tick: still liquidatable; the ask is B·fees ≈ $17.17, the stipend again exceeds E·C/D: locked
  const o2 = liquidateCall(st, tick(37), cfg('recall_to_B'), [v], constantSale(0));
  assert.equal(o2.kind, 'raised_ltv_revert');
  assert.equal(o2.revertReason, 'LiquidationRaisedLtv');
  close(o2.rolledBack, 0.85 * f1, 1e-9);
  // the full-debt ask on the same position recalls the whole debt and lands at 0 (de-levered, not locked)
  const w = new FixedVenue({ id: 'v', balance: 10_000 });
  const s0 = initEngineState({ owner: 'a', collateralUnits: 580, debtUsd: 510.98, deployedUsd: 510.98 }, ['v']);
  const b1 = liquidateCall(s0, tick(1), cfg('baseline'), [w], constantSale(0));
  assert.equal(b1.kind, 'cure');
  assert.equal(b1.landingLtv, 0);
});

test('recall_to_cure sizes E* in CDT before the Transmuter fee: on master the cure lands just above M (still liquidatable); on carry at M', () => {
  // C = $1M, D = $962,000, M = 0.96: E* = $2,042.89 (engine.ts recallToCureSize). Master converts the USDC at 1% (TM-unbound, u = 0):
  // E = 0.99 × 2,042.89 = $2,022.46 ≥ R_cure = $2,000, so the cure lane runs, but the landing (962,000 − 2,022.46)/(C − fees) = 0.9600202 > M.
  const mk = (leg: 'master' | 'carry'): CuratorVault => new CuratorVault({
    id: 'cv', returnLeg: leg, policy: 'recall_to_cure', transmuter: makeTransmuter('TM-unbound', 1), owners: [{ owner: 'a', principalUsd: 962_000 }],
    cvUsdcIdle: 1_000_000, cvCdtBuffer: 0, queue: [], probeGasBound: 'all_entries', carryFeeLiabilitiesUsd: leg === 'carry' ? 0 : undefined,
  });
  const run = (leg: 'master' | 'carry') => {
    const cv = mk(leg);
    const cfg = makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: leg, tm: 'TM-unbound', kFirstS: 0, kExpS: 0, policy: 'recall_to_cure' });
    const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 962_000 }, ['cv']);
    return { o1: liquidateCall(st, tick(1), cfg, [cv], constantSale(0)), o2: liquidateCall(st, tick(2), cfg, [cv], constantSale(0)) };
  };
  const m = run('master');
  close(m.o1.recallTarget, 2042.889018, 1e-6);
  close(m.o1.E, 0.99 * m.o1.recallTarget, 1e-9);
  assert.equal(m.o1.kind, 'cure');
  close(m.o1.landingLtv!, 0.9600202, 1e-7);
  assert.ok(m.o1.landingLtv! > 0.96, 'master lands above M');
  assert.notEqual(m.o2.kind, 'noop', 'the next call at the same price is a liquidation call again');
  const c = run('carry');
  close(c.o1.E, c.o1.recallTarget, 1e-9);
  close(c.o1.landingLtv!, 0.96, 1e-12);
  assert.equal(c.o2.kind, 'noop');
  assert.equal(c.o2.noopReason, 'not_liquidatable');
});

test('a bare R_cure recall cures at the call: the cure test is before the fees, so recall_to_cure\'s E* is not the smallest ask that cures', () => {
  // C = $1M, D = $962,000, M = 0.96: R_cure = $2,000. A venue that holds exactly R_cure: L′ = 0.96 ≤ M, the cure lane commits and
  // lands at 960,000/(C − fees) = 0.96004 > M but below the pre-call 0.962, so the monotone check passes. E* = $2,042.89 > R_cure.
  const cfg = makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: 'carry', tm: 'TM-unbound', kFirstS: 0, kExpS: 0 });
  const v = new FixedVenue({ id: 'v', balance: 2000 });
  const st = initEngineState({ owner: 'a', collateralUnits: 1_000_000, debtUsd: 962_000, deployedUsd: 2000 }, ['v']);
  const o = liquidateCall(st, tick(1), cfg, [v], constantSale(0));
  assert.equal(o.kind, 'cure');
  close(o.E, 2000, 1e-9);
  close(o.rCure, 2000, 1e-6);
  close(o.landingLtv!, 0.9600424, 1e-7);
  assert.ok(o.monotone.passed && o.monotone.post! < 0.962);
  const eStar = recallToCureSize(962_000, 1_000_000, 0.96, 0.93, cfg);
  close(eStar, 2042.889018, 1e-6);
  assert.ok(eStar > o.rCure);
});
