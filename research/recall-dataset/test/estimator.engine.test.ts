// Cross-check: estimator/estimator.js against the package engine (src/membrane runEpisode + CuratorVault + Transmuter) and
// the incumbent rule liquidators (src/incumbents). Every case is run through BOTH with the same position, the same tick
// clock, an equivalent venue (built here from the case's own numbers, not from the estimator's lookup) and an equivalent
// sale model; every replay field must agree within 1e-9 relative (floor 1: |a − b| ≤ 1e-9 · max(1, |a|, |b|)).
// Seeded random cases (≥ 2,000 for each of the three recall asks: askSizing full_debt = policy baseline, to_B =
// recall_to_B, to_cure = recall_to_cure) plus named edge cases, each with a mechanism assertion of its own.
import { test } from 'node:test';
import assert from 'node:assert/strict';

import type { PricePath, RecallVenue, SaleModel, Tick } from '../src/common/contracts.ts';
import { makeConfig } from '../src/membrane/params.ts';
import * as srcParams from '../src/membrane/params.ts';
import { runEpisode } from '../src/membrane/episode.ts';
import type { EpisodeResult } from '../src/membrane/episode.ts';
import { CuratorVault } from '../src/membrane/curatorVault.ts';
import type { ExternalLiquidityFn, ProbeLiquidityFn } from '../src/membrane/curatorVault.ts';
import { makeTransmuter } from '../src/membrane/transmuter.ts';
import type { TransmuterState } from '../src/membrane/transmuter.ts';
import { morphoRuleLiquidator, liquidationIncentiveFactor } from '../src/incumbents/morphoBlue.ts';
import type { DebtAccrual, IncumbentRuleResult } from '../src/incumbents/morphoBlue.ts';
import { aaveRuleLiquidator } from '../src/incumbents/aaveV3.ts';
import * as aaveSrc from '../src/incumbents/aaveV3.ts';
import * as morphoSrc from '../src/incumbents/morphoBlue.ts';
import { LTV_REL_EPS as SRC_LTV_REL_EPS, RECALL_TO_B_SIZING, RECALL_TO_B_STATUS, RECALL_TO_CURE_SIZING,
  recallToBTarget as srcRecallToBTarget, recallToCureSize as srcRecallToCureSize } from '../src/membrane/engine.ts';
import type { MembraneConfig } from '../src/common/contracts.ts';
import type { PolicyScenario } from '../src/schema.ts';
// The estimator is plain JavaScript (no types); the test reads it as `any`.
// @ts-ignore
import * as est from '../estimator/estimator.js';

const REL = 1e-9;
const REPLAY_FIELDS = [
  't_breach_ts', 't_arm_ts', 't_sale_ts', 'breach_to_sale_s', 'n_calls', 'cured', 'cure_margin_usd', 'r_cure_usd', 'r_liq_usd',
  'recalled_usd', 'recall_rolled_back_usd', 'raised_ltv_revert', 'conversion_revert_ban', 'landing_ltv', 'exposed_usd',
  'exposed_consistent_usd', 'rc', 'keeper_fee_usd', 'stipend_usd', 'protocol_fee_usd', 'transmuter_fee_usd', 'cdt_stranded_usd',
  'liq_discount_usd', 'bad_debt_usd', 'venue_banned',
] as const;

function near(a: unknown, b: unknown): boolean {
  if (typeof a === 'number' && typeof b === 'number') {
    if (Number.isNaN(a) || Number.isNaN(b)) return Number.isNaN(a) && Number.isNaN(b);
    if (a === b) return true;
    return Math.abs(a - b) <= REL * Math.max(1, Math.abs(a), Math.abs(b));
  }
  return a === b;
}

// ---------------------------------------------------------------------------------------------------------------------
// The case model: raw numbers from which BOTH sides are built independently
// ---------------------------------------------------------------------------------------------------------------------

type VenueCase =
  | { kind: 'none' }
  | { kind: 'constant'; usd: number }
  | { kind: 'two_point'; atBreach: number; atExpiry: number }
  | { kind: 'series'; pts: { t: number; usd: number }[] };

/** The Step 1.5 recall ask (estimator ASK_SIZING) and the package engine policy it must equal. */
type AskSizing = 'full_debt' | 'to_B' | 'to_cure';
const ASKS: readonly AskSizing[] = ['full_debt', 'to_B', 'to_cure'];
const POLICY_OF: Record<AskSizing, PolicyScenario> = { full_debt: 'baseline', to_B: 'recall_to_B', to_cure: 'recall_to_cure' };

interface Case {
  C: number; D: number; P: number;
  /** the recall ask: the estimator's askSizing; the engine runs POLICY_OF[ask] (makeConfig and the CuratorVault) */
  ask: AskSizing;
  windowClass: 'no_delay' | 'delayed_w04' | 'delayed_w95' | 'delayed_optin_instant';
  M: number; leg: 'master' | 'carry';
  dvIdle: number; dvCdt: number; cvIdle: number;
  tm: 'TM-unbound' | 'TM-launch-1' | 'TM-launch-10' | { usageFee: number; lpDepositedUsd: number; lpSwappedInUsd: number; cdtInventoryUsd: number; seniorRefillEscrowUsd: number };
  venue: VenueCase; share: number; excess: number;
  path: { t: number; pxRatio: number; mktRatio: number }[];
  incumbentPath: { t: number; pxRatio: number }[] | null;
  sale: { kind: 'constant'; pct: number } | { kind: 'curve'; pts: { usd: number; discountPct: number }[] };
  refuse: { fromS: number; toS: number }[];
  kFirstS: number; kExpS: number;
  params: { liqFee: number; stipendUsd: number; liqDebtMinimum: number; rampCap: number; gap: number; delayS: number };
  tickS: number; horizonS: number;
  morphoLltv: number; morphoFraction: number | null;
  aave: { lt: number; bonus: number; protocolFee: number; maxCallsPerTick: number };
  apr: number;
}

function toEstimatorInput(c: Case): Record<string, unknown> {
  const venue: Record<string, unknown> = { shareOfVenue: c.share, probeExcessUsd: c.excess };
  if (c.venue.kind === 'constant') venue.liquidUsd = c.venue.usd;
  else if (c.venue.kind === 'two_point') { venue.atBreachUsd = c.venue.atBreach; venue.atExpiryUsd = c.venue.atExpiry; }
  else if (c.venue.kind === 'series') venue.series = c.venue.pts;
  return {
    collateralUsd: c.C, debtUsd: c.D, deployedUsd: c.P, windowClass: c.windowClass, M: c.M, returnLeg: c.leg, askSizing: c.ask,
    dv: { usdcIdleUsd: c.dvIdle, cdtBufferUsd: c.dvCdt }, cvUsdcIdleUsd: c.cvIdle, transmuter: c.tm,
    venue: c.venue.kind === 'none' ? { liquidUsd: Infinity, shareOfVenue: c.share, probeExcessUsd: c.excess } : venue,
    price: { path: c.path, ...(c.incumbentPath ? { incumbentPath: c.incumbentPath } : {}) },
    sale: { ...(c.sale.kind === 'constant' ? { discountPct: c.sale.pct } : { curve: c.sale.pts }), refuseWindows: c.refuse },
    keeper: { kFirstS: c.kFirstS, kExpS: c.kExpS }, params: c.params, clock: { tickS: c.tickS, horizonS: c.horizonS },
    incumbent: { morpho: { lltv: c.morphoLltv, fraction: c.morphoFraction }, aave: c.aave, borrowAprPct: c.apr },
  };
}

// ---- the package side, built from the case (independent step lookups) ----

function stepLookup(pts: readonly { t: number; v: number }[], t: number): number {
  let v = pts[0]!.v;
  for (const p of pts) if (p.t <= t) v = p.v; else break;
  return v;
}

function srcTransmuter(c: Case): TransmuterState {
  if (typeof c.tm === 'string') return makeTransmuter(c.tm, c.P);
  return { scenario: 'onchain', usageFee: c.tm.usageFee, lpDeposited: c.tm.lpDepositedUsd, lpSwappedIn: c.tm.lpSwappedInUsd,
    cdtInventory: c.tm.cdtInventoryUsd, seniorRefillEscrow: c.tm.seniorRefillEscrowUsd, recallFeesTaken: 0, refuseAt: null };
}

/** The package engine's config for a case (the replay grid's makeConfig, with the case's policy). */
function srcCfg(c: Case): MembraneConfig {
  return makeConfig({ windowClass: c.windowClass, M: c.M, returnLeg: c.leg, tm: 'TM-unbound', kFirstS: c.kFirstS, kExpS: c.kExpS,
    liqFee: c.params.liqFee, stipendUsd: c.params.stipendUsd, liqDebtMinimum: c.params.liqDebtMinimum, rampCap: c.params.rampCap,
    gap: c.params.gap, delayS: c.params.delayS, policy: POLICY_OF[c.ask] });
}

function srcRun(c: Case, ticks: readonly Tick[]): EpisodeResult {
  const cfg = srcCfg(c);
  const tsOf = (block: number): number => ticks[block]!.ts;
  // the first episode's breach on the price path alone (the two-point venue switches at that t_breach + k_first + W): a
  // breach that is back at L ≤ M at the first tick at or after t_breach + k_first is a recovered wick and does not count
  let tBreach: number | null = null;
  let open: number | null = null;
  for (const tk of ticks) {
    const above = c.D / (c.C * tk.collateralPx) > c.M;
    if (above && open === null) open = tk.ts;
    if (open !== null && tk.ts >= open + c.kFirstS) {
      if (above) { tBreach = open; break; }
      open = null;
    }
  }
  const lam = (t: number): number => {
    const v = c.venue;
    if (v.kind === 'none') return Infinity;
    if (v.kind === 'constant') return v.usd;
    if (v.kind === 'two_point') return tBreach !== null && t >= tBreach + c.kFirstS + c.params.delayS ? v.atExpiry : v.atBreach;
    return stepLookup(v.pts.map((p) => ({ t: p.t, v: p.usd })), t);
  };
  const exec: ExternalLiquidityFn = (block, cum, ctx) => Math.min(cum, Math.max(0, c.share * lam(tsOf(block)) - (ctx.takenTotalUsd - ctx.takenInBlockUsd)));
  const probe: ProbeLiquidityFn = (block, ctx) => exec(block, ctx.takenInBlockUsd + ctx.positionUsd, ctx) + c.excess;
  const venues: RecallVenue[] = [];
  if (c.P > 0) {
    venues.push(new CuratorVault({
      id: 'cv', returnLeg: c.leg, policy: POLICY_OF[c.ask], transmuter: srcTransmuter(c), owners: [{ owner: 'position', principalUsd: c.P }],
      cvUsdcIdle: c.cvIdle, cvCdtBuffer: 0,
      queue: [{ id: 'dv', kind: 'dv', usdcIdle: c.dvIdle, cdtBuffer: c.dvCdt, externalPositionUsd: Math.max(0, c.P - c.cvIdle - c.dvIdle - c.dvCdt),
        externalLiquidity: exec, probeLiquidity: probe, overAsk: 'revert' }],
      probeGasBound: 'all_entries', carryFeeLiabilitiesUsd: c.leg === 'carry' ? 0 : undefined,
    }));
  }
  const curve = c.sale.kind === 'curve' ? [...c.sale.pts].sort((a, b) => a.usd - b.usd) : null;
  const sale: SaleModel = {
    discount(block: number, usd: number): number | null {
      const t = tsOf(block);
      for (const w of c.refuse) if (t >= w.fromS && t < w.toS) return null;
      if (c.sale.kind === 'constant') return c.sale.pct / 100;
      const cv = curve!;
      if (usd <= cv[0]!.usd) return cv[0]!.discountPct / 100;
      for (let i = 1; i < cv.length; i++) {
        if (usd <= cv[i]!.usd) {
          const a = cv[i - 1]!; const b = cv[i]!;
          return a.discountPct / 100 + ((b.discountPct / 100 - a.discountPct / 100) * (usd - a.usd)) / (b.usd - a.usd);
        }
      }
      return cv[cv.length - 1]!.discountPct / 100;
    },
  };
  const path: PricePath = { id: 'case', ticks: ticks.map((t) => ({ ...t })), proxy: 'none' };
  return runEpisode({ owner: 'position', collateralUnits: c.C, debtUsd: c.D, deployedUsd: c.P }, path, cfg, venues, sale);
}

function srcIncumbents(c: Case, ticks: readonly Tick[]): { morpho: IncumbentRuleResult; aave: IncumbentRuleResult } {
  const accrual: DebtAccrual = c.apr > 0 ? { kind: 'rate_path', steps: [{ ts: 0, apr: c.apr / 100 }] } : { kind: 'none' };
  const start = { collateralUnits: c.C, debtUsd: c.D };
  const morpho = morphoRuleLiquidator([...ticks], start, { lltv: c.morphoLltv, mode: c.morphoFraction === null ? { kind: 'full' } : { kind: 'fraction', fraction: c.morphoFraction }, accrual });
  const aave = aaveRuleLiquidator([...ticks], start, {
    collateral: { asset: 'COLL', lt: c.aave.lt, liquidationBonus: c.aave.bonus, liquidationProtocolFee: c.aave.protocolFee, inEMode: false },
    debtAsset: 'USD', eMode: null, maxCallsPerTick: c.aave.maxCallsPerTick, accrual,
  });
  return { morpho, aave };
}

// ---------------------------------------------------------------------------------------------------------------------
// Compare
// ---------------------------------------------------------------------------------------------------------------------

function compareCase(c: Case, label: string, mutateEstimatorInput?: (inp: any) => void): { est: any; src: EpisodeResult } {
  const inp: any = toEstimatorInput(c);
  if (mutateEstimatorInput) mutateEstimatorInput(inp);
  const sim = est.simulate(inp);
  const ticks: Tick[] = sim.resolved.ticks;
  const src = srcRun(c, ticks);
  if (!mutateEstimatorInput) assert.equal(sim.resolved.cfg.askSizing, c.ask, `${label}: the estimator ran askSizing ${c.ask}`);
  const e = sim.run.replay;
  for (const f of REPLAY_FIELDS) {
    assert.ok(near(e[f], (src as any)[f]), `${label}: field ${f}: estimator ${e[f]} vs engine ${(src as any)[f]}`);
  }
  // call sequence: reason, kind and tick of every sent call
  assert.equal(sim.run.calls.length, src.calls.length, `${label}: call count`);
  sim.run.calls.forEach((k: any, i: number) => {
    const s = src.calls[i]!;
    assert.equal(k.reason, s.reason, `${label}: call ${i} reason`);
    assert.equal(k.outcome.kind, s.outcome.kind, `${label}: call ${i} kind`);
    assert.equal(k.outcome.ts, s.outcome.ts, `${label}: call ${i} ts`);
    assert.ok(near(k.outcome.X, s.outcome.X), `${label}: call ${i} X`);
    assert.ok(near(k.outcome.recallPulled, s.outcome.recallPulled), `${label}: call ${i} recall`);
    // the Step 1.5 target and each venue's ask (the field the three asks differ in), then everything downstream of it
    assert.equal(k.outcome.lane, s.outcome.lane, `${label}: call ${i} lane`);
    assert.ok(near(k.outcome.recallTarget, s.outcome.recallTarget), `${label}: call ${i} recall target ${k.outcome.recallTarget} vs ${s.outcome.recallTarget}`);
    assert.equal(k.outcome.venues.length, s.outcome.venues.length, `${label}: call ${i} venue records`);
    k.outcome.venues.forEach((v: any, j: number) => {
      const w = s.outcome.venues[j]!;
      assert.equal(v.skip, w.skip, `${label}: call ${i} venue ${j} skip`);
      assert.ok(near(v.ask, w.ask), `${label}: call ${i} venue ${j} ask ${v.ask} vs ${w.ask}`);
    });
    for (const f of ['E', 'rolledBack', 'Xconsistent', 'landingLtv', 'badDebtUsd', 'transmuterFee', 'strandedCdt'] as const) {
      assert.ok(near(k.outcome[f], s.outcome[f]), `${label}: call ${i} ${f}: ${k.outcome[f]} vs ${s.outcome[f]}`);
    }
    assert.equal(k.outcome.fees === null, s.outcome.fees === null, `${label}: call ${i} fees present`);
    if (s.outcome.fees) {
      for (const f of ['baseUsd', 'keeperRampUsd', 'stipendUsd', 'protocolUsd'] as const) {
        assert.ok(near(k.outcome.fees[f], s.outcome.fees[f]), `${label}: call ${i} fees.${f}: ${k.outcome.fees[f]} vs ${s.outcome.fees[f]}`);
      }
    }
  });
  assert.equal(sim.run.episodes.length, src.episodes.length, `${label}: episodes`);
  const fs = sim.run.finalState;
  assert.ok(near(fs.collateralUnits, src.finalState.collateralUnits), `${label}: final units`);
  assert.ok(near(fs.debtUsd, src.finalState.debtUsd), `${label}: final debt`);
  assert.equal(fs.closed, src.finalState.closed, `${label}: closed`);
  assert.equal(fs.timerStartTs, src.finalState.timerStartTs, `${label}: timer`);
  // incumbents on the incumbent ticks
  const inc = srcIncumbents(c, sim.resolved.incumbentTicks);
  for (const [name, s] of [['morpho', inc.morpho], ['aave', inc.aave]] as const) {
    const x = sim.incumbent[name];
    assert.equal(x.events.length, s.events.length, `${label}: ${name} events`);
    for (const k of Object.keys(s.totals) as (keyof typeof s.totals)[]) assert.ok(near(x.totals[k], s.totals[k]), `${label}: ${name} ${k}: ${x.totals[k]} vs ${s.totals[k]}`);
    assert.ok(near(x.end.collateralUnits, s.end.collateralUnits) && near(x.end.debtUsd, s.end.debtUsd), `${label}: ${name} end`);
    assert.ok(near(x.interestUsd, s.interestUsd), `${label}: ${name} interest`);
    x.events.forEach((ev: any, i: number) => {
      assert.equal(ev.ts, s.events[i]!.ts, `${label}: ${name} event ${i} ts`);
      assert.ok(near(ev.repaidUsd, s.events[i]!.repaidUsd) && near(ev.seizedUnits, s.events[i]!.seizedUnits), `${label}: ${name} event ${i}`);
    });
  }
  return { est: sim, src };
}

// ---------------------------------------------------------------------------------------------------------------------
// Seeded random cases
// ---------------------------------------------------------------------------------------------------------------------

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function randomCase(rnd: () => number): Case {
  const pick = <T>(xs: readonly T[]): T => xs[Math.floor(rnd() * xs.length)]!;
  const u = (a: number, b: number): number => a + (b - a) * rnd();
  const windowClass = pick(['no_delay', 'no_delay', 'delayed_w04', 'delayed_w04', 'delayed_w95', 'delayed_optin_instant'] as const);
  const M = windowClass === 'no_delay' ? pick([0.96, 0.88, u(0.5, 0.96)])
    : windowClass === 'delayed_w95' ? pick([0.4, u(0.3, 0.6)]) : pick([0.9, 0.86, u(0.5, 0.9)]);
  const C = Math.exp(u(Math.log(800), Math.log(5e7)));
  const L0 = u(M - 0.12, M + 0.02);
  const D = Math.max(1, L0 * C);
  const P = pick([0, D * u(0.01, 0.2), D * 0.5, D, D * 1.3]);
  const bufMode = pick(['default', 'random', 'none']);
  const dvIdle = bufMode === 'default' ? P * 0.025 : bufMode === 'none' ? 0 : P * u(0, 0.06);
  const dvCdt = bufMode === 'default' ? P * 0.025 : bufMode === 'none' ? 0 : P * u(0, 0.06);
  const cvIdle = pick([0, 0, P * u(0, 0.05)]);
  const leg = pick(['master', 'carry'] as const);
  const tm = pick(['TM-unbound', 'TM-unbound', 'TM-launch-1', 'TM-launch-10', 'custom'] as const);
  const tmCase: Case['tm'] = tm !== 'custom' ? tm : {
    usageFee: pick([0.01, 0.02]), lpDepositedUsd: pick([Infinity, P * u(0.1, 2), 0]), lpSwappedInUsd: P * u(0, 0.5),
    cdtInventoryUsd: pick([Infinity, P * u(0, 1.2)]), seniorRefillEscrowUsd: P * u(0, 0.1),
  };
  const delayS = pick([3600, 7200, 28_800]);
  const tickS = delayS === 28_800 ? pick([300, 600, 1200]) : pick([12, 60, 300]);
  const kFirstS = pick([0, 12, 60, 600]);
  const kExpS = pick([0, 12, 3600]);
  // price: a drop, or a short random walk (wicks included), held after the last point
  const path: Case['path'] = [{ t: 0, pxRatio: 1, mktRatio: 1 }];
  const nPts = pick([1, 2, 4, 8]);
  let t = 0;
  let px = 1;
  for (let i = 0; i < nPts; i++) {
    t += Math.round(u(1, Math.max(2, delayS / 2)));
    px = Math.max(0.05, px * (1 + u(-0.08, 0.05)));
    path.push({ t, pxRatio: px, mktRatio: pick([1, 1, u(0.97, 1.01)]) });
  }
  if (rnd() < 0.15) path.push({ t: t + Math.round(u(1, delayS)), pxRatio: u(0.3, 0.9), mktRatio: 1 }); // a deep fall (L ≥ 1 paths)
  const lastT = path[path.length - 1]!.t;
  const horizonS = lastT + kFirstS + 2 * delayS + kExpS + 2 * tickS;
  const venueKind = pick(['none', 'constant', 'constant', 'two_point', 'series'] as const);
  let venue: VenueCase;
  const scale = P > 0 ? P : D;
  if (venueKind === 'none') venue = { kind: 'none' };
  else if (venueKind === 'constant') venue = { kind: 'constant', usd: pick([0, scale * u(0, 0.05), scale * u(0, 1.5), 1e12]) };
  else if (venueKind === 'two_point') venue = { kind: 'two_point', atBreach: pick([0, scale * u(0, 0.5)]), atExpiry: pick([0, scale * u(0, 2)]) };
  else {
    const pts: { t: number; usd: number }[] = [];
    let tt = 0;
    for (let i = 0; i < pick([1, 3, 6]); i++) { pts.push({ t: tt, usd: pick([0, scale * u(0, 0.3), scale * u(0, 2)]) }); tt += Math.round(u(1, delayS)); }
    venue = { kind: 'series', pts };
  }
  const saleCurve = rnd() < 0.3;
  return {
    C, D, P, ask: 'full_debt', windowClass, M, leg, dvIdle, dvCdt, cvIdle, tm: tmCase, venue,
    share: pick([1, 1, u(0.05, 1)]), excess: pick([0, 0, scale * u(0, 0.1)]),
    path, incumbentPath: rnd() < 0.2 ? path.map((p) => ({ t: p.t, pxRatio: p.pxRatio * u(0.98, 1.02) })) : null,
    sale: saleCurve ? { kind: 'curve', pts: [{ usd: 0, discountPct: u(0, 1) }, { usd: scale * u(0.1, 1), discountPct: u(0, 4) }, { usd: scale * 2, discountPct: u(1, 12) }] }
      : { kind: 'constant', pct: pick([0, 0.5, 2, u(0, 8)]) },
    refuse: rnd() < 0.1 ? [{ fromS: Math.round(u(0, lastT)), toS: Math.round(u(lastT, horizonS)) }] : [],
    kFirstS, kExpS,
    params: { liqFee: pick([0.01, 0, 0.05, u(0, 0.05)]), stipendUsd: pick([20, 0, u(0, 80)]), liqDebtMinimum: pick([2000, 100, 0]),
      rampCap: pick([0.2, u(0, 0.3)]), gap: Math.min(M * 0.9, pick([0.03, u(0, 0.06)])), delayS },
    tickS, horizonS,
    morphoLltv: pick([0.915, 0.86, u(0.5, 0.965)]), morphoFraction: pick([null, null, u(0.1, 1)]),
    aave: { lt: pick([0.92, 0.93, 0.83, u(0.5, 0.97)]), bonus: pick([1.04, 1.02, 1.05, u(1, 1.15)]), protocolFee: pick([0.1, 0.2, 0]), maxCallsPerTick: pick([1, 1, 3]) },
    apr: pick([0, 0, 14, u(0, 30)]),
  };
}

const N_RANDOM = 2_000;

/** The Step 1.5 target the package engine's helpers give for a call's pre-recall state (engine.ts liquidateCall). */
function expectedTarget(c: Case, o: any): number {
  if (c.ask === 'full_debt') return o.debtPre;
  if (c.ask === 'to_B') return srcRecallToBTarget(o.debtPre, o.collateralUsdPre, o.B);
  return srcRecallToCureSize(o.debtPre, o.collateralUsdPre, o.M, o.B, srcCfg(c));
}

const LANES = ['no_call', 'cured', 'sold', 'lock', 'bad_debt', 'rolled_back', 'armed', 'banned', 'stranded'] as const;
/** Ask-rule paths each sized ask must reach (see the tally keys below). */
const ASK_PATHS: Record<AskSizing, readonly string[]> = {
  full_debt: ['ask_target', 'ask_probe'],
  to_B: ['ask_target', 'ask_probe', 'target_below_dmin', 'cure_lock', 'first_call_same', 'first_ask_smaller', 'outcome_differs'],
  to_cure: ['ask_target', 'ask_probe', 'cure_lock', 'first_call_same', 'first_ask_smaller', 'outcome_differs', 're_breach'],
};

for (const ask of ASKS) {
  test(`estimator = package engine on ${N_RANDOM} seeded random cases, askSizing ${ask} = policy ${POLICY_OF[ask]} (every replay field, every call's target, ask, lane and fees, the incumbents)`, () => {
    // The same seed for every ask: the cases are the same positions and paths, so each sized ask is also paired with
    // master's full-debt ask on the same case.
    const rnd = mulberry32(0x5eed_2026);
    const tally: Record<string, number> = {};
    const bump = (k: string): void => { tally[k] = (tally[k] ?? 0) + 1; };
    for (let i = 0; i < N_RANDOM; i++) {
      const c: Case = { ...randomCase(rnd), ask };
      const { est: sim } = compareCase(c, `${ask} case ${i}`);
      const r = sim.run.replay;
      bump(r.n_calls === 0 ? 'no_call' : r.cured ? 'cured' : r.raised_ltv_revert ? 'lock' : r.exposed_usd > 0 ? 'sold' : 'other');
      if (r.bad_debt_usd > 0) bump('bad_debt');
      if (r.recall_rolled_back_usd > 0) bump('rolled_back');
      if (r.t_arm_ts !== null) bump('armed');
      if (r.venue_banned) bump('banned');
      if (r.cdt_stranded_usd > 0) bump('stranded');
      if (sim.run.episodes.length > 1) bump('re_breach');
      // The ask rule on every call that reached Step 1.5: target = the engine helper's value at the call's pre-recall
      // state; the one venue's ask = min(probe, target) (LiquidationEngine.sol:1451-1454).
      const dMin = Math.max(c.params.liqDebtMinimum, srcParams.CHUNK_GAS_MULT * c.params.stipendUsd);
      for (const k of sim.run.calls) {
        const o = k.outcome;
        if (o.noopReason !== null) continue;
        const tgt = expectedTarget(c, o);
        assert.ok(near(o.recallTarget, tgt), `${ask} case ${i}: target ${o.recallTarget} vs the engine helper ${tgt}`);
        assert.ok(o.recallTarget <= o.debtPre * (1 + 1e-12), `${ask} case ${i}: the target never exceeds the debt`);
        if (ask === 'to_B' && o.recallTarget < dMin) bump('target_below_dmin');
        if (o.kind === 'raised_ltv_revert' && o.lane === 'recall_only') bump('cure_lock');
        const v = o.venues[0];
        if (v && v.skip === null && v.probe !== null && v.probe > 0) {
          assert.ok(near(v.ask, Math.min(v.probe, o.recallTarget)), `${ask} case ${i}: ask ${v.ask} = min(probe ${v.probe}, target ${o.recallTarget})`);
          bump(v.probe < o.recallTarget ? 'ask_probe' : 'ask_target');
        }
      }
      if (ask === 'full_debt') continue;
      // Paired with master's full-debt ask on the same case (estimator against estimator; each is checked against the
      // engine above or in the full_debt test). Nothing differs before the first call, so its state is the same.
      const full = est.simulate(toEstimatorInput({ ...c, ask: 'full_debt' }));
      assert.equal(sim.run.calls.length > 0, full.run.calls.length > 0, `${ask} case ${i}: a first call under both asks or neither`);
      if (sim.run.calls.length === 0) continue;
      const a = sim.run.calls[0].outcome;
      const b = full.run.calls[0].outcome;
      assert.equal(a.ts, b.ts, `${ask} case ${i}: same first-call tick`);
      assert.equal(a.debtPre, b.debtPre);
      assert.equal(a.collateralUsdPre, b.collateralUsdPre);
      const va = a.venues[0];
      const vb = b.venues[0];
      if (!va || !vb) continue;
      assert.ok(va.ask <= vb.ask * (1 + 1e-12), `${ask} case ${i}: the sized ask ${va.ask} ≤ the full-debt ask ${vb.ask}`);
      if (va.ask < vb.ask * (1 - 1e-9)) bump('first_ask_smaller');
      if (vb.probe !== null && vb.probe <= a.recallTarget && vb.ask > 0) {
        // The probe caps both asks at the same amount: the first call is the full-debt call, field for field.
        bump('first_call_same');
        for (const f of ['kind', 'lane', 'E', 'recallPulled', 'X', 'Xconsistent', 'landingLtv', 'badDebtUsd', 'transmuterFee', 'strandedCdt'] as const) {
          assert.ok(near(a[f], b[f]), `${ask} case ${i}: probe-capped first call ${f}: ${a[f]} vs full-debt ${b[f]}`);
        }
      }
      const f = full.run.replay;
      const shape = (x: any): string => `${x.cured}|${x.exposed_usd > 0}|${x.raised_ltv_revert}|${x.bad_debt_usd > 0}`;
      if (shape(r) !== shape(f)) bump('outcome_differs');
      if (r.cured && f.exposed_usd > 0) bump('cures_where_full_sells');  // reported, not required (the B1 edge case shows it)
    }
    if (process.env.RCD_ESTIMATOR_TALLY === '1') console.log(ask, JSON.stringify(tally));
    // The generator must reach every lane and every ask-rule path, or agreement on it would be untested.
    for (const k of [...LANES, ...ASK_PATHS[ask]]) {
      assert.ok((tally[k] ?? 0) >= 20, `${ask}: the random cases reach ${k} at least 20 times (got ${tally[k] ?? 0}; tally ${JSON.stringify(tally)})`);
    }
  });
}

test('negative control: the comparison fails when the estimator runs a different fee, venue or class (mutants must die)', () => {
  const c = baseCase({ P: 900_000, dvIdle: 0, dvCdt: 0, venue: { kind: 'constant', usd: 10_000 } });
  c.path = dropTo(c, 0.95);
  compareCase(c, 'control unmutated');
  const mutants: [string, (inp: any) => void][] = [
    ['stipend $20 → $21', (i) => { i.params = { ...i.params, stipendUsd: 21 }; }],
    ['liqFee 1% → 1.1%', (i) => { i.params = { ...i.params, liqFee: 0.011 }; }],
    ['venue $10,000 → $10,001', (i) => { i.venue = { ...i.venue, liquidUsd: 10_001 }; }],
    ['sale discount 0.5% → 0.6%', (i) => { i.sale = { ...i.sale, discountPct: 0.6 }; }],
    ['no_delay → delayed_w04', (i) => { i.windowClass = 'delayed_w04'; }],
    ['master → carry', (i) => { i.returnLeg = 'carry'; }],
    ['Aave bonus 1.04 → 1.05', (i) => { i.incumbent = { ...i.incumbent, aave: { ...i.incumbent.aave, bonus: 1.05 } }; }],
  ];
  for (const [name, m] of mutants) assert.throws(() => compareCase(c, `mutant ${name}`, m), assert.AssertionError, `mutant ${name} must fail the comparison`);
});

test('negative control: the comparison fails when the estimator runs another recall ask than the engine (mutants must die)', () => {
  // The spec §4.3 worked example: unlimited venue, carry, no buffers. full_debt asks min(probe, D) = $913,900, to_B
  // D − B·C = $32,000, to_cure R_cure + M × the cure's fee ≈ $2,042.89: every pair of asks differs.
  const base: Case = { ...baseCase({ C: 1_000_000, D: 962_000, M: 0.96, P: 962_000, leg: 'carry', venue: { kind: 'none' } }) };
  for (const ask of ASKS) {
    const c: Case = { ...base, ask };
    compareCase(c, `control ${ask}`);
    for (const other of ASKS) {
      if (other === ask) continue;
      assert.throws(() => compareCase(c, `mutant ${ask} → ${other}`, (i) => { i.askSizing = other; }), assert.AssertionError, `the estimator running ${other} against the engine's ${POLICY_OF[ask]} must fail`);
    }
  }
  // an unknown ask is refused, never run as the default
  for (const bad of ['to_b', 'recall_to_B', 'baseline', '']) {
    assert.throws(() => est.simulate({ ...toEstimatorInput(base), askSizing: bad }), /askSizing must be full_debt \| to_B \| to_cure/, `askSizing ${bad}`);
  }
});

test('drift guard: the ask sizes are the engine policies and labels; recallToBTarget and recallToCureSize equal the engine helpers', () => {
  for (const ask of ASKS) assert.equal(est.ASK_SIZING[ask].policy, POLICY_OF[ask], `ASK_SIZING.${ask}.policy`);
  assert.deepEqual(Object.keys(est.ASK_SIZING), [...ASKS]);
  assert.equal(est.ASK_SIZING.to_B.rule, RECALL_TO_B_SIZING);
  assert.equal(est.ASK_SIZING.to_B.status, RECALL_TO_B_STATUS);
  assert.equal(est.ASK_SIZING.to_cure.rule, RECALL_TO_CURE_SIZING);
  assert.equal(est.DEFAULTS.askSizing.value, 'full_debt', 'the default ask is master today');
  // 5,000 random points over both branches of recallToCureSize (e ≤ R_liq and e > R_liq) and both clamps (D, R_cure)
  const rnd = mulberry32(0x0a5c_0018);
  const pick = <T>(xs: readonly T[]): T => xs[Math.floor(rnd() * xs.length)]!;
  const u = (a: number, b: number): number => a + (b - a) * rnd();
  const hits = { below: 0, above: 0, clampD: 0, clampRcure: 0 };
  for (let i = 0; i < 5000; i++) {
    const M = u(0.3, 0.97);
    const gap = u(0, Math.min(0.06, M * 0.9));
    const B = M - gap;
    const C = Math.exp(u(Math.log(100), Math.log(1e8)));
    const L = pick([u(M, M + 0.05), u(M, 1.5), u(1, 8)]);
    const D = L * C;
    const p = { rampCap: pick([0.2, u(0, 1)]), liqFee: pick([0.01, u(0, 0.05)]), stipendUsd: pick([20, 0, u(0, 200)]), liqDebtMinimum: pick([2000, 0, u(0, 1e5)]), chunkGasMult: 50 };
    const cfgS = makeConfig({ windowClass: 'no_delay', M, gap, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 12, kExpS: 12, policy: 'recall_to_cure', ...p });
    assert.equal(est.recallToBTarget(D, C, B), srcRecallToBTarget(D, C, B), `recallToBTarget at point ${i}`);
    const v = est.recallToCureSize(D, C, M, B, p);
    assert.equal(v, srcRecallToCureSize(D, C, M, B, cfgS), `recallToCureSize at point ${i}`);
    const phi = est.rampRate(L, M, p.rampCap) + p.liqFee;
    const e = (D - M * C + M * p.stipendUsd) / (1 - M * phi);
    const tgt = est.rLiq(D, C, B, Math.max(p.liqDebtMinimum, p.chunkGasMult * p.stipendUsd));
    if (e > tgt) hits.above++; else hits.below++;
    if (v === D) hits.clampD++;
    else if (v === est.rCure(D, C, M) && v > 0) hits.clampRcure++;
  }
  for (const k of ['below', 'above', 'clampD'] as const) assert.ok(hits[k] >= 20, `recallToCureSize branch ${k} reached ${hits[k]} times (${JSON.stringify(hits)})`);
  // The R_cure clamp needs M·φ > 1 (e < 0), which random points almost never reach: one constructed point.
  // M 0.97, L 200: ramp = min(199.03/200, 1) = 0.995, φ = 1.045, M·φ = 1.0137 > 1, so e < 0 and the size is R_cure.
  const pc = { rampCap: 1, liqFee: 0.05, stipendUsd: 20, liqDebtMinimum: 2000, chunkGasMult: 50 };
  const cfgC = makeConfig({ windowClass: 'no_delay', M: 0.97, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 12, kExpS: 12, policy: 'recall_to_cure', ...pc });
  const vc = est.recallToCureSize(200_000, 1000, 0.97, 0.94, pc);
  assert.equal(vc, est.rCure(200_000, 1000, 0.97));
  assert.equal(vc, srcRecallToCureSize(200_000, 1000, 0.97, 0.94, cfgC));
});

// ---------------------------------------------------------------------------------------------------------------------
// Named edge cases
// ---------------------------------------------------------------------------------------------------------------------

function baseCase(over: Partial<Case> = {}): Case {
  const c: Case = {
    C: 1_000_000, D: 900_000, P: 0, ask: 'full_debt', windowClass: 'no_delay', M: 0.9, leg: 'master', dvIdle: 0, dvCdt: 0, cvIdle: 0, tm: 'TM-unbound',
    venue: { kind: 'constant', usd: 0 }, share: 1, excess: 0, path: [{ t: 0, pxRatio: 1, mktRatio: 1 }], incumbentPath: null,
    sale: { kind: 'constant', pct: 0.5 }, refuse: [], kFirstS: 12, kExpS: 12,
    params: { liqFee: 0.01, stipendUsd: 20, liqDebtMinimum: 2000, rampCap: 0.2, gap: 0.03, delayS: 28_800 },
    tickS: 12, horizonS: 600, morphoLltv: 0.915, morphoFraction: null,
    aave: { lt: 0.92, bonus: 1.04, protocolFee: 0.1, maxCallsPerTick: 1 }, apr: 0,
  };
  return { ...c, ...over };
}
/** A path that holds 1 until t = 60, then the ratio that puts L at `ltv`. */
const dropTo = (c: Pick<Case, 'C' | 'D'>, ltv: number): Case['path'] => [{ t: 0, pxRatio: 1, mktRatio: 1 }, { t: 60, pxRatio: c.D / (c.C * ltv), mktRatio: 1 }];

test('edge: exactly at M is not liquidatable (L > M is strict, CdpInternal.sol:323-330); one more cent of debt breaches', () => {
  const at = baseCase({ D: 900_000, M: 0.9 });
  assert.equal(at.D / at.C, 0.9);
  const { src } = compareCase(at, 'exactly at M');
  assert.equal(src.n_calls, 0);
  assert.equal(src.t_breach_ts, null);
  const above = baseCase({ D: 900_000.01, M: 0.9 });
  const r = compareCase(above, 'a cent above M').src;
  assert.equal(r.t_breach_ts, 0);
  assert.equal(r.n_calls, 1);
});

test('edge: a cure by $1 (E = R_cure + 1 cures; E = R_cure − 1 sells), carry leg so E = 0.95·P exactly', () => {
  const C = 1_000_000;
  const D = 905_000;
  const rcure = D - 0.9 * C; // 5,000 at px 1 (L0 > M, breach at t = 0)
  for (const [delta, cured] of [[1, true], [-1, false]] as const) {
    // probe = min(P, 0.95·Ĝ) with Ĝ = the venue position P: the vault delivers 0.95·P, fee-free on carry
    const P = (rcure + delta) / 0.95;
    const c = baseCase({ C, D, P, leg: 'carry', venue: { kind: 'none' } });
    const { src } = compareCase(c, `cure by ${delta}`);
    assert.equal(src.cured, cured, `delta ${delta}`);
    assert.ok(Math.abs((src.cure_margin_usd as number) - delta) < 1e-6, `cure margin ${src.cure_margin_usd} ≈ ${delta}`);
    if (!cured) assert.ok(src.exposed_usd > 0);
    else assert.equal(src.exposed_usd, 0);
  }
});

test('edge: a sale at the 2,000 CDT minimum (R_liq < dMin and D − dMin ≥ dMin repays dMin; D − dMin < dMin repays all of D)', () => {
  // L = 0.9 at M 0.88: R_liq = D(L − B)/(L(1 − B)) = 4,500·0.05/(0.9·0.15) = 1,666.67 < 2,000 → repay 2,000
  const c = baseCase({ C: 5_000, D: 4_500, M: 0.88, path: [{ t: 0, pxRatio: 1, mktRatio: 1 }] });
  const { est: sim, src } = compareCase(c, 'dMin');
  assert.ok(near(src.calls[0]!.outcome.repayTarget, 2000));
  assert.ok(near(src.exposed_usd, 2000));
  assert.ok(near(sim.run.calls[0].outcome.rLiq, 2000));
  // D = 3,000 < 2·dMin: the whole debt is the target
  const small = baseCase({ C: 3_300, D: 3_000, M: 0.88 });
  const r = compareCase(small, 'dMin all of D').src;
  assert.ok(near(r.calls[0]!.outcome.repayTarget, 3000));
});

test('edge: the monotone lock band (1 + M)/(2 + liqFee): with E = 0 every partial sale reverts LiquidationRaisedLtv inside it', () => {
  const band = (1 + 0.96) / (2 + 0.01); // 0.9751
  const inside = baseCase({ M: 0.96, D: 950_000, sale: { kind: 'constant', pct: 0 } });
  inside.path = dropTo(inside, 0.985);
  assert.ok(0.985 > band && 0.985 < 1);
  const { src } = compareCase(inside, 'lock band inside');
  assert.equal(src.raised_ltv_revert, true);
  assert.equal(src.exposed_usd, 0);
  assert.ok(src.n_calls >= 1);
  assert.ok(src.calls.every((k) => k.outcome.kind === 'raised_ltv_revert'));
  // just below the band (and below the stipend-tightened bound) the sale commits
  const below = baseCase({ M: 0.96, D: 950_000, sale: { kind: 'constant', pct: 0 } });
  below.path = dropTo(below, 0.965);
  const r = compareCase(below, 'lock band below').src;
  assert.equal(r.raised_ltv_revert, false);
  assert.ok(r.exposed_usd > 0);
});

test('edge: L ≥ 1 is a full close: the target is the whole debt, fees leave first, the rest is bad debt (Cdp.sol:2428-2436)', () => {
  const c = baseCase({ M: 0.9, D: 900_000 });
  c.path = dropTo(c, 1.05);
  const { src } = compareCase(c, 'full close');
  const k = src.calls[0]!.outcome;
  assert.equal(k.kind, 'full_close');
  assert.ok(near(k.repayTarget, 900_000));
  assert.ok(src.bad_debt_usd > 0);
  assert.equal(src.finalState.closed, true);
});

test('edge: zero venue and no buffers: the probe reads 0, nothing is recalled, the whole sale target is sold', () => {
  const c = baseCase({ P: 900_000, dvIdle: 0, dvCdt: 0, venue: { kind: 'constant', usd: 0 } });
  c.path = dropTo(c, 0.92);
  const { est: sim, src } = compareCase(c, 'zero venue');
  assert.equal(src.recalled_usd, 0);
  assert.ok(near(src.exposed_usd, src.calls[0]!.outcome.rLiq));
  assert.equal(sim.run.calls[0].outcome.venues[0].skip, 'zero_retrievable');
  // the same venue with the DV's default 2.5% idle USDC: the idle alone cures (the E3 mechanism)
  const idle = { ...c, dvIdle: 0.025 * c.P, dvCdt: 0.025 * c.P };
  const r = compareCase(idle, 'zero venue, DV idle').src;
  assert.equal(r.cured, true);
  assert.equal(r.exposed_usd, 0);
  assert.ok(r.cdt_stranded_usd > 0, 'the DV pays the rest of the ask from its CDT buffer, which the USDC vault does not credit (B7)');
});

test('edge: carry vs master: master pays the 1% Transmuter fee on the recall conversion, carry pays 0 (B15: both probes haircut 5%)', () => {
  const c = baseCase({ P: 900_000, dvIdle: 22_500, dvCdt: 22_500, venue: { kind: 'none' } });
  c.path = dropTo(c, 0.95);
  const m = compareCase({ ...c, leg: 'master' }, 'master').src;
  const k = compareCase({ ...c, leg: 'carry' }, 'carry').src;
  assert.ok(m.transmuter_fee_usd > 0);
  assert.equal(k.transmuter_fee_usd, 0);
  const conv = m.calls[0]!.outcome.venues[0]!.pull!.converted;
  assert.ok(near(m.transmuter_fee_usd, 0.01 * conv));
  assert.ok(near(k.recalled_usd - m.recalled_usd, m.transmuter_fee_usd));
});

test('edge: delayed class: a mid-window recall that does not cure reverts TimerActive and rolls back (recall_rolled_back_usd)', () => {
  // venue empty at the breach, $5,000 from t = 2 h: the hourly pokes recall it but cannot cure (R_cure ≈ $27k); rolled back
  const c = baseCase({ windowClass: 'delayed_w04', M: 0.9, D: 900_000, P: 900_000, tickS: 60, horizonS: 60_000,
    venue: { kind: 'series', pts: [{ t: 0, usd: 0 }, { t: 7200, usd: 5_000 }] } });
  c.path = dropTo(c, 0.925);
  const { src } = compareCase(c, 'timer active');
  assert.ok(src.t_arm_ts !== null);
  assert.ok(src.recall_rolled_back_usd > 0);
  assert.ok(src.calls.some((k) => k.reason === 'poke' && k.outcome.revertReason === 'TimerActive'));
  assert.ok(src.t_sale_ts !== null && src.t_sale_ts >= (src.t_arm_ts as number) + 28_800);
});

test('edge: the B1 probe defect: a DV view above executable liquidity makes the venue withdraw revert and pay $0', () => {
  // Λ = $7,484 executable; the view adds $6,402 (USDC.balanceOf(aToken) − VUB): the DV asks ~$13,886 and the all-or-nothing withdraw pays 0
  const c = baseCase({ P: 900_000, dvIdle: 5_000, dvCdt: 5_000, venue: { kind: 'constant', usd: 7_484 }, excess: 6_402 });
  c.path = dropTo(c, 0.9005);
  const { est: sim } = compareCase(c, 'B1');
  const pd = sim.run.calls[0].outcome.venues[0].pullDetail;
  assert.equal(pd.venuePaid, 0);
  assert.equal(pd.venueOverAskReverted, true);
  // without the excess the venue pays
  const ok = compareCase({ ...c, excess: 0 }, 'B1 off').est;
  assert.ok(ok.run.calls[0].outcome.venues[0].pullDetail.venuePaid > 0);
});

test('incumbents: Morpho LIF = min(1.15, 1/(0.3·LLTV + 0.7)) and the Aave 50% close factor above HF 0.95', () => {
  assert.ok(near(est.morphoLif(0.915), liquidationIncentiveFactor(0.915)));
  assert.ok(near(est.morphoLif(0.5), liquidationIncentiveFactor(0.5)));
  const c = baseCase({ D: 900_000 });
  c.path = dropTo(c, 0.94); // Aave HF = 0.92/0.94 = 0.9787 > 0.95: close factor 50%
  const { est: sim } = compareCase(c, 'incumbents');
  assert.equal(sim.incumbent.aave.events[0].closeFactorApplied, 0.5);
  assert.ok(near(sim.incumbent.morpho.totals.repaidUsd, 900_000));
});

test('drift guard: estimator PARAMS equal src/membrane/params.ts; incumbent constants equal src/incumbents', () => {
  const P = est.PARAMS;
  const pairs: [string, number][] = [
    ['LIQ_FEE_DEPLOY', srcParams.LIQ_FEE_DEPLOY], ['LIQ_FEE_CAP', srcParams.LIQ_FEE_CAP], ['LIQ_DEBT_MINIMUM_DEPLOY', srcParams.LIQ_DEBT_MINIMUM_DEPLOY],
    ['STIPEND_REF_USD', srcParams.STIPEND_REF_USD], ['STIPEND_REF_BASEFEE_GWEI', srcParams.STIPEND_REF_BASEFEE_GWEI], ['CHUNK_GAS_MULT', srcParams.CHUNK_GAS_MULT],
    ['FEE_RAMP_CAP', srcParams.FEE_RAMP_CAP], ['FEE_CAP_CALLER_RATE', srcParams.FEE_CAP_CALLER_RATE], ['BORROW_LTV_GAP', srcParams.BORROW_LTV_GAP],
    ['USDC_UNIT_USD', srcParams.USDC_UNIT_USD], ['LIQUIDATION_DELAY_S', srcParams.LIQUIDATION_DELAY_S], ['RESIDUAL_DUST_USD', srcParams.RESIDUAL_DUST_USD],
    ['BAN_S_MASTER', srcParams.BAN_S_MASTER], ['W_NO_DELAY', srcParams.W_NO_DELAY], ['W_OWNER_DELAYED', srcParams.W_OWNER_DELAYED],
    ['W_AUTONOMOUS', srcParams.W_AUTONOMOUS], ['TM_USAGE_FEE_DEPLOY', srcParams.TM_USAGE_FEE_DEPLOY], ['MAX_USAGE_FEE', srcParams.MAX_USAGE_FEE],
    ['PROBE_HAIRCUT', srcParams.PROBE_HAIRCUT], ['DV_BUFFER_BPS', srcParams.DV_BUFFER_BPS], ['DV_BUFFER_CDT_SHARE', srcParams.DV_BUFFER_CDT_SHARE],
    ['ONE_BLOCK_S', srcParams.ONE_BLOCK_S], ['K_POKE_S', srcParams.K_POKE_S], ['MAX_LTV_HARD_CAP', srcParams.MAX_LTV_HARD_CAP],
    ['NO_DELAY_LTV_HARD_CAP', srcParams.NO_DELAY_LTV_HARD_CAP], ['MAX_STARTING_LTV', srcParams.MAX_STARTING_LTV],
  ];
  for (const [k, v] of pairs) assert.equal(P[k], v, `PARAMS.${k}`);
  assert.equal(est.LTV_REL_EPS, SRC_LTV_REL_EPS);
  for (const k of ['no_delay', 'delayed_w04', 'delayed_w95', 'delayed_optin_instant'] as const) {
    assert.equal(est.WINDOW_CLASSES[k].w, srcParams.WINDOW_PRESETS[k].w, `w of ${k}`);
    assert.equal(est.WINDOW_CLASSES[k].instant, srcParams.WINDOW_PRESETS[k].instant, `instant of ${k}`);
  }
  const I = est.INCUMBENT_PARAMS;
  assert.equal(I.AAVE_DEFAULT_CLOSE_FACTOR, aaveSrc.AAVE_DEFAULT_CLOSE_FACTOR);
  assert.equal(I.AAVE_CLOSE_FACTOR_HF_THRESHOLD, aaveSrc.AAVE_CLOSE_FACTOR_HF_THRESHOLD);
  assert.equal(I.AAVE_MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD_USD, aaveSrc.AAVE_MIN_BASE_MAX_CLOSE_FACTOR_THRESHOLD_USD);
  assert.equal(I.AAVE_MIN_LEFTOVER_BASE_USD, aaveSrc.AAVE_MIN_LEFTOVER_BASE_USD);
  assert.equal(I.AAVE_FLOAT_REL_TOL, aaveSrc.AAVE_FLOAT_REL_TOL);
  assert.equal(I.MORPHO_LIQUIDATION_CURSOR, morphoSrc.LIQUIDATION_CURSOR);
  assert.equal(I.MORPHO_MAX_LIF, morphoSrc.MAX_LIQUIDATION_INCENTIVE_FACTOR);
});

// ---------------------------------------------------------------------------------------------------------------------
// Named edge cases for the recall ask (askSizing; spec OQ-18, §8.2 "Recall sizing"). Every case runs through compareCase
// (the estimator against the package engine with policy recall_to_B / recall_to_cure / baseline), then asserts the
// mechanism with hand-derived numbers. to_B is the owner's direction of 2026-10-05, not built; to_cure is a counterfactual.
// ---------------------------------------------------------------------------------------------------------------------

/** ramp at L = 0.962 from M = 0.96 (LiquidationEngine.sol:1821-1830). */
const RAMP_962 = 0.002 / 0.962;
const close = (a: number, b: number, rel: number, msg: string): void => {
  assert.ok(Math.abs(a - b) <= rel * Math.max(1, Math.abs(a), Math.abs(b)), `${msg}: ${a} vs ${b}`);
};
const first = (sim: any): any => sim.run.calls[0].outcome;
const sameReplay = (a: any, b: any, label: string): void => {
  for (const f of REPLAY_FIELDS) assert.ok(near(a.run.replay[f], b.run.replay[f]), `${label}: ${f} ${a.run.replay[f]} vs ${b.run.replay[f]}`);
};

test('ask edge: the spec §4.3 worked example: to_B asks D − B·C = $32,000 and lands at B before fees; full_debt asks min(probe, D); to_cure lands at M after fees', () => {
  const base = baseCase({ C: 1_000_000, D: 962_000, M: 0.96, P: 962_000, leg: 'carry', venue: { kind: 'none' } });
  const toB = first(compareCase({ ...base, ask: 'to_B' }, 'worked to_B').est);
  close(toB.recallTarget, 32_000, 1e-12, 'to_B target D − B·C');
  close(toB.venues[0].ask, 32_000, 1e-12, 'to_B ask');
  close(toB.E, 32_000, 1e-12, 'to_B E (carry: fee-free)');
  close(toB.ltvPostRecall, 0.93, 1e-12, 'L′ = B before fees');
  assert.equal(toB.lane, 'recall_only');
  assert.equal(toB.kind, 'cure');
  assert.equal(toB.X, 0);
  close(toB.fees.baseUsd, 32_000, 1e-12, 'fee base min(R_liq, E) = E');
  const fee = 32_000 * (RAMP_962 + 0.01) + 20;                                    // $406.53
  close(toB.fees.totalUsd, fee, 1e-12, 'to_B fees from collateral');
  close(toB.landingLtv, 930_000 / (1_000_000 - fee), 1e-12, 'lands above B by the fees only');
  const full = first(compareCase({ ...base, ask: 'full_debt' }, 'worked full_debt').est);
  close(full.recallTarget, 962_000, 1e-12, 'full_debt target D');
  close(full.venues[0].ask, 0.95 * 962_000, 1e-12, 'full_debt ask = the probe 0.95·P');
  close(full.fees.baseUsd, 32_000 / 0.07, 1e-9, 'full_debt fee base R_liq');
  const fee0 = (32_000 / 0.07) * (RAMP_962 + 0.01) + 20;                          // $5,541.83
  close(full.fees.totalUsd, fee0, 1e-12, 'full_debt fees from collateral');
  assert.ok(fee0 / fee > 13, 'the full-debt ask pays ~13.6× the to-B fees on this breach');
  const cure = first(compareCase({ ...base, ask: 'to_cure' }, 'worked to_cure').est);
  assert.equal(cure.kind, 'cure');
  assert.ok(cure.E > 2000 && cure.E < 2100, `to_cure E ${cure.E} = R_cure $2,000 + M × the cure's fee`);
  close(cure.E - 2000, 0.96 * cure.fees.totalUsd, 1e-9, 'E* − R_cure = M × fee(E*)');
  close(cure.landingLtv, 0.96, 1e-12, 'to_cure lands at M after fees');
  // master, no buffers: the vault converts the whole to-B ask at 1%, so E = 0.99 × ask and L′ is above B by that fee
  const m = first(compareCase({ ...base, ask: 'to_B', leg: 'master' }, 'worked to_B master').est);
  close(m.venues[0].ask, 32_000, 1e-12, 'master to_B ask');
  close(m.transmuterFee, 320, 1e-9, 'Transmuter fee 1% × 32,000 converted');
  close(m.E, 31_680, 1e-9, 'master E');
  close(m.ltvPostRecall, (962_000 - 31_680) / 1_000_000, 1e-12, 'L′ above B by the Transmuter fee (the ask is pre-fee, OQ-18 (a))');
});

test('ask edge: a partial venue (probe below D − B·C) caps every ask at the probe: the first call is the full-debt call, a sale or a cure', () => {
  for (const [P, kind] of [[1_000, 'sell'], [10_000, 'cure']] as const) {
    const base = baseCase({ C: 1_000_000, D: 962_000, M: 0.96, P, leg: 'carry', venue: { kind: 'none' } });
    const runs = Object.fromEntries(ASKS.map((ask) => [ask, compareCase({ ...base, ask }, `partial P ${P} ${ask}`).est])) as Record<AskSizing, any>;
    const o = first(runs.to_B);
    close(o.venues[0].probe, 0.95 * P, 1e-12, 'probe 0.95·P');
    assert.ok(o.venues[0].probe < o.recallTarget, 'the probe is below the to-B target');
    close(o.venues[0].ask, 0.95 * P, 1e-12, 'ask = probe');
    assert.equal(o.kind, kind);
    if (kind === 'sell') {
      // E = $950 < R_cure $2,000: master's sale on the post-recall state (code form, pre-recall D; LiquidationEngine.sol:1748-1761)
      const Lp = (962_000 - 950) / 1_000_000;
      close(o.X, est.repayQuantities(962_000, Lp, 0.93, 2000) - 950, 1e-12, 'X code form');
      close(o.Xconsistent, est.rLiq(962_000 - 950, 1_000_000, 0.93, 2000), 1e-12, 'X consistent form');
    }
    // to_B: target $32,000 > the probe at both sizes, so the ask is the probe and the run is the full-debt run.
    sameReplay(runs.to_B, runs.full_debt, `partial P ${P}: to_B = full_debt`);
    // to_cure: target ≈ $2,042.89. Above the probe at P = 1,000 (the same run), below it at P = 10,000 (its own, smaller ask).
    const oc = first(runs.to_cure);
    if (oc.venues[0].probe < oc.recallTarget) sameReplay(runs.to_cure, runs.full_debt, `partial P ${P}: to_cure = full_debt`);
    else close(oc.venues[0].ask, oc.recallTarget, 1e-12, 'to_cure asks its target when the probe covers it');
    assert.equal(P === 1_000, oc.venues[0].probe < oc.recallTarget);
  }
});

test('ask edge: a partial venue behind the DeploymentVault: idle, then the venue, then the DV CDT buffer (B7); the smaller to-B ask strands less', () => {
  // probe = 0.95 × (DV idle 10,000 + DV CDT 30,000 + venue 5,000) = 42,750; the to-B target is 32,000
  const base = baseCase({ C: 1_000_000, D: 962_000, M: 0.96, P: 962_000, leg: 'carry', dvIdle: 10_000, dvCdt: 30_000, venue: { kind: 'constant', usd: 5_000 } });
  const b = compareCase({ ...base, ask: 'to_B' }, 'DV partial to_B').est;
  const f = compareCase({ ...base, ask: 'full_debt' }, 'DV partial full_debt').est;
  const pb = first(b).venues[0].pullDetail;
  const pf = first(f).venues[0].pullDetail;
  close(first(b).venues[0].ask, 32_000, 1e-12, 'to_B ask');
  close(first(f).venues[0].ask, 42_750, 1e-12, 'full_debt ask = probe');
  for (const p of [pb, pf]) { close(p.dvIdleUsed, 10_000, 1e-12, 'DV idle'); close(p.venuePaid, 5_000, 1e-12, 'venue'); }
  close(pb.stranded, 17_000, 1e-12, 'to_B strands 32,000 − 15,000');
  close(pf.stranded, 27_750, 1e-12, 'full_debt strands 42,750 − 15,000');
  for (const s of [b, f]) { assert.equal(first(s).kind, 'cure'); close(first(s).E, 15_000, 1e-12, 'E = the USDC gathered'); }
  close(b.run.finalState.claimUsd, 962_000 - 15_000 - 17_000, 1e-9, 'to_B vault claim');
  close(f.run.finalState.claimUsd, 962_000 - 15_000 - 27_750, 1e-9, 'full_debt vault claim');
});

test('ask edge: the B1 probe excess: the full-debt ask over-asks the venue and gets $0; the to-B need stays inside executable liquidity and is paid', () => {
  // C 300,000, D 270,150 (L 0.9005, M 0.90, B 0.87): R_cure $150, D − B·C = $9,150. DV idle 5,000, CDT 5,000; the venue
  // executes 7,484 but its view adds 6,402 (B1). Full debt: ask = probe 0.95 × 23,886 = 22,691.70 → the DV asks the venue
  // for 13,886 > 7,484 → the all-or-nothing withdraw pays 0. To B: the DV needs 4,150 from the venue, which it pays.
  const base = baseCase({ C: 300_000, D: 270_150, M: 0.9, P: 270_150, leg: 'carry', dvIdle: 5_000, dvCdt: 5_000, venue: { kind: 'constant', usd: 7_484 }, excess: 6_402 });
  const f = first(compareCase({ ...base, ask: 'full_debt' }, 'B1 full_debt').est);
  const b = first(compareCase({ ...base, ask: 'to_B' }, 'B1 to_B').est);
  close(f.venues[0].ask, 0.95 * 23_886, 1e-12, 'full ask');
  assert.equal(f.venues[0].pullDetail.venueOverAskReverted, true);
  assert.equal(f.venues[0].pullDetail.venuePaid, 0);
  close(f.strandedCdt, 5_000, 1e-12, 'full: DV CDT stranded');
  close(f.E, 5_000, 1e-12, 'full: E = DV idle only');
  close(b.recallTarget, 9_150, 1e-9, 'to_B target');
  assert.equal(b.venues[0].pullDetail.venueOverAskReverted, false);
  close(b.venues[0].pullDetail.venuePaid, 4_150, 1e-9, 'to_B: the venue pays the rest of the ask');
  assert.equal(b.strandedCdt, 0);
  close(b.E, 9_150, 1e-9, 'to_B E');
  for (const o of [f, b]) assert.equal(o.kind, 'cure');
});

test('ask edge: the dMin floor is not applied to the to-B ask (OQ-18 (b) open): below $2,000 it is asked as is; on a small position the stipend locks the cure', () => {
  // (1) C 50,000, D 48,100: D − B·C = $1,600 < dMin $2,000. The ask is $1,600, the cure's fee base is $1,600 (min(R_liq, E)).
  const mid = baseCase({ C: 50_000, D: 48_100, M: 0.96, P: 48_100, leg: 'carry', venue: { kind: 'none' } });
  const o = first(compareCase({ ...mid, ask: 'to_B' }, 'dMin mid to_B').est);
  close(o.venues[0].ask, 1_600, 1e-9, 'ask below dMin, not floored');
  assert.ok(o.rLiq >= 2000, 'R_liq itself is above dMin');
  assert.equal(o.kind, 'cure');
  close(o.fees.baseUsd, 1_600, 1e-9, 'fee base = E');
  close(o.landingLtv, 46_500 / (50_000 - (1_600 * (RAMP_962 + 0.01) + 20)), 1e-12, 'landing');
  // (2) C 500, D 481: the ask is $16; the cure's fee 16 × (ramp + 1%) + $20 = $20.19 > E·C/D = $16.63, so D/C rises and the
  // call reverts LiquidationRaisedLtv with its recall; the keeper sees every retry revert the same way. Full debt cures.
  const small = baseCase({ C: 500, D: 481, M: 0.96, P: 481, leg: 'carry', venue: { kind: 'none' } });
  const s = compareCase({ ...small, ask: 'to_B' }, 'dMin small to_B').est;
  const so = first(s);
  close(so.recallPulled, 16, 1e-9, 'ask $16');
  assert.equal(so.lane, 'recall_only');
  assert.equal(so.kind, 'raised_ltv_revert');
  close(so.rolledBack, 16, 1e-9, 'rolled back');
  close(so.monotone.post, 465 / (500 - (16 * (RAMP_962 + 0.01) + 20)), 1e-12, 'D/C after the would-be cure');
  assert.equal(s.run.replay.raised_ltv_revert, true);
  assert.equal(s.run.replay.cured, false);
  const sf = compareCase({ ...small, ask: 'full_debt' }, 'dMin small full_debt').est;
  assert.equal(sf.run.replay.cured, true, 'the full-debt ask (E = $456.95) cures the same position');
  // (3) a sale after a partial recall keeps master's dMin rule on the sale: C 5,000, D 4,500, M 0.88, probe $95 < the
  // to-B target $250 < dMin: E = 95, L′ = 0.881 > M, R_liq(L′) = $1,055.6 < dMin and D − dMin ≥ dMin → target $2,000.
  const sale = baseCase({ C: 5_000, D: 4_500, M: 0.88, P: 100, leg: 'carry', venue: { kind: 'none' } });
  const t = compareCase({ ...sale, ask: 'to_B' }, 'dMin sale to_B').est;
  close(first(t).recallTarget, 250, 1e-9, 'to_B target below dMin');
  close(first(t).repayTarget, 2_000, 1e-12, 'sale target floored at dMin');
  close(first(t).X, 1_905, 1e-9, 'X = 2,000 − 95');
  sameReplay(t, compareCase({ ...sale, ask: 'full_debt' }, 'dMin sale full_debt').est, 'dMin sale');
});

test('ask edge: delayed class: a partial to-B recall arms, mid-window pokes revert TimerActive and roll back, expiry sells (as full_debt); a refilled venue cures at B', () => {
  // (1) venue empty at the breach, $5,000 from t = 2 h: probe $4,750 < the to-B target ($53,514) and the to-cure target:
  // every call is the full-debt call (arm, TimerActive rollbacks, the expiry sale).
  const c = baseCase({ windowClass: 'delayed_w04', M: 0.9, D: 900_000, P: 900_000, tickS: 60, horizonS: 60_000,
    venue: { kind: 'series', pts: [{ t: 0, usd: 0 }, { t: 7200, usd: 5_000 }] } });
  c.path = dropTo(c, 0.925);
  const full = compareCase({ ...c, ask: 'full_debt' }, 'delayed partial full_debt').est;
  for (const ask of ['to_B', 'to_cure'] as const) {
    const s = compareCase({ ...c, ask }, `delayed partial ${ask}`).est;
    sameReplay(s, full, `delayed partial ${ask}`);
    const r = s.run.replay;
    assert.ok(r.t_arm_ts !== null && r.recall_rolled_back_usd > 0);
    assert.ok(s.run.calls.some((k: any) => k.reason === 'poke' && k.outcome.revertReason === 'TimerActive'));
    assert.ok(r.t_sale_ts !== null && r.t_sale_ts >= r.t_arm_ts + 28_800);
    for (const k of s.run.calls) if (k.outcome.venues[0]?.ask > 0) assert.ok(k.outcome.venues[0].ask < k.outcome.recallTarget, 'the probe caps the ask');
  }
  // (2) the venue refills at t = 2 h: a dry run of the next call cures, so the keeper sends it (reason cure). To B it asks
  // D − B·C at that state and lands at B before fees; to cure it lands at M after fees (carry: no Transmuter fee).
  const r2 = baseCase({ windowClass: 'delayed_w04', M: 0.9, D: 900_000, P: 900_000, leg: 'carry', tickS: 60, horizonS: 40_000,
    venue: { kind: 'series', pts: [{ t: 0, usd: 0 }, { t: 7200, usd: 1e12 }] } });
  r2.path = dropTo(r2, 0.925);
  const C2 = 900_000 / 0.925;
  for (const ask of ['to_B', 'to_cure'] as const) {
    const s = compareCase({ ...r2, ask }, `delayed refill ${ask}`).est;
    const k = s.run.calls.find((x: any) => x.reason === 'cure');
    assert.ok(k, `${ask}: a cure call inside the window`);
    assert.ok(s.run.replay.t_arm_ts !== null && k.outcome.ts >= 7200);
    assert.equal(k.outcome.lane, 'recall_only');
    if (ask === 'to_B') {
      close(k.outcome.recallTarget, srcRecallToBTarget(900_000, C2, 0.87), 1e-12, 'to_B target at the cure call');
      close(k.outcome.ltvPostRecall, 0.87, 1e-12, 'L′ = B');
    } else {
      close(k.outcome.landingLtv, 0.9, 1e-12, 'to_cure lands at M');
    }
  }
});

test('ask edge: to_cure on master: E falls short of the CDT target by the Transmuter fee, each cure lands just above M, and the stipend then locks it', () => {
  // The target counts CDT but the vault converts USDC at 1% (TM-unbound), so E = 0.99 × target and every cure lands a
  // hair above M: the next tick re-breaches. R_cure shrinks to cents, the target to ≈ M·stipend/(1 − Mφ) ≈ $19.58, and
  // once the $20 stipend exceeds E/L the cure reverts LiquidationRaisedLtv (no retry while it would revert the same way).
  const base = baseCase({ C: 1_000_000, D: 962_000, M: 0.96, P: 962_000, venue: { kind: 'none' }, tickS: 12, horizonS: 240 });
  const m = compareCase({ ...base, ask: 'to_cure', leg: 'master' }, 'to_cure master').est;
  const ks = m.run.calls.map((k: any) => k.outcome);
  assert.ok(ks.length >= 5, `${ks.length} calls`);
  const last = ks[ks.length - 1];
  for (const o of ks.slice(0, -1)) {
    assert.equal(o.kind, 'cure');
    close(o.E, 0.99 * o.recallTarget, 1e-12, 'E = 0.99 × the CDT target');
    assert.ok(o.landingLtv > 0.96, `lands above M (${o.landingLtv})`);
  }
  assert.equal(last.kind, 'raised_ltv_revert');
  assert.equal(last.lane, 'recall_only');
  assert.ok(last.recallTarget < 20, `the last target ${last.recallTarget} is below the $20 stipend`);
  assert.equal(m.run.replay.raised_ltv_revert, true);
  assert.equal(m.run.episodes.length, ks.length, 'one episode per call');
  // carry: fee-free, so the first cure lands at M (within float) and no tick has L > M afterwards on a flat path
  const k = compareCase({ ...base, ask: 'to_cure', leg: 'carry' }, 'to_cure carry').est;
  close(first(k).landingLtv, 0.96, 1e-12, 'carry lands at M');
  assert.ok(k.run.calls.length <= 2, `${k.run.calls.length} calls on carry`);
});
