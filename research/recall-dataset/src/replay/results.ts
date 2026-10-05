// RESULTS.md: a short, blunt summary of the release, rendered from the rows the build just wrote (no hand-typed numbers;
// the only fixed text is wording and the 0.1.0 → 0.2.0 → 0.2.1 → 0.2.2 ledgers, whose figures are also read from the
// rows and from MANIFEST.json validations). E1 conclusions are written in the owner's claim form (claimBlock): the
// claim, how / why, the evidence rows, what would refute it, and what it does not show.

import type { ExitCurveRow, HypothesisRow, Proxy, ReplayRow } from '../schema.ts';
import type { Manifest } from './build.ts';
import type { E4Inputs, E4MembraneOutput, IncumbentOut } from './e4.ts';
import type { E3IncumbentOut, E3Inputs, E3MembraneOutput } from './e3.ts';
import { E3_AAVE_USDC_VENUE, E3_STEAK_VENUE } from './e3.ts';
import type { E1Output } from './e1.ts';
import type { E1MorphoOutput } from './e1morpho.ts';
import type { Oct10Crosscheck } from '../calibration/oct10Crosscheck.ts';
import { seedRunsText } from '../calibration/gate1Raw.ts';
import type { SeedPricedAudit } from '../calibration/gate1Raw.ts';
import type { Gate1RawManifest, CommittedAudit, RawTotalCheck } from '../calibration/gate1Raw.ts';
import type { CellAggregate } from './score.ts';
import { CLASS_POINTS, E4_POLICIES } from './grid.ts';
import { E4_ORACLES } from './paths.ts';
import { BORROW_LTV_GAP, LIQ_DEBT_MINIMUM_DEPLOY, TM_USAGE_FEE_DEPLOY, DV_BUFFER_BPS, DV_BUFFER_CDT_SHARE, PROBE_HAIRCUT, STIPEND_REF_USD } from '../membrane/params.ts';
import { e3UsdeRange } from './e3.ts';
import { PROXY_SIDES_MIXED } from './membraneRun.ts';
import type { RowDiag } from './membraneRun.ts';
import { cellKeyHash } from './rows.ts';
import { cellDimsOfRow } from './score.ts';
import { RECALL_TO_B_SIZING, RECALL_TO_B_STATUS } from '../membrane/engine.ts';

const PROXY_SIDES_MIXED_LABEL = PROXY_SIDES_MIXED;
import { median } from '../sources/util.ts';
import { loadChainTable } from '../sources/chain.ts';
import { E1_CHAIN_ANCHORS, E3_CHAIN_ANCHORS } from '../sources/events.ts';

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
  e1m: E1MorphoOutput;
  crosscheck: Oct10Crosscheck;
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
/** Exact dollars and cents with thousands separators and a typographic minus ($54,161,184.99). */
export function usdc(x: number | null): string {
  if (x === null || !Number.isFinite(x)) return 'n/a';
  return `${x < 0 ? '−' : ''}$${Math.abs(x).toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
}
/** UTC clock time of a unix timestamp, with the date when `withDate` (2025-10-10 22:05:59Z). */
function utc(ts: number | null, withDate = false): string {
  if (ts === null) return 'n/a';
  const iso = new Date(ts * 1000).toISOString();
  return `${withDate ? `${iso.slice(0, 10)} ` : ''}${iso.slice(11, 19)}Z`;
}
/** n/d with thousands separators. */
function frac(n: number, d: number): string {
  return `${n.toLocaleString('en-US')}/${d.toLocaleString('en-US')}`;
}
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

/**
 * A paired row (bound best / worst) whose group was written on both sides only because a recall-ask sibling of its pairing
 * family read a paired input (grid.ts RECALL_ASK_FAMILY; membraneRun.ts PairedBy = 'sibling'). Such a row's worst twin equals
 * its best side. Exact per cell (every row of a cell comes from one group): MANIFEST validations.recall_ask.sibling_paired_cells.
 */
function siblingPaired(ctx: AskCtx, r: ReplayRow): boolean {
  if (r.bound === 'none') return false;
  return ctx.e4.membrane.siblingPairedCells.has(r.cell_key) || ctx.e3.membrane.siblingPairedCells.has(r.cell_key);
}

const sibWorstCache = new WeakMap<object, Set<string>>();
/** cell_keys of the bound = worst cells of groups paired by a recall-ask sibling only (their worst side equals their best). */
function siblingWorstCells(ctx: AskCtx): Set<string> {
  let s = sibWorstCache.get(ctx.replays);
  if (!s) {
    s = new Set();
    for (const r of ctx.replays) if (r.bound === 'worst' && siblingPaired(ctx, r)) s.add(r.cell_key);
    sibWorstCache.set(ctx.replays, s);
  }
  return s;
}
/** The tested cell of a clean-story hypothesis row: the last segment of its hyp_id (score.ts cellHypothesis). */
function testedCell(h: HypothesisRow): string { return h.hyp_id.slice(h.hyp_id.lastIndexOf(':') + 1); }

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
  const owner = m.inputs.owner['inputs/oct10'];
  const ownerText = owner
    ? `the owner's raw Oct 10 pull \`inputs/oct10/\` (${owner.files.map((f) => `\`${f.file.split('/').pop()}\` ${f.rows.toLocaleString('en-US')} rows`).join(', ')}; ` +
      `sha256 ${owner.files.every((f) => f.verified) ? 'equal to' : 'NOT equal to'} \`${owner.provenance}\`)`
    : 'no owner files';
  return [
    `# Recall Coverage Dataset — results, release ${m.release}`,
    '',
    `Built ${new Date(m.build_ts * 1000).toISOString()} (${m.build_ts_source}) by \`${m.generator}\` from files committed to this repository only, with no RPC call: ` +
      `${evs.join(', ')}, ${ownerText}, and the pinned membrane-app census \`${(m.inputs.offline['membrane-app']!.commit ?? '?').slice(0, 8)}\` (E1). ` +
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
    `- **E1:** ${ctx.e1.replays.length} census rows: every census account (${ctx.e1.runRows.length}) under mechanism = spec and census_compat, on the owner's raw pull (\`inputs/oct10\`, \`E1_REPLAY_INPUT_TIER = raw\`; its census_compat rows equal evidence.json on ${frac(ctx.e1.parity.rowsEqual, ctx.e1.parity.rows)} rows); ` +
      `${e1mRows(ctx).inc.length + e1mRows(ctx).mem.length} Morpho rows: the observed Liquidate line of ${ctx.e1m.positionRows.length} USD-loop positions and their Membrane counterparts.`,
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
    '## What changed from 0.1.0 to 0.2.0 (proxies retired and kept)',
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

/** The In-short line of the recall ask (spec §8.2 "Recall sizing", OQ-18): every event, both asks, the differences by rule. */
function recallAskInShort(ctx: ResultsContext): string {
  const pairs = askPairs(ctx, 'recall_to_B');
  const per = (['EV-4', 'EV-4s', 'EV-3'] as const).map((ev) => ({ ev, a: askStat(ctx, pairs.filter(ev === 'EV-3' ? askRefE3() : askRefE4(ev))) }));
  const all = callPairs(pairs);
  const fewer = all.filter((p) => p.b.cured === true && p.t.cured !== true);
  const more = all.filter((p) => p.b.cured !== true && p.t.cured === true);
  const why = (ps: AskPair[], dir: 'fewer' | 'more'): string => {
    const m = new Map<string, number>();
    for (const p of ps) { const w = askWhy(ctx, p, dir); m.set(w, (m.get(w) ?? 0) + 1); }
    return [...m].sort((a, b) => b[1] - a[1]).map(([w, n]) => `${w} ${n}`).join(', ') || 'none';
  };
  const a = askStat(ctx, pairs);
  const S = (ps: AskPair[], side: 'b' | 't', f: (r: ReplayRow) => number): number => sum(ps.map((p) => f(p[side])));
  return `- **Recall ask (spec §8.2, OQ-18): full debt (master \`32056e97\` today) vs ${TO_B_NAME}:** on the reference rows (market oracle for E4, Aave Core USDC for E3; master, MR-CODE, 1x, back) ` +
    per.map(({ ev, a }) => `${ev} cures ${a.curedB} / ${a.curedT} of ${a.n} call-replays, recalls ${usd(a.recB)} / ${usd(a.recT)}, sells X ${usd(a.xB)} / ${usd(a.xT)}, pays fees from collateral ${usd(a.feesB)} / ${usd(a.feesT)} and Transmuter fee ${usd(a.tmB)} / ${usd(a.tmT)} over ${a.callsB} / ${a.callsT} keeper calls`).join('; ') +
    `. Over every block that has baseline (${all.length} call-replays, worst sides and 10x lines included; full / to B: X sold ${usd(a.xB)} / ${usd(a.xT)}, fees from collateral ${usd(a.feesB)} / ${usd(a.feesT)}, ` +
    `Transmuter fee ${usd(a.tmB)} / ${usd(a.tmT)}, keeper calls ${a.callsB} / ${a.callsT}) the to-B ask cures fewer in ${fewer.length} (${why(fewer, 'fewer')}; on them it sells X ${usd(S(fewer, 't', (r) => r.exposed_usd))} and takes ` +
    `${usd(S(fewer, 't', fees))} of fees from collateral against ${usd(S(fewer, 'b', fees))}) and more in ${more.length} (${why(more, 'more')}; on them the full-debt ask sells X ${usd(S(more, 'b', (r) => r.exposed_usd))}). ` +
    `A delivered to-B ask lands at B·C/(C − fees): about B on a large position (restored, not de-levered, the rest of P deployed), above B by about B·fees/C on a small one, and above M, ` +
    `still liquidatable at the same price, when the fees exceed C(M − B)/M (with the $${STIPEND_REF_USD} stipend alone: collateral below ${usd(aboveMEdgeUsd(0.88))} at M = 0.88, ${usd(aboveMEdgeUsd(0.96))} at 0.96): ` +
    `${a.aboveMT} of the ${all.length} to-B first landings are above M, and ${a.moreFeesT.length} to-B runs pay more fees from collateral than their full-debt twin (section "Recall ask"). ` +
    'E1: n/a (E = 0, no venue). The ask is pre-fee with no dMin floor; OQ-18 (a) and (b) are open.';
}

/** What release 0.2.3 changed against 0.2.2: recall_to_B (OQ-18) beside baseline in every block, one bound pairing per family. */
function changed023Section(ctx: ResultsContext): string {
  const m = ctx.manifest;
  const st = m.stats as { e4: Record<string, unknown>; e3: Record<string, unknown> };
  const sib = (x: Record<string, unknown>, pol: string): number => ((x.siblingPairedGroups as Record<string, number> | undefined) ?? {})[pol] ?? 0;
  const baseRows = ctx.replays.filter((r) => r.protocol === 'membrane' && r.policy_scenario === 'baseline' && r.event_id !== 'EV-1');
  const sibBase = baseRows.filter((r) => r.bound === 'best' && r.n_calls > 0 && !r.infeasible && siblingPaired(ctx, r) && oneRate(r)).length;
  const pairs = askPairs(ctx, 'recall_to_B');
  const cure = askPairs(ctx, 'recall_to_cure');
  return [
    '## What changed from 0.2.2',
    '',
    table(['0.2.2', '0.2.3'], [
      ['recall_to_B (spec §8.2 recall sizing) defined in the engine, run in no grid block', `the owner's direction of 2026-10-05 (OQ-18, not built) runs beside baseline in every block that has baseline: E4 core (every oracle), carry, transmuter, fill_bounds, size_10x; E3 every block, venue, leg, fill and rate scenario: ` +
        `${pairs.length.toLocaleString('en-US')} recall_to_B rows, each joined to its baseline twin on cell_key (only policy_scenario differs; the build stops if one has no twin)`],
      ['recall_to_cure: not run', `run as the lower bound in the E4 policies block (market oracle, both legs) and every E3 block: ${cure.length.toLocaleString('en-US')} rows`],
      ['the bound pairing (spec §7.2) decided per (spec, cluster)', 'decided per pairing family (baseline, recall_to_B, recall_to_cure of the same cell): when a run of any of them reads a paired input, all are written on both sides, so a pair\'s cell keys differ in policy_scenario alone. ' +
        `E4: ${sib(st.e4, 'baseline')} baseline (spec, cluster) groups, E3: ${sib(st.e3, 'baseline')}, are paired by a sibling only; their worst twin equals their best side on every outcome column (the build checks it), and the 0.2.2 worst-side counts in this file leave them out (${sibBase} such baseline call-replays on the best side, one row per engine run)`],
      ['RESULTS: the recall question answered for the full-debt ask only', 'section "Recall ask: full debt (master today) vs to B (owner direction, not built)": per event and class, cures, X sold (code and consistent form), recall, landing LTV, fees split, Transmuter fee, P left deployed, ΔSALR; where the asks cure differently, by rule, with replay ids'],
      ['replays / hypotheses carry baseline and the 0.2.2 counterfactuals', `replays ${ctx.replays.length.toLocaleString('en-US')} rows, hypotheses ${ctx.hyps.length.toLocaleString('en-US')} rows (recall_to_B cells score as rung 7, change policy:recall_to_B, counted apart in the clean-story line)`],
    ]),
    '',
    `- Every 0.2.2 number in the sections below is unchanged: baseline statements read baseline rows; the worst-side, L₀ > B and clean-story counts leave out the recall-ask rows and the ${siblingWorstCells(ctx).size.toLocaleString('en-US')} worst-twin cells of groups paired only by a recall-ask sibling ` +
      '(MANIFEST `validations.recall_ask.sibling_paired_cells` lists every such cell, both sides, by policy; read their best side as bound = none to reproduce 0.2.2). Table-wide totals (rows per table, MANIFEST `verdict_counts`, `bound_counts`, `label_counts`) include the new rows.',
  ].join('\n');
}

/** What release 0.2.2 changed against 0.2.1: the EV-1 replays on the raw inputs, every figure from the rows. */
function changed022Section(ctx: ResultsContext): string {
  const t = ctx.e1.tierChange;
  const p = ctx.e1.parity;
  const s = ctx.e1.summary;
  const rows: string[][] = [
    ['EV-1 census `replays` and `positions` built on the committed rebuild (evidence.json\'s rounded fields; `E1_REPLAY_INPUT_TIER = committed`)',
      `built on the owner's raw pull (\`E1_REPLAY_INPUT_TIER = raw\`, through the census input-stage port \`src/calibration/rawCensus.ts\`): every census_compat row equals evidence.json (${frac(p.rowsEqual, p.rows)} rows)`],
    [t ? `census_compat includes ${t.committed.includedRows.toLocaleString('en-US')} rows; ${t.committed.excludedFlagFlips} rows flip evidence.json's excluded flag` : 'census_compat included rows on the committed rebuild: not recomputed (--no-gate1)',
      `${s.includedRows.toLocaleString('en-US')} rows, as evidence.json (${s.publishedIncludedRows.toLocaleString('en-US')}); ${s.excludedFlagFlips} flips`],
    [t ? `census closes ${usdc(t.committed.censusClosedUsd)}, the spec mechanism ${usdc(t.committed.engineClosedUsd)} (Δ ${usdc(t.committed.deltaClosedUsd)}); ${t.committed.rowsClosedChanged} rows change their closed amount` : '0.2.1 totals: not recomputed (the committed run needs gate 1; this build ran --no-gate1)',
      `census ${usdc(s.censusClosedUsd)}, spec ${usdc(s.engineClosedUsd)} (Δ ${usdc(s.deltaClosedUsd)}); ${s.rowsClosedChanged} rows change`],
    ['the mechanism correction reported as totals', `split by the contract rule that produces it (MANIFEST \`validations.e1_correction_buckets\`; E1 section)`],
    ['`--no-gate1` writes the tier = committed spec rows', '`--no-gate1` writes the tier = raw spec rows (the replay inputs); the committed tier is written only with gate 1, for its tier = committed hypotheses rows'],
  ];
  const tc = e1TierChangeClaim(ctx);
  return [
    '## What changed from 0.2.1 to 0.2.2',
    '',
    table(['0.2.1', '0.2.2'], rows),
    '',
    ...(tc ? claimBlock(tc) : ['- The 0.2.1 → 0.2.2 comparison needs the committed run (gate 1); this build skipped it (--no-gate1).']),
  ].join('\n');
}

/** What release 0.2.1 changed against 0.2.0 (inputs, rows, rules), every figure from MANIFEST.json and the rows. */
function changed021Section(ctx: ResultsContext): string {
  const m = ctx.manifest;
  const g1 = g1Committed(ctx);
  const gr = g1Raw(ctx);
  const { inc, mem } = e1mRows(ctx);
  const owner = m.inputs.owner['inputs/oct10'];
  const vc = m.verdict_counts;
  const rawRows = sum(Object.entries(vc).filter(([k]) => k.startsWith('gate1:raw:')).map(([, v]) => sum(Object.values(v))));
  const e1mPaths = ctx.e1m.paths.reduce((a, p) => a + p.path.ticks.length, 0);
  const x = ctx.crosscheck;
  return [
    '## What changed from 0.2.0 to 0.2.1',
    '',
    table(['0.2.0', '0.2.1'], [
      ['the owner\'s raw Oct 10 pull (\`inputs/oct10/\`, OQ-14 (i)): in the repo, not read by the build', owner ? `read by the build (${owner.files.map((f) => `\`${f.file.split('/').pop()}\` ${f.rows.toLocaleString('en-US')} rows`).join(', ')}), each file's sha256 checked against \`${owner.provenance}\`` : 'not read'],
      ['gate 1 at tier = committed only', gr ? `tier = raw added: ${rawRows.toLocaleString('en-US')} hypotheses rows (census_compat and spec per census row, \`tier = raw\`); membrane-app's census re-run on the raw pull reproduces evidence.json byte for byte; census_compat passes ${frac(gr.verdicts.rawRule.rowsPass, gr.verdicts.rawRule.rows)} (MANIFEST \`validations.gate1_raw\`)` : 'tier = raw not run (--no-gate1)'],
      [g1 ? `gate 1 census_compat verdict at tier = committed: the literal ±0.005 rule (${g1.verdicts.literal.rowsPass.toLocaleString('en-US')} pass, ${(g1.verdicts.literal.rows - g1.verdicts.literal.rowsPass).toLocaleString('en-US')} miss)` : 'gate 1 census_compat verdict at tier = committed: the literal ±0.005 rule', g1 ? `the rounding-envelope rule, as the amended spec §7.1 / §8.2 say: ${frac(g1.verdicts.envelope.rowsPass, g1.verdicts.envelope.rows)} pass; the literal verdict (${frac(g1.verdicts.literal.rowsPass, g1.verdicts.literal.rows)}) stays in each row's \`result\`` : 'not run'],
      ['E1 Morpho: MQ-7 market counts from \`data/chain/e1\` only', `per-event rows from \`morpho_liquidations.csv\`: ${ctx.e1m.positionRows.length} positions, ${inc.length} observed incumbent rows, ${mem.length} Membrane counterpart rows (${mem.filter((r) => r.infeasible).length} infeasible), ${ctx.e1m.usdLoopCells.length} looper cells, ${e1mPaths} EV-1 oracle_paths rows (the sUSDe/USDT market oracle's price() at every block)`],
      ['the owner\'s files: not cross-checked', `joined to \`data/chain/e1\` on every mainnet row (MANIFEST \`validations.oct10_crosscheck\`): ${x.unexplained} unexplained differences`],
      ['spec-change requests in MANIFEST \`shared_schema_gaps\` (verdict \`incomplete\`, \`positions.venue_id\`, the Aave reserve flags, provenance labels, the mixed-proxy-sides rule, E1 \`m_used = n/a\`)', `spec text now (spec appendix A57; MANIFEST \`shared_schema_gaps_closed\`); ${m.shared_schema_gaps.length} gaps remain: ${m.shared_schema_gaps.filter((g: string) => g.includes('EV-1')).length} from the E1 Morpho rows${m.shared_schema_gaps.some((g: string) => g.startsWith('policy_scenario = recall_to_cure')) ? ', and the recall_to_cure sizing against spec §8.2 (release 0.2.3)' : ''}`],
    ]),
  ].join('\n');
}

// ---------------------------------------------------------------------------------------------------------------
// E1 facts shared by the summary and the E1 section (MANIFEST validations and the written rows)
// ---------------------------------------------------------------------------------------------------------------

interface G1Committed {
  tier: string;
  rows: { total: number; loggedFlips: number; verdictPass: number; verdictEnvelopePass: number; logicDifference: number };
  rowsIncluded: { total: number; categoricalAllMatch: number; usdAllMatch: number; verdictPass: number; verdictEnvelopePass: number };
  verdicts: { literal: { rowsPass: number; rows: number; totalsUnmatched: number; gate: string }; envelope: { rowsPass: number; rows: number; totalsUnexplained: number; gate: string } };
  conclusion: string[];
}
type G1Raw = Gate1RawManifest & {
  committed_gaps: { values: number; matched: number };
  committed_audit: CommittedAudit | null;
  rounding_of_totals: { path: string; published: number; unroundedSum: number; diff: number; rows: number }[];
  published_rounding: Record<string, { decimals: number; rows: number; rerunRoundsToPublished: number; oursRoundsToPublished: number }>;
  census_audits: { csvNaiveSplitAgrees: Record<string, { lines: number; differ: number }>; roundSortAgreesWithBlockOrder: boolean; seedPricedRows: number; seedPriced: SeedPricedAudit };
  walk_inputs: { rows: number; identical: number; ratioCells: number; ratioCellsEqual: number };
};
function g1Committed(ctx: ResultsContext): G1Committed | null {
  return (ctx.manifest.validations.gate1 as G1Committed | null) ?? null;
}
function g1Raw(ctx: ResultsContext): G1Raw | null {
  return (ctx.manifest.validations.gate1_raw as G1Raw | null) ?? null;
}
/** A recomputed raw-tier value by its evidence.json path (gate1-raw-report.json committedGaps), or null. */
function rawGap(ctx: ResultsContext, path: string): RawTotalCheck | null {
  return ctx.e1.gate1Raw?.report.committedGaps.find((t) => t.path === path) ?? null;
}

/** The E1 Morpho rows as written, and the looper position's facts. */
function e1mRows(ctx: ResultsContext): { inc: ReplayRow[]; mem: ReplayRow[] } {
  const rows = ctx.replays.filter((r) => r.event_id === 'EV-1' && r.cluster_id.startsWith('EV-1/morpho/'));
  return { inc: rows.filter((r) => r.protocol === 'morpho'), mem: rows.filter((r) => r.protocol === 'membrane') };
}
interface AfterPullRow { cluster_id: string; size_usd: number; window_class: string; m_value: number; ltv_map: string; t_sale_ts: number | null; exposed_usd: number; fees_usd: number; landing_ltv: number | null; unresolved: string | null; timerStartTs: number; expiryCallTs: number }
/** Short names of the owner-file cross-check rules (oct10Crosscheck.ts), for the In-short line. */
const CROSSCHECK_RULE_SHORT: Readonly<Record<string, string>> = {
  owner_nets_earlier_same_block_repaid_debt: 'pre-position netting',
  owner_nets_earlier_same_block_seized_collateral: 'pre-position netting',
  float_formatting_of_the_same_wad: 'float formatting',
  float_formatting_of_the_same_answer: 'float formatting',
  float_formatting: 'float formatting',
};

/** "Aave 808/902 rows equal in every field, 94 differ by rule (pre_debt_raw 37 pre-position netting, …)". */
function crosscheckRowsLine(name: string, x: { rows: { compared: number; allFieldsEqual: number; differByNamedRule: number; unexplained: number };
  fields: Record<string, { explained: Record<string, number> }> }): string {
  const rules = Object.entries(x.fields).flatMap(([f, t]) => Object.entries(t.explained).map(([rule, n]) =>
    `${f} ${n} ${CROSSCHECK_RULE_SHORT[rule] ?? (rule.startsWith('definition') ? 'definition' : rule.replace(/_/g, ' '))}`));
  return `${name} ${frac(x.rows.allFieldsEqual, x.rows.compared)} rows equal in every field` +
    (x.rows.differByNamedRule ? `, ${x.rows.differByNamedRule} differ by rule (${rules.join(', ')})` : '') +
    (x.rows.unexplained ? `, ${x.rows.unexplained} UNEXPLAINED` : '');
}

function afterPullRows(ctx: ResultsContext): AfterPullRow[] {
  const v = ctx.manifest.validations.e1_morpho as { after_pull?: AfterPullRow[] } | undefined;
  return v?.after_pull ?? [];
}

// ---------------------------------------------------------------------------------------------------------------
// E1 conclusions in the owner's claim form (2026-10-05: "make sure the conclusions state how and why so they can be
// refuted"): the claim, the mechanism that produces it, the rows that show it, what would refute it, and its scope.
// ---------------------------------------------------------------------------------------------------------------

interface Claim { claim: string; how: string; evidence: string; refute: string; scope: string }

/** A conclusion as a Markdown block: the claim, then How / why, Evidence, Refuted if, Does not show. */
function claimBlock(c: Claim): string[] {
  return [`- **Claim.** ${c.claim}`, `  - **How / why:** ${c.how}`, `  - **Evidence:** ${c.evidence}`,
    `  - **Refuted if:** ${c.refute}`, `  - **Does not show:** ${c.scope}`];
}
/** The same conclusion on one line (the In-short list). */
function claimLine(title: string, c: Claim): string {
  return `- **${title}:** ${c.claim} **How:** ${c.how} **Evidence:** ${c.evidence} **Refuted if:** ${c.refute} **Does not show:** ${c.scope}`;
}
/** A salted wallet key shortened for text: `<chain>:<first 12 hex>…` (never a clear address). */
function shortKey(k: string): string {
  const i = k.indexOf(':');
  return `${k.slice(0, i)}:${k.slice(i + 1, i + 13)}…`;
}
function ltvTxt(x: number, d = 4): string { return x.toFixed(d); }

/** C-E1.1: the EV-1 census_compat replay rows equal evidence.json (the replays run on the owner's raw pull). */
function e1ParityClaim(ctx: ResultsContext): Claim {
  const p = ctx.e1.parity;
  const gr = g1Raw(ctx);
  const owner = ctx.manifest.inputs.owner['inputs/oct10'];
  const files = owner ? owner.files.filter((f) => !f.file.endsWith('morpho_liquidations.csv')).map((f) => `\`${f.file.split('/').pop()}\``).join(' + ') : '`inputs/oct10`';
  return {
    claim: `All ${p.rows.toLocaleString('en-US')} EV-1 census replays run on the owner's raw pull (\`E1_REPLAY_INPUT_TIER = raw\`), and every census_compat replay row equals membrane-app's evidence.json row for the same account ` +
      `(${frac(p.rowsEqual, p.rows)} rows, ${frac(p.includedRowsEqual, p.publishedIncludedRows)} included rows, ${p.excludedFlagFlips} excluded-flag flips).`,
    how: `\`src/replay/e1.ts\` rebuilds each account from ${files} (sha256 checked against \`inputs/oct10/PROVENANCE.md\`) through \`src/calibration/rawCensus.ts\`, a port of the census input stage ` +
      '(build-evidence.ts:425-512 parse, :567-622 per account), with no rounding, then walks census_compat (the vendored cureWalk). These files are the census\'s own inputs: ' +
      `membrane-app's build-evidence.ts re-run on them ${gr?.reproduction.byteIdentical ? 'reproduces evidence.json byte for byte' : 'is not run here (--no-gate1)'}. So each row's walk is the census's unrounded walk, and the census's own \`toFixed(2)\` of it is the published cent.`,
    evidence: `on every row sales, first-sale minute, outcome, breaches and the excluded flag are equal (mismatches: ${Object.entries(p.mismatches).map(([f, n]) => `${f} ${n}`).join(', ')}); ` +
      `closed and one-repay USD are equal after \`toFixed(2)\` (largest distance from the published cent $${p.maxCentDistanceUsd.toFixed(6)}). Σ of the rows' cents over the ${p.includedRows.toLocaleString('en-US')} included rows is ${usdc(p.centsSumUsd)}, ` +
      `evidence.json \`meta.cureModel.headline.membraneClosedUsd\` is ${usdc(p.publishedHeadlineUsd)}; Σ unrounded is $${p.unroundedSumUsd.toLocaleString('en-US', { minimumFractionDigits: 6, maximumFractionDigits: 6 })} ` +
      `(the ${usdc(p.centsSumUsd - p.unroundedSumUsd)} is evidence.json summing cent-rounded rows). Filter: \`replays\` with event_id = EV-1 and mechanism = census_compat; MANIFEST \`validations.e1_census_parity\`.`,
    refute: 'a census_compat row of `replays.csv.gz` whose exposed_usd rounds to a cent other than evidence.json\'s membraneClosedUsd for that account, or whose n_calls differs from its sales (`test/replay.e1.raw.test.ts` checks every committed row); ' +
      'or an owner file whose sha256 differs from PROVENANCE.md (the loader refuses to read it).',
    scope: 'that the census models Aave\'s or Membrane\'s liquidation correctly (it sells at the oracle value, with no fee, every minute); it certifies the replay inputs and the walk only.',
  };
}

/** C-E1.2: what moved between release 0.2.1 (committed rebuild) and 0.2.2 (raw inputs), and why. */
function e1TierChangeClaim(ctx: ResultsContext): Claim | null {
  const t = ctx.e1.tierChange;
  if (!t) return null;
  const add = t.flips.filter((f) => f.includedRaw && !f.includedCommitted);
  const fc = sum(add.map((f) => f.censusClosedUsd)), fs = sum(add.map((f) => f.specClosedUsd));
  const dC = t.raw.censusClosedUsd - t.committed.censusClosedUsd, dS = t.raw.engineClosedUsd - t.committed.engineClosedUsd;
  // The HF-rounding explanation holds only when every added row was published at HF = 1 with no rebase on either leg
  // (then LT = HF·D/C = D/C = ltv0 exactly); otherwise the text falls back to the measured values alone.
  const hfOne = add.length > 0 && add.every((f) => f.hfPublished === 1 && f.hfRaw < 1 && f.rebaseColl === 1 && f.rebaseDebt === 1);
  const sameSign = Math.sign(t.raw.deltaClosedUsd) === Math.sign(t.committed.deltaClosedUsd);
  return {
    claim: `Moving the replays from evidence.json's rounded fields (0.2.1) to the raw pull (0.2.2) adds ${add.length} included accounts (${t.committed.includedRows.toLocaleString('en-US')} → ${t.raw.includedRows.toLocaleString('en-US')}) ` +
      `and moves the census total by ${usdc(dC)} (${usdc(t.committed.censusClosedUsd)} → ${usdc(t.raw.censusClosedUsd)}) and the spec total by ${usdc(dS)} (${usdc(t.committed.engineClosedUsd)} → ${usdc(t.raw.engineClosedUsd)}); ` +
      `the mechanism correction ${sameSign ? 'keeps its sign' : 'CHANGES SIGN'} (Δ ${usdc(t.committed.deltaClosedUsd)} → ${usdc(t.raw.deltaClosedUsd)}).`,
    how: 'the census line is LT = HF·D/C (build-evidence.ts:570) and it excludes an account when ltv0 ≤ LT (:615-617). evidence.json writes HF at 6 dp. ' +
      (add.length === 0 ? 'No account joins the included set. '
        : hfOne ? `${add.length} account${add.length > 1 ? 's' : ''} (${[...new Set(add.map((f) => f.chain))].join(', ')}; rebase 1 on both legs) ${add.length > 1 ? 'have' : 'has'} a raw HF of ${add.map((f) => f.hfRaw.toFixed(10)).join(' and ')}, ` +
          `which evidence.json writes as 1.000000: with HF = 1, LT = D/C = ltv0 and the committed rebuild excluded ${add.length > 1 ? 'them' : 'it'}; with the raw HF < 1, ltv0 > LT and the census includes ${add.length > 1 ? 'them' : 'it'}, as evidence.json does. `
        : `${add.length} account${add.length > 1 ? 's' : ''} ${add.length > 1 ? 'have' : 'has'} ltv0 ≤ LT on the rounded inputs and ltv0 > LT on the raw ones (values under Evidence). `) +
      'On every other row the raw inputs lie inside the committed rounding box, so the totals move by input rounding only.',
    evidence: `${add.map((f) => `${shortKey(f.key)} (${f.collSymbol}/${f.debtSymbol}, ${usdc(f.debtUsd)} debt: committed ltv0 ${f.ltv0Committed.toFixed(7)} = LT ${f.lineCommitted.toFixed(7)}; raw ltv0 ${f.ltv0Raw.toFixed(10)} > LT ${f.lineRaw.toFixed(10)}; census ${usdc(f.censusClosedUsd)}, spec ${usdc(f.specClosedUsd)})`).join('; ')}. ` +
      `Census ${usdc(dC)} = ${usdc(fc)} on the ${add.length} added rows + ${usdc(t.common.censusDeltaUsd)} of input rounding on the ${t.common.rows.toLocaleString('en-US')} rows both tiers include; spec ${usdc(dS)} = ${usdc(fs)} + ${usdc(t.common.specDeltaUsd)} ` +
      `(largest single-row move ${usdc(t.common.maxAbsSpecDeltaUsd)}). Rows whose closed amount differs between the mechanisms: ${t.committed.rowsClosedChanged} → ${t.raw.rowsClosedChanged} (${t.closedChangedOnlyRaw} only on the raw inputs, ${t.closedChangedOnlyCommitted} only on the committed). ` +
      `Spec replay rows that sell at one tier only: ${t.specSellsOnlyRaw} on the raw inputs, ${t.specSellsOnlyCommitted} on the committed; a selling spec row is bound_best (the sale at the oracle value), so the replay proxy counts move by that many rows. MANIFEST \`validations.e1_tier_change\`.`,
    refute: 'a raw HF ≥ 1 on either added account (the census would exclude it on the raw inputs too), or a row both tiers include whose raw input lies outside its committed rounding box (gate1-raw-report.json `committedAudit.inputsInsideBox` < rows).',
    scope: 'anything about the mechanism; it accounts for the release-to-release change only.',
  };
}

/** C-E1.3: the mechanism correction on the replay inputs and the rule that produces most of it. */
function e1CorrectionClaim(ctx: ResultsContext): Claim {
  const c = ctx.e1.correction;
  const lock = c.lock;
  const b = (id: string) => c.buckets.find((x) => x.bucket === id)!;
  const lk = b('monotone_lock'), ff = b('fee_first_bad_debt'), xs = b('extra_sales'), tm = b('timer_open_at_grid_end'), ot = b('other');
  const big = lock?.largest ?? null;
  return {
    claim: `On the ${c.includedRows.toLocaleString('en-US')} accounts the census includes, the spec mechanism (master \`${ctx.manifest.code_bases.master.slice(0, 8)}\`, E = 0: no recall venue, so this tests the liquidation path alone) ` +
      `sells ${usd(c.specClosedUsd)} of collateral (X, at the oracle value with no slippage: bound_best) where the census sells ${usd(c.censusClosedUsd)} (Δ ${usd(c.deltaUsd)}); ` +
      `it also pays ${usd(c.specFeesUsd)} of keeper and protocol fees from collateral and writes ${usd(c.specBadDebtUsd)} of bad debt. ${lock ? `${lock.rows} accounts held by the monotone check account for ${usd(lk.deltaUsd)} of Δ, more than all of it.` : ''}`,
    how: 'a liquidation call reverts LiquidationRaisedLtv when it would raise D/C (Cdp.sol:2494-2499). With E = 0 a sale raises D/C when its haircut per repaid dollar (keeper ramp min((L − T)/L, 20%) with T = M·1.04 on the delayed class and M on no-delay, + liqFee 1% + stipend, LiquidationEngine.sol:1821-1835) exceeds 1/L − 1. ' +
      (lock ? `The ${lock.rows} accounts start at LTV ${ltvTxt(lock.ltv0Min, 3)}–${ltvTxt(lock.ltv0Max, 3)} against census lines ${ltvTxt(lock.lineMin, 2)}–${ltvTxt(lock.lineMax, 2)}, so on ${frac(lock.haircutAboveBoundRows, lock.rows)} of them the ramp + liqFee alone exceed the bound at the first call. ` +
        `${lock.flatPathRows} of ${lock.rows} have no price series and run on a held price (E1_NO_SERIES_PATH), so they never reach L ≥ 1, where the seize-all close skips the check (OQ-12); none of the ${lock.rows} is ever sold. ` +
        `The census has no such check and sells ${lock.censusSoldAtT0Rows === lock.rows ? 'each' : `${lock.censusSoldAtT0Rows} of them`} at t0.` : ''),
    evidence: (big ? `the largest, ${shortKey(big.key)} (${big.collSymbol}/${big.debtSymbol}, ${usd(big.debtUsd)} debt, LTV ${ltvTxt(big.ltv0)}, line ${ltvTxt(big.line, 2)}, no price series): ramp ${pct(big.rampRate)} + liqFee 1% > bound ${pct(big.haircutBound, 2)}; ` +
      `the census sold ${usd(big.censusClosedUsd)} at t0, ${pct(big.censusClosedUsd / -lk.deltaUsd)} of the ${lock!.rows} rows' ${usd(-lk.deltaUsd)}. ` : '') +
      (lock ? `Negative control (the same runs with liqFee, stipend and keeper ramp set to 0, e1.ts feeFreeSpecRun): ${frac(lock.feeFreeSellRows, lock.rows)} lock rows sell, ${usd(lock.feeFreeClosedUsd)} against the census's ${usd(lk.censusClosedUsd)} ` +
        `(${lock.feeFreeCensusAmountRows} of them the census amount to 1e-6), so the fee legs are what trips the check. ` : '') +
      `The rest of Δ by mechanism (the E1 section's table): fee-first sales that exhaust collateral ${usd(ff.deltaUsd)} (${ff.rows} rows), extra sales ${signedUsd(xs.deltaUsd)} (${xs.rows} rows), ` +
      `timers still armed when the census grid ends ${usd(tm.deltaUsd)} (${tm.rows} rows), ${ot.rows} rows ${signedUsd(ot.deltaUsd)} not attributed. Filter: \`hypotheses\` with tier = raw, change = spec, and result.spec.outcome = held-raised-ltv-lock; MANIFEST \`validations.e1_correction_buckets\`.`,
    refute: big ? `the ${big.collSymbol}/${big.debtSymbol} account's call at LTV ${ltvTxt(big.ltv0)} does not raise D/C (ramp + liqFee ≤ ${pct(big.haircutBound, 2)}), or a price series for ${big.collSymbol} on Oct 10 takes it to L ≥ 1 inside the grid; either lets it sell and shrinks Δ by up to ${usd(big.censusClosedUsd)}.`
      : 'a lock row whose first call does not raise D/C.',
    scope: 'recall (E = 0); a sale price (bound_best); what the no-series accounts would do on a real price path (the held price is an assumption); any rate or frequency: the event is a scenario, not a probability.',
  };
}
/** Signed compact dollars with a leading + for gains (usd() writes a typographic minus for losses). */
function signedUsd(x: number): string { return x >= 0 ? `+${usd(x)}` : usd(x); }

function bluntSummary(ctx: ResultsContext): string[] {
  const rows = ctx.replays;
  const c = ctx.e4.incumbent.check;
  const e4m = sel(rows, { ...E4_REF, event_id: 'EV-4' }).filter((r) => !r.infeasible);
  const calls = e4m.filter((r) => r.n_calls > 0);
  const anyE4 = sel(rows, { protocol: 'membrane', event_id: 'EV-4', fill_rule: 'back', tm_scenario: 'TM-unbound', policy_scenario: 'baseline', size_line: '1x' })
    .filter((r) => !r.infeasible && r.n_calls > 0 && oneRate(r));
  const anyE4Worst = sel(rows, { protocol: 'membrane', event_id: 'EV-4', fill_rule: 'back', tm_scenario: 'TM-unbound', policy_scenario: 'baseline', size_line: '1x', bound: 'worst' })
    .filter((r) => !r.infeasible && r.n_calls > 0 && oneRate(r) && !siblingPaired(ctx, r));
  // Paired groups whose OWN runs read a paired input (a group paired only by its recall_to_B / recall_to_cure sibling has a
  // worst twin equal to its best side: membraneRun.ts PairedBy), so these counts are the 0.2.2 ones.
  const pairedBest = anyE4.filter((r) => r.bound === 'best' && !siblingPaired(ctx, r));
  const e3 = sel(rows, { protocol: 'membrane', event_id: 'EV-3', policy_scenario: 'baseline' }).filter((r) => !r.infeasible);
  const e3inc = sel(rows, { protocol: 'aave', event_id: 'EV-3' });
  const hvAll = ctx.hyps.filter((h) => h.change !== 'census_compat' && h.change !== 'spec');
  // the 0.2.2 cells (baseline and the other counterfactuals); the recall-ask cells are counted apart below
  const sibW = siblingWorstCells(ctx);
  const hv = hvAll.filter((h) => !RECALL_ASK_CHANGES.has(h.change) && !sibW.has(testedCell(h)));
  const hvSib = hvAll.filter((h) => !RECALL_ASK_CHANGES.has(h.change) && sibW.has(testedCell(h)));
  // recall_to_B cells on the same footing as baseline: the worst cells of groups paired only by a sibling (worst = best) left out
  const hvB = hvAll.filter((h) => h.change === 'policy:recall_to_B' && !sibW.has(testedCell(h)));
  const hvSibB = hvAll.filter((h) => h.change === 'policy:recall_to_B' && sibW.has(testedCell(h)));
  const cnt = (ev: string, v: string): number => hv.filter((h) => h.hyp_id.startsWith(`${ev}:`) && h.verdict === v).length;
  const cntB = (ev: string, v: string): number => hvB.filter((h) => h.hyp_id.startsWith(`${ev}:`) && h.verdict === v).length;
  const e3Seed = sel(e3, { rate_scenario: 'MR-DESIGN-a-seed', ov_scenario: 'ov0', venue_id: E3_AAVE_USDC_VENUE, return_leg: 'master', fill_rule: 'back' });
  const dE3 = e3Seed.map((r) => ctx.e3.membrane.delta.get(r.replay_id)).filter((x): x is number => x !== undefined);
  const g1 = g1Committed(ctx);
  const ev4Obs = sel(rows, { protocol: 'morpho', event_id: 'EV-4', bound: 'none' });
  const landing = calls.filter((r) => r.landing_ltv !== null).map((r) => r.landing_ltv as number);
  // baseline and the 0.2.2 counterfactuals (the recall-ask twins start at the same LTVs; counted apart in their section)
  const memFeas = sel(rows, { protocol: 'membrane' }).filter((r) => !r.infeasible && r.m_value !== null && r.event_id !== 'EV-1' && !RECALL_ASK_POLICIES.has(r.policy_scenario));
  const memAbove = memFeas.filter(aboveB);
  const ur = e3UsdeRange(ctx.e3.inputs);
  const e3Calls = e3.filter((r) => r.n_calls > 0);
  const e3Worst = sel(rows, { protocol: 'membrane', event_id: 'EV-3', policy_scenario: 'baseline', bound: 'worst' }).filter((r) => !r.infeasible && !siblingPaired(ctx, r));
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
      (() => {
        const h = askHeadline(ctx, 'EV-4');
        const tc = callPairs(askPairs(ctx, 'recall_to_B').filter(askRefE4('EV-4')));
        return `${TO_B_NAME[0]!.toUpperCase()}${TO_B_NAME.slice(1)}, the ask D − B·C on the same rows: ${h.curedT} of ${h.n} cure (${h.fewer.length} fewer, ${h.more.length} more; section "Recall ask"), ` +
          `X = ${usd(h.xT)} sold, recalled ${usd(h.recT)} instead of ${usd(h.recB)}, landing LTV median ${ltv4(h.landT)}, fees from collateral median ${usd(med(tc.map((p) => fees(p.t))))} per call-replay ` +
          `(${usd(h.feesT)} in all against ${usd(h.feesB)}, over ${h.callsT} keeper calls against ${h.callsB}), master Transmuter fee ${usd(h.tmT)} instead of ${usd(h.tmB)}; ` +
          `${h.aboveMT} of the ${h.n} first landings are above M (small positions whose fees exceed C(M − B)/M: still liquidatable, so they are called again). `;
      })() +
      `Over every oracle, class and leg of the baseline cells, ${anyE4.filter((r) => r.cured).length} of ${anyE4.length} EV-4 call-replays cure (one row per engine run; ` +
      `carry rows: master \`32056e97\` liquidation with the Carry \`236cdf97\` return leg, bonds and rates, not one system on any branch yet). ` +
      `${pairedBest.length} of them read bbqUSDC past the pull end or the sale model; on their worst side (bbqUSDC pays nothing after t0 + 600, the SY leg sold on Curve) ` +
      `${anyE4Worst.filter((r) => r.cured).length} of ${anyE4Worst.length} cure. ` +
      (() => {
        // the same cells under the to-B ask; the worst side counts every written worst pair, including the cells whose full-debt
        // worst twin equals its best side (paired only because the to-B or to-cure sibling read a paired input)
        const e4p = callPairs(askPairs(ctx, 'recall_to_B').filter((p) => p.t.event_id === 'EV-4' && p.t.size_line === '1x' && p.t.fill_rule === 'back' && p.t.tm_scenario === 'TM-unbound'));
        const best = askStat(ctx, e4p.filter((p) => p.t.bound !== 'worst'));
        const worst = askStat(ctx, e4p.filter((p) => p.t.bound === 'worst'));
        const sibN = e4p.filter((p) => p.t.bound === 'worst' && siblingPaired(ctx, p.b)).length;
        return `${TO_B_NAME[0]!.toUpperCase()}${TO_B_NAME.slice(1)} on the same cells: ${best.curedT} of ${best.n} cure (full debt ${best.curedB}), X ${usd(best.xB)} / ${usd(best.xT)} sold; ` +
          `on the worst side, counting the ${sibN} pairs whose full-debt worst twin equals its best side (written on both sides because the to-B or to-cure sibling read a paired input), ` +
          `full debt / to B cure ${worst.curedB} / ${worst.curedT} of ${worst.n} and sell X ${usd(worst.xB)} / ${usd(worst.xT)}, fees from collateral ${usd(worst.feesB)} / ${usd(worst.feesT)}.`;
      })(),
    `- **E3, incumbent:** ${e3inc.length} pure USD loops on Aave Core (${usd(sum(e3inc.map((r) => r.size_usd)))} of USDC/USDT debt) paid the observed variable rate through the lock ` +
      `(USDC borrow index +${pct(ctx.e3.incumbent.check.borrowGrowth.usdc, 3)}, USDT +${pct(ctx.e3.incumbent.check.borrowGrowth.usdt, 3)} over the window); none reached HF < 1 ` +
      `(lowest ${ctx.e3.incumbent.check.minHf.toFixed(4)}) and no LiquidationCall hit them. Median loop SALR ${bps(med(e3inc.map((r) => r.salr_bps as number)))} over the window.`,
    `- **E3, Membrane:** on the P0 oracle (spec §8.2 membrane_core, bound_best: convertToAssets × the 3,600 s TWAP of USDe on its deepest Curve pool, pulled every 25 blocks; ` +
      `USDT / DAI underlyings at $1; recall runs CuratorVault → DeploymentVault → Aave Core USDC or steakUSDC) the USDe TWAP stayed within ${spct(ur.min - 1, 3)} … ${spct(ur.max - 1, 3)} of its start value. ` +
      (e3Calls.length === 0 ? `0 of ${e3.length} feasible replays call, so on this oracle the E3 result is the spread, not recall. `
        : `Of ${e3.length} feasible replays, ${e3CallText(e3, e3Worst)}`) +
      'The P0 oracle is always safe by spec, so a halt or a deeper DEX price is not tested. ' +
      `Under MR-DESIGN-a-seed (ov0, master, Aave Core USDC venue) the median ΔSALR is ${bps(med(dE3))} over the ${days(ctx)} days. ` +
      (() => {
        const h = askHeadline(ctx, 'EV-3');
        return h.n ? `${TO_B_NAME[0]!.toUpperCase()}${TO_B_NAME.slice(1)} on the Aave Core USDC rows: ${h.curedT} of ${h.n} cure, recalled ${usd(h.recT)} instead of ${usd(h.recB)}, landing LTV median ${ltv4(h.landT)}, X = ${usd(h.xT)} sold.` : '';
      })(),
    recallAskInShort(ctx),
    `- **L₀ > B:** ${memAbove.length} of ${memFeas.length} feasible E4/E3 Membrane replays (baseline and the 0.2.2 counterfactuals) start above B = M − 3pp: they are feasible only because 93% (B) is not a borrow limit on master; ` +
      'a borrower can borrow up to M and be liquidated on the next accrual tick (OQ-16).',
    `- **Clean-story test:** E4 cells: ${cnt('e4', 'near_miss')} near_miss, ${cnt('e4', 'miss')} miss, ${cnt('e4', 'incomplete')} incomplete; E3 cells: ${cnt('e3', 'near_miss')} near_miss, ` +
      `${cnt('e3', 'miss')} miss, ${cnt('e3', 'incomplete')} incomplete; E1 cells: ${cnt('e1', 'incomplete')} incomplete (no E1 SALR or calm history), ${cnt('e1', 'miss')} miss (every member infeasible). ` +
      'No cell can pass before the owner signs a one-sentence story: a near_miss is a cell whose Real, Material and Honest tests pass. ' +
      `recall_to_B cells (owner direction 2026-10-05, not built; counted apart): E4 ${cntB('e4', 'near_miss')} near_miss, ${cntB('e4', 'miss')} miss, ${cntB('e4', 'incomplete')} incomplete; ` +
      `E3 ${cntB('e3', 'near_miss')} near_miss, ${cntB('e3', 'miss')} miss, ${cntB('e3', 'incomplete')} incomplete. ` +
      `The worst-side cells of groups paired only by a sibling of their recall-ask family (baseline ${hvSib.length}, recall_to_B ${hvSibB.length}) are scored in \`hypotheses\` too and left out of both tallies here (their worst side equals their best; MANIFEST \`validations.recall_ask.sibling_paired_cells\`).`,
    claimLine('E1, Aave census replays on the owner\'s raw pull (gate 1, spec §8.2)', e1ParityClaim(ctx)),
    (() => {
      const gr = g1Raw(ctx);
      const au = gr?.committed_audit ?? null;
      const resid = gr ? sum(Object.values(gr.rows.residuals).map((x) => x ?? 0)) : 0;
      return `- **E1, gate 1 at both tiers:** ` +
        (g1 ? `at tier = committed (evidence.json's own rounded fields) gate 1 ${g1.verdicts.envelope.gate === 'pass' ? 'passes' : 'does NOT pass'} on the spec's rounding-envelope rule ` +
          `(${frac(g1.verdicts.envelope.rowsPass, g1.verdicts.envelope.rows)} rows); the literal ±0.005 USD rule passes ${frac(g1.verdicts.literal.rowsPass, g1.verdicts.literal.rows)} rows, because evidence.json's fields round the inputs too. ` : 'gate 1 not run (--no-gate1). ') +
        (gr ? `At tier = raw (the owner's raw pull, the replay inputs) census_compat passes ${frac(gr.verdicts.rawRule.rowsPass, gr.verdicts.rawRule.rows)} rows on the spec's 1e-9 rule and ` +
          `${frac(gr.verdicts.literal.rowsPass, gr.verdicts.literal.rows)} on the literal ±0.005 rule (${resid} residuals): gate 1 at tier = raw ${gr.verdicts.rawRule.gate === 'pass' ? 'PASSES' : 'does NOT pass'}` +
          (au ? `; ${frac(au.committedLiteralMissRowsPassingRaw, au.committedLiteralMissRows)} committed-tier literal misses pass at tier = raw, so they were input rounding.` : '.') : '');
    })(),
    claimLine('E1, mechanism correction on the replay inputs', e1CorrectionClaim(ctx)),
    (() => {
      const x = ctx.crosscheck;
      return `- **E1, the owner's files against the E1 chain pull:** they match on every mainnet row both hold (Aave ${frac(x.aave.join.matched, x.aave.join.chain)}, Morpho ${frac(x.morpho.join.matched, x.morpho.join.chain)} in EV-1, ` +
        `Chainlink rounds ${frac(x.chainlink.join.matched, x.chainlink.join.owner)}), and every field is equal or differs by a named, row-checked rule: ` +
        `${crosscheckRowsLine('Aave', x.aave)}; ${crosscheckRowsLine('Morpho', x.morpho)}; ${crosscheckRowsLine('Chainlink', x.chainlink)}; ${x.unexplained} unexplained differences.`;
    })(),
    (() => {
      const m = ctx.e1m;
      const { inc, mem } = e1mRows(ctx);
      const looper = m.positions.find((p) => p.isLooper) ?? null;
      if (!looper) return `- **E1, Morpho USD loops (MQ-7):** ${m.mq7.answer} No looper (debt ≥ $1,000) among the EV-1 USD-loop liquidations.`;
      const li = inc.find((r) => r.cluster_id === looper.row.cluster_id && r.size_usd === looper.row.size_usd) ?? null;
      const line = mem.find((r) => r.cluster_id === looper.row.cluster_id && r.m_used === 'n/a' && r.m_value === looper.lltv && !r.infeasible) ?? null;
      const armed = afterPullRows(ctx).filter((a) => a.cluster_id === looper.row.cluster_id);
      const scale = 1 / (1 - looper.start.ltv);
      const q = m.mq7;
      return `- **E1, Morpho USD loops (MQ-7; the owner's \`morpho_liquidations.csv\` and \`data/chain/e1\`):** ${q.marketPriced.length} of the ${q.usdeFamilyMarkets} USDe-family Morpho markets on mainnet ` +
        `priced collateral with a market-price oracle; ${q.liquidatedMarketPriced.markets} of them had liquidations in EV-1 (${q.marketPriced.filter((x) => x.liquidations > 0).map((x) => `${x.collateral}/${x.loan} ${x.lltv}`).join(', ')}: ` +
        `${q.liquidatedMarketPriced.logs} Liquidate logs, ${usdc(q.liquidatedMarketPriced.repaidUsd)} repaid, ${usdc(q.liquidatedMarketPriced.badDebtUsd)} bad debt); the ${q.fixedOrFundamental.markets} fixed- or fundamental-priced markets had ` +
        `${q.fixedOrFundamental.liquidations}. The CSV's ${frac(m.csvVsChain.matched, m.csvVsChain.csvMainnetInWindow)} mainnet EV-1 rows equal the chain's Liquidate logs. The one looper (${looper.row.collateral}/${looper.loanSymbol}, ` +
        `LLTV ${looper.lltv}, ${usd(looper.row.size_usd)} debt, LTV ${looper.start.ltv.toFixed(4)} at the EV-1 start) ` +
        (li ? `was liquidated at ${utc(li.t_sale_ts)} (${li.breach_to_sale_s === null ? 'HF never < 1 on the oracle path' : li.breach_to_sale_s === 0 ? 'in the block where it first reached HF < 1, on the oracle\'s price() at every block' : `${(li.breach_to_sale_s / 60).toFixed(0)} min after it first reached HF < 1, on the oracle\'s price() at every block`}): ` +
          `${usd(li.exposed_usd)} repaid, ${usd(li.liq_discount_usd)} lost to the liquidation incentive (${pct(li.liq_discount_usd / looper.start.equityUsd)} of its ${usd(looper.start.equityUsd)} equity), ${usd(li.bad_debt_usd)} bad debt. ` : '') +
        `Its Membrane counterparts (master \`${ctx.manifest.code_bases.master.slice(0, 8)}\`; E = 0, so no recall; the sale at the oracle value with no slippage, bound_best) post that equity as collateral ` +
        `(spec §11 step 3), about ${scale.toFixed(1)}× smaller than the loop` +
        (line ? `; at the E1 line point (M = LLTV, ${line.window_class}, same LTV, debt ${usd(line.size_usd)}${aboveB(line) ? '; it starts above B = M − 3pp, feasible only because B is no borrow limit on master, OQ-16' : ''}) the counterpart ` +
          `${line.exposed_usd > 0 ? `sells ${usd(line.exposed_usd)} of collateral at ${utc(line.t_sale_ts)} and pays ${usd(fees(line))} of keeper and protocol fees (landing LTV ${line.landing_ltv?.toFixed(4) ?? 'n/a'})` : 'does not sell'}` : '') +
        `; ${armed.length} of its delayed-class runs are still armed when EV-1 ends, so their rows hold no sale (the expiry on observed prices past the pull is a diagnostic).`;
    })(),
    `- **Proxy sides:** ${mixed} engine runs have inputs on both proxy sides (e.g. the AMM-only PT sale, bound_worst, with the SY leg at NAV, bound_best); spec §7.1 labels them bound_worst (the highest). ` +
      'Such a row bounds the outcome on neither side: never quote it as a best or a worst case (spec §7.1). Every carry row is bound_worst through bridge_required_usd (the tracked-AUM exposure upper bound).',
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
    // own-paired groups only (a sibling-paired worst twin equals its best side; membraneRun.ts PairedBy)
    const paired = wc.filter((r) => r.bound === 'best' && !siblingPaired(ctx, r));
    const worst = wc.map((r) => (r.bound === 'best' && !siblingPaired(ctx, r) ? worstOf.get(twinKey(r)) ?? null : r)).filter((r): r is ReplayRow => r !== null && r.n_calls > 0);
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
  // Baseline (the full-debt ask of master today); recall_to_B / recall_to_cure have their own section (Recall ask).
  const memAll = sel(rows, { protocol: 'membrane', event_id: 'EV-3', policy_scenario: 'baseline' }).filter((r) => !r.infeasible);
  const memWorst = sel(rows, { protocol: 'membrane', event_id: 'EV-3', policy_scenario: 'baseline', bound: 'worst' }).filter((r) => !r.infeasible && !siblingPaired(ctx, r));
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

/** Spec §14, every item, in the spec's order (wording shortened; the spec is the authority). */
export const CLAIM_CONSTRAINTS: readonly string[] = [
  'Name the code base: a master line says master `32056e97`; a carry line says "master `32056e97` liquidation with the Carry `236cdf97` return leg, bonds and rates; ' +
    'not one system on any branch yet". The no-delay class, the paid recall-only lane and the monotone check exist on master only.',
  'Never say the spread cannot go negative (covered debt accrues 0% on both, but venue losses reach depositors; do not cite `docs/CARRY-SPINE-DESIGN.md:125`).',
  'No bond pays a borrower\'s negative spread, on either code base; do not say "bonds were dropped" (OQ-5).',
  'Never say the curator bond covers venue losses: it returns about bond/AUM of a realized loss, pro rata; say "partly, pro rata" (OQ-11).',
  'Never say lender yield is guaranteed: the lender bridge is required but its vault debit is not wired.',
  'The exposed slice is sold from collateral: say so, in dollars. A recall that cures still pays the keeper and protocol fee from collateral: say that too.',
  'Borrow cost is not 0%: quote the scenario (MR-DESIGN here); if quoting the code, list what deploying costs (protocol and curator legs, the Transmuter fee on recall, ' +
    'the DV buffer pre-conversion fee, liquidation fees, and on Carry the stress surcharge on undeployed debt).',
  'Name the return-leg fee: master 1–5% on the recall conversion, Carry 0 there; on both, each DV pays the public Transmuter fee when it pre-converts half its buffer to CDT ' +
    '(`rebalanceBuffer`, `DeploymentVaultBase.sol:711`), and the recall probe haircuts 5% (B15).',
  'No DEX return leg: no code base has one (§11.8.3); do not describe one as current or planned until OQ-17 is ruled.',
  'The four events are scenarios, not probabilities.',
  'Never promise an 8h window at the 96% line: on master launch USD collateral is no-delay; an 8h window exists on owner-listed segments at cap ≤ 90% and, in today\'s code, ' +
    'on autonomous listings. Do not claim it for an autonomous listing inside its 90-day onboarding window (owner Ruling E removes the delay there; not built); after graduation ' +
    'give M, and say that while w = 0.95 the keeper gets only the stipend below T on master (B12).',
  '93% is not a borrow limit: on master a borrower can borrow up to the 96% line and be liquidated on the next accrual tick (OQ-16); never present B = M − 3pp as the borrow limit.',
  'Say what a partial recall does: on today\'s code a mid-window partial recall is rolled back; a committed partial recall is an owner-proposed change that is not built (OQ-2).',
  'Say that recall closes the loop: recall pulls up to the whole debt at breach, so a cured position is de-levered, not restored. The owner\'s direction (2026-10-05, OQ-18) is to ask only down to B: ' +
    'describe it only as a planned change that is not built, and quote it from recall_to_B rows.',
  'Name the venue chain: the `CuratorVault`, its DeploymentVault, then the external venue under it.',
];

/** The verdict-table name of a hypothesis change: recall_to_B and recall_to_cure apart from the other counterfactuals. */
function changeLabel(change: string): string {
  if (change === 'policy:recall_to_B') return 'recall_to_B (owner direction 2026-10-05, not built)';
  if (change === 'policy:recall_to_cure') return 'recall_to_cure (lower bound, counterfactual)';
  return change.startsWith('policy:') ? 'policy counterfactual' : change;
}
const RECALL_ASK_CHANGES: ReadonlySet<string> = new Set(['policy:recall_to_B', 'policy:recall_to_cure']);
const RECALL_ASK_POLICIES: ReadonlySet<string> = new Set(['recall_to_B', 'recall_to_cure']);

function scoringSection(ctx: ResultsContext): string {
  const sibW = siblingWorstCells(ctx);
  // the worst-side cells of groups paired only by a recall-ask sibling duplicate their best side: counted on a line of their own
  const hvAll = ctx.hyps.filter((h) => h.change !== 'census_compat' && h.change !== 'spec');
  const hv = hvAll.filter((h) => !sibW.has(testedCell(h)));
  const by = new Map<string, number>();
  for (const h of hvAll) {
    const sib = sibW.has(testedCell(h)) ? ', worst twin of a sibling-paired group' : '';
    const k = `${h.hyp_id.split(':')[0]} / ${changeLabel(h.change)}${sib} / ${h.verdict}`;
    by.set(k, (by.get(k) ?? 0) + 1);
  }
  const reasons = new Map<string, number>();
  for (const h of hv) {
    if (h.verdict === 'near_miss' || RECALL_ASK_CHANGES.has(h.change)) continue;
    const k = h.notes.replace(/^no story: /, '').replace(/\(worst sibling margin [^)]*\)/, '(margin < 0)').replace(/MR-DESIGN sibling \S+ is/, 'an MR-DESIGN sibling is');
    reasons.set(k, (reasons.get(k) ?? 0) + 1);
  }
  // near_miss cells of the 0.2.2 set (baseline and the other counterfactuals); the recall-ask cells are in the verdict table only
  const near = hv.filter((h) => h.verdict === 'near_miss' && !RECALL_ASK_CHANGES.has(h.change)).map((h) => ({ h, r: JSON.parse(h.result) as Record<string, unknown> }));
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
    '- **Claim constraints (spec §14) for any story drawn from these rows:**',
    ...CLAIM_CONSTRAINTS.map((c) => `  - ${c}`),
  ].join('\n');
}

function e1Section(ctx: ResultsContext): string {
  const e = ctx.e1;
  const g1 = g1Committed(ctx);
  const gr = g1Raw(ctx);
  const lines = ['## E1 (Oct 10–11 2025: the Aave census, the owner\'s raw pull, the E1 chain pull, Morpho USD loops)', ''];

  // ---- gate 1 at both tiers ----
  lines.push('### Gate 1 (spec §8.2): census_compat against membrane-app\'s census, at both tiers', '');
  const tierRows: (string | number)[][] = [];
  if (g1) {
    tierRows.push(['committed', 'evidence.json\'s rounded fields + prices-1m.json', 'rounding envelope: categorical exact, USD ±0.005 of the published value for some input in the row\'s committed rounding box',
      frac(g1.verdicts.envelope.rowsPass, g1.verdicts.envelope.rows), frac(g1.verdicts.literal.rowsPass, g1.verdicts.literal.rows),
      `${g1.verdicts.envelope.totalsUnexplained} unexplained by rounding (${g1.verdicts.literal.totalsUnmatched} outside ±0.005)`, g1.verdicts.envelope.gate]);
  }
  if (gr) {
    tierRows.push(['raw', gr.inputs.map((f) => `\`${f.file.split('/').pop()}\``).join(' + ') + ' + prices-1m.json', 'categorical exact, USD within 1e-9 relative of the unrounded census re-run',
      frac(gr.verdicts.rawRule.rowsPass, gr.verdicts.rawRule.rows), frac(gr.verdicts.literal.rowsPass, gr.verdicts.literal.rows),
      `${gr.totals.matchPublished}/${gr.totals.recomputed} recomputed meta values equal (${gr.verdicts.rawRule.totalsUnmatched} unmatched)`, gr.verdicts.rawRule.gate]);
  }
  if (tierRows.length) {
    lines.push(table(['tier', 'inputs', 'rule (the hypotheses verdict)', 'rows pass', 'literal ±0.005 rows pass', 'meta totals', 'gate 1'], tierRows), '');
  } else {
    lines.push('_Gate 1 not run (--no-gate1)._', '');
  }
  if (g1) {
    lines.push(`- **tier = committed:** ${g1.conclusion[0] ?? ''} The census_compat hypotheses rows carry the rounding-envelope verdict, the spec's rule at this tier (§7.1, §8.2), ` +
      `and record the literal verdict in \`result\`. The committed files round the inputs as well as the outputs: healthFactor at 6 dp moves B by about 4e-7, about 2e-6 × collateral ` +
      'in repay, so a literal cent match is out of reach on most rows above about $2.5k of collateral (data/calibration/gate1-summary.md).');
  }
  if (gr) {
    const au = gr.committed_audit;
    const pr = Object.values(gr.published_rounding);
    const prRows = sum(pr.map((x) => x.rows));
    const prOk = sum(pr.map((x) => Math.min(x.rerunRoundsToPublished, x.oursRoundsToPublished)));
    const head = gr.rounding_of_totals.find((t) => t.path === 'meta.cureModel.headline.membraneClosedUsd') ?? null;
    const resid = sum(Object.values(gr.rows.residuals).map((x) => x ?? 0));
    const maxPub = Math.max(...Object.values(gr.rows.maxAbsDiffPublished));
    const maxRel = Math.max(...Object.values(gr.rows.maxRelDiffRerun));
    const ca = gr.census_audits;
    lines.push(`- **tier = raw:** the inputs are the owner's files (${gr.inputs.map((f) => `\`${f.file.split('/').pop()}\` ${f.rows.toLocaleString('en-US')} rows, sha256 ${f.verified ? 'equal to' : 'NOT equal to'} PROVENANCE.md`).join('; ')}). ` +
      `membrane-app's build-evidence.ts (vendored at \`28c674d1\`; adapted only in its file paths and imports, plus an additive capture of the unrounded rows) re-run on them ${gr.reproduction.byteIdentical ? 'reproduces' : 'does NOT reproduce'} evidence.json byte for byte ` +
      `(sha256 \`${gr.reproduction.rerunDocSha256.slice(0, 16)}…\`, ${gr.reproduction.leaves.total.toLocaleString('en-US')} JSON leaves, ${gr.reproduction.leaves.differ} differ). ` +
      `census_compat on the raw inputs: categorical fields equal on ${frac(gr.rows.categoricalAllMatch, gr.rows.total)} rows, USD fields at most ${maxRel === 0 ? '0' : maxRel.toExponential(1)} relative from the unrounded re-run ` +
      `and at most $${maxPub.toFixed(6)} from the published cents; ${resid} residual mismatches (evidence_rounding, input_drift, census_bug, logic_difference). ` +
      `The census code audits find no census bug on this data: its naive CSV split reads every line as RFC 4180 does (${Object.entries(ca.csvNaiveSplitAgrees).map(([f, x]) => `${f} ${x.lines - x.differ}/${x.lines}`).join(', ')}), ` +
      `and its round-log order ${ca.roundSortAgreesWithBlockOrder ? 'is' : 'is NOT'} block order. Rows that price a leg from the seed (prices-1m.json minute 0, written at the grid's decimals) because no in-window round precedes them, per census run: ` +
      `${seedRunsText(ca.seedPriced)}; meta.anchor points read off the seed, per round rule: ${Object.entries(ca.seedPriced.anchorRules).map(([k, x]) => `${k} ${x.seedPricedPoints}/${x.points}`).join(', ')}` +
      ` (the seeds equal the chain's last round before the window at the grid's decimals, oct10-crosscheck.json).`);
    const settled: string[] = [];
    if (au) {
      settled.push(`all ${frac(au.committedLiteralMissRowsPassingRaw, au.committedLiteralMissRows)} committed-tier literal misses (${frac(au.resolvedByRaw, au.mismatchFields)} mismatched fields on ${au.mismatchRows} rows) pass: they were input rounding, not mechanism. ` +
        `The raw inputs lie inside the committed rounding box on ${frac(au.inputsInsideBox, au.rows)} rows; the committed cause label names an input that alone breaks the match on ${frac(au.labelAgrees, au.mismatchFields)} fields ` +
        `(the rest: ${Object.entries(au.labelOtherCause).map(([k, v]) => `${k.replace(' -> ', ' → ')} ${v}`).join(', ') || 'none'})`);
    }
    if (g1) {
      settled.push(`the categorical flips of the committed rebuild do not occur: categorical fields equal on ${frac(gr.rows.categoricalAllMatch, gr.rows.total)} rows (committed tier: ${frac(g1.rows.total - g1.rows.loggedFlips, g1.rows.total)}), ` +
        `and census_compat includes ${gr.rowsIncluded.total.toLocaleString('en-US')} rows, as evidence.json does (the committed rebuild: ${e.tierChange ? e.tierChange.committed.includedRows.toLocaleString('en-US') : 'n/a'}; the replays now run on these raw rows, What changed from 0.2.1 to 0.2.2)`);
    }
    const anchor = rawGap(ctx, 'meta.anchor.residualByBlockRule.N-1.medianAbsPct');
    const anchorP90 = rawGap(ctx, 'meta.anchor.residualByBlockRule.N-1.p90AbsPct');
    const wPriced = rawGap(ctx, 'meta.sensitivity.wstethMarketFeedMembraneClosedUsd.priced');
    const wMovers = rawGap(ctx, 'meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.length');
    const aaveAnch = rawGap(ctx, 'meta.sensitivity.aaveAnchored.priced.membraneClosedUsd');
    settled.push(`${frac(gr.committed_gaps.matched, gr.committed_gaps.values)} values the committed tier could not reproduce now equal both the published and the re-run value` +
      (anchor ? `: the round-log anchor residuals (N−1 rule: median |residual| ${String(anchor.ours)}%${anchorP90 ? `, p90 ${String(anchorP90.ours)}%` : ''})` : '') +
      (wPriced ? `, the wstETH market-feed sensitivity (priced ${usdc(Number(wPriced.ours))}${wMovers ? `, ${String(wMovers.ours)} movers` : ''}` +
        `${gr.census_audits.seedPriced.runs.wstethMarket?.seedPricedRows ? `; ${gr.census_audits.seedPriced.runs.wstethMarket.seedPricedRows} of its rows price the STETH/ETH leg from the seed, as the census does` : ''})` : '') +
      (aaveAnch ? `, the Aave-anchored sensitivity (priced ${usdc(Number(aaveAnch.ours))})` : '') +
      `; in all, ${frac(gr.totals.matchPublished, gr.totals.recomputed)} recomputed meta totals and sensitivity scalars equal the published ones`);
    settled.push(`every published per-row number is the census's own rounding of the unrounded value (${frac(prOk, prRows)} field-rows), so the 5 dp liqLine and ltv0 are rounding, not a different computation` +
      (head ? `; evidence.json sums cent-rounded rows: the unrounded headline membraneClosedUsd is $${head.unroundedSum.toLocaleString('en-US', { minimumFractionDigits: 6, maximumFractionDigits: 6 })} against the published ${usdc(head.published)} (rounding, not a mismatch)` : ''));
    lines.push('- **What tier = raw settled that tier = committed could not:**', ...settled.map((x) => `  - ${x}.`));
  }

  // ---- the replay inputs ----
  lines.push('', '### Replay inputs: the owner\'s raw pull (`E1_REPLAY_INPUT_TIER = raw`, since release 0.2.2)', '');
  lines.push(...claimBlock(e1ParityClaim(ctx)));

  // ---- mechanism correction ----
  const mc = gr?.mechanismCorrection ?? null;
  const cr = e.correction;
  lines.push('', `### Mechanism correction on the replay inputs (spec engine on master \`${ctx.manifest.code_bases.master.slice(0, 8)}\`, E = 0, deploy fees, no_delay above a 90% line else delayed 4%; the sale clears at the oracle value with no slippage, census parity, so the spec rows are bound_best)`, '');
  lines.push(...claimBlock(e1CorrectionClaim(ctx)), '');
  const RULE: Record<string, string> = {
    monotone_lock: 'every sale reverts LiquidationRaisedLtv (Cdp.sol:2494-2499); the census has no such check',
    timer_open_at_grid_end: 'the delayed-class timer is armed and has not expired when the census grid ends (LiquidationEngine.sol:1712-1720)',
    fee_first_bad_debt: 'fees leave the collateral before the sale (LiquidationEngine.sol:1922-1928); the sale takes what is left (:2275); the rest is bad debt (Cdp.sol:2428-2436)',
    extra_sales: 'the spec sells more times: after a sale sized for B (LiquidationEngine.sol:2700-2710) the fee legs land the position above B, on most rows above M, and the keeper sells again',
    equal: 'both close the same amount (|Δ| ≤ $0.005) or neither sells',
    other: 'not attributed row by row in this release',
  };
  lines.push(table(['bucket (first test met)', 'why the spec differs (contract rule)', 'rows', 'census sold', 'spec sold (X)', 'Δ', 'spec fees', 'spec bad debt'],
    [...cr.buckets.map((b) => [b.bucket, RULE[b.bucket] ?? '', b.rows.toLocaleString('en-US'), usdc(b.censusClosedUsd), usdc(b.specClosedUsd), usdc(b.deltaUsd), usdc(b.specFeesUsd), usdc(b.specBadDebtUsd)]),
      ['**all included**', '', cr.includedRows.toLocaleString('en-US'), usdc(cr.censusClosedUsd), usdc(cr.specClosedUsd), usdc(cr.deltaUsd), usdc(cr.specFeesUsd), usdc(cr.specBadDebtUsd)]]), '');
  if (cr.feeFirst) {
    const f = cr.feeFirst, w = f.largest, b = cr.buckets.find((x) => x.bucket === 'fee_first_bad_debt')!;
    lines.push(...claimBlock({
      claim: `On ${f.rows} accounts the spec sells ${usd(-b.deltaUsd)} less than the census and ends each in a full close with bad debt (${usd(b.specBadDebtUsd)} in all), because its fees come out of the collateral before the sale.`,
      how: 'a call takes the keeper ramp, the $20 stipend and liqFee 1% from the collateral (LiquidationEngine.sol:1831-1835, deducted at :1922-1928) before the sell wall reads it; the sale sells at most the collateral left (:2275), so when the repay target plus the fees exceeds the collateral the call sells all of it and the rest of the debt is bad debt at the full close (Cdp.sol:2428-2436). ' +
        'The census charges no fee and, at L ≥ 1, sells the whole collateral value (calibration/vendor/membrane.ts:153-154).',
      evidence: `${f.debtBelowFloorRows} of the ${f.rows} rows carry less than $2,000 of debt, where the $20 stipend is a large share of the collateral; ${f.underwaterRows} start underwater (L ≥ 1). The largest, ${shortKey(w.key)} (${w.collSymbol}/${w.debtSymbol}, ${usdc(w.debtUsd)} debt, LTV ${ltvTxt(w.ltv0)}): ` +
        `fees ${usdc(w.specFeesUsd)}, the sale ${usdc(w.specClosedUsd)} = the census's ${usdc(w.censusClosedUsd)} − the fees, bad debt ${usdc(w.specBadDebtUsd)}. ` +
        `Negative control (fee legs set to 0): the spec sells ${usd(f.feeFreeClosedUsd)} on these rows against the census's ${usd(b.censusClosedUsd)} (${frac(f.feeFreeCensusAmountRows, f.rows)} rows the census amount to 1e-6), ` +
        `and the bad debt falls to ${usd(f.feeFreeBadDebtUsd)}: the debt above the collateral value of the underwater rows, which no sale can cover.`,
      refute: 'a row in this bucket whose spec fees plus its census sale are less than its collateral at the call (the collateral would cover both and the sale would not be cut short), or a fee-free run that still sells less than the census on most rows.',
      scope: 'what the bad debt costs anyone (it is before any waterfall), or fees other than master\'s deploy values (liqFee 1%, $20 stipend, ramp cap 20%).',
    }), '');
  }
  if (cr.extraSales) {
    const x = cr.extraSales, w = x.largest, b = cr.buckets.find((y) => y.bucket === 'extra_sales')!;
    lines.push(...claimBlock({
      claim: `On ${x.rows} accounts the spec sells more times than the census and sells ${usd(b.deltaUsd)} more; on ${x.firstLandingAboveLineRows} of them the fee legs leave the position above its line after a sale sized to land at B, so the keeper sells again.`,
      how: 'the repay is sized to land at B = M − 3pp as if only the repaid collateral left: R = D·(L − B)/(L·(1 − B)) (LiquidationEngine.sol:2703-2710). The fee legs take more collateral, so the call lands at (D − R)/(C − R − fees) > B. ' +
        `The contract expects this to stay "marginally above B … still below maxLtv" (LiquidationEngine.sol:2700-2701); when the fee legs are a large share of the repay (${pct(x.largest.firstSale.feesUsd / x.largest.firstSale.repaidUsd)} on the largest row below) it lands above M, the position is liquidatable again, and the keeper sells again. The census lands at B exactly and stops.`,
      evidence: `${frac(x.firstLandingAboveLineRows, x.rows)} rows land above M after the first spec sale; the other ${x.rows - x.firstLandingAboveLineRows} land at or below M and sell again after the price falls further (the engine holds debt flat inside the event, so only a price move re-breaches). ` +
        `The largest, ${shortKey(w.key)} (${w.collSymbol}/${w.debtSymbol}, ${usdc(w.debtUsd)} debt; at its first sale D ${usdc(w.firstSale.debtPreUsd)}, C ${usdc(w.firstSale.collateralPreUsd)}, LTV ${ltvTxt(w.firstSale.ltvPre)}, M ${ltvTxt(w.firstSale.M)}, B ${ltvTxt(w.firstSale.B)}): ` +
        `the sale repays R = ${usdc(w.firstSale.repaidUsd)} (the census's single sale: ${usdc(w.censusClosedUsd)}); without the fee collateral it would land at (D − R)/(C − R) = ${ltvTxt(w.firstSale.landingNoFeeLtv)} = B; ` +
        `the fee legs take ${usdc(w.firstSale.feesUsd)} more, so it lands at (D − R)/(C − R − fees) = ${ltvTxt(w.firstSale.landingLtv)} > M; the spec sells ${w.specSales} times, ${usdc(w.specClosedUsd)} in all, with ${usdc(w.specFeesUsd)} of fees. ` +
        `Negative control (fee legs set to 0): ${frac(x.feeFreeSameSalesRows, x.rows)} rows sell no more times than the census, ${x.feeFreeCensusAmountRows} the census amount to 1e-6, ${usd(x.feeFreeClosedUsd)} in all against the census's ${usd(b.censusClosedUsd)}.`,
      refute: 'the largest row\'s first sale without the fee collateral, (D − R)/(C − R), lands anywhere but B, or with the fees it lands at or below M (then a held price would not re-breach it).',
      scope: 'whether the extra sales help the borrower (they retire more debt and sell more collateral, at the oracle value: bound_best).',
    }), '');
  }
  if (cr.timer) {
    const t = cr.timer, b = cr.buckets.find((y) => y.bucket === 'timer_open_at_grid_end')!;
    lines.push(...claimBlock({
      claim: `On ${t.rows} accounts the spec sells nothing where the census sells ${usdc(b.censusClosedUsd)}: all ${t.armedRows === t.rows ? t.rows : `${t.armedRows} of ${t.rows}`} are armed when the census grid ends, and on ${t.gridMinutesBelowWindowRows} the grid ends before the delay window can expire.`,
      how: `a line at or below 90% runs the delayed class (w = 4%): a breach below T = M·1.04 arms a timer of ${t.windowMinutes / 60} h (LiquidationEngine.sol:1712-1720) and the sale waits for its expiry plus the keeper's latency; when the census grid ends first, the spec holds. The census sells at the grid end or, with no price series, at t0.`,
      evidence: `${frac(t.armedRows, t.rows)} rows are armed when the grid ends; on ${t.gridMinutesBelowWindowRows} of them the grid holds fewer than ${t.windowMinutes + 2} minutes after t0 (the ${t.windowMinutes}-minute window plus two keeper steps); the other ${t.rows - t.gridMinutesBelowWindowRows} are not attributed row by row.`,
      refute: `one of the ${t.gridMinutesBelowWindowRows} rows whose grid ends within ${t.windowMinutes + 2} minutes of t0 is not armed at the grid end.`,
      scope: 'what happens after the grid (no prices past it); the census grid end is its own convention, not a market event.',
    }), '');
  }
  if (mc) {
    lines.push(`- **The tier = raw spec rows in \`hypotheses\` are these runs:** their summary (gate 1 tier = raw) is ${usdc(mc.censusClosedUsd)} census, ${usdc(mc.engineClosedUsd)} spec on ${mc.includedRows.toLocaleString('en-US')} included rows, ` +
      `${mc.rowsClosedChanged} rows changed, ${mc.rowsFirstSaleMoved.toLocaleString('en-US')} first sales moved, ${mc.rowsSoldOnlyByOne} sold under one mechanism only${mc.engineClosedUsd === e.summary.engineClosedUsd && mc.censusClosedUsd === e.summary.censusClosedUsd ? ', equal to the replays' : ', NOT equal to the replays'}.`);
  }
  if (e.tierChange) {
    const c = e.tierChange.committed;
    lines.push(`- **tier = committed spec rows (\`hypotheses\` only, the evidence.json rebuild):** on the ${c.includedRows.toLocaleString('en-US')} rows census_compat includes on the rounded inputs (${c.excludedFlagFlips} rows flip evidence.json's excluded flag, What changed from 0.2.1 to 0.2.2) ` +
      `the census closes ${usdc(c.censusClosedUsd)} and the spec ${usdc(c.engineClosedUsd)} (Δ ${usdc(c.deltaClosedUsd)}). No replay row is built on these inputs.`);
  }
  lines.push('- E1 M is each account\'s census line (LT = hf·D/C), so an E1 census cell mixes members with different M (m_used = n/a, spec §7.1).');

  // ---- the owner's files against the chain pull ----
  const x = ctx.crosscheck;
  const tf = (fs: Record<string, { equal: number; compared: number; explained: Record<string, number> }>, k: string): string => {
    const f = fs[k];
    if (!f) return `${k} n/a`;
    const ex = Object.entries(f.explained).map(([n, v]) => `${v} ${n.replace(/_/g, ' ')}`).join(', ');
    return `${k} ${frac(f.equal, f.compared)}${ex ? ` (+${ex})` : ''}`;
  };
  const offAave = Object.entries(x.aave.ownerByChain).filter(([c]) => c !== 'mainnet');
  const offMorpho = Object.entries(x.morpho.ownerByChain).filter(([c]) => c !== 'mainnet');
  lines.push('', '### The owner\'s raw pull against the E1 chain pull (calibration/oct10Crosscheck.ts; MANIFEST `validations.oct10_crosscheck`, `data/calibration/oct10-crosscheck.json`)', '');
  lines.push(
    `- **Aave LiquidationCalls (mainnet, key tx_hash and log_index):** ${frac(x.aave.join.matched, x.aave.join.chain)} chain rows matched, ${x.aave.join.ownerOnly.count} owner-only, ${x.aave.join.chainOnly.count} chain-only. ` +
      `Raw amounts, wallets (hashed with the chain pull's ${x.salt.source} salt), assets, blocks and the USD totals are exact on every matched row. The owner's pre-position reads net the same user's earlier liquidations in the same block: ` +
      `${tf(x.aave.fields, 'pre_debt_raw')}, ${tf(x.aave.fields, 'pre_collateral_raw')}; the owner's intra_block_seq counts per (block, user, debt asset) on ${frac(x.aave.intraBlockSeq.ownerPerBlockUserDebtAsset, x.aave.intraBlockSeq.ownerRows)} rows, ` +
      `the chain's per (block, user); ${tf(x.aave.fields, 'health_factor')}. Matched is not equal: ${frac(x.aave.rows.allFieldsEqual, x.aave.rows.compared)} rows are equal in every field, ${x.aave.rows.differByNamedRule} differ only by these rules. ${offAave.map(([c, n]) => `${c} ${n}`).join(', ')} rows (${sum(offAave.map(([, n]) => n)).toLocaleString('en-US')}) have no chain counterpart (the E1 pull is mainnet only).`,
    `- **Morpho Liquidates (mainnet):** ${frac(x.morpho.join.matched, x.morpho.join.chain)} chain rows matched, ${frac(x.morpho.rows.allFieldsEqual, x.morpho.rows.compared)} equal in every field; ${x.morpho.join.ownerOnly.count} owner-only rows lie outside the chain pull's blocks ` +
      `${x.morpho.chainWindow ? `${x.morpho.chainWindow.from.toLocaleString('en-US')}…${x.morpho.chainWindow.to.toLocaleString('en-US')}` : 'n/a'} (the owner's mainnet rows span ` +
      `${x.morpho.ownerMainnetBlocks ? `${x.morpho.ownerMainnetBlocks.from.toLocaleString('en-US')}…${x.morpho.ownerMainnetBlocks.to.toLocaleString('en-US')}` : 'n/a'}); ${x.morpho.join.chainOnly.count} chain-only. ` +
      `${offMorpho.map(([c, n]) => `${c} ${n}`).join(', ')} rows have no chain counterpart.`,
    `- **Chainlink rounds:** ${frac(x.chainlink.join.matched, x.chainlink.join.owner)} rounds matched on (aggregator, round); round_id = phase << 64 | aggregator round on ${frac(x.chainlink.roundIdDecomposes.ok, x.chainlink.roundIdDecomposes.rows)}; ` +
      `the owner's feed labels name the aggregators ${Object.entries(x.chainlink.feedLabel.labels).map(([k, v]) => `${k} = "${v}"`).join(', ')}; ${tf(x.chainlink.fields, 'answer (raw int)')}, ${tf(x.chainlink.fields, 'answer_float')} ` +
      `(${frac(x.chainlink.rows.allFieldsEqual, x.chainlink.rows.compared)} rounds equal in every field). ` +
      `The census seeds equal the chain's last round before the window at the grid's decimals for ${x.chainlink.seeds.filter((q) => q.equalAtGridDecimals).length}/${x.chainlink.seeds.length} feeds.`,
    `- **Unexplained differences: ${x.unexplained}.** Every other difference is a named rule checked on each row.`,
  );

  // ---- Morpho USD loops ----
  lines.push('', e1MorphoSection(ctx));

  // ---- Aave EV-1 liquidations and cross-asset rows ----
  lines.push('', '### Aave on chain and the cross-asset rows', '');
  try {
    const al = loadChainTable('e1', 'aave_liquidations').filter((l) => l.in_ev1_window);
    const uy = al.filter((l) => l.usd_yielding_collateral);
    lines.push(`- **Aave EV-1 liquidations on chain:** ${al.length} LiquidationCalls, ${usd(sum(al.map((l) => l.repaid_usd_oracle_pre)))} repaid at AaveOracle N−1 prices; ` +
      `${uy.length} with USD-yielding collateral (${usd(sum(uy.map((l) => l.repaid_usd_oracle_pre)))}).`);
  } catch (err) {
    lines.push(`- E1 chain tables unavailable: ${err instanceof Error ? err.message : String(err)}`);
  }
  lines.push('- **Cross-asset rows** (volatile collateral) are labeled rung 5 (8-Hour Carry segment) and kept out of looper scoring. E1 looper cells stay `incomplete` (no E1 SALR or calm history is built), ' +
    'or `miss` where every member is infeasible at the cell\'s M.');
  return lines.join('\n');
}

/** The E1 Morpho USD-loop subsection: screen, MQ-7, the observed liquidations and the Membrane counterparts. */
function e1MorphoSection(ctx: ResultsContext): string {
  const m = ctx.e1m;
  const { inc, mem } = e1mRows(ctx);
  const lines = ['### Morpho USD loops (the owner\'s `morpho_liquidations.csv`, `data/chain/e1`; spec §8.1 (c), MQ-7)', ''];
  const sc = m.screen;
  const picked = new Map<string, number>();
  for (const c of sc.candidates.filter((x) => x.selected)) {
    const k = `${c.collateral}/${c.loan} LLTV ${c.lltv} on ${c.chain} (${c.cls === 'usd_loop' ? 'spec list' : 'beyond the lists'})`;
    picked.set(k, (picked.get(k) ?? 0) + 1);
  }
  const out = sc.candidates.filter((c) => !c.selected);
  lines.push(`- **Screen:** ${sc.rows} Liquidate rows (${Object.entries(sc.byChain).map(([c, n]) => `${c} ${n}`).join(', ')}), ${Object.entries(sc.inWindow).map(([c, n]) => `${c} ${n}`).join(', ')} inside EV-1 ` +
    `(mainnet by block; Base, which the E1 chain pull does not cover, by the same clock times). USD loops in EV-1 (USD-yielding collateral against a USD debt asset: the spec §11 step 3 lists, ` +
    `plus labeled tokens beyond them, MQ-11): ${[...picked.entries()].map(([k, n]) => `${n} × ${k}`).join('; ')}` +
    (out.length ? `; outside EV-1, not selected: ${out.map((c) => `${c.collateral}/${c.loan} on ${c.chain} at block ${c.block.toLocaleString('en-US')}`).join('; ')}` : '') +
    `. The other ${sc.byClass.not_usd_loop.rows} rows are not USD loops (the collateral is not USD-yielding or the debt is not a USD asset).`);
  lines.push(`- **MQ-7 (answered from data/chain/e1):** ${m.mq7.answer} The CSV's ${frac(m.csvVsChain.matched, m.csvVsChain.csvMainnetInWindow)} mainnet EV-1 rows equal the chain's Liquidate logs ` +
    `(raw amounts, shares, LLTV and the borrower hash), ${m.csvVsChain.chainOnly} chain-only.`);
  // incumbent, per position
  const posLines = m.positions.map((p) => {
    const r = inc.find((x) => x.cluster_id === p.row.cluster_id && x.size_usd === p.row.size_usd) ?? null;
    const where = `${p.row.collateral}/${p.loanSymbol} LLTV ${p.lltv} on ${p.chain}, ${usd(p.row.size_usd)} debt, LTV ${p.start.ltv.toFixed(4)} ` +
      (p.start.basis === 'start_block_verified_on_chain' ? `at the EV-1 start (block ${p.start.block?.toLocaleString('en-US')}; position read on chain, unchanged until its liquidation)` : 'at its liquidation (the debt the liquidation saw, after Morpho accrued interest inside it, at the price Morpho\'s LIF implies; no Base pull)');
    if (!r) return `  - ${where}: no incumbent row.`;
    return `  - ${where}${p.isLooper ? '' : ', below the $1,000 looper floor'}: ${r.n_calls} Liquidate at ${utc(r.t_sale_ts, true)}, ${usd(r.exposed_usd)} repaid, ${usd(r.liq_discount_usd)} liquidation-incentive cost ` +
      `(${pct(r.liq_discount_usd / p.start.equityUsd)} of the position's ${usd(p.start.equityUsd)} equity), ${usd(r.bad_debt_usd)} bad debt; ` +
      (r.breach_to_sale_s === null ? (p.membraneSkipped !== null ? 'no oracle path on this chain (no Base pull).' : 'HF never < 1 on the oracle path.') : r.breach_to_sale_s === 0 ? 'liquidatable and liquidated in the same block (the oracle\'s price() at every block of EV-1).' : `liquidatable from ${utc(r.t_breach_ts)} (the oracle\'s price() at every block of EV-1), ${(r.breach_to_sale_s / 3600).toFixed(1)} h before it was taken.`);
  });
  lines.push('- **Incumbent, observed (Morpho Blue, bound none):**', ...posLines);
  // Membrane counterparts of the looper(s)
  const ap = afterPullRows(ctx);
  const written = new Map(mem.map((r) => [r.replay_id, r]));
  for (const p of m.positions.filter((q) => q.isLooper)) {
    const runs = p.membrane;
    const tr: (string | number)[][] = runs.map((run) => {
      // The row as written (replays), keyed by its id; the run supplies only the class point it ran.
      const r = written.get(run.row.replay_id);
      if (!r) throw new Error(`results: E1 Morpho replay ${run.row.replay_id} was not written`);
      const a = ap.find((x) => x.cluster_id === p.row.cluster_id && x.window_class === run.point.windowClass && x.m_value === run.point.M && x.ltv_map === run.ltvMap) ?? null;
      const open = a !== null;
      return [`${run.point.windowClass}${run.point.source === 'e1_line' ? ' (E1 line)' : ''}`, run.point.M, run.ltvMap, r.infeasible ? 'infeasible (L > M)' : r.ltv.toFixed(4),
        r.infeasible ? 'n/a' : usd(r.size_usd), r.infeasible ? 'n/a' : r.n_calls > 0 ? utc(r.t_breach_ts) : 'never', r.t_sale_ts === null ? (open ? 'armed, open at the EV-1 end' : 'no sale') : utc(r.t_sale_ts),
        r.infeasible ? 'n/a' : usd(r.exposed_usd), r.infeasible ? 'n/a' : usd(fees(r)), r.landing_ltv === null ? 'n/a' : r.landing_ltv.toFixed(4),
        a ? (a.t_sale_ts === null ? (a.unresolved ?? 'no sale on the reads past the pull') : `${utc(a.t_sale_ts, true)}: ${usd(a.exposed_usd)} sold, ${usd(a.fees_usd)} fees`) : '—'];
    });
    lines.push('', `**Membrane counterparts of the ${p.row.collateral}/${p.loanSymbol} looper** (master \`${ctx.manifest.code_bases.master.slice(0, 8)}\`, baseline, MR-CODE, TM-unbound; E = 0: no recall, so this tests ` +
      'the liquidation path alone; the sale clears at the oracle value with no slippage, so a selling row is bound_best; one-block keeper latency, 12 s, on the market oracle\'s price() at every block of EV-1, so the breach is the first block with L > M and the call the next block, spec §4.1). ' +
      `Each posts the looper's ${usd(p.start.equityUsd)} equity as collateral (spec §11 step 3), so it is about ${(1 / (1 - p.start.ltv)).toFixed(1)}× smaller than the loop: compare fees and the slice sold as shares of that equity, not with the loop's dollars. ` +
      `X is collateral sold, in dollars. The last column is a diagnostic, not a row: a delayed-class run still armed when EV-1 ends (${utc(E1_CHAIN_ANCHORS.end.ts, true)}, block ` +
      `${E1_CHAIN_ANCHORS.end.block.toLocaleString('en-US')}), re-run on the market oracle's observed price() at every block past the pull (E1M_BLOCK_READS, through block ${ctx.e1m.paths[0] ? (ctx.e1m.paths[0].afterPull.at(-1)?.block ?? E1_CHAIN_ANCHORS.end.block).toLocaleString('en-US') : 'n/a'}).`, '');
    lines.push(table(['class', 'M', 'ltv_map', 'start LTV', 'debt', 'breach', 'sale', 'X sold', 'fees', 'landing LTV', 'expiry past the pull (diagnostic)'], tr));
  }
  // the other positions, one line each
  for (const p of m.positions.filter((q) => !q.isLooper)) {
    if (p.membraneSkipped) { lines.push('', `- **${p.row.collateral}/${p.loanSymbol} on ${p.chain} (${usd(p.row.size_usd)} debt):** no Membrane counterpart (${p.membraneSkipped}).`); continue; }
    const all = p.membrane.map((x) => {
      const r = written.get(x.row.replay_id);
      if (!r) throw new Error(`results: E1 Morpho replay ${x.row.replay_id} was not written`);
      return r;
    });
    const rs = all.filter((r) => !r.infeasible);
    lines.push('', `- **${p.row.collateral}/${p.loanSymbol} on ${p.chain} (${usd(p.row.size_usd)} debt, below the looper floor, not scored):** ${rs.filter((r) => r.n_calls > 0).length} of ${rs.length} feasible counterparts call, ` +
      `${rs.filter((r) => r.exposed_usd > 0).length} sell (X ${usdc(sum(rs.map((r) => r.exposed_usd)))} in all, fees ${usdc(sum(rs.map(fees)))}); ${all.length - rs.length} are infeasible (L > M).`);
  }
  lines.push('', `- **Not built:** E1 Morpho SALR, calm gap and holding days (null); a membrane_core sUSDe oracle path (the counterparts run on the market oracle); recall (E = 0); Base counterparts (no Base pull).`);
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
      `${m.label_counts[PROXY_SIDES_MIXED_LABEL] ?? 0} engine runs have inputs on both sides (label ${PROXY_SIDES_MIXED_LABEL}): spec §7.1 keeps proxy = bound_worst (the highest), ` +
      'but such a row bounds the outcome on neither side: never quote it as a best or a worst case.',
    '',
    table(['proxy', 'side', 'value', 'applies to'], rows),
  ].join('\n');
}

function missingSection(ctx: ResultsContext): string {
  const x = ctx.crosscheck;
  const offAave = sum(Object.entries(x.aave.ownerByChain).filter(([c]) => c !== 'mainnet').map(([, n]) => n));
  const offMorpho = sum(Object.entries(x.morpho.ownerByChain).filter(([c]) => c !== 'mainnet').map(([, n]) => n));
  const armed = afterPullRows(ctx).length;
  return [
    '## What is still missing',
    '',
    '- **EV-2:** not pulled (vault and market ids per chain, MQ-7).',
    `- **Owner rows off mainnet:** ${offAave.toLocaleString('en-US')} Aave rows (Arbitrum, Optimism, Base) and ${offMorpho} Morpho Base rows of the owner's files have no chain counterpart (the E1 pull is mainnet only), ` +
      `and ${x.morpho.join.ownerOnly.count} owner-only Morpho mainnet rows lie outside the chain pull's blocks: they rest on the owner's pull alone. The E1 census replays run on the raw inputs (\`E1_REPLAY_INPUT_TIER = raw\`); the committed rebuild is kept for the tier = committed gate 1 hypotheses rows only.`,
    `- **E1 mechanism correction:** ${(() => { const o = ctx.e1.correction.buckets.find((b) => b.bucket === 'other'); return o ? `${o.rows} included rows (${signedUsd(o.deltaUsd)} of Δ) are not attributed to a contract rule row by row` : 'every row is attributed'; })()}; the ${ctx.e1.correction.lock?.flatPathRows ?? 0} no-series lock accounts run on a held price (no Oct 10 price series for their collateral in the census grid).`,
    `- **E1 Morpho:** ${armed} delayed-class counterpart runs are still armed when EV-1 ends and are written open (their expiry past the pull is a MANIFEST diagnostic, not a row; spec-change request for a rule); ` +
      'no Base counterpart (no Base pull); no membrane_core sUSDe path; no recall (E = 0); no E1 SALR, calm gap or holding days, so E1 looper cells stay `incomplete`.',
    '- **E3 holding days:** no closed-position history before the start block; Material on E3 is decided only where ΔSALR and the calm gap share a sign.',
    '- **E3 Membrane oracle:** the USDe leg is the deepest Curve pool\'s mid sampled every 25 blocks (3,600 s TWAP); Uniswap and FRAX / crvUSD-quoted pools are not compared; USDT / DAI underlyings are held at $1; the P0 oracle\'s halt or unsafe states are not modeled (spec §8.2: always safe, bound_best).',
    '- **Vault walk after t0 + 600 (E4):** not pulled; written as a pair (held = best, zero = worst). Vault V2 adapters (82% of the USDC market\'s supply) are Membrane-reachable 0 (B2) and modeled as detection only.',
    '- **Synthetic vault state per call:** venue_state holds the CuratorVault / DV start split at a reference Σ; the state after each keeper call is per replay and not written.',
    '- **Calm windows:** 30 days, not 90 (E4: the markets are 71–77 days old; E3: the pull took 30).',
    '- **Owner sign-off:** no one-sentence story is signed, so no cell can pass.',
    '- **Pendle limit orders, reUSD redemption, Curve swap replay:** the PT sale is AMM only; the SY leg is at NAV (best side) or sold on the Curve reUSD/USDC pool (worst side), never redeemed; Curve TokenExchange logs were not pulled.',
  ].join('\n');
}

// ---------------------------------------------------------------------------------------------------------------
// Recall ask (spec §8.2 "Recall sizing", OQ-18): master's full-debt ask against recall_to_B, the owner's direction of
// 2026-10-05 (NOT BUILT), and recall_to_cure, the lower bound. Every figure from the written rows; the reasons a to-B row
// cures where its baseline twin does not (or the reverse) come from the build's run diagnostics (membraneRun.ts RowDiag).
// ---------------------------------------------------------------------------------------------------------------

/** A baseline row (master today: the full-debt ask) and its policy twin: same cell_key but policy_scenario, same member and latency. */
export interface AskPair { b: ReplayRow; t: ReplayRow }
/** What the recall-ask figures read: the rows and the build's run diagnostics (ResultsContext satisfies it). */
export interface AskCtx {
  replays: readonly ReplayRow[];
  e4: { membrane: { diag: ReadonlyMap<string, RowDiag>; siblingPairedCells: ReadonlySet<string> } };
  e3: { membrane: { diag: ReadonlyMap<string, RowDiag>; siblingPairedCells: ReadonlySet<string> } };
}
/** How every recall_to_B figure is named in text (spec §14: never today's Membrane behaviour). */
const TO_B_NAME = 'to B (owner direction 2026-10-05, OQ-18; not built)';
const askPairCache = new WeakMap<object, Map<string, AskPair[]>>();
function inCellKey(r: ReplayRow): string { return `${r.size_usd}|${r.ltv}|${r.k_first_s}|${r.k_exp_s}`; }

/**
 * Every (baseline, policy) pair of Membrane rows. The twin's cell_key is recomputed from the policy row's own dims with
 * policy_scenario := baseline (score.ts cellDimsOfRow), so a pair exists only when the two cell keys differ in
 * policy_scenario alone (grid.ts WITH_RECALL_TO_B, RECALL_ASK_FAMILY). Throws when a policy row has no such twin.
 */
export function askPairs(ctx: Pick<AskCtx, 'replays'>, policy: 'recall_to_B' | 'recall_to_cure'): AskPair[] {
  let cache = askPairCache.get(ctx.replays);
  if (!cache) { cache = new Map(); askPairCache.set(ctx.replays, cache); }
  const hit = cache.get(policy);
  if (hit) return hit;
  const pol = ctx.replays.filter((r) => r.protocol === 'membrane' && r.policy_scenario === policy);
  const twinCell = new Map<string, string>();
  for (const r of pol) if (!twinCell.has(r.cell_key)) twinCell.set(r.cell_key, cellKeyHash(cellDimsOfRow({ ...r, policy_scenario: 'baseline' })));
  const wanted = new Set(twinCell.values());
  const base = new Map<string, ReplayRow>();
  for (const r of ctx.replays) {
    if (r.policy_scenario !== 'baseline' || r.protocol !== 'membrane' || !wanted.has(r.cell_key)) continue;
    const k = `${r.cell_key}|${inCellKey(r)}`;
    if (base.has(k)) throw new Error(`results: two baseline rows share cell, member and latency (${k})`);
    base.set(k, r);
  }
  const out: AskPair[] = [];
  for (const t of pol) {
    const b = base.get(`${twinCell.get(t.cell_key)!}|${inCellKey(t)}`);
    if (!b) throw new Error(`results: ${policy} row ${t.replay_id} has no baseline twin whose cell_key differs only in policy_scenario`);
    out.push({ b, t });
  }
  cache.set(policy, out);
  return out;
}

function diagOf(ctx: AskCtx, r: ReplayRow): RowDiag | undefined {
  return ctx.e4.membrane.diag.get(r.replay_id) ?? ctx.e3.membrane.diag.get(r.replay_id);
}

/** The pairs of one engine run each (master MR-CODE, carry MR-CARRY ov0), feasible, with a keeper call under either ask. */
function callPairs(ps: readonly AskPair[]): AskPair[] {
  return ps.filter((p) => !p.t.infeasible && oneRate(p.t) && (p.b.n_calls > 0 || p.t.n_calls > 0));
}

interface AskStat {
  n: number; curedB: number; curedT: number; soldB: number; soldT: number; xB: number; xT: number; xcB: number; xcT: number;
  recB: number; recT: number; landB: number | null; landT: number | null; rampB: number; rampT: number; stipB: number; stipT: number;
  protB: number; protT: number; tmB: number; tmT: number; claimB: number; claimT: number; p: number;
  fewer: AskPair[]; more: AskPair[]; multiEpisodeT: number; multiEpisodeB: number; rolledB: number; rolledT: number; callsB: number; callsT: number;
  /** Fees from collateral (keeper ramp + stipend + protocol fee) per side. */
  feesB: number; feesT: number;
  /** Rows whose first episode landed above M (landsAboveM), per side; pairs where the to-B row pays more fees from collateral. */
  aboveMB: number; aboveMT: number; moreFeesT: AskPair[];
}
function askStat(ctx: AskCtx, ps: readonly AskPair[]): AskStat {
  const c = callPairs(ps);
  const claim = (r: ReplayRow): number => {
    const d = diagOf(ctx, r);
    if (r.n_calls === 0) return r.size_usd;
    if (!d) throw new Error(`results: call row ${r.replay_id} has no run diagnostic`);
    return d.claimEndUsd;
  };
  const eps = (r: ReplayRow): number => diagOf(ctx, r)?.episodes.length ?? 0;
  const land = (rs: ReplayRow[]): number | null => med(rs.filter((r) => r.landing_ltv !== null).map((r) => r.landing_ltv as number));
  const S = (f: (r: ReplayRow) => number, side: 'b' | 't'): number => sum(c.map((p) => f(p[side])));
  return {
    n: c.length, curedB: c.filter((p) => p.b.cured === true).length, curedT: c.filter((p) => p.t.cured === true).length,
    soldB: c.filter((p) => p.b.exposed_usd > 0).length, soldT: c.filter((p) => p.t.exposed_usd > 0).length,
    xB: S((r) => r.exposed_usd, 'b'), xT: S((r) => r.exposed_usd, 't'), xcB: S((r) => r.exposed_consistent_usd ?? 0, 'b'), xcT: S((r) => r.exposed_consistent_usd ?? 0, 't'),
    recB: S((r) => r.recalled_usd, 'b'), recT: S((r) => r.recalled_usd, 't'), landB: land(c.map((p) => p.b)), landT: land(c.map((p) => p.t)),
    rampB: S((r) => r.keeper_fee_usd, 'b'), rampT: S((r) => r.keeper_fee_usd, 't'), stipB: S((r) => r.stipend_usd, 'b'), stipT: S((r) => r.stipend_usd, 't'),
    protB: S((r) => r.protocol_fee_usd, 'b'), protT: S((r) => r.protocol_fee_usd, 't'), tmB: S((r) => r.transmuter_fee_usd, 'b'), tmT: S((r) => r.transmuter_fee_usd, 't'),
    claimB: S(claim, 'b'), claimT: S(claim, 't'), p: S((r) => r.size_usd, 'b'),
    fewer: c.filter((p) => p.b.cured === true && p.t.cured !== true), more: c.filter((p) => p.b.cured !== true && p.t.cured === true),
    multiEpisodeT: c.filter((p) => eps(p.t) > 1).length, multiEpisodeB: c.filter((p) => eps(p.b) > 1).length,
    rolledB: S((r) => r.recall_rolled_back_usd, 'b'), rolledT: S((r) => r.recall_rolled_back_usd, 't'),
    callsB: S((r) => r.n_calls, 'b'), callsT: S((r) => r.n_calls, 't'),
    feesB: S(fees, 'b'), feesT: S(fees, 't'),
    aboveMB: c.filter((p) => landsAboveM(p.b)).length, aboveMT: c.filter((p) => landsAboveM(p.t)).length,
    moreFeesT: c.filter((p) => fees(p.t) > fees(p.b) + 1e-6),
  };
}
/**
 * The first episode landed above M (landing_ltv > m_value): a cure that leaves the position still liquidatable at the same price.
 * A recall-only cure tests L′ = (D − E)/C ≤ M before the fees (LiquidationEngine.sol:1623), then Step 9 takes the fees from
 * collateral (:1922-1931); a delivered to-B ask (E = D − B·C) lands at B·C/(C − fees), above M once fees > C(M − B)/M.
 */
function landsAboveM(r: ReplayRow): boolean {
  return r.landing_ltv !== null && r.m_value !== null && r.landing_ltv > r.m_value + 1e-12;
}
/** Collateral below which a delivered to-B ask lands above M on the stipend alone: fees ≥ s > C(M − B)/M ⇔ C < M·s/(M − B). */
function aboveMEdgeUsd(M: number): number { return (M * STIPEND_REF_USD) / BORROW_LTV_GAP; }
/** Dollars with cents below $1,000 (small recalls and R_cure read as $0 otherwise), compact above. */
function money(x: number): string { return Math.abs(x) < 1000 ? usdc(x) : usd(x); }
/** The venue state of a selling call, in words (VenueRecallRecord.skip / .ban of the call's first venue). */
const VENUE_STATE_TEXT: Readonly<Record<string, string>> = {
  zero_delta: 'the vault reported liquidity and delivered 0, so the call banned it',
  zero_retrievable: 'the vault reported 0',
  banned: 'the vault was banned by an earlier call',
  no_venue: 'no venue left in deployedTo[] (an earlier ban removed the pointer)',
  view_revert: 'the vault view reverted',
  call_revert: 'the vault call reverted',
  target_covered: 'target covered',
  delivered: 'the vault delivered less than R_cure',
};
/** "full / to B" in one cell. */
function ft(b: number | null, t: number | null, f: (x: number | null) => string = usd): string { return `${f(b)} / ${f(t)}`; }
function ltv4(x: number | null): string { return x === null ? 'n/a' : x.toFixed(4); }

type AskWhy = 'cure_lane_raised_ltv' | 'rebreach' | 'clones_drain_vault' | 'other';
/** A cure-lane revert whose venue delivered the whole ask (net of the Transmuter fee and the probe haircut): the fee, not the venue, raised D/C. */
const ASK_DELIVERED_SHARE = 0.94;
/**
 * Why the losing row of a pair does not cure (`fewer`: the to-B row; `more`: the full-debt row), by rule:
 *  cure_lane_raised_ltv  a curing recall that delivered its whole ask reverted LiquidationRaisedLtv: the fees from collateral
 *                      exceeded E·C/D (a small ask: the to-B mechanism);
 *  clones_drain_vault  10x at serve rank median / last, and a call of the losing run got less than it needed from the vault
 *                      (a call with E_t < R_cure, a cure-lane revert with E_t < the ask, or a ban): positions served earlier
 *                      took the vault's liquidity (first-come, spec §4.4);
 *  rebreach            the first episode cured and a later one did not (sold, or still open at the path end);
 *  other               none of these.
 * First match, in the order of the losing ask's own mechanism: for `fewer` cure_lane_raised_ltv, rebreach, clones_drain_vault
 * (a to-B position that re-breaches can find the vault banned by another position's re-breach call: the ban is global,
 * Cdp.sol:3534-3536); for `more` (the full-debt ask loses) clones_drain_vault, cure_lane_raised_ltv, rebreach.
 */
function askWhy(ctx: AskCtx, p: AskPair, dir: 'fewer' | 'more'): AskWhy {
  const lose = dir === 'fewer' ? p.t : p.b;
  const d = diagOf(ctx, lose);
  if (!d) return 'other';
  const short = d.shortCalls > 0 || d.cureLaneReverts.some((x) => x.E < ASK_DELIVERED_SHARE * x.ask) || lose.venue_banned;
  const clones = lose.size_line === '10x' && lose.serve_rank !== 'first' && short;
  const stipend = d.cureLaneReverts.some((x) => x.E >= ASK_DELIVERED_SHARE * x.ask);
  const rebreach = d.episodes.length >= 2 && d.episodes[0]!.outcome === 'cure';
  const order: [boolean, AskWhy][] = dir === 'fewer'
    ? [[stipend, 'cure_lane_raised_ltv'], [rebreach, 'rebreach'], [clones, 'clones_drain_vault']]
    : [[clones, 'clones_drain_vault'], [stipend, 'cure_lane_raised_ltv'], [rebreach, 'rebreach']];
  for (const [hit, why] of order) if (hit) return why;
  return 'other';
}
const ASK_WHY_TEXT: Readonly<Record<AskWhy, string>> = {
  cure_lane_raised_ltv: 'the curing recall reverts LiquidationRaisedLtv: on the recall-only lane the keeper ramp, the $20 stipend and liqFee leave collateral (LiquidationEngine.sol:1645-1656), and with a small E the fee exceeds E·C/D, so D/C rises (Cdp.sol:2494-2499) and the call rolls back with its recall',
  rebreach: 'the position keeps its leverage: the first call cures, then either a later price fall breaches M again (the cure landed at or below M) or the fees of a small position left it above M at its first cure, so the keeper calls again at once; a later call\'s recall falls short of R_cure, so it sells',
  clones_drain_vault: 'first-come inside one vault (10x line): the full-debt clones served earlier take the DV\'s USDC, the subject\'s call gets less than R_cure (0 and a ban when only the DV\'s CDT buffer is left, B7) and sells',
  other: 'not attributed by rule',
};

/** One pair as evidence text: both replay ids and what each run did. */
function pairText(ctx: AskCtx, p: AskPair): string {
  const db = diagOf(ctx, p.b);
  const dt = diagOf(ctx, p.t);
  const run = (r: ReplayRow, d: RowDiag | undefined, name: string): string => {
    const eps = d ? d.episodes.map((e) => e.outcome).join(' → ') || 'none closed' : 'n/a';
    const s0 = d && d.sales.length ? d.sales[0]! : null;
    const sale = s0 ? `; selling call at ${utc(s0.ts, true)} recalls ${money(s0.E)} against R_cure ${money(s0.rCure)} (${VENUE_STATE_TEXT[s0.skip ?? 'delivered'] ?? s0.skip})` : '';
    const r0 = d && d.cureLaneReverts.length ? d.cureLaneReverts[0]! : null;
    const rv = r0 ? `; ${d!.cureLaneRaisedLtvCalls} curing call${d!.cureLaneRaisedLtvCalls > 1 ? 's' : ''} reverted LiquidationRaisedLtv (first at ${utc(r0.ts, true)}: ` +
      `D ${usdc(r0.D)}, C ${usdc(r0.C)}, ask ${usdc(r0.ask)}, recalled ${usdc(r0.E)}, fees from collateral ${usdc(r0.feesUsd)} > E·C/D ${usdc(r0.E * r0.C / r0.D)})` : '';
    return `${name} \`${r.replay_id}\`: ${r.n_calls} call${r.n_calls === 1 ? '' : 's'}, episodes ${eps}, recalled ${money(r.recalled_usd)}, X ${money(r.exposed_usd)}, landing ${ltv4(r.landing_ltv)}${sale}${rv}`;
  };
  return `${p.t.event_id} ${p.t.window_class} ${p.t.m_value} ${p.t.ltv_map}, ${p.t.oracle_id === 'incumbent' ? 'market oracle' : p.t.oracle_id}, ${p.t.return_leg}, ${p.t.size_line}${p.t.size_line === '10x' ? ` ${p.t.serve_rank}` : ''}, ${p.t.fill_rule}, ${p.t.tm_scenario}, bound ${p.t.bound}, D ${usd(p.t.size_usd)} at L₀ ${p.t.ltv.toFixed(4)}: ` +
    `${run(p.b, db, 'full-debt ask')}; ${run(p.t, dt, 'to-B ask')}`;
}

function askRefE4(ev: 'EV-4' | 'EV-4s', rate = 'MR-CODE', ov = 'n/a') {
  return (p: AskPair): boolean => p.t.event_id === ev && p.t.oracle_id === 'incumbent' && p.t.return_leg === 'master' && p.t.rate_scenario === rate &&
    p.t.ov_scenario === ov && p.t.size_line === '1x' && p.t.fill_rule === 'back' && p.t.tm_scenario === 'TM-unbound' && p.t.bound !== 'worst';
}
function askRefE3(rate = 'MR-CODE', ov = 'n/a') {
  return (p: AskPair): boolean => p.t.event_id === 'EV-3' && p.t.venue_id === E3_AAVE_USDC_VENUE && p.t.return_leg === 'master' && p.t.rate_scenario === rate &&
    p.t.ov_scenario === ov && p.t.fill_rule === 'back' && p.t.bound !== 'worst';
}
/** Median of (to-B SALR − full-debt SALR) over the call pairs of a slice on MR-DESIGN-a-seed ov0 (bps of starting equity). */
function askDSalr(ps: readonly AskPair[]): { med: number | null; n: number; p10: number | null; p90: number | null } {
  const d = ps.filter((p) => !p.t.infeasible && (p.b.n_calls > 0 || p.t.n_calls > 0) && p.t.salr_bps !== null && p.b.salr_bps !== null)
    .map((p) => (p.t.salr_bps as number) - (p.b.salr_bps as number));
  return { med: med(d), n: d.length, p10: q(d, 0.1), p90: q(d, 0.9) };
}
const FILTER_REF_E4 = 'protocol = membrane, oracle_id = incumbent, return_leg = master, rate_scenario = MR-CODE, size_line = 1x, fill_rule = back, tm_scenario = TM-unbound, bound ∈ {none, best}, infeasible = false, n_calls > 0';
const FILTER_REF_E3 = `protocol = membrane, event_id = EV-3, venue_id = ${E3_AAVE_USDC_VENUE}, return_leg = master, rate_scenario = MR-CODE, fill_rule = back, bound ∈ {none, best}, infeasible = false, n_calls > 0`;

/** The headline figures of one slice for the In-short lines (one row per engine run). */
export function askHeadline(ctx: AskCtx, ev: 'EV-4' | 'EV-3'): AskStat {
  return askStat(ctx, askPairs(ctx, 'recall_to_B').filter(ev === 'EV-3' ? askRefE3() : askRefE4('EV-4')));
}

/**
 * MANIFEST `validations.recall_ask`: the join (every recall_to_B / recall_to_cure row has its baseline twin), the reference
 * figures per event (full / to B), and the pairs that cure differently, by rule, with their replay ids.
 */
export function recallAskManifest(ctx: AskCtx): Record<string, unknown> {
  const pairs = askPairs(ctx, 'recall_to_B');
  const cure = askPairs(ctx, 'recall_to_cure');
  const ref = (ev: 'EV-4' | 'EV-4s' | 'EV-3'): Record<string, unknown> => {
    const a = askStat(ctx, pairs.filter(ev === 'EV-3' ? askRefE3() : askRefE4(ev)));
    const r2 = (x: number): number => Number(x.toFixed(2));
    return { call_replays: a.n, cured: { full: a.curedB, to_b: a.curedT }, sold: { full: a.soldB, to_b: a.soldT },
      x_sold_usd: { full: r2(a.xB), to_b: r2(a.xT), to_b_consistent: r2(a.xcT) }, recalled_usd: { full: r2(a.recB), to_b: r2(a.recT) },
      landing_ltv_median: { full: a.landB, to_b: a.landT },
      fees_usd: { keeper_ramp: { full: r2(a.rampB), to_b: r2(a.rampT) }, stipend: { full: r2(a.stipB), to_b: r2(a.stipT) }, protocol: { full: r2(a.protB), to_b: r2(a.protT) },
        transmuter: { full: r2(a.tmB), to_b: r2(a.tmT) } },
      p_left_deployed_usd: { full: r2(a.claimB), to_b: r2(a.claimT), p: r2(a.p) } };
  };
  const all = callPairs(pairs);
  const group = (dir: 'fewer' | 'more'): Record<string, { count: number; examples: { full: string; to_b: string }[] }> => {
    const ps = all.filter((p) => dir === 'fewer' ? (p.b.cured === true && p.t.cured !== true) : (p.b.cured !== true && p.t.cured === true));
    const out: Record<string, { count: number; examples: { full: string; to_b: string }[] }> = {};
    for (const p of ps) {
      const w = askWhy(ctx, p, dir);
      const g = out[w] ?? (out[w] = { count: 0, examples: [] });
      g.count++;
      if (g.examples.length < 5) g.examples.push({ full: p.b.replay_id, to_b: p.t.replay_id });
    }
    return out;
  };
  return {
    status: RECALL_TO_B_STATUS, sizing: RECALL_TO_B_SIZING, spec: 'docs/RESEARCH-RECALL-COVERAGE-DATASET.md §8.2 recall sizing, OQ-18',
    join: { recall_to_b_rows: pairs.length, recall_to_cure_rows: cure.length, unjoined: 0, rule: 'cell_key recomputed with policy_scenario := baseline, plus size_usd, ltv, k_first_s, k_exp_s' },
    reference: { 'EV-4': ref('EV-4'), 'EV-4s': ref('EV-4s'), 'EV-3': ref('EV-3') },
    call_replays_all_blocks: all.length, to_b_cures_fewer: (() => {
      const g = group('fewer');
      // the cure-lane reverts: the collateral at the first reverting call (the edge L·fees/(L − B) applies there) and how many
      // committed a to-B cure first (its fees shrank the collateral before the revert)
      const lane = all.filter((p) => p.b.cured === true && p.t.cured !== true && askWhy(ctx, p, 'fewer') === 'cure_lane_raised_ltv');
      const c0 = lane.flatMap((p) => { const r0 = diagOf(ctx, p.t)?.cureLaneReverts[0]; return r0 ? [r0.C] : []; });
      if (g.cure_lane_raised_ltv && c0.length) {
        Object.assign(g.cure_lane_raised_ltv, {
          collateral_at_first_revert_usd: { min: Number(Math.min(...c0).toFixed(2)), max: Number(Math.max(...c0).toFixed(2)) },
          committed_cure_first: lane.filter((p) => p.t.recalled_usd > 0).length,
        });
      }
      return g;
    })(), to_b_cures_more: group('more'),
    to_b_first_landing_above_m: (() => {
      const ab = all.filter((p) => landsAboveM(p.t));
      return { rows: ab.length, rule: 'landing_ltv > m_value on the recall_to_B row: a delivered to-B ask lands at B·C/(C − fees), above M once fees > C(M − B)/M', debt_usd_max: ab.length ? Number(Math.max(...ab.map((p) => p.t.size_usd)).toFixed(2)) : null,
        full_debt_rows: all.filter((p) => landsAboveM(p.b)).length };
    })(),
    to_b_more_fees_from_collateral: (() => {
      const mf = all.filter((p) => fees(p.t) > fees(p.b) + 1e-6);
      return { rows: mf.length, to_b_usd: Number(sum(mf.map((p) => fees(p.t))).toFixed(2)), full_usd: Number(sum(mf.map((p) => fees(p.b))).toFixed(2)) };
    })(),
    sibling_paired_cells: (() => {
      // cells (both sides) written on both proxy sides only because a recall-ask sibling read a paired input: their worst
      // twin equals their best side; leave them out (and read their best side as bound none) to reproduce the 0.2.2 counts
      const by: Record<string, string[]> = {};
      const seen = new Set<string>();
      for (const r of ctx.replays) {
        if (r.protocol !== 'membrane' || seen.has(r.cell_key) || !siblingPaired(ctx, r)) continue;
        seen.add(r.cell_key);
        (by[r.policy_scenario] ??= []).push(r.cell_key);
      }
      for (const k of Object.keys(by)) by[k]!.sort();
      return { rule: 'a (spec, cluster) group is written on both sides when a run of its pairing family (baseline, recall_to_B, recall_to_cure) reads a paired input; these cells are paired by a sibling only (src/replay/grid.ts RECALL_ASK_FAMILY)', by_policy: by };
    })(),
    e1: 'n/a: E = 0 on every E1 row (no deployedTo venue), so the ask is never sent',
  };
}

function recallAskSection(ctx: ResultsContext): string {
  const pairs = askPairs(ctx, 'recall_to_B');
  const cure = askPairs(ctx, 'recall_to_cure');
  const lines: string[] = ['## Recall ask: full debt (master today) vs to B (owner direction, not built)', ''];
  lines.push(
    'Master `32056e97` asks every `CuratorVault` in `deployedTo[]` for min(retrievable, D − repaid): Step 1.5 runs with the target set to the full debt ' +
      '(LiquidationEngine.sol:1314-1320, :1451-1454), and Step 2 narrows it to the restore target (current LTV L down to B = M − 3pp, `_getRepayQuantities`) only after the recall ' +
      '(:1748-1761, :2700-2737). The owner\'s direction of 2026-10-05 (spec OQ-18), verbatim: "The engine needs to only ask for what needs to be liquidated, not full debt." and ' +
      '"I should ask for the liquidation amount which is current LTV down to borrowable LTV." It is **not built**. `policy_scenario = recall_to_B` models it: the ask is ' +
      `min(retrievable, (D − B·C) − repaid) at the call's pre-recall state (a recall leaves C in place, so landing at B needs D − B·C = D(L − B)/L; a sale needs D(L − B)/(L(1 − B))). ` +
      `It is pre-fee and has no dMin floor (\`${RECALL_TO_B_SIZING}\`, engine.ts RECALL_TO_B_SIZING; label \`${RECALL_TO_B_STATUS}\`): OQ-18 (a) whether the ask adds the call's fees and (b) whether dMin applies to it are open, ` +
      'and this release does not rule them; pre-fee matches master\'s sale target, which ignores fees (:2700-2702). The cure test is on L′ = (D − E)/C before the fees (:1623), and Step 9 then takes the fees from collateral ' +
      '(:1922-1931), so a delivered to-B ask lands at B·C/(C − fees): marginally above B on a large position, well above B on a small one, and above M (still liquidatable) once the fees exceed C(M − B)/M. Every step after Step 1.5 is master\'s: ' +
      'the recall-only cure lane when L′ ≤ M (:1603-1657) with its fee base min(R_liq, E) (:1653-1654), the TimerActive rollback of a non-curing mid-window recall (Cdp.sol:2370), ' +
      'the sale lane sized by master\'s rule on the post-recall state, and the monotone check (Cdp.sol:2494-2499). X sold is the **code form** (`exposed_usd`: the target D_pre·(L′ − B)/(L′(1 − B)) minus E, ' +
      'with the pre-recall D, :1748-1761, spec §4.3); the **consistent form** (`exposed_consistent_usd`: R_liq(D − E, C), the sale sized on post-recall debt, as the proposed R19 fix on ' +
      '`fix/le-partial-recall-sale-sizing` @ `c6bf2110` does, not merged) is given beside it. `recall_to_cure` (the ask sized in CDT to land at M after the cure-lane fees, before the Transmuter fee; ' +
      'spec §8.2 sizes it to R_cure, a deviation recorded in MANIFEST `shared_schema_gaps`) is the lower-bound counterfactual. ' +
      'Each recall_to_B cell has a baseline twin whose cell_key differs only in policy_scenario (a group is written on both proxy sides when a run of either reads a paired input, spec §7.2). ' +
      '**E1:** E = 0 (no deployedTo venue on any E1 row), so the ask is never sent and recall_to_B equals baseline by construction; no E1 recall_to_B rows are written (n/a). The events are scenarios, not probabilities.',
    '');
  // ---- Tables A and B: the reference slices, per event and class (both LTV maps pooled)
  const classRows: { ev: 'EV-4' | 'EV-4s' | 'EV-3'; cp: (typeof CLASS_POINTS)[number]; ps: AskPair[]; seed: AskPair[] }[] = [];
  for (const ev of ['EV-4', 'EV-4s', 'EV-3'] as const) for (const cp of CLASS_POINTS) {
    const ref = ev === 'EV-3' ? askRefE3() : askRefE4(ev);
    const refSeed = ev === 'EV-3' ? askRefE3('MR-DESIGN-a-seed', 'ov0') : askRefE4(ev, 'MR-DESIGN-a-seed', 'ov0');
    const inCls = (p: AskPair): boolean => p.t.window_class === cp.windowClass && p.t.m_value === cp.M;
    classRows.push({ ev, cp, ps: pairs.filter((p) => ref(p) && inCls(p)), seed: pairs.filter((p) => refSeed(p) && inCls(p)) });
  }
  const outA: (string | number)[][] = [];
  const outB: (string | number)[][] = [];
  for (const c of classRows) {
    const a = askStat(ctx, c.ps);
    if (a.n === 0) continue;
    outA.push([c.ev, c.cp.windowClass, c.cp.M, a.n, ft(a.curedB, a.curedT, (x) => String(x)), ft(a.soldB, a.soldT, (x) => String(x)), ft(a.xB, a.xT), usd(a.xcT),
      ft(a.recB, a.recT), ft(a.landB, a.landT, ltv4), `${a.fewer.length} / ${a.more.length}`]);
    const ds = askDSalr(c.seed);
    outB.push([c.ev, c.cp.windowClass, c.cp.M, ft(a.rampB, a.rampT), ft(a.stipB, a.stipT), ft(a.protB, a.protT), ft(a.tmB, a.tmT),
      `${ft(a.claimB, a.claimT)} (P ${usd(a.p)})`, ds.n ? `${bps(ds.med)} (n ${ds.n})` : 'n/a']);
  }
  lines.push(`### Reference cells: EV-4 / EV-4s on the market oracle, EV-3 on Aave Core USDC (master \`32056e97\` engine, MR-CODE, 1x, back, TM-unbound, bound none or best; one row per engine run; both LTV maps pooled)`, '',
    'Each cell reads "full-debt ask (master today) / to-B ask (owner direction, not built)". X is collateral **sold**, in dollars (code form; the to-B consistent form beside it). ' +
      'A cure still pays the keeper and protocol fee from collateral. Landing LTV is the first episode\'s. "fewer / more": pairs where only the full-debt ask cures / only the to-B ask cures.', '',
    outA.length ? table(['event', 'class', 'M', 'call-replays', 'cured', 'sold', 'X sold (code form)', 'X to B, consistent form (R19)', 'recalled', 'landing LTV, median', 'to B cures fewer / more'], outA) : '_no call_', '',
    'Fees from collateral (keeper ramp, gas stipend, protocol liqFee), the master Transmuter fee on the recall conversion (1% usage fee at u = 0 under TM-unbound; f(u)·converted USDC only, Transmuter.sol:2385-2405, ' +
      'CuratorVault.sol:1641; the CDT buffer part pays none), and P left deployed: the borrower\'s vault claim at the event end (P = D at the start, spec §11 step 3), summed over the call-replays. ' +
      'ΔSALR is the to-B SALR minus the full-debt SALR of the same run under MR-DESIGN-a-seed ov0 (a design scenario, not code: MR-CODE accrues 0% on covered debt), median over the call-replays, in bps of the starting equity.', '',
    outB.length ? table(['event', 'class', 'M', 'keeper ramp', 'stipend', 'protocol fee', 'Transmuter fee', 'P left deployed at the end', 'ΔSALR to B − full, median'], outB) : '_no call_');
  // ---- the headline claim (EV-4 market oracle)
  const e4 = askStat(ctx, pairs.filter(askRefE4('EV-4')));
  const e4s = askStat(ctx, pairs.filter(askRefE4('EV-4s')));
  const e3 = askStat(ctx, pairs.filter(askRefE3()));
  const e4Seed = askDSalr(pairs.filter(askRefE4('EV-4', 'MR-DESIGN-a-seed', 'ov0')));
  const singleCured = callPairs(pairs.filter((p) => askRefE4('EV-4')(p) || askRefE4('EV-4s')(p) || askRefE3()(p))).filter((p) => {
    const d = diagOf(ctx, p.t);
    return p.t.cured === true && d !== undefined && d.episodes.length === 1 && p.t.return_leg === 'master';
  });
  const belowB = singleCured.filter((p) => p.t.landing_ltv !== null && p.t.landing_ltv < (p.t.m_value as number) - BORROW_LTV_GAP - 1e-9);
  // one-call cures under both asks: the same first call (same tick, same pre-recall state), so the to-B fee base min(R_liq, E) ≤ the full one
  const oneCall = callPairs(pairs.filter((p) => askRefE4('EV-4')(p) || askRefE4('EV-4s')(p) || askRefE3()(p)))
    .filter((p) => p.b.n_calls === 1 && p.t.n_calls === 1 && p.b.cured === true && p.t.cured === true);
  const feeAbove = oneCall.filter((p) => fees(p.t) > fees(p.b) + 1e-6);
  const ex = callPairs(pairs.filter(askRefE4('EV-4'))).find((p) => p.b.cured && p.t.cured) ?? null;
  const feesOf = (a: AskStat, side: 'B' | 'T'): number => side === 'B' ? a.feesB : a.feesT;
  // the small-position band: the first to-B landing above M (fees > C(M − B)/M), and the runs that pay more fees than their twin
  const refPairs = callPairs(pairs.filter((p) => askRefE4('EV-4')(p) || askRefE4('EV-4s')(p) || askRefE3()(p)));
  const aboveRef = refPairs.filter((p) => landsAboveM(p.t));
  const aboveDMax = aboveRef.length ? Math.max(...aboveRef.map((p) => p.t.size_usd)) : null;
  const aboveLocked = aboveRef.filter((p) => p.t.cured !== true && p.t.raised_ltv_revert && p.t.exposed_usd === 0);
  const moreFeesRef = refPairs.filter((p) => fees(p.t) > fees(p.b) + 1e-6);
  const worstMore = [...moreFeesRef].sort((x, y) => (fees(y.t) - fees(y.b)) - (fees(x.t) - fees(x.b)) || x.t.replay_id.localeCompare(y.t.replay_id))[0] ?? null;
  lines.push('',
    ...claimBlock({
      claim: `On EV-4 (the market oracle, master \`32056e97\` liquidation, ${e4.n} call-replays), the to-B ask cures ${e4.curedT} where the full-debt ask cures ${e4.curedB}; ` +
        `it recalls ${usd(e4.recT)} instead of ${usd(e4.recB)} and lands at LTV median ${ltv4(e4.landT)} instead of ${ltv4(e4.landB)} (restored to about B, not de-levered, on most positions; ` +
        `${e4.aboveMT} small positions land above M at their first cure and are called again); ` +
        `fees from collateral fall from ${usd(feesOf(e4, 'B'))} to ${usd(feesOf(e4, 'T'))} over ${e4.callsB} / ${e4.callsT} keeper calls (keeper ramp ${ft(e4.rampB, e4.rampT)}, stipend ${ft(e4.stipB, e4.stipT)}, protocol ${ft(e4.protB, e4.protT)}; ` +
        `${e4.moreFeesT.length} of the ${e4.n} to-B runs pay more than their full-debt twin) ` +
        `and the master Transmuter fee from ${usd(e4.tmB)} to ${usd(e4.tmT)}; ${usd(e4.claimT)} of the ${usd(e4.p)} P stays deployed at the end against ${usd(e4.claimB)}; X sold ${ft(e4.xB, e4.xT)} ` +
        `(to B, consistent form ${usd(e4.xcT)}); ΔSALR (to B − full, MR-DESIGN-a-seed ov0) median ${bps(e4Seed.med)}. On EV-4s: cured ${ft(e4s.curedB, e4s.curedT, String)} of ${e4s.n}, X sold ${ft(e4s.xB, e4s.xT)}; ` +
        `on EV-3 (Aave Core USDC): cured ${ft(e3.curedB, e3.curedT, String)} of ${e3.n}, recalled ${ft(e3.recB, e3.recT)}, X sold ${ft(e3.xB, e3.xT)}.`,
      how: 'master\'s Step 1.5 sends each venue min(retrievable, repayTarget − totalRepaid) with repayTarget = the full debt (LiquidationEngine.sol:1314-1320, :1451-1454); recall_to_B sends ' +
        'min(retrievable, (D − B·C) − totalRepaid) (engine.ts recallToBTarget). D − B·C exceeds R_cure = D − M·C because B < M, so a vault that delivers the to-B ask leaves L′ = B ≤ M and the ' +
        'recall-only lane commits with no sale (:1603-1657), exactly where a full-debt ask does. The cure-lane fee base is min(R_liq, E) (:1653-1654): R_liq = (D − B·C)/(1 − B) under the full-debt ask ' +
        '(E ≥ R_liq), E = D − B·C under the to-B ask, so the fee falls by about 1/(1 − B) (≈ 14× at B = 93%) less the fixed stipend. The Transmuter fee is f(u) × the USDC converted ' +
        '(Transmuter.sol:2385-2405; CuratorVault.sol:1641), so it scales with the ask. The vault burns the borrower\'s shares for the value spent (CuratorVault.sol:1659-1668), so the claim ' +
        'not asked for stays deployed. At a call where the vault delivers less than R_cure, both asks take the same E and sell by the same rule: the same call (test/membrane.engine.test.ts, ' +
        '"recall_to_B at a venue that delivers less than R_cure"). The cure test is on L′ before the fees (:1623); Step 9 takes the fees from collateral (:1922-1931) and Cdp.sol:2494-2499 only checks ' +
        'that D/C did not rise, so a delivered to-B ask lands at B·C/(C − fees) (on master a little higher: the Transmuter fee leaves E 1% short of the ask). That is above M once fees > C(M − B)/M: ' +
        `with the $${STIPEND_REF_USD} stipend alone below ${usd(aboveMEdgeUsd(0.88))} of collateral at M = 0.88 and ${usd(aboveMEdgeUsd(0.96))} at 0.96. The call still commits while fees ≤ C(L − B)/L (the monotone check), ` +
        'so between the two edges the cure commits, leaves the position above M at the same price, the keeper calls again, and each committed call pays the stipend again until one reverts ' +
        'LiquidationRaisedLtv and the position locks (test/membrane.engine.test.ts, "recall_to_B on a small position in the above-M band"). The full-debt ask has E up to D and lands near 0.',
      evidence: `filter \`replays\`: event_id = EV-4, ${FILTER_REF_E4}, policy_scenario ∈ {baseline, recall_to_B}, joined on cell_key with policy_scenario := baseline, member (size_usd, ltv) and k_first_s. ` +
        (ex ? `Example: ${pairText(ctx, ex)}. ` : '') +
        `Of the ${singleCured.length} single-episode to-B cures on master in the three reference slices, ${belowB.length} land below B (the ask never exceeds D − B·C; fees and the Transmuter fee only push the landing up). ` +
        `Of the ${oneCall.length} pairs that cure in one call under both asks, ${feeAbove.length} pay more fees from collateral under the to-B ask. ` +
        `Small positions: ${aboveRef.length} to-B first landings in the three reference slices are above M (debt ${aboveDMax === null ? 'n/a' : `≤ ${usdc(aboveDMax)}`}); ${aboveLocked.length} of them are called again and end locked by a LiquidationRaisedLtv revert, X $0. ` +
        `${moreFeesRef.length} of the ${refPairs.length} reference pairs pay more fees from collateral under the to-B ask (${usd(sum(moreFeesRef.map((p) => fees(p.t))))} against ${usd(sum(moreFeesRef.map((p) => fees(p.b))))})` +
        (worstMore ? `; the largest gap: ${pairText(ctx, worstMore)}, fees from collateral ${usdc(fees(worstMore.t))} against ${usdc(fees(worstMore.b))}.` : '.'),
      refute: 'a recall_to_B single-episode cure on master whose landing_ltv is below B = M − 3pp (its ask would have exceeded D − B·C); or a pair where the vault delivered more than D − B·C to the ' +
        'full-debt ask at its first call and the to-B call did not take the recall-only lane; or a pair that cures in one call under both asks where the to-B call pays more fees from collateral (the same call, and the fee base min(R_liq, E) cannot grow when E shrinks); ' +
        'or a single-call to-B cure that lands above M on a position whose collateral at the call, C = (D − r_cure_usd)/M, is at least (M·fees + Transmuter fee)/(M − B) (then (D − E)/(C − fees) ≤ M: the fees and the Transmuter shortfall could not lift it above M). ' +
        'A run with several calls can pay more in all (each committed call pays the stipend again): the small-position band above is that case, not a refutation.',
      scope: 'today\'s Membrane behaviour: recall_to_B is the owner\'s direction of 2026-10-05, not built (OQ-18). The ask is pre-fee with no dMin floor; OQ-18 (a) fees in the ask and (b) dMin on the ask are open and not ruled here. ' +
        'X is master\'s code-form sale; the consistent form is the unmerged R19 proposal. EV-4 holds bbqUSDC\'s walk past t0 + 600 on this side (bound best); the worst side is below. The event is a scenario, not a probability.',
    }));
  // ---- other blocks, full / to B
  const blk = (f: (p: AskPair) => boolean): AskStat => askStat(ctx, pairs.filter(f));
  const evE4 = (p: AskPair): boolean => p.t.event_id === 'EV-4' || p.t.event_id === 'EV-4s';
  const ref1 = (p: AskPair): boolean => p.t.size_line === '1x' && p.t.fill_rule === 'back' && p.t.tm_scenario === 'TM-unbound';
  const worstRef = blk((p) => evE4(p) && p.t.oracle_id === 'incumbent' && p.t.return_leg === 'master' && p.t.rate_scenario === 'MR-CODE' && ref1(p) && p.t.bound === 'worst');
  const otherOr = blk((p) => evE4(p) && p.t.oracle_id !== 'incumbent' && p.t.return_leg === 'master' && ref1(p) && p.t.bound !== 'worst');
  const carry = blk((p) => evE4(p) && p.t.return_leg === 'carry' && ref1(p) && p.t.bound !== 'worst');
  const tms = (['TM-launch-1', 'TM-launch-10'] as const).map((tm) => ({ tm, a: blk((p) => evE4(p) && p.t.tm_scenario === tm && p.t.size_line === '1x' && p.t.bound !== 'worst') }));
  const fills = (['front', 'prorata'] as const).map((f) => ({ f, a: blk((p) => evE4(p) && p.t.fill_rule === f && p.t.size_line === '1x' && p.t.bound !== 'worst') }));
  const ranks = (['first', 'median', 'last'] as const).map((r) => ({ r, a: blk((p) => evE4(p) && p.t.size_line === '10x' && p.t.serve_rank === r && p.t.bound !== 'worst') }));
  const e3o = (['steak', 'carry', 'fills'] as const).map((k) => ({ k, a: blk((p) => p.t.event_id === 'EV-3' && p.t.bound !== 'worst' && (k === 'steak' ? p.t.venue_id === E3_STEAK_VENUE : k === 'carry' ? p.t.return_leg === 'carry' : p.t.fill_rule !== 'back')) }));
  const cf = (a: AskStat): string => `cured ${a.curedB} / ${a.curedT} of ${a.n}`;
  const feeT = (a: AskStat): string => `fees from collateral ${ft(a.rampB + a.stipB + a.protB, a.rampT + a.stipT + a.protT)}`;
  lines.push('', '### Every other block that has baseline (full-debt ask / to-B ask, one row per engine run, feasible call-replays)', '',
    `- **E4 worst side** (bbqUSDC pays nothing after t0 + 600, the SY leg sold on Curve; market oracle, master, 1x, back, TM-unbound): ${cf(worstRef)}; sold ${worstRef.soldB} / ${worstRef.soldT}; X sold ${ft(worstRef.xB, worstRef.xT)}; ` +
      `recalled ${ft(worstRef.recB, worstRef.recT)}; ${feeT(worstRef)}. A group whose own runs read neither paired input but whose sibling did has a worst twin equal to its best side (checked by the build).`,
    `- **E4, the six other oracles** (core block, master, 1x, back, TM-unbound): ${cf(otherOr)}; X sold ${ft(otherOr.xB, otherOr.xT)}; recalled ${ft(otherOr.recB, otherOr.recT)}; Transmuter fee ${ft(otherOr.tmB, otherOr.tmT)}.`,
    `- **E4 carry** (master \`32056e97\` liquidation with the Carry \`236cdf97\` return leg, bonds and rates; not one system on any branch yet; MR-CARRY ov0): ${cf(carry)}; recalled ${ft(carry.recB, carry.recT)}; ` +
      `Transmuter fee ${ft(carry.tmB, carry.tmT)} (fee-free conversion on carry); ${feeT(carry)}; P left deployed ${ft(carry.claimB, carry.claimT)}.`,
    ...tms.map(({ tm, a }) => `- **E4 ${tm}** (master and carry): ${cf(a)}; Transmuter fee ${ft(a.tmB, a.tmT)}; recalled ${ft(a.recB, a.recT)}.`),
    ...fills.map(({ f, a }) => `- **E4 fill_rule ${f}** (master): ${cf(a)}; recalled ${ft(a.recB, a.recT)}.`),
    `- **E4 10x line by serve rank** (subject + 9 cluster-median clones in one vault; the clones run the same ask as the subject): ${ranks.map(({ r, a }) => `${r} ${cf(a)}`).join('; ')}.`,
    `- **E3, the other blocks:** steakUSDC venue ${cf(e3o[0]!.a)}; carry ${cf(e3o[1]!.a)}; fill bounds front and prorata ${cf(e3o[2]!.a)}.`,
    (() => {
      // rolled-back recall over the reference slices, by the revert that rolled it back (RunDiag.rollbacks)
      const refP = callPairs(pairs.filter((p) => askRefE4('EV-4')(p) || askRefE4('EV-4s')(p) || askRefE3()(p)));
      const rb = (side: 'b' | 't', k: keyof RowDiag['rollbacks']): { calls: number; usd: number } => {
        const o = { calls: 0, usd: 0 };
        for (const p of refP) { const d = diagOf(ctx, p[side]); if (d) { o.calls += d.rollbacks[k].calls; o.usd += d.rollbacks[k].usd; } }
        return o;
      };
      const rolled = (side: 'b' | 't', cls: string): number => sum(refP.filter((p) => p.t.window_class === cls).map((p) => p[side].recall_rolled_back_usd));
      const classes = [...new Set(refP.map((p) => p.t.window_class))].sort();
      const ta = { b: rb('b', 'timerActive'), t: rb('t', 'timerActive') };
      const cl = { b: rb('b', 'cureLaneRaisedLtv'), t: rb('t', 'cureLaneRaisedLtv') };
      const sl = { b: rb('b', 'saleRaisedLtv'), t: rb('t', 'saleRaisedLtv') };
      return `- **Rolled-back recall over the reference slices** (\`recall_rolled_back_usd\`, §4.1: the largest per episode, summed over episodes): ${ft(e4.rolledB + e4s.rolledB + e3.rolledB, e4.rolledT + e4s.rolledT + e3.rolledT)}, ` +
        `by class ${classes.map((c) => `${c} ${ft(rolled('b', c), rolled('t', c), money)}`).join(', ')}. By the revert that rolled it back (summed over the reverting calls): ` +
        `cure-lane LiquidationRaisedLtv ${cl.b.calls} / ${cl.t.calls} calls, ${ft(cl.b.usd, cl.t.usd, money)} (the small-position mechanism above; LiquidationEngine.sol:1603-1657, Cdp.sol:2494-2499); ` +
        `LiquidationRaisedLtv after a sale ${sl.b.calls} / ${sl.t.calls} calls, ${ft(sl.b.usd, sl.t.usd, money)}; ` +
        `TimerActive (master Cdp.sol:2370, a mid-window call that does not cure; unchanged under the to-B ask) ${ta.b.calls} / ${ta.t.calls} calls, ${ft(ta.b.usd, ta.t.usd, money)}. ` +
        `Runs with more than one episode (a second breach after a cure): full ${e4.multiEpisodeB + e4s.multiEpisodeB + e3.multiEpisodeB}, to B ${e4.multiEpisodeT + e4s.multiEpisodeT + e3.multiEpisodeT}.`;
    })());
  // ---- where the asks cure differently, by mechanism, over every block
  const all = callPairs(pairs);
  const diff: { key: string; fewer: AskPair[]; more: AskPair[]; n: number }[] = [];
  const keyOf = (p: AskPair): string => `${p.t.event_id}|${p.t.bound === 'worst' ? 'worst' : 'best / none'}|${p.t.size_line === '10x' ? `10x ${p.t.serve_rank}` : '1x'}`;
  const dm = new Map<string, { key: string; fewer: AskPair[]; more: AskPair[]; n: number }>();
  for (const p of all) {
    const k = keyOf(p);
    let g = dm.get(k);
    if (!g) { g = { key: k, fewer: [], more: [], n: 0 }; dm.set(k, g); diff.push(g); }
    g.n++;
    if (p.b.cured === true && p.t.cured !== true) g.fewer.push(p);
    if (p.b.cured !== true && p.t.cured === true) g.more.push(p);
  }
  const whyCount = (ps: AskPair[], dir: 'fewer' | 'more'): string => {
    const m = new Map<AskWhy, number>();
    for (const p of ps) { const w = askWhy(ctx, p, dir); m.set(w, (m.get(w) ?? 0) + 1); }
    return [...m].sort((a, b) => b[1] - a[1]).map(([w, n]) => `${w} ${n}`).join(', ') || '—';
  };
  const dRows = diff.sort((a, b) => a.key.localeCompare(b.key)).map((g) => [...g.key.split('|'), g.n, g.fewer.length, whyCount(g.fewer, 'fewer'), g.more.length, whyCount(g.more, 'more')]);
  const fewerAll = all.filter((p) => p.b.cured === true && p.t.cured !== true);
  const moreAll = all.filter((p) => p.b.cured !== true && p.t.cured === true);
  const byWhy = (ps: AskPair[], dir: 'fewer' | 'more', w: AskWhy): AskPair[] => ps.filter((p) => askWhy(ctx, p, dir) === w);
  const exOf = (ps: AskPair[], n: number): string => ps.slice(0, n).map((p) => pairText(ctx, p)).join(' | ');
  const reb = byWhy(fewerAll, 'fewer', 'rebreach');
  const rlt = byWhy(fewerAll, 'fewer', 'cure_lane_raised_ltv');
  const oth = byWhy(fewerAll, 'fewer', 'other');
  const cln = byWhy(fewerAll, 'fewer', 'clones_drain_vault');
  const rebSkip = new Map<string, number>();
  for (const p of reb) {
    const d = diagOf(ctx, p.t)!;
    const s0 = d.sales[0];
    const k = s0 ? (VENUE_STATE_TEXT[s0.skip ?? 'delivered'] ?? s0.skip!) : 'no sale yet: the episode is open at the path end';
    rebSkip.set(k, (rebSkip.get(k) ?? 0) + 1);
  }
  const rebAbove = reb.filter((p) => landsAboveM(p.t));
  const soldLost = fewerAll.filter((p) => p.t.exposed_usd > 0);
  const soldAbove = soldLost.filter((p) => landsAboveM(p.t));
  const rltCommitted = rlt.filter((p) => p.t.recalled_usd > 0);
  const rltD = rlt.map((p) => p.t.size_usd);
  const rltC = rlt.flatMap((p) => { const r0 = diagOf(ctx, p.t)?.cureLaneReverts[0]; return r0 ? [r0.C] : []; });
  lines.push('', '### Where the two asks cure differently (every block; one row per engine run; feasible call-replays)', '',
    table(['event', 'side', 'line', 'call-replays', 'to B cures fewer', 'why (fewer)', 'to B cures more', 'why (more)'], dRows), '',
    ...(fewerAll.length ? claimBlock({
      claim: `The to-B ask cures fewer than the full-debt ask in ${fewerAll.length} of ${all.length} call-replays: ${rlt.length} revert LiquidationRaisedLtv on the curing recall (small positions), ${reb.length} re-breach a venue that pays less, ` +
        `${cln.length} lose the vault's liquidity to positions served earlier in the 10x line, ${oth.length} other. ` +
        `It cures more in ${moreAll.length}${moreAll.length ? ` (${whyCount(moreAll, 'more')})` : ''}.`,
      how: `**re-breach** (${reb.length}): ${ASK_WHY_TEXT.rebreach}. Two cases, by the first to-B landing: (i) ${reb.length - rebAbove.length} of the ${reb.length} landed at or below M (at about B on a large position, ` +
        'above B by about B·fees/C on a small one) and a later price fall breached M again; (ii) ' +
        `${rebAbove.length} landed above M at their first cure, because the fees exceeded C(M − B)/M (B·C/(C − fees) > M; the cure test is before the fees, LiquidationEngine.sol:1623, :1922-1931), so the next tick called again with no fall needed. ` +
        `Row by row (any attribution), ${soldLost.length} lost cures sold at a later call; ${soldAbove.length} of them (EV-4 ${soldAbove.filter((p) => p.t.event_id === 'EV-4').length}, EV-4s ${soldAbove.filter((p) => p.t.event_id === 'EV-4s').length}) had a first to-B landing above M, ` +
        `and the rule above files ${soldAbove.filter((p) => askWhy(ctx, p, 'fewer') === 'cure_lane_raised_ltv').length} of those under cure-lane LiquidationRaisedLtv, because a curing call reverted before the sale. ` +
        'The full-debt ask pulled up to the whole debt at the first breach, so its position sits near LTV 0 and never breaches again. On the worst side bbqUSDC pays nothing after t0 + 600, and the first call took the DV\'s idle USDC ' +
        '(the DV pays idle first, then its venue, then its CDT buffer, DeploymentVaultBase._payout :729-756). At the second call the vault\'s probe still counts the DV\'s CDT buffer (maxWithdraw, DeploymentVaultBase.sol:452-457), ' +
        'which a USDC vault cannot credit (B7), so the call delivers 0 and bans the vault for 1 day with its pointer (Cdp.sol:3510-3538); that call and every later one sell by master\'s rule (below dMin = $2,000 of debt the rule repays the whole debt). ' +
        'The ban is global (Cdp.sol:3534-3536): on a 10x line the first position whose re-breach call meets the empty DV bans the vault for every position in it. ' +
        `Selling-call venue state: ${[...rebSkip].map(([k, n]) => `${k} ${n}`).join('; ') || '—'}. ` +
        `**cure-lane LiquidationRaisedLtv** (${rlt.length}; debt ${rltD.length ? `${money(Math.min(...rltD))}–${money(Math.max(...rltD))}` : 'n/a'}, collateral at the first revert ${rltC.length ? `${money(Math.min(...rltC))}–${money(Math.max(...rltC))}` : 'n/a'}): ${ASK_WHY_TEXT.cure_lane_raised_ltv}. ` +
        'With E = D − B·C delivered, the call reverts while fees > C(L − B)/L at the calling LTV L (equivalently (φ·E + stipend)·D > E·C, φ = ramp + liqFee), that is with the $20 stipend below about ' +
        `L·$20/(L − B) of collateral at that call (${usd(aboveMEdgeUsd(0.88))} at L = M = 0.88, ${usd(aboveMEdgeUsd(0.96))} at 0.96, less when L is further above M); between that edge and M·fees/(M − B) the cure commits but lands above M, so the position is called again at the same price (the headline claim above). ` +
        `The edge applies at the reverting call: ${rltCommitted.length} of the ${rlt.length} committed at least one to-B cure before it, whose fees shrank the collateral ` +
        `(${usd(sum(rlt.map((p) => fees(p.t))))} from collateral over the ${rlt.length} rows against ${usd(sum(rlt.map((p) => fees(p.b))))} for their full-debt twins). ` +
        'The full-debt ask has E up to D, far above the stipend, so its recall cures. A dMin floor on the ask (OQ-18 (b), open) would make the ask min(D, 2,000) for such positions and remove this mechanism. ' +
        (cln.length ? `**10x first-come** (${cln.length}): ${ASK_WHY_TEXT.clones_drain_vault.replace('the full-debt clones', 'the positions')}; under the to-B ask the clones stay levered at about B, so on a falling path they breach and recall again, and a subject served after them can find the DV's USDC gone.` : ''),
      evidence: `${rlt.length ? `cure-lane revert: ${exOf(rlt, 2)}. ` : ''}${reb.length ? `re-breach: ${exOf(reb, 2)}. ` : ''}${cln.length ? `10x first-come: ${exOf(cln, 1)}. ` : ''}${oth.length ? `other: ${exOf(oth, 1)}. ` : ''}` +
        'Filter `replays`: protocol = membrane, policy_scenario ∈ {baseline, recall_to_B}, rate_scenario = MR-CODE or (MR-CARRY and ov0), infeasible = false, n_calls > 0, baseline cured = true and recall_to_B cured = false, joined on cell_key with policy_scenario := baseline, size_usd, ltv, k_first_s.',
      refute: 'a re-breach pair whose to-B row has one episode (n_calls = 1 and cured = false would be a first-call sale, which the full-debt ask would share); or a cure-lane revert pair where the to-B recall\'s fees from collateral are at most E·C/D; ' +
        'or a pair on the best side whose later to-B call found the vault holding more than R_cure.',
      scope: 'a forecast: these are replays of scenario paths; the to-B ask is the owner\'s direction, not built, pre-fee and with no dMin floor; the worst side is a bound (zero venue liquidity past the pull), not an observation.',
    }) : ['- The to-B ask cures in every call-replay where the full-debt ask cures.']),
    ...(moreAll.length ? ['', ...claimBlock({
      claim: `The to-B ask cures in ${moreAll.length} call-replays where the full-debt ask does not (${whyCount(moreAll, 'more')}).`,
      how: `${ASK_WHY_TEXT.clones_drain_vault[0]!.toUpperCase()}${ASK_WHY_TEXT.clones_drain_vault.slice(1)}; under the to-B ask each clone takes only D − B·C, so the vault still holds the subject's cure.` +
        (moreAll.some((p) => askWhy(ctx, p, 'more') !== 'clones_drain_vault') ? ' The other rows are attributed by rule under "why (more)".' : ''),
      evidence: `${exOf(moreAll, 2)}. Filter: the pairs of the table above with baseline cured = false and recall_to_B cured = true.`,
      refute: 'a 10x pair where the subject\'s to-B call is banned out as the full-debt one is (the clones would then not have left liquidity).',
      scope: 'the 10x clones are synthetic (spec §4.4: nine cluster-median positions in one vault); a forecast of the owner\'s direction, not built.',
    })] : []));
  // ---- recall_to_cure, the lower bound
  const cRef = askStat(ctx, cure.filter((p) => evE4(p) && p.t.oracle_id === 'incumbent' && ref1(p) && p.t.bound !== 'worst'));
  const tRef = askStat(ctx, pairs.filter((p) => evE4(p) && p.t.oracle_id === 'incumbent' && ref1(p) && p.t.bound !== 'worst'));
  const c3 = askStat(ctx, cure.filter((p) => p.t.event_id === 'EV-3' && p.t.bound !== 'worst'));
  const cRefPairs = callPairs(cure.filter((p) => evE4(p) && p.t.oracle_id === 'incumbent' && ref1(p) && p.t.bound !== 'worst'));
  const byLeg = (leg: string): { a: AskStat; cured: AskPair[]; above: AskPair[]; atM: AskPair[]; miss: AskPair[]; rev: AskPair[]; sold: AskPair[] } => {
    const ps = cRefPairs.filter((p) => p.t.return_leg === leg);
    const cured = ps.filter((p) => p.t.cured === true);
    const miss = ps.filter((p) => p.t.cured !== true);
    return { a: askStat(ctx, ps), cured, above: cured.filter((p) => landsAboveM(p.t)), atM: cured.filter((p) => Math.abs((p.t.landing_ltv as number) - (p.t.m_value as number)) <= 1e-9),
      miss, rev: miss.filter((p) => p.t.raised_ltv_revert), sold: miss.filter((p) => p.t.exposed_usd > 0) };
  };
  const cm = byLeg('master'); const cc = byLeg('carry');
  const c3Above = callPairs(cure.filter((p) => p.t.event_id === 'EV-3' && p.t.bound !== 'worst')).filter((p) => p.t.cured === true && landsAboveM(p.t));
  const maxOver = cm.above.length ? Math.max(...cm.above.map((p) => (p.t.landing_ltv as number) / (p.t.m_value as number) - 1)) : 0;
  lines.push('', '### recall_to_cure, the lower bound (counterfactual, not built: the ask sized in CDT to land at M after the cure-lane fees)', '',
    `- **E4 reference** (market oracle, master and carry, 1x, back, TM-unbound): full-debt ask / to cure: ${cf(cRef)}; recalled ${ft(cRef.recB, cRef.recT)}; landing LTV median ${ft(cRef.landB, cRef.landT, ltv4)}; ` +
      `keeper calls ${ft(cRef.callsB, cRef.callsT, (x) => String(x))}; ` +
      `${feeT(cRef)}; Transmuter fee ${ft(cRef.tmB, cRef.tmT)}. The to-B ask on the same slice: cured ${tRef.curedT} of ${tRef.n}, recalled ${usd(tRef.recT)}, landing LTV median ${ltv4(tRef.landT)}.`,
    `- **By leg.** Carry (fee-free conversion): to cure cures ${cc.cured.length} of ${cc.a.n}, ${cc.atM.length} of them landing exactly at M; the other ${cc.miss.length} revert LiquidationRaisedLtv (${cc.sold.length} after a sale); keeper calls ${cc.a.callsT}. ` +
      `Master: ${cm.cured.length} of ${cm.a.n} cure and all ${cm.above.length} of those land above M (by at most ${pct(maxOver, 3)}); the other ${cm.miss.length} revert LiquidationRaisedLtv (${cm.sold.length} after a sale); keeper calls ${cm.a.callsT}. ` +
      `So ${cm.miss.length} of the ${cm.miss.length + cc.miss.length} non-cures are master rows. On E3, ${c3Above.length} of the ${c3.curedT} to-cure cures land above M, all master.`,
    `- **How / why.** The ask E* solves (D − E*)/(C − fee(E*)) = M with the cure lane's fees (keeper ramp, $${STIPEND_REF_USD} stipend, liqFee; engine.ts recallToCureSize), in CDT and before the Transmuter fee. ` +
      'On carry the conversion is fee-free, so E = E* and the position lands at M. On master the vault converts the USDC at f(u) = 1% (TM-unbound; Transmuter.sol:2385-2405) and delivers about 0.99·E* ' +
      '(the CDT buffer part pays none), so the call still passes the pre-fee cure test (L′ ≤ M, LiquidationEngine.sol:1623) but lands just above M, still liquidatable at the same price: ' +
      'the next call asks a few dollars, pays the stipend from collateral, and once the stipend exceeds E·C/D it reverts LiquidationRaisedLtv (Cdp.sol:2494-2499) and the position locks until the price moves. ' +
      'On both legs a position at M is called again on any later tick with a lower price, and each committed call pays the stipend and the ramp again; its fees from collateral can exceed the full-debt ask\'s.',
    '- It is **not** the smallest ask that cures at the call: the cure test is before the fees, so a bare R_cure = D − M·C recall cures whenever the monotone check passes (test/membrane.engine.test.ts, "a bare R_cure recall cures at the call"). ' +
      'It is the smallest ask that lands at or below M after the cure lane\'s fees, on carry. Spec §8.2 sizes recall_to_cure to R_cure; this package sizes it after the fees (RECALL_TO_CURE_SIZING = cure_after_fees), ' +
      'a deviation recorded in MANIFEST `shared_schema_gaps`. Not a policy anyone proposed; the owner\'s direction is the to-B ask (OQ-18).');
  return lines.join('\n');
}

export function renderResults(ctx: ResultsContext): string {
  return [
    header(ctx),
    '',
    '## In short',
    '',
    ...bluntSummary(ctx),
    '',
    changed023Section(ctx),
    '',
    changed022Section(ctx),
    '',
    changed021Section(ctx),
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
    recallAskSection(ctx),
    '',
    scoringSection(ctx),
    '',
    e1Section(ctx),
    '',
    proxiesSection(ctx),
    '',
    missingSection(ctx),
    '',
    '## Detail tables',
    '',
    breachTable(ctx),
    '',
    gapTable(ctx),
    '',
  ].join('\n');
}
