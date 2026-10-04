// Function selectors and event topics the E3 pull uses beyond src/sources/pull/selectors.ts, each with its canonical
// signature and the source that defines it. test/sources.pull.e3.test.ts recomputes every entry with keccak.ts.
// (Change request: move these into selectors.ts FN/EV so test/sources.abi.test.ts covers them.)
//
// AAVE = aave-dao/aave-v3-origin@8305565ae3:src/contracts (cloned 2026-10-04; the Core Pool at the E3 blocks reports
//        POOL_REVISION() = 10, read on chain)
// LZ   = LayerZero EndpointV2 / OFT interfaces; signatures confirmed by the topics in the exploit receipt (chain)
// CURVE = curvefi/stableswap-ng@911b5b45e4:contracts/main   SKY = sUSDS (ERC-4626 savings USDS; ssr()/chi() read on chain)

import type { SigEntry } from '../selectors.ts';

export const E3_FN = {
  // Aave v3 Pool (AAVE/interfaces/IPool.sol)
  getReservesList: { sig: 'getReservesList()', hash: '0xd1946dbc', source: 'AAVE/interfaces/IPool.sol:539' },
  getReserveNormalizedIncome: { sig: 'getReserveNormalizedIncome(address)', hash: '0xd15e0053', source: 'AAVE/interfaces/IPool.sol:487' },
  getUserAccountData: { sig: 'getUserAccountData(address)', hash: '0xbf92857c', source: 'AAVE/interfaces/IPool.sol:414' },
  getUserConfiguration: { sig: 'getUserConfiguration(address)', hash: '0x4417a583', source: 'AAVE/interfaces/IPool.sol:478' },
  getUserEMode: { sig: 'getUserEMode(address)', hash: '0xeddf1b79', source: 'AAVE/interfaces/IPool.sol:682' },
  getEModeCategoryLabel: { sig: 'getEModeCategoryLabel(uint8)', hash: '0x2083e183', source: 'AAVE/interfaces/IPool.sol:632' },
  getEModeCategoryCollateralConfig: { sig: 'getEModeCategoryCollateralConfig(uint8)', hash: '0xb286f467', source: 'AAVE/interfaces/IPool.sol:639' },
  getEModeCategoryCollateralBitmap: { sig: 'getEModeCategoryCollateralBitmap(uint8)', hash: '0xb0771dba', source: 'AAVE/interfaces/IPool.sol:648' },
  getEModeCategoryBorrowableBitmap: { sig: 'getEModeCategoryBorrowableBitmap(uint8)', hash: '0x903a2c71', source: 'AAVE/interfaces/IPool.sol:655' },
  getReserveAToken: { sig: 'getReserveAToken(address)', hash: '0xcff027d9', source: 'AAVE/interfaces/IPool.sol:815' },
  getReserveVariableDebtToken: { sig: 'getReserveVariableDebtToken(address)', hash: '0x365090a0', source: 'AAVE/interfaces/IPool.sol:822' },
  ADDRESSES_PROVIDER: { sig: 'ADDRESSES_PROVIDER()', hash: '0x0542975c', source: 'AAVE/interfaces/IPool.sol (PoolAddressesProvider getter)' },
  POOL_REVISION: { sig: 'POOL_REVISION()', hash: '0x0148170e', source: 'AAVE/instances/PoolInstance.sol:15' },
  // PoolAddressesProvider (AAVE/interfaces/IPoolAddressesProvider.sol)
  getPool: { sig: 'getPool()', hash: '0x026b1d5f', source: 'AAVE/interfaces/IPoolAddressesProvider.sol' },
  getPriceOracle: { sig: 'getPriceOracle()', hash: '0xfca513a8', source: 'AAVE/interfaces/IPoolAddressesProvider.sol' },
  getMarketId: { sig: 'getMarketId()', hash: '0x568ef470', source: 'AAVE/interfaces/IPoolAddressesProvider.sol' },
  getPoolConfigurator: { sig: 'getPoolConfigurator()', hash: '0x631adfca', source: 'AAVE/interfaces/IPoolAddressesProvider.sol' },
  CONFIGURATOR_REVISION: { sig: 'CONFIGURATOR_REVISION()', hash: '0x7af635a6', source: 'AAVE/instances/PoolConfiguratorInstance.sol:12' },
  // AaveOracle (AAVE/interfaces/IAaveOracle.sol, IPriceOracleGetter.sol)
  getAssetsPrices: { sig: 'getAssetsPrices(address[])', hash: '0x9d23d9f2', source: 'AAVE/interfaces/IAaveOracle.sol' },
  getAssetPrice: { sig: 'getAssetPrice(address)', hash: '0xb3596f07', source: 'AAVE/interfaces/IPriceOracleGetter.sol' },
  BASE_CURRENCY_UNIT: { sig: 'BASE_CURRENCY_UNIT()', hash: '0x8c89b64f', source: 'AAVE/interfaces/IPriceOracleGetter.sol' },
  // aToken / debt token identity (AAVE/interfaces/IAToken.sol, IVariableDebtToken via IInitializableDebtToken)
  UNDERLYING_ASSET_ADDRESS: { sig: 'UNDERLYING_ASSET_ADDRESS()', hash: '0xb16a19de', source: 'AAVE/interfaces/IAToken.sol' },
  // ERC-20 / ERC-4626
  symbol: { sig: 'symbol()', hash: '0x95d89b41', source: 'EIP-20' },
  asset: { sig: 'asset()', hash: '0x38d52e0f', source: 'EIP-4626' },
  // rsETH LayerZero OFT adapter (OFTAdapter: token(), endpoint())
  token: { sig: 'token()', hash: '0xfc0c546a', source: 'LZ OFTAdapter.token()' },
  endpoint: { sig: 'endpoint()', hash: '0x5e280f11', source: 'LZ OAppCore.endpoint()' },
  lzReceive: { sig: 'lzReceive((uint32,bytes32,uint64),address,bytes32,bytes,bytes)', hash: '0x0c0c389e', source: 'LZ EndpointV2.lzReceive (the exploit tx input selector)' },
  // sUSDS
  ssr: { sig: 'ssr()', hash: '0x03607ceb', source: 'SKY sUSDS savings rate (per-second, RAY)' },
  chi: { sig: 'chi()', hash: '0xc92aecc4', source: 'SKY sUSDS rate accumulator (RAY)' },
  // Curve StableSwap-NG
  coins: { sig: 'coins(uint256)', hash: '0xc6610657', source: 'CURVE/CurveStableSwapNG.vy coins' },
} as const satisfies Record<string, SigEntry>;

export const E3_EV = {
  aaveReserveDataUpdated: {
    sig: 'ReserveDataUpdated(address,uint256,uint256,uint256,uint256,uint256)',
    hash: '0x804c9b842b2748a22bb64b345453a3de7ca54a6ca45ce00d415894979e22897a', source: 'AAVE/interfaces/IPool.sol:147-154',
  },
  aaveRateDataUpdate: {
    sig: 'RateDataUpdate(address,uint256,uint256,uint256,uint256)',
    hash: '0x5d123bea2036a4052274206f59d99350b9741e17da56ffae335d809b25ee0942', source: 'AAVE/interfaces/IDefaultInterestRateStrategyV2.sol:56-62',
  },
  lzPacketDelivered: {
    sig: 'PacketDelivered((uint32,bytes32,uint64),address)',
    hash: '0x3cd5e48f9730b129dc7550f0fcea9c767b7be37837cd10e55eb35f734f4bca04', source: 'LZ ILayerZeroEndpointV2.PacketDelivered (exploit receipt)',
  },
  lzOFTReceived: {
    sig: 'OFTReceived(bytes32,uint32,address,uint256)',
    hash: '0xefed6d3500546b29533b128a29e3a94d70788727f0507505ac12eaf2e578fd9c', source: 'LZ IOFT.OFTReceived (exploit receipt)',
  },
} as const satisfies Record<string, SigEntry>;
