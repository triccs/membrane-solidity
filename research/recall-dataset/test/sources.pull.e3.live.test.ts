// LIVE: E3 anchors read from chain. Skipped unless env RCD_LIVE=1; run with NODE_USE_ENV_PROXY=1 (npm run test:live).
// Expectations were read on 2026-10-04 from the public pool (block-pinned, so they do not drift).

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { clientFromEnv } from '../src/sources/rpc.ts';
import { resolveExploit } from '../src/sources/pull/e3/exploit.ts';
import { readUtilAt } from '../src/sources/pull/e3/utilization.ts';
import { readReservesAt } from '../src/sources/pull/e3/positions.ts';
import { E3_KIT } from '../src/sources/pull/e3/constants.ts';

const skip = process.env.RCD_LIVE === '1' ? false : 'set RCD_LIVE=1 (and NODE_USE_ENV_PROXY=1) to run live archive reads';
const S = 24_908_285;
const ORACLE = '0x54586be62e3c3580375ae3723c145253060ca0c2';

test('live: the KelpDAO rsETH release is block 24,908,285 (LayerZero lzReceive, 116,500 rsETH)', { skip, timeout: 180_000 }, async () => {
  const ev = await resolveExploit(clientFromEnv());
  assert.equal(ev.block, S);
  assert.equal(ev.ts, 1_776_533_735); // 2026-04-18T17:35:35Z
  assert.equal(ev.tx_hash, '0x1ae232da212c45f35c1525f851e4c41d529bf18af862d9ce9fd40bf709db4222');
  assert.equal(ev.tx_index, 12);
  assert.equal(ev.release.amount_raw, 116_500n * 10n ** 18n);
  assert.equal(ev.release.to, '0x8b1b6c9a6db1304000412dd21ae6a70a82d60d3b');
  assert.equal(ev.large_releases.length, 1);
  assert.equal(ev.reported.block, 24_908_282);
});

test('live: Core USDC utilization 76.9% < 92% at the exploit; 100% (VUB ≈ 0) 15 h later', { skip, timeout: 120_000 }, async () => {
  const c = clientFromEnv();
  const [a, b] = await readUtilAt(c, { pool: E3_KIT.pool, asset: E3_KIT.usdc, variableDebtToken: E3_KIT.variableDebtEthUSDC }, [S, 24_912_785], 'event');
  assert.equal(a!.optimal_bps, 9200);
  assert.ok(a!.below && Math.abs(a!.utilization - 0.7687) < 5e-4, String(a!.utilization));
  assert.ok(!b!.below && b!.utilization > 0.9999, String(b!.utilization));
});

test('live: 65 Core reserves at the start; USDe, sUSDe and 14 PT reserves are USD-yielding; no sUSDS reserve', { skip, timeout: 120_000 }, async () => {
  const { reserves, baseUnit } = await readReservesAt(clientFromEnv(), E3_KIT.pool, ORACLE, S);
  assert.equal(baseUnit, 100_000_000n);
  assert.equal(reserves.length, 65);
  const y = reserves.filter((r) => r.usd_yielding).map((r) => r.symbol);
  assert.equal(y.length, 16);
  assert.ok(y.includes('sUSDe') && y.includes('USDe') && !y.includes('sUSDS'));
  assert.equal(y.filter((s) => s.startsWith('PT-')).length, 14);
});
