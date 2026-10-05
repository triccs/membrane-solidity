// Conclusions and chart datasets for the "historical coverage" page (CONCLUSIONS.md, site/data/*.json).
//
// Every number on the page is computed here from committed files only, with no RPC call:
//   data/replays.csv.gz, data/positions.csv, data/hypotheses.csv.gz, data/venue_state.jsonl.gz, data/oracle_paths.jsonl.gz,
//   data/exit_curves.jsonl, data/MANIFEST.json, data/chain/{e4,e3,e1} (through src/sources/chain.ts, sha256-checked), and
//   analysis/e3-mechanism.json (the E3 mechanism analysis, itself rebuilt from committed files by analysis/scripts).
// Each conclusion is stored in site/data/conclusions.json in the owner's claim form (2026-10-05): the claim, how / why
// (the mechanism, with the spec section and the contract or package file:line), the evidence (rows, blocks, tables and
// the exact filter that reproduces them), what would refute it, and its scope. CONCLUSIONS.md is rendered from that JSON
// by renderMarkdown(), so the page and the JSON cannot disagree; test/site.conclusions.test.ts re-runs the build and
// compares both byte for byte, and parses every quoted number back to a recorded value.
//
// Joining a replay row to its member: replays.replay_id = 'r-' + sha256(`${cell_key}|${position_key}|${k_first_s}|${k_exp_s}`)
// (first 20 hex; src/replay/rows.ts replayId), with '-' for a null latency. The script tries each position of the row's
// cluster (positions.cluster_id) and keeps the one whose hash equals the replay_id: an exact join, not a float match.
//
//   node --experimental-strip-types --no-warnings site/conclusions.ts           # write site/data/*.json and CONCLUSIONS.md
//   node --experimental-strip-types --no-warnings site/conclusions.ts --check   # compare with the committed files, exit 1 on a difference

import { createReadStream, existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { createGunzip, gunzipSync } from 'node:zlib';
import { createHash } from 'node:crypto';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseCsv } from '../src/sources/oct10.ts';
import { loadChainTable } from '../src/sources/chain.ts';
import { median } from '../src/sources/util.ts';
import {
  BORROW_LTV_GAP, DV_BUFFER_BPS, DV_BUFFER_CDT_SHARE, FEE_RAMP_CAP, LIQ_DEBT_MINIMUM_DEPLOY, LIQ_FEE_DEPLOY, LIQUIDATION_DELAY_S,
  MAX_USAGE_FEE, PROBE_HAIRCUT, STIPEND_REF_USD, TM_USAGE_FEE_DEPLOY,
} from '../src/membrane/params.ts';
import { liquidationIncentiveFactor, MORPHO_BLUE_SOURCE } from '../src/incumbents/morphoBlue.ts';
import { E1_CHAIN_ANCHORS, E3_CHAIN_ANCHORS, E4_CHAIN_ANCHORS } from '../src/sources/events.ts';

export const PKG_DIR: string = fileURLToPath(new URL('../', import.meta.url));
export const DATA_DIR: string = join(PKG_DIR, 'data');
export const SITE_DATA_DIR: string = join(PKG_DIR, 'site', 'data');
export const CONCLUSIONS_MD: string = join(PKG_DIR, 'CONCLUSIONS.md');
export const E3_MECHANISM_JSON: string = join(PKG_DIR, 'analysis', 'e3-mechanism.json');

export const MASTER = '32056e97';
export const CARRY = '236cdf97';
/** §14: how a master line names its code base. */
export const CB_MASTER = `master \`${MASTER}\``;
/** §14: how a carry line names its code base. */
export const CB_CARRY = `master \`${MASTER}\` liquidation with the Carry \`${CARRY}\` return leg, bonds and rates (not one system on any branch yet)`;
/**
 * §14 (spec §3.1, B12): the qualifier that sits beside every delayed_w95 / M = 0.40 result. That line is an autonomous
 * listing inside its 90-day onboarding window, where owner Ruling E removes the delay (not built).
 */
export const RULING_E = 'The delayed_w95 line at M = 0.40 is an autonomous listing inside its 90-day onboarding window (spec §3.1): owner Ruling E (DFK-14) removes the delay there (not built), so its 8 h timer is today\'s code, not a promised window; and while w = 0.95 the keeper gets only the stipend below T on master (B12).';

const E3_AAVE_USDC = 'aave-v3:1:0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48';
const E3_STEAK = 'metamorpho:1:0xbeef01735c132ada46aa9aa4c54623caa92a64cb';
const BBQUSDC = 'metamorpho:1:0xbeefff209270748ddd194831b3fa287a5386f5bc';

// ---------------------------------------------------------------------------------------------------------------
// Number registry: every quoted number is formatted once, from its value, and recorded with its source
// ---------------------------------------------------------------------------------------------------------------

export type Fmt = 'usd' | 'usdc' | 'int' | 'pct' | 'spct' | 'bps' | 'bpsu' | 'dec' | 'mult' | 'pp';
export interface NumRec { value: number; fmt: Fmt; d: number; text: string; source: string }

const MINUS = '−';
function sep(x: number, d: number): string {
  return Math.abs(x).toLocaleString('en-US', { minimumFractionDigits: d, maximumFractionDigits: d });
}
/** The text of a value under a format; pure, so the test can re-derive every recorded text from its value. */
export function fmtNum(fmt: Fmt, d: number, v: number): string {
  if (!Number.isFinite(v)) throw new Error(`fmtNum: non-finite ${v}`);
  const s = v < 0 ? MINUS : '';
  const a = Math.abs(v);
  switch (fmt) {
    case 'usd':
      if (a >= 1e9) return `${s}$${(a / 1e9).toFixed(2)}B`;
      if (a >= 1e6) return `${s}$${(a / 1e6).toFixed(2)}M`;
      if (a >= 1e5) return `${s}$${(a / 1e3).toFixed(1)}K`;
      return `${s}$${sep(a, 0)}`;
    case 'usdc': return `${s}$${sep(a, 2)}`;
    case 'int': return `${s}${sep(a, 0)}`;
    case 'pct': return `${s}${sep(a * 100, d)}%`;
    case 'spct': return `${v >= 0 ? '+' : MINUS}${sep(a * 100, d)}%`;
    case 'bps': return `${v >= 0 ? '+' : MINUS}${sep(a, d)} bps`;
    case 'bpsu': return `${s}${sep(a, d)} bps`;
    case 'dec': return `${s}${a.toFixed(d)}`;
    case 'mult': return `${s}${sep(a, d)}×`;
    case 'pp': return `${s}${sep(a * 100, d)} pp`;
  }
}

export class Reg {
  readonly nums: Record<string, NumRec> = {};
  readonly scope: string;
  constructor(scope: string) { this.scope = scope; }
  add(name: string, fmt: Fmt, v: number, d: number, source: string): string {
    const text = fmtNum(fmt, d, v);
    const prev = this.nums[name];
    if (prev && (prev.text !== text || prev.source !== source)) throw new Error(`${this.scope}: number ${name} registered twice with different values`);
    this.nums[name] = { value: v, fmt, d, text, source };
    return text;
  }
  usd(name: string, v: number, source: string): string { return this.add(name, 'usd', v, 0, source); }
  usdc(name: string, v: number, source: string): string { return this.add(name, 'usdc', v, 2, source); }
  int(name: string, v: number, source: string): string { return this.add(name, 'int', v, 0, source); }
  pct(name: string, v: number, d: number, source: string): string { return this.add(name, 'pct', v, d, source); }
  spct(name: string, v: number, d: number, source: string): string { return this.add(name, 'spct', v, d, source); }
  bps(name: string, v: number, source: string, d = 0): string { return this.add(name, 'bps', v, d, source); }
  dec(name: string, v: number, d: number, source: string): string { return this.add(name, 'dec', v, d, source); }
  mult(name: string, v: number, d: number, source: string): string { return this.add(name, 'mult', v, d, source); }
  pp(name: string, v: number, d: number, source: string): string { return this.add(name, 'pp', v, d, source); }
}

// ---------------------------------------------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------------------------------------------

const sum = (xs: readonly number[]): number => xs.reduce((a, b) => a + b, 0);
const med = (xs: readonly number[]): number => {
  const m = median(xs);
  if (m === null) throw new Error('median of an empty list');
  return m;
};
/** Nearest-rank quantile (the rule src/replay/results.ts q() uses for p10 / p90). */
export function quantile(xs: readonly number[], p: number): number {
  if (xs.length === 0) throw new Error('quantile of an empty list');
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.max(0, Math.round(p * (s.length - 1))))]!;
}
const round = (x: number, d: number): number => { const f = 10 ** d; return Math.round(x * f) / f; };
const iso = (ts: number): string => new Date(ts * 1000).toISOString().replace('.000Z', 'Z');
const hhmmss = (ts: number): string => new Date(ts * 1000).toISOString().slice(11, 19) + 'Z';
const num = (s: string): number | null => (s === '' ? null : Number(s));
const sha20 = (s: string): string => createHash('sha256').update(s).digest('hex').slice(0, 20);
function fileSha256(path: string): string {
  return createHash('sha256').update(readFileSync(path)).digest('hex');
}
function readJsonl<T>(path: string): T[] {
  const buf = readFileSync(path);
  const text = path.endsWith('.gz') ? gunzipSync(buf).toString('utf8') : buf.toString('utf8');
  return text.split('\n').filter((l) => l.length > 0).map((l) => JSON.parse(l) as T);
}
function csvRecords(text: string): Record<string, string>[] {
  const rows = parseCsv(text);
  const head = rows[0]!;
  return rows.slice(1).map((r) => Object.fromEntries(head.map((h, i) => [h, r[i] ?? ''])));
}

// ---------------------------------------------------------------------------------------------------------------
// Replay rows (data/replays.csv.gz, streamed: about 0.6 GB unpacked)
// ---------------------------------------------------------------------------------------------------------------

/** The replay columns this page reads, typed. */
export interface Rep {
  replay_id: string; cell_key: string; mechanism: string; return_leg: string; event_id: string; cluster_id: string; protocol: string;
  collateral: string; venue_id: string; ltv: number; ltv_map: string; infeasible: boolean; size_line: string; serve_rank: string;
  size_usd: number; window_class: string; m_value: number | null; oracle_id: string; rate_scenario: string; ov_scenario: string;
  tm_scenario: string; policy_scenario: string; fill_rule: string; k_first_s: string; k_exp_s: string; t_breach_ts: number | null;
  t_arm_ts: number | null; t_sale_ts: number | null; n_calls: number; cured: boolean | null; r_cure_usd: number | null;
  r_liq_usd: number | null; recalled_usd: number; raised_ltv_revert: boolean; landing_ltv: number | null; exposed_usd: number;
  rc: number | null; keeper_fee_usd: number; stipend_usd: number; protocol_fee_usd: number; transmuter_fee_usd: number;
  cdt_stranded_usd: number; liq_discount_usd: number; bad_debt_usd: number; venue_banned: boolean; salr_bps: number | null;
  calm_gap_bps_yr: number | null; proxy: string; bound: string;
  /** The member's position_key (positions.csv), joined through replay_id; null when the row was not joined. */
  member: string | null;
}

/** Fees a Membrane call takes from collateral (keeper ramp + stipend + protocol liqFee; spec §3.5). */
export const collFees = (r: Rep): number => r.keeper_fee_usd + r.stipend_usd + r.protocol_fee_usd;
/** One row per engine run: master MR-CODE and carry MR-CARRY ov0 (the other rate rows repeat the run; results.ts oneRate). */
export const oneRate = (r: Rep): boolean => r.rate_scenario === 'MR-CODE' || (r.rate_scenario === 'MR-CARRY' && r.ov_scenario === 'ov0');
/** L₀ > B (spec §11 step 3): starts above B = M − 3pp, feasible on master only because B limits no borrowing (OQ-16). */
export const aboveB = (r: Rep): boolean => r.m_value !== null && !r.infeasible && r.ltv > r.m_value - BORROW_LTV_GAP + 1e-12;
/** The baseline cell fields shared by the page's base case (spec §4.7: headlines use `back`). */
const baseCell = (r: Rep): boolean => r.policy_scenario === 'baseline' && r.size_line === '1x' && r.fill_rule === 'back' && r.tm_scenario === 'TM-unbound';

export interface ReplaySets {
  header: string[];
  rows: number;
  incumbent: Rep[];
  e1: Rep[];
  /** Membrane E4 / EV-4s / E3 baseline 1x back TM-unbound rows, one per engine run (oneRate), every oracle, venue and side. */
  base: Rep[];
  /** Membrane rows for ΔSALR: baseline 1x back TM-unbound, feasible, bound none / best, E4 on the market oracle, E3 on Aave Core USDC, every rate scenario. */
  salr: Rep[];
  /** EV-4 market-oracle master MR-CODE baseline rows outside the 1x / back / TM-unbound base (10x lines, fill rules, Transmuter scenarios). */
  e4Variants: Rep[];
  /** EV-3 rows that call (every rate scenario). */
  e3Calls: Rep[];
  /** L₀ > B over feasible E4 / EV-4s / E3 Membrane rows (bound none / best). */
  aboveB: { rows: number; above: number };
  /** Feasible EV-3 Membrane rows, every scenario. */
  e3Feasible: number;
}

function parseRep(f: readonly string[], ix: Readonly<Record<string, number>>): Rep {
  const g = (k: string): string => f[ix[k]!]!;
  const n0 = (k: string): number => Number(g(k) || '0');
  return {
    replay_id: g('replay_id'), cell_key: g('cell_key'), mechanism: g('mechanism'), return_leg: g('return_leg'), event_id: g('event_id'),
    cluster_id: g('cluster_id'), protocol: g('protocol'), collateral: g('collateral'), venue_id: g('venue_id'), ltv: Number(g('ltv')),
    ltv_map: g('ltv_map'), infeasible: g('infeasible') === 'true', size_line: g('size_line'), serve_rank: g('serve_rank'),
    size_usd: Number(g('size_usd')), window_class: g('window_class'), m_value: num(g('m_value')), oracle_id: g('oracle_id'),
    rate_scenario: g('rate_scenario'), ov_scenario: g('ov_scenario'), tm_scenario: g('tm_scenario'), policy_scenario: g('policy_scenario'),
    fill_rule: g('fill_rule'), k_first_s: g('k_first_s'), k_exp_s: g('k_exp_s'), t_breach_ts: num(g('t_breach_ts')),
    t_arm_ts: num(g('t_arm_ts')), t_sale_ts: num(g('t_sale_ts')), n_calls: n0('n_calls'), cured: g('cured') === '' ? null : g('cured') === 'true',
    r_cure_usd: num(g('r_cure_usd')), r_liq_usd: num(g('r_liq_usd')), recalled_usd: n0('recalled_usd'),
    raised_ltv_revert: g('raised_ltv_revert') === 'true', landing_ltv: num(g('landing_ltv')), exposed_usd: n0('exposed_usd'), rc: num(g('rc')),
    keeper_fee_usd: n0('keeper_fee_usd'), stipend_usd: n0('stipend_usd'), protocol_fee_usd: n0('protocol_fee_usd'),
    transmuter_fee_usd: n0('transmuter_fee_usd'), cdt_stranded_usd: n0('cdt_stranded_usd'), liq_discount_usd: n0('liq_discount_usd'),
    bad_debt_usd: n0('bad_debt_usd'), venue_banned: g('venue_banned') === 'true', salr_bps: num(g('salr_bps')),
    calm_gap_bps_yr: num(g('calm_gap_bps_yr')), proxy: g('proxy'), bound: g('bound'), member: null,
  };
}

export interface PositionRec { position_key: string; event_id: string; protocol: string; chain_id: string; venue_id: string; wallet_hash: string; collateral: string; debt_asset: string; ltv: number; lltv_or_lt: number; size_usd: number; cluster_id: string }

/** The member of a replay row: the cluster position whose replayId(cell_key, position_key, k_first_s, k_exp_s) is the row's replay_id. */
export function joinMember(r: Pick<Rep, 'replay_id' | 'cell_key' | 'cluster_id' | 'k_first_s' | 'k_exp_s'>, byCluster: ReadonlyMap<string, readonly PositionRec[]>): string | null {
  const want = r.replay_id.slice(2);
  for (const p of byCluster.get(r.cluster_id) ?? []) {
    if (sha20(`${r.cell_key}|${p.position_key}|${r.k_first_s || '-'}|${r.k_exp_s || '-'}`) === want) return p.position_key;
  }
  return null;
}

export async function readReplays(dataDir: string, byCluster: ReadonlyMap<string, readonly PositionRec[]>): Promise<ReplaySets> {
  const rl = createInterface({ input: createReadStream(join(dataDir, 'replays.csv.gz')).pipe(createGunzip({ chunkSize: 1 << 20 })), crlfDelay: Infinity });
  let header: string[] | null = null;
  let ix: Record<string, number> = {};
  const out: ReplaySets = { header: [], rows: 0, incumbent: [], e1: [], base: [], salr: [], e4Variants: [], e3Calls: [], aboveB: { rows: 0, above: 0 }, e3Feasible: 0 };
  for await (const line of rl) {
    if (header === null) {
      header = parseCsv(line)[0]!;
      ix = Object.fromEntries(header.map((h, i) => [h, i]));
      out.header = header;
      continue;
    }
    out.rows++;
    const f = line.includes('"') ? parseCsv(line)[0]! : line.split(',');
    if (f.length !== header.length) throw new Error(`replays.csv.gz: row ${out.rows} has ${f.length} fields, header ${header.length}`);
    const ev = f[ix.event_id!]!;
    const protocol = f[ix.protocol!]!;
    if (ev === 'EV-1') {
      // Only the Morpho USD-loop rows are joined: a census cluster (e.g. cross_asset/WETH) holds hundreds of accounts,
      // and the census rows are keyed in hypotheses by account instead (gate 1 rows).
      const r = parseRep(f, ix);
      if (r.cluster_id.startsWith('EV-1/morpho/')) r.member = joinMember(r, byCluster);
      out.e1.push(r);
      continue;
    }
    if (protocol !== 'membrane') { const r = parseRep(f, ix); r.member = joinMember(r, byCluster); out.incumbent.push(r); continue; }
    const infeasible = f[ix.infeasible!] === 'true';
    const bound = f[ix.bound!]!;
    if (ev === 'EV-3' && !infeasible) out.e3Feasible++;
    if (!infeasible && bound !== 'worst' && f[ix.m_value!] !== '') {
      out.aboveB.rows++;
      if (Number(f[ix.ltv!]) > Number(f[ix.m_value!]) - BORROW_LTV_GAP + 1e-12) out.aboveB.above++;
    }
    const policy = f[ix.policy_scenario!]!;
    const size = f[ix.size_line!]!;
    const fill = f[ix.fill_rule!]!;
    const tm = f[ix.tm_scenario!]!;
    const rate = f[ix.rate_scenario!]!;
    const ov = f[ix.ov_scenario!]!;
    const isBase = policy === 'baseline' && size === '1x' && fill === 'back' && tm === 'TM-unbound';
    const isOneRate = rate === 'MR-CODE' || (rate === 'MR-CARRY' && ov === 'ov0');
    const nCalls = f[ix.n_calls!]!;
    const keepSalr = isBase && !infeasible && bound !== 'worst' && (ev === 'EV-3' ? f[ix.venue_id!] === E3_AAVE_USDC : f[ix.oracle_id!] === 'incumbent');
    const keepBase = isBase && isOneRate;
    const keepVariant = ev === 'EV-4' && !isBase && policy === 'baseline' && rate === 'MR-CODE' && f[ix.return_leg!] === 'master' && f[ix.oracle_id!] === 'incumbent';
    const keepE3Call = ev === 'EV-3' && nCalls !== '0';
    if (!keepSalr && !keepBase && !keepVariant && !keepE3Call) continue;
    const r = parseRep(f, ix);
    if (keepSalr || keepBase) r.member = joinMember(r, byCluster);
    if (keepBase) out.base.push(r);
    if (keepSalr) out.salr.push(r);
    if (keepVariant) out.e4Variants.push(r);
    if (keepE3Call) out.e3Calls.push(r);
  }
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Hypotheses (data/hypotheses.csv.gz)
// ---------------------------------------------------------------------------------------------------------------

export interface HypRow { hyp_id: string; change: string; cell_key: string; verdict: string; tier: string; result: Record<string, any> }
export interface HypSets {
  /** gate 1 tier = raw, change = spec rows: the mechanism correction on the replay inputs (one per census account). */
  e1SpecRaw: HypRow[];
  /** E4 / E3 near_miss rows whose tested cell is MR-DESIGN-a-seed ov0, baseline, 1x, back, TM-unbound (story candidates). */
  nearMissSeed: HypRow[];
  /** Verdict counts per event prefix (e4, e3, e1) over the clean-story rows (not gate 1). */
  verdicts: Record<string, Record<string, number>>;
}

export async function readHypotheses(dataDir: string): Promise<HypSets> {
  const rl = createInterface({ input: createReadStream(join(dataDir, 'hypotheses.csv.gz')).pipe(createGunzip()), crlfDelay: Infinity });
  let header: string[] | null = null;
  const out: HypSets = { e1SpecRaw: [], nearMissSeed: [], verdicts: {} };
  for await (const line of rl) {
    if (header === null) { header = parseCsv(line)[0]!; continue; }
    const f = parseCsv(line)[0]!;
    const o = Object.fromEntries(header.map((h, i) => [h, f[i] ?? ''])) as Record<string, string>;
    const pre = o.hyp_id!.split(':')[0]!;
    if (pre === 'gate1') {
      if (o.tier === 'raw' && o.change === 'spec') out.e1SpecRaw.push({ hyp_id: o.hyp_id!, change: o.change!, cell_key: o.cell_key!, verdict: o.verdict!, tier: o.tier!, result: JSON.parse(o.result!) });
      continue;
    }
    const v = (out.verdicts[pre] ??= {});
    v[o.verdict!] = (v[o.verdict!] ?? 0) + 1;
    if (o.verdict !== 'near_miss') continue;
    const r = JSON.parse(o.result!) as Record<string, any>;
    if (r.rate_scenario !== 'MR-DESIGN-a-seed' || r.ov_scenario !== 'ov0' || r.size_line !== '1x' || r.fill_rule !== 'back' || r.tm !== 'TM-unbound' || r.policy !== 'baseline') continue;
    out.nearMissSeed.push({ hyp_id: o.hyp_id!, change: o.change!, cell_key: o.cell_key!, verdict: o.verdict!, tier: o.tier!, result: r });
  }
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Inputs
// ---------------------------------------------------------------------------------------------------------------

export interface Inputs {
  manifest: Record<string, any>;
  positions: PositionRec[];
  byKey: Map<string, PositionRec>;
  byCluster: Map<string, PositionRec[]>;
  rep: ReplaySets;
  hyp: HypSets;
  venueState: Record<string, any>[];
  oraclePaths: Record<string, any>[];
  exitCurves: Record<string, any>[];
  e3m: Record<string, any>;
  sources: { file: string; sha256: string }[];
}

export async function loadInputs(dataDir: string = DATA_DIR): Promise<Inputs> {
  const manifest = JSON.parse(readFileSync(join(dataDir, 'MANIFEST.json'), 'utf8')) as Record<string, any>;
  const positions: PositionRec[] = csvRecords(readFileSync(join(dataDir, 'positions.csv'), 'utf8')).map((o) => ({
    position_key: o.position_key!, event_id: o.event_id!, protocol: o.protocol!, chain_id: o.chain_id!, venue_id: o.venue_id!,
    wallet_hash: o.wallet_hash!, collateral: o.collateral!, debt_asset: o.debt_asset!, ltv: Number(o.ltv), lltv_or_lt: Number(o.lltv_or_lt),
    size_usd: Number(o.size_usd), cluster_id: o.cluster_id!,
  }));
  const byKey = new Map(positions.map((p) => [p.position_key, p]));
  const byCluster = new Map<string, PositionRec[]>();
  for (const p of positions) { const a = byCluster.get(p.cluster_id) ?? []; a.push(p); byCluster.set(p.cluster_id, a); }
  const [rep, hyp] = [await readReplays(dataDir, byCluster), await readHypotheses(dataDir)];
  const venueState = readJsonl<Record<string, any>>(join(dataDir, 'venue_state.jsonl.gz')).filter((r) => r.venue_id === BBQUSDC || String(r.venue_id).startsWith('dv-'));
  const oraclePaths = readJsonl<Record<string, any>>(join(dataDir, 'oracle_paths.jsonl.gz'));
  const exitCurves = readJsonl<Record<string, any>>(join(dataDir, 'exit_curves.jsonl')).filter((r) => r.event_id === 'EV-3');
  const e3m = JSON.parse(readFileSync(E3_MECHANISM_JSON, 'utf8')) as Record<string, any>;
  const files = ['replays.csv.gz', 'positions.csv', 'hypotheses.csv.gz', 'venue_state.jsonl.gz', 'oracle_paths.jsonl.gz', 'exit_curves.jsonl', 'MANIFEST.json'];
  const sources = [
    ...files.map((f) => ({ file: `data/${f}`, sha256: fileSha256(join(dataDir, f)) })),
    { file: 'analysis/e3-mechanism.json', sha256: fileSha256(E3_MECHANISM_JSON) },
    ...(['e4', 'e3', 'e1'] as const).map((e) => ({ file: `data/chain/${e}/provenance.json`, sha256: fileSha256(join(dataDir, 'chain', e, 'provenance.json')) })),
  ];
  return { manifest, positions, byKey, byCluster, rep, hyp, venueState, oraclePaths, exitCurves, e3m, sources };
}

// ---------------------------------------------------------------------------------------------------------------
// Claims: the owner's claim form (claim / how-why / evidence / what would refute it / scope)
// ---------------------------------------------------------------------------------------------------------------

export interface Filter { what: string; table: string; filter: string }
export interface Claim {
  id: string; section: string; title: string;
  claim: string; how_why: string; evidence: string; refute: string; scope: string;
  code_base: string;
  filters: Filter[];
  numbers: Record<string, NumRec>;
}
export const CLAIM_PARTS = ['claim', 'how_why', 'evidence', 'refute', 'scope'] as const;

function mkClaim(id: string, section: string, title: string, codeBase: string,
  build: (R: Reg) => Omit<Claim, 'id' | 'section' | 'title' | 'code_base' | 'numbers'> & { title?: string }): Claim {
  const R = new Reg(id);
  const b = build(R);
  for (const p of CLAIM_PARTS) if (!b[p] || b[p].trim().length < 20) throw new Error(`${id}: part ${p} is empty`);
  if (b.filters.length === 0) throw new Error(`${id}: no filter`);
  return { id, section, title: b.title ?? title, claim: b.claim, how_why: b.how_why, evidence: b.evidence, refute: b.refute, scope: b.scope, code_base: codeBase, filters: b.filters, numbers: R.nums };
}

/** Membrane rows of the page's base case: master `32056e97`, baseline, MR-CODE, 1x, back, TM-unbound, bound none / best. */
function memBase(I: Inputs, ev: string, oracle = 'incumbent'): Rep[] {
  return I.rep.base.filter((r) => r.event_id === ev && r.oracle_id === oracle && r.return_leg === 'master' && r.rate_scenario === 'MR-CODE' && r.bound !== 'worst');
}
const F_BASE = (ev: string, oracle = 'incumbent'): string =>
  `event_id = ${ev}, protocol = membrane, oracle_id = ${oracle}, return_leg = master, policy_scenario = baseline, rate_scenario = MR-CODE, size_line = 1x, fill_rule = back, tm_scenario = TM-unbound, bound ∈ {none, best}, infeasible = false`;

/** The 20 Morpho pairs liquidated on EV-4 with their positions and Liquidate logs. */
export interface E4Pair { key: string; market: string; borrower: string; L0: number; debt: number; equity: number; logs: number; repaid: number; incentive: number; seized: number; firstBlock: number; firstTs: number; pxFirst: number; hfAtFirst: number }
export function e4Pairs(I: Inputs): { pairs: E4Pair[]; px0: number; pxMin: number; pxMinBlock: number; loopers: PositionRec[]; logs: number; lif: number; seizedRatio: { min: number; max: number } } {
  const op = I.oraclePaths.filter((r) => r.event_id === 'EV-4' && r.oracle_id === 'incumbent').sort((a, b) => a.block - b.block);
  const px0 = op.find((r) => r.block === E4_CHAIN_ANCHORS.t0.block)!.price_usd as number;
  let pxMin = Infinity; let pxMinBlock = 0;
  for (const r of op) if (r.price_usd < pxMin) { pxMin = r.price_usd; pxMinBlock = r.block; }
  const inc = I.rep.incumbent.filter((r) => r.event_id === 'EV-4' && r.protocol === 'morpho' && r.bound === 'none');
  const loopers = inc.map((r) => I.byKey.get(r.member!)!);
  const liqRows = loadChainTable('e4', 'liquidations');
  const by = new Map<string, (typeof liqRows)[number][]>();
  for (const l of liqRows) { const k = `${l.market}:${l.borrower_hash}`; const a = by.get(k) ?? []; a.push(l); by.set(k, a); }
  const lif = liquidationIncentiveFactor(0.915);
  const ratios = liqRows.map((l) => l.seized_value_usd / l.repaid_usd);
  const pairs: E4Pair[] = [];
  for (const r of inc.filter((x) => x.n_calls > 0)) {
    const p = I.byKey.get(r.member!)!;
    const market = p.venue_id.includes('0x1e9d') ? 'usdc' : 'usdt';
    const ls = [...(by.get(`${market}:${p.wallet_hash}`) ?? [])].sort((a, b) => a.block - b.block || a.log_index - b.log_index);
    if (ls.length === 0) throw new Error(`e4Pairs: no Liquidate log for ${p.position_key}`);
    const f = ls[0]!;
    pairs.push({
      key: p.position_key, market, borrower: p.wallet_hash, L0: p.ltv, debt: p.size_usd, equity: p.size_usd / p.ltv - p.size_usd, logs: ls.length,
      repaid: sum(ls.map((l) => l.repaid_usd)), incentive: sum(ls.map((l) => l.incentive_usd)), seized: sum(ls.map((l) => l.seized_value_usd)),
      firstBlock: f.block, firstTs: f.ts, pxFirst: f.oracle_px, hfAtFirst: (p.lltv_or_lt * (f.oracle_px / px0)) / p.ltv,
    });
  }
  pairs.sort((a, b) => a.firstBlock - b.firstBlock || a.key.localeCompare(b.key));
  return { pairs, px0, pxMin, pxMinBlock, loopers, logs: liqRows.length, lif, seizedRatio: { min: Math.min(...ratios), max: Math.max(...ratios) } };
}

/** ΔSALR per (event | leg | rate | ov): each Membrane row minus its own loop's SALR (joined by member). */
export interface DeltaSet { deltas: number[]; gaps: number[]; rows: { member: string; salr: number; delta: number }[] }
export function deltaSalr(I: Inputs): Map<string, DeltaSet> & { incumbent: Map<string, number> } {
  const inc = new Map<string, number>();
  for (const r of I.rep.incumbent) {
    if (r.bound !== 'none' || r.salr_bps === null) continue;
    inc.set(`${r.event_id}|${r.member}`, r.salr_bps);
  }
  const out = new Map<string, DeltaSet>() as Map<string, DeltaSet> & { incumbent: Map<string, number> };
  out.incumbent = inc;
  for (const r of I.rep.salr) {
    if (r.salr_bps === null) continue;
    const i = inc.get(`${r.event_id}|${r.member}`);
    if (i === undefined) throw new Error(`deltaSalr: no incumbent SALR for ${r.event_id} ${r.member}`);
    const k = `${r.event_id}|${r.return_leg}|${r.rate_scenario}|${r.ov_scenario}`;
    const v = out.get(k) ?? { deltas: [], gaps: [], rows: [] };
    v.deltas.push(r.salr_bps - i);
    if (r.calm_gap_bps_yr !== null) v.gaps.push(r.calm_gap_bps_yr);
    v.rows.push({ member: r.member!, salr: r.salr_bps, delta: r.salr_bps - i });
    out.set(k, v);
  }
  return out;
}

export function e4Claims(I: Inputs): Claim[] {
  const out: Claim[] = [];
  const P = e4Pairs(I);
  const liqKeys = new Set(P.pairs.map((p) => p.key));
  const t0 = E4_CHAIN_ANCHORS.t0.ts;

  // ---- E4-1: the incumbent loss -------------------------------------------------------------------------------
  out.push(mkClaim('E4-1', 'e4', 'Morpho liquidated the 20 loops whose health factor the oracle dip took below 1, and its liquidation incentive took 2.6% of every repaid dollar', `incumbent: Morpho Blue (${MORPHO_BLUE_SOURCE}), observed on chain`, (R) => {
    const pairs = P.pairs;
    const repaid = sum(pairs.map((p) => p.repaid));
    const incentive = sum(pairs.map((p) => p.incentive));
    const full = pairs.filter((p) => p.repaid / p.debt >= 0.999);
    const hf0s = pairs.map((p) => 0.915 / p.L0);
    const shareEq = pairs.map((p) => p.incentive / p.equity);
    const fall = P.pxMin / P.px0 - 1;
    const fallFirst = pairs[0]!.pxFirst / P.px0 - 1;
    const lineL = 0.915 * (P.pxMin / P.px0);
    const crossed = P.loopers.filter((p) => p.ltv > lineL);
    const crossedLiq = crossed.filter((p) => liqKeys.has(p.position_key));
    const borrowers = new Set(pairs.map((p) => p.borrower)).size;
    // Timing: the first block at or after t0 where the pair's HF before interest (0.915 × p_b/p₀ / L₀; interest only
    // lowers it) is below 1, on the market oracle at every block (oracle_paths EV-4 incumbent), against its first Liquidate.
    const op = I.oraclePaths.filter((r) => r.event_id === 'EV-4' && r.oracle_id === 'incumbent' && r.block >= E4_CHAIN_ANCHORS.t0.block).sort((a, b) => a.block - b.block);
    const lag = pairs.map((p) => {
      const b = op.find((r) => (0.915 * (r.price_usd / P.px0)) / p.L0 < 1);
      if (!b) throw new Error(`E4-1: no oracle block puts ${p.key} below HF 1`);
      return { p, block: b.block, ts: b.ts as number, lag: p.firstBlock - b.block, lagS: p.firstTs - (b.ts as number) };
    });
    if (lag.some((x) => x.lag < 0)) throw new Error('E4-1: a pair was liquidated before its HF (before interest) fell below 1');
    const sameBlock = lag.filter((x) => x.lag === 0).length;
    const inversions: [E4Pair, E4Pair][] = [];
    for (const a of pairs) for (const b of pairs) if (0.915 / a.L0 > 0.915 / b.L0 && a.firstBlock < b.firstBlock) inversions.push([a, b]);
    const invGap = Math.max(0, ...inversions.map(([a, b]) => b.firstBlock - a.firstBlock));
    return {
      title: `Morpho liquidated the ${R.int('pairs_t', pairs.length, 'liquidated pairs')} loops whose health factor the oracle dip took below 1, and its incentive took ${R.pct('inc_share_t', incentive / repaid, 1, 'incentive / repaid')} of every repaid dollar`,
      claim: `On Aug 25, 2026 Morpho Blue liquidated ${R.int('pairs', pairs.length, 'replays: morpho EV-4 bound none, n_calls > 0')} borrower-market pairs (${R.int('borrowers', borrowers, 'distinct borrower_hash in data/chain/e4/liquidations')} borrowers), all PT-reUSD loops. ` +
        `Liquidators repaid ${R.usd('repaid', repaid, 'Σ liquidations.repaid_usd')} and took ${R.usd('incentive', incentive, 'Σ liquidations.incentive_usd')} of extra collateral as the liquidation incentive, ` +
        `${R.pct('inc_share', incentive / repaid, 3, 'incentive / repaid')} of every repaid dollar and a median ${R.pct('inc_eq_med', med(shareEq), 1, 'median over the 20 pairs of incentive / equity at t0')} of each liquidated loop's equity.`,
      how_why: `Morpho's \`liquidate\` (${MORPHO_BLUE_SOURCE} src/Morpho.sol:347-417) is open only on an unhealthy position (\`_isHealthy\`, :527-539: debt above collateral × oracle price × LLTV, that is HF < 1), ` +
        `has no close factor (a liquidator may repay the whole borrow in one call), and pays the liquidator repaid × LIF in collateral, with LIF = min(1.15, 1/(0.3·LLTV + 0.7)) = ${R.dec('lif', P.lif, 6, 'src/incumbents/morphoBlue.ts liquidationIncentiveFactor(0.915)')} at LLTV ${R.pct('lltv', 0.915, 1, 'data/chain/e4/morpho_markets lltv')} (:365-369). ` +
        `The market's oracle is min(900 s Pendle TWAP, 6%/yr linear discount) (spec §5 E4), so the 11 YT buys moved it within minutes: from ${R.dec('px0', P.px0, 6, 'oracle_paths EV-4 incumbent at t0')} at t0 it fell ${R.spct('fall_first', fallFirst, 2, 'oracle at the first Liquidate block / t0 − 1')} by the first liquidation and ${R.spct('fall_low', fall, 2, 'oracle low / t0 − 1')} at its low (block ${P.pxMinBlock.toLocaleString('en-US')}). ` +
        `A loop at LTV L₀ has HF₀ = 0.915/L₀ and becomes liquidatable once the oracle falls by 1 − 1/HF₀; the 20 started at HF ${R.dec('hf0_min', Math.min(...hf0s), 4, '0.915 / ltv over the 20')}–${R.dec('hf0_max', Math.max(...hf0s), 4, '0.915 / ltv over the 20')}, so a fall of at most ${R.pct('need_max', 1 - 1 / Math.max(...hf0s), 2, '1 − 1/HF₀ max')} liquidated them. ` +
        `A liquidated loop owed a median ${R.mult('d_over_e', med(pairs.map((p) => p.debt / p.equity)), 1, 'median debt / equity over the 20 pairs')} its equity, so an incentive of ${R.pct('inc_share2', incentive / repaid, 2, 'incentive / repaid')} of the debt is about a quarter of the equity.`,
      evidence: `\`data/chain/e4/liquidations\`: ${R.int('logs', P.logs, 'rows of data/chain/e4/liquidations')} Liquidate logs, seized value / repaid = ${R.dec('ratio_min', P.seizedRatio.min, 6, 'min over the logs')}–${R.dec('ratio_max', P.seizedRatio.max, 6, 'max over the logs')} on every log (the LIF). ` +
        `Timing, on the market oracle at every block from t0 (HF before interest = 0.915 × price/price₀ / L₀; the minutes of interest only lower it): ` +
        `${R.int('lag0', sameBlock, 'pairs whose first Liquidate block is the first block with HF (before interest) < 1')} of the ${R.int('lag_n', pairs.length, 'liquidated pairs')} were liquidated in the block their HF first fell below 1, the other ${R.int('lag_late', pairs.length - sameBlock, 'pairs liquidated later')} within 1–${R.int('lag_max', Math.max(...lag.map((x) => x.lag)), 'max first-Liquidate block − first HF < 1 block')} blocks (≤ ${R.int('lag_max_s', Math.max(...lag.map((x) => x.lagS)), 'max lag in seconds')} s); none before. HF at the first Liquidate block is at most ${R.dec('hf_at_liq_max', Math.max(...pairs.map((p) => p.hfAtFirst)), 7, 'max over the 20')}. ` +
        `They were taken in near order of starting HF (the first, HF₀ ${R.dec('first_hf0', 0.915 / pairs[0]!.L0, 4, 'first pair')}, at ${hhmmss(pairs[0]!.firstTs)}; the last, HF₀ ${R.dec('last_hf0', 0.915 / pairs[pairs.length - 1]!.L0, 4, 'last pair')}, at ${hhmmss(pairs[pairs.length - 1]!.firstTs)}), with ${R.int('inversions', inversions.length, 'pairs liquidated before a pair with a lower HF₀')} inversions, at most ${R.int('inv_gap', invGap, 'max block gap of an inversion')} block apart: ` +
        `${inversions.map(([a, b], i) => `HF₀ ${R.dec(`inv${i}_a`, 0.915 / a.L0, 7, 'earlier pair HF₀')} at block ${a.firstBlock.toLocaleString('en-US')} before HF₀ ${R.dec(`inv${i}_b`, 0.915 / b.L0, 7, 'later pair HF₀')} at ${b.firstBlock.toLocaleString('en-US')}`).join('; ')}. ` +
        `${R.int('full', full.length, 'pairs with repaid ≥ 99.9% of t0 debt')} of the 20 were closed in full (repaid ≥ 99.9% of the t0 debt). ` +
        `Of the ${R.int('loopers', P.loopers.length, 'EV-4 morpho incumbent rows')} loopers, ${R.int('crossed', crossed.length, 'loopers with ltv > 0.915 × low / t0')} started above the LTV the oracle low reaches the line from (${R.dec('line_l', lineL, 4, '0.915 × low/t0')}), and ${R.int('crossed_liq', crossedLiq.length, 'of those, liquidated')} of them were liquidated.`,
      refute: `A Liquidate log whose seized value differs from repaid × ${P.lif.toFixed(6)}; a liquidated pair whose HF at its first Liquidate block, at that block's oracle price, is 1 or more; a pair whose first Liquidate block comes before the first block its HF (before interest) fell below 1, or more than the stated number of blocks after it (re-run: oracle_paths EV-4 incumbent, block by block from t0, against data/chain/e4/liquidations); or a looper above LTV ${lineL.toFixed(4)} at t0 that kept its position through the oracle low without repaying.`,
      scope: 'The incentive is a transfer from the borrower to the liquidator, not a protocol loss (bad debt was $0). It is the loss on the liquidation itself; the liquidated loops\' SALR (E4-9) also carries the PT price move on about 10 times their equity. The event is a scenario, not a probability.',
      filters: [
        { what: 'the 20 liquidated pairs', table: 'data/replays.csv.gz', filter: 'protocol = morpho, event_id = EV-4, bound = none, n_calls > 0' },
        { what: 'the Liquidate logs', table: 'data/chain/e4/liquidations', filter: 'all rows (blocks 25,829,868–25,829,936)' },
        { what: 'the oracle path', table: 'data/oracle_paths.jsonl.gz', filter: 'event_id = EV-4, oracle_id = incumbent' },
      ],
    };
  }));
  // ---- E4-2: the counterparts cure on the market oracle ----------------------------------------------------------
  const base4 = memBase(I, 'EV-4').filter((r) => !r.infeasible);
  const calls4 = base4.filter((r) => r.n_calls > 0);
  out.push(mkClaim('E4-2', 'e4', 'On the market\'s own oracle every Membrane counterpart that breached was cured by recall alone, with $0 of collateral sold', CB_MASTER, (R) => {
    const anyLeg = I.rep.base.filter((r) => r.event_id === 'EV-4' && r.bound !== 'worst' && !r.infeasible && r.n_calls > 0);
    const lines = new Map<string, { feas: Set<string>; br: Set<string>; cur: Set<string>; inf: Set<string> }>();
    for (const r of memBase(I, 'EV-4')) {
      if (!liqKeys.has(r.member!)) continue;
      const k = `${r.window_class} ${r.m_value} ${r.ltv_map}`;
      const v = lines.get(k) ?? { feas: new Set(), br: new Set(), cur: new Set(), inf: new Set() };
      if (r.infeasible) v.inf.add(r.member!); else { v.feas.add(r.member!); if (r.n_calls > 0) { v.br.add(r.member!); if (r.cured) v.cur.add(r.member!); } }
      lines.set(k, v);
    }
    const sb = [...lines].filter(([k]) => k.endsWith('same_buffer'));
    const sbFull = sb.filter(([, v]) => v.br.size === v.feas.size && v.cur.size === v.br.size && v.feas.size === P.pairs.length);
    const sbPart = sb.filter(([, v]) => !(v.br.size === v.feas.size && v.feas.size === P.pairs.length));
    const sl = [...lines].filter(([k]) => k.endsWith('same_ltv'));
    const slFeasible = sl.filter(([, v]) => v.feas.size > 0);
    // Same-buffer lines where all 20 liquidated loops' counterparts breach, and the lines where only some do (M = 0.40).
    const mOf = (k: string): number => Number(k.split(' ')[1]);
    const fullMin = Math.min(...sbFull.map(([k]) => mOf(k)));
    if (sbPart.some(([k]) => mOf(k) >= fullMin)) throw new Error('E4-2: a partial same-buffer line lies at or above the lowest full line');
    if (sb.some(([, v]) => v.cur.size !== v.br.size)) throw new Error('E4-2: a breached liquidated counterpart did not cure');
    const curedAll = calls4.every((r) => r.cured === true && r.exposed_usd === 0);
    if (!curedAll) throw new Error('E4-2: a base call-replay did not cure');
    const members = new Set(calls4.map((r) => r.member)).size;
    const rec = calls4.map((r) => r.recalled_usd / r.size_usd);
    return {
      title: `On the market's own oracle every Membrane counterpart that breached was cured by recall alone, with ${R.usd('x_t', sum(calls4.map((r) => r.exposed_usd)), 'Σ exposed_usd')} of collateral sold`,
      claim: `On the PT market's own oracle (${CB_MASTER}, baseline, MR-CODE, 1x, back), ${R.int('calls', calls4.length, 'base call-replays')} of ${R.int('calls_d', calls4.length, 'base call-replays')} Membrane call-replays ` +
        `(the counterparts of ${R.int('members', members, 'distinct breached members')} of the ${R.int('loopers149', P.loopers.length, 'EV-4 loopers')} loopers, breached in at least one class line) were cured by recall alone: ${R.usd('x', sum(calls4.map((r) => r.exposed_usd)), 'Σ exposed_usd')} of collateral sold. ` +
        `Each cure still paid the keeper and protocol fee from collateral (median ${R.usd('fees_med', med(calls4.map(collFees)), 'median keeper + stipend + protocol fee')} per call) and the master Transmuter fee on the recall conversion (median ${R.usd('tm_med', med(calls4.map((r) => r.transmuter_fee_usd)), 'median transmuter_fee_usd')}), ` +
        `and it de-levered the position rather than restoring it: landing LTV median ${R.dec('landing', med(calls4.map((r) => r.landing_ltv!)), 4, 'median landing_ltv')}. ` +
        `The counterparts of the ${R.int('liq20', P.pairs.length, 'Morpho-liquidated pairs')} loops Morpho liquidated breach in every same-buffer line at M ≥ ${R.dec('full_m_min', fullMin, 2, 'lowest M of the same-buffer lines where all 20 breach')}` +
        (sbPart.length ? ` (${sbPart.map(([k, v]) => `${R.int(`sbc_${k}_br`, v.br.size, `breached, ${k}`)} of ${R.int(`sbc_${k}_f`, v.feas.size, `feasible, ${k}`)} at M = ${R.dec(`sbc_${k}_m`, mOf(k), 2, `M of ${k}`)}`).join('; ')})` : '') +
        ', and every breached counterpart cures.',
      how_why: 'A keeper call runs the recall before any sale (LiquidationEngine Step 1.5): it asks every `CuratorVault` in `deployedTo[]` for up to the whole debt (LiquidationEngine.sol:1314-1320, 1451-1454; spec §3.2), and when the post-recall LTV is at or below M the recall-only lane commits, clears any timer, ' +
        'sells nothing and pays the keeper from collateral (LiquidationEngine.sol:1603-1657). The delayed class takes the same lane on its first call when the recall cures, so no 8 h timer is armed (:1111-1131). ' +
        `Here the recall delivered ${R.pct('rec_d', med(rec), 2, 'median recalled_usd / size_usd')} of the debt (E4-3), against an R_cure of at most ${R.pct('rcure_max', Math.max(...calls4.map((r) => r.r_cure_usd! / r.size_usd)), 2, 'max r_cure_usd / size_usd')} of it (E4-5).`,
      evidence: `Every base call-replay has n_calls = 1, cured = true and exposed_usd = 0. For the ${P.pairs.length} Morpho-liquidated loops (joined by replay_id): ` +
        sbFull.map(([k, v]) => `${k.replace(' same_buffer', '')}: ${R.int(`sb_${k}_br`, v.br.size, `liquidated members that breach, ${k}`)} of ${R.int(`sb_${k}_f`, v.feas.size, `feasible liquidated members, ${k}`)} breach and ${R.int(`sb_${k}_c`, v.cur.size, `liquidated members cured, ${k}`)} cure`).join('; ') +
        (sbPart.length ? `; ${sbPart.map(([k, v]) => `${k.replace(' same_buffer', '')}: ${R.int(`sbp_${k}_br`, v.br.size, `breached, ${k}`)} of ${R.int(`sbp_${k}_f`, v.feas.size, `feasible, ${k}`)} breach (at M = 0.40 the same price fall moves LTV by under half as many points) and all ${R.int(`sbp_${k}_c`, v.cur.size, `cured, ${k}`)} cure`).join('; ')}` : '') +
        ` (same_buffer). Under same_ltv the counterpart copies the loop's LTV, 0.89–0.91, which is above M at 0.86, 0.88 and 0.40 (infeasible: no Membrane position) and below the 0.96 line by more than the dip; at delayed_w04 0.90 ` +
        slFeasible.filter(([k]) => k.includes('0.9 ')).map(([k, v]) => `${R.int('sl90_f', v.feas.size, `feasible liquidated members, ${k}`)} of the 20 are feasible and ${R.int('sl90_c', v.cur.size, `cured, ${k}`)} cure`).join('') + '. ' +
        `Over every oracle, class and both legs (${CB_MASTER} and ${CB_CARRY}), ${R.int('all_c', anyLeg.filter((r) => r.cured).length, 'EV-4 base call-replays cured, every oracle, both legs')} of ${R.int('all_n', anyLeg.length, 'EV-4 base call-replays, every oracle, both legs')} EV-4 call-replays cure on the base side.`,
      refute: 'A base call-replay with cured = false or exposed_usd > 0; or one whose recalled_usd is below its r_cure_usd (the lane would then sell).',
      scope: 'One counterpart per vault (the 1x line); 10 positions in one vault lose cures (E4-8). The counterpart posts the loop\'s equity as collateral (spec §11 step 3), so it is about 1/(1 − L) times smaller than the loop. It does not show the venue frozen (the worst side, E4-6). A cure de-levers the position to about 5% LTV; to keep the carry the borrower must borrow and deploy again. ' + RULING_E,
      filters: [
        { what: 'base call-replays', table: 'data/replays.csv.gz', filter: `${F_BASE('EV-4')}, n_calls > 0` },
        { what: 'every oracle and leg', table: 'data/replays.csv.gz', filter: 'event_id = EV-4, protocol = membrane, policy_scenario = baseline, size_line = 1x, fill_rule = back, tm_scenario = TM-unbound, (rate_scenario = MR-CODE or (MR-CARRY and ov0)), bound ∈ {none, best}, infeasible = false, n_calls > 0' },
        { what: 'member join', table: 'data/positions.csv', filter: 'replay_id = r- + sha256(cell_key|position_key|k_first_s|k_exp_s)[0:20]; the liquidated set is E4-1\'s 20 incumbent rows' },
      ],
    };
  }));

  // ---- E4-3: where the recalled money came from --------------------------------------------------------------------
  const worstAll = I.rep.base.filter((r) => (r.event_id === 'EV-4' || r.event_id === 'EV-4s') && r.bound === 'worst' && !r.infeasible && r.n_calls > 0);
  const ratio = (r: Rep): number => (r.recalled_usd + r.transmuter_fee_usd) / r.size_usd;
  out.push(mkClaim('E4-3', 'e4', 'Each cure was paid 2.5% of P from the DeploymentVault\'s idle USDC and 92.5% of P from bbqUSDC; nothing came from a CuratorVault buffer', CB_MASTER, (R) => {
    const rs = calls4.map(ratio);
    const dv = I.venueState.find((r) => r.venue_id === `dv-${BBQUSDC}`)!;
    const idleShare = dv.usdc_idle / dv.supply;
    const cdtShare = dv.cdt_buffer / dv.supply;
    const buf = worstAll.filter((r) => Math.abs(ratio(r) - idleShare) < 1e-9);
    const full = worstAll.filter((r) => Math.abs(ratio(r) - (1 - PROBE_HAIRCUT)) < 1e-9);
    const zero = worstAll.filter((r) => r.recalled_usd === 0);
    const tm = calls4.map((r) => r.transmuter_fee_usd / (r.recalled_usd + r.transmuter_fee_usd));
    return {
      title: `Each cure was paid ${R.pct('idle_t', idleShare, 1, 'idle share')} of P from the DeploymentVault's idle USDC and ${R.pct('venue_t', 1 - PROBE_HAIRCUT - idleShare, 1, '0.95 − idle')} of P from bbqUSDC; nothing came from a CuratorVault buffer`,
      claim: `On every base call the recall converted exactly ${R.pct('ask', 1 - PROBE_HAIRCUT, 0, '1 − PROBE_HAIRCUT')} of the deployed principal P (= the debt on a 1x line): ${R.pct('idle', idleShare, 1, 'venue_state dv row usdc_idle / supply')} of P from the DeploymentVault's idle USDC and ${R.pct('venue', 1 - PROBE_HAIRCUT - idleShare, 1, '0.95 − idle share')} of P withdrawn from bbqUSDC, ` +
        `the external venue. The \`CuratorVault\` held no buffer of its own (variant b0), and no DV CDT was stranded. Master then paid ${R.pct('tm', med(tm), 2, 'median transmuter_fee_usd / converted')} Transmuter fee on the conversion, so ${R.pct('e', med(calls4.map((r) => r.recalled_usd / r.size_usd)), 2, 'median recalled / D')} of the debt was written off.`,
      how_why: 'The vault chain is the synthetic `CuratorVault`, its DeploymentVault, then bbqUSDC (spec §6.1). The engine asks for up to the whole debt; the vault probe caps it at depositPrincipal and at ' +
        `${R.pct('haircut', 1 - PROBE_HAIRCUT, 0, '1 − PROBE_HAIRCUT')} of what the vault can gather (\`retrievableCdt\`, CuratorVault.sol:1546-1551, the fixed ${R.pct('probe', PROBE_HAIRCUT, 0, 'PROBE_HAIRCUT = MAX_USAGE_FEE')} haircut of B15). ` +
        `The DV pays its idle USDC first, then its venue, then its CDT buffer (DeploymentVaultBase._payout :729-756); at init it keeps a ${R.pct('buf', DV_BUFFER_BPS / 1e4, 0, 'DV_BUFFER_BPS')} buffer, half pre-converted to CDT (DeploymentVaultBase.sol:254-255). ` +
        `Master converts the gathered USDC through the public Transmuter path at the ${R.pct('usage', TM_USAGE_FEE_DEPLOY, 0, 'TM_USAGE_FEE_DEPLOY')} usage fee (${R.pct('usage_lo', TM_USAGE_FEE_DEPLOY, 0, 'TM_USAGE_FEE_DEPLOY')}–${R.pct('usage_hi', MAX_USAGE_FEE, 0, 'MAX_USAGE_FEE')} by utilization, Transmuter.sol:2385-2405); carry charges 0 there. ` +
        'On both code bases each DV also pays the public fee when it pre-converts half its buffer (`rebalanceBuffer`, DeploymentVaultBase.sol:711), a cost to the DV\'s depositors that these rows do not charge.',
      evidence: `(recalled_usd + transmuter_fee_usd) / size_usd lies between ${R.dec('r_min', Math.min(...rs), 9, 'min over base calls')} and ${R.dec('r_max', Math.max(...rs), 9, 'max over base calls')} (9 decimals) on all ${R.int('n', calls4.length, 'base calls')} base call-replays, and cdt_stranded_usd = 0 on all. ` +
        `The DV reference row (\`venue_state\`, venue_id \`dv-${BBQUSDC}\`) holds ${R.usd('dv_idle', dv.usdc_idle, 'venue_state usdc_idle')} idle USDC and ${R.usd('dv_cdt', dv.cdt_buffer, 'venue_state cdt_buffer')} CDT per ${R.usd('dv_supply', dv.supply, 'venue_state supply')} of principal (${R.pct('cdt_share', cdtShare, 1, 'cdt_buffer / supply')} each). ` +
        `The worst-side twins isolate the venue's part: when bbqUSDC pays nothing (after t0 + 600 blocks), ${R.int('buf_n', buf.length, 'worst-side calls with converted / D = idle share')} of the ${R.int('worst_n', worstAll.length, 'EV-4 and EV-4s worst-side calls, both legs')} worst-side call-replays convert exactly ${R.pct('idle2', idleShare, 1, 'idle share')} of D (the DV idle alone), ` +
        `${R.int('full_n', full.length, 'worst-side calls with converted / D = 0.95')} still convert ${R.pct('ask2', 1 - PROBE_HAIRCUT, 0, '0.95')} (their call came before t0 + 600) and ${R.int('zero_n', zero.length, 'worst-side calls with recalled 0')} recall nothing (E4-6). The difference, ${R.pct('venue2', 1 - PROBE_HAIRCUT - idleShare, 1, '0.95 − idle')} of P, is what bbqUSDC paid.`,
      refute: 'A base call-replay whose converted share of the debt differs from 0.95 by more than 1e-9 (the venue or the buffer then paid a different amount); or a worst-side buffer-only call that converts more than the DV idle share.',
      scope: 'The DV layout is the spec §6.1 synthetic vault (bufferBps 500, half CDT), not an observed vault; a real DV may hold a different buffer. The per-call split follows from the row identity and the reference row; the calls were not re-run leg by leg here.',
      filters: [
        { what: 'base calls', table: 'data/replays.csv.gz', filter: `${F_BASE('EV-4')}, n_calls > 0` },
        { what: 'the DV layout', table: 'data/venue_state.jsonl.gz', filter: `venue_id = dv-${BBQUSDC}` },
        { what: 'worst-side twins', table: 'data/replays.csv.gz', filter: 'event_id ∈ {EV-4, EV-4s}, protocol = membrane, policy_scenario = baseline, size_line = 1x, fill_rule = back, tm_scenario = TM-unbound, (MR-CODE or MR-CARRY ov0), bound = worst, infeasible = false, n_calls > 0' },
      ],
    };
  }));

  // ---- E4-4: why bbqUSDC never bound ---------------------------------------------------------------------------------
  out.push(mkClaim('E4-4', 'e4', 'bbqUSDC never limited a recall: its withdraw queue held at least $9.89M at every block, and the largest single ask was $1.22M', CB_MASTER, (R) => {
    const walk = I.venueState.filter((r) => r.venue_id === BBQUSDC).sort((a, b) => a.block - b.block);
    const wMin = Math.min(...walk.map((r) => r.available_liq));
    const wMax = Math.max(...walk.map((r) => r.available_liq));
    const all1x = [...I.rep.base, ...I.rep.e4Variants].filter((r) => (r.event_id === 'EV-4' || r.event_id === 'EV-4s') && r.size_line === '1x');
    const maxAsk = Math.max(...all1x.map((r) => r.recalled_usd + r.transmuter_fee_usd));
    const lineSum = new Map<string, number>();
    for (const r of calls4) if (r.k_first_s === '12') { const k = `${r.window_class} ${r.m_value} ${r.ltv_map}`; lineSum.set(k, (lineSum.get(k) ?? 0) + r.recalled_usd + r.transmuter_fee_usd); }
    const [maxLine, maxLineSum] = [...lineSum].sort((a, b) => b[1] - a[1])[0]!;
    const callT = calls4.map((r) => r.t_breach_ts! + Number(r.k_first_s) - t0);
    const exitBlock = 25_830_298;
    const sup = loadChainTable('e4', 'market_suppliers_t0').filter((x) => x.market === 'usdc');
    const v2Share = sum(sup.filter((x) => x.kind === 'vault_v2_adapter').map((x) => x.supply_assets)) / sum(sup.map((x) => x.supply_assets));
    const exitRow = walk.find((r) => r.block === exitBlock)!;
    const preRow = walk.find((r) => r.block === exitBlock - 1)!;
    const variants = I.rep.e4Variants.filter((r) => r.size_line === '1x' && r.bound !== 'worst' && !r.infeasible && r.n_calls > 0);
    const title = `bbqUSDC never limited a recall: its withdraw queue held at least ${R.usd('w_min_t', wMin, 'min walk')} at every block, and the largest single ask was ${R.usd('max_ask_t', maxAsk, 'max ask')}`;
    const vText = ['front', 'prorata'].map((fr) => { const v = variants.filter((r) => r.fill_rule === fr && r.tm_scenario === 'TM-unbound'); return `fill ${fr} ${R.int(`f_${fr}_c`, v.filter((r) => r.cured).length, `cured, fill ${fr}`)} of ${R.int(`f_${fr}_n`, v.length, `calls, fill ${fr}`)}`; })
      .concat(['TM-launch-1', 'TM-launch-10'].map((tm) => { const v = variants.filter((r) => r.tm_scenario === tm && r.fill_rule === 'back'); return `${tm} ${R.int(`t_${tm}_c`, v.filter((r) => r.cured).length, `cured, ${tm}`)} of ${R.int(`t_${tm}_n`, v.length, `calls, ${tm}`)}`; }));
    return {
      title,
      claim: `The DeploymentVault's withdrawals from bbqUSDC were never cut short on EV-4: bbqUSDC's withdraw queue held ${R.usd('w_min', wMin, 'min venue_state available_liq')}–${R.usd('w_max', wMax, 'max venue_state available_liq')} at every block from t0 − 300 to t0 + 600, ` +
        `while the largest single 1x recall in any E4 replay converted ${R.usd('max_ask', maxAsk, 'max recalled + transmuter fee over E4 1x rows')} and the sum over every breached counterpart of one class line was at most ${R.usd('line_sum', maxLineSum, 'max over lines of Σ asks, k_first 12 s')}. So the fill rule and the Transmuter scenario change nothing at 1x.`,
      how_why: 'A DeploymentVault over an ERC-4626 vault withdraws through that vault (`DeploymentVault4626`, `maxWithdraw`, spec §3.3 table); a MetaMorpho vault serves a withdrawal by walking its whole withdraw queue (idle and 23 markets), not only the PT-reUSD market. ' +
        'Spec §6.3 fills a request r at min(r, Λ_start) (front), min(r, V·r/(r + Q)) (pro rata) or min(r, Λ_end) (back); whenever r is below Λ all three return r. ' +
        `bbqUSDC's own exit from the E4 USDC market at block ${exitBlock.toLocaleString('en-US')} (06:03:59Z) moved its walk by under a dollar, because the walk counts liquidity in the other markets of its queue.`,
      evidence: `\`venue_state\` holds ${R.int('walk_n', walk.length, 'bbqUSDC walk rows')} walk rows, one per block ${walk[0]!.block.toLocaleString('en-US')}–${walk[walk.length - 1]!.block.toLocaleString('en-US')}; at block ${(exitBlock - 1).toLocaleString('en-US')} it held ${R.usdc('w_pre', preRow.available_liq, 'venue_state at exit − 1')} and at ${exitBlock.toLocaleString('en-US')} ${R.usdc('w_exit', exitRow.available_liq, 'venue_state at exit')}. ` +
        `Every EV-4 base call falls t0 + ${R.int('call_min', Math.min(...callT), 'min t_breach + k_first − t0 (s)')} s … t0 + ${R.int('call_max', Math.max(...callT), 'max t_breach + k_first − t0 (s)')} s (breach time + k_first), inside the pulled walk, whose last row is t0 + ${R.int('walk_end', walk[walk.length - 1]!.ts - t0, 'last walk row ts − t0 (s)')} s. The largest line sum is ${maxLine}. ` +
        `At 1x the other bounds give the same cures: ${vText.join('; ')} (back: ${calls4.length} of ${calls4.length}).`,
      refute: 'A block from t0 − 300 to t0 + 600 where the walk held less than a class line\'s summed ask; or an EV-4 call outside the pulled blocks; or a fill-rule or Transmuter cell whose cure count differs from back.',
      scope: `The walk is at stored market totals (not accrued; label walk_accrual_basis). After t0 + 600 blocks the walk is not pulled: EV-4s calls read the held walk (best side) or zero (worst side, E4-6). Vault V2 adapters (${R.pct('v2', v2Share, 0, 'data/chain/e4/market_suppliers_t0: vault_v2_adapter supply / USDC market supply')} of the USDC market's supply) are not reachable by a DV (B2). Every 1x line is replayed alone against the full walk; the line sums show that adding them up would still fit.`,
      filters: [
        { what: 'bbqUSDC queue walk', table: 'data/venue_state.jsonl.gz', filter: `venue_id = ${BBQUSDC}` },
        { what: 'asks', table: 'data/replays.csv.gz', filter: `${F_BASE('EV-4')}, n_calls > 0 (line sums: k_first_s = 12)` },
        { what: 'other bounds', table: 'data/replays.csv.gz', filter: 'event_id = EV-4, oracle_id = incumbent, return_leg = master, rate_scenario = MR-CODE, policy_scenario = baseline, size_line = 1x, (fill_rule ≠ back or tm_scenario ≠ TM-unbound), bound ≠ worst, n_calls > 0' },
      ],
    };
  }));

  // ---- E4-5: why the dip was small enough ------------------------------------------------------------------------------
  out.push(mkClaim('E4-5', 'e4', 'The dip was small enough that the DeploymentVault\'s idle USDC alone would have cured every base call of a position above about $770 of debt', CB_MASTER, (R) => {
    const rc = calls4.map((r) => r.r_cure_usd! / r.size_usd);
    const lcall = calls4.map((r) => r.size_usd / (r.size_usd - r.r_cure_usd!));
    const idleNet = (DV_BUFFER_BPS / 1e4) * (1 - DV_BUFFER_CDT_SHARE) * (1 - TM_USAGE_FEE_DEPLOY);
    const thrM = 1 / (1 - idleNet);
    const thrC = 1 / (1 - (DV_BUFFER_BPS / 1e4) * (1 - DV_BUFFER_CDT_SHARE));
    const w4 = worstAll.filter((r) => r.event_id === 'EV-4');
    const bufCured = w4.filter((r) => r.cured && Math.abs(ratio(r) - 0.025) < 1e-9);
    const allBufCured = worstAll.filter((r) => r.cured && Math.abs(ratio(r) - 0.025) < 1e-9);
    const lc = (r: Rep): number => (r.m_value! * r.size_usd) / (r.size_usd - r.r_cure_usd!);
    const eIdle = (r: Rep): number => idleNet * r.size_usd;
    const bufWouldRevert = calls4.filter((r) => STIPEND_REF_USD + LIQ_FEE_DEPLOY * eIdle(r) > eIdle(r) / lc(r));
    const bufMaster = allBufCured.filter((r) => r.return_leg === 'master');
    const bufCarry = allBufCured.filter((r) => r.return_leg === 'carry');
    const fallLow = 1 - P.pxMin / P.px0;
    const dStar = (m: number): number => STIPEND_REF_USD / (idleNet * (1 / m - LIQ_FEE_DEPLOY));
    return {
      title: `The dip was small enough that the DeploymentVault's idle USDC covered R_cure on every base call: the cure needed at most ${R.pct('rc_max_t', Math.max(...rc), 2, 'max r_cure / D')} of the debt`,
      claim: `On every EV-4 base call the cure needed at most ${R.pct('rc_max', Math.max(...rc), 2, 'max r_cure / D')} of the debt (median ${R.pct('rc_med', med(rc), 3, 'median r_cure / D')}), less than the ${R.pct('idle_net', idleNet, 3, '2.5% × (1 − 1%)')} the DeploymentVault's idle USDC delivers net of the master Transmuter fee. ` +
        `With bbqUSDC frozen, a buffer-only recall would still have cured ${R.int('buf_ok', calls4.length - bufWouldRevert.length, 'base calls where the stipend bound holds')} of the ${R.int('n_t', calls4.length, 'base calls')} base call-replays; the other ${R.int('buf_rev', bufWouldRevert.length, 'base calls where the stipend inequality predicts a revert')}, all under ${R.usd('buf_rev_dmax', Math.max(...bufWouldRevert.map((r) => r.size_usd)), 'max D among them')} of debt, would trip the monotone check on the stipend (E4-6). ` +
        'So for all but the smallest positions the cures did not depend on bbqUSDC\'s depth: bbqUSDC decided how far each position de-levered and how large the fees were.',
      how_why: `R_cure = D − M·C at the call (LiquidationEngine.sol:1623). Since L_call = D/C, R_cure/D = 1 − M/L_call, and the DV idle USDC alone cures when L_call ≤ M / (1 − ${idleNet.toFixed(5)}) = ${R.dec('thr_m', thrM, 4, '1/(1 − idle net)')}·M on master (${R.dec('thr_c', thrC, 4, '1/(1 − 2.5%)')}·M on carry, no fee). ` +
        `Every feasible counterpart starts at or below M, and the market oracle fell at most ${R.pct('fall_low', fallLow, 2, '1 − oracle low / t0 (E4-1)')} below t0 (E4-1); a same-LTV counterpart at 0.87 needed a fall of ${R.pct('fall_087', 1 - 0.87 / 0.88, 2, '1 − 0.87/0.88')} of that ${R.pct('fall_low2', fallLow, 2, '1 − oracle low / t0')} just to reach M = 0.88, so the overshoot past M was small when the keeper called (L_call/M ≤ ${R.dec('l_max_how', Math.max(...lcall), 4, 'max L_call/M over base calls')}).`,
      evidence: `L_call/M = D/(D − R_cure) over the ${R.int('n', calls4.length, 'base calls')} base calls: median ${R.dec('l_med', med(lcall), 5, 'median')}, largest ${R.dec('l_max', Math.max(...lcall), 4, 'max')}, below ${thrM.toFixed(4)}. ` +
        `The worst side tests it directly: with bbqUSDC paying nothing, ${R.int('bc4', bufCured.length, 'EV-4 worst-side calls cured on the buffer alone')} EV-4 call-replays (${R.int('bc_all', allBufCured.length, 'EV-4 and EV-4s worst-side buffer-only cures')} with EV-4s) cure on the DV idle USDC alone, every one with debt of at least ${R.usd('bc_dmin', Math.min(...allBufCured.map((r) => r.size_usd)), 'min size_usd of buffer-only cures')}; ` +
        `they land at LTV median ${R.dec('bc_land', med(allBufCured.map((r) => r.landing_ltv!)), 4, 'median landing_ltv of buffer-only cures')} instead of ${R.dec('base_land', med(calls4.map((r) => r.landing_ltv!)), 4, 'median landing_ltv base')}, and pay a master Transmuter fee median ${R.usdc('bc_tm', med(bufMaster.map((r) => r.transmuter_fee_usd)), 'median transmuter_fee_usd of master buffer-only cures')} (the ${R.int('bc_master', bufMaster.length, 'master buffer-only cures')} master rows; the ${R.int('bc_carry', bufCarry.length, 'carry buffer-only cures')} carry rows pay $0 there) instead of the master base median ${R.usdc('base_tm', med(calls4.map((r) => r.transmuter_fee_usd)), 'median transmuter_fee_usd base')}. The ${R.int('pred_n', calls4.length, 'base calls')}-call split above is a prediction from the stipend inequality of E4-6, which matches every worst-side row; the base calls were not re-run with bbqUSDC frozen.`,
      refute: `A base call with R_cure/D above ${(idleNet * 100).toFixed(3)}% (it would then need bbqUSDC to cure); or a worst-side buffer-only call whose stipend inequality ($${STIPEND_REF_USD} + 1% × E > E/L_call, E = the DV idle net of the fee) predicts a cure but that reverts, or predicts a revert but that cures (the per-row bound of E4-6, not a fixed dollar threshold).`,
      scope: `It holds for this dip and these starting LTVs. A deeper or longer fall pushes L_call past the threshold, and then the cure needs the external venue: E3 could not test that either (analysis/e3-mechanism.md C12). A buffer-only recall cannot pay the ${R.usd('stip', STIPEND_REF_USD, 'STIPEND_REF_USD')} stipend below about $20 / (2.475% × (1/L_call − 1%)) of debt, which depends on the line: about ${R.usd('dstar_40', dStar(0.4), '20 / (0.02475 × (1/0.40 − 0.01))')} at M = 0.40 and ${R.usd('dstar_96', dStar(0.96), '20 / (0.02475 × (1/0.96 − 0.01))')} at M = 0.96 (E4-6).`,
      filters: [
        { what: 'base calls', table: 'data/replays.csv.gz', filter: `${F_BASE('EV-4')}, n_calls > 0` },
        { what: 'buffer-only cures', table: 'data/replays.csv.gz', filter: 'the E4-3 worst-side filter, cured = true, (recalled_usd + transmuter_fee_usd)/size_usd = 0.025' },
      ],
    };
  }));

  // ---- E4-6: the worst venue side ----------------------------------------------------------------------------------
  out.push(mkClaim('E4-6', 'e4', 'When bbqUSDC pays nothing, cures fail on two mechanisms: the $20 stipend outweighs a buffer-only recall on small positions, and a second breach finds only uncreditable CDT', `${CB_MASTER}; carry rows: ${CB_CARRY}`, (R) => {
    const wf = (ev: string) => worstAll.filter((r) => r.event_id === ev);
    const failA = worstAll.filter((r) => !r.cured && r.raised_ltv_revert && r.exposed_usd === 0);
    const failB = worstAll.filter((r) => !r.cured && !r.raised_ltv_revert && r.exposed_usd > 0);
    const rest = worstAll.filter((r) => !r.cured).length - failA.length - failB.length;
    if (rest !== 0) throw new Error(`E4-6: ${rest} worst-side failures fit neither mechanism`);
    const idleOf = (r: Rep): number => 0.025 * r.size_usd * (r.return_leg === 'master' ? 1 - TM_USAGE_FEE_DEPLOY : 1);
    const lcallOf = (r: Rep): number => (r.m_value! * r.size_usd) / (r.size_usd - r.r_cure_usd!);
    const predictedRevert = (r: Rep): boolean => STIPEND_REF_USD + LIQ_FEE_DEPLOY * idleOf(r) > idleOf(r) / lcallOf(r);
    const aPred = failA.filter(predictedRevert).length;
    const bufCured = worstAll.filter((r) => r.cured && Math.abs(ratio(r) - 0.025) < 1e-9);
    const bufOk = bufCured.filter((r) => collFees(r) < r.recalled_usd / lcallOf(r)).length;
    const bufPredRevert = bufCured.filter(predictedRevert).length;
    const title = `When bbqUSDC pays nothing, cures fail on two mechanisms: the ${R.usd('stipend_t', STIPEND_REF_USD, 'STIPEND_REF_USD')} stipend outweighs a buffer-only recall on small positions, and a second breach finds only uncreditable CDT`;
    const line = (ev: string): string => {
      const w = wf(ev);
      return `${ev}: ${R.int(`${ev}_cured`, w.filter((r) => r.cured).length, `${ev} worst-side calls cured`)} of ${R.int(`${ev}_n`, w.length, `${ev} worst-side calls`)} cure; ${R.int(`${ev}_a`, failA.filter((r) => r.event_id === ev).length, `${ev} mechanism A`)} fail on A, ${R.int(`${ev}_b`, failB.filter((r) => r.event_id === ev).length, `${ev} mechanism B`)} on B`;
    };
    return {
      title,
      claim: `On the worst venue side (bbqUSDC pays nothing after t0 + 600 blocks; the SY leg is sold on Curve), ${line('EV-4')}; ${line('EV-4s')}. ` +
        `A: when a position with ${R.usd('a_dmin', Math.min(...failA.map((r) => r.size_usd)), 'min D of A')}–${R.usd('a_dmax', Math.max(...failA.map((r) => r.size_usd)), 'max D of A')} of debt is called, its buffer-only recall would cure it, but the call reverts and the recall rolls back. ` +
        `B: on the 7-day EV-4s path a position cured once from the DV's idle USDC breaches again, the vault delivers nothing, is banned, and ${R.usd('b_x', sum(failB.map((r) => r.exposed_usd)), 'Σ exposed_usd of B')} of collateral is sold.`,
      how_why: `A. With bbqUSDC at zero the recall is the DV idle USDC only, 2.5% of P (net 2.475% on master). A recall-only cure still takes the keeper ramp, the ${R.usd('stipend', STIPEND_REF_USD, 'STIPEND_REF_USD')} stipend and liqFee ${R.pct('liqfee', LIQ_FEE_DEPLOY, 0, 'LIQ_FEE_DEPLOY')} from collateral (LiquidationEngine.sol:1645-1656). ` +
        'The call leaves D/C higher than before when fees/E > C/D, that is when the fees exceed E/L; then the monotone check reverts it with `LiquidationRaisedLtv` (Cdp.sol:2494-2499) and the recall rolls back with it (Cdp.sol:2370, no try/catch). ' +
        `With E = 2.475% of D the fixed stipend alone breaks the bound below roughly $20 / (0.02475 × (1/L − 0.01)), about ${R.usd('dstar_lo', STIPEND_REF_USD / (0.02475 * (1 / 0.88 - LIQ_FEE_DEPLOY)), '20 / (0.02475 × (1/0.88 − 0.01))')}–${R.usd('dstar_hi', STIPEND_REF_USD / (0.02475 * (1 / 0.96 - LIQ_FEE_DEPLOY)), '20 / (0.02475 × (1/0.96 − 0.01))')} at L = 0.88–0.96 and about ${R.usd('dstar_40', STIPEND_REF_USD / (0.02475 * (1 / 0.4 - LIQ_FEE_DEPLOY)), '20 / (0.02475 × (1/0.40 − 0.01))')} at L = 0.40. ` +
        'B. The first cure spends the DV\'s idle USDC. At the next breach the vault probe still counts the DV\'s CDT half, because the DV\'s maxWithdraw includes it (DeploymentVaultBase.sol:452-457), so the vault asks; the DV pays in CDT, which a USDC `CuratorVault` does not credit (B7), the engine\'s balance delta is 0, ' +
        '`markVenueLiquidationFailed` bans the vault for 1 day (Cdp.sol:3510-3538), and the call sells collateral.',
      evidence: `A: for all ${R.int('a_n', failA.length, 'A rows')} rows the stipend inequality, $20 + 1% × E > E/L_call with E = 2.475% of D and L_call = M·D/(D − R_cure), predicts the revert (${R.int('a_pred', aPred, 'A rows predicted')} of ${R.int('a_n2', failA.length, 'A rows')}); ` +
        `the same inequality predicts a revert for ${R.int('bc_pred', bufPredRevert, 'buffer-only cures the stipend inequality predicts to revert')} of the ${R.int('bc_n', bufCured.length, 'buffer-only cures')} worst-side buffer-only cures, whose fees actually charged stay below E/L_call (${R.int('bc_ok', bufOk, 'buffer-only cures with fees < E/L')} of ${R.int('bc_n2', bufCured.length, 'buffer-only cures')}). The bound depends on L_call, so the observed gap between the largest A row (${R.usdc('a_dmax2', Math.max(...failA.map((r) => r.size_usd)), 'max D of A')} of debt) and the smallest buffer-only cure (${R.usd('bc_dmin', Math.min(...bufCured.map((r) => r.size_usd)), 'min D of buffer-only cures')}) is not itself the threshold: a row at M = 0.96 with debt just above that gap but below the bound there would revert. ` +
        `B: all ${R.int('b_n', failB.length, 'B rows')} rows have venue_banned = true and cdt_stranded_usd > 0 (${R.int('b_str', failB.filter((r) => r.cdt_stranded_usd > 0).length, 'B rows with stranded CDT')}), n_calls ${Math.min(...failB.map((r) => r.n_calls))}–${Math.max(...failB.map((r) => r.n_calls))}, and RC ${R.dec('b_rc_min', Math.min(...failB.map((r) => r.rc!)), 5, 'min rc of B')}–${R.dec('b_rc_max', Math.max(...failB.map((r) => r.rc!)), 4, 'max rc of B')}: the first episode's buffer recall against the later sale.`,
      refute: 'A worst-side row whose stipend inequality predicts a revert but that cures from the buffer alone, or one it predicts to cure that reverts (A); a B row whose vault was not banned or stranded no CDT (B).',
      scope: 'The worst side is a bound, not an observation: bbqUSDC\'s walk after t0 + 600 blocks was not pulled, and zero is its floor. Mechanism B needs a second breach, so it appears only on the 7-day synthetic EV-4s path. Both mechanisms are code on master today; a fee base that excludes the stipend on a cure, or DV CDT that a USDC vault can credit, would change them (not built).',
      filters: [
        { what: 'worst-side calls', table: 'data/replays.csv.gz', filter: 'event_id ∈ {EV-4, EV-4s}, protocol = membrane, policy_scenario = baseline, size_line = 1x, fill_rule = back, tm_scenario = TM-unbound, (MR-CODE or MR-CARRY ov0), bound = worst, infeasible = false, n_calls > 0' },
        { what: 'A', table: 'data/replays.csv.gz', filter: 'the worst-side filter, cured = false, raised_ltv_revert = true, exposed_usd = 0' },
        { what: 'B', table: 'data/replays.csv.gz', filter: 'the worst-side filter, cured = false, raised_ltv_revert = false, exposed_usd > 0' },
      ],
    };
  }));

  // ---- E4-7: the other oracles -------------------------------------------------------------------------------------------
  out.push(mkClaim('E4-7', 'e4', 'Slower oracles breach fewer counterparts on the real spike, and the ones that follow the synthetic repricing breach as many; every base call cures on every oracle', CB_MASTER, (R) => {
    const ORS = ['incumbent', 'membrane_esa_max15', 'membrane_esa_max25', 'membrane_esa_max50', 'fixed_curve', 'capped_discount_max', 'capped_discount_p99'];
    const stat = (ev: string, o: string) => {
      const rows = memBase(I, ev, o).filter((r) => !r.infeasible);
      const br = new Set(rows.filter((r) => r.n_calls > 0).map((r) => `${r.member}|${r.window_class}|${r.m_value}|${r.ltv_map}`));
      const c = rows.filter((r) => r.n_calls > 0);
      return { br: br.size, calls: c.length, cured: c.filter((r) => r.cured).length, sold: c.filter((r) => r.exposed_usd > 0).length };
    };
    const gap = (ev: string, o: string) => {
      const rows = I.oraclePaths.filter((r) => r.event_id === ev && r.oracle_id === o && !r.unpriceable && r.market_px_usd !== null);
      return { gap: Math.max(...rows.map((r) => Math.abs(r.price_usd - r.market_px_usd) / r.market_px_usd)), unpriceable: I.oraclePaths.filter((r) => r.event_id === ev && r.oracle_id === o && r.unpriceable).length };
    };
    const short = (o: string): string => o.replace('membrane_', '').replace('incumbent', 'market').replace('capped_discount', 'capped');
    const row = (ev: string): string => ORS.map((o) => { const s = stat(ev, o); return `${short(o)} ${R.int(`${ev}_${o}_br`, s.br, `${ev} ${o}: breached (member, line) pairs`)}`; }).join(', ');
    let calls = 0; let cured = 0; let sold = 0;
    for (const ev of ['EV-4', 'EV-4s']) for (const o of ORS) { const s = stat(ev, o); calls += s.calls; cured += s.cured; sold += s.sold; }
    // Which of those cures read bbqUSDC's walk held after t0 + 600 blocks (bound = best, a proxy), and what their
    // worst-side twins (bound = worst: bbqUSDC pays nothing there) do.
    const baseCalls = ['EV-4', 'EV-4s'].flatMap((ev) => ORS.flatMap((o) => memBase(I, ev, o).filter((r) => !r.infeasible && r.n_calls > 0)));
    const held = baseCalls.filter((r) => r.bound === 'best');
    const twins = I.rep.base.filter((r) => (r.event_id === 'EV-4' || r.event_id === 'EV-4s') && ORS.includes(r.oracle_id) && r.return_leg === 'master' && r.rate_scenario === 'MR-CODE' && r.bound === 'worst' && !r.infeasible && r.n_calls > 0);
    if (twins.length !== held.length) throw new Error(`E4-7: ${held.length} held-walk rows but ${twins.length} worst twins`);
    const twinSold = twins.filter((r) => r.exposed_usd > 0);
    const twinRevert = twins.filter((r) => !r.cured && r.raised_ltv_revert && r.exposed_usd === 0);
    const g = (ev: string, o: string, nm: string): string => R.pct(nm, gap(ev, o).gap, 2, `max |price − market| / market, ${ev} ${o}`);
    return {
      claim: `Counting breached (counterpart, class line) pairs on the base case: EV-4 (the real 14-minute spike) ${row('EV-4')}; EV-4s (a synthetic 6-hour repricing held 7 days) ${row('EV-4s')}. ` +
        `Over both paths and all seven oracles ${R.int('cured', cured, 'base calls cured, both paths, all oracles')} of ${R.int('calls', calls, 'base calls, both paths, all oracles')} base call-replays cure and ${R.int('sold', sold, 'base calls with a sale')} sell. ` +
        `But ${R.int('held', held.length, 'base calls with bound = best (read the held bbqUSDC walk)')} of those ${R.int('calls2', calls, 'base calls, both paths, all oracles')} cures (EV-4 ${R.int('held4', held.filter((r) => r.event_id === 'EV-4').length, 'EV-4 bound = best calls')}, EV-4s ${R.int('held4s', held.filter((r) => r.event_id === 'EV-4s').length, 'EV-4s bound = best calls')}) read bbqUSDC's walk held after t0 + 600 blocks (bound = best, a proxy). ` +
        `On their worst-side twins, where bbqUSDC pays nothing, ${R.int('tw_c', twins.filter((r) => r.cured).length, 'worst twins cured')} of ${R.int('tw_n', twins.length, 'worst twins')} cure, ${R.int('tw_s', twinSold.length, 'worst twins with a sale')} sell X = ${R.usd('tw_x', sum(twinSold.map((r) => r.exposed_usd)), 'Σ exposed_usd of worst twins')} and ${R.int('tw_r', twinRevert.length, 'worst twins reverting LiquidationRaisedLtv')} revert LiquidationRaisedLtv (E4-6).`,
      how_why: 'The market oracle is min(900 s TWAP of Pendle\'s ln implied rate, 6%/yr linear discount) (spec §5 E4, §11 step 4 (1)): 15 minutes of TWAP follow a manipulation that holds for minutes. ' +
        'Membrane\'s ExpirySeriesAdapter (the esa paths, spec §11 step 4 (0); contracts/oracle/ExpirySeriesAdapter.sol:17-50) reads a 3,600 s TWAP inside a band and calls the asset unpriceable outside it, which halts borrows and liquidations; ' +
        'the fixed curve takes the underlying TWAP × (1 − 6%·τ) and ignores the implied rate; the capped discount moves at most the calm-window hourly cap. ' +
        'The real spike reversed within the hour, so a 3,600 s path saw part of it and the fixed curve almost none; the synthetic repricing holds, so every path that tracks the implied rate catches up, and esa_max15 halts instead (its band is too narrow).',
      evidence: `Largest oracle − market gap on EV-4 (oracle_paths, priceable ticks): market ${g('EV-4', 'incumbent', 'gap4_inc')}, esa ${g('EV-4', 'membrane_esa_max25', 'gap4_esa')}, fixed curve ${g('EV-4', 'fixed_curve', 'gap4_fix')}, capped ${g('EV-4', 'capped_discount_max', 'gap4_cap')}. ` +
        `On EV-4s esa_max15 is unpriceable on ${R.int('unp15', gap('EV-4s', 'membrane_esa_max15').unpriceable, 'unpriceable EV-4s ticks esa_max15')} of its ticks. ` +
        'The fixed curve\'s gap is the largest because it never follows the implied rate, in either direction.',
      refute: 'A base call on any oracle that sells collateral (exposed_usd > 0) or does not cure; an EV-4 3,600 s path that breaches more pairs than the 900 s market oracle; or a worst-side twin whose outcome differs from the counts above.',
      scope: 'The cure count holds on the base venue side only: most of the cures read bbqUSDC\'s walk held after its last pulled block (bound = best), and their worst-side twins show the two failure mechanisms of E4-6 (the counts above). The ESA band parameters are interim (OQ-7); the capped-discount caps are bound_worst (no swap-size filter). A halt (esa_max15 on EV-4s) delays liquidation; it is not a cure, and a long halt is a risk of its own that these rows do not price.',
      filters: [
        { what: 'base rows per oracle', table: 'data/replays.csv.gz', filter: `${F_BASE('EV-4 | EV-4s', '<each oracle>')}` },
        { what: 'oracle paths', table: 'data/oracle_paths.jsonl.gz', filter: 'event_id ∈ {EV-4, EV-4s}, unpriceable = false' },
        { what: 'worst-side twins', table: 'data/replays.csv.gz', filter: 'event_id ∈ {EV-4, EV-4s}, protocol = membrane, the seven oracles, return_leg = master, rate_scenario = MR-CODE, baseline, 1x, back, TM-unbound, bound = worst, infeasible = false, n_calls > 0' },
      ],
    };
  }));

  // ---- E4-8: ten positions in one vault --------------------------------------------------------------------------------
  out.push(mkClaim('E4-8', 'e4', 'With 10 positions in one vault, the last one served loses its cure in 15% of call-replays: the vault is first-come and the DV\'s CDT half cannot pay a USDC vault', CB_MASTER, (R) => {
    const x = I.rep.e4Variants.filter((r) => r.size_line === '10x' && r.fill_rule === 'back' && r.tm_scenario === 'TM-unbound' && r.bound !== 'worst' && !r.infeasible && r.n_calls > 0);
    const rank = (k: string) => x.filter((r) => r.serve_rank === k);
    const first = rank('first');
    const last = rank('last');
    const lost = last.filter((r) => !r.cured);
    const fr = first.map(ratio);
    return {
      title: `With 10 positions in one vault, the last one served loses its cure in ${R.pct('lost_t', lost.length / last.length, 0, 'lost / last-served calls')} of call-replays: the vault is first-come and the DV's CDT half cannot pay a USDC vault`,
      claim: `On the market oracle at the 10x line (the subject plus 9 clones of its cluster's median position in one synthetic vault), the first-served and median-served positions cure in ${R.int('first_c', first.filter((r) => r.cured).length, '10x first cured')} of ${R.int('first_n', first.length, '10x first calls')} and ${R.int('med_c', rank('median').filter((r) => r.cured).length, '10x median cured')} of ${R.int('med_n', rank('median').length, '10x median calls')} call-replays; ` +
        `the last-served cures in ${R.int('last_c', last.filter((r) => r.cured).length, '10x last cured')} of ${R.int('last_n', last.length, '10x last calls')}. Of the ${R.int('lost', lost.length, '10x last not cured')} lost cures, ${R.int('lost_sold', lost.filter((r) => r.exposed_usd > 0).length, 'lost with a sale')} sell collateral (${R.usd('lost_x', sum(lost.map((r) => r.exposed_usd)), 'Σ exposed_usd lost')} in all).`,
      how_why: 'Inside Membrane the order is first-come in keeper-call order (spec §6.3; code, not a model choice). At 1x the probe binds at 95% of what the vault can gather; with 10 owners in one vault each owner\'s ask is capped by its own depositPrincipal instead (CuratorVault.sol:1398-1404), so an earlier position recalls 100% of its principal. ' +
        'The DV\'s USDC (idle plus its bbqUSDC share) is 97.5% of the vault\'s principal; the other 2.5% is pre-converted CDT that a USDC `CuratorVault` does not credit (B7). When the earlier positions have taken the USDC, the last position\'s pull is paid in that CDT: the engine sees 0 delivered, bans the vault for 1 day (Cdp.sol:3510-3538), and the call sells or arms instead of curing.',
      evidence: `First-served rows convert (recalled + fee)/D = ${R.dec('first_r', med(fr), 6, 'median over first-served')} (range ${R.dec('first_rmin', Math.min(...fr), 6, 'min')}–${R.dec('first_rmax', Math.max(...fr), 6, 'max')}), 100% of their principal, not the 95% of a 1x line. ` +
        `Among the lost last-served cures, ${R.int('lost_ban', lost.filter((r) => r.venue_banned).length, 'lost with venue_banned')} have venue_banned = true, ${R.int('lost_str', lost.filter((r) => r.cdt_stranded_usd > 0).length, 'lost with cdt stranded')} strand DV CDT, and ${R.int('lost_rec0', lost.filter((r) => r.recalled_usd === 0).length, 'lost with recalled 0')} recall nothing.`,
      refute: 'A first-served 10x row that converts less than 100% of its principal while the vault holds USDC; or a lost last-served cure with no stranded CDT and no ban.',
      scope: 'The 9 clones are synthetic copies of the cluster median (spec §4.4), not observed positions; the line is a concentration stress. The release does not model a vault that keeps a reserve for later positions or a USDC-creditable DV buffer.',
      filters: [{ what: '10x rows', table: 'data/replays.csv.gz', filter: 'event_id = EV-4, protocol = membrane, oracle_id = incumbent, return_leg = master, rate_scenario = MR-CODE, policy_scenario = baseline, size_line = 10x, fill_rule = back, tm_scenario = TM-unbound, bound ≠ worst, infeasible = false, n_calls > 0, by serve_rank' }],
    };
  }));

  // ---- E4-9: SALR -----------------------------------------------------------------------------------------------------------------
  out.push(mkClaim('E4-9', 'e4', 'Over EV-4 the counterparts end a median +142 bps of equity ahead of the loops, mostly because they do not carry the loop\'s leverage and do not pay Morpho\'s incentive', `${CB_MASTER}; rate scenario MR-DESIGN-a-seed (a counterfactual rate design, not code)`, (R) => {
    const D = deltaSalr(I);
    const seed = D.get('EV-4|master|MR-DESIGN-a-seed|ov0')!;
    const code = D.get('EV-4|master|MR-CODE|n/a')!;
    const lev = P.loopers.map((p) => 1 / (1 - p.ltv));
    const liqDelta = seed.rows.filter((x) => liqKeys.has(x.member)).map((x) => x.delta);
    const noLiqDelta = seed.rows.filter((x) => !liqKeys.has(x.member)).map((x) => x.delta);
    const incLiq = P.pairs.map((p) => D.incumbent.get(`EV-4|${p.key}`)!);
    const levLiq = P.pairs.map((p) => 1 / (1 - p.L0));
    // The same replays' liquidation outcome (§14: X and the fees in dollars beside the headline).
    const seedRows = I.rep.salr.filter((r) => r.event_id === 'EV-4' && r.return_leg === 'master' && r.rate_scenario === 'MR-DESIGN-a-seed' && r.ov_scenario === 'ov0' && r.salr_bps !== null);
    if (seedRows.length !== seed.deltas.length) throw new Error('E4-9: replay population mismatch');
    const seedCalls = seedRows.filter((r) => r.n_calls > 0);
    const liqCp = seed.rows.filter((x) => liqKeys.has(x.member));
    return {
      title: `Over EV-4 the counterparts end a median ${R.bps('seed_t', med(seed.deltas), 'median Δ')} of equity ahead of the loops, mostly because they do not carry the loop's leverage and do not pay Morpho's incentive`,
      claim: `Under MR-DESIGN-a-seed (ov0) the median ΔSALR over the 24 h of EV-4 is ${R.bps('seed_med', med(seed.deltas), 'median Δ, EV-4 master a-seed ov0')} (IQR ${R.bps('seed_p25', quantile(seed.deltas, 0.25), 'p25')} to ${R.bps('seed_p75', quantile(seed.deltas, 0.75), 'p75')}, ${R.int('seed_n', seed.deltas.length, 'replays')} replays); under MR-CODE ${R.bps('code_med', med(code.deltas), 'median Δ, EV-4 master MR-CODE')}. ` +
        `For the counterparts of the 20 liquidated loops it is ${R.bps('liq_med', med(liqDelta), 'median Δ of liquidated members')}; for the rest ${R.bps('noliq_med', med(noLiqDelta), 'median Δ of the others')}. The calm gap is negative (median ${R.bps('gap', med(seed.gaps), 'median calm_gap_bps_yr, EV-4 master a-seed ov0')}/yr): in calm days the loop earns more. ` +
        `Beside it (spec §14): over the same ${R.int('seed_n2', seedRows.length, 'replays')} replays X = ${R.usd('seed_x', sum(seedRows.map((r) => r.exposed_usd)), 'Σ exposed_usd of the a-seed replays')} of collateral was sold; the ${R.int('seed_calls', seedCalls.length, 'a-seed replays that call')} that called paid ${R.usd('seed_fees', sum(seedCalls.map(collFees)), 'Σ keeper + stipend + protocol fee')} of keeper and protocol fees from collateral (median ${R.usdc('seed_fees_med', med(seedCalls.map(collFees)), 'median per call-replay')} per call-replay) and ${R.usd('seed_tm', sum(seedCalls.map((r) => r.transmuter_fee_usd)), 'Σ transmuter_fee_usd')} of master Transmuter fee (median ${R.usdc('seed_tm_med', med(seedCalls.map((r) => r.transmuter_fee_usd)), 'median transmuter_fee_usd')}; 1–5% on the recall conversion, 0 on carry): a cure still pays fees from collateral.`,
      how_why: 'SALR is the change in equity over the event as bps of the starting equity (spec §4.5), marked at the market oracle. The counterpart holds the loop\'s equity as collateral (spec §11 step 3), so it carries about 1/(1 − L) times less PT than the loop ' +
        `(median ${R.mult('lev', med(lev), 1, 'median 1/(1 − ltv) over the 149 loopers')} over the 149 loopers, ${R.mult('lev_liq', med(levLiq), 1, 'median 1/(1 − ltv) over the 20 liquidated')} for the 20 liquidated): a PT mark move costs the loop that many times what it costs the counterpart. A liquidated loop also paid the LIF on its whole debt (E4-1). ` +
        'The counterpart pays its cure fees and the Transmuter fee, and its deployed principal earns the venue yield net of the scenario\'s borrow charge (MR-DESIGN-a-seed: 1% on deployed debt, spec §4.6). MR-CODE accrues 0% on covered debt (Cdp._accruePosition STEP 1b) and is not Membrane\'s borrow cost.',
      evidence: `The liquidated loops' own SALR is a median ${R.bps('inc_liq', med(incLiq), 'median incumbent salr of liquidated pairs')} (per loop, the 20 pairs); their own counterparts' median SALR under the same scenario is ${R.bps('mem_liq', med(liqCp.map((x) => x.salr)), 'median membrane salr of the liquidated loops\' counterparts')} (${R.int('mem_liq_n', liqCp.length, 'replays of the liquidated loops\' counterparts')} replays); over all counterparts it is ${R.bps('mem_med', med(seed.rows.map((x) => x.salr)), 'median membrane salr')}. ` +
        'Each ΔSALR pairs a Membrane row with its own loop: the member join gives the loop\'s position_key, and the incumbent row (protocol = morpho, event_id = EV-4, bound = none) gives its SALR.',
      refute: 'A re-run with the counterpart posting the loop\'s full collateral (C = C_i, same leverage) whose ΔSALR stays near the reported median would show the edge is not leverage; a member whose Δ differs from its two rows\' SALR difference would show a join error.',
      scope: 'This is not a recall effect: most of it is leverage and the LIF. Material (spec §11) adds the calm gap over the holding period (USDC market 2.62 days), which is why these cells are near_miss, not pass. MR-DESIGN is a design scenario, not today\'s code; the spread can go negative.',
      filters: [
        { what: 'Membrane rows', table: 'data/replays.csv.gz', filter: 'event_id = EV-4, protocol = membrane, oracle_id = incumbent, policy_scenario = baseline, size_line = 1x, fill_rule = back, tm_scenario = TM-unbound, bound ≠ worst, infeasible = false; by return_leg, rate_scenario, ov_scenario' },
        { what: 'incumbent rows', table: 'data/replays.csv.gz', filter: 'protocol = morpho, event_id = EV-4, bound = none (salr_bps), joined by member' },
      ],
    };
  }));

  return out;
}

/** A value from analysis/e3-mechanism.json by dotted path (array indices as numbers). */
function jp(o: Record<string, any>, path: string): any {
  let x: any = o;
  for (const k of path.split('.')) { x = x?.[/^\d+$/.test(k) ? Number(k) : k]; if (x === undefined) throw new Error(`e3-mechanism.json: no ${path}`); }
  return x;
}
const E3J = (path: string): string => `analysis/e3-mechanism.json:${path}`;

/** Time-weighted mean of a per-block series over [t0, t1] (each value holds until the next row). */
function twMean(rows: readonly { ts: number; v: number }[], t0: number, t1: number): number {
  let acc = 0; let w = 0;
  for (let i = 0; i < rows.length; i++) {
    const a = Math.max(rows[i]!.ts, t0);
    const b = Math.min(i + 1 < rows.length ? rows[i + 1]!.ts : t1, t1);
    if (b > a) { acc += rows[i]!.v * (b - a); w += b - a; }
  }
  return acc / w;
}

export function e3Claims(I: Inputs): Claim[] {
  const out: Claim[] = [];
  const J = I.e3m;
  const inc3 = I.rep.incumbent.filter((r) => r.event_id === 'EV-3');
  const mem3 = I.rep.base.filter((r) => r.event_id === 'EV-3' && !r.infeasible);
  const calls3 = I.rep.e3Calls;
  const runs3 = calls3.filter(oneRate);

  out.push(mkClaim('E3-1', 'e3', 'No Aave USD loop came near liquidation, because Aave never priced the loops\' collateral at a price the exploit or the lock moved', 'incumbent: Aave v3 Core, observed on chain (hourly getUserAccountData reads)', (R) => {
    const dn = jp(J, 'q1.drop_needed.0');
    const usdt = dn.quantities.find((q: any) => q.quantity === 'Chainlink USDT / USD');
    const agg = jp(J, 'q1.accounts.aggregate');
    const lcAll = jp(J, 'q1.accounts.liquidation_calls.in_window') as number;
    const lcUsdc = jp(J, 'q1.lock.not_touched.liquidation_calls_on_core_usdc_in_window') as number;
    const lcUsdcLoops = jp(J, 'q1.lock.not_touched.liquidation_calls_on_loops') as number;
    return {
      title: `No Aave USD loop came near liquidation: the lowest health factor read over the 21-day window was ${R.dec('hf_min_t', agg.hf_min_read.min, 4, E3J('q1.accounts.aggregate.hf_min_read.min'))}`,
      claim: `None of the ${R.int('loops', inc3.length, 'replays: aave EV-3 rows')} pure USD loops on Aave Core (${R.usd('debt', sum(inc3.map((r) => r.size_usd)), 'Σ size_usd of aave EV-3 rows')} of USDC/USDT debt) was liquidated: ${R.int('lc_on', jp(J, 'q1.accounts.liquidation_calls.on_loops'), E3J('q1.accounts.liquidation_calls.on_loops'))} of the ` +
        `${R.int('lc', jp(J, 'q1.accounts.liquidation_calls.in_window'), E3J('q1.accounts.liquidation_calls.in_window'))} LiquidationCalls on Aave Core in the window hit one. The lowest hourly health factor of any loop was ${R.dec('hf_min', agg.hf_min_read.min, 6, E3J('q1.accounts.aggregate.hf_min_read.min'))}.`,
      how_why: `Aave priced every USD-loop collateral from a Chainlink USD feed and contract values: USDe at Chainlink USDT/USD, sUSDe at USDT/USD × the vault's own exchange rate, each PT at USDT/USD × a fixed linear discount, USDtb at a constant $1 (analysis/e3-mechanism.md C1). ` +
        `No USDe, sUSDe or PT market price is an input, and USDT/USD moved at most ${R.spct('usdt_worst', usdt.observed_worst_pct / 100, 3, E3J('q1.drop_needed.0.quantities[USDT].observed_worst_pct'))}; for loops that owe USDT the same feed prices the debt and it cancels. ` +
        `The input that moved against the loops was the borrow rate: Core USDC and USDT sat at 100% utilization, where the curve (base 0, slope1 4%, slope2 10%) gives 14%. A loop that kept its start balances saw its HF change by a median ${R.bps('decomp', agg.held_end_decomp_median_bps.model_total_bps, E3J('q1.accounts.aggregate.held_end_decomp_median_bps.model_total_bps'), 1)} over the window (C2).`,
      evidence: `AaveOracle prices equal their source formula rebuilt from the recorded parts at ${R.int('fc', jp(J, 'q1.formula_check.exact'), E3J('q1.formula_check.exact'))} of ${R.int('fc_n', jp(J, 'q1.formula_check.checked'), E3J('q1.formula_check.checked'))} (tick, asset) points. ` +
        `The closest loop (${dn.key8}) needed USDT/USD to fall ${R.pct('need', -usdt.move_needed_pct / 100, 3, E3J('q1.drop_needed.0 move_needed_pct'))}, ${R.mult('ratio', usdt.ratio_needed_to_observed, 1, E3J('q1.drop_needed.0 ratio_needed_to_observed'))} the worst move. ` +
        `${R.int('closed', jp(J, 'q1.accounts.ever_closed'), E3J('q1.accounts.ever_closed'))} of the 214 loops repaid all their debt in the window, ${R.int('closed_lock', jp(J, 'q1.accounts.closures_in_lock_days.loops'), E3J('q1.accounts.closures_in_lock_days.loops'))} of them on the five lock days. ` +
        `The loops' median SALR over the window is ${R.bps('salr', med(inc3.map((r) => r.salr_bps!)), 'median salr_bps of aave EV-3 rows')} (per loop, over the ${R.int('loops_s', inc3.length, 'aave EV-3 loops')} loops). The release's own HF model is more cautious: its minimum is ${R.dec('rel_min', agg.release_model_min, 4, E3J('q1.accounts.aggregate.release_model_min'))}. ` +
        `Which LiquidationCalls can be re-checked offline: the ${R.int('lc_usdc', lcUsdc, E3J('q1.lock.not_touched.liquidation_calls_on_core_usdc_in_window'))} of the ${R.int('lc2', lcAll, E3J('q1.accounts.liquidation_calls.in_window'))} that touch Core USDC are rows of data/chain/e3/flows with their user, and ${R.int('lc_usdc_loops', lcUsdcLoops, E3J('q1.lock.not_touched.liquidation_calls_on_loops'))} of them hit a loop; for the other ${R.int('lc_other', lcAll - lcUsdc, 'in_window − on Core USDC')} the committed reads keep only the live reader's loop match (analysis/e3-chain-reads.json.gz liquidation_calls.rows[].loop_key, null on every row), so that part rests on the reader and cannot be re-derived from committed files.`,
      refute: `A row of data/chain/e3/flows with kind = liquidation in the window whose user is one of the 214 loops (checkable offline); a re-read of the other LiquidationCall logs (analysis/scripts/e3ChainReads.ts, an RPC pull) that finds a loop's user; one tick where an AaveOracle price differs from its rebuilt formula; or a block between two hourly ticks where USDT/USD fell by the ${R.pct('need2', -usdt.move_needed_pct / 100, 3, E3J('q1.drop_needed.0 move_needed_pct'))} the closest loop needed.`,
      scope: 'Hourly reads only; the window had no USDT depeg, so it does not say how one would go. It says nothing about the DEX price of USDe, which the Membrane oracle does read (E3-2).',
      filters: [
        { what: 'the loops', table: 'data/replays.csv.gz', filter: 'protocol = aave, event_id = EV-3' },
        { what: 'oracle, HF and LiquidationCall reads', table: 'analysis/e3-mechanism.json', filter: 'q1.formula_check, q1.accounts, q1.drop_needed (rebuilt by analysis/scripts/buildE3Mechanism.ts from committed files and analysis/e3-chain-reads.json.gz)' },
      ],
    };
  }));

  out.push(mkClaim('E3-2', 'e3', 'Recall was barely exercised in E3, and where it was, the cure came from the DeploymentVault\'s idle USDC, not from the locked Aave pool', `${CB_MASTER}; carry rows: ${CB_CARRY}`, (R) => {
    const cd = jp(J, 'q2.cure_dependence') as any[];
    const calls = jp(J, 'q2.calls') as any[];
    const lockBack = calls.find((c) => c.block === jp(J, 'q2.fill_rule_block.block') && c.fill === 'back' && c.leg === 'master' && c.venue === 'aave_usdc');
    const lockFront = calls.find((c) => c.block === jp(J, 'q2.fill_rule_block.block') && c.fill === 'front');
    const pt = calls.find((c) => c.member_key8 === cd[0].member_key8 && c.fill === 'back' && c.leg === 'master' && c.venue === 'aave_usdc');
    const margins = runs3.map((r) => (r.m_value! - r.ltv) * 100);
    // Fees per member, not a median of two members: the PT member called before the lock, the sUSDe member inside it.
    const isPT = (r: Rep): boolean => r.cluster_id.includes('/PT-');
    const pick = (pt: boolean, fill: string): Rep => runs3.find((r) => isPT(r) === pt && r.return_leg === 'master' && r.venue_id === E3_AAVE_USDC && r.fill_rule === fill)!;
    const ptB = pick(true, 'back'); const suB = pick(false, 'back'); const suF = pick(false, 'front');
    const same = (a: Rep, b: Rep): boolean => Math.abs(collFees(a) - collFees(b)) < 0.005 && (a.return_leg === 'carry' ? a.transmuter_fee_usd === 0 : Math.abs(a.transmuter_fee_usd - b.transmuter_fee_usd) < 0.005);
    for (const r of runs3) if (!same(r, isPT(r) ? ptB : (r.fill_rule === 'front' ? suF : suB))) throw new Error(`E3-2: run ${r.replay_id} pays fees outside the per-member values`);
    return {
      claim: `On the Membrane P0 oracle, ${R.int('rows_c', calls3.length, 'EV-3 Membrane rows with n_calls > 0')} of ${R.int('feasible', I.rep.e3Feasible, 'feasible EV-3 Membrane rows, every scenario')} feasible E3 replays called: ${R.int('runs', runs3.length, 'EV-3 engine runs with a call (oneRate)')} engine runs from ${R.int('members', jp(J, 'q2.committed_rows.members'), E3J('q2.committed_rows.members'))} members. ` +
        `All ${R.int('cured', runs3.filter((r) => r.cured).length, 'cured runs')} cured and sold ${R.usd('x', sum(runs3.map((r) => r.exposed_usd)), 'Σ exposed_usd')} of collateral; each still paid fees from collateral and, on master, the Transmuter fee on the recall conversion: ` +
        `the PT member ${R.usdc('pt_fees', collFees(ptB), 'PT member, keeper + stipend + protocol fee')} + ${R.usdc('pt_tm', ptB.transmuter_fee_usd, 'PT member, transmuter_fee_usd (master)')} on every run (it called before the lock, so the fill rule did not change its recall); ` +
        `the sUSDe member ${R.usdc('su_fees', collFees(suB), 'sUSDe member, back')} + ${R.usdc('su_tm', suB.transmuter_fee_usd, 'sUSDe member, back, transmuter_fee_usd')} under back and pro rata, ${R.usdc('su_fees_f', collFees(suF), 'sUSDe member, front')} + ${R.usdc('su_tm_f', suF.transmuter_fee_usd, 'sUSDe member, front, transmuter_fee_usd')} under front, where Aave paid $0. Carry runs pay the same fees from collateral and $0 of Transmuter fee. ` +
        `The one call inside the lock needed ${R.usdc('rcure', cd[1].r_cure, E3J('q2.cure_dependence.1.r_cure'))} and its DeploymentVault already held ${R.usdc('idle', cd[1].dv_idle_usdc, E3J('q2.cure_dependence.1.dv_idle_usdc'))} of idle USDC outside Aave.`,
      how_why: `The counterparts start at the loops' LTV (same_ltv), ${R.dec('m_lo', Math.min(...margins), 3, 'min (M − ltv) × 100 over call runs')}–${R.dec('m_hi', Math.max(...margins), 3, 'max (M − ltv) × 100 over call runs')} points below M = 0.90, and membrane_core (vault rate × the 3,600 s Curve USDe TWAP, spec §8.2 P0, bound_best) dipped just enough to cross M (C11). ` +
        'The recall-only lane cures when the recall reaches R_cure = D − M·C (LiquidationEngine.sol:1603-1657, :1623); the DeploymentVault pays its idle USDC first (DeploymentVaultBase._payout :729-756), so a call cures from that buffer alone whenever R_cure is below it, ' +
        `which holds while L_call ≤ ${R.dec('thr', jp(J, 'stress_proposal.buffer_only_threshold.master'), 4, E3J('stress_proposal.buffer_only_threshold.master'))}·M on master. The PT member called 3.6 h before the lock began, when Core USDC still held ${R.usd('avail_pt', pt.venue_block.observed_start, E3J('q2.calls[PT back].venue_block.observed_start'))}.`,
      evidence: `DV idle USDC net of the 1% fee was ${R.mult('x_pt', cd[0].dv_idle_net_master / cd[0].r_cure, 0, E3J('q2.cure_dependence.0 idle net / r_cure'))} and ${R.mult('x_lock', cd[1].idle_over_r_cure, 0, E3J('q2.cure_dependence.1.idle_over_r_cure'))} the two members' R_cure; a re-run with zero Aave liquidity cures both (q2.cure_dependence[*].zero_venue). ` +
        `Aave liquidity decided only how far the recall de-levered: the lock call delivered ${R.usdc('back_e', lockBack.delivered_cdt, E3J('q2.calls[lock back].delivered_cdt'))} when it sat after a same-block repay (back) and ${R.usdc('front_e', lockFront.delivered_cdt, E3J('q2.calls[lock front].delivered_cdt'))} before it (front, where the B1 probe over-asked and the fixed Aave withdraw paid $0), landing at LTV ${R.dec('land_back', lockBack.landing_ltv, 4, E3J('q2.calls[lock back].landing_ltv'))} against ${R.dec('land_front', lockFront.landing_ltv, 4, E3J('q2.calls[lock front].landing_ltv'))}.`,
      refute: 'A call whose R_cure exceeds the DeploymentVault\'s idle USDC net of the fee, or a zero-liquidity re-run of a call that does not cure (analysis/e3-mechanism.md C9).',
      scope: 'The DeploymentVault buffer is the §6.1 synthetic layout, not an observed vault. Under back, the liquidity Membrane takes was taken by real withdrawers in the next blocks; their cost is not priced. A deeper price fall would push R_cure past the buffer; E3 has none (E3-4).',
      filters: [
        { what: 'calling rows', table: 'data/replays.csv.gz', filter: 'event_id = EV-3, protocol = membrane, n_calls > 0 (engine runs: rate_scenario = MR-CODE or (MR-CARRY and ov0))' },
        { what: 'feasible replays (the denominator)', table: 'data/replays.csv.gz', filter: 'event_id = EV-3, protocol = membrane, infeasible = false (every scenario)' },
        { what: 'call re-runs and sources', table: 'analysis/e3-mechanism.json', filter: 'q2.calls, q2.cure_dependence' },
      ],
    };
  }));

  out.push(mkClaim('E3-3', 'e3', 'E3\'s result is the spread: the lock raised the loops\' borrow rate on about 10 times their equity, while the counterparts\' deployed principal earned Aave\'s supply rate', `${CB_MASTER}; rate scenario MR-DESIGN-a-seed (a counterfactual rate design, not code)`, (R) => {
    const D = deltaSalr(I);
    const seed = D.get('EV-3|master|MR-DESIGN-a-seed|ov0')!;
    const code = D.get('EV-3|master|MR-CODE|n/a')!;
    const util = loadChainTable('e3', 'usdc_utilization');
    const t0 = E3_CHAIN_ANCHORS.exploit.ts; const t1 = E3_CHAIN_ANCHORS.end.ts;
    const sup = twMean(util.map((u) => ({ ts: u.ts, v: Number(u.liquidity_rate_ray) / 1e27 })), t0, t1);
    const bor = twMean(util.map((u) => ({ ts: u.ts, v: Number(u.variable_borrow_rate_ray) / 1e27 })), t0, t1);
    const peak = Math.max(...util.filter((u) => u.ts >= t0 && u.ts <= t1).map((u) => Number(u.variable_borrow_rate_ray) / 1e27));
    const neg = seed.deltas.filter((d) => d < 0).length;
    const seedRows3 = I.rep.salr.filter((r) => r.event_id === 'EV-3' && r.return_leg === 'master' && r.rate_scenario === 'MR-DESIGN-a-seed' && r.ov_scenario === 'ov0' && r.salr_bps !== null);
    if (seedRows3.length !== seed.deltas.length) throw new Error('E3-3: replay population mismatch');
    const seedCalls3 = seedRows3.filter((r) => r.n_calls > 0);
    const moves = jp(J, 'q1.input_moves') as any[];
    const moveOf = (needle: string): number => {
      const m = moves.find((x) => String(x.name).toLowerCase() === needle.toLowerCase());
      if (!m) throw new Error(`E3-3: no input move ${needle}`);
      return m.end_rel_pct / 100;
    };
    return {
      title: `E3's result is the spread: under MR-DESIGN-a-seed the median counterpart ended ${R.bps('seed_t', med(seed.deltas), 'median Δ, EV-3 master a-seed ov0')} of equity ahead of its Aave loop over the 21.3 days`,
      claim: `Under MR-DESIGN-a-seed (ov0, ${CB_MASTER}, venue Aave Core USDC) the median ΔSALR over the window is ${R.bps('seed', med(seed.deltas), 'median Δ, EV-3 master a-seed ov0')} (IQR ${R.bps('p25', quantile(seed.deltas, 0.25), 'p25')} to ${R.bps('p75', quantile(seed.deltas, 0.75), 'p75')}; ${R.int('n', seed.deltas.length, 'replays')} replays, ${R.int('neg', neg, 'replays with Δ < 0')} below zero). ` +
        `The loops' median SALR is ${R.bps('inc', med(inc3.map((r) => r.salr_bps!)), 'median aave salr, per loop')} per loop (${R.int('inc_n', inc3.length, 'aave EV-3 loops')} loops) and ${R.bps('inc_rep', med(seed.rows.map((x) => x.salr - x.delta)), 'median loop salr over the replay pairs')} weighted by replay (each of the ${R.int('n2', seed.deltas.length, 'replays')} pairs counts its loop once, as the ΔSALR does); the counterparts' ${R.bps('mem', med(seed.rows.map((x) => x.salr)), 'median membrane salr a-seed')}. MR-CODE gives ${R.bps('code', med(code.deltas), 'median Δ MR-CODE')}, but covered debt accrues 0% there and that is not Membrane's borrow cost. ` +
        `Beside it (spec §14): over the same replays X = ${R.usd('seed_x', sum(seedRows3.map((r) => r.exposed_usd)), 'Σ exposed_usd of the a-seed replays')} of collateral was sold; the ${R.int('seed_calls', seedCalls3.length, 'a-seed replays that call')} that called paid ${R.usdc('seed_fees', sum(seedCalls3.map(collFees)), 'Σ keeper + stipend + protocol fee')} of keeper and protocol fees from collateral and ${R.usdc('seed_tm', sum(seedCalls3.map((r) => r.transmuter_fee_usd)), 'Σ transmuter_fee_usd')} of master Transmuter fee (1–5% on the recall conversion, 0 on carry): a cure still pays fees from collateral.`,
      how_why: 'SALR is the change in equity over the window as bps of the starting equity (spec §4.5). A loop at LTV 0.9 owes about 9 times its equity at the variable rate; the lock held Core USDC and USDT at 100% utilization, where the rate curve gives up to 14%. ' +
        `Time-weighted over the window the Core USDC borrow rate averaged ${R.pct('bor', bor, 2, 'time-weighted variable_borrow_rate_ray / 1e27, data/chain/e3/usdc_utilization')} (peak ${R.pct('peak', peak, 2, 'max variable borrow rate in the window')}) and the supply rate ${R.pct('sup', sup, 2, 'time-weighted liquidity_rate_ray / 1e27')}; the loops' collateral accrued less than their debt (sUSDe rate ${R.spct('susde', moveOf('ratio capped susde / usdt / usd'), 3, E3J('q1.input_moves[ratio capped susde / usdt / usd].end_rel_pct'))} against the USDC borrow index ${R.spct('usdc_idx', moveOf('variable debt index USDC'), 3, E3J('q1.input_moves[variable debt index USDC].end_rel_pct'))} over the window, analysis/e3-mechanism.md C2), ` +
        `while a USDC deposit in Aave Core earned ${R.spct('usdc_sup', moveOf('aToken income index USDC'), 3, E3J('q1.input_moves[aToken income index USDC].end_rel_pct'))}. ` +
        'The counterpart posts only the equity as collateral and deploys its debt P into a `CuratorVault` → DeploymentVault → Aave Core USDC, where P earned that supply income; under MR-DESIGN-a-seed it pays a = 1% a year on deployed debt (spec §4.6). So the lock that cost the loop its spread paid the counterpart\'s deposit.',
      evidence: `Per-replay pairs: each Membrane row (venue Aave Core USDC, baseline, 1x, back) joined by member to its loop's incumbent row (protocol = aave). The calm gap over the 30 calm days before the event is ${R.bps('gap', med(seed.gaps), 'median calm_gap_bps_yr, EV-3 a-seed')}/yr, the same sign, so Material holds for any holding period.`,
      refute: 'A majority of replays with ΔSALR below zero under MR-DESIGN-a-seed; or a time-weighted Core USDC supply rate over the window below the 1% a-seed charge (the deposit would then cost more than it earned).',
      scope: 'MR-DESIGN is a design scenario, built on neither code base. The spread can go negative: venue losses reach depositors on both code bases, and no bond pays a borrower\'s negative spread. Recall barely ran (E3-2), so this is a carry result, not a recall result. Holding days are not pulled for E3.',
      filters: [
        { what: 'Membrane rows', table: 'data/replays.csv.gz', filter: `event_id = EV-3, protocol = membrane, venue_id = ${E3_AAVE_USDC}, policy_scenario = baseline, size_line = 1x, fill_rule = back, tm_scenario = TM-unbound, infeasible = false, return_leg = master, rate_scenario = MR-DESIGN-a-seed, ov_scenario = ov0` },
        { what: 'incumbent rows', table: 'data/replays.csv.gz', filter: 'protocol = aave, event_id = EV-3 (salr_bps), joined by member' },
        { what: 'rates', table: 'data/chain/e3/usdc_utilization', filter: `ts ∈ [${t0}, ${t1}], time-weighted` },
      ],
    };
  }));

  out.push(mkClaim('E3-4', 'e3', 'What E3 does not show: a frozen venue together with a fall in the USD collateral\'s price', CB_MASTER, (R) => {
    const usde = I.oraclePaths.filter((r) => r.event_id === 'EV-3' && r.oracle_id === 'membrane_core');
    const p0 = usde[0]!.price_usd;
    const lo = Math.min(...usde.map((r) => r.price_usd)) / p0 - 1;
    const hi = Math.max(...usde.map((r) => r.price_usd)) / p0 - 1;
    const lock = I.exitCurves.filter((r) => r.venue_id === E3_AAVE_USDC && r.start_block === 24_911_858 && r.fill_rule === 'back' && r.aggregate_need_usd === 10_000_000);
    const at = (w: number): number => lock.find((r) => r.window_s === w)!.returnable_usd;
    return {
      claim: `E3 is a venue-freeze test in which no USD collateral moved: the Membrane oracle's USDe leg stayed within ${R.spct('lo', lo, 3, 'min membrane_core / start − 1')} to ${R.spct('hi', hi, 3, 'max membrane_core / start − 1')} of its start, so R_cure stayed below the DeploymentVault buffer in every call and recall never needed the locked pool. ` +
        'Whether recall cures when it needs a frozen venue is untested.',
      how_why: 'A cure needs the venue only when R_cure exceeds the DeploymentVault\'s idle USDC, which needs L_call above about 1.025·M (E3-2); that takes a collateral price fall during the lock. The P0 oracle is always safe by spec §8.2 (bound_best), so a halt or a deeper DEX price is not modeled either.',
      evidence: `oracle_paths EV-3 membrane_core, ${R.int('ticks', usde.length, 'EV-3 membrane_core ticks')} hourly ticks. What the locked pool could pay, from \`exit_curves\` (Aave Core USDC, start at the full lock, block 24,911,858, fill back): a ${R.usd('need', 10_000_000, 'aggregate_need_usd')} request got ${R.usd('same', at(0), 'exit_curves window_s 0')} in the same block, ${R.usd('d1', at(86_400), 'exit_curves window_s 86400')} within a day.`,
      refute: 'An EV-3 call whose R_cure exceeds its DeploymentVault idle USDC (none exists; analysis/e3-mechanism.json q2.cure_dependence).',
      scope: 'The stress that would test it, EV-3x-freeze-usd-drop (analysis/e3-mechanism.md C12), is proposed with predictions written before running; it has not been run. E3 calls run on hourly ticks (src/replay/e3.ts:84), so latency is up to 3,600 s, not the k_first in the rows.',
      filters: [
        { what: 'USDe leg', table: 'data/oracle_paths.jsonl.gz', filter: 'event_id = EV-3, oracle_id = membrane_core' },
        { what: 'lock capacity', table: 'data/exit_curves.jsonl', filter: `venue_id = ${E3_AAVE_USDC}, event_id = EV-3, start_block = 24911858, fill_rule = back, aggregate_need_usd = 10000000` },
      ],
    };
  }));
  return out;
}

/**
 * The EV-1 monotone-lock accounts checked against the chain's own prices (data/chain/e1). The price at a block is the
 * Chainlink round IN FORCE at that block, the last round logged at or before it (spec §4.1, §7.2): a round that a later
 * round replaces inside the same block never prices the block's end and is not used. From the account's first Aave call
 * on, the walk takes the round in force at that call, then each block's last round to the end of EV-1.
 */
export interface LockCheck {
  key: string; chain: string; coll: string; debtSym: string; ltv0: number; debt: number; censusClosed: number; calls: number;
  aaveLmax: number | null; aaveLmaxAt: { block: number; dt: number; px: number } | null; feed: string | null; pMin: number | null;
  lMax: number | null; firstL1: { block: number; ts: number; px: number; roundBlock: number } | null;
  /** The lowest round answer at any log (including rounds replaced inside their block), and the LTV it would give. */
  anyLogMin: { px: number; block: number; ltv: number; replacedBy: number | null } | null;
}
const E1_CHAIN_ID: Record<string, string> = { mainnet: '1', arbitrum: '42161', optimism: '10', base: '8453' };
export function e1LockChecks(I: Inputs): LockCheck[] {
  const liq = loadChainTable('e1', 'aave_liquidations');
  const rounds = loadChainTable('e1', 'chainlink_rounds');
  const end = E1_CHAIN_ANCHORS.end.ts;
  const out: LockCheck[] = [];
  for (const h of I.hyp.e1SpecRaw) {
    const r = h.result;
    if (r.census_compat.excluded || r.spec.outcome !== 'held-raised-ltv-lock') continue;
    const [chain, hash] = h.cell_key.replace('census:', '').split(':') as [string, string];
    const p = I.positions.find((x) => x.position_key === `EV-1:aave:${E1_CHAIN_ID[chain]}:${hash}`);
    const rows = chain === 'mainnet' ? liq.filter((l) => l.user_hash === hash).sort((a, b) => a.block - b.block || a.log_index - b.log_index) : [];
    let aaveLmax: number | null = null; let aaveLmaxAt: LockCheck['aaveLmaxAt'] = null; let feed: string | null = null; let pMin: number | null = null; let lMax: number | null = null; let firstL1: LockCheck['firstL1'] = null;
    let anyLogMin: LockCheck['anyLogMin'] = null;
    let ltv0 = p?.ltv ?? NaN;
    if (rows.length > 0) {
      const f = rows[0]!;
      const c0 = Number(f.coll_price_pre_raw); const d0 = Number(f.debt_price_pre_raw);
      ltv0 = f.pre_total_debt_base / f.pre_total_collateral_base;
      const ls = rows.map((x) => ltv0 * (c0 / Number(x.coll_price_pre_raw)) * (Number(x.debt_price_pre_raw) / d0));
      aaveLmax = Math.max(...ls);
      const at = rows[ls.indexOf(aaveLmax)]!;
      aaveLmaxAt = { block: at.block, dt: at.ts - f.ts, px: Number(at.coll_price_pre_raw) / 1e8 };
      const all = rounds.filter((x) => x.feed === `${f.collateral_symbol} / USD` && (x.kind === 'round' || x.kind === 'seed')).sort((a, b) => a.block - b.block || a.log_index - b.log_index);
      if (all.length > 0 && !['USDC', 'USDT', 'DAI'].includes(f.collateral_symbol)) {
        feed = `${f.collateral_symbol} / USD`;
        const p0 = c0 / 1e8;
        const lastOf = new Map<number, (typeof all)[number]>();
        for (const x of all) lastOf.set(x.block, x);
        const prior = [...lastOf.values()].filter((x) => x.block < f.block).pop() ?? null;
        const walk: { block: number; ts: number; px: number; roundBlock: number }[] = [];
        if (prior) walk.push({ block: f.block, ts: f.ts, px: prior.answer, roundBlock: prior.block });
        for (const x of lastOf.values()) if (x.block >= f.block && x.ts <= end) walk.push({ block: x.block, ts: x.ts, px: x.answer, roundBlock: x.block });
        if (walk.length > 0) {
          pMin = Math.min(...walk.map((w) => w.px));
          lMax = (ltv0 * p0) / pMin;
          firstL1 = walk.find((w) => (ltv0 * p0) / w.px >= 1) ?? null;
        }
        const logs = all.filter((x) => x.block >= f.block && x.ts <= end);
        if (logs.length > 0) {
          const lo = logs.reduce((a, b) => (b.answer < a.answer ? b : a));
          const last = lastOf.get(lo.block)!;
          anyLogMin = { px: lo.answer, block: lo.block, ltv: (ltv0 * p0) / lo.answer, replacedBy: last === lo ? null : last.answer };
        }
      }
    }
    out.push({ key: `${chain}:${hash.slice(0, 12)}`, chain, coll: p?.collateral ?? '?', debtSym: p?.debt_asset ?? '?', ltv0, debt: p?.size_usd ?? NaN, censusClosed: r.census_compat.membraneClosedUsd, calls: rows.length, aaveLmax, aaveLmaxAt, feed, pMin, lMax, firstL1, anyLogMin });
  }
  return out.sort((a, b) => b.censusClosed - a.censusClosed);
}

export function e1Claims(I: Inputs): Claim[] {
  const out: Claim[] = [];
  const end = E1_CHAIN_ANCHORS.end.ts;
  const liq = loadChainTable('e1', 'aave_liquidations').filter((l) => l.in_ev1_window);
  const incM = I.rep.e1.filter((r) => r.protocol === 'morpho');
  const looperRow = incM.find((r) => r.size_usd >= 1000)!;
  const looper = I.byKey.get(looperRow.member!)!;
  const equity = looper.size_usd / looper.ltv - looper.size_usd;
  const memM = I.rep.e1.filter((r) => r.protocol === 'membrane' && r.member === looper.position_key);
  const line = memM.find((r) => r.window_class === 'no_delay' && r.m_value === 0.915 && r.ltv_map === 'same_ltv')!;
  const op = I.oraclePaths.filter((r) => r.event_id === 'EV-1');
  const opLow = Math.min(...op.map((r) => r.price_usd)) / op[0]!.price_usd - 1;

  out.push(mkClaim('E1-1', 'e1', 'On Oct 10 the USD loops barely moved on Aave; the one Morpho USD loop that broke paid Morpho\'s incentive on about 11 times its equity', `incumbents: Aave v3 and Morpho Blue (${MORPHO_BLUE_SOURCE}), observed on chain`, (R) => {
    const yieldRows = liq.filter((l) => l.usd_yielding_collateral);
    const up = loadChainTable('e1', 'usde_price_path').filter((r) => r.ts >= E1_CHAIN_ANCHORS.start.ts && r.ts <= end);
    const upMin = (k: 'usde_usd_deepest' | 'usde_usd_kit' | 'chainlink_usde_usd'): number => Math.min(...up.map((r) => r[k]).filter((v): v is number => typeof v === 'number'));
    const bonus = sum(liq.map((l) => l.seized_usd_oracle_pre - l.repaid_usd_oracle_pre));
    return {
      title: `On Oct 10 Aave liquidated almost no USD loops; the one Morpho USD loop that broke lost ${R.pct('eq_t', looperRow.liq_discount_usd / equity, 1, 'liq_discount_usd / equity')} of its equity to Morpho's incentive`,
      claim: `In EV-1 Aave v3 mainnet saw ${R.int('aave_n', liq.length, 'data/chain/e1/aave_liquidations, in_ev1_window')} LiquidationCalls repaying ${R.usd('aave_rep', sum(liq.map((l) => l.repaid_usd_oracle_pre)), 'Σ repaid_usd_oracle_pre')} with ${R.usd('aave_bonus', bonus, 'Σ seized − repaid at the pre-call AaveOracle price')} of liquidation bonus, ` +
        `but only ${R.int('aave_y', yieldRows.length, 'rows with usd_yielding_collateral')} of them had USD-yielding collateral (${R.usd('aave_y_rep', sum(yieldRows.map((l) => l.repaid_usd_oracle_pre)), 'Σ repaid of those')} repaid). ` +
        `On Morpho, one USD loop of at least ${R.usd('floor', 1000, 'spec §11 step 3 looper floor')} debt broke: sUSDe/USDT at LLTV ${R.pct('lltv', 0.915, 1, 'morpho_markets lltv')}, ${R.usd('debt', looper.size_usd, 'positions size_usd')} of debt at LTV ${R.dec('ltv', looper.ltv, 4, 'positions ltv')}. ` +
        `It was liquidated at ${hhmmss(looperRow.t_sale_ts!)} in full (${R.usd('rep', looperRow.exposed_usd, 'exposed_usd of the incumbent row')} repaid) and lost ${R.usd('inc', looperRow.liq_discount_usd, 'liq_discount_usd')} to the incentive, ${R.pct('eq', looperRow.liq_discount_usd / equity, 1, 'liq_discount_usd / equity')} of its ${R.usd('equity', equity, 'size / ltv − size')} equity.`,
      how_why: 'Aave priced USDe from Capped USDT/USD and sUSDe from that feed × the vault rate, and every PT-USDe family reserve from USDT/USD × a linear discount (data/chain/e1/findings, aave.usde_family_pricing): no USDe market price, on any venue, is an input to an Aave price, so whatever USDe traded at, Aave\'s USD loops did not break. ' +
        `The Morpho sUSDe/USDT market priced sUSDe with a market feed, which fell ${R.spct('oracle_low', opLow, 2, 'min oracle_paths EV-1 / start − 1')} (oracle_paths EV-1). At LTV ${looper.ltv.toFixed(4)} against LLTV 0.915 that is enough for HF < 1; Morpho then lets a liquidator repay the whole borrow and take repaid × ${liquidationIncentiveFactor(0.915).toFixed(6)} in collateral (src/Morpho.sol:347-417, :365-369). ` +
        `Its debt was ${R.mult('lev', looper.size_usd / equity, 1, 'debt / equity')} its equity, so an incentive of ${R.pct('lif_pct', liquidationIncentiveFactor(0.915) - 1, 2, 'LIF − 1')} of the debt cost over a quarter of the equity.`,
      evidence: `The incumbent row (replays: protocol = morpho, event_id = EV-1, size_usd ≥ 1,000) shows n_calls = ${looperRow.n_calls}, exposed_usd ${R.usdc('rep_c', looperRow.exposed_usd, 'exposed_usd')}, liq_discount_usd ${R.usdc('inc_c', looperRow.liq_discount_usd, 'liq_discount_usd')}, bad debt ${R.usd('bad', looperRow.bad_debt_usd, 'bad_debt_usd')}; the row was liquidated in the block where it first reached HF < 1 on the oracle's price() at every block (breach_to_sale_s = 0). ` +
        `On chain the USDe price barely moved in EV-1 anyway (data/chain/e1/usde_price_path, ${R.int('up_n', up.length, 'usde_price_path rows in EV-1')} block-pinned reads): the deepest Curve pool's low was ${R.dec('up_deep', upMin('usde_usd_deepest'), 5, 'min usde_usd_deepest')}, the kit pool's ${R.dec('up_kit', upMin('usde_usd_kit'), 5, 'min usde_usd_kit')} and Chainlink USDe/USD's ${R.dec('up_cl', upMin('chainlink_usde_usd'), 5, 'min chainlink_usde_usd')}; an off-chain exchange price is not in this dataset. ` +
        `data/chain/e1/morpho_liquidations holds its Liquidate log; the owner's CSV equals the chain on ${R.int('csv_m', I.manifest.validations.e1_morpho.csv_vs_chain.matched, 'MANIFEST validations.e1_morpho.csv_vs_chain.matched')} of ${R.int('csv_n', I.manifest.validations.e1_morpho.csv_vs_chain.chainRows, 'MANIFEST validations.e1_morpho.csv_vs_chain.chainRows')} mainnet EV-1 rows (MANIFEST validations.e1_morpho).`,
      refute: 'A Morpho Liquidate in EV-1 on another USD loop with at least $1,000 of debt in the 10 market-priced USDe-family markets; or an Aave USD-yielding LiquidationCall in EV-1 beyond the three listed.',
      scope: 'Mainnet only for Aave (the E1 chain pull); Base Morpho rows have no chain counterpart. One looper is a thin sample. The census accounts (E1-3) are almost all volatile collateral, not USD loops.',
      filters: [
        { what: 'Aave liquidations', table: 'data/chain/e1/aave_liquidations', filter: 'in_ev1_window = true' },
        { what: 'the Morpho looper', table: 'data/replays.csv.gz', filter: 'event_id = EV-1, protocol = morpho, size_usd ≥ 1000' },
        { what: 'its oracle', table: 'data/oracle_paths.jsonl.gz', filter: 'event_id = EV-1, oracle_id = incumbent' },
      ],
    };
  }));

  out.push(mkClaim('E1-2', 'e1', 'Its Membrane counterpart, with no recall venue in E1, sold collateral one block after breaching and paid a small fee; E1 tests the liquidation path, not recall', CB_MASTER, (R) => {
    const fees = collFees(line);
    const armed = memM.filter((r) => !r.infeasible && r.n_calls > 0 && r.exposed_usd === 0 && !r.cured);
    return {
      claim: `At the E1 line point (M = LLTV 0.915, no_delay, same LTV, ${CB_MASTER}), the counterpart posts the loop's equity as collateral and owes ${R.usd('d', line.size_usd, 'size_usd')}. It breached at ${hhmmss(line.t_breach_ts!)}, sold ${R.usd('x', line.exposed_usd, 'exposed_usd')} of collateral at ${hhmmss(line.t_sale_ts!)} ` +
        `and paid ${R.usd('fees', fees, 'keeper + stipend + protocol fee')} of keeper and protocol fees, ${R.pct('fees_eq', fees / equity, 2, 'fees / equity')} of the same equity that lost ${R.pct('inc_eq', looperRow.liq_discount_usd / equity, 1, 'incumbent incentive / equity')} on Morpho; it landed at LTV ${R.dec('land', line.landing_ltv!, 4, 'landing_ltv')}. ` +
        `No recall ran (E = 0).`,
      how_why: 'The E1 build gives the counterpart no recall venue (label e1_recall: E = 0). A sUSDe DeploymentVault over real sUSDe cannot be created today (the DV factory takes only USDC or CDT, B3), and the release built no USDC CuratorVault for E1. ' +
        `With E = 0 a no-delay call sells at once: it repays R_liq = (D − B·C)/(1 − B) to aim at B = M − 3pp (LiquidationEngine.sol:2663-2737) and takes the keeper ramp, the ${R.usd('stip', STIPEND_REF_USD, 'STIPEND_REF_USD')} stipend and liqFee ${R.pct('liqfee', LIQ_FEE_DEPLOY, 0, 'LIQ_FEE_DEPLOY')} from collateral; the sale clears at the oracle value with no slippage (bound_best). ` +
        `The counterpart's fees are small against the loop's because it holds only the equity: there is no ${R.mult('lev2', looper.size_usd / equity, 1, 'loop debt / equity')} debt to pay an incentive on.`,
      evidence: `The counterpart rows (replays: event_id = EV-1, protocol = membrane, member = the looper): the line-point row above; ${R.int('armed', armed.length, 'delayed rows armed at the end')} delayed-class rows (${armed.map((r) => `${r.window_class} ${r.m_value}`).join(', ')}) are still armed when EV-1 ends (their 8 h timer had not expired), so they hold no sale; ` +
        `${R.int('infeasible', memM.filter((r) => r.infeasible).length, 'infeasible rows')} rows are infeasible (the loop's LTV is above their M).`,
      refute: 'A counterpart row at the line point that cures, or sells more than R_liq; or a re-run with a USDC CuratorVault under the counterpart that still sells at the same block (then recall would not have mattered here either).',
      scope: 'Recall in E1 is untested. A sale is X (debt repaid from collateral) at the oracle value: the real sell-wall slippage for sUSDe on Oct 10 is not modeled. The counterpart starts above B = M − 3pp, which is feasible only because B is not a borrow limit on master (OQ-16): a borrower can borrow up to M and be liquidated on the next accrual tick. ' + RULING_E,
      filters: [{ what: 'counterpart rows', table: 'data/replays.csv.gz', filter: 'event_id = EV-1, protocol = membrane, cluster_id = EV-1/morpho/sUSDe/other, member = the looper (replay_id join)' }],
    };
  }));

  const inc = I.hyp.e1SpecRaw.filter((h) => !h.result.census_compat.excluded);
  const census = sum(inc.map((h) => h.result.census_compat.membraneClosedUsd));
  const spec = sum(inc.map((h) => h.result.spec.membraneClosedUsd));
  const groups = new Map<string, number>();
  for (const h of inc) groups.set(h.result.group, (groups.get(h.result.group) ?? 0) + 1);
  const lockRows = inc.filter((h) => h.result.spec.outcome === 'held-raised-ltv-lock');
  const B = I.manifest.validations.e1_correction_buckets as Record<string, any>;
  const bucket = (n: string): Record<string, any> => (B.buckets as any[]).find((b) => b.bucket === n);
  // The census accounts' positions, keyed by chain AND wallet hash (126 wallet hashes appear on more than one chain).
  const posE1 = new Map(I.positions.filter((p) => p.event_id === 'EV-1').map((p) => [p.position_key, p]));
  const posOf = (h: HypRow): PositionRec => {
    const [, ch, hash] = h.cell_key.split(':') as [string, string, string];
    const p = posE1.get(`EV-1:aave:${E1_CHAIN_ID[ch]}:${hash}`);
    if (!p) throw new Error(`E1: no position for ${h.cell_key}`);
    return p;
  };
  out.push(mkClaim('E1-3', 'e1', 'On the Oct 10 Aave census the spec mechanism sells about half what the census sells on held prices, but the largest bucket of that gap is not established', CB_MASTER, (R) => {
    const lk = bucket('monotone_lock'); const fb = bucket('fee_first_bad_debt'); const ex = bucket('extra_sales'); const tm = bucket('timer_open_at_grid_end'); const ot = bucket('other');
    // The fee-first rows by cause, re-derived from the hypotheses rows (src/replay/e1.ts e1CorrectionBucket) and checked
    // against MANIFEST: small debt (< liqDebtMinimum), underwater at t0 (LTV ≥ 1), or neither.
    const ff = inc.filter((h) => h.result.spec.outcome !== 'held-raised-ltv-lock' && !(h.result.spec.sales === 0 && h.result.census_compat.sales > 0) && h.result.spec_costs.badDebtUsd > 0.005);
    const small = (h: HypRow): boolean => posOf(h).size_usd < LIQ_DEBT_MINIMUM_DEPLOY;
    const under = (h: HypRow): boolean => posOf(h).ltv >= 1;
    if (ff.length !== B.feeFirst.rows || ff.filter(small).length !== B.feeFirst.debtBelowFloorRows || ff.filter(under).length !== B.feeFirst.underwaterRows) {
      throw new Error('E1-3: the fee-first split does not match MANIFEST validations.e1_correction_buckets.feeFirst');
    }
    const both = ff.filter((h) => small(h) && under(h));
    const neither = ff.filter((h) => !small(h) && !under(h));
    const bigN = [...neither].sort((a, b) => posOf(b).size_usd - posOf(a).size_usd)[0]!;
    const established = fb.deltaUsd + ex.deltaUsd + tm.deltaUsd + ot.deltaUsd;
    const censusSales = inc.filter((h) => h.result.census_compat.sales > 0).length;
    const specSales = inc.filter((h) => h.result.spec.sales > 0).length;
    return {
      title: `On the Oct 10 Aave census the spec mechanism sells ${R.usd('spec_t', spec, 'Σ spec.membraneClosedUsd, included')} where the census sells ${R.usd('census_t', census, 'Σ census_compat.membraneClosedUsd, included')} on held prices; the lock bucket (${R.usd('lock_t', lk.deltaUsd, 'bucket monotone_lock deltaUsd')}) is not established (E1-4), and the established buckets net ${established > 0 ? '+' : ''}${R.usd('est_t', established, 'Σ deltaUsd of fee_first, extra_sales, timer and other buckets')}`,
      claim: `On the ${R.int('inc', inc.length, 'tier = raw spec rows with census_compat.excluded = false')} accounts the census includes (${R.int('cross', groups.get('cross_asset') ?? 0, 'group = cross_asset')} of them post volatile collateral), the spec mechanism (${CB_MASTER}, E = 0) sells ${R.usdc('spec', spec, 'Σ spec closed')} of collateral where the census sells ${R.usdc('census', census, 'Σ census closed')}, on the census's own price inputs; ` +
        `it sells on ${R.int('spec_sales', specSales, 'included accounts with spec.sales > 0')} accounts, the census on ${R.int('census_sales', censusSales, 'included accounts with census_compat.sales > 0')}. It also pays ${R.usd('fees', B.specFeesUsd, 'MANIFEST validations.e1_correction_buckets.specFeesUsd')} of fees from collateral and leaves ${R.usd('bad', B.specBadDebtUsd, 'MANIFEST validations.e1_correction_buckets.specBadDebtUsd')} of bad debt. ` +
        `The size and sign of the gap (Δ ${R.usd('delta', B.deltaUsd, 'MANIFEST validations.e1_correction_buckets.deltaUsd')}) are not established: the monotone-lock bucket alone is ${R.usd('lock_d0', lk.deltaUsd, 'bucket monotone_lock deltaUsd')} on ${R.int('lock_n0', lk.rows, 'bucket monotone_lock rows')} accounts, more than the whole gap, and it runs on held prices that the chain's own prices contradict (E1-4). ` +
        `The established part is the other buckets: fees first ${R.usd('fb_d0', fb.deltaUsd, 'bucket fee_first_bad_debt deltaUsd')}, extra sales ${ex.deltaUsd > 0 ? '+' : ''}${R.usd('ex_d0', ex.deltaUsd, 'bucket extra_sales deltaUsd')}, timer ${R.usd('tm_d0', tm.deltaUsd, 'bucket timer deltaUsd')}, and ${ot.deltaUsd > 0 ? '+' : ''}${R.usd('ot_d0', ot.deltaUsd, 'bucket other deltaUsd')} not attributed.`,
      how_why: `Monotone check: a call that would raise D/C reverts \`LiquidationRaisedLtv\` (Cdp.sol:2494-2499); with E = 0 the keeper ramp + liqFee exceed the bound 1/L − 1 on ${R.int('lock', lockRows.length, 'spec.outcome = held-raised-ltv-lock')} accounts at LTV 0.83–0.94, which the spec then holds (${R.usd('lock_d', lk.deltaUsd, 'bucket monotone_lock deltaUsd')}), but only because their price is held: at L ≥ 1 the seize-all close skips the check (E1-4). ` +
        `Fees first: fees leave the collateral before the sale (LiquidationEngine.sol:1922-1928) and the sale takes only what is left, so ${R.int('fb', fb.rows, 'bucket fee_first_bad_debt rows')} accounts sell less and end in bad debt (${R.usd('fb_d', fb.deltaUsd, 'bucket deltaUsd')}), for three reasons: ` +
        `${R.int('fb_small', B.feeFirst.debtBelowFloorRows, 'feeFirst.debtBelowFloorRows')} carry less than ${R.usd('floor', LIQ_DEBT_MINIMUM_DEPLOY, 'LIQ_DEBT_MINIMUM_DEPLOY')} of debt, where the minimum rule repays the whole debt and the fixed fees eat the margin (${R.int('fb_both', both.length, 'fee-first rows both small and LTV ≥ 1')} of them also start at LTV ≥ 1); ` +
        `${R.int('fb_under_only', B.feeFirst.underwaterRows - both.length, 'fee-first rows at LTV ≥ 1 and not small')} more start at LTV ≥ 1, underwater before any fee; ` +
        `and ${R.int('fb_neither', neither.length, 'fee-first rows neither small nor at LTV ≥ 1')} are neither (${R.usd('fbn_dmin', Math.min(...neither.map((h) => posOf(h).size_usd)), 'min debt of those')}–${R.usd('fbn_dmax', Math.max(...neither.map((h) => posOf(h).size_usd)), 'max debt of those')} of debt at LTV ${R.dec('fbn_lmin', Math.min(...neither.map((h) => posOf(h).ltv)), 3, 'min ltv of those')}–${R.dec('fbn_lmax', Math.max(...neither.map((h) => posOf(h).ltv)), 3, 'max ltv of those')}): there the keeper ramp, capped at ${R.pct('ramp_cap', FEE_RAMP_CAP, 0, 'FEE_RAMP_CAP')} (LiquidationEngine.sol:1821-1830, :440), plus liqFee exceeds the collateral margin C − D. ` +
        `Extra sales: the sale is sized to land at B as if no fee left the collateral (:2700-2710); the fees then leave ${R.int('ex_above', B.extraSales.firstLandingAboveLineRows, 'extraSales.firstLandingAboveLineRows')} of the ${R.int('ex', ex.rows, 'bucket extra_sales rows')} accounts above their line after the first sale, so the keeper sells again; the other ${R.int('ex_below', ex.rows - B.extraSales.firstLandingAboveLineRows, 'extra-sale rows landing at or below the line')} land at or below it and sell again after a further price fall (${R.usd('ex_d', ex.deltaUsd, 'bucket deltaUsd')}, a positive Δ). ` +
        `Timer: ${R.int('tm', tm.rows, 'bucket timer rows')} delayed-class accounts are still armed when the census grid ends (${R.usd('tm_d', tm.deltaUsd, 'bucket deltaUsd')}). ${R.int('ot', ot.rows, 'bucket other rows')} accounts (${R.usd('ot_d', ot.deltaUsd, 'bucket deltaUsd')}) are not attributed row by row.`,
      evidence: `data/RESULTS.md (E1 section) gives the worked accounts. Fee-free re-runs (liqFee, stipend and keeper ramp set to 0) make the lock accounts sell (${R.int('ff_lock', B.lock.feeFreeSellRows, 'validations.e1_correction_buckets.lock.feeFreeSellRows')} of ${R.int('lock2', B.lock.rows, 'lock rows')}), the fee-first accounts sell the census amount on ${R.int('ff_fb', B.feeFirst.feeFreeCensusAmountRows, 'feeFirst.feeFreeCensusAmountRows')} of ${R.int('fb2', B.feeFirst.rows, 'feeFirst.rows')}, and the extra-sale accounts sell no more often than the census on ${R.int('ff_ex', B.extraSales.feeFreeSameSalesRows, 'extraSales.feeFreeSameSalesRows')} of ${R.int('ex2', B.extraSales.rows, 'extraSales.rows')}: the fee legs drive all three. ` +
        `The largest fee-first account that is neither small nor underwater (${bigN.cell_key.split(':')[1]}:${bigN.cell_key.split(':')[2]!.slice(0, 12)}…) owes ${R.usd('fbn_big_d', posOf(bigN).size_usd, 'its debt')} at LTV ${R.dec('fbn_big_l', posOf(bigN).ltv, 4, 'its ltv')}, a collateral margin of ${R.usd('fbn_big_m', posOf(bigN).size_usd * (1 / posOf(bigN).ltv - 1), 'D × (1/L − 1)')}, and pays ${R.usd('fbn_big_f', bigN.result.spec_costs.feesUsd, 'spec_costs.feesUsd')} of fees, leaving ${R.usd('fbn_big_b', bigN.result.spec_costs.badDebtUsd, 'spec_costs.badDebtUsd')} of bad debt. ` +
        `The ${R.int('lock3', lk.rows, 'bucket monotone_lock rows')} lock accounts carry ${R.usd('lock_census', lk.censusClosedUsd, 'bucket monotone_lock censusClosedUsd')} of census sales and ${R.int('lock_flat', B.lock.flatPathRows, 'lock.flatPathRows')} of them run on a held price (E1-4).`,
      refute: 'For the established buckets: a bucket row whose fee-free re-run still differs from the census the same way, or a fee-first row that is not small, not underwater and whose fees stay below its collateral margin. For the gap as a whole, its own test is already met: lock accounts reach L ≥ 1 on the chain\'s prices (E1-4), so a re-run of the spec engine on those prices is what decides its size and sign.',
      scope: 'The census is a cross-asset population (rung 5, the 8-Hour Carry segment), not a looper test. E = 0: no recall. Sales at the oracle value (bound_best). The lock bucket is not established; until the lock accounts are re-run on the chain\'s prices, quote only the established buckets. The event is a scenario, not a probability.',
      filters: [
        { what: 'per account', table: 'data/hypotheses.csv.gz', filter: 'hyp_id starts gate1:raw:spec:, result.census_compat.excluded = false' },
        { what: 'buckets', table: 'data/MANIFEST.json', filter: 'validations.e1_correction_buckets' },
        { what: 'fee-first split', table: 'data/positions.csv', filter: 'position_key = EV-1:aave:<chain id>:<hash of cell_key>; size_usd < 2,000 (small), ltv ≥ 1 (underwater)' },
      ],
    };
  }));

  out.push(mkClaim('E1-4', 'e1', 'The largest part of that gap rests on a held price: on the chain\'s own prices in force at each block, three of the mainnet lock accounts go underwater within minutes', CB_MASTER, (R) => {
    const L = e1LockChecks(I);
    const mainnet = L.filter((x) => x.chain === 'mainnet');
    const hit = mainnet.filter((x) => x.firstL1 !== null);
    const transient = mainnet.filter((x) => x.firstL1 === null && x.anyLogMin !== null && x.anyLogMin.ltv >= 1 && x.anyLogMin.replacedBy !== null);
    const big = L[0]!;
    if (!hit.includes(big)) throw new Error('E1-4: the largest lock account no longer reaches L ≥ 1');
    const lockCensus = sum(L.map((x) => x.censusClosed));
    return {
      title: `The monotone-lock part of the gap rests on a held price: on the chain's own prices in force at each block, ${R.int('hit_t', hit.length, 'mainnet lock accounts reaching L ≥ 1')} of the ${R.int('main_t', mainnet.length, 'mainnet lock accounts')} mainnet lock accounts go underwater inside EV-1`,
      claim: `${R.int('hit', hit.length, 'mainnet lock accounts reaching L ≥ 1 on the Chainlink round in force at each block')} of the ${R.int('main', mainnet.length, 'mainnet lock accounts')} mainnet accounts the spec holds in the monotone lock reach L ≥ 1 on the Chainlink round in force at each block inside EV-1; they carry ${R.usd('hit_census', sum(hit.map((x) => x.censusClosed)), 'Σ census closed of those')} of the lock bucket's ${R.usd('lock_census', lockCensus, 'Σ census closed of the lock accounts')} of census sales. ` +
        `At L ≥ 1 the seize-all close skips the monotone check, so on those prices the spec would close them, not hold them. RESULTS.md's own refutation test for the lock ("a price series for AAVE on Oct 10 takes it to L ≥ 1 inside the grid") is met.`,
      how_why: `The census minute grid carries prices for ETH, BTC and stETH only, so ${R.int('flat', I.hyp.e1SpecRaw.filter((h) => !h.result.census_compat.excluded && h.result.spec.outcome === 'held-raised-ltv-lock' && h.result.flat_path).length, 'lock rows with result.flat_path = true')} of the ${R.int('lock_n', L.length, 'lock accounts')} lock accounts run on a held price (E1_NO_SERIES_PATH): their LTV never moves, so the lock never ends. ` +
        'The monotone check blocks partial sales only below L = 1; at L ≥ 1 the seize-all close skips it (spec §3.2, OQ-12). ' +
        'A block\'s price is the round in force at its end (spec §4.1, §7.2): a round that a later round replaces inside the same block never priced anything Aave or a keeper could act on, so it is not used. ' +
        `The largest account (AAVE/USDC, ${R.usd('big_debt', big.debt, 'positions size_usd')} of debt, LTV ${R.dec('big_ltv', big.ltv0, 4, 'pre_total_debt / pre_total_collateral at its first call')} at its first Aave liquidation): ` +
        `the AAVE/USD round in force at that call, posted at block ${big.firstL1!.roundBlock.toLocaleString('en-US')}, was ${R.usdc('big_px', big.firstL1!.px, 'round in force at the first call')}, which puts the held position at LTV ${R.dec('big_lmax', big.lMax!, 4, 'ltv0 × p0 / the lowest price in force')}, and no later price in force inside EV-1 was lower; ` +
        `${R.int('big_dt', big.aaveLmaxAt!.dt, 'seconds from its first to its later Aave call')} s after the first call Aave's own oracle read the same ${R.usdc('big_aave_px', big.aaveLmaxAt!.px, 'coll_price_pre_raw / 1e8 at that call')} (block ${big.aaveLmaxAt!.block.toLocaleString('en-US')}), LTV ${R.dec('big_aave', big.aaveLmax!, 4, 'ltv0 × p0/p × d/d0')}.`,
      evidence: hit.map((x, i) => `${x.key}… (${x.coll}/${x.debtSym}): L ≥ 1 first at block ${x.firstL1!.block.toLocaleString('en-US')} (${hhmmss(x.firstL1!.ts)}), Chainlink ${x.feed} in force ${R.usdc(`hit${i}_px`, x.firstL1!.px, 'round answer in force')}, highest LTV ${R.dec(`hit${i}_l`, x.lMax!, 4, 'ltv0 × p0 / lowest price in force')}, census sold ${R.usd(`hit${i}_c`, x.censusClosed, 'census closed')}`).join('; ') +
        `. The other ${R.int('rest', mainnet.length - hit.length, 'mainnet lock accounts that stay below 1')} mainnet accounts stay below L = 1 on the prices in force (stable collateral, or a price that rose after the call)` +
        (transient.length ? `; ${transient.map((x, i) => `${x.key}… (${x.coll}) touches L ≥ 1 only on a round replaced inside its block (${R.usdc(`tr${i}_px`, x.anyLogMin!.px, 'transient round answer')} at block ${x.anyLogMin!.block.toLocaleString('en-US')}, replaced by ${R.usdc(`tr${i}_rep`, x.anyLogMin!.replacedBy!, 'the block\'s last round')}), so it stays at LTV ${R.dec(`tr${i}_l`, x.lMax!, 4, 'highest LTV on prices in force')}`).join('; ')}` : '') +
        `; the ${R.int('off', L.length - mainnet.length, 'non-mainnet lock accounts')} on Arbitrum and Optimism have no chain prices in this repo.`,
      refute: 'A re-run of the spec engine on these Chainlink rounds (in force at each block) in which the AAVE/USDC account is still held at the grid end; or Aave\'s own AAVE price at blocks after its first call staying above the level that gives L = 1.',
      scope: 'This does not re-run the spec engine on the real path; it shows the held-price assumption fails for the accounts that carry most of the lock bucket. On a real path those accounts would be closed whole, with bad debt where L > 1, so the E1 mechanism correction could change sign. Treat E1-3\'s lock bucket as not established.',
      filters: [
        { what: 'lock accounts', table: 'data/hypotheses.csv.gz', filter: 'gate1:raw:spec rows, census_compat.excluded = false, spec.outcome = held-raised-ltv-lock' },
        { what: 'Aave calls', table: 'data/chain/e1/aave_liquidations', filter: 'user_hash = the account hash (dev salt), all rows' },
        { what: 'prices in force', table: 'data/chain/e1/chainlink_rounds', filter: `feed = <collateral> / USD, kind ∈ {seed, round}; per block the last log; from the round in force at the account's first Aave call to ts ≤ ${end}` },
      ],
    };
  }));
  return out;
}

export function gapClaims(I: Inputs): Claim[] {
  const out: Claim[] = [];
  const calls4 = memBase(I, 'EV-4').filter((r) => !r.infeasible && r.n_calls > 0);

  out.push(mkClaim('G-1', 'gaps', 'The monotone check locks partial sales in a band below 100% LTV, and on small positions it also blocks a cure that would pay the stipend', CB_MASTER, (R) => {
    const band = (m: number): number => (1 + m) / (2 + LIQ_FEE_DEPLOY);
    const baseRaised = I.rep.base.filter((r) => r.return_leg === 'master' && r.rate_scenario === 'MR-CODE' && r.bound !== 'worst' && !r.infeasible && r.raised_ltv_revert).length;
    const worstRaised = I.rep.base.filter((r) => r.bound === 'worst' && !r.infeasible && r.raised_ltv_revert && !r.cured && (r.event_id === 'EV-4' || r.event_id === 'EV-4s')).length;
    const e1Lock = I.hyp.e1SpecRaw.filter((h) => !h.result.census_compat.excluded && h.result.spec.outcome === 'held-raised-ltv-lock').length;
    return {
      claim: `With no recall (E = 0), no partial sale can commit above L = (1 + ref)/(2 + liqFee): ${R.pct('b96', band(0.96), 1, '(1 + 0.96)/(2 + 0.01)')} at the 96% no-delay line and ${R.pct('b88', band(0.88), 1, '(1 + 0.88)/(2 + 0.01)')} at 88%. A position in that band cannot be partly liquidated until L ≥ 1, where the seize-all close skips the check. ` +
        `In the data the check holds ${R.int('e1', e1Lock, 'E1 included lock accounts')} Oct 10 census accounts (E1-3, but see E1-4) and reverts ${R.int('worst', worstRaised, 'E4/EV-4s worst-side uncured raised_ltv_revert rows')} small-position buffer-only cures on the E4 worst side (E4-6); it trips ${R.int('base', baseRaised, 'base-side raised_ltv_revert rows, master MR-CODE')} base-side E4 or E3 replays.`,
      how_why: 'Any call that changes the position reverts `LiquidationRaisedLtv` if post-call D/C exceeds pre-call D/C (Cdp.sol:2494-2499; owner-ruled 2026-09-17), and the recall rolls back with it (Cdp.sol:2370). ' +
        `With E = 0 a sale raises D/C when its haircut per repaid dollar (keeper ramp min((L − ref)/L, ${R.pct('cap', FEE_RAMP_CAP, 0, 'FEE_RAMP_CAP')}), + liqFee ${R.pct('liq', LIQ_FEE_DEPLOY, 0, 'LIQ_FEE_DEPLOY')} + stipend, LiquidationEngine.sol:1821-1835) exceeds 1/L − 1; the ramp grows with L, so ramp + liqFee alone reach the bound at (1 + ref)/(2 + liqFee) (spec §3.2) while the ramp is below its cap, which holds at both lines here (the cap binds only above L = ref/(1 − cap)). ` +
        'A recall relaxes the bound, but on today\'s code a mid-window partial recall is rolled back (OQ-2), so it helps only inside the selling call.',
      evidence: 'E1: hypotheses gate1:raw:spec rows with spec.outcome = held-raised-ltv-lock (LTV 0.83–0.94 against census lines 0.49–0.77, MANIFEST validations.e1_correction_buckets.lock). E4 worst side: the 246 rows of E4-6 mechanism A.',
      refute: 'A selling call above the band that commits with E = 0 and zero slippage; or a fee-free re-run of a lock account that still reverts (MANIFEST shows all 22 sell fee-free).',
      scope: 'Owner (2026-10-04, OQ-12): "removing that invariant removes a safety check"; the check stays. What to do with positions in the band, and whether to commit the recall alone when the sale fails the check, are open (OQ-12 (a), (b)). The check exists on master only; a carry line keeps it (B18).',
      filters: [
        { what: 'base-side reverts', table: 'data/replays.csv.gz', filter: 'protocol = membrane, event_id ∈ {EV-4, EV-4s, EV-3}, baseline, 1x, back, TM-unbound, return_leg = master, rate_scenario = MR-CODE, bound ≠ worst, raised_ltv_revert = true' },
        { what: 'E1 lock', table: 'data/hypotheses.csv.gz', filter: 'gate1:raw:spec, census_compat.excluded = false, spec.outcome = held-raised-ltv-lock' },
      ],
    };
  }));

  out.push(mkClaim('G-2', 'gaps', 'Small positions pay a much larger share in fees, because the fee base has a floor and the stipend is fixed', CB_MASTER, (R) => {
    const share = (r: Rep): number => (collFees(r) + r.transmuter_fee_usd) / r.size_usd;
    const small = calls4.filter((r) => r.size_usd < 2 * LIQ_DEBT_MINIMUM_DEPLOY);
    const big = calls4.filter((r) => r.size_usd >= 100_000);
    const floor = calls4.filter((r) => r.r_liq_usd === LIQ_DEBT_MINIMUM_DEPLOY);
    const ff = I.manifest.validations.e1_correction_buckets.feeFirst;
    const w = [...floor].sort((a, b) => a.r_cure_usd! - b.r_cure_usd! || a.replay_id.localeCompare(b.replay_id))[0]!;
    return {
      title: `Small positions pay a much larger share in fees: a median ${R.pct('small_t', med(small.map(share)), 2, 'median fee share, D < 4,000')} of debt under ${R.usd('cut_t', 2 * LIQ_DEBT_MINIMUM_DEPLOY, '2 × liqDebtMinimum')}, against ${R.pct('big_t', med(big.map(share)), 2, 'median fee share, D ≥ 100,000')} above ${R.usd('big_cut_t', 100_000, 'size band edge')}`,
      claim: `On the EV-4 base cures, fees (keeper, stipend, protocol and the master Transmuter fee) are a median ${R.pct('small', med(small.map(share)), 2, 'median fee share, D < 4,000')} of the debt for the ${R.int('small_n', small.length, 'base calls with D < 4,000')} call-replays under ${R.usd('cut', 2 * LIQ_DEBT_MINIMUM_DEPLOY, '2 × liqDebtMinimum')} of debt and ${R.pct('big', med(big.map(share)), 2, 'median fee share, D ≥ 100,000')} for the ${R.int('big_n', big.length, 'base calls with D ≥ 100,000')} at ${R.usd('big_cut', 100_000, 'size band edge')} or more. ` +
        `On Oct 10, ${R.int('e1_small', ff.debtBelowFloorRows, 'validations.e1_correction_buckets.feeFirst.debtBelowFloorRows')} of the ${R.int('e1_fb', ff.rows, 'feeFirst.rows')} census accounts that ended in bad debt because fees came first carried less than ${R.usd('floor', LIQ_DEBT_MINIMUM_DEPLOY, 'LIQ_DEBT_MINIMUM_DEPLOY')} of debt.`,
      how_why: `On a curing recall the fee base is min(R_liq after the minimum rule, E) (LiquidationEngine.sol:1645-1656, 2713-2729). The minimum rule lifts R_liq to dMin = max(${R.int('dmin', LIQ_DEBT_MINIMUM_DEPLOY, 'LIQ_DEBT_MINIMUM_DEPLOY')} CDT, 50 × stipend) (DeployFullSystem.s.sol:486), and repays the whole debt below twice that; ` +
        `the protocol fee is ${R.pct('liq', LIQ_FEE_DEPLOY, 0, 'LIQ_FEE_DEPLOY')} of that base and the stipend is a fixed ${R.usd('stip', STIPEND_REF_USD, 'STIPEND_REF_USD')} at 5 gwei (LiquidationEngine.sol:447-454). So a cure of a few dollars still pays about ${R.usd('min_fee', STIPEND_REF_USD + LIQ_FEE_DEPLOY * LIQ_DEBT_MINIMUM_DEPLOY, 'stipend + liqFee × 2,000')} before the keeper ramp, and the Transmuter fee is ${R.pct('tmf', TM_USAGE_FEE_DEPLOY, 0, 'TM_USAGE_FEE_DEPLOY')} of the whole recall, not of R_cure.`,
      evidence: `${R.int('floor_n', floor.length, `base calls with r_liq_usd = ${LIQ_DEBT_MINIMUM_DEPLOY}`)} of the ${R.int('n', calls4.length, 'base calls')} base call-replays have r_liq_usd = ${LIQ_DEBT_MINIMUM_DEPLOY} (the minimum rule set the fee base). ` +
        `Worked row (the smallest R_cure among them, replay ${w.replay_id}): ${R.usdc('w_d', w.size_usd, 'size_usd')} of debt, R_cure ${R.usdc('w_rc', w.r_cure_usd!, 'r_cure_usd')}, ${R.usdc('w_fees', collFees(w), 'keeper + stipend + protocol')} from collateral plus ${R.usdc('w_tm', w.transmuter_fee_usd, 'transmuter_fee_usd')} of Transmuter fee.`,
      refute: 'A base cure with debt under twice the minimum whose protocol fee is below liqFee times the smaller of its debt and its recall; or a fee base above min(R_liq, E) on a cure.',
      scope: 'Deploy values on master (src/membrane/params.ts: LIQ_FEE_DEPLOY, STIPEND_REF_USD at 5 gwei basefee, LIQ_DEBT_MINIMUM_DEPLOY). The owner\'s 2026-09-17 fee ruling (keeper fee from M on every path, stipend removed, D16) is on an unmerged branch and would change these numbers.',
      filters: [{ what: 'base calls', table: 'data/replays.csv.gz', filter: `${F_BASE('EV-4')}, n_calls > 0; size bands on size_usd` }],
    };
  }));

  out.push(mkClaim('G-3', 'gaps', 'Many replays start above B, which is feasible only because B is not a borrow limit on master', CB_MASTER, (R) => {
    const ab = I.rep.aboveB;
    const baseAbove = calls4.filter(aboveB).length;
    const P = e4Pairs(I);
    const fall = 1 - P.pxMin / P.px0;
    return {
      title: `${R.int('above_t', ab.above, 'feasible E4/E3 Membrane rows with ltv > m − 0.03')} of ${R.int('rows_t', ab.rows, 'feasible E4/E3 Membrane rows')} feasible E4 and E3 replays start above B = M − 3pp, which is feasible only because B is not a borrow limit on master`,
      claim: `${R.int('above', ab.above, 'feasible E4/E3 Membrane rows with ltv > m − 0.03')} of the ${R.int('rows', ab.rows, 'feasible E4/E3 Membrane rows, bound ≠ worst')} feasible E4 and E3 Membrane replays start at an LTV above B = M − 3pp, and ${R.int('base_above', baseAbove, 'EV-4 base calls above B')} of the ${R.int('base_n', calls4.length, 'EV-4 base calls')} EV-4 base cures (E4-2) are among them. ` +
        'They exist only because on master a borrower can borrow up to M and be liquidated on the next accrual tick. ' +
        `With borrowing limited at B none of the E4 counterparts would have breached on the market oracle: from B a position reaches M only after a fall of 0.03/M, at least ${R.pct('need', 0.03 / 0.96, 2, '0.03 / 0.96')}, and the oracle fell at most ${R.pct('fall', fall, 2, '1 − oracle low / t0')}.`,
      how_why: '`increaseDebt` and `withdraw` check D/C ≤ M, not B (Cdp.sol:2008, 1852; OQ-16, filed as "FILED, NOT FIXED" in commit fc92ed4f). B is only the sale target and the recall-only fee base. A same_ltv counterpart copies the loop\'s LTV, so a loop near its own line becomes a counterpart between B and M.',
      evidence: 'Counted while streaming data/replays.csv.gz: protocol = membrane, event_id ∈ {EV-4, EV-4s, EV-3}, infeasible = false, bound ≠ worst, m_value set; above when ltv > m_value − 0.03 (the RESULTS.md L₀ > B rule).',
      refute: 'A borrow or withdrawal that master 32056e97 rejects while D/C stays at or below M but above B (Cdp.increaseDebt / Cdp.withdraw at Cdp.sol:2008, :1852 check D/C ≤ M); such a check would make these rows infeasible. No replay in this release models a borrow limit at B (its policy_scenario is not built).',
      scope: 'If the owner limits borrowing at B (OQ-16), these rows become infeasible and the cure counts shrink to the counterparts that start at or below B. 93% (B at the 96% line) is not a borrow limit today; do not present it as one.',
      filters: [{ what: 'feasible rows', table: 'data/replays.csv.gz', filter: 'protocol = membrane, event_id ≠ EV-1, infeasible = false, bound ≠ worst, m_value ≠ null' }],
    };
  }));

  out.push(mkClaim('G-4', 'gaps', 'What the dataset cannot show yet, and what may not be published', `${CB_MASTER}; carry rows: ${CB_CARRY}`, (R) => {
    const salt = I.manifest.wallet_hash_salt as Record<string, any>;
    const v = I.hyp.verdicts;
    return {
      claim: `Five things are untested: a venue that freezes and loses money (E2, the Stream xUSD collapse, is not pulled); recall on Oct 10 (every E1 replay has E = 0); a frozen venue during a USD price fall (E3-4); bbqUSDC after t0 + 600 blocks (only a best/worst pair, E4-6); and a real DeploymentVault (the buffer is the §6.1 synthetic layout). ` +
        `No cell passes the clean-story test: E4 has ${R.int('e4_nm', v.e4?.near_miss ?? 0, 'hypotheses e4 near_miss')} near_miss cells and E3 ${R.int('e3_nm', v.e3?.near_miss ?? 0, 'hypotheses e3 near_miss')}, but none can pass until the owner signs a one-sentence story.`,
      how_why: 'E2 needs vault and market ids per chain (MQ-7). E1 builds no recall venue (no sUSDe DV can exist, B3; no USDC CuratorVault was built for E1). E3\'s P0 oracle is always safe by spec (§8.2) and the USD collateral did not move. ' +
        'The clean-story test (spec §11) needs Real, Material, Honest and an owner-signed One sentence; the release drafts none, so the best a cell can reach is near_miss.',
      evidence: `data/events.csv: EV-2 blocks are slot-time estimates and no EV-2 replay exists. MANIFEST wallet_hash_salt: source "${salt.source}", publishable ${salt.publishable}. Hypotheses verdict counts per event (E1: ${R.int('e1_inc', v.e1?.incomplete ?? 0, 'hypotheses e1 incomplete')} incomplete, ${R.int('e1_miss', v.e1?.miss ?? 0, 'hypotheses e1 miss')} miss).`,
      refute: 'An EV-2 replay row, an E1 row with recalled_usd > 0, or a hypotheses row with verdict = pass in this release.',
      scope: 'Every wallet hash in data/ and site/data/ uses the repo\'s dev salt, which is not private: rebuild with RCD_SALT before publishing anything per wallet (OQ-10). The page publishes aggregates and the short hash prefixes of a few worked rows only for review.',
      filters: [
        { what: 'verdicts', table: 'data/hypotheses.csv.gz', filter: 'hyp_id not starting gate1:, by verdict' },
        { what: 'salt', table: 'data/MANIFEST.json', filter: 'wallet_hash_salt' },
      ],
    };
  }));
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Candidate one-sentence stories (spec §11 "One sentence"): drafts for the owner to sign or reject
// ---------------------------------------------------------------------------------------------------------------

export interface Story {
  id: string; sentence: string; words: number; number_text: string;
  hyp_id: string; cell_key: string; tested_cell_key: string; verdict: string;
  cell: string; number_source: string; mechanism: string; evidence: string; refute: string; beside: string; code_base: string;
  numbers: Record<string, NumRec>;
}
/** Numeric tokens of a sentence (digits with separators, %, $, bps). */
export function numericTokens(s: string): string[] {
  return [...s.matchAll(/[$+−-]?\d[\d,]*(?:\.\d+)?(?:%| bps|×)?/g)].map((m) => m[0]);
}
const wordCount = (s: string): number => s.trim().split(/\s+/).length;

export function stories(I: Inputs): Story[] {
  const P = e4Pairs(I);
  const liqKeys = new Set(P.pairs.map((p) => p.key));
  const pairBy = new Map(P.pairs.map((p) => [p.key, p]));
  const cellMembers = new Map<string, Set<string>>();
  const cellRows = new Map<string, Rep[]>();
  for (const r of I.rep.salr) {
    if (r.rate_scenario !== 'MR-DESIGN-a-seed' || r.ov_scenario !== 'ov0') continue;
    const s = cellMembers.get(r.cell_key) ?? new Set(); s.add(r.member!); cellMembers.set(r.cell_key, s);
    const a = cellRows.get(r.cell_key) ?? []; a.push(r); cellRows.set(r.cell_key, a);
  }
  const e4 = I.hyp.nearMissSeed.filter((h) => h.result.event === 'EV-4' && h.result.oracle === 'incumbent' && h.result.return_leg === 'master' && h.result.bound === 'none' && h.result.breached_members > 0);
  const liqIn = (h: HypRow): string[] => [...(cellMembers.get(h.result.tested_cell_key) ?? [])].filter((m) => liqKeys.has(m));
  const byLiq = [...e4].sort((a, b) => liqIn(b).length - liqIn(a).length || b.result.breached_members - a.result.breached_members || b.result.material.margin_bps - a.result.material.margin_bps || a.hyp_id.localeCompare(b.hyp_id));
  const s96 = byLiq.filter((h) => h.result.window_class === 'no_delay' && h.result.m_value === 0.96 && h.result.ltv_map === 'same_buffer')[0]!;
  const top = s96;
  const byMargin = byLiq.filter((h) => h.result.window_class === 'delayed_w04' && h.result.m_value === 0.9 && h.result.ltv_map === 'same_buffer')[0]!;
  const e3 = I.hyp.nearMissSeed.filter((h) => h.result.event === 'EV-3' && h.result.return_leg === 'master' && h.result.venue === E3_AAVE_USDC);
  const e3Big = [...e3].sort((a, b) => b.result.members - a.result.members || b.result.material.margin_bps - a.result.material.margin_bps || a.hyp_id.localeCompare(b.hyp_id))[0]!;
  const e3Call = e3.filter((h) => h.result.breached_members > 0).sort((a, b) => a.hyp_id.localeCompare(b.hyp_id))[0]!;
  const cellText = (r: Record<string, any>): string => `${r.event} ${String(r.cluster).replace(/\/(morpho-blue|aave-v3):1:0x[0-9a-f]+/, '')} · ${r.window_class} ${r.m_value} ${r.ltv_map} · ${r.oracle} oracle · ${r.return_leg} · MR-DESIGN-a-seed ov0 · venue ${String(r.venue).split(':')[0]}`;
  const honest = (R: Reg, r: Record<string, any>, pre: string): string =>
    `Beside it (spec §11 Honest; §14): exposed slice X median ${R.usd(`${pre}_x`, r.exposed_usd.median, 'cell result exposed_usd.median')}; fees from collateral median ${R.usd(`${pre}_fees`, r.fees_usd.median ?? 0, 'cell result fees_usd.median')}` +
    (r.transmuter_fee_usd?.median !== undefined ? ` plus the master Transmuter fee median ${R.usd(`${pre}_tm`, r.transmuter_fee_usd.median ?? 0, 'cell result transmuter_fee_usd.median')} (1–5% on the recall conversion; 0 on carry)` : '') +
    `; calm gap ${R.bps(`${pre}_gap`, r.calm_gap_bps_yr.median, 'cell result calm_gap_bps_yr.median')}/yr; ΔSALR ${R.bps(`${pre}_ds`, r.delta_salr_bps.median, 'cell result delta_salr_bps.median')} under MR-DESIGN-a-seed (a design scenario, not code). ` +
    `Code base ${CB_MASTER}. ${r.breached_members > 0 ? 'Recall pulls up to the whole debt, so a cured position is de-levered, not restored. ' : ''}${r.l0_above_b_replays > 0 ? `${R.int(`${pre}_ab`, r.l0_above_b_replays, 'cell result l0_above_b_replays')} of ${R.int(`${pre}_rep`, r.replays, 'cell result replays')} replays start above B, feasible only because B is not a borrow limit on master. ` : ''}The event is a scenario, not a probability.`;
  const out: Story[] = [];
  const mk = (id: string, h: HypRow, build: (R: Reg) => Omit<Story, 'id' | 'words' | 'hyp_id' | 'cell_key' | 'tested_cell_key' | 'verdict' | 'cell' | 'code_base' | 'numbers'>): void => {
    const R = new Reg(id);
    const b = build(R);
    const toks = numericTokens(b.sentence);
    if (toks.length !== 1 || toks[0] !== b.number_text) throw new Error(`${id}: the sentence must hold exactly one number (${toks.join(', ')})`);
    out.push({ id, ...b, words: wordCount(b.sentence), hyp_id: h.hyp_id, cell_key: h.cell_key, tested_cell_key: h.result.tested_cell_key, verdict: 'near_miss', cell: cellText(h.result), code_base: CB_MASTER, numbers: R.nums });
  };

  mk('S1', s96, (R) => {
    const r = s96.result;
    // E4-6 mechanism A on this cell: with bbqUSDC frozen the recall is the DV idle net of the fee (2.475% of D on master).
    const s1Calls = (cellRows.get(r.tested_cell_key) ?? []).filter((x) => x.n_calls > 0);
    const s1Rev = s1Calls.filter((x) => { const e = 0.025 * (1 - TM_USAGE_FEE_DEPLOY) * x.size_usd; return STIPEND_REF_USD + LIQ_FEE_DEPLOY * e > e / ((x.m_value! * x.size_usd) / (x.size_usd - x.r_cure_usd!)); });
    const x = R.usd('x', r.exposed_usd.max, 'cell result exposed_usd.max');
    return {
      sentence: `When August's PT-reUSD oracle dip liquidated Morpho loops, Membrane's recall cured every breached counterpart in this cluster, selling ${x} of collateral.`,
      number_text: x, number_source: `hypotheses ${s96.hyp_id} result.exposed_usd.max (and cured_replays = breached_replays = ${r.breached_replays})`,
      mechanism: `The cell's ${R.int('br', r.breached_members, 'breached_members')} breached members include ${R.int('liq', liqIn(s96).length, 'members Morpho liquidated')} that Morpho liquidated; each recall converted 95% of its debt (E4-3) against an R_cure of at most ${R.pct('rc_max', Math.max(...(cellRows.get(r.tested_cell_key) ?? []).filter((x) => x.n_calls > 0).map((x) => x.r_cure_usd! / x.size_usd)), 2, 'max r_cure / D over the cell\'s call-replays')} (E4-5), so the recall-only lane cured on the first call (E4-2). No class line on this oracle sold.`,
      evidence: `Cell ${r.tested_cell_key}: ${R.int('cur', r.cured_replays, 'cured_replays')} of ${R.int('brr', r.breached_replays, 'breached_replays')} breached replays cured, exposed_usd max ${x}, landing LTV median ${R.dec('land', r.landing_ltv.median, 4, 'landing_ltv.median')}.`,
      refute: 'A replay in this cell with exposed_usd > 0, or a base-side call in it whose recall falls short of its R_cure.',
      beside: honest(R, r, 'h') + ` The sentence holds on the base venue side only: with bbqUSDC frozen (the worst side, E4-6) a buffer-only recall cannot pay the stipend on small positions, and the stipend inequality predicts a revert for ${R.int('s1_rev', s1Rev.length, 'call-replays of the cell the stipend inequality predicts to revert with bbqUSDC frozen')} of this cell's ${R.int('s1_calls', s1Calls.length, 'call-replays of the cell')} call-replays` + (s1Rev.length ? ` (debt up to ${R.usdc('s1_rev_d', Math.max(...s1Rev.map((x) => x.size_usd)), 'max size_usd among them')}).` : '.'),
    };
  });

  mk('S2', top, (R) => {
    const r = top.result;
    const ms = liqIn(top).map((k) => pairBy.get(k)!);
    const share = med(ms.map((p) => p.incentive / p.equity));
    const t = R.pct('share', share, 0, 'median incentive / equity of the cell\'s liquidated members (data/chain/e4/liquidations, positions)');
    return {
      sentence: `In August's PT-reUSD dip, Morpho's liquidation bonus took a median ${t} of this cluster's liquidated loops' equity; their Membrane counterparts were cured by recall instead.`,
      number_text: t, number_source: `median over the ${ms.length} liquidated members of cell ${r.tested_cell_key}: Σ incentive_usd / (size/ltv − size)`,
      mechanism: 'Morpho pays the liquidator 2.6167% of the repaid debt in collateral and allows a full close at HF < 1 (E4-1); a loop owes about 9 times its equity, so the bonus is about a quarter of the equity. The counterpart holds only the equity and was cured by recall with no sale (E4-2).',
      evidence: `The cell's liquidated members: ${R.int('n', ms.length, 'liquidated members in the cell')}; their Liquidate logs repaid ${R.usd('rep', sum(ms.map((p) => p.repaid)), 'Σ repaid')} with ${R.usd('inc', sum(ms.map((p) => p.incentive)), 'Σ incentive')} of incentive.`,
      refute: 'A liquidated member whose incentive / equity differs from LIF − 1 times its debt / equity; or a counterpart in the cell that sold collateral.',
      beside: honest(R, r, 'h') + ' The counterpart pays fees on a cure; the bonus is a liquidation cost, the fees are not zero.',
    };
  });

  mk('S3', byMargin, (R) => {
    const r = byMargin.result;
    const t = R.pct('ds', r.delta_salr_bps.median / 1e4, 0, 'cell result delta_salr_bps.median / 10,000');
    return {
      sentence: `Through August's PT-reUSD dip, this cluster's Membrane counterparts ended a median ${t} of equity ahead of the same Morpho loops.`,
      number_text: t, number_source: `hypotheses ${byMargin.hyp_id} result.delta_salr_bps.median (${R.bps('ds_bps', r.delta_salr_bps.median, 'cell result delta_salr_bps.median')}), as a share of equity`,
      mechanism: 'Mostly leverage and the liquidation bonus, not recall (E4-9): the loop carries about 1/(1 − L) times the PT exposure and paid the LIF on its whole debt when liquidated; the counterpart holds the equity only.',
      evidence: `Material margin ${R.bps('margin', r.material.margin_bps, 'cell result material.margin_bps')} (worst MR-DESIGN sibling) over the cluster's holding period; ${R.int('m', r.members, 'cell members')} members, ${R.int('liq', liqIn(byMargin).length, 'members Morpho liquidated')} of them liquidated by Morpho. Class: the owner-path delayed class at M = 90% (8 h timer), where every breach here cured on the first call, so no timer was armed.`,
      refute: 'A re-run at equal leverage (the counterpart posting the loop\'s whole collateral) that keeps the median near this value would show the gap is not leverage; a sibling scenario with a negative median would fail Material.',
      beside: honest(R, r, 'h') + ' A reader may hear this as "recall saved this much equity"; it did not: say it is leverage plus the bonus.',
    };
  });

  mk('S4', e3Big, (R) => {
    const r = e3Big.result;
    const t = R.bps('ds', r.delta_salr_bps.median, 'cell result delta_salr_bps.median');
    return {
      sentence: `Through April's Aave USDC lock, this cluster's Membrane sUSDe counterparts under the seed-rate design ended ${t} of equity ahead of the same Aave loops.`,
      number_text: t, number_source: `hypotheses ${e3Big.hyp_id} result.delta_salr_bps.median`,
      mechanism: 'The lock raised the loops\' borrow rate on about 9 times their equity, while the counterparts\' deployed principal earned the same high supply rate against a 1% seed charge (E3-3). No counterpart in this cell breached: it is a carry story, not a recall story.',
      evidence: `${R.int('m', r.members, 'cell members')} members, ${r.breached_members} breached; calm gap ${R.bps('gap', r.calm_gap_bps_yr.median, 'calm gap')}/yr has the same sign, so Material holds for any holding period.`,
      refute: 'MR-DESIGN-a-track or ova siblings with a negative median; or a time-weighted supply rate below the a-seed charge.',
      beside: honest(R, r, 'h') + ' "Seed-rate design" is MR-DESIGN-a-seed: a = 1% on deployed debt, a design built on neither code base. Never say the spread cannot go negative; no bond pays a negative spread.',
    };
  });

  mk('S5', e3Call, (R) => {
    const r = e3Call.result;
    const cd = (jp(I.e3m, 'q2.cure_dependence') as any[])[1];
    const c5 = jp(I.e3m, 'q2.calls.5');
    if (c5.member_key8 !== cd.member_key8 || c5.fill !== 'back') throw new Error('S5: q2.calls[5] is not this member\'s back call');
    const t = R.usd('rcure', cd.r_cure, E3J('q2.cure_dependence.1.r_cure'));
    return {
      sentence: `During April's Aave USDC lock, a breached Membrane counterpart needed ${t} to cure; its vault's idle cash covered that before Aave was asked.`,
      number_text: t, number_source: E3J('q2.cure_dependence.1.r_cure'),
      mechanism: 'The DeploymentVault pays its idle USDC before touching Aave, and R_cure was far below it (E3-2); a re-run with zero Aave liquidity still cures.',
      evidence: `DV idle USDC ${R.usdc('idle', cd.dv_idle_usdc, E3J('q2.cure_dependence.1.dv_idle_usdc'))}; the recall still pulled up to the whole debt where Aave paid (back: E3-2), de-levering the position. Cell ${r.tested_cell_key}: ${r.breached_members} breached member.`,
      refute: 'A zero-liquidity re-run of this call that does not cure, or an R_cure above the DV idle USDC net of the fee.',
      beside: honest(R, r, 'h') + ' One member in one cell: a looper may hear "Membrane always cures from cash"; the buffer covers only small breaches (L_call ≤ 1.025·M, E3-4). ' +
        `The pool was not frozen for this call: under the back fill rule (after a same-block repay) Aave also paid ${R.usdc('s5_aave', c5.sources.external_venue, E3J('q2.calls.5.sources.external_venue'))} in the same call, so the recall de-levered the position; under front it paid $0 and the idle cash alone cured.`,
    };
  });
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Chart datasets (site/data/*.json)
// ---------------------------------------------------------------------------------------------------------------

export interface Dataset {
  id: string; title: string; description: string; code_base: string;
  units: Record<string, string>; source_filter: string[];
  columns: string[]; rows: (string | number | boolean | null)[][];
  extra?: Record<string, unknown>;
}
const r6 = (x: number | null): number | null => (x === null ? null : round(x, 6));
const r2 = (x: number): number => round(x, 2);

/** Outcome class of one Membrane replay row (dataset a). */
export function outcomeOf(r: Pick<Rep, 'n_calls' | 'cured' | 'exposed_usd' | 'recalled_usd' | 'raised_ltv_revert'>): 'never_breached' | 'cured_recall_alone' | 'recall_then_sale' | 'sold_without_recall' | 'monotone_lock' | 'armed_open' {
  if (r.n_calls === 0) return 'never_breached';
  if (r.exposed_usd > 0) return r.recalled_usd > 0 ? 'recall_then_sale' : 'sold_without_recall';
  if (r.cured) return 'cured_recall_alone';
  if (r.raised_ltv_revert) return 'monotone_lock';
  return 'armed_open';
}
const OUTCOMES = ['never_breached', 'cured_recall_alone', 'recall_then_sale', 'sold_without_recall', 'monotone_lock', 'armed_open'] as const;

function dsOutcomes(I: Inputs): Dataset {
  const rows: Dataset['rows'] = [];
  const P = e4Pairs(I);
  const liq4 = new Map(P.pairs.map((p) => [p.key, p.incentive]));
  const liq4s = new Map(I.rep.incumbent.filter((r) => r.event_id === 'EV-4s' && r.n_calls > 0).map((r) => [r.member!, r.liq_discount_usd]));
  const push = (event: string, venue: string, oracle: string, wc: string, m: number | null, lm: string, side: string, rs: Rep[], incMap: Map<string, number> | null, incNote: [number, number] | null): void => {
    const feas = rs.filter((r) => !r.infeasible);
    const members = new Set(feas.map((r) => r.member));
    const cnt = Object.fromEntries(OUTCOMES.map((o) => [o, 0])) as Record<string, number>;
    for (const r of feas) cnt[outcomeOf(r)]!++;
    const incM = incMap ? [...members].filter((k) => k !== null && incMap.has(k)) : [];
    rows.push([event, venue, oracle, wc, m, lm, side, members.size, feas.length, ...OUTCOMES.map((o) => cnt[o]!),
      r2(sum(feas.map((r) => r.exposed_usd))), r2(sum(feas.map((r) => collFees(r) + r.transmuter_fee_usd))),
      incNote ? incNote[0] : incM.length, incNote ? r2(incNote[1]) : r2(sum(incM.map((k) => incMap!.get(k!)!)))]);
  };
  const groups = new Map<string, Rep[]>();
  for (const r of I.rep.base) {
    if (r.return_leg !== 'master' || r.rate_scenario !== 'MR-CODE') continue;
    for (const side of ['base', 'worst'] as const) {
      if (side === 'base' && r.bound === 'worst') continue;
      if (side === 'worst' && r.bound === 'best') continue;
      const k = [r.event_id, r.venue_id, r.oracle_id, r.window_class, r.m_value, r.ltv_map, side].join('|');
      const a = groups.get(k) ?? []; a.push(r); groups.set(k, a);
    }
  }
  for (const [k, rs] of [...groups].sort(([a], [b]) => a.localeCompare(b))) {
    const [ev, venue, oracle, wc, m, lm, side] = k.split('|') as [string, string, string, string, string, string, string];
    if (ev === 'EV-3' && side === 'worst') continue; // EV-3 writes no worst side (no call read a held value)
    const inc = ev === 'EV-4' ? liq4 : ev === 'EV-4s' ? liq4s : null;
    push(ev, venue, oracle, wc, Number(m), lm, side, rs, inc, ev === 'EV-3' ? [0, 0] : null);
  }
  // E1 Morpho looper counterparts
  const incM = I.rep.e1.filter((r) => r.protocol === 'morpho' && r.size_usd >= 1000)[0]!;
  const e1m = I.rep.e1.filter((r) => r.protocol === 'membrane' && r.member === incM.member);
  for (const k of [...new Set(e1m.map((r) => `${r.window_class}|${r.m_value}|${r.ltv_map}`))].sort()) {
    const [wc, m, lm] = k.split('|') as [string, string, string];
    push('EV-1', 'none (E = 0)', 'incumbent', wc, Number(m), lm, 'base', e1m.filter((r) => `${r.window_class}|${r.m_value}|${r.ltv_map}` === k), null, [1, incM.liq_discount_usd]);
  }
  // E1 census accounts (hypotheses tier = raw, change = spec): E = 0, sales at the oracle value
  const liqE1 = loadChainTable('e1', 'aave_liquidations');
  const bonusBy = new Map<string, number>();
  for (const l of liqE1) bonusBy.set(l.user_hash, (bonusBy.get(l.user_hash) ?? 0) + l.seized_usd_oracle_pre - l.repaid_usd_oracle_pre);
  const cg = new Map<string, HypRow[]>();
  for (const h of I.hyp.e1SpecRaw) { if (h.result.census_compat.excluded) continue; const k = `${h.result.window_class}|${h.result.group}`; const a = cg.get(k) ?? []; a.push(h); cg.set(k, a); }
  for (const [k, hs] of [...cg].sort(([a], [b]) => a.localeCompare(b))) {
    const [wc, grp] = k.split('|') as [string, string];
    const cnt = Object.fromEntries(OUTCOMES.map((o) => [o, 0])) as Record<string, number>;
    for (const h of hs) {
      const o = h.result.spec.outcome as string;
      cnt[o.startsWith('sold') ? 'sold_without_recall' : o === 'held-raised-ltv-lock' ? 'monotone_lock' : 'armed_open']!++;
    }
    const main = hs.filter((h) => h.cell_key.startsWith('census:mainnet:'));
    rows.push(['EV-1', `census:${grp}`, 'census grid (Chainlink rounds, 1 min)', wc, null, 'same_ltv', 'base', hs.length, hs.length, ...OUTCOMES.map((o) => cnt[o]!),
      r2(sum(hs.map((h) => h.result.spec.membraneClosedUsd))), r2(sum(hs.map((h) => h.result.spec_costs.feesUsd))),
      hs.length, r2(sum(main.map((h) => bonusBy.get(h.cell_key.split(':')[2]!) ?? 0)))]);
  }
  return {
    id: 'outcomes', title: 'Membrane counterpart outcomes per event and class line, with the incumbent\'s liquidations',
    description: 'One row per (event, venue, oracle, window class, M, LTV map, venue side). Counts are replays (one per engine run: master MR-CODE rows; the k_first × k_exp latency grid gives several per member). ' +
      'Outcome classes: never_breached (n_calls = 0); cured_recall_alone (cured, X = 0); recall_then_sale (X > 0 after some recall: the owner\'s "cured with a sale"; in this release it is a cure followed by a second breach that sold); sold_without_recall (X > 0, E = 0: "sold without cure"); monotone_lock (a call reverted LiquidationRaisedLtv and nothing sold); armed_open (an 8 h timer still armed when the window ends). ' +
      'incumbent_* = the members of the row that Morpho liquidated (EV-4: observed Liquidate logs; EV-4s: the rule liquidator) and their liquidation incentive; EV-1 census rows count every account (each was liquidated on Aave) and the Aave bonus on mainnet only (other chains: no chain pull). EV-3: no loop was liquidated.',
    code_base: CB_MASTER,
    units: { feasible_members: 'positions', replays: 'replay rows', x_usd: 'USD of debt repaid by selling collateral (X)', fees_usd: 'USD: keeper + stipend + protocol fee from collateral + Transmuter fee', incumbent_loss_usd: 'USD: liquidation incentive / bonus paid by the borrowers' },
    source_filter: [
      `E4 / EV-4s / EV-3: data/replays.csv.gz protocol = membrane, return_leg = master, rate_scenario = MR-CODE, policy_scenario = baseline, size_line = 1x, fill_rule = back, tm_scenario = TM-unbound; side base = bound ∈ {none, best}, worst = bound ∈ {none, worst}`,
      'incumbent: replays protocol = morpho (EV-4 bound = none observed; EV-4s rule), joined by member (replay_id hash)',
      'EV-1 Morpho: replays event_id = EV-1, protocol = membrane, member = the looper (debt ≥ $1,000)',
      'EV-1 census: hypotheses gate1:raw:spec rows, census_compat.excluded = false, by result.window_class and result.group; bonus: data/chain/e1/aave_liquidations (mainnet)',
    ],
    columns: ['event', 'venue', 'oracle', 'window_class', 'm', 'ltv_map', 'side', 'feasible_members', 'replays', ...OUTCOMES, 'x_usd', 'fees_usd', 'incumbent_liquidated_members', 'incumbent_loss_usd'],
    rows,
  };
}

function dsRc(I: Inputs): Dataset {
  const bins = ['rc_0', 'rc_0_25', 'rc_25_50', 'rc_50_75', 'rc_75_100', 'rc_1', 'no_rc'] as const;
  const bin = (rc: number | null): (typeof bins)[number] => (rc === null ? 'no_rc' : rc === 0 ? 'rc_0' : rc >= 1 ? 'rc_1' : rc < 0.25 ? 'rc_0_25' : rc < 0.5 ? 'rc_25_50' : rc < 0.75 ? 'rc_50_75' : 'rc_75_100');
  const rows: Dataset['rows'] = [];
  const add = (event: string, side: string, rcs: (number | null)[]): void => {
    const c = Object.fromEntries(bins.map((b) => [b, 0])) as Record<string, number>;
    for (const x of rcs) c[bin(x)]!++;
    rows.push([event, side, rcs.length, ...bins.map((b) => c[b]!)]);
  };
  for (const ev of ['EV-4', 'EV-4s', 'EV-3']) for (const side of ['base', 'worst'] as const) {
    if (ev === 'EV-3' && side === 'worst') continue;
    const rs = I.rep.base.filter((r) => r.event_id === ev && r.return_leg === 'master' && r.rate_scenario === 'MR-CODE' && !r.infeasible && r.n_calls > 0 && (side === 'base' ? r.bound !== 'worst' : r.bound !== 'best'));
    add(ev, side, rs.map((r) => r.rc));
  }
  const incM = I.rep.e1.filter((r) => r.protocol === 'morpho' && r.size_usd >= 1000)[0]!;
  add('EV-1 Morpho looper', 'base', I.rep.e1.filter((r) => r.protocol === 'membrane' && r.member === incM.member && !r.infeasible && r.n_calls > 0).map((r) => r.rc));
  add('EV-1 census', 'base', I.hyp.e1SpecRaw.filter((h) => !h.result.census_compat.excluded).map((h) => (h.result.spec.sales > 0 ? 0 : null)));
  return {
    id: 'rc_histogram', title: 'Recall coverage RC = E/(E + X) per event and venue side',
    description: 'RC is the share of the liquidation repayment funded by recall over a replay (spec §4.3): E = recalled CDT written off, X = debt repaid by selling collateral. RC = 1 when every episode cured by recall; 0 when only a sale paid; no_rc when a call happened but neither recall nor a sale committed (a monotone-check revert, or a timer still armed). Call-replays only.',
    code_base: CB_MASTER,
    units: { call_replays: 'replay rows with n_calls > 0 (EV-1 census: included accounts)' },
    source_filter: ['data/replays.csv.gz protocol = membrane, return_leg = master, rate_scenario = MR-CODE, baseline, 1x, back, TM-unbound, infeasible = false, n_calls > 0; every oracle and class line', 'EV-1 census: hypotheses gate1:raw:spec (E = 0: RC 0 when it sold)'],
    columns: ['event', 'side', 'call_replays', ...bins],
    rows,
  };
}

function dsSold(I: Inputs): Dataset {
  const rows: Dataset['rows'] = [];
  const add = (event: string, who: string, population: string, debt: number, sold: number, cost: number): void => {
    rows.push([event, who, population, r2(debt), r2(sold), r2(cost), r2((sold / debt) * 1e6), r2((cost / debt) * 1e6)]);
  };
  const P = e4Pairs(I);
  const liq = loadChainTable('e4', 'liquidations');
  add('EV-4', 'incumbent (Morpho, observed)', `${P.loopers.length} loopers`, sum(P.loopers.map((p) => p.size_usd)), sum(liq.map((l) => l.seized_value_usd)), sum(liq.map((l) => l.incentive_usd)));
  const ev4s = I.rep.incumbent.filter((r) => r.event_id === 'EV-4s');
  add('EV-4s', 'incumbent (Morpho rule, full close at HF < 1)', `${ev4s.length} loopers`, sum(ev4s.map((r) => r.size_usd)), sum(ev4s.map((r) => r.exposed_usd + r.liq_discount_usd)), sum(ev4s.map((r) => r.liq_discount_usd)));
  const mem = (ev: string, side: 'base' | 'worst', oracleOrVenue: (r: Rep) => boolean): Rep[] => I.rep.base.filter((r) => r.event_id === ev && r.return_leg === 'master' && r.rate_scenario === 'MR-CODE' && !r.infeasible && oracleOrVenue(r) && (side === 'base' ? r.bound !== 'worst' : r.bound !== 'best'));
  const addMem = (ev: string, side: 'base' | 'worst', f: (r: Rep) => boolean, label: string): void => {
    const rs = mem(ev, side, f);
    add(ev, `Membrane counterpart (${side} side)`, `${rs.length} replays, ${label}`, sum(rs.map((r) => r.size_usd)), sum(rs.map((r) => r.exposed_usd + r.liq_discount_usd)), sum(rs.map((r) => collFees(r) + r.transmuter_fee_usd + r.liq_discount_usd)));
  };
  for (const ev of ['EV-4', 'EV-4s']) for (const side of ['base', 'worst'] as const) addMem(ev, side, (r) => r.oracle_id === 'incumbent', 'market oracle, every class line');
  const e3inc = I.rep.incumbent.filter((r) => r.event_id === 'EV-3');
  add('EV-3', 'incumbent (Aave, observed)', `${e3inc.length} loops`, sum(e3inc.map((r) => r.size_usd)), 0, 0);
  addMem('EV-3', 'base', (r) => r.venue_id === E3_AAVE_USDC, 'Aave Core USDC venue, every class line');
  const incM = I.rep.e1.filter((r) => r.protocol === 'morpho' && r.size_usd >= 1000)[0]!;
  add('EV-1 Morpho looper', 'incumbent (Morpho, observed)', '1 looper', incM.size_usd, incM.exposed_usd + incM.liq_discount_usd, incM.liq_discount_usd);
  const e1m = I.rep.e1.filter((r) => r.protocol === 'membrane' && r.member === incM.member && !r.infeasible);
  add('EV-1 Morpho looper', 'Membrane counterpart (base side)', `${e1m.length} replays, every class line (E = 0)`, sum(e1m.map((r) => r.size_usd)), sum(e1m.map((r) => r.exposed_usd + r.liq_discount_usd)), sum(e1m.map((r) => collFees(r) + r.liq_discount_usd)));
  // EV-1 census: Aave mainnet incumbent (the census accounts' own LiquidationCalls) vs the spec mechanism
  const inc = I.hyp.e1SpecRaw.filter((h) => !h.result.census_compat.excluded);
  const mainKeys = new Set(inc.filter((h) => h.cell_key.startsWith('census:mainnet:')).map((h) => h.cell_key.split(':')[2]!));
  const liqE1 = loadChainTable('e1', 'aave_liquidations').filter((l) => mainKeys.has(l.user_hash));
  const firstDebt = new Map<string, number>();
  for (const l of [...liqE1].sort((a, b) => a.block - b.block || a.log_index - b.log_index)) if (!firstDebt.has(l.user_hash)) firstDebt.set(l.user_hash, l.pre_total_debt_base);
  add('EV-1 census (mainnet)', 'incumbent (Aave, observed)', `${firstDebt.size} mainnet census accounts`, sum([...firstDebt.values()]), sum(liqE1.map((l) => l.seized_usd_oracle_pre)), sum(liqE1.map((l) => l.seized_usd_oracle_pre - l.repaid_usd_oracle_pre)));
  // keyed by chain and wallet hash: 126 census wallet hashes hold accounts on more than one chain
  const posBy = new Map(I.positions.filter((p) => p.event_id === 'EV-1').map((p) => [p.position_key, p]));
  const debtOf = (h: HypRow): number => { const [, ch, hash] = h.cell_key.split(':') as [string, string, string]; const p = posBy.get(`EV-1:aave:${E1_CHAIN_ID[ch]}:${hash}`); if (!p) throw new Error(`dsSold: no position for ${h.cell_key}`); return p.size_usd; };
  add('EV-1 census', 'Membrane spec mechanism (E = 0)', `${inc.length} included accounts, 4 chains`, sum(inc.map(debtOf)), sum(inc.map((h) => h.result.spec.membraneClosedUsd)), sum(inc.map((h) => h.result.spec_costs.feesUsd)));
  add('EV-1 census', 'census mechanism (membrane-app, reference)', `${inc.length} included accounts, 4 chains`, sum(inc.map(debtOf)), sum(inc.map((h) => h.result.census_compat.membraneClosedUsd)), 0);
  return {
    id: 'sold_per_1m', title: 'Collateral sold per million dollars of debt, incumbent vs Membrane, per event',
    description: 'sold = collateral that left the borrower to repay debt (incumbent: seized collateral value at the oracle; Membrane: X plus any sale discount). cost = what the borrower lost on the liquidation itself (incumbent: liquidation incentive or bonus; Membrane: keeper + stipend + protocol fee + Transmuter fee + sale discount). ' +
      'Per $1M of starting debt of the population named. The Membrane counterpart holds the loop\'s equity, so its debt is about 1/(1 − L) times smaller than the loop\'s; per $1M normalizes that. EV-1 census rows are mostly volatile collateral (rung 5), not loops.',
    code_base: CB_MASTER,
    units: { debt_usd: 'USD', sold_usd: 'USD', cost_usd: 'USD', sold_per_1m_debt: 'USD per million dollars of debt', cost_per_1m_debt: 'USD per million dollars of debt' },
    source_filter: ['EV-4: data/chain/e4/liquidations (all), loopers = replays protocol = morpho EV-4 bound none', 'EV-4s: replays protocol = morpho, event_id = EV-4s', 'Membrane: data/replays.csv.gz master MR-CODE baseline 1x back TM-unbound, infeasible = false (all replays, called or not)', 'EV-3: replays protocol = aave, event_id = EV-3', 'EV-1: replays EV-1 Morpho rows; hypotheses gate1:raw:spec; data/chain/e1/aave_liquidations for the census accounts on mainnet'],
    columns: ['event', 'who', 'population', 'debt_usd', 'sold_usd', 'cost_usd', 'sold_per_1m_debt', 'cost_per_1m_debt'],
    rows,
  };
}

function dsE4Series(I: Inputs): Dataset {
  const t0 = E4_CHAIN_ANCHORS.t0.ts;
  const op = I.oraclePaths.filter((r) => r.event_id === 'EV-4' && r.oracle_id === 'incumbent').sort((a, b) => a.block - b.block);
  const walk = new Map(I.venueState.filter((r) => r.venue_id === BBQUSDC).map((r) => [r.block, r.available_liq as number]));
  const rows: Dataset['rows'] = op.map((r) => [r.block, r.ts - t0, r6(r.price_usd), r6(r.market_px_usd), walk.has(r.block) ? r2(walk.get(r.block)!) : null]);
  const liq = loadChainTable('e4', 'liquidations');
  const calls = memBase(I, 'EV-4').filter((r) => !r.infeasible && r.n_calls > 0);
  const byT = new Map<number, { n: number; max: number; sum: number }>();
  for (const r of calls) { const t = r.t_breach_ts! + Number(r.k_first_s) - t0; const v = byT.get(t) ?? { n: 0, max: 0, sum: 0 }; const a = r.recalled_usd + r.transmuter_fee_usd; v.n++; v.max = Math.max(v.max, a); v.sum += a; byT.set(t, v); }
  return {
    id: 'e4_timeseries', title: 'E4 (Aug 25 2026): the PT market oracle, bbqUSDC\'s withdraw-queue liquidity and the recall asks, t0 − 300 … t0 + 600 blocks and after',
    description: 'rows: one per pulled oracle tick (every block t0 − 300 … t0 + 600, then every 5th block, then hourly). oracle_px = the market oracle (min of 900 s TWAP and 6%/yr linear); market_px = Pendle spot; walk_usd = bbqUSDC queue-walk liquidity at that block (pulled t0 − 300 … t0 + 600 only). extra.liquidations = the Morpho Liquidate logs; extra.recall_asks = Membrane base call-replays grouped by approximate call time (t_breach + k_first): count, largest and summed USDC converted (recalled + Transmuter fee).',
    code_base: `${CB_MASTER} (recall asks); oracle, walk and liquidations observed on chain`,
    units: { t_s: 'seconds from t0 (block 25,829,822, 04:28:35Z)', oracle_px: 'USD per PT', market_px: 'USD per PT', walk_usd: 'USD' },
    source_filter: ['data/oracle_paths.jsonl.gz event_id = EV-4, oracle_id = incumbent', `data/venue_state.jsonl.gz venue_id = ${BBQUSDC}`, 'data/chain/e4/liquidations', `recall asks: ${F_BASE('EV-4')}, n_calls > 0`],
    columns: ['block', 't_s', 'oracle_px', 'market_px', 'walk_usd'],
    rows,
    extra: {
      t0_ts: t0,
      liquidations: { columns: ['block', 't_s', 'market', 'repaid_usd', 'incentive_usd'], rows: liq.map((l) => [l.block, l.ts - t0, l.market, r2(l.repaid_usd), r2(l.incentive_usd)]) },
      recall_asks: { columns: ['t_s', 'call_replays', 'largest_usd', 'sum_usd'], rows: [...byT].sort((a, b) => a[0] - b[0]).map(([t, v]) => [t, v.n, r2(v.max), r2(v.sum)]) },
    },
  };
}

function dsE3Series(I: Inputs): Dataset {
  const t0 = E3_CHAIN_ANCHORS.exploit.ts; const t1 = E3_CHAIN_ANCHORS.end.ts;
  const util = loadChainTable('e3', 'usdc_utilization').filter((u) => u.ts >= t0 - 86_400 && u.ts <= t1);
  const hour = new Map<number, { minAvail: number; maxUtil: number; borrow: number; supply: number }>();
  for (const u of util) {
    const h = Math.floor(u.ts / 3600) * 3600;
    const avail = Number(u.vub_raw) / 1e6;
    const v = hour.get(h) ?? { minAvail: Infinity, maxUtil: 0, borrow: 0, supply: 0 };
    v.minAvail = Math.min(v.minAvail, avail); v.maxUtil = Math.max(v.maxUtil, u.utilization);
    v.borrow = Number(u.variable_borrow_rate_ray) / 1e27; v.supply = Number(u.liquidity_rate_ray) / 1e27;
    hour.set(h, v);
  }
  const usde = new Map(I.oraclePaths.filter((r) => r.event_id === 'EV-3' && r.oracle_id === 'membrane_core').map((r) => [Math.floor(r.ts / 3600) * 3600, r]));
  const rows: Dataset['rows'] = [...hour].sort((a, b) => a[0] - b[0]).map(([h, v]) => [h, r2(v.minAvail), r6(v.maxUtil), r6(v.borrow), r6(v.supply), usde.has(h) ? r6(usde.get(h)!.price_usd) : null, usde.has(h) ? r6(usde.get(h)!.market_px_usd) : null]);
  const locked = util.filter((u) => u.ts >= t0 && u.utilization >= 0.999);
  const calls = (jp(I.e3m, 'q2.calls') as any[]).map((c) => [c.ts, c.member_key8, c.venue, c.leg, c.fill, r2(c.r_cure), r2(c.delivered_cdt), c.cured]);
  return {
    id: 'e3_timeseries', title: 'E3 (Apr 18 – May 10 2026): Aave Core USDC liquidity and utilization, the lock, and the USDe price the Membrane oracle reads',
    description: 'Hourly buckets of the Core USDC reserve at every state-changing block: min_available_usd = the lowest virtualUnderlyingBalance in the hour, max_utilization, and the borrow and supply APR at the hour\'s last state change. usde_twap / usde_mid = the 3,600 s Curve TWAP and the mid of the deepest USDe pool (the shared leg of membrane_core, spec §8.2 P0). extra.lock = the first and last state-changing block in the window at ≥ 99.9% utilization; extra.calls = the 10 Membrane engine runs that called (analysis/e3-mechanism.json q2.calls).',
    code_base: `${CB_MASTER} (calls; carry rows: ${CB_CARRY}); the reserve and prices observed on chain`,
    units: { hour_ts: 'unix seconds (UTC hour start)', min_available_usd: 'USD', max_utilization: 'fraction', borrow_apr: 'APR fraction', supply_apr: 'APR fraction', usde_twap: 'USD', usde_mid: 'USD' },
    source_filter: ['data/chain/e3/usdc_utilization (ts from the exploit − 24 h to the EV-3 end)', 'data/oracle_paths.jsonl.gz event_id = EV-3, oracle_id = membrane_core', 'analysis/e3-mechanism.json q2.calls'],
    columns: ['hour_ts', 'min_available_usd', 'max_utilization', 'borrow_apr', 'supply_apr', 'usde_twap', 'usde_mid'],
    rows,
    extra: {
      exploit_ts: t0, end_ts: t1,
      lock: { threshold: 0.999, first_ts: locked[0]?.ts ?? null, first_block: locked[0]?.block ?? null, last_ts: locked.at(-1)?.ts ?? null, last_block: locked.at(-1)?.block ?? null },
      calls: { columns: ['ts', 'member_key8', 'venue', 'leg', 'fill', 'r_cure_usd', 'delivered_cdt_usd', 'cured'], rows: calls },
    },
  };
}

function dsE1Series(I: Inputs): Dataset {
  const t0 = E1_CHAIN_ANCHORS.start.ts; const t1 = E1_CHAIN_ANCHORS.end.ts;
  const eth = loadChainTable('e1', 'chainlink_rounds').filter((r) => r.feed === 'ETH / USD' && r.aggregator === '0x7c7fdfca295a787ded12bb5c1a49a8d2cc20e3f8' && r.ts >= t0 - 3600 && r.ts <= t1).sort((a, b) => a.block - b.block || a.log_index - b.log_index);
  const op = I.oraclePaths.filter((r) => r.event_id === 'EV-1').sort((a, b) => a.block - b.block);
  // keep a point when the oracle price changes (the series is a step function, every block of EV-1)
  const steps = op.filter((r, i) => i === 0 || i === op.length - 1 || r.price_usd !== op[i - 1]!.price_usd);
  const liq = loadChainTable('e1', 'aave_liquidations').filter((l) => l.in_ev1_window);
  const perMin = new Map<number, { n: number; repaid: number; yieldN: number }>();
  for (const l of liq) { const m = Math.floor(l.ts / 60) * 60; const v = perMin.get(m) ?? { n: 0, repaid: 0, yieldN: 0 }; v.n++; v.repaid += l.repaid_usd_oracle_pre; if (l.usd_yielding_collateral) v.yieldN++; perMin.set(m, v); }
  const incM = I.rep.e1.filter((r) => r.protocol === 'morpho' && r.size_usd >= 1000)[0]!;
  const line = I.rep.e1.find((r) => r.protocol === 'membrane' && r.member === incM.member && r.window_class === 'no_delay' && r.m_value === 0.915)!;
  return {
    id: 'e1_timeseries', title: 'E1 (Oct 10–11 2025): ETH/USD and the sUSDe/USDT Morpho oracle over EV-1, with liquidation times',
    description: 'rows: ETH/USD Chainlink rounds (the aggregator Aave\'s WETH source reads). extra.susde_oracle = the Morpho sUSDe/USDT market oracle price() at every block of EV-1, kept where it changes (a step series). extra.aave_liquidations_per_minute = Aave v3 mainnet LiquidationCalls per minute (count, repaid USD, how many on USD-yielding collateral). extra.morpho_looper = the one Morpho USD loop: its liquidation and its Membrane counterpart\'s breach and sale (E = 0).',
    code_base: `${CB_MASTER} (the counterpart); prices and liquidations observed on chain`,
    units: { ts: 'unix seconds', eth_usd: 'USD', price: 'USDT per sUSDe (oracle scale)' },
    source_filter: ['data/chain/e1/chainlink_rounds feed = ETH / USD, aggregator 0x7c7fdfca…e3f8', 'data/oracle_paths.jsonl.gz event_id = EV-1', 'data/chain/e1/aave_liquidations in_ev1_window = true', 'data/replays.csv.gz event_id = EV-1, Morpho looper and its counterpart at M = 0.915 no_delay same_ltv'],
    columns: ['block', 'ts', 'eth_usd'],
    rows: eth.map((r) => [r.block, r.ts, r6(r.answer)]),
    extra: {
      window: { start_ts: t0, end_ts: t1 },
      susde_oracle: { columns: ['block', 'ts', 'price'], rows: steps.map((r) => [r.block, r.ts, r6(r.price_usd)]) },
      aave_liquidations_per_minute: { columns: ['minute_ts', 'calls', 'repaid_usd', 'usd_yielding_calls'], rows: [...perMin].sort((a, b) => a[0] - b[0]).map(([m, v]) => [m, v.n, r2(v.repaid), v.yieldN]) },
      morpho_looper: { liquidated_ts: incM.t_sale_ts, repaid_usd: r2(incM.exposed_usd), incentive_usd: r2(incM.liq_discount_usd), counterpart_breach_ts: line.t_breach_ts, counterpart_sale_ts: line.t_sale_ts, counterpart_sold_usd: r2(line.exposed_usd), counterpart_fees_usd: r2(collFees(line)) },
    },
  };
}

function dsDeltaSalr(I: Inputs): Dataset {
  const D = deltaSalr(I);
  const rows: Dataset['rows'] = [];
  for (const [k, v] of [...D].sort(([a], [b]) => a.localeCompare(b))) {
    const [ev, leg, rate, ov] = k.split('|') as [string, string, string, string];
    rows.push([ev, leg, rate, ov, v.deltas.length, r2(med(v.deltas)), r2(quantile(v.deltas, 0.25)), r2(quantile(v.deltas, 0.75)), r2(quantile(v.deltas, 0.1)), r2(quantile(v.deltas, 0.9)),
      r2(med(v.rows.map((x) => x.salr))), r2(med(v.rows.map((x) => x.salr - x.delta))), v.gaps.length ? r2(med(v.gaps)) : null]);
  }
  return {
    id: 'delta_salr', title: 'ΔSALR by event and rate scenario: the counterpart\'s equity return minus its own loop\'s, median and IQR',
    description: 'SALR = (equity_end − equity_start + net cash flows) / equity_start in bps over the event window (spec §4.5). Each Membrane row is paired with its own loop (member join by replay_id) and Δ = SALR_membrane − SALR_incumbent. Quantiles are nearest-rank. MR-CODE accrues 0% on covered debt and is not Membrane\'s borrow cost; MR-DESIGN-* are design scenarios built on neither code base; MR-CARRY runs the Carry branch\'s rates. Most of the E4 gap is leverage and the liquidation incentive, not recall (E4-9).',
    code_base: `master rows: ${CB_MASTER}; carry rows: ${CB_CARRY}`,
    units: { median_bps: 'bps of starting equity over the event', calm_gap_bps_yr: 'bps of equity per year (30 calm days)' },
    source_filter: ['data/replays.csv.gz protocol = membrane, baseline, 1x, back, TM-unbound, infeasible = false, bound ≠ worst; EV-4 / EV-4s oracle_id = incumbent; EV-3 venue = Aave Core USDC; joined to protocol ∈ {morpho, aave} rows of the same event (bound = none)'],
    columns: ['event', 'leg', 'rate_scenario', 'ov', 'replays', 'median_bps', 'p25_bps', 'p75_bps', 'p10_bps', 'p90_bps', 'membrane_salr_median_bps', 'incumbent_salr_median_bps', 'calm_gap_bps_yr'],
    rows,
  };
}

export function buildDatasets(I: Inputs): Dataset[] {
  return [dsOutcomes(I), dsRc(I), dsSold(I), dsE4Series(I), dsE3Series(I), dsE1Series(I), dsDeltaSalr(I)];
}

// ---------------------------------------------------------------------------------------------------------------
// The page: sections, prose, the §14 checklist, and the whole JSON
// ---------------------------------------------------------------------------------------------------------------

export interface Section { id: string; title: string; paragraphs: string[]; table?: { columns: string[]; rows: string[][] }; claims: string[] }
export interface Conclusions {
  schema: string; title: string; release: string; generated_by: string;
  code_bases: { master: string; carry: string; master_phrase: string; carry_phrase: string };
  claim_standard: string;
  inputs: { file: string; sha256: string }[];
  sections: Section[];
  claims: Claim[];
  stories: { intro: string[]; items: Story[] };
  changes: string[];
  constraints14: string[];
  datasets: { file: string; id: string; title: string; rows: number }[];
  page_numbers: Record<string, NumRec>;
  /** Protocol, spec and market constants the prose quotes (each with its source). */
  constants: Record<string, NumRec>;
}

export const CONSTRAINTS_14: readonly string[] = [
  `Code base named on every Membrane line: ${CB_MASTER}, or for carry rows ${CB_CARRY}. The no-delay class, the paid recall-only lane and the monotone check exist on master only.`,
  'The exposed slice X (collateral sold) is given in dollars beside every outcome, and a recall that cures still pays the keeper and protocol fee from collateral.',
  'Recall pulls up to the whole debt, so a cured position is de-levered, not restored.',
  'On today\'s code a mid-window partial recall is rolled back; a committed partial recall is an owner-proposed change that is not built (OQ-2).',
  'B = M − 3pp (93% at the 96% line) is not a borrow limit on master: a borrower can borrow up to M and be liquidated on the next accrual tick (OQ-16).',
  'Never say the spread cannot go negative; no bond pays a borrower\'s negative spread, on either code base.',
  'The Transmuter fee is named: master charges 1–5% on the recall conversion, carry 0; on both each DeploymentVault pays the public fee when it pre-converts half its buffer, and the recall probe haircuts 5% (B15).',
  'No DEX return leg exists on either code base; the Curve USDe price in E3 is an oracle input only.',
  'Borrow cost is quoted with its scenario (MR-DESIGN-a-seed here); MR-CODE\'s 0% on covered debt is not Membrane\'s borrow cost.',
  'The venue chain is named: the `CuratorVault`, its DeploymentVault, then the external venue.',
  'No 8 h window is promised at the 96% line: the no-delay class has none; the 8 h timer belongs to owner-listed segments at cap ≤ 90% and, in today\'s code, autonomous listings. ' + RULING_E,
  'The events are scenarios, not probabilities.',
];

const GLANCE_COLS = ['line', 'positions', 'liquidated or breached', 'cured by recall', 'RC', 'collateral sold (X)', 'liquidation cost to the borrower', 'landing LTV'];
/** RC over call-replays; a call-replay with no committed recall or sale (an armed timer, a lock) has no RC and is counted apart. */
const rcText = (R: Reg, name: string, rs: readonly Rep[]): string => {
  const v = rs.map((r) => r.rc).filter((x): x is number => x !== null);
  const none = rs.length - v.length;
  if (v.length === 0) return 'n/a';
  const lo = Math.min(...v); const hi = Math.max(...v);
  const head = lo === hi ? `${R.dec(name, lo, 0, 'rc over the call-replays')} on ${none ? `the ${R.int(`${name}_n`, v.length, 'call-replays with an RC')} with a committed recall or sale` : 'all'}` : `${R.dec(`${name}_lo`, lo, 3, 'min rc')}–${R.dec(`${name}_hi`, hi, 3, 'max rc')}`;
  return none ? `${head}; none on the ${R.int(`${name}_none`, none, 'call-replays with no RC (no committed recall or sale)')} still armed or locked` : head;
};
/** Cost per million dollars of the population's starting debt: the one figure that compares an incumbent total with replays of alternative scenarios. */
const per1m = (cost: number, debt: number): number => (cost / debt) * 1e6;

function e4Glance(I: Inputs, R: Reg): { columns: string[]; rows: string[][] } {
  const P = e4Pairs(I);
  const liq = loadChainTable('e4', 'liquidations');
  const base = memBase(I, 'EV-4').filter((r) => !r.infeasible);
  const calls = base.filter((r) => r.n_calls > 0);
  // The worst venue side, one population everywhere (E4-6): bound = worst only. The EV-4s calls that read no held state
  // have no worst twin (bound = none) and are not in it.
  const w = I.rep.base.filter((r) => r.event_id === 'EV-4s' && r.bound === 'worst' && r.return_leg === 'master' && r.rate_scenario === 'MR-CODE' && !r.infeasible && r.n_calls > 0);
  const incCost = sum(liq.map((l) => l.incentive_usd));
  const incDebt = sum(P.loopers.map((p) => p.size_usd));
  const memCost = sum(calls.map((r) => collFees(r) + r.transmuter_fee_usd));
  const memDebt = sum(base.map((r) => r.size_usd));
  return {
    columns: GLANCE_COLS,
    rows: [
      ['Morpho Blue, observed (incumbent)', R.int('g4_loopers', P.loopers.length, 'EV-4 loopers'), `${R.int('g4_liq', P.pairs.length, 'liquidated pairs')} liquidated`, 'n/a', 'RC 0 (no recall)', `${R.usd('g4_seized', sum(liq.map((l) => l.seized_value_usd)), 'Σ seized_value_usd')} seized`, `${R.usd('g4_inc', incCost, 'Σ incentive_usd')} incentive, in all (${R.usd('g4_inc_1m', per1m(incCost, incDebt), 'incentive per million dollars of the 149 loopers\' t0 debt')} per million dollars of the loopers' debt)`, `${R.int('g4_full', P.pairs.filter((p) => p.repaid / p.debt >= 0.999).length, 'pairs closed in full')} closed in full`],
      [`Membrane counterparts, base case (${CB_MASTER}, market oracle, every class line)`, `${R.int('g4_cp', new Set(base.map((r) => r.member)).size, 'distinct feasible members')} counterparts`, `${R.int('g4_calls', calls.length, 'base call-replays')} call-replays`, `${R.int('g4_cured', calls.filter((r) => r.cured).length, 'cured')}`, rcText(R, 'g4_rc', calls), R.usd('g4_x', sum(calls.map((r) => r.exposed_usd)), 'Σ X'),
        `${R.usd('g4_fees', sum(calls.map(collFees)), 'Σ fees from collateral')} fees from collateral + ${R.usd('g4_tm', sum(calls.map((r) => r.transmuter_fee_usd)), 'Σ Transmuter fee')} Transmuter fee, summed over ${R.int('g4_calls2', calls.length, 'base call-replays')} call-replays of ${R.int('g4_cm', new Set(calls.map((r) => r.member)).size, 'distinct members that call')} members under alternative scenarios (class lines × LTV maps × keeper latencies), so not comparable to the incumbent total; per million dollars of the replays' debt: ${R.usd('g4_cost_1m', per1m(memCost, memDebt), '(fees + Transmuter fee) per million dollars of the base replays\' debt')}`, `median ${R.dec('g4_land', med(calls.map((r) => r.landing_ltv!)), 4, 'median landing_ltv')}`],
      ['Membrane, EV-4s (7-day synthetic repricing), every oracle, worst venue side (bound = worst: bbqUSDC pays nothing after t0 + 600 blocks)', '', `${R.int('g4w_calls', w.length, 'EV-4s worst-side calls, master MR-CODE, bound = worst')} call-replays`, `${R.int('g4w_cured', w.filter((r) => r.cured).length, 'worst-side cured')}`, rcText(R, 'g4w_rc', w), R.usd('g4w_x', sum(w.map((r) => r.exposed_usd)), 'Σ X worst'), `${R.usd('g4w_fees', sum(w.map((r) => collFees(r) + r.transmuter_fee_usd)), 'Σ fees worst')} summed over the ${R.int('g4w_calls2', w.length, 'EV-4s worst-side calls')} call-replays of alternative scenarios (median ${R.usdc('g4w_med', med(w.map((r) => collFees(r) + r.transmuter_fee_usd)), 'median fees incl. Transmuter per worst-side call-replay')} per call-replay)`, ''],
    ],
  };
}

function e3Glance(I: Inputs, R: Reg): { columns: string[]; rows: string[][] } {
  const inc = I.rep.incumbent.filter((r) => r.event_id === 'EV-3');
  const runs = I.rep.e3Calls.filter(oneRate).filter((r) => r.return_leg === 'master');
  const pt = runs.find((r) => r.cluster_id.includes('/PT-') && r.venue_id === E3_AAVE_USDC && r.fill_rule === 'back')!;
  const su = runs.find((r) => !r.cluster_id.includes('/PT-') && r.venue_id === E3_AAVE_USDC && r.fill_rule === 'back')!;
  return {
    columns: GLANCE_COLS,
    rows: [
      ['Aave v3 Core, observed (incumbent)', R.int('g3_loops', inc.length, 'aave EV-3 loops'), `${R.int('g3_liq', inc.filter((r) => r.n_calls > 0).length, 'liquidated loops')} liquidated`, 'n/a', 'n/a', R.usd('g3_x', 0, 'no liquidation'), `${R.usd('g3_cost', 0, 'no liquidation')}; loop SALR median ${R.bps('g3_salr', med(inc.map((r) => r.salr_bps!)), 'median salr, per loop')} per loop`, ''],
      [`Membrane counterparts (${CB_MASTER}, P0 oracle, every venue, class line and fill rule)`, '', `${R.int('g3_runs', runs.length, 'master engine runs that call')} engine runs call`, `${R.int('g3_cured', runs.filter((r) => r.cured).length, 'cured')}`, rcText(R, 'g3_rc', runs), R.usd('g3_mx', sum(runs.map((r) => r.exposed_usd)), 'Σ X'),
        `per counterpart (fees incl. Transmuter, back, Aave venue): PT member ${R.usdc('g3_pt', collFees(pt) + pt.transmuter_fee_usd, 'PT member, back, fees + Transmuter')}, sUSDe member ${R.usdc('g3_su', collFees(su) + su.transmuter_fee_usd, 'sUSDe member, back, fees + Transmuter')}; ${R.usd('g3_fees', sum(runs.map((r) => collFees(r) + r.transmuter_fee_usd)), 'Σ fees incl. Transmuter')} summed over the ${R.int('g3_runs2', runs.length, 'master engine runs that call')} alternative runs (venues and fill rules), not comparable to an incumbent total`, `median ${R.dec('g3_land', med(runs.map((r) => r.landing_ltv!)), 4, 'median landing_ltv')}`],
    ],
  };
}

function e1Glance(I: Inputs, R: Reg): { columns: string[]; rows: string[][] } {
  const incM = I.rep.e1.filter((r) => r.protocol === 'morpho' && r.size_usd >= 1000)[0]!;
  const cp = I.rep.e1.filter((r) => r.protocol === 'membrane' && r.member === incM.member && !r.infeasible);
  const calls = cp.filter((r) => r.n_calls > 0);
  const inc = I.hyp.e1SpecRaw.filter((h) => !h.result.census_compat.excluded);
  const lk = (I.manifest.validations.e1_correction_buckets.buckets as any[]).find((b) => b.bucket === 'monotone_lock');
  const cpCost = sum(cp.map((r) => collFees(r) + r.liq_discount_usd));
  const cpDebt = sum(cp.map((r) => r.size_usd));
  return {
    columns: GLANCE_COLS,
    rows: [
      ['Morpho sUSDe/USDT looper, observed (incumbent)', '1', '1 liquidated', 'n/a', 'RC 0 (no recall)', `${R.usd('g1_seized', incM.exposed_usd + incM.liq_discount_usd, 'exposed_usd + liq_discount_usd: collateral seized at the oracle')} seized (${R.usd('g1_rep', incM.exposed_usd, 'exposed_usd')} repaid)`, `${R.usd('g1_inc', incM.liq_discount_usd, 'liq_discount_usd')} incentive (${R.usd('g1_inc_1m', per1m(incM.liq_discount_usd, incM.size_usd), 'incentive per million dollars of its debt')} per million dollars of its debt)`, 'closed'],
      [`its Membrane counterparts (${CB_MASTER}, E = 0, every class line)`, '', `${R.int('g1_calls', calls.length, 'counterpart calls')} call-replays`, '0', rcText(R, 'g1_rc', calls), R.usd('g1_x', sum(calls.map((r) => r.exposed_usd)), 'Σ X'), `${R.usd('g1_fees', sum(calls.map(collFees)), 'Σ fees')} fees, summed over ${R.int('g1_calls2', calls.length, 'counterpart calls')} alternative class lines, not comparable to the incumbent total; per million dollars of the replays' debt: ${R.usd('g1_cost_1m', per1m(cpCost, cpDebt), '(fees + sale discount) per million dollars of the counterpart replays\' debt')}`, `${calls.filter((r) => r.exposed_usd > 0).length} sold; ${calls.filter((r) => r.exposed_usd === 0).length} armed at the end`],
      [`Aave census, spec mechanism (${CB_MASTER}, E = 0)`, `${R.int('g1_acc', inc.length, 'included census accounts')} accounts`, 'all liquidated on Aave', '0', 'RC 0 where it sold', `${R.usd('g1_spec', sum(inc.map((h) => h.result.spec.membraneClosedUsd)), 'Σ spec closed')} on held prices; its ${R.usd('g1_lock', lk.deltaUsd, 'bucket monotone_lock deltaUsd')} lock bucket against the census is not established (E1-4)`, `${R.usd('g1_sfees', sum(inc.map((h) => h.result.spec_costs.feesUsd)), 'Σ spec fees')} fees, ${R.usd('g1_bad', sum(inc.map((h) => h.result.spec_costs.badDebtUsd)), 'Σ spec bad debt')} bad debt`, ''],
    ],
  };
}

/** Constants the prose quotes, each from its source (src/membrane/params.ts, the spec, or the chain read named). */
export function constantsReg(): Reg {
  const K = new Reg('constants');
  K.pct('linear', 0.06, 0, 'spec §5 E4: the market oracle\'s 6%/yr linear discount leg (src/replay/paths.ts)');
  K.pct('full_lock', 0.999, 1, 'spec §5 E3, data/chain/e3/anchors: the full-lock utilization threshold');
  K.pct('rate_peak', 0.14, 0, 'Aave Core USDC / USDT rate at 100% utilization: base 0 + slope1 4% + slope2 10% (data/chain/e3/reserve_state ir_*; analysis/e3-mechanism.md C2)');
  K.pct('slope1', 0.04, 0, 'data/chain/e3/reserve_state ir slope1');
  K.pct('slope2', 0.1, 0, 'data/chain/e3/reserve_state ir slope2');
  K.pct('full', 1, 0, '100% (full utilization; the whole principal)');
  K.pct('zero', 0, 0, 'covered debt accrues 0% under MR-CODE (Cdp._accruePosition STEP 1b)');
  K.pct('cap90', 0.9, 0, 'src/membrane/params.ts MAX_LTV_HARD_CAP (Constants.sol:23)');
  K.pct('m96', 0.96, 0, 'src/membrane/params.ts NO_DELAY_LTV_HARD_CAP (Constants.sol:32)');
  K.pct('m88', 0.88, 0, 'src/replay/grid.ts CLASS_POINTS no_delay M = 0.88');
  K.pct('b93', 0.96 - BORROW_LTV_GAP, 0, 'B = 0.96 − BORROW_LTV_GAP (Constants.sol:39)');
  K.pct('tm_fee', TM_USAGE_FEE_DEPLOY, 0, 'src/membrane/params.ts TM_USAGE_FEE_DEPLOY');
  K.pct('tm_max', MAX_USAGE_FEE, 0, 'src/membrane/params.ts MAX_USAGE_FEE (also the probe haircut, B15)');
  K.pct('lif_pct', liquidationIncentiveFactor(0.915) - 1, 4, 'src/incumbents/morphoBlue.ts liquidationIncentiveFactor(0.915) − 1');
  K.add('buffer_bps', 'bpsu', DV_BUFFER_BPS, 0, 'src/membrane/params.ts DV_BUFFER_BPS (DeploymentVaultBase.sol:254)');
  K.usd('usd1', 1, 'AaveOracle USDtb source "ONE USD" (analysis/e3-mechanism.md T1)');
  K.usd('stipend', STIPEND_REF_USD, 'src/membrane/params.ts STIPEND_REF_USD');
  K.usd('looper_floor', 1000, 'spec §11 step 3: looper debt floor');
  K.int('dmin', LIQ_DEBT_MINIMUM_DEPLOY, 'src/membrane/params.ts LIQ_DEBT_MINIMUM_DEPLOY');
  return K;
}

export function buildPage(I: Inputs, claims: Claim[], st: Story[], ds: Dataset[]): Conclusions {
  const R = new Reg('page');
  const byId = (s: string): string[] => claims.filter((c) => c.section === s).map((c) => c.id);
  const P = e4Pairs(I);
  const inc3 = I.rep.incumbent.filter((r) => r.event_id === 'EV-3');
  const liqE1 = loadChainTable('e1', 'aave_liquidations').filter((l) => l.in_ev1_window);
  const lc = jp(I.e3m, 'q1.accounts.liquidation_calls');
  const sections: Section[] = [
    {
      id: 'tested', title: 'What we tested', claims: [],
      paragraphs: [
        'Three real events, each a scenario, not a probability:',
        `- **E4, Aug 25 2026: the Morpho PT-reUSD oracle dip.** A wallet bought YT-reUSD in 11 trades; the PT market's oracle (min of a 900 s Pendle TWAP and a 6%/yr linear discount) fell ${R.pct('p_fall', 1 - P.pxMin / P.px0, 2, 'oracle low / t0')} within minutes, and Morpho liquidated ${R.int('p_liq', P.pairs.length, 'liquidated pairs')} of ${R.int('p_loopers', P.loopers.length, 'EV-4 loopers')} PT loops. Membrane's recall venue: bbqUSDC, the largest MetaMorpho vault in the USDC market.`,
        `- **E3, Apr 18 – May 10 2026: the KelpDAO rsETH exploit and the Aave USDC lock.** Aave Core USDC sat at 99.9% utilization or more on five UTC days and the borrow rate reached 14%; none of the ${R.int('p_e3', inc3.length, 'aave EV-3 loops')} pure USD loops was liquidated. Membrane's recall venues: Aave Core USDC itself, and steakUSDC.`,
        `- **E1, Oct 10–11 2025: the crash.** Aave v3 mainnet ran ${R.int('p_e1', liqE1.length, 'aave_liquidations in EV-1')} liquidations, ${R.int('p_e1y', liqE1.filter((l) => l.usd_yielding_collateral).length, 'USD-yielding')} on USD-yielding collateral; one Morpho USD loop broke. E1 has no recall venue in this release (E = 0), and its 2,350-account Aave census is almost all volatile collateral. E2 (the Stream xUSD collapse, a venue that froze and lost money) is not built.`,
        '"Incumbent" is what actually happened on Aave or Morpho, read on chain. The **Membrane counterpart** of a real loop is the position a looper would hold on Membrane instead: the loop\'s equity (collateral minus debt) posted as collateral, a CDT debt at the loop\'s own LTV (`same_ltv`) or at the same distance below the line (`same_buffer`), and that debt deployed (P = D) through a synthetic `CuratorVault`, its DeploymentVault, then the external venue. It runs through Membrane\'s liquidation engine on the event\'s real prices. The counterpart does not loop, so it holds about 1/(1 − L) times less collateral than the loop.',
        `**Base case** on this page: ${CB_MASTER}, policy baseline, one row per engine run (MR-CODE), one position per vault (1x), fill rule back, Transmuter unbound, the market's own oracle for E4 and the spec's P0 oracle (\`membrane_core\`) for E3. Class lines: no_delay at M = 0.88 and 0.96 (no timer), delayed_w04 at 0.86 and 0.90 (an 8 h timer, owner-listed segments at cap ≤ 90%), delayed_w95 at 0.40 (autonomous listings). ${RULING_E} The **worst venue side** is the spec §7.2 bound where the external venue pays nothing after its last pulled block.`,
        'Every conclusion below is written as the claim, how and why it happens (the mechanism, with the contract rule or market fact and its file:line), the evidence (rows, blocks and the filter that reproduces them), what would refute it, and what it does not show.',
      ],
    },
    {
      id: 'e4', title: 'What we found: E4, the PT-reUSD oracle dip', claims: byId('e4'),
      paragraphs: ['At a glance (EV-4, the real path; the incumbent row is observed on chain):'],
      table: e4Glance(I, R),
    },
    {
      id: 'e3', title: 'What we found: E3, the rsETH exploit and the Aave USDC lock', claims: byId('e3').filter((x) => x !== 'E3-4'),
      table: e3Glance(I, R),
      paragraphs: [`In one line: no Aave USD loop came near liquidation (${R.int('p_lc0', lc.on_loops, E3J('q1.accounts.liquidation_calls.on_loops'))} of ${R.int('p_lc', lc.in_window, E3J('q1.accounts.liquidation_calls.in_window'))} LiquidationCalls hit one; the ${R.int('p_lc_usdc', jp(I.e3m, 'q1.lock.not_touched.liquidation_calls_on_core_usdc_in_window'), E3J('q1.lock.not_touched.liquidation_calls_on_core_usdc_in_window'))} on Core USDC re-check offline, E3-1), recall was barely exercised, and the result is the spread. analysis/e3-mechanism.md holds the full mechanism (C1–C12); the claims below use its numbers. At a glance (EV-3, 21.3 days):`],
    },
    {
      id: 'e1', title: 'What we found: E1, the Oct 10 crash', claims: byId('e1'),
      table: e1Glance(I, R),
      paragraphs: ['E1 tests the liquidation path without recall. The one USD loop that broke is the looper comparison; the Aave census is a cross-asset test of the mechanism (rung 5). At a glance:'],
    },
    {
      id: 'e3_limits', title: 'What E3 does and does not show', claims: ['E3-4'],
      paragraphs: ['E3 is a venue-freeze test in which no USD collateral moved, so recall was barely exercised and never needed the frozen pool. Its story is borrowing cost: the spread (E3-3), quoted under MR-DESIGN-a-seed, a design scenario that neither code base implements.'],
    },
    {
      id: 'gaps', title: 'Where Membrane loses or is untested', claims: byId('gaps'),
      paragraphs: [
        'The mechanisms that cost a Membrane position, or that the data cannot settle, beyond those above: the worst-side failures (E4-6), ten positions in one vault (E4-8), and the Oct 10 mechanism correction (E1-3), whose largest part rests on a held price (E1-4).',
      ],
    },
  ];
  const changes = [
    'Run the EV-3x-freeze-usd-drop stress (analysis/e3-mechanism.md C12). If cures above L_call = 1.0254·M fail under the front rule or a zero-liquidity venue, recall in a freeze depends on the venue, and E3\'s "the buffer cured it" does not generalize.',
    'Re-run the E1 lock accounts on the chain\'s AAVE/USD and UNI/USD rounds (E1-4). If the AAVE/USDC account is closed whole, the E1 mechanism correction changes size and may change sign.',
    'Pull bbqUSDC\'s withdraw queue after t0 + 600 blocks. The EV-4s worst side (E4-6) becomes an observation instead of a bound.',
    'An owner ruling on OQ-16 (limit borrowing at B) removes the counterparts that start above B (G-3), and with them every E4 breach on the market oracle.',
    'An owner ruling on OQ-2 (commit a mid-window partial recall) or OQ-12 (what to do in the lock band) changes the delayed-class and lock-band outcomes; neither is built.',
    'A DeploymentVault with a different buffer moves the buffer-only cure threshold (1.0254·M at 500 bps, half CDT); a USDC-creditable DV buffer removes mechanism B of E4-6 and the 10x losses of E4-8.',
    'Pulling E2 adds the case this page cannot show: a venue that freezes and loses money.',
    'Rebuilding with a private salt (RCD_SALT) is needed before any per-wallet number is published.',
  ];
  return {
    schema: 'historical-coverage-conclusions/1',
    title: 'Historical coverage: what the event replays show',
    release: String(I.manifest.release),
    generated_by: 'site/conclusions.ts (node --experimental-strip-types); no RPC',
    code_bases: { master: MASTER, carry: CARRY, master_phrase: CB_MASTER, carry_phrase: CB_CARRY },
    claim_standard: 'Owner, 2026-10-05: "Claims need evidence with reasoning and not just numbers otherwise they cant be communicated"; "make sure the conclusions state how and why so they can be refuted". Each claim: (1) the claim; (2) how and why: the mechanism, with the spec section and the contract or package file:line; (3) evidence: rows, blocks or tables and the filter that reproduces them; (4) what would refute it; (5) scope: what it does not show.',
    inputs: I.sources,
    sections,
    claims,
    stories: {
      intro: [
        'The owner asked for options. These are drafts for the owner to sign or reject; none is signed, so no cell passes the clean-story test yet (spec §11).',
        'Each draft meets the One sentence test as written: at most 25 words, exactly one number a looper would repeat, tied to a near_miss cell (its cell_key and hyp_id) and that cell\'s numbers. The lines under each draft are the Honest part (spec §11) and the §14 qualifiers that must sit beside it wherever it is used.',
      ],
      items: st,
    },
    changes,
    constraints14: [...CONSTRAINTS_14],
    datasets: ds.map((d) => ({ file: `site/data/${d.id}.json`, id: d.id, title: d.title, rows: d.rows.length })),
    page_numbers: R.nums,
    constants: constantsReg().nums,
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Markdown
// ---------------------------------------------------------------------------------------------------------------

function mdTable(t: { columns: string[]; rows: string[][] }): string[] {
  return [`| ${t.columns.join(' | ')} |`, `| ${t.columns.map(() => '---').join(' | ')} |`, ...t.rows.map((r) => `| ${r.join(' | ')} |`)];
}

export function renderClaim(c: Claim): string[] {
  return [
    `### ${c.id}. ${c.title}`,
    '',
    `- **Claim.** ${c.claim}`,
    `- **How and why.** ${c.how_why}`,
    `- **Evidence.** ${c.evidence}`,
    `  - Filters: ${c.filters.map((f) => `${f.what}: \`${f.table}\` ${f.filter}`).join('; ')}.`,
    `- **What would refute it.** ${c.refute}`,
    `- **Scope.** ${c.scope}`,
    `- **Code base.** ${c.code_base}.`,
    '',
  ];
}

export function renderMarkdown(j: Conclusions): string {
  const out: string[] = [
    `# ${j.title}`,
    '',
    `Release ${j.release}. Code basis: ${j.code_bases.master_phrase}; carry rows model ${j.code_bases.carry_phrase}. Every number on this page is computed by \`site/conclusions.ts\` from committed files, with no RPC call, and stored with its source and filter in \`site/data/conclusions.json\`; this page is rendered from that JSON. The chart data is in \`site/data/\`.`,
    '',
    `**Claim standard.** ${j.claim_standard}`,
    '',
    'Wallets appear only as short prefixes of salted hashes made with the repo\'s dev salt, which is not private: nothing per wallet here may be published (G-4).',
    '',
  ];
  for (const s of j.sections) {
    out.push(`## ${s.title}`, '', ...s.paragraphs.flatMap((p) => [p, '']));
    if (s.table) out.push(...mdTable(s.table), '');
    for (const id of s.claims) out.push(...renderClaim(j.claims.find((c) => c.id === id)!));
  }
  out.push('## What would change the conclusion', '', ...j.changes.map((c) => `- ${c}`), '');
  out.push('## Candidate one-sentence stories (drafts for the owner to sign or reject)', '', ...j.stories.intro.flatMap((p) => [p, '']));
  for (const s of j.stories.items) {
    out.push(
      `### ${s.id} (draft, not signed)`,
      '',
      `> ${s.sentence}`,
      '',
      `- **Test.** ${s.words} words; the one number: ${s.number_text}; verdict of its cell: ${s.verdict}; cell \`${s.cell_key}\` (\`${s.hyp_id}\`): ${s.cell}.`,
      `- **Where the number comes from.** ${s.number_source}.`,
      `- **Mechanism.** ${s.mechanism}`,
      `- **Evidence.** ${s.evidence}`,
      `- **What would refute it.** ${s.refute}`,
      `- **${s.beside.split(':')[0]}:**${s.beside.slice(s.beside.indexOf(':') + 1)}`,
      '',
    );
  }
  out.push('## Chart datasets', '', ...j.datasets.map((d) => `- \`${d.file}\` (${d.rows} rows): ${d.title}.`), '');
  out.push('## Claim constraints applied (spec §14)', '', ...j.constraints14.map((c) => `- ${c}`), '');
  out.push(
    '## Reproduce',
    '',
    '```sh',
    'node --experimental-strip-types --no-warnings site/conclusions.ts           # writes site/data/*.json and CONCLUSIONS.md (about 30 s)',
    'node --experimental-strip-types --no-warnings site/conclusions.ts --check   # exit 1 if a committed file is not current',
    'node --experimental-strip-types --no-warnings --test test/site.conclusions.test.ts',
    '```',
    '',
    `Inputs (sha256): ${j.inputs.map((x) => `\`${x.file}\` ${x.sha256.slice(0, 12)}…`).join(', ')}.`,
    '',
  );
  return out.join('\n');
}

// ---------------------------------------------------------------------------------------------------------------
// Build and CLI
// ---------------------------------------------------------------------------------------------------------------

export function serialize(x: unknown): string {
  return JSON.stringify(x, null, 1) + '\n';
}

export interface BuildOutput { conclusions: Conclusions; datasets: Dataset[]; files: Map<string, string> }

export async function buildConclusions(dataDir: string = DATA_DIR): Promise<BuildOutput> {
  const I = await loadInputs(dataDir);
  const claims = [...e4Claims(I), ...e3Claims(I), ...e1Claims(I), ...gapClaims(I)];
  const ids = new Set<string>();
  for (const c of claims) { if (ids.has(c.id)) throw new Error(`duplicate claim ${c.id}`); ids.add(c.id); }
  const st = stories(I);
  const datasets = buildDatasets(I);
  const conclusions = buildPage(I, claims, st, datasets);
  const files = new Map<string, string>();
  files.set(join(SITE_DATA_DIR, 'conclusions.json'), serialize(conclusions));
  for (const d of datasets) files.set(join(SITE_DATA_DIR, `${d.id}.json`), JSON.stringify(d) + '\n');
  files.set(CONCLUSIONS_MD, renderMarkdown(conclusions));
  return { conclusions, datasets, files };
}

async function main(): Promise<void> {
  const out = await buildConclusions();
  if (process.argv.includes('--check')) {
    const stale = [...out.files].filter(([p, t]) => !existsSync(p) || readFileSync(p, 'utf8') !== t).map(([p]) => p);
    if (stale.length) { process.stderr.write(`not current: ${stale.join(', ')}\n`); process.exit(1); }
    process.stderr.write('site/data and CONCLUSIONS.md are current\n');
    return;
  }
  mkdirSync(SITE_DATA_DIR, { recursive: true });
  const keep = new Set([...out.files.keys()]);
  for (const f of readdirSync(SITE_DATA_DIR)) if (f.endsWith('.json') && !keep.has(join(SITE_DATA_DIR, f))) process.stderr.write(`note: ${f} in site/data is not written by this script\n`);
  for (const [p, t] of out.files) writeFileSync(p, t);
  const bytes = [...out.files].filter(([p]) => p.startsWith(SITE_DATA_DIR)).reduce((a, [, t]) => a + Buffer.byteLength(t), 0);
  process.stderr.write(`wrote ${out.files.size} files (site/data ${bytes} bytes)\n`);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  main().catch((e) => { process.stderr.write(`${(e as Error).stack ?? e}\n`); process.exit(1); });
}
