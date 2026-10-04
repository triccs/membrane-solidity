// Seams between modules. Each module implements or consumes these; nothing else is shared.
// All money in USD floats at CDT = $1. All LTVs as fractions. Blocks/timestamps from the event path.

import type { Proxy, ReturnLeg, WindowClass, PolicyScenario, TmScenario, FillRule } from '../schema.ts';

/** One step of a block clock. The engine evaluates keeper calls only at these points. */
export interface Tick {
  block: number;
  ts: number;
  /** Membrane oracle price of ONE collateral unit, USD. */
  collateralPx: number;
  /** Market (spot) price of one collateral unit, USD, if known; used for sale proceeds and gap reporting. */
  marketPx: number | null;
  /** True when the Membrane oracle reports the asset unpriceable or unsafe (liquidation blocked). */
  unpriceable?: boolean;
}

export interface PricePath {
  id: string;
  ticks: Tick[];
  proxy: Proxy;
  proxyErrUsd?: number | null;
}

/** What one CuratorVault can deliver to one owner at one block (spec §4.2). Implemented by the venue layer. */
export interface RecallVenue {
  id: string;
  /** retrievableCdt(owner): the probe that caps the engine's ask (includes the 5% haircut unless probe_fixed). */
  probe(block: number, owner: string): number;
  /**
   * repayUserDebt(owner, ask): perform the draw. Returns what was delivered (CDT, net of any Transmuter fee) and
   * its parts. Must mutate the venue's state so later claimants in the same block see the reduced liquidity.
   * `reverted: true` models a call that reverted inside the venue (counts as a failure for ban purposes).
   */
  pull(block: number, owner: string, ask: number): RecallPull;
  /** Undo the last pull (used when the engine's call reverts: TimerActive, LiquidationRaisedLtv). */
  rollback(): void;
  /** Commit the last pull (call succeeded). */
  commit(): void;
}

export interface RecallPull {
  delivered: number;     // E_v, CDT written off
  fromBuffer: number;    // buf_v
  converted: number;     // conv_v, USDC converted
  transmuterFee: number; // f(u)·conv_v (0 on carry)
  strandedCdt: number;   // B7: DV CDT paid to a USDC vault and not credited
  reverted: boolean;     // carry: uncaught conversion failure
}

/** Sale of collateral by the sell wall / LiqQueue. Returns the realized discount fraction for a sale of size `usd`. */
export interface SaleModel {
  discount(block: number, usd: number): number;
}

/** Engine configuration for one Membrane cell (spec §3, §4). */
export interface MembraneConfig {
  windowClass: WindowClass;
  M: number;                // max LTV (liquidation line)
  gap: number;              // BORROW_LTV_GAP, 0.03
  w: number;                // delay buffer: 0, 0.04, 0.95
  delayS: number;           // 28800
  liqFee: number;           // 0.01 at deploy
  rampCap: number;          // 0.20
  stipendUsd: number;       // 20 at 5 gwei
  liqDebtMinimum: number;   // 2000 at deploy
  chunkGasMult: number;     // 50
  returnLeg: ReturnLeg;
  policy: PolicyScenario;
  tm: TmScenario;
  kFirstS: number;          // keeper latency, breach → first call
  kExpS: number;            // keeper latency, expiry → liquidating call
  banS: number;             // 86400 master, 43200 carry
}

export interface MembranePositionInit {
  owner: string;
  collateralUnits: number;
  debtUsd: number;
  deployedUsd: number;      // P
}

export type FillBound = Exclude<FillRule, 'contractual'>;
