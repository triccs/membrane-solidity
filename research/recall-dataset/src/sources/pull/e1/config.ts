// E1 pull plan (Oct 10–11 2025 cascade): windows, address kit, grids, classification rules and sample sizes of
// src/sources/pull/run-e1.ts. Spec (docs/RESEARCH-RECALL-COVERAGE-DATASET.md): §5 E1 row and block/address kit, §8.1 (c)
// ("Re-pull blocks 23,549,570–23,552,570 for Aave USDe/sUSDe params, Morpho per-event rows, USDe trades and Curve depth"),
// §7.2 (round-log rule), §8.2 gate 1 (tier = raw), MQ-7 ("E1 USD-loop exposure"). Every number is cited or a named choice
// (spec §7.1: no silent defaults); tables built on a choice carry it as a provenance label. Every address is verified on
// chain (code + one identity read) before use; nothing here is trusted without that check.

/** EV-1 re-pull window, inclusive (spec §5 event windows; §8.1 (c)). Block timestamps are read on chain, never assumed. */
export const E1_WINDOW = { fromBlock: 23_549_570, toBlock: 23_552_570 } as const;

/**
 * The nominal clock times the spec gives the window ("20:00Z Oct 10", "06:00Z Oct 11"; spec §5 E1 anchors). Used only as
 * the origin of the depth grid's minute clock and to report how far the block numbers sit from them (read on chain).
 */
export const E1_WINDOW_NOMINAL_TS = { start: 1_760_126_400, end: 1_760_162_400 } as const;

/**
 * The census window: membrane-app evidence.json meta.window "2025-10-10T00:00Z to 2025-10-11T23:59Z" and prices-1m.json
 * startTs 1,760,054,400, count 2,880 × 60 s (membrane-app@28c674d public/data/oct10-2025/). Blocks with ts in
 * [start, end] are resolved on chain. Aave liquidations and Chainlink rounds are pulled over this range (a superset of
 * EV-1) so the census can be compared and rebuilt; rows carry `in_ev1_window`.
 */
export const CENSUS_WINDOW_TS = { start: 1_760_054_400, end: 1_760_054_400 + 2_880 * 60 - 1 } as const;

/** Chain id of every E1 read. */
export const E1_CHAIN_ID = 1;

/** Aave v3 Ethereum Core (spec §5 E3/E1 kits; bgd-labs/aave-address-book AaveV3Ethereum). Oracle and data provider are read from the provider. */
export const AAVE_CORE = {
  pool: '0x87870bca3f3fd6335c3f4ce8392d69350b4fa4e2',
  addressesProvider: '0x2f39d218133afab8f2b819b1066c7e434ad94e9e',
  /** Spec §5 E1 kit "Aave USDe source" / "Aave sUSDe source": checked against AaveOracle.getSourceOfAsset at the window start. */
  usdeSource: '0xc26d4a1c46d884cff6de9800b6ae7a8cf48b4ff8',
  susdeSource: '0x42bc86f2f08419280a99d8fbea4672e7c30a86ec',
} as const;

/** Morpho Blue (morpho-org/morpho-blue; spec §5 E4 kit) and its deployment block (the first CreateMarket scan block). */
export const MORPHO_BLUE = '0xbbbbbbbbbb9cc5e90e3b3af64bdaf62c37eeffcb';
export const MORPHO_BLUE_DEPLOY_BLOCK = 18_883_124;

/** Tokens of the E1 kit (spec §5 E1; events.ts TOKENS). */
export const E1_TOKENS = {
  USDe: '0x4c9edd5852cd905f086c759e8383e09bff1e68b3',
  sUSDe: '0x9d39a5de30e57443bff2a8307a4256c8797a3497',
  USDC: '0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48',
  USDT: '0xdac17f958d2ee523a2206206994597c13d831ec7',
  DAI: '0x6b175474e89094c44da98b954eedeac495271d0f',
  sDAI: '0x83f20f44975d03b1b09e64809b757c47f942beea',
  FRAX: '0x853d955acef822db058eb8505911ed77f175b99e',
  crvUSD: '0xf939e0a03fb07f59a73314e73794be0e57ac1b4e',
  GHO: '0x40d16fc0246ad3160ccc09b8d0d3a2cd28ae6c2f',
  USDS: '0xdc035d45d973e3ec169d2276ddab16f1e407384f',
  PYUSD: '0x6c3ea9036406852006290770bedfcaba0e23a0e8',
  /** The census's exact-feed legs: Aave prices them from a plain Chainlink proxy (checked in census_feeds). */
  WETH: '0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2',
  cbBTC: '0xcbb7c0000ab88b473b1f5afd9ef808440eed33bf',
} as const;

/**
 * Chainlink proxies pulled beside the Aave sources (each checked by description() on chain). ETH/USD, BTC/USD and STETH/ETH
 * are the census feeds (membrane-app build-evidence.ts FEEDS 'ETH/USD', 'BTC/USD', 'wstETH/ETH' = the STETH/ETH market feed,
 * prices-1m.json meta.feedIdentity); the spec E1 kit names aggregator 0x7c7f…20e3f8 (Aave's ETH/USD source), which is not
 * the aggregator behind the public ETH/USD proxy, so both are pulled. USDe/USD is the task's feed; USDC/USD, USDT/USD,
 * DAI/USD and FRAX/USD price the Curve quote coins.
 */
export const CHAINLINK_PROXIES: readonly { key: string; proxy: string; description: string }[] = [
  { key: 'eth_usd', proxy: '0x5f4ec3df9cbd43714fe2740f5e3616155c5b8419', description: 'ETH / USD' },
  { key: 'btc_usd', proxy: '0xf4030086522a5beea4988f8ca5b36dbc97bee88c', description: 'BTC / USD' },
  { key: 'steth_eth', proxy: '0x86392dc19c0b719886221c78ab11eb8cf5c52812', description: 'STETH / ETH' },
  { key: 'usde_usd', proxy: '0xa569d910839ae8865da8f8e70fffb0cba869f961', description: 'USDe / USD' },
  { key: 'usdc_usd', proxy: '0x8fffffd4afb6115b954bd326cbe7b4ba576818f6', description: 'USDC / USD' },
  { key: 'usdt_usd', proxy: '0x3e7d1eab13ad0104d2750b8863b489d65364e32d', description: 'USDT / USD' },
  { key: 'dai_usd', proxy: '0xaed0c38402a5d19df6e4c03f4e2dced6e29c1ee9', description: 'DAI / USD' },
  { key: 'frax_usd', proxy: '0xb9e1e3a9feff48998e45fa90847ed4d467e8bcfd', description: 'FRAX / USD' },
];

/** Spec §5 E1 kit "Chainlink ETH/USD aggregator". */
export const KIT_ETH_USD_AGGREGATOR = '0x7c7fdfca295a787ded12bb5c1a49a8d2cc20e3f8';

/** USD feed (a CHAINLINK_PROXIES key) of each Curve quote coin, or of the asset of an ERC-4626 quote coin (sDAI → DAI). A choice. */
export const QUOTE_USD_FEED: Readonly<Record<string, string>> = {
  [E1_TOKENS.USDC]: 'usdc_usd', [E1_TOKENS.USDT]: 'usdt_usd', [E1_TOKENS.DAI]: 'dai_usd', [E1_TOKENS.FRAX]: 'frax_usd',
};

/** Curve MetaRegistry (Curve docs, "Deployment Addresses", Ethereum); identity read pool_count(). */
export const CURVE_METAREGISTRY = '0xf98b45fa17de75fb1ad0e7afd971b0ca00e379fc';

/** Spec §5 E1 kit "Curve USDe/USDC" (always pulled; "confirm each pool existed on Oct 10"). */
export const KIT_CURVE_USDE_USDC = '0x02950460e2b9529d0e00284a5fa2d7bdf3fa4d72';

/** Pairs looked up in the MetaRegistry: USDe and sUSDe against these coins (a choice: the USD stables and savings tokens with Curve pools). */
export const CURVE_PAIR_QUOTES: readonly string[] = [
  E1_TOKENS.USDC, E1_TOKENS.USDT, E1_TOKENS.DAI, E1_TOKENS.crvUSD, E1_TOKENS.GHO, E1_TOKENS.USDS, E1_TOKENS.sDAI, E1_TOKENS.FRAX, E1_TOKENS.PYUSD,
];

/**
 * Pool selection (task: "USDe/USDC (and USDe/USDT, sUSDe pools if large)"; a choice): a two-coin pool of a USDe-family coin
 * is pulled when its quote coin is USDC or USDT, or its balance value at the window start is ≥ this many USD (coins valued
 * at their ERC-4626 rate × $1: the ASSUMPTION USD_STABLE_USD, used for this threshold only).
 */
export const CURVE_LARGE_POOL_USD = 5_000_000;
/** A direct-quote pool below this value (same valuation) is empty for depth purposes and skipped (a choice). */
export const CURVE_MIN_POOL_USD = 10_000;
export const CURVE_DIRECT_QUOTES: readonly string[] = [E1_TOKENS.USDC, E1_TOKENS.USDT];

/** ASSUMPTION (not code-backed): a USD stable is $1 where a value needs it and no feed is read (pool threshold, USD sizes, Morpho repaid USD). Labeled on every row that uses it. */
export const USD_STABLE_USD = 1;

/** Symbols treated as USD stables for USD_STABLE_USD (a choice; the census STABLES set plus USDS/PYUSD/USDtb/RLUSD/AUSD/msUSD/eUSD/USDe excluded). */
export const USD_STABLE_SYMBOLS: readonly string[] = ['USDC', 'USDT', 'DAI', 'USDS', 'GHO', 'LUSD', 'FRAX', 'crvUSD', 'PYUSD', 'USDtb', 'RLUSD', 'AUSD', 'msUSD', 'eUSD'];

/**
 * Depth sizes in USD (task: "$10k…$50M"; the 1–2.5–5 steps are a choice). A size is converted to USDe-family token units at
 * USD_STABLE_USD per USDe, divided by the coin's ERC-4626 rate (sUSDe: convertToAssets, read per block).
 */
export const DEPTH_SIZES_USD: readonly number[] = [10_000, 25_000, 50_000, 100_000, 250_000, 500_000, 1_000_000, 2_500_000, 5_000_000, 10_000_000, 25_000_000, 50_000_000];

/** Depth grid (task): every minute for the window's first 3 h, then every 10 minutes, on the nominal start's clock; the block in force at each tick is the last block with ts ≤ tick. Plus the window's first and last block. */
export const DEPTH_GRID = { minuteStepS: 60, minuteSpanS: 3 * 3_600, coarseStepS: 600 } as const;

/** The size at which "deepest pool" is judged (a choice): the most USD out for a sale of this much USDe-equivalent at the window start. */
export const DEEPEST_POOL_SIZE_USD = 1_000_000;

/**
 * USD-yielding / USD-loop collateral (task: "flag USD-yielding collateral rows"; spec §8.1 (b) lists "sUSDe, USDe, PT-sUSDe,
 * PT-USDe, sUSDS"). Classes, by symbol (a choice beyond the spec's list, labeled): usde_family = Ethena USDe and its wrappers;
 * pt_usd = a Pendle PT of a USD asset; savings_usd = USD savings vaults. usd_yielding = any of the three.
 */
export const USD_CLASS_RULES: readonly { cls: 'usde_family' | 'pt_usd' | 'savings_usd' | 'stable'; re: RegExp }[] = [
  { cls: 'pt_usd', re: /^PT-.*(USD|usd)/ },
  { cls: 'usde_family', re: /^(s|e|p|t)?USDe$/i },
  { cls: 'savings_usd', re: /^(sUSDS|sDAI|scrvUSD|syrupUSDC|syrupUSDT|sUSDC|stUSDS|sfrxUSD|sUSDf)$/ },
  { cls: 'stable', re: new RegExp(`^(${['USDC', 'USDT', 'DAI', 'USDS', 'GHO', 'LUSD', 'FRAX', 'crvUSD', 'PYUSD', 'USDtb', 'RLUSD', 'EURC'].join('|')})$`) },
];

export type UsdClass = 'usde_family' | 'pt_usd' | 'savings_usd' | 'stable' | 'other';

export function usdClassOf(symbol: string): UsdClass {
  for (const r of USD_CLASS_RULES) if (r.re.test(symbol)) return r.cls;
  return 'other';
}

export function isUsdYielding(cls: UsdClass): boolean {
  return cls === 'usde_family' || cls === 'pt_usd' || cls === 'savings_usd';
}

/**
 * Morpho collateral prefilter (a choice, to bound the number of introspection reads): only collateral tokens whose symbol
 * matches this are walked down their PT → SY → yieldToken / ERC-4626 asset() chain; a market is USDe-family when that
 * chain reaches USDe (chain-backed). A token whose symbol does not match is classified 'other' without reads.
 */
export const MORPHO_USDE_PREFILTER = /usde|^PT-/i;

/** Morpho markets kept in morpho_markets besides every market with a Liquidate in the window: USDe-family markets with at least this much borrowed at the window start (loan-token units; a choice). */
export const MORPHO_MIN_BORROW_UNITS = 1_000;

/** Aave e-mode ids are uint8 (aave-v3-origin DataTypes.sol eModeCategory); every id 1…255 is read and empty ones dropped. */
export const AAVE_EMODE_MAX_ID = 255;

/** Census pricing constants (membrane-app@28c674d scripts/build-evidence.ts:67-82 STABLES, :115 WSTETH, :126-128 ETH_LIKE / BTC_LIKE, prices-1m.json meta.wstethWrapRate). Used only to recompute the census's own USD figures. */
export const CENSUS_RULES = {
  stables: ['USDC', 'USDT', 'USD₮0', 'USDT0', 'DAI', 'GHO', 'LUSD', 'USDS', 'sUSD', 'FRAX', 'USDC.e', 'crvUSD', 'MAI', 'USDbC'],
  ethLike: ['WETH', 'ETH', 'weETH', 'rETH', 'cbETH', 'ETHx', 'osETH'],
  btcLike: ['WBTC', 'BTC', 'cbBTC', 'tBTC', 'LBTC'],
  wsteth: ['wstETH'],
  wstethWrapRate: 1.215989,
  source: 'membrane-app@28c674d10b80f9e3350782fa013a44890a7184e1 scripts/build-evidence.ts',
} as const;

/** membrane-app census and kaskad paths, package-relative under .cache/ (scripts/fetch-sources.sh pins them). */
export const THIRD_PARTY = {
  census: ['membrane-app', 'public', 'data', 'oct10-2025', 'evidence.json'],
  prices: ['membrane-app', 'public', 'data', 'oct10-2025', 'prices-1m.json'],
  protocols: ['membrane-app', 'public', 'data', 'oct10-2025', 'protocols.json'],
  kaskadLiquidations: ['kaskad', 'scripts', 'data', 'oct10-liquidations.json'],
} as const;

/** Cross-check: values re-read on a second endpoint (task: ≥ 20) and the PRNG seed that picks them (fixed: re-runs pick the same). */
export const E1_CROSSCHECK = { sample: 40, seed: 0xe1c0de } as const;

/** Package-relative module paths written into provenance (`puller`). */
export const E1_PULLERS = {
  blocks: 'src/sources/pull/e1/blocks.ts',
  aave: 'src/sources/pull/e1/aaveE1.ts',
  feeds: 'src/sources/pull/e1/feeds.ts',
  morpho: 'src/sources/pull/e1/morphoE1.ts',
  curve: 'src/sources/pull/e1/curveE1.ts',
  rounds: 'src/sources/pull/e1/rounds.ts',
  census: 'src/sources/pull/e1/census.ts',
  crosscheck: 'src/sources/pull/e1/crosscheck.ts',
  run: 'src/sources/pull/run-e1.ts',
} as const;
