// Gate 1 at tier = raw (spec §8.2, §7.1, OQ-14): the census re-run on the owner's raw pull and census_compat on the
// same pull, against evidence.json.
//
// Thresholds asserted here, and why:
//   - byte identity of the re-run with evidence.json: the census is deterministic and its inputs are now complete, so
//     anything short of identity means the files are not the census's inputs (input_drift) or the vendoring is wrong;
//   - 2,350/2,350 rows on the spec raw rule (1e-9 relative) and on the literal ±0.005 rule; 0 residuals of any class:
//     the port re-implements the census's input stage, so a single difference is a defect to explain, not a tolerance;
//   - hand-checked rows: three rows recomputed here from the CSV text by the documented formulas (block-level round in
//     force with the log-index filter, the rebase, LT = hf·D/C, repay-to-cap D(L−B)/(L(1−B)), the $2,000 floor);
//   - negative controls: an injected engine difference is logic_difference, a published value the census code cannot
//     produce is input_drift, a dyadic half cent is evidence_rounding, a pricing difference under a broken round order
//     is census_bug.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

import {
  BUILD_EVIDENCE_SHA256,
  GATE1_RAW_REPORT_FILE,
  GATE1_RAW_SUMMARY_FILE,
  checkRawRow,
  gate1RawForBuild,
  gate1RawHypothesisRows,
  rawCensusCompatHypothesisRow,
  renderGate1RawMarkdown,
  runGate1Raw,
} from '../src/calibration/gate1Raw.ts';
import type { BugDetectors } from '../src/calibration/gate1Raw.ts';
import { CENSUS_DEBT_MIN_USD, CENSUS_GAP, censusCompatEngine } from '../src/calibration/censusCompat.ts';
import { GATE1_OUT_DIR, MEMBRANE_APP_DIR, censusKey, loadCensus } from '../src/calibration/censusData.ts';
import { GATE1_TIER, mechanismCorrectionRows, runCensusRows } from '../src/calibration/gate1.ts';
import { membraneRepayValue } from '../src/calibration/vendor/membrane.ts';
import { VENDOR_OUT_PATH, VENDOR_SOURCE_SHA256, vendorBuildEvidence } from '../src/calibration/vendor/vendorBuildEvidence.ts';
import { loadOct10Aave, loadOct10Rounds } from '../src/sources/oct10.ts';
import { DEV_SALT, walletHash } from '../src/sources/util.ts';
import { makeSpecCensusEngine } from '../src/replay/e1.ts';

const files = loadCensus();
const spec = makeSpecCensusEngine(files.prices.columns.ethOracle.length);
const res = runGate1Raw({ files, specEngine: spec });
const rep = res.report;
const ourBy = new Map(res.rows.map((r) => [r.key, r]));
const pubBy = new Map(files.evidence.cohort.map((r) => [censusKey(r), r]));

// ------------------------------------------------------------------------------------------- the re-run

test('vendor/buildEvidence.ts is the pinned build-evidence.ts with only the documented edits', () => {
  const src = readFileSync(join(MEMBRANE_APP_DIR, 'scripts', 'build-evidence.ts'), 'utf8');
  assert.equal(VENDOR_SOURCE_SHA256, BUILD_EVIDENCE_SHA256);
  assert.equal(rep.source.buildEvidenceCheckoutSha256, BUILD_EVIDENCE_SHA256, '.cache checkout is the pinned source');
  assert.equal(vendorBuildEvidence(src), readFileSync(VENDOR_OUT_PATH, 'utf8'), 're-generate with src/calibration/vendor/vendorBuildEvidence.ts');
  assert.throws(() => vendorBuildEvidence(src + '\n'), /sha256/, 'a different source is refused');
});

test('the census re-run on the raw pull reproduces evidence.json byte for byte', () => {
  assert.equal(rep.source.commit, '28c674d10b80f9e3350782fa013a44890a7184e1');
  assert.equal(rep.reproduction.byteIdentical, true);
  assert.equal(rep.reproduction.rerunDocSha256, rep.source.evidenceSha256);
  assert.equal(rep.reproduction.leaves.differ, 0);
  assert.equal(rep.reproduction.cohort.rerunRows, 2350);
  assert.equal(rep.reproduction.cohort.keysEqual, true);
  assert.equal(rep.reproduction.sourceEvents, 3111);
  for (const i of rep.inputs) {
    assert.equal(i.sha256, i.provenanceSha256, i.file);
    assert.equal(i.rows, i.provenanceRows, i.file);
  }
});

// ------------------------------------------------------------------------------------------- census_compat, tier = raw

test('census_compat at tier = raw: 2,350/2,350 rows pass the raw rule and the literal rule; no residual', () => {
  assert.equal(rep.tier, 'raw');
  assert.equal(rep.rows.total, 2350);
  assert.equal(rep.rows.includedPublished, 1751);
  assert.equal(rep.rows.rawRulePass, 2350);
  assert.equal(rep.rows.literalPass, 2350);
  assert.equal(rep.rows.verdictPass, 2350);
  assert.equal(rep.rows.categoricalAllMatch, 2350);
  assert.deepEqual(rep.rows.residuals, {});
  for (const f of ['membraneClosedUsd', 'membraneOneRepayUsd']) {
    assert.equal(rep.rows.maxRelDiffRerun[f], 0, `${f}: the port equals the unrounded re-run exactly`);
    assert.ok(rep.rows.maxAbsDiffPublished[f]! <= 0.005, `${f}: within the cents of evidence.json`);
  }
  assert.equal(rep.verdicts.rawRule.gate, 'pass');
  assert.equal(rep.verdicts.literal.gate, 'pass');
});

test('every whole-cohort rebuild and every headline walk input equals the re-run', () => {
  for (const [k, m] of Object.entries(rep.modes)) {
    assert.equal(m.rows, 2350, k);
    assert.equal(m.categoricalMismatches, 0, k);
    assert.equal(m.maxRelDiff, 0, k);
    assert.ok(m.withinRawTol, k);
  }
  assert.equal(rep.walkInputs.identical, 2350);
  assert.equal(rep.walkInputs.ratioCellsEqual, rep.walkInputs.ratioCells);
  assert.ok(rep.walkInputs.ratioCells > 1_000_000);
});

test('meta totals, sensitivity scalars, anchor residuals and the wstETH market feed reproduce exactly', () => {
  assert.equal(rep.totals.recomputed, 259);
  assert.equal(rep.totals.matchRerun, 259);
  assert.equal(rep.totals.matchPublished, 259);
  assert.equal(rep.totals.exactPublished, 259);
  const gap = new Map(rep.committedGaps.map((g) => [g.path, g]));
  assert.equal(rep.committedGaps.filter((g) => !g.matchPublished).length, 0);
  // The values the committed tier marked not_reproducible / partial (gate1-report.json), now exact.
  assert.equal(gap.get('meta.sensitivity.wstethMarketFeedMembraneClosedUsd.priced')!.ours, 54263951.31);
  assert.equal(gap.get('meta.sensitivity.wstethMarketFeedMembraneClosedUsd.allIncluded')!.ours, 86233890.14);
  assert.equal(gap.get('meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.length')!.ours, 3);
  assert.equal(gap.get('meta.anchor.residualByBlockRule.N-1.medianAbsPct')!.ours, 0.8147);
  assert.equal(gap.get('meta.anchor.exactMatchToAnyRound')!.ours, 0);
  assert.equal(gap.get('meta.anchor.pointsWithAFeed')!.ours, 107);
  assert.equal(gap.get('meta.sensitivity.aaveAnchored.priced.membraneClosedUsd')!.ours, 17489009.25);
  assert.equal(gap.get('meta.sensitivity.alignment.blockNMinus1.aaveClosedUsd')!.ours, 49984555.01);
});

test('every published per-row number (2 / 5 / 6 / 8 dp) is the rounding of the unrounded value', () => {
  assert.equal(Object.keys(rep.publishedRounding).length, 21);
  for (const [f, x] of Object.entries(rep.publishedRounding)) {
    assert.equal(x.rows, 2350, f);
    assert.equal(x.rerunRoundsToPublished, 2350, `${f} (re-run)`);
    assert.equal(x.oursRoundsToPublished, 2350, `${f} (census_compat)`);
  }
  assert.equal(rep.publishedRounding.liqLine!.decimals, 5);
});

test('census code audits: naive split = RFC 4180, round order safe for the early stop, pricing = documented rule', () => {
  const a = rep.censusAudits;
  for (const [k, v] of Object.entries(a.csvNaiveSplitAgrees)) assert.equal(v.differ, 0, k);
  assert.equal(a.roundSortAgreesWithBlockOrder, true);
  assert.equal(a.pricingEqual.equal, 2350);
  assert.equal(a.cureDiagnosticEqual.equal, 2350);
  assert.equal(a.seedPricedRows, 0);
  // The seed audit covers every census run, not only the headline (regression: 0.2.1 counted the wrap legs only).
  // In the wstETH market-feed sensitivity 4 rows read STETH/ETH before its first in-window round (block 23,549,152),
  // so they price that leg from the seed, the grid's 6 dp 0.999667 (the chain's last round is 0.9996673844645363).
  const runs = a.seedPriced.runs;
  assert.deepEqual(Object.keys(runs).sort(), ['aaveAnchored', 'alignmentBlockNMinus1', 'headline', 'liquidityBound', 'wstethMarket']);
  assert.equal(runs.headline!.seedPricedRows, a.seedPricedRows);
  for (const k of ['headline', 'alignmentBlockNMinus1', 'aaveAnchored', 'liquidityBound']) {
    assert.equal(runs[k]!.wsteth, 'wrap', k);
    assert.equal(runs[k]!.rows, 2350, k);
    assert.equal(runs[k]!.seedPricedRows, 0, k);
  }
  assert.equal(runs.wstethMarket!.wsteth, 'market');
  assert.equal(runs.wstethMarket!.seedPricedRows, 4);
  assert.deepEqual(runs.wstethMarket!.byFeed, { 'wstETH/ETH': 4 });
  for (const [k, x] of Object.entries(a.seedPriced.anchorRules)) {
    assert.equal(x.points, 107, k);
    assert.equal(x.seedPricedPoints, 0, k);
  }
  assert.ok(rep.conclusion.some((l) => l.includes('wstethMarket 4/2350 (wstETH/ETH 4)')));
});

test('privacy: the tier = raw report and summary carry no clear wallet address; account keys are salted hashes', () => {
  const text = JSON.stringify(rep) + renderGate1RawMarkdown(rep);
  assert.equal((text.match(/0x[0-9a-f]{40}/g) ?? []).length, 0);
  assert.deepEqual(rep.walletKeys, { rule: 'chain:sha256(salt:address)', salt: 'dev' });
  // The wstETH market-feed movers (the census's own account strings) compare equal before hashing and stay equal after.
  const movers = rep.committedGaps.filter((c) => /\.movers\.\d+\.account$/.test(c.path));
  assert.equal(movers.length, 3);
  for (const c of movers) {
    assert.match(String(c.ours), /^mainnet:[0-9a-f]{64}$/);
    assert.equal(c.published, c.ours);
    assert.equal(c.rerun, c.ours);
    assert.ok(c.matchPublished && c.matchRerun);
  }
  // The first mover is the census's own string `mainnet:0xa740…b5b6`, hashed with the dev salt.
  const first = (files.evidence.meta as { sensitivity: { wstethMarketFeedMembraneClosedUsd: { movers: { account: string }[] } } })
    .sensitivity.wstethMarketFeedMembraneClosedUsd.movers[0]!.account;
  const [chain, addr] = first.split(':');
  assert.equal(movers[0]!.ours, `${chain}:${walletHash(addr!, DEV_SALT)}`);
  // The internal rows keep the clear key (the build hashes it through keyOf): the hash is applied to the report only.
  assert.match(res.rows[0]!.key, /^[a-z]+:0x[0-9a-f]{40}$/);
});

// ------------------------------------------------------------------------------------------- hand-checked rows

const aave = loadOct10Aave();
const rounds = loadOct10Rounds();
/** The round in force by the documented rule, recomputed here on the CSV rows (no early stop, no port code). */
function inForce(feed: string, rule: (blk: number, log: number) => boolean): number {
  const rs = rounds.filter((r) => r.feed === feed && rule(r.block_number, r.log_index));
  rs.sort((a, b) => a.block_number - b.block_number || a.log_index - b.log_index);
  return rs[rs.length - 1]!.answer_float;
}

test('hand-checked: mainnet WBTC/USDT sold at t0 (no block-N round; repay-to-cap above the floor)', () => {
  const user = '0x8dd414d93db41f91299eddf7f13685dcfb7eef0d';
  const ev = aave.filter((r) => r.chain === 'mainnet' && r.user === user);
  assert.equal(ev.length, 1);
  const e = ev[0]!;
  assert.equal(e.block_number, 23549992);
  const N = e.block_number;
  const pState = inForce('BTC/USD', (b) => b <= N - 1);
  const pLiq = inForce('BTC/USD', (b, l) => b < N || (b === N && l < e.log_index));
  assert.equal(pState, 108447.5257669); // agg round 12897, block 23549989 (the next round is in block 23549997)
  assert.equal(pLiq, pState);
  const D = e.total_debt_base_usd, C = e.total_collateral_base_usd;
  const lt = (e.health_factor * D) / C;
  const L = D / C; // rebase 1: no round between N-1 and the call
  assert.ok(L > lt * 1.04, 'past the 4% band at t0');
  const B = lt - 0.03;
  const R = (D * (L - B)) / (L * (1 - B));
  assert.ok(R > 2000 && D - R > 2000, 'above the floor and the remainder guard');
  const o = ourBy.get(`mainnet:${user}`)!.ours;
  assert.equal(o.pLiqColl, pLiq);
  assert.equal(o.outcome, 'sold-at-t0');
  assert.equal(o.closedAtIndex, 0);
  assert.equal(o.sales, 1);
  assert.ok(Math.abs(o.membraneOneRepayUsd - R) <= 1e-9 * R, `${o.membraneOneRepayUsd} vs ${R}`);
  assert.ok(Math.abs(o.membraneClosedUsd - R) <= 1e-9 * R);
  assert.equal(+R.toFixed(2), 230389.7);
  assert.equal(pubBy.get(`mainnet:${user}`)!.membraneClosedUsd, 230389.7);
});

test('hand-checked: mainnet WETH/USDC rebased by a block-N round earlier in the block (log-index rule)', () => {
  const user = '0xb43f7be1cbbb7c96aeaeaff4598044052a8a2097';
  const e = aave.find((r) => r.chain === 'mainnet' && r.user === user)!;
  const N = e.block_number;
  assert.equal(N, 23548188);
  assert.equal(e.log_index, 341);
  const pState = inForce('ETH/USD', (b) => b <= N - 1);
  const pLiq = inForce('ETH/USD', (b, l) => b < N || (b === N && l < e.log_index));
  assert.equal(pState, 4242.265619);
  assert.equal(pLiq, 4217.8091, 'agg round 18753 printed in block N at log 290 < 341');
  const rebase = pLiq / pState;
  const C = e.total_collateral_base_usd * rebase;
  const D = e.total_debt_base_usd;
  const lt = (e.health_factor * e.total_debt_base_usd) / e.total_collateral_base_usd;
  assert.ok(e.health_factor >= 1, 'healthy at the N-1 snapshot');
  assert.ok(D / C > lt, 'breached only after the rebase');
  const B = lt - CENSUS_GAP;
  const L = D / C;
  const R = (D * (L - B)) / (L * (1 - B));
  const o = ourBy.get(`mainnet:${user}`)!.ours;
  assert.equal(o.rebaseColl, rebase);
  assert.equal(o.collateralUsd, C);
  assert.equal(o.excluded, false);
  assert.ok(Math.abs(o.membraneOneRepayUsd - R) <= 1e-9 * R);
  assert.equal(+o.membraneOneRepayUsd.toFixed(2), pubBy.get(`mainnet:${user}`)!.membraneOneRepayUsd);
  assert.equal(o.outcome, pubBy.get(`mainnet:${user}`)!.outcome);
});

test('hand-checked: arbitrum USDC/USDC below the band, held 480 minutes, sold whole at expiry by the $2,000 floor', () => {
  const user = '0x4a12850573836260d8103134698e343e42af77a3';
  const e = aave[0]!;
  assert.equal(e.user, user);
  const D = e.total_debt_base_usd, C = e.total_collateral_base_usd;
  const lt = (e.health_factor * D) / C;
  const L = D / C;
  assert.ok(L > lt && L <= lt * 1.04, 'breached, inside the band');
  const R = (D * (L - (lt - 0.03))) / (L * (1 - (lt - 0.03)));
  assert.ok(R < CENSUS_DEBT_MIN_USD, 'the formula repay is under the floor, so the whole debt closes');
  assert.equal(membraneRepayValue(D, C, lt - CENSUS_GAP, CENSUS_DEBT_MIN_USD), D);
  const o = ourBy.get(`arbitrum:${user}`)!.ours;
  assert.equal(o.t0Index, Math.floor((e.ts - files.prices.startTs) / 60));
  assert.equal(o.t0Index, 160);
  assert.equal(o.outcome, 'sold-at-expiry');
  assert.equal(o.closedAtIndex, 480);
  assert.equal(o.membraneClosedUsd, D);
  assert.equal(pubBy.get(`arbitrum:${user}`)!.membraneClosedUsd, 29.74);
});

// ------------------------------------------------------------------------------------------- classification controls

const NO_BUG: BugDetectors = { naiveSplitDiffers: new Set(), roundSortBroken: false };

test('negative controls: each residual class is assigned by its rule', () => {
  const base = res.rows.find((r) => r.ours.membraneClosedUsd > 10_000)!;
  const pub = pubBy.get(base.key)!;
  const rerun = res.rerun.unrounded.find((r) => censusKey(r) === base.key)!;
  // logic_difference: ours moved, the census still gives the published value.
  const moved = checkRawRow({ ...base.ours, membraneClosedUsd: base.ours.membraneClosedUsd + 1 }, rerun, pub, NO_BUG);
  assert.equal(moved.fields.membraneClosedUsd.cause, 'logic_difference');
  assert.equal(moved.verdict, 'miss');
  // census_bug: the same move while our pricing differs and the round order breaks the census's early stop.
  const bug = checkRawRow({ ...base.ours, pLiqColl: (base.ours.pLiqColl ?? 1) * 1.01, membraneClosedUsd: base.ours.membraneClosedUsd + 1 },
    rerun, pub, { ...NO_BUG, roundSortBroken: true });
  assert.equal(bug.fields.membraneClosedUsd.cause, 'census_bug');
  // input_drift: a published value the census code does not produce from these files.
  const drift = checkRawRow(base.ours, rerun, { ...pub, membraneClosedUsd: pub.membraneClosedUsd + 0.02, outcome: 'cured-then-held' }, NO_BUG);
  assert.equal(drift.fields.membraneClosedUsd.cause, 'input_drift');
  assert.equal(drift.fields.outcome.cause, 'input_drift');
  // evidence_rounding: a dyadic half cent. 1234.125 is exact in binary; toFixed(2) gives 1234.13, whose double is a
  // hair above, so |x − published| > 0.005 although the published value IS the census's rounding of x.
  const x = 1234.125;
  assert.ok(Math.abs(x - +x.toFixed(2)) > 0.005);
  const half = checkRawRow({ ...base.ours, membraneOneRepayUsd: x }, { ...rerun, membraneOneRepayUsd: x }, { ...pub, membraneOneRepayUsd: +x.toFixed(2) }, NO_BUG);
  assert.equal(half.fields.membraneOneRepayUsd.cause, 'evidence_rounding');
  assert.equal(half.literalPass, false);
  assert.equal(half.verdict, 'pass', 'logged, not failed');
  // a missing re-run row
  assert.equal(checkRawRow(base.ours, undefined, pub, NO_BUG).fields.sales.cause, 'input_drift');
});

// ------------------------------------------------------------------------------------------- committed-tier audit

test('committed-tier audit: raw inputs sit inside the committed rounding box; every committed miss resolves at tier = raw', () => {
  const a = rep.committedAudit!;
  assert.equal(a.rows, 2350);
  assert.equal(a.inputsInsideBox, 2350);
  assert.deepEqual(a.boxViolations, []);
  assert.equal(a.resolvedByRaw, a.mismatchFields);
  assert.equal(a.committedLiteralMissRows, 691, 'gate1-report.json: 1659/2350 literal passes at tier = committed');
  assert.equal(a.committedLiteralMissRowsPassingRaw, 691);
  assert.ok(a.labelAgrees >= 0.9 * a.mismatchFields, `${a.labelAgrees}/${a.mismatchFields}`);
});

// ------------------------------------------------------------------------------------------- hypotheses rows

test('hypotheses at tier = raw: two rows per census row, census_compat pass | miss, spec n/a, ids apart from committed', () => {
  const sub = { ...res, rows: res.rows.slice(0, 12) };
  const rows = gate1RawHypothesisRows(sub, 1791144000, censusCompatEngine, { keyOf: (c, u) => `${c}:h(${u.slice(2, 6)})` });
  assert.equal(rows.length, 24);
  for (let i = 0; i < rows.length; i += 2) {
    const cc = rows[i]!, sp = rows[i + 1]!;
    assert.equal(cc.change, 'census_compat');
    assert.equal(cc.tier, 'raw');
    assert.equal(cc.rung, 0);
    assert.equal(cc.verdict, 'pass');
    assert.match(cc.hyp_id, /^gate1:raw:census_compat:/);
    assert.equal(sp.change, 'spec');
    assert.equal(sp.tier, 'raw');
    assert.equal(sp.verdict, 'n/a');
    assert.equal(sp.cell_key, cc.cell_key);
    assert.match(sp.hyp_id, /^gate1:raw:spec:/);
    const r = JSON.parse(cc.result);
    assert.equal(r.verdict_raw_rule, 'pass');
    assert.equal(r.fields.membraneClosedUsd.match_rerun, true);
    // census_compat as the "spec" engine: the mechanism correction is zero by construction.
    assert.equal(JSON.parse(sp.result).delta.closedUsd, 0);
  }
  const one = rawCensusCompatHypothesisRow(res.rows[0]!, 1);
  assert.equal(one.cell_key, `census:${res.rows[0]!.key}`, 'default key is chain:user');
});

test('gate1RawForBuild: the spec engine the build uses, raw-tier rows and a MANIFEST entry', () => {
  const sub = { ...res, rows: res.rows.slice(0, 8) };
  const out = gate1RawForBuild(1791144000, spec, { result: sub });
  assert.equal(out.manifest.mechanismCorrection!.rows, 8, 'the correction is the hypotheses pass over the rows given');
  assert.ok(out.manifest.conclusion.some((l) => l.startsWith('Mechanism correction on the raw inputs')));
  assert.deepEqual(out.report.committedAudit, rep.committedAudit, 'the report it returns carries the committed-tier audit');
  assert.equal(out.hypotheses.length, 16);
  assert.ok(out.hypotheses.every((h) => h.tier === 'raw'));
  assert.equal(out.manifest.tier, 'raw');
  assert.equal(out.manifest.reproduction.byteIdentical, true);
  assert.equal(out.manifest.verdicts.rawRule.gate, 'pass');
  const s = JSON.parse(out.hypotheses[1]!.result);
  assert.ok('spec' in s && 'census_compat' in s && 'delta' in s);
});

test('mechanism correction on the raw inputs: all 1,751 included rows, the spec mechanism closes less than the census', () => {
  const mc = rep.mechanismCorrection!;
  assert.equal(mc.rows, 2350);
  assert.equal(mc.includedRows, 1751, 'no excluded-flag flip at tier = raw (the committed tier had 2)');
  assert.ok(Math.abs(mc.censusClosedUsd - 54161184.99) < 0.01, 'Σ unrounded census rows over the included set');
  assert.ok(mc.engineClosedUsd < mc.censusClosedUsd);
  assert.ok(mc.rowsClosedChanged > 0);
});

test('the committed-tier rows keep tier = committed (the tier option defaults to GATE1_TIER)', () => {
  const runs = runCensusRows(censusCompatEngine, { files, filter: (r) => r.chain === 'base' && r.debtUsd > 50_000 });
  assert.ok(runs.length > 0);
  const rows = mechanismCorrectionRows(runs, 1);
  assert.ok(rows.every((h) => h.tier === GATE1_TIER && h.hyp_id.startsWith('gate1:committed:')));
});

// ------------------------------------------------------------------------------------------- written report

test('data/calibration/gate1-raw-report.json and the summary are current', () => {
  const committed = JSON.parse(readFileSync(join(GATE1_OUT_DIR, GATE1_RAW_REPORT_FILE), 'utf8'));
  assert.deepEqual(committed, JSON.parse(JSON.stringify(rep)), 're-run node src/calibration/gate1Raw.ts');
  assert.equal(readFileSync(join(GATE1_OUT_DIR, GATE1_RAW_SUMMARY_FILE), 'utf8'), renderGate1RawMarkdown(rep));
});
