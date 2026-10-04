// E4 MetaMorpho pulls (spec §5 E4 address kit "To resolve: every MetaMorpho vault whose withdrawQueue holds the USDC market id
// at t0"; §11 step 3: the DV sits on "the MetaMorpho vault with the largest supply in that market id at the start block";
// §6.2 "Vault, queue walk" and "Vault, adapters"):
//   metamorpho_vaults_t0      every MetaMorpho V1.0 / V1.1 vault whose withdraw queue holds either E4 market at t0, with its supply
//                             in that market, idle, totalAssets, full withdraw and supply queues, and the queue-walk liquidity.
//   market_suppliers_t0       every supplier of both markets at t0, classified on chain (MetaMorpho V1.0 / V1.1, Vault V2 adapter
//                             with its parent vault, other); Σ shares = totalSupplyShares checks the universe.
//   metamorpho_largest_state  the largest vault of each market (by supply in that market at t0) at every grid block of the first
//                             2 h (and the hour before): totals, share price, per-queue-market supply and market liquidity, and the
//                             queue walk Σ min(supply_i, available_i) (§6.2 capacity model).
// Readers: pull/metamorpho.ts. Queue changes inside the window are detected from SetWithdrawQueue logs (MetaMorpho.sol:362,759 —
// _setCap's push also emits it; MM11 :390,780), so the queue is re-read only at those blocks.

import type { AbiValue } from '../../abi.ts';
import type { ChainRow } from '../../chainStore.ts';
import { getLogs, type RpcClient } from '../../rpc.ts';
import { units } from '../common.ts';
import { marketSuppliers, MM_FN, readMetaMorphoVaults, toAssetsDown, vaultsHoldingMarket, type MarketSuppliers, type MetaMorphoVaultState, type VaultsHoldingMarket } from '../metamorpho.ts';
import { FN, type SigEntry } from '../selectors.ts';
import { callPerBlock } from './calls.ts';
import { E4_MARKETS, metamorphoVenueId, type E4MarketKey } from './config.ts';
import type { E4Context } from './context.ts';
import type { GridPoint } from './blocks.ts';
import type { Hasher } from './morphoE4.ts';
import { marketFromValues } from './morphoE4.ts';
import { LOAN_TOKEN_USD } from '../morpho.ts';

export const VAULT_EXTRA_EV = {
  setWithdrawQueue: {
    sig: 'SetWithdrawQueue(address,bytes32[])', hash: '0xe0c2db6b54586be6d7d49943139fccf0dd315ba63e55364a76c73cd8fdba724d',
    source: 'MM10/src/libraries/EventsLib.sol:68; MM11/src/libraries/EventsLib.sol:77',
  },
} as const satisfies Record<string, SigEntry>;

const MARKET_RETURNS = ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'];

/** Σ over the queue of min(vault supply in market, market available) (§6.2 "Vault, queue walk" capacity). */
export function queueWalk(items: readonly { supplyAssets: bigint; available: bigint }[]): bigint {
  return items.reduce((s, x) => s + (x.supplyAssets < x.available ? x.supplyAssets : x.available), 0n);
}

export interface VaultsT0 {
  holdings: Record<E4MarketKey, VaultsHoldingMarket>;
  states: Map<string, MetaMorphoVaultState>;
  suppliers: Record<E4MarketKey, MarketSuppliers>;
  largest: Record<E4MarketKey, string | null>;
}

export async function pullVaultsT0(c: RpcClient, ctx: E4Context, log?: (m: string) => void): Promise<VaultsT0> {
  const holdings = {} as Record<E4MarketKey, VaultsHoldingMarket>;
  const suppliers = {} as Record<E4MarketKey, MarketSuppliers>;
  const largest = {} as Record<E4MarketKey, string | null>;
  for (const m of E4_MARKETS) {
    holdings[m.key] = await vaultsHoldingMarket(c, m.id, ctx.t0);
    suppliers[m.key] = await marketSuppliers(c, m.id, ctx.t0, { fromBlock: ctx.markets[m.key].createdBlock });
    largest[m.key] = holdings[m.key].vaults[0]?.vault ?? null;
    log?.(`e4 vaults: ${m.key}: ${holdings[m.key].vaults.length} MetaMorpho vaults hold the market (of ${holdings[m.key].scanned} scanned); ${suppliers[m.key].suppliers.length} suppliers`);
  }
  const all = [...new Set(E4_MARKETS.flatMap((m) => holdings[m.key].vaults.map((v) => v.vault)))];
  const st = await readMetaMorphoVaults(c, all, ctx.t0);
  return { holdings, states: new Map(st.map((s) => [s.vault, s])), suppliers, largest };
}

function walkOf(s: MetaMorphoVaultState): bigint {
  return queueWalk(s.markets.map((x) => ({ supplyAssets: x.supplyAssets, available: x.marketTotalSupplyAssets - x.marketTotalBorrowAssets })));
}

export const VAULTS_T0_COLUMNS = [
  'market', 'vault', 'venue_id', 'rank', 'is_largest', 'version', 'factory', 'name', 'symbol', 'asset', 'asset_decimals', 'vault_decimals',
  'withdraw_index', 'withdraw_queue_length', 'supply_index', 'cap_raw', 'supply_shares', 'supply_assets_raw', 'supply_assets',
  'share_of_market_supply', 'total_assets_raw', 'total_assets', 'total_supply_raw', 'idle_assets_raw', 'idle_assets', 'asset_balance_raw',
  'lost_assets_raw', 'accrual_gap_raw', 'walk_liquidity_raw', 'walk_liquidity', 'withdraw_queue', 'supply_queue', 'block',
] as const;

export function vaultsT0Rows(ctx: E4Context, v: VaultsT0): ChainRow[] {
  const rows: ChainRow[] = [];
  for (const m of E4_MARKETS) {
    const h = v.holdings[m.key];
    h.vaults.forEach((x, rank) => {
      const s = v.states.get(x.vault)!;
      const walk = walkOf(s);
      rows.push({
        market: m.key, vault: x.vault, venue_id: metamorphoVenueId(x.vault), rank: rank + 1, is_largest: rank === 0, version: x.version,
        factory: x.factory, name: x.name, symbol: x.symbol, asset: s.asset, asset_decimals: s.assetDecimals, vault_decimals: s.vaultDecimals,
        withdraw_index: x.withdrawIndex, withdraw_queue_length: x.withdrawQueueLength, supply_index: x.supplyIndex, cap_raw: x.cap,
        supply_shares: x.supplyShares, supply_assets_raw: x.supplyAssets, supply_assets: units(x.supplyAssets, h.loanDecimals),
        share_of_market_supply: x.shareOfMarketSupply, total_assets_raw: s.totalAssets, total_assets: units(s.totalAssets, s.assetDecimals),
        total_supply_raw: s.totalSupply, idle_assets_raw: s.idleAssets, idle_assets: units(s.idleAssets, s.assetDecimals),
        asset_balance_raw: s.assetBalance, lost_assets_raw: s.lostAssets, accrual_gap_raw: s.accrualGap, walk_liquidity_raw: walk,
        walk_liquidity: units(walk, s.assetDecimals), withdraw_queue: s.withdrawQueue, supply_queue: s.supplyQueue, block: ctx.t0,
      });
    });
  }
  return rows;
}

export const SUPPLIER_COLUMNS = [
  'market', 'address_hash', 'address', 'kind', 'parent_vault', 'supply_shares', 'supply_assets_raw', 'supply_assets', 'share_of_market_supply', 'block',
] as const;

/** Vault and adapter addresses stay; an 'other' supplier (EOA or unknown contract) is written as a salted hash only. */
export function supplierRows(ctx: E4Context, v: VaultsT0, hash: Hasher): ChainRow[] {
  const rows: ChainRow[] = [];
  for (const m of E4_MARKETS) {
    const s = v.suppliers[m.key];
    const dec = ctx.markets[m.key].loanToken.decimals;
    for (const x of s.suppliers) {
      rows.push({
        market: m.key, address_hash: hash(x.address), address: x.kind === 'other' ? null : x.address, kind: x.kind, parent_vault: x.parentVault,
        supply_shares: x.supplyShares, supply_assets_raw: x.supplyAssets, supply_assets: units(x.supplyAssets, dec),
        share_of_market_supply: s.marketTotalSupplyAssets === 0n ? null : Number((x.supplyAssets * 10n ** 18n) / s.marketTotalSupplyAssets) / 1e18,
        block: ctx.t0,
      });
    }
  }
  return rows;
}

/** address → kind for vaults and adapters among the t0 suppliers and holders (flows' owner_kind). */
export function ownerKinds(v: VaultsT0): Map<string, string> {
  const out = new Map<string, string>();
  for (const m of E4_MARKETS) {
    for (const x of v.suppliers[m.key].suppliers) if (x.kind !== 'other') out.set(x.address, x.kind);
    for (const x of v.holdings[m.key].vaults) out.set(x.vault, `metamorpho_${x.version}`);
  }
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Largest vault per market: state at every window block
// ---------------------------------------------------------------------------------------------------------------

export interface QueueChange { block: number; logIndex: number }

/** SetWithdrawQueue logs of a vault in [from, to]. */
export async function withdrawQueueChanges(c: RpcClient, vault: string, from: number, to: number): Promise<QueueChange[]> {
  const logs = await getLogs(c, { address: vault, topics: [VAULT_EXTRA_EV.setWithdrawQueue.hash], fromBlock: from, toBlock: to });
  return logs.map((l) => ({ block: Number(BigInt(l.blockNumber)), logIndex: Number(BigInt(l.logIndex)) }));
}

export const LARGEST_COLUMNS = [
  'venue_id', 'block', 'ts', 'tx_index_range', 'supply', 'borrow', 'available_liq', 'underlying_balance', 'deficit', 'utilization',
  'supply_rate', 'borrow_rate', 'optimal_usage_ratio', 'paused', 'frozen', 'active', 'borrowing_enabled', 'accrued_to_treasury',
  'supply_cap', 'borrow_cap', 'queue_depth', 'cooldown_s', 'ln_implied_rate', 'mid_px_usd', 'nav_px_usd', 'depth_curve', 'cdt_buffer',
  'usdc_idle', 'proxy', 'proxy_err_usd',
  'market', 'vault', 'cadence', 'total_assets_raw', 'total_supply_raw', 'share_price', 'asset_balance_raw', 'lost_assets_raw',
  'queue_length', 'queue_changed_at_t0_snapshot', 'e4_withdraw_index', 'e4_supply_assets_raw', 'e4_market_available_raw',
  'idle_assets_raw', 'market_assets_raw', 'walk_liquidity_raw', 'walk_before_e4_raw', 'queue',
] as const;

export interface LargestSeries { rows: ChainRow[]; queueChanges: Record<string, QueueChange[]> }

/**
 * For each market's largest vault: at every block, totalAssets / totalSupply / lostAssets (V1.1) / asset.balanceOf(vault), and for
 * every withdraw-queue market position(id, vault).supplyShares and market(id). The queue is the t0 queue unless a SetWithdrawQueue
 * log in the window changed it (then readMetaMorphoVaults gives the queue from that block on).
 */
export async function pullLargestSeries(c: RpcClient, ctx: E4Context, v: VaultsT0, blocks: readonly number[], ts: ReadonlyMap<number, number>,
  grid: ReadonlyMap<number, GridPoint>, log?: (m: string) => void): Promise<LargestSeries> {
  const rows: ChainRow[] = [];
  const queueChanges: Record<string, QueueChange[]> = {};
  const from = Math.min(...blocks);
  const to = Math.max(...blocks);
  for (const m of E4_MARKETS) {
    const vault = v.largest[m.key];
    if (!vault) continue;
    const s0 = v.states.get(vault)!;
    const changes = await withdrawQueueChanges(c, vault, from, to);
    queueChanges[vault] = changes;
    // the queue in force at each block (post-block state): t0's snapshot, replaced at each change block (inclusive) and after
    const changeBlocks = [...new Set(changes.map((x) => x.block))].sort((a, b) => a - b);
    const queueAt = new Map<number, string[]>();
    if (changeBlocks.length) {
      // queues just before the window's first change and after each change; read at the change blocks and at from − 1
      const reads = await readMetaMorphoVaults(c, [vault], from - 1);
      queueAt.set(from - 1, reads[0]!.withdrawQueue);
      for (const b of changeBlocks) queueAt.set(b, (await readMetaMorphoVaults(c, [vault], b))[0]!.withdrawQueue);
    }
    const queueFor = (b: number): string[] => {
      if (!changeBlocks.length) return s0.withdrawQueue;
      let q = queueAt.get(from - 1)!;
      for (const cb of changeBlocks) if (cb <= b) q = queueAt.get(cb)!;
      return q;
    };
    const lossV11 = s0.version === 'v1.1';
    const built = await callPerBlock(c, blocks, (b) => {
      const q = queueFor(b);
      return [
        { to: vault, sig: MM_FN.totalAssets.sig, returns: ['uint256'] },
        { to: vault, sig: FN.totalSupply.sig, returns: ['uint256'] },
        { to: s0.asset, sig: FN.balanceOf.sig, args: [vault], returns: ['uint256'] },
        ...(lossV11 ? [{ to: vault, sig: MM_FN.lostAssets.sig, returns: ['uint256'] }] : []),
        ...q.flatMap((id) => [
          { to: ctx.morpho, sig: FN.morphoPosition.sig, args: [id, vault], returns: ['uint256', 'uint128', 'uint128'] },
          { to: ctx.morpho, sig: FN.morphoMarket.sig, args: [id], returns: MARKET_RETURNS },
        ]),
      ];
    }, (b, res) => {
      const q = queueFor(b);
      const one = (k: number, what: string): bigint => {
        const r = res[k]!;
        if (!r.ok) throw new Error(`pull e4: ${vault}.${what} at ${b} failed: ${r.error.message.slice(0, 120)}`);
        return r.values[0] as bigint;
      };
      const totalAssets = one(0, 'totalAssets()');
      const totalSupply = one(1, 'totalSupply()');
      const bal = one(2, 'asset.balanceOf');
      const lost = lossV11 ? one(3, 'lostAssets()') : null;
      let k = lossV11 ? 4 : 3;
      const queue = q.map((id) => {
        const pr = res[k++]!;
        const mr = res[k++]!;
        if (!pr.ok || !mr.ok) throw new Error(`pull e4: queue market ${id} of ${vault} at ${b} failed`);
        const mk = marketFromValues(mr.values as AbiValue[]);
        const shares = (pr.values as bigint[])[0]!;
        const sa = toAssetsDown(shares, mk.totalSupplyAssets, mk.totalSupplyShares);
        const params = s0.markets.find((x) => x.id === id)?.params ?? null;
        return { id, supply_assets_raw: sa, market_available_raw: mk.totalSupplyAssets - mk.totalBorrowAssets, idle: params ? params.oracle === ZERO || params.collateralToken === ZERO : null };
      });
      return { b, totalAssets, totalSupply, bal, lost, queue };
    }, (d, t) => log?.(`e4 metamorpho_largest_state ${m.key}: ${d}/${t} calls`));
    const dec = s0.assetDecimals;
    for (const x of built) {
      const items = x.queue.map((q) => ({ supplyAssets: q.supply_assets_raw, available: q.market_available_raw }));
      const walk = queueWalk(items);
      const e4i = x.queue.findIndex((q) => q.id === m.id);
      const walkBefore = e4i < 0 ? null : queueWalk(items.slice(0, e4i));
      const idle = x.queue.filter((q) => q.idle === true).reduce((s, q) => s + q.supply_assets_raw, 0n);
      const mAssets = x.queue.reduce((s, q) => s + q.supply_assets_raw, 0n);
      const t = ts.get(x.b);
      if (t === undefined) throw new Error(`pull e4: no timestamp for block ${x.b}`);
      rows.push({
        venue_id: metamorphoVenueId(vault), block: x.b, ts: t, tx_index_range: null, supply: units(x.totalAssets, dec) * LOAN_TOKEN_USD, borrow: null,
        available_liq: units(walk, dec) * LOAN_TOKEN_USD, underlying_balance: null, deficit: null, utilization: null, supply_rate: null,
        borrow_rate: null, optimal_usage_ratio: null, paused: null, frozen: null, active: null, borrowing_enabled: null, accrued_to_treasury: null,
        supply_cap: null, borrow_cap: null, queue_depth: null, cooldown_s: null, ln_implied_rate: null, mid_px_usd: null, nav_px_usd: null,
        depth_curve: null, cdt_buffer: null, usdc_idle: null, proxy: 'none', proxy_err_usd: null,
        market: m.key, vault, cadence: grid.get(x.b)?.cadence ?? null, total_assets_raw: x.totalAssets, total_supply_raw: x.totalSupply,
        share_price: x.totalSupply === 0n ? null : (Number(x.totalAssets) / 10 ** dec) / (Number(x.totalSupply) / 10 ** s0.vaultDecimals),
        asset_balance_raw: x.bal, lost_assets_raw: x.lost, queue_length: x.queue.length,
        queue_changed_at_t0_snapshot: x.queue.length !== s0.withdrawQueue.length || x.queue.some((q, i) => q.id !== s0.withdrawQueue[i]),
        e4_withdraw_index: e4i < 0 ? null : e4i, e4_supply_assets_raw: e4i < 0 ? null : x.queue[e4i]!.supply_assets_raw,
        e4_market_available_raw: e4i < 0 ? null : x.queue[e4i]!.market_available_raw, idle_assets_raw: idle, market_assets_raw: mAssets,
        walk_liquidity_raw: walk, walk_before_e4_raw: walkBefore, queue: x.queue,
      });
    }
  }
  return { rows, queueChanges };
}

const ZERO = '0x0000000000000000000000000000000000000000';
