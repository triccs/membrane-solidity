// E4 replay (spec §5 E4 row, §11 steps 3–4, §4.4, §6.1, §8.2 incumbent legs): Morpho PT-reUSD-10DEC2026 loopers at
// t0 = block 25,829,822, their incumbent outcome, and a Membrane carry counterpart per cluster member, on EV-4 (the real
// path, Wamia's fork replay) and EV-4s (the synthetic repricing), under the oracle set of paths.ts.
//
// Membrane counterpart (spec §11 step 3): collateral = the same PT, C = the incumbent's equity (C_i − D_i) at t0 (USD at
// the Morpho oracle), L by `ltv_map` (same_ltv: L = L_i, infeasible when L_i > M; same_buffer: L = M − (LLTV_i − L_i),
// capped at M, infeasible when that is ≤ 0), D = L·C, P = D (the whole debt deployed). Collateral units = C / the
// Membrane oracle's t0 price, so the position starts at L on every oracle. A row with B < L ≤ M is feasible on master
// (B limits no borrowing, OQ-16) and is reported through `ltv > m_value − 0.03`.
//
// Recall venue (spec §6.1): one synthetic USDC CuratorVault `cv-syn-<cluster>-<venue>-b0` per cell whose depositors are
// only the size-line positions; one DV (erc4626 variant) over the Morpho USDC market. The spec's DV target is the
// MetaMorpho vault with the largest supply in that market id at t0, which is not resolvable offline, so the market itself
// stands in and every Membrane row carries `venue_proxy = true`. The external venue's liquidity is not in any offline file
// (Wamia's market snapshot holds only liquidatable stats: sources/wamia.ts wamiaVenueStateRows), so it is a paired proxy
// (VENUE_LIQUIDITY_PROXY) and each replay records its side in `bound`.

import type { ExternalLiquidityFn } from '../membrane/curatorVault.ts';
import { buildSyntheticCuratorVault, syntheticVaultId } from '../membrane/curatorVault.ts';
import { constantSale } from '../membrane/mocks.ts';
import { makeConfig, BORROW_LTV_GAP, LIQ_FEE_DEPLOY, STIPEND_REF_USD, LIQ_DEBT_MINIMUM_DEPLOY, DV_BUFFER_BPS, BAN_S_MASTER } from '../membrane/params.ts';
import { runEpisodes } from '../membrane/episode.ts';
import type { EpisodeResult, ReplayOutcomeFields } from '../membrane/episode.ts';
import type { MembranePositionInit } from '../common/contracts.ts';
import type {
  LtvMap, OraclePathRow, PositionRow, Proxy, ReplayRow, ReturnLegRow, VenueRow, VenueStateRow,
} from '../schema.ts';
import { clusterPositions, ltvBand } from '../sources/clusters.ts';
import type { ClusterSummary } from '../sources/clusters.ts';
import {
  E4_LLTV, LOAN_ASSET_USD, PT_ASSET_USD, WAMIA_MARKETS, WAMIA_SOURCE, loadWamiaBaselinePath, loadWamiaForkPositions,
  loadWamiaLiquidations, wamiaLiquidatedBorrowers, wamiaPositionRows, wamiaVenueStateRows, endOfBlockPoints,
} from '../sources/wamia.ts';
import type { WamiaForkPositions, WamiaLiquidation, WamiaMarket, WamiaPathPoint, WamiaPosition, WamiaReconciliation } from '../sources/wamia.ts';
import { resolveSalt, walletHash, median } from '../sources/util.ts';
import { CHAIN_ID, E4_ADDRESSES, E4_ANCHORS, E4_COLLATERAL, E4_PT_EXPIRY_TS, TOKENS } from '../sources/events.ts';
import { morphoRuleLiquidator, liquidationIncentiveFactor } from '../incumbents/morphoBlue.ts';
import { buildE4Paths, coarseFromS, maxProxy, oraclePathRows, seriesKey } from './paths.ts';
import type { E4Event, E4Paths, OracleSeries } from './paths.ts';
import type { CellSpec, VenueBound } from './grid.ts';
import { cellKeyHash, noCallOutcome, pickOutcome, replayId } from './rows.ts';
import type { ProxyEntry } from './rows.ts';

// ---------------------------------------------------------------------------------------------------------------
// Named assumptions
// ---------------------------------------------------------------------------------------------------------------

/** The external venue under the synthetic vault's DV: the Morpho PT-reUSD/USDC market (venue_proxy = true, see header). */
export const E4_MEMBRANE_VENUE_ID = WAMIA_MARKETS.usdc.venueId;
export const E4_DV_ID = `dv-${E4_MEMBRANE_VENUE_ID}`;

/**
 * ASSUMPTION: the external venue's instant liquidity is not offline, so it runs on two sides (spec §7.2: "a model that
 * cannot run at a block writes two rows that differ only in proxy"):
 *  - best: every Membrane request to the venue fills (Λ ≥ request at every block);
 *  - worst: the venue pays 0, so recall is the DV's USDC idle only (its CDT buffer half strands, B7).
 * The Morpho USDC market had ≥ $71.1M borrowed at t0 (Wamia per-user sum) and received $35.19M of liquidation repays in
 * the event, so `best` is the likelier side for E4; `worst` is the buffer-only stress bound.
 */
export const VENUE_LIQUIDITY_PROXY: Readonly<Record<VenueBound, { proxy: Proxy; description: string; fn: ExternalLiquidityFn }>> = {
  best: { proxy: 'bound_best', description: 'every request to the Morpho USDC market fills', fn: (_b, cum) => cum },
  worst: { proxy: 'bound_worst', description: 'the Morpho USDC market pays 0 (DV USDC idle only)', fn: () => 0 },
};

/**
 * ASSUMPTION: sell-wall discount on the PT sale, constant at every size (spec §3.5: LiqQueue bids = 0 pre-launch, all of
 * X goes to the sell wall). The Pendle depth model (venues/pendle.ts) needs the market reserves (totalPt, totalSy,
 * scalarRoot, lnFeeRateRoot), which no offline file holds. Sizing evidence: Wamia's fork trade of 100,000 SY into PT at
 * 04:3x paid 0.949049 per PT against a pre-trade spot of 0.947196, 19.6 bps (wamia@f54a161
 * results/scenario-taker-100k-L1/buys.json); 50 bps is the spec's "stressed but orderly" level (§6.4). Applied to Pendle
 * spot (marketPx). Every replay with a sale carries proxy bound_worst (§3.5).
 */
export const PT_SALE_DISCOUNT_PROXY = 0.005;
export const SALE_PROXY_SIDE: Proxy = 'bound_worst';

/** Transmuter scenario and synthetic-vault buffer variant of every E4 Membrane cell (spec §6.1; OQ-8 pending). */
export const E4_TM = 'TM-unbound' as const;
export const E4_CV_VARIANT = 'b0' as const;

/** 10x line: subject + 9 clones (spec §4.4); the subject's index for serve_rank `median` (0-based, the 5th call). */
export const SIZE_10X_N = 10;
export const SERVE_MEDIAN_INDEX = 4;

/** ASSUMPTION: incumbent debt does not accrue over the event (the Morpho markets' borrow-rate path is not offline). At
 *  ~10% APR, a 24 h window adds ~0.03% of debt; labeled on every incumbent row. */
export const INCUMBENT_ACCRUAL = { kind: 'none' } as const;

/**
 * Leg-dependent scenario labels (spec §4.6). The engine does not accrue interest inside the event, so the rate scenario
 * is a label on the replay, not an input to its outcome. Carry: stress gate off, bond carry_code (OQ-5; no realized
 * venue loss occurs in these replays, so the bond never acts), ov0 (no declared protocol rate).
 */
export const LEG_SCENARIOS = {
  master: { rate_scenario: 'MR-CODE', stress_scenario: 'n/a', bond_scenario: 'none', ov_scenario: 'n/a' },
  carry: { rate_scenario: 'MR-CARRY', stress_scenario: 'off', bond_scenario: 'carry_code', ov_scenario: 'ov0' },
} as const;

/**
 * Venue-ban duration on every line, carry included: "A `carry` line uses master's 1-day ban; this 12h ban is the
 * `carry_ban_12h` sensitivity" (spec §3.4 table, §3.3 "What a carry line runs"); master `VENUE_BAN_DURATION = 1 days`
 * (contracts/Cdp.sol:249). makeConfig's default for carry is the Carry branch's own 12h (membrane/params.ts banSecondsFor),
 * so it is overridden here. The engine still keeps the venue pointer on carry (the Carry rule, engine.ts `ban`), where
 * master removes it: a remaining difference, labeled `carry_ban_pointer_kept` on carry rows.
 */
export const LINE_BAN_S = BAN_S_MASTER;

/** `BASE_CAP = 100_000e18` bond-free AUM per vault on master (contracts/CuratorRegistry.sol:130; spec §4.4). */
export const BASE_CAP_USD = 100_000;

// ---------------------------------------------------------------------------------------------------------------
// Inputs
// ---------------------------------------------------------------------------------------------------------------

export interface E4Subject {
  /** position_key of the incumbent row (also the engine owner id of the subject). */
  key: string;
  row: PositionRow;
  incumbentVenue: string;
  wamia: WamiaPosition;
  /** C_i − D_i at the Morpho oracle at t0, USD. */
  equityUsd: number;
}

export interface E4Inputs {
  fork: WamiaForkPositions;
  points: WamiaPathPoint[];
  subjects: E4Subject[];
  /** Clustered looper rows (the `positions` table). */
  positions: PositionRow[];
  clusters: ClusterSummary[];
  excluded: number;
  liquidations: WamiaLiquidation[];
  reconciliation: WamiaReconciliation;
  paths: E4Paths;
  hashSalt: 'env' | 'dev';
}

/** Load the Wamia positions, cluster them (sources/clusters.ts), and build the oracle paths. */
export function loadE4Inputs(env: Record<string, string | undefined> = process.env, opts: { clusterFilter?: (id: string) => boolean } = {}): E4Inputs {
  const fork = loadWamiaForkPositions();
  const base = loadWamiaBaselinePath();
  const pr = wamiaPositionRows(fork, env);
  const cl = clusterPositions(pr.items);
  const { salt } = resolveSalt(env);
  const byKey = new Map<string, WamiaPosition>();
  for (const p of fork.positions) {
    const venue = WAMIA_MARKETS[p.market].venueId;
    byKey.set(`EV-4:morpho:${venue}:${walletHash(p.user, salt)}`, p);
  }
  const subjects: E4Subject[] = [];
  cl.rows.forEach((row, i) => {
    if (opts.clusterFilter && !opts.clusterFilter(row.cluster_id)) return;
    const w = byKey.get(row.position_key);
    if (!w) throw new Error(`loadE4Inputs: no Wamia position for ${row.position_key}`);
    const collUsd = w.collateralPt * w.oraclePx * LOAN_ASSET_USD;
    subjects.push({ key: row.position_key, row, incumbentVenue: cl.venues[i], wamia: w, equityUsd: collUsd - w.borrowUsd });
  });
  const liq = loadWamiaLiquidations(fork);
  return {
    fork, points: base.points, subjects, positions: cl.rows, clusters: cl.clusters, excluded: cl.excluded.length,
    liquidations: liq.liquidations, reconciliation: liq.reconciliation, paths: buildE4Paths(base.points), hashSalt: pr.hashSalt,
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Membrane counterpart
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

function counterpartOf(s: E4Subject, ltvMap: LtvMap, M: number): Counterpart {
  return membraneCounterpart(s.row.lltv_or_lt, s.row.ltv, s.equityUsd, ltvMap, M);
}

/** P_med (spec §4.4): the cluster's median per-position draw min(P, D) over its feasible members. */
export function clusterPMed(members: readonly E4Subject[], ltvMap: LtvMap, M: number): number | null {
  const ds: number[] = [];
  for (const s of members) {
    const cp = counterpartOf(s, ltvMap, M);
    if (cp.feasible) ds.push(Math.min(cp.P, cp.D));
  }
  return median(ds);
}

// ---------------------------------------------------------------------------------------------------------------
// One Membrane replay
// ---------------------------------------------------------------------------------------------------------------

export interface MembraneRun {
  outcome: ReplayOutcomeFields;
  labels: string[];
  coarseCall: boolean;
  engineRun: boolean;
}

/** Minimum priceable oracle price on a path (for the no-breach shortcut). */
export function minPriceablePx(s: OracleSeries): number {
  let m = Infinity;
  for (const t of s.path.ticks) if (!t.unpriceable && t.collateralPx > 0 && t.collateralPx < m) m = t.collateralPx;
  return m;
}

/**
 * True when D/C can exceed M on a priceable tick. A position that never breaches has no keeper call, so its outcome is
 * noCallOutcome() whatever the venue, leg, policy or latency; the engine is skipped for it (equality is pinned by
 * test/replay.e4.test.ts). The margin keeps any tick within 1e-9 of M on the engine path.
 */
export function canBreach(cp: Counterpart, M: number, px0: number, minPx: number): boolean {
  return cp.L * (px0 / minPx) > M * (1 - 1e-9);
}

/** Build the size-line positions in serve order and return the subject's index. */
export function sizeLinePositions(subjectKey: string, cp: Counterpart, px0: number, spec: Pick<CellSpec, 'size'>,
  pMed: number | null): { positions: MembranePositionInit[]; subjectIndex: number } {
  const subject: MembranePositionInit = { owner: subjectKey, collateralUnits: cp.C / px0, debtUsd: cp.D, deployedUsd: cp.P };
  if (spec.size.size === '1x') return { positions: [subject], subjectIndex: 0 };
  if (pMed === null || !(pMed > 0)) throw new Error('sizeLinePositions: 10x needs P_med > 0');
  const clones: MembranePositionInit[] = [];
  for (let i = 1; i < SIZE_10X_N; i++) {
    // Clone of the cluster-median position: own owner, claim P_med, the SUBJECT's LTV (same breach block), spec §4.4.
    clones.push({ owner: `${subjectKey}#clone${i}`, collateralUnits: pMed / cp.L / px0, debtUsd: pMed, deployedUsd: pMed });
  }
  const idx = spec.size.rank === 'first' ? 0 : spec.size.rank === 'median' ? SERVE_MEDIAN_INDEX : SIZE_10X_N - 1;
  const positions = [...clones.slice(0, idx), subject, ...clones.slice(idx)];
  return { positions, subjectIndex: idx };
}

export function runMembraneOnce(subjectKey: string, clusterId: string, cp: Counterpart, series: OracleSeries, spec: CellSpec,
  kFirstS: number, kExpS: number, pMed: number | null): MembraneRun {
  const { positions, subjectIndex } = sizeLinePositions(subjectKey, cp, series.px0, spec, pMed);
  const vault = buildSyntheticCuratorVault({
    clusterId, venueId: E4_MEMBRANE_VENUE_ID, variant: E4_CV_VARIANT,
    depositors: positions.map((p) => ({ owner: p.owner, principalUsd: p.deployedUsd })),
    returnLeg: spec.leg, policy: spec.policy, tm: E4_TM, externalLiquidity: VENUE_LIQUIDITY_PROXY[spec.bound].fn, entryKind: 'dv',
  });
  const cfg = makeConfig({ windowClass: spec.cls.windowClass, M: spec.cls.M, returnLeg: spec.leg, tm: E4_TM, kFirstS, kExpS,
    policy: spec.policy, banS: LINE_BAN_S });
  const res: EpisodeResult[] = runEpisodes(positions, series.path, cfg, [vault], constantSale(PT_SALE_DISCOUNT_PROXY));
  const r = res[subjectIndex];
  const coarseTs = series.path.ticks[0].ts + coarseFromS(series.event);
  const coarseCall = r.calls.some((c) => c.outcome.ts > coarseTs);
  const vid = vault.id;
  const labels = r.labels.map((l) => l.split(vid).join('cv-syn'));
  labels.push(`ban_s:${LINE_BAN_S}`);
  if (spec.leg === 'carry') labels.push('carry_ban_pointer_kept');
  return { outcome: pickOutcome(r), labels, coarseCall, engineRun: true };
}

// ---------------------------------------------------------------------------------------------------------------
// Membrane replay rows over a set of cells
// ---------------------------------------------------------------------------------------------------------------

export interface E4MembraneStats {
  cells: number;
  replays: number;
  infeasibleRows: number;
  engineRuns: number;
  shortcutRuns: number;
  coarseCalls: number;
}

export interface E4MembraneOutput {
  rows: ReplayRow[];
  labelCounts: Map<string, number>;
  stats: E4MembraneStats;
}

function addLabels(m: Map<string, number>, ls: Iterable<string>): void {
  for (const l of new Set(ls)) m.set(l, (m.get(l) ?? 0) + 1);
}

/** Every replay of every cell spec, for every cluster member. */
export function runMembraneCells(inputs: E4Inputs, cells: readonly CellSpec[],
  onProgress?: (done: number, total: number) => void): E4MembraneOutput {
  const byCluster = new Map<string, E4Subject[]>();
  for (const s of inputs.subjects) {
    const a = byCluster.get(s.row.cluster_id) ?? [];
    a.push(s);
    byCluster.set(s.row.cluster_id, a);
  }
  const rows: ReplayRow[] = [];
  const labelCounts = new Map<string, number>();
  const stats: E4MembraneStats = { cells: 0, replays: 0, infeasibleRows: 0, engineRuns: 0, shortcutRuns: 0, coarseCalls: 0 };
  const minPxCache = new Map<string, number>();
  const cellSet = new Set<string>();
  let done = 0;
  for (const spec of cells) {
    const series = inputs.paths.series.get(seriesKey(spec.event, spec.oracle));
    if (!series) throw new Error(`runMembraneCells: no path ${spec.event} ${spec.oracle}`);
    const sk = seriesKey(spec.event, spec.oracle);
    let minPx = minPxCache.get(sk);
    if (minPx === undefined) { minPx = minPriceablePx(series); minPxCache.set(sk, minPx); }
    const M = spec.cls.M;
    for (const [clusterId, members] of byCluster) {
      const pMed = spec.size.size === '10x' ? clusterPMed(members, spec.ltvMap, M) : null;
      const vaultId = syntheticVaultId(clusterId, E4_MEMBRANE_VENUE_ID, E4_CV_VARIANT);
      const legS = LEG_SCENARIOS[spec.leg];
      for (const s of members) {
        const cp = counterpartOf(s, spec.ltvMap, M);
        const cell = cellKeyHash({
          mechanism: 'spec', return_leg: spec.leg, stress_scenario: legS.stress_scenario, bond_scenario: legS.bond_scenario,
          event_id: spec.event, cluster_id: clusterId, protocol: 'membrane', collateral: E4_COLLATERAL,
          venue_id: E4_MEMBRANE_VENUE_ID, curator_vault_id: vaultId, ltv_band: ltvBand(M, cp.L), ltv_map: spec.ltvMap,
          size_line: spec.size.size, serve_rank: spec.size.rank, window_class: spec.cls.windowClass, m_used: spec.cls.mUsed,
          oracle_id: spec.oracle, rate_scenario: legS.rate_scenario, ov_scenario: legS.ov_scenario, tm_scenario: E4_TM,
          policy_scenario: spec.policy, borrower_policy: 'none', fill_rule: 'back', bound: spec.bound,
        });
        cellSet.add(cell);
        const base = {
          cell_key: cell, mechanism: 'spec' as const, return_leg: spec.leg, event_id: spec.event, cluster_id: clusterId,
          protocol: 'membrane' as const, collateral: E4_COLLATERAL, venue_id: E4_MEMBRANE_VENUE_ID, curator_vault_id: vaultId,
          ltv: cp.L, ltv_map: spec.ltvMap, venue_proxy: true, size_line: spec.size.size, serve_rank: spec.size.rank,
          // An infeasible same_buffer mapping can give L ≤ 0 (buffer wider than M): ltv keeps the mapped value, size 0.
          size_usd: Math.max(0, cp.D), p_over_d: 1, window_class: spec.cls.windowClass, m_used: spec.cls.mUsed, m_value: M,
          oracle_id: spec.oracle, rate_scenario: legS.rate_scenario, stress_scenario: legS.stress_scenario,
          bond_scenario: legS.bond_scenario, ov_scenario: legS.ov_scenario, tm_scenario: E4_TM, policy_scenario: spec.policy,
          borrower_policy: 'none' as const, fill_rule: 'back' as const, salr_bps: null, calm_gap_bps_yr: null,
          holding_days_median: null, proxy_err_usd: null, bound: spec.bound,
        };
        if (!cp.feasible) {
          rows.push({ ...base, replay_id: replayId(cell, s.key, null, null), infeasible: true, k_first_s: null, k_exp_s: null,
            ...noCallOutcome(), proxy: 'none' });
          stats.infeasibleRows++;
          addLabels(labelCounts, [`infeasible:${cp.reason}`]);
          continue;
        }
        const breach = canBreach(cp, M, series.px0, minPx);
        if (spec.size.size === '10x' && breach && (pMed === null || !(pMed > 0))) throw new Error('runMembraneCells: no P_med');
        for (const kf of spec.kFirst) for (const ke of spec.kExp) {
          let run: MembraneRun;
          if (!breach) {
            run = { outcome: noCallOutcome(), labels: [], coarseCall: false, engineRun: false };
            stats.shortcutRuns++;
          } else {
            run = runMembraneOnce(s.key, clusterId, cp, series, spec, kf, ke, pMed);
            stats.engineRuns++;
          }
          const o = run.outcome;
          let proxy: Proxy = series.path.proxy;
          if (o.n_calls > 0) proxy = maxProxy(proxy, VENUE_LIQUIDITY_PROXY[spec.bound].proxy);
          if (o.t_sale_ts !== null || o.exposed_usd > 0) proxy = maxProxy(proxy, SALE_PROXY_SIDE);
          rows.push({ ...base, replay_id: replayId(cell, s.key, kf, ke), infeasible: false, k_first_s: kf, k_exp_s: ke, ...o, proxy });
          stats.replays++;
          if (run.coarseCall) stats.coarseCalls++;
          const ls = [...series.labels, ...run.labels, `venue_liquidity:${spec.bound}`];
          if (o.n_calls > 0) ls.push(`sale_discount_constant:${PT_SALE_DISCOUNT_PROXY}`);
          if (cp.aboveB) ls.push('ltv_above_B_feasible_on_master');
          if (run.coarseCall) ls.push('coarse_tick_call');
          addLabels(labelCounts, ls);
        }
      }
    }
    done++;
    if (onProgress) onProgress(done, cells.length);
  }
  stats.cells = cellSet.size;
  return { rows, labelCounts, stats };
}

// ---------------------------------------------------------------------------------------------------------------
// Incumbent (Morpho Blue) rows
// ---------------------------------------------------------------------------------------------------------------

export interface IncumbentCheck {
  /** Rule liquidations on EV-4 vs observed mainnet liquidations (all positions with debt, not only loopers). */
  ruleLiquidated: number;
  observedLiquidated: number;
  both: number;
  ruleOnly: number;
  observedOnly: number;
  ruleRepaidUsd: Record<WamiaMarket, number>;
  observedRepaidUsd: Record<WamiaMarket, number>;
  /** Observed borrower loss at the oracle: Σ repaid × (LIF − 1), exact for Morpho when no bad debt (Morpho.sol seize rule). */
  observedBonusCostUsd: number;
  lif: number;
}

/**
 * Incumbent rows (spec §8.2 "Incumbent legs"): on EV-4 the observed `Liquidate` logs are the rule, but per-tx amounts are
 * not in the offline fixtures (sources/wamia.ts: repaidUsd/seizedPt null). So EV-4 rows run the rule-based liquidator
 * (full close at the first tick with HF < 1, LIF = min(1.15, 1/(0.3·LLTV + 0.7))) on the real oracle path: an UPPER
 * bound on each position's observed cost (repaid ≤ debt), proxy bound_worst, bound worst. EV-4s rows are the spec's rule
 * on the synthetic path (proxy none). The market-level observed cost is exact and reported in IncumbentCheck.
 */
export function incumbentRows(inputs: E4Inputs): { rows: ReplayRow[]; check: IncumbentCheck } {
  const rows: ReplayRow[] = [];
  const lif = liquidationIncentiveFactor(E4_LLTV);
  for (const ev of ['EV-4', 'EV-4s'] as E4Event[]) {
    const series = inputs.paths.series.get(seriesKey(ev, 'incumbent'))!;
    for (const s of inputs.subjects) {
      const r = morphoRuleLiquidator(series.path.ticks, { collateralUnits: s.wamia.collateralPt, debtUsd: s.wamia.borrowUsd },
        { lltv: s.row.lltv_or_lt, mode: { kind: 'full' }, accrual: INCUMBENT_ACCRUAL });
      const liq = r.events.length > 0;
      const bound = ev === 'EV-4' ? 'worst' : 'none';
      const proxy: Proxy = ev === 'EV-4' ? maxProxy(series.path.proxy, 'bound_worst') : series.path.proxy;
      const cell = cellKeyHash({
        mechanism: 'spec', return_leg: 'n/a', stress_scenario: 'n/a', bond_scenario: 'n/a', event_id: ev,
        cluster_id: s.row.cluster_id, protocol: 'morpho', collateral: E4_COLLATERAL, venue_id: s.incumbentVenue,
        curator_vault_id: null, ltv_band: ltvBand(s.row.lltv_or_lt, s.row.ltv), ltv_map: 'same_ltv', size_line: '1x',
        serve_rank: 'only', window_class: 'n/a', m_used: 'n/a', oracle_id: 'incumbent', rate_scenario: 'n/a',
        ov_scenario: 'n/a', tm_scenario: 'n/a', policy_scenario: 'baseline', borrower_policy: 'none', fill_rule: 'back', bound,
      });
      const first = r.firstLiquidation;
      rows.push({
        replay_id: replayId(cell, s.key, null, null), cell_key: cell, mechanism: 'spec', return_leg: 'n/a', event_id: ev,
        cluster_id: s.row.cluster_id, protocol: 'morpho', collateral: E4_COLLATERAL, venue_id: s.incumbentVenue,
        curator_vault_id: null, ltv: s.row.ltv, ltv_map: 'same_ltv', infeasible: false, venue_proxy: false, size_line: '1x',
        serve_rank: 'only', size_usd: s.row.size_usd, p_over_d: null, window_class: 'n/a', m_used: 'n/a', m_value: null,
        oracle_id: 'incumbent', rate_scenario: 'n/a', stress_scenario: 'n/a', bond_scenario: 'n/a', ov_scenario: 'n/a',
        tm_scenario: 'n/a', policy_scenario: 'baseline', borrower_policy: 'none', fill_rule: 'back', k_first_s: null, k_exp_s: null,
        t_breach_ts: first ? first.ts : null, t_arm_ts: null, t_sale_ts: first ? first.ts : null,
        breach_to_sale_s: first ? 0 : null, n_calls: r.events.length, cured: liq ? false : null, cure_margin_usd: null,
        r_cure_usd: null, r_liq_usd: null, recalled_usd: 0, recall_rolled_back_usd: 0, raised_ltv_revert: false,
        conversion_revert_ban: false, landing_ltv: null,
        exposed_usd: r.totals.repaidUsd, exposed_consistent_usd: null, rc: liq ? 0 : null, keeper_fee_usd: 0, stipend_usd: 0,
        protocol_fee_usd: r.totals.protocolFeeUsd, transmuter_fee_usd: 0, cdt_stranded_usd: 0,
        liq_discount_usd: r.totals.bonusCostOracleUsd, bad_debt_usd: r.totals.badDebtUsd, venue_banned: false, salr_bps: null,
        calm_gap_bps_yr: null, holding_days_median: null, proxy, proxy_err_usd: null, bound,
      });
    }
  }
  // Rule vs observed on EV-4, over every position with debt (Wamia's liquidated borrowers include non-loopers).
  const series = inputs.paths.series.get(seriesKey('EV-4', 'incumbent'))!;
  const ruleSet = new Set<string>();
  const ruleRepaid: Record<WamiaMarket, number> = { usdc: 0, usdt: 0 };
  for (const p of inputs.fork.positions) {
    if (!(p.borrowUsd > 0)) continue;
    const r = morphoRuleLiquidator(series.path.ticks, { collateralUnits: p.collateralPt, debtUsd: p.borrowUsd },
      { lltv: p.lltv, mode: { kind: 'full' }, accrual: INCUMBENT_ACCRUAL });
    if (r.events.length > 0) { ruleSet.add(`${p.market}:${p.user}`); ruleRepaid[p.market] += r.totals.repaidUsd; }
  }
  const obs = new Set(wamiaLiquidatedBorrowers({ liquidations: inputs.liquidations, reconciliation: inputs.reconciliation,
    labels: [] }).map((b) => `${b.market}:${b.borrower}`));
  let both = 0;
  for (const k of ruleSet) if (obs.has(k)) both++;
  const observedRepaid = inputs.reconciliation.perMarketRepaidUsd;
  return {
    rows,
    check: {
      ruleLiquidated: ruleSet.size, observedLiquidated: obs.size, both, ruleOnly: ruleSet.size - both, observedOnly: obs.size - both,
      ruleRepaidUsd: ruleRepaid, observedRepaidUsd: observedRepaid,
      observedBonusCostUsd: (observedRepaid.usdc + observedRepaid.usdt) * (lif - 1), lif,
    },
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Input tables: venues, venue_state, transmuter_state, oracle_paths
// ---------------------------------------------------------------------------------------------------------------

export function e4VenueRows(inputs: E4Inputs): VenueRow[] {
  const ext = (m: WamiaMarket): VenueRow => ({
    venue_id: WAMIA_MARKETS[m].venueId, chain_id: CHAIN_ID.ethereum, layer: 'external', protocol: 'morpho-blue', dv_variant: null,
    parent_venue_id: null, queue_index: null, adapter_type: 'morpho_blue_market', asset: WAMIA_MARKETS[m].loanSymbol,
    exit_asset: WAMIA_MARKETS[m].loanSymbol, exit_chain: [], exit_path: 'Morpho.withdraw', maturity_ts: null,
    underlying: WAMIA_MARKETS[m].loanSymbol, band: 'instant',
    // A raw Morpho Blue market is not an ERC-4626 vault; a DV reaches it only through a MetaMorpho vault (spec §11 step 3).
    membrane_reachable: false, fill_rule_contractual: 'none', venue_cap_usd: null, aum_cap_usd: null, dv_buffer_bps: null,
  });
  const rows: VenueRow[] = [ext('usdc'), ext('usdt')];
  rows.push({
    venue_id: E4_DV_ID, chain_id: CHAIN_ID.ethereum, layer: 'dv', protocol: 'membrane', dv_variant: 'erc4626',
    parent_venue_id: E4_MEMBRANE_VENUE_ID, queue_index: 0, adapter_type: 'DeploymentVault4626 (proxy: market stands in for its MetaMorpho vault)',
    asset: 'USDC', exit_asset: 'USDC', exit_chain: [E4_MEMBRANE_VENUE_ID], exit_path: 'DV.withdraw → venue.withdraw',
    maturity_ts: null, underlying: 'USDC', band: 'instant', membrane_reachable: true, fill_rule_contractual: 'none',
    venue_cap_usd: null, aum_cap_usd: null, dv_buffer_bps: DV_BUFFER_BPS,
  });
  for (const c of inputs.clusters) {
    rows.push({
      venue_id: syntheticVaultId(c.cluster_id, E4_MEMBRANE_VENUE_ID, E4_CV_VARIANT), chain_id: CHAIN_ID.ethereum,
      layer: 'curator_vault', protocol: 'membrane', dv_variant: null, parent_venue_id: null, queue_index: null,
      adapter_type: 'CuratorVault (synthetic, spec §6.1)', asset: 'USDC', exit_asset: 'CDT', exit_chain: [E4_DV_ID, E4_MEMBRANE_VENUE_ID],
      exit_path: 'repayUserDebt: CDT buffer → idle → DV → Transmuter', maturity_ts: null, underlying: 'USDC', band: 'instant',
      membrane_reachable: true, fill_rule_contractual: 'none',
      // venueCap = Σ of the cell's size-line deposits (varies per cell), so null here.
      venue_cap_usd: null, aum_cap_usd: BASE_CAP_USD, dv_buffer_bps: DV_BUFFER_BPS,
    });
  }
  rows.push({
    venue_id: `pendle:${CHAIN_ID.ethereum}:${E4_ADDRESSES.pendleMarket.toLowerCase()}`, chain_id: CHAIN_ID.ethereum, layer: 'external',
    protocol: 'pendle', dv_variant: null, parent_venue_id: null, queue_index: null, adapter_type: 'pendle_v2_market',
    asset: E4_COLLATERAL, exit_asset: 'SY-reUSD', exit_chain: [], exit_path: 'swapExactPtForSy (collateral sale)',
    maturity_ts: E4_PT_EXPIRY_TS, underlying: TOKENS.reUSD.toLowerCase(), band: 'instant', membrane_reachable: false,
    fill_rule_contractual: 'none', venue_cap_usd: null, aum_cap_usd: null, dv_buffer_bps: null,
  });
  return rows;
}

export const PENDLE_VENUE_ID = `pendle:${CHAIN_ID.ethereum}:${E4_ADDRESSES.pendleMarket.toLowerCase()}`;

/** venue_state: Wamia's t0 Morpho rows plus the Pendle market's end-of-block state at every Wamia block. */
export function e4VenueStateRows(inputs: E4Inputs): VenueStateRow[] {
  const rows = [...wamiaVenueStateRows(inputs.fork).rows];
  for (const p of endOfBlockPoints(inputs.points)) {
    rows.push({
      venue_id: PENDLE_VENUE_ID, block: p.block, ts: p.ts, tx_index_range: null, supply: null, borrow: null, available_liq: null,
      underlying_balance: null, deficit: null, utilization: null, supply_rate: null, borrow_rate: null, optimal_usage_ratio: null,
      paused: null, frozen: null, supply_cap: null, borrow_cap: null, queue_depth: null, cooldown_s: null,
      ln_implied_rate: p.lnImpliedRate, mid_px_usd: p.ptSpotPrice * PT_ASSET_USD, nav_px_usd: p.oraclePrice * LOAN_ASSET_USD,
      depth_curve: null, cdt_buffer: null, usdc_idle: null, proxy: 'none', proxy_err_usd: null,
    });
  }
  return rows;
}

/** transmuter_state: the one scenario the E4 cells use. TM-unbound has no binding counters, written as null (spec §6.1). */
export function e4TransmuterRows(): ReturnLegRow[] {
  return [{
    block: E4_ANCHORS.t0.block, ts: E4_ANCHORS.t0.ts, cumulative_paired_deposited: null, cumulative_paired_swapped_in: null,
    transmuter_cdt: null, senior_refill_escrow: null, usage_fee: 0.01, util_fee: 0.01, scenario: E4_TM,
  }];
}

export function e4OraclePathRows(paths: E4Paths): OraclePathRow[] {
  const out: OraclePathRow[] = [];
  for (const s of paths.series.values()) out.push(...oraclePathRows(s));
  return out;
}

/** Proxy register entries this module introduces (MANIFEST.json `proxies`). */
export function e4ProxyEntries(): ProxyEntry[] {
  return [
    { id: 'venue_liquidity', side: 'bound_best', value: VENUE_LIQUIDITY_PROXY.best.description, appliesTo: 'Membrane replays with bound=best and n_calls>0', source: 'e4.ts VENUE_LIQUIDITY_PROXY' },
    { id: 'venue_liquidity', side: 'bound_worst', value: VENUE_LIQUIDITY_PROXY.worst.description, appliesTo: 'Membrane replays with bound=worst and n_calls>0', source: 'e4.ts VENUE_LIQUIDITY_PROXY' },
    { id: 'venue_proxy', side: 'label', value: `DV over ${E4_MEMBRANE_VENUE_ID} (MetaMorpho vault unresolved offline)`, appliesTo: 'every Membrane E4 replay (venue_proxy=true)', source: 'spec §11 step 3; task' },
    { id: 'pt_sale_discount', side: SALE_PROXY_SIDE, value: String(PT_SALE_DISCOUNT_PROXY), appliesTo: 'Membrane replays with a sale', source: 'e4.ts PT_SALE_DISCOUNT_PROXY; spec §3.5' },
    { id: 'incumbent_rule_vs_observed', side: 'bound_worst', value: 'rule full close at first HF<1 (upper bound on observed cost; per-tx amounts not offline)', appliesTo: 'incumbent rows on EV-4', source: 'e4.ts incumbentRows; spec §8.2' },
    { id: 'incumbent_accrual', side: 'label', value: 'none', appliesTo: 'incumbent rows', source: 'e4.ts INCUMBENT_ACCRUAL' },
    { id: 'tm_scenario', side: 'label', value: E4_TM, appliesTo: 'every Membrane E4 replay', source: 'spec §6.1 (OQ-8 pending)' },
    { id: 'carry_line_ban', side: 'label', value: `${LINE_BAN_S} s (master's 1-day ban) with the venue pointer kept (engine Carry rule)`, appliesTo: 'carry Membrane replays', source: 'e4.ts LINE_BAN_S; spec §3.3, §3.4' },
    { id: 'rate_scenario_not_in_engine', side: 'label', value: 'MR-CODE/MR-CARRY labels only; no accrual inside the event', appliesTo: 'every Membrane replay', source: 'e4.ts LEG_SCENARIOS' },
    { id: 'wamia_source', side: 'label', value: WAMIA_SOURCE, appliesTo: 'E4 positions, oracle paths, venue_state', source: 'sources/wamia.ts' },
    { id: 'usd_assumptions', side: 'label', value: `LOAN_ASSET_USD=${LOAN_ASSET_USD}, PT_ASSET_USD=${PT_ASSET_USD}`, appliesTo: 'every E4 USD value', source: 'sources/wamia.ts' },
    { id: 'deploy_fees', side: 'label', value: `liqFee ${LIQ_FEE_DEPLOY}, stipend $${STIPEND_REF_USD}, liqDebtMinimum ${LIQ_DEBT_MINIMUM_DEPLOY}`, appliesTo: 'every Membrane replay', source: 'membrane/params.ts (DeployFullSystem.s.sol:198,486; LiquidationEngine.sol:447-448)' },
  ];
}
