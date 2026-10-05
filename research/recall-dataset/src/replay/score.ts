// Cell aggregation and the clean-story test (spec §4.7 reporting rules, §11 step 6 and the "Clean-story test", §12
// hypothesis log, §7.1 `hypotheses`).
//
// A cell's replays vary only over cluster members and the keeper-latency grid (spec §7.1), so a cell aggregate is a
// median and range over those replays (§4.7). The clean-story test has four parts (§11):
//   Real          the position class existed on-chain at the event. Every cell here is built from real positions; a cell
//                 whose every member is infeasible at its M (L > M) has no Membrane position: it fails.
//   Material      ΔSALR + calm_gap_bps_yr·h/365 > 0 in every MR-DESIGN sibling (a-seed and a-track; both ov values when
//                 the cell's ov is n/a) that shares every other cell_key field. ΔSALR = SALR_membrane − SALR_incumbent of the
//                 same member (the incumbent cell of the same event and cluster); h = the cluster's holding_days_median.
//                 Per sibling, the margin is the median over its replays. With h unknown (E3) the test is decided only
//                 when ΔSALR and the calm gap share a sign (the margin then has that sign for every h ≥ 0); otherwise it
//                 is `incomplete`.
//   Honest        the exposed slice, the fees and the calm gap sit next to the headline under MR-DESIGN: passes when every
//                 sibling has SALR and the calm gap on its replays (the hypotheses result carries them beside X and fees).
//   One sentence  ≤ 25 words, owner-signed (spec §11): no sentence is signed, so it FAILS on every cell
//                 (ONE_SENTENCE_UNSIGNED). A cell whose three data tests pass is therefore a near_miss, never a pass,
//                 until the owner signs a sentence.
// Verdict (spec §7.1): pass = all four hold; near_miss = exactly one fails (Material by < 50 bps); miss otherwise. A cell
// whose Material or Honest test lacks inputs gets `incomplete` (a non-spec value, src/schema.ts), with the reason.

import type { HypothesisRow, HypothesisVerdict, Proxy, ReplayRow } from '../schema.ts';
import { median } from '../sources/util.ts';
import { ltvBand } from '../sources/clusters.ts';
import { NEAR_MISS_MATERIAL_BPS } from '../incumbents/salr.ts';
import { BORROW_LTV_GAP } from '../membrane/params.ts';
import { maxProxy } from './paths.ts';
import { cellKeyHash } from './rows.ts';

export interface Stat { median: number | null; min: number | null; max: number | null }

export function stat(xs: readonly number[]): Stat {
  if (xs.length === 0) return { median: null, min: null, max: null };
  let lo = Infinity;
  let hi = -Infinity;
  for (const x of xs) { if (x < lo) lo = x; if (x > hi) hi = x; }
  return { median: median(xs), min: lo, max: hi };
}

/** Borrower-side cost legs of a Membrane replay (USD). Not SALR: no yield or borrow-cost legs. */
export function lossLegsUsd(r: ReplayRow): number {
  return r.keeper_fee_usd + r.stipend_usd + r.protocol_fee_usd + r.liq_discount_usd + r.transmuter_fee_usd + r.cdt_stranded_usd;
}

/** Equity at the start of the replayed position: C − D = D/L − D. */
export function equityUsd(r: ReplayRow): number | null {
  return r.ltv > 0 ? r.size_usd / r.ltv - r.size_usd : null;
}

/** The cell's dims recomputed from a row (the hash must equal row.cell_key; checked by the tests). */
export function cellDimsOfRow(r: ReplayRow, override: Partial<Pick<ReplayRow, 'rate_scenario' | 'ov_scenario' | 'stress_scenario'>> = {}): Parameters<typeof cellKeyHash>[0] {
  const band = r.m_value !== null ? ltvBand(r.m_value, r.ltv) : ltvBand(r.ltv, r.ltv);
  return {
    mechanism: r.mechanism, return_leg: r.return_leg, stress_scenario: override.stress_scenario ?? r.stress_scenario,
    bond_scenario: r.bond_scenario, event_id: r.event_id, cluster_id: r.cluster_id, protocol: r.protocol, collateral: r.collateral,
    venue_id: r.venue_id, curator_vault_id: r.curator_vault_id, ltv_band: band, ltv_map: r.ltv_map, size_line: r.size_line,
    serve_rank: r.serve_rank, window_class: r.window_class, m_used: r.m_used, oracle_id: r.oracle_id,
    rate_scenario: override.rate_scenario ?? r.rate_scenario, ov_scenario: override.ov_scenario ?? r.ov_scenario,
    tm_scenario: r.tm_scenario, policy_scenario: r.policy_scenario, borrower_policy: r.borrower_policy, fill_rule: r.fill_rule, bound: r.bound,
  };
}

/** Family key: every cell_key field but the rate scenario's (rate, stress, ov). */
export function familyKey(r: ReplayRow): string {
  return cellKeyHash(cellDimsOfRow(r, { rate_scenario: 'n/a', ov_scenario: 'n/a', stress_scenario: 'n/a' }));
}

export interface CellAggregate {
  cell_key: string;
  family: string;
  first: ReplayRow;
  replays: number;
  members: number;
  infeasibleMembers: number;
  breachedReplays: number;
  breachedMembers: number;
  /** Feasible replays whose counterpart starts above B = M − 3pp (L₀ > B, spec §11 step 3; feasible on master, OQ-16). */
  aboveBReplays: number;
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
  salrBps: Stat;
  calmGapBpsYr: Stat;
  deltaSalrBps: Stat;
  /** Per replay (feasible): ΔSALR and the calm gap (null when missing). */
  deltas: (number | null)[];
  gaps: (number | null)[];
  holdingDays: number | null;
  proxy: Proxy;
}

/** Member identity inside a cell: a member's rows share size_usd and ltv (replay ids hash the latency in). */
function memberOf(r: ReplayRow): string {
  return `${r.size_usd}|${r.ltv}`;
}

export function aggregateCells(rows: readonly ReplayRow[], delta: ReadonlyMap<string, number> = new Map()): Map<string, CellAggregate> {
  const groups = new Map<string, ReplayRow[]>();
  for (const r of rows) {
    const g = groups.get(r.cell_key);
    if (g) g.push(r); else groups.set(r.cell_key, [r]);
  }
  const out = new Map<string, CellAggregate>();
  for (const [k, rs] of groups) {
    const feas = rs.filter((r) => !r.infeasible);
    const breached = feas.filter((r) => r.n_calls > 0);
    let proxy: Proxy = 'none';
    for (const r of rs) proxy = maxProxy(proxy, r.proxy);
    const deltas = feas.map((r) => delta.get(r.replay_id) ?? null);
    const gaps = feas.map((r) => r.calm_gap_bps_yr);
    out.set(k, {
      cell_key: k, family: rs[0]!.protocol === 'membrane' ? familyKey(rs[0]!) : k, first: rs[0]!, replays: feas.length,
      members: new Set(rs.map(memberOf)).size, infeasibleMembers: new Set(rs.filter((r) => r.infeasible).map(memberOf)).size,
      breachedReplays: breached.length, breachedMembers: new Set(breached.map(memberOf)).size,
      aboveBReplays: feas.filter((r) => r.m_value !== null && r.ltv > r.m_value - BORROW_LTV_GAP + 1e-12).length,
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
      salrBps: stat(feas.filter((r) => r.salr_bps !== null).map((r) => r.salr_bps as number)),
      calmGapBpsYr: stat(gaps.filter((x): x is number => x !== null)),
      deltaSalrBps: stat(deltas.filter((x): x is number => x !== null)),
      deltas, gaps, holdingDays: rs[0]!.holding_days_median, proxy,
    });
  }
  return out;
}

export type TestResult = 'pass' | 'fail' | 'incomplete';

export interface MaterialResult {
  result: TestResult;
  /** Worst sibling margin (bps): the median margin per sibling, minimum over siblings; null when not computable. */
  marginBps: number | null;
  siblings: { cell_key: string; rate: string; ov: string; marginBps: number | null; deltaMedian: number | null; gapMedian: number | null; decided: TestResult }[];
  reason: string;
  /** The MR-DESIGN-a-seed sibling the hypothesis row records (spec §11: its ov0 cell when this cell's ov is n/a). */
  seedCellKey: string | null;
}

export interface CleanStory {
  real: TestResult;
  material: MaterialResult;
  honest: TestResult;
  oneSentence: TestResult;
  verdict: Exclude<HypothesisVerdict, 'n/a'>;
  reason: string;
}

/** No owner-signed sentence exists for any cell (spec §11 "One sentence ... signed off by the owner"). */
export const ONE_SENTENCE_UNSIGNED = 'One sentence: no owner-signed sentence (the release drafts none); the test fails until the owner signs one';

/** Material for one sibling cell: median margin when h is known; sign logic on the medians when it is not. */
export function siblingMaterial(a: CellAggregate): { decided: TestResult; marginBps: number | null; deltaMedian: number | null; gapMedian: number | null } {
  const pairs: { d: number; g: number }[] = [];
  for (let i = 0; i < a.deltas.length; i++) {
    const d = a.deltas[i];
    const g = a.gaps[i];
    if (d === null || d === undefined || g === null || g === undefined) return { decided: 'incomplete', marginBps: null, deltaMedian: null, gapMedian: null };
    pairs.push({ d, g });
  }
  if (pairs.length === 0) return { decided: 'incomplete', marginBps: null, deltaMedian: null, gapMedian: null };
  const dm = median(pairs.map((p) => p.d))!;
  const gm = median(pairs.map((p) => p.g))!;
  const h = a.holdingDays;
  if (h !== null) {
    const m = median(pairs.map((p) => p.d + (p.g * h) / 365))!;
    return { decided: m > 0 ? 'pass' : 'fail', marginBps: m, deltaMedian: dm, gapMedian: gm };
  }
  if (dm > 0 && gm >= 0) return { decided: 'pass', marginBps: dm, deltaMedian: dm, gapMedian: gm };
  if (dm <= 0 && gm <= 0) return { decided: 'fail', marginBps: dm, deltaMedian: dm, gapMedian: gm };
  return { decided: 'incomplete', marginBps: null, deltaMedian: dm, gapMedian: gm };
}

/** The Material test of a cell, on its MR-DESIGN siblings in `family`. */
export function materialTest(a: CellAggregate, family: readonly CellAggregate[]): MaterialResult {
  const ov = a.first.ov_scenario;
  const need: { rate: 'MR-DESIGN-a-seed' | 'MR-DESIGN-a-track'; ov: 'ov0' | 'ova' }[] = [];
  for (const rate of ['MR-DESIGN-a-seed', 'MR-DESIGN-a-track'] as const) {
    for (const o of ov === 'n/a' ? (['ov0', 'ova'] as const) : [ov as 'ov0' | 'ova']) need.push({ rate, ov: o });
  }
  const sib: MaterialResult['siblings'] = [];
  for (const n of need) {
    const c = family.find((x) => x.first.rate_scenario === n.rate && x.first.ov_scenario === n.ov);
    if (!c) {
      // E1 has no MR-DESIGN cells in any grid (no E1 SALR or calm history is built); E4 / E3 siblings exist in --grid=full.
      const why = a.first.event_id === 'EV-1' ? 'no MR-DESIGN sibling exists for EV-1 (E1 SALR and calm history are not built; no grid writes one)'
        : `MR-DESIGN sibling ${n.rate}/${n.ov} is not in the release grid (--grid=full writes it)`;
      return { result: 'incomplete', marginBps: null, siblings: sib, seedCellKey: null, reason: `Material: ${why}` };
    }
    const m = siblingMaterial(c);
    sib.push({ cell_key: c.cell_key, rate: n.rate, ov: n.ov, marginBps: m.marginBps, deltaMedian: m.deltaMedian, gapMedian: m.gapMedian, decided: m.decided });
  }
  const seed = sib.find((s) => s.rate === 'MR-DESIGN-a-seed' && s.ov === (ov === 'n/a' ? 'ov0' : ov));
  const seedCellKey = seed ? seed.cell_key : null;
  if (sib.some((s) => s.decided === 'incomplete')) {
    const why = sib.some((s) => s.deltaMedian === null) ? 'SALR or the calm gap is missing on a sibling' : 'ΔSALR and the calm gap differ in sign and holding days are unknown';
    return { result: 'incomplete', marginBps: null, siblings: sib, seedCellKey, reason: `Material: ${why}` };
  }
  const worst = Math.min(...sib.map((s) => s.marginBps as number));
  const pass = sib.every((s) => s.decided === 'pass');
  return { result: pass ? 'pass' : 'fail', marginBps: worst, siblings: sib, seedCellKey,
    reason: pass ? 'Material passes in every MR-DESIGN sibling' : `Material fails (worst sibling margin ${worst.toFixed(1)} bps)` };
}

/** The status note a policy's hypothesis rows carry first (spec §14): what it is and that it is not built. */
export const POLICY_STATUS_NOTE: Readonly<Partial<Record<ReplayRow['policy_scenario'], string>>> = {
  recall_to_B: 'recall_to_B: owner direction 2026-10-05 (OQ-18), not built; the ask D − B·C, pre-fee, no dMin floor',
  recall_to_cure: 'recall_to_cure: counterfactual lower bound, not built; the ask sized to land at M after the cure-lane fees',
};

/** Score one Membrane cell against the clean-story test. */
export function cleanStory(a: CellAggregate, family: readonly CellAggregate[]): CleanStory {
  const real: TestResult = a.replays > 0 ? 'pass' : 'fail';
  const material = real === 'pass' ? materialTest(a, family)
    : { result: 'fail' as const, marginBps: null, siblings: [], seedCellKey: null, reason: 'Real fails: every member is infeasible at this M (no Membrane position)' };
  const honest: TestResult = material.siblings.length > 0 && material.siblings.every((s) => s.deltaMedian !== null && s.gapMedian !== null) ? 'pass' : 'incomplete';
  const oneSentence: TestResult = 'fail';
  let verdict: CleanStory['verdict'];
  let reason: string;
  if (real === 'fail') { verdict = 'miss'; reason = material.reason; }
  else if (material.result === 'incomplete') { verdict = 'incomplete'; reason = material.reason; }
  else if (honest === 'incomplete') { verdict = 'incomplete'; reason = 'Honest: the calm gap is missing on a sibling'; }
  else {
    // One sentence always fails (unsigned), so a Material fail makes two failures: a miss (spec §7.1). The 50 bps
    // near-miss allowance for Material applies once a sentence is signed (materialNearMiss records it meanwhile).
    if (material.result === 'pass') { verdict = 'near_miss'; reason = `data tests pass; ${ONE_SENTENCE_UNSIGNED}`; }
    else { verdict = 'miss'; reason = `${material.reason}; ${ONE_SENTENCE_UNSIGNED}`; }
  }
  return { real, material, honest, oneSentence, verdict, reason };
}

/** Material fails by less than NEAR_MISS_MATERIAL_BPS (50 bps of equity): the spec §7.1 near-miss allowance. */
export function materialNearMiss(m: MaterialResult): boolean {
  return m.result === 'fail' && m.marginBps !== null && m.marginBps > -NEAR_MISS_MATERIAL_BPS;
}

function round(x: number | null, d = 6): number | null {
  return x === null ? null : Number(x.toFixed(d));
}
function rstat(s: Stat, d = 2): { median: number | null; min: number | null; max: number | null } {
  return { median: round(s.median, d), min: round(s.min, d), max: round(s.max, d) };
}

/** Group Membrane cell aggregates by family (for sibling lookups). */
export function families(aggs: ReadonlyMap<string, CellAggregate>): Map<string, CellAggregate[]> {
  const f = new Map<string, CellAggregate[]>();
  for (const a of aggs.values()) {
    if (a.first.protocol !== 'membrane') continue;
    const x = f.get(a.family) ?? [];
    x.push(a);
    f.set(a.family, x);
  }
  return f;
}

/**
 * One rung-0 `hypotheses` row per tested cell (spec §12). `cell_key` records the MR-DESIGN-a-seed sibling the Material
 * test used (spec §11), or the cell itself when no sibling exists; `result.tested_cell_key` is always the cell itself.
 */
export function cellHypothesis(a: CellAggregate, fam: readonly CellAggregate[], ts: number, prefix: string, extra: Record<string, unknown> = {}): HypothesisRow {
  const r = a.first;
  const cs = cleanStory(a, fam);
  const result = {
    tested_cell_key: a.cell_key, event: r.event_id, cluster: r.cluster_id, protocol: r.protocol, mechanism: r.mechanism,
    window_class: r.window_class, m_value: r.m_value, ltv_map: r.ltv_map, oracle: r.oracle_id, return_leg: r.return_leg,
    rate_scenario: r.rate_scenario, ov_scenario: r.ov_scenario, stress_scenario: r.stress_scenario, bond_scenario: r.bond_scenario,
    policy: r.policy_scenario, tm: r.tm_scenario, fill_rule: r.fill_rule, size_line: r.size_line, serve_rank: r.serve_rank,
    venue: r.venue_id, bound: r.bound, proxy: a.proxy, replays: a.replays, members: a.members, infeasible_members: a.infeasibleMembers,
    l0_above_b_replays: a.aboveBReplays,
    breached_members: a.breachedMembers, breached_replays: a.breachedReplays, cured_replays: a.curedReplays,
    raised_ltv_revert_replays: a.raisedLtvRevertReplays, exposed_usd: rstat(a.exposedUsd), exposed_usd_breached: rstat(a.exposedUsdBreached),
    recalled_usd: rstat(a.recalledUsd), fees_usd: rstat(a.feesUsd), transmuter_fee_usd: rstat(a.transmuterFeeUsd),
    loss_bps_of_equity: rstat(a.lossBpsOfEquity), landing_ltv: rstat(a.landingLtv, 6), rc: rstat(a.rc, 6),
    bad_debt_usd_sum: round(a.badDebtUsdSum, 2), salr_bps: rstat(a.salrBps), calm_gap_bps_yr: rstat(a.calmGapBpsYr),
    delta_salr_bps: rstat(a.deltaSalrBps), holding_days_median: round(a.holdingDays, 3),
    tests: { real: cs.real, material: cs.material.result, honest: cs.honest, one_sentence: cs.oneSentence },
    material_near_miss: materialNearMiss(cs.material),
    material: { margin_bps: round(cs.material.marginBps, 2), siblings: cs.material.siblings.map((s) => ({ ...s, marginBps: round(s.marginBps, 2), deltaMedian: round(s.deltaMedian, 2), gapMedian: round(s.gapMedian, 2) })) },
    ...extra,
  };
  const seed = cs.material.seedCellKey;
  let notes: string;
  if (cs.verdict === 'near_miss') {
    const s = cs.material.siblings.find((x) => x.cell_key === seed);
    notes = `unsigned: no owner-signed sentence. Candidate numbers (master/carry per return_leg, MR-DESIGN a-seed): ΔSALR ${s?.deltaMedian?.toFixed(0)} bps over ${r.event_id}, calm gap ${s?.gapMedian?.toFixed(0)} bps/yr, Material margin ${cs.material.marginBps?.toFixed(0)} bps (worst sibling); exposed slice median ${a.exposedUsd.median?.toFixed(0)} USD, fees median ${(a.feesUsd.median ?? 0).toFixed(0)} USD`;
  } else notes = `no story: ${cs.reason}`;
  // spec §14: a recall_to_B row is the owner's direction (OQ-18), never today's Membrane behaviour; say so on every row.
  const status = POLICY_STATUS_NOTE[r.policy_scenario];
  if (status) notes = `${status}; ${notes}`;
  // Policy counterfactuals are rung-7 mechanism candidates (spec §8.2, §12); every other cell is a rung-0 replay.
  const counterfactual = r.policy_scenario !== 'baseline';
  return {
    hyp_id: `${prefix}:rung${counterfactual ? 7 : 0}:${a.cell_key}`, ts, rung: counterfactual ? 7 : 0,
    change: counterfactual ? `policy:${r.policy_scenario}` : 'baseline replay', cell_key: seed ?? a.cell_key,
    result: JSON.stringify(result), verdict: cs.verdict, tier: 'n/a', notes,
  };
}
