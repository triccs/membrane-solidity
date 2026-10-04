// MetaMorpho (Morpho Vault V1.0 and V1.1) discovery and reads at a block, and Morpho Vault V2 detection among a
// market's suppliers. Spec §5 address kit (E4 "To resolve: every MetaMorpho vault whose withdrawQueue holds the USDC
// market id at t0"; E3 "the largest MetaMorpho USDC vault at the start block") and §6.2 "Vault, queue walk".
//
// Sources (cloned 2026-10-04):
//   MM10  = morpho-org/metamorpho@ded84e59           MM11 = morpho-org/metamorpho-v1.1@3b17547e
//   VV2   = morpho-org/vault-v2@30ca75f6             MORPHO = morpho-org/morpho-blue@8e26ca6a8d:src
//   SDK   = morpho-org/sdks@02bf56d6 packages/morpho-ts/src/addresses.ts
//   DOCS  = docs.morpho.org/get-started/resources/addresses/ (fetched 2026-10-04)
//
//   Vault reads (MM10/src/MetaMorpho.sol, same lines in MM11/src/MetaMorphoV1_1.sol): MORPHO() :59, config(id) :76 →
//     (uint184 cap, bool enabled, uint64 removableAt) (MM10/src/libraries/PendingLib.sol:4-12; enabled = "the market is in
//     the withdraw queue" :8), supplyQueue(i) :100, withdrawQueue(i) :103, supplyQueueLength() :450, withdrawQueueLength()
//     :455; V1.1 only: lostAssets() (MM11 :109). totalAssets() = Σ over the withdraw queue of MORPHO.expectedSupplyAssets
//     (MM10 :589-593; V1.1 adds lostAssets, MM11 :601-607). asset(), totalSupply(), decimals() are ERC-4626 / ERC-20.
//   Idle supply: markets with address(0) as oracle or collateral cannot be borrowed from (MM10/README.md:104-119).
//   Supply assets: Morpho position(id, vault).supplyShares → toAssetsDown(shares, totalSupplyAssets, totalSupplyShares)
//     = shares·(totalAssets + 1)/(totalShares + 1e6) (MORPHO/libraries/SharesMathLib.sol:20,24,32-34), at the market's
//     stored totals: interest since market.lastUpdate is NOT accrued (the vault's totalAssets() accrues it; the
//     difference is reported as accrual_gap).
//   Factories: isMetaMorpho(address) (MM10/src/MetaMorphoFactory.sol:25,52; MM11/src/MetaMorphoV1_1Factory.sol:25,52),
//     CreateMetaMorpho (MM10/src/libraries/EventsLib.sol:99-108; MM11 :108-117, same signature).
//   Vault V2: VaultV2Factory.isVaultV2 (VV2/src/VaultV2Factory.sol:9), VaultV2.isAdapter (VV2/src/VaultV2.sol:190),
//     adapter.parentVault() (VV2/src/adapters/MorphoMarketV1AdapterV2.sol:42). A V2 vault reaches a Morpho market only
//     through an adapter, so V2 holders are found among the market's suppliers, not by a queue.

import { decodeLog, toTopic, type AbiValue, type EventParam } from '../abi.ts';
import { getLogs, type RpcClient } from '../rpc.ts';
import { callMany, maybe, must, sameAddress, verifyContracts, type ContractCheck, type TypedCall } from './common.ts';
import { MORPHO_VIRTUAL_ASSETS, MORPHO_VIRTUAL_SHARES } from './morpho.ts';
import { EV, FN, type SigEntry } from './selectors.ts';

/**
 * Basis of every queue-walk column (walk_liquidity_raw, queue_walk_available_raw, withdrawable_raw): Σ min(vault supply_i,
 * market_i supply − borrow) at each market's STORED totals, not accrued to the block. Accrual moves a market's supply and
 * borrow together (liquidity unchanged) and raises only the vault's supply_i, so the walk under-states the vault's own
 * maxWithdraw (MetaMorpho expectedSupplyAssets) by at most the vault's accrual gap (totalAssets − Σ stored supply_i −
 * lostAssets). The build measures that bound per table (MANIFEST proxy register `walk_accrual_basis`).
 */
export const WALK_BASIS_STORED = 'stored market totals, not accrued: under-states maxWithdraw by at most the accrual gap (totalAssets − Σ stored supply − lostAssets)' as const;

/** Morpho Blue on Ethereum (spec §5 E4 address kit; SDK :100). */
export const MORPHO_BLUE = '0xbbbbbbbbbb9cc5e90e3b3af64bdaf62c37eeffcb';
/** Morpho Blue deployment block (SDK :977): the lower bound of every factory and market log scan. */
export const MORPHO_BLUE_DEPLOY_BLOCK = 18_883_124;

export type MetaMorphoVersion = 'v1.0' | 'v1.1';

export interface FactoryInfo { version: MetaMorphoVersion; address: string; firstCreateBlock: number; source: string }

/**
 * MetaMorpho factories on Ethereum. Chain check (2026-10-04, tenderly, eth_getLogs topic0 = CreateMetaMorpho, no address
 * filter, blocks 18,883,124 – 25,829,822): exactly these two contracts emitted it (V1.0: 88 vaults, first at 18,927,491;
 * V1.1: 362 vaults, first at 21,450,663). Versions are confirmed per vault on chain (lostAssets() exists only in V1.1).
 */
export const METAMORPHO_FACTORIES: readonly FactoryInfo[] = [
  {
    version: 'v1.0', address: '0xa9c3d3a366466fa809d1ae982fb2c46e5fc41101', firstCreateBlock: 18_927_491,
    source: 'DOCS "MetaMorpho Factory [OLD]"; code MM10/src/MetaMorphoFactory.sol; not in the MM10 repo or SDK; chain scan above',
  },
  {
    version: 'v1.1', address: '0x1897a8997241c1cd4bd0698647e4eb7213535c24', firstCreateBlock: 21_450_663,
    source: 'SDK :112 metaMorphoFactory (deployment block 21,439,510 at :982); DOCS "MetaMorpho Factory V1.1"; code MM11/src/MetaMorphoV1_1Factory.sol',
  },
];

/** Morpho Vault V2 factory on Ethereum (SDK :113, deployment block 23,375,073 at :983; DOCS "VaultV2Factory"). */
export const VAULT_V2_FACTORY = { address: '0xa1d94f746defa1928926b84fb2596c06926c0405', deployBlock: 23_375_073, source: 'SDK :113,:983; DOCS' } as const;

/** Selectors used here (recomputed by test/sources.metamorpho.test.ts). Request: move into selectors.ts. */
export const MM_FN = {
  asset: { sig: 'asset()', hash: '0x38d52e0f', source: 'EIP-4626' },
  totalAssets: { sig: 'totalAssets()', hash: '0x01e1d114', source: 'EIP-4626; MM10/src/MetaMorpho.sol:589' },
  name: { sig: 'name()', hash: '0x06fdde03', source: 'EIP-20' },
  symbol: { sig: 'symbol()', hash: '0x95d89b41', source: 'EIP-20' },
  MORPHO: { sig: 'MORPHO()', hash: '0x3acb5624', source: 'MM10/src/MetaMorpho.sol:59; MM10/src/MetaMorphoFactory.sol:20' },
  withdrawQueue: { sig: 'withdrawQueue(uint256)', hash: '0x62518ddf', source: 'MM10/src/MetaMorpho.sol:103' },
  withdrawQueueLength: { sig: 'withdrawQueueLength()', hash: '0x33f91ebb', source: 'MM10/src/MetaMorpho.sol:455' },
  supplyQueue: { sig: 'supplyQueue(uint256)', hash: '0xf7d18521', source: 'MM10/src/MetaMorpho.sol:100' },
  supplyQueueLength: { sig: 'supplyQueueLength()', hash: '0xa17b3130', source: 'MM10/src/MetaMorpho.sol:450' },
  config: { sig: 'config(bytes32)', hash: '0xcc718f76', source: 'MM10/src/MetaMorpho.sol:76; MM10/src/interfaces/IMetaMorpho.sol:194' },
  lostAssets: { sig: 'lostAssets()', hash: '0x21cb4b14', source: 'MM11/src/MetaMorphoV1_1.sol:109' },
  isMetaMorpho: { sig: 'isMetaMorpho(address)', hash: '0x29b5352c', source: 'MM10/src/MetaMorphoFactory.sol:25' },
  isVaultV2: { sig: 'isVaultV2(address)', hash: '0x5edec50d', source: 'VV2/src/VaultV2Factory.sol:9' },
  isAdapter: { sig: 'isAdapter(address)', hash: '0x68c18beb', source: 'VV2/src/VaultV2.sol:190' },
  parentVault: { sig: 'parentVault()', hash: '0x0fe36536', source: 'VV2/src/adapters/MorphoMarketV1AdapterV2.sol:42' },
} as const satisfies Record<string, SigEntry>;

export const MM_EV = {
  createMetaMorpho: {
    sig: 'CreateMetaMorpho(address,address,address,uint256,address,string,string,bytes32)',
    hash: '0xed8c95d05909b0f217f3e68171ef917df4b278d5addfe4dda888e90279be7d1d', source: 'MM10/src/libraries/EventsLib.sol:99-108; MM11 :108-117',
  },
} as const satisfies Record<string, SigEntry>;

const P = (type: string, name: string, indexed = false): EventParam => ({ type, name, indexed });

export const METAMORPHO_EVENTS = {
  CreateMetaMorpho: [P('address', 'metaMorpho', true), P('address', 'caller', true), P('address', 'initialOwner'), P('uint256', 'initialTimelock'),
    P('address', 'asset', true), P('string', 'name'), P('string', 'symbol'), P('bytes32', 'salt')],
  MorphoSupply: [P('bytes32', 'id', true), P('address', 'caller', true), P('address', 'onBehalf', true), P('uint256', 'assets'), P('uint256', 'shares')],
} as const;

const ZERO = '0x0000000000000000000000000000000000000000';

export function toAssetsDown(shares: bigint, totalAssets: bigint, totalShares: bigint): bigint {
  return (shares * (totalAssets + MORPHO_VIRTUAL_ASSETS)) / (totalShares + MORPHO_VIRTUAL_SHARES);
}

// ---------------------------------------------------------------------------------------------------------------
// Factories and discovery
// ---------------------------------------------------------------------------------------------------------------

/** Each factory deployed by `block`: code at the block and MORPHO() = Morpho Blue. Factories not yet live are skipped. */
export async function verifyMetaMorphoFactories(c: RpcClient, block: number): Promise<{ checks: ContractCheck[]; live: FactoryInfo[]; skipped: FactoryInfo[] }> {
  const live = METAMORPHO_FACTORIES.filter((f) => f.firstCreateBlock <= block);
  const skipped = METAMORPHO_FACTORIES.filter((f) => f.firstCreateBlock > block);
  const checks = await verifyContracts(c, live.map((f) => ({
    address: f.address, identity: { sig: MM_FN.MORPHO.sig, returns: ['address'] },
    expect: (v: AbiValue[]) => (sameAddress(v[0], MORPHO_BLUE) ? true : `MORPHO() = ${String(v[0])}`),
  })), block);
  const bad = checks.find((x) => !x.ok);
  if (bad) throw new Error(`metamorpho: factory ${bad.address} failed its check at block ${block}: ${bad.reason}`);
  return { checks, live, skipped };
}

export interface MetaMorphoVaultInfo {
  vault: string; factory: string; factoryVersion: MetaMorphoVersion; createdBlock: number; txHash: string; logIndex: number;
  asset: string; name: string; symbol: string; initialOwner: string; caller: string;
}

/** Vaults created by the factories in [fromBlock, toBlock] (CreateMetaMorpho logs), optionally for one asset; sorted by creation. */
export async function discoverMetaMorphoVaults(c: RpcClient, o: { toBlock: number; fromBlock?: number; asset?: string }): Promise<MetaMorphoVaultInfo[]> {
  const fromBlock = o.fromBlock ?? MORPHO_BLUE_DEPLOY_BLOCK;
  const topics: (string | null)[] = [MM_EV.createMetaMorpho.hash, null, null, o.asset ? toTopic(o.asset) : null];
  while (topics.length > 1 && topics[topics.length - 1] === null) topics.pop();
  const logs = await getLogs(c, { address: METAMORPHO_FACTORIES.map((f) => f.address), topics, fromBlock, toBlock: o.toBlock });
  return logs.map((l) => {
    const f = METAMORPHO_FACTORIES.find((x) => sameAddress(l.address, x.address));
    if (!f) throw new Error(`metamorpho: CreateMetaMorpho from unexpected address ${l.address}`);
    const d = decodeLog('CreateMetaMorpho', METAMORPHO_EVENTS.CreateMetaMorpho, l);
    return {
      vault: (d.metaMorpho as string).toLowerCase(), factory: f.address, factoryVersion: f.version, createdBlock: Number(BigInt(l.blockNumber)),
      txHash: l.transactionHash, logIndex: Number(BigInt(l.logIndex)), asset: (d.asset as string).toLowerCase(), name: d.name as string,
      symbol: d.symbol as string, initialOwner: (d.initialOwner as string).toLowerCase(), caller: (d.caller as string).toLowerCase(),
    };
  });
}

// ---------------------------------------------------------------------------------------------------------------
// Vault state at a block
// ---------------------------------------------------------------------------------------------------------------

export interface MarketParamsRead { loanToken: string; collateralToken: string; oracle: string; irm: string; lltv: bigint }

export interface MetaMorphoMarketPosition {
  id: string;
  withdrawIndex: number;
  /** Position in the supply queue, null when absent. */
  supplyIndex: number | null;
  cap: bigint; enabled: boolean; removableAt: bigint;
  supplyShares: bigint;
  /** toAssetsDown at the market's stored totals (no interest since market.lastUpdate). */
  supplyAssets: bigint;
  marketTotalSupplyAssets: bigint; marketTotalBorrowAssets: bigint; marketLastUpdate: bigint;
  params: MarketParamsRead;
  /** address(0) oracle or collateral: cannot be borrowed from (MM10/README.md:108). */
  idle: boolean;
}

export interface MetaMorphoVaultState {
  vault: string; block: number;
  /** From chain: lostAssets() answers only on V1.1. */
  version: MetaMorphoVersion;
  name: string | null; symbol: string | null;
  asset: string; assetDecimals: number; vaultDecimals: number;
  totalAssets: bigint; totalSupply: bigint; lostAssets: bigint | null;
  withdrawQueue: string[]; supplyQueue: string[];
  markets: MetaMorphoMarketPosition[];
  /** Σ supplyAssets over idle markets. */
  idleAssets: bigint;
  /** Σ supplyAssets over every withdraw-queue market. */
  marketAssets: bigint;
  /** asset.balanceOf(vault): tokens held outside Morpho (not in totalAssets; skimmable). */
  assetBalance: bigint;
  /** totalAssets − marketAssets − (lostAssets ?? 0): interest accrued since each market's lastUpdate (≥ 0 expected). */
  accrualGap: bigint;
  labels: string[];
}

const marketParamsOf = (v: AbiValue[]): MarketParamsRead => {
  const [loanToken, collateralToken, oracle, irm, lltv] = v as [string, string, string, string, bigint];
  return { loanToken: loanToken.toLowerCase(), collateralToken: collateralToken.toLowerCase(), oracle: oracle.toLowerCase(), irm: irm.toLowerCase(), lltv };
};

/** Reads many vaults at one block in three batched rounds. Throws when a vault's MORPHO() is not Morpho Blue. */
export async function readMetaMorphoVaults(c: RpcClient, vaults: readonly string[], block: number, o: { morpho?: string } = {}): Promise<MetaMorphoVaultState[]> {
  const morpho = (o.morpho ?? MORPHO_BLUE).toLowerCase();
  const vs = vaults.map((v) => v.toLowerCase());
  if (vs.length === 0) return [];
  // round 1: scalar reads
  const R1: Omit<TypedCall, 'to'>[] = [
    { sig: MM_FN.MORPHO.sig, returns: ['address'] }, { sig: MM_FN.asset.sig, returns: ['address'] },
    { sig: MM_FN.totalAssets.sig, returns: ['uint256'] }, { sig: FN.totalSupply.sig, returns: ['uint256'] },
    { sig: FN.decimals.sig, returns: ['uint8'] }, { sig: MM_FN.withdrawQueueLength.sig, returns: ['uint256'] },
    { sig: MM_FN.supplyQueueLength.sig, returns: ['uint256'] }, { sig: MM_FN.lostAssets.sig, returns: ['uint256'] },
    { sig: MM_FN.name.sig, returns: ['string'] }, { sig: MM_FN.symbol.sig, returns: ['string'] },
  ];
  const r1 = await callMany(c, vs.flatMap((v) => R1.map((x) => ({ ...x, to: v }))), block);
  const base = vs.map((v, i) => {
    const at = (k: number) => r1[i * R1.length + k]!;
    const m = must(at(0), `${v}.MORPHO()`)[0] as string;
    if (!sameAddress(m, morpho)) throw new Error(`metamorpho: ${v}.MORPHO() = ${m}, not ${morpho}`);
    const lost = maybe(at(7));
    return {
      vault: v, asset: (must(at(1), `${v}.asset()`)[0] as string).toLowerCase(), totalAssets: must(at(2), `${v}.totalAssets()`)[0] as bigint,
      totalSupply: must(at(3), `${v}.totalSupply()`)[0] as bigint, vaultDecimals: Number(must(at(4), `${v}.decimals()`)[0] as bigint),
      wqLen: Number(must(at(5), `${v}.withdrawQueueLength()`)[0] as bigint), sqLen: Number(must(at(6), `${v}.supplyQueueLength()`)[0] as bigint),
      lostAssets: lost ? (lost[0] as bigint) : null,
      name: (maybe(at(8))?.[0] as string | undefined) ?? null, symbol: (maybe(at(9))?.[0] as string | undefined) ?? null,
    };
  });
  // round 2: queues, asset decimals and balances
  const assets = [...new Set(base.map((b) => b.asset))];
  const r2calls: TypedCall[] = [];
  for (const b of base) {
    for (let k = 0; k < b.wqLen; k++) r2calls.push({ to: b.vault, sig: MM_FN.withdrawQueue.sig, args: [BigInt(k)], returns: ['bytes32'] });
    for (let k = 0; k < b.sqLen; k++) r2calls.push({ to: b.vault, sig: MM_FN.supplyQueue.sig, args: [BigInt(k)], returns: ['bytes32'] });
    r2calls.push({ to: b.asset, sig: FN.balanceOf.sig, args: [b.vault], returns: ['uint256'] });
  }
  for (const a of assets) r2calls.push({ to: a, sig: FN.decimals.sig, returns: ['uint8'] });
  const r2 = await callMany(c, r2calls, block);
  let p = 0;
  const queues = base.map((b) => {
    const wq: string[] = [];
    const sq: string[] = [];
    for (let k = 0; k < b.wqLen; k++) wq.push((must(r2[p++]!, `${b.vault}.withdrawQueue(${k})`)[0] as string).toLowerCase());
    for (let k = 0; k < b.sqLen; k++) sq.push((must(r2[p++]!, `${b.vault}.supplyQueue(${k})`)[0] as string).toLowerCase());
    const bal = must(r2[p++]!, `${b.asset}.balanceOf(${b.vault})`)[0] as bigint;
    return { wq, sq, bal };
  });
  const assetDecimals = new Map<string, number>();
  for (const a of assets) assetDecimals.set(a, Number(must(r2[p++]!, `${a}.decimals()`)[0] as bigint));
  // round 3: per (vault, market) config and position; per market totals and params
  const ids = [...new Set(queues.flatMap((q) => q.wq))];
  const r3calls: TypedCall[] = [];
  base.forEach((b, i) => {
    for (const id of queues[i]!.wq) {
      r3calls.push({ to: b.vault, sig: MM_FN.config.sig, args: [id], returns: ['uint184', 'bool', 'uint64'] });
      r3calls.push({ to: morpho, sig: FN.morphoPosition.sig, args: [id, b.vault], returns: ['uint256', 'uint128', 'uint128'] });
    }
  });
  for (const id of ids) {
    r3calls.push({ to: morpho, sig: FN.morphoMarket.sig, args: [id], returns: ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'] });
    r3calls.push({ to: morpho, sig: FN.idToMarketParams.sig, args: [id], returns: ['address', 'address', 'address', 'address', 'uint256'] });
  }
  const r3 = await callMany(c, r3calls, block);
  const perVault = base.map((_, i) => queues[i]!.wq.length * 2);
  let q = perVault.reduce((s, x) => s + x, 0);
  const markets = new Map<string, { totals: bigint[]; params: MarketParamsRead }>();
  for (const id of ids) {
    const totals = must(r3[q++]!, `market(${id})`) as bigint[];
    const params = marketParamsOf(must(r3[q++]!, `idToMarketParams(${id})`));
    markets.set(id, { totals, params });
  }
  p = 0;
  return base.map((b, i) => {
    const { wq, sq, bal } = queues[i]!;
    const positions: MetaMorphoMarketPosition[] = wq.map((id, k) => {
      const cfg = must(r3[p++]!, `${b.vault}.config(${id})`) as [bigint, boolean, bigint];
      const pos = must(r3[p++]!, `position(${id}, ${b.vault})`) as bigint[];
      const m = markets.get(id)!;
      const [tsa, tss, tba, , lastUpdate] = m.totals as [bigint, bigint, bigint, bigint, bigint, bigint];
      const supplyShares = pos[0]!;
      return {
        id, withdrawIndex: k, supplyIndex: sq.indexOf(id) >= 0 ? sq.indexOf(id) : null, cap: cfg[0], enabled: cfg[1], removableAt: cfg[2],
        supplyShares, supplyAssets: toAssetsDown(supplyShares, tsa, tss), marketTotalSupplyAssets: tsa, marketTotalBorrowAssets: tba,
        marketLastUpdate: lastUpdate, params: m.params, idle: m.params.oracle === ZERO || m.params.collateralToken === ZERO,
      };
    });
    const marketAssets = positions.reduce((s, x) => s + x.supplyAssets, 0n);
    const idleAssets = positions.filter((x) => x.idle).reduce((s, x) => s + x.supplyAssets, 0n);
    const labels = ['supply_assets_basis: market totals at lastUpdate (interest since then not accrued)'];
    const notEnabled = positions.filter((x) => !x.enabled).map((x) => x.id);
    if (notEnabled.length) labels.push(`withdraw-queue markets with config.enabled = false: ${notEnabled.join(',')}`);
    return {
      vault: b.vault, block, version: b.lostAssets === null ? 'v1.0' : 'v1.1', name: b.name, symbol: b.symbol, asset: b.asset,
      assetDecimals: assetDecimals.get(b.asset)!, vaultDecimals: b.vaultDecimals, totalAssets: b.totalAssets, totalSupply: b.totalSupply,
      lostAssets: b.lostAssets, withdrawQueue: wq, supplyQueue: sq, markets: positions, idleAssets, marketAssets, assetBalance: bal,
      accrualGap: b.totalAssets - marketAssets - (b.lostAssets ?? 0n), labels,
    };
  });
}

export async function readMetaMorphoVault(c: RpcClient, vault: string, block: number): Promise<MetaMorphoVaultState> {
  return (await readMetaMorphoVaults(c, [vault], block))[0]!;
}

// ---------------------------------------------------------------------------------------------------------------
// Vaults that hold a market
// ---------------------------------------------------------------------------------------------------------------

export interface MarketHolding {
  vault: string; version: MetaMorphoVersion; factory: string; name: string | null; symbol: string | null;
  withdrawIndex: number; withdrawQueueLength: number; supplyIndex: number | null; cap: bigint;
  supplyShares: bigint; supplyAssets: bigint;
  /** supplyAssets / market totalSupplyAssets. */
  shareOfMarketSupply: number | null;
  vaultTotalAssets: bigint;
}

export interface VaultsHoldingMarket {
  marketId: string; block: number; loanToken: string; loanDecimals: number;
  marketTotalSupplyAssets: bigint; marketTotalSupplyShares: bigint; marketLastUpdate: bigint;
  /** Vaults with the market's loan token created by `block` (the scanned universe). */
  scanned: number;
  vaults: MarketHolding[];
  factoryChecks: ContractCheck[];
  labels: string[];
}

/**
 * Every MetaMorpho vault (V1.0, V1.1) whose withdrawQueue holds `marketId` at `block`, with its supply in that market.
 * Universe: CreateMetaMorpho logs of both factories for the market's loan token up to `block`; filter: config(id).enabled
 * (= in the withdraw queue, PendingLib.sol:8); each hit is then read in full and the queue membership confirmed.
 */
export async function vaultsHoldingMarket(c: RpcClient, marketId: string, block: number, o: { fromBlock?: number } = {}): Promise<VaultsHoldingMarket> {
  const id = marketId.toLowerCase();
  const [mk, mp] = await callMany(c, [
    { to: MORPHO_BLUE, sig: FN.morphoMarket.sig, args: [id], returns: ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'] },
    { to: MORPHO_BLUE, sig: FN.idToMarketParams.sig, args: [id], returns: ['address', 'address', 'address', 'address', 'uint256'] },
  ], block);
  const totals = must(mk!, `market(${id})`) as bigint[];
  if (totals[4] === 0n) throw new Error(`metamorpho: market ${id} not created at block ${block}`);
  const params = marketParamsOf(must(mp!, `idToMarketParams(${id})`));
  const { checks, skipped } = await verifyMetaMorphoFactories(c, block);
  const [dec] = await callMany(c, [{ to: params.loanToken, sig: FN.decimals.sig, returns: ['uint8'] }], block);
  const loanDecimals = Number(must(dec!, `${params.loanToken}.decimals()`)[0] as bigint);
  const universe = await discoverMetaMorphoVaults(c, { toBlock: block, fromBlock: o.fromBlock, asset: params.loanToken });
  const cfg = await callMany(c, universe.map((v) => ({ to: v.vault, sig: MM_FN.config.sig, args: [id], returns: ['uint184', 'bool', 'uint64'] })), block);
  const labels: string[] = [];
  const enabled = universe.filter((v, i) => {
    const r = cfg[i]!;
    if (!r.ok) { labels.push(`config(id) failed on ${v.vault}: ${r.error.message.slice(0, 80)}`); return false; }
    return r.values[1] === true;
  });
  const states = await readMetaMorphoVaults(c, enabled.map((v) => v.vault), block);
  const vaults: MarketHolding[] = [];
  states.forEach((s, i) => {
    const info = enabled[i]!;
    const pos = s.markets.find((x) => x.id === id);
    if (!pos) { labels.push(`config(id).enabled but id not in withdrawQueue: ${s.vault}`); return; }
    if (s.version !== info.factoryVersion) labels.push(`version mismatch on ${s.vault}: factory ${info.factoryVersion}, chain ${s.version}`);
    vaults.push({
      vault: s.vault, version: s.version, factory: info.factory, name: s.name, symbol: s.symbol, withdrawIndex: pos.withdrawIndex,
      withdrawQueueLength: s.withdrawQueue.length, supplyIndex: pos.supplyIndex, cap: pos.cap, supplyShares: pos.supplyShares,
      supplyAssets: pos.supplyAssets, shareOfMarketSupply: totals[0] === 0n ? null : Number((pos.supplyAssets * 10n ** 18n) / totals[0]!) / 1e18,
      vaultTotalAssets: s.totalAssets,
    });
  });
  vaults.sort((a, b) => (a.supplyAssets === b.supplyAssets ? (a.vault < b.vault ? -1 : 1) : a.supplyAssets > b.supplyAssets ? -1 : 1));
  for (const f of skipped) labels.push(`factory ${f.version} ${f.address} skipped: first vault at ${f.firstCreateBlock} > block`);
  labels.push('supply_assets_basis: market totals at lastUpdate (interest since then not accrued)');
  return {
    marketId: id, block, loanToken: params.loanToken, loanDecimals, marketTotalSupplyAssets: totals[0]!, marketTotalSupplyShares: totals[1]!,
    marketLastUpdate: totals[4]!, scanned: universe.length, vaults, factoryChecks: checks, labels,
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Every supplier of a market, classified (MetaMorpho V1.0 / V1.1, Vault V2 adapter, other)
// ---------------------------------------------------------------------------------------------------------------

export type SupplierKind = 'metamorpho_v1.0' | 'metamorpho_v1.1' | 'vault_v2_adapter' | 'other';

export interface MarketSupplier { address: string; kind: SupplierKind; parentVault: string | null; supplyShares: bigint; supplyAssets: bigint }

export interface MarketSuppliers {
  marketId: string; block: number; suppliers: MarketSupplier[];
  /** Σ suppliers' supplyShares = market totalSupplyShares (the Supply-log universe is complete). */
  sharesComplete: boolean;
  marketTotalSupplyAssets: bigint; marketTotalSupplyShares: bigint;
  vaultV2: 'checked' | 'skipped_factory_not_deployed';
  labels: string[];
}

/**
 * Suppliers with supplyShares > 0 at `block` (users from Morpho Supply logs since `fromBlock`), classified on chain:
 * isMetaMorpho on each factory; else adapter.parentVault() with VaultV2Factory.isVaultV2(parent) and parent.isAdapter(x).
 */
export async function marketSuppliers(c: RpcClient, marketId: string, block: number, o: { fromBlock?: number } = {}): Promise<MarketSuppliers> {
  const id = marketId.toLowerCase();
  const logs = await getLogs(c, { address: MORPHO_BLUE, topics: [EV.morphoSupply.hash, id], fromBlock: o.fromBlock ?? MORPHO_BLUE_DEPLOY_BLOCK, toBlock: block });
  const users = [...new Set(logs.map((l) => (decodeLog('Supply', METAMORPHO_EVENTS.MorphoSupply, l).onBehalf as string).toLowerCase()))].sort();
  const [mk, ...pos] = await callMany(c, [
    { to: MORPHO_BLUE, sig: FN.morphoMarket.sig, args: [id], returns: ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'] },
    ...users.map((u) => ({ to: MORPHO_BLUE, sig: FN.morphoPosition.sig, args: [id, u], returns: ['uint256', 'uint128', 'uint128'] })),
  ], block);
  const totals = must(mk!, `market(${id})`) as bigint[];
  if (totals[4] === 0n) throw new Error(`metamorpho: market ${id} not created at block ${block}`);
  const holders = users.map((u, i) => ({ u, shares: must(pos[i]!, `position(${id}, ${u})`)[0] as bigint })).filter((x) => x.shares > 0n);
  const { live } = await verifyMetaMorphoFactories(c, block);
  const labels: string[] = ['supply_assets_basis: market totals at lastUpdate (interest since then not accrued)'];
  const v2Live = block >= VAULT_V2_FACTORY.deployBlock;
  if (v2Live) {
    const [chk] = await verifyContracts(c, [{ address: VAULT_V2_FACTORY.address, identity: { sig: MM_FN.isVaultV2.sig, args: [ZERO], returns: ['bool'] } }], block);
    if (!chk!.ok) throw new Error(`metamorpho: VaultV2Factory check failed at block ${block}: ${chk!.reason}`);
  } else {
    labels.push(`vault_v2 skipped: VaultV2Factory deployed at ${VAULT_V2_FACTORY.deployBlock} > block`);
  }
  const mmCalls = holders.flatMap((h) => live.map((f) => ({ to: f.address, sig: MM_FN.isMetaMorpho.sig, args: [h.u], returns: ['bool'] })));
  const mm = await callMany(c, mmCalls, block);
  const kinds = holders.map((h, i) => {
    for (let k = 0; k < live.length; k++) {
      const r = mm[i * live.length + k]!;
      if (r.ok && r.values[0] === true) return `metamorpho_${live[k]!.version}` as SupplierKind;
    }
    return null;
  });
  const parents = new Map<string, string>();
  if (v2Live) {
    const rest = holders.filter((_, i) => kinds[i] === null);
    const pv = await callMany(c, rest.map((h) => ({ to: h.u, sig: MM_FN.parentVault.sig, returns: ['address'] })), block);
    const cand = rest.map((h, i) => ({ u: h.u, parent: pv[i]!.ok ? ((pv[i] as { values: AbiValue[] }).values[0] as string).toLowerCase() : null })).filter((x) => x.parent && x.parent !== ZERO);
    const chk = await callMany(c, cand.flatMap((x) => [
      { to: VAULT_V2_FACTORY.address, sig: MM_FN.isVaultV2.sig, args: [x.parent!], returns: ['bool'] },
      { to: x.parent!, sig: MM_FN.isAdapter.sig, args: [x.u], returns: ['bool'] },
    ]), block);
    cand.forEach((x, i) => {
      const a = chk[2 * i]!;
      const b = chk[2 * i + 1]!;
      if (a.ok && a.values[0] === true && b.ok && b.values[0] === true) parents.set(x.u, x.parent!);
    });
  }
  const suppliers: MarketSupplier[] = holders.map((h, i) => ({
    address: h.u, kind: kinds[i] ?? (parents.has(h.u) ? 'vault_v2_adapter' : 'other'), parentVault: parents.get(h.u) ?? null,
    supplyShares: h.shares, supplyAssets: toAssetsDown(h.shares, totals[0]!, totals[1]!),
  }));
  suppliers.sort((a, b) => (a.supplyShares === b.supplyShares ? (a.address < b.address ? -1 : 1) : a.supplyShares > b.supplyShares ? -1 : 1));
  const sum = suppliers.reduce((s, x) => s + x.supplyShares, 0n);
  return {
    marketId: id, block, suppliers, sharesComplete: sum === totals[1], marketTotalSupplyAssets: totals[0]!, marketTotalSupplyShares: totals[1]!,
    vaultV2: v2Live ? 'checked' : 'skipped_factory_not_deployed', labels,
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Largest vaults of an asset (spec §5 E3 address kit: "the largest MetaMorpho USDC vault at the start block")
// ---------------------------------------------------------------------------------------------------------------

export interface RankedVault { vault: string; factoryVersion: MetaMorphoVersion; name: string; symbol: string; totalAssets: bigint; createdBlock: number }

/**
 * MetaMorpho V1.0 / V1.1 vaults of `asset` created by `block`, by totalAssets() at `block` (largest first; ties by
 * address). Vault V2 vaults are not ranked here (they are not MetaMorpho; find them with marketSuppliers).
 */
export async function largestMetaMorphoVaults(c: RpcClient, asset: string, block: number, limit = 10): Promise<{ ranked: RankedVault[]; scanned: number; labels: string[] }> {
  await verifyMetaMorphoFactories(c, block);
  const universe = await discoverMetaMorphoVaults(c, { toBlock: block, asset });
  const ta = await callMany(c, universe.map((v) => ({ to: v.vault, sig: MM_FN.totalAssets.sig, returns: ['uint256'] })), block);
  const labels: string[] = [];
  const ranked: RankedVault[] = [];
  universe.forEach((v, i) => {
    const r = ta[i]!;
    if (!r.ok) { labels.push(`totalAssets() failed on ${v.vault}: ${r.error.message.slice(0, 80)}`); return; }
    ranked.push({ vault: v.vault, factoryVersion: v.factoryVersion, name: v.name, symbol: v.symbol, totalAssets: r.values[0] as bigint, createdBlock: v.createdBlock });
  });
  ranked.sort((a, b) => (a.totalAssets === b.totalAssets ? (a.vault < b.vault ? -1 : 1) : a.totalAssets > b.totalAssets ? -1 : 1));
  if (block >= VAULT_V2_FACTORY.deployBlock) labels.push('Vault V2 vaults exist at this block and are not ranked here');
  return { ranked: ranked.slice(0, limit), scanned: universe.length, labels };
}
