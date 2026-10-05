// E1 Morpho per-event rows (spec §5 E1 row, §8.1 (c) "Morpho per-event rows", §13.3 MQ-7 "E1 USD-loop exposure",
// §11 steps 3–5).
//
// Inputs (no RPC in the build):
//   - inputs/oct10/morpho_liquidations.csv (the owner's raw pull, 886 Liquidate logs on mainnet and Base, with the
//     pre-liquidation position read): sources/oct10Morpho.ts;
//   - data/chain/e1 morpho_markets, morpho_oracles, morpho_liquidations, morpho_oracle_paths, blocks (mainnet, blocks
//     23,549,570–23,552,570; each USDe-family market's oracle classed market_price vs fixed_or_fundamental);
//   - E1M_START_READS: Morpho Blue market() and position() at the EV-1 start block for the selected mainnet markets
//     (verification reads, values recorded below);
//   - E1M_BLOCK_READS: the selected market oracle's price() at every block of EV-1 and 300 blocks past it (run-length,
//     recorded below; checked against the pull grid and the liquidations' pre/post prices).
//
// What runs:
//   1. Screen every CSV row: USD loop (USD-yielding collateral against a USD debt asset, spec §11 step 3 lists and
//      sources/clusters.ts, plus E1M_USD_YIELDING_BEYOND_LISTS / E1M_USD_DEBT_BEYOND_LIST, labeled) and inside EV-1
//      (mainnet: the block window; Base: the same clock times, E1M_BASE_WINDOW_BY_TS).
//   2. Cross-check the CSV against the chain pull: every mainnet CSV row in the window is a chain Liquidate log and
//      the raw amounts agree (csvVsChain).
//   3. For each selected position (chain, market, borrower): a `positions` row and the observed incumbent line
//      (spec §8.2 "real positions on the real path": repaid, seized × the oracle price at the liquidation − repaid,
//      bad debt); then, where an oracle path exists (mainnet), the Membrane counterparts (spec §11 step 3 mapping,
//      membraneRun.ts membraneCounterpart) under E1M_CLASS_POINTS × {same_ltv, same_buffer}, run by the E1 spec engine
//      (e1.ts e1SpecConfig / runE1SpecEngine: E = 0, master, TM-unbound, one-block latency, sale at the oracle value).
//   4. MQ-7: which USDe-family Morpho markets priced collateral with a market-price oracle on Oct 10 2025 and what
//      was liquidated in them.
//
// Wallets leave this module only as salted hashes (spec §7.1). The CSV's clear addresses stay in the internal event
// records, which no table writes.

import type { MembraneConfig, MembranePositionInit, PricePath, Tick } from '../common/contracts.ts';
import type { EventId, OraclePathRow, PositionRow, Proxy, ReplayRow, VenueRow } from '../schema.ts';
import { loadChainTable, chainSaltSource } from '../sources/chain.ts';
import type { ChainLoadOptions, ChainRowOf } from '../sources/chain.ts';
import { loadOct10Morpho, tokenDecimals, OCT10_MORPHO_SHA256 } from '../sources/oct10Morpho.ts';
import type { Oct10MorphoChain, Oct10MorphoFile, Oct10MorphoRow } from '../sources/oct10Morpho.ts';
import { E1_CHAIN_ANCHORS, morphoVenueId } from '../sources/events.ts';
import { DEV_SALT, resolveSalt, toUnits, walletHash } from '../sources/util.ts';
import { expandRuns, seriesSha256, tsFromAnchors } from '../sources/blockRuns.ts';
import type { PriceRun, TsAnchor } from '../sources/blockRuns.ts';
import { clusterPositions, isUsdYieldingCollateral, LOOPER_MIN_DEBT_USD, ltvBand, USD_DEBT } from '../sources/clusters.ts';
import { liquidationIncentiveFactor, morphoHealthFactor, toAssetsUp } from '../incumbents/morphoBlue.ts';
import type { EpisodeResult } from '../membrane/episode.ts';
import { CLASS_POINTS } from './grid.ts';
import { membraneCounterpart } from './membraneRun.ts';
import type { Counterpart } from './membraneRun.ts';
import { maxProxy } from './paths.ts';
import { cellKeyHash, noCallOutcome, pickOutcome, replayId } from './rows.ts';
import type { ProxyEntry } from './rows.ts';
import {
  E1_K_EXP_S, E1_K_FIRST_S, E1_NO_VENUE, E1_SALE_PROXY, E1_TM, e1SpecConfig, e1WindowClass, runE1SpecEngine,
} from './e1.ts';
import type { E1SpecWindowClass } from './e1.ts';

// ---------------------------------------------------------------------------------------------------------------
// Named choices
// ---------------------------------------------------------------------------------------------------------------

export const E1M_EVENT: EventId = 'EV-1';

/**
 * USD value of one loan-token unit for the selected rows (USDT, USDC): the Morpho oracle quotes collateral in loan units.
 * ASSUMPTION (label usd_assumption), the same as the E1 chain puller's USD_STABLE_USD (src/sources/pull/e1/config.ts:107).
 */
export const E1M_LOAN_ASSET_USD = 1;
/** Loan tokens E1M_LOAN_ASSET_USD may value. A selected row with another loan token throws (no silent $1). */
export const E1M_USD_LOAN_SYMBOLS: readonly string[] = ['USDC', 'USDT'];

/**
 * USD-yielding collateral the spec §11 step 3 list and sources/clusters.ts USD_YIELDING_COLLATERAL do not name, reviewed
 * by hand against every collateral symbol in the CSV (34 symbols). Rows on them are classed usd_loop_beyond_lists.
 */
export const E1M_USD_YIELDING_BEYOND_LISTS: Readonly<Record<string, string>> = {
  sUSDf: 'Falcon Finance staked USDf (an ERC-4626 share over USDf)',
  'sAMM-USDC/cUSDO': 'Aerodrome stable-pool LP of USDC and cUSDO (OpenEden compounding USDO): a USD LP with a yielding leg',
};
/** USD debt assets beyond the spec's {USDC, USDT, USDS, DAI} (clusters.ts USD_DEBT), for the same screen. */
export const E1M_USD_DEBT_BEYOND_LIST: Readonly<Record<string, string>> = {
  USDf: 'Falcon Finance synthetic dollar',
  crvUSD: 'Curve stablecoin',
  eUSD: 'Reserve eUSD',
};

/** Base is not in the E1 chain pull (mainnet blocks only): a Base row is in EV-1 when its timestamp is inside the
 *  mainnet window's clock times [start.ts, end.ts] (E1_CHAIN_ANCHORS). */
export const E1M_BASE_WINDOW_BY_TS = 'base_rows_in_ev1_by_timestamp' as const;

/**
 * Membrane class points for the counterparts. sUSDe (and every USD-yielding collateral here) has no listing, so it runs
 * every MQ-5 point (spec §3.1 "Undetermined: run all three classes"; grid.ts CLASS_POINTS, the points E3 and E4 use),
 * under both LTV maps. Beside them, the E1 line point: M = the market's LLTV with the class the E1 census rows use
 * (e1.ts e1WindowClass: no_delay above the 90% cap), m_used n/a as on the census rows; at M = LLTV same_buffer equals
 * same_ltv, so the line point is written under same_ltv only.
 */
export interface E1MorphoClassPoint {
  windowClass: E1SpecWindowClass;
  M: number;
  mUsed: 'temp_ltv' | 'cap' | 'n/a';
  source: 'mq5' | 'e1_line';
  ltvMaps: readonly ('same_ltv' | 'same_buffer')[];
}

export function e1MorphoClassPoints(lltv: number): E1MorphoClassPoint[] {
  return [
    ...CLASS_POINTS.map((p): E1MorphoClassPoint => ({ windowClass: p.windowClass, M: p.M, mUsed: p.mUsed, source: 'mq5', ltvMaps: ['same_ltv', 'same_buffer'] })),
    { windowClass: e1WindowClass(lltv), M: lltv, mUsed: 'n/a', source: 'e1_line', ltvMaps: ['same_ltv'] },
  ];
}

/** The oracle price at the liquidation must reproduce Morpho's LIF to this relative tolerance (seized·px / repaid). */
export const E1M_LIF_MATCH_REL_TOL = 1e-6;

/** Morpho Blue on Ethereum (spec §5 address kit, E4). */
export const E1M_MORPHO_BLUE = '0xbbbbbbbbbb9cc5e90e3b3af64bdaf62c37eeffcb';

/**
 * Verification reads of Morpho Blue at the EV-1 start block, made once on 2026-10-04 through sources/rpc.ts
 * clientFromEnv (public pool; host rpc.mevblocker.io; NODE_USE_ENV_PROXY=1; responses in .cache/rpc/):
 * `market(bytes32)` (0x5c60e39a) and `position(bytes32,address)` (0x93c52062) at block 23,549,570 for the selected
 * mainnet market and its two liquidated borrowers. Positions are keyed by the liquidation's `tx_hash:log_index`, so no
 * wallet address sits in source. The same position reads at each liquidation's block N − 1 (23,550,174 and 23,551,744)
 * equal the CSV's pre-liquidation reads, and so do these start-block reads: neither borrower changed the position
 * between the start of EV-1 and its liquidation. The build makes no RPC call; it checks these values against the CSV and
 * the chain tables and fails loudly when they disagree.
 */
export const E1M_START_READS = {
  block: 23_549_570,
  readOn: '2026-10-04',
  host: 'rpc.mevblocker.io',
  markets: {
    '0xdc5333039bcf15f1237133f74d5806675d83d9cf19cfd4cfdd9be674842651bf': {
      totalSupplyAssets: '1209132401862', totalSupplyShares: '1050782897672324506', totalBorrowAssets: '886051122123',
      totalBorrowShares: '753453930946288242', lastUpdate: 1_760_120_063, fee: '0',
    },
  } as Readonly<Record<string, { totalSupplyAssets: string; totalSupplyShares: string; totalBorrowAssets: string; totalBorrowShares: string; lastUpdate: number; fee: string }>>,
  positions: {
    '0x1be0073541e0b186e32064854b533124dc4a3b3d004c865d746eaef26a023601:38': {
      supplyShares: '0', borrowShares: '169918243666355611', collateral: '182311046720733667663059',
    },
    '0x7d7f397c088841f8c6803f86f50223c40c19e21c782a730276185dd45820079a:19': {
      supplyShares: '0', borrowShares: '107160506684104', collateral: '115000000000000000000',
    },
  } as Readonly<Record<string, { supplyShares: string; borrowShares: string; collateral: string }>>,
} as const;

/** Debt basis of the start position: borrow shares at the market's STORED totals at the start block (last accrued at
 *  lastUpdate, before the block), not accrued to the block; the engine then holds debt flat (rate_scenario_in_salr_only). */
export const E1M_DEBT_BASIS = 'stored_market_totals_at_start_block' as const;

/**
 * Debt basis of a position with no chain pull (Base), taken at its liquidation. Morpho accrues interest inside
 * liquidate() before its health check (Morpho.sol `_accrueInterest` then `_isHealthy`), so the debt the liquidation saw is
 * the borrower's shares at the post-accrual share price the repay itself used: ceil(repaid_assets · pre_borrow_shares /
 * repaid_shares) (repaid_assets = toAssetsUp(repaid_shares), so this is within 1 raw unit of toAssetsUp(pre_borrow_shares)).
 * The CSV's pre_debt_assets_raw_preaccrual is the stored debt before that accrual: with it, the position is healthy at
 * the price the liquidation implies, which contradicts the liquidation.
 */
export const E1M_DEBT_BASIS_AT_LIQUIDATION = 'post_accrual_share_price_of_the_repay' as const;

/** Debt (raw loan units) at the liquidation under E1M_DEBT_BASIS_AT_LIQUIDATION. Throws when the repay moved no shares. */
export function debtAtLiquidationRaw(r: Pick<Oct10MorphoRow, 'repaid_assets' | 'repaid_shares' | 'pre_borrow_shares'>): bigint {
  const assets = BigInt(r.repaid_assets);
  const shares = BigInt(r.repaid_shares);
  const pre = BigInt(r.pre_borrow_shares);
  if (shares <= 0n) throw new Error('e1morpho: repaid_shares = 0, no post-accrual share price (E1M_DEBT_BASIS_AT_LIQUIDATION)');
  if (shares > pre) throw new Error(`e1morpho: repaid_shares ${shares} > pre_borrow_shares ${pre}`);
  return (assets * pre + shares - 1n) / shares;
}

/** Resolution of the EV-1 Morpho oracle path: one tick per block (E1M_BLOCK_READS). */
export const E1M_PATH_RESOLUTION = 'every_block' as const;

/**
 * price() of the selected oracle at EVERY block from the EV-1 start through 300 blocks past the E1 pull end (blocks
 * 23,549,570–23,552,870, 3,301 reads), read once on 2026-10-05 by src/sources/pull/e1/morphoBlockPrices.ts through
 * sources/rpc.ts clientFromEnv (public pool: rpc.mevblocker.io served every read; NODE_USE_ENV_PROXY=1; responses in
 * .cache/rpc/). Every run boundary (the first block of a run and the block before it, 31 blocks) was re-read uncached
 * on mainnet.gateway.tenderly.co: 0 mismatches. Recorded run-length: a run's price holds from its block until the next
 * run's block − 1. `sha256` digests the per-block series (`block,price_raw\n` per block, morphoBlockPrices.ts seriesSha256).
 * The blocks past the E1 pull (`tsFrom` on), which data/chain/e1 `blocks` does not hold, carry their timestamps as
 * anchors: ts = anchor.ts + 12 · (block − anchor.block) up to the next anchor (an anchor follows a missed slot).
 *
 * Why every block: spec §4.1 times are per block (t_breach is the first block with L > M; the call is at the first block
 * ≥ t_breach + k_first). The E1 pull grid samples price() every 5 blocks (20:00Z–23:00Z), then every 50, so on the grid
 * alone a breach and its call land up to one grid step late. The build checks these runs against every grid sample and
 * every liquidation's pre/post price() and fails loudly when one differs. The reads past block 23,552,570 never enter a
 * replay row: they feed the after-pull diagnostic only (E1MorphoMembraneRun.afterPull).
 */
export interface E1MorphoBlockReads {
  readOn: string;
  client: string;
  fromBlock: number;
  toBlock: number;
  reads: number;
  sha256: string;
  runs: readonly PriceRun[];
  tsFrom: number;
  tsAnchors: readonly TsAnchor[];
  crosscheck: { host: string; blocks: number; mismatches: number };
}

export const E1M_BLOCK_READS: Readonly<Record<string, E1MorphoBlockReads>> = {
  '0xe47e36457d0cf83a74ae1e45382b7a044f7abd99': {
    readOn: '2026-10-05', client: 'public_pool: rpc.mevblocker.io, mainnet.gateway.tenderly.co, eth.drpc.org',
    fromBlock: 23_549_570, toBlock: 23_552_870, reads: 3_301,
    sha256: '4e01f1c8feb7dfd89a6b703b84237c56996c8337ea20ecc4047dbbb265524142',
    runs: [
      { block: 23_549_570, price_raw: '1201881692050219244311944' },
      { block: 23_550_045, price_raw: '1198419988434553552165015' },
      { block: 23_550_098, price_raw: '1199396847882020922454657' },
      { block: 23_550_110, price_raw: '1199229274613400444516754' },
      { block: 23_550_175, price_raw: '1196297848934422917786750' },
      { block: 23_550_176, price_raw: '1198127208726083389343111' },
      { block: 23_550_189, price_raw: '1195692940337566331127031' },
      { block: 23_550_202, price_raw: '1197454204174560146836051' },
      { block: 23_550_262, price_raw: '1197196185203013220573902' },
      { block: 23_550_285, price_raw: '1194188272494953613014209' },
      { block: 23_550_328, price_raw: '1196320214384440223930315' },
      { block: 23_550_352, price_raw: '1194614495808764306382809' },
      { block: 23_550_374, price_raw: '1196959688565831734067835' },
      { block: 23_550_394, price_raw: '1194561834398957908657909' },
      { block: 23_550_414, price_raw: '1192162498632752294490240' },
      { block: 23_550_443, price_raw: '1195157314459452723919653' },
      { block: 23_550_564, price_raw: '1197015022678562528036684' },
    ],
    tsFrom: 23_552_571, tsAnchors: [{ block: 23_552_571, ts: 1_760_162_627 }, { block: 23_552_839, ts: 1_760_165_855 }],
    crosscheck: { host: 'mainnet.gateway.tenderly.co', blocks: 31, mismatches: 0 },
  },
};

// ---------------------------------------------------------------------------------------------------------------
// Screen
// ---------------------------------------------------------------------------------------------------------------

export type E1MorphoLoopClass = 'usd_loop' | 'usd_loop_beyond_lists' | 'not_usd_loop';
export type E1MorphoNotLoopReason = 'collateral_not_usd_yielding' | 'debt_not_usd';

/** USD loop by collateral and loan symbol (spec §11 step 3; the beyond-list extensions are labeled). */
export function e1MorphoLoopClass(collateral: string, loan: string): { cls: E1MorphoLoopClass; reason: E1MorphoNotLoopReason | null } {
  const collSpec = isUsdYieldingCollateral(collateral);
  const collAny = collSpec || collateral in E1M_USD_YIELDING_BEYOND_LISTS;
  const debtSpec = USD_DEBT.includes(loan);
  const debtAny = debtSpec || loan in E1M_USD_DEBT_BEYOND_LIST;
  if (!collAny) return { cls: 'not_usd_loop', reason: 'collateral_not_usd_yielding' };
  if (!debtAny) return { cls: 'not_usd_loop', reason: 'debt_not_usd' };
  return { cls: collSpec && debtSpec ? 'usd_loop' : 'usd_loop_beyond_lists', reason: null };
}

/** Inside EV-1: mainnet by block (the pulled window), Base by timestamp (E1M_BASE_WINDOW_BY_TS). */
export function inEv1Window(r: Pick<Oct10MorphoRow, 'chain' | 'block_number' | 'ts'>): boolean {
  const a = E1_CHAIN_ANCHORS;
  if (r.chain === 'mainnet') return r.block_number >= a.start.block && r.block_number <= a.end.block;
  return r.ts >= a.start.ts && r.ts <= a.end.ts;
}

export interface E1MorphoCandidate {
  chain: Oct10MorphoChain; block: number; ts: number; tx_hash: string; log_index: number; market_id: string;
  collateral: string; loan: string; lltv: number; cls: E1MorphoLoopClass; inWindow: boolean; repaid_units: number;
  bad_debt_units: number; selected: boolean; note: string;
}

export interface E1MorphoScreen {
  rows: number;
  byChain: Record<Oct10MorphoChain, number>;
  inWindow: Record<Oct10MorphoChain, number>;
  byClass: Record<E1MorphoLoopClass, { rows: number; inWindow: number }>;
  /** Every row classed as a USD loop (in or out of the window), with why it is or is not selected. */
  candidates: E1MorphoCandidate[];
  /** Every collateral symbol in the file → its screen decision for a USD loan. */
  collateralDecision: Record<string, 'usd_yielding_spec' | 'usd_yielding_beyond_lists' | 'not_usd_yielding'>;
}

// ---------------------------------------------------------------------------------------------------------------
// Outputs
// ---------------------------------------------------------------------------------------------------------------

type E1Market = ChainRowOf<'e1', 'morpho_markets'>;
type E1Liq = ChainRowOf<'e1', 'morpho_liquidations'>;
type E1PathRow = ChainRowOf<'e1', 'morpho_oracle_paths'>;

/** One selected Liquidate log. `csv` holds clear addresses: internal only, never written to a table. */
export interface E1MorphoEvent {
  key: string;
  csv: Oct10MorphoRow;
  chainRow: E1Liq | null;
  cls: E1MorphoLoopClass;
  repaidUsd: number;
  seizedUnits: number;
  badDebtUsd: number;
  lif: number;
  /** Oracle price at the liquidation, loan units per collateral unit, and where it comes from. */
  pxLiq: number;
  pxLiqSource: 'oracle_post' | 'oracle_pre' | 'implied_from_lif';
  /** seized × pxLiq − repaid (USD): what the liquidation incentive cost the borrower at the oracle. */
  lifCostUsd: number;
}

export interface E1MorphoStart {
  block: number | null;
  ts: number | null;
  collateralUnits: number;
  debtUsd: number;
  px: number;
  ltv: number;
  hf: number;
  equityUsd: number;
  basis: 'start_block_verified_on_chain' | 'at_liquidation_post_accrual_debt_implied_price';
}

/**
 * Diagnostic, never a row: a run whose delay timer is still armed at the EV-1 path end, re-run on the path extended by
 * E1M_BLOCK_READS past the pull (observed price() at every block past the window). `expiryCallTs` = timer + W + k_exp; the
 * expiry call is at the first block at or after it.
 */
export interface E1MorphoAfterPull {
  timerStartTs: number;
  expiryCallTs: number;
  /** Raw D/C at the last after-pull tick (the sale needs D/C > M at the expiry call). */
  ltvAtLastRead: number;
  t_sale_ts: number | null;
  exposed_usd: number;
  fees_usd: number;
  landing_ltv: number | null;
  /** Why the extended run cannot see the expiry (no reads for this oracle, or the reads end before it); null when it can. */
  unresolved: string | null;
}

export interface E1MorphoMembraneRun {
  point: E1MorphoClassPoint;
  ltvMap: 'same_ltv' | 'same_buffer';
  cp: Counterpart;
  result: EpisodeResult | null;
  row: ReplayRow;
  afterPull: E1MorphoAfterPull | null;
}

export interface E1MorphoPosition {
  row: PositionRow;
  chain: Oct10MorphoChain;
  marketId: string;
  oracle: string;
  oracleClass: string | null;
  lltv: number;
  loanSymbol: string;
  events: E1MorphoEvent[];
  start: E1MorphoStart;
  /** First path tick with HF < 1 for the start position held (debt flat); null without a path. */
  incumbentBreach: { block: number; ts: number } | null;
  incumbentRow: ReplayRow;
  membrane: E1MorphoMembraneRun[];
  /** Why no Membrane counterpart ran (null when they ran). */
  membraneSkipped: string | null;
  isLooper: boolean;
}

export interface E1MorphoPath {
  oracle: string;
  /** Oracle scale: price_raw / 10^scaleDecimals = loan units per collateral unit (oracleScaleDecimals). */
  scaleDecimals: number;
  /** One tick per block of EV-1 (price() from E1M_BLOCK_READS, timestamps from data/chain/e1 blocks). */
  path: PricePath;
  resolution: typeof E1M_PATH_RESOLUTION;
  /** Price runs inside EV-1 (a run holds one price() value over consecutive blocks). */
  runsInWindow: number;
  /** Pull grid samples (morpho_oracle_paths) checked equal to the block reads. */
  gridChecked: number;
  /** Liquidation pre/post prices (morpho_liquidations) checked equal to the block reads. */
  liquidationPricesChecked: number;
  /** Ticks past the EV-1 end (E1M_BLOCK_READS beyond the pull): the after-pull diagnostic only, never a row. */
  afterPull: Tick[];
  startPx: number;
  minPx: number;
  minBlock: number;
  endPx: number;
}

export interface E1MorphoMq7Market {
  market_id: string; venue_id: string; collateral: string; loan: string; lltv: number; oracle: string; oracle_type: string;
  oracle_class: string | null; borrow_start_units: number; oracle_min_vs_start: number; oracle_min_block: number;
  liquidations: number; repaid_units: number; seized_units: number; bad_debt_units: number; lif_cost_units: number;
}

export interface E1MorphoMq7 {
  usdeFamilyMarkets: number;
  marketPriced: E1MorphoMq7Market[];
  fixedOrFundamental: { markets: number; liquidations: number; largestOracleMoveVsStart: number };
  liquidatedMarketPriced: { markets: number; logs: number; repaidUsd: number; seizedUnits: number; badDebtUsd: number; lifCostUsd: number };
  /** The CSV's in-window rows in USDe-family markets (mainnet), and whether they are exactly the chain's logs. */
  csvRowsInUsdeFamily: number;
  csvAgreesWithChain: boolean;
  answer: string;
}

export interface E1MorphoCrossCheck {
  chainRows: number;
  csvMainnetInWindow: number;
  matched: number;
  csvOnly: number;
  chainOnly: number;
  mismatches: { key: string; field: string; csv: string; chain: string }[];
  borrowerHashChecked: boolean;
}

export interface E1MorphoOutput {
  source: { csv: string; sha256: string; rows: number };
  screen: E1MorphoScreen;
  csvVsChain: E1MorphoCrossCheck;
  events: E1MorphoEvent[];
  positions: E1MorphoPosition[];
  paths: E1MorphoPath[];
  /** `positions` table rows (spec §7.1). */
  positionRows: PositionRow[];
  /** `replays` rows: the incumbent observed line per position, then its Membrane counterparts. */
  replays: ReplayRow[];
  /** Membrane cells of looper positions (cluster without not_looper), for the clean-story rows (build.ts cellHypothesis). */
  usdLoopCells: string[];
  mq7: E1MorphoMq7;
  /** MANIFEST label counts these rows add (engine labels, counterpart flags, input labels). */
  labelCounts: Record<string, number>;
  hashSalt: 'env' | 'dev';
}

// ---------------------------------------------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------------------------------------------

function bump(m: Record<string, number>, k: string, n: number = 1): void {
  m[k] = (m[k] ?? 0) + n;
}

function loanUsd(symbol: string, units: number): number {
  if (!E1M_USD_LOAN_SYMBOLS.includes(symbol)) throw new Error(`e1morpho: no USD value for loan token ${symbol} (E1M_USD_LOAN_SYMBOLS)`);
  return units * E1M_LOAN_ASSET_USD;
}

/** '/'-free form of a symbol for a cluster id segment ('sAMM-USDC/cUSDO' → 'sAMM-USDC_cUSDO'); the row keeps the symbol. */
export function clusterSegment(symbol: string): string {
  return symbol.split('/').join('_');
}

/** Morpho oracle scale: price() = loan raw per collateral raw × 1e36, so loan units per collateral unit = raw / 10^(36 + loanDec − collDec). */
export function oracleScaleDecimals(loanDecimals: number, collateralDecimals: number): number {
  return 36 + loanDecimals - collateralDecimals;
}

/**
 * The oracle path of one Morpho oracle on EV-1, one tick per block (E1M_PATH_RESOLUTION): price() from E1M_BLOCK_READS
 * (re-expanded and checked against its sha256), timestamps from data/chain/e1 `blocks` inside the pull and from the
 * reads' anchors past it. Every pull grid sample and every liquidation's pre (block N − 1) and post (block N) price()
 * must equal the block reads, or this throws.
 */
export function e1MorphoOraclePath(oracle: string, gridRows: readonly E1PathRow[], liqs: readonly E1Liq[], scaleDecimals: number,
  blockTs: ReadonlyMap<number, number>, reads: E1MorphoBlockReads | undefined = E1M_BLOCK_READS[oracle]): E1MorphoPath {
  if (!reads) throw new Error(`e1morpho: no every-block price() reads for oracle ${oracle} (E1M_BLOCK_READS; read them with src/sources/pull/e1/morphoBlockPrices.ts)`);
  const from = E1_CHAIN_ANCHORS.start.block;
  const to = E1_CHAIN_ANCHORS.end.block;
  if (reads.fromBlock > from || reads.toBlock < to) throw new Error(`e1morpho: E1M_BLOCK_READS for ${oracle} cover ${reads.fromBlock}–${reads.toBlock}, not EV-1 ${from}–${to}`);
  if (reads.tsFrom !== to + 1) throw new Error(`e1morpho: E1M_BLOCK_READS timestamps must start at the block after the pull (${to + 1})`);
  const series = expandRuns(reads.runs, reads.fromBlock, reads.toBlock);
  if (seriesSha256(reads.fromBlock, series) !== reads.sha256) throw new Error(`e1morpho: E1M_BLOCK_READS for ${oracle}: runs do not reproduce the recorded sha256`);
  const rawAt = (b: number): bigint => {
    const v = series[b - reads.fromBlock];
    if (v === undefined) throw new Error(`e1morpho: no block read for ${oracle} at block ${b}`);
    return v;
  };
  const grid = gridRows.filter((r) => r.oracle === oracle);
  if (grid.length < 2) throw new Error(`e1morpho: oracle ${oracle} has ${grid.length} path rows in morpho_oracle_paths`);
  for (const r of grid) {
    if (r.scale_decimals !== scaleDecimals) throw new Error(`e1morpho: oracle ${oracle} path scale ${r.scale_decimals} ≠ market scale ${scaleDecimals}`);
    if (BigInt(r.price_raw) !== rawAt(r.block)) throw new Error(`e1morpho: oracle ${oracle} grid ${r.price_raw} ≠ block read ${rawAt(r.block)} at block ${r.block}`);
  }
  let liqChecked = 0;
  for (const l of liqs) {
    if (BigInt(l.oracle_price_post_raw) !== rawAt(l.block)) throw new Error(`e1morpho: oracle ${oracle} liquidation post ${l.oracle_price_post_raw} ≠ block read at ${l.block}`);
    if (BigInt(l.oracle_price_pre_raw) !== rawAt(l.block - 1)) throw new Error(`e1morpho: oracle ${oracle} liquidation pre ${l.oracle_price_pre_raw} ≠ block read at ${l.block - 1}`);
    liqChecked += 2;
  }
  const tick = (b: number, ts: number): Tick => {
    const px = toUnits(rawAt(b), scaleDecimals) * E1M_LOAN_ASSET_USD;
    return { block: b, ts, collateralPx: px, marketPx: px };
  };
  const ticks: Tick[] = [];
  for (let b = from; b <= to; b++) {
    const ts = blockTs.get(b);
    if (ts === undefined) throw new Error(`e1morpho: data/chain/e1 blocks has no timestamp for block ${b}`);
    ticks.push(tick(b, ts));
  }
  const afterPull: Tick[] = [];
  for (let b = to + 1; b <= reads.toBlock; b++) afterPull.push(tick(b, tsFromAnchors(reads.tsAnchors, b)));
  const all = [...ticks, ...afterPull];
  for (let i = 1; i < all.length; i++) {
    if (!(all[i]!.ts > all[i - 1]!.ts)) throw new Error(`e1morpho: oracle ${oracle} ticks out of time order at block ${all[i]!.block}`);
  }
  let min = ticks[0]!;
  for (const t of ticks) if (t.collateralPx < min.collateralPx) min = t;
  const runsInWindow = reads.runs.filter((r) => r.block <= to).length;
  return {
    oracle, scaleDecimals, path: { id: `e1m:${oracle}`, ticks, proxy: 'none', proxyErrUsd: null }, resolution: E1M_PATH_RESOLUTION, runsInWindow,
    gridChecked: grid.length, liquidationPricesChecked: liqChecked, afterPull,
    startPx: ticks[0]!.collateralPx, minPx: min.collateralPx, minBlock: min.block, endPx: ticks[ticks.length - 1]!.collateralPx,
  };
}

/** The oracle price the liquidation used: price() after the block (post), before it (pre), or implied by Morpho's LIF. */
export function liquidationPrice(e: { repaidUnits: number; seizedUnits: number; lif: number; postPx: number | null; prePx: number | null }):
  { px: number; source: E1MorphoEvent['pxLiqSource'] } {
  const implied = (e.repaidUnits * e.lif) / e.seizedUnits;
  for (const [px, source] of [[e.postPx, 'oracle_post'], [e.prePx, 'oracle_pre']] as const) {
    if (px === null) continue;
    if (Math.abs((e.seizedUnits * px) / e.repaidUnits / e.lif - 1) <= E1M_LIF_MATCH_REL_TOL) return { px, source };
  }
  return { px: implied, source: 'implied_from_lif' };
}

// ---------------------------------------------------------------------------------------------------------------
// The run
// ---------------------------------------------------------------------------------------------------------------

export interface E1MorphoOptions extends ChainLoadOptions {
  csv?: Oct10MorphoFile;
  env?: Record<string, string | undefined>;
}

/** Build the E1 Morpho per-event rows. Reads only committed inputs. Entry point for build.ts. */
export function runE1Morpho(opts: E1MorphoOptions = {}): E1MorphoOutput {
  const csv = opts.csv ?? loadOct10Morpho();
  const env = opts.env ?? process.env;
  const { salt, source: hashSalt } = resolveSalt(env);
  const markets = loadChainTable('e1', 'morpho_markets', opts);
  const chainLiqs = loadChainTable('e1', 'morpho_liquidations', opts);
  const gridRows = loadChainTable('e1', 'morpho_oracle_paths', opts);
  const blockTs = new Map(loadChainTable('e1', 'blocks', opts).map((b) => [b.block, b.ts]));
  const marketById = new Map(markets.map((m) => [m.id, m]));
  const decimals = tokenDecimals(csv.rows);
  const labels: Record<string, number> = {};

  // ---- 1. screen ----
  const screen: E1MorphoScreen = {
    rows: csv.rows.length, byChain: { mainnet: 0, base: 0 }, inWindow: { mainnet: 0, base: 0 },
    byClass: { usd_loop: { rows: 0, inWindow: 0 }, usd_loop_beyond_lists: { rows: 0, inWindow: 0 }, not_usd_loop: { rows: 0, inWindow: 0 } },
    candidates: [], collateralDecision: {},
  };
  const selected: { row: Oct10MorphoRow; cls: E1MorphoLoopClass }[] = [];
  for (const r of csv.rows) {
    const w = inEv1Window(r);
    const { cls } = e1MorphoLoopClass(r.collateral_symbol, r.loan_symbol);
    screen.byChain[r.chain]++;
    if (w) screen.inWindow[r.chain]++;
    screen.byClass[cls].rows++;
    if (w) screen.byClass[cls].inWindow++;
    if (!(r.collateral_symbol in screen.collateralDecision)) {
      screen.collateralDecision[r.collateral_symbol] = isUsdYieldingCollateral(r.collateral_symbol) ? 'usd_yielding_spec'
        : r.collateral_symbol in E1M_USD_YIELDING_BEYOND_LISTS ? 'usd_yielding_beyond_lists' : 'not_usd_yielding';
    }
    if (cls === 'not_usd_loop') continue;
    const note = !w ? `outside EV-1 (${r.chain === 'mainnet' ? `block ${r.block_number}` : `ts ${r.ts}`})`
      : cls === 'usd_loop_beyond_lists' ? `beyond the spec lists: ${E1M_USD_YIELDING_BEYOND_LISTS[r.collateral_symbol] ?? r.collateral_symbol}` +
        (USD_DEBT.includes(r.loan_symbol) ? '' : `; debt ${r.loan_symbol}: ${E1M_USD_DEBT_BEYOND_LIST[r.loan_symbol]}`)
      : 'spec USD loop';
    screen.candidates.push({
      chain: r.chain, block: r.block_number, ts: r.ts, tx_hash: r.tx_hash, log_index: r.log_index, market_id: r.market_id,
      collateral: r.collateral_symbol, loan: r.loan_symbol, lltv: r.lltv, cls, inWindow: w, repaid_units: r.repaid_assets_normalized,
      bad_debt_units: r.bad_debt_assets_normalized, selected: w, note,
    });
    if (w) selected.push({ row: r, cls });
  }
  // Deterministic order: chain id, block, log index (the file lists Base before mainnet).
  selected.sort((a, b) => a.row.chain_id - b.row.chain_id || a.row.block_number - b.row.block_number || a.row.log_index - b.row.log_index);

  // ---- 2. CSV ↔ chain ----
  const csvVsChain = crossCheck(csv.rows, chainLiqs);

  // ---- 3. events ----
  const chainByKey = new Map(chainLiqs.map((l) => [`${l.tx_hash}:${l.log_index}`, l]));
  const events: E1MorphoEvent[] = selected.map(({ row: r, cls }) => {
    const key = `${r.tx_hash}:${r.log_index}`;
    const chainRow = r.chain === 'mainnet' ? chainByKey.get(key) ?? null : null;
    if (r.chain === 'mainnet' && chainRow === null) throw new Error(`e1morpho: mainnet log ${key} is not in data/chain/e1 morpho_liquidations`);
    const loanDec = decimals.get(`${r.chain}:${r.loan_token}`);
    const collDec = decimals.get(`${r.chain}:${r.collateral_token}`);
    if (loanDec === undefined || collDec === undefined) throw new Error(`e1morpho: no decimals for ${key}`);
    const m = r.chain === 'mainnet' ? marketById.get(r.market_id) : undefined;
    if (m && (m.loan_decimals !== loanDec || m.collateral_decimals !== collDec)) throw new Error(`e1morpho: CSV decimals ≠ chain decimals for ${r.market_id}`);
    const repaidUnits = toUnits(r.repaid_assets, loanDec);
    const seizedUnits = toUnits(r.seized_assets, collDec);
    const badUnits = toUnits(r.bad_debt_assets, loanDec);
    const lif = liquidationIncentiveFactor(r.lltv);
    const scale = oracleScaleDecimals(loanDec, collDec);
    const lp = liquidationPrice({
      repaidUnits, seizedUnits, lif,
      postPx: chainRow ? toUnits(chainRow.oracle_price_post_raw, scale) : null,
      prePx: chainRow ? toUnits(chainRow.oracle_price_pre_raw, scale) : null,
    });
    const repaidUsd = loanUsd(r.loan_symbol, repaidUnits);
    return {
      key: `${r.chain}:${key}`, csv: r, chainRow, cls, repaidUsd, seizedUnits, badDebtUsd: loanUsd(r.loan_symbol, badUnits), lif,
      pxLiq: lp.px * E1M_LOAN_ASSET_USD, pxLiqSource: lp.source, lifCostUsd: seizedUnits * lp.px * E1M_LOAN_ASSET_USD - repaidUsd,
    };
  });

  // ---- paths (mainnet markets of the selected events) ----
  const paths = new Map<string, E1MorphoPath>();
  for (const e of events) {
    if (e.csv.chain !== 'mainnet') continue;
    const m = marketById.get(e.csv.market_id);
    if (!m) throw new Error(`e1morpho: market ${e.csv.market_id} is not in data/chain/e1 morpho_markets`);
    if (paths.has(m.oracle)) continue;
    const mids = new Set(markets.filter((x) => x.oracle === m.oracle).map((x) => x.id));
    paths.set(m.oracle, e1MorphoOraclePath(m.oracle, gridRows, chainLiqs.filter((l) => mids.has(l.market_id)),
      oracleScaleDecimals(m.loan_decimals, m.collateral_decimals), blockTs));
  }

  // ---- positions (chain, market, borrower) ----
  const groups = new Map<string, E1MorphoEvent[]>();
  for (const e of events) {
    const k = `${e.csv.chain}:${e.csv.market_id}:${e.csv.borrower}`;
    const a = groups.get(k) ?? [];
    a.push(e);
    groups.set(k, a);
  }
  const prelim: { evs: E1MorphoEvent[]; row: PositionRow; start: E1MorphoStart; market: E1Market | null; path: E1MorphoPath | null }[] = [];
  for (const evs of groups.values()) {
    evs.sort((a, b) => a.csv.block_number - b.csv.block_number || a.csv.log_index - b.csv.log_index);
    const first = evs[0]!.csv;
    const m = first.chain === 'mainnet' ? marketById.get(first.market_id) ?? null : null;
    const path = m ? paths.get(m.oracle) ?? null : null;
    const start = startState(first, evs[0]!, m, path, decimals, labels);
    const venueId = morphoVenueId(first.chain_id, first.market_id);
    const wh = walletHash(first.borrower, salt);
    prelim.push({
      evs, market: m, path, start,
      row: {
        position_key: `${E1M_EVENT}:morpho:${venueId}:${wh}`, event_id: E1M_EVENT, protocol: 'morpho', chain_id: first.chain_id,
        venue_id: venueId, wallet_hash: wh, collateral: first.collateral_symbol, debt_asset: first.loan_symbol, ltv: start.ltv,
        lltv_or_lt: first.lltv, size_usd: start.debtUsd, deployed_usd: null, cluster_id: '', open_ts: null, close_ts: null,
      },
    });
  }
  // Clusters (spec §11 step 3): spec-list loopers ≥ $1,000 through clusters.ts; the rest keep a labeled id.
  const loopers = prelim.filter((p) => p.evs[0]!.cls === 'usd_loop' && p.row.size_usd >= LOOPER_MIN_DEBT_USD);
  const cl = clusterPositions(loopers.map((p) => p.row));
  if (cl.excluded.length > 0) throw new Error(`e1morpho: clusters.ts excluded a pre-screened looper (${cl.excluded[0]!.reason})`);
  const clusterOf = new Map(cl.rows.map((r) => [r.position_key, r.cluster_id]));
  for (const p of prelim) {
    const c = clusterOf.get(p.row.position_key);
    const seg = clusterSegment(p.row.collateral);
    p.row.cluster_id = c ?? (p.row.size_usd < LOOPER_MIN_DEBT_USD ? `${E1M_EVENT}/morpho/${seg}/not_looper:debt_below_min`
      : `${E1M_EVENT}/morpho/${seg}/usd_loop_beyond_lists`);
  }

  // ---- incumbent rows and Membrane counterparts ----
  const positions: E1MorphoPosition[] = [];
  const replays: ReplayRow[] = [];
  const usdLoopCells = new Set<string>();
  for (const p of prelim) {
    const first = p.evs[0]!;
    const isLooper = !p.row.cluster_id.includes('not_looper');
    const breach = p.path ? firstHfBreach(p.path.path, p.start, first.csv.lltv) : null;
    const incumbentRow = incumbentReplayRow(p.row, p.evs, breach);
    replays.push(incumbentRow);
    bump(labels, `e1m_incumbent_liq_price:${first.pxLiqSource}`, p.evs.length);
    if (first.cls === 'usd_loop_beyond_lists') bump(labels, 'e1m_usd_yielding_beyond_lists');
    const runs: E1MorphoMembraneRun[] = [];
    let skipped: string | null = null;
    if (p.path === null) {
      skipped = `no oracle path: ${p.row.chain_id === 1 ? 'oracle not in morpho_oracle_paths' : 'Base is not in the E1 chain pull (mainnet only)'}`;
      bump(labels, 'e1m_membrane_not_run:no_oracle_path');
    } else {
      for (const point of e1MorphoClassPoints(first.csv.lltv)) {
        for (const ltvMap of point.ltvMaps) {
          const run = membraneRun(p.row, p.start, p.path, point, ltvMap, labels);
          runs.push(run);
          replays.push(run.row);
          if (isLooper) usdLoopCells.add(run.row.cell_key);
        }
      }
    }
    positions.push({
      row: p.row, chain: first.csv.chain, marketId: first.csv.market_id, oracle: first.csv.oracle,
      oracleClass: p.market ? p.market.oracle_class : null, lltv: first.csv.lltv, loanSymbol: first.csv.loan_symbol, events: p.evs,
      start: p.start, incumbentBreach: breach, incumbentRow, membrane: runs, membraneSkipped: skipped, isLooper,
    });
  }

  return {
    source: { csv: 'inputs/oct10/morpho_liquidations.csv', sha256: csv.sha256, rows: csv.rows.length },
    screen, csvVsChain, events, positions, paths: [...paths.values()], positionRows: positions.map((p) => p.row), replays,
    usdLoopCells: [...usdLoopCells], mq7: mq7(markets, chainLiqs, csv.rows), labelCounts: labels, hashSalt,
  };
}

/** Start state of a position (spec §11 step 3: at the event start block). */
function startState(r: Oct10MorphoRow, ev: E1MorphoEvent, m: E1Market | null, path: E1MorphoPath | null,
  decimals: Map<string, number>, labels: Record<string, number>): E1MorphoStart {
  const loanDec = decimals.get(`${r.chain}:${r.loan_token}`)!;
  const collDec = decimals.get(`${r.chain}:${r.collateral_token}`)!;
  if (m && path) {
    const mk = E1M_START_READS.markets[m.id];
    const pos = E1M_START_READS.positions[`${r.tx_hash}:${r.log_index}`];
    if (!mk || !pos) throw new Error(`e1morpho: no start-block read for ${r.market_id} / ${r.tx_hash}:${r.log_index} (E1M_START_READS)`);
    // The reads must agree with the committed inputs: the market's stored totals with morpho_markets, the position with
    // the CSV's pre-liquidation read (so the position is unchanged from the start to the liquidation).
    if (mk.totalBorrowAssets !== m.total_borrow_assets_start_raw || mk.lastUpdate !== m.last_update_start ||
      mk.totalSupplyAssets !== m.total_supply_assets_start_raw) {
      throw new Error(`e1morpho: E1M_START_READS market ${m.id} disagrees with morpho_markets`);
    }
    if (pos.collateral !== r.pre_collateral_raw || pos.borrowShares !== r.pre_borrow_shares) {
      throw new Error(`e1morpho: start-block position for ${r.tx_hash}:${r.log_index} differs from the CSV pre-liquidation read`);
    }
    if (path.path.ticks[0]!.block !== E1M_START_READS.block) throw new Error('e1morpho: oracle path does not start at the EV-1 start block');
    const debtRaw = toAssetsUp(BigInt(pos.borrowShares), BigInt(mk.totalBorrowAssets), BigInt(mk.totalBorrowShares));
    const debtUsd = loanUsd(r.loan_symbol, toUnits(debtRaw, loanDec));
    const units = toUnits(pos.collateral, collDec);
    const px = path.startPx;
    bump(labels, 'e1m_start_position_verified_on_chain');
    bump(labels, `e1m_debt_basis:${E1M_DEBT_BASIS}`);
    return {
      block: E1M_START_READS.block, ts: path.path.ticks[0]!.ts, collateralUnits: units, debtUsd, px, ltv: debtUsd / (units * px),
      hf: morphoHealthFactor(units, debtUsd, px, r.lltv), equityUsd: units * px - debtUsd, basis: 'start_block_verified_on_chain',
    };
  }
  // No chain pull for this chain: the position the liquidation saw, at the price it implies (labeled). The debt is the
  // post-accrual debt (E1M_DEBT_BASIS_AT_LIQUIDATION), not the CSV's pre-accrual stored debt.
  const units = toUnits(r.pre_collateral_raw, collDec);
  const debtUsd = loanUsd(r.loan_symbol, toUnits(debtAtLiquidationRaw(r), loanDec));
  bump(labels, 'e1m_position_at_liquidation_implied_price');
  bump(labels, `e1m_debt_basis:${E1M_DEBT_BASIS_AT_LIQUIDATION}`);
  return {
    block: null, ts: null, collateralUnits: units, debtUsd, px: ev.pxLiq, ltv: debtUsd / (units * ev.pxLiq),
    hf: morphoHealthFactor(units, debtUsd, ev.pxLiq, r.lltv), equityUsd: units * ev.pxLiq - debtUsd,
    basis: 'at_liquidation_post_accrual_debt_implied_price',
  };
}

/** First tick where the start position, held with debt flat, has HF < 1 (Morpho `_isHealthy`, float form). */
export function firstHfBreach(path: PricePath, start: Pick<E1MorphoStart, 'collateralUnits' | 'debtUsd'>, lltv: number): { block: number; ts: number } | null {
  for (const t of path.ticks) {
    if (morphoHealthFactor(start.collateralUnits, start.debtUsd, t.collateralPx, lltv) < 1) return { block: t.block, ts: t.ts };
  }
  return null;
}

function incumbentReplayRow(pos: PositionRow, evs: readonly E1MorphoEvent[], breach: { block: number; ts: number } | null): ReplayRow {
  const cell = cellKeyHash({
    mechanism: 'spec', return_leg: 'n/a', stress_scenario: 'n/a', bond_scenario: 'n/a', event_id: E1M_EVENT, cluster_id: pos.cluster_id,
    protocol: 'morpho', collateral: pos.collateral, venue_id: pos.venue_id, curator_vault_id: null, ltv_band: ltvBand(pos.lltv_or_lt, pos.ltv),
    ltv_map: 'same_ltv', size_line: '1x', serve_rank: 'only', window_class: 'n/a', m_used: 'n/a', oracle_id: 'incumbent',
    rate_scenario: 'n/a', ov_scenario: 'n/a', tm_scenario: 'n/a', policy_scenario: 'baseline', borrower_policy: 'none', fill_rule: 'back', bound: 'none',
  });
  const tSale = evs[0]!.csv.ts;
  const sum = (f: (e: E1MorphoEvent) => number): number => evs.reduce((a, e) => a + f(e), 0);
  return {
    replay_id: replayId(cell, pos.position_key, null, null), cell_key: cell, mechanism: 'spec', return_leg: 'n/a', event_id: E1M_EVENT,
    cluster_id: pos.cluster_id, protocol: 'morpho', collateral: pos.collateral, venue_id: pos.venue_id, curator_vault_id: null,
    ltv: pos.ltv, ltv_map: 'same_ltv', infeasible: false, venue_proxy: false, size_line: '1x', serve_rank: 'only', size_usd: pos.size_usd,
    p_over_d: null, window_class: 'n/a', m_used: 'n/a', m_value: null, oracle_id: 'incumbent', rate_scenario: 'n/a',
    stress_scenario: 'n/a', bond_scenario: 'n/a', ov_scenario: 'n/a', tm_scenario: 'n/a', policy_scenario: 'baseline',
    borrower_policy: 'none', fill_rule: 'back', k_first_s: null, k_exp_s: null,
    ...noCallOutcome(),
    t_breach_ts: breach ? breach.ts : null, t_sale_ts: tSale, breach_to_sale_s: breach ? tSale - breach.ts : null, n_calls: evs.length,
    cured: false, exposed_usd: sum((e) => e.repaidUsd), rc: 0, protocol_fee_usd: 0, liq_discount_usd: sum((e) => e.lifCostUsd),
    bad_debt_usd: sum((e) => e.badDebtUsd), bond_required_usd: null, bridge_required_usd: null, salr_bps: null, calm_gap_bps_yr: null,
    holding_days_median: null, proxy: 'none', proxy_err_usd: null, bound: 'none',
  };
}

function membraneRun(pos: PositionRow, start: E1MorphoStart, path: E1MorphoPath, point: E1MorphoClassPoint,
  ltvMap: 'same_ltv' | 'same_buffer', labels: Record<string, number>): E1MorphoMembraneRun {
  const cp = membraneCounterpart(pos.lltv_or_lt, start.ltv, start.equityUsd, ltvMap, point.M);
  const cell = cellKeyHash({
    mechanism: 'spec', return_leg: 'master', stress_scenario: 'n/a', bond_scenario: 'none', event_id: E1M_EVENT, cluster_id: pos.cluster_id,
    protocol: 'membrane', collateral: pos.collateral, venue_id: E1_NO_VENUE, curator_vault_id: null, ltv_band: ltvBand(point.M, cp.L),
    ltv_map: ltvMap, size_line: '1x', serve_rank: 'only', window_class: point.windowClass, m_used: point.mUsed, oracle_id: 'incumbent',
    rate_scenario: 'MR-CODE', ov_scenario: 'n/a', tm_scenario: E1_TM, policy_scenario: 'baseline', borrower_policy: 'none',
    fill_rule: 'back', bound: 'none',
  });
  let result: EpisodeResult | null = null;
  let outcome = noCallOutcome();
  let proxy: Proxy = 'none';
  let afterPull: E1MorphoAfterPull | null = null;
  if (cp.feasible) {
    // E = 0 (no deployedTo venue), as on every E1 spec row: deployedUsd 0, p_over_d 0.
    const init = { owner: pos.position_key, collateralUnits: cp.C / path.startPx, debtUsd: cp.D, deployedUsd: 0 };
    const cfg = e1SpecConfig(point.windowClass, point.M);
    result = runE1SpecEngine(init, path.path, cfg);
    outcome = pickOutcome(result);
    const sold = outcome.t_sale_ts !== null || outcome.exposed_usd > 0;
    proxy = maxProxy(path.path.proxy, sold ? E1_SALE_PROXY : 'none');
    for (const l of result.labels) bump(labels, l);
    if (cp.aboveB) bump(labels, 'l0_above_B');
    bump(labels, `e1m_oracle_path:${E1M_PATH_RESOLUTION}`);
    const timer = result.finalState.timerStartTs;
    if (timer !== null && !result.finalState.closed) {
      bump(labels, 'e1m_timer_armed_at_path_end');
      afterPull = afterPullRun(init, path, cfg, timer, pos.collateral);
    }
  } else {
    bump(labels, `infeasible:${cp.reason}`);
  }
  const row: ReplayRow = {
    replay_id: replayId(cell, pos.position_key, cp.feasible ? E1_K_FIRST_S : null, cp.feasible ? E1_K_EXP_S : null), cell_key: cell,
    mechanism: 'spec', return_leg: 'master', event_id: E1M_EVENT, cluster_id: pos.cluster_id, protocol: 'membrane',
    collateral: pos.collateral, venue_id: E1_NO_VENUE, curator_vault_id: null, ltv: cp.L, ltv_map: ltvMap, infeasible: !cp.feasible,
    venue_proxy: false, size_line: '1x', serve_rank: 'only', size_usd: Math.max(0, cp.D), p_over_d: 0, window_class: point.windowClass,
    m_used: point.mUsed, m_value: point.M, oracle_id: 'incumbent', rate_scenario: 'MR-CODE', stress_scenario: 'n/a', bond_scenario: 'none',
    ov_scenario: 'n/a', tm_scenario: E1_TM, policy_scenario: 'baseline', borrower_policy: 'none', fill_rule: 'back',
    k_first_s: cp.feasible ? E1_K_FIRST_S : null, k_exp_s: cp.feasible ? E1_K_EXP_S : null, ...outcome,
    bond_required_usd: null, bridge_required_usd: null, salr_bps: null, calm_gap_bps_yr: null, holding_days_median: null, proxy,
    proxy_err_usd: null, bound: 'none',
  };
  return { point, ltvMap, cp, result, row, afterPull };
}

/** The after-pull diagnostic for one run (see E1MorphoAfterPull). */
function afterPullRun(init: MembranePositionInit, path: E1MorphoPath, cfg: MembraneConfig, timer: number, collateral: string): E1MorphoAfterPull {
  const expiryCallTs = timer + cfg.delayS + cfg.kExpS;
  const last = path.path.ticks[path.path.ticks.length - 1]!;
  const base = { timerStartTs: timer, expiryCallTs };
  const ltvAt = (px: number): number => init.debtUsd / (init.collateralUnits * px);
  // Every block past the pull (E1M_BLOCK_READS), so the expiry call lands on its own block.
  const extra = path.afterPull;
  if (extra.length === 0) return { ...base, ltvAtLastRead: ltvAt(last.collateralPx), t_sale_ts: null, exposed_usd: 0, fees_usd: 0, landing_ltv: null, unresolved: `no after-pull reads for oracle ${path.oracle} (${collateral})` };
  const lastRead = extra[extra.length - 1]!;
  if (lastRead.ts < expiryCallTs) {
    return { ...base, ltvAtLastRead: ltvAt(lastRead.collateralPx), t_sale_ts: null, exposed_usd: 0, fees_usd: 0, landing_ltv: null, unresolved: `after-pull reads end at ${lastRead.ts}, before the expiry call ${expiryCallTs}` };
  }
  // The debt is held flat, so D/C at a tick = init.debtUsd / (units after any earlier change × px); the engine run is exact.
  const r = runE1SpecEngine(init, { ...path.path, id: `${path.path.id}+after_pull`, ticks: [...path.path.ticks, ...extra] }, cfg);
  const sale = r.calls.find((c) => !c.outcome.reverted && (c.outcome.kind === 'sell' || c.outcome.kind === 'full_close') && c.outcome.ts >= expiryCallTs - cfg.kExpS);
  return {
    ...base, ltvAtLastRead: r.finalState.collateralUnits > 0 ? r.finalState.debtUsd / (r.finalState.collateralUnits * lastRead.collateralPx) : 0,
    t_sale_ts: sale ? sale.outcome.ts : null, exposed_usd: r.exposed_usd, fees_usd: r.keeper_fee_usd + r.stipend_usd + r.protocol_fee_usd,
    landing_ltv: r.landing_ltv, unresolved: null,
  };
}

/** Every mainnet CSV row in the window against the chain's Liquidate logs, by tx_hash:log_index. */
function crossCheck(rows: readonly Oct10MorphoRow[], chainLiqs: readonly E1Liq[]): E1MorphoCrossCheck {
  const csv = rows.filter((r) => r.chain === 'mainnet' && inEv1Window(r));
  const chainBy = new Map(chainLiqs.map((l) => [`${l.tx_hash}:${l.log_index}`, l]));
  // Borrower hashes compare only when the chain table used the dev salt (the CSV is hashed here with the same salt).
  const borrowerHashChecked = chainSaltSource('e1') === 'dev';
  const mismatches: E1MorphoCrossCheck['mismatches'] = [];
  let matched = 0;
  const seen = new Set<string>();
  for (const r of csv) {
    const k = `${r.tx_hash}:${r.log_index}`;
    const l = chainBy.get(k);
    if (!l) continue;
    seen.add(k);
    const pairs: [string, string, string][] = [
      ['block', String(r.block_number), String(l.block)], ['ts', String(r.ts), String(l.ts)], ['market_id', r.market_id, l.market_id],
      ['repaid_assets', r.repaid_assets, l.repaid_assets_raw], ['repaid_shares', r.repaid_shares, l.repaid_shares_raw],
      ['seized_assets', r.seized_assets, l.seized_assets_raw], ['bad_debt_assets', r.bad_debt_assets, l.bad_debt_assets_raw],
      ['bad_debt_shares', r.bad_debt_shares, l.bad_debt_shares_raw], ['lltv', String(r.lltv), String(l.lltv)],
    ];
    if (borrowerHashChecked) pairs.push(['borrower_hash', walletHash(r.borrower, DEV_SALT), l.borrower_hash]);
    let ok = true;
    for (const [field, a, b] of pairs) if (a !== b) { ok = false; mismatches.push({ key: k, field, csv: a, chain: b }); }
    if (ok) matched++;
  }
  return {
    chainRows: chainLiqs.length, csvMainnetInWindow: csv.length, matched, csvOnly: csv.length - seen.size,
    chainOnly: chainLiqs.filter((l) => !seen.has(`${l.tx_hash}:${l.log_index}`)).length, mismatches, borrowerHashChecked,
  };
}

/** MQ-7 "E1 USD-loop exposure": the USDe-family markets, their oracle class, and the liquidations in them. */
function mq7(markets: readonly E1Market[], liqs: readonly E1Liq[], csvRows: readonly Oct10MorphoRow[]): E1MorphoMq7 {
  const fam = markets.filter((m) => m.usde_family);
  // seized × the oracle price the liquidation used − repaid, in loan units (liquidationPrice: post, else pre, else implied).
  const lifCost = (mid: string): number => {
    const d = marketDec(markets, mid);
    const scale = oracleScaleDecimals(d.loan, d.coll);
    return liqs.filter((l) => l.market_id === mid).reduce((a, l) => {
      const lp = liquidationPrice({ repaidUnits: l.repaid_units, seizedUnits: l.seized_units, lif: liquidationIncentiveFactor(l.lltv),
        postPx: toUnits(l.oracle_price_post_raw, scale), prePx: toUnits(l.oracle_price_pre_raw, scale) });
      return a + l.seized_units * lp.px - l.repaid_units;
    }, 0);
  };
  const priced = fam.filter((m) => m.oracle_class === 'market_price').sort((a, b) => b.borrow_start_units - a.borrow_start_units);
  const fixed = fam.filter((m) => m.oracle_class !== 'market_price');
  const rows = priced.map((m): E1MorphoMq7Market => ({
    market_id: m.id, venue_id: morphoVenueId(1, m.id), collateral: m.collateral_symbol, loan: m.loan_symbol, lltv: m.lltv, oracle: m.oracle,
    oracle_type: m.oracle_type, oracle_class: m.oracle_class, borrow_start_units: m.borrow_start_units, oracle_min_vs_start: m.oracle_min_vs_start,
    oracle_min_block: m.oracle_price_min_block, liquidations: m.liquidations, repaid_units: m.repaid_units, seized_units: m.seized_units,
    bad_debt_units: m.bad_debt_units, lif_cost_units: m.liquidations > 0 ? lifCost(m.id) : 0,
  }));
  const hit = rows.filter((m) => m.liquidations > 0);
  const famIds = new Set(fam.map((m) => m.id));
  const csvFam = csvRows.filter((r) => r.chain === 'mainnet' && inEv1Window(r) && famIds.has(r.market_id));
  const chainFam = liqs.filter((l) => famIds.has(l.market_id));
  const csvKeys = new Set(csvFam.map((r) => `${r.tx_hash}:${r.log_index}`));
  const agrees = csvFam.length === chainFam.length && chainFam.every((l) => csvKeys.has(`${l.tx_hash}:${l.log_index}`));
  const repaid = hit.reduce((a, m) => a + m.repaid_units, 0);
  const usd = (x: number): string => `$${x.toLocaleString('en-US', { maximumFractionDigits: 2, minimumFractionDigits: 2 })}`;
  const answer = `${rows.length} of the ${fam.length} USDe-family Morpho markets on mainnet priced their collateral with a market-price oracle on ` +
    `Oct 10 2025 (${rows.map((m) => `${m.collateral}/${m.loan} ${m.lltv}`).join(', ')}); only ${hit.map((m) => `${m.collateral}/${m.loan} ${m.lltv}`).join(', ') || 'none'} ` +
    `had liquidations in EV-1: ${hit.reduce((a, m) => a + m.liquidations, 0)} Liquidate logs, ${usd(repaid)} repaid, ` +
    `${hit.reduce((a, m) => a + m.seized_units, 0).toFixed(2)} collateral units seized, ${usd(hit.reduce((a, m) => a + m.bad_debt_units, 0))} bad debt, ` +
    `${usd(hit.reduce((a, m) => a + m.lif_cost_units, 0))} liquidation-incentive cost at the oracle (loan units at $1). ` +
    `The ${fixed.length} fixed-or-fundamental-priced markets had ${fixed.reduce((a, m) => a + m.liquidations, 0)}.`;
  return {
    usdeFamilyMarkets: fam.length, marketPriced: rows,
    fixedOrFundamental: { markets: fixed.length, liquidations: fixed.reduce((a, m) => a + m.liquidations, 0),
      largestOracleMoveVsStart: fixed.reduce((a, m) => Math.min(a, m.oracle_min_vs_start), 0) },
    liquidatedMarketPriced: {
      markets: hit.length, logs: hit.reduce((a, m) => a + m.liquidations, 0), repaidUsd: repaid * E1M_LOAN_ASSET_USD,
      seizedUnits: hit.reduce((a, m) => a + m.seized_units, 0), badDebtUsd: hit.reduce((a, m) => a + m.bad_debt_units, 0) * E1M_LOAN_ASSET_USD,
      lifCostUsd: hit.reduce((a, m) => a + m.lif_cost_units, 0) * E1M_LOAN_ASSET_USD,
    },
    csvRowsInUsdeFamily: csvFam.length, csvAgreesWithChain: agrees, answer,
  };
}

function marketDec(markets: readonly E1Market[], id: string): { loan: number; coll: number } {
  const m = markets.find((x) => x.id === id);
  if (!m) throw new Error(`e1morpho: market ${id} not in morpho_markets`);
  return { loan: m.loan_decimals, coll: m.collateral_decimals };
}

// ---------------------------------------------------------------------------------------------------------------
// Table helpers for the build
// ---------------------------------------------------------------------------------------------------------------

/** `venues` rows for the selected Morpho markets (external, raw market: not Membrane-reachable). */
export function e1MorphoVenueRows(out: E1MorphoOutput): VenueRow[] {
  const seen = new Set<string>();
  const rows: VenueRow[] = [];
  for (const p of out.positions) {
    if (seen.has(p.row.venue_id)) continue;
    seen.add(p.row.venue_id);
    rows.push({
      venue_id: p.row.venue_id, chain_id: p.row.chain_id, layer: 'external', protocol: 'morpho-blue', dv_variant: null, parent_venue_id: null,
      queue_index: null, adapter_type: 'morpho_blue_market', asset: p.loanSymbol, exit_asset: p.loanSymbol, exit_chain: [],
      exit_path: 'Morpho.withdraw', maturity_ts: null, underlying: p.loanSymbol, band: 'instant',
      // A raw Morpho Blue market is not an ERC-4626 vault; a DV reaches it only through a MetaMorpho vault (spec §11 step 3).
      membrane_reachable: false, fill_rule_contractual: 'none', venue_cap_usd: null, aum_cap_usd: null, dv_buffer_bps: null,
    });
  }
  return rows;
}

/** `oracle_paths` rows: the EV-1 incumbent oracle of each selected mainnet market, one row per path tick. */
export function e1MorphoOraclePathRows(out: E1MorphoOutput): OraclePathRow[] {
  if (out.paths.length > 1) throw new Error('e1morpho: oracle_paths has no oracle-address key; more than one EV-1 incumbent oracle would collide (PK event_id, oracle_id, block)');
  return out.paths.flatMap((p) => p.path.ticks.map((t): OraclePathRow => ({
    event_id: E1M_EVENT, oracle_id: 'incumbent', block: t.block, ts: t.ts, price_usd: t.collateralPx, market_px_usd: null,
    unpriceable: t.unpriceable === true, proxy: p.path.proxy,
  })));
}

/** Proxy register entries (MANIFEST.json `proxies`) these rows add. The EV-1 Morpho Membrane rows also rest on e1.ts's
 *  e1_keeper_latency, e1_sale_discount (bound_best) and e1_recall (E = 0). */
export function e1MorphoProxyEntries(out: E1MorphoOutput): ProxyEntry[] {
  const p = out.paths[0];
  return [
    { id: 'e1m_source', side: 'label', value: `inputs/oct10/morpho_liquidations.csv sha256 ${OCT10_MORPHO_SHA256.slice(0, 12)}… (owner delivery 2026-10-04; ${out.csvVsChain.matched}/${out.csvVsChain.csvMainnetInWindow} mainnet EV-1 rows equal the chain's Liquidate logs) + data/chain/e1 morpho tables`, appliesTo: 'every EV-1 Morpho row', source: 'sources/oct10Morpho.ts; inputs/oct10/PROVENANCE.md' },
    { id: 'e1m_usd_loop_screen', side: 'label', value: `USD-yielding collateral (spec §11 step 3 list, clusters.ts, PT-*) against USD debt; beyond the lists: ${Object.keys(E1M_USD_YIELDING_BEYOND_LISTS).join(', ')} (collateral), ${Object.keys(E1M_USD_DEBT_BEYOND_LIST).join(', ')} (debt)`, appliesTo: 'EV-1 Morpho row selection (label e1m_usd_yielding_beyond_lists on rows beyond the lists)', source: 'e1morpho.ts' },
    { id: 'e1m_start_position', side: 'label', value: `Morpho position() at block ${E1M_START_READS.block} equals the CSV pre-liquidation read for every selected mainnet borrower (read ${E1M_START_READS.readOn}, ${E1M_START_READS.host}): the position is held unchanged from the EV-1 start to its liquidation`, appliesTo: 'EV-1 Morpho mainnet positions and counterparts', source: 'e1morpho.ts E1M_START_READS' },
    { id: 'e1m_debt_basis', side: 'label', value: `${E1M_DEBT_BASIS}: debt = toAssetsUp(borrowShares) at the stored totals (not accrued to the block); the engine holds debt flat`, appliesTo: 'EV-1 Morpho positions.ltv / size_usd and counterparts', source: 'e1morpho.ts' },
    { id: 'e1m_oracle_path', side: 'label', value: p ? `market oracle price() at every block of EV-1 (${p.path.ticks.length.toLocaleString('en-US')} blocks, ${p.runsInWindow} price runs; E1M_BLOCK_READS, read ${E1M_BLOCK_READS[p.oracle]!.readOn}, ${E1M_BLOCK_READS[p.oracle]!.client}), equal to the E1 pull grid at its ${p.gridChecked} samples and to the ${p.liquidationPricesChecked} liquidation pre/post prices; t_breach is the first block with L > M and the call the first block ≥ t_breach + k_first (spec §4.1)` : 'no oracle path', appliesTo: 'EV-1 Morpho replays (incumbent t_breach_ts, Membrane runs); the after-pull diagnostic on the same reads past the pull', source: 'e1morpho.ts E1M_BLOCK_READS (src/sources/pull/e1/morphoBlockPrices.ts); data/chain/e1 blocks, morpho_oracle_paths, morpho_liquidations' },
    { id: 'e1m_loan_usd', side: 'label', value: `LOAN_ASSET_USD = ${E1M_LOAN_ASSET_USD} for ${E1M_USD_LOAN_SYMBOLS.join(', ')} (the oracle quotes collateral in loan units)`, appliesTo: 'every EV-1 Morpho USD value', source: 'e1morpho.ts; pull/e1/config.ts USD_STABLE_USD' },
    { id: 'e1m_class_points', side: 'label', value: 'MQ-5 points (no_delay 0.88 / 0.96, delayed_w04 0.86 / 0.90, delayed_w95 0.40) × {same_ltv, same_buffer}, and the E1 line point (M = LLTV, class by e1WindowClass, same_ltv only)', appliesTo: 'EV-1 Morpho Membrane replays', source: 'e1morpho.ts e1MorphoClassPoints; grid.ts CLASS_POINTS' },
    { id: 'e1m_base_rows', side: 'label', value: `${E1M_BASE_WINDOW_BY_TS}; Base is not in the E1 chain pull: positions and the observed incumbent row only, LTV at the liquidation at the price Morpho's LIF implies (repaid·LIF/seized) with the debt the liquidation saw (${E1M_DEBT_BASIS_AT_LIQUIDATION}: ceil(repaid_assets · pre_borrow_shares / repaid_shares), not the CSV's pre-accrual stored debt), no Membrane counterpart`, appliesTo: 'EV-1 Morpho Base rows (positions.ltv / size_usd, the incumbent row)', source: 'e1morpho.ts debtAtLiquidationRaw' },
  ];
}
