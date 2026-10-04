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

/**
 * What one CuratorVault can deliver to one owner at one block (spec §4.2). Implemented by the venue layer.
 *
 * Transaction semantics: every pull() between two commit()/rollback() calls belongs to one keeper call (one
 * transaction). rollback() undoes EVERY pull since the last commit() or rollback(), newest first; commit() makes
 * every such pull permanent. The engine calls exactly one of them on each venue it touched, once per call.
 */
export interface RecallVenue {
  id: string;
  /**
   * retrievableCdt(owner): the probe that caps the engine's ask (includes the 5% haircut unless probe_fixed).
   * Return null when the view itself reverts or runs out of its gas stipend: the engine then bans the venue (spec §3.4
   * "View or call reverts": master removes the position's pointer and bans the vault for 1 day). 0 means honestly
   * illiquid: skipped, no ban.
   */
  probe(block: number, owner: string): number | null;
  /**
   * repayUserDebt(owner, ask): perform the draw. Returns what was delivered (CDT, net of any Transmuter fee) and
   * its parts. Must mutate the venue's state so later claimants in the same block see the reduced liquidity.
   * `reverted: true` models a call that reverted inside the venue (counts as a failure for ban purposes).
   */
  pull(block: number, owner: string, ask: number): RecallPull;
  /** Undo every pull since the last commit()/rollback() (the engine's call reverted: TimerActive,
   *  LiquidationRaisedLtv; or a dry run). */
  rollback(): void;
  /** Make every pull since the last commit()/rollback() permanent (the engine's call succeeded). */
  commit(): void;
  /** Optional: the modeling assumptions this venue's outputs rest on, as labels (e.g. CuratorVault's probe gas bound,
   *  Transmuter scenario). The episode runner adds them, prefixed `<venue id>:`, to every result's labels. */
  assumptionLabels?(): string[];
}

export interface RecallPull {
  delivered: number;     // E_v, CDT written off
  fromBuffer: number;    // buf_v
  converted: number;     // conv_v, USDC converted
  transmuterFee: number; // f(u)·conv_v (0 on carry)
  strandedCdt: number;   // B7: DV CDT paid to a USDC vault and not credited
  reverted: boolean;     // carry: uncaught conversion failure
}

/**
 * Sale of collateral by the sell wall / LiqQueue. Returns the realized discount fraction for a sale of size `usd`, or
 * null when the sell wall cannot fill it at that block (e.g. an AMM at its proportion cap refuses the swap): the CDP
 * calls the router with no try/catch (master Cdp.sellCollateralViaWall → ISellWallRouter.sellToCdt, Cdp.sol:5321), so
 * the whole liquidation call reverts and its recall rolls back.
 */
export interface SaleModel {
  discount(block: number, usd: number): number | null;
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
  /** Venue-ban duration, seconds (spec §3.4): 86,400 on every line (master's 1-day ban, carry lines included);
   *  43,200 under the carry_ban_12h sensitivity. */
  banS: number;
  /**
   * What a ban does besides the global bannedUntil (spec §3.4):
   *  - 'master': the position's pointer is removed (swap-and-pop) with its coverage stamp, and bannedUntil is
   *    overwritten with now + banS (master Cdp.markVenueLiquidationFailed, Cdp.sol:3510-3538). Every line by default.
   *  - 'carry': pointer and coverage kept; bannedUntil = max(current, now + banS) (carry Cdp.sol:3335-3344 @
   *    236cdf97). Only under policy carry_ban_12h.
   */
  banRule: 'master' | 'carry';
}

export interface MembranePositionInit {
  owner: string;
  collateralUnits: number;
  debtUsd: number;
  deployedUsd: number;      // P
}

export type FillBound = Exclude<FillRule, 'contractual'>;
