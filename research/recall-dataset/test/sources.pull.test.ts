// Mocked pulls: every puller runs against an in-process JSON-RPC endpoint (src/sources/rpcMock.ts) whose answers are
// ABI-encoded here. Each test checks the calldata the puller sent (selector + args) and the rows it emits.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRpcClient } from '../src/sources/rpc.ts';
import { createMockRpc, filterLogs, type MockLog } from '../src/sources/rpcMock.ts';
import { decodeAbi, encodeAbi, toTopic } from '../src/sources/abi.ts';
import { EV, FN } from '../src/sources/pull/selectors.ts';
import { decodeReserveConfig, pullAaveFlows, pullAaveReserveState, pullAaveVenueStateSeries, RESERVE_DATA_LEGACY } from '../src/sources/pull/aave.ts';
import {
  buildMorphoPositions, e4MorphoBuildOptions, findMorphoMarketCreation, marketId, morphoVenueStateRow, pullMorphoLiquidations,
  pullMorphoMarket, pullMorphoVenueStateSeries, toAssetsUp,
} from '../src/sources/pull/morpho.ts';
import { ptPriceFromLnRate, pullPendleImpliedRateHistory, pullPendleMarketState, pullPendleSwaps, MARKET_STATE_TUPLE } from '../src/sources/pull/pendle.ts';
import { pullCurveDepth } from '../src/sources/pull/curve.ts';
import { pullSusdeCooldown, pullSusdeCooldownHistory } from '../src/sources/pull/susde.ts';
import { E4_ADDRESSES, E4_MARKET_PARAMS, E4_PT_EXPIRY_TS, TOKENS, aaveVenueId, morphoVenueId } from '../src/sources/events.ts';

const lc = (a: string) => a.toLowerCase();
const addr = (n: number) => '0x' + n.toString(16).padStart(40, '0');
const tsOf = (b: number) => 1_700_000_000 + 12 * b;
const sel = (data: string) => data.slice(0, 10);
const args = (types: string[], data: string) => decodeAbi(types, '0x' + data.slice(10));

// ---------------------------------------------------------------------------------------------------------------
// Aave
// ---------------------------------------------------------------------------------------------------------------

const POOL = lc('0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2');
const USDC = lc(TOKENS.USDC);
const ATOKEN = addr(0xa1);
const VDEBT = addr(0xb2);
const STRAT = addr(0xc3);

function config(o: { ltv: number; lt: number; bonus: number; dec: number; active: boolean; frozen: boolean; paused: boolean; borrowCap: number; supplyCap: number }): bigint {
  let x = BigInt(o.ltv) | (BigInt(o.lt) << 16n) | (BigInt(o.bonus) << 32n) | (BigInt(o.dec) << 48n);
  if (o.active) x |= 1n << 56n;
  if (o.frozen) x |= 1n << 57n;
  if (o.paused) x |= 1n << 60n;
  x |= BigInt(o.borrowCap) << 80n;
  x |= BigInt(o.supplyCap) << 116n;
  return x;
}

function aaveChain(perBlock: (b: number) => { vub: bigint; debt: bigint; supply: bigint }, logs: MockLog[] = []) {
  const cfg = config({ ltv: 7500, lt: 7800, bonus: 10450, dec: 6, active: true, frozen: false, paused: false, borrowCap: 1_000, supplyCap: 0 });
  return createMockRpc({
    blockTimestamp: tsOf,
    logs: (f) => filterLogs(logs, f),
    call: (to, data, block) => {
      const b = block === 'latest' ? 0 : block;
      const s = perBlock(b);
      const S = sel(data);
      if (to === POOL && S === FN.getReserveData.hash) {
        assert.deepEqual(args(['address'], data), [USDC]);
        return encodeAbi([RESERVE_DATA_LEGACY], [[[cfg], 10n ** 27n, 124n * 10n ** 24n, 10n ** 27n, 138n * 10n ** 24n, 0n, BigInt(tsOf(b)), 3n, ATOKEN, addr(0), VDEBT, STRAT, 0n, 0n, 0n]]);
      }
      if (to === POOL && S === FN.getVirtualUnderlyingBalance.hash) return encodeAbi(['uint128'], [s.vub]);
      if (to === POOL && S === FN.getReserveDeficit.hash) return { error: { code: 3, message: 'execution reverted' } };
      if (to === ATOKEN && S === FN.totalSupply.hash) return encodeAbi(['uint256'], [s.supply]);
      if (to === VDEBT && S === FN.totalSupply.hash) return encodeAbi(['uint256'], [s.debt]);
      if (to === USDC && S === FN.balanceOf.hash) {
        assert.deepEqual(args(['address'], data), [ATOKEN]);
        return encodeAbi(['uint256'], [s.vub + 100_000n * 10n ** 6n]);
      }
      if (to === STRAT && S === FN.getInterestRateDataBps.hash) return encodeAbi(['(uint16,uint32,uint32,uint32)'], [[9000n, 0n, 550n, 3500n]]);
      return { error: { code: -32000, message: `unexpected call ${to} ${S}` } };
    },
  });
}

test('aave: reserve config bit layout (ReserveConfiguration.sol masks)', () => {
  const c = decodeReserveConfig(config({ ltv: 7500, lt: 7800, bonus: 10450, dec: 6, active: true, frozen: true, paused: false, borrowCap: 123, supplyCap: 456 }));
  assert.deepEqual([c.ltvBps, c.liquidationThresholdBps, c.liquidationBonusBps, c.decimals, c.active, c.frozen, c.paused, c.borrowCap, c.supplyCap],
    [7500, 7800, 10450, 6, true, true, false, 123, 456]);
});

test('aave: pullAaveReserveState emits a venue_state row from mocked reads; reverted getReserveDeficit → null', async () => {
  const m = aaveChain(() => ({ vub: 3_000_000n * 10n ** 6n, debt: 97_000_000n * 10n ** 6n, supply: 100_000_000n * 10n ** 6n }));
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const venue = aaveVenueId(1, USDC);
  const snap = await pullAaveReserveState(c, { venueId: venue, pool: POOL, asset: USDC }, 24_909_750);
  const r = snap.row;
  assert.equal(r.venue_id, venue);
  assert.equal(r.block, 24_909_750);
  assert.equal(r.ts, tsOf(24_909_750));
  assert.equal(r.supply, 100_000_000);
  assert.equal(r.borrow, 97_000_000);
  assert.equal(r.available_liq, 3_000_000);
  assert.equal(r.underlying_balance, 3_100_000);
  assert.equal(r.deficit, null);
  assert.equal(r.utilization, 0.97);
  assert.equal(r.supply_rate, 0.124);
  assert.equal(r.borrow_rate, 0.138);
  assert.equal(r.optimal_usage_ratio, 0.9);
  assert.equal(r.paused, false);
  assert.equal(r.frozen, false);
  assert.equal(r.supply_cap, null); // 0 = no cap
  assert.equal(r.borrow_cap, 1_000);
  assert.equal(r.proxy, 'none');
  assert.ok(snap.supplyCapUnlimited && !snap.borrowCapUnlimited);
  assert.ok(snap.labels.some((l) => l.includes('STABLE_ASSET_USD')));
  const selectors = m.requests.filter((q) => q.method === 'eth_call').map((q) => sel((q.params[0] as { data: string }).data));
  assert.deepEqual(new Set(selectors), new Set([FN.getReserveData.hash, FN.getVirtualUnderlyingBalance.hash, FN.getReserveDeficit.hash,
    FN.totalSupply.hash, FN.balanceOf.hash, FN.getInterestRateDataBps.hash]));
  assert.ok(m.requests.filter((q) => q.method === 'eth_call').every((q) => q.params[1] === '0x' + (24_909_750).toString(16)));
});

function aaveLogs(): MockLog[] {
  const t = (x: string | bigint) => toTopic(x);
  const user = addr(0x111);
  return [
    { address: POOL, blockNumber: 103, logIndex: 1, transactionIndex: 4, topics: [EV.aaveSupply.hash, t(USDC), t(user), t(0n)], data: encodeAbi(['address', 'uint256'], [user, 5_000_000n]) },
    { address: POOL, blockNumber: 103, logIndex: 2, transactionIndex: 9, topics: [EV.aaveWithdraw.hash, t(USDC), t(user), t(user)], data: encodeAbi(['uint256'], [2_000_000n]) },
    { address: POOL, blockNumber: 107, logIndex: 0, transactionIndex: 1, topics: [EV.aaveBorrow.hash, t(USDC), t(user), t(0n)], data: encodeAbi(['address', 'uint256', 'uint8', 'uint256'], [user, 1_000_000n, 2n, 0n]) },
    { address: POOL, blockNumber: 107, logIndex: 3, transactionIndex: 2, topics: [EV.aaveRepay.hash, t(USDC), t(user), t(user)], data: encodeAbi(['uint256', 'bool'], [400_000n, true]) },
    { address: POOL, blockNumber: 108, logIndex: 0, transactionIndex: 0, topics: [EV.aaveLiquidationCall.hash, t(TOKENS.WETH), t(USDC), t(user)], data: encodeAbi(['uint256', 'uint256', 'address', 'bool'], [700_000n, 10n ** 17n, addr(0x222), false]) },
    { address: POOL, blockNumber: 109, logIndex: 0, transactionIndex: 0, topics: [EV.aaveFlashLoan.hash, t(addr(0x333)), t(USDC), t(0n)], data: encodeAbi(['address', 'uint256', 'uint8', 'uint256'], [addr(0x333), 9_000_000n, 0n, 4_500n]) },
    // a different reserve: must be filtered out
    { address: POOL, blockNumber: 105, logIndex: 0, transactionIndex: 0, topics: [EV.aaveSupply.hash, t(TOKENS.USDT), t(user), t(0n)], data: encodeAbi(['address', 'uint256'], [user, 1n]) },
  ];
}

test('aave: flow logs are decoded with signs and filtered to the reserve', async () => {
  const m = aaveChain(() => ({ vub: 1n, debt: 1n, supply: 1n }), aaveLogs());
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const flows = await pullAaveFlows(c, POOL, USDC, 100, 110);
  assert.deepEqual(flows.map((f) => [f.kind, f.block, f.amountRaw]), [
    ['supply', 103, 5_000_000n], ['withdraw', 103, -2_000_000n], ['borrow', 107, -1_000_000n], ['repay', 107, 400_000n],
    ['liquidation_debt', 108, 700_000n], ['flash_loan', 109, 9_000_000n],
  ]);
  assert.equal(flows.find((f) => f.kind === 'repay')!.useATokens, true);
  // topic filters sent: reserve topic in position 1 for the four core events, position 2 for LiquidationCall debt side
  const filters = m.requests.filter((q) => q.method === 'eth_getLogs').map((q) => (q.params[0] as { topics: unknown[] }).topics);
  assert.ok(filters.some((t) => Array.isArray(t[0]) && (t[0] as string[]).length === 4 && t[1] === toTopic(USDC)));
  assert.ok(filters.some((t) => t[0] === EV.aaveLiquidationCall.hash && t[1] === null && t[2] === toTopic(USDC)));
});

test('aave: event-driven venue_state series = start, every flow block, end (spec §7.2)', async () => {
  const m = aaveChain((b) => ({ vub: BigInt(b) * 10n ** 6n, debt: 10n ** 12n, supply: 2n * 10n ** 12n }), aaveLogs());
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const { rows, flows } = await pullAaveVenueStateSeries(c, { venueId: 'v', pool: POOL, asset: USDC }, 100, 110);
  assert.deepEqual(rows.map((r) => r.block), [100, 103, 107, 108, 109, 110]);
  assert.deepEqual(rows.map((r) => r.available_liq), [100, 103, 107, 108, 109, 110]);
  assert.equal(rows.find((r) => r.block === 103)!.tx_index_range, '4-9');
  assert.equal(rows.find((r) => r.block === 100)!.tx_index_range, null);
  assert.equal(flows.length, 6);
});

// ---------------------------------------------------------------------------------------------------------------
// Morpho
// ---------------------------------------------------------------------------------------------------------------

const MORPHO = lc(E4_ADDRESSES.morphoBlue);
const ORACLE = lc(E4_ADDRESSES.oracle);
const ID = E4_ADDRESSES.marketUsdc;
const U1 = addr(0x1001);
const U2 = addr(0x1002);
const U3 = addr(0x1003);
const PX = 970_990_973_037_376_100_000_000_000_000_000_000n; // 0.97099097…e36

function morphoChain() {
  const positions: Record<string, [bigint, bigint, bigint]> = {
    [U1]: [0n, 200_000n * 10n ** 12n, 230_000n * 10n ** 6n], // 200k debt (shares at 1e6/asset), 230k PT
    [U2]: [0n, 1_000n * 10n ** 12n, 2_000n * 10n ** 6n],
    [U3]: [0n, 0n, 5_000n * 10n ** 6n],
  };
  const tba = 201_000n * 10n ** 6n;
  const tbs = 201_000n * 10n ** 12n;
  const logs: MockLog[] = [
    { address: MORPHO, blockNumber: 10, logIndex: 0, topics: [EV.morphoCreateMarket.hash, ID], data: encodeAbi(['(address,address,address,address,uint256)'], [[lc(TOKENS.USDC), lc(E4_ADDRESSES.pt), ORACLE, lc(E4_ADDRESSES.irm), 915n * 10n ** 15n]]) },
    { address: MORPHO, blockNumber: 20, logIndex: 0, topics: [EV.morphoSupplyCollateral.hash, ID, toTopic(U1), toTopic(U1)], data: encodeAbi(['uint256'], [1n]) },
    { address: MORPHO, blockNumber: 21, logIndex: 0, topics: [EV.morphoBorrow.hash, ID, toTopic(U1), toTopic(U1)], data: encodeAbi(['address', 'uint256', 'uint256'], [U1, 1n, 1n]) },
    { address: MORPHO, blockNumber: 30, logIndex: 0, topics: [EV.morphoBorrow.hash, ID, toTopic(U1), toTopic(U1)], data: encodeAbi(['address', 'uint256', 'uint256'], [U1, 1n, 1n]) },
    { address: MORPHO, blockNumber: 40, logIndex: 0, topics: [EV.morphoSupplyCollateral.hash, ID, toTopic(addr(9)), toTopic(U2)], data: encodeAbi(['uint256'], [1n]) },
    { address: MORPHO, blockNumber: 41, logIndex: 0, topics: [EV.morphoBorrow.hash, ID, toTopic(U2), toTopic(U2)], data: encodeAbi(['address', 'uint256', 'uint256'], [addr(9), 1n, 1n]) },
    { address: MORPHO, blockNumber: 50, logIndex: 0, topics: [EV.morphoSupplyCollateral.hash, ID, toTopic(U3), toTopic(U3)], data: encodeAbi(['uint256'], [1n]) },
    // another market: ignored
    { address: MORPHO, blockNumber: 55, logIndex: 0, topics: [EV.morphoBorrow.hash, E4_ADDRESSES.marketUsdt, toTopic(addr(7)), toTopic(addr(7))], data: encodeAbi(['address', 'uint256', 'uint256'], [addr(7), 1n, 1n]) },
    { address: MORPHO, blockNumber: 120, logIndex: 4, topics: [EV.morphoLiquidate.hash, ID, toTopic(addr(0x51)), toTopic(U1)], data: encodeAbi(['uint256', 'uint256', 'uint256', 'uint256', 'uint256'], [150_000n * 10n ** 6n, 150_000n * 10n ** 12n, 158_000n * 10n ** 6n, 0n, 0n]) },
  ];
  const m = createMockRpc({
    blockTimestamp: tsOf,
    logs: (f) => filterLogs(logs, f),
    call: (to, data) => {
      const S = sel(data);
      if (to === MORPHO && S === FN.morphoMarket.hash) {
        assert.deepEqual(args(['bytes32'], data), [ID]);
        return encodeAbi(['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'], [300_000n * 10n ** 6n, 300_000n * 10n ** 12n, tba, tbs, 1n, 0n]);
      }
      if (to === MORPHO && S === FN.morphoPosition.hash) {
        const [id, u] = args(['bytes32', 'address'], data) as [string, string];
        assert.equal(id, ID);
        return encodeAbi(['uint256', 'uint128', 'uint128'], positions[u] ?? [0n, 0n, 0n]);
      }
      if (to === ORACLE && S === FN.oraclePrice.hash) return encodeAbi(['uint256'], [PX]);
      return { error: { code: -32000, message: `unexpected ${to} ${S}` } };
    },
  });
  return { m, tba, tbs };
}

test('morpho: market(id) → venue_state with available = supply − borrow and utilization', async () => {
  const { m } = morphoChain();
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const mk = await pullMorphoMarket(c, MORPHO, ID, 100);
  const row = morphoVenueStateRow(mk, { venueId: morphoVenueId(1, ID), block: 100, ts: tsOf(100), loanDecimals: 6 });
  assert.equal(row.supply, 300_000);
  assert.equal(row.borrow, 201_000);
  assert.equal(row.available_liq, 99_000);
  assert.equal(row.utilization, 0.67);
  const series = await pullMorphoVenueStateSeries(c, { morpho: MORPHO, id: ID, venueId: 'v', loanDecimals: 6 }, [102, 100, 102]);
  assert.deepEqual(series.map((r) => [r.block, r.ts]), [[100, tsOf(100)], [102, tsOf(102)]]);
});

test('morpho: E4 chain build — users from SupplyCollateral/Borrow logs, positions at the block, LTV via the oracle', async () => {
  const { m } = morphoChain();
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  assert.equal(await findMorphoMarketCreation(c, MORPHO, ID, 0, 1000), 10);
  const b = await buildMorphoPositions(c, {
    morpho: MORPHO, params: E4_MARKET_PARAMS.usdc, loanDecimals: 6, collateralDecimals: 6, fromBlock: 10, block: 100,
    eventId: 'EV-4', chainId: 1, venueId: morphoVenueId(1, ID), collateralSymbol: 'PT-reUSD-10DEC2026', debtSymbol: 'USDC',
    env: { RCD_SALT: 'test-salt' },
  });
  assert.equal(b.items.length, 2); // U3 has collateral only
  assert.equal(b.hashSalt, 'env');
  assert.ok(b.sharesComplete);
  const r1 = b.items.find((x) => x.row.size_usd > 100_000)!.row;
  const debt = Number(toAssetsUp(200_000n * 10n ** 12n, 201_000n * 10n ** 6n, 201_000n * 10n ** 12n)) / 1e6;
  assert.equal(r1.size_usd, debt);
  const coll = Number((230_000n * 10n ** 6n * PX) / 10n ** 36n) / 1e6;
  assert.ok(Math.abs(r1.ltv - debt / coll) < 1e-12);
  assert.equal(r1.lltv_or_lt, 0.915);
  assert.equal(r1.open_ts, tsOf(21)); // first Borrow, not the later one at block 30
  assert.equal(r1.close_ts, null);
  assert.equal(r1.cluster_id, 'unclustered');
  assert.match(r1.wallet_hash, /^[0-9a-f]{64}$/);
  assert.ok(!JSON.stringify(b.items).includes(U1.slice(2)), 'raw address must not appear in rows');
  // the build used the market id derived from params
  assert.equal(marketId(E4_MARKET_PARAMS.usdc), ID);
  const posCalls = m.requests.filter((q) => q.method === 'eth_call' && sel((q.params[0] as { data: string }).data) === FN.morphoPosition.hash);
  assert.equal(posCalls.length, 3);
  // the E4 wiring reads at t0 with the E4 market's params and venue id
  const o = e4MorphoBuildOptions('usdc', 10);
  assert.equal(o.block, 25_829_822);
  assert.equal(marketId(o.params), ID);
  assert.equal(o.venueId, morphoVenueId(1, ID));
  assert.equal(o.debtSymbol, 'USDC');
  const b2 = await buildMorphoPositions(c, { ...o, block: 100, env: {} });
  assert.equal(b2.items.length, 2);
  assert.equal(b2.items[0]!.row.collateral, 'PT-reUSD-10DEC2026');
  assert.equal(b2.hashSalt, 'dev');
});

test('morpho: Liquidate logs → per-user repaid / seized / bad debt', async () => {
  const { m } = morphoChain();
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const ls = await pullMorphoLiquidations(c, MORPHO, [ID, E4_ADDRESSES.marketUsdt], 100, 200, { loanDecimals: 6, collateralDecimals: 6 });
  assert.equal(ls.length, 1);
  const l = ls[0]!;
  assert.equal(l.borrower, U1);
  assert.equal(l.marketId, ID);
  assert.equal(l.repaidUsd, 150_000);
  assert.equal(l.seizedUnits, 158_000);
  assert.equal(l.badDebtUsd, 0);
  assert.equal(l.ts, tsOf(120));
});

// ---------------------------------------------------------------------------------------------------------------
// Pendle
// ---------------------------------------------------------------------------------------------------------------

test('pendle: readState / _storage / observe → ln implied rate, PT spot and TWAP', async () => {
  const MARKET = lc(E4_ADDRESSES.pendleMarket);
  const SY = lc(E4_ADDRESSES.sy);
  const ln = BigInt(Math.round(Math.log1p(0.10582876043473588) * 1e18));
  const lnTwap = BigInt(Math.round(Math.log1p(0.12) * 1e18));
  const block = 25_829_822;
  const now = 1_787_632_115;
  const m = createMockRpc({
    blockTimestamp: () => now,
    call: (to, data) => {
      const S = sel(data);
      if (to === MARKET && S === FN.pendleReadState.hash) {
        assert.deepEqual(args(['address'], data), [lc(E4_ADDRESSES.pendleRouter)]);
        return encodeAbi([MARKET_STATE_TUPLE], [[9_000_000n * 10n ** 6n, 4_000_000n * 10n ** 18n, 10n ** 24n, addr(0xee), 10n ** 19n, BigInt(E4_PT_EXPIRY_TS), 10n ** 15n, 80n, ln]]);
      }
      if (to === MARKET && S === FN.pendleStorage.hash) return encodeAbi(['int128', 'int128', 'uint96', 'uint16', 'uint16', 'uint16'], [9_000_000n * 10n ** 6n, 4_000_000n * 10n ** 18n, ln, 5n, 100n, 100n]);
      if (to === MARKET && S === FN.pendleObserve.hash) {
        assert.deepEqual(args(['uint32[]'], data), [[900n, 0n]]);
        return encodeAbi(['uint216[]'], [[10n ** 24n, 10n ** 24n + lnTwap * 900n]]);
      }
      if (to === SY && S === FN.syExchangeRate.hash) return encodeAbi(['uint256'], [1_096_798_580_680_906_000n]);
      return { error: { code: -32000, message: 'unexpected' } };
    },
  });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const s = await pullPendleMarketState(c, { market: MARKET, router: lc(E4_ADDRESSES.pendleRouter), venueId: 'pendle', sy: SY, twapS: 900 }, block);
  assert.equal(s.state.expiry, BigInt(E4_PT_EXPIRY_TS));
  assert.equal(s.storage.observationCardinality, 100);
  assert.equal(s.lnRateTwap, lnTwap);
  assert.ok(Math.abs(s.row.ln_implied_rate! - Math.log1p(0.10582876043473588)) < 1e-15);
  // Wamia's t0 PT spot 0.9709909730373762 (timeseries.json t0) from the same ln rate and timestamp
  assert.ok(Math.abs(s.ptSpotAsset - 0.9709909730373762) < 1e-12, String(s.ptSpotAsset));
  assert.ok(Math.abs(s.ptTwapAsset! - ptPriceFromLnRate(lnTwap, now, E4_PT_EXPIRY_TS)) < 1e-15);
  assert.equal(s.row.mid_px_usd, s.ptSpotAsset);
  assert.equal(s.syExchangeRate, 1_096_798_580_680_906_000n);
});

test('pendle: UpdateImpliedRate and Swap logs', async () => {
  const MARKET = lc(E4_ADDRESSES.pendleMarket);
  const logs: MockLog[] = [
    { address: MARKET, blockNumber: 5, logIndex: 0, topics: [EV.pendleUpdateImpliedRate.hash, toTopic(1000n)], data: encodeAbi(['uint256'], [100_544_000_000_000_000n]) },
    { address: MARKET, blockNumber: 6, logIndex: 1, topics: [EV.pendleSwap.hash, toTopic(addr(1)), toTopic(addr(2))], data: encodeAbi(['int256', 'int256', 'uint256', 'uint256'], [-5n, 4n, 1n, 0n]) },
  ];
  const m = createMockRpc({ logs: (f) => filterLogs(logs, f) });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const u = await pullPendleImpliedRateHistory(c, MARKET, 0, 10);
  assert.equal(u.length, 1);
  assert.equal(u[0]!.ts, 1000);
  assert.ok(Math.abs(u[0]!.impliedYield - Math.expm1(0.100544)) < 1e-12);
  const s = await pullPendleSwaps(c, MARKET, 0, 10);
  assert.deepEqual([s[0]!.netPtOut, s[0]!.netSyOut], [-5n, 4n]);
});

// ---------------------------------------------------------------------------------------------------------------
// Curve
// ---------------------------------------------------------------------------------------------------------------

test('curve: depth at 10/50/200 bps on a pool whose average fill falls linearly with size', async () => {
  const POOLC = lc(E4_ADDRESSES.curveReUsdUsdc);
  // dy = dx·(1 − dx/1e8) in token units (6 dp in and out) → slippage = dx / 1e8
  const m = createMockRpc({
    blockTimestamp: tsOf,
    call: (to, data) => {
      assert.equal(to, POOLC);
      assert.equal(sel(data), FN.curveGetDy.hash);
      const [i, j, dx] = args(['int128', 'int128', 'uint256'], data) as bigint[];
      assert.deepEqual([i, j], [0n, 1n]);
      const dy = dx! - (dx! * dx!) / (10n ** 8n * 10n ** 6n);
      return encodeAbi(['uint256'], [dy < 0n ? 0n : dy]);
    },
  });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const r = await pullCurveDepth(c, { pool: POOLC, i: 0, j: 1, decimalsIn: 6, decimalsOut: 6, venueId: 'curve', refineSteps: 30 }, 100);
  const rel = (a: number, b: number) => Math.abs(a - b) / b;
  assert.ok(rel(r.depthUnits['10']!, 100_000) < 1e-3, String(r.depthUnits['10']));
  assert.ok(rel(r.depthUnits['50']!, 500_000) < 1e-3, String(r.depthUnits['50']));
  assert.ok(rel(r.depthUnits['200']!, 2_000_000) < 1e-3, String(r.depthUnits['200']));
  assert.deepEqual(Object.keys(r.row.depth_curve!), ['10', '50', '200']);
  assert.ok(Math.abs(r.row.mid_px_usd! - 1) < 1e-6);
  assert.equal(r.row.nav_px_usd, null);
  // NAV reference below the mid: depth shrinks to 0 when even the smallest size is under par by more than s
  const nav = await pullCurveDepth(c, { pool: POOLC, i: 0, j: 1, decimalsIn: 6, decimalsOut: 6, venueId: 'curve', slippageRef: 'nav', navOutPerIn: 1.01 }, 100);
  assert.equal(nav.depthUnits['10'], 0);
  assert.equal(nav.row.nav_px_usd, 1.01);
});

// ---------------------------------------------------------------------------------------------------------------
// sUSDe
// ---------------------------------------------------------------------------------------------------------------

test('susde: cooldownDuration and NAV at a block; CooldownDurationUpdated history', async () => {
  const S = lc(TOKENS.sUSDe);
  const logs: MockLog[] = [{ address: S, blockNumber: 7, logIndex: 0, topics: [EV.cooldownDurationUpdated.hash], data: encodeAbi(['uint24', 'uint24'], [604_800n, 86_400n]) }];
  const m = createMockRpc({
    blockTimestamp: tsOf,
    logs: (f) => filterLogs(logs, f),
    call: (to, data) => {
      assert.equal(to, S);
      if (sel(data) === FN.cooldownDuration.hash) return encodeAbi(['uint24'], [86_400n]);
      if (sel(data) === FN.convertToAssets.hash) { assert.deepEqual(args(['uint256'], data), [10n ** 18n]); return encodeAbi(['uint256'], [12n * 10n ** 17n]); }
      return { error: { code: -32000, message: 'unexpected' } };
    },
  });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const r = await pullSusdeCooldown(c, { susde: S, venueId: 'susde' }, 25_829_822);
  assert.equal(r.row.cooldown_s, 86_400);
  assert.equal(r.row.nav_px_usd, 1.2);
  assert.ok(r.labels.some((l) => l.includes('USDE_USD')));
  const h = await pullSusdeCooldownHistory(c, S, 0, 10);
  assert.deepEqual(h, [{ block: 7, previousS: 604_800, newS: 86_400 }]);
});

// ---------------------------------------------------------------------------------------------------------------
// Membrane post-launch events (§7.3)
// ---------------------------------------------------------------------------------------------------------------

test('membrane §7.3 events: declarations at the cited file:line match the decoder, and logs decode', async () => {
  const { readFileSync } = await import('node:fs');
  const { fileURLToPath } = await import('node:url');
  const { MEMBRANE_EVENTS, MEMBRANE_TOPICS, pullMembraneRecallEvents } = await import('../src/sources/pull/membrane.ts');
  const { eventSignature } = await import('../src/sources/abi.ts');
  const { topicOf } = await import('../src/sources/keccak.ts');
  const repo = (p: string) => readFileSync(fileURLToPath(new URL(`../../../contracts/${p}`, import.meta.url)), 'utf8').split('\n');
  const decl: [string, string, number][] = [
    ['LiquidationEngine.sol', 'VenueRecalled', 668], ['LiquidationEngine.sol', 'VenueRecallSkipped', 672],
    ['LiquidationEngine.sol', 'LiquidationTimerStarted', 657], ['LiquidationEngine.sol', 'LiquidationOutcomeFinalized', 654],
    ['LiquidationEngine.sol', 'CallerFeePaid', 680], ['Cdp.sol', 'VenueLiquidationFailed', 949], ['Cdp.sol', 'VenueRecallSucceeded', 952],
    ['vaults/CuratorVault.sol', 'RecallServed', 435], ['Transmuter.sol', 'Transmuted', 759],
  ];
  for (const [file, name, line] of decl) {
    const lines = repo(file);
    const text = lines.slice(line - 1, line + 8).join(' ').replace(/\s+/g, ' ');
    const body = text.slice(text.indexOf(`event ${name}(`), text.indexOf(');', text.indexOf(`event ${name}(`)));
    assert.ok(body.startsWith(`event ${name}(`), `${file}:${line} declares ${name}`);
    const params = body.slice(body.indexOf('(') + 1).split(',').map((s) => s.trim().split(' '));
    const want = MEMBRANE_EVENTS[name]!;
    assert.equal(params.length, want.length, `${name} arity`);
    params.forEach((p, i) => {
      const type = p[0] === 'LiquidationOutcome' ? 'uint8' : p[0];
      assert.equal(type, want[i]!.type, `${name}.${i} type`);
      assert.equal(p.includes('indexed'), want[i]!.indexed, `${name}.${i} indexed`);
      assert.equal(p[p.length - 1], want[i]!.name, `${name}.${i} name`);
    });
    assert.equal(MEMBRANE_TOPICS[name], topicOf(eventSignature(name, want)));
  }
  const ENGINE = addr(0xe1);
  const reason = '0x' + Buffer.from('banned').toString('hex').padEnd(64, '0');
  const logs: MockLog[] = [
    { address: ENGINE, blockNumber: 3, logIndex: 0, topics: [MEMBRANE_TOPICS.VenueRecallSkipped!, toTopic(7n), toTopic(addr(0xcc))], data: encodeAbi(['bytes32'], [reason]) },
    { address: ENGINE, blockNumber: 3, logIndex: 1, topics: [MEMBRANE_TOPICS.LiquidationOutcomeFinalized!, toTopic(7n), toTopic(addr(0xaa))], data: encodeAbi(['uint8', 'uint256'], [1n, 500n]) },
    { address: ENGINE, blockNumber: 3, logIndex: 2, topics: [EV.erc20Transfer.hash, toTopic(addr(1)), toTopic(addr(2))], data: encodeAbi(['uint256'], [1n]) },
  ];
  const m = createMockRpc({ logs: (f) => filterLogs(logs, f) });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const evs = await pullMembraneRecallEvents(c, [ENGINE], 0, 10);
  assert.deepEqual(evs.map((e) => [e.name, e.label]), [['VenueRecallSkipped', 'banned'], ['LiquidationOutcomeFinalized', 'Immediate']]);
  assert.equal(evs[1]!.fields.debtRepaid, 500n);
});
