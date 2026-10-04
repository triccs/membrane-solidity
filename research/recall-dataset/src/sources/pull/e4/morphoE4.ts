// E4 Morpho Blue pulls (spec §8.1 (b), §6.2 "Vault, queue walk" inputs, §6.3 fill rule inputs, MQ-7):
//   positions_t0      every borrower of both E4 markets at t0 (users from SupplyCollateral / Borrow / Repay / WithdrawCollateral
//                     / Liquidate logs since market creation), position(id, user) → collateral, borrowShares → assets
//                     (toAssetsUp, as Morpho does), LTV at the oracle price; Σ checks against market() (MQ-7).
//   position_episodes every borrow episode (borrowShares 0 → > 0 → 0) since market creation, from the share deltas in the logs:
//                     open_ts / close_ts / holding days (spec §11 step 3 holding_days).
//   market_state      market(id) for both markets at every grid block, the IRM's borrowRateView / rateAtTarget, rates as APR.
//   oracle            the market oracle's price() at every grid block.
//   flows             every Supply / Withdraw / Borrow / Repay / SupplyCollateral / WithdrawCollateral / Liquidate log of both
//                     markets in [t0 − 7,200, t0 + 7,200] with tx index and decoded amounts.
//   liquidations      every Liquidate in that window, per tx: repaid / seized / bad debt, the oracle price at the block, the
//                     implied incentive factor.
// Wallet addresses are written as salted hashes (spec §7.1; util.ts walletHash); vault and adapter contracts keep their address.

import { walletHash } from '../../util.ts';
import { getBlockTimestamps, type RpcClient } from '../../rpc.ts';
import type { ChainRow } from '../../chainStore.ts';
import { units } from '../common.ts';
import {
  expectedMarketBalances, liquidationIncentiveFactor, MORPHO_EXTRA_FN, ORACLE_PRICE_SCALE, pullMorphoFlows, toAssetsUp, LOAN_TOKEN_USD,
  type MorphoFlowLog, type MorphoMarketState,
} from '../morpho.ts';
import { FN } from '../selectors.ts';
import { callAt, callPerBlock, type BlockCall } from './calls.ts';
import { E4_FLOW_WINDOW, E4_MARKETS, LOOPER_MIN_DEBT_USD, SECONDS_PER_YEAR, type E4Market, type E4MarketKey } from './config.ts';
import type { E4Context } from './context.ts';
import type { GridPoint } from './blocks.ts';

const MARKET_RETURNS = ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'];
const WADF = 1e18;

export function marketFromValues(v: readonly unknown[]): MorphoMarketState {
  const b = v as bigint[];
  return { totalSupplyAssets: b[0]!, totalSupplyShares: b[1]!, totalBorrowAssets: b[2]!, totalBorrowShares: b[3]!, lastUpdate: b[4]!, fee: b[5]! };
}

/** Loan units per collateral unit from a Morpho oracle price (scale 1e36 · 10^(loanDec − collDec), IOracle.sol:11-14). */
export function oraclePx(price: bigint, loanDecimals: number, collateralDecimals: number): number {
  return Number(price) / Number(ORACLE_PRICE_SCALE) / 10 ** (loanDecimals - collateralDecimals);
}

/** Per-second WAD rate → APR float (× seconds per year). */
export function perSecondToApr(r: bigint | null): number | null {
  return r === null ? null : (Number(r) / WADF) * SECONDS_PER_YEAR;
}

export interface Hasher { (address: string): string }

export function makeHasher(salt: string): Hasher {
  return (a: string) => walletHash(a, salt);
}

// ---------------------------------------------------------------------------------------------------------------
// Market state + IRM + oracle at many blocks
// ---------------------------------------------------------------------------------------------------------------

export interface MarketPoint {
  block: number; key: E4MarketKey; market: MorphoMarketState; borrowRateView: bigint | null; rateAtTarget: bigint | null;
}

export interface MarketSeries { points: MarketPoint[]; oracle: Map<number, bigint> }

/** market(id) for both markets and oracle.price() at every block; then borrowRateView / rateAtTarget per (block, market). */
export async function pullMarketSeries(c: RpcClient, ctx: E4Context, blocks: readonly number[], log?: (m: string) => void): Promise<MarketSeries> {
  const r1 = await callPerBlock(c, blocks, () => [
    ...E4_MARKETS.map((m) => ({ to: ctx.morpho, sig: FN.morphoMarket.sig, args: [m.id], returns: MARKET_RETURNS })),
    { to: ctx.oracle.address, sig: FN.oraclePrice.sig, returns: ['uint256'] },
  ], (block, res) => {
    const mk = E4_MARKETS.map((m, i) => {
      const r = res[i]!;
      if (!r.ok) throw new Error(`pull e4: market(${m.key}) at ${block} failed: ${r.error.message}`);
      const s = marketFromValues(r.values);
      if (s.lastUpdate === 0n) throw new Error(`pull e4: market ${m.key} not created at block ${block}`);
      return s;
    });
    const px = res[E4_MARKETS.length]!;
    if (!px.ok) throw new Error(`pull e4: oracle.price() at ${block} failed: ${px.error.message}`);
    return { block, mk, px: px.values[0] as bigint };
  }, (d, t) => log?.(`e4 market_state: ${d}/${t} calls (markets, oracle)`));
  const irmCalls: BlockCall[] = [];
  for (const x of r1) {
    E4_MARKETS.forEach((m, i) => {
      const s = x.mk[i]!;
      irmCalls.push({
        block: x.block, to: ctx.markets[m.key].irm, sig: MORPHO_EXTRA_FN.irmBorrowRateView.sig, returns: ['uint256'],
        args: [
          [m.params.loanToken.toLowerCase(), m.params.collateralToken.toLowerCase(), m.params.oracle.toLowerCase(), m.params.irm.toLowerCase(), m.params.lltvWad],
          [s.totalSupplyAssets, s.totalSupplyShares, s.totalBorrowAssets, s.totalBorrowShares, s.lastUpdate, s.fee],
        ],
      });
      irmCalls.push({ block: x.block, to: ctx.markets[m.key].irm, sig: MORPHO_EXTRA_FN.irmRateAtTarget.sig, args: [m.id], returns: ['int256'] });
    });
  }
  const r2 = await callAt(c, irmCalls, (d, t) => log?.(`e4 market_state: ${d}/${t} calls (IRM)`));
  const points: MarketPoint[] = [];
  const oracle = new Map<number, bigint>();
  let k = 0;
  for (const x of r1) {
    oracle.set(x.block, x.px);
    E4_MARKETS.forEach((m, i) => {
      const brv = r2[k++]!;
      const rat = r2[k++]!;
      points.push({
        block: x.block, key: m.key, market: x.mk[i]!,
        borrowRateView: brv.ok ? (brv.values[0] as bigint) : null, rateAtTarget: rat.ok ? (rat.values[0] as bigint) : null,
      });
    });
  }
  return { points, oracle };
}

export const MARKET_STATE_COLUMNS = [
  'venue_id', 'block', 'ts', 'tx_index_range', 'supply', 'borrow', 'available_liq', 'underlying_balance', 'deficit', 'utilization',
  'supply_rate', 'borrow_rate', 'optimal_usage_ratio', 'paused', 'frozen', 'active', 'borrowing_enabled', 'accrued_to_treasury',
  'supply_cap', 'borrow_cap', 'queue_depth', 'cooldown_s', 'ln_implied_rate', 'mid_px_usd', 'nav_px_usd', 'depth_curve', 'cdt_buffer',
  'usdc_idle', 'proxy', 'proxy_err_usd',
  'market', 'cadence', 'hour', 'loan_decimals', 'total_supply_assets', 'total_supply_shares', 'total_borrow_assets', 'total_borrow_shares',
  'last_update', 'fee_wad', 'available_raw', 'borrow_rate_view_wad', 'rate_at_target_wad', 'rate_at_target_apr',
  'total_supply_assets_accrued', 'total_borrow_assets_accrued', 'supply_accrued', 'borrow_accrued',
] as const;

/** venue_state-shaped rows (src/schema.ts VenueStateRow fields first) plus the raw chain values. */
export function marketStateRows(ctx: E4Context, s: MarketSeries, ts: ReadonlyMap<number, number>, grid: ReadonlyMap<number, GridPoint>): ChainRow[] {
  return s.points.map((p) => {
    const info = ctx.markets[p.key];
    const m = E4_MARKETS.find((x) => x.key === p.key)!;
    const dec = info.loanToken.decimals;
    const t = ts.get(p.block);
    if (t === undefined) throw new Error(`pull e4: no timestamp for block ${p.block}`);
    const mk = p.market;
    const supply = units(mk.totalSupplyAssets, dec) * LOAN_TOKEN_USD;
    const borrow = units(mk.totalBorrowAssets, dec) * LOAN_TOKEN_USD;
    const util = mk.totalSupplyAssets === 0n ? null : Number((mk.totalBorrowAssets * 10n ** 18n) / mk.totalSupplyAssets) / 1e18;
    const borrowApr = perSecondToApr(p.borrowRateView);
    const acc = p.borrowRateView === null ? null : expectedMarketBalances(mk, p.borrowRateView, BigInt(t));
    const g = grid.get(p.block);
    return {
      venue_id: m.venueId, block: p.block, ts: t, tx_index_range: null, supply, borrow,
      available_liq: units(mk.totalSupplyAssets - mk.totalBorrowAssets, dec) * LOAN_TOKEN_USD, underlying_balance: null, deficit: null,
      utilization: util, supply_rate: borrowApr === null || util === null ? null : borrowApr * util * (1 - Number(mk.fee) / WADF),
      borrow_rate: borrowApr, optimal_usage_ratio: null, paused: null, frozen: null, active: null, borrowing_enabled: null,
      accrued_to_treasury: null, supply_cap: null, borrow_cap: null, queue_depth: null, cooldown_s: null, ln_implied_rate: null,
      mid_px_usd: null, nav_px_usd: null, depth_curve: null, cdt_buffer: null, usdc_idle: null, proxy: 'none', proxy_err_usd: null,
      market: p.key, cadence: g?.cadence ?? null, hour: g?.hour ?? null, loan_decimals: dec,
      total_supply_assets: mk.totalSupplyAssets, total_supply_shares: mk.totalSupplyShares, total_borrow_assets: mk.totalBorrowAssets,
      total_borrow_shares: mk.totalBorrowShares, last_update: Number(mk.lastUpdate), fee_wad: mk.fee, available_raw: mk.totalSupplyAssets - mk.totalBorrowAssets,
      borrow_rate_view_wad: p.borrowRateView, rate_at_target_wad: p.rateAtTarget, rate_at_target_apr: perSecondToApr(p.rateAtTarget),
      total_supply_assets_accrued: acc?.totalSupplyAssets ?? null, total_borrow_assets_accrued: acc?.totalBorrowAssets ?? null,
      supply_accrued: acc ? units(acc.totalSupplyAssets, dec) * LOAN_TOKEN_USD : null, borrow_accrued: acc ? units(acc.totalBorrowAssets, dec) * LOAN_TOKEN_USD : null,
    };
  });
}

export const ORACLE_COLUMNS = ['block', 'ts', 'cadence', 'hour', 'oracle', 'price_raw', 'price'] as const;

export function oracleRows(ctx: E4Context, s: MarketSeries, ts: ReadonlyMap<number, number>, grid: ReadonlyMap<number, GridPoint>): ChainRow[] {
  const loanDec = ctx.markets.usdc.loanToken.decimals;
  const collDec = ctx.markets.usdc.collateralToken.decimals;
  if (ctx.markets.usdt.loanToken.decimals !== loanDec) throw new Error('pull e4: USDC and USDT decimals differ; the oracle price scale is per market');
  return [...s.oracle].map(([block, px]) => ({
    block, ts: ts.get(block)!, cadence: grid.get(block)?.cadence ?? null, hour: grid.get(block)?.hour ?? null, oracle: ctx.oracle.address,
    price_raw: px, price: oraclePx(px, loanDec, collDec),
  }));
}

// ---------------------------------------------------------------------------------------------------------------
// Positions at t0, episodes
// ---------------------------------------------------------------------------------------------------------------

export interface PositionsT0 {
  rows: ChainRow[];
  episodes: ChainRow[];
  checks: {
    market: E4MarketKey; users: number; borrowers: number; collateral_only: number;
    sum_borrow_shares: bigint; total_borrow_shares: bigint; shares_complete: boolean;
    sum_borrow_assets_stored: bigint; total_borrow_assets_stored: bigint; diff_units_stored: bigint;
    sum_borrow_assets_accrued: bigint; total_borrow_assets_accrued: bigint; diff_units_accrued: bigint;
    borrow_rate_view_wad: bigint; elapsed_s: number; loopers: number; sum_collateral: bigint;
  }[];
  /** user → raw address (in memory only: the cross-check re-reads position(id, user)). */
  borrowers: { key: E4MarketKey; user: string; borrowShares: bigint; collateral: bigint }[];
}

/** Borrow-share deltas of a flow (Borrow +shares; Repay −shares; Liquidate −(repaidShares + badDebtShares)); null if none. */
export function borrowShareDelta(f: MorphoFlowLog): bigint | null {
  if (f.kind === 'borrow') return f.shares!;
  if (f.kind === 'repay') return -f.shares!;
  if (f.kind === 'liquidate') return -(f.repaidShares! + f.badDebtShares!);
  return null;
}

export interface Episode { user: string; openBlock: number; closeBlock: number | null; closedBy: 'repay' | 'liquidate' | null; maxShares: bigint }

/** Borrow episodes per user from flows sorted by (block, logIndex): open when shares go 0 → > 0, close when they return to 0. */
export function borrowEpisodes(flows: readonly MorphoFlowLog[]): { episodes: Episode[]; shares: Map<string, bigint> } {
  const shares = new Map<string, bigint>();
  const open = new Map<string, Episode>();
  const episodes: Episode[] = [];
  for (const f of flows) {
    const d = borrowShareDelta(f);
    if (d === null) continue;
    const before = shares.get(f.owner) ?? 0n;
    const after = before + d;
    if (after < 0n) throw new Error(`pull e4: borrow shares of ${f.owner} go negative at block ${f.block} (incomplete log set)`);
    shares.set(f.owner, after);
    if (before === 0n && after > 0n) {
      const e: Episode = { user: f.owner, openBlock: f.block, closeBlock: null, closedBy: null, maxShares: after };
      open.set(f.owner, e);
      episodes.push(e);
    } else if (after > 0n) {
      const e = open.get(f.owner)!;
      if (after > e.maxShares) e.maxShares = after;
    } else if (before > 0n && after === 0n) {
      const e = open.get(f.owner)!;
      e.closeBlock = f.block;
      e.closedBy = f.kind === 'liquidate' ? 'liquidate' : 'repay';
      open.delete(f.owner);
    }
  }
  return { episodes, shares };
}

export const POSITION_COLUMNS = [
  'position_key', 'event_id', 'protocol', 'chain_id', 'venue_id', 'wallet_hash', 'collateral', 'debt_asset', 'ltv', 'lltv_or_lt',
  'size_usd', 'deployed_usd', 'cluster_id', 'open_ts', 'close_ts',
  'market', 'block', 'collateral_raw', 'collateral_units', 'borrow_shares', 'borrow_assets_stored_raw', 'borrow_assets_raw', 'debt_units',
  'ltv_stored', 'health_factor', 'oracle_price_raw', 'supply_shares', 'open_block', 'is_looper_size',
] as const;

export const EPISODE_COLUMNS = ['market', 'wallet_hash', 'open_block', 'open_ts', 'close_block', 'close_ts', 'closed_by', 'holding_days', 'max_borrow_shares', 'open_at_t0'] as const;

/**
 * §8.1 (b): every position(id, user) with borrowShares > 0 at t0, for both markets. Debt = toAssetsUp(borrowShares) at the market
 * totals accrued to t0's timestamp (MorphoBalancesLib.expectedMarketBalances with the IRM's borrowRateView at t0) — what
 * Morpho's health check uses after _accrueInterest (Morpho.sol:527-537); `borrow_assets_stored_raw` / `ltv_stored` use the
 * stored totals (no accrual since market.lastUpdate).
 */
export async function pullPositionsT0(c: RpcClient, ctx: E4Context, hash: Hasher, eventId: 'EV-4', log?: (m: string) => void): Promise<PositionsT0> {
  const t0 = ctx.t0;
  const rows: ChainRow[] = [];
  const episodesOut: ChainRow[] = [];
  const checks: PositionsT0['checks'] = [];
  const borrowers: PositionsT0['borrowers'] = [];
  const [oracleRes] = await callAt(c, [{ block: t0, to: ctx.oracle.address, sig: FN.oraclePrice.sig, returns: ['uint256'] }]);
  if (!oracleRes!.ok) throw new Error(`pull e4: oracle.price() at t0 failed: ${oracleRes!.error.message}`);
  const price = oracleRes!.values[0] as bigint;
  for (const m of E4_MARKETS) {
    const info = ctx.markets[m.key];
    const flows = await pullMorphoFlows(c, ctx.morpho, [m.id], info.createdBlock, t0, ['supply_collateral', 'borrow', 'repay', 'withdraw_collateral', 'liquidate']);
    const users = [...new Set(flows.map((f) => f.owner))].sort();
    log?.(`e4 positions: ${m.key}: ${flows.length} logs since block ${info.createdBlock}, ${users.length} users`);
    const { episodes, shares: replayed } = borrowEpisodes(flows);
    const r = await callAt(c, [
      { block: t0, to: ctx.morpho, sig: FN.morphoMarket.sig, args: [m.id], returns: MARKET_RETURNS },
      ...users.map((u) => ({ block: t0, to: ctx.morpho, sig: FN.morphoPosition.sig, args: [m.id, u], returns: ['uint256', 'uint128', 'uint128'] })),
    ]);
    if (!r[0]!.ok) throw new Error(`pull e4: market(${m.key}) at t0 failed`);
    const mk = marketFromValues(r[0]!.values);
    const [brv] = await callAt(c, [{
      block: t0, to: info.irm, sig: MORPHO_EXTRA_FN.irmBorrowRateView.sig, returns: ['uint256'],
      args: [[m.params.loanToken.toLowerCase(), m.params.collateralToken.toLowerCase(), m.params.oracle.toLowerCase(), m.params.irm.toLowerCase(), m.params.lltvWad],
        [mk.totalSupplyAssets, mk.totalSupplyShares, mk.totalBorrowAssets, mk.totalBorrowShares, mk.lastUpdate, mk.fee]],
    }]);
    if (!brv!.ok) throw new Error(`pull e4: borrowRateView(${m.key}) at t0 failed`);
    const rate = brv!.values[0] as bigint;
    const acc = expectedMarketBalances(mk, rate, BigInt(ctx.t0Ts));
    const openBlocks = [...new Set(episodes.flatMap((e) => (e.closeBlock === null ? [e.openBlock] : [e.openBlock, e.closeBlock])))];
    const tsOf = await blockTimestamps(c, openBlocks);
    const loanDec = info.loanToken.decimals;
    const collDec = info.collateralToken.decimals;
    const lltv = Number(info.lltv) / WADF;
    let sumShares = 0n;
    let sumStored = 0n;
    let sumAcc = 0n;
    let sumColl = 0n;
    let nBorrowers = 0;
    let nCollOnly = 0;
    let loopers = 0;
    users.forEach((u, i) => {
      const p = r[i + 1]!;
      if (!p.ok) throw new Error(`pull e4: position(${m.key}, user ${i}) at t0 failed: ${p.error.message}`);
      const [supplyShares, borrowShares, collateral] = p.values as [bigint, bigint, bigint];
      if ((replayed.get(u) ?? 0n) !== borrowShares) throw new Error(`pull e4: replayed borrow shares of a ${m.key} user differ from position() at t0`);
      sumShares += borrowShares;
      if (borrowShares === 0n) { if (collateral > 0n) nCollOnly++; return; }
      nBorrowers++;
      sumColl += collateral;
      const stored = toAssetsUp(borrowShares, mk.totalBorrowAssets, mk.totalBorrowShares);
      const accrued = toAssetsUp(borrowShares, acc.totalBorrowAssets, acc.totalBorrowShares);
      sumStored += stored;
      sumAcc += accrued;
      const collVal = units((collateral * price) / ORACLE_PRICE_SCALE, loanDec); // Morpho.sol:535 mulDivDown(price, 1e36)
      const debt = units(accrued, loanDec);
      const debtStored = units(stored, loanDec);
      const ep = episodes.find((e) => e.user === u && e.closeBlock === null)!;
      const wh = hash(u);
      const size = debt * LOAN_TOKEN_USD;
      if (size >= LOOPER_MIN_DEBT_USD) loopers++;
      borrowers.push({ key: m.key, user: u, borrowShares, collateral });
      rows.push({
        position_key: `${eventId}:morpho:${m.venueId}:${wh}`, event_id: eventId, protocol: 'morpho', chain_id: 1, venue_id: m.venueId,
        wallet_hash: wh, collateral: info.collateralToken.symbol, debt_asset: info.loanToken.symbol, ltv: collVal > 0 ? debt / collVal : null,
        lltv_or_lt: lltv, size_usd: size, deployed_usd: null, cluster_id: 'unclustered', open_ts: tsOf.get(ep.openBlock) ?? null, close_ts: null,
        market: m.key, block: t0, collateral_raw: collateral, collateral_units: units(collateral, collDec), borrow_shares: borrowShares,
        borrow_assets_stored_raw: stored, borrow_assets_raw: accrued, debt_units: debt, ltv_stored: collVal > 0 ? debtStored / collVal : null,
        health_factor: debt > 0 ? (collVal * lltv) / debt : null, oracle_price_raw: price, supply_shares: supplyShares, open_block: ep.openBlock,
        is_looper_size: size >= LOOPER_MIN_DEBT_USD,
      });
    });
    for (const e of episodes) {
      const ots = tsOf.get(e.openBlock)!;
      const cts = e.closeBlock === null ? null : tsOf.get(e.closeBlock)!;
      episodesOut.push({
        market: m.key, wallet_hash: hash(e.user), open_block: e.openBlock, open_ts: ots, close_block: e.closeBlock, close_ts: cts,
        closed_by: e.closedBy, holding_days: cts === null ? null : (cts - ots) / 86_400, max_borrow_shares: e.maxShares, open_at_t0: e.closeBlock === null,
      });
    }
    checks.push({
      market: m.key, users: users.length, borrowers: nBorrowers, collateral_only: nCollOnly, sum_borrow_shares: sumShares,
      total_borrow_shares: mk.totalBorrowShares, shares_complete: sumShares === mk.totalBorrowShares,
      sum_borrow_assets_stored: sumStored, total_borrow_assets_stored: mk.totalBorrowAssets, diff_units_stored: sumStored - mk.totalBorrowAssets,
      sum_borrow_assets_accrued: sumAcc, total_borrow_assets_accrued: acc.totalBorrowAssets, diff_units_accrued: sumAcc - acc.totalBorrowAssets,
      borrow_rate_view_wad: rate, elapsed_s: ctx.t0Ts - Number(mk.lastUpdate), loopers, sum_collateral: sumColl,
    });
  }
  return { rows, episodes: episodesOut, checks, borrowers };
}

async function blockTimestamps(c: RpcClient, blocks: readonly number[]): Promise<Map<number, number>> {
  return blocks.length === 0 ? new Map() : getBlockTimestamps(c, blocks);
}

// ---------------------------------------------------------------------------------------------------------------
// Flows and liquidations in [t0 − 7,200, t0 + 7,200]
// ---------------------------------------------------------------------------------------------------------------

export const FLOW_COLUMNS = [
  'block', 'ts', 'tx_index', 'log_index', 'tx_hash', 'market', 'kind', 'caller_hash', 'owner_hash', 'owner_kind', 'owner_address',
  'receiver_hash', 'assets_raw', 'shares_raw', 'assets_units', 'repaid_assets_raw', 'repaid_shares_raw', 'seized_assets_raw',
  'bad_debt_assets_raw', 'bad_debt_shares_raw',
] as const;

export const LIQUIDATION_COLUMNS = [
  'block', 'ts', 'tx_index', 'log_index', 'tx_hash', 'market', 'caller_hash', 'borrower_hash', 'repaid_assets_raw', 'repaid_shares_raw',
  'seized_assets_raw', 'bad_debt_assets_raw', 'bad_debt_shares_raw', 'repaid_usd', 'seized_pt_units', 'bad_debt_usd', 'oracle_price_raw',
  'oracle_px', 'seized_value_usd', 'incentive_usd', 'lif_implied', 'lif_code',
] as const;

export interface FlowsResult { flows: MorphoFlowLog[]; rows: ChainRow[]; liquidations: ChainRow[]; window: { from: number; to: number } }

/**
 * Supplier classification for flow owners: address → kind (metamorpho_v1.0 | metamorpho_v1.1 | vault_v2_adapter), from the t0
 * supplier scan (vaultsE4.ts). Other owners are hashed.
 */
export type OwnerKinds = ReadonlyMap<string, string>;

export async function pullFlows(c: RpcClient, ctx: E4Context, hash: Hasher, ownerKinds: OwnerKinds, log?: (m: string) => void): Promise<FlowsResult> {
  const from = ctx.t0 - E4_FLOW_WINDOW.before;
  const to = ctx.t0 + E4_FLOW_WINDOW.after;
  const flows = await pullMorphoFlows(c, ctx.morpho, E4_MARKETS.map((m) => m.id), from, to);
  log?.(`e4 flows: ${flows.length} logs in [${from}, ${to}]`);
  const blocks = [...new Set(flows.map((f) => f.block))];
  const ts = await blockTimestamps(c, blocks);
  const keyOf = (id: string): E4Market => {
    const m = E4_MARKETS.find((x) => x.id === id);
    if (!m) throw new Error(`pull e4: flow for unexpected market ${id}`);
    return m;
  };
  const rows: ChainRow[] = flows.map((f) => {
    const m = keyOf(f.marketId);
    const info = ctx.markets[m.key];
    const collateralSide = f.kind === 'supply_collateral' || f.kind === 'withdraw_collateral';
    const kind = ownerKinds.get(f.owner) ?? null;
    return {
      block: f.block, ts: ts.get(f.block)!, tx_index: f.txIndex, log_index: f.logIndex, tx_hash: f.txHash, market: m.key, kind: f.kind,
      caller_hash: hash(f.caller), owner_hash: hash(f.owner), owner_kind: kind ?? 'other_or_unknown', owner_address: kind ? f.owner : null,
      receiver_hash: f.receiver === null ? null : hash(f.receiver), assets_raw: f.assets, shares_raw: f.shares,
      assets_units: f.assets === null ? null : units(f.assets, collateralSide ? info.collateralToken.decimals : info.loanToken.decimals),
      repaid_assets_raw: f.repaidAssets, repaid_shares_raw: f.repaidShares, seized_assets_raw: f.seizedAssets,
      bad_debt_assets_raw: f.badDebtAssets, bad_debt_shares_raw: f.badDebtShares,
    };
  });
  const liqs = flows.filter((f) => f.kind === 'liquidate');
  const liqBlocks = [...new Set(liqs.map((f) => f.block))];
  const px = await callAt(c, liqBlocks.map((b) => ({ block: b, to: ctx.oracle.address, sig: FN.oraclePrice.sig, returns: ['uint256'] })));
  const pxAt = new Map<number, bigint>();
  liqBlocks.forEach((b, i) => {
    const r = px[i]!;
    if (!r.ok) throw new Error(`pull e4: oracle price at liquidation block ${b} failed`);
    pxAt.set(b, r.values[0] as bigint);
  });
  const liquidations: ChainRow[] = liqs.map((f) => {
    const m = keyOf(f.marketId);
    const info = ctx.markets[m.key];
    const p = pxAt.get(f.block)!;
    const repaid = units(f.repaidAssets!, info.loanToken.decimals) * LOAN_TOKEN_USD;
    const seized = units(f.seizedAssets!, info.collateralToken.decimals);
    const opx = oraclePx(p, info.loanToken.decimals, info.collateralToken.decimals);
    const seizedValue = seized * opx * LOAN_TOKEN_USD;
    return {
      block: f.block, ts: ts.get(f.block)!, tx_index: f.txIndex, log_index: f.logIndex, tx_hash: f.txHash, market: m.key,
      caller_hash: hash(f.caller), borrower_hash: hash(f.owner), repaid_assets_raw: f.repaidAssets, repaid_shares_raw: f.repaidShares,
      seized_assets_raw: f.seizedAssets, bad_debt_assets_raw: f.badDebtAssets, bad_debt_shares_raw: f.badDebtShares, repaid_usd: repaid,
      seized_pt_units: seized, bad_debt_usd: units(f.badDebtAssets!, info.loanToken.decimals) * LOAN_TOKEN_USD, oracle_price_raw: p, oracle_px: opx,
      seized_value_usd: seizedValue, incentive_usd: seizedValue - repaid, lif_implied: repaid > 0 ? seizedValue / repaid : null,
      lif_code: Number(liquidationIncentiveFactor(info.lltv)) / WADF,
    };
  });
  return { flows, rows, liquidations, window: { from, to } };
}
