// E1 replay (src/replay/e1.ts): the spec mechanism on the oct10 census rows (E = 0), the mechanism correction against
// census_compat, the USD-loop / cross-asset grouping, and the privacy rule on per-wallet rows.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { E1_NO_DELAY_ABOVE, e1Group, e1WindowClass, makeSpecCensusEngine, runE1 } from '../src/replay/e1.ts';
import type { SpecCensusExtra } from '../src/replay/e1.ts';
import { censusKey, loadCensus } from '../src/calibration/censusData.ts';
import type { CensusRunRow } from '../src/calibration/gate1.ts';
import { rawCensusRunRow } from '../src/calibration/gate1Raw.ts';
import { runRawCensus } from '../src/calibration/rawCensus.ts';
import type { RawCensusRow } from '../src/calibration/rawCensus.ts';
import { loadOct10Aave, loadOct10Rounds } from '../src/sources/oct10.ts';
import { LIQ_FEE_DEPLOY } from '../src/membrane/params.ts';

const files = loadCensus();
const gridCount = files.prices.columns.ethOracle.length;
// The replay inputs (E1_REPLAY_INPUT_TIER = raw): the census input-stage port on the owner's raw pull.
const rawRows = runRawCensus(loadOct10Aave(), loadOct10Rounds(), files.prices).headline;
/** The spec engine and census_compat on the raw rows that pass `filter` (the replay code path, e1.ts e1RawRunRows). */
function rawRuns(filter: (r: RawCensusRow) => boolean): CensusRunRow[] {
  const engine = makeSpecCensusEngine(gridCount);
  return rawRows.filter(filter).map((r) => rawCensusRunRow({ key: censusKey(r), ours: r }, files.prices, engine));
}

test('window class by the row\'s line: no-delay only above the 90% cap (w = 0 when cap > 90%)', () => {
  assert.equal(E1_NO_DELAY_ABOVE, 0.9);
  assert.equal(e1WindowClass(0.95), 'no_delay');
  assert.equal(e1WindowClass(0.9), 'delayed_w04');
  assert.equal(e1WindowClass(0.83), 'delayed_w04');
});

test('groups: USD-yielding collateral is a loop, stables are not, everything else is cross-asset (rung 5)', () => {
  assert.equal(e1Group({ collSymbol: 'sUSDe' }), 'usd_loop');
  assert.equal(e1Group({ collSymbol: 'PT-sUSDE-25SEP2025' }), 'usd_loop');
  assert.equal(e1Group({ collSymbol: 'USDC' }), 'stable_other');
  assert.equal(e1Group({ collSymbol: 'WETH' }), 'cross_asset');
  assert.equal(e1Group({ collSymbol: 'ARB' }), 'cross_asset');
});

test('the sUSDe/USDC loop is locked by the monotone check under the spec mechanism (OQ-12), by hand', () => {
  const [r] = rawRuns((x) => x.collSymbol === 'sUSDe');
  const ex = r.engine.extra as unknown as SpecCensusExtra;
  const L = r.input.walk.debtUsd / r.input.walk.collateralUsd;
  const M = r.input.walk.line;
  const T = M * 1.04;
  assert.equal(ex.windowClass, 'delayed_w04');
  assert.ok(L > T, 'past the immediate threshold at t0');
  // Delayed-mode ramp is measured from T; ramp + liqFee per repaid dollar exceeds the monotone bound 1/L − 1.
  const ramp = Math.min((L - T) / L, 0.2);
  assert.ok(ramp + LIQ_FEE_DEPLOY > 1 / L - 1);
  assert.equal(r.engine.outcome, 'held-raised-ltv-lock');
  assert.equal(r.engine.sales, 0);
  assert.ok(ex.raisedLtvRevertLtvs.length > 0);
  assert.equal(ex.flatPath, true); // the census has no sUSDe series
  assert.equal(r.census.outcome, 'sold-at-t0');
  assert.ok(r.delta.closedUsd < -49_000);
});

test('a line above 90% runs the no-delay class; at expiry the spec sells 2 steps after the census, earlier only after a census re-arm (B9)', () => {
  const rows = rawRuns((x) => !x.excluded && x.liqLine > 0.9);
  assert.ok(rows.length >= 1);
  for (const r of rows) assert.equal((r.engine.extra as unknown as SpecCensusExtra).windowClass, 'no_delay');
  const delayed = rawRuns((x) => !x.excluded && x.outcome === 'sold-at-expiry' && x.priced);
  assert.ok(delayed.length > 50);
  let plusTwo = 0;
  let earlier = 0;
  for (const r of delayed) {
    if (r.engine.outcome !== 'sold-at-expiry' || r.engine.closedAtIndex === null || r.census.closedAtIndex === null) continue;
    const d = r.engine.closedAtIndex - r.census.closedAtIndex;
    // Same episode: the spec keeper arms one grid step later (k_first) and sells at the first step ≥ W + k_exp after
    // arming, so two steps after the census.
    if (d === 2) plusTwo++;
    // Earlier: the census cleared its timer the minute the LTV recovered and re-armed later (curePath.ts:178-183); the
    // spec timer clears only inside a call (B9), so the first timer expires first. Such a row breached more than once.
    if (d < 0) { earlier++; assert.ok(r.census.breaches > 1, `${r.key}: earlier spec sale without a census re-arm`); }
  }
  assert.ok(plusTwo > 90, `plusTwo ${plusTwo}`);
  assert.ok(earlier >= 1);
});

test('runE1: two replays per census row, spec rows logged as n/a mechanism corrections, wallets hashed', () => {
  const o = runE1(1_791_158_400, { files, withGate1: false });
  const n = files.evidence.cohort.length;
  assert.equal(o.runRows.length, n);
  assert.equal(o.replays.length, 2 * n);
  assert.equal(o.positions.length, n);
  assert.equal(new Set(o.positions.map((p) => p.position_key)).size, n);
  assert.equal(new Set(o.replays.map((r) => r.replay_id)).size, 2 * n);
  assert.equal(o.hypotheses.length, n);
  for (const h of o.hypotheses) {
    assert.equal(h.change, 'spec');
    assert.equal(h.verdict, 'n/a');
    // --no-gate1 writes the mechanism correction on the replay inputs, which are the raw pull (E1_REPLAY_INPUT_TIER).
    assert.equal(h.tier, 'raw');
    assert.equal(h.rung, 0);
    assert.ok(!/0x[0-9a-fA-F]{40}/.test(h.cell_key) && !/0x[0-9a-fA-F]{40}/.test(h.hyp_id));
  }
  const raw = new Set(files.evidence.cohort.map((r) => r.user.toLowerCase().slice(2)));
  for (const p of o.positions.slice(0, 200)) assert.ok(!raw.has(p.wallet_hash));
  assert.equal(o.usdLoopCells.length, 1);
  assert.equal(o.byGroup.usd_loop.rows, 2);
  assert.ok(o.byGroup.cross_asset.rows > 2000);
  const spec = o.replays.filter((r) => r.mechanism === 'spec');
  assert.ok(spec.every((r) => r.recalled_usd === 0 && r.p_over_d === 0 && r.proxy_err_usd !== null));
  const cc = o.replays.filter((r) => r.mechanism === 'census_compat');
  assert.ok(cc.every((r) => r.keeper_fee_usd === 0 && r.protocol_fee_usd === 0 && r.window_class === 'delayed_w04'));
  // The census closes more on the included rows than the spec mechanism (the OQ-12 lock outweighs the extra sales).
  assert.ok(o.summary.censusClosedUsd > o.summary.engineClosedUsd);
  // Raw-tier value, derived: census_compat on the raw pull is the census's unrounded walk, so its included set is
  // evidence.json's (1,751 rows) and Σ closed is evidence.json's headline before the census rounds each row to cents.
  // evidence.json publishes Σ of the rounded rows, $54,161,185.13; Σ of the unrounded rows is $54,161,184.994868, so
  // r2 gives $54,161,184.99. (Release 0.2.1 pinned $54,161,136.76: the committed rebuild, 1,749 rows; see the gate 1 test.)
  const pub = files.evidence.cohort.filter((r) => !r.excluded);
  assert.equal(o.summary.includedRows, pub.length);
  assert.equal(o.summary.includedRows, 1_751);
  const headline = (files.evidence.meta as { cureModel: { headline: { membraneClosedUsd: number } } }).cureModel.headline.membraneClosedUsd;
  assert.equal(headline, 54_161_185.13);
  const centsOfRows = Math.round(o.runRows.filter((r) => !r.census.excluded).reduce((a, r) => a + Math.round(r.census.closedUsd * 100), 0)) / 100;
  assert.equal(centsOfRows, headline, 'Σ of the census\'s own per-row cents = the published headline');
  assert.equal(o.summary.censusClosedUsd, 54_161_184.99);
  assert.ok(Math.abs(headline - o.summary.censusClosedUsd - 0.14) < 1e-6, 'the $0.14 is per-row cent rounding, not a mismatch');
});

test('runE1 with gate 1: both tiers, two rows per census row per tier; committed verdict = rounding envelope, raw verdict = the 1e-9 rule', () => {
  const o = runE1(1_791_158_400, { files, withGate1: true, env: {} });
  const n = files.evidence.cohort.length;
  const by: Record<string, number> = {};
  for (const h of o.hypotheses) by[`${h.tier}:${h.change}`] = (by[`${h.tier}:${h.change}`] ?? 0) + 1;
  assert.deepEqual(by, { 'committed:census_compat': n, 'committed:spec': n, 'raw:census_compat': n, 'raw:spec': n });
  assert.equal(new Set(o.hypotheses.map((h) => h.hyp_id)).size, 4 * n, 'committed and raw ids never collide');
  // Each tier writes its pair with one cell_key per census row; both tiers key the same rows, with hashed wallets.
  const keysOf = (tier: string): Set<string> => new Set(o.hypotheses.filter((h) => h.tier === tier).map((h) => h.cell_key));
  assert.deepEqual([...keysOf('raw')].sort(), [...keysOf('committed')].sort());
  assert.equal(keysOf('raw').size, n);
  assert.ok(o.hypotheses.every((h) => !/0x[0-9a-fA-F]{40}/.test(h.cell_key) && !/0x[0-9a-fA-F]{40}/.test(h.hyp_id) && h.rung === 0));
  // tier = committed: the verdict is the rounding envelope (spec §7.1 / §8.2); the literal verdict is in result.
  const cc = o.hypotheses.filter((h) => h.tier === 'committed' && h.change === 'census_compat');
  for (const h of cc) assert.equal(h.verdict, (JSON.parse(h.result) as { verdict_envelope: string }).verdict_envelope);
  assert.equal(cc.filter((h) => h.verdict === 'pass').length, o.gate1!.rows.verdictEnvelopePass);
  assert.ok(cc.filter((h) => (JSON.parse(h.result) as { verdict_literal: string }).verdict_literal === 'pass').length < n);
  // tier = raw: every row passes the raw rule and the literal rule; the spec rows carry specExtra (keys aligned).
  const rc = o.hypotheses.filter((h) => h.tier === 'raw' && h.change === 'census_compat');
  assert.ok(rc.every((h) => h.verdict === 'pass'));
  assert.ok(rc.every((h) => { const p = JSON.parse(h.result) as { verdict_raw_rule: string; verdict_literal: string }; return p.verdict_raw_rule === 'pass' && p.verdict_literal === 'pass'; }));
  const rs = o.hypotheses.filter((h) => h.tier === 'raw' && h.change === 'spec');
  assert.ok(rs.every((h) => h.verdict === 'n/a'));
  for (const h of rs) assert.ok(['usd_loop', 'cross_asset', 'stable_other'].includes((JSON.parse(h.result) as { group: string }).group), 'specExtra keyed on the raw rows');
  const g = o.gate1Raw!;
  assert.equal(g.manifest.tier, 'raw');
  assert.equal(g.manifest.reproduction.byteIdentical, true);
  assert.equal(g.manifest.verdicts.rawRule.gate, 'pass');
  assert.equal(g.manifest.verdicts.literal.gate, 'pass');
  assert.ok(g.manifest.inputs.every((f) => f.verified));
  // The mechanism correction on the raw inputs is summarized from the same spec rows the hypotheses hold.
  const mc = g.manifest.mechanismCorrection!;
  assert.equal(mc.rows, n);
  assert.equal(mc.includedRows, files.evidence.cohort.filter((r) => !r.excluded).length, 'the raw tier includes exactly the published rows');
  let changed = 0;
  for (const h of rs) {
    const p = JSON.parse(h.result) as { census_compat: { excluded: boolean }; delta: { closedUsd: number } };
    if (!p.census_compat.excluded && Math.abs(p.delta.closedUsd) > 0.005) changed++;
  }
  assert.equal(changed, mc.rowsClosedChanged);
  // The replays run on the raw inputs (E1_REPLAY_INPUT_TIER = raw): the tier = raw spec rows in hypotheses and the replay
  // rows are the same runs, so their summaries are equal to the cent.
  for (const k of ['includedRows', 'censusClosedUsd', 'engineClosedUsd', 'deltaClosedUsd', 'rowsClosedChanged', 'rowsFirstSaleMoved', 'rowsSoldOnlyByOne'] as const) {
    assert.equal(o.summary[k], mc[k], k);
  }
  assert.equal(o.summary.censusClosedUsd, 54_161_184.99);
  assert.equal(o.summary.engineClosedUsd, 28_643_162.85);
  // Release 0.2.1 → 0.2.2 (e1TierChange), derived rather than pasted. The committed rebuild (0.2.1's replays) includes
  // 1,749 rows: two Arbitrum accounts with stable legs have a raw HF just below 1 that evidence.json writes as 1.000000,
  // so on the rounded inputs LT = HF·D/C equals ltv0 and the census rule ltv0 <= LT excludes them.
  const t = o.tierChange!;
  assert.equal(t.committed.censusClosedUsd, 54_161_136.76, '0.2.1 pin, kept as the "before" value');
  assert.equal(t.committed.engineClosedUsd, 28_643_122.91);
  assert.equal(t.committed.includedRows, 1_749);
  assert.equal(t.committed.excludedFlagFlips, 2);
  assert.equal(t.raw.excludedFlagFlips, 0);
  assert.equal(t.flips.length, 2);
  for (const f of t.flips) {
    assert.equal(f.chain, 'arbitrum');
    assert.equal(f.hfPublished, 1);
    assert.ok(f.hfRaw < 1 && f.hfRaw > 0.99999999, `raw HF ${f.hfRaw}`);
    assert.equal(f.ltv0Committed, f.lineCommitted, 'committed: ltv0 = LT exactly, so excluded');
    assert.ok(f.ltv0Raw > f.lineRaw, 'raw: ltv0 > LT, so included');
    assert.ok(f.includedRaw && !f.includedCommitted);
    assert.ok(!/0x[0-9a-fA-F]{40}/.test(f.key), 'salted key only');
  }
  // Census: +$48.23 = $38.73 on the two added rows ($29.74 + $8.99) + $9.51 of input rounding on the 1,749 common rows.
  const addC = t.flips.reduce((a, f) => a + f.censusClosedUsd, 0);
  const addS = t.flips.reduce((a, f) => a + f.specClosedUsd, 0);
  assert.equal(Math.round(addC * 100) / 100, 38.73);
  assert.equal(t.common.rows, 1_749);
  assert.equal(t.common.censusDeltaUsd, 9.51);
  assert.ok(Math.abs(t.raw.censusClosedUsd - t.committed.censusClosedUsd - (addC + t.common.censusDeltaUsd)) < 0.011);
  // Spec: +$39.94 = $26.82 on the two added rows + $13.12 on the common rows.
  assert.equal(Math.round(addS * 100) / 100, 26.82);
  assert.equal(t.common.specDeltaUsd, 13.12);
  assert.ok(Math.abs(t.raw.engineClosedUsd - t.committed.engineClosedUsd - (addS + t.common.specDeltaUsd)) < 0.011);
  // 266 → 268 rows change their closed amount: one added row (spec $17.83 vs census $29.74) and one common row that
  // crosses the $0.005 line on unrounded inputs; none changes only on the committed inputs.
  assert.equal(t.committed.rowsClosedChanged, 266);
  assert.equal(t.raw.rowsClosedChanged, 268);
  assert.equal(t.closedChangedOnlyRaw, 2);
  assert.equal(t.closedChangedOnlyCommitted, 0);
  // Three spec replay rows sell only on the raw inputs (the two added rows and one row near its line); a selling spec row
  // is bound_best, so MANIFEST proxy_counts.replays moves 3 rows from none to bound_best between 0.2.1 and 0.2.2.
  assert.equal(t.specSellsOnlyRaw, 3);
  assert.equal(t.specSellsOnlyCommitted, 0);
});
