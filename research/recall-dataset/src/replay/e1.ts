// E1 (Oct 10–11 2025) replay on the oct10 census rows (spec §5 E1 row, §8.2 validation gate 1 and the mechanism
// correction, §11 step 1, §12 rung 5).
//
// What runs: every census cohort row (membrane-app evm-migration @ 28c674d1, evidence.json, 2,350 Aave accounts) through
// mechanism = spec (this package's engine, src/membrane/) with E = 0, beside mechanism = census_compat (the vendored
// census engine, src/calibration/). The per-row difference is the mechanism correction (spec §8.2: "a result, not a gate
// failure"), logged in `hypotheses` as rung 0, change = spec, verdict n/a, beside each row's gate 1 census_compat row
// (spec §7.1: two rows per census row, the same tier; calibration/gate1.ts gate1HypothesisRows).
//
// The spec engine on a census row (named choices; everything else is the master deploy values of membrane/params.ts):
//   - window class by the row's line M: no_delay when M > 0.90 (a cap above 90% stamps w = 0,
//     script/DeployFullSystem.s.sol:1127; Collateral.sol:424-432), else delayed_w04 (owner-path 4%, :254);
//   - E = 0 (the census credits no recall, build-evidence.ts:1950-1953): the position has no deployedTo venue;
//   - deploy fees: liqFee 1%, $20 stipend, liqDebtMinimum 2,000 (membrane/params.ts);
//   - keeper latency one block (E1_K_FIRST_S / E1_K_EXP_S), quantized to the census's 60 s grid: the first call lands on
//     the grid minute after the breach minute (the census calls on the breach minute itself);
//   - sale discount 0 (E1_SALE_DISCOUNT): the census sells at the oracle value (curePath.ts:369-374), so the correction
//     isolates the mechanism, not a sale-price model;
//   - a row with no price series (the census then takes one repay at t0, curePath.ts:338-347) runs on a FLAT price held
//     from t0 to the census grid end (E1_NO_SERIES_PATH): no price, no move. Labeled on those rows.
//
// Rows are grouped for the clean-story test (spec §11 step 3; §5 E1 row; §12 rung 5):
//   usd_loop      USD-yielding collateral against USD debt (sources/clusters.ts looper filter): E1 looper cells;
//   cross_asset   volatile collateral (ETH, BTC, ARB, …): labeled cross-asset (rung 5), kept out of looper scoring;
//   stable_other  non-yielding stable collateral (USDC, USDT, DAI, …): not a loop, not scored.
//
// The Morpho per-event rows (spec §8.1 (c), MQ-7: the observed Liquidate logs of the USD loops and their Membrane
// counterparts) are built by e1morpho.ts on the same config and engine call (e1SpecConfig, runE1SpecEngine).
//
// Gate 1 (spec §8.2, §7.1) is written at both tiers: tier = committed (calibration/gate1.ts on evidence.json's own
// rounded fields) and tier = raw (calibration/gate1Raw.ts on the owner's raw pull, inputs/oct10: the census re-run
// reproduces evidence.json byte for byte). Each tier writes two hypotheses rows per census row (census_compat, spec).
// The EV-1 `replays` and `positions` rows are built on the committed inputs (E1_REPLAY_INPUT_TIER); the tier = raw
// spec rows in `hypotheses` carry the same mechanism correction on the raw inputs.

import type { MembraneConfig, MembranePositionInit, PricePath } from '../common/contracts.ts';
import type { HypothesisRow, PositionRow, ReplayRow, WindowClass } from '../schema.ts';
import { makeConfig, MAX_LTV_HARD_CAP, ONE_BLOCK_S } from '../membrane/params.ts';
import { runEpisodes } from '../membrane/episode.ts';
import type { EpisodeResult, ReplayOutcomeFields } from '../membrane/episode.ts';
import { constantSale } from '../membrane/mocks.ts';
import { CENSUS_STABLES } from '../calibration/censusCompat.ts';
import type { CensusEngine, CensusEngineInput, CensusEngineOutput } from '../calibration/censusCompat.ts';
import { loadCensus, CENSUS_COMMIT } from '../calibration/censusData.ts';
import type { CensusFiles, EvidenceRow } from '../calibration/censusData.ts';
import { runCensusRows, summarizeCensusRun, runGate1, gate1HypothesisRows, mechanismCorrectionRows } from '../calibration/gate1.ts';
import { gate1RawForBuild } from '../calibration/gate1Raw.ts';
import type { Gate1RawManifest, Gate1RawReport } from '../calibration/gate1Raw.ts';
import type { Gate1HypothesisOptions } from '../calibration/gate1.ts';
import type { CensusRunRow, CensusRunSummary, Gate1Report } from '../calibration/gate1.ts';
import { clusterPositions, isUsdYieldingCollateral, ltvBand } from '../sources/clusters.ts';
import { resolveSalt, walletHash } from '../sources/util.ts';
import { CHAIN_ID, aaveVenueId } from '../sources/events.ts';
import { oct10OracleResidual } from '../sources/membraneApp.ts';
import { cellKeyHash, noCallOutcome, pickOutcome, replayId } from './rows.ts';
import type { ProxyEntry } from './rows.ts';

// ---------------------------------------------------------------------------------------------------------------
// Named choices
// ---------------------------------------------------------------------------------------------------------------

/** One-block keeper latency (ONE_BLOCK_S), quantized to the census grid. MODELING CHOICE. */
export const E1_K_FIRST_S = ONE_BLOCK_S;
export const E1_K_EXP_S = ONE_BLOCK_S;
/** Census parity: the sale clears at the oracle value (curePath.ts:369-374). MODELING CHOICE. */
export const E1_SALE_DISCOUNT = 0;
/**
 * A sale at the oracle value with no slippage is the optimistic side of any sale model (spec §3.5 prices the sell wall on
 * the §6.2 model, bound_worst), so an EV-1 spec row whose run sells carries proxy bound_best (audit 0.2.0).
 */
export const E1_SALE_PROXY = 'bound_best' as const;
/** Lines above this get the no-delay class (cap > 90% ⇒ w = 0; MAX_LTV_HARD_CAP, Constants.sol:23). */
export const E1_NO_DELAY_ABOVE = MAX_LTV_HARD_CAP;
/** Transmuter scenario label of the spec rows (E = 0, so it never acts). */
export const E1_TM = 'TM-unbound' as const;
/** No recall venue: E = 0. The replay's venue_id records that. */
export const E1_NO_VENUE = 'none';
/**
 * The census inputs the EV-1 `replays` and `positions` rows are built on: the committed evidence.json rebuild (rounded
 * fields; a few rows flip a categorical field on input rounding, logged in gate 1). MODELING CHOICE (release 0.2.1):
 * the raw inputs (inputs/oct10) differ from them only inside each row's committed rounding box (gate1-raw-report.json
 * committedAudit) and carry the mechanism correction as the tier = raw `hypotheses` rows; RESULTS.md reports both.
 */
export const E1_REPLAY_INPUT_TIER = 'committed' as const;

/**
 * Chain names in the census → chain ids (ethereum-lists/chains: eip155-1, -42161, -10, -8453). Optimism and Base are
 * not in sources/events.ts CHAIN_ID (no E1–E4 kit entry there), so they are listed here.
 */
export const E1_CHAIN_IDS: Readonly<Record<string, number>> = {
  mainnet: CHAIN_ID.ethereum, arbitrum: CHAIN_ID.arbitrum, optimism: 10, base: 8453,
};

export type E1Group = 'usd_loop' | 'cross_asset' | 'stable_other';

export function e1Group(row: Pick<EvidenceRow, 'collSymbol'>): E1Group {
  if (isUsdYieldingCollateral(row.collSymbol)) return 'usd_loop';
  if (CENSUS_STABLES.has(row.collSymbol)) return 'stable_other';
  return 'cross_asset';
}

/** D/C of a census row; the published ltv0 (5 dp) when the cents round to 0 (one Base row has $0.00 / $0.00). */
export function e1Ltv(debtUsd: number, collateralUsd: number, publishedLtv0: number): number {
  const x = debtUsd / collateralUsd;
  return Number.isFinite(x) ? x : publishedLtv0;
}

export function e1WindowClass(line: number): 'no_delay' | 'delayed_w04' {
  return line > E1_NO_DELAY_ABOVE ? 'no_delay' : 'delayed_w04';
}

// ---------------------------------------------------------------------------------------------------------------
// The spec engine as a CensusEngine
// ---------------------------------------------------------------------------------------------------------------

/** ASSUMPTION for a row without a price series: the price is held flat from t0 to the census grid end. */
export const E1_NO_SERIES_PATH = 'flat_price_to_grid_end' as const;

/** The flat path for a row without a series: one tick per grid minute from t0 (index i0) to the last grid index. */
export function flatPathToGridEnd(input: CensusEngineInput, gridCount: number): PricePath {
  const n = Math.max(2, gridCount - input.i0);
  const ticks = new Array(n);
  for (let i = 0; i < n; i++) ticks[i] = { block: input.i0 + i, ts: input.t0Ts + i * input.stepSeconds, collateralPx: 1, marketPx: 1 };
  return { id: `census:${input.key}:flat`, proxy: 'none', proxyErrUsd: null, ticks };
}

export interface SpecCensusExtra {
  windowClass: 'no_delay' | 'delayed_w04';
  flatPath: boolean;
  outcome: ReplayOutcomeFields;
  raisedLtvRevertLtvs: number[];
  badDebtUsd: number;
  feesUsd: number;
}

/** Map one EpisodeResult to the census output vocabulary (curePath.ts CureWalkResult). */
export function specOutcomeToCensus(r: EpisodeResult, t0Ts: number, stepS: number, ltv0: number, line: number): CensusEngineOutput {
  let closed = 0;
  let sales = 0;
  let firstSale: { ts: number; lane: string | null; reason: string } | null = null;
  for (const c of r.calls) {
    const o = c.outcome;
    if (o.reverted) continue;
    if (o.kind === 'sell' || o.kind === 'full_close') {
      sales++;
      closed += o.sale ? o.sale.realizedUsd : 0;
      if (firstSale === null) firstSale = { ts: o.ts, lane: o.lane, reason: c.reason };
    }
  }
  let outcome: string;
  if (firstSale !== null) {
    if (firstSale.lane === 'BrokeWindow') outcome = 'sold-at-band';
    else if (firstSale.lane === 'DelayExpired') outcome = 'sold-at-expiry';
    else outcome = firstSale.reason === 'first' && r.episodes[0]?.tArmTs == null ? 'sold-at-t0' : 'sold-at-band';
  } else if (r.episodes.some((e) => e.outcome === 'cure')) {
    outcome = 'cured-then-held';
  } else if (r.raisedLtvRevertLtvs.length > 0) {
    // Spec-only outcome: every selling call reverted LiquidationRaisedLtv (the OQ-12 lock band) and none committed.
    outcome = 'held-raised-ltv-lock';
  } else {
    outcome = 'held';
  }
  return {
    closedUsd: closed,
    closedAtIndex: firstSale === null ? null : Math.round((firstSale.ts - t0Ts) / stepS),
    sales,
    breaches: r.episodes.length,
    outcome,
    oneRepayUsd: r.r_liq_usd,
    excluded: ltv0 <= line,
    minutesToFirstCure: null,
  };
}

/** mechanism = spec on one census row (E = 0); `gridCount` = the census grid length (prices-1m.json count). */
export function makeSpecCensusEngine(gridCount: number): CensusEngine {
  return (input: CensusEngineInput): CensusEngineOutput => specCensusRun(input, gridCount);
}

/** Window classes an E1 spec run can take (the census rows use e1WindowClass; the Morpho rows also run the MQ-5 points). */
export type E1SpecWindowClass = Exclude<WindowClass, 'n/a' | 'delayed_optin_instant'>;

/**
 * The E1 spec engine config for one (window class, M): master return leg, E1_TM, one-block keeper latencies
 * (E1_K_FIRST_S / E1_K_EXP_S), baseline policy, every other field the master deploy value (membrane/params.ts). Every
 * EV-1 `mechanism = spec` row (the census rows here and the Morpho per-event rows, e1morpho.ts) is built on it.
 */
export function e1SpecConfig(windowClass: E1SpecWindowClass, M: number): MembraneConfig {
  return makeConfig({ windowClass, M, returnLeg: 'master', tm: E1_TM, kFirstS: E1_K_FIRST_S, kExpS: E1_K_EXP_S, policy: 'baseline' });
}

/** One E1 spec engine run: E = 0 (no venue), the sale at the oracle value (E1_SALE_DISCOUNT, proxy E1_SALE_PROXY). */
export function runE1SpecEngine(pos: MembranePositionInit, path: PricePath, cfg: MembraneConfig): EpisodeResult {
  return runEpisodes([pos], path, cfg, [], constantSale(E1_SALE_DISCOUNT))[0]!;
}

export function specCensusRun(input: CensusEngineInput, gridCount: number): CensusEngineOutput {
  const line = input.walk.line;
  const windowClass = e1WindowClass(line);
  const path = input.path ?? flatPathToGridEnd(input, gridCount);
  const pos: MembranePositionInit = { ...input.position };
  const cfg = e1SpecConfig(windowClass, line);
  const r = runE1SpecEngine(pos, path, cfg);
  const ltv0 = input.walk.debtUsd / input.walk.collateralUsd;
  const out = specOutcomeToCensus(r, input.t0Ts, input.stepSeconds, ltv0, line);
  const extra: SpecCensusExtra = {
    windowClass, flatPath: input.path === null, outcome: pickOutcome(r), raisedLtvRevertLtvs: r.raisedLtvRevertLtvs,
    badDebtUsd: r.bad_debt_usd, feesUsd: r.keeper_fee_usd + r.stipend_usd + r.protocol_fee_usd,
  };
  return { ...out, extra: extra as unknown as Record<string, unknown> };
}

// ---------------------------------------------------------------------------------------------------------------
// The E1 run
// ---------------------------------------------------------------------------------------------------------------

export interface E1Output {
  runRows: CensusRunRow[];
  summary: CensusRunSummary;
  /** Totals over census-included rows by group. */
  byGroup: Record<E1Group, { rows: number; included: number; censusClosedUsd: number; specClosedUsd: number; specFeesUsd: number;
    raisedLtvRevertRows: number; noDelayRows: number }>;
  positions: PositionRow[];
  replays: ReplayRow[];
  hypotheses: HypothesisRow[];
  gate1: Gate1Report | null;
  /** Gate 1 at tier = raw (gate1Raw.ts gate1RawForBuild): the MANIFEST entry and the full report; null without gate 1. */
  gate1Raw: { manifest: Gate1RawManifest; report: Gate1RawReport } | null;
  usdLoopCells: string[];
  residualRel: number;
  hashSalt: 'env' | 'dev';
}

function e1ClusterIds(rows: readonly EvidenceRow[], salt: string): { clusterOf: Map<string, string>; positions: PositionRow[] } {
  const items: PositionRow[] = [];
  const positions: PositionRow[] = [];
  const clusterOf = new Map<string, string>();
  for (const r of rows) {
    const chainId = E1_CHAIN_IDS[r.chain];
    if (chainId === undefined) throw new Error(`e1: unknown chain ${r.chain}`);
    const wh = walletHash(r.user, salt);
    // venue_id: the Aave reserve the account borrows from (its debt asset on its chain).
    const row: PositionRow = {
      position_key: `EV-1:aave:${chainId}:${wh}`, event_id: 'EV-1', protocol: 'aave', chain_id: chainId,
      venue_id: aaveVenueId(chainId, r.debtSymbol), wallet_hash: wh,
      collateral: r.collSymbol, debt_asset: r.debtSymbol, ltv: e1Ltv(r.debtUsd, r.collateralUsd, r.ltv0), lltv_or_lt: r.liqLine,
      size_usd: r.debtUsd, deployed_usd: null, cluster_id: '', open_ts: null, close_ts: null,
    };
    const g = e1Group(r);
    if (g === 'usd_loop') {
      items.push(row);
      continue;
    }
    row.cluster_id = g === 'cross_asset' ? `EV-1/aave/cross_asset/${r.collSymbol}` : `EV-1/aave/stable_other/${r.collSymbol}`;
    clusterOf.set(row.position_key, row.cluster_id);
    positions.push(row);
  }
  const cl = clusterPositions(items);
  for (const r of cl.rows) { clusterOf.set(r.position_key, r.cluster_id); positions.push(r); }
  for (const e of cl.excluded) {
    const id = `EV-1/aave/${e.row.collateral}/not_looper:${e.reason}`;
    clusterOf.set(e.row.position_key, id);
    positions.push({ ...e.row, cluster_id: id });
  }
  return { clusterOf, positions };
}

/** Run E1: gate 1 census_compat rows, the spec mechanism on every census row, positions, replays and hypotheses. */
export function runE1(buildTs: number, opts: { files?: CensusFiles; env?: Record<string, string | undefined>; withGate1?: boolean } = {}): E1Output {
  const files = opts.files ?? loadCensus();
  const env = opts.env ?? process.env;
  const { salt, source } = resolveSalt(env);
  const residualRel = oct10OracleResidual().medianAbs;
  const runRows = runCensusRows(makeSpecCensusEngine(files.prices.columns.ethOracle.length), { files });
  const summary = summarizeCensusRun(runRows);
  const { clusterOf, positions } = e1ClusterIds(files.evidence.cohort, salt);

  const byGroup = {} as E1Output['byGroup'];
  for (const g of ['usd_loop', 'cross_asset', 'stable_other'] as E1Group[]) {
    byGroup[g] = { rows: 0, included: 0, censusClosedUsd: 0, specClosedUsd: 0, specFeesUsd: 0, raisedLtvRevertRows: 0, noDelayRows: 0 };
  }
  const replays: ReplayRow[] = [];
  const hypotheses: HypothesisRow[] = [];
  const usdLoopCells = new Set<string>();
  for (const rr of runRows) {
    const r = rr.row;
    const g = e1Group(r);
    const ex = rr.engine.extra as unknown as SpecCensusExtra;
    const chainId = E1_CHAIN_IDS[r.chain];
    const wh = walletHash(r.user, salt);
    const key = `EV-1:aave:${chainId}:${wh}`;
    const clusterId = clusterOf.get(key);
    if (clusterId === undefined) throw new Error(`e1: no cluster for ${key}`);
    const b = byGroup[g];
    b.rows++;
    if (!rr.census.excluded) {
      b.included++;
      b.censusClosedUsd += rr.census.closedUsd;
      b.specClosedUsd += rr.engine.closedUsd;
      b.specFeesUsd += ex.feesUsd;
      if (ex.raisedLtvRevertLtvs.length > 0) b.raisedLtvRevertRows++;
      if (ex.windowClass === 'no_delay') b.noDelayRows++;
    }
    const line = rr.input.walk.line;
    const ltv0 = e1Ltv(rr.input.walk.debtUsd, rr.input.walk.collateralUsd, r.ltv0);
    const common = {
      event_id: 'EV-1' as const, cluster_id: clusterId, protocol: 'membrane' as const, collateral: r.collSymbol,
      venue_id: E1_NO_VENUE, curator_vault_id: null, ltv: ltv0, ltv_map: 'same_ltv' as const, infeasible: false,
      venue_proxy: false, size_line: '1x' as const, serve_rank: 'only' as const, size_usd: rr.input.walk.debtUsd, p_over_d: 0,
      m_used: 'n/a' as const, m_value: line, oracle_id: 'incumbent' as const, stress_scenario: 'n/a' as const,
      bond_scenario: 'none' as const, ov_scenario: 'n/a' as const, policy_scenario: 'baseline' as const,
      borrower_policy: 'none' as const, fill_rule: 'back' as const, bond_required_usd: null, bridge_required_usd: null,
      salr_bps: null, calm_gap_bps_yr: null, holding_days_median: null,
    };
    // mechanism = spec
    const specCell = cellKeyHash({
      mechanism: 'spec', return_leg: 'master', stress_scenario: 'n/a', bond_scenario: 'none', event_id: 'EV-1', cluster_id: clusterId,
      protocol: 'membrane', collateral: r.collSymbol, venue_id: E1_NO_VENUE, curator_vault_id: null, ltv_band: ltvBand(line, ltv0),
      ltv_map: 'same_ltv', size_line: '1x', serve_rank: 'only', window_class: ex.windowClass, m_used: 'n/a', oracle_id: 'incumbent',
      rate_scenario: 'MR-CODE', ov_scenario: 'n/a', tm_scenario: E1_TM, policy_scenario: 'baseline', borrower_policy: 'none',
      fill_rule: 'back', bound: 'none',
    });
    if (g === 'usd_loop' && !clusterId.includes('not_looper')) usdLoopCells.add(specCell);
    replays.push({
      ...common, replay_id: replayId(specCell, key, E1_K_FIRST_S, E1_K_EXP_S), cell_key: specCell, mechanism: 'spec',
      return_leg: 'master', window_class: ex.windowClass, rate_scenario: 'MR-CODE', tm_scenario: E1_TM, k_first_s: E1_K_FIRST_S,
      k_exp_s: E1_K_EXP_S, ...ex.outcome, proxy: ex.outcome.t_sale_ts !== null || ex.outcome.exposed_usd > 0 ? E1_SALE_PROXY : 'none',
      proxy_err_usd: residualRel * rr.input.walk.collateralUsd, bound: 'none',
    });
    // mechanism = census_compat (the census itself: no fee, 4% band on every row, a call every minute)
    const cc = rr.census;
    const ccCell = cellKeyHash({
      mechanism: 'census_compat', return_leg: 'n/a', stress_scenario: 'n/a', bond_scenario: 'none', event_id: 'EV-1',
      cluster_id: clusterId, protocol: 'membrane', collateral: r.collSymbol, venue_id: E1_NO_VENUE, curator_vault_id: null,
      ltv_band: ltvBand(line, ltv0), ltv_map: 'same_ltv', size_line: '1x', serve_rank: 'only', window_class: 'delayed_w04',
      m_used: 'n/a', oracle_id: 'incumbent', rate_scenario: 'n/a', ov_scenario: 'n/a', tm_scenario: 'n/a', policy_scenario: 'baseline',
      borrower_policy: 'none', fill_rule: 'back', bound: 'none',
    });
    const ccSaleTs = cc.closedAtIndex === null ? null : r.t0Ts + cc.closedAtIndex * rr.input.stepSeconds;
    replays.push({
      ...common, replay_id: replayId(ccCell, key, null, null), cell_key: ccCell, mechanism: 'census_compat', return_leg: 'n/a',
      window_class: 'delayed_w04', rate_scenario: 'n/a', tm_scenario: 'n/a', k_first_s: null, k_exp_s: null,
      ...noCallOutcome(),
      t_breach_ts: cc.breaches > 0 || cc.sales > 0 ? r.t0Ts : null, t_sale_ts: ccSaleTs,
      breach_to_sale_s: ccSaleTs === null ? null : ccSaleTs - r.t0Ts, n_calls: cc.sales,
      cured: cc.sales > 0 ? false : cc.outcome === 'cured-then-held' ? true : null, exposed_usd: cc.closedUsd,
      r_liq_usd: cc.oneRepayUsd, rc: cc.sales > 0 ? 0 : null, proxy: 'none', proxy_err_usd: null, bound: 'none',
    });
  }

  // Gate 1 hypotheses (spec §7.1): two rows per census row — census_compat (pass | miss by the §8.2 literal rule) and
  // spec (the mechanism correction, verdict n/a) — with the same tier. Wallets hashed (spec §7.1 privacy rule).
  const groupOf = new Map(runRows.map((rr) => [rr.key, e1Group(rr.row)]));
  const hypOpts: Gate1HypothesisOptions = {
    keyOf: (chain, user) => `${chain}:${walletHash(user, salt)}`,
    specExtra: (rr) => {
      const ex = rr.engine.extra as unknown as SpecCensusExtra;
      return { group: groupOf.get(rr.key), window_class: ex.windowClass, flat_path: ex.flatPath,
        spec_costs: { feesUsd: ex.feesUsd, raisedLtvReverts: ex.raisedLtvRevertLtvs.length, badDebtUsd: ex.badDebtUsd } };
    },
    specNotes: (rr) => {
      const g = groupOf.get(rr.key);
      return g === 'cross_asset' ? '; cross-asset row (rung 5), not a looper cell' : g === 'stable_other' ? '; stable non-yielding collateral, not a looper' : '';
    },
  };
  let gate1: Gate1Report | null = null;
  let gate1Raw: E1Output['gate1Raw'] = null;
  if (opts.withGate1 !== false) {
    const g1 = runGate1({ files });
    gate1 = g1.report;
    hypotheses.push(...gate1HypothesisRows(g1, buildTs, runRows, hypOpts));
    // tier = raw: the census input stage on the owner's raw pull (no RPC), the same keys, salt and spec engine.
    const raw = gate1RawForBuild(buildTs, makeSpecCensusEngine(files.prices.columns.ethOracle.length), { ...hypOpts, files });
    hypotheses.push(...raw.hypotheses);
    gate1Raw = { manifest: raw.manifest, report: raw.report };
  } else {
    hypotheses.push(...mechanismCorrectionRows(runRows, buildTs, hypOpts));
  }
  return {
    runRows, summary, byGroup, positions, replays, hypotheses, gate1, gate1Raw, usdLoopCells: [...usdLoopCells], residualRel,
    hashSalt: source,
  };
}

/** The EV-1 Membrane rows of e1morpho.ts rest on the same keeper latency, sale discount and E = 0 as the census rows. */
const E1_MORPHO_MEMBRANE = 'the EV-1 Morpho Membrane replays (e1morpho.ts)';

export function e1ProxyEntries(residualRel: number): ProxyEntry[] {
  return [
    { id: 'e1_minute_grid_residual', side: 'label', value: `median |residual| ${(residualRel * 100).toFixed(4)}% of price (proxy_err_usd = that × collateral)`, appliesTo: 'EV-1 census spec replays', source: 'evidence.json meta.anchor (sources/membraneApp.ts oct10OracleResidual; reproduced at tier = raw, gate1-raw-report.json); spec §7.2' },
    { id: 'e1_keeper_latency', side: 'label', value: `${E1_K_FIRST_S} s first / ${E1_K_EXP_S} s expiry, quantized to the 60 s grid on census rows`, appliesTo: `EV-1 census spec replays and ${E1_MORPHO_MEMBRANE} (on the market oracle's price() at every block, so exact to the block: breach_to_sale_s = k_first)`, source: 'e1.ts' },
    { id: 'e1_sale_discount', side: E1_SALE_PROXY, value: `${E1_SALE_DISCOUNT}: the sale clears at the oracle value, no slippage (census parity)`, appliesTo: `EV-1 census spec replays and ${E1_MORPHO_MEMBRANE} that sell (proxy bound_best)`, source: 'e1.ts; curePath.ts:369-374' },
    { id: 'e1_m_used', side: 'label', value: 'M = the census line inverted from Aave\'s health factor per account (LT = hf·D/C, spec §8.2): m_used = n/a (neither temp_ltv nor cap), m_value per member, so an E1 cell mixes members with different M', appliesTo: 'every EV-1 census row', source: 'e1.ts; spec §7.1 column notes (E1 spec rows carry m_used = n/a)' },
    { id: 'e1_recall', side: 'label', value: 'E = 0 (no deployedTo venue)', appliesTo: `every EV-1 census replay and ${E1_MORPHO_MEMBRANE}`, source: 'spec §8.2' },
    { id: 'e1_census_commit', side: 'label', value: CENSUS_COMMIT, appliesTo: 'every EV-1 census row', source: 'calibration/censusData.ts' },
    { id: 'e1_replay_input_tier', side: 'label', value: `${E1_REPLAY_INPUT_TIER}: the EV-1 census replays and positions are built on the evidence.json rebuild (rounded inputs); gate 1 is written at tier = committed and tier = raw (the owner's raw pull, inputs/oct10), and the tier = raw spec rows in hypotheses carry the mechanism correction on the raw inputs`, appliesTo: 'every EV-1 census replay and position', source: 'e1.ts E1_REPLAY_INPUT_TIER; calibration/gate1Raw.ts' },
  ];
}

