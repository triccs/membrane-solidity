// E1 pull: the pure pieces (no network). Selectors recomputed, the USD classes, token-string decoding, the opcode walk that
// filters probes, the depth grid's in-force rule, feed typing and classification, the Morpho oracle classifier (MQ-7), the
// round-in-force rule (spec §7.2), the census pricing rule and comparisons, Curve sizing and the deterministic cross-check
// sample.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { encodeAbi } from '../src/sources/abi.ts';
import { selectorOf, topicOf } from '../src/sources/keccak.ts';
import { E1_EV, E1_FN } from '../src/sources/pull/e1/selectors.ts';
import { isUsdYielding, usdClassOf, USD_CLASS_RULES } from '../src/sources/pull/e1/config.ts';
import { bytes32Ascii, codeInfo, decodeTokenString, eip1167Implementation, probeFilter, unitsOf, type ProbeSpec } from '../src/sources/pull/e1/calls.ts';
import { blockAtOrBefore, depthGrid } from '../src/sources/pull/e1/blocks.ts';
import { classifyNode, feedLeaves, feedType, leafFollowsUsdeMarket, pricesSymbol, type FeedNode } from '../src/sources/pull/e1/feeds.ts';
import { classifyOracle, oraclePx, reachesUsde, type OracleStructure } from '../src/sources/pull/e1/morphoE1.ts';
import { aaveEmodeRows, extraConfigBits, liquidationRows, sameEMode, taskSelected, type AaveLiquidation, type EModeCategory, type LiquidationPreState } from '../src/sources/pull/e1/aaveE1.ts';
import { aggregatorsOf, roundInForce } from '../src/sources/pull/e1/rounds.ts';
import { censusDebtPrice, censusLeg, compareCensus, compareKaskad, compareSeries, minuteSeries, type CensusRow, type LiqForCompare, type RoundLog } from '../src/sources/pull/e1/census.ts';
import { sizeRaw } from '../src/sources/pull/e1/curveE1.ts';
import { prng, sampleCandidates, type CrossCandidate } from '../src/sources/pull/e1/crosscheck.ts';

test('e1 selectors and topics recompute from their signatures', () => {
  for (const [k, e] of Object.entries(E1_FN)) assert.equal(selectorOf(e.sig), e.hash, k);
  for (const [k, e] of Object.entries(E1_EV)) assert.equal(topicOf(e.sig), e.hash, k);
});

test('USD classes by symbol: USDe family, PTs of USD assets, savings vaults, stables, other', () => {
  assert.equal(usdClassOf('USDe'), 'usde_family');
  assert.equal(usdClassOf('sUSDe'), 'usde_family');
  assert.equal(usdClassOf('eUSDe'), 'usde_family');
  assert.equal(usdClassOf('PT-sUSDE-27NOV2025'), 'pt_usd');
  assert.equal(usdClassOf('PT-USDe-25SEP2025'), 'pt_usd');
  assert.equal(usdClassOf('sUSDS'), 'savings_usd');
  assert.equal(usdClassOf('USDC'), 'stable');
  assert.equal(usdClassOf('WETH'), 'other');
  assert.equal(usdClassOf('stkcvxcrvUSDETHCRV-morpho'), 'other');
  assert.ok(isUsdYielding('usde_family') && isUsdYielding('pt_usd') && isUsdYielding('savings_usd'));
  assert.ok(!isUsdYielding('stable') && !isUsdYielding('other'));
  assert.ok(USD_CLASS_RULES.length >= 4);
  assert.ok(taskSelected('USDe') && taskSelected('PT-sUSDE-27NOV2025') && taskSelected('USDT') && !taskSelected('WETH') && !taskSelected('PT-eUSDE-29MAY2025'));
});

test('token strings: ABI string, bytes32 (MKR-style) and junk', () => {
  assert.equal(decodeTokenString(encodeAbi(['string'], ['USDe'])), 'USDe');
  const mkr = '0x' + Buffer.from('MKR').toString('hex').padEnd(64, '0');
  assert.equal(decodeTokenString(mkr), 'MKR');
  assert.equal(bytes32Ascii('0x7355534465' + '0'.repeat(54)), 'sUSDe');
  assert.equal(bytes32Ascii('0x01' + '0'.repeat(62)), null);
  assert.equal(unitsOf(1_234_567n, 6), 1.234567);
  assert.equal(unitsOf(-5n * 10n ** 17n, 18), -0.5);
});

test('opcode walk: selectors from PUSH4/PUSH3, DELEGATECALL outside push data, EIP-1167', () => {
  // PUSH4 0x7284e416 (description), PUSH3 0x0011aa (selector 0x000011aa? no: PUSH3 → 0x00 + 3 bytes), 0xf4 inside PUSH1 data, STOP
  const code = '0x637284e416' + '620011aa' + '60f4' + '00';
  const i = codeInfo(code);
  assert.ok(i.selectors.has('0x7284e416'));
  assert.ok(i.selectors.has('0x000011aa'));
  assert.equal(i.delegatecall, false);
  assert.equal(codeInfo('0x6001f4').delegatecall, true);
  const impl = '0x' + 'ab'.repeat(20);
  assert.equal(eip1167Implementation(`0x363d3d373d3d3d363d73${'ab'.repeat(20)}5af43d82803e903d91602b57fd5bf3`), impl);
  assert.equal(eip1167Implementation('0x6001'), null);
  const specs: ProbeSpec[] = [{ key: 'd', sig: 'description()', returns: ['string'] }, { key: 'a', sig: 'aggregator()', returns: ['address'] }];
  const solc = '64736f6c63';
  assert.deepEqual(probeFilter('0x637284e416' + solc, specs).map((s) => s.key), ['d']); // Solidity, no delegatecall: only pushed selectors
  assert.deepEqual(probeFilter('0x6000' + solc, specs).map((s) => s.key), []); // Solidity, no probe selector: nothing to ask
  assert.deepEqual(probeFilter('0x637284e416', specs).map((s) => s.key), ['d', 'a']); // not Solidity (no metadata): everything
  assert.deepEqual(probeFilter('0x637284e416f4' + solc, specs).map((s) => s.key), ['d', 'a']); // delegates: everything
  assert.deepEqual(probeFilter('0x633659cfe6637284e416' + solc, specs).map((s) => s.key), ['d', 'a']); // upgradeTo: a proxy
  assert.deepEqual(probeFilter('0x', specs).map((s) => s.key), ['d', 'a']);
});

test('depth grid: first block, minute ticks in force (last ts ≤ tick), 10-minute ticks after 3 h, last block; missed slots', () => {
  const headers = new Map<number, { timestamp: number }>();
  const T = 1_000_000;
  for (let b = 100; b <= 2_000; b++) if (b !== 106) headers.set(b, { timestamp: T + 11 + 12 * (b - 100) }); // block 106 missed: absent
  headers.delete(106);
  const g = depthGrid(headers, { fromBlock: 100, toBlock: 2_000 }, T);
  assert.equal(g[0]!.block, 100);
  assert.equal(g[0]!.kind, 'start');
  assert.equal(g.at(-1)!.block, 2_000);
  const m1 = g.filter((x) => x.kind === '1m');
  // tick T + 60: last ts ≤ T + 60 is block 103 (ts T + 47); block 104 is T + 59 → 104
  assert.equal(m1[0]!.tick_ts, T + 60);
  assert.equal(m1[0]!.block, 104);
  assert.ok(m1.every((x) => x.ts <= x.tick_ts!));
  assert.ok(m1.every((x) => x.tick_ts! <= T + 3 * 3_600));
  const m10 = g.filter((x) => x.kind === '10m');
  assert.ok(m10.length > 0 && m10.every((x) => x.tick_ts! > T + 3 * 3_600 && (x.tick_ts! - T) % 600 === 0));
  assert.deepEqual([...new Set(g.map((x) => x.block))].length, g.length);
  assert.equal(blockAtOrBefore([{ block: 1, ts: 10 }, { block: 2, ts: 22 }], 21)!.block, 1);
  assert.equal(blockAtOrBefore([{ block: 1, ts: 10 }, { block: 2, ts: 22 }, { block: 3, ts: 34 }], 22)!.block, 2); // ts = tick is in force
  assert.equal(blockAtOrBefore([{ block: 1, ts: 10 }], 9), null);
});

const node = (address: string, x: Partial<FeedNode>): FeedNode => ({
  address, block: 1, code_bytes: 1, implementation: null, type: 'unknown', description: null, decimals: 8, latest_answer_raw: '1',
  pointers: {}, params: {}, prices_symbol: null, class: 'unknown', class_reason: '', ...x,
});

test('feed typing: CAPO, Pendle, RedStone, Chainlink, switch, constant; classes and what they price', () => {
  const a = (s: string): unknown[] => [s];
  assert.equal(feedType({ pendlePT: a('0x1'), discountRatePerYear: [1n] } as never), 'capo_pendle_linear');
  assert.equal(feedType({ ratioProvider: a('0x1'), baseToUsd: a('0x2') } as never), 'capo_ratio');
  assert.equal(feedType({ assetToUsd: a('0x1'), isCapped: [false] } as never), 'capo_stable');
  assert.equal(feedType({ pendleMarket: a('0x1'), twapDuration: [900n] } as never), 'pendle_twap');
  assert.equal(feedType({ linearPT: a('0x1'), baseDiscountPerYear: [1n] } as never), 'pendle_linear_discount');
  assert.equal(feedType({ redstoneFeedId: a('0x00') } as never), 'redstone');
  assert.equal(feedType({ aggregator: a('0x1') } as never), 'chainlink_proxy');
  assert.equal(feedType({ typeAndVersion: a('AccessControlledOCR2Aggregator 1.0.0') } as never), 'chainlink_aggregator');
  assert.equal(feedType({ feed1: a('0x1'), feed2: a('0x2'), activeOracle: a('0x1') } as never), 'feed_switch');
  assert.equal(feedType({ ghoPrice: [1n] } as never), 'constant');
  assert.equal(feedType({ rateOracle: a('0x1'), description: a('PT eUSDe 29MAY2025 PtToSyRate adapter') } as never), 'pendle_rate_adapter');
  assert.equal(feedType({} as never), 'unknown');
  assert.equal(classifyNode('chainlink_proxy', 'USDe / USD', null).cls, 'market');
  assert.equal(classifyNode('chainlink_proxy', 'wstETH / stETH Exchange Rate', null).cls, 'fundamental');
  assert.equal(classifyNode('redstone', null, 'sUSDe').cls, 'market');
  assert.equal(classifyNode('redstone', null, 'sUSDe_FUNDAMENTAL').cls, 'fundamental');
  assert.equal(classifyNode('pendle_linear_discount', null, null).cls, 'fixed');
  assert.equal(classifyNode('unknown', 'Dummy feed with 12 decimals', null).cls, 'fixed');
  assert.equal(classifyNode('unknown', 'wstETH/stETH exchange rate', null).cls, 'fundamental');
  assert.equal(classifyNode('unknown', 'xCVX/USD price oracle', null).cls, 'unknown');
  assert.equal(pricesSymbol('chainlink_proxy', 'USDT / USD', null), 'USDT');
  assert.equal(pricesSymbol('redstone', null, 'sUSDe_FUNDAMENTAL'), 'sUSDe');
  assert.equal(pricesSymbol('pendle_twap', null, null), 'PT');
});

test('feed leaves: a CAPO ratio adapter is USDT/USD × a rate (no USDe market price); a switch answers from its active feed', () => {
  const nodes = new Map<string, FeedNode>([
    ['0xs', node('0xs', { type: 'capo_ratio', class: 'composite', pointers: { base_to_usd: '0xu', ratio_provider: '0xsusde' } })],
    ['0xu', node('0xu', { type: 'capo_stable', class: 'composite', pointers: { asset_to_usd: '0xp' } })],
    ['0xp', node('0xp', { type: 'chainlink_proxy', class: 'market', description: 'USDT / USD', prices_symbol: 'USDT', pointers: { aggregator: '0xa' } })],
    ['0xw', node('0xw', { type: 'feed_switch', class: 'composite', pointers: { active: '0xt', feed_1: '0xt', feed_2: '0xl' } })],
    ['0xt', node('0xt', { type: 'pendle_twap', class: 'market', prices_symbol: 'PT' })],
    ['0xl', node('0xl', { type: 'pendle_linear_discount', class: 'fixed', prices_symbol: 'PT' })],
  ]);
  const leaves = feedLeaves(nodes, '0xs');
  assert.deepEqual(leaves.map((l) => [l.class, l.prices_symbol]), [['market', 'USDT'], ['fundamental', null]]);
  assert.ok(!leaves.some(leafFollowsUsdeMarket));
  const sw = feedLeaves(nodes, '0xw');
  assert.deepEqual(sw.map((l) => l.address), ['0xt']);
  assert.ok(sw.every(leafFollowsUsdeMarket));
  assert.ok(leafFollowsUsdeMarket({ address: '0x', type: 'redstone', class: 'market', prices_symbol: 'sUSDe', description: null, role: 'r' }));
  assert.ok(!leafFollowsUsdeMarket({ address: '0x', type: 'redstone', class: 'fundamental', prices_symbol: 'sUSDe', description: null, role: 'r' }));
});

const oracle = (address: string, x: Partial<OracleStructure>): OracleStructure => ({
  address, block: 1, type: 'morpho_chainlink_v2', baseVault: null, baseVaultSample: null, quoteVault: null, quoteVaultSample: null, baseFeeds: [],
  quoteFeeds: [], scaleFactor: 1n, priceRaw: 1n, primary: null, backup: null, current: null, deviationThreshold: null, ...x,
});

test('MQ-7 classifier: market-price vs fixed/fundamental collateral legs, wrappers, constants, unknown leaves', () => {
  const feeds = new Map<string, FeedNode>([
    ['0xrs', node('0xrs', { type: 'redstone', class: 'market', prices_symbol: 'sUSDe', description: 'RedStone Price Feed for sUSDe' })],
    ['0xusdt', node('0xusdt', { type: 'chainlink_proxy', class: 'market', prices_symbol: 'USDT', description: 'USDT / USD' })],
    ['0xtwap', node('0xtwap', { type: 'pendle_twap', class: 'market', prices_symbol: 'PT' })],
    ['0xlin', node('0xlin', { type: 'pendle_linear_discount', class: 'fixed', prices_symbol: 'PT' })],
    ['0xunk', node('0xunk', { type: 'unknown', class: 'unknown' })],
  ]);
  const structs = new Map<string, OracleStructure>([
    ['0xo1', oracle('0xo1', { baseFeeds: ['0xrs'], quoteFeeds: ['0xusdt'] })],
    ['0xo2', oracle('0xo2', { baseVault: '0xsusde' })],
    ['0xo3', oracle('0xo3', {})],
    ['0xo4', oracle('0xo4', { baseFeeds: ['0xusdt'] })],
    ['0xo5', oracle('0xo5', { baseFeeds: ['0xlin'] })],
    ['0xo6', oracle('0xo6', { baseFeeds: ['0xunk'] })],
    ['0xm', oracle('0xm', { type: 'meta_primary_backup', primary: '0xo7', backup: '0xo5', current: '0xo7' })],
    ['0xo7', oracle('0xo7', { baseFeeds: ['0xtwap'] })],
    ['0xx', oracle('0xx', { type: 'unknown' })],
  ]);
  const v = new Map([['0xsusde', 'sUSDe']]);
  const cls = (o: string) => classifyOracle(o, structs, feeds, v).cls;
  assert.equal(cls('0xo1'), 'market_price');
  assert.equal(cls('0xo2'), 'fixed_or_fundamental');
  assert.equal(cls('0xo3'), 'fixed_or_fundamental');
  assert.equal(cls('0xo4'), 'fixed_or_fundamental'); // USDT/USD standing in for the collateral is not a USDe market price
  assert.equal(cls('0xo5'), 'fixed_or_fundamental');
  assert.equal(cls('0xo6'), 'unknown');
  assert.equal(cls('0xm'), 'market_price');
  assert.match(classifyOracle('0xm', structs, feeds, v).reason, /backup 0xo5 → fixed_or_fundamental/);
  assert.equal(classifyOracle('0xm', structs, feeds, v).via, '0xo7');
  assert.equal(cls('0xx'), 'unknown');
  assert.equal(cls('0xnone'), 'unknown');
  assert.equal(oraclePx(12n * 10n ** 23n, 6, 18), 1.2);
  assert.equal(oraclePx(10n ** 36n, 18, 18), 1);
  assert.ok(reachesUsde([{ address: '0xs', via: 'self' }, { address: '0x4c9edd5852cd905f086c759e8383e09bff1e68b3', via: 'erc4626_asset' }]));
  assert.ok(!reachesUsde([{ address: '0xs', via: 'self' }]));
});

test('Aave: extra configuration bits, e-mode rows and change detection, liquidation rows (intra-block sequence, prior seized)', () => {
  const data = (1n << 61n) | (1n << 62n) | (12_345n << 212n);
  assert.deepEqual(extraConfigBits(data), { borrowableInIsolation: true, siloedBorrowing: true, debtCeiling: 12_345n });
  const em: EModeCategory = { id: 2, label: 'sUSDe Stablecoins', ltvBps: 9000, ltBps: 9200, bonusBps: 10400, collateralBitmap: 0b11n, borrowableBitmap: 0b100n };
  assert.ok(sameEMode(em, { ...em }));
  assert.ok(!sameEMode(em, { ...em, ltBps: 9300 }));
  const rows = aaveEmodeRows({ block: 1, endBlock: 2, start: [em], end: [{ ...em, ltBps: 9300 }], symbolById: new Map([[0, 'USDe'], [1, 'sUSDe'], [2, 'USDC']]) });
  assert.deepEqual([rows[0]!.collateral_symbols, rows[0]!.borrowable_symbols, rows[0]!.usde_family_collateral, rows[0]!.changed_in_window], [['USDe', 'sUSDe'], ['USDC'], true, true]);
  const liq = (b: number, li: number, user: string, seized: bigint): AaveLiquidation => ({
    block: b, txIndex: 1, logIndex: li, txHash: '0xt', user, liquidator: '0xliq', collateral: '0xc', debt: '0xd', debtToCover: 2_000_000_000n, liquidatedCollateral: seized, receiveAToken: false,
  });
  const pre: LiquidationPreState = {
    account: { totalCollateralBase: 10_000n * 10n ** 8n, totalDebtBase: 8_500n * 10n ** 8n, availableBorrowsBase: 0n, ltBps: 8300n, ltvBps: 8050n, healthFactor: 976n * 10n ** 15n },
    collateralATokenRaw: 3n * 10n ** 18n, debtVTokenRaw: 8_500_000_000n, eMode: 0, collPricePre: 4_000n * 10n ** 8n, debtPricePre: 10n ** 8n, collPricePost: null, debtPricePost: null,
  };
  const tokens = new Map([['0xc', { address: '0xc', symbol: 'sUSDe', decimals: 18 }], ['0xd', { address: '0xd', symbol: 'USDC', decimals: 6 }]]);
  const r = liquidationRows({
    liqs: [liq(10, 5, '0xu1', 10n ** 18n), liq(10, 7, '0xu3', 5n), liq(10, 9, '0xu1', 2n * 10n ** 18n), liq(11, 1, '0xu2', 1n)], pre: [pre, pre, pre, pre],
    ts: new Map([[10, 100], [11, 112]]), tokens, ev1: { fromBlock: 10, toBlock: 10 }, hash: (a) => `h(${a})`, baseCurrencyUnit: 10n ** 8n,
  });
  assert.deepEqual(r.map((x) => x.intra_block_seq), [0, 0, 1, 0]);
  assert.deepEqual(r.map((x) => x.prior_same_block_seized_raw), [0n, 0n, 10n ** 18n, 0n]);
  assert.deepEqual(r.map((x) => x.in_ev1_window), [true, true, true, false]);
  assert.equal(r[0]!.user_hash, 'h(0xu1)');
  assert.equal(r[0]!.usd_yielding_collateral, true);
  assert.equal(r[0]!.repaid_usd_oracle_pre, 2_000);
  assert.equal(r[0]!.pre_health_factor, 0.976);
  assert.equal(r[0]!.pre_total_debt_base, 8_500);
});

test('round in force (spec §7.2): block < N, or block = N with a lower log index; the seed otherwise', () => {
  const rs = [{ block: 10, logIndex: 3, v: 'a' }, { block: 12, logIndex: 5, v: 'b' }, { block: 12, logIndex: 9, v: 'c' }];
  const seed = { block: 1, logIndex: -1, v: 's' };
  assert.equal(roundInForce(rs, seed, 10, 3)!.v, 's');
  assert.equal(roundInForce(rs, seed, 10, 4)!.v, 'a');
  assert.equal(roundInForce(rs, seed, 12, 0)!.v, 'a');
  assert.equal(roundInForce(rs, seed, 12, 6)!.v, 'b');
  assert.equal(roundInForce(rs, seed, 13, 0)!.v, 'c');
  assert.equal(roundInForce(rs, null, 5, 0), null);
  const nodes = new Map<string, FeedNode>([
    ['0xp1', node('0xp1', { type: 'chainlink_proxy', pointers: { aggregator: '0xagg' }, description: 'ETH / USD' })],
    ['0xp2', node('0xp2', { type: 'chainlink_proxy', pointers: { aggregator: '0xagg' }, description: 'ETH / USD' })],
    ['0xagg', node('0xagg', { type: 'chainlink_aggregator', description: 'ETH / USD', decimals: 8 })],
  ]);
  assert.deepEqual(aggregatorsOf(nodes), [{ address: '0xagg', description: 'ETH / USD', decimals: 8, proxies: ['0xp1', '0xp2'] }]);
  const noDec = new Map<string, FeedNode>([['0xp', node('0xp', { type: 'chainlink_proxy', pointers: { aggregator: '0xa' }, decimals: null })]]);
  assert.throws(() => aggregatorsOf(noDec), /never guessed/);
});

const log = (label: string, answers: [number, number, number][], seed: number): RoundLog => ({
  aggregator: label, label, rounds: answers.map(([block, logIndex, answer]) => ({ block, logIndex, answer, ts: 1_000 + 12 * block })),
  seed: { block: 0, logIndex: -1, answer: seed, ts: 900 },
});

test('census rule: legs, the debt price in force, the per-account comparison and its notes', () => {
  assert.equal(censusLeg('USDC'), 'stable');
  assert.equal(censusLeg('weETH'), 'eth');
  assert.equal(censusLeg('cbBTC'), 'btc');
  assert.equal(censusLeg('wstETH'), 'wsteth');
  assert.equal(censusLeg('EURC'), null);
  const eth = log('eth', [[10, 2, 3_900]], 4_000);
  const btc = log('btc', [], 100_000);
  assert.equal(censusDebtPrice('WETH', 10, 1, eth, btc), 4_000);
  assert.equal(censusDebtPrice('WETH', 10, 3, eth, btc), 3_900);
  assert.ok(Math.abs(censusDebtPrice('wstETH', 11, 0, eth, btc)! - 3_900 * 1.215989) < 1e-9);
  assert.equal(censusDebtPrice('EURC', 11, 0, eth, btc), null);
  const base = { txHash: '0xt', ts: 0, liquidator: '0xl', collateral: '0xc', debt: '0xd', debtToCoverRaw: 0n, liquidatedCollateralRaw: 0n, repaidUsdOraclePre: null, repaidUsdOraclePost: null, intraBlockSeq: 0 };
  const liqs: LiqForCompare[] = [
    { ...base, block: 10, logIndex: 1, ts: 10, user: '0xu1', collSymbol: 'WETH', debtSymbol: 'USDC', debtToCover: 2_000, preColl: 10_000, preDebt: 8_500, preHf: 0.976 },
    { ...base, block: 10, logIndex: 5, ts: 10, user: '0xu1', collSymbol: 'WETH', debtSymbol: 'WETH', debtToCover: 0.5, preColl: 10_000, preDebt: 8_500, preHf: 0.976, intraBlockSeq: 1 },
    { ...base, block: 11, logIndex: 1, ts: 11, user: '0xu2', collSymbol: 'WETH', debtSymbol: 'EURC', debtToCover: 10, preColl: 100, preDebt: 80, preHf: 0.99 },
    { ...base, block: 12, logIndex: 1, ts: 12, user: '0xu3', collSymbol: 'WETH', debtSymbol: 'USDC', debtToCover: 10, preColl: 100, preDebt: 99, preHf: 0.99 },
    { ...base, block: 13, logIndex: 1, ts: 13, user: '0xu4', collSymbol: 'WETH', debtSymbol: 'USDC', debtToCover: 100, preColl: 100, preDebt: 80, preHf: 0.9 },
  ];
  const census: CensusRow[] = [
    { chain: 'mainnet', user: '0xU1', events: 2, block: 10, t0Ts: 0, debtUsd: 8_500, aaveClosedUsd: 2_000 + 0.5 * 3_900, excluded: false, collSymbol: 'WETH', debtSymbol: 'USDC', liqLine: 0.8, healthFactor: 0.976 },
    { chain: 'mainnet', user: '0xu4', events: 1, block: 13, t0Ts: 0, debtUsd: 80, aaveClosedUsd: 80, excluded: false, collSymbol: 'WETH', debtSymbol: 'USDC', liqLine: 0.72, healthFactor: 0.9 },
    { chain: 'arbitrum', user: '0xu9', events: 1, block: 1, t0Ts: 0, debtUsd: 1, aaveClosedUsd: 1, excluded: false, collSymbol: 'WETH', debtSymbol: 'USDC', liqLine: 0.8, healthFactor: 0.9 },
  ];
  const r = compareCensus({ census, liqs, logs: [{ label: 'later_round', eth: log('e2', [[10, 0, 3_000]], 4_000), btc }, { label: 'this_round', eth, btc }], hash: (a) => `h:${a}` });
  assert.equal(r.summary.round_log_used, 'this_round');
  assert.deepEqual(r.summary.usd_match_by_round_log, { later_round: 1, this_round: 2 }); // u4 (capped at debtUsd) matches under both
  assert.equal(r.rows.find((x) => x.user_hash === 'h:0xu4')!.rebuilt_aave_closed_usd, 80);
  const u1 = r.rows.find((x) => x.user_hash === 'h:0xu1')!;
  assert.deepEqual([u1.in_census, u1.events_match, u1.usd_match, u1.first_block_match, u1.chain_events_census_filter], [true, true, true, true, 2]);
  const u2 = r.rows.find((x) => x.user_hash === 'h:0xu2')!;
  assert.match(String(u2.note), /debt leg is unpriced by the census rule \(EURC/);
  const u3 = r.rows.find((x) => x.user_hash === 'h:0xu3')!;
  assert.match(String(u3.note), /inverted LT 0\.9801 outside/);
  assert.equal(r.summary.census_mainnet_rows, 2);
  assert.equal(r.summary.chain_events_dropped_by_census_rule, 1);
});

test('kaskad join on (tx, log index) and the cent tolerance; minute series and series comparison', () => {
  const l: LiqForCompare = {
    block: 5, logIndex: 7, txHash: '0xaa', ts: 0, user: '0xu', liquidator: '0xl', collateral: '0xc', debt: '0xd', collSymbol: 'WETH', debtSymbol: 'USDC',
    debtToCover: 100, debtToCoverRaw: 100_000_000n, liquidatedCollateralRaw: 5n, preColl: 1, preDebt: 1, preHf: 1, intraBlockSeq: 0, repaidUsdOraclePre: 99.97, repaidUsdOraclePost: 99.981,
  };
  const k = compareKaskad([
    { block: 5, tx: '0xAA', logIndex: 7, user: '0xU', collateralAsset: '0xC', debtAsset: '0xD', debtToCover: '100000000', collateralSeized: '5', debtUsd: 99.98, collateralUsd: 0, liquidator: '0xL' },
    { block: 6, tx: '0xbb', logIndex: 1, user: '0xz', collateralAsset: '0xc', debtAsset: '0xd', debtToCover: '1', collateralSeized: '1', debtUsd: 1, collateralUsd: 0, liquidator: '0xl' },
  ], [l]);
  assert.equal(k.summary.found, 1);
  assert.equal(k.summary.all_fields_equal, 1);
  assert.equal(k.summary.usd_within_cent_post, 1);
  assert.equal(k.summary.usd_within_cent_pre, 0);
  assert.equal(k.summary.chain_rows_not_in_kaskad, 0);
  const s = minuteSeries({ aggregator: 'a', label: 'a', rounds: [{ block: 2, logIndex: 0, answer: 2, ts: 1_065 }], seed: { block: 1, logIndex: -1, answer: 1, ts: 900 } }, 1_000, 60, 3);
  assert.deepEqual(s, [1, 1, 2]);
  assert.deepEqual(compareSeries([1, 1.004, null, 3], [1, 1, 2, 3.1], 0.005), { points: 3, equal: 2, maxAbsDiff: 0.10000000000000009 });
});

test('Curve sizes: USD → USDe units, divided by an ERC-4626 rate', () => {
  assert.equal(sizeRaw(10_000, 18, null), 10_000n * 10n ** 18n);
  assert.equal(sizeRaw(1_200, 18, 12n * 10n ** 17n), 1_000n * 10n ** 18n);
  assert.equal(sizeRaw(50_000_000, 6, null), 50_000_000_000_000n);
});

test('cross-check sample: deterministic, stratified by kind', () => {
  const r1 = prng(1);
  const r2 = prng(1);
  assert.equal(r1(), r2());
  const cands: CrossCandidate[] = [];
  for (const kind of ['a', 'b', 'c']) for (let i = 0; i < 10; i++) cands.push({ kind, table: 't', block: i, to: '0x', sig: 'f()', args: [], returns: ['uint256'], field: 'x', valueIndex: 0, written: BigInt(i) });
  const s1 = sampleCandidates(cands, 6, 7);
  const s2 = sampleCandidates(cands, 6, 7);
  assert.deepEqual(s1, s2);
  assert.deepEqual(s1.map((c) => c.kind), ['a', 'b', 'c', 'a', 'b', 'c']);
  assert.equal(sampleCandidates(cands, 100, 7).length, 30);
});
