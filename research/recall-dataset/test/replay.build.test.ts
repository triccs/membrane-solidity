// The build (src/replay/build.ts, io.ts): table writers, CLI arguments, and an end-to-end build from the committed chain
// tables on a small custom grid — files match the manifest, primary keys are unique, cells are scored, the dev salt is
// flagged, and the same timestamp gives byte-identical files.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { gunzipSync } from 'node:zlib';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { csvCell, estimateTableBytes, fileSha256, fmtNum, writeTable, GZIP_ABOVE_BYTES } from '../src/replay/io.ts';
import { buildDataset, parseArgs } from '../src/replay/build.ts';
import type { GridBlock } from '../src/replay/grid.ts';
import { E4_CLASS_POINTS } from '../src/replay/grid.ts';
import { cellKeyHash } from '../src/replay/rows.ts';
import { cellDimsOfRow } from '../src/replay/score.ts';
import type { E3GridBlock } from '../src/replay/e3.ts';

test('io formatting: nulls empty, quotes escaped, 12 significant digits, non-finite refused', () => {
  assert.equal(csvCell(null, 't'), '');
  assert.equal(csvCell('a,b', 't'), '"a,b"');
  assert.equal(csvCell('say "x"', 't'), '"say ""x"""');
  assert.equal(csvCell([1, 2], 't'), '"[1,2]"');
  assert.equal(csvCell(true, 't'), 'true');
  assert.equal(fmtNum(0.1 + 0.2, 't'), 0.3);
  assert.equal(fmtNum(123456789012345, 't'), 123456789012345);
  assert.equal(fmtNum(-0.0000000000001, 't'), -1e-13);
  assert.throws(() => fmtNum(Infinity, 't'), /non-finite/);
  assert.throws(() => csvCell(NaN, 't'), /non-finite/);
});

test('writeTable: CSV and JSONL with the same rows; sha256 of the bytes; gzip round-trips', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'rcd-io-'));
  try {
    const rows = [{ a: 1, b: 'x', c: null }, { a: 2.5, b: 'y,z', c: { k: 1 } }];
    const plain = await writeTable(dir, 't', ['a', 'b', 'c'], rows, { gzip: false });
    const csv = readFileSync(join(dir, 't.csv'), 'utf8');
    assert.equal(csv, 'a,b,c\n1,x,\n2.5,"y,z","{""k"":1}"\n');
    const jl = readFileSync(join(dir, 't.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    assert.deepEqual(jl, [{ a: 1, b: 'x', c: null }, { a: 2.5, b: 'y,z', c: { k: 1 } }]);
    for (const f of plain.files) assert.equal(f.sha256, fileSha256(join(dir, f.path)));
    await writeTable(dir, 'g', ['a', 'b', 'c'], rows, { gzip: false });
    const gz = await writeTable(dir, 'g', ['a', 'b', 'c'], rows, { gzip: true });
    assert.deepEqual(readdirSync(dir).filter((f) => f.startsWith('g.')).sort(), ['g.csv.gz', 'g.jsonl.gz']); // stale variant removed
    assert.equal(gz.files[0].path, 'g.csv.gz');
    assert.equal(gunzipSync(readFileSync(join(dir, 'g.csv.gz'))).toString('utf8'), csv);
    assert.equal(gz.files[0].sha256, fileSha256(join(dir, 'g.csv.gz')));
    await assert.rejects(writeTable(dir, 'bad', ['a', 'missing'], rows), /lacks column missing/);
    assert.ok(estimateTableBytes(['a'], new Array(1_000_000).fill({ a: 123456 }), 'e') > GZIP_ABOVE_BYTES);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('parseArgs: --ts is unix seconds; without it the CLI clock is used and recorded', () => {
  const a = parseArgs(['--ts=1791158400', '--grid=smoke', '--out=/tmp/x', '--no-gate1'], () => 1);
  assert.deepEqual(a, { buildTs: 1791158400, buildTsSource: 'argument', grid: 'smoke', outDir: '/tmp/x', withGate1: false });
  const b = parseArgs([], () => 42);
  assert.equal(b.buildTs, 42);
  assert.equal(b.buildTsSource, 'cli_clock');
  assert.equal(b.grid, 'release');
  assert.throws(() => parseArgs(['--ts=abc'], () => 1), /unix seconds/);
  assert.throws(() => parseArgs(['--grid=huge'], () => 1), /--grid/);
  assert.throws(() => parseArgs(['--frobnicate'], () => 1), /unknown argument/);
});

const TINY: readonly GridBlock[] = [{
  id: 'tiny', description: 'test', events: ['EV-4', 'EV-4s'], oracles: ['incumbent', 'membrane_esa_max15'],
  classes: [E4_CLASS_POINTS[1]!, E4_CLASS_POINTS[3]!], ltvMaps: ['same_buffer'], legs: ['master', 'carry'],
  policies: ['baseline', 'recall_to_B', 'commit_partial_recall_unpaid', 'carry_ban_12h'], sizes: [{ size: '1x', rank: 'only' }, { size: '10x', rank: 'last' }],
  fills: ['back'], tms: ['TM-unbound', 'TM-launch-1'], rates: 'all', kFirst: [12], kExp: [3600],
}];
const TINY_E3: readonly E3GridBlock[] = [{
  id: 'tiny_e3', description: 'test', classes: [E4_CLASS_POINTS[1]!], ltvMaps: ['same_buffer'], legs: ['master'], venues: ['aave_usdc', 'steakusdc'],
  fills: ['back'], rates: 'all', policies: ['baseline', 'recall_to_B'],
}];
const FILTER = (id: string): boolean => id.includes('/d0-1pp/') || id.includes('/d1-2pp/') || (id.startsWith('EV-3/') && id.endsWith('/d2-5pp/s1m-10m'));

function countLines(dir: string, path: string): number {
  const buf = readFileSync(join(dir, path));
  const s = (path.endsWith('.gz') ? gunzipSync(buf) : buf).toString('utf8');
  return s.split('\n').filter((l) => l.length > 0).length;
}

test('buildDataset on a tiny grid: chain inputs only, tables match MANIFEST, keys unique, dev salt flagged, deterministic', async () => {
  const a = mkdtempSync(join(tmpdir(), 'rcd-build-a-'));
  const b = mkdtempSync(join(tmpdir(), 'rcd-build-b-'));
  try {
    const opts = { buildTs: 1_791_158_400, buildTsSource: 'argument' as const, grid: 'smoke' as const, withGate1: false,
      blocks: TINY, e3Blocks: TINY_E3, clusterFilter: FILTER, env: {} };
    const r = await buildDataset({ ...opts, outDir: a });
    const m = r.manifest;
    assert.equal(m.release, '0.2.3');
    assert.equal(m.release, JSON.parse(readFileSync(join(import.meta.dirname, '..', 'package.json'), 'utf8')).version, 'DATASET_RELEASE = package.json version');
    assert.equal(m.build_ts, 1_791_158_400);
    assert.equal(m.grid.name, 'custom');
    assert.equal(m.rpc_calls, 0);
    assert.deepEqual(Object.keys(m.inputs.chain).sort(), ['e1', 'e3', 'e4']);
    for (const c of Object.values(m.inputs.chain)) assert.equal(c.canonical_mismatches, 0);
    assert.equal(m.wallet_hash_salt.source, 'dev');
    assert.equal(m.wallet_hash_salt.publishable, false);
    for (const [name, t] of Object.entries(m.tables)) {
      const csv = t.files.find((f) => f.path.includes('.csv'))!;
      assert.equal(countLines(a, csv.path), t.rows + 1, `${name} csv`);
      const jsonl = t.files.find((f) => f.path.includes('.jsonl'));
      if (jsonl) assert.equal(countLines(a, jsonl.path), t.rows, `${name} jsonl`);
      else assert.equal(t.dropped_jsonl, true, `${name}: no JSONL only when dropped`);
      for (const f of t.files) assert.equal(f.sha256, fileSha256(join(a, f.path)));
    }
    assert.ok(readdirSync(a).includes('RESULTS.md') && readdirSync(a).includes('MANIFEST.json'));
    assert.ok(m.tables.exit_curves!.rows > 0 && m.tables.transmuter_state!.rows === 6);
    assert.equal(new Set(r.replays.map((x) => x.replay_id)).size, r.replays.length);
    // Both E4 events, EV-3 and EV-1 rows; carry and TM-launch-1 rows; SALR on every feasible Membrane row of E4 / E3.
    for (const ev of ['EV-1', 'EV-3', 'EV-4', 'EV-4s'] as const) assert.ok(r.replays.some((x) => x.event_id === ev), ev);
    assert.ok(r.replays.some((x) => x.protocol === 'membrane' && x.return_leg === 'carry'));
    assert.ok(r.replays.some((x) => x.tm_scenario === 'TM-launch-1'));
    const mem = r.replays.filter((x) => x.protocol === 'membrane' && x.event_id !== 'EV-1' && !x.infeasible);
    assert.ok(mem.length > 0 && mem.every((x) => x.salr_bps !== null && x.calm_gap_bps_yr !== null));
    // No raw t0 address leaks: the subjects carry hashes only, and their position keys end in them.
    for (const s of r.e4.inputs.subjects) assert.ok(s.row.position_key.endsWith(s.row.wallet_hash));
    // Every E4 / E3 cell with a feasible member is scored (its MR-DESIGN siblings are in the grid), except the cells whose
    // ΔSALR and calm gap disagree in sign without holding days (E3).
    const e4h = r.hypotheses.filter((h) => h.hyp_id.startsWith('e4:'));
    assert.ok(e4h.length > 0);
    for (const h of e4h) {
      const res = JSON.parse(h.result) as { replays: number };
      if (res.replays > 0) assert.ok(['near_miss', 'miss'].includes(h.verdict), `${h.hyp_id} ${h.verdict} ${h.notes}`);
      else assert.equal(h.verdict, 'miss');
    }
    // --no-gate1: the spec rows of the mechanism correction alone, verdict n/a, on the replay inputs (tier raw, spec §7.1;
    // E1_REPLAY_INPUT_TIER = raw since 0.2.2); no census_compat row and no tier = committed row (that tier is gate 1's).
    const specRows = r.hypotheses.filter((h) => h.change === 'spec');
    assert.equal(specRows.length, 2350);
    assert.ok(specRows.every((h) => h.verdict === 'n/a' && h.tier === 'raw' && h.cell_key.startsWith('census:')));
    assert.ok(!r.hypotheses.some((h) => h.tier === 'committed' || h.change === 'census_compat'));
    assert.equal(m.validations.gate1_raw, null);
    assert.equal(m.validations.e1_tier_change, null, 'the 0.2.1 comparison needs the committed run (gate 1)');
    assert.equal((m.validations.e1_census_parity as { rowsEqual: number }).rowsEqual, 2350, 'parity is a replay check: it runs without gate 1');
    assert.equal((m.stats.e1 as { replay_input_tier: string }).replay_input_tier, 'raw');
    assert.deepEqual(Object.keys(m.verdict_counts).filter((k) => k.startsWith('gate1:')), ['gate1:raw:spec']);
    // E1 Morpho (e1morpho.ts): observed Liquidate rows and E = 0 counterparts, their positions, venues and EV-1 oracle path.
    const e1mInc = r.replays.filter((x) => x.event_id === 'EV-1' && x.protocol === 'morpho');
    const e1mMem = r.replays.filter((x) => x.event_id === 'EV-1' && x.protocol === 'membrane' && x.cluster_id.startsWith('EV-1/morpho/'));
    assert.equal(e1mInc.length, r.e1m.positionRows.length);
    assert.equal(e1mInc.length + e1mMem.length, r.e1m.replays.length);
    assert.ok(e1mMem.length > 0 && e1mMem.every((x) => x.recalled_usd === 0 && x.p_over_d === 0 && x.venue_id === 'none'));
    for (const p of r.e1m.positionRows) assert.ok(r.e1.positions.every((q) => q.position_key !== p.position_key));
    const posKeys = new Set(readFileSync(join(a, 'positions.csv'), 'utf8').split('\n').map((l) => l.split(',')[0]));
    for (const p of r.e1m.positionRows) assert.ok(posKeys.has(p.position_key), 'E1 Morpho positions are written');
    assert.ok(m.tables.oracle_paths!.rows > 0 && r.e1m.paths.length === 1);
    assert.equal((m.stats.e1 as { morpho_replays: number }).morpho_replays, r.e1m.replays.length);
    const e1h = r.hypotheses.filter((h) => h.hyp_id.startsWith('e1:'));
    assert.equal(e1h.length, r.e1.usdLoopCells.length + r.e1m.usdLoopCells.length);
    assert.ok(e1h.every((h) => h.verdict === 'incomplete' || h.verdict === 'miss'), 'no E1 SALR or calm history: incomplete, or miss when every member is infeasible');
    // The owner's files against data/chain/e1 (calibration/oct10Crosscheck.ts): no unexplained difference.
    assert.equal((m.validations.oct10_crosscheck as { unexplained: number }).unexplained, 0);
    assert.ok(m.inputs.owner['inputs/oct10']!.files.length === 3 && m.inputs.owner['inputs/oct10']!.files.every((f) => f.verified));
    // The spec now names release 0.2.0's schema extensions (A57); three gaps remain: two from the E1 Morpho rows, and (audit 5)
    // recall_to_cure sized after the cure-lane fees where spec §8.2 sizes it to R_cure, a recorded deviation.
    assert.equal(m.shared_schema_gaps.length, 3);
    assert.equal(m.shared_schema_gaps.filter((g) => /^EV-1 Morpho|^oracle_paths PK/.test(g)).length, 2);
    assert.ok(m.shared_schema_gaps.some((g) => g.startsWith('policy_scenario = recall_to_cure: spec §8.2 sizes it to R_cure') && /not the smallest ask that cures at the call/.test(g)),
      'the recall_to_cure sizing deviation is recorded');
    assert.ok(m.shared_schema_gaps_closed.length > 0);
    // No clear wallet address in any written table or in MANIFEST (the owner's CSVs carry them; the tables must not).
    const clear = new Set(r.e1m.events.flatMap((e) => [e.csv.borrower.toLowerCase(), e.csv.caller.toLowerCase()]));
    for (const f of ['positions.csv', 'MANIFEST.json']) {
      const txt = readFileSync(join(a, f), 'utf8').toLowerCase();
      for (const w of clear) assert.ok(!txt.includes(w.slice(2)), `${f} leaks a wallet`);
    }
    assert.ok(m.tables.positions!.columns.includes('venue_id'));
    assert.ok(r.replays.filter((x) => x.return_leg === 'carry' && !x.infeasible).every((x) => x.bond_required_usd !== null));
    assert.ok(m.proxies.some((p) => p.id === 'venue_liquidity_held') && m.proxies.some((p) => p.id === 'provenance_slot_estimated'));
    const res = readFileSync(join(a, 'RESULTS.md'), 'utf8');
    for (const h of ['## What changed from 0.2.2', '## What changed from 0.2.1 to 0.2.2', '## What changed from 0.2.0 to 0.2.1',
      '## Recall ask: full debt (master today) vs to B (owner direction, not built)', '### Where the two asks cure differently', '## What changed from 0.1.0', '## E3 ', '## Clean-story test', '## E1 ', '### Morpho USD loops',
      '### The owner\'s raw pull against the E1 chain pull', '## What is proxied', '## What is still missing']) assert.ok(res.includes(h), h);
    assert.ok(!res.includes('E1 `tier = raw`:'), 'the raw tier is no longer missing');
    // E1 replays are on the raw inputs and every E1 conclusion is in claim form (owner, 2026-10-05).
    assert.ok(!res.includes('on the committed inputs'), 'no E1 sentence puts the replays on the committed inputs');
    assert.ok(res.includes('### Replay inputs: the owner\'s raw pull'));
    for (const label of ['**Claim.**', '**How / why:**', '**Evidence:**', '**Refuted if:**', '**Does not show:**']) assert.ok(res.includes(label), label);
    // Matched is not equal (regression: 0.2.1 said the owner's files "equal" the chain pull on every row both hold).
    assert.ok(!res.includes('The owner\'s files equal the E1 chain pull'));
    assert.ok(res.includes('Aave 808/902 rows equal in every field, 94 differ by rule'), 'the In-short line counts rows by field equality');
    // (The per-run seed audit is in the gate 1 tier = raw text, which this build skips: calibration.gate1Raw.test.ts.)
    // E1 Morpho times are per block: the line point breaches at 22:04:23Z and sells one block later; the Base row's LTV
    // is at the post-accrual debt (0.8600, not 0.8548).
    assert.ok(res.includes('price() at every block of EV-1'));
    assert.ok(!res.includes('22:05:59Z') && !res.includes('0.8548'));
    assert.ok(!/FORK_URL/.test(res));
    // recall_to_B (OQ-18, owner direction 2026-10-05, not built): every recall_to_B row has a baseline twin whose cell_key
    // differs only in policy_scenario (score.ts cellDimsOfRow → rows.ts cellKeyHash), on E4 and E3, both sides.
    const toB = r.replays.filter((x) => x.policy_scenario === 'recall_to_B');
    assert.ok(toB.some((x) => x.event_id === 'EV-3') && toB.some((x) => x.event_id === 'EV-4s') && toB.some((x) => x.size_line === '10x'));
    const baseCells = new Set(r.replays.filter((x) => x.policy_scenario === 'baseline').map((x) => x.cell_key));
    for (const x of toB) assert.ok(baseCells.has(cellKeyHash(cellDimsOfRow({ ...x, policy_scenario: 'baseline' }))), x.replay_id);
    assert.ok(res.includes('owner direction 2026-10-05') && res.includes('not built'));
    assert.ok(m.label_counts['owner_direction_2026-10-05_not_built']! > 0);
    // Same inputs, same timestamp → byte-identical files.
    const r2 = await buildDataset({ ...opts, outDir: b });
    for (const [name, t] of Object.entries(r2.manifest.tables)) {
      assert.deepEqual(t.files.map((f) => f.sha256), m.tables[name]!.files.map((f) => f.sha256), name);
    }
    assert.equal(readFileSync(join(a, 'RESULTS.md'), 'utf8'), readFileSync(join(b, 'RESULTS.md'), 'utf8'));
    assert.equal(readFileSync(join(a, 'MANIFEST.json'), 'utf8'), readFileSync(join(b, 'MANIFEST.json'), 'utf8'));
  } finally {
    rmSync(a, { recursive: true, force: true });
    rmSync(b, { recursive: true, force: true });
  }
});
