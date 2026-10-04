// Shared numeric helpers for the venue and incumbent models.
// Every protocol constant here is code-backed; each numeric-search tolerance is labeled as numerical, not a model choice.

/**
 * One year in seconds, as every cited protocol defines it:
 * Aave `MathUtils.SECONDS_PER_YEAR = 365 days` (aave-dao/aave-v3-origin@8305565ae3:src/contracts/protocol/libraries/math/MathUtils.sol:15);
 * Pendle `IMPLIED_RATE_TIME = 365 * DAY` (pendle-finance/pendle-core-v2-public@87685c89d0:contracts/core/Market/MarketMathCore.sol:44);
 * Morpho `ADJUSTMENT_SPEED = 50 ether / int256(365 days)` (morpho-org/morpho-blue-irm@b9a580635f:src/adaptive-curve-irm/libraries/ConstantsLib.sol:16).
 */
export const SECONDS_PER_YEAR = 365 * 86_400;

/** Numerical: relative tolerance of every bisection search in this package. Not a modeling assumption. */
export const SEARCH_REL_TOL = 1e-12;
/** Numerical: iteration cap of every bisection search. Not a modeling assumption. */
export const SEARCH_MAX_ITER = 400;

/**
 * Largest x in [lo, hi] with ok(x) true, for a predicate that is true on [lo, x*] and false above.
 * Precondition: ok(lo) is true. If ok(hi) is true, returns hi.
 */
export function bisectMax(ok: (x: number) => boolean, lo: number, hi: number): number {
  if (!ok(lo)) throw new Error(`bisectMax: predicate false at lo=${lo}`);
  if (ok(hi)) return hi;
  let a = lo;
  let b = hi;
  for (let k = 0; k < SEARCH_MAX_ITER; k++) {
    const m = a + (b - a) / 2;
    if (ok(m)) a = m; else b = m;
    if (b - a <= SEARCH_REL_TOL * Math.max(1, Math.abs(b))) break;
  }
  return a;
}

/** Smallest x in [lo, hi] with ok(x) true, for a predicate that is false below x* and true from x* on. Returns null if ok(hi) is false. */
export function bisectMin(ok: (x: number) => boolean, lo: number, hi: number): number | null {
  if (!ok(hi)) return null;
  if (ok(lo)) return lo;
  let a = lo;
  let b = hi;
  for (let k = 0; k < SEARCH_MAX_ITER; k++) {
    const m = a + (b - a) / 2;
    if (ok(m)) b = m; else a = m;
    if (b - a <= SEARCH_REL_TOL * Math.max(1, Math.abs(b))) break;
  }
  return b;
}

/**
 * How a protocol turns an APR into a growth factor over dt seconds.
 * - `linear`: 1 + x, x = apr·dt/yr. Aave supply index (`calculateLinearInterest`, MathUtils.sol:23-34).
 * - `aave_compounded`: 1 + x + x²/2 + x³/6. Aave variable-debt index (`calculateCompoundedInterest`, MathUtils.sol:79-84).
 * - `morpho_taylor`: 1 + x + x²/2 + x³/6. Morpho Blue `wTaylorCompounded` (morpho-org/morpho-blue@8e26ca6a8d:src/libraries/MathLib.sol:38-44),
 *   applied in `_accrueInterest` (src/Morpho.sol:489).
 * - `continuous`: e^x. Pendle's exchange rate e^{r·t} (MarketMathCore.sol:314-324).
 */
export type AccrualMethod = 'linear' | 'aave_compounded' | 'morpho_taylor' | 'continuous';

export function growthFactor(apr: number, dtS: number, method: AccrualMethod): number {
  if (dtS < 0) throw new Error(`growthFactor: negative dt ${dtS}`);
  const x = (apr * dtS) / SECONDS_PER_YEAR;
  switch (method) {
    case 'linear': return 1 + x;
    case 'aave_compounded':
    case 'morpho_taylor': return 1 + x + (x * x) / 2 + (x * x * x) / 6;
    case 'continuous': return Math.exp(x);
  }
}

/** Piecewise-constant rate path: `apr` is in force from `ts` until the next step's ts (previous-step rule). */
export interface RateStep { ts: number; apr: number }

/**
 * Grow `start` along a rate path from startTs to endTs, compounding at every step boundary (each step boundary stands for
 * a reserve update, which is when the protocols re-compound). Returns the end balance.
 * Throws if the path has no step at or before startTs (no silent default rate).
 */
export function growAlongPath(start: number, steps: RateStep[], startTs: number, endTs: number, method: AccrualMethod): number {
  if (endTs < startTs) throw new Error(`growAlongPath: endTs ${endTs} < startTs ${startTs}`);
  const sorted = [...steps].sort((a, b) => a.ts - b.ts);
  if (sorted.length === 0 || sorted[0].ts > startTs) throw new Error('growAlongPath: no rate step at or before startTs');
  let bal = start;
  for (let k = 0; k < sorted.length; k++) {
    const segStart = Math.max(sorted[k].ts, startTs);
    const segEnd = Math.min(k + 1 < sorted.length ? sorted[k + 1].ts : Infinity, endTs);
    if (segEnd <= segStart) continue;
    bal *= growthFactor(sorted[k].apr, segEnd - segStart, method);
  }
  return bal;
}

/** Rate in force at ts under the previous-step rule; null when no step is at or before ts. */
export function rateAt(steps: RateStep[], ts: number): number | null {
  let best: RateStep | null = null;
  for (const s of steps) if (s.ts <= ts && (best === null || s.ts >= best.ts)) best = s;
  return best === null ? null : best.apr;
}

/** Floor division for bigint (Solidity/Vyper uint semantics for non-negative operands). */
export function divDown(a: bigint, b: bigint): bigint {
  if (b === 0n) throw new Error('division by zero');
  if (a < 0n || b < 0n) throw new Error('divDown: negative operand');
  return a / b;
}

/** Ceil division for non-negative bigint (Morpho `mulDivUp` semantics). */
export function divUp(a: bigint, b: bigint): bigint {
  if (b === 0n) throw new Error('division by zero');
  if (a < 0n || b < 0n) throw new Error('divUp: negative operand');
  return (a + b - 1n) / b;
}

/** Decimal float to a fixed-point bigint with `decimals` places (rounded half away from zero at the last place). */
export function toFixed(x: number, decimals: number): bigint {
  if (!Number.isFinite(x) || x < 0) throw new Error(`toFixed: need a finite non-negative number, got ${x}`);
  if (x >= 1e21) throw new Error(`toFixed: ${x} is too large for Number.toFixed`);
  const [intPart, frac = ''] = x.toFixed(Math.min(decimals, 100)).split('.');
  const padded = (frac + '0'.repeat(decimals)).slice(0, decimals);
  return BigInt(intPart + padded);
}

/** Fixed-point bigint to a float. */
export function fromFixed(x: bigint, decimals: number): number {
  const neg = x < 0n;
  const a = neg ? -x : x;
  const s = a.toString().padStart(decimals + 1, '0');
  const v = Number(`${s.slice(0, s.length - decimals)}.${s.slice(s.length - decimals) || '0'}`);
  return neg ? -v : v;
}
