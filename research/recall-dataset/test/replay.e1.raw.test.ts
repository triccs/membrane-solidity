// E1 replays on the owner's raw pull (src/replay/e1.ts, E1_REPLAY_INPUT_TIER = 'raw', release 0.2.2):
//   1. every census_compat replay row is evidence.json's row (counts and sale minute exactly, USD to the published cent),
//      with the included set equal (no excluded-flag flip);
//   2. the mechanism correction splits into buckets whose deltas add up to the total, and each bucket's mechanism is
//      shown by a counterfactual: switch the named rule off (the fee legs) and the difference goes away;
//   3. the committed release (data/replays.csv.gz, MANIFEST.json) holds these rows.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createReadStream, readFileSync } from 'node:fs';
import { createGunzip } from 'node:zlib';
import { createInterface } from 'node:readline';
import { join } from 'node:path';
import {
  E1_CORRECTION_BUCKETS, E1_REPLAY_INPUT_TIER, e1CorrectionBucket, e1SpecConfig, feeFreeSpecRun, runE1,
} from '../src/replay/e1.ts';
import type { SpecCensusExtra } from '../src/replay/e1.ts';
import { censusKey, loadCensus } from '../src/calibration/censusData.ts';
import type { CensusRunRow } from '../src/calibration/gate1.ts';
import { parseCsv } from '../src/sources/oct10.ts';
import { resolveSalt, walletHash } from '../src/sources/util.ts';
import { fmtNum } from '../src/replay/io.ts';
import { generatedMissing } from './_generated.ts';

const files = loadCensus();
const gridCount = files.prices.columns.ethOracle.length;
const o = runE1(1_791_144_000, { files, withGate1: false, env: {} });
const { salt } = resolveSalt({});
const keyOf = (r: CensusRunRow): string => `${r.row.chain}:${walletHash(r.row.user, salt)}`;
const byWorkedKey = (k: string): CensusRunRow => {
  const r = o.runRows.find((x) => keyOf(x) === k);
  assert.ok(r, `worked row ${k} not found`);
  return r;
};
const cents = (x: number): number => +x.toFixed(2);
const pubBy = new Map(files.evidence.cohort.map((p) => [censusKey(p), p]));

test('the replays run on the raw pull, in evidence.json\'s cohort order', () => {
  assert.equal(E1_REPLAY_INPUT_TIER, 'raw');
  assert.equal(o.runRows.length, files.evidence.cohort.length);
  assert.deepEqual(o.runRows.map((r) => r.key), files.evidence.cohort.map((p) => censusKey(p)));
  // Raw rows are unrounded: at least one debt is not a whole number of cents (the committed rebuild's always is).
  assert.ok(o.runRows.some((r) => r.input.walk.debtUsd !== cents(r.input.walk.debtUsd)));
});

test('every census_compat replay row equals its evidence.json row (2,350 rows, 1,751 included, 0 excluded-flag flips)', () => {
  const p = o.parity;
  assert.equal(p.rows, 2_350);
  assert.equal(p.rowsEqual, 2_350);
  assert.equal(p.includedRows, 1_751);
  assert.equal(p.publishedIncludedRows, 1_751);
  assert.equal(p.includedRowsEqual, 1_751);
  assert.equal(p.excludedFlagFlips, 0);
  assert.ok(Object.values(p.mismatches).every((n) => n === 0));
  assert.ok(p.maxCentDistanceUsd < 0.005);
  // The replay rows carry the run (not just the summary): each census_compat row, joined to evidence.json by account.
  const cc = o.replays.filter((r) => r.mechanism === 'census_compat');
  assert.equal(cc.length, o.runRows.length);
  let included = 0;
  o.runRows.forEach((rr, i) => {
    const row = cc[i]!;
    const pub = pubBy.get(rr.key)!;
    assert.equal(row.n_calls, pub.sales);
    assert.equal(cents(row.exposed_usd), pub.membraneClosedUsd);
    assert.equal(cents(row.r_liq_usd as number), pub.membraneOneRepayUsd);
    assert.equal(row.t_sale_ts, pub.closedAtIndex === null ? null : pub.t0Ts + pub.closedAtIndex * 60);
    // The written value (12 significant digits, io.ts) still rounds to the published cent.
    assert.equal(cents(fmtNum(row.exposed_usd, 't')), pub.membraneClosedUsd);
    if (!pub.excluded) included++;
    assert.equal(rr.census.excluded, pub.excluded);
  });
  assert.equal(included, 1_751);
  // Σ of the rows' own cents is evidence.json's headline; Σ unrounded differs by the census's per-row rounding.
  assert.equal(p.centsSumUsd, 54_161_185.13);
  assert.equal(p.publishedHeadlineUsd, 54_161_185.13);
  assert.equal(cents(p.unroundedSumUsd), 54_161_184.99);
});

test('positions are built on the raw rows (size = unrounded debt, line = unrounded LT)', () => {
  const aave = o.positions;
  assert.equal(aave.length, 2_350);
  const byKey = new Map(o.runRows.map((r) => [`EV-1:aave:${{ mainnet: 1, arbitrum: 42161, optimism: 10, base: 8453 }[r.row.chain]}:${walletHash(r.row.user, salt)}`, r]));
  for (const p of aave) {
    const r = byKey.get(p.position_key)!;
    assert.ok(r, p.position_key);
    assert.equal(p.size_usd, r.row.debtUsd);
    assert.equal(p.lltv_or_lt, r.row.liqLine);
  }
});

test('mechanism buckets: exhaustive, and their deltas add up to the mechanism correction', () => {
  const c = o.correction;
  assert.deepEqual(c.buckets.map((b) => b.bucket), [...E1_CORRECTION_BUCKETS]);
  assert.equal(c.buckets.reduce((a, b) => a + b.rows, 0), c.includedRows);
  assert.ok(Math.abs(c.buckets.reduce((a, b) => a + b.deltaUsd, 0) - c.deltaUsd) < 0.05);
  assert.equal(c.deltaUsd, o.summary.deltaClosedUsd);
  assert.equal(c.buckets.find((b) => b.bucket === 'equal')!.deltaUsd, 0);
  // The lock bucket alone is larger than the whole correction: the extra sales offset part of it.
  const lock = c.buckets.find((b) => b.bucket === 'monotone_lock')!;
  assert.ok(lock.deltaUsd < c.deltaUsd);
  assert.ok(c.buckets.find((b) => b.bucket === 'extra_sales')!.deltaUsd > 0);
  // "other" stays small: what this release does not attribute is under 0.1% of the correction.
  assert.ok(Math.abs(c.buckets.find((b) => b.bucket === 'other')!.deltaUsd) < 0.001 * Math.abs(c.deltaUsd));
  for (const rr of o.runRows.filter((r) => !r.census.excluded)) assert.ok(E1_CORRECTION_BUCKETS.includes(e1CorrectionBucket(rr)));
});

/** The negative control: the same spec run with the fee legs off (liqFee 0, stipend 0, keeper ramp 0), e1.ts feeFreeSpecRun. */
const feeFree = (rr: CensusRunRow) => feeFreeSpecRun(rr.input, gridCount);
const bucket = (id: string) => o.correction.buckets.find((b) => b.bucket === id)!;

test('monotone_lock: the ramp + liqFee exceed 1/L − 1 at the revert; with the fee legs off the same call sells what the census sells', () => {
  const l = o.correction.lock!;
  assert.equal(l.rows, 22);
  assert.equal(l.haircutAboveBoundRows, l.rows, 'every lock row: ramp + liqFee > 1/L − 1 at its first call');
  assert.equal(l.flatPathRows, 20);
  assert.equal(l.censusSoldAtT0Rows, l.rows, 'the census sells every lock row at t0');
  assert.equal(l.noDelayRows, 0, 'every lock row is delayed-class (line ≤ 90%), so the ramp reference is T = M·1.04');
  const w = l.largest;
  assert.equal(w.collSymbol, 'AAVE');
  assert.ok(w.rampRate + 0.01 > w.haircutBound);
  assert.ok(Math.abs(w.haircutBound - (1 / w.revertLtv - 1)) < 1e-12);
  const rr = byWorkedKey(w.key);
  const ex = rr.engine.extra as unknown as SpecCensusExtra;
  assert.equal(rr.engine.outcome, 'held-raised-ltv-lock');
  assert.ok(ex.raisedLtvRevertLtvs.length > 0);
  // Negative control: no fee legs → no haircut → the sale cannot raise D/C, commits, and closes the census amount (the
  // price is held on this no-series row, so one grid minute of latency does not move it).
  const r0 = feeFree(rr);
  assert.equal(r0.raisedLtvReverts, 0);
  assert.ok(Math.abs(r0.closedUsd - rr.census.closedUsd) < 1e-6 * rr.census.closedUsd, `${r0.closedUsd} vs ${rr.census.closedUsd}`);
  // Across the bucket: every lock row sells once the fee legs are off, and the gap to the census all but disappears.
  assert.equal(l.feeFreeSellRows, l.rows);
  const b = bucket('monotone_lock');
  assert.ok(Math.abs(l.feeFreeClosedUsd - b.censusClosedUsd) < 0.001 * b.censusClosedUsd, `${l.feeFreeClosedUsd} vs ${b.censusClosedUsd}`);
});

test('fee_first_bad_debt: the sale is the census sale minus the fees; with the fee legs off the shortfall goes away', () => {
  const f = o.correction.feeFirst!;
  assert.equal(f.rows, 145);
  const w = f.largest;
  assert.ok(w.ltv0 >= 1, 'the largest starts underwater');
  assert.ok(Math.abs(w.specClosedUsd - (w.censusClosedUsd - w.specFeesUsd)) < 0.01, 'sale = census sale − fees');
  assert.ok(w.specBadDebtUsd > 0);
  const rr = byWorkedKey(w.key);
  const r0 = feeFree(rr);
  assert.ok(Math.abs(r0.closedUsd - rr.census.closedUsd) < 1e-6 * rr.census.closedUsd, `${r0.closedUsd} vs ${rr.census.closedUsd}`);
  // Across the bucket: with the fee legs off most rows sell the census amount and over 90% of the shortfall goes away;
  // the bad debt left is the underwater rows' debt above their collateral value.
  const b = bucket('fee_first_bad_debt');
  assert.ok(f.feeFreeCensusAmountRows > 0.8 * f.rows, `${f.feeFreeCensusAmountRows}/${f.rows}`);
  assert.ok(b.censusClosedUsd - f.feeFreeClosedUsd < 0.1 * (b.censusClosedUsd - b.specClosedUsd));
  assert.ok(f.feeFreeBadDebtUsd < b.specBadDebtUsd);
  // Every row of the bucket ends in a full close with bad debt (the collateral ran out before the debt did).
  for (const r of o.runRows.filter((x) => !x.census.excluded && e1CorrectionBucket(x) === 'fee_first_bad_debt')) {
    assert.ok((r.engine.extra as unknown as SpecCensusExtra).badDebtUsd > 0.005);
    assert.ok(r.engine.closedUsd < r.census.closedUsd);
  }
});

test('extra_sales: without the fee collateral the first sale lands at B; with it, above M, and the keeper sells again', () => {
  const x = o.correction.extraSales!;
  assert.equal(x.rows, 40);
  assert.equal(x.firstLandingAboveLineRows, 34);
  const s = x.largest.firstSale;
  assert.ok(Math.abs(s.landingNoFeeLtv - s.B) < 1e-9, `(D − R)/(C − R) = ${s.landingNoFeeLtv} vs B ${s.B}`);
  const withFees = (s.debtPreUsd - s.repaidUsd) / (s.collateralPreUsd - s.repaidUsd - s.feesUsd);
  assert.ok(Math.abs(withFees - s.landingLtv) < 1e-9, `(D − R)/(C − R − fees) = ${withFees} vs ${s.landingLtv}`);
  assert.ok(s.landingLtv > s.M);
  assert.ok(x.largest.specSales > x.largest.censusSales);
  // Negative control: the fee-free run's first sale lands at B, below M.
  const r0 = feeFree(byWorkedKey(x.largest.key));
  const first = r0.result.calls.map((c) => c.outcome).find((c) => !c.reverted && c.kind === 'sell')!;
  assert.ok(Math.abs((first.landingLtv as number) - first.B) < 1e-9);
  assert.ok((first.landingLtv as number) < first.M);
  // Across the bucket: with the fee legs off nearly every row sells no more times than the census, and the extra amount
  // all but disappears.
  const b = bucket('extra_sales');
  assert.ok(x.feeFreeSameSalesRows >= x.rows - 1, `${x.feeFreeSameSalesRows}/${x.rows}`);
  assert.ok(Math.abs(x.feeFreeClosedUsd - b.censusClosedUsd) < 0.01 * (b.specClosedUsd - b.censusClosedUsd));
});

test('timer_open_at_grid_end: every row is armed when the census grid ends; most have less grid than the 8 h window', () => {
  const t = o.correction.timer!;
  assert.equal(t.windowMinutes, 480);
  assert.equal(t.armedRows, t.rows);
  assert.equal(t.rows, 48);
  assert.equal(t.gridMinutesBelowWindowRows, 40);
  const cfg = e1SpecConfig('delayed_w04', 0.8);
  assert.equal(cfg.delayS, 28_800);
});

test('worked keys and flips carry salted hashes only', () => {
  const c = o.correction;
  for (const k of [c.lock!.largest.key, c.feeFirst!.largest.key, c.extraSales!.largest.key]) {
    assert.ok(!/0x[0-9a-fA-F]{40}/.test(k), k);
    assert.match(k, /^[a-z]+:[0-9a-f]{64}$/);
  }
});

// ---- the committed release ----

const DATA = join(import.meta.dirname, '..', 'data');

async function committedCensusCompatRows(): Promise<Map<string, Record<string, string>>> {
  const rl = createInterface({ input: createReadStream(join(DATA, 'replays.csv.gz')).pipe(createGunzip()), crlfDelay: Infinity });
  let header: string[] | null = null;
  const out = new Map<string, Record<string, string>>();
  for await (const line of rl) {
    if (header === null) { header = parseCsv(line)[0]!; continue; }
    if (!line.includes(',census_compat,')) continue;
    const rec = parseCsv(line)[0]!;
    const row: Record<string, string> = {};
    header.forEach((h, i) => { row[h] = rec[i] ?? ''; });
    if (row.event_id === 'EV-1' && row.mechanism === 'census_compat') out.set(row.replay_id!, row);
  }
  return out;
}

test('the committed release: MANIFEST says raw, and every committed census_compat row rounds to evidence.json\'s cents', { timeout: 120_000, skip: generatedMissing() }, async () => {
  const m = JSON.parse(readFileSync(join(DATA, 'MANIFEST.json'), 'utf8')) as {
    release: string; stats: { e1: { replay_input_tier: string } }; validations: { e1_census_parity: { rowsEqual: number; excludedFlagFlips: number } };
  };
  assert.equal(m.release, JSON.parse(readFileSync(join(DATA, '..', 'package.json'), 'utf8')).version);
  assert.equal(m.stats.e1.replay_input_tier, 'raw');
  assert.equal(m.validations.e1_census_parity.rowsEqual, 2_350);
  assert.equal(m.validations.e1_census_parity.excludedFlagFlips, 0);
  const rows = await committedCensusCompatRows();
  assert.equal(rows.size, 2_350);
  const cc = o.replays.filter((r) => r.mechanism === 'census_compat');
  o.runRows.forEach((rr, i) => {
    const mem = cc[i]!;
    const row = rows.get(mem.replay_id);
    assert.ok(row, `committed replays.csv.gz lacks ${mem.replay_id}: rebuild with npm run build`);
    const pub = pubBy.get(rr.key)!;
    assert.equal(Number(row.n_calls), pub.sales);
    assert.equal(cents(Number(row.exposed_usd)), pub.membraneClosedUsd);
    assert.equal(Number(row.exposed_usd), fmtNum(mem.exposed_usd, 't'), 'the committed row is this build\'s row');
  });
});
