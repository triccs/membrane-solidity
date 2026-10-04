// Curve depth puller (spec §6.2 "Cooldown asset" DEX leg and "DEX depth" rows :696-697; slippage grid §6.4 :735-743).
// CURVE = curvefi/stableswap-ng@911b5b45e4:contracts/main/CurveStableSwapNG.vy.
//   get_dy(i: int128, j: int128, dx: uint256) → dy at the current state, delegated to the factory's views contract
//   (:1700-1711; the views contract was not fetched, so fee treatment is the replay-validated quantity, spec §6.2 :696).
// Depth at slippage s = the largest dx (input units) whose average fill dy/dx is ≥ (1 − s) × reference, where the
// reference is the mid (dy/dx of a small probe) or a NAV mark. Found on a geometric grid, then bisected.

import type { VenueStateRow } from '../../schema.ts';
import type { RpcClient } from '../rpc.ts';
import { getBlockTimestamps } from '../rpc.ts';
import { blankVenueStateRow, callMany, must, units } from './common.ts';
import { FN } from './selectors.ts';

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
