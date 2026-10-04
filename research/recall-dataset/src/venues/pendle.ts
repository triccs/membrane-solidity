// Pendle V2 AMM exit model (spec §6.2 "Pendle PT" row and the closed-form depth; §6.4 slippage references).
// Source: pendle-finance/pendle-core-v2-public@87685c89d0:contracts/core/Market/MarketMathCore.sol, cited as `MMC:<line>`.
// Float port of the integer math: LogExpMath ln/exp and PMath rounding are replaced by Math.log/Math.exp, so results
// match the contract to float precision, not to the wei.
//
// Exchange rate ρ is PT per asset (≥ 1 before expiry). A trade of netPtToAccount executes entirely at the rate of the
// post-trade proportion (MMC:231-232, 326-346), not along a curve: selling x PT pays x/ρ(x) asset before fees.
//
// The AMM is only part of PT liquidity: Pendle limit orders are not reconstructable before 2026-03-11 (spec §6.2), so a
// depth built from this model is a lower bound and carries proxy = 'bound_worst' (PENDLE_AMM_ONLY_PROXY).

import type { Proxy } from '../schema.ts';
import type { DepthModel } from './curve.ts';
import { SECONDS_PER_YEAR, bisectMax } from './math.ts';

export const PENDLE_SOURCE = 'pendle-finance/pendle-core-v2-public@87685c89d0';

/** `MAX_MARKET_PROPORTION = 96%` (MMC:46): a trade that pushes totalPt/(totalPt + totalAsset) above it reverts. */
export const PENDLE_MAX_MARKET_PROPORTION = 0.96;
/** `IMPLIED_RATE_TIME = 365 * DAY` (MMC:44). */
export const PENDLE_IMPLIED_RATE_TIME = SECONDS_PER_YEAR;
/** `PERCENTAGE_DECIMALS = 100` (MMC:42): reserveFeePercent is base 100. */
export const PENDLE_PERCENTAGE_DECIMALS = 100;
/** Numerical: step back from the 0.96 cap when float rounding lands above it. Not a modeling assumption. */
export const PENDLE_CAP_REL_TOL = 1e-12;
/** AMM-only depth is a lower bound on PT exit capacity (spec §6.2, limit orders excluded). */
export const PENDLE_AMM_ONLY_PROXY: Proxy = 'bound_worst';

/**
 * `MarketState` (MMC:11-24) as read by `readState(router)`, in token units (floats, 18-dec scaled down).
 * `lnFeeRateRoot` is router-specific in `readState(router)`; read it with the event's router.
 * `pyIndex`: SY→asset rate used by `syToAsset` (PYIndex = max(SY.exchangeRate, YT.pyIndexStored)).
 */
export interface PendleMarketState {
  totalPt: number;
  totalSy: number;
  scalarRoot: number;
  expiry: number;
  lnFeeRateRoot: number;
  reserveFeePercent: number;
  lastLnImpliedRate: number;
  pyIndex: number;
}

export type PendleRevert =
  | 'MarketExpired' | 'MarketProportionTooHigh' | 'MarketExchangeRateBelowOne' | 'MarketInsufficientPtForTrade'
  | 'MarketRateScalarBelowZero' | 'MarketZeroTotalPtOrTotalAsset' | 'MarketProportionMustNotEqualOne';

export class PendleRevertError extends Error {
  readonly reason: PendleRevert;
  constructor(reason: PendleRevert, detail: string) {
    super(`${reason}: ${detail}`);
    this.reason = reason;
  }
}

export interface PendlePreCompute { rateScalar: number; totalAsset: number; rateAnchor: number; feeRate: number; timeToExpiry: number }

function logit(p: number): number {
  if (p === 1) throw new PendleRevertError('MarketProportionMustNotEqualOne', 'proportion = 1');
  return Math.log(p / (1 - p)); // _logProportion, MMC:348-354
}

/** e^{lnRate·t/yr} (MMC:316-324). */
export function exchangeRateFromImpliedRate(lnImpliedRate: number, timeToExpiryS: number): number {
  return Math.exp((lnImpliedRate * timeToExpiryS) / PENDLE_IMPLIED_RATE_TIME);
}

/** Implied APY from lastLnImpliedRate: e^{ln} − 1. */
export function impliedApy(lnImpliedRate: number): number {
  return Math.exp(lnImpliedRate) - 1;
}

/** PT price in asset at zero trade size: 1/ρ(0) = e^{−lnImpliedRate·τ/yr} = (1 + APY)^{−τ}. */
export function ptPriceFromLnImpliedRate(lnImpliedRate: number, timeToExpiryS: number): number {
  return 1 / exchangeRateFromImpliedRate(lnImpliedRate, timeToExpiryS);
}

/** `getMarketPreCompute` (MMC:205-224). */
export function pendlePreCompute(m: PendleMarketState, blockTime: number): PendlePreCompute {
  if (blockTime >= m.expiry) throw new PendleRevertError('MarketExpired', `t=${blockTime} expiry=${m.expiry}`);
  const timeToExpiry = m.expiry - blockTime;
  const rateScalar = (m.scalarRoot * PENDLE_IMPLIED_RATE_TIME) / timeToExpiry; // MMC:356-359
  if (rateScalar <= 0) throw new PendleRevertError('MarketRateScalarBelowZero', String(rateScalar));
  const totalAsset = m.totalSy * m.pyIndex;
  if (m.totalPt === 0 || totalAsset === 0) throw new PendleRevertError('MarketZeroTotalPtOrTotalAsset', '');
  // _getRateAnchor (MMC:276-294)
  const newExchangeRate = exchangeRateFromImpliedRate(m.lastLnImpliedRate, timeToExpiry);
  if (newExchangeRate < 1) throw new PendleRevertError('MarketExchangeRateBelowOne', String(newExchangeRate));
  const proportion = m.totalPt / (m.totalPt + totalAsset);
  const rateAnchor = newExchangeRate - logit(proportion) / rateScalar;
  const feeRate = exchangeRateFromImpliedRate(m.lnFeeRateRoot, timeToExpiry); // MMC:223
  return { rateScalar, totalAsset, rateAnchor, feeRate, timeToExpiry };
}

/** `_getExchangeRate` (MMC:326-346). netPtToAccount < 0 is a PT sale into the pool. */
export function pendleExchangeRate(m: PendleMarketState, c: PendlePreCompute, netPtToAccount: number): number {
  const numerator = m.totalPt - netPtToAccount;
  if (numerator < 0) throw new PendleRevertError('MarketInsufficientPtForTrade', '');
  const proportion = numerator / (m.totalPt + c.totalAsset);
  if (proportion > PENDLE_MAX_MARKET_PROPORTION) {
    throw new PendleRevertError('MarketProportionTooHigh', `proportion ${proportion} > 0.96`);
  }
  const rate = logit(proportion) / c.rateScalar + c.rateAnchor;
  if (rate < 1) throw new PendleRevertError('MarketExchangeRateBelowOne', String(rate));
  return rate;
}

export interface PendleTrade {
  netPtToAccount: number;
  netSyToAccount: number;
  netSyFee: number;
  netSyToReserve: number;
  /** Asset terms of the above. */
  netAssetToAccount: number;
  feeAsset: number;
  preFeeExchangeRate: number;
  /** Market state after the trade (MMC:255-274). */
  after: PendleMarketState;
}

/** `executeTradeCore` (MMC:179-203) incl. `calcTrade` (MMC:226-253) and the state write (MMC:255-274). */
export function pendleTrade(m: PendleMarketState, netPtToAccount: number, blockTime: number): PendleTrade {
  if (blockTime >= m.expiry) throw new PendleRevertError('MarketExpired', '');
  if (m.totalPt <= netPtToAccount) throw new PendleRevertError('MarketInsufficientPtForTrade', '');
  const c = pendlePreCompute(m, blockTime);
  const preFeeExchangeRate = pendleExchangeRate(m, c, netPtToAccount);
  const preFeeAssetToAccount = -netPtToAccount / preFeeExchangeRate;
  let fee: number;
  if (netPtToAccount > 0) {
    const postFeeExchangeRate = preFeeExchangeRate / c.feeRate;
    if (postFeeExchangeRate < 1) throw new PendleRevertError('MarketExchangeRateBelowOne', String(postFeeExchangeRate));
    fee = preFeeAssetToAccount * (1 - c.feeRate);
  } else {
    fee = -((preFeeAssetToAccount * (1 - c.feeRate)) / c.feeRate);
  }
  const netAssetToReserve = (fee * m.reserveFeePercent) / PENDLE_PERCENTAGE_DECIMALS;
  const netAssetToAccount = preFeeAssetToAccount - fee;
  const netSyToAccount = netAssetToAccount / m.pyIndex;
  const netSyFee = fee / m.pyIndex;
  const netSyToReserve = netAssetToReserve / m.pyIndex;
  const totalPt = m.totalPt - netPtToAccount;
  const totalSy = m.totalSy - (netSyToAccount + netSyToReserve);
  if (totalPt < 0 || totalSy < 0) throw new PendleRevertError('MarketInsufficientPtForTrade', 'reserve below zero');
  // _getLnImpliedRate with the trade's rateAnchor and rateScalar (MMC:269-271, 298-312)
  const rateAfter = pendleExchangeRate({ ...m, totalPt, totalSy }, { ...c, totalAsset: totalSy * m.pyIndex }, 0);
  const lastLnImpliedRate = (Math.log(rateAfter) * PENDLE_IMPLIED_RATE_TIME) / c.timeToExpiry;
  return {
    netPtToAccount, netSyToAccount, netSyFee, netSyToReserve, netAssetToAccount, feeAsset: fee, preFeeExchangeRate,
    after: { ...m, totalPt, totalSy, lastLnImpliedRate },
  };
}

/** `swapExactPtForSy` (MMC:80-91): sell `ptIn` PT, receive SY. */
export function swapExactPtForSy(m: PendleMarketState, ptIn: number, blockTime: number): PendleTrade {
  if (!(ptIn > 0)) throw new Error('swapExactPtForSy: ptIn must be > 0');
  return pendleTrade(m, -ptIn, blockTime);
}

/** `swapSyForExactPt` (MMC:93-104): buy `ptOut` PT. netSyToAccount is negative (SY paid). */
export function swapSyForExactPt(m: PendleMarketState, ptOut: number, blockTime: number): PendleTrade {
  if (!(ptOut > 0)) throw new Error('swapSyForExactPt: ptOut must be > 0');
  return pendleTrade(m, ptOut, blockTime);
}

/** Pre-fee mid exchange rate ρ(0) (PT per asset). Equals e^{lastLnImpliedRate·τ/yr} by construction of rateAnchor. */
export function pendleMidRate(m: PendleMarketState, blockTime: number): number {
  return pendleExchangeRate(m, pendlePreCompute(m, blockTime), 0);
}

/** Largest PT sale before the 0.96 proportion cap: x_max = 0.96·(N_pt + N_a) − N_pt (MMC:337-339). */
export function pendleMaxPtSale(m: PendleMarketState, blockTime: number): number {
  const c = pendlePreCompute(m, blockTime);
  return Math.max(0, PENDLE_MAX_MARKET_PROPORTION * (m.totalPt + c.totalAsset) - m.totalPt);
}

export type SlippageRef = 'mid' | 'nav';

export interface PendleDepth {
  /** PT sellable with net proceeds ≥ (1 − s) × reference. */
  ptIn: number;
  /** Net asset received for ptIn (after fee). */
  assetOut: number;
  /** USD of the PT sold, valued at the reference (ptIn × ref PT→asset × assetUsd): the DepthModel `depthAt` figure. */
  usdAtRef: number;
  /**
   * The spec §6.2 dollars: proceeds at the slippage limit, x*·(1 − s)/ρ(0) (mid) or x*·(1 − s)·π_nav (nav), × asset_usd.
   * Equals usdAtRef·(1 − s); a lower bound on the actual proceeds when x* was clipped at the 0.96 cap.
   */
  proceedsUsdAtLimit: number;
  /** x* hit the 0.96 proportion cap before reaching the slippage limit. */
  clippedAtMaxProportion: boolean;
  proxy: Proxy;
}

/**
 * Closed-form depth at slippage s (spec §6.2). Net asset per PT for a sale of x is 1/(ρ(x)·φ), φ = feeRate.
 * - mid:  require 1/(ρ(x)φ) ≥ (1 − s)/ρ(0)  ⇔ ρ(x) ≤ ρ* = ρ(0)/((1 − s)φ); x* = 0 if s ≤ 1 − 1/φ.
 * - nav:  require 1/(ρ(x)φ) ≥ (1 − s)·π_nav ⇔ ρ(x) ≤ ρ*_nav = 1/((1 − s)φπ_nav); x* = 0 if ρ(0) > ρ*_nav.
 * x* = clip(σ(rateScalar·(ρ* − rateAnchor)), ≤ 0.96)·(N_pt + N_a) − N_pt.
 * `navPtToAsset` (π_nav) is the oracle's PT→asset rate; required for 'nav'.
 */
export function pendleDepthAtSlippage(
  m: PendleMarketState, blockTime: number, s: number, ref: SlippageRef, assetUsd: number, navPtToAsset?: number,
): PendleDepth {
  if (!(s >= 0 && s < 1)) throw new Error(`pendle depth: slippage ${s} outside [0, 1)`);
  const c = pendlePreCompute(m, blockTime);
  const rho0 = pendleExchangeRate(m, c, 0);
  let rhoStar: number;
  let refPtToAsset: number;
  if (ref === 'mid') {
    rhoStar = rho0 / ((1 - s) * c.feeRate);
    refPtToAsset = 1 / rho0;
  } else {
    if (navPtToAsset === undefined || !(navPtToAsset > 0)) throw new Error('pendle depth: nav reference needs navPtToAsset > 0');
    rhoStar = 1 / ((1 - s) * c.feeRate * navPtToAsset);
    refPtToAsset = navPtToAsset;
  }
  const empty: PendleDepth = { ptIn: 0, assetOut: 0, usdAtRef: 0, proceedsUsdAtLimit: 0, clippedAtMaxProportion: false, proxy: PENDLE_AMM_ONLY_PROXY };
  if (rhoStar <= rho0) return empty;
  const pStar = 1 / (1 + Math.exp(-c.rateScalar * (rhoStar - c.rateAnchor)));
  const clipped = pStar > PENDLE_MAX_MARKET_PROPORTION;
  const p = clipped ? PENDLE_MAX_MARKET_PROPORTION : pStar;
  let x = Math.max(0, p * (m.totalPt + c.totalAsset) - m.totalPt);
  if (x === 0) return empty;
  let rhoX: number;
  try {
    rhoX = pendleExchangeRate(m, c, -x);
  } catch (e) {
    // At the cap, float rounding can land a hair above 0.96; step back by the numerical tolerance.
    if (!(clipped && e instanceof PendleRevertError && e.reason === 'MarketProportionTooHigh')) throw e;
    x *= 1 - PENDLE_CAP_REL_TOL;
    rhoX = pendleExchangeRate(m, c, -x);
  }
  const assetOut = x / (rhoX * c.feeRate);
  return {
    ptIn: x, assetOut, usdAtRef: x * refPtToAsset * assetUsd, proceedsUsdAtLimit: x * (1 - s) * refPtToAsset * assetUsd,
    clippedAtMaxProportion: clipped, proxy: PENDLE_AMM_ONLY_PROXY,
  };
}

/** Realized slippage of selling `ptIn` against the reference: 1 − net asset / (ptIn × ref PT→asset). */
export function pendleSlippageForSale(
  m: PendleMarketState, blockTime: number, ptIn: number, ref: SlippageRef, navPtToAsset?: number,
): number {
  const t = swapExactPtForSy(m, ptIn, blockTime);
  const refPtToAsset = ref === 'mid' ? 1 / pendleMidRate(m, blockTime) : navPtToAsset;
  if (refPtToAsset === undefined || !(refPtToAsset > 0)) throw new Error('pendle slippage: nav reference needs navPtToAsset > 0');
  return 1 - t.netAssetToAccount / (ptIn * refPtToAsset);
}

/**
 * Wrap a market state at one block as a DepthModel in USD of PT sold, valued at the reference.
 * slippageFor returns null above the 0.96 proportion cap (the AMM refuses the trade).
 */
export function pendleDepthModel(
  id: string, m: PendleMarketState, blockTime: number, ref: SlippageRef, assetUsd: number, navPtToAsset?: number,
): DepthModel {
  const refPtToAsset = ref === 'mid' ? 1 / pendleMidRate(m, blockTime) : navPtToAsset;
  if (refPtToAsset === undefined || !(refPtToAsset > 0)) throw new Error('pendle model: nav reference needs navPtToAsset > 0');
  const usdPerPt = refPtToAsset * assetUsd;
  const xMax = pendleMaxPtSale(m, blockTime);
  return {
    id, ref, proxy: PENDLE_AMM_ONLY_PROXY,
    midPxUsd: assetUsd / pendleMidRate(m, blockTime),
    navPxUsd: navPtToAsset === undefined ? null : navPtToAsset * assetUsd,
    depthAt(sBps: number): number {
      return pendleDepthAtSlippage(m, blockTime, sBps / 1e4, ref, assetUsd, navPtToAsset).usdAtRef;
    },
    slippageFor(usd: number): number | null {
      if (usd <= 0) {
        // Infinitesimal sale: net asset per PT → 1/(ρ(0)·φ).
        const c = pendlePreCompute(m, blockTime);
        return 1 - 1 / (pendleExchangeRate(m, c, 0) * c.feeRate) / refPtToAsset;
      }
      const pt = usd / usdPerPt;
      if (pt > xMax) return null;
      try {
        return pendleSlippageForSale(m, blockTime, pt, ref, navPtToAsset);
      } catch (e) {
        if (e instanceof PendleRevertError && e.reason === 'MarketProportionTooHigh') return null;
        throw e;
      }
    },
  };
}

/** Inverse helper kept for tests: largest PT sale with slippage ≤ s by search on the exact trade (cross-checks the closed form). */
export function pendleDepthBySearch(m: PendleMarketState, blockTime: number, s: number, ref: SlippageRef, navPtToAsset?: number): number {
  const xMax = pendleMaxPtSale(m, blockTime);
  const tiny = xMax * 1e-12;
  if (pendleSlippageForSale(m, blockTime, tiny, ref, navPtToAsset) > s) return 0;
  return bisectMax((x) => pendleSlippageForSale(m, blockTime, x, ref, navPtToAsset) <= s, tiny, xMax);
}
