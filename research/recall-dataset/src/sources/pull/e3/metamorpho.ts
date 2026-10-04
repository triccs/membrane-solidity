// E3's CuratorVault venue (spec §5 E3 address kit "To resolve: the largest MetaMorpho USDC vault at the start block";
// §6.2 "Vault, queue walk": capacity = Σ over the withdraw queue of min(vault supply_i, market available_i)). Reads come
// from pull/metamorpho.ts (readMetaMorphoVault: per-market supply at the market's stored totals, not accrued since
// market.lastUpdate; the gap is reported as accrual_gap_raw).

import type { RpcClient } from '../../rpc.ts';
import { largestMetaMorphoVaults, readMetaMorphoVault, type MetaMorphoVaultState, type RankedVault } from '../metamorpho.ts';
import { FN } from '../selectors.ts';
import { callAt, mapLimit, mustAt, scaled } from './calls.ts';

/** Vaults kept in the ranking table (a choice; the largest is the venue). */
export const E3_MM_RANKING_LIMIT = 10;
/**
 * Share price resolution: convertToAssets(10^(vaultDecimals + SHARE_PRICE_EXTRA_DECIMALS)) / 10^(assetDecimals + extra).
 * One share of a USDC vault converts to a 6-decimal amount (1e-6 resolution, coarser than an hour of yield), so the
 * probe converts 1e12 shares. A choice of resolution only; convertToAssets is the contract's own rounding.
 */
export const SHARE_PRICE_EXTRA_DECIMALS = 12;

/** Concurrent per-block vault reads (each is three batched rounds). A choice for politeness. */
export const E3_MM_CONCURRENCY = 6;

export interface MarketWithdrawable { id: string; withdrawIndex: number; supplyAssets: bigint; liquidity: bigint; withdrawable: bigint }

/** §6.2 queue walk at the stored market totals: per market min(supplyAssets, max(0, totalSupply − totalBorrow)). */
export function queueWalk(s: MetaMorphoVaultState): { total: bigint; markets: MarketWithdrawable[] } {
  const markets = s.markets.map((m) => {
    const liq = m.marketTotalSupplyAssets > m.marketTotalBorrowAssets ? m.marketTotalSupplyAssets - m.marketTotalBorrowAssets : 0n;
    return { id: m.id, withdrawIndex: m.withdrawIndex, supplyAssets: m.supplyAssets, liquidity: liq, withdrawable: m.supplyAssets < liq ? m.supplyAssets : liq };
  });
  return { total: markets.reduce((t, m) => t + m.withdrawable, 0n), markets };
}

export interface E3MetaMorphoResult {
  ranking: RankedVault[]; scanned: number; rankingLabels: string[];
  vault: string; start: MetaMorphoVaultState;
  hourly: Record<string, unknown>[]; marketsHourly: Record<string, unknown>[]; startMarkets: Record<string, unknown>[];
}

export async function pullE3MetaMorpho(c: RpcClient, o: { asset: string; startBlock: number; blocks: readonly number[]; ts: ReadonlyMap<number, number>; log?: (m: string) => void }): Promise<E3MetaMorphoResult> {
  const rk = await largestMetaMorphoVaults(c, o.asset, o.startBlock, E3_MM_RANKING_LIMIT);
  const top = rk.ranked[0];
  if (!top) throw new Error('e3 metamorpho: no vault ranked');
  const start = await readMetaMorphoVault(c, top.vault, o.startBlock);
  const blocks = [...new Set([...o.blocks, o.startBlock])].sort((a, b) => a - b);
  let done = 0;
  const states = await mapLimit(blocks, E3_MM_CONCURRENCY, async (b) => {
    const s = await readMetaMorphoVault(c, top.vault, b);
    if (++done % 100 === 0) o.log?.(`e3 metamorpho: ${done}/${blocks.length} blocks`);
    return s;
  });
  const probe = 10n ** BigInt(start.vaultDecimals + SHARE_PRICE_EXTRA_DECIMALS);
  const px = await callAt(c, blocks.map((b) => ({ to: top.vault, sig: FN.convertToAssets.sig, args: [probe], returns: ['uint256'], block: b })));
  const hourly: Record<string, unknown>[] = [];
  const marketsHourly: Record<string, unknown>[] = [];
  blocks.forEach((b, i) => {
    const s = states[i]!;
    const t = o.ts.get(b);
    if (t === undefined) throw new Error(`e3 metamorpho: no timestamp for ${b}`);
    const qw = queueWalk(s);
    const sharePx = mustAt(px[i]!, `convertToAssets at ${b}`)[0] as bigint;
    hourly.push({
      vault: s.vault, block: b, ts: t, version: s.version, asset_decimals: s.assetDecimals, vault_decimals: s.vaultDecimals,
      total_assets_raw: s.totalAssets, total_supply_raw: s.totalSupply, lost_assets_raw: s.lostAssets,
      share_price_probe_shares_raw: probe, share_price_assets_raw: sharePx, share_price: scaled(sharePx, s.assetDecimals + SHARE_PRICE_EXTRA_DECIMALS),
      total_assets: scaled(s.totalAssets, s.assetDecimals), idle_assets_raw: s.idleAssets, market_assets_raw: s.marketAssets,
      asset_balance_raw: s.assetBalance, accrual_gap_raw: s.accrualGap, queue_walk_available_raw: qw.total,
      queue_walk_available: scaled(qw.total, s.assetDecimals), withdraw_queue_length: s.withdrawQueue.length, supply_queue_length: s.supplyQueue.length,
    });
    for (const m of s.markets) {
      const w = qw.markets.find((x) => x.id === m.id)!;
      marketsHourly.push({
        vault: s.vault, block: b, ts: t, market_id: m.id, withdraw_index: m.withdrawIndex, supply_index: m.supplyIndex, cap_raw: m.cap, enabled: m.enabled,
        idle_market: m.idle, supply_shares_raw: m.supplyShares, supply_assets_raw: m.supplyAssets, market_supply_raw: m.marketTotalSupplyAssets,
        market_borrow_raw: m.marketTotalBorrowAssets, market_liquidity_raw: w.liquidity, withdrawable_raw: w.withdrawable, market_last_update: m.marketLastUpdate,
      });
    }
  });
  const startMarkets = start.markets.map((m) => ({
    vault: start.vault, block: o.startBlock, market_id: m.id, withdraw_index: m.withdrawIndex, supply_index: m.supplyIndex, cap_raw: m.cap,
    enabled: m.enabled, removable_at: m.removableAt, idle_market: m.idle, supply_shares_raw: m.supplyShares, supply_assets_raw: m.supplyAssets,
    supply_assets: scaled(m.supplyAssets, start.assetDecimals), market_supply_raw: m.marketTotalSupplyAssets, market_borrow_raw: m.marketTotalBorrowAssets,
    market_last_update: m.marketLastUpdate, loan_token: m.params.loanToken, collateral_token: m.params.collateralToken, oracle: m.params.oracle,
    irm: m.params.irm, lltv_wad: m.params.lltv,
  }));
  return { ranking: rk.ranked, scanned: rk.scanned, rankingLabels: rk.labels, vault: top.vault, start, hourly, marketsHourly, startMarkets };
}
