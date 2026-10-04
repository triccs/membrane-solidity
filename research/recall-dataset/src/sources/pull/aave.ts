// Aave v3 reserve-state puller (spec §6.2 "Pool lending" row :692, §7.2 load_venue_state :870). Emits venue_state rows.
// AAVE = aave-dao/aave-v3-origin@8305565ae3:src/contracts.
//
// Per block (one batched eth_call round, then a second for the token-level reads):
//   Pool.getReserveData(asset)               → ReserveDataLegacy (AAVE/protocol/libraries/types/DataTypes.sol:9-40;
//                                               filled at AAVE/protocol/pool/Pool.sol:438-460)
//   Pool.getVirtualUnderlyingBalance(asset)  → available_liq (AAVE/protocol/pool/Pool.sol:463-467)
//   Pool.getReserveDeficit(asset)            → deficit (AAVE/protocol/pool/Pool.sol:903)
//   aToken.totalSupply(), variableDebtToken.totalSupply() → supply, borrow
//   asset.balanceOf(aToken)                  → underlying_balance (the B1 code probe, spec :775)
//   strategy.getInterestRateDataBps(asset)   → optimal_usage_ratio (AAVE/interfaces/IDefaultInterestRateStrategyV2.sol:24-29,104)
// Utilization = debt / (virtualUnderlyingBalance + debt), the strategy's borrowUsageRatio
// (AAVE/misc/DefaultReserveInterestRateStrategyV2.sol:134-141; liquidityAdded/Taken are 0 for a view).
// A call that reverts (older pool versions lack getVirtualUnderlyingBalance / getReserveDeficit) yields null.

import type { VenueStateRow } from '../../schema.ts';
import { decodeLog, toTopic, type EventParam } from '../abi.ts';
import { getBlockTimestamps, getLogs, type RpcClient } from '../rpc.ts';
import { blankVenueStateRow, callMany, maybe, must, units, RAY } from './common.ts';
import { EV, FN } from './selectors.ts';

/** ReserveDataLegacy as a tuple (DataTypes.sol:9-40); configuration is struct { uint256 data }. */
export const RESERVE_DATA_LEGACY = '((uint256),uint128,uint128,uint128,uint128,uint128,uint40,uint16,address,address,address,address,uint128,uint128,uint128)';

export interface ReserveDataLegacy {
  configuration: bigint;
  liquidityIndex: bigint; currentLiquidityRate: bigint; variableBorrowIndex: bigint; currentVariableBorrowRate: bigint;
  currentStableBorrowRate: bigint; lastUpdateTimestamp: number; id: number;
  aTokenAddress: string; stableDebtTokenAddress: string; variableDebtTokenAddress: string; interestRateStrategyAddress: string;
  accruedToTreasury: bigint; unbacked: bigint; isolationModeTotalDebt: bigint;
}

export function decodeReserveData(v: readonly unknown[]): ReserveDataLegacy {
  const t = v[0] as unknown[];
  return {
    configuration: (t[0] as bigint[])[0]!,
    liquidityIndex: t[1] as bigint, currentLiquidityRate: t[2] as bigint, variableBorrowIndex: t[3] as bigint,
    currentVariableBorrowRate: t[4] as bigint, currentStableBorrowRate: t[5] as bigint,
    lastUpdateTimestamp: Number(t[6] as bigint), id: Number(t[7] as bigint),
    aTokenAddress: t[8] as string, stableDebtTokenAddress: t[9] as string, variableDebtTokenAddress: t[10] as string,
    interestRateStrategyAddress: t[11] as string, accruedToTreasury: t[12] as bigint, unbacked: t[13] as bigint,
    isolationModeTotalDebt: t[14] as bigint,
  };
}

/** ReserveConfiguration bit layout (AAVE/protocol/libraries/configuration/ReserveConfiguration.sol:13-53). */
export interface ReserveConfig {
  ltvBps: number; liquidationThresholdBps: number; liquidationBonusBps: number; decimals: number;
  active: boolean; frozen: boolean; borrowingEnabled: boolean; paused: boolean; flashLoanEnabled: boolean;
  reserveFactorBps: number; borrowCap: number; supplyCap: number; liquidationProtocolFeeBps: number;
}

const bits = (x: bigint, start: number, width: number): bigint => (x >> BigInt(start)) & ((1n << BigInt(width)) - 1n);

export function decodeReserveConfig(data: bigint): ReserveConfig {
  return {
    ltvBps: Number(bits(data, 0, 16)),
    liquidationThresholdBps: Number(bits(data, 16, 16)),
    liquidationBonusBps: Number(bits(data, 32, 16)),
    decimals: Number(bits(data, 48, 8)),
    active: bits(data, 56, 1) === 1n,
    frozen: bits(data, 57, 1) === 1n,
    borrowingEnabled: bits(data, 58, 1) === 1n,
    paused: bits(data, 60, 1) === 1n,
    flashLoanEnabled: bits(data, 63, 1) === 1n,
    reserveFactorBps: Number(bits(data, 64, 16)),
    borrowCap: Number(bits(data, 80, 36)),
    supplyCap: Number(bits(data, 116, 36)),
    liquidationProtocolFeeBps: Number(bits(data, 152, 16)),
  };
}

/** ASSUMPTION (not code-backed): the reserve asset is a USD stable at $1. Pass `assetUsd` to override per call. */
export const STABLE_ASSET_USD = 1;

export interface AaveReserveRef {
  venueId: string;
  pool: string;
  asset: string;
  /** USD per asset unit; defaults to STABLE_ASSET_USD and the row is labeled. */
  assetUsd?: number;
}

export interface AaveReserveSnapshot {
  row: VenueStateRow;
  reserve: ReserveDataLegacy;
  config: ReserveConfig;
  /** Caps are stored in whole tokens; 0 means no cap (ReserveConfiguration.sol getSupplyCap/getBorrowCap). */
  supplyCapUnlimited: boolean;
  borrowCapUnlimited: boolean;
  labels: string[];
}

export async function pullAaveReserveState(c: RpcClient, ref: AaveReserveRef, block: number, ts?: number): Promise<AaveReserveSnapshot> {
  const [rd] = await callMany(c, [{ to: ref.pool, sig: FN.getReserveData.sig, args: [ref.asset], returns: [RESERVE_DATA_LEGACY] }], block);
  const reserve = decodeReserveData(must(rd!, 'getReserveData'));
  const config = decodeReserveConfig(reserve.configuration);
  const [vub, deficit, aSupply, vDebt, bal, rate] = await callMany(c, [
    { to: ref.pool, sig: FN.getVirtualUnderlyingBalance.sig, args: [ref.asset], returns: ['uint128'] },
    { to: ref.pool, sig: FN.getReserveDeficit.sig, args: [ref.asset], returns: ['uint256'] },
    { to: reserve.aTokenAddress, sig: FN.totalSupply.sig, returns: ['uint256'] },
    { to: reserve.variableDebtTokenAddress, sig: FN.totalSupply.sig, returns: ['uint256'] },
    { to: ref.asset, sig: FN.balanceOf.sig, args: [reserve.aTokenAddress], returns: ['uint256'] },
    { to: reserve.interestRateStrategyAddress, sig: FN.getInterestRateDataBps.sig, args: [ref.asset], returns: ['(uint16,uint32,uint32,uint32)'] },
  ], block);
  const blockTs = ts ?? (await getBlockTimestamps(c, [block])).get(block)!;
  const px = ref.assetUsd ?? STABLE_ASSET_USD;
  const d = config.decimals;
  const usd = (raw: bigint) => units(raw, d) * px;
  const row = blankVenueStateRow(ref.venueId, block, blockTs);
  const vubRaw = maybe(vub!)?.[0] as bigint | undefined;
  const debtRaw = maybe(vDebt!)?.[0] as bigint | undefined;
  row.supply = maybe(aSupply!) ? usd(maybe(aSupply!)![0] as bigint) : null;
  row.borrow = debtRaw !== undefined ? usd(debtRaw) : null;
  row.available_liq = vubRaw !== undefined ? usd(vubRaw) : null;
  row.underlying_balance = maybe(bal!) ? usd(maybe(bal!)![0] as bigint) : null;
  row.deficit = maybe(deficit!) ? usd(maybe(deficit!)![0] as bigint) : null;
  row.utilization = vubRaw !== undefined && debtRaw !== undefined
    ? (debtRaw === 0n ? 0 : Number((debtRaw * 10n ** 18n) / (vubRaw + debtRaw)) / 1e18)
    : null;
  row.supply_rate = Number((reserve.currentLiquidityRate * 10n ** 9n) / RAY) / 1e9;
  row.borrow_rate = Number((reserve.currentVariableBorrowRate * 10n ** 9n) / RAY) / 1e9;
  const rateVals = maybe(rate!);
  row.optimal_usage_ratio = rateVals ? Number((rateVals[0] as bigint[])[0]!) / 1e4 : null;
  row.paused = config.paused;
  row.frozen = config.frozen;
  row.supply_cap = config.supplyCap === 0 ? null : config.supplyCap * px;
  row.borrow_cap = config.borrowCap === 0 ? null : config.borrowCap * px;
  const labels = [`aave-v3 reserve ${ref.asset} at block ${block}`];
  if (ref.assetUsd === undefined) labels.push('assumption STABLE_ASSET_USD=1');
  if (config.supplyCap === 0 || config.borrowCap === 0) labels.push('cap null = no cap (stored 0)');
  return { row, reserve, config, supplyCapUnlimited: config.supplyCap === 0, borrowCapUnlimited: config.borrowCap === 0, labels };
}

// ---------------------------------------------------------------------------------------------------------------
// Flow logs
// ---------------------------------------------------------------------------------------------------------------

const P = (type: string, name: string, indexed = false): EventParam => ({ type, name, indexed });

export const AAVE_EVENTS = {
  Supply: [P('address', 'reserve', true), P('address', 'user'), P('address', 'onBehalfOf', true), P('uint256', 'amount'), P('uint16', 'referralCode', true)],
  Withdraw: [P('address', 'reserve', true), P('address', 'user', true), P('address', 'to', true), P('uint256', 'amount')],
  Borrow: [P('address', 'reserve', true), P('address', 'user'), P('address', 'onBehalfOf', true), P('uint256', 'amount'), P('uint8', 'interestRateMode'), P('uint256', 'borrowRate'), P('uint16', 'referralCode', true)],
  Repay: [P('address', 'reserve', true), P('address', 'user', true), P('address', 'repayer', true), P('uint256', 'amount'), P('bool', 'useATokens')],
  FlashLoan: [P('address', 'target', true), P('address', 'initiator'), P('address', 'asset', true), P('uint256', 'amount'), P('uint8', 'interestRateMode'), P('uint256', 'premium'), P('uint16', 'referralCode', true)],
  LiquidationCall: [P('address', 'collateralAsset', true), P('address', 'debtAsset', true), P('address', 'user', true), P('uint256', 'debtToCover'), P('uint256', 'liquidatedCollateralAmount'), P('address', 'liquidator'), P('bool', 'receiveAToken')],
} as const;

export type AaveFlowKind = 'supply' | 'withdraw' | 'borrow' | 'repay' | 'flash_loan' | 'liquidation_debt' | 'liquidation_collateral';

export interface AaveFlow {
  kind: AaveFlowKind; block: number; txHash: string; txIndex: number; logIndex: number;
  /** Raw token amount moving in (+) or out (−) of the reserve's available liquidity, as the event reports it. */
  amountRaw: bigint;
  account: string;
  /** Repay with aTokens burns supply instead of adding cash (useATokens). */
  useATokens?: boolean;
  /** LiquidationCall: collateral paid out as aTokens leaves the cash untouched. */
  receiveAToken?: boolean;
}

/** Supply / Withdraw / Borrow / Repay / FlashLoan / LiquidationCall logs touching `asset` in [from, to]. */
export async function pullAaveFlows(c: RpcClient, pool: string, asset: string, fromBlock: number, toBlock: number): Promise<AaveFlow[]> {
  const a = toTopic(asset);
  const [byReserve, liqDebt, liqColl, flash] = await Promise.all([
    getLogs(c, { address: pool, topics: [[EV.aaveSupply.hash, EV.aaveWithdraw.hash, EV.aaveBorrow.hash, EV.aaveRepay.hash], a], fromBlock, toBlock }),
    getLogs(c, { address: pool, topics: [EV.aaveLiquidationCall.hash, null, a], fromBlock, toBlock }),
    getLogs(c, { address: pool, topics: [EV.aaveLiquidationCall.hash, a], fromBlock, toBlock }),
    getLogs(c, { address: pool, topics: [EV.aaveFlashLoan.hash, null, a], fromBlock, toBlock }),
  ]);
  const base = (l: { blockNumber: string; transactionHash: string; transactionIndex: string; logIndex: string }) => ({
    block: Number(BigInt(l.blockNumber)), txHash: l.transactionHash, txIndex: Number(BigInt(l.transactionIndex)), logIndex: Number(BigInt(l.logIndex)),
  });
  const out: AaveFlow[] = [];
  for (const l of byReserve) {
    const t0 = l.topics[0]!.toLowerCase();
    if (t0 === EV.aaveSupply.hash) { const d = decodeLog('Supply', AAVE_EVENTS.Supply, l); out.push({ ...base(l), kind: 'supply', amountRaw: d.amount as bigint, account: d.onBehalfOf as string }); }
    else if (t0 === EV.aaveWithdraw.hash) { const d = decodeLog('Withdraw', AAVE_EVENTS.Withdraw, l); out.push({ ...base(l), kind: 'withdraw', amountRaw: -(d.amount as bigint), account: d.user as string }); }
    else if (t0 === EV.aaveBorrow.hash) { const d = decodeLog('Borrow', AAVE_EVENTS.Borrow, l); out.push({ ...base(l), kind: 'borrow', amountRaw: -(d.amount as bigint), account: d.onBehalfOf as string }); }
    else if (t0 === EV.aaveRepay.hash) { const d = decodeLog('Repay', AAVE_EVENTS.Repay, l); out.push({ ...base(l), kind: 'repay', amountRaw: d.amount as bigint, account: d.user as string, useATokens: d.useATokens as boolean }); }
  }
  for (const l of liqDebt) { const d = decodeLog('LiquidationCall', AAVE_EVENTS.LiquidationCall, l); out.push({ ...base(l), kind: 'liquidation_debt', amountRaw: d.debtToCover as bigint, account: d.user as string, receiveAToken: d.receiveAToken as boolean }); }
  for (const l of liqColl) { const d = decodeLog('LiquidationCall', AAVE_EVENTS.LiquidationCall, l); out.push({ ...base(l), kind: 'liquidation_collateral', amountRaw: -(d.liquidatedCollateralAmount as bigint), account: d.user as string, receiveAToken: d.receiveAToken as boolean }); }
  for (const l of flash) { const d = decodeLog('FlashLoan', AAVE_EVENTS.FlashLoan, l); out.push({ ...base(l), kind: 'flash_loan', amountRaw: d.amount as bigint, account: d.initiator as string }); }
  return out.sort((x, y) => x.block - y.block || x.logIndex - y.logIndex);
}

/**
 * load_venue_state (spec §7.2 :870) for one Aave reserve: eth_call at every block that holds a flow event, plus the
 * start and end blocks. Rows are unique per block and sorted. (Hourly fallback rows are the caller's choice.)
 */
export async function pullAaveVenueStateSeries(c: RpcClient, ref: AaveReserveRef, fromBlock: number, toBlock: number): Promise<{ rows: VenueStateRow[]; flows: AaveFlow[]; labels: string[] }> {
  const flows = await pullAaveFlows(c, ref.pool, ref.asset, fromBlock, toBlock);
  const blocks = [...new Set([fromBlock, ...flows.map((f) => f.block), toBlock])].sort((a, b) => a - b);
  const tsMap = await getBlockTimestamps(c, blocks);
  const rows: VenueStateRow[] = [];
  let labels: string[] = [];
  for (const b of blocks) {
    const snap = await pullAaveReserveState(c, ref, b, tsMap.get(b));
    const inBlock = flows.filter((f) => f.block === b);
    if (inBlock.length > 0) snap.row.tx_index_range = `${Math.min(...inBlock.map((f) => f.txIndex))}-${Math.max(...inBlock.map((f) => f.txIndex))}`;
    rows.push(snap.row);
    labels = snap.labels;
  }
  return { rows, flows, labels };
}
