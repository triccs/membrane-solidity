// Validation gate 1 — calibration of mechanism = census_compat against the oct10 census (spec §8.2 'Validation
// gate 1', §8.1 provenance, §7.1 gate 1 `hypotheses` rows, §7.2 loader contract).
//
// Target: membrane-app evm-migration @ 28c674d1, public/data/oct10-2025/evidence.json (2,350 cohort rows, Aave only).
// Inputs: evidence.json row fields + prices-1m.json, nothing else, so every row here is `tier = committed`. The
// `tier = raw` re-run (1e-9 relative) on the owner's raw pull (inputs/oct10: aave_liquidations_enriched.csv,
// chainlink_rounds.csv) is gate1Raw.ts.
//
// What is reconstructible from the committed files, per walk input (build-evidence.ts:677-690):
//   t0Index, t0Ts, collSymbol, debtSymbol ............ exact (published as is)
//   symbol → series, collClass, priced ............... exact (rule copied from build-evidence.ts:67-186, 286-293)
//   prices-1m.json columns ........................... exact (the file the census read, build-evidence.ts:133)
//   pLiqColl, pLiqDebt (ratio anchors) ............... 6 dp (stable legs exactly 1)
//   collateralUsd, debtUsd (walk basis, rebased) ..... cents
//   LT (the line) .................................... healthFactor (6 dp) x snapshotDebtUsd / snapshotCollateralUsd
//                                                      (cents); liqLine (5 dp) kept for comparison. See LineEstimate.
//   per-sale cap (liquidityBound sensitivity) ........ capTable, cents
//   alignment corner (p_liq := p_state) .............. pStateColl / pStateDebt (6 dp) + snapshot USD (cents)
//   aaveAnchored: collateral level ................... aaveImpliedColl (8 dp); debt level NOT published (missing)
//   wstethMarketFeed sensitivity ..................... NOT reconstructible (block-level STETH/ETH rounds)
//   meta.anchor residuals ............................ NOT reconstructible (round log)
//
// Comparison rule (spec §8.2 at tier = committed): outcome, closedAtIndex, breaches, sales, excluded exactly;
// membraneClosedUsd and membraneOneRepayUsd within ±0.005 USD of the published value for some input inside the row's
// committed-input rounding box (the rounding envelope: the verdict); the literal ±0.005 verdict is reported beside it.
// A mismatch is never fixed by tuning: each one is classified by re-running the row at the corners of its
// committed-input rounding box (censusCompat.perturbWalk).

import { writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { CureWalkInput } from './vendor/curePath.ts';
import { membraneRepayValue } from './vendor/membrane.ts';
import type { HypothesisRow, HypothesisTier } from '../schema.ts';
import { resolveSalt, walletHash } from '../sources/util.ts';
import {
  CENSUS_DEBT_MIN_USD,
  CENSUS_GAP,
  buildCensusInput,
  censusCompatRun,
  censusCureDiagnostic,
  perturbWalk,
  toEngineInput,
} from './censusCompat.ts';
import type {
  CensusCompatResult,
  CensusEngine,
  CensusEngineInput,
  CensusEngineOutput,
  CensusInputOptions,
  CensusRowInput,
  Perturbation,
} from './censusCompat.ts';
import {
  CENSUS_BRANCH,
  CENSUS_COMMIT,
  CENSUS_REPO,
  GATE1_OUT_DIR,
  censusKey,
  loadCensus,
  pick,
} from './censusData.ts';
import type { CensusFiles, EvidenceRow, Json } from './censusData.ts';

// ------------------------------------------------------------------------------------------- constants

/** Spec §8.2 gate 1 rule (1): compared exactly. */
export const GATE1_CATEGORICAL = ['outcome', 'closedAtIndex', 'breaches', 'sales', 'excluded'] as const;
/** Spec §8.2 gate 1 rule (2): compared within COMMITTED_USD_TOL at tier = committed. */
export const GATE1_USD = ['membraneClosedUsd', 'membraneOneRepayUsd'] as const;
export type Gate1Categorical = (typeof GATE1_CATEGORICAL)[number];
export type Gate1Usd = (typeof GATE1_USD)[number];
export type Gate1Field = Gate1Categorical | Gate1Usd;
export const GATE1_FIELDS: readonly Gate1Field[] = [...GATE1_CATEGORICAL, ...GATE1_USD];
/** Walk outputs evidence.json also publishes; compared and reported, outside the gate verdict. */
export const GATE1_SECONDARY = ['minutesToFirstCure', 'priced', 'collClass', 'cure'] as const;
export type Gate1Secondary = (typeof GATE1_SECONDARY)[number];

/** Spec §8.2: '±0.005 USD of the published values with committed files only (tier = committed)'. */
export const COMMITTED_USD_TOL = 0.005;
/** Spec §8.2: '1e-9 relative against an unrounded re-run on the raw pull (tier = raw)'. gate1Raw.ts runs that tier. */
export const RAW_REL_TOL = 1e-9;
/**
 * Version of the Gate1Report shape written to data/calibration/gate1-report.json. Bump it whenever a field is added or
 * a computed text changes, so a committed report from an older shape is recognized as stale, not compared field by
 * field. 2: rounding-envelope verdict (rows.verdictEnvelopePass, rowsIncluded.verdict*, verdicts), tier constant.
 * 3: the envelope rule is the spec's committed-tier verdict (spec §7.1 / §8.2 as amended); conclusion texts say so and
 * point at tier = raw (gate1-raw-summary.md).
 * 4: row keys in the report are `<chain>:<salted wallet hash>` (walletKeys), never a clear address (spec §7.1).
 */
export const GATE1_REPORT_VERSION = 4;
/** The tier every row of this run has: only the committed files are available (OQ-14), spec §7.1 / §8.2. */
export const GATE1_TIER: HypothesisTier = 'committed';
/** Row keys in gate1-report.json / gate1-summary.md: the chain and the salted wallet hash (util.ts walletHash). */
export const GATE1_REPORT_KEY_RULE = 'chain:sha256(salt:address)' as const;

/** The report key of a census row (GATE1_REPORT_KEY_RULE): no clear address leaves a calibration report. */
export function reportKey(chain: string, user: string, salt: string): string {
  return `${chain}:${walletHash(user, salt)}`;
}

/** How many mismatches the report lists in full (task contract: 'the first 20 mismatches with reasons'). */
export const REPORT_FIRST_MISMATCHES = 20;

/**
 * Why a field did not match. Every cause except `logic_difference` means the published value IS reproduced by the
 * same code at some corner of the row's committed-input rounding box, i.e. the gap is lost digits, not mechanism.
 */
export type MismatchCause =
  | 'rounding_hf_6dp'     // the line: healthFactor 6th decimal (and snapshot cents when not coupled)
  | 'rounding_usd_cents'  // the walk's debtUsd / collateralUsd cents
  | 'rounding_price_6dp'  // pLiqColl / pLiqDebt 6th decimal (the ratio anchors)
  | 'rounding_combined'   // needs more than one of the above at once
  | 'missing_raw_input'   // an input is below the committed precision entirely (e.g. USD that rounds to $0.00)
  | 'logic_difference';   // not reproduced anywhere in the rounding box

/** The spec's three buckets (task contract: 'rounding at 5 dp LTV, missing raw input, a real logic difference'). */
export type SpecCauseBucket = 'line_rounding' | 'missing_raw_input' | 'logic_difference';
export const CAUSE_BUCKET: Readonly<Record<MismatchCause, SpecCauseBucket>> = {
  rounding_hf_6dp: 'line_rounding',
  rounding_usd_cents: 'missing_raw_input',
  rounding_price_6dp: 'missing_raw_input',
  rounding_combined: 'missing_raw_input',
  missing_raw_input: 'missing_raw_input',
  logic_difference: 'logic_difference',
};

// ------------------------------------------------------------------------------------------- row checks

export type FieldValue = string | number | boolean | null;

export interface FieldCheck {
  published: FieldValue;
  ours: FieldValue;
  match: boolean;
  /** ours − published, USD fields only. */
  diff?: number;
  cause?: MismatchCause;
}

export interface Gate1Row {
  key: string;
  chain: string;
  user: string;
  debtUsd: number;
  includedPublished: boolean;
  priced: boolean;
  line: { value: number; source: string; coupled: boolean; relErr: number; agreesWithLiqLine: boolean };
  missing: string[];
  fields: Record<Gate1Field, FieldCheck>;
  secondary: Record<Gate1Secondary, FieldCheck>;
  /** All seven gate fields match at tier = committed. */
  strictPass: boolean;
  /** Every mismatching field has a rounding / missing-input cause (no logic_difference). */
  explained: boolean;
  /**
   * Spec §8.2 rule, literal: pass when (1) the categorical fields match — a row whose categorical fields flip only on
   * committed rounding is logged, not failed — and (2) both USD fields are within ±0.005; else miss.
   */
  verdict: 'pass' | 'miss';
  /**
   * Rounding-envelope verdict (reported beside the literal one, never instead of it): pass when every gate field is
   * reproduced somewhere inside the row's committed-input rounding box — a categorical value at some corner, a USD
   * value inside [min, max] ± 0.005 over the corners (classify) — or an input is below committed precision
   * (missing_raw_input); miss only on a logic_difference. ±0.005 assumes only the outputs are rounded; the committed
   * INPUTS are rounded too, which moves a USD output by more than a cent on most rows above ~$2.5k collateral.
   */
  verdictEnvelope: 'pass' | 'miss';
  /** True when the row passes only because a rounding-caused categorical flip is logged, not failed. */
  loggedFlip: boolean;
  causes: MismatchCause[];
  /**
   * Determined by the committed inputs: `categorical` — the five categorical fields do not change anywhere in the
   * 8-corner rounding box; `closed` / `oneRepay` — that USD output's envelope is at most DETERMINED_USD_WIDTH wide.
   */
  determined: { categorical: boolean; closed: boolean; oneRepay: boolean };
  /** ours, unrounded, for the hypotheses result JSON and the totals. */
  ours: CensusCompatResult;
}

const sameNum = (a: number | null, b: number | null): boolean => a === b;

function usdCheck(published: number, ours: number): FieldCheck {
  const diff = ours - published;
  return { published, ours, diff, match: Math.abs(diff) <= COMMITTED_USD_TOL };
}

function catCheck(published: FieldValue, ours: FieldValue): FieldCheck {
  return { published, ours, match: published === ours };
}

function fieldOf(r: CensusCompatResult, f: Gate1Field): FieldValue {
  switch (f) {
    case 'outcome': return r.outcome;
    case 'closedAtIndex': return r.closedAtIndex;
    case 'breaches': return r.breaches;
    case 'sales': return r.sales;
    case 'excluded': return r.excluded;
    case 'membraneClosedUsd': return r.closedUsd;
    case 'membraneOneRepayUsd': return r.oneRepayUsd;
  }
}

function publishedOf(row: EvidenceRow, f: Gate1Field): FieldValue {
  return row[f];
}

/**
 * Tolerance on the cure diagnostic's bestLtv / endLtv: both sides are written at 5 dp (build-evidence.ts:715-716)
 * from LTVs whose committed inputs are themselves rounded, so a one-unit difference in the 5th decimal is rounding.
 */
export const CURE_LTV_TOL = 1e-5 + 1e-12;

function cureEqual(a: EvidenceRow['cure'], b: EvidenceRow['cure']): boolean {
  if (a === null || b === null) return a === b;
  return a.curedInWindow === b.curedInWindow && a.healthyAt8h === b.healthyAt8h &&
    sameNum(a.minutesToCure, b.minutesToCure) && Math.abs(a.bestLtv - b.bestLtv) <= CURE_LTV_TOL &&
    Math.abs(a.endLtv - b.endLtv) <= CURE_LTV_TOL;
}

// ------------------------------------------------------------------------------------ rounding box (causes)

const ONE: readonly (-1 | 1)[] = [-1, 1];
const THREE: readonly (-1 | 0 | 1)[] = [-1, 0, 1];

/** Corner sets tried in order; the first that reproduces the published value names the cause. */
function cornerSets(input: CensusRowInput): { cause: MismatchCause; corners: Perturbation[] }[] {
  const usd: Perturbation[] = [];
  for (const debt of ONE) for (const coll of ONE) usd.push({ debt, coll });
  const all: Perturbation[] = [];
  for (const hf of THREE) for (const debt of THREE) for (const coll of THREE) for (const px of THREE) {
    if (hf || debt || coll || px) all.push({ hf, debt, coll, px });
  }
  const sets: { cause: MismatchCause; corners: Perturbation[] }[] = [
    { cause: 'rounding_hf_6dp', corners: [{ hf: -1 }, { hf: 1 }] },
    { cause: 'rounding_usd_cents', corners: usd },
  ];
  if (input.ratioRelErr > 0) sets.push({ cause: 'rounding_price_6dp', corners: [{ px: -1 }, { px: 1 }] });
  sets.push({ cause: 'rounding_combined', corners: all });
  return sets;
}

function runAt(input: CensusRowInput, p: Perturbation, over: Partial<CureWalkInput> = {}): CensusCompatResult {
  const w = perturbWalk(input, p);
  return censusCompatRun({ ...input, walk: w }, over);
}

/** Classify each mismatching gate field of one row. Mutates `checks[f].cause`. */
function classify(input: CensusRowInput, row: EvidenceRow, nominal: CensusCompatResult,
  checks: Record<Gate1Field, FieldCheck>): void {
  const bad = GATE1_FIELDS.filter((f) => !checks[f].match);
  if (bad.length === 0) return;
  if (input.missing.length > 0) {
    for (const f of bad) checks[f].cause = 'missing_raw_input';
    return;
  }
  const pending = new Set<Gate1Field>(bad);
  const seen: CensusCompatResult[] = [nominal];
  for (const set of cornerSets(input)) {
    const results = set.corners.map((p) => runAt(input, p));
    const pool = [nominal, ...results];
    seen.push(...results);
    for (const f of [...pending]) {
      const pub = publishedOf(row, f);
      let ok: boolean;
      if (f === 'membraneClosedUsd' || f === 'membraneOneRepayUsd') {
        const vals = pool.map((r) => fieldOf(r, f) as number);
        ok = (pub as number) >= Math.min(...vals) - COMMITTED_USD_TOL && (pub as number) <= Math.max(...vals) + COMMITTED_USD_TOL;
      } else {
        ok = pool.some((r) => fieldOf(r, f) === pub);
      }
      if (ok) {
        checks[f].cause = set.cause;
        pending.delete(f);
      }
    }
    if (pending.size === 0) return;
  }
  for (const f of pending) checks[f].cause = 'logic_difference';
}

/**
 * 8-corner envelope of one row over its rounding box: hf ±, (debt+, coll−) / (debt−, coll+) (the two LTV-extreme
 * USD directions) and px ±. Used for totals and for the "determined rows" metric; row causes use the full 3^4 grid
 * in `classify`. `categoricalStable` is true when every corner gives the nominal categorical fields.
 */
export function usdEnvelope(input: CensusRowInput, over: Partial<CureWalkInput> = {}):
  { closed: [number, number]; oneRepay: [number, number]; categoricalStable: boolean } {
  const nominal = censusCompatRun(input, over);
  let cLo = nominal.closedUsd, cHi = nominal.closedUsd, oLo = nominal.oneRepayUsd, oHi = nominal.oneRepayUsd;
  let stable = input.missing.length === 0;
  if (input.missing.length === 0) {
    for (const hf of ONE) for (const dir of ONE) for (const px of input.ratioRelErr > 0 ? ONE : [0 as const]) {
      const r = runAt(input, { hf, debt: dir, coll: (-dir) as -1 | 1, px }, over);
      cLo = Math.min(cLo, r.closedUsd); cHi = Math.max(cHi, r.closedUsd);
      oLo = Math.min(oLo, r.oneRepayUsd); oHi = Math.max(oHi, r.oneRepayUsd);
      if (r.outcome !== nominal.outcome || r.closedAtIndex !== nominal.closedAtIndex || r.breaches !== nominal.breaches ||
        r.sales !== nominal.sales || r.excluded !== nominal.excluded) stable = false;
    }
  }
  return { closed: [cLo, cHi], oneRepay: [oLo, oHi], categoricalStable: stable };
}

/**
 * Half-width of the USD envelope below which the committed inputs determine a USD output "to the cent": with the
 * envelope at most this wide, the published value must sit within COMMITTED_USD_TOL + width of ours.
 * ASSUMPTION (named, not code-backed): 1 cent of input-propagated width; rows wider than this are only checked
 * against their envelope.
 */
export const DETERMINED_USD_WIDTH = 0.01;

/** Compare one census row against census_compat on the committed inputs. */
export function checkRow(row: EvidenceRow, files: CensusFiles, opts: CensusInputOptions = {}): { check: Gate1Row; input: CensusRowInput } {
  const input = buildCensusInput(row, files.prices, opts);
  const ours = censusCompatRun(input);
  const fields = {} as Record<Gate1Field, FieldCheck>;
  for (const f of GATE1_CATEGORICAL) fields[f] = catCheck(publishedOf(row, f), fieldOf(ours, f));
  fields.membraneClosedUsd = usdCheck(row.membraneClosedUsd, ours.closedUsd);
  fields.membraneOneRepayUsd = usdCheck(row.membraneOneRepayUsd, ours.oneRepayUsd);
  classify(input, row, ours, fields);
  const env = usdEnvelope(input);
  const determined = {
    categorical: env.categoricalStable,
    closed: env.closed[1] - env.closed[0] <= DETERMINED_USD_WIDTH,
    oneRepay: env.oneRepay[1] - env.oneRepay[0] <= DETERMINED_USD_WIDTH,
  };
  const cure = censusCureDiagnostic(input);
  const secondary: Record<Gate1Secondary, FieldCheck> = {
    minutesToFirstCure: catCheck(row.minutesToFirstCure, ours.minutesToFirstCure),
    priced: catCheck(row.priced, ours.priced),
    collClass: catCheck(row.collClass, ours.collClass),
    cure: { published: JSON.stringify(row.cure), ours: JSON.stringify(cure), match: cureEqual(row.cure, cure) },
  };
  const causes = GATE1_FIELDS.map((f) => fields[f].cause).filter((c): c is MismatchCause => c !== undefined);
  const strictPass = GATE1_FIELDS.every((f) => fields[f].match);
  const explained = causes.every((c) => c !== 'logic_difference');
  const catOk = GATE1_CATEGORICAL.every((f) => fields[f].match);
  const loggedFlip = !catOk && explained;
  const verdict: 'pass' | 'miss' = strictPass || loggedFlip ? 'pass' : 'miss';
  const verdictEnvelope: 'pass' | 'miss' = strictPass || explained ? 'pass' : 'miss';
  return {
    input,
    check: {
      key: input.key,
      chain: row.chain,
      user: row.user,
      debtUsd: row.debtUsd,
      includedPublished: !row.excluded,
      priced: ours.priced,
      line: {
        value: input.line.value,
        source: input.line.source,
        coupled: input.line.coupled,
        relErr: input.line.relErr,
        agreesWithLiqLine: input.line.agreesWithLiqLine,
      },
      missing: input.missing,
      fields,
      secondary,
      strictPass,
      explained,
      verdict,
      verdictEnvelope,
      loggedFlip,
      causes,
      determined,
      ours,
    },
  };
}

// --------------------------------------------------------------------------- line-inversion diagnostic

/**
 * DIAGNOSTIC, not part of the verdict: recover B from the published one-repay instead of from healthFactor.
 * Where the one-repay is a pure formula value (L < 1, above the $2,000 floor, no remainder-guard escalation),
 * R = (D − B·C)/(1 − B) inverts to B = (D − R)/(C − R) on the same rounded D and C the walk reads. That makes the
 * t0 repay reproduce by construction (so membraneOneRepayUsd is NOT tested on these rows) but leaves every LATER
 * sale an independent test of the walk at cent scale. Returns null when the row is not invertible.
 */
export function invertedLine(row: EvidenceRow): number | null {
  const D = row.debtUsd, C = row.collateralUsd, R = row.membraneOneRepayUsd;
  const margin = 0.01;
  if (!(D > 0 && C > D && R > CENSUS_DEBT_MIN_USD + margin && D - R > CENSUS_DEBT_MIN_USD + margin && R < D)) return null;
  const B = (D - R) / (C - R);
  if (!(B > 0 && B < D / C)) return null;
  return B + CENSUS_GAP;
}

export interface InversionDiagnostic {
  /** Included rows whose first sale is NOT at t0 and whose one-repay is invertible: the independent test set. */
  rows: number;
  closedWithinTol: number;
  closedWithin1Cent: number;
  /** Published closedUsd inside [min, max] ± 0.005 over the 8 corners (R, D, C each ± 0.005, B re-inverted). */
  closedWithinEnvelope: number;
  maxAbsDiffUsd: number;
  categoricalMatch: number;
  note: string;
}

function inversionDiagnostic(rows: { row: EvidenceRow; input: CensusRowInput }[]): InversionDiagnostic {
  let n = 0, tol = 0, cent = 0, cat = 0, maxAbs = 0, env = 0;
  for (const { row, input } of rows) {
    if (row.excluded || !row.priced) continue;
    if (row.closedAtIndex === null || row.closedAtIndex === 0) continue; // circular (t0 sale) or nothing sold
    const line = invertedLine(row);
    if (line === null) continue;
    n++;
    const r = censusCompatRun({ ...input, walk: { ...input.walk, line } });
    const d = Math.abs(r.closedUsd - row.membraneClosedUsd);
    if (d <= COMMITTED_USD_TOL) tol++;
    if (d <= 0.01) cent++;
    maxAbs = Math.max(maxAbs, d);
    if (r.outcome === row.outcome && r.closedAtIndex === row.closedAtIndex && r.breaches === row.breaches &&
      r.sales === row.sales) cat++;
    let lo = r.closedUsd, hi = r.closedUsd;
    for (const dr of ONE) for (const dd of ONE) for (const dc of ONE) {
      const R = row.membraneOneRepayUsd + dr * COMMITTED_USD_TOL;
      const D = input.walk.debtUsd + dd * input.usdErr;
      const C = input.walk.collateralUsd + dc * input.usdErr;
      const B = (D - R) / (C - R);
      const c = censusCompatRun({ ...input, walk: { ...input.walk, debtUsd: D, collateralUsd: C, line: B + CENSUS_GAP } }).closedUsd;
      lo = Math.min(lo, c); hi = Math.max(hi, c);
    }
    if (row.membraneClosedUsd >= lo - COMMITTED_USD_TOL && row.membraneClosedUsd <= hi + COMMITTED_USD_TOL) env++;
  }
  return {
    rows: n,
    closedWithinTol: tol,
    closedWithin1Cent: cent,
    closedWithinEnvelope: env,
    maxAbsDiffUsd: +maxAbs.toFixed(6),
    categoricalMatch: cat,
    note: 'B recovered from the published membraneOneRepayUsd (B = (D-R)/(C-R)); one-repay is then reproduced by ' +
      'construction and is not tested. Rows: included, priced, first sale after t0, one-repay above the $2,000 ' +
      'floor and below the remainder-guard band. closedWithinEnvelope re-inverts B at the 8 corners of (one-repay, ' +
      'debtUsd, collateralUsd) ± 0.005 and accepts the published closedUsd inside that range ± 0.005.',
  };
}

// --------------------------------------------------------------------------------------- totals and meta

export type TotalStatus = 'reproduced' | 'partial' | 'not_reproducible';

export interface TotalCheck {
  path: string;
  published: number | null;
  ours: number | null;
  diff: number | null;
  tol: number;
  match: boolean;
  /** [lo, hi] of ours over the rows' rounding boxes (USD totals only). */
  envelope?: [number, number];
  /** published lies inside envelope ± (rows x 0.005 per-row output rounding) — rounding explains the gap. */
  withinEnvelope?: boolean;
  /**
   * The same total over the census's OWN row classification (published excluded / outcome / priced / sales /
   * closedAtIndex / minutesToFirstCure) with our USD values: isolates USD rounding from the logged row flips.
   * Absent for totals that do not depend on row classification.
   */
  publishedMembership?: { ours: number | null; diff: number | null; match: boolean; withinEnvelope?: boolean };
  /**
   * exact: within tol. rounding: inside the summed rounding envelope. rounding_and_flips: inside it once the
   * census's own row classification is used. flips: a count that differs by no more than the logged rounding-flip
   * rows. unexplained: none of these. n/a: not reproducible.
   */
  explainedBy?: 'exact' | 'rounding' | 'rounding_and_flips' | 'flips' | 'unexplained' | 'n/a';
  status: TotalStatus;
  note?: string;
}

const r2 = (x: number): number => +x.toFixed(2);
const sum = (xs: readonly number[]): number => xs.reduce((a, b) => a + b, 0);
const median = (xs: readonly number[]): number => {
  if (!xs.length) return 0;
  const s = [...xs].sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
};

function num(v: Json | undefined): number | null {
  return typeof v === 'number' ? v : null;
}

type Env = [number, number];
const envAdd = (a: Env, b: Env): Env => [a[0] + b[0], a[1] + b[1]];
/** Envelope of a − b. */
const envSub = (a: Env, b: Env): Env => [a[0] - b[1], a[1] - b[0]];
const envOf = (xs: readonly Env[]): Env => xs.reduce(envAdd, [0, 0]);

/** One computed total before it is compared: value, its rounding envelope, and how many rounded terms it sums. */
interface TotalValue {
  path: string;
  value: number;
  kind: 'count' | 'usd' | 'share' | 'ratio';
  tol: number;
  env?: Env;
  /** Rounded terms inside `value` (each may be off by 0.005 from output rounding alone). */
  terms?: number;
  status?: TotalStatus;
  note?: string;
}

/** Per-row result of one alternate census run (a sensitivity sweep or rebuild mode). */
interface ModeRow {
  res: CensusCompatResult;
  env: Env | null;
  /**
   * The census's own excluded flag for this row in this mode when it provably equals the published headline flag
   * (the mode leaves the row's excluded test unchanged), else null.
   */
  censusExcluded: boolean | null;
}

/** Everything the totals need, computed once per row. */
interface TotalsInput {
  files: CensusFiles;
  rows: EvidenceRow[];
  ours: CensusCompatResult[];
  /** Headline per-row envelopes (null when envelopes are off). */
  env: ({ closed: Env; oneRepay: Env } | null)[];
  sweeps: Map<string, ModeRow[]>;
  alignment: ModeRow[];
  alignmentAave: { value: number; indeterminate: boolean }[];
  anchored: ModeRow[];
  anchoredUnknownDebt: number;
  liquidity: ModeRow[];
  /** membraneRepayValue with the floor off, per row (build-evidence.ts:1520-1526). */
  oneRepayNoFloor: number[];
}

/** Rows whose walk input is identical with and without the rebase (so the alignment corner cannot move them). */
function unrebased(row: EvidenceRow): boolean {
  return row.rebaseColl === 1 && row.rebaseDebt === 1 &&
    row.snapshotDebtUsd === row.debtUsd && row.snapshotCollateralUsd === row.collateralUsd;
}

function modeRows(inputs: CensusRowInput[], envelopes: boolean, make: (input: CensusRowInput) => { input: CensusRowInput; over: Partial<CureWalkInput> },
  censusExcluded: (i: number) => boolean | null): ModeRow[] {
  return inputs.map((base, i) => {
    const { input, over } = make(base);
    return {
      res: censusCompatRun(input, over),
      env: envelopes ? usdEnvelope(input, over).closed : null,
      censusExcluded: censusExcluded(i),
    };
  });
}

/** Precompute every alternate run the meta totals need (build-evidence.ts:831, 985-1022, 1476-1535). */
function prepareTotals(files: CensusFiles, rows: EvidenceRow[], inputs: CensusRowInput[], ours: CensusCompatResult[],
  envelopes: boolean): TotalsInput {
  const meta = files.evidence.meta;
  const env = inputs.map((inp) => (envelopes ? usdEnvelope(inp) : null));
  const sameAsHeadline = (i: number) => rows[i].excluded;
  // Sweeps re-walk the same input with one knob changed; the excluded test does not read the knob.
  const sweeps = new Map<string, ModeRow[]>();
  const bands = pick(meta, 'cureModel.bandSensitivity');
  const specs: [string, Partial<CureWalkInput>][] = [];
  if (Array.isArray(bands)) {
    for (const b of bands) {
      const band = num(pick(b, 'band'));
      if (band !== null) specs.push([`band:${band}`, { band }]);
    }
  }
  specs.push(['noFloor', { debtMinimumUsd: 0 }], ['oneSale', { maxSales: 1 }], ['noEarlyClear', { noEarlyClear: true }]);
  for (const [k, over] of specs) sweeps.set(k, modeRows(inputs, envelopes, (input) => ({ input, over }), sameAsHeadline));

  // Alignment corner (build-evidence.ts:831): p_liq := p_state, no rebase. An unrebased row's input is unchanged,
  // so the census's own classification of it is its published headline one.
  const altInputs = rows.map((row) => buildCensusInput(row, files.prices, { alignment: 'blockNMinus1' }));
  const alignment = modeRows(altInputs, envelopes, (input) => ({ input, over: {} }), (i) => (unrebased(rows[i]) ? rows[i].excluded : null));
  // Aave side of the corner: aaveUsd = min(Σ repaid, debtUsd) (build-evidence.ts:619-622), and Σ repaid is published
  // only through that min.
  const alignmentAave = rows.map((row) => {
    if (unrebased(row)) return { value: row.aaveClosedUsd, indeterminate: false };
    if (row.aaveClosedUsd < row.debtUsd) return { value: Math.min(row.aaveClosedUsd, row.snapshotDebtUsd), indeterminate: false };
    if (row.snapshotDebtUsd <= row.debtUsd) return { value: row.snapshotDebtUsd, indeterminate: false };
    return { value: row.debtUsd, indeterminate: true }; // Σ repaid ∈ [debtUsd, snapshotDebtUsd]; lower bound
  });

  // Aave-anchored rebuild (build-evidence.ts:1007; rule :596-608). The rebase factor and the USD basis do not change
  // (only the ratio anchors do), so the excluded test is the headline one.
  const implied = new Map<string, number>();
  for (const row of rows) {
    if (row.aaveImpliedColl !== null) implied.set(`${row.chain}|${row.block}|${row.collSymbol}`, row.aaveImpliedColl);
  }
  let anchoredUnknownDebt = 0;
  const anchInputs = rows.map((row) => {
    const input = buildCensusInput(row, files.prices, {
      anchor: 'aaveImplied',
      // HEURISTIC, labeled: another row's published collateral price for the same (chain, block, symbol). The census
      // pools debt-side observations by asset ADDRESS (build-evidence.ts:437-452,487-491), which are not published.
      impliedDebtPx: (r) => implied.get(`${r.chain}|${r.block}|${r.debtSymbol}`),
    });
    if (input.missing.includes('aaveImpliedDebt')) anchoredUnknownDebt++;
    return input;
  });
  const anchored = modeRows(anchInputs, envelopes, (input) => ({ input, over: {} }), sameAsHeadline);

  // Liquidity bound (build-evidence.ts:1018-1022): per-sale cap from the published capTable (cents).
  const capTable = pick(meta, 'sensitivity.liquidityBound.capTable');
  const caps = new Map<string, number>();
  if (Array.isArray(capTable)) {
    for (const e of capTable) {
      const s = pick(e, 'symbol');
      const v = num(pick(e, 'largestSingleAaveRepayUsd'));
      if (typeof s === 'string' && v !== null) caps.set(s, v);
    }
  }
  const liquidity = modeRows(inputs, envelopes,
    (input) => ({ input, over: { maxRepayPerSaleUsd: caps.get(input.row.collSymbol) } }), sameAsHeadline);

  const oneRepayNoFloor = inputs.map((inp) =>
    membraneRepayValue(inp.walk.debtUsd, inp.walk.collateralUsd, Math.max(0, inp.walk.line - CENSUS_GAP), 0));
  return { files, rows, ours, env, sweeps, alignment, alignmentAave, anchored, anchoredUnknownDebt, liquidity, oneRepayNoFloor };
}

/**
 * Every meta total and meta.sensitivity scalar build-evidence.ts publishes that the committed files support,
 * mirroring its arithmetic: headline sets sum per-row cent-rounded values (build-evidence.ts:819-822, 1313-1345,
 * 1437-1460), sweeps sum unrounded walk values (:1476-1535). `membership` picks whose row classification decides
 * membership: ours (an honest replay) or the census's published one (isolates USD rounding from row flips).
 */
function totalsUnder(t: TotalsInput, membership: 'ours' | 'published'): TotalValue[] {
  const out: TotalValue[] = [];
  const pub = membership === 'published';
  const n = t.rows.length;
  const idx = [...Array(n).keys()];
  const excl = (i: number) => (pub ? t.rows[i].excluded : t.ours[i].excluded);
  const priced = (i: number) => (pub ? t.rows[i].priced : t.ours[i].priced);
  const outcome = (i: number) => (pub ? t.rows[i].outcome : t.ours[i].outcome);
  const closedAt = (i: number) => (pub ? t.rows[i].closedAtIndex : t.ours[i].closedAtIndex);
  const mtfc = (i: number) => (pub ? t.rows[i].minutesToFirstCure : t.ours[i].minutesToFirstCure);
  const sales = (i: number) => (pub ? t.rows[i].sales : t.ours[i].sales);
  const closed = (i: number) => r2(t.ours[i].closedUsd); // build-evidence.ts:765
  const one = (i: number) => r2(t.ours[i].oneRepayUsd); // build-evidence.ts:767
  const cEnv = (i: number): Env | undefined => t.env[i]?.closed;
  const oEnv = (i: number): Env | undefined => t.env[i]?.oneRepay;
  const envSum = (is: number[], f: (i: number) => Env | undefined): Env | undefined =>
    t.env[0] === null ? undefined : envOf(is.map((i) => f(i) as Env));
  const count = (path: string, value: number, note?: string) => out.push({ path, value, kind: 'count', tol: 0, note });
  const usd = (path: string, value: number, env: Env | undefined, terms: number, extra: Partial<TotalValue> = {}) =>
    out.push({ path, value, kind: 'usd', tol: COMMITTED_USD_TOL, env, terms, ...extra });

  const inc = idx.filter((i) => !excl(i));
  const exc = idx.filter((i) => excl(i));
  const pr = inc.filter((i) => priced(i));
  const sumOf = (is: number[], f: (i: number) => number) => sum(is.map(f));
  const closedFrac = (i: number) => +(t.ours[i].closedUsd / t.rows[i].debtUsd).toFixed(5); // build-evidence.ts:768

  // --- counts and the excluded set (build-evidence.ts:816-822, 1571-1584)
  count('accounts', inc.length);
  count('cohortRows', n);
  count('excluded.accounts', exc.length);
  usd('excluded.membraneOneRepayUsd', r2(sumOf(exc, one)), envSum(exc, oEnv), exc.length);
  count('excluded.rebasedIntoBreach', inc.filter((i) => t.rows[i].ltv0Snapshot <= t.rows[i].liqLine).length);
  count('excluded.rebasedOutOfBreach', exc.filter((i) => t.rows[i].ltv0Snapshot > t.rows[i].liqLine).length);
  const outcomes: Record<string, number> = {};
  for (const i of inc) outcomes[outcome(i)] = (outcomes[outcome(i)] ?? 0) + 1;
  const pubOut = pick(t.files.evidence.meta, 'cureModel.outcomes');
  const names = new Set([...Object.keys(outcomes), ...(pubOut && typeof pubOut === 'object' && !Array.isArray(pubOut) ? Object.keys(pubOut) : [])]);
  for (const k of [...names].sort()) count(`cureModel.outcomes.${k}`, outcomes[k] ?? 0);

  // --- headline sets
  const set = (prefix: string, is: number[]) => {
    count(`${prefix}.accounts`, is.length);
    usd(`${prefix}.aaveClosedUsd`, r2(sumOf(is, (i) => t.rows[i].aaveClosedUsd)), undefined, 0,
      { note: 'input (published aaveClosedUsd): differs only through row membership' });
    usd(`${prefix}.membraneOneRepayUsd`, r2(sumOf(is, one)), envSum(is, oEnv), is.length);
    usd(`${prefix}.membraneClosedUsd`, r2(sumOf(is, closed)), envSum(is, cEnv), is.length);
  };
  set('cureModel.headline', inc);
  set('cureModel.priced', pr);
  set('cureModel.allIncluded', inc);
  count('cureModel.priced.membraneClosesLess', pr.filter((i) => closedFrac(i) < t.rows[i].aaveClosedFrac).length);
  count('cureModel.priced.membraneClosesMore', pr.filter((i) => closedFrac(i) >= t.rows[i].aaveClosedFrac).length);
  const oneInc = envSum(inc, oEnv), memInc = envSum(inc, cEnv);
  usd('cureModel.membraneOneRepayUsd', r2(sumOf(inc, one)), oneInc, inc.length);
  usd('cureModel.delayCreditUsd', r2(sumOf(inc, one) - sumOf(inc, closed)),
    oneInc && memInc ? envSub(oneInc, memInc) : undefined, 2 * inc.length);

  // --- credit decomposition (build-evidence.ts:1141-1157) over cent-rounded rows
  const credit = (i: number) => Math.max(0, one(i) - closed(i));
  const creditEnv = (i: number): Env | undefined => {
    const c = cEnv(i), o = oEnv(i);
    return c && o ? [Math.max(0, o[0] - c[1]), Math.max(0, o[1] - c[0])] : undefined;
  };
  const counterEnv = (i: number): Env | undefined => {
    const c = cEnv(i), o = oEnv(i);
    return c && o ? [Math.max(0, c[0] - o[1]), Math.max(0, c[1] - o[0])] : undefined;
  };
  usd('cureModel.cureCreditGrossUsd', r2(sumOf(inc, credit)), envSum(inc, creditEnv), 2 * inc.length);
  usd('cureModel.counterCreditUsd', r2(sumOf(inc, (i) => Math.max(0, closed(i) - one(i)))), envSum(inc, counterEnv), 2 * inc.length);
  count('cureModel.counterCreditAccounts', inc.filter((i) => closed(i) > one(i) + 0.01).length);
  const cured = inc.filter((i) => mtfc(i) != null);
  const cureCredit = sumOf(cured, credit);
  const cureEnv = envSum(cured, creditEnv);
  usd('cureModel.cureCreditUsd', r2(cureCredit), cureEnv, 2 * cured.length);
  for (const [k, mins] of [['2min', 2], ['1h', 60], ['8h', 480]] as const) {
    const within = cured.filter((i) => (mtfc(i) as number) <= mins);
    const rest = cured.filter((i) => (mtfc(i) as number) > mins);
    const a = sumOf(within, credit);
    let env: Env | undefined;
    const aE = envSum(within, creditEnv), rE = envSum(rest, creditEnv);
    if (aE && rE) {
      env = [aE[0] + rE[1] > 0 ? (100 * aE[0]) / (aE[0] + rE[1]) : 0, aE[1] + rE[0] > 0 ? (100 * aE[1]) / (aE[1] + rE[0]) : 0];
    }
    out.push({ path: `cureModel.cureCreditShareWithin${k}`, value: cureCredit > 0 ? +((100 * a) / cureCredit).toFixed(2) : 0,
      kind: 'share', tol: 0.005, env, terms: 1 });
  }
  count('cureModel.fastCureAccounts', inc.filter((i) => mtfc(i) != null && (mtfc(i) as number) <= 2).length);
  const held = inc.filter((i) => closedAt(i) === null);
  count('cureModel.heldWholeDay.accounts', held.length);
  usd('cureModel.heldWholeDay.debtUsd', r2(sumOf(held, (i) => t.rows[i].debtUsd)), undefined, 0,
    { note: 'input (published debtUsd): differs only through row membership' });
  const t0 = inc.filter((i) => outcome(i) === 'sold-at-t0');
  count('cureModel.soldAtT0.accounts', t0.length);
  usd('cureModel.soldAtT0.membraneClosedUsd', r2(sumOf(t0, closed)), envSum(t0, cEnv), t0.length);
  const gapBy = new Map<string, number[]>();
  for (const i of inc) {
    const k = outcome(i);
    if (!gapBy.has(k)) gapBy.set(k, []);
    (gapBy.get(k) as number[]).push(i);
  }
  for (const [k, is] of [...gapBy.entries()].sort((a, b) => a[0].localeCompare(b[0]))) {
    count(`cureModel.gapByOutcome.${k}.accounts`, is.length);
    usd(`cureModel.gapByOutcome.${k}.membraneClosedUsd`, r2(sumOf(is, closed)), envSum(is, cEnv), is.length);
  }
  out.push({ path: 'cureModel.medians.debtAtLeastFloor.membraneMedianFrac', kind: 'ratio', tol: 0.5e-5,
    value: +median(inc.filter((i) => t.rows[i].debtUsd >= CENSUS_DEBT_MIN_USD).map(closedFrac)).toFixed(5) });
  usd('cureModel.withExcludedKept.membraneClosedUsd', r2(sumOf(idx, closed)), envSum(idx, cEnv), n);
  usd('cureModel.withExcludedKept.membraneOneRepayUsd', r2(sumOf(idx, one)), envSum(idx, oEnv), n);

  // --- sweeps (build-evidence.ts:1476-1535): unrounded sums over included (or priced) rows
  const sweepSum = (k: string, is: number[]): { v: number; env: Env | undefined } => {
    const m = t.sweeps.get(k) as ModeRow[];
    return { v: sumOf(is, (i) => m[i].res.closedUsd), env: t.env[0] === null ? undefined : envOf(is.map((i) => m[i].env as Env)) };
  };
  const bands = pick(t.files.evidence.meta, 'cureModel.bandSensitivity');
  if (Array.isArray(bands)) {
    bands.forEach((b, j) => {
      const band = num(pick(b, 'band'));
      if (band === null) return;
      const a = sweepSum(`band:${band}`, inc);
      usd(`cureModel.bandSensitivity.${j}.membraneClosedUsd`, r2(a.v), a.env, 0, { note: `band ${band}` });
      const p = sweepSum(`band:${band}`, pr);
      usd(`cureModel.bandSensitivityPriced.${j}.membraneClosedUsd`, r2(p.v), p.env, 0, { note: `band ${band}` });
    });
  }
  const memR = sumOf(inc, closed);
  const nf = sweepSum('noFloor', inc);
  usd('sensitivity.noDebtFloorMembraneClosedUsd', r2(nf.v), nf.env, 0);
  usd('sensitivity.debtFloorDeltaUsd', r2(memR - nf.v), memInc && nf.env ? envSub(memInc, nf.env) : undefined, inc.length);
  const nfRows = t.sweeps.get('noFloor') as ModeRow[];
  count('sensitivity.debtFloorAccountsChanged', inc.filter((i) => Math.abs(nfRows[i].res.closedUsd - closed(i)) > 0.01).length);
  // build-evidence.ts:1520-1526: the bare (floor-off) one-repay, unrounded, against the cent-rounded one-repay.
  count('sensitivity.debtFloorOneRepayAccountsChanged', inc.filter((i) => Math.abs(t.oneRepayNoFloor[i] - one(i)) > 0.01).length);
  const os = sweepSum('oneSale', inc);
  usd('sensitivity.singleSaleMembraneClosedUsd', r2(os.v), os.env, 0);
  usd('sensitivity.repeatSaleDeltaUsd', r2(memR - os.v), memInc && os.env ? envSub(memInc, os.env) : undefined, inc.length);
  count('sensitivity.repeatSaleAccounts', inc.filter((i) => sales(i) > 1).length);
  count('sensitivity.maxSalesSeen', inc.reduce((m, i) => Math.max(m, sales(i)), 0));
  const ne = sweepSum('noEarlyClear', inc);
  usd('sensitivity.noEarlyClearMembraneClosedUsd', r2(ne.v), ne.env, 0);
  usd('sensitivity.noEarlyClearDeltaUsd', r2(ne.v - memR), memInc && ne.env ? envSub(ne.env, memInc) : undefined, inc.length);
  usd('sensitivity.withExcludedAaveClosedUsd', r2(sumOf(idx, (i) => t.rows[i].aaveClosedUsd)), undefined, 0, { note: 'input (published aaveClosedUsd)' });
  usd('sensitivity.withExcludedMembraneClosedUsd', r2(sumOf(idx, closed)), envSum(idx, cEnv), n);

  // --- rebuild modes: membership is the mode run's own, or (published) the census's where provably the headline's
  const modeExcl = (m: ModeRow) => (pub && m.censusExcluded !== null ? m.censusExcluded : m.res.excluded);
  const modeSet = (prefix: string, rows: ModeRow[], extra: Partial<TotalValue>, withAave: boolean) => {
    const mi = idx.filter((i) => !modeExcl(rows[i]));
    const mp = mi.filter((i) => rows[i].res.priced);
    const e = (is: number[]) => (t.env[0] === null ? undefined : envOf(is.map((i) => rows[i].env as Env)));
    const c2 = (i: number) => r2(rows[i].res.closedUsd);
    if (prefix === 'sensitivity.alignment.blockNMinus1') {
      out.push({ path: `${prefix}.accounts`, value: mi.length, kind: 'count', tol: 0, ...extra });
      out.push({ path: `${prefix}.excludedAccounts`, value: n - mi.length, kind: 'count', tol: 0, ...extra });
      usd(`${prefix}.membraneClosedUsd`, r2(sumOf(mi, c2)), e(mi), mi.length, extra);
      if (withAave) {
        const indet = mi.filter((i) => t.alignmentAave[i].indeterminate).length;
        usd(`${prefix}.aaveClosedUsd`, r2(sumOf(mi, (i) => t.alignmentAave[i].value)), undefined, 0, {
          status: indet ? 'partial' : 'reproduced',
          note: indet
            ? `${indet} rows publish Σ repaid only as capped at the rebased debt; their corner value lies in [debtUsd, snapshotDebtUsd] and the lower bound is used`
            : 'Σ repaid recovered from aaveClosedUsd = min(Σ repaid, debtUsd); input-derived',
        });
      }
      return;
    }
    out.push({ path: `${prefix}.priced.accounts`, value: mp.length, kind: 'count', tol: 0, ...extra });
    usd(`${prefix}.priced.membraneClosedUsd`, r2(sumOf(mp, c2)), e(mp), mp.length, extra);
    out.push({ path: `${prefix}.allIncluded.accounts`, value: mi.length, kind: 'count', tol: 0, ...extra });
    usd(`${prefix}.allIncluded.membraneClosedUsd`, r2(sumOf(mi, c2)), e(mi), mi.length, extra);
  };
  modeSet('sensitivity.alignment.blockNMinus1', t.alignment, {}, true);
  modeSet('sensitivity.aaveAnchored', t.anchored, t.anchoredUnknownDebt ? {
    status: 'partial',
    note: `${t.anchoredUnknownDebt} rows have a volatile debt leg with no published Aave-implied debt price; they keep the round-log debt level (the census used Aave's own price where >= 2 users agreed)`,
  } : {}, false);
  modeSet('sensitivity.liquidityBound', t.liquidity, {
    note: 'per-sale cap read from the published capTable (cents); the census used the unrounded largest repay',
  }, false);
  return out;
}

/** Compare computed totals with the published meta; attach the published-membership view and the explanation. */
function buildTotalChecks(t: TotalsInput, flips: number): TotalCheck[] {
  const meta = t.files.evidence.meta;
  const ours = totalsUnder(t, 'ours');
  const pubBy = new Map(totalsUnder(t, 'published').map((v) => [v.path, v]));
  const cmp = (v: TotalValue, published: number | null) => {
    const diff = published !== null ? v.value - published : null;
    const match = diff !== null && Math.abs(diff) <= v.tol;
    let withinEnvelope: boolean | undefined;
    if (v.env && published !== null) {
      const slack = (v.terms ?? 0) * COMMITTED_USD_TOL + v.tol;
      withinEnvelope = published >= v.env[0] - slack && published <= v.env[1] + slack;
    }
    return { diff, match, withinEnvelope };
  };
  const out: TotalCheck[] = ours.map((v) => {
    const published = num(pick(meta, v.path));
    const c = cmp(v, published);
    const chk: TotalCheck = {
      path: v.path, published, ours: v.value, diff: c.diff, tol: v.tol, match: c.match, status: v.status ?? 'reproduced',
    };
    if (v.env) chk.envelope = [+v.env[0].toFixed(4), +v.env[1].toFixed(4)];
    if (c.withinEnvelope !== undefined) chk.withinEnvelope = c.withinEnvelope;
    if (v.note) chk.note = v.note;
    // The published-membership view is meaningful only for values (a count under the census's own membership
    // reproduces itself by construction, so it is not attached).
    const p = pubBy.get(v.path);
    if (p && v.kind !== 'count' && p.value !== v.value) {
      const pc = cmp(p, published);
      chk.publishedMembership = { ours: p.value, diff: pc.diff, match: pc.match, ...(pc.withinEnvelope !== undefined ? { withinEnvelope: pc.withinEnvelope } : {}) };
    }
    chk.explainedBy = chk.match ? 'exact'
      : chk.withinEnvelope ? 'rounding'
      : chk.publishedMembership?.match ? 'flips'
      : chk.publishedMembership?.withinEnvelope ? 'rounding_and_flips'
      : v.kind === 'count' && chk.diff !== null && Math.abs(chk.diff) <= flips ? 'flips'
      : 'unexplained';
    return chk;
  });
  for (const path of ['sensitivity.wstethMarketFeedMembraneClosedUsd.priced', 'sensitivity.wstethMarketFeedMembraneClosedUsd.allIncluded']) {
    out.push({
      path, published: num(pick(meta, path)), ours: null, diff: null, tol: COMMITTED_USD_TOL, match: false,
      status: 'not_reproducible', explainedBy: 'n/a',
      note: 'needs the block-level STETH/ETH round in force at N-1 and N per account (chainlink_rounds.csv, build-evidence.ts:329-330); prices-1m.json holds only the minute-start grid',
    });
  }
  return out;
}

// --------------------------------------------------------------------------------------------- runGate1

export interface FieldTally { matched: number; mismatched: number; byCause: Partial<Record<MismatchCause, number>> }

export interface Gate1Mismatch {
  key: string;
  includedPublished: boolean;
  debtUsd: number;
  fields: { field: Gate1Field; published: FieldValue; ours: FieldValue; diff?: number; cause: MismatchCause; bucket: SpecCauseBucket }[];
  line: Gate1Row['line'];
  missing: string[];
  reason: string;
}

export interface Gate1Report {
  reportVersion: number;
  /** How the report keys rows: `<chain>:<sha256(salt:address)>` with the build's salt source (spec §7.1 privacy rule). */
  walletKeys: { rule: typeof GATE1_REPORT_KEY_RULE; salt: 'env' | 'dev' };
  gate: 'gate1';
  mechanism: 'census_compat';
  tier: HypothesisTier;
  source: { repo: string; branch: string; commit: string; checkoutHead: string | null; evidenceSha256: string; pricesSha256: string };
  rule: { categorical: readonly string[]; usd: readonly string[]; committedUsdTol: number; rawRelTol: number; lineMode: string };
  reconstructible: Record<string, string>;
  rows: { total: number; includedPublished: number; strictPass: number; verdictPass: number; verdictEnvelopePass: number; loggedFlips: number; explained: number; logicDifference: number };
  rowsIncluded: { total: number; strictPass: number; verdictPass: number; verdictEnvelopePass: number; categoricalAllMatch: number; usdAllMatch: number; explained: number; logicDifference: number };
  /**
   * Gate 1 at this tier under the two rules (spec §8.2 rules (1)–(3)): `literal` — every row's literal verdict passes
   * and every reproducible meta total matches within tolerance; `envelope` — every row's rounding-envelope verdict
   * passes and no reproducible total is unexplained by rounding (summed envelopes or the logged flips).
   */
  verdicts: {
    literal: { rowsPass: number; rows: number; totalsUnmatched: number; gate: 'pass' | 'fail' };
    envelope: { rowsPass: number; rows: number; totalsUnexplained: number; gate: 'pass' | 'fail' };
  };
  fields: Record<Gate1Field, FieldTally>;
  fieldsIncluded: Record<Gate1Field, FieldTally>;
  secondary: Record<Gate1Secondary, { matched: number; mismatched: number }>;
  causes: Partial<Record<MismatchCause, number>>;
  causeBuckets: Partial<Record<SpecCauseBucket, number>>;
  lineComparison: { liqLine5dpCategoricalMismatchRows: number; hfCategoricalMismatchRows: number; liqLineDisagreeRows: number };
  inversion: InversionDiagnostic;
  /**
   * The justified thresholds (asserted at 100% by test/calibration.gate1.test.ts): wherever the committed inputs
   * determine an output (it does not move inside the row's rounding box), census_compat must reproduce it.
   */
  determined: {
    categoricalRows: number; categoricalMatch: number;
    closedRows: number; closedMatch: number;
    oneRepayRows: number; oneRepayMatch: number;
  };
  totals: {
    checks: TotalCheck[]; matched: number; mismatched: number; withinEnvelope: number; notReproducible: number; partial: number;
    explainedBy: Partial<Record<NonNullable<TotalCheck['explainedBy']>, number>>;
  };
  firstMismatches: Gate1Mismatch[];
  /** Every row with a categorical mismatch (all of them, not capped). */
  categoricalMismatches: Gate1Mismatch[];
  conclusion: string[];
}

export interface Gate1Result {
  report: Gate1Report;
  rows: Gate1Row[];
  /** Same order as rows. */
  inputs: CensusRowInput[];
}

export interface Gate1Options {
  files?: CensusFiles;
  /** Environment for the wallet-hash salt of the report's row keys (RCD_SALT; default process.env, else the dev salt). */
  env?: Record<string, string | undefined>;
  /** Write gate1-report.json and gate1-summary.md to outDir. Default false. */
  write?: boolean;
  outDir?: string;
  /** Compute rounding envelopes for totals (≈ 9 extra walks per row per sweep). Default true. */
  envelopes?: boolean;
  /** Restrict to rows (tests); totals are then not comparable and are skipped. */
  filter?: (row: EvidenceRow) => boolean;
}

function reasonText(m: Gate1Mismatch['fields'], line: Gate1Row['line'], missing: string[]): string {
  const parts: string[] = [];
  const causes = new Set(m.map((f) => f.cause));
  if (causes.has('missing_raw_input')) parts.push(`input below committed precision (${missing.join(', ')})`);
  if (causes.has('rounding_hf_6dp')) parts.push(`reproduced by moving healthFactor within its 6th decimal (line rel err ${line.relErr.toExponential(2)}${line.coupled ? ', coupled to D/C' : ''})`);
  if (causes.has('rounding_usd_cents')) parts.push('reproduced by moving debtUsd/collateralUsd within their cents');
  if (causes.has('rounding_price_6dp')) parts.push('reproduced by moving pLiqColl/pLiqDebt within their 6th decimal');
  if (causes.has('rounding_combined')) parts.push('reproduced only with several inputs moved within their rounding at once');
  if (causes.has('logic_difference')) parts.push('NOT reproduced anywhere in the committed-input rounding box: a logic difference');
  return parts.join('; ');
}

function tally(rows: Gate1Row[]): Record<Gate1Field, FieldTally> {
  const t = {} as Record<Gate1Field, FieldTally>;
  for (const f of GATE1_FIELDS) {
    const x: FieldTally = { matched: 0, mismatched: 0, byCause: {} };
    for (const r of rows) {
      const c = r.fields[f];
      if (c.match) x.matched++;
      else {
        x.mismatched++;
        const k = c.cause ?? 'logic_difference';
        x.byCause[k] = (x.byCause[k] ?? 0) + 1;
      }
    }
    t[f] = x;
  }
  return t;
}

/** Run gate 1 (tier = committed) over every evidence.json row. */
export function runGate1(opts: Gate1Options = {}): Gate1Result {
  const files = opts.files ?? loadCensus();
  const { salt, source: saltSource } = resolveSalt(opts.env ?? process.env);
  const cohort = opts.filter ? files.evidence.cohort.filter(opts.filter) : files.evidence.cohort;
  const rows: Gate1Row[] = [];
  const inputs: CensusRowInput[] = [];
  let liqLineCatBad = 0;
  for (const row of cohort) {
    const { check, input } = checkRow(row, files);
    rows.push(check);
    inputs.push(input);
    const alt = censusCompatRun(buildCensusInput(row, files.prices, { lineMode: 'liqLine' }));
    if (alt.outcome !== row.outcome || alt.closedAtIndex !== row.closedAtIndex || alt.breaches !== row.breaches ||
      alt.sales !== row.sales || alt.excluded !== row.excluded) liqLineCatBad++;
  }
  const inc = rows.filter((r) => r.includedPublished);
  const causes: Partial<Record<MismatchCause, number>> = {};
  const buckets: Partial<Record<SpecCauseBucket, number>> = {};
  for (const r of rows) for (const c of r.causes) {
    causes[c] = (causes[c] ?? 0) + 1;
    buckets[CAUSE_BUCKET[c]] = (buckets[CAUSE_BUCKET[c]] ?? 0) + 1;
  }
  const secondary = {} as Record<Gate1Secondary, { matched: number; mismatched: number }>;
  for (const s of GATE1_SECONDARY) {
    const m = rows.filter((r) => r.secondary[s].match).length;
    secondary[s] = { matched: m, mismatched: rows.length - m };
  }
  const mismatchOf = (r: Gate1Row): Gate1Mismatch => {
    const fields = GATE1_FIELDS.filter((f) => !r.fields[f].match).map((f) => {
      const c = r.fields[f];
      const cause = c.cause ?? 'logic_difference';
      return { field: f, published: c.published, ours: c.ours, ...(c.diff !== undefined ? { diff: +c.diff.toFixed(6) } : {}), cause, bucket: CAUSE_BUCKET[cause] };
    });
    return {
      key: reportKey(r.chain, r.user, salt), includedPublished: r.includedPublished, debtUsd: r.debtUsd, fields, line: r.line, missing: r.missing,
      reason: reasonText(fields, r.line, r.missing),
    };
  };
  const firstMismatches = rows.filter((r) => !r.strictPass).slice(0, REPORT_FIRST_MISMATCHES).map(mismatchOf);
  const categoricalMismatches = rows.filter((r) => GATE1_CATEGORICAL.some((f) => !r.fields[f].match)).map(mismatchOf);
  const usdOk = (r: Gate1Row, f: Gate1Usd) => {
    const c = r.fields[f];
    return c.match || Math.abs(c.diff as number) <= COMMITTED_USD_TOL + DETERMINED_USD_WIDTH;
  };
  const determined = {
    categoricalRows: rows.filter((r) => r.determined.categorical).length,
    categoricalMatch: rows.filter((r) => r.determined.categorical && GATE1_CATEGORICAL.every((f) => r.fields[f].match)).length,
    closedRows: rows.filter((r) => r.determined.closed).length,
    closedMatch: rows.filter((r) => r.determined.closed && usdOk(r, 'membraneClosedUsd')).length,
    oneRepayRows: rows.filter((r) => r.determined.oneRepay).length,
    oneRepayMatch: rows.filter((r) => r.determined.oneRepay && usdOk(r, 'membraneOneRepayUsd')).length,
  };

  const pairs = rows.map((r, i) => ({ row: cohort[i], input: inputs[i] }));
  const inversion = inversionDiagnostic(pairs);

  let totals: TotalCheck[] = [];
  if (!opts.filter) {
    const envelopes = opts.envelopes ?? true;
    const prep = prepareTotals(files, cohort, inputs, rows.map((r) => r.ours), envelopes);
    totals = buildTotalChecks(prep, rows.filter((r) => r.loggedFlip).length);
  }
  const reproduced = totals.filter((t) => t.status !== 'not_reproducible');
  const report: Gate1Report = {
    reportVersion: GATE1_REPORT_VERSION,
    walletKeys: { rule: GATE1_REPORT_KEY_RULE, salt: saltSource },
    gate: 'gate1',
    mechanism: 'census_compat',
    tier: GATE1_TIER,
    source: {
      repo: CENSUS_REPO, branch: CENSUS_BRANCH, commit: CENSUS_COMMIT, checkoutHead: files.commit,
      evidenceSha256: files.sha256.evidence, pricesSha256: files.sha256.prices,
    },
    rule: { categorical: GATE1_CATEGORICAL, usd: GATE1_USD, committedUsdTol: COMMITTED_USD_TOL, rawRelTol: RAW_REL_TOL, lineMode: 'hf' },
    reconstructible: {
      't0Index, t0Ts, collSymbol, debtSymbol': 'exact (published)',
      'series per symbol, collClass, priced': 'exact (census rule copied, build-evidence.ts:67-186,286-293)',
      'pLiqColl, pLiqDebt': '6 dp (stable legs exactly 1)',
      'collateralUsd, debtUsd': 'cents',
      line: 'healthFactor (6 dp) x snapshotDebtUsd / snapshotCollateralUsd; coupled to the walk D/C when not rebased',
      'raw pull (tier = raw)': 'not committed (OQ-14): no row can be checked at 1e-9 relative',
    },
    rows: {
      total: rows.length,
      includedPublished: inc.length,
      strictPass: rows.filter((r) => r.strictPass).length,
      verdictPass: rows.filter((r) => r.verdict === 'pass').length,
      verdictEnvelopePass: rows.filter((r) => r.verdictEnvelope === 'pass').length,
      loggedFlips: rows.filter((r) => r.loggedFlip).length,
      explained: rows.filter((r) => r.explained).length,
      logicDifference: rows.filter((r) => r.causes.includes('logic_difference')).length,
    },
    rowsIncluded: {
      total: inc.length,
      strictPass: inc.filter((r) => r.strictPass).length,
      verdictPass: inc.filter((r) => r.verdict === 'pass').length,
      verdictEnvelopePass: inc.filter((r) => r.verdictEnvelope === 'pass').length,
      categoricalAllMatch: inc.filter((r) => GATE1_CATEGORICAL.every((f) => r.fields[f].match)).length,
      usdAllMatch: inc.filter((r) => GATE1_USD.every((f) => r.fields[f].match)).length,
      explained: inc.filter((r) => r.explained).length,
      logicDifference: inc.filter((r) => r.causes.includes('logic_difference')).length,
    },
    fields: tally(rows),
    fieldsIncluded: tally(inc),
    secondary,
    causes,
    causeBuckets: buckets,
    lineComparison: {
      liqLine5dpCategoricalMismatchRows: liqLineCatBad,
      hfCategoricalMismatchRows: rows.filter((r) => GATE1_CATEGORICAL.some((f) => !r.fields[f].match)).length,
      liqLineDisagreeRows: rows.filter((r) => !r.line.agreesWithLiqLine).length,
    },
    inversion,
    determined,
    totals: {
      checks: totals,
      matched: reproduced.filter((t) => t.match).length,
      mismatched: reproduced.filter((t) => !t.match).length,
      withinEnvelope: reproduced.filter((t) => !t.match && t.withinEnvelope).length,
      notReproducible: totals.filter((t) => t.status === 'not_reproducible').length,
      partial: totals.filter((t) => t.status === 'partial').length,
      explainedBy: totals.reduce((m: Partial<Record<NonNullable<TotalCheck['explainedBy']>, number>>, t) => {
        const k = t.explainedBy ?? 'unexplained';
        m[k] = (m[k] ?? 0) + 1;
        return m;
      }, {}),
    },
    verdicts: {
      literal: { rowsPass: 0, rows: rows.length, totalsUnmatched: 0, gate: 'fail' },
      envelope: { rowsPass: 0, rows: rows.length, totalsUnexplained: 0, gate: 'fail' },
    },
    firstMismatches,
    categoricalMismatches,
    conclusion: [],
  };
  const lit = report.rows.verdictPass;
  const env = report.rows.verdictEnvelopePass;
  const totalsUnmatched = report.totals.mismatched;
  const totalsUnexplained = report.totals.explainedBy.unexplained ?? 0;
  report.verdicts = {
    literal: { rowsPass: lit, rows: rows.length, totalsUnmatched, gate: lit === rows.length && totalsUnmatched === 0 ? 'pass' : 'fail' },
    envelope: { rowsPass: env, rows: rows.length, totalsUnexplained, gate: env === rows.length && totalsUnexplained === 0 ? 'pass' : 'fail' },
  };
  report.conclusion = conclude(report);
  const result: Gate1Result = { report, rows, inputs };
  if (opts.write) writeGate1Report(result, opts.outDir ?? GATE1_OUT_DIR);
  return result;
}

function conclude(r: Gate1Report): string[] {
  const out: string[] = [];
  const logic = r.rows.logicDifference;
  out.push(logic === 0
    ? `No logic difference: every mismatch on all ${r.rows.total} rows is reproduced by the same code inside the row's committed-input rounding box.`
    : `${logic} rows carry a mismatch NOT explained by committed-input rounding (logic_difference) — investigate before using census_compat.`);
  const d = r.determined;
  out.push(`Where the committed inputs determine the output (no change inside the row's rounding box): categorical fields match on ${d.categoricalMatch}/${d.categoricalRows} rows, membraneClosedUsd on ${d.closedMatch}/${d.closedRows}, membraneOneRepayUsd on ${d.oneRepayMatch}/${d.oneRepayRows} (within ±${COMMITTED_USD_TOL} + the ≤ ${DETERMINED_USD_WIDTH} envelope).`);
  out.push(`Categorical fields (outcome, closedAtIndex, breaches, sales, excluded) match on ${r.rows.total - r.lineComparison.hfCategoricalMismatchRows}/${r.rows.total} rows (${r.rowsIncluded.categoricalAllMatch}/${r.rowsIncluded.total} of the census-included rows); the ${r.rows.loggedFlips} flips are rounding-caused and logged, not failed.`);
  out.push(`USD fields within ±${COMMITTED_USD_TOL}: ${r.rowsIncluded.usdAllMatch}/${r.rowsIncluded.total} included rows. The ±0.005 committed tolerance (spec §8.2) assumes only OUTPUTS are rounded; the INPUTS are too (healthFactor 6 dp moves B by ~4e-7, i.e. ~2e-6 x collateral in repay), so a cent match is unattainable from committed files on most rows above ~$2.5k collateral. Tier = raw (the owner's raw pull, inputs/oct10) is the only cent-level certification: gate1-raw-summary.md.`);
  if (r.inversion.rows > 0) {
    out.push(`Independent cent-scale check of the walk: with B recovered from the published one-repay, membraneClosedUsd of later sales matches within 1 cent on ${r.inversion.closedWithin1Cent}/${r.inversion.rows} rows and inside the propagated rounding envelope on ${r.inversion.closedWithinEnvelope}/${r.inversion.rows} (max |diff| $${r.inversion.maxAbsDiffUsd}); categorical fields match on ${r.inversion.categoricalMatch}/${r.inversion.rows}.`);
  }
  const e = r.totals.explainedBy;
  out.push(`Meta totals and sensitivity scalars: ${r.totals.checks.length - r.totals.notReproducible} recomputed, ${e.exact ?? 0} within tolerance, ${e.rounding ?? 0} inside the summed rounding envelope, ${(e.flips ?? 0) + (e.rounding_and_flips ?? 0)} explained by the logged rounding flips (with or without envelope), ${e.unexplained ?? 0} unexplained; ${r.totals.partial} partial (inputs heuristic or bounded), ${r.totals.notReproducible} not reproducible from committed files (wstETH market-feed sensitivity needs the round log; tier = raw reproduces it).`);
  const v = r.verdicts;
  out.push(`Literal verdict (±${COMMITTED_USD_TOL} USD of the published value, reported beside the envelope verdict): ${v.literal.rowsPass}/${v.literal.rows} rows pass (${r.rows.loggedFlips} by a logged rounding flip; ${r.rowsIncluded.verdictPass}/${r.rowsIncluded.total} census-included rows), ${v.literal.totalsUnmatched} reproducible totals outside tolerance: gate 1 at tier = ${r.tier} ${v.literal.gate === 'pass' ? 'PASSES' : 'does NOT pass'} on the literal rule.`);
  out.push(`Rounding-envelope verdict (each row's committed-input rounding box, ±${COMMITTED_USD_TOL} around it): ${v.envelope.rowsPass}/${v.envelope.rows} rows pass (${r.rowsIncluded.verdictEnvelopePass}/${r.rowsIncluded.total} census-included rows), ${v.envelope.totalsUnexplained} totals unexplained by rounding: gate 1 at tier = ${r.tier} ${v.envelope.gate === 'pass' ? 'PASSES' : 'does NOT pass'}. This is the spec's gate 1 rule at tier = committed (§8.2) and the census_compat hypotheses verdict (§7.1); each row's result also records its literal verdict.`);
  out.push(`liqLine (5 dp) as the line would flip categorical fields on ${r.lineComparison.liqLine5dpCategoricalMismatchRows} rows vs ${r.lineComparison.hfCategoricalMismatchRows} with the hf-derived line: the 5 dp LTV rounding is the dominant committed-file loss, and healthFactor x snapshot USD recovers it.`);
  return out;
}

// ------------------------------------------------------------------------------------------- writers

export function renderGate1Markdown(rep: Gate1Report): string {
  const L: string[] = [];
  L.push('# Gate 1 — census_compat vs the oct10 census (tier = committed)');
  L.push('');
  L.push(`Target: \`${rep.source.repo}\` \`${rep.source.branch}\` @ \`${rep.source.commit.slice(0, 8)}\`, \`public/data/oct10-2025/evidence.json\` (sha256 \`${rep.source.evidenceSha256.slice(0, 16)}…\`) with \`prices-1m.json\` (sha256 \`${rep.source.pricesSha256.slice(0, 16)}…\`). Spec: docs/RESEARCH-RECALL-COVERAGE-DATASET.md §8.2. Built by \`src/calibration/gate1.ts\`; full detail in \`gate1-report.json\`.`);
  L.push('');
  L.push('## Result');
  L.push('');
  for (const c of rep.conclusion) L.push(`- ${c}`);
  L.push('');
  L.push('## Per field (all rows / published-included rows)');
  L.push('');
  L.push('| Field | Matched (all) | Mismatched (all) | Matched (included) | Mismatched (included) | Causes (all) |');
  L.push('| --- | ---: | ---: | ---: | ---: | --- |');
  for (const f of GATE1_FIELDS) {
    const a = rep.fields[f], i = rep.fieldsIncluded[f];
    const causes = Object.entries(a.byCause).map(([k, v]) => `${k} ${v}`).join(', ') || '—';
    L.push(`| ${f} | ${a.matched} | ${a.mismatched} | ${i.matched} | ${i.mismatched} | ${causes} |`);
  }
  L.push('');
  L.push(`Rows: ${rep.rows.total} (${rep.rows.includedPublished} included by the census). Strict pass ${rep.rows.strictPass}; rounding-envelope verdict (the spec rule) pass ${rep.rows.verdictEnvelopePass}; literal verdict pass ${rep.rows.verdictPass}; explained by committed rounding ${rep.rows.explained}; logic difference ${rep.rows.logicDifference}.`);
  L.push('');
  L.push('| Verdict rule | Rows pass | Totals not matched / unexplained | Gate 1 |');
  L.push('| --- | ---: | ---: | --- |');
  L.push(`| rounding envelope (spec §8.2 rule at tier = committed; the hypotheses verdict) | ${rep.verdicts.envelope.rowsPass}/${rep.verdicts.envelope.rows} | ${rep.verdicts.envelope.totalsUnexplained} | ${rep.verdicts.envelope.gate} |`);
  L.push(`| literal ±${COMMITTED_USD_TOL} of the published value (reported beside it) | ${rep.verdicts.literal.rowsPass}/${rep.verdicts.literal.rows} | ${rep.verdicts.literal.totalsUnmatched} | ${rep.verdicts.literal.gate} |`);
  L.push('');
  L.push('Secondary walk outputs (not in the verdict): ' + GATE1_SECONDARY.map((s) => `${s} ${rep.secondary[s].matched}/${rep.secondary[s].matched + rep.secondary[s].mismatched}`).join(', ') + '.');
  L.push('');
  L.push('## Meta totals and sensitivity scalars');
  L.push('');
  L.push(`${rep.totals.matched} match within tolerance; ${rep.totals.mismatched} do not. Explained by: ` +
    Object.entries(rep.totals.explainedBy).map(([k, v]) => `${k} ${v}`).join(', ') +
    `. ${rep.totals.partial} partial, ${rep.totals.notReproducible} not reproducible from committed files.`);
  L.push('');
  L.push('`rounding` = inside the sum of the rows\' rounding envelopes; `flips` = the gap is exactly the rows whose ' +
    'classification flipped on rounding (a count within the number of logged flips, or a value that matches once the ' +
    'census\'s own row membership is used); `rounding_and_flips` = both.');
  L.push('');
  L.push('| Path | Published | Ours | Diff | Census-membership diff | Explained by | Status |');
  L.push('| --- | ---: | ---: | ---: | ---: | --- | --- |');
  for (const t of rep.totals.checks) {
    if (t.match && t.status === 'reproduced') continue;
    const pm = t.publishedMembership?.diff;
    L.push(`| ${t.path} | ${t.published ?? '—'} | ${t.ours ?? '—'} | ${t.diff === null ? '—' : +t.diff.toFixed(4)} | ${pm === undefined || pm === null ? '—' : +pm.toFixed(4)} | ${t.explainedBy ?? '—'} | ${t.status} |`);
  }
  L.push('');
  L.push('(Totals that match are omitted here; all are in the JSON, with their envelopes and notes.)');
  L.push('');
  L.push(`## Every categorical mismatch (${rep.categoricalMismatches.length})`);
  L.push('');
  L.push('| Row | Included | Debt USD | Fields | Cause | Reason |');
  L.push('| --- | --- | ---: | --- | --- | --- |');
  for (const m of rep.categoricalMismatches) {
    const fl = m.fields.map((f) => `${f.field} ${JSON.stringify(f.published)}→${JSON.stringify(typeof f.ours === 'number' ? +f.ours.toFixed(4) : f.ours)}`).join('; ');
    L.push(`| ${m.key.slice(0, 20)}… | ${m.includedPublished ? 'yes' : 'no'} | ${m.debtUsd} | ${fl} | ${[...new Set(m.fields.map((f) => f.cause))].join(', ')} | ${m.reason} |`);
  }
  L.push('');
  L.push(`## First ${rep.firstMismatches.length} mismatching rows (cohort order: largest debt first)`);
  L.push('');
  L.push('| Row | Included | Fields | Cause | Reason |');
  L.push('| --- | --- | --- | --- | --- |');
  for (const m of rep.firstMismatches) {
    const fl = m.fields.map((f) => `${f.field} ${JSON.stringify(f.published)}→${JSON.stringify(typeof f.ours === 'number' ? +f.ours.toFixed(4) : f.ours)}`).join('; ');
    const causes = [...new Set(m.fields.map((f) => f.cause))].join(', ');
    L.push(`| ${m.key.slice(0, 20)}… | ${m.includedPublished ? 'yes' : 'no'} | ${fl} | ${causes} | ${m.reason} |`);
  }
  L.push('');
  return L.join('\n');
}

export function writeGate1Report(result: Gate1Result, outDir: string = GATE1_OUT_DIR): { json: string; md: string } {
  mkdirSync(outDir, { recursive: true });
  const json = join(outDir, 'gate1-report.json');
  const md = join(outDir, 'gate1-summary.md');
  writeFileSync(json, JSON.stringify(result.report, null, 1) + '\n');
  writeFileSync(md, renderGate1Markdown(result.report));
  return { json, md };
}

// ------------------------------------------------------------------------------ hypotheses rows (spec §7.1)

/** A gate 1 `hypotheses` row: the shared row type (tier and the 'n/a' verdict are spec §7.1 columns). */
export type Gate1HypothesisRow = HypothesisRow;

/** The seven compared fields of spec §7.1 ("outcome, closedAtIndex, breaches, sales, excluded, membraneClosedUsd,
 *  membraneOneRepayUsd"), from a census engine output. */
export function comparedFields(o: Pick<CensusEngineOutput, 'outcome' | 'closedAtIndex' | 'breaches' | 'sales' | 'excluded' | 'closedUsd' | 'oneRepayUsd'>):
  Record<Gate1Field, FieldValue> {
  return {
    outcome: o.outcome ?? null, closedAtIndex: o.closedAtIndex, breaches: o.breaches ?? null, sales: o.sales,
    excluded: o.excluded ?? null, membraneClosedUsd: o.closedUsd, membraneOneRepayUsd: o.oneRepayUsd ?? null,
  };
}

export interface Gate1HypothesisOptions {
  /** The stored key of a census row (cell_key = `census:<key>`, hyp_id suffix). Default `<chain>:<user>`; pass a
   *  salted wallet hash for anything published (spec §7.1 privacy rule). */
  keyOf?: (chain: string, user: string) => string;
  /** Extra JSON merged into each `change = spec` row's result (e.g. the spec run's fees and window class). */
  specExtra?: (r: CensusRunRow) => Record<string, unknown>;
  /** Extra text appended to each `change = spec` row's notes. */
  specNotes?: (r: CensusRunRow) => string;
  /**
   * The tier of the `change = spec` rows mechanismCorrectionRows writes (spec §7.1): the tier of the inputs the runs were
   * built from. Default GATE1_TIER ('committed'); gate1Raw.ts passes 'raw' for runs on the owner's raw pull. It is also
   * the hyp_id prefix, so committed and raw rows of one census row never collide. The census_compat rows of this file
   * (censusCompatHypothesisRow, gate1HypothesisRows) are always GATE1_TIER: a Gate1Row is built from committed files.
   */
  tier?: HypothesisTier;
}

const defaultKey = (chain: string, user: string): string => `${chain}:${user}`;

/**
 * The `change = census_compat` row of one census row (spec §7.1): rung 0, cell_key census:<key>, result = the compared
 * fields (published, ours, match, cause) plus both verdicts as JSON, verdict = the spec §8.2 gate 1 rule at
 * tier = committed, the rounding envelope (pass | miss; spec §7.1 "at tier = committed, the rounding envelope, with the
 * literal ±0.005 verdict recorded in result"), tier = GATE1_TIER. Release 0.2.0 wrote the literal verdict here.
 */
export function censusCompatHypothesisRow(r: Gate1Row, ts: number, opts: Gate1HypothesisOptions = {}): Gate1HypothesisRow {
  const key = (opts.keyOf ?? defaultKey)(r.chain, r.user);
  const tier = GATE1_TIER;
  const fields: Record<string, unknown> = {};
  for (const f of GATE1_FIELDS) fields[f] = { published: r.fields[f].published, ours: r.fields[f].ours, match: r.fields[f].match, cause: r.fields[f].cause ?? null };
  const notes = r.strictPass
    ? 'strict match'
    : `mismatch causes: ${[...new Set(r.causes)].join(', ')}${r.loggedFlip ? ' (rounding flip logged, not failed)' : ''}`;
  return {
    hyp_id: `gate1:${tier}:census_compat:${key}`,
    ts,
    rung: 0,
    change: 'census_compat',
    cell_key: `census:${key}`,
    result: JSON.stringify({ fields, verdict_literal: r.verdict, verdict_envelope: r.verdictEnvelope }),
    verdict: r.verdictEnvelope,
    tier,
    notes: `${notes}; verdict = the rounding envelope (spec §8.2 at tier = committed); literal ±${COMMITTED_USD_TOL} verdict ${r.verdict}`,
  };
}

/**
 * The `change = spec` rows (spec §7.1, §8.2 mechanism correction): rung 0, cell_key census:<key>, result = the seven
 * compared fields from the mechanism = spec run, the same fields from census_compat on the same rebuilt input, and
 * their difference, as JSON; verdict = n/a (the difference is a result, not a gate failure); tier = GATE1_TIER.
 */
export function mechanismCorrectionRows(rows: readonly CensusRunRow[], ts: number, opts: Gate1HypothesisOptions & { change?: string } = {}):
  Gate1HypothesisRow[] {
  const change = opts.change ?? 'spec';
  const keyOf = opts.keyOf ?? defaultKey;
  const tier = opts.tier ?? GATE1_TIER;
  return rows.map((r) => {
    const key = keyOf(r.row.chain, r.row.user);
    const extra = opts.specExtra ? opts.specExtra(r) : {};
    return {
      hyp_id: `gate1:${tier}:${change}:${key}`,
      ts,
      rung: 0,
      change,
      cell_key: `census:${key}`,
      result: JSON.stringify({ ...extra, [change]: comparedFields(r.engine), census_compat: comparedFields(r.census), delta: r.delta }),
      verdict: 'n/a',
      tier,
      notes: 'mechanism correction (spec §8.2): a difference is a result, not a gate failure' + (opts.specNotes ? opts.specNotes(r) : ''),
    };
  });
}

/**
 * Gate 1 `hypotheses` rows (spec §7.1 "two hypotheses rows per census row, both with rung = 0, cell_key =
 * census:<chain>:<user> and the same tier"): for every census row of `result`, its census_compat row then its spec row
 * (from `spec`, the mechanism = spec run on the same rows, runCensusRows). Throws when a census row has no spec run.
 * `ts` is the run timestamp the caller records (no clock is read here).
 */
export function gate1HypothesisRows(result: Gate1Result, ts: number, spec: readonly CensusRunRow[],
  opts: Gate1HypothesisOptions = {}): Gate1HypothesisRow[] {
  const byKey = new Map<string, CensusRunRow>();
  for (const r of spec) byKey.set(censusKey(r.row), r);
  const out: Gate1HypothesisRow[] = [];
  for (const g of result.rows) {
    const sr = byKey.get(censusKey(g));
    if (!sr) throw new Error(`gate1HypothesisRows: census row ${g.key} has no mechanism = spec run`);
    out.push(censusCompatHypothesisRow(g, ts, opts), ...mechanismCorrectionRows([sr], ts, { ...opts, tier: GATE1_TIER }));
  }
  return out;
}

// ------------------------------------------------------------------------------ arbitrary engines (rung 0)

export interface CensusRunRow {
  key: string;
  row: EvidenceRow;
  input: CensusEngineInput;
  /** census_compat on the same rebuilt input (not the published row: both sides share the committed rounding). */
  census: CensusCompatResult;
  engine: CensusEngineOutput;
  /** engine − census. Null where the engine did not report the field. */
  delta: {
    closedUsd: number;
    sales: number;
    closedAtIndex: number | null;
    breaches: number | null;
    oneRepayUsd: number | null;
    outcomeChanged: boolean | null;
    excludedChanged: boolean | null;
  };
}

export interface CensusRunOptions {
  files?: CensusFiles;
  /** Default true: every cohort row. False: only rows the census includes. */
  includeExcluded?: boolean;
  filter?: (row: EvidenceRow) => boolean;
  inputOptions?: CensusInputOptions;
}

/**
 * Replay the census rows through an arbitrary engine (spec §8.2: 'Then run mechanism = spec with E = 0 on the same
 * rows. The per-row difference is the mechanism correction'). Each row is rebuilt once from the committed files and
 * handed to both census_compat and `engineFn`, so the delta isolates the mechanism, not the input rounding.
 */
export function runCensusRows(engineFn: CensusEngine, opts: CensusRunOptions = {}): CensusRunRow[] {
  const files = opts.files ?? loadCensus();
  const out: CensusRunRow[] = [];
  for (const row of files.evidence.cohort) {
    if (opts.includeExcluded === false && row.excluded) continue;
    if (opts.filter && !opts.filter(row)) continue;
    const input = toEngineInput(buildCensusInput(row, files.prices, opts.inputOptions));
    const census = censusCompatRun(input);
    const engine = engineFn(input);
    const opt = <T>(v: T | null | undefined): v is T => v !== null && v !== undefined;
    out.push({
      key: censusKey(row),
      row,
      input,
      census,
      engine,
      delta: {
        closedUsd: engine.closedUsd - census.closedUsd,
        sales: engine.sales - census.sales,
        closedAtIndex: engine.closedAtIndex !== null && census.closedAtIndex !== null ? engine.closedAtIndex - census.closedAtIndex : null,
        breaches: opt(engine.breaches) ? engine.breaches - census.breaches : null,
        oneRepayUsd: opt(engine.oneRepayUsd) ? engine.oneRepayUsd - census.oneRepayUsd : null,
        outcomeChanged: opt(engine.outcome) ? engine.outcome !== census.outcome : null,
        excludedChanged: opt(engine.excluded) ? engine.excluded !== census.excluded : null,
      },
    });
  }
  return out;
}

export interface CensusRunSummary {
  rows: number;
  /** Rows the census includes (census_compat excluded flag on the rebuilt input). */
  includedRows: number;
  /** Rows evidence.json itself includes (the published `excluded` flag), and the rows whose flag differs on the rebuilt input. */
  publishedIncludedRows: number;
  excludedFlagFlips: number;
  censusClosedUsd: number;
  engineClosedUsd: number;
  deltaClosedUsd: number;
  rowsClosedChanged: number;
  rowsFirstSaleMoved: number;
  rowsSoldOnlyByOne: number;
}

/** Totals over census-included rows (by census_compat's own excluded flag), for the mechanism-correction log. */
export function summarizeCensusRun(rows: CensusRunRow[]): CensusRunSummary {
  const inc = rows.filter((r) => !r.census.excluded);
  const c = sum(inc.map((r) => r.census.closedUsd));
  const e = sum(inc.map((r) => r.engine.closedUsd));
  return {
    rows: rows.length,
    includedRows: inc.length,
    publishedIncludedRows: rows.filter((r) => !r.row.excluded).length,
    excludedFlagFlips: rows.filter((r) => r.row.excluded !== r.census.excluded).length,
    censusClosedUsd: r2(c),
    engineClosedUsd: r2(e),
    deltaClosedUsd: r2(e - c),
    rowsClosedChanged: inc.filter((r) => Math.abs(r.delta.closedUsd) > COMMITTED_USD_TOL).length,
    rowsFirstSaleMoved: inc.filter((r) => r.engine.closedAtIndex !== r.census.closedAtIndex).length,
    rowsSoldOnlyByOne: inc.filter((r) => (r.engine.sales > 0) !== (r.census.sales > 0)).length,
  };
}

// ------------------------------------------------------------------------------------------------- CLI

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const res = runGate1();
  const { json, md } = writeGate1Report(res);
  for (const line of res.report.conclusion) console.log(line);
  console.log(`wrote ${json}\nwrote ${md}`);
}
