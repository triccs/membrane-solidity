// E4 replay on the chain pull (spec §5 E4 row, §11 steps 3–4, §4.4, §4.5, §4.6, §6.1–§6.3, §8.2 incumbent legs):
// Morpho PT-reUSD-10DEC2026 loopers at t0 = block 25,829,822 (data/chain/e4/positions_t0), their observed incumbent
// outcome, and a Membrane carry counterpart per cluster member on EV-4 (the real path) and EV-4s (the synthetic
// repricing), under the oracle set of paths.ts. Inputs come only from committed files (sources/chain.ts); no RPC.
//
// Recall venue (spec §6.1, §11 step 3): one synthetic USDC CuratorVault `cv-syn-<cluster>-<venue>-b0` per cell whose
// depositors are only the size-line positions; one erc4626 DV over the MetaMorpho vault with the largest supply in the
// looper's market at t0. USDC market → bbqUSDC (V1.0, data/chain/e4/metamorpho_vaults_t0 rank 1). USDT market → bbqUSDT
// holds USDT, which no DV can hold (B3: the DV factory accepts only USDC or CDT), so USDT loopers' counterparts use
// bbqUSDC too, with `venue_proxy = true` (USDT_VENUE_SUBSTITUTION).
// The DV's external liquidity is bbqUSDC's §6.2 queue walk at every block t0 − 300 … t0 + 600 (metamorpho_largest_state)
// under the §6.3 fill bound of the cell (liquidity.ts FillLiquidity); past t0 + 600 the walk is held (HELD_AFTER_LAST_ROW,
// bound_best on the replays that read it).
// Collateral sale (spec §3.5): the sell wall's discount = the realized slippage of selling the PT on the Pendle AMM at the
// call block's state (data/chain/e4/pendle_state; venues/pendle.ts closed form), AMM only → bound_worst
// (PENDLE_AMM_ONLY_PROXY); the SY → USDC exit leg is at NAV (SY_EXIT_LEG_AT_NAV, bound_best label).

import type { SaleModel } from '../common/contracts.ts';
import { syntheticVaultId } from '../membrane/curatorVault.ts';
import {
  BAN_S_CARRY, BAN_S_MASTER, DV_BUFFER_BPS, K_POKE_S, LIQ_DEBT_MINIMUM_DEPLOY, LIQ_FEE_DEPLOY, STIPEND_REF_USD,
} from '../membrane/params.ts';
import { makeTransmuter } from '../membrane/transmuter.ts';
import {
  CARRY_BRIDGE_EXPOSURE_RULE, CARRY_BRIDGE_HORIZON_DAYS, CARRY_BRIDGE_PROXY, CARRY_BRIDGE_RATE_UNBOOTSTRAPPED, CARRY_ORDINARY_BOND_FRACTION,
} from '../membrane/carryCoverage.ts';
import type { PositionRow, Proxy, ReplayRow, TransmuterStateRow, VenueRow, VenueStateRow, OraclePathRow } from '../schema.ts';
import { PROVENANCE_LABELS } from '../schema.ts';
import { clusterPositions, ltvBand } from '../sources/clusters.ts';
import type { ClusterSummary } from '../sources/clusters.ts';
import { median } from '../sources/util.ts';
import {
  CHAIN_ID, E4_ADDRESSES, E4_ANCHORS, E4_CHAIN_ANCHORS, E4_COLLATERAL, E4_PT_EXPIRY_TS, TOKENS,
} from '../sources/events.ts';
import { chainSaltSource, loadChainTable, units } from '../sources/chain.ts';
import type { ChainLoadOptions, E4CurveState, E4Liquidation, E4PendleState, E4PositionT0 } from '../sources/chain.ts';
import { liquidationIncentiveFactor, morphoHealthFactor, morphoRuleLiquidator } from '../incumbents/morphoBlue.ts';
import { growAlongPath } from '../venues/math.ts';
import type { RateStep } from '../venues/math.ts';
import { PENDLE_AMM_ONLY_PROXY, PendleRevertError, pendleDepthAtSlippage, pendleSlippageForSale } from '../venues/pendle.ts';
import { curveGetDyTokens, curvePoolFromSpec } from '../venues/curve.ts';
import type { PendleMarketState } from '../venues/pendle.ts';
import { HELD_AFTER_LAST_ROW, HELD_PROXY, HELD_WORST_PROXY, heldWorstSeries, morphoMarketSeries, walkSeries } from './liquidity.ts';
import type { MorphoSeriesCheck, VenueSeries } from './liquidity.ts';
import {
  CALM_CAP_WINDOW, CAPPED_CAP_PROXY_SIDE, CAPPED_CAP_UNFILTERED, CAPPED_WARMUP_S, E4_EVENTS, ESA_BASELINE_APR, ESA_TWAP_S,
  LOAN_ASSET_USD, PT_ASSET_USD, TICK_SCHEDULE_EV4S, UNDERLYING_TWAP_S, buildE4Paths, coarseFromS, makeStepPath, navAt,
  oraclePathRows, seriesKey, twap,
} from './paths.ts';
import type { E4Event, E4Paths } from './paths.ts';
import type { CellSpec } from './grid.ts';
import { pairingFamilyKey } from './grid.ts';
import {
  CV_VARIANT, PROXY_SIDES_MIXED, canBreach, clusterPMed, lineCoverage, membraneCounterpart, minPriceablePx, rowsForRun, runMembraneOnce,
} from './membraneRun.ts';
import type { Counterpart, Member, MembraneRun, PairedBy, RowDiag, RowsOut } from './membraneRun.ts';
import { assertSameOutcome } from './membraneRun.ts';
import { RATE_NOT_IN_ENGINE, scenarioIntegrals, variantKey, incumbentSalrBps } from './rates.ts';
import type { AprStep, CalmPoint, RateVariant, ScenarioIntegrals } from './rates.ts';
import { cellKeyHash, replayId } from './rows.ts';
import type { ProxyEntry } from './rows.ts';

// ---------------------------------------------------------------------------------------------------------------
// Named assumptions and identifiers
// ---------------------------------------------------------------------------------------------------------------

export type E4Market = 'usdc' | 'usdt';
export const E4_MARKET_IDS: Readonly<Record<E4Market, string>> = {
  usdc: E4_ADDRESSES.marketUsdc.toLowerCase(), usdt: E4_ADDRESSES.marketUsdt.toLowerCase(),
};
export const E4_MARKET_VENUE: Readonly<Record<E4Market, string>> = {
  usdc: `morpho-blue:${CHAIN_ID.ethereum}:${E4_MARKET_IDS.usdc}`, usdt: `morpho-blue:${CHAIN_ID.ethereum}:${E4_MARKET_IDS.usdt}`,
};
export const E4_VAULT_VENUE: Readonly<Record<E4Market, string>> = {
  usdc: `metamorpho:${CHAIN_ID.ethereum}:${E4_ADDRESSES.metamorphoUsdcLargest}`,
  usdt: `metamorpho:${CHAIN_ID.ethereum}:${E4_ADDRESSES.metamorphoUsdtLargest}`,
};
/** The external venue under every E4 synthetic vault's DV: bbqUSDC (see header). */
export const E4_MEMBRANE_VENUE_ID = E4_VAULT_VENUE.usdc;
export const E4_DV_ID = `dv-${E4_MEMBRANE_VENUE_ID}`;
export const PENDLE_VENUE_ID = `pendle:${CHAIN_ID.ethereum}:${E4_ADDRESSES.pendleMarket.toLowerCase()}`;
export const CURVE_VENUE_ID = `curve:${CHAIN_ID.ethereum}:${E4_ADDRESSES.curveReUsdUsdc.toLowerCase()}`;
/** USDT-market loopers: their market's largest vault (bbqUSDT) holds USDT, which no DV can hold (B3). Substituted. */
export const USDT_VENUE_SUBSTITUTION = 'venue_substituted:usdt_market_looper_on_bbqUSDC (B3: no USDT DV)';
/** Loan-token decimals of both E4 markets (read on chain: data/chain/e4/morpho_markets loan_decimals). */
export const E4_LOAN_DECIMALS = 6;
/** Morpho oracle price scale: 1e36 × 10^(loan − collateral decimals) = 1e36 here (6/6, morpho_markets). */
export const E4_ORACLE_SCALE_DECIMALS = 36;

/** ASSUMPTION: the SY → USDC exit leg after the PT sale is valued at NAV (SY.exchangeRate); the reUSD/USDC Curve pool
 *  (~$451K TVL) and reUSD's own redemption are not chained. Optimistic for large sales → bound_best label. */
export const SY_EXIT_LEG_AT_NAV = 'sy_exit_leg_at_nav_not_chained' as const;
/**
 * ASSUMPTION, the worst side of SY_EXIT_LEG_AT_NAV (spec §7.1 "runs once on each side"): the SY the PT sale returns is
 * redeemed 1:1 to reUSD (SY.exchangeRate, pendle_state) and the reUSD is sold on the Curve reUSD/USDC pool at the call
 * block's pulled state (curve_state: the latest row at or before the block; EV-4s: the t0 row, as EV4S_PENDLE_RESERVES);
 * reUSD's own redemption is not used. A trade the pool cannot fill refuses the swap (the call reverts).
 */
export const SY_EXIT_LEG_CURVE_WORST = 'sy_exit_leg_via_curve_reusd_usdc' as const;
/** Side of SY_EXIT_LEG_CURVE_WORST in the proxy register. */
export const SY_EXIT_LEG_WORST_PROXY: Proxy = 'bound_worst';
/** ASSUMPTION (EV-4s): the Pendle AMM reserves stay at their t0 values; the AMM rate follows the synthetic path. */
export const EV4S_PENDLE_RESERVES = 'ev4s_pendle_reserves_held_at_t0' as const;
/**
 * ASSUMPTION: bbqUSDC's supply APY over each event (the external venue's y, spec §4.6) = its share-price growth over the
 * pulled block range t0 − 300 … t0 + 600, held for the rest of the window (no vault share price is pulled after).
 */
export const VENUE_APR_BASIS = 'bbqUSDC_share_price_growth_t0-300..t0+600_held' as const;
/**
 * ASSUMPTION: the incumbent's debt accrues at the market's borrow rate (market_state borrow_rate, the IRM's average
 * since lastUpdate), averaged per hour (INCUMBENT_ACCRUAL_STEP_S) to keep the rule liquidator's step search short. Over a
 * day the hourly mean changes accrued debt by < 1e-6 of debt.
 */
export const INCUMBENT_ACCRUAL_STEP_S = 3600;
/**
 * ASSUMPTION: holding_days_median per cluster = the median holding time of the closed borrow episodes in the cluster's
 * MARKET (data/chain/e4/position_episodes): closed positions carry no LTV or size band at close, so they cannot be put in
 * an LTV/size cluster. All closed episodes are within the spec's 365 days (the markets are 71 days old at t0).
 */
export const HOLDING_DAYS_BASIS = 'venue_level_closed_episodes' as const;
/** Transmuter scenario of the reference cells, and the Σ used for the TM-launch-k reference rows (spec §6.1, §4.4). */
export const E4_TM = 'TM-unbound' as const;
/** `BASE_CAP = 100_000e18` bond-free AUM per vault on master (contracts/CuratorRegistry.sol:130; spec §4.4). */
export const BASE_CAP_USD = 100_000;

// ---------------------------------------------------------------------------------------------------------------
// Inputs
// ---------------------------------------------------------------------------------------------------------------

export interface E4Subject {
  key: string;
  row: PositionRow;
  market: E4Market;
  units: number;
  debtUsd: number;
  oraclePx0: number;
  /** C_i − D_i at the Morpho oracle at t0, USD. */
  equityUsd: number;
  chain: E4PositionT0;
}

export interface E4Inputs {
  subjects: E4Subject[];
  positions: PositionRow[];
  clusters: ClusterSummary[];
  excluded: number;
  paths: E4Paths;
  liquidations: readonly E4Liquidation[];
  walk: VenueSeries;
  walkUsdt: VenueSeries;
  market: Record<E4Market, { series: VenueSeries; check: MorphoSeriesCheck }>;
  pendle: Map<number, PendleMarketState>;
  pendleRows: readonly E4PendleState[];
  /** Curve reUSD/USDC pool state (every 25th block t0 − 300 … t0 + 7,200 and hourly), for the worst-side SY exit leg. */
  curve: readonly E4CurveState[];
  /** reUSD decimals, from the pull's own raw/units columns (curve_state balance_reusd_raw / balance_reusd). */
  reusdDecimals: number;
  /** Hourly borrow APR steps per market, over [t0 − 1 h, EV-4s end]. */
  borrowSteps: Record<E4Market, RateStep[]>;
  venueApr: AprStep[];
  y0: number;
  calm: Record<E4Market, CalmPoint[]>;
  holding: Record<E4Market, { median: number | null; n: number }>;
  /** Closed-episode holding days per market (the pooled basis of a cluster's h, HOLDING_DAYS_BASIS). */
  holdingEpisodes: Record<E4Market, number[]>;
  hashSalt: 'env' | 'dev';
}

export interface E4LoadOptions extends ChainLoadOptions {
  clusterFilter?: (clusterId: string) => boolean;
}

function marketOf(venueId: string): E4Market {
  if (venueId === E4_MARKET_VENUE.usdc) return 'usdc';
  if (venueId === E4_MARKET_VENUE.usdt) return 'usdt';
  throw new Error(`e4: unknown market venue ${venueId}`);
}

/** Pendle market state at one pulled block (venues/pendle.ts PendleMarketState, whole-token units). */
export function pendleStateOf(r: E4PendleState): PendleMarketState {
  const syRate = units(r.sy_exchange_rate_raw, 6);
  const pyStored = units(r.py_index_stored_raw, 6);
  return {
    totalPt: r.total_pt_units, totalSy: units(r.total_sy_raw, 18), scalarRoot: units(r.scalar_root, 18), expiry: r.expiry,
    lnFeeRateRoot: units(r.ln_fee_rate_root, 18), reserveFeePercent: r.reserve_fee_percent,
    lastLnImpliedRate: units(r.last_ln_implied_rate_raw, 18), pyIndex: Math.max(syRate, pyStored),
  };
}

/** Hourly-mean borrow APR steps of one market (from market_state), [fromTs, toTs]. */
function hourlyBorrowSteps(rows: readonly { ts: number; borrow_rate: number }[], fromTs: number, toTs: number): RateStep[] {
  const p = makeStepPath(rows.map((r) => ({ ts: r.ts, v: r.borrow_rate })));
  const out: RateStep[] = [];
  for (let t = fromTs; t < toTs; t += INCUMBENT_ACCRUAL_STEP_S) out.push({ ts: t, apr: twap(p, t + INCUMBENT_ACCRUAL_STEP_S, INCUMBENT_ACCRUAL_STEP_S) });
  return out;
}

/** Load every E4 input from data/chain/e4 (no RPC). */
export function loadE4Inputs(opts: E4LoadOptions = {}): E4Inputs {
  const pos = loadChainTable('e4', 'positions_t0', opts);
  const rows: PositionRow[] = pos.map((p) => ({
    position_key: p.position_key, event_id: 'EV-4', protocol: 'morpho', chain_id: p.chain_id, venue_id: p.venue_id,
    wallet_hash: p.wallet_hash, collateral: p.collateral, debt_asset: p.debt_asset, ltv: p.ltv, lltv_or_lt: p.lltv_or_lt,
    size_usd: p.size_usd, deployed_usd: null, cluster_id: p.cluster_id, open_ts: p.open_ts, close_ts: null,
  }));
  const cl = clusterPositions(rows);
  const byKey = new Map(pos.map((p) => [p.position_key, p]));
  const subjects: E4Subject[] = [];
  for (const row of cl.rows) {
    if (opts.clusterFilter && !opts.clusterFilter(row.cluster_id)) continue;
    const p = byKey.get(row.position_key)!;
    const px = units(p.oracle_price_raw, E4_ORACLE_SCALE_DECIMALS) * LOAN_ASSET_USD;
    const coll = p.collateral_units * px;
    subjects.push({ key: p.position_key, row, market: marketOf(p.venue_id), units: p.collateral_units, debtUsd: p.debt_units,
      oraclePx0: px, equityUsd: coll - p.debt_units, chain: p });
  }
  const paths = buildE4Paths({
    blocks: loadChainTable('e4', 'blocks', opts), impliedRate: loadChainTable('e4', 'pendle_implied_rate', opts),
    pendleState: loadChainTable('e4', 'pendle_state', opts), oracle: loadChainTable('e4', 'oracle', opts),
    curve: loadChainTable('e4', 'curve_state', opts),
  });
  const mm = loadChainTable('e4', 'metamorpho_largest_state', opts);
  const ms = loadChainTable('e4', 'market_state', opts);
  const flows = loadChainTable('e4', 'flows', opts);
  const flowsTo = E4_ANCHORS.t0.block + 7200;
  const market = {
    usdc: morphoMarketSeries(E4_MARKET_VENUE.usdc, 'usdc', ms, flows, E4_LOAN_DECIMALS, flowsTo),
    usdt: morphoMarketSeries(E4_MARKET_VENUE.usdt, 'usdt', ms, flows, E4_LOAN_DECIMALS, flowsTo),
  };
  const pendleRows = loadChainTable('e4', 'pendle_state', opts);
  const pendle = new Map(pendleRows.map((r) => [r.block, pendleStateOf(r)]));
  const t0 = E4_ANCHORS.t0.ts;
  const endTs = E4_CHAIN_ANCHORS.ev4sEnd.ts;
  const borrowSteps = {
    usdc: hourlyBorrowSteps(ms.filter((r) => r.market === 'usdc'), t0 - 3600, endTs + 1),
    usdt: hourlyBorrowSteps(ms.filter((r) => r.market === 'usdt'), t0 - 3600, endTs + 1),
  };
  // Venue APR (bbqUSDC share-price growth over the pulled blocks).
  const vu = mm.filter((r) => r.market === 'usdc').sort((a, b) => a.block - b.block);
  const first = vu[0]!;
  const last = vu[vu.length - 1]!;
  const growth = last.share_price / first.share_price;
  const y = Math.pow(growth, (365 * 86_400) / (last.ts - first.ts)) - 1;
  const venueApr: AprStep[] = [{ ts: first.ts, apr: y }];
  // Calm points (spec §11 Material): one per daily calm row with a vault APY since the previous point.
  const calmRows = loadChainTable('e4', 'calm_history', opts).filter((r) => r.kind === 'daily' && r.usdc_vault_apy_since_prev !== null);
  const calm: Record<E4Market, CalmPoint[]> = {
    usdc: calmRows.map((r) => ({ ts: r.ts, collateralApr: r.pendle_implied_apy, borrowApr: r.usdc_borrow_rate, venueApr: r.usdc_vault_apy_since_prev! })),
    usdt: calmRows.map((r) => ({ ts: r.ts, collateralApr: r.pendle_implied_apy, borrowApr: r.usdt_borrow_rate, venueApr: r.usdc_vault_apy_since_prev! })),
  };
  const ep = loadChainTable('e4', 'position_episodes', opts);
  const hold = (m: E4Market) => {
    const xs = ep.filter((e) => e.market === m && e.holding_days !== null).map((e) => e.holding_days as number);
    return { median: median(xs), n: xs.length };
  };
  const salt = chainSaltSource('e4', opts.root);
  const curveRows = loadChainTable('e4', 'curve_state', opts);
  const c0 = curveRows[0]!;
  const reusdDecimals = Math.round(Math.log10(Number(BigInt(c0.balance_reusd_raw)) / c0.balance_reusd));
  if (!(reusdDecimals > 0 && reusdDecimals <= 36)) throw new Error(`e4: cannot derive reUSD decimals from curve_state (${reusdDecimals})`);
  const episodes = (m: E4Market) => ep.filter((e) => e.market === m && e.holding_days !== null).map((e) => e.holding_days as number);
  return {
    subjects, clusters: cl.clusters, excluded: cl.excluded.length, paths,
    // Every t0 position: the clustered loopers, then the ones the looper filter excluded (labeled, not scored).
    positions: [...cl.rows, ...cl.excluded.map((e) => ({ ...e.row, cluster_id: `EV-4/morpho/${e.row.collateral}/not_looper:${e.reason}` }))],
    liquidations: loadChainTable('e4', 'liquidations', opts),
    walk: walkSeries(E4_VAULT_VENUE.usdc, vu, E4_LOAN_DECIMALS),
    walkUsdt: walkSeries(E4_VAULT_VENUE.usdt, mm.filter((r) => r.market === 'usdt'), E4_LOAN_DECIMALS),
    market, pendle, pendleRows, curve: curveRows, reusdDecimals, borrowSteps, venueApr, y0: y, calm, holding: { usdc: hold('usdc'), usdt: hold('usdt') },
    holdingEpisodes: { usdc: episodes('usdc'), usdt: episodes('usdt') }, hashSalt: salt === 'env' ? 'env' : 'dev',
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Sale model (spec §3.5): Pendle AMM at the call block
// ---------------------------------------------------------------------------------------------------------------

/** The PT sell wall on EV-4: realized slippage vs Pendle mid of selling the PT at the call block's AMM state. */
export function pendleSaleModel(inputs: E4Inputs, ev: E4Event): SaleModel & { refused: number } {
  const series = inputs.paths.series.get(seriesKey(ev, 'incumbent'))!;
  const mkt = new Map(series.path.ticks.map((t) => [t.block, t]));
  const t0State = inputs.pendle.get(E4_ANCHORS.t0.block);
  if (!t0State) throw new Error('pendleSaleModel: no Pendle state at t0');
  const rate = inputs.paths.rate[ev];
  const cache = new Map<string, number>();
  const m: SaleModel & { refused: number } = {
    refused: 0,
    discount(block: number, usd: number): number | null {
      const tick = mkt.get(block);
      if (!tick || tick.marketPx === null) throw new Error(`pendleSaleModel: no ${ev} tick at block ${block}`);
      const k = `${block}|${usd}`;
      const hit = cache.get(k);
      if (hit !== undefined) return hit;
      let st: PendleMarketState;
      if (ev === 'EV-4') {
        const s = inputs.pendle.get(block);
        if (!s) throw new Error(`pendleSaleModel: no Pendle state at block ${block}`);
        st = s;
      } else {
        // EV-4s: t0 reserves, the synthetic implied rate at the tick (EV4S_PENDLE_RESERVES).
        let ln = 0;
        for (let i = rate.ts.length - 1; i >= 0; i--) if (rate.ts[i]! <= tick.ts) { ln = rate.v[i]!; break; }
        st = { ...t0State, lastLnImpliedRate: ln };
      }
      const ptIn = usd / tick.marketPx;
      let d: number | null;
      if (!(ptIn > 0)) d = 0;
      else {
        try {
          d = Math.max(0, pendleSlippageForSale(st, tick.ts, ptIn, 'mid'));
        } catch (e) {
          // The AMM refuses the swap (e.g. MarketProportionTooHigh: the pool sat at its 0.96 PT cap during the attack). The
          // sell wall's router call has no try/catch, so the liquidation call reverts (contracts.ts SaleModel).
          if (e instanceof PendleRevertError) { m.refused++; return null; }
          throw e;
        }
      }
      if (d !== null) cache.set(k, d);
      return d;
    },
  };
  return m;
}

/**
 * The worst side of the PT sell wall (SY_EXIT_LEG_CURVE_WORST): the best model's PT → SY slippage, then the SY's reUSD sold
 * on the Curve reUSD/USDC pool. discount = 1 − USDC out / the PT's market value; never below the best side's.
 */
export function pendleSaleModelWorst(inputs: E4Inputs, ev: E4Event, best: SaleModel): SaleModel & { refused: number } {
  const t0 = E4_ANCHORS.t0.block;
  const crows = [...inputs.curve].sort((a, b) => a.block - b.block);
  const prows = [...inputs.pendleRows].sort((a, b) => a.block - b.block);
  const atOrBefore = <T extends { block: number }>(rs: readonly T[], b: number): T => {
    let lo = 0;
    let hi = rs.length - 1;
    if (b < rs[0]!.block) throw new Error(`pendleSaleModelWorst: no state at or before block ${b}`);
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (rs[mid]!.block <= b) lo = mid; else hi = mid - 1;
    }
    return rs[lo]!;
  };
  const curveT0 = atOrBefore(crows, t0);
  const pendleT0 = atOrBefore(prows, t0);
  const decimals = [inputs.reusdDecimals, E4_LOAN_DECIMALS];
  const cache = new Map<string, number | null>();
  const m: SaleModel & { refused: number } = {
    refused: 0,
    discount(block: number, usd: number): number | null {
      const d = best.discount(block, usd);
      if (d === null || !(usd > 0)) return d;
      const k = `${block}|${usd}`;
      if (cache.has(k)) return cache.get(k)!;
      const c = ev === 'EV-4' ? atOrBefore(crows, block) : curveT0;
      const pr = ev === 'EV-4' ? atOrBefore(prows, block) : pendleT0;
      const navUsd = usd * (1 - d); // the PT sale's SY, valued at NAV (what the best side credits)
      const syPerUsd = 1 / (pr.asset_per_sy * LOAN_ASSET_USD); // SY (= reUSD 1:1) per USD: asset_per_sy = SY.exchangeRate in USDC
      const reusdTokens = navUsd * syPerUsd;
      const pool = curvePoolFromSpec({
        balances: [c.balance_reusd, c.balance_usdc], decimals, assetRates: [units(c.stored_rate_reusd_raw, 18), 1],
        A: Number(c.A_precise) / 100, fee: Number(c.fee_1e10) / 1e10, offpegFeeMultiplier: Number(c.offpeg_fee_multiplier_1e10) / 1e10,
      });
      const dy = curveGetDyTokens(pool, decimals, 0, 1, reusdTokens, 'exchange');
      let out: number | null;
      if (dy === null || !(dy > 0)) { m.refused++; out = null; } else out = Math.max(d, Math.min(1 - (dy * LOAN_ASSET_USD) / usd, 1 - 1e-12));
      cache.set(k, out);
      return out;
    },
  };
  return m;
}

// ---------------------------------------------------------------------------------------------------------------
// Incumbent (Morpho Blue) rows: observed liquidations, the rule line, and SALR
// ---------------------------------------------------------------------------------------------------------------

export interface IncumbentCheck {
  observedLiquidated: number;
  ruleLiquidated: number;
  both: number;
  ruleOnly: number;
  observedOnly: number;
  observedRepaidUsd: Record<E4Market, number>;
  ruleRepaidUsd: Record<E4Market, number>;
  observedIncentiveUsd: number;
  observedBadDebtUsd: number;
  logs: number;
  lif: number;
  /** Liquidated borrowers that are loopers (all of them on chain). */
  liquidatedLoopers: number;
}

export interface IncumbentOut {
  rows: ReplayRow[];
  check: IncumbentCheck;
  /** member key → SALR (bps) of its incumbent reference line per event (EV-4: observed; EV-4s: rule). */
  salr: Record<E4Event, Map<string, number>>;
}

function accrue(debt: number, steps: RateStep[], t1: number, t2: number): number {
  return t2 > t1 ? growAlongPath(debt, steps, t1, t2, 'morpho_taylor') : debt;
}

export function incumbentRows(inputs: E4Inputs): IncumbentOut {
  const rows: ReplayRow[] = [];
  const lif = liquidationIncentiveFactor(0.915);
  const t0 = E4_ANCHORS.t0.ts;
  const salr: IncumbentOut['salr'] = { 'EV-4': new Map(), 'EV-4s': new Map() };
  const liqBy = new Map<string, E4Liquidation[]>();
  for (const l of inputs.liquidations) {
    const k = `${l.market}:${l.borrower_hash}`;
    const a = liqBy.get(k) ?? [];
    a.push(l);
    liqBy.set(k, a);
  }
  const common = (s: E4Subject, ev: E4Event, bound: 'none' | 'worst') => {
    const cell = cellKeyHash({
      mechanism: 'spec', return_leg: 'n/a', stress_scenario: 'n/a', bond_scenario: 'n/a', event_id: ev,
      cluster_id: s.row.cluster_id, protocol: 'morpho', collateral: E4_COLLATERAL, venue_id: s.row.venue_id,
      curator_vault_id: null, ltv_band: ltvBand(s.row.lltv_or_lt, s.row.ltv), ltv_map: 'same_ltv', size_line: '1x',
      serve_rank: 'only', window_class: 'n/a', m_used: 'n/a', oracle_id: 'incumbent', rate_scenario: 'n/a',
      ov_scenario: 'n/a', tm_scenario: 'n/a', policy_scenario: 'baseline', borrower_policy: 'none', fill_rule: 'back', bound,
    });
    return {
      replay_id: replayId(cell, s.key, null, null), cell_key: cell, mechanism: 'spec' as const, return_leg: 'n/a' as const,
      event_id: ev, cluster_id: s.row.cluster_id, protocol: 'morpho' as const, collateral: E4_COLLATERAL, venue_id: s.row.venue_id,
      curator_vault_id: null, ltv: s.row.ltv, ltv_map: 'same_ltv' as const, infeasible: false, venue_proxy: false,
      size_line: '1x' as const, serve_rank: 'only' as const, size_usd: s.row.size_usd, p_over_d: null, window_class: 'n/a' as const,
      m_used: 'n/a' as const, m_value: null, oracle_id: 'incumbent' as const, rate_scenario: 'n/a' as const,
      stress_scenario: 'n/a' as const, bond_scenario: 'n/a' as const, ov_scenario: 'n/a' as const, tm_scenario: 'n/a' as const,
      policy_scenario: 'baseline' as const, borrower_policy: 'none' as const, fill_rule: 'back' as const, k_first_s: null,
      k_exp_s: null, t_arm_ts: null, cure_margin_usd: null, r_cure_usd: null, r_liq_usd: null, recalled_usd: 0,
      recall_rolled_back_usd: 0, raised_ltv_revert: false, conversion_revert_ban: false, landing_ltv: null,
      exposed_consistent_usd: null, keeper_fee_usd: 0, stipend_usd: 0, transmuter_fee_usd: 0, cdt_stranded_usd: 0,
      venue_banned: false, bond_required_usd: null, bridge_required_usd: null, calm_gap_bps_yr: null,
      holding_days_median: inputs.holding[s.market].median, proxy_err_usd: null, bound,
    };
  };
  const ruleSet = new Set<string>();
  const ruleRepaid: Record<E4Market, number> = { usdc: 0, usdt: 0 };
  for (const ev of E4_EVENTS) {
    const series = inputs.paths.series.get(seriesKey(ev, 'incumbent'))!;
    const nav = inputs.paths.nav[ev];
    const ticks = series.path.ticks;
    const endTs = ticks[ticks.length - 1]!.ts;
    for (const s of inputs.subjects) {
      const steps = inputs.borrowSteps[s.market];
      const eq0 = s.units * navAt(nav, t0) - s.debtUsd;
      const rule = morphoRuleLiquidator(ticks, { collateralUnits: s.units, debtUsd: s.debtUsd },
        { lltv: s.row.lltv_or_lt, mode: { kind: 'full' }, accrual: { kind: 'rate_path', steps } });
      const ruleSalr = incumbentSalrBps(eq0, rule.end.collateralUnits * navAt(nav, endTs) - rule.end.debtUsd);
      const ruleRow = (bound: 'none' | 'worst', proxy: Proxy): ReplayRow => {
        const f = rule.firstLiquidation;
        return {
          ...common(s, ev, bound), t_breach_ts: f ? f.ts : null, t_sale_ts: f ? f.ts : null, breach_to_sale_s: f ? 0 : null,
          n_calls: rule.events.length, cured: f ? false : null, exposed_usd: rule.totals.repaidUsd, rc: f ? 0 : null,
          protocol_fee_usd: rule.totals.protocolFeeUsd, liq_discount_usd: rule.totals.bonusCostOracleUsd,
          bad_debt_usd: rule.totals.badDebtUsd, salr_bps: ruleSalr, proxy,
        };
      };
      if (ev === 'EV-4') {
        if (rule.events.length > 0) { ruleSet.add(`${s.market}:${s.row.wallet_hash}`); ruleRepaid[s.market] += rule.totals.repaidUsd; }
        // Observed line: the member's own Liquidate logs (spec §8.2: "real positions on the real path").
        const obs = (liqBy.get(`${s.market}:${s.row.wallet_hash}`) ?? []).slice().sort((a, b) => a.block - b.block || a.log_index - b.log_index);
        let units0 = s.units;
        let debt = s.debtUsd;
        let tLast: number = t0;
        let repaid = 0;
        let incentive = 0;
        let bad = 0;
        for (const l of obs) {
          debt = accrue(debt, steps, tLast, l.ts);
          tLast = l.ts;
          debt -= l.repaid_usd + l.bad_debt_usd;
          units0 -= l.seized_pt_units;
          repaid += l.repaid_usd;
          incentive += l.incentive_usd;
          bad += l.bad_debt_usd;
        }
        debt = Math.max(0, accrue(Math.max(0, debt), steps, tLast, endTs));
        const obsSalr = incumbentSalrBps(eq0, units0 * navAt(nav, endTs) - debt);
        salr['EV-4'].set(s.key, obsSalr);
        const f = rule.firstLiquidation;
        rows.push({
          ...common(s, ev, 'none'), t_breach_ts: f ? f.ts : null, t_sale_ts: obs.length ? obs[0]!.ts : null,
          breach_to_sale_s: obs.length && f ? obs[0]!.ts - f.ts : null, n_calls: obs.length, cured: obs.length ? false : null,
          exposed_usd: repaid, rc: obs.length ? 0 : null, protocol_fee_usd: 0, liq_discount_usd: incentive, bad_debt_usd: bad,
          salr_bps: obsSalr, proxy: 'none',
        });
        rows.push(ruleRow('worst', 'bound_worst'));
      } else {
        salr['EV-4s'].set(s.key, ruleSalr);
        rows.push(ruleRow('none', series.path.proxy));
      }
    }
  }
  // Rule vs observed on EV-4 over every liquidated pair (all are loopers on chain).
  const obsSet = new Set(inputs.liquidations.map((l) => `${l.market}:${l.borrower_hash}`));
  let both = 0;
  for (const k of ruleSet) if (obsSet.has(k)) both++;
  const loopKeys = new Set(inputs.subjects.map((s) => `${s.market}:${s.row.wallet_hash}`));
  const obsRepaid: Record<E4Market, number> = { usdc: 0, usdt: 0 };
  for (const l of inputs.liquidations) obsRepaid[l.market as E4Market] += l.repaid_usd;
  return {
    rows, salr,
    check: {
      observedLiquidated: obsSet.size, ruleLiquidated: ruleSet.size, both, ruleOnly: ruleSet.size - both, observedOnly: obsSet.size - both,
      observedRepaidUsd: obsRepaid, ruleRepaidUsd: ruleRepaid,
      observedIncentiveUsd: inputs.liquidations.reduce((a, l) => a + l.incentive_usd, 0),
      observedBadDebtUsd: inputs.liquidations.reduce((a, l) => a + l.bad_debt_usd, 0),
      logs: inputs.liquidations.length, lif, liquidatedLoopers: [...obsSet].filter((k) => loopKeys.has(k)).length,
    },
  };
}

/** Health factor of a subject at t0 (Morpho.sol:527-537), from the chain row. */
export function subjectHf(s: E4Subject): number {
  return morphoHealthFactor(s.units, s.debtUsd, s.oraclePx0, s.row.lltv_or_lt);
}

// ---------------------------------------------------------------------------------------------------------------
// Membrane replay rows over a set of cells
// ---------------------------------------------------------------------------------------------------------------

export interface E4MembraneStats {
  cells: number;
  replays: number;
  infeasibleRows: number;
  engineRuns: number;
  shortcutRuns: number;
  coarseCalls: number;
  heldLiquidityRuns: number;
  saleRefusals: number;
  /** Engine runs of the worst side (spec §7.1 bound = worst) and the (spec, cluster) groups written on both sides. */
  worstRuns: number;
  pairedGroups: number;
  /** Best-side engine runs that read the sale model, and that sent a call which sold or tried to. */
  saleReadRuns: number;
  saleAttemptRuns: number;
  /** Rows whose inputs sit on both proxy sides (PROXY_SIDES_MIXED). */
  mixedSideRows: number;
  worstSaleRefusals: number;
  /** (spec, cluster) groups written on both sides only because another policy of their pairing family read a paired
   *  input (grid.ts RECALL_ASK_FAMILY); per policy. Their worst twin equals their best side (checked). */
  siblingPairedGroups: Record<string, number>;
  /** Of pairedGroups, those paired by their own runs, per policy. */
  ownPairedGroups: Record<string, number>;
}

export interface E4MembraneOutput {
  rows: ReplayRow[];
  delta: Map<string, number>;
  /** replay_id → the run's diagnostic (call rows only; RESULTS "Recall ask"). */
  diag: Map<string, RowDiag>;
  /** cell_key of every row (both sides) whose (spec, cluster) group is paired only by a recall-ask sibling (PairedBy 'sibling'). */
  siblingPairedCells: Set<string>;
  labelCounts: Map<string, number>;
  stats: E4MembraneStats;
}

function addLabels(m: Map<string, number>, ls: Iterable<string>): void {
  for (const l of new Set(ls)) m.set(l, (m.get(l) ?? 0) + 1);
}

/**
 * h of a cluster (HOLDING_DAYS_BASIS): the median of the closed episodes of every market its members borrow in (both
 * markets' episodes pooled for a merged cluster with USDC and USDT members), so every member of a cell shares one h.
 */
export function clusterHoldingDays(inputs: E4Inputs, markets: Iterable<E4Market>): number | null {
  const xs: number[] = [];
  for (const m of new Set(markets)) xs.push(...inputs.holdingEpisodes[m]);
  return median(xs);
}

/** Every replay of every cell spec, for every cluster member, one row per rate variant. */
export function runMembraneCells(inputs: E4Inputs, incumbent: IncumbentOut, cells: readonly CellSpec[],
  onProgress?: (done: number, total: number) => void): E4MembraneOutput {
  const out: RowsOut = { rows: [], delta: new Map(), diag: new Map() };
  const labelCounts = new Map<string, number>();
  const stats: E4MembraneStats = {
    cells: 0, replays: 0, infeasibleRows: 0, engineRuns: 0, shortcutRuns: 0, coarseCalls: 0, heldLiquidityRuns: 0, saleRefusals: 0,
    worstRuns: 0, pairedGroups: 0, saleReadRuns: 0, saleAttemptRuns: 0, mixedSideRows: 0, worstSaleRefusals: 0,
    siblingPairedGroups: {}, ownPairedGroups: {},
  };
  const t0 = E4_ANCHORS.t0.ts;
  const sales = { 'EV-4': pendleSaleModel(inputs, 'EV-4'), 'EV-4s': pendleSaleModel(inputs, 'EV-4s') } as const;
  const salesWorst = { 'EV-4': pendleSaleModelWorst(inputs, 'EV-4', sales['EV-4']), 'EV-4s': pendleSaleModelWorst(inputs, 'EV-4s', sales['EV-4s']) } as const;
  const walkWorst = heldWorstSeries(inputs.walk);
  const integralCache = new Map<string, ScenarioIntegrals>();
  const integrals = (v: RateVariant): ScenarioIntegrals => {
    const k = variantKey(v);
    let x = integralCache.get(k);
    if (!x) { x = scenarioIntegrals(inputs.venueApr, inputs.y0, v); integralCache.set(k, x); }
    return x;
  };
  const marketOfKey = new Map(inputs.subjects.map((s) => [s.key, s.market]));
  // Members per event (NAV marks and the incumbent SALR differ by event); h per cluster (clusterHoldingDays).
  const clusterMarkets = new Map<string, Set<E4Market>>();
  for (const s of inputs.subjects) {
    const ms = clusterMarkets.get(s.row.cluster_id) ?? new Set<E4Market>();
    ms.add(s.market);
    clusterMarkets.set(s.row.cluster_id, ms);
  }
  const membersBy = new Map<string, Map<string, Member[]>>();
  for (const ev of E4_EVENTS) {
    const nav = inputs.paths.nav[ev];
    const endTs = nav.ts[nav.ts.length - 1]!;
    const byCluster = new Map<string, Member[]>();
    for (const s of inputs.subjects) {
      const m: Member = {
        key: s.key, clusterId: s.row.cluster_id, ltvI: s.row.ltv, lltvI: s.row.lltv_or_lt, equityUsd: s.equityUsd,
        navStart: navAt(nav, t0), navEnd: navAt(nav, endTs), calm: inputs.calm[s.market],
        incumbentSalrBps: incumbent.salr[ev].get(s.key) ?? null, holdingDaysMedian: clusterHoldingDays(inputs, clusterMarkets.get(s.row.cluster_id)!),
      };
      const a = byCluster.get(m.clusterId) ?? [];
      a.push(m);
      byCluster.set(m.clusterId, a);
    }
    membersBy.set(ev, byCluster);
  }
  const minPxCache = new Map<string, number>();
  const cellSet = new Set<string>();
  const siblingPairedCells = new Set<string>();
  let done = 0;
  // Pairing families (grid.ts pairingFamilyKey): baseline and its recall_to_B / recall_to_cure twins share one bound
  // decision per cluster, so their cell keys differ only in policy_scenario (spec §7.2: a group is written on both sides
  // when any run of the family reads a paired input). Every other policy is a family of its own.
  const familyOrder: CellSpec[][] = [];
  const familyBy = new Map<string, CellSpec[]>();
  for (const spec of cells) {
    const k = pairingFamilyKey(spec);
    let f = familyBy.get(k);
    if (!f) { f = []; familyBy.set(k, f); familyOrder.push(f); }
    f.push(spec);
  }
  const bump = (m: Record<string, number>, k: string): void => { m[k] = (m[k] ?? 0) + 1; };
  for (const family of familyOrder) {
    const spec0 = family[0]!;
    const sk = seriesKey(spec0.event, spec0.oracle);
    const series = inputs.paths.series.get(sk);
    if (!series) throw new Error(`runMembraneCells: no path ${sk}`);
    let minPx = minPxCache.get(sk);
    if (minPx === undefined) { minPx = minPriceablePx(series.path); minPxCache.set(sk, minPx); }
    const M = spec0.cls.M;
    const nav = inputs.paths.nav[spec0.event];
    const endTs = nav.ts[nav.ts.length - 1]!;
    for (const [clusterId, members] of membersBy.get(spec0.event)!) {
      const pMed = spec0.size.size === '10x' ? clusterPMed(members, spec0.ltvMap, M) : null;
      interface Item { s: Member; cp: Counterpart; cov: ReturnType<typeof lineCoverage>; kf: number | null; ke: number | null; best: MembraneRun | null; worst: MembraneRun | null }
      // Pass 1: the best side (held walk, SY at NAV) for every policy of the family, member and latency.
      const groups: { spec: CellSpec; items: Item[]; own: boolean }[] = family.map((spec) => ({ spec, items: [], own: false }));
      for (const g of groups) {
        const spec = g.spec;
        const items = g.items;
        for (const s of members) {
          const cp = membraneCounterpart(s.lltvI, s.ltvI, s.equityUsd, spec.ltvMap, M);
          const cov = lineCoverage(spec.leg, cp, spec.size, pMed);
          if (!cp.feasible) { items.push({ s, cp, cov, kf: null, ke: null, best: null, worst: null }); continue; }
          const breach = canBreach(cp, M, series.px0, minPx);
          if (spec.size.size === '10x' && breach && (pMed === null || !(pMed > 0))) throw new Error('runMembraneCells: no P_med');
          for (const kf of spec.kFirst) for (const ke of spec.kExp) {
            let run: MembraneRun | null = null;
            if (breach) {
              run = runMembraneOnce(s.key, clusterId, cp, spec, kf, ke, pMed, {
                path: series.path, px0: series.px0, coarseFromTs: t0 + coarseFromS(spec.event), venueSeries: inputs.walk,
                venueId: E4_MEMBRANE_VENUE_ID, sale: sales[spec.event],
              });
              stats.engineRuns++;
              if (run.coarseCall) stats.coarseCalls++;
              if (run.usedHeldLiquidity) stats.heldLiquidityRuns++;
              if (run.saleRead) stats.saleReadRuns++;
              if (run.saleAttempted) stats.saleAttemptRuns++;
              if (run.usedHeldLiquidity || run.saleRead) g.own = true;
            } else stats.shortcutRuns++;
            items.push({ s, cp, cov, kf, ke, best: run, worst: null });
          }
        }
      }
      const paired = groups.some((g) => g.own);
      for (const g of groups) {
        const spec = g.spec;
        const items = g.items;
        const pairedBy: PairedBy = paired ? (g.own ? 'own' : 'sibling') : null;
        // Pass 2: the worst side (venue pays 0 past the walk; SY leg via Curve) when any best run of the family read either input.
        if (paired) {
          stats.pairedGroups++;
          bump(g.own ? stats.ownPairedGroups : stats.siblingPairedGroups, spec.policy);
          for (const it of items) {
            if (!it.best) continue;
            it.worst = runMembraneOnce(it.s.key, clusterId, it.cp, spec, it.kf!, it.ke!, pMed, {
              path: series.path, px0: series.px0, coarseFromTs: t0 + coarseFromS(spec.event), venueSeries: walkWorst,
              venueId: E4_MEMBRANE_VENUE_ID, sale: salesWorst[spec.event],
            });
            stats.worstRuns++;
            if (!g.own) assertSameOutcome(it.best, it.worst, `E4 ${spec.policy} ${clusterId} ${it.s.key}`);
          }
        }
        // Rows: bound none, or best and worst for every member of the group.
        for (const it of items) {
          const isUsdt = marketOfKey.get(it.s.key) === 'usdt';
          const ctx = {
            event: spec.event, oracle: spec.oracle, collateral: E4_COLLATERAL, venueId: E4_MEMBRANE_VENUE_ID, venueProxy: isUsdt,
            curatorVaultId: syntheticVaultId(clusterId, E4_MEMBRANE_VENUE_ID, CV_VARIANT), startTs: t0, endTs, integrals, y0: inputs.y0,
          };
          const base = {
            member: it.s, cp: it.cp, spec, rates: spec.rates, pathProxy: series.path.proxy, venueProxy: inputs.walk.proxy,
            px0: series.px0, bond: it.cov.bond, bridge: it.cov.bridge, bridgeProxy: CARRY_BRIDGE_PROXY, ctx, out, kFirstS: it.kf, kExpS: it.ke,
          };
          const sides: { bound: 'none' | 'best' | 'worst'; run: MembraneRun | null }[] = paired
            ? [{ bound: 'best', run: it.best }, { bound: 'worst', run: it.worst }] : [{ bound: 'none', run: it.best }];
          for (const side of sides) {
            const worst = side.bound === 'worst';
            const b2 = out.rows.length;
            const r = rowsForRun({
              ...base, run: side.run, bound: side.bound, pairedBy, heldProxy: worst ? HELD_WORST_PROXY : HELD_PROXY,
              saleProxies: worst ? [PENDLE_AMM_ONLY_PROXY, SY_EXIT_LEG_WORST_PROXY] : [PENDLE_AMM_ONLY_PROXY, 'bound_best'],
            });
            const n = out.rows.length - b2;
            if (!it.cp.feasible) stats.infeasibleRows += n; else stats.replays += n;
            if (r.mixedSides) stats.mixedSideRows += n;
            for (const row of out.rows.slice(b2)) { cellSet.add(row.cell_key); if (pairedBy === 'sibling') siblingPairedCells.add(row.cell_key); }
            if (!it.cp.feasible) { if (!worst) addLabels(labelCounts, [`infeasible:${it.cp.reason}`]); continue; }
            // Label counts: one per engine run (best / none side); the worst side counts only its own side labels.
            const ls: string[] = [];
            const run = side.run;
            if (!worst) {
              ls.push(...series.labels, ...it.cov.labels, `fill_rule:${spec.fill}`, RATE_NOT_IN_ENGINE);
              if (run) {
                ls.push(...run.labels);
                if (run.saleRead) ls.push('sale:pendle_amm', SY_EXIT_LEG_AT_NAV);
                if (run.coarseCall) ls.push('coarse_tick_call');
                if (run.usedHeldLiquidity) ls.push(HELD_AFTER_LAST_ROW);
              }
              if (isUsdt) ls.push(USDT_VENUE_SUBSTITUTION);
              if (it.cp.aboveB) ls.push('ltv_above_B_feasible_on_master');
            } else if (run) {
              if (run.usedHeldLiquidity) ls.push(`worst_side:${HELD_AFTER_LAST_ROW}`);
              if (run.saleRead) ls.push(`worst_side:${SY_EXIT_LEG_CURVE_WORST}`);
              for (const l of run.labels) if (l === 'sell_wall_reverted') ls.push('worst_side:sell_wall_reverted');
            }
            if (r.mixedSides) ls.push(PROXY_SIDES_MIXED);
            if (worst && pairedBy === 'sibling') ls.push('worst_side:paired_by_recall_ask_sibling');
            addLabels(labelCounts, ls);
          }
        }
      }
    }
    done += family.length;
    if (onProgress) onProgress(done, cells.length);
  }
  stats.cells = cellSet.size;
  stats.saleRefusals = sales['EV-4'].refused + sales['EV-4s'].refused;
  stats.worstSaleRefusals = salesWorst['EV-4'].refused + salesWorst['EV-4s'].refused;
  return { rows: out.rows, delta: out.delta, diag: out.diag!, siblingPairedCells, labelCounts, stats };
}

// ---------------------------------------------------------------------------------------------------------------
// Input tables: venues, venue_state, transmuter_state, oracle_paths
// ---------------------------------------------------------------------------------------------------------------

const VS_NULLS = {
  tx_index_range: null, supply: null, borrow: null, available_liq: null, underlying_balance: null, deficit: null,
  utilization: null, supply_rate: null, borrow_rate: null, optimal_usage_ratio: null, paused: null, frozen: null, active: null,
  borrowing_enabled: null, accrued_to_treasury: null, supply_cap: null, borrow_cap: null, queue_depth: null, cooldown_s: null,
  ln_implied_rate: null, mid_px_usd: null, nav_px_usd: null, depth_curve: null, cdt_buffer: null, usdc_idle: null,
  proxy: 'none' as Proxy, proxy_err_usd: null,
} as const;

export function e4VenueRows(inputs: E4Inputs): VenueRow[] {
  const ext = (m: E4Market): VenueRow => ({
    venue_id: E4_MARKET_VENUE[m], chain_id: CHAIN_ID.ethereum, layer: 'external', protocol: 'morpho-blue', dv_variant: null,
    parent_venue_id: null, queue_index: null, adapter_type: 'morpho_blue_market', asset: m === 'usdc' ? 'USDC' : 'USDT',
    exit_asset: m === 'usdc' ? 'USDC' : 'USDT', exit_chain: [], exit_path: 'Morpho.withdraw', maturity_ts: null,
    underlying: m === 'usdc' ? 'USDC' : 'USDT', band: 'instant',
    // A raw Morpho Blue market is not an ERC-4626 vault; a DV reaches it only through a MetaMorpho vault (spec §11 step 3).
    membrane_reachable: false, fill_rule_contractual: 'none', venue_cap_usd: null, aum_cap_usd: null, dv_buffer_bps: null,
  });
  const vault = (m: E4Market): VenueRow => ({
    venue_id: E4_VAULT_VENUE[m], chain_id: CHAIN_ID.ethereum, layer: 'external', protocol: 'metamorpho', dv_variant: null,
    parent_venue_id: null, queue_index: null, adapter_type: m === 'usdc' ? 'metamorpho_v1.0 (bbqUSDC)' : 'metamorpho_v1.1 (bbqUSDT)',
    asset: m === 'usdc' ? 'USDC' : 'USDT', exit_asset: m === 'usdc' ? 'USDC' : 'USDT', exit_chain: [E4_MARKET_VENUE[m]],
    exit_path: 'MetaMorpho.withdraw (queue walk)', maturity_ts: null, underlying: m === 'usdc' ? 'USDC' : 'USDT', band: 'instant',
    // B3: the DV factory accepts only USDC or CDT, so only the USDC vault is reachable through a DV.
    membrane_reachable: m === 'usdc', fill_rule_contractual: 'none', venue_cap_usd: null, aum_cap_usd: null, dv_buffer_bps: null,
  });
  const rows: VenueRow[] = [ext('usdc'), ext('usdt'), vault('usdc'), vault('usdt')];
  rows.push({
    venue_id: E4_DV_ID, chain_id: CHAIN_ID.ethereum, layer: 'dv', protocol: 'membrane', dv_variant: 'erc4626',
    parent_venue_id: E4_MEMBRANE_VENUE_ID, queue_index: 0, adapter_type: 'DeploymentVault4626 over bbqUSDC',
    asset: 'USDC', exit_asset: 'USDC', exit_chain: [E4_MEMBRANE_VENUE_ID, E4_MARKET_VENUE.usdc], exit_path: 'DV.withdraw → MetaMorpho.withdraw',
    maturity_ts: null, underlying: 'USDC', band: 'instant', membrane_reachable: true, fill_rule_contractual: 'none',
    venue_cap_usd: null, aum_cap_usd: null, dv_buffer_bps: DV_BUFFER_BPS,
  });
  for (const c of inputs.clusters) {
    rows.push({
      venue_id: syntheticVaultId(c.cluster_id, E4_MEMBRANE_VENUE_ID, CV_VARIANT), chain_id: CHAIN_ID.ethereum,
      layer: 'curator_vault', protocol: 'membrane', dv_variant: null, parent_venue_id: null, queue_index: null,
      adapter_type: 'CuratorVault (synthetic, spec §6.1)', asset: 'USDC', exit_asset: 'CDT', exit_chain: [E4_DV_ID, E4_MEMBRANE_VENUE_ID],
      exit_path: 'repayUserDebt: CDT buffer → idle → DV → Transmuter', maturity_ts: null, underlying: 'USDC', band: 'instant',
      membrane_reachable: true, fill_rule_contractual: 'none', venue_cap_usd: null, aum_cap_usd: BASE_CAP_USD, dv_buffer_bps: DV_BUFFER_BPS,
    });
  }
  rows.push({
    venue_id: PENDLE_VENUE_ID, chain_id: CHAIN_ID.ethereum, layer: 'external', protocol: 'pendle', dv_variant: null,
    parent_venue_id: null, queue_index: null, adapter_type: 'pendle_v2_market (V7)', asset: E4_COLLATERAL, exit_asset: 'SY-reUSD',
    exit_chain: [], exit_path: 'swapExactPtForSy (collateral sale)', maturity_ts: E4_PT_EXPIRY_TS, underlying: TOKENS.reUSD.toLowerCase(),
    band: 'instant', membrane_reachable: false, fill_rule_contractual: 'none', venue_cap_usd: null, aum_cap_usd: null, dv_buffer_bps: null,
  });
  rows.push({
    venue_id: CURVE_VENUE_ID, chain_id: CHAIN_ID.ethereum, layer: 'external', protocol: 'curve', dv_variant: null,
    parent_venue_id: null, queue_index: null, adapter_type: 'curve_stableswap_ng (reUSD/USDC)', asset: 'reUSD', exit_asset: 'USDC',
    exit_chain: [], exit_path: 'exchange(reUSD → USDC)', maturity_ts: null, underlying: TOKENS.reUSD.toLowerCase(), band: 'instant',
    membrane_reachable: false, fill_rule_contractual: 'none', venue_cap_usd: null, aum_cap_usd: null, dv_buffer_bps: null,
  });
  return rows;
}

/** Pendle depth vs mid at 10/50/200 bps (USD of PT sellable), spec §6.4. */
export const DEPTH_BPS: readonly number[] = [10, 50, 200];

/** venue_state: both Morpho markets, both largest vaults, the Pendle market (with its depth curve) and the Curve pool. */
export function e4VenueStateRows(inputs: E4Inputs, opts: ChainLoadOptions = {}): VenueStateRow[] {
  const pick = (r: Record<string, unknown>): VenueStateRow => {
    const o = { ...VS_NULLS } as Record<string, unknown>;
    for (const k of Object.keys(VS_NULLS)) if (k in r) o[k] = r[k];
    o.venue_id = r.venue_id;
    o.block = r.block;
    o.ts = r.ts;
    return o as unknown as VenueStateRow;
  };
  const rows: VenueStateRow[] = [];
  for (const r of loadChainTable('e4', 'market_state', opts)) rows.push(pick(r as unknown as Record<string, unknown>));
  for (const r of loadChainTable('e4', 'metamorpho_largest_state', opts)) rows.push(pick(r as unknown as Record<string, unknown>));
  for (const r of inputs.pendleRows) {
    const st = inputs.pendle.get(r.block)!;
    const depth: Record<string, number> = {};
    for (const b of DEPTH_BPS) depth[String(b)] = pendleDepthAtSlippage(st, r.ts, b / 1e4, 'mid', PT_ASSET_USD).usdAtRef;
    const o = pick(r as unknown as Record<string, unknown>);
    rows.push({ ...o, depth_curve: depth, proxy: 'none' });
  }
  for (const r of loadChainTable('e4', 'curve_state', opts)) {
    rows.push({ ...VS_NULLS, venue_id: r.venue_id, block: r.block, ts: r.ts, supply: r.tvl_usdc, available_liq: r.balance_usdc,
      mid_px_usd: r.reusd_px_usdc_spot * LOAN_ASSET_USD, nav_px_usd: r.reusd_nav_usdc * LOAN_ASSET_USD, proxy: 'none' });
  }
  return rows;
}

/**
 * transmuter_state: TM-unbound (caps never bind; null counters) and the TM-launch-k reference rows at t0 for
 * Σ = BASE_CAP_USD (spec §6.1: LP floor room = CDT inventory − escrow = k·Σ, u₀ = 0). Each cell builds its own
 * TM-launch-k Transmuter from its own Σ (membrane/transmuter.ts makeTransmuter); these rows show the BASE_CAP case.
 */
export function transmuterRows(block: number, ts: number): TransmuterStateRow[] {
  const rows: TransmuterStateRow[] = [{
    block, ts, cumulative_paired_deposited: null, cumulative_paired_swapped_in: null, transmuter_cdt: null,
    senior_refill_escrow: null, usage_fee: 0.01, util_fee: 0.01, scenario: 'TM-unbound',
  }];
  for (const sc of ['TM-launch-1', 'TM-launch-10'] as const) {
    const tm = makeTransmuter(sc, BASE_CAP_USD);
    rows.push({
      block, ts, cumulative_paired_deposited: tm.lpDeposited, cumulative_paired_swapped_in: tm.lpSwappedIn,
      transmuter_cdt: tm.cdtInventory, senior_refill_escrow: tm.seniorRefillEscrow, usage_fee: tm.usageFee, util_fee: tm.usageFee,
      scenario: sc,
    });
  }
  return rows;
}

export function e4OraclePathRows(paths: E4Paths): OraclePathRow[] {
  const out: OraclePathRow[] = [];
  for (const s of paths.series.values()) out.push(...oraclePathRows(s));
  return out;
}

/** Proxy register entries this module introduces (MANIFEST.json `proxies`). */
export function e4ProxyEntries(inputs: E4Inputs): ProxyEntry[] {
  const c = inputs.paths.caps;
  return [
    { id: 'venue_liquidity', side: 'label', value: `bbqUSDC queue walk per block ${inputs.walk.firstBlock}…${inputs.walk.lastBlock}, §6.3 fill bound per cell (net per-block flows)`, appliesTo: 'every Membrane E4 replay with a call', source: 'data/chain/e4/metamorpho_largest_state; replay/liquidity.ts' },
    { id: 'venue_liquidity_held', side: HELD_PROXY, value: `bbqUSDC walk held after block ${inputs.walk.lastBlock} (t0 + 600): the bound = best side`, appliesTo: 'the bound = best rows of every (cell spec, cluster) group with a run that read the venue after the pull end (label venue_liquidity_held_after_last_row)', source: 'replay/liquidity.ts HELD_PROXY' },
    { id: 'venue_liquidity_zero_after_pull', side: HELD_WORST_PROXY, value: `bbqUSDC pays nothing after block ${inputs.walk.lastBlock} (Λ = 0): the bound = worst side`, appliesTo: 'the bound = worst rows of the same groups (spec §7.2 pair)', source: 'replay/liquidity.ts HELD_WORST_LIQUIDITY_USD' },
    { id: 'venue_substitution', side: 'label', value: USDT_VENUE_SUBSTITUTION, appliesTo: 'USDT-market members (venue_proxy = true per member; USDC members of a merged cluster keep false)', source: 'spec §11 step 3; B3' },
    { id: 'pt_sale', side: PENDLE_AMM_ONLY_PROXY, value: 'Pendle AMM closed form at the call block (limit orders excluded)', appliesTo: 'Membrane E4 replays with a sale', source: 'venues/pendle.ts; data/chain/e4/pendle_state; spec §3.5, §6.2' },
    { id: 'sy_exit_leg', side: 'bound_best', value: SY_EXIT_LEG_AT_NAV, appliesTo: 'the bound = best rows of groups with a run that read the sale model', source: 'e4.ts SY_EXIT_LEG_AT_NAV' },
    { id: 'sy_exit_leg_worst', side: SY_EXIT_LEG_WORST_PROXY, value: `${SY_EXIT_LEG_CURVE_WORST} (reUSD decimals ${inputs.reusdDecimals} from curve_state)`, appliesTo: 'the bound = worst rows of the same groups', source: 'e4.ts pendleSaleModelWorst' },
    { id: 'ev4s_pendle_reserves', side: 'label', value: EV4S_PENDLE_RESERVES, appliesTo: 'EV-4s sales', source: 'e4.ts' },
    { id: 'capped_discount_cap', side: CAPPED_CAP_PROXY_SIDE, value: JSON.stringify({ max: c.max, p99: c.p99, hours: c.hours, window: CALM_CAP_WINDOW, warmup_s: CAPPED_WARMUP_S }), appliesTo: 'capped_discount_max / _p99 paths', source: `paths.ts calmCaps (${CAPPED_CAP_UNFILTERED})` },
    { id: 'underlying', side: 'label', value: `EV-4: ${UNDERLYING_TWAP_S} s TWAP of reUSD market/NAV (Curve EMA, sampled every 25 blocks); EV-4s: held at t0`, appliesTo: 'fixed_curve, ESA, capped_discount paths', source: 'paths.ts underlyingPath; data/chain/e4/curve_state' },
    { id: 'esa_band_interim', side: 'label', value: `twap ${ESA_TWAP_S} s, baseline ${ESA_BASELINE_APR * 100}%/yr, max 15/25/50%/yr`, appliesTo: 'membrane_esa_* paths', source: 'spec §11 step 4 (0), OQ-7' },
    { id: 'ev4s_tick_schedule', side: 'label', value: JSON.stringify(TICK_SCHEDULE_EV4S), appliesTo: 'EV-4s keeper clock (EV-4 ticks are the pulled grid blocks)', source: 'paths.ts' },
    { id: 'ev4s_blocks', side: 'label', value: PROVENANCE_LABELS.slot_estimated, appliesTo: 'EV-4s tick blocks (synthetic path)', source: 'paths.ts ev4sTicks' },
    { id: 'venue_apr', side: 'label', value: `${VENUE_APR_BASIS} = ${(inputs.y0 * 100).toFixed(3)}%/yr`, appliesTo: 'E4 Membrane SALR venue yield and the a-track a(t)', source: 'e4.ts' },
    { id: 'incumbent_accrual', side: 'label', value: `market borrow rate (market_state), hourly mean (${INCUMBENT_ACCRUAL_STEP_S} s steps)`, appliesTo: 'E4 incumbent rows and their SALR', source: 'e4.ts INCUMBENT_ACCRUAL_STEP_S' },
    { id: 'incumbent_rule_upper_bound', side: 'bound_worst', value: 'rule: full close at the first tick with HF < 1 on the observed oracle', appliesTo: 'EV-4 incumbent rows with bound = worst (the observed line has bound = none)', source: 'spec §8.2; incumbents/morphoBlue.ts' },
    { id: 'holding_days', side: 'label', value: `${HOLDING_DAYS_BASIS}: usdc ${inputs.holding.usdc.median?.toFixed(2)} d (n ${inputs.holding.usdc.n}), usdt ${inputs.holding.usdt.median?.toFixed(2)} d (n ${inputs.holding.usdt.n}); a cluster with members in both markets pools both markets' episodes (${clusterHoldingDays(inputs, ['usdc', 'usdt'])?.toFixed(2)} d)`, appliesTo: 'E4 holding_days_median (one h per cluster)', source: 'data/chain/e4/position_episodes; e4.ts clusterHoldingDays' },
    { id: 'calm_window_e4', side: 'label', value: `${inputs.calm.usdc.length} daily calm points (the spec's 90 days cannot exist: the Pendle market is 77 days and the Morpho markets 71 days old at t0)`, appliesTo: 'E4 calm_gap_bps_yr', source: 'data/chain/e4/calm_history' },
    { id: 'usd_assumptions', side: 'label', value: `LOAN_ASSET_USD=${LOAN_ASSET_USD}, PT_ASSET_USD=${PT_ASSET_USD}`, appliesTo: 'every E4 USD value', source: 'paths.ts' },
    { id: 'tm_scenario', side: 'label', value: `${E4_TM} (reference); TM-launch-1 / TM-launch-10 cells build k·Σ per cell`, appliesTo: 'every Membrane replay', source: 'spec §6.1 (OQ-8 pending); membrane/transmuter.ts' },
    { id: 'carry_line_ban', side: 'label', value: `${BAN_S_MASTER} s (master's 1-day ban), pointer removed (swap-and-pop)`, appliesTo: 'every Membrane replay, carry lines included', source: 'membrane/params.ts; spec §3.3, §3.4' },
    { id: 'carry_ban_12h', side: 'label', value: `${BAN_S_CARRY} s, pointer kept (carry Cdp.sol:3335-3344)`, appliesTo: 'carry replays with policy_scenario = carry_ban_12h', source: 'spec §3.4' },
    { id: 'mid_window_calls', side: 'label', value: `§4.1: hourly pokes at t_arm + n·${K_POKE_S} s and every tick with pre-recall D/C > T, deliverable > 0`, appliesTo: 'delayed-class Membrane replays', source: 'membrane/episode.ts KEEPER_RULES; spec §4.1, OQ-2' },
    { id: 'carry_bond_required', side: 'label', value: `${CARRY_ORDINARY_BOND_FRACTION} × tracked AUM`, appliesTo: 'replays.bond_required_usd on carry rows', source: 'membrane/carryCoverage.ts; spec §4.4' },
    { id: 'carry_bridge_required', side: CARRY_BRIDGE_PROXY, value: `exposure = tracked AUM (${CARRY_BRIDGE_EXPOSURE_RULE}) × ${CARRY_BRIDGE_RATE_UNBOOTSTRAPPED}/yr × ${CARRY_BRIDGE_HORIZON_DAYS}/365`, appliesTo: 'replays.bridge_required_usd on carry rows; folded into the row proxy (spec §7.1: the highest among its inputs), so every carry row with a bridge value is bound_worst', source: 'membrane/carryCoverage.ts; spec §4.4, OQ-5' },
    { id: 'deploy_fees', side: 'label', value: `liqFee ${LIQ_FEE_DEPLOY}, stipend $${STIPEND_REF_USD}, liqDebtMinimum ${LIQ_DEBT_MINIMUM_DEPLOY}`, appliesTo: 'every Membrane replay', source: 'membrane/params.ts' },
  ];
}
