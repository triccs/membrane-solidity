// Function selectors and event topics the pullers use, hardcoded with their canonical signatures and the source line
// that defines each. test/sources.abi.test.ts recomputes every entry with keccak.ts and fails on any mismatch.
//
// AAVE = aave-dao/aave-v3-origin@8305565ae3:src/contracts   MORPHO = morpho-org/morpho-blue@8e26ca6a8d:src
// PENDLE = pendle-finance/pendle-core-v2-public@87685c89d0:contracts   CURVE = curvefi/stableswap-ng@911b5b45e4:contracts/main
// ETHENA = ethena-labs/bbp-public-assets@f3e56d5f06:contracts/contracts

export interface SigEntry { sig: string; hash: string; source: string }

export const FN = {
  // ERC-20 / ERC-4626 (EIP-20, EIP-4626)
  balanceOf: { sig: 'balanceOf(address)', hash: '0x70a08231', source: 'EIP-20' },
  totalSupply: { sig: 'totalSupply()', hash: '0x18160ddd', source: 'EIP-20' },
  decimals: { sig: 'decimals()', hash: '0x313ce567', source: 'EIP-20' },
  convertToAssets: { sig: 'convertToAssets(uint256)', hash: '0x07a2d13a', source: 'EIP-4626' },
  // Aave v3 Pool
  getReserveData: { sig: 'getReserveData(address)', hash: '0x35ea6a75', source: 'AAVE/interfaces/IPool.sol:508' },
  getVirtualUnderlyingBalance: { sig: 'getVirtualUnderlyingBalance(address)', hash: '0x6fb07f96', source: 'AAVE/interfaces/IPool.sol:515' },
  getReserveDeficit: { sig: 'getReserveDeficit(address)', hash: '0xc952485d', source: 'AAVE/interfaces/IPool.sol:808' },
  // Aave v3 DefaultReserveInterestRateStrategyV2
  getInterestRateDataBps: { sig: 'getInterestRateDataBps(address)', hash: '0xc79ce42e', source: 'AAVE/interfaces/IDefaultInterestRateStrategyV2.sol:104' },
  getInterestRateData: { sig: 'getInterestRateData(address)', hash: '0x131e889c', source: 'AAVE/interfaces/IDefaultInterestRateStrategyV2.sol:95' },
  // Morpho Blue (public mappings Morpho.sol:58,60,70)
  morphoMarket: { sig: 'market(bytes32)', hash: '0x5c60e39a', source: 'MORPHO/Morpho.sol:60; interfaces/IMorpho.sol:313' },
  morphoPosition: { sig: 'position(bytes32,address)', hash: '0x93c52062', source: 'MORPHO/Morpho.sol:58; interfaces/IMorpho.sol:303' },
  idToMarketParams: { sig: 'idToMarketParams(bytes32)', hash: '0x2c3c9157', source: 'MORPHO/Morpho.sol:70; interfaces/IMorpho.sol:328' },
  morphoLiquidate: { sig: 'liquidate((address,address,address,address,uint256),address,uint256,uint256,bytes)', hash: '0xd8eabcb8', source: 'MORPHO/Morpho.sol:347-353' },
  oraclePrice: { sig: 'price()', hash: '0xa035b1fe', source: 'MORPHO/interfaces/IOracle.sol:14' },
  // Pendle market V7 and SY
  pendleReadState: { sig: 'readState(address)', hash: '0x794052f3', source: 'PENDLE/core/Market/PendleMarketV7.sol:300' },
  pendleStorage: { sig: '_storage()', hash: '0xc3fb90d6', source: 'PENDLE/core/Market/PendleMarketV7.sol:30-39,60' },
  pendleObserve: { sig: 'observe(uint32[])', hash: '0x883bdbfd', source: 'PENDLE/core/Market/PendleMarketV7.sol:274' },
  pendleExpiry: { sig: 'expiry()', hash: '0xe184c9be', source: 'PENDLE/core/Market/PendleMarketV7.sol:54' },
  syExchangeRate: { sig: 'exchangeRate()', hash: '0x3ba0b9a9', source: 'PENDLE IStandardizedYield.exchangeRate' },
  // Curve StableSwap-NG
  curveGetDy: { sig: 'get_dy(int128,int128,uint256)', hash: '0x5e0d443f', source: 'CURVE/CurveStableSwapNG.vy:1702' },
  curvePriceOracle: { sig: 'price_oracle(uint256)', hash: '0x68727653', source: 'CURVE/CurveStableSwapNG.vy:1445' },
  curveGetBalances: { sig: 'get_balances()', hash: '0x14f05979', source: 'CURVE/CurveStableSwapNG.vy:1799' },
  // Ethena StakedUSDeV2
  cooldownDuration: { sig: 'cooldownDuration()', hash: '0x35269315', source: 'ETHENA/StakedUSDeV2.sol:26' },
} as const satisfies Record<string, SigEntry>;

export const EV = {
  // Aave v3 Pool (IPool.sol)
  aaveSupply: { sig: 'Supply(address,address,address,uint256,uint16)', hash: '0x2b627736bca15cd5381dcf80b0bf11fd197d01a037c52b927a881a10fb73ba61', source: 'AAVE/interfaces/IPool.sol:21-27' },
  aaveWithdraw: { sig: 'Withdraw(address,address,address,uint256)', hash: '0x3115d1449a7b732c986cba18244e897a450f61e1bb8d589cd2e69e6c8924f9f7', source: 'AAVE/interfaces/IPool.sol:36' },
  aaveBorrow: { sig: 'Borrow(address,address,address,uint256,uint8,uint256,uint16)', hash: '0xb3d084820fb1a9decffb176436bd02558d15fac9b0ddfed8c465bc7359d7dce0', source: 'AAVE/interfaces/IPool.sol:49-57 (InterestRateMode enum = uint8)' },
  aaveRepay: { sig: 'Repay(address,address,address,uint256,bool)', hash: '0xa534c8dbe71f871f9f3530e97a74601fea17b426cae02e1c5aee42c96c784051', source: 'AAVE/interfaces/IPool.sol:67-73' },
  aaveFlashLoan: { sig: 'FlashLoan(address,address,address,uint256,uint8,uint256,uint16)', hash: '0xefefaba5e921573100900a3ad9cf29f222d995fb3b6045797eaea7521bd8d6f0', source: 'AAVE/interfaces/IPool.sol:107-115' },
  aaveLiquidationCall: { sig: 'LiquidationCall(address,address,address,uint256,uint256,address,bool)', hash: '0xe413a321e8681d831f4dbccbca790d2952b56f977908e45be37335533e005286', source: 'AAVE/interfaces/IPool.sol:128-136' },
  // Morpho Blue (libraries/EventsLib.sol)
  morphoCreateMarket: { sig: 'CreateMarket(bytes32,(address,address,address,address,uint256))', hash: '0xac4b2400f169220b0c0afdde7a0b32e775ba727ea1cb30b35f935cdaab8683ac', source: 'MORPHO/libraries/EventsLib.sol:35' },
  morphoSupply: { sig: 'Supply(bytes32,address,address,uint256,uint256)', hash: '0xedf8870433c83823eb071d3df1caa8d008f12f6440918c20d75a3602cda30fe0', source: 'MORPHO/libraries/EventsLib.sol:44' },
  morphoWithdraw: { sig: 'Withdraw(bytes32,address,address,address,uint256,uint256)', hash: '0xa56fc0ad5702ec05ce63666221f796fb62437c32db1aa1aa075fc6484cf58fbf', source: 'MORPHO/libraries/EventsLib.sol:53-60' },
  morphoBorrow: { sig: 'Borrow(bytes32,address,address,address,uint256,uint256)', hash: '0x570954540bed6b1304a87dfe815a5eda4a648f7097a16240dcd85c9b5fd42a43', source: 'MORPHO/libraries/EventsLib.sol:69-76' },
  morphoRepay: { sig: 'Repay(bytes32,address,address,uint256,uint256)', hash: '0x52acb05cebbd3cd39715469f22afbf5a17496295ef3bc9bb5944056c63ccaa09', source: 'MORPHO/libraries/EventsLib.sol:84' },
  morphoSupplyCollateral: { sig: 'SupplyCollateral(bytes32,address,address,uint256)', hash: '0xa3b9472a1399e17e123f3c2e6586c23e504184d504de59cdaa2b375e880c6184', source: 'MORPHO/libraries/EventsLib.sol:91' },
  morphoWithdrawCollateral: { sig: 'WithdrawCollateral(bytes32,address,address,address,uint256)', hash: '0xe80ebd7cc9223d7382aab2e0d1d6155c65651f83d53c8b9b06901d167e321142', source: 'MORPHO/libraries/EventsLib.sol:99-101' },
  morphoLiquidate: { sig: 'Liquidate(bytes32,address,address,uint256,uint256,uint256,uint256,uint256)', hash: '0xa4946ede45d0c6f06a0f5ce92c9ad3b4751452d2fe0e25010783bcab57a67e41', source: 'MORPHO/libraries/EventsLib.sol:112-121' },
  // Pendle market (interfaces/IPMarket.sol)
  pendleSwap: { sig: 'Swap(address,address,int256,int256,uint256,uint256)', hash: '0x829000a5bc6a12d46e30cdcecd7c56b1efd88f6d7d059da6734a04f3764557c4', source: 'PENDLE/interfaces/IPMarket.sol:18-25' },
  pendleUpdateImpliedRate: { sig: 'UpdateImpliedRate(uint256,uint256)', hash: '0x5c0e21d57bb4cf91d8fe238d6f92e2685a695371b19209afcce6217b478f83e1', source: 'PENDLE/interfaces/IPMarket.sol:27' },
  // Ethena (interfaces/IStakedUSDeCooldown.sol:15)
  cooldownDurationUpdated: { sig: 'CooldownDurationUpdated(uint24,uint24)', hash: '0x180eacdf7dbaeecaa983d93173b4285db2f2c0de0044697e1f932bbbb73dcaa6', source: 'ETHENA/interfaces/IStakedUSDeCooldown.sol:15' },
  erc20Transfer: { sig: 'Transfer(address,address,uint256)', hash: '0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef', source: 'EIP-20' },
} as const satisfies Record<string, SigEntry>;
