// Typed chain loaders (src/sources/chain.ts): every committed table loads against its column spec and its provenance
// sha256; shape changes and tampered files fail loudly; the chain-resolved anchors in sources/events.ts are the values
// the chain tables hold; the wallet-hash salt is the dev salt.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  CHAIN_SPECS, big, chainEventDir, chainProvenance, chainSaltSource, chainTableNames, clearChainCache, loadAllChainTables,
  loadChainTable, units, validateRows,
} from '../src/sources/chain.ts';
import type { ChainEvent, ColSpec } from '../src/sources/chain.ts';
import { E1_CHAIN_ANCHORS, E3_CHAIN_ANCHORS, E4_CHAIN_ANCHORS, RESOLVED_EVENTS, resolvedNonExactEventValues } from '../src/sources/events.ts';

const EVENTS: readonly ChainEvent[] = ['e1', 'e3', 'e4'];

test('every committed chain table has a column spec, loads, and matches its provenance row count', () => {
  for (const ev of EVENTS) {
    const prov = chainProvenance(ev);
    assert.ok(prov, `${ev} provenance`);
    assert.deepEqual(chainTableNames(ev).sort(), Object.keys(prov.tables).sort(), `${ev}: specs = provenance tables`);
    const counts = loadAllChainTables(ev);
    for (const [t, n] of Object.entries(counts)) assert.equal(n, prov.tables[t]!.rows, `${ev}/${t} rows`);
  }
});

test('loaded rows are frozen and cached; columns are exactly the spec', () => {
  const a = loadChainTable('e4', 'liquidations');
  assert.equal(loadChainTable('e4', 'liquidations'), a, 'cached');
  assert.ok(Object.isFrozen(a) && Object.isFrozen(a[0]));
  assert.throws(() => { (a[0] as { repaid_usd: number }).repaid_usd = 0; }, TypeError);
  assert.deepEqual(Object.keys(a[0]!).sort(), Object.keys(CHAIN_SPECS.e4.liquidations).sort());
  // json columns come back as parsed values (a MetaMorpho queue is an array of entries).
  const mm = loadChainTable('e4', 'metamorpho_largest_state');
  assert.ok(Array.isArray(mm[0]!.queue) && typeof mm[0]!.queue[0]!.market_available_raw === 'string');
});

test('validateRows: unexpected or missing columns, wrong kinds and nulls in non-nullable columns throw', () => {
  const spec = CHAIN_SPECS.e4.liquidations as ColSpec;
  const good = { ...loadChainTable('e4', 'liquidations')[0]! } as Record<string, unknown>;
  validateRows('t', spec, [good]);
  assert.throws(() => validateRows('t', spec, [{ ...good, extra: 1 }]), /unexpected column extra/);
  const { block: _b, ...noBlock } = good;
  assert.throws(() => validateRows('t', spec, [noBlock]), /lacks column block/);
  assert.throws(() => validateRows('t', spec, [{ ...good, block: 1.5 }]), /block is not int/);
  assert.throws(() => validateRows('t', spec, [{ ...good, repaid_assets_raw: '1e6' }]), /repaid_assets_raw is not raw/);
  assert.throws(() => validateRows('t', spec, [{ ...good, repaid_usd: null }]), /repaid_usd is null/);
});

test('a tampered table fails its provenance sha256; verify=false still reads it', () => {
  const root = mkdtempSync(join(tmpdir(), 'rcd-chain-'));
  try {
    const src = chainEventDir('e4');
    const dst = join(root, 'e4');
    mkdirSync(dst);
    copyFileSync(join(src, 'provenance.json'), join(dst, 'provenance.json'));
    const text = readFileSync(join(src, 'liquidations.jsonl'), 'utf8');
    writeFileSync(join(dst, 'liquidations.jsonl'), text);
    assert.equal(loadChainTable('e4', 'liquidations', { root }).length, loadChainTable('e4', 'liquidations').length);
    clearChainCache();
    writeFileSync(join(dst, 'liquidations.jsonl'), text.replace('"tx_index":6', '"tx_index":7'));
    assert.throws(() => loadChainTable('e4', 'liquidations', { root }), /sha256 differs from provenance/);
    assert.equal(loadChainTable('e4', 'liquidations', { root, verify: false })[0]!.tx_index, 7);
  } finally {
    clearChainCache();
    rmSync(root, { recursive: true, force: true });
  }
});

test('units / big: raw integer strings to decimals without float drift below 2^53', () => {
  assert.equal(units('202219049631', 6), 202_219.049631);
  assert.equal(units('-1500000', 6), -1.5);
  assert.equal(units('1000000000000000000', 18), 1);
  assert.equal(big('123'), 123n);
  assert.equal(big(null), null);
});

test('wallet hashes in the chain tables use the dev salt (not publishable)', () => {
  assert.equal(chainSaltSource('e4'), 'dev');
  assert.equal(chainSaltSource('e3'), 'dev');
  assert.equal(chainSaltSource('e1'), 'dev');
});

test('E4 anchors are the chain tables\' values: t0, first/last liquidation, ends, pull start', () => {
  const blocks = loadChainTable('e4', 'blocks');
  const role = (r: string) => {
    const b = blocks.find((x) => x.roles.includes(r));
    assert.ok(b, r);
    return { block: b.block, ts: b.ts };
  };
  assert.deepEqual(role('anchor:t0'), { block: E4_CHAIN_ANCHORS.t0.block, ts: E4_CHAIN_ANCHORS.t0.ts });
  assert.deepEqual(role('anchor:ev4_end_t0_plus_24h'), { block: E4_CHAIN_ANCHORS.ev4End.block, ts: E4_CHAIN_ANCHORS.ev4End.ts });
  assert.deepEqual(role('anchor:ev4s_end_t0_plus_7d'), { block: E4_CHAIN_ANCHORS.ev4sEnd.block, ts: E4_CHAIN_ANCHORS.ev4sEnd.ts });
  assert.deepEqual(role('anchor:t0_minus_24h'), { block: E4_CHAIN_ANCHORS.pullFrom.block, ts: E4_CHAIN_ANCHORS.pullFrom.ts });
  assert.ok(E4_CHAIN_ANCHORS.ev4End.ts <= E4_CHAIN_ANCHORS.t0.ts + 86_400);
  const liq = [...loadChainTable('e4', 'liquidations')].sort((a, b) => a.block - b.block || a.log_index - b.log_index);
  assert.deepEqual({ block: liq[0]!.block, ts: liq[0]!.ts }, { block: E4_CHAIN_ANCHORS.firstLiquidation.block, ts: E4_CHAIN_ANCHORS.firstLiquidation.ts });
  const last = liq[liq.length - 1]!;
  assert.deepEqual({ block: last.block, ts: last.ts }, { block: E4_CHAIN_ANCHORS.lastLiquidation.block, ts: E4_CHAIN_ANCHORS.lastLiquidation.ts });
  // Every t0 position is read at t0.
  assert.ok(loadChainTable('e4', 'positions_t0').every((p) => p.block === E4_CHAIN_ANCHORS.t0.block));
  assert.equal(RESOLVED_EVENTS['EV-4'].end_block, E4_CHAIN_ANCHORS.ev4End.block);
  assert.equal(RESOLVED_EVENTS['EV-4s'].end_block, E4_CHAIN_ANCHORS.ev4sEnd.block);
});

test('E3 and E1 anchors are the chain tables\' values; the non-exact event values are listed', () => {
  const an = new Map(loadChainTable('e3', 'anchors').map((a) => [a.name, a]));
  for (const [name, a] of [['start_exploit', E3_CHAIN_ANCHORS.exploit], ['lock_onset', E3_CHAIN_ANCHORS.lockOnset],
    ['end', E3_CHAIN_ANCHORS.end], ['end_run_complete', E3_CHAIN_ANCHORS.endRunComplete]] as const) {
    const r = an.get(name);
    assert.ok(r, name);
    assert.equal(r.block, a.block, name);
    assert.equal(r.ts, a.ts, name);
    assert.equal(r.tier, a.tier, name);
  }
  const b1 = loadChainTable('e1', 'blocks');
  for (const [role, a] of [['anchor:window_start', E1_CHAIN_ANCHORS.start], ['anchor:window_end', E1_CHAIN_ANCHORS.end],
    ['anchor:eth_low', E1_CHAIN_ANCHORS.ethLow], ['anchor:first_aave_liquidation', E1_CHAIN_ANCHORS.firstAaveLiquidation],
    ['anchor:last_before_eth_fell', E1_CHAIN_ANCHORS.lastBeforeEthFell]] as const) {
    const r = b1.find((x) => x.roles.includes(role));
    assert.ok(r, role);
    assert.deepEqual({ block: r.block, ts: r.ts }, { block: a.block, ts: a.ts }, role);
  }
  assert.equal(RESOLVED_EVENTS['EV-3'].start_block, E3_CHAIN_ANCHORS.exploit.block);
  assert.equal(RESOLVED_EVENTS['EV-3'].end_block, E3_CHAIN_ANCHORS.end.block);
  assert.equal(RESOLVED_EVENTS['EV-1'].start_ts, E1_CHAIN_ANCHORS.start.ts);
  assert.deepEqual([...resolvedNonExactEventValues()].sort(), ['EV-2.end_block:estimated', 'EV-2.start_block:estimated', 'EV-3.end_block:rule_fallback', 'EV-3.end_ts:rule_fallback']);
});
