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
  policies: ['baseline', 'commit_partial_recall_unpaid', 'carry_ban_12h'], sizes: [{ size: '1x', rank: 'only' }, { size: '10x', rank: 'last' }],
  fills: ['back'], tms: ['TM-unbound', 'TM-launch-1'], rates: 'all', kFirst: [12], kExp: [3600],
}];
const TINY_E3: readonly E3GridBlock[] = [{
  id: 'tiny_e3', description: 'test', classes: [E4_CLASS_POINTS[1]!], ltvMaps: ['same_buffer'], legs: ['master'], venues: ['aave_usdc', 'steakusdc'],
  fills: ['back'], rates: 'all',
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
    assert.equal(m.release, '0.2.0');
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
    // --no-gate1: the spec rows of the mechanism correction alone, verdict n/a, tier committed (spec §7.1).
    const specRows = r.hypotheses.filter((h) => h.change === 'spec');
    assert.equal(specRows.length, 2350);
    assert.ok(specRows.every((h) => h.verdict === 'n/a' && h.tier === 'committed' && h.cell_key.startsWith('census:')));
    assert.ok(m.tables.positions!.columns.includes('venue_id'));
    assert.ok(r.replays.filter((x) => x.return_leg === 'carry' && !x.infeasible).every((x) => x.bond_required_usd !== null));
    assert.ok(m.proxies.some((p) => p.id === 'venue_liquidity_held') && m.proxies.some((p) => p.id === 'provenance_slot_estimated'));
    const res = readFileSync(join(a, 'RESULTS.md'), 'utf8');
    for (const h of ['## What changed from 0.1.0', '## E3 ', '## Clean-story test', '## What is proxied', '## What is still missing']) assert.ok(res.includes(h), h);
    assert.ok(!/FORK_URL/.test(res));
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
