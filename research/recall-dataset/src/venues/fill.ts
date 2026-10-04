// Fill rule at an external venue (spec §6.3): what a DV's withdrawal request r_q(b) gets from a pool that other
// withdrawers and borrowers drain in the same block. There is no on-chain queue at Aave, Morpho or a DEX, so the spec runs
// three bounds, each its own cell (`fill_rule`):
//   front:    m(b) = min(r, Λ_start(b))
//   prorata:  m(b) = min(r, V(b)·r/(r + Q(b)))
//   back:     m(b) = min(r, Λ_end(b))
// Λ_start, Λ_end: observed available liquidity at the start / end of b, minus Membrane's earlier pulls.
// V(b) = Λ_start(b) + inflows in b. Q(b) = observed Withdraw + Borrow amounts in b plus displaced demand (the part of
// each observed Withdraw or Borrow the bound left unfilled, carried to b+1).
//
// Ledger used here (equal to the spec formulas whenever no observed flow is displaced):
//   X(b)  = counterfactual − observed liquidity at the start of b. X(b+1) = X(b) + O(b) − M(b) − S(b), where O is the
//           observed outflow, M Membrane's fill and S the others' fill (observed + carried demand).
//   Λc_start(b) = Λ_obs_start(b) + X(b);  V = Λc_start + inflows;  Q = O(b) + carry(b).
//   Others are served S = min(Q, V − M) under every bound (under `back` they are served first, so S = min(Q, V)).
//   An unfilled observed outflow leaves its liquidity in the pool (it reverted) and re-queues at b+1 as carried demand.
// Several Membrane requests in one block (keeper calls in order, first-come inside Membrane, spec §6.3) share the block
// aggregate A(R): request k gets min(r_k, A(R_k) − M_{k−1}), R_k = Σ_{j≤k} r_j. A is increasing in R, so earlier fills
// never change when a later request arrives, and the block total equals A(R_total).

import type { FillBound } from '../common/contracts.ts';

/** Observed flows of one venue in one block, from the venue's flow rebuild (aave.ts, morpho.ts). */
export interface BlockFlows {
  block: number;
  /** Observed withdrawable liquidity at block start (Aave: virtualUnderlyingBalance; Morpho: totalSupply − totalBorrow). */
  startLiquidity: number;
  /** Supplies, repays, liquidation repays and flash-loan premiums in the block. */
  inflows: number;
  /** Withdrawals in the block (including collateral a liquidator withdrew as underlying). */
  withdraws: number;
  /** Borrows in the block. */
  borrows: number;
  /** Observed end liquidity. If given, it must equal start + inflows − withdraws − borrows within FLOW_CONSISTENCY_REL_TOL. */
  endLiquidity?: number;
  /** Withdrawals are blocked in this block (Aave `validateWithdraw` → ReservePaused). */
  paused?: boolean;
}

/** Numerical: relative tolerance for the start + in − out = end check on loader rows. Not a modeling assumption. */
export const FLOW_CONSISTENCY_REL_TOL = 1e-9;

export interface FillResult {
  block: number;
  rule: FillBound;
  requested: number;
  /** venueLiquid_q(b) for §4.2: what this request withdrew. */
  filled: number;
  /** Membrane's aggregate request and fill in this block so far (this request included). */
  blockRequested: number;
  blockFilled: number;
  /** Counterfactual Λ_start, V and Q of the block when this request was served. */
  lambdaStart: number;
  v: number;
  q: number;
  /** The block had no loader row: observed state forward-filled from the last row before it. */
  forwardFilled: boolean;
}

export interface FillBlockRow {
  block: number;
  /** Inserted at lastBlock+1 only to serve carried (displaced) demand; no observed flows. */
  carryOnly: boolean;
  forwardFilled: boolean;
  observedStart: number;
  lambdaStart: number;
  /** Λc_start was negative (loader rows disagree between blocks) and was clamped to 0 for the fill. Reported, not hidden. */
  clampedNegativeStart: boolean;
  inflows: number;
  observedOutflow: number;
  carryIn: number;
  q: number;
  v: number;
  membraneRequested: number;
  membraneFilled: number;
  othersServed: number;
  displacedOut: number;
  /** Counterfactual end liquidity, Λc_end. Under `back` this is what the spec calls Λ_end after Membrane's own pull. */
  lambdaEnd: number;
  offsetEnd: number;
  paused: boolean;
}

export interface Fill {
  readonly rule: FillBound;
  /** Serve one Membrane request at `block`. Blocks must be non-decreasing across calls. */
  request(block: number, usd: number): FillResult;
  /** Close the open block, process every remaining loader row, and return all block rows. */
  finish(): FillBlockRow[];
  /** Rows closed so far. */
  rows(): FillBlockRow[];
  /** Displaced demand still outstanding (carried into the next block). */
  displaced(): number;
  /** Current counterfactual − observed liquidity offset X. */
  offset(): number;
  /**
   * An independent copy of this fill's state (same loader rows, same committed requests). Use it to ask what a request
   * WOULD fill without committing it: `f.clone().request(b, usd).filled`. The copy does not carry the closed block rows
   * (rows() starts empty) unless `withRows` is true.
   */
  clone(withRows?: boolean): Fill;
  /**
   * Process every block strictly before `block` with no Membrane request (closing the open block first when `block` is
   * later), so a following `request(block, …)` fills exactly as it would without this call. A no-op when `block` is not
   * after the open block or the last closed block. Lets a caller advance a scratch clone once and reuse it for many
   * what-if requests at later blocks instead of replaying the loader rows per request.
   */
  advanceTo(block: number): void;
}

interface OpenBlock {
  block: number;
  carryOnly: boolean;
  forwardFilled: boolean;
  observedStart: number;
  lambdaStart: number;
  clamped: boolean;
  inflows: number;
  observedOutflow: number;
  carryIn: number;
  q: number;
  v: number;
  r: number;
  m: number;
  paused: boolean;
}

function validateFlows(flows: BlockFlows[]): BlockFlows[] {
  const sorted = [...flows].sort((a, b) => a.block - b.block);
  for (let k = 0; k < sorted.length; k++) {
    const f = sorted[k];
    if (k > 0 && sorted[k - 1].block === f.block) throw new Error(`fill: duplicate loader row for block ${f.block}`);
    for (const key of ['startLiquidity', 'inflows', 'withdraws', 'borrows'] as const) {
      if (!Number.isFinite(f[key]) || f[key] < 0) throw new Error(`fill: block ${f.block} ${key} must be finite and >= 0, got ${f[key]}`);
    }
    if (f.endLiquidity !== undefined) {
      const implied = f.startLiquidity + f.inflows - f.withdraws - f.borrows;
      const tol = FLOW_CONSISTENCY_REL_TOL * Math.max(1, Math.abs(f.startLiquidity), Math.abs(f.endLiquidity));
      if (Math.abs(implied - f.endLiquidity) > tol) {
        throw new Error(`fill: block ${f.block} start + in − out = ${implied} but endLiquidity = ${f.endLiquidity}`);
      }
    }
    if (f.paused && (f.withdraws > 0 || f.borrows > 0)) {
      throw new Error(`fill: block ${f.block} is paused but has observed outflows (they would have reverted)`);
    }
  }
  return sorted;
}

function aggregate(rule: FillBound, ob: OpenBlock, r: number): number {
  if (ob.paused || r <= 0) return 0;
  switch (rule) {
    case 'front': return Math.min(r, ob.lambdaStart);
    case 'prorata': return r + ob.q === 0 ? 0 : Math.min(r, (ob.v * r) / (r + ob.q));
    case 'back': return Math.min(r, ob.v - Math.min(ob.q, ob.v));
  }
}

/** Mutable state of one fill (copied by clone()). */
interface FillState {
  next: number;                 // index of the next unprocessed loader row
  lastObservedEnd: number | null;
  lastClosed: number | null;
  lastWasCarryOnly: boolean;
  X: number;                    // counterfactual − observed offset
  carry: number;                // displaced demand outstanding
  open: OpenBlock | null;
  out: FillBlockRow[];
}

/** Build a stateful fill for one venue under one bound. */
export function createFill(rule: FillBound, flows: BlockFlows[]): Fill {
  const rowsIn = validateFlows(flows);
  return makeFill(rule, rowsIn, {
    next: 0, lastObservedEnd: null, lastClosed: null, lastWasCarryOnly: false, X: 0, carry: 0, open: null, out: [],
  });
}

function makeFill(rule: FillBound, rowsIn: readonly BlockFlows[], st: FillState): Fill {
  let next = st.next;
  let lastObservedEnd = st.lastObservedEnd;
  let lastClosed = st.lastClosed;
  let lastWasCarryOnly = st.lastWasCarryOnly;
  let X = st.X;
  let carry = st.carry;
  let open: OpenBlock | null = st.open === null ? null : { ...st.open };
  const out: FillBlockRow[] = st.out;

  function makeOpen(block: number, carryOnly: boolean): OpenBlock {
    let observedStart: number;
    let inflows = 0;
    let observedOutflow = 0;
    let paused = false;
    let forwardFilled = false;
    const row = next < rowsIn.length && rowsIn[next].block === block ? rowsIn[next] : null;
    if (row !== null) {
      next++;
      observedStart = row.startLiquidity;
      inflows = row.inflows;
      observedOutflow = row.withdraws + row.borrows;
      paused = row.paused === true;
      lastObservedEnd = row.startLiquidity + row.inflows - row.withdraws - row.borrows;
    } else {
      if (lastObservedEnd === null) throw new Error(`fill: no loader row at or before block ${block}`);
      observedStart = lastObservedEnd;
      forwardFilled = !carryOnly;
    }
    let lambdaStart = observedStart + X;
    const clamped = lambdaStart < 0;
    if (clamped) lambdaStart = 0;
    const q = observedOutflow + carry;
    return {
      block, carryOnly, forwardFilled, observedStart, lambdaStart, clamped, inflows, observedOutflow,
      carryIn: carry, q, v: lambdaStart + inflows, r: 0, m: 0, paused,
    };
  }

  function close(ob: OpenBlock): void {
    const served = ob.paused ? 0 : Math.min(ob.q, ob.v - ob.m);
    const displacedOut = ob.q - served;
    X = X + ob.observedOutflow - ob.m - served;
    carry = displacedOut;
    lastClosed = ob.block;
    lastWasCarryOnly = ob.carryOnly;
    out.push({
      block: ob.block, carryOnly: ob.carryOnly, forwardFilled: ob.forwardFilled, observedStart: ob.observedStart,
      lambdaStart: ob.lambdaStart, clampedNegativeStart: ob.clamped, inflows: ob.inflows,
      observedOutflow: ob.observedOutflow, carryIn: ob.carryIn, q: ob.q, v: ob.v, membraneRequested: ob.r,
      membraneFilled: ob.m, othersServed: served, displacedOut, lambdaEnd: ob.v - ob.m - served, offsetEnd: X,
      paused: ob.paused,
    });
  }

  /** Process every block strictly before `until` (loader rows and carry-only blocks) with no Membrane request. */
  function advanceBefore(until: number): void {
    for (;;) {
      const nextRow = next < rowsIn.length ? rowsIn[next].block : Infinity;
      const carryBlock = carry > 0 && lastClosed !== null && !lastWasCarryOnly ? lastClosed + 1 : Infinity;
      const b = Math.min(nextRow, carryBlock);
      if (!(b < until)) return;
      close(makeOpen(b, b !== nextRow));
    }
  }

  return {
    rule,
    request(block: number, usd: number): FillResult {
      if (!Number.isFinite(usd) || usd < 0) throw new Error(`fill: request must be finite and >= 0, got ${usd}`);
      if (open !== null && block < open.block) throw new Error(`fill: request at block ${block} after block ${open.block}`);
      if (open === null && lastClosed !== null && block <= lastClosed) {
        throw new Error(`fill: request at block ${block} but block ${lastClosed} is already closed`);
      }
      if (open !== null && block > open.block) { close(open); open = null; }
      if (open === null) {
        advanceBefore(block);
        open = makeOpen(block, false);
      }
      const ob: OpenBlock = open;
      const before = ob.m;
      ob.r += usd;
      const target = aggregate(rule, ob, ob.r);
      const filled = Math.max(0, Math.min(usd, target - before));
      ob.m = before + filled;
      return {
        block, rule, requested: usd, filled, blockRequested: ob.r, blockFilled: ob.m, lambdaStart: ob.lambdaStart,
        v: ob.v, q: ob.q, forwardFilled: ob.forwardFilled,
      };
    },
    finish(): FillBlockRow[] {
      if (open !== null) { close(open); open = null; }
      advanceBefore(Infinity);
      return [...out];
    },
    rows(): FillBlockRow[] { return [...out]; },
    displaced(): number { return carry; },
    offset(): number { return X; },
    advanceTo(block: number): void {
      if (open !== null) {
        if (!(block > open.block)) return;
        close(open);
        open = null;
      }
      if (lastClosed !== null && block <= lastClosed) return;
      advanceBefore(block);
    },
    clone(withRows = false): Fill {
      return makeFill(rule, rowsIn, {
        next, lastObservedEnd, lastClosed, lastWasCarryOnly, X, carry, open: open === null ? null : { ...open },
        out: withRows ? [...out] : [],
      });
    },
  };
}

/** Convenience: serve a list of requests (in keeper-call order) and return each fill. */
export function fillRequests(rule: FillBound, flows: BlockFlows[], requests: { block: number; usd: number }[]): FillResult[] {
  const f = createFill(rule, flows);
  const res = requests.map((r) => f.request(r.block, r.usd));
  f.finish();
  return res;
}
