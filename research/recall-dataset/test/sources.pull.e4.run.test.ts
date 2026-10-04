// runE4 end to end against a mock E4 chain (no network): every contract of the address kit, two Morpho markets with a borrower
// each, a MetaMorpho vault per market (one of which reorders its withdraw queue inside the window), the Pendle market with
// swaps, the Curve pool. Checks the tables, the Σ checks, the cross-check, that no raw borrower address is written, and that a
// re-run with the same inputs writes byte-identical files.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { gunzipSync } from 'node:zlib';
import { decodeAbi, encodeAbi, toTopic } from '../src/sources/abi.ts';
import { createPublicPool } from '../src/sources/rpc.ts';
import { createMockNetwork, createMockRpc, filterLogs, type MockLog } from '../src/sources/rpcMock.ts';
import { readChainProvenance, readChainTable } from '../src/sources/chainStore.ts';
import { E4_ADDRESSES, E4_ANCHORS, E4_PT_EXPIRY_TS, TOKENS } from '../src/sources/events.ts';
import { EV, FN } from '../src/sources/pull/selectors.ts';
import { METAMORPHO_FACTORIES, MM_EV, MM_FN, VAULT_V2_FACTORY } from '../src/sources/pull/metamorpho.ts';
import { liquidationIncentiveFactor, MORPHO_EXTRA_FN } from '../src/sources/pull/morpho.ts';
import { PENDLE_EXTRA_EV, PENDLE_EXTRA_FN } from '../src/sources/pull/pendle.ts';
import { CURVE_EXTRA_FN } from '../src/sources/pull/curve.ts';
import { ORACLE_FN } from '../src/sources/pull/e4/context.ts';
import { VAULT_EXTRA_EV } from '../src/sources/pull/e4/vaultsE4.ts';
import { E4_MARKETS } from '../src/sources/pull/e4/config.ts';
import { runE4 } from '../src/sources/pull/run-e4.ts';

const lc = (a: string) => a.toLowerCase();
const addr = (n: number) => '0x' + n.toString(16).padStart(40, '0');
const id32 = (n: number) => '0x' + n.toString(16).padStart(64, '0');
const ZERO = addr(0);
const T0 = E4_ANCHORS.t0.block;
const T0TS = E4_ANCHORS.t0.ts;
const tsOf = (b: number) => T0TS + 12 * (b - T0);
const E6 = 10n ** 6n;
const E18 = 10n ** 18n;
const SH = 10n ** 12n; // borrow / supply shares per asset unit at the start (VIRTUAL_SHARES 1e6, 6 dp)

const A = {
  morpho: lc(E4_ADDRESSES.morphoBlue), irm: lc(E4_ADDRESSES.irm), oracle: lc(E4_ADDRESSES.oracle), market: lc(E4_ADDRESSES.pendleMarket),
  pt: lc(E4_ADDRESSES.pt), yt: lc(E4_ADDRESSES.yt), sy: lc(E4_ADDRESSES.sy), router: lc(E4_ADDRESSES.pendleRouter), reusd: lc(E4_ADDRESSES.reUSD),
  curve: lc(E4_ADDRESSES.curveReUsdUsdc), usdc: lc(TOKENS.USDC), usdt: lc(TOKENS.USDT),
};
const FEED = addr(0xfeed);
const PFACT = addr(0xfac7);
const [F10, F11] = [METAMORPHO_FACTORIES[0]!.address, METAMORPHO_FACTORIES[1]!.address];
const V2F = VAULT_V2_FACTORY.address;
const VA = addr(0x1a); // USDC vault (V1.1); reorders its withdraw queue at T0 + 100
const VB = addr(0x1b); // USDT vault (V1.1)
const B1 = addr(0xb001); // borrower, USDC market, open at t0, partly liquidated at T0 + 50
const B2 = addr(0xb002); // borrower, USDC market, closed before t0
const B3 = addr(0xb003); // borrower, USDT market
const S1 = addr(0x5001); // EOA supplier, USDC market
const OTHER = id32(0x0777); // a second market in both vaults' queues
const [USDC_ID, USDT_ID] = [E4_MARKETS[0]!.id, E4_MARKETS[1]!.id];
const MCREATE = T0 - 300_000;
const PDEPLOY = T0 - 400_000;
const PRICE = 970_000_000_000_000_000n * E18; // 0.97e36
const LN = 100_544_000_000_000_000n; // ln(1.1058)
const QSWAP = T0 + 100;

const params: Record<string, [string, string, string, string, bigint]> = {
  [USDC_ID]: [A.usdc, A.pt, A.oracle, A.irm, 915n * 10n ** 15n],
  [USDT_ID]: [A.usdt, A.pt, A.oracle, A.irm, 915n * 10n ** 15n],
  [OTHER]: [A.usdc, addr(0xc0), addr(0xc1), A.irm, 860n * 10n ** 15n],
};
/** market(id) totals: constant, lastUpdate 100 s before each block. Borrow totals = Σ borrower shares. */
const totals = (id: string, block: number): bigint[] => {
  if (id === USDC_ID) return [2_000_000n * E6, 2_000_000n * E6 * E6, 1_000_000n * E6, 1_000_000n * SH, BigInt(tsOf(block) - 100), 0n];
  if (id === USDT_ID) return [500_000n * E6, 500_000n * E6 * E6, 300_000n * E6, 300_000n * SH, BigInt(tsOf(block) - 100), 0n];
  return [100_000n * E6, 100_000n * E6 * E6, 10_000n * E6, 10_000n * SH, BigInt(tsOf(block) - 100), 0n];
};
const positions: Record<string, [bigint, bigint, bigint]> = {
  [`${USDC_ID}:${B1}`]: [0n, 1_000_000n * SH, 1_200_000n * E6],
  [`${USDT_ID}:${B3}`]: [0n, 300_000n * SH, 400_000n * E6],
  [`${USDC_ID}:${VA}`]: [1_500_000n * E6 * E6, 0n, 0n],
  [`${USDC_ID}:${S1}`]: [500_000n * E6 * E6, 0n, 0n],
  [`${USDT_ID}:${VB}`]: [500_000n * E6 * E6, 0n, 0n],
  [`${OTHER}:${VA}`]: [50_000n * E6 * E6, 0n, 0n],
  [`${OTHER}:${VB}`]: [20_000n * E6 * E6, 0n, 0n],
};
const vaults: Record<string, { asset: string; name: string; wq: (b: number) => string[] }> = {
  [VA]: { asset: A.usdc, name: 'Vault A', wq: (b) => (b >= QSWAP ? [OTHER, USDC_ID] : [USDC_ID, OTHER]) },
  [VB]: { asset: A.usdt, name: 'Vault B', wq: () => [USDT_ID, OTHER] },
};

function logs(): MockLog[] {
  const t = (x: string | bigint) => toTopic(x);
  let li = 0;
  const L = (address: string, block: number, topics: string[], types: string[], vals: unknown[], txi = 1): MockLog => ({
    address, blockNumber: block, logIndex: li++, transactionIndex: txi, topics, data: encodeAbi(types, vals as never),
  });
  const out: MockLog[] = [];
  for (const [id, p] of [[USDC_ID, params[USDC_ID]!], [USDT_ID, params[USDT_ID]!]] as const) {
    out.push(L(A.morpho, MCREATE + (id === USDC_ID ? 0 : 1), [EV.morphoCreateMarket.hash, id], ['(address,address,address,address,uint256)'], [p]));
  }
  // USDC market: suppliers, B1 open, B2 opened and repaid before t0, B1 partly liquidated after t0
  out.push(L(A.morpho, MCREATE + 5, [EV.morphoSupply.hash, USDC_ID, t(VA), t(VA)], ['uint256', 'uint256'], [1_500_000n * E6, 1_500_000n * E6 * E6]));
  out.push(L(A.morpho, MCREATE + 5, [EV.morphoSupply.hash, USDC_ID, t(S1), t(S1)], ['uint256', 'uint256'], [500_000n * E6, 500_000n * E6 * E6]));
  out.push(L(A.morpho, MCREATE + 10, [EV.morphoSupplyCollateral.hash, USDC_ID, t(B1), t(B1)], ['uint256'], [1_200_000n * E6]));
  out.push(L(A.morpho, MCREATE + 11, [EV.morphoBorrow.hash, USDC_ID, t(B1), t(B1)], ['address', 'uint256', 'uint256'], [B1, 1_000_000n * E6, 1_000_000n * SH]));
  out.push(L(A.morpho, MCREATE + 20, [EV.morphoBorrow.hash, USDC_ID, t(B2), t(B2)], ['address', 'uint256', 'uint256'], [B2, 10n * E6, 10n * SH]));
  out.push(L(A.morpho, MCREATE + 20 + 7_200 * 3, [EV.morphoRepay.hash, USDC_ID, t(B2), t(B2)], ['uint256', 'uint256'], [10n * E6, 10n * SH]));
  // USDT market
  out.push(L(A.morpho, MCREATE + 6, [EV.morphoSupply.hash, USDT_ID, t(VB), t(VB)], ['uint256', 'uint256'], [500_000n * E6, 500_000n * E6 * E6]));
  out.push(L(A.morpho, MCREATE + 12, [EV.morphoSupplyCollateral.hash, USDT_ID, t(B3), t(B3)], ['uint256'], [400_000n * E6]));
  out.push(L(A.morpho, MCREATE + 13, [EV.morphoBorrow.hash, USDT_ID, t(B3), t(B3)], ['address', 'uint256', 'uint256'], [B3, 300_000n * E6, 300_000n * SH]));
  // inside the flow window: a withdraw by VA and a liquidation of B1 (seized = repaid · LIF / price)
  out.push(L(A.morpho, T0 + 20, [EV.morphoWithdraw.hash, USDC_ID, t(VA), t(VA)], ['address', 'uint256', 'uint256'], [VA, 1_000n * E6, 1_000n * E6 * E6], 4));
  const lif = liquidationIncentiveFactor(915n * 10n ** 15n);
  const repaid = 100_000n * E6;
  const seized = (((repaid * lif) / E18) * 10n ** 36n) / PRICE;
  out.push(L(A.morpho, T0 + 50, [EV.morphoLiquidate.hash, USDC_ID, t(addr(0x11c)), t(B1)], ['uint256', 'uint256', 'uint256', 'uint256', 'uint256'], [repaid, 100_000n * SH, seized, 0n, 0n], 2));
  // MetaMorpho creation logs
  for (const [v, f] of [[VA, F11], [VB, F11]] as const) {
    out.push(L(f, MCREATE + 1, [MM_EV.createMetaMorpho.hash, t(v), t(addr(0x99)), t(vaults[v]!.asset)], ['address', 'uint256', 'string', 'string', 'bytes32'], [addr(0x98), 86_400n, vaults[v]!.name, 'v' + v.slice(-2), id32(1)]));
  }
  out.push(L(VA, QSWAP, [VAULT_EXTRA_EV.setWithdrawQueue.hash, t(addr(0x99))], ['bytes32[]'], [[OTHER, USDC_ID]]));
  // Pendle: creation, swaps in the window, implied-rate updates
  out.push(L(PFACT, PDEPLOY, [PENDLE_EXTRA_EV.createNewMarket.hash, t(A.market), t(A.pt)], ['int256', 'int256', 'uint256'], [35n * E18, 106n * 10n ** 16n, 7_571_265_496_318_075n]));
  out.push(L(A.market, T0 + 1, [EV.pendleSwap.hash, t(addr(0x51)), t(addr(0x52))], ['int256', 'int256', 'uint256', 'uint256'], [-1_000n * E6, 900n * E18, E18, E18 / 2n], 9));
  out.push(L(A.market, T0 + 2, [PENDLE_EXTRA_EV.mint.hash, t(addr(0x53))], ['uint256', 'uint256', 'uint256'], [E18, E18, E6]));
  for (const b of [PDEPLOY + 1, T0 - 5, T0 + 1, T0 + 2]) out.push(L(A.market, b, [EV.pendleUpdateImpliedRate.hash, t(BigInt(tsOf(b)))], ['uint256'], [LN]));
  return out;
}

function chain() {
  const all = logs();
  const W = (types: string[], vals: unknown[]) => encodeAbi(types, vals as never);
  const revert = { error: { code: 3, message: 'execution reverted' } };
  const args = (types: string[], data: string) => decodeAbi(types, '0x' + data.slice(10));
  const code = new Set([A.morpho, A.irm, A.oracle, FEED, A.usdc, A.usdt, A.pt, A.yt, A.sy, A.reusd, A.curve, A.router, PFACT, F10, F11, V2F, VA, VB]);
  return createMockRpc({
    latest: T0 + 400_000,
    blockTimestamp: tsOf,
    code: (a, block) => {
      const b = block === 'latest' ? T0 : block;
      if (a === A.market) return b >= PDEPLOY ? '0x6001' : '0x';
      return code.has(a) ? '0x6001' : '0x';
    },
    logs: (f) => filterLogs(all, f),
    call: (to, data, block) => {
      const b = block === 'latest' ? T0 : block;
      const S = data.slice(0, 10);
      // Morpho Blue
      if (to === A.morpho && S === FN.idToMarketParams.hash) { const [id] = args(['bytes32'], data) as [string]; return params[id] ? W(['address', 'address', 'address', 'address', 'uint256'], params[id]!) : revert; }
      if (to === A.morpho && S === FN.morphoMarket.hash) { const [id] = args(['bytes32'], data) as [string]; return W(['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'], totals(id, b)); }
      if (to === A.morpho && S === FN.morphoPosition.hash) { const [id, u] = args(['bytes32', 'address'], data) as [string, string]; return W(['uint256', 'uint128', 'uint128'], positions[`${id}:${u}`] ?? [0n, 0n, 0n]); }
      // IRM, oracle, feed
      if (to === A.irm && S === MORPHO_EXTRA_FN.irmMorpho.hash) return W(['address'], [A.morpho]);
      if (to === A.irm && S === MORPHO_EXTRA_FN.irmBorrowRateView.hash) return W(['uint256'], [3_000_000_000n]);
      if (to === A.irm && S === MORPHO_EXTRA_FN.irmRateAtTarget.hash) return W(['int256'], [2_500_000_000n]);
      if (to === A.oracle && S === ORACLE_FN.BASE_FEED_1.hash) return W(['address'], [FEED]);
      if (to === A.oracle && [ORACLE_FN.BASE_FEED_2, ORACLE_FN.QUOTE_FEED_1, ORACLE_FN.QUOTE_FEED_2, ORACLE_FN.BASE_VAULT, ORACLE_FN.QUOTE_VAULT].some((x) => x.hash === S)) return W(['address'], [ZERO]);
      if (to === A.oracle && S === ORACLE_FN.SCALE_FACTOR.hash) return W(['uint256'], [E18]);
      if (to === A.oracle && S === FN.oraclePrice.hash) return W(['uint256'], [PRICE]);
      if (to === FEED && S === ORACLE_FN.description.hash) return W(['string'], ['Mock PT feed']);
      // tokens
      const sym: Record<string, [string, bigint]> = { [A.usdc]: ['USDC', 6n], [A.usdt]: ['USDT', 6n], [A.pt]: ['PT-reUSD-10DEC2026', 6n], [A.reusd]: ['reUSD', 18n], [A.yt]: ['YT', 6n], [A.sy]: ['SY-reUSD', 18n] };
      if (sym[to] && S === ORACLE_FN.symbol.hash) return W(['string'], [sym[to]![0]]);
      if (sym[to] && S === FN.decimals.hash) return W(['uint8'], [sym[to]![1]]);
      if ((to === A.usdc || to === A.usdt) && S === FN.balanceOf.hash) return W(['uint256'], [0n]);
      // Pendle
      if (to === A.pt && S === PENDLE_EXTRA_FN.ptSY.hash) return W(['address'], [A.sy]);
      if (to === A.yt && S === PENDLE_EXTRA_FN.ytPT.hash) return W(['address'], [A.pt]);
      if (to === A.yt && (S === PENDLE_EXTRA_FN.ytPyIndexCurrent.hash || S === PENDLE_EXTRA_FN.ytPyIndexStored.hash)) return W(['uint256'], [1_096_798n]);
      if (to === A.sy && S === PENDLE_EXTRA_FN.syYieldToken.hash) return W(['address'], [A.reusd]);
      if (to === A.sy && S === PENDLE_EXTRA_FN.syAssetInfo.hash) return W(['uint8', 'address', 'uint8'], [0n, A.usdc, 6n]);
      if (to === A.sy && S === FN.syExchangeRate.hash) return W(['uint256'], [1_096_798n]);
      if (to === A.market) {
        if (b < PDEPLOY) return revert;
        if (S === PENDLE_EXTRA_FN.readTokens.hash) return W(['address', 'address', 'address'], [A.sy, A.pt, A.yt]);
        if (S === PENDLE_EXTRA_FN.marketFactory.hash) return W(['address'], [PFACT]);
        if (S === PENDLE_EXTRA_FN.marketVersion.hash) return W(['uint256'], [7n]);
        if (S === FN.pendleExpiry.hash) return W(['uint256'], [BigInt(E4_PT_EXPIRY_TS)]);
        if (S === PENDLE_EXTRA_FN.nonOverrideLnFeeRateRoot.hash) return W(['uint80'], [7_571_265_496_318_075n]);
        if (S === FN.pendleReadState.hash) return W(['(int256,int256,int256,address,int256,uint256,uint256,uint256,uint256)'], [[3_000_000n * E6, 5_000_000n * E18, 10n * E18, addr(0x77), 35n * E18, BigInt(E4_PT_EXPIRY_TS), 2_000_000_000_000_000n, 80n, LN]]);
        if (S === FN.pendleStorage.hash) return W(['int128', 'int128', 'uint96', 'uint16', 'uint16', 'uint16'], [3_000_000n * E6, 5_000_000n * E18, LN, 3n, 100n, 100n]);
        if (S === FN.pendleObserve.hash) { const [[w]] = args(['uint32[]'], data) as [[bigint]]; return W(['uint216[]'], [[1_000n, 1_000n + LN * w]]); }
      }
      if (to === PFACT && S === PENDLE_EXTRA_FN.isValidMarket.hash) return W(['bool'], [true]);
      if (to === PFACT && S === PENDLE_EXTRA_FN.getMarketConfig.hash) return W(['address', 'uint80', 'uint8'], [addr(0x77), 2_000_000_000_000_000n, 80n]);
      // Curve
      if (to === A.curve) {
        if (S === CURVE_EXTRA_FN.coins.hash) { const [i] = args(['uint256'], data) as [bigint]; return W(['address'], [i === 0n ? A.reusd : A.usdc]); }
        if (S === CURVE_EXTRA_FN.nCoins.hash) return W(['uint256'], [2n]);
        if (S === FN.curveGetBalances.hash) return W(['uint256[]'], [[200_000n * E18, 220_000n * E6]]);
        if (S === CURVE_EXTRA_FN.storedRates.hash) return W(['uint256[]'], [[1_096_798_000_000_000_000n, 10n ** 30n]]);
        if (S === CURVE_EXTRA_FN.A.hash) return W(['uint256'], [50n]);
        if (S === CURVE_EXTRA_FN.APrecise.hash) return W(['uint256'], [5_000n]);
        if (S === CURVE_EXTRA_FN.fee.hash) return W(['uint256'], [1_000_000n]);
        if (S === CURVE_EXTRA_FN.offpegFeeMultiplier.hash) return W(['uint256'], [30_000_000_000n]);
        if (S === CURVE_EXTRA_FN.maExpTime.hash) return W(['uint256'], [1_732n]);
        if (([FN.curvePriceOracle.hash, CURVE_EXTRA_FN.getP.hash, CURVE_EXTRA_FN.lastPrice.hash, CURVE_EXTRA_FN.emaPrice.hash] as string[]).includes(S)) return W(['uint256'], [1_000_031_236_524_327_165n]);
        if (S === CURVE_EXTRA_FN.virtualPrice.hash) return W(['uint256'], [1_051_149_049_223_358_918n]);
        if (S === FN.totalSupply.hash) return W(['uint256'], [429_115n * E18]);
        if (S === FN.curveGetDy.hash) { const [i] = args(['int128', 'int128', 'uint256'], data) as [bigint]; return W(['uint256'], [i === 0n ? 1_096_662n : 911_674_799_945_859_950n]); }
      }
      // MetaMorpho factories, Vault V2 factory, vaults
      if ((to === F10 || to === F11) && S === MM_FN.MORPHO.hash) return W(['address'], [A.morpho]);
      if ((to === F10 || to === F11) && S === MM_FN.isMetaMorpho.hash) { const [x] = args(['address'], data) as [string]; return W(['bool'], [to === F11 && (x === VA || x === VB)]); }
      if (to === V2F && S === MM_FN.isVaultV2.hash) return W(['bool'], [false]);
      const v = vaults[to];
      if (v) {
        const wq = v.wq(b);
        if (S === MM_FN.MORPHO.hash) return W(['address'], [A.morpho]);
        if (S === MM_FN.asset.hash) return W(['address'], [v.asset]);
        if (S === MM_FN.totalAssets.hash) return W(['uint256'], [to === VA ? 1_550_000n * E6 : 520_000n * E6]);
        if (S === FN.totalSupply.hash) return W(['uint256'], [to === VA ? 1_500_000n * E18 : 500_000n * E18]);
        if (S === FN.decimals.hash) return W(['uint8'], [18n]);
        if (S === MM_FN.withdrawQueueLength.hash) return W(['uint256'], [BigInt(wq.length)]);
        if (S === MM_FN.supplyQueueLength.hash) return W(['uint256'], [1n]);
        if (S === MM_FN.lostAssets.hash) return W(['uint256'], [0n]);
        if (S === MM_FN.name.hash) return W(['string'], [v.name]);
        if (S === MM_FN.symbol.hash) return W(['string'], ['v']);
        if (S === MM_FN.withdrawQueue.hash) { const [i] = args(['uint256'], data) as [bigint]; return W(['bytes32'], [wq[Number(i)]!]); }
        if (S === MM_FN.supplyQueue.hash) return W(['bytes32'], [wq[0]!]);
        if (S === MM_FN.config.hash) { const [id] = args(['bytes32'], data) as [string]; return W(['uint184', 'bool', 'uint64'], [10n ** 13n, wq.includes(id), 0n]); }
      }
      if (S === MM_FN.parentVault.hash) return revert;
      return { error: { code: -32000, message: `mock: unexpected call ${to} ${S}` } };
    },
  });
}

function filesOf(dir: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const f of readdirSync(dir).sort()) {
    const buf = readFileSync(join(dir, f));
    out[f] = f.endsWith('.gz') ? gunzipSync(buf).toString('utf8') : buf.toString('utf8');
  }
  return out;
}

test('runE4 on a mock chain: every table, the Σ checks, the cross-check, hashes only, byte-identical re-run', { timeout: 240_000 }, async () => {
  const roots = [mkdtempSync(join(tmpdir(), 'rcd-e4-run-')), mkdtempSync(join(tmpdir(), 'rcd-e4-run-'))];
  const dirs = roots.map((r) => join(r, 'e4')); // provenance.event = the directory name
  try {
    const run = async (dir: string) => {
      const m = chain();
      const net = createMockNetwork({ 'one.mock': m, 'two.mock': m });
      const endpoints = [
        { url: 'https://one.mock', maxBatch: 100, maxLogRange: 1_000_000, maxConcurrent: 4, logs: true, note: '' },
        { url: 'https://two.mock', maxBatch: 100, maxLogRange: 1_000_000, maxConcurrent: 4, logs: true, note: '' },
      ];
      const client = createPublicPool({ fetch: net, endpoints, routes: { '*': ['one.mock', 'two.mock'] } });
      return runE4({
        client, dir, createdAt: '2026-10-04T00:00:00.000Z', env: { RCD_SALT: 'test-salt' }, git: { head: 'test', src_dirty: false }, crossCheckCache: null,
      });
    };
    const r = await run(dirs[0]!);
    const d = dirs[0]!;
    assert.deepEqual(Object.keys(r.tables).sort(), [
      'blocks', 'calm_history', 'contracts', 'crosscheck', 'curve_state', 'flows', 'liquidations', 'market_state', 'market_suppliers_t0',
      'metamorpho_largest_state', 'metamorpho_vaults_t0', 'morpho_markets', 'oracle', 'pendle_implied_rate', 'pendle_market', 'pendle_state',
      'pendle_swaps', 'position_episodes', 'positions_t0', 'positions_t0_checks',
    ]);
    // grid sizes (no missed slots in the mock: hourly blocks are 300 apart)
    assert.equal(r.tables.market_state, 2 * 2_365);
    assert.equal(r.tables.oracle, 2_365);
    assert.equal(r.tables.pendle_state, 2_365);
    assert.equal(r.tables.metamorpho_largest_state, 2 * 901);
    assert.equal(r.tables.calm_history, 55);
    // positions: B1 (USDC) and B3 (USDT); B2 closed before t0 → an episode, not a position
    const pos = readChainTable(d, 'positions_t0', { verify: true });
    assert.equal(pos.length, 2);
    assert.ok(pos.every((p) => p.venue_id === E4_MARKETS.find((m) => m.key === p.market)!.venueId && p.cluster_id === 'unclustered'));
    const b1 = pos.find((p) => p.market === 'usdc')!;
    assert.equal(b1.collateral_units, 1_200_000);
    assert.ok(Math.abs((b1.ltv as number) - (b1.debt_units as number) / (1_200_000 * 0.97)) < 1e-12);
    assert.equal(b1.open_ts, tsOf(MCREATE + 11));
    // debt accrued to t0.ts: 100 s of interest at 3e9/s on top of the stored totals (MorphoBalancesLib), rounded up
    assert.ok(BigInt(b1.borrow_assets_raw as string) > BigInt(b1.borrow_assets_stored_raw as string));
    assert.equal(b1.debt_units, Number(BigInt(b1.borrow_assets_raw as string)) / 1e6);
    const checks = readChainTable(d, 'positions_t0_checks');
    assert.ok(checks.every((k) => k.shares_complete === true && BigInt(k.diff_units_stored as string) >= 0n && BigInt(k.diff_units_stored as string) <= BigInt(k.borrowers as number)));
    const eps = readChainTable(d, 'position_episodes');
    assert.deepEqual(eps.filter((e) => e.open_at_t0 === false).map((e) => [e.closed_by, e.holding_days]), [['repay', 3]]);
    // flows and the liquidation
    const liq = readChainTable(d, 'liquidations');
    assert.equal(liq.length, 1);
    assert.ok(Math.abs((liq[0]!.lif_implied as number) - (liq[0]!.lif_code as number)) < 1e-9);
    const flows = readChainTable(d, 'flows');
    assert.deepEqual(flows.map((f) => f.kind), ['withdraw', 'liquidate']);
    assert.equal(flows[0]!.owner_kind, 'metamorpho_v1.1');
    assert.equal(flows[0]!.owner_address, VA);
    assert.equal(flows[1]!.owner_address, null);
    // vaults: VA holds the USDC market; its queue reorder at QSWAP moves the E4 market to index 1
    const largest = readChainTable(d, 'metamorpho_largest_state').filter((x) => x.market === 'usdc');
    assert.equal(largest.find((x) => x.block === QSWAP - 1)!.e4_withdraw_index, 0);
    assert.equal(largest.find((x) => x.block === QSWAP)!.e4_withdraw_index, 1);
    assert.equal(largest.find((x) => x.block === QSWAP)!.queue_changed_at_t0_snapshot, true);
    const sup = readChainTable(d, 'market_suppliers_t0');
    assert.deepEqual(sup.filter((x) => x.market === 'usdc').map((x) => [x.kind, x.address]).sort(), [['metamorpho_v1.1', VA], ['other', null]]);
    // Pendle: swap + mint in the window; implied-rate history since deployment; the creation log's immutables
    assert.equal(r.tables.pendle_swaps, 2);
    assert.equal(r.tables.pendle_implied_rate, 4);
    const pm = readChainTable(d, 'pendle_market')[0]!;
    assert.deepEqual([pm.deploy_block, pm.initial_anchor, pm.ln_fee_rate_root_router], [PDEPLOY, String(106n * 10n ** 16n), '2000000000000000']);
    // cross-check: 30 calls + 1 logs re-read, all matching on the other mock host
    const xc = readChainTable(d, 'crosscheck');
    assert.equal(xc.length, 31);
    assert.ok(xc.every((x) => x.match === true));
    assert.ok(xc.filter((x) => x.kind !== 'logs').every((x) => x.second_host === 'one.mock' || x.second_host === 'two.mock'));
    // provenance: hosts only, every table entered, salt recorded
    const prov = readChainProvenance(d)!;
    assert.equal(Object.keys(prov.tables).length, 20);
    assert.ok(JSON.stringify(prov).includes('wallet_hash salt: env'));
    assert.ok(!JSON.stringify(prov).includes('https://'));
    assert.equal(prov.event, 'e4');
    assert.equal(prov.tables.market_state!.canonical!.mismatches.length, 0);
    // no raw borrower or EOA address anywhere in the written files
    const files = filesOf(d);
    for (const a of [B1, B2, B3, S1, addr(0x11c), addr(0x51), addr(0x52), addr(0x53)]) {
      for (const [f, text] of Object.entries(files)) assert.ok(!text.includes(a.slice(2)), `${a} in ${f}`);
    }
    // re-run: byte-identical files
    await run(dirs[1]!);
    const again = filesOf(dirs[1]!);
    for (const f of Object.keys(files)) {
      if (again[f] === files[f]) continue;
      const a = files[f]!.split('\n');
      const b = (again[f] ?? '').split('\n');
      const i = a.findIndex((l, k) => l !== b[k]);
      assert.fail(`${f} differs at line ${i}: ${a[i]?.slice(0, 300)} | ${b[i]?.slice(0, 300)}`);
    }
    assert.deepEqual(Object.keys(again), Object.keys(files));
  } finally {
    for (const d of roots) rmSync(d, { recursive: true, force: true });
  }
});
