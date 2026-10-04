// Loaders for membrane-app's committed Oct 10 2025 data (The-Membrane/membrane-app, branch evm-migration @ 28c674d),
// pinned in .cache/membrane-app/public/data/oct10-2025/. Spec §7.2 (loader contract, :844-864), §8.1 (:902-917).
//
// Semantics (M = membrane-app@28c674d):
//  - prices-1m.json: columnar series { startTs, stepSeconds, count, columns, carried, meta }. Minute i ↔
//    ts = startTs + 60·i (startTs 1760054400, count 2880). An ORACLE cell (ethOracle, btcOracle, stethEthOracle,
//    wstethOracle) is the last Chainlink round with updated_at_ts ≤ startTs + 60·i — the round in force at the minute
//    START (meta.oracleSemantics = "minute-start-in-force"; README.md caveat 0). Spot columns (ethSpot, btcSpot,
//    usdeSpot and their *Low) are Binance 1m klines; usdeOnchain is a Curve USDe/USDC quote for a 1 USDe clip.
//    `carried[col][i] = 1` when minute i opened on the same round as minute i−1 (minute 0 carried by definition).
//    A null is a gap, never filled in storage; reads forward-fill (M:lib/position-sim/scenario.ts:121-129).
//    wstethOracle = ethOracle × 1.215989 (meta.wstethSemantics) — NOT stethEthOracle × ethOracle. The comment in
//    M:lib/position-sim/scenario.ts:46-53 says "composite (stETH/ETH) x (ETH/USD)"; the data file's own meta wins.
//  - manifest.json: window, per-series attribution, caveats (M:scripts/build-oct10-dataset.ts).
//  - protocols.json: Aave v3 params (WETH, WBTC, wstETH, USDC, USDT only) and Morpho market params read at block
//    23,543,615 (ts 1760054399); measured repay distributions; oracle-lag report; USDe exit-liquidity summary.
//  - evidence.json: the oct10 census (gate 1 target). cohort rows are per (chain, user) and built in
//    M:scripts/build-evidence.ts:722-775; field meanings are copied onto EvidenceRow below.
//
// The symbol → series map is M:lib/position-sim/scenario.ts:40-59 verbatim (oracle, not spot; HELD_AT_ONE at $1).

import type { PricePath as TickPath, Tick } from '../common/contracts.ts';
import { BlockClock, cachePath, readJson, type BlockAnchor } from './util.ts';
import { E1_ANCHORS } from './events.ts';
import { kaskadBlockAnchors } from './kaskad.ts';

export const MEMBRANE_APP_SOURCE = 'The-Membrane/membrane-app@28c674d (evm-migration)';
export const OCT10_START_TS = 1_760_054_400;
export const OCT10_STEP_S = 60;
export const OCT10_COUNT = 2_880;

const dir = () => cachePath('membrane-app', 'public', 'data', 'oct10-2025');

export interface Oct10Series {
  startTs: number;
  stepSeconds: number;
  count: number;
  columns: Record<string, (number | null)[]>;
  carried: Record<string, number[]>;
  meta: Record<string, unknown>;
}

export interface Oct10Manifest {
  name: string; windowStartUtc: string; windowEndUtc: string; windowStartTs?: number; resolution: string;
  generatedAt?: string; generatedBy?: string;
  sources: { series: string; source: string; file: string }[];
  caveats: string[];
}

/** membrane-app's own PricePath shape (M:lib/position-sim/types.ts:106-113), provenance flattened to a label. */
export interface Oct10PricePath {
  startTs: number;
  stepSeconds: number;
  count: number;
  series: Record<string, (number | null)[]>;
  provenance: { kind: 'dataset'; label: string; detail: string };
}

export const ORACLE_COLUMNS: readonly string[] = ['ethOracle', 'btcOracle', 'stethEthOracle', 'wstethOracle'];

/** M:lib/position-sim/scenario.ts:40-55. A symbol absent here and from HELD_AT_ONE is unpriced. */
export const SYMBOL_TO_SERIES: Readonly<Record<string, string>> = {
  WETH: 'ethOracle',
  ETH: 'ethOracle',
  WBTC: 'btcOracle',
  cbBTC: 'btcOracle',
  USDe: 'usdeSpot',
  wstETH: 'wstethOracle',
};

/** M:lib/position-sim/scenario.ts:57-59: stablecoins held at $1 across the window. */
export const HELD_AT_ONE: readonly string[] = ['USDC', 'USDT', 'DAI', 'USDS', 'GHO', 'sDAI', 'sUSDS'];

/**
 * This module's choice (not in membrane-app): the series used as Tick.marketPx (a sale price) per symbol. ETH/BTC
 * legs use Binance spot; USDe uses the on-chain Curve 1-unit quote (a MARGINAL quote, not size; README caveat 2).
 * Symbols absent here get marketPx = null.
 */
export const MARKET_SERIES: Readonly<Record<string, string>> = {
  WETH: 'ethSpot', ETH: 'ethSpot', WBTC: 'btcSpot', cbBTC: 'btcSpot', USDe: 'usdeOnchain',
};

export function loadOct10Series(): Oct10Series {
  const s = readJson<Oct10Series>(`${dir()}/prices-1m.json`);
  if (s.startTs !== OCT10_START_TS || s.stepSeconds !== OCT10_STEP_S || s.count !== OCT10_COUNT) {
    throw new Error(`membrane-app: unexpected grid ${s.startTs}/${s.stepSeconds}/${s.count}`);
  }
  for (const [k, col] of Object.entries(s.columns)) if (col.length !== s.count) throw new Error(`membrane-app: column ${k} length ${col.length}`);
  for (const [k, col] of Object.entries(s.carried)) if (col.length !== s.count) throw new Error(`membrane-app: carried ${k} length ${col.length}`);
  if (s.meta.oracleSemantics !== 'minute-start-in-force') throw new Error('membrane-app: oracle cells are not minute-start-in-force');
  return s;
}

export function loadOct10Manifest(): Oct10Manifest {
  return readJson<Oct10Manifest>(`${dir()}/manifest.json`);
}

export interface Oct10Protocols {
  readBlock: number;
  readBlockTimestamp: number;
  chain: string;
  aaveV3: { provenance: string; reserves: Record<string, { decimals: number; ltvPct: number; liquidationThresholdPct: number; liquidationBonusPct: number; liquidationPenaltyPct: number; usageAsCollateralEnabled: boolean; borrowingEnabled: boolean }>; [k: string]: unknown };
  morphoBlue: { provenance: string; markets: Record<string, { loanSymbol: string; collateralSymbol: string; loanToken: string; collateralToken: string; oracle: string; lltvPct: number; [k: string]: unknown }>; [k: string]: unknown };
  measuredLiquidations: Record<string, { events: number; meanRepayFraction: number; medianRepayFraction: number; shareFullLiquidations: number; buckets: Record<string, number>; note: string }>;
  oracleBehaviour: Record<string, unknown>;
  usdeExitLiquidity: Record<string, unknown>;
}

export function loadOct10Protocols(): Oct10Protocols {
  return readJson<Oct10Protocols>(`${dir()}/protocols.json`);
}

/** One census row (M:scripts/build-evidence.ts:722-775). USD at the census' own prices. */
export interface EvidenceRow {
  chain: string;
  user: string;
  /** Aave liquidation events of this account in the window. */
  events: number;
  /** Grid index of t0 in prices-1m.json; closedAtIndex is relative to this. */
  t0Index: number;
  t0Ts: number;
  /** The liquidating block. */
  block: number;
  /** Collateral/debt prices at block N−1 state (pState*) and at the liquidation-minute print (pLiq*); rebase = pLiq/pState. */
  pStateColl: number | null; pLiqColl: number | null; pStateDebt: number; pLiqDebt: number;
  /** Aave's own collateral price at N−1 when ≥ 2 users' snapshots agree to 1e-6. */
  aaveImpliedColl: number | null; aaveImpliedCollUsers: number | null;
  /** impliedColl / (Chainlink round in force at N−1) − 1. */
  anchorResidual: number | null;
  /** Modelled basis: block−1 state rebased to the liquidation-minute print. */
  collateralUsd: number; debtUsd: number;
  /** What the enriched CSV read at block−1 (provenance). */
  snapshotCollateralUsd: number; snapshotDebtUsd: number;
  rebaseColl: number; rebaseDebt: number;
  healthFactor: number;
  /** The account's own liquidation line, LT = hf × debt / coll. */
  liqLine: number;
  ltv0: number; ltv0Snapshot: number;
  excluded: boolean;
  collSymbol: string; debtSymbol: string;
  /** exact | stableFlat | proxied | unpriced: what the collateral leg was priced through. */
  collClass: string;
  /** True when the full cure model applies (the collateral leg has a series). */
  priced: boolean;
  aaveClosedUsd: number; membraneClosedUsd: number; membraneOneRepayUsd: number;
  aaveClosedFrac: number; membraneClosedFrac: number;
  outcome: string;
  closedAtIndex: number | null;
  minutesToFirstCure: number | null;
  breaches: number;
  sales: number;
  cure: { curedInWindow: boolean; healthyAt8h: boolean; minutesToCure: number | null; bestLtv: number; endLtv: number } | null;
}

export interface Oct10Evidence {
  meta: Record<string, unknown> & { accounts: number; cohortRows: number; sourceEvents: number };
  debt: Record<string, unknown>;
  time: Record<string, unknown>;
  byAsset: Record<string, unknown>;
  cohort: EvidenceRow[];
}

export function loadOct10Evidence(): Oct10Evidence {
  const e = readJson<Oct10Evidence>(`${dir()}/evidence.json`);
  if (!Array.isArray(e.cohort)) throw new Error('membrane-app: evidence.cohort is not an array');
  return e;
}

/** Median |residual| of the round log vs Aave's own per-block prices under the headline rule (meta.anchor, N−1). */
export function oct10OracleResidual(e: Oct10Evidence = loadOct10Evidence()): { medianAbs: number; p90Abs: number; points: number; exactMatches: number } {
  const a = (e.meta as unknown as { anchor: { residualByBlockRule: Record<string, { points: number; medianAbsPct: number; p90AbsPct: number }>; exactMatchToAnyRound: number } }).anchor;
  const r = a.residualByBlockRule['N-1']!;
  return { medianAbs: r.medianAbsPct / 100, p90Abs: r.p90AbsPct / 100, points: r.points, exactMatches: a.exactMatchToAnyRound };
}

// ---------------------------------------------------------------------------------------------------------------
// Grid helpers (spec §7.2 :858-860)
// ---------------------------------------------------------------------------------------------------------------

export function tsOfIndex(i: number, s: Pick<Oct10Series, 'startTs' | 'stepSeconds'> = { startTs: OCT10_START_TS, stepSeconds: OCT10_STEP_S }): number {
  return s.startTs + s.stepSeconds * i;
}

/** Grid index whose minute contains ts (floor); null outside the window. */
export function indexOfTs(ts: number, s: Pick<Oct10Series, 'startTs' | 'stepSeconds' | 'count'> = { startTs: OCT10_START_TS, stepSeconds: OCT10_STEP_S, count: OCT10_COUNT }): number | null {
  const i = Math.floor((ts - s.startTs) / s.stepSeconds);
  return i < 0 || i >= s.count ? null : i;
}

/** Forward-filled read (M:lib/position-sim/scenario.ts:121-129): the last non-null at or before i. */
export function priceAt(series: readonly (number | null)[], i: number): number | null {
  for (let k = Math.min(i, series.length - 1); k >= 0; k--) {
    const v = series[k];
    if (v !== null && v !== undefined) return v;
  }
  return null;
}

/** Count of null cells per column (gaps are data, not errors). */
export function nullCounts(s: Oct10Series): Record<string, number> {
  const out: Record<string, number> = {};
  for (const [k, col] of Object.entries(s.columns)) out[k] = col.filter((v) => v === null).length;
  return out;
}

/** Minutes that carried a fresh print (carried[i] = 0) per oracle column. */
export function freshPrintCounts(s: Oct10Series): Record<string, number> {
  const out: Record<string, number> = {};
  for (const [k, col] of Object.entries(s.carried)) out[k] = col.filter((v) => v === 0).length;
  return out;
}

/** M:lib/position-sim/scenario.ts:90-119: a path over exactly the symbols asked for, plus the unpriced ones. */
export function buildOct10PricePath(s: Oct10Series, manifest: Oct10Manifest, symbols: readonly string[]): { path: Oct10PricePath; unpriced: string[] } {
  const out: Record<string, (number | null)[]> = {};
  const unpriced: string[] = [];
  for (const sym of [...new Set(symbols)]) {
    const col = SYMBOL_TO_SERIES[sym];
    if (col && s.columns[col]) out[sym] = s.columns[col]!;
    else if (HELD_AT_ONE.includes(sym)) out[sym] = new Array<number | null>(s.count).fill(1);
    else unpriced.push(sym);
  }
  return {
    path: {
      startTs: s.startTs, stepSeconds: s.stepSeconds, count: s.count, series: out,
      provenance: {
        kind: 'dataset',
        label: 'measured Oct 10 2025 · 1m candles',
        detail: `${manifest.windowStartUtc} → ${manifest.windowEndUtc}, Chainlink oracle rounds + Binance 1m klines. ${manifest.caveats.length} recorded caveats.`,
      },
    },
    unpriced,
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Block clock for the minute grid
// ---------------------------------------------------------------------------------------------------------------

/**
 * (block, ts) anchors available offline for Oct 10: protocols.json readBlock, the kaskad E1 anchors, and by default
 * every kaskad liquidation / ETH-round (block, ts) pair inside EV-1 (kaskadBlockAnchors). Pass `extra` to replace
 * the kaskad pairs.
 */
export function oct10BlockClock(extra: readonly BlockAnchor[] = kaskadBlockAnchors()): BlockClock {
  const p = loadOct10Protocols();
  return new BlockClock([
    { block: p.readBlock, ts: p.readBlockTimestamp, source: 'membrane-app protocols.json readBlock' },
    { block: E1_ANCHORS.firstAaveLiquidation.block, ts: E1_ANCHORS.firstAaveLiquidation.ts, source: 'kaskad oct10-liquidations.json' },
    { block: E1_ANCHORS.ethLow.block, ts: E1_ANCHORS.ethLow.ts, source: 'kaskad oct10-ethusd.json low' },
    ...extra,
  ]);
}

export interface Oct10TickPathResult {
  path: TickPath;
  /** Grid indices skipped because the collateral price was null even after forward fill. */
  skipped: number[];
  /** Symbols with no series (path is empty then). */
  unpriced: string[];
  /** Grid minutes whose oracle cell carried the previous round (no fresh print), when the collateral is oracle-priced. */
  carriedMinutes: number;
  labels: string[];
}

/**
 * A block-clock PricePath for one (collSymbol, debtSymbol) pair over the minute grid. collateralPx = coll / debt price
 * (= USD when the debt is held at $1); marketPx from MARKET_SERIES (null when absent); each tick's block is
 * interpolated from `clock` (estimated). Minute-start-in-force semantics carry over: tick i holds the round in force
 * when minute i began. `proxyErrUsd` stays null; the census' oracle residual is reported in labels
 * (oct10OracleResidual) because it is a fraction of price, not a USD amount.
 */
export function buildOct10TickPath(collSymbol: string, debtSymbol: string, opts: {
  series?: Oct10Series; clock?: BlockClock; fromIndex?: number; toIndex?: number;
} = {}): Oct10TickPathResult {
  const s = opts.series ?? loadOct10Series();
  const clock = opts.clock ?? oct10BlockClock();
  const from = opts.fromIndex ?? 0;
  const to = opts.toIndex ?? s.count - 1;
  const col = (sym: string): (number | null)[] | null => {
    const c = SYMBOL_TO_SERIES[sym];
    if (c && s.columns[c]) return s.columns[c]!;
    if (HELD_AT_ONE.includes(sym)) return new Array<number | null>(s.count).fill(1);
    return null;
  };
  const cc = col(collSymbol);
  const dc = col(debtSymbol);
  const unpriced = [cc ? null : collSymbol, dc ? null : debtSymbol].filter((x): x is string => x !== null);
  const id = `EV-1:oct10:${collSymbol}/${debtSymbol}`;
  const labels = [
    `source ${MEMBRANE_APP_SOURCE} prices-1m.json`,
    'oracle cells = Chainlink round in force at the minute start (no lookahead)',
    'tick blocks interpolated from (block, ts) anchors [estimated]',
  ];
  if (!cc || !dc) return { path: { id, ticks: [], proxy: 'none', proxyErrUsd: null }, skipped: [], unpriced, carriedMinutes: 0, labels };
  const mcol = MARKET_SERIES[collSymbol] ? s.columns[MARKET_SERIES[collSymbol]!] ?? null : null;
  const oracleCol = SYMBOL_TO_SERIES[collSymbol];
  const carried = oracleCol && s.carried[oracleCol] ? s.carried[oracleCol]! : null;
  const ticks: Tick[] = [];
  const skipped: number[] = [];
  let carriedMinutes = 0;
  for (let i = from; i <= to; i++) {
    const pc = priceAt(cc, i);
    const pd = priceAt(dc, i);
    if (pc === null || pd === null || pd === 0) { skipped.push(i); continue; }
    const ts = tsOfIndex(i, s);
    const mpx = mcol ? priceAt(mcol, i) : null;
    if (carried && carried[i] === 1) carriedMinutes++;
    ticks.push({ block: clock.blockAt(ts).block, ts, collateralPx: pc / pd, marketPx: mpx === null ? null : mpx / pd });
  }
  if (!HELD_AT_ONE.includes(debtSymbol)) labels.push(`collateralPx is in ${debtSymbol} units (debt not held at $1)`);
  if (collSymbol === 'USDe') labels.push('USDe priced from Binance spot (usdeSpot), not an oracle (spec §7.2 :861)');
  return { path: { id, ticks, proxy: 'none', proxyErrUsd: null }, skipped, unpriced, carriedMinutes, labels };
}
