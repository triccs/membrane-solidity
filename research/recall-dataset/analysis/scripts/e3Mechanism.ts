// The E3 mechanism analysis (analysis/e3-mechanism.md, analysis/e3-mechanism.json): assembles Q1 (e3Q1.ts), Q2
// (e3Q2.ts), the stress proposal and the conclusion index from committed files and the recorded chain reads. No RPC;
// deterministic (no clock reads): the same inputs give the same JSON byte for byte.

import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { gunzipSync } from 'node:zlib';
import { loadE3Inputs } from '../../src/replay/e3.ts';
import { DV_BUFFER_BPS, DV_BUFFER_CDT_SHARE, TM_USAGE_FEE_DEPLOY } from '../../src/membrane/params.ts';
import type { ChainReads } from './e3Q1.ts';
import { accountPaths, dropNeeded, formulaCheck, inputMoves, lockMechanics, oracleStructure } from './e3Q1.ts';
import type { AccountPath } from './e3Q1.ts';
import { q2 } from './e3Q2.ts';

const HERE = dirname(fileURLToPath(import.meta.url));
export const ANALYSIS_DIR = join(HERE, '..');
export const PACKAGE_DIR = join(HERE, '..', '..');
export const DATA_DIR = join(PACKAGE_DIR, 'data');
export const CHAIN_READS_FILE = join(ANALYSIS_DIR, 'e3-chain-reads.json.gz');
export const MECHANISM_JSON = join(ANALYSIS_DIR, 'e3-mechanism.json');

const sha256File = (p: string): string => createHash('sha256').update(readFileSync(p)).digest('hex');

export function loadChainReads(path: string = CHAIN_READS_FILE): ChainReads {
  return JSON.parse(gunzipSync(readFileSync(path)).toString('utf8')) as ChainReads;
}

/** A compact per-loop row for the JSON (the full path objects stay in memory). */
function compact(p: AccountPath): Record<string, unknown> {
  return {
    key8: p.key8, collateral: p.collateral, debt: p.debt, debt_usd: p.debt_usd, emode_id: p.emode_id, account_lt: p.account_lt,
    hf_start_read: p.hf_start_read, hf_min_read: p.hf_min_read, hf_min_read_iso: p.hf_min_read_iso, hf_min_held: p.hf_min_held,
    status_at_end: p.status_at_end, closed_iso: p.closed_iso, first_change_iso: p.first_change_iso,
  };
}

/** A closest-loop row for the JSON: every field but the full position key (key8 identifies it). */
function detail(p: AccountPath): Record<string, unknown> {
  const out: Record<string, unknown> = { ...p };
  delete out.key;
  return out;
}

export interface StressProposal {
  id: string;
  question: string;
  why_e3_cannot_show_it: string[];
  venue: Record<string, unknown>;
  oracle_shock: Record<string, unknown>;
  positions: Record<string, unknown>;
  keeper: Record<string, unknown>;
  incumbent_twin: Record<string, unknown>;
  outputs: string[];
  predictions_before_running: string[];
  buffer_only_threshold: { formula: string; master: number; carry: number; dv_idle_share_of_P: number };
}

export function stressProposal(lock: ReturnType<typeof lockMechanics>, q: Awaited<ReturnType<typeof q2>>): StressProposal {
  const idle = (DV_BUFFER_BPS / 10_000) * (1 - DV_BUFFER_CDT_SHARE);
  const thrMaster = 1 / (1 - (1 - TM_USAGE_FEE_DEPLOY) * idle);
  const thrCarry = 1 / (1 - idle);
  const lb = q.lock_block_stats;
  return {
    id: 'EV-3x-freeze-usd-drop',
    question: 'Does recall still cure when the external venue is frozen AND the USD collateral price falls far enough that R_cure exceeds the DeploymentVault idle USDC?',
    why_e3_cannot_show_it: [
      `In E3 the two members that called had membrane_core prices only ${q.members.map((m) => `${((1 - m.call.basket_ratio) * 100).toFixed(4)}%`).join(' and ')} below their start at their calls, so R_cure was $${q.calls.map((c) => c.r_cure.toFixed(2)).filter((v, i, a) => a.indexOf(v) === i).join(' and $')}: every cure came from the DV idle USDC, which the lock does not touch.`,
      'The Aave oracle of these loops reads Chainlink USDT/USD (or USDC/DAI/PYUSD) and contract ratios, not a USDe market price, so the incumbent side of E3 has no price shock either (q1.formula_check).',
      `The one lock-period call (block ${q.fill_rule_block.block}) landed in a block whose only USDC event was a repay of $${q.fill_rule_block.usdc_events.map((e) => e.amount.toFixed(2)).join(', ')}: what the venue paid depended on which side of that repay the call sat, not on a price move.`,
    ],
    venue: {
      series: 'Aave v3 Core USDC, observed: data/chain/e3/usdc_utilization (virtualUnderlyingBalance at every state-changing block) + flows (gross Pool flows), as src/replay/liquidity.ts aaveReserveSeries builds it',
      window: { from_block: lock.anchors.full_lock.block, from_iso: lock.anchors.full_lock.iso, to_block: lb.to_block, days_at_or_above_999: lock.usdc.days_at_or_above_999 },
      fill_rules: ['front', 'prorata', 'back'],
      floor: 'zero liquidity at every block (Λ ≡ 0): the venue-independent lower bound',
      dv_probe: ['baseline (B1: USDC.balanceOf(aToken))', 'probe_fixed'],
      observed_lock_blocks: { blocks: lb.blocks, request_usd: lb.request, share_with_liquidity_ge_request: Number((lb.start_ge_request / lb.blocks).toFixed(6)), median_liquidity_usd: lb.median_start },
    },
    oracle_shock: {
      oracle: 'membrane_core (spec §8.2 P0: convertToAssets × the 3,600 s TWAP of the deepest Curve USDe pool mid; USDT/DAI underlyings at $1), bound_best',
      shocked_input: 'the USDe Curve mid (data/chain/e3/underlying_prices usde_usd_mid) multiplied by (1 − δ) from t_s for H hours, then restored; the oracle follows through its 3,600 s TWAP, so a step becomes a 1 h ramp',
      delta: [0.005, 0.01, 0.02, 0.03, 0.05, 0.1],
      t_s: [{ iso: '2026-04-20T00:00:00Z', why: 'mid-lock, 100% utilization all day (usdc_utilization_daily 2026-04-20: above_optimal_share 1)' },
        { iso: q.fill_rule_block.iso, block: q.fill_rule_block.block, why: 'the observed lock-period call block, to compare with the E3 row' }],
      hold_hours: [1, 24],
      also: 'an sUSDe exchange-rate loss of δ (convertToAssets), the input that moves BOTH the Aave and the Membrane price of sUSDe',
    },
    positions: {
      members: 'the 214 pure USD loops (positions_start, pure, clustered) mapped by spec §11 step 3',
      class_points: 'src/replay/grid.ts CLASS_POINTS (no_delay 0.88 / 0.96; delayed_w04 0.86 / 0.90; delayed_w95 0.40)',
      ltv_maps: ['same_ltv', 'same_buffer'],
      size_lines: ['1x', '10x (first, median, last)'],
      legs: ['master 32056e97', 'carry: master 32056e97 liquidation with the Carry 236cdf97 return leg, bonds and rates; not one system on any branch yet'],
      dv_buffer_bps: [DV_BUFFER_BPS, 0],
    },
    keeper: {
      ticks: 'every block from t_s to t_s + 2 h (the E3 release grid is hourly, src/replay/e3.ts E3_TICK_STEP_S, so a call there lands on whichever state-changing block precedes the hour)',
      k_first_s: [12, 600],
      k_exp_s: [12, 3600],
    },
    incumbent_twin: {
      why: 'the Aave loop does not see a USDe market drop (its USDe price is Chainlink USDT/USD), so the like-for-like incumbent shock is a move in what Aave does read',
      shocks: ['Chainlink USDT/USD × (1 − δ) for USDC-, USDtb- and PYUSD-debt loops (USDT-debt loops are hedged: the feed prices both sides)', 'sUSDe convertToAssets × (1 − δ) for every sUSDe leg'],
      liquidator: 'src/incumbents/aaveV3.ts rule liquidator at the first hourly tick with HF < 1, LT and bonus from the e-mode config read on chain (q1.accounts closest[].emode_lt)',
    },
    outputs: ['E, X (collateral sold, in dollars), RC = E/(E+X), fees in dollars, cured, landing LTV, per member and cell',
      'the share of breaching members whose R_cure exceeds 0.99 × DV idle USDC (the venue-dependent calls)',
      'for those: cured share under front / prorata / back / zero and under baseline vs probe_fixed',
      'the incumbent twin: liquidated loops, repaid, liquidation-incentive cost, bad debt'],
    predictions_before_running: [
      `A call with pre-recall LTV ≤ ${thrMaster.toFixed(4)}·M (master) or ${thrCarry.toFixed(4)}·M (carry) cures from the DV idle USDC alone, under every fill rule and with zero venue liquidity (q2.cure_dependence).`,
      `Above that, under front / zero the cure needs Λ_start ≥ the shortfall: in the observed lock ${(100 * lb.start_ge_request / lb.blocks).toFixed(1)}% of state-changing blocks had ≥ $${lb.request.toFixed(2)} at the block start, and the median was $${lb.median_start.toFixed(2)}.`,
      'Under baseline (B1 probe) a DV with no buffer can recall 0 from a venue that holds less than its own view (q2.dv_buffer_zero) and the CuratorVault is banned for 1 day on master; probe_fixed removes that loss.',
      'A no-cure call in the delayed class arms the 8 h timer (no sale) if L′ ≤ T, and a mid-window partial recall is rolled back on today\'s code; the sale at expiry is the exposed slice X.',
    ],
    buffer_only_threshold: {
      formula: 'cure from DV idle alone iff D − M·C ≤ (1 − f)·b·(1 − s)·P, i.e. L_call ≤ M / (1 − (1 − f)·b·(1 − s)·P/D) with b = DV bufferBps, s = its CDT share, f = the Transmuter fee (master 1%, carry 0), P = D at 1x',
      master: Number(thrMaster.toFixed(9)), carry: Number(thrCarry.toFixed(9)), dv_idle_share_of_P: idle,
    },
  };
}

export async function buildE3Mechanism(o: { chainReadsPath?: string; dataDir?: string } = {}): Promise<Record<string, unknown>> {
  const readsPath = o.chainReadsPath ?? CHAIN_READS_FILE;
  const dataDir = o.dataDir ?? DATA_DIR;
  const r = loadChainReads(readsPath);
  const inp = loadE3Inputs();
  const oracle = oracleStructure(r);
  const fc = formulaCheck(r);
  const moves = inputMoves(r);
  const acc = accountPaths(r, inp);
  const lock = lockMechanics(r, inp, oracle, moves);
  const closestHeld = [...acc.paths].sort((a, b) => a.hf_min_held - b.hf_min_held).slice(0, acc.closest.length);
  const dropKeys = [...new Set([...acc.closest.slice(0, 3), ...closestHeld.slice(0, 3)].map((p) => p.key))];
  const drops = dropKeys.map((k) => dropNeeded(r, acc.paths.find((p) => p.key === k)!, moves));
  const qq = await q2(inp, dataDir);
  const stress = stressProposal(lock, qq);
  const staticOk = r.static.filter((x) => x.ok);
  return {
    schema: 'e3-mechanism/1',
    generated_by: 'analysis/scripts/buildE3Mechanism.ts (node --experimental-strip-types); no RPC',
    code_basis: { master: '32056e97', carry: '236cdf97', package_release: '0.2.3' },
    inputs: {
      chain_reads: { file: 'analysis/e3-chain-reads.json.gz', sha256: sha256File(readsPath), created_at: r.created_at, reader: r.reader, reader_sha256: r.reader_sha256,
        client: r.client, endpoint_hosts: r.series_hosts, blocks: { start: r.blocks.start, end: r.blocks.end, ticks: r.blocks.ticks.length },
        calls: { static: r.static.length, static_ok: staticOk.length, series: Object.values(r.series_hosts).reduce((a, b) => a + b, 0), liquidation_logs: r.liquidation_calls.rows.length } },
      data_chain_e3_provenance_sha256: sha256File(join(dataDir, 'chain', 'e3', 'provenance.json')),
      replays_ev3_call_rows: 'sha256 in q2.committed_rows (the 52 EV-3 baseline rows with n_calls > 0, sorted by replay_id; stable across rebuilds that leave them unchanged) and q2.committed_rows_to_b (the recall_to_B rows, release 0.2.3: owner direction 2026-10-05, OQ-18; not built)',
    },
    oracle_reads: staticOk.filter((x) => x.sig === 'getSourceOfAsset(address)' || x.sig === 'getAssetPrice(address)' || x.to !== r.contracts.aave_oracle)
      .map((x) => ({ block: x.block, to: x.to, sig: x.sig, arg: x.arg, values: x.values, host: x.host })),
    q1: {
      oracle, formula_check: fc, input_moves: moves,
      accounts: {
        start_check: acc.start_check, status_at_end: acc.status_at_end, ever_closed: acc.ever_closed,
        ever_closed_start_debt_usd: Number(acc.paths.filter((p) => p.closed_iso !== null).reduce((a, p) => a + p.debt_usd, 0).toFixed(2)),
        closures_by_day: acc.closures_by_day,
        closures_in_lock_days: (() => {
          const days = new Set(lock.usdc.days_at_or_above_999);
          const xs = Object.entries(acc.closures_by_day).filter(([d]) => days.has(d)).map(([, v]) => v);
          return { days: [...days].sort(), loops: xs.reduce((a, v) => a + v.loops, 0), start_debt_usd: Number(xs.reduce((a, v) => a + v.start_debt_usd, 0).toFixed(2)) };
        })(),
        members_incumbent: qq.members.map((m) => { const p = acc.paths.find((x) => x.key8 === m.key8)!; return { key8: m.key8, closed_iso: p.closed_iso, hf_min_read: p.hf_min_read, status_at_end: p.status_at_end }; }),
        changed_before_end: acc.changed_before_end,
        emode_changed: acc.emode_changed, liquidation_calls: acc.liquidation_calls, aggregate: acc.aggregate,
        closest_read: acc.closest.map(detail), closest_held: closestHeld.map(detail), all: acc.paths.map(compact),
      },
      drop_needed: drops,
      lock,
    },
    q2: qq,
    stress_proposal: stress,
  };
}
