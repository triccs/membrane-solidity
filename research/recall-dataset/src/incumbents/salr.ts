// Stress-adjusted loop return (SALR) accounting and the clean-story Material test (spec §4.5, §11 "Clean-story test").
//   SALR = (equity_end − equity_start + net cash out) / equity_start × 1e4, over [start_ts, end_ts], not annualized.
//   equity = C − D (incumbent loop) or C + claim(P) − D (Membrane carry), marked at nav_px_usd.
// Components (spec §4.5 table) are built by the caller from the venue and incumbent models and passed in as USD; this
// module adds them, converts to bps of starting equity, and reconciles against the equity marks when both are given.
// Membrane-side anchors for the inputs (master 32056e97): venue yield = CuratorVault share-price change net of the
// protocol and curator legs (contracts/vaults/CuratorVault.sol:885-939); liquidation loss = keeper ramp + stipend +
// liqFee + sale discount on X (contracts/LiquidationEngine.sol:1821-1833, 447-454, 420; spec §3.5); unwind = Transmuter
// fee on recalled USDC (contracts/Transmuter.sol:2385-2405 on master, 0 on carry).

import type { AccrualMethod, RateStep } from '../venues/math.ts';
import { growAlongPath } from '../venues/math.ts';
import type { DepthModel } from '../venues/curve.ts';

/** (equity_end − equity_start + netCashOut)/equity_start × 1e4. netCashOut = cash paid to the user minus cash the user put in. */
export function salrBps(equityStartUsd: number, equityEndUsd: number, netCashOutUsd: number): number {
  if (!(equityStartUsd > 0)) throw new Error(`salr: equity_start must be > 0, got ${equityStartUsd}`);
  return ((equityEndUsd - equityStartUsd + netCashOutUsd) / equityStartUsd) * 1e4;
}

/** Incumbent equity C − D, with C = collateral units × nav_px_usd. */
export function incumbentEquity(collateralUnits: number, navPxUsd: number, debtUsd: number): number {
  return collateralUnits * navPxUsd - debtUsd;
}

/** Membrane equity C + claim(P) − D, at CDT = $1. */
export function membraneEquity(collateralUnits: number, navPxUsd: number, claimUsd: number, debtUsd: number): number {
  return collateralUnits * navPxUsd + claimUsd - debtUsd;
}

/**
 * Interest or yield on `principalUsd` along a piecewise-constant APR path (previous-step rule), compounding at each step
 * with the protocol's method (math.ts `growthFactor`). Use `aave_compounded` for Aave variable debt, `morpho_taylor`
 * for Morpho Blue, `linear` for Aave supply. Returns end − start.
 */
export function accrueOnPath(principalUsd: number, steps: RateStep[], startTs: number, endTs: number, method: AccrualMethod): number {
  return growAlongPath(principalUsd, steps, startTs, endTs, method) - principalUsd;
}

/** Unwind cost of selling `sizeUsd` on a depth model at end_ts: sizeUsd × realized slippage (vs the model's ref). */
export function unwindCostUsd(model: DepthModel, sizeUsd: number): number | null {
  const s = model.slippageFor(sizeUsd);
  return s === null ? null : sizeUsd * s;
}

/** Incumbent loop components, USD over the event window (signs: costs positive). */
export interface IncumbentComponents {
  /** Per-block collateral rate × leveraged collateral. */
  collateralYieldUsd: number;
  /** Borrow-rate path × debt (rate spikes count). */
  borrowCostUsd: number;
  /** §8.2 incumbent liquidation: borrower loss (seized value − repaid − bad debt forgiven). */
  liquidationLossUsd: number;
  /** DEX/AMM slippage to exit the loop at end_ts. */
  unwindCostUsd: number;
  /** Change in the NAV mark of collateral not explained by its yield (signed). 0 when the yield is the only NAV move. */
  markToNavUsd: number;
}

/** Membrane carry components, USD over the event window (signs: costs positive). */
export interface MembraneComponents {
  collateralYieldUsd: number;
  /** CuratorVault share-price change on P, net of the protocol and curator legs. */
  venueYieldUsd: number;
  /** Under the cell's rate scenario (§4.6). */
  borrowCostUsd: number;
  /** Keeper ramp + stipend + liqFee + sale discount on X, plus the fees of a curing recall. */
  liquidationLossUsd: number;
  /** Transmuter fee on recalled USDC (0 on carry). */
  unwindCostUsd: number;
  markToNavUsd: number;
  /** Memo only, never added: carry given up after recall unwinds P. It is already absent from venueYieldUsd. */
  forgoneCarryUsd: number;
}

export interface SalrBreakdown {
  totalUsd: number;
  salrBps: number;
  componentsBps: Record<string, number>;
  /** Equity-based SALR minus component SALR, when equity marks were given. Non-zero flags a missing component. */
  residualBps: number | null;
}

function breakdown(
  parts: Record<string, number>, equityStartUsd: number,
  equityCheck?: { equityEndUsd: number; netCashOutUsd: number },
): SalrBreakdown {
  if (!(equityStartUsd > 0)) throw new Error(`salr: equity_start must be > 0, got ${equityStartUsd}`);
  for (const [k, v] of Object.entries(parts)) if (!Number.isFinite(v)) throw new Error(`salr: component ${k} is not finite`);
  const totalUsd = Object.values(parts).reduce((a, b) => a + b, 0);
  const componentsBps: Record<string, number> = {};
  for (const [k, v] of Object.entries(parts)) componentsBps[k] = (v / equityStartUsd) * 1e4;
  const s = (totalUsd / equityStartUsd) * 1e4;
  const residualBps = equityCheck === undefined ? null : salrBps(equityStartUsd, equityCheck.equityEndUsd, equityCheck.netCashOutUsd) - s;
  return { totalUsd, salrBps: s, componentsBps, residualBps };
}

/** SALR of an incumbent loop from its components; pass the equity marks to reconcile. */
export function incumbentSalr(c: IncumbentComponents, equityStartUsd: number, equityCheck?: { equityEndUsd: number; netCashOutUsd: number }): SalrBreakdown {
  return breakdown({
    collateralYield: c.collateralYieldUsd, borrowCost: -c.borrowCostUsd, liquidationLoss: -c.liquidationLossUsd,
    unwindCost: -c.unwindCostUsd, markToNav: c.markToNavUsd,
  }, equityStartUsd, equityCheck);
}

/** SALR of a Membrane carry from its components; `forgoneCarryUsd` is reported, not added. */
export function membraneSalr(c: MembraneComponents, equityStartUsd: number, equityCheck?: { equityEndUsd: number; netCashOutUsd: number }): SalrBreakdown & { forgoneCarryBps: number } {
  const b = breakdown({
    collateralYield: c.collateralYieldUsd, venueYield: c.venueYieldUsd, borrowCost: -c.borrowCostUsd,
    liquidationLoss: -c.liquidationLossUsd, unwindCost: -c.unwindCostUsd, markToNav: c.markToNavUsd,
  }, equityStartUsd, equityCheck);
  return { ...b, forgoneCarryBps: (c.forgoneCarryUsd / equityStartUsd) * 1e4 };
}

/**
 * calm_gap_bps_yr (spec §11): (Membrane carry net yield − incumbent loop net yield) in bps of equity per year, from the
 * two sides' average net yields over the 90 days before start_ts (each in USD/yr, same rate scenario).
 */
export function calmGapBpsYr(membraneNetYieldUsdPerYr: number, incumbentNetYieldUsdPerYr: number, equityUsd: number): number {
  if (!(equityUsd > 0)) throw new Error('calmGapBpsYr: equity must be > 0');
  return ((membraneNetYieldUsdPerYr - incumbentNetYieldUsdPerYr) / equityUsd) * 1e4;
}

/** One cell's Material inputs: ΔSALR = SALR_membrane − SALR_incumbent (bps), the calm gap and the cluster's median hold. */
export interface MaterialInputs { deltaSalrBps: number; calmGapBpsYr: number; holdingDaysMedian: number }

/** ΔSALR + calm_gap_bps_yr·h/365, the Material margin in bps of equity. */
export function materialMarginBps(i: MaterialInputs): number {
  if (!(i.holdingDaysMedian >= 0)) throw new Error('material: holding days must be >= 0');
  return i.deltaSalrBps + (i.calmGapBpsYr * i.holdingDaysMedian) / 365;
}

/**
 * Material (spec §11 clean-story test): the margin is > 0 in both sibling cells that differ only in rate_scenario,
 * MR-DESIGN-a-seed and MR-DESIGN-a-track. Returns each margin and the verdict.
 */
export function materialPasses(seed: MaterialInputs, track: MaterialInputs): { pass: boolean; seedMarginBps: number; trackMarginBps: number } {
  const seedMarginBps = materialMarginBps(seed);
  const trackMarginBps = materialMarginBps(track);
  return { pass: seedMarginBps > 0 && trackMarginBps > 0, seedMarginBps, trackMarginBps };
}

/** `near_miss` margin for a failed Material test (spec §7.1: fails by less than 50 bps of equity). */
export const NEAR_MISS_MATERIAL_BPS = 50;
