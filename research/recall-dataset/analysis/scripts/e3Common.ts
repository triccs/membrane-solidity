// Shared pieces of the E3 mechanism analysis (analysis/e3-mechanism.md): the contracts and assets the analysis reads,
// the hourly tick grid (the E3 replay's own keeper ticks, src/replay/e3.ts loadE3Inputs), and the release's incumbent HF
// model for comparison. Everything here is computed from committed files only (data/chain/e3), so the live reader
// (e3ChainReads.ts) and the offline builder (buildE3Mechanism.ts) agree on what was read.

import { E3_ADDRESSES, E3_CHAIN_ANCHORS } from '../../src/sources/events.ts';
import { loadChainTable } from '../../src/sources/chain.ts';
import { legNavRatio } from '../../src/replay/e3.ts';
import type { E3Inputs, E3Subject } from '../../src/replay/e3.ts';

/** Aave v3 Core AaveOracle (data/chain/e3/provenance.json anchors labels: BASE_CURRENCY_UNIT() read at this address). */
export const AAVE_ORACLE = '0x54586be62e3c3580375ae3723c145253060ca0c2';
/** Aave v3 Core Pool (src/sources/events.ts E3_ADDRESSES.aavePool). */
export const AAVE_POOL = E3_ADDRESSES.aavePool.toLowerCase();
/** AaveOracle BASE_CURRENCY_UNIT = 1e8 (data/chain/e3/positions_start labels.prices). */
export const AAVE_BASE_DECIMALS = 8;

/**
 * Assets the analysis prices at every tick: the collateral and debt of the 214 pure USD loops (positions_start, pure
 * loops), the debt-side stables, and rsETH / WETH as the contrast (the exploited asset and its market).
 * The asset list asked for by the task (sUSDe, USDe, eUSDe, PT-sUSDE-7MAY2026, PT-USDe-27NOV2025, syrupUSDT, sDAI) is a
 * subset.
 */
export const E3_PRICE_SYMBOLS = [
  'USDC', 'USDT', 'USDe', 'sUSDe', 'eUSDe', 'PT-sUSDE-7MAY2026', 'PT-USDe-27NOV2025', 'PT-USDe-7MAY2026', 'PT-srUSDe-25JUN2026',
  'syrupUSDT', 'sDAI', 'PYUSD', 'USDtb', 'DAI', 'rsETH', 'WETH',
] as const;
export type E3PriceSymbol = (typeof E3_PRICE_SYMBOLS)[number];

/** Debt assets of the pure loops whose variable borrow index is read at every tick (Pool.getReserveNormalizedVariableDebt). */
export const E3_DEBT_SYMBOLS = ['USDC', 'USDT', 'USDe', 'USDtb', 'PYUSD'] as const;

export function reserveAddresses(): Map<string, string> {
  const rs = loadChainTable('e3', 'reserves_start');
  const m = new Map<string, string>();
  for (const r of rs) m.set(r.symbol, r.asset.toLowerCase());
  for (const s of E3_PRICE_SYMBOLS) if (!m.has(s)) throw new Error(`e3Common: no reserves_start row for ${s}`);
  return m;
}

/** The E3 keeper ticks (hourly, src/replay/e3.ts E3_TICK_STEP_S) as [block, ts]. */
export function tickGrid(inp: E3Inputs): { block: number; ts: number }[] {
  return inp.ticks.map((t) => ({ block: t.block, ts: t.ts }));
}

export const E3_START_BLOCK = E3_CHAIN_ANCHORS.exploit.block;
export const E3_END_BLOCK = E3_CHAIN_ANCHORS.end.block;

/**
 * The incumbent HF model of src/replay/e3.ts e3IncumbentRows (USD-family collateral moved by its NAV ratio and the USDT
 * oracle ratio; USDC/USDT debt by its oracle ratio and the observed borrow index; other debt flat), returning the
 * minimum over the ticks and where it happens. Reported beside the analysis's own HF paths, which price every leg with
 * the AaveOracle reads (e3Q1.ts).
 */
export function modeledMinHf(inp: E3Inputs, s: E3Subject): { hf: number; tick: number } {
  const at = (ts: readonly number[], v: readonly number[], t: number): number => {
    let lo = 0;
    let hi = ts.length - 1;
    if (t <= ts[0]!) return v[0]!;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (ts[mid]! <= t) lo = mid; else hi = mid - 1;
    }
    return v[lo]!;
  };
  const idx = (p: { ts: number[]; idx: number[]; rate: number[] }, t: number): number => {
    let lo = 0;
    let hi = p.ts.length - 1;
    if (t <= p.ts[0]!) return p.idx[0]!;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (p.ts[mid]! <= t) lo = mid; else hi = mid - 1;
    }
    return p.idx[lo]! * (1 + (p.rate[lo]! * (t - p.ts[lo]!)) / (365 * 86_400));
  };
  const usdt0 = at(inp.usdtOracle.ts, inp.usdtOracle.px, inp.startTs);
  const usdc0 = at(inp.usdcOracle.ts, inp.usdcOracle.px, inp.startTs);
  let best = { hf: Infinity, tick: 0 };
  inp.ticks.forEach((tk, i) => {
    const usdtR = at(inp.usdtOracle.ts, inp.usdtOracle.px, tk.ts) / usdt0;
    const usdcR = at(inp.usdcOracle.ts, inp.usdcOracle.px, tk.ts) / usdc0;
    let coll = 0;
    for (const b of s.basket) {
      const nav = legNavRatio(b, inp.marks, tk.ts);
      coll += b.usd * nav * (b.symbol === 'USDC' ? usdcR : usdtR);
    }
    const debt = s.usdcDebt * usdcR * (idx(inp.usdcBorrow, tk.ts) / idx(inp.usdcBorrow, inp.startTs))
      + s.usdtDebt * usdtR * (idx(inp.usdtBorrow, tk.ts) / idx(inp.usdtBorrow, inp.startTs)) + s.otherDebt;
    const hf = s.chain.health_factor * (coll / s.collateralUsd) / (debt / s.chain.debt_usd);
    if (hf < best.hf) best = { hf, tick: i };
  });
  return best;
}

/** Short, non-identifying label of a position key (the last 8 hex of its salted wallet hash). */
export function shortKey(key: string): string {
  return key.slice(-8);
}
