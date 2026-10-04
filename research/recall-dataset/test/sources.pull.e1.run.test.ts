// runE1 end to end against a mock E1 chain (no network): the Aave Core pool with four reserves, their oracle sources (CAPO
// stable and ratio adapters, a Chainlink proxy), an e-mode, four LiquidationCalls (two in one block for the same user, one
// before EV-1); Morpho Blue with a RedStone-priced sUSDe market (liquidated), a vault-rate sUSDe market and a WETH market
// (liquidated); the Curve MetaRegistry and the kit USDe/USDC pool; the eight Chainlink proxies with two ETH/USD aggregators.
// Checks every table, the MQ-7 classes, the census / kaskad / feed comparisons, the cross-check, that no raw user address is
// written, and that a re-run writes byte-identical files.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { gunzipSync } from 'node:zlib';
import { decodeAbi, encodeAbi, splitSignature, toTopic, type AbiValue } from '../src/sources/abi.ts';
import { selectorOf } from '../src/sources/keccak.ts';
import { createPublicPool } from '../src/sources/rpc.ts';
import { createMockNetwork, createMockRpc, filterLogs, type MockLog } from '../src/sources/rpcMock.ts';
import { readChainProvenance, readChainTable } from '../src/sources/chainStore.ts';
import { EV } from '../src/sources/pull/selectors.ts';
import { marketId } from '../src/sources/pull/morpho.ts';
import { RESERVE_DATA_LEGACY } from '../src/sources/pull/aave.ts';
import { AAVE_CORE, CHAINLINK_PROXIES, CURVE_METAREGISTRY, E1_TOKENS, KIT_CURVE_USDE_USDC, MORPHO_BLUE } from '../src/sources/pull/e1/config.ts';
import { E1_EV } from '../src/sources/pull/e1/selectors.ts';
import { runE1 } from '../src/sources/pull/run-e1.ts';
import type { CensusRow, KaskadRow, PricesFile } from '../src/sources/pull/e1/census.ts';

const addr = (n: number) => '0x' + n.toString(16).padStart(40, '0');
const ZERO = addr(0);
const W = { fromBlock: 23_549_570, toBlock: 23_549_870 };
const TS0 = 1_760_126_411;
const tsOf = (b: number) => TS0 + 12 * (b - W.fromBlock);
const NOM = { start: TS0 - 11, end: TS0 - 11 + 3_600 };
const CENSUS_TS = { start: tsOf(W.fromBlock - 100), end: tsOf(W.toBlock + 100) };
const E6 = 10n ** 6n;
const E8 = 10n ** 8n;
const E18 = 10n ** 18n;
const T = E1_TOKENS;

// ------------------------------------------------------------------------------------------------------------------
// contract table: address → selector → handler
// ------------------------------------------------------------------------------------------------------------------
type Handler = { sig: string; returns: string[]; f: (args: AbiValue[], block: number) => AbiValue[] };
function chain() {
  const C = new Map<string, Map<string, Handler>>();
  const def = (to: string, sig: string, returns: string[], f: (args: AbiValue[], block: number) => AbiValue[]) => {
    const k = to.toLowerCase();
    if (!C.has(k)) C.set(k, new Map());
    C.get(k)!.set(selectorOf(sig), { sig, returns, f });
  };
  const constant = (to: string, sig: string, returns: string[], v: AbiValue[]) => def(to, sig, returns, () => v);
  const LOGS: MockLog[] = [];
  const log = (address: string, topics: string[], data: string, blockNumber: number, logIndex: number, tx: number) =>
    LOGS.push({ address, topics, data, blockNumber, logIndex, transactionHash: '0x' + tx.toString(16).padStart(64, '0'), transactionIndex: logIndex });

  // tokens
  const token = (a: string, symbol: string, decimals: number) => { constant(a, 'symbol()', ['string'], [symbol]); constant(a, 'decimals()', ['uint8'], [BigInt(decimals)]); };
  token(T.USDe, 'USDe', 18); token(T.sUSDe, 'sUSDe', 18); token(T.USDC, 'USDC', 6); token(T.USDT, 'USDT', 6); token(T.DAI, 'DAI', 18); token(T.WETH, 'WETH', 18);
  constant(T.sUSDe, 'asset()', ['address'], [T.USDe]);
  def(T.sUSDe, 'convertToAssets(uint256)', ['uint256'], ([x]) => [((x as bigint) * 12n) / 10n]);

  // Chainlink: two ETH/USD aggregators (the public proxy's and Aave's source's), constant others
  const AGG: Record<string, string> = {};
  CHAINLINK_PROXIES.forEach((p, i) => { AGG[p.key] = addr(0xa600 + i); });
  const AGG_EA = addr(0xa6ea);
  const WSRC = addr(0x5eed);
  const seedTs = BigInt(tsOf(W.fromBlock - 200));
  type R = { block: number; logIndex: number; answer: bigint; roundId: bigint };
  const rounds: Record<string, { decimals: number; description: string; seed: bigint; rs: R[] }> = {};
  for (const p of CHAINLINK_PROXIES) {
    const dec = p.key === 'steth_eth' ? 18 : 8;
    const seed = p.key === 'eth_usd' ? 4_000n * E8 : p.key === 'btc_usd' ? 100_000n * E8 : p.key === 'steth_eth' ? 9_996n * 10n ** 14n : p.key === 'usde_usd' ? 100_021_067n : 100_000_000n;
    rounds[AGG[p.key]!] = { decimals: dec, description: p.description, seed, rs: p.key === 'eth_usd' ? [{ block: W.fromBlock + 50, logIndex: 2, answer: 3_900n * E8, roundId: 7n }] : [] };
  }
  rounds[AGG_EA] = { decimals: 8, description: 'ETH / USD', seed: 4_000n * E8, rs: [{ block: W.fromBlock + 60, logIndex: 0, answer: 3_950n * E8, roundId: 9n }] };
  const inForce = (agg: string, b: number): { answer: bigint; roundId: bigint; updatedAt: bigint } => {
    const x = rounds[agg]!;
    let cur = { answer: x.seed, roundId: 1n, updatedAt: seedTs };
    for (const r of x.rs) if (r.block <= b) cur = { answer: r.answer, roundId: r.roundId, updatedAt: BigInt(tsOf(r.block)) };
    return cur;
  };
  const RD = ['uint80', 'int256', 'uint256', 'uint256', 'uint80'];
  for (const [agg, x] of Object.entries(rounds)) {
    constant(agg, 'description()', ['string'], [x.description]);
    constant(agg, 'decimals()', ['uint8'], [BigInt(x.decimals)]);
    constant(agg, 'typeAndVersion()', ['string'], ['AccessControlledOCR2Aggregator 1.0.0']);
    def(agg, 'latestAnswer()', ['int256'], (_, b) => [inForce(agg, b).answer]);
    def(agg, 'latestRoundData()', RD, (_, b) => { const r = inForce(agg, b); return [r.roundId, r.answer, r.updatedAt, r.updatedAt, r.roundId]; });
    for (const r of x.rs) log(agg, [E1_EV.answerUpdated.hash, toTopic(r.answer), toTopic(r.roundId)], encodeAbi(['uint256'], [BigInt(tsOf(r.block))]), r.block, r.logIndex, 0xc0 + r.logIndex);
  }
  const proxy = (p: string, agg: string) => {
    constant(p, 'description()', ['string'], [rounds[agg]!.description]);
    constant(p, 'decimals()', ['uint8'], [BigInt(rounds[agg]!.decimals)]);
    constant(p, 'aggregator()', ['address'], [agg]);
    def(p, 'latestAnswer()', ['int256'], (_, b) => [inForce(agg, b).answer]);
    def(p, 'latestRoundData()', RD, (_, b) => { const r = inForce(agg, b); return [r.roundId, r.answer, r.updatedAt, r.updatedAt, r.roundId]; });
  };
  for (const p of CHAINLINK_PROXIES) proxy(p.proxy, AGG[p.key]!);
  proxy(WSRC, AGG_EA);
  const PX = (k: string) => CHAINLINK_PROXIES.find((p) => p.key === k)!.proxy;

  // Aave sources: CAPO stable (USDe), CAPO ratio (sUSDe)
  constant(AAVE_CORE.usdeSource, 'description()', ['string'], ['Capped USDT/USD']);
  constant(AAVE_CORE.usdeSource, 'decimals()', ['uint8'], [8n]);
  constant(AAVE_CORE.usdeSource, 'latestAnswer()', ['int256'], [100_025_400n]);
  constant(AAVE_CORE.usdeSource, 'ASSET_TO_USD_AGGREGATOR()', ['address'], [PX('usdt_usd')]);
  constant(AAVE_CORE.usdeSource, 'isCapped()', ['bool'], [false]);
  constant(AAVE_CORE.usdeSource, 'getPriceCap()', ['int256'], [104_000_000n]);
  constant(AAVE_CORE.susdeSource, 'description()', ['string'], ['Capped sUSDe / USDT / USD']);
  constant(AAVE_CORE.susdeSource, 'decimals()', ['uint8'], [8n]);
  constant(AAVE_CORE.susdeSource, 'latestAnswer()', ['int256'], [120_202_747n]);
  constant(AAVE_CORE.susdeSource, 'BASE_TO_USD_AGGREGATOR()', ['address'], [AAVE_CORE.usdeSource]);
  constant(AAVE_CORE.susdeSource, 'RATIO_PROVIDER()', ['address'], [T.sUSDe]);
  constant(AAVE_CORE.susdeSource, 'getRatio()', ['int256'], [12n * 10n ** 17n]);
  constant(AAVE_CORE.susdeSource, 'isCapped()', ['bool'], [false]);

  // Aave pool, provider, oracle, data provider
  const PROVIDER = AAVE_CORE.addressesProvider;
  const ORACLE = addr(0x0a0c);
  const DP = addr(0xda7a);
  const reserves: string[] = [T.USDe, T.sUSDe, T.USDC, T.WETH];
  const cfg = (ltv: bigint, lt: bigint, bonus: bigint, dec: bigint) => ltv | (lt << 16n) | (bonus << 32n) | (dec << 48n) | (1n << 56n) | (1n << 58n);
  const params: Record<string, { cfg: bigint; source: string; price: (b: number) => bigint }> = {
    [T.USDe]: { cfg: cfg(7200n, 7500n, 10850n, 18n), source: AAVE_CORE.usdeSource, price: () => 100_025_400n },
    [T.sUSDe]: { cfg: cfg(7200n, 7500n, 10850n, 18n), source: AAVE_CORE.susdeSource, price: () => 120_202_747n },
    [T.USDC]: { cfg: cfg(7500n, 7800n, 10450n, 6n), source: PX('usdc_usd'), price: () => 99_979_178n },
    [T.WETH]: { cfg: cfg(8050n, 8300n, 10500n, 18n), source: WSRC, price: (b) => inForce(AGG_EA, b).answer },
  };
  const aTok = (i: number) => addr(0xa0 + i);
  const vTok = (i: number) => addr(0xd0 + i);
  constant(AAVE_CORE.pool, 'ADDRESSES_PROVIDER()', ['address'], [PROVIDER]);
  constant(AAVE_CORE.pool, 'getReservesList()', ['address[]'], [reserves]);
  def(AAVE_CORE.pool, 'getReserveData(address)', [RESERVE_DATA_LEGACY], ([a]) => {
    const i = reserves.indexOf(String(a).toLowerCase());
    return [[[params[reserves[i]!]!.cfg], 10n ** 27n, 0n, 10n ** 27n, 0n, 0n, 0n, BigInt(i), aTok(i), ZERO, vTok(i), addr(0x5757), 0n, 0n, 0n]];
  });
  def(AAVE_CORE.pool, 'getEModeCategoryCollateralConfig(uint8)', ['(uint16,uint16,uint16)'], ([id]) => [id === 2n ? [9000n, 9200n, 10400n] : [0n, 0n, 0n]]);
  def(AAVE_CORE.pool, 'getEModeCategoryLabel(uint8)', ['string'], ([id]) => [id === 2n ? 'sUSDe Stablecoins' : '']);
  def(AAVE_CORE.pool, 'getEModeCategoryCollateralBitmap(uint8)', ['uint128'], ([id]) => [id === 2n ? 3n : 0n]);
  def(AAVE_CORE.pool, 'getEModeCategoryBorrowableBitmap(uint8)', ['uint128'], ([id]) => [id === 2n ? 4n : 0n]);
  const U1 = addr(0xbeef01); const U2 = addr(0xbeef02); const U3 = addr(0xbeef03); const LQ = addr(0x11c0);
  const acct: Record<string, bigint[]> = {
    [U1]: [10_000n * E8, 8_500n * E8, 0n, 8300n, 8050n, 976n * 10n ** 15n],
    [U2]: [100n * E8, 99n * E8, 0n, 7500n, 7200n, 99n * 10n ** 16n],
    [U3]: [1_000n * E8, 820n * E8, 0n, 8300n, 8050n, 99n * 10n ** 16n],
  };
  def(AAVE_CORE.pool, 'getUserAccountData(address)', ['uint256', 'uint256', 'uint256', 'uint256', 'uint256', 'uint256'], ([u]) => acct[String(u).toLowerCase()]!);
  constant(AAVE_CORE.pool, 'getUserEMode(address)', ['uint256'], [0n]);
  reserves.forEach((_, i) => {
    constant(aTok(i), 'totalSupply()', ['uint256'], [1_000n * 10n ** 18n]);
    constant(aTok(i), 'balanceOf(address)', ['uint256'], [3n * 10n ** 17n]);
    constant(vTok(i), 'totalSupply()', ['uint256'], [500n * 10n ** 6n]);
    constant(vTok(i), 'balanceOf(address)', ['uint256'], [8_500n * E6]);
  });
  constant(PROVIDER, 'getPriceOracle()', ['address'], [ORACLE]);
  constant(PROVIDER, 'getPoolDataProvider()', ['address'], [DP]);
  constant(PROVIDER, 'getMarketId()', ['string'], ['Aave Ethereum Market']);
  constant(DP, 'ADDRESSES_PROVIDER()', ['address'], [PROVIDER]);
  constant(ORACLE, 'BASE_CURRENCY_UNIT()', ['uint256'], [E8]);
  def(ORACLE, 'getSourceOfAsset(address)', ['address'], ([a]) => [params[String(a).toLowerCase()]!.source]);
  def(ORACLE, 'getAssetPrice(address)', ['uint256'], ([a], b) => [params[String(a).toLowerCase()]!.price(b)]);
  const LB = W.fromBlock + 100;
  const liq = (b: number, li: number, tx: number, user: string, coll: string, debt: string, cover: bigint, seized: bigint) =>
    log(AAVE_CORE.pool, [EV.aaveLiquidationCall.hash, toTopic(coll), toTopic(debt), toTopic(user)], encodeAbi(['uint256', 'uint256', 'address', 'bool'], [cover, seized, LQ, false]), b, li, tx);
  liq(LB, 5, 0x71, U1, T.WETH, T.USDC, 2_000n * E6, 53n * 10n ** 16n);
  liq(LB, 9, 0x71, U1, T.WETH, T.USDC, 1_000n * E6, 26n * 10n ** 16n);
  liq(LB + 50, 1, 0x72, U2, T.sUSDe, T.USDC, 10n * E6, 9n * E18);
  liq(W.fromBlock - 50, 1, 0x73, U3, T.WETH, T.USDC, 500n * E6, 13n * 10n ** 16n);

  // Morpho Blue: M1 sUSDe/USDT (RedStone sUSDe market feed; liquidated), M2 sUSDe/DAI (vault rate), M3 WETH/USDC (liquidated)
  const RS = addr(0x7ed5);
  constant(RS, 'getDataFeedId()', ['bytes32'], ['0x' + Buffer.from('sUSDe').toString('hex').padEnd(64, '0')]);
  constant(RS, 'description()', ['string'], ['RedStone Price Feed for sUSDe']);
  constant(RS, 'decimals()', ['uint8'], [8n]);
  constant(RS, 'latestAnswer()', ['int256'], [120_218_697n]);
  const [O1, O2, O3, O4, IRM] = [addr(0x0101), addr(0x0102), addr(0x0103), addr(0x0104), addr(0x1e)];
  // a PT of sUSDe: PT.SY() → SY.yieldToken() = sUSDe → asset() = USDe; priced by a linear-discount feed
  const [PT, SYT, LIN] = [addr(0x9701), addr(0x9702), addr(0x9703)];
  token(PT, 'PT-sUSDE-27NOV2025', 18);
  constant(PT, 'SY()', ['address'], [SYT]);
  constant(SYT, 'yieldToken()', ['address'], [T.sUSDe]);
  constant(LIN, 'PT()', ['address'], [PT]);
  constant(LIN, 'baseDiscountPerYear()', ['uint256'], [15n * 10n ** 16n]);
  constant(LIN, 'decimals()', ['uint8'], [18n]);
  constant(LIN, 'latestAnswer()', ['int256'], [98n * 10n ** 16n]);
  const v2 = (o: string, x: { baseVault?: string; baseFeed1?: string; quoteFeed1?: string; scale: bigint; price: (b: number) => bigint }) => {
    constant(o, 'BASE_VAULT()', ['address'], [x.baseVault ?? ZERO]);
    constant(o, 'BASE_VAULT_CONVERSION_SAMPLE()', ['uint256'], [x.baseVault ? E18 : 1n]);
    constant(o, 'QUOTE_VAULT()', ['address'], [ZERO]);
    constant(o, 'QUOTE_VAULT_CONVERSION_SAMPLE()', ['uint256'], [1n]);
    constant(o, 'BASE_FEED_1()', ['address'], [x.baseFeed1 ?? ZERO]);
    constant(o, 'BASE_FEED_2()', ['address'], [ZERO]);
    constant(o, 'QUOTE_FEED_1()', ['address'], [x.quoteFeed1 ?? ZERO]);
    constant(o, 'QUOTE_FEED_2()', ['address'], [ZERO]);
    constant(o, 'SCALE_FACTOR()', ['uint256'], [x.scale]);
    def(o, 'price()', ['uint256'], (_, b) => [x.price(b)]);
  };
  v2(O1, { baseFeed1: RS, quoteFeed1: PX('usdt_usd'), scale: 10n ** 24n, price: (b) => (b >= W.fromBlock + 170 ? 119n * 10n ** 22n : 12n * 10n ** 23n) });
  v2(O2, { baseVault: T.sUSDe, scale: E18, price: () => 12n * 10n ** 35n });
  v2(O3, { baseFeed1: PX('eth_usd'), quoteFeed1: PX('usdc_usd'), scale: 10n ** 16n, price: (b) => inForce(AGG.eth_usd!, b).answer * 10n ** 16n });
  v2(O4, { baseFeed1: LIN, scale: 10n ** 6n, price: () => 98n * 10n ** 22n });
  const markets = [
    { loanToken: T.USDT, collateralToken: T.sUSDe, oracle: O1, irm: IRM, lltvWad: 915n * 10n ** 15n, borrow: 886_051n * E6, supply: 1_000_000n * E6 },
    { loanToken: T.DAI, collateralToken: T.sUSDe, oracle: O2, irm: IRM, lltvWad: 915n * 10n ** 15n, borrow: 4_281_695n * E18, supply: 5_000_000n * E18 },
    { loanToken: T.USDC, collateralToken: T.WETH, oracle: O3, irm: IRM, lltvWad: 86n * 10n ** 16n, borrow: 9_000_000n * E6, supply: 10_000_000n * E6 },
    { loanToken: T.USDC, collateralToken: PT, oracle: O4, irm: IRM, lltvWad: 915n * 10n ** 15n, borrow: 5_000_000n * E6, supply: 6_000_000n * E6 },
  ].map((m) => ({ ...m, id: marketId({ loanToken: m.loanToken as `0x${string}`, collateralToken: m.collateralToken as `0x${string}`, oracle: m.oracle as `0x${string}`, irm: m.irm as `0x${string}`, lltvWad: m.lltvWad }) }));
  markets.forEach((m, i) => log(MORPHO_BLUE, [EV.morphoCreateMarket.hash, m.id], encodeAbi(['(address,address,address,address,uint256)'], [[m.loanToken, m.collateralToken, m.oracle, m.irm, m.lltvWad]]), 23_000_000 + i, 0, 0x100 + i));
  def(MORPHO_BLUE, 'market(bytes32)', ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'], ([id]) => {
    const m = markets.find((x) => x.id === String(id).toLowerCase());
    return m ? [m.supply, m.supply, m.borrow, m.borrow, BigInt(TS0), 0n] : [0n, 0n, 0n, 0n, 0n, 0n];
  });
  def(MORPHO_BLUE, 'idToMarketParams(bytes32)', ['address', 'address', 'address', 'address', 'uint256'], ([id]) => {
    const m = markets.find((x) => x.id === String(id).toLowerCase())!;
    return [m.loanToken, m.collateralToken, m.oracle, m.irm, m.lltvWad];
  });
  const mliq = (m: number, b: number, li: number, borrower: string, repaid: bigint, seized: bigint) =>
    log(MORPHO_BLUE, [EV.morphoLiquidate.hash, markets[m]!.id, toTopic(LQ), toTopic(borrower)], encodeAbi(['uint256', 'uint256', 'uint256', 'uint256', 'uint256'], [repaid, repaid * 10n ** 6n, seized, 0n, 0n]), b, li, 0x200 + li);
  mliq(0, W.fromBlock + 180, 3, addr(0xb0b1), 100_000n * E6, 85_000n * E18);
  mliq(2, W.fromBlock + 200, 4, addr(0xb0b2), 1_000n * E6, 3n * 10n ** 17n);

  // Curve: the MetaRegistry lists the kit pool for (USDe, USDC) only
  const BAL = [2_300_000n * E18, 2_800_000n * E6];
  def(CURVE_METAREGISTRY, 'find_pools_for_coins(address,address)', ['address[]'], ([a, b]) => [String(a).toLowerCase() === T.USDe && String(b).toLowerCase() === T.USDC ? [KIT_CURVE_USDE_USDC] : []]);
  constant(CURVE_METAREGISTRY, 'get_coins(address)', ['address[8]'], [[T.USDe, T.USDC, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO]]);
  constant(CURVE_METAREGISTRY, 'get_balances(address)', ['uint256[8]'], [[BAL[0]!, BAL[1]!, 0n, 0n, 0n, 0n, 0n, 0n]]);
  constant(CURVE_METAREGISTRY, 'get_pool_name(address)', ['string'], ['USDe-USDC']);
  constant(KIT_CURVE_USDE_USDC, 'coins(uint256)', ['address'], [T.USDe]);
  // one USDe sale on the kit pool inside EV-1 (TokenExchange: buyer indexed; sold_id, tokens_sold, bought_id, tokens_bought)
  log(KIT_CURVE_USDE_USDC, [E1_EV.curveTokenExchange.hash, toTopic(addr(0xbeef04))], encodeAbi(['int128', 'uint256', 'int128', 'uint256'], [0n, 50_000n * E18, 1n, 49_950n * E6]), W.fromBlock + 40, 2, 0x300);
  constant(KIT_CURVE_USDE_USDC, 'get_balances()', ['uint256[]'], [BAL]);
  constant(KIT_CURVE_USDE_USDC, 'get_p(uint256)', ['uint256'], [99_975n * 10n ** 13n]);
  constant(KIT_CURVE_USDE_USDC, 'price_oracle(uint256)', ['uint256'], [99_975n * 10n ** 13n]);
  def(KIT_CURVE_USDE_USDC, 'get_dy(int128,int128,uint256)', ['uint256'], ([i, , dx], b) => [i === 0n ? ((dx as bigint) * (b >= W.fromBlock + 30 ? 9_990n : 9_998n)) / 10_000n / 10n ** 12n : ((dx as bigint) * 10n ** 12n * 9_997n) / 10_000n]);

  const m = createMockRpc({
    call(to, data, block) {
      const h = C.get(to)?.get(data.slice(0, 10));
      if (!h) return { error: { code: 3, message: 'execution reverted' } };
      const b = block === 'latest' ? W.toBlock : block;
      const args = decodeAbi(splitSignature(h.sig).inputs, '0x' + data.slice(10));
      return encodeAbi(h.returns, h.f(args, b));
    },
    logs: (f) => filterLogs(LOGS, f),
    blockTimestamp: tsOf,
    code: (a) => (C.has(a) ? '0x6001' : '0x'),
  });
  return { m, users: [U1, U2, U3, LQ, addr(0xb0b1), addr(0xb0b2), addr(0xbeef04)], markets };
}

const census: { rows: CensusRow[]; meta: Record<string, unknown> } = {
  meta: {},
  rows: [
    { chain: 'mainnet', user: addr(0xbeef01), events: 2, block: W.fromBlock + 100, t0Ts: 0, debtUsd: 8_500, aaveClosedUsd: 3_000, excluded: false, collSymbol: 'WETH', debtSymbol: 'USDC', liqLine: 0.81, healthFactor: 0.976 },
    { chain: 'mainnet', user: addr(0xbeef03), events: 1, block: W.fromBlock - 50, t0Ts: 0, debtUsd: 820, aaveClosedUsd: 500, excluded: false, collSymbol: 'WETH', debtSymbol: 'USDC', liqLine: 0.81, healthFactor: 0.99 },
    { chain: 'arbitrum', user: addr(0x999), events: 1, block: 1, t0Ts: 0, debtUsd: 1, aaveClosedUsd: 1, excluded: false, collSymbol: 'WETH', debtSymbol: 'USDC', liqLine: 0.8, healthFactor: 0.9 },
  ],
};
const kaskadRow = (b: number, li: number, tx: number, user: number, coll: string, cover: bigint, seized: bigint, usd: number): KaskadRow => ({
  block: b, tx: '0x' + tx.toString(16).padStart(64, '0'), logIndex: li, user: addr(user), collateralAsset: coll, debtAsset: T.USDC, debtToCover: String(cover),
  collateralSeized: String(seized), debtUsd: usd, collateralUsd: 0, liquidator: addr(0x11c0),
});
const kaskad = {
  from: W.fromBlock, to: W.toBlock, pool: AAVE_CORE.pool,
  liquidations: [
    kaskadRow(W.fromBlock + 100, 5, 0x71, 0xbeef01, T.WETH, 2_000n * E6, 53n * 10n ** 16n, 1_999.58),
    kaskadRow(W.fromBlock + 100, 9, 0x71, 0xbeef01, T.WETH, 1_000n * E6, 26n * 10n ** 16n, 999.79),
    kaskadRow(W.fromBlock + 150, 1, 0x72, 0xbeef02, T.sUSDe, 10n * E6, 9n * E18, 10),
  ],
};
// the public ETH/USD aggregator: seed 4,000 until its round (block W+50, ts NOM.start + 611) → minute 11 onward 3,900
const prices: PricesFile = {
  startTs: NOM.start, stepSeconds: 60, count: 40,
  columns: {
    ethOracle: Array.from({ length: 40 }, (_, i) => (i >= 11 ? 3_900 : 4_000)),
    btcOracle: Array.from({ length: 40 }, () => 100_000),
    stethEthOracle: Array.from({ length: 40 }, () => 0.9996),
    // minute-end clock: minute m holds the state at the last block ≤ startTs + 60(m + 1); block W+30 (ts startTs + 371) moves the quote
    usdeOnchain: Array.from({ length: 40 }, (_, i) => (i <= 5 ? 0.9998 : 0.999)),
  },
};

function filesOf(dir: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const f of readdirSync(dir).sort()) {
    const buf = readFileSync(join(dir, f));
    out[f] = f.endsWith('.gz') ? gunzipSync(buf).toString('utf8') : buf.toString('utf8');
  }
  return out;
}

test('runE1 on a mock chain: tables, MQ-7 classes, census / kaskad / feed checks, cross-check, hashes only, byte-identical re-run', { timeout: 240_000 }, async () => {
  const roots = [mkdtempSync(join(tmpdir(), 'rcd-e1-run-')), mkdtempSync(join(tmpdir(), 'rcd-e1-run-'))];
  const dirs = roots.map((r) => join(r, 'e1'));
  let users: string[] = [];
  try {
    const run = async (dir: string) => {
      const ch = chain();
      users = ch.users;
      const net = createMockNetwork({ 'one.mock': ch.m, 'two.mock': ch.m });
      const endpoints = [
        { url: 'https://one.mock', maxBatch: 100, maxLogRange: 1_000_000, maxConcurrent: 4, logs: true, note: '' },
        { url: 'https://two.mock', maxBatch: 100, maxLogRange: 1_000_000, maxConcurrent: 4, logs: true, note: '' },
      ];
      const client = createPublicPool({ fetch: net, endpoints, routes: { '*': ['one.mock', 'two.mock'] } });
      return runE1({
        client, dir, createdAt: '2026-10-04T00:00:00.000Z', env: { RCD_SALT: 'test-salt' }, git: { head: 'test', src_dirty: false }, crossCheckCache: null,
        thirdParty: { census, prices, kaskad }, window: W, nominal: NOM, censusTs: CENSUS_TS,
      });
    };
    const r = await run(dirs[0]!);
    const d = dirs[0]!;
    assert.deepEqual(Object.keys(r.tables).sort(), [
      'aave_emodes', 'aave_liquidations', 'aave_params', 'blocks', 'census_compare', 'census_feeds', 'chainlink_rounds', 'contracts', 'crosscheck',
      'curve_pools', 'curve_trades', 'findings', 'kaskad_compare', 'morpho_liquidations', 'morpho_markets', 'morpho_oracle_paths', 'morpho_oracles', 'oracle_feeds',
      'usde_depth', 'usde_price_path',
    ]);
    // Aave params and the e-mode
    const ap = readChainTable(d, 'aave_params', { verify: true });
    assert.equal(ap.length, 4);
    const usde = ap.find((x) => x.symbol === 'USDe')!;
    assert.deepEqual([usde.ltv_bps, usde.lt_bps, usde.liquidation_bonus_bps, usde.decimals, usde.task_selected, usde.oracle_source_description, usde.emode_collateral_ids],
      [7200, 7500, 10850, 18, true, 'Capped USDT/USD', [2]]);
    assert.equal(ap.find((x) => x.symbol === 'WETH')!.task_selected, false);
    const em = readChainTable(d, 'aave_emodes');
    assert.deepEqual(em.map((e) => [e.id, e.lt_bps, e.collateral_symbols, e.borrowable_symbols, e.usde_family_collateral]), [[2, 9200, ['USDe', 'sUSDe'], ['USDC'], true]]);
    // liquidations over the census window: 4 rows, one before EV-1; two for U1 in one block
    const al = readChainTable(d, 'aave_liquidations', { verify: true });
    assert.deepEqual(al.map((x) => [x.block, x.intra_block_seq, x.in_ev1_window, x.usd_yielding_collateral]), [
      [W.fromBlock - 50, 0, false, false], [W.fromBlock + 100, 0, true, false], [W.fromBlock + 100, 1, true, false], [W.fromBlock + 150, 0, true, true],
    ]);
    assert.equal(al[2]!.prior_same_block_seized_raw, String(53n * 10n ** 16n));
    assert.equal(al[1]!.coll_price_pre_raw, String(3_950n * E8)); // Aave's ETH source aggregator round at W+60
    assert.equal(al[1]!.pre_health_factor, 0.976);
    // Morpho: two liquidations; the sUSDe/USDT market is USDe-family with a market-price (RedStone sUSDe) oracle
    const ml = readChainTable(d, 'morpho_liquidations');
    assert.deepEqual(ml.map((x) => [x.collateral_symbol, x.loan_symbol, x.usde_family, x.oracle_class, x.repaid_units, x.repaid_usd]), [
      ['sUSDe', 'USDT', true, 'market_price', 100_000, 100_000], ['WETH', 'USDC', false, null, 1_000, 1_000],
    ]);
    assert.ok(Math.abs((ml[0]!.lif_implied as number) - 85_000 * 1.19 / 100_000) < 1e-9);
    const mm = readChainTable(d, 'morpho_markets');
    assert.deepEqual(mm.map((x) => [x.collateral_symbol + '/' + x.loan_symbol, x.usde_family, x.oracle_class, x.scope]).sort(), [
      ['PT-sUSDE-27NOV2025/USDC', true, 'fixed_or_fundamental', ['usde_family_borrow']], ['WETH/USDC', false, null, ['liquidated_in_ev1']],
      ['sUSDe/DAI', true, 'fixed_or_fundamental', ['usde_family_borrow']], ['sUSDe/USDT', true, 'market_price', ['liquidated_in_ev1', 'usde_family_borrow']],
    ]);
    assert.deepEqual(mm.find((x) => x.collateral_symbol === 'PT-sUSDE-27NOV2025')!.collateral_chain, ['PT-sUSDE-27NOV2025(self)', 'sUSDe(pt_sy_yield_token)', 'USDe(erc4626_asset)']);
    const m1 = mm.find((x) => x.collateral_symbol === 'sUSDe' && x.loan_symbol === 'USDT')!;
    assert.ok(Math.abs((m1.oracle_min_vs_start as number) - (1.19 / 1.2 - 1)) < 1e-9);
    assert.deepEqual(m1.collateral_chain, ['sUSDe(self)', 'USDe(erc4626_asset)']);
    const mo = readChainTable(d, 'morpho_oracles');
    assert.deepEqual(mo.map((o) => o.collateral_leg_class).sort(), ['fixed_or_fundamental', 'fixed_or_fundamental', 'market_price', null].sort());
    assert.equal(r.tables.morpho_oracle_paths, 4 * readChainTable(d, 'usde_price_path').length);
    // feeds and rounds: the USDe source is USDT/USD; rounds of both ETH/USD aggregators; one seed per aggregator
    const of = readChainTable(d, 'oracle_feeds');
    assert.equal(of.find((n) => n.address === AAVE_CORE.usdeSource)!.type, 'capo_stable');
    assert.equal(of.find((n) => n.address === addr(0x7ed5))!.class, 'market');
    const cr = readChainTable(d, 'chainlink_rounds');
    assert.equal(cr.filter((x) => x.kind === 'round').length, 2);
    assert.equal(cr.filter((x) => x.kind === 'seed').length, 9);
    // Curve: one pool, the grid, minute-end membrane-app alignment
    const pp = readChainTable(d, 'usde_price_path');
    assert.equal(pp[0]!.block, W.fromBlock);
    assert.ok(pp.every((x) => x.deepest_pool === KIT_CURVE_USDE_USDC && x.usde_usdc_kit_1unit === ((x.block as number) >= W.fromBlock + 30 ? 0.999 : 0.9998)));
    assert.ok(pp.some((x) => x.usde_usdc_kit_1unit === 0.999 && x.membrane_app_usde_onchain === 0.999));
    assert.ok(pp.filter((x) => x.membrane_app_usde_onchain !== null).every((x) => x.kit_minus_membrane_app === 0));
    assert.ok(Math.abs((pp[0]!.usde_usd_kit as number) - 0.9998) < 1e-12); // USDC/USD answer 1.00000000 in the mock
    const ud = readChainTable(d, 'usde_depth');
    assert.equal(ud.length, pp.length);
    assert.equal((ud[0]!.dy_raw as Record<string, string>)['1000000'], String(999_800n * E6));
    // comparisons
    const cc = readChainTable(d, 'census_compare');
    assert.deepEqual(cc.filter((x) => x.in_census === true).map((x) => [x.events_match, x.usd_match, x.first_block_match]), [[true, true, true], [true, true, true]]);
    assert.match(String(cc.find((x) => x.in_census === false)!.note), /inverted LT 0\.9801 outside/);
    const kc = readChainTable(d, 'kaskad_compare');
    assert.ok(kc.every((x) => x.found === true && x.debt_to_cover_equal === true && x.collateral_seized_equal === true && x.usd_within_cent_post === true));
    const cf = readChainTable(d, 'census_feeds');
    const verdict = (check: string, series: string, cand: string) => cf.find((x) => x.check === check && x.series === series && x.candidate === cand)?.verdict;
    const pubEth = addr(0xa600);
    assert.equal(verdict('census_minute_column', 'ethOracle', pubEth), 'reproduces');
    assert.equal(verdict('census_minute_column', 'ethOracle', addr(0xa6ea)), 'differs');
    assert.equal(verdict('aave_getAssetPrice_N-1', 'WETH', addr(0xa6ea)), 'reproduces');
    assert.equal(verdict('aave_getAssetPrice_N-1', 'WETH', pubEth), 'partly'); // equal only before either aggregator's round
    // cross-check: every sampled value and the three log re-reads match on the other mock host
    const xc = readChainTable(d, 'crosscheck');
    assert.ok(xc.length >= 23);
    assert.ok(xc.every((x) => x.match === true), JSON.stringify(xc.filter((x) => x.match !== true)));
    assert.equal(xc.filter((x) => x.kind === 'logs').length, 4);
    const tr = readChainTable(d, 'curve_trades');
    assert.deepEqual(tr.map((x) => [x.block, x.sold_symbol, x.sold_units, x.bought_symbol, x.usde_side, x.price_quote_per_usde_coin]), [[W.fromBlock + 40, 'USDe', 50_000, 'USDC', 'sell_usde', 0.999]]);
    // provenance: hosts only, salt recorded, canonical check attached
    const prov = readChainProvenance(d)!;
    assert.equal(prov.event, 'e1');
    assert.equal(Object.keys(prov.tables).length, 20);
    assert.ok(JSON.stringify(prov).includes('wallet_hash salt: env'));
    assert.ok(!JSON.stringify(prov).includes('https://'));
    assert.equal(prov.tables.aave_liquidations!.canonical!.mismatches.length, 0);
    // no raw user, borrower or liquidator address in any file
    const files = filesOf(d);
    for (const a of users) for (const [f, text] of Object.entries(files)) assert.ok(!text.includes(a.slice(2)), `${a} in ${f}`);
    // re-run: byte-identical files
    await run(dirs[1]!);
    const again = filesOf(dirs[1]!);
    assert.deepEqual(Object.keys(again), Object.keys(files));
    for (const f of Object.keys(files)) assert.equal(again[f], files[f], f);
  } finally {
    for (const d of roots) rmSync(d, { recursive: true, force: true });
  }
});
