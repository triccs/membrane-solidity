// pull/metamorpho.ts against a mock chain: factories, CreateMetaMorpho discovery, vault reads at a block (queues, config,
// Morpho positions → assets, idle markets, V1.0/V1.1 from lostAssets()), the vaults whose withdrawQueue holds a market,
// and the market's suppliers classified (MetaMorpho, Vault V2 adapter, other). No network.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRpcClient } from '../src/sources/rpc.ts';
import { createMockRpc, filterLogs, type MockLog } from '../src/sources/rpcMock.ts';
import { decodeAbi, encodeAbi, eventSignature, toTopic } from '../src/sources/abi.ts';
import { selectorOf, topicOf } from '../src/sources/keccak.ts';
import { EV, FN } from '../src/sources/pull/selectors.ts';
import {
  discoverMetaMorphoVaults, largestMetaMorphoVaults, marketSuppliers, METAMORPHO_EVENTS, METAMORPHO_FACTORIES, MM_EV, MM_FN, MORPHO_BLUE, readMetaMorphoVault,
  readMetaMorphoVaults, toAssetsDown, VAULT_V2_FACTORY, vaultsHoldingMarket, verifyMetaMorphoFactories,
} from '../src/sources/pull/metamorpho.ts';

const addr = (n: number) => '0x' + n.toString(16).padStart(40, '0');
const id = (n: number) => '0x' + n.toString(16).padStart(64, '0');
const ZERO = addr(0);
const USDC = addr(0xa0);
const DAI = addr(0xda);
const PT = addr(0xb1);
const ORACLE = addr(0xc1);
const IRM = addr(0xc2);
const [F10, F11] = [METAMORPHO_FACTORIES[0]!.address, METAMORPHO_FACTORIES[1]!.address];
const V2F = VAULT_V2_FACTORY.address;
const VA = addr(0x1a); // V1.0 vault: holds ID1 and the idle market
const VB = addr(0x1b); // V1.1 vault: holds ID1
const VC = addr(0x1c); // V1.1 vault, USDC, ID1 not enabled
const VD = addr(0x1d); // V1.1 vault, DAI
const P2 = addr(0x2a); // Vault V2
const AD = addr(0x2b); // its Morpho market adapter
const EOA = addr(0x3a);
const GONE = addr(0x3b); // supplied then withdrew
const ID1 = id(0x111);
const IDLE = id(0x222);
const BLOCK = 25_000_000;
const E6 = 10n ** 6n;
const SH = 10n ** 12n; // shares per asset unit at the start (VIRTUAL_SHARES 1e6)

const markets: Record<string, { params: [string, string, string, string, bigint]; totals: bigint[] }> = {
  [ID1]: { params: [USDC, PT, ORACLE, IRM, 915n * 10n ** 15n], totals: [1_000_000n * E6, 1_000_000n * SH, 900_000n * E6, 900_000n * SH, 123n, 0n] },
  [IDLE]: { params: [USDC, ZERO, ZERO, ZERO, 0n], totals: [50_000n * E6, 50_000n * SH, 0n, 0n, 124n, 0n] },
};
const positions: Record<string, bigint> = {
  [`${ID1}:${VA}`]: 100_000n * SH, [`${IDLE}:${VA}`]: 20_000n * SH, [`${ID1}:${VB}`]: 300_000n * SH, [`${IDLE}:${VC}`]: 30_000n * SH,
  [`${ID1}:${AD}`]: 500_000n * SH, [`${ID1}:${EOA}`]: 100_000n * SH,
};
interface V { asset: string; wq: string[]; sq: string[]; lost: bigint | null; ta: bigint; name: string; enabled: string[]; morpho?: string }
const vaults: Record<string, V> = {
  [VA]: { asset: USDC, wq: [IDLE, ID1], sq: [ID1], lost: null, ta: 120_000n * E6 + 3n, name: 'Vault A', enabled: [IDLE, ID1] },
  [VB]: { asset: USDC, wq: [ID1], sq: [ID1], lost: 5n, ta: 300_000n * E6 + 7n, name: 'Vault B', enabled: [ID1] },
  [VC]: { asset: USDC, wq: [IDLE], sq: [IDLE], lost: 0n, ta: 30_000n * E6, name: 'Vault C', enabled: [IDLE] },
  [VD]: { asset: DAI, wq: [], sq: [], lost: 0n, ta: 0n, name: 'Vault D', enabled: [] },
};
const factoryOf: Record<string, string> = { [VA]: F10, [VB]: F11, [VC]: F11, [VD]: F11 };

const W = (types: string[], vals: unknown[]) => encodeAbi(types, vals as never);
const revert = { error: { code: 3, message: 'execution reverted' } };

function chain(o: { badFactoryMorpho?: boolean; vaultMorpho?: string } = {}) {
  const code = new Set([MORPHO_BLUE, F10, F11, V2F, VA, VB, VC, VD, P2, AD, USDC, DAI]);
  const createLog = (vault: string, i: number): MockLog => ({
    address: factoryOf[vault]!, blockNumber: 20_000_000 + i, logIndex: 0,
    topics: [MM_EV.createMetaMorpho.hash, toTopic(vault), toTopic(addr(0x99)), toTopic(vaults[vault]!.asset)],
    data: encodeAbi(['address', 'uint256', 'string', 'string', 'bytes32'], [addr(0x98), 86_400n, vaults[vault]!.name, 'SYM' + i, id(i)]),
  });
  const supplyLog = (who: string, i: number): MockLog => ({
    address: MORPHO_BLUE, blockNumber: 21_000_000 + i, logIndex: i,
    topics: [EV.morphoSupply.hash, ID1, toTopic(addr(0x77)), toTopic(who)], data: encodeAbi(['uint256', 'uint256'], [1n, 1n]),
  });
  const logs: MockLog[] = [
    ...[VA, VB, VC, VD].map(createLog),
    // a CreateMetaMorpho from a contract that is not a known factory is never scanned
    { ...createLog(VB, 9), address: addr(0xbad) },
    ...[VA, VB, AD, EOA, GONE, VA].map(supplyLog),
  ];
  return createMockRpc({
    latest: 26_000_000,
    code: (a) => (code.has(a) ? '0x6001' : '0x'),
    logs: (f) => filterLogs(logs, f),
    call: (to, data) => {
      const sel = data.slice(0, 10);
      const args = (types: string[]) => decodeAbi(types, '0x' + data.slice(10));
      if (to === MORPHO_BLUE) {
        if (sel === FN.morphoMarket.hash) { const m = markets[args(['bytes32'])[0] as string]; return W(Array(6).fill('uint128'), m ? m.totals : [0n, 0n, 0n, 0n, 0n, 0n]); }
        if (sel === FN.idToMarketParams.hash) { const m = markets[args(['bytes32'])[0] as string]; return W(['address', 'address', 'address', 'address', 'uint256'], m ? m.params : [ZERO, ZERO, ZERO, ZERO, 0n]); }
        if (sel === FN.morphoPosition.hash) { const [i, u] = args(['bytes32', 'address']) as string[]; return W(['uint256', 'uint128', 'uint128'], [positions[`${i}:${u}`] ?? 0n, 0n, 0n]); }
      }
      if (to === F10 || to === F11) {
        if (sel === MM_FN.MORPHO.hash) return W(['address'], [o.badFactoryMorpho && to === F11 ? addr(0xdead) : MORPHO_BLUE]);
        if (sel === MM_FN.isMetaMorpho.hash) return W(['bool'], [factoryOf[args(['address'])[0] as string] === to]);
      }
      if (to === V2F && sel === MM_FN.isVaultV2.hash) return W(['bool'], [args(['address'])[0] === P2]);
      if (to === P2 && sel === MM_FN.isAdapter.hash) return W(['bool'], [args(['address'])[0] === AD]);
      if (to === AD && sel === MM_FN.parentVault.hash) return W(['address'], [P2]);
      if (to === USDC || to === DAI) {
        if (sel === FN.decimals.hash) return W(['uint8'], [to === USDC ? 6n : 18n]);
        if (sel === FN.balanceOf.hash) return W(['uint256'], [args(['address'])[0] === VA ? 11n : 0n]);
      }
      const v = vaults[to];
      if (v) {
        switch (sel) {
          case MM_FN.MORPHO.hash: return W(['address'], [o.vaultMorpho && to === VB ? o.vaultMorpho : MORPHO_BLUE]);
          case MM_FN.asset.hash: return W(['address'], [v.asset]);
          case MM_FN.totalAssets.hash: return W(['uint256'], [v.ta]);
          case FN.totalSupply.hash: return W(['uint256'], [v.ta * 10n ** 12n]);
          case FN.decimals.hash: return W(['uint8'], [18n]);
          case MM_FN.withdrawQueueLength.hash: return W(['uint256'], [BigInt(v.wq.length)]);
          case MM_FN.supplyQueueLength.hash: return W(['uint256'], [BigInt(v.sq.length)]);
          case MM_FN.withdrawQueue.hash: { const k = Number(args(['uint256'])[0]); return k < v.wq.length ? W(['bytes32'], [v.wq[k]]) : revert; }
          case MM_FN.supplyQueue.hash: { const k = Number(args(['uint256'])[0]); return k < v.sq.length ? W(['bytes32'], [v.sq[k]]) : revert; }
          case MM_FN.lostAssets.hash: return v.lost === null ? revert : W(['uint256'], [v.lost]);
          case MM_FN.name.hash: return W(['string'], [v.name]);
          case MM_FN.symbol.hash: return W(['string'], ['S']);
          case MM_FN.config.hash: { const i = args(['bytes32'])[0] as string; return W(['uint184', 'bool', 'uint64'], [v.enabled.includes(i) ? 10n ** 15n : 0n, v.enabled.includes(i), 0n]); }
        }
      }
      return code.has(to) ? revert : '0x'; // an EOA answers every call with empty data
    },
  });
}

test('selectors and the CreateMetaMorpho topic recompute from their signatures', () => {
  for (const [k, e] of Object.entries(MM_FN)) assert.equal(selectorOf(e.sig), e.hash, k);
  assert.equal(topicOf(MM_EV.createMetaMorpho.sig), MM_EV.createMetaMorpho.hash);
  assert.equal(eventSignature('CreateMetaMorpho', METAMORPHO_EVENTS.CreateMetaMorpho), MM_EV.createMetaMorpho.sig);
  assert.equal(topicOf(eventSignature('Supply', METAMORPHO_EVENTS.MorphoSupply)), EV.morphoSupply.hash);
});

test('factory constants: lower-case, distinct, V1.0 before V1.1; Vault V2 factory after both', () => {
  assert.deepEqual(METAMORPHO_FACTORIES.map((f) => f.version), ['v1.0', 'v1.1']);
  for (const f of METAMORPHO_FACTORIES) assert.match(f.address, /^0x[0-9a-f]{40}$/);
  assert.ok(METAMORPHO_FACTORIES[0]!.firstCreateBlock < METAMORPHO_FACTORIES[1]!.firstCreateBlock);
  assert.ok(VAULT_V2_FACTORY.deployBlock > METAMORPHO_FACTORIES[1]!.firstCreateBlock);
  assert.match(VAULT_V2_FACTORY.address, /^0x[0-9a-f]{40}$/);
});

test('verifyMetaMorphoFactories: code + MORPHO() at the block; a factory not live yet is skipped; a wrong MORPHO() throws', async () => {
  const c = createRpcClient({ url: 'mock://', fetch: chain().fetch });
  const ok = await verifyMetaMorphoFactories(c, BLOCK);
  assert.equal(ok.checks.length, 2);
  assert.ok(ok.checks.every((x) => x.ok && x.code_bytes === 2));
  const early = await verifyMetaMorphoFactories(c, 19_000_000);
  assert.deepEqual(early.skipped.map((f) => f.version), ['v1.1']);
  const bad = createRpcClient({ url: 'mock://', fetch: chain({ badFactoryMorpho: true }).fetch });
  await assert.rejects(verifyMetaMorphoFactories(bad, BLOCK), /MORPHO\(\) = 0x0+dead/);
});

test('discoverMetaMorphoVaults: CreateMetaMorpho from the two factories only, filtered by asset', async () => {
  const c = createRpcClient({ url: 'mock://', fetch: chain().fetch });
  const all = await discoverMetaMorphoVaults(c, { toBlock: BLOCK });
  assert.deepEqual(all.map((v) => [v.vault, v.factoryVersion]), [[VA, 'v1.0'], [VB, 'v1.1'], [VC, 'v1.1'], [VD, 'v1.1']]);
  assert.equal(all[0]!.name, 'Vault A');
  assert.equal(all[0]!.asset, USDC);
  const usdc = await discoverMetaMorphoVaults(c, { toBlock: BLOCK, asset: USDC });
  assert.deepEqual(usdc.map((v) => v.vault), [VA, VB, VC]);
  assert.deepEqual(await discoverMetaMorphoVaults(c, { toBlock: 19_000_000 }), []);
});

test('readMetaMorphoVault: queues, config, supply assets from shares, idle market, version from lostAssets(), decimals read on chain', async () => {
  const c = createRpcClient({ url: 'mock://', fetch: chain().fetch });
  const a = await readMetaMorphoVault(c, VA, BLOCK);
  assert.equal(a.version, 'v1.0');
  assert.equal(a.lostAssets, null);
  assert.deepEqual([a.assetDecimals, a.vaultDecimals], [6, 18]);
  assert.deepEqual(a.withdrawQueue, [IDLE, ID1]);
  assert.deepEqual(a.supplyQueue, [ID1]);
  const [idle, m1] = a.markets;
  assert.equal(idle!.idle, true);
  assert.equal(m1!.idle, false);
  assert.equal(m1!.supplyIndex, 0);
  assert.equal(idle!.supplyIndex, null);
  assert.equal(m1!.supplyAssets, toAssetsDown(100_000n * SH, 1_000_000n * E6, 1_000_000n * SH));
  assert.equal(a.idleAssets, idle!.supplyAssets);
  assert.equal(a.marketAssets, idle!.supplyAssets + m1!.supplyAssets);
  assert.equal(a.accrualGap, a.totalAssets - a.marketAssets);
  assert.equal(a.assetBalance, 11n);
  const [b] = await readMetaMorphoVaults(c, [VB], BLOCK);
  assert.equal(b!.version, 'v1.1');
  assert.equal(b!.lostAssets, 5n);
  assert.equal(b!.accrualGap, b!.totalAssets - b!.marketAssets - 5n);
  // toAssetsDown rounds down with the virtual shares (SharesMathLib.sol:32-34)
  assert.equal(toAssetsDown(10n ** 6n - 1n, 0n, 0n), 0n);
  assert.equal(toAssetsDown(10n ** 6n, 0n, 0n), 1n);
  assert.equal(toAssetsDown(2n * 10n ** 6n, 1n, 10n ** 6n), 2n);
  const bad = createRpcClient({ url: 'mock://', fetch: chain({ vaultMorpho: addr(0xeee) }).fetch });
  await assert.rejects(readMetaMorphoVaults(bad, [VA, VB], BLOCK), /MORPHO\(\) = .*not 0xbbbb/);
});

test('vaultsHoldingMarket: vaults whose withdrawQueue holds the id, largest supply first; disabled and other-asset vaults excluded', async () => {
  const m = chain();
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const h = await vaultsHoldingMarket(c, ID1, BLOCK);
  assert.equal(h.loanToken, USDC);
  assert.equal(h.loanDecimals, 6);
  assert.equal(h.scanned, 3); // VA, VB, VC (USDC); VD is DAI
  assert.deepEqual(h.vaults.map((v) => [v.vault, v.version, v.withdrawIndex, v.withdrawQueueLength]), [[VB, 'v1.1', 0, 1], [VA, 'v1.0', 1, 2]]);
  assert.equal(h.vaults[0]!.supplyAssets, toAssetsDown(300_000n * SH, 1_000_000n * E6, 1_000_000n * SH));
  assert.ok(Math.abs(h.vaults[0]!.shareOfMarketSupply! - 0.3) < 1e-9);
  assert.equal(h.factoryChecks.length, 2);
  // config(id) was asked of every USDC vault, never of the DAI vault
  const cfgTargets = m.requests.filter((r) => r.method === 'eth_call' && (r.params[0] as { data: string }).data.startsWith(MM_FN.config.hash))
    .map((r) => (r.params[0] as { to: string }).to.toLowerCase());
  assert.ok(!cfgTargets.includes(VD));
  await assert.rejects(vaultsHoldingMarket(c, id(0x999), BLOCK), /not created/);
});

test('marketSuppliers: every supplier with shares at the block, classified; the Supply-log universe is complete', async () => {
  const c = createRpcClient({ url: 'mock://', fetch: chain().fetch });
  const s = await marketSuppliers(c, ID1, BLOCK);
  assert.equal(s.vaultV2, 'checked');
  assert.equal(s.sharesComplete, true);
  assert.deepEqual(s.suppliers.map((x) => [x.address, x.kind, x.parentVault]), [
    [AD, 'vault_v2_adapter', P2], [VB, 'metamorpho_v1.1', null], [VA, 'metamorpho_v1.0', null], [EOA, 'other', null], // ties by address
  ]);
  assert.ok(!s.suppliers.some((x) => x.address === GONE));
  // before the Vault V2 factory: V2 classification skipped and labelled
  const early = await marketSuppliers(c, ID1, 23_000_000);
  assert.equal(early.vaultV2, 'skipped_factory_not_deployed');
  assert.equal(early.suppliers.find((x) => x.address === AD)!.kind, 'other');
  assert.ok(early.labels.some((l) => l.startsWith('vault_v2 skipped')));
});

test('largestMetaMorphoVaults: vaults of the asset by totalAssets at the block', async () => {
  const c = createRpcClient({ url: 'mock://', fetch: chain().fetch });
  const r = await largestMetaMorphoVaults(c, USDC, BLOCK, 2);
  assert.equal(r.scanned, 3);
  assert.deepEqual(r.ranked.map((v) => [v.vault, v.totalAssets]), [[VB, 300_000n * E6 + 7n], [VA, 120_000n * E6 + 3n]]);
  assert.ok(r.labels.some((l) => l.includes('Vault V2')));
});
