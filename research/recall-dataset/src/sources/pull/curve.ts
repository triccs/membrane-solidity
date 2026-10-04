// Curve depth puller (spec §6.2 "Cooldown asset" DEX leg and "DEX depth" rows :696-697; slippage grid §6.4 :735-743).
// CURVE = curvefi/stableswap-ng@911b5b45e4:contracts/main/CurveStableSwapNG.vy.
//   get_dy(i: int128, j: int128, dx: uint256) → dy at the current state, delegated to the factory's views contract
//   (:1700-1711; the views contract was not fetched, so fee treatment is the replay-validated quantity, spec §6.2 :696).
// Depth at slippage s = the largest dx (input units) whose average fill dy/dx is ≥ (1 − s) × reference, where the
// reference is the mid (dy/dx of a small probe) or a NAV mark. Found on a geometric grid, then bisected.

import type { VenueStateRow } from '../../schema.ts';
import type { RpcClient } from '../rpc.ts';
import { getBlockTimestamps } from '../rpc.ts';
import { blankVenueStateRow, callMany, maybe, must, units, type TypedResult } from './common.ts';
import { FN, type SigEntry } from './selectors.ts';

/**
 * Pool reads added for the E4 pull (CURVE = curvefi/stableswap-ng@911b5b45e4:contracts/main/CurveStableSwapNG.vy; recomputed
 * by test/sources.pull.e4.test.ts; request: move into selectors.ts). Units: fee and offpeg_fee_multiplier × 1e10 (:169-170);
 * stored_rates[i] = rate_multiplier[i] × oracle rate / 1e18 (:431-468; rate_multiplier = 10^(36 − decimals), :270); price
 * oracles are in rate-adjusted units (xp) of coin 0 per coin i+1 (:1313-1337,1427-1451).
 */
export const CURVE_EXTRA_FN = {
  coins: { sig: 'coins(uint256)', hash: '0xc6610657', source: 'CURVE/CurveStableSwapNG.vy:162' },
  nCoins: { sig: 'N_COINS()', hash: '0x29357750', source: 'CURVE/CurveStableSwapNG.vy:157' },
  A: { sig: 'A()', hash: '0xf446c1d0', source: 'CURVE/CurveStableSwapNG.vy:1775' },
  APrecise: { sig: 'A_precise()', hash: '0x76a2f0f0', source: 'CURVE/CurveStableSwapNG.vy:1781' },
  fee: { sig: 'fee()', hash: '0xddca3f43', source: 'CURVE/CurveStableSwapNG.vy:169' },
  offpegFeeMultiplier: { sig: 'offpeg_fee_multiplier()', hash: '0x8edfdd5f', source: 'CURVE/CurveStableSwapNG.vy:170' },
  storedRates: { sig: 'stored_rates()', hash: '0xfd0684b1', source: 'CURVE/CurveStableSwapNG.vy:1805' },
  getP: { sig: 'get_p(uint256)', hash: '0xec023862', source: 'CURVE/CurveStableSwapNG.vy:1427' },
  lastPrice: { sig: 'last_price(uint256)', hash: '0x3931ab52', source: 'CURVE/CurveStableSwapNG.vy:1415' },
  emaPrice: { sig: 'ema_price(uint256)', hash: '0x90d20837', source: 'CURVE/CurveStableSwapNG.vy:1421' },
  maExpTime: { sig: 'ma_exp_time()', hash: '0x1be913a5', source: 'CURVE/CurveStableSwapNG.vy:202' },
  virtualPrice: { sig: 'get_virtual_price()', hash: '0xbb7b8b80', source: 'CURVE/CurveStableSwapNG.vy:1740' },
} as const satisfies Record<string, SigEntry>;

export interface CurvePoolState {
  block: number;
  balances: bigint[];
  storedRates: bigint[];
  A: bigint; APrecise: bigint; fee: bigint; offpegFeeMultiplier: bigint; maExpTime: bigint;
  /** price_oracle(0), get_p(0), last_price(0), ema_price(0): coin 1 in rate-adjusted coin-0 units, 1e18. */
  priceOracle: bigint; getP: bigint | null; lastPrice: bigint | null; emaPrice: bigint | null;
  virtualPrice: bigint | null; lpSupply: bigint | null;
  /** get_dy(0, 1, probe0) and get_dy(1, 0, probe1), raw output units; null if it reverted. */
  dy01: bigint | null; dy10: bigint | null;
}

/** A two-coin NG pool's state at a block, one batch. probe0 / probe1 are raw input amounts for the two get_dy probes. */
export async function pullCurvePoolState(c: RpcClient, o: { pool: string; probe0: bigint; probe1: bigint }, block: number): Promise<CurvePoolState> {
  const P = o.pool;
  const calls = [
    { to: P, sig: FN.curveGetBalances.sig, returns: ['uint256[]'] },
    { to: P, sig: CURVE_EXTRA_FN.storedRates.sig, returns: ['uint256[]'] },
    { to: P, sig: CURVE_EXTRA_FN.A.sig, returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.APrecise.sig, returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.fee.sig, returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.offpegFeeMultiplier.sig, returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.maExpTime.sig, returns: ['uint256'] },
    { to: P, sig: FN.curvePriceOracle.sig, args: [0n], returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.getP.sig, args: [0n], returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.lastPrice.sig, args: [0n], returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.emaPrice.sig, args: [0n], returns: ['uint256'] },
    { to: P, sig: CURVE_EXTRA_FN.virtualPrice.sig, returns: ['uint256'] },
    { to: P, sig: FN.totalSupply.sig, returns: ['uint256'] },
    { to: P, sig: FN.curveGetDy.sig, args: [0n, 1n, o.probe0], returns: ['uint256'] },
    { to: P, sig: FN.curveGetDy.sig, args: [1n, 0n, o.probe1], returns: ['uint256'] },
  ];
  return decodeCurvePoolState(block, await callMany(c, calls, block));
}

export function decodeCurvePoolState(block: number, r: readonly TypedResult[]): CurvePoolState {
  const one = (k: number, what: string) => must(r[k]!, what)[0] as bigint;
  const opt = (k: number) => (maybe(r[k]!)?.[0] as bigint | undefined) ?? null;
  return {
    block, balances: must(r[0]!, 'get_balances()')[0] as bigint[], storedRates: must(r[1]!, 'stored_rates()')[0] as bigint[],
    A: one(2, 'A()'), APrecise: one(3, 'A_precise()'), fee: one(4, 'fee()'), offpegFeeMultiplier: one(5, 'offpeg_fee_multiplier()'),
    maExpTime: one(6, 'ma_exp_time()'), priceOracle: one(7, 'price_oracle(0)'), getP: opt(8), lastPrice: opt(9), emaPrice: opt(10),
    virtualPrice: opt(11), lpSupply: opt(12), dy01: opt(13), dy10: opt(14),
  };
}

/** Spec §6.4 :737: report 10, 50 and 200 bps. */
export const SLIPPAGE_GRID_BPS: readonly number[] = [10, 50, 200];

export interface CurveDepthOptions {
  pool: string;
  i: number;
  j: number;
  decimalsIn: number;
  decimalsOut: number;
  venueId: string;
  /** USD per output token (default 1: ASSUMPTION, USD stable out; labeled). */
  outUsd?: number;
  /** USD per input token for the depth amount (default 1: ASSUMPTION; labeled). */
  inUsd?: number;
  /** Probe size for the mid, input units (default 1). */
  probeUnits?: number;
  /** Geometric grid of input sizes, input units (default 1e3 … 1e8, ×2). */
  grid?: number[];
  slippageBps?: readonly number[];
  /** 'nav' uses navOutPerIn as the reference (e.g. par = 1); default 'mid'. */
  slippageRef?: 'mid' | 'nav';
  navOutPerIn?: number;
  /** Bisection steps between the last passing and first failing grid size. */
  refineSteps?: number;
}

export function defaultGrid(): number[] {
  const g: number[] = [];
  for (let x = 1_000; x <= 100_000_000; x *= 2) g.push(x);
  return g;
}

function rawOf(unitsIn: number, decimals: number): bigint {
  // exact for integers and for 6-dp fractions; sizes here are integers or probe fractions
  const [w, f = ''] = unitsIn.toFixed(Math.min(decimals, 12)).split('.');
  return BigInt(w!) * 10n ** BigInt(decimals) + BigInt((f + '0'.repeat(decimals)).slice(0, decimals) || '0');
}

export interface CurveDepthResult {
  row: VenueStateRow;
  midOutPerIn: number;
  reference: number;
  /** slippage_bps → max input size (input units) that stays within it; 0 if even the smallest grid size fails. */
  depthUnits: Record<string, number>;
  probes: { dxUnits: number; dyUnits: number; avgOutPerIn: number }[];
  labels: string[];
}

export async function pullCurveDepth(c: RpcClient, o: CurveDepthOptions, block: number, ts?: number): Promise<CurveDepthResult> {
  const probe = o.probeUnits ?? 1;
  const grid = o.grid ?? defaultGrid();
  const bpsList = o.slippageBps ?? SLIPPAGE_GRID_BPS;
  const refine = o.refineSteps ?? 6;
  const dyOf = async (dxs: number[]): Promise<number[]> => {
    const res = await callMany(c, dxs.map((dx) => ({ to: o.pool, sig: FN.curveGetDy.sig, args: [BigInt(o.i), BigInt(o.j), rawOf(dx, o.decimalsIn)], returns: ['uint256'] })), block);
    return res.map((r, k) => units(must(r, `get_dy(${dxs[k]})`)[0] as bigint, o.decimalsOut));
  };
  const [dyProbe, ...dyGrid] = await dyOf([probe, ...grid]);
  const mid = dyProbe! / probe;
  const reference = o.slippageRef === 'nav' ? (o.navOutPerIn ?? (() => { throw new Error('curve: navOutPerIn required for slippageRef nav'); })()) : mid;
  const probes = grid.map((dx, k) => ({ dxUnits: dx, dyUnits: dyGrid[k]!, avgOutPerIn: dyGrid[k]! / dx }));
  const ok = (avg: number, bps: number) => avg >= reference * (1 - bps / 10_000);
  const depthUnits: Record<string, number> = {};
  for (const bps of bpsList) {
    let lo = 0;
    let hi: number | null = null;
    for (const p of probes) {
      if (ok(p.avgOutPerIn, bps)) lo = p.dxUnits; else { hi = p.dxUnits; break; }
    }
    if (hi !== null && lo > 0) {
      for (let s = 0; s < refine; s++) {
        const m = Math.floor((lo + hi) / 2);
        if (m <= lo || m >= hi) break;
        const [dy] = await dyOf([m]);
        if (ok(dy! / m, bps)) lo = m; else hi = m;
      }
    }
    depthUnits[String(bps)] = lo;
  }
  const blockTs = ts ?? (await getBlockTimestamps(c, [block])).get(block)!;
  const outUsd = o.outUsd ?? 1;
  const inUsd = o.inUsd ?? 1;
  const row = blankVenueStateRow(o.venueId, block, blockTs);
  row.depth_curve = Object.fromEntries(Object.entries(depthUnits).map(([k, v]) => [k, v * inUsd]));
  row.mid_px_usd = mid * outUsd;
  row.nav_px_usd = o.navOutPerIn !== undefined ? o.navOutPerIn * outUsd : null;
  const labels = [`curve ${o.pool} get_dy(${o.i}->${o.j}) at block ${block}`, `slippage_ref ${o.slippageRef ?? 'mid'}`,
    'depth is a grid lower bound refined by bisection'];
  if (o.outUsd === undefined) labels.push('assumption outUsd=1');
  if (o.inUsd === undefined) labels.push('assumption inUsd=1');
  return { row, midOutPerIn: mid, reference, depthUnits, probes, labels };
}
