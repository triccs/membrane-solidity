// Morpho Blue pullers: market(id) and position(id, user) at a block, the oracle price, the E4 chain build of positions
// from SupplyCollateral / Borrow logs since market creation (spec §8.1 (b) :923-925), and Liquidate logs (fills the
// per-user amounts that Wamia's fixtures lack). MORPHO = morpho-org/morpho-blue@8e26ca6a8d:src.
//
//   market(id) → (totalSupplyAssets, totalSupplyShares, totalBorrowAssets, totalBorrowShares, lastUpdate, fee), all
//     uint128 (MORPHO/interfaces/IMorpho.sol:26-33,313-323). Totals exclude interest accrued since lastUpdate.
//   position(id, user) → (supplyShares uint256, borrowShares uint128, collateral uint128) (IMorpho.sol:16-20,303-306).
//   borrowAssets = toAssetsUp(borrowShares) with VIRTUAL_SHARES 1e6, VIRTUAL_ASSETS 1
//     (MORPHO/libraries/SharesMathLib.sol:20-24,42-43).
//   IOracle.price(): collateral quoted in loan token, scaled 1e36 + loanDec − collDec (MORPHO/interfaces/IOracle.sol:11-14).
//   Market id = keccak256(abi.encode(MarketParams)) (MORPHO/libraries/MarketParamsLib.sol:16-19).
//   Liquidate(id, caller, borrower, repaidAssets, repaidShares, seizedAssets, badDebtAssets, badDebtShares)
//     (MORPHO/libraries/EventsLib.sol:112-121; emitted at MORPHO/Morpho.sol:406-408).

import type { EventId, PositionRow, VenueStateRow } from '../../schema.ts';
import { decodeLog, encodeAbi, toTopic, type EventParam } from '../abi.ts';
import { keccak256 } from '../keccak.ts';
import { getBlockTimestamps, getLogs, type RpcClient } from '../rpc.ts';
import { resolveSalt, walletHash, type SaltSource } from '../util.ts';
import { CHAIN_ID, E4_ADDRESSES, E4_ANCHORS, E4_COLLATERAL, E4_MARKET_PARAMS, morphoVenueId, type MorphoMarketParams } from '../events.ts';
import { UNCLUSTERED, type PositionWithVenue } from '../clusters.ts';
import { blankVenueStateRow, callMany, must, units } from './common.ts';
import { EV, FN } from './selectors.ts';

export const MORPHO_VIRTUAL_SHARES = 1_000_000n; // SharesMathLib.sol:20
export const MORPHO_VIRTUAL_ASSETS = 1n; // SharesMathLib.sol:24
export const ORACLE_PRICE_SCALE = 10n ** 36n; // ConstantsLib.sol:8

export function marketId(p: MorphoMarketParams): string {
  return keccak256(encodeAbi(['address', 'address', 'address', 'address', 'uint256'], [p.loanToken, p.collateralToken, p.oracle, p.irm, p.lltvWad]), { hex: true });
}

export function toAssetsUp(shares: bigint, totalAssets: bigint, totalShares: bigint): bigint {
  const num = shares * (totalAssets + MORPHO_VIRTUAL_ASSETS);
  const den = totalShares + MORPHO_VIRTUAL_SHARES;
  return (num + den - 1n) / den;
}

export interface MorphoMarketState {
  totalSupplyAssets: bigint; totalSupplyShares: bigint; totalBorrowAssets: bigint; totalBorrowShares: bigint;
  lastUpdate: bigint; fee: bigint;
}

export async function pullMorphoMarket(c: RpcClient, morpho: string, id: string, block: number): Promise<MorphoMarketState> {
  const [r] = await callMany(c, [{ to: morpho, sig: FN.morphoMarket.sig, args: [id], returns: ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'] }], block);
  const v = must(r!, 'market(id)') as bigint[];
  if (v[4] === 0n) throw new Error(`pull: Morpho market ${id} not created at block ${block}`);
  return { totalSupplyAssets: v[0]!, totalSupplyShares: v[1]!, totalBorrowAssets: v[2]!, totalBorrowShares: v[3]!, lastUpdate: v[4]!, fee: v[5]! };
}

/** ASSUMPTION (not code-backed): the loan token is a USD stable at $1 unless `loanUsd` is given. */
export const LOAN_TOKEN_USD = 1;

/** venue_state row for a Morpho market: available_liq = supply − borrow (withdraw and borrow revert INSUFFICIENT_LIQUIDITY past it, MORPHO/Morpho.sol:223,259). */
export function morphoVenueStateRow(m: MorphoMarketState, o: { venueId: string; block: number; ts: number; loanDecimals: number; loanUsd?: number }): VenueStateRow {
  const px = o.loanUsd ?? LOAN_TOKEN_USD;
  const row = blankVenueStateRow(o.venueId, o.block, o.ts);
  row.supply = units(m.totalSupplyAssets, o.loanDecimals) * px;
  row.borrow = units(m.totalBorrowAssets, o.loanDecimals) * px;
  row.available_liq = Math.max(0, row.supply - row.borrow);
  row.utilization = m.totalSupplyAssets === 0n ? null : Number((m.totalBorrowAssets * 10n ** 18n) / m.totalSupplyAssets) / 1e18;
  return row;
}

export interface MorphoPositionState { supplyShares: bigint; borrowShares: bigint; collateral: bigint }

export async function pullMorphoPositions(c: RpcClient, morpho: string, id: string, users: readonly string[], block: number): Promise<Map<string, MorphoPositionState>> {
  const res = await callMany(c, users.map((u) => ({ to: morpho, sig: FN.morphoPosition.sig, args: [id, u], returns: ['uint256', 'uint128', 'uint128'] })), block);
  const out = new Map<string, MorphoPositionState>();
  res.forEach((r, i) => {
    const v = must(r, `position(${users[i]})`) as bigint[];
    out.set(users[i]!.toLowerCase(), { supplyShares: v[0]!, borrowShares: v[1]!, collateral: v[2]! });
  });
  return out;
}

export async function pullOraclePrice(c: RpcClient, oracle: string, block: number): Promise<bigint> {
  const [r] = await callMany(c, [{ to: oracle, sig: FN.oraclePrice.sig, returns: ['uint256'] }], block);
  return must(r!, 'oracle.price()')[0] as bigint;
}

const P = (type: string, name: string, indexed = false): EventParam => ({ type, name, indexed });

export const MORPHO_EVENTS = {
  CreateMarket: [P('bytes32', 'id', true), P('(address,address,address,address,uint256)', 'marketParams')],
  SupplyCollateral: [P('bytes32', 'id', true), P('address', 'caller', true), P('address', 'onBehalf', true), P('uint256', 'assets')],
  Borrow: [P('bytes32', 'id', true), P('address', 'caller'), P('address', 'onBehalf', true), P('address', 'receiver', true), P('uint256', 'assets'), P('uint256', 'shares')],
  Liquidate: [P('bytes32', 'id', true), P('address', 'caller', true), P('address', 'borrower', true), P('uint256', 'repaidAssets'), P('uint256', 'repaidShares'), P('uint256', 'seizedAssets'), P('uint256', 'badDebtAssets'), P('uint256', 'badDebtShares')],
} as const;

/** Block of the market's CreateMarket log in [fromBlock, toBlock]; null if absent. */
export async function findMorphoMarketCreation(c: RpcClient, morpho: string, id: string, fromBlock: number, toBlock: number): Promise<number | null> {
  const logs = await getLogs(c, { address: morpho, topics: [EV.morphoCreateMarket.hash, id], fromBlock, toBlock });
  return logs.length ? Number(BigInt(logs[0]!.blockNumber)) : null;
}

/** Borrowers and collateral suppliers (onBehalf) of a market from SupplyCollateral and Borrow logs. */
export async function collectMorphoUsers(c: RpcClient, morpho: string, id: string, fromBlock: number, toBlock: number): Promise<{ users: string[]; firstBorrowBlock: Map<string, number> }> {
  const [sc, br] = await Promise.all([
    getLogs(c, { address: morpho, topics: [EV.morphoSupplyCollateral.hash, id], fromBlock, toBlock }),
    getLogs(c, { address: morpho, topics: [EV.morphoBorrow.hash, id], fromBlock, toBlock }),
  ]);
  const users = new Set<string>();
  const firstBorrowBlock = new Map<string, number>();
  for (const l of sc) users.add((decodeLog('SupplyCollateral', MORPHO_EVENTS.SupplyCollateral, l).onBehalf as string).toLowerCase());
  for (const l of br) {
    const u = (decodeLog('Borrow', MORPHO_EVENTS.Borrow, l).onBehalf as string).toLowerCase();
    users.add(u);
    const b = Number(BigInt(l.blockNumber));
    if (!firstBorrowBlock.has(u) || b < firstBorrowBlock.get(u)!) firstBorrowBlock.set(u, b);
  }
  return { users: [...users].sort(), firstBorrowBlock };
}

export interface MorphoPositionBuildOptions {
  morpho: string;
  params: MorphoMarketParams;
  loanDecimals: number;
  collateralDecimals: number;
  /** First block to scan (market creation or earlier). */
  fromBlock: number;
  /** The event start block: positions are read here. */
  block: number;
  eventId: EventId;
  chainId: number;
  venueId: string;
  collateralSymbol: string;
  debtSymbol: string;
  loanUsd?: number;
  env?: Record<string, string | undefined>;
}

export interface MorphoPositionBuild {
  items: PositionWithVenue[];
  raw: { user: string; collateral: bigint; borrowShares: bigint; borrowAssets: bigint; ltv: number; healthFactor: number }[];
  market: MorphoMarketState;
  oraclePrice: bigint;
  /** Σ users' borrowShares vs market.totalBorrowShares: equal when the user universe is complete. */
  sharesComplete: boolean;
  hashSalt: SaltSource;
  labels: string[];
}

/** §8.1 (b): every position(id, user) with borrowShares > 0 at `block`, users from logs since `fromBlock`. */
export async function buildMorphoPositions(c: RpcClient, o: MorphoPositionBuildOptions): Promise<MorphoPositionBuild> {
  const id = marketId(o.params);
  const { users, firstBorrowBlock } = await collectMorphoUsers(c, o.morpho, id, o.fromBlock, o.block);
  const [market, oraclePrice, positions, tsMap] = await Promise.all([
    pullMorphoMarket(c, o.morpho, id, o.block),
    pullOraclePrice(c, o.params.oracle, o.block),
    pullMorphoPositions(c, o.morpho, id, users, o.block),
    getBlockTimestamps(c, [o.block]),
  ]);
  const { salt, source } = resolveSalt(o.env ?? process.env);
  const px = o.loanUsd ?? LOAN_TOKEN_USD;
  const items: PositionWithVenue[] = [];
  const raw: MorphoPositionBuild['raw'] = [];
  let shareSum = 0n;
  const firstBorrowBlocks = [...new Set([...firstBorrowBlock.values()])];
  const openTs = firstBorrowBlocks.length ? await getBlockTimestamps(c, firstBorrowBlocks) : new Map<number, number>();
  for (const u of users) {
    const p = positions.get(u)!;
    shareSum += p.borrowShares;
    if (p.borrowShares === 0n) continue;
    const borrowAssets = toAssetsUp(p.borrowShares, market.totalBorrowAssets, market.totalBorrowShares);
    // collateral value in loan units = collateral · price / 1e36 (IOracle.sol:11-14)
    const collValLoan = units((p.collateral * oraclePrice) / ORACLE_PRICE_SCALE, o.loanDecimals);
    const debtLoan = units(borrowAssets, o.loanDecimals);
    const ltv = collValLoan > 0 ? debtLoan / collValLoan : Number.POSITIVE_INFINITY;
    const lltv = Number(o.params.lltvWad) / 1e18;
    raw.push({ user: u, collateral: p.collateral, borrowShares: p.borrowShares, borrowAssets, ltv, healthFactor: (collValLoan * lltv) / debtLoan });
    const wh = walletHash(u, salt);
    const fb = firstBorrowBlock.get(u);
    const row: PositionRow = {
      position_key: `${o.eventId}:morpho:${o.venueId}:${wh}`,
      event_id: o.eventId, protocol: 'morpho', chain_id: o.chainId, wallet_hash: wh,
      collateral: o.collateralSymbol, debt_asset: o.debtSymbol, ltv, lltv_or_lt: lltv,
      size_usd: debtLoan * px, deployed_usd: null, cluster_id: UNCLUSTERED,
      // open_ts = first Borrow of this user in the scanned range (spec :1124-1125); a position closed and reopened
      // inside the range would need per-user balance history, which is not built here.
      open_ts: fb !== undefined ? openTs.get(fb) ?? null : null,
      close_ts: null,
    };
    items.push({ row, venue_id: o.venueId });
  }
  const labels = [`morpho market ${id} at block ${o.block} (ts ${tsMap.get(o.block)})`, `wallet hash salt: ${source}`];
  if (o.loanUsd === undefined) labels.push('assumption LOAN_TOKEN_USD=1');
  return { items, raw, market, oraclePrice, sharesComplete: shareSum === market.totalBorrowShares, hashSalt: source, labels };
}

export interface MorphoLiquidationLog {
  block: number; ts: number; txHash: string; logIndex: number; marketId: string; caller: string; borrower: string;
  repaidAssets: bigint; repaidShares: bigint; seizedAssets: bigint; badDebtAssets: bigint; badDebtShares: bigint;
  repaidUsd: number; seizedUnits: number; badDebtUsd: number;
}

/** Liquidate logs for the given market ids in [from, to], with USD at loanUsd (default LOAN_TOKEN_USD). */
export async function pullMorphoLiquidations(c: RpcClient, morpho: string, ids: readonly string[], fromBlock: number, toBlock: number,
  dec: { loanDecimals: number; collateralDecimals: number; loanUsd?: number }): Promise<MorphoLiquidationLog[]> {
  const logs = await getLogs(c, { address: morpho, topics: [EV.morphoLiquidate.hash, ids.map((x) => toTopic(x))], fromBlock, toBlock });
  const ts = await getBlockTimestamps(c, logs.map((l) => Number(BigInt(l.blockNumber))));
  const px = dec.loanUsd ?? LOAN_TOKEN_USD;
  return logs.map((l) => {
    const d = decodeLog('Liquidate', MORPHO_EVENTS.Liquidate, l);
    const block = Number(BigInt(l.blockNumber));
    return {
      block, ts: ts.get(block)!, txHash: l.transactionHash, logIndex: Number(BigInt(l.logIndex)),
      marketId: (d.id as string).toLowerCase(), caller: (d.caller as string).toLowerCase(), borrower: (d.borrower as string).toLowerCase(),
      repaidAssets: d.repaidAssets as bigint, repaidShares: d.repaidShares as bigint, seizedAssets: d.seizedAssets as bigint,
      badDebtAssets: d.badDebtAssets as bigint, badDebtShares: d.badDebtShares as bigint,
      repaidUsd: units(d.repaidAssets as bigint, dec.loanDecimals) * px,
      seizedUnits: units(d.seizedAssets as bigint, dec.collateralDecimals),
      badDebtUsd: units(d.badDebtAssets as bigint, dec.loanDecimals) * px,
    };
  });
}

/** venue_state rows for a Morpho market at each given block (market(id) per block). */
export async function pullMorphoVenueStateSeries(c: RpcClient, o: { morpho: string; id: string; venueId: string; loanDecimals: number; loanUsd?: number }, blocks: readonly number[]): Promise<VenueStateRow[]> {
  const uniq = [...new Set(blocks)].sort((a, b) => a - b);
  const ts = await getBlockTimestamps(c, uniq);
  const rows: VenueStateRow[] = [];
  for (const b of uniq) {
    const m = await pullMorphoMarket(c, o.morpho, o.id, b);
    rows.push(morphoVenueStateRow(m, { venueId: o.venueId, block: b, ts: ts.get(b)!, loanDecimals: o.loanDecimals, loanUsd: o.loanUsd }));
  }
  return rows;
}

/**
 * §8.1 (b) E4 wiring: options for buildMorphoPositions on one E4 market at t0 (25,829,822). `fromBlock` must be at or
 * before the market's CreateMarket block (find it with findMorphoMarketCreation); PT and USDC/USDT have 6 decimals
 * (wamia@f54a161:src/pricing/units.ts:4-6).
 */
export function e4MorphoBuildOptions(market: 'usdc' | 'usdt', fromBlock: number, env?: Record<string, string | undefined>): MorphoPositionBuildOptions {
  const id = market === 'usdc' ? E4_ADDRESSES.marketUsdc : E4_ADDRESSES.marketUsdt;
  return {
    morpho: E4_ADDRESSES.morphoBlue, params: E4_MARKET_PARAMS[market], loanDecimals: 6, collateralDecimals: 6, fromBlock,
    block: E4_ANCHORS.t0.block, eventId: 'EV-4', chainId: CHAIN_ID.ethereum, venueId: morphoVenueId(CHAIN_ID.ethereum, id),
    collateralSymbol: E4_COLLATERAL, debtSymbol: market === 'usdc' ? 'USDC' : 'USDT', env,
  };
}
