// E4 pull building blocks against hand-built inputs and a mock chain (no network): selectors and topics recomputed, Morpho
// accrual / incentive math, flow decoding, borrow-episode replay, timestamp → block search under missed slots, the block grids,
// the queue walk, Pendle log decoding and state decoding, the Curve price conversion, and the second-endpoint cross-check.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { encodeAbi, toTopic } from '../src/sources/abi.ts';
import { selectorOf, topicOf } from '../src/sources/keccak.ts';
import { createPublicPool, createRpcCache, createRpcClient, type Log } from '../src/sources/rpc.ts';
import { createMockNetwork, createMockRpc, filterLogs, type MockLog } from '../src/sources/rpcMock.ts';
import { EV, type SigEntry } from '../src/sources/pull/selectors.ts';
import {
  decodeMorphoFlow, expectedMarketBalances, liquidationIncentiveFactor, MORPHO_EXTRA_FN, MORPHO_FLOW_EVENTS, pullIrmReads, pullMorphoFlows,
  toSharesDown, wTaylorCompounded, type MorphoMarketState,
} from '../src/sources/pull/morpho.ts';
import { decodePendleFullState, decodePendleMarketLog, PENDLE_EXTRA_EV, PENDLE_EXTRA_FN, PENDLE_TWAP_WINDOWS_S } from '../src/sources/pull/pendle.ts';
import { CURVE_EXTRA_FN } from '../src/sources/pull/curve.ts';
import { ORACLE_FN } from '../src/sources/pull/e4/context.ts';
import { VAULT_EXTRA_EV, queueWalk } from '../src/sources/pull/e4/vaultsE4.ts';
import { borrowEpisodes, borrowShareDelta, oraclePx, perSecondToApr } from '../src/sources/pull/e4/morphoE4.ts';
import { calmTargets, curveGrid, findBlockAtOrBefore, hourlyTargets, marketGrid, MERGE_BLOCK, offsetGrid, resolveTimestamps, vaultWindowBlocks } from '../src/sources/pull/e4/blocks.ts';
import { E4_CALM, E4_GRID, E4_MARKETS } from '../src/sources/pull/e4/config.ts';
import { reusdPxUsdc } from '../src/sources/pull/e4/curveE4.ts';
import { crossCheck, prng, sampleCandidates, type CrossCandidate } from '../src/sources/pull/e4/crosscheck.ts';
import { E4_ADDRESSES } from '../src/sources/events.ts';

const addr = (n: number) => '0x' + n.toString(16).padStart(40, '0');
const hex = (n: number) => '0x' + n.toString(16);
const E6 = 10n ** 6n;
const WAD = 10n ** 18n;

// ---------------------------------------------------------------------------------------------------------------
// Signatures
// ---------------------------------------------------------------------------------------------------------------

test('e4: every added selector and topic equals keccak of its signature', () => {
  const fns: Record<string, SigEntry>[] = [MORPHO_EXTRA_FN, PENDLE_EXTRA_FN, CURVE_EXTRA_FN, ORACLE_FN as unknown as Record<string, SigEntry>];
  for (const t of fns) for (const [k, e] of Object.entries(t)) assert.equal(e.hash, selectorOf(e.sig), `${k} ${e.sig}`);
  for (const t of [PENDLE_EXTRA_EV, VAULT_EXTRA_EV] as Record<string, SigEntry>[]) for (const [k, e] of Object.entries(t)) assert.equal(e.hash, topicOf(e.sig), `${k} ${e.sig}`);
  // the flow table maps all seven Morpho position events, each once
  assert.deepEqual(MORPHO_FLOW_EVENTS.map((e) => e.topic).sort(), [EV.morphoSupply, EV.morphoWithdraw, EV.morphoBorrow, EV.morphoRepay,
    EV.morphoSupplyCollateral, EV.morphoWithdrawCollateral, EV.morphoLiquidate].map((e) => e.hash).sort());
});

// ---------------------------------------------------------------------------------------------------------------
// Morpho math
// ---------------------------------------------------------------------------------------------------------------

test('e4 morpho: wTaylorCompounded, accrual (MorphoBalancesLib) and the incentive factor at LLTV 91.5%', () => {
  // 10%/yr per second ≈ 3.17e9 WAD; one year compounded ≈ e^0.1 − 1 to three terms
  const r = (WAD / 10n) / 31_536_000n;
  const g = Number(wTaylorCompounded(r, 31_536_000n)) / 1e18;
  assert.ok(Math.abs(g - (0.1 + 0.005 + 0.1 ** 3 / 6)) < 1e-9);
  const m: MorphoMarketState = { totalSupplyAssets: 1_000_000n * E6, totalSupplyShares: 1_000_000n * E6 * E6, totalBorrowAssets: 900_000n * E6, totalBorrowShares: 900_000n * E6 * E6, lastUpdate: 1_000n, fee: WAD / 10n };
  const a = expectedMarketBalances(m, r, 1_000n + 86_400n);
  const interest = (900_000n * E6 * wTaylorCompounded(r, 86_400n)) / WAD;
  assert.equal(a.totalBorrowAssets, m.totalBorrowAssets + interest);
  assert.equal(a.totalSupplyAssets, m.totalSupplyAssets + interest);
  const feeAmount = (interest * (WAD / 10n)) / WAD;
  assert.equal(a.totalSupplyShares, m.totalSupplyShares + toSharesDown(feeAmount, a.totalSupplyAssets - feeAmount, m.totalSupplyShares));
  assert.equal(a.lastUpdate, 1_000n + 86_400n);
  assert.deepEqual(expectedMarketBalances(m, r, 1_000n), { ...m }); // elapsed 0: unchanged
  // LIF = min(1.15, 1 / (1 − 0.3 · 0.085)) = 1.0261672652… (spec §6.4: 261.7 bps at LLTV 91.5%)
  assert.equal(liquidationIncentiveFactor(915n * 10n ** 15n), (WAD * WAD) / (WAD - (3n * 10n ** 17n * (WAD - 915n * 10n ** 15n)) / WAD));
  assert.ok(Math.abs(Number(liquidationIncentiveFactor(915n * 10n ** 15n)) / 1e18 - 1.0261672652642381) < 1e-15);
  assert.equal(liquidationIncentiveFactor(0n), 115n * 10n ** 16n); // capped at 1.15
  assert.equal(perSecondToApr(r)! .toFixed(6), '0.100000');
  assert.equal(perSecondToApr(null), null);
  assert.equal(oraclePx(970_990_973_037_376_182n * 10n ** 18n, 6, 6), 0.970990973037376182);
});

// ---------------------------------------------------------------------------------------------------------------
// Flow decoding and episodes
// ---------------------------------------------------------------------------------------------------------------

const MORPHO = E4_ADDRESSES.morphoBlue.toLowerCase();
const ID = E4_MARKETS[0]!.id;
const U = addr(0x1001);
const CALLER = addr(0x2002);
const RCV = addr(0x3003);

function flowLogs(): MockLog[] {
  const t = (x: string) => toTopic(x);
  let li = 0;
  const L = (block: number, topics: string[], types: string[], vals: unknown[]): MockLog => ({ address: MORPHO, blockNumber: block, logIndex: li++, transactionIndex: 7, topics, data: encodeAbi(types, vals as never) });
  return [
    L(100, [EV.morphoSupplyCollateral.hash, ID, t(CALLER), t(U)], ['uint256'], [5_000n * E6]),
    L(100, [EV.morphoBorrow.hash, ID, t(U), t(RCV)], ['address', 'uint256', 'uint256'], [CALLER, 4_000n * E6, 4_000n * E6 * E6]),
    L(101, [EV.morphoRepay.hash, ID, t(CALLER), t(U)], ['uint256', 'uint256'], [1_000n * E6, 1_000n * E6 * E6]),
    L(102, [EV.morphoRepay.hash, ID, t(CALLER), t(U)], ['uint256', 'uint256'], [3_000n * E6, 3_000n * E6 * E6]), // closes episode 1
    L(103, [EV.morphoBorrow.hash, ID, t(U), t(RCV)], ['address', 'uint256', 'uint256'], [CALLER, 2_000n * E6, 2_000n * E6 * E6]), // episode 2
    L(104, [EV.morphoLiquidate.hash, ID, t(CALLER), t(U)], ['uint256', 'uint256', 'uint256', 'uint256', 'uint256'], [1_500n * E6, 1_500n * E6 * E6, 1_600n * E6, 500n * E6, 500n * E6 * E6]), // closes it
    L(105, [EV.morphoWithdrawCollateral.hash, ID, t(U), t(RCV)], ['address', 'uint256'], [CALLER, 3n]),
    L(106, [EV.morphoSupply.hash, ID, t(CALLER), t(U)], ['uint256', 'uint256'], [7n, 7n * E6]),
    L(107, [EV.morphoWithdraw.hash, ID, t(U), t(RCV)], ['address', 'uint256', 'uint256'], [CALLER, 2n, 2n * E6]),
    // a different market: filtered out by the topic filter
    { ...L(108, [EV.morphoBorrow.hash, E4_MARKETS[1]!.id, t(U), t(RCV)], ['address', 'uint256', 'uint256'], [CALLER, 1n, 1n]) },
  ];
}

test('e4 morpho: the seven flow events decode with owner, receiver, amounts and tx index; one market filtered', async () => {
  const logs = flowLogs();
  const m = createMockRpc({ logs: (f) => filterLogs(logs, f) });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const fl = await pullMorphoFlows(c, MORPHO, [ID], 0, 1_000);
  assert.deepEqual(fl.map((f) => f.kind), ['supply_collateral', 'borrow', 'repay', 'repay', 'borrow', 'liquidate', 'withdraw_collateral', 'supply', 'withdraw']);
  assert.ok(fl.every((f) => f.owner === U && f.marketId === ID && f.txIndex === 7));
  const b = fl[1]!;
  assert.equal(b.caller, CALLER);
  assert.equal(b.receiver, RCV);
  assert.equal(b.assets, 4_000n * E6);
  assert.equal(b.shares, 4_000n * E6 * E6);
  const lq = fl[5]!;
  assert.deepEqual([lq.repaidAssets, lq.seizedAssets, lq.badDebtAssets, lq.assets, lq.receiver], [1_500n * E6, 1_600n * E6, 500n * E6, null, null]);
  assert.equal(fl[6]!.shares, null); // collateral events carry no shares
  // only the requested kinds
  const only = await pullMorphoFlows(c, MORPHO, [ID], 0, 1_000, ['borrow']);
  assert.equal(only.length, 2);
  // a foreign topic0 is refused
  assert.throws(() => decodeMorphoFlow({ address: MORPHO, topics: [EV.morphoCreateMarket.hash, ID], data: '0x', blockNumber: '0x1', transactionHash: '0x', transactionIndex: '0x0', logIndex: '0x0' } as Log));
});

test('e4 morpho: borrow episodes from share deltas (repay close, liquidation close with bad debt, reopen)', async () => {
  const logs = flowLogs();
  const m = createMockRpc({ logs: (f) => filterLogs(logs, f) });
  const fl = await pullMorphoFlows(createRpcClient({ url: 'mock://', fetch: m.fetch }), MORPHO, [ID], 0, 1_000);
  assert.equal(borrowShareDelta(fl[0]!), null);
  assert.equal(borrowShareDelta(fl[5]!), -(2_000n * E6 * E6));
  const { episodes, shares } = borrowEpisodes(fl);
  assert.deepEqual(episodes.map((e) => [e.openBlock, e.closeBlock, e.closedBy, e.maxShares]), [
    [100, 102, 'repay', 4_000n * E6 * E6], [103, 104, 'liquidate', 2_000n * E6 * E6],
  ]);
  assert.equal(shares.get(U), 0n);
  // a log set that starts mid-position (shares would go negative) is refused
  assert.throws(() => borrowEpisodes(fl.slice(2)), /negative/);
});

test('e4 morpho: IRM reads send borrowRateView(params, market) and rateAtTarget(id); a revert maps to null', async () => {
  const IRM = E4_ADDRESSES.irm.toLowerCase();
  const m = createMockRpc({
    call: (to, data) => {
      if (to !== IRM) return { error: { code: -32000, message: 'unexpected' } };
      if (data.startsWith(MORPHO_EXTRA_FN.irmBorrowRateView.hash)) return encodeAbi(['uint256'], [1234n]);
      if (data.startsWith(MORPHO_EXTRA_FN.irmRateAtTarget.hash)) return { error: { code: 3, message: 'execution reverted' } };
      return { error: { code: -32000, message: 'unexpected selector' } };
    },
  });
  const c = createRpcClient({ url: 'mock://', fetch: m.fetch });
  const mk: MorphoMarketState = { totalSupplyAssets: 2n, totalSupplyShares: 3n, totalBorrowAssets: 1n, totalBorrowShares: 1n, lastUpdate: 9n, fee: 0n };
  const [r] = await pullIrmReads(c, IRM, [{ params: E4_MARKETS[0]!.params, market: mk, id: ID }], 25_829_822);
  assert.deepEqual(r, { borrowRateView: 1234n, rateAtTarget: null });
  const sent = (m.requests[0]!.params[0] as { data: string }).data;
  assert.equal(sent.slice(0, 10), MORPHO_EXTRA_FN.irmBorrowRateView.hash);
  assert.equal(sent.length, 2 + 8 + 64 * 11); // 5 params words + 6 market words
});

// ---------------------------------------------------------------------------------------------------------------
// Blocks and grids
// ---------------------------------------------------------------------------------------------------------------

/** A post-merge chain whose slots are missed on a fixed pattern (every 7th and 13th slot empty). */
function missedSlotChain(firstBlock: number, firstTs: number, n: number): Map<number, number> {
  const ts = new Map<number, number>();
  let slotTs = firstTs;
  for (let b = firstBlock; b < firstBlock + n; b++) {
    ts.set(b, slotTs);
    slotTs += 12;
    while (((slotTs - firstTs) / 12) % 7 === 3 || ((slotTs - firstTs) / 12) % 13 === 5) slotTs += 12; // missed slots
  }
  return ts;
}

test('e4 blocks: findBlockAtOrBefore equals the brute-force answer under missed slots, in a few reads', async () => {
  const B0 = 25_000_000;
  // ~22% of slots missed (far more than mainnet's ~1%): the chain starts well below the searched range so a slot-time estimate
  // never leaves it
  const chain = missedSlotChain(B0 - 20_000, 1_780_000_000, 80_000);
  const read = async (bs: readonly number[]) => new Map(bs.map((b) => {
    const t = chain.get(b);
    if (t === undefined) throw new Error(`no block ${b}`);
    return [b, t] as [number, number];
  }));
  const blocks = [...chain.keys()];
  const brute = (target: number) => {
    let best = -1;
    for (const b of blocks) if (chain.get(b)! <= target) best = b;
    return best;
  };
  const anchor = { block: B0 + 20_000, ts: chain.get(B0 + 20_000)! };
  let maxReads = 0;
  const rnd = prng(7);
  for (let i = 0; i < 300; i++) {
    const target = chain.get(B0 + 100)! + Math.floor(rnd() * (chain.get(B0 + 39_000)! - chain.get(B0 + 100)!));
    const r = await findBlockAtOrBefore(read, target, anchor);
    assert.equal(r.block, brute(target), `target ${target}`);
    assert.equal(r.ts, chain.get(r.block));
    maxReads = Math.max(maxReads, r.reads);
  }
  // exact hits on a block timestamp
  for (const b of [B0 + 101, B0 + 20_000, B0 + 38_999]) assert.equal((await findBlockAtOrBefore(read, chain.get(b)!, anchor)).block, b);
  assert.ok(maxReads <= 20, `reads ${maxReads}`);
  const many = await resolveTimestamps(read, [chain.get(B0 + 500)!, chain.get(B0 + 500)! + 5], anchor, 2);
  assert.equal(many.get(chain.get(B0 + 500)!)!.block, B0 + 500);
  await assert.rejects(findBlockAtOrBefore(read, 1, { block: MERGE_BLOCK - 1, ts: 0 }), /merge/);
});

test('e4 blocks: findBlockAtOrBefore edge cases — one step down across a missed slot, one step up after an undershoot', async () => {
  const B = 25_000_000;
  const T = 1_780_000_000;
  // slots T, T+12, … ; the slot at T+60 is missed: B..B+4 at T..T+48, B+5..B+10 at T+72..T+132
  const ts = new Map<number, number>();
  for (let k = 0; k <= 10; k++) ts.set(B + k, T + 12 * k + (k >= 5 ? 12 : 0));
  const read = async (bs: readonly number[]) => new Map(bs.map((b) => [b, ts.get(b)!] as [number, number]));
  // from B forward: the estimate B+5 (ts T+72) overshoots T+70 by 2 s → one ceil step down to B+4 (T+48); a floor step would stay above
  assert.deepEqual(await findBlockAtOrBefore(read, T + 70, { block: B, ts: T }).then((r) => [r.block, r.ts]), [B + 4, T + 48]);
  // from B forward: T+80 → estimate B+6 (T+84) > target → down ceil(4/12) = 1 → B+5 (T+72) ≤ target
  assert.equal((await findBlockAtOrBefore(read, T + 80, { block: B, ts: T })).block, B + 5);
  // from B+10 backward across the missed slot: estimate B+3 (T+36) undershoots T+50 by one step of 12 s → B+4 (T+48)
  assert.equal((await findBlockAtOrBefore(read, T + 50, { block: B + 10, ts: T + 132 })).block, B + 4);
  // exactly on a timestamp and just before the next one
  assert.equal((await findBlockAtOrBefore(read, T + 72, { block: B + 10, ts: T + 132 })).block, B + 5);
  assert.equal((await findBlockAtOrBefore(read, T + 83, { block: B, ts: T })).block, B + 5);
});

test('e4 blocks: the market_state grid, hourly and calm targets, curve and vault windows', () => {
  const t0 = 25_829_822;
  const off = offsetGrid(t0);
  assert.equal(off.filter((p) => p.cadence === 'block').length, E4_GRID.perBlockTo - E4_GRID.perBlockFrom + 1); // 901
  assert.equal(off.filter((p) => p.cadence === 'step5').length, (E4_GRID.stepTo - 605) / 5 + 1); // 1,320
  assert.equal(off[0]!.block, t0 - 300);
  assert.equal(off[off.length - 1]!.block, t0 + 7_200);
  const t0Ts = 1_787_632_115;
  const hours = hourlyTargets(t0Ts);
  assert.equal(hours.length, 144);
  assert.deepEqual([hours[0]!.hour, hours[hours.length - 1]!.hour], [25, 168]);
  assert.equal(hours[hours.length - 1]!.ts, t0Ts + 7 * 86_400);
  const grid = marketGrid(t0, hours.map((h, i) => ({ ...h, block: t0 + 7_400 + 300 * i })));
  assert.equal(grid.length, 901 + 1_320 + 144);
  assert.ok(grid.every((p, i) => i === 0 || p.block > grid[i - 1]!.block));
  assert.throws(() => marketGrid(t0, [{ hour: 25, ts: 0, block: t0 + 7_000 }]), /step band/);
  const calm = calmTargets(t0Ts);
  assert.equal(calm.filter((x) => x.kind === 'daily').length, E4_CALM.days + 1);
  assert.equal(calm.filter((x) => x.kind === 'hourly').length, E4_CALM.hours);
  assert.equal(calm[E4_CALM.days]!.label, '2026-08-25'); // t0's UTC day
  assert.equal(calm[0]!.label, '2026-07-26');
  assert.ok(calm.every((x) => x.kind === 'hourly' || x.ts % 86_400 === 0));
  assert.equal(calm[calm.length - 1]!.ts, t0Ts - 3_600);
  const cg = curveGrid(t0, grid);
  assert.equal(cg.filter((b) => b <= t0 + 7_200).length, Math.floor(7_500 / 25) + 1);
  assert.equal(cg.length, Math.floor(7_500 / 25) + 1 + 144);
  const vw = vaultWindowBlocks(t0, grid);
  assert.deepEqual([vw.length, vw[0], vw[vw.length - 1]], [901, t0 - 300, t0 + 600]);
});

// ---------------------------------------------------------------------------------------------------------------
// Vault walk, Pendle, Curve
// ---------------------------------------------------------------------------------------------------------------

test('e4 vaults: queue walk = Σ min(vault supply, market available)', () => {
  assert.equal(queueWalk([{ supplyAssets: 10n, available: 4n }, { supplyAssets: 3n, available: 100n }, { supplyAssets: 0n, available: 5n }]), 7n);
  assert.equal(queueWalk([]), 0n);
});

const PMKT = E4_ADDRESSES.pendleMarket.toLowerCase();

test('e4 pendle: Swap (both directions), Mint and Burn decode to reserve deltas (MarketMathCore.sol:266-267)', () => {
  const t = (x: string) => toTopic(x);
  const base = { address: PMKT, blockNumber: hex(5), transactionHash: '0x' + 'ab'.repeat(32), transactionIndex: hex(3), logIndex: hex(9) };
  const sellPt = decodePendleMarketLog({ ...base, topics: [EV.pendleSwap.hash, t(addr(1)), t(addr(2))], data: encodeAbi(['int256', 'int256', 'uint256', 'uint256'], [-100n, 95n, 2n, 1n]) } as Log);
  assert.deepEqual([sellPt.kind, sellPt.ptToMarket, sellPt.syToMarket, sellPt.netSyToReserve, sellPt.txIndex, sellPt.logIndex], ['swap', 100n, -96n, 1n, 3, 9]);
  const buyPt = decodePendleMarketLog({ ...base, topics: [EV.pendleSwap.hash, t(addr(1)), t(addr(2))], data: encodeAbi(['int256', 'int256', 'uint256', 'uint256'], [100n, -106n, 2n, 1n]) } as Log);
  assert.deepEqual([buyPt.ptToMarket, buyPt.syToMarket], [-100n, 105n]); // netSyIn 106 − 1 to the treasury
  const mint = decodePendleMarketLog({ ...base, topics: [PENDLE_EXTRA_EV.mint.hash, t(addr(4))], data: encodeAbi(['uint256', 'uint256', 'uint256'], [50n, 30n, 20n]) } as Log);
  assert.deepEqual([mint.kind, mint.ptToMarket, mint.syToMarket, mint.netLp, mint.addr2], ['mint', 20n, 30n, 50n, null]);
  const burn = decodePendleMarketLog({ ...base, topics: [PENDLE_EXTRA_EV.burn.hash, t(addr(5)), t(addr(6))], data: encodeAbi(['uint256', 'uint256', 'uint256'], [50n, 30n, 20n]) } as Log);
  assert.deepEqual([burn.kind, burn.ptToMarket, burn.syToMarket, burn.addr1, burn.addr2], ['burn', -20n, -30n, addr(5), addr(6)]);
  assert.throws(() => decodePendleMarketLog({ ...base, topics: [EV.pendleUpdateImpliedRate.hash], data: '0x' } as Log), /not a Swap/);
});

test('e4 pendle: full state decode — TWAP per window, a reverted window is null and does not null the other', () => {
  const ok = (values: unknown[]) => ({ ok: true as const, values: values as never });
  const ln = 100_544_000_000_000_000n;
  const res = [
    ok([[9n, 4n, 7n, addr(8), 30n, 1_796_860_800n, 5n, 80n, ln]]),
    ok([9n, 4n, ln, 3n, 50n, 60n]),
    ok([1_096_798n]),
    ok([1_096_799n]),
    ok([1_096_797n]),
    ok([[1000n, 1000n + ln * 900n]]), // 900 s window
    { ok: false as const, error: new Error('OracleTargetTooOld') }, // 3,600 s window reverted
  ];
  const s = decodePendleFullState(7, res, PENDLE_TWAP_WINDOWS_S);
  assert.equal(s.lnRateTwap['900'], ln);
  assert.equal(s.lnRateTwap['3600'], null);
  assert.deepEqual([s.syExchangeRate, s.pyIndexCurrent, s.pyIndexStored], [1_096_798n, 1_096_799n, 1_096_797n]);
  assert.equal(s.state.treasury, addr(8));
  assert.equal(s.storage.observationCardinality, 50);
});

test('e4 curve: reUSD in USDC = NAV / price_oracle (both 1e18)', () => {
  // Wamia's t0 note: stored_rates[0] = 1.096798580680906e18, price_oracle(0) = 1.0000312e18 → 1.0967643…
  const px = reusdPxUsdc(1_096_798_580_680_906_000n, 1_000_031_236_524_327_165n)!;
  assert.ok(Math.abs(px - 1.096798580680906 / 1.000031236524327165) < 1e-15);
  assert.equal(reusdPxUsdc(1n, null), null);
  assert.equal(reusdPxUsdc(1n, 0n), null);
});

// ---------------------------------------------------------------------------------------------------------------
// Cross-check
// ---------------------------------------------------------------------------------------------------------------

test('e4 crosscheck: seeded stratified sample is deterministic and covers every kind', () => {
  const cands: CrossCandidate[] = [];
  for (const kind of ['a', 'b', 'c']) for (let i = 0; i < 20; i++) cands.push({ kind, table: kind, block: i, to: addr(1), sig: 'x()', args: [], returns: ['uint256'], field: 'f', valueIndex: 0, written: BigInt(i) });
  const s1 = sampleCandidates(cands, 9, 42);
  const s2 = sampleCandidates(cands, 9, 42);
  assert.deepEqual(s1.map((x) => `${x.kind}${x.block}`), s2.map((x) => `${x.kind}${x.block}`));
  assert.deepEqual([...new Set(s1.map((x) => x.kind))].sort(), ['a', 'b', 'c']);
  assert.equal(new Set(s1.map((x) => `${x.kind}${x.block}`)).size, 9);
  assert.equal(sampleCandidates(cands.slice(0, 2), 5, 1).length, 2); // exhaustion
  assert.notDeepEqual(sampleCandidates(cands, 9, 43).map((x) => x.block), s1.map((x) => x.block));
});

test('e4 crosscheck: a value is re-read on a host other than the one that served it; a disagreeing endpoint is flagged', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'rcd-e4-xc-'));
  try {
    const TO = addr(0xabc);
    const good = (v: bigint) => createMockRpc({ latest: 30_000_000, call: () => encodeAbi(['uint256', 'uint256'], [1n, v]) });
    const mev = good(77n);
    const ten = good(77n);
    const drpc = good(78n); // disagrees
    const net = createMockNetwork({ 'mev.mock': mev, 'ten.mock': ten, 'drpc.mock': drpc });
    const endpoints = [
      { url: 'https://mev.mock', maxBatch: 10, maxLogRange: 100, maxConcurrent: 1, logs: true, note: '' },
      { url: 'https://ten.mock', maxBatch: 1, maxLogRange: 100, maxConcurrent: 1, logs: true, note: '' },
      { url: 'https://drpc.mock', maxBatch: 3, maxLogRange: 100, maxConcurrent: 1, logs: false, note: '' },
    ];
    const cache = createRpcCache(dir);
    const pool = createPublicPool({ fetch: net, endpoints, routes: { '*': ['mev.mock', 'ten.mock', 'drpc.mock'] }, cache, head: 30_000_000 });
    // the pull: served by mev.mock and cached
    const call = { method: 'eth_call', params: [{ to: TO, data: selectorOf('x(uint256)') + (5n).toString(16).padStart(64, '0') }, hex(25_000_000)] };
    await pool.batch([call]);
    assert.equal(cache.get(call)!.host, 'mev.mock');
    const cand: CrossCandidate = { kind: 'k', table: 't', block: 25_000_000, to: TO, sig: 'x(uint256)', args: [5n], returns: ['uint256', 'uint256'], field: 'v', valueIndex: 1, written: 77n };
    const [row] = await crossCheck(pool, [cand], { n: 1, seed: 1, cache });
    assert.equal(row!.primary_host, 'mev.mock');
    assert.equal(row!.second_host, 'ten.mock'); // first endpoint that is not the primary
    assert.equal(row!.match, true);
    assert.equal(row!.return_data_equal, true);
    // an endpoint that disagrees: only drpc left as the second host
    const pool2 = createPublicPool({ fetch: net, endpoints: [endpoints[0]!, endpoints[2]!], routes: { '*': ['mev.mock', 'drpc.mock'] }, cache, head: 30_000_000 });
    const [bad] = await crossCheck(pool2, [cand], { n: 1, seed: 1, cache });
    assert.equal(bad!.second_host, 'drpc.mock');
    assert.equal(bad!.second_value, '78');
    assert.equal(bad!.match, false);
    assert.equal(bad!.value_equal, false);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
