// Loaders for the Wamia E4 chain reads (HediKharouf0/Wamia @ f54a161, ISC), pinned in .cache/wamia.
// Spec §5 (E4 row :597, kit :621), §8.1 (b) (positions at block 25,829,822 for both market ids), MQ-7 (:1287).
//
// What each file is (read from Wamia's own code; W = wamia@f54a161):
//  - fixtures/positions-<m>-forkblock.json: Morpho `position(id, user)` read at block 25,829,822 for every address
//    the Morpho API listed for either market (W:src/discovery/verifyPositions.ts:14-58; user universe from
//    W:src/discovery/positions.ts:10-63, API state at query time). Raw integers: collateral in PT units (6 dp),
//    borrowShares in Morpho shares, supplyShares.
//  - fixtures/health-<m>-forkblock.json: the same users with borrowAssets = toAssetsUp(borrowShares, market totals)
//    and maxBorrow = collateral·price/1e36·lltv/1e18 at the fork block (W:src/health/morphoHealth.ts:10-48,
//    W:src/discovery/computeHealth.ts:20-56). borrowAssets is in loan-token units (USDC/USDT, 6 dp).
//  - results/baseline-historical/timeseries.json: anvil fork replay of fixtures/replay-plan.json (every mainnet tx
//    that touched the Pendle market or the two Morpho markets in the window and succeeded on mainnet,
//    W:src/discovery/buildReplayPlan.ts:31-53), one point per replayed tx plus 60 s idle ticks and 30 post ticks
//    (W:src/replay/baseline.ts:6-77). `block` is the FORK block (one tx per mined block), not the mainnet block;
//    `timestamp` is the mainnet timestamp. ptSpotPrice = 1/(1+y)^τ in asset per PT and impliedYield =
//    e^{lastLnImpliedRate} − 1 (W:src/snapshot/pendle.ts:72-86); oraclePrice = IOracle.price()/1e36
//    (W:src/snapshot/morpho.ts:43-53); markets.<m> = liquidatable count/debt over the KNOWN users only
//    (W:src/measure/measure.ts:29-57).
//  - results/baseline-historical/liquidation-reconciliation.json: Σ repaidAssets of mainnet Morpho `Liquidate`
//    events in blocks 25,829,821–25,829,929 (W:results/baseline-historical/README.md:35-37), raw loan units.
//  - fixtures/attack-transactions.json / attack-receipts.json: the manipulator's and the main liquidator's mainnet
//    txs (raw calldata, no decoded logs).
//
// Price semantics (determined from Wamia's code, not assumed):
//  - Morpho's oracle price is "the price of 10**(collateral decimals) of collateral quoted in 10**(loan decimals) of
//    loan token, scaled 1e36" (morpho-blue@8e26ca6a8d:src/interfaces/IOracle.sol:11-14). PT and USDC/USDT both have
//    6 decimals (W:src/pricing/units.ts:4-7 "PT has the asset's decimals"; consistency checked in the tests), so
//    oraclePrice = loan tokens per PT.
//  - Wamia prices PT "in asset terms (USD per PT)" (W:contracts/src/WamiaQuoter.sol:113) and at t0 oraclePrice equals
//    ptSpotPrice to 1e-15: the market-creator oracle returns PT→asset and the market reads it as PT→loan token.
//    So the oracle is PT→asset, the loan asset is taken at 1 asset unit, and reUSD NAV (SY.exchangeRate ≈ 1.0968,
//    W:config/addresses.json reusdMarketPrice.note) does NOT enter: NAV converts SY/reUSD to asset, not PT to asset.
//  - USD conversion therefore needs two assumptions, both named below: LOAN_ASSET_USD (USDC/USDT = $1) and
//    PT_ASSET_USD (the PT's accounting asset = $1). Every row built on them is labeled.

import type { OraclePathRow, PositionRow, VenueStateRow } from '../schema.ts';
import type { PricePath, Tick } from '../common/contracts.ts';
import { decodeAbi, decodeCall } from './abi.ts';
import { selectorOf } from './keccak.ts';
import { BlockClock, cachePath, readJson, resolveSalt, toUnits, walletHash, type SaltSource } from './util.ts';
import { E4_ADDRESSES, E4_ANCHORS, E4_COLLATERAL, E4_MARKET_PARAMS, CHAIN_ID, morphoVenueId } from './events.ts';
import { UNCLUSTERED } from './clusters.ts';

export const WAMIA_SOURCE = 'HediKharouf0/Wamia@f54a161e674126d72f2f8c7d25e498a8882ce955';
export const WAMIA_TIER = 'V, 3P (Wamia chain reads and anvil fork replay; not re-queried)';

export type WamiaMarket = 'usdc' | 'usdt';
export const WAMIA_MARKET_NAMES: readonly WamiaMarket[] = ['usdc', 'usdt'];

export const WAMIA_MARKETS: Readonly<Record<WamiaMarket, { id: string; loanSymbol: 'USDC' | 'USDT'; venueId: string }>> = {
  usdc: { id: E4_ADDRESSES.marketUsdc, loanSymbol: 'USDC', venueId: morphoVenueId(CHAIN_ID.ethereum, E4_ADDRESSES.marketUsdc) },
  usdt: { id: E4_ADDRESSES.marketUsdt, loanSymbol: 'USDT', venueId: morphoVenueId(CHAIN_ID.ethereum, E4_ADDRESSES.marketUsdt) },
};

/** PT-reUSD decimals = its asset's decimals = 6 (W:src/pricing/units.ts:4-7). */
export const PT_DECIMALS = 6;
/** USDC and USDT decimals (both 6; on-chain token constants). */
export const LOAN_DECIMALS = 6;
/** LLTV 91.5% (W:config/addresses.json morphoMarkets.*.lltv = 915000000000000000). */
export const E4_LLTV = 0.915;

/** ASSUMPTION (not code-backed): USDC and USDT are worth $1 through EV-4. Rows built on it carry WAMIA_LABELS. */
export const LOAN_ASSET_USD = 1;
/** ASSUMPTION (not code-backed): the PT's accounting asset (1 PT → 1 asset at maturity) is worth $1. */
export const PT_ASSET_USD = 1;

export const WAMIA_LABELS: readonly string[] = [
  `source ${WAMIA_SOURCE}`,
  `tier ${WAMIA_TIER}`,
  'assumption LOAN_ASSET_USD=1 (USDC/USDT at $1)',
  'assumption PT_ASSET_USD=1 (PT accounting asset at $1)',
];

const dir = () => cachePath('wamia');

// ---------------------------------------------------------------------------------------------------------------
// (a) positions at the fork block
// ---------------------------------------------------------------------------------------------------------------

interface HealthJson {
  user: string; collateral: string; borrowShares: string; borrowAssets: string; maxBorrow: string;
  liquidatable: boolean; healthFactor: number | null; borderline: boolean;
}
interface PositionJson { user: string; supplyShares: string; borrowShares: string; collateral: string }

export interface WamiaPosition {
  user: string;
  market: WamiaMarket;
  marketId: string;
  loanSymbol: 'USDC' | 'USDT';
  collateralRaw: bigint;
  /** PT units. */
  collateralPt: number;
  borrowShares: bigint;
  /** toAssetsUp(borrowShares) at the fork block, loan-token raw units. */
  borrowRaw: bigint;
  /** borrowRaw in USD at LOAN_ASSET_USD. */
  borrowUsd: number;
  supplyShares: bigint;
  maxBorrowUsd: number;
  /** maxBorrow / borrowAssets; null when there is no debt. */
  healthFactor: number | null;
  liquidatable: boolean;
  lltv: number;
  /** Oracle price at the fork block, loan tokens per PT. */
  oraclePx: number;
  /** borrow / (collateral · oraclePx); null when collateral is 0. */
  ltv: number | null;
}

export interface WamiaForkPositions {
  block: number;
  ts: number;
  oraclePx: number;
  positions: WamiaPosition[];
  labels: readonly string[];
}

export function loadWamiaForkPositions(): WamiaForkPositions {
  const t0 = loadWamiaTimeseriesRaw()[0]!;
  if (t0.label !== 't0' || Number(t0.block) !== E4_ANCHORS.t0.block) throw new Error('wamia: timeseries does not start at t0');
  const oraclePx = t0.oraclePrice;
  const positions: WamiaPosition[] = [];
  for (const m of WAMIA_MARKET_NAMES) {
    const health = readJson<HealthJson[]>(`${dir()}/fixtures/health-${m}-forkblock.json`);
    const pos = readJson<PositionJson[]>(`${dir()}/fixtures/positions-${m}-forkblock.json`);
    if (health.length !== pos.length) throw new Error(`wamia: ${m} health/positions length mismatch`);
    health.forEach((h, i) => {
      const p = pos[i]!;
      if (p.user !== h.user || p.borrowShares !== h.borrowShares || p.collateral !== h.collateral) {
        throw new Error(`wamia: ${m} row ${i} health/positions disagree`);
      }
      const collateralRaw = BigInt(h.collateral);
      const borrowRaw = BigInt(h.borrowAssets);
      const collateralPt = toUnits(collateralRaw, PT_DECIMALS);
      const borrowUsd = toUnits(borrowRaw, LOAN_DECIMALS) * LOAN_ASSET_USD;
      positions.push({
        user: h.user.toLowerCase(),
        market: m,
        marketId: WAMIA_MARKETS[m].id,
        loanSymbol: WAMIA_MARKETS[m].loanSymbol,
        collateralRaw,
        collateralPt,
        borrowShares: BigInt(h.borrowShares),
        borrowRaw,
        borrowUsd,
        supplyShares: BigInt(p.supplyShares),
        maxBorrowUsd: toUnits(BigInt(h.maxBorrow), LOAN_DECIMALS) * LOAN_ASSET_USD,
        healthFactor: h.healthFactor,
        liquidatable: h.liquidatable,
        lltv: E4_LLTV,
        oraclePx,
        ltv: collateralPt > 0 ? toUnits(borrowRaw, LOAN_DECIMALS) / (collateralPt * oraclePx) : null,
      });
    });
  }
  return { block: E4_ANCHORS.t0.block, ts: E4_ANCHORS.t0.ts, oraclePx, positions, labels: WAMIA_LABELS };
}

export interface WamiaPositionRowsResult {
  /** One PositionRow per borrower with debt; venue_id = the Morpho market it borrows from. */
  rows: PositionRow[];
  hashSalt: SaltSource;
  labels: readonly string[];
}

/** PositionRows (EV-4, Morpho) for every position with debt; cluster_id is UNCLUSTERED until clusters.ts runs. */
export function wamiaPositionRows(fork: WamiaForkPositions = loadWamiaForkPositions(),
  env: Record<string, string | undefined> = process.env): WamiaPositionRowsResult {
  const { salt, source } = resolveSalt(env);
  const rows: PositionRow[] = [];
  for (const p of fork.positions) {
    if (p.borrowShares === 0n || p.ltv === null) continue;
    const wh = walletHash(p.user, salt);
    const venue = WAMIA_MARKETS[p.market].venueId;
    const row: PositionRow = {
      position_key: `EV-4:morpho:${venue}:${wh}`,
      event_id: 'EV-4',
      protocol: 'morpho',
      chain_id: CHAIN_ID.ethereum,
      venue_id: venue,
      wallet_hash: wh,
      collateral: E4_COLLATERAL,
      debt_asset: p.loanSymbol,
      ltv: p.ltv,
      lltv_or_lt: p.lltv,
      size_usd: p.borrowUsd,
      deployed_usd: null,
      cluster_id: UNCLUSTERED,
      open_ts: null,
      close_ts: null,
    };
    rows.push(row);
  }
  return { rows, hashSalt: source, labels: [...WAMIA_LABELS, `wallet hash salt: ${source}`] };
}

export interface WamiaMarketSummary {
  rows: number; borrowers: number; borrowUsd: number; collateralPt: number; borrowersAtLeast1k: number;
  minHealthFactor: number | null;
}

export function summarizeWamiaPositions(fork: WamiaForkPositions = loadWamiaForkPositions()): {
  perMarket: Record<WamiaMarket, WamiaMarketSummary>; totalBorrowUsd: number; totalBorrowers: number;
} {
  const perMarket = {} as Record<WamiaMarket, WamiaMarketSummary>;
  for (const m of WAMIA_MARKET_NAMES) {
    const ps = fork.positions.filter((p) => p.market === m);
    const debt = ps.filter((p) => p.borrowShares > 0n);
    const hfs = debt.map((p) => p.healthFactor).filter((h): h is number => h !== null);
    perMarket[m] = {
      rows: ps.length,
      borrowers: debt.length,
      borrowUsd: debt.reduce((a, p) => a + p.borrowUsd, 0),
      collateralPt: ps.reduce((a, p) => a + p.collateralPt, 0),
      borrowersAtLeast1k: debt.filter((p) => p.borrowUsd >= 1000).length,
      minHealthFactor: hfs.length ? Math.min(...hfs) : null,
    };
  }
  return {
    perMarket,
    totalBorrowUsd: perMarket.usdc.borrowUsd + perMarket.usdt.borrowUsd,
    totalBorrowers: perMarket.usdc.borrowers + perMarket.usdt.borrowers,
  };
}

/**
 * MQ-7 (spec :597, :1287): $52.2M reported vs ~$76.8M summed. Σ per-user borrowAssets at block 25,829,822 is a LOWER
 * BOUND on Σ market(id).totalBorrowAssets (Morpho keeps totalBorrowShares = Σ users' borrowShares, and each user
 * term is toAssetsUp, so the sum exceeds the total by at most one unit per user).
 */
export function mq7BorrowAnswer(fork: WamiaForkPositions = loadWamiaForkPositions()) {
  const s = summarizeWamiaPositions(fork);
  const users = s.totalBorrowers;
  return {
    block: fork.block,
    usdcBorrowUsd: s.perMarket.usdc.borrowUsd,
    usdtBorrowUsd: s.perMarket.usdt.borrowUsd,
    totalBorrowUsd: s.totalBorrowUsd,
    /** toAssetsUp rounding: at most 1 raw unit per borrower above the market total. */
    roundingSlackUsd: (users * LOAN_ASSET_USD) / 10 ** LOAN_DECIMALS,
    basis: 'Σ per-user Morpho position(id,user) at block 25,829,822 (Wamia, users from the Morpho API); a lower bound on totalBorrowAssets if the reads are faithful',
    reported52_2mConsistent: s.totalBorrowUsd - (users * LOAN_ASSET_USD) / 10 ** LOAN_DECIMALS <= 52.2e6,
    settleWith: 'market(id).totalBorrowAssets for both ids at block 25,829,822 (pull/morpho.ts pullMorphoMarket)',
  };
}

// ---------------------------------------------------------------------------------------------------------------
// (b) the baseline path
// ---------------------------------------------------------------------------------------------------------------

interface MarketPointJson {
  liquidatableCount: number; liquidatableDebt: string; liquidatableCollateral: string; liquidatableUsers: string[];
  minHealthFactor: number | null;
}
export interface WamiaTimeseriesJson {
  label: string; block: string; timestamp: number; ptSpotPrice: number; impliedYield: number; oraclePrice: number;
  markets: Record<WamiaMarket, MarketPointJson>;
  txHash?: string; txRole?: string; txKind?: string; txStatus?: string;
}

export function loadWamiaTimeseriesRaw(): WamiaTimeseriesJson[] {
  return readJson<WamiaTimeseriesJson[]>(`${dir()}/results/baseline-historical/timeseries.json`);
}

interface PlanTx {
  role: string; kind: string; hash: string; from: string; to: string; input: string;
  blockNumber: string; transactionIndex: number; timeStamp: string; gasUsed: string;
}

export function loadWamiaReplayPlan(): PlanTx[] {
  return readJson<PlanTx[]>(`${dir()}/fixtures/replay-plan.json`);
}

export interface WamiaPathPoint {
  label: string;
  forkBlock: number;
  /** Mainnet block: from the replay plan for tx points, t0 itself, or a slot-time estimate for idle ticks. */
  block: number;
  blockSource: 'fork_block' | 'replay_plan' | 'estimated';
  ts: number;
  ptSpotPrice: number;
  impliedYield: number;
  /** ln(1 + impliedYield) = lastLnImpliedRate / 1e18 (W:src/snapshot/pendle.ts:75). */
  lnImpliedRate: number;
  oraclePrice: number;
  txHash: string | null;
  txRole: string | null;
  txKind: string | null;
  /** Status on the anvil fork (not mainnet; every plan tx succeeded on mainnet). */
  forkTxStatus: 'success' | 'reverted' | null;
  markets: Record<WamiaMarket, {
    liquidatableCount: number; liquidatableDebtUsd: number; liquidatableCollateralPt: number;
    liquidatableUsers: string[]; minHealthFactor: number | null;
  }>;
}

export interface WamiaPathCoverage {
  points: number;
  uniqueBlocks: number;
  estimatedBlocks: number;
  firstBlock: number; lastBlock: number;
  firstTs: number; lastTs: number;
  durationS: number;
  /** Share of the EV-4 window (t0 → t0 + 24 h) the path covers. */
  ev4WindowShare: number;
  oracleMin: { px: number; block: number; ts: number };
  spotMin: { px: number; block: number; ts: number };
}

export function loadWamiaBaselinePath(): { points: WamiaPathPoint[]; coverage: WamiaPathCoverage; labels: readonly string[] } {
  const raw = loadWamiaTimeseriesRaw();
  const plan = loadWamiaReplayPlan();
  const byHash = new Map(plan.map((t) => [t.hash.toLowerCase(), t]));
  const clock = new BlockClock([
    { block: E4_ANCHORS.t0.block, ts: E4_ANCHORS.t0.ts, source: 'wamia t0' },
    ...plan.map((t) => ({ block: Number(t.blockNumber), ts: Number(t.timeStamp), source: 'wamia replay-plan' })),
  ]);
  const points: WamiaPathPoint[] = raw.map((p, i) => {
    let block: number;
    let blockSource: WamiaPathPoint['blockSource'];
    if (i === 0) {
      block = Number(p.block); blockSource = 'fork_block';
    } else if (p.txHash) {
      const tx = byHash.get(p.txHash.toLowerCase());
      if (!tx) throw new Error(`wamia: tx ${p.txHash} not in replay plan`);
      if (Number(tx.timeStamp) !== p.timestamp) throw new Error(`wamia: tx ${p.txHash} timestamp mismatch`);
      block = Number(tx.blockNumber); blockSource = 'replay_plan';
    } else {
      const est = clock.blockAt(p.timestamp);
      block = est.block; blockSource = est.estimated ? 'estimated' : 'replay_plan';
    }
    const mk = (m: MarketPointJson) => ({
      liquidatableCount: m.liquidatableCount,
      liquidatableDebtUsd: toUnits(m.liquidatableDebt, LOAN_DECIMALS) * LOAN_ASSET_USD,
      liquidatableCollateralPt: toUnits(m.liquidatableCollateral, PT_DECIMALS),
      liquidatableUsers: m.liquidatableUsers.map((u) => u.toLowerCase()),
      minHealthFactor: m.minHealthFactor,
    });
    return {
      label: p.label,
      forkBlock: Number(p.block),
      block,
      blockSource,
      ts: p.timestamp,
      ptSpotPrice: p.ptSpotPrice,
      impliedYield: p.impliedYield,
      lnImpliedRate: Math.log1p(p.impliedYield),
      oraclePrice: p.oraclePrice,
      txHash: p.txHash ?? null,
      txRole: p.txRole ?? null,
      txKind: p.txKind ?? null,
      forkTxStatus: p.txStatus === undefined ? null : p.txStatus === 'success' ? 'success' : 'reverted',
      markets: { usdc: mk(p.markets.usdc), usdt: mk(p.markets.usdt) },
    };
  });
  for (let i = 1; i < points.length; i++) {
    if (points[i]!.block < points[i - 1]!.block || points[i]!.ts < points[i - 1]!.ts) {
      throw new Error(`wamia: path not monotone at point ${i} (${points[i]!.label})`);
    }
  }
  const first = points[0]!;
  const last = points[points.length - 1]!;
  const minBy = (f: (p: WamiaPathPoint) => number) => points.reduce((m, p) => (f(p) < f(m) ? p : m), first);
  const oMin = minBy((p) => p.oraclePrice);
  const sMin = minBy((p) => p.ptSpotPrice);
  const coverage: WamiaPathCoverage = {
    points: points.length,
    uniqueBlocks: new Set(points.map((p) => p.block)).size,
    estimatedBlocks: points.filter((p) => p.blockSource === 'estimated').length,
    firstBlock: first.block, lastBlock: last.block,
    firstTs: first.ts, lastTs: last.ts,
    durationS: last.ts - first.ts,
    ev4WindowShare: (last.ts - E4_ANCHORS.t0.ts) / 86_400,
    oracleMin: { px: oMin.oraclePrice, block: oMin.block, ts: oMin.ts },
    spotMin: { px: sMin.ptSpotPrice, block: sMin.block, ts: sMin.ts },
  };
  return { points, coverage, labels: WAMIA_LABELS };
}

/** End-of-block points: the last point inside each mainnet block (several plan txs can share one block). */
export function endOfBlockPoints(points: readonly WamiaPathPoint[]): WamiaPathPoint[] {
  const out: WamiaPathPoint[] = [];
  for (const p of points) {
    if (out.length > 0 && out[out.length - 1]!.block === p.block) out[out.length - 1] = p;
    else out.push(p);
  }
  return out;
}

/**
 * One PricePath per market (both markets share oracle 0x217d…51f0, so the ticks are equal). collateralPx = the
 * incumbent oracle × LOAN_ASSET_USD; marketPx = Pendle spot × PT_ASSET_USD. Ticks are end-of-block states.
 * Coverage: t0 to the last post-tick (~40 min); the rest of the EV-4 window has no offline data.
 */
export function wamiaPricePath(market: WamiaMarket, path = loadWamiaBaselinePath()): { path: PricePath; labels: readonly string[]; estimatedBlocks: number[] } {
  const pts = endOfBlockPoints(path.points);
  const ticks: Tick[] = pts.map((p) => ({
    block: p.block,
    ts: p.ts,
    collateralPx: p.oraclePrice * LOAN_ASSET_USD,
    marketPx: p.ptSpotPrice * PT_ASSET_USD,
    unpriceable: false,
  }));
  return {
    path: { id: `EV-4:morpho:${market}:incumbent-oracle:wamia-baseline`, ticks, proxy: 'none', proxyErrUsd: null },
    labels: [...WAMIA_LABELS, 'ticks = end-of-block fork state', 'idle-tick blocks are slot estimates (see estimatedBlocks)'],
    estimatedBlocks: pts.filter((p) => p.blockSource === 'estimated').map((p) => p.block),
  };
}

/** oracle_paths rows for oracle_id 'incumbent' on EV-4 (PK event_id, oracle_id, block: one row per mainnet block). */
export function wamiaOraclePathRows(path = loadWamiaBaselinePath()): OraclePathRow[] {
  return endOfBlockPoints(path.points).map((p) => ({
    event_id: 'EV-4',
    oracle_id: 'incumbent',
    block: p.block,
    ts: p.ts,
    price_usd: p.oraclePrice * LOAN_ASSET_USD,
    market_px_usd: p.ptSpotPrice * PT_ASSET_USD,
    unpriceable: false,
    proxy: 'none',
  }));
}

export interface ImpliedYieldPoint { block: number; ts: number; impliedYield: number; lnImpliedRate: number; blockEstimated: boolean }

/** Pendle implied-yield series (end-of-block). */
export function wamiaImpliedYieldSeries(path = loadWamiaBaselinePath()): ImpliedYieldPoint[] {
  return endOfBlockPoints(path.points).map((p) => ({
    block: p.block, ts: p.ts, impliedYield: p.impliedYield, lnImpliedRate: p.lnImpliedRate,
    blockEstimated: p.blockSource === 'estimated',
  }));
}

// ---------------------------------------------------------------------------------------------------------------
// (c) observed liquidations
// ---------------------------------------------------------------------------------------------------------------

/** Morpho Blue liquidate (morpho-blue@8e26ca6a8d:src/Morpho.sol:347-353). */
export const MORPHO_LIQUIDATE_SIG = 'liquidate((address,address,address,address,uint256),address,uint256,uint256,bytes)';

export interface WamiaLiquidation {
  txHash: string;
  block: number;
  ts: number;
  txIndex: number;
  market: WamiaMarket;
  role: 'liquidator' | 'background';
  to: string;
  selector: string;
  borrower: string | null;
  /** abi = MarketParams then borrower at the head of the calldata; scan = the only known user found in calldata. */
  borrowerFrom: 'morpho_liquidate_abi' | 'marketparams_prefix_abi' | 'calldata_scan' | null;
  debtAtT0Usd: number | null;
  collateralAtT0Pt: number | null;
  /** Per-tx amounts are not in the committed fixtures (no decoded logs): null until pull/morpho.ts fills them. */
  repaidUsd: number | null;
  seizedPt: number | null;
  badDebtUsd: number | null;
  /** Only for direct Morpho.liquidate calls: the requested arguments (exactly one is non-zero). */
  requested: { seizedAssets: bigint; repaidShares: bigint } | null;
  forkReplayStatus: 'success' | 'reverted' | null;
}

export interface WamiaReconciliation {
  fromBlock: number; toBlock: number;
  totalRepaidUsd: number;
  perMarketRepaidUsd: Record<WamiaMarket, number>;
}

export function loadWamiaReconciliation(): WamiaReconciliation {
  const r = readJson<{ totalRepaidAllMarkets: string; totalRepaidOurMarkets: string; perMarket: Record<string, string> }>(
    `${dir()}/results/baseline-historical/liquidation-reconciliation.json`);
  const per = (id: string) => toUnits(r.perMarket[id.toLowerCase()] ?? r.perMarket[id] ?? '0', LOAN_DECIMALS) * LOAN_ASSET_USD;
  return {
    // README.md:35-37 ("blocks 25829821-25829929")
    fromBlock: 25_829_821, toBlock: 25_829_929,
    totalRepaidUsd: toUnits(r.totalRepaidOurMarkets, LOAN_DECIMALS) * LOAN_ASSET_USD,
    perMarketRepaidUsd: { usdc: per(WAMIA_MARKETS.usdc.id), usdt: per(WAMIA_MARKETS.usdt.id) },
  };
}

function marketParamsPrefix(input: string, m: WamiaMarket): string | null {
  // Six head words: (loanToken, collateralToken, oracle, irm, lltv, borrower), the layout both the attack
  // liquidator (selector 0x794ccb4c) and Morpho.liquidate use. Accept only when the five params equal the market's.
  if (input.length < 10 + 64 * 6) return null;
  let words: [string, string, string, string, bigint, string];
  try {
    words = decodeAbi(['address', 'address', 'address', 'address', 'uint256', 'address'],
      '0x' + input.slice(10, 10 + 64 * 6)) as [string, string, string, string, bigint, string];
  } catch {
    return null; // packed (non-ABI) calldata, e.g. selector 0xca8bd1f9 bots
  }
  const [loan, coll, oracle, irm, lltv, borrower] = words;
  const p = E4_MARKET_PARAMS[m];
  const eq = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();
  if (eq(loan, p.loanToken) && eq(coll, p.collateralToken) && eq(oracle, p.oracle) && eq(irm, p.irm) && lltv === p.lltvWad) return borrower;
  return null;
}

export function loadWamiaLiquidations(fork: WamiaForkPositions = loadWamiaForkPositions()): {
  liquidations: WamiaLiquidation[]; reconciliation: WamiaReconciliation; labels: readonly string[];
} {
  const plan = loadWamiaReplayPlan();
  const forkStatus = new Map(loadWamiaTimeseriesRaw().filter((p) => p.txHash).map((p) => [p.txHash!.toLowerCase(), p.txStatus]));
  const usersOf = (m: WamiaMarket) => fork.positions.filter((p) => p.market === m);
  const liqSel = selectorOf(MORPHO_LIQUIDATE_SIG);
  const out: WamiaLiquidation[] = [];
  for (const tx of plan) {
    const km = /^liquidation\(([^)]*)\)$/.exec(tx.kind);
    if (!km) continue;
    // kind lists the markets whose Liquidate events the mainnet receipt held (W:src/discovery/buildReplayPlan.ts:38-44).
    for (const mName of km[1]!.split(',')) {
      if (mName !== 'usdc' && mName !== 'usdt') continue;
      const m = mName as WamiaMarket;
      const input = tx.input.toLowerCase();
      const selector = input.slice(0, 10);
      let borrower: string | null = null;
      let borrowerFrom: WamiaLiquidation['borrowerFrom'] = null;
      let requested: WamiaLiquidation['requested'] = null;
      if (selector === liqSel) {
        const [, b, seized, shares] = decodeCall(MORPHO_LIQUIDATE_SIG, input) as [unknown, string, bigint, bigint];
        borrower = b; borrowerFrom = 'morpho_liquidate_abi';
        requested = { seizedAssets: seized, repaidShares: shares };
      } else {
        const b = marketParamsPrefix(input, m);
        if (b) { borrower = b; borrowerFrom = 'marketparams_prefix_abi'; }
      }
      if (!borrower) {
        const hits = usersOf(m).filter((p) => input.includes(p.user.slice(2)));
        if (hits.length === 1) { borrower = hits[0]!.user; borrowerFrom = 'calldata_scan'; }
      }
      const at0 = borrower ? usersOf(m).find((p) => p.user === borrower!.toLowerCase()) : undefined;
      const st = forkStatus.get(tx.hash.toLowerCase());
      out.push({
        txHash: tx.hash,
        block: Number(tx.blockNumber),
        ts: Number(tx.timeStamp),
        txIndex: tx.transactionIndex,
        market: m,
        role: tx.role === 'liquidator' ? 'liquidator' : 'background',
        to: tx.to.toLowerCase(),
        selector,
        borrower: borrower ? borrower.toLowerCase() : null,
        borrowerFrom,
        debtAtT0Usd: at0 ? at0.borrowUsd : null,
        collateralAtT0Pt: at0 ? at0.collateralPt : null,
        repaidUsd: null,
        seizedPt: null,
        badDebtUsd: null,
        requested,
        forkReplayStatus: st === undefined ? null : st === 'success' ? 'success' : 'reverted',
      });
    }
  }
  return {
    liquidations: out,
    reconciliation: loadWamiaReconciliation(),
    labels: [...WAMIA_LABELS, 'per-tx repaid/seized/badDebt not in fixtures (null); totals from liquidation-reconciliation.json'],
  };
}

/** Per-borrower view of (c): first/last liquidation, tx count, and t0 debt (an upper bound on what was repaid). */
export function wamiaLiquidatedBorrowers(liq = loadWamiaLiquidations()) {
  const by = new Map<string, { market: WamiaMarket; borrower: string; firstBlock: number; firstTs: number; lastBlock: number; txs: number; debtAtT0Usd: number | null }>();
  for (const l of liq.liquidations) {
    if (!l.borrower) continue;
    const k = `${l.market}:${l.borrower}`;
    const cur = by.get(k);
    if (!cur) by.set(k, { market: l.market, borrower: l.borrower, firstBlock: l.block, firstTs: l.ts, lastBlock: l.block, txs: 1, debtAtT0Usd: l.debtAtT0Usd });
    else { cur.lastBlock = Math.max(cur.lastBlock, l.block); cur.txs++; }
  }
  return [...by.values()];
}

// ---------------------------------------------------------------------------------------------------------------
// (d) venue state
// ---------------------------------------------------------------------------------------------------------------

/**
 * venue_state rows for the two Morpho markets. The timeseries' market snapshot holds only liquidatable stats (no
 * supply or borrow, W:src/measure/measure.ts:50-56), and no Wamia file holds totalSupplyAssets. So the only row is
 * t0, with borrow = Σ per-user borrowAssets (a lower bound, see mq7BorrowAnswer) and supply / available_liq /
 * utilization null. Rows at later blocks come from pull/morpho.ts (market(id) per block).
 */
export function wamiaVenueStateRows(fork: WamiaForkPositions = loadWamiaForkPositions()): { rows: VenueStateRow[]; labels: readonly string[] } {
  const s = summarizeWamiaPositions(fork);
  const rows: VenueStateRow[] = WAMIA_MARKET_NAMES.map((m) => ({
    venue_id: WAMIA_MARKETS[m].venueId,
    block: fork.block,
    ts: fork.ts,
    tx_index_range: null,
    supply: null,
    borrow: s.perMarket[m].borrowUsd,
    available_liq: null,
    underlying_balance: null,
    deficit: null,
    utilization: null,
    supply_rate: null,
    borrow_rate: null,
    optimal_usage_ratio: null,
    paused: null,
    frozen: null,
    active: null,
    borrowing_enabled: null,
    accrued_to_treasury: null,
    supply_cap: null,
    borrow_cap: null,
    queue_depth: null,
    cooldown_s: null,
    ln_implied_rate: null,
    mid_px_usd: null,
    nav_px_usd: null,
    depth_curve: null,
    cdt_buffer: null,
    usdc_idle: null,
    proxy: 'none',
    proxy_err_usd: null,
  }));
  return { rows, labels: [...WAMIA_LABELS, 'borrow = Σ per-user borrowAssets (lower bound on totalBorrowAssets); supply not in Wamia data'] };
}
