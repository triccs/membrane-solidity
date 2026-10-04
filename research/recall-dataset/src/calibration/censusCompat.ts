// mechanism = census_compat (spec §7.1 `replays.mechanism`, §8.2 'Validation gate 1').
//
// The census mechanism is membrane-app's own engine, vendored verbatim under ./vendor/ (curePath.ts DelayTimer +
// cureWalk, membrane.ts membraneRepayValue + applyDebtMinimum). This file does the part build-evidence.ts does
// around that engine: it rebuilds each cohort row's walk input, but from the COMMITTED files only (evidence.json +
// prices-1m.json), because the raw pull build-evidence.ts read (aave_liquidations_enriched.csv,
// chainlink_rounds.csv; build-evidence.ts:60,226) is not committed (spec §8.1, OQ-14).
//
// Census mechanism, clause by clause (spec §8.2), with the census source and the membrane-solidity master
// (32056e97; contracts/ and script/ unchanged at this branch's HEAD) code it stands for. curePath.ts / membrane.ts /
// build-evidence.ts line numbers are the membrane-app SOURCE files' (the ./vendor copies add a 10-line header). Where the two differ the census is kept (this is census_compat) and the
// difference is named so the mechanism correction (spec §8.2, `mechanism = spec`) can account for it.
//   - 60 s grid: prices-1m.json stepSeconds (scenario.ts:10-16); a call at EVERY grid minute (curePath.ts:387-400).
//     Master: calls come from keepers at blocks; no keeper latency in the census (spec §8.2 'four ways').
//   - per-row line M = LT inverted from Aave's health factor at block N-1, LT = hf x D / C, kept only if
//     0.3 <= LT <= 0.95 (build-evidence.ts:570-571).
//   - band 4% MULTIPLICATIVE: break line = M x (1 + 0.04) (curePath.ts:162); master LiquidationEngine.sol:2554-2557
//     `_immediateThreshold = avgMaxLtv + band*avgMaxLtv/1e18`, strict `currentLtv > threshold` (:1576). Master
//     stamps 4e16 only on the delayed class (script/DeployFullSystem.s.sol:213,254) and 0 (instant mode,
//     LiquidationEngine.sol:1572) when max_ltv_cap > 90% (DeployFullSystem.s.sol:1127) — census uses 4% on every row.
//   - delay 28,800 s = 480 steps, ceil(delay/step) (curePath.ts:351); master LIQUIDATION_DELAY_S = 8 hours
//     (DeployFullSystem.s.sol:199, passed at :481); expiry is `now >= start + delay` (LiquidationEngine.sol:1595).
//   - B = M - 3pp (membrane.ts:28 BORROW_LTV_GAP; master lib/Constants.sol:39 BORROW_LTV_GAP = 3e16).
//   - repay D(L-B)/(L(1-B)) (membrane.ts:133-149; master LiquidationEngine.sol:2690-2710). DIFFERENCE: at L >= 1
//     the census repays the COLLATERAL value (membrane.ts:143); master repays the FULL debt (LiquidationEngine.sol:2673-2688).
//   - $2,000 floor (membrane.ts:162; master setLiqDebtMinimum(2000e18), DeployFullSystem.s.sol:486) with the census
//     escalation rule (membrane.ts:183-199; master LiquidationEngine.sol:2721-2729). DIFFERENCES: master also lifts
//     the floor to gasStipend x CHUNK_GAS_MULT (LiquidationEngine.sol:2718-2720); the census REMAINDER GUARD
//     (membrane.ts:197) has no counterpart in master _getRepayQuantities (LiquidationEngine.sol:2713-2737).
//   - no fee: seized = min(repaid, collateral) (curePath.ts:374). Master LIQ_FEE = 1e16 (DeployFullSystem.s.sol:198).
//   - timer clears AT ONCE on a return to <= M (curePath.ts:178-183). Master clears only inside a call:
//     LiquidationEngine.sol:1666 (Step 3 SavedByDelay) or clearRecoveredTimer (:926) — spec B9.
//   - up to 20 sales (build-evidence.ts:65 MAX_SALES); a timer still armed at grid end sells (curePath.ts:404-408).
//   - E = 0: the census credits no recall (build-evidence.ts:1950-1953 caveat; spec §8.2).

import { cureWalk } from './vendor/curePath.ts';
import type { CureWalkInput, CureWalkResult } from './vendor/curePath.ts';
import {
  BORROW_LTV_GAP,
  CURE_WINDOW_SECONDS,
  LIQ_DEBT_MINIMUM_USD,
  MAX_THRESHOLD_TO_DELAY,
  membraneRepayValue,
} from './vendor/membrane.ts';
import type { Proxy } from '../schema.ts';
import type { MembranePositionInit, PricePath, Tick } from '../common/contracts.ts';
import type { EvidenceCure, EvidenceRow, Oct10Prices } from './censusData.ts';
import { censusKey } from './censusData.ts';

// ------------------------------------------------------------------------------------------------ constants

/** Break band above the line (multiplicative). Census membrane.ts:55; master LiquidationEngine.sol:2554-2557. */
export const CENSUS_BAND: number = MAX_THRESHOLD_TO_DELAY;
/** Delay window, s. Census membrane.ts:35; master DeployFullSystem.s.sol:199 (8 hours). */
export const CENSUS_DELAY_S: number = CURE_WINDOW_SECONDS;
/** M - B. Census membrane.ts:28; master lib/Constants.sol:39. */
export const CENSUS_GAP: number = BORROW_LTV_GAP;
/** liqDebtMinimum, USD at CDT = $1. Census membrane.ts:162; master DeployFullSystem.s.sol:486. */
export const CENSUS_DEBT_MIN_USD: number = LIQ_DEBT_MINIMUM_USD;
/** Sales cap per episode. Census build-evidence.ts:65. Not a contract rule (the contract has no cap). */
export const CENSUS_MAX_SALES = 20;
/** Line filter: rows with LT outside [0.3, 0.95] never enter the cohort (build-evidence.ts:571). */
export const CENSUS_LT_MIN = 0.3;
export const CENSUS_LT_MAX = 0.95;
/** Expected grid step; loadCensus' prices-1m.json must agree (census reads STEP from the file, build-evidence.ts:135). */
export const CENSUS_STEP_S = 60;

/**
 * Proxy label of the Tick view built by `censusTickPath`. Relative to the census target the path is exact (the same
 * minute grid the census walked), so 'none'. It is NOT a block clock: each cell is the Chainlink round in force at
 * the minute START (prices-1m.json meta.oracleSemantics), and evidence.json meta.anchor publishes its residual
 * against Aave's own per-block prices (0 exact matches; spec §7.2). An engine run that is reported as chain truth
 * (not as a gate 1 comparison) must carry that residual as its own proxy label.
 */
export const CENSUS_PATH_PROXY: Proxy = 'none';

/**
 * ASSUMPTION (not code-backed; named per the no-silent-defaults rule): the Tick view gives each grid minute a
 * synthetic block number equal to its absolute grid index (t0Index + i). The census has no block clock; anything
 * keyed on blocks (bans, latency in blocks) must convert through CENSUS_STEP_S, not read these as chain blocks.
 */
export const CENSUS_SYNTHETIC_BLOCK = 'grid_index' as const;

// --------------------------------------------------------------------------------- symbol → series (census)

/** build-evidence.ts:67-82. Held at a flat 1.0 series. */
export const CENSUS_STABLES: ReadonlySet<string> = new Set([
  'USDC', 'USDT', 'USD₮0', 'USDT0', 'DAI', 'GHO', 'LUSD', 'USDS', 'sUSD', 'FRAX', 'USDC.e', 'crvUSD', 'MAI', 'USDbC',
]);
/** build-evidence.ts:115. Priced on columns.wstethOracle (ETH/USD in force x the measured wrap rate). */
export const CENSUS_WSTETH: ReadonlySet<string> = new Set(['wstETH']);
/** build-evidence.ts:126. No feed in the dataset; proxied on ETH/USD. */
export const CENSUS_ETH_PROXY: ReadonlySet<string> = new Set(['weETH', 'rETH', 'cbETH', 'ETHx', 'osETH']);
/** build-evidence.ts:127. */
export const CENSUS_ETH_LIKE: ReadonlySet<string> = new Set(['WETH', 'ETH', ...CENSUS_ETH_PROXY]);
/** build-evidence.ts:128. */
export const CENSUS_BTC_LIKE: ReadonlySet<string> = new Set(['WBTC', 'BTC', 'cbBTC', 'tBTC', 'LBTC']);
/** build-evidence.ts:130. */
export const CENSUS_EXACT_FEED: ReadonlySet<string> = new Set(['WETH', 'ETH', 'WBTC', 'BTC', 'wstETH']);

export type PriceClass = 'exact' | 'stableFlat' | 'proxied' | 'unpriced';

/** build-evidence.ts:286-293. */
export function censusPriceClass(sym: string): PriceClass {
  if (CENSUS_STABLES.has(sym)) return 'stableFlat';
  if (CENSUS_EXACT_FEED.has(sym)) return 'exact';
  if (CENSUS_WSTETH.has(sym) || CENSUS_ETH_LIKE.has(sym) || CENSUS_BTC_LIKE.has(sym)) return 'proxied';
  return 'unpriced';
}

const flatCache = new WeakMap<Oct10Prices, number[]>();

/**
 * The minute series a symbol walks on (build-evidence.ts:175-186, headline wsteth = 'wrap'). Throws when an oracle
 * column holds a null: the census divides the cell straight (build-evidence.ts:646), so a null would be read as 0,
 * and the committed file has none — the assertion keeps that assumption visible instead of silently mirroring it.
 */
export function censusSeriesFor(sym: string, prices: Oct10Prices): readonly number[] | null {
  const col = (name: string): number[] => {
    const c = prices.columns[name];
    if (!Array.isArray(c)) throw new Error(`prices-1m.json has no column ${name}`);
    if (c.some((v) => v === null || typeof v !== 'number')) throw new Error(`prices-1m.json column ${name} has a null cell`);
    return c as number[];
  };
  if (CENSUS_STABLES.has(sym)) {
    let flat = flatCache.get(prices);
    if (!flat) {
      flat = new Array<number>(prices.columns.ethOracle.length).fill(1);
      flatCache.set(prices, flat);
    }
    return flat;
  }
  if (CENSUS_WSTETH.has(sym)) return col('wstethOracle');
  if (CENSUS_ETH_LIKE.has(sym)) return col('ethOracle');
  if (CENSUS_BTC_LIKE.has(sym)) return col('btcOracle');
  return null;
}

// ------------------------------------------------------------------------------------------- the line (M)

export type LineMode = 'hf' | 'liqLine';

/** Half a unit in the last committed digit of each field (build-evidence.ts:722-775 toFixed digits). */
export const ROUND_HALF = { usd: 0.005, ltv5: 0.5e-5, hf6: 0.5e-6, px6: 0.5e-6, px8: 0.5e-8 } as const;

/**
 * The line the census walked is LT = hf x snapshotDebt / snapshotColl (build-evidence.ts:570), published twice:
 * as liqLine at 5 dp (:749) and implicitly as healthFactor (6 dp, :748) with the two snapshot USD values (2 dp,
 * :744-745). 'hf' (the default) rebuilds LT = healthFactor x snapshotDebtUsd / snapshotCollateralUsd. When the
 * row was not rebased (snapshot USD == walk USD), the SAME rounded D and C then appear in the line and in every
 * LTV the walk tests, so they cancel: `ltv0 > LT` becomes `hf < 1` and `ltv_i > LT` becomes `ratio_i < 1/hf`, and
 * the only rounding left in any breach decision is healthFactor's 6th decimal. liqLine at 5 dp has no such
 * coupling (a 5e-6 error against an independent cents error on D/C), so it is kept only for comparison.
 */
export interface LineEstimate {
  value: number;
  source: 'hf_snapshot' | 'liqLine_5dp';
  /**
   * True when snapshot USD == walk USD on both legs and both rebase factors are exactly 1: the line moves with the
   * walk's D and C under perturbation. False rows carry the snapshot rounding inside `relErr` instead.
   */
  coupled: boolean;
  /**
   * Relative half-width that perturbWalk applies through `hf`. Coupled rows: healthFactor only, because their D/C
   * cents move the line together with the walk's D/C (perturbWalk debt/coll). Uncoupled rows: hf plus snapshot cents.
   */
  relErr: number;
  /**
   * Relative half-width of `value` itself from every committed rounding (hf 6 dp and both snapshot cents): the
   * larger side of the exact interval [(hf-h)(D-u)/(C+u), (hf+h)(D+u)/(C-u)] (h = 5e-7, u = 0.005).
   */
  valueRelErr: number;
  /** liqLine ± 5e-6 intersects that exact interval: the two published copies of LT agree. */
  agreesWithLiqLine: boolean;
}

/** The evidence.json fields estimateLine reads. */
export type LineInputFields = Pick<EvidenceRow, 'healthFactor' | 'snapshotDebtUsd' | 'snapshotCollateralUsd' | 'rebaseColl' |
  'rebaseDebt' | 'debtUsd' | 'collateralUsd' | 'liqLine'>;

export function estimateLine(row: LineInputFields, mode: LineMode = 'hf'): LineEstimate {
  const hf = row.healthFactor;
  const d = row.snapshotDebtUsd;
  const c = row.snapshotCollateralUsd;
  const coupled = row.rebaseColl === 1 && row.rebaseDebt === 1 &&
    row.snapshotDebtUsd === row.debtUsd && row.snapshotCollateralUsd === row.collateralUsd;
  if (mode === 'liqLine' || !(d > 0 && c > 0 && hf > 0)) {
    return {
      value: row.liqLine,
      source: 'liqLine_5dp',
      coupled: false,
      relErr: ROUND_HALF.ltv5 / row.liqLine,
      valueRelErr: ROUND_HALF.ltv5 / row.liqLine,
      agreesWithLiqLine: true,
    };
  }
  const value = (hf * d) / c;
  const lo = ((hf - ROUND_HALF.hf6) * Math.max(0, d - ROUND_HALF.usd)) / (c + ROUND_HALF.usd);
  const hi = c > ROUND_HALF.usd ? ((hf + ROUND_HALF.hf6) * (d + ROUND_HALF.usd)) / (c - ROUND_HALF.usd) : Infinity;
  const valueRelErr = Math.max(hi / value - 1, 1 - lo / value);
  return {
    value,
    source: 'hf_snapshot',
    coupled,
    relErr: coupled ? ROUND_HALF.hf6 / hf : valueRelErr,
    valueRelErr,
    agreesWithLiqLine: row.liqLine + ROUND_HALF.ltv5 >= lo && row.liqLine - ROUND_HALF.ltv5 <= hi,
  };
}

// ------------------------------------------------------------------------------------------ row → input

/**
 * The evidence.json fields buildCensusInput reads (the walk-input stage). A committed-tier row is an EvidenceRow (the
 * published, rounded values); a raw-tier row (calibration/rawCensus.ts) supplies the same fields unrounded, rebuilt
 * from the owner's raw pull.
 */
export type CensusInputFields = LineInputFields & Pick<EvidenceRow, 'chain' | 'user' | 't0Index' | 't0Ts' | 'collSymbol' |
  'debtSymbol' | 'pStateColl' | 'pLiqColl' | 'pStateDebt' | 'pLiqDebt' | 'aaveImpliedColl'>;

export interface CensusInputOptions<R extends CensusInputFields = EvidenceRow> {
  /** How to rebuild LT from the committed digits. Default 'hf' (see LineEstimate). */
  lineMode?: LineMode;
  /**
   * 'blockN' (headline, build-evidence.ts:792 countBlockNRound: true) or 'blockNMinus1' (the alignment corner,
   * build-evidence.ts:831: p_liq := p_state, no rebase; collateral/debt are the block N-1 snapshot values).
   */
  alignment?: 'blockN' | 'blockNMinus1';
  /**
   * 'chainlink' (headline) or 'aaveImplied' (build-evidence.ts:596-608, the meta.sensitivity.aaveAnchored rebuild).
   * The anchored debt leg needs Aave's implied DEBT price, which evidence.json does not publish; pass
   * `impliedDebtPx` to supply one (null = none exists, undefined = unknown → the input is flagged).
   */
  anchor?: 'chainlink' | 'aaveImplied';
  impliedDebtPx?: (row: R) => number | null | undefined;
  /** Per-sale USD cap (build-evidence.ts:688 maxRepayPerSaleUsd; the liquidityBound sensitivity). */
  maxRepayPerSaleUsd?: number;
}

/** What one census row's walk needs, rebuilt from committed files, plus where each input came from. */
export interface CensusRowInput<R extends CensusInputFields = EvidenceRow> {
  key: string;
  row: R;
  i0: number;
  t0Ts: number;
  stepSeconds: number;
  /** Exactly what cureWalk is called with (build-evidence.ts:677-690). */
  walk: CureWalkInput;
  line: LineEstimate;
  /** p_liq of each leg as used to build the ratios (6 dp committed). */
  pLiqColl: number | null;
  pLiqDebt: number;
  /** Relative half-width on every ratio cell from the 6 dp rounding of pLiqColl and pLiqDebt. */
  ratioRelErr: number;
  /** Half-width on debtUsd / collateralUsd from their committed rounding. */
  usdErr: number;
  collClass: PriceClass;
  /** Inputs the committed files cannot supply for this row under these options (empty for the headline). */
  missing: string[];
  alignment: 'blockN' | 'blockNMinus1';
  anchor: 'chainlink' | 'aaveImplied';
}

/** The composite collateral/debt ratio series from t0 to grid end (build-evidence.ts:631-650). */
export function buildRatios(
  i0: number, cs: readonly number[] | null, ds: readonly number[] | null, pLiqC: number | null, pLiqD: number, np: number,
): (number | null)[] | null {
  if (!(cs && ds && pLiqC && np - i0 > 1)) return null;
  const ratios: (number | null)[] = new Array(np - i0);
  ratios[0] = 1;
  for (let i = i0 + 1; i < np; i++) {
    const cr = pLiqC > 0 ? cs[i] / pLiqC : null;
    const dr = pLiqD > 0 ? ds[i] / pLiqD : null;
    ratios[i - i0] = cr != null && dr != null && dr > 0 ? cr / dr : null;
  }
  return ratios;
}

export function buildCensusInput<R extends CensusInputFields = EvidenceRow>(row: R, prices: Oct10Prices,
  opts: CensusInputOptions<R> = {}): CensusRowInput<R> {
  if (prices.stepSeconds !== CENSUS_STEP_S) {
    throw new Error(`prices-1m.json stepSeconds ${prices.stepSeconds} != ${CENSUS_STEP_S}`);
  }
  const alignment = opts.alignment ?? 'blockN';
  const anchor = opts.anchor ?? 'chainlink';
  const np = prices.columns.ethOracle.length;
  const i0 = row.t0Index;
  const cs = censusSeriesFor(row.collSymbol, prices);
  const ds = censusSeriesFor(row.debtSymbol, prices);
  const missing: string[] = [];

  // p_liq per leg (build-evidence.ts:582-587). p_state enters only through the rebase, which the committed USD
  // values already carry (build-evidence.ts:610-613), and through the anchored CHANGE below.
  let pLiqC: number | null = alignment === 'blockN' ? row.pLiqColl : row.pStateColl;
  let pLiqD: number = alignment === 'blockN' ? row.pLiqDebt : row.pStateDebt;
  // A stable leg's p is exactly 1 (build-evidence.ts:320), so it carries no rounding.
  let relC = pLiqC && !CENSUS_STABLES.has(row.collSymbol) ? ROUND_HALF.px6 / pLiqC : 0;
  let relD = CENSUS_STABLES.has(row.debtSymbol) ? 0 : ROUND_HALF.px6 / pLiqD;

  if (anchor === 'aaveImplied') {
    // build-evidence.ts:596-608: level from Aave's own price, CHANGE across the block from the round log.
    if (row.aaveImpliedColl !== null && row.pStateColl !== null && row.pStateColl > 0 && row.pLiqColl !== null) {
      const move = alignment === 'blockN' ? row.pLiqColl / row.pStateColl : 1;
      pLiqC = row.aaveImpliedColl * move;
      relC = ROUND_HALF.px8 / row.aaveImpliedColl + 2 * ROUND_HALF.px6 / row.pStateColl;
    }
    if (!CENSUS_STABLES.has(row.debtSymbol) && row.pStateDebt > 0) {
      const iD = opts.impliedDebtPx ? opts.impliedDebtPx(row) : undefined;
      if (iD === undefined) missing.push('aaveImpliedDebt');
      else if (iD !== null) {
        const move = alignment === 'blockN' ? row.pLiqDebt / row.pStateDebt : 1;
        pLiqD = iD * move;
        relD = ROUND_HALF.px8 / iD + 2 * ROUND_HALF.px6 / row.pStateDebt;
      }
    }
  }

  // USD basis: the committed rebased values (headline) or the block N-1 snapshot (alignment corner,
  // build-evidence.ts:610-613 with rebase = 1).
  const collateralUsd = alignment === 'blockN' ? row.collateralUsd : row.snapshotCollateralUsd;
  const debtUsd = alignment === 'blockN' ? row.debtUsd : row.snapshotDebtUsd;

  if (!(debtUsd > 0 && collateralUsd > 0)) missing.push('usd_below_cent');
  let line = estimateLine(row, opts.lineMode ?? 'hf');
  // In the alignment corner the walk reads the snapshot USD values themselves, so the hf line is coupled to them.
  if (alignment === 'blockNMinus1' && line.source === 'hf_snapshot') {
    line = { ...line, coupled: true, relErr: ROUND_HALF.hf6 / row.healthFactor };
    // (valueRelErr is unchanged: the value is the same hf x snapshot D / C.)
  }
  const ratios = buildRatios(i0, cs, ds, pLiqC, pLiqD, np);
  const walk: CureWalkInput = {
    debtUsd,
    collateralUsd,
    line: line.value,
    band: CENSUS_BAND,
    delaySeconds: CENSUS_DELAY_S,
    stepSeconds: prices.stepSeconds,
    gap: CENSUS_GAP,
    ratios,
    debtMinimumUsd: CENSUS_DEBT_MIN_USD,
    maxSales: CENSUS_MAX_SALES,
    maxRepayPerSaleUsd: opts.maxRepayPerSaleUsd,
  };
  return {
    key: censusKey(row),
    row,
    i0,
    t0Ts: row.t0Ts,
    stepSeconds: prices.stepSeconds,
    walk,
    line,
    pLiqColl: pLiqC,
    pLiqDebt: pLiqD,
    ratioRelErr: ratios ? relC + relD : 0,
    usdErr: ROUND_HALF.usd,
    collClass: censusPriceClass(row.collSymbol),
    missing,
    alignment,
    anchor,
  };
}

// --------------------------------------------------------------------------------------- the engine seam

/**
 * What an engine returns for one census row. `closedUsd`, `closedAtIndex` (grid steps from t0, first sale) and
 * `sales` are required; the rest are compared only when present (a spec-mechanism engine has its own outcome names).
 */
export interface CensusEngineOutput {
  closedUsd: number;
  closedAtIndex: number | null;
  sales: number;
  breaches?: number | null;
  outcome?: string | null;
  oneRepayUsd?: number | null;
  excluded?: boolean | null;
  minutesToFirstCure?: number | null;
  extra?: Record<string, unknown>;
}

/** What an engine callback receives: the rebuilt census input plus the same row as a Tick path and an E = 0 position. */
export interface CensusEngineInput extends CensusRowInput {
  /** Null when the row has no price series (the census then takes one repay at t0). */
  path: PricePath | null;
  position: MembranePositionInit;
}

export type CensusEngine = (input: CensusEngineInput) => CensusEngineOutput;

/** Attach the Tick view and the E = 0 position to a rebuilt input. */
export function toEngineInput(input: CensusRowInput): CensusEngineInput {
  return { ...input, path: censusTickPath(input), position: censusPositionInit(input) };
}

/** The census_compat result for one row: every field evidence.json publishes for the walk. */
export interface CensusCompatResult extends CensusEngineOutput {
  outcome: string;
  breaches: number;
  oneRepayUsd: number;
  excluded: boolean;
  minutesToFirstCure: number | null;
  priced: boolean;
  collClass: PriceClass;
  ltv0: number;
}

/**
 * Run the census mechanism (vendored cureWalk) on one rebuilt input. `over` overrides walk fields the same way the
 * census sweeps do (build-evidence.ts:1476-1481: `cureWalk({ ...w, ...over })`).
 */
export function censusCompatRun(input: CensusRowInput<CensusInputFields>, over: Partial<CureWalkInput> = {}): CensusCompatResult {
  const w: CureWalkInput = { ...input.walk, ...over };
  const walk: CureWalkResult = cureWalk(w);
  const ltv0 = w.debtUsd / w.collateralUsd;
  return {
    outcome: walk.outcome,
    closedAtIndex: walk.closedAtIndex,
    breaches: walk.breaches,
    sales: walk.sales,
    minutesToFirstCure: walk.minutesToFirstCure,
    closedUsd: walk.closedUsd,
    // build-evidence.ts:624-629 — note: always at the HEADLINE floor, never the swept one.
    oneRepayUsd: membraneRepayValue(w.debtUsd, w.collateralUsd, Math.max(0, w.line - CENSUS_GAP), CENSUS_DEBT_MIN_USD),
    excluded: ltv0 <= w.line, // build-evidence.ts:615-617
    priced: w.ratios != null, // build-evidence.ts:763
    collClass: input.collClass,
    ltv0,
  };
}

/** The census_compat mechanism as a CensusEngine (E = 0, no fee, every-minute calls). */
export const censusCompatEngine: CensusEngine = (input) => censusCompatRun(input);

/**
 * The per-row `cure` diagnostic (build-evidence.ts:694-719): best LTV over a fixed 8 h look-ahead. Not the walk.
 * Returned unrounded except where the census rounds (bestLtv / endLtv at 5 dp).
 */
export function censusCureDiagnostic(input: CensusRowInput<CensusInputFields>): EvidenceCure | null {
  const ratios = input.walk.ratios;
  if (!ratios) return null;
  const ltv0 = input.walk.debtUsd / input.walk.collateralUsd;
  const lt = input.walk.line;
  const i1 = Math.min(ratios.length - 1, Math.round(CENSUS_DELAY_S / input.stepSeconds));
  if (!(i1 > 0)) return null;
  let best = Infinity;
  let bestMin = 0;
  let last = 1;
  for (let i = 0; i <= i1; i++) {
    const r = ratios[i] ?? last;
    last = r;
    const ltv = ltv0 / r;
    if (ltv < best) {
      best = ltv;
      bestMin = (i * input.stepSeconds) / 60;
    }
  }
  const end = ltv0 / (ratios[i1] ?? last);
  return {
    curedInWindow: best <= lt,
    healthyAt8h: end <= lt,
    minutesToCure: best <= lt ? bestMin : null,
    bestLtv: +best.toFixed(5),
    endLtv: +end.toFixed(5),
  };
}

// --------------------------------------------------------------------------- views for other engines (E = 0)

/**
 * The row as a Tick path, for engines written against src/common/contracts.ts. One tick per grid minute from t0;
 * collateralPx is the census ratio (collateral value in debt units relative to t0, gaps carried forward as
 * curePath.ts:391 does), so collateral value at tick i = collateralUnits x collateralPx = collateralUsd x ratio[i]
 * and the debt stays at debtUsd (the census holds debt value constant and folds a volatile debt leg into the ratio,
 * curePath.ts:78-81). marketPx = collateralPx: the census sells at the oracle value (curePath.ts:369-374).
 * Null when the row has no series (the census takes one repay at t0 for it).
 */
export function censusTickPath(input: CensusRowInput): PricePath | null {
  const ratios = input.walk.ratios;
  if (!ratios) return null;
  const ticks: Tick[] = new Array(ratios.length);
  let last = 1;
  for (let i = 0; i < ratios.length; i++) {
    const raw = ratios[i];
    const r = raw == null || !(raw > 0) ? last : raw;
    last = r;
    ticks[i] = {
      block: input.i0 + i, // CENSUS_SYNTHETIC_BLOCK
      ts: input.t0Ts + i * input.stepSeconds,
      collateralPx: r,
      marketPx: r,
    };
  }
  return { id: `census:${input.key}`, ticks, proxy: CENSUS_PATH_PROXY, proxyErrUsd: null };
}

/** The row as a position for an engine run with E = 0 (deployedUsd = 0: the census credits no recall). */
export function censusPositionInit(input: CensusRowInput): MembranePositionInit {
  return {
    owner: input.key,
    collateralUnits: input.walk.collateralUsd,
    debtUsd: input.walk.debtUsd,
    deployedUsd: 0,
  };
}

// ------------------------------------------------------------------------------ rounding-box perturbations

/**
 * One corner of the committed-input rounding box. Each entry is a signed multiple of that input's half-width:
 * hf → healthFactor's 6th decimal (plus the snapshot cents when the line is not coupled), debt / coll → the walk's
 * USD cents, px → the 6 dp rounding of pLiqColl / pLiqDebt applied to every ratio cell after t0.
 */
export interface Perturbation {
  hf?: -1 | 0 | 1;
  debt?: -1 | 0 | 1;
  coll?: -1 | 0 | 1;
  px?: -1 | 0 | 1;
}

/** The walk input at one corner of the rounding box (used to classify mismatches; never to produce outputs). */
export function perturbWalk(input: CensusRowInput, p: Perturbation): CureWalkInput {
  const w = input.walk;
  const debtUsd = w.debtUsd + (p.debt ?? 0) * input.usdErr;
  const collateralUsd = w.collateralUsd + (p.coll ?? 0) * input.usdErr;
  const hfScale = 1 + (p.hf ?? 0) * input.line.relErr;
  // Coupled rows: the line is hf x D / C on the SAME (perturbed) D and C the walk reads (see LineEstimate).
  const line = input.line.coupled && w.debtUsd > 0 && w.collateralUsd > 0
    ? (input.line.value * hfScale * (debtUsd / w.debtUsd)) / (collateralUsd / w.collateralUsd)
    : input.line.value * hfScale;
  const s = 1 + (p.px ?? 0) * input.ratioRelErr;
  const ratios = w.ratios && (p.px ?? 0) !== 0
    ? w.ratios.map((r, i) => (i === 0 || r == null ? r : r * s))
    : w.ratios;
  return { ...w, line, debtUsd, collateralUsd, ratios };
}
