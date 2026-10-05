// LIVE: the committed E1 tables (data/chain/e1/) re-read on chain. Skipped unless env RCD_LIVE=1; run with NODE_USE_ENV_PROXY=1.
// Reads go through clientFromEnv() (keyed FORK_URL if set, else the public pool) and its cache; every value is block-pinned.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { clientFromEnv, getLogs } from '../src/sources/rpc.ts';
import { chainDir, readChainTable } from '../src/sources/chainStore.ts';
import { EV } from '../src/sources/pull/selectors.ts';
import { aaveContext, reserveSnapshots } from '../src/sources/pull/e1/aaveE1.ts';
import { AAVE_CORE, E1_TOKENS, E1_WINDOW, MORPHO_BLUE } from '../src/sources/pull/e1/config.ts';

const DIR = chainDir('e1');
const skip = process.env.RCD_LIVE !== '1' ? 'set RCD_LIVE=1 (and NODE_USE_ENV_PROXY=1) to run live archive reads'
  : existsSync(join(DIR, 'provenance.json')) ? false : 'data/chain/e1 not pulled';

test('live e1: Aave USDe / sUSDe sources and params at the window start equal the committed aave_params', { skip, timeout: 120_000 }, async () => {
  const c = clientFromEnv();
  const ctx = await aaveContext(c, E1_WINDOW.fromBlock);
  const snaps = await reserveSnapshots(c, ctx, E1_WINDOW.fromBlock);
  const ap = readChainTable(DIR, 'aave_params');
  for (const a of [E1_TOKENS.USDe, E1_TOKENS.sUSDe]) {
    const s = snaps.get(a)!;
    const row = ap.find((r) => r.asset === a)!;
    assert.equal(s.source, row.oracle_source);
    assert.equal(String(s.reserve.configuration), row.configuration_raw);
    assert.equal(s.config.liquidationThresholdBps, row.lt_bps);
  }
  assert.equal(snaps.get(E1_TOKENS.USDe)!.source, AAVE_CORE.usdeSource);
});

test('live e1: LiquidationCall and Liquidate counts in EV-1 equal the committed tables', { skip, timeout: 120_000 }, async () => {
  const c = clientFromEnv();
  const a = await getLogs(c, { address: AAVE_CORE.pool, topics: [EV.aaveLiquidationCall.hash], fromBlock: E1_WINDOW.fromBlock, toBlock: E1_WINDOW.toBlock });
  assert.equal(a.length, readChainTable(DIR, 'aave_liquidations').filter((r) => r.in_ev1_window === true).length);
  const m = await getLogs(c, { address: MORPHO_BLUE, topics: [EV.morphoLiquidate.hash], fromBlock: E1_WINDOW.fromBlock, toBlock: E1_WINDOW.toBlock });
  assert.equal(m.length, readChainTable(DIR, 'morpho_liquidations').length);
});

test('live e1: the sUSDe/USDT oracle price() at every block equals E1M_BLOCK_READS (runs, sha256, timestamps past the pull)', { skip, timeout: 900_000 }, async () => {
  const { E1M_BLOCK_READS } = await import('../src/replay/e1morpho.ts');
  const { readOracleEveryBlock } = await import('../src/sources/pull/e1/morphoBlockPrices.ts');
  const oracle = '0xe47e36457d0cf83a74ae1e45382b7a044f7abd99';
  const want = E1M_BLOCK_READS[oracle]!;
  const got = await readOracleEveryBlock(clientFromEnv(), oracle, want.fromBlock, want.toBlock, want.tsFrom);
  assert.deepEqual(got.runs, want.runs);
  assert.equal(got.sha256, want.sha256);
  assert.equal(got.reads, want.reads);
  assert.deepEqual(got.tsAnchors, want.tsAnchors);
  assert.equal(got.crosscheck.mismatches, 0);
});
