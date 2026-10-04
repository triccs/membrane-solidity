// E4 Pendle pulls (spec §6.2 "Pendle PT" row and closed form, §11 step 2 swap replay, §11 step 4 oracles):
//   pendle_market        one row: tokens, decimals (on chain), expiry, factory, creation log (scalarRoot, initialAnchor,
//                        lnFeeRateRoot), the router's fee override, the SY's asset.
//   pendle_state         readState(router) / _storage() / observe() 900 s and 3,600 s TWAPs / SY.exchangeRate / YT.pyIndexCurrent
//                        at every market_state block (replaces the offline release's "held after t0 + 51 min" proxy).
//   pendle_swaps         every Swap, Mint and Burn of the market in [t0 − 7,200, t0 + 7,200], with tx index and reserve deltas.
//   pendle_implied_rate  every UpdateImpliedRate since the market's creation to the end of the grid (the capped-discount cap's
//                        calm history, spec §11 step 4 (3)).
// Units: PT has the SY asset's decimals; asset per SY = index · 10^syDec / 1e18 / 10^assetDec (wamia@f54a161:src/pricing/units.ts:13-16).

import type { ChainRow } from '../../chainStore.ts';
import { getBlockTimestamps, type RpcClient } from '../../rpc.ts';
import { units } from '../common.ts';
import {
  decodePendleFullState, impliedApy, PENDLE_EXTRA_FN, PENDLE_TWAP_WINDOWS_S, ptPriceFromLnRate, pullPendleImpliedRateHistory,
  pullPendleMarketLogs, PT_ASSET_USD, SECONDS_PER_YEAR, MARKET_STATE_TUPLE, type PendleFullState,
} from '../pendle.ts';
import { FN } from '../selectors.ts';
import { callPerBlock } from './calls.ts';
import { E4_FLOW_WINDOW, E4_VENUE_IDS } from './config.ts';
import type { E4Context } from './context.ts';
import type { GridPoint } from './blocks.ts';
import type { Hasher } from './morphoE4.ts';
import type { TypedCall } from '../common.ts';

export function pendleCalls(ctx: E4Context): TypedCall[] {
  const p = ctx.pendle;
  return [
    { to: p.market, sig: FN.pendleReadState.sig, args: [p.router], returns: [MARKET_STATE_TUPLE] },
    { to: p.market, sig: FN.pendleStorage.sig, returns: ['int128', 'int128', 'uint96', 'uint16', 'uint16', 'uint16'] },
    { to: p.sy, sig: FN.syExchangeRate.sig, returns: ['uint256'] },
    { to: p.yt, sig: PENDLE_EXTRA_FN.ytPyIndexCurrent.sig, returns: ['uint256'] },
    { to: p.yt, sig: PENDLE_EXTRA_FN.ytPyIndexStored.sig, returns: ['uint256'] },
    ...PENDLE_TWAP_WINDOWS_S.map((w) => ({ to: p.market, sig: FN.pendleObserve.sig, args: [[BigInt(w), 0n]], returns: ['uint216[]'] })),
  ];
}

export async function pullPendleSeries(c: RpcClient, ctx: E4Context, blocks: readonly number[], log?: (m: string) => void): Promise<PendleFullState[]> {
  return callPerBlock(c, blocks, () => pendleCalls(ctx), (b, res) => decodePendleFullState(b, res, PENDLE_TWAP_WINDOWS_S),
    (d, t) => log?.(`e4 pendle_state: ${d}/${t} calls`));
}

/** Asset units per SY unit for an index (exchangeRate or pyIndex), raw → float. */
export function assetPerSy(index: bigint, syDecimals: number, assetDecimals: number): number {
  return (Number(index) * 10 ** syDecimals) / 1e18 / 10 ** assetDecimals;
}

export const PENDLE_STATE_COLUMNS = [
  'venue_id', 'block', 'ts', 'tx_index_range', 'supply', 'borrow', 'available_liq', 'underlying_balance', 'deficit', 'utilization',
  'supply_rate', 'borrow_rate', 'optimal_usage_ratio', 'paused', 'frozen', 'active', 'borrowing_enabled', 'accrued_to_treasury',
  'supply_cap', 'borrow_cap', 'queue_depth', 'cooldown_s', 'ln_implied_rate', 'mid_px_usd', 'nav_px_usd', 'depth_curve', 'cdt_buffer',
  'usdc_idle', 'proxy', 'proxy_err_usd',
  'cadence', 'hour', 'total_pt_raw', 'total_sy_raw', 'total_lp_raw', 'scalar_root', 'expiry', 'ln_fee_rate_root', 'reserve_fee_percent',
  'last_ln_implied_rate_raw', 'observation_index', 'observation_cardinality', 'observation_cardinality_next', 'ln_twap_900_raw',
  'ln_twap_3600_raw', 'implied_apy', 'implied_apy_twap900', 'implied_apy_twap3600', 'pt_px_spot', 'pt_px_twap900', 'pt_px_twap3600',
  'sy_exchange_rate_raw', 'py_index_current_raw', 'py_index_stored_raw', 'asset_per_sy', 'total_pt_units', 'total_sy_asset_units',
  'pt_proportion', 'tau_years',
] as const;

export function pendleStateRows(ctx: E4Context, s: readonly PendleFullState[], ts: ReadonlyMap<number, number>, grid: ReadonlyMap<number, GridPoint>): ChainRow[] {
  const p = ctx.pendle;
  return s.map((x) => {
    const t = ts.get(x.block);
    if (t === undefined) throw new Error(`pull e4: no timestamp for block ${x.block}`);
    const expiry = Number(x.state.expiry);
    const tw900 = x.lnRateTwap['900'] ?? null;
    const tw3600 = x.lnRateTwap['3600'] ?? null;
    const index = x.pyIndexCurrent ?? x.syExchangeRate;
    const aps = index === null ? null : assetPerSy(index, p.syDecimals, p.syAsset.decimals);
    const ptUnits = units(x.state.totalPt, p.ptDecimals);
    const syAsset = aps === null ? null : units(x.state.totalSy, p.syDecimals) * aps;
    const spot = ptPriceFromLnRate(x.storage.lastLnImpliedRate, t, expiry);
    return {
      venue_id: E4_VENUE_IDS.pendle, block: x.block, ts: t, tx_index_range: null, supply: null, borrow: null, available_liq: null,
      underlying_balance: null, deficit: null, utilization: null, supply_rate: null, borrow_rate: null, optimal_usage_ratio: null,
      paused: null, frozen: null, active: null, borrowing_enabled: null, accrued_to_treasury: null, supply_cap: null, borrow_cap: null,
      queue_depth: null, cooldown_s: null, ln_implied_rate: Number(x.storage.lastLnImpliedRate) / 1e18, mid_px_usd: spot * PT_ASSET_USD,
      nav_px_usd: null, depth_curve: null, cdt_buffer: null, usdc_idle: null, proxy: 'none', proxy_err_usd: null,
      cadence: grid.get(x.block)?.cadence ?? null, hour: grid.get(x.block)?.hour ?? null,
      total_pt_raw: x.state.totalPt, total_sy_raw: x.state.totalSy, total_lp_raw: x.state.totalLp, scalar_root: x.state.scalarRoot,
      expiry, ln_fee_rate_root: x.state.lnFeeRateRoot, reserve_fee_percent: Number(x.state.reserveFeePercent),
      last_ln_implied_rate_raw: x.storage.lastLnImpliedRate, observation_index: x.storage.observationIndex,
      observation_cardinality: x.storage.observationCardinality, observation_cardinality_next: x.storage.observationCardinalityNext,
      ln_twap_900_raw: tw900, ln_twap_3600_raw: tw3600, implied_apy: impliedApy(x.storage.lastLnImpliedRate),
      implied_apy_twap900: tw900 === null ? null : impliedApy(tw900), implied_apy_twap3600: tw3600 === null ? null : impliedApy(tw3600),
      pt_px_spot: spot, pt_px_twap900: tw900 === null ? null : ptPriceFromLnRate(tw900, t, expiry),
      pt_px_twap3600: tw3600 === null ? null : ptPriceFromLnRate(tw3600, t, expiry),
      sy_exchange_rate_raw: x.syExchangeRate, py_index_current_raw: x.pyIndexCurrent, py_index_stored_raw: x.pyIndexStored, asset_per_sy: aps,
      total_pt_units: ptUnits, total_sy_asset_units: syAsset, pt_proportion: syAsset === null ? null : ptUnits / (ptUnits + syAsset),
      tau_years: Math.max(0, expiry - t) / SECONDS_PER_YEAR,
    };
  });
}

export const PENDLE_SWAP_COLUMNS = [
  'block', 'ts', 'tx_index', 'log_index', 'tx_hash', 'kind', 'addr1_hash', 'addr2_hash', 'pt_to_market_raw', 'sy_to_market_raw',
  'net_pt_out_raw', 'net_sy_out_raw', 'net_sy_fee_raw', 'net_sy_to_reserve_raw', 'net_lp_raw', 'pt_to_market_units', 'sy_to_market_units',
] as const;

export async function pullPendleSwapRows(c: RpcClient, ctx: E4Context, hash: Hasher): Promise<{ rows: ChainRow[]; window: { from: number; to: number } }> {
  const from = ctx.t0 - E4_FLOW_WINDOW.before;
  const to = ctx.t0 + E4_FLOW_WINDOW.after;
  const logs = await pullPendleMarketLogs(c, ctx.pendle.market, from, to);
  const blocks = [...new Set(logs.map((l) => l.block))];
  const ts = blocks.length ? await getBlockTimestamps(c, blocks) : new Map<number, number>();
  const p = ctx.pendle;
  return {
    window: { from, to },
    rows: logs.map((l) => ({
      block: l.block, ts: ts.get(l.block)!, tx_index: l.txIndex, log_index: l.logIndex, tx_hash: l.txHash, kind: l.kind,
      addr1_hash: hash(l.addr1), addr2_hash: l.addr2 === null ? null : hash(l.addr2), pt_to_market_raw: l.ptToMarket, sy_to_market_raw: l.syToMarket,
      net_pt_out_raw: l.netPtOut, net_sy_out_raw: l.netSyOut, net_sy_fee_raw: l.netSyFee, net_sy_to_reserve_raw: l.netSyToReserve, net_lp_raw: l.netLp,
      pt_to_market_units: units(l.ptToMarket, p.ptDecimals), sy_to_market_units: units(l.syToMarket, p.syDecimals),
    })),
  };
}

export const IMPLIED_RATE_COLUMNS = ['block', 'log_index', 'ts', 'ln_rate_raw', 'implied_apy'] as const;

export async function pullImpliedRateRows(c: RpcClient, ctx: E4Context, toBlock: number): Promise<ChainRow[]> {
  const ups = await pullPendleImpliedRateHistory(c, ctx.pendle.market, ctx.pendle.deployBlock, toBlock);
  return ups.map((u) => ({ block: u.block, log_index: u.logIndex, ts: u.ts, ln_rate_raw: u.lnRateWad, implied_apy: u.impliedYield }));
}

export const PENDLE_MARKET_COLUMNS = [
  'venue_id', 'market', 'factory', 'version', 'router', 'sy', 'pt', 'yt', 'expiry', 'expiry_iso', 'sy_decimals', 'pt_decimals', 'yt_decimals',
  'sy_asset_type', 'sy_asset', 'sy_asset_decimals', 'sy_yield_token', 'deploy_block', 'creation_tx', 'scalar_root', 'initial_anchor',
  'ln_fee_rate_root_creation', 'ln_fee_rate_root_non_override', 'ln_fee_rate_root_router', 'reserve_fee_percent', 'treasury',
] as const;

export function pendleMarketRow(ctx: E4Context): ChainRow {
  const p = ctx.pendle;
  return {
    venue_id: E4_VENUE_IDS.pendle, market: p.market, factory: p.factory, version: p.version, router: p.router, sy: p.sy, pt: p.pt, yt: p.yt,
    expiry: Number(p.expiry), expiry_iso: new Date(Number(p.expiry) * 1000).toISOString(), sy_decimals: p.syDecimals, pt_decimals: p.ptDecimals,
    yt_decimals: p.ytDecimals, sy_asset_type: p.syAsset.type, sy_asset: p.syAsset.address, sy_asset_decimals: p.syAsset.decimals,
    sy_yield_token: p.syYieldToken, deploy_block: p.deployBlock, creation_tx: p.creation.txHash, scalar_root: p.creation.scalarRoot,
    initial_anchor: p.creation.initialAnchor, ln_fee_rate_root_creation: p.creation.lnFeeRateRoot, ln_fee_rate_root_non_override: p.nonOverrideLnFeeRateRoot,
    ln_fee_rate_root_router: p.routerLnFeeRateRoot, reserve_fee_percent: Number(p.reserveFeePercent), treasury: p.treasury,
  };
}
