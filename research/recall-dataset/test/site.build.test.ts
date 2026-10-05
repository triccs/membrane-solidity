// The Recall Coverage page (site/recall-coverage.html, built by site/build-site.ts):
//   1. the build is deterministic and the committed page is current;
//   2. the page embeds estimator/estimator.js byte for byte (plus the one exposure line) and estimator/presets.json as data,
//      and the estimator module exports every name the exposure line uses;
//   3. the Artifact page contract: no doctype / html / head / body tags, <title> then <style> first, a 2–4 word title,
//      external resources only from the allowed hosts, every color a token redefined in both dark blocks, no literal
//      colors in rules or in the page script, no fetch / dialogs / print / iframes / downloads, size under 5 MB,
//      form controls with labels, unique ids;
//   4. the claim standard: every claim of site/data/conclusions.json is on the page with its claim, a one-line why, its
//      code base, and its how / evidence (with filters) / refutation / scope;
//   5. every number in the hand-written text (site/copy.ts) comes from conclusions.json or analysis/e3-mechanism.md, with
//      negative controls (a hand-typed number and a missing placeholder are caught);
//   6. chart takeaways recompute independently from the raw site/data rows, and agree with the claims where both state them;
//   7. the default estimator example runs and cures (the page opens on a realistic working state), and §14 phrasing holds;
//   8. (release 0.2.3) the Recall ask switch: both asks in the chart data, every to-B variant hidden at load and labeled
//      "not built", the estimator's ask control, and the paired recall-ask figure.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createHash } from 'node:crypto';
import {
  buildSite, loadSiteInputs, resolveText, md, OUT_HTML, ESTIMATOR_JS, PRESETS_JSON, ESTIMATOR_EXPOSE, PKG_DIR, ESTIMATOR_DEFAULT_PRESET, ASKS, RELEASE_COMMITS, RELEASE_BASE,
} from '../site/build-site.ts';
import type { Ctx } from '../site/build-site.ts';
import { E3_EXPLAINED, SUMMARY, WHY } from '../site/copy.ts';
import { fmtNum } from '../site/conclusions.ts';

const inputs = loadSiteInputs();
const { html } = buildSite(inputs);
const committed = readFileSync(OUT_HTML, 'utf8');
const C = inputs.conclusions;
const e3md = readFileSync(join(PKG_DIR, 'analysis', 'e3-mechanism.md'), 'utf8');

function scriptById(page: string, id: string): string {
  const m = page.match(new RegExp(`<script[^>]*\\bid="${id}"[^>]*>([\\s\\S]*?)</script>`));
  if (!m) throw new Error(`no script #${id}`);
  return m[1];
}
function ctxOf(): Ctx {
  // the same context the build uses, rebuilt from the page's own chart data (e3dt is the only computed placeholder)
  const chart = JSON.parse(scriptById(html, 'chart-data')) as { e3block: { dt: number } };
  return { claims: new Map(C.claims.map((c) => [c.id, c as any])), conclusions: C as any, e3: inputs.e3, e3dt: chart.e3block.dt };
}

test('the build is deterministic and the committed page is current', () => {
  const again = buildSite(loadSiteInputs()).html;
  assert.equal(again, html, 'two builds differ');
  assert.equal(committed, html, 'site/recall-coverage.html is not current: run site/build-site.ts');
});

test('estimator.js is inlined byte for byte, and presets.json as data', async () => {
  const js = readFileSync(ESTIMATOR_JS, 'utf8');
  const inlined = scriptById(committed, 'estimator-js');
  assert.equal(inlined, js + ESTIMATOR_EXPOSE, 'the estimator script is not estimator.js + the exposure line');
  assert.ok(inlined.startsWith(js));
  assert.equal(createHash('sha256').update(inlined.slice(0, js.length)).digest('hex'), createHash('sha256').update(js).digest('hex'));
  assert.match(committed, /<script type="module" id="estimator-js">/);
  const presets = JSON.parse(scriptById(committed, 'presets-data'));
  assert.deepEqual(presets, JSON.parse(readFileSync(PRESETS_JSON, 'utf8')));
  // every name the exposure line hands to the page is a real export of the module
  const mod = await import('../estimator/estimator.js') as Record<string, unknown>;
  const names = ESTIMATOR_EXPOSE.match(/\{([^}]*)\}/)![1].split(',').map((s) => s.trim());
  for (const n of names) assert.ok(n in mod, `estimator.js does not export ${n}`);
  // the HTML parser cannot end a script early: four script elements, four closing tags, nothing escapable inside
  assert.equal((committed.match(/<script\b[^>]*>[\s\S]*?<\/script>/g) ?? []).length, 4);
  const outside = committed.replace(/<script\b[^>]*>[\s\S]*?<\/script>/g, '');
  assert.ok(!outside.includes('<script') && !outside.includes('</script'), 'a script element ended early');
  for (const id of ['chart-data', 'presets-data', 'estimator-js', 'page-js']) assert.ok(!scriptById(committed, id).includes('<!--'), `#${id} contains <!--`);
});

test('the page follows the Artifact page contract', () => {
  assert.doesNotMatch(html, /<(!doctype|html|head|body)[\s>]/i, 'skeleton tags are added at publish');
  assert.ok(html.startsWith('<title>Recall Coverage</title>'), 'the page starts with its <title>');
  const title = html.match(/<title>([^<]*)<\/title>/)![1];
  const words = title.trim().split(/\s+/).length;
  assert.ok(words >= 2 && words <= 4, `title "${title}" is not 2–4 words`);
  const styleAt = html.indexOf('<style>');
  assert.ok(styleAt > 0 && styleAt < 8192, '<style> sits near the top');
  assert.ok(Buffer.byteLength(html) < 5 * 1024 * 1024, 'page under 5 MB');
  // external resources: stylesheets from Google Fonts only; no external scripts; nothing else fetched
  for (const m of html.matchAll(/<link\b[^>]*>/g)) {
    const href = m[0].match(/href="([^"]+)"/)?.[1] ?? '';
    assert.ok(/^https:\/\/fonts\.(googleapis|gstatic)\.com(\/|$)/.test(href), `link to ${href}`);
  }
  for (const m of html.matchAll(/<script\b[^>]*>/g)) assert.doesNotMatch(m[0], /\bsrc=/, 'scripts are inline');
  assert.doesNotMatch(html, /<(iframe|object|embed|img)\b/i);
  const pageCode = scriptById(html, 'page-js') + inputs.template;
  for (const bad of [/\bfetch\(/, /XMLHttpRequest/, /\balert\(/, /\bconfirm\(/, /\bprompt\(/, /window\.print/, /\bdownload=/, /\.innerHTML\s*=/, /insertAdjacentHTML/]) assert.doesNotMatch(pageCode, bad, `page code uses ${bad}`);
  // theme: every :root token is redefined in both dark blocks with color-scheme: dark; no literal colors elsewhere
  const css = html.slice(styleAt, html.indexOf('</style>'));
  const rootBlock = css.match(/:root \{([\s\S]*?)\n\}/)![1];
  const mediaBlock = css.match(/:root:not\(\[data-theme="light"\]\) \{([\s\S]*?)\n {2}\}/)![1];
  const darkBlock = css.match(/:root\[data-theme="dark"\] \{([\s\S]*?)\n\}/)![1];
  const tokens = (b: string): Map<string, string> => new Map([...b.matchAll(/(--[\w-]+):\s*([^;]+);/g)].map((m) => [m[1], m[2].trim()]));
  const light = tokens(rootBlock), dmedia = tokens(mediaBlock), dtheme = tokens(darkBlock);
  const colorTokens = [...light].filter(([, v]) => /^#|^rgb/.test(v)).map(([k]) => k);
  assert.ok(colorTokens.length >= 20);
  for (const k of colorTokens) {
    assert.ok(dmedia.has(k), `${k} missing from the prefers-color-scheme dark block`);
    assert.equal(dtheme.get(k), dmedia.get(k), `${k}: the two dark blocks differ`);
  }
  for (const [k] of dmedia) assert.ok(light.has(k), `${k} has no light definition on :root`);
  assert.match(mediaBlock, /color-scheme: dark/);
  assert.match(darkBlock, /color-scheme: dark/);
  assert.match(css, /body \{[^}]*background: var\(--bg\);[^}]*color: var\(--ink\);/);
  const rules = css.replace(/:root \{[\s\S]*?\n\}/, '').replace(/@media \(prefers-color-scheme: dark\) \{[\s\S]*?\n {2}\}\n\}/, '').replace(/:root\[data-theme="dark"\] \{[\s\S]*?\n\}/, '');
  assert.doesNotMatch(rules, /#[0-9a-f]{3,8}\b/i, 'a literal hex color outside the token blocks');
  assert.doesNotMatch(rules, /\brgba?\(|\bhsla?\(/i, 'a literal rgb() / hsl() color outside the token blocks');
  assert.doesNotMatch(scriptById(html, 'page-js'), /#[0-9a-f]{6}\b/i, 'a literal hex color in the page script');
  assert.match(css, /@media \(prefers-reduced-motion: reduce\)/);
  assert.match(css, /:focus-visible/);
  assert.match(css, /top: env\(safe-area-inset-top, 0px\)/, 'the sticky bar keeps the safe-area inset');
  // a side gutter of at least 16px on one wrapper, vertical padding with padding-block
  assert.match(css, /\.page \{[^}]*padding-inline: max\(16px,[^}]*padding-block:/);
  // form controls: stable ids, each with a <label for>
  const ids = [...html.matchAll(/<(?:input|select)\b[^>]*\bid="([^"]+)"/g)].map((m) => m[1]);
  assert.ok(ids.length >= 10);
  for (const id of ids) assert.ok(html.includes(`<label for="${id}"`), `control #${id} has no label`);
  // unique element ids
  const all = [...html.replace(/<script[\s\S]*?<\/script>/g, '').matchAll(/\sid="([^"]+)"/g)].map((m) => m[1]);
  assert.equal(new Set(all).size, all.length, `duplicate ids: ${all.filter((x, i) => all.indexOf(x) !== i).join(', ')}`);
  // every in-page link points at an element of the page
  for (const m of html.matchAll(/href="#([^"]+)"/g)) assert.ok(all.includes(m[1]), `link to missing #${m[1]}`);
});

test('every claim is on the page with its claim, why, code base and the four further parts', () => {
  assert.equal(C.claims.length, 26);
  const ctx = ctxOf();
  for (const c of C.claims) {
    const at = html.indexOf(`<article class="claim" id="${c.id}">`);
    assert.ok(at >= 0, `claim ${c.id} missing`);
    const block = html.slice(at, html.indexOf('</article>', at));
    assert.ok(block.includes(md(c.claim)), `${c.id}: claim text`);
    assert.ok(WHY[c.id] && WHY[c.id].length > 40, `${c.id}: no one-line why in site/copy.ts`);
    assert.ok(block.includes(`<p class="why"><span class="tag">Why</span>${md(resolveText(WHY[c.id], ctx))}</p>`), `${c.id}: why line`);
    assert.ok(block.includes(md(c.code_base)), `${c.id}: code base`);
    // the claim and its why are outside the <details>, so they are visible at rest
    assert.ok(block.indexOf('class="why"') < block.indexOf('<details'), `${c.id}: why is hidden`);
    for (const [label, text] of [['How and why', c.how_why], ['Evidence', c.evidence], ['What would refute it', c.refute], ['Scope: what it does not show', c.scope]] as const) {
      assert.ok(block.includes(`<dt>${label}</dt><dd>${md(text)}`), `${c.id}: ${label}`);
    }
    for (const f of c.filters) assert.ok(block.includes(`<code>${f.table.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')}</code>`), `${c.id}: filter table ${f.table}`);
  }
  for (const id of Object.keys(WHY)) assert.ok(C.claims.some((c) => c.id === id), `WHY line for unknown claim ${id}`);
  // the stories are marked as drafts, and the E3 explanation is its own section
  for (const s of C.stories.items) assert.ok(html.includes(`<p class="draft">${s.id} · Draft, not signed by the owner`), `${s.id} not marked draft`);
  assert.match(html, /<section class="major" id="e3-explained">/);
  const e3sec = html.slice(html.indexOf('<section class="major" id="e3-explained">'), html.indexOf('<section class="major" id="estimator">'));
  const count = (needle: string): number => e3sec.split(needle).length - 1;
  assert.equal(count('<p class="tag">How and why</p>'), E3_EXPLAINED.length);
  for (const part of ['Evidence', 'What would refute it', 'Scope']) assert.equal(count(`<span class="tag">${part}</span>`), E3_EXPLAINED.length, `E3 explained: ${part}`);
  for (const a of E3_EXPLAINED) assert.ok(e3sec.includes(a.q.replace(/'/g, '&#39;')) || e3sec.includes(a.q), `E3 explained: ${a.q}`);
});

// ---- hand-written numbers -------------------------------------------------------------------------------------

/** Numeric tokens of a text, after dropping identifiers that contain digits (claim ids, events, OQ numbers, §, file:line). */
function numbersIn(s: string): string[] {
  const t = s
    .replace(/\b(?:E\d|G|S|C)-?\d+(?:–C\d+)?\b/g, ' ')
    .replace(/\bEV-\d+[a-z]?\b/g, ' ')
    .replace(/\b[A-Z]{2,}(?:-[A-Za-z0-9]+)+\b/g, ' ')
    .replace(/§\d+(?:\.\d+)*/g, ' ')
    .replace(/[\w.]+\.(?:sol|ts|json|md|gz):[\d,\- ]+/g, ' ')
    .replace(/:\d+(?:-\d+)?/g, ' ');
  return [...t.matchAll(/[−+]?\$?\d(?:[\d,]*\d)?(?:\.\d+)?(?:%|×| bps|K\b|M\b|B\b)?/g)].map((m) => m[0]);
}
const corpus = JSON.stringify(C) + '\n' + e3md;
function unsourced(text: string): string[] {
  return numbersIn(text).filter((n) => !corpus.includes(n));
}

test('every number in the hand-written text comes from conclusions.json or e3-mechanism.md', () => {
  const ctx = ctxOf();
  const texts: string[] = [];
  for (const w of Object.values(WHY)) texts.push(resolveText(w, ctx));
  for (const it of SUMMARY) for (const k of ['head', 'claim', 'why', 'dollars'] as const) texts.push(resolveText(it[k], ctx));
  for (const a of E3_EXPLAINED) {
    for (const k of ['claim', 'evidence', 'refute', 'scope'] as const) texts.push(resolveText(a[k], ctx));
    for (const st of a.steps) texts.push(resolveText(st, ctx));
  }
  let checked = 0;
  for (const t of texts) {
    assert.deepEqual(unsourced(t), [], `unsourced number in: ${t}`);
    assert.ok(html.includes(md(t)), `the page does not carry: ${t.slice(0, 80)}`);
    checked += numbersIn(t).length;
  }
  assert.ok(checked > 120, `only ${checked} numbers checked`);
  // the E3 explanation quotes the E3 analysis (the in-lock repay, the venue request, the seconds until it was withdrawn)
  for (const n of ['$180,483.60', '$7,484.09', '$187,967.69', '$186,713.87', '$543.33', '$1,917.60']) assert.ok(html.includes(n) && e3md.includes(n), n);
  assert.ok(e3md.includes(`within ${ctx.e3dt} seconds`), 'the computed withdrawal delay matches e3-mechanism.md');
});

test('negative controls: a hand-typed number and a missing placeholder are caught', () => {
  const ctx = ctxOf();
  assert.deepEqual(unsourced(resolveText('The cure needed {{E3-2:rcure}}, not $123,457.', ctx)), ['$123,457']);
  assert.deepEqual(unsourced('Morpho took $945.9K of incentive.'), ['$945.9K']);
  assert.throws(() => resolveText('{{E4-2:no_such_number}}', ctx), /no number/);
  assert.throws(() => resolveText('{{e3:q2.no_such_path|usdc}}', ctx), /no q2.no_such_path/);
  assert.throws(() => resolveText('{{nonsense}}', ctx), /bad placeholder/);
});

test('summary items name the code base and give the exposed slice and fees in dollars (spec §14)', () => {
  const ctx = ctxOf();
  assert.ok(SUMMARY.length >= 3 && SUMMARY.length <= 6);
  for (const it of SUMMARY) {
    assert.match(it.base, /32056e97/);
    const dollars = resolveText(it.dollars, ctx);
    assert.match(dollars, /X = (−)?\$|sold \$|sold X = \$/, `no exposed slice in: ${dollars}`);
    assert.match(dollars, /fee/i, `no fees in: ${dollars}`);
    for (const r of it.refs) assert.ok(html.includes(`<a href="#${r}">${r}</a>`));
  }
});

// ---- chart takeaways, recomputed from the raw rows ------------------------------------------------------------

const ds = (id: string): any => JSON.parse(readFileSync(join(PKG_DIR, 'site', 'data', `${id}.json`), 'utf8'));
/** The take of a figure as the page opens: the full-debt variant when the figure has one per recall ask. */
const figTake = (id: string, ask: 'full_debt' | 'to_B' = 'full_debt'): string => {
  const at = html.indexOf(`id="fig-${id}"`);
  const end = html.indexOf('</figure>', at);
  const fig = html.slice(at, end);
  const variant = fig.indexOf(`<p class="take" data-ask="${ask}"`);
  const p = variant >= 0 ? variant : fig.indexOf('<p class="take">');
  return fig.slice(p, fig.indexOf('</p>', p));
};

test('E4 figure: the queue walk minimum and the largest asks recompute from e4_timeseries and agree with E4-4', () => {
  const d = ds('e4_timeseries');
  const wi = d.columns.indexOf('walk_usd');
  let min = Infinity;
  for (const r of d.rows) if (r[wi] !== null && r[wi] < min) min = r[wi];
  const asks = d.extra.recall_asks.rows as number[][];
  let sumMax = 0, single = 0;
  for (const r of asks) { if (r[3] > sumMax) sumMax = r[3]; if (r[2] > single) single = r[2]; }
  const take = figTake('e4ts');
  const e44 = C.claims.find((c) => c.id === 'E4-4')!.numbers;
  assert.equal(fmtNum('usd', 0, min), e44.w_min.text);
  assert.equal(fmtNum('usd', 0, single), e44.max_ask.text);
  assert.ok(take.includes(`<b>${e44.w_min.text}</b>`) && take.includes(e44.max_ask.text) && take.includes(fmtNum('usd', 0, sumMax)) && take.includes(e44.line_sum.text));
  assert.equal(d.extra.liquidations.rows.length, C.claims.find((c) => c.id === 'E4-1')!.numbers.logs.value);
});

test('outcome figure: the market-oracle EV-4 base rows give 532 of 532 cures, as E4-2 states', () => {
  const d = ds('outcomes');
  const ix = Object.fromEntries((d.columns as string[]).map((c, i) => [c, i]));
  let calls = 0, cured = 0, x = 0;
  for (const r of d.rows) {
    if (r[ix.event] !== 'EV-4' || r[ix.oracle] !== 'incumbent' || r[ix.side] !== 'base' || r[ix.ask] !== 'full_debt') continue;
    calls += r[ix.replays] - r[ix.never_breached]; cured += r[ix.cured_recall_alone]; x += r[ix.x_usd];
  }
  const e42 = C.claims.find((c) => c.id === 'E4-2')!.numbers;
  assert.equal(calls, e42.calls.value);
  assert.equal(cured, e42.calls.value);
  assert.equal(x, 0);
  assert.ok(figTake('outcomes').includes(`<b>${cured} of ${calls}</b>`));
  // the chart data's groups add up to the dataset (every class, every oracle)
  const chart = JSON.parse(scriptById(html, 'chart-data'));
  for (const ask of ['full_debt', 'to_B']) for (const g of chart.outcomes.groups[ask].incumbent) for (const r of g.rows) {
    const parts = ['cured_recall_alone', 'recall_then_sale', 'sold_without_recall', 'monotone_lock', 'armed_open'].reduce((a, k) => a + r[k], 0);
    assert.equal(parts, r.calls, `${g.label} ${r.label}`);
  }
});

test('E3 figure: the USDe range recomputes from e3_timeseries and equals E3-4; ΔSALR takeaways equal E4-9 and E3-3', () => {
  const d = ds('e3_timeseries');
  const ui = d.columns.indexOf('usde_twap');
  const u = (d.rows as any[][]).map((r) => r[ui]).filter((v) => v !== null) as number[];
  const lo = Math.min(...u) / u[0] - 1, hi = Math.max(...u) / u[0] - 1;
  const e34 = C.claims.find((c) => c.id === 'E3-4')!.numbers;
  assert.equal(fmtNum('spct', 3, lo), e34.lo.text);
  assert.equal(fmtNum('spct', 3, hi), e34.hi.text);
  assert.ok(figTake('e3ts').includes(e34.lo.text) && figTake('e3ts').includes(e34.hi.text));
  const dsalr = ds('delta_salr');
  const ix = Object.fromEntries((dsalr.columns as string[]).map((c, i) => [c, i]));
  const med = (ev: string): number => dsalr.rows.find((r: any[]) => r[ix.event] === ev && r[ix.leg] === 'master' && r[ix.rate_scenario] === 'MR-DESIGN-a-seed' && r[ix.ov] === 'ov0' && r[ix.ask] === 'full_debt')[ix.median_bps];
  assert.equal(fmtNum('bps', 0, med('EV-4')), C.claims.find((c) => c.id === 'E4-9')!.numbers.seed_med.text);
  assert.equal(fmtNum('bps', 0, med('EV-3')), C.claims.find((c) => c.id === 'E3-3')!.numbers.seed.text);
  assert.ok(figTake('dsalr').includes(fmtNum('bps', 0, med('EV-3'))) && figTake('dsalr').includes('can go negative'));
});

test('per $1M figure and RC figure carry the dataset values', () => {
  const s = ds('sold_per_1m');
  const ix = Object.fromEntries((s.columns as string[]).map((c, i) => [c, i]));
  const inc = s.rows.find((r: any[]) => r[ix.event] === 'EV-4' && String(r[ix.who]).startsWith('incumbent'));
  assert.ok(figTake('sold').includes(`<b>${fmtNum('usd', 0, inc[ix.sold_per_1m_debt])}</b>`));
  const chart = JSON.parse(scriptById(html, 'chart-data'));
  assert.equal(chart.sold.rows.length, s.rows.length);
  const rc = ds('rc_histogram');
  const ri = Object.fromEntries((rc.columns as string[]).map((c, i) => [c, i]));
  for (const ask of ['full_debt', 'to_B']) {
    const n = chart.rc.groups[ask].reduce((a: number, g: any) => a + g.rows.reduce((b: number, r: any) => b + r.rc1 + r.both + r.rc0 + r.none, 0), 0);
    // E1 has E = 0: its rows are written once (full_debt) and shown under both asks
    assert.equal(n, rc.rows.reduce((a: number, r: any[]) => a + (r[ri.ask] === ask || (String(r[ri.event]).startsWith('EV-1') && ask === 'to_B') ? r[ri.call_replays] : 0), 0), `rc ${ask}`);
  }
});

test('the estimator opens on a realistic E4 example that runs and cures', async () => {
  const { estimate, resolvePresets, withPreset } = await import('../estimator/estimator.js') as any;
  const presets = resolvePresets(JSON.parse(readFileSync(PRESETS_JSON, 'utf8')));
  const p = presets.find((q: any) => q.id === ESTIMATOR_DEFAULT_PRESET);
  assert.equal(p.event, 'EV-4');
  assert.equal(p.hypothetical, false);
  const { note, ...ex } = p.example;
  assert.ok(note);
  const out = estimate(withPreset(p, ex));
  assert.equal(out.membrane.summary.outcome, 'cured');
  assert.equal(out.codeBase, 'master 32056e97');
  // the form opens with the example's values
  assert.ok(html.includes(`id="est-collateral" type="number" inputmode="decimal" min="0" step="any" value="${ex.collateralUsd}"`));
  assert.ok(html.includes(`id="est-ltv" type="number" inputmode="decimal" min="0" max="1" step="any" value="${ex.ltv}"`));
  const chart = JSON.parse(scriptById(html, 'chart-data'));
  assert.equal(chart.estimatorDefault, ESTIMATOR_DEFAULT_PRESET);
});

test('§14 phrasing on the page', () => {
  const text = html.replace(/<script[\s\S]*?<\/script>/g, '').replace(/<[^>]+>/g, ' ');
  for (const m of text.matchAll(/cannot go negative/g)) assert.match(text.slice(Math.max(0, m.index! - 40), m.index!), /Never say/i, 'a sentence says the spread cannot go negative');
  assert.match(text, /can go negative/);
  assert.match(text, /no bond pays/i);
  assert.match(text, /de-lever/);
  assert.match(text, /rolled back/);
  assert.match(text, /not a borrow limit/);
  assert.match(text, /No DEX return leg/i);
  assert.match(text, /scenarios?, not (a )?probabilit/);
  assert.match(text, /master 32056e97/);
  assert.match(text, /Carry 236cdf97/);
  for (const m of text.matchAll(/93%/g)) assert.doesNotMatch(text.slice(m.index!, m.index! + 80), /is a borrow limit|borrow limit of/);
});

test('audit 4: the estimator panel labels every outcome, keeps its live region short, and wraps long tokens', async () => {
  const page = scriptById(html, 'page-js');
  // every outcome summarize() can return has a label in the page's OUTCOME map
  const est = readFileSync(ESTIMATOR_JS, 'utf8');
  const outcomes = [...new Set([...est.matchAll(/outcome = (?:[^;]*?\?\s*)?'([a-z_]+)'(?:\s*:\s*'([a-z_]+)')?/g)].flatMap((m) => [m[1], m[2]]).filter(Boolean))];
  for (const o of ['no_breach', 'no_call', 'cured', 'sold', 'full_close', 'locked', 'locked_recovered', 'armed_open', 'open']) {
    assert.ok(outcomes.includes(o), `estimator outcome ${o} (parsed ${outcomes.join(',')})`);
    assert.match(page, new RegExp(`\\b${o}: \\{ label:`), `OUTCOME map has ${o}`);
  }
  // the whole output is not a live region; a one-line summary is
  assert.doesNotMatch(html, /id="est-out"[^>]*aria-live/);
  assert.match(html, /id="est-live" aria-live="polite"/);
  // hypothetical presets are labelled once
  assert.doesNotMatch(html, /HYPOTHETICAL · [^<]*HYPOTHETICAL/);
  assert.doesNotMatch(page, /p\.hypothetical \? 'HYPOTHETICAL · '/);
  // the Transmuter select says why it changes nothing on one position
  assert.match(html, /id="est-tm-hint"[^>]*>The launch caps are k·P/);
  // long tokens (a vault id, a hash) cannot widen the page: the claim parts wrap anywhere
  const css = html.slice(html.indexOf('<style>'), html.indexOf('</style>'));
  for (const sel of ['.parts dd', '.kv dd']) assert.match(css, new RegExp(`${sel.replace('.', '\\.')} \\{[^}]*overflow-wrap: anywhere`), sel);
  assert.match(html, /venue_id <code>dv-metamorpho:1:0xbeefff209270748ddd194831b3fa287a5386f5bc<\/code>/);
  // the incumbent cost on the estimator panel is seized − repaid (gross of bad debt), never the netted borrowerLoss
  assert.doesNotMatch(page, /borrowerLossOracleUsd/);
});

// ---- Release 0.2.3: the recall ask (spec §8.2 "Recall sizing", OQ-18) ----------------------------------------------------
test('0.2.3: the Recall ask switch, its to-B variants (hidden at load, labeled not built) and the paired figure', () => {
  // the switch: one radio per ask, each with its label; full debt checked at load
  assert.deepEqual(ASKS.map((a) => a.id), ['full_debt', 'to_B']);
  assert.match(html, /<input type="radio" name="recall-ask" id="ask-full_debt" value="full_debt" checked><label for="ask-full_debt">Full debt <small>master today<\/small><\/label>/);
  assert.match(html, /<input type="radio" name="recall-ask" id="ask-to_B" value="to_B"><label for="ask-to_B">To B <small>owner direction, not built<\/small><\/label>/);
  // every to-B variant starts hidden, every full-debt variant visible; each to-B take names "not built"
  const body = html.replace(/<script[\s\S]*?<\/script>/g, '');
  const toB = [...body.matchAll(/<(\w+) class="[^"]*" data-ask="to_B"( hidden)?>/g)];
  const full = [...body.matchAll(/<(\w+) class="[^"]*" data-ask="full_debt"( hidden)?>/g)];
  assert.ok(toB.length >= 6 && full.length >= 6, `${toB.length} to-B and ${full.length} full-debt variants`);
  for (const m of toB) assert.equal(m[2], ' hidden', 'a to-B variant is visible at load');
  for (const m of full) assert.equal(m[2], undefined, 'a full-debt variant is hidden at load');
  assert.match(body, /<p class="askflag" data-ask="to_B" hidden>[^<]*not built/);
  for (const id of ['outcomes', 'rc', 'sold', 'e4ts', 'e3ts', 'dsalr']) {
    const t = figTake(id, 'to_B');
    assert.ok(t.startsWith('<p class="take" data-ask="to_B" hidden>'), `${id}: no to-B take`);
    assert.match(t, /not built/, `${id}: the to-B take is not labeled`);
  }
  // the chart data carries both asks
  const chart = JSON.parse(scriptById(html, 'chart-data'));
  for (const k of ['outcomes', 'rc']) for (const a of ['full_debt', 'to_B']) assert.ok(chart[k].groups[a], `${k} ${a}`);
  for (const a of ['full_debt', 'to_B']) { assert.ok(chart.dsalr[a].panels.length === 3); assert.ok(chart.e4.asks[a].length > 0); }
  // the paired figure: per slice, both asks, and the parts add up to P
  assert.match(html, /<figure class="fig wide" id="fig-recall-ask">/);
  for (const g of chart.recallAsk.groups) {
    assert.deepEqual(g.rows.map((r: any) => r.ask), ['full_debt', 'to_B']);
    for (const r of g.rows) assert.ok(Math.abs(r.parts.rec + r.parts.tm + r.parts.strand + r.parts.left - r.p) < 0.02, `${g.label} ${r.ask}: parts add up to P`);
  }
  const ra = C.claims.find((c) => c.id === 'RA-1')!.numbers;
  const ev4 = chart.recallAsk.groups[0].rows;
  assert.equal(ev4[1].cured, ra.cured_t.value);
  assert.ok(Math.abs(ev4[1].parts.left - ra.pl_t.value) < 0.01);
  // the recall-ask section and its claims are on the page, linked from the section bar
  assert.match(html, /<div class="sub" id="recall-ask">/);
  assert.match(html, /<a href="#recall-ask">Recall ask<\/a>/);
  for (const id of ['RA-1', 'RA-2', 'RA-3', 'RA-4', 'RA-5']) assert.ok(html.includes(`<article class="claim" id="${id}">`), id);
});

test('0.2.3: the estimator\'s ask control runs all three asks, and the release is named as not yet committed', async () => {
  for (const [v, l] of [['full_debt', 'Full debt: master 32056e97 today'], ['to_B', 'To B: owner direction 2026-10-05, not built'], ['to_cure', 'To cure: lower bound, not built']]) {
    assert.ok(html.includes(`<option value="${v}">${l}</option>`), v);
  }
  assert.match(html, /<label for="est-ask">Recall ask \(Step 1\.5\)<\/label>/);
  const page = scriptById(html, 'page-js');
  assert.match(page, /askSizing: F\.ask \? F\.ask\.value : 'full_debt'/);
  assert.match(page, /fullDebtAsk: 'Master\\'s full-debt ask instead \(today\)'/);
  // the default example under each ask: to B cures and lands at about B, and its counterfactual is the full-debt ask
  const { estimate, resolvePresets, withPreset } = await import('../estimator/estimator.js') as any;
  const p = resolvePresets(JSON.parse(readFileSync(PRESETS_JSON, 'utf8'))).find((q: any) => q.id === ESTIMATOR_DEFAULT_PRESET);
  const { note, ...ex } = p.example;
  assert.ok(note);
  const tb = estimate(withPreset(p, { ...ex, askSizing: 'to_B' }));
  assert.equal(tb.input.askSizing, 'to_B');
  assert.match(tb.codeBase, /not built/);
  assert.ok(tb.counterfactuals.fullDebtAsk, 'the to-B run carries the full-debt counterfactual');
  // release 0.2.3 is not committed yet: the page says what it was built on instead of naming a commit
  if (RELEASE_COMMITS[inputs.version] === null) {
    assert.ok(html.includes(`not committed yet (built on ${RELEASE_BASE[inputs.version]}`));
    assert.ok(html.includes(`(built on ${RELEASE_BASE[inputs.version]})`));
  }
});

test('audit 5: the E4 series is the recall committed (E + Transmuter fee), not the ask; the estimator\'s landing label reads what was delivered', async () => {
  // a rolled-back to-B call commits $0, so the series cannot be labelled as the ask
  assert.ok(html.includes('Largest recall committed (E + Transmuter fee)') && html.includes('Summed recall committed (E + Transmuter fee)'));
  assert.ok(!html.includes('>Largest ask<') && !html.includes('>Summed ask<'), 'the old "ask" headers are gone');
  const page = scriptById(html, 'page-js');
  assert.match(page, /recall committed in each tick, E \+ Transmuter fee/);
  assert.doesNotMatch(page, /summed 1x recall ask in each tick/);
  assert.match(page, /stat\('Landing LTV', ltv\(m\.landingLtv\), RE\.landingLabel\(res\)\)/);
  assert.doesNotMatch(page, /'restored to about B \(to-B ask, not built\)' :/, 'no fixed label by ask');
  assert.match(ESTIMATOR_EXPOSE, /\blandingLabel\b/);
  const ds = JSON.parse(readFileSync(join(PKG_DIR, 'site', 'data', 'e4_timeseries.json'), 'utf8'));
  assert.match(ds.description, /committed amounts, not the asks/);
  // a to-B call that rolled back shows $0 in the series (the case the label must not call an ask)
  assert.ok((ds.extra.recall_asks_to_b.rows as number[][]).some((r) => r[1] > 0 && r[3] === 0), 'a to-B tick whose recall rolled back commits $0');
  // the stress preset whose vault strands DV CDT: the label names the shortfall under both asks
  const { estimate, resolvePresets, withPreset, landingLabel } = await import('../estimator/estimator.js') as any;
  const p = resolvePresets(JSON.parse(readFileSync(PRESETS_JSON, 'utf8'))).find((q: any) => q.id === 'E3-stress-frozen-3pct');
  const { note: _n, ...ex } = p.example;
  for (const askSizing of ['to_B', 'full_debt']) {
    const lab = landingLabel(estimate(withPreset(p, { ...ex, askSizing })));
    assert.match(lab, /^above B: the vault delivered \$21,780 of the \$[\d,]+ (to-B|full-debt) ask \(DV CDT stranded \(B7\)/, askSizing);
    assert.doesNotMatch(lab, /restored to about B|de-levered/);
  }
});
