// Curve USDe depth for E1 (spec §5 E1 row: "Re-pull … for … USDe trades and Curve depth"; §6.2 DEX row; §6.4; task:
// "Curve USDe/USDC (and USDe/USDT, sUSDe pools if large) get_dy at a size grid ($10k…$50M) at 1-minute blocks across the
// window's first 3 h then 10-minute blocks, plus pool balances; and the USDe/USD market price path from the deepest pool").
//   curve_pools      every Curve pool the MetaRegistry lists for USDe or sUSDe against CURVE_PAIR_QUOTES, with balances at
//                    the window start and the selection rule's verdict.
//   usde_depth       per selected pool and depth-grid block: balances, get_p / price_oracle, the 1-unit quotes both ways, the
//                    mid (USDE_MID_RULE: geometric mean of the 1-unit sell and buy prices, so the fee cancels), and
//                    get_dy(USDe-family → quote) at every DEPTH_SIZES_USD size, with the average fill and slippage vs that mid.
//   usde_price_path  per grid block: USDe in USD from the deepest pool's mid (USDE_MID_RULE; quote coin × its Chainlink USD feed; an
//                    ERC-4626 coin × its convertToAssets), the kit USDe/USDC pool's 1-USDe quote beside membrane-app's
//                    per-minute `usdeOnchain` (third-party check), and the Chainlink USDe/USD answer at the block.
// CURVE = curvefi/stableswap-ng@911b5b45e4:contracts/main/CurveStableSwapNG.vy: get_dy :1702 (fees included, the views
// contract), get_p :1427 and price_oracle :1445 (coin i+1 in rate-adjusted coin-0 units, 1e18), stored_rates :1805.

import { decodeLog, type EventParam } from '../../abi.ts';
import type { ChainRow } from '../../chainStore.ts';
import { getLogs, hexToNumber, type RpcClient } from '../../rpc.ts';
import { verifyContracts, type ContractCheck } from '../common.ts';
import { FN } from '../selectors.ts';
import { callAt, probeManyByCode, readTokens, unitsOf, type CallOut, type PinnedCall, type TokenMeta } from './calls.ts';
import type { GridPoint } from './blocks.ts';
import {
  CHAINLINK_PROXIES, CURVE_DIRECT_QUOTES, CURVE_LARGE_POOL_USD, CURVE_METAREGISTRY, CURVE_MIN_POOL_USD, CURVE_PAIR_QUOTES, DEEPEST_POOL_SIZE_USD, DEPTH_SIZES_USD,
  E1_TOKENS, KIT_CURVE_USDE_USDC, QUOTE_USD_FEED, USD_STABLE_USD,
} from './config.ts';
import { E1_EV, E1_FN } from './selectors.ts';

export interface CurvePool {
  pool: string; name: string | null; coins: string[]; balancesRaw: bigint[]; decimals: number[];
  /** Index of the USDe-family coin and of the quote coin (two-coin pools only; null otherwise). */
  u: number | null; q: number | null;
  valueUsd: number | null; included: boolean; reason: string;
}

const ZERO = /^0x0{40}$/;

/** ERC-4626 rate of each coin (asset per share, raw 1e18-scaled for an 18-dp share) at `block`; null for non-vaults. */
export async function vaultRates(c: RpcClient, coins: readonly string[], tokens: ReadonlyMap<string, TokenMeta>, block: number): Promise<Map<string, { asset: string; rate: number; rateRaw: bigint } | null>> {
  const uniq = [...new Set(coins)];
  const p = await probeManyByCode(c, uniq, [{ key: 'asset', sig: E1_FN.asset.sig, returns: ['address'] }], block);
  const vaults = uniq.filter((_, i) => p[i]!.asset !== null);
  const r = await callAt(c, vaults.map((v): PinnedCall => ({ to: v, sig: FN.convertToAssets.sig, args: [10n ** BigInt(tokens.get(v)!.decimals)], returns: ['uint256'], block })));
  const assets = vaults.map((v) => String(p[uniq.indexOf(v)]!.asset![0]).toLowerCase());
  const at = assets.length ? await readTokens(c, assets, block) : new Map<string, TokenMeta>();
  const out = new Map<string, { asset: string; rate: number; rateRaw: bigint } | null>(uniq.map((x) => [x, null]));
  vaults.forEach((v, i) => {
    const x = r[i]!;
    if (!x.ok) return;
    const raw = x.values[0] as bigint;
    out.set(v, { asset: assets[i]!, rate: unitsOf(raw, at.get(assets[i]!)!.decimals), rateRaw: raw });
  });
  return out;
}

/** Pools the MetaRegistry lists for (USDe | sUSDe) × CURVE_PAIR_QUOTES at `block`, with the selection verdict. */
export async function discoverPools(c: RpcClient, block: number): Promise<{ pools: CurvePool[]; tokens: Map<string, TokenMeta>; checks: ContractCheck[] }> {
  const pairs = [E1_TOKENS.USDe, E1_TOKENS.sUSDe].flatMap((a) => CURVE_PAIR_QUOTES.map((b) => [a, b] as const));
  const r = await callAt(c, pairs.map(([a, b]): PinnedCall => ({ to: CURVE_METAREGISTRY, sig: E1_FN.mrFindPools.sig, args: [a, b], returns: ['address[]'], block })));
  const pools = [...new Set(r.flatMap((x) => (x.ok ? (x.values[0] as string[]).map((p) => p.toLowerCase()) : [])))].sort();
  if (!pools.includes(KIT_CURVE_USDE_USDC)) throw new Error(`pull e1: the MetaRegistry does not list the kit pool ${KIT_CURVE_USDE_USDC} at ${block}`);
  const info = await callAt(c, pools.flatMap((p): PinnedCall[] => [
    { to: CURVE_METAREGISTRY, sig: E1_FN.mrGetCoins.sig, args: [p], returns: ['address[8]'], block },
    { to: CURVE_METAREGISTRY, sig: E1_FN.mrGetBalances.sig, args: [p], returns: ['uint256[8]'], block },
    { to: CURVE_METAREGISTRY, sig: E1_FN.mrGetPoolName.sig, args: [p], returns: ['string'], block },
  ]));
  const coinsOf = pools.map((_, i) => (info[3 * i]!.ok ? ((info[3 * i]! as { values: unknown[] }).values[0] as string[]).map((x) => x.toLowerCase()).filter((x) => !ZERO.test(x)) : []));
  const tokens = await readTokens(c, [...new Set(coinsOf.flat())], block);
  const rates = await vaultRates(c, [...new Set(coinsOf.flat())], tokens, block);
  const fam = new Set<string>([E1_TOKENS.USDe, E1_TOKENS.sUSDe]);
  const out: CurvePool[] = pools.map((p, i) => {
    const coins = coinsOf[i]!;
    const bal = info[3 * i + 1]!.ok ? ((info[3 * i + 1]! as { values: unknown[] }).values[0] as bigint[]).slice(0, coins.length) : [];
    const decimals = coins.map((x) => tokens.get(x)!.decimals);
    const name = info[3 * i + 2]!.ok ? String((info[3 * i + 2]! as { values: unknown[] }).values[0]) : null;
    const value = bal.length === coins.length ? coins.reduce((s, x, k) => s + unitsOf(bal[k]!, decimals[k]!) * (rates.get(x)?.rate ?? 1) * USD_STABLE_USD, 0) : null;
    const u = coins.length === 2 ? coins.findIndex((x) => fam.has(x)) : -1;
    const q = u >= 0 ? 1 - u : -1;
    let included = false;
    let reason: string;
    if (coins.length !== 2) reason = `${coins.length} coins (depth is pulled for two-coin pools)`;
    else if (u < 0) reason = 'no USDe-family coin';
    else if (value === null || value < CURVE_MIN_POOL_USD) reason = `value ≈ $${Math.round(value ?? 0).toLocaleString('en-US')} < CURVE_MIN_POOL_USD (empty)`;
    else if (CURVE_DIRECT_QUOTES.includes(coins[q]!)) { included = true; reason = `quote ${tokens.get(coins[q]!)!.symbol} is a direct USD exit (CURVE_DIRECT_QUOTES)`; }
    else if (value !== null && value >= CURVE_LARGE_POOL_USD) { included = true; reason = `value ≈ $${Math.round(value).toLocaleString('en-US')} ≥ CURVE_LARGE_POOL_USD`; }
    else reason = `value ≈ $${Math.round(value ?? 0).toLocaleString('en-US')} < CURVE_LARGE_POOL_USD and quote not USDC/USDT`;
    return { pool: p, name, coins, balancesRaw: bal, decimals, u: u >= 0 ? u : null, q: q >= 0 ? q : null, valueUsd: value, included, reason };
  });
  const sel = out.filter((p) => p.included);
  const checks = await verifyContracts(c, sel.map((p) => ({
    address: p.pool, identity: { sig: E1_FN.curveCoins.sig, args: [0n], returns: ['address'] },
    expect: (v: unknown[]) => (String(v[0]).toLowerCase() === p.coins[0] ? true : `coins(0) ${v[0]} ≠ registry ${p.coins[0]}`),
  })), block);
  const bad = checks.find((k) => !k.ok);
  if (bad) throw new Error(`pull e1: Curve pool check failed for ${bad.address}: ${bad.reason}`);
  return { pools: out, tokens, checks };
}

export const CURVE_POOL_COLUMNS = ['pool', 'name', 'block', 'coins', 'symbols', 'decimals', 'balances_raw', 'balances_units', 'value_usd_assumed', 'usde_index', 'quote_index', 'included', 'reason'] as const;

export function curvePoolRows(pools: readonly CurvePool[], tokens: ReadonlyMap<string, TokenMeta>, block: number): ChainRow[] {
  return pools.map((p) => ({
    pool: p.pool, name: p.name, block, coins: p.coins, symbols: p.coins.map((x) => tokens.get(x)!.symbol), decimals: p.decimals,
    balances_raw: p.balancesRaw.map(String), balances_units: p.balancesRaw.map((b, k) => unitsOf(b, p.decimals[k]!)),
    value_usd_assumed: p.valueUsd, usde_index: p.u, quote_index: p.q, included: p.included, reason: p.reason,
  }));
}

/** Raw input amount of the USDe-family coin for a USD size: size / USD_STABLE_USD USDe, divided by the coin's USDe rate (1 for USDe). */
export function sizeRaw(sizeUsd: number, decimals: number, usdePerCoinRaw: bigint | null): bigint {
  const usdeRaw = BigInt(Math.round(sizeUsd / USD_STABLE_USD)) * 10n ** BigInt(decimals);
  return usdePerCoinRaw === null ? usdeRaw : (usdeRaw * 10n ** 18n) / usdePerCoinRaw;
}

export interface DepthPoint {
  pool: string; block: number;
  balancesRaw: bigint[] | null; getP0: bigint | null; priceOracle0: bigint | null;
  dyUnitSell: bigint | null; dyUnitBuy: bigint | null;
  /** size (USD) → raw dx and raw dy (quote units). */
  sizes: { sizeUsd: number; dxRaw: bigint; dyRaw: bigint | null }[];
  /** USDe per unit of the USDe-family coin (ERC-4626 rate; null = 1), quote asset per quote coin (null = 1), and the quote asset's Chainlink USD answer. */
  usdePerCoinRaw: bigint | null; quoteAssetPerCoinRaw: bigint | null; quoteUsdRaw: bigint | null; quoteUsdDecimals: number | null;
}

export interface DepthContext {
  pools: CurvePool[]; tokens: ReadonlyMap<string, TokenMeta>;
  /** Vault coins (sUSDe, sDAI) → their asset. */
  vaultAsset: ReadonlyMap<string, string>;
  /** Chainlink proxy per CHAINLINK_PROXIES key, and its decimals (read on chain). */
  feedProxy: ReadonlyMap<string, { proxy: string; decimals: number }>;
}

/** The quote asset whose USD feed prices a pool's quote coin (the coin itself, or its ERC-4626 asset). */
export function quoteFeedKey(ctx: DepthContext, p: CurvePool): string | null {
  const qc = p.coins[p.q!]!;
  const a = ctx.vaultAsset.get(qc) ?? qc;
  return QUOTE_USD_FEED[a] ?? null;
}

export interface DepthPull { points: DepthPoint[]; /** latestAnswer of every feedProxy key at each grid block. */ feedAnswers: Map<number, Map<string, bigint | null>> }

export async function pullDepth(c: RpcClient, ctx: DepthContext, grid: readonly GridPoint[], onProgress?: (done: number, total: number) => void): Promise<DepthPull> {
  const pools = ctx.pools.filter((p) => p.included);
  const vaults = [...ctx.vaultAsset.keys()];
  // round 1: vault rates and feed answers per block
  const r1Calls: PinnedCall[] = grid.flatMap((g) => [
    ...vaults.map((v): PinnedCall => ({ to: v, sig: FN.convertToAssets.sig, args: [10n ** BigInt(ctx.tokens.get(v)!.decimals)], returns: ['uint256'], block: g.block })),
    ...[...ctx.feedProxy.values()].map((f): PinnedCall => ({ to: f.proxy, sig: E1_FN.latestAnswer.sig, returns: ['int256'], block: g.block })),
  ]);
  const r1 = await callAt(c, r1Calls);
  const perBlock1 = vaults.length + ctx.feedProxy.size;
  const feedKeys = [...ctx.feedProxy.keys()];
  const rateAt = (gi: number, v: string): bigint | null => { const x = r1[gi * perBlock1 + vaults.indexOf(v)]; return x && x.ok ? (x.values[0] as bigint) : null; };
  const feedAt = (gi: number, k: string): bigint | null => { const x = r1[gi * perBlock1 + vaults.length + feedKeys.indexOf(k)]; return x && x.ok ? (x.values[0] as bigint) : null; };
  // round 2: pool reads (sizes depend on the block's vault rate)
  const plan: { pool: CurvePool; gi: number; sizes: { sizeUsd: number; dxRaw: bigint }[]; usdePerCoinRaw: bigint | null; quoteAssetPerCoinRaw: bigint | null }[] = [];
  const calls: PinnedCall[] = [];
  grid.forEach((g, gi) => {
    for (const p of pools) {
      const uc = p.coins[p.u!]!;
      const qc = p.coins[p.q!]!;
      const usdePerCoinRaw = ctx.vaultAsset.has(uc) ? rateAt(gi, uc) : null;
      const quoteAssetPerCoinRaw = ctx.vaultAsset.has(qc) ? rateAt(gi, qc) : null;
      const ud = p.decimals[p.u!]!;
      const qd = p.decimals[p.q!]!;
      const sizes = DEPTH_SIZES_USD.map((s) => ({ sizeUsd: s, dxRaw: sizeRaw(s, ud, usdePerCoinRaw) }));
      plan.push({ pool: p, gi, sizes, usdePerCoinRaw, quoteAssetPerCoinRaw });
      const U = BigInt(p.u!);
      const Q = BigInt(p.q!);
      calls.push(
        { to: p.pool, sig: FN.curveGetBalances.sig, returns: ['uint256[]'], block: g.block },
        { to: p.pool, sig: E1_FN.curveGetP.sig, args: [0n], returns: ['uint256'], block: g.block },
        { to: p.pool, sig: FN.curvePriceOracle.sig, args: [0n], returns: ['uint256'], block: g.block },
        { to: p.pool, sig: FN.curveGetDy.sig, args: [U, Q, 10n ** BigInt(ud)], returns: ['uint256'], block: g.block },
        { to: p.pool, sig: FN.curveGetDy.sig, args: [Q, U, 10n ** BigInt(qd)], returns: ['uint256'], block: g.block },
        ...sizes.map((s): PinnedCall => ({ to: p.pool, sig: FN.curveGetDy.sig, args: [U, Q, s.dxRaw], returns: ['uint256'], block: g.block })),
      );
    }
  });
  const r2 = await callAt(c, calls, onProgress);
  const PER = 5 + DEPTH_SIZES_USD.length;
  const b = (x: CallOut | undefined) => (x && x.ok ? (x.values[0] as bigint) : null);
  const feedAnswers = new Map(grid.map((g, gi) => [g.block, new Map(feedKeys.map((k) => [k, feedAt(gi, k)]))]));
  const points = plan.map((pl, k) => {
    const o = k * PER;
    const fk = quoteFeedKey(ctx, pl.pool);
    return {
      pool: pl.pool.pool, block: grid[pl.gi]!.block,
      balancesRaw: r2[o]!.ok ? ((r2[o]! as { values: unknown[] }).values[0] as bigint[]) : null,
      getP0: b(r2[o + 1]), priceOracle0: b(r2[o + 2]), dyUnitSell: b(r2[o + 3]), dyUnitBuy: b(r2[o + 4]),
      sizes: pl.sizes.map((s, i) => ({ ...s, dyRaw: b(r2[o + 5 + i]) })),
      usdePerCoinRaw: pl.usdePerCoinRaw, quoteAssetPerCoinRaw: pl.quoteAssetPerCoinRaw,
      quoteUsdRaw: fk ? feedAt(pl.gi, fk) : null, quoteUsdDecimals: fk ? ctx.feedProxy.get(fk)!.decimals : null,
    };
  });
  return { points, feedAnswers };
}

/** USD value of `quoteRaw` quote-coin units: × quote-asset rate × the Chainlink answer (null without a feed). */
export function quoteToUsd(ctx: DepthContext, pool: CurvePool, d: DepthPoint, quoteRaw: bigint): number | null {
  if (d.quoteUsdRaw === null || d.quoteUsdDecimals === null) return null;
  const qd = pool.decimals[pool.q!]!;
  const asset = unitsOf(quoteRaw, qd) * (d.quoteAssetPerCoinRaw === null ? 1 : unitsOf(d.quoteAssetPerCoinRaw, 18));
  return asset * unitsOf(d.quoteUsdRaw, d.quoteUsdDecimals);
}

/** USDe amount of `coinRaw` units of the pool's USDe-family coin. */
export function coinToUsde(pool: CurvePool, d: DepthPoint, coinRaw: bigint): number {
  const ud = pool.decimals[pool.u!]!;
  return unitsOf(coinRaw, ud) * (d.usdePerCoinRaw === null ? 1 : unitsOf(d.usdePerCoinRaw, 18));
}

export const USDE_DEPTH_COLUMNS = [
  'pool', 'pool_name', 'block', 'ts', 'grid_kind', 'tick_ts', 'usde_coin', 'quote_coin', 'balance_usde_coin', 'balance_quote_coin',
  'get_p0_raw', 'price_oracle0_raw', 'dy_unit_sell_raw', 'dy_unit_buy_raw', 'mid_sell', 'mid_buy', 'usde_per_coin', 'quote_asset_per_coin',
  'quote_usd', 'usde_usd_sell_1unit', 'usde_usd_buy_1unit', 'usde_usd_mid', 'dx_raw', 'dy_raw', 'avg_usd_per_usde', 'slippage_bps_vs_mid',
] as const;

/**
 * The pool mid in USD per USDe: the geometric mean of the 1-unit sell price (get_dy USDe → quote for one coin) and the
 * 1-unit buy price (one quote coin → get_dy quote → USDe, inverted). A fee f charged on both sides cancels
 * (p(1 − f) · p/(1 − f)… = p²), and so does the first unit's impact to first order; get_p would need the pool's rate
 * multipliers. A choice (the 1-unit sell quote alone sits about one fee below the mid).
 */
export const USDE_MID_RULE = 'geometric_mean_of_1unit_sell_and_buy_prices' as const;

/** USD per USDe of the 1-unit sell, the 1-unit buy (inverted), and their geometric mean (USDE_MID_RULE); null when a leg is missing. */
export function usdeUsdQuotes(ctx: DepthContext, p: CurvePool, d: DepthPoint): { sell: number | null; buy: number | null; mid: number | null } {
  const ud = p.decimals[p.u!]!;
  const qd = p.decimals[p.q!]!;
  const sellUsd = d.dyUnitSell === null ? null : quoteToUsd(ctx, p, d, d.dyUnitSell);
  const sell = sellUsd === null ? null : sellUsd / coinToUsde(p, d, 10n ** BigInt(ud));
  const oneQuoteUsd = quoteToUsd(ctx, p, d, 10n ** BigInt(qd));
  const usdeBought = d.dyUnitBuy === null ? null : coinToUsde(p, d, d.dyUnitBuy);
  const buy = oneQuoteUsd === null || usdeBought === null || !(usdeBought > 0) ? null : oneQuoteUsd / usdeBought;
  const mid = sell !== null && buy !== null && sell > 0 && buy > 0 ? Math.sqrt(sell * buy) : null;
  return { sell, buy, mid };
}

export function depthRows(ctx: DepthContext, points: readonly DepthPoint[], grid: readonly GridPoint[]): ChainRow[] {
  const gridAt = new Map(grid.map((g) => [g.block, g]));
  const poolAt = new Map(ctx.pools.map((p) => [p.pool, p]));
  return points.map((d) => {
    const p = poolAt.get(d.pool)!;
    const g = gridAt.get(d.block)!;
    const ud = p.decimals[p.u!]!;
    const qd = p.decimals[p.q!]!;
    const midSell = d.dyUnitSell === null ? null : unitsOf(d.dyUnitSell, qd);
    const q = usdeUsdQuotes(ctx, p, d);
    const usdeUsdMid = q.mid;
    const avg: Record<string, number | null> = {};
    const slip: Record<string, number | null> = {};
    const dx: Record<string, string> = {};
    const dy: Record<string, string | null> = {};
    for (const s of d.sizes) {
      const k = String(s.sizeUsd);
      dx[k] = s.dxRaw.toString();
      dy[k] = s.dyRaw === null ? null : s.dyRaw.toString();
      const usd = s.dyRaw === null ? null : quoteToUsd(ctx, p, d, s.dyRaw);
      const a = usd === null ? null : usd / coinToUsde(p, d, s.dxRaw);
      avg[k] = a;
      slip[k] = a === null || usdeUsdMid === null ? null : (1 - a / usdeUsdMid) * 1e4;
    }
    return {
      pool: p.pool, pool_name: p.name, block: d.block, ts: g.ts, grid_kind: g.kind, tick_ts: g.tick_ts,
      usde_coin: ctx.tokens.get(p.coins[p.u!]!)!.symbol, quote_coin: ctx.tokens.get(p.coins[p.q!]!)!.symbol,
      balance_usde_coin: d.balancesRaw ? unitsOf(d.balancesRaw[p.u!]!, ud) : null, balance_quote_coin: d.balancesRaw ? unitsOf(d.balancesRaw[p.q!]!, qd) : null,
      get_p0_raw: d.getP0, price_oracle0_raw: d.priceOracle0, dy_unit_sell_raw: d.dyUnitSell, dy_unit_buy_raw: d.dyUnitBuy,
      mid_sell: midSell, mid_buy: d.dyUnitBuy === null ? null : unitsOf(d.dyUnitBuy, ud),
      usde_per_coin: d.usdePerCoinRaw === null ? 1 : unitsOf(d.usdePerCoinRaw, 18), quote_asset_per_coin: d.quoteAssetPerCoinRaw === null ? 1 : unitsOf(d.quoteAssetPerCoinRaw, 18),
      quote_usd: d.quoteUsdRaw === null || d.quoteUsdDecimals === null ? null : unitsOf(d.quoteUsdRaw, d.quoteUsdDecimals),
      usde_usd_sell_1unit: q.sell, usde_usd_buy_1unit: q.buy, usde_usd_mid: usdeUsdMid, dx_raw: dx, dy_raw: dy, avg_usd_per_usde: avg, slippage_bps_vs_mid: slip,
    };
  });
}

/** The selected pool with the most USD out for DEEPEST_POOL_SIZE_USD at the first grid block (only pools with a USD feed). */
export function deepestPool(ctx: DepthContext, points: readonly DepthPoint[], firstBlock: number): string | null {
  let best: { pool: string; usd: number } | null = null;
  for (const d of points.filter((x) => x.block === firstBlock)) {
    const p = ctx.pools.find((x) => x.pool === d.pool)!;
    const s = d.sizes.find((x) => x.sizeUsd === DEEPEST_POOL_SIZE_USD);
    if (!s || s.dyRaw === null) continue;
    const usd = quoteToUsd(ctx, p, d, s.dyRaw);
    if (usd !== null && (!best || usd > best.usd)) best = { pool: d.pool, usd };
  }
  return best?.pool ?? null;
}

export const USDE_PRICE_PATH_COLUMNS = [
  'block', 'ts', 'grid_kind', 'tick_ts', 'deepest_pool', 'usde_usd_deepest', 'kit_pool', 'usde_usdc_kit_1unit', 'usde_usd_kit',
  'membrane_app_minute_ts', 'membrane_app_usde_onchain', 'kit_minus_membrane_app', 'chainlink_usde_usd',
] as const;

export function pricePathRows(o: {
  ctx: DepthContext; points: readonly DepthPoint[]; grid: readonly GridPoint[]; deepest: string | null;
  usdeFeed: ReadonlyMap<number, number | null>; membraneApp: { startTs: number; step: number; values: readonly (number | null)[] } | null;
}): ChainRow[] {
  const at = new Map(o.points.map((d) => [`${d.pool}:${d.block}`, d]));
  const kit = o.ctx.pools.find((p) => p.pool === KIT_CURVE_USDE_USDC)!;
  return o.grid.map((g) => {
    const dd = o.deepest ? at.get(`${o.deepest}:${g.block}`) ?? null : null;
    const pd = o.deepest ? o.ctx.pools.find((p) => p.pool === o.deepest)! : null;
    const kd = at.get(`${kit.pool}:${g.block}`) ?? null;
    const deepUsd = dd && pd ? usdeUsdQuotes(o.ctx, pd, dd).mid : null;
    const kit1 = kd && kd.dyUnitSell !== null ? unitsOf(kd.dyUnitSell, kit.decimals[kit.q!]!) : null;
    const kitUsd = kd && kd.dyUnitSell !== null ? quoteToUsd(o.ctx, kit, kd, kd.dyUnitSell) : null;
    // membrane-app's usdeOnchain[m] is the quote at the END of minute m (it equals this pool's 1-USDe get_dy at the last block
    // with ts ≤ startTs + 60·(m + 1) on every 1-minute tick of this grid), so the tick at T compares with minute T − 60
    const m = o.membraneApp && g.tick_ts !== null ? Math.round((g.tick_ts - o.membraneApp.step - o.membraneApp.startTs) / o.membraneApp.step) : null;
    const ma = m !== null && m >= 0 && m < o.membraneApp!.values.length ? o.membraneApp!.values[m] ?? null : null;
    return {
      block: g.block, ts: g.ts, grid_kind: g.kind, tick_ts: g.tick_ts, deepest_pool: o.deepest,
      usde_usd_deepest: deepUsd !== null && Number.isFinite(deepUsd) ? deepUsd : null, kit_pool: kit.pool, usde_usdc_kit_1unit: kit1, usde_usd_kit: kitUsd,
      membrane_app_minute_ts: m !== null && o.membraneApp ? o.membraneApp.startTs + m * o.membraneApp.step : null,
      membrane_app_usde_onchain: ma, kit_minus_membrane_app: ma !== null && kit1 !== null ? kit1 - ma : null,
      chainlink_usde_usd: o.usdeFeed.get(g.block) ?? null,
    };
  });
}

/** CHAINLINK_PROXIES verified by description() and decimals() at `block`. */
export async function feedProxies(c: RpcClient, block: number): Promise<{ map: Map<string, { proxy: string; decimals: number }>; checks: ContractCheck[] }> {
  const checks = await verifyContracts(c, CHAINLINK_PROXIES.map((f) => ({
    address: f.proxy, identity: { sig: E1_FN.description.sig, returns: ['string'] },
    expect: (v: unknown[]) => (String(v[0]) === f.description ? true : `description "${v[0]}" ≠ "${f.description}"`),
  })), block);
  const bad = checks.find((k) => !k.ok);
  if (bad) throw new Error(`pull e1: Chainlink proxy check failed for ${bad.address}: ${bad.reason}`);
  const d = await callAt(c, CHAINLINK_PROXIES.map((f): PinnedCall => ({ to: f.proxy, sig: 'decimals()', returns: ['uint8'], block })));
  return { map: new Map(CHAINLINK_PROXIES.map((f, i) => { const x = d[i]!; if (!x.ok) throw new Error(`pull e1: decimals() of ${f.proxy}`); return [f.key, { proxy: f.proxy, decimals: Number(x.values[0] as bigint) }]; })), checks };
}

// ---------------------------------------------------------------------------------------------------------------
// Trades (spec §8.1 (c) "USDe trades"; §11 step 2: "AMM and DEX: every swap in [b0, b_end] replays exactly")
// ---------------------------------------------------------------------------------------------------------------

const EP = (type: string, name: string, indexed = false): EventParam => ({ type, name, indexed });
/** CURVE CurveStableSwapNG.vy TokenExchange. */
export const TOKEN_EXCHANGE_PARAMS: readonly EventParam[] = [EP('address', 'buyer', true), EP('int128', 'sold_id'), EP('uint256', 'tokens_sold'), EP('int128', 'bought_id'), EP('uint256', 'tokens_bought')];

export const CURVE_TRADE_COLUMNS = [
  'pool', 'block', 'log_index', 'ts', 'tx_index', 'tx_hash', 'buyer_hash', 'sold_symbol', 'sold_units', 'bought_symbol', 'bought_units', 'usde_side', 'price_quote_per_usde_coin',
] as const;

/** Every TokenExchange of the selected pools in [from, to], decoded; price = quote units per USDe-family coin unit of the trade. */
export async function pullTrades(c: RpcClient, pools: readonly CurvePool[], tokens: ReadonlyMap<string, TokenMeta>, from: number, to: number, ts: (b: number) => number | undefined, hash: (a: string) => string): Promise<{ rows: ChainRow[]; blocks: number[] }> {
  const sel = pools.filter((p) => p.included);
  if (sel.length === 0) return { rows: [], blocks: [] };
  const logs = await getLogs(c, { address: sel.map((p) => p.pool), topics: [E1_EV.curveTokenExchange.hash], fromBlock: from, toBlock: to });
  const at = new Map(sel.map((p) => [p.pool, p]));
  const blocks = [...new Set(logs.map((l) => hexToNumber(l.blockNumber)))];
  const rows = logs.filter((l) => !l.removed).map((l): ChainRow => {
    const p = at.get(l.address.toLowerCase())!;
    const d = decodeLog('TokenExchange', TOKEN_EXCHANGE_PARAMS, l);
    const si = Number(d.sold_id as bigint);
    const bi = Number(d.bought_id as bigint);
    const sold = unitsOf(d.tokens_sold as bigint, p.decimals[si]!);
    const bought = unitsOf(d.tokens_bought as bigint, p.decimals[bi]!);
    const side = si === p.u ? 'sell_usde' : bi === p.u ? 'buy_usde' : 'other';
    const b = hexToNumber(l.blockNumber);
    return {
      pool: p.pool, block: b, log_index: hexToNumber(l.logIndex), ts: ts(b) ?? null, tx_index: hexToNumber(l.transactionIndex), tx_hash: l.transactionHash.toLowerCase(),
      buyer_hash: hash(String(d.buyer)), sold_symbol: tokens.get(p.coins[si]!)!.symbol, sold_units: sold, bought_symbol: tokens.get(p.coins[bi]!)!.symbol, bought_units: bought,
      usde_side: side, price_quote_per_usde_coin: side === 'sell_usde' ? (sold > 0 ? bought / sold : null) : side === 'buy_usde' ? (bought > 0 ? sold / bought : null) : null,
    };
  });
  return { rows, blocks };
}
