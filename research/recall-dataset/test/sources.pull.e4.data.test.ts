// The committed E4 chain pull (data/chain/e4/, written by src/sources/pull/run-e4.ts): every table matches its provenance sha256,
// the size budget holds, and the invariants the pull guarantees hold on the data (Σ checks, liquidation window, hashes only,
// cross-check all matching, hosts only in provenance). No network. Skipped when the directory is absent.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { gunzipSync } from 'node:zlib';
import { chainDir, readChainProvenance, readChainTable } from '../src/sources/chainStore.ts';
import { E4_ANCHORS } from '../src/sources/events.ts';
import { E4_MARKETS } from '../src/sources/pull/e4/config.ts';

const DIR = chainDir('e4');
const skip = existsSync(join(DIR, 'provenance.json')) ? false : 'data/chain/e4 not pulled (npm run pull:e4)';
/** Task budget for the committed E4 tables. */
const BUDGET_BYTES = 25 * 1024 * 1024;

test('e4 data: every table matches its provenance sha256; total size within budget; hosts only', { skip }, () => {
  const prov = readChainProvenance(DIR)!;
  assert.equal(prov.event, 'e4');
  const files = readdirSync(DIR);
  let bytes = 0;
  for (const f of files) bytes += statSync(join(DIR, f)).size;
  assert.ok(bytes < BUDGET_BYTES, `data/chain/e4 is ${bytes} bytes`);
  for (const [name, e] of Object.entries(prov.tables)) {
    const rows = readChainTable(DIR, name, { verify: true });
    assert.equal(rows.length, e.rows, name);
    assert.ok(files.includes(e.file), `${name}: ${e.file} missing`);
    assert.ok(e.endpoints.every((h) => /^[a-z0-9.-]+$/i.test(h)), `${name}: endpoints must be hosts`);
  }
  // every data file has a provenance entry
  for (const f of files.filter((x) => x !== 'provenance.json')) assert.ok(Object.values(prov.tables).some((e) => e.file === f), `${f} has no provenance entry`);
  assert.ok(!JSON.stringify(prov).includes('://'));
});

test('e4 data: positions Σ checks (MQ-7), episodes and the liquidation window', { skip }, () => {
  const checks = readChainTable(DIR, 'positions_t0_checks');
  assert.equal(checks.length, 2);
  for (const k of checks) {
    assert.equal(k.shares_complete, true);
    const d = BigInt(k.diff_units_stored as string);
    assert.ok(d >= 0n && d <= BigInt(k.borrowers as number), `${k.market}: Σ toAssetsUp − total = ${d}`);
  }
  const pos = readChainTable(DIR, 'positions_t0');
  for (const m of E4_MARKETS) {
    const rows = pos.filter((p) => p.market === m.key);
    const k = checks.find((x) => x.market === m.key)!;
    assert.equal(rows.length, k.borrowers);
    assert.equal(rows.reduce((s, p) => s + BigInt(p.borrow_shares as string), 0n), BigInt(k.total_borrow_shares as string));
    assert.ok(rows.every((p) => p.venue_id === m.venueId && p.block === E4_ANCHORS.t0.block && (p.ltv as number) < (p.lltv_or_lt as number)));
  }
  const liq = readChainTable(DIR, 'liquidations');
  assert.ok(liq.every((l) => (l.block as number) >= E4_ANCHORS.firstLiquidation.block && Math.abs((l.lif_implied as number) - (l.lif_code as number)) < 1e-6));
  assert.equal(Math.min(...liq.map((l) => l.block as number)), E4_ANCHORS.firstLiquidation.block);
  // every liquidated borrower held a position at t0
  const wallets = new Set(pos.map((p) => p.wallet_hash));
  assert.ok(liq.every((l) => wallets.has(l.borrower_hash)));
});

test('e4 data: wallet columns are hashes; raw addresses appear only for contracts (vaults, adapters, the kit)', { skip }, () => {
  const hex64 = /^[0-9a-f]{64}$/;
  for (const [t, cols] of [['positions_t0', ['wallet_hash']], ['flows', ['caller_hash', 'owner_hash']], ['liquidations', ['caller_hash', 'borrower_hash']], ['pendle_swaps', ['addr1_hash']],
    ['position_episodes', ['wallet_hash']], ['market_suppliers_t0', ['address_hash']]] as const) {
    for (const r of readChainTable(DIR, t)) for (const c of cols) assert.match(String(r[c]), hex64, `${t}.${c}`);
  }
  const sup = readChainTable(DIR, 'market_suppliers_t0');
  assert.ok(sup.every((s) => (s.kind === 'other') === (s.address === null)));
  const flows = readChainTable(DIR, 'flows');
  assert.ok(flows.every((f) => (f.owner_kind === 'other_or_unknown') === (f.owner_address === null)));
  // no raw address-like string in the hashed tables
  for (const f of ['positions_t0.jsonl', 'liquidations.jsonl', 'position_episodes.jsonl', 'pendle_swaps.jsonl']) {
    const p = join(DIR, f);
    const text = existsSync(p) ? readFileSync(p, 'utf8') : gunzipSync(readFileSync(p + '.gz')).toString('utf8');
    assert.ok(!/"0x[0-9a-f]{40}"/.test(text), `${f} holds a raw address`);
  }
});

test('e4 data: the second-endpoint cross-check covers ≥ 20 values and every one matched', { skip }, () => {
  const xc = readChainTable(DIR, 'crosscheck');
  const calls = xc.filter((x) => x.kind !== 'logs');
  assert.ok(calls.length >= 20);
  assert.ok(xc.every((x) => x.match === true));
  assert.ok(calls.every((x) => x.second_host !== null && x.second_host !== x.primary_host));
});
