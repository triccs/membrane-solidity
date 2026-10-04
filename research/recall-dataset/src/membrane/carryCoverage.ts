// Carry-line AUM coverage: the ordinary bond and the lender bridge a paired CuratorVault must hold before AUM is
// credited (spec §4.4 "Size lines", OQ-5; §7.1 `replays.bond_required_usd`, `replays.bridge_required_usd`).
//
// carry @ 236cdf97 (origin/feat/curator-incentives-integration):
//   CuratorRegistry.creditAum (contracts/CuratorRegistry.sol:789-800) → CuratorBondEscrow.enforceCoverage(next AUM,
//   redemptionExposure[vault]) (contracts/vaults/CuratorBondEscrow.sol:436-449), from the first dollar on a paired
//   (phi) vault: no bond-free tier.
//     bond   ≥ ceil(trackedAum × MAX_PHI_WAD / 1e18), MAX_PHI_WAD = 5e14 = 0.05%       (CuratorBondEscrow.sol:41, :359-373)
//     bridge ≥ ceil(exposure × effectiveRate × 14 / 365)                                (:46-47, :376-416)
//   effectiveRate = phiRankRate, else the vault's ordinary (observed) rate, else — a paired vault whose rate
//   bootstrap is not recorded — the last avoidance rate (CuratorRegistry.sol:972-976), seeded once to
//   GENESIS_AVOIDANCE_RATE_WAD = 1e16 = 1% (:189, :462).
// master @ 32056e97 has neither on CuratorVault (spec §3.4, OQ-5): master lines write null.
//
// The ceil rounding is at 1 wei of the paired asset and is ignored in USD floats.

/** Ordinary bond floor: `MAX_PHI_WAD = 5e14` of tracked AUM (carry CuratorBondEscrow.sol:41, requiredBondForAum :370-373). */
export const CARRY_ORDINARY_BOND_FRACTION = 0.0005;
/** Lender bridge horizon `BRIDGE_HORIZON_DAYS = 14` over `DAYS_PER_YEAR = 365` (carry CuratorBondEscrow.sol:46-47). */
export const CARRY_BRIDGE_HORIZON_DAYS = 14;
export const CARRY_BRIDGE_DAYS_PER_YEAR = 365;
/**
 * effectiveRate of a synthetic (pre-launch) paired vault: no φ-rank rate and no observed ordinary rate, so the last
 * avoidance rate, which holds its genesis seed `GENESIS_AVOIDANCE_RATE_WAD = 1e16` until rate discovery runs (carry
 * CuratorRegistry.sol:189, :462, :972-976). Code-backed for a vault with no rate history; a live vault reads its own.
 */
export const CARRY_BRIDGE_RATE_UNBOOTSTRAPPED = 0.01;
/**
 * ASSUMPTION (not code-backed): the vault's `redemptionExposure` — its live Transmuter exposure, written only by the
 * Transmuter (carry CuratorRegistry.syncRedemptionExposure :1302-1334) — is unknown pre-launch (no lender draws are
 * modeled), so the bridge is sized on the whole tracked AUM: an UPPER bound on the required bridge. Rows carry the
 * label `carry_bridge_exposure:tracked_aum_upper_bound` (proxy register side bound_worst).
 */
export const CARRY_BRIDGE_EXPOSURE_RULE = 'tracked_aum_upper_bound' as const;
/**
 * Proxy side of the bridge rule: an upper bound on the required bridge (bound_worst). Spec §7.1 makes a replay's proxy the
 * highest among its inputs, so every row that writes bridge_required_usd carries at least this side (audit 0.2.0).
 */
export const CARRY_BRIDGE_PROXY = 'bound_worst' as const;

export interface CarryCoverage {
  trackedAumUsd: number;
  bondRequiredUsd: number;
  bridgeRequiredUsd: number;
  bridgeExposureUsd: number;
  bridgeRate: number;
  labels: string[];
}

/** Ordinary bond the escrow must hold before `trackedAumUsd` is credited (carry `requiredBondForAum`). */
export function carryBondRequiredUsd(trackedAumUsd: number): number {
  if (!(trackedAumUsd >= 0)) throw new Error(`carryBondRequiredUsd: tracked AUM must be >= 0, got ${trackedAumUsd}`);
  return trackedAumUsd * CARRY_ORDINARY_BOND_FRACTION;
}

/** Lender bridge for a redemption exposure at an effective rate (APR fraction) (carry `requiredBridgeForAum`). */
export function carryBridgeRequiredUsd(exposureUsd: number, rate: number): number {
  if (!(exposureUsd >= 0) || !(rate >= 0)) throw new Error('carryBridgeRequiredUsd: exposure and rate must be >= 0');
  return (exposureUsd * rate * CARRY_BRIDGE_HORIZON_DAYS) / CARRY_BRIDGE_DAYS_PER_YEAR;
}

/**
 * §4.4 bond and bridge for one carry line's synthetic vault: tracked AUM = the principal the allocator credits (the
 * vault's deposits less its own idle buffer; curatorVault.ts syntheticTrackedAumUsd); bridge on the
 * CARRY_BRIDGE_EXPOSURE_RULE exposure at CARRY_BRIDGE_RATE_UNBOOTSTRAPPED. At the §4.4 `cap` line the tracked AUM
 * reaches BASE_CAP = 100,000, so the bond is ≥ 50.
 */
export function carryCoverageRequired(trackedAumUsd: number, rate: number = CARRY_BRIDGE_RATE_UNBOOTSTRAPPED): CarryCoverage {
  const exposure = trackedAumUsd;
  return {
    trackedAumUsd,
    bondRequiredUsd: carryBondRequiredUsd(trackedAumUsd),
    bridgeRequiredUsd: carryBridgeRequiredUsd(exposure, rate),
    bridgeExposureUsd: exposure,
    bridgeRate: rate,
    labels: [`carry_bridge_exposure:${CARRY_BRIDGE_EXPOSURE_RULE}`, `carry_bridge_rate:${rate}`],
  };
}
