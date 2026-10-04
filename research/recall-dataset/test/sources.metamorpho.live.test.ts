// LIVE: MetaMorpho discovery on the E4 USDC market at t0. Skipped unless env RCD_LIVE=1; run with NODE_USE_ENV_PROXY=1.
// Expectations were read on 2026-10-04 from the public pool (block-pinned, so they do not drift).

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { clientFromEnv } from '../src/sources/rpc.ts';
import { units } from '../src/sources/pull/common.ts';
import { marketSuppliers, readMetaMorphoVault, vaultsHoldingMarket, verifyMetaMorphoFactories } from '../src/sources/pull/metamorpho.ts';
import { E4_ADDRESSES, E4_ANCHORS } from '../src/sources/events.ts';

const skip = process.env.RCD_LIVE === '1' ? false : 'set RCD_LIVE=1 (and NODE_USE_ENV_PROXY=1) to run live archive reads';
const T0 = E4_ANCHORS.t0.block;
const ID = E4_ADDRESSES.marketUsdc;

test('live: both MetaMorpho factories pass code + MORPHO() at t0', { skip, timeout: 120_000 }, async () => {
  const { checks, skipped } = await verifyMetaMorphoFactories(clientFromEnv(), T0);
  assert.equal(checks.length, 2);
  assert.equal(skipped.length, 0);
});

test('live: MetaMorpho vaults whose withdrawQueue holds the E4 USDC market at t0', { skip, timeout: 300_000 }, async () => {
  const c = clientFromEnv();
  const h = await vaultsHoldingMarket(c, ID, T0);
  for (const v of h.vaults) console.log(`${v.vault} ${v.version} ${v.symbol} wq ${v.withdrawIndex}/${v.withdrawQueueLength} supply ${units(v.supplyAssets, h.loanDecimals)} USDC`);
  assert.equal(h.loanDecimals, 6);
  assert.equal(h.marketTotalSupplyAssets, 77_968_058_362_448n);
  assert.deepEqual(h.vaults.map((v) => v.vault), [
    '0xbeefff209270748ddd194831b3fa287a5386f5bc', // bbqUSDC (V1.0)
    '0xbeef390d2e65d6e43a67875106d4a48f700f2832', // safe-bbqUSDC (V1.1)
    '0xf1cfaa17d21b399f122b8615fac12f95766ebed3',
    '0x62578b2c9676e951c476d77406f8914e5446b661',
    '0x62fe596d59fb077c2df736df212e0affb522dc78',
  ]);
  assert.equal(h.vaults[0]!.supplyAssets, 3_713_301_513_615n);
  const v = await readMetaMorphoVault(c, h.vaults[0]!.vault, T0);
  assert.equal(v.version, 'v1.0');
  assert.ok(v.withdrawQueue.includes(ID));
  assert.ok(v.accrualGap >= 0n);
});

test('live: suppliers of the E4 USDC market at t0 — complete universe; Vault V2 adapters hold most of it', { skip, timeout: 300_000 }, async () => {
  const s = await marketSuppliers(clientFromEnv(), ID, T0);
  const by = new Map<string, bigint>();
  for (const x of s.suppliers) by.set(x.kind, (by.get(x.kind) ?? 0n) + x.supplyAssets);
  console.log(`suppliers ${s.suppliers.length}; ` + [...by].map(([k, v]) => `${k} ${units(v, 6)}`).join('; '));
  assert.equal(s.sharesComplete, true);
  assert.equal(s.vaultV2, 'checked');
  assert.ok((by.get('vault_v2_adapter') ?? 0n) > s.marketTotalSupplyAssets / 2n);
});
