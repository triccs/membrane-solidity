// Keeper schedule on the block clock and episode bookkeeping (spec §4.1, §4.3, §4.4, §7.1 `replays`).
//
// One cursor per position; `runEpisodes` interleaves positions tick by tick in the order given (the serve order
// of spec §4.4: subject-first / median / last), all sharing the same venues and the same global ban book.
//
// Keeper rules (spec §4.1; the parts §4.1 leaves open are named assumptions, see KEEPER_RULES):
//   breach      first priceable tick with raw D/C > M at the Membrane oracle; an unpriceable tick blocks calls
//               and does not move the breach clock.
//   first call  at the first tick at or after t_breach + k_first, if D/C > M still holds there; dips inside the
//               latency window do not matter. If D/C ≤ M at that tick there is no call and the breach clears (a
//               recovered wick); the next tick with D/C > M is a new breach. The first call is always sent,
//               whatever its outcome.
//   armed       (delayed class, timer live, before expiry) a call is sent at the first tick where it would cure
//               or sell (keepers are paid, so they watch; found by simulating the call), and a break attempt is
//               sent when the raw pre-recall D/C crosses above T (it may revert TimerActive or commit under
//               commit_partial_recall).
//   expiry      the first tick at or after t_arm + W + k_exp with D/C > M; before that, only a paid cure or
//               break call. With k_exp ≤ 3,600 s the expiry call falls inside [t_arm + 8h, t_arm + 16h).
//   retries     after a reverted call (LiquidationRaisedLtv, or an expiry call that reverted) the keeper sends
//               the next call at the first tick where the simulated call would commit.
//   episodes    an episode opens at the breach that leads to a sent call and ends at a cure or a sale (an arm
//               does not end it); fees leave C and the vault burns the owner's claim as the code does. A later
//               breach before the path end opens a new episode.

import type { MembraneConfig, MembranePositionInit, PricePath, RecallVenue, SaleModel, Tick } from '../common/contracts.ts';
import type { ReplayRow } from '../schema.ts';
import { immediateThreshold } from './params.ts';
import { initEngineState, liquidateCall } from './engine.ts';
import type { CallOutcome, MembraneEngineState } from './engine.ts';

/**
 * The keeper rules this runner applies where spec §4.1 is silent. MODELING ASSUMPTIONS; every EpisodeResult
 * carries the label `keeper:<rule>` for each.
 *  - simulate_paid_calls: inside an armed window keepers send a call only when it would cure or sell.
 *  - break_attempt_on_cross_T: keepers watching raw D/C send one break call each time it crosses above T,
 *    even if the recall then pulls L′ back under T (the OQ-2 / B5 case).
 *  - retry_on_first_committing_tick: after a revert, the next call is sent at the first tick it would commit.
 *  - first_call_always_sent: the first call of a breach and the expiry call are sent without simulation.
 */
export const KEEPER_RULES: readonly string[] = [
  'simulate_paid_calls', 'break_attempt_on_cross_T', 'retry_on_first_committing_tick', 'first_call_always_sent',
];

export type SendReason = 'first' | 'retry' | 'cure' | 'break' | 'break_attempt' | 'expiry';
export type EpisodeOutcome = 'cure' | 'sale' | 'full_close' | 'open';

export interface EpisodeCall {
  owner: string;
  episode: number;
  reason: SendReason;
  outcome: CallOutcome;
}

export interface EpisodeSummary {
  index: number;
  tBreachTs: number;
  tArmTs: number | null;
  tSaleTs: number | null;
  tEndTs: number | null;
  outcome: EpisodeOutcome;
  nCalls: number;
  nCommitted: number;
  recalledUsd: number;
  rolledBackUsd: number;
  exposedUsd: number;
  exposedConsistentUsd: number;
  /** R_cure and R_liq at the episode's first sent call (pre-recall). */
  rCureUsd: number | null;
  rLiqUsd: number | null;
  /** E_t − R_cure at the call that ended the episode (the last sent call while open). */
  cureMarginUsd: number | null;
  /** Post-call D/C at the call that ended the episode (null if open or fully closed). */
  landingLtv: number | null;
  keeperRampUsd: number;
  stipendUsd: number;
  protocolFeeUsd: number;
  transmuterFeeUsd: number;
  cdtStrandedUsd: number;
  liqDiscountUsd: number;
  badDebtUsd: number;
}

/** The `replays` outcome columns this module owns (spec §7.1). */
export type ReplayOutcomeFields = Pick<ReplayRow,
  't_breach_ts' | 't_arm_ts' | 't_sale_ts' | 'breach_to_sale_s' | 'n_calls' | 'cured' | 'cure_margin_usd' |
  'r_cure_usd' | 'r_liq_usd' | 'recalled_usd' | 'recall_rolled_back_usd' | 'raised_ltv_revert' |
  'conversion_revert_ban' | 'landing_ltv' | 'exposed_usd' | 'exposed_consistent_usd' | 'rc' | 'keeper_fee_usd' |
  'stipend_usd' | 'protocol_fee_usd' | 'transmuter_fee_usd' | 'cdt_stranded_usd' | 'liq_discount_usd' |
  'bad_debt_usd' | 'venue_banned'>;

export interface EpisodeResult extends ReplayOutcomeFields {
  owner: string;
  episodes: EpisodeSummary[];
  calls: EpisodeCall[];
  /** Pre-call D/C of every LiquidationRaisedLtv revert (OQ-12 reporting). */
  raisedLtvRevertLtvs: number[];
  /** Ticks skipped because the oracle was unpriceable while the position held debt. */
  unpriceableTicks: number;
  labels: string[];
  finalState: { collateralUnits: number; debtUsd: number; closed: boolean; timerStartTs: number | null; deployedTo: string[] };
}

export interface EpisodeOptions {
  /** Shared global ban book (pass one Map for every position on the same venues). Default: a fresh Map. */
  bans?: Map<string, number>;
}

/** Per-position keeper state; drive it with stepCursor and close it with finishCursor. */
export interface EpisodeCursor {
  pos: MembranePositionInit;
  state: MembraneEngineState;
  breachTs: number | null;
  firstSent: boolean;
  aboveT: boolean;
  expirySentFor: number | null;
  current: EpisodeSummary | null;
  episodes: EpisodeSummary[];
  calls: EpisodeCall[];
  raisedLtvs: number[];
  unpriceable: number;
  convBan: boolean;
  banned: boolean;
  labels: Set<string>;
}

function newEpisode(index: number, ts: number): EpisodeSummary {
  return { index, tBreachTs: ts, tArmTs: null, tSaleTs: null, tEndTs: null, outcome: 'open', nCalls: 0, nCommitted: 0,
    recalledUsd: 0, rolledBackUsd: 0, exposedUsd: 0, exposedConsistentUsd: 0, rCureUsd: null, rLiqUsd: null,
    cureMarginUsd: null, landingLtv: null, keeperRampUsd: 0, stipendUsd: 0, protocolFeeUsd: 0, transmuterFeeUsd: 0,
    cdtStrandedUsd: 0, liqDiscountUsd: 0, badDebtUsd: 0 };
}

/** A call that, if sent, commits and is paid or moves the position forward. */
function commits(o: CallOutcome): boolean {
  return !o.reverted && (o.kind === 'cure' || o.kind === 'sell' || o.kind === 'full_close' || o.kind === 'arm');
}
function paidInWindow(o: CallOutcome): boolean {
  return !o.reverted && (o.kind === 'cure' || o.kind === 'sell' || o.kind === 'full_close');
}

export function startCursor(pos: MembranePositionInit, venues: readonly RecallVenue[], bans: Map<string, number>): EpisodeCursor {
  return {
    pos, state: initEngineState(pos, venues.map((v) => v.id), bans), breachTs: null, firstSent: false, aboveT: false,
    expirySentFor: null, current: null, episodes: [], calls: [], raisedLtvs: [], unpriceable: 0,
    convBan: false, banned: false, labels: new Set(KEEPER_RULES.map((r) => `keeper:${r}`)),
  };
}

/** Advance one position by one tick: update the breach clock, decide whether a keeper call is sent, send it. */
export function stepCursor(cur: EpisodeCursor, tick: Tick, cfg: MembraneConfig, venues: readonly RecallVenue[], sale: SaleModel): void {
  const st = cur.state;
  if (st.closed || !(st.debtUsd > 0)) { resetBreach(cur); return; }
  const px = tick.collateralPx;
  if (tick.unpriceable === true || !(px > 0) || !Number.isFinite(px)) { cur.unpriceable++; return; }
  const C = st.collateralUnits * px;
  const L = C > 0 ? st.debtUsd / C : Infinity;
  const T = immediateThreshold(cfg);
  if (!(L > cfg.M)) {
    cur.aboveT = false;
    // §4.1: only the call block counts — a dip inside the k_first latency window does not reset the breach;
    // L ≤ M at the call block (the first tick ≥ t_breach + k_first) clears it (a recovered wick).
    if (cur.breachTs !== null && !cur.firstSent && tick.ts < cur.breachTs + cfg.kFirstS) return;
    resetBreach(cur);
    return;
  }
  if (cur.breachTs === null) { cur.breachTs = tick.ts; cur.firstSent = false; }
  if (cur.current === null) cur.current = newEpisode(cur.episodes.length, cur.breachTs);
  const crossedT = L > T && !cur.aboveT;
  cur.aboveT = L > T;

  const W = cfg.delayS;
  const timer = st.timerStartTs;
  const live = timer !== null && tick.ts < timer + 2 * W;
  const sim = (): CallOutcome => liquidateCall(st, tick, cfg, venues, sale, { dryRun: true });
  let reason: SendReason | null = null;
  if (!live) {
    if (!cur.firstSent) {
      if (tick.ts >= cur.breachTs + cfg.kFirstS) reason = 'first';
    } else if (commits(sim())) {
      reason = 'retry';
    }
  } else if (tick.ts < (timer as number) + W) {
    const o = sim();
    if (paidInWindow(o)) reason = o.kind === 'cure' ? 'cure' : 'break';
    else if (crossedT) reason = 'break_attempt';
  } else if (tick.ts >= (timer as number) + W + cfg.kExpS) {
    if (cur.expirySentFor !== timer) reason = 'expiry';
    else if (commits(sim())) reason = 'retry';
  } else {
    const o = sim();
    if (paidInWindow(o) && o.lane !== 'DelayExpired') reason = o.kind === 'cure' ? 'cure' : 'break';
  }
  if (reason === null) return;

  if (reason === 'first') cur.firstSent = true;
  if (reason === 'expiry') cur.expirySentFor = timer;
  const out = liquidateCall(st, tick, cfg, venues, sale);
  record(cur, tick, reason, out);
}

function resetBreach(cur: EpisodeCursor): void {
  cur.breachTs = null;
  cur.firstSent = false;
  cur.aboveT = false;
  // A breach that recovered before any call is not an episode (spec §4.1: a recovered wick).
  if (cur.current !== null && cur.current.nCalls === 0) cur.current = null;
}

function record(cur: EpisodeCursor, tick: Tick, reason: SendReason, out: CallOutcome): void {
  const ep = cur.current as EpisodeSummary;
  cur.calls.push({ owner: cur.pos.owner, episode: ep.index, reason, outcome: out });
  for (const l of out.labels) cur.labels.add(l);
  if (ep.nCalls === 0) { ep.rCureUsd = out.rCure; ep.rLiqUsd = out.rLiq; }
  ep.nCalls++;
  ep.cureMarginUsd = out.cureMargin;
  ep.rolledBackUsd += out.rolledBack;
  if (out.kind === 'raised_ltv_revert') cur.raisedLtvs.push(out.ltvPre);
  if (out.reverted) return;
  ep.nCommitted++;
  ep.recalledUsd += out.E;
  ep.transmuterFeeUsd += out.transmuterFee;
  ep.cdtStrandedUsd += out.strandedCdt;
  if (out.banned) cur.banned = true;
  if (out.conversionRevertBan) cur.convBan = true;
  if (out.fees) {
    ep.keeperRampUsd += out.fees.keeperRampUsd;
    ep.stipendUsd += out.fees.stipendUsd;
    ep.protocolFeeUsd += out.fees.protocolUsd;
  }
  ep.liqDiscountUsd += out.liqDiscountUsd;
  ep.badDebtUsd += out.badDebtUsd;
  if (out.kind === 'arm' && ep.tArmTs === null) ep.tArmTs = tick.ts;
  if (out.kind === 'sell' || out.kind === 'full_close') {
    ep.exposedUsd += out.X;
    ep.exposedConsistentUsd += out.Xconsistent;
    if (ep.tSaleTs === null) ep.tSaleTs = tick.ts;
    closeEpisode(cur, tick, out.kind === 'sell' ? 'sale' : 'full_close', out.landingLtv);
  } else if (out.kind === 'cure') {
    closeEpisode(cur, tick, 'cure', out.landingLtv);
  }
}

function closeEpisode(cur: EpisodeCursor, tick: Tick, outcome: EpisodeOutcome, landing: number | null): void {
  const ep = cur.current as EpisodeSummary;
  ep.outcome = outcome;
  ep.tEndTs = tick.ts;
  ep.landingLtv = landing;
  cur.episodes.push(ep);
  cur.current = null;
  cur.breachTs = null;
  cur.firstSent = false;
  cur.aboveT = false;
}

/** Close the books: an episode still open at the path end is reported as 'open'. */
export function finishCursor(cur: EpisodeCursor): EpisodeResult {
  if (cur.current !== null && cur.current.nCalls > 0) cur.episodes.push(cur.current);
  cur.current = null;
  const eps = cur.episodes;
  const first = eps.length > 0 ? eps[0] : null;
  const sum = (f: (e: EpisodeSummary) => number): number => eps.reduce((a, e) => a + f(e), 0);
  const nCalls = sum((e) => e.nCalls);
  const E = sum((e) => e.recalledUsd);
  const X = sum((e) => e.exposedUsd);
  const allCured = eps.length > 0 && eps.every((e) => e.outcome === 'cure');
  let rc: number | null = null;
  if (nCalls > 0) rc = allCured ? 1 : (E + X > 0 ? E / (E + X) : null);
  const st = cur.state;
  return {
    owner: cur.pos.owner,
    t_breach_ts: first ? first.tBreachTs : null,
    t_arm_ts: first ? first.tArmTs : null,
    t_sale_ts: first ? first.tSaleTs : null,
    breach_to_sale_s: first && first.tSaleTs !== null ? first.tSaleTs - first.tBreachTs : null,
    n_calls: nCalls,
    cured: nCalls > 0 ? allCured : null,
    cure_margin_usd: first ? first.cureMarginUsd : null,
    r_cure_usd: first ? first.rCureUsd : null,
    r_liq_usd: first ? first.rLiqUsd : null,
    recalled_usd: E,
    recall_rolled_back_usd: sum((e) => e.rolledBackUsd),
    raised_ltv_revert: cur.raisedLtvs.length > 0,
    conversion_revert_ban: cur.convBan,
    landing_ltv: first ? first.landingLtv : null,
    exposed_usd: X,
    exposed_consistent_usd: sum((e) => e.exposedConsistentUsd),
    rc,
    keeper_fee_usd: sum((e) => e.keeperRampUsd),
    stipend_usd: sum((e) => e.stipendUsd),
    protocol_fee_usd: sum((e) => e.protocolFeeUsd),
    transmuter_fee_usd: sum((e) => e.transmuterFeeUsd),
    cdt_stranded_usd: sum((e) => e.cdtStrandedUsd),
    liq_discount_usd: sum((e) => e.liqDiscountUsd),
    bad_debt_usd: sum((e) => e.badDebtUsd),
    venue_banned: cur.banned,
    episodes: eps,
    calls: cur.calls,
    raisedLtvRevertLtvs: cur.raisedLtvs,
    unpriceableTicks: cur.unpriceable,
    labels: [...cur.labels].sort(),
    finalState: { collateralUnits: st.collateralUnits, debtUsd: st.debtUsd, closed: st.closed, timerStartTs: st.timerStartTs,
      deployedTo: [...st.deployedTo] },
  };
}

/**
 * Run several positions over one price path, interleaved per tick in array order (the serve order), sharing
 * `venues` and one global ban book. Each position's deployedTo[] is `venues` in order; each venue must already
 * hold the position owner's claim (depositPrincipal = P), e.g. a synthetic CuratorVault built for the cell.
 */
export function runEpisodes(positions: readonly MembranePositionInit[], path: PricePath, cfg: MembraneConfig,
  venues: readonly RecallVenue[], saleModel: SaleModel, opts: EpisodeOptions = {}): EpisodeResult[] {
  const owners = new Set<string>();
  for (const p of positions) {
    if (owners.has(p.owner)) throw new Error(`runEpisodes: duplicate owner ${p.owner}`);
    owners.add(p.owner);
  }
  const bans = opts.bans ?? new Map<string, number>();
  const cursors = positions.map((p) => startCursor(p, venues, bans));
  let lastTs = -Infinity;
  for (const tick of path.ticks) {
    if (!(tick.ts >= lastTs)) throw new Error(`runEpisodes: ticks out of order at block ${tick.block}`);
    lastTs = tick.ts;
    for (const c of cursors) stepCursor(c, tick, cfg, venues, saleModel);
  }
  // Venues that state their own modeling assumptions (CuratorVault.assumptionLabels) add them to every result.
  const venueLabels: string[] = [];
  for (const v of venues) {
    const f = (v as unknown as { assumptionLabels?: () => string[] }).assumptionLabels;
    if (typeof f === 'function') venueLabels.push(...f.call(v).map((l) => `${v.id}:${l}`));
  }
  for (const c of cursors) for (const l of venueLabels) c.labels.add(l);
  return cursors.map(finishCursor);
}

/** One position over one price path (spec §4.1). */
export function runEpisode(position: MembranePositionInit, path: PricePath, cfg: MembraneConfig,
  venues: readonly RecallVenue[], saleModel: SaleModel, opts: EpisodeOptions = {}): EpisodeResult {
  return runEpisodes([position], path, cfg, venues, saleModel, opts)[0];
}
