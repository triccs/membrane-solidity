// The historical-coverage conclusions (CONCLUSIONS.md, site/data/*.json, written by site/conclusions.ts):
//   1. the script runs and rebuilds every committed file byte for byte from committed tables (no RPC);
//   2. CONCLUSIONS.md is the rendering of site/data/conclusions.json;
//   3. every claim carries the owner's five parts (claim / how-why / evidence / what would refute it / scope), a filter and
//      a code base, and every recorded number re-formats from its value to the text the page quotes;
//   4. every dollar, percent, bps, multiple and "N of M" count quoted in CONCLUSIONS.md is a recorded number of the JSON
//      (parse and compare), with negative controls that a changed number is caught;
//   5. key numbers recompute independently from the raw tables (not through the script's helpers);
//   6. the story drafts meet the spec §11 One-sentence form and point at near_miss cells; the chart datasets are well formed
//      and under 2 MB.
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

const built = await buildConclusions();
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

test('the script rebuilds site/data/*.json and CONCLUSIONS.md byte for byte from the committed tables', () => {
  const want = [...built.files.keys()].map((p) => p.split('/').pop()).sort();
  const have = readdirSync(SITE_DATA_DIR).filter((f) => f.endsWith('.json')).sort();
  assert.deepEqual(have, want.filter((f) => f !== 'CONCLUSIONS.md'), 'site/data holds exactly the files the script writes');
  for (const [path, text] of built.files) assert.equal(readFileSync(path, 'utf8'), text, `${path} is not current: run site/conclusions.ts`);
});

test('CONCLUSIONS.md is the rendering of site/data/conclusions.json', () => {
  assert.equal(renderMarkdown(committed), md);
});

test('every claim states claim, how and why, evidence, refutation and scope, with a filter and a code base', () => {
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
  for (const sec of ['tested', 'e4', 'e3', 'e1', 'e3_limits', 'gaps']) assert.ok(committed.sections.some((s) => s.id === sec), `section ${sec}`);
  for (const h of ['## What we tested', '## What we found: E4', '## What we found: E3', '## What we found: E1', '## What E3 does and does not show',
    '## Where Membrane loses or is untested', '## What would change the conclusion', '## Candidate one-sentence stories']) assert.ok(md.includes(h), h);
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
  for (const s of committed.stories.items) check(s.id, s.numbers, [s.sentence, s.mechanism, s.evidence, s.beside].join(' '));
  check('page', committed.page_numbers, JSON.stringify(committed.sections));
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

test('independent recomputation from the raw tables (not through the script\'s helpers)', async () => {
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

test('the story drafts meet the One-sentence form and point at near_miss cells of the hypotheses table', async () => {
  const items = committed.stories.items;
  assert.equal(items.length, 5);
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
  }
  assert.ok(md.includes('drafts for the owner to sign or reject'));
});

test('chart datasets: title, units, source filter and code base; rows match columns; outcome classes add up; under 2 MB', () => {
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
  for (const id of ['outcomes', 'rc_histogram', 'sold_per_1m', 'e4_timeseries', 'e3_timeseries', 'e1_timeseries', 'delta_salr']) assert.ok(built.datasets.some((d) => d.id === id), id);
  const rc = built.datasets.find((d) => d.id === 'rc_histogram')!;
  for (const r of rc.rows) assert.equal((r.slice(3) as number[]).reduce((a, b) => a + b, 0), r[2], `rc bins add up: ${r[0]} ${r[1]}`);
});

test('spec §14 constraints are stated on the page', () => {
  for (const q of [`master \`${MASTER}\``, `Carry \`${CARRY}\``, 'de-levered, not restored', 'mid-window partial recall is rolled back', 'not a borrow limit',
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

test('audit 4: E4 claims state the mechanism the rows show, with the worst side and the dollars beside each headline', async () => {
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
