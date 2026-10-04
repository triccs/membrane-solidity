// E4 context: every contract of the E4 address kit verified on chain (eth_getCode non-empty + one identity read whose
// answer is checked) at each block the pull uses; token decimals read on chain (never assumed); the Morpho markets'
// and the Pendle market's creation logs; the Morpho oracle's feed. Spec §5 E4 address kit.

import type { AbiValue } from '../../abi.ts';
import { E4_ADDRESSES, TOKENS } from '../../events.ts';
import { getCode, getLogs, type RpcClient } from '../../rpc.ts';
import { callMany, must, sameAddress, verifyContracts, type ContractCheck, type ContractCheckSpec } from '../common.ts';
import { MORPHO_BLUE_DEPLOY_BLOCK } from '../metamorpho.ts';
import { MORPHO_EVENTS, MORPHO_EXTRA_FN } from '../morpho.ts';
import { findPendleMarketCreation, PENDLE_EXTRA_FN, type PendleMarketCreation } from '../pendle.ts';
import { CURVE_EXTRA_FN } from '../curve.ts';
import { EV, FN } from '../selectors.ts';
import { decodeLog } from '../../abi.ts';
import { E4_MARKETS, type E4MarketKey } from './config.ts';

const lc = (a: string) => a.toLowerCase();
const ZERO = '0x0000000000000000000000000000000000000000';

/** Morpho oracle getters (morpho-org/morpho-blue-oracles MorphoChainlinkOracleV2: BASE_FEED_1 … SCALE_FACTOR, immutables). */
export const ORACLE_FN = {
  BASE_FEED_1: { sig: 'BASE_FEED_1()', hash: '0xf50a4718', source: 'MorphoChainlinkOracleV2 immutable' },
  BASE_FEED_2: { sig: 'BASE_FEED_2()', hash: '0xdc53858c', source: 'MorphoChainlinkOracleV2 immutable' },
  QUOTE_FEED_1: { sig: 'QUOTE_FEED_1()', hash: '0x56095e11', source: 'MorphoChainlinkOracleV2 immutable' },
  QUOTE_FEED_2: { sig: 'QUOTE_FEED_2()', hash: '0xacfbd39e', source: 'MorphoChainlinkOracleV2 immutable' },
  BASE_VAULT: { sig: 'BASE_VAULT()', hash: '0xeaa2d7b4', source: 'MorphoChainlinkOracleV2 immutable' },
  QUOTE_VAULT: { sig: 'QUOTE_VAULT()', hash: '0x2e6f20a6', source: 'MorphoChainlinkOracleV2 immutable' },
  SCALE_FACTOR: { sig: 'SCALE_FACTOR()', hash: '0xce4b5bbe', source: 'MorphoChainlinkOracleV2 immutable' },
  description: { sig: 'description()', hash: '0x7284e416', source: 'Chainlink AggregatorV3Interface' },
  latestRoundData: { sig: 'latestRoundData()', hash: '0xfeaf968c', source: 'Chainlink AggregatorV3Interface' },
  symbol: { sig: 'symbol()', hash: '0x95d89b41', source: 'EIP-20' },
  name: { sig: 'name()', hash: '0x06fdde03', source: 'EIP-20' },
} as const;

export interface TokenInfo { address: string; symbol: string; decimals: number }

export interface E4MorphoMarketInfo {
  key: E4MarketKey; id: string; loanToken: TokenInfo; collateralToken: TokenInfo; oracle: string; irm: string; lltv: bigint;
  createdBlock: number; createdTx: string;
}

export interface E4Context {
  t0: number;
  t0Ts: number;
  morpho: string;
  markets: Record<E4MarketKey, E4MorphoMarketInfo>;
  oracle: { address: string; baseFeed1: string; feedDescription: string; scaleFactor: bigint; otherFeeds: Record<string, string> };
  pendle: {
    market: string; router: string; factory: string; version: bigint; sy: string; pt: string; yt: string; expiry: bigint;
    nonOverrideLnFeeRateRoot: bigint; routerLnFeeRateRoot: bigint; reserveFeePercent: bigint; treasury: string;
    syAsset: { type: number; address: string; decimals: number }; syYieldToken: string; syDecimals: number; ptDecimals: number; ytDecimals: number;
    deployBlock: number; creation: PendleMarketCreation;
  };
  curve: { pool: string; coins: TokenInfo[] };
  reusd: TokenInfo;
  checks: ContractCheck[];
  labels: string[];
}

/** First block at which `address` has code, by binary search over [lo, hi] (code at hi required). */
export async function findDeployBlock(c: RpcClient, address: string, lo: number, hi: number): Promise<number> {
  const has = async (b: number) => (await getCode(c, address, b)).length > 2;
  if (!(await has(hi))) throw new Error(`pull e4: no code at ${address} at block ${hi}`);
  if (await has(lo)) return lo;
  while (hi - lo > 1) {
    const mid = (lo + hi) >> 1;
    if (await has(mid)) hi = mid; else lo = mid;
  }
  return hi;
}

const eq = (want: string, what: string) => (v: AbiValue[]) => (sameAddress(v[0], want) ? true : `${what} = ${String(v[0])}, expected ${want}`);
const str = (want: string, what: string) => (v: AbiValue[]) => (v[0] === want ? true : `${what} = ${JSON.stringify(v[0])}, expected ${JSON.stringify(want)}`);

/**
 * Identity specs for the E4 address kit. `discovered` holds addresses read from chain at t0 (the oracle feed, the Pendle factory)
 * so that later blocks verify the same contracts.
 */
export function e4ContractSpecs(discovered: { feed: string; pendleFactory: string }): (ContractCheckSpec & { role: string })[] {
  const A = E4_ADDRESSES;
  const usdc = E4_MARKETS[0]!;
  return [
    {
      role: 'morpho_blue', address: A.morphoBlue,
      identity: { sig: FN.idToMarketParams.sig, args: [usdc.id], returns: ['address', 'address', 'address', 'address', 'uint256'] },
      expect: (v) => (sameAddress(v[0], usdc.params.loanToken) && sameAddress(v[1], usdc.params.collateralToken) && sameAddress(v[2], usdc.params.oracle)
        && sameAddress(v[3], usdc.params.irm) && v[4] === usdc.params.lltvWad ? true : `idToMarketParams(usdc) = ${String(v)}`),
    },
    { role: 'morpho_irm', address: A.irm, identity: { sig: MORPHO_EXTRA_FN.irmMorpho.sig, returns: ['address'] }, expect: eq(A.morphoBlue, 'IRM.MORPHO()') },
    { role: 'morpho_oracle', address: A.oracle, identity: { sig: ORACLE_FN.BASE_FEED_1.sig, returns: ['address'] }, expect: eq(discovered.feed, 'oracle.BASE_FEED_1()') },
    {
      role: 'morpho_oracle_feed', address: discovered.feed, identity: { sig: ORACLE_FN.description.sig, returns: ['string'] },
      expect: (v) => (typeof v[0] === 'string' && v[0].length > 0 ? true : 'empty description()'),
    },
    { role: 'usdc', address: TOKENS.USDC, identity: { sig: ORACLE_FN.symbol.sig, returns: ['string'] }, expect: str('USDC', 'symbol()') },
    { role: 'usdt', address: TOKENS.USDT, identity: { sig: ORACLE_FN.symbol.sig, returns: ['string'] }, expect: str('USDT', 'symbol()') },
    { role: 'pendle_pt', address: A.pt, identity: { sig: PENDLE_EXTRA_FN.ptSY.sig, returns: ['address'] }, expect: eq(A.sy, 'PT.SY()') },
    { role: 'pendle_yt', address: A.yt, identity: { sig: PENDLE_EXTRA_FN.ytPT.sig, returns: ['address'] }, expect: eq(A.pt, 'YT.PT()') },
    { role: 'pendle_sy', address: A.sy, identity: { sig: PENDLE_EXTRA_FN.syYieldToken.sig, returns: ['address'] }, expect: eq(A.reUSD, 'SY.yieldToken()') },
    {
      role: 'pendle_market', address: A.pendleMarket, identity: { sig: PENDLE_EXTRA_FN.readTokens.sig, returns: ['address', 'address', 'address'] },
      expect: (v) => (sameAddress(v[0], A.sy) && sameAddress(v[1], A.pt) && sameAddress(v[2], A.yt) ? true : `readTokens() = ${String(v)}`),
    },
    {
      role: 'pendle_market_factory', address: discovered.pendleFactory, identity: { sig: PENDLE_EXTRA_FN.isValidMarket.sig, args: [lc(A.pendleMarket)], returns: ['bool'] },
      expect: (v) => (v[0] === true ? true : 'isValidMarket(market) = false'),
    },
    { role: 'reusd', address: A.reUSD, identity: { sig: ORACLE_FN.symbol.sig, returns: ['string'] }, expect: str('reUSD', 'reUSD.symbol()') },
    { role: 'curve_reusd_usdc', address: A.curveReUsdUsdc, identity: { sig: CURVE_EXTRA_FN.coins.sig, args: [0n], returns: ['address'] }, expect: eq(A.reUSD, 'coins(0)') },
  ];
}

/**
 * The Pendle router is only the `readState(router)` argument (never called). Its check: code at the block, and the market
 * factory's getMarketConfig(market, router) returning a non-zero fee override (the factory knows this router).
 */
export async function verifyRouter(c: RpcClient, factory: string, block: number): Promise<ContractCheck> {
  const code = await getCode(c, E4_ADDRESSES.pendleRouter, block);
  const [cfg] = await callMany(c, [{ to: factory, sig: PENDLE_EXTRA_FN.getMarketConfig.sig, args: [lc(E4_ADDRESSES.pendleMarket), lc(E4_ADDRESSES.pendleRouter)], returns: ['address', 'uint80', 'uint8'] }], block);
  const bytes = Math.max(0, (code.length - 2) / 2);
  let reason: string | null = null;
  if (bytes === 0) reason = `no code at block ${block}`;
  else if (!cfg!.ok) reason = `factory.getMarketConfig failed: ${cfg!.error.message}`;
  else if (cfg!.values[1] === 0n) reason = 'factory.getMarketConfig(market, router).overriddenFee = 0 (router unknown to the factory)';
  return {
    address: lc(E4_ADDRESSES.pendleRouter), block, code_bytes: bytes, identity_sig: `factory.${PENDLE_EXTRA_FN.getMarketConfig.sig}`,
    identity: cfg!.ok ? cfg!.values : null, ok: reason === null, reason,
  };
}

async function tokenInfo(c: RpcClient, addresses: readonly string[], block: number): Promise<TokenInfo[]> {
  const res = await callMany(c, addresses.flatMap((a) => [
    { to: a, sig: ORACLE_FN.symbol.sig, returns: ['string'] }, { to: a, sig: FN.decimals.sig, returns: ['uint8'] },
  ]), block);
  return addresses.map((a, i) => ({
    address: lc(a), symbol: must(res[2 * i]!, `${a}.symbol()`)[0] as string, decimals: Number(must(res[2 * i + 1]!, `${a}.decimals()`)[0] as bigint),
  }));
}

/** Builds the E4 context at t0 and verifies every contract at each block in `verifyAt` (t0 included). */
export async function buildE4Context(c: RpcClient, o: { t0: number; t0Ts: number; verifyAt: readonly number[]; log?: (m: string) => void }): Promise<E4Context> {
  const A = E4_ADDRESSES;
  const t0 = o.t0;
  const labels: string[] = [];
  // discovery reads at t0
  const disc = await callMany(c, [
    { to: A.oracle, sig: ORACLE_FN.BASE_FEED_1.sig, returns: ['address'] },
    { to: A.oracle, sig: ORACLE_FN.BASE_FEED_2.sig, returns: ['address'] },
    { to: A.oracle, sig: ORACLE_FN.QUOTE_FEED_1.sig, returns: ['address'] },
    { to: A.oracle, sig: ORACLE_FN.QUOTE_FEED_2.sig, returns: ['address'] },
    { to: A.oracle, sig: ORACLE_FN.BASE_VAULT.sig, returns: ['address'] },
    { to: A.oracle, sig: ORACLE_FN.QUOTE_VAULT.sig, returns: ['address'] },
    { to: A.oracle, sig: ORACLE_FN.SCALE_FACTOR.sig, returns: ['uint256'] },
    { to: A.pendleMarket, sig: PENDLE_EXTRA_FN.marketFactory.sig, returns: ['address'] },
  ], t0);
  const feed = lc(must(disc[0]!, 'oracle.BASE_FEED_1()')[0] as string);
  if (feed === ZERO) throw new Error('pull e4: oracle BASE_FEED_1 is zero');
  const otherFeeds: Record<string, string> = {};
  ['BASE_FEED_2', 'QUOTE_FEED_1', 'QUOTE_FEED_2', 'BASE_VAULT', 'QUOTE_VAULT'].forEach((k, i) => { otherFeeds[k] = lc(must(disc[i + 1]!, `oracle.${k}()`)[0] as string); });
  const scaleFactor = must(disc[6]!, 'oracle.SCALE_FACTOR()')[0] as bigint;
  const pendleFactory = lc(must(disc[7]!, 'market.factory()')[0] as string);

  // contract checks at every requested block
  const specs = e4ContractSpecs({ feed, pendleFactory });
  const checks: ContractCheck[] = [];
  for (const b of [...new Set([t0, ...o.verifyAt])].sort((x, y) => x - y)) {
    const res = await verifyContracts(c, specs, b);
    const router = await verifyRouter(c, pendleFactory, b);
    for (const r of [...res, router]) {
      if (!r.ok) throw new Error(`pull e4: contract check failed for ${r.address} at block ${b}: ${r.reason}`);
      checks.push(r);
    }
    o.log?.(`e4: ${res.length + 1} contracts verified at block ${b}`);
  }

  // static reads at t0
  const st = await callMany(c, [
    { to: feed, sig: ORACLE_FN.description.sig, returns: ['string'] },
    { to: A.pendleMarket, sig: PENDLE_EXTRA_FN.marketVersion.sig, returns: ['uint256'] },
    { to: A.pendleMarket, sig: FN.pendleExpiry.sig, returns: ['uint256'] },
    { to: A.pendleMarket, sig: PENDLE_EXTRA_FN.nonOverrideLnFeeRateRoot.sig, returns: ['uint80'] },
    { to: pendleFactory, sig: PENDLE_EXTRA_FN.getMarketConfig.sig, args: [lc(A.pendleMarket), lc(A.pendleRouter)], returns: ['address', 'uint80', 'uint8'] },
    { to: A.sy, sig: PENDLE_EXTRA_FN.syAssetInfo.sig, returns: ['uint8', 'address', 'uint8'] },
    { to: A.sy, sig: FN.decimals.sig, returns: ['uint8'] },
    { to: A.pt, sig: FN.decimals.sig, returns: ['uint8'] },
    { to: A.yt, sig: FN.decimals.sig, returns: ['uint8'] },
    { to: A.curveReUsdUsdc, sig: CURVE_EXTRA_FN.coins.sig, args: [1n], returns: ['address'] },
    { to: A.curveReUsdUsdc, sig: CURVE_EXTRA_FN.nCoins.sig, returns: ['uint256'] },
  ], t0);
  const feedDescription = must(st[0]!, 'feed.description()')[0] as string;
  const version = must(st[1]!, 'market.VERSION()')[0] as bigint;
  if (version !== 7n) labels.push(`pendle market VERSION() = ${version} (decoders follow PendleMarketV7)`);
  const cfg = must(st[4]!, 'factory.getMarketConfig') as [string, bigint, bigint];
  const ai = must(st[5]!, 'SY.assetInfo()') as [bigint, string, bigint];
  const coin1 = lc(must(st[9]!, 'curve.coins(1)')[0] as string);
  const nCoins = must(st[10]!, 'curve.N_COINS()')[0] as bigint;
  if (!sameAddress(coin1, TOKENS.USDC) || nCoins !== 2n) throw new Error(`pull e4: Curve pool coins(1) = ${coin1}, N_COINS = ${nCoins}`);

  // Morpho markets: params (identity above), token decimals, creation logs (CreateMarket since Morpho Blue's deployment)
  const toks = await tokenInfo(c, [TOKENS.USDC, TOKENS.USDT, A.pt, A.reUSD], t0);
  const [usdc, usdt, pt, reusd] = toks as [TokenInfo, TokenInfo, TokenInfo, TokenInfo];
  const cm = await getLogs(c, { address: A.morphoBlue, topics: [EV.morphoCreateMarket.hash, E4_MARKETS.map((m) => m.id)], fromBlock: MORPHO_BLUE_DEPLOY_BLOCK, toBlock: t0 });
  const markets = {} as Record<E4MarketKey, E4MorphoMarketInfo>;
  for (const m of E4_MARKETS) {
    const l = cm.find((x) => lc(x.topics[1] ?? '') === m.id);
    if (!l) throw new Error(`pull e4: no CreateMarket log for ${m.id}`);
    const d = decodeLog('CreateMarket', MORPHO_EVENTS.CreateMarket, l);
    const p = d.marketParams as AbiValue[];
    if (!sameAddress(p[0], m.params.loanToken) || !sameAddress(p[1], m.params.collateralToken) || p[4] !== m.params.lltvWad) {
      throw new Error(`pull e4: CreateMarket params of ${m.id} differ from the address kit`);
    }
    markets[m.key] = {
      key: m.key, id: m.id, loanToken: m.key === 'usdc' ? usdc : usdt, collateralToken: pt, oracle: lc(m.params.oracle), irm: lc(m.params.irm),
      lltv: m.params.lltvWad, createdBlock: Number(BigInt(l.blockNumber)), createdTx: lc(l.transactionHash),
    };
  }

  // Pendle market deployment (code search) and its CreateNewMarket log (scalarRoot, initialAnchor are internal immutables)
  const deployBlock = await findDeployBlock(c, A.pendleMarket, MORPHO_BLUE_DEPLOY_BLOCK, t0);
  const creation = await findPendleMarketCreation(c, pendleFactory, A.pendleMarket, deployBlock, deployBlock);
  if (!creation) throw new Error(`pull e4: no CreateNewMarket log for the Pendle market at its deployment block ${deployBlock}`);
  if (!sameAddress(creation.pt, A.pt)) throw new Error('pull e4: CreateNewMarket PT differs from the address kit');

  return {
    t0, t0Ts: o.t0Ts, morpho: lc(A.morphoBlue), markets,
    oracle: { address: lc(A.oracle), baseFeed1: feed, feedDescription, scaleFactor, otherFeeds },
    pendle: {
      market: lc(A.pendleMarket), router: lc(A.pendleRouter), factory: pendleFactory, version, sy: lc(A.sy), pt: lc(A.pt), yt: lc(A.yt),
      expiry: must(st[2]!, 'market.expiry()')[0] as bigint, nonOverrideLnFeeRateRoot: must(st[3]!, 'getNonOverrideLnFeeRateRoot()')[0] as bigint,
      routerLnFeeRateRoot: cfg[1] === 0n ? (must(st[3]!, 'fee')[0] as bigint) : cfg[1], reserveFeePercent: cfg[2], treasury: lc(cfg[0]),
      syAsset: { type: Number(ai[0]), address: lc(ai[1]), decimals: Number(ai[2]) }, syYieldToken: lc(A.reUSD),
      syDecimals: Number(must(st[6]!, 'SY.decimals()')[0] as bigint), ptDecimals: pt.decimals, ytDecimals: Number(must(st[8]!, 'YT.decimals()')[0] as bigint),
      deployBlock, creation,
    },
    curve: { pool: lc(A.curveReUsdUsdc), coins: [reusd, usdc] },
    reusd, checks, labels,
  };
}
