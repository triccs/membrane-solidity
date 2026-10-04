// RESULTS.md: a short, blunt summary of the release, rendered from the rows the build just wrote (no hand-typed numbers;
// the only fixed text is wording and the 0.1.0 → 0.2.0 proxy ledger, whose figures are also read from the rows).

import type { ExitCurveRow, HypothesisRow, Proxy, ReplayRow } from '../schema.ts';
import type { Manifest } from './build.ts';
import type { E4Inputs, E4MembraneOutput, IncumbentOut } from './e4.ts';
import type { E3IncumbentOut, E3Inputs, E3MembraneOutput } from './e3.ts';
import { E3_AAVE_USDC_VENUE, E3_STEAK_VENUE } from './e3.ts';
import type { E1Output } from './e1.ts';
import type { CellAggregate } from './score.ts';
import { CLASS_POINTS, E4_POLICIES } from './grid.ts';
import { E4_ORACLES } from './paths.ts';
import { BORROW_LTV_GAP, LIQ_DEBT_MINIMUM_DEPLOY, TM_USAGE_FEE_DEPLOY, DV_BUFFER_BPS, DV_BUFFER_CDT_SHARE, PROBE_HAIRCUT } from '../membrane/params.ts';
import { e3UsdeRange } from './e3.ts';
import { PROXY_SIDES_MIXED } from './membraneRun.ts';

const PROXY_SIDES_MIXED_LABEL = PROXY_SIDES_MIXED;
import { median } from '../sources/util.ts';
import { loadChainTable } from '../sources/chain.ts';
import { E3_CHAIN_ANCHORS } from '../sources/events.ts';

export interface ResultsContext {
  manifest: Manifest;
  replays: readonly ReplayRow[];
  hyps: readonly HypothesisRow[];
  aggs: ReadonlyMap<string, CellAggregate>;
  exitCurves: readonly ExitCurveRow[];
  oracleGaps: { event: string; oracle: string; rel: number; ts: number | null; unpriceable: number; proxy: Proxy }[];
  e4: { inputs: E4Inputs; membrane: E4MembraneOutput; incumbent: IncumbentOut };
  e3: { inputs: E3Inputs; membrane: E3MembraneOutput; incumbent: E3IncumbentOut; drift: number };
  e1: E1Output;
}

// ---------------------------------------------------------------------------------------------------------------
// formatting
// ---------------------------------------------------------------------------------------------------------------

export function usd(x: number | null): string {
  if (x === null || !Number.isFinite(x)) return 'n/a';
  const a = Math.abs(x);
  const s = x < 0 ? '−' : '';
  if (a >= 1e9) return `${s}$${(a / 1e9).toFixed(2)}B`;
  if (a >= 1e6) return `${s}$${(a / 1e6).toFixed(2)}M`;
  if (a >= 1e4) return `${s}$${(a / 1e3).toFixed(1)}K`;
  return `${s}$${a.toFixed(0)}`;
}
function pct(x: number | null, d = 1): string {
  return x === null || !Number.isFinite(x) ? 'n/a' : `${(x * 100).toFixed(d)}%`;
}
/** Signed percent with a typographic minus (matches bps()). */
function spct(x: number | null, d = 1): string {
  return x === null || !Number.isFinite(x) ? 'n/a' : `${x >= 0 ? '+' : '−'}${Math.abs(x * 100).toFixed(d)}%`;
}
/** One row per engine run: master MR-CODE and carry MR-CARRY ov0 (the other rate rows repeat the same run, audit 0.2.0 R7). */
function oneRate(r: ReplayRow): boolean {
  return r.rate_scenario === 'MR-CODE' || (r.rate_scenario === 'MR-CARRY' && r.ov_scenario === 'ov0');
}
/**
 * What the EV-3 Membrane calls did, one row per engine run (feasible rows; bound = none / best, with the worst-side twins
 * counted from the rows given): runs, rows, members, cures, sales and the worst side.
 */
function e3CallText(all: ReplayRow[], worst: ReplayRow[]): string {
  const calls = all.filter((r) => r.n_calls > 0);
  if (calls.length === 0) return '';
  const runs = calls.filter(oneRate);
  const members = new Set(calls.map((r) => `${r.cluster_id}|${r.size_usd}|${r.ltv}`)).size;
  const cells = [...new Set(calls.map((r) => `${r.window_class} ${r.m_value} ${r.ltv_map}`))].join(', ');
  const margins = calls.map((r) => ((r.m_value as number) - r.ltv) * 100);
  const lo = Math.min(...margins).toFixed(3);
  const hi = Math.max(...margins).toFixed(3);
  const land = runs.filter((r) => r.landing_ltv !== null).map((r) => r.landing_ltv as number);
  const wRuns = worst.filter((r) => r.n_calls > 0 && oneRate(r));
  return `${runs.length} engine runs call (${calls.length} rows over rate scenarios), from ${members} members in ${cells} that start ${lo === hi ? lo : `${lo}–${hi}`} pp below M; ` +
    `${runs.filter((r) => r.cured).length} of ${runs.length} cure and ${runs.filter((r) => r.exposed_usd > 0).length} sell collateral (X = ${usd(sum(runs.map((r) => r.exposed_usd)))}), ` +
    `fees median ${usd(med(runs.map(fees)))} per run, landing LTV median ${land.length ? (med(land) as number).toFixed(4) : 'n/a'}; ` +
    (wRuns.length ? `on the worst side ${wRuns.filter((r) => r.cured).length} of ${wRuns.length} cure. ` : 'no call read a held venue value or the sale model, so no worst side is written. ');
}
function bps(x: number | null, d = 0): string {
  return x === null || !Number.isFinite(x) ? 'n/a' : `${x >= 0 ? '+' : '−'}${Math.abs(x).toFixed(d)} bps`;
}
function med(xs: number[]): number | null { return median(xs); }
function range(xs: number[]): string {
  if (xs.length === 0) return 'n/a';
  return `${usd(med(xs))} (${usd(Math.min(...xs))}–${usd(Math.max(...xs))})`;
}
function sum(xs: number[]): number { return xs.reduce((a, b) => a + b, 0); }
function memberKey(r: ReplayRow): string { return `${r.size_usd}|${r.ltv}`; }
function fees(r: ReplayRow): number { return r.keeper_fee_usd + r.stipend_usd + r.protocol_fee_usd; }
function table(head: string[], rows: (string | number)[][]): string {
  return [`| ${head.join(' | ')} |`, `| ${head.map(() => '---').join(' | ')} |`, ...rows.map((r) => `| ${r.join(' | ')} |`)].join('\n');
}
function q(xs: number[], p: number): number | null {
  if (xs.length === 0) return null;
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.max(0, Math.round(p * (s.length - 1))))]!;
}

type Sel = Partial<Pick<ReplayRow, 'event_id' | 'oracle_id' | 'window_class' | 'm_value' | 'ltv_map' | 'return_leg' |
  'policy_scenario' | 'size_line' | 'serve_rank' | 'bound' | 'protocol' | 'mechanism' | 'rate_scenario' | 'ov_scenario' |
  'tm_scenario' | 'fill_rule' | 'venue_id'>>;
/**
 * Rows matching `s`. Without an explicit `bound`, the bound = worst rows (the worst side of a paired input, spec §7.1)
 * are left out, so every count is one row per run on the bound = none / best side; ask for bound: 'worst' to read them.
 */
function sel(rows: readonly ReplayRow[], s: Sel): ReplayRow[] {
  const ks = Object.keys(s) as (keyof Sel)[];
  const keepWorst = 'bound' in s;
  return rows.filter((r) => (keepWorst || r.bound !== 'worst') && ks.every((k) => r[k] === s[k]));
}
/** The worst-side twin of a best-side row (same replay but bound = worst), keyed by everything but the bound. */
function twinKey(r: ReplayRow): string {
  return [r.event_id, r.cluster_id, r.oracle_id, r.window_class, r.m_value, r.ltv_map, r.return_leg, r.policy_scenario, r.size_line,
    r.serve_rank, r.rate_scenario, r.ov_scenario, r.stress_scenario, r.bond_scenario, r.tm_scenario, r.fill_rule, r.venue_id, r.size_usd, r.ltv,
    r.k_first_s, r.k_exp_s].join('|');
}
/** L₀ > B (spec §11 step 3): the counterpart starts above B = M − 3pp, feasible on master only because B limits no borrowing (OQ-16). */
function aboveB(r: ReplayRow): boolean {
  return r.m_value !== null && !r.infeasible && r.ltv > r.m_value - BORROW_LTV_GAP + 1e-12;
}
/** Two USD amounts equal to a micro-dollar (scenario runs repeat the same arithmetic in a different order). */
function sameUsd(a: number, b: number): boolean {
  return Math.abs(a - b) <= 1e-6;
}

function pairKey(r: ReplayRow): string {
  return [r.event_id, r.oracle_id, r.window_class, r.m_value, r.ltv_map, r.size_usd, r.ltv, r.k_first_s, r.k_exp_s, r.venue_id].join('|');
}
const E4_REF: Sel = { protocol: 'membrane', oracle_id: 'incumbent', return_leg: 'master', policy_scenario: 'baseline', size_line: '1x',
  rate_scenario: 'MR-CODE', tm_scenario: 'TM-unbound', fill_rule: 'back' };

// ---------------------------------------------------------------------------------------------------------------
// sections
// ---------------------------------------------------------------------------------------------------------------

/** Length of the EV-3 window in days (one decimal). */
function days(ctx: ResultsContext): string {
  return ((ctx.e3.inputs.endTs - ctx.e3.inputs.startTs) / 86_400).toFixed(1);
}

function header(ctx: ResultsContext): string {
  const m = ctx.manifest;
  const ch = m.inputs.chain;
  const evs = (['e4', 'e3', 'e1'] as const).map((e) => `\`data/chain/${e}\` (${ch[e]!.tables} tables, ${ch[e]!.rows.toLocaleString('en-US')} rows, pulled ${ch[e]!.created_at.min.slice(0, 10)}, canonical-hash mismatches ${ch[e]!.canonical_mismatches})`);
  return [
    `# Recall Coverage Dataset — results, release ${m.release}`,
    '',
    `Built ${new Date(m.build_ts * 1000).toISOString()} (${m.build_ts_source}) by \`${m.generator}\` from committed inputs only, with no RPC call: ` +
      `${evs.join(', ')}, and the pinned membrane-app census \`${(m.inputs.offline['membrane-app']!.commit ?? '?').slice(0, 8)}\` (E1). ` +
      `Code basis: master \`${m.code_bases.master.slice(0, 8)}\`; carry lines add the Carry \`236cdf97\` return leg, bonds and rates ` +
      '(master `32056e97` liquidation with the Carry `236cdf97` return leg; not one system on any branch yet). ' +
      `Spec: \`${m.spec}\`. Every number below is recomputed from the written rows by \`src/replay/results.ts\`. ` +
      `Wallets are salted hashes with salt source \`${m.wallet_hash_salt.source}\`${m.wallet_hash_salt.publishable ? '' : ' (NOT publishable)'}.`,
  ].join('\n');
}

function contents(ctx: ResultsContext): string {
  const m = ctx.manifest;
  const rows = Object.entries(m.tables).map(([k, t]) => [k, t.rows, t.files.map((f) => `\`${f.path}\``).join(', ') + (t.dropped_jsonl ? ' (JSONL dropped: > 4 MiB)' : '')]);
  const st = m.stats as { e4: Record<string, number>; e3: Record<string, number> };
  return [
    '## What the dataset contains',
    '',
    table(['table', 'rows', 'files'], rows),
    '',
    `- **E4:** ${ctx.e4.inputs.subjects.length} Morpho PT-reUSD-10DEC2026 loopers (debt ≥ $1,000) at block 25,829,822, in ${ctx.e4.inputs.clusters.length} clusters; ` +
      `${ctx.e4.inputs.excluded} smaller positions excluded. ${ctx.e4.incumbent.rows.length} incumbent rows, ${ctx.e4.membrane.rows.length} Membrane rows in ${st.e4.cells} cells ` +
      `(${st.e4.engineRuns} engine runs; the others never breach on their oracle path).`,
    `- **E3:** ${ctx.e3.inputs.subjects.length} pure USD loops on Aave v3 Core (USD-family collateral only) in ${ctx.e3.inputs.clusters.length} clusters; ` +
      `${ctx.e3.inputs.mixed} accounts that also post volatile collateral are listed, not scored. ${ctx.e3.incumbent.rows.length} incumbent rows, ${ctx.e3.membrane.rows.length} Membrane rows in ${st.e3.cells} cells.`,
    `- **E1:** ${ctx.e1.replays.length} rows: every census account (${ctx.e1.runRows.length}) under mechanism = spec and census_compat.`,
    `- **Grid:** \`${m.grid.name}\` (${m.grid.cell_specs} E4 run specs, ${m.grid.e3_cell_specs} E3 run specs; blocks in MANIFEST.json \`grid\`). One engine run writes one row per rate scenario. ` +
      '`--grid=full` runs the factorial.',
  ].join('\n');
}

function changedSection(ctx: ResultsContext): string {
  const e4 = ctx.e4.inputs;
  const v = ctx.manifest.validations as Record<string, Record<string, unknown>>;
  const pv = v.e4_paths as unknown as { incumbentModel: { points: number; maxRelErr: number }; twap900VsObserve: { maxAbsLnErr: number }; rateVsReadState: { points: number } };
  const walkMin = Math.min(...e4.walk.rows.map((r) => r.startLiquidity));
  const walkMax = Math.max(...e4.walk.rows.map((r) => r.startLiquidity));
  const held = ctx.e4.membrane.stats.heldLiquidityRuns;
  return [
    '## What changed from 0.1.0 (proxies retired and kept)',
    '',
    table(['0.1.0 input', '0.2.0'], [
      ['E4 positions from Wamia\'s API fixture', `retired: \`positions_t0\` (Σ borrow shares = market totals in both markets); ${e4.subjects.length} loopers, the same count`],
      ['venue liquidity: best/worst pair (venue pays all / nothing)', `retired inside the pull: bbqUSDC's queue walk at every block t0 − 300 … t0 + 600 ($${(walkMin / 1e6).toFixed(2)}M–$${(walkMax / 1e6).toFixed(2)}M, stored totals, not accrued) under the §6.3 fill bound of each cell; ` +
        `kept after t0 + 600 as a pair (read by ${held} engine runs): bound = best holds the last walk, bound = worst pays nothing (${ctx.e4.membrane.stats.worstRuns} worst-side runs)`],
      ['venue_proxy: the Morpho market stood in for its MetaMorpho vault', 'retired for USDC loopers (bbqUSDC resolved); kept for USDT loopers (no USDT DV, B3: substituted onto bbqUSDC, venue_proxy = true)'],
      ['PT sale: constant 50 bps discount', 'retired: Pendle AMM closed form at the call block (AMM only → bound_worst); the SY → USDC leg at NAV on the bound = best side and sold on the Curve reUSD/USDC pool on the bound = worst side'],
      ['incumbent EV-4: rule upper bound', 'retired: observed per-transaction Liquidate logs (bound = none); the rule line is kept as its own bound = worst cells'],
      ['Pendle state held after t0 + 51 min', `retired: every UpdateImpliedRate log through t0 + 7 d; the rate path matches the pulled readState at ${pv.rateVsReadState.points} blocks exactly`],
      ['3,600 s TWAPs read a flat pre-t0 rate', `retired: the rate logs since market creation; model TWAP900 vs observe() max |Δln| ${pv.twap900VsObserve.maxAbsLnErr.toExponential(1)}`],
      ['incumbent oracle: modeled', `retired on EV-4: the observed oracle price() at every tick (the model matches it to ${pv.incumbentModel.maxRelErr.toExponential(1)} relative at ${pv.incumbentModel.points} ticks); EV-4s keeps the model`],
      ['capped_discount cap: placeholder', `retired: the calm-window cap from the rate logs (max ${pct(e4.paths.caps.max, 3)}, p99 ${pct(e4.paths.caps.p99, 3)} APY per hour); kept bound_worst (no swap-size filter)`],
      ['underlying flat at $1', 'retired on EV-4: 3,600 s TWAP of Curve reUSD market/NAV; kept on EV-4s (the scenario holds it)'],
      ['incumbent debt accrual: none', 'retired: the markets\' borrow rate path'],
      ['SALR, calm gap, holding days: null', 'computed (E4 and E3); E3 holding days are not pulled (null)'],
      ['EV-3: not run', `run: ${days(ctx)}-day window, Aave Core USDC per state-changing block, steakUSDC hourly; membrane_core on the pulled USDe Curve TWAP and vault rates (every 25 blocks)`],
      ['exit_curves: not written', `written: ${ctx.exitCurves.length} rows (Morpho markets, MetaMorpho vaults, Aave reserves, Pendle, Curve)`],
      ['transmuter_state: TM-unbound only', 'TM-launch-1 and TM-launch-10 rows and cells added'],
      ['event windows: spec estimates', 'chain-resolved (EV-1 clock times, EV-3 start and fallback end, EV-4 and EV-4s ends)'],
    ]),
  ].join('\n');
}

function bluntSummary(ctx: ResultsContext): string[] {
  const rows = ctx.replays;
  const c = ctx.e4.incumbent.check;
  const e4m = sel(rows, { ...E4_REF, event_id: 'EV-4' }).filter((r) => !r.infeasible);
  const calls = e4m.filter((r) => r.n_calls > 0);
  const anyE4 = sel(rows, { protocol: 'membrane', event_id: 'EV-4', fill_rule: 'back', tm_scenario: 'TM-unbound', policy_scenario: 'baseline', size_line: '1x' })
    .filter((r) => !r.infeasible && r.n_calls > 0 && oneRate(r));
  const anyE4Worst = sel(rows, { protocol: 'membrane', event_id: 'EV-4', fill_rule: 'back', tm_scenario: 'TM-unbound', policy_scenario: 'baseline', size_line: '1x', bound: 'worst' })
    .filter((r) => !r.infeasible && r.n_calls > 0 && oneRate(r));
  const pairedBest = anyE4.filter((r) => r.bound === 'best');
  const e3 = sel(rows, { protocol: 'membrane', event_id: 'EV-3' }).filter((r) => !r.infeasible);
  const e3inc = sel(rows, { protocol: 'aave', event_id: 'EV-3' });
  const hv = ctx.hyps.filter((h) => h.change !== 'census_compat' && h.change !== 'spec');
  const cnt = (ev: string, v: string): number => hv.filter((h) => h.hyp_id.startsWith(`${ev}:`) && h.verdict === v).length;
  const e3Seed = sel(e3, { rate_scenario: 'MR-DESIGN-a-seed', ov_scenario: 'ov0', venue_id: E3_AAVE_USDC_VENUE, return_leg: 'master', fill_rule: 'back' });
  const dE3 = e3Seed.map((r) => ctx.e3.membrane.delta.get(r.replay_id)).filter((x): x is number => x !== undefined);
  const s = ctx.e1.summary;
  const g1 = ctx.manifest.validations.gate1 as { conclusion: string[]; verdicts: { literal: { rowsPass: number; rows: number; gate: string }; envelope: { rowsPass: number; rows: number; gate: string } } } | null;
  const ev4Obs = sel(rows, { protocol: 'morpho', event_id: 'EV-4', bound: 'none' });
  const landing = calls.filter((r) => r.landing_ltv !== null).map((r) => r.landing_ltv as number);
  const memFeas = sel(rows, { protocol: 'membrane' }).filter((r) => !r.infeasible && r.m_value !== null && r.event_id !== 'EV-1');
  const memAbove = memFeas.filter(aboveB);
  const ur = e3UsdeRange(ctx.e3.inputs);
  const e3Calls = e3.filter((r) => r.n_calls > 0);
  const e3Worst = sel(rows, { protocol: 'membrane', event_id: 'EV-3', bound: 'worst' }).filter((r) => !r.infeasible);
  const mixed = ctx.manifest.label_counts[PROXY_SIDES_MIXED_LABEL] ?? 0;
  return [
    `- **E4, incumbent (observed on chain):** ${c.observedLiquidated} borrower-market pairs liquidated, all of them loopers, in ${c.logs} Liquidate logs: ` +
      `${usd(c.observedRepaidUsd.usdc + c.observedRepaidUsd.usdt)} repaid (USDC ${usd(c.observedRepaidUsd.usdc)}, USDT ${usd(c.observedRepaidUsd.usdt)}), ` +
      `${usd(c.observedIncentiveUsd)} lost to the liquidation incentive, ${usd(c.observedBadDebtUsd)} bad debt. The incumbent rule (full close at the first HF < 1) ` +
      `liquidates the same ${c.both} and repays ${usd(c.ruleRepaidUsd.usdc + c.ruleRepaidUsd.usdt)}, an upper bound. Median looper SALR over EV-4: ${bps(med(ev4Obs.map((r) => r.salr_bps as number)))}.`,
    (() => {
      const walkMin = Math.min(...ctx.e4.inputs.walk.rows.map((r) => r.startLiquidity));
      const e4mem = sel(rows, { protocol: 'membrane' }).filter((r) => r.event_id === 'EV-4' || r.event_id === 'EV-4s');
      let maxRec = 0;
      for (const r of e4mem) if (r.size_line === '1x') maxRec = Math.max(maxRec, r.recalled_usd + r.transmuter_fee_usd);
      return `- **E4, Membrane on real liquidity (master \`${ctx.manifest.code_bases.master.slice(0, 8)}\`; recall runs CuratorVault → DeploymentVault → bbqUSDC, the external venue):** ` +
        `bbqUSDC's queue walk held ${usd(walkMin)} or more at every pulled block (t0 − 300 … t0 + 600); ` +
        (maxRec < walkMin ? `the largest 1x recall in any E4 replay is ${usd(maxRec)}, so the venue never bound a 1x request. ` : `the largest 1x recall in any E4 replay is ${usd(maxRec)}, above it. `);
    })() +
      `On the market's own oracle (master, baseline, MR-CODE, 1x, back) ${calls.length} EV-4 replays call and ${calls.filter((r) => r.cured).length} cure; ` +
      `${calls.filter((r) => r.exposed_usd > 0).length} sell collateral (X = ${usd(sum(calls.map((r) => r.exposed_usd)))} sold). A cure still pays the keeper and protocol fee from collateral ` +
      `(median ${usd(med(calls.map(fees)))} per call-replay) and de-levers the position: recall pulls up to the whole debt, landing LTV median ${landing.length ? (med(landing) as number).toFixed(4) : 'n/a'}. ` +
      `Over every oracle, class and leg of the baseline cells, ${anyE4.filter((r) => r.cured).length} of ${anyE4.length} EV-4 call-replays cure (one row per engine run; ` +
      `carry rows: master \`32056e97\` liquidation with the Carry \`236cdf97\` return leg, bonds and rates, not one system on any branch yet). ` +
      `${pairedBest.length} of them read bbqUSDC past the pull end or the sale model; on their worst side (bbqUSDC pays nothing after t0 + 600, the SY leg sold on Curve) ` +
      `${anyE4Worst.filter((r) => r.cured).length} of ${anyE4Worst.length} cure.`,
    `- **E3, incumbent:** ${e3inc.length} pure USD loops on Aave Core (${usd(sum(e3inc.map((r) => r.size_usd)))} of USDC/USDT debt) paid the observed variable rate through the lock ` +
      `(USDC borrow index +${pct(ctx.e3.incumbent.check.borrowGrowth.usdc, 3)}, USDT +${pct(ctx.e3.incumbent.check.borrowGrowth.usdt, 3)} over the window); none reached HF < 1 ` +
      `(lowest ${ctx.e3.incumbent.check.minHf.toFixed(4)}) and no LiquidationCall hit them. Median loop SALR ${bps(med(e3inc.map((r) => r.salr_bps as number)))} over the window.`,
    `- **E3, Membrane:** on the P0 oracle (spec §8.2 membrane_core, bound_best: convertToAssets × the 3,600 s TWAP of USDe on its deepest Curve pool, pulled every 25 blocks; ` +
      `USDT / DAI underlyings at $1; recall runs CuratorVault → DeploymentVault → Aave Core USDC or steakUSDC) the USDe TWAP stayed within ${spct(ur.min - 1, 3)} … ${spct(ur.max - 1, 3)} of its start value. ` +
      (e3Calls.length === 0 ? `0 of ${e3.length} feasible replays call, so on this oracle the E3 result is the spread, not recall. `
        : `Of ${e3.length} feasible replays, ${e3CallText(e3, e3Worst)}`) +
      'The P0 oracle is always safe by spec, so a halt or a deeper DEX price is not tested. ' +
      `Under MR-DESIGN-a-seed (ov0, master, Aave Core USDC venue) the median ΔSALR is ${bps(med(dE3))} over the ${days(ctx)} days.`,
    `- **L₀ > B:** ${memAbove.length} of ${memFeas.length} feasible E4/E3 Membrane replays start above B = M − 3pp: they are feasible only because 93% (B) is not a borrow limit on master; ` +
      'a borrower can borrow up to M and be liquidated on the next accrual tick (OQ-16).',
    `- **Clean-story test:** E4 cells: ${cnt('e4', 'near_miss')} near_miss, ${cnt('e4', 'miss')} miss, ${cnt('e4', 'incomplete')} incomplete; E3 cells: ${cnt('e3', 'near_miss')} near_miss, ` +
      `${cnt('e3', 'miss')} miss, ${cnt('e3', 'incomplete')} incomplete. No cell can pass before the owner signs a one-sentence story: a near_miss is a cell whose Real, Material and Honest tests pass.`,
    `- **E1:** the spec mechanism closes ${usd(s.engineClosedUsd)} where the census closes ${usd(s.censusClosedUsd)} (Δ ${usd(s.deltaClosedUsd)}); the spec rows sell at the oracle value with no slippage ` +
      '(census parity; proxy bound_best). ' +
      (g1 ? `Gate 1 (committed tier) does ${g1.verdicts.literal.gate === 'pass' ? '' : 'NOT '}pass the spec's literal ±0.005 USD rule (${g1.verdicts.literal.rowsPass}/${g1.verdicts.literal.rows} rows pass); ` +
        `it ${g1.verdicts.envelope.gate === 'pass' ? 'passes' : 'fails'} the rounding-envelope rule (${g1.verdicts.envelope.rowsPass}/${g1.verdicts.envelope.rows}). ${g1.conclusion[0] ?? ''}` : 'Gate 1 not run.'),
    `- **Proxy sides:** ${mixed} engine runs have inputs on both proxy sides (e.g. the AMM-only PT sale, bound_worst, with the SY leg at NAV, bound_best); spec §7.1 labels them bound_worst (the highest). ` +
      'Every carry row is bound_worst through bridge_required_usd (the tracked-AUM exposure upper bound).',
  ];
}

function e4Section(ctx: ResultsContext): string {
  const rows = ctx.replays;
  const v = ctx.manifest.validations as Record<string, unknown>;
  const pv = v.e4_paths as { incumbentModel: { points: number; maxRelErr: number }; twap900VsObserve: { points: number; maxAbsLnErr: number }; twap3600VsObserve: { maxAbsLnErr: number }; spotVsPull: { maxRelErr: number } };
  const mf = v.e4_morpho_flow_rebuild as { usdc: { gridRows: number; maxAbsMismatchUsd: number }; usdt: { gridRows: number; maxAbsMismatchUsd: number } };
  const w = v.wamia_vs_chain as Record<string, number | string>;
  const c = ctx.e4.incumbent.check;
  const lines: string[] = ['## E4 (Morpho PT-reUSD oracle dip, Aug 25 2026): EV-4 real path and EV-4s synthetic repricing', ''];
  lines.push(
    `- **Inputs checked:** the market oracle model min(900 s TWAP, 1 − 6%·τ) reproduces the observed price() at all ${pv.incumbentModel.points} EV-4 ticks to ${pv.incumbentModel.maxRelErr.toExponential(1)} relative; ` +
      `the rate path's 900 s / 3,600 s TWAPs match the pulled observe() to ${pv.twap900VsObserve.maxAbsLnErr.toExponential(1)} / ${pv.twap3600VsObserve.maxAbsLnErr.toExponential(1)} in ln rate; ` +
      `the Morpho flow rebuild matches market() liquidity at ${mf.usdc.gridRows} + ${mf.usdt.gridRows} grid blocks to $${Math.max(mf.usdc.maxAbsMismatchUsd, mf.usdt.maxAbsMismatchUsd).toExponential(1)}.` +
      (typeof w.in_both === 'number' ? ` Wamia's fork replay (the 0.1.0 input): ${w.in_both} of its ${w.wamia_loopers} loopers are the chain's; its oracle equals the chain's ` +
        `(≤ ${(w.oracle_agree_rel as number).toExponential(0)}) through block ${w.oracle_agree_through_block} and departs from block ${w.oracle_first_diverging_block} on ` +
        `(max ${pct(w.oracle_max_rel_diff as number, 1)} over ${w.oracle_points_compared} compared blocks: its fork does not carry the PT recovery the chain shows). The chain values are used.` : ''),
    '',
    '### Incumbent: Morpho Blue, LLTV 91.5%',
    '',
    `- **Observed (Liquidate logs):** ${c.logs} logs, ${c.observedLiquidated} borrower-market pairs, ${usd(c.observedRepaidUsd.usdc + c.observedRepaidUsd.usdt)} repaid ` +
      `(USDC ${usd(c.observedRepaidUsd.usdc)}, USDT ${usd(c.observedRepaidUsd.usdt)}), incentive ${usd(c.observedIncentiveUsd)} (LIF ${c.lif.toFixed(6)}), bad debt ${usd(c.observedBadDebtUsd)}.`,
    `- **Rule (bound = worst cells):** ${c.ruleLiquidated} liquidated (${c.ruleOnly} rule-only, ${c.observedOnly} observed-only), ${usd(c.ruleRepaidUsd.usdc + c.ruleRepaidUsd.usdt)} repaid: ` +
      `the observed repaid ${pct((c.observedRepaidUsd.usdc) / c.ruleRepaidUsd.usdc)} of the rule amount on USDC and ${pct(c.observedRepaidUsd.usdt / c.ruleRepaidUsd.usdt)} on USDT.`,
  );
  for (const ev of ['EV-4', 'EV-4s'] as const) {
    const ref = ev === 'EV-4' ? sel(rows, { protocol: 'morpho', event_id: ev, bound: 'none' }) : sel(rows, { protocol: 'morpho', event_id: ev });
    const liq = ref.filter((r) => r.n_calls > 0);
    lines.push(`- **${ev} loopers (${ev === 'EV-4' ? 'observed' : 'rule on the synthetic path'}):** ${liq.length} liquidated, ${usd(sum(liq.map((r) => r.exposed_usd)))} repaid, ` +
      `${usd(sum(liq.map((r) => r.liq_discount_usd)))} incentive; SALR median ${bps(med(ref.map((r) => r.salr_bps as number)))} (liquidated: ${bps(med(liq.map((r) => r.salr_bps as number)))}).`);
  }
  // Membrane: exposed slice and cures
  const head = ['event', 'class', 'M', 'ltv_map', 'feasible members', 'L₀ > B members', 'breached members', 'cured / call-replays', 'of which in a paired group',
    'cured / call-replays, worst side', 'sold', 'X per selling replay, median (range)', 'recalled per call-replay, median', 'fees per call-replay, median', 'landing LTV, median',
    'LiquidationRaisedLtv replays'];
  const out: (string | number)[][] = [];
  const worstOf = new Map(sel(rows, { ...E4_REF, bound: 'worst' }).map((r) => [twinKey(r), r]));
  for (const ev of ['EV-4', 'EV-4s'] as const) for (const cp of CLASS_POINTS) for (const lm of ['same_ltv', 'same_buffer'] as const) {
    const base = sel(rows, { ...E4_REF, event_id: ev, window_class: cp.windowClass, m_value: cp.M, ltv_map: lm });
    const f = base.filter((r) => !r.infeasible);
    const wc = f.filter((r) => r.n_calls > 0);
    const landing = wc.filter((r) => r.landing_ltv !== null).map((r) => r.landing_ltv as number);
    const paired = wc.filter((r) => r.bound === 'best');
    const worst = wc.map((r) => (r.bound === 'best' ? worstOf.get(twinKey(r)) ?? null : r)).filter((r): r is ReplayRow => r !== null && r.n_calls > 0);
    out.push([ev, cp.windowClass, cp.M, lm, new Set(f.map(memberKey)).size, new Set(f.filter(aboveB).map(memberKey)).size, new Set(wc.map(memberKey)).size,
      `${wc.filter((r) => r.cured).length}/${wc.length}`, paired.length, `${worst.filter((r) => r.cured).length}/${worst.length}`, wc.filter((r) => r.exposed_usd > 0).length,
      range(wc.filter((r) => r.exposed_usd > 0).map((r) => r.exposed_usd)), usd(med(wc.map((r) => r.recalled_usd))),
      usd(med(wc.map(fees))), landing.length ? (med(landing) as number).toFixed(4) : 'n/a', wc.filter((r) => r.raised_ltv_revert).length]);
  }
  const lc = ctx.manifest.label_counts;
  lines.push('', `### Membrane counterparts on real liquidity (market oracle, master \`${ctx.manifest.code_bases.master.slice(0, 8)}\`, baseline, MR-CODE, 1x, back, TM-unbound)`, '',
    'X is collateral **sold** (code form, spec §4.3), in dollars; the sale clears on the Pendle AMM at the call block. A recall that cures still pays the keeper and protocol fee from collateral. ' +
      'The bbqUSDC walk is pulled for t0 − 300 … t0 + 600 only: a (cell, cluster) group with a run that reads the venue later, or reads the sale model, is written on both sides ' +
      '(spec §7.2): bound = best holds the last pulled walk and values the SY leg at NAV; bound = worst gives the venue no liquidity after the pull and sells the SY leg on Curve. ' +
      'The cured column counts the bound = none and best rows; "of which in a paired group" counts the best-side rows among them, and the worst side is their twin. ' +
      'On EV-4s almost every call is after t0 + 600.', '',
    table(head, out), '',
    `- **Sell-wall refusals (all cells):** ${lc.sell_wall_reverted ?? 0} engine runs met a Pendle AMM refusal (MarketProportionTooHigh: the pool sat at its 0.96 PT cap ` +
      'during the attack); the liquidation call reverts (Cdp.sellCollateralViaWall has no try/catch, Cdp.sol:5321) and the keeper calls again on a later tick.',
    `- **Coarse ticks (all cells):** ${lc.coarse_tick_call ?? 0} engine runs called on a tick coarser than one block (EV-4 after t0 + 2 h; EV-4s after the ramp + 1 h); ` +
      'their latency rounds up to the tick (label coarse_tick_call).');
  return lines.join('\n');
}

function breachTable(ctx: ResultsContext): string {
  const core = sel(ctx.replays, { protocol: 'membrane', return_leg: 'master', policy_scenario: 'baseline', size_line: '1x', rate_scenario: 'MR-CODE', fill_rule: 'back', tm_scenario: 'TM-unbound' });
  const head = ['event', 'class', 'M', 'ltv_map', 'feasible', ...E4_ORACLES.map((o) => o.replace('membrane_', '').replace('capped_discount', 'capped'))];
  const out: (string | number)[][] = [];
  for (const ev of ['EV-4', 'EV-4s'] as const) for (const cp of CLASS_POINTS) for (const lm of ['same_ltv', 'same_buffer'] as const) {
    const base = sel(core, { event_id: ev, window_class: cp.windowClass, m_value: cp.M, ltv_map: lm });
    const feasible = new Set(sel(base, { oracle_id: 'incumbent' }).filter((r) => !r.infeasible).map(memberKey)).size;
    const cells = E4_ORACLES.map((o) => new Set(sel(base, { oracle_id: o }).filter((r) => !r.infeasible && r.n_calls > 0).map(memberKey)).size);
    out.push([ev, cp.windowClass, cp.M, lm, feasible, ...cells]);
  }
  return ['### Breached members by oracle (master, baseline, MR-CODE, 1x, back; a member is breached when any of its k_first replays calls)', '', table(head, out)].join('\n');
}

function gapTable(ctx: ResultsContext): string {
  const out = ctx.oracleGaps.map((g) => [g.event, g.oracle, pct(g.rel, 2), g.unpriceable, g.proxy]);
  return ['### Largest oracle − market gap per path (|oracle − Pendle spot| / spot over priceable ticks)', '',
    table(['event', 'oracle', 'largest gap', 'unpriceable ticks', 'path proxy'], out)].join('\n');
}

function policySection(ctx: ResultsContext): string {
  const mem = sel(ctx.replays, { protocol: 'membrane', oracle_id: 'incumbent', size_line: '1x', fill_rule: 'back', tm_scenario: 'TM-unbound' })
    .filter((r) => (r.event_id === 'EV-4' || r.event_id === 'EV-4s') && (r.rate_scenario === 'MR-CODE' || (r.rate_scenario === 'MR-CARRY' && r.ov_scenario === 'ov0')));
  const baseOf = new Map<string, ReplayRow>();
  for (const r of sel(mem, { policy_scenario: 'baseline' })) baseOf.set(`${r.return_leg}|${pairKey(r)}`, r);
  const out: (string | number)[][] = [];
  const unchanged: string[] = [];
  for (const pol of E4_POLICIES) {
    const groups = new Map<string, [ReplayRow, ReplayRow][]>();
    for (const r of sel(mem, { policy_scenario: pol })) {
      if (r.infeasible) continue;
      const b = baseOf.get(`${r.return_leg}|${pairKey(r)}`);
      if (!b) throw new Error('results: policy replay without a baseline twin');
      if (r.n_calls === 0 && b.n_calls === 0) continue;
      const k = [r.return_leg, r.event_id, r.window_class, r.m_value, r.ltv_map].join('|');
      const g = groups.get(k) ?? [];
      g.push([r, b]);
      groups.set(k, g);
    }
    for (const [k, pr] of groups) {
      const changed = ([r, b]: [ReplayRow, ReplayRow]): boolean => r.exposed_usd !== b.exposed_usd || r.cured !== b.cured || fees(r) !== fees(b) ||
        r.recall_rolled_back_usd !== b.recall_rolled_back_usd || r.recalled_usd !== b.recalled_usd || r.venue_banned !== b.venue_banned;
      if (!pr.some(changed)) { unchanged.push(`${pol} ${k.split('|').join(' ')}`); continue; }
      const baseX = sum(pr.map(([, b]) => b.exposed_usd));
      const dx = sum(pr.map(([r, b]) => r.exposed_usd - b.exposed_usd));
      out.push([pol, ...k.split('|'), pr.length, usd(baseX), usd(dx), baseX > 0 ? pct(dx / baseX) : 'n/a', usd(sum(pr.map(([r, b]) => fees(r) - fees(b)))),
        sum(pr.map(([r, b]) => (r.cured ? 1 : 0) - (b.cured ? 1 : 0))), usd(sum(pr.map(([r, b]) => r.recall_rolled_back_usd - b.recall_rolled_back_usd)))]);
    }
  }
  const floorSales = sel(mem, { policy_scenario: 'baseline', return_leg: 'master' }).filter((r) => !r.infeasible && r.exposed_usd > 0);
  const atFloor = floorSales.filter((r) => r.exposed_usd <= LIQ_DEBT_MINIMUM_DEPLOY + 1e-6).length;
  const mid = ctx.manifest.label_counts.mid_window_call ?? 0;
  return [
    '### Policy counterfactuals against baseline (market oracle, 1x, back; never Membrane behaviour)',
    '',
    out.length ? table(['policy', 'leg', 'event', 'class', 'M', 'ltv_map', 'replays with a call', 'baseline X', 'ΔX', 'ΔX %', 'Δfees', 'Δcured replays', 'Δrolled back'], out)
      : '_No policy changed any replay._',
    '',
    `- No change in the other ${unchanged.length} policy cells with a call.`,
    `- ${atFloor} of the ${floorSales.length} E4 baseline sales (master, market oracle) sit at or below the ${LIQ_DEBT_MINIMUM_DEPLOY.toLocaleString('en-US')} CDT chunk minimum, which sets those sales whatever the restore target.`,
    `- §4.1 mid-window calls were sent in ${mid} replays (all cells).`,
  ].join('\n');
}

function legTmFillSection(ctx: ResultsContext): string {
  const e4Only = (r: ReplayRow): boolean => r.event_id === 'EV-4' || r.event_id === 'EV-4s';
  const rows = sel(ctx.replays, { protocol: 'membrane', oracle_id: 'incumbent', policy_scenario: 'baseline' }).filter(e4Only);
  const callRows = (s: Sel): ReplayRow[] => sel(rows, { size_line: '1x', ...s }).filter((r) => !r.infeasible && r.n_calls > 0);
  const lines: string[] = ['### Return leg, Transmuter scenario, fill bound (market oracle, baseline, 1x)', ''];
  const m = callRows({ return_leg: 'master', rate_scenario: 'MR-CODE', fill_rule: 'back', tm_scenario: 'TM-unbound' });
  const cr = callRows({ return_leg: 'carry', rate_scenario: 'MR-CARRY', ov_scenario: 'ov0', fill_rule: 'back', tm_scenario: 'TM-unbound' });
  lines.push(`- **master \`32056e97\` vs carry (master \`32056e97\` liquidation with the Carry \`236cdf97\` return leg, bonds and rates; not one system on any branch yet; TM-unbound):** ` +
    `master pays ${usd(sum(m.map((r) => r.transmuter_fee_usd)))} of Transmuter fee on the recall conversion of ${usd(sum(m.map((r) => r.recalled_usd)))} recalled ` +
    `over ${m.length} call-replays (${pct(sum(m.map((r) => r.transmuter_fee_usd)) / Math.max(1, sum(m.map((r) => r.recalled_usd))), 2)}; master charges 1–5% there); carry pays ${usd(sum(cr.map((r) => r.transmuter_fee_usd)))} on that conversion ` +
    `over ${cr.length}. Both legs still pay the public Transmuter fee when each DV pre-converts the CDT half of its buffer (rebalanceBuffer, DeploymentVaultBase.sol:711): ` +
    `${pct((DV_BUFFER_BPS / 1e4) * DV_BUFFER_CDT_SHARE * TM_USAGE_FEE_DEPLOY, 4)} of Σ at the ${pct(TM_USAGE_FEE_DEPLOY, 0)} usage fee, a cost to the DV's depositors that these rows do not charge. ` +
    `Cured: master ${m.filter((r) => r.cured).length}, carry ${cr.filter((r) => r.cured).length}. The probe still haircuts ${pct(PROBE_HAIRCUT, 0)} on both legs (B15).`);
  const unbound = new Map(m.map((r) => [pairKey(r), r]));
  for (const tm of ['TM-launch-1', 'TM-launch-10'] as const) {
    const t = callRows({ return_leg: 'master', rate_scenario: 'MR-CODE', fill_rule: 'back', tm_scenario: tm });
    const diff = t.filter((r) => { const b = unbound.get(pairKey(r)); return !b || !sameUsd(b.transmuter_fee_usd, r.transmuter_fee_usd) || b.cured !== r.cured || !sameUsd(b.recalled_usd, r.recalled_usd); }).length;
    lines.push(`- **${tm} (master):** ${t.length} call-replays, ${t.filter((r) => r.cured).length} cured, Transmuter fee ${usd(sum(t.map((r) => r.transmuter_fee_usd)))} ` +
      `(${pct(sum(t.map((r) => r.transmuter_fee_usd)) / Math.max(1, sum(t.map((r) => r.recalled_usd))), 2)} of the CDT delivered); ${diff} differ from TM-unbound` +
      (diff === 0 ? ': a 1x line converts once, at u₀ = 0 (fee = usage_fee 1%), and the k·Σ budget (≥ Σ) covers any 1x recall (≤ 95% of Σ).' : '.'));
  }
  for (const f of ['front', 'prorata'] as const) {
    const t = callRows({ return_leg: 'master', rate_scenario: 'MR-CODE', fill_rule: f, tm_scenario: 'TM-unbound' });
    const back = new Map(m.map((r) => [pairKey(r), r]));
    const diff = t.filter((r) => { const b = back.get(pairKey(r)); return !b || !sameUsd(b.recalled_usd, r.recalled_usd) || b.cured !== r.cured; }).length;
    lines.push(`- **fill_rule ${f}:** ${t.length} call-replays, ${t.filter((r) => r.cured).length} cured; ${diff} differ from back` +
      (diff === 0 ? ' (the walk never bound a request, so the bound does not matter here).' : '.'));
  }
  const byRank = (rank: 'first' | 'median' | 'last'): ReplayRow[] =>
    callRows({ return_leg: 'master', rate_scenario: 'MR-CODE', fill_rule: 'back', tm_scenario: 'TM-unbound', size_line: '10x', serve_rank: rank });
  const one = new Map(m.map((r) => [pairKey(r), r]));
  let worseBanned = 0;
  let worseAll = 0;
  const tenParts = (['first', 'median', 'last'] as const).map((rank) => {
    const t = byRank(rank);
    const worse = t.filter((r) => { const b = one.get(pairKey(r)); return b !== undefined && b.cured && !r.cured; });
    worseAll += worse.length;
    worseBanned += worse.filter((r) => r.venue_banned).length;
    return `${rank} ${t.filter((r) => r.cured).length}/${t.length} (${worse.length} cured at 1x but not here)`;
  });
  lines.push(`- **10x line (subject + 9 cluster-median clones in one vault; cured / call-replays by serve rank):** ${tenParts.join(', ')}.` +
    (worseAll > 0 ? ` In ${worseBanned} of the ${worseAll} lost cures the vault was banned: the clones served earlier each recall up to their whole debt and take the DV's USDC ` +
      '(venue share and idle); what is left is the DV\'s pre-converted CDT share, so the subject\'s call delivers 0 and bans the vault (first-come inside the DV, B7; not the external venue).' : ''));
  return lines.join('\n');
}

function salrTable(ctx: ResultsContext, event: 'EV-4' | 'EV-4s' | 'EV-3'): string {
  const rows = sel(ctx.replays, { protocol: 'membrane', event_id: event, policy_scenario: 'baseline', size_line: '1x', fill_rule: 'back', tm_scenario: 'TM-unbound' })
    .filter((r) => !r.infeasible && (event === 'EV-3' ? r.venue_id === E3_AAVE_USDC_VENUE : r.oracle_id === 'incumbent'));
  const delta = event === 'EV-3' ? ctx.e3.membrane.delta : ctx.e4.membrane.delta;
  const out: (string | number)[][] = [];
  for (const leg of ['master', 'carry'] as const) {
    const lr = sel(rows, { return_leg: leg });
    const keys = [...new Set(lr.map((r) => `${r.rate_scenario}|${r.ov_scenario}`))].sort();
    for (const k of keys) {
      const [rs, ov] = k.split('|') as [string, string];
      const x = lr.filter((r) => r.rate_scenario === rs && r.ov_scenario === ov);
      const d = x.map((r) => delta.get(r.replay_id)).filter((v): v is number => v !== undefined);
      out.push([leg, rs, ov, x.length, bps(med(x.map((r) => r.salr_bps as number))), bps(med(d)), bps(q(d, 0.1)), bps(q(d, 0.9)),
        `${bps(med(x.map((r) => r.calm_gap_bps_yr as number)))}/yr`]);
    }
  }
  return table(['leg', 'rate scenario', 'ov', 'replays', 'Membrane SALR, median', 'ΔSALR, median', 'ΔSALR p10', 'ΔSALR p90', 'calm gap, median'], out);
}

function e4Salr(ctx: ResultsContext): string {
  const h = ctx.e4.inputs.holding;
  return [
    '### SALR and the calm gap (market oracle, baseline, 1x, back)',
    '',
    `SALR is realized bps of the starting equity over the event window, at the market oracle's PT mark (spec §4.5). The Membrane counterpart holds the looper's ` +
      '**equity** as PT collateral (C = C_i − D_i, spec §11 step 3), so it carries about 1/(1 − L) times less PT exposure than the loop: most of ΔSALR on EV-4 is ' +
      'that leverage on the PT mark and the liquidation incentive, not recall. The calm gap (30 daily points before t0) is negative: the loop earns its leverage on ' +
      `the PT yield in calm days. Holding days (closed episodes in the market): USDC ${h.usdc.median?.toFixed(2)} d (n ${h.usdc.n}), USDT ${h.usdt.median?.toFixed(2)} d (n ${h.usdt.n}).`,
    '',
    '**EV-4**', '', salrTable(ctx, 'EV-4'), '', '**EV-4s**', '', salrTable(ctx, 'EV-4s'), '',
    'Master rows model master `32056e97`; carry rows model master `32056e97` liquidation with the Carry `236cdf97` return leg, bonds and rates (not one system on any branch yet). ' +
      'Under MR-CODE covered debt accrues 0% (Cdp._accruePosition STEP 1b): never quote the MR-CODE rows as Membrane\'s borrow cost. MR-DESIGN charges a on the deployed debt ' +
      '(a-seed 1%; a-track follows the venue\'s supply rate).',
  ].join('\n');
}

function e3Section(ctx: ResultsContext): string {
  const inp = ctx.e3.inputs;
  const rows = ctx.replays;
  const inc = sel(rows, { protocol: 'aave', event_id: 'EV-3' });
  const vs = loadChainTable('e3', 'usdc_utilization_daily');
  const lockDays = vs.filter((d) => d.max_utilization >= 0.999);
  // UTC days of the EV-3 window (start day … end day) vs the whole strict-rule scan (audit 0.2.0: the count was the scan's)
  const dayOf = (ts: number): string => new Date(ts * 1000).toISOString().slice(0, 10);
  const inWin = lockDays.filter((d) => d.day >= dayOf(inp.startTs) && d.day <= dayOf(inp.endTs)).map((d) => d.day).sort();
  const scanLast = vs.map((d) => d.day).sort().at(-1) ?? 'n/a';
  const ur = e3UsdeRange(inp);
  const outside = new Set(['syrupUSDT', 'sDAI', 'eUSDe']);
  const outsideSubs = inp.subjects.filter((x) => x.basket.some((b) => outside.has(b.symbol)));
  const memAll = sel(rows, { protocol: 'membrane', event_id: 'EV-3' }).filter((r) => !r.infeasible);
  const memWorst = sel(rows, { protocol: 'membrane', event_id: 'EV-3', bound: 'worst' }).filter((r) => !r.infeasible);
  const byColl = (sym: string): string => {
    const r = inc.filter((x) => x.collateral === sym);
    return `${sym} ${r.length} (SALR median ${bps(med(r.map((x) => x.salr_bps as number)))})`;
  };
  const ec = (venue: string, start: number, need: number, w: number, rule = 'back'): number | null => {
    const r = ctx.exitCurves.find((x) => x.venue_id === venue && x.event_id === 'EV-3' && x.start_block === start && x.aggregate_need_usd === need && x.window_s === w && x.fill_rule === rule);
    return r ? r.returnable_usd : null;
  };
  // Starts: the lock onset (first block above optimal) and the full lock (first block at ≥ 99.9% utilization). The hourly
  // venue's row is the first one at or after each start.
  const startsOf = (venue: string): number[] => [...new Set(ctx.exitCurves.filter((x) => x.venue_id === venue && x.event_id === 'EV-3'
    && x.start_block >= E3_CHAIN_ANCHORS.lockOnset.block).map((x) => x.start_block))].sort((a, b) => a - b);
  const ecRows: (string | number)[][] = [];
  for (const [label, venue] of [['Aave Core USDC', E3_AAVE_USDC_VENUE], ['steakUSDC (hourly)', E3_STEAK_VENUE]] as const) {
    for (const st of startsOf(venue)) {
      for (const need of [1_000_000, 10_000_000, 100_000_000]) {
        ecRows.push([label, st, usd(need), ...[0, 3600, 86_400, 4 * 86_400, 14 * 86_400].map((w) => usd(ec(venue, st, need, w)))]);
      }
    }
  }
  return [
    '## E3 (KelpDAO rsETH exploit and the Aave Core USDC lock, Apr 18 – May 10 2026)',
    '',
    `- **Window:** block ${inp.ticks[0]!.block} (the exploit transaction) to ${inp.ticks[inp.ticks.length - 1]!.block}, the end rule's labeled fallback (excursions above optimal shorter than 1 h ignored; the strict rule is unresolved through ${scanLast}). ` +
      `${inWin.length} UTC days of the window reached ≥ 99.9% Core USDC utilization (${inWin.length ? `${inWin[0]} … ${inWin[inWin.length - 1]}` : 'none'}); the strict-rule scan to ${scanLast} finds ${lockDays.length} such days in all.`,
    `- **Positions:** ${inp.subjects.length} pure USD loops (${usd(sum(inc.map((r) => r.size_usd)))} of USDC/USDT debt): ${['USDe', 'sUSDe', 'syrupUSDT', 'sDAI', 'eUSDe'].map(byColl).join('; ')}; ` +
      `${inc.filter((r) => r.collateral.startsWith('PT-')).length} PT loops. ${outsideSubs.length} of the loops (${usd(sum(outsideSubs.map((x) => x.usdcDebt + x.usdtDebt)))} of debt) post syrupUSDT, sDAI or eUSDe, ` +
      `USD-yielding Core reserves that the spec's lists do not name (scored, label usd_yielding_outside_spec_list). ${inp.mixed} accounts with volatile collateral are not scored.`,
    `- **Incumbent:** the loops paid the observed variable index (USDC +${pct(ctx.e3.incumbent.check.borrowGrowth.usdc, 3)}, USDT +${pct(ctx.e3.incumbent.check.borrowGrowth.usdt, 3)} over the window). ` +
      `Lowest modeled HF ${ctx.e3.incumbent.check.minHf.toFixed(4)}; ${ctx.e3.incumbent.check.observedLiquidations} observed LiquidationCalls on these accounts. Loop SALR median ${bps(med(inc.map((r) => r.salr_bps as number)))}, ` +
      `p10 ${bps(q(inc.map((r) => r.salr_bps as number), 0.1))}, p90 ${bps(q(inc.map((r) => r.salr_bps as number), 0.9))}.`,
    `- **Membrane:** on the P0 oracle (spec §8.2 membrane_core, always safe, bound_best) ` +
      `the 3,600 s Curve TWAP of USDe moved ${spct(ur.min - 1, 3)} … ${spct(ur.max - 1, 3)} from its start (lowest ${new Date(ur.minTs * 1000).toISOString().slice(0, 16)}Z), vault rates as pulled, USDT / DAI underlyings at $1. ` +
      (memAll.some((r) => r.n_calls > 0) ? `Of ${memAll.length} feasible replays, ${e3CallText(memAll, memWorst)}`
        : `0 of ${memAll.length} feasible replays call: on this oracle the recall question does not arise and the spread does. `) +
      `MR-DESIGN debt accrual, which the engine leaves out, moves an LTV by at most ${pct(ctx.e3.drift, 3)} over the window. ` +
      'Whether recall mattered under a halt or a deeper DEX price is not tested.',
    '',
    '### Spread (Aave Core USDC venue, baseline, 1x, back)',
    '',
    salrTable(ctx, 'EV-3'),
    '',
    'Under MR-CODE covered debt accrues 0% on master (Cdp._accruePosition STEP 1b): never quote it as Membrane\'s borrow cost. MR-DESIGN charges a on the deployed debt (a-seed 1%; a-track follows the venue\'s supply rate).',
    '',
    `### Buffer-only recall capacity: what a DV request gets from the venue (exit_curves, fill bound back; start = the lock onset ${E3_CHAIN_ANCHORS.lockOnset.block} ` +
      `and the full lock ${inp.fullLock ? inp.fullLock.block : 'n/a'}, the first block at ≥ 99.9% utilization)`,
    '',
    ecRows.length ? table(['venue', 'start block', 'need', 'same block', '1 h', '1 d', '4 d', '14 d'], ecRows) : '_no exit curves_',
  ].join('\n');
}

function scoringSection(ctx: ResultsContext): string {
  const hv = ctx.hyps.filter((h) => h.change !== 'census_compat' && h.change !== 'spec');
  const by = new Map<string, number>();
  for (const h of hv) {
    const k = `${h.hyp_id.split(':')[0]} / ${h.change.startsWith('policy:') ? 'policy counterfactual' : h.change} / ${h.verdict}`;
    by.set(k, (by.get(k) ?? 0) + 1);
  }
  const reasons = new Map<string, number>();
  for (const h of hv) {
    if (h.verdict === 'near_miss') continue;
    const k = h.notes.replace(/^no story: /, '').replace(/\(worst sibling margin [^)]*\)/, '(margin < 0)').replace(/MR-DESIGN sibling \S+ is/, 'an MR-DESIGN sibling is');
    reasons.set(k, (reasons.get(k) ?? 0) + 1);
  }
  const near = hv.filter((h) => h.verdict === 'near_miss').map((h) => ({ h, r: JSON.parse(h.result) as Record<string, unknown> }));
  // Strongest candidates: base-scenario baseline cells (1x, back, TM-unbound) by their worst-sibling Material margin.
  type R = { event: string; cluster: string; oracle: string; window_class: string; m_value: number; ltv_map: string; return_leg: string;
    policy: string; size_line: string; fill_rule: string; tm: string; rate_scenario: string; ov_scenario: string; replays: number; venue: string;
    bound: string; l0_above_b_replays: number;
    exposed_usd: { median: number | null }; fees_usd: { median: number | null };
    material: { margin_bps: number | null; siblings: { rate: string; ov: string; deltaMedian: number | null; gapMedian: number | null }[] } };
  const cand = near.map((x) => x.r as unknown as R).filter((r) => r.bound !== 'worst' && r.policy === 'baseline' && r.size_line === '1x' && r.fill_rule === 'back' && r.tm === 'TM-unbound'
    && (r.rate_scenario === 'MR-CODE' || (r.rate_scenario === 'MR-CARRY' && r.ov_scenario === 'ov0')) && r.material.margin_bps !== null);
  // One row per (event, cluster, venue): its best cell; the five best clusters per event family.
  const topRows = (ev: (e: string) => boolean): (string | number)[][] => {
    const best = new Map<string, R>();
    for (const r of cand.filter((x) => ev(x.event))) {
      const k = `${r.event}|${r.cluster}|${r.venue}`;
      const b = best.get(k);
      if (!b || (r.material.margin_bps as number) > (b.material.margin_bps as number)) best.set(k, r);
    }
    return [...best.values()].sort((a, b) => (b.material.margin_bps as number) - (a.material.margin_bps as number)).slice(0, 5).map((r) => {
      const seed = r.material.siblings.find((x) => x.rate === 'MR-DESIGN-a-seed' && x.ov === 'ov0');
      return [r.event, r.cluster.split('/').slice(2).filter((x) => !x.includes(':')).join('/'), r.venue.split(':')[0]!, r.oracle, `${r.window_class} ${r.m_value}`, r.ltv_map,
        r.return_leg, r.replays, r.l0_above_b_replays, bps(seed?.deltaMedian ?? null), `${bps(seed?.gapMedian ?? null)}/yr`, bps(r.material.margin_bps), usd(r.exposed_usd.median), usd(r.fees_usd.median)];
    });
  };
  const topHead = ['event', 'cluster', 'venue', 'oracle', 'class, M', 'ltv_map', 'leg', 'replays', 'L₀ > B replays', 'ΔSALR (a-seed ov0)', 'calm gap', 'Material margin (worst sibling)', 'X median (all replays)', 'fees median (call-replays)'];
  const e3near = near.filter((x) => x.r.event === 'EV-3');
  const e4near = near.filter((x) => x.r.event !== 'EV-3');
  const byOracle = new Map<string, number>();
  for (const x of e4near) byOracle.set(String(x.r.oracle), (byOracle.get(String(x.r.oracle)) ?? 0) + 1);
  const coll = new Map<string, number>();
  for (const x of e3near) coll.set(String((x.r.cluster as string).split('/')[2]), (coll.get(String((x.r.cluster as string).split('/')[2])) ?? 0) + 1);
  return [
    '## Clean-story test',
    '',
    'Real passes for every cell with a feasible member. Material is decided in the MR-DESIGN siblings of each cell (a-seed and a-track, both ov values for a ' +
      'base cell): ΔSALR + calm gap × h/365 > 0, medians over each sibling\'s replays; with h unknown (E3) only when ΔSALR and the calm gap share a sign. ' +
      'Honest passes when every sibling carries SALR and the calm gap beside the exposed slice and the fees. **One sentence fails on every cell: no owner-signed ' +
      'sentence exists**, so the best verdict a cell can reach is near_miss; a pass needs the owner\'s sentence.',
    '',
    table(['event / change / verdict', 'cells'], [...by.entries()].sort().map(([k, v]) => [k, v])),
    '',
    `- **E4 near_miss cells by oracle:** ${[...byOracle.entries()].map(([k, v]) => `${k} ${v}`).join(', ') || 'none'}.`,
    `- **E3 near_miss cells by collateral:** ${[...coll.entries()].map(([k, v]) => `${k} ${v}`).join(', ') || 'none'}.`,
    '',
    '**Largest Material margins among near_miss cells** (the best cell of each cluster and venue; baseline, 1x, back, TM-unbound, the leg\'s base scenario, bound none or best; margin = the worst MR-DESIGN sibling\'s median of ΔSALR + gap·h/365, ' +
      'or the median ΔSALR where h is unknown). Candidate numbers for a story, not a story: no sentence is signed. "L₀ > B replays" start above B = M − 3pp, feasible only because B limits no borrowing on master (OQ-16).',
    '',
    table(topHead, [...topRows((e) => e !== 'EV-3'), ...topRows((e) => e === 'EV-3')]),
    '',
    '- **Why the others are not near_miss:**',
    ...[...reasons.entries()].sort((a, b) => b[1] - a[1]).slice(0, 8).map(([k, v]) => `  - ${v} cells: ${k}`),
    '- **Claim constraints (spec §14) for any story drawn from these cells:** name the code base (master `32056e97`; a carry line is master `32056e97` liquidation with the Carry ' +
      '`236cdf97` return leg, bonds and rates, not one system on any branch yet); name the venue chain (the CuratorVault, its DeploymentVault, then the external venue); ' +
      'the exposed slice is sold from collateral, say so in dollars, and a curing recall still pays the keeper and protocol fee; ' +
      'borrow cost is not 0% (quote the scenario: MR-DESIGN here); name the return-leg fee (master 1–5% on the recall conversion, carry 0 there; on both, each DV pays the public fee when it ' +
      'pre-converts its buffer, and the probe haircuts 5%); never say the spread cannot go negative; no bond pays a borrower\'s negative spread, on either code base; ' +
      'no DEX return leg exists on any code base; 93% (B = M − 3pp) is not a borrow limit on master (OQ-16); on today\'s code a mid-window partial recall is rolled back, and a ' +
      'committed partial recall is an owner-proposed change that is not built (OQ-2); recall pulls up to the whole debt at breach, so a cured position is de-levered, not restored; ' +
      'the four events are scenarios, not probabilities; no 8h window at the 96% line.',
  ].join('\n');
}

function e1Section(ctx: ResultsContext): string {
  const e = ctx.e1;
  const s = e.summary;
  const g1 = ctx.manifest.validations.gate1 as { conclusion: string[] } | null;
  const lines = ['## E1 (Oct 10–11 2025, Aave census and the E1 chain pull)', ''];
  if (g1) lines.push(`- **Gate 1 (census_compat, tier = committed):** ${g1.conclusion.join(' ')}`);
  lines.push(`- **Mechanism correction (spec engine, E = 0, deploy fees, no_delay above a 90% line else delayed 4%; the sale clears at the oracle value with no slippage, ` +
    `census parity, so these rows are bound_best):** on the ${s.includedRows} rows census_compat includes on the rebuilt inputs ` +
    `(evidence.json itself includes ${s.publishedIncludedRows}; ${s.excludedFlagFlips} rows flip the excluded flag on input rounding, logged in gate 1) ` +
    `the census closes ${usd(s.censusClosedUsd)}; the spec mechanism closes ${usd(s.engineClosedUsd)} (Δ ${usd(s.deltaClosedUsd)}). ${s.rowsClosedChanged} rows change their closed amount. ` +
    'E1 M is each account\'s census line (LT = hf·D/C), so an E1 cell mixes members with different M (m_used = n/a).');
  const lock = e.runRows.filter((r) => !r.census.excluded && r.engine.outcome === 'held-raised-ltv-lock');
  if (lock.length) lines.push(`- **Monotone-check lock (OQ-12):** ${lock.length} included rows never sell under the spec mechanism; the census sold ${usd(sum(lock.map((r) => r.census.closedUsd)))} on them.`);
  try {
    const mk = loadChainTable('e1', 'morpho_markets').filter((m) => m.usde_family && m.borrow_start_units >= 1000);
    const mp = mk.filter((m) => m.oracle_class === 'market_price');
    const breached = mk.filter((m) => m.liquidations > 0);
    const al = loadChainTable('e1', 'aave_liquidations').filter((l) => l.in_ev1_window);
    const uy = al.filter((l) => l.usd_yielding_collateral);
    lines.push(`- **Morpho USD loops on Oct 10 (data/chain/e1, MQ-7):** ${mk.length} USDe-family markets with ≥ 1,000 borrowed at 23,549,570 (${mp.length} priced by a market-price oracle); ` +
      `${breached.length} had a liquidation in EV-1 (${breached.map((m) => `${m.collateral_symbol}/${m.loan_symbol}: ${m.liquidations} logs, ${usd(m.repaid_usd)} repaid, ${usd(m.bad_debt_usd)} bad debt`).join('; ')}).`);
    lines.push(`- **Aave EV-1 liquidations on chain:** ${al.length} LiquidationCalls, ${usd(sum(al.map((l) => l.repaid_usd_oracle_pre)))} repaid at AaveOracle N−1 prices; ` +
      `${uy.length} with USD-yielding collateral (${usd(sum(uy.map((l) => l.repaid_usd_oracle_pre)))}).`);
  } catch (err) {
    lines.push(`- E1 chain tables unavailable: ${err instanceof Error ? err.message : String(err)}`);
  }
  lines.push('- **Cross-asset rows** (volatile collateral) are labeled rung 5 (8-Hour Carry segment) and kept out of looper scoring. E1 looper cells stay `incomplete`: no E1 SALR or calm history is built.');
  return lines.join('\n');
}

function proxiesSection(ctx: ResultsContext): string {
  const m = ctx.manifest;
  const rows = m.proxies.map((p) => [p.id, p.side, p.value.length > 70 ? `${p.value.slice(0, 67)}…` : p.value, p.appliesTo]);
  return [
    '## What is proxied (every remaining proxy and named assumption)',
    '',
    `Replay rows by proxy: ${Object.entries(m.proxy_counts.replays!).map(([k, v]) => `${k} ${v}`).join(', ')}; by bound: ` +
      `${Object.entries(m.bound_counts).map(([k, v]) => `${k} ${v}`).join(', ')}. A replay\'s proxy is the highest among its inputs (spec §7.1): the oracle path, the venue liquidity ` +
      'it read (when it called), a venue value past the pull end (bound_best when held on the best side, bound_worst when zero on the worst side), the sale model (when the run read it: ' +
      'the AMM-only PT sale is bound_worst, the SY leg bound_best at NAV and bound_worst on Curve), and the carry bridge rule (bound_worst, on every row with bridge_required_usd). ' +
      `${m.label_counts[PROXY_SIDES_MIXED_LABEL] ?? 0} engine runs have inputs on both sides (label ${PROXY_SIDES_MIXED_LABEL}); the spec has no rule for them, so they take the highest (spec-change request).`,
    '',
    table(['proxy', 'side', 'value', 'applies to'], rows),
  ].join('\n');
}

function missingSection(): string {
  return [
    '## What is still missing',
    '',
    '- **EV-2:** not pulled (vault and market ids per chain, MQ-7).',
    '- **E3 holding days:** no closed-position history before the start block; Material on E3 is decided only where ΔSALR and the calm gap share a sign.',
    '- **E3 Membrane oracle:** the USDe leg is the deepest Curve pool\'s mid sampled every 25 blocks (3,600 s TWAP); Uniswap and FRAX / crvUSD-quoted pools are not compared; USDT / DAI underlyings are held at $1; the P0 oracle\'s halt or unsafe states are not modeled (spec §8.2: always safe, bound_best).',
    '- **Vault walk after t0 + 600 (E4):** not pulled; written as a pair (held = best, zero = worst). Vault V2 adapters (82% of the USDC market\'s supply) are Membrane-reachable 0 (B2) and modeled as detection only.',
    '- **Synthetic vault state per call:** venue_state holds the CuratorVault / DV start split at a reference Σ; the state after each keeper call is per replay and not written.',
    '- **Calm windows:** 30 days, not 90 (E4: the markets are 71–77 days old; E3: the pull took 30).',
    '- **Owner sign-off:** no one-sentence story is signed, so no cell can pass.',
    '- **E1 `tier = raw`:** the chain pull rebuilds the 593 mainnet census rows; the L2 rows still need L2 archive endpoints or the owner\'s raw pull (OQ-14).',
    '- **Pendle limit orders, reUSD redemption, Curve swap replay:** the PT sale is AMM only; the SY leg is at NAV (best side) or sold on the Curve reUSD/USDC pool (worst side), never redeemed; Curve TokenExchange logs were not pulled.',
  ].join('\n');
}

export function renderResults(ctx: ResultsContext): string {
  return [
    header(ctx),
    '',
    '## In short',
    '',
    ...bluntSummary(ctx),
    '',
    changedSection(ctx),
    '',
    contents(ctx),
    '',
    e4Section(ctx),
    '',
    e4Salr(ctx),
    '',
    policySection(ctx),
    '',
    legTmFillSection(ctx),
    '',
    e3Section(ctx),
    '',
    scoringSection(ctx),
    '',
    e1Section(ctx),
    '',
    proxiesSection(ctx),
    '',
    missingSection(),
    '',
    '## Detail tables',
    '',
    breachTable(ctx),
    '',
    gapTable(ctx),
    '',
  ].join('\n');
}
