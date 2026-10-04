// E3 positions at the start block (spec §8.1 (b): "every Aave v3 Core user with USD-yielding collateral (sUSDe, USDe,
// PT-sUSDe, PT-USDe, sUSDS) and USDC or USDT variable debt at the E3 start block, from Supply / Borrow logs plus
// getUserAccountData at that block"; §11 step 3 for the looper definition and the $1,000 floor).
//
// Discovery: every address that ever received a selected aToken (EIP-20 Transfer `to`, from the aToken's deploy block to
// the start block). Aave aTokens emit Transfer(0, onBehalfOf, amount) on every mint (AAVE/protocol/tokenization/base/
// ScaledBalanceTokenBase.sol _mintScaled), so this covers supplies, transfers and liquidations paid in aTokens; it is a
// superset of the Supply-log users. Then, at the start block: aToken.balanceOf per (holder, selected reserve); for
// holders with a balance, getUserConfiguration (collateral flags), getUserAccountData, getUserEMode and the USDC/USDT
// variable debt; for qualifying users, the balance of every reserve their bitmap flags.

import { getLogs, type RpcClient } from '../../rpc.ts';
import { resolveSalt, walletHash, type SaltSource } from '../../util.ts';
import { aaveVenueId } from '../../events.ts';
import { bitmapIds, decodeReserveConfig, decodeReserveData, RESERVE_DATA_LEGACY, userConfigFlags, type ReserveConfig } from '../aave.ts';
import { EV, FN } from '../selectors.ts';
import { callAt, deployBlock, mapLimit, mustAt, scaled } from './calls.ts';
import { E3_CHAIN_ID, ETHENA_FAMILY_RE, isUsdYielding, POSITION_DEBT_SYMBOLS, POSITION_MIN_DEBT_USD, TASK_LIST_RE } from './constants.ts';
import { E3_FN } from './selectors.ts';

export interface ReserveInfo {
  id: number; asset: string; symbol: string; decimals: number; decimals_call: number | null; a_token: string; variable_debt_token: string;
  config: ReserveConfig; price_base: bigint; usd_yielding: boolean; in_task_list: boolean; ethena_family: boolean;
}

export interface EModeInfo {
  id: number; label: string; ltv_bps: number; lt_bps: number; bonus_bps: number;
  collateral_ids: number[]; borrowable_ids: number[]; collateral_symbols: string[]; borrowable_symbols: string[]; ethena: boolean;
}

/** Highest e-mode id read (uint8 category ids; empty label = no category). */
export const EMODE_MAX_ID = 255;

/** Every reserve at `block` with its symbol, decimals, token addresses, configuration and AaveOracle price. */
export async function readReservesAt(c: RpcClient, pool: string, oracle: string, block: number): Promise<{ reserves: ReserveInfo[]; baseUnit: bigint }> {
  const [list, base] = await callAt(c, [
    { to: pool, sig: E3_FN.getReservesList.sig, returns: ['address[]'], block },
    { to: oracle, sig: E3_FN.BASE_CURRENCY_UNIT.sig, returns: ['uint256'], block },
  ]);
  const assets = (mustAt(list!, 'getReservesList')[0] as string[]).map((a) => a.toLowerCase());
  const baseUnit = mustAt(base!, 'BASE_CURRENCY_UNIT')[0] as bigint;
  const r = await callAt(c, [
    ...assets.flatMap((a) => [
      { to: pool, sig: FN.getReserveData.sig, args: [a], returns: [RESERVE_DATA_LEGACY], block },
      { to: a, sig: E3_FN.symbol.sig, returns: ['string'], block },
      { to: a, sig: FN.decimals.sig, returns: ['uint8'], block },
    ]),
    { to: oracle, sig: E3_FN.getAssetsPrices.sig, args: [assets], returns: ['uint256[]'], block },
  ]);
  const prices = mustAt(r[assets.length * 3]!, 'getAssetsPrices')[0] as bigint[];
  const reserves = assets.map((asset, i) => {
    const rd = decodeReserveData(mustAt(r[i * 3]!, `getReserveData(${asset})`));
    const config = decodeReserveConfig(rd.configuration);
    const sym = r[i * 3 + 1]!;
    // Some tokens (e.g. MKR) return bytes32 from symbol(); the reserve is then named by its address.
    const symbol = sym.ok ? String(sym.values[0]) : asset;
    const dec = r[i * 3 + 2]!;
    return {
      id: rd.id, asset, symbol, decimals: config.decimals, decimals_call: dec.ok ? Number(dec.values[0] as bigint) : null,
      a_token: rd.aTokenAddress.toLowerCase(), variable_debt_token: rd.variableDebtTokenAddress.toLowerCase(), config, price_base: prices[i]!,
      usd_yielding: isUsdYielding(symbol), in_task_list: TASK_LIST_RE.test(symbol), ethena_family: ETHENA_FAMILY_RE.test(symbol),
    };
  });
  for (const x of reserves) if (x.decimals_call !== null && x.decimals_call !== x.decimals) throw new Error(`e3 positions: ${x.symbol} decimals() ${x.decimals_call} ≠ config ${x.decimals}`);
  return { reserves, baseUnit };
}

/** E-mode categories 1..EMODE_MAX_ID at `block` (label, collateral config, collateral and borrowable bitmaps). */
export async function readEModesAt(c: RpcClient, pool: string, block: number, reserves: readonly ReserveInfo[]): Promise<EModeInfo[]> {
  const ids = Array.from({ length: EMODE_MAX_ID }, (_, i) => i + 1);
  const r = await callAt(c, ids.flatMap((id) => [
    { to: pool, sig: E3_FN.getEModeCategoryLabel.sig, args: [BigInt(id)], returns: ['string'], block },
    { to: pool, sig: E3_FN.getEModeCategoryCollateralConfig.sig, args: [BigInt(id)], returns: ['(uint16,uint16,uint16)'], block },
    { to: pool, sig: E3_FN.getEModeCategoryCollateralBitmap.sig, args: [BigInt(id)], returns: ['uint128'], block },
    { to: pool, sig: E3_FN.getEModeCategoryBorrowableBitmap.sig, args: [BigInt(id)], returns: ['uint128'], block },
  ]));
  const byId = new Map(reserves.map((x) => [x.id, x]));
  const out: EModeInfo[] = [];
  ids.forEach((id, i) => {
    const label = mustAt(r[i * 4]!, `getEModeCategoryLabel(${id})`)[0] as string;
    if (label === '') return;
    const cfg = mustAt(r[i * 4 + 1]!, `getEModeCategoryCollateralConfig(${id})`)[0] as bigint[];
    const coll = bitmapIds(mustAt(r[i * 4 + 2]!, `collateral bitmap ${id}`)[0] as bigint);
    const borr = bitmapIds(mustAt(r[i * 4 + 3]!, `borrowable bitmap ${id}`)[0] as bigint);
    const sym = (k: number) => byId.get(k)?.symbol ?? `id${k}`;
    out.push({
      id, label, ltv_bps: Number(cfg[0]!), lt_bps: Number(cfg[1]!), bonus_bps: Number(cfg[2]!), collateral_ids: coll, borrowable_ids: borr,
      collateral_symbols: coll.map(sym), borrowable_symbols: borr.map(sym), ethena: coll.some((k) => byId.get(k)?.ethena_family ?? false),
    });
  });
  return out;
}

/** Every `to` of the token's Transfer logs in [fromBlock, toBlock], minus the zero address. */
export async function transferRecipients(c: RpcClient, token: string, fromBlock: number, toBlock: number): Promise<{ recipients: Set<string>; logs: number }> {
  const logs = await getLogs(c, { address: token, topics: [EV.erc20Transfer.hash], fromBlock, toBlock });
  const out = new Set<string>();
  for (const l of logs) {
    const to = ('0x' + l.topics[2]!.slice(26)).toLowerCase();
    if (!/^0x0{40}$/.test(to)) out.add(to);
  }
  return { recipients: out, logs: logs.length };
}

export interface PositionAsset { symbol: string; asset: string; raw: bigint; amount: number; usd: number }

export interface E3PositionRow {
  // PositionRow fields (src/schema.ts; cluster_id/open_ts/close_ts are filled by the build)
  position_key: string; event_id: 'EV-3'; protocol: 'aave'; chain_id: number; venue_id: string; wallet_hash: string;
  collateral: string; debt_asset: string; ltv: number; lltv_or_lt: number; size_usd: number; deployed_usd: null;
  cluster_id: null; open_ts: null; close_ts: null;
  // raw and per-asset detail (internal store; spec §7.1)
  user: string; block: number;
  emode_id: number; emode_label: string | null; emode_ethena: boolean;
  health_factor: number; account_collateral_usd: number; account_debt_usd: number; account_ltv_max: number; available_borrows_usd: number;
  collateral_usd: number; debt_usd: number; usd_yielding_collateral_usd: number; task_list_collateral_usd: number;
  usdc_debt_usd: number; usdt_debt_usd: number; other_debt_usd: number;
  collateral_assets: PositionAsset[]; debt_assets: PositionAsset[];
  /** |Σ collateral at oracle − getUserAccountData.totalCollateralBase| / the latter (sanity of the per-asset build). */
  collateral_check_rel: number;
}

export interface PositionsResult {
  rows: E3PositionRow[];
  stats: {
    selected_reserves: string[]; holders_by_reserve: Record<string, number>; transfer_logs: number; candidates: number;
    holders_with_balance: number; with_usd_yielding_collateral_flag: number; qualifying: number; salt: SaltSource;
    totals: { debt_usd: number; usdc_debt_usd: number; usdt_debt_usd: number; collateral_usd: number; usd_yielding_collateral_usd: number };
    by_emode: Record<string, { rows: number; debt_usd: number }>; by_collateral: Record<string, { rows: number; usd: number }>;
    deploy_blocks: Record<string, number>;
  };
}

const usdOf = (raw: bigint, decimals: number, priceBase: bigint, baseUnit: bigint) => scaled(raw, decimals) * (Number(priceBase) / Number(baseUnit));

export async function pullE3Positions(c: RpcClient, o: {
  pool: string; block: number; reserves: readonly ReserveInfo[]; baseUnit: bigint; emodes: readonly EModeInfo[];
  /** Lower bound for each aToken's deploy-block search (Aave v3 Core deployment or earlier). */
  scanFloor: number; log?: (m: string) => void; salt?: { salt: string; source: SaltSource };
}): Promise<PositionsResult> {
  const { block } = o;
  const salt = o.salt ?? resolveSalt();
  const selected = o.reserves.filter((x) => x.usd_yielding);
  const bySymbol = new Map(o.reserves.map((x) => [x.symbol, x]));
  const debtReserves = POSITION_DEBT_SYMBOLS.map((s) => {
    const r = bySymbol.get(s);
    if (!r) throw new Error(`e3 positions: no ${s} reserve`);
    return r;
  });
  // 1. discovery
  const deploys = await mapLimit(selected, 4, (x) => deployBlock(c, x.a_token, o.scanFloor, block));
  const holders = new Map<string, Set<string>>();
  let transferLogs = 0;
  await mapLimit(selected, 4, async (x, i) => {
    const r = await transferRecipients(c, x.a_token, deploys[i]!, block);
    holders.set(x.asset, r.recipients);
    transferLogs += r.logs;
    o.log?.(`e3 positions: ${x.symbol} aToken: ${r.logs} transfers, ${r.recipients.size} recipients`);
  });
  // 2. balances of the selected aTokens
  const pairs: { user: string; r: ReserveInfo }[] = [];
  for (const x of selected) for (const u of holders.get(x.asset)!) pairs.push({ user: u, r: x });
  const bal = await callAt(c, pairs.map((p) => ({ to: p.r.a_token, sig: FN.balanceOf.sig, args: [p.user], returns: ['uint256'], block })));
  const selBal = new Map<string, Map<number, bigint>>();
  pairs.forEach((p, i) => {
    const v = mustAt(bal[i]!, `${p.r.symbol} aToken balanceOf(${p.user})`)[0] as bigint;
    if (v === 0n) return;
    const m = selBal.get(p.user) ?? new Map<number, bigint>();
    m.set(p.r.id, v);
    selBal.set(p.user, m);
  });
  const users = [...selBal.keys()].sort();
  o.log?.(`e3 positions: ${pairs.length} (holder, reserve) pairs, ${users.length} holders with a balance`);
  // 3. account reads
  const R = 3 + debtReserves.length;
  const acct = await callAt(c, users.flatMap((u) => [
    { to: o.pool, sig: E3_FN.getUserConfiguration.sig, args: [u], returns: ['(uint256)'], block },
    { to: o.pool, sig: E3_FN.getUserAccountData.sig, args: [u], returns: ['uint256', 'uint256', 'uint256', 'uint256', 'uint256', 'uint256'], block },
    { to: o.pool, sig: E3_FN.getUserEMode.sig, args: [u], returns: ['uint256'], block },
    ...debtReserves.map((d) => ({ to: d.variable_debt_token, sig: FN.balanceOf.sig, args: [u], returns: ['uint256'], block })),
  ]));
  interface Acc { user: string; cfg: bigint; data: bigint[]; emode: number }
  const qualifying: Acc[] = [];
  let withFlag = 0;
  users.forEach((u, i) => {
    const cfg = (mustAt(acct[i * R]!, `getUserConfiguration(${u})`)[0] as bigint[])[0]!;
    const sb = selBal.get(u)!;
    const flagged = [...sb.keys()].some((id) => userConfigFlags(cfg, id).collateral);
    if (!flagged) return;
    withFlag++;
    const debtUsd = debtReserves.reduce((s, d, k) => s + usdOf(mustAt(acct[i * R + 3 + k]!, `${d.symbol} debt of ${u}`)[0] as bigint, d.decimals, d.price_base, o.baseUnit), 0);
    if (debtUsd < POSITION_MIN_DEBT_USD) return;
    qualifying.push({ user: u, cfg, data: mustAt(acct[i * R + 1]!, `getUserAccountData(${u})`) as bigint[], emode: Number(mustAt(acct[i * R + 2]!, `getUserEMode(${u})`)[0] as bigint) });
  });
  // 4. every flagged reserve's balance for the qualifying users
  const legs: { u: number; r: ReserveInfo; side: 'collateral' | 'debt' }[] = [];
  qualifying.forEach((q, ui) => {
    for (const r of o.reserves) {
      const f = userConfigFlags(q.cfg, r.id);
      if (f.collateral) legs.push({ u: ui, r, side: 'collateral' });
      if (f.borrowing) legs.push({ u: ui, r, side: 'debt' });
    }
  });
  const legBal = await callAt(c, legs.map((l) => ({
    to: l.side === 'collateral' ? l.r.a_token : l.r.variable_debt_token, sig: FN.balanceOf.sig, args: [qualifying[l.u]!.user], returns: ['uint256'], block,
  })));
  const emodeById = new Map(o.emodes.map((e) => [e.id, e]));
  const perUser = qualifying.map(() => ({ coll: [] as PositionAsset[], debt: [] as PositionAsset[] }));
  legs.forEach((l, i) => {
    const raw = mustAt(legBal[i]!, `${l.side} balance ${l.r.symbol}`)[0] as bigint;
    if (raw === 0n) return;
    const a: PositionAsset = { symbol: l.r.symbol, asset: l.r.asset, raw, amount: scaled(raw, l.r.decimals), usd: usdOf(raw, l.r.decimals, l.r.price_base, o.baseUnit) };
    (l.side === 'collateral' ? perUser[l.u]!.coll : perUser[l.u]!.debt).push(a);
  });
  const base = Number(o.baseUnit);
  const rows: E3PositionRow[] = qualifying.map((q, i) => {
    const coll = perUser[i]!.coll.sort((a, b) => b.usd - a.usd || (a.symbol < b.symbol ? -1 : 1));
    const debt = perUser[i]!.debt.sort((a, b) => b.usd - a.usd || (a.symbol < b.symbol ? -1 : 1));
    const collUsd = coll.reduce((s, x) => s + x.usd, 0);
    const debtUsd = debt.reduce((s, x) => s + x.usd, 0);
    const yUsd = coll.filter((x) => isUsdYielding(x.symbol)).reduce((s, x) => s + x.usd, 0);
    const taskUsd = coll.filter((x) => TASK_LIST_RE.test(x.symbol)).reduce((s, x) => s + x.usd, 0);
    const usdcUsd = debt.filter((x) => x.symbol === 'USDC').reduce((s, x) => s + x.usd, 0);
    const usdtUsd = debt.filter((x) => x.symbol === 'USDT').reduce((s, x) => s + x.usd, 0);
    const primaryDebt = usdcUsd >= usdtUsd ? debtReserves.find((d) => d.symbol === 'USDC')! : debtReserves.find((d) => d.symbol === 'USDT')!;
    const primaryColl = coll.find((x) => isUsdYielding(x.symbol))!;
    const venue = aaveVenueId(E3_CHAIN_ID, primaryDebt.asset);
    const wh = walletHash(q.user, salt.salt);
    const [tc, td, ab, lt, ltv, hf] = q.data as [bigint, bigint, bigint, bigint, bigint, bigint];
    const em = emodeById.get(q.emode);
    return {
      position_key: `EV-3:aave:${venue}:${wh}`, event_id: 'EV-3', protocol: 'aave', chain_id: E3_CHAIN_ID, venue_id: venue, wallet_hash: wh,
      collateral: primaryColl.symbol, debt_asset: primaryDebt.symbol, ltv: collUsd > 0 ? debtUsd / collUsd : 0, lltv_or_lt: Number(lt) / 1e4,
      size_usd: usdcUsd + usdtUsd, deployed_usd: null, cluster_id: null, open_ts: null, close_ts: null,
      user: q.user, block, emode_id: q.emode, emode_label: q.emode === 0 ? null : em?.label ?? null, emode_ethena: em?.ethena ?? false,
      health_factor: scaled(hf, 18), account_collateral_usd: Number(tc) / base, account_debt_usd: Number(td) / base, account_ltv_max: Number(ltv) / 1e4,
      available_borrows_usd: Number(ab) / base, collateral_usd: collUsd, debt_usd: debtUsd, usd_yielding_collateral_usd: yUsd, task_list_collateral_usd: taskUsd,
      usdc_debt_usd: usdcUsd, usdt_debt_usd: usdtUsd, other_debt_usd: debtUsd - usdcUsd - usdtUsd, collateral_assets: coll, debt_assets: debt,
      collateral_check_rel: tc === 0n ? 0 : Math.abs(collUsd - Number(tc) / base) / (Number(tc) / base),
    };
  });
  const byEmode: Record<string, { rows: number; debt_usd: number }> = {};
  const byColl: Record<string, { rows: number; usd: number }> = {};
  for (const r of rows) {
    const k = r.emode_id === 0 ? '0 (none)' : `${r.emode_id} ${r.emode_label ?? ''}`.trim();
    byEmode[k] = { rows: (byEmode[k]?.rows ?? 0) + 1, debt_usd: (byEmode[k]?.debt_usd ?? 0) + r.debt_usd };
    for (const a of r.collateral_assets) if (isUsdYielding(a.symbol)) byColl[a.symbol] = { rows: (byColl[a.symbol]?.rows ?? 0) + 1, usd: (byColl[a.symbol]?.usd ?? 0) + a.usd };
  }
  const sum = (f: (r: E3PositionRow) => number) => rows.reduce((s, r) => s + f(r), 0);
  return {
    rows,
    stats: {
      selected_reserves: selected.map((x) => x.symbol), holders_by_reserve: Object.fromEntries(selected.map((x) => [x.symbol, holders.get(x.asset)!.size])),
      transfer_logs: transferLogs, candidates: new Set(pairs.map((p) => p.user)).size, holders_with_balance: users.length,
      with_usd_yielding_collateral_flag: withFlag, qualifying: rows.length, salt: salt.source,
      totals: {
        debt_usd: sum((r) => r.debt_usd), usdc_debt_usd: sum((r) => r.usdc_debt_usd), usdt_debt_usd: sum((r) => r.usdt_debt_usd),
        collateral_usd: sum((r) => r.collateral_usd), usd_yielding_collateral_usd: sum((r) => r.usd_yielding_collateral_usd),
      },
      by_emode: byEmode, by_collateral: byColl,
      deploy_blocks: Object.fromEntries(selected.map((x, i) => [x.symbol, deploys[i]!])),
    },
  };
}

/** The start-block reserve list as table rows (records the selection and which e-modes each reserve is collateral in). */
export function reserveRows(reserves: readonly ReserveInfo[], emodes: readonly EModeInfo[], baseUnit: bigint, block: number): Record<string, unknown>[] {
  return reserves.map((x) => ({
    block, id: x.id, asset: x.asset, symbol: x.symbol, decimals: x.decimals, a_token: x.a_token, variable_debt_token: x.variable_debt_token,
    oracle_price_usd: Number(x.price_base) / Number(baseUnit), price_base_raw: x.price_base,
    ltv_bps: x.config.ltvBps, liquidation_threshold_bps: x.config.liquidationThresholdBps, liquidation_bonus_bps: x.config.liquidationBonusBps,
    active: x.config.active, frozen: x.config.frozen, paused: x.config.paused, borrowing_enabled: x.config.borrowingEnabled,
    supply_cap_tokens: x.config.supplyCap, borrow_cap_tokens: x.config.borrowCap,
    usd_yielding: x.usd_yielding, in_task_list: x.in_task_list, ethena_family: x.ethena_family,
    emode_collateral_in: emodes.filter((e) => e.collateral_ids.includes(x.id)).map((e) => e.id),
    emode_borrowable_in: emodes.filter((e) => e.borrowable_ids.includes(x.id)).map((e) => e.id),
  }));
}
