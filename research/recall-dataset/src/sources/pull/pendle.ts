// Pendle market puller (spec §6.2 "Pendle PT" row :695, closed form :701-712, §11 step 4 oracles :1138-1158).
// PENDLE = pendle-finance/pendle-core-v2-public@87685c89d0:contracts.
//
//   readState(router) → MarketState {totalPt, totalSy, totalLp, treasury, scalarRoot, expiry, lnFeeRateRoot,
//     reserveFeePercent, lastLnImpliedRate} (PENDLE/core/Market/PendleMarketV7.sol:300-315;
//     struct PENDLE/core/Market/MarketMathCore.sol:11-24). lnFeeRateRoot is router-specific (:305-310).
//   _storage() → (int128 totalPt, int128 totalSy, uint96 lastLnImpliedRate, uint16 observationIndex,
//     uint16 observationCardinality, uint16 observationCardinalityNext) (PendleMarketV7.sol:30-39,60).
//   observe(uint32[] secondsAgos) → uint216[] lnImpliedRateCumulative (PendleMarketV7.sol:274-282); the TWAP of the
//     ln implied rate over d seconds = (cum[now] − cum[d ago]) / d.
//   UpdateImpliedRate(uint256 indexed timestamp, uint256 lnLastImpliedRate); Swap(caller, receiver, netPtOut,
//     netSyOut, netSyFee, netSyToReserve) (PENDLE/interfaces/IPMarket.sol:18-27).
// PT price in asset = e^{−ln·τ}, τ = (expiry − t)/365 d, i.e. 1/(1+y)^τ with y = e^{ln} − 1
// (same as wamia@f54a161:src/snapshot/pendle.ts:74-86 and src/pricing/fairValue.ts:6-8).
// Added for the E4 pull: readTokens() :348, VERSION :47, factory :53, getNonOverrideLnFeeRateRoot() :340 (PendleMarketV7.sol);
//   Mint / Burn (IPMarket.sol:12-17); CreateNewMarket(market, PT, scalarRoot, initialAnchor, lnFeeRateRoot)
//   (IPMarketFactory.sol:7-9; scalarRoot / initialAnchor are internal immutables of the market, PendleMarketV7.sol:56-58,
//   so the creation log is their only source); factory getMarketConfig(market, router) / isValidMarket (IPMarketFactory.sol:15-20);
//   SY assetInfo() / yieldToken() (IStandardizedYield.sol:131,165); YT pyIndexCurrent() / pyIndexStored()
//   (IPYieldToken.sol:40-42; the market's swap index is YT.newIndex() = pyIndexCurrent, PendleMarketV7.sol:112,179,222 and
//   core/StandardizedYield/PYIndex.sol:15-17).

import type { VenueStateRow } from '../../schema.ts';
import { decodeLog, type EventParam } from '../abi.ts';
import { topicOf } from '../keccak.ts';
import { getBlockTimestamps, getLogs, hexToNumber, type Log, type RpcClient } from '../rpc.ts';
import { blankVenueStateRow, callMany, maybe, must, units, WAD, type TypedResult } from './common.ts';
import { EV, FN, type SigEntry } from './selectors.ts';

export const SECONDS_PER_YEAR = 365 * 86_400;

/** ASSUMPTION (not code-backed): the PT's accounting asset is $1 (mid_px_usd = PT→asset × this). */
export const PT_ASSET_USD = 1;

export interface PendleMarketState {
  totalPt: bigint; totalSy: bigint; totalLp: bigint; treasury: string; scalarRoot: bigint; expiry: bigint;
  lnFeeRateRoot: bigint; reserveFeePercent: bigint; lastLnImpliedRate: bigint;
}

export interface PendleStorage {
  totalPt: bigint; totalSy: bigint; lastLnImpliedRate: bigint;
  observationIndex: number; observationCardinality: number; observationCardinalityNext: number;
}

export const MARKET_STATE_TUPLE = '(int256,int256,int256,address,int256,uint256,uint256,uint256,uint256)';

export function ptPriceFromLnRate(lnRateWad: bigint, nowTs: number, expiryTs: number): number {
  const tau = Math.max(0, expiryTs - nowTs) / SECONDS_PER_YEAR;
  return Math.exp(-(Number(lnRateWad) / 1e18) * tau);
}

export interface PendleSnapshot {
  state: PendleMarketState;
  storage: PendleStorage;
  /** TWAP of the ln implied rate over `twapS`, 1e18-scaled; null when observe reverts (cardinality too short). */
  lnRateTwap: bigint | null;
  syExchangeRate: bigint | null;
  ptSpotAsset: number;
  ptTwapAsset: number | null;
  row: VenueStateRow;
  labels: string[];
}

export async function pullPendleMarketState(c: RpcClient, o: { market: string; router: string; venueId: string; sy?: string; twapS?: number }, block: number, ts?: number): Promise<PendleSnapshot> {
  const twapS = o.twapS ?? 900;
  const calls = [
    { to: o.market, sig: FN.pendleReadState.sig, args: [o.router], returns: [MARKET_STATE_TUPLE] },
    { to: o.market, sig: FN.pendleStorage.sig, returns: ['int128', 'int128', 'uint96', 'uint16', 'uint16', 'uint16'] },
    { to: o.market, sig: FN.pendleObserve.sig, args: [[BigInt(twapS), 0n]], returns: ['uint216[]'] },
    ...(o.sy ? [{ to: o.sy, sig: FN.syExchangeRate.sig, returns: ['uint256'] }] : []),
  ];
  const [rs, st, ob, sy] = await callMany(c, calls, block);
  const s = must(rs!, 'readState')[0] as unknown[];
  const state: PendleMarketState = {
    totalPt: s[0] as bigint, totalSy: s[1] as bigint, totalLp: s[2] as bigint, treasury: s[3] as string,
    scalarRoot: s[4] as bigint, expiry: s[5] as bigint, lnFeeRateRoot: s[6] as bigint, reserveFeePercent: s[7] as bigint,
    lastLnImpliedRate: s[8] as bigint,
  };
  const g = must(st!, '_storage') as bigint[];
  const storage: PendleStorage = {
    totalPt: g[0]!, totalSy: g[1]!, lastLnImpliedRate: g[2]!,
    observationIndex: Number(g[3]!), observationCardinality: Number(g[4]!), observationCardinalityNext: Number(g[5]!),
  };
  const obs = maybe(ob!);
  let lnRateTwap: bigint | null = null;
  if (obs) {
    const cum = obs[0] as bigint[];
    lnRateTwap = (cum[1]! - cum[0]!) / BigInt(twapS);
  }
  const blockTs = ts ?? (await getBlockTimestamps(c, [block])).get(block)!;
  const expiryTs = Number(state.expiry);
  const ptSpotAsset = ptPriceFromLnRate(storage.lastLnImpliedRate, blockTs, expiryTs);
  const ptTwapAsset = lnRateTwap === null ? null : ptPriceFromLnRate(lnRateTwap, blockTs, expiryTs);
  const row = blankVenueStateRow(o.venueId, block, blockTs);
  row.ln_implied_rate = units(storage.lastLnImpliedRate, 18);
  row.mid_px_usd = ptSpotAsset * PT_ASSET_USD;
  return {
    state, storage, lnRateTwap,
    syExchangeRate: sy ? (maybe(sy)?.[0] as bigint | undefined) ?? null : null,
    ptSpotAsset, ptTwapAsset, row,
    labels: [`pendle market ${o.market} at block ${block}`, 'assumption PT_ASSET_USD=1', `twap window ${twapS}s`],
  };
}

const P = (type: string, name: string, indexed = false): EventParam => ({ type, name, indexed });

export const PENDLE_EVENTS = {
  UpdateImpliedRate: [P('uint256', 'timestamp', true), P('uint256', 'lnLastImpliedRate')],
  Swap: [P('address', 'caller', true), P('address', 'receiver', true), P('int256', 'netPtOut'), P('int256', 'netSyOut'), P('uint256', 'netSyFee'), P('uint256', 'netSyToReserve')],
  Mint: [P('address', 'receiver', true), P('uint256', 'netLpMinted'), P('uint256', 'netSyUsed'), P('uint256', 'netPtUsed')],
  Burn: [P('address', 'receiverSy', true), P('address', 'receiverPt', true), P('uint256', 'netLpBurned'), P('uint256', 'netSyOut'), P('uint256', 'netPtOut')],
  CreateNewMarket: [P('address', 'market', true), P('address', 'PT', true), P('int256', 'scalarRoot'), P('int256', 'initialAnchor'), P('uint256', 'lnFeeRateRoot')],
} as const;

/** Selectors and topics added for the E4 pull (recomputed by test/sources.pull.e4.test.ts). Request: move into selectors.ts. */
export const PENDLE_EXTRA_FN = {
  readTokens: { sig: 'readTokens()', hash: '0x2c8ce6bc', source: 'PENDLE/core/Market/PendleMarketV7.sol:348' },
  marketVersion: { sig: 'VERSION()', hash: '0xffa1ad74', source: 'PENDLE/core/Market/PendleMarketV7.sol:47; IPMarketFactory.sol:13' },
  marketFactory: { sig: 'factory()', hash: '0xc45a0155', source: 'PENDLE/core/Market/PendleMarketV7.sol:53' },
  nonOverrideLnFeeRateRoot: { sig: 'getNonOverrideLnFeeRateRoot()', hash: '0xe4f8b2e9', source: 'PENDLE/core/Market/PendleMarketV7.sol:340' },
  isValidMarket: { sig: 'isValidMarket(address)', hash: '0x58e6309f', source: 'PENDLE/interfaces/IPMarketFactory.sol:15' },
  getMarketConfig: { sig: 'getMarketConfig(address,address)', hash: '0x5c098c11', source: 'PENDLE/interfaces/IPMarketFactory.sol:18' },
  syAssetInfo: { sig: 'assetInfo()', hash: '0xa40bee50', source: 'PENDLE/interfaces/IStandardizedYield.sol:165' },
  syYieldToken: { sig: 'yieldToken()', hash: '0x76d5de85', source: 'PENDLE/interfaces/IStandardizedYield.sol:131' },
  ptSY: { sig: 'SY()', hash: '0xafd27bf5', source: 'PENDLE/interfaces/IPPrincipalToken.sol:12' },
  ptYT: { sig: 'YT()', hash: '0x781c18db', source: 'PENDLE/interfaces/IPPrincipalToken.sol:14' },
  ytPT: { sig: 'PT()', hash: '0xd94073d4', source: 'PENDLE/interfaces/IPYieldToken.sol:48' },
  ytPyIndexCurrent: { sig: 'pyIndexCurrent()', hash: '0x1d52edc4', source: 'PENDLE/interfaces/IPYieldToken.sol:40 (non-view; read by eth_call)' },
  ytPyIndexStored: { sig: 'pyIndexStored()', hash: '0xd2a3584e', source: 'PENDLE/interfaces/IPYieldToken.sol:42' },
} as const satisfies Record<string, SigEntry>;

export const PENDLE_EXTRA_EV = {
  mint: { sig: 'Mint(address,uint256,uint256,uint256)', hash: '0xb4c03061fb5b7fed76389d5af8f2e0ddb09f8c70d1333abbb62582835e10accb', source: 'PENDLE/interfaces/IPMarket.sol:12' },
  burn: { sig: 'Burn(address,address,uint256,uint256,uint256)', hash: '0x4cf25bc1d991c17529c25213d3cc0cda295eeaad5f13f361969b12ea48015f90', source: 'PENDLE/interfaces/IPMarket.sol:14-16' },
  createNewMarket: { sig: 'CreateNewMarket(address,address,int256,int256,uint256)', hash: '0xae811fae25e2770b6bd1dcb1475657e8c3a976f91d1ebf081271db08eef920af', source: 'PENDLE/interfaces/IPMarketFactory.sol:7-9' },
} as const satisfies Record<string, SigEntry>;

/** Recomputes a topic (guards the table above against typos at import time in tests). */
export const pendleTopic = (sig: string): string => topicOf(sig);

// ---------------------------------------------------------------------------------------------------------------
// Full market state at a block (E4: every market_state block)
// ---------------------------------------------------------------------------------------------------------------

/** observe() windows read at every block: 3,600 s and 900 s (spec §11 step 4: the market oracle's 900 s TWAP and the ESA's 3,600 s TWAP). */
export const PENDLE_TWAP_WINDOWS_S: readonly number[] = [900, 3600];

export interface PendleFullState {
  block: number;
  state: PendleMarketState;
  storage: PendleStorage;
  /** ln-rate TWAP per window (1e18-scaled), null when observe() reverted for that window (cardinality too short). */
  lnRateTwap: Record<string, bigint | null>;
  syExchangeRate: bigint | null;
  pyIndexCurrent: bigint | null;
  pyIndexStored: bigint | null;
}

const OBS_RETURNS = ['uint216[]'];

/**
 * readState(router), _storage(), observe([w, 0]) for each TWAP window (separately, so one short window cannot null the
 * other), SY.exchangeRate(), YT.pyIndexCurrent() and pyIndexStored() at one block, in one batch.
 */
export async function pullPendleFullState(c: RpcClient, o: { market: string; router: string; sy: string; yt: string; windows?: readonly number[] }, block: number): Promise<PendleFullState> {
  const ws = o.windows ?? PENDLE_TWAP_WINDOWS_S;
  const calls = [
    { to: o.market, sig: FN.pendleReadState.sig, args: [o.router], returns: [MARKET_STATE_TUPLE] },
    { to: o.market, sig: FN.pendleStorage.sig, returns: ['int128', 'int128', 'uint96', 'uint16', 'uint16', 'uint16'] },
    { to: o.sy, sig: FN.syExchangeRate.sig, returns: ['uint256'] },
    { to: o.yt, sig: PENDLE_EXTRA_FN.ytPyIndexCurrent.sig, returns: ['uint256'] },
    { to: o.yt, sig: PENDLE_EXTRA_FN.ytPyIndexStored.sig, returns: ['uint256'] },
    ...ws.map((w) => ({ to: o.market, sig: FN.pendleObserve.sig, args: [[BigInt(w), 0n]], returns: OBS_RETURNS })),
  ];
  const res = await callMany(c, calls, block);
  return decodePendleFullState(block, res, ws);
}

export function decodePendleFullState(block: number, res: readonly TypedResult[], ws: readonly number[]): PendleFullState {
  const s = must(res[0]!, `readState at ${block}`)[0] as unknown[];
  const state: PendleMarketState = {
    totalPt: s[0] as bigint, totalSy: s[1] as bigint, totalLp: s[2] as bigint, treasury: (s[3] as string).toLowerCase(),
    scalarRoot: s[4] as bigint, expiry: s[5] as bigint, lnFeeRateRoot: s[6] as bigint, reserveFeePercent: s[7] as bigint,
    lastLnImpliedRate: s[8] as bigint,
  };
  const g = must(res[1]!, `_storage at ${block}`) as bigint[];
  const storage: PendleStorage = {
    totalPt: g[0]!, totalSy: g[1]!, lastLnImpliedRate: g[2]!,
    observationIndex: Number(g[3]!), observationCardinality: Number(g[4]!), observationCardinalityNext: Number(g[5]!),
  };
  const one = (r: TypedResult | undefined): bigint | null => (r && r.ok ? (r.values[0] as bigint) : null);
  const lnRateTwap: Record<string, bigint | null> = {};
  ws.forEach((w, k) => {
    const r = res[5 + k];
    const cum = r && r.ok ? (r.values[0] as bigint[]) : null;
    lnRateTwap[String(w)] = cum ? (cum[1]! - cum[0]!) / BigInt(w) : null;
  });
  return { block, state, storage, lnRateTwap, syExchangeRate: one(res[2]), pyIndexCurrent: one(res[3]), pyIndexStored: one(res[4]) };
}

/** Implied APY from a 1e18-scaled ln rate: e^{ln} − 1. */
export function impliedApy(lnRateWad: bigint): number {
  return Math.expm1(Number(lnRateWad) / 1e18);
}

// ---------------------------------------------------------------------------------------------------------------
// Market logs: Swap / Mint / Burn (the §6.2 swap replay needs every reserve change) and the creation log
// ---------------------------------------------------------------------------------------------------------------

export type PendleLogKind = 'swap' | 'mint' | 'burn';

export interface PendleMarketLog {
  kind: PendleLogKind; block: number; txHash: string; txIndex: number; logIndex: number;
  /** swap: caller / receiver; mint: receiver; burn: receiverSy / receiverPt. */
  addr1: string; addr2: string | null;
  /** Signed reserve deltas seen by the market (PT and SY into the pool > 0). */
  ptToMarket: bigint; syToMarket: bigint;
  netPtOut: bigint | null; netSyOut: bigint | null; netSyFee: bigint | null; netSyToReserve: bigint | null;
  netLp: bigint | null;
}

export function decodePendleMarketLog(l: Log): PendleMarketLog {
  const t0 = (l.topics[0] ?? '').toLowerCase();
  const base = { block: hexToNumber(l.blockNumber), txHash: l.transactionHash.toLowerCase(), txIndex: hexToNumber(l.transactionIndex), logIndex: hexToNumber(l.logIndex) };
  const none = { netPtOut: null, netSyOut: null, netSyFee: null, netSyToReserve: null, netLp: null };
  if (t0 === EV.pendleSwap.hash) {
    const d = decodeLog('Swap', PENDLE_EVENTS.Swap, l);
    const pt = d.netPtOut as bigint;
    const sy = d.netSyOut as bigint;
    // reserve change (MarketMathCore.sol:266-267): totalPt −= netPtToAccount (= netPtOut); totalSy −= netSyToAccount +
    // netSyToReserve (= netSyOut + netSyToReserve; the reserve fee goes to the treasury, PendleMarketV7.sol:185,228)
    return { kind: 'swap', ...base, addr1: (d.caller as string).toLowerCase(), addr2: (d.receiver as string).toLowerCase(), ptToMarket: -pt,
      syToMarket: -sy - (d.netSyToReserve as bigint), netPtOut: pt, netSyOut: sy, netSyFee: d.netSyFee as bigint, netSyToReserve: d.netSyToReserve as bigint, netLp: null };
  }
  if (t0 === PENDLE_EXTRA_EV.mint.hash) {
    const d = decodeLog('Mint', PENDLE_EVENTS.Mint, l);
    return { kind: 'mint', ...base, addr1: (d.receiver as string).toLowerCase(), addr2: null, ptToMarket: d.netPtUsed as bigint, syToMarket: d.netSyUsed as bigint, ...none, netLp: d.netLpMinted as bigint };
  }
  if (t0 === PENDLE_EXTRA_EV.burn.hash) {
    const d = decodeLog('Burn', PENDLE_EVENTS.Burn, l);
    return { kind: 'burn', ...base, addr1: (d.receiverSy as string).toLowerCase(), addr2: (d.receiverPt as string).toLowerCase(), ptToMarket: -(d.netPtOut as bigint), syToMarket: -(d.netSyOut as bigint), ...none, netLp: d.netLpBurned as bigint };
  }
  throw new Error(`pendle: not a Swap/Mint/Burn log (${t0})`);
}

/** Swap, Mint and Burn logs of a market in [fromBlock, toBlock], sorted by (block, logIndex). */
export async function pullPendleMarketLogs(c: RpcClient, market: string, fromBlock: number, toBlock: number): Promise<PendleMarketLog[]> {
  const logs = await getLogs(c, { address: market, topics: [[EV.pendleSwap.hash, PENDLE_EXTRA_EV.mint.hash, PENDLE_EXTRA_EV.burn.hash]], fromBlock, toBlock });
  return logs.filter((l) => !l.removed).map(decodePendleMarketLog);
}

export interface PendleMarketCreation { block: number; txHash: string; factory: string; pt: string; scalarRoot: bigint; initialAnchor: bigint; lnFeeRateRoot: bigint }

/** The factory's CreateNewMarket log for `market` in [fromBlock, toBlock]; null when absent. */
export async function findPendleMarketCreation(c: RpcClient, factory: string, market: string, fromBlock: number, toBlock: number): Promise<PendleMarketCreation | null> {
  const logs = await getLogs(c, { address: factory, topics: [PENDLE_EXTRA_EV.createNewMarket.hash, '0x' + market.toLowerCase().replace(/^0x/, '').padStart(64, '0')], fromBlock, toBlock });
  const l = logs[0];
  if (!l) return null;
  const d = decodeLog('CreateNewMarket', PENDLE_EVENTS.CreateNewMarket, l);
  return {
    block: hexToNumber(l.blockNumber), txHash: l.transactionHash.toLowerCase(), factory: l.address.toLowerCase(), pt: (d.PT as string).toLowerCase(),
    scalarRoot: d.scalarRoot as bigint, initialAnchor: d.initialAnchor as bigint, lnFeeRateRoot: d.lnFeeRateRoot as bigint,
  };
}

export interface ImpliedRateUpdate { block: number; ts: number; lnRateWad: bigint; impliedYield: number; logIndex: number }

/** UpdateImpliedRate history (spec :597 "Pendle UpdateImpliedRate history since market creation"). */
export async function pullPendleImpliedRateHistory(c: RpcClient, market: string, fromBlock: number, toBlock: number): Promise<ImpliedRateUpdate[]> {
  const logs = await getLogs(c, { address: market, topics: [EV.pendleUpdateImpliedRate.hash], fromBlock, toBlock });
  return logs.map((l) => {
    const d = decodeLog('UpdateImpliedRate', PENDLE_EVENTS.UpdateImpliedRate, l);
    const ln = d.lnLastImpliedRate as bigint;
    return { block: Number(BigInt(l.blockNumber)), ts: Number(d.timestamp as bigint), lnRateWad: ln, impliedYield: Math.expm1(Number(ln) / 1e18), logIndex: Number(BigInt(l.logIndex)) };
  });
}

export interface PendleSwap { block: number; txHash: string; logIndex: number; netPtOut: bigint; netSyOut: bigint; netSyFee: bigint; netSyToReserve: bigint }

/** Swap logs (the §6.2 validation replays every Swap: predicted netSyOut = observed). */
export async function pullPendleSwaps(c: RpcClient, market: string, fromBlock: number, toBlock: number): Promise<PendleSwap[]> {
  const logs = await getLogs(c, { address: market, topics: [EV.pendleSwap.hash], fromBlock, toBlock });
  return logs.map((l) => {
    const d = decodeLog('Swap', PENDLE_EVENTS.Swap, l);
    return {
      block: Number(BigInt(l.blockNumber)), txHash: l.transactionHash, logIndex: Number(BigInt(l.logIndex)),
      netPtOut: d.netPtOut as bigint, netSyOut: d.netSyOut as bigint, netSyFee: d.netSyFee as bigint, netSyToReserve: d.netSyToReserve as bigint,
    };
  });
}

/** WAD re-export for callers converting ln rates. */
export const LN_RATE_SCALE = WAD;
