// Cell aggregation and the clean-story test (spec §4.7 reporting rules, §11 step 6, §12 hypothesis log).
//
// A cell's replays vary only over cluster members and the keeper-latency grid (spec §7.1), so a cell aggregate is a
// median and range over those replays (§4.7), never a point. The clean-story test has four parts (§11 step 6):
//   Real          the position class existed on-chain at the event      → computable from the positions table;
//   Material      ΔSALR + calm_gap_bps_yr·h/365 > 0 under MR-DESIGN       → needs calm_gap_bps_yr (90 days of pre-event
//                 net yields) and SALR over the event (borrow-rate paths, collateral accretion): neither is offline;
//   Honest        exposed slice, fees and the calm gap next to the headline, under MR-DESIGN → the calm gap is missing;
//   One sentence  ≤ 25 words, owner sign-off                            → an owner step.
// So no cell can pass offline; each tested cell gets verdict 'incomplete' with the reason, never an invented number.

import type { Proxy, ReplayRow } from '../schema.ts';
import { median } from '../sources/util.ts';
import { maxProxy } from './paths.ts';
import type { HypothesisOut } from './rows.ts';

export interface Stat { median: number | null; min: number | null; max: number | null }

export function stat(xs: readonly number[]): Stat {
  if (xs.length === 0) return { median: null, min: null, max: null };
  let lo = Infinity;
  let hi = -Infinity;
  for (const x of xs) { if (x < lo) lo = x; if (x > hi) hi = x; }
  return { median: median(xs), min: lo, max: hi };
}

/** Borrower-side cost legs of a Membrane replay (USD): keeper ramp, stipend, protocol fee, sale discount, Transmuter fee,
 *  and the DV CDT stranded against the owner's claim (B7). Not SALR: no yield or borrow-cost legs. */
export function lossLegsUsd(r: ReplayRow): number {
  return r.keeper_fee_usd + r.stipend_usd + r.protocol_fee_usd + r.liq_discount_usd + r.transmuter_fee_usd + r.cdt_stranded_usd;
}

/** Equity at t0 of the replayed position: C − D = D/L − D (Membrane counterpart and incumbent alike). */
export function equityUsd(r: ReplayRow): number | null {
  return r.ltv > 0 ? r.size_usd / r.ltv - r.size_usd : null;
}

export interface CellAggregate {
  cell_key: string;
  first: ReplayRow;
  replays: number;
  members: number;
  infeasibleMembers: number;
  /** Replays with at least one keeper call. */
  breachedReplays: number;
  breachedMembers: number;
  /** Among replays with a call: all episodes cured. */
  curedReplays: number;
  raisedLtvRevertReplays: number;
  rolledBackReplays: number;
  bannedReplays: number;
  exposedUsd: Stat;
  exposedUsdBreached: Stat;
  recalledUsd: Stat;
  feesUsd: Stat;
  transmuterFeeUsd: Stat;
  lossBpsOfEquity: Stat;
  landingLtv: Stat;
  rc: Stat;
  breachToSaleS: Stat;
  badDebtUsdSum: number;
  proxy: Proxy;
}

export function aggregateCells(rows: readonly ReplayRow[]): Map<string, CellAggregate> {
  const groups = new Map<string, ReplayRow[]>();
  for (const r of rows) {
    const g = groups.get(r.cell_key);
    if (g) g.push(r); else groups.set(r.cell_key, [r]);
  }
  const out = new Map<string, CellAggregate>();
  for (const [k, rs] of groups) {
    const feas = rs.filter((r) => !r.infeasible);
    const breached = feas.filter((r) => r.n_calls > 0);
    const members = new Set(rs.map(memberOf));
    const breachedMembers = new Set(breached.map(memberOf));
    const infeasMembers = new Set(rs.filter((r) => r.infeasible).map(memberOf));
    let proxy: Proxy = 'none';
    for (const r of rs) proxy = maxProxy(proxy, r.proxy);
    out.set(k, {
      cell_key: k, first: rs[0], replays: feas.length, members: members.size, infeasibleMembers: infeasMembers.size,
      breachedReplays: breached.length, breachedMembers: breachedMembers.size,
      curedReplays: breached.filter((r) => r.cured === true).length,
      raisedLtvRevertReplays: breached.filter((r) => r.raised_ltv_revert).length,
      rolledBackReplays: breached.filter((r) => r.recall_rolled_back_usd > 0).length,
      bannedReplays: breached.filter((r) => r.venue_banned).length,
      exposedUsd: stat(feas.map((r) => r.exposed_usd)),
      exposedUsdBreached: stat(breached.map((r) => r.exposed_usd)),
      recalledUsd: stat(breached.map((r) => r.recalled_usd)),
      feesUsd: stat(breached.map((r) => r.keeper_fee_usd + r.stipend_usd + r.protocol_fee_usd)),
      transmuterFeeUsd: stat(breached.map((r) => r.transmuter_fee_usd)),
      lossBpsOfEquity: stat(feas.map((r) => { const e = equityUsd(r); return e && e > 0 ? (lossLegsUsd(r) / e) * 1e4 : 0; })),
      landingLtv: stat(breached.filter((r) => r.landing_ltv !== null).map((r) => r.landing_ltv as number)),
      rc: stat(breached.filter((r) => r.rc !== null).map((r) => r.rc as number)),
      breachToSaleS: stat(breached.filter((r) => r.breach_to_sale_s !== null).map((r) => r.breach_to_sale_s as number)),
      badDebtUsdSum: breached.reduce((a, r) => a + r.bad_debt_usd, 0),
      proxy,
    });
  }
  return out;
}

/** Member identity inside a cell: a member's rows share size_usd and ltv (two real positions with equal float debt AND
 *  LTV would merge; none do in the E4/E1 inputs). Replay ids hash the latency in, so they cannot serve. */
function memberOf(r: ReplayRow): string {
  return `${r.size_usd}|${r.ltv}`;
}

export type TestResult = 'pass' | 'fail' | 'incomplete';

export interface CleanStory {
  real: TestResult;
  material: TestResult;
  honest: TestResult;
  oneSentence: TestResult;
  verdict: 'pass' | 'near_miss' | 'miss' | 'incomplete';
  reason: string;
}

export const MATERIAL_INCOMPLETE_REASON =
  'Material needs calm_gap_bps_yr (Membrane carry vs incumbent loop net yield, 90 days before start_ts) and SALR over the event (borrow-rate paths, collateral accretion, unwind): none is in the offline sources';
export const HONEST_INCOMPLETE_REASON = 'Honest needs the calm-period gap beside the headline under MR-DESIGN; MR-DESIGN cells are not run offline';
export const ONE_SENTENCE_REASON = 'One sentence needs an owner-signed story';

/**
 * Score one cell. `real`: the incumbent position class existed at the event (true for every E4/E1 cell built from real
 * positions). With Material incomplete the verdict is 'incomplete' whatever the other parts say (spec §7.1 verdicts are
 * defined only when all four are known).
 */
export function cleanStory(real: boolean): CleanStory {
  return {
    real: real ? 'pass' : 'fail', material: 'incomplete', honest: 'incomplete', oneSentence: 'incomplete',
    verdict: real ? 'incomplete' : 'miss',
    reason: real ? `${MATERIAL_INCOMPLETE_REASON}; ${HONEST_INCOMPLETE_REASON}; ${ONE_SENTENCE_REASON}` : 'Real fails: the position class did not exist',
  };
}

function round(x: number | null, d = 6): number | null {
  return x === null ? null : Number(x.toFixed(d));
}
function rstat(s: Stat, d = 2): { median: number | null; min: number | null; max: number | null } {
  return { median: round(s.median, d), min: round(s.min, d), max: round(s.max, d) };
}

/** One rung-0 `hypotheses` row per tested cell (spec §12 "one hypotheses row per test"). */
export function cellHypothesis(a: CellAggregate, ts: number, prefix: string, extra: Record<string, unknown> = {}): HypothesisOut {
  const r = a.first;
  const cs = cleanStory(true);
  const result = {
    event: r.event_id, cluster: r.cluster_id, protocol: r.protocol, mechanism: r.mechanism, window_class: r.window_class,
    m_value: r.m_value, ltv_map: r.ltv_map, oracle: r.oracle_id, return_leg: r.return_leg, policy: r.policy_scenario,
    size_line: r.size_line, serve_rank: r.serve_rank, bound: r.bound, proxy: a.proxy,
    replays: a.replays, members: a.members, infeasible_members: a.infeasibleMembers, breached_members: a.breachedMembers,
    breached_replays: a.breachedReplays, cured_replays: a.curedReplays, raised_ltv_revert_replays: a.raisedLtvRevertReplays,
    exposed_usd: rstat(a.exposedUsd), exposed_usd_breached: rstat(a.exposedUsdBreached), recalled_usd: rstat(a.recalledUsd),
    fees_usd: rstat(a.feesUsd), transmuter_fee_usd: rstat(a.transmuterFeeUsd), loss_bps_of_equity: rstat(a.lossBpsOfEquity),
    landing_ltv: rstat(a.landingLtv, 6), rc: rstat(a.rc, 6), bad_debt_usd_sum: round(a.badDebtUsdSum, 2),
    tests: { real: cs.real, material: cs.material, honest: cs.honest, one_sentence: cs.oneSentence },
    ...extra,
  };
  return {
    hyp_id: `${prefix}:rung0:${a.cell_key}`, ts, rung: 0, change: 'baseline replay', cell_key: a.cell_key,
    result: JSON.stringify(result), verdict: cs.verdict, tier: 'n/a', notes: `no story recorded: ${cs.reason}`,
  };
}
