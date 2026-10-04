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
import { decodeAbi, decodeLog, encodeCall, toTopic, type AbiValue, type EventParam } from '../abi.ts';
import { blockTag, getBlockTimestamps, getLogs, type RpcClient } from '../rpc.ts';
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

// ---------------------------------------------------------------------------------------------------------------
// Multi-block reserve reads (E3 series: thousands of blocks, two batched rounds for all of them)
// ---------------------------------------------------------------------------------------------------------------

/** getInterestRateDataBps(asset) → InterestRateData { uint16 optimalUsageRatio; uint32 base, slope1, slope2 } in bps (IDefaultInterestRateStrategyV2.sol:24-29). */
export interface InterestRateDataBps { optimalUsageRatioBps: number; baseVariableBorrowRateBps: number; variableRateSlope1Bps: number; variableRateSlope2Bps: number }

export function decodeInterestRateDataBps(v: readonly unknown[]): InterestRateDataBps {
  const t = v[0] as bigint[];
  return { optimalUsageRatioBps: Number(t[0]!), baseVariableBorrowRateBps: Number(t[1]!), variableRateSlope1Bps: Number(t[2]!), variableRateSlope2Bps: Number(t[3]!) };
}

/** The strategy's borrowUsageRatio as a float (debt / (vub + debt); 0 with no debt). Exact ratio to 1e-18. */
export function borrowUsageRatio(debtRaw: bigint, vubRaw: bigint): number {
  return debtRaw === 0n ? 0 : Number((debtRaw * 10n ** 18n) / (vubRaw + debtRaw)) / 1e18;
}

/** borrowUsageRatio < optimalUsageRatio, exactly: debt·1e4 < optimalBps·(vub + debt). */
export function belowOptimal(debtRaw: bigint, vubRaw: bigint, optimalBps: number): boolean {
  return debtRaw * 10_000n < BigInt(optimalBps) * (vubRaw + debtRaw);
}

/** Ray APR (1e27) → float APR, 1e-9 resolution (as pullAaveReserveState). */
export function rayToApr(r: bigint): number {
  return Number((r * 10n ** 9n) / RAY) / 1e9;
}

export interface AaveReserveSeriesRef extends AaveReserveRef {
  /** aToken and variable debt token of the reserve (constant per reserve; each block's getReserveData is checked against them). */
  aToken: string;
  variableDebtToken: string;
  /** AaveOracle (PoolAddressesProvider.getPriceOracle()); when set, getAssetPrice(asset) is read at each block. */
  oracle?: string;
  /** Reserve decimals, read on chain by the caller (ReserveConfiguration bits 48-55, cross-checked with decimals()). */
  decimals: number;
}

/** Raw reserve values at one block, beside the venue_state row built from them. bigints are raw token / ray units. */
export interface AaveReserveExtra {
  liquidity_index_ray: bigint; variable_borrow_index_ray: bigint; liquidity_rate_ray: bigint; variable_borrow_rate_ray: bigint;
  last_update_ts: number; normalized_income_ray: bigint | null; accrued_to_treasury_scaled: bigint;
  vub_raw: bigint | null; debt_raw: bigint | null; atoken_supply_raw: bigint | null; underlying_balance_raw: bigint | null; deficit_raw: bigint | null;
  unbacked_raw: bigint; strategy: string;
  ir_optimal_bps: number | null; ir_base_bps: number | null; ir_slope1_bps: number | null; ir_slope2_bps: number | null;
  ltv_bps: number; liquidation_threshold_bps: number; liquidation_bonus_bps: number; reserve_factor_bps: number;
  supply_cap_tokens: number; borrow_cap_tokens: number; flash_loan_enabled: boolean;
  /** AaveOracle getAssetPrice / BASE_CURRENCY_UNIT (USD, 8 decimals on Core); null without an oracle. */
  oracle_px_usd: number | null;
  below_optimal: boolean | null;
}

export interface AaveReserveSeriesPoint { block: number; ts: number; row: VenueStateRow; extra: AaveReserveExtra }

type PinnedTyped = { to: string; sig: string; args?: readonly AbiValue[]; returns: readonly string[]; block: number };

async function callPinned(c: RpcClient, calls: readonly PinnedTyped[]): Promise<({ ok: true; values: AbiValue[] } | { ok: false; error: Error })[]> {
  const CHUNK = 4_000;
  const out: ({ ok: true; values: AbiValue[] } | { ok: false; error: Error })[] = [];
  for (let i = 0; i < calls.length; i += CHUNK) {
    const part = calls.slice(i, i + CHUNK);
    const res = await c.batch(part.map((x) => ({ method: 'eth_call', params: [{ to: x.to, data: encodeCall(x.sig, x.args ?? []) }, blockTag(x.block)] })));
    res.forEach((r, k) => {
      if (!r.ok) { out.push({ ok: false, error: r.error }); return; }
      const hex = r.result;
      if (typeof hex !== 'string' || hex === '0x') { out.push({ ok: false, error: new Error(`empty return from ${part[k]!.sig}`) }); return; }
      try { out.push({ ok: true, values: decodeAbi(part[k]!.returns, hex) }); } catch (e) { out.push({ ok: false, error: e as Error }); }
    });
  }
  return out;
}

/**
 * Reserve state at many blocks in two batched rounds (round 1: Pool reads; round 2: token, strategy and oracle reads at
 * each block's own strategy address). Emits the venue_state row (USD at `assetUsd` ?? STABLE_ASSET_USD, labeled by the
 * caller) and the raw values. A reverted optional read is null; getReserveData must succeed.
 */
export async function pullAaveReserveStates(c: RpcClient, ref: AaveReserveSeriesRef, blocks: readonly number[], ts: ReadonlyMap<number, number>): Promise<AaveReserveSeriesPoint[]> {
  const bs = [...new Set(blocks)].sort((a, b) => a - b);
  const R1 = 4;
  const r1 = await callPinned(c, bs.flatMap((b) => [
    { to: ref.pool, sig: FN.getReserveData.sig, args: [ref.asset], returns: [RESERVE_DATA_LEGACY], block: b },
    { to: ref.pool, sig: FN.getVirtualUnderlyingBalance.sig, args: [ref.asset], returns: ['uint128'], block: b },
    { to: ref.pool, sig: FN.getReserveDeficit.sig, args: [ref.asset], returns: ['uint256'], block: b },
    { to: ref.pool, sig: 'getReserveNormalizedIncome(address)', args: [ref.asset], returns: ['uint256'], block: b },
  ]));
  const reserves = bs.map((b, i) => {
    const rd = r1[i * R1]!;
    if (!rd.ok) throw new Error(`pull: getReserveData(${ref.asset}) at ${b} failed: ${rd.error.message}`);
    const reserve = decodeReserveData(rd.values);
    if (!sameAddr(reserve.aTokenAddress, ref.aToken) || !sameAddr(reserve.variableDebtTokenAddress, ref.variableDebtToken)) {
      throw new Error(`pull: ${ref.asset} token addresses at ${b} differ from the reference (${reserve.aTokenAddress}, ${reserve.variableDebtTokenAddress})`);
    }
    return reserve;
  });
  const R2 = ref.oracle ? 5 : 4;
  const r2 = await callPinned(c, bs.flatMap((b, i) => {
    const calls: PinnedTyped[] = [
      { to: ref.aToken, sig: FN.totalSupply.sig, returns: ['uint256'], block: b },
      { to: ref.variableDebtToken, sig: FN.totalSupply.sig, returns: ['uint256'], block: b },
      { to: ref.asset, sig: FN.balanceOf.sig, args: [ref.aToken], returns: ['uint256'], block: b },
      { to: reserves[i]!.interestRateStrategyAddress, sig: FN.getInterestRateDataBps.sig, args: [ref.asset], returns: ['(uint16,uint32,uint32,uint32)'], block: b },
    ];
    if (ref.oracle) calls.push({ to: ref.oracle, sig: 'getAssetPrice(address)', args: [ref.asset], returns: ['uint256'], block: b });
    return calls;
  }));
  const px = ref.assetUsd ?? STABLE_ASSET_USD;
  const d = ref.decimals;
  const usd = (raw: bigint | null) => (raw === null ? null : units(raw, d) * px);
  const opt = <T>(r: { ok: true; values: AbiValue[] } | { ok: false; error: Error }, f: (v: AbiValue[]) => T): T | null => (r.ok ? f(r.values) : null);
  return bs.map((b, i) => {
    const t = ts.get(b);
    if (t === undefined) throw new Error(`pull: no timestamp for block ${b}`);
    const reserve = reserves[i]!;
    const config = decodeReserveConfig(reserve.configuration);
    if (config.decimals !== d) throw new Error(`pull: ${ref.asset} decimals ${config.decimals} at ${b} differ from ${d}`);
    const vub = opt(r1[i * R1 + 1]!, (v) => v[0] as bigint);
    const deficit = opt(r1[i * R1 + 2]!, (v) => v[0] as bigint);
    const income = opt(r1[i * R1 + 3]!, (v) => v[0] as bigint);
    const aSupply = opt(r2[i * R2]!, (v) => v[0] as bigint);
    const debt = opt(r2[i * R2 + 1]!, (v) => v[0] as bigint);
    const bal = opt(r2[i * R2 + 2]!, (v) => v[0] as bigint);
    const ir = opt(r2[i * R2 + 3]!, (v) => decodeInterestRateDataBps(v));
    const price = ref.oracle ? opt(r2[i * R2 + 4]!, (v) => v[0] as bigint) : null;
    const row = blankVenueStateRow(ref.venueId, b, t);
    row.supply = usd(aSupply);
    row.borrow = usd(debt);
    row.available_liq = usd(vub);
    row.underlying_balance = usd(bal);
    row.deficit = usd(deficit);
    row.utilization = vub !== null && debt !== null ? borrowUsageRatio(debt, vub) : null;
    row.supply_rate = rayToApr(reserve.currentLiquidityRate);
    row.borrow_rate = rayToApr(reserve.currentVariableBorrowRate);
    row.optimal_usage_ratio = ir ? ir.optimalUsageRatioBps / 1e4 : null;
    row.paused = config.paused;
    row.frozen = config.frozen;
    row.active = config.active;
    row.borrowing_enabled = config.borrowingEnabled;
    // Pool.mintToTreasury mints accruedToTreasury.rayMul(normalizedIncome) (AAVE/protocol/libraries/logic/PoolLogic.sol)
    row.accrued_to_treasury = income === null ? null : usd((reserve.accruedToTreasury * income + RAY / 2n) / RAY);
    row.supply_cap = config.supplyCap === 0 ? null : config.supplyCap * px;
    row.borrow_cap = config.borrowCap === 0 ? null : config.borrowCap * px;
    const extra: AaveReserveExtra = {
      liquidity_index_ray: reserve.liquidityIndex, variable_borrow_index_ray: reserve.variableBorrowIndex,
      liquidity_rate_ray: reserve.currentLiquidityRate, variable_borrow_rate_ray: reserve.currentVariableBorrowRate,
      last_update_ts: reserve.lastUpdateTimestamp, normalized_income_ray: income, accrued_to_treasury_scaled: reserve.accruedToTreasury,
      vub_raw: vub, debt_raw: debt, atoken_supply_raw: aSupply, underlying_balance_raw: bal, deficit_raw: deficit, unbacked_raw: reserve.unbacked,
      strategy: reserve.interestRateStrategyAddress.toLowerCase(),
      ir_optimal_bps: ir?.optimalUsageRatioBps ?? null, ir_base_bps: ir?.baseVariableBorrowRateBps ?? null,
      ir_slope1_bps: ir?.variableRateSlope1Bps ?? null, ir_slope2_bps: ir?.variableRateSlope2Bps ?? null,
      ltv_bps: config.ltvBps, liquidation_threshold_bps: config.liquidationThresholdBps, liquidation_bonus_bps: config.liquidationBonusBps,
      reserve_factor_bps: config.reserveFactorBps, supply_cap_tokens: config.supplyCap, borrow_cap_tokens: config.borrowCap,
      flash_loan_enabled: config.flashLoanEnabled,
      oracle_px_usd: price === null ? null : Number(price) / 1e8,
      below_optimal: vub !== null && debt !== null && ir ? belowOptimal(debt, vub, ir.optimalUsageRatioBps) : null,
    };
    return { block: b, ts: t, row, extra };
  });
}

const sameAddr = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();

// ---------------------------------------------------------------------------------------------------------------
// Fully decoded flow rows (spec §6.2 pool-lending logs; §6.3 fill bounds need the tx index)
// ---------------------------------------------------------------------------------------------------------------

export type AaveFlowRowKind = 'supply' | 'withdraw' | 'borrow' | 'repay' | 'liquidation' | 'flash_loan';

/** One Pool log touching the reserve; fields a kind does not carry are null. Raw amounts in the token's smallest unit. */
export interface AaveFlowRow {
  kind: AaveFlowRowKind; block: number; tx_hash: string; tx_index: number; log_index: number;
  reserve: string | null; user: string | null; on_behalf_of: string | null; to: string | null;
  amount_raw: bigint | null; interest_rate_mode: number | null; borrow_rate_ray: bigint | null; referral_code: number | null;
  use_atokens: boolean | null;
  collateral_asset: string | null; debt_asset: string | null; asset_role: 'debt' | 'collateral' | 'both' | null;
  debt_to_cover_raw: bigint | null; liquidated_collateral_raw: bigint | null; liquidator: string | null; receive_atoken: boolean | null;
  target: string | null; initiator: string | null; premium_raw: bigint | null;
}

export const AAVE_FLOW_COLUMNS: readonly (keyof AaveFlowRow)[] = [
  'kind', 'block', 'tx_hash', 'tx_index', 'log_index', 'reserve', 'user', 'on_behalf_of', 'to', 'amount_raw', 'interest_rate_mode',
  'borrow_rate_ray', 'referral_code', 'use_atokens', 'collateral_asset', 'debt_asset', 'asset_role', 'debt_to_cover_raw',
  'liquidated_collateral_raw', 'liquidator', 'receive_atoken', 'target', 'initiator', 'premium_raw',
];

function blankFlow(kind: AaveFlowRowKind, l: { blockNumber: string; transactionHash: string; transactionIndex: string; logIndex: string }): AaveFlowRow {
  return {
    kind, block: Number(BigInt(l.blockNumber)), tx_hash: l.transactionHash.toLowerCase(), tx_index: Number(BigInt(l.transactionIndex)),
    log_index: Number(BigInt(l.logIndex)), reserve: null, user: null, on_behalf_of: null, to: null, amount_raw: null, interest_rate_mode: null,
    borrow_rate_ray: null, referral_code: null, use_atokens: null, collateral_asset: null, debt_asset: null, asset_role: null,
    debt_to_cover_raw: null, liquidated_collateral_raw: null, liquidator: null, receive_atoken: null, target: null, initiator: null, premium_raw: null,
  };
}

const lower = (v: unknown) => String(v).toLowerCase();

/** Supply / Withdraw / Borrow / Repay / LiquidationCall (either side) / FlashLoan logs for `asset` in [from, to], sorted by (block, log_index). */
export async function pullAaveFlowRows(c: RpcClient, pool: string, asset: string, fromBlock: number, toBlock: number): Promise<AaveFlowRow[]> {
  const a = toTopic(asset);
  const [byReserve, liqDebt, liqColl, flash] = await Promise.all([
    getLogs(c, { address: pool, topics: [[EV.aaveSupply.hash, EV.aaveWithdraw.hash, EV.aaveBorrow.hash, EV.aaveRepay.hash], a], fromBlock, toBlock }),
    getLogs(c, { address: pool, topics: [EV.aaveLiquidationCall.hash, null, a], fromBlock, toBlock }),
    getLogs(c, { address: pool, topics: [EV.aaveLiquidationCall.hash, a], fromBlock, toBlock }),
    getLogs(c, { address: pool, topics: [EV.aaveFlashLoan.hash, null, a], fromBlock, toBlock }),
  ]);
  const out = new Map<string, AaveFlowRow>();
  const key = (l: { transactionHash: string; logIndex: string }) => `${l.transactionHash.toLowerCase()}:${Number(BigInt(l.logIndex))}`;
  for (const l of byReserve) {
    const t0 = l.topics[0]!.toLowerCase();
    if (t0 === EV.aaveSupply.hash) {
      const d = decodeLog('Supply', AAVE_EVENTS.Supply, l);
      out.set(key(l), { ...blankFlow('supply', l), reserve: lower(d.reserve), user: lower(d.user), on_behalf_of: lower(d.onBehalfOf), amount_raw: d.amount as bigint, referral_code: Number(d.referralCode as bigint) });
    } else if (t0 === EV.aaveWithdraw.hash) {
      const d = decodeLog('Withdraw', AAVE_EVENTS.Withdraw, l);
      out.set(key(l), { ...blankFlow('withdraw', l), reserve: lower(d.reserve), user: lower(d.user), to: lower(d.to), amount_raw: d.amount as bigint });
    } else if (t0 === EV.aaveBorrow.hash) {
      const d = decodeLog('Borrow', AAVE_EVENTS.Borrow, l);
      out.set(key(l), {
        ...blankFlow('borrow', l), reserve: lower(d.reserve), user: lower(d.user), on_behalf_of: lower(d.onBehalfOf), amount_raw: d.amount as bigint,
        interest_rate_mode: Number(d.interestRateMode as bigint), borrow_rate_ray: d.borrowRate as bigint, referral_code: Number(d.referralCode as bigint),
      });
    } else if (t0 === EV.aaveRepay.hash) {
      const d = decodeLog('Repay', AAVE_EVENTS.Repay, l);
      out.set(key(l), { ...blankFlow('repay', l), reserve: lower(d.reserve), user: lower(d.user), on_behalf_of: lower(d.repayer), amount_raw: d.amount as bigint, use_atokens: d.useATokens as boolean });
    }
  }
  const assetL = asset.toLowerCase();
  for (const l of [...liqDebt, ...liqColl]) {
    const k = key(l);
    if (out.has(k)) continue;
    const d = decodeLog('LiquidationCall', AAVE_EVENTS.LiquidationCall, l);
    const coll = lower(d.collateralAsset);
    const debt = lower(d.debtAsset);
    out.set(k, {
      ...blankFlow('liquidation', l), user: lower(d.user), collateral_asset: coll, debt_asset: debt,
      asset_role: coll === assetL && debt === assetL ? 'both' : debt === assetL ? 'debt' : 'collateral',
      debt_to_cover_raw: d.debtToCover as bigint, liquidated_collateral_raw: d.liquidatedCollateralAmount as bigint,
      liquidator: lower(d.liquidator), receive_atoken: d.receiveAToken as boolean,
    });
  }
  for (const l of flash) {
    const d = decodeLog('FlashLoan', AAVE_EVENTS.FlashLoan, l);
    out.set(key(l), {
      ...blankFlow('flash_loan', l), reserve: lower(d.asset), target: lower(d.target), initiator: lower(d.initiator), amount_raw: d.amount as bigint,
      interest_rate_mode: Number(d.interestRateMode as bigint), premium_raw: d.premium as bigint, referral_code: Number(d.referralCode as bigint),
    });
  }
  return [...out.values()].sort((x, y) => x.block - y.block || x.log_index - y.log_index);
}

// ---------------------------------------------------------------------------------------------------------------
// ReserveDataUpdated (every state change of a reserve emits it: IPool.sol:147-154, from ReserveLogic.updateInterestRatesAndVirtualBalance)
// ---------------------------------------------------------------------------------------------------------------

export const RESERVE_DATA_UPDATED = {
  sig: 'ReserveDataUpdated(address,uint256,uint256,uint256,uint256,uint256)',
  hash: '0x804c9b842b2748a22bb64b345453a3de7ca54a6ca45ce00d415894979e22897a',
  params: [P('address', 'reserve', true), P('uint256', 'liquidityRate'), P('uint256', 'stableBorrowRate'), P('uint256', 'variableBorrowRate'), P('uint256', 'liquidityIndex'), P('uint256', 'variableBorrowIndex')],
} as const;

/** Per block: how many ReserveDataUpdated logs `asset` emitted, their tx-index span, and the last log's rates and indexes (the post-block values). */
export interface ReserveUpdateBlock {
  block: number; count: number; txIndexMin: number; txIndexMax: number;
  lastLiquidityRate: bigint; lastVariableBorrowRate: bigint; lastLiquidityIndex: bigint; lastVariableBorrowIndex: bigint;
}

export async function pullReserveUpdateBlocks(c: RpcClient, pool: string, asset: string, fromBlock: number, toBlock: number): Promise<Map<number, ReserveUpdateBlock>> {
  const logs = await getLogs(c, { address: pool, topics: [RESERVE_DATA_UPDATED.hash, toTopic(asset)], fromBlock, toBlock });
  const sorted = [...logs].sort((x, y) => Number(BigInt(x.blockNumber) - BigInt(y.blockNumber)) || Number(BigInt(x.logIndex) - BigInt(y.logIndex)));
  const out = new Map<number, ReserveUpdateBlock>();
  for (const l of sorted) {
    const d = decodeLog('ReserveDataUpdated', RESERVE_DATA_UPDATED.params, l);
    const b = Number(BigInt(l.blockNumber));
    const ti = Number(BigInt(l.transactionIndex));
    const prev = out.get(b);
    out.set(b, {
      block: b, count: (prev?.count ?? 0) + 1, txIndexMin: Math.min(prev?.txIndexMin ?? ti, ti), txIndexMax: Math.max(prev?.txIndexMax ?? ti, ti),
      lastLiquidityRate: d.liquidityRate as bigint, lastVariableBorrowRate: d.variableBorrowRate as bigint,
      lastLiquidityIndex: d.liquidityIndex as bigint, lastVariableBorrowIndex: d.variableBorrowIndex as bigint,
    });
  }
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// User configuration bitmap (AAVE/protocol/libraries/configuration/UserConfiguration.sol: bit 2·id = borrowing reserve
// id, bit 2·id + 1 = using reserve id as collateral)
// ---------------------------------------------------------------------------------------------------------------

export function userConfigFlags(data: bigint, reserveId: number): { borrowing: boolean; collateral: boolean } {
  return { borrowing: ((data >> BigInt(2 * reserveId)) & 1n) === 1n, collateral: ((data >> BigInt(2 * reserveId + 1)) & 1n) === 1n };
}

/** Reserve ids set in a uint128 e-mode bitmap (AAVE/protocol/libraries/configuration/EModeConfiguration.sol: bit id). */
export function bitmapIds(bitmap: bigint): number[] {
  const ids: number[] = [];
  for (let i = 0; i < 128; i++) if (((bitmap >> BigInt(i)) & 1n) === 1n) ids.push(i);
  return ids;
}
