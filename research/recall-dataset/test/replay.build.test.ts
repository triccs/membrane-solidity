// The build (src/replay/build.ts, io.ts): table writers, CLI arguments, and an end-to-end build on a small custom grid —
// files match the manifest, primary keys are unique, wallets are hashed, and the same timestamp gives byte-identical files.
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
  classes: [E4_CLASS_POINTS[1], E4_CLASS_POINTS[3]], ltvMaps: ['same_buffer'], legs: ['master', 'carry'],
  policies: ['baseline', 'commit_partial_recall'], sizes: [{ size: '1x', rank: 'only' }, { size: '10x', rank: 'last' }],
  kFirst: [12], kExp: [3600], bounds: ['worst', 'best'],
}];

function countLines(dir: string, path: string): number {
  const buf = readFileSync(join(dir, path));
  const s = (path.endsWith('.gz') ? gunzipSync(buf) : buf).toString('utf8');
  return s.split('\n').filter((l) => l.length > 0).length;
}

test('buildDataset on a tiny grid: tables match MANIFEST, keys unique, wallets hashed, deterministic for one timestamp', async () => {
  const a = mkdtempSync(join(tmpdir(), 'rcd-build-a-'));
  const b = mkdtempSync(join(tmpdir(), 'rcd-build-b-'));
  try {
    const opts = { buildTs: 1_791_158_400, buildTsSource: 'argument' as const, grid: 'smoke' as const, withGate1: false,
      blocks: TINY, clusterFilter: (id: string) => id.includes('/d0-1pp/') || id.includes('/d1-2pp/'), env: {} };
    const r = await buildDataset({ ...opts, outDir: a });
    const m = r.manifest;
    assert.equal(m.build_ts, 1_791_158_400);
    assert.equal(m.grid.name, 'custom');
    assert.equal(m.wallet_hash_salt.source, 'dev');
    assert.equal(m.wallet_hash_salt.publishable, false);
    for (const [name, t] of Object.entries(m.tables)) {
      const csv = t.files.find((f) => f.path.includes('.csv'))!;
      const jsonl = t.files.find((f) => f.path.includes('.jsonl'))!;
      assert.equal(countLines(a, csv.path), t.rows + 1, `${name} csv`);
      assert.equal(countLines(a, jsonl.path), t.rows, `${name} jsonl`);
      for (const f of t.files) assert.equal(f.sha256, fileSha256(join(a, f.path)));
    }
    assert.ok(readdirSync(a).includes('RESULTS.md') && readdirSync(a).includes('MANIFEST.json'));
    assert.ok(!readdirSync(a).some((f) => f.startsWith('exit_curves')));
    // Every E4 Membrane replay is in a cell whose rows cover each member × k_first, and no raw wallet leaks.
    const subjects = new Set(r.e4.inputs.subjects.map((s) => s.wamia.user.slice(2)));
    const replaysText = readFileSync(join(a, m.tables.replays.files[1].path));
    const txt = (m.tables.replays.files[1].gzip ? gunzipSync(replaysText) : replaysText).toString('utf8');
    for (const u of subjects) assert.ok(!txt.includes(u), 'raw wallet address in replays');
    assert.equal(new Set(r.replays.map((x) => x.replay_id)).size, r.replays.length);
    assert.ok(r.replays.some((x) => x.protocol === 'membrane' && x.return_leg === 'carry'));
    assert.ok(r.hypotheses.some((h) => h.change === 'baseline replay' && h.verdict === 'incomplete'));
    const res = readFileSync(join(a, 'RESULTS.md'), 'utf8');
    assert.match(res, /## What FORK_URL unlocks/);
    assert.match(res, /## What is proxied/);
    // Same inputs, same timestamp → byte-identical files.
    const r2 = await buildDataset({ ...opts, outDir: b });
    for (const [name, t] of Object.entries(r2.manifest.tables)) {
      assert.deepEqual(t.files.map((f) => f.sha256), m.tables[name].files.map((f) => f.sha256), name);
    }
    assert.equal(readFileSync(join(a, 'RESULTS.md'), 'utf8'), readFileSync(join(b, 'RESULTS.md'), 'utf8'));
    assert.equal(readFileSync(join(a, 'MANIFEST.json'), 'utf8'), readFileSync(join(b, 'MANIFEST.json'), 'utf8'));
  } finally {
    rmSync(a, { recursive: true, force: true });
    rmSync(b, { recursive: true, force: true });
  }
});
