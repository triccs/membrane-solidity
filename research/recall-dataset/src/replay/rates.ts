// Membrane borrow-rate scenarios (spec §4.6), SALR over an event (§4.5) and the calm-period gap (§11 "Material").
//
// What each scenario charges a Membrane carry whose whole debt is deployed (P = D, the §11 step 3 counterpart):
//   MR-CODE    (master 32056e97)  covered debt accrues 0 (Cdp._accruePosition STEP 1b, Cdp.sol:5975-5996); D − P = 0, so
//                                 no segment rate applies; the vault's protocol leg is 0 (no declareRate at deploy).
//   MR-CARRY   (carry 236cdf97)   covered debt 0%; the R16 stress surcharge is (D − P)·Δ∫s/YEAR (Cdp.sol:5027-5040,
//                                 5092-5111 @ 236cdf97): its base D − P is 0 here, so every stress_scenario charges 0. The
//                                 vault's protocol leg is min(declaredApr·AUM·Δt/YEAR, realized gain) (CuratorVault.sol:
//                                 959-1050 @ 236cdf97), declaredApr by ov_scenario: ov0 = 0, ova = 1% (the a-seed value).
//   MR-DESIGN  (board CS-3 v2; built on neither base; counterfactual)  deployed debt P pays max(0, a − o_v); undeployed
//                                 D − P pays a (0 here). o_v = min(declaredApr, the external venue's gross supply APR),
//                                 declaredApr ∈ {0 (ov0), a(t) (ova)}; the protocol leg = o_v on the vault's AUM.
//                                 a-seed: a = 1% held. a-track: a = clamp(1% + 0.17·(y(t) − y₀), 0, 100%), y = the external
//                                 venue's supply APR, y₀ its value at the event's start block.
// The engine does not accrue debt inside an event (RATE_NOT_IN_ENGINE): every rate scenario of a cell shares one engine
// run, and the scenario enters SALR and the calm gap only. The largest LTV drift this ignores is reported per event.

import type { BondScenario, OvScenario, RateScenario, ReturnLeg, StressScenario } from '../schema.ts';
import { SECONDS_PER_YEAR } from '../venues/math.ts';

// ---------------------------------------------------------------------------------------------------------------
// Named constants
// ---------------------------------------------------------------------------------------------------------------

/** MR-DESIGN genesis seed `a` = 1% (CuratorRegistry.sol:163-167,437 genesis avoidance rate; spec §4.6 "a-seed"). */
export const A_SEED_APR = 0.01;
/** MR-DESIGN a-track slope 0.17 (provisional, pre-T5 simulator figure; AGENT_BOARD.md:723-731; spec §4.6). */
export const A_TRACK_SLOPE = 0.17;
/** a-track clamp [0, 100%] (spec §4.6). */
export const A_TRACK_MIN = 0;
export const A_TRACK_MAX = 1;
/** MR-CARRY `ova` declared protocol rate: 1%, "the a-seed value" (spec §4.6). */
export const CARRY_OVA_DECLARED_APR = A_SEED_APR;
/**
 * Share of the synthetic vault's assets that earn the external venue's yield: the DV keeps bufferBps = 500 out of the
 * venue (DeploymentVaultBase.sol:254-255; half USDC idle, half pre-converted CDT), and the b0 CuratorVault holds no idle
 * (spec §6.1). So 95% of P earns y.
 */
export const DV_YIELDING_SHARE = 0.95;
/** The engine holds debt flat inside an event; rate scenarios enter SALR / calm gap only (spec §4.6 runs them as labels). */
export const RATE_NOT_IN_ENGINE = 'rate_scenario_in_salr_only' as const;

// ---------------------------------------------------------------------------------------------------------------
// Scenario variants
// ---------------------------------------------------------------------------------------------------------------

export interface RateVariant {
  rate_scenario: RateScenario;
  stress_scenario: StressScenario;
  bond_scenario: BondScenario;
  ov_scenario: OvScenario;
}

export function variantKey(v: RateVariant): string {
  return `${v.rate_scenario}/${v.stress_scenario}/${v.bond_scenario}/${v.ov_scenario}`;
}

/** The base scenario of each leg (spec §4.6): MR-CODE on master; MR-CARRY, stress off, carry_code, ov0 on carry. */
export const BASE_VARIANT: Readonly<Record<'master' | 'carry', RateVariant>> = {
  master: { rate_scenario: 'MR-CODE', stress_scenario: 'n/a', bond_scenario: 'none', ov_scenario: 'n/a' },
  carry: { rate_scenario: 'MR-CARRY', stress_scenario: 'off', bond_scenario: 'carry_code', ov_scenario: 'ov0' },
};

/**
 * Every scenario a leg allows (spec §4.6), as the release writes them. Two dimensions are written at one value, each
 * because the other values give identical rows on every counterpart this dataset builds (a code fact, not a choice):
 *  - stress_scenario gate_u95 / gate_u100: the surcharge base is D − P = 0 (MR-CARRY above), so they equal `off`;
 *  - bond_scenario carry_design: the bonds act only on a realized venue loss, and no replay realizes one.
 * `--grid=full` writes them anyway (FULL_RATE_VARIANTS).
 */
export const RATE_VARIANTS: Readonly<Record<'master' | 'carry', readonly RateVariant[]>> = {
  master: [
    BASE_VARIANT.master,
    { rate_scenario: 'MR-DESIGN-a-seed', stress_scenario: 'n/a', bond_scenario: 'none', ov_scenario: 'ov0' },
    { rate_scenario: 'MR-DESIGN-a-seed', stress_scenario: 'n/a', bond_scenario: 'none', ov_scenario: 'ova' },
    { rate_scenario: 'MR-DESIGN-a-track', stress_scenario: 'n/a', bond_scenario: 'none', ov_scenario: 'ov0' },
    { rate_scenario: 'MR-DESIGN-a-track', stress_scenario: 'n/a', bond_scenario: 'none', ov_scenario: 'ova' },
  ],
  carry: [
    BASE_VARIANT.carry,
    { rate_scenario: 'MR-CARRY', stress_scenario: 'off', bond_scenario: 'carry_code', ov_scenario: 'ova' },
    { rate_scenario: 'MR-DESIGN-a-seed', stress_scenario: 'n/a', bond_scenario: 'carry_code', ov_scenario: 'ov0' },
    { rate_scenario: 'MR-DESIGN-a-seed', stress_scenario: 'n/a', bond_scenario: 'carry_code', ov_scenario: 'ova' },
    { rate_scenario: 'MR-DESIGN-a-track', stress_scenario: 'n/a', bond_scenario: 'carry_code', ov_scenario: 'ov0' },
    { rate_scenario: 'MR-DESIGN-a-track', stress_scenario: 'n/a', bond_scenario: 'carry_code', ov_scenario: 'ova' },
  ],
};

/** Every §4.6 combination (the full grid). */
export const FULL_RATE_VARIANTS: Readonly<Record<'master' | 'carry', readonly RateVariant[]>> = {
  master: RATE_VARIANTS.master,
  carry: (() => {
    const out: RateVariant[] = [];
    for (const bond of ['carry_code', 'carry_design'] as const) {
      for (const stress of ['off', 'gate_u95', 'gate_u100'] as const) for (const ov of ['ov0', 'ova'] as const) {
        out.push({ rate_scenario: 'MR-CARRY', stress_scenario: stress, bond_scenario: bond, ov_scenario: ov });
      }
      for (const r of ['MR-DESIGN-a-seed', 'MR-DESIGN-a-track'] as const) for (const ov of ['ov0', 'ova'] as const) {
        out.push({ rate_scenario: r, stress_scenario: 'n/a', bond_scenario: bond, ov_scenario: ov });
      }
    }
    return out;
  })(),
};

export function isDesign(v: RateVariant): boolean {
  return v.rate_scenario === 'MR-DESIGN-a-seed' || v.rate_scenario === 'MR-DESIGN-a-track';
}

/** Which return legs a scenario allows (spec §4.6). */
export function scenarioAllowsLeg(r: RateScenario, leg: ReturnLeg): boolean {
  if (r === 'MR-CODE') return leg === 'master';
  if (r === 'MR-CARRY') return leg === 'carry' || leg === 'dex_nonusdc';
  return r === 'MR-DESIGN-a-seed' || r === 'MR-DESIGN-a-track';
}

// ---------------------------------------------------------------------------------------------------------------
// Step series (piecewise-constant APR in force from each step's ts)
// ---------------------------------------------------------------------------------------------------------------

export interface AprStep { ts: number; apr: number }

/** Sort, drop duplicates (last wins) and check. */
export function stepSeries(steps: readonly AprStep[]): AprStep[] {
  const s = [...steps].sort((a, b) => a.ts - b.ts);
  const out: AprStep[] = [];
  for (const x of s) {
    if (!Number.isFinite(x.apr) || !Number.isFinite(x.ts)) throw new Error('rates: non-finite step');
    if (out.length && out[out.length - 1]!.ts === x.ts) out[out.length - 1] = x;
    else out.push(x);
  }
  if (out.length === 0) throw new Error('rates: empty step series');
  return out;
}

/** The APR in force at ts (the last step at or before ts; the first step before the series starts). */
export function aprAt(s: readonly AprStep[], ts: number): number {
  let lo = 0;
  let hi = s.length - 1;
  if (ts < s[0]!.ts) return s[0]!.apr;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (s[mid]!.ts <= ts) lo = mid; else hi = mid - 1;
  }
  return s[lo]!.apr;
}

/**
 * F(t1, t2) = ∫_{t1}^{t2} f(apr(t)) dt / YEAR for one step series and one f, by prefix sums (O(log n) per query).
 * Before the first step the first APR applies; after the last step the last APR.
 */
export type Integral = (t1: number, t2: number) => number;

export function makeIntegral(s: readonly AprStep[], f: (apr: number) => number = (a) => a): Integral {
  const n = s.length;
  const fv = s.map((x) => f(x.apr));
  const pre = new Float64Array(n);
  for (let k = 1; k < n; k++) pre[k] = pre[k - 1]! + fv[k - 1]! * (s[k]!.ts - s[k - 1]!.ts);
  const F = (t: number): number => {
    if (t <= s[0]!.ts) return -fv[0]! * (s[0]!.ts - t);
    let lo = 0;
    let hi = n - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (s[mid]!.ts <= t) lo = mid; else hi = mid - 1;
    }
    return pre[lo]! + fv[lo]! * (t - s[lo]!.ts);
  };
  return (t1: number, t2: number): number => (t2 > t1 ? (F(t2) - F(t1)) / SECONDS_PER_YEAR : 0);
}

/** ∫_{t1}^{t2} f(apr(t)) dt / YEAR (one-off; build a makeIntegral for repeated queries). */
export function integrate(s: readonly AprStep[], t1: number, t2: number, f: (apr: number) => number = (a) => a): number {
  return makeIntegral(s, f)(t1, t2);
}

/** Time-weighted mean of a series over [t1, t2]. */
export function meanOver(s: readonly AprStep[], t1: number, t2: number): number {
  return (integrate(s, t1, t2) * SECONDS_PER_YEAR) / (t2 - t1);
}

// ---------------------------------------------------------------------------------------------------------------
// The scenario's rates at one instant
// ---------------------------------------------------------------------------------------------------------------

/** a(t) for a scenario, given the venue supply APR y and its start value y₀. null for non-MR-DESIGN scenarios. */
export function aOf(r: RateScenario, y: number, y0: number): number | null {
  if (r === 'MR-DESIGN-a-seed') return A_SEED_APR;
  if (r === 'MR-DESIGN-a-track') return Math.min(A_TRACK_MAX, Math.max(A_TRACK_MIN, A_SEED_APR + A_TRACK_SLOPE * (y - y0)));
  return null;
}

export interface ScenarioRates {
  /** APR the borrower pays on its (deployed) debt. */
  debtApr: number;
  /** APR the vault pays its protocol leg on the borrower's claim (before the MR-CARRY realized-gain cap). */
  legApr: number;
}

/** The scenario's debt and protocol-leg APR at venue supply APR y (start value y₀), for P = D (fully deployed). */
export function scenarioRates(v: RateVariant, y: number, y0: number): ScenarioRates {
  switch (v.rate_scenario) {
    case 'MR-CODE': return { debtApr: 0, legApr: 0 };
    case 'MR-CARRY': return { debtApr: 0, legApr: v.ov_scenario === 'ova' ? CARRY_OVA_DECLARED_APR : 0 };
    case 'MR-DESIGN-a-seed': case 'MR-DESIGN-a-track': {
      const a = aOf(v.rate_scenario, y, y0) as number;
      const declared = v.ov_scenario === 'ova' ? a : 0;
      const ov = Math.min(declared, Math.max(0, y));
      return { debtApr: Math.max(0, a - ov), legApr: ov };
    }
    case 'n/a': throw new Error('rates: scenario n/a on a Membrane line');
  }
}

// ---------------------------------------------------------------------------------------------------------------
// SALR (spec §4.5): realized bps of starting equity over [start_ts, end_ts], not annualized
// ---------------------------------------------------------------------------------------------------------------

/** The scenario's integrals over one venue-APR series (build once per series and variant: scenarioIntegrals). */
export interface ScenarioIntegrals {
  variant: RateVariant;
  /** ∫ 0.95·y dt / YEAR: the yield fraction earned on the claim. */
  venueYield: Integral;
  /** ∫ debtApr dt / YEAR on the debt. */
  debt: Integral;
  /** ∫ legApr dt / YEAR on the claim. */
  leg: Integral;
}

export function scenarioIntegrals(venueApr: readonly AprStep[], y0: number, v: RateVariant): ScenarioIntegrals {
  return {
    variant: v,
    venueYield: makeIntegral(venueApr, (y) => DV_YIELDING_SHARE * y),
    debt: makeIntegral(venueApr, (y) => scenarioRates(v, y, y0).debtApr),
    leg: makeIntegral(venueApr, (y) => scenarioRates(v, y, y0).legApr),
  };
}

export interface MembraneSalrInput {
  /** Collateral units at the start and end of the replay (fees and sales reduce them). */
  unitsStart: number;
  unitsEnd: number;
  /** NAV of one collateral unit (USD) at start and end (spec §6.4 nav_px_usd). */
  navStart: number;
  navEnd: number;
  /** Owner's claim on the vault (USD) at the start (P) and end (after recalls, burns and stranded CDT). */
  claimStart: number;
  claimEnd: number;
  /** Debt (USD) at the start and end of the engine run. */
  debtStart: number;
  debtEnd: number;
  /** When the claim and the debt changed (first committed call); null if never. */
  changeTs: number | null;
  startTs: number;
  endTs: number;
  rates: ScenarioIntegrals;
}

export interface SalrParts {
  salrBps: number;
  equityStartUsd: number;
  markUsd: number;
  claimChangeUsd: number;
  debtChangeUsd: number;
  venueYieldUsd: number;
  borrowCostUsd: number;
  protocolLegUsd: number;
}

/** SALR of a Membrane carry replay: equity = C + claim(P) − D, marked at NAV, plus the scenario's flows. */
export function membraneSalr(i: MembraneSalrInput): SalrParts {
  const equityStart = i.unitsStart * i.navStart + i.claimStart - i.debtStart;
  if (!(equityStart > 0)) throw new Error(`membraneSalr: starting equity ${equityStart} must be > 0`);
  const tc = i.changeTs === null ? i.endTs : Math.min(Math.max(i.changeTs, i.startTs), i.endTs);
  const r = i.rates;
  const venueYield = r.venueYield(i.startTs, tc) * i.claimStart + r.venueYield(tc, i.endTs) * i.claimEnd;
  let leg = r.leg(i.startTs, tc) * i.claimStart + r.leg(tc, i.endTs) * i.claimEnd;
  // MR-CARRY: the protocol leg never exceeds the realized gain (carry CuratorVault.sol:959-1050).
  if (r.variant.rate_scenario === 'MR-CARRY') leg = Math.min(leg, Math.max(0, venueYield));
  const borrow = r.debt(i.startTs, tc) * i.debtStart + r.debt(tc, i.endTs) * i.debtEnd;
  const mark = i.unitsEnd * i.navEnd - i.unitsStart * i.navStart;
  const equityEnd = i.unitsEnd * i.navEnd + i.claimEnd + venueYield - leg - i.debtEnd - borrow;
  return {
    salrBps: ((equityEnd - equityStart) / equityStart) * 1e4, equityStartUsd: equityStart, markUsd: mark,
    claimChangeUsd: i.claimEnd - i.claimStart, debtChangeUsd: i.debtEnd - i.debtStart, venueYieldUsd: venueYield,
    borrowCostUsd: borrow, protocolLegUsd: leg,
  };
}

/** SALR of an incumbent loop from its equity marks (spec §4.5): (equity_end − equity_start + net cash out)/equity_start. */
export function incumbentSalrBps(equityStartUsd: number, equityEndUsd: number, netCashOutUsd = 0): number {
  if (!(equityStartUsd > 0)) throw new Error(`incumbentSalrBps: equity_start ${equityStartUsd} must be > 0`);
  return ((equityEndUsd - equityStartUsd + netCashOutUsd) / equityStartUsd) * 1e4;
}

// ---------------------------------------------------------------------------------------------------------------
// Calm-period gap (spec §11 Material): bps of equity per year, averaged over the calm window
// ---------------------------------------------------------------------------------------------------------------

/** One calm observation (a day): the rates in force. */
export interface CalmPoint {
  ts: number;
  /** Collateral yield APR (PT implied APY, sUSDe accretion, 0 for USDe). */
  collateralApr: number;
  /** The incumbent's borrow APR. */
  borrowApr: number;
  /** The Membrane venue's supply APR (y). */
  venueApr: number;
}

export interface CalmGapInput {
  /** Equity (USD) — the same on both sides by construction (C = C_i − D_i). */
  equityUsd: number;
  /** Incumbent loop LTV L_i (C_i = E/(1 − L_i), D_i = L_i·C_i). */
  incumbentLtv: number;
  /** Membrane carry LTV L (C = E, D = P = L·E). */
  membraneLtv: number;
  points: readonly CalmPoint[];
  /** y₀: the venue supply APR at the event's start block (a-track reference). */
  y0: number;
  variant: RateVariant;
}

/**
 * calm_gap_bps_yr = (Membrane carry net yield − incumbent loop net yield) / equity × 1e4, per year, averaged over the
 * calm points (each point weighs the same). Net yields per unit equity:
 *   incumbent = y_c/(1 − L_i) − r_b·L_i/(1 − L_i);
 *   Membrane  = y_c + L·(0.95·y − debtApr − legApr) under the scenario (MR-CARRY leg capped at the venue gain).
 */
export function calmGapBpsYr(i: CalmGapInput): number {
  if (!(i.points.length > 0)) throw new Error('calmGapBpsYr: no calm points');
  if (!(i.incumbentLtv < 1)) throw new Error('calmGapBpsYr: incumbent LTV must be < 1');
  let acc = 0;
  for (const p of i.points) {
    const inc = p.collateralApr / (1 - i.incumbentLtv) - (p.borrowApr * i.incumbentLtv) / (1 - i.incumbentLtv);
    const r = scenarioRates(i.variant, p.venueApr, i.y0);
    const gain = DV_YIELDING_SHARE * p.venueApr;
    const leg = i.variant.rate_scenario === 'MR-CARRY' ? Math.min(r.legApr, Math.max(0, gain)) : r.legApr;
    const mem = p.collateralApr + i.membraneLtv * (gain - r.debtApr - leg);
    acc += mem - inc;
  }
  return (acc / i.points.length) * 1e4;
}
