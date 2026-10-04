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

import type { VenueStateRow } from '../../schema.ts';
import { decodeLog, type EventParam } from '../abi.ts';
import { getBlockTimestamps, getLogs, type RpcClient } from '../rpc.ts';
import { blankVenueStateRow, callMany, maybe, must, units, WAD } from './common.ts';
import { EV, FN } from './selectors.ts';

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
} as const;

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
