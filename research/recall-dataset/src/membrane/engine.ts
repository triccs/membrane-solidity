// Membrane liquidation engine: one keeper call `Cdp.liquidate` → `LiquidationEngine.liquidate` (spec §3.2,
// §3.4, §3.5, §4.2, §4.3, §8.2). master @ 32056e97 unless marked carry.
//
// Call shape (one transaction; any revert rolls back the recall, the bans and the pointer removals):
//   Cdp gate      raw D/C > M at the Membrane oracle, prices safe            (Cdp.sol:2256-2352; CdpInternal.sol:323-330)
//   Step 1.5      recall up to the full debt across deployedTo[]              (LiquidationEngine.sol:1320, :1364-1520)
//                 (policy recall_to_B, owner direction 2026-10-05, not built: up to D − B·C, RECALL_TO_B_SIZING)
//   Step 2        recall-only cure lane / TimerActive / classify / arm         (:1536-1763)
//   Step 9        keeper ramp + stipend + liqFee on min(repay target, C)      (:1782-1955)
//   Steps 3-5     sell wall for repay target − recall (LiqQueue bids = 0 pre-launch, spec §3.5)  (:2150-2320)
//   Cdp STEP 4.5  full close when collateral ≤ dust (bad debt = residual debt) (Cdp.sol:2421-2455; LE :1158)
//   Cdp STEP 6    monotone check: revert if post D/C > pre D/C                (Cdp.sol:2474-2500)
//
// Simplifications (modeling choices): one collateral asset per position; CDT = $1 so the engine's
// credit-price-scaled LTV equals raw D/C; LiqQueue bids = 0 (all of X goes to the sell wall, spec §3.5);
// no gas metering (VENUE_*_GAS skips never fire); no protocol freeze / USDC blacklist lanes.

import type { MembraneConfig, MembranePositionInit, RecallPull, RecallVenue, SaleModel, Tick } from '../common/contracts.ts';
import type { PolicyScenario } from '../schema.ts';
import {
  CARRY_ENGINE_LANES, FEE_CAP_CALLER_RATE, MIN_DELIVERY_USD, RESIDUAL_DUST_USD, commitsPartialRecall, effectiveDebtMinimum, effectiveGap,
  immediateThreshold, isInstantMode, validateConfig,
} from './params.ts';

// ---------------------------------------------------------------------------------------------------------
// Named numeric tolerances and policy assumptions
// ---------------------------------------------------------------------------------------------------------

/**
 * Relative float tolerance for the two equality-sensitive comparisons: "L′ ≤ M" (the cure test) and the
 * monotone check. The contracts compare 1e18-scaled integers with floor rounding; a float replay must not flip
 * an exact boundary (e.g. a recall of exactly R_cure) on 1e-16 noise. Not a protocol parameter.
 */
export const LTV_REL_EPS = 1e-12;

/**
 * Policy `recall_to_cure` (counterfactual, spec §8.2): the recall is sized so the position lands at M AFTER the
 * recall-only lane's fees (keeper ramp at the pre-recall LTV, stipend, liqFee), not at a bare R_cure. A bare
 * R_cure leaves the position above M once the fee leaves collateral, and the next call re-breaches for a stipend
 * forever. MODELING ASSUMPTION; outputs carry the label.
 *
 * Two consequences the outputs must state (MANIFEST shared_schema_gaps): (1) spec §8.2 sizes recall_to_cure to R_cure;
 * this E* is larger, so it is NOT the smallest ask that cures at the call (the cure test is on L′ before the fees,
 * LiquidationEngine.sol:1623, so a bare R_cure recall cures whenever the monotone check passes); it is the smallest ask
 * that lands at or below M after the cure-lane fees. (2) E* is a CDT amount before the Transmuter fee: on carry the
 * conversion is fee-free and the position lands at M; on master the vault delivers about (1 − f(u))·E* of converted USDC,
 * so the cure lands just above M and the next call (a few dollars of ask against the stipend) can revert LiquidationRaisedLtv.
 */
export const RECALL_TO_CURE_SIZING = 'cure_after_fees' as const;

/**
 * Policy `recall_to_B`: the owner's direction of 2026-10-05 (spec OQ-18, §8.2 "Recall sizing"), NOT BUILT. Verbatim:
 * "The engine needs to only ask for what needs to be liquidated, not full debt." and "I should ask for the liquidation
 * amount which is current LTV down to borrowable LTV." Master today asks every venue for min(retrievable, D − repaid)
 * because Step 1.5 runs with `p.repayTarget = td` (the full debt, LiquidationEngine.sol:1314-1320, :1451-1454); Step 2
 * narrows the target to `_getRepayQuantities` (L down to B) only afterwards (:1748-1761, :2700-2737).
 *
 * The modeled change replaces only that Step 1.5 target: ask_v = min(retrievable_v, T_B − repaid) with
 * T_B = max(0, D − B·C) at the call's PRE-recall state (D, C at the Membrane oracle, B = M − 3pp). A recall leaves C
 * in place, so landing at B needs D − B·C = D(L − B)/L; a sale needs D(L − B)/(L(1 − B)) because it removes collateral
 * as it repays. Everything after Step 1.5 is master's: the recall-only cure lane when L′ ≤ M (always, once T_B is
 * delivered, because B < M), its fee base min(R_liq, E) (:1653-1654), the TimerActive rollback, the sale lane sized by
 * master's rule on the post-recall state, the monotone check.
 *
 * `pre_fee_no_dmin`: T_B adds neither the call's keeper / protocol fees nor the Transmuter fee (OQ-18 (a) is open; it
 * matches master's sale target, which ignores fees, :2700-2702), and the dMin floor is not applied to the ask (OQ-18 (b)
 * is open). A labeled modeling choice, not a ruling. Consequence: the cure test is on L′ = (D − E)/C before the fees
 * (:1623) and Step 9 then takes the fees from collateral (:1922-1931), so a delivered T_B lands at B·C/(C − fees): about
 * B on a large position, above M once fees > C(M − B)/M (with the stipend alone, C < M·stipend/(M − B): $587 at
 * M = 0.88). Such a cure still commits while fees ≤ C(L − B)/L (Cdp.sol:2494-2499), so the position stays liquidatable
 * at the same price and is called again until a call reverts LiquidationRaisedLtv.
 */
export const RECALL_TO_B_SIZING = 'pre_fee_no_dmin' as const;
/** Label on every recall_to_B output: the scenario is the owner's direction, never today's Membrane behaviour (spec §14). */
export const RECALL_TO_B_STATUS = 'owner_direction_2026-10-05_not_built' as const;

/** The recall_to_B ask target T_B = max(0, D − B·C) at the pre-recall state (RECALL_TO_B_SIZING). */
export function recallToBTarget(D: number, C: number, B: number): number {
  return Math.max(0, D - B * C);
}

/**
 * Sale price when a tick has no market price: the sell wall is priced at the Membrane oracle. Outputs carry the
 * label `sale_px_oracle_fallback`. MODELING ASSUMPTION.
 */
export const SALE_PX_FALLBACK = 'oracle' as const;

/**
 * Policies whose keeper-call lanes are exactly `baseline`'s: they act outside one keeper call (borrow limits, listing
 * class, venue-layer counterfactuals), inside the venue (`probe_fixed`), or through the config's ban rule
 * (`carry_ban_12h`: MembraneConfig.banS / banRule, set by makeConfig).
 */
export const ENGINE_BASELINE_POLICIES: readonly PolicyScenario[] = [
  'baseline', 'probe_fixed', 'borrow_limit_at_B', 'delayed_usd_segment', 'bonded_spread_floor', 'carry_ban_12h',
  'susde_dv_fixed',
];

// ---------------------------------------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------------------------------------

export interface MembraneEngineState {
  owner: string;
  collateralUnits: number;
  debtUsd: number;
  /** Position's deployedTo[] (venue ids, in recall order). master removes a banned venue's pointer. */
  deployedTo: string[];
  /** Delay timer start (seconds), null when no timer is armed. */
  timerStartTs: number | null;
  /**
   * GLOBAL venue ban book: venue id → bannedUntil (seconds). Share ONE Map across every position whose
   * deployedTo holds the same venues: a ban applies to every position (Cdp.sol:3534-3536).
   */
  bans: Map<string, number>;
  /** True after a full close (position wiped). */
  closed: boolean;
}

/** `partial_recall`: a TimerActive-lane call whose recall commits under commit_partial_recall_* (spec §8.2, OQ-2). */
export type CallKind = 'noop' | 'cure' | 'arm' | 'timer_active' | 'partial_recall' | 'raised_ltv_revert' | 'sale_revert' | 'sell' | 'full_close';
export type Lane = 'recall_only' | 'Immediate' | 'BrokeWindow' | 'DelayExpired' | 'TimerStarted' | 'TimerActive';
export type NoopReason = 'unpriceable' | 'not_liquidatable' | 'closed' | 'zero_debt';

export interface VenueRecallRecord {
  venueId: string;
  skip: 'banned' | 'zero_retrievable' | 'target_covered' | null;
  /** retrievableCdt as read; null when the view reverted (then `ban` = 'view_revert'). */
  probe: number | null;
  ask: number;
  pull: RecallPull | null;
  applied: number;
  ban: 'view_revert' | 'call_revert' | 'zero_delta' | null;
  bannedUntil: number | null;
  pointerRemoved: boolean;
}

export interface FeeBreakdown {
  /** Fee base: min(repay target, C) on a sale; min(R_liq at pre-recall LTV, E) then min(·, C) on a cure; E, then
   *  min(·, C), on a commit_partial_recall_paid mid-window call. */
  baseUsd: number;
  /** The LTV the ramp reads and its reference (M in instant mode, on a cure and on a paid partial recall; T in
   *  delayed mode). */
  rampLtv: number;
  rampRef: number;
  rampRate: number;
  keeperRampUsd: number;
  stipendUsd: number;
  protocolUsd: number;
  /** `_applyFeeCap` fired (caller → min(1%, C/base), protocol → 0). */
  feeCapHit: boolean;
  /** Transmuter fee on this call's committed recall (borne through the share burn, not from collateral). */
  transmuterUsd: number;
}

export interface SaleRecord {
  unitsSold: number;
  soldOracleUsd: number;
  soldMarketUsd: number;
  discount: number;
  proceedsUsd: number;
  /** CDT credited against debt: min(proceeds, remaining target) (LiquidationEngine.sol:2314). */
  realizedUsd: number;
  discountCostUsd: number;
  oracleGapUsd: number;
  salePx: 'market' | 'oracle_fallback';
}

export interface CallOutcome {
  kind: CallKind;
  lane: Lane | null;
  reverted: boolean;
  revertReason: 'TimerActive' | 'LiquidationRaisedLtv' | 'SellWallReverted' | null;
  noopReason: NoopReason | null;
  dryRun: boolean;
  block: number;
  ts: number;
  // pre-call
  collateralUsdPre: number;
  debtPre: number;
  ltvPre: number;
  M: number;
  B: number;
  T: number;
  /** R_cure = max(0, D − M·C) at the pre-recall state. */
  rCure: number;
  /** R_liq(D, C) after the dMin rule, pre-recall. */
  rLiq: number;
  // recall
  recallTarget: number;
  /** E_t: recall pulled in this call (whether or not it committed). */
  recallPulled: number;
  /** E committed by this call (0 when the call reverted). */
  E: number;
  /** E_t rolled back by this call's revert (0 when it committed). */
  rolledBack: number;
  venues: VenueRecallRecord[];
  /** L′ = (D − E_t)/C. */
  ltvPostRecall: number;
  /** E_t − R_cure. */
  cureMargin: number;
  // sale
  /** Code-form repay target (includes the recalled part); null outside a sale lane. */
  repayTarget: number | null;
  /** Exposed slice, code form: max(0, repay target − E_t). 0 unless a sale lane. */
  X: number;
  /** Consistent form R_liq(D − E_t, C) (after the dMin rule). 0 unless a sale lane. */
  Xconsistent: number;
  sale: SaleRecord | null;
  fees: FeeBreakdown | null;
  /** Oracle value of collateral sold minus CDT realized. */
  liqDiscountUsd: number;
  badDebtUsd: number;
  /** Post-call D/C at the oracle (null when nothing changed or the position closed). */
  landingLtv: number | null;
  monotone: { checked: boolean; passed: boolean; pre: number; post: number | null };
  /** Bans written by this call and kept (false when the call reverted). */
  banned: boolean;
  /** A kept ban caused by a venue call that reverted (on carry: the uncaught conversion failure, B16). */
  conversionRevertBan: boolean;
  strandedCdt: number;
  transmuterFee: number;
  timer: { before: number | null; after: number | null; amnesty: boolean; armed: boolean; cleared: boolean };
  labels: string[];
  collateralUnitsAfter: number;
  debtAfter: number;
}

export interface CallOptions {
  /** Simulate: run the whole call, then roll every venue back and leave `state` untouched. */
  dryRun?: boolean;
}

export type VenueLookup = ReadonlyMap<string, RecallVenue> | readonly RecallVenue[];

// ---------------------------------------------------------------------------------------------------------
// Pure helpers
// ---------------------------------------------------------------------------------------------------------

export function initEngineState(pos: MembranePositionInit, venueIds: readonly string[],
  bans: Map<string, number> = new Map()): MembraneEngineState {
  return { owner: pos.owner, collateralUnits: pos.collateralUnits, debtUsd: pos.debtUsd, deployedTo: [...venueIds],
    timerStartTs: null, bans, closed: false };
}

/**
 * `_getRepayQuantities` (LiquidationEngine.sol:2663-2737) at CDT = $1: repay = D·(L − B)/(L·(1 − B)) for L < 1
 * (clamped to D), D for L ≥ 1; then the dMin rule: below dMin repay dMin if D − dMin ≥ dMin, else all of D.
 * Returns 0 only when L ≤ B and dMin = 0 ("position solvent").
 */
export function repayQuantities(D: number, L: number, B: number, dMin: number): number {
  if (!(D > 0)) return 0;
  if (L >= 1) return D;                                         // :2673-2690
  const gap = L > B ? L - B : 0;                                // :2703-2705
  let frac = L > 0 ? gap / L : 0;                               // (L − B)/L, :2706
  frac = frac / (B < 1 ? 1 - B : 1);                            // /(1 − B), :2707-2708
  if (frac > 1) frac = 1;                                       // :2709
  let rv = frac * D;                                            // :2710
  if (dMin !== 0 && rv < dMin) {                                // :2721-2729
    if (D < dMin) rv = D;
    else if (D - dMin >= dMin) rv = dMin;
    else rv = D;
  }
  return rv > D ? D : rv;                                       // clamp to (0, D], :2733-2736
}

/** R_liq(D, C) with the dMin rule (spec §4.3). */
export function rLiq(D: number, C: number, B: number, dMin: number): number {
  return repayQuantities(D, C > 0 ? D / C : Infinity, B, dMin);
}

/** R_cure = max(0, D − M·C) (LiquidationEngine.sol:1623). */
export function rCure(D: number, C: number, M: number): number {
  return Math.max(0, D - M * C);
}

/** Keeper ramp rate min((L − ref)/L, cap), 0 at or below ref (LiquidationEngine.sol:1821-1830). */
export function rampRate(L: number, ref: number, cap: number): number {
  if (!(L > ref)) return 0;
  if (!Number.isFinite(L)) return cap;                                            // (L − ref)/L → 1 as C → 0
  return Math.min((L - ref) / L, cap);
}

interface FeeCalc extends FeeBreakdown { totalUsd: number; units: number }

/**
 * Step 9 fees in collateral (LiquidationEngine._step9_feeTransfer :1781-1955) for a single-asset position.
 * Caller fee = ramp·base + stipend; protocol = liqFee·base; `_applyFeeCap` when (caller + protocol)·base > C;
 * each leg is dropped (not clamped) when it alone would take the whole holding (`_feeAmountForAsset` :2626);
 * the sum is clamped to the holding (:1922-1928).
 */
export function computeFees(repayTarget: number, C: number, L: number, ref: number, cfg: MembraneConfig,
  units: number, px: number): FeeCalc {
  const base = Math.min(repayTarget, C);                                          // :1805
  const rr = rampRate(L, ref, cfg.rampCap);
  let callerRate = rr;
  if (cfg.stipendUsd !== 0 && base !== 0) callerRate += cfg.stipendUsd / base;    // :1831-1834
  let protocolRate = cfg.liqFee;                                                  // :1835
  let capHit = false;
  if ((callerRate + protocolRate) * base > C && base > 0) {                       // :2561-2574
    callerRate = Math.min(FEE_CAP_CALLER_RATE, C / base);
    protocolRate = 0;
    capHit = true;
  }
  const holdingUsd = units * px;
  let callerUsd = callerRate * base;
  let protoUsd = protocolRate * base;
  if (callerUsd >= holdingUsd) callerUsd = 0;                                     // :2626
  if (protoUsd >= holdingUsd) protoUsd = 0;
  let totalUsd = callerUsd + protoUsd;
  if (totalUsd > holdingUsd) totalUsd = holdingUsd;                               // :1922-1928
  let rampUsd: number;
  let stipUsd: number;
  if (callerUsd === 0) { rampUsd = 0; stipUsd = 0; }
  else if (!capHit) { rampUsd = rr * base; stipUsd = callerUsd - rampUsd; }
  else { stipUsd = Math.min(cfg.stipendUsd, callerUsd); rampUsd = callerUsd - stipUsd; } // attribution choice
  return { baseUsd: base, rampLtv: L, rampRef: ref, rampRate: rr, keeperRampUsd: rampUsd, stipendUsd: stipUsd,
    protocolUsd: protoUsd, feeCapHit: capHit, transmuterUsd: 0, totalUsd, units: px > 0 ? totalUsd / px : 0 };
}

/**
 * Policy `recall_to_cure` sizing (see RECALL_TO_CURE_SIZING): E* so that (D − E*)/(C − fee(E*)) = M on the
 * recall-only lane, with fee(E) = (ramp_pre + liqFee)·min(R_liq_pre, E) + stipend.
 */
export function recallToCureSize(D: number, C: number, M: number, B: number, cfg: MembraneConfig): number {
  const L = C > 0 ? D / C : Infinity;
  const phi = rampRate(L, M, cfg.rampCap) + cfg.liqFee;
  const s = cfg.stipendUsd;
  const tgt = rLiq(D, C, B, effectiveDebtMinimum(cfg));
  let e = (D - M * C + M * s) / (1 - M * phi);
  if (e > tgt) e = D - M * C + M * (phi * tgt + s);
  return Math.min(D, Math.max(rCure(D, C, M), e));
}

/**
 * Policy `restore_to_M_nodelay` (OQ-15 F1, counterfactual): a no-delay sale sized to land at M after its fees
 * (sale discount unknown at sizing, so not included). Total repay target E + X with
 * X = (D − E − M·C + M·φ·E + M·s)/(1 − M(1 + φ)), φ = ramp(L′) + liqFee; then the dMin rule. When
 * 1 − M(1 + φ) ≤ 0 no partial sale can reach M and the target is the whole debt.
 */
export function restoreToMTarget(Dpre: number, E: number, C: number, M: number, cfg: MembraneConfig): number {
  const Dpost = Dpre - E;
  const Lp = C > 0 ? Dpost / C : Infinity;
  if (Lp >= 1) return Dpre;
  const phi = rampRate(Lp, M, cfg.rampCap) + cfg.liqFee;
  const den = 1 - M * (1 + phi);
  if (!(den > 0)) return Dpre;
  const x = Math.max(0, (Dpost - M * C + M * phi * E + M * cfg.stipendUsd) / den);
  let t = E + x;
  const dMin = effectiveDebtMinimum(cfg);
  if (dMin !== 0 && t < dMin) t = Dpre < dMin ? Dpre : (Dpre - dMin >= dMin ? dMin : Dpre);
  return Math.min(t, Dpre);
}

function lookupVenue(venues: VenueLookup, id: string): RecallVenue {
  if (Array.isArray(venues)) {
    const v = (venues as readonly RecallVenue[]).find((x) => x.id === id);
    if (v) return v;
  } else {
    const v = (venues as ReadonlyMap<string, RecallVenue>).get(id);
    if (v) return v;
  }
  throw new Error(`liquidateCall: deployedTo holds venue ${id} but no RecallVenue was supplied for it`);
}

function emptyOutcome(state: MembraneEngineState, tick: Tick, cfg: MembraneConfig, dry: boolean,
  reason: NoopReason, C: number, D: number): CallOutcome {
  const B = cfg.M - effectiveGap(cfg);
  return {
    kind: 'noop', lane: null, reverted: false, revertReason: null, noopReason: reason, dryRun: dry,
    block: tick.block, ts: tick.ts, collateralUsdPre: C, debtPre: D, ltvPre: C > 0 ? D / C : (D > 0 ? Infinity : 0),
    M: cfg.M, B, T: immediateThreshold(cfg), rCure: rCure(D, C, cfg.M), rLiq: C > 0 ? rLiq(D, C, B, effectiveDebtMinimum(cfg)) : 0,
    recallTarget: 0, recallPulled: 0, E: 0, rolledBack: 0, venues: [], ltvPostRecall: C > 0 ? D / C : 0, cureMargin: 0,
    repayTarget: null, X: 0, Xconsistent: 0, sale: null, fees: null, liqDiscountUsd: 0, badDebtUsd: 0, landingLtv: null,
    monotone: { checked: false, passed: true, pre: C > 0 ? D / C : 0, post: null }, banned: false,
    conversionRevertBan: false, strandedCdt: 0, transmuterFee: 0,
    timer: { before: state.timerStartTs, after: state.timerStartTs, amnesty: false, armed: false, cleared: false },
    labels: baseLabels(cfg), collateralUnitsAfter: state.collateralUnits, debtAfter: state.debtUsd,
  };
}

function baseLabels(cfg: MembraneConfig): string[] {
  const l: string[] = [];
  if (cfg.returnLeg === 'carry') l.push(CARRY_ENGINE_LANES);
  if (cfg.policy !== 'baseline') l.push(`policy:${cfg.policy}`);
  if (cfg.policy === 'recall_to_cure') l.push(`recall_to_cure_sizing:${RECALL_TO_CURE_SIZING}`);
  if (cfg.policy === 'recall_to_B') l.push(`recall_to_B_sizing:${RECALL_TO_B_SIZING}`, RECALL_TO_B_STATUS);
  return l;
}

// ---------------------------------------------------------------------------------------------------------
// The keeper call
// ---------------------------------------------------------------------------------------------------------

/**
 * One permissionless `Cdp.liquidate` call at `tick`. Mutates `state` (and commits the venues) only when the
 * call succeeds and `opts.dryRun` is not set; a reverting call rolls back every pull, ban and pointer removal.
 */
export function liquidateCall(state: MembraneEngineState, tick: Tick, cfg: MembraneConfig, venues: VenueLookup,
  saleModel: SaleModel, opts: CallOptions = {}): CallOutcome {
  validateConfig(cfg);
  const dry = opts.dryRun === true;
  const px = tick.collateralPx;
  const units0 = state.collateralUnits;
  const D = state.debtUsd;
  const C = units0 * (px > 0 ? px : 0);

  // ---- Cdp gate (Cdp.sol:2256-2352) ----
  if (state.closed) return emptyOutcome(state, tick, cfg, dry, 'closed', C, D);
  if (tick.unpriceable === true || !(px > 0) || !Number.isFinite(px)) {
    return emptyOutcome(state, tick, cfg, dry, 'unpriceable', C, D);              // _requirePriceSafe :2349-2352
  }
  if (!(D > 0)) return emptyOutcome(state, tick, cfg, dry, 'zero_debt', C, D);
  const L = C > 0 ? D / C : Infinity;
  const insolvent = C === 0 ? D > 0 : L > cfg.M;                                 // CdpInternal.insolvent :323-330
  if (!insolvent) {
    // A solvent position with an armed timer is cleared by `clearRecoveredTimer` (Cdp.sol:2330-2343): unpaid,
    // so the episode keeper never sends it; the call is a no-op here.
    return emptyOutcome(state, tick, cfg, dry, 'not_liquidatable', C, D);
  }

  const out = emptyOutcome(state, tick, cfg, dry, 'not_liquidatable', C, D);
  out.kind = 'noop';
  out.noopReason = null;
  const M = cfg.M;
  const gap = effectiveGap(cfg);
  const B = M - gap;
  const dMin = effectiveDebtMinimum(cfg);
  const instant = isInstantMode(cfg);
  const T = immediateThreshold(cfg);
  const banS = cfg.banS;
  out.rLiq = rLiq(D, C, B, dMin);

  // ---- Step 1.5: venue recall (LiquidationEngine._step1_5_venueRecall :1364-1520) ----
  let recallTarget = D;                                                           // p.repayTarget = td, :1320
  if (cfg.policy === 'recall_to_cure') recallTarget = recallToCureSize(D, C, M, B, cfg);
  else if (cfg.policy === 'recall_to_B') recallTarget = recallToBTarget(D, C, B);  // OQ-18 owner direction, not built
  out.recallTarget = recallTarget;

  const localBans = new Map<string, number>();
  const pointer = [...state.deployedTo];
  const touched: RecallVenue[] = [];
  let totalRepaid = 0;
  let strandedCommitted = 0;
  let tmFee = 0;
  let anyBan = false;
  let convBan = false;
  // Cdp.markVenueLiquidationFailed. banRule 'master' (every line, carry included, spec §3.3/§3.4): swap-and-pop the
  // pointer and its coverage stamp, bannedUntil = now + 1 day (master Cdp.sol:3516-3537). banRule 'carry' (only the
  // carry_ban_12h sensitivity): pointer and coverage kept, bannedUntil = max(current, now + 12h) (carry Cdp.sol:3335-3344).
  const ban = (id: string, rec: VenueRecallRecord, why: 'view_revert' | 'call_revert' | 'zero_delta'): void => {
    const cur = localBans.get(id) ?? state.bans.get(id) ?? 0;
    let until = tick.ts + banS;
    if (cfg.banRule === 'carry' && cur > until) until = cur;
    localBans.set(id, until);
    rec.ban = why;
    rec.bannedUntil = until;
    anyBan = true;
    if (cfg.banRule === 'master') {
      const i = pointer.indexOf(id);
      if (i >= 0) {
        const last = pointer.length - 1;
        if (i !== last) pointer[i] = pointer[last];
        pointer.pop();
        rec.pointerRemoved = true;
      }
    }
  };
  if (recallTarget > 0 && totalRepaid < recallTarget) {                           // :1374-1375
    for (const id of [...state.deployedTo]) {
      const rec: VenueRecallRecord = { venueId: id, skip: null, probe: null, ask: 0, pull: null, applied: 0, ban: null,
        bannedUntil: null, pointerRemoved: false };
      out.venues.push(rec);
      const bannedUntil = localBans.get(id) ?? state.bans.get(id) ?? 0;
      if (bannedUntil > tick.ts) { rec.skip = 'banned'; continue; }               // :1418-1422
      const venue = lookupVenue(venues, id);
      const retrievable = venue.probe(tick.block, state.owner);                  // :1436-1444
      rec.probe = retrievable;
      if (retrievable === null) { ban(id, rec, 'view_revert'); continue; }        // view revert → ban, :1437-1443
      if (!(retrievable > 0)) { rec.skip = 'zero_retrievable'; continue; }       // :1445-1448, no ban
      const outstanding = recallTarget - totalRepaid;                             // :1452
      const send = Math.min(retrievable, outstanding);                            // :1453
      if (!(send > 0)) { rec.skip = 'target_covered'; break; }                    // :1454
      rec.ask = send;
      const pull = venue.pull(tick.block, state.owner, send);                     // :1476-1482
      touched.push(venue);
      rec.pull = pull;
      if (pull.reverted) { ban(id, rec, 'call_revert'); convBan = true; continue; } // :1477-1481
      // A pull that returned (even with zero delta) keeps its venue-side effects if the call commits:
      // a queue drain and any B7 stranding (CuratorVault.sol:1655).
      strandedCommitted += pull.strandedCdt;
      tmFee += pull.transmuterFee;
      const delta = pull.delivered;
      // `delta > 0` on 1e18-scaled integers; a sub-unit float residue is a 0-unit conversion on chain (MIN_DELIVERY_USD)
      if (!(delta >= MIN_DELIVERY_USD)) { ban(id, rec, 'zero_delta'); continue; } // :1489-1494
      const applied = Math.min(delta, outstanding);                               // :1500
      rec.applied = applied;
      totalRepaid += applied;
      if (totalRepaid >= recallTarget) break;                                     // :1516
    }
  }

  const E = totalRepaid;
  const Dpost = D - E;
  const Lp = C > 0 ? Dpost / C : Infinity;
  out.recallPulled = E;
  out.ltvPostRecall = Lp;
  out.cureMargin = E - out.rCure;

  // ---- Step 2: thresholds and timer (LiquidationEngine._step2_collateralAssess :1536-1763) ----
  const above = Lp > T;                                                           // :1572-1576
  let hasTimer = state.timerStartTs !== null;
  let amnesty = false;
  if (hasTimer && tick.ts >= (state.timerStartTs as number) + 2 * cfg.delayS) {  // stale-timer amnesty :1590-1594
    hasTimer = false;
    amnesty = true;
  }
  const tStart = hasTimer ? (state.timerStartTs as number) : null;
  const expired = hasTimer && tick.ts >= (tStart as number) + cfg.delayS;        // :1595
  const active = hasTimer && tick.ts < (tStart as number) + cfg.delayS;          // :1596
  out.timer.amnesty = amnesty;

  const finish = (commit: boolean): CallOutcome => {
    if (!commit || dry) {
      for (let i = touched.length - 1; i >= 0; i--) touched[i].rollback();
    } else {
      for (const v of touched) v.commit();
    }
    if (commit) {
      out.E = E;
      out.rolledBack = 0;
      out.banned = anyBan;
      out.conversionRevertBan = convBan;
      out.strandedCdt = strandedCommitted;
      out.transmuterFee = tmFee;
      if (out.fees) out.fees.transmuterUsd = tmFee;
    } else {
      out.E = 0;
      out.rolledBack = E;
      out.banned = false;
      out.conversionRevertBan = false;
      out.strandedCdt = 0;
      out.transmuterFee = 0;
      out.collateralUnitsAfter = state.collateralUnits;
      out.debtAfter = state.debtUsd;
      out.timer.after = state.timerStartTs;
      out.timer.armed = false;
      out.timer.cleared = false;
      out.landingLtv = null;
    }
    if (commit && !dry) {
      for (const [k, v] of localBans) state.bans.set(k, v);
      state.deployedTo = pointer;
      state.collateralUnits = out.collateralUnitsAfter;
      state.debtUsd = out.debtAfter;
      state.timerStartTs = out.timer.after;
      if (out.kind === 'full_close') state.closed = true;
    }
    if (tick.marketPx === null && out.sale !== null) out.labels.push('sale_px_oracle_fallback');
    return out;
  };

  const timerAfterClear = (): void => {
    out.timer.after = null;
    out.timer.cleared = state.timerStartTs !== null;
  };

  // [STEP 2.5] recall-only cure lane (:1603-1657).
  if (E > 0 && Dpost <= M * C * (1 + LTV_REL_EPS)) {
    timerAfterClear();
    out.lane = 'recall_only';
    const ltvPre = L;                                                             // raw pre-recall, :1633-1645
    const tgt = repayQuantities(D, ltvPre, B, dMin);                              // :1653
    const base = (tgt !== 0 && tgt < E) ? tgt : E;                                // :1654
    const fees = computeFees(base, C, ltvPre, M, cfg, units0, px);               // ref = M in both modes
    out.fees = fees;
    const unitsAfter = Math.max(0, units0 - fees.units);
    return settle(out, px, C, D, Dpost, unitsAfter, 'cure', finish);
  }

  // [STEP 4] TimerActive (:1690).
  if (active && !above && !expired) {
    out.lane = 'TimerActive';
    out.kind = 'timer_active';
    if (commitsPartialRecall(cfg.policy) && E > 0) {
      // OQ-2 owner direction (2026-10-04), not built; spec §8.2 "Committed partial recall": the recall commits, no
      // sale, timer unchanged. Cdp skips the monotone check on the timer-only lane (Cdp.sol:2421-2427, :2494).
      //  _unpaid: nobody is paid (the borrower or a protocol bot sends the call).
      //  _paid:   E_t·(ramp + liqFee) from collateral, ramp = min((L − M)/L, 20%) at the raw pre-recall L (as on a
      //           curing recall, §3.5), no gas stipend; booked as keeper ramp and protocol fee.
      // With E = 0 there is nothing to keep and the call reverts TimerActive as in code.
      out.kind = 'partial_recall';
      out.labels.push(`counterfactual:${cfg.policy}`);
      let unitsAfter = units0;
      if (cfg.policy === 'commit_partial_recall_paid') {
        const fees = computeFees(E, C, L, M, { ...cfg, stipendUsd: 0 }, units0, px);
        out.fees = fees;
        unitsAfter = Math.max(0, units0 - fees.units);
      }
      const cvPost = unitsAfter * px;
      const post = cvPost > 0 ? Dpost / cvPost : Infinity;
      out.monotone = { checked: false, passed: post <= L * (1 + LTV_REL_EPS), pre: L, post };
      if (!out.monotone.passed) {
        // Unreachable: with fee f ≤ φ·min(E, C), φ = ramp + liqFee ≤ 25%, the LTV rises only if D·f > E·C, which
        // needs L > 1/φ ≥ 4 (E ≤ C) or E < φ·D (E > C); both contradict D − E ≤ T·C on this lane (T < 2).
        throw new Error(`liquidateCall: ${cfg.policy} raised LTV ${L} → ${post} (model invariant broken)`);
      }
      out.timer.after = state.timerStartTs;
      out.collateralUnitsAfter = unitsAfter;
      out.debtAfter = Dpost;
      out.landingLtv = post;
      return finish(true);
    }
    out.reverted = true;
    out.revertReason = 'TimerActive';                                             // Cdp.sol:2370, no try/catch
    return finish(false);
  }

  // [STEP 5] classify (:1692-1703).
  let lane: Lane;
  if (above && hasTimer) lane = 'BrokeWindow';
  else if (above) lane = 'Immediate';
  else if (expired) lane = 'DelayExpired';
  else lane = 'TimerStarted';
  out.lane = lane;

  if (lane === 'TimerStarted') {
    if (instant) {
      // InstantModeNotLiquidatable (:1708-1710) is unreachable behind the Cdp gate at CDT = $1: with E = 0,
      // L′ = L > M = T; with E > 0 and L′ ≤ M the cure lane ran first.
      throw new Error('liquidateCall: instant-mode TimerStarted reached (model invariant broken)');
    }
    // Arm (or re-arm after amnesty) the 8h timer; the recall commits; nothing is seized (:1714-1746).
    out.kind = 'arm';
    out.timer.after = tick.ts;
    out.timer.armed = true;
    out.timer.cleared = false;
    out.collateralUnitsAfter = units0;
    out.debtAfter = Dpost;
    out.landingLtv = C > 0 ? Dpost / C : null;
    return finish(true);
  }

  // Sale lanes: Immediate / BrokeWindow / DelayExpired. Timer cleared (:1724-1727); target narrowed (:1758-1761).
  timerAfterClear();
  let target: number;
  if (cfg.policy === 'restore_to_M_nodelay' && cfg.windowClass === 'no_delay') {
    target = restoreToMTarget(D, E, C, M, cfg);
    out.labels.push('counterfactual:restore_to_M_nodelay');
  } else {
    const tgt = repayQuantities(D, Lp, B, dMin);                                  // code form: pre-recall D, post-recall L′
    target = tgt > 0 ? tgt : D;                                                   // :1758-1761
  }
  out.repayTarget = target;
  out.X = Math.max(0, target - E);
  out.Xconsistent = rLiq(Dpost, C, B, dMin);
  const ref = instant ? M : T;                                                    // :1821-1823
  const fees = computeFees(target, C, Lp, ref, cfg, units0, px);
  out.fees = fees;
  let units = Math.max(0, units0 - fees.units);
  // Sell wall (LiquidationEngine._executeSellWall :2260-2320); LiqQueue bids = 0 pre-launch (spec §3.5).
  let realized = 0;
  const remaining = target - E;
  if (remaining > 0 && units > 0) {                                               // :2151
    const unitsToSell = Math.min(remaining / px, units);                          // :2271-2275
    const mktPx = tick.marketPx ?? px;
    const soldMarketUsd = unitsToSell * mktPx;
    const discount = saleModel.discount(tick.block, soldMarketUsd);
    if (discount === null) {
      // The router refuses the swap (no try/catch around ISellWallRouter.sellToCdt, Cdp.sol:5321): the call reverts.
      out.kind = 'sale_revert';
      out.reverted = true;
      out.revertReason = 'SellWallReverted';
      out.labels.push('sell_wall_reverted');
      return finish(false);
    }
    if (!(discount >= 0 && discount < 1)) throw new Error(`SaleModel returned discount ${discount}`);
    const proceeds = soldMarketUsd * (1 - discount);                              // router, minOut 0 (Cdp.sol:5324)
    realized = Math.min(proceeds, remaining);                                     // :2314
    const soldOracleUsd = unitsToSell * px;
    out.sale = {
      unitsSold: unitsToSell, soldOracleUsd, soldMarketUsd, discount, proceedsUsd: proceeds, realizedUsd: realized,
      discountCostUsd: soldMarketUsd * discount, oracleGapUsd: soldOracleUsd - soldMarketUsd,
      salePx: tick.marketPx === null ? 'oracle_fallback' : 'market',
    };
    out.liqDiscountUsd = soldOracleUsd - realized;
    units -= unitsToSell;
  }
  return settle(out, px, C, D, Dpost - realized, units, 'sell', finish);
}

/**
 * Cdp STEP 4.5 + STEP 6 for a committing lane: full close when collateral ≤ dust (bad debt = residual debt,
 * Cdp.sol:2428-2436; LiquidationEngine.sol:1158), else the monotone check (Cdp.sol:2494-2499).
 */
function settle(out: CallOutcome, px: number, Cpre: number, Dpre: number, debtAfter: number, unitsAfter: number,
  kind: 'cure' | 'sell', finish: (commit: boolean) => CallOutcome): CallOutcome {
  const cvPost = unitsAfter * px;
  if (cvPost <= RESIDUAL_DUST_USD) {
    out.kind = 'full_close';
    out.badDebtUsd = Math.max(0, debtAfter);
    out.collateralUnitsAfter = 0;
    out.debtAfter = 0;
    out.landingLtv = null;
    out.monotone = { checked: false, passed: true, pre: Dpre / Cpre, post: null };
    return finish(true);
  }
  const post = debtAfter / cvPost;
  const raises = debtAfter * Cpre > Dpre * cvPost * (1 + LTV_REL_EPS);
  out.monotone = { checked: true, passed: !raises, pre: Dpre / Cpre, post };
  if (raises) {
    out.kind = 'raised_ltv_revert';
    out.reverted = true;
    out.revertReason = 'LiquidationRaisedLtv';
    return finish(false);
  }
  out.kind = kind;
  out.collateralUnitsAfter = unitsAfter;
  out.debtAfter = Math.max(0, debtAfter);
  out.landingLtv = post;
  return finish(true);
}
