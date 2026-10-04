// E4 replay (src/replay/e4.ts, grid.ts, score.ts): the Membrane counterpart mapping, hand-checked recall through the
// synthetic CuratorVault on both venue-liquidity sides and both return legs, first-come at 10x, the no-breach shortcut,
// and the incumbent rule against Wamia's observed liquidations.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import type { Tick } from '../src/common/contracts.ts';
import type { OracleSeries } from '../src/replay/paths.ts';
import {
  E4_MEMBRANE_VENUE_ID, PT_SALE_DISCOUNT_PROXY, canBreach, clusterPMed, incumbentRows, loadE4Inputs, membraneCounterpart,
  minPriceablePx, runMembraneCells, runMembraneOnce, sizeLinePositions, SERVE_MEDIAN_INDEX,
} from '../src/replay/e4.ts';
import type { E4Subject } from '../src/replay/e4.ts';
import { E4_CLASS_POINTS, applicablePolicies, expandGrid, RELEASE_GRID } from '../src/replay/grid.ts';
import type { CellSpec } from '../src/replay/grid.ts';
import { noCallOutcome } from '../src/replay/rows.ts';
import { aggregateCells, cleanStory } from '../src/replay/score.ts';
import { repayQuantities } from '../src/membrane/engine.ts';
import { liquidationIncentiveFactor } from '../src/incumbents/morphoBlue.ts';

const NO_DELAY_96 = E4_CLASS_POINTS[1];
const T0 = 1_787_632_115;

/** A hand path: price 1 at t0, `drop` from t0 + 12 s on, 12 s ticks for `n` ticks. */
function handSeries(drop: number, n = 40): OracleSeries {
  const ticks: Tick[] = [];
  for (let i = 0; i < n; i++) {
    const px = i === 0 ? 1 : drop;
    ticks.push({ block: 25_829_822 + i, ts: T0 + 12 * i, collateralPx: px, marketPx: px, unpriceable: false });
  }
  return { event: 'EV-4', oracleId: 'incumbent', path: { id: 'hand', ticks, proxy: 'none', proxyErrUsd: null },
    tickProxy: ticks.map(() => 'none'), px0: 1, labels: [] };
}

function spec(over: Partial<CellSpec> = {}): CellSpec {
  return { block: 'test', event: 'EV-4', oracle: 'incumbent', cls: NO_DELAY_96, ltvMap: 'same_buffer', leg: 'master',
    policy: 'baseline', size: { size: '1x', rank: 'only' }, bound: 'worst', kFirst: [12], kExp: [3600], ...over };
}

test('membraneCounterpart (spec §11 step 3): same_ltv, same_buffer, infeasibility, L > B flag', () => {
  const a = membraneCounterpart(0.915, 0.9, 10_000, 'same_ltv', 0.88);
  assert.equal(a.feasible, false);
  assert.equal(a.reason, 'ltv_above_M');
  const b = membraneCounterpart(0.915, 0.9, 10_000, 'same_ltv', 0.96);
  assert.equal(b.feasible, true);
  assert.equal(b.D, 9_000);
  assert.equal(b.P, b.D);
  assert.equal(b.aboveB, false);
  const c = membraneCounterpart(0.915, 0.9, 10_000, 'same_buffer', 0.96);
  assert.ok(Math.abs(c.L - 0.945) < 1e-12);
  assert.equal(c.aboveB, true); // 0.945 > B = 0.93 (feasible on master, OQ-16)
  const d = membraneCounterpart(0.915, 0.4, 10_000, 'same_buffer', 0.4);
  assert.equal(d.feasible, false);
  assert.equal(d.reason, 'buffer_exceeds_M');
  assert.throws(() => membraneCounterpart(0.915, 0.9, 10_000, 'own_safe_ltv', 0.96), /safe LTV/);
});

test('applicablePolicies: F1 only no-delay, commit_partial_recall only delayed, F2 only where (1 − M)/4 < 3pp', () => {
  const all = ['baseline', 'restore_to_M_nodelay', 'restore_gap_scaled', 'commit_partial_recall'] as const;
  assert.deepEqual(applicablePolicies(E4_CLASS_POINTS[0], all), ['baseline', 'restore_to_M_nodelay']); // no_delay 0.88
  assert.deepEqual(applicablePolicies(E4_CLASS_POINTS[1], all), ['baseline', 'restore_to_M_nodelay', 'restore_gap_scaled']);
  assert.deepEqual(applicablePolicies(E4_CLASS_POINTS[3], all), ['baseline', 'restore_gap_scaled', 'commit_partial_recall']);
  assert.deepEqual(applicablePolicies(E4_CLASS_POINTS[4], all), ['baseline', 'commit_partial_recall']); // w95 0.40
  const cells = expandGrid(RELEASE_GRID);
  assert.equal(new Set(cells.map((c) => [c.event, c.oracle, c.cls.M, c.ltvMap, c.leg, c.policy, c.size.size, c.size.rank, c.bound].join('|'))).size, cells.length);
});

test('worst side, master: recall = 99% of the DV USDC idle (2.5% of Σ); missing R_cure by $16 sells ~42% of C (§0 item 3)', () => {
  const cp = membraneCounterpart(0.915, 0.91, 100_000, 'same_buffer', 0.96); // L = 0.955, C = 100,000, D = P = 95,500
  const r = runMembraneOnce('subject', 'cl', cp, handSeries(0.97), spec(), 12, 3600, null);
  const D = 95_500;
  const C1 = 97_000;
  const E = 0.99 * 0.025 * D; // DV idle 2.5% of Σ = P, converted at the 1% usage fee
  assert.ok(Math.abs(r.outcome.recalled_usd - E) < 1e-6);
  assert.ok(Math.abs(r.outcome.transmuter_fee_usd - 0.01 * 0.025 * D) < 1e-6);
  assert.ok(Math.abs((r.outcome.r_cure_usd as number) - (D - 0.96 * C1)) < 1e-6); // 2,380 > E = 2,363.6
  assert.equal(r.outcome.cured, false);
  const X = repayQuantities(D, (D - E) / C1, 0.93, 2000) - E;
  assert.ok(Math.abs(r.outcome.exposed_usd - X) < 1e-6);
  assert.ok(X / C1 > 0.4 && X / C1 < 0.45, `X/C = ${X / C1}`);
  // The DV's CDT buffer paid the rest of the pull and is stranded (B7): ask 0.95·5%·Σ − idle.
  assert.ok(Math.abs(r.outcome.cdt_stranded_usd - (0.95 * 0.05 * D - 0.025 * D)) < 1e-6);
  assert.equal(r.outcome.t_breach_ts, T0 + 12);
  assert.equal(r.outcome.t_sale_ts, T0 + 24); // k_first = 12 s → the next tick
  // With a smaller dip the same recall cures, and nothing is sold.
  const ok = runMembraneOnce('subject', 'cl', cp, handSeries(0.972), spec(), 12, 3600, null);
  assert.equal(ok.outcome.cured, true);
  assert.equal(ok.outcome.exposed_usd, 0);
});

test('best side: recall pulls 95% of P (the probe haircut) up to the debt; master pays 1%, carry pays 0', () => {
  const cp = membraneCounterpart(0.915, 0.91, 100_000, 'same_buffer', 0.96);
  const D = 95_500;
  const m = runMembraneOnce('subject', 'cl', cp, handSeries(0.97), spec({ bound: 'best' }), 12, 3600, null);
  assert.equal(m.outcome.cured, true);
  assert.ok(Math.abs(m.outcome.recalled_usd - 0.99 * 0.95 * D) < 1e-6);
  assert.ok(Math.abs(m.outcome.transmuter_fee_usd - 0.01 * 0.95 * D) < 1e-6);
  assert.equal(m.outcome.cdt_stranded_usd, 0);
  const c = runMembraneOnce('subject', 'cl', cp, handSeries(0.97), spec({ bound: 'best', leg: 'carry' }), 12, 3600, null);
  assert.equal(c.outcome.cured, true);
  assert.ok(Math.abs(c.outcome.recalled_usd - 0.95 * D) < 1e-6);
  assert.equal(c.outcome.transmuter_fee_usd, 0);
  assert.ok(c.labels.includes('master_lanes_with_carry_return_leg_and_ban'));
  // A carry line uses master's 1-day ban (spec §3.4), not the Carry branch's 12h.
  assert.ok(c.labels.includes('ban_s:86400') && c.labels.includes('carry_ban_pointer_kept'));
});

test('10x, worst side: first-come inside the vault — served first cures, served last is banned out and sold', () => {
  const cp = membraneCounterpart(0.915, 0.91, 100_000, 'same_buffer', 0.96);
  const pMed = cp.P; // Σ = 10·P
  const first = runMembraneOnce('subject', 'cl', cp, handSeries(0.97), spec({ size: { size: '10x', rank: 'first' } }), 12, 3600, pMed);
  assert.equal(first.outcome.cured, true);
  assert.ok(Math.abs(first.outcome.recalled_usd - 0.99 * 0.25 * cp.D) < 1e-6); // the whole DV idle, 2.5% of 10·P
  // Served last: the 9 clones take the DV idle, the second one finds only DV CDT, delivers 0 and bans the vault for every
  // position (zero_delta, Cdp.sol:3510-3538). The subject recalls nothing; at L = 0.9845 its sale is in the monotone-check
  // lock band (OQ-12: above ~97.5% at M = 96%), so it reverts LiquidationRaisedLtv and nothing is sold either.
  const locked = runMembraneOnce('subject', 'cl', cp, handSeries(0.97), spec({ size: { size: '10x', rank: 'last' } }), 12, 3600, pMed);
  assert.equal(locked.outcome.cured, false);
  assert.equal(locked.outcome.recalled_usd, 0);
  assert.equal(locked.outcome.raised_ltv_revert, true);
  assert.equal(locked.outcome.exposed_usd, 0);
  // A 1% dip (L = 0.9646, below the lock band): served first cures; served last sells the full code-form target.
  const firstSmall = runMembraneOnce('subject', 'cl', cp, handSeries(0.99), spec({ size: { size: '10x', rank: 'first' } }), 12, 3600, pMed);
  assert.equal(firstSmall.outcome.cured, true);
  const last = runMembraneOnce('subject', 'cl', cp, handSeries(0.99), spec({ size: { size: '10x', rank: 'last' } }), 12, 3600, pMed);
  assert.equal(last.outcome.cured, false);
  assert.equal(last.outcome.recalled_usd, 0);
  assert.ok(Math.abs(last.outcome.exposed_usd - repayQuantities(cp.D, cp.D / 99_000, 0.93, 2000)) < 1e-6);
  const pos = sizeLinePositions('s', cp, 1, spec({ size: { size: '10x', rank: 'median' } }), pMed);
  assert.equal(pos.positions.length, 10);
  assert.equal(pos.subjectIndex, SERVE_MEDIAN_INDEX);
  assert.equal(pos.positions[SERVE_MEDIAN_INDEX].owner, 's');
  // Clones carry the subject's LTV: same breach block.
  for (const p of pos.positions) assert.ok(Math.abs(p.debtUsd / p.collateralUnits - cp.L) < 1e-12);
});

test('no-breach shortcut equals the engine run', () => {
  const cp = membraneCounterpart(0.915, 0.8, 50_000, 'same_ltv', 0.96);
  const s = handSeries(0.97);
  assert.equal(canBreach(cp, 0.96, s.px0, minPriceablePx(s)), false);
  const r = runMembraneOnce('subject', 'cl', cp, s, spec({ ltvMap: 'same_ltv' }), 12, 3600, null);
  assert.deepEqual(r.outcome, noCallOutcome());
  assert.equal(canBreach(membraneCounterpart(0.915, 0.95, 50_000, 'same_ltv', 0.96), 0.96, s.px0, minPriceablePx(s)), true);
});

const inputs = loadE4Inputs();

test('E4 inputs: 149 loopers in 15 clusters, every subject with positive equity and a Wamia position', () => {
  assert.equal(inputs.subjects.length, 149);
  assert.equal(new Set(inputs.subjects.map((s) => s.row.cluster_id)).size, 15);
  for (const s of inputs.subjects) {
    assert.ok(s.equityUsd > 0);
    assert.ok(Math.abs(s.row.ltv - s.wamia.borrowUsd / (s.wamia.collateralPt * s.wamia.oraclePx)) < 1e-12);
    assert.ok(!s.row.position_key.includes(s.wamia.user.slice(2)), 'positions carry wallet hashes only');
  }
  assert.ok(clusterPMed(inputs.subjects, 'same_buffer', 0.96) !== null);
});

test('incumbent rule on the real oracle path liquidates exactly the 20 observed borrowers; observed cost = repaid·(LIF − 1)', () => {
  const { rows, check } = incumbentRows(inputs);
  assert.equal(check.observedLiquidated, 20);
  assert.equal(check.ruleLiquidated, 20);
  assert.equal(check.both, 20);
  const lif = liquidationIncentiveFactor(0.915);
  const repaid = check.observedRepaidUsd.usdc + check.observedRepaidUsd.usdt;
  assert.ok(Math.abs(check.observedBonusCostUsd - repaid * (lif - 1)) < 1e-6);
  assert.ok(Math.abs(repaid - 35_906_531.949202) < 1e-3);
  // Rule repaid ≥ observed repaid in each market (full close is the upper bound).
  assert.ok(check.ruleRepaidUsd.usdc >= check.observedRepaidUsd.usdc);
  assert.ok(check.ruleRepaidUsd.usdt >= check.observedRepaidUsd.usdt);
  const ev4 = rows.filter((r) => r.event_id === 'EV-4');
  assert.equal(ev4.length, 149);
  assert.ok(ev4.every((r) => r.protocol === 'morpho' && r.proxy === 'bound_worst' && r.bound === 'worst'));
  assert.equal(ev4.filter((r) => r.n_calls > 0).length, 20);
});

test('runMembraneCells: every member of the cluster, every latency; proxies follow the inputs actually used', () => {
  const cluster = inputs.subjects.find((s) => s.row.cluster_id.includes('/d0-1pp/'))!.row.cluster_id;
  const sub: E4Subject[] = inputs.subjects.filter((s) => s.row.cluster_id === cluster);
  const small = { ...inputs, subjects: sub };
  const cells: CellSpec[] = [spec({ kFirst: [12, 600] }), spec({ kFirst: [12, 600], bound: 'best' }), spec({ ltvMap: 'same_ltv', kFirst: [12, 600] })];
  const out = runMembraneCells(small, cells);
  assert.equal(out.rows.length, 3 * sub.length * 2);
  assert.equal(new Set(out.rows.map((r) => r.replay_id)).size, out.rows.length);
  for (const r of out.rows) {
    assert.equal(r.venue_id, E4_MEMBRANE_VENUE_ID);
    assert.equal(r.venue_proxy, true);
    assert.equal(r.p_over_d, 1);
    if (r.n_calls > 0 && r.bound === 'worst') assert.equal(r.proxy, 'bound_worst');
    if (r.n_calls > 0 && r.bound === 'best' && r.exposed_usd === 0 && r.t_sale_ts === null) assert.equal(r.proxy, 'bound_worst'); // EV-4 hold
  }
  // same_buffer d0-1pp members breach on EV-4 (a ~2.7% dip beats a <1pp buffer); recall from the best side cures all.
  const best = out.rows.filter((r) => r.bound === 'best' && r.n_calls > 0);
  assert.ok(best.length > 0 && best.every((r) => r.cured === true));
  const aggs = aggregateCells(out.rows);
  assert.ok(aggs.size >= 3);
  // Members split across cells only by their own LTV band (spec §7.1 cell key); every member appears once per spec.
  assert.equal([...aggs.values()].reduce((x, a) => x + a.members, 0), cells.length * sub.length);
  assert.equal(cleanStory(true).verdict, 'incomplete');
  assert.equal(PT_SALE_DISCOUNT_PROXY, 0.005);
});
