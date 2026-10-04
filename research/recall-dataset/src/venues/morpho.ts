// Morpho exit models (spec §6.2 "Vault, queue walk" and "Vault, adapters" rows) and the AdaptiveCurveIrm borrow-rate
// path for incumbent borrow cost (spec §4.5, §8.2 "Incumbent legs").
// Sources (HEAD on 2026-10-04):
//   BLUE  = morpho-org/morpho-blue@8e26ca6a8d:src/Morpho.sol
//   IRM   = morpho-org/morpho-blue-irm@b9a580635f:src/adaptive-curve-irm/AdaptiveCurveIrm.sol
//   IRMC  = …@b9a580635f:src/adaptive-curve-irm/libraries/ConstantsLib.sol;  EXP = …/libraries/ExpLib.sol
//   MM11  = morpho-org/metamorpho-v1.1@3b17547ee4:src/MetaMorphoV1_1.sol
//   MM10  = morpho-org/metamorpho@ded84e5966:src/MetaMorpho.sol
//   V2    = morpho-org/vault-v2@30ca75f6ab:src/VaultV2.sol;  V2C = …/src/libraries/ConstantsLib.sol
// Membrane side: master 32056e97 contracts/vaults/DeploymentVault4626.sol:51-55 (DV probe = min(maxWithdraw, previewRedeem)).

import type { BlockFlows } from './fill.ts';
import { SECONDS_PER_YEAR } from './math.ts';

export const MORPHO_SOURCES = {
  blue: 'morpho-org/morpho-blue@8e26ca6a8d',
  irm: 'morpho-org/morpho-blue-irm@b9a580635f',
  metamorphoV1_1: 'morpho-org/metamorpho-v1.1@3b17547ee4',
  metamorphoV1_0: 'morpho-org/metamorpho@ded84e5966',
  vaultV2: 'morpho-org/vault-v2@30ca75f6ab',
} as const;

// ---------------------------------------------------------------------------------------------------------------------
// Morpho Blue market liquidity
// ---------------------------------------------------------------------------------------------------------------------

/** Market totals in loan-token units (USD at $1). `fee` as a fraction. */
export interface MorphoMarketTotals {
  totalSupplyAssets: number;
  totalBorrowAssets: number;
  fee?: number;
}

/**
 * Withdrawable liquidity of a market = totalSupplyAssets − totalBorrowAssets: `withdraw` reverts INSUFFICIENT_LIQUIDITY
 * when it would push totalBorrow above totalSupply (BLUE:221-223). MetaMorpho also caps by the singleton's loan-token
 * balance, which binds only inside a flash-loan callback (MM11:889-892); pass it when known.
 */
export function morphoMarketAvailable(m: MorphoMarketTotals, morphoLoanBalance?: number | null): number {
  const free = Math.max(0, m.totalSupplyAssets - m.totalBorrowAssets);
  return morphoLoanBalance === undefined || morphoLoanBalance === null ? free : Math.min(free, morphoLoanBalance);
}

/** Utilization as the IRM reads it: totalBorrow / totalSupply, 0 if no supply (IRM:78-79). */
export function morphoUtilization(m: MorphoMarketTotals): number {
  return m.totalSupplyAssets > 0 ? m.totalBorrowAssets / m.totalSupplyAssets : 0;
}

// ---------------------------------------------------------------------------------------------------------------------
// MetaMorpho V1.0 / V1.1 queue walk
// ---------------------------------------------------------------------------------------------------------------------

export interface QueueEntry {
  marketId: string;
  /** The vault's supply in this market, in assets (`supplyShares.toAssetsDown(...)`). */
  vaultSupplyAssets: number;
  market: MorphoMarketTotals;
  morphoLoanBalance?: number | null;
  /** The market's `withdraw` reverts (e.g. paused token); the walk skips it via try/catch (MM11:839-842). */
  reverts?: boolean;
}

/** `_withdrawable` (MM11:883-895; MM10:862-874): min(vault supply, market available). 0 for a reverting market. */
export function queueEntryWithdrawable(e: QueueEntry): number {
  if (e.reverts) return 0;
  return Math.max(0, Math.min(e.vaultSupplyAssets, morphoMarketAvailable(e.market, e.morphoLoanBalance)));
}

/** Σ over the withdraw queue of min(vault supply_i, market available_i): the vault's reachable liquidity. */
export function metaMorphoReachable(queue: QueueEntry[]): number {
  return queue.reduce((acc, e) => acc + queueEntryWithdrawable(e), 0);
}

/**
 * `maxWithdraw(owner)` (MM11:545-547, 619-630): the owner's assets minus what the simulated walk cannot serve. A DV over
 * a MetaMorpho vault probes min(maxWithdraw, previewRedeem(balance)) (DeploymentVault4626.sol:51-55).
 */
export function metaMorphoMaxWithdraw(ownerAssets: number, queue: QueueEntry[]): number {
  return Math.max(0, Math.min(ownerAssets, metaMorphoReachable(queue)));
}

export interface QueueWithdrawResult {
  /** false: the walk could not gather `assets` and the whole call reverts NotEnoughLiquidity (MM11:848). */
  ok: boolean;
  total: number;
  perMarket: { marketId: string; withdrawn: number }[];
  /** The queue after the walk (vault supply and market supply reduced), for the next claimant in the block. */
  after: QueueEntry[];
}

/**
 * `_withdrawMorpho(assets)` (MM11:828-849; MM10:807-828): walk the withdrawQueue in order, taking
 * min(_withdrawable_i, remaining) from each; all or nothing per call. On revert nothing moves.
 */
export function metaMorphoWithdraw(queue: QueueEntry[], assets: number): QueueWithdrawResult {
  let remaining = assets;
  const perMarket: { marketId: string; withdrawn: number }[] = [];
  const after: QueueEntry[] = queue.map((e) => ({ ...e, market: { ...e.market } }));
  for (const e of after) {
    if (remaining <= 0) break;
    const take = Math.min(queueEntryWithdrawable(e), remaining);
    if (take > 0) {
      e.vaultSupplyAssets -= take;
      e.market.totalSupplyAssets -= take;
      if (e.morphoLoanBalance !== undefined && e.morphoLoanBalance !== null) e.morphoLoanBalance -= take;
      remaining -= take;
      perMarket.push({ marketId: e.marketId, withdrawn: take });
    }
  }
  if (remaining > 0) return { ok: false, total: 0, perMarket: [], after: queue };
  return { ok: true, total: assets, perMarket, after };
}

/**
 * What a Membrane `DeploymentVault4626` reports liquid over an ERC-4626 venue (master 32056e97
 * contracts/vaults/DeploymentVault4626.sol:51-55): min(venue.maxWithdraw(dv), venue.previewRedeem(balance)). Over a
 * MetaMorpho vault, maxWithdraw is `metaMorphoMaxWithdraw`; over a Vault V2 it is 0 (VAULT_V2_MEMBRANE_REACHABLE).
 */
export function dv4626VenueLiquid(venueMaxWithdraw: number, heldAssets: number): number {
  return Math.max(0, Math.min(venueMaxWithdraw, heldAssets));
}

// ---------------------------------------------------------------------------------------------------------------------
// Morpho Blue market flow rebuild (Supply / Withdraw / Borrow / Repay / Liquidate logs)
// ---------------------------------------------------------------------------------------------------------------------

interface FlowBase { block: number; txIndex: number; logIndex: number }

/** Market events in loan-token units. Liquidate: `repaidAssets` and `badDebtAssets` from the event (BLUE:406-408). */
export type MorphoFlow =
  | (FlowBase & { kind: 'Supply'; assets: number })
  | (FlowBase & { kind: 'Withdraw'; assets: number })
  | (FlowBase & { kind: 'Borrow'; assets: number })
  | (FlowBase & { kind: 'Repay'; assets: number })
  | (FlowBase & { kind: 'Liquidate'; repaidAssets: number; badDebtAssets: number })
  | (FlowBase & { kind: 'AccrueInterest'; interest: number });

/** Numerical: relative tolerance when comparing a logged amount with the rebuilt liquidity. Not a modeling assumption. */
export const MORPHO_REBUILD_REL_TOL = 1e-9;

/**
 * Rebuild a market's withdrawable liquidity (supply − borrow) from its logs in tx order.
 * Supply +, Repay +, Liquidate +repaid (BLUE:382-386); Withdraw −, Borrow − (each reverts when liquidity is short, BLUE:223,
 * and the borrow check); bad debt and accrued interest move supply and borrow together, so liquidity is unchanged
 * (BLUE:399-400, 489-491). A Withdraw/Borrow above pre-tx liquidity means incomplete logs and throws.
 */
export function rebuildMorphoMarket(start: MorphoMarketTotals, flows: MorphoFlow[]): { blocks: BlockFlows[]; end: MorphoMarketTotals } {
  const sorted = [...flows].sort((a, b) => a.block - b.block || a.txIndex - b.txIndex || a.logIndex - b.logIndex);
  const m: MorphoMarketTotals = { ...start };
  const blocks: BlockFlows[] = [];
  let cur: BlockFlows | null = null;
  for (const f of sorted) {
    if (cur === null || cur.block !== f.block) {
      if (cur !== null) { cur.endLiquidity = morphoMarketAvailable(m); blocks.push(cur); }
      cur = { block: f.block, startLiquidity: morphoMarketAvailable(m), inflows: 0, withdraws: 0, borrows: 0 };
    }
    const avail = morphoMarketAvailable(m);
    const tol = MORPHO_REBUILD_REL_TOL * Math.max(1, avail);
    switch (f.kind) {
      case 'Supply': m.totalSupplyAssets += f.assets; cur.inflows += f.assets; break;
      case 'Repay': m.totalBorrowAssets -= f.assets; cur.inflows += f.assets; break;
      case 'Liquidate':
        m.totalBorrowAssets -= f.repaidAssets + f.badDebtAssets;
        m.totalSupplyAssets -= f.badDebtAssets;
        cur.inflows += f.repaidAssets;
        break;
      case 'Withdraw':
        if (f.assets > avail + tol) throw new Error(`morpho rebuild: Withdraw ${f.assets} > available ${avail} at block ${f.block}`);
        m.totalSupplyAssets -= f.assets; cur.withdraws += f.assets; break;
      case 'Borrow':
        if (f.assets > avail + tol) throw new Error(`morpho rebuild: Borrow ${f.assets} > available ${avail} at block ${f.block}`);
        m.totalBorrowAssets += f.assets; cur.borrows += f.assets; break;
      case 'AccrueInterest': m.totalBorrowAssets += f.interest; m.totalSupplyAssets += f.interest; break;
    }
  }
  if (cur !== null) { cur.endLiquidity = morphoMarketAvailable(m); blocks.push(cur); }
  return { blocks, end: m };
}

// ---------------------------------------------------------------------------------------------------------------------
// Morpho Vault V2 (adapters)
// ---------------------------------------------------------------------------------------------------------------------

/** `MAX_FORCE_DEALLOCATE_PENALTY = 0.02e18` (V2C:12). */
export const VAULT_V2_MAX_FORCE_DEALLOCATE_PENALTY = 0.02;

/**
 * What Membrane can recall from a Vault V2: 0. `maxWithdraw` is hard-coded to 0 (V2:707-715) and the DV probe reads
 * `venue.maxWithdraw` (DeploymentVault4626.sol:51-55), so the DV reports nothing liquid (spec Appendix B, B2).
 */
export const VAULT_V2_MEMBRANE_REACHABLE = 0;

export interface VaultV2State {
  /** `asset.balanceOf(vault)`: idle assets (V2:769). */
  idle: number;
  /** Liquidity the liquidity adapter can deallocate now (V2:770-772). 0 if no liquidity adapter. */
  liquidityAdapterLiquidity: number;
  /** Other adapters: deallocatable liquidity and their `forceDeallocatePenalty` (fraction). */
  otherAdapters: { id: string; liquidity: number; forceDeallocatePenalty: number }[];
}

export interface VaultV2ExitResult {
  /** idle + liquidity adapter, no penalty (V2:765-783). */
  noPenalty: number;
  /** Assets received through forceDeallocate + withdraw on other adapters. */
  viaForceDeallocate: number;
  /** Penalty paid in assets (returned to the vault, V2:785-798). */
  penalty: number;
  /** noPenalty + viaForceDeallocate. */
  received: number;
  /** What the position gave up: received + penalty. */
  consumed: number;
  perAdapter: { id: string; deallocated: number; penalty: number }[];
}

/**
 * A direct holder's exit from a Vault V2 (not Membrane's: see VAULT_V2_MEMBRANE_REACHABLE).
 * Below the penalty: min(position, idle + liquidity adapter). With `allowForceDeallocate`, for each other adapter in
 * `order`: deallocate d = min(liquidity, remaining/(1 + p)), pay penalty d·p and withdraw d (the optimal amount in the
 * source comment, V2:788). The visiting order is the exiter's choice, so the caller states it.
 */
export function vaultV2Exit(
  positionAssets: number,
  s: VaultV2State,
  opts: { allowForceDeallocate: boolean; order: 'as_given' | 'lowest_penalty_first'; maxPenalty: number },
): VaultV2ExitResult {
  for (const a of s.otherAdapters) {
    if (a.forceDeallocatePenalty < 0 || a.forceDeallocatePenalty > VAULT_V2_MAX_FORCE_DEALLOCATE_PENALTY) {
      throw new Error(`vault v2: adapter ${a.id} penalty ${a.forceDeallocatePenalty} outside [0, 2%] (PenaltyTooHigh, V2:526)`);
    }
  }
  const noPenalty = Math.max(0, Math.min(positionAssets, s.idle + s.liquidityAdapterLiquidity));
  let remaining = positionAssets - noPenalty;
  let viaForceDeallocate = 0;
  let penalty = 0;
  const perAdapter: { id: string; deallocated: number; penalty: number }[] = [];
  if (opts.allowForceDeallocate && remaining > 0) {
    const adapters = opts.order === 'lowest_penalty_first'
      ? [...s.otherAdapters].sort((a, b) => a.forceDeallocatePenalty - b.forceDeallocatePenalty)
      : s.otherAdapters;
    for (const a of adapters) {
      if (remaining <= 0) break;
      if (a.forceDeallocatePenalty > opts.maxPenalty) continue;
      const d = Math.max(0, Math.min(a.liquidity, remaining / (1 + a.forceDeallocatePenalty)));
      if (d <= 0) continue;
      const pen = d * a.forceDeallocatePenalty;
      viaForceDeallocate += d;
      penalty += pen;
      remaining -= d + pen;
      perAdapter.push({ id: a.id, deallocated: d, penalty: pen });
    }
  }
  return { noPenalty, viaForceDeallocate, penalty, received: noPenalty + viaForceDeallocate, consumed: noPenalty + viaForceDeallocate + penalty, perAdapter };
}

// ---------------------------------------------------------------------------------------------------------------------
// AdaptiveCurveIrm
// ---------------------------------------------------------------------------------------------------------------------

/** Constants of IRMC (lines 10-32), rates as APR (the source stores per-second WAD; the curve is linear in the rate). */
export const IRM = {
  CURVE_STEEPNESS: 4,                         // IRMC:10
  ADJUSTMENT_SPEED_PER_S: 50 / SECONDS_PER_YEAR, // IRMC:16, 50/year
  TARGET_UTILIZATION: 0.9,                    // IRMC:20
  INITIAL_RATE_AT_TARGET: 0.04,               // IRMC:24, APR
  MIN_RATE_AT_TARGET: 0.001,                  // IRMC:28, APR
  MAX_RATE_AT_TARGET: 2.0,                    // IRMC:32, APR
} as const;

const LN_2 = 0.693147180559945309;           // EXP:12
const LN_WEI = -41.446531673892822312;        // EXP:15
const WEXP_UPPER_BOUND = 93.859467695000404319; // EXP:19

/**
 * `ExpLib.wExp` (EXP:25-48) in floats: x = q·ln2 + r with q rounded half toward zero, e^r by a 2nd-order Taylor
 * polynomial, times 2^q. It differs from e^x by up to ~0.7% (r³/6 at |r| = ln2/2); the IRM uses it, so this does too.
 */
export function morphoWExp(x: number): number {
  if (x < LN_WEI) return 0;
  if (x >= WEXP_UPPER_BOUND) return Math.exp(WEXP_UPPER_BOUND);
  const adj = x < 0 ? -(LN_2 / 2) : LN_2 / 2;
  const q = Math.trunc((x + adj) / LN_2);
  const r = x - q * LN_2;
  const expR = 1 + r + (r * r) / 2;
  return expR * Math.pow(2, q);
}

/** err(u) = (u − u_target)/(u > u_target ? 1 − u_target : u_target) (IRM:81-84). */
export function irmErr(u: number): number {
  const norm = u > IRM.TARGET_UTILIZATION ? 1 - IRM.TARGET_UTILIZATION : IRM.TARGET_UTILIZATION;
  return (u - IRM.TARGET_UTILIZATION) / norm;
}

/** r = ((1 − 1/C)·err + 1)·rateAtTarget if err < 0, else ((C − 1)·err + 1)·rateAtTarget (IRM:132-141). */
export function irmCurve(rateAtTarget: number, err: number): number {
  const coeff = err < 0 ? 1 - 1 / IRM.CURVE_STEEPNESS : IRM.CURVE_STEEPNESS - 1;
  return (coeff * err + 1) * rateAtTarget;
}

/** clamp(start·wExp(linearAdaptation), MIN, MAX) (IRM:143-149). */
export function irmNewRateAtTarget(startRateAtTarget: number, linearAdaptation: number): number {
  const v = startRateAtTarget * morphoWExp(linearAdaptation);
  return Math.min(IRM.MAX_RATE_AT_TARGET, Math.max(IRM.MIN_RATE_AT_TARGET, v));
}

export interface IrmRead {
  /** Average borrow APR over the elapsed interval, the rate Morpho Blue accrues with (IRM:76-130). */
  avgBorrowRate: number;
  /** rateAtTarget stored after the call. */
  endRateAtTarget: number;
}

/**
 * `_borrowRate` (IRM:76-130). `rateAtTarget = 0` means the market's first interaction (INITIAL_RATE_AT_TARGET).
 * The average uses the source's N = 2 trapezoid: (start + end + 2·mid)/4.
 */
export function irmBorrowRate(utilization: number, rateAtTarget: number, elapsedS: number): IrmRead {
  const err = irmErr(utilization);
  if (rateAtTarget === 0) {
    return { avgBorrowRate: irmCurve(IRM.INITIAL_RATE_AT_TARGET, err), endRateAtTarget: IRM.INITIAL_RATE_AT_TARGET };
  }
  const linearAdaptation = IRM.ADJUSTMENT_SPEED_PER_S * err * elapsedS;
  if (linearAdaptation === 0) return { avgBorrowRate: irmCurve(rateAtTarget, err), endRateAtTarget: rateAtTarget };
  const end = irmNewRateAtTarget(rateAtTarget, linearAdaptation);
  const mid = irmNewRateAtTarget(rateAtTarget, linearAdaptation / 2);
  const avg = (rateAtTarget + end + 2 * mid) / 4;
  return { avgBorrowRate: irmCurve(avg, err), endRateAtTarget: end };
}

/** Supply APR = borrow APR · utilization · (1 − fee) (fee share minted to feeRecipient, BLUE:493-502). */
export function morphoSupplyRate(borrowRate: number, utilization: number, fee: number): number {
  return borrowRate * utilization * (1 - fee);
}

export interface IrmStep { ts: number; utilization: number }
export interface IrmPathRow { ts: number; utilization: number; avgBorrowRate: number; rateAtTarget: number }

/**
 * Borrow-rate path for a market whose utilization changes at the given timestamps (each step is one market
 * interaction). Each row's `avgBorrowRate` applies over (previous ts, ts]: the IRM reads utilization as of the previous
 * interaction (the market state passed in, IRM:76-79) and adapts over the elapsed time.
 */
export function irmRatePath(startRateAtTarget: number, startTs: number, startUtilization: number, steps: IrmStep[]): IrmPathRow[] {
  const sorted = [...steps].sort((a, b) => a.ts - b.ts);
  let rat = startRateAtTarget;
  let lastTs = startTs;
  let lastU = startUtilization;
  const out: IrmPathRow[] = [];
  for (const s of sorted) {
    if (s.ts < lastTs) throw new Error(`irmRatePath: step at ${s.ts} before ${lastTs}`);
    const read = irmBorrowRate(lastU, rat, s.ts - lastTs);
    rat = read.endRateAtTarget;
    out.push({ ts: s.ts, utilization: lastU, avgBorrowRate: read.avgBorrowRate, rateAtTarget: rat });
    lastTs = s.ts;
    lastU = s.utilization;
  }
  return out;
}
