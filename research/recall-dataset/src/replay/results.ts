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
import { BORROW_LTV_GAP, LIQ_DEBT_MINIMUM_DEPLOY, TM_USAGE_FEE_DEPLOY, DV_BUFFER_BPS, DV_BUFFER_CDT_SHARE, PROBE_HAIRCUT } from '../membrane/params.ts';
import { e3UsdeRange } from './e3.ts';
import { PROXY_SIDES_MIXED } from './membraneRun.ts';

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
    '## What changed from 0.2.1',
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
      ['spec-change requests in MANIFEST \`shared_schema_gaps\` (verdict \`incomplete\`, \`positions.venue_id\`, the Aave reserve flags, provenance labels, the mixed-proxy-sides rule, E1 \`m_used = n/a\`)', `spec text now (spec appendix A57; MANIFEST \`shared_schema_gaps_closed\`); ${m.shared_schema_gaps.length} gaps remain, both from the E1 Morpho rows`],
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
    .filter((r) => !r.infeasible && r.n_calls > 0 && oneRate(r));
  const pairedBest = anyE4.filter((r) => r.bound === 'best');
  const e3 = sel(rows, { protocol: 'membrane', event_id: 'EV-3' }).filter((r) => !r.infeasible);
  const e3inc = sel(rows, { protocol: 'aave', event_id: 'EV-3' });
  const hv = ctx.hyps.filter((h) => h.change !== 'census_compat' && h.change !== 'spec');
  const cnt = (ev: string, v: string): number => hv.filter((h) => h.hyp_id.startsWith(`${ev}:`) && h.verdict === v).length;
  const e3Seed = sel(e3, { rate_scenario: 'MR-DESIGN-a-seed', ov_scenario: 'ov0', venue_id: E3_AAVE_USDC_VENUE, return_leg: 'master', fill_rule: 'back' });
  const dE3 = e3Seed.map((r) => ctx.e3.membrane.delta.get(r.replay_id)).filter((x): x is number => x !== undefined);
  const g1 = g1Committed(ctx);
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
      `${cnt('e3', 'miss')} miss, ${cnt('e3', 'incomplete')} incomplete; E1 cells: ${cnt('e1', 'incomplete')} incomplete (no E1 SALR or calm history), ${cnt('e1', 'miss')} miss (every member infeasible). ` +
      'No cell can pass before the owner signs a one-sentence story: a near_miss is a cell whose Real, Material and Honest tests pass.',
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
  'Say that recall closes the loop: recall pulls up to the whole debt at breach, so a cured position is de-levered, not restored.',
  'Name the venue chain: the `CuratorVault`, its DeploymentVault, then the external venue under it.',
];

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
        `and census_compat includes ${gr.rowsIncluded.total.toLocaleString('en-US')} rows, as evidence.json does (the committed rebuild: ${e.tierChange ? e.tierChange.committed.includedRows.toLocaleString('en-US') : 'n/a'}; the replays now run on these raw rows, What changed from 0.2.1)`);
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
    lines.push(`- **tier = committed spec rows (\`hypotheses\` only, the evidence.json rebuild):** on the ${c.includedRows.toLocaleString('en-US')} rows census_compat includes on the rounded inputs (${c.excludedFlagFlips} rows flip evidence.json's excluded flag, What changed from 0.2.1) ` +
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

export function renderResults(ctx: ResultsContext): string {
  return [
    header(ctx),
    '',
    '## In short',
    '',
    ...bluntSummary(ctx),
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
