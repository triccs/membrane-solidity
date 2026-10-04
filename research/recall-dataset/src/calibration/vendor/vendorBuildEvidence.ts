// Generator of vendor/buildEvidence.ts from membrane-app scripts/build-evidence.ts @ 28c674d (the transform its
// header describes), so the vendored copy can be re-made and checked: test/calibration.gate1Raw.test.ts asserts that
// vendorBuildEvidence(<the pinned source>) equals the committed vendor/buildEvidence.ts byte for byte.
//   node --experimental-strip-types src/calibration/vendor/vendorBuildEvidence.ts   (rewrites vendor/buildEvidence.ts)
// The edit list is data: each [old, new] pair must occur exactly once in the text it is applied to, else it throws.

import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

/** sha256 of the source the edits were written against (membrane-app @ 28c674d scripts/build-evidence.ts). */
export const VENDOR_SOURCE_SHA256 = "db2883265ddf27442ced0e8de53584ffe9a1ed3faf7a25d926eb609161c7e0bb";

/** Exact-text edits, applied in order (imports and the three fixed paths; the unrounded capture). */
export const VENDOR_EDITS: readonly (readonly [string, string])[] = [
 [
  "import fs from 'node:fs'\nimport path from 'node:path'\n\nimport {\n  BORROW_LTV_GAP,\n  CURE_WINDOW_SECONDS,\n  LIQ_DEBT_MINIMUM_USD,\n  MAX_THRESHOLD_TO_DELAY,\n  membraneRepayValue,\n} from '../lib/position-sim/membrane'\nimport { cureWalk } from '../lib/position-sim/curePath'\n\nconst CSV = '/Users/EBmic/Downloads/oct10_data/aave_liquidations_enriched.csv'\nconst DATA_DIR = path.join(process.cwd(), 'public/data/oct10-2025')\nconst OUT = path.join(DATA_DIR, 'evidence.json')\n",
  "// ADAPTED (imports): 'node:fs' / 'node:path' dropped (nothing is read or written here); the engine imports point at\n// the vendored copies with the .ts extension.\nimport {\n  BORROW_LTV_GAP,\n  CURE_WINDOW_SECONDS,\n  LIQ_DEBT_MINIMUM_USD,\n  MAX_THRESHOLD_TO_DELAY,\n  membraneRepayValue,\n} from './membrane.ts'\nimport { cureWalk } from './curePath.ts'\n\n// ADAPTED (paths): the census read three files at fixed paths and wrote evidence.json. Here the three file TEXTS are\n// parameters and the document is returned (see BuildEvidenceInput / BuildEvidenceOutput below the function).\nexport function buildEvidence(input: BuildEvidenceInput): BuildEvidenceOutput {\nconst CSV_TEXT: string = input.liquidationsCsv // was CSV = '/Users/EBmic/Downloads/oct10_data/aave_liquidations_enriched.csv'\n// was DATA_DIR = path.join(process.cwd(), 'public/data/oct10-2025'); OUT = path.join(DATA_DIR, 'evidence.json')\n"
 ],
 [
  "const px = JSON.parse(fs.readFileSync(path.join(DATA_DIR, 'prices-1m.json'), 'utf8'))",
  "const px = JSON.parse(input.pricesJson) // ADAPTED (path): was fs.readFileSync(path.join(DATA_DIR, 'prices-1m.json'), 'utf8')"
 ],
 [
  "const ROUNDS_CSV = '/Users/EBmic/Downloads/oct10_data/chainlink_rounds.csv'",
  "const ROUNDS_CSV_TEXT: string = input.roundsCsv // ADAPTED (path): was ROUNDS_CSV = '/Users/EBmic/Downloads/oct10_data/chainlink_rounds.csv'"
 ],
 [
  "  const rl = fs\n    .readFileSync(ROUNDS_CSV, 'utf8')\n    .trim()",
  "  const rl = ROUNDS_CSV_TEXT // ADAPTED (path): was fs.readFileSync(ROUNDS_CSV, 'utf8')\n    .trim()"
 ],
 [
  "const lines = fs\n  .readFileSync(CSV, 'utf8')\n  .trim()",
  "const lines = CSV_TEXT // ADAPTED (path): was fs.readFileSync(CSV, 'utf8')\n  .trim()"
 ],
 [
  "  /** Kept so the band / floor / sale-cap can be re-swept without re-parsing the CSV. */\n  const walkInputs: WalkInput[] = []\n",
  "  /** Kept so the band / floor / sale-cap can be re-swept without re-parsing the CSV. */\n  const walkInputs: WalkInput[] = []\n  // ADAPTED (capture): the same per-account values cohort.push rounds, before rounding. Additive only.\n  const unrounded: UnroundedEvidenceRow[] = []\n"
 ],
 [
  "      cure,\n    })\n  }\n\n  return {\n    cohort,\n    walkInputs,\n",
  "      cure,\n    })\n    // ADAPTED (capture): the cohort row above, every number unrounded (cure is the census's own object). Additive only.\n    unrounded.push({\n      chain,\n      user,\n      events: evs.length,\n      t0Index: i0,\n      t0Ts: P0 + i0 * STEP,\n      block: f.block,\n      logIndex: f.log,\n      pStateColl: pStateC,\n      pLiqColl: pLiqC,\n      pStateDebt: pStateD,\n      pLiqDebt: pLiqD,\n      aaveImpliedColl: impliedC ? impliedC.p : null,\n      aaveImpliedCollUsers: impliedC ? impliedC.users : null,\n      aaveImpliedDebt: impliedD ? impliedD.p : null,\n      anchorResidual,\n      collateralUsd: collUsd,\n      debtUsd,\n      snapshotCollateralUsd: f.coll,\n      snapshotDebtUsd: f.debt,\n      rebaseColl,\n      rebaseDebt,\n      healthFactor: f.hf,\n      liqLine: lt,\n      ltv0,\n      ltv0Snapshot: f.debt / f.coll,\n      excluded,\n      collSymbol: f.csym,\n      debtSymbol: f.dsym,\n      collClass,\n      priced: ratios != null,\n      aaveClosedUsd: aaveUsd,\n      membraneClosedUsd: memUsd,\n      membraneOneRepayUsd: oneRepayUsd,\n      aaveClosedFrac: aaveUsd / debtUsd,\n      membraneClosedFrac: memUsd / debtUsd,\n      outcome: walk.outcome,\n      closedAtIndex: walk.closedAtIndex,\n      minutesToFirstCure: walk.minutesToFirstCure,\n      breaches: walk.breaches,\n      sales: walk.sales,\n      cure,\n    })\n  }\n\n  return {\n    cohort,\n    unrounded,\n    walkInputs,\n"
 ]
];

/** The census's tail from this line on (the evidence.json write and the console report) becomes TAIL. */
export const VENDOR_TAIL_MARK = "fs.writeFileSync(OUT, JSON.stringify(doc))\n";
export const VENDOR_TAIL = "// ADAPTED (paths): was fs.writeFileSync(OUT, JSON.stringify(doc)) followed by a console report (source lines\n// 1999-2135, printing only values already in doc). The document and the unrounded rows are returned instead.\nreturn {\n  doc,\n  unrounded: built.unrounded,\n  walkInputs: built.walkInputs,\n  sensitivityUnrounded: {\n    alignmentBlockNMinus1: alt.unrounded,\n    wstethMarket: wstethMarketBuilt.unrounded,\n    aaveAnchored: anchoredBuilt.unrounded,\n    liquidityBound: cappedBuilt.unrounded,\n  },\n  sourceEvents: lines.length - 1,\n  unpricedDebtEvents,\n}\n}\n";
/** Prepended; {{SHA256}} is the source's sha256. */
export const VENDOR_HEADER = "// VENDORED COPY, ADAPTED — do not edit by hand.\n// Source: github.com/The-Membrane/membrane-app @ 28c674d10b80f9e3350782fa013a44890a7184e1 (branch evm-migration)\n//         path scripts/build-evidence.ts (sha256 {{SHA256}})\n// membrane-app is the protocol owner's own repository (no licence file at this commit; README \"Sources and\n// licences\"). Copied here so gate 1 can re-run the census at tier = raw on the owner's Oct 10 pull\n// (inputs/oct10/, docs/RESEARCH-RECALL-COVERAGE-DATASET.md §8.1 'Raw E1 pull', §8.2 'Validation gate 1', OQ-14).\n// Generated from the source by a fixed transform; every line not marked ADAPTED is the source's, byte for byte, in\n// order. Changes from the source, and nothing else:\n//   - imports: 'node:fs' / 'node:path' dropped; '../lib/position-sim/{membrane,curePath}' -> './{membrane,curePath}.ts'\n//     (the vendored, verbatim engine);\n//   - paths: the script body (source lines 60-1997) is wrapped in `export function buildEvidence(input)`; the three\n//     files it read at fixed paths (aave_liquidations_enriched.csv, chainlink_rounds.csv, prices-1m.json) are the\n//     input texts; the evidence.json write and the console report (source lines 1999-2135) are replaced by a return;\n//   - capture: buildCohort also records each cohort row's values BEFORE the census rounds them (`unrounded`); the\n//     return carries them with the headline walk inputs. Additive: no census value or control path changes;\n//   - the BuildEvidenceInput / BuildEvidenceOutput / UnroundedEvidenceRow types at the end of the file.\n// The body is not re-indented, so `diff` against the source shows only the changes above.\n// ---------------------------------------------------------------------------------------------------------------\n";
/** Appended: the function's input and output types. */
export const VENDOR_TYPES = "\n// ---------------------------------------------------------------------------------------------------------------\n// ADAPTED (types): the function's input and output. Not in the source.\n// ---------------------------------------------------------------------------------------------------------------\n\n/** The three files build-evidence.ts read, as text (UTF-8, exactly as on disk; the census strips CRLF itself). */\nexport interface BuildEvidenceInput {\n  /** aave_liquidations_enriched.csv (was /Users/EBmic/Downloads/oct10_data/aave_liquidations_enriched.csv). */\n  liquidationsCsv: string\n  /** chainlink_rounds.csv (was /Users/EBmic/Downloads/oct10_data/chainlink_rounds.csv). */\n  roundsCsv: string\n  /** public/data/oct10-2025/prices-1m.json. */\n  pricesJson: string\n}\n\n/** One cohort row with every number as the census computed it, before toFixed (build-evidence.ts:722-775). */\nexport interface UnroundedEvidenceRow {\n  chain: string\n  user: string\n  events: number\n  t0Index: number\n  t0Ts: number\n  block: number\n  /** The first LiquidationCall's log_index (not published in evidence.json). */\n  logIndex: number\n  pStateColl: number | null\n  pLiqColl: number | null\n  pStateDebt: number\n  pLiqDebt: number\n  aaveImpliedColl: number | null\n  aaveImpliedCollUsers: number | null\n  /** Aave's implied DEBT price at N-1 (used by the aaveImplied anchor; not published in evidence.json). */\n  aaveImpliedDebt: number | null\n  anchorResidual: number | null\n  collateralUsd: number\n  debtUsd: number\n  snapshotCollateralUsd: number\n  snapshotDebtUsd: number\n  rebaseColl: number\n  rebaseDebt: number\n  healthFactor: number\n  liqLine: number\n  ltv0: number\n  ltv0Snapshot: number\n  excluded: boolean\n  collSymbol: string\n  debtSymbol: string\n  collClass: 'exact' | 'stableFlat' | 'proxied' | 'unpriced'\n  priced: boolean\n  aaveClosedUsd: number\n  membraneClosedUsd: number\n  membraneOneRepayUsd: number\n  aaveClosedFrac: number\n  membraneClosedFrac: number\n  outcome: string\n  closedAtIndex: number | null\n  minutesToFirstCure: number | null\n  breaches: number\n  sales: number\n  cure: { curedInWindow: boolean; healthyAt8h: boolean; minutesToCure: number | null; bestLtv: number; endLtv: number } | null\n}\n\nexport interface BuildEvidenceOutput {\n  /** The evidence.json document exactly as the census assembles it (JSON.stringify(doc) is what it wrote). */\n  doc: any\n  /** The headline cohort's rows, unrounded, in the census's walk order (not the published debt-sorted order). */\n  unrounded: UnroundedEvidenceRow[]\n  /** The headline cohort's cureWalk inputs, in the same order as `unrounded` (build-evidence.ts:677-691). */\n  walkInputs: Parameters<typeof cureWalk>[0][]\n  /** The four whole-cohort rebuilds' rows, unrounded (alignment corner, wstETH market feed, Aave anchor, sale cap). */\n  sensitivityUnrounded: {\n    alignmentBlockNMinus1: UnroundedEvidenceRow[]\n    wstethMarket: UnroundedEvidenceRow[]\n    aaveAnchored: UnroundedEvidenceRow[]\n    liquidityBound: UnroundedEvidenceRow[]\n  }\n  /** meta.sourceEvents: CSV data lines. */\n  sourceEvents: number\n  /** meta.unpricedEventsDropped. */\n  unpricedDebtEvents: number\n}\n";

export function vendorBuildEvidence(source: string): string {
  const sha = createHash('sha256').update(source).digest('hex');
  if (sha !== VENDOR_SOURCE_SHA256) throw new Error(`vendorBuildEvidence: source sha256 ${sha} != ${VENDOR_SOURCE_SHA256}`);
  let s = source;
  for (const [a, b] of VENDOR_EDITS) {
    const n = s.split(a).length - 1;
    if (n !== 1) throw new Error(`vendorBuildEvidence: expected one occurrence of ${JSON.stringify(a.slice(0, 60))}, found ${n}`);
    s = s.replace(a, () => b);
  }
  const i = s.indexOf(VENDOR_TAIL_MARK);
  if (i < 0) throw new Error('vendorBuildEvidence: tail marker not found');
  s = s.slice(0, i) + VENDOR_TAIL;
  return VENDOR_HEADER.replace('{{SHA256}}', sha) + s + VENDOR_TYPES;
}

export const VENDOR_SOURCE_PATH = fileURLToPath(new URL('../../../.cache/membrane-app/scripts/build-evidence.ts', import.meta.url));
export const VENDOR_OUT_PATH = fileURLToPath(new URL('./buildEvidence.ts', import.meta.url));

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  writeFileSync(VENDOR_OUT_PATH, vendorBuildEvidence(readFileSync(VENDOR_SOURCE_PATH, 'utf8')));
  console.log(`wrote ${join(VENDOR_OUT_PATH)}`);
}
