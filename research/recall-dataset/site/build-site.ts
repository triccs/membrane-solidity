// Builds the Recall Coverage page, site/recall-coverage.html, from committed files only (no RPC, no clock, no network):
//
//   site/data/*.json            the conclusions (claim form) and the chart datasets, written by site/conclusions.ts
//   analysis/e3-mechanism.json  the E3 mechanism analysis (the "E3 explained" section)
//   estimator/estimator.js      inlined byte for byte as a module script; it exposes globalThis.RecallEstimator
//   estimator/presets.json      the estimator's historical presets
//   site/template.html, site/client.js, site/copy.ts   the page frame and styles, the page script, the hand-written text
//
// The output is deterministic: the same inputs give the same bytes (test/site.build.test.ts builds twice and compares,
// and checks the committed page is current). The page follows the Artifact page contract: no doctype / html / head /
// body tags, <title> and <style> first, every color a token with dark values, all data and scripts inline.
//
//   node --experimental-strip-types --no-warnings site/build-site.ts           # write site/recall-coverage.html
//   node --experimental-strip-types --no-warnings site/build-site.ts --check   # exit 1 if the committed page is not current

import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { fmtNum } from './conclusions.ts';
import type { Fmt } from './conclusions.ts';
import { E3_EXPLAINED, SUMMARY, WHY } from './copy.ts';

export const SITE_DIR: string = fileURLToPath(new URL('./', import.meta.url));
export const PKG_DIR: string = join(SITE_DIR, '..');
export const OUT_HTML: string = join(SITE_DIR, 'recall-coverage.html');
export const ESTIMATOR_JS: string = join(PKG_DIR, 'estimator', 'estimator.js');
export const PRESETS_JSON: string = join(PKG_DIR, 'estimator', 'presets.json');
export const E3_JSON: string = join(PKG_DIR, 'analysis', 'e3-mechanism.json');
/** The line appended after estimator.js inside its module script: the page's only access to the estimator. */
export const ESTIMATOR_EXPOSE = '\n;globalThis.RecallEstimator = Object.freeze({ estimate, resolvePresets, withPreset, fmtT, landingLabel, WINDOW_CLASSES });\n';
/**
 * The commit that carries each dataset release's data/ (git log of research/recall-dataset). null: the release is built
 * but not committed yet; the page then names the commit it was built on (RELEASE_BASE). Set the hash once the release
 * commit exists and rebuild (--check fails until the page is current).
 */
export const RELEASE_COMMITS: Readonly<Record<string, string | null>> = { '0.2.2': '904d9e0d', '0.2.3': null };
/** The commit a not-yet-committed release was built on. */
export const RELEASE_BASE: Readonly<Record<string, string>> = { '0.2.3': '4ee2d9c9' };
/** The two recall asks the page toggles between (spec §8.2 "Recall sizing", OQ-18). */
export const ASKS = [
  { id: 'full_debt', label: 'Full debt', sub: 'master today' },
  { id: 'to_B', label: 'To B', sub: 'owner direction, not built' },
] as const;
export type Ask = (typeof ASKS)[number]['id'];
/** How a to-B figure is named on the page (spec §14). */
export const TO_B_LABEL = 'the to-B ask (recall_to_B: the owner\'s direction of 2026-10-05, OQ-18; not built)';
export const SPEC_PATH = 'docs/RESEARCH-RECALL-COVERAGE-DATASET.md';
export const ESTIMATOR_DEFAULT_PRESET = 'E4';

// ---------------------------------------------------------------------------------------------------------------
// inputs
// ---------------------------------------------------------------------------------------------------------------

interface NumRec { value: number; fmt: Fmt; d: number; text: string; source: string }
interface Filter { what: string; table: string; filter: string }
interface Claim { id: string; section: string; title: string; claim: string; how_why: string; evidence: string; refute: string; scope: string; code_base: string; filters: Filter[]; numbers: Record<string, NumRec> }
interface Section { id: string; title: string; claims: string[]; paragraphs?: string[]; table?: { columns: string[]; rows: string[][] } }
interface Story { id: string; sentence: string; number_text: string; number_source: string; mechanism: string; evidence: string; refute: string; beside: string; words: number; hyp_id: string; cell_key: string; verdict: string; cell: string; code_base: string;
  ask: 'full_debt' | 'to_B'; to_b: { cell_key: string; tested_cell_key: string; hyp_id: string; verdict: string; holds: boolean; number_text: string; text: string } | null }
interface Conclusions {
  release: string; code_bases: { master: string; carry: string; master_phrase: string; carry_phrase: string }; claim_standard: string;
  inputs: { file: string; sha256: string }[]; sections: Section[]; claims: Claim[]; stories: { intro: string[]; items: Story[] }; changes: string[];
  constraints14: string[]; datasets: { file: string; id: string; title: string; rows: number }[]; page_numbers: Record<string, NumRec>; constants: Record<string, NumRec>;
}
interface Dataset { id: string; title: string; description: string; code_base: string; units: Record<string, string>; source_filter: string[]; columns: string[]; rows: unknown[][]; extra?: any }

export interface SiteInputs {
  conclusions: Conclusions;
  ds: Record<string, Dataset>;
  e3: any;
  estimatorJs: string;
  presetsText: string;
  presets: any;
  template: string;
  client: string;
  version: string;
  sha: Record<string, string>;
}

const read = (p: string): string => readFileSync(p, 'utf8');
const sha256 = (s: string | Buffer): string => createHash('sha256').update(s).digest('hex');

export function loadSiteInputs(): SiteInputs {
  const conclusionsText = read(join(SITE_DIR, 'data', 'conclusions.json'));
  const conclusions = JSON.parse(conclusionsText) as Conclusions;
  const ds: Record<string, Dataset> = {};
  const sha: Record<string, string> = { 'site/data/conclusions.json': sha256(conclusionsText) };
  for (const d of conclusions.datasets) {
    const t = read(join(PKG_DIR, d.file));
    ds[d.id] = JSON.parse(t) as Dataset;
    sha[d.file] = sha256(t);
  }
  const e3Text = read(E3_JSON);
  const estimatorJs = read(ESTIMATOR_JS);
  const presetsText = read(PRESETS_JSON);
  sha['analysis/e3-mechanism.json'] = sha256(e3Text);
  sha['estimator/estimator.js'] = sha256(estimatorJs);
  sha['estimator/presets.json'] = sha256(presetsText);
  const pkg = JSON.parse(read(join(PKG_DIR, 'package.json'))) as { version: string };
  return {
    conclusions, ds, e3: JSON.parse(e3Text), estimatorJs, presetsText, presets: JSON.parse(presetsText),
    template: read(join(SITE_DIR, 'template.html')), client: read(join(SITE_DIR, 'client.js')), version: pkg.version, sha,
  };
}

// ---------------------------------------------------------------------------------------------------------------
// text helpers
// ---------------------------------------------------------------------------------------------------------------

export function esc(s: string): string {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}
/** Inline markdown of the conclusions text: `code` and **bold** only, after escaping. */
export function md(s: string): string {
  return esc(s).replace(/`([^`]+)`/g, '<code>$1</code>').replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
}
/** Paragraphs of a conclusions section: a "- " line becomes a list item. */
function paras(ps: readonly string[]): string {
  const out: string[] = [];
  let list: string[] = [];
  const flush = (): void => { if (list.length) { out.push(`<ul>${list.join('')}</ul>`); list = []; } };
  for (const p of ps) {
    if (p.startsWith('- ')) list.push(`<li>${md(p.slice(2))}</li>`);
    else { flush(); out.push(`<p>${md(p)}</p>`); }
  }
  flush();
  return out.join('\n');
}
/** JSON for a <script type="application/json"> block: "<" is escaped so no "</script" or "<!--" can appear. */
export function scriptJson(v: unknown): string {
  return JSON.stringify(v).replace(/</g, '\\u003c');
}

function getPath(obj: any, path: string): unknown {
  let cur = obj;
  for (const k of path.split('.')) {
    if (cur === null || cur === undefined || !(k in Object(cur))) throw new Error(`build-site: no ${path} in analysis/e3-mechanism.json`);
    cur = cur[k];
  }
  return cur;
}
function fmtE3(v: unknown, spec: string): string {
  if (typeof v !== 'number' || !Number.isFinite(v)) throw new Error(`build-site: e3 placeholder is not a number (${String(v)})`);
  const [kind, dRaw] = spec.split(':');
  const d = dRaw === undefined ? 0 : Number(dRaw);
  if (kind === 'usdc') return fmtNum('usdc', 2, v);
  if (kind === 'usd') return fmtNum('usd', 0, v);
  if (kind === 'int') return fmtNum('int', 0, v);
  if (kind === 'dec') return fmtNum('dec', d, v);
  if (kind === 'absdec') return fmtNum('dec', d, Math.abs(v));
  throw new Error(`build-site: unknown e3 format ${spec}`);
}

export interface Ctx { claims: Map<string, Claim>; conclusions: Conclusions; e3: any; e3dt: number }

/** Resolve the {{…}} placeholders of a copy.ts template (see the header of site/copy.ts). Throws on a missing key. */
export function resolveText(tpl: string, ctx: Ctx): string {
  return tpl.replace(/\{\{([^}]+)\}\}/g, (_m, key: string) => {
    if (key === 'e3dt') return String(ctx.e3dt);
    if (key.startsWith('e3:')) {
      const [path, spec] = key.slice(3).split('|');
      return fmtE3(getPath(ctx.e3, path), spec ?? 'usdc');
    }
    const i = key.indexOf(':');
    if (i < 0) throw new Error(`build-site: bad placeholder {{${key}}}`);
    const scope = key.slice(0, i);
    const name = key.slice(i + 1);
    const rec = scope === 'page' ? ctx.conclusions.page_numbers[name] : scope === 'const' ? ctx.conclusions.constants[name] : ctx.claims.get(scope)?.numbers[name];
    if (!rec) throw new Error(`build-site: no number {{${key}}} in site/data/conclusions.json`);
    return rec.text;
  });
}

const usd = (v: number): string => fmtNum('usd', 0, v);
const int = (v: number): string => fmtNum('int', 0, v);
const iso = (ts: number): string => new Date(ts * 1000).toISOString().replace('.000Z', 'Z');
const isoMin = (ts: number): string => new Date(ts * 1000).toISOString().slice(0, 16).replace('T', ' ') + 'Z';

// ---------------------------------------------------------------------------------------------------------------
// chart data and takeaways (every takeaway number is computed here from the dataset rows it describes)
// ---------------------------------------------------------------------------------------------------------------

const CLASS_LINES: readonly [string, number][] = [['no_delay', 0.88], ['no_delay', 0.96], ['delayed_w04', 0.86], ['delayed_w04', 0.9], ['delayed_w95', 0.4]];
function classLabel(wc: string, m: number | null): string {
  const mm = m === null ? '' : `, M = ${m === 0.915 ? '0.915' : m.toFixed(2)}`;
  if (wc === 'no_delay') return `No-delay${mm}${m === 0.915 ? ' (the LLTV line point)' : ''}`;
  if (wc === 'delayed_w04') return `Delayed 8 h${mm}`;
  if (wc === 'delayed_w95') return `Delayed, autonomous listing${mm}`;
  return `${wc}${mm}`;
}
export const OUTCOME_CLASSES = [
  { key: 'cured_recall_alone', label: 'Cured by recall alone (X = $0)', color: 'var(--c-recall)' },
  { key: 'recall_then_sale', label: 'Cured by recall, then sold on a later breach', color: 'var(--c-both)' },
  { key: 'sold_without_recall', label: 'Sold with no recall (E = 0)', color: 'var(--c-sale)' },
  { key: 'monotone_lock', label: 'Monotone lock: the call reverted, nothing sold', color: 'var(--c-lock)' },
  { key: 'armed_open', label: '8 h timer still armed when the window ends', color: 'var(--c-armed)' },
] as const;
export const ORACLES: readonly [string, string][] = [
  ['incumbent', 'Market oracle (the Morpho PT market oracle; base case)'],
  ['membrane_esa_max15', 'ExpirySeriesAdapter, esa_max15'],
  ['membrane_esa_max25', 'ExpirySeriesAdapter, esa_max25'],
  ['membrane_esa_max50', 'ExpirySeriesAdapter, esa_max50'],
  ['fixed_curve', 'Fixed curve (underlying TWAP × linear discount)'],
  ['capped_discount_max', 'Capped discount, calm-window max cap'],
  ['capped_discount_p99', 'Capped discount, calm-window p99 cap'],
];
const BBQ = 'metamorpho:1:0xbeefff209270748ddd194831b3fa287a5386f5bc';
const AAVE_USDC = 'aave-v3:1:0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48';

interface OutRow { label: string; feasible: number; replays: number; calls: number; x_usd: number; fees_usd: number; [k: string]: number | string }
interface OutGroup { label: string; rows: OutRow[] }

function outcomeData(d: Dataset): { classes: typeof OUTCOME_CLASSES; oracles: { id: string; label: string }[]; groups: Record<Ask, Record<string, OutGroup[]>> } {
  return {
    classes: OUTCOME_CLASSES, oracles: ORACLES.map(([id, label]) => ({ id, label })),
    groups: { full_debt: outcomeGroups(d, 'full_debt'), to_B: outcomeGroups(d, 'to_B') },
  };
}
/** The outcome groups under one ask. E1 has E = 0, so the ask is never sent: its rows are the same under both asks. */
function outcomeGroups(d: Dataset, ask: Ask): Record<string, OutGroup[]> {
  const ix = Object.fromEntries(d.columns.map((c, i) => [c, i])) as Record<string, number>;
  const rows = (d.rows as any[][]).filter((r) => r[ix.ask] === ask || (r[ix.event] === 'EV-1' && r[ix.ask] === 'full_debt'));
  const e1note = ask === 'to_B' ? ' (E = 0: the ask is never sent, the same under both asks)' : '';
  const agg = (label: string, pred: (r: any[]) => boolean): OutRow => {
    const o: OutRow = { label, feasible: 0, replays: 0, calls: 0, x_usd: 0, fees_usd: 0 };
    for (const c of OUTCOME_CLASSES) o[c.key] = 0;
    for (const r of rows) {
      if (!pred(r)) continue;
      o.feasible += r[ix.feasible_members]; o.replays += r[ix.replays]; o.calls += r[ix.replays] - r[ix.never_breached];
      for (const c of OUTCOME_CLASSES) (o[c.key] as number) += r[ix[c.key]];
      o.x_usd += r[ix.x_usd]; o.fees_usd += r[ix.fees_usd];
    }
    o.x_usd = Math.round(o.x_usd * 100) / 100; o.fees_usd = Math.round(o.fees_usd * 100) / 100;
    return o;
  };
  const lines = (ev: string, venue: (v: string) => boolean, oracle: string, side: string, extra: readonly [string, number][] = []): OutRow[] =>
    [...CLASS_LINES, ...extra].map(([wc, m]) => agg(classLabel(wc, m), (r) => r[ix.event] === ev && venue(r[ix.venue]) && r[ix.oracle] === oracle && r[ix.side] === side && r[ix.window_class] === wc && r[ix.m] === m));
  const fixed: OutGroup[] = [
    { label: 'EV-3 · Aave USDC lock · P0 oracle · venue Aave Core USDC', rows: lines('EV-3', (v) => v === AAVE_USDC, 'membrane_core', 'base') },
    { label: `EV-1 · the Morpho sUSDe/USDT looper's counterpart · no recall venue (E = 0)${e1note}`, rows: lines('EV-1', (v) => v === 'none (E = 0)', 'incumbent', 'base', [['no_delay', 0.915]]).sort((a, b) => a.label.localeCompare(b.label)) },
    { label: `EV-1 · Aave census accounts · spec mechanism, no recall (E = 0)${e1note}`, rows: [['delayed_w04', 'Census, delayed class'], ['no_delay', 'Census, no-delay class']].map(([wc, l]) => agg(l, (r) => r[ix.event] === 'EV-1' && String(r[ix.venue]).startsWith('census:') && r[ix.window_class] === wc)) },
  ];
  const groups: Record<string, OutGroup[]> = {};
  for (const [o] of ORACLES) {
    groups[o] = [
      { label: 'EV-4 · the real 14-minute dip · base venue side', rows: lines('EV-4', (v) => v === BBQ, o, 'base') },
      { label: 'EV-4 · worst venue side (bbqUSDC pays $0 after t0 + 600 blocks)', rows: lines('EV-4', (v) => v === BBQ, o, 'worst') },
      { label: 'EV-4s · 7-day synthetic repricing · base venue side', rows: lines('EV-4s', (v) => v === BBQ, o, 'base') },
      { label: 'EV-4s · worst venue side', rows: lines('EV-4s', (v) => v === BBQ, o, 'worst') },
      ...fixed,
    ];
  }
  return groups;
}

export const RC_CLASSES = [
  { key: 'rc1', label: 'RC = 1: recall paid all of it', color: 'var(--c-recall)' },
  { key: 'both', label: '0 < RC < 1: recall and a sale', color: 'var(--c-both)' },
  { key: 'rc0', label: 'RC = 0: a sale paid all of it', color: 'var(--c-sale)' },
  { key: 'none', label: 'No RC: nothing committed (a revert or an open timer)', color: 'var(--c-none)', hatch: true },
] as const;
function rcData(d: Dataset): { classes: typeof RC_CLASSES; groups: Record<Ask, { label: string; rows: any[] }[]> } {
  return { classes: RC_CLASSES, groups: { full_debt: rcGroups(d, 'full_debt'), to_B: rcGroups(d, 'to_B') } };
}
function rcGroups(d: Dataset, ask: Ask): { label: string; rows: any[] }[] {
  const ix = Object.fromEntries(d.columns.map((c, i) => [c, i])) as Record<string, number>;
  const labels: Record<string, string> = {
    'EV-4': 'EV-4 · the real dip · every oracle and class line', 'EV-4s': 'EV-4s · synthetic repricing · every oracle and class line',
    'EV-3': 'EV-3 · Aave USDC lock · P0 oracle', 'EV-1 Morpho looper': 'EV-1 · Morpho looper counterpart (E = 0)', 'EV-1 census': 'EV-1 · Aave census, spec mechanism (E = 0)',
  };
  const groups: { label: string; rows: any[] }[] = [];
  for (const r of d.rows as any[][]) {
    const ev = String(r[ix.event]);
    if (r[ix.ask] !== ask && !(ev.startsWith('EV-1') && r[ix.ask] === 'full_debt')) continue;
    const label = `${labels[ev] ?? ev}${ev.startsWith('EV-1') && ask === 'to_B' ? ' (the ask is never sent)' : ''}`;
    let g = groups.find((q) => q.label === label);
    if (!g) { g = { label, rows: [] }; groups.push(g); }
    g.rows.push({
      label: r[ix.side] === 'base' ? (ev.startsWith('EV-1') || ev === 'EV-3' ? 'All calls' : 'Base venue side') : 'Worst venue side', n: r[ix.call_replays],
      rc1: r[ix.rc_1], both: r[ix.rc_0_25] + r[ix.rc_25_50] + r[ix.rc_50_75] + r[ix.rc_75_100], rc0: r[ix.rc_0], none: r[ix.no_rc],
      bins: { rc_0_25: r[ix.rc_0_25], rc_25_50: r[ix.rc_25_50], rc_50_75: r[ix.rc_50_75], rc_75_100: r[ix.rc_75_100] },
    });
  }
  return groups;
}

function soldData(d: Dataset): { rows: any[] } {
  const ix = Object.fromEntries(d.columns.map((c, i) => [c, i])) as Record<string, number>;
  const evLabel = (ev: string): [string, string] => {
    if (ev === 'EV-4') return ['EV-4', 'EV-4 · Aug 25 2026, the real dip'];
    if (ev === 'EV-4s') return ['EV-4s', 'EV-4s · 7-day synthetic repricing'];
    if (ev === 'EV-3') return ['EV-3', 'EV-3 · Apr 2026, Aave USDC lock'];
    if (ev.startsWith('EV-1 Morpho')) return ['EV-1m', 'EV-1 · Oct 10 2025, the Morpho sUSDe/USDT looper'];
    return ['EV-1c', 'EV-1 · Oct 10 2025, the Aave census'];
  };
  const order = ['EV-4', 'EV-4s', 'EV-3', 'EV-1m', 'EV-1c'];
  return {
    rows: (d.rows as any[][]).map((r) => {
      const who = String(r[ix.who]);
      const [event, eventLabel] = evLabel(String(r[ix.event]));
      return {
        event, eventLabel, who: `${who[0].toUpperCase()}${who.slice(1)}`, population: String(r[ix.population]),
        kind: who.startsWith('incumbent') ? 'incumbent' : who.startsWith('census mechanism') ? 'reference' : 'membrane',
        // the ask a Membrane row runs; 'both' where E = 0 (EV-1) or the row is not Membrane's
        ask: who.startsWith('incumbent') || who.startsWith('census mechanism') || event.startsWith('EV-1') ? 'both' : String(r[ix.ask]),
        debt: r[ix.debt_usd], soldRaw: r[ix.sold_usd], costRaw: r[ix.cost_usd], sold: r[ix.sold_per_1m_debt], cost: r[ix.cost_per_1m_debt],
      };
    }).map((r, i) => ({ r, i })).sort((a, b) => order.indexOf(a.r.event) - order.indexOf(b.r.event) || a.i - b.i).map((x) => x.r),
  };
}

export const ASK_PARTS = [
  { key: 'rec', label: 'E: recalled and written off the debt', color: 'var(--c-recall)' },
  { key: 'tm', label: 'Master Transmuter fee on the recall conversion', color: 'var(--c-cost)' },
  { key: 'strand', label: 'DeploymentVault CDT stranded (a USDC vault cannot credit it, B7)', color: 'var(--c-sale)' },
  { key: 'left', label: 'P still deployed in the vault at the end', color: 'var(--c-none)' },
] as const;
const ASK_SLICES: readonly [string, string, string][] = [
  ['EV-4', 'reference: market oracle, base side', 'EV-4 · the real dip · market oracle · base venue side'],
  ['EV-4s', 'reference: market oracle, base side', 'EV-4s · 7-day repricing · market oracle · base venue side'],
  ['EV-4 + EV-4s', 'worst venue side: bbqUSDC pays nothing after t0 + 600 blocks', 'EV-4 and EV-4s · worst venue side (bbqUSDC pays $0 after t0 + 600 blocks)'],
  ['EV-3', 'reference: Aave Core USDC', 'EV-3 · Aave USDC lock · venue Aave Core USDC'],
];
/** Where the deployed principal goes under each ask: E, the Transmuter fee, stranded CDT and what stays deployed, per slice. */
function recallAskData(d: Dataset): { parts: typeof ASK_PARTS; groups: { label: string; rows: any[] }[] } {
  const ix = Object.fromEntries(d.columns.map((c, i) => [c, i])) as Record<string, number>;
  const rows = d.rows as any[][];
  const groups = ASK_SLICES.map(([ev, slice, label]) => ({
    label,
    rows: (['full_debt', 'to_B'] as const).map((ask) => {
      const r = rows.find((q) => q[ix.event] === ev && q[ix.slice] === slice && q[ix.window_class] === 'all' && q[ix.ask] === ask);
      if (!r) throw new Error(`build-site: no recall_ask row ${ev} ${slice} ${ask}`);
      const p = r[ix.p_usd] as number; const rec = r[ix.recalled_usd] as number; const tm = r[ix.transmuter_fee_usd] as number; const left = r[ix.p_left_usd] as number;
      const strand = Math.max(0, Math.round((p - rec - tm - left) * 100) / 100);
      return {
        ask, label: ask === 'full_debt' ? 'Full-debt ask (master today)' : 'To-B ask (owner direction, not built)', p, n: r[ix.call_replays], cured: r[ix.cured], sold: r[ix.sold], x: r[ix.x_usd],
        fees: r[ix.fees_from_collateral_usd], landing: r[ix.landing_ltv_median], calls: r[ix.keeper_calls],
        parts: { rec, tm, strand, left },
      };
    }),
  }));
  return { parts: ASK_PARTS, groups };
}

const DSALR_ORDER: readonly [string, string, string][] = [
  ['master', 'MR-CODE', 'master · MR-CODE (0% on covered debt)'], ['master', 'MR-DESIGN-a-seed', 'master · MR-DESIGN-a-seed'], ['master', 'MR-DESIGN-a-track', 'master · MR-DESIGN-a-track'],
  ['carry', 'MR-CARRY', 'carry · MR-CARRY'], ['carry', 'MR-DESIGN-a-seed', 'carry · MR-DESIGN-a-seed'], ['carry', 'MR-DESIGN-a-track', 'carry · MR-DESIGN-a-track'],
];
function dsalrData(d: Dataset): Record<Ask, { panels: { event: string; title: string; rows: any[] }[] }> {
  return { full_debt: dsalrPanels(d, 'full_debt'), to_B: dsalrPanels(d, 'to_B') };
}
function dsalrPanels(d: Dataset, ask: Ask): { panels: { event: string; title: string; rows: any[] }[] } {
  const ix = Object.fromEntries(d.columns.map((c, i) => [c, i])) as Record<string, number>;
  const titles: Record<string, string> = { 'EV-4': 'EV-4 · the 24 h of the real dip', 'EV-4s': 'EV-4s · 7-day synthetic repricing', 'EV-3': 'EV-3 · the 21.3-day Aave USDC lock window' };
  return {
    panels: ['EV-4', 'EV-4s', 'EV-3'].map((ev) => ({
      event: ev, title: titles[ev],
      rows: DSALR_ORDER.map(([leg, rs, label]) => {
        const r = (d.rows as any[][]).find((q) => q[ix.event] === ev && q[ix.leg] === leg && q[ix.rate_scenario] === rs && (q[ix.ov] === 'ov0' || q[ix.ov] === 'n/a') && q[ix.ask] === ask);
        if (!r) throw new Error(`build-site: no delta_salr row ${ev} ${leg} ${rs}`);
        return { label, n: r[ix.replays], median: r[ix.median_bps], p25: r[ix.p25_bps], p75: r[ix.p75_bps], p10: r[ix.p10_bps], p90: r[ix.p90_bps], mem: r[ix.membrane_salr_median_bps], inc: r[ix.incumbent_salr_median_bps], gap: r[ix.calm_gap_bps_yr] };
      }),
    })),
  };
}

export const E4_XMAX = 3600;
function e4Data(d: Dataset): any {
  const ix = Object.fromEntries(d.columns.map((c, i) => [c, i])) as Record<string, number>;
  const rows = (d.rows as any[][]).filter((r) => r[ix.t_s] <= E4_XMAX).map((r) => [r[ix.t_s], r[ix.oracle_px], r[ix.walk_usd]]);
  const walkMax = Math.max(...(d.rows as any[][]).filter((r) => r[ix.walk_usd] !== null).map((r) => r[ix.walk_usd] as number));
  return { rows, asks: { full_debt: d.extra.recall_asks.rows, to_B: d.extra.recall_asks_to_b.rows }, liquidations: d.extra.liquidations.rows, xmax: E4_XMAX, ymax: Math.ceil(walkMax / 2e6) * 2e6, block0: (d.rows as any[][])[0][ix.block] };
}
export function e4Stats(d: Dataset, ask: Ask = 'full_debt'): { walkMin: number; walkMax: number; askSumMax: number; askMax: number; tAskMax: number; askCalls: number; firstLiq: number; lastLiq: number; oracleLow: number; tLow: number } {
  const ix = Object.fromEntries(d.columns.map((c, i) => [c, i])) as Record<string, number>;
  const walk = (d.rows as any[][]).filter((r) => r[ix.walk_usd] !== null).map((r) => r[ix.walk_usd] as number);
  const asks = (ask === 'to_B' ? d.extra.recall_asks_to_b.rows : d.extra.recall_asks.rows) as number[][];
  const liq = d.extra.liquidations.rows as any[][];
  const px0 = (d.rows as any[][])[0][ix.oracle_px] as number;
  let low = Infinity, tLow = 0;
  for (const r of d.rows as any[][]) if ((r[ix.oracle_px] as number) < low) { low = r[ix.oracle_px]; tLow = r[ix.t_s]; }
  return {
    walkMin: Math.min(...walk), walkMax: Math.max(...walk), askSumMax: Math.max(...asks.map((r) => r[3])), askMax: Math.max(...asks.map((r) => r[2])),
    tAskMax: asks[asks.length - 1][0], askCalls: asks.reduce((a, r) => a + r[1], 0), firstLiq: liq[0][1], lastLiq: liq[liq.length - 1][1], oracleLow: low / px0 - 1, tLow,
  };
}

function e3Data(d: Dataset, e3: any): any {
  const ix = Object.fromEntries(d.columns.map((c, i) => [c, i])) as Record<string, number>;
  const pick = (c: any): boolean => c.leg === 'master' && c.fill === 'back' && c.venue === 'aave_usdc';
  const calls = (e3.q2.calls as any[]).filter(pick);
  const toB = (e3.q2.calls_to_b as any[]).filter(pick);
  return {
    rows: (d.rows as any[][]).map((r) => [r[ix.hour_ts], r[ix.min_available_usd], r[ix.max_utilization], r[ix.borrow_apr], r[ix.usde_twap]]),
    lock: d.extra.lock, exploit_ts: d.extra.exploit_ts, end_ts: d.extra.end_ts,
    calls: calls.map((c, i) => ({ ts: c.ts, member: c.member_key8, r_cure: c.r_cure, label: i === 0 ? 'call 1, before the lock' : 'call 2, in the lock', anchor: 'start', dy: i === 0 ? 30 : 46,
      ask: { full_debt: c.probe_ask, to_B: toB[i].step15_target }, delivered: { full_debt: c.delivered_cdt, to_B: toB[i].delivered_cdt } })),
  };
}
export function e3Stats(d: Dataset): { usdeLo: number; usdeHi: number; availMin: number; aprMax: number; lockFirst: number; lockLast: number } {
  const ix = Object.fromEntries(d.columns.map((c, i) => [c, i])) as Record<string, number>;
  const rows = d.rows as any[][];
  const u = rows.filter((r) => r[ix.usde_twap] !== null).map((r) => r[ix.usde_twap] as number);
  return {
    usdeLo: Math.min(...u) / u[0] - 1, usdeHi: Math.max(...u) / u[0] - 1, availMin: Math.min(...rows.map((r) => r[ix.min_available_usd] as number)),
    aprMax: Math.max(...rows.map((r) => r[ix.borrow_apr] as number)), lockFirst: d.extra.lock.first_ts, lockLast: d.extra.lock.last_ts,
  };
}

function e3BlockData(e3: any): { path: any[]; request: number; requestToB: number; callTs: number; dt: number } {
  const call = e3.q2.calls[5];
  if (call.member_key8 !== '50835ba8' || call.fill !== 'back' || call.leg !== 'master') throw new Error('build-site: analysis/e3-mechanism.json q2.calls[5] is not the in-lock master back call');
  const callTs = call.ts as number;
  const path = (e3.q2.fill_rule_block.vub_path as any[]).map((r) => ({ block: r.block, iso: r.iso, dt: Date.parse(r.iso) / 1000 - callTs, vub: r.vub_end, events: r.events.map((e: any) => ({ kind: e.kind, amount: e.amount })) }));
  const vb = call.venue_block;
  // seconds until other withdrawers had taken back at least 90% of the call block's inflow
  const floor = vb.observed_start + 0.1 * (vb.observed_end - vb.observed_start);
  const after = path.find((r) => r.dt > 0 && r.vub <= floor);
  if (!after) throw new Error('build-site: no block after the call takes the inflow back');
  const tb = e3.q2.calls_to_b[5];
  return { path, request: vb.request, requestToB: tb.dv_withdraw.attempt, callTs, dt: after.dt };
}

// ---------------------------------------------------------------------------------------------------------------
// HTML blocks
// ---------------------------------------------------------------------------------------------------------------

function claimHtml(c: Claim, ctx: Ctx): string {
  const why = WHY[c.id];
  if (!why) throw new Error(`build-site: no WHY line for ${c.id} in site/copy.ts`);
  const filters = c.filters.map((f) => `<li>${esc(f.what)}: <code>${esc(f.table)}</code> ${md(f.filter)}</li>`).join('');
  return `<article class="claim" id="${esc(c.id)}">
<div class="claim-id">${esc(c.id)}</div>
<div class="claim-body">
<h4>${md(c.title)}</h4>
<p>${md(c.claim)}</p>
<p class="why"><span class="tag">Why</span>${md(resolveText(why, ctx))}</p>
<p class="base">Code base: ${md(c.code_base)}</p>
<details class="more"><summary>How it works, evidence, what would refute it, scope</summary>
<dl class="parts">
<dt>How and why</dt><dd>${md(c.how_why)}</dd>
<dt>Evidence</dt><dd>${md(c.evidence)}<ul class="filters">${filters}</ul></dd>
<dt>What would refute it</dt><dd>${md(c.refute)}</dd>
<dt>Scope: what it does not show</dt><dd>${md(c.scope)}</dd>
</dl>
</details>
</div>
</article>`;
}

function glanceTable(sec: Section, caption: string): string {
  if (!sec.table) return '';
  const head = sec.table.columns.map((c) => `<th>${esc(c)}</th>`).join('');
  const body = sec.table.rows.map((r) => `<tr>${r.map((v) => `<td>${md(v)}</td>`).join('')}</tr>`).join('\n');
  return `<div class="scroll"><table class="glance"><caption>${esc(caption)}</caption><thead><tr>${head}</tr></thead><tbody>\n${body}\n</tbody></table></div>`;
}

/** A figure; `take` is one text, or one per recall ask (the page shows the one the "Recall ask" switch selects). */
interface Fig { id: string; title: string; take: string | Record<Ask, string>; src: string; table: string; legend?: boolean; controls?: string; wide?: boolean; label: string }
/** Markup shown only under one ask: the page script toggles `hidden`; with no script the full-debt variant shows. */
function askVariant(tag: string, cls: string, v: Record<Ask, string>): string {
  return ASKS.map((a) => `<${tag} class="${cls}" data-ask="${a.id}"${a.id === 'full_debt' ? '' : ' hidden'}>${v[a.id]}</${tag}>`).join('\n');
}
function figHtml(f: Fig): string {
  return `<figure class="fig${f.wide ? ' wide' : ''}" id="fig-${f.id}">
<h4>${esc(f.title)}</h4>
${typeof f.take === 'string' ? `<p class="take">${f.take}</p>` : askVariant('p', 'take', f.take)}
${f.controls ?? ''}
${f.legend === false ? '' : `<ul class="legend" data-legend="${f.id}"></ul>`}
<div class="chart" data-chart="${f.id}" role="group" aria-label="${esc(f.label)}"></div>
<details><summary>Table view</summary><div class="scroll">${f.table}</div></details>
<p class="src">${f.src}</p>
</figure>`;
}
function srcNote(d: Dataset, file: string): string {
  return `Source: <code>${esc(file)}</code>, ${d.source_filter.map((x) => md(x)).join('; ')}. Code base: ${md(d.code_base)}.`;
}
function table(head: string[], rows: (string | number)[][], numFrom = 1, caption = ''): string {
  return `<table>${caption ? `<caption>${esc(caption)}</caption>` : ''}<thead><tr>${head.map((h, i) => `<th${i >= numFrom ? ' class="n"' : ''}>${esc(h)}</th>`).join('')}</tr></thead><tbody>${rows.map((r) => `<tr>${r.map((v, i) => `<td${i >= numFrom ? ' class="n"' : ''}>${esc(String(v))}</td>`).join('')}</tr>`).join('')}</tbody></table>`;
}

// ---------------------------------------------------------------------------------------------------------------
// the page
// ---------------------------------------------------------------------------------------------------------------

export function buildSite(I: SiteInputs = loadSiteInputs()): { html: string; chartData: any } {
  const C = I.conclusions;
  if (!(I.version in RELEASE_COMMITS)) throw new Error(`build-site: package.json version ${I.version} has no entry in RELEASE_COMMITS`);
  const commit = RELEASE_COMMITS[I.version];
  if (commit === null && !RELEASE_BASE[I.version]) throw new Error(`build-site: release ${I.version} is not committed and has no RELEASE_BASE`);
  const commitText = commit ?? `not committed yet (built on ${RELEASE_BASE[I.version]} with the release's working tree)`;
  if (C.release !== I.version) throw new Error(`build-site: conclusions.json release ${C.release} differs from package.json ${I.version}`);
  if (I.estimatorJs.includes('</script') || I.estimatorJs.includes('<!--')) throw new Error('build-site: estimator.js cannot be inlined (it contains </script or <!--)');
  if (I.client.includes('</script') || I.client.includes('<!--')) throw new Error('build-site: client.js cannot be inlined');
  const claims = new Map(C.claims.map((c) => [c.id, c]));
  const blk = e3BlockData(I.e3);
  const ctx: Ctx = { claims, conclusions: C, e3: I.e3, e3dt: blk.dt };
  const sec = (id: string): Section => { const s = C.sections.find((q) => q.id === id); if (!s) throw new Error(`build-site: no section ${id}`); return s; };
  const claimsOf = (id: string): string => sec(id).claims.map((cid) => { const c = claims.get(cid); if (!c) throw new Error(`build-site: no claim ${cid}`); return claimHtml(c, ctx); }).join('\n');
  for (const c of C.claims) if (!C.sections.some((q) => q.claims.includes(c.id))) throw new Error(`build-site: claim ${c.id} is in no section`);
  const master = C.code_bases.master;
  const carry = C.code_bases.carry;

  // ---- chart data ----
  const outcomes = outcomeData(I.ds.outcomes);
  const chartData = {
    outcomes, rc: rcData(I.ds.rc_histogram), sold: soldData(I.ds.sold_per_1m), dsalr: dsalrData(I.ds.delta_salr),
    e4: e4Data(I.ds.e4_timeseries), e3: e3Data(I.ds.e3_timeseries, I.e3), e3block: blk, estimatorDefault: ESTIMATOR_DEFAULT_PRESET,
    recallAsk: recallAskData(I.ds.recall_ask), asks: ASKS,
  };
  /** One text per ask, built by the same function (every number from the dataset rows of that ask). */
  const perAsk = (f: (ask: Ask) => string): Record<Ask, string> => ({ full_debt: f('full_debt'), to_B: f('to_B') });
  const askName = (ask: Ask): string => (ask === 'full_debt' ? `master ${esc(master)}, full-debt ask` : `master ${esc(master)} liquidation, ${esc(TO_B_LABEL)}`);

  // ---- figure 1: outcome mix ----
  const outTake = (ask: Ask): string => {
    const g = outcomes.groups[ask].incumbent;
    const ev4 = g[0].rows; const sw = g[3].rows; const census = g[6].rows;
    const ev4calls = ev4.reduce((a, r) => a + r.calls, 0);
    const ev4cured = ev4.reduce((a, r) => a + (r.cured_recall_alone as number), 0);
    const ev4lock = ev4.reduce((a, r) => a + (r.monotone_lock as number), 0);
    const swCalls = sw.reduce((a, r) => a + r.calls, 0);
    const swSold = sw.reduce((a, r) => a + (r.recall_then_sale as number) + (r.sold_without_recall as number), 0);
    const swLock = sw.reduce((a, r) => a + (r.monotone_lock as number), 0);
    const swX = sw.reduce((a, r) => a + r.x_usd, 0);
    const lead = ask === 'full_debt'
      ? `On the market oracle, <b>${int(ev4cured)} of ${int(ev4calls)}</b> EV-4 call-replays were cured by recall alone, in every class line, and sold ${usd(ev4.reduce((a, r) => a + r.x_usd, 0))} of collateral.`
      : `Under ${esc(TO_B_LABEL)}, <b>${int(ev4cured)} of ${int(ev4calls)}</b> EV-4 call-replays on the market oracle cure by recall alone and ${usd(ev4.reduce((a, r) => a + r.x_usd, 0))} of collateral is sold; the other ${int(ev4lock)} are small positions whose curing recall reverts LiquidationRaisedLtv (RA-4).`;
    return `${lead} Sales appear only where recall could not deliver: on the EV-4s worst venue side (${int(swSold)} of ${int(swCalls)} call-replays sold, ${usd(swX)} in all; ${int(swLock)} locked) and in E1, which has no recall venue (the spec mechanism sold on ${int(census.reduce((a, r) => a + (r.sold_without_recall as number), 0))} of the ${int(census.reduce((a, r) => a + r.calls, 0))} census accounts; the census itself on ${claims.get('E1-3')!.numbers.census_sales!.text}). Membrane rows: ${askName(ask)}.`;
  };
  const swFees = (ask: Ask): number => outcomes.groups[ask].incumbent[3].rows.reduce((a, r) => a + r.fees_usd, 0);
  const outTableRows = outcomes.groups.full_debt.incumbent.flatMap((g) => g.rows.map((r) => [g.label, r.label, int(r.replays), int(r.calls), ...OUTCOME_CLASSES.map((c) => int(r[c.key] as number)), usd(r.x_usd), usd(r.fees_usd)]));
  const outTable = `<table><caption>Oracle for the E4 rows: <span id="outcomes-oracle-name">${esc(ORACLES[0][1])}</span>. Recall ask: <span id="outcomes-ask-name">${esc(ASKS[0].label)} (${esc(ASKS[0].sub)})</span>. Replays sum both LTV maps (same_ltv, same_buffer).</caption><thead><tr>${['Group', 'Class line', 'Replays', 'Call-replays', ...OUTCOME_CLASSES.map((c) => c.label), 'X sold', 'Fees incl. Transmuter'].map((t, i) => `<th${i >= 2 ? ' class="n"' : ''}>${esc(t)}</th>`).join('')}</tr></thead><tbody id="outcomes-tbody">${outTableRows.map((r) => `<tr>${r.map((v, i) => `<td${i >= 2 ? ' class="n"' : ''}>${esc(String(v))}</td>`).join('')}</tr>`).join('')}</tbody></table>`;
  const fig1: Fig = {
    id: 'outcomes', title: 'What happened to each Membrane counterpart that breached, by event and class line', wide: true,
    label: 'Outcome mix of Membrane call-replays per event and class line, as 100% stacked bars',
    take: perAsk(outTake),
    controls: `<div class="controls"><label for="outcomes-oracle">Oracle for the E4 rows</label><select id="outcomes-oracle">${ORACLES.map(([id, l]) => `<option value="${id}">${esc(id === 'incumbent' ? 'Market oracle (base case)' : l)}</option>`).join('')}</select></div>`,
    table: outTable,
    src: `${srcNote(I.ds.outcomes, 'site/data/outcomes.json')} Each bar is the share of call-replays (replays with at least one keeper call) in each outcome; n is the count. Fees on the EV-4s worst side: ${usd(swFees('full_debt'))} under the full-debt ask, ${usd(swFees('to_B'))} under the to-B ask, summed over alternative scenarios. ${esc(C.constraints14.find((x) => x.includes('Ruling E'))!.replace(/^.*?(The delayed_w95 line)/, '$1'))}`,
  };

  // ---- figure 2: RC ----
  const rc = chartData.rc;
  const rcTake = (ask: Ask): string => {
    const gs = rc.groups[ask];
    const ev4sw = gs[1].rows.find((r: any) => r.label === 'Worst venue side');
    const ev3 = gs.find((g) => g.label.startsWith('EV-3'))!.rows[0];
    const head = ask === 'full_debt' ? 'RC = E/(E + X): E is the debt written off by recall, X the debt repaid by selling collateral.' : `Under ${esc(TO_B_LABEL)}:`;
    return `${head} RC = 1 on ${int(gs[0].rows[0].rc1)} of ${int(gs[0].rows[0].n)} base-side call-replays of E4${gs[0].rows[0].none ? ` (${int(gs[0].rows[0].none)} with nothing committed: cure-lane reverts on small positions, RA-4)` : ''} and ${int(ev3.rc1)} of ${int(ev3.n)} in E3. It falls below 1 only where the venue pays nothing (EV-4s worst side: ${int(ev4sw.both)} part-recall, part-sale; ${int(ev4sw.none)} with nothing committed) and is 0 in E1, where no recall venue was built.`;
  };
  const rcTable = (ask: Ask): string => table(['Event', 'Side', 'Call-replays', 'RC = 1', '0.75 ≤ RC < 1', '0.5 ≤ RC < 0.75', '0.25 ≤ RC < 0.5', '0 < RC < 0.25', 'RC = 0', 'No RC'],
    rc.groups[ask].flatMap((g) => g.rows.map((r: any) => ({ g: g.label, ...r }))).map((r: any) => [r.g, r.label, int(r.n), int(r.rc1), int(r.bins.rc_75_100), int(r.bins.rc_50_75), int(r.bins.rc_25_50), int(r.bins.rc_0_25), int(r.rc0), int(r.none)]), 2,
    ask === 'full_debt' ? 'Full-debt ask (master today).' : 'To-B ask (owner direction 2026-10-05, OQ-18; not built).');
  const fig2: Fig = {
    id: 'rc', title: 'Recall coverage: the share of each liquidation repayment that recall paid',
    label: 'Recall coverage RC = E/(E + X) per event and venue side, as 100% stacked bars',
    take: perAsk(rcTake),
    table: askVariant('div', 'ask-table', perAsk(rcTable)),
    src: `${srcNote(I.ds.rc_histogram, 'site/data/rc_histogram.json')} Spec §4.3. The bin edges of the table view follow the dataset's columns.`,
  };

  // ---- figure 3: sold and cost per $1M ----
  const sr = chartData.sold.rows;
  const soldTake = (ask: Ask): string => {
    const inc4 = sr.find((r: any) => r.event === 'EV-4' && r.kind === 'incumbent');
    const mem4 = sr.find((r: any) => r.event === 'EV-4' && r.kind === 'membrane' && r.ask === ask);
    const inc1 = sr.find((r: any) => r.event === 'EV-1m' && r.kind === 'incumbent');
    const mem1 = sr.find((r: any) => r.event === 'EV-1m' && r.kind === 'membrane');
    const who = ask === 'full_debt' ? `the Membrane counterparts (master ${esc(master)})` : `the Membrane counterparts under ${esc(TO_B_LABEL)}`;
    return `Per $1M of starting debt, Morpho's Aug 25 liquidations seized <b>${usd(inc4.sold)}</b> of collateral and cost the borrowers ${usd(inc4.cost)} in incentive; ${who} sold <b>${usd(mem4.sold)}</b> and paid ${usd(mem4.cost)} in fees. On Oct 10, with no recall venue, the counterpart of the one Morpho USD loop sold ${usd(mem1.sold)} per $1M against Morpho's ${usd(inc1.sold)} (the same under both asks: E = 0). Per $1M normalizes size: a counterpart holds the loop's equity, so its debt is about 1/(1 − L) times smaller.`;
  };
  const fig3: Fig = {
    id: 'sold', title: 'Collateral sold and cost to the borrower, per $1M of debt', wide: true,
    label: 'Collateral sold or seized, and the borrower\'s cost, per $1M of debt, incumbent against Membrane counterpart, per event',
    take: perAsk(soldTake),
    table: table(['Event', 'Who', 'Population', 'Recall ask', 'Debt', 'Sold or seized', 'Cost to the borrower', 'Sold per $1M', 'Cost per $1M'],
      sr.map((r: any) => [r.eventLabel, r.who, r.population, r.ask === 'both' ? (r.kind === 'membrane' ? 'both (E = 0)' : 'n/a') : r.ask === 'to_B' ? 'to B (not built)' : 'full debt', usd(r.debt), usd(r.soldRaw), usd(r.costRaw), usd(r.sold), usd(r.cost)]), 4),
    src: `${srcNote(I.ds.sold_per_1m, 'site/data/sold_per_1m.json')} ${md(I.ds.sold_per_1m.description)}`,
  };

  // ---- figure 4: E4 oracle and liquidity ----
  const s4 = e4Stats(I.ds.e4_timeseries);
  const s4b = e4Stats(I.ds.e4_timeseries, 'to_B');
  const lineSum = claims.get('E4-4')!.numbers.line_sum.text;
  const e4d = chartData.e4;
  const perMin = (e4d.rows as any[][]).filter((r) => r[0] % 60 === 0).map((r) => [`t0 + ${r[0] / 60} min`, r[1].toFixed(6), r[2] === null ? 'not pulled' : usd(r[2])]);
  const e4Lead = `The market oracle fell <b>${fmtNum('spct', 2, s4.oracleLow)}</b> by t0 + ${Math.round(s4.tLow / 60)} min; Morpho's ${int(I.ds.e4_timeseries.extra.liquidations.rows.length)} Liquidate logs came between t0 + ${int(s4.firstLiq)} s and t0 + ${int(s4.lastLiq)} s. Over the same minutes bbqUSDC's withdraw queue never held less than <b>${usd(s4.walkMin)}</b>.`;
  const fig4: Fig = {
    id: 'e4ts', title: 'E4, Aug 25 2026: the oracle dip, Morpho\'s liquidations, and what bbqUSDC could pay', wide: true,
    label: 'E4 time series: market oracle with Morpho liquidations, and bbqUSDC queue liquidity against the recall committed (E + Transmuter fee)',
    take: {
      full_debt: `${e4Lead} The largest single recall ask was ${usd(s4.askMax)}; summing every base call-replay that called in the same 12 s tick (an overcount, since class lines are alternative scenarios) gives at most ${usd(s4.askSumMax)}, and every breached counterpart of one class line together at most ${esc(lineSum)} (E4-4). The venue never bound a recall.`,
      to_B: `${e4Lead} Under ${esc(TO_B_LABEL)} the largest recall a single run commits (E + Transmuter fee) is ${usd(s4b.askMax)} and the largest sum over the runs that first call in one tick ${usd(s4b.askSumMax)}, against ${usd(s4.askMax)} and ${usd(s4.askSumMax)} under the full-debt ask: the to-B ask asks bbqUSDC for far less. The columns show what committed: a to-B call whose small recall rolled back on a LiquidationRaisedLtv revert (RA-4) shows $0.`,
    },
    table: `${table(['Time', 'Market oracle (USD per PT)', 'bbqUSDC queue liquidity'], perMin, 1, 'One row per minute of the first hour.')}
${askVariant('div', 'ask-table', perAsk((ask) => table(['t0 + s', 'Call-replays', 'Largest recall committed (E + Transmuter fee)', 'Summed recall committed (E + Transmuter fee)'], (e4d.asks[ask] as number[][]).map((r) => [int(r[0]), int(r[1]), usd(r[2]), usd(r[3])]), 0, ask === 'full_debt' ? 'Recall committed (E + Transmuter fee) by the base call-replays, grouped by call tick (full-debt ask, master today). A recall that rolled back counts $0.' : 'Recall committed (E + Transmuter fee) by the base call-replays under the to-B ask (owner direction, not built): each run\'s total over its calls, grouped by its first-call tick. A call whose recall rolled back (a cure-lane LiquidationRaisedLtv revert, RA-4) counts $0, so this is not the ask.')))}
${table(['Block', 't0 + s', 'Market', 'Repaid', 'Incentive'], (e4d.liquidations as any[][]).map((r) => [int(r[0]), int(r[1]), String(r[2]).toUpperCase(), usd(r[3]), usd(r[4])]), 3, 'Morpho Liquidate logs.')}`,
    src: `${srcNote(I.ds.e4_timeseries, 'site/data/e4_timeseries.json')} t0 is block 25,829,822 (${iso(I.ds.e4_timeseries.extra.t0_ts)}). The chart shows the first hour; the walk is pulled to t0 + ${int(Math.max(...(I.ds.e4_timeseries.rows as any[][]).filter((r) => r[4] !== null).map((r) => r[1] as number)))} s.`,
  };

  // ---- figure 5: E3 lock ----
  const s3 = e3Stats(I.ds.e3_timeseries);
  const days = new Map<string, any[][]>();
  for (const r of I.ds.e3_timeseries.rows as any[][]) { const k = iso(r[0]).slice(0, 10); if (!days.has(k)) days.set(k, []); days.get(k)!.push(r); }
  const dayRows = [...days].map(([k, rs]) => {
    const u = rs.map((r) => r[5]).filter((x) => x !== null) as number[];
    return [k, usd(Math.min(...rs.map((r) => r[1]))), fmtNum('pct', 2, Math.max(...rs.map((r) => r[2]))), fmtNum('pct', 2, Math.max(...rs.map((r) => r[3]))), u.length ? `${Math.min(...u).toFixed(6)} – ${Math.max(...u).toFixed(6)}` : 'not in the window'];
  });
  const e3pick = (c: any): boolean => c.leg === 'master' && c.fill === 'back' && c.venue === 'aave_usdc';
  const e3full = (I.e3.q2.calls as any[]).filter(e3pick);
  const e3toB = (I.e3.q2.calls_to_b as any[]).filter(e3pick);
  const e3Lead = `Core USDC sat at 99.9% utilization or more from ${isoMin(s3.lockFirst)} to ${isoMin(s3.lockLast)}; its available liquidity touched <b>${usd(s3.availMin)}</b> in some hours and the borrow rate reached ${fmtNum('pct', 2, s3.aprMax)}. The USDe price the Membrane P0 oracle reads moved only <b>${fmtNum('spct', 3, s3.usdeLo)}</b> to ${fmtNum('spct', 3, s3.usdeHi)}, so only two counterparts breached.`;
  const fig5: Fig = {
    id: 'e3ts', title: 'E3, Apr 18 – May 10 2026: the Aave Core USDC lock and the price the Membrane oracle reads', wide: true,
    label: 'E3 time series: Core USDC available liquidity, borrow APR and the USDe TWAP, with the lock and the two Membrane calls',
    take: {
      full_debt: `${e3Lead} The call inside the lock cured from its vault's idle USDC (E3-2, and the E3 section below).`,
      to_B: `${e3Lead} Under ${esc(TO_B_LABEL)} the call inside the lock asks only ${fmtNum('usdc', 2, e3toB[1].step15_target)}: ${fmtNum('usdc', 2, e3toB[1].sources.dv_idle_usdc)} of idle USDC and ${fmtNum('usdc', 2, e3toB[1].sources.external_venue)} from the locked pool, which Aave paid (RA-3).`,
    },
    table: `${table(['UTC day', 'Lowest available', 'Highest utilization', 'Highest borrow APR', 'USDe TWAP range'], dayRows, 1, 'One row per UTC day.')}
${table(['Call (UTC)', 'Counterpart', 'R_cure', 'Asked: full debt', 'Delivered E: full debt', 'Asked: to B (not built)', 'Delivered E: to B', 'Cured (both asks)'], e3full.map((c, i) => [iso(c.ts), c.member_key8, fmtNum('usdc', 2, c.r_cure), fmtNum('usdc', 2, c.probe_ask), fmtNum('usdc', 2, c.delivered_cdt), fmtNum('usdc', 2, e3toB[i].step15_target), fmtNum('usdc', 2, e3toB[i].delivered_cdt), c.cured && e3toB[i].cured ? 'yes' : 'no']), 2, 'The Membrane calls on the Aave Core USDC venue (master, back): the full-debt ask (master today) and the to-B ask (owner direction, not built).')}`,
    src: `${srcNote(I.ds.e3_timeseries, 'site/data/e3_timeseries.json')}`,
  };

  // ---- figure 6: ΔSALR ----
  const seed = (ask: Ask, ev: string): any => chartData.dsalr[ask].panels.find((p) => p.event === ev)!.rows.find((r: any) => r.label === 'master · MR-DESIGN-a-seed');
  const e33 = claims.get('E3-3')!.numbers;
  const dsTake = (ask: Ask): string => `Under MR-DESIGN-a-seed (${askName(ask)}) the median counterpart ends <b>${fmtNum('bps', 0, seed(ask, 'EV-4').median)}</b> (EV-4), ${fmtNum('bps', 0, seed(ask, 'EV-4s').median)} (EV-4s) and <b>${fmtNum('bps', 0, seed(ask, 'EV-3').median)}</b> (EV-3) of equity ahead of its own loop${ask === 'to_B' ? ` (full-debt ask: ${fmtNum('bps', 0, seed('full_debt', 'EV-4').median)}, ${fmtNum('bps', 0, seed('full_debt', 'EV-4s').median)} and ${fmtNum('bps', 0, seed('full_debt', 'EV-3').median)}): a counterpart that cures keeps most of its principal deployed` : ''}. On E4 most of the gap is leverage and Morpho's incentive, not recall (E4-9); on E3 it is the spread: the lock raised the loops' borrow rate while the counterpart's deployed debt earned Aave's supply rate (E3-3). The spread can go negative: ${esc(e33.neg.text)} of ${esc(e33.n.text)} E3 replays are below zero, and no bond pays a borrower's negative spread. MR-DESIGN scenarios are designs, not code; MR-CODE's 0% on covered debt is not Membrane's borrow cost.`;
  const fig6: Fig = {
    id: 'dsalr', title: 'ΔSALR: each counterpart\'s equity return minus its own loop\'s, by rate scenario', wide: true, legend: false,
    label: 'Median and spread of ΔSALR per event and rate scenario',
    take: perAsk(dsTake),
    table: table(['Event', 'Leg', 'Rate scenario', 'ov', 'Recall ask', 'Replays', 'Median', 'p25', 'p75', 'p10', 'p90', 'Counterpart SALR', 'Loop SALR', 'Calm gap / yr'],
      (I.ds.delta_salr.rows as any[][]).map((r) => [r[0], r[1], r[2], r[3], r[13] === 'to_B' ? 'to B (not built)' : 'full debt', int(r[4]), ...[5, 6, 7, 8, 9, 10, 11, 12].map((i) => fmtNum('bps', 0, r[i]))]), 5),
    src: `${srcNote(I.ds.delta_salr, 'site/data/delta_salr.json')} The chart shows ov0 rows (MR-CODE has no ov) of the recall ask the switch selects; the table view has every row. Dot: median; bar: p25 to p75; line: p10 to p90.`,
  };

  // ---- figure 7: the E3 call block ----
  const call5 = I.e3.q2.calls[5];
  const call5b = I.e3.q2.calls_to_b[5];
  if (call5b.member_key8 !== call5.member_key8 || call5b.fill !== 'back' || call5b.policy !== 'recall_to_B') throw new Error('build-site: q2.calls_to_b[5] is not the in-lock to-B back call');
  const fig7: Fig = {
    id: 'e3block', title: 'Core USDC around the in-lock call: liquidity arrives and leaves within blocks', wide: true, legend: false,
    label: 'Aave Core USDC available liquidity at the end of each block around block 24,934,010',
    take: `In the call block a ${fmtNum('usdc', 2, call5.venue_block.inflows)} repay lifted Core USDC from ${fmtNum('usdc', 2, call5.venue_block.observed_start)} to ${fmtNum('usdc', 2, call5.venue_block.observed_end)}; within ${int(blk.dt)} s other withdrawers had taken it back. A withdrawal succeeds only if it lands between the inflow and those outflows. The cure itself needed ${fmtNum('usdc', 2, call5.r_cure)} and the vault's idle USDC covered it either way. Under ${esc(TO_B_LABEL)} the vault needs only ${fmtNum('usdc', 2, call5b.dv_withdraw.attempt)} from Aave, below the ${fmtNum('usdc', 2, call5.venue_block.observed_start)} there before the repay, so the call's place in the block does not matter.`,
    table: table(['Block', 'UTC', 'Seconds from the call', 'Events', 'Available at the block end'], blk.path.map((r) => [int(r.block), r.iso.slice(11, 19), String(r.dt), r.events.map((e: any) => `${e.kind} ${fmtNum('usdc', 2, e.amount)}`).join('; '), fmtNum('usdc', 2, r.vub)]), 4),
    src: 'Source: <code>analysis/e3-mechanism.json</code> q2.fill_rule_block.vub_path (end-of-block virtualUnderlyingBalance, block-pinned chain reads), q2.calls[5] (the master back call of counterpart 50835ba8) and q2.calls_to_b[5] (the same call under the to-B ask, not built). Code base: master 32056e97.',
  };

  // ---- figure 8: the recall ask, paired ----
  const ra = chartData.recallAsk;
  const ra4 = ra.groups[0].rows;
  const fig8: Fig = {
    id: 'recall-ask', title: 'Where the deployed principal goes: the full-debt ask (master today) beside the to-B ask (owner direction, not built)', wide: true,
    label: 'Share of the deployed principal P recalled, paid as Transmuter fee, stranded, or left deployed, under each recall ask, per event',
    take: `On EV-4 the full-debt ask spends <b>${fmtNum('pct', 1, (ra4[0].p - ra4[0].parts.left) / ra4[0].p)}</b> of the counterparts' deployed principal (recall plus the Transmuter fee) and cures ${int(ra4[0].cured)} of ${int(ra4[0].n)} call-replays; ${esc(TO_B_LABEL)} spends <b>${fmtNum('pct', 1, (ra4[1].p - ra4[1].parts.left) / ra4[1].p)}</b> and cures ${int(ra4[1].cured)}. Both sell ${usd(ra4[0].x)} of collateral there. Fees from collateral: ${usd(ra4[0].fees)} against ${usd(ra4[1].fees)}. The to-B ask lands at about B (median ${(ra4[1].landing as number).toFixed(4)}) instead of de-levering to ${(ra4[0].landing as number).toFixed(4)}, so it keeps the carry, and the position can breach again (RA-2); on a small position its fixed fees push the landing above M, so it is called again over ${int(ra4[1].calls)} keeper calls against ${int(ra4[0].calls)} (RA-1). E1 has E = 0: the ask is never sent.`,
    table: table(['Slice', 'Recall ask', 'Call-replays', 'Cured', 'Sold', 'X sold', 'P', 'Recalled E', 'Transmuter fee', 'Stranded CDT', 'P left deployed', 'Fees from collateral', 'Landing LTV, median', 'Keeper calls'],
      ra.groups.flatMap((g) => g.rows.map((r: any) => [g.label, r.label, int(r.n), int(r.cured), int(r.sold), usd(r.x), usd(r.p), usd(r.parts.rec), usd(r.parts.tm), usd(r.parts.strand), usd(r.parts.left), usd(r.fees), r.landing === null ? 'n/a' : (r.landing as number).toFixed(4), int(r.calls)])), 2),
    src: `${srcNote(I.ds.recall_ask, 'site/data/recall_ask.json')} Each recall_to_B row is joined to its baseline twin (every column of the cell, member and latency equal but policy_scenario), so the two bars of a slice cover the same call-replays. The to-B ask is modelled pre-fee with no dMin floor; OQ-18 (a) and (b) are open.`,
  };

  // ---- summary ----
  const summary = SUMMARY.map((it) => `<li>
<h3>${md(resolveText(it.head, ctx))}</h3>
<p class="s-claim">${md(resolveText(it.claim, ctx))}</p>
<dl class="kv"><dt>Why</dt><dd>${md(resolveText(it.why, ctx))}</dd><dt>Dollars</dt><dd>${md(resolveText(it.dollars, ctx))}</dd><dt>Code base</dt><dd>${md(it.base)}</dd></dl>
<p class="refs"><span class="muted">Full claim, evidence and refutation:</span> ${it.refs.map((r) => { if (!claims.has(r)) throw new Error(`build-site: summary refers to unknown claim ${r}`); return `<a href="#${r}">${r}</a>`; }).join(' ')}</p>
</li>`).join('\n');

  // ---- E3 explained ----
  const e3qa = E3_EXPLAINED.map((a) => `<div class="qa">
<p class="q">${esc(a.q)}</p>
<p><strong>${md(resolveText(a.claim, ctx))}</strong></p>
<div><p class="tag">How and why</p><ol class="steps">${a.steps.map((st) => `<li>${md(resolveText(st, ctx))}</li>`).join('')}</ol></div>
<p><span class="tag">Evidence</span>${md(resolveText(a.evidence, ctx))}</p>
<p><span class="tag">What would refute it</span>${md(resolveText(a.refute, ctx))}</p>
<p><span class="tag">Scope</span>${md(resolveText(a.scope, ctx))}</p>
<p class="base">Code base: ${md(a.base)} · Source: ${esc(a.source)}</p>
</div>`).join('\n');

  // ---- stories ----
  const stories = C.stories.items.map((st) => `<div class="story" id="${esc(st.id)}">
<p class="draft">${esc(st.id)} · Draft, not signed by the owner · cell verdict ${esc(st.verdict)}${st.ask === 'to_B' ? ' · to-B cell: owner direction, not built' : ''}</p>
<blockquote>${md(st.sentence)}</blockquote>
<dl class="kv">
<dt>Test</dt><dd>${esc(String(st.words))} words; the one number: ${md(st.number_text)}; cell <code>${esc(st.cell_key)}</code> (<code>${esc(st.hyp_id)}</code>): ${md(st.cell)}. Number from: ${md(st.number_source)}.</dd>
<dt>How</dt><dd>${md(st.mechanism)}</dd>
<dt>Evidence</dt><dd>${md(st.evidence)}</dd>
<dt>Refuted if</dt><dd>${md(st.refute)}</dd>
<dt>Beside it</dt><dd>${md(st.beside)}</dd>
${st.to_b ? `<dt>To B</dt><dd><strong>Under the to-B ask (the owner's direction of 2026-10-05, OQ-18; not built): ${st.to_b.holds ? 'holds' : 'does not hold as written'}</strong>; its number under that ask: ${md(st.to_b.number_text)}. On the ${md(st.to_b.text)}</dd>` : ''}
</dl>
</div>`).join('\n');

  // ---- estimator form ----
  const presets = I.presets.presets as any[];
  if (!presets.some((p) => p.id === ESTIMATOR_DEFAULT_PRESET)) throw new Error('build-site: the default preset is missing');
  const ex = presets.find((p) => p.id === ESTIMATOR_DEFAULT_PRESET).example;
  const opt = (v: string, l: string): string => `<option value="${esc(v)}">${esc(l)}</option>`;
  const estimator = `<div class="est">
<form class="est-form" id="est-form" novalidate>
<div class="field"><label for="est-preset">Historical scenario</label><select id="est-preset">${presets.map((p) => opt(p.id, `${p.hypothetical && !/HYPOTHETICAL/.test(p.label) ? 'HYPOTHETICAL · ' : ''}${p.label}`)).join('')}</select></div>
<div class="preset-note" id="est-preset-note"></div>
<div class="row2">
<div class="field"><label for="est-collateral">Collateral (USD)</label><input id="est-collateral" type="number" inputmode="decimal" min="0" step="any" value="${esc(String(ex.collateralUsd))}"></div>
<div class="field"><label for="est-ltv">Starting LTV</label><input id="est-ltv" type="number" inputmode="decimal" min="0" max="1" step="any" value="${esc(String(ex.ltv))}"></div>
</div>
<div class="field"><label for="est-class">Window class</label><select id="est-class">${opt('no_delay', 'No-delay (no timer)')}${opt('delayed_w04', 'Delayed, 8 h timer (owner-listed)')}${opt('delayed_w95', 'Delayed, autonomous listing')}${opt('delayed_optin_instant', 'Delayed, opt-in instant mode')}</select><span class="hint">Autonomous listing: inside its 90-day onboarding window owner Ruling E removes the delay (not built); today's code still arms the 8 h timer, and the keeper gets only the stipend below T (B12).</span></div>
<div class="field"><label for="est-m">Liquidation line M</label><input id="est-m" type="number" inputmode="decimal" min="0" max="1" step="any" value="${esc(String(ex.M))}"></div>
<div class="field"><label for="est-deployed">Deployed principal P (USD)</label><input id="est-deployed" type="number" inputmode="decimal" min="0" step="any" placeholder="blank: P = D, the whole debt" value=""><span class="hint">0 turns recall off. Blank deploys the whole debt (spec §11 step 3).</span></div>
<div class="field"><label for="est-venue">External venue</label><select id="est-venue">${opt('preset', 'As observed in the scenario')}${opt('frozen', 'Frozen: pays $0 (hypothetical)')}${opt('unlimited', 'Unlimited (never binds)')}</select></div>
<div class="field"><label for="est-leg">Return leg (code base)</label><select id="est-leg">${opt('master', `master ${master}`)}${opt('carry', `carry line (Carry ${carry})`)}</select></div>
<div class="field"><label for="est-tm">Transmuter</label><select id="est-tm" aria-describedby="est-tm-hint">${opt('TM-unbound', 'Unbound (caps never bind)')}${opt('TM-launch-1', 'Launch, 1x')}${opt('TM-launch-10', 'Launch, 10x')}</select><span class="hint" id="est-tm-hint">The launch caps are k·P, and one position recalls at most P, so on this one-position replay neither the caps nor the utilization fee change a number you can see; the setting matters only with many positions drawing on one Transmuter (not modelled here).</span></div>
<div class="field"><label for="est-ask">Recall ask (Step 1.5)</label><select id="est-ask" aria-describedby="est-ask-hint">${opt('full_debt', 'Full debt: master 32056e97 today')}${opt('to_B', 'To B: owner direction 2026-10-05, not built')}${opt('to_cure', 'To cure: lower bound, not built')}</select><span class="hint" id="est-ask-hint">Master asks each vault for up to the whole debt (LiquidationEngine.sol:1314-1320). To B asks only D − B·C, the debt that brings the LTV down to B (spec OQ-18; pre-fee, no dMin floor; not built). To cure asks the least that cures at M (spec §8.2; not built). Everything after the ask is master's code. The page's Recall ask switch sets this too.</span></div>
<div class="field"><label for="est-kfirst">First keeper call after the breach (seconds)</label><input id="est-kfirst" type="number" inputmode="numeric" min="0" step="1" value="12"></div>
<div class="tools"><button class="btn" type="submit">Run again</button><button class="btn" type="button" id="est-reset">Reset to the scenario's example</button></div>
</form>
<div class="est-out-wrap"><p class="sr-only" id="est-live" aria-live="polite" aria-atomic="true"></p><div class="est-out" id="est-out"><p class="muted small">Running the estimator on the example position…</p></div></div>
</div>`;

  // ---- method ----
  const shaRows = [...C.inputs.map((x) => [x.file, x.sha256]), ...Object.entries(I.sha)].map(([f, h]) => [f, h.slice(0, 16)]);
  const datasets = C.datasets.map((d) => `<li><code>${esc(d.file)}</code> (${int(d.rows)} rows): ${md(d.title)}</li>`).join('');

  const body = `<div class="page">
<header class="masthead">
<p class="eyebrow">Membrane · recall coverage dataset · release ${esc(I.version)}</p>
<h1>Recall Coverage</h1>
<p class="dek">Real loop positions from three market events, what Aave and Morpho did to them, and what Membrane's liquidation engine does to the same positions with recall from their vault. Every conclusion states its mechanism, the rows that show it, and what would refute it.</p>
<p class="ledger"><span>Code base <b>master ${esc(master)}</b></span><span>Carry lines <b>master ${esc(master)} + Carry ${esc(carry)}</b></span><span>Recall ask <b>full debt</b> (master today); <b>to B</b> beside it (owner direction 2026-10-05, not built)</span><span>Events <b>E4 · E3 · E1</b> (E2 not built)</span><span>Built from committed files, <b>no RPC</b></span><span>Events are <b>scenarios, not probabilities</b></span></p>
</header>
<nav class="toc" aria-label="Sections"><ul>
<li><a href="#summary">Summary</a></li><li><a href="#historical">Historical coverage</a></li><li><a href="#recall-ask">Recall ask</a></li><li><a href="#e3-explained">E3 explained</a></li><li><a href="#estimator">Estimator</a></li><li><a href="#limits">Limits and draft stories</a></li><li><a href="#method">Method and sources</a></li>
</ul>
<div class="askbar" role="radiogroup" aria-label="Recall ask shown in the charts and the estimator">
<span class="askbar-l" aria-hidden="true">Recall ask</span>
${ASKS.map((a) => `<input type="radio" name="recall-ask" id="ask-${a.id}" value="${a.id}"${a.id === 'full_debt' ? ' checked' : ''}><label for="ask-${a.id}">${esc(a.label)} <small>${esc(a.sub)}</small></label>`).join('\n')}
</div>
<p class="askflag" data-ask="to_B" hidden>Charts show ${esc(TO_B_LABEL)}: recall_to_B rows, never today's Membrane behaviour. Pre-fee, no dMin floor (OQ-18 (a), (b) open).</p>
</nav>

<section class="major" id="summary">
<header><p class="eyebrow">Summary</p><h2>What the replays show</h2>
<p class="muted">The ${['one', 'two', 'three', 'four', 'five', 'six'][SUMMARY.length - 1]} conclusions that matter most. Each gives the mechanism in one line and the dollars beside it; the linked claims carry the evidence, the filters that reproduce it, and what would refute it. Every to-B figure is the owner's direction of 2026-10-05 (OQ-18), not built.</p></header>
<ol class="summary">
${summary}
</ol>
</section>

<section class="major" id="historical">
<header><p class="eyebrow">Historical coverage</p><h2>Three events, replayed</h2></header>
<div class="prose">${paras(sec('tested').paragraphs ?? [])}</div>
<dl class="kv" aria-label="Terms">
<dt>RC</dt><dd>Recall coverage, E/(E + X) over a replay: the share of the liquidation repayment that recall paid (spec §4.3).</dd>
<dt>E</dt><dd>Debt written off by recall: CDT the vault chain delivered.</dd>
<dt>X</dt><dd>Debt repaid by selling collateral: the exposed slice.</dd>
<dt>M, B</dt><dd>M is the liquidation line; B = M − 3pp is the sale's restore target. B is not a borrow limit on master.</dd>
<dt>Replay</dt><dd>One counterpart run through the engine under one scenario; a call-replay is one with at least one keeper call.</dd>
</dl>

<div class="sub" id="across"><header><h3>Across the events</h3></header>
<div class="figs">
${figHtml(fig1)}
${figHtml(fig2)}
${figHtml(fig3)}
${figHtml(fig6)}
</div>
</div>

<div class="sub" id="recall-ask"><header><h3>${md(sec('recall_ask').title)}</h3>${paras(sec('recall_ask').paragraphs ?? [])}</header>
${glanceTable(sec('recall_ask'), 'The recall ask at a glance: full-debt ask (master today) / to-B ask (owner direction, not built) over the same call-replays.')}
<div class="figs">${figHtml(fig8)}</div>
<div class="tools"><button class="btn" type="button" data-toggle-details="#ra-claims">Open all details</button></div>
<div class="claims" id="ra-claims">
${claimsOf('recall_ask')}
</div>
</div>

<div class="sub" id="e4"><header><h3>${md(sec('e4').title)}</h3>${paras(sec('e4').paragraphs ?? [])}</header>
${glanceTable(sec('e4'), 'EV-4 at a glance. Incumbent: observed on chain.')}
<div class="figs">${figHtml(fig4)}</div>
<div class="tools"><button class="btn" type="button" data-toggle-details="#e4-claims">Open all details</button></div>
<div class="claims" id="e4-claims">
${claimsOf('e4')}
</div>
</div>

<div class="sub" id="e3"><header><h3>${md(sec('e3').title)}</h3>${paras(sec('e3').paragraphs ?? [])}</header>
${glanceTable(sec('e3'), 'EV-3 at a glance.')}
<div class="figs">${figHtml(fig5)}</div>
<div class="tools"><button class="btn" type="button" data-toggle-details="#e3-claims">Open all details</button></div>
<div class="claims" id="e3-claims">
${claimsOf('e3')}
</div>
</div>

<div class="sub" id="e1"><header><h3>${md(sec('e1').title)}</h3>${paras(sec('e1').paragraphs ?? [])}</header>
${glanceTable(sec('e1'), 'EV-1 at a glance.')}
<div class="tools"><button class="btn" type="button" data-toggle-details="#e1-claims">Open all details</button></div>
<div class="claims" id="e1-claims">
${claimsOf('e1')}
</div>
</div>
</section>

<section class="major" id="e3-explained">
<header><p class="eyebrow">E3 explained</p><h2>How no Aave loop came near liquidation, and how recall delivered at 100% utilization</h2>
<p class="muted">The owner's two questions about the KelpDAO rsETH exploit and the Aave USDC lock, answered in claim form from analysis/e3-mechanism.md, whose numbers are rebuilt from block-pinned chain reads committed to the repository.</p></header>
${e3qa}
<div class="figs">${figHtml(fig7)}</div>
</section>

<section class="major" id="estimator">
<header><p class="eyebrow">Coverage estimator</p><h2>Run one position through a historical scenario</h2>
<p class="muted">The estimator is <code>estimator/estimator.js</code>, inlined unchanged: a port of the package engine (master ${esc(master)}, or a carry line), the CuratorVault → DeploymentVault → external venue chain, and the Aave and Morpho rule liquidators, checked against the package engine on seeded random cases and named edge cases (test/estimator.engine.test.ts). It opens on an example E4 position. Change any field and it runs again.</p>
<p class="small muted">It models one position in a vault that holds only its principal, debt flat inside the event, the scenario's price path as the oracle, and a sale discount model rather than an order book. Hypothetical presets are labeled. Rule liquidators take every liquidatable tick, and they see the same collateral and debt as the counterpart, so a position above an incumbent's own line is liquidated there at once.</p></header>
${estimator}
</section>

<section class="major" id="limits">
<header><p class="eyebrow">Limits</p><h2>What this does not show</h2>
<div class="prose">${paras(sec('e3_limits').paragraphs ?? [])}${paras(sec('gaps').paragraphs ?? [])}</div></header>
<div class="tools"><button class="btn" type="button" data-toggle-details="#limit-claims">Open all details</button></div>
<div class="claims" id="limit-claims">
${claimsOf('e3_limits')}
${claimsOf('gaps')}
</div>
<div class="sub"><header><h3>What would change the conclusion</h3></header>
<ul class="plain">${C.changes.map((x) => `<li>${md(x)}</li>`).join('')}</ul>
</div>
<div class="sub" id="stories"><header><h3>Candidate one-sentence stories: drafts, not signed</h3>
<div class="prose">${paras(C.stories.intro)}</div></header>
${stories}
</div>
</section>

<section class="major" id="method">
<header><p class="eyebrow">Method and sources</p><h2>How this page is built</h2></header>
<div class="prose">
<p>Dataset release <strong>${esc(I.version)}</strong>, ${commit ? `committed at <code>${esc(commit)}</code>` : esc(commitText)}. Membrane lines model <strong>master <code>${esc(master)}</code></strong>; carry lines model ${md(C.code_bases.carry_phrase)}. The specification is <code>${esc(SPEC_PATH)}</code>; the dataset's own results are <code>data/RESULTS.md</code>, and this page's conclusions are <code>CONCLUSIONS.md</code>, rendered from the same <code>site/data/conclusions.json</code>.</p>
<p><strong>Claim standard.</strong> ${md(C.claim_standard)}</p>
<p>Every number in a claim is computed by <code>site/conclusions.ts</code> from committed files with no RPC call and stored with its source. The page is built by <code>site/build-site.ts</code> from those files; the hand-written lines (the one-line whys, the summary and the E3 answers, in <code>site/copy.ts</code>) take every number from the same JSON, and a test checks that each one appears there. Wallets appear only as short prefixes of salted hashes made with the repo's dev salt, which is not private (G-4).</p>
</div>
<div class="sub"><header><h3>Rules applied to every sentence (spec §14)</h3></header><ul class="plain">${C.constraints14.map((x) => `<li>${md(x)}</li>`).join('')}</ul></div>
<div class="sub"><header><h3>Chart datasets</h3></header><ul class="plain">${datasets}</ul></div>
<div class="sub"><header><h3>Inputs (sha256, first 16 hex)</h3></header><div class="scroll">${table(['File', 'sha256'], shaRows, 2)}</div></div>
<div class="sub"><header><h3>Reproduce</h3></header>
<pre>node --experimental-strip-types --no-warnings site/conclusions.ts      # site/data/*.json and CONCLUSIONS.md
node --experimental-strip-types --no-warnings site/build-site.ts      # this page
node --experimental-strip-types --no-warnings --test test/site.build.test.ts test/site.conclusions.test.ts</pre>
</div>
</section>
<footer class="colophon">Recall Coverage · research/recall-dataset release ${esc(I.version)} (${esc(commit ?? `built on ${RELEASE_BASE[I.version]}`)}) · master ${esc(master)} · carry ${esc(carry)}</footer>
</div>`;

  const html = I.template
    .replace('<!--@BODY-->', () => body)
    .replace('<!--@CHART_DATA-->', () => scriptJson(chartData))
    .replace('<!--@PRESETS-->', () => I.presetsText.trim().replace(/</g, '\\u003c'))
    .replace('<!--@ESTIMATOR-->', () => I.estimatorJs + ESTIMATOR_EXPOSE)
    .replace('<!--@CLIENT-->', () => I.client);
  return { html, chartData };
}

function main(): void {
  const { html } = buildSite();
  if (process.argv.includes('--check')) {
    if (!existsSync(OUT_HTML) || read(OUT_HTML) !== html) { process.stderr.write('site/recall-coverage.html is not current: run site/build-site.ts\n'); process.exit(1); }
    process.stderr.write('site/recall-coverage.html is current\n');
    return;
  }
  writeFileSync(OUT_HTML, html);
  process.stderr.write(`wrote site/recall-coverage.html (${Buffer.byteLength(html)} bytes, sha256 ${sha256(html).slice(0, 16)})\n`);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) main();
