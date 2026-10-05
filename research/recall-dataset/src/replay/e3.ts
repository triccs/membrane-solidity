// E3 replay (spec §5 E3 role, §4.5 SALR, §4.6 rate scenarios, §6.2 pool model, §11 steps 3–5): the KelpDAO rsETH
// exploit and the Aave v3 Core USDC utilization lock, from block 24,908,285 (exploit) to 25,061,022 (the end rule's
// labeled fallback, sources/events.ts E3_CHAIN_ANCHORS). Inputs: data/chain/e3 only (sources/chain.ts); no RPC.
//
// Positions (spec §8.1 (b), §11 step 3): every Aave Core account with USD-yielding collateral and USDC/USDT variable debt
// ≥ $1,000 at the start block (positions_start, 336). The looper cells use the PURE USD loops: every collateral leg in the
// USD family (E3_USD_FAMILY: USDe, sUSDe, eUSDe, the PTs, and USD stables). Accounts that also post volatile collateral
// (BTC, ETH, …) are kept in `positions` as cluster `EV-3/aave/mixed_collateral/<collateral>` and are not scored: their
// health factor follows prices this pull does not hold.
//
// Membrane counterpart (spec §11 step 5): the same USD collateral basket at C = the account's equity, L by ltv_map,
// P = D in a synthetic USDC CuratorVault whose DV sits on Aave Core USDC (aEthUSDC, the `aave-v3` DV variant; spec §11
// step 3) or, as the venue sensitivity, on steakUSDC (the largest MetaMorpho USDC vault at the start block). USDT
// borrowers' counterparts use the same USDC venues (B3: no USDT DV), venue_proxy = true. The recall is "buffer only"
// whenever the reserve is fully utilized: the §6.3 fill bound on the reserve's observed per-block
// virtualUnderlyingBalance and gross flows (liquidity.ts aaveReserveSeries) is what the DV's request gets, after other
// withdrawers and borrowers; the B1 code probe (USDC.balanceOf(aToken)) is modeled on the baseline policy.
// The Membrane oracle for this collateral is spec §8.2's P0 proxy (`membrane_core`, always safe, bound_best):
// convertToAssets of the collateral token (sUSDe, syrupUSDT, sDAI: observed every 25 blocks, data/chain/e3/underlying_prices)
// × the 3,600 s TWAP of its underlying's USD price on the deepest Curve USDe pool (E3_UNDERLYING_TWAP_S; USDe-family legs),
// or $1 for a USDT / DAI / USDC underlying (E3_STABLE_UNDERLYING_USD); a PT accretes linearly to par at maturity on top.
// NAV marks (SALR, the incumbent's HF path) use the same rates without the market TWAP.
//
// Incumbent (spec §8.2): the Aave loop pays the OBSERVED variable borrow index (reserve_state, exact at every pulled
// block) on its USDC / USDT debt; its health factor path is checked for HF < 1 under Aave's own pricing (USDe-family
// priced off USDT/USD, the reserve's oracle_px_usd), and the observed LiquidationCall logs of these accounts are counted.

import type { FillBound, PricePath, SaleModel, Tick } from '../common/contracts.ts';
import type { OraclePathRow, PositionRow, Proxy, ReplayRow, VenueRow, VenueStateRow } from '../schema.ts';
import { syntheticVaultId } from '../membrane/curatorVault.ts';
import { DV_BUFFER_BPS } from '../membrane/params.ts';
import { constantSale } from '../membrane/mocks.ts';
import { clusterPositions, ltvBand } from '../sources/clusters.ts';
import type { ClusterSummary } from '../sources/clusters.ts';
import { CHAIN_ID, E3_ADDRESSES, E3_CHAIN_ANCHORS, TOKENS, aaveVenueId } from '../sources/events.ts';
import { loadChainTable, units } from '../sources/chain.ts';
import type { ChainLoadOptions, E3PositionStart, E3ReserveState } from '../sources/chain.ts';
import { aaveReserveSeries, heldWorstSeries, hourlySeries, HELD_PROXY, HELD_AFTER_LAST_ROW, HELD_WORST_PROXY } from './liquidity.ts';
import { makeStepPath, twap, valueAt } from './paths.ts';
import type { StepPath } from './paths.ts';
import { ETHENA_FAMILY_RE, USD_YIELDING_BEYOND_SPEC } from '../sources/pull/e3/constants.ts';
import type { AaveSeriesCheck, VenueSeries } from './liquidity.ts';
import { CLASS_POINTS, RECALL_ASK_FAMILY, RECALL_TO_B, RECALL_TO_CURE } from './grid.ts';
import type { ClassPoint, RateSet } from './grid.ts';
import type { PolicyScenario } from '../schema.ts';
import { ratesFor } from './grid.ts';
import {
  CV_VARIANT, PROXY_SIDES_MIXED, canBreach, lineCoverage, membraneCounterpart, minPriceablePx, rowsForRun, runMembraneOnce,
} from './membraneRun.ts';
import type { Counterpart, Member, MembraneRun, PairedBy, RowDiag, RowsOut } from './membraneRun.ts';
import { assertSameOutcome } from './membraneRun.ts';
import { CARRY_BRIDGE_PROXY } from '../membrane/carryCoverage.ts';
import { RATE_NOT_IN_ENGINE, incumbentSalrBps, scenarioIntegrals, variantKey } from './rates.ts';
import type { AprStep, CalmPoint, RateVariant, ScenarioIntegrals } from './rates.ts';
import { cellKeyHash, replayId } from './rows.ts';
import type { ProxyEntry } from './rows.ts';
import { SIZE_1X } from './grid.ts';

// ---------------------------------------------------------------------------------------------------------------
// Named constants
// ---------------------------------------------------------------------------------------------------------------

/**
 * USD-family collateral symbols (a pure USD loop posts only these, or a PT-*): the spec §11 step 3 set, the USD-yielding
 * Core reserves the spec lists do not name (USD_YIELDING_BEYOND_SPEC: syrupUSDT, sDAI, eUSDe; the puller discovers them
 * too, so discovery and scoring agree), and USD stables.
 */
export const E3_USD_FAMILY: ReadonlySet<string> = new Set(['USDe', 'sUSDe', ...USD_YIELDING_BEYOND_SPEC, 'USDT', 'USDC', 'PYUSD', 'USDS', 'DAI', 'USDtb', 'GHO', 'RLUSD']);
/** Label on rows whose account posts a USD_YIELDING_BEYOND_SPEC collateral (outside the spec's list; spec-change request). */
export const USD_YIELDING_OUTSIDE_SPEC_LIST = 'usd_yielding_outside_spec_list' as const;
export function isE3UsdFamily(symbol: string): boolean {
  return E3_USD_FAMILY.has(symbol) || symbol.startsWith('PT-');
}
export const E3_START = E3_CHAIN_ANCHORS.exploit;
export const E3_END = E3_CHAIN_ANCHORS.end;
export const E3_USDC = TOKENS.USDC.toLowerCase();
export const E3_USDT = TOKENS.USDT.toLowerCase();
export const E3_AAVE_USDC_VENUE = aaveVenueId(CHAIN_ID.ethereum, TOKENS.USDC);
export const E3_AAVE_USDT_VENUE = aaveVenueId(CHAIN_ID.ethereum, TOKENS.USDT);
export const E3_STEAK_VENUE = `metamorpho:${CHAIN_ID.ethereum}:${E3_ADDRESSES.metamorphoUsdcLargest}`;
export type E3VenueKind = 'aave_usdc' | 'steakusdc';
export const E3_VENUE_ID: Readonly<Record<E3VenueKind, string>> = { aave_usdc: E3_AAVE_USDC_VENUE, steakusdc: E3_STEAK_VENUE };
/** USDC decimals (read on chain by the puller: data/chain/e3/metamorpho_hourly asset_decimals; reserves_start). */
export const E3_USDC_DECIMALS = 6;
/** Keeper-clock tick for the E3 window (MODELING CHOICE): hourly over the 21 days; no Membrane position breaches. */
export const E3_TICK_STEP_S = 3600;
/** E3 keeper latencies (one value: no counterpart breaches on the path, so latency cannot change an outcome). */
export const E3_K_FIRST_S: readonly number[] = [600];
export const E3_K_EXP_S: readonly number[] = [3600];
/** Spec §8.2 P0: the underlying's USD price on its deepest pool, time-weighted over 3,600 s (the deployed Oracle's TWAP). */
export const E3_UNDERLYING_TWAP_S = 3600;
/** The USDe leg of membrane_core: the 3,600 s TWAP of the deepest Curve USDe pool's mid (underlying_prices; quote at $1). */
export const E3_USDE_TWAP_BASIS = 'membrane_core_usde_curve_mid_twap3600_sampled_25_blocks' as const;
/** ASSUMPTION (not chain-backed): a USDT / DAI / USDC underlying (syrupUSDT, sDAI, stables) is $1 in membrane_core. */
export const E3_STABLE_UNDERLYING_USD = 1;
/** Vault collateral NAV: the pulled convertToAssets rate (underlying_prices vault_rates, every 25 blocks), step-held between samples. */
export const VAULT_RATE_BASIS = 'vault_rate_observed_every_25_blocks' as const;
/** ASSUMPTION: a PT's value accretes linearly from its start price (AaveOracle) to par at maturity (Aave's own PT oracle
 *  is a linear discount × USDT/USD, data/chain/e1 findings; Pendle state for these PTs is not pulled). */
export const PT_LINEAR_BASIS = 'pt_linear_to_par_at_maturity' as const;
/** ASSUMPTION: the incumbent account's collateral legs share one liquidation threshold (the account's weighted LT). */
export const E3_UNIFORM_LT = 'hf_path_uniform_account_lt' as const;
/** ASSUMPTION: debt other than USDC/USDT (GHO, USDtb, …) is held flat at its start value. */
export const E3_OTHER_DEBT_FLAT = 'other_debt_held_flat' as const;
/** ASSUMPTION (only if a counterpart ever sells): a constant 50 bps sell-wall discount (no USDe depth curve pulled for E3; underlying_prices holds 1-unit quotes only). */
export const E3_SALE_DISCOUNT_PROXY = 0.005;
/** The worst side of the same unknown when a run sells (spec §7.2 pair): a 2% discount (a choice: 4× the best side). */
export const E3_SALE_DISCOUNT_WORST = 0.02;
/** The release writes no holding days for E3: no closed-position history was pulled (positions_start open_ts null). */
export const E3_HOLDING_DAYS = null;
/** Spec: the Membrane oracle for non-PT collateral is the P0 proxy membrane_core, proxy bound_best (spec §8.2). */
export const E3_ORACLE_PROXY: Proxy = 'bound_best';
/**
 * MODELING CHOICE: the "full lock" exit-curve start = the first state-changing block at or after the exploit with Core USDC
 * utilization ≥ 99.9% (the threshold the E3 daily table and RESULTS use for lock days). The lock onset anchor (first block
 * above optimal) is kept as a start too.
 */
export const E3_LOCK_UTILIZATION = 0.999;

const MONTHS: Readonly<Record<string, number>> = { JAN: 0, FEB: 1, MAR: 2, APR: 3, MAY: 4, JUN: 5, JUL: 6, AUG: 7, SEP: 8, OCT: 9, NOV: 10, DEC: 11 };
/** PT maturity from its symbol (PT-<underlying>-<D><MON><YYYY>, 00:00 UTC). */
export function ptMaturityTs(symbol: string): number {
  const m = /-(\d{1,2})([A-Z]{3})(\d{4})$/.exec(symbol);
  if (!m) throw new Error(`ptMaturityTs: cannot parse ${symbol}`);
  const mon = MONTHS[m[2]!];
  if (mon === undefined) throw new Error(`ptMaturityTs: month ${m[2]}`);
  return Date.UTC(Number(m[3]), mon, Number(m[1])) / 1000;
}

// ---------------------------------------------------------------------------------------------------------------
// Inputs
// ---------------------------------------------------------------------------------------------------------------

interface IndexPath { ts: number[]; idx: number[]; rate: number[] }

function indexPath(rows: readonly E3ReserveState[], field: 'variable_borrow_index_ray' | 'liquidity_index_ray', rateField: 'borrow_rate' | 'supply_rate'): IndexPath {
  const s = [...rows].sort((a, b) => a.block - b.block);
  return { ts: s.map((r) => r.ts), idx: s.map((r) => units(r[field], 27)), rate: s.map((r) => r[rateField]) };
}

/** Index at ts: the last pulled index × (1 + rate·Δt) (Aave's linear growth between updates is within float noise here). */
function indexAt(p: IndexPath, ts: number): number {
  let lo = 0;
  let hi = p.ts.length - 1;
  if (ts <= p.ts[0]!) return p.idx[0]!;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (p.ts[mid]! <= ts) lo = mid; else hi = mid - 1;
  }
  return p.idx[lo]! * (1 + (p.rate[lo]! * (ts - p.ts[lo]!)) / (365 * 86_400));
}

function seriesAt(ts: readonly number[], v: readonly number[], t: number): number {
  let lo = 0;
  let hi = ts.length - 1;
  if (t <= ts[0]!) return v[0]!;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (ts[mid]! <= t) lo = mid; else hi = mid - 1;
  }
  return v[lo]!;
}

export interface E3Basket { symbol: string; usd: number; maturityTs: number | null; discount0: number }

export interface E3Subject {
  key: string;
  row: PositionRow;
  chain: E3PositionStart;
  basket: E3Basket[];
  collateralUsd: number;
  equityUsd: number;
  usdcDebt: number;
  usdtDebt: number;
  otherDebt: number;
}

/** Collateral marks of one E3 run: vault rates per symbol, the USDe mid (USD), both step paths over sample times. */
export interface E3Marks {
  startTs: number;
  rates: ReadonlyMap<string, StepPath>;
  usdeMid: StepPath;
  /** USDe 3,600 s TWAP at the start (the denominator of the oracle ratio). */
  usdeTwap0: number;
}

export interface E3Inputs {
  subjects: E3Subject[];
  marks: E3Marks;
  /** USDe mid samples (block, ts, mid) for the oracle_paths rows. */
  usdeSamples: readonly { block: number; ts: number; mid: number }[];
  /** Every positions_start row as a PositionRow (pure loops clustered; mixed-collateral accounts labeled). */
  positions: PositionRow[];
  clusters: ClusterSummary[];
  mixed: number;
  startTs: number;
  endTs: number;
  ticks: { block: number; ts: number }[];
  susdeApr: number;
  usdcBorrow: IndexPath;
  usdtBorrow: IndexPath;
  usdcSupply: IndexPath;
  usdcOracle: { ts: number[]; px: number[] };
  usdtOracle: { ts: number[]; px: number[] };
  venueApr: Record<E3VenueKind, AprStep[]>;
  y0: Record<E3VenueKind, number>;
  venueSeries: Record<E3VenueKind, VenueSeries>;
  aaveCheck: AaveSeriesCheck;
  /** First block at or after the exploit with Core USDC utilization ≥ E3_LOCK_UTILIZATION (null if none in the pull). */
  fullLock: { block: number; ts: number } | null;
  /** B1 probe excess: USDC.balanceOf(aToken) − virtualUnderlyingBalance at the latest reserve_state row ≤ block. */
  b1Excess: (block: number) => number;
  calmDaily: readonly { ts: number; susde: number; usdcBorrow: number; usdtBorrow: number; usdcSupply: number; mmSharePrice: number }[];
  observedLiquidationsOfLoopers: number;
  reserveRows: readonly E3ReserveState[];
}

/** Ratio of a collateral leg's value (NAV mark, spec §6.4) at ts to its start value: the observed vault rate, or a PT's linear accretion. */
export function legNavRatio(b: E3Basket, m: E3Marks, ts: number): number {
  const r = m.rates.get(b.symbol);
  if (r) return valueAt(r, ts) / valueAt(r, m.startTs);
  if (b.symbol.startsWith('PT-') && b.maturityTs !== null) {
    const tau0 = b.maturityTs - m.startTs;
    if (!(tau0 > 0)) return 1;
    const tau = Math.max(0, b.maturityTs - ts);
    return (1 - b.discount0 * (tau / tau0)) / (1 - b.discount0);
  }
  return 1;
}

/** True when a leg's underlying is USDe (an Ethena-family symbol: USDe, sUSDe, eUSDe and the PTs on them). */
export function usdeUnderlying(symbol: string): boolean {
  return ETHENA_FAMILY_RE.test(symbol);
}

/** USDe's 3,600 s TWAP at ts over its value at the start (1 for a non-USDe underlying, E3_STABLE_UNDERLYING_USD). */
export function underlyingRatio(symbol: string, m: E3Marks, ts: number): number {
  return usdeUnderlying(symbol) ? twap(m.usdeMid, ts, E3_UNDERLYING_TWAP_S) / m.usdeTwap0 : 1;
}

/** Basket value ratio (Σ usd_i × ratio_i / Σ usd_i): NAV marks, or the membrane_core oracle (NAV × the underlying TWAP). */
export function basketRatio(basket: readonly E3Basket[], m: E3Marks, ts: number, mode: 'nav' | 'oracle'): number {
  let num = 0;
  let den = 0;
  for (const b of basket) {
    num += b.usd * legNavRatio(b, m, ts) * (mode === 'oracle' ? underlyingRatio(b.symbol, m, ts) : 1);
    den += b.usd;
  }
  return den > 0 ? num / den : 1;
}

/** Collateral marks from underlying_prices: each vault's convertToAssets rate and the USDe pool mid as step paths. */
export function e3Marks(rows: readonly { ts: number; usde_usd_mid: number | null; vault_rates: Readonly<Record<string, number>> }[], startTs: number): E3Marks {
  const mids = rows.filter((r) => r.usde_usd_mid !== null).map((r) => ({ ts: r.ts, v: r.usde_usd_mid as number }));
  if (mids.length === 0) throw new Error('e3: underlying_prices has no USDe mid');
  const usdeMid = makeStepPath(mids);
  const syms = new Set(rows.flatMap((r) => Object.keys(r.vault_rates)));
  const rates = new Map<string, StepPath>([...syms].map((k) => [k, makeStepPath(rows.filter((r) => r.vault_rates[k] !== undefined).map((r) => ({ ts: r.ts, v: r.vault_rates[k]! })))]));
  return { startTs, rates, usdeMid, usdeTwap0: twap(usdeMid, startTs, E3_UNDERLYING_TWAP_S) };
}

export function loadE3Inputs(opts: ChainLoadOptions & { clusterFilter?: (id: string) => boolean } = {}): E3Inputs {
  const pos = loadChainTable('e3', 'positions_start', opts);
  const reserves = loadChainTable('e3', 'reserves_start', opts);
  const pxStart = new Map(reserves.map((r) => [r.symbol, r.oracle_price_usd]));
  const usdtPx0 = pxStart.get('USDT');
  if (usdtPx0 === undefined) throw new Error('e3: no USDT price at start');
  const startTs = E3_START.ts;
  const endTs = E3_END.ts;
  const rows: PositionRow[] = [];
  const pureRows: PositionRow[] = [];
  const byKey = new Map<string, E3PositionStart>();
  let mixed = 0;
  for (const p of pos) {
    byKey.set(p.position_key, p);
    const row: PositionRow = {
      position_key: p.position_key, event_id: 'EV-3', protocol: 'aave', chain_id: p.chain_id, venue_id: p.venue_id,
      wallet_hash: p.wallet_hash, collateral: p.collateral, debt_asset: p.debt_asset, ltv: p.ltv, lltv_or_lt: p.lltv_or_lt,
      size_usd: p.size_usd, deployed_usd: null, cluster_id: '', open_ts: null, close_ts: null,
    };
    if (p.collateral_assets.every((a) => isE3UsdFamily(a.symbol))) pureRows.push(row);
    else { mixed++; rows.push({ ...row, cluster_id: `EV-3/aave/mixed_collateral/${p.collateral}` }); }
  }
  const cl = clusterPositions(pureRows);
  rows.push(...cl.rows);
  for (const e of cl.excluded) rows.push({ ...e.row, cluster_id: `EV-3/aave/${e.row.collateral}/not_looper:${e.reason}` });
  const subjects: E3Subject[] = [];
  for (const row of cl.rows) {
    if (opts.clusterFilter && !opts.clusterFilter(row.cluster_id)) continue;
    const p = byKey.get(row.position_key)!;
    const basket: E3Basket[] = p.collateral_assets.map((a) => {
      if (!a.symbol.startsWith('PT-')) return { symbol: a.symbol, usd: a.usd, maturityTs: null, discount0: 0 };
      const px = pxStart.get(a.symbol);
      if (px === undefined) throw new Error(`e3: no start price for ${a.symbol}`);
      const mat = ptMaturityTs(a.symbol);
      // Discount to par relative to the USDT/USD leg Aave prices the PT from.
      return { symbol: a.symbol, usd: a.usd, maturityTs: mat, discount0: mat > startTs ? Math.max(0, 1 - px / usdtPx0) : 0 };
    });
    const usdc = p.usdc_debt_usd;
    const usdt = p.usdt_debt_usd;
    subjects.push({ key: p.position_key, row, chain: p, basket, collateralUsd: p.collateral_usd,
      equityUsd: p.collateral_usd - p.debt_usd, usdcDebt: usdc, usdtDebt: usdt, otherDebt: p.other_debt_usd });
  }
  const rs = loadChainTable('e3', 'reserve_state', opts);
  const usdcRows = rs.filter((r) => r.venue_id === E3_AAVE_USDC_VENUE);
  const usdtRows = rs.filter((r) => r.venue_id === E3_AAVE_USDT_VENUE);
  const calm = loadChainTable('e3', 'calm_history', opts).filter((r) => r.grid === 'daily').sort((a, b) => a.ts - b.ts);
  const c0 = calm[0]!;
  const c1 = calm[calm.length - 1]!;
  const susdeApr = Math.pow(c1.susde_usde_per_share / c0.susde_usde_per_share, (365 * 86_400) / (c1.ts - c0.ts)) - 1;
  const up = [...loadChainTable('e3', 'underlying_prices', opts)].sort((a, b) => a.block - b.block);
  const marks = e3Marks(up, startTs);
  const usdeSamples = up.filter((r) => r.usde_usd_mid !== null).map((r) => ({ block: r.block, ts: r.ts, mid: r.usde_usd_mid as number }));
  // Ticks: hourly from start to end, plus the end.
  const util = loadChainTable('e3', 'usdc_utilization', opts);
  const blockTs = [...util].sort((a, b) => a.block - b.block);
  const blockAtTs = (ts: number): number => {
    let lo = 0;
    let hi = blockTs.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (blockTs[mid]!.ts <= ts) lo = mid; else hi = mid - 1;
    }
    return blockTs[lo]!.block;
  };
  const ticks: { block: number; ts: number }[] = [{ block: E3_START.block, ts: startTs }];
  for (let t = startTs + E3_TICK_STEP_S; t < endTs; t += E3_TICK_STEP_S) ticks.push({ block: Math.max(blockAtTs(t), ticks[ticks.length - 1]!.block), ts: t });
  ticks.push({ block: E3_END.block, ts: endTs });
  // Venue APR paths: Aave USDC supply rate (every pulled row); steakUSDC share-price growth hour over hour.
  const supplySteps: AprStep[] = [...usdcRows].sort((a, b) => a.block - b.block).map((r) => ({ ts: r.ts, apr: r.supply_rate }));
  const mmh = loadChainTable('e3', 'metamorpho_hourly', opts).slice().sort((a, b) => a.block - b.block);
  const mmSteps: AprStep[] = [];
  for (let i = 1; i < mmh.length; i++) {
    const dt = mmh[i]!.ts - mmh[i - 1]!.ts;
    if (dt > 0) mmSteps.push({ ts: mmh[i - 1]!.ts, apr: Math.pow(mmh[i]!.share_price / mmh[i - 1]!.share_price, (365 * 86_400) / dt) - 1 });
  }
  const at = (steps: AprStep[], ts: number): number => seriesAt(steps.map((s) => s.ts), steps.map((s) => s.apr), ts);
  const flows = loadChainTable('e3', 'flows', opts);
  const aave = aaveReserveSeries(E3_AAVE_USDC_VENUE, util, flows, E3_USDC_DECIMALS, TOKENS.USDC);
  const steak = hourlySeries(E3_STEAK_VENUE, mmh.map((r) => ({ block: r.block, ts: r.ts, liquidity: r.queue_walk_available })));
  const ub = [...usdcRows].sort((a, b) => a.block - b.block);
  const b1Excess = (block: number): number => {
    let lo = 0;
    let hi = ub.length - 1;
    if (block < ub[0]!.block) return 0;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (ub[mid]!.block <= block) lo = mid; else hi = mid - 1;
    }
    return Math.max(0, ub[lo]!.underlying_balance - ub[lo]!.available_liq);
  };
  const lockRow = blockTs.find((r) => r.block >= E3_START.block && r.utilization >= E3_LOCK_UTILIZATION);
  const fullLock = lockRow ? { block: lockRow.block, ts: lockRow.ts } : null;
  const loopUsers = new Set(subjects.map((s) => s.chain.user.toLowerCase()));
  const obsLiq = flows.filter((f) => f.kind === 'liquidation' && f.user !== null && loopUsers.has(f.user.toLowerCase())
    && f.block >= E3_START.block && f.block <= E3_END.block).length;
  return {
    subjects, marks, usdeSamples, positions: rows, clusters: cl.clusters, mixed, startTs, endTs, ticks, susdeApr,
    usdcBorrow: indexPath(usdcRows, 'variable_borrow_index_ray', 'borrow_rate'),
    usdtBorrow: indexPath(usdtRows, 'variable_borrow_index_ray', 'borrow_rate'),
    usdcSupply: indexPath(usdcRows, 'liquidity_index_ray', 'supply_rate'),
    usdcOracle: { ts: ub.map((r) => r.ts), px: ub.map((r) => r.oracle_px_usd) },
    usdtOracle: { ts: [...usdtRows].sort((a, b) => a.block - b.block).map((r) => r.ts), px: [...usdtRows].sort((a, b) => a.block - b.block).map((r) => r.oracle_px_usd) },
    venueApr: { aave_usdc: supplySteps, steakusdc: mmSteps },
    y0: { aave_usdc: at(supplySteps, startTs), steakusdc: at(mmSteps, startTs) },
    venueSeries: { aave_usdc: aave.series, steakusdc: steak }, aaveCheck: aave.check, b1Excess, fullLock,
    calmDaily: calm.map((r) => ({ ts: r.ts, susde: r.susde_usde_per_share, usdcBorrow: r.usdc_borrow_rate, usdtBorrow: r.usdt_borrow_rate,
      usdcSupply: r.usdc_supply_rate, mmSharePrice: r.mm_share_price })),
    observedLiquidationsOfLoopers: obsLiq, reserveRows: rs,
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Incumbent rows (Aave loop): observed borrow index, HF path, SALR
// ---------------------------------------------------------------------------------------------------------------

export interface E3IncumbentCheck {
  loopers: number;
  minHf: number;
  belowOne: number;
  observedLiquidations: number;
  medianSalrBps: number | null;
  borrowGrowth: { usdc: number; usdt: number };
}

export interface E3IncumbentOut { rows: ReplayRow[]; salr: Map<string, number>; check: E3IncumbentCheck }

export function e3IncumbentRows(inp: E3Inputs): E3IncumbentOut {
  const rows: ReplayRow[] = [];
  const salr = new Map<string, number>();
  const gU = indexAt(inp.usdcBorrow, inp.endTs) / indexAt(inp.usdcBorrow, inp.startTs);
  const gT = indexAt(inp.usdtBorrow, inp.endTs) / indexAt(inp.usdtBorrow, inp.startTs);
  const usdcPx0 = seriesAt(inp.usdcOracle.ts, inp.usdcOracle.px, inp.startTs);
  const usdtPx0 = seriesAt(inp.usdtOracle.ts, inp.usdtOracle.px, inp.startTs);
  let minHf = Infinity;
  let below = 0;
  for (const s of inp.subjects) {
    // HF path under Aave pricing: USD-family collateral off USDT/USD (× its NAV ratio), debt at its oracle × index growth.
    let mh = Infinity;
    for (const tk of inp.ticks) {
      const usdtR = seriesAt(inp.usdtOracle.ts, inp.usdtOracle.px, tk.ts) / usdtPx0;
      const usdcR = seriesAt(inp.usdcOracle.ts, inp.usdcOracle.px, tk.ts) / usdcPx0;
      let coll = 0;
      for (const b of s.basket) coll += b.usd * legNavRatio(b, inp.marks, tk.ts) * (b.symbol === 'USDC' ? usdcR : usdtR);
      const debt = s.usdcDebt * usdcR * (indexAt(inp.usdcBorrow, tk.ts) / indexAt(inp.usdcBorrow, inp.startTs))
        + s.usdtDebt * usdtR * (indexAt(inp.usdtBorrow, tk.ts) / indexAt(inp.usdtBorrow, inp.startTs)) + s.otherDebt;
      const hf = s.chain.health_factor * (coll / s.collateralUsd) / (debt / s.chain.debt_usd);
      if (hf < mh) mh = hf;
    }
    if (mh < minHf) minHf = mh;
    if (mh < 1) below++;
    // SALR at NAV marks (par for stables and USDe, convertToAssets for sUSDe, linear-to-par PT); debt at par × index.
    const collEnd = s.basket.reduce((a, b) => a + b.usd * legNavRatio(b, inp.marks, inp.endTs), 0);
    const debtEnd = s.usdcDebt * gU + s.usdtDebt * gT + s.otherDebt;
    const eq0 = s.collateralUsd - s.chain.debt_usd;
    const sb = incumbentSalrBps(eq0, collEnd - debtEnd);
    salr.set(s.key, sb);
    const cell = cellKeyHash({
      mechanism: 'spec', return_leg: 'n/a', stress_scenario: 'n/a', bond_scenario: 'n/a', event_id: 'EV-3', cluster_id: s.row.cluster_id,
      protocol: 'aave', collateral: s.row.collateral, venue_id: s.row.venue_id, curator_vault_id: null,
      ltv_band: ltvBand(s.row.lltv_or_lt, s.row.ltv), ltv_map: 'same_ltv', size_line: '1x', serve_rank: 'only', window_class: 'n/a',
      m_used: 'n/a', oracle_id: 'incumbent', rate_scenario: 'n/a', ov_scenario: 'n/a', tm_scenario: 'n/a', policy_scenario: 'baseline',
      borrower_policy: 'none', fill_rule: 'back', bound: 'none',
    });
    rows.push({
      replay_id: replayId(cell, s.key, null, null), cell_key: cell, mechanism: 'spec', return_leg: 'n/a', event_id: 'EV-3',
      cluster_id: s.row.cluster_id, protocol: 'aave', collateral: s.row.collateral, venue_id: s.row.venue_id, curator_vault_id: null,
      ltv: s.row.ltv, ltv_map: 'same_ltv', infeasible: false, venue_proxy: false, size_line: '1x', serve_rank: 'only',
      size_usd: s.row.size_usd, p_over_d: null, window_class: 'n/a', m_used: 'n/a', m_value: null, oracle_id: 'incumbent',
      rate_scenario: 'n/a', stress_scenario: 'n/a', bond_scenario: 'n/a', ov_scenario: 'n/a', tm_scenario: 'n/a',
      policy_scenario: 'baseline', borrower_policy: 'none', fill_rule: 'back', k_first_s: null, k_exp_s: null,
      t_breach_ts: null, t_arm_ts: null, t_sale_ts: null, breach_to_sale_s: null, n_calls: 0, cured: null, cure_margin_usd: null,
      r_cure_usd: null, r_liq_usd: null, recalled_usd: 0, recall_rolled_back_usd: 0, raised_ltv_revert: false,
      conversion_revert_ban: false, landing_ltv: null, exposed_usd: 0, exposed_consistent_usd: null, rc: null, keeper_fee_usd: 0,
      stipend_usd: 0, protocol_fee_usd: 0, transmuter_fee_usd: 0, cdt_stranded_usd: 0, liq_discount_usd: 0, bad_debt_usd: 0,
      venue_banned: false, bond_required_usd: null, bridge_required_usd: null, salr_bps: sb, calm_gap_bps_yr: null,
      holding_days_median: E3_HOLDING_DAYS, proxy: 'none', proxy_err_usd: null, bound: 'none',
    });
  }
  const sv = [...salr.values()].sort((a, b) => a - b);
  if (below > 0) throw new Error(`e3: ${below} incumbent loops reach HF < 1 on the modeled path; wire the Aave rule liquidator before publishing`);
  return {
    rows, salr,
    check: { loopers: inp.subjects.length, minHf, belowOne: below, observedLiquidations: inp.observedLiquidationsOfLoopers,
      medianSalrBps: sv.length ? sv[sv.length >> 1]! : null, borrowGrowth: { usdc: gU - 1, usdt: gT - 1 } },
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Membrane cells
// ---------------------------------------------------------------------------------------------------------------

export interface E3GridBlock {
  id: string;
  description: string;
  classes: readonly ClassPoint[];
  ltvMaps: readonly ('same_ltv' | 'same_buffer')[];
  legs: readonly ('master' | 'carry')[];
  venues: readonly E3VenueKind[];
  fills: readonly FillBound[];
  rates: RateSet;
  /** baseline and the recall-ask scenarios (grid.ts RECALL_ASK_FAMILY); omitted = baseline only. */
  policies?: readonly PolicyScenario[];
}

/**
 * E3 runs the recall ask in every block: baseline (master today: up to the whole debt), recall_to_B (the owner's
 * direction of 2026-10-05, OQ-18, not built: up to D − B·C) and recall_to_cure (the lower bound). Every venue, leg, fill
 * bound and rate scenario of the baseline grid; cheap, because most E3 counterparts never breach (no engine run).
 */
export const E3_POLICIES: readonly PolicyScenario[] = ['baseline', RECALL_TO_B, RECALL_TO_CURE];

export const E3_RELEASE_GRID: readonly E3GridBlock[] = [
  { id: 'e3_core', description: 'Aave Core USDC venue, every class/M point and LTV map, master and carry, every rate scenario, back; baseline, recall_to_B (owner direction 2026-10-05, not built), recall_to_cure',
    classes: CLASS_POINTS, ltvMaps: ['same_ltv', 'same_buffer'], legs: ['master', 'carry'], venues: ['aave_usdc'], fills: ['back'], rates: 'all', policies: E3_POLICIES },
  { id: 'e3_venue_steakusdc', description: 'venue sensitivity: steakUSDC (largest MetaMorpho USDC vault), master, every rate scenario, back; baseline, recall_to_B, recall_to_cure',
    classes: CLASS_POINTS, ltvMaps: ['same_ltv', 'same_buffer'], legs: ['master'], venues: ['steakusdc'], fills: ['back'], rates: 'all', policies: E3_POLICIES },
  { id: 'e3_fill_bounds', description: 'the other §6.3 fill bounds on Aave Core USDC, master, every rate scenario; baseline, recall_to_B, recall_to_cure',
    classes: CLASS_POINTS, ltvMaps: ['same_ltv', 'same_buffer'], legs: ['master'], venues: ['aave_usdc'], fills: ['front', 'prorata'], rates: 'all', policies: E3_POLICIES },
];

export interface E3CellSpec { block: string; cls: ClassPoint; ltvMap: 'same_ltv' | 'same_buffer'; leg: 'master' | 'carry'; venue: E3VenueKind; fill: FillBound; policy: PolicyScenario; rates: readonly RateVariant[] }

export function expandE3Grid(blocks: readonly E3GridBlock[]): E3CellSpec[] {
  const out: E3CellSpec[] = [];
  const seen = new Set<string>();
  for (const b of blocks) for (const cls of b.classes) for (const ltvMap of b.ltvMaps) for (const leg of b.legs) for (const venue of b.venues)
    for (const fill of b.fills) for (const policy of b.policies ?? ['baseline' as const]) {
      if (!RECALL_ASK_FAMILY.has(policy)) throw new Error(`expandE3Grid: policy ${policy} is not an E3 policy`);
      const k = [cls.windowClass, cls.M, ltvMap, leg, venue, fill, policy].join('|');
      if (seen.has(k)) continue;
      seen.add(k);
      out.push({ block: b.id, cls, ltvMap, leg, venue, fill, policy, rates: ratesFor(b.rates, leg) });
    }
  return out;
}

/** The E3 bound-pairing family: every E3 policy is in RECALL_ASK_FAMILY, so the family is the spec without its policy. */
export function e3PairingFamilyKey(c: E3CellSpec): string {
  return [c.cls.windowClass, c.cls.M, c.ltvMap, c.leg, c.venue, c.fill].join('|');
}

export interface E3MembraneOutput {
  rows: ReplayRow[]; delta: Map<string, number>; labelCounts: Map<string, number>;
  /** replay_id → the run's diagnostic (call rows only; RESULTS "Recall ask"). */
  diag: Map<string, RowDiag>;
  /** cell_key of every row (both sides) whose (spec, cluster) group is paired only by a recall-ask sibling (PairedBy 'sibling'). */
  siblingPairedCells: Set<string>;
  stats: { cells: number; replays: number; infeasibleRows: number; engineRuns: number; shortcutRuns: number; worstRuns: number; pairedGroups: number; mixedSideRows: number;
    siblingPairedGroups: Record<string, number>; ownPairedGroups: Record<string, number> };
}

/** The membrane_core price path of one basket (start price 1 per basket unit). */
export function basketPath(inp: E3Inputs, basket: readonly E3Basket[]): PricePath {
  const ticks: Tick[] = inp.ticks.map((t) => {
    const px = basketRatio(basket, inp.marks, t.ts, 'oracle');
    return { block: t.block, ts: t.ts, collateralPx: px, marketPx: px };
  });
  return { id: 'EV-3:membrane_core', ticks, proxy: E3_ORACLE_PROXY, proxyErrUsd: null };
}

/** Calm points of one account (spec §11 Material): basket yield, blended borrow rate, the venue's supply APR. */
export function e3CalmPoints(inp: E3Inputs, s: E3Subject, venue: E3VenueKind): CalmPoint[] {
  const out: CalmPoint[] = [];
  const d = inp.calmDaily;
  const debt = s.usdcDebt + s.usdtDebt + s.otherDebt;
  const coll = s.basket.reduce((a, b) => a + b.usd, 0);
  for (let i = 1; i < d.length; i++) {
    const dt = d[i]!.ts - d[i - 1]!.ts;
    const yr = (365 * 86_400) / dt;
    const susde = Math.pow(d[i]!.susde / d[i - 1]!.susde, yr) - 1;
    let y = 0;
    for (const b of s.basket) {
      let r = 0;
      if (b.symbol === 'sUSDe') r = susde;
      else if (b.symbol.startsWith('PT-') && b.maturityTs !== null && b.maturityTs > inp.startTs) {
        r = b.discount0 / (1 - b.discount0) / ((b.maturityTs - inp.startTs) / (365 * 86_400));
      }
      y += (b.usd / coll) * r;
    }
    // Other debt (GHO, USDtb, …) priced at the USDC borrow rate (E3_OTHER_DEBT_FLAT holds its balance; its calm rate is
    // not pulled).
    const borrow = debt > 0 ? (s.usdcDebt * d[i]!.usdcBorrow + s.usdtDebt * d[i]!.usdtBorrow + s.otherDebt * d[i]!.usdcBorrow) / debt : 0;
    const venueApr = venue === 'aave_usdc' ? d[i]!.usdcSupply : Math.pow(d[i]!.mmSharePrice / d[i - 1]!.mmSharePrice, yr) - 1;
    out.push({ ts: d[i]!.ts, collateralApr: y, borrowApr: borrow, venueApr });
  }
  return out;
}

export function runE3Cells(inp: E3Inputs, inc: E3IncumbentOut, cells: readonly E3CellSpec[]): E3MembraneOutput {
  const out: RowsOut = { rows: [], delta: new Map(), diag: new Map() };
  const labelCounts = new Map<string, number>();
  const stats: E3MembraneOutput['stats'] = { cells: 0, replays: 0, infeasibleRows: 0, engineRuns: 0, shortcutRuns: 0, worstRuns: 0, pairedGroups: 0, mixedSideRows: 0,
    siblingPairedGroups: {}, ownPairedGroups: {} };
  const bump = (m: Record<string, number>, k: string): void => { m[k] = (m[k] ?? 0) + 1; };
  const add = (ls: Iterable<string>): void => { for (const l of new Set(ls)) labelCounts.set(l, (labelCounts.get(l) ?? 0) + 1); };
  const integralCache = new Map<string, ScenarioIntegrals>();
  const integralsFor = (venue: E3VenueKind) => (v: RateVariant): ScenarioIntegrals => {
    const k = `${venue}|${variantKey(v)}`;
    let x = integralCache.get(k);
    if (!x) { x = scenarioIntegrals(inp.venueApr[venue], inp.y0[venue], v); integralCache.set(k, x); }
    return x;
  };
  const paths = new Map<string, PricePath>();
  const membersOf = new Map<string, { s: E3Subject; m: Member; path: PricePath; calm: Record<E3VenueKind, CalmPoint[]> }[]>();
  for (const s of inp.subjects) {
    const pk = s.basket.map((b) => `${b.symbol}:${b.usd}`).join(',');
    let path = paths.get(pk);
    if (!path) { path = basketPath(inp, s.basket); paths.set(pk, path); }
    // SALR at NAV marks (the oracle's market TWAP is not a NAV mark; spec §4.5, §6.4)
    const navEnd = basketRatio(s.basket, inp.marks, inp.endTs, 'nav');
    const m: Member = {
      key: s.key, clusterId: s.row.cluster_id, ltvI: s.row.ltv, lltvI: s.row.lltv_or_lt, equityUsd: s.equityUsd, navStart: 1, navEnd,
      calm: [], incumbentSalrBps: inc.salr.get(s.key) ?? null, holdingDaysMedian: E3_HOLDING_DAYS,
    };
    const a = membersOf.get(s.row.cluster_id) ?? [];
    a.push({ s, m, path, calm: { aave_usdc: e3CalmPoints(inp, s, 'aave_usdc'), steakusdc: e3CalmPoints(inp, s, 'steakusdc') } });
    membersOf.set(s.row.cluster_id, a);
  }
  const cellSet = new Set<string>();
  const siblingPairedCells = new Set<string>();
  const sale: SaleModel = constantSale(E3_SALE_DISCOUNT_PROXY);
  const saleWorst: SaleModel = constantSale(E3_SALE_DISCOUNT_WORST);
  const worstSeries = { aave_usdc: heldWorstSeries(inp.venueSeries.aave_usdc), steakusdc: heldWorstSeries(inp.venueSeries.steakusdc) };
  // Pairing families (e3PairingFamilyKey): baseline, recall_to_B and recall_to_cure of the same cell share one bound
  // decision per cluster, so their cell keys differ only in policy_scenario (spec §7.2; grid.ts RECALL_ASK_FAMILY).
  const familyOrder: E3CellSpec[][] = [];
  const familyBy = new Map<string, E3CellSpec[]>();
  for (const spec of cells) {
    const k = e3PairingFamilyKey(spec);
    let f = familyBy.get(k);
    if (!f) { f = []; familyBy.set(k, f); familyOrder.push(f); }
    f.push(spec);
  }
  interface Item { s: E3Subject; member: Member; path: PricePath; cp: Counterpart; cov: ReturnType<typeof lineCoverage>; best: MembraneRun | null; worst: MembraneRun | null; kf: number | null; ke: number | null }
  for (const family of familyOrder) {
    const spec0 = family[0]!;
    const venueId = E3_VENUE_ID[spec0.venue];
    const series = inp.venueSeries[spec0.venue];
    for (const [clusterId, members] of membersOf) {
      const groups = family.map((spec) => ({
        spec, items: [] as Item[], own: false,
        runSpec: { cls: spec.cls, ltvMap: spec.ltvMap, leg: spec.leg, policy: spec.policy, size: SIZE_1X, fill: spec.fill, tm: 'TM-unbound' as const },
      }));
      const runOne = (g: (typeof groups)[number], it: Item, side: 'best' | 'worst'): MembraneRun => runMembraneOnce(it.s.key, clusterId, it.cp, g.runSpec, it.kf!, it.ke!, null, {
        path: it.path, px0: 1, coarseFromTs: inp.startTs, venueSeries: side === 'best' ? series : worstSeries[g.spec.venue], venueId,
        sale: side === 'best' ? sale : saleWorst, probeExcess: g.spec.venue === 'aave_usdc' ? inp.b1Excess : undefined,
      });
      for (const g of groups) {
        const spec = g.spec;
        for (const { s, m, path, calm } of members) {
          const member: Member = { ...m, calm: calm[spec.venue] };
          const cp = membraneCounterpart(member.lltvI, member.ltvI, member.equityUsd, spec.ltvMap, spec.cls.M);
          const cov = lineCoverage(spec.leg, cp, SIZE_1X, null);
          if (!cp.feasible) { g.items.push({ s, member, path, cp, cov, best: null, worst: null, kf: null, ke: null }); continue; }
          const breach = canBreach(cp, spec.cls.M, 1, minPriceablePx(path));
          for (const kf of E3_K_FIRST_S) for (const ke of E3_K_EXP_S) {
            const it: Item = { s, member, path, cp, cov, best: null, worst: null, kf, ke };
            if (breach) {
              it.best = runOne(g, it, 'best');
              stats.engineRuns++;
              if (it.best.usedHeldLiquidity || it.best.saleRead) g.own = true;
            } else stats.shortcutRuns++;
            g.items.push(it);
          }
        }
      }
      const paired = groups.some((g) => g.own);
      for (const g of groups) {
        const spec = g.spec;
        const runSpec = g.runSpec;
        const items = g.items;
        const pairedBy: PairedBy = paired ? (g.own ? 'own' : 'sibling') : null;
        if (paired) {
          stats.pairedGroups++;
          bump(g.own ? stats.ownPairedGroups : stats.siblingPairedGroups, spec.policy);
          for (const it of items) {
            if (!it.best) continue;
            it.worst = runOne(g, it, 'worst');
            stats.worstRuns++;
            if (!g.own) assertSameOutcome(it.best, it.worst, `E3 ${spec.policy} ${clusterId} ${it.s.key}`);
          }
        }
        for (const it of items) {
          const isUsdt = it.s.row.debt_asset !== 'USDC';
          const ctx = {
            event: 'EV-3' as const, oracle: 'membrane_core' as const, collateral: it.s.row.collateral, venueId, venueProxy: isUsdt,
            curatorVaultId: syntheticVaultId(clusterId, venueId, CV_VARIANT), startTs: inp.startTs, endTs: inp.endTs,
            integrals: integralsFor(spec.venue), y0: inp.y0[spec.venue],
          };
          const base = {
            member: it.member, cp: it.cp, spec: runSpec, rates: spec.rates, pathProxy: it.path.proxy, venueProxy: series.proxy,
            px0: 1, bond: it.cov.bond, bridge: it.cov.bridge, bridgeProxy: CARRY_BRIDGE_PROXY, ctx, out, kFirstS: it.kf, kExpS: it.ke,
          };
          const sides: { bound: 'none' | 'best' | 'worst'; run: MembraneRun | null }[] = paired
            ? [{ bound: 'best', run: it.best }, { bound: 'worst', run: it.worst }] : [{ bound: 'none', run: it.best }];
          const outside = it.s.basket.some((b) => USD_YIELDING_BEYOND_SPEC.includes(b.symbol));
          for (const side of sides) {
            const worst = side.bound === 'worst';
            const b2 = out.rows.length;
            const r = rowsForRun({
              ...base, run: side.run, bound: side.bound, pairedBy, heldProxy: worst ? HELD_WORST_PROXY : HELD_PROXY,
              saleProxies: [worst ? 'bound_worst' : 'bound_best'],
            });
            const n = out.rows.length - b2;
            if (!it.cp.feasible) stats.infeasibleRows += n; else stats.replays += n;
            if (r.mixedSides) stats.mixedSideRows += n;
            for (const row of out.rows.slice(b2)) { cellSet.add(row.cell_key); if (pairedBy === 'sibling') siblingPairedCells.add(row.cell_key); }
            if (worst) continue; // label counts: one per run of the best / none side
            if (!it.cp.feasible) { add([`infeasible:${it.cp.reason}`, ...(outside ? [USD_YIELDING_OUTSIDE_SPEC_LIST] : [])]); continue; }
            const ls = [`fill_rule:${spec.fill}`, RATE_NOT_IN_ENGINE, E3_USDE_TWAP_BASIS, VAULT_RATE_BASIS, `venue:${spec.venue}`];
            if (it.s.basket.some((b) => b.symbol.startsWith('PT-'))) ls.push(PT_LINEAR_BASIS);
            if (it.s.basket.some((b) => !usdeUnderlying(b.symbol))) ls.push('membrane_core_stable_underlying_at_1');
            if (outside) ls.push(USD_YIELDING_OUTSIDE_SPEC_LIST);
            if (isUsdt) ls.push('venue_substituted:usdt_debt_on_usdc_venue (B3)');
            if (side.run) { ls.push(...side.run.labels); if (side.run.usedHeldLiquidity) ls.push(HELD_AFTER_LAST_ROW); if (side.run.saleRead) ls.push('sale:e3_constant_discount'); }
            if (it.cp.aboveB) ls.push('ltv_above_B_feasible_on_master');
            if (r.mixedSides) ls.push(PROXY_SIDES_MIXED);
            add(ls);
          }
        }
      }
    }
  }
  stats.cells = cellSet.size;
  return { rows: out.rows, delta: out.delta, diag: out.diag!, siblingPairedCells, labelCounts, stats };
}

/**
 * EV-3 oracle_paths rows (spec §7.1 lists membrane_core): the USDe leg of membrane_core at every keeper tick — price_usd =
 * the 3,600 s TWAP of the deepest Curve USDe pool's mid, market_px_usd = the mid in force at the tick. A collateral's
 * own path is its convertToAssets rate × this (USDe family) or $1 (stable underlying); the PK (event_id, oracle_id, block)
 * holds one path per oracle, so the per-collateral products are not written (spec-change request: a collateral column).
 */
export function e3OraclePathRows(inp: E3Inputs): OraclePathRow[] {
  return inp.ticks.map((t) => ({
    event_id: 'EV-3', oracle_id: 'membrane_core', block: t.block, ts: t.ts, price_usd: twap(inp.marks.usdeMid, t.ts, E3_UNDERLYING_TWAP_S),
    market_px_usd: valueAt(inp.marks.usdeMid, t.ts), unpriceable: false, proxy: E3_ORACLE_PROXY,
  }));
}

/** Lowest and highest USDe TWAP ratio (oracle leg vs its start) over the E3 ticks. */
export function e3UsdeRange(inp: E3Inputs): { min: number; max: number; minTs: number } {
  let min = Infinity;
  let max = -Infinity;
  let minTs = inp.startTs;
  for (const t of inp.ticks) {
    const r = underlyingRatio('USDe', inp.marks, t.ts);
    if (r < min) { min = r; minTs = t.ts; }
    if (r > max) max = r;
  }
  return { min, max, minTs };
}

/** Largest LTV drift MR-DESIGN debt accrual adds over the window (rates.ts RATE_NOT_IN_ENGINE): max a × Δt. */
export function e3RateDrift(inp: E3Inputs): number {
  let maxA = 0;
  for (const s of inp.venueApr.aave_usdc) maxA = Math.max(maxA, 0.01 + 0.17 * (s.apr - inp.y0.aave_usdc));
  return (Math.min(1, maxA) * (inp.endTs - inp.startTs)) / (365 * 86_400);
}

// ---------------------------------------------------------------------------------------------------------------
// venues / venue_state / proxies
// ---------------------------------------------------------------------------------------------------------------

export function e3VenueRows(inp: E3Inputs): VenueRow[] {
  const rows: VenueRow[] = [
    { venue_id: E3_AAVE_USDC_VENUE, chain_id: CHAIN_ID.ethereum, layer: 'external', protocol: 'aave-v3', dv_variant: null, parent_venue_id: null,
      queue_index: null, adapter_type: 'aave_v3_reserve (Core)', asset: 'USDC', exit_asset: 'USDC', exit_chain: [], exit_path: 'Pool.withdraw',
      maturity_ts: null, underlying: 'USDC', band: 'instant', membrane_reachable: true, fill_rule_contractual: 'none', venue_cap_usd: null,
      aum_cap_usd: null, dv_buffer_bps: null },
    { venue_id: E3_AAVE_USDT_VENUE, chain_id: CHAIN_ID.ethereum, layer: 'external', protocol: 'aave-v3', dv_variant: null, parent_venue_id: null,
      queue_index: null, adapter_type: 'aave_v3_reserve (Core)', asset: 'USDT', exit_asset: 'USDT', exit_chain: [], exit_path: 'Pool.withdraw',
      maturity_ts: null, underlying: 'USDT', band: 'instant', membrane_reachable: false, fill_rule_contractual: 'none', venue_cap_usd: null,
      aum_cap_usd: null, dv_buffer_bps: null },
    { venue_id: E3_STEAK_VENUE, chain_id: CHAIN_ID.ethereum, layer: 'external', protocol: 'metamorpho', dv_variant: null, parent_venue_id: null,
      queue_index: null, adapter_type: 'metamorpho_v1.0 (steakUSDC)', asset: 'USDC', exit_asset: 'USDC', exit_chain: [], exit_path: 'MetaMorpho.withdraw (queue walk)',
      maturity_ts: null, underlying: 'USDC', band: 'instant', membrane_reachable: true, fill_rule_contractual: 'none', venue_cap_usd: null,
      aum_cap_usd: null, dv_buffer_bps: null },
  ];
  for (const v of ['aave_usdc', 'steakusdc'] as const) {
    rows.push({ venue_id: `dv-${E3_VENUE_ID[v]}`, chain_id: CHAIN_ID.ethereum, layer: 'dv', protocol: 'membrane',
      dv_variant: v === 'aave_usdc' ? 'aave-v3' : 'erc4626', parent_venue_id: E3_VENUE_ID[v], queue_index: 0,
      adapter_type: v === 'aave_usdc' ? 'DeploymentVaultAaveV3 over Core USDC' : 'DeploymentVault4626 over steakUSDC', asset: 'USDC',
      exit_asset: 'USDC', exit_chain: [E3_VENUE_ID[v]], exit_path: 'DV.withdraw → venue', maturity_ts: null, underlying: 'USDC', band: 'instant',
      membrane_reachable: true, fill_rule_contractual: 'none', venue_cap_usd: null, aum_cap_usd: null, dv_buffer_bps: DV_BUFFER_BPS });
  }
  for (const c of inp.clusters) for (const v of ['aave_usdc', 'steakusdc'] as const) {
    rows.push({ venue_id: syntheticVaultId(c.cluster_id, E3_VENUE_ID[v], CV_VARIANT), chain_id: CHAIN_ID.ethereum, layer: 'curator_vault',
      protocol: 'membrane', dv_variant: null, parent_venue_id: null, queue_index: null, adapter_type: 'CuratorVault (synthetic, spec §6.1)',
      asset: 'USDC', exit_asset: 'CDT', exit_chain: [`dv-${E3_VENUE_ID[v]}`, E3_VENUE_ID[v]], exit_path: 'repayUserDebt: CDT buffer → idle → DV → Transmuter',
      maturity_ts: null, underlying: 'USDC', band: 'instant', membrane_reachable: true, fill_rule_contractual: 'none', venue_cap_usd: null,
      aum_cap_usd: 100_000, dv_buffer_bps: DV_BUFFER_BPS });
  }
  return rows;
}

/** venue_state: every pulled Aave reserve row (USDC grid + event rows; USDT hourly, proxy hourly) and steakUSDC hourly. */
export function e3VenueStateRows(inp: E3Inputs, opts: ChainLoadOptions = {}): VenueStateRow[] {
  const out: VenueStateRow[] = [];
  for (const r of inp.reserveRows) {
    out.push({
      venue_id: r.venue_id, block: r.block, ts: r.ts, tx_index_range: r.tx_index_range, supply: r.supply, borrow: r.borrow,
      available_liq: r.available_liq, underlying_balance: r.underlying_balance, deficit: r.deficit, utilization: r.utilization,
      supply_rate: r.supply_rate, borrow_rate: r.borrow_rate, optimal_usage_ratio: r.optimal_usage_ratio, paused: r.paused, frozen: r.frozen,
      active: r.active, borrowing_enabled: r.borrowing_enabled, accrued_to_treasury: r.accrued_to_treasury, supply_cap: r.supply_cap,
      borrow_cap: r.borrow_cap, queue_depth: null, cooldown_s: null, ln_implied_rate: null, mid_px_usd: null, nav_px_usd: null,
      depth_curve: null, cdt_buffer: null, usdc_idle: null, proxy: r.venue_id === E3_AAVE_USDT_VENUE ? 'hourly' : 'none', proxy_err_usd: null,
    });
  }
  for (const r of loadChainTable('e3', 'metamorpho_hourly', opts)) {
    out.push({
      venue_id: E3_STEAK_VENUE, block: r.block, ts: r.ts, tx_index_range: null, supply: r.total_assets, borrow: null,
      available_liq: r.queue_walk_available, underlying_balance: null, deficit: null, utilization: null, supply_rate: null, borrow_rate: null,
      optimal_usage_ratio: null, paused: null, frozen: null, active: null, borrowing_enabled: null, accrued_to_treasury: null,
      supply_cap: null, borrow_cap: null, queue_depth: null, cooldown_s: null, ln_implied_rate: null, mid_px_usd: null, nav_px_usd: null,
      depth_curve: null, cdt_buffer: null, usdc_idle: null, proxy: 'hourly', proxy_err_usd: null,
    });
  }
  return out;
}

export function e3ProxyEntries(inp: E3Inputs, drift: number): ProxyEntry[] {
  return [
    { id: 'e3_membrane_oracle', side: E3_ORACLE_PROXY, value: `membrane_core = convertToAssets (${VAULT_RATE_BASIS}) × the ${E3_UNDERLYING_TWAP_S} s TWAP of USDe on its deepest Curve pool (${E3_USDE_TWAP_BASIS}; USDe-family legs); ${PT_LINEAR_BASIS}`, appliesTo: 'every EV-3 Membrane replay (spec §8.2: always safe, bound_best)', source: 'data/chain/e3/underlying_prices; e3.ts basketPath' },
    { id: 'e3_stable_underlying', side: 'label', value: `USDT / DAI / USDC underlyings (syrupUSDT, sDAI, stables) at $${E3_STABLE_UNDERLYING_USD} in membrane_core`, appliesTo: 'EV-3 replays with such a leg (label membrane_core_stable_underlying_at_1)', source: 'e3.ts E3_STABLE_UNDERLYING_USD' },
    { id: 'e3_sale', side: 'bound_best', value: `constant ${E3_SALE_DISCOUNT_PROXY * 1e4} bps sell-wall discount (no USDe depth curve pulled: underlying_prices holds 1-unit quotes only); paired with a ${E3_SALE_DISCOUNT_WORST * 1e4} bps worst side (bound = worst rows) when a run reads the sale`, appliesTo: 'EV-3 runs that read the sale model', source: 'e3.ts E3_SALE_DISCOUNT_PROXY / E3_SALE_DISCOUNT_WORST' },
    { id: 'e3_usd_yielding_outside_spec_list', side: 'label', value: `${USD_YIELDING_BEYOND_SPEC.join(', ')}: USD-yielding Core reserves the spec §8.1 (b) / §11 step 3 lists do not name; discovered and scored (spec-change request)`, appliesTo: `EV-3 rows of accounts posting them (label ${USD_YIELDING_OUTSIDE_SPEC_LIST})`, source: 'sources/pull/e3/constants.ts USD_YIELDING_BEYOND_SPEC' },
    { id: 'e3_venue_liquidity', side: 'label', value: `Aave Core USDC virtualUnderlyingBalance at every state-changing block with gross Pool flows (residual blocks ${inp.aaveCheck.residualBlocks}, max residual $${inp.aaveCheck.maxAbsResidualUsd.toFixed(2)})`, appliesTo: 'EV-3 replays on aave_usdc and the Aave exit curves', source: 'liquidity.ts aaveReserveSeries' },
    { id: 'e3_steakusdc_hourly', side: 'hourly', value: 'steakUSDC queue walk sampled hourly (net flows between samples)', appliesTo: 'EV-3 replays on steakusdc and its exit curves', source: 'data/chain/e3/metamorpho_hourly' },
    { id: 'e3_b1_probe', side: 'label', value: 'DeploymentVaultAaveV3 code probe = min(aToken balance, USDC.balanceOf(aToken)) (B1), excess over virtualUnderlyingBalance from the latest reserve_state row', appliesTo: 'EV-3 aave_usdc replays (baseline)', source: 'spec §3.3 B1' },
    { id: 'e3_uniform_lt', side: 'label', value: E3_UNIFORM_LT, appliesTo: 'EV-3 incumbent HF path', source: 'e3.ts' },
    { id: 'e3_other_debt', side: 'label', value: E3_OTHER_DEBT_FLAT, appliesTo: 'EV-3 incumbent rows with non-USDC/USDT debt', source: 'e3.ts' },
    { id: 'e3_holding_days', side: 'label', value: 'not pulled (no closed-position history before the start block): holding_days_median null; Material decided only where ΔSALR and the calm gap share a sign', appliesTo: 'every EV-3 row', source: 'e3.ts E3_HOLDING_DAYS' },
    { id: 'e3_calm_window', side: 'label', value: `${inp.calmDaily.length} daily calm points (30 days; the spec asks for 90)`, appliesTo: 'EV-3 calm_gap_bps_yr', source: 'data/chain/e3/calm_history' },
    { id: 'e3_rate_drift', side: 'label', value: `MR-DESIGN debt accrual is not in the engine: largest LTV drift over the window ${(drift * 100).toFixed(3)}%`, appliesTo: 'EV-3 MR-DESIGN rows', source: 'rates.ts RATE_NOT_IN_ENGINE' },
    { id: 'e3_end_rule', side: 'label', value: 'EV-3 end = 25,061,022, the 1 h excursion fallback (tier rule_fallback); the strict rule is unresolved through 2026-08-17', appliesTo: 'every EV-3 row (SALR window)', source: 'sources/events.ts E3_CHAIN_ANCHORS' },
    { id: 'e3_venue_substitution', side: 'label', value: 'USDT borrowers\' counterparts deposit into the USDC venues (B3: no USDT DV); venue_proxy = true', appliesTo: 'EV-3 USDT-debt clusters', source: 'spec §11 step 3; B3' },
  ];
}
