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
//     over ~$2.5k collateral; the report states it and tier = raw (OQ-14) is the cent-level certification.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, existsSync } from 'node:fs';
import { join } from 'node:path';

import {
  COMMITTED_USD_TOL,
  GATE1_CATEGORICAL,
  GATE1_FIELDS,
  checkRow,
  gate1HypothesisRows,
  invertedLine,
  mechanismCorrectionRows,
  renderGate1Markdown,
  runCensusRows,
  runGate1,
  summarizeCensusRun,
} from '../src/calibration/gate1.ts';
import { censusCompatEngine, censusCompatRun } from '../src/calibration/censusCompat.ts';
import type { CensusEngineInput } from '../src/calibration/censusCompat.ts';
import { GATE1_OUT_DIR, loadCensus } from '../src/calibration/censusData.ts';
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
  assert.ok(hyp.every((h) => h.verdict === 'pass' && h.rung === 0 && h.tier === 'committed' && h.change === 'spec'));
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
  assert.equal(hyp.filter((h) => h.verdict === 'miss').length, rows.filter((r) => r.census.sales > 0).length);
});

test('gate 1 hypotheses rows follow spec §7.1: one per census row, rung 0, census:<chain>:<user>, tier committed', () => {
  const hyp = gate1HypothesisRows(result, 1_760_000_000);
  assert.equal(hyp.length, 2350);
  assert.ok(hyp.every((h) => h.rung === 0 && h.cell_key.startsWith('census:') && h.tier === 'committed' && h.change === 'census_compat'));
  assert.equal(hyp.filter((h) => h.verdict === 'pass').length, rep.rows.verdictPass);
  const parsed = JSON.parse(hyp[0].result) as Record<string, unknown>;
  assert.deepEqual(Object.keys(parsed).sort(), [...GATE1_FIELDS].sort());
  assert.equal(new Set(hyp.map((h) => h.hyp_id)).size, hyp.length, 'ids are unique');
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

test('the committed report and summary are current (written by src/calibration/gate1.ts)', () => {
  // Read-only: the CLI wrote these with writeGate1Report; the test re-derives both and compares.
  const json = join(GATE1_OUT_DIR, 'gate1-report.json');
  const md = join(GATE1_OUT_DIR, 'gate1-summary.md');
  assert.ok(existsSync(json) && existsSync(md), 'run: node --experimental-strip-types src/calibration/gate1.ts');
  assert.deepEqual(JSON.parse(readFileSync(json, 'utf8')), JSON.parse(JSON.stringify(rep)),
    'data/calibration/gate1-report.json is stale: rerun src/calibration/gate1.ts');
  const text = renderGate1Markdown(rep);
  assert.equal(readFileSync(md, 'utf8'), text, 'gate1-summary.md is stale');
  assert.ok(text.startsWith('# Gate 1'));
  assert.ok(text.includes('## Every categorical mismatch'));
  assert.ok(rep.firstMismatches.length <= 20 && rep.firstMismatches.every((m) => m.reason.length > 0));
});

test('the categorical comparison covers exactly the spec fields', () => {
  assert.deepEqual([...GATE1_CATEGORICAL], ['outcome', 'closedAtIndex', 'breaches', 'sales', 'excluded']);
});
