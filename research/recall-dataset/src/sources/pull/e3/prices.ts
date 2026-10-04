// E3 underlying prices for the Membrane oracle (spec §8.2 "Membrane oracle for non-PT collateral (P0 proxy): price =
// convertToAssets(1e18) of the collateral token × the 3,600 s time-weighted mean USD price of its underlying on its
// deepest Curve or Uniswap pool at each block (oracle_id = membrane_core, proxy = bound_best)").
//
//   underlying_prices  one row per sample block over [start − pad, end + pad] (the reserve_state USDC grid, every 25 blocks):
//                      the deepest Curve USDe pool's 1-unit sell and buy quotes and their geometric mean (the pool mid, the
//                      fee cancels: e1/curveE1.ts USDE_MID_RULE), its price_oracle(0) EMA for reference, and the
//                      ERC-4626 rates of the USD-yielding vault collateral (sUSDe → USDe, syrupUSDT → USDT, sDAI → DAI).
// The build (replay/e3.ts) turns the mid samples into the 3,600 s TWAP and the vault rates into NAV marks.
//
// Pool choice (E3_UNDERLYING_POOL_RULE): among the Curve MetaRegistry's two-coin USDe pools at the start block whose other
// coin is a direct USD exit (USDC or USDT, e1/config.ts CURVE_DIRECT_QUOTES), the one paying the most quote for a
// DEEPEST_POOL_SIZE_USD (1M) USDe sale at the start block. The quote coin is valued at STABLE_ASSET_USD (1; assumption).
// Uniswap pools and pools quoted in FRAX / crvUSD / GHO (which would need their own USD price) are not considered.
// CURVE = curvefi/stableswap-ng@911b5b45e4:contracts/main/CurveStableSwapNG.vy (get_dy :1702, price_oracle :1445).

import type { RpcClient } from '../../rpc.ts';
import { verifyContracts, type ContractCheck } from '../common.ts';
import { FN } from '../selectors.ts';
import { CURVE_DIRECT_QUOTES, CURVE_METAREGISTRY, DEEPEST_POOL_SIZE_USD } from '../e1/config.ts';
import { E1_FN } from '../e1/selectors.ts';
import { callAt, mustAt, scaled, type PinnedCall } from './calls.ts';
import { E3_KIT } from './constants.ts';
import { E3_FN } from './selectors.ts';

/** The pool-choice rule (recorded in the table labels). */
export const E3_UNDERLYING_POOL_RULE = 'deepest two-coin Curve USDe pool quoted in USDC or USDT (most quote out for a $1M USDe sale at the start block)' as const;
/** Sample grid step (blocks): the reserve_state USDC grid (constants.ts E3_USDC_GRID_STEP_BLOCKS), ~5 min. */
export const UNDERLYING_SAMPLE_NOTE = 'every E3_USDC_GRID_STEP_BLOCKS (25) blocks, aligned on the start block' as const;

export interface UnderlyingPool { pool: string; usdeIndex: number; quoteIndex: number; quote: string; quoteSymbol: string; usdeDecimals: number; quoteDecimals: number; quoteOutFor1m: bigint }
export interface VaultRef { symbol: string; vault: string; asset: string; assetSymbol: string; decimals: number; assetDecimals: number }

/** Candidate pools from the MetaRegistry and the deepest one at `block` (see the header rule). */
export async function chooseUnderlyingPool(c: RpcClient, block: number): Promise<{ chosen: UnderlyingPool; candidates: UnderlyingPool[]; checks: ContractCheck[] }> {
  const usde = E3_KIT.usde;
  const quotes = [...CURVE_DIRECT_QUOTES];
  const found = await callAt(c, quotes.map((q): PinnedCall => ({ to: CURVE_METAREGISTRY, sig: E1_FN.mrFindPools.sig, args: [usde, q], returns: ['address[]'], block })));
  const pairs: { pool: string; quote: string }[] = [];
  found.forEach((r, i) => { if (r.ok) for (const p of r.values[0] as string[]) pairs.push({ pool: p.toLowerCase(), quote: quotes[i]!.toLowerCase() }); });
  if (pairs.length === 0) throw new Error(`e3 prices: the Curve MetaRegistry lists no USDe/USDC or USDe/USDT pool at ${block}`);
  const info = await callAt(c, pairs.flatMap((p): PinnedCall[] => [
    { to: CURVE_METAREGISTRY, sig: E1_FN.mrGetCoins.sig, args: [p.pool], returns: ['address[8]'], block },
    { to: CURVE_METAREGISTRY, sig: E1_FN.mrGetDecimals.sig, args: [p.pool], returns: ['uint256[8]'], block },
  ]));
  const cands: Omit<UnderlyingPool, 'quoteOutFor1m'>[] = [];
  pairs.forEach((p, i) => {
    const coins = (mustAt(info[2 * i]!, `get_coins(${p.pool})`)[0] as string[]).map((x) => x.toLowerCase()).filter((x) => !/^0x0{40}$/.test(x));
    const decs = (mustAt(info[2 * i + 1]!, `get_decimals(${p.pool})`)[0] as bigint[]).map(Number);
    if (coins.length !== 2) return;
    const u = coins.indexOf(usde);
    const q = coins.indexOf(p.quote);
    if (u < 0 || q < 0) return;
    cands.push({ pool: p.pool, usdeIndex: u, quoteIndex: q, quote: p.quote, quoteSymbol: '', usdeDecimals: decs[u]!, quoteDecimals: decs[q]! });
  });
  const syms = await callAt(c, cands.map((x): PinnedCall => ({ to: x.quote, sig: E3_FN.symbol.sig, returns: ['string'], block })));
  const dyAll = await callAt(c, cands.map((x): PinnedCall => ({
    to: x.pool, sig: FN.curveGetDy.sig, args: [BigInt(x.usdeIndex), BigInt(x.quoteIndex), BigInt(DEEPEST_POOL_SIZE_USD) * 10n ** BigInt(x.usdeDecimals)], returns: ['uint256'], block,
  })));
  const scored: UnderlyingPool[] = [];
  cands.forEach((x, i) => {
    const d = dyAll[i]!;
    if (!d.ok) return; // an empty or broken pool cannot quote $1M: not a candidate
    scored.push({ ...x, quoteSymbol: String(mustAt(syms[i]!, `symbol(${x.quote})`)[0]), quoteOutFor1m: d.values[0] as bigint });
  });
  if (scored.length === 0) throw new Error(`e3 prices: no candidate pool quotes a $1M USDe sale at ${block}`);
  // quote units compared at their own decimals (both quotes are 6-dp USD stables; normalized anyway)
  const norm = (p: UnderlyingPool) => scaled(p.quoteOutFor1m, p.quoteDecimals);
  scored.sort((a, b) => norm(b) - norm(a) || (a.pool < b.pool ? -1 : 1));
  const chosen = scored[0]!;
  const checks = await verifyContracts(c, [{
    address: chosen.pool, identity: { sig: E1_FN.curveCoins.sig, args: [BigInt(chosen.usdeIndex)], returns: ['address'] },
    expect: (v: unknown[]) => (String(v[0]).toLowerCase() === usde ? true : `coins(${chosen.usdeIndex}) ${String(v[0])} is not USDe`),
  }], block);
  if (checks.some((k) => !k.ok)) throw new Error(`e3 prices: pool check failed for ${chosen.pool}`);
  return { chosen, candidates: scored, checks };
}

/** The vault collateral whose ERC-4626 rate the replay needs, verified on chain (asset() and decimals at `block`). */
export async function vaultRefs(c: RpcClient, wanted: readonly { symbol: string; vault: string }[], block: number): Promise<{ refs: VaultRef[]; checks: ContractCheck[] }> {
  const r = await callAt(c, wanted.flatMap((w): PinnedCall[] => [
    { to: w.vault, sig: E3_FN.asset.sig, returns: ['address'], block },
    { to: w.vault, sig: FN.decimals.sig, returns: ['uint8'], block },
    { to: w.vault, sig: E3_FN.symbol.sig, returns: ['string'], block },
  ]));
  const assets = wanted.map((w, i) => (mustAt(r[3 * i]!, `${w.symbol}.asset()`)[0] as string).toLowerCase());
  const a = await callAt(c, assets.flatMap((x): PinnedCall[] => [
    { to: x, sig: FN.decimals.sig, returns: ['uint8'], block },
    { to: x, sig: E3_FN.symbol.sig, returns: ['string'], block },
  ]));
  const refs = wanted.map((w, i): VaultRef => {
    const sym = String(mustAt(r[3 * i + 2]!, `${w.symbol}.symbol()`)[0]);
    if (sym !== w.symbol) throw new Error(`e3 prices: ${w.vault}.symbol() = ${sym}, expected ${w.symbol}`);
    return {
      symbol: w.symbol, vault: w.vault.toLowerCase(), asset: assets[i]!, assetSymbol: String(mustAt(a[2 * i + 1]!, `asset symbol of ${w.symbol}`)[0]),
      decimals: Number(mustAt(r[3 * i + 1]!, `${w.symbol}.decimals()`)[0] as bigint), assetDecimals: Number(mustAt(a[2 * i]!, `asset decimals of ${w.symbol}`)[0] as bigint),
    };
  });
  const checks = await verifyContracts(c, refs.map((x) => ({
    address: x.vault, identity: { sig: E3_FN.asset.sig, returns: ['address'] },
    expect: (v: unknown[]) => (String(v[0]).toLowerCase() === x.asset ? true : `asset() ${String(v[0])}`),
  })), block);
  if (checks.some((k) => !k.ok)) throw new Error('e3 prices: a vault identity check failed');
  return { refs, checks };
}

export const UNDERLYING_PRICE_COLUMNS = [
  'block', 'ts', 'pool', 'quote_symbol', 'dy_unit_sell_raw', 'dy_unit_buy_raw', 'price_oracle0_raw', 'usde_usd_sell_1unit', 'usde_usd_buy_1unit',
  'usde_usd_mid', 'vault_rates_raw', 'vault_rates',
] as const;

/** Every sample block: the pool's 1-unit quotes both ways and price_oracle(0), and each vault's convertToAssets(1 share). */
export async function pullUnderlyingPrices(c: RpcClient, o: {
  pool: UnderlyingPool; vaults: readonly VaultRef[]; blocks: readonly number[]; ts: ReadonlyMap<number, number>; quoteUsd: number;
  log?: (m: string) => void;
}): Promise<Record<string, unknown>[]> {
  const p = o.pool;
  const U = BigInt(p.usdeIndex);
  const Q = BigInt(p.quoteIndex);
  const per = 3 + o.vaults.length;
  const calls: PinnedCall[] = o.blocks.flatMap((b): PinnedCall[] => [
    { to: p.pool, sig: FN.curveGetDy.sig, args: [U, Q, 10n ** BigInt(p.usdeDecimals)], returns: ['uint256'], block: b },
    { to: p.pool, sig: FN.curveGetDy.sig, args: [Q, U, 10n ** BigInt(p.quoteDecimals)], returns: ['uint256'], block: b },
    { to: p.pool, sig: FN.curvePriceOracle.sig, args: [0n], returns: ['uint256'], block: b },
    ...o.vaults.map((v): PinnedCall => ({ to: v.vault, sig: FN.convertToAssets.sig, args: [10n ** BigInt(v.decimals)], returns: ['uint256'], block: b })),
  ]);
  const r = await callAt(c, calls, { progress: (d, t) => o.log?.(`e3 prices: ${d}/${t} calls`) });
  return o.blocks.map((b, i) => {
    const k = i * per;
    const sell = mustAt(r[k]!, `get_dy sell at ${b}`)[0] as bigint;
    const buy = mustAt(r[k + 1]!, `get_dy buy at ${b}`)[0] as bigint;
    const po = r[k + 2]!.ok ? (r[k + 2] as { values: unknown[] }).values[0] as bigint : null;
    const sellUsd = scaled(sell, p.quoteDecimals) * o.quoteUsd;
    const usdeBought = scaled(buy, p.usdeDecimals);
    const buyUsd = usdeBought > 0 ? o.quoteUsd / usdeBought : null;
    const t = o.ts.get(b);
    if (t === undefined) throw new Error(`e3 prices: no timestamp for block ${b}`);
    const ratesRaw: Record<string, string> = {};
    const rates: Record<string, number> = {};
    o.vaults.forEach((v, j) => {
      const x = mustAt(r[k + 3 + j]!, `${v.symbol}.convertToAssets at ${b}`)[0] as bigint;
      ratesRaw[v.symbol] = x.toString();
      rates[v.symbol] = scaled(x, v.assetDecimals);
    });
    return {
      block: b, ts: t, pool: p.pool, quote_symbol: p.quoteSymbol, dy_unit_sell_raw: sell, dy_unit_buy_raw: buy, price_oracle0_raw: po,
      usde_usd_sell_1unit: sellUsd, usde_usd_buy_1unit: buyUsd, usde_usd_mid: buyUsd !== null && sellUsd > 0 ? Math.sqrt(sellUsd * buyUsd) : null,
      vault_rates_raw: ratesRaw, vault_rates: rates,
    };
  });
}
