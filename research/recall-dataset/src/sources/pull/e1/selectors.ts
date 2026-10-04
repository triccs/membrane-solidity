// Function selectors and event topics the E1 pull adds to src/sources/pull/selectors.ts (FN / EV), with their canonical
// signatures and where each is defined. test/sources.pull.e1.test.ts recomputes every entry with keccak.ts. Request: move
// these into selectors.ts (FN / EV) so test/sources.abi.test.ts covers them.
//
// Sources are interface names; none is pinned to a commit here, so every read's answer is checked on chain (identity
// reads, descriptions, decimals) before use:
//   AAVE  = aave-dao/aave-v3-origin src/contracts (IPool, IPoolAddressesProvider, IAaveOracle)
//   CAPO  = bgd-labs/aave-capo src/contracts (PriceCapAdapterBase, PriceCapAdapterStable, PendlePriceCapAdapter,
//           CLSynchronicityPriceAdapterPegToBase)
//   CL    = smartcontractkit/chainlink AggregatorV2V3Interface, EACAggregatorProxy, OCR2Aggregator (AnswerUpdated)
//   MORPHO_ORACLE = morpho-org/morpho-blue-oracles src/morpho-chainlink/MorphoChainlinkOracleV2.sol
//   META  = a primary/backup "deviation timelock" Morpho oracle wrapper; names resolved from its implementation's
//           selectors with the openchain.xyz signature database (2026-10-04), not from a pinned repo
//   PENDLE = pendle-finance/pendle-core-v2-public (PendleChainlinkOracle, PendleSparkLinearDiscountOracle, IPPrincipalToken,
//            IStandardizedYield, IPMarket.readTokens)
//   REDSTONE = redstone-finance/redstone-oracles-monorepo PriceFeedBase.getDataFeedId
//   CURVE_MR = curvefi/metaregistry MetaRegistry.vy; CURVE = curvefi/stableswap-ng CurveStableSwapNG.vy

import type { SigEntry } from '../selectors.ts';

export const E1_FN = {
  symbol: { sig: 'symbol()', hash: '0x95d89b41', source: 'EIP-20 (optional)' },
  name: { sig: 'name()', hash: '0x06fdde03', source: 'EIP-20 (optional)' },
  asset: { sig: 'asset()', hash: '0x38d52e0f', source: 'EIP-4626' },
  // Aave
  getReservesList: { sig: 'getReservesList()', hash: '0xd1946dbc', source: 'AAVE IPool' },
  addressesProvider: { sig: 'ADDRESSES_PROVIDER()', hash: '0x0542975c', source: 'AAVE IPool' },
  getPriceOracle: { sig: 'getPriceOracle()', hash: '0xfca513a8', source: 'AAVE IPoolAddressesProvider' },
  getPoolDataProvider: { sig: 'getPoolDataProvider()', hash: '0xe860accb', source: 'AAVE IPoolAddressesProvider' },
  getMarketId: { sig: 'getMarketId()', hash: '0x568ef470', source: 'AAVE IPoolAddressesProvider' },
  getSourceOfAsset: { sig: 'getSourceOfAsset(address)', hash: '0x92bf2be0', source: 'AAVE IAaveOracle' },
  getAssetPrice: { sig: 'getAssetPrice(address)', hash: '0xb3596f07', source: 'AAVE IPriceOracleGetter' },
  baseCurrencyUnit: { sig: 'BASE_CURRENCY_UNIT()', hash: '0x8c89b64f', source: 'AAVE IPriceOracleGetter' },
  eModeCollateralConfig: { sig: 'getEModeCategoryCollateralConfig(uint8)', hash: '0xb286f467', source: 'AAVE IPool (v3.2+)' },
  eModeLabel: { sig: 'getEModeCategoryLabel(uint8)', hash: '0x2083e183', source: 'AAVE IPool (v3.2+)' },
  eModeCollateralBitmap: { sig: 'getEModeCategoryCollateralBitmap(uint8)', hash: '0xb0771dba', source: 'AAVE IPool (v3.2+)' },
  eModeBorrowableBitmap: { sig: 'getEModeCategoryBorrowableBitmap(uint8)', hash: '0x903a2c71', source: 'AAVE IPool (v3.2+)' },
  getUserAccountData: { sig: 'getUserAccountData(address)', hash: '0xbf92857c', source: 'AAVE IPool' },
  getUserEMode: { sig: 'getUserEMode(address)', hash: '0xeddf1b79', source: 'AAVE IPool' },
  // Chainlink
  description: { sig: 'description()', hash: '0x7284e416', source: 'CL AggregatorV3Interface' },
  latestAnswer: { sig: 'latestAnswer()', hash: '0x50d25bcd', source: 'CL AggregatorInterface' },
  latestRoundData: { sig: 'latestRoundData()', hash: '0xfeaf968c', source: 'CL AggregatorV3Interface' },
  aggregator: { sig: 'aggregator()', hash: '0x245a7bfc', source: 'CL EACAggregatorProxy' },
  typeAndVersion: { sig: 'typeAndVersion()', hash: '0x181f5a77', source: 'CL TypeAndVersionInterface' },
  // CAPO adapters
  assetToUsdAggregator: { sig: 'ASSET_TO_USD_AGGREGATOR()', hash: '0x4ebdc284', source: 'CAPO PriceCapAdapterStable, PendlePriceCapAdapter' },
  baseToUsdAggregator: { sig: 'BASE_TO_USD_AGGREGATOR()', hash: '0xd221087c', source: 'CAPO PriceCapAdapterBase' },
  ratioProvider: { sig: 'RATIO_PROVIDER()', hash: '0xdc4a4be8', source: 'CAPO PriceCapAdapterBase' },
  getRatio: { sig: 'getRatio()', hash: '0xec1ebd7a', source: 'CAPO PriceCapAdapterBase' },
  isCapped: { sig: 'isCapped()', hash: '0x671528d4', source: 'CAPO IPriceCapAdapter' },
  getPriceCap: { sig: 'getPriceCap()', hash: '0x4c7afe60', source: 'CAPO PriceCapAdapterStable' },
  pendlePrincipalToken: { sig: 'PENDLE_PRINCIPAL_TOKEN()', hash: '0xdf904837', source: 'CAPO PendlePriceCapAdapter' },
  capoMaturity: { sig: 'MATURITY()', hash: '0x8e12c0cd', source: 'CAPO PendlePriceCapAdapter' },
  discountRatePerYear: { sig: 'discountRatePerYear()', hash: '0xc1cd409d', source: 'CAPO PendlePriceCapAdapter' },
  maxDiscountRatePerYear: { sig: 'MAX_DISCOUNT_RATE_PER_YEAR()', hash: '0x5c504540', source: 'CAPO PendlePriceCapAdapter' },
  getCurrentDiscount: { sig: 'getCurrentDiscount()', hash: '0xf0eb737a', source: 'CAPO PendlePriceCapAdapter' },
  pegToBase: { sig: 'PEG_TO_BASE()', hash: '0xde4aedab', source: 'CAPO CLSynchronicityPriceAdapterPegToBase' },
  assetToPeg: { sig: 'ASSET_TO_PEG()', hash: '0x910bb70c', source: 'CAPO CLSynchronicityPriceAdapterPegToBase' },
  // Morpho oracle
  baseVault: { sig: 'BASE_VAULT()', hash: '0xeaa2d7b4', source: 'MORPHO_ORACLE MorphoChainlinkOracleV2' },
  baseVaultSample: { sig: 'BASE_VAULT_CONVERSION_SAMPLE()', hash: '0x054f7ac0', source: 'MORPHO_ORACLE MorphoChainlinkOracleV2' },
  quoteVault: { sig: 'QUOTE_VAULT()', hash: '0x2e6f20a6', source: 'MORPHO_ORACLE MorphoChainlinkOracleV2' },
  quoteVaultSample: { sig: 'QUOTE_VAULT_CONVERSION_SAMPLE()', hash: '0x461739d2', source: 'MORPHO_ORACLE MorphoChainlinkOracleV2' },
  baseFeed1: { sig: 'BASE_FEED_1()', hash: '0xf50a4718', source: 'MORPHO_ORACLE MorphoChainlinkOracleV2' },
  baseFeed2: { sig: 'BASE_FEED_2()', hash: '0xdc53858c', source: 'MORPHO_ORACLE MorphoChainlinkOracleV2' },
  quoteFeed1: { sig: 'QUOTE_FEED_1()', hash: '0x56095e11', source: 'MORPHO_ORACLE MorphoChainlinkOracleV2' },
  quoteFeed2: { sig: 'QUOTE_FEED_2()', hash: '0xacfbd39e', source: 'MORPHO_ORACLE MorphoChainlinkOracleV2' },
  scaleFactor: { sig: 'SCALE_FACTOR()', hash: '0xce4b5bbe', source: 'MORPHO_ORACLE MorphoChainlinkOracleV2' },
  primaryOracle: { sig: 'primaryOracle()', hash: '0xbd8f238e', source: 'META' },
  backupOracle: { sig: 'backupOracle()', hash: '0x836efd31', source: 'META' },
  currentOracle: { sig: 'currentOracle()', hash: '0x2289445e', source: 'META' },
  deviationThreshold: { sig: 'deviationThreshold()', hash: '0xd94ad837', source: 'META' },
  // Pendle and RedStone feeds
  pendleMarket: { sig: 'market()', hash: '0x80f55605', source: 'PENDLE PendleChainlinkOracle' },
  twapDuration: { sig: 'twapDuration()', hash: '0x26d89545', source: 'PENDLE PendleChainlinkOracle' },
  linearPT: { sig: 'PT()', hash: '0xd94073d4', source: 'PENDLE PendleSparkLinearDiscountOracle' },
  baseDiscountPerYear: { sig: 'baseDiscountPerYear()', hash: '0x598e5451', source: 'PENDLE PendleSparkLinearDiscountOracle' },
  linearMaturity: { sig: 'maturity()', hash: '0x204f83f9', source: 'PENDLE PendleSparkLinearDiscountOracle' },
  ptSY: { sig: 'SY()', hash: '0xafd27bf5', source: 'PENDLE IPPrincipalToken' },
  ptExpiry: { sig: 'expiry()', hash: '0xe184c9be', source: 'PENDLE IPPrincipalToken' },
  syYieldToken: { sig: 'yieldToken()', hash: '0x76d5de85', source: 'PENDLE IStandardizedYield' },
  syAssetInfo: { sig: 'assetInfo()', hash: '0xa40bee50', source: 'PENDLE IStandardizedYield (assetType, assetAddress, assetDecimals)' },
  marketReadTokens: { sig: 'readTokens()', hash: '0x2c8ce6bc', source: 'PENDLE IPMarket' },
  redstoneFeedId: { sig: 'getDataFeedId()', hash: '0xc8337760', source: 'REDSTONE PriceFeedBase' },
  // two-feed switch ("Ojo PT Feed"), Pendle rate adapter, constant feeds: names from the openchain.xyz signature database
  feed1: { sig: 'FEED_1()', hash: '0xd84bd024', source: 'two-feed switch (openchain.xyz name)' },
  feed2: { sig: 'FEED_2()', hash: '0x41299f94', source: 'two-feed switch (openchain.xyz name)' },
  activeOracle: { sig: 'getActiveOracle()', hash: '0x72b14462', source: 'two-feed switch (openchain.xyz name)' },
  rateOracle: { sig: 'oracle()', hash: '0x7dc0d1d0', source: 'Pendle PtToSyRate adapter (openchain.xyz name)' },
  ghoPrice: { sig: 'GHO_PRICE()', hash: '0xabe30b30', source: 'aave-dao GhoOracle (constant)' },
  // Curve
  mrFindPools: { sig: 'find_pools_for_coins(address,address)', hash: '0xa064072b', source: 'CURVE_MR MetaRegistry.vy' },
  mrGetCoins: { sig: 'get_coins(address)', hash: '0x9ac90d3d', source: 'CURVE_MR MetaRegistry.vy' },
  mrGetBalances: { sig: 'get_balances(address)', hash: '0x92e3cc2d', source: 'CURVE_MR MetaRegistry.vy' },
  mrGetDecimals: { sig: 'get_decimals(address)', hash: '0x52b51555', source: 'CURVE_MR MetaRegistry.vy' },
  mrGetPoolName: { sig: 'get_pool_name(address)', hash: '0x5c911741', source: 'CURVE_MR MetaRegistry.vy' },
  mrPoolCount: { sig: 'pool_count()', hash: '0x956aae3a', source: 'CURVE_MR MetaRegistry.vy' },
  curveCoins: { sig: 'coins(uint256)', hash: '0xc6610657', source: 'CURVE CurveStableSwapNG.vy:162' },
  curveNCoins: { sig: 'N_COINS()', hash: '0x29357750', source: 'CURVE CurveStableSwapNG.vy:157' },
  curveGetP: { sig: 'get_p(uint256)', hash: '0xec023862', source: 'CURVE CurveStableSwapNG.vy:1427' },
  curveStoredRates: { sig: 'stored_rates()', hash: '0xfd0684b1', source: 'CURVE CurveStableSwapNG.vy:1805' },
} as const satisfies Record<string, SigEntry>;

export const E1_EV = {
  curveTokenExchange: {
    sig: 'TokenExchange(address,int128,uint256,int128,uint256)', hash: '0x8b3e96f2b889fa771c53c981b40daf005f63f637f1869f707052d15a3dd97140',
    source: 'CURVE CurveStableSwapNG.vy TokenExchange (buyer indexed, sold_id, tokens_sold, bought_id, tokens_bought)',
  },
  answerUpdated: {
    sig: 'AnswerUpdated(int256,uint256,uint256)', hash: '0x0559884fd3a460db3073b7fc896cc77986f16e378210ded43186175bf646fc5f',
    source: 'CL AggregatorInterface (current indexed, roundId indexed, updatedAt)',
  },
} as const satisfies Record<string, SigEntry>;
