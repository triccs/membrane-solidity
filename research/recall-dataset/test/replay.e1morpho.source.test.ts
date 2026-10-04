// The owner's raw Oct 10 Morpho pull (src/sources/oct10Morpho.ts): the committed file is verified (sha256, header, kinds,
// counts), and the parser fails loudly on every shape change.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import {
  OCT10_MORPHO_COLUMNS, OCT10_MORPHO_FILE, OCT10_MORPHO_SHA256, inferDecimals, loadOct10Morpho, parseOct10MorphoCsv, tokenDecimals,
} from '../src/sources/oct10Morpho.ts';

const HEADER = OCT10_MORPHO_COLUMNS.join(',');
// The first sUSDe/USDT row of the committed file (mainnet block 23,550,175), verbatim.
const SUSDE_ROW = 'mainnet,23550175,1760133695,0x1be0073541e0b186e32064854b533124dc4a3b3d004c865d746eaef26a023601,38,' +
  '0xdc5333039bcf15f1237133f74d5806675d83d9cf19cfd4cfdd9be674842651bf,0xc389a2f0e3e4503d0760ec9538797eb38985b8c7,' +
  '0x1fa909909d5501d66f7e20b3f9d0cc5c598f020a,199825180042,199825.180042,169918083496300562,171407194885159727233553,' +
  '171407.19488515973,0,0.0,0,0x9d39a5de30e57443bff2a8307a4256c8797a3497,sUSDe,0xdac17f958d2ee523a2206206994597c13d831ec7,USDT,' +
  '0.915,0xe47e36457d0cf83a74ae1e45382b7a044f7abd99,0x870ac11d48b15db9a138cf899d20f13f79ba00bc,169918243666355611,199821441346,' +
  '199821.441346,182311046720733667663059,182311.04672073366,0.99999906,0.94019094,1,1,1';

test('the committed file: 886 rows (mainnet 268, Base 618) and the sha256 PROVENANCE.md records', () => {
  const f = loadOct10Morpho();
  assert.equal(f.sha256, OCT10_MORPHO_SHA256);
  assert.equal(f.sha256, '8e5b0bc2062554ed82ff53de6413c242c1e650ab3333f09a6cdee83e9bf51f5e');
  assert.equal(f.rows.length, 886);
  assert.deepEqual(f.byChain, { mainnet: 268, base: 618 });
  assert.equal(OCT10_MORPHO_COLUMNS.length, 33);
});

test('a row parses to typed values (the sUSDe/USDT row at block 23,550,175, read by hand from the file)', () => {
  const [r] = parseOct10MorphoCsv(`${HEADER}\n${SUSDE_ROW}\n`);
  assert.equal(r!.chain, 'mainnet');
  assert.equal(r!.chain_id, 1);
  assert.equal(r!.block_number, 23_550_175);
  assert.equal(r!.repaid_assets, '199825180042');
  assert.equal(r!.repaid_assets_normalized, 199825.180042);
  assert.equal(r!.seized_assets, '171407194885159727233553');
  assert.equal(r!.lltv, 0.915);
  assert.equal(r!.full_liquidation, true);
  assert.equal(r!.oracle, '0xe47e36457d0cf83a74ae1e45382b7a044f7abd99');
  // The same row in the committed file.
  const f = loadOct10Morpho();
  const c = f.rows.find((x) => x.tx_hash === r!.tx_hash && x.log_index === 38);
  assert.deepEqual(c, r);
});

test('shape changes throw: header, field count, kinds, quoting, chain', () => {
  assert.throws(() => parseOct10MorphoCsv(`${HEADER.replace('lltv', 'LLTV')}\n${SUSDE_ROW}\n`), /header differs/);
  assert.throws(() => parseOct10MorphoCsv(`${HEADER}\n${SUSDE_ROW},extra\n`), /34 fields, expected 33/);
  assert.throws(() => parseOct10MorphoCsv(`${HEADER}\n${SUSDE_ROW.replace(',199825180042,', ',199825180042.5,')}\n`), /repaid_assets is not a non-negative decimal integer/);
  assert.throws(() => parseOct10MorphoCsv(`${HEADER}\n${SUSDE_ROW.replace('0x1fa909909d5501d66f7e20b3f9d0cc5c598f020a', '0x1FA909909d5501d66f7e20b3f9d0cc5c598f020a')}\n`), /borrower is not lowercase hex/);
  assert.throws(() => parseOct10MorphoCsv(`${HEADER}\n${SUSDE_ROW.replace(/,1,1,1$/, ',1,1,2')}\n`), /position_read_ok is not 0 or 1/);
  assert.throws(() => parseOct10MorphoCsv(`${HEADER}\n${SUSDE_ROW.replace('sUSDe', '"sUSDe"')}\n`), /quoted fields/);
  assert.throws(() => parseOct10MorphoCsv(`${HEADER}\n${SUSDE_ROW.replace(/^mainnet/, 'arbitrum')}\n`), /unknown chain/);
});

test('a copy with another sha256 or other counts is refused when the check is asked for', () => {
  const dir = mkdtempSync(join(tmpdir(), 'oct10m-'));
  const p = join(dir, 'morpho_liquidations.csv');
  writeFileSync(p, readFileSync(OCT10_MORPHO_FILE, 'utf8').replace('199825180042', '199825180043'));
  assert.throws(() => loadOct10Morpho({ path: p, expectSha256: OCT10_MORPHO_SHA256 }), /sha256 .* differs/);
  assert.throws(() => loadOct10Morpho({ path: p, expectRowsByChain: { mainnet: 267, base: 618 } }), /268 mainnet rows, expected 267/);
  assert.equal(loadOct10Morpho({ path: p }).rows.length, 886);
});

test('decimals come from the file\'s own raw/normalized pairs, consistent per token', () => {
  assert.equal(inferDecimals('199825180042', 199825.180042), 6);
  assert.equal(inferDecimals('171407194885159727233553', 171407.19488515973), 18);
  assert.equal(inferDecimals('0', 0), null);
  assert.throws(() => inferDecimals('0', 1), /raw 0 but normalized/);
  assert.throws(() => inferDecimals('123', 4.56), /no decimals/);
  const d = tokenDecimals(loadOct10Morpho().rows);
  assert.equal(d.get('mainnet:0xdac17f958d2ee523a2206206994597c13d831ec7'), 6); // USDT
  assert.equal(d.get('mainnet:0x9d39a5de30e57443bff2a8307a4256c8797a3497'), 18); // sUSDe
  assert.equal(d.get('base:0x833589fcd6edb6e08f4c7c32d4f71b54bda02913'), 6); // USDC on Base
});
