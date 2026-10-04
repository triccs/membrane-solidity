// External-venue liquidity from the chain pulls, for the synthetic DV's queue entry and the exit curves (spec §6.2,
// §6.3, §4.2 venueLiquid_q).
//
// A `VenueSeries` is one external venue's observed per-block liquidity: BlockFlows rows (venues/fill.ts) built from the
// pulled state and logs. The §6.3 bounds (front / prorata / back) are then fill.ts's, unchanged. Three builders:
//   morphoMarketSeries  a Morpho Blue market: available = totalSupply − totalBorrow from market_state, with gross
//                       per-block flows from the decoded Supply / Withdraw / Borrow / Repay / Liquidate logs (exact:
//                       accrual moves supply and borrow together, BLUE:489-491). Rebuilt end liquidity is checked
//                       against every market_state row.
//   walkSeries          a MetaMorpho vault: the §6.2 queue walk Σ_i min(vault supply_i, market available_i) + idle, read
//                       at every block (metamorpho_largest_state). Only the walk's end-of-block value is pulled, so the
//                       block's flows are its NET change (WALK_FLOWS_NET): front and back use the observed Λ_start and
//                       Λ_end exactly; pro-rata sees net, not gross, competing demand.
//   aaveReserveSeries   an Aave v3 reserve: virtualUnderlyingBalance at every state-changing block (usdc_utilization),
//                       with gross flows from the Pool logs (Supply, Withdraw, Borrow, Repay, LiquidationCall, FlashLoan).
//                       A residual between the rebuilt and the observed end balance is booked as an unattributed net
//                       flow and reported (AaveSeriesCheck).
// Past a series' last row the fill holds the last observed state (fill.ts forward fill); a query there sets
// `usedAfterLastRow` on the adapter so the replay can carry the hold label and its proxy side.

import type { FillBound } from '../common/contracts.ts';
import type { Proxy } from '../schema.ts';
import type { ExternalLiquidityFn } from '../membrane/curatorVault.ts';
import type { BlockFlows, Fill } from '../venues/fill.ts';
import { createFill } from '../venues/fill.ts';
import type { E3Flow, E3Utilization, E4Flow, E4MarketState, E4MetaMorphoState } from '../sources/chain.ts';
import { units } from '../sources/chain.ts';

// ---------------------------------------------------------------------------------------------------------------
// Series
// ---------------------------------------------------------------------------------------------------------------

export interface VenueSeries {
  venueId: string;
  rows: BlockFlows[];
  /** Block → timestamp of every row. */
  ts: Map<number, number>;
  firstBlock: number;
  lastBlock: number;
  /** Proxy level of values read from this series (hourly series: 'hourly'). */
  proxy: Proxy;
  /** Proxy level of a value held past lastBlock. */
  heldProxy: Proxy;
  labels: string[];
}

/** Walk series flows are the block's net change (only end-of-block walk values are pulled). */
export const WALK_FLOWS_NET = 'walk_flows_net_per_block' as const;
/** Hold past a series' last row: the last observed liquidity, no flows (fill.ts forward fill). Labeled on the replay. */
export const HELD_AFTER_LAST_ROW = 'venue_liquidity_held_after_last_row' as const;
/**
 * ASSUMPTION for a venue liquidity value held past the last pulled row: holding ignores later drawdowns in a stress
 * event, so it is the optimistic side (spec §7.1 proxy order). Replays that read it carry it.
 */
export const HELD_PROXY: Proxy = 'bound_best';
/**
 * The worst side of the same unknown (spec §7.2: "a model that cannot run at a block writes two rows that differ only in
 * proxy"): past its last pulled row the venue pays nothing (Λ = 0, as in 0.1.0's worst bound). A choice; with HELD_PROXY
 * it brackets every later block.
 */
export const HELD_WORST_LIQUIDITY_USD = 0;
export const HELD_WORST_PROXY: Proxy = 'bound_worst';
export const HELD_AFTER_LAST_ROW_WORST = 'venue_liquidity_zero_after_last_row' as const;

/**
 * The worst-side copy of a series: one extra row at lastBlock + 1 with Λ_start = HELD_WORST_LIQUIDITY_USD and no flows,
 * so the fill forward-fills zero liquidity past the pull end. lastBlock stays the pulled data's last block (a query past
 * it still sets usedAfterLastRow).
 */
export function heldWorstSeries(s: VenueSeries): VenueSeries {
  const last = s.rows[s.rows.length - 1]!;
  const lastTs = s.ts.get(last.block);
  if (lastTs === undefined) throw new Error(`heldWorstSeries: no timestamp for ${s.venueId} block ${last.block}`);
  const ts = new Map(s.ts);
  ts.set(last.block + 1, lastTs + 12); // one 12 s slot later (post-merge slot time); only exit curves read series ts
  return {
    ...s, rows: [...s.rows, { block: last.block + 1, startLiquidity: HELD_WORST_LIQUIDITY_USD, inflows: 0, withdraws: 0, borrows: 0 }],
    ts, heldProxy: HELD_WORST_PROXY, labels: [...s.labels, HELD_AFTER_LAST_ROW_WORST],
  };
}

function finish(venueId: string, rows: BlockFlows[], ts: Map<number, number>, proxy: Proxy, labels: string[]): VenueSeries {
  rows.sort((a, b) => a.block - b.block);
  if (rows.length === 0) throw new Error(`liquidity: ${venueId} has no rows`);
  return { venueId, rows, ts, firstBlock: rows[0]!.block, lastBlock: rows[rows.length - 1]!.block, proxy, heldProxy: HELD_PROXY, labels };
}

export interface MorphoSeriesCheck { gridRows: number; maxAbsMismatchUsd: number; blocks: number }

/**
 * A Morpho Blue market's series: start at the first market_state row; every block with logs gets gross flows; grid rows
 * without logs keep zero flows. `toBlock` caps the log range (the flows pull ends at t0 + 7,200 blocks).
 */
export function morphoMarketSeries(venueId: string, market: string, state: readonly E4MarketState[], flows: readonly E4Flow[],
  decimals: number, toBlock: number): { series: VenueSeries; check: MorphoSeriesCheck } {
  const st = state.filter((r) => r.market === market && r.block <= toBlock).sort((a, b) => a.block - b.block);
  if (st.length === 0) throw new Error(`morphoMarketSeries: no state for ${market}`);
  const first = st[0]!;
  const avail = (r: E4MarketState): number => units(r.available_raw, decimals);
  const ts = new Map<number, number>();
  for (const r of st) ts.set(r.block, r.ts);
  const per = new Map<number, { inflows: number; withdraws: number; borrows: number }>();
  for (const f of flows) {
    if (f.market !== market || f.block <= first.block || f.block > toBlock) continue;
    const a = per.get(f.block) ?? { inflows: 0, withdraws: 0, borrows: 0 };
    ts.set(f.block, f.ts);
    switch (f.kind) {
      case 'supply': a.inflows += units(f.assets_raw!, decimals); break;
      case 'repay': a.inflows += units(f.assets_raw!, decimals); break;
      case 'liquidate': a.inflows += units(f.repaid_assets_raw!, decimals); break;
      case 'withdraw': a.withdraws += units(f.assets_raw!, decimals); break;
      case 'borrow': a.borrows += units(f.assets_raw!, decimals); break;
      case 'supply_collateral': case 'withdraw_collateral': break;
      default: throw new Error(`morphoMarketSeries: unknown flow kind ${f.kind}`);
    }
    per.set(f.block, a);
  }
  const blocks = [...new Set([...per.keys(), ...st.map((r) => r.block)])].sort((a, b) => a - b);
  const stateAt = new Map(st.map((r) => [r.block, r]));
  const rows: BlockFlows[] = [];
  let cur = avail(first);
  let mismatch = 0;
  let grid = 0;
  for (const b of blocks) {
    const f = per.get(b) ?? { inflows: 0, withdraws: 0, borrows: 0 };
    if (b === first.block) { rows.push({ block: b, startLiquidity: cur, inflows: 0, withdraws: 0, borrows: 0 }); continue; }
    const start = cur;
    // Liquidity cannot go negative; a withdraw above it would have reverted (the logs are complete, so it never is).
    const end = start + f.inflows - f.withdraws - f.borrows;
    rows.push({ block: b, startLiquidity: Math.max(0, start), inflows: f.inflows, withdraws: f.withdraws, borrows: f.borrows });
    cur = end;
    const s = stateAt.get(b);
    if (s) {
      grid++;
      mismatch = Math.max(mismatch, Math.abs(avail(s) - end));
      cur = avail(s); // re-anchor on the observed state
    }
  }
  return {
    series: finish(venueId, rows, ts, 'none', ['venue_liquidity:morpho_market_flows_exact']),
    check: { gridRows: grid, maxAbsMismatchUsd: mismatch, blocks: rows.length },
  };
}

/** A MetaMorpho vault's queue-walk series (every block pulled), flows = net change per block. */
export function walkSeries(venueId: string, rowsIn: readonly E4MetaMorphoState[], decimals: number): VenueSeries {
  const st = [...rowsIn].sort((a, b) => a.block - b.block);
  const ts = new Map<number, number>();
  const rows: BlockFlows[] = [];
  let prev: number | null = null;
  for (const r of st) {
    ts.set(r.block, r.ts);
    const w = units(r.walk_liquidity_raw, decimals);
    if (prev === null) rows.push({ block: r.block, startLiquidity: w, inflows: 0, withdraws: 0, borrows: 0 });
    else {
      const d = w - prev;
      rows.push({ block: r.block, startLiquidity: prev, inflows: Math.max(0, d), withdraws: Math.max(0, -d), borrows: 0 });
    }
    prev = w;
  }
  return finish(venueId, rows, ts, 'none', [`venue_liquidity:${WALK_FLOWS_NET}`]);
}

/** An hourly liquidity series (net flows between rows; proxy 'hourly', spec §7.2). */
export function hourlySeries(venueId: string, pts: readonly { block: number; ts: number; liquidity: number }[]): VenueSeries {
  const st = [...pts].sort((a, b) => a.block - b.block);
  const ts = new Map<number, number>();
  const rows: BlockFlows[] = [];
  let prev: number | null = null;
  for (const p of st) {
    ts.set(p.block, p.ts);
    if (prev === null) rows.push({ block: p.block, startLiquidity: p.liquidity, inflows: 0, withdraws: 0, borrows: 0 });
    else {
      const d = p.liquidity - prev;
      rows.push({ block: p.block, startLiquidity: prev, inflows: Math.max(0, d), withdraws: Math.max(0, -d), borrows: 0 });
    }
    prev = p.liquidity;
  }
  return finish(venueId, rows, ts, 'hourly', ['venue_liquidity:hourly_net']);
}

export interface AaveSeriesCheck { blocks: number; residualBlocks: number; maxAbsResidualUsd: number; sumAbsResidualUsd: number }

/**
 * An Aave v3 reserve's series: Λ = virtualUnderlyingBalance at the end of every state-changing block; gross flows from
 * the Pool logs. VUB effects (aave-v3-origin@8305565ae3 SupplyLogic, BorrowLogic, LiquidationLogic, FlashLoanLogic):
 * supply +amount; withdraw −amount; borrow −amount; repay +amount unless repaid with aTokens; LiquidationCall: +debt
 * covered when the reserve is the debt asset, −collateral when it is the collateral asset and receiveAToken is false;
 * FlashLoan +premium.
 */
export function aaveReserveSeries(venueId: string, util: readonly E3Utilization[], flows: readonly E3Flow[], decimals: number,
  reserve: string): { series: VenueSeries; check: AaveSeriesCheck } {
  const st = [...util].sort((a, b) => a.block - b.block);
  const res = reserve.toLowerCase();
  const per = new Map<number, { inflows: number; withdraws: number; borrows: number }>();
  for (const f of flows) {
    const a = per.get(f.block) ?? { inflows: 0, withdraws: 0, borrows: 0 };
    const amt = (v: string | null): number => (v === null ? 0 : units(v, decimals));
    switch (f.kind) {
      case 'supply': a.inflows += amt(f.amount_raw); break;
      case 'withdraw': a.withdraws += amt(f.amount_raw); break;
      case 'borrow': a.borrows += amt(f.amount_raw); break;
      case 'repay': if (f.use_atokens !== true) a.inflows += amt(f.amount_raw); break;
      case 'flash_loan': a.inflows += amt(f.premium_raw); break;
      case 'liquidation': {
        if (f.debt_asset !== null && f.debt_asset.toLowerCase() === res) a.inflows += amt(f.debt_to_cover_raw);
        if (f.collateral_asset !== null && f.collateral_asset.toLowerCase() === res && f.receive_atoken === false) a.withdraws += amt(f.liquidated_collateral_raw);
        break;
      }
      default: throw new Error(`aaveReserveSeries: unknown flow kind ${f.kind}`);
    }
    per.set(f.block, a);
  }
  const ts = new Map<number, number>();
  const rows: BlockFlows[] = [];
  let prev: number | null = null;
  let resid = 0;
  let residSum = 0;
  let residBlocks = 0;
  for (const u of st) {
    ts.set(u.block, u.ts);
    const end = units(u.vub_raw, decimals);
    if (prev === null) { rows.push({ block: u.block, startLiquidity: end, inflows: 0, withdraws: 0, borrows: 0 }); prev = end; continue; }
    const f = per.get(u.block) ?? { inflows: 0, withdraws: 0, borrows: 0 };
    const implied = prev + f.inflows - f.withdraws - f.borrows;
    const r = end - implied;
    // Interest accrual does not move VUB; a residual is an effect the decoded logs miss (deficit cover, rounding).
    const tol = 1e-6 * Math.max(1, end);
    let inflows = f.inflows;
    let withdraws = f.withdraws;
    if (Math.abs(r) > tol) {
      residBlocks++;
      resid = Math.max(resid, Math.abs(r));
      residSum += Math.abs(r);
      if (r > 0) inflows += r; else withdraws += -r;
    }
    rows.push({ block: u.block, startLiquidity: prev, inflows, withdraws, borrows: f.borrows });
    prev = end;
  }
  return {
    series: finish(venueId, rows, ts, 'none', ['venue_liquidity:aave_vub_gross_flows']),
    check: { blocks: rows.length, residualBlocks: residBlocks, maxAbsResidualUsd: resid, sumAbsResidualUsd: residSum },
  };
}

// ---------------------------------------------------------------------------------------------------------------
// The DV entry's liquidity function (one per replay)
// ---------------------------------------------------------------------------------------------------------------

/**
 * A stateful §6.3 fill for one replay's DV entry. `exec` answers the CuratorVault's cumulative in-block request
 * without committing (a clone of the committed fill); `commit` advances the fill on a committed withdrawal (wire it
 * to the queue entry's onExternalCommit). So other claimants in the block and later blocks see Membrane's earlier
 * pulls (spec §6.3 "minus Membrane's earlier pulls").
 */
export class FillLiquidity {
  readonly series: VenueSeries;
  readonly rule: FillBound;
  private readonly fill: Fill;
  private readonly committed = new Map<number, number>();
  private lastCommitBlock = -Infinity;
  /**
   * A scratch clone of the committed fill advanced (no Membrane request) to just before `block`. Queries at or after
   * `block` clone this instead of the committed fill, so a keeper probing every tick does not replay every loader row
   * since the last commit on each probe (the fill is deterministic, so the answer is identical). Dropped on commit.
   */
  private advanced: { fill: Fill; block: number } | null = null;
  usedAfterLastRow = false;
  queries = 0;

  constructor(series: VenueSeries, rule: FillBound) {
    this.series = series;
    this.rule = rule;
    this.fill = createFill(rule, series.rows);
  }

  private note(block: number): void {
    if (block > this.series.lastBlock) this.usedAfterLastRow = true;
  }

  /** What a cumulative in-block request of `cumUsd` gets at `block` (≤ cumUsd), given the committed history. */
  query(block: number, cumUsd: number): number {
    this.queries++;
    this.note(block);
    if (block < this.lastCommitBlock) throw new Error(`FillLiquidity: query at block ${block} before committed block ${this.lastCommitBlock}`);
    const c = this.committed.get(block) ?? 0;
    const x = cumUsd - c;
    if (!(x > 0)) return Math.max(0, cumUsd);
    return c + this.advancedTo(block).clone().request(block, x).filled;
  }

  private advancedTo(block: number): Fill {
    if (this.advanced === null || block < this.advanced.block) this.advanced = { fill: this.fill.clone(), block: -Infinity };
    if (block > this.advanced.block) {
      this.advanced.fill.advanceTo(block);
      this.advanced.block = block;
    }
    return this.advanced.fill;
  }

  commit(block: number, usd: number): void {
    if (!(usd > 0)) return;
    this.note(block);
    this.fill.request(block, usd);
    this.advanced = null;
    this.committed.set(block, (this.committed.get(block) ?? 0) + usd);
    this.lastCommitBlock = block;
  }

  exec: ExternalLiquidityFn = (block, cum) => this.query(block, cum);
  onCommit = (block: number, usd: number): void => this.commit(block, usd);
}

// ---------------------------------------------------------------------------------------------------------------
// Exit curves (spec §7.2 build_exit_curve): cumulative returnable for a standing request
// ---------------------------------------------------------------------------------------------------------------

export interface ExitCurvePoint { windowS: number; endBlock: number; returnableUsd: number; usedAfterLastRow: boolean }

/**
 * A DV that needs `needUsd` from the venue requests its remaining need at every series row from `startBlock` on
 * (first-come inside Membrane does not apply: one request stream). Returns the cumulative amount withdrawn by the last
 * row at or before each window end (start ts + window_s).
 */
export function exitCurve(series: VenueSeries, rule: FillBound, startBlock: number, needUsd: number, windowsS: readonly number[]): ExitCurvePoint[] {
  const startTs = series.ts.get(startBlock);
  if (startTs === undefined) throw new Error(`exitCurve: start block ${startBlock} is not a row of ${series.venueId}`);
  const blocks = series.rows.map((r) => r.block).filter((b) => b >= startBlock);
  const f = createFill(rule, series.rows);
  let got = 0;
  const out: ExitCurvePoint[] = [];
  const ws = [...windowsS].sort((a, b) => a - b);
  let wi = 0;
  const emit = (endBlock: number, after: boolean): void => {
    out.push({ windowS: ws[wi]!, endBlock, returnableUsd: got, usedAfterLastRow: after });
    wi++;
  };
  let lastBlock = startBlock;
  for (const b of blocks) {
    const t = series.ts.get(b)!;
    while (wi < ws.length && t > startTs + ws[wi]!) emit(lastBlock, false);
    if (wi >= ws.length) break;
    const rem = needUsd - got;
    if (rem > 0) got += f.request(b, rem).filled;
    lastBlock = b;
  }
  while (wi < ws.length) emit(lastBlock, startTs + ws[wi]! > (series.ts.get(series.lastBlock) ?? 0));
  return out;
}
