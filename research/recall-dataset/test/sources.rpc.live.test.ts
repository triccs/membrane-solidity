// LIVE: real archive reads. Skipped unless env RCD_LIVE=1. Run with NODE_USE_ENV_PROXY=1 behind the container proxy:
//   RCD_LIVE=1 NODE_USE_ENV_PROXY=1 node --experimental-strip-types --no-warnings --test test/sources.rpc.live.test.ts
// (npm run test:live). Uses FORK_URL / RECORDER_RPC_URL when set (never printed), else the public pool.
//
// Pinned expectation (spec §5 E4; Wamia t0 snapshot): Morpho Blue market(USDC PT-reUSD-10DEC2026) at block 25,829,822 =
// totalSupplyAssets 77,968,058.362448 USDC and totalBorrowAssets 71,104,756.806881 USDC, read from two endpoints.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { canonicalCheck } from '../src/sources/chainStore.ts';
import { clientFromEnv, createPublicPool, describeClient, getLogs, type RpcClient } from '../src/sources/rpc.ts';
import { callMany, must, mustVerifyContracts, sameAddress, units } from '../src/sources/pull/common.ts';
import { pullMorphoMarket, MORPHO_EVENTS } from '../src/sources/pull/morpho.ts';
import { EV, FN } from '../src/sources/pull/selectors.ts';
import { E4_ADDRESSES, E4_ANCHORS, TOKENS } from '../src/sources/events.ts';
import { decodeLog } from '../src/sources/abi.ts';

const LIVE = process.env.RCD_LIVE === '1';
const skip = LIVE ? false : 'set RCD_LIVE=1 (and NODE_USE_ENV_PROXY=1) to run live archive reads';
const T0 = E4_ANCHORS.t0.block;
const MORPHO = E4_ADDRESSES.morphoBlue;
const ID = E4_ADDRESSES.marketUsdc;
const EXPECT = { totalSupplyAssets: 77_968_058_362_448n, totalBorrowAssets: 71_104_756_806_881n };

/** Two uncached single-endpoint clients with different hosts: the client's own, then public ones. */
function twoEndpoints(c: RpcClient): RpcClient[] {
  const out = [...c.endpoints()];
  if (out.length < 2) for (const e of createPublicPool().endpoints()) if (!out.some((x) => x.hosts[0] === e.hosts[0])) out.push(e);
  return out.slice(0, 2);
}

test('live: Morpho Blue and USDC verified on chain at t0 (code + identity); USDC decimals read, not assumed', { skip, timeout: 120_000 }, async () => {
  const c = clientFromEnv();
  console.log(`client ${describeClient(c)}`);
  const [mp] = await callMany(c, [{ to: MORPHO, sig: FN.idToMarketParams.sig, args: [ID], returns: ['address', 'address', 'address', 'address', 'uint256'] }], T0);
  const params = must(mp!, 'idToMarketParams');
  assert.ok(sameAddress(params[0], TOKENS.USDC));
  assert.ok(sameAddress(params[1], E4_ADDRESSES.pt));
  assert.equal(params[4], 915n * 10n ** 15n);
  const checks = await mustVerifyContracts(c, [
    { address: MORPHO, identity: { sig: FN.idToMarketParams.sig, args: [ID], returns: ['address', 'address', 'address', 'address', 'uint256'] }, expect: (v) => (sameAddress(v[0], TOKENS.USDC) ? true : 'loanToken') },
    { address: TOKENS.USDC, identity: { sig: FN.decimals.sig, returns: ['uint8'] }, expect: (v) => (v[0] === 6n ? true : `decimals ${String(v[0])}`) },
  ], T0);
  assert.ok(checks.every((x) => x.ok && x.code_bytes > 0));
});

test('live: market(id) at 25,829,822 = 77,968,058.362448 supplied / 71,104,756.806881 borrowed USDC on two endpoints', { skip, timeout: 120_000 }, async () => {
  const eps = twoEndpoints(clientFromEnv());
  assert.equal(eps.length, 2);
  assert.notEqual(eps[0]!.hosts[0], eps[1]!.hosts[0]);
  for (const e of eps) {
    const m = await pullMorphoMarket(e, MORPHO, ID, T0);
    console.log(`${e.hosts[0]}: totalSupplyAssets ${units(m.totalSupplyAssets, 6)} totalBorrowAssets ${units(m.totalBorrowAssets, 6)} lastUpdate ${m.lastUpdate}`);
    assert.equal(m.totalSupplyAssets, EXPECT.totalSupplyAssets, String(e.hosts[0]));
    assert.equal(m.totalBorrowAssets, EXPECT.totalBorrowAssets, String(e.hosts[0]));
  }
});

test('live: canonical check of the E4 anchors across two endpoints; the cache serves a repeat read', { skip, timeout: 180_000 }, async () => {
  const c = clientFromEnv();
  const anchors = Object.values(E4_ANCHORS).map((a) => a.block);
  const r = await canonicalCheck(c, anchors);
  console.log(`canonical: ${r.endpoints.join(' vs ')}, ${r.blocks} blocks, ${r.mismatches.length} mismatches`);
  assert.equal(r.mismatches.length, 0);
  if (c.stats().cache.enabled) {
    await pullMorphoMarket(c, MORPHO, ID, T0);
    const before = c.stats().cache.hits;
    await pullMorphoMarket(c, MORPHO, ID, T0);
    assert.equal(c.stats().cache.hits, before + 1);
  }
});

test('live: Liquidate logs over the E4 window via getLogs routing (USDC leg vs the reported $35.19M)', { skip, timeout: 180_000 }, async () => {
  const c = clientFromEnv();
  const logs = await getLogs(c, { address: MORPHO, topics: [EV.morphoLiquidate.hash, [E4_ADDRESSES.marketUsdc, E4_ADDRESSES.marketUsdt]], fromBlock: 25_829_821, toBlock: 25_829_936 });
  const by = { usdc: 0n, usdt: 0n, n: { usdc: 0, usdt: 0 } };
  for (const l of logs) {
    const d = decodeLog('Liquidate', MORPHO_EVENTS.Liquidate, l);
    const k = (d.id as string).toLowerCase() === E4_ADDRESSES.marketUsdc ? 'usdc' : 'usdt';
    by[k] += d.repaidAssets as bigint;
    by.n[k]++;
  }
  console.log(`Liquidate logs: ${logs.length} (USDC ${by.n.usdc}, USDT ${by.n.usdt}); repaid USDC ${units(by.usdc, 6)}, USDT ${units(by.usdt, 6)}`);
  console.log(JSON.stringify(c.stats().endpoints.map((e) => [e.host, e.requests, e.cache_hits])));
  assert.ok(logs.length > 0);
  // spec §5 E4: USDC leg $35.19M [V, 3P]; RESULTS.md: USDC $35.19M, USDT $718.3K observed repaid
  assert.ok(Math.abs(units(by.usdc, 6) - 35.19e6) < 0.01e6, `USDC repaid ${units(by.usdc, 6)}`);
});
