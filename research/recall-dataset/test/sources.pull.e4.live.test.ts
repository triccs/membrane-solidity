// LIVE: the committed E4 tables (data/chain/e4/) re-read on chain. Skipped unless env RCD_LIVE=1; run with NODE_USE_ENV_PROXY=1.
// Reads go through clientFromEnv() (keyed FORK_URL if set, else the public pool) and its cache; the comparison values are
// block-pinned, so they do not drift.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { clientFromEnv, getLogs } from '../src/sources/rpc.ts';
import { chainDir, readChainTable } from '../src/sources/chainStore.ts';
import { callMany } from '../src/sources/pull/common.ts';
import { decodeMorphoFlow } from '../src/sources/pull/morpho.ts';
import { EV, FN } from '../src/sources/pull/selectors.ts';
import { E4_ADDRESSES, E4_ANCHORS } from '../src/sources/events.ts';
import { E4_MARKETS } from '../src/sources/pull/e4/config.ts';

const DIR = chainDir('e4');
const skip = process.env.RCD_LIVE !== '1' ? 'set RCD_LIVE=1 (and NODE_USE_ENV_PROXY=1) to run live archive reads'
  : existsSync(join(DIR, 'provenance.json')) ? false : 'data/chain/e4 not pulled';
const T0 = E4_ANCHORS.t0.block;

test('live e4: market(id) totals at t0 and the oracle at the first liquidation equal the committed tables (MQ-7)', { skip, timeout: 120_000 }, async () => {
  const c = clientFromEnv();
  const checks = readChainTable(DIR, 'positions_t0_checks');
  const res = await callMany(c, E4_MARKETS.map((m) => ({ to: E4_ADDRESSES.morphoBlue, sig: FN.morphoMarket.sig, args: [m.id], returns: ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'] })), T0);
  E4_MARKETS.forEach((m, i) => {
    const v = res[i]!;
    assert.ok(v.ok);
    const k = checks.find((x) => x.market === m.key)!;
    assert.equal(String((v.values as bigint[])[2]), k.total_borrow_assets_stored);
    assert.equal(String((v.values as bigint[])[3]), k.total_borrow_shares);
  });
  const liq = readChainTable(DIR, 'liquidations');
  const first = liq.find((l) => l.block === E4_ANCHORS.firstLiquidation.block)!;
  const [px] = await callMany(c, [{ to: E4_ADDRESSES.oracle, sig: FN.oraclePrice.sig, returns: ['uint256'] }], E4_ANCHORS.firstLiquidation.block);
  assert.ok(px!.ok);
  assert.equal(String(px!.values[0]), first.oracle_price_raw);
});

test('live e4: Liquidate logs over the event equal the liquidations table (33 logs, Σ repaid per market)', { skip, timeout: 120_000 }, async () => {
  const c = clientFromEnv();
  const logs = await getLogs(c, { address: E4_ADDRESSES.morphoBlue, topics: [EV.morphoLiquidate.hash, E4_MARKETS.map((m) => m.id)], fromBlock: T0, toBlock: T0 + 7_200 });
  const table = readChainTable(DIR, 'liquidations');
  assert.equal(logs.length, table.length);
  const flows = logs.map(decodeMorphoFlow);
  for (const m of E4_MARKETS) {
    const chain = flows.filter((f) => f.marketId === m.id).reduce((s, f) => s + f.repaidAssets!, 0n);
    const tab = table.filter((l) => l.market === m.key).reduce((s, l) => s + BigInt(l.repaid_assets_raw as string), 0n);
    assert.equal(chain, tab, m.key);
  }
  assert.deepEqual(flows.map((f) => [f.block, f.logIndex]), table.map((l) => [l.block, l.log_index]));
});
