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
// The inputs (E1_REPLAY_INPUT_TIER = 'raw', release 0.2.2): every census row is rebuilt from the owner's raw pull
// (inputs/oct10/aave_liquidations_enriched.csv + chainlink_rounds.csv, sha256-checked by sources/oct10.ts) through the
// census input-stage port (calibration/rawCensus.ts), unrounded, in evidence.json's cohort order. Those files are the
// census's own inputs (membrane-app's build-evidence.ts re-run on them reproduces evidence.json byte for byte, gate 1
// tier = raw), so each census_compat row is the census's unrounded row and rounds to the published cents
// (e1CensusParity). The committed rebuild (evidence.json's rounded fields) is kept only for the tier = committed gate 1
// hypotheses rows.
//
// Gate 1 (spec §8.2, §7.1) is written at both tiers: tier = committed (calibration/gate1.ts on evidence.json's own
// rounded fields) and tier = raw (calibration/gate1Raw.ts on the owner's raw pull). Each tier writes two hypotheses rows
// per census row (census_compat, spec). Without gate 1 (--no-gate1) only the tier = raw spec rows are written: the
// mechanism correction on the replay inputs.

import type { MembraneConfig, MembranePositionInit, PricePath } from '../common/contracts.ts';
import type { HypothesisRow, PositionRow, ReplayRow, WindowClass } from '../schema.ts';
import { immediateThreshold, makeConfig, MAX_LTV_HARD_CAP, ONE_BLOCK_S } from '../membrane/params.ts';
import { runEpisodes } from '../membrane/episode.ts';
import type { EpisodeResult, ReplayOutcomeFields } from '../membrane/episode.ts';
import { constantSale } from '../membrane/mocks.ts';
import { CENSUS_STABLES } from '../calibration/censusCompat.ts';
import type { CensusEngine, CensusEngineInput, CensusEngineOutput } from '../calibration/censusCompat.ts';
import { loadCensus, censusKey, CENSUS_COMMIT } from '../calibration/censusData.ts';
import type { CensusFiles, EvidenceRow } from '../calibration/censusData.ts';
import { COMMITTED_USD_TOL, runCensusRows, summarizeCensusRun, runGate1, gate1HypothesisRows, mechanismCorrectionRows } from '../calibration/gate1.ts';
import { GATE1_RAW_TIER, gate1RawForBuild, rawCensusRunRow, runGate1Raw } from '../calibration/gate1Raw.ts';
import type { Gate1RawManifest, Gate1RawReport } from '../calibration/gate1Raw.ts';
import type { Gate1HypothesisOptions } from '../calibration/gate1.ts';
import type { CensusRunRow, CensusRunSummary, Gate1Report } from '../calibration/gate1.ts';
import { fixed, runRawCensus } from '../calibration/rawCensus.ts';
import type { RawCensusRow } from '../calibration/rawCensus.ts';
import { loadOct10Aave, loadOct10Rounds } from '../sources/oct10.ts';
import type { Oct10LoadOptions } from '../sources/oct10.ts';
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
 * The census inputs the EV-1 `replays` and `positions` rows are built on: the owner's raw pull (inputs/oct10), through
 * the census input-stage port (calibration/rawCensus.ts runRawCensus), unrounded. Owner instruction (2026-10-05):
 * "switch the oct 10 replays to the raw files". Why it matters: the committed rebuild reads evidence.json's rounded
 * fields, and healthFactor at 6 dp turns two Arbitrum accounts (raw HF 0.9999999998 and 0.9999999944) into HF =
 * 1.000000, so their line LT = HF·D/C equals their LTV and the census rule ltv0 <= LT (build-evidence.ts:615-617)
 * excludes them; evidence.json includes them. On the raw inputs census_compat includes exactly evidence.json's 1,751
 * rows. Release 0.2.1 built the replays on 'committed'.
 */
export const E1_REPLAY_INPUT_TIER = 'raw' as const;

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

/** The spec engine's episode on one census row (every keeper call kept): the run behind specCensusRun. */
export function specCensusEpisode(input: CensusEngineInput, gridCount: number):
  { result: EpisodeResult; windowClass: 'no_delay' | 'delayed_w04'; cfg: MembraneConfig } {
  const line = input.walk.line;
  const windowClass = e1WindowClass(line);
  const path = input.path ?? flatPathToGridEnd(input, gridCount);
  const pos: MembranePositionInit = { ...input.position };
  const cfg = e1SpecConfig(windowClass, line);
  return { result: runE1SpecEngine(pos, path, cfg), windowClass, cfg };
}

/**
 * The negative control of the mechanism buckets: the same spec run with the fee legs switched off (liqFee 0, stipend 0,
 * keeper ramp cap 0), everything else equal. Returns the collateral sold (realized USD), the committed sales and the
 * LiquidationRaisedLtv reverts. When a bucket's difference from the census disappears here, the fee legs cause it.
 */
export function feeFreeSpecRun(input: CensusEngineInput, gridCount: number): { closedUsd: number; sales: number; raisedLtvReverts: number; result: EpisodeResult } {
  const { cfg } = specCensusEpisode(input, gridCount);
  const path = input.path ?? flatPathToGridEnd(input, gridCount);
  const result = runE1SpecEngine({ ...input.position }, path, { ...cfg, liqFee: 0, stipendUsd: 0, rampCap: 0 });
  let closedUsd = 0, sales = 0;
  for (const c of result.calls) {
    const o = c.outcome;
    if (o.reverted || !(o.kind === 'sell' || o.kind === 'full_close')) continue;
    sales++;
    closedUsd += o.sale ? o.sale.realizedUsd : 0;
  }
  return { closedUsd, sales, raisedLtvReverts: result.raisedLtvRevertLtvs.length, result };
}

/** Fee-free closed amount within this relative distance of the census's counts as "the difference goes away". */
export const E1_FEE_FREE_MATCH_REL = 1e-6;

export function specCensusRun(input: CensusEngineInput, gridCount: number): CensusEngineOutput {
  const line = input.walk.line;
  const { result: r, windowClass } = specCensusEpisode(input, gridCount);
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
  /** The replay runs: one per census row, on the E1_REPLAY_INPUT_TIER inputs (raw), in evidence.json's cohort order. */
  runRows: CensusRunRow[];
  /**
   * Totals over the rows census_compat includes on the replay inputs. publishedIncludedRows and excludedFlagFlips are
   * against evidence.json's own `excluded` flag (e1CensusParity), not the raw row's (which is census_compat's).
   */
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
  /** The census_compat replay rows against evidence.json, row by row (e1CensusParity). */
  parity: E1CensusParity;
  /** Why the spec mechanism closes a different amount than the census, by mechanism (e1CorrectionBuckets). */
  correction: E1Correction;
  /** Release 0.2.1's committed-input replays against these (e1TierChange); null without gate 1 (no committed run). */
  tierChange: E1TierChange | null;
  usdLoopCells: string[];
  residualRel: number;
  hashSalt: 'env' | 'dev';
}

// ---------------------------------------------------------------------------------------------------------------
// The replay inputs (tier = raw) and what they show
// ---------------------------------------------------------------------------------------------------------------

/**
 * The raw-pull census rows in evidence.json's cohort order. Throws when a published row has no raw row or the raw pull
 * yields a row evidence.json does not hold: the replays are the census's own 2,350 accounts, no more, no fewer.
 */
export function e1RawRowsInCohortOrder(files: CensusFiles, rows: readonly RawCensusRow[]): RawCensusRow[] {
  const by = new Map(rows.map((r) => [censusKey(r), r]));
  if (by.size !== rows.length) throw new Error(`e1: the raw inputs hold ${rows.length - by.size} duplicate census keys`);
  const out = files.evidence.cohort.map((p, i) => {
    const r = by.get(censusKey(p));
    if (!r) throw new Error(`e1: evidence.json cohort row ${i} has no row on the raw inputs`);
    return r;
  });
  if (out.length !== rows.length) throw new Error(`e1: the raw inputs hold ${rows.length - out.length} rows evidence.json does not`);
  return out;
}

/** The replay runs on the raw inputs: census_compat and `engineFn` on each row's unrounded input (rawCensusRunRow). */
export function e1RawRunRows(engineFn: CensusEngine, files: CensusFiles, rows: readonly RawCensusRow[]): CensusRunRow[] {
  return e1RawRowsInCohortOrder(files, rows).map((r) => rawCensusRunRow({ key: censusKey(r), ours: r }, files.prices, engineFn));
}

/** The census_compat fields compared with evidence.json (gate1.ts GATE1_FIELDS; USD at the census's own 2 dp). */
export const E1_PARITY_FIELDS = ['sales', 'closedAtIndex', 'outcome', 'breaches', 'excluded', 'membraneClosedUsd', 'membraneOneRepayUsd'] as const;
export type E1ParityField = (typeof E1_PARITY_FIELDS)[number];

export interface E1CensusParity {
  rows: number;
  /** Rows census_compat includes on the replay inputs, and rows evidence.json includes. */
  includedRows: number;
  publishedIncludedRows: number;
  excludedFlagFlips: number;
  /** Rows whose census_compat run equals the evidence.json row on every E1_PARITY_FIELDS field (USD: toFixed(2) equal). */
  rowsEqual: number;
  includedRowsEqual: number;
  mismatches: Record<E1ParityField, number>;
  /** Σ over included rows: the census's own cents per row, evidence.json meta.cureModel.headline.membraneClosedUsd, the unrounded rows. */
  centsSumUsd: number;
  publishedHeadlineUsd: number;
  unroundedSumUsd: number;
  /** Largest |unrounded − published cents| over the closed and one-repay USD of every row (< 0.005 on a cent match). */
  maxCentDistanceUsd: number;
}

/**
 * The census_compat replay rows against evidence.json, row by row: every compared field equal (USD after the census's own
 * `+x.toFixed(2)`, build-evidence.ts:731-768), the included set equal, and the headline sum rebuilt from the rows.
 */
export function e1CensusParity(runRows: readonly CensusRunRow[], files: CensusFiles): E1CensusParity {
  const pubBy = new Map(files.evidence.cohort.map((p) => [censusKey(p), p]));
  const mismatches = Object.fromEntries(E1_PARITY_FIELDS.map((f) => [f, 0])) as Record<E1ParityField, number>;
  let rowsEqual = 0, includedRowsEqual = 0, flips = 0, cents = 0, unrounded = 0, maxDist = 0, included = 0;
  for (const rr of runRows) {
    const p = pubBy.get(rr.key);
    if (!p) throw new Error('e1CensusParity: a replay row has no evidence.json row');
    const c = rr.census;
    const ours: Record<E1ParityField, unknown> = {
      sales: c.sales, closedAtIndex: c.closedAtIndex, outcome: c.outcome, breaches: c.breaches, excluded: c.excluded,
      membraneClosedUsd: fixed(c.closedUsd, 2), membraneOneRepayUsd: fixed(c.oneRepayUsd, 2),
    };
    let eq = true;
    for (const f of E1_PARITY_FIELDS) if (ours[f] !== p[f]) { mismatches[f]++; eq = false; }
    if (eq) rowsEqual++;
    if (c.excluded !== p.excluded) flips++;
    maxDist = Math.max(maxDist, Math.abs(c.closedUsd - p.membraneClosedUsd), Math.abs(c.oneRepayUsd - p.membraneOneRepayUsd));
    if (!c.excluded) {
      included++;
      if (eq) includedRowsEqual++;
      cents += fixed(c.closedUsd, 2);
      unrounded += c.closedUsd;
    }
  }
  const head = (files.evidence.meta as { cureModel?: { headline?: { membraneClosedUsd?: number } } }).cureModel?.headline?.membraneClosedUsd;
  if (typeof head !== 'number') throw new Error('e1CensusParity: evidence.json meta.cureModel.headline.membraneClosedUsd missing');
  return {
    rows: runRows.length, includedRows: included, publishedIncludedRows: files.evidence.cohort.filter((p) => !p.excluded).length,
    excludedFlagFlips: flips, rowsEqual, includedRowsEqual, mismatches, centsSumUsd: fixed(cents, 2), publishedHeadlineUsd: head,
    unroundedSumUsd: fixed(unrounded, 6), maxCentDistanceUsd: maxDist,
  };
}

/**
 * Mechanism buckets of the mechanism correction (spec §8.2), over the included rows, each row in the FIRST bucket whose
 * test it meets. Each bucket names the contract rule that makes the spec close a different amount from the census:
 *   monotone_lock          every spec sale reverts LiquidationRaisedLtv (Cdp.sol:2494-2499): the call's haircut per repaid
 *                          dollar (keeper ramp + liqFee + stipend) exceeds 1/L − 1, so it would raise D/C; the census has
 *                          no such check and sells;
 *   timer_open_at_grid_end the spec arms the delayed-class timer and never sells inside the census grid; the census sells
 *                          (at t0 on a row with no series, or at the grid end);
 *   fee_first_bad_debt     the fee legs are taken from collateral (LiquidationEngine._step9_feeTransfer, :1782) and the
 *                          sell wall sells at most what is left (:2275), so the sale exhausts the collateral and the
 *                          rest of the debt is bad debt (full close, Cdp.sol:2428-2436); the census sells with no fee;
 *   extra_sales            the spec sells more times than the census: the repay is sized to land at B as if only the
 *                          repaid collateral left (LiquidationEngine.sol:2700-2710), the fee legs take more, so the
 *                          position lands above B and, on these rows, above M, and the keeper sells again;
 *   equal                  |Δ| ≤ $0.005 (both mechanisms close the same amount, or neither sells);
 *   other                  the rest (not attributed row by row in this release).
 */
export type E1CorrectionBucketId = 'monotone_lock' | 'timer_open_at_grid_end' | 'fee_first_bad_debt' | 'extra_sales' | 'equal' | 'other';
export const E1_CORRECTION_BUCKETS: readonly E1CorrectionBucketId[] =
  ['monotone_lock', 'timer_open_at_grid_end', 'fee_first_bad_debt', 'extra_sales', 'equal', 'other'];

export function e1CorrectionBucket(rr: CensusRunRow): E1CorrectionBucketId {
  const ex = rr.engine.extra as unknown as SpecCensusExtra;
  if (rr.engine.outcome === 'held-raised-ltv-lock') return 'monotone_lock';
  if (rr.engine.sales === 0 && rr.census.sales > 0) return 'timer_open_at_grid_end';
  if (ex.badDebtUsd > COMMITTED_USD_TOL) return 'fee_first_bad_debt';
  if (rr.engine.sales > rr.census.sales) return 'extra_sales';
  if (Math.abs(rr.engine.closedUsd - rr.census.closedUsd) <= COMMITTED_USD_TOL) return 'equal';
  return 'other';
}

export interface E1BucketTotals {
  bucket: E1CorrectionBucketId; rows: number; censusClosedUsd: number; specClosedUsd: number; deltaUsd: number;
  specFeesUsd: number; specBadDebtUsd: number;
}

/** One worked row of a bucket (salted wallet key, never a clear address). */
export interface E1WorkedRow {
  key: string; chain: string; collSymbol: string; debtSymbol: string; debtUsd: number; ltv0: number; line: number;
  windowClass: 'no_delay' | 'delayed_w04'; flatPath: boolean; censusClosedUsd: number; censusSales: number; censusClosedAtIndex: number | null;
  specClosedUsd: number; specSales: number; specFeesUsd: number; specBadDebtUsd: number;
}

export interface E1Correction {
  includedRows: number;
  censusClosedUsd: number;
  specClosedUsd: number;
  deltaUsd: number;
  /** Keeper ramp + stipend + protocol fee the spec rows pay from collateral, and the bad debt they write. */
  specFeesUsd: number;
  specBadDebtUsd: number;
  buckets: E1BucketTotals[];
  lock: {
    rows: number; flatPathRows: number; ltv0Min: number; ltv0Max: number; lineMin: number; lineMax: number;
    /** Rows whose first revert's haircut bound 1/L − 1 is below ramp + liqFee at that L (the check fails by construction). */
    haircutAboveBoundRows: number;
    /** Negative control (feeFreeSpecRun): rows that sell with the fee legs off, and of them, rows that sell the census amount. */
    feeFreeSellRows: number;
    feeFreeCensusAmountRows: number;
    /** Rows the census sells at t0 (outcome sold-at-t0), and rows in the no-delay class (ramp reference M, not M·1.04). */
    censusSoldAtT0Rows: number;
    noDelayRows: number;
    /** Σ collateral the fee-free runs sell on these rows (the census sells the bucket's censusClosedUsd). */
    feeFreeClosedUsd: number;
    largest: E1WorkedRow & { revertLtv: number; rampRate: number; haircutBound: number };
  } | null;
  timer: { rows: number; armedRows: number; gridMinutesBelowWindowRows: number; windowMinutes: number } | null;
  feeFirst: {
    rows: number; debtBelowFloorRows: number; underwaterRows: number;
    /** Negative control: rows whose fee-free run sells the census amount (E1_FEE_FREE_MATCH_REL), and its bad debt. */
    feeFreeCensusAmountRows: number; feeFreeBadDebtUsd: number; feeFreeClosedUsd: number;
    largest: E1WorkedRow;
  } | null;
  extraSales: {
    rows: number;
    /** Rows whose first committed spec sale lands above M (the next keeper call sells again). */
    firstLandingAboveLineRows: number;
    /** Negative control: rows whose fee-free run sells no more times than the census, and of them, the census amount. */
    feeFreeSameSalesRows: number;
    feeFreeCensusAmountRows: number;
    feeFreeClosedUsd: number;
    /**
     * The largest row's first committed sale at call time: pre-call debt and collateral (USD at the oracle), the repay R,
     * the fee legs, B and M, the landing D/C, and the landing without the fee collateral, (D − R)/(C − R), which the
     * repay formula aims at B.
     */
    largest: E1WorkedRow & { firstSale: { ltvPre: number; debtPreUsd: number; collateralPreUsd: number; repaidUsd: number; feesUsd: number;
      B: number; M: number; landingLtv: number; landingNoFeeLtv: number } };
  } | null;
}

function workedRow(rr: CensusRunRow, keyOf: (chain: string, user: string) => string): E1WorkedRow {
  const ex = rr.engine.extra as unknown as SpecCensusExtra;
  const w = rr.input.walk;
  return {
    key: keyOf(rr.row.chain, rr.row.user), chain: rr.row.chain, collSymbol: rr.row.collSymbol, debtSymbol: rr.row.debtSymbol,
    debtUsd: w.debtUsd, ltv0: w.debtUsd / w.collateralUsd, line: w.line, windowClass: ex.windowClass, flatPath: ex.flatPath,
    censusClosedUsd: rr.census.closedUsd, censusSales: rr.census.sales, censusClosedAtIndex: rr.census.closedAtIndex,
    specClosedUsd: rr.engine.closedUsd, specSales: rr.engine.sales, specFeesUsd: ex.feesUsd, specBadDebtUsd: ex.badDebtUsd,
  };
}

/**
 * The mechanism correction split by mechanism (E1_CORRECTION_BUCKETS) over the rows census_compat includes, with the
 * evidence each bucket's mechanism leaves in the rows (counts that would be zero if the mechanism did not act) and one
 * worked row per bucket. `gridCount` = the census grid length; `keyOf` hashes wallets (spec §7.1).
 */
export function e1CorrectionBuckets(runRows: readonly CensusRunRow[], gridCount: number,
  keyOf: (chain: string, user: string) => string): E1Correction {
  const inc = runRows.filter((r) => !r.census.excluded);
  const by = new Map<E1CorrectionBucketId, CensusRunRow[]>(E1_CORRECTION_BUCKETS.map((b) => [b, []]));
  for (const rr of inc) by.get(e1CorrectionBucket(rr))!.push(rr);
  const exOf = (rr: CensusRunRow): SpecCensusExtra => rr.engine.extra as unknown as SpecCensusExtra;
  const S = (xs: readonly number[]): number => xs.reduce((a, b) => a + b, 0);
  const buckets: E1BucketTotals[] = E1_CORRECTION_BUCKETS.map((b) => {
    const rs = by.get(b)!;
    const c = S(rs.map((r) => r.census.closedUsd)), e = S(rs.map((r) => r.engine.closedUsd));
    return { bucket: b, rows: rs.length, censusClosedUsd: fixed(c, 2), specClosedUsd: fixed(e, 2), deltaUsd: fixed(e - c, 2),
      specFeesUsd: fixed(S(rs.map((r) => exOf(r).feesUsd)), 2), specBadDebtUsd: fixed(S(rs.map((r) => exOf(r).badDebtUsd)), 2) };
  });
  const largestBy = (rs: CensusRunRow[], f: (r: CensusRunRow) => number): CensusRunRow | null =>
    rs.reduce<CensusRunRow | null>((m, r) => (m === null || f(r) > f(m) ? r : m), null);
  const ltv0 = (r: CensusRunRow): number => r.input.walk.debtUsd / r.input.walk.collateralUsd;

  // monotone_lock: the first revert's pre-call LTV against the haircut bound 1/L − 1 (spec §3 'Monotone check', OQ-12).
  const lockRows = by.get('monotone_lock')!;
  let lock: E1Correction['lock'] = null;
  const big = largestBy(lockRows, (r) => r.census.closedUsd);
  if (big) {
    const rampOf = (r: CensusRunRow, L: number): number => {
      const { cfg } = specCensusEpisode(r.input, gridCount);
      const ref = immediateThreshold(cfg); // the ramp reference: T = M·(1 + w), M in instant mode (engine.ts liquidateCall)
      return L > ref ? Math.min((L - ref) / L, cfg.rampCap) : 0;
    };
    const liqFee = e1SpecConfig('delayed_w04', 0.8).liqFee;
    let above = 0;
    for (const r of lockRows) {
      const L = exOf(r).raisedLtvRevertLtvs[0]!;
      if (rampOf(r, L) + liqFee > 1 / L - 1) above++;
    }
    const L = exOf(big).raisedLtvRevertLtvs[0]!;
    let ffSell = 0, ffCensus = 0, ffClosed = 0;
    for (const r of lockRows) {
      const ff = feeFreeSpecRun(r.input, gridCount);
      ffClosed += ff.closedUsd;
      if (ff.sales > 0) ffSell++;
      if (Math.abs(ff.closedUsd - r.census.closedUsd) <= E1_FEE_FREE_MATCH_REL * r.census.closedUsd) ffCensus++;
    }
    lock = {
      feeFreeSellRows: ffSell, feeFreeCensusAmountRows: ffCensus, feeFreeClosedUsd: fixed(ffClosed, 2),
      censusSoldAtT0Rows: lockRows.filter((r) => r.census.outcome === 'sold-at-t0').length,
      noDelayRows: lockRows.filter((r) => exOf(r).windowClass === 'no_delay').length,
      rows: lockRows.length, flatPathRows: lockRows.filter((r) => exOf(r).flatPath).length,
      ltv0Min: Math.min(...lockRows.map(ltv0)), ltv0Max: Math.max(...lockRows.map(ltv0)),
      lineMin: Math.min(...lockRows.map((r) => r.input.walk.line)), lineMax: Math.max(...lockRows.map((r) => r.input.walk.line)),
      haircutAboveBoundRows: above,
      largest: { ...workedRow(big, keyOf), revertLtv: L, rampRate: rampOf(big, L), haircutBound: 1 / L - 1 },
    };
  }

  // timer_open_at_grid_end: armed, and the grid ends before the window (delayS) plus the keeper's two grid steps.
  const timerRows = by.get('timer_open_at_grid_end')!;
  const cfgD = e1SpecConfig('delayed_w04', 0.8);
  const windowMinutes = cfgD.delayS / 60;
  const timer: E1Correction['timer'] = timerRows.length === 0 ? null : {
    rows: timerRows.length, armedRows: timerRows.filter((r) => exOf(r).outcome.t_arm_ts !== null).length,
    gridMinutesBelowWindowRows: timerRows.filter((r) => gridCount - 1 - r.input.i0 < windowMinutes + 2).length, windowMinutes,
  };

  // fee_first_bad_debt
  const feeRows = by.get('fee_first_bad_debt')!;
  const bigFee = largestBy(feeRows, (r) => exOf(r).badDebtUsd);
  let ffFeeCensus = 0, ffFeeBad = 0, ffFeeClosed = 0;
  for (const r of feeRows) {
    const ff = feeFreeSpecRun(r.input, gridCount);
    ffFeeClosed += ff.closedUsd;
    if (Math.abs(ff.closedUsd - r.census.closedUsd) <= E1_FEE_FREE_MATCH_REL * r.census.closedUsd) ffFeeCensus++;
    ffFeeBad += ff.result.bad_debt_usd;
  }
  const feeFirst: E1Correction['feeFirst'] = bigFee === null ? null : {
    rows: feeRows.length, debtBelowFloorRows: feeRows.filter((r) => r.input.walk.debtUsd < cfgD.liqDebtMinimum).length,
    underwaterRows: feeRows.filter((r) => ltv0(r) >= 1).length, feeFreeCensusAmountRows: ffFeeCensus, feeFreeBadDebtUsd: fixed(ffFeeBad, 2),
    feeFreeClosedUsd: fixed(ffFeeClosed, 2), largest: workedRow(bigFee, keyOf),
  };

  // extra_sales: the first committed spec sale's landing LTV against M.
  const xsRows = by.get('extra_sales')!;
  let extraSales: E1Correction['extraSales'] = null;
  const bigXs = largestBy(xsRows, (r) => r.engine.closedUsd - r.census.closedUsd);
  if (bigXs) {
    const firstSaleOf = (r: CensusRunRow) => specCensusEpisode(r.input, gridCount).result.calls
      .map((c) => c.outcome).find((o) => !o.reverted && (o.kind === 'sell' || o.kind === 'full_close')) ?? null;
    let aboveM = 0, ffSame = 0, ffAmt = 0, ffXsClosed = 0;
    for (const r of xsRows) {
      const o = firstSaleOf(r);
      if (o && o.landingLtv !== null && o.landingLtv > r.input.walk.line) aboveM++;
      const ff = feeFreeSpecRun(r.input, gridCount);
      ffXsClosed += ff.closedUsd;
      if (ff.sales <= r.census.sales) ffSame++;
      if (Math.abs(ff.closedUsd - r.census.closedUsd) <= E1_FEE_FREE_MATCH_REL * r.census.closedUsd) ffAmt++;
    }
    const o = firstSaleOf(bigXs)!;
    const f = o.fees;
    const R = o.sale?.realizedUsd ?? 0;
    extraSales = {
      rows: xsRows.length, firstLandingAboveLineRows: aboveM, feeFreeSameSalesRows: ffSame, feeFreeCensusAmountRows: ffAmt,
      feeFreeClosedUsd: fixed(ffXsClosed, 2),
      largest: { ...workedRow(bigXs, keyOf), firstSale: {
        ltvPre: o.ltvPre, debtPreUsd: o.debtPre, collateralPreUsd: o.collateralUsdPre, repaidUsd: R,
        feesUsd: f ? f.keeperRampUsd + f.stipendUsd + f.protocolUsd : 0, B: o.B, M: o.M,
        landingLtv: o.landingLtv ?? NaN, landingNoFeeLtv: (o.debtPre - R) / (o.collateralUsdPre - R) } },
    };
  }
  const c = S(inc.map((r) => r.census.closedUsd)), e = S(inc.map((r) => r.engine.closedUsd));
  return {
    includedRows: inc.length, censusClosedUsd: fixed(c, 2), specClosedUsd: fixed(e, 2), deltaUsd: fixed(e - c, 2),
    specFeesUsd: fixed(S(inc.map((r) => exOf(r).feesUsd)), 2), specBadDebtUsd: fixed(S(inc.map((r) => exOf(r).badDebtUsd)), 2),
    buckets, lock, timer, feeFirst, extraSales,
  };
}

/** One census row whose excluded flag differs between the committed rebuild and the raw inputs (salted key). */
export interface E1TierFlip {
  key: string; chain: string; collSymbol: string; debtSymbol: string; debtUsd: number;
  hfPublished: number; hfRaw: number; ltv0Committed: number; lineCommitted: number; ltv0Raw: number; lineRaw: number;
  /** The raw row's rebase factors (p_liq / p_state per leg; 1 when the leg did not move or is a stable). */
  rebaseColl: number; rebaseDebt: number;
  includedRaw: boolean; includedCommitted: boolean; censusClosedUsd: number; specClosedUsd: number;
}

/** Release 0.2.1's replays (committed rebuild) against 0.2.2's (raw inputs): what moved and why. */
export interface E1TierChange {
  committed: CensusRunSummary;
  raw: CensusRunSummary;
  flips: E1TierFlip[];
  /** The rows both tiers include: how far the unrounded inputs move each total (input rounding only). */
  common: { rows: number; censusDeltaUsd: number; specDeltaUsd: number; rowsCensusMoved: number; rowsSpecMoved: number; maxAbsSpecDeltaUsd: number };
  /** Rows whose closed amount changes (|spec − census| > $0.005) only at one tier. */
  closedChangedOnlyRaw: number;
  closedChangedOnlyCommitted: number;
  /**
   * Replay rows (all 2,350, excluded included: every census row is replayed) whose spec run sells at one tier only. A
   * selling spec row carries proxy bound_best (E1_SALE_PROXY), so these move MANIFEST proxy_counts between releases.
   */
  specSellsOnlyRaw: number;
  specSellsOnlyCommitted: number;
}

export function e1TierChange(committed: readonly CensusRunRow[], raw: readonly CensusRunRow[], files: CensusFiles,
  keyOf: (chain: string, user: string) => string): E1TierChange {
  const pubBy = new Map(files.evidence.cohort.map((p) => [censusKey(p), p]));
  const comBy = new Map(committed.map((r) => [r.key, r]));
  const flips: E1TierFlip[] = [];
  let n = 0, dc = 0, ds = 0, mc = 0, ms = 0, maxS = 0, onlyRaw = 0, onlyCom = 0, sellRaw = 0, sellCom = 0;
  const sells = (r: CensusRunRow): boolean => {
    const x = (r.engine.extra as unknown as SpecCensusExtra).outcome;
    return x.t_sale_ts !== null || x.exposed_usd > 0;
  };
  const changed = (r: CensusRunRow): boolean => !r.census.excluded && Math.abs(r.engine.closedUsd - r.census.closedUsd) > COMMITTED_USD_TOL;
  for (const r of raw) {
    const c = comBy.get(r.key);
    const p = pubBy.get(r.key);
    if (!c || !p) throw new Error('e1TierChange: a raw row has no committed run or evidence.json row');
    if (changed(r) && !changed(c)) onlyRaw++;
    if (changed(c) && !changed(r)) onlyCom++;
    if (sells(r) && !sells(c)) sellRaw++;
    if (sells(c) && !sells(r)) sellCom++;
    if (c.census.excluded !== r.census.excluded) {
      flips.push({
        key: keyOf(r.row.chain, r.row.user), chain: r.row.chain, collSymbol: r.row.collSymbol, debtSymbol: r.row.debtSymbol,
        debtUsd: r.input.walk.debtUsd, hfPublished: p.healthFactor, hfRaw: r.row.healthFactor,
        ltv0Committed: c.input.walk.debtUsd / c.input.walk.collateralUsd, lineCommitted: c.input.walk.line,
        ltv0Raw: r.input.walk.debtUsd / r.input.walk.collateralUsd, lineRaw: r.input.walk.line,
        rebaseColl: r.row.rebaseColl, rebaseDebt: r.row.rebaseDebt, includedRaw: !r.census.excluded, includedCommitted: !c.census.excluded,
        censusClosedUsd: r.census.closedUsd, specClosedUsd: r.engine.closedUsd,
      });
      continue;
    }
    if (r.census.excluded) continue;
    n++;
    const a = r.census.closedUsd - c.census.closedUsd, b = r.engine.closedUsd - c.engine.closedUsd;
    dc += a; ds += b;
    if (Math.abs(a) > COMMITTED_USD_TOL) mc++;
    if (Math.abs(b) > COMMITTED_USD_TOL) ms++;
    maxS = Math.max(maxS, Math.abs(b));
  }
  const summarize = (rows: readonly CensusRunRow[]): CensusRunSummary => e1Summary(rows, files);
  return {
    committed: summarizeCensusRun([...committed]), raw: summarize(raw), flips,
    common: { rows: n, censusDeltaUsd: fixed(dc, 2), specDeltaUsd: fixed(ds, 2), rowsCensusMoved: mc, rowsSpecMoved: ms, maxAbsSpecDeltaUsd: fixed(maxS, 2) },
    closedChangedOnlyRaw: onlyRaw, closedChangedOnlyCommitted: onlyCom, specSellsOnlyRaw: sellRaw, specSellsOnlyCommitted: sellCom,
  };
}

/** summarizeCensusRun with publishedIncludedRows / excludedFlagFlips against evidence.json's own flag. */
export function e1Summary(rows: readonly CensusRunRow[], files: CensusFiles): CensusRunSummary {
  const pubBy = new Map(files.evidence.cohort.map((p) => [censusKey(p), p]));
  const s = summarizeCensusRun([...rows]);
  return {
    ...s,
    publishedIncludedRows: files.evidence.cohort.filter((p) => !p.excluded).length,
    excludedFlagFlips: rows.filter((r) => pubBy.get(r.key)?.excluded !== r.census.excluded).length,
  };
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
export function runE1(buildTs: number, opts: { files?: CensusFiles; env?: Record<string, string | undefined>; withGate1?: boolean;
  oct10?: Oct10LoadOptions } = {}): E1Output {
  const files = opts.files ?? loadCensus();
  const env = opts.env ?? process.env;
  const withGate1 = opts.withGate1 !== false;
  const { salt, source } = resolveSalt(env);
  const keyOf = (chain: string, user: string): string => `${chain}:${walletHash(user, salt)}`;
  const residualRel = oct10OracleResidual().medianAbs;
  const gridCount = files.prices.columns.ethOracle.length;
  const specEngine = makeSpecCensusEngine(gridCount);
  // The replay inputs (E1_REPLAY_INPUT_TIER = 'raw'): the census input-stage port on the owner's raw pull. With gate 1
  // the tier = raw run already holds that pass (its rows are the ones gate 1 checks); without it, the port alone runs.
  const rawGate1 = withGate1 ? runGate1Raw({ files, oct10: opts.oct10, env }) : null;
  const rawRows = rawGate1 ? rawGate1.pass.headline
    : runRawCensus(loadOct10Aave(opts.oct10), loadOct10Rounds(opts.oct10), files.prices).headline;
  const runRows = e1RawRunRows(specEngine, files, rawRows);
  const summary = e1Summary(runRows, files);
  const parity = e1CensusParity(runRows, files);
  const correction = e1CorrectionBuckets(runRows, gridCount, keyOf);
  const { clusterOf, positions } = e1ClusterIds(runRows.map((r) => r.row), salt);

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

  // Gate 1 hypotheses (spec §7.1): two rows per census row — census_compat (pass | miss by the tier's rule) and spec (the
  // mechanism correction, verdict n/a) — with the same tier. Wallets hashed (spec §7.1 privacy rule).
  const groupOf = new Map(runRows.map((rr) => [rr.key, e1Group(rr.row)]));
  const hypOpts: Gate1HypothesisOptions = {
    keyOf,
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
  let tierChange: E1TierChange | null = null;
  if (rawGate1) {
    // tier = committed: the gate 1 rows on evidence.json's own rounded fields, with their spec runs on the same rebuilt
    // inputs. These committed runs feed only these hypotheses rows and the 0.2.1 → 0.2.2 comparison (e1TierChange).
    const g1 = runGate1({ files });
    gate1 = g1.report;
    const committedRows = runCensusRows(specEngine, { files });
    hypotheses.push(...gate1HypothesisRows(g1, buildTs, committedRows, hypOpts));
    tierChange = e1TierChange(committedRows, runRows, files, keyOf);
    // tier = raw: census_compat against the re-run and the published rows, and the spec rows on the replay inputs.
    const raw = gate1RawForBuild(buildTs, specEngine, { ...hypOpts, files, result: rawGate1 });
    hypotheses.push(...raw.hypotheses);
    gate1Raw = { manifest: raw.manifest, report: raw.report };
  } else {
    // --no-gate1: the mechanism correction on the replay inputs alone (tier = raw spec rows, verdict n/a).
    hypotheses.push(...mechanismCorrectionRows(runRows, buildTs, { ...hypOpts, tier: GATE1_RAW_TIER }));
  }
  return {
    runRows, summary, byGroup, positions, replays, hypotheses, gate1, gate1Raw, parity, correction, tierChange,
    usdLoopCells: [...usdLoopCells], residualRel, hashSalt: source,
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
    { id: 'e1_replay_input_tier', side: 'label', value: `${E1_REPLAY_INPUT_TIER}: the EV-1 census replays and positions are built on the owner's raw pull (inputs/oct10/aave_liquidations_enriched.csv + chainlink_rounds.csv) through the census input-stage port, unrounded; every census_compat replay row equals evidence.json (counts and sale minute exactly, USD to the published cent; MANIFEST validations.e1_census_parity). The committed rebuild (evidence.json's rounded fields) is kept only for the tier = committed gate 1 hypotheses rows`, appliesTo: 'every EV-1 census replay and position', source: 'e1.ts E1_REPLAY_INPUT_TIER, e1RawRunRows; calibration/rawCensus.ts, gate1Raw.ts' },
  ];
}

