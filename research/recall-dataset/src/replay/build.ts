// `npm run build`: the first Recall Coverage Dataset release from the offline sources (spec §7.1 tables, §11 steps 1–6).
//
//   node --experimental-strip-types --no-warnings src/replay/build.ts [--ts=<unix s>] [--grid=release|full|smoke]
//        [--out=<dir>] [--no-gate1]
//
// Runs E4 (src/replay/e4.ts) and E1 (src/replay/e1.ts), then writes to data/ (or --out):
//   events, venues, venue_state, transmuter_state (the task's "return_leg"), oracle_paths, positions, replays,
//   hypotheses — each as <table>.csv and <table>.jsonl (gzip-compressed when io.ts estimates either file above GZIP_ABOVE_BYTES) —
//   plus MANIFEST.json (source commits, row and proxy counts, the grid, the proxy register, validations) and RESULTS.md.
// exit_curves is not written: no offline source supplies an external venue's withdrawal curve (MANIFEST `not_written`).
//
// Pure code takes the build timestamp as an argument. Only this CLI entry reads the clock, and only when --ts is absent;
// MANIFEST records which (`build_ts_source`).

import { writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { HypothesisRow, PositionRow, Proxy, ReplayRow } from '../schema.ts';
import { allEventRows } from '../sources/events.ts';
import { WAMIA_SOURCE } from '../sources/wamia.ts';
import { CENSUS_COMMIT } from '../calibration/censusData.ts';
import {
  loadE4Inputs, runMembraneCells, incumbentRows, e4VenueRows, e4VenueStateRows, e4TransmuterRows, e4OraclePathRows,
  e4ProxyEntries,
} from './e4.ts';
import type { E4Inputs, E4MembraneOutput, IncumbentCheck } from './e4.ts';
import { runE1, e1ProxyEntries } from './e1.ts';
import type { E1Output } from './e1.ts';
import { GRIDS, expandGrid } from './grid.ts';
import type { GridBlock } from './grid.ts';
import { aggregateCells, cellHypothesis } from './score.ts';
import { HYPOTHESIS_COLUMNS, REPLAY_COLUMNS } from './rows.ts';
import type { HypothesisOut, ProxyEntry } from './rows.ts';
import { writeTable, cacheCommit, DEFAULT_DATA_DIR } from './io.ts';
import type { TableWrite } from './io.ts';
import {
  CAPPED_CAP_PROXY, CAPPED_CAP_PROXY_SIDE, HOLD_LAST_STATE, HOLD_LAST_STATE_SIDE, PRE_EVENT_RATE_PROXY,
  PRE_EVENT_RATE_PROXY_SIDE, TICK_SCHEDULE, largestOracleGap,
} from './paths.ts';
import type { IncumbentValidation } from './paths.ts';
import { renderResults } from './results.ts';

export const DATASET_RELEASE = '0.1.0-offline';
/** Code bases the replays model (spec header; §3.3). */
export const CODE_BASES = {
  master: '32056e979c123e8703ca1478fa182739c52be482',
  carry: '236cdf97dc277e0b29c9ad3607805824d95084b6 (origin/feat/curator-incentives-integration)',
} as const;

export type GridName = keyof typeof GRIDS;

export interface BuildOptions {
  buildTs: number;
  buildTsSource: 'argument' | 'cli_clock';
  grid: GridName;
  outDir: string;
  withGate1: boolean;
  env?: Record<string, string | undefined>;
  /** Restrict E4 to some clusters (tests). */
  clusterFilter?: (clusterId: string) => boolean;
  /** Run these grid blocks instead of GRIDS[grid] (tests); MANIFEST records them under the grid name 'custom'. */
  blocks?: readonly GridBlock[];
  log?: (s: string) => void;
}

export interface BuildResult {
  manifest: Manifest;
  tables: TableWrite[];
  e4: { inputs: E4Inputs; membrane: E4MembraneOutput; incumbent: { rows: ReplayRow[]; check: IncumbentCheck } };
  e1: E1Output;
  replays: ReplayRow[];
  hypotheses: HypothesisOut[];
}

export interface Manifest {
  dataset: string;
  release: string;
  spec: string;
  build_ts: number;
  build_ts_source: 'argument' | 'cli_clock';
  generator: string;
  sources: Record<string, { repo: string; commit: string | null; licence: string; used_for: string }>;
  code_bases: typeof CODE_BASES;
  wallet_hash_salt: { source: 'env' | 'dev'; publishable: boolean; note: string };
  grid: { name: GridName | 'custom'; blocks: readonly GridBlock[]; cell_specs: number; tick_schedule: typeof TICK_SCHEDULE };
  tables: Record<string, { rows: number; files: TableWrite['files']; columns: readonly string[] }>;
  proxy_counts: Record<string, Record<string, number>>;
  bound_counts: Record<string, number>;
  proxies: ProxyEntry[];
  label_counts: Record<string, number>;
  validations: {
    incumbent_oracle_model_vs_wamia: IncumbentValidation;
    incumbent_rule_vs_observed_ev4: IncumbentCheck;
    gate1: { tier: string; rows: unknown; rowsIncluded: unknown; conclusion: string[] } | null;
    e1_mechanism_correction: E1Output['summary'];
  };
  e4_stats: E4MembraneOutput['stats'] & { incumbent_rows: number; subjects: number; clusters: number; excluded_positions: number };
  not_written: Record<string, string>;
  shared_schema_gaps: string[];
}

function countBy<T>(xs: readonly T[], f: (x: T) => string): Record<string, number> {
  const o: Record<string, number> = {};
  for (const x of xs) { const k = f(x); o[k] = (o[k] ?? 0) + 1; }
  return o;
}

function pathProxyEntries(): ProxyEntry[] {
  return [
    { id: 'pre_event_rate', side: PRE_EVENT_RATE_PROXY_SIDE, value: PRE_EVENT_RATE_PROXY, appliesTo: 'EV-4 ESA and capped_discount ticks in the first hour (3,600 s TWAP reads before t0)', source: 'paths.ts PRE_EVENT_RATE_PROXY' },
    { id: 'hold_last_state', side: HOLD_LAST_STATE_SIDE, value: HOLD_LAST_STATE, appliesTo: 'EV-4 ticks after Wamia\'s last point (t0 + 3,072 s), every oracle but fixed_curve', source: 'paths.ts HOLD_LAST_STATE; task' },
    { id: 'capped_discount_cap', side: CAPPED_CAP_PROXY_SIDE, value: JSON.stringify(CAPPED_CAP_PROXY), appliesTo: 'capped_discount_max / _p99 paths on EV-4 and EV-4s', source: 'paths.ts CAPPED_CAP_PROXY (calm history not offline)' },
    { id: 'underlying_flat', side: 'label', value: 'underlying (PT accounting asset) $1, flat', appliesTo: 'fixed_curve, ESA, capped_discount paths', source: 'paths.ts UNDERLYING_USD; spec §11 step 4' },
    { id: 'tick_schedule', side: 'label', value: JSON.stringify(TICK_SCHEDULE), appliesTo: 'keeper clock of every E4 replay (calls on coarse ticks counted in label_counts.coarse_tick_call)', source: 'paths.ts TICK_SCHEDULE' },
    { id: 'esa_band_interim', side: 'label', value: 'twap 3600 s, baseline 3%/yr, max 15/25/50%/yr', appliesTo: 'membrane_esa_* paths', source: 'spec §11 step 4 (0), OQ-7' },
  ];
}

export async function buildDataset(o: BuildOptions): Promise<BuildResult> {
  const log = o.log ?? (() => {});
  const env = o.env ?? process.env;
  log(`E4: loading inputs`);
  const inputs = loadE4Inputs(env, { clusterFilter: o.clusterFilter });
  const blocks = o.blocks ?? GRIDS[o.grid];
  const cells = expandGrid(blocks);
  log(`E4: ${inputs.subjects.length} subjects in ${new Set(inputs.subjects.map((s) => s.row.cluster_id)).size} clusters; ${cells.length} cell specs (${o.grid})`);
  let lastPct = -1;
  const membrane = runMembraneCells(inputs, cells, (d, n) => {
    const pct = Math.floor((100 * d) / n);
    if (pct >= lastPct + 10) { lastPct = pct; log(`E4: ${pct}% of cell specs`); }
  });
  const incumbent = incumbentRows(inputs);
  log(`E4: ${membrane.rows.length} Membrane replay rows (${membrane.stats.engineRuns} engine runs), ${incumbent.rows.length} incumbent rows`);
  log('E1: census rows through mechanism = spec' + (o.withGate1 ? ' and gate 1' : ''));
  const e1 = runE1(o.buildTs, { env, withGate1: o.withGate1 });

  // ---- hypotheses: one rung-0 row per tested Membrane cell (E4) and per E1 looper cell, plus the gate 1 rows ----
  const hyps: HypothesisOut[] = [];
  const e4Aggs = aggregateCells(membrane.rows);
  for (const a of e4Aggs.values()) hyps.push(cellHypothesis(a, o.buildTs, 'e4'));
  const e1LoopRows = e1.replays.filter((r) => e1.usdLoopCells.includes(r.cell_key));
  for (const a of aggregateCells(e1LoopRows).values()) hyps.push(cellHypothesis(a, o.buildTs, 'e1', { note: 'E1 USD-loop cell, E = 0' }));
  hyps.push(...e1.hypotheses);

  const replays: ReplayRow[] = [...incumbent.rows, ...membrane.rows, ...e1.replays];
  const positions: PositionRow[] = [...inputs.positions, ...e1.positions];
  const oraclePaths = e4OraclePathRows(inputs.paths);
  const venueState = e4VenueStateRows(inputs);
  const venues = e4VenueRows(inputs);
  const events = allEventRows();
  const transmuter = e4TransmuterRows();

  // ---- uniqueness checks (primary keys of spec §7.1) ----
  const unique = (name: string, keys: string[]): void => {
    const s = new Set(keys);
    if (s.size !== keys.length) throw new Error(`build: duplicate primary key in ${name}`);
  };
  unique('replays', replays.map((r) => r.replay_id));
  unique('positions', positions.map((r) => r.position_key));
  unique('hypotheses', hyps.map((h) => h.hyp_id));
  unique('oracle_paths', oraclePaths.map((r) => `${r.event_id}|${r.oracle_id}|${r.block}`));
  unique('venue_state', venueState.map((r) => `${r.venue_id}|${r.block}|${r.proxy}`));
  unique('venues', venues.map((r) => r.venue_id));

  // ---- write ----
  mkdirSync(o.outDir, { recursive: true });
  const tables: TableWrite[] = [];
  const w = async (name: string, cols: readonly string[], rows: readonly object[]): Promise<void> => {
    tables.push(await writeTable(o.outDir, name, cols, rows));
    log(`wrote ${name}: ${rows.length} rows`);
  };
  await w('events', ['event_id', 'name', 'chain_ids', 'start_ts', 'end_ts', 'start_block', 'end_block', 'class', 'path', 'notes'], events);
  await w('venues', ['venue_id', 'chain_id', 'layer', 'protocol', 'dv_variant', 'parent_venue_id', 'queue_index', 'adapter_type', 'asset',
    'exit_asset', 'exit_chain', 'exit_path', 'maturity_ts', 'underlying', 'band', 'membrane_reachable', 'fill_rule_contractual',
    'venue_cap_usd', 'aum_cap_usd', 'dv_buffer_bps'], venues);
  await w('venue_state', ['venue_id', 'block', 'ts', 'tx_index_range', 'supply', 'borrow', 'available_liq', 'underlying_balance', 'deficit',
    'utilization', 'supply_rate', 'borrow_rate', 'optimal_usage_ratio', 'paused', 'frozen', 'supply_cap', 'borrow_cap', 'queue_depth',
    'cooldown_s', 'ln_implied_rate', 'mid_px_usd', 'nav_px_usd', 'depth_curve', 'cdt_buffer', 'usdc_idle', 'proxy', 'proxy_err_usd'], venueState);
  await w('transmuter_state', ['block', 'ts', 'cumulative_paired_deposited', 'cumulative_paired_swapped_in', 'transmuter_cdt',
    'senior_refill_escrow', 'usage_fee', 'util_fee', 'scenario'], transmuter);
  await w('oracle_paths', ['event_id', 'oracle_id', 'block', 'ts', 'price_usd', 'market_px_usd', 'unpriceable', 'proxy'], oraclePaths);
  await w('positions', ['position_key', 'event_id', 'protocol', 'chain_id', 'wallet_hash', 'collateral', 'debt_asset', 'ltv', 'lltv_or_lt',
    'size_usd', 'deployed_usd', 'cluster_id', 'open_ts', 'close_ts'], positions);
  await w('replays', REPLAY_COLUMNS, replays);
  await w('hypotheses', HYPOTHESIS_COLUMNS, hyps);

  const salt = inputs.hashSalt;
  const manifest: Manifest = {
    dataset: 'Recall Coverage Dataset',
    release: DATASET_RELEASE,
    spec: 'docs/RESEARCH-RECALL-COVERAGE-DATASET.md',
    build_ts: o.buildTs,
    build_ts_source: o.buildTsSource,
    generator: 'research/recall-dataset/src/replay/build.ts',
    sources: {
      wamia: { repo: 'github.com/HediKharouf0/Wamia', commit: cacheCommit('wamia'), licence: 'ISC (package.json; no LICENSE file)', used_for: `E4 positions, oracle path, liquidations (${WAMIA_SOURCE})` },
      kaskad: { repo: 'github.com/mryavascann/kaskad (PR #11 head)', commit: cacheCommit('kaskad'), licence: 'MIT (LICENSE, © 2026 Rıfat Buğra Yavaşcan and Marwa İpek)', used_for: 'E1 block anchors and liquidation cross-checks (sources/kaskad.ts)' },
      'membrane-app': { repo: 'github.com/The-Membrane/membrane-app (branch evm-migration)', commit: cacheCommit('membrane-app') ?? CENSUS_COMMIT, licence: 'owner\'s repo; no licence file at the pinned commit', used_for: 'E1 oct10 census and minute grid (gate 1, mechanism correction)' },
    },
    code_bases: CODE_BASES,
    wallet_hash_salt: {
      source: salt, publishable: salt === 'env',
      note: salt === 'dev' ? 'RCD_SALT unset: wallets hashed with the repo DEV_SALT; the hashes are NOT private and must not be published. Set RCD_SALT and rebuild.' : 'salted with RCD_SALT',
    },
    grid: { name: o.blocks ? 'custom' : o.grid, blocks, cell_specs: cells.length, tick_schedule: TICK_SCHEDULE },
    tables: Object.fromEntries(tables.map((t) => [t.name, { rows: t.rows, files: t.files, columns: t.columns }])),
    proxy_counts: {
      replays: countBy(replays, (r) => r.proxy),
      oracle_paths: countBy(oraclePaths, (r) => r.proxy),
      venue_state: countBy(venueState, (r) => r.proxy),
    },
    bound_counts: countBy(replays, (r) => r.bound),
    proxies: [...pathProxyEntries(), ...e4ProxyEntries(), ...e1ProxyEntries(e1.residualRel)],
    label_counts: Object.fromEntries([...membrane.labelCounts.entries()].sort((a, b) => a[0].localeCompare(b[0]))),
    validations: {
      incumbent_oracle_model_vs_wamia: inputs.paths.validation,
      incumbent_rule_vs_observed_ev4: incumbent.check,
      gate1: e1.gate1 ? { tier: e1.gate1.tier, rows: e1.gate1.rows, rowsIncluded: e1.gate1.rowsIncluded, conclusion: e1.gate1.conclusion } : null,
      e1_mechanism_correction: e1.summary,
    },
    e4_stats: { ...membrane.stats, incumbent_rows: incumbent.rows.length, subjects: inputs.subjects.length,
      clusters: new Set(inputs.subjects.map((s) => s.row.cluster_id)).size, excluded_positions: inputs.excluded },
    not_written: {
      exit_curves: 'no offline source holds an external venue\'s withdrawal curve or DEX depth for E4/E1 (needs FORK_URL pulls: Morpho market(id) per block, Pendle readState/_storage, Curve get_dy)',
      venue_state_synthetic_layers: 'spec §6.1 asks for curator_vault/dv venue_state rows, but one synthetic vault id holds a different state per cell (Σ varies with the size line and member) and the PK (venue_id, block, proxy) cannot hold them; the split is the fixed §6.1 rule (2.5% DV idle, 2.5% DV CDT, 95% venue) applied to Σ = P + (N − 1)·P_med',
      recall_log: 'post-launch (spec §7.3)', recall_legs: 'post-launch (spec §7.3)', intents: 'product-side (spec §9)', funnel_events: 'product-side (spec §9)',
      EV_2: 'no offline source (spec §5, MQ-7)', EV_3: 'no offline source (needs Aave Core USDC per-block pulls)',
    },
    shared_schema_gaps: [
      'HypothesisRow lacks `tier` and the verdict "n/a" (spec §7.1); written here via rows.ts HypothesisOut',
      'ReplayRow lacks bond_required_usd / bridge_required_usd (spec §7.1, carry lines); not written',
      'PolicyScenario has commit_partial_recall; spec §7.1 splits it into _unpaid / _paid (the engine runs the unpaid form)',
      'PositionRow has no venue_id (spec §11 step 3 cluster key includes the venue); clusters carry it inside cluster_id',
    ],
  };
  writeFileSync(join(o.outDir, 'MANIFEST.json'), JSON.stringify(manifest, null, 2) + '\n');
  const gaps = [...inputs.paths.series.values()].map((s) => ({ event: s.event, oracle: s.oracleId, ...largestOracleGap(s), unpriceable: s.path.ticks.filter((t) => t.unpriceable).length, proxy: s.path.proxy as Proxy }));
  writeFileSync(join(o.outDir, 'RESULTS.md'), renderResults({ manifest, replays, e4: { inputs, membrane, incumbent }, e1, oracleGaps: gaps, hyps: hyps as unknown as HypothesisRow[] }));
  log('wrote MANIFEST.json and RESULTS.md');
  return { manifest, tables, e4: { inputs, membrane, incumbent }, e1, replays, hypotheses: hyps };
}

// ---------------------------------------------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------------------------------------------

export function parseArgs(argv: readonly string[], clockSeconds: () => number): Omit<BuildOptions, 'env' | 'log'> {
  let ts: number | null = null;
  let grid: GridName = 'release';
  let outDir = DEFAULT_DATA_DIR;
  let withGate1 = true;
  for (const a of argv) {
    const [k, v] = a.includes('=') ? [a.slice(0, a.indexOf('=')), a.slice(a.indexOf('=') + 1)] : [a, ''];
    if (k === '--ts') { ts = Number(v); if (!Number.isInteger(ts) || ts <= 0) throw new Error(`--ts must be unix seconds, got ${v}`); }
    else if (k === '--grid') { if (!(v in GRIDS)) throw new Error(`--grid must be one of ${Object.keys(GRIDS).join(', ')}`); grid = v as GridName; }
    else if (k === '--out') outDir = v;
    else if (k === '--no-gate1') withGate1 = false;
    else throw new Error(`unknown argument ${a}`);
  }
  return ts === null
    ? { buildTs: clockSeconds(), buildTsSource: 'cli_clock', grid, outDir, withGate1 }
    : { buildTs: ts, buildTsSource: 'argument', grid, outDir, withGate1 };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const opts = parseArgs(process.argv.slice(2), () => Math.floor(Date.now() / 1000));
  const t0 = Date.now();
  buildDataset({ ...opts, log: (s) => console.error(`[build +${((Date.now() - t0) / 1000).toFixed(1)}s] ${s}`) })
    .then((r) => {
      for (const t of r.tables) console.log(`${t.name.padEnd(17)} ${String(t.rows).padStart(8)} rows  ${t.files.map((f) => f.path).join(', ')}`);
      console.log(`MANIFEST.json, RESULTS.md → ${opts.outDir}`);
    })
    .catch((e: unknown) => { console.error(e); process.exit(1); });
}
