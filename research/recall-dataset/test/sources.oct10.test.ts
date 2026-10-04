// The owner's raw Oct 10 pull (inputs/oct10/): the RFC 4180 parser, the typed loaders, and the provenance check.
// Row counts and sha256 values are PROVENANCE.md's (owner delivery 2026-10-04); every count is asserted, not read back.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { copyFileSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import {
  OCT10_AAVE_COLUMNS,
  OCT10_DIR,
  OCT10_FILES,
  OCT10_SPECS,
  clearOct10Cache,
  loadOct10Aave,
  loadOct10Morpho,
  loadOct10Rounds,
  parseCell,
  parseCsv,
  readOct10File,
  readOct10Provenance,
  typeOct10Rows,
} from '../src/sources/oct10.ts';

// ------------------------------------------------------------------------------------------- RFC 4180

test('parseCsv: plain, quoted, escaped quotes, embedded separators and line ends, CR LF and LF', () => {
  assert.deepEqual(parseCsv('a,b\r\n1,2\r\n'), [['a', 'b'], ['1', '2']]);
  assert.deepEqual(parseCsv('a,b\n1,2'), [['a', 'b'], ['1', '2']], 'no line end at EOF');
  assert.deepEqual(parseCsv('a,"b,c"\n"x ""q"" y","line\r\nbreak"\n'), [['a', 'b,c'], ['x "q" y', 'line\r\nbreak']]);
  assert.deepEqual(parseCsv('a,,c\n,,\n'), [['a', '', 'c'], ['', '', '']], 'empty fields survive');
  assert.deepEqual(parseCsv('""\n'), [['']], 'an empty quoted field is one record');
  assert.deepEqual(parseCsv(''), []);
});

test('parseCsv: malformed input throws instead of guessing', () => {
  assert.throws(() => parseCsv('a,b"c\n'), /quote inside an unquoted field/);
  assert.throws(() => parseCsv('a,"bc\n'), /unterminated/);
  assert.throws(() => parseCsv('a,"b"c\n'), /after a closing quote/);
  assert.throws(() => parseCsv('a\rb\n'), /bare CR/);
});

test('parseCell: kinds parse exactly or throw (no default, no NaN)', () => {
  assert.equal(parseCell('int', '387914928', 'x'), 387914928);
  assert.equal(parseCell('num', '4.3102162337902e-05', 'x'), 4.3102162337902e-5);
  assert.equal(parseCell('big', '312811395451210564930300', 'x'), 312811395451210564930300n);
  assert.equal(parseCell('boolPy', 'False', 'x'), false);
  assert.equal(parseCell('bool01', '1', 'x'), true);
  for (const [k, v] of [['int', '1.5'], ['int', '9007199254740993'], ['num', 'nan'], ['num', ''], ['big', '1e3'], ['str', ''],
    ['boolPy', 'true'], ['bool01', 'True']] as const) {
    assert.throws(() => parseCell(k, v, 'x'), undefined, `${k} ${JSON.stringify(v)}`);
  }
});

// ------------------------------------------------------------------------------------------- provenance

const PROV_EXPECTED = {
  aave: { rows: 3111, sha256: '6c103a21d83956dad9917a125697a31f59d40ca639d07d4b6cd5e2b9f7a209c2' },
  rounds: { rows: 343, sha256: 'a87b9f193ce0d1263ff6f3c288fe7e054ecb912daf7f77b9a4baa44278f0e922' },
  morpho: { rows: 886, sha256: '8e5b0bc2062554ed82ff53de6413c242c1e650ab3333f09a6cdee83e9bf51f5e' },
} as const;

test('PROVENANCE.md lists the three files with the delivered row counts and sha256', () => {
  const prov = readOct10Provenance();
  for (const k of ['aave', 'rounds', 'morpho'] as const) {
    assert.equal(prov[k].file, OCT10_FILES[k]);
    assert.equal(prov[k].rows, PROV_EXPECTED[k].rows, `${k} rows`);
    assert.equal(prov[k].sha256, PROV_EXPECTED[k].sha256, `${k} sha256`);
  }
});

test('each file on disk hashes to its PROVENANCE.md sha256 and has its row count', () => {
  for (const k of ['aave', 'rounds', 'morpho'] as const) {
    const buf = readFileSync(join(OCT10_DIR, OCT10_FILES[k]));
    assert.equal(createHash('sha256').update(buf).digest('hex'), PROV_EXPECTED[k].sha256, `${k} sha256 (computed here)`);
    const f = readOct10File(k);
    assert.equal(f.sha256, PROV_EXPECTED[k].sha256);
    assert.equal(f.records.length, PROV_EXPECTED[k].rows);
    assert.ok(f.text.includes('\r\n'), `${k} is CR LF, as the census expected (build-evidence.ts:232, 336)`);
  }
});

// ------------------------------------------------------------------------------------------- typed rows

test('loaders: 3,111 / 343 / 886 rows; per-chain and per-feed counts as PROVENANCE.md describes them', () => {
  const aave = loadOct10Aave();
  const rounds = loadOct10Rounds();
  const morpho = loadOct10Morpho();
  assert.equal(aave.length, 3111);
  assert.equal(rounds.length, 343);
  assert.equal(morpho.length, 886);
  const count = <T>(xs: readonly T[], k: (x: T) => string) => xs.reduce((m: Record<string, number>, x) => { m[k(x)] = (m[k(x)] ?? 0) + 1; return m; }, {});
  assert.deepEqual(count(aave, (r) => r.chain), { arbitrum: 938, mainnet: 902, optimism: 801, base: 470 });
  assert.deepEqual(count(rounds, (r) => r.feed), { 'BTC/USD': 124, 'ETH/USD': 195, 'wstETH/ETH': 24 });
  assert.deepEqual(count(morpho, (r) => r.chain), { base: 618, mainnet: 268 });
});

test('typed values: the first row of each file, hand-read from the CSV text', () => {
  const a = loadOct10Aave()[0]!;
  assert.equal(a.chain, 'arbitrum');
  assert.equal(a.block_number, 387914928);
  assert.equal(a.log_index, 15);
  assert.equal(a.debt_to_cover_raw, 29745612n);
  assert.equal(a.liquidated_collateral_raw, 31084165n);
  assert.equal(a.pre_collateral_raw, 38135400n);
  assert.equal(a.health_factor, 0.9999999997848011);
  assert.equal(a.total_collateral_base_usd, 38.12812262);
  assert.equal(a.receive_atoken, false);
  assert.equal(a.position_read_ok, true);
  const r = loadOct10Rounds()[0]!;
  assert.equal(r.feed, 'BTC/USD');
  assert.equal(r.round_id, 129127208515966874154n);
  assert.equal(r.round_id, (7n << 64n) | 12842n, 'proxy round id = phase << 64 | aggregator round');
  assert.equal(r.answer, 12191542949696n);
  assert.equal(r.decimals, 8);
  assert.equal(r.answer_float, 121915.42949696);
  const m = loadOct10Morpho()[0]!;
  assert.equal(m.chain, 'base');
  assert.equal(m.seized_assets, 312811395451210564930300n, 'a uint above 2^53 stays exact');
  assert.equal(m.repaid_shares, 98000000000000n);
  assert.equal(m.lltv, 0.77);
  assert.equal(m.full_liquidation, true);
  assert.equal(m.position_read_ok, true);
});

test('every *_raw column and every other integer amount is a bigint; the census float columns are numbers', () => {
  for (const [key, spec] of Object.entries(OCT10_SPECS)) {
    for (const [col, kind] of Object.entries(spec)) {
      if (col.endsWith('_raw') || col.includes('_raw_')) assert.equal(kind, 'big', `${key}.${col}`);
    }
  }
  const a = loadOct10Aave();
  for (const r of a) {
    assert.equal(typeof r.pre_debt_raw, 'bigint');
    assert.equal(typeof r.total_debt_base_usd, 'number');
  }
  assert.ok(Object.isFrozen(a) && Object.isFrozen(a[0]), 'rows are frozen');
});

// ------------------------------------------------------------------------------------------- negative controls

test('a changed file fails the provenance check; verify: false still parses it', () => {
  const dir = mkdtempSync(join(tmpdir(), 'oct10-'));
  for (const f of [...Object.values(OCT10_FILES), 'PROVENANCE.md']) copyFileSync(join(OCT10_DIR, f), join(dir, f));
  const p = join(dir, OCT10_FILES.rounds);
  writeFileSync(p, readFileSync(p, 'utf8').replace('12191542949696', '12191542949697'));
  clearOct10Cache();
  assert.throws(() => loadOct10Rounds({ dir }), /sha256/);
  assert.equal(loadOct10Rounds({ dir, verify: false })[0]!.answer, 12191542949697n);
  clearOct10Cache();
});

test('a header or field-count change fails loudly', () => {
  const cols = Object.keys(OCT10_AAVE_COLUMNS);
  const rec = readOct10File('aave').records[0]!;
  assert.throws(() => typeOct10Rows('x.csv', OCT10_AAVE_COLUMNS, [...cols.slice(1), cols[0]!], [rec]), /header/);
  assert.throws(() => typeOct10Rows('x.csv', OCT10_AAVE_COLUMNS, cols, [rec.slice(1)]), /fields/);
  const bad = [...rec];
  bad[cols.indexOf('health_factor')] = 'nan';
  assert.throws(() => typeOct10Rows('x.csv', OCT10_AAVE_COLUMNS, cols, [bad]), /health_factor/);
});
