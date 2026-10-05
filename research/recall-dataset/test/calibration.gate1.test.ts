// Gate 1 (spec §8.2): census_compat replayed on every evidence.json row from committed files only (tier = committed).
//
// Thresholds asserted here, and why they are the ones the committed files can justify:
//   - 0 logic differences: every mismatching field must be reproduced by the same code somewhere inside the row's
//     committed-input rounding box (healthFactor 6 dp, USD cents, p_liq 6 dp). Negative controls below show the
//     classifier does flag a real difference.
//   - 100% on DETERMINED rows: wherever the five categorical fields do not change anywhere in the 8-corner rounding
//     box, they must equal the published values; wherever a USD output's box envelope is <= 1 cent wide, it must be
//     within ±0.005 + that width. Rows outside these sets are decided by digits the census did not publish.
//   - >= 99.7% categorical match on the census-INCLUDED rows (1747/1751 measured; the 4 misses are a healthFactor
//     that rounds to exactly 1.000000 twice, a $0.19 dust row and a row whose USD rounds to $0.00).
//   - The literal ±0.005 USD rule is NOT asserted as a pass: inputs are rounded too, so it is unattainable on most rows
//     over ~$2.5k collateral; the report states it and tier = raw (gate1Raw.ts) is the cent-level certification. The
//     rounding-envelope verdict (the spec §8.2 rule at tier = committed and the hypotheses verdict, spec §7.1) must
//     pass on every row (the 0-logic-difference threshold); the literal verdict is reported beside it.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, existsSync } from 'node:fs';
import { join } from 'node:path';

import {
  COMMITTED_USD_TOL,
  GATE1_CATEGORICAL,
  GATE1_FIELDS,
  GATE1_REPORT_KEY_RULE,
  GATE1_REPORT_VERSION,
  checkRow,
  censusCompatHypothesisRow,
  gate1HypothesisRows,
  invertedLine,
  mechanismCorrectionRows,
  renderGate1Markdown,
  reportKey,
  runCensusRows,
  runGate1,
  summarizeCensusRun,
} from '../src/calibration/gate1.ts';
import { censusCompatEngine, censusCompatRun } from '../src/calibration/censusCompat.ts';
import type { CensusEngineInput } from '../src/calibration/censusCompat.ts';
import { GATE1_OUT_DIR, loadCensus } from '../src/calibration/censusData.ts';
import { DEV_SALT, walletHash } from '../src/sources/util.ts';
import type { EvidenceRow } from '../src/calibration/censusData.ts';

const files = loadCensus();
const result = runGate1({ files });
const rep = result.report;

test('the census is the pinned one: 2,350 cohort rows, 1,751 included (spec §8.1, §8.2)', () => {
  assert.equal(rep.source.commit, '28c674d10b80f9e3350782fa013a44890a7184e1');
  assert.equal(rep.source.checkoutHead, rep.source.commit, '.cache checkout is at the pinned commit');
  assert.equal(rep.rows.total, 2350);
  assert.equal(rep.rows.includedPublished, 1751);
  assert.equal(rep.tier, 'committed');
});

test('no logic difference: every mismatch is reproduced inside its committed-input rounding box', () => {
  assert.equal(rep.rows.logicDifference, 0);
  assert.equal(rep.rows.explained, rep.rows.total);
  assert.equal(rep.causes.logic_difference ?? 0, 0);
  for (const r of result.rows) {
    for (const f of GATE1_FIELDS) {
      if (!r.fields[f].match) assert.ok(r.fields[f].cause, `${r.key} ${f} has a cause`);
    }
  }
});

test('100% on determined rows: categorical fields and cent-determined USD outputs reproduce exactly', () => {
  const d = rep.determined;
  assert.equal(d.categoricalMatch, d.categoricalRows);
  assert.equal(d.closedMatch, d.closedRows);
  assert.equal(d.oneRepayMatch, d.oneRepayRows);
  assert.ok(d.categoricalRows >= 0.997 * rep.rows.total, `categorical outputs determined on ${d.categoricalRows} rows`);
  assert.ok(d.closedRows >= 1000 && d.oneRepayRows >= 900, 'a cent-determined USD set of useful size');
});

test('census-included rows: >= 99.7% categorical match; the misses are rounding flips, logged not failed', () => {
  assert.ok(rep.rowsIncluded.categoricalAllMatch >= Math.ceil(0.997 * rep.rowsIncluded.total),
    `${rep.rowsIncluded.categoricalAllMatch}/${rep.rowsIncluded.total}`);
  assert.equal(rep.fields.sales.mismatched, 0, 'sales never differ');
  for (const m of rep.categoricalMismatches) {
    for (const f of m.fields) assert.notEqual(f.cause, 'logic_difference', `${m.key} ${f.field}`);
  }
  assert.equal(rep.rows.loggedFlips, rep.categoricalMismatches.length);
  assert.equal(rep.rows.verdictPass, rep.rows.strictPass + rep.rows.loggedFlips);
});

test('the hf-derived line beats the published 5 dp liqLine on categorical fields', () => {
  assert.ok(rep.lineComparison.hfCategoricalMismatchRows < rep.lineComparison.liqLine5dpCategoricalMismatchRows);
  assert.ok(rep.lineComparison.hfCategoricalMismatchRows <= 4);
  assert.equal(rep.lineComparison.liqLineDisagreeRows, 0, 'both published copies of LT agree within their digits on every row');
});

test('secondary walk outputs: priced and collClass match on every row; minutesToFirstCure on all but rounding flips', () => {
  assert.equal(rep.secondary.priced.mismatched, 0);
  assert.equal(rep.secondary.collClass.mismatched, 0);
  assert.ok(rep.secondary.minutesToFirstCure.mismatched <= rep.rows.loggedFlips);
});

test('USD: every mismatch beyond ±0.005 is explained; the literal ±0.005 rule is reported, not claimed', () => {
  for (const r of result.rows) {
    for (const f of ['membraneClosedUsd', 'membraneOneRepayUsd'] as const) {
      const c = r.fields[f];
      assert.equal(c.match, Math.abs(c.diff as number) <= COMMITTED_USD_TOL);
    }
  }
  assert.ok(rep.rows.verdictPass < rep.rows.total, 'the literal rule does not pass at tier = committed');
  assert.ok(rep.conclusion.some((c) => c.includes('Tier = raw')), 'the report says why');
});

test('line-inversion diagnostic: later sales reproduce inside the propagated envelope on every invertible row', () => {
  assert.ok(rep.inversion.rows >= 100);
  assert.equal(rep.inversion.closedWithinEnvelope, rep.inversion.rows);
  assert.equal(rep.inversion.categoricalMatch, rep.inversion.rows);
  assert.ok(rep.inversion.maxAbsDiffUsd < 0.05);
});

test('meta totals and sensitivity scalars: none unexplained; the wstETH market-feed pair is not reproducible', () => {
  assert.equal(rep.totals.explainedBy.unexplained ?? 0, 0);
  assert.equal(rep.totals.notReproducible, 2);
  const paths = new Set(rep.totals.checks.map((t) => t.path));
  for (const p of ['accounts', 'cureModel.headline.membraneClosedUsd', 'cureModel.priced.membraneClosedUsd',
    'sensitivity.noEarlyClearMembraneClosedUsd', 'sensitivity.noDebtFloorMembraneClosedUsd',
    'sensitivity.singleSaleMembraneClosedUsd', 'cureModel.bandSensitivity.0.membraneClosedUsd',
    'sensitivity.alignment.blockNMinus1.membraneClosedUsd', 'sensitivity.liquidityBound.priced.membraneClosedUsd']) {
    assert.ok(paths.has(p), `total ${p} is checked`);
  }
  for (const t of rep.totals.checks) {
    if (t.status !== 'not_reproducible') assert.notEqual(t.published, null, `${t.path} exists in the published meta`);
  }
  assert.equal(rep.totals.checks.find((t) => t.path === 'cohortRows')?.match, true);
  assert.equal(rep.totals.checks.find((t) => t.path === 'sensitivity.maxSalesSeen')?.match, true);
});

test('negative control: a published categorical value moved off the walk is flagged logic_difference', () => {
  const base = files.evidence.cohort.find((r) => r.outcome === 'sold-at-expiry' && !r.excluded) as EvidenceRow;
  const forged: EvidenceRow = { ...base, closedAtIndex: (base.closedAtIndex as number) + 37 };
  const { check } = checkRow(forged, files);
  assert.equal(check.fields.closedAtIndex.match, false);
  assert.equal(check.fields.closedAtIndex.cause, 'logic_difference');
  assert.equal(check.verdict, 'miss');
});

test('negative control: a published USD value off by $50 on a cent-determined row is flagged logic_difference', () => {
  const det = result.rows.find((r) => r.determined.closed && r.ours.closedUsd > 10_000 && r.includedPublished);
  assert.ok(det);
  const base = files.evidence.cohort.find((r) => `${r.chain}:${r.user}` === det.key) as EvidenceRow;
  const { check } = checkRow({ ...base, membraneClosedUsd: base.membraneClosedUsd + 50 }, files);
  assert.equal(check.fields.membraneClosedUsd.cause, 'logic_difference');
});

test('negative control: a mutated mechanism (additive band) is visible through runCensusRows', () => {
  const additive = (inp: CensusEngineInput) => censusCompatRun(inp, { band: 0.04 / inp.walk.line });
  const rows = runCensusRows(additive, { files, includeExcluded: false });
  const s = summarizeCensusRun(rows);
  assert.ok(s.rowsFirstSaleMoved > 0 || s.rowsClosedChanged > 0, 'a band change moves some sale');
});

test('runCensusRows with census_compat itself gives a zero mechanism correction on every row', () => {
  const rows = runCensusRows(censusCompatEngine, { files });
  assert.equal(rows.length, 2350);
  for (const r of rows) {
    assert.equal(r.delta.closedUsd, 0);
    assert.equal(r.delta.sales, 0);
    assert.equal(r.delta.outcomeChanged, false);
    assert.equal(r.delta.excludedChanged, false);
  }
  const s = summarizeCensusRun(rows);
  assert.equal(s.deltaClosedUsd, 0);
  assert.equal(s.rowsClosedChanged, 0);
  const hyp = mechanismCorrectionRows(rows, 1_760_000_000);
  // spec §7.1: the spec row's verdict is n/a (the difference is a result, not a gate failure); the delta is in result.
  assert.ok(hyp.every((h) => h.verdict === 'n/a' && h.rung === 0 && h.tier === 'committed' && h.change === 'spec'));
  for (const h of hyp) assert.equal((JSON.parse(h.result) as { delta: { closedUsd: number } }).delta.closedUsd, 0);
});

test('runCensusRows hands an engine a Tick path and an E = 0 position; a never-sell engine shows the full correction', () => {
  let seen = 0;
  const neverSell = (inp: CensusEngineInput) => {
    seen++;
    if (inp.path) {
      assert.equal(inp.path.ticks.length, (inp.walk.ratios as unknown[]).length);
      assert.equal(inp.path.ticks[0].ts, inp.t0Ts);
    }
    assert.equal(inp.position.deployedUsd, 0);
    assert.equal(inp.position.debtUsd, inp.walk.debtUsd);
    return { closedUsd: 0, closedAtIndex: null, sales: 0 };
  };
  const rows = runCensusRows(neverSell, { files, includeExcluded: false });
  assert.equal(seen, 1751);
  const s = summarizeCensusRun(rows);
  assert.equal(s.engineClosedUsd, 0);
  assert.ok(Math.abs(s.deltaClosedUsd + s.censusClosedUsd) < 0.01);
  for (const r of rows) assert.equal(r.delta.outcomeChanged, null, 'fields the engine does not report stay null');
  const hyp = mechanismCorrectionRows(rows, 1_760_000_000);
  assert.ok(hyp.every((h) => h.verdict === 'n/a'));
  const moved = hyp.filter((h) => (JSON.parse(h.result) as { delta: { closedUsd: number } }).delta.closedUsd !== 0).length;
  assert.equal(moved, rows.filter((r) => r.census.closedUsd > 0).length);
});

test('gate 1 hypotheses rows follow spec §7.1: two per census row (census_compat pass|miss, spec n/a), same tier', () => {
  // The spec row needs a mechanism = spec run; census_compat itself stands in (zero correction, tested above).
  const spec = runCensusRows(censusCompatEngine, { files });
  const hyp = gate1HypothesisRows(result, 1_760_000_000, spec);
  assert.equal(hyp.length, 2 * 2350);
  assert.ok(hyp.every((h) => h.rung === 0 && h.cell_key.startsWith('census:') && h.tier === 'committed'));
  for (let i = 0; i < hyp.length; i += 2) {
    const [cc, sp] = [hyp[i], hyp[i + 1]];
    assert.equal(cc.change, 'census_compat');
    assert.equal(sp.change, 'spec');
    assert.equal(cc.cell_key, sp.cell_key, 'the pair shares cell_key census:<chain>:<user>');
    assert.equal(cc.tier, sp.tier);
    assert.ok(cc.verdict === 'pass' || cc.verdict === 'miss');
    assert.equal(sp.verdict, 'n/a');
  }
  // spec §7.1: at tier = committed the verdict is the §8.2 rounding-envelope rule; the literal verdict sits in result.
  const cc = hyp.filter((h) => h.change === 'census_compat');
  assert.equal(cc.filter((h) => h.verdict === 'pass').length, rep.rows.verdictEnvelopePass);
  assert.ok(rep.rows.verdictEnvelopePass > rep.rows.verdictPass, 'the envelope verdict, not the literal one');
  let literalPass = 0;
  for (const h of cc) {
    const p = JSON.parse(h.result) as { verdict_literal: string; verdict_envelope: string };
    assert.equal(p.verdict_envelope, h.verdict);
    if (p.verdict_literal === 'pass') literalPass++;
  }
  assert.equal(literalPass, rep.rows.verdictPass, 'the literal verdict is recorded in result');
  const parsed = JSON.parse(cc[0].result) as { fields: Record<string, unknown>; verdict_literal: string; verdict_envelope: string };
  assert.deepEqual(Object.keys(parsed.fields).sort(), [...GATE1_FIELDS].sort());
  assert.ok(parsed.verdict_literal === 'pass' || parsed.verdict_literal === 'miss');
  const sp = JSON.parse(hyp[1].result) as Record<string, Record<string, unknown>>;
  assert.deepEqual(Object.keys(sp.spec).sort(), [...GATE1_FIELDS].sort(), 'the spec row carries the same seven fields');
  assert.deepEqual(Object.keys(sp.census_compat).sort(), [...GATE1_FIELDS].sort());
  assert.ok('delta' in sp);
  assert.equal(new Set(hyp.map((h) => h.hyp_id)).size, hyp.length, 'ids are unique');
  // keyOf hashes the stored key (privacy rule); a census row without a spec run is refused.
  const hashed = gate1HypothesisRows(result, 1, spec, { keyOf: (c) => `${c}:h` });
  assert.ok(hashed.every((h) => h.cell_key.endsWith(':h')));
  assert.throws(() => gate1HypothesisRows(result, 1, spec.slice(1)), /no mechanism = spec run/);
});

test('rounding-envelope verdict beside the literal ±0.005 one: every row passes the envelope, the literal rule does not', () => {
  assert.equal(rep.rows.verdictEnvelopePass, rep.rows.total, 'no logic difference ⇒ every row inside its rounding envelope');
  assert.equal(rep.rows.verdictEnvelopePass, rep.rows.explained);
  assert.equal(rep.rowsIncluded.verdictEnvelopePass, rep.rowsIncluded.total);
  assert.ok(rep.rows.verdictPass < rep.rows.verdictEnvelopePass);
  assert.equal(rep.verdicts.literal.rowsPass, rep.rows.verdictPass);
  assert.equal(rep.verdicts.literal.gate, 'fail');
  assert.equal(rep.verdicts.envelope.totalsUnexplained, 0);
  assert.equal(rep.verdicts.envelope.gate, 'pass');
  for (const r of result.rows) {
    assert.equal(r.verdictEnvelope, r.causes.includes('logic_difference') ? 'miss' : 'pass');
    if (r.verdict === 'pass') assert.equal(r.verdictEnvelope, 'pass', 'the envelope rule is never stricter than the literal one');
  }
  assert.ok(rep.conclusion.some((c) => c.startsWith('Literal verdict')));
  assert.ok(rep.conclusion.some((c) => c.startsWith('Rounding-envelope verdict') && c.includes("spec's gate 1 rule at tier = committed")));
  const md = renderGate1Markdown(rep);
  assert.ok(md.includes('| rounding envelope (spec §8.2 rule at tier = committed; the hypotheses verdict) |') &&
    md.includes('| literal ±0.005 of the published value (reported beside it) |'));
});

test('negative control: a logic difference fails the envelope verdict too', () => {
  const base = files.evidence.cohort.find((r) => r.outcome === 'sold-at-expiry' && !r.excluded) as EvidenceRow;
  const { check } = checkRow({ ...base, closedAtIndex: (base.closedAtIndex as number) + 37 }, files);
  assert.equal(check.verdict, 'miss');
  assert.equal(check.verdictEnvelope, 'miss');
  const h = censusCompatHypothesisRow(check, 1);
  assert.equal(h.verdict, 'miss');
  assert.equal((JSON.parse(h.result) as { verdict_envelope: string }).verdict_envelope, 'miss');
});

test('invertedLine recovers B from the one-repay formula and refuses floor / remainder rows', () => {
  const D = 100_000, C = 125_000, B = 0.77;
  const R = (D - B * C) / (1 - B);
  const row = { debtUsd: D, collateralUsd: C, membraneOneRepayUsd: R } as EvidenceRow;
  const line = invertedLine(row);
  assert.ok(line !== null && Math.abs(line - (B + 0.03)) < 1e-12);
  assert.equal(invertedLine({ ...row, membraneOneRepayUsd: 2000 }), null, 'floor-bound');
  assert.equal(invertedLine({ ...row, membraneOneRepayUsd: D - 1000 }), null, 'remainder-guard band');
});

test('the committed report and summary are current (written by src/calibration/gate1.ts)', (t) => {
  // Read-only: the CLI wrote these with writeGate1Report; the test re-derives both and compares.
  const json = join(GATE1_OUT_DIR, 'gate1-report.json');
  const md = join(GATE1_OUT_DIR, 'gate1-summary.md');
  assert.ok(existsSync(json) && existsSync(md), 'run: node --experimental-strip-types src/calibration/gate1.ts');
  const committed = JSON.parse(readFileSync(json, 'utf8')) as { reportVersion?: number };
  if ((committed.reportVersion ?? 1) !== GATE1_REPORT_VERSION) {
    // A report of an older shape is stale by construction: say so loudly instead of diffing two shapes.
    t.skip(`data/calibration/gate1-report.json has report version ${committed.reportVersion ?? 1}, the code writes ` +
      `${GATE1_REPORT_VERSION}: regenerate with node --experimental-strip-types src/calibration/gate1.ts`);
    return;
  }
  assert.deepEqual(committed, JSON.parse(JSON.stringify(rep)),
    'data/calibration/gate1-report.json is stale: rerun src/calibration/gate1.ts');
  const text = renderGate1Markdown(rep);
  assert.equal(readFileSync(md, 'utf8'), text, 'gate1-summary.md is stale');
  assert.ok(text.startsWith('# Gate 1'));
  assert.ok(text.includes('## Every categorical mismatch'));
  assert.ok(rep.firstMismatches.length <= 20 && rep.firstMismatches.every((m) => m.reason.length > 0));
});

test('privacy: gate1-report.json and its summary key rows by chain and salted wallet hash, never a clear address', () => {
  // Regression: release 0.2.1's report listed 23 clear wallets (firstMismatches / categoricalMismatches keys).
  const text = JSON.stringify(rep) + renderGate1Markdown(rep);
  assert.equal((text.match(/0x[0-9a-f]{40}/g) ?? []).length, 0);
  assert.deepEqual(rep.walletKeys, { rule: GATE1_REPORT_KEY_RULE, salt: 'dev' });
  const byKey = new Map(result.rows.map((r) => [reportKey(r.chain, r.user, DEV_SALT), r]));
  for (const m of [...rep.firstMismatches, ...rep.categoricalMismatches]) {
    assert.match(m.key, /^[a-z]+:[0-9a-f]{64}$/);
    assert.ok(byKey.has(m.key), m.key);
  }
  assert.equal(reportKey('mainnet', '0xAbC0000000000000000000000000000000000001', DEV_SALT),
    `mainnet:${walletHash('0xabc0000000000000000000000000000000000001', DEV_SALT)}`);
});

test('the categorical comparison covers exactly the spec fields', () => {
  assert.deepEqual([...GATE1_CATEGORICAL], ['outcome', 'closedAtIndex', 'breaches', 'sales', 'excluded']);
});
