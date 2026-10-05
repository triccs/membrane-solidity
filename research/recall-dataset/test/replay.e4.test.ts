// E4 replay (src/replay/e4.ts, membraneRun.ts, grid.ts) on the chain pull: the Membrane counterpart mapping, hand-checked
// recall through the synthetic CuratorVault over a dry and a deep external venue, both return legs, first-come at 10x,
// a refused sell wall, the no-breach shortcut, the incumbent's observed and rule lines, and runMembraneCells on a cluster.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import type { PricePath, SaleModel, Tick } from '../src/common/contracts.ts';
import {
  SERVE_MEDIAN_INDEX, canBreach, clusterPMed, lineCoverage, membraneCounterpart, minPriceablePx, runMembraneOnce, sizeLinePositions,
} from '../src/replay/membraneRun.ts';
import type { Member, RunContext, RunSpec } from '../src/replay/membraneRun.ts';
import {
  E4_MEMBRANE_VENUE_ID, E4_MARKET_VENUE, BASE_CAP_USD, e4VenueRows, incumbentRows, loadE4Inputs, pendleSaleModel, runMembraneCells,
  subjectHf, transmuterRows,
} from '../src/replay/e4.ts';
import { E4_CLASS_POINTS, E4_POLICIES, RELEASE_GRID, FULL_GRID, applicablePolicies, cellSpecKey, expandGrid, pairingFamilyKey } from '../src/replay/grid.ts';
import { E4_ORACLES } from '../src/replay/paths.ts';
import { cellDimsOfRow } from '../src/replay/score.ts';
import type { CellSpec } from '../src/replay/grid.ts';
import { RATE_VARIANTS, BASE_VARIANT, variantKey } from '../src/replay/rates.ts';
import type { VenueSeries } from '../src/replay/liquidity.ts';
import { cellKeyHash, noCallOutcome } from '../src/replay/rows.ts';
import { repayQuantities } from '../src/membrane/engine.ts';
import { liquidationIncentiveFactor } from '../src/incumbents/morphoBlue.ts';
import { E4_CHAIN_ANCHORS } from '../src/sources/events.ts';
import { loadChainTable } from '../src/sources/chain.ts';

const NO_DELAY_96 = E4_CLASS_POINTS[1]!;
const close = (a: number, b: number, tol: number, msg?: string): void => {
  assert.ok(Math.abs(a - b) <= tol, `${msg ?? ''} expected ${b} ± ${tol}, got ${a}`);
};
const T0 = E4_CHAIN_ANCHORS.t0.ts;
const B0 = E4_CHAIN_ANCHORS.t0.block;

/** A hand path: price 1 at t0, `drop` from t0 + 12 s on, one block per 12 s tick. */
function handPath(drop: number, n = 40): PricePath {
  const ticks: Tick[] = [];
  for (let i = 0; i < n; i++) {
    const px = i === 0 ? 1 : drop;
    ticks.push({ block: B0 + i, ts: T0 + 12 * i, collateralPx: px, marketPx: px, unpriceable: false });
  }
  return { id: 'hand', ticks, proxy: 'none', proxyErrUsd: null };
}

/** A hand venue: `liq` USD withdrawable at every block of the hand path, no competing flows. */
function handVenue(liq: number, n = 40): VenueSeries {
  const rows = Array.from({ length: n }, (_, i) => ({ block: B0 + i, startLiquidity: liq, inflows: 0, withdraws: 0, borrows: 0 }));
  return { venueId: 'hand-venue', rows, ts: new Map(rows.map((r, i) => [r.block, T0 + 12 * i])), firstBlock: B0, lastBlock: B0 + n - 1,
    proxy: 'none', heldProxy: 'bound_best', labels: [] };
}

const FLAT_SALE: SaleModel = { discount: () => 0.005 };
const REFUSING_SALE: SaleModel = { discount: () => null };

function ctx(drop: number, liq: number, sale: SaleModel = FLAT_SALE): RunContext {
  return { path: handPath(drop), px0: 1, coarseFromTs: T0 + 7200, venueSeries: handVenue(liq), venueId: 'hand-venue', sale };
}

function rspec(over: Partial<RunSpec> = {}): RunSpec {
  return { cls: NO_DELAY_96, ltvMap: 'same_buffer', leg: 'master', policy: 'baseline', size: { size: '1x', rank: 'only' }, fill: 'back',
    tm: 'TM-unbound', ...over };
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

test('applicablePolicies: F1 only no-delay, commit_partial_recall_* only delayed, F2 only where (1 − M)/4 < 3pp, carry_ban_12h only carry', () => {
  const all = ['baseline', ...E4_POLICIES] as const;
  const cpr = ['commit_partial_recall_unpaid', 'commit_partial_recall_paid'] as const;
  assert.deepEqual(applicablePolicies(E4_CLASS_POINTS[0]!, 'master', all), ['baseline', 'restore_to_M_nodelay']);
  assert.deepEqual(applicablePolicies(E4_CLASS_POINTS[1]!, 'master', all), ['baseline', 'restore_to_M_nodelay', 'restore_gap_scaled']);
  assert.deepEqual(applicablePolicies(E4_CLASS_POINTS[3]!, 'master', all), ['baseline', 'restore_gap_scaled', ...cpr]);
  assert.deepEqual(applicablePolicies(E4_CLASS_POINTS[4]!, 'master', all), ['baseline', ...cpr]);
  assert.deepEqual(applicablePolicies(E4_CLASS_POINTS[4]!, 'carry', all), ['baseline', ...cpr, 'carry_ban_12h']);
});

test('release grid: unique cell specs; core writes every master rate scenario; TM-launch, fill bounds and 10x blocks present', () => {
  const cells = expandGrid(RELEASE_GRID);
  assert.equal(new Set(cells.map(cellSpecKey)).size, cells.length);
  // Every release cell writes every rate scenario of its leg (one engine run): each cell has its MR-DESIGN siblings.
  assert.ok(cells.every((c) => c.rates.map(variantKey).join() === RATE_VARIANTS[c.leg].map(variantKey).join()));
  for (const tm of ['TM-launch-1', 'TM-launch-10'] as const) assert.ok(cells.some((c) => c.tm === tm && c.leg === 'master') && cells.some((c) => c.tm === tm && c.leg === 'carry'));
  for (const f of ['front', 'prorata'] as const) assert.ok(cells.some((c) => c.fill === f));
  for (const r of ['first', 'median', 'last'] as const) assert.ok(cells.some((c) => c.size.size === '10x' && c.size.rank === r));
  // Policy cells run only where the policy can act; carry_ban_12h only on carry.
  const ban = cells.filter((c) => c.policy === 'carry_ban_12h');
  assert.ok(ban.length > 0 && ban.every((c) => c.leg === 'carry' && variantKey(c.rates[0]!) === variantKey(BASE_VARIANT.carry)));
  for (const grid of [RELEASE_GRID, FULL_GRID]) {
    const cs = expandGrid(grid).filter((c) => c.policy.startsWith('commit_partial_recall'));
    assert.ok(cs.length > 0 && cs.every((c) => c.cls.windowClass !== 'no_delay'));
  }
});

test('dry venue, master: recall = 99% of the DV USDC idle (2.5% of Σ); missing R_cure sells ~42% of C (§0 item 3)', () => {
  const cp = membraneCounterpart(0.915, 0.91, 100_000, 'same_buffer', 0.96); // L = 0.955, C = 100,000, D = P = 95,500
  const r = runMembraneOnce('subject', 'cl', cp, rspec(), 12, 3600, null, ctx(0.97, 0));
  const D = 95_500;
  const C1 = 97_000;
  const E = 0.99 * 0.025 * D;
  assert.ok(Math.abs(r.outcome.recalled_usd - E) < 1e-6);
  assert.ok(Math.abs(r.outcome.transmuter_fee_usd - 0.01 * 0.025 * D) < 1e-6);
  assert.ok(Math.abs((r.outcome.r_cure_usd as number) - (D - 0.96 * C1)) < 1e-6);
  assert.equal(r.outcome.cured, false);
  const X = repayQuantities(D, (D - E) / C1, 0.93, 2000) - E;
  assert.ok(Math.abs(r.outcome.exposed_usd - X) < 1e-6);
  assert.ok(X / C1 > 0.4 && X / C1 < 0.45, `X/C = ${X / C1}`);
  assert.ok(Math.abs(r.outcome.cdt_stranded_usd - (0.95 * 0.05 * D - 0.025 * D)) < 1e-6);
  assert.equal(r.outcome.t_breach_ts, T0 + 12);
  assert.equal(r.outcome.t_sale_ts, T0 + 24);
  assert.equal(r.usedHeldLiquidity, false);
  // A smaller dip: the same recall cures and nothing is sold.
  const ok = runMembraneOnce('subject', 'cl', cp, rspec(), 12, 3600, null, ctx(0.972, 0));
  assert.equal(ok.outcome.cured, true);
  assert.equal(ok.outcome.exposed_usd, 0);
});

test('deep venue: recall pulls 95% of P (the probe haircut) and cures; master pays the 1% usage fee, carry pays 0', () => {
  const cp = membraneCounterpart(0.915, 0.91, 100_000, 'same_buffer', 0.96);
  const D = 95_500;
  const m = runMembraneOnce('subject', 'cl', cp, rspec(), 12, 3600, null, ctx(0.97, 1e12));
  assert.equal(m.outcome.cured, true);
  assert.ok(Math.abs(m.outcome.recalled_usd - 0.99 * 0.95 * D) < 1e-6);
  assert.ok(Math.abs(m.outcome.transmuter_fee_usd - 0.01 * 0.95 * D) < 1e-6);
  assert.equal(m.outcome.cdt_stranded_usd, 0);
  const c = runMembraneOnce('subject', 'cl', cp, rspec({ leg: 'carry' }), 12, 3600, null, ctx(0.97, 1e12));
  assert.equal(c.outcome.cured, true);
  assert.ok(Math.abs(c.outcome.recalled_usd - 0.95 * D) < 1e-6);
  assert.equal(c.outcome.transmuter_fee_usd, 0);
  assert.ok(c.labels.includes('ban_s:86400') && c.labels.includes('ban_rule:master'));
  const c12 = runMembraneOnce('subject', 'cl', cp, rspec({ leg: 'carry', policy: 'carry_ban_12h' }), 12, 3600, null, ctx(0.97, 1e12));
  assert.ok(c12.labels.includes('ban_s:43200') && c12.labels.includes('ban_rule:carry'));
  // The venue is the binding input: a venue holding just the request's half fills only that half (fill bound back).
  const half = runMembraneOnce('subject', 'cl', cp, rspec(), 12, 3600, null, ctx(0.97, 0.4 * D));
  assert.ok(half.outcome.recalled_usd < m.outcome.recalled_usd && half.outcome.recalled_usd > E_IDLE(D));
});

function E_IDLE(D: number): number {
  return 0.99 * 0.025 * D;
}

test('a sell wall that cannot fill reverts the liquidation call: nothing sold, labelled, the position stays breached', () => {
  const cp = membraneCounterpart(0.915, 0.91, 100_000, 'same_buffer', 0.96);
  const r = runMembraneOnce('subject', 'cl', cp, rspec(), 12, 3600, null, ctx(0.97, 0, REFUSING_SALE));
  assert.equal(r.outcome.exposed_usd, 0);
  assert.equal(r.outcome.t_sale_ts, null);
  assert.notEqual(r.outcome.cured, true);
  assert.ok(r.labels.includes('sell_wall_reverted'), r.labels.join(','));
  assert.ok(r.outcome.n_calls > 0);
});

test('10x, dry venue: first-come inside the vault — served first cures, served last is banned out', () => {
  const cp = membraneCounterpart(0.915, 0.91, 100_000, 'same_buffer', 0.96);
  const pMed = cp.P;
  const first = runMembraneOnce('subject', 'cl', cp, rspec({ size: { size: '10x', rank: 'first' } }), 12, 3600, pMed, ctx(0.97, 0));
  assert.equal(first.outcome.cured, true);
  assert.ok(Math.abs(first.outcome.recalled_usd - 0.99 * 0.25 * cp.D) < 1e-6);
  const last = runMembraneOnce('subject', 'cl', cp, rspec({ size: { size: '10x', rank: 'last' } }), 12, 3600, pMed, ctx(0.99, 0));
  assert.equal(last.outcome.cured, false);
  assert.equal(last.outcome.recalled_usd, 0);
  assert.ok(Math.abs(last.outcome.exposed_usd - repayQuantities(cp.D, cp.D / 99_000, 0.93, 2000)) < 1e-6);
  const pos = sizeLinePositions('s', cp, 1, { size: '10x', rank: 'median' }, pMed);
  assert.equal(pos.positions.length, 10);
  assert.equal(pos.subjectIndex, SERVE_MEDIAN_INDEX);
  assert.equal(pos.positions[SERVE_MEDIAN_INDEX]!.owner, 's');
  for (const p of pos.positions) assert.ok(Math.abs(p.debtUsd / p.collateralUnits - cp.L) < 1e-12);
});

test('no-breach shortcut equals the engine run; §4.4 bond / bridge on carry lines only', () => {
  const cp = membraneCounterpart(0.915, 0.8, 50_000, 'same_ltv', 0.96);
  const c = ctx(0.97, 0);
  assert.equal(canBreach(cp, 0.96, 1, minPriceablePx(c.path)), false);
  const r = runMembraneOnce('subject', 'cl', cp, rspec({ ltvMap: 'same_ltv' }), 12, 3600, null, c);
  assert.deepEqual(r.outcome, noCallOutcome());
  assert.equal(canBreach(membraneCounterpart(0.915, 0.95, 50_000, 'same_ltv', 0.96), 0.96, 1, minPriceablePx(c.path)), true);
  const cp2 = membraneCounterpart(0.915, 0.91, 100_000, 'same_buffer', 0.96);
  const one = lineCoverage('carry', cp2, { size: '1x', rank: 'only' }, null);
  assert.ok(Math.abs(one.bond! - 0.0005 * 95_500) < 1e-9);
  assert.ok(Math.abs(one.bridge! - (95_500 * 0.01 * 14) / 365) < 1e-9);
  const ten = lineCoverage('carry', cp2, { size: '10x', rank: 'last' }, 50_000);
  assert.ok(Math.abs(ten.bond! - 0.0005 * 545_500) < 1e-9);
  assert.deepEqual(lineCoverage('master', cp2, { size: '1x', rank: 'only' }, null), { bond: null, bridge: null, labels: [] });
});

const inputs = loadE4Inputs();

test('E4 inputs from the t0 chain build: 149 loopers in 15 clusters; positions carry their market as venue_id', () => {
  assert.equal(inputs.subjects.length, 149);
  assert.equal(new Set(inputs.subjects.map((s) => s.row.cluster_id)).size, 15);
  assert.equal(inputs.excluded, 44);
  const t0 = loadChainTable('e4', 'positions_t0');
  assert.equal(inputs.positions.length, t0.length);
  for (const s of inputs.subjects) {
    assert.ok(s.equityUsd > 0 && s.debtUsd >= 1000);
    assert.ok(s.row.venue_id === E4_MARKET_VENUE.usdc || s.row.venue_id === E4_MARKET_VENUE.usdt);
    assert.ok(s.row.position_key.includes(s.row.venue_id) && s.row.position_key.endsWith(s.row.wallet_hash));
    assert.ok(Math.abs(s.row.ltv - s.debtUsd / (s.units * s.oraclePx0)) < 1e-9);
    assert.ok(subjectHf(s) > 1, 'every looper is healthy at t0');
  }
  // bbqUSDC's queue walk is pulled at every block t0 − 300 … t0 + 600.
  assert.equal(inputs.walk.firstBlock, B0 - 300);
  assert.equal(inputs.walk.lastBlock, B0 + 600);
  assert.equal(inputs.walk.rows.length, 901);
  for (const m of ['usdc', 'usdt'] as const) assert.ok(inputs.market[m].check.maxAbsMismatchUsd < 1e-6 && inputs.market[m].check.gridRows > 2000);
  assert.ok(inputs.holding.usdc.n > 0 && inputs.holding.usdc.median! > 0);
  assert.ok(clusterPMed(inputs.subjects.map((s) => ({ key: s.key, clusterId: s.row.cluster_id, ltvI: s.row.ltv, lltvI: s.row.lltv_or_lt,
    equityUsd: s.equityUsd, navStart: 1, navEnd: 1, calm: [], incumbentSalrBps: null, holdingDaysMedian: null }) as Member), 'same_buffer', 0.96) !== null);
});

const incumbent = incumbentRows(inputs);

test('incumbent: the observed Liquidate logs (bound none) and the rule line (bound worst); both liquidate the same 20', () => {
  const { rows, check } = incumbent;
  assert.equal(check.logs, loadChainTable('e4', 'liquidations').length);
  assert.equal(check.observedLiquidated, 20);
  assert.equal(check.ruleLiquidated, 20);
  assert.equal(check.both, 20);
  assert.equal(check.liquidatedLoopers, 20);
  assert.equal(check.observedBadDebtUsd, 0);
  const repaid = loadChainTable('e4', 'liquidations').reduce((a, l) => a + l.repaid_usd, 0);
  assert.ok(Math.abs(check.observedRepaidUsd.usdc + check.observedRepaidUsd.usdt - repaid) < 1e-6);
  assert.ok(check.ruleRepaidUsd.usdc >= check.observedRepaidUsd.usdc && check.ruleRepaidUsd.usdt >= check.observedRepaidUsd.usdt);
  assert.equal(check.lif, liquidationIncentiveFactor(0.915));
  const ev4 = rows.filter((r) => r.event_id === 'EV-4');
  assert.equal(ev4.filter((r) => r.bound === 'none').length, 149);
  assert.equal(ev4.filter((r) => r.bound === 'worst').length, 149);
  assert.equal(rows.filter((r) => r.event_id === 'EV-4s').length, 149);
  const obs = ev4.filter((r) => r.bound === 'none');
  assert.ok(obs.every((r) => r.proxy === 'none' && r.salr_bps !== null && r.holding_days_median !== null));
  assert.equal(obs.filter((r) => r.n_calls > 0).length, 20);
  assert.ok(Math.abs(obs.reduce((a, r) => a + r.exposed_usd, 0) - repaid) < 1e-3);
  assert.ok(ev4.filter((r) => r.bound === 'worst').every((r) => r.proxy === 'bound_worst'));
  assert.equal(incumbent.salr['EV-4'].size, 149);
  assert.equal(new Set(rows.map((r) => r.replay_id)).size, rows.length);
});

test('Pendle sell wall: a slippage at t0; a refused swap while the pool sat at its PT cap (MarketProportionTooHigh)', () => {
  const s = pendleSaleModel(inputs, 'EV-4');
  const d = s.discount(B0, 100_000);
  assert.ok(d !== null && d > 0 && d < 0.05, `${d}`);
  assert.equal(s.discount(25_829_931, 21_200), null);
  assert.equal(s.refused, 1);
  const syn = pendleSaleModel(inputs, 'EV-4s');
  assert.ok((syn.discount(B0, 100_000) ?? -1) >= 0);
});

test('runMembraneCells: one row per member × latency × rate scenario on bbqUSDC; USDT clusters labeled venue_proxy', () => {
  const pick = (pred: (id: string) => boolean) => inputs.subjects.find((s) => pred(s.row.cluster_id))!.row.cluster_id;
  const usdc = pick((id) => id.includes('/USDC/') && id.includes('/d0-1pp/'));
  const usdt = pick((id) => id.includes('/USDT/'));
  const small = { ...inputs, subjects: inputs.subjects.filter((s) => s.row.cluster_id === usdc || s.row.cluster_id === usdt) };
  const base: CellSpec = { block: 'test', event: 'EV-4', oracle: 'incumbent', cls: NO_DELAY_96, ltvMap: 'same_buffer', leg: 'master',
    policy: 'baseline', size: { size: '1x', rank: 'only' }, fill: 'back', tm: 'TM-unbound', rates: RATE_VARIANTS.master, kFirst: [12, 600], kExp: [3600] };
  const cells: CellSpec[] = [base, { ...base, ltvMap: 'same_ltv', cls: E4_CLASS_POINTS[0]! }, { ...base, leg: 'carry', rates: RATE_VARIANTS.carry, kFirst: [12] }];
  const out = runMembraneCells(small, incumbent, cells);
  const n = small.subjects.length;
  const feasibleSameLtv = small.subjects.filter((s) => s.row.ltv <= 0.88).length;
  const expected = n * 2 * 5 + (feasibleSameLtv * 2 + (n - feasibleSameLtv)) * 5 + n * 1 * 6;
  // one row per member × latency × rate on the bound = none / best side; a paired group adds its bound = worst twin rows
  assert.equal(out.rows.filter((r) => r.bound !== 'worst').length, expected);
  assert.equal(out.rows.filter((r) => r.bound === 'worst').length, out.rows.filter((r) => r.bound === 'best').length);
  assert.equal(new Set(out.rows.map((r) => r.replay_id)).size, out.rows.length);
  for (const r of out.rows) {
    assert.equal(r.venue_id, E4_MEMBRANE_VENUE_ID);
    assert.equal(r.venue_proxy, r.cluster_id === usdt);
    assert.equal(r.p_over_d, 1);
    if (r.infeasible) { assert.equal(r.salr_bps, null); continue; }
    assert.ok(r.salr_bps !== null && r.calm_gap_bps_yr !== null && r.holding_days_median !== null);
    assert.equal(r.bond_required_usd === null, r.return_leg === 'master');
    if (r.n_calls > 0 && r.bound !== 'worst') assert.equal(r.cured, true, 'bbqUSDC never binds a 1x request');
    // spec §7.1: the carry bridge rule (bound_worst) is an input of every row that writes bridge_required_usd (audit 0.2.0 R2)
    if (r.bridge_required_usd !== null) assert.equal(r.proxy, 'bound_worst');
    assert.ok(out.delta.has(r.replay_id));
  }
  // d0-1pp loopers breach at same_buffer, M = 0.96 on the observed dip.
  assert.ok(out.rows.some((r) => r.cluster_id === usdc && r.ltv_map === 'same_buffer' && r.n_calls > 0));
  assert.ok(out.stats.engineRuns > 0 && out.stats.cells > 0);
  // One engine run per (member, latency): every rate scenario of a run shares its outcome.
  const byRun = new Map<string, Set<string>>();
  for (const r of out.rows.filter((x) => !x.infeasible && x.return_leg === 'master' && x.ltv_map === 'same_buffer')) {
    const k = `${r.size_usd}|${r.k_first_s}|${r.bound}`;
    const s = byRun.get(k) ?? new Set();
    s.add(`${r.n_calls}|${r.recalled_usd}|${r.exposed_usd}`);
    byRun.set(k, s);
  }
  assert.ok([...byRun.values()].every((s) => s.size === 1));
});

test('transmuter_state: TM-unbound plus the TM-launch-1 / TM-launch-10 reference rows; venues: bbqUSDC is Membrane-reachable', () => {
  const rows = transmuterRows(B0, T0);
  assert.deepEqual(rows.map((r) => r.scenario), ['TM-unbound', 'TM-launch-1', 'TM-launch-10']);
  assert.equal(rows[0]!.transmuter_cdt, null);
  assert.ok(rows[2]!.transmuter_cdt! > rows[1]!.transmuter_cdt!);
  assert.ok(Math.abs(rows[1]!.transmuter_cdt! - BASE_CAP_USD) / BASE_CAP_USD < 2, 'k·Σ scale');
  const v = e4VenueRows(inputs);
  const bbq = v.find((x) => x.venue_id === E4_MEMBRANE_VENUE_ID);
  assert.ok(bbq && bbq.membrane_reachable);
  assert.ok(v.filter((x) => x.venue_id === E4_MARKET_VENUE.usdc).every((x) => !x.membrane_reachable));
});

test('audit 0.2.0 R3: a group that reads the walk past the pull end is written on both sides (held = best, zero = worst)', () => {
  const id = inputs.subjects.find((s) => s.row.cluster_id.includes('/USDC/') && s.row.cluster_id.includes('/d0-1pp/'))!.row.cluster_id;
  const small = { ...inputs, subjects: inputs.subjects.filter((s) => s.row.cluster_id === id) };
  const spec: CellSpec = { block: 'test', event: 'EV-4s', oracle: 'incumbent', cls: NO_DELAY_96, ltvMap: 'same_buffer', leg: 'master',
    policy: 'baseline', size: { size: '1x', rank: 'only' }, fill: 'back', tm: 'TM-unbound', rates: [RATE_VARIANTS.master[0]!], kFirst: [600], kExp: [3600] };
  const out = runMembraneCells(small, incumbent, [spec]);
  const best = out.rows.filter((r) => r.bound === 'best');
  const worst = out.rows.filter((r) => r.bound === 'worst');
  assert.ok(out.stats.heldLiquidityRuns > 0 && out.stats.pairedGroups === 1 && out.stats.worstRuns === out.stats.engineRuns);
  assert.equal(out.rows.filter((r) => r.bound === 'none').length, 0);
  assert.equal(best.length, worst.length);
  assert.ok(best.length > 0);
  // the best side reads the held walk (bound_best); the worst side reads Λ = 0 after t0 + 600 (bound_worst). A member that
  // called before t0 + 600 read neither and keeps its other inputs' proxy on both sides.
  assert.ok(best.some((r) => r.proxy === 'bound_best') && worst.some((r) => r.proxy === 'bound_worst'));
  assert.ok(worst.every((r) => r.proxy !== 'bound_best'));
  // a distinct cell per side (bound is part of cell_key, spec §7.1)
  assert.equal(new Set(best.map((r) => r.cell_key)).size + new Set(worst.map((r) => r.cell_key)).size, new Set(out.rows.map((r) => r.cell_key)).size);
  // the worst side can only recall less
  const w = new Map(worst.map((r) => [`${r.size_usd}|${r.k_first_s}`, r]));
  for (const r of best) assert.ok(w.get(`${r.size_usd}|${r.k_first_s}`)!.recalled_usd <= r.recalled_usd + 1e-6);
  // R14: the sale labels count only engine runs that read the sale model
  assert.equal(out.labelCounts.get('sale:pendle_amm') ?? 0, out.stats.saleReadRuns);
});

test('audit 0.2.0 R10: venue_proxy is per member and every member of a cluster shares one holding_days_median', () => {
  const out = runMembraneCells(inputs, incumbent, [{ block: 'test', event: 'EV-4', oracle: 'incumbent', cls: NO_DELAY_96, ltvMap: 'same_buffer',
    leg: 'master', policy: 'baseline', size: { size: '1x', rank: 'only' }, fill: 'back', tm: 'TM-unbound', rates: [RATE_VARIANTS.master[0]!], kFirst: [12], kExp: [3600] }]);
  const marketOf = new Map(inputs.subjects.map((s) => [s.equityUsd, s.market]));
  const byCluster = new Map<string, Set<number | null>>();
  for (const r of out.rows) {
    const s = byCluster.get(r.cluster_id) ?? new Set();
    s.add(r.holding_days_median);
    byCluster.set(r.cluster_id, s);
  }
  for (const s of byCluster.values()) assert.equal(s.size, 1);
  // a merged cluster with members of both markets: USDC members keep venue_proxy false, USDT members true
  const merged = [...new Set(inputs.subjects.map((s) => s.row.cluster_id))].find((id) => new Set(inputs.subjects.filter((s) => s.row.cluster_id === id).map((s) => s.market)).size === 2);
  assert.ok(merged, 'a cluster with USDC and USDT members exists');
  const m = inputs.subjects.filter((s) => s.row.cluster_id === merged);
  const vp = new Map(out.rows.filter((r) => r.cluster_id === merged).map((r) => [r.size_usd, r.venue_proxy]));
  for (const s of m) {
    const cp = membraneCounterpart(s.row.lltv_or_lt, s.row.ltv, s.equityUsd, 'same_buffer', 0.96);
    assert.equal(vp.get(Math.max(0, cp.D)), s.market === 'usdt', `${s.key}`);
  }
  assert.ok(marketOf.size > 0);
});

test('recall_to_B (OQ-18 owner direction, not built) runs beside baseline in every release block that has baseline; recall_to_cure in the policies block', () => {
  for (const b of RELEASE_GRID) {
    if (b.policies.includes('baseline')) assert.ok(b.policies.includes('recall_to_B'), `${b.id} has baseline but not recall_to_B`);
  }
  const cells = expandGrid(RELEASE_GRID);
  const toB = new Map(cells.filter((c) => c.policy === 'recall_to_B').map((c) => [cellSpecKey({ ...c, policy: 'baseline' }), c]));
  const base = cells.filter((c) => c.policy === 'baseline');
  assert.ok(base.length > 0);
  assert.equal(toB.size, base.length, 'one recall_to_B spec per baseline spec');
  for (const c of base) {
    const t = toB.get(cellSpecKey(c));
    assert.ok(t, `no recall_to_B twin for ${cellSpecKey(c)}`);
    // the twin differs only in its policy: same rates, latencies, block and pairing family
    assert.deepEqual([t.rates.map(variantKey), t.kFirst, t.kExp, t.block], [c.rates.map(variantKey), c.kFirst, c.kExp, c.block]);
    assert.equal(pairingFamilyKey(t), pairingFamilyKey(c));
  }
  // every class, both legs, every oracle (core), TM-launch, fill bounds and the 10x serve ranks carry recall_to_B
  for (const r of ['first', 'median', 'last'] as const) assert.ok([...toB.values()].some((c) => c.size.size === '10x' && c.size.rank === r));
  for (const o of E4_ORACLES) assert.ok([...toB.values()].some((c) => c.oracle === o));
  assert.ok([...toB.values()].some((c) => c.leg === 'carry') && [...toB.values()].some((c) => c.tm === 'TM-launch-10'));
  const cure = cells.filter((c) => c.policy === 'recall_to_cure');
  assert.equal(cure.length, 2 * E4_CLASS_POINTS.length * 2 * 2, 'recall_to_cure: both events, every class, both maps, both legs');
  assert.ok(cure.every((c) => c.oracle === 'incumbent' && c.size.size === '1x' && c.fill === 'back' && c.tm === 'TM-unbound'));
  // other policies keep their own pairing family
  const f1 = cells.find((c) => c.policy === 'restore_to_M_nodelay')!;
  assert.notEqual(pairingFamilyKey(f1), pairingFamilyKey({ ...f1, policy: 'baseline' }));
});

test('recall_to_B rows join their baseline twin on cell_key: one bound pairing per family, a sibling-paired worst twin equals its best side', () => {
  const id = inputs.subjects.find((s) => s.row.cluster_id.includes('/USDC/') && s.row.cluster_id.includes('/d0-1pp/'))!.row.cluster_id;
  const small = { ...inputs, subjects: inputs.subjects.filter((s) => s.row.cluster_id === id) };
  const mk = (event: 'EV-4' | 'EV-4s', policy: 'baseline' | 'recall_to_B'): CellSpec => ({ block: 'test', event, oracle: 'incumbent', cls: NO_DELAY_96,
    ltvMap: 'same_buffer', leg: 'master', policy, size: { size: '1x', rank: 'only' }, fill: 'back', tm: 'TM-unbound',
    rates: [RATE_VARIANTS.master[0]!], kFirst: [12, 600], kExp: [3600] });
  const out = runMembraneCells(small, incumbent, [mk('EV-4', 'baseline'), mk('EV-4', 'recall_to_B'), mk('EV-4s', 'baseline'), mk('EV-4s', 'recall_to_B')]);
  const base = out.rows.filter((r) => r.policy_scenario === 'baseline');
  const toB = out.rows.filter((r) => r.policy_scenario === 'recall_to_B');
  assert.equal(base.length, toB.length);
  const baseCells = new Set(base.map((r) => r.cell_key));
  for (const r of toB) {
    const twinCell = cellKeyHash(cellDimsOfRow({ ...r, policy_scenario: 'baseline' }));
    assert.ok(baseCells.has(twinCell), `recall_to_B row ${r.replay_id} has no baseline cell with the same key but policy`);
    assert.equal(cellKeyHash(cellDimsOfRow(r)), r.cell_key);
  }
  // the bound of a baseline row and its twin agree (per event): the family shares one pairing decision
  for (const ev of ['EV-4', 'EV-4s'] as const) {
    const b = new Set(base.filter((r) => r.event_id === ev).map((r) => r.bound));
    const t = new Set(toB.filter((r) => r.event_id === ev).map((r) => r.bound));
    assert.deepEqual([...b].sort(), [...t].sort(), ev);
  }
  // a group paired only by its sibling read neither input: its worst-side rows equal its best side on every outcome column
  const sib = Object.values(out.stats.siblingPairedGroups).reduce((a, x) => a + x, 0);
  // the sibling-paired cells (MANIFEST validations.recall_ask.sibling_paired_cells) are paired cells, and every call row in
  // them carries the 'sibling' diagnostic
  for (const r of out.rows.filter((x) => out.siblingPairedCells.has(x.cell_key))) {
    assert.notEqual(r.bound, 'none');
    if (r.n_calls > 0) assert.equal(out.diag.get(r.replay_id)!.pairedBy, 'sibling');
  }
  assert.equal(sib > 0, out.siblingPairedCells.size > 0);
  const own = Object.values(out.stats.ownPairedGroups).reduce((a, x) => a + x, 0);
  assert.equal(sib + own, out.stats.pairedGroups);
  for (const r of out.rows.filter((x) => x.bound === 'worst' && x.n_calls > 0)) {
    const d = out.diag.get(r.replay_id)!;
    assert.ok(d, 'every call row carries its run diagnostic');
    if (d.pairedBy !== 'sibling') continue;
    const best = out.rows.find((x) => x.bound === 'best' && x.policy_scenario === r.policy_scenario && x.event_id === r.event_id && x.size_usd === r.size_usd && x.k_first_s === r.k_first_s)!;
    for (const k of ['n_calls', 'cured', 'recalled_usd', 'exposed_usd', 'keeper_fee_usd', 'landing_ltv'] as const) assert.equal(r[k], best[k], k);
  }
  // recall_to_B asks less: on every pair with a call, the first ask is D − B·C at the call (diag) and recalls no more than baseline
  const key = (r: typeof base[number]): string => `${r.event_id}|${r.size_usd}|${r.k_first_s}|${r.bound}`;
  const bOf = new Map(base.map((r) => [key(r), r]));
  let calls = 0;
  for (const r of toB.filter((x) => x.n_calls > 0)) {
    const b = bOf.get(key(r))!;
    const d = out.diag.get(r.replay_id)!;
    const L = d.firstLtvPre!;
    close(d.firstAskUsd!, r.size_usd - 0.93 * (r.size_usd / L), 1e-6 * r.size_usd, 'first ask = D − B·C');
    if (b.n_calls > 0 && d.episodes.length === 1) assert.ok(r.recalled_usd <= b.recalled_usd + 1e-6);
    calls++;
  }
  assert.ok(calls > 0);
});
