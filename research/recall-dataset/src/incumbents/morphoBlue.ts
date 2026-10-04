// Morpho Blue liquidation for the incumbent legs (spec §8.2 "Incumbent legs", §4.5 "Liquidation loss", §6.4 261.7 bps).
// Source: morpho-org/morpho-blue@8e26ca6a8d (HEAD on 2026-10-04):
//   BLUE = src/Morpho.sol;  BC = src/libraries/ConstantsLib.sol;  SM = src/libraries/SharesMathLib.sol;  ML = src/libraries/MathLib.sol
// Two layers:
//   - exact bigint port of `liquidate` and `_isHealthy` on raw units, for replaying real positions and logs;
//   - a float rule-based liquidator for synthetic paths and clones (spec §8.2): full close at the first tick where HF < 1
//     (or a stated partial fraction), priced at the oracle on the tick.

import type { Tick } from '../common/contracts.ts';
import type { RateStep } from '../venues/math.ts';
import { growthFactor, rateAt, divUp } from '../venues/math.ts';

export const MORPHO_BLUE_SOURCE = 'morpho-org/morpho-blue@8e26ca6a8d';

export const WAD = 10n ** 18n;
/** `ORACLE_PRICE_SCALE = 1e36` (BC:8). */
export const ORACLE_PRICE_SCALE = 10n ** 36n;
/** `LIQUIDATION_CURSOR = 0.3e18` (BC:11). */
export const LIQUIDATION_CURSOR = 0.3;
export const LIQUIDATION_CURSOR_WAD = 3n * 10n ** 17n;
/** `MAX_LIQUIDATION_INCENTIVE_FACTOR = 1.15e18` (BC:14). */
export const MAX_LIQUIDATION_INCENTIVE_FACTOR = 1.15;
export const MAX_LIQUIDATION_INCENTIVE_FACTOR_WAD = 115n * 10n ** 16n;
/** `VIRTUAL_SHARES = 1e6`, `VIRTUAL_ASSETS = 1` (SM:41, 45). */
export const VIRTUAL_SHARES = 10n ** 6n;
export const VIRTUAL_ASSETS = 1n;

/** LIF = min(1.15, 1/(1 − 0.3·(1 − LLTV))) = min(1.15, 1/(0.3·LLTV + 0.7)) (BLUE:365-369). LLTV 0.915 → 1.026167. */
export function liquidationIncentiveFactor(lltv: number): number {
  return Math.min(MAX_LIQUIDATION_INCENTIVE_FACTOR, 1 / (1 - LIQUIDATION_CURSOR * (1 - lltv)));
}

/** The same in WAD with the contract's rounding: WAD.wDivDown(WAD − CURSOR.wMulDown(WAD − lltv)). */
export function liquidationIncentiveFactorWad(lltvWad: bigint): bigint {
  const denom = WAD - (LIQUIDATION_CURSOR_WAD * (WAD - lltvWad)) / WAD;
  const lif = (WAD * WAD) / denom;
  return lif < MAX_LIQUIDATION_INCENTIVE_FACTOR_WAD ? lif : MAX_LIQUIDATION_INCENTIVE_FACTOR_WAD;
}

// ---- SharesMathLib (SM:47-65) ----
export function toSharesDown(assets: bigint, totalAssets: bigint, totalShares: bigint): bigint {
  return (assets * (totalShares + VIRTUAL_SHARES)) / (totalAssets + VIRTUAL_ASSETS);
}
export function toAssetsDown(shares: bigint, totalAssets: bigint, totalShares: bigint): bigint {
  return (shares * (totalAssets + VIRTUAL_ASSETS)) / (totalShares + VIRTUAL_SHARES);
}
export function toSharesUp(assets: bigint, totalAssets: bigint, totalShares: bigint): bigint {
  return divUp(assets * (totalShares + VIRTUAL_SHARES), totalAssets + VIRTUAL_ASSETS);
}
export function toAssetsUp(shares: bigint, totalAssets: bigint, totalShares: bigint): bigint {
  return divUp(shares * (totalAssets + VIRTUAL_ASSETS), totalShares + VIRTUAL_SHARES);
}

export interface MorphoMarketRaw {
  totalSupplyAssets: bigint;
  totalSupplyShares: bigint;
  totalBorrowAssets: bigint;
  totalBorrowShares: bigint;
}
export interface MorphoPositionRaw { collateral: bigint; borrowShares: bigint }

/** Debt of a position, rounded up (BLUE:532-533). */
export function borrowedAssetsRaw(p: MorphoPositionRaw, m: MorphoMarketRaw): bigint {
  return toAssetsUp(p.borrowShares, m.totalBorrowAssets, m.totalBorrowShares);
}

/** collateral.mulDivDown(price, 1e36).wMulDown(lltv) (BLUE:534-536). */
export function maxBorrowRaw(p: MorphoPositionRaw, collateralPrice: bigint, lltvWad: bigint): bigint {
  return (((p.collateral * collateralPrice) / ORACLE_PRICE_SCALE) * lltvWad) / WAD;
}

/** `_isHealthy` (BLUE:527-539): maxBorrow ≥ borrowed. */
export function isHealthyRaw(p: MorphoPositionRaw, m: MorphoMarketRaw, collateralPrice: bigint, lltvWad: bigint): boolean {
  return maxBorrowRaw(p, collateralPrice, lltvWad) >= borrowedAssetsRaw(p, m);
}

export type MorphoLiquidateRevert = 'INCONSISTENT_INPUT' | 'HEALTHY_POSITION' | 'UNDERFLOW';

export interface MorphoLiquidateRaw {
  ok: true;
  seizedAssets: bigint;
  repaidShares: bigint;
  repaidAssets: bigint;
  badDebtAssets: bigint;
  badDebtShares: bigint;
  market: MorphoMarketRaw;
  position: MorphoPositionRaw;
}

/**
 * `liquidate` (BLUE:347-417) after `_accrueInterest` (pass the accrued market). Exactly one of seizedAssets /
 * repaidShares is non-zero. Bad debt is realized when the position's collateral reaches 0 (BLUE:390-403).
 */
export function liquidateRaw(
  m: MorphoMarketRaw, p: MorphoPositionRaw, lltvWad: bigint, collateralPrice: bigint,
  seizedAssetsIn: bigint, repaidSharesIn: bigint,
): MorphoLiquidateRaw | { ok: false; reason: MorphoLiquidateRevert } {
  if ((seizedAssetsIn === 0n) === (repaidSharesIn === 0n)) return { ok: false, reason: 'INCONSISTENT_INPUT' };
  if (isHealthyRaw(p, m, collateralPrice, lltvWad)) return { ok: false, reason: 'HEALTHY_POSITION' };
  const lif = liquidationIncentiveFactorWad(lltvWad);
  let seizedAssets = seizedAssetsIn;
  let repaidShares = repaidSharesIn;
  if (seizedAssets > 0n) {
    const seizedAssetsQuoted = divUp(seizedAssets * collateralPrice, ORACLE_PRICE_SCALE);
    repaidShares = toSharesUp(divUp(seizedAssetsQuoted * WAD, lif), m.totalBorrowAssets, m.totalBorrowShares);
  } else {
    const assets = toAssetsDown(repaidShares, m.totalBorrowAssets, m.totalBorrowShares);
    seizedAssets = (((assets * lif) / WAD) * ORACLE_PRICE_SCALE) / collateralPrice;
  }
  const repaidAssets = toAssetsUp(repaidShares, m.totalBorrowAssets, m.totalBorrowShares);
  if (repaidShares > p.borrowShares || seizedAssets > p.collateral) return { ok: false, reason: 'UNDERFLOW' };
  const pos: MorphoPositionRaw = { collateral: p.collateral - seizedAssets, borrowShares: p.borrowShares - repaidShares };
  const mk: MorphoMarketRaw = {
    ...m,
    totalBorrowShares: m.totalBorrowShares - repaidShares,
    totalBorrowAssets: m.totalBorrowAssets > repaidAssets ? m.totalBorrowAssets - repaidAssets : 0n,
  };
  let badDebtShares = 0n;
  let badDebtAssets = 0n;
  if (pos.collateral === 0n) {
    badDebtShares = pos.borrowShares;
    const up = toAssetsUp(badDebtShares, mk.totalBorrowAssets, mk.totalBorrowShares);
    badDebtAssets = mk.totalBorrowAssets < up ? mk.totalBorrowAssets : up;
    mk.totalBorrowAssets -= badDebtAssets;
    mk.totalSupplyAssets -= badDebtAssets;
    mk.totalBorrowShares -= badDebtShares;
    pos.borrowShares = 0n;
  }
  return { ok: true, seizedAssets, repaidShares, repaidAssets, badDebtAssets, badDebtShares, market: mk, position: pos };
}

// ---------------------------------------------------------------------------------------------------------------------
// Float liquidation and the rule-based liquidator (synthetic paths)
// ---------------------------------------------------------------------------------------------------------------------

/** HF = collateral·price·LLTV / debt, the float form of `_isHealthy`. +∞ with no debt. */
export function morphoHealthFactor(collateralUnits: number, debtUsd: number, oraclePx: number, lltv: number): number {
  return debtUsd <= 0 ? Infinity : (collateralUnits * oraclePx * lltv) / debtUsd;
}

export interface MorphoLiquidationUsd {
  repaidUsd: number;
  seizedUnits: number;
  badDebtUsd: number;
  collateralAfter: number;
  debtAfter: number;
}

/**
 * One liquidation in USD terms (no share rounding): repay up to `repayUsd` (Infinity = the whole debt). If the
 * collateral cannot cover repay·LIF/price, seize all of it, repay collateral·price/LIF, and realize the rest as bad debt.
 */
export function morphoLiquidateUsd(collateralUnits: number, debtUsd: number, oraclePx: number, lltv: number, repayUsd: number): MorphoLiquidationUsd {
  if (!(oraclePx > 0)) throw new Error('morpho liquidate: oracle price must be > 0');
  const lif = liquidationIncentiveFactor(lltv);
  const want = Math.min(repayUsd, debtUsd);
  const seizeWanted = (want * lif) / oraclePx;
  if (seizeWanted < collateralUnits) {
    return { repaidUsd: want, seizedUnits: seizeWanted, badDebtUsd: 0, collateralAfter: collateralUnits - seizeWanted, debtAfter: debtUsd - want };
  }
  const repaid = (collateralUnits * oraclePx) / lif;
  const badDebt = Math.max(0, debtUsd - repaid);
  return { repaidUsd: repaid, seizedUnits: collateralUnits, badDebtUsd: badDebt, collateralAfter: 0, debtAfter: 0 };
}

export interface IncumbentLiquidationEvent {
  block: number;
  ts: number;
  oraclePx: number;
  marketPx: number | null;
  hfBefore: number;
  repaidUsd: number;
  seizedUnits: number;
  seizedValueOracleUsd: number;
  seizedValueMarketUsd: number | null;
  /** Seized value at the oracle minus debt repaid: the liquidator's incentive (and Aave's protocol fee). */
  bonusCostOracleUsd: number;
  protocolFeeUsd: number;
  badDebtUsd: number;
  /** Borrower equity lost = seized value − repaid − bad debt forgiven, at the oracle and at the market price. */
  borrowerLossOracleUsd: number;
  borrowerLossMarketUsd: number | null;
}

export interface IncumbentLiquidationTotals {
  repaidUsd: number;
  seizedUnits: number;
  seizedValueOracleUsd: number;
  seizedValueMarketUsd: number | null;
  bonusCostOracleUsd: number;
  protocolFeeUsd: number;
  badDebtUsd: number;
  borrowerLossOracleUsd: number;
  borrowerLossMarketUsd: number | null;
}

export function sumLiquidations(events: IncumbentLiquidationEvent[]): IncumbentLiquidationTotals {
  const t: IncumbentLiquidationTotals = {
    repaidUsd: 0, seizedUnits: 0, seizedValueOracleUsd: 0, seizedValueMarketUsd: 0, bonusCostOracleUsd: 0, protocolFeeUsd: 0,
    badDebtUsd: 0, borrowerLossOracleUsd: 0, borrowerLossMarketUsd: 0,
  };
  for (const e of events) {
    t.repaidUsd += e.repaidUsd;
    t.seizedUnits += e.seizedUnits;
    t.seizedValueOracleUsd += e.seizedValueOracleUsd;
    t.bonusCostOracleUsd += e.bonusCostOracleUsd;
    t.protocolFeeUsd += e.protocolFeeUsd;
    t.badDebtUsd += e.badDebtUsd;
    t.borrowerLossOracleUsd += e.borrowerLossOracleUsd;
    t.seizedValueMarketUsd = t.seizedValueMarketUsd === null || e.seizedValueMarketUsd === null ? null : t.seizedValueMarketUsd + e.seizedValueMarketUsd;
    t.borrowerLossMarketUsd = t.borrowerLossMarketUsd === null || e.borrowerLossMarketUsd === null ? null : t.borrowerLossMarketUsd + e.borrowerLossMarketUsd;
  }
  return t;
}

/**
 * How debt grows between ticks. `none` holds debt flat (an explicit choice the caller labels); `rate_path` compounds
 * the borrow APR in force (previous-step rule) with Morpho's Taylor form (ML:38-44; BLUE:489).
 */
export type DebtAccrual = { kind: 'none' } | { kind: 'rate_path'; steps: RateStep[] };

export interface MorphoRuleConfig {
  lltv: number;
  /**
   * The spec §8.2 rule is `full`: close the whole position at the first tick with HF < 1. `fraction` repays that share
   * of the debt at every tick while HF < 1 (a sensitivity; not a protocol rule).
   */
  mode: { kind: 'full' } | { kind: 'fraction'; fraction: number };
  accrual: DebtAccrual;
}

export interface IncumbentRuleResult {
  basis: string;
  lif: number;
  events: IncumbentLiquidationEvent[];
  totals: IncumbentLiquidationTotals;
  firstLiquidation: { block: number; ts: number } | null;
  end: { collateralUnits: number; debtUsd: number };
  /** Interest accrued over the path (0 under accrual none). */
  interestUsd: number;
}

function accrue(debt: number, fromTs: number, toTs: number, accrual: DebtAccrual): number {
  if (accrual.kind === 'none' || debt <= 0 || toTs <= fromTs) return debt;
  const apr = rateAt(accrual.steps, fromTs);
  if (apr === null) throw new Error(`accrual: no borrow-rate step at or before ${fromTs}`);
  return debt * growthFactor(apr, toTs - fromTs, 'morpho_taylor');
}

/** Rule-based Morpho Blue liquidator over a price path (spec §8.2, synthetic paths and clones). */
export function morphoRuleLiquidator(
  ticks: Tick[], start: { collateralUnits: number; debtUsd: number }, cfg: MorphoRuleConfig,
): IncumbentRuleResult {
  if (cfg.mode.kind === 'fraction' && !(cfg.mode.fraction > 0 && cfg.mode.fraction <= 1)) throw new Error('morpho rule: fraction must be in (0, 1]');
  const lif = liquidationIncentiveFactor(cfg.lltv);
  let col = start.collateralUnits;
  let debt = start.debtUsd;
  let interest = 0;
  let lastTs: number | null = null;
  const events: IncumbentLiquidationEvent[] = [];
  for (const t of ticks) {
    if (lastTs !== null) {
      const d2 = accrue(debt, lastTs, t.ts, cfg.accrual);
      interest += d2 - debt;
      debt = d2;
    }
    lastTs = t.ts;
    if (debt <= 0 || col <= 0) continue;
    const hf = morphoHealthFactor(col, debt, t.collateralPx, cfg.lltv);
    if (!(hf < 1)) continue;
    const repayUsd = cfg.mode.kind === 'full' ? Infinity : cfg.mode.fraction * debt;
    const r = morphoLiquidateUsd(col, debt, t.collateralPx, cfg.lltv, repayUsd);
    const seizedValueOracleUsd = r.seizedUnits * t.collateralPx;
    const seizedValueMarketUsd = t.marketPx === null ? null : r.seizedUnits * t.marketPx;
    events.push({
      block: t.block, ts: t.ts, oraclePx: t.collateralPx, marketPx: t.marketPx, hfBefore: hf, repaidUsd: r.repaidUsd,
      seizedUnits: r.seizedUnits, seizedValueOracleUsd, seizedValueMarketUsd,
      bonusCostOracleUsd: seizedValueOracleUsd - r.repaidUsd, protocolFeeUsd: 0, badDebtUsd: r.badDebtUsd,
      borrowerLossOracleUsd: seizedValueOracleUsd - r.repaidUsd - r.badDebtUsd,
      borrowerLossMarketUsd: seizedValueMarketUsd === null ? null : seizedValueMarketUsd - r.repaidUsd - r.badDebtUsd,
    });
    col = r.collateralAfter;
    debt = r.debtAfter;
  }
  return {
    basis: cfg.mode.kind === 'full' ? 'morpho_rule_full_close_first_hf_below_1' : `morpho_rule_fraction_${cfg.mode.fraction}`,
    lif, events, totals: sumLiquidations(events),
    firstLiquidation: events.length ? { block: events[0].block, ts: events[0].ts } : null,
    end: { collateralUnits: col, debtUsd: debt }, interestUsd: interest,
  };
}

/**
 * Loss from an observed `Liquidate` log on a real position (spec §8.2): seized × oracle price − repaid; bad debt
 * forgiven is credited back to the borrower.
 */
export function observedMorphoLiquidationLoss(e: { seizedUnits: number; repaidUsd: number; badDebtUsd: number }, oraclePx: number): { seizedValueUsd: number; bonusCostUsd: number; borrowerLossUsd: number } {
  const seizedValueUsd = e.seizedUnits * oraclePx;
  return { seizedValueUsd, bonusCostUsd: seizedValueUsd - e.repaidUsd, borrowerLossUsd: seizedValueUsd - e.repaidUsd - e.badDebtUsd };
}
