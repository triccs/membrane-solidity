// One Membrane counterpart replay and its rows, shared by the E4 and E3 runners (spec §11 step 3 mapping, §4.4 size
// lines, §6.1 synthetic vault, §4.1–§4.3 engine via membrane/episode.ts, §4.5 SALR, §4.6 rate scenarios).
//
// Counterpart (spec §11 step 3): collateral = the incumbent's collateral, C = the incumbent's equity (C_i − D_i) at the
// start block, L by `ltv_map` (same_ltv: L = L_i, infeasible when L_i > M; same_buffer: L = M − (LT_i − L_i), capped at
// M, infeasible when ≤ 0), D = L·C, P = D (the whole debt deployed). Collateral units = C / the Membrane oracle's start
// price, so the position starts at L on every oracle. B < L ≤ M is feasible on master (OQ-16) and labeled.

import type { FillBound, MembranePositionInit, PricePath, SaleModel } from '../common/contracts.ts';
import type { Bound, EventId, LtvMap, Proxy, ReplayRow, TmScenario, VenueStateRow } from '../schema.ts';
import { buildSyntheticCuratorVault, SYN_CV_BUFFER_FRACTION, syntheticTrackedAumUsd } from '../membrane/curatorVault.ts';
import { DV_BUFFER_BPS, DV_BUFFER_CDT_SHARE } from '../membrane/params.ts';
import type { CuratorVault } from '../membrane/curatorVault.ts';
import { makeConfig, BORROW_LTV_GAP } from '../membrane/params.ts';
import { carryCoverageRequired } from '../membrane/carryCoverage.ts';
import { runEpisodes } from '../membrane/episode.ts';
import type { ReplayOutcomeFields } from '../membrane/episode.ts';
import { median } from '../sources/util.ts';
import { ltvBand } from '../sources/clusters.ts';
import { FillLiquidity } from './liquidity.ts';
import type { VenueSeries } from './liquidity.ts';
import { maxProxy } from './paths.ts';
import type { ClassPoint, SizePoint } from './grid.ts';
import { calmGapBpsYr, membraneSalr } from './rates.ts';
import type { CalmPoint, RateVariant, ScenarioIntegrals } from './rates.ts';
import { cellKeyHash, noCallOutcome, pickOutcome, replayId } from './rows.ts';

/** 10x line: subject + 9 clones (spec §4.4); the subject's index for serve_rank `median` (0-based, the 5th call). */
export const SIZE_10X_N = 10;
export const SERVE_MEDIAN_INDEX = 4;
/** Synthetic-vault buffer variant of every release cell (spec §6.1: b0; b5 is a sensitivity not in the release). */
export const CV_VARIANT = 'b0' as const;

/**
 * Σ of the reference venue_state rows for the synthetic layers (spec §6.1 "Write these as venue_state rows with layer =
 * curator_vault | dv"): a vault's composition is a fixed split of its Σ, but Σ differs per replay (P, P_med, the size line),
 * so the rows show the split at Σ = 100,000 (BASE_CAP, contracts/CuratorRegistry.sol:130, as the transmuter_state
 * reference rows); a replay's state is the same split scaled to its own Σ. A choice of reference, not a pulled value.
 */
export const SYNTHETIC_LAYER_REFERENCE_SIGMA_USD = 100_000;

/** venue_state rows of the synthetic CuratorVaults and their DV at the start block, at Σ = SYNTHETIC_LAYER_REFERENCE_SIGMA_USD. */
export function syntheticLayerStateRows(o: { cvIds: readonly string[]; dvIds: readonly string[]; block: number; ts: number }): VenueStateRow[] {
  const sigma = SYNTHETIC_LAYER_REFERENCE_SIGMA_USD;
  const cvIdle = sigma * SYN_CV_BUFFER_FRACTION[CV_VARIANT];
  const held = sigma - cvIdle;
  const dvBuf = held * (DV_BUFFER_BPS / 10_000);
  const nulls = {
    tx_index_range: null, borrow: null, available_liq: null, underlying_balance: null, deficit: null, utilization: null, supply_rate: null,
    borrow_rate: null, optimal_usage_ratio: null, paused: null, frozen: null, active: null, borrowing_enabled: null, accrued_to_treasury: null,
    supply_cap: null, borrow_cap: null, queue_depth: null, cooldown_s: null, ln_implied_rate: null, mid_px_usd: null, nav_px_usd: null,
    depth_curve: null, proxy: 'none' as Proxy, proxy_err_usd: null,
  };
  return [
    // CuratorVault: Σ of depositor principal; b0 holds no buffer of its own (cdt_buffer 0, usdc_idle = SYN_CV_BUFFER_FRACTION·Σ)
    ...o.cvIds.map((id): VenueStateRow => ({ ...nulls, venue_id: id, block: o.block, ts: o.ts, supply: sigma, cdt_buffer: 0, usdc_idle: cvIdle })),
    // DV: what the vault placed (Σ − CV idle); 5% buffer, half pre-converted to CDT; the rest (supply − cdt_buffer − usdc_idle) in the venue
    ...o.dvIds.map((id): VenueStateRow => ({ ...nulls, venue_id: id, block: o.block, ts: o.ts, supply: held, cdt_buffer: dvBuf * DV_BUFFER_CDT_SHARE, usdc_idle: dvBuf * (1 - DV_BUFFER_CDT_SHARE) })),
  ];
}

// ---------------------------------------------------------------------------------------------------------------
// Counterpart
// ---------------------------------------------------------------------------------------------------------------

export interface Counterpart {
  feasible: boolean;
  reason: 'ltv_above_M' | 'buffer_exceeds_M' | null;
  L: number;
  C: number;
  D: number;
  P: number;
  /** B < L ≤ M: feasible on master, flagged (OQ-16). */
  aboveB: boolean;
}

/** Spec §11 step 3 mapping for one subject at one M. */
export function membraneCounterpart(lltv: number, ltvI: number, equityUsd: number, ltvMap: LtvMap, M: number): Counterpart {
  let L: number;
  let reason: Counterpart['reason'] = null;
  if (ltvMap === 'same_ltv') {
    L = ltvI;
    if (L > M) reason = 'ltv_above_M';
  } else if (ltvMap === 'same_buffer') {
    L = Math.min(M, M - (lltv - ltvI));
    if (!(L > 0)) reason = 'buffer_exceeds_M';
  } else {
    throw new Error(`membraneCounterpart: ltv_map ${ltvMap} needs the §4.5 safe LTV (P2)`);
  }
  if (!(equityUsd > 0)) throw new Error('membraneCounterpart: incumbent equity must be > 0');
  const C = equityUsd;
  const D = L * C;
  return { feasible: reason === null, reason, L, C, D, P: D, aboveB: L > M - BORROW_LTV_GAP && L <= M };
}

export interface Member {
  /** position_key (also the engine owner id). */
  key: string;
  clusterId: string;
  ltvI: number;
  lltvI: number;
  equityUsd: number;
  /** NAV of one unit of the member's collateral at the event start and end (spec §6.4). */
  navStart: number;
  navEnd: number;
  /** Calm points for the member's loop (spec §11 Material); empty → calm gap null. */
  calm: readonly CalmPoint[];
  /** SALR of the member's own incumbent replay on this event (null if not computable). */
  incumbentSalrBps: number | null;
  holdingDaysMedian: number | null;
}

/** P_med (spec §4.4): the cluster's median per-position draw min(P, D) over its feasible members. */
export function clusterPMed(members: readonly Member[], ltvMap: LtvMap, M: number): number | null {
  const ds: number[] = [];
  for (const s of members) {
    const cp = membraneCounterpart(s.lltvI, s.ltvI, s.equityUsd, ltvMap, M);
    if (cp.feasible) ds.push(Math.min(cp.P, cp.D));
  }
  return median(ds);
}

/** Build the size-line positions in serve order and return the subject's index. */
export function sizeLinePositions(subjectKey: string, cp: Counterpart, px0: number, size: SizePoint,
  pMed: number | null): { positions: MembranePositionInit[]; subjectIndex: number } {
  const subject: MembranePositionInit = { owner: subjectKey, collateralUnits: cp.C / px0, debtUsd: cp.D, deployedUsd: cp.P };
  if (size.size === '1x') return { positions: [subject], subjectIndex: 0 };
  if (pMed === null || !(pMed > 0)) throw new Error('sizeLinePositions: 10x needs P_med > 0');
  const clones: MembranePositionInit[] = [];
  for (let i = 1; i < SIZE_10X_N; i++) {
    // Clone of the cluster-median position: own owner, claim P_med, the SUBJECT's LTV (same breach block), spec §4.4.
    clones.push({ owner: `${subjectKey}#clone${i}`, collateralUnits: pMed / cp.L / px0, debtUsd: pMed, deployedUsd: pMed });
  }
  const idx = size.rank === 'first' ? 0 : size.rank === 'median' ? SERVE_MEDIAN_INDEX : SIZE_10X_N - 1;
  return { positions: [...clones.slice(0, idx), subject, ...clones.slice(idx)], subjectIndex: idx };
}

/** §4.4 carry-line coverage: the ordinary bond and lender bridge the synthetic vault's tracked AUM needs (null on master). */
export function lineCoverage(leg: 'master' | 'carry', cp: Counterpart, size: SizePoint, pMed: number | null):
  { bond: number | null; bridge: number | null; labels: string[] } {
  if (leg !== 'carry' || !cp.feasible) return { bond: null, bridge: null, labels: [] };
  const deposits = [cp.P];
  if (size.size === '10x') {
    if (pMed === null || !(pMed > 0)) throw new Error('lineCoverage: 10x needs P_med > 0');
    for (let i = 1; i < SIZE_10X_N; i++) deposits.push(pMed);
  }
  const cov = carryCoverageRequired(syntheticTrackedAumUsd(deposits.map((p) => ({ principalUsd: p })), CV_VARIANT));
  return { bond: cov.bondRequiredUsd, bridge: cov.bridgeRequiredUsd, labels: cov.labels };
}

/** Minimum priceable oracle price on a path (for the no-breach shortcut). */
export function minPriceablePx(path: PricePath): number {
  let m = Infinity;
  for (const t of path.ticks) if (!t.unpriceable && t.collateralPx > 0 && t.collateralPx < m) m = t.collateralPx;
  return m;
}

/**
 * True when D/C can exceed M on a priceable tick. A position that never breaches has no keeper call, so its outcome is
 * noCallOutcome() whatever the venue, leg, policy or latency; the engine is skipped (equality pinned by the tests).
 */
export function canBreach(cp: Counterpart, M: number, px0: number, minPx: number): boolean {
  return cp.L * (px0 / minPx) > M * (1 - 1e-9);
}

// ---------------------------------------------------------------------------------------------------------------
// One engine run
// ---------------------------------------------------------------------------------------------------------------

export interface RunSpec {
  cls: ClassPoint;
  ltvMap: LtvMap;
  leg: 'master' | 'carry';
  policy: ReplayRow['policy_scenario'];
  size: SizePoint;
  fill: FillBound;
  tm: TmScenario;
}

export interface RunContext {
  path: PricePath;
  /** Oracle price at the path's first tick. */
  px0: number;
  /** Ticks after this ts are coarse (step > one block): calls there are counted (`coarse_tick_call`). */
  coarseFromTs: number;
  venueSeries: VenueSeries;
  venueId: string;
  sale: SaleModel;
  /** The DV code probe's excess over executable liquidity (Aave B1: USDC.balanceOf(aToken) − virtualUnderlyingBalance);
   *  omit for a correct probe (ERC-4626 maxWithdraw over MetaMorpho is executable). */
  probeExcess?: (block: number) => number;
}

export interface MembraneRun {
  outcome: ReplayOutcomeFields;
  labels: string[];
  coarseCall: boolean;
  engineRun: boolean;
  /** Subject end state: units, debt, claim; the first committed call's ts. */
  end: { units: number; debt: number; claim: number; changeTs: number | null };
  usedHeldLiquidity: boolean;
  /** The engine queried the sale model (a sell lane ran, dry or sent): the outcome depends on it. */
  saleRead: boolean;
  /** A sent call sold or tried to sell (committed sale, LiquidationRaisedLtv after a sale, or a refused sell wall). */
  saleAttempted: boolean;
}

/**
 * Spec §7.2 null policy / §7.1 bound: an input the model cannot observe at a block is run on both sides. The best side
 * holds a venue's last pulled liquidity past the pull end and takes the sale model's own side; the worst side gives the
 * venue NO liquidity past its last pulled row (HELD_WORST_LIQUIDITY_USD) and uses the worst sale model the runner
 * supplies. A (spec, cluster) whose best runs never read either input writes bound = none.
 */
export type RunSide = 'best' | 'worst';

export function runMembraneOnce(subjectKey: string, clusterId: string, cp: Counterpart, spec: RunSpec, kFirstS: number,
  kExpS: number, pMed: number | null, ctx: RunContext): MembraneRun {
  const { positions, subjectIndex } = sizeLinePositions(subjectKey, cp, ctx.px0, spec.size, pMed);
  const liq = new FillLiquidity(ctx.venueSeries, spec.fill);
  let saleQueries = 0;
  const sale: SaleModel = { discount(block: number, usd: number): number | null { saleQueries++; return ctx.sale.discount(block, usd); } };
  const vault: CuratorVault = buildSyntheticCuratorVault({
    clusterId, venueId: ctx.venueId, variant: CV_VARIANT,
    depositors: positions.map((p) => ({ owner: p.owner, principalUsd: p.deployedUsd })),
    returnLeg: spec.leg, policy: spec.policy, tm: spec.tm, externalLiquidity: liq.exec, onExternalCommit: liq.onCommit,
    probeLiquidity: ctx.probeExcess ? (block, c) => liq.query(block, c.takenInBlockUsd + c.positionUsd) + ctx.probeExcess!(block) : undefined,
    entryKind: 'dv',
  });
  const cfg = makeConfig({ windowClass: spec.cls.windowClass, M: spec.cls.M, returnLeg: spec.leg, tm: spec.tm, kFirstS, kExpS,
    policy: spec.policy });
  const res = runEpisodes(positions, ctx.path, cfg, [vault], sale);
  const r = res[subjectIndex]!;
  const coarseCall = r.calls.some((c) => c.outcome.ts > ctx.coarseFromTs);
  const labels = r.labels.map((l) => l.split(vault.id).join('cv-syn'));
  labels.push(`ban_s:${cfg.banS}`, `ban_rule:${cfg.banRule}`);
  const mid = r.calls.filter((c) => c.reason === 'poke' || c.reason === 'mid_window_above_T');
  if (mid.length > 0) labels.push('mid_window_call');
  if (mid.some((c) => c.outcome.kind === 'partial_recall')) labels.push('mid_window_partial_recall_committed');
  const change = r.calls.find((c) => !c.outcome.reverted && !c.outcome.dryRun && (c.outcome.E > 0 || c.outcome.sale !== null || c.outcome.fees !== null));
  return {
    outcome: pickOutcome(r), labels, coarseCall, engineRun: true,
    end: { units: r.finalState.collateralUnits, debt: r.finalState.debtUsd, claim: vault.owner(subjectKey).claimUsd,
      changeTs: change ? change.outcome.ts : null },
    usedHeldLiquidity: liq.usedAfterLastRow,
    saleRead: saleQueries > 0,
    saleAttempted: r.calls.some((c) => c.outcome.sale !== null || c.outcome.kind === 'sale_revert'),
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Rows
// ---------------------------------------------------------------------------------------------------------------

export interface RowContext {
  event: EventId;
  oracle: ReplayRow['oracle_id'];
  collateral: string;
  /** The synthetic vault's external venue (the replay's venue_id). */
  venueId: string;
  venueProxy: boolean;
  curatorVaultId: string;
  startTs: number;
  endTs: number;
  /** Integrals of each rate variant over the event (rates.ts scenarioIntegrals), keyed by variantKey. */
  integrals: (v: RateVariant) => ScenarioIntegrals;
  y0: number;
}

export interface RowsOut {
  rows: ReplayRow[];
  /** replay_id → ΔSALR (Membrane − the member's incumbent), bps; for the Material test. */
  delta: Map<string, number>;
}

/** Inputs of the rows of one (spec, member, latency) run. */
export interface RowsForRun {
  member: Member;
  cp: Counterpart;
  spec: RunSpec;
  rates: readonly RateVariant[];
  kFirstS: number | null;
  kExpS: number | null;
  /** null: no engine run (infeasible, or the no-breach shortcut). */
  run: MembraneRun | null;
  /** Proxy of the oracle path, of the venue liquidity read (when it called), of a held liquidity value, of the sale model. */
  pathProxy: Proxy;
  venueProxy: Proxy;
  heldProxy: Proxy;
  /** Sides of the sale model's inputs (e.g. the AMM-only PT sale and the SY leg); counted when the run read the sale model. */
  saleProxies: readonly Proxy[];
  px0: number;
  bond: number | null;
  bridge: number | null;
  /** Side of the bridge rule (CARRY_BRIDGE_EXPOSURE_RULE: bound_worst); counted when bridge_required_usd is written. */
  bridgeProxy: Proxy;
  /** Which side of a paired input this row ran (spec §7.1 `bound`); 'none' when no paired input was read. */
  bound: Bound;
  ctx: RowContext;
  out: RowsOut;
}

/** Spec §7.1: a replay's proxy is the highest among its inputs. Returns it and whether the inputs sit on both sides. */
export function rowProxy(o: Pick<RowsForRun, 'cp' | 'run' | 'pathProxy' | 'venueProxy' | 'heldProxy' | 'saleProxies' | 'bridge' | 'bridgeProxy'>):
  { proxy: Proxy; inputs: Proxy[]; mixedSides: boolean } {
  const outcome = o.run ? o.run.outcome : noCallOutcome();
  const inputs: Proxy[] = [];
  if (o.cp.feasible) {
    inputs.push(o.pathProxy);
    if (outcome.n_calls > 0) inputs.push(o.venueProxy);
    if (o.run && o.run.usedHeldLiquidity) inputs.push(o.heldProxy);
    if (o.run && o.run.saleRead) inputs.push(...o.saleProxies);
  }
  if (o.bridge !== null) inputs.push(o.bridgeProxy);
  const proxy = inputs.length ? maxProxy(...inputs) : 'none';
  return { proxy, inputs, mixedSides: inputs.includes('bound_best') && inputs.includes('bound_worst') };
}

/** Label on a row whose inputs sit on both proxy sides (spec §7.1 gives no rule for it; MANIFEST label count). */
export const PROXY_SIDES_MIXED = 'proxy_sides_mixed' as const;

/** Write the rows of one (spec, member, latency) run: one per rate variant (they share the engine outcome). */
export function rowsForRun(o: RowsForRun): { mixedSides: boolean } {
  const { member, cp, spec, ctx } = o;
  const outcome = o.run ? o.run.outcome : noCallOutcome();
  const { proxy, mixedSides } = rowProxy(o);
  const unitsStart = cp.C / o.px0;
  for (const v of o.rates) {
    const cell = cellKeyHash({
      mechanism: 'spec', return_leg: spec.leg, stress_scenario: v.stress_scenario, bond_scenario: v.bond_scenario,
      event_id: ctx.event, cluster_id: member.clusterId, protocol: 'membrane', collateral: ctx.collateral, venue_id: ctx.venueId,
      curator_vault_id: ctx.curatorVaultId, ltv_band: ltvBand(spec.cls.M, cp.L), ltv_map: spec.ltvMap,
      size_line: spec.size.size, serve_rank: spec.size.rank, window_class: spec.cls.windowClass, m_used: spec.cls.mUsed,
      oracle_id: ctx.oracle, rate_scenario: v.rate_scenario, ov_scenario: v.ov_scenario, tm_scenario: spec.tm,
      policy_scenario: spec.policy, borrower_policy: 'none', fill_rule: spec.fill, bound: o.bound,
    });
    let salr: number | null = null;
    let gap: number | null = null;
    if (cp.feasible) {
      salr = membraneSalr({
        unitsStart, unitsEnd: o.run ? o.run.end.units : unitsStart, navStart: member.navStart, navEnd: member.navEnd,
        claimStart: cp.P, claimEnd: o.run ? o.run.end.claim : cp.P, debtStart: cp.D, debtEnd: o.run ? o.run.end.debt : cp.D,
        changeTs: o.run ? o.run.end.changeTs : null, startTs: ctx.startTs, endTs: ctx.endTs, rates: ctx.integrals(v),
      }).salrBps;
      if (member.calm.length > 0) {
        gap = calmGapBpsYr({ equityUsd: cp.C, incumbentLtv: member.ltvI, membraneLtv: cp.L, points: member.calm, y0: ctx.y0, variant: v });
      }
    }
    const rid = replayId(cell, member.key, cp.feasible ? o.kFirstS : null, cp.feasible ? o.kExpS : null);
    o.out.rows.push({
      replay_id: rid, cell_key: cell, mechanism: 'spec', return_leg: spec.leg, event_id: ctx.event, cluster_id: member.clusterId,
      protocol: 'membrane', collateral: ctx.collateral, venue_id: ctx.venueId, curator_vault_id: ctx.curatorVaultId, ltv: cp.L,
      ltv_map: spec.ltvMap, infeasible: !cp.feasible, venue_proxy: ctx.venueProxy, size_line: spec.size.size,
      serve_rank: spec.size.rank, size_usd: Math.max(0, cp.D), p_over_d: 1, window_class: spec.cls.windowClass,
      m_used: spec.cls.mUsed, m_value: spec.cls.M, oracle_id: ctx.oracle, rate_scenario: v.rate_scenario,
      stress_scenario: v.stress_scenario, bond_scenario: v.bond_scenario, ov_scenario: v.ov_scenario, tm_scenario: spec.tm,
      policy_scenario: spec.policy, borrower_policy: 'none', fill_rule: spec.fill,
      k_first_s: cp.feasible ? o.kFirstS : null, k_exp_s: cp.feasible ? o.kExpS : null,
      ...outcome, bond_required_usd: o.bond, bridge_required_usd: o.bridge, salr_bps: salr, calm_gap_bps_yr: gap,
      holding_days_median: member.holdingDaysMedian, proxy, proxy_err_usd: null, bound: o.bound,
    });
    if (salr !== null && member.incumbentSalrBps !== null) o.out.delta.set(rid, salr - member.incumbentSalrBps);
  }
  return { mixedSides };
}
