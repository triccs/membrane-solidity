// Aave v3 Core for E1 (spec §5 E1 row; §8.1 (c): "they hold no Aave USDe / sUSDe params … Re-pull blocks
// 23,549,570–23,552,570"; §8.2 gate 1 tier = raw). Three pulls, all block-pinned:
//   aave_params        every reserve's configuration at the window start (and whether it changed by the window end):
//                      LTV, LT, liquidation bonus, decimals, caps, flags, e-mode memberships, AaveOracle source and price.
//   aave_emodes        every e-mode category (ids 1…255) with its LTV / LT / bonus, label and asset bitmaps.
//   aave_liquidations  every LiquidationCall on the Core pool in the census window (⊇ EV-1), decoded, with block time,
//                      tx index, the account state at block N−1 (what the owner's enriched CSV holds: getUserAccountData,
//                      aToken and variable-debt balances) and AaveOracle prices at N−1 and N.
// AAVE = aave-dao/aave-v3-origin src/contracts: ReserveConfiguration.sol bit layout (:13-53 in the version cited by
// pull/aave.ts; bits 61 borrowable-in-isolation, 62 siloed, 212-251 debt ceiling), IPool.getUserAccountData (base currency
// units = AaveOracle.BASE_CURRENCY_UNIT, health factor WAD), LiquidationCall (IPool.sol:128-136).

import { decodeLog, type EventParam } from '../../abi.ts';
import type { ChainRow } from '../../chainStore.ts';
import { getLogs, hexToNumber, type RpcClient } from '../../rpc.ts';
import { verifyContracts, type ContractCheck } from '../common.ts';
import { EV, FN } from '../selectors.ts';
import { decodeReserveConfig, decodeReserveData, RESERVE_DATA_LEGACY, type ReserveConfig, type ReserveDataLegacy } from '../aave.ts';
import { addrOrNull, bigOf, bigOrNull, callAt, readTokens, strOrNull, unitsOf, type PinnedCall, type TokenMeta } from './calls.ts';
import { AAVE_CORE, AAVE_EMODE_MAX_ID, isUsdYielding, usdClassOf } from './config.ts';
import { E1_FN } from './selectors.ts';

const bits = (x: bigint, start: number, width: number): bigint => (x >> BigInt(start)) & ((1n << BigInt(width)) - 1n);

/** Configuration bits pull/aave.ts decodeReserveConfig does not decode (ReserveConfiguration.sol masks). */
export function extraConfigBits(data: bigint): { borrowableInIsolation: boolean; siloedBorrowing: boolean; debtCeiling: bigint } {
  return { borrowableInIsolation: bits(data, 61, 1) === 1n, siloedBorrowing: bits(data, 62, 1) === 1n, debtCeiling: bits(data, 212, 40) };
}

export interface AaveContext {
  pool: string; provider: string; oracle: string; dataProvider: string; marketId: string; baseCurrencyUnit: bigint;
  reserves: string[]; checks: ContractCheck[];
}

/** Pool, provider and oracle verified at `block` (code + identity reads), and the reserve list. */
export async function aaveContext(c: RpcClient, block: number): Promise<AaveContext> {
  const r = await callAt(c, [
    { to: AAVE_CORE.pool, sig: E1_FN.addressesProvider.sig, returns: ['address'], block },
    { to: AAVE_CORE.addressesProvider, sig: E1_FN.getPriceOracle.sig, returns: ['address'], block },
    { to: AAVE_CORE.addressesProvider, sig: E1_FN.getPoolDataProvider.sig, returns: ['address'], block },
    { to: AAVE_CORE.addressesProvider, sig: E1_FN.getMarketId.sig, returns: ['string'], block },
    { to: AAVE_CORE.pool, sig: E1_FN.getReservesList.sig, returns: ['address[]'], block },
  ]);
  const provider = addrOrNull(r[0]);
  if (provider !== AAVE_CORE.addressesProvider) throw new Error(`pull e1: Core pool ADDRESSES_PROVIDER() is ${provider} at ${block}`);
  const oracle = addrOrNull(r[1]);
  const dataProvider = addrOrNull(r[2]);
  const marketId = strOrNull(r[3]);
  if (!oracle || !dataProvider || !marketId) throw new Error('pull e1: Aave provider reads failed');
  if (!r[4]!.ok) throw new Error(`pull e1: getReservesList failed: ${r[4]!.error}`);
  const reserves = (r[4]!.values[0] as string[]).map((a) => a.toLowerCase());
  const checks = await verifyContracts(c, [
    { address: AAVE_CORE.pool, identity: { sig: E1_FN.addressesProvider.sig, returns: ['address'] }, expect: (v) => (String(v[0]).toLowerCase() === AAVE_CORE.addressesProvider ? true : `provider ${v[0]}`) },
    { address: AAVE_CORE.addressesProvider, identity: { sig: E1_FN.getMarketId.sig, returns: ['string'] }, expect: (v) => (/aave ethereum market/i.test(String(v[0])) ? true : `market id ${v[0]}`) },
    { address: oracle, identity: { sig: E1_FN.baseCurrencyUnit.sig, returns: ['uint256'] }, expect: (v) => ((v[0] as bigint) > 0n ? true : 'BASE_CURRENCY_UNIT 0') },
    { address: dataProvider, identity: { sig: E1_FN.addressesProvider.sig, returns: ['address'] }, expect: (v) => (String(v[0]).toLowerCase() === AAVE_CORE.addressesProvider ? true : `provider ${v[0]}`) },
  ], block);
  const bad = checks.find((k) => !k.ok);
  if (bad) throw new Error(`pull e1: contract check failed for ${bad.address} at ${block}: ${bad.reason}`);
  const baseCurrencyUnit = checks[2]!.identity![0] as bigint;
  return { pool: AAVE_CORE.pool, provider, oracle, dataProvider, marketId, baseCurrencyUnit, reserves, checks };
}

export interface ReserveSnapshot {
  asset: string; block: number; reserve: ReserveDataLegacy; config: ReserveConfig;
  extra: ReturnType<typeof extraConfigBits>; source: string | null; priceRaw: bigint | null;
  aTokenSupplyRaw: bigint | null; vDebtSupplyRaw: bigint | null;
}

/** getReserveData, AaveOracle source and price, aToken / variable debt supply of every reserve at `block`. */
export async function reserveSnapshots(c: RpcClient, ctx: AaveContext, block: number): Promise<Map<string, ReserveSnapshot>> {
  const r1 = await callAt(c, ctx.reserves.flatMap((a): PinnedCall[] => [
    { to: ctx.pool, sig: FN.getReserveData.sig, args: [a], returns: [RESERVE_DATA_LEGACY], block },
    { to: ctx.oracle, sig: E1_FN.getSourceOfAsset.sig, args: [a], returns: ['address'], block },
    { to: ctx.oracle, sig: E1_FN.getAssetPrice.sig, args: [a], returns: ['uint256'], block },
  ]));
  const rds = ctx.reserves.map((a, i) => {
    const x = r1[3 * i]!;
    if (!x.ok) throw new Error(`pull e1: getReserveData(${a}) at ${block}: ${x.error}`);
    return decodeReserveData(x.values);
  });
  const r2 = await callAt(c, rds.flatMap((rd): PinnedCall[] => [
    { to: rd.aTokenAddress, sig: FN.totalSupply.sig, returns: ['uint256'], block },
    { to: rd.variableDebtTokenAddress, sig: FN.totalSupply.sig, returns: ['uint256'], block },
  ]));
  const out = new Map<string, ReserveSnapshot>();
  ctx.reserves.forEach((a, i) => {
    const rd = rds[i]!;
    const p = r1[3 * i + 2]!;
    out.set(a, {
      asset: a, block, reserve: rd, config: decodeReserveConfig(rd.configuration), extra: extraConfigBits(rd.configuration),
      source: addrOrNull(r1[3 * i + 1]), priceRaw: p.ok ? (p.values[0] as bigint) : null,
      aTokenSupplyRaw: bigOrNull(r2[2 * i]), vDebtSupplyRaw: bigOrNull(r2[2 * i + 1]),
    });
  });
  return out;
}

export interface EModeCategory { id: number; label: string; ltvBps: number; ltBps: number; bonusBps: number; collateralBitmap: bigint; borrowableBitmap: bigint }

/** Every non-empty e-mode category (ids 1…AAVE_EMODE_MAX_ID) at `block`. */
export async function eModes(c: RpcClient, pool: string, block: number): Promise<EModeCategory[]> {
  const ids = Array.from({ length: AAVE_EMODE_MAX_ID }, (_, i) => i + 1);
  const r = await callAt(c, ids.flatMap((id): PinnedCall[] => [
    { to: pool, sig: E1_FN.eModeCollateralConfig.sig, args: [BigInt(id)], returns: ['(uint16,uint16,uint16)'], block },
    { to: pool, sig: E1_FN.eModeLabel.sig, args: [BigInt(id)], returns: ['string'], block },
    { to: pool, sig: E1_FN.eModeCollateralBitmap.sig, args: [BigInt(id)], returns: ['uint128'], block },
    { to: pool, sig: E1_FN.eModeBorrowableBitmap.sig, args: [BigInt(id)], returns: ['uint128'], block },
  ]));
  const out: EModeCategory[] = [];
  ids.forEach((id, i) => {
    const cfg = r[4 * i]!;
    if (!cfg.ok) throw new Error(`pull e1: getEModeCategoryCollateralConfig(${id}) at ${block}: ${cfg.error}`);
    const t = cfg.values[0] as bigint[];
    const label = strOrNull(r[4 * i + 1]) ?? '';
    const coll = bigOf(r[4 * i + 2], `collateral bitmap ${id}`);
    const borr = bigOf(r[4 * i + 3], `borrowable bitmap ${id}`);
    if (label === '' && t[0] === 0n && t[1] === 0n && t[2] === 0n && coll === 0n && borr === 0n) return;
    out.push({ id, label, ltvBps: Number(t[0]), ltBps: Number(t[1]), bonusBps: Number(t[2]), collateralBitmap: coll, borrowableBitmap: borr });
  });
  return out;
}

const bitSet = (bitmap: bigint, id: number) => ((bitmap >> BigInt(id)) & 1n) === 1n;

export function sameEMode(a: EModeCategory | null, b: EModeCategory | null): boolean {
  if (a === null || b === null) return a === b;
  return a.id === b.id && a.label === b.label && a.ltvBps === b.ltvBps && a.ltBps === b.ltBps && a.bonusBps === b.bonusBps
    && a.collateralBitmap === b.collateralBitmap && a.borrowableBitmap === b.borrowableBitmap;
}

export const AAVE_PARAMS_COLUMNS = [
  'asset', 'symbol', 'reserve_id', 'block', 'decimals', 'decimals_config', 'usd_class', 'usd_yielding', 'task_selected',
  'ltv_bps', 'lt_bps', 'liquidation_bonus_bps', 'reserve_factor_bps', 'liquidation_protocol_fee_bps', 'supply_cap_tokens', 'borrow_cap_tokens',
  'debt_ceiling_raw', 'active', 'frozen', 'paused', 'borrowing_enabled', 'borrowable_in_isolation', 'siloed_borrowing', 'flash_loan_enabled',
  'emode_collateral_ids', 'emode_borrowable_ids', 'a_token', 'variable_debt_token', 'ir_strategy', 'oracle_source', 'oracle_source_description',
  'oracle_source_type', 'oracle_price_raw', 'oracle_price_usd', 'a_token_supply_units', 'variable_debt_supply_units',
  'configuration_raw', 'end_block', 'changed_in_window', 'changed_fields',
] as const;

/** Task list (aave_params): USDe, sUSDe, every PT-USDe / PT-sUSDe listed, USDC, USDT. Every reserve is written; these carry task_selected. */
export function taskSelected(symbol: string): boolean {
  return ['USDe', 'sUSDe', 'USDC', 'USDT'].includes(symbol) || /^PT-s?USDe-/i.test(symbol);
}

export function aaveParamRows(o: {
  ctx: AaveContext; tokens: ReadonlyMap<string, TokenMeta>; start: ReadonlyMap<string, ReserveSnapshot>; end: ReadonlyMap<string, ReserveSnapshot>;
  emodesStart: readonly EModeCategory[]; emodesEnd: readonly EModeCategory[]; sourceInfo: ReadonlyMap<string, { description: string | null; type: string }>;
}): ChainRow[] {
  const base = Number(o.ctx.baseCurrencyUnit);
  return o.ctx.reserves.map((a) => {
    const s = o.start.get(a)!;
    const e = o.end.get(a)!;
    const t = o.tokens.get(a)!;
    const memb = (ems: readonly EModeCategory[], id: number) => ({
      coll: ems.filter((m) => bitSet(m.collateralBitmap, id)).map((m) => m.id),
      borr: ems.filter((m) => bitSet(m.borrowableBitmap, id)).map((m) => m.id),
    });
    const ms = memb(o.emodesStart, s.reserve.id);
    const me = memb(o.emodesEnd, e.reserve.id);
    const changed: string[] = [];
    if (s.reserve.configuration !== e.reserve.configuration) changed.push('configuration');
    if (s.source !== e.source) changed.push('oracle_source');
    if (JSON.stringify(ms) !== JSON.stringify(me)) changed.push('emode_membership');
    if (s.reserve.interestRateStrategyAddress.toLowerCase() !== e.reserve.interestRateStrategyAddress.toLowerCase()) changed.push('ir_strategy');
    if (s.config.decimals !== t.decimals) throw new Error(`pull e1: ${t.symbol} decimals ${t.decimals} vs configuration ${s.config.decimals}`);
    const cls = usdClassOf(t.symbol);
    const src = s.source ? o.sourceInfo.get(s.source) : undefined;
    return {
      asset: a, symbol: t.symbol, reserve_id: s.reserve.id, block: s.block, decimals: t.decimals, decimals_config: s.config.decimals,
      usd_class: cls, usd_yielding: isUsdYielding(cls), task_selected: taskSelected(t.symbol),
      ltv_bps: s.config.ltvBps, lt_bps: s.config.liquidationThresholdBps, liquidation_bonus_bps: s.config.liquidationBonusBps,
      reserve_factor_bps: s.config.reserveFactorBps, liquidation_protocol_fee_bps: s.config.liquidationProtocolFeeBps,
      supply_cap_tokens: s.config.supplyCap, borrow_cap_tokens: s.config.borrowCap, debt_ceiling_raw: s.extra.debtCeiling,
      active: s.config.active, frozen: s.config.frozen, paused: s.config.paused, borrowing_enabled: s.config.borrowingEnabled,
      borrowable_in_isolation: s.extra.borrowableInIsolation, siloed_borrowing: s.extra.siloedBorrowing, flash_loan_enabled: s.config.flashLoanEnabled,
      emode_collateral_ids: ms.coll, emode_borrowable_ids: ms.borr,
      a_token: s.reserve.aTokenAddress.toLowerCase(), variable_debt_token: s.reserve.variableDebtTokenAddress.toLowerCase(),
      ir_strategy: s.reserve.interestRateStrategyAddress.toLowerCase(), oracle_source: s.source,
      oracle_source_description: src?.description ?? null, oracle_source_type: src?.type ?? null,
      oracle_price_raw: s.priceRaw, oracle_price_usd: s.priceRaw === null ? null : Number(s.priceRaw) / base,
      a_token_supply_units: s.aTokenSupplyRaw === null ? null : unitsOf(s.aTokenSupplyRaw, t.decimals),
      variable_debt_supply_units: s.vDebtSupplyRaw === null ? null : unitsOf(s.vDebtSupplyRaw, t.decimals),
      configuration_raw: s.reserve.configuration, end_block: e.block, changed_in_window: changed.length > 0, changed_fields: changed,
    };
  });
}

export const AAVE_EMODE_COLUMNS = [
  'id', 'block', 'label', 'ltv_bps', 'lt_bps', 'liquidation_bonus_bps', 'collateral_bitmap', 'borrowable_bitmap', 'collateral_symbols',
  'borrowable_symbols', 'usde_family_collateral', 'end_block', 'changed_in_window',
] as const;

export function aaveEmodeRows(o: { block: number; endBlock: number; start: readonly EModeCategory[]; end: readonly EModeCategory[]; symbolById: ReadonlyMap<number, string> }): ChainRow[] {
  const ids = [...new Set([...o.start.map((m) => m.id), ...o.end.map((m) => m.id)])].sort((a, b) => a - b);
  return ids.map((id) => {
    const s = o.start.find((m) => m.id === id) ?? null;
    const e = o.end.find((m) => m.id === id) ?? null;
    const m = s ?? e!;
    const syms = (bm: bigint) => [...o.symbolById.entries()].filter(([rid]) => bitSet(bm, rid)).sort((a, b) => a[0] - b[0]).map(([, sym]) => sym);
    const coll = syms(m.collateralBitmap);
    return {
      id, block: o.block, label: m.label, ltv_bps: s?.ltvBps ?? null, lt_bps: s?.ltBps ?? null, liquidation_bonus_bps: s?.bonusBps ?? null,
      collateral_bitmap: '0x' + m.collateralBitmap.toString(16), borrowable_bitmap: '0x' + m.borrowableBitmap.toString(16),
      collateral_symbols: coll, borrowable_symbols: syms(m.borrowableBitmap),
      usde_family_collateral: coll.some((x) => ['usde_family', 'pt_usd'].includes(usdClassOf(x)) && /usde/i.test(x)),
      end_block: o.endBlock, changed_in_window: !sameEMode(s, e),
    };
  });
}

// ---------------------------------------------------------------------------------------------------------------
// LiquidationCall
// ---------------------------------------------------------------------------------------------------------------

const EP = (type: string, name: string, indexed = false): EventParam => ({ type, name, indexed });
/** IPool.sol:128-136. */
export const LIQUIDATION_CALL_PARAMS: readonly EventParam[] = [
  EP('address', 'collateralAsset', true), EP('address', 'debtAsset', true), EP('address', 'user', true), EP('uint256', 'debtToCover'),
  EP('uint256', 'liquidatedCollateralAmount'), EP('address', 'liquidator'), EP('bool', 'receiveAToken'),
];

export interface AaveLiquidation {
  block: number; txIndex: number; logIndex: number; txHash: string; user: string; liquidator: string;
  collateral: string; debt: string; debtToCover: bigint; liquidatedCollateral: bigint; receiveAToken: boolean;
}

export async function pullLiquidationLogs(c: RpcClient, pool: string, fromBlock: number, toBlock: number): Promise<AaveLiquidation[]> {
  const logs = await getLogs(c, { address: pool, topics: [EV.aaveLiquidationCall.hash], fromBlock, toBlock });
  return logs.filter((l) => !l.removed).map((l) => {
    const d = decodeLog('LiquidationCall', LIQUIDATION_CALL_PARAMS, l);
    return {
      block: hexToNumber(l.blockNumber), txIndex: hexToNumber(l.transactionIndex), logIndex: hexToNumber(l.logIndex), txHash: l.transactionHash.toLowerCase(),
      user: String(d.user).toLowerCase(), liquidator: String(d.liquidator).toLowerCase(), collateral: String(d.collateralAsset).toLowerCase(),
      debt: String(d.debtAsset).toLowerCase(), debtToCover: d.debtToCover as bigint, liquidatedCollateral: d.liquidatedCollateralAmount as bigint,
      receiveAToken: Boolean(d.receiveAToken),
    };
  }).sort((a, b) => a.block - b.block || a.logIndex - b.logIndex);
}

export interface LiquidationPreState {
  account: { totalCollateralBase: bigint; totalDebtBase: bigint; availableBorrowsBase: bigint; ltBps: bigint; ltvBps: bigint; healthFactor: bigint } | null;
  collateralATokenRaw: bigint | null; debtVTokenRaw: bigint | null; eMode: number | null;
  collPricePre: bigint | null; debtPricePre: bigint | null; collPricePost: bigint | null; debtPricePost: bigint | null;
}

/** Block N−1 account state and AaveOracle prices at N−1 and N for each liquidation (one batched round). */
export async function liquidationPreStates(c: RpcClient, ctx: AaveContext, reserves: ReadonlyMap<string, ReserveSnapshot>, liqs: readonly AaveLiquidation[],
  onProgress?: (done: number, total: number) => void): Promise<LiquidationPreState[]> {
  const PER = 8;
  const calls: PinnedCall[] = liqs.flatMap((l): PinnedCall[] => {
    const pre = l.block - 1;
    const cr = reserves.get(l.collateral);
    const dr = reserves.get(l.debt);
    if (!cr || !dr) throw new Error(`pull e1: liquidation ${l.txHash} uses a reserve not listed at the window start`);
    return [
      { to: ctx.pool, sig: E1_FN.getUserAccountData.sig, args: [l.user], returns: ['uint256', 'uint256', 'uint256', 'uint256', 'uint256', 'uint256'], block: pre },
      { to: cr.reserve.aTokenAddress, sig: FN.balanceOf.sig, args: [l.user], returns: ['uint256'], block: pre },
      { to: dr.reserve.variableDebtTokenAddress, sig: FN.balanceOf.sig, args: [l.user], returns: ['uint256'], block: pre },
      { to: ctx.pool, sig: E1_FN.getUserEMode.sig, args: [l.user], returns: ['uint256'], block: pre },
      { to: ctx.oracle, sig: E1_FN.getAssetPrice.sig, args: [l.collateral], returns: ['uint256'], block: pre },
      { to: ctx.oracle, sig: E1_FN.getAssetPrice.sig, args: [l.debt], returns: ['uint256'], block: pre },
      { to: ctx.oracle, sig: E1_FN.getAssetPrice.sig, args: [l.collateral], returns: ['uint256'], block: l.block },
      { to: ctx.oracle, sig: E1_FN.getAssetPrice.sig, args: [l.debt], returns: ['uint256'], block: l.block },
    ];
  });
  const r = await callAt(c, calls, onProgress);
  const b = (k: number) => { const x = r[k]!; return x.ok ? (x.values[0] as bigint) : null; };
  return liqs.map((_, i) => {
    const a = r[PER * i]!;
    const v = a.ok ? (a.values as bigint[]) : null;
    return {
      account: v ? { totalCollateralBase: v[0]!, totalDebtBase: v[1]!, availableBorrowsBase: v[2]!, ltBps: v[3]!, ltvBps: v[4]!, healthFactor: v[5]! } : null,
      collateralATokenRaw: b(PER * i + 1), debtVTokenRaw: b(PER * i + 2), eMode: b(PER * i + 3) === null ? null : Number(b(PER * i + 3)),
      collPricePre: b(PER * i + 4), debtPricePre: b(PER * i + 5), collPricePost: b(PER * i + 6), debtPricePost: b(PER * i + 7),
    };
  });
}

export const AAVE_LIQUIDATION_COLUMNS = [
  'block', 'ts', 'tx_index', 'log_index', 'tx_hash', 'in_ev1_window', 'intra_block_seq', 'user_hash', 'liquidator_hash',
  'collateral_asset', 'collateral_symbol', 'collateral_decimals', 'debt_asset', 'debt_symbol', 'debt_decimals',
  'debt_to_cover_raw', 'debt_to_cover', 'liquidated_collateral_raw', 'liquidated_collateral', 'receive_atoken',
  'collateral_usd_class', 'usd_yielding_collateral',
  'coll_price_pre_raw', 'debt_price_pre_raw', 'coll_price_post_raw', 'debt_price_post_raw', 'repaid_usd_oracle_pre', 'seized_usd_oracle_pre',
  'pre_total_collateral_base', 'pre_total_debt_base', 'pre_available_borrows_base', 'pre_lt_bps', 'pre_ltv_bps', 'pre_health_factor_wad', 'pre_health_factor',
  'pre_collateral_atoken_raw', 'pre_collateral_normalized', 'pre_debt_vtoken_raw', 'pre_debt_normalized', 'prior_same_block_seized_raw', 'pre_emode',
] as const;

export function liquidationRows(o: {
  liqs: readonly AaveLiquidation[]; pre: readonly LiquidationPreState[]; ts: ReadonlyMap<number, number>; tokens: ReadonlyMap<string, TokenMeta>;
  ev1: { fromBlock: number; toBlock: number }; hash: (a: string) => string; baseCurrencyUnit: bigint;
}): ChainRow[] {
  const seq = new Map<string, number>();
  const priorSeized = new Map<string, bigint>();
  const base = Number(o.baseCurrencyUnit);
  return o.liqs.map((l, i) => {
    const p = o.pre[i]!;
    const ct = o.tokens.get(l.collateral)!;
    const dt = o.tokens.get(l.debt)!;
    const ts = o.ts.get(l.block);
    if (ts === undefined) throw new Error(`pull e1: no timestamp for block ${l.block}`);
    const k = `${l.block}:${l.user}`;
    const n = seq.get(k) ?? 0;
    seq.set(k, n + 1);
    const ks = `${k}:${l.collateral}`;
    const prior = priorSeized.get(ks) ?? 0n;
    priorSeized.set(ks, prior + l.liquidatedCollateral);
    const cls = usdClassOf(ct.symbol);
    const usd = (raw: bigint, px: bigint | null, d: number) => (px === null ? null : (unitsOf(raw, d) * Number(px)) / base);
    const acct = p.account;
    return {
      block: l.block, ts, tx_index: l.txIndex, log_index: l.logIndex, tx_hash: l.txHash,
      in_ev1_window: l.block >= o.ev1.fromBlock && l.block <= o.ev1.toBlock, intra_block_seq: n,
      user_hash: o.hash(l.user), liquidator_hash: o.hash(l.liquidator),
      collateral_asset: l.collateral, collateral_symbol: ct.symbol, collateral_decimals: ct.decimals,
      debt_asset: l.debt, debt_symbol: dt.symbol, debt_decimals: dt.decimals,
      debt_to_cover_raw: l.debtToCover, debt_to_cover: unitsOf(l.debtToCover, dt.decimals),
      liquidated_collateral_raw: l.liquidatedCollateral, liquidated_collateral: unitsOf(l.liquidatedCollateral, ct.decimals), receive_atoken: l.receiveAToken,
      collateral_usd_class: cls, usd_yielding_collateral: isUsdYielding(cls),
      coll_price_pre_raw: p.collPricePre, debt_price_pre_raw: p.debtPricePre, coll_price_post_raw: p.collPricePost, debt_price_post_raw: p.debtPricePost,
      repaid_usd_oracle_pre: usd(l.debtToCover, p.debtPricePre, dt.decimals), seized_usd_oracle_pre: usd(l.liquidatedCollateral, p.collPricePre, ct.decimals),
      pre_total_collateral_base: acct ? Number(acct.totalCollateralBase) / base : null, pre_total_debt_base: acct ? Number(acct.totalDebtBase) / base : null,
      pre_available_borrows_base: acct ? Number(acct.availableBorrowsBase) / base : null, pre_lt_bps: acct ? Number(acct.ltBps) : null,
      pre_ltv_bps: acct ? Number(acct.ltvBps) : null, pre_health_factor_wad: acct ? acct.healthFactor : null,
      pre_health_factor: acct ? unitsOf(acct.healthFactor, 18) : null,
      pre_collateral_atoken_raw: p.collateralATokenRaw, pre_collateral_normalized: p.collateralATokenRaw === null ? null : unitsOf(p.collateralATokenRaw, ct.decimals),
      pre_debt_vtoken_raw: p.debtVTokenRaw, pre_debt_normalized: p.debtVTokenRaw === null ? null : unitsOf(p.debtVTokenRaw, dt.decimals),
      prior_same_block_seized_raw: prior, pre_emode: p.eMode,
    };
  });
}

/** Tokens of every reserve (symbol with a bytes32 fallback; decimals must answer). */
export async function reserveTokens(c: RpcClient, reserves: readonly string[], block: number): Promise<Map<string, TokenMeta>> {
  return readTokens(c, reserves, block);
}
