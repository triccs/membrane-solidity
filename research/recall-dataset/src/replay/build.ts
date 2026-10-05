// `npm run build`: the Recall Coverage Dataset release from committed inputs only (spec §7.1 tables, §11 steps 1–6).
//
//   node --experimental-strip-types --no-warnings src/replay/build.ts [--ts=<unix s>] [--grid=release|full|smoke]
//        [--out=<dir>] [--no-gate1]
//
// Inputs: data/chain/<event>/ (the chain pulls, read through sources/chain.ts, sha256-checked against provenance.json),
// the owner's raw Oct 10 pull in inputs/oct10/ (sha256-checked against its PROVENANCE.md: gate 1 at tier = raw, the E1
// Morpho per-event rows, the owner-file cross-check) and the pinned offline sources in .cache/ (membrane-app for the E1
// census and gate 1; Wamia for a cross-check). The build makes NO RPC call.
// Runs E4 (src/replay/e4.ts), E3 (src/replay/e3.ts), E1 (src/replay/e1.ts: the census rows and gate 1 at both tiers) and
// the E1 Morpho rows (src/replay/e1morpho.ts), then writes to data/ (or --out):
//   events, venues, venue_state, transmuter_state, oracle_paths, exit_curves, positions, replays, hypotheses — each as
//   <table>.csv and <table>.jsonl (gzip-compressed when io.ts estimates either above GZIP_ABOVE_BYTES; the JSONL copy of a
//   table whose compressed JSONL exceeds JSONL_DROP_ABOVE_BYTES is removed: its CSV holds the same rows) —
//   plus MANIFEST.json (inputs, row and proxy counts, the grid, the proxy register, validations) and RESULTS.md.
//
// Pure code takes the build timestamp as an argument. Only this CLI entry reads the clock, and only when --ts is absent;
// MANIFEST records which (`build_ts_source`).

import { writeFileSync, mkdirSync, rmSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { ExitCurveRow, HypothesisRow, PositionRow, Proxy, ReplayRow, VenueRow, VenueStateRow } from '../schema.ts';
import { PROVENANCE_LABELS } from '../schema.ts';
import { E3_CHAIN_ANCHORS, E4_ANCHORS, resolvedEventRows, resolvedNonExactEventValues } from '../sources/events.ts';
import { chainProvenance, chainSaltSource, loadChainTable } from '../sources/chain.ts';
import type { ChainEvent } from '../sources/chain.ts';
import { resolveSalt } from '../sources/util.ts';
import { CENSUS_COMMIT } from '../calibration/censusData.ts';
import {
  CURVE_VENUE_ID, E4_DV_ID, E4_LOAN_DECIMALS, PENDLE_VENUE_ID, e4OraclePathRows, e4ProxyEntries, e4VenueRows,
  e4VenueStateRows, incumbentRows, loadE4Inputs, runMembraneCells, transmuterRows,
} from './e4.ts';
import type { E4Inputs, E4MembraneOutput, IncumbentOut } from './e4.ts';
import {
  E3_RELEASE_GRID, E3_START, E3_VENUE_ID, e3IncumbentRows, e3OraclePathRows, e3ProxyEntries, e3RateDrift, e3VenueRows, e3VenueStateRows, expandE3Grid,
  loadE3Inputs, runE3Cells, E3_AAVE_USDT_VENUE,
} from './e3.ts';
import { SYNTHETIC_LAYER_REFERENCE_SIGMA_USD, syntheticLayerStateRows } from './membraneRun.ts';
import type { E3GridBlock, E3IncumbentOut, E3Inputs, E3MembraneOutput } from './e3.ts';
import { E1_REPLAY_INPUT_TIER, runE1, e1ProxyEntries } from './e1.ts';
import type { E1Output } from './e1.ts';
import { E1M_BLOCK_READS, e1MorphoOraclePathRows, e1MorphoProxyEntries, e1MorphoVenueRows, runE1Morpho } from './e1morpho.ts';
import type { E1MorphoOutput } from './e1morpho.ts';
import { crosscheckOct10 } from '../calibration/oct10Crosscheck.ts';
import type { CrosscheckFieldTally, Oct10Crosscheck } from '../calibration/oct10Crosscheck.ts';
import { OCT10_PROVENANCE_FILE, oct10InputsSummary } from '../sources/oct10.ts';
import { GRIDS, expandGrid } from './grid.ts';
import type { GridBlock } from './grid.ts';
import { aggregateCells, cellHypothesis, families } from './score.ts';
import type { CellAggregate } from './score.ts';
import { HYPOTHESIS_COLUMNS, POSITION_COLUMNS, REPLAY_COLUMNS, TRANSMUTER_STATE_COLUMNS, VENUE_STATE_COLUMNS } from './rows.ts';
import { verdictCountKey } from './rows.ts';
import type { ProxyEntry } from './rows.ts';
import { writeTable, cacheCommit, DEFAULT_DATA_DIR } from './io.ts';
import type { TableWrite } from './io.ts';
import { EXIT_CURVE_COLUMNS, EXIT_NEEDS_USD, EXIT_NEEDS_USD_E3, curveExitCurves, parExitCurves, pendleExitCurves } from './exitCurves.ts';
import { hourlySeries, HELD_PROXY } from './liquidity.ts';
import { largestOracleGap, LOAN_ASSET_USD, PT_ASSET_USD } from './paths.ts';
import type { PathValidation } from './paths.ts';
import { recallAskManifest, renderResults } from './results.ts';

export const DATASET_RELEASE = '0.2.3';

/** The measured bound on the stored-totals walk (D6): the vaults' accrual gap, max over the pulled rows. */
function walkAccrualNote(): string {
  const e4 = loadChainTable('e4', 'metamorpho_largest_state').filter((r) => r.market === 'usdc');
  let e4Max = 0;
  for (const r of e4) e4Max = Math.max(e4Max, Number(BigInt(r.total_assets_raw) - BigInt(r.market_assets_raw) - BigInt(r.lost_assets_raw ?? '0')) / 10 ** E4_LOAN_DECIMALS);
  const e3 = loadChainTable('e3', 'metamorpho_hourly');
  let e3Max = 0;
  for (const r of e3) e3Max = Math.max(e3Max, Number(BigInt(r.accrual_gap_raw)) / 10 ** r.asset_decimals);
  const e4Walk = Math.min(...e4.map((r) => Number(BigInt(r.walk_liquidity_raw)) / 10 ** E4_LOAN_DECIMALS));
  return `stored market totals, not accrued: the walk under-states the vault's maxWithdraw by at most its accrual gap (totalAssets − Σ stored supply − lostAssets): ` +
    `≤ $${e4Max.toFixed(2)} on bbqUSDC (E4, ${(e4Max / e4Walk).toExponential(1)} of the smallest walk) and ≤ $${e3Max.toFixed(2)} on steakUSDC (E3 hourly)`;
}
/** Code bases the replays model (spec header; §3.3). */
export const CODE_BASES = {
  master: '32056e979c123e8703ca1478fa182739c52be482',
  carry: '236cdf97dc277e0b29c9ad3607805824d95084b6 (origin/feat/curator-incentives-integration)',
} as const;

/** A table whose gzip JSONL is larger than this keeps its CSV only (the release size budget; README). */
export const JSONL_DROP_ABOVE_BYTES = 4 * 1024 * 1024;

/** E4 exit-curve windows (s from t0) and E3 windows (s from the start block). */
export const E4_EXIT_WINDOWS_S: readonly number[] = [0, 60, 600, 3600, 7200, 28_800, 86_400];
export const E3_EXIT_WINDOWS_S: readonly number[] = [0, 3600, 21_600, 86_400, 2 * 86_400, 4 * 86_400, 7 * 86_400, 14 * 86_400];

export type GridName = keyof typeof GRIDS;

export const E3_GRIDS: Readonly<Record<GridName, readonly E3GridBlock[]>> = {
  release: E3_RELEASE_GRID,
  full: E3_RELEASE_GRID.map((b) => ({ ...b, legs: ['master', 'carry'], fills: ['back', 'front', 'prorata'], rates: 'full' as const })),
  smoke: [E3_RELEASE_GRID[0]!],
};

export interface BuildOptions {
  buildTs: number;
  buildTsSource: 'argument' | 'cli_clock';
  grid: GridName;
  outDir: string;
  withGate1: boolean;
  env?: Record<string, string | undefined>;
  /** Restrict E4 / E3 to some clusters (tests). */
  clusterFilter?: (clusterId: string) => boolean;
  /** Run these grid blocks instead of GRIDS[grid] (tests); MANIFEST records them under the grid name 'custom'. */
  blocks?: readonly GridBlock[];
  e3Blocks?: readonly E3GridBlock[];
  log?: (s: string) => void;
}

export interface BuildResult {
  manifest: Manifest;
  tables: TableWrite[];
  e4: { inputs: E4Inputs; membrane: E4MembraneOutput; incumbent: IncumbentOut };
  e3: { inputs: E3Inputs; membrane: E3MembraneOutput; incumbent: E3IncumbentOut; drift: number };
  e1: E1Output;
  e1m: E1MorphoOutput;
  crosscheck: Oct10Crosscheck;
  replays: ReplayRow[];
  hypotheses: HypothesisRow[];
  exitCurves: ExitCurveRow[];
  aggs: Map<string, CellAggregate>;
}

export interface ChainSourceSummary {
  tables: number;
  rows: number;
  git_head: string | null;
  created_at: { min: string; max: string };
  endpoints: string[];
  canonical_mismatches: number;
  wallet_hash_salt: 'dev' | 'env' | 'none';
}

export interface Manifest {
  dataset: string;
  release: string;
  spec: string;
  build_ts: number;
  build_ts_source: 'argument' | 'cli_clock';
  generator: string;
  inputs: {
    chain: Record<string, ChainSourceSummary>;
    offline: Record<string, { repo: string; commit: string | null; licence: string; used_for: string }>;
    owner: Record<string, { files: ReturnType<typeof oct10InputsSummary>; provenance: string; used_for: string }>;
  };
  rpc_calls: 0;
  code_bases: typeof CODE_BASES;
  wallet_hash_salt: { source: 'env' | 'dev'; publishable: boolean; note: string };
  grid: { name: GridName | 'custom'; blocks: readonly GridBlock[]; cell_specs: number; e3_blocks: readonly E3GridBlock[]; e3_cell_specs: number };
  tables: Record<string, { rows: number; files: TableWrite['files']; columns: readonly string[]; dropped_jsonl: boolean }>;
  proxy_counts: Record<string, Record<string, number>>;
  bound_counts: Record<string, number>;
  proxies: ProxyEntry[];
  label_counts: Record<string, number>;
  validations: Record<string, unknown>;
  stats: Record<string, unknown>;
  verdict_counts: Record<string, Record<string, number>>;
  not_written: Record<string, string>;
  shared_schema_gaps: string[];
  shared_schema_gaps_closed: string[];
}

function countBy<T>(xs: readonly T[], f: (x: T) => string): Record<string, number> {
  const o: Record<string, number> = {};
  for (const x of xs) { const k = f(x); o[k] = (o[k] ?? 0) + 1; }
  return o;
}

function chainSummary(ev: ChainEvent): ChainSourceSummary {
  const p = chainProvenance(ev);
  if (!p) throw new Error(`build: no provenance for data/chain/${ev}`);
  const ts = Object.values(p.tables).map((t) => t.created_at).sort();
  const hosts = new Set<string>();
  let mism = 0;
  let rows = 0;
  let head: string | null = null;
  for (const t of Object.values(p.tables)) {
    for (const h of t.endpoints ?? []) hosts.add(h);
    mism += t.canonical?.mismatches?.length ?? 0;
    rows += t.rows;
    head = head ?? t.git_head ?? null;
  }
  return { tables: Object.keys(p.tables).length, rows, git_head: head, created_at: { min: ts[0]!, max: ts[ts.length - 1]! },
    endpoints: [...hosts].sort(), canonical_mismatches: mism, wallet_hash_salt: chainSaltSource(ev) };
}

/** Relative tolerance at which Wamia's fork-replay oracle counts as agreeing with the chain's observed price(). */
export const WAMIA_AGREE_REL = 1e-6;

/** Wamia (third-party fork replay, pinned .cache/wamia) against the chain pull: positions and the observed oracle. */
async function wamiaCrossCheck(inputs: E4Inputs): Promise<Record<string, unknown>> {
  try {
    const w = await import('../sources/wamia.ts');
    const fork = w.loadWamiaForkPositions();
    const keys = new Set(w.wamiaPositionRows(fork).rows.filter((r) => r.size_usd >= 1000).map((r) => r.position_key));
    const chainKeys = new Set(inputs.subjects.map((s) => s.key));
    let both = 0;
    for (const k of keys) if (chainKeys.has(k)) both++;
    const pts = w.endOfBlockPoints(w.loadWamiaBaselinePath().points);
    const inc = inputs.paths.series.get('EV-4|incumbent')!;
    const byBlock = new Map(inc.path.ticks.map((t) => [t.block, t.collateralPx]));
    let n = 0;
    let maxRel = 0;
    let agreeThrough: number | null = null;
    let firstDiverge: number | null = null;
    for (const p of [...pts].sort((a, b) => a.block - b.block)) {
      const c = byBlock.get(p.block);
      if (c === undefined) continue;
      n++;
      const d = Math.abs(p.oraclePrice / c - 1);
      maxRel = Math.max(maxRel, d);
      if (d <= WAMIA_AGREE_REL && firstDiverge === null) agreeThrough = p.block;
      if (d > WAMIA_AGREE_REL && firstDiverge === null) firstDiverge = p.block;
    }
    return { wamia_loopers: keys.size, chain_loopers: chainKeys.size, in_both: both, oracle_points_compared: n, oracle_max_rel_diff: maxRel,
      oracle_agree_rel: WAMIA_AGREE_REL, oracle_agree_through_block: agreeThrough, oracle_first_diverging_block: firstDiverge };
  } catch (e) {
    return { skipped: e instanceof Error ? e.message : String(e) };
  }
}

/** MANIFEST view of a cross-check field tally (counts only; the first unexplained rows stay in oct10-crosscheck.json). */
function tallyCounts(fs: Record<string, CrosscheckFieldTally>): Record<string, { compared: number; equal: number; explained: Record<string, number>; unexplained: number }> {
  return Object.fromEntries(Object.entries(fs).map(([k, f]) => [k, { compared: f.compared, equal: f.equal, explained: f.explained, unexplained: f.unexplained }]));
}

/** The owner-file cross-check (calibration/oct10Crosscheck.ts) as MANIFEST records it: joins, field tallies, conclusion. */
export function crosscheckManifest(x: Oct10Crosscheck): Record<string, unknown> {
  return {
    version: x.version, salt: x.salt.source, wallets_compared: x.salt.walletsCompared, unexplained: x.unexplained,
    aave: { owner_rows: x.aave.ownerRows, owner_by_chain: x.aave.ownerByChain, join: x.aave.join, fields: tallyCounts(x.aave.fields), intra_block_seq: x.aave.intraBlockSeq },
    morpho: { owner_rows: x.morpho.ownerRows, owner_by_chain: x.morpho.ownerByChain, owner_mainnet_blocks: x.morpho.ownerMainnetBlocks, chain_window: x.morpho.chainWindow, join: x.morpho.join, fields: tallyCounts(x.morpho.fields) },
    chainlink: { owner_rows: x.chainlink.ownerRows, owner_by_feed: x.chainlink.ownerByFeed, round_id_decomposes: x.chainlink.roundIdDecomposes, feed_label: x.chainlink.feedLabel,
      join: x.chainlink.join, fields: tallyCounts(x.chainlink.fields), seeds: x.chainlink.seeds },
    conclusion: x.conclusion,
  };
}

/** What MANIFEST records of the E1 Morpho rows (no clear address: keys are hashed position keys and cluster ids). */
export function e1MorphoManifest(m: E1MorphoOutput): Record<string, unknown> {
  return {
    source: m.source, screen: { rows: m.screen.rows, by_chain: m.screen.byChain, in_window: m.screen.inWindow, by_class: m.screen.byClass,
      candidates: m.screen.candidates.map((c) => ({ chain: c.chain, block: c.block, ts: c.ts, market_id: c.market_id, collateral: c.collateral, loan: c.loan,
        lltv: c.lltv, cls: c.cls, in_window: c.inWindow, repaid_units: c.repaid_units, bad_debt_units: c.bad_debt_units, selected: c.selected, note: c.note })),
      collateral_decision: m.screen.collateralDecision },
    csv_vs_chain: m.csvVsChain,
    positions: m.positions.map((p) => ({
      position_key: p.row.position_key, cluster_id: p.row.cluster_id, chain_id: p.row.chain_id, venue_id: p.row.venue_id, oracle_class: p.oracleClass,
      lltv: p.lltv, start: p.start, events: p.events.length, repaid_usd: p.events.reduce((a, e) => a + e.repaidUsd, 0),
      lif_cost_usd: p.events.reduce((a, e) => a + e.lifCostUsd, 0), bad_debt_usd: p.events.reduce((a, e) => a + e.badDebtUsd, 0),
      liq_price_source: [...new Set(p.events.map((e) => e.pxLiqSource))], incumbent_breach: p.incumbentBreach, membrane_skipped: p.membraneSkipped,
      is_looper: p.isLooper, membrane_runs: p.membrane.length,
    })),
    paths: m.paths.map((p) => {
      const reads = E1M_BLOCK_READS[p.oracle]!;
      return {
        oracle: p.oracle, resolution: p.resolution, ticks: p.path.ticks.length, runs_in_window: p.runsInWindow, grid_checked: p.gridChecked,
        liquidation_prices_checked: p.liquidationPricesChecked, after_pull_ticks: p.afterPull.length,
        block_reads: { read_on: reads.readOn, client: reads.client, from_block: reads.fromBlock, to_block: reads.toBlock, reads: reads.reads, sha256: reads.sha256, crosscheck: reads.crosscheck },
        start_px: p.startPx, min_px: p.minPx, min_block: p.minBlock, end_px: p.endPx,
      };
    }),
    // Diagnostic, never a row: delayed-class runs still armed at the EV-1 path end, re-run on observed prices past it.
    after_pull: m.positions.flatMap((p) => p.membrane.filter((r) => r.afterPull !== null).map((r) => ({
      cluster_id: p.row.cluster_id, size_usd: r.row.size_usd, window_class: r.point.windowClass, m_value: r.point.M, ltv_map: r.ltvMap, ...r.afterPull,
    }))),
    mq7: m.mq7,
  };
}

export async function buildDataset(o: BuildOptions): Promise<BuildResult> {
  const log = o.log ?? (() => {});
  const env = o.env ?? process.env;
  // ---------------- E4 ----------------
  log('E4: loading data/chain/e4');
  const e4in = loadE4Inputs({ clusterFilter: o.clusterFilter });
  const blocks = o.blocks ?? GRIDS[o.grid];
  const cells = expandGrid(blocks);
  log(`E4: ${e4in.subjects.length} subjects in ${new Set(e4in.subjects.map((s) => s.row.cluster_id)).size} clusters; ${cells.length} cell specs (${o.blocks ? 'custom' : o.grid})`);
  const e4inc = incumbentRows(e4in);
  let lastPct = -1;
  const e4m = runMembraneCells(e4in, e4inc, cells, (d, n) => {
    const pct = Math.floor((100 * d) / n);
    if (pct >= lastPct + 10) { lastPct = pct; log(`E4: ${pct}% of cell specs`); }
  });
  log(`E4: ${e4m.rows.length} Membrane rows (${e4m.stats.engineRuns} engine runs), ${e4inc.rows.length} incumbent rows`);
  // ---------------- E3 ----------------
  log('E3: loading data/chain/e3');
  const e3in = loadE3Inputs({ clusterFilter: o.clusterFilter });
  const e3blocks = o.e3Blocks ?? E3_GRIDS[o.grid];
  const e3cells = expandE3Grid(e3blocks);
  const e3inc = e3IncumbentRows(e3in);
  const e3m = runE3Cells(e3in, e3inc, e3cells);
  const drift = e3RateDrift(e3in);
  log(`E3: ${e3in.subjects.length} pure USD loops in ${e3in.clusters.length} clusters; ${e3m.rows.length} Membrane rows; ${e3inc.rows.length} incumbent rows`);
  // ---------------- E1 ----------------
  log('E1: census rows through mechanism = spec' + (o.withGate1 ? ' and gate 1 (tier = committed and tier = raw)' : ''));
  const e1 = runE1(o.buildTs, { env, withGate1: o.withGate1 });
  log('E1: Morpho per-event rows (inputs/oct10/morpho_liquidations.csv, data/chain/e1)');
  const e1m = runE1Morpho({ env });
  log(`E1 Morpho: ${e1m.positionRows.length} positions, ${e1m.replays.length} replays, ${e1m.usdLoopCells.length} looper cells`);
  log('E1: the owner\'s raw pull against data/chain/e1');
  const crosscheck = crosscheckOct10({ env });

  // ---------------- hypotheses ----------------
  const delta = new Map<string, number>([...e4m.delta, ...e3m.delta]);
  const memRows = [...e4m.rows, ...e3m.rows];
  const aggs = aggregateCells(memRows, delta);
  const fams = families(aggs);
  const hyps: HypothesisRow[] = [];
  for (const a of aggs.values()) hyps.push(cellHypothesis(a, fams.get(a.family) ?? [], o.buildTs, a.first.event_id === 'EV-3' ? 'e3' : 'e4'));
  const e1LoopRows = e1.replays.filter((r) => e1.usdLoopCells.includes(r.cell_key));
  for (const a of aggregateCells(e1LoopRows).values()) {
    hyps.push(cellHypothesis(a, [], o.buildTs, 'e1', { note: 'E1 USD-loop cell, E = 0; no MR-DESIGN siblings (E1 SALR and calm history not built)' }));
  }
  // E1 Morpho USD-loop cells (the looper's counterparts on the market oracle): scored like the E1 census loop cell.
  const e1mLoopRows = e1m.replays.filter((r) => e1m.usdLoopCells.includes(r.cell_key));
  for (const a of aggregateCells(e1mLoopRows).values()) {
    hyps.push(cellHypothesis(a, [], o.buildTs, 'e1', { note: 'E1 Morpho USD-loop cell (sUSDe/USDT market oracle), E = 0; no MR-DESIGN siblings (E1 SALR and calm history not built)' }));
  }
  hyps.push(...e1.hypotheses);

  // ---------------- tables ----------------
  const replays: ReplayRow[] = [...e4inc.rows, ...e4m.rows, ...e3inc.rows, ...e3m.rows, ...e1.replays, ...e1m.replays];
  const positions: PositionRow[] = [...e4in.positions, ...e3in.positions, ...e1.positions, ...e1m.positionRows];
  const oraclePaths = [...e4OraclePathRows(e4in.paths), ...e3OraclePathRows(e3in), ...e1MorphoOraclePathRows(e1m)];
  const venues: VenueRow[] = [...e4VenueRows(e4in), ...e3VenueRows(e3in), ...e1MorphoVenueRows(e1m)];
  // spec §6.1: the synthetic CuratorVaults and DVs as venue_state rows (reference split at Σ = SYNTHETIC_LAYER_REFERENCE_SIGMA_USD)
  const e4Layer = venues.filter((v) => v.chain_id === 1 && v.layer === 'curator_vault' && v.exit_chain.includes(E4_DV_ID)).map((v) => v.venue_id);
  const e3Dvs = (['aave_usdc', 'steakusdc'] as const).map((k) => `dv-${E3_VENUE_ID[k]}`);
  const e3Layer = venues.filter((v) => v.layer === 'curator_vault' && e3Dvs.some((d) => v.exit_chain.includes(d))).map((v) => v.venue_id);
  const venueState: VenueStateRow[] = [
    ...e4VenueStateRows(e4in), ...e3VenueStateRows(e3in),
    ...syntheticLayerStateRows({ cvIds: e4Layer, dvIds: [E4_DV_ID], block: E4_ANCHORS.t0.block, ts: E4_ANCHORS.t0.ts }),
    ...syntheticLayerStateRows({ cvIds: e3Layer, dvIds: e3Dvs, block: E3_START.block, ts: E3_START.ts }),
  ];
  const events = resolvedEventRows();
  const transmuter = [...transmuterRows(E4_ANCHORS.t0.block, E4_ANCHORS.t0.ts), ...transmuterRows(E3_START.block, E3_START.ts)];
  // exit_curves
  const t0 = E4_ANCHORS.t0;
  const exitCurves: ExitCurveRow[] = [];
  for (const s of [e4in.market.usdc.series, e4in.market.usdt.series, e4in.walk, e4in.walkUsdt]) {
    exitCurves.push(...parExitCurves({ series: s, event: 'EV-4', startBlock: t0.block, windowsS: E4_EXIT_WINDOWS_S, needs: EXIT_NEEDS_USD, heldProxy: HELD_PROXY }));
  }
  const oracleAt = new Map(e4in.paths.series.get('EV-4|incumbent')!.path.ticks.map((t) => [t.block, t.collateralPx]));
  exitCurves.push(...pendleExitCurves({
    venueId: PENDLE_VENUE_ID, event: 'EV-4', startBlock: t0.block, startTs: t0.ts, windowsS: E4_EXIT_WINDOWS_S, needs: EXIT_NEEDS_USD,
    states: e4in.pendleRows.filter((r) => r.ts >= t0.ts).map((r) => ({ block: r.block, ts: r.ts, state: e4in.pendle.get(r.block)! })),
    navPx: (b) => { const v = oracleAt.get(b); return v === undefined ? null : v / LOAN_ASSET_USD; }, assetUsd: PT_ASSET_USD,
  }));
  exitCurves.push(...curveExitCurves({
    venueId: CURVE_VENUE_ID, event: 'EV-4', startBlock: t0.block, startTs: t0.ts, windowsS: E4_EXIT_WINDOWS_S, needs: EXIT_NEEDS_USD,
    rows: loadChainTable('e4', 'curve_state').filter((r) => r.ts >= t0.ts - 300), reusdDecimals: e4in.reusdDecimals, usdcDecimals: E4_LOAN_DECIMALS, usdcUsd: LOAN_ASSET_USD,
  }));
  const usdtHourly = hourlySeries(E3_AAVE_USDT_VENUE, e3in.reserveRows.filter((r) => r.venue_id === E3_AAVE_USDT_VENUE).map((r) => ({ block: r.block, ts: r.ts, liquidity: r.available_liq })));
  for (const s of [e3in.venueSeries.aave_usdc, e3in.venueSeries.steakusdc, usdtHourly]) {
    const starts = [E3_START.block, E3_CHAIN_ANCHORS.lockOnset.block, ...(e3in.fullLock ? [e3in.fullLock.block] : [])];
    for (const start of starts) {
      exitCurves.push(...parExitCurves({ series: s, event: 'EV-3', startBlock: start, windowsS: E3_EXIT_WINDOWS_S, needs: EXIT_NEEDS_USD_E3, heldProxy: HELD_PROXY }));
    }
  }

  // ---------------- uniqueness checks (primary keys of spec §7.1) ----------------
  const unique = (name: string, keys: string[]): void => {
    const s = new Set(keys);
    if (s.size !== keys.length) throw new Error(`build: duplicate primary key in ${name} (${keys.length - s.size})`);
  };
  unique('replays', replays.map((r) => r.replay_id));
  unique('positions', positions.map((r) => r.position_key));
  unique('hypotheses', hyps.map((h) => h.hyp_id));
  unique('oracle_paths', oraclePaths.map((r) => `${r.event_id}|${r.oracle_id}|${r.block}`));
  unique('venue_state', venueState.map((r) => `${r.venue_id}|${r.block}|${r.proxy}`));
  unique('venues', venues.map((r) => r.venue_id));
  unique('transmuter_state', transmuter.map((r) => `${r.block}|${r.scenario}`));
  unique('exit_curves', exitCurves.map((r) => [r.venue_id, r.event_id, r.start_block, r.window_s, r.slippage_bps, r.slippage_ref, r.aggregate_need_usd, r.fill_rule, r.amm_recovery, r.proxy].join('|')));

  // ---------------- write ----------------
  mkdirSync(o.outDir, { recursive: true });
  const tables: TableWrite[] = [];
  const dropped = new Set<string>();
  const w = async (name: string, cols: readonly string[], rows: readonly object[]): Promise<void> => {
    const t = await writeTable(o.outDir, name, cols, rows);
    const js = t.files.find((f) => f.path.includes('.jsonl'));
    const csv = t.files.find((f) => f.path.endsWith('.csv.gz'));
    if (js && csv && statSync(join(o.outDir, js.path)).size > JSONL_DROP_ABOVE_BYTES) {
      rmSync(join(o.outDir, js.path));
      t.files = t.files.filter((f) => f !== js);
      dropped.add(name);
    }
    tables.push(t);
    log(`wrote ${name}: ${rows.length} rows${dropped.has(name) ? ' (JSONL dropped: CSV.gz only)' : ''}`);
  };
  await w('events', ['event_id', 'name', 'chain_ids', 'start_ts', 'end_ts', 'start_block', 'end_block', 'class', 'path', 'notes'], events);
  await w('venues', ['venue_id', 'chain_id', 'layer', 'protocol', 'dv_variant', 'parent_venue_id', 'queue_index', 'adapter_type', 'asset',
    'exit_asset', 'exit_chain', 'exit_path', 'maturity_ts', 'underlying', 'band', 'membrane_reachable', 'fill_rule_contractual',
    'venue_cap_usd', 'aum_cap_usd', 'dv_buffer_bps'], venues);
  await w('venue_state', VENUE_STATE_COLUMNS, venueState);
  await w('transmuter_state', TRANSMUTER_STATE_COLUMNS, transmuter);
  await w('oracle_paths', ['event_id', 'oracle_id', 'block', 'ts', 'price_usd', 'market_px_usd', 'unpriceable', 'proxy'], oraclePaths);
  await w('exit_curves', EXIT_CURVE_COLUMNS, exitCurves);
  await w('positions', POSITION_COLUMNS, positions);
  await w('replays', REPLAY_COLUMNS, replays);
  await w('hypotheses', HYPOTHESIS_COLUMNS, hyps);

  // ---------------- MANIFEST ----------------
  const buildSalt = resolveSalt(env).source;
  const chainSalts = (['e1', 'e3', 'e4'] as const).map((e) => chainSaltSource(e));
  const allDev = buildSalt === 'dev' || chainSalts.includes('dev');
  const pv: PathValidation = e4in.paths.validation;
  const proxies: ProxyEntry[] = [
    ...e4ProxyEntries(e4in), ...e3ProxyEntries(e3in, drift), ...e1ProxyEntries(e1.residualRel), ...e1MorphoProxyEntries(e1m),
    { id: 'gate1_raw_inputs', side: 'label', value: `the owner's raw pull, ${oct10InputsSummary().filter((f) => !f.file.endsWith('morpho_liquidations.csv')).map((f) => `${f.file} (${f.rows} rows, sha256 ${f.sha256.slice(0, 12)}…)`).join(', ')}, verified against inputs/oct10/${OCT10_PROVENANCE_FILE}; read by membrane-app's build-evidence.ts @ ${CENSUS_COMMIT.slice(0, 8)} (vendored, paths and imports adapted)`, appliesTo: 'every EV-1 census replay and position (E1_REPLAY_INPUT_TIER = raw, through the census input-stage port calibration/rawCensus.ts) and the gate 1 tier = raw hypotheses rows (MANIFEST validations.gate1_raw)', source: 'replay/e1.ts e1RawRunRows; calibration/gate1Raw.ts, rawCensus.ts, vendor/buildEvidence.ts; sources/oct10.ts' },
    { id: 'provenance_slot_estimated', side: 'label', value: PROVENANCE_LABELS.slot_estimated, appliesTo: `events: ${resolvedNonExactEventValues().join(', ')}; EV-4s tick blocks`, source: 'sources/events.ts RESOLVED_EVENT_VALUE_TIERS' },
    { id: 'salr_nav_pt', side: 'label', value: 'PT NAV mark = the market oracle (EV-4: observed price(); EV-4s: the model) on both sides', appliesTo: 'every E4 salr_bps', source: 'spec §6.4; e4.ts' },
    { id: 'rate_scenario_in_salr_only', side: 'label', value: 'the engine holds debt flat inside an event; rate scenarios enter salr_bps and calm_gap_bps_yr', appliesTo: 'every Membrane replay', source: 'rates.ts RATE_NOT_IN_ENGINE' },
    { id: 'rate_variants_written', side: 'label', value: 'MR-CARRY stress gate_u95/u100 and bond carry_design equal stress off / carry_code on every counterpart (D − P = 0; no realized venue loss): the release writes off / carry_code only', appliesTo: 'carry rows', source: 'rates.ts RATE_VARIANTS' },
    { id: 'synthetic_layer_state_reference', side: 'label', value: `venue_state rows of the synthetic CuratorVaults and DVs show the §6.1 split at Σ = $${SYNTHETIC_LAYER_REFERENCE_SIGMA_USD.toLocaleString('en-US')} (CV b0: no buffer; DV: 2.5% USDC idle, 2.5% CDT, 95% venue); each replay scales it to its own Σ`, appliesTo: 'venue_state rows with a cv-syn-* or dv-* venue_id', source: 'membraneRun.ts syntheticLayerStateRows' },
    { id: 'walk_accrual_basis', side: 'label', value: walkAccrualNote(), appliesTo: 'every MetaMorpho queue-walk value (E4 bbqUSDC walk, E3 steakUSDC hourly)', source: 'sources/pull/metamorpho.ts WALK_BASIS_STORED' },
    { id: 'proxy_sides_mixed', side: 'label', value: 'rows whose inputs sit on both proxy sides (e.g. the AMM-only PT sale, bound_worst, with the SY leg at NAV, bound_best): spec §7.1 keeps proxy = bound_worst (the highest), but such a row bounds the outcome on neither side: never quote it as a best or a worst case', appliesTo: 'replays with label proxy_sides_mixed', source: 'membraneRun.ts rowProxy; spec §7.1' },
  ];
  const memAll = [...e4m.rows, ...e3m.rows];
  const verdictCounts: Record<string, Record<string, number>> = {};
  for (const h of hyps) {
    const k = verdictCountKey(h);
    verdictCounts[k] = verdictCounts[k] ?? {};
    verdictCounts[k]![h.verdict] = (verdictCounts[k]![h.verdict] ?? 0) + 1;
  }
  const labelCounts = new Map<string, number>(e4m.labelCounts);
  for (const [k, v] of [...e3m.labelCounts, ...Object.entries(e1m.labelCounts)]) labelCounts.set(k, (labelCounts.get(k) ?? 0) + v);
  const manifest: Manifest = {
    dataset: 'Recall Coverage Dataset',
    release: DATASET_RELEASE,
    spec: 'docs/RESEARCH-RECALL-COVERAGE-DATASET.md',
    build_ts: o.buildTs,
    build_ts_source: o.buildTsSource,
    generator: 'research/recall-dataset/src/replay/build.ts',
    inputs: {
      chain: { e1: chainSummary('e1'), e3: chainSummary('e3'), e4: chainSummary('e4') },
      offline: {
        'membrane-app': { repo: 'github.com/The-Membrane/membrane-app (branch evm-migration)', commit: cacheCommit('membrane-app') ?? CENSUS_COMMIT, licence: 'owner\'s repo; no licence file at the pinned commit', used_for: 'E1 oct10 census: evidence.json (the cohort and its order, the parity check of every census_compat replay row, gate 1 at tier = committed) and its minute grid prices-1m.json (every E1 census replay); its build-evidence.ts is vendored (calibration/vendor/buildEvidence.ts) for the tier = raw re-run' },
        wamia: { repo: 'github.com/HediKharouf0/Wamia', commit: cacheCommit('wamia'), licence: 'ISC (package.json; no LICENSE file)', used_for: 'cross-check only: Wamia\'s fork replay vs the chain pull (validations.wamia_vs_chain)' },
        kaskad: { repo: 'github.com/mryavascann/kaskad (PR #11 head)', commit: cacheCommit('kaskad'), licence: 'MIT', used_for: 'E1 cross-checks (data/chain/e1/kaskad_compare was built by the E1 pull)' },
      },
      owner: {
        'inputs/oct10': {
          files: oct10InputsSummary(), provenance: `inputs/oct10/${OCT10_PROVENANCE_FILE}`,
          used_for: 'the EV-1 census replays and positions (E1_REPLAY_INPUT_TIER = raw) and gate 1 at tier = raw (aave_liquidations_enriched.csv, chainlink_rounds.csv: the files membrane-app\'s census read); the E1 Morpho per-event rows (morpho_liquidations.csv); all three cross-checked against data/chain/e1 (validations.oct10_crosscheck). Raw addresses stay in these inputs; the tables carry salted hashes only',
        },
      },
    },
    rpc_calls: 0,
    code_bases: CODE_BASES,
    wallet_hash_salt: {
      source: allDev ? 'dev' : 'env', publishable: !allDev,
      note: allDev ? 'Wallet hashes use the repo DEV_SALT (the chain pulls ran without RCD_SALT; RCD_SALT is unset at build): NOT private, must not be published. Re-pull and rebuild with RCD_SALT set.' : 'salted with RCD_SALT',
    },
    grid: { name: o.blocks ? 'custom' : o.grid, blocks, cell_specs: cells.length, e3_blocks: e3blocks, e3_cell_specs: e3cells.length },
    tables: Object.fromEntries(tables.map((t) => [t.name, { rows: t.rows, files: t.files, columns: t.columns, dropped_jsonl: dropped.has(t.name) }])),
    proxy_counts: {
      replays: countBy(replays, (r) => r.proxy), oracle_paths: countBy(oraclePaths, (r) => r.proxy),
      venue_state: countBy(venueState, (r) => r.proxy), exit_curves: countBy(exitCurves, (r) => r.proxy),
    },
    bound_counts: countBy(replays, (r) => r.bound),
    proxies,
    label_counts: Object.fromEntries([...labelCounts.entries()].sort((a, b) => a[0].localeCompare(b[0]))),
    validations: {
      e4_paths: pv,
      e4_morpho_flow_rebuild: { usdc: e4in.market.usdc.check, usdt: e4in.market.usdt.check },
      e4_incumbent: e4inc.check,
      e3_aave_vub_rebuild: e3in.aaveCheck,
      e3_incumbent: e3inc.check,
      wamia_vs_chain: await wamiaCrossCheck(e4in),
      gate1: e1.gate1 ? { tier: e1.gate1.tier, rows: e1.gate1.rows, rowsIncluded: e1.gate1.rowsIncluded, verdicts: e1.gate1.verdicts, conclusion: e1.gate1.conclusion } : null,
      gate1_raw: e1.gate1Raw ? {
        ...e1.gate1Raw.manifest,
        committed_gaps: { values: e1.gate1Raw.report.committedGaps.length, matched: e1.gate1Raw.report.committedGaps.filter((t) => t.matchPublished && t.matchRerun).length },
        committed_audit: e1.gate1Raw.report.committedAudit,
        rounding_of_totals: e1.gate1Raw.report.roundingOfTotals,
        published_rounding: e1.gate1Raw.report.publishedRounding,
        census_audits: e1.gate1Raw.report.censusAudits,
        walk_inputs: e1.gate1Raw.report.walkInputs,
      } : null,
      e1_mechanism_correction: e1.summary,
      e1_census_parity: e1.parity,
      e1_correction_buckets: e1.correction,
      e1_tier_change: e1.tierChange,
      oct10_crosscheck: crosscheckManifest(crosscheck),
      e1_morpho: e1MorphoManifest(e1m),
      recall_ask: recallAskManifest({ replays, e4: { membrane: e4m }, e3: { membrane: e3m } }),
    },
    stats: {
      e4: { ...e4m.stats, incumbent_rows: e4inc.rows.length, subjects: e4in.subjects.length, clusters: e4in.clusters.length, excluded_positions: e4in.excluded, calm_cap: e4in.paths.caps, venue_apr: e4in.y0 },
      e3: { ...e3m.stats, incumbent_rows: e3inc.rows.length, loopers: e3in.subjects.length, clusters: e3in.clusters.length, mixed_collateral_accounts: e3in.mixed, rate_drift: drift, susde_apr: e3in.susdeApr, y0: e3in.y0 },
      e1: { census_rows: e1.runRows.length, census_replays: e1.replays.length, morpho_positions: e1m.positionRows.length, morpho_replays: e1m.replays.length,
        morpho_membrane_runs: e1m.positions.reduce((a, p) => a + p.membrane.length, 0), morpho_looper_cells: e1m.usdLoopCells.length, replay_input_tier: E1_REPLAY_INPUT_TIER },
      membrane_rows: memAll.length, cells_scored: aggs.size,
    },
    verdict_counts: verdictCounts,
    not_written: {
      venue_state_synthetic_layers_per_call: 'the synthetic CuratorVault / DV state after each keeper call is per replay (Σ varies with the size line and member) and the PK (venue_id, block, proxy) holds one row per vault and block: the start rows show the §6.1 split at the reference Σ (proxy synthetic_layer_state_reference); a replay scales it to Σ = P + (N − 1)·P_med',
      oracle_paths_ev3_per_collateral: 'EV-3 oracle_paths hold the USDe leg of membrane_core (the 3,600 s Curve TWAP); each collateral basket\'s path is its vault rate × that leg (USDe family) or $1, deterministic from underlying_prices (e3.ts basketPath); the PK (event_id, oracle_id, block) has no collateral column (spec §7.1 column notes: rebuild it from data/chain/e3/underlying_prices)',
      e1_morpho_after_pull: 'EV-1 Morpho delayed-class episodes still armed at the EV-1 end (the events row\'s end_block) are written open (no sale in the row); their expiry call on observed oracle reads past the pull is MANIFEST validations.e1_morpho.after_pull, never a row (spec-change request: a rule for windows that close after an event ends)',
      e1_morpho_base_counterparts: 'the Base Morpho row has a positions row and the observed incumbent row only: the E1 chain pull is mainnet only, so no Base oracle path exists for a Membrane counterpart',
      e1_morpho_membrane_core: 'the EV-1 Morpho counterparts run on the market\'s own oracle (oracle_id incumbent); no membrane_core sUSDe path is built (data/chain/e1 usde_price_path could feed one)',
      exit_curves_ev4s: 'EV-4s changes only the PT price; its venue liquidity is the EV-4 pull (the EV-4 curves apply)',
      recall_log: 'post-launch (spec §7.3)', recall_legs: 'post-launch (spec §7.3)', intents: 'product-side (spec §9)', funnel_events: 'product-side (spec §9)',
      EV_2: 'no pull (spec §5, MQ-7: vault and market ids per chain unresolved)',
    },
    shared_schema_gaps: [
      'EV-1 Morpho line-point rows (M = the market LLTV, the incumbent line) carry m_used = n/a: spec §7.1 names n/a for the E1 census line only; spec-change request (an m_used value for an incumbent line)',
      'oracle_paths PK (event_id, oracle_id, block) has no oracle-address column: EV-1 holds one incumbent oracle (the sUSDe/USDT market oracle of the Morpho rows), so a second EV-1 incumbent oracle would collide (e1morpho.ts refuses it); spec-change request',
      'policy_scenario = recall_to_cure: spec §8.2 sizes it to R_cure = D − M·C; this release sizes it to E* with (D − E*)/(C − fee(E*)) = M after the recall-only lane\'s fees (keeper ramp, stipend, liqFee), in CDT before the Transmuter fee (src/membrane/engine.ts RECALL_TO_CURE_SIZING = cure_after_fees). E* > R_cure, so it is not the smallest ask that cures at the call (the cure test is before the fees, LiquidationEngine.sol:1623); on carry it lands at M, on master about 1% short of E* and just above M. Deviation from the spec, recorded here; spec-change request (or re-run at R_cure)',
    ],
    shared_schema_gaps_closed: [
      'hypotheses.verdict "incomplete", positions.venue_id, venue_state.active / borrowing_enabled / accrued_to_treasury, provenance fork_replay / slot_estimated as labels, the mixed-proxy-sides rule and m_used = n/a on E1 census rows: spec §7.1 as amended (appendix A57); release 0.2.0 listed them here as spec-change requests',
      'hypotheses.cell_key records the MR-DESIGN-a-seed sibling the Material test used; result.tested_cell_key is the tested cell: spec §11 as amended',
      'gate 1 census_compat verdict at tier = committed: the rounding envelope, with the literal ±0.005 verdict in result (spec §7.1 / §8.2 as amended; release 0.2.0 wrote the literal verdict)',
    ],
  };
  writeFileSync(join(o.outDir, 'MANIFEST.json'), JSON.stringify(manifest, null, 2) + '\n');
  const gaps = [...e4in.paths.series.values()].map((s) => ({ event: s.event, oracle: s.oracleId, ...largestOracleGap(s), unpriceable: s.path.ticks.filter((t) => t.unpriceable).length, proxy: s.path.proxy as Proxy }));
  writeFileSync(join(o.outDir, 'RESULTS.md'), renderResults({
    manifest, replays, hyps, aggs, exitCurves, oracleGaps: gaps,
    e4: { inputs: e4in, membrane: e4m, incumbent: e4inc }, e3: { inputs: e3in, membrane: e3m, incumbent: e3inc, drift }, e1, e1m, crosscheck,
  }));
  log('wrote MANIFEST.json and RESULTS.md');
  return { manifest, tables, e4: { inputs: e4in, membrane: e4m, incumbent: e4inc }, e3: { inputs: e3in, membrane: e3m, incumbent: e3inc, drift },
    e1, e1m, crosscheck, replays, hypotheses: hyps, exitCurves, aggs };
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
