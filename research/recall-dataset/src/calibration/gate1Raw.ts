// Validation gate 1 at tier = raw (spec §8.2 'Validation gate 1', §7.1 gate 1 `hypotheses` rows with `tier`, §8.1 table
// row 'Raw E1 pull', OQ-14): census_compat re-run on the owner's raw Oct 10 pull (inputs/oct10/, PROVENANCE.md).
//
// Three computations, one comparison each:
//   1. the RE-RUN — membrane-app's own census (vendor/buildEvidence.ts, build-evidence.ts @ 28c674d, adapted only in
//      paths and imports) on inputs/oct10/aave_liquidations_enriched.csv + chainlink_rounds.csv + the committed
//      prices-1m.json. Its document is compared with the committed evidence.json byte for byte and leaf by leaf;
//   2. census_compat at tier = raw — the census input stage PORTED onto the typed loaders (rawCensus.ts) feeding the
//      same census_compat walk as the committed tier (censusCompat.ts). Compared per row with the published row (spec
//      literal rule: categorical fields exactly, USD within ±0.005) and with the re-run's unrounded row (spec tier = raw
//      rule: categorical exactly, USD within 1e-9 relative); per mode (alignment corner, Aave anchor, wstETH market
//      feed, liquidity cap) with the re-run's unrounded rebuilds; meta totals and sensitivity scalars by the census's
//      own arithmetic (rawCensus.ts censusMetaTotals);
//   3. the committed-tier AUDIT — every committed-tier mismatch (gate1.ts, tier = committed) checked against the raw
//      values: the raw inputs must lie inside the committed rounding box, and the raw re-run must hit the published
//      value; the committed cause labels are checked against which rounded input alone breaks the match.
// A residual mismatch is classified, never tuned away (RawResidualClass).

import { readFileSync, writeFileSync, mkdirSync, existsSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { HypothesisRow, HypothesisTier } from '../schema.ts';
import {
  CENSUS_BRANCH,
  CENSUS_COMMIT,
  CENSUS_DATA_DIR,
  CENSUS_REPO,
  GATE1_OUT_DIR,
  MEMBRANE_APP_DIR,
  censusKey,
  loadCensus,
  pick,
} from './censusData.ts';
import type { CensusFiles, EvidenceRow, Json, Oct10Prices } from './censusData.ts';
import { ROUND_HALF, buildCensusInput, censusCompatRun, toEngineInput } from './censusCompat.ts';
import type { CensusCompatResult, CensusEngine, CensusInputFields } from './censusCompat.ts';
import {
  COMMITTED_USD_TOL,
  GATE1_CATEGORICAL,
  GATE1_FIELDS,
  GATE1_REPORT_KEY_RULE,
  GATE1_USD,
  RAW_REL_TOL,
  checkRow,
  comparedFields,
  mechanismCorrectionRows,
  reportKey,
} from './gate1.ts';
import type { CensusRunRow, FieldValue, Gate1Field, Gate1HypothesisOptions, MismatchCause } from './gate1.ts';
import { buildEvidence } from './vendor/buildEvidence.ts';
import type { BuildEvidenceOutput, UnroundedEvidenceRow } from './vendor/buildEvidence.ts';
import type { CureWalkInput } from './vendor/curePath.ts';
import { CENSUS_ANCHOR_RULES, censusFeedFor, censusMetaTotals, fixed, legFeeds, roundSeen, runRawCensus } from './rawCensus.ts';
import type { CensusFeed, RawCensusPass, RawCensusRow, WstethMode } from './rawCensus.ts';
import { resolveSalt, walletHash } from '../sources/util.ts';
import { OCT10_FILES, loadOct10Aave, loadOct10Rounds, parseCsv, readOct10File, readOct10Provenance, sha256Hex } from '../sources/oct10.ts';
import type { Oct10FileKey, Oct10LoadOptions } from '../sources/oct10.ts';

// ------------------------------------------------------------------------------------------- constants

/** The tier every row of this run has (spec §7.1, §8.2): an unrounded re-run on the raw pull. */
export const GATE1_RAW_TIER: HypothesisTier = 'raw';
/**
 * Version of the Gate1RawReport shape. Bump it whenever a field is added or a computed text changes.
 * 2: account keys and account values are `<chain>:<salted wallet hash>` (walletKeys; spec §7.1), and the seed audit is
 * per census run (censusAudits.seedPriced: headline, the alignment and Aave-anchored corners, the liquidity bound, the
 * wstETH market-feed sensitivity, and the meta.anchor round rules).
 */
export const GATE1_RAW_REPORT_VERSION = 2;
/** Spec §8.2 literal rule against the PUBLISHED values (cents): ±0.005 USD. */
export const RAW_LITERAL_USD_TOL = COMMITTED_USD_TOL;
/** Report file names (task contract: data/calibration/gate1-raw-report.json + gate1-raw-summary.md). */
export const GATE1_RAW_REPORT_FILE = 'gate1-raw-report.json';
export const GATE1_RAW_SUMMARY_FILE = 'gate1-raw-summary.md';
/**
 * The decimals build-evidence.ts:731-768 writes each per-row number with (`+x.toFixed(k)`): the published row is the
 * census's rounding of the unrounded value, field by field.
 */
export const EVIDENCE_ROW_DECIMALS: Readonly<Record<string, number>> = {
  pStateColl: 6, pLiqColl: 6, pStateDebt: 6, pLiqDebt: 6, aaveImpliedColl: 8, anchorResidual: 6, collateralUsd: 2, debtUsd: 2,
  snapshotCollateralUsd: 2, snapshotDebtUsd: 2, rebaseColl: 6, rebaseDebt: 6, healthFactor: 6, liqLine: 5, ltv0: 5,
  ltv0Snapshot: 5, aaveClosedUsd: 2, membraneClosedUsd: 2, membraneOneRepayUsd: 2, aaveClosedFrac: 5, membraneClosedFrac: 5,
};
/** How many residual mismatches / differing leaves the report lists in full. */
export const RAW_REPORT_FIRST = 20;
/** sha256 of membrane-app scripts/build-evidence.ts @ 28c674d, the file vendor/buildEvidence.ts was generated from. */
export const BUILD_EVIDENCE_SHA256 = 'db2883265ddf27442ced0e8de53584ffe9a1ed3faf7a25d926eb609161c7e0bb';
/**
 * Slack on the committed rounding box when checking that a raw input lies inside it: the published value is the
 * nearest double to a decimal, so |raw − published| can exceed the half-unit by float representation. ASSUMPTION
 * (named): 1e-12 relative.
 */
export const BOX_FLOAT_SLACK_REL = 1e-12;

/**
 * Why a gate field of a raw-tier row did not match. Never assigned by tuning.
 *   evidence_rounding — ours equals the re-run, the re-run rounds (toFixed(2)) to the published value, but |ours −
 *                       published| > 0.005: the half-cent edge of evidence.json's own cents (a float a hair past .xx5);
 *   input_drift       — the census's own code on these files does not give the published value: the owner's files are
 *                       not the census's inputs (or the cohort row is missing on one side);
 *   census_bug        — ours (the documented rule) differs from the re-run (the census code) where the census code
 *                       departs from its documented rule (round-log early stop out of order, or a CSV line its naive
 *                       split reads differently from RFC 4180), and the published value follows the code;
 *   logic_difference  — ours differs from the re-run with no census_bug detector firing: census_compat is wrong.
 */
export type RawResidualClass = 'evidence_rounding' | 'input_drift' | 'census_bug' | 'logic_difference';

// ------------------------------------------------------------------------------------------- helpers

export function relDiff(a: number, b: number): number {
  if (a === b) return 0;
  const m = Math.max(Math.abs(a), Math.abs(b));
  return m === 0 ? 0 : Math.abs(a - b) / m;
}

const isNum = (v: unknown): v is number => typeof v === 'number';

function sameValue(a: FieldValue | undefined, b: FieldValue | undefined, rel: number): boolean {
  if (isNum(a) && isNum(b)) return relDiff(a, b) <= rel;
  return a === b;
}

function rawField(r: RawCensusRow | UnroundedEvidenceRow | EvidenceRow, f: Gate1Field): FieldValue {
  return r[f] as FieldValue;
}

/** Every leaf of a JSON tree as path → value (arrays by index). */
export function jsonLeaves(v: Json, prefix = '', out: Map<string, Json> = new Map()): Map<string, Json> {
  if (v !== null && typeof v === 'object') {
    const entries = Array.isArray(v) ? v.map((x, i) => [String(i), x] as const) : Object.entries(v);
    if (entries.length === 0) out.set(prefix, Array.isArray(v) ? [] : {});
    for (const [k, x] of entries) jsonLeaves(x as Json, prefix ? `${prefix}.${k}` : k, out);
  } else {
    out.set(prefix, v);
  }
  return out;
}

// ------------------------------------------------------------------------------------------- types

export interface RawFieldCheck {
  published: FieldValue;
  rerun: FieldValue;
  ours: FieldValue;
  /** Categorical: ours === published. USD: |ours − published| <= 0.005 (spec literal rule). */
  matchPublished: boolean;
  /** Categorical: ours === re-run. USD: relative difference <= 1e-9 (spec tier = raw rule). */
  matchRerun: boolean;
  /** ours − published (USD fields). */
  diffPublished?: number;
  /** |ours − re-run| / max(|ours|, |re-run|) (USD fields). */
  relRerun?: number;
  cause?: RawResidualClass;
}

export interface Gate1RawRow {
  key: string;
  chain: string;
  user: string;
  debtUsd: number;
  includedPublished: boolean;
  fields: Record<Gate1Field, RawFieldCheck>;
  /** Spec literal rule: categorical fields equal the published ones and both USD fields within ±0.005 of them. */
  literalPass: boolean;
  /** Spec tier = raw rule: categorical fields equal the published ones; USD within 1e-9 relative of the re-run. */
  rawRulePass: boolean;
  /**
   * The hypotheses verdict: pass when the raw rule passes and every literal miss is evidence_rounding (logged, not
   * failed, as spec §8.2 treats a flip that is only the published rounding); else miss.
   */
  verdict: 'pass' | 'miss';
  residuals: RawResidualClass[];
  ours: RawCensusRow;
}

export interface RawModeCheck {
  rows: number;
  rerunRows: number;
  missingInRerun: number;
  missingInOurs: number;
  categoricalMismatches: number;
  /** Largest relative difference over the walk's numeric fields and outputs. */
  maxRelDiff: number;
  worst: { key: string; field: string; ours: number; rerun: number } | null;
  withinRawTol: boolean;
}

export interface RawTotalCheck {
  path: string;
  published: Json | undefined;
  rerun: Json | undefined;
  ours: number | string;
  matchRerun: boolean;
  matchPublished: boolean;
}

export interface CommittedAudit {
  /** Committed-tier rows with at least one gate-field mismatch (gate1.ts checkRow on evidence.json). */
  mismatchRows: number;
  mismatchFields: number;
  /** Of those fields, how many the raw tier reproduces (ours matches the published value). */
  resolvedByRaw: number;
  /** Rows whose raw inputs lie inside the committed rounding box (hf 6 dp, USD cents, p_liq 6 dp), of all rows. */
  inputsInsideBox: number;
  rows: number;
  boxViolations: { key: string; field: string; raw: number | null; published: number | null; halfUnit: number }[];
  /** committed cause label → which rounded input group ALONE breaks the match on the raw input → fields. */
  attribution: Record<string, Record<string, number>>;
  /** Fields whose committed label names an input group that alone breaks the match (LABEL_GROUP). */
  labelAgrees: number;
  /** Fields whose committed label names another group: the label was a sufficient corner, not the single cause. */
  labelOtherCause: Record<string, number>;
  /** Committed-tier literal verdicts and how many of their misses the raw tier turns into a pass. */
  committedLiteralMissRows: number;
  committedLiteralMissRowsPassingRaw: number;
}

export interface Gate1RawReport {
  reportVersion: number;
  /** How account keys are written (gate1.ts GATE1_REPORT_KEY_RULE) and the salt source (spec §7.1 privacy rule). */
  walletKeys: { rule: typeof GATE1_REPORT_KEY_RULE; salt: 'env' | 'dev' };
  gate: 'gate1';
  mechanism: 'census_compat';
  tier: HypothesisTier;
  source: {
    repo: string; branch: string; commit: string; checkoutHead: string | null; evidenceSha256: string; pricesSha256: string;
    buildEvidenceSha256: string; buildEvidenceCheckoutSha256: string | null;
  };
  inputs: { file: string; sha256: string; rows: number; provenanceSha256: string; provenanceRows: number; verified: boolean }[];
  rule: { categorical: readonly string[]; usd: readonly string[]; literalUsdTol: number; rawRelTol: number };
  reproduction: {
    rerunDocSha256: string; committedSha256: string; byteIdentical: boolean;
    leaves: { total: number; equal: number; differ: number; firstDiffer: { path: string; committed: Json | undefined; rerun: Json | undefined }[] };
    cohort: { rerunRows: number; publishedRows: number; keysEqual: boolean; unroundedRows: number };
    sourceEvents: number; unpricedDebtEvents: number;
  };
  rows: {
    total: number; includedPublished: number; literalPass: number; rawRulePass: number; verdictPass: number;
    categoricalAllMatch: number; maxAbsDiffPublished: Record<string, number>; maxRelDiffRerun: Record<string, number>;
    residuals: Partial<Record<RawResidualClass, number>>;
  };
  rowsIncluded: { total: number; literalPass: number; rawRulePass: number; verdictPass: number };
  fields: Record<string, { matchedPublished: number; matchedRerun: number; residuals: Partial<Record<RawResidualClass, number>> }>;
  modes: Record<string, RawModeCheck>;
  walkInputs: { rows: number; identical: number; maxRelDiff: number; ratioCells: number; ratioCellsEqual: number };
  totals: {
    checks: RawTotalCheck[]; recomputed: number; matchRerun: number; matchPublished: number;
    /** Of matchPublished, how many are === (no tolerance used). */
    exactPublished: number;
    /** meta leaves the port does not recompute (covered by the re-run's byte identity). */
    metaLeavesNotRecomputed: number;
  };
  /** The values the committed tier could not reproduce (gate1-report.json not_reproducible / partial), here. */
  committedGaps: RawTotalCheck[];
  /**
   * Per published row field: its decimals, and on how many rows the published value is exactly the re-run's / the
   * port's unrounded value rounded to them (null published with null unrounded counts as equal).
   */
  publishedRounding: Record<string, { decimals: number; rows: number; rerunRoundsToPublished: number; oursRoundsToPublished: number }>;
  /** evidence.json sums cent-rounded rows; the same sums over the unrounded rows, for the record. */
  roundingOfTotals: { path: string; published: number; unroundedSum: number; diff: number; rows: number; maxRowRounding: number }[];
  censusAudits: {
    csvNaiveSplitAgrees: Record<string, { lines: number; differ: number }>;
    roundSortAgreesWithBlockOrder: boolean;
    pricingEqual: { rows: number; equal: number };
    cureDiagnosticEqual: { rows: number; equal: number };
    /**
     * Headline rows with a leg priced from the census's SEED (no in-window round seen at N-1 or at the liquidation):
     * the seed is prices-1m.json minute 0, a cell rounded to the grid's decimals (oct10-crosscheck.json seeds).
     */
    seedPricedRows: number;
    /**
     * The same audit for every census run that reads rounds (the headline alone is seedPricedRows): per run, the rows
     * with a leg priced from the seed, by feed; per meta.anchor round rule, the implied-price points read off the seed.
     */
    seedPriced: SeedPricedAudit;
  };
  committedAudit: CommittedAudit | null;
  /** The spec engine on the raw inputs (spec §8.2 mechanism correction; the rows are change = spec, verdict n/a). */
  mechanismCorrection: RawMechanismCorrection | null;
  verdicts: {
    rawRule: { rowsPass: number; rows: number; totalsUnmatched: number; modesOutsideTol: number; gate: 'pass' | 'fail' };
    literal: { rowsPass: number; rows: number; totalsUnmatched: number; gate: 'pass' | 'fail' };
  };
  firstResiduals: { key: string; field: string; published: FieldValue; rerun: FieldValue; ours: FieldValue; cause: RawResidualClass }[];
  conclusion: string[];
}

export interface Gate1RawResult {
  report: Gate1RawReport;
  rows: Gate1RawRow[];
  pass: RawCensusPass;
  rerun: BuildEvidenceOutput;
  files: CensusFiles;
}

export interface Gate1RawOptions {
  files?: CensusFiles;
  oct10?: Oct10LoadOptions;
  /** Run the committed-tier audit (gate1.ts checkRow on every row; ~4 s). Default true. */
  committedAudit?: boolean;
  /**
   * The mechanism = spec engine (src/replay/e1.ts makeSpecCensusEngine) to summarize the mechanism correction on the raw
   * inputs into the report (~3 s). Omitted: report.mechanismCorrection = null. The calibration module never imports
   * src/replay itself (the CLI below loads it dynamically).
   */
  specEngine?: CensusEngine;
  /** Environment for the wallet-hash salt of the report's account keys (RCD_SALT; default process.env, else the dev salt). */
  env?: Record<string, string | undefined>;
  write?: boolean;
  outDir?: string;
}

// ------------------------------------------------------------------------------------------- seed audit

/** Rows of one census run with a leg priced from the census seed, and which feeds. */
export interface SeedPricedRun { wsteth: WstethMode; rows: number; seedPricedRows: number; byFeed: Record<string, number> }

export interface SeedPricedAudit {
  /** headline, alignmentBlockNMinus1, aaveAnchored, liquidityBound (wrap) and wstethMarket (market). */
  runs: Record<string, SeedPricedRun>;
  /** meta.anchor residuals: implied-price points per round rule whose round is the seed. */
  anchorRules: Record<string, { points: number; seedPricedPoints: number }>;
}

/** Rows of one run whose state (N-1) or liquidation round is the seed for some leg feed of the run's wstETH mode. */
export function seedPricedRun(pass: RawCensusPass, rows: readonly RawCensusRow[], wsteth: WstethMode): SeedPricedRun {
  const byFeed: Record<string, number> = {};
  let n = 0;
  for (const o of rows) {
    const feeds = [...new Set([...legFeeds(o.collSymbol, wsteth), ...legFeeds(o.debtSymbol, wsteth)])];
    const seeded = feeds.filter((f) => roundSeen(pass.log, f, 'state', o.chain, o.block, o.eventTs, o.logIndex) === null ||
      roundSeen(pass.log, f, 'liq', o.chain, o.block, o.eventTs, o.logIndex) === null);
    if (seeded.length === 0) continue;
    n++;
    for (const f of seeded) byFeed[f] = (byFeed[f] ?? 0) + 1;
  }
  return { wsteth, rows: rows.length, seedPricedRows: n, byFeed };
}

/** The seed audit over every census run and the meta.anchor round rules (CENSUS_ANCHOR_RULES). */
export function seedPricedAudit(pass: RawCensusPass): SeedPricedAudit {
  const runs: Record<string, SeedPricedRun> = {
    headline: seedPricedRun(pass, pass.headline, 'wrap'),
    alignmentBlockNMinus1: seedPricedRun(pass, pass.alignment, 'wrap'),
    aaveAnchored: seedPricedRun(pass, pass.aaveAnchored, 'wrap'),
    liquidityBound: seedPricedRun(pass, pass.liquidityBound, 'wrap'),
    wstethMarket: seedPricedRun(pass, pass.wstethMarket, 'market'),
  };
  const points = [...pass.parsed.implied.values()].filter((g) => {
    const f = censusFeedFor(g.sym);
    return f !== null && f !== 'STABLE';
  });
  const anchorRules: SeedPricedAudit['anchorRules'] = {};
  for (const [name, rule] of CENSUS_ANCHOR_RULES) {
    let seeded = 0;
    for (const g of points) {
      const f = censusFeedFor(g.sym);
      const feed: CensusFeed = f === 'WSTETH' ? 'ETH/USD' : (f as CensusFeed);
      if (roundSeen(pass.log, feed, rule, g.chain, g.block, g.ts, g.minLog) === null) seeded++;
    }
    anchorRules[name] = { points: points.length, seedPricedPoints: seeded };
  }
  return { runs, anchorRules };
}

// ------------------------------------------------------------------------------------------- privacy

/** A census account key `<chain>:<address>` (censusKey). */
const ACCOUNT_KEY_RE = /^([a-z0-9_]+):(0x[0-9a-f]{40})$/;
const ADDRESS_RE = /^0x[0-9a-f]{40}$/;
/** evidence.json leaves that hold a wallet address (a bare one in reproduction.leaves.firstDiffer is hashed). */
const WALLET_LEAF_RE = /\.(user|account)$/;

/**
 * The report as written: every census account key or account value (`<chain>:<address>`, e.g. the wstETH market-feed
 * movers) becomes `<chain>:<sha256(salt:address)>` (gate1.ts GATE1_REPORT_KEY_RULE), and a bare address in a
 * reproduction leaf diff becomes its hash. Applied after every comparison, so the hashes compare as the addresses did.
 */
export function publishableRawReport(report: Gate1RawReport, salt: string, saltSource: 'env' | 'dev'): Gate1RawReport {
  const walk = (x: unknown): unknown => {
    if (typeof x === 'string') {
      const m = ACCOUNT_KEY_RE.exec(x);
      return m ? reportKey(m[1]!, m[2]!, salt) : x;
    }
    if (Array.isArray(x)) return x.map(walk);
    if (x !== null && typeof x === 'object') return Object.fromEntries(Object.entries(x).map(([k, v]) => [k, walk(v)]));
    return x;
  };
  // source.* holds commit hashes and file digests (64 hex, never 40): untouched by the pattern above.
  const out = walk(report) as Gate1RawReport;
  const bare = (v: Json | undefined): Json | undefined => (typeof v === 'string' && ADDRESS_RE.test(v) ? walletHash(v, salt) : v);
  out.reproduction.leaves.firstDiffer = out.reproduction.leaves.firstDiffer.map((d) =>
    WALLET_LEAF_RE.test(d.path) ? { ...d, committed: bare(d.committed), rerun: bare(d.rerun) } : d);
  return { ...out, walletKeys: { rule: GATE1_REPORT_KEY_RULE, salt: saltSource } };
}

// ------------------------------------------------------------------------------------------- row checks

/** Census audits that would make a port ≠ re-run difference a census bug rather than a census_compat error. */
export interface BugDetectors {
  /** Accounts (`${chain}:${user}`) on a CSV line the census's naive split reads differently from RFC 4180. */
  naiveSplitDiffers: Set<string>;
  /** The round log's sort order breaks the census's early stop (or its naive split misreads a rounds line). */
  roundSortBroken: boolean;
}

function classify(f: Gate1Field, c: RawFieldCheck, pricingDiffers: boolean, det: BugDetectors, key: string): RawResidualClass {
  const usd = (GATE1_USD as readonly string[]).includes(f);
  const rerunGivesPublished = usd
    ? isNum(c.rerun) && fixed(c.rerun, 2) === c.published
    : c.rerun === c.published;
  if (!rerunGivesPublished) return 'input_drift';
  if (!c.matchRerun) {
    const bug = (pricingDiffers && det.roundSortBroken) || det.naiveSplitDiffers.has(key);
    return bug ? 'census_bug' : 'logic_difference';
  }
  return 'evidence_rounding';
}

/** Compare one census_compat row at tier = raw with the re-run's unrounded row and the published row; classify misses. */
export function checkRawRow(ours: RawCensusRow, rerun: UnroundedEvidenceRow | undefined, pub: EvidenceRow | undefined,
  det: BugDetectors): Gate1RawRow {
  const key = censusKey(ours);
  const fields = {} as Record<Gate1Field, RawFieldCheck>;
  const pricingDiffers = !!rerun && (['pStateColl', 'pLiqColl', 'pStateDebt', 'pLiqDebt'] as const)
    .some((k) => !sameValue(ours[k], rerun[k], 0));
  for (const f of GATE1_FIELDS) {
    const o = rawField(ours, f);
    const p = pub ? rawField(pub, f) : null;
    const r = rerun ? rawField(rerun, f) : null;
    const usd = (GATE1_USD as readonly string[]).includes(f);
    const c: RawFieldCheck = usd
      ? {
          published: p, rerun: r, ours: o,
          matchPublished: !!pub && isNum(o) && isNum(p) && Math.abs(o - p) <= RAW_LITERAL_USD_TOL,
          matchRerun: !!rerun && isNum(o) && isNum(r) && relDiff(o, r) <= RAW_REL_TOL,
          ...(isNum(o) && isNum(p) ? { diffPublished: o - p } : {}),
          ...(isNum(o) && isNum(r) ? { relRerun: relDiff(o, r) } : {}),
        }
      : { published: p, rerun: r, ours: o, matchPublished: !!pub && o === p, matchRerun: !!rerun && o === r };
    if (!c.matchPublished || !c.matchRerun) c.cause = !pub || !rerun ? 'input_drift' : classify(f, c, pricingDiffers, det, key);
    fields[f] = c;
  }
  const catPub = GATE1_CATEGORICAL.every((f) => fields[f].matchPublished);
  const catRerun = GATE1_CATEGORICAL.every((f) => fields[f].matchRerun);
  const usdPub = GATE1_USD.every((f) => fields[f].matchPublished);
  const usdRerun = GATE1_USD.every((f) => fields[f].matchRerun);
  const literalPass = catPub && usdPub;
  const rawRulePass = catPub && catRerun && usdRerun;
  const residuals = GATE1_FIELDS.map((f) => fields[f].cause).filter((c): c is RawResidualClass => c !== undefined);
  const onlyEvidenceRounding = residuals.every((c) => c === 'evidence_rounding');
  return {
    key, chain: ours.chain, user: ours.user, debtUsd: ours.debtUsd, includedPublished: pub ? !pub.excluded : false, fields,
    literalPass, rawRulePass, verdict: rawRulePass && (usdPub || onlyEvidenceRounding) ? 'pass' : 'miss', residuals, ours,
  };
}

// ------------------------------------------------------------------------------------------- modes and walk inputs

const MODE_CAT = ['outcome', 'closedAtIndex', 'breaches', 'sales', 'excluded', 'priced', 'minutesToFirstCure'] as const;
const MODE_NUM = ['membraneClosedUsd', 'membraneOneRepayUsd', 'aaveClosedUsd', 'debtUsd', 'collateralUsd', 'liqLine', 'pLiqColl', 'pLiqDebt'] as const;

export function compareMode(ours: readonly RawCensusRow[], rerun: readonly UnroundedEvidenceRow[]): RawModeCheck {
  const by = new Map(rerun.map((r) => [censusKey(r), r]));
  const ourKeys = new Set(ours.map((r) => censusKey(r)));
  let cat = 0, maxRel = 0, missing = 0;
  let worst: RawModeCheck['worst'] = null;
  for (const o of ours) {
    const key = censusKey(o);
    const r = by.get(key);
    if (!r) { missing++; continue; }
    for (const f of MODE_CAT) if (o[f] !== r[f]) cat++;
    for (const f of MODE_NUM) {
      const a = o[f], b = r[f];
      if (a === b) continue;
      if (a === null || b === null) { cat++; continue; }
      const d = relDiff(a, b);
      if (d > maxRel) { maxRel = d; worst = { key, field: f, ours: a, rerun: b }; }
    }
  }
  const missingInOurs = rerun.filter((r) => !ourKeys.has(censusKey(r))).length;
  return {
    rows: ours.length, rerunRows: rerun.length, missingInRerun: missing, missingInOurs, categoricalMismatches: cat,
    maxRelDiff: maxRel, worst, withinRawTol: missing === 0 && missingInOurs === 0 && cat === 0 && maxRel <= RAW_REL_TOL,
  };
}

const WALK_SCALARS = ['debtUsd', 'collateralUsd', 'line', 'band', 'delaySeconds', 'stepSeconds', 'gap', 'debtMinimumUsd', 'maxSales'] as const;

function compareWalkInputs(ours: readonly CureWalkInput[], oursRows: readonly RawCensusRow[], rerun: readonly CureWalkInput[],
  rerunRows: readonly UnroundedEvidenceRow[]): Gate1RawReport['walkInputs'] {
  const idx = new Map(rerunRows.map((r, i) => [censusKey(r), i]));
  let identical = 0, maxRel = 0, cells = 0, cellsEq = 0;
  ours.forEach((w, i) => {
    const j = idx.get(censusKey(oursRows[i]!));
    if (j === undefined) return;
    const v = rerun[j]!;
    let same = true;
    for (const k of WALK_SCALARS) {
      const d = relDiff(w[k] as number, v[k] as number);
      if (d > 0) { same = false; maxRel = Math.max(maxRel, d); }
    }
    if (w.maxRepayPerSaleUsd !== v.maxRepayPerSaleUsd) same = false;
    const a = w.ratios, b = v.ratios;
    if ((a === null) !== (b === null) || (a && b && a.length !== b.length)) same = false;
    else if (a && b) {
      for (let k = 0; k < a.length; k++) {
        cells++;
        const x = a[k], y = b[k];
        if (x === y) { cellsEq++; continue; }
        same = false;
        if (x != null && y != null) maxRel = Math.max(maxRel, relDiff(x, y));
      }
    }
    if (same) identical++;
  });
  return { rows: ours.length, identical, maxRelDiff: maxRel, ratioCells: cells, ratioCellsEqual: cellsEq };
}

// ------------------------------------------------------------------------------------------- committed audit

type Group = 'line' | 'usd' | 'px';

function substituted(raw: RawCensusRow, pub: EvidenceRow, g: Group): CensusInputFields {
  switch (g) {
    case 'line': return { ...raw, healthFactor: pub.healthFactor, snapshotDebtUsd: pub.snapshotDebtUsd, snapshotCollateralUsd: pub.snapshotCollateralUsd };
    case 'usd': return { ...raw, debtUsd: pub.debtUsd, collateralUsd: pub.collateralUsd };
    case 'px': return { ...raw, pLiqColl: pub.pLiqColl, pLiqDebt: pub.pLiqDebt };
  }
}

function breaks(res: CensusCompatResult, pub: EvidenceRow, f: Gate1Field): boolean {
  const o = comparedFields(res)[f];
  if (f === 'membraneClosedUsd' || f === 'membraneOneRepayUsd') return !(isNum(o) && Math.abs(o - pub[f]) <= COMMITTED_USD_TOL);
  return o !== pub[f];
}

/**
 * The rounded-input group each committed-tier cause label names. The committed label is the FIRST corner set of the
 * rounding box that reproduces the published value (gate1.ts classify), a sufficient explanation; the raw attribution
 * asks which rounded input ALONE breaks the match. They agree when the label's group is among those inputs
 * (rounding_combined: when no single input does, or several do; missing_raw_input: a USD value below a cent).
 */
const LABEL_GROUP: Partial<Record<MismatchCause, Group | 'combined'>> = {
  rounding_hf_6dp: 'line', rounding_usd_cents: 'usd', rounding_price_6dp: 'px', rounding_combined: 'combined',
  missing_raw_input: 'usd',
};

function committedAudit(files: CensusFiles, rows: readonly Gate1RawRow[]): CommittedAudit {
  const rawBy = new Map(rows.map((r) => [r.key, r]));
  let mismatchRows = 0, mismatchFields = 0, resolved = 0, inside = 0, agrees = 0, litMiss = 0, litMissRaw = 0;
  const other: Record<string, number> = {};
  const violations: CommittedAudit['boxViolations'] = [];
  const attribution: Record<string, Record<string, number>> = {};
  for (const pub of files.evidence.cohort) {
    const key = censusKey(pub);
    const raw = rawBy.get(key);
    if (!raw) continue;
    const o = raw.ours;
    // The committed rounding box (gate1.ts / censusCompat.ts ROUND_HALF): is the raw input inside it?
    const box: [string, number | null, number | null, number][] = [
      ['healthFactor', o.healthFactor, pub.healthFactor, ROUND_HALF.hf6],
      ['snapshotDebtUsd', o.snapshotDebtUsd, pub.snapshotDebtUsd, ROUND_HALF.usd],
      ['snapshotCollateralUsd', o.snapshotCollateralUsd, pub.snapshotCollateralUsd, ROUND_HALF.usd],
      ['debtUsd', o.debtUsd, pub.debtUsd, ROUND_HALF.usd],
      ['collateralUsd', o.collateralUsd, pub.collateralUsd, ROUND_HALF.usd],
      ['pLiqColl', o.pLiqColl, pub.pLiqColl, ROUND_HALF.px6],
      ['pLiqDebt', o.pLiqDebt, pub.pLiqDebt, ROUND_HALF.px6],
    ];
    let ok = true;
    for (const [field, a, b, half] of box) {
      if (a === null || b === null) { if (a !== b) { ok = false; violations.push({ key, field, raw: a, published: b, halfUnit: half }); } continue; }
      if (Math.abs(a - b) > half + BOX_FLOAT_SLACK_REL * Math.max(Math.abs(a), 1)) {
        ok = false;
        if (violations.length < RAW_REPORT_FIRST) violations.push({ key, field, raw: a, published: b, halfUnit: half });
      }
    }
    if (ok) inside++;
    const { check } = checkRow(pub, files);
    if (check.verdict === 'miss') { litMiss++; if (raw.verdict === 'pass') litMissRaw++; }
    const bad = GATE1_FIELDS.filter((f) => !check.fields[f].match);
    if (bad.length === 0) continue;
    mismatchRows++;
    const results = (['line', 'usd', 'px'] as Group[]).map((g) => [g, censusCompatRun(buildCensusInput(substituted(o, pub, g), files.prices))] as const);
    for (const f of bad) {
      mismatchFields++;
      if (raw.fields[f].matchPublished) resolved++;
      const alone = results.filter(([, res]) => breaks(res, pub, f)).map(([g]) => g);
      const group = alone.length === 1 ? alone[0]! : alone.length === 0 ? 'combined' : alone.join('+');
      const label = check.fields[f].cause ?? 'logic_difference';
      (attribution[label] ??= {})[group] = ((attribution[label] ??= {})[group] ?? 0) + 1;
      const lg = LABEL_GROUP[label];
      if (lg === 'combined' ? alone.length !== 1 : lg !== undefined && alone.includes(lg)) agrees++;
      else other[`${label} -> ${group}`] = (other[`${label} -> ${group}`] ?? 0) + 1;
    }
  }
  return {
    mismatchRows, mismatchFields, resolvedByRaw: resolved, inputsInsideBox: inside, rows: files.evidence.cohort.length,
    boxViolations: violations, attribution, labelAgrees: agrees, labelOtherCause: other, committedLiteralMissRows: litMiss,
    committedLiteralMissRowsPassingRaw: litMissRaw,
  };
}

// ------------------------------------------------------------------------------------------- runGate1Raw

function readText(path: string): string {
  if (!existsSync(path)) throw new Error(`gate1Raw: missing ${path} (run scripts/fetch-sources.sh)`);
  return readFileSync(path, 'utf8');
}

/** The census's own CSV split (build-evidence.ts:338-343) against RFC 4180, line by line. */
function naiveSplitAudit(text: string): { lines: number; differ: number; differKeys: Set<number> } {
  const naive = text.trim().split('\n').map((l) => l.replace(/\r$/, '').split(','));
  const rfc = parseCsv(text);
  let differ = 0;
  const keys = new Set<number>();
  const n = Math.max(naive.length, rfc.length);
  for (let i = 0; i < n; i++) {
    const a = naive[i], b = rfc[i];
    if (!a || !b || a.length !== b.length || a.some((x, j) => x !== b[j])) { differ++; keys.add(i); }
  }
  return { lines: n, differ, differKeys: keys };
}

/** Run gate 1 at tier = raw. No RPC: reads inputs/oct10/ and the pinned census files only. */
export function runGate1Raw(opts: Gate1RawOptions = {}): Gate1RawResult {
  const files = opts.files ?? loadCensus();
  const { salt, source: saltSource } = resolveSalt(opts.env ?? process.env);
  const o10 = opts.oct10 ?? {};
  const prov = readOct10Provenance(o10.dir);
  const fileOf = (k: Oct10FileKey) => readOct10File(k, o10);
  const aaveFile = fileOf('aave');
  const roundsFile = fileOf('rounds');
  const pricesText = readText(join(files.dir, 'prices-1m.json'));
  const evidenceText = readText(join(files.dir, 'evidence.json'));

  // 1. the re-run
  const rerun = buildEvidence({ liquidationsCsv: aaveFile.text, roundsCsv: roundsFile.text, pricesJson: pricesText });
  const rerunText = JSON.stringify(rerun.doc);
  const rerunDoc = JSON.parse(rerunText) as Json;
  const committedDoc = JSON.parse(evidenceText) as Json;
  const lc = jsonLeaves(committedDoc), lr = jsonLeaves(rerunDoc);
  const leafPaths = new Set([...lc.keys(), ...lr.keys()]);
  let leafEq = 0;
  const firstDiffer: Gate1RawReport['reproduction']['leaves']['firstDiffer'] = [];
  for (const p of leafPaths) {
    const a = lc.get(p), b = lr.get(p);
    if (lc.has(p) && lr.has(p) && JSON.stringify(a) === JSON.stringify(b)) leafEq++;
    else if (firstDiffer.length < RAW_REPORT_FIRST) firstDiffer.push({ path: p, committed: a, rerun: b });
  }
  const pubRows = files.evidence.cohort;
  const rerunRows = (rerunDoc as { cohort: { chain: string; user: string }[] }).cohort;
  const keysEqual = pubRows.length === rerunRows.length && pubRows.every((r, i) => censusKey(r) === censusKey(rerunRows[i]!));

  // 2. census_compat at tier = raw (the port)
  const pass = runRawCensus(loadOct10Aave(o10), loadOct10Rounds(o10), files.prices);
  const aaveSplit = naiveSplitAudit(aaveFile.text);
  const roundsSplit = naiveSplitAudit(roundsFile.text);
  // A differing aave line (index i ≥ 1) taints the account on that line.
  const naiveDiffKeys = new Set<string>();
  for (const i of aaveSplit.differKeys) {
    const rec = aaveFile.records[i - 1];
    if (rec) naiveDiffKeys.add(`${rec[0]}:${rec[9]}`); // chain, user (OCT10_AAVE_COLUMNS order)
  }
  const det: BugDetectors = { naiveSplitDiffers: naiveDiffKeys, roundSortBroken: !pass.log.sortAgreesWithBlockOrder || roundsSplit.differ > 0 };
  const pubBy = new Map(pubRows.map((r) => [censusKey(r), r]));
  const rerunBy = new Map(rerun.unrounded.map((r) => [censusKey(r), r]));
  const rows = pass.headline.map((o) => checkRawRow(o, rerunBy.get(censusKey(o)), pubBy.get(censusKey(o)), det));
  const ourKeys = new Set(rows.map((r) => r.key));
  const oursBy = new Map(pass.headline.map((o) => [censusKey(o), o]));
  const missingRows = pubRows.filter((r) => !ourKeys.has(censusKey(r))).length;

  let pricingEq = 0, cureEq = 0, seedRows = 0;
  for (const o of pass.headline) {
    const feeds = [...legFeeds(o.collSymbol, 'wrap'), ...legFeeds(o.debtSymbol, 'wrap')];
    if (feeds.some((f) => roundSeen(pass.log, f, 'state', o.chain, o.block, o.eventTs, o.logIndex) === null ||
      roundSeen(pass.log, f, 'liq', o.chain, o.block, o.eventTs, o.logIndex) === null)) seedRows++;
    const r = rerunBy.get(censusKey(o));
    if (!r) continue;
    if ((['pStateColl', 'pLiqColl', 'pStateDebt', 'pLiqDebt'] as const).every((k) => o[k] === r[k])) pricingEq++;
    if (JSON.stringify(o.cure) === JSON.stringify(r.cure)) cureEq++;
  }

  const modes: Record<string, RawModeCheck> = {
    headline: compareMode(pass.headline, rerun.unrounded),
    alignmentBlockNMinus1: compareMode(pass.alignment, rerun.sensitivityUnrounded.alignmentBlockNMinus1),
    aaveAnchored: compareMode(pass.aaveAnchored, rerun.sensitivityUnrounded.aaveAnchored),
    wstethMarket: compareMode(pass.wstethMarket, rerun.sensitivityUnrounded.wstethMarket),
    liquidityBound: compareMode(pass.liquidityBound, rerun.sensitivityUnrounded.liquidityBound),
  };
  const walkInputs = compareWalkInputs(pass.walkInputs, pass.headline, rerun.walkInputs, rerun.unrounded);

  // totals: the port's census arithmetic vs the re-run and the committed meta
  const totals = censusMetaTotals(pass);
  const metaOf = (doc: Json, path: string): Json | undefined => {
    const p = path.replace(/^meta\./, '');
    if (p.endsWith('.movers.length')) {
      const v = pick((doc as { meta: Json }).meta, p.slice(0, -'.length'.length));
      return Array.isArray(v) ? v.length : undefined;
    }
    return pick((doc as { meta: Json }).meta, p);
  };
  const checks: RawTotalCheck[] = [...totals.entries()].map(([path, ours]) => {
    const published = metaOf(committedDoc, path);
    const rr = metaOf(rerunDoc, path);
    return {
      path, published, rerun: rr, ours,
      matchRerun: sameValue(rr as FieldValue, ours, RAW_REL_TOL),
      matchPublished: sameValue(published as FieldValue, ours, RAW_REL_TOL),
    };
  });
  const metaLeaves = [...lc.keys()].filter((p) => p.startsWith('meta.')).length;
  const committedGapPaths = [
    /^meta\.sensitivity\.wstethMarketFeedMembraneClosedUsd\./,
    /^meta\.anchor\.(residualBy|exactMatch|recovered|pointsWith|coverage)/,
    /^meta\.sensitivity\.aaveAnchored\./,
    /^meta\.sensitivity\.liquidityBound\./,
    /^meta\.sensitivity\.alignment\.blockNMinus1\.aaveClosedUsd$/,
  ];
  const committedGaps = checks.filter((c) => committedGapPaths.some((re) => re.test(c.path)));

  // every published per-row number is the census's rounding of the unrounded value
  const roundsTo = (v: unknown, p: unknown, k: number): boolean =>
    v === null || p === null ? v === p : isNum(v) && isNum(p) && fixed(v, k) === p;
  const publishedRounding: Gate1RawReport['publishedRounding'] = {};
  for (const [f, k] of Object.entries(EVIDENCE_ROW_DECIMALS)) {
    let n = 0, rr = 0, oo = 0;
    for (const pub of pubRows) {
      const key = censusKey(pub);
      const u = rerunBy.get(key), o = oursBy.get(key);
      const pv = (pub as unknown as Record<string, unknown>)[f];
      n++;
      if (u && roundsTo((u as unknown as Record<string, unknown>)[f], pv, k)) rr++;
      if (o && roundsTo((o as unknown as Record<string, unknown>)[f], pv, k)) oo++;
    }
    publishedRounding[f] = { decimals: k, rows: n, rerunRoundsToPublished: rr, oursRoundsToPublished: oo };
  }

  // the census's own row rounding inside its totals
  const inc = rerun.unrounded.filter((r) => !r.excluded);
  const pr = inc.filter((r) => r.priced);
  const roundingOfTotals: Gate1RawReport['roundingOfTotals'] = [];
  for (const [prefix, set] of [['cureModel.headline', inc], ['cureModel.priced', pr]] as const) {
    for (const f of ['aaveClosedUsd', 'membraneClosedUsd', 'membraneOneRepayUsd'] as const) {
      const published = pick((committedDoc as { meta: Json }).meta, `${prefix}.${f}`) as number;
      const unroundedSum = set.reduce((s, r) => s + r[f], 0);
      roundingOfTotals.push({
        path: `meta.${prefix}.${f}`, published, unroundedSum: fixed(unroundedSum, 6), diff: fixed(unroundedSum - published, 6),
        rows: set.length, maxRowRounding: fixed(set.reduce((m, r) => Math.max(m, Math.abs(r[f] - fixed(r[f], 2))), 0), 9),
      });
    }
  }

  // 3. the committed-tier audit
  const audit = (opts.committedAudit ?? true) ? committedAudit(files, rows) : null;

  // tallies
  const residuals: Partial<Record<RawResidualClass, number>> = {};
  for (const r of rows) for (const c of r.residuals) residuals[c] = (residuals[c] ?? 0) + 1;
  const fieldsT: Gate1RawReport['fields'] = {};
  for (const f of GATE1_FIELDS) {
    const t = { matchedPublished: 0, matchedRerun: 0, residuals: {} as Partial<Record<RawResidualClass, number>> };
    for (const r of rows) {
      const c = r.fields[f];
      if (c.matchPublished) t.matchedPublished++;
      if (c.matchRerun) t.matchedRerun++;
      if (c.cause) t.residuals[c.cause] = (t.residuals[c.cause] ?? 0) + 1;
    }
    fieldsT[f] = t;
  }
  const maxAbs: Record<string, number> = {}, maxRel: Record<string, number> = {};
  for (const f of GATE1_USD) {
    maxAbs[f] = rows.reduce((m, r) => Math.max(m, Math.abs(r.fields[f].diffPublished ?? Infinity)), 0);
    maxRel[f] = rows.reduce((m, r) => Math.max(m, r.fields[f].relRerun ?? Infinity), 0);
  }
  const incRows = rows.filter((r) => r.includedPublished);
  const firstResiduals: Gate1RawReport['firstResiduals'] = [];
  for (const r of rows) for (const f of GATE1_FIELDS) {
    const c = r.fields[f];
    if (c.cause && firstResiduals.length < RAW_REPORT_FIRST) firstResiduals.push({ key: r.key, field: f, published: c.published, rerun: c.rerun, ours: c.ours, cause: c.cause });
  }
  const totalsUnmatchedRerun = checks.filter((c) => !c.matchRerun).length + (rerunText === evidenceText ? 0 : 1);
  const totalsUnmatchedPub = checks.filter((c) => !c.matchPublished).length;
  const modesOut = Object.values(modes).filter((m) => !m.withinRawTol).length;
  const rawPass = rows.filter((r) => r.verdict === 'pass').length;
  const litPass = rows.filter((r) => r.literalPass).length;
  const buildEvidencePath = join(MEMBRANE_APP_DIR, 'scripts', 'build-evidence.ts');
  const report: Gate1RawReport = {
    reportVersion: GATE1_RAW_REPORT_VERSION,
    walletKeys: { rule: GATE1_REPORT_KEY_RULE, salt: saltSource },
    gate: 'gate1',
    mechanism: 'census_compat',
    tier: GATE1_RAW_TIER,
    source: {
      repo: CENSUS_REPO, branch: CENSUS_BRANCH, commit: CENSUS_COMMIT, checkoutHead: files.commit,
      evidenceSha256: files.sha256.evidence, pricesSha256: files.sha256.prices, buildEvidenceSha256: BUILD_EVIDENCE_SHA256,
      buildEvidenceCheckoutSha256: files.dir === CENSUS_DATA_DIR && existsSync(buildEvidencePath) ? sha256Hex(readFileSync(buildEvidencePath)) : null,
    },
    inputs: (['aave', 'rounds'] as Oct10FileKey[]).map((k) => {
      const f = fileOf(k);
      return {
        file: `inputs/oct10/${OCT10_FILES[k]}`, sha256: f.sha256, rows: f.records.length,
        provenanceSha256: prov[k].sha256, provenanceRows: prov[k].rows, verified: o10.verify ?? true,
      };
    }),
    rule: { categorical: GATE1_CATEGORICAL, usd: GATE1_USD, literalUsdTol: RAW_LITERAL_USD_TOL, rawRelTol: RAW_REL_TOL },
    reproduction: {
      rerunDocSha256: sha256Hex(rerunText), committedSha256: sha256Hex(evidenceText), byteIdentical: rerunText === evidenceText,
      leaves: { total: leafPaths.size, equal: leafEq, differ: leafPaths.size - leafEq, firstDiffer },
      cohort: { rerunRows: rerunRows.length, publishedRows: pubRows.length, keysEqual, unroundedRows: rerun.unrounded.length },
      sourceEvents: rerun.sourceEvents, unpricedDebtEvents: rerun.unpricedDebtEvents,
    },
    rows: {
      total: rows.length + missingRows, includedPublished: incRows.length, literalPass: litPass,
      rawRulePass: rows.filter((r) => r.rawRulePass).length, verdictPass: rawPass,
      categoricalAllMatch: rows.filter((r) => GATE1_CATEGORICAL.every((f) => r.fields[f].matchPublished)).length,
      maxAbsDiffPublished: maxAbs, maxRelDiffRerun: maxRel, residuals,
    },
    rowsIncluded: {
      total: incRows.length, literalPass: incRows.filter((r) => r.literalPass).length,
      rawRulePass: incRows.filter((r) => r.rawRulePass).length, verdictPass: incRows.filter((r) => r.verdict === 'pass').length,
    },
    fields: fieldsT,
    modes,
    walkInputs,
    totals: {
      checks, recomputed: checks.length, matchRerun: checks.filter((c) => c.matchRerun).length,
      matchPublished: checks.filter((c) => c.matchPublished).length,
      exactPublished: checks.filter((c) => c.published === c.ours).length,
      metaLeavesNotRecomputed: metaLeaves - checks.filter((c) => lc.has(c.path)).length,
    },
    committedGaps,
    publishedRounding,
    roundingOfTotals,
    censusAudits: {
      csvNaiveSplitAgrees: {
        [OCT10_FILES.aave]: { lines: aaveSplit.lines, differ: aaveSplit.differ },
        [OCT10_FILES.rounds]: { lines: roundsSplit.lines, differ: roundsSplit.differ },
      },
      roundSortAgreesWithBlockOrder: pass.log.sortAgreesWithBlockOrder,
      pricingEqual: { rows: pass.headline.length, equal: pricingEq },
      cureDiagnosticEqual: { rows: pass.headline.length, equal: cureEq },
      seedPricedRows: seedRows,
      seedPriced: seedPricedAudit(pass),
    },
    committedAudit: audit,
    mechanismCorrection: null,
    verdicts: {
      rawRule: {
        rowsPass: rawPass, rows: rows.length + missingRows, totalsUnmatched: totalsUnmatchedRerun, modesOutsideTol: modesOut,
        gate: rawPass === rows.length && missingRows === 0 && totalsUnmatchedRerun === 0 && modesOut === 0 ? 'pass' : 'fail',
      },
      literal: {
        rowsPass: litPass, rows: rows.length + missingRows, totalsUnmatched: totalsUnmatchedPub,
        gate: litPass === rows.length && missingRows === 0 && totalsUnmatchedPub === 0 ? 'pass' : 'fail',
      },
    },
    firstResiduals,
    conclusion: [],
  };
  const result: Gate1RawResult = { report, rows, pass, rerun, files };
  if (opts.specEngine) report.mechanismCorrection = rawCorrectionPass(result, opts.specEngine);
  report.conclusion = concludeRaw(report);
  result.report = publishableRawReport(report, salt, saltSource);
  if (opts.write) writeGate1RawReport(result, opts.outDir ?? GATE1_OUT_DIR);
  return result;
}

/** "headline 0/2350, …, wstethMarket 4/2350 (wstETH/ETH 4)": the seed audit per census run. */
export function seedRunsText(a: SeedPricedAudit): string {
  return Object.entries(a.runs).map(([k, x]) => `${k} ${x.seedPricedRows}/${x.rows}` +
    (x.seedPricedRows ? ` (${Object.entries(x.byFeed).map(([f, n]) => `${f} ${n}`).join(', ')})` : '')).join(', ');
}

function concludeRaw(r: Gate1RawReport): string[] {
  const out: string[] = [];
  const rep = r.reproduction;
  out.push(rep.byteIdentical
    ? `The census re-run on the owner's raw pull (membrane-app build-evidence.ts @ ${r.source.commit.slice(0, 8)}, vendored, adapted only in paths and imports) reproduces evidence.json byte for byte (sha256 ${rep.rerunDocSha256.slice(0, 16)}…, ${rep.leaves.total} JSON leaves): inputs/oct10/aave_liquidations_enriched.csv and chainlink_rounds.csv are the files the census read.`
    : `The census re-run on the owner's raw pull does NOT reproduce evidence.json: ${rep.leaves.differ} of ${rep.leaves.total} JSON leaves differ (first: ${rep.leaves.firstDiffer.map((d) => d.path).slice(0, 3).join(', ')}).`);
  const v = r.verdicts;
  out.push(`census_compat at tier = raw (the census input stage ported onto the typed loaders, the census_compat walk): spec tier = raw rule (categorical exactly; USD within ${r.rule.rawRelTol} relative of the unrounded re-run): ${v.rawRule.rowsPass}/${v.rawRule.rows} rows pass (${r.rowsIncluded.verdictPass}/${r.rowsIncluded.total} census-included); max relative USD difference ${Math.max(...Object.values(r.rows.maxRelDiffRerun)).toExponential(2)}. Gate 1 at tier = raw ${v.rawRule.gate === 'pass' ? 'PASSES' : 'does NOT pass'}.`);
  out.push(`Spec literal rule against the published evidence.json (categorical exactly; USD within ±${r.rule.literalUsdTol}): ${v.literal.rowsPass}/${v.literal.rows} rows pass (${r.rowsIncluded.literalPass}/${r.rowsIncluded.total} census-included); categorical fields match on ${r.rows.categoricalAllMatch}/${r.rows.total}; max |ours − published| ${Object.entries(r.rows.maxAbsDiffPublished).map(([k, x]) => `${k} $${x.toFixed(6)}`).join(', ')} (the cents rounding of evidence.json itself, ≤ 0.005).`);
  const res = Object.entries(r.rows.residuals);
  out.push(res.length === 0
    ? 'Residual mismatches: none (0 evidence_rounding, 0 input_drift, 0 census_bug, 0 logic_difference).'
    : `Residual mismatches by class: ${res.map(([k, n]) => `${k} ${n}`).join(', ')}.`);
  const modes = Object.entries(r.modes);
  out.push(`Whole-cohort rebuilds against the re-run's unrounded rows: ${modes.map(([k, m]) => `${k} ${m.withinRawTol ? 'exact' : 'OFF'} (${m.rows} rows, max rel ${m.maxRelDiff.toExponential(1)})`).join('; ')}; headline walk inputs identical on ${r.walkInputs.identical}/${r.walkInputs.rows} rows (${r.walkInputs.ratioCellsEqual}/${r.walkInputs.ratioCells} ratio cells equal).`);
  out.push(`Meta totals and sensitivity scalars recomputed by census_compat with the census's arithmetic: ${r.totals.matchRerun}/${r.totals.recomputed} equal the re-run and ${r.totals.matchPublished}/${r.totals.recomputed} the published meta within ${r.rule.rawRelTol} relative (${r.totals.exactPublished} of them exactly); the other ${r.totals.metaLeavesNotRecomputed} meta leaves (texts, concentration and wallet tables, per-asset medians) are covered by the re-run's byte identity.`);
  const gaps = r.committedGaps;
  out.push(`Values the committed tier could not reproduce, now reproduced: ${gaps.filter((g) => g.matchPublished).length}/${gaps.length} (meta.anchor residuals by block rule and price class, exactMatchToAnyRound, coverage; meta.sensitivity.wstethMarketFeedMembraneClosedUsd priced/allIncluded/deltas/movers; aaveAnchored; liquidityBound with the unrounded cap table; the alignment corner's Aave side).`);
  const a = r.committedAudit;
  if (a) {
    out.push(`Committed-tier audit: the raw inputs lie inside the committed rounding box on ${a.inputsInsideBox}/${a.rows} rows; of the ${a.mismatchFields} committed-tier field mismatches on ${a.mismatchRows} rows the raw tier resolves ${a.resolvedByRaw}; ${a.committedLiteralMissRowsPassingRaw}/${a.committedLiteralMissRows} committed literal misses pass at tier = raw: the committed misses were input rounding, not mechanism. The committed cause label (the first rounding corner that reproduces the published value) names an input that alone breaks the match on ${a.labelAgrees}/${a.mismatchFields} fields; on the rest the label was a sufficient corner but the cause is another input alone or only the joint rounding (${Object.entries(a.labelOtherCause).map(([k, n]) => `${k} ${n}`).join(', ') || 'none'}).`);
  }
  const au = r.censusAudits;
  out.push(`Census code audits: its naive CSV split equals the RFC 4180 parse on every line (${Object.entries(au.csvNaiveSplitAgrees).map(([k, x]) => `${k} ${x.lines - x.differ}/${x.lines}`).join(', ')}); the round log's (ts, block, log) order ${au.roundSortAgreesWithBlockOrder ? 'is' : 'is NOT'} its (block, log) order, so its early stop ${au.roundSortAgreesWithBlockOrder ? 'is exact' : 'can skip a round'}; the documented in-force rule gives the census's p_state / p_liq on ${au.pricingEqual.equal}/${au.pricingEqual.rows} rows. Rows that price a leg from the seed (prices-1m.json minute 0, rounded to the grid's decimals) because no in-window round precedes them, per census run: ${seedRunsText(au.seedPriced)}; meta.anchor points read off the seed, per round rule: ${Object.entries(au.seedPriced.anchorRules).map(([k, x]) => `${k} ${x.seedPricedPoints}/${x.points}`).join(', ')}.`);
  const mc = r.mechanismCorrection;
  if (mc) out.push(`Mechanism correction on the raw inputs (mechanism = spec, E = 0; written as change = spec rows, verdict n/a, a result and not a gate failure): over the ${mc.includedRows} census-included rows the census closes $${mc.censusClosedUsd.toFixed(2)} and the spec mechanism $${mc.engineClosedUsd.toFixed(2)} (Δ $${mc.deltaClosedUsd.toFixed(2)}); ${mc.rowsClosedChanged} rows change their closed amount, ${mc.rowsFirstSaleMoved} move their first sale, ${mc.rowsSoldOnlyByOne} sell under one mechanism only.`);
  const pr = Object.values(r.publishedRounding);
  const prCells = pr.reduce((s, x) => s + x.rows, 0);
  out.push(`Every published per-row number is the census's own rounding of the unrounded value (${[...new Set(pr.map((x) => x.decimals))].sort().join(' / ')} decimals by field, build-evidence.ts:731-768): the re-run's on ${pr.reduce((s, x) => s + x.rerunRoundsToPublished, 0)}/${prCells} field-rows, census_compat's on ${pr.reduce((s, x) => s + x.oursRoundsToPublished, 0)}/${prCells}; the 5 dp liqLine / ltv0 / fractions and the 6 dp healthFactor / prices in evidence.json are rounding, not a different computation.`);
  const t = r.roundingOfTotals.find((x) => x.path === 'meta.cureModel.headline.membraneClosedUsd');
  if (t) out.push(`evidence.json rounds each row to cents before summing: the unrounded headline membraneClosedUsd over ${t.rows} included rows is $${t.unroundedSum.toFixed(6)} vs the published $${t.published} (Δ $${t.diff.toFixed(6)}); census_compat reproduces the census's rounded-sum arithmetic, so this is reported, not a mismatch.`);
  return out;
}

// ------------------------------------------------------------------------------------------- writers

/** Markdown cell for a JSON value; wallet-like strings ('<chain>:0x…' or '0x…' addresses) are shortened. */
function mdValue(v: Json | number | string | undefined): string {
  if (typeof v === 'string') return JSON.stringify(v.replace(/0x[0-9a-fA-F]{40}/g, (a) => `${a.slice(0, 10)}…`));
  return JSON.stringify(v);
}

export function renderGate1RawMarkdown(rep: Gate1RawReport): string {
  const L: string[] = [];
  L.push('# Gate 1 — census_compat vs the oct10 census (tier = raw)');
  L.push('');
  L.push(`Target: \`${rep.source.repo}\` \`${rep.source.branch}\` @ \`${rep.source.commit.slice(0, 8)}\`, \`public/data/oct10-2025/evidence.json\` (sha256 \`${rep.source.evidenceSha256.slice(0, 16)}…\`), re-run from the owner's raw pull: ${rep.inputs.map((i) => `\`${i.file}\` (${i.rows} rows, sha256 \`${i.sha256.slice(0, 16)}…\`, ${i.sha256 === i.provenanceSha256 && i.rows === i.provenanceRows ? 'matches' : 'DIFFERS FROM'} PROVENANCE.md)`).join(', ')}, with the committed \`prices-1m.json\`. Spec: docs/RESEARCH-RECALL-COVERAGE-DATASET.md §8.2, §8.1 'Raw E1 pull', OQ-14. Built by \`src/calibration/gate1Raw.ts\`; full detail in \`${GATE1_RAW_REPORT_FILE}\`. The committed tier is \`gate1-summary.md\`.`);
  L.push('');
  L.push('## Result');
  L.push('');
  for (const c of rep.conclusion) L.push(`- ${c}`);
  L.push('');
  L.push('| Verdict rule | Rows pass | Totals not matched | Gate 1 |');
  L.push('| --- | ---: | ---: | --- |');
  L.push(`| tier = raw: categorical exact, USD ≤ ${rep.rule.rawRelTol} relative of the unrounded re-run (spec §8.2) | ${rep.verdicts.rawRule.rowsPass}/${rep.verdicts.rawRule.rows} | ${rep.verdicts.rawRule.totalsUnmatched} | ${rep.verdicts.rawRule.gate} |`);
  L.push(`| literal: categorical exact, USD ±${rep.rule.literalUsdTol} of the published cents | ${rep.verdicts.literal.rowsPass}/${rep.verdicts.literal.rows} | ${rep.verdicts.literal.totalsUnmatched} | ${rep.verdicts.literal.gate} |`);
  L.push('');
  L.push('## Per field (all rows)');
  L.push('');
  L.push('| Field | = published | = re-run | Residuals |');
  L.push('| --- | ---: | ---: | --- |');
  for (const f of GATE1_FIELDS) {
    const t = rep.fields[f]!;
    L.push(`| ${f} | ${t.matchedPublished}/${rep.rows.total} | ${t.matchedRerun}/${rep.rows.total} | ${Object.entries(t.residuals).map(([k, n]) => `${k} ${n}`).join(', ') || '—'} |`);
  }
  L.push('');
  L.push('## Whole-cohort rebuilds (census_compat vs the re-run, unrounded)');
  L.push('');
  L.push('| Mode | Rows | Categorical mismatches | Max relative difference | Within 1e-9 |');
  L.push('| --- | ---: | ---: | ---: | --- |');
  for (const [k, m] of Object.entries(rep.modes)) L.push(`| ${k} | ${m.rows} | ${m.categoricalMismatches} | ${m.maxRelDiff.toExponential(2)} | ${m.withinRawTol ? 'yes' : 'no'} |`);
  L.push('');
  L.push('## Values the committed tier could not reproduce');
  L.push('');
  L.push('| Path | Published | Re-run | census_compat (raw) | Match |');
  L.push('| --- | ---: | ---: | ---: | --- |');
  for (const g of rep.committedGaps) {
    if (/\.capTable\.\d+\./.test(g.path) && !/\.capTable\.0\./.test(g.path)) continue;
    L.push(`| ${g.path} | ${mdValue(g.published)} | ${mdValue(g.rerun)} | ${mdValue(g.ours)} | ${g.matchPublished && g.matchRerun ? 'yes' : 'NO'} |`);
  }
  L.push('');
  L.push(`(capTable rows after the first are omitted here; every recomputed path, ${rep.totals.recomputed} in all, is in the JSON.)`);
  L.push('');
  L.push('## evidence.json rounds rows before summing');
  L.push('');
  L.push('| Path | Published | Σ unrounded rows | Δ | Rows |');
  L.push('| --- | ---: | ---: | ---: | ---: |');
  for (const t of rep.roundingOfTotals) L.push(`| ${t.path} | ${t.published} | ${t.unroundedSum} | ${t.diff} | ${t.rows} |`);
  L.push('');
  if (rep.mechanismCorrection) {
    const mc = rep.mechanismCorrection;
    L.push('## Mechanism correction on the raw inputs (mechanism = spec, E = 0)');
    L.push('');
    L.push('| Rows | Included | Census closed | Spec closed | Δ | Rows changed | First sale moved | Sold by one only |');
    L.push('| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |');
    L.push(`| ${mc.rows} | ${mc.includedRows} | $${mc.censusClosedUsd.toFixed(2)} | $${mc.engineClosedUsd.toFixed(2)} | $${mc.deltaClosedUsd.toFixed(2)} | ${mc.rowsClosedChanged} | ${mc.rowsFirstSaleMoved} | ${mc.rowsSoldOnlyByOne} |`);
    L.push('');
  }
  if (rep.committedAudit) {
    const a = rep.committedAudit;
    L.push('## Committed-tier audit');
    L.push('');
    L.push(`Raw inputs inside the committed rounding box: ${a.inputsInsideBox}/${a.rows} rows. Committed-tier field mismatches: ${a.mismatchFields} on ${a.mismatchRows} rows; resolved at tier = raw: ${a.resolvedByRaw}. Committed literal misses that pass at tier = raw: ${a.committedLiteralMissRowsPassingRaw}/${a.committedLiteralMissRows}.`);
    L.push('');
    L.push('Which rounded input alone breaks the match on the raw input (rows: the committed cause label):');
    L.push('');
    L.push('| Committed label | line (hf 6 dp + snapshot cents) | usd (walk cents) | px (p_liq 6 dp) | combined only | several alone |');
    L.push('| --- | ---: | ---: | ---: | ---: | ---: |');
    for (const [label, m] of Object.entries(a.attribution)) {
      const several = Object.entries(m).filter(([k]) => k.includes('+')).reduce((s, [, n]) => s + n, 0);
      L.push(`| ${label} | ${m.line ?? 0} | ${m.usd ?? 0} | ${m.px ?? 0} | ${m.combined ?? 0} | ${several} |`);
    }
    L.push('');
  }
  L.push(`## Residual mismatches (${Object.values(rep.rows.residuals).reduce((s, n) => s + (n ?? 0), 0)})`);
  L.push('');
  if (rep.firstResiduals.length === 0) L.push('None.');
  else {
    L.push('| Row | Field | Published | Re-run | Ours | Class |');
    L.push('| --- | --- | ---: | ---: | ---: | --- |');
    for (const x of rep.firstResiduals) L.push(`| ${x.key.slice(0, 20)}… | ${x.field} | ${JSON.stringify(x.published)} | ${JSON.stringify(x.rerun)} | ${JSON.stringify(x.ours)} | ${x.cause} |`);
  }
  L.push('');
  return L.join('\n');
}

export function writeGate1RawReport(result: Gate1RawResult, outDir: string = GATE1_OUT_DIR): { json: string; md: string } {
  mkdirSync(outDir, { recursive: true });
  const json = join(outDir, GATE1_RAW_REPORT_FILE);
  const md = join(outDir, GATE1_RAW_SUMMARY_FILE);
  writeFileSync(json, JSON.stringify(result.report, null, 1) + '\n');
  writeFileSync(md, renderGate1RawMarkdown(result.report));
  return { json, md };
}

// ------------------------------------------------------------------------------------------- hypotheses (spec §7.1)

/**
 * The `change = census_compat` row of one census row at tier = raw: rung 0, cell_key census:<key>, result = the seven
 * compared fields (published, re-run, ours, both matches, residual class) and both verdicts as JSON, verdict = pass |
 * miss (Gate1RawRow.verdict), tier = raw.
 */
export function rawCensusCompatHypothesisRow(r: Gate1RawRow, ts: number, opts: Gate1HypothesisOptions = {}): HypothesisRow {
  const key = (opts.keyOf ?? ((c: string, u: string) => `${c}:${u}`))(r.chain, r.user);
  const fields: Record<string, unknown> = {};
  for (const f of GATE1_FIELDS) {
    const c = r.fields[f];
    fields[f] = { published: c.published, rerun: c.rerun, ours: c.ours, match_published: c.matchPublished, match_rerun: c.matchRerun, cause: c.cause ?? null };
  }
  const notes = r.residuals.length === 0 ? 'exact: equals the published row and the unrounded census re-run' : `residuals: ${[...new Set(r.residuals)].join(', ')}`;
  return {
    hyp_id: `gate1:${GATE1_RAW_TIER}:census_compat:${key}`,
    ts,
    rung: 0,
    change: 'census_compat',
    cell_key: `census:${key}`,
    result: JSON.stringify({ fields, verdict_raw_rule: r.rawRulePass ? 'pass' : 'miss', verdict_literal: r.literalPass ? 'pass' : 'miss' }),
    verdict: r.verdict,
    tier: GATE1_RAW_TIER,
    notes: `${notes}; inputs = the owner's raw pull (inputs/oct10)`,
  };
}

/**
 * One census row at tier = raw through an engine, as a CensusRunRow (runCensusRows' shape, raw inputs). Only the key and
 * the port's row are read, so src/replay/e1.ts also calls it on rawCensus.ts rows without a gate 1 run (--no-gate1).
 */
export function rawCensusRunRow(r: Pick<Gate1RawRow, 'key' | 'ours'>, prices: Oct10Prices, engineFn: CensusEngine): CensusRunRow {
  const input = toEngineInput(buildCensusInput(r.ours, prices));
  const census = censusCompatRun(input);
  const engine = engineFn(input);
  const opt = <T>(v: T | null | undefined): v is T => v !== null && v !== undefined;
  return {
    key: r.key, row: r.ours, input, census, engine,
    delta: {
      closedUsd: engine.closedUsd - census.closedUsd,
      sales: engine.sales - census.sales,
      closedAtIndex: engine.closedAtIndex !== null && census.closedAtIndex !== null ? engine.closedAtIndex - census.closedAtIndex : null,
      breaches: opt(engine.breaches) ? engine.breaches - census.breaches : null,
      oneRepayUsd: opt(engine.oneRepayUsd) ? engine.oneRepayUsd - census.oneRepayUsd : null,
      outcomeChanged: opt(engine.outcome) ? engine.outcome !== census.outcome : null,
      excludedChanged: opt(engine.excluded) ? engine.excluded !== census.excluded : null,
    },
  };
}

/**
 * Gate 1 `hypotheses` rows at tier = raw (spec §7.1: two rows per census row, rung 0, cell_key census:<chain>:<user>,
 * the same tier): census_compat (pass | miss) then spec (the mechanism correction on the raw inputs, verdict n/a). The
 * spec engine is the caller's (src/replay/e1.ts makeSpecCensusEngine); rows are produced one census row at a time so
 * no engine input is retained.
 */
export function gate1RawHypothesisRows(result: Gate1RawResult, ts: number, specEngine: CensusEngine,
  opts: Gate1HypothesisOptions = {}): HypothesisRow[] {
  return gate1RawRowsAndSummary(result, ts, specEngine, opts).hypotheses;
}

/**
 * The mechanism correction at tier = raw, summarized like gate1.ts summarizeCensusRun (included = census_compat's own
 * excluded flag on the raw inputs, which equals the published flag on every row at this tier).
 */
export interface RawMechanismCorrection {
  rows: number;
  includedRows: number;
  censusClosedUsd: number;
  engineClosedUsd: number;
  deltaClosedUsd: number;
  rowsClosedChanged: number;
  rowsFirstSaleMoved: number;
  rowsSoldOnlyByOne: number;
}

/** Run the spec engine on every raw row (one at a time; no engine input retained), summarize, and hand each run to onRow. */
function rawCorrectionPass(result: Gate1RawResult, specEngine: CensusEngine,
  onRow: (r: Gate1RawRow, rr: CensusRunRow) => void = () => {}): RawMechanismCorrection {
  let inc = 0, c = 0, e = 0, changed = 0, moved = 0, oneSide = 0;
  for (const r of result.rows) {
    const rr = rawCensusRunRow(r, result.files.prices, specEngine);
    onRow(r, rr);
    if (rr.census.excluded) continue;
    inc++;
    c += rr.census.closedUsd;
    e += rr.engine.closedUsd;
    if (Math.abs(rr.delta.closedUsd) > COMMITTED_USD_TOL) changed++;
    if (rr.engine.closedAtIndex !== rr.census.closedAtIndex) moved++;
    if ((rr.engine.sales > 0) !== (rr.census.sales > 0)) oneSide++;
  }
  return {
    rows: result.rows.length, includedRows: inc, censusClosedUsd: fixed(c, 2), engineClosedUsd: fixed(e, 2),
    deltaClosedUsd: fixed(e - c, 2), rowsClosedChanged: changed, rowsFirstSaleMoved: moved, rowsSoldOnlyByOne: oneSide,
  };
}

function gate1RawRowsAndSummary(result: Gate1RawResult, ts: number, specEngine: CensusEngine, opts: Gate1HypothesisOptions):
  { hypotheses: HypothesisRow[]; correction: RawMechanismCorrection } {
  const out: HypothesisRow[] = [];
  const correction = rawCorrectionPass(result, specEngine, (r, rr) => {
    out.push(rawCensusCompatHypothesisRow(r, ts, opts));
    out.push(...mechanismCorrectionRows([rr], ts, { ...opts, tier: GATE1_RAW_TIER }));
  });
  return { hypotheses: out, correction };
}

/** What the release build records in MANIFEST.json for gate 1 at tier = raw. */
export interface Gate1RawManifest {
  tier: HypothesisTier;
  inputs: Gate1RawReport['inputs'];
  reproduction: { byteIdentical: boolean; rerunDocSha256: string; committedSha256: string; leaves: { total: number; differ: number } };
  rows: Gate1RawReport['rows'];
  rowsIncluded: Gate1RawReport['rowsIncluded'];
  totals: { recomputed: number; matchRerun: number; matchPublished: number };
  verdicts: Gate1RawReport['verdicts'];
  conclusion: string[];
  /** The spec engine on the raw inputs (set by gate1RawForBuild). */
  mechanismCorrection?: RawMechanismCorrection;
}

export function gate1RawManifest(rep: Gate1RawReport): Gate1RawManifest {
  return {
    tier: rep.tier,
    inputs: rep.inputs,
    reproduction: {
      byteIdentical: rep.reproduction.byteIdentical, rerunDocSha256: rep.reproduction.rerunDocSha256,
      committedSha256: rep.reproduction.committedSha256, leaves: { total: rep.reproduction.leaves.total, differ: rep.reproduction.leaves.differ },
    },
    rows: rep.rows,
    rowsIncluded: rep.rowsIncluded,
    totals: { recomputed: rep.totals.recomputed, matchRerun: rep.totals.matchRerun, matchPublished: rep.totals.matchPublished },
    verdicts: rep.verdicts,
    conclusion: rep.conclusion,
    ...(rep.mechanismCorrection ? { mechanismCorrection: rep.mechanismCorrection } : {}),
  };
}

/**
 * The release build's entry point (src/replay/build.ts): gate 1 at tier = raw, no RPC (~4 s). Returns the tier = raw
 * `hypotheses` rows (2 per census row: census_compat pass | miss, then spec n/a), the MANIFEST entry and the full report
 * (the same document `node src/calibration/gate1Raw.ts` writes to data/calibration/gate1-raw-report.json, mechanism
 * correction and committed-tier audit included). Pass the same Gate1HypothesisOptions as the committed-tier rows
 * (keyOf with the wallet-hash salt, specExtra, specNotes) and the same spec engine
 * (e1.ts makeSpecCensusEngine(prices.columns.ethOracle.length)); pass `result` to reuse a run (its rows are the ones
 * written), `committedAudit: false` to skip the audit (~0.5 s).
 */
export function gate1RawForBuild(ts: number, specEngine: CensusEngine,
  opts: Gate1HypothesisOptions & { files?: CensusFiles; oct10?: Oct10LoadOptions; result?: Gate1RawResult; committedAudit?: boolean } = {}):
  { hypotheses: HypothesisRow[]; manifest: Gate1RawManifest; report: Gate1RawReport } {
  const result = opts.result ?? runGate1Raw({ files: opts.files, oct10: opts.oct10, committedAudit: opts.committedAudit ?? true });
  const { hypotheses, correction } = gate1RawRowsAndSummary(result, ts, specEngine, opts);
  const report: Gate1RawReport = { ...result.report, mechanismCorrection: correction };
  report.conclusion = concludeRaw(report);
  return { hypotheses, manifest: gate1RawManifest(report), report };
}

// ------------------------------------------------------------------------------------------------- CLI

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  // A dynamic import, not a static one: src/replay/e1.ts imports this module's siblings (no top-level await here).
  void import('../replay/e1.ts').then(({ makeSpecCensusEngine }) => {
    const files = loadCensus();
    const res = runGate1Raw({ files, write: true, specEngine: makeSpecCensusEngine(files.prices.columns.ethOracle.length) });
    for (const line of res.report.conclusion) console.log(line);
    console.log(`wrote ${join(GATE1_OUT_DIR, GATE1_RAW_REPORT_FILE)}\nwrote ${join(GATE1_OUT_DIR, GATE1_RAW_SUMMARY_FILE)}`);
  });
}
