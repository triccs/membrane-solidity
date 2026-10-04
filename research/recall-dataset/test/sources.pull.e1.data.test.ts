// The committed E1 chain pull (data/chain/e1/, written by src/sources/pull/run-e1.ts): every table matches its provenance
// sha256, the size budget holds, hosts only, and the results the pull reports hold on the data: the window's block times,
// Aave's USDe-family pricing, the 799 / $117.35M EV-1 liquidations and the 3 / $39.9K USD-yielding ones (spec §5), the census
// and kaskad reconciliations, the census round-log identity, the MQ-7 classes, the cross-check. No network. Skipped when the
// directory is absent.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readdirSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { chainDir, readChainProvenance, readChainTable } from '../src/sources/chainStore.ts';
import { AAVE_CORE, E1_WINDOW, KIT_CURVE_USDE_USDC } from '../src/sources/pull/e1/config.ts';

const DIR = chainDir('e1');
const skip = existsSync(join(DIR, 'provenance.json')) ? false : 'data/chain/e1 not pulled (npm run pull:e1)';
/** Task budget for the committed E1 tables. */
const BUDGET_BYTES = 25 * 1024 * 1024;

test('e1 data: every table matches its provenance sha256; total size within budget; hosts only', { skip }, () => {
  const prov = readChainProvenance(DIR)!;
  assert.equal(prov.event, 'e1');
  const files = readdirSync(DIR);
  let bytes = 0;
  for (const f of files) bytes += statSync(join(DIR, f)).size;
  assert.ok(bytes < BUDGET_BYTES, `data/chain/e1 is ${bytes} bytes`);
  for (const [name, e] of Object.entries(prov.tables)) {
    const rows = readChainTable(DIR, name, { verify: true });
    assert.equal(rows.length, e.rows, name);
    assert.ok(files.includes(e.file), `${name}: ${e.file} missing`);
    assert.ok(e.endpoints.every((h) => /^[a-z0-9.-]+$/i.test(h)), `${name}: endpoints must be hosts`);
    assert.equal(e.canonical?.mismatches.length ?? 0, 0, name);
  }
  for (const f of files.filter((x) => x !== 'provenance.json')) assert.ok(Object.values(prov.tables).some((e) => e.file === f), `${f} has no provenance entry`);
  assert.ok(!JSON.stringify(prov).includes('://'));
});

test('e1 data: window block times (spec §5 E1) and the census window', { skip }, () => {
  const blocks = readChainTable(DIR, 'blocks');
  const ts = new Map(blocks.map((b) => [b.block as number, b.ts as number]));
  assert.equal(ts.get(E1_WINDOW.fromBlock), 1_760_126_411); // 2025-10-10T20:00:11Z
  assert.equal(ts.get(E1_WINDOW.toBlock), 1_760_162_615); // 2025-10-11T06:03:35Z
  assert.equal(blocks.filter((b) => b.in_ev1_window === true).length, E1_WINDOW.toBlock - E1_WINDOW.fromBlock + 1);
  const roles = (b: number) => blocks.find((x) => x.block === b)!.roles as string[];
  assert.ok(roles(23_543_616).includes('census:first'));
  assert.ok(roles(23_557_920).includes('census:last'));
  assert.ok(roles(23_552_552).includes('anchor:nominal_end_in_force'));
});

test('e1 data: Aave params — USDe-family sources are USDT/USD-based; every PT-USDe / PT-sUSDe reserve is in', { skip }, () => {
  const ap = readChainTable(DIR, 'aave_params');
  const by = (s: string) => ap.find((r) => r.symbol === s)!;
  assert.equal(by('USDe').oracle_source, AAVE_CORE.usdeSource);
  assert.equal(by('sUSDe').oracle_source, AAVE_CORE.susdeSource);
  assert.equal(by('USDe').oracle_source_description, 'Capped USDT/USD');
  assert.equal(by('sUSDe').oracle_source_description, 'Capped sUSDe / USDT / USD');
  const pts = ap.filter((r) => /^PT-s?USDe-/i.test(r.symbol as string));
  assert.ok(pts.length >= 6 && pts.every((r) => r.task_selected === true && /USDT\/USD linear discount/.test(String(r.oracle_source_description))));
  assert.ok(ap.every((r) => r.decimals === r.decimals_config));
  const em = readChainTable(DIR, 'aave_emodes');
  assert.ok(em.some((e) => e.label === 'sUSDe Stablecoins' && e.lt_bps === 9200));
});

test('e1 data: Aave liquidations — 799 in EV-1 ($117.35M at the N−1 oracle), 3 USD-yielding ($39.9K); census and kaskad reconcile', { skip }, () => {
  const al = readChainTable(DIR, 'aave_liquidations');
  const ev1 = al.filter((r) => r.in_ev1_window === true);
  assert.equal(ev1.length, 799);
  const usd = ev1.reduce((s, r) => s + (r.repaid_usd_oracle_pre as number), 0);
  assert.ok(Math.abs(usd - 117_350_000) < 50_000, `EV-1 repaid ${usd}`);
  const y = ev1.filter((r) => r.usd_yielding_collateral === true);
  assert.deepEqual(y.map((r) => r.collateral_symbol).sort(), ['USDe', 'sUSDe', 'sUSDe']);
  assert.ok(Math.abs(y.reduce((s, r) => s + (r.repaid_usd_oracle_pre as number), 0) - 39_900) < 100);
  assert.ok(al.every((r) => /^[0-9a-f]{64}$/.test(r.user_hash as string) && r.pre_health_factor !== null));
  const kc = readChainTable(DIR, 'kaskad_compare');
  assert.equal(kc.length, 799);
  assert.ok(kc.every((r) => r.found && r.user_equal && r.liquidator_equal && r.assets_equal && r.debt_to_cover_equal && r.collateral_seized_equal && r.usd_within_cent_post));
  const cc = readChainTable(DIR, 'census_compare');
  const inC = cc.filter((r) => r.in_census === true);
  assert.equal(inC.length, 593);
  assert.ok(inC.every((r) => r.events_match === true && r.usd_match === true && r.first_block_match === true));
  assert.ok(cc.filter((r) => r.in_census === false).every((r) => /debt leg is unpriced by the census rule/.test(String(r.note))));
});

test('e1 data: the census round log is the public Chainlink proxies\' aggregators; Aave\'s ETH price follows its own source aggregator', { skip }, () => {
  const cf = readChainTable(DIR, 'census_feeds');
  const v = (series: string, desc: RegExp) => cf.filter((r) => r.check === 'census_minute_column' && r.series === series && desc.test(String(r.label)));
  for (const s of ['ethOracle', 'btcOracle', 'stethEthOracle']) assert.equal(v(s, /./).filter((r) => r.verdict === 'reproduces').length, 1, s);
  const weth = cf.filter((r) => r.check === 'aave_getAssetPrice_N-1' && r.series === 'WETH');
  assert.ok(weth.some((r) => r.verdict === 'partly' && (r.equal as number) > 0) && weth.some((r) => r.equal === 0));
});

test('e1 data: Morpho — 247 Liquidates in EV-1; USDe-family liquidations only under market-price oracles; every USDe-family market classified', { skip }, () => {
  const ml = readChainTable(DIR, 'morpho_liquidations');
  assert.equal(ml.length, 247);
  const fam = ml.filter((r) => r.usde_family === true);
  assert.ok(fam.length >= 1 && fam.every((r) => r.oracle_class === 'market_price' && r.bad_debt_units === 0));
  const mm = readChainTable(DIR, 'morpho_markets');
  const fm = mm.filter((r) => r.usde_family === true);
  assert.ok(fm.length > 0 && fm.every((r) => r.oracle_class === 'market_price' || r.oracle_class === 'fixed_or_fundamental'));
  assert.ok(mm.filter((r) => r.usde_family !== true).every((r) => r.oracle_class === null));
});

test('e1 data: Curve depth and the price path; membrane-app usdeOnchain reproduced at its minute-end clock', { skip }, () => {
  const pp = readChainTable(DIR, 'usde_price_path');
  const cmp = pp.filter((r) => r.kit_minus_membrane_app !== null);
  assert.ok(cmp.length > 200 && cmp.every((r) => Math.abs(r.kit_minus_membrane_app as number) <= 5e-6 + 1e-12));
  assert.ok(pp.every((r) => r.kit_pool === KIT_CURVE_USDE_USDC));
  const tr = readChainTable(DIR, 'curve_trades');
  assert.ok(tr.length > 0 && tr.every((r) => r.usde_side !== 'other' && /^[0-9a-f]{64}$/.test(r.buyer_hash as string)));
  const ud = readChainTable(DIR, 'usde_depth');
  assert.ok(ud.some((r) => r.pool === KIT_CURVE_USDE_USDC));
  // a larger sale never fills at a better average
  for (const r of ud) {
    const avg = Object.entries(r.avg_usd_per_usde as Record<string, number | null>).filter(([, x]) => x !== null).sort((a, b) => Number(a[0]) - Number(b[0])).map(([, x]) => x as number);
    for (let i = 1; i < avg.length; i++) assert.ok(avg[i]! <= avg[i - 1]! + 1e-12, `${r.pool} ${r.block}`);
  }
});

test('e1 data: cross-check — ≥ 20 eth_call values and the log re-reads match on a second endpoint', { skip }, () => {
  const xc = readChainTable(DIR, 'crosscheck');
  assert.ok(xc.filter((r) => r.kind !== 'logs').length >= 20);
  assert.ok(xc.every((r) => r.match === true && r.second_host !== null && r.second_host !== r.primary_host));
});
