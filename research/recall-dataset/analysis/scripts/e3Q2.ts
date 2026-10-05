// Q2 of the E3 mechanism analysis: how the Membrane counterparts' recall delivered while Aave Core USDC was locked
// (analysis/e3-mechanism.md §Q2). Pure functions over committed files (data/chain/e3, data/replays.csv.gz) and the
// package's own engine (src/membrane, src/replay); no RPC.
//
// For every E3 engine run that called (2 members × 5 run specs = 10 runs, 52 baseline replay rows over rate scenarios),
// the call is re-run with the vault and the fill kept in reach, so the delivery splits by source:
//   CuratorVault CDT buffer → CuratorVault idle USDC → DV idle USDC → DV external venue fill → DV CDT buffer (stranded)
// (src/membrane/curatorVault.ts pull/drainQueue; master CuratorVault.sol:1590-1700, DeploymentVaultBase._payout
// :729-756). Each re-run is checked against its committed replay rows.
//
// Release 0.2.3 adds the recall ask (spec §8.2 "Recall sizing", OQ-18): each of the 10 calls is re-run a second time with
// policy_scenario = recall_to_B, the owner's direction of 2026-10-05 (NOT BUILT): Step 1.5 asks min(retrievable,
// (D − B·C) − repaid) at the pre-recall state (src/membrane/engine.ts recallToBTarget; pre-fee, no dMin floor, OQ-18 (a)
// and (b) open) instead of master's full debt (LiquidationEngine.sol:1314-1320, :1451-1454). Those re-runs are checked
// against the committed recall_to_B rows (q2.calls_to_b, q2.committed_rows_to_b).

import { createHash } from 'node:crypto';
import { createReadStream } from 'node:fs';
import { createInterface } from 'node:readline';
import { createGunzip } from 'node:zlib';
import { join } from 'node:path';
import type { FillBound, MembranePositionInit, Tick } from '../../src/common/contracts.ts';
import { basketPath, basketRatio, E3_K_EXP_S, E3_K_FIRST_S, E3_SALE_DISCOUNT_PROXY, E3_VENUE_ID, underlyingRatio } from '../../src/replay/e3.ts';
import type { E3Inputs, E3Subject, E3VenueKind } from '../../src/replay/e3.ts';
import { CV_VARIANT, membraneCounterpart, sizeLinePositions } from '../../src/replay/membraneRun.ts';
import type { Counterpart } from '../../src/replay/membraneRun.ts';
import { FillLiquidity } from '../../src/replay/liquidity.ts';
import type { VenueSeries } from '../../src/replay/liquidity.ts';
import { buildSyntheticCuratorVault, CuratorVault, SYNTHETIC_CARRY_FEE_LIABILITIES_USD } from '../../src/membrane/curatorVault.ts';
import { DV_BUFFER_BPS, DV_BUFFER_CDT_SHARE, makeConfig, PROBE_HAIRCUT, TM_USAGE_FEE_DEPLOY } from '../../src/membrane/params.ts';
import { makeTransmuter } from '../../src/membrane/transmuter.ts';
import { initEngineState, liquidateCall } from '../../src/membrane/engine.ts';
import type { CallOutcome } from '../../src/membrane/engine.ts';
import { runEpisodes } from '../../src/membrane/episode.ts';
import { constantSale } from '../../src/membrane/mocks.ts';
import { createFill } from '../../src/venues/fill.ts';
import { loadChainTable } from '../../src/sources/chain.ts';
import type { PolicyScenario } from '../../src/schema.ts';
import { shortKey } from './e3Common.ts';

const round = (x: number, d: number): number => { const f = 10 ** d; return Math.round(x * f) / f; };
const usd = (x: number): number => round(x, 6);
const iso = (ts: number): string => new Date(ts * 1000).toISOString().replace('.000Z', 'Z');
const hours = (s: number): number => round(s / 3600, 4);

/** The class point every E3 call came from (RESULTS.md: "2 members in delayed_w04 0.9 same_ltv"). */
export const E3_CALL_CLASS = { windowClass: 'delayed_w04', M: 0.9, mUsed: 'cap' } as const;
/** The five run specs of the release grid that produce an engine run on aave_usdc / steakusdc (src/replay/e3.ts E3_RELEASE_GRID). */
export const E3_CALL_RUNS: readonly { venue: E3VenueKind; leg: 'master' | 'carry'; fill: FillBound; block: string }[] = [
  { venue: 'aave_usdc', leg: 'master', fill: 'back', block: 'e3_core' },
  { venue: 'aave_usdc', leg: 'carry', fill: 'back', block: 'e3_core' },
  { venue: 'steakusdc', leg: 'master', fill: 'back', block: 'e3_venue_steakusdc' },
  { venue: 'aave_usdc', leg: 'master', fill: 'front', block: 'e3_fill_bounds' },
  { venue: 'aave_usdc', leg: 'master', fill: 'prorata', block: 'e3_fill_bounds' },
];

// ---------------------------------------------------------------------------------------------------------------
// Committed replay rows
// ---------------------------------------------------------------------------------------------------------------

export type CsvRow = Record<string, string>;

function parseCsv(text: string): CsvRow[] {
  const rows: string[][] = [];
  let cur: string[] = [];
  let f = '';
  let q = false;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i]!;
    if (q) {
      if (ch === '"') { if (text[i + 1] === '"') { f += '"'; i++; } else q = false; } else f += ch;
    } else if (ch === '"') q = true;
    else if (ch === ',') { cur.push(f); f = ''; }
    else if (ch === '\n') { cur.push(f); rows.push(cur); cur = []; f = ''; }
    else if (ch !== '\r') f += ch;
  }
  if (f.length > 0 || cur.length > 0) { cur.push(f); rows.push(cur); }
  const head = rows[0]!;
  return rows.slice(1).map((r) => Object.fromEntries(head.map((h, i) => [h, r[i] ?? ''])));
}

/** The rows of one policy and the content hash of exactly those rows (sorted by replay_id). */
export type CallRows = CsvRow[] & { sha256?: string };

/** A content hash of exactly the rows used (sorted by replay_id), stable across rebuilds that leave those rows unchanged. */
function rowsSha(rows: CsvRow[]): string {
  const cols = Object.keys(rows[0] ?? {});
  const canon = [...rows].sort((a, b) => a.replay_id!.localeCompare(b.replay_id!)).map((r) => cols.map((c) => r[c]).join(',')).join('\n');
  return createHash('sha256').update(cols.join(',') + '\n' + canon).digest('hex');
}

/**
 * EV-3 replay rows with n_calls > 0, by policy (data/replays.csv.gz; filter: event_id = EV-3, n_calls > 0, policy_scenario =
 * baseline | recall_to_B). Since release 0.2.3 E3 has a policy dimension (baseline, recall_to_B, recall_to_cure), so the
 * policy is filtered: the baseline rows are master's full-debt ask, the same 52 rows as release 0.2.2. The CSV is about
 * 1.2 GB unpacked, so it is streamed and only the lines naming EV-3 are parsed.
 */
export async function e3CallRowsByPolicy(dataDir: string): Promise<{ baseline: CallRows; recall_to_B: CallRows }> {
  const rl = createInterface({ input: createReadStream(join(dataDir, 'replays.csv.gz')).pipe(createGunzip()), crlfDelay: Infinity });
  let head: string | null = null;
  const keep: string[] = [];
  for await (const line of rl) {
    if (head === null) { head = line; continue; }
    if (line.includes(',EV-3,')) keep.push(line);
  }
  if (head === null) throw new Error('e3Q2: replays.csv.gz is empty');
  const all = parseCsv([head, ...keep].join('\n')).filter((r) => r.event_id === 'EV-3' && Number(r.n_calls) > 0);
  const baseline: CallRows = all.filter((r) => r.policy_scenario === 'baseline');
  const toB: CallRows = all.filter((r) => r.policy_scenario === 'recall_to_B');
  baseline.sha256 = rowsSha(baseline);
  toB.sha256 = rowsSha(toB);
  return { baseline, recall_to_B: toB };
}

/** EV-3 baseline replay rows with n_calls > 0 (master's full-debt ask; filter: event_id = EV-3, n_calls > 0, policy_scenario = baseline). */
export async function e3CallRows(dataDir: string): Promise<CallRows> {
  return (await e3CallRowsByPolicy(dataDir)).baseline;
}

// ---------------------------------------------------------------------------------------------------------------
// Members
// ---------------------------------------------------------------------------------------------------------------

export interface MemberInfo {
  key8: string;
  cluster_id: string;
  basket: { symbol: string; usd: number }[];
  incumbent: { ltv: number; lt: number; hf: number; emode_id: number; emode_label: string | null; debt_usd: number; collateral_usd: number; equity_usd: number };
  counterpart: { L0: number; M: number; T: number; B: number; C: number; D: number; P: number; gap_to_M_pp: number; basket_drop_to_breach_pct: number; above_B: boolean };
  breach: OraclePoint;
  call: OraclePoint;
}

export interface OraclePoint { block: number; ts: number; iso: string; basket_ratio: number; nav_ratio: number; usde_twap_ratio: number; ltv: number }

function oraclePoint(inp: E3Inputs, s: E3Subject, cp: Counterpart, block: number, ts: number): OraclePoint {
  const bk = basketRatio(s.basket, inp.marks, ts, 'oracle');
  return {
    block, ts, iso: iso(ts), basket_ratio: round(bk, 12), nav_ratio: round(basketRatio(s.basket, inp.marks, ts, 'nav'), 12),
    usde_twap_ratio: round(underlyingRatio('USDe', inp.marks, ts), 12), ltv: round(cp.L / bk, 12),
  };
}

// ---------------------------------------------------------------------------------------------------------------
// One instrumented call
// ---------------------------------------------------------------------------------------------------------------

export interface VenueBlock {
  /** Observed loader row of the call block: liquidity at the block start, gross inflows, gross outflows, and the end. */
  observed_start: number;
  inflows: number;
  outflows: number;
  observed_end: number;
  forward_filled: boolean;
  /** The fill bound of each §6.3 rule at this block for the full-ask request (0.95·P less the DV idle USDC; Membrane's first pull here). */
  request: number;
  front: number;
  prorata: number;
  back: number;
  b1_probe_excess: number | null;
}

export interface CallRecon {
  member_key8: string;
  venue: E3VenueKind;
  venue_id: string;
  leg: 'master' | 'carry';
  fill: FillBound;
  policy: PolicyScenario;
  block: number;
  ts: number;
  iso: string;
  hours_after_exploit: number;
  hours_after_lock_onset: number;
  hours_after_full_lock: number;
  reserve_utilization_at_block_end: number | null;
  ltv_pre: number;
  r_cure: number;
  r_liq_pre: number;
  debt_pre: number;
  collateral_usd_pre: number;
  /**
   * The Step 1.5 target (engine.ts liquidateCall recallTarget): the whole debt under baseline (master,
   * LiquidationEngine.sol:1314-1320); max(0, D − B·C) at the pre-recall state under recall_to_B (owner direction
   * 2026-10-05, OQ-18; not built).
   */
  step15_target: number;
  /** The venue ask: min(retrievableCdt, Step 1.5 target − repaid) (LiquidationEngine.sol:1451-1454). Under baseline retrievableCdt
   *  (CuratorVault.probe: min(owner principal, 0.95 × Ĝ), B15 haircut; Ĝ counts the DV CDT buffer) is the smaller. */
  probe_ask: number;
  target: number;
  sources: { cv_cdt_buffer: number; cv_idle_usdc: number; dv_idle_usdc: number; external_venue: number; dv_cdt_buffer_stranded: number };
  usdc_converted: number;
  transmuter_fee: number;
  delivered_cdt: number;
  cure_margin: number;
  cured: boolean;
  lane: string | null;
  kind: string;
  fees: { base: number; ramp_rate: number; keeper_ramp: number; stipend: number; protocol: number; from_collateral: number; transmuter: number; total: number; total_over_r_cure: number };
  landing_ltv: number | null;
  /** The deployed principal P (= D at 1x, spec §11 step 3) and the borrower's vault claim after the call (CuratorVault.owner claimUsd): the P left deployed. */
  p: number;
  vault_claim_end: number;
  /**
   * The DV's one external withdraw in this call (DeploymentVaultAaveV3.sol:43-50 / DeploymentVault4626.sol:42-49): the
   * remaining pull after its idle USDC, the DV's own view of venue liquidity (Aave: + the B1 excess), the fixed amount it
   * asks (min of the two and its position), and what the venue paid (0 when the ask exceeds what the venue can pay at the
   * rule's position in the block: the withdraw reverts inside try/catch).
   */
  dv_withdraw: { after_idle: number; dv_view: number; attempt: number; venue_can_pay: number; paid: number; over_ask_reverted: boolean };
  venue_block: VenueBlock;
  /** The committed replay rows of this run (all rate scenarios) and the largest relative difference on the outcome columns. */
  committed: { rows: number; max_rel_diff: number; columns: string[] } | null;
}

interface RunCtx { inp: E3Inputs; s: E3Subject; cp: Counterpart; venue: E3VenueKind; leg: 'master' | 'carry'; fill: FillBound; policy: PolicyScenario;
  series?: VenueSeries; probeExcess?: ((b: number) => number) | null; dvBufferBps?: number }

function buildVault(c: RunCtx, liq: FillLiquidity, positions: MembranePositionInit[]): CuratorVault {
  const probeExcess = c.probeExcess === undefined ? (c.venue === 'aave_usdc' ? c.inp.b1Excess : null) : c.probeExcess;
  const probeLiquidity = probeExcess ? (block: number, ctx: { takenInBlockUsd: number; positionUsd: number }) => liq.query(block, ctx.takenInBlockUsd + ctx.positionUsd) + probeExcess(block) : undefined;
  const venueId = E3_VENUE_ID[c.venue];
  if (c.dvBufferBps === undefined || c.dvBufferBps === DV_BUFFER_BPS) {
    return buildSyntheticCuratorVault({
      clusterId: c.s.row.cluster_id, venueId, variant: CV_VARIANT, depositors: positions.map((p) => ({ owner: p.owner, principalUsd: p.deployedUsd })),
      returnLeg: c.leg, policy: c.policy, tm: 'TM-unbound', externalLiquidity: liq.exec, onExternalCommit: liq.onCommit, probeLiquidity, entryKind: 'dv',
    });
  }
  // Counterfactual DV buffer (spec §6.1 uses bufferBps = 500; this replaces it for one sensitivity only).
  const sigma = positions.reduce((a, p) => a + p.deployedUsd, 0);
  const buf = sigma * (c.dvBufferBps / 10_000);
  return new CuratorVault({
    id: `cv-syn-${c.s.row.cluster_id}-${venueId}-b0-dvbuf${c.dvBufferBps}`, returnLeg: c.leg, policy: c.policy, transmuter: makeTransmuter('TM-unbound', sigma),
    owners: positions.map((p) => ({ owner: p.owner, principalUsd: p.deployedUsd })), cvUsdcIdle: 0, cvCdtBuffer: 0,
    queue: [{ id: `dv-${venueId}`, kind: 'dv', usdcIdle: buf * (1 - DV_BUFFER_CDT_SHARE), cdtBuffer: buf * DV_BUFFER_CDT_SHARE, externalPositionUsd: sigma - buf,
      externalLiquidity: liq.exec, probeLiquidity, overAsk: 'revert', onExternalCommit: liq.onCommit }],
    probeGasBound: 'all_entries', carryFeeLiabilitiesUsd: c.leg === 'carry' ? SYNTHETIC_CARRY_FEE_LIABILITIES_USD : undefined,
  });
}

function venueBlock(series: VenueSeries, block: number, request: number, probeExcess: number | null): VenueBlock {
  const res: Record<FillBound, number> = { front: 0, prorata: 0, back: 0 };
  let ff = false;
  for (const rule of ['front', 'prorata', 'back'] as const) {
    const f = createFill(rule, series.rows);
    const r = f.request(block, request);
    res[rule] = r.filled;
    ff = r.forwardFilled;
  }
  const row = series.rows.find((x) => x.block === block);
  const prev = [...series.rows].reverse().find((x) => x.block < block);
  const start = row ? row.startLiquidity : prev ? prev.startLiquidity + prev.inflows - prev.withdraws - prev.borrows : NaN;
  const inflows = row ? row.inflows : 0;
  const outflows = row ? row.withdraws + row.borrows : 0;
  return { observed_start: usd(start), inflows: usd(inflows), outflows: usd(outflows), observed_end: usd(start + inflows - outflows), forward_filled: ff,
    request: usd(request), front: usd(res.front), prorata: usd(res.prorata), back: usd(res.back), b1_probe_excess: probeExcess === null ? null : usd(probeExcess) };
}

/** Run the episode (keeper schedule on the replay's hourly ticks) and reconstruct its single call. */
export function reconstructRun(c: RunCtx, anchors: { exploit: number; lockOnset: number; fullLock: number }, utilEnd: (b: number) => number | null): CallRecon {
  const series = c.series ?? c.inp.venueSeries[c.venue];
  const liq = new FillLiquidity(series, c.fill);
  const { positions } = sizeLinePositions(c.s.key, c.cp, 1, { size: '1x', rank: 'only' }, null);
  const vault = buildVault(c, liq, positions);
  const e0 = { ...vault.state.entries[0]! };
  const cv0 = { idle: vault.state.cvIdle, buf: vault.state.cvCdtBuffer };
  const cfg = makeConfig({ windowClass: E3_CALL_CLASS.windowClass, M: E3_CALL_CLASS.M, returnLeg: c.leg, tm: 'TM-unbound', kFirstS: E3_K_FIRST_S[0]!, kExpS: E3_K_EXP_S[0]!, policy: c.policy });
  const path = basketPath(c.inp, c.s.basket);
  const res = runEpisodes(positions, path, cfg, [vault], constantSale(E3_SALE_DISCOUNT_PROXY))[0]!;
  if (res.calls.length !== 1) throw new Error(`e3Q2: expected one call, got ${res.calls.length}`);
  const o = res.calls[0]!.outcome;
  const e1 = vault.state.entries[0]!;
  const pull = o.venues[0]?.pull ?? null;
  const lp = vault.lastPull;
  const probeExcess = c.probeExcess === undefined ? (c.venue === 'aave_usdc' ? c.inp.b1Excess(o.block) : null) : c.probeExcess ? c.probeExcess(o.block) : null;
  const ext = e0.positionUsd - e1.positionUsd;
  const dvIdleUsed = e0.usdcIdle - e1.usdcIdle;
  const afterIdle = Math.max(0, (lp?.target ?? 0) - (cv0.idle) - dvIdleUsed);
  const fresh = new FillLiquidity(series, c.fill);
  const canPayAll = fresh.query(o.block, e0.positionUsd);
  const view = Math.min(e0.positionUsd, canPayAll + (probeExcess ?? 0));
  const attempt = Math.min(afterIdle, e0.positionUsd, view);
  const canPay = Math.min(attempt, canPayAll);
  const fullP = c.cp.P * (1 - PROBE_HAIRCUT) - e0.usdcIdle;
  return {
    member_key8: shortKey(c.s.key), venue: c.venue, venue_id: E3_VENUE_ID[c.venue], leg: c.leg, fill: c.fill, policy: c.policy,
    block: o.block, ts: o.ts, iso: iso(o.ts), hours_after_exploit: hours(o.ts - anchors.exploit), hours_after_lock_onset: hours(o.ts - anchors.lockOnset),
    hours_after_full_lock: hours(o.ts - anchors.fullLock), reserve_utilization_at_block_end: utilEnd(o.block),
    ltv_pre: round(o.ltvPre, 12), r_cure: usd(o.rCure), r_liq_pre: usd(o.rLiq), debt_pre: usd(o.debtPre), collateral_usd_pre: usd(o.collateralUsdPre),
    step15_target: usd(o.recallTarget), probe_ask: usd(o.venues[0]?.ask ?? 0), target: usd(lp?.target ?? 0),
    sources: { cv_cdt_buffer: usd(pull?.fromBuffer ?? 0), cv_idle_usdc: usd(cv0.idle - vault.state.cvIdle - 0), dv_idle_usdc: usd(e0.usdcIdle - e1.usdcIdle),
      external_venue: usd(ext), dv_cdt_buffer_stranded: usd(e0.cdtBuffer - e1.cdtBuffer) },
    usdc_converted: usd(pull?.converted ?? 0), transmuter_fee: usd(pull?.transmuterFee ?? 0), delivered_cdt: usd(o.E), cure_margin: usd(o.cureMargin),
    cured: o.kind === 'cure', lane: o.lane, kind: o.kind,
    fees: feeBlock(o),
    landing_ltv: o.landingLtv === null ? null : round(o.landingLtv, 12),
    p: usd(c.cp.P), vault_claim_end: usd(vault.owner(positions[0]!.owner).claimUsd),
    dv_withdraw: { after_idle: usd(afterIdle), dv_view: usd(view), attempt: usd(attempt), venue_can_pay: usd(canPay), paid: usd(ext), over_ask_reverted: attempt > 0 && ext === 0 },
    venue_block: venueBlock(series, o.block, Math.min(e0.positionUsd, fullP), probeExcess),
    committed: null,
  };
}

function feeBlock(o: CallOutcome): CallRecon['fees'] {
  const f = o.fees;
  const fromColl = f ? f.keeperRampUsd + f.stipendUsd + f.protocolUsd : 0;
  const tot = fromColl + o.transmuterFee;
  return { base: usd(f?.baseUsd ?? 0), ramp_rate: round(f?.rampRate ?? 0, 12), keeper_ramp: usd(f?.keeperRampUsd ?? 0), stipend: usd(f?.stipendUsd ?? 0),
    protocol: usd(f?.protocolUsd ?? 0), from_collateral: usd(fromColl), transmuter: usd(o.transmuterFee), total: usd(tot),
    total_over_r_cure: o.rCure > 0 ? round(tot / o.rCure, 4) : 0 };
}

export interface BlockCall { called: boolean; out: CallOutcome | null; external: number; dvIdle: number; stranded: number }

/**
 * A prober for one (member, venue, leg, fill, policy, DV buffer): what a first keeper call WOULD do at a given block (a
 * dry run of liquidateCall: the vault and the fill roll back after each probe, so blocks are independent first calls).
 * Probe blocks in increasing order (the fill advances a scratch clone forward).
 */
export function blockProber(c: RunCtx): (block: number, ts: number) => BlockCall {
  const series = c.series ?? c.inp.venueSeries[c.venue];
  const liq = new FillLiquidity(series, c.fill);
  const { positions } = sizeLinePositions(c.s.key, c.cp, 1, { size: '1x', rank: 'only' }, null);
  const vault = buildVault(c, liq, positions);
  const idle0 = vault.state.entries[0]!.usdcIdle;
  const cfg = makeConfig({ windowClass: E3_CALL_CLASS.windowClass, M: E3_CALL_CLASS.M, returnLeg: c.leg, tm: 'TM-unbound', kFirstS: E3_K_FIRST_S[0]!, kExpS: E3_K_EXP_S[0]!, policy: c.policy });
  const sale = constantSale(E3_SALE_DISCOUNT_PROXY);
  return (block: number, ts: number): BlockCall => {
    const px = basketRatio(c.s.basket, c.inp.marks, ts, 'oracle');
    if (!(c.cp.L / px > E3_CALL_CLASS.M)) return { called: false, out: null, external: 0, dvIdle: 0, stranded: 0 };
    const tick: Tick = { block, ts, collateralPx: px, marketPx: px };
    const st = initEngineState(positions[0]!, [vault.id]);
    vault.lastPull = null;
    const out = liquidateCall(st, tick, cfg, [vault], sale, { dryRun: true });
    const lp = vault.lastPull as { gathered: number; strandedCdt: number } | null;
    const gathered = lp ? lp.gathered : 0;
    const dvIdle = Math.min(idle0, gathered);
    return { called: true, out, external: gathered - dvIdle, dvIdle, stranded: lp ? lp.strandedCdt : 0 };
  };
}

// ---------------------------------------------------------------------------------------------------------------
// The whole Q2 section
// ---------------------------------------------------------------------------------------------------------------

export const OUTCOME_COLUMNS = ['t_breach_ts', 'n_calls', 'r_cure_usd', 'r_liq_usd', 'recalled_usd', 'cure_margin_usd', 'landing_ltv', 'keeper_fee_usd',
  'stipend_usd', 'protocol_fee_usd', 'transmuter_fee_usd', 'cdt_stranded_usd', 'exposed_usd'] as const;

export interface Q2Out {
  committed_rows: { total: number; engine_runs: number; members: number; filter: string; sha256: string };
  /** The committed recall_to_B rows (owner direction 2026-10-05, OQ-18; not built) that the to-B re-runs are checked against. */
  committed_rows_to_b: { total: number; engine_runs: number; filter: string; sha256: string };
  members: MemberInfo[];
  calls: CallRecon[];
  /** The same 10 calls under recall_to_B (owner direction 2026-10-05, OQ-18; not built), in the order of `calls`. */
  calls_to_b: CallRecon[];
  fill_rule_block: {
    block: number;
    ts: number;
    iso: string;
    usdc_events: { kind: string; tx_index: number; log_index: number; amount: number }[];
    vub_path: { block: number; iso: string; vub_end: number; events: { kind: string; tx_index: number; log_index: number; amount: number }[] }[];
    probe_fixed_front: { delivered_cdt: number; dv_idle_usdc: number; external_venue: number; usdc_converted: number; cured: boolean };
  };
  lock_block_stats: {
    from_block: number; to_block: number; blocks: number; request: number;
    start_ge_request: number; end_ge_request: number; end_gt_start: number;
    median_start: number; median_end: number; p90_end: number;
    prorata_full: number;
    note: string;
  };
  sensitivity: { member_key8: string; from_iso: string; to_iso: string; blocks: number; by_rule: Record<string, { called: number; cured: number; full_delivery: number; dv_idle_only: number; other: number; min_delivered: number; max_delivered: number }> }[];
  cure_dependence: {
    member_key8: string; r_cure: number; dv_idle_usdc: number; dv_idle_net_master: number; idle_over_r_cure: number; dv_idle_needed_for_cure_master: number;
    ltv_call: number; ltv_call_threshold_buffer_only_master: number; ltv_call_threshold_buffer_only_carry: number;
    zero_venue: { delivered_cdt: number; cured: boolean; landing_ltv: number | null };
  }[];
  dv_buffer_zero: { member_key8: string; fill: FillBound; policy: PolicyScenario; delivered_cdt: number; cured: boolean; kind: string; lane: string | null; banned: boolean }[];
}

export async function q2(inp: E3Inputs, dataDir: string): Promise<Q2Out> {
  const byPolicy = await e3CallRowsByPolicy(dataDir);
  const rows = byPolicy.baseline;
  const rowsToB = byPolicy.recall_to_B;
  const runsKey = new Set(rows.map((r) => [r.cluster_id, r.ltv, r.venue_id, r.return_leg, r.fill_rule].join('|')));
  const runsKeyToB = new Set(rowsToB.map((r) => [r.cluster_id, r.ltv, r.venue_id, r.return_leg, r.fill_rule].join('|')));
  const anchors = loadChainTable('e3', 'anchors');
  const lockOnset = anchors.find((a) => a.name === 'lock_onset')!;
  const fullLock = inp.fullLock!;
  const util = loadChainTable('e3', 'usdc_utilization');
  const utilByBlock = new Map(util.map((u) => [u.block, u.utilization]));
  const utilEnd = (b: number): number | null => { const u = utilByBlock.get(b); return u === undefined ? null : round(u, 9); };
  const anch = { exploit: inp.startTs, lockOnset: lockOnset.ts, fullLock: fullLock.ts };
  // The members: every subject whose (cluster, LTV) appears in the call rows.
  const memberKeys = new Set(rows.map((r) => `${r.cluster_id}|${r.ltv}`));
  const subjects = inp.subjects.filter((s) => [...memberKeys].some((k) => {
    const [c, l] = k.split('|');
    return c === s.row.cluster_id && Math.abs(Number(l) - s.row.ltv) < 1e-9;
  })).sort((a, b) => a.key.localeCompare(b.key));
  const emodes = new Map(loadChainTable('e3', 'emodes_start').map((e) => [e.id, e.label]));
  const members: MemberInfo[] = [];
  const calls: CallRecon[] = [];
  const callsToB: CallRecon[] = [];
  const cures: Q2Out['cure_dependence'] = [];
  const sens: Q2Out['sensitivity'] = [];
  const zeroBuf: Q2Out['dv_buffer_zero'] = [];
  for (const s of subjects) {
    const cp = membraneCounterpart(s.row.lltv_or_lt, s.row.ltv, s.equityUsd, 'same_ltv', E3_CALL_CLASS.M);
    const base: RunCtx = { inp, s, cp, venue: 'aave_usdc', leg: 'master', fill: 'back', policy: 'baseline' };
    const first = reconstructRun(base, anch, utilEnd);
    const path = basketPath(inp, s.basket);
    const breachTick = path.ticks.find((t) => cp.L / t.collateralPx > E3_CALL_CLASS.M)!;
    const T = E3_CALL_CLASS.M * 1.04;
    members.push({
      key8: shortKey(s.key), cluster_id: s.row.cluster_id, basket: s.basket.map((b) => ({ symbol: b.symbol, usd: usd(b.usd) })),
      incumbent: { ltv: round(s.row.ltv, 12), lt: s.row.lltv_or_lt, hf: round(s.chain.health_factor, 12), emode_id: s.chain.emode_id, emode_label: emodes.get(s.chain.emode_id) ?? null,
        debt_usd: usd(s.chain.debt_usd), collateral_usd: usd(s.collateralUsd), equity_usd: usd(s.equityUsd) },
      counterpart: { L0: round(cp.L, 12), M: E3_CALL_CLASS.M, T: round(T, 12), B: round(E3_CALL_CLASS.M - 0.03, 12), C: usd(cp.C), D: usd(cp.D), P: usd(cp.P),
        gap_to_M_pp: round((E3_CALL_CLASS.M - cp.L) * 100, 6), basket_drop_to_breach_pct: round((1 - cp.L / E3_CALL_CLASS.M) * 100, 6), above_B: cp.aboveB },
      breach: oraclePoint(inp, s, cp, breachTick.block, breachTick.ts),
      call: oraclePoint(inp, s, cp, first.block, first.ts),
    });
    /** Compare a re-run with its committed rows (every rate scenario) on the outcome columns. */
    const check = (rc: CallRecon, run: (typeof E3_CALL_RUNS)[number], from: CsvRow[]): void => {
      const venueId = E3_VENUE_ID[run.venue];
      const mine = from.filter((r) => r.cluster_id === s.row.cluster_id && Math.abs(Number(r.ltv) - s.row.ltv) < 1e-9 && r.venue_id === venueId
        && r.return_leg === run.leg && r.fill_rule === run.fill);
      let maxRel = 0;
      const want: Record<string, number> = {
        t_breach_ts: members[members.length - 1]!.breach.ts, n_calls: 1, r_cure_usd: rc.r_cure, r_liq_usd: rc.r_liq_pre, recalled_usd: rc.delivered_cdt,
        cure_margin_usd: rc.cure_margin, landing_ltv: rc.landing_ltv ?? NaN, keeper_fee_usd: rc.fees.keeper_ramp, stipend_usd: rc.fees.stipend,
        protocol_fee_usd: rc.fees.protocol, transmuter_fee_usd: rc.transmuter_fee, cdt_stranded_usd: rc.sources.dv_cdt_buffer_stranded, exposed_usd: 0,
      };
      for (const r of mine) for (const k of OUTCOME_COLUMNS) {
        const a = Number(r[k]);
        const b = want[k]!;
        const rel = Math.abs(a - b) / Math.max(1e-9, Math.abs(b));
        if (rel > maxRel) maxRel = rel;
      }
      rc.committed = { rows: mine.length, max_rel_diff: Number(maxRel.toPrecision(3)), columns: [...OUTCOME_COLUMNS] };
    };
    for (const run of E3_CALL_RUNS) {
      const ctx: RunCtx = { ...base, venue: run.venue, leg: run.leg, fill: run.fill };
      const rc = run.venue === 'aave_usdc' && run.leg === 'master' && run.fill === 'back' ? first : reconstructRun(ctx, anch, utilEnd);
      check(rc, run, rows);
      calls.push(rc);
    }
    // The same calls under the to-B ask (owner direction 2026-10-05, OQ-18; not built): only the Step 1.5 target changes.
    for (const run of E3_CALL_RUNS) {
      const rc = reconstructRun({ ...base, venue: run.venue, leg: run.leg, fill: run.fill, policy: 'recall_to_B' }, anch, utilEnd);
      check(rc, run, rowsToB);
      callsToB.push(rc);
    }
    // Cure dependence: DV idle USDC against R_cure, the buffer-only LTV threshold, and a zero-liquidity venue.
    const dvIdle = cp.P * (DV_BUFFER_BPS / 10_000) * (1 - DV_BUFFER_CDT_SHARE);
    const zeroSeries: VenueSeries = { ...inp.venueSeries.aave_usdc, rows: inp.venueSeries.aave_usdc.rows.map((r) => ({ block: r.block, startLiquidity: 0, inflows: 0, withdraws: 0, borrows: 0 })), labels: ['counterfactual:zero_liquidity'] };
    const z = reconstructRun({ ...base, series: zeroSeries, probeExcess: null }, anch, utilEnd);
    cures.push({
      member_key8: shortKey(s.key), r_cure: first.r_cure, dv_idle_usdc: usd(dvIdle), dv_idle_net_master: usd(dvIdle * (1 - TM_USAGE_FEE_DEPLOY)),
      idle_over_r_cure: round((dvIdle * (1 - TM_USAGE_FEE_DEPLOY)) / first.r_cure, 2),
      dv_idle_needed_for_cure_master: usd(first.r_cure / (1 - TM_USAGE_FEE_DEPLOY)), ltv_call: first.ltv_pre,
      ltv_call_threshold_buffer_only_master: round(E3_CALL_CLASS.M / (1 - (1 - TM_USAGE_FEE_DEPLOY) * (dvIdle / cp.D)), 9),
      ltv_call_threshold_buffer_only_carry: round(E3_CALL_CLASS.M / (1 - dvIdle / cp.D), 9),
      zero_venue: { delivered_cdt: z.delivered_cdt, cured: z.cured, landing_ltv: z.landing_ltv },
    });
    // Sensitivity: the call at every Aave USDC state-changing block from breach + k_first to the modeled call tick + 1 h.
    const from = breachTick.ts + E3_K_FIRST_S[0]!;
    const to = first.ts + 3600;
    const blocks = util.filter((u) => u.ts >= from && u.ts < to).sort((a, b) => a.block - b.block);
    const byRule: Q2Out['sensitivity'][number]['by_rule'] = {};
    const full = cp.P * (1 - PROBE_HAIRCUT) * (1 - TM_USAGE_FEE_DEPLOY);
    for (const rule of ['front', 'prorata', 'back'] as const) {
      const x = { called: 0, cured: 0, full_delivery: 0, dv_idle_only: 0, other: 0, min_delivered: Infinity, max_delivered: 0 };
      const probe = blockProber({ ...base, fill: rule });
      for (const u of blocks) {
        const r = probe(u.block, u.ts);
        if (!r.called || !r.out) continue;
        x.called++;
        if (r.out.kind === 'cure') x.cured++;
        const E = r.out.E;
        if (Math.abs(E - full) <= 1e-6 * full) x.full_delivery++;
        else if (r.external === 0 && r.dvIdle > 0) x.dv_idle_only++;
        else x.other++;
        x.min_delivered = Math.min(x.min_delivered, E);
        x.max_delivered = Math.max(x.max_delivered, E);
      }
      byRule[rule] = { ...x, min_delivered: usd(x.min_delivered === Infinity ? 0 : x.min_delivered), max_delivered: usd(x.max_delivered) };
    }
    sens.push({ member_key8: shortKey(s.key), from_iso: iso(from), to_iso: iso(to), blocks: blocks.length, by_rule: byRule });
    // DV with no buffer (bufferBps = 0), at the modeled call, front and back, baseline (B1 probe) and probe_fixed.
    for (const fill of ['front', 'back'] as const) for (const policy of ['baseline', 'probe_fixed'] as const) {
      const r = blockProber({ ...base, fill, policy, dvBufferBps: 0 })(first.block, first.ts);
      zeroBuf.push({ member_key8: shortKey(s.key), fill, policy, delivered_cdt: usd(r.out?.E ?? 0), cured: r.out?.kind === 'cure', kind: r.out?.kind ?? 'no_call',
        lane: r.out?.lane ?? null, banned: r.out?.venues.some((v) => v.ban !== null) ?? false });
    }
  }
  // The fill-rule block: the lock-period call of the sUSDe member (the call with a front/back difference).
  const diff = calls.find((c) => c.fill === 'front' && Math.abs(c.delivered_cdt - (calls.find((d) => d.member_key8 === c.member_key8 && d.fill === 'back' && d.leg === 'master' && d.venue === 'aave_usdc')?.delivered_cdt ?? 0)) > 1);
  if (!diff) throw new Error('e3Q2: no front/back difference among the calls');
  const flows = loadChainTable('e3', 'flows').filter((f) => f.block === diff.block).sort((a, b) => a.log_index - b.log_index);
  const flowsNear = loadChainTable('e3', 'flows').filter((f) => f.block >= diff.block - 10 && f.block <= diff.block + 30);
  const vubPath = util.filter((u) => u.block >= diff.block - 10 && u.block <= diff.block + 30).sort((a, b) => a.block - b.block).map((u) => ({
    block: u.block, iso: iso(u.ts), vub_end: usd(Number(BigInt(u.vub_raw)) / 1e6),
    events: flowsNear.filter((f) => f.block === u.block).sort((a, b) => a.log_index - b.log_index)
      .map((f) => ({ kind: f.kind, tx_index: f.tx_index, log_index: f.log_index, amount: usd(f.amount_raw === null ? 0 : Number(BigInt(f.amount_raw)) / 1e6) })),
  }));
  const sMember = subjects.find((s) => shortKey(s.key) === diff.member_key8)!;
  const cpM = membraneCounterpart(sMember.row.lltv_or_lt, sMember.row.ltv, sMember.equityUsd, 'same_ltv', E3_CALL_CLASS.M);
  const pf = blockProber({ inp, s: sMember, cp: cpM, venue: 'aave_usdc', leg: 'master', fill: 'front', policy: 'probe_fixed' })(diff.block, diff.ts);
  // Lock-period block statistics for the same request: every USDC state-changing block from the full lock through the
  // last ≥ 99.9% day.
  const lastLockDay = loadChainTable('e3', 'usdc_utilization_daily').filter((d) => d.max_utilization >= 0.999 && d.day <= iso(inp.endTs).slice(0, 10)).map((d) => d.day).sort().pop()!;
  const lockEndTs = Date.parse(`${lastLockDay}T23:59:59Z`) / 1000;
  const series = inp.venueSeries.aave_usdc;
  const lockRows = series.rows.filter((r) => r.block >= fullLock.block && (series.ts.get(r.block) ?? Infinity) <= lockEndTs);
  const req = diff.venue_block.request;
  const starts = lockRows.map((r) => r.startLiquidity);
  const ends = lockRows.map((r) => r.startLiquidity + r.inflows - r.withdraws - r.borrows);
  const q = (xs: number[], p: number): number => { const s = [...xs].sort((a, b) => a - b); return s[Math.floor(p * (s.length - 1))]!; };
  const proFull = lockRows.filter((r) => {
    const V = r.startLiquidity + r.inflows;
    const Q = r.withdraws + r.borrows;
    return Math.min(req, (V * req) / (req + Q)) >= req * (1 - 1e-12);
  }).length;
  return {
    committed_rows: { total: rows.length, engine_runs: runsKey.size, members: subjects.length, filter: 'data/replays.csv.gz: event_id = EV-3, n_calls > 0, policy_scenario = baseline (master\'s full-debt ask)', sha256: rows.sha256! },
    committed_rows_to_b: { total: rowsToB.length, engine_runs: runsKeyToB.size, filter: 'data/replays.csv.gz: event_id = EV-3, n_calls > 0, policy_scenario = recall_to_B (owner direction 2026-10-05, OQ-18; not built)', sha256: rowsToB.sha256! },
    members, calls, calls_to_b: callsToB,
    fill_rule_block: {
      block: diff.block, ts: diff.ts, iso: diff.iso,
      usdc_events: flows.map((f) => ({ kind: f.kind, tx_index: f.tx_index, log_index: f.log_index, amount: usd(f.amount_raw === null ? 0 : Number(BigInt(f.amount_raw)) / 1e6) })),
      vub_path: vubPath,
      probe_fixed_front: { delivered_cdt: usd(pf.out?.E ?? 0), dv_idle_usdc: usd(pf.dvIdle), external_venue: usd(pf.external), usdc_converted: usd((pf.out?.venues[0]?.pull?.converted) ?? 0), cured: pf.out?.kind === 'cure' },
    },
    lock_block_stats: {
      from_block: fullLock.block, to_block: lockRows[lockRows.length - 1]!.block, blocks: lockRows.length, request: req,
      start_ge_request: starts.filter((x) => x >= req).length, end_ge_request: ends.filter((x) => x >= req).length,
      end_gt_start: lockRows.filter((r, i) => ends[i]! > r.startLiquidity).length,
      median_start: usd(q(starts, 0.5)), median_end: usd(q(ends, 0.5)), p90_end: usd(q(ends, 0.9)), prorata_full: proFull,
      note: 'observed Aave Core USDC liquidity (virtualUnderlyingBalance) at the start and end of every state-changing block from the full lock through the last day at ≥ 99.9% utilization; a single request of `request` USD served at the start (front), pro rata, or at the end (back) of each block, each block on its own (no Membrane history)',
    },
    sensitivity: sens, cure_dependence: cures, dv_buffer_zero: zeroBuf,
  };
}

