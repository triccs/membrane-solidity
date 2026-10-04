// Loaders for kaskad's committed data (mryavascann/kaskad, PR #11 head @ ae1a3e5), pinned in .cache/kaskad.
// Spec §5 E1 row (:600), §8.1 (public cross-checks, :933-934). K = kaskad@ae1a3e5.
//
// Semantics (read from the scripts that wrote each file):
//  - scripts/data/oct10-liquidations.json: every Aave v3 Core Pool `LiquidationCall` in blocks [23,549,570,
//    23,552,570] (K:scripts/src/replay/oct10-events.ts:63-130). Each leg priced with AaveOracle.getAssetPrice at the
//    liquidation's own block (eth_call at block N = END-of-block state, :76-103), so a round that landed later in
//    block N prices an earlier liquidation in N. debtToCover / collateralSeized are raw token units (decimals from
//    the token, :66-74); debtUsd / collateralUsd are rounded to cents (:117-119); `time` is the block timestamp.
//  - scripts/data/oct10-ethusd.json: every Chainlink ETH/USD `AnswerUpdated` on the aggregator behind AaveOracle's
//    WETH source in the same range (:34-48). `time` is the round's updatedAt, `priceUsd` = answer/1e8. `pinned`:
//    AaveOracle's USDe (Capped USDT/USD) and sUSDe (Capped sUSDe/USDT/USD) prices at the book block and at the low
//    (:49-57). bookBlock = 23,549,825 = last block before ETH fell (K:scripts/src/replay/oct10.ts:10-11).
//  - scripts/data/oct10-trough.json: Pool.getUserAccountData at the ETH low block 23,549,973 for every position in
//    the WETH book (K:scripts/src/replay/oct10-trough.ts:21-48): hf (null when debt is 0), collateralUsd and
//    debtUsd in Aave base currency (USD, 8 dp → float).
//  - scripts/data/eth-usde.json: the Aave v3 Ethereum Core USDe-dominant book at block 26,060,816 (2026-09-26), NOT
//    at an event block (K:scripts/src/fetch-eth-syrup.ts:19-28,89-97). `depth` = GeckoTerminal reserve_in_usd summed
//    over Ethereum DEX pools that trade USDe — a TVL proxy (both sides of each pool), not a slippage curve
//    (file notes.depth / depth.note). Use only as a pool list and an order-of-magnitude bound.
//  - scripts/data/oct10-liquidated.json: users liquidated against WETH collateral (K oct10-events.ts:131-132).

import type { EventId } from '../schema.ts';
import { cachePath, readJson, toUnits, type BlockAnchor } from './util.ts';
import { E1_ANCHORS } from './events.ts';

export const KASKAD_SOURCE = 'mryavascann/kaskad@ae1a3e57645b1b9d082a128b441c2d6f85ccf79d (PR #11 head)';
export const KASKAD_TIER = 'V, 3P (kaskad chain reads; not re-queried)';

const dir = () => cachePath('kaskad', 'scripts', 'data');

/** USDe-family collateral symbols as kaskad's token symbol() reads them. */
export const USDE_FAMILY: readonly string[] = ['USDe', 'sUSDe'];

export interface KaskadLiquidationJson {
  block: number; time: string; tx: string; logIndex: number; user: string;
  collateral: string; collateralAsset: string; debt: string; debtAsset: string;
  debtToCover: string; debtUsd: number; collateralSeized: string; collateralUsd: number; liquidator: string;
}

export interface KaskadLiquidation extends KaskadLiquidationJson {
  ts: number;
  event_id: EventId;
}

export function loadKaskadOct10Liquidations(): { pool: string; oracle: string; from: number; to: number; liquidations: KaskadLiquidation[] } {
  const j = readJson<{ pool: string; oracle: string; from: number; to: number; liquidations: KaskadLiquidationJson[] }>(`${dir()}/oct10-liquidations.json`);
  const liquidations = j.liquidations.map((l) => ({ ...l, ts: Date.parse(l.time) / 1000, event_id: 'EV-1' as EventId }));
  for (const l of liquidations) {
    if (l.block < j.from || l.block > j.to) throw new Error(`kaskad: liquidation at ${l.block} outside [${j.from}, ${j.to}]`);
  }
  return { ...j, liquidations };
}

export interface LiquidationSummary { count: number; debtUsd: number; users: number }

export function summarizeLiquidations(ls: readonly KaskadLiquidation[], filter: (l: KaskadLiquidation) => boolean = () => true): LiquidationSummary {
  const xs = ls.filter(filter);
  return { count: xs.length, debtUsd: xs.reduce((a, l) => a + l.debtUsd, 0), users: new Set(xs.map((l) => l.user.toLowerCase())).size };
}

/** Liquidations whose collateral is USDe-family (spec §0 item 7: 3 events, $39.9K). */
export function usdeFamilyLiquidations(ls: readonly KaskadLiquidation[]): KaskadLiquidation[] {
  return ls.filter((l) => USDE_FAMILY.includes(l.collateral));
}

/** Debt-side amount of one liquidation in token units (decimals must be supplied: the JSON keeps raw integers). */
export function debtToCoverUnits(l: Pick<KaskadLiquidationJson, 'debtToCover'>, decimals: number): number {
  return toUnits(l.debtToCover, decimals);
}

// ---------------------------------------------------------------------------------------------------------------
// ETH/USD path
// ---------------------------------------------------------------------------------------------------------------

export interface EthUsdRound { block: number; ts: number; priceUsd: number }

export interface KaskadEthUsd {
  feed: { description: string; source: string; aggregator: string };
  bookBlock: number;
  bookPriceUsd: number;
  low: EthUsdRound;
  drawdownBps: number;
  from: number;
  to: number;
  pinned: { symbol: string; source: string; description: string; bookPriceUsd: number; lowPriceUsd: number }[];
  rounds: EthUsdRound[];
}

export function loadKaskadEthUsd(): KaskadEthUsd {
  const j = readJson<{
    feed: KaskadEthUsd['feed']; bookBlock: number; bookPriceUsd: number; low: { block: number; time: string; priceUsd: number };
    drawdownBps: number; from: number; to: number; pinned: KaskadEthUsd['pinned']; updates: { block: number; time: string; priceUsd: number }[];
  }>(`${dir()}/oct10-ethusd.json`);
  const rounds = j.updates.map((u) => ({ block: u.block, ts: Date.parse(u.time) / 1000, priceUsd: u.priceUsd }));
  for (let i = 1; i < rounds.length; i++) {
    if (rounds[i]!.block < rounds[i - 1]!.block) throw new Error('kaskad: ETH/USD rounds not sorted by block');
  }
  return {
    feed: j.feed, bookBlock: j.bookBlock, bookPriceUsd: j.bookPriceUsd,
    low: { block: j.low.block, ts: Date.parse(j.low.time) / 1000, priceUsd: j.low.priceUsd },
    drawdownBps: j.drawdownBps, from: j.from, to: j.to, pinned: j.pinned, rounds,
  };
}

/**
 * ETH/USD in force for an event in block N. `inclusive: false` (default) = the last round in a block < N — the
 * state a tx at the top of N saw; `true` = last round with block ≤ N (end-of-block). Before the first round in the
 * file, returns bookPriceUsd when N > bookBlock (the price at the book block, read there), else null.
 */
export function ethUsdAtBlock(p: KaskadEthUsd, block: number, inclusive = false): number | null {
  let v: number | null = block > p.bookBlock ? p.bookPriceUsd : null;
  for (const r of p.rounds) {
    if (inclusive ? r.block <= block : r.block < block) v = r.priceUsd; else break;
  }
  return v;
}

// ---------------------------------------------------------------------------------------------------------------
// Trough
// ---------------------------------------------------------------------------------------------------------------

export interface TroughRow { user: string; hf: number | null; collateralUsd: number; debtUsd: number }

export function loadKaskadTrough(): { block: number; ts: number; rows: TroughRow[] } {
  const j = readJson<{ block: number; time: string; users: Record<string, { hf: number | null; collateralUsd: number; debtUsd: number }> }>(`${dir()}/oct10-trough.json`);
  if (j.block !== E1_ANCHORS.ethLow.block) throw new Error(`kaskad: trough block ${j.block} is not the ETH low`);
  return {
    block: j.block,
    ts: Date.parse(j.time) / 1000,
    rows: Object.entries(j.users).map(([user, v]) => ({ user: user.toLowerCase(), ...v })),
  };
}

// ---------------------------------------------------------------------------------------------------------------
// USDe book and depth pools (current state, 2026-09-26)
// ---------------------------------------------------------------------------------------------------------------

export interface DepthPool { name: string; dex: string; reserveUsd: number; volume24hUsd: number; address: string }

export interface KaskadUsdeBook {
  block: number;
  generatedAt: string;
  /** TVL proxy: Σ GeckoTerminal reserve_in_usd over the listed pools (both sides). Not a slippage curve. */
  depthUsd: number;
  depthIsAssumption: boolean;
  pools: DepthPool[];
  positions: { user: string; eMode: number; collateralUsd: number; otherCollateralUsd: number; debtUsd: number; ltBps: number; bonusBps: number; hfOnchain: number; hfModel: number }[];
  totals: { positions: number; collateralUsd: number; debtUsd: number };
  labels: string[];
}

export function loadKaskadUsdeBook(): KaskadUsdeBook {
  const j = readJson<{
    generatedAt: string; block: number; depth: { depthUsd: number; isAssumption: boolean; pools: DepthPool[] };
    positions: KaskadUsdeBook['positions']; totals: KaskadUsdeBook['totals'];
  }>(`${dir()}/eth-usde.json`);
  return {
    block: j.block,
    generatedAt: j.generatedAt,
    depthUsd: j.depth.depthUsd,
    depthIsAssumption: j.depth.isAssumption,
    pools: j.depth.pools,
    positions: j.positions,
    totals: { positions: j.totals.positions, collateralUsd: j.totals.collateralUsd, debtUsd: j.totals.debtUsd },
    labels: [
      `source ${KASKAD_SOURCE} scripts/data/eth-usde.json`,
      `state at block ${j.block} (${j.generatedAt}), not an event block`,
      'depthUsd is a TVL proxy, not a slippage curve',
    ],
  };
}

/** The USDe pools that pair with a USD stable (by pool name), the candidates for a §6.2 DEX-depth pull. */
export function usdeStablePools(book: KaskadUsdeBook, stables: readonly string[] = ['USDC', 'USDT', 'crvUSD', 'FRAX', 'USDtb', 'DAI', 'USDS', 'GHO', 'PYUSD']): DepthPool[] {
  return book.pools.filter((p) => stables.some((s) => new RegExp(`(^|[^A-Za-z])${s}([^A-Za-z]|$)`).test(p.name)));
}

export function loadKaskadLiquidatedWethUsers(): string[] {
  return readJson<string[]>(`${dir()}/oct10-liquidated.json`).map((u) => u.toLowerCase());
}

/**
 * (block, ts) pairs from kaskad's chain reads inside EV-1: every liquidation's block time and every ETH/USD round
 * (a Chainlink round's updatedAt is the timestamp of the block that carried it). For BlockClock.
 */
export function kaskadBlockAnchors(): BlockAnchor[] {
  const out: BlockAnchor[] = [];
  for (const l of loadKaskadOct10Liquidations().liquidations) out.push({ block: l.block, ts: l.ts, source: 'kaskad oct10-liquidations.json' });
  for (const r of loadKaskadEthUsd().rounds) out.push({ block: r.block, ts: r.ts, source: 'kaskad oct10-ethusd.json' });
  return out;
}
