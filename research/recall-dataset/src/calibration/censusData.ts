// Loaders for the committed oct10 census files: the gate 1 target (spec §8.2 'Validation gate 1') and its price
// grid (spec §7.2 loader contract). Read-only; nothing here is fetched from the network.
//
// Files (membrane-app evm-migration @ 28c674d1, pinned by scripts/fetch-sources.sh:21):
//   public/data/oct10-2025/evidence.json   — written by scripts/build-evidence.ts:1999 (JSON.stringify(doc))
//   public/data/oct10-2025/prices-1m.json  — written by scripts/build-oct10-dataset.ts; read by build-evidence.ts:133
//
// The raw pull (aave_liquidations_enriched.csv, chainlink_rounds.csv; build-evidence.ts:60,226) is NOT committed
// (spec §8.1 'Raw E1 pull', OQ-14). Everything gate 1 rebuilds here comes from these two files only.

import { readFileSync, existsSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';

/** research/recall-dataset/ (this file is src/calibration/censusData.ts). */
export const PKG_ROOT: string = fileURLToPath(new URL('../../', import.meta.url));
export const MEMBRANE_APP_DIR: string = join(PKG_ROOT, '.cache', 'membrane-app');
export const CENSUS_DATA_DIR: string = join(MEMBRANE_APP_DIR, 'public', 'data', 'oct10-2025');
/** Where runGate1 writes its report (task contract: data/calibration/gate1-report.json + a markdown summary). */
export const GATE1_OUT_DIR: string = join(PKG_ROOT, 'data', 'calibration');

/** The commit the census is pinned to (scripts/fetch-sources.sh:21; spec §8.1 table row 'E1 census'). */
export const CENSUS_COMMIT = '28c674d10b80f9e3350782fa013a44890a7184e1';
export const CENSUS_REPO = 'github.com/The-Membrane/membrane-app';
export const CENSUS_BRANCH = 'evm-migration';

/** prices-1m.json, the columnar minute grid (membrane-app lib/position-sim/scenario.ts:10-16 'Oct10Series' plus meta). */
export interface Oct10Prices {
  startTs: number;
  stepSeconds: number;
  count: number;
  columns: Record<string, (number | null)[]>;
  carried: Record<string, number[]>;
  meta: { wstethWrapRate: number; oracleSemantics: string; [k: string]: unknown };
}

/** evidence.json cohort[].cure — the BEST-LTV diagnostic over a fixed 8 h look-ahead (build-evidence.ts:694-719). */
export interface EvidenceCure {
  curedInWindow: boolean;
  healthyAt8h: boolean;
  minutesToCure: number | null;
  bestLtv: number;
  endLtv: number;
}

/**
 * One evidence.json cohort row, exactly as build-evidence.ts:722-775 pushes it. The rounding of each number is the
 * writer's (toFixed digits in the comment); gate 1 rebuilds inputs from these rounded values.
 */
export interface EvidenceRow {
  chain: string;
  user: string;
  events: number;
  t0Index: number;                 // exact (integer grid index of the first LiquidationCall's minute)
  t0Ts: number;                    // exact
  block: number;                   // exact
  pStateColl: number | null;       // 6 dp
  pLiqColl: number | null;         // 6 dp
  pStateDebt: number;              // 6 dp
  pLiqDebt: number;                // 6 dp
  aaveImpliedColl: number | null;  // 8 dp
  aaveImpliedCollUsers: number | null;
  anchorResidual: number | null;   // 6 dp
  collateralUsd: number;           // 2 dp — the walk's collateral basis (rebased)
  debtUsd: number;                 // 2 dp — the walk's debt basis (rebased)
  snapshotCollateralUsd: number;   // 2 dp — block N-1 read
  snapshotDebtUsd: number;         // 2 dp — block N-1 read
  rebaseColl: number;              // 6 dp
  rebaseDebt: number;              // 6 dp
  healthFactor: number;            // 6 dp
  liqLine: number;                 // 5 dp — LT = hf x debt / coll
  ltv0: number;                    // 5 dp
  ltv0Snapshot: number;            // 5 dp
  excluded: boolean;
  collSymbol: string;
  debtSymbol: string;
  collClass: 'exact' | 'stableFlat' | 'proxied' | 'unpriced';
  priced: boolean;
  aaveClosedUsd: number;           // 2 dp
  membraneClosedUsd: number;       // 2 dp
  membraneOneRepayUsd: number;     // 2 dp
  aaveClosedFrac: number;          // 5 dp
  membraneClosedFrac: number;      // 5 dp
  outcome: string;
  closedAtIndex: number | null;
  minutesToFirstCure: number | null;
  breaches: number;
  sales: number;
  cure: EvidenceCure | null;
}

/** JSON value, for the loosely-typed meta tree (read through `pick`). */
export type Json = null | boolean | number | string | Json[] | { [k: string]: Json };

export interface EvidenceDoc {
  meta: { [k: string]: Json };
  debt: { [k: string]: Json };
  time: { [k: string]: Json };
  byAsset: { [k: string]: Json };
  cohort: EvidenceRow[];
}

export interface CensusFiles {
  dir: string;
  evidence: EvidenceDoc;
  prices: Oct10Prices;
  sha256: { evidence: string; prices: string };
  /** HEAD of the .cache checkout when readable, else null. */
  commit: string | null;
}

function sha256(buf: Buffer): string {
  return createHash('sha256').update(buf).digest('hex');
}

function readCommit(): string | null {
  const head = join(MEMBRANE_APP_DIR, '.git', 'HEAD');
  if (!existsSync(head)) return null;
  const s = readFileSync(head, 'utf8').trim();
  return /^[0-9a-f]{40}$/.test(s) ? s : null;
}

let cached: CensusFiles | null = null;

/**
 * Load evidence.json and prices-1m.json. Throws (never substitutes) when a file is missing — run
 * `npm run fetch-sources` first. Cached per process for the default directory.
 */
export function loadCensus(dir: string = CENSUS_DATA_DIR): CensusFiles {
  if (dir === CENSUS_DATA_DIR && cached) return cached;
  const ePath = join(dir, 'evidence.json');
  const pPath = join(dir, 'prices-1m.json');
  for (const p of [ePath, pPath]) {
    if (!existsSync(p)) throw new Error(`census file missing: ${p} (run scripts/fetch-sources.sh)`);
  }
  const eBuf = readFileSync(ePath);
  const pBuf = readFileSync(pPath);
  const evidence = JSON.parse(eBuf.toString('utf8')) as EvidenceDoc;
  const prices = JSON.parse(pBuf.toString('utf8')) as Oct10Prices;
  if (!Array.isArray(evidence.cohort)) throw new Error('evidence.json has no cohort array');
  if (!(prices.stepSeconds > 0) || !Array.isArray(prices.columns.ethOracle)) {
    throw new Error('prices-1m.json is missing stepSeconds or columns.ethOracle');
  }
  const out: CensusFiles = {
    dir,
    evidence,
    prices,
    sha256: { evidence: sha256(eBuf), prices: sha256(pBuf) },
    commit: dir === CENSUS_DATA_DIR ? readCommit() : null,
  };
  if (dir === CENSUS_DATA_DIR) cached = out;
  return out;
}

/** Read a dotted path ('cureModel.priced.membraneClosedUsd') from a JSON tree; undefined when absent. */
export function pick(root: Json | { [k: string]: Json }, path: string): Json | undefined {
  let cur: Json | undefined = root as Json;
  for (const part of path.split('.')) {
    if (cur === null || cur === undefined || typeof cur !== 'object') return undefined;
    if (Array.isArray(cur)) {
      const i = Number(part);
      if (!Number.isInteger(i)) return undefined;
      cur = cur[i];
    } else {
      cur = (cur as { [k: string]: Json })[part];
    }
  }
  return cur;
}

/** Stable row key, the census's own (build-evidence.ts:468: `${chain}:${user}`). */
export function censusKey(r: Pick<EvidenceRow, 'chain' | 'user'>): string {
  return `${r.chain}:${r.user}`;
}
