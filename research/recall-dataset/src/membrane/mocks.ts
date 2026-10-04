// Minimal RecallVenue / SaleModel doubles for tests and calibration runs. They model the Solidity test venues of
// test/Stream4/Stream4Fixture.t.sol (HonestVenue, PartialVenue :166-183, SilentVenue :197-202, RevertCallVenue
// :190-195), not a CuratorVault. Use CuratorVault (curatorVault.ts) for anything the dataset publishes.

import type { RecallPull, RecallVenue, SaleModel } from '../common/contracts.ts';

export interface FixedVenueInit {
  id: string;
  /** CDT the venue can deliver per owner (shared balance when `perOwner` is false). */
  balance: number;
  /** What `retrievableCdt` reports; null ⇒ the live balance. A value above the balance models a venue that
   *  reports liquidity it cannot deliver. */
  reported?: number | null;
  /** Per-call delivery cap (PartialVenue.perCallCap). */
  perCallCap?: number;
  /** Deliver 0 while reporting liquidity (SilentVenue). */
  silent?: boolean;
  /** Revert inside repayUserDebt (RevertCallVenue). */
  revert?: boolean;
  /** Revert inside the retrievableCdt view: probe() returns null (spec §3.4 view revert → ban). */
  viewRevert?: boolean;
}

/** A venue with a plain CDT balance; pull() is journaled so rollback()/commit() behave like a reverting tx. */
export class FixedVenue implements RecallVenue {
  readonly id: string;
  balance: number;
  reported: number | null;
  perCallCap: number;
  silent: boolean;
  revert: boolean;
  viewRevert: boolean;
  journal: number[];
  asks: number[];

  constructor(init: FixedVenueInit) {
    this.id = init.id;
    this.balance = init.balance;
    this.reported = init.reported ?? null;
    this.perCallCap = init.perCallCap ?? Infinity;
    this.silent = init.silent ?? false;
    this.revert = init.revert ?? false;
    this.viewRevert = init.viewRevert ?? false;
    this.journal = [];
    this.asks = [];
  }

  probe(_block: number, _owner: string): number | null {
    if (this.viewRevert) return null;
    return this.reported ?? this.balance;
  }

  pull(_block: number, _owner: string, ask: number): RecallPull {
    this.asks.push(ask);
    if (this.revert) return { delivered: 0, fromBuffer: 0, converted: 0, transmuterFee: 0, strandedCdt: 0, reverted: true };
    const d = this.silent ? 0 : Math.max(0, Math.min(ask, this.perCallCap, this.balance));
    this.balance -= d;
    this.journal.push(d);
    return { delivered: d, fromBuffer: d, converted: 0, transmuterFee: 0, strandedCdt: 0, reverted: false };
  }

  rollback(): void {
    for (const d of this.journal) this.balance += d;
    this.journal = [];
  }

  commit(): void {
    this.journal = [];
  }
}

/** A sale model with one discount at every size and block. */
export function constantSale(discount: number): SaleModel {
  return { discount: () => discount };
}
