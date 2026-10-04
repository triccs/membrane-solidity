// Transmuter return leg for recall (spec §3.3, §6.1 "Transmuter scenarios", §6.2 "Return leg to CDT").
//
// master @ 32056e97: a CuratorVault converts gathered USDC with the PUBLIC `transmute(false, …)`
//   (contracts/vaults/CuratorVault.sol:1641). Fee = usage_fee + (MAX_USAGE_FEE − usage_fee)·u², u = swapped-in /
//   deposited (Transmuter._currentUtilizationFeeWad :2394-2405); LP floor `swappedIn + (amount − fee) ≤
//   deposited`, enforced only once deposited > 0 (:2019-2027); inventory `cdt.balanceOf − seniorRefillEscrow ≥
//   received` (:2085-2087); the accumulator grows by amount − fee (:2135). A refused conversion is CAUGHT by the
//   vault, which then serves its CDT buffer only (CuratorVault.sol:1641-1653).
// carry @ 236cdf97: `retireForVault` / `convertRecallForVault` run `_transmuteCore(false, …, feeExempt=true,
//   publicPath=false)` (carry Transmuter.sol:2286-2322): no fee, no LP floor, no accumulator; inventory is the
//   only execution bound (carry Transmuter.sol:1952-1954). A refused conversion is NOT caught: the whole
//   repayUserDebt reverts (carry CuratorVault.sol:1775-1792, B16).

import type { TransmuterStateRow, TmScenario } from '../schema.ts';
import { MAX_USAGE_FEE, TM_USAGE_FEE_DEPLOY } from './params.ts';

export interface TransmuterState {
  scenario: TmScenario;
  /** `config.usage_fee` (DeployFullSystem.s.sol:582: 1%). */
  usageFee: number;
  /** `cumulativePairedDeposited`; Infinity models "caps never bind" (TM-unbound). */
  lpDeposited: number;
  /** `cumulativePairedSwappedIn` (public path only). */
  lpSwappedIn: number;
  /** `cdt.balanceOf(transmuter)`; Infinity under TM-unbound. */
  cdtInventory: number;
  /** `seniorRefillEscrow`. */
  seniorRefillEscrow: number;
  /** Cumulative recall-conversion fees taken (reporting only). */
  recallFeesTaken: number;
  /**
   * Scenario injection: the Transmuter refuses a recall conversion at this block for a reason outside the
   * counters (paused, `NotPrimaryCuratorVault` carry Transmuter.sol:2317-2320, a registry-sync failure carry
   * CuratorVault.sol:1783-1786).
   * null = never. Not a protocol default; set it only to test the failure lane.
   */
  refuseAt: ((block: number) => boolean) | null;
}

/** Counters a conversion moved; applied in reverse on rollback (order-independent, so shared Transmuters are safe). */
export interface TransmuterDelta {
  lpSwappedIn: number;
  cdtInventory: number;
  recallFeesTaken: number;
}

export interface ConversionResult {
  ok: boolean;
  /** CDT the vault receives. */
  received: number;
  /** Fee charged in the deposit token (0 on carry). */
  fee: number;
  failure: 'ExceedsUsdcLpFloor' | 'InsufficientPairedBalance' | 'Refused' | null;
  delta: TransmuterDelta;
}

/** TM-launch-k multipliers (spec §6.1): LP floor room = CDT inventory − escrow = k·Σ at the start block. */
export const TM_LAUNCH_K: Readonly<Record<'TM-launch-1' | 'TM-launch-10', number>> = {
  'TM-launch-1': 1,
  'TM-launch-10': 10,
};

/**
 * Build a Transmuter for a scenario (spec §6.1). `sigma` = Σ, the synthetic vault's total deposits.
 * - TM-unbound: caps never bind (deposited = inventory = ∞, u stays 0, so the master fee is usage_fee = 1%).
 * - TM-launch-k: deposited = inventory = k·Σ, swapped-in 0 (u₀ = 0), escrow 0. Placeholder until OQ-8.
 * - onchain: use makeTransmuterFromRow.
 */
export function makeTransmuter(scenario: TmScenario, sigma: number, usageFee: number = TM_USAGE_FEE_DEPLOY): TransmuterState {
  if (scenario === 'TM-unbound') {
    return { scenario, usageFee, lpDeposited: Infinity, lpSwappedIn: 0, cdtInventory: Infinity, seniorRefillEscrow: 0,
      recallFeesTaken: 0, refuseAt: null };
  }
  if (scenario === 'TM-launch-1' || scenario === 'TM-launch-10') {
    if (!(sigma > 0)) throw new Error(`makeTransmuter: ${scenario} needs sigma > 0`);
    const k = TM_LAUNCH_K[scenario];
    return { scenario, usageFee, lpDeposited: k * sigma, lpSwappedIn: 0, cdtInventory: k * sigma, seniorRefillEscrow: 0,
      recallFeesTaken: 0, refuseAt: null };
  }
  throw new Error(`makeTransmuter: scenario ${scenario} needs makeTransmuterFromRow (or is n/a)`);
}

/** Build from an on-chain `transmuter_state` row (spec §7.1). Null counters are refused: no silent default. */
export function makeTransmuterFromRow(row: TransmuterStateRow): TransmuterState {
  const need = (v: number | null, name: string): number => {
    if (v === null || !Number.isFinite(v)) throw new Error(`makeTransmuterFromRow: ${name} is null at block ${row.block}`);
    return v;
  };
  return {
    scenario: row.scenario,
    usageFee: row.usage_fee,
    lpDeposited: need(row.cumulative_paired_deposited, 'cumulative_paired_deposited'),
    lpSwappedIn: need(row.cumulative_paired_swapped_in, 'cumulative_paired_swapped_in'),
    cdtInventory: need(row.transmuter_cdt, 'transmuter_cdt'),
    seniorRefillEscrow: need(row.senior_refill_escrow, 'senior_refill_escrow'),
    recallFeesTaken: 0,
    refuseAt: null,
  };
}

/** Utilization u = swapped-in / deposited, clamped to [0,1]; 0 when nothing is deposited (Transmuter.sol:2397-2401). */
export function utilization(tm: TransmuterState): number {
  if (!(tm.lpDeposited > 0) || !Number.isFinite(tm.lpDeposited)) return 0;
  return Math.min(1, Math.max(0, tm.lpSwappedIn / tm.lpDeposited));
}

/** Public paired→CDT fee: usage_fee + (MAX_USAGE_FEE − usage_fee)·u² (Transmuter.sol:2394-2405). */
export function publicFeeRate(tm: TransmuterState): number {
  if (MAX_USAGE_FEE <= tm.usageFee) return tm.usageFee;
  const u = utilization(tm);
  return tm.usageFee + (MAX_USAGE_FEE - tm.usageFee) * u * u;
}

/**
 * LP-floor room as the CuratorVault PROBE reads it: deposited − swapped-in, 0 when deposited ≤ swapped-in —
 * including deposited = 0, where execution is unbounded but the probe reads buffer-only
 * (CuratorVault.sol:1543-1545; carry CuratorIncentiveFacet.sol:485-487, B15).
 */
export function probeLpRoom(tm: TransmuterState): number {
  if (tm.lpDeposited === Infinity) return Infinity;
  return tm.lpDeposited > tm.lpSwappedIn ? tm.lpDeposited - tm.lpSwappedIn : 0;
}

/** LP-floor room as master EXECUTION enforces it: unbounded while deposited = 0 (Transmuter.sol:2019). */
export function executionLpRoom(tm: TransmuterState): number {
  if (!(tm.lpDeposited > 0)) return Infinity;
  return probeLpRoom(tm);
}

/** CDT the Transmuter can hand out now: balance − seniorRefillEscrow (Transmuter.sol:2084-2087). */
export function instantCdt(tm: TransmuterState): number {
  return Math.max(0, tm.cdtInventory - tm.seniorRefillEscrow);
}

const ZERO_DELTA: TransmuterDelta = { lpSwappedIn: 0, cdtInventory: 0, recallFeesTaken: 0 };

/**
 * Convert `gathered` USDC to CDT for a recall. On success the Transmuter counters are updated in place and the
 * delta is returned (for rollback). On failure nothing changes; the caller decides caught (master) vs revert
 * (carry).
 */
export function convertForRecall(tm: TransmuterState, leg: 'master' | 'carry', block: number, gathered: number): ConversionResult {
  if (!(gathered > 0)) return { ok: false, received: 0, fee: 0, failure: null, delta: ZERO_DELTA };
  if (tm.refuseAt !== null && tm.refuseAt(block)) {
    return { ok: false, received: 0, fee: 0, failure: 'Refused', delta: ZERO_DELTA };
  }
  if (leg === 'master') {
    const fee = gathered * publicFeeRate(tm);                 // Transmuter.sol:1997-2007 (floor multiply)
    const effective = gathered - fee;
    if (effective > executionLpRoom(tm)) {                     // STEP 2b LP floor, :2019-2027
      return { ok: false, received: 0, fee: 0, failure: 'ExceedsUsdcLpFloor', delta: ZERO_DELTA };
    }
    const received = effective;                                // 1:1, :2042
    if (instantCdt(tm) < received) {                           // STEP 4 inventory, :2084-2087
      return { ok: false, received: 0, fee: 0, failure: 'InsufficientPairedBalance', delta: ZERO_DELTA };
    }
    const delta: TransmuterDelta = { lpSwappedIn: effective, cdtInventory: -received, recallFeesTaken: fee };
    applyTransmuterDelta(tm, delta);                           // accumulator += amount − fee, :2134-2136
    return { ok: true, received, fee, failure: null, delta };
  }
  // carry: fee-exempt, floor-exempt, no accumulator (carry Transmuter.sol:2286-2322); inventory only (:1952-1954).
  const received = gathered;
  if (instantCdt(tm) < received) {
    return { ok: false, received: 0, fee: 0, failure: 'InsufficientPairedBalance', delta: ZERO_DELTA };
  }
  const delta: TransmuterDelta = { lpSwappedIn: 0, cdtInventory: -received, recallFeesTaken: 0 };
  applyTransmuterDelta(tm, delta);
  return { ok: true, received, fee: 0, failure: null, delta };
}

export function applyTransmuterDelta(tm: TransmuterState, d: TransmuterDelta): void {
  tm.lpSwappedIn += d.lpSwappedIn;
  if (tm.cdtInventory !== Infinity) tm.cdtInventory += d.cdtInventory;
  tm.recallFeesTaken += d.recallFeesTaken;
}

export function undoTransmuterDelta(tm: TransmuterState, d: TransmuterDelta): void {
  tm.lpSwappedIn -= d.lpSwappedIn;
  if (tm.cdtInventory !== Infinity) tm.cdtInventory -= d.cdtInventory;
  tm.recallFeesTaken -= d.recallFeesTaken;
}
