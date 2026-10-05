// The historical-coverage conclusions (CONCLUSIONS.md, site/data/*.json, written by site/conclusions.ts):
//   1. the script runs and rebuilds every committed file byte for byte from committed tables (no RPC);
//   2. CONCLUSIONS.md is the rendering of site/data/conclusions.json;
//   3. every claim carries the owner's five parts (claim / how-why / evidence / what would refute it / scope), a filter and
//      a code base, and every recorded number re-formats from its value to the text the page quotes;
//   4. every dollar, percent, bps, multiple and "N of M" count quoted in CONCLUSIONS.md is a recorded number of the JSON
//      (parse and compare), with negative controls that a changed number is caught;
//   5. key numbers recompute independently from the raw tables (not through the script's helpers);
//   6. the story drafts meet the spec §11 One-sentence form and point at near_miss cells; the chart datasets are well formed
//      and under 2 MB;
//   7. (release 0.2.3) the recall-ask claims recompute from the raw rows (each recall_to_B row paired with its baseline twin
//      by a plain split, not through the script's helpers), every to-B figure is labeled as the owner's direction, not built,
//      and the 0.2.2 counts read baseline rows only.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createReadStream, readFileSync, readdirSync, statSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { createGunzip } from 'node:zlib';
import { join } from 'node:path';
import {
  buildConclusions, renderMarkdown, fmtNum, numericTokens, CLAIM_PARTS, SITE_DATA_DIR, CONCLUSIONS_MD, DATA_DIR, MASTER, CARRY,
} from '../site/conclusions.ts';
import type { Conclusions, NumRec } from '../site/conclusions.ts';
import { loadChainTable } from '../src/sources/chain.ts';
import { parseCsv } from '../src/sources/oct10.ts';
import { generatedMissing } from './_generated.ts';

// buildConclusions reads the generated tables (data/replays.csv.gz, hypotheses.csv.gz); a fresh clone runs npm run build first.
const GENERATED = generatedMissing();
const built = (GENERATED ? null : await buildConclusions()) as Awaited<ReturnType<typeof buildConclusions>>;
const dtest = (GENERATED ? (name: string) => test(name, { skip: GENERATED }) : test) as typeof test;
const committedText = readFileSync(join(SITE_DATA_DIR, 'conclusions.json'), 'utf8');
const committed = JSON.parse(committedText) as Conclusions;
const md = readFileSync(CONCLUSIONS_MD, 'utf8');

/** Every recorded number text of the page (claims, stories, page prose, constants). */
function recordedTexts(j: Conclusions): Set<string> {
  const out = new Set<string>();
  const add = (nums: Record<string, NumRec>): void => { for (const n of Object.values(nums)) out.add(n.text); };
  for (const c of j.claims) add(c.numbers);
  for (const s of j.stories.items) add(s.numbers);
  add(j.page_numbers);
  add(j.constants);
  return out;
}

/** Numbers quoted in a markdown text that must be recorded values: $, %, bps, × and "N of M" counts (code spans excluded). */
export function quotedTokens(text: string): string[] {
  const plain = text.replace(/`[^`]*`/g, ' ');
  const toks: string[] = [];
  for (const re of [/−?\$\d+(?:,\d{3})*(?:\.\d+)?[KMB]?/g, /(?<![\d.,])[+−]?\d+(?:,\d{3})*(?:\.\d+)?%/g, /(?<![\d.,])[+−]?\d+(?:,\d{3})*(?:\.\d+)? bps/g, /(?<![\d.,])\d+(?:,\d{3})*(?:\.\d+)?×/g]) {
    for (const m of plain.matchAll(re)) toks.push(m[0]);
  }
  for (const m of plain.matchAll(/(?<![\w.$,])(\d+(?:,\d{3})*) of (?:the )?(\d+(?:,\d{3})*)(?![\d%$]|\.\d)/g)) toks.push(m[1]!, m[2]!);
  return toks;
}
function unrecorded(text: string, j: Conclusions): string[] {
  const rec = recordedTexts(j);
  return [...new Set(quotedTokens(text).filter((t) => !rec.has(t) && !rec.has(t.replace(/^[+]/, ''))))];
}

dtest('the script rebuilds site/data/*.json and CONCLUSIONS.md byte for byte from the committed tables', () => {
  const want = [...built.files.keys()].map((p) => p.split('/').pop()).sort();
  const have = readdirSync(SITE_DATA_DIR).filter((f) => f.endsWith('.json')).sort();
  assert.deepEqual(have, want.filter((f) => f !== 'CONCLUSIONS.md'), 'site/data holds exactly the files the script writes');
  for (const [path, text] of built.files) assert.equal(readFileSync(path, 'utf8'), text, `${path} is not current: run site/conclusions.ts`);
});

test('CONCLUSIONS.md is the rendering of site/data/conclusions.json', () => {
  assert.equal(renderMarkdown(committed), md);
});

dtest('every claim states claim, how and why, evidence, refutation and scope, with a filter and a code base', () => {
  assert.ok(committed.claims.length >= 20);
  const ids = new Set(committed.claims.map((c) => c.id));
  assert.equal(ids.size, committed.claims.length, 'claim ids are unique');
  for (const c of committed.claims) {
    for (const p of CLAIM_PARTS) assert.ok(typeof c[p] === 'string' && c[p].length >= 40, `${c.id}: part ${p}`);
    assert.ok(c.filters.length > 0 && c.filters.every((f) => f.table && f.filter), `${c.id}: filters`);
    assert.ok(/32056e97/.test(c.code_base) || /observed on chain/.test(c.code_base), `${c.id}: code base`);
    // how and why names a mechanism: a contract or package file:line, or a spec section
    assert.ok(/\.sol:\d|\.ts:\d|spec §|e3-mechanism\.md/.test(c.how_why), `${c.id}: how and why cites a rule`);
    const page = renderMarkdown(committed);
    assert.ok(page.includes(`### ${c.id}. ${c.title}`), `${c.id} is rendered`);
  }
  for (const sec of ['tested', 'e4', 'e3', 'e1', 'recall_ask', 'e3_limits', 'gaps']) assert.ok(committed.sections.some((s) => s.id === sec), `section ${sec}`);
  for (const h of ['## What we tested', '## What we found: E4', '## What we found: E3', '## What we found: E1', '## The recall ask: full debt (master today) against to B (owner direction, not built)',
    '## What E3 does and does not show', '## Where Membrane loses or is untested', '## What would change the conclusion', '## Candidate one-sentence stories']) assert.ok(md.includes(h), h);
});

test('every recorded number re-formats from its value to its text, and appears where it is recorded', () => {
  const check = (scope: string, nums: Record<string, NumRec>, text: string): void => {
    for (const [k, n] of Object.entries(nums)) {
      assert.equal(fmtNum(n.fmt, n.d, n.value), n.text, `${scope}.${k}`);
      assert.ok(n.source.length > 0, `${scope}.${k} has a source`);
      assert.ok(text.includes(n.text), `${scope}.${k} (${n.text}) is quoted in its own text`);
    }
  };
  for (const c of committed.claims) check(c.id, c.numbers, [c.title, ...CLAIM_PARTS.map((p) => c[p])].join(' '));
  for (const s of committed.stories.items) check(s.id, s.numbers, [s.sentence, s.mechanism, s.evidence, s.beside, s.to_b ? `${s.to_b.number_text} ${s.to_b.text}` : ''].join(' '));
  check('page', committed.page_numbers, JSON.stringify(committed.sections) + JSON.stringify(committed.stories.intro));
  for (const [k, n] of Object.entries(committed.constants)) assert.equal(fmtNum(n.fmt, n.d, n.value), n.text, `constants.${k}`);
});

test('every $, %, bps, × and "N of M" number quoted in CONCLUSIONS.md is a recorded number of conclusions.json', () => {
  const toks = quotedTokens(md);
  assert.ok(toks.length > 300, `parsed ${toks.length} numbers`);
  assert.deepEqual(unrecorded(md, committed), []);
});

test('negative controls: a changed number, a dropped part or a dangling value is caught', () => {
  const claim = committed.claims.find((c) => c.id === 'E4-1')!;
  const inc = claim.numbers.incentive!.text;
  assert.ok(md.includes(inc));
  const changed = md.replace(inc, '$945.9K');
  assert.deepEqual(unrecorded(changed, committed), ['$945.9K']);
  const changedPct = md.replace('a median 24.4% of each', 'a median 25.4% of each');
  assert.notEqual(changedPct, md);
  assert.ok(unrecorded(changedPct, committed).includes('25.4%'));
  // a JSON value that no longer formats to its text
  const bad = structuredClone(committed);
  bad.claims[0]!.numbers.repaid!.value += 1e6;
  const n = bad.claims[0]!.numbers.repaid!;
  assert.notEqual(fmtNum(n.fmt, n.d, n.value), n.text);
  // a claim without its refutation renders differently, so the byte-for-byte test would fail
  const noRefute = structuredClone(committed);
  noRefute.claims[0]!.refute = '';
  assert.notEqual(renderMarkdown(noRefute), md);
});

dtest('independent recomputation from the raw tables (not through the script\'s helpers)', async () => {
  // E4-1: the Morpho Liquidate logs
  const liq = loadChainTable('e4', 'liquidations');
  const e41 = committed.claims.find((c) => c.id === 'E4-1')!.numbers;
  assert.equal(e41.logs!.value, liq.length);
  assert.ok(Math.abs(e41.incentive!.value - liq.reduce((a, l) => a + l.incentive_usd, 0)) < 1e-6);
  assert.ok(Math.abs(e41.repaid!.value - liq.reduce((a, l) => a + l.repaid_usd, 0)) < 1e-6);
  for (const l of liq) assert.ok(Math.abs(l.seized_value_usd / l.repaid_usd - 1 / (0.3 * 0.915 + 0.7)) < 1e-6, 'seized / repaid = LIF');
  assert.equal(new Set(liq.map((l) => `${l.market}:${l.borrower_hash}`)).size, e41.pairs!.value);

  // E4-2, E4-3, G-3: stream the replays with a plain split, no helper from the script
  const rl = createInterface({ input: createReadStream(join(DATA_DIR, 'replays.csv.gz')).pipe(createGunzip({ chunkSize: 1 << 20 })), crlfDelay: Infinity });
  let ix: Record<string, number> | null = null;
  let calls = 0; let cured = 0; let sold = 0; let ratioDev = 0; let feas = 0; let above = 0; let e3Rows = 0; let e3Calls = 0;
  for await (const line of rl) {
    if (!ix) { ix = Object.fromEntries(parseCsv(line)[0]!.map((h, i) => [h, i])); continue; }
    const f = line.split(',');
    const g = (k: string): string => f[ix![k]!]!;
    if (g('protocol') !== 'membrane' || g('event_id') === 'EV-1') continue;
    // release 0.2.3: the recall-ask policies are counted apart (0.2.2 counts read baseline and the 0.2.2 counterfactuals)
    if (g('policy_scenario') === 'recall_to_B' || g('policy_scenario') === 'recall_to_cure') continue;
    if (g('infeasible') === 'false' && g('bound') !== 'worst' && g('m_value') !== '') { feas++; if (Number(g('ltv')) > Number(g('m_value')) - 0.03 + 1e-12) above++; }
    if (g('event_id') === 'EV-3' && g('infeasible') === 'false') { e3Rows++; if (g('n_calls') !== '0') e3Calls++; }
    if (g('event_id') !== 'EV-4' || g('oracle_id') !== 'incumbent' || g('return_leg') !== 'master' || g('policy_scenario') !== 'baseline' || g('rate_scenario') !== 'MR-CODE' ||
      g('size_line') !== '1x' || g('fill_rule') !== 'back' || g('tm_scenario') !== 'TM-unbound' || g('bound') === 'worst' || g('infeasible') === 'true' || g('n_calls') === '0') continue;
    calls++;
    if (g('cured') === 'true') cured++;
    if (Number(g('exposed_usd')) > 0) sold++;
    ratioDev = Math.max(ratioDev, Math.abs((Number(g('recalled_usd')) + Number(g('transmuter_fee_usd'))) / Number(g('size_usd')) - 0.95));
  }
  const e42 = committed.claims.find((c) => c.id === 'E4-2')!.numbers;
  assert.equal(e42.calls!.value, calls);
  assert.equal(cured, calls);
  assert.equal(sold, 0);
  assert.ok(ratioDev < 1e-9, `converted share deviates from 0.95 by ${ratioDev}`);
  const g3 = committed.claims.find((c) => c.id === 'G-3')!.numbers;
  assert.equal(g3.rows!.value, feas);
  assert.equal(g3.above!.value, above);
  const e32 = committed.claims.find((c) => c.id === 'E3-2')!.numbers;
  assert.equal(e32.feasible!.value, e3Rows);
  assert.equal(e32.rows_c!.value, e3Calls);

  // E4-4: the bbqUSDC walk minimum from the chain table the venue_state rows come from
  const walk = loadChainTable('e4', 'metamorpho_largest_state').filter((r) => r.vault === '0xbeefff209270748ddd194831b3fa287a5386f5bc');
  const e44 = committed.claims.find((c) => c.id === 'E4-4')!.numbers;
  assert.ok(Math.abs(e44.w_min!.value - Math.min(...walk.map((r) => r.available_liq))) < 0.01, 'walk minimum (venue_state is written at 12 significant digits)');

  // E1-4: the AAVE/USDC lock account goes underwater on Aave's own price at its later call
  const aave = loadChainTable('e1', 'aave_liquidations').filter((l) => l.user_hash.startsWith('a557bb7df33b')).sort((a, b) => a.block - b.block || a.log_index - b.log_index);
  const l0 = aave[0]!.pre_total_debt_base / aave[0]!.pre_total_collateral_base;
  const lMax = Math.max(...aave.map((l) => l0 * (Number(aave[0]!.coll_price_pre_raw) / Number(l.coll_price_pre_raw))));
  assert.ok(lMax > 1, 'the held AAVE/USDC position reaches L ≥ 1 on Aave\'s own prices');
  assert.ok(Math.abs(committed.claims.find((c) => c.id === 'E1-4')!.numbers.big_aave!.value - lMax) < 1e-9);

  // E3-3 and E4-9 agree with the release's own SALR tables (data/RESULTS.md)
  const results = readFileSync(join(DATA_DIR, 'RESULTS.md'), 'utf8');
  const e33 = committed.claims.find((c) => c.id === 'E3-3')!.numbers.seed!.text;
  assert.ok(results.includes(`Under MR-DESIGN-a-seed (ov0, master, Aave Core USDC venue) the median ΔSALR is ${e33}`), `RESULTS.md quotes ${e33}`);
  const e49 = committed.claims.find((c) => c.id === 'E4-9')!.numbers;
  assert.ok(results.includes(`| master | MR-CODE | n/a | 3681 | −24 bps | ${e49.code_med!.text} |`), 'E4 MR-CODE median ΔSALR matches RESULTS.md');
});

dtest('the story drafts meet the One-sentence form and point at near_miss cells of the hypotheses table', async () => {
  const items = committed.stories.items;
  assert.equal(items.length, 6);
  const want = new Map(items.map((s) => [s.hyp_id, s]));
  const rl = createInterface({ input: createReadStream(join(DATA_DIR, 'hypotheses.csv.gz')).pipe(createGunzip()), crlfDelay: Infinity });
  let head: string[] | null = null;
  const found = new Map<string, { verdict: string; cell_key: string }>();
  for await (const line of rl) {
    if (!head) { head = parseCsv(line)[0]!; continue; }
    const id = line.slice(0, line.indexOf(','));
    if (!want.has(id)) continue;
    const f = parseCsv(line)[0]!;
    found.set(id, { verdict: f[head.indexOf('verdict')]!, cell_key: f[head.indexOf('cell_key')]! });
  }
  for (const s of items) {
    assert.ok(s.words <= 25 && s.sentence.trim().split(/\s+/).length === s.words, `${s.id}: ${s.words} words`);
    assert.deepEqual(numericTokens(s.sentence), [s.number_text], `${s.id}: exactly one number`);
    const h = found.get(s.hyp_id);
    assert.ok(h, `${s.id}: ${s.hyp_id} is in hypotheses`);
    assert.equal(h!.verdict, 'near_miss');
    assert.equal(h!.cell_key, s.cell_key);
    for (const q of ['32056e97', 'scenario, not a probability']) assert.ok(s.beside.includes(q), `${s.id}: beside names ${q}`);
    assert.ok(/X median \$/.test(s.beside) && /fees from collateral/.test(s.beside), `${s.id}: exposed slice and fees beside it`);
    // 0.2.3: every full-debt draft is re-checked on its recall_to_B twin; a to-B draft says it is not built
    if (s.ask === 'full_debt') {
      assert.ok(s.to_b && /^c-[0-9a-f]{20}$/.test(s.to_b.tested_cell_key) && s.to_b.hyp_id.includes(':rung7:'), `${s.id}: to-B twin`);
      assert.ok(md.includes(`${s.to_b!.holds ? 'Holds' : 'Does not hold as written'}; its number under that ask: ${s.to_b!.number_text}.`), `${s.id}: to-B line rendered`);
    } else {
      assert.equal(s.to_b, null);
      assert.match(s.sentence, /\(not built\)/);
      assert.match(s.beside, /owner's direction of 2026-10-05 \(OQ-18\), not built/);
    }
  }
  // the to-B re-check: S1 and S2 fail as written (one small position's cure-lane revert), S3 holds with a different number
  const st = (id: string) => items.find((x) => x.id === id)!;
  assert.equal(st('S1').to_b!.holds, false);
  assert.equal(st('S2').to_b!.holds, false);
  assert.equal(st('S3').to_b!.holds, true);
  assert.notEqual(st('S3').to_b!.number_text, st('S3').number_text);
  for (const id of ['S4', 'S5']) { assert.equal(st(id).to_b!.holds, true); assert.equal(st(id).to_b!.number_text, st(id).number_text); }
  assert.ok(md.includes('drafts for the owner to sign or reject'));
});

dtest('chart datasets: title, units, source filter and code base; rows match columns; outcome classes add up; under 2 MB', () => {
  let bytes = 0;
  for (const d of built.datasets) {
    const path = join(SITE_DATA_DIR, `${d.id}.json`);
    bytes += statSync(path).size;
    assert.ok(d.title && d.description && d.code_base && Object.keys(d.units).length > 0 && d.source_filter.length > 0, d.id);
    for (const r of d.rows) assert.equal(r.length, d.columns.length, `${d.id} row width`);
  }
  bytes += statSync(join(SITE_DATA_DIR, 'conclusions.json')).size;
  assert.ok(bytes < 2 * 1024 * 1024, `site/data is ${bytes} bytes`);
  const o = built.datasets.find((d) => d.id === 'outcomes')!;
  const col = (n: string): number => o.columns.indexOf(n);
  for (const r of o.rows) {
    const parts = ['never_breached', 'cured_recall_alone', 'recall_then_sale', 'sold_without_recall', 'monotone_lock', 'armed_open'].reduce((a, n) => a + (r[col(n)] as number), 0);
    assert.equal(parts, r[col('replays')], `outcome classes add up: ${r.slice(0, 7).join(' ')}`);
  }
  for (const id of ['outcomes', 'rc_histogram', 'sold_per_1m', 'e4_timeseries', 'e3_timeseries', 'e1_timeseries', 'delta_salr', 'recall_ask']) assert.ok(built.datasets.some((d) => d.id === id), id);
  const rc = built.datasets.find((d) => d.id === 'rc_histogram')!;
  const rcBins = ['rc_0', 'rc_0_25', 'rc_25_50', 'rc_50_75', 'rc_75_100', 'rc_1', 'no_rc'].map((b) => rc.columns.indexOf(b));
  for (const r of rc.rows) assert.equal(rcBins.reduce((a, i) => a + (r[i] as number), 0), r[rc.columns.indexOf('call_replays')], `rc bins add up: ${r[0]} ${r[1]} ${r[r.length - 1]}`);
  for (const d of ['outcomes', 'rc_histogram', 'sold_per_1m', 'delta_salr', 'recall_ask']) assert.ok(built.datasets.find((x) => x.id === d)!.columns.includes('ask'), `${d} has an ask column`);
});

dtest('spec §14 constraints are stated on the page', () => {
  for (const q of [`master \`${MASTER}\``, `Carry \`${CARRY}\``, 'de-levered, not restored', 'mid-window partial recall is rolled back', 'not a borrow limit', 'planned change that is not built',
    'Never say the spread cannot go negative', 'no bond pays', 'No DEX return leg', 'scenarios, not probabilities', '1–5% on the recall conversion', 'CuratorVault`, its DeploymentVault']) {
    assert.ok(md.includes(q), q);
  }
  assert.ok(!/spread cannot go negative(?!;)/.test(md.replace('Never say the spread cannot go negative', '')), 'the page never asserts the spread cannot go negative');
});

// ---- Fourth audit (2026-10-05): each assertion fails on the 0.2.2 page text it corrects ------------------------------
test('audit 4: E1 conclusions are conditional where the evidence is, and prices are the rounds in force at each block', () => {
  const c = (id: string) => committed.claims.find((x) => x.id === id)!;
  // E1-3: the lock bucket is not established, so neither the gap nor "four rules explain it" is stated as a result
  assert.doesNotMatch(c('E1-3').title, /explain the gap/);
  assert.match(c('E1-3').claim, /are not established/);
  assert.match(c('E1-3').claim, /The established part is the other buckets/);
  assert.match(c('E1-3').claim, /it sells on 1,547 accounts, the census on 1,617/);
  assert.match(c('E1-3').how_why, /121 carry less than \$2,000 of debt.*4 of them also start at LTV ≥ 1.*14 more start at LTV ≥ 1.*10 are neither/);
  assert.match(c('E1-3').how_why, /34 of the 40 accounts above their line/);
  // E1-4: independent recomputation for the two accounts the audit named, from the chain tables alone
  const rounds = loadChainTable('e1', 'chainlink_rounds');
  const liq = loadChainTable('e1', 'aave_liquidations');
  const inForceMax = (prefix: string, feed: string): number => {
    const rows = liq.filter((l) => l.user_hash.startsWith(prefix)).sort((a, b) => a.block - b.block || a.log_index - b.log_index);
    const f = rows[0]!;
    const l0 = f.pre_total_debt_base / f.pre_total_collateral_base; const p0 = Number(f.coll_price_pre_raw) / 1e8;
    const rs = rounds.filter((r) => r.feed === feed && (r.kind === 'round' || r.kind === 'seed')).sort((a, b) => a.block - b.block || a.log_index - b.log_index);
    const last = new Map<number, number>(); for (const r of rs) last.set(r.block, r.answer);
    const blocks = [...last.keys()];
    const prior = blocks.filter((b) => b < f.block).pop()!;
    const px = [last.get(prior)!, ...blocks.filter((b) => b >= f.block && b <= 23_552_870).map((b) => last.get(b)!)];
    return Math.max(...px.map((p) => (l0 * p0) / p));
  };
  assert.ok(inForceMax('a557bb7df33b', 'AAVE / USD') > 1, 'the AAVE/USDC account reaches L ≥ 1 on a round in force');
  assert.ok(inForceMax('d9248e040648', 'UNI / USD') < 1, 'the UNI account d9248e04 reaches L ≥ 1 only on a round replaced inside its block');
  assert.equal(c('E1-4').numbers.hit!.value, 3);
  assert.ok(Math.abs(c('E1-4').numbers.big_lmax!.value - inForceMax('a557bb7df33b', 'AAVE / USD')) < 1e-9);
  assert.doesNotMatch(c('E1-4').how_why, /1\.409|\$87\.00/);
  assert.doesNotMatch(c('E1-1').how_why, /Binance/);
  assert.match(c('E1-2').scope, /Ruling E/);
  const e1g = committed.sections.find((s) => s.id === 'e1')!.table!.rows;
  assert.match(e1g[0]![5]!, /\$205\.1K seized/);
  assert.match(e1g[1]![4]!, /none on the 3 still armed/);
});

dtest('audit 4: E4 claims state the mechanism the rows show, with the worst side and the dollars beside each headline', async () => {
  const c = (id: string) => committed.claims.find((x) => x.id === id)!;
  // E4-1: the lag from the first block with HF (before interest) < 1 to the first Liquidate, recomputed from the raw tables
  const liq = loadChainTable('e4', 'liquidations');
  const first = new Map<string, { block: number; borrower: string; market: string }>();
  for (const l of [...liq].sort((a, b) => a.block - b.block || a.log_index - b.log_index)) { const k = `${l.market}:${l.borrower_hash}`; if (!first.has(k)) first.set(k, { block: l.block, borrower: l.borrower_hash, market: l.market }); }
  assert.match(c('E4-1').evidence, /11 of the 20 were liquidated in the block their HF first fell below 1, the other 9 within 1–7 blocks/);
  assert.match(c('E4-1').evidence, /with 2 inversions/);
  assert.doesNotMatch(c('E4-1').evidence, /taken in order of their starting HF/);
  assert.equal(c('E4-1').numbers.lag0!.value + c('E4-1').numbers.lag_late!.value, first.size);
  // E4-2: the M = 0.40 line is named, not folded into "every same-buffer line"
  assert.match(c('E4-2').claim, /every same-buffer line at M ≥ 0\.86 \(11 of 20 at M = 0\.40\)/);
  assert.match(c('E4-2').scope, /Ruling E/);
  // E4-5 / E4-6: master-only Transmuter median; the per-row stipend bound, not $771, is the refutation; the arithmetic
  assert.match(c('E4-5').evidence, /master Transmuter fee median \$8\.77/);
  assert.doesNotMatch(c('E4-5').refute + c('E4-6').refute, /\$771/);
  assert.match(c('E4-5').how_why, /needed a fall of 1\.14% of that 2\.79%/);
  assert.match(c('E4-6').evidence, /predicts a revert for 0 of the 2,520 worst-side buffer-only cures/);
  // E4-7: the held-walk cures and their worst-side twins
  assert.match(c('E4-7').claim, /2,861 of those 4,152 cures/);
  assert.match(c('E4-7').claim, /2,545 of 2,861 cure, 103 sell X = \$155\.4K and 213 revert/);
  // E4-9 and E3-3: X and the fees in dollars beside the spread headline (spec §14)
  assert.match(c('E4-9').claim, /Beside it \(spec §14\): over the same 3,681 replays X = \$0 .*\$322\.4K .*\$565\.8K/);
  assert.match(c('E4-9').evidence, /their own counterparts' median SALR under the same scenario is −139 bps/);
  assert.match(c('E3-3').claim, /X = \$0 .*\$11,089\.23 .*\$39,466\.61/);
  assert.match(c('E3-3').claim, /−131 bps per loop .* −120 bps weighted by replay/);
  // E3-2: per-member fees and the filter that reproduces the denominator
  assert.match(c('E3-2').claim, /the PT member \$10,545\.90 \+ \$37,549\.01/);
  assert.match(c('E3-2').claim, /the sUSDe member \$543\.33 \+ \$1,917\.60 under back/);
  assert.ok(c('E3-2').filters.some((f) => f.filter === 'event_id = EV-3, protocol = membrane, infeasible = false (every scenario)'));
  // E3-1: the offline-checkable part of "no LiquidationCall hit a loop"
  assert.match(c('E3-1').evidence, /the 86 of the 212 that touch Core USDC are rows of data\/chain\/e3\/flows/);
  assert.match(c('E3-1').refute, /data\/chain\/e3\/flows/);
  assert.doesNotMatch(c('G-3').refute, /borrow_limit_at_B does/);
  // at a glance: the worst side is bound = worst everywhere, and summed costs are labeled as alternative scenarios
  const e4g = committed.sections.find((s) => s.id === 'e4')!.table!.rows;
  assert.match(e4g[2]![2]!, /^2,759 call-replays$/);
  assert.match(e4g[1]![6]!, /alternative scenarios.*not comparable to the incumbent total/);
  // stories: subjects match their cells, no frozen-pool claim, the refutations are refutations
  const st = (id: string) => committed.stories.items.find((x) => x.id === id)!;
  assert.match(st('S2').sentence, /this cluster's liquidated loops' equity/);
  assert.match(st('S4').sentence, /this cluster's Membrane sUSDe counterparts/);
  assert.doesNotMatch(st('S5').sentence, /frozen/);
  assert.match(st('S5').beside, /Aave also paid \$186,713\.87/);
  assert.doesNotMatch(st('S1').refute, /frozen/);
  assert.match(committed.constraints14.join(' '), /Ruling E/);
});

// ---- Release 0.2.3: the recall ask (spec §8.2 "Recall sizing", OQ-18) ----------------------------------------------------
/** Every sentence-bearing text of the page that names the to-B ask must also say it is not built (spec §14). */
function toBUnlabeled(j: Conclusions): string[] {
  const texts: [string, string][] = [];
  for (const c of j.claims) for (const p of [...CLAIM_PARTS, 'title'] as const) texts.push([`${c.id}.${p}`, c[p]]);
  // a story's to-B line is rendered under the label "Under the to-B ask (the owner's direction of 2026-10-05, OQ-18; not built)" (checked below)
  for (const s of j.stories.items) texts.push([`${s.id}.sentence`, s.sentence], [`${s.id}.beside`, s.beside]);
  for (const sec of j.sections) { sec.paragraphs.forEach((p, i) => texts.push([`${sec.id}.p${i}`, p])); for (const r of sec.table?.rows ?? []) texts.push([`${sec.id}.row`, r[0]!]); }
  texts.push(...j.constraints14.map((c, i): [string, string] => [`constraints14.${i}`, c]));
  const bad: string[] = [];
  for (const [where, t] of texts) {
    if (!/to-B ask|recall_to_B|owner's planned recall ask/.test(t)) continue;
    // a claim names "not built" in its own text, or (its title and parts) in the claim's scope / code base
    const owner = j.claims.find((c) => where.startsWith(`${c.id}.`));
    const ok = /not built/.test(t) || (owner && /not built/.test(owner.code_base + owner.scope + owner.claim));
    if (!ok) bad.push(where);
  }
  return bad;
}

dtest('0.2.3: every to-B figure is labeled the owner\'s direction, not built; OQ-18 (a) and (b) stay open', () => {
  assert.deepEqual(toBUnlabeled(committed), []);
  for (const id of ['RA-1', 'RA-2', 'RA-3', 'RA-4']) {
    const c = committed.claims.find((x) => x.id === id)!;
    assert.match(c.code_base, /owner's direction of 2026-10-05 \(OQ-18\), not built/);
    assert.match(c.scope, /OQ-18 \(a\).*and \(b\).*are open and are not ruled here/);
    assert.match(c.how_why + c.scope, /\.sol:\d/);
  }
  assert.match(committed.constraints14.join(' '), /quoted only from recall_to_B rows/);
  const label = '- **Under the to-B ask (the owner\'s direction of 2026-10-05, OQ-18; not built).**';
  assert.equal(md.split(label).length - 1, committed.stories.items.filter((s) => s.to_b).length, 'every to-B story line carries the label');
  // negative control: drop "not built" from a to-B claim and the check finds it
  const bad = structuredClone(committed);
  const ra1 = bad.claims.find((x) => x.id === 'RA-1')!;
  ra1.claim = ra1.claim.replaceAll('not built', 'planned'); ra1.code_base = 'master `32056e97`'; ra1.scope = ra1.scope.replaceAll('not built', 'planned');
  assert.ok(toBUnlabeled(bad).some((w) => w.startsWith('RA-1.')));
});

dtest('0.2.3: the recall-ask claims recompute from the raw rows (each recall_to_B row paired with its baseline twin)', async () => {
  const rl = createInterface({ input: createReadStream(join(DATA_DIR, 'replays.csv.gz')).pipe(createGunzip({ chunkSize: 1 << 20 })), crlfDelay: Infinity });
  let ix: Record<string, number> | null = null;
  const dims = ['mechanism', 'return_leg', 'event_id', 'cluster_id', 'collateral', 'venue_id', 'curator_vault_id', 'ltv', 'ltv_map', 'size_line', 'serve_rank', 'size_usd',
    'window_class', 'm_used', 'm_value', 'oracle_id', 'rate_scenario', 'stress_scenario', 'bond_scenario', 'ov_scenario', 'tm_scenario', 'borrower_policy', 'fill_rule', 'k_first_s', 'k_exp_s', 'bound'];
  type Row = { cured: boolean; rec: number; tm: number; x: number; fees: number; size: number; stranded: number; land: number | null; n: number };
  const base = new Map<string, Row>(); const toB = new Map<string, Row>();
  for await (const line of rl) {
    if (!ix) { ix = Object.fromEntries(parseCsv(line)[0]!.map((h, i) => [h, i])); continue; }
    const f = line.split(',');
    const g = (k: string): string => f[ix![k]!]!;
    if (g('protocol') !== 'membrane' || g('event_id') !== 'EV-4' || g('oracle_id') !== 'incumbent' || g('return_leg') !== 'master' || g('rate_scenario') !== 'MR-CODE' ||
      g('size_line') !== '1x' || g('fill_rule') !== 'back' || g('tm_scenario') !== 'TM-unbound' || g('bound') === 'worst' || g('infeasible') === 'true' || g('n_calls') === '0') continue;
    const p = g('policy_scenario');
    if (p !== 'baseline' && p !== 'recall_to_B') continue;
    const n = (k: string): number => Number(g(k) || '0');
    const row: Row = { cured: g('cured') === 'true', rec: n('recalled_usd'), tm: n('transmuter_fee_usd'), x: n('exposed_usd'), fees: n('keeper_fee_usd') + n('stipend_usd') + n('protocol_fee_usd'),
      size: n('size_usd'), stranded: n('cdt_stranded_usd'), land: g('landing_ltv') === '' ? null : Number(g('landing_ltv')), n: n('n_calls') };
    const key = dims.map(g).join('|');
    const m = p === 'baseline' ? base : toB;
    assert.ok(!m.has(key), `duplicate ${p} row for ${key}`);
    m.set(key, row);
  }
  assert.equal(toB.size, base.size, 'every recall_to_B row has a baseline twin and the reverse');
  let curedB = 0, curedT = 0, recB = 0, recT = 0, plB = 0, plT = 0, feesT = 0, xT = 0, belowB = 0;
  for (const [k, t] of toB) {
    const b = base.get(k);
    assert.ok(b, `no twin for ${k}`);
    if (b!.cured) curedB++;
    if (t.cured) curedT++;
    recB += b!.rec; recT += t.rec; plB += b!.size - b!.rec - b!.tm - b!.stranded; plT += t.size - t.rec - t.tm - t.stranded; feesT += t.fees; xT += t.x;
    const M = Number(k.split('|')[dims.indexOf('m_value')]);
    if (t.cured && t.n === 1 && t.land! < M - 0.03 - 1e-9) belowB++;
  }
  const ra1 = committed.claims.find((c) => c.id === 'RA-1')!.numbers;
  assert.equal(ra1.n!.value, toB.size);
  assert.equal(ra1.cured_b!.value, curedB);
  assert.equal(ra1.cured_t!.value, curedT);
  assert.equal(ra1.below!.value, belowB);
  assert.equal(belowB, 0, 'no single-call to-B cure lands below B');
  for (const [name, v] of [['rec_b', recB], ['rec_t', recT], ['pl_b', plB], ['pl_t', plT], ['fees_t', feesT], ['x_t', xT]] as const) assert.ok(Math.abs(ra1[name]!.value - v) < 1e-6, `RA-1 ${name}`);
  // and the build's own figures (MANIFEST validations.recall_ask.reference.EV-4, from its run diagnostics)
  const man = JSON.parse(readFileSync(join(DATA_DIR, 'MANIFEST.json'), 'utf8')).validations.recall_ask.reference['EV-4'];
  assert.equal(man.cured.to_b, curedT);
  assert.ok(Math.abs(man.p_left_deployed_usd.to_b - plT) < 0.01 && Math.abs(man.p_left_deployed_usd.full - plB) < 0.01, 'P left = P − recalled − Transmuter fee − stranded CDT equals the vault claims');
  // the 0.2.2 headline is unchanged next to it
  assert.equal(committed.claims.find((c) => c.id === 'E4-2')!.numbers.calls!.value, curedB);
});

dtest('0.2.3: the recall-ask dataset carries both asks over the same call-replays, and the E3 to-B calls match the analysis', () => {
  const d = built.datasets.find((x) => x.id === 'recall_ask')!;
  const c = (n: string): number => d.columns.indexOf(n);
  const ref = d.rows.filter((r) => r[c('event')] === 'EV-4' && r[c('window_class')] === 'all');
  assert.deepEqual(ref.map((r) => r[c('ask')]), ['full_debt', 'to_B']);
  assert.equal(ref[0]![c('call_replays')], ref[1]![c('call_replays')]);
  const ra1 = committed.claims.find((x) => x.id === 'RA-1')!.numbers;
  assert.equal(ref[1]![c('cured')], ra1.cured_t!.value);
  // the class lines add up to the slice
  const lines = d.rows.filter((r) => r[c('event')] === 'EV-4' && r[c('window_class')] !== 'all' && r[c('ask')] === 'to_B');
  assert.equal(lines.reduce((a, r) => a + (r[c('cured')] as number), 0), ra1.cured_t!.value);
  // the E3 to-B calls are analysis/e3-mechanism.json q2.calls_to_b
  const e3 = built.datasets.find((x) => x.id === 'e3_timeseries')!.extra!.calls_to_b as { rows: unknown[][] };
  const e3m = JSON.parse(readFileSync(join(DATA_DIR, '..', 'analysis', 'e3-mechanism.json'), 'utf8'));
  assert.equal(e3.rows.length, e3m.q2.calls_to_b.length);
  const ra3 = committed.claims.find((x) => x.id === 'RA-3')!.numbers;
  assert.ok(e3m.q2.calls_to_b.some((x: any) => Math.abs(x.step15_target - ra3.ask!.value) < 1e-9));
});

dtest('audit 5: the small-position band, the to-cure legs and the worst-side splits recompute from the raw rows, and the text states them', async () => {
  // one pass: EV-4 / EV-4s membrane rows, 1x, back, TM-unbound, one row per engine run (MR-CODE or MR-CARRY ov0), feasible, called
  const rl = createInterface({ input: createReadStream(join(DATA_DIR, 'replays.csv.gz')).pipe(createGunzip({ chunkSize: 1 << 20 })), crlfDelay: Infinity });
  let ix: Record<string, number> | null = null;
  const dims = ['mechanism', 'return_leg', 'event_id', 'cluster_id', 'collateral', 'venue_id', 'curator_vault_id', 'ltv', 'ltv_map', 'size_line', 'serve_rank', 'size_usd',
    'window_class', 'm_used', 'm_value', 'oracle_id', 'rate_scenario', 'stress_scenario', 'bond_scenario', 'ov_scenario', 'tm_scenario', 'borrower_policy', 'fill_rule', 'k_first_s', 'k_exp_s', 'bound'];
  type Row = { ev: string; leg: string; oracle: string; rate: string; bound: string; m: number; cured: boolean; x: number; fees: number; tm: number; n: number; land: number | null; rcure: number; size: number; rec: number; raised: boolean; id: string };
  const by = { baseline: new Map<string, Row>(), recall_to_B: new Map<string, Row>(), recall_to_cure: new Map<string, Row>() } as Record<string, Map<string, Row>>;
  for await (const line of rl) {
    if (!ix) { ix = Object.fromEntries(parseCsv(line)[0]!.map((h, i) => [h, i])); continue; }
    const f = line.split(',');
    const g = (k: string): string => f[ix![k]!]!;
    const ev = g('event_id');
    if (g('protocol') !== 'membrane' || (ev !== 'EV-4' && ev !== 'EV-4s') || g('size_line') !== '1x' || g('fill_rule') !== 'back' || g('tm_scenario') !== 'TM-unbound' ||
      g('infeasible') === 'true' || g('n_calls') === '0') continue;
    const rate = g('rate_scenario');
    if (!(rate === 'MR-CODE' || (rate === 'MR-CARRY' && g('ov_scenario') === 'ov0'))) continue;
    const m = by[g('policy_scenario')];
    if (!m) continue;
    const n = (k: string): number => Number(g(k) || '0');
    m.set(dims.map(g).join('|'), { ev, leg: g('return_leg'), oracle: g('oracle_id'), rate, bound: g('bound'), m: n('m_value'), cured: g('cured') === 'true', x: n('exposed_usd'),
      fees: n('keeper_fee_usd') + n('stipend_usd') + n('protocol_fee_usd'), tm: n('transmuter_fee_usd'), n: n('n_calls'), land: g('landing_ltv') === '' ? null : Number(g('landing_ltv')),
      rcure: n('r_cure_usd'), size: n('size_usd'), rec: n('recalled_usd'), raised: g('raised_ltv_revert') === 'true', id: g('replay_id') });
  }
  const pairs = (pol: string): { b: Row; t: Row }[] => [...by[pol]!].map(([k, t]) => ({ b: by.baseline!.get(k)!, t }));
  const above = (r: Row): boolean => r.land !== null && r.land > r.m + 1e-12;
  const C = (id: string) => committed.claims.find((c) => c.id === id)!;
  // RA-1: EV-4, market oracle, master MR-CODE, base side
  const ref = pairs('recall_to_B').filter((p) => p.t.ev === 'EV-4' && p.t.oracle === 'incumbent' && p.t.leg === 'master' && p.t.rate === 'MR-CODE' && p.t.bound !== 'worst');
  assert.ok(ref.every((p) => p.b), 'every to-B row has its twin');
  const ra1 = C('RA-1');
  assert.equal(ra1.numbers.above!.value, ref.filter((p) => above(p.t)).length);
  assert.ok(ra1.numbers.above!.value > 0, 'the band is not empty');
  assert.equal(ra1.numbers.locked!.value, ref.filter((p) => p.t.rec > 0 && p.t.n > 1 && !p.t.cured && p.t.raised && p.t.x === 0).length);
  assert.equal(ra1.numbers.pay_more!.value, ref.filter((p) => p.t.fees > p.b.fees + 1e-9).length);
  assert.equal(ra1.numbers.calls_t!.value, ref.reduce((a, p) => a + p.t.n, 0));
  // the landing identity on every single-call to-B cure (the mechanism the band rests on)
  for (const p of ref.filter((q) => q.t.cured && q.t.n === 1)) {
    const Cc = (p.t.size - p.t.rcure) / p.t.m;
    assert.ok(Math.abs((p.t.size - p.t.rec) / (Cc - p.t.fees) - p.t.land!) < 1e-9, `landing identity ${p.t.id}`);
    assert.equal(Cc < (p.t.m * p.t.fees + p.t.tm) / 0.03, above(p.t), `above-M band test ${p.t.id}`);
  }
  assert.match(ra1.how_why, /cure test reads L′ before the fees \(:1623/);
  assert.match(ra1.refute, /first landing above M/);
  // RA-2: the worst-side to-B-only sales by event and by first landing; the false "every re-breach is cured again" is gone
  const ws = pairs('recall_to_B').filter((p) => p.t.oracle === 'incumbent' && p.t.leg === 'master' && p.t.rate === 'MR-CODE' && p.t.bound === 'worst');
  const onlyT = ws.filter((p) => p.t.x > 0 && !(p.b.x > 0));
  const ra2 = C('RA-2');
  assert.equal(ra2.numbers.only_t_4s!.value, onlyT.filter((p) => p.t.ev === 'EV-4s').length);
  assert.equal(ra2.numbers.only_t_4!.value, onlyT.filter((p) => p.t.ev === 'EV-4').length);
  assert.ok(ra2.numbers.only_t_4!.value > 0, 'some to-B-only sales are on EV-4');
  assert.equal(ra2.numbers.rb_above!.value, onlyT.filter((p) => above(p.t)).length);
  assert.equal(ra2.numbers.w4_cured_t!.value, ws.filter((p) => p.t.ev === 'EV-4' && p.t.cured).length);
  // EV-4s base side: the to-B runs that pay more fees from collateral than their twin (RA-1 gives EV-4's)
  const ref4s = pairs('recall_to_B').filter((p) => p.t.ev === 'EV-4s' && p.t.oracle === 'incumbent' && p.t.leg === 'master' && p.t.rate === 'MR-CODE' && p.t.bound !== 'worst');
  assert.equal(ra2.numbers.pay_more!.value, ref4s.filter((p) => p.t.fees > p.b.fees + 1e-9).length);
  assert.ok(ra2.numbers.pay_more!.value > 0);
  assert.doesNotMatch(ra2.how_why, /every to-B re-breach call is cured again/);
  assert.doesNotMatch(ra2.claim, /breached again on the 7-day fall, and sold/);
  // RA-4: dollars beside the counts
  assert.match(C('RA-4').title, /sells \$[\d.]+M of collateral against \$[\d.]+M/);
  assert.ok(['x_b', 'x_t', 'fees_b', 'fees_t', 'tm_b', 'tm_t'].every((k) => C('RA-4').numbers[k]), 'RA-4 records X and fees for both asks');
  // RA-5: by leg (carry lands at M; master just above it), and not "the smallest ask that cures"
  const cr = pairs('recall_to_cure').filter((p) => p.t.oracle === 'incumbent' && p.t.bound !== 'worst');
  const leg = (l: string) => cr.filter((p) => p.t.leg === l);
  assert.ok(leg('master').filter((p) => p.t.cured).every((p) => above(p.t)), 'every master to-cure cure lands above M');
  assert.ok(leg('carry').filter((p) => p.t.cured).every((p) => Math.abs(p.t.land! - p.t.m) <= 1e-9), 'every carry to-cure cure lands at M');
  const ra5 = C('RA-5');
  assert.equal(ra5.numbers.m_miss!.value, leg('master').filter((p) => !p.t.cured).length);
  assert.equal(ra5.numbers.k_miss!.value, leg('carry').filter((p) => !p.t.cured).length);
  for (const part of [ra5.title, ra5.claim]) assert.doesNotMatch(part, /smallest ask that cures/);
  assert.match(ra5.how_why, /It is not the smallest ask that cures at the call/);
  assert.match(md, /recall_to_cure.*sizes it to R_cure/);
  // E4-6: the to-B line on every written worst pair (the sibling-paired cells included); the full-debt counts exclude them
  const e46 = C('E4-6');
  const w6 = pairs('recall_to_B').filter((p) => p.t.bound === 'worst' && p.t.ev === 'EV-4');
  assert.equal(e46.numbers['EV-4_tb_n']!.value, w6.length);
  assert.equal(e46.numbers['EV-4_tb_ct']!.value, w6.filter((p) => p.t.cured).length);
  for (const id of ['E4-3', 'E4-6', 'E4-7']) assert.ok(C(id).filters.some((f) => /sibling_paired_cells\.by_policy\.baseline/.test(f.filter)), `${id} states the sibling exclusion`);
  assert.match(C('G-4').filters.find((f) => f.what === 'verdicts')!.filter, /policy:recall_to_B.*sibling_paired_cells/);
  for (const id of ['E4-7', 'G-1']) assert.match(C(id).claim, /Under the to-B ask \(recall_to_B: the owner's direction of 2026-10-05, OQ-18; not built\)/);
  // RA-3: the DV attempts its B1 view, not the remainder; S4: no "replay of the N breaches"
  assert.match(C('RA-3').how_why, /the DV attempts the smaller of it and its own view of the venue, USDC\.balanceOf\(aToken\) = \$13,886\.07/);
  assert.doesNotMatch(md, /no replay of the \d+ breaches/);
  // the recall_to_B clean-story tally equals the RESULTS line (both leave out the sibling-paired worst cells)
  const results = readFileSync(join(DATA_DIR, 'RESULTS.md'), 'utf8');
  const nm = results.match(/recall_to_B cells \(owner direction 2026-10-05, not built; counted apart\): E4 (\d+) near_miss/)![1];
  assert.equal(String(committed.page_numbers.p_tb_e4_nm!.value), nm);
});
