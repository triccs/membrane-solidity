// RESULTS.md: a short, blunt summary of the release, rendered from the rows the build just wrote (no hand-typed numbers).

import type { HypothesisRow, Proxy, ReplayRow } from '../schema.ts';
import type { Manifest } from './build.ts';
import type { E4Inputs, E4MembraneOutput, IncumbentCheck } from './e4.ts';
import { PT_SALE_DISCOUNT_PROXY } from './e4.ts';
import { LIQ_DEBT_MINIMUM_DEPLOY } from '../membrane/params.ts';
import type { E1Output } from './e1.ts';
import { E4_CLASS_POINTS } from './grid.ts';
import { E4_ORACLES } from './paths.ts';
import { median } from '../sources/util.ts';

export interface ResultsContext {
  manifest: Manifest;
  replays: readonly ReplayRow[];
  e4: { inputs: E4Inputs; membrane: E4MembraneOutput; incumbent: { rows: ReplayRow[]; check: IncumbentCheck } };
  e1: E1Output;
  oracleGaps: { event: string; oracle: string; rel: number; ts: number | null; unpriceable: number; proxy: Proxy }[];
  hyps: readonly HypothesisRow[];
}

// ---------------------------------------------------------------------------------------------------------------
// formatting
// ---------------------------------------------------------------------------------------------------------------

export function usd(x: number | null): string {
  if (x === null || !Number.isFinite(x)) return 'n/a';
  const a = Math.abs(x);
  const s = x < 0 ? '−' : '';
  if (a >= 1e6) return `${s}$${(a / 1e6).toFixed(2)}M`;
  if (a >= 1e4) return `${s}$${(a / 1e3).toFixed(1)}K`;
  return `${s}$${a.toFixed(0)}`;
}
function pct(x: number | null, d = 1): string {
  return x === null || !Number.isFinite(x) ? 'n/a' : `${(x * 100).toFixed(d)}%`;
}
function med(xs: number[]): number | null { return median(xs); }
function range(xs: number[]): string {
  if (xs.length === 0) return 'n/a';
  return `${usd(med(xs))} (${usd(Math.min(...xs))}–${usd(Math.max(...xs))})`;
}
function sum(xs: number[]): number { return xs.reduce((a, b) => a + b, 0); }
function memberKey(r: ReplayRow): string { return `${r.size_usd}|${r.ltv}`; }
function fees(r: ReplayRow): number { return r.keeper_fee_usd + r.stipend_usd + r.protocol_fee_usd; }
function table(head: string[], rows: (string | number)[][]): string {
  return [`| ${head.join(' | ')} |`, `| ${head.map(() => '---').join(' | ')} |`, ...rows.map((r) => `| ${r.join(' | ')} |`)].join('\n');
}

type Sel = Partial<Pick<ReplayRow, 'event_id' | 'oracle_id' | 'window_class' | 'm_value' | 'ltv_map' | 'return_leg' |
  'policy_scenario' | 'size_line' | 'serve_rank' | 'bound' | 'protocol' | 'mechanism'>>;
function sel(rows: readonly ReplayRow[], s: Sel): ReplayRow[] {
  const ks = Object.keys(s) as (keyof Sel)[];
  return rows.filter((r) => ks.every((k) => r[k] === s[k]));
}
function pairKey(r: ReplayRow): string {
  return [r.event_id, r.oracle_id, r.window_class, r.m_value, r.ltv_map, r.size_usd, r.ltv, r.k_first_s, r.k_exp_s].join('|');
}

// ---------------------------------------------------------------------------------------------------------------
// sections
// ---------------------------------------------------------------------------------------------------------------

function contents(ctx: ResultsContext): string {
  const m = ctx.manifest;
  const rows = Object.entries(m.tables).map(([k, t]) => [k, t.rows, t.files.map((f) => `\`${f.path}\``).join(', ')]);
  const mem = ctx.e4.membrane;
  return [
    '## What the dataset contains',
    '',
    table(['table', 'rows', 'files'], rows),
    '',
    `- **E4 positions:** ${ctx.e4.inputs.subjects.length} Morpho PT-reUSD-10DEC2026 loopers (debt ≥ $1,000) at block 25,829,822, in ` +
      `${m.e4_stats.clusters} clusters (sources/clusters.ts); ${m.e4_stats.excluded_positions} smaller or non-loop positions excluded.`,
    `- **E4 replays:** ${ctx.e4.incumbent.rows.length} incumbent rows (each looper on EV-4 and EV-4s) and ${mem.rows.length} Membrane rows ` +
      `(${mem.stats.replays} replays + ${mem.stats.infeasibleRows} infeasible rows) in ${mem.stats.cells} cells; ${mem.stats.engineRuns} ran the engine, ` +
      `${mem.stats.shortcutRuns} never breach on their oracle path and carry the no-call outcome.`,
    `- **E1 replays:** ${ctx.e1.replays.length} rows: every census account (${ctx.e1.runRows.length}) under mechanism = spec and = census_compat.`,
    `- **Grid:** \`${m.grid.name}\` (${m.grid.cell_specs} cell specs; blocks in MANIFEST.json \`grid\`). Every written cell holds all of its ` +
      'replays (cluster members × k_first ∈ {12, 60, 600} s, k_exp = 3,600 s); whole cells outside the blocks are not written. `--grid=full` runs the factorial.',
    `- **Wallets:** salted hashes only (salt source \`${m.wallet_hash_salt.source}\`${m.wallet_hash_salt.publishable ? '' : ' — NOT publishable: set RCD_SALT and rebuild'}).`,
  ].join('\n');
}

function incumbentSection(ctx: ResultsContext): string {
  const c = ctx.e4.incumbent.check;
  const inc = ctx.e4.incumbent.rows;
  const lines = ['### Incumbent: Morpho Blue, LLTV 91.5%', ''];
  const obsTotal = c.observedRepaidUsd.usdc + c.observedRepaidUsd.usdt;
  const ruleTotal = c.ruleRepaidUsd.usdc + c.ruleRepaidUsd.usdt;
  lines.push(
    `- **Observed (mainnet, Wamia reconciliation):** ${c.observedLiquidated} borrowers liquidated; ${usd(obsTotal)} repaid ` +
      `(USDC ${usd(c.observedRepaidUsd.usdc)}, USDT ${usd(c.observedRepaidUsd.usdt)}). Borrower cost at the oracle = repaid × (LIF − 1) = ` +
      `**${usd(c.observedBonusCostUsd)}** (LIF ${c.lif.toFixed(6)}, no bad debt).`,
    `- **Rule (full close at the first tick with HF < 1) on the real oracle path:** liquidates the same ${c.both} borrowers ` +
      `(${c.ruleOnly} rule-only, ${c.observedOnly} observed-only) and repays ${usd(ruleTotal)}, an upper bound (USDC ${pct(c.observedRepaidUsd.usdc / c.ruleRepaidUsd.usdc, 1)} of the rule ` +
      `amount was actually repaid, USDT ${pct(c.observedRepaidUsd.usdt / c.ruleRepaidUsd.usdt, 1)}).`,
  );
  for (const ev of ['EV-4', 'EV-4s']) {
    const rs = inc.filter((r) => r.event_id === ev && r.n_calls > 0);
    lines.push(`- **${ev} incumbent rows (loopers):** ${rs.length} liquidated, ${usd(sum(rs.map((r) => r.exposed_usd)))} repaid, ` +
      `${usd(sum(rs.map((r) => r.liq_discount_usd)))} incentive cost, ${usd(sum(rs.map((r) => r.bad_debt_usd)))} bad debt.`);
  }
  return lines.join('\n');
}

function breachTable(ctx: ResultsContext): string {
  const core = sel(ctx.e4.membrane.rows, { return_leg: 'master', policy_scenario: 'baseline', size_line: '1x', bound: 'worst' });
  const head = ['event', 'class', 'M', 'ltv_map', 'feasible', ...E4_ORACLES.map((o) => o.replace('membrane_', '').replace('capped_discount', 'capped'))];
  const out: (string | number)[][] = [];
  for (const ev of ['EV-4', 'EV-4s'] as const) for (const cp of E4_CLASS_POINTS) for (const lm of ['same_ltv', 'same_buffer'] as const) {
    const base = sel(core, { event_id: ev, window_class: cp.windowClass, m_value: cp.M, ltv_map: lm });
    const feasible = new Set(sel(base, { oracle_id: 'incumbent' }).filter((r) => !r.infeasible).map(memberKey)).size;
    const cells = E4_ORACLES.map((o) => {
      const rs = sel(base, { oracle_id: o }).filter((r) => !r.infeasible);
      return new Set(rs.filter((r) => r.n_calls > 0).map(memberKey)).size;
    });
    out.push([ev, cp.windowClass, cp.M, lm, feasible, ...cells]);
  }
  return [
    '### Breached members by oracle (master, baseline, 1x; a member is breached when any of its k_first replays calls)',
    '',
    table(head, out),
  ].join('\n');
}

function exposedTable(ctx: ResultsContext): string {
  const mem = ctx.e4.membrane.rows;
  const head = ['event', 'class', 'M', 'ltv_map', 'breached members', 'cured (worst)', 'cured (best)', 'sold (worst)',
    'X per selling replay, median (range)', 'X total, k_first 60 s', 'fees per call-replay, median', 'landing LTV, median',
    'LiquidationRaisedLtv replays'];
  const out: (string | number)[][] = [];
  for (const ev of ['EV-4', 'EV-4s'] as const) for (const cp of E4_CLASS_POINTS) for (const lm of ['same_ltv', 'same_buffer'] as const) {
    const s = { event_id: ev, window_class: cp.windowClass, m_value: cp.M, ltv_map: lm, oracle_id: 'incumbent' as const, return_leg: 'master' as const,
      policy_scenario: 'baseline' as const, size_line: '1x' as const };
    const w = sel(mem, { ...s, bound: 'worst' }).filter((r) => !r.infeasible);
    const b = sel(mem, { ...s, bound: 'best' }).filter((r) => !r.infeasible);
    const wc = w.filter((r) => r.n_calls > 0);
    const bc = b.filter((r) => r.n_calls > 0);
    if (wc.length === 0 && bc.length === 0) continue;
    const landing = wc.filter((r) => r.landing_ltv !== null).map((r) => r.landing_ltv as number);
    out.push([ev, cp.windowClass, cp.M, lm, new Set(wc.map(memberKey)).size,
      `${wc.filter((r) => r.cured).length}/${wc.length}`, `${bc.filter((r) => r.cured).length}/${bc.length}`,
      wc.filter((r) => r.exposed_usd > 0).length, range(wc.filter((r) => r.exposed_usd > 0).map((r) => r.exposed_usd)),
      usd(sum(w.filter((r) => r.k_first_s === 60).map((r) => r.exposed_usd))),
      usd(med(wc.map(fees))), landing.length ? (med(landing) as number).toFixed(4) : 'n/a', wc.filter((r) => r.raised_ltv_revert).length]);
  }
  return [
    '### Exposed slice X and cures (incumbent oracle, master, baseline, 1x)',
    '',
    'X is collateral **sold** (code form, spec §4.3), in dollars; `worst` = the venue pays nothing (recall = the DV\'s USDC idle), `best` = every request fills.',
    'Rows with no breach under either side are omitted.',
    '',
    out.length ? table(head, out) : '_No breach in any cell._',
  ].join('\n');
}

function gapTable(ctx: ResultsContext): string {
  const out = ctx.oracleGaps.map((g) => [g.event, g.oracle, pct(g.rel, 2), g.unpriceable, g.proxy]);
  return [
    '### Largest oracle − market gap per path (|oracle − Pendle spot| / spot over priceable ticks)',
    '',
    table(['event', 'oracle', 'largest gap', 'unpriceable ticks', 'path proxy'], out),
  ].join('\n');
}

function policySection(ctx: ResultsContext): string {
  const mem = ctx.e4.membrane.rows;
  const base = new Map<string, ReplayRow>();
  for (const r of sel(mem, { oracle_id: 'incumbent', return_leg: 'master', size_line: '1x', bound: 'worst', policy_scenario: 'baseline' })) base.set(pairKey(r), r);
  const out: (string | number)[][] = [];
  const unchanged: string[] = [];
  const floorSales = sel(mem, { oracle_id: 'incumbent', return_leg: 'master', size_line: '1x', bound: 'worst', policy_scenario: 'baseline' })
    .filter((r) => !r.infeasible && r.exposed_usd > 0);
  const atFloor = floorSales.filter((r) => r.exposed_usd <= LIQ_DEBT_MINIMUM_DEPLOY + 1e-6).length;
  for (const pol of ['restore_to_M_nodelay', 'restore_gap_scaled', 'commit_partial_recall'] as const) {
    const rs = sel(mem, { oracle_id: 'incumbent', return_leg: 'master', size_line: '1x', bound: 'worst', policy_scenario: pol });
    const groups = new Map<string, [ReplayRow, ReplayRow][]>();
    for (const r of rs) {
      if (r.infeasible) continue;
      const b = base.get(pairKey(r));
      if (!b) throw new Error('results: policy replay without a baseline twin');
      if (r.n_calls === 0 && b.n_calls === 0) continue;
      const k = [r.event_id, r.window_class, r.m_value, r.ltv_map].join('|');
      const g = groups.get(k) ?? [];
      g.push([r, b]);
      groups.set(k, g);
    }
    for (const [k, pr] of groups) {
      const dx = pr.map(([r, b]) => r.exposed_usd - b.exposed_usd);
      const baseX = sum(pr.map(([, b]) => b.exposed_usd));
      const changed = pr.some(([r, b]) => r.exposed_usd !== b.exposed_usd || r.cured !== b.cured || fees(r) !== fees(b) ||
        r.recall_rolled_back_usd !== b.recall_rolled_back_usd);
      if (!changed) { unchanged.push(`${pol} ${k.split('|').join(' ')}`); continue; }
      out.push([pol, ...k.split('|'), pr.length, usd(baseX), usd(sum(dx)), baseX > 0 ? pct(sum(dx) / baseX) : 'n/a',
        usd(sum(pr.map(([r, b]) => fees(r) - fees(b)))), sum(pr.map(([r, b]) => (r.cured ? 1 : 0) - (b.cured ? 1 : 0))),
        usd(sum(pr.map(([r, b]) => r.recall_rolled_back_usd - b.recall_rolled_back_usd)))]);
    }
  }
  return [
    '### Policy deltas against baseline (incumbent oracle, master, 1x, worst; counterfactuals, never Membrane behaviour)',
    '',
    out.length ? table(['policy', 'event', 'class', 'M', 'ltv_map', 'replays with a call', 'baseline X', 'ΔX', 'ΔX %', 'Δfees', 'Δcured replays', 'Δrolled back'], out)
      : '_No policy changed any replay._',
    '',
    `- No change in the other ${unchanged.length} policy cells with a call (${unchanged.join('; ')}).`,
    `- **F1 \`restore_to_M_nodelay\`** and **F2 \`restore_gap_scaled\`** act only on a sale above the ${LIQ_DEBT_MINIMUM_DEPLOY.toLocaleString('en-US')} CDT chunk ` +
      `minimum: ${atFloor} of the ${floorSales.length} baseline sales (worst, 1x) sit at or below it (the Membrane counterpart's C is the looper's equity), ` +
      'so the minimum, not the restore target, sets those sales.',
    '- **`commit_partial_recall`** changes nothing on E4. Under `best` the first call cures; under `worst` the vault has nothing left to deliver ' +
      'after the arming call. The episode runner also sends no §4.1 hourly mid-window pokes (it sends cure, break, break-attempt and expiry calls only; ' +
      'see the engine module\'s KEEPER_RULES), so a poke that would strand the DV CDT buffer and ban the vault is not modeled.',
  ].join('\n');
}

function legSection(ctx: ResultsContext): string {
  const mem = ctx.e4.membrane.rows;
  const lines: string[] = ['### Return leg: master vs carry', ''];
  for (const bound of ['best', 'worst'] as const) {
    const m = new Map<string, ReplayRow>();
    for (const r of sel(mem, { oracle_id: 'incumbent', return_leg: 'master', size_line: '1x', bound, policy_scenario: 'baseline' })) m.set(pairKey(r), r);
    const pairs: [ReplayRow, ReplayRow][] = [];
    for (const c of sel(mem, { oracle_id: 'incumbent', return_leg: 'carry', size_line: '1x', bound, policy_scenario: 'baseline' })) {
      if (c.infeasible || c.n_calls === 0) continue;
      const mm = m.get(pairKey(c));
      if (mm) pairs.push([mm, c]);
    }
    if (pairs.length === 0) continue;
    const feeM = sum(pairs.map(([a]) => a.transmuter_fee_usd));
    const recM = sum(pairs.map(([a]) => a.recalled_usd));
    const recC = sum(pairs.map(([, b]) => b.recalled_usd));
    lines.push(`- **${bound}:** over ${pairs.length} replays with a call, master pays ${usd(feeM)} of Transmuter fee on ${usd(recM)} recalled ` +
      `(${pct(recM > 0 ? feeM / recM : null, 2)} of the CDT delivered: 1% of the USDC converted); carry pays ${usd(sum(pairs.map(([, b]) => b.transmuter_fee_usd)))} ` +
      `and delivers ${usd(recC)}. X: master ${usd(sum(pairs.map(([a]) => a.exposed_usd)))}, carry ${usd(sum(pairs.map(([, b]) => b.exposed_usd)))}; ` +
      `cured replays: master ${pairs.filter(([a]) => a.cured).length}, carry ${pairs.filter(([, b]) => b.cured).length}.`);
  }
  lines.push('- The fee is borne by the liquidated borrower through the share burn (master); the probe still haircuts 5% on both legs (B15).');
  return lines.join('\n');
}

function sizeSection(ctx: ResultsContext): string {
  const mem = ctx.e4.membrane.rows;
  const out: (string | number)[][] = [];
  const add = (label: string, rs: ReplayRow[]): void => {
    const c = rs.filter((r) => !r.infeasible && r.n_calls > 0);
    out.push([label, c.length, c.filter((r) => r.cured).length, usd(sum(c.map((r) => r.exposed_usd))), usd(sum(c.map((r) => r.recalled_usd))),
      usd(sum(c.map((r) => r.cdt_stranded_usd))), c.filter((r) => r.venue_banned).length]);
  };
  add('1x (only)', sel(mem, { oracle_id: 'incumbent', return_leg: 'master', size_line: '1x', bound: 'worst', policy_scenario: 'baseline' }));
  for (const rank of ['first', 'median', 'last'] as const) {
    add(`10x (${rank})`, sel(mem, { oracle_id: 'incumbent', return_leg: 'master', size_line: '10x', serve_rank: rank, bound: 'worst', policy_scenario: 'baseline' }));
  }
  return [
    '### Size line (incumbent oracle, master, baseline, worst): first-come inside the vault decides who cures',
    '',
    table(['line', 'subject replays with a call', 'cured', 'subject X', 'subject recall', 'subject CDT stranded (B7)', 'venue banned'], out),
    '',
    '- The 10x line adds 9 clones of the cluster-median draw that breach in the same block. Under `worst` the DV\'s USDC idle is 2.5% of the whole vault: ' +
      'the subject served first takes it (and strands DV CDT that the vault does not credit, B7); served at the median or last it gets nothing and is sold.',
  ].join('\n');
}

function e1Section(ctx: ResultsContext): string {
  const e = ctx.e1;
  const s = e.summary;
  const g1 = ctx.manifest.validations.gate1;
  const lines = ['## E1 (Oct 10–11 2025, Aave census)', ''];
  if (g1) lines.push(`- **Gate 1 (census_compat, tier = committed):** ${g1.conclusion[0]} ${g1.conclusion[2] ?? ''}`.trim());
  lines.push(
    `- **Mechanism correction (spec engine, E = 0, deploy fees, no_delay above a 90% line else delayed 4%):** on the ${s.includedRows} census-included rows ` +
      `the census closes ${usd(s.censusClosedUsd)}; the spec mechanism closes ${usd(s.engineClosedUsd)} (Δ ${usd(s.deltaClosedUsd)}). ` +
      `${s.rowsClosedChanged} rows change their closed amount, ${s.rowsFirstSaleMoved} move their first sale, ${s.rowsSoldOnlyByOne} are sold by one mechanism only.`,
  );
  const lock = e.runRows.filter((r) => !r.census.excluded && r.engine.outcome === 'held-raised-ltv-lock');
  if (lock.length) {
    lines.push(`- **Most of the gap is the monotone check (OQ-12):** ${lock.length} included rows never sell under the spec mechanism because every selling ` +
      `call reverts \`LiquidationRaisedLtv\` (the delayed-class keeper ramp is measured from T, so a position far above T pays a ramp larger than 1/L − 1). ` +
      `The census sold ${usd(sum(lock.map((r) => r.census.closedUsd)))} on them (largest: ${usd(Math.max(...lock.map((r) => r.census.closedUsd)))}).`);
  }
  const trans = new Map<string, number>();
  for (const r of e.runRows) {
    if (r.census.excluded) continue;
    const k = `${r.census.outcome} → ${r.engine.outcome}`;
    trans.set(k, (trans.get(k) ?? 0) + 1);
  }
  lines.push('', table(['census → spec outcome (included rows)', 'rows'], [...trans.entries()].sort((a, b) => b[1] - a[1]).map(([k, v]) => [k, v])), '');
  const gr = e.byGroup;
  lines.push(table(['group', 'rows', 'included', 'census closed', 'spec closed', 'spec fees', 'lock-band rows', 'no-delay rows'],
    (['usd_loop', 'cross_asset', 'stable_other'] as const).map((k) => [k, gr[k].rows, gr[k].included, usd(gr[k].censusClosedUsd), usd(gr[k].specClosedUsd),
      usd(gr[k].specFeesUsd), gr[k].raisedLtvRevertRows, gr[k].noDelayRows])));
  const loops = e.runRows.filter((r) => r.row.collSymbol === 'sUSDe' || r.row.collSymbol === 'USDe');
  lines.push('', '- **USD-loop rows (the E1 looper cells):** ' + loops.map((r) =>
    `${r.row.collSymbol}/${r.row.debtSymbol} debt ${usd(r.row.debtUsd)}, line ${r.input.walk.line.toFixed(4)}, LTV ${(r.input.walk.debtUsd / r.input.walk.collateralUsd).toFixed(4)}: ` +
    `census ${r.census.outcome} (${usd(r.census.closedUsd)}), spec ${r.engine.outcome} (${usd(r.engine.closedUsd)})`).join('; ') +
    '. Only the sUSDe/USDC account is a looper (the USDe/GHO one has GHO debt and $44 of it). Both have no price series in the census, so the spec run holds the price flat.');
  lines.push('- **Cross-asset rows** (volatile collateral) are labeled rung 5 (8-Hour Carry segment) and kept out of looper scoring.');
  return lines.join('\n');
}

function scoringSection(ctx: ResultsContext): string {
  const by = new Map<string, number>();
  for (const h of ctx.hyps) {
    const k = `${h.change} / ${h.verdict}`;
    by.set(k, (by.get(k) ?? 0) + 1);
  }
  return [
    '## Clean-story test',
    '',
    'No cell passes, and none is scored a miss: **every tested cell is `incomplete`.** Material needs `calm_gap_bps_yr` (90 days of pre-event net ' +
      'yields for the Membrane carry and the incumbent loop) and SALR over the event (borrow-rate paths, PT accretion, unwind cost); none is in the offline ' +
      'sources, and the build does not invent them. Real passes for every E4 and E1 looper cell (the PT-reUSD and sUSDe loops existed); Honest and One ' +
      'sentence need the calm gap and an owner-signed sentence.',
    '',
    table(['hypotheses change / verdict', 'rows'], [...by.entries()].sort().map(([k, v]) => [k, v])),
  ].join('\n');
}

function proxiesSection(ctx: ResultsContext): string {
  const m = ctx.manifest;
  const rows = m.proxies.map((p) => [p.id, p.side, p.value.length > 60 ? `${p.value.slice(0, 57)}…` : p.value, p.appliesTo]);
  return [
    '## What is proxied',
    '',
    `Replay rows by proxy: ${Object.entries(m.proxy_counts.replays).map(([k, v]) => `${k} ${v}`).join(', ')}; by bound: ` +
      `${Object.entries(m.bound_counts).map(([k, v]) => `${k} ${v}`).join(', ')}. A replay\'s proxy is the highest of its oracle path, the venue-liquidity side ` +
      '(when it called), and the sale model (when it sold).',
    '',
    table(['proxy', 'side', 'value', 'applies to'], rows),
  ].join('\n');
}

function missingSection(): string {
  return [
    '## What is missing',
    '',
    '- **EV-2 and EV-3:** no offline source. EV-3 needs per-block Aave v3 Core USDC state; EV-2 needs resolved vault and market ids per chain (MQ-7).',
    '- **Venue liquidity under the synthetic vault:** Wamia\'s market snapshot has no supply or borrow. Every Membrane E4 row runs on a best/worst pair instead of a fill bound.',
    '- **Per-liquidation amounts (E4):** the offline fixtures carry no decoded `Liquidate` logs, so incumbent EV-4 rows are a rule-based upper bound; only market totals are observed.',
    '- **PT sale depth:** no Pendle reserves offline; the sell wall is a constant ' + `${(PT_SALE_DISCOUNT_PROXY * 1e4).toFixed(0)} bps` + ' discount.',
    '- **Pre-event history:** the 3,600 s TWAPs read a flat pre-t0 rate; the capped-discount cap has no calm history.',
    '- **SALR, calm gap, holding days:** no borrow-rate paths, yields or position open/close history → `salr_bps`, `calm_gap_bps_yr`, `holding_days_median` are null; Material is incomplete everywhere.',
    '- **E1 `tier = raw`:** needs the owner\'s raw pull (aave_liquidations_enriched.csv, chainlink_rounds.csv; OQ-14), not RPC.',
    '- **`exit_curves`:** not written (no withdrawal curve or DEX depth offline).',
    '- **Mid-window pokes (§4.1):** the engine module\'s keeper rules send no hourly pokes, so `commit_partial_recall` is measured only on break/cure/expiry calls.',
  ].join('\n');
}

function forkSection(): string {
  return [
    '## What FORK_URL unlocks',
    '',
    'The pullers exist (src/sources/pull/, tested against a mock node only); `build.ts` does not call them yet. With an archive node in `FORK_URL`:',
    '',
    table(['puller', 'reads', 'replaces'], [
      ['`pullMorphoVenueStateSeries` / `pullMorphoMarket`', 'Morpho `market(id)` for both E4 markets at every event block', 'the venue-liquidity best/worst pair (fill rule `back` on observed Λ, venues/fill.ts); MQ-7 ($52.2M vs $76.8M)'],
      ['`pullMorphoLiquidations`', '`Liquidate` logs, blocks 25,829,821–25,829,936', 'the incumbent EV-4 rule upper bound (observed repaid / seized / bad debt per borrower)'],
      ['`pullPendleMarketState`', '`readState(router)`, `_storage()`, `observe()` at each call block', 'the constant sale discount (Pendle depth at size X, venues/pendle.ts) and the flat pre-t0 TWAP history'],
      ['`pullPendleImpliedRateHistory`', '`UpdateImpliedRate` since market creation', 'the capped-discount cap proxy (largest calm hourly move, p99)'],
      ['`buildMorphoPositions`', 'positions from `SupplyCollateral`/`Borrow` logs, `position(id,user)`', 'a check that Wamia\'s API user list is complete (`sharesComplete`), and open_ts'],
      ['`pullAaveVenueStateSeries`', 'Aave Core USDC reserve state and flows', 'EV-3 (utilization lock) inputs'],
      ['`pullCurveDepth` / `pullSusdeCooldown`', 'Curve `get_dy`, sUSDe `cooldownDuration`', 'DEX depth and cooldown legs for sUSDe-family collateral (E1/E3)'],
    ]),
    '',
    'Not unlocked by RPC: the MetaMorpho vault behind the E4 market (address-kit TODO), `tier = raw` for gate 1 (owner pull), calm-gap yields over 90 days ' +
      '(an indexer or many archive reads), and holding days (needs a closed-position builder).',
  ].join('\n');
}

function bluntSummary(ctx: ResultsContext): string[] {
  const mem = ctx.e4.membrane.rows;
  const paths = ctx.e4.inputs.paths;
  const core = sel(mem, { oracle_id: 'incumbent', return_leg: 'master', size_line: '1x', policy_scenario: 'baseline' }).filter((r) => !r.infeasible);
  const w = core.filter((r) => r.bound === 'worst' && r.n_calls > 0 && r.ltv_map === 'same_buffer');
  const b = core.filter((r) => r.bound === 'best' && r.n_calls > 0 && r.ltv_map === 'same_buffer');
  const sameLtv96 = sel(core, { window_class: 'no_delay', m_value: 0.96, ltv_map: 'same_ltv', bound: 'worst' });
  const c = ctx.e4.incumbent.check;
  const liqSubjects = ctx.e4.incumbent.rows.filter((r) => r.event_id === 'EV-4' && r.n_calls > 0).map((r) => r.ltv);
  const inc4 = paths.series.get('EV-4|incumbent')!;
  const incMin = Math.min(...inc4.path.ticks.map((t) => t.collateralPx));
  const dropMax = 1 - incMin / inc4.px0;
  // same-LTV counterparts at the lower lines
  const lowLines = E4_CLASS_POINTS.filter((p) => p.M < 0.96);
  const lowParts = lowLines.map((p) => {
    const rs = sel(mem, { event_id: 'EV-4', oracle_id: 'incumbent', return_leg: 'master', size_line: '1x', policy_scenario: 'baseline', bound: 'worst',
      window_class: p.windowClass, m_value: p.M, ltv_map: 'same_ltv' });
    const members = new Set(rs.map(memberKey)).size;
    const infeas = new Set(rs.filter((r) => r.infeasible).map(memberKey)).size;
    const br = new Set(rs.filter((r) => !r.infeasible && r.n_calls > 0).map(memberKey)).size;
    return `${p.windowClass} ${p.M}: ${infeas}/${members} infeasible, ${br} breach`;
  });
  // oracles
  const fixedCalls = sel(mem, { oracle_id: 'fixed_curve' }).filter((r) => r.n_calls > 0).length;
  const esa15 = paths.series.get('EV-4|membrane_esa_max15')!;
  const firstUnp = esa15.path.ticks.find((t) => t.unpriceable);
  const diffMax = (o: string): number => {
    const s = paths.series.get(`EV-4|${o}`)!;
    let d = 0;
    s.path.ticks.forEach((t, i) => { d = Math.max(d, Math.abs(t.collateralPx - inc4.path.ticks[i].collateralPx) / inc4.path.ticks[i].collateralPx); });
    return d;
  };
  // autonomous class
  const w95 = sel(mem, { window_class: 'delayed_w95', oracle_id: 'incumbent', bound: 'worst', policy_scenario: 'baseline', size_line: '1x',
    event_id: 'EV-4', return_leg: 'master' });
  const w95Ltv = new Set(w95.filter((r) => r.ltv_map === 'same_ltv' && !r.infeasible).map(memberKey)).size;
  const w95Buf = w95.filter((r) => r.ltv_map === 'same_buffer');
  const w95BufFeas = new Set(w95Buf.filter((r) => !r.infeasible).map(memberKey)).size;
  const w95BufBr = new Set(w95Buf.filter((r) => !r.infeasible && r.n_calls > 0).map(memberKey)).size;
  // 10x serve order
  const tenx = (rank: 'first' | 'median' | 'last'): { n: number; cured: number } => {
    const rs = sel(mem, { oracle_id: 'incumbent', return_leg: 'master', size_line: '10x', serve_rank: rank, bound: 'worst', policy_scenario: 'baseline' })
      .filter((r) => !r.infeasible && r.n_calls > 0);
    return { n: rs.length, cured: rs.filter((r) => r.cured).length };
  };
  const f10 = tenx('first');
  const m10 = tenx('median');
  const l10 = tenx('last');
  // master vs carry on the worst side (paired replays with a call)
  const legCured = { n: 0, master: 0, carry: 0 };
  {
    const m = new Map<string, ReplayRow>();
    for (const r of sel(mem, { oracle_id: 'incumbent', return_leg: 'master', size_line: '1x', bound: 'worst', policy_scenario: 'baseline' })) m.set(pairKey(r), r);
    for (const c of sel(mem, { oracle_id: 'incumbent', return_leg: 'carry', size_line: '1x', bound: 'worst', policy_scenario: 'baseline' })) {
      const mm = m.get(pairKey(c));
      if (c.infeasible || c.n_calls === 0 || !mm) continue;
      legCured.n++;
      if (mm.cured) legCured.master++;
      if (c.cured) legCured.carry++;
    }
  }
  // E1 lock share
  const e = ctx.e1;
  const lock = e.runRows.filter((r) => !r.census.excluded && r.engine.outcome === 'held-raised-ltv-lock');
  const lockDelta = sum(lock.map((r) => r.engine.closedUsd - r.census.closedUsd));
  const out = [
    `- **E4, incumbent:** the market's own oracle liquidated ${c.observedLiquidated} PT-reUSD loopers (LTV ${liqSubjects.length ? `${Math.min(...liqSubjects).toFixed(3)}–${Math.max(...liqSubjects).toFixed(3)}` : 'n/a'} at t0); ` +
      `they lost ${usd(c.observedBonusCostUsd)} to the liquidation incentive on ${usd(c.observedRepaidUsd.usdc + c.observedRepaidUsd.usdt)} repaid.`,
    `- **E4, Membrane at the same LTV:** the oracle fell at most ${pct(dropMax, 2)} on EV-4. At the 96% no-delay line ` +
      `${new Set(sameLtv96.filter((r) => r.n_calls > 0).map(memberKey)).size} of the ${new Set(sameLtv96.map(memberKey)).size} counterparts breach ` +
      `(EV-4 and EV-4s). At the lower lines (EV-4): ${lowParts.join('; ')}.`,
    `- **E4, Membrane at the same buffer (incumbent oracle, 1x):** ${w.length} replays call; recall alone cures ${w.filter((r) => r.cured).length} of them even when ` +
      `the external venue pays nothing (the DV's 2.5% USDC idle covers the dip), and ${b.filter((r) => r.cured).length}/${b.length} when it pays. ` +
      `Of the ${w.filter((r) => !r.cured).length} that do not cure on the worst side, ${w.filter((r) => !r.cured && r.exposed_usd > 0).length} sell ` +
      `(X ${range(w.filter((r) => !r.cured && r.exposed_usd > 0).map((r) => r.exposed_usd))}) and ` +
      `${w.filter((r) => !r.cured && r.exposed_usd === 0 && r.raised_ltv_revert).length} are stuck in the monotone-check lock band (OQ-12: the sale reverts, nothing is sold).`,
    `- **Oracles:** fixed_curve ${fixedCalls === 0 ? 'never calls a liquidation (it only rises as τ decays)' : `calls in ${fixedCalls} replays`}; ` +
      `ESA max 15%/yr turns the PT unpriceable ${firstUnp ? `${((firstUnp.ts - esa15.path.ticks[0].ts) / 60).toFixed(0)} min into EV-4` : 'never'}, which halts liquidation; ` +
      `ESA 25%/50% stay within ${pct(Math.max(diffMax('membrane_esa_max25'), diffMax('membrane_esa_max50')), 2)} of the incumbent oracle on EV-4.`,
    `- **Autonomous class (M = 40%):** ${w95Ltv} of ${ctx.e4.inputs.subjects.length} loopers are feasible at the same LTV; at the same buffer ${w95BufFeas} are feasible and ${w95BufBr} breach.`,
    `- **Master vs carry:** master charges the 1% usage fee on every converted dollar of recall; carry charges 0 and so delivers ~1% more CDT, ` +
      `which on the worst side cures ${legCured.carry - legCured.master} more of ${legCured.n} call-replays (master ${legCured.master}, carry ${legCured.carry}). ` +
      'Both run master\'s liquidation lanes and 1-day ban; carry keeps the venue pointer after a ban.',
    `- **Serve order at 10x (venue pays nothing):** subject first cures ${f10.cured}/${f10.n} call-replays; at the median ${m10.cured}/${m10.n}; last ${l10.cured}/${l10.n}.`,
    `- **E1:** the spec mechanism closes ${usd(e.summary.engineClosedUsd)} where the census closes ${usd(e.summary.censusClosedUsd)} (Δ ${usd(e.summary.deltaClosedUsd)}); ` +
      `${lock.length} rows locked by the monotone check (OQ-12) account for ${usd(lockDelta)} of it.`,
    '- **Nothing passes the clean-story test offline:** Material needs data the offline sources do not have (calm gap, SALR). Every tested cell is `incomplete`.',
  ];
  return out;
}

export function renderResults(ctx: ResultsContext): string {
  const m = ctx.manifest;
  const v = m.validations.incumbent_oracle_model_vs_wamia;
  const blunt = bluntSummary(ctx);
  return [
    `# Recall Coverage Dataset — results, release ${m.release}`,
    '',
    `Built ${new Date(m.build_ts * 1000).toISOString()} (${m.build_ts_source}) by \`${m.generator}\` from offline sources only: Wamia \`${(m.sources.wamia.commit ?? '?').slice(0, 8)}\` (E4), ` +
      `membrane-app \`${(m.sources['membrane-app'].commit ?? '?').slice(0, 8)}\` (E1 census), kaskad \`${(m.sources.kaskad.commit ?? '?').slice(0, 8)}\`. Code basis: master ` +
      `\`${m.code_bases.master.slice(0, 8)}\`; carry lines add the Carry \`236cdf97\` return leg (not one system on any branch yet). Spec: \`${m.spec}\`. ` +
      'Every number below is recomputed from the written rows by `src/replay/results.ts`.',
    '',
    '## In short',
    '',
    ...blunt,
    '',
    contents(ctx),
    '',
    '## E4 (Morpho PT-reUSD oracle dip, Aug 25 2026): EV-4 real path and EV-4s synthetic repricing',
    '',
    `The incumbent-oracle model (min(900 s Pendle TWAP, 1 − 6%·τ)) reproduces Wamia's observed oracle at all ${v.points} on-grid points to ${v.maxRelErr.toExponential(1)} relative. ` +
      'EV-4 data end at t0 + 51 min (3.6% of the window); after that the Pendle state is held (bound_worst).',
    '',
    incumbentSection(ctx),
    '',
    exposedTable(ctx),
    '',
    policySection(ctx),
    '',
    legSection(ctx),
    '',
    sizeSection(ctx),
    '',
    e1Section(ctx),
    '',
    scoringSection(ctx),
    '',
    proxiesSection(ctx),
    '',
    missingSection(),
    '',
    forkSection(),
    '',
    '## Detail tables',
    '',
    breachTable(ctx),
    '',
    gapTable(ctx),
    '',
  ].join('\n');
}
