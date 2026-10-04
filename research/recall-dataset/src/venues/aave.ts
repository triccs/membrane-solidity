// Aave v3 reserve exit model (spec §6.2 "Pool lending" row, §6.3 inputs, Appendix B B1).
// Source: aave-dao/aave-v3-origin@8305565ae3 (HEAD on 2026-10-04), cited below as `AAVE <file>:<line>`, where <file> is
// under src/contracts/: protocol/libraries/logic/{ReserveLogic,SupplyLogic,BorrowLogic,FlashLoanLogic,ValidationLogic,
// LiquidationLogic}.sol and misc/DefaultReserveInterestRateStrategyV2.sol.
// Membrane side: master 32056e97 contracts/vaults/DeploymentVaultAaveV3.sol:52-56 (the DV's `_venueLiquid` probe).
//
// What a withdrawal can take: every action moves `virtualUnderlyingBalance` (VUB) by its liquidityAdded / liquidityTaken
// (AAVE ReserveLogic.sol:160-165), in uint128 checked arithmetic, so a withdraw or borrow larger than VUB reverts.
// Donations to the aToken do not move VUB. The withdrawable ceiling is therefore min(position, VUB), and 0 while paused.

import type { BlockFlows } from './fill.ts';
import type { VenueStateRow } from '../schema.ts';

export const AAVE_SOURCE = 'aave-dao/aave-v3-origin@8305565ae3';

// ---------------------------------------------------------------------------------------------------------------------
// Interest-rate curve (DefaultReserveInterestRateStrategyV2)
// ---------------------------------------------------------------------------------------------------------------------

/** Rate data as fractions (bps / 1e4), the shape of `getInterestRateDataBps(reserve)` divided by 1e4. */
export interface AaveRateData {
  optimalUsageRatio: number;
  baseVariableBorrowRate: number;
  variableRateSlope1: number;
  variableRateSlope2: number;
}

/** `MAX_BORROW_RATE = 1000_00` bps = 1000% (AAVE DefaultReserveInterestRateStrategyV2.sol:37). */
export const AAVE_MAX_BORROW_RATE = 10;
/** `MIN_OPTIMAL_POINT = 1_00` bps (…V2.sol:40). */
export const AAVE_MIN_OPTIMAL_POINT = 0.01;
/** `MAX_OPTIMAL_POINT = 99_00` bps (…V2.sol:43). */
export const AAVE_MAX_OPTIMAL_POINT = 0.99;

/** Convert `getInterestRateDataBps` output to fractions and apply the setter's checks (…V2.sol:177-198). */
export function aaveRateDataFromBps(bps: AaveRateData): AaveRateData {
  const rd: AaveRateData = {
    optimalUsageRatio: bps.optimalUsageRatio / 1e4,
    baseVariableBorrowRate: bps.baseVariableBorrowRate / 1e4,
    variableRateSlope1: bps.variableRateSlope1 / 1e4,
    variableRateSlope2: bps.variableRateSlope2 / 1e4,
  };
  validateRateData(rd);
  return rd;
}

function validateRateData(rd: AaveRateData): void {
  if (rd.optimalUsageRatio < AAVE_MIN_OPTIMAL_POINT || rd.optimalUsageRatio > AAVE_MAX_OPTIMAL_POINT) {
    throw new Error(`aave: optimalUsageRatio ${rd.optimalUsageRatio} outside [0.01, 0.99] (InvalidOptimalUsageRatio)`);
  }
  if (rd.variableRateSlope1 > rd.variableRateSlope2) throw new Error('aave: slope1 > slope2 (Slope2MustBeGteSlope1)');
  if (rd.baseVariableBorrowRate + rd.variableRateSlope1 + rd.variableRateSlope2 > AAVE_MAX_BORROW_RATE + 1e-12) {
    throw new Error('aave: base + slope1 + slope2 > 1000% (InvalidMaxRate)');
  }
}

/**
 * Variable borrow APR at borrow usage u (AAVE …V2.sol:149-162):
 *   u ≤ u*: base + slope1·u/u*;   u > u*: base + slope1 + slope2·(u − u*)/(1 − u*).
 */
export function aaveBorrowRate(u: number, rd: AaveRateData): number {
  if (!(u >= 0 && u <= 1)) throw new Error(`aave: borrow usage ${u} outside [0, 1]`);
  if (u > rd.optimalUsageRatio) {
    return rd.baseVariableBorrowRate + rd.variableRateSlope1
      + (rd.variableRateSlope2 * (u - rd.optimalUsageRatio)) / (1 - rd.optimalUsageRatio);
  }
  return rd.baseVariableBorrowRate + (rd.variableRateSlope1 * u) / rd.optimalUsageRatio;
}

export interface AaveRateInputs {
  virtualUnderlyingBalance: number;
  totalDebt: number;
  /** `reserve.deficit`, passed to the strategy as `unbacked` (AAVE ReserveLogic.sol:146). */
  deficit: number;
  /** Reserve factor as a fraction (bps / 1e4). */
  reserveFactor: number;
  /** liquidityAdded / liquidityTaken of the action being priced (0 for a static read). */
  liquidityAdded?: number;
  liquidityTaken?: number;
}

export interface AaveRates { borrowRate: number; supplyRate: number; borrowUsageRatio: number; supplyUsageRatio: number }

/**
 * Borrow and supply APR as the strategy computes them (AAVE …V2.sol:124-170):
 *   available = VUB + added − taken; borrowUsage = debt/(available + debt); supplyUsage = debt/(available + debt + deficit);
 *   supplyRate = borrowRate · supplyUsage · (1 − reserveFactor). With zero debt: (0, base).
 */
export function aaveRates(i: AaveRateInputs, rd: AaveRateData): AaveRates {
  validateRateData(rd);
  if (i.totalDebt === 0) return { borrowRate: rd.baseVariableBorrowRate, supplyRate: 0, borrowUsageRatio: 0, supplyUsageRatio: 0 };
  const available = i.virtualUnderlyingBalance + (i.liquidityAdded ?? 0) - (i.liquidityTaken ?? 0);
  if (available < 0) throw new Error('aave: available liquidity below zero');
  const borrowUsageRatio = i.totalDebt / (available + i.totalDebt);
  const supplyUsageRatio = i.totalDebt / (available + i.totalDebt + i.deficit);
  const borrowRate = aaveBorrowRate(borrowUsageRatio, rd);
  const supplyRate = borrowRate * supplyUsageRatio * (1 - i.reserveFactor);
  return { borrowRate, supplyRate, borrowUsageRatio, supplyUsageRatio };
}

// ---------------------------------------------------------------------------------------------------------------------
// Reserve state, gating and the withdrawable amount
// ---------------------------------------------------------------------------------------------------------------------

/** One reserve at one block. Money in USD at the reserve asset's price (USDC/USDT = $1 in this dataset). */
export interface AaveReserveState {
  /** `getVirtualUnderlyingBalance(asset)`: the withdrawable ceiling. */
  virtualUnderlyingBalance: number;
  /** `asset.balanceOf(aToken)`: what the Membrane DV probe reads (B1). null when not loaded. */
  underlyingBalance: number | null;
  /** aToken totalSupply. */
  totalSupplied: number;
  /** `reserve.accruedToTreasury` in underlying units (counts toward the supply cap, AAVE ValidationLogic.sol:53-63). */
  accruedToTreasury: number;
  /** Variable debt totalSupply. */
  totalDebt: number;
  deficit: number;
  active: boolean;
  paused: boolean;
  frozen: boolean;
  borrowingEnabled: boolean;
  /** Supply cap in whole tokens (= USD at $1); 0 = no cap. */
  supplyCap: number;
  /** Borrow cap in whole tokens; 0 = no cap. */
  borrowCap: number;
}

/**
 * Build the reserve state from a `venue_state` row (spec §7.1: available_liq = VUB, underlying_balance = the B1 probe).
 * The row has no accruedToTreasury / active / borrowingEnabled columns, so the caller passes them; a null in a field the
 * model needs throws (a missing value is null, never zero).
 */
export function aaveStateFromVenueRow(
  row: Pick<VenueStateRow, 'venue_id' | 'block' | 'supply' | 'borrow' | 'available_liq' | 'underlying_balance' | 'deficit' | 'paused' | 'frozen' | 'supply_cap' | 'borrow_cap'>,
  extra: { accruedToTreasury: number; active: boolean; borrowingEnabled: boolean },
): AaveReserveState {
  const need = <T>(v: T | null, name: string): T => {
    if (v === null) throw new Error(`aaveStateFromVenueRow: ${row.venue_id}@${row.block} has null ${name}`);
    return v;
  };
  return {
    virtualUnderlyingBalance: need(row.available_liq, 'available_liq'),
    underlyingBalance: row.underlying_balance,
    totalSupplied: need(row.supply, 'supply'),
    accruedToTreasury: extra.accruedToTreasury,
    totalDebt: need(row.borrow, 'borrow'),
    deficit: need(row.deficit, 'deficit'),
    active: extra.active,
    paused: need(row.paused, 'paused'),
    frozen: need(row.frozen, 'frozen'),
    borrowingEnabled: extra.borrowingEnabled,
    supplyCap: need(row.supply_cap, 'supply_cap'),
    borrowCap: need(row.borrow_cap, 'borrow_cap'),
  };
}

/**
 * Model output: what a position of `positionUsd` can withdraw now = min(position, VUB); 0 if paused or inactive
 * (AAVE ValidationLogic.sol:80-82; ReserveLogic.sol:163-165). A frozen reserve still allows withdrawals.
 */
export function aaveAvailable(positionUsd: number, s: AaveReserveState): number {
  if (!s.active || s.paused) return 0;
  return Math.max(0, Math.min(positionUsd, s.virtualUnderlyingBalance));
}

/**
 * The Membrane DV's own probe (`DeploymentVaultAaveV3._venueLiquid`, master 32056e97
 * contracts/vaults/DeploymentVaultAaveV3.sol:52-56): min(aToken balance, asset.balanceOf(aToken)). It ignores pause and
 * reads the token balance, not VUB, so a donation lifts it above what `withdraw` can pay (B1). null if not loaded.
 */
export function aaveDvCodeProbe(positionUsd: number, s: AaveReserveState): number | null {
  if (s.underlyingBalance === null) return null;
  return Math.max(0, Math.min(positionUsd, s.underlyingBalance));
}

export type AaveRevert =
  | 'InvalidAmount' | 'ReserveInactive' | 'ReservePaused' | 'ReserveFrozen' | 'SupplyCapExceeded'
  | 'BorrowCapExceeded' | 'BorrowingNotEnabled' | 'NotEnoughAvailableUserBalance' | 'VirtualBalanceUnderflow';

export type AaveCheck = { ok: true } | { ok: false; reason: AaveRevert };

const OK: AaveCheck = { ok: true };

/** Supply gate (AAVE ValidationLogic.sol:45-63): active, not paused, not frozen, under the supply cap. */
export function aaveCanSupply(s: AaveReserveState, amount: number): AaveCheck {
  if (!(amount > 0)) return { ok: false, reason: 'InvalidAmount' };
  if (!s.active) return { ok: false, reason: 'ReserveInactive' };
  if (s.paused) return { ok: false, reason: 'ReservePaused' };
  if (s.frozen) return { ok: false, reason: 'ReserveFrozen' };
  if (s.supplyCap !== 0 && s.totalSupplied + amount + s.accruedToTreasury > s.supplyCap) return { ok: false, reason: 'SupplyCapExceeded' };
  return OK;
}

/** Withdraw gate (AAVE ValidationLogic.sol:77-82) plus the VUB underflow (ReserveLogic.sol:163-165). Frozen does not block. */
export function aaveCanWithdraw(s: AaveReserveState, amount: number, userBalance: number): AaveCheck {
  if (!(amount > 0)) return { ok: false, reason: 'InvalidAmount' };
  if (amount > userBalance) return { ok: false, reason: 'NotEnoughAvailableUserBalance' };
  if (!s.active) return { ok: false, reason: 'ReserveInactive' };
  if (s.paused) return { ok: false, reason: 'ReservePaused' };
  if (amount > s.virtualUnderlyingBalance) return { ok: false, reason: 'VirtualBalanceUnderflow' };
  return OK;
}

/** Borrow gate (AAVE ValidationLogic.sol:108-156) plus the VUB underflow. Health-factor checks are the caller's. */
export function aaveCanBorrow(s: AaveReserveState, amount: number, eModeBorrowable?: boolean): AaveCheck {
  if (!(amount > 0)) return { ok: false, reason: 'InvalidAmount' };
  if (!s.active) return { ok: false, reason: 'ReserveInactive' };
  if (s.paused) return { ok: false, reason: 'ReservePaused' };
  if (s.frozen) return { ok: false, reason: 'ReserveFrozen' };
  if (!(eModeBorrowable ?? s.borrowingEnabled)) return { ok: false, reason: 'BorrowingNotEnabled' };
  if (s.borrowCap !== 0 && s.totalDebt + amount > s.borrowCap) return { ok: false, reason: 'BorrowCapExceeded' };
  if (amount > s.virtualUnderlyingBalance) return { ok: false, reason: 'VirtualBalanceUnderflow' };
  return OK;
}

/** Repay gate (AAVE ValidationLogic.sol:175-189): active and not paused; a frozen reserve accepts repays. */
export function aaveCanRepay(s: AaveReserveState): AaveCheck {
  if (!s.active) return { ok: false, reason: 'ReserveInactive' };
  if (s.paused) return { ok: false, reason: 'ReservePaused' };
  return OK;
}

// ---------------------------------------------------------------------------------------------------------------------
// Flow rebuild from Pool logs, in tx order
// ---------------------------------------------------------------------------------------------------------------------

interface FlowBase { block: number; txIndex: number; logIndex: number }

/**
 * Pool events that touch one reserve, as decoded from logs. Amounts in USD at $1 (underlying units).
 * LiquidationCall: set `isDebtReserve` / `isCollateralReserve` for the reserve being rebuilt (both when collateral and debt
 * are the same asset). FlashLoan: the event's interestRateMode and premium.
 */
export type AaveFlow =
  | (FlowBase & { kind: 'Supply'; amount: number })
  | (FlowBase & { kind: 'Withdraw'; amount: number })
  | (FlowBase & { kind: 'Borrow'; amount: number })
  | (FlowBase & { kind: 'Repay'; amount: number; useATokens: boolean })
  | (FlowBase & {
      kind: 'LiquidationCall'; debtToCover: number; liquidatedCollateralAmount: number; receiveAToken: boolean;
      isDebtReserve: boolean; isCollateralReserve: boolean;
    })
  | (FlowBase & { kind: 'FlashLoan'; amount: number; premium: number; interestRateMode: number })
  | (FlowBase & { kind: 'DeficitCreated'; amount: number })
  | (FlowBase & { kind: 'DeficitCovered'; amount: number });

/** How one flow moves VUB, and which fill-rule bucket it belongs to. */
export interface AaveFlowEffect { inflow: number; withdraw: number; borrow: number; debtDelta: number; deficitDelta: number; supplyDelta: number }

/**
 * VUB effect of one event, each line from the code path that emits it:
 * - Supply: +amount (SupplyLogic.sol:54-60).
 * - Withdraw: −amount (SupplyLogic.sol:138-144).
 * - Borrow: −amount (BorrowLogic.sol:83-89; releaseUnderlying).
 * - Repay: +amount, or 0 with aTokens (BorrowLogic.sol:171-177).
 * - LiquidationCall: debt reserve +debtToCover (LiquidationLogic.sol:546-552); collateral reserve −liquidatedCollateral
 *   unless receiveAToken (LiquidationLogic.sol:390-411, 474-480). The protocol fee moves aTokens, not underlying (:414-435).
 * - FlashLoan mode 0: −amount then +amount+premium in the same tx, net +premium (FlashLoanLogic.sol:84, 229-235).
 *   Mode ≠ 0: the underlying left at :84 and the companion Borrow event (BorrowLogic.sol:105, releaseUnderlying=false,
 *   FlashLoanLogic.sol:130-142) carries the −amount; the FlashLoan event itself adds nothing (else it double counts).
 * - DeficitCreated / DeficitCovered: no VUB change (LiquidationLogic.sol:536-540; 119-127 updates with 0, 0).
 */
export function aaveFlowEffect(f: AaveFlow): AaveFlowEffect {
  const e: AaveFlowEffect = { inflow: 0, withdraw: 0, borrow: 0, debtDelta: 0, deficitDelta: 0, supplyDelta: 0 };
  switch (f.kind) {
    case 'Supply': e.inflow = f.amount; e.supplyDelta = f.amount; break;
    case 'Withdraw': e.withdraw = f.amount; e.supplyDelta = -f.amount; break;
    case 'Borrow': e.borrow = f.amount; e.debtDelta = f.amount; break;
    case 'Repay':
      e.debtDelta = -f.amount;
      if (f.useATokens) e.supplyDelta = -f.amount; else e.inflow = f.amount;
      break;
    case 'LiquidationCall':
      if (f.isDebtReserve) { e.inflow += f.debtToCover; e.debtDelta -= f.debtToCover; }
      if (f.isCollateralReserve && !f.receiveAToken) { e.withdraw += f.liquidatedCollateralAmount; e.supplyDelta -= f.liquidatedCollateralAmount; }
      break;
    case 'FlashLoan':
      if (f.interestRateMode === 0) { e.inflow = f.premium; }
      break;
    case 'DeficitCreated': e.deficitDelta = f.amount; e.debtDelta = -f.amount; break;
    case 'DeficitCovered': e.deficitDelta = -f.amount; break;
  }
  return e;
}

export interface AaveTraceRow {
  flow: AaveFlow;
  vubBefore: number;
  vubAfter: number;
  /** A Withdraw or Borrow whose amount exceeds the pre-tx VUB: impossible on chain, so the loaded logs are incomplete. */
  violation: boolean;
}

export interface AaveRebuild {
  trace: AaveTraceRow[];
  /** One row per block that holds a flow: VUB at block start and end, bucketed for the fill rule. */
  blocks: BlockFlows[];
  end: AaveReserveState;
  /** totalDebt and totalSupplied move by event amounts only; index growth between events is not modeled. */
  debtExcludesAccrual: true;
}

/** Numerical: relative tolerance when comparing a logged amount with the rebuilt VUB. Not a modeling assumption. */
export const AAVE_REBUILD_REL_TOL = 1e-9;

function flowOrder(a: FlowBase, b: FlowBase): number {
  return a.block - b.block || a.txIndex - b.txIndex || a.logIndex - b.logIndex;
}

/**
 * Rebuild a reserve block by block from its start state and its logs in tx order (spec §6.2: borrowers compete with
 * withdrawers). VUB is exact. A Withdraw/Borrow above the pre-tx VUB cannot happen on chain, so it means the loaded logs
 * are incomplete: `onViolation: 'throw'` stops; `'record'` flags the trace row and lets VUB go negative (never clamped), so
 * the fill rule then refuses the block. `pausedBlocks` marks blocks where the reserve was paused (from config reads).
 */
export function rebuildAaveReserve(
  start: AaveReserveState,
  flows: AaveFlow[],
  opts: { pausedBlocks?: Set<number>; onViolation: 'throw' | 'record' },
): AaveRebuild {
  const pausedBlocks = opts.pausedBlocks;
  const sorted = [...flows].sort(flowOrder);
  const s: AaveReserveState = { ...start };
  const trace: AaveTraceRow[] = [];
  const blocks: BlockFlows[] = [];
  let cur: BlockFlows | null = null;
  for (const f of sorted) {
    if (cur === null || cur.block !== f.block) {
      if (cur !== null) { cur.endLiquidity = s.virtualUnderlyingBalance; blocks.push(cur); }
      cur = { block: f.block, startLiquidity: s.virtualUnderlyingBalance, inflows: 0, withdraws: 0, borrows: 0, paused: pausedBlocks?.has(f.block) ?? false };
    }
    const e = aaveFlowEffect(f);
    const before = s.virtualUnderlyingBalance;
    const violation = e.withdraw + e.borrow > before + e.inflow + AAVE_REBUILD_REL_TOL * Math.max(1, before);
    if (violation && opts.onViolation === 'throw') {
      throw new Error(`aave rebuild: ${f.kind} at block ${f.block} tx ${f.txIndex} log ${f.logIndex} takes ${e.withdraw + e.borrow} > VUB ${before}; logs incomplete`);
    }
    s.virtualUnderlyingBalance = before + e.inflow - e.withdraw - e.borrow;
    s.totalDebt += e.debtDelta;
    s.deficit += e.deficitDelta;
    s.totalSupplied += e.supplyDelta;
    if (s.underlyingBalance !== null) s.underlyingBalance += e.inflow - e.withdraw - e.borrow;
    trace.push({ flow: f, vubBefore: before, vubAfter: s.virtualUnderlyingBalance, violation });
    cur.inflows += e.inflow;
    cur.withdraws += e.withdraw;
    cur.borrows += e.borrow;
  }
  if (cur !== null) { cur.endLiquidity = s.virtualUnderlyingBalance; blocks.push(cur); }
  return { trace, blocks, end: s, debtExcludesAccrual: true };
}

/** Spec §11 step 2 check on a rebuild: every observed Withdraw.amount ≤ the pre-tx available. Returns the offenders. */
export function aaveWithdrawsAboveAvailable(trace: AaveTraceRow[]): AaveTraceRow[] {
  return trace.filter((t) => t.flow.kind === 'Withdraw' && t.flow.amount > t.vubBefore + AAVE_REBUILD_REL_TOL * Math.max(1, t.vubBefore));
}
