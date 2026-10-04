// Aave v3.3+ liquidation for the incumbent legs (spec §8.2 "Incumbent legs", §4.5 "Liquidation loss").
// Source: aave-dao/aave-v3-origin@8305565ae3 (HEAD on 2026-10-04), under src/contracts/protocol/libraries/logic/:
//   LL = LiquidationLogic.sol;  VL = ValidationLogic.sol;  GL = GenericLogic.sol
// Base currency is USD with 8 decimals on Aave Ethereum, so the $ thresholds below are the code's 2000e8 / 1000e8.
// Float port: Aave's per-step rounding (percentMulFloor, percentDivCeil, mulDivCeil) is not reproduced; amounts match
// the contract to float precision, not to the wei.

import type { Tick } from '../common/contracts.ts';
import type { DebtAccrual, IncumbentLiquidationEvent, IncumbentRuleResult } from './morphoBlue.ts';
import { sumLiquidations } from './morphoBlue.ts';
import { growthFactor, rateAt } from '../venues/math.ts';

export const AAVE_LIQUIDATION_SOURCE = 'aave-dao/aave-v3-origin@8305565ae3';

/** `DEFAULT_LIQUIDATION_CLOSE_FACTOR = 0.5e4` (LL:43). */
export const AAVE_DEFAULT_CLOSE_FACTOR = 0.5;
/** `CLOSE_FACTOR_HF_THRESHOLD = 0.95e18` (LL:49): at or below it (inclusive) the whole debt is liquidatable. */
export const AAVE_CLOSE_FACTOR_HF_THRESHOLD = 0.95;
/** `MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD = 2000e8` (LL:56): a reserve side below $2,000 lifts the close factor to 100%. */
export const AAVE_MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD_USD = 2000;
/** `MIN_LEFTOVER_BASE = MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD / 2` (LL:64). */
export const AAVE_MIN_LEFTOVER_BASE_USD = 1000;
/** `HEALTH_FACTOR_LIQUIDATION_THRESHOLD = 1e18` (VL:32). */
export const AAVE_HF_LIQUIDATION_THRESHOLD = 1;
/** Numerical: relative tolerance standing in for the contract's exact-equality and wei rounding. Not a modeling assumption. */
export const AAVE_FLOAT_REL_TOL = 1e-12;

export interface AaveCollateral {
  asset: string;
  units: number;
  /** Oracle price, USD. */
  px: number;
  /** Reserve liquidation threshold (fraction). */
  lt: number;
  /** Reserve liquidationBonus as a factor (10500 bps → 1.05). */
  liquidationBonus: number;
  /** Reserve liquidationProtocolFee as a fraction of the bonus (1000 bps → 0.1). */
  liquidationProtocolFee: number;
  /** The reserve is in the user's e-mode collateral bitmap. */
  inEMode: boolean;
}

export interface AaveDebt { asset: string; units: number; px: number }

/** The user's e-mode category, read at the event block (MQ-3). null = no e-mode. */
export interface AaveEMode { categoryId: number; lt: number; liquidationBonus: number }

export interface AavePosition { collaterals: AaveCollateral[]; debts: AaveDebt[]; eMode: AaveEMode | null }

/** LT used for a collateral: the e-mode LT when the user is in e-mode and the reserve is in its bitmap (GL:126-133). */
export function aaveEffectiveLt(c: AaveCollateral, eMode: AaveEMode | null): number {
  return eMode !== null && c.inEMode ? eMode.lt : c.lt;
}

/** Bonus used: the e-mode bonus under the same condition (LL:226-239). */
export function aaveEffectiveBonus(c: AaveCollateral, eMode: AaveEMode | null): number {
  return eMode !== null && c.inEMode ? eMode.liquidationBonus : c.liquidationBonus;
}

export function aaveCollateralUsd(p: AavePosition): number {
  return p.collaterals.reduce((a, c) => a + c.units * c.px, 0);
}
export function aaveDebtUsd(p: AavePosition): number {
  return p.debts.reduce((a, d) => a + d.units * d.px, 0);
}

/** HF = Σ value_i·LT_i / total debt (GL:135-137, 162-164); +∞ with no debt. */
export function aaveHealthFactor(p: AavePosition): number {
  const debt = aaveDebtUsd(p);
  if (debt === 0) return Infinity;
  const weighted = p.collaterals.reduce((a, c) => a + c.units * c.px * aaveEffectiveLt(c, p.eMode), 0);
  return weighted / debt;
}

export type AaveLiquidationRevert = 'HealthFactorNotBelowThreshold' | 'SpecifiedCurrencyNotBorrowedByUser' | 'CollateralCannotBeLiquidated' | 'MustNotLeaveDust';

export interface AaveLiquidationResult {
  ok: true;
  closeFactorApplied: number;
  maxLiquidatableDebtUnits: number;
  actualDebtToLiquidate: number;
  /** Collateral units sent to the liquidator (the LiquidationCall event's liquidatedCollateralAmount). */
  collateralToLiquidator: number;
  /** Collateral units sent to the treasury. */
  protocolFeeUnits: number;
  hasNoCollateralLeft: boolean;
  /** Debt written off as reserve deficit (LL:536-540, 636-678), USD. */
  deficitUsd: number;
  after: AavePosition;
}

/**
 * `executeLiquidationCall` (LL:166-460) for one (collateral, debt) pair. `debtToCover` in debt units (Infinity = max).
 * - Close factor (LL:259-278): the whole reserve debt, unless the reserve's collateral and debt are both ≥ $2,000 and
 *   HF > 0.95, when it is capped at 50% of the user's total debt (only if this reserve's debt exceeds that).
 * - Collateral (LL:583-625): base = debt·debtPx/colPx; with bonus b, seized = base·b, capped at the balance (then the
 *   debt is recomputed as balance·colPx/debtPx/b); protocol fee = (seized − seized/b)·feePct, taken from seized.
 * - Dust (LL:303-325): a partial liquidation must leave ≥ $1,000 of both debt and that collateral.
 * - Bad debt (LL:341-377, 437-442, 536-540): when no collateral is left, all remaining debt becomes deficit.
 */
export function aaveLiquidationCall(
  p: AavePosition, collateralAsset: string, debtAsset: string, debtToCover: number,
): AaveLiquidationResult | { ok: false; reason: AaveLiquidationRevert } {
  const hf = aaveHealthFactor(p);
  const ci = p.collaterals.findIndex((c) => c.asset === collateralAsset);
  const di = p.debts.findIndex((d) => d.asset === debtAsset);
  if (!(hf < AAVE_HF_LIQUIDATION_THRESHOLD)) return { ok: false, reason: 'HealthFactorNotBelowThreshold' };
  if (ci < 0 || p.collaterals[ci].units <= 0) return { ok: false, reason: 'CollateralCannotBeLiquidated' };
  if (di < 0 || p.debts[di].units <= 0) return { ok: false, reason: 'SpecifiedCurrencyNotBorrowedByUser' };
  const c = p.collaterals[ci];
  const d = p.debts[di];
  const totalDebtUsd = aaveDebtUsd(p);
  const totalCollateralUsd = aaveCollateralUsd(p);
  const reserveDebtUsd = d.units * d.px;
  const reserveCollateralUsd = c.units * c.px;
  let maxLiquidatable = d.units;
  let closeFactorApplied = 1;
  if (
    reserveCollateralUsd >= AAVE_MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD_USD &&
    reserveDebtUsd >= AAVE_MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD_USD &&
    hf > AAVE_CLOSE_FACTOR_HF_THRESHOLD
  ) {
    const capUsd = totalDebtUsd * AAVE_DEFAULT_CLOSE_FACTOR;
    closeFactorApplied = AAVE_DEFAULT_CLOSE_FACTOR;
    if (reserveDebtUsd > capUsd) maxLiquidatable = capUsd / d.px;
  }
  let actualDebt = Math.min(debtToCover, maxLiquidatable);
  const bonus = aaveEffectiveBonus(c, p.eMode);
  const base = (d.px * actualDebt) / c.px;
  const maxCollateral = base * bonus;
  let collateralAmount: number;
  if (maxCollateral > c.units) {
    collateralAmount = c.units;
    actualDebt = (c.px * collateralAmount) / d.px / bonus;
  } else {
    collateralAmount = maxCollateral;
  }
  let protocolFee = 0;
  if (c.liquidationProtocolFee !== 0) {
    const bonusCollateral = collateralAmount - collateralAmount / bonus;
    protocolFee = bonusCollateral * c.liquidationProtocolFee;
  }
  const toLiquidator = collateralAmount - protocolFee;
  const consumed = toLiquidator + protocolFee;
  if (actualDebt < d.units && consumed < c.units) {
    const debtLeftUsd = (d.units - actualDebt) * d.px;
    const colLeftUsd = (c.units - consumed) * c.px;
    if (!(debtLeftUsd >= AAVE_MIN_LEFTOVER_BASE_USD && colLeftUsd >= AAVE_MIN_LEFTOVER_BASE_USD)) return { ok: false, reason: 'MustNotLeaveDust' };
  }
  const hasNoCollateralLeft = consumed * c.px >= totalCollateralUsd * (1 - AAVE_FLOAT_REL_TOL);
  const after: AavePosition = {
    eMode: p.eMode,
    collaterals: p.collaterals.map((x, k) => (k === ci ? { ...x, units: Math.max(0, x.units - consumed) } : { ...x })),
    debts: p.debts.map((x, k) => (k === di ? { ...x, units: Math.max(0, x.units - actualDebt) } : { ...x })),
  };
  let deficitUsd = 0;
  if (hasNoCollateralLeft) {
    for (const x of after.debts) { deficitUsd += x.units * x.px; x.units = 0; }
  }
  return {
    ok: true, closeFactorApplied, maxLiquidatableDebtUnits: maxLiquidatable, actualDebtToLiquidate: actualDebt,
    collateralToLiquidator: toLiquidator, protocolFeeUnits: protocolFee, hasNoCollateralLeft, deficitUsd, after,
  };
}

/** Largest debtToCover ≤ the close-factor max that passes the dust rule, or null if none does. */
export function aaveMaxNonRevertingCover(p: AavePosition, collateralAsset: string, debtAsset: string): number | null {
  const full = aaveLiquidationCall(p, collateralAsset, debtAsset, Infinity);
  if (full.ok) return full.actualDebtToLiquidate;
  if (full.reason !== 'MustNotLeaveDust') return null;
  const c = p.collaterals.find((x) => x.asset === collateralAsset);
  const d = p.debts.find((x) => x.asset === debtAsset);
  if (c === undefined || d === undefined) return null;
  const bonus = aaveEffectiveBonus(c, p.eMode);
  // leftover collateral$ = col$ − debt$·bonus ≥ 1000 and leftover debt$ ≥ 1000
  const byCollateral = (c.units * c.px - AAVE_MIN_LEFTOVER_BASE_USD) / bonus / d.px;
  const byDebt = d.units - AAVE_MIN_LEFTOVER_BASE_USD / d.px;
  const cover = Math.min(byCollateral, byDebt);
  if (!(cover > 0)) return null;
  const r = aaveLiquidationCall(p, collateralAsset, debtAsset, cover * (1 - AAVE_FLOAT_REL_TOL));
  return r.ok ? r.actualDebtToLiquidate : null;
}

export interface AaveRuleConfig {
  /** One collateral reserve and one debt reserve (the loop). */
  collateral: Omit<AaveCollateral, 'units' | 'px'>;
  debtAsset: string;
  eMode: AaveEMode | null;
  /** Liquidation calls a liquidator lands per tick while HF < 1. A modeling choice the caller states (no protocol rule). */
  maxCallsPerTick: number;
  accrual: DebtAccrual;
}

function accrue(debt: number, fromTs: number, toTs: number, accrual: DebtAccrual): number {
  if (accrual.kind === 'none' || debt <= 0 || toTs <= fromTs) return debt;
  const apr = rateAt(accrual.steps, fromTs);
  if (apr === null) throw new Error(`accrual: no borrow-rate step at or before ${fromTs}`);
  return debt * growthFactor(apr, toTs - fromTs, 'aave_compounded'); // MathUtils.sol:79-84
}

/**
 * Rule-based Aave liquidator over a price path (spec §8.2): at each tick where HF < 1, up to `maxCallsPerTick` calls, each
 * covering the largest non-reverting amount under the close factor. Debt is a $1 stablecoin; collateral priced at the
 * tick's oracle price.
 */
export function aaveRuleLiquidator(ticks: Tick[], start: { collateralUnits: number; debtUsd: number }, cfg: AaveRuleConfig): IncumbentRuleResult {
  if (!(Number.isInteger(cfg.maxCallsPerTick) && cfg.maxCallsPerTick >= 1)) throw new Error('aave rule: maxCallsPerTick must be an integer ≥ 1');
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
    for (let k = 0; k < cfg.maxCallsPerTick; k++) {
      if (debt <= 0 || col <= 0) break;
      const pos: AavePosition = {
        eMode: cfg.eMode,
        collaterals: [{ ...cfg.collateral, units: col, px: t.collateralPx }],
        debts: [{ asset: cfg.debtAsset, units: debt, px: 1 }],
      };
      const hf = aaveHealthFactor(pos);
      if (!(hf < AAVE_HF_LIQUIDATION_THRESHOLD)) break;
      const cover = aaveMaxNonRevertingCover(pos, cfg.collateral.asset, cfg.debtAsset);
      if (cover === null) break;
      const r = aaveLiquidationCall(pos, cfg.collateral.asset, cfg.debtAsset, cover);
      if (!r.ok) break;
      const seizedUnits = r.collateralToLiquidator + r.protocolFeeUnits;
      const seizedValueOracleUsd = seizedUnits * t.collateralPx;
      const seizedValueMarketUsd = t.marketPx === null ? null : seizedUnits * t.marketPx;
      events.push({
        block: t.block, ts: t.ts, oraclePx: t.collateralPx, marketPx: t.marketPx, hfBefore: hf, repaidUsd: r.actualDebtToLiquidate,
        seizedUnits, seizedValueOracleUsd, seizedValueMarketUsd,
        bonusCostOracleUsd: seizedValueOracleUsd - r.actualDebtToLiquidate, protocolFeeUsd: r.protocolFeeUnits * t.collateralPx,
        badDebtUsd: r.deficitUsd,
        borrowerLossOracleUsd: seizedValueOracleUsd - r.actualDebtToLiquidate - r.deficitUsd,
        borrowerLossMarketUsd: seizedValueMarketUsd === null ? null : seizedValueMarketUsd - r.actualDebtToLiquidate - r.deficitUsd,
      });
      col = r.after.collaterals[0].units;
      debt = r.after.debts[0].units;
    }
  }
  return {
    // `lif` carries Aave's liquidation bonus factor, the counterpart of Morpho's LIF.
    basis: `aave_rule_max_close_factor_${cfg.maxCallsPerTick}_calls_per_tick`, lif: aaveEffectiveBonus({ ...cfg.collateral, units: 0, px: 0 }, cfg.eMode),
    events, totals: sumLiquidations(events), firstLiquidation: events.length ? { block: events[0].block, ts: events[0].ts } : null,
    end: { collateralUnits: col, debtUsd: debt }, interestUsd: interest,
  };
}

/**
 * Collateral units a borrower lost in an observed LiquidationCall: the event's liquidatedCollateralAmount excludes the
 * protocol fee (LL:390-435), so total = liquidated / (1 − (1 − 1/bonus)·feePct). Loss = total × oracle px − debtToCover.
 */
export function observedAaveLiquidationLoss(
  e: { debtToCover: number; liquidatedCollateralAmount: number }, collateralPx: number, bonus: number, protocolFeePct: number,
): { seizedUnits: number; protocolFeeUnits: number; borrowerLossUsd: number } {
  const seizedUnits = e.liquidatedCollateralAmount / (1 - (1 - 1 / bonus) * protocolFeePct);
  return { seizedUnits, protocolFeeUnits: seizedUnits - e.liquidatedCollateralAmount, borrowerLossUsd: seizedUnits * collateralPx - e.debtToCover };
}
