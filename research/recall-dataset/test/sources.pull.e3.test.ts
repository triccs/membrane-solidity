// E3 pull, mocked: every function runs against the in-process JSON-RPC mock (src/sources/rpcMock.ts) with answers
// ABI-encoded here. Covers the selector table, the EV-3 end rule (pure and through the scan, including the interest-
// drift confirmation read), the multi-block reserve reader, flow decoding, the positions filter, the exploit resolver,
// the calm grid, the queue walk and the cross-check.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createPublicPool, createRpcClient, type FetchLike } from '../src/sources/rpc.ts';
import { createMockNetwork, createMockRpc, filterLogs, type MockHandle, type MockLog } from '../src/sources/rpcMock.ts';
import { decodeAbi, encodeAbi, toTopic } from '../src/sources/abi.ts';
import { selectorOf, topicOf } from '../src/sources/keccak.ts';
import { EV, FN } from '../src/sources/pull/selectors.ts';
import {
  belowOptimal, borrowUsageRatio, bitmapIds, pullAaveFlowRows, pullAaveReserveStates, RESERVE_DATA_LEGACY, RESERVE_DATA_UPDATED, userConfigFlags,
} from '../src/sources/pull/aave.ts';
import { E3_EV, E3_FN } from '../src/sources/pull/e3/selectors.ts';
import { blockAtOrBefore, callAt, deployBlock, rng } from '../src/sources/pull/e3/calls.ts';
import { dailyUtilization, driftMayCross, resolveEndRule, scanEv3, type UtilPoint } from '../src/sources/pull/e3/utilization.ts';
import { calmTargets } from '../src/sources/pull/e3/calm.ts';
import { queueWalk } from '../src/sources/pull/e3/metamorpho.ts';
import { pullE3Positions, readEModesAt, readReservesAt } from '../src/sources/pull/e3/positions.ts';
import { resolveExploit } from '../src/sources/pull/e3/exploit.ts';
import { crossCheck } from '../src/sources/pull/e3/crosscheck.ts';
import { E3_EXPLOIT_KIT, isUsdYielding, TASK_LIST_RE, ETHENA_FAMILY_RE, USD_YIELDING_BEYOND_SPEC, USD_YIELDING_SPEC_LIST } from '../src/sources/pull/e3/constants.ts';
import type { MetaMorphoVaultState } from '../src/sources/pull/metamorpho.ts';

const lc = (a: string) => a.toLowerCase();
const addr = (n: number) => '0x' + n.toString(16).padStart(40, '0');
const sel = (data: string) => data.slice(0, 10);
const args = (types: string[], data: string) => decodeAbi(types, '0x' + data.slice(10));
const RAY = 10n ** 27n;
const client = (m: MockHandle) => createRpcClient({ url: 'mock://e3', fetch: m.fetch, sleep: async () => {} });

// ---------------------------------------------------------------------------------------------------------------
// Selectors
// ---------------------------------------------------------------------------------------------------------------

test('e3 selectors: every E3_FN / E3_EV hash recomputes from its signature', () => {
  for (const [k, v] of Object.entries(E3_FN)) assert.equal(selectorOf(v.sig), v.hash, k);
  for (const [k, v] of Object.entries(E3_EV)) assert.equal(topicOf(v.sig), v.hash, k);
  assert.equal(topicOf(RESERVE_DATA_UPDATED.sig), RESERVE_DATA_UPDATED.hash);
  assert.equal(RESERVE_DATA_UPDATED.hash, E3_EV.aaveReserveDataUpdated.hash);
});

test('e3 symbol sets: spec §11 USD-yielding set, the task list and the Ethena family', () => {
  for (const s of ['sUSDe', 'USDe', 'sUSDS', 'PT-sUSDE-7MAY2026', 'PT-USDe-5FEB2026', 'PT-srUSDe-2APR2026', 'PT-eUSDE-29MAY2025']) assert.ok(isUsdYielding(s), s);
  // audit 0.2.0: the USD-yielding Core reserves the spec lists do not name are discovered too (USD_YIELDING_BEYOND_SPEC)
  for (const s of ['syrupUSDT', 'sDAI', 'eUSDe']) assert.ok(isUsdYielding(s) && USD_YIELDING_BEYOND_SPEC.includes(s) && !USD_YIELDING_SPEC_LIST.includes(s), s);
  for (const s of ['USDC', 'USDT', 'USDtb', 'GHO', 'DAI']) assert.ok(!isUsdYielding(s), s);
  assert.ok(TASK_LIST_RE.test('PT-sUSDE-7MAY2026') && TASK_LIST_RE.test('PT-USDe-7MAY2026') && TASK_LIST_RE.test('sUSDS'));
  assert.ok(!TASK_LIST_RE.test('PT-srUSDe-2APR2026') && !TASK_LIST_RE.test('PT-eUSDE-29MAY2025'));
  assert.ok(ETHENA_FAMILY_RE.test('eUSDe') && ETHENA_FAMILY_RE.test('PT-srUSDe-25JUN2026') && !ETHENA_FAMILY_RE.test('rsETH'));
});

test('aave bit helpers: user configuration and e-mode bitmaps (UserConfiguration.sol, EModeConfiguration.sol)', () => {
  const data = (1n << 5n) | 1n; // collateral reserve 2, borrowing reserve 0
  assert.deepEqual(userConfigFlags(data, 2), { borrowing: false, collateral: true });
  assert.deepEqual(userConfigFlags(data, 0), { borrowing: true, collateral: false });
  assert.deepEqual(bitmapIds((1n << 30n) | (1n << 32n) | 1n), [0, 30, 32]);
});

test('utilization: strict, exact below-optimal test and the strategy ratio', () => {
  assert.equal(belowOptimal(92n, 8n, 9200), false, 'exactly 92% is not below 92%');
  assert.equal(belowOptimal(9_199n, 801n, 9200), true);
  assert.equal(borrowUsageRatio(0n, 5n), 0);
  assert.equal(borrowUsageRatio(77n, 23n), 0.77);
});

// ---------------------------------------------------------------------------------------------------------------
// End rule (pure)
// ---------------------------------------------------------------------------------------------------------------

const TS0 = 1_776_000_000;
function pt(block: number, below: boolean, kind: UtilPoint['kind'] = 'event'): UtilPoint {
  return {
    block, ts: TS0 + 12 * block, kind, rdu_count: kind === 'event' ? 1 : null, tx_index_min: null, tx_index_max: null,
    debt_raw: below ? 80n : 100n, vub_raw: below ? 20n : 0n, utilization: below ? 0.8 : 1, optimal_bps: 9200, below, strategy: addr(1),
    variable_borrow_rate_ray: 0n, liquidity_rate_ray: 0n, last_update_ts: TS0 + 12 * block, rdu_rate_match: null,
  };
}
const DAY_BLOCKS = 7_200;

test('end rule: onset, a broken run, then the first 24 h run below optimal', () => {
  const pts = [pt(90, true), pt(100, true), pt(150, false), pt(200, true), pt(200 + 3_000, false), pt(5_000, true), pt(5_000 + DAY_BLOCKS + 1, true)];
  const r = resolveEndRule(pts, { startBlock: 100, frontier: { block: 20_000, ts: TS0 + 12 * 20_000 } });
  assert.equal(r.status, 'resolved');
  if (r.status !== 'resolved') return;
  assert.equal(r.onset.block, 150, 'pre-start points and the below-optimal start block are not the onset');
  assert.equal(r.end.block, 5_000);
  assert.equal(r.broken_runs, 1);
  assert.equal(r.run_until_ts, TS0 + 12 * 5_000 + 86_400);
});

test('end rule: needs more blocks until the frontier passes the 24 h mark; no onset → need_more', () => {
  const pts = [pt(100, true), pt(150, false), pt(200, true)];
  const r = resolveEndRule(pts, { startBlock: 100, frontier: { block: 200 + DAY_BLOCKS - 1, ts: TS0 + 12 * (200 + DAY_BLOCKS - 1) } });
  assert.equal(r.status, 'need_more');
  const r2 = resolveEndRule(pts, { startBlock: 100, frontier: { block: 200 + DAY_BLOCKS + 1, ts: TS0 + 12 * (200 + DAY_BLOCKS + 1) } });
  assert.equal(r2.status, 'resolved');
  const r3 = resolveEndRule([pt(100, true), pt(300, true)], { startBlock: 100, frontier: { block: 99_999, ts: TS0 + 12 * 99_999 } });
  assert.deepEqual(r3, { status: 'need_more', onset: null, candidate: null, broken_runs: 0 });
});

test('end rule: a point exactly at the 24 h mark still counts (inclusive); one above it after the mark does not', () => {
  const pts = [pt(100, false), pt(200, true), pt(200 + DAY_BLOCKS, false)];
  const r = resolveEndRule(pts, { startBlock: 100, frontier: { block: 99_999, ts: TS0 + 12 * 99_999 } });
  assert.equal(r.status, 'need_more', 'the breach at exactly ts+86400 breaks the run, and nothing follows');
  const pts2 = [pt(100, false), pt(200, true), pt(200 + DAY_BLOCKS + 1, false, 'event')];
  const r2 = resolveEndRule(pts2, { startBlock: 100, frontier: { block: 99_999, ts: TS0 + 12 * 99_999 } });
  assert.equal(r2.status, 'resolved');
});

test('end rule: a drift confirmation read above optimal right after the 24 h mark asks for the block at the mark', () => {
  const pts = [pt(100, false), pt(200, true), pt(200 + DAY_BLOCKS + 5, false, 'pre_event')];
  const fr = { block: 99_999, ts: TS0 + 12 * 99_999 };
  const r = resolveEndRule(pts, { startBlock: 100, frontier: fr });
  assert.equal(r.status, 'need_block_at_ts');
  if (r.status === 'need_block_at_ts') assert.equal(r.ts, TS0 + 12 * 200 + 86_400);
  const settled = resolveEndRule([...pts.slice(0, 2), pt(200 + DAY_BLOCKS, true, 'run_end_check'), pts[2]!], { startBlock: 100, frontier: fr });
  assert.equal(settled.status, 'resolved');
  const viaSet = resolveEndRule(pts, { startBlock: 100, frontier: fr, settledTs: new Set([TS0 + 12 * 200 + 86_400]) });
  assert.equal(viaSet.status, 'resolved');
});

test('end rule fallback: excursions shorter than the tolerance are ignored, longer ones break the run', () => {
  // a daily 40-minute excursion (200 blocks at 12 s) that the strict rule never forgives
  const pts: UtilPoint[] = [pt(100, false)];
  for (let d = 0; d < 5; d++) {
    const b = 200 + d * DAY_BLOCKS;
    pts.push(pt(b, true), pt(b + DAY_BLOCKS - 300, false), pt(b + DAY_BLOCKS - 100, true));
  }
  const fr = { block: 200 + 5 * DAY_BLOCKS + 7_000, ts: TS0 + 12 * (200 + 5 * DAY_BLOCKS + 7_000) }; // short of 24 h after the last re-entry
  const strict = resolveEndRule(pts, { startBlock: 100, frontier: fr });
  assert.equal(strict.status, 'need_more', 'every 24 h window holds a breach');
  const tol = resolveEndRule(pts, { startBlock: 100, frontier: fr, toleranceS: 3_600 });
  assert.equal(tol.status, 'resolved');
  if (tol.status !== 'resolved') return;
  assert.equal(tol.end.block, 200);
  assert.equal(tol.ignored_excursions, 1);
  assert.equal(tol.longest_ignored_s, 200 * 12);
  assert.equal(tol.tolerance_s, 3_600);
  const tight = resolveEndRule(pts, { startBlock: 100, frontier: fr, toleranceS: 1_800 });
  assert.equal(tight.status, 'need_more', 'a 40-minute excursion is not shorter than 30 minutes');
  const open = resolveEndRule([pt(100, false), pt(200, true), pt(300, false)], { startBlock: 100, frontier: { block: 310, ts: TS0 + 12 * 310 }, toleranceS: 3_600 });
  assert.equal(open.status, 'need_more', 'an excursion still open at the frontier is not yet known to be short');
});

test('dailyUtilization: time above optimal per UTC day from the step function', () => {
  const day0 = 1_776_470_400; // 2026-04-18T00:00:00Z
  const mk = (ts: number, below: boolean, u: number): UtilPoint => ({ ...pt(0, below), ts, utilization: u, vub_raw: below ? 20n : 1n });
  const rows = dailyUtilization([mk(day0 + 3_600, true, 0.8), mk(day0 + 7_200, false, 1), mk(day0 + 86_400 + 1_800, true, 0.9)], day0 + 86_400 + 3_600);
  assert.equal(rows.length, 2);
  assert.equal(rows[0]!.day, '2026-04-18');
  assert.equal(rows[0]!.seconds, 86_400 - 3_600);
  assert.equal(rows[0]!.above_optimal_s, 86_400 - 7_200);
  assert.equal(rows[1]!.above_optimal_s, 1_800);
  assert.equal(rows[1]!.seconds, 3_600);
  assert.equal(rows[1]!.min_vub_raw, 1n);
  assert.equal(rows[1]!.points, 1);
});

test('drift bound: crosses only when interest at the block rate can reach optimal', () => {
  const p = { ts: 0, debt_raw: 9_199_000n, vub_raw: 801_000n, optimal_bps: 9200, variable_borrow_rate_ray: RAY / 10n };
  assert.equal(driftMayCross(p, 12), false, '12 s at 10% APR moves debt by ~4e-9');
  assert.equal(driftMayCross(p, 86_400 * 30), true, '30 days at 10% APR moves it by ~0.8%');
  const edge = { ts: 0, debt_raw: 22n, vub_raw: 2n, optimal_bps: 9200, variable_borrow_rate_ray: 0n }; // 22/24 < 92% ≤ 23/25
  assert.equal(driftMayCross(edge, 12), true, 'one unit of debt from the boundary: the +1 rounding unit crosses');
  assert.equal(driftMayCross({ ...edge, debt_raw: 21n }, 12), false);
});

// ---------------------------------------------------------------------------------------------------------------
// Utilization scan through a mock node (pre_event confirmation read changes the answer)
// ---------------------------------------------------------------------------------------------------------------

const POOL = lc('0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2');
const USDC = lc('0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48');
const USDT = lc('0xdAC17F958D2ee523a2206206994597C13D831ec7');
const ATOKEN = addr(0xa1);
const VDEBT = addr(0xb2);
const STRAT = addr(0xc3);
const ORACLE = addr(0xd4);

function config(o: { ltv: number; lt: number; dec: number; active?: boolean; frozen?: boolean; borrowing?: boolean; paused?: boolean; borrowCap?: number; supplyCap?: number }): bigint {
  let x = BigInt(o.ltv) | (BigInt(o.lt) << 16n) | (10_500n << 32n) | (BigInt(o.dec) << 48n);
  if (o.active ?? true) x |= 1n << 56n;
  if (o.frozen) x |= 1n << 57n;
  if (o.borrowing ?? true) x |= 1n << 58n;
  if (o.paused) x |= 1n << 60n;
  x |= 1_000n << 64n; // reserve factor 10%
  x |= BigInt(o.borrowCap ?? 0) << 80n;
  x |= BigInt(o.supplyCap ?? 0) << 116n;
  return x;
}

function reserveData(o: { cfg: bigint; liqIdx?: bigint; liqRate?: bigint; varIdx?: bigint; varRate: bigint; ts: number; id?: number; aToken: string; vDebt: string; strat: string; accrued?: bigint }): string {
  return encodeAbi([RESERVE_DATA_LEGACY], [[[o.cfg], o.liqIdx ?? RAY, o.liqRate ?? 0n, o.varIdx ?? RAY, o.varRate, 0n, BigInt(o.ts), BigInt(o.id ?? 0), o.aToken, addr(0), o.vDebt, o.strat, o.accrued ?? 0n, 0n, 0n]]);
}

const rduLog = (block: number, varRate: bigint, logIndex = 0): MockLog => ({
  address: POOL, blockNumber: block, logIndex, transactionIndex: 3,
  topics: [RESERVE_DATA_UPDATED.hash, toTopic(USDC)], data: encodeAbi(['uint256', 'uint256', 'uint256', 'uint256', 'uint256'], [0n, 0n, varRate, RAY, RAY]),
});

test('scanEv3: event-driven reads, a drift confirmation read that breaks a run, and the resolved END', async () => {
  const tsOf = (b: number) => TS0 + 12 * b;
  // state by block (the latest change at or before b), plus the pre-event read at 1,299
  const changes: [number, bigint, bigint, bigint][] = [ // block, debt, vub, varRate
    [900, 77n, 23n, RAY / 20n], [1_000, 77n, 23n, RAY / 20n], [1_100, 100n, 0n, RAY], [1_200, 9_199_999n, 800_001n, 50n * RAY], [1_300, 50n, 50n, RAY / 20n], [1_400, 50n, 50n, RAY / 20n],
  ];
  const stateAt = (b: number) => {
    if (b === 1_299) return { debt: 9_300_000n, vub: 800_001n, rate: 50n * RAY };
    const c = [...changes].reverse().find(([cb]) => cb <= b)!;
    return { debt: c[1], vub: c[2], rate: c[3] };
  };
  const logs = changes.map(([b, , , r]) => rduLog(b, r));
  const m = createMockRpc({
    blockTimestamp: tsOf, logs: (f) => filterLogs(logs, f),
    call: (to, data, block) => {
      const b = block === 'latest' ? 0 : block;
      const s = stateAt(b);
      if (to === POOL && sel(data) === FN.getReserveData.hash) return reserveData({ cfg: config({ ltv: 7500, lt: 7800, dec: 6 }), varRate: s.rate, ts: tsOf(b), aToken: ATOKEN, vDebt: VDEBT, strat: STRAT });
      if (to === POOL && sel(data) === FN.getVirtualUnderlyingBalance.hash) return encodeAbi(['uint128'], [s.vub]);
      if (to === VDEBT && sel(data) === FN.totalSupply.hash) return encodeAbi(['uint256'], [s.debt]);
      if (to === STRAT && sel(data) === FN.getInterestRateDataBps.hash) return encodeAbi(['(uint16,uint32,uint32,uint32)'], [[9200n, 0n, 400n, 1000n]]);
      return { error: { code: -32000, message: `unexpected ${to} ${sel(data)}` } };
    },
  });
  const r = await scanEv3(client(m), { pool: POOL, asset: USDC, variableDebtToken: VDEBT }, { from: 900, startBlock: 1_000, padAfterEnd: 7_200 });
  assert.equal(r.rule.status, 'resolved');
  if (r.rule.status !== 'resolved') return;
  assert.equal(r.rule.onset.block, 1_100);
  const pre = r.points.find((p) => p.block === 1_299)!;
  assert.equal(pre.kind, 'pre_event', 'the 1,200 → 1,300 drift at 5000% APR reaches optimal: read at 1,299');
  assert.equal(pre.below, false);
  assert.equal(r.rule.end.block, 1_300, 'without the confirmation read the run would start at 1,200');
  assert.equal(r.rule.broken_runs, 1);
  assert.ok(r.points.every((p) => p.kind !== 'event' || p.rdu_rate_match === true));
  assert.ok(r.scanned.to >= 1_300 + 7_200);
  assert.equal(r.pre_event_reads, 1);
});

// ---------------------------------------------------------------------------------------------------------------
// Multi-block reserve reader
// ---------------------------------------------------------------------------------------------------------------

test('pullAaveReserveStates: one row per block from two batched rounds; flags, treasury, utilization, oracle', async () => {
  const cfg = config({ ltv: 7500, lt: 7800, dec: 6, frozen: true, borrowing: false, supplyCap: 2_500_000_000, borrowCap: 0 });
  const m = createMockRpc({
    blockTimestamp: (b) => 1_000 + b,
    call: (to, data, block) => {
      const b = block === 'latest' ? 0 : block;
      const s = sel(data);
      if (to === POOL && s === FN.getReserveData.hash) return reserveData({ cfg, varRate: 138n * RAY / 1000n, liqRate: 124n * RAY / 1000n, ts: 1_000 + b, aToken: ATOKEN, vDebt: VDEBT, strat: STRAT, accrued: 2_000_000n });
      if (to === POOL && s === FN.getVirtualUnderlyingBalance.hash) return encodeAbi(['uint128'], [BigInt(b) * 1_000_000n]);
      if (to === POOL && s === FN.getReserveDeficit.hash) return { error: { code: 3, message: 'execution reverted' } };
      if (to === POOL && s === E3_FN.getReserveNormalizedIncome.hash) return encodeAbi(['uint256'], [RAY + RAY / 10n]);
      if (to === ATOKEN && s === FN.totalSupply.hash) return encodeAbi(['uint256'], [100_000_000n]);
      if (to === VDEBT && s === FN.totalSupply.hash) return encodeAbi(['uint256'], [90_000_000n]);
      if (to === USDC && s === FN.balanceOf.hash) { assert.deepEqual(args(['address'], data), [ATOKEN]); return encodeAbi(['uint256'], [9_000_000n]); }
      if (to === STRAT && s === FN.getInterestRateDataBps.hash) return encodeAbi(['(uint16,uint32,uint32,uint32)'], [[9200n, 0n, 400n, 1000n]]);
      if (to === ORACLE && s === E3_FN.getAssetPrice.hash) return encodeAbi(['uint256'], [99_981_760n]);
      return { error: { code: -32000, message: `unexpected ${to} ${s}` } };
    },
  });
  const ts = new Map([[7, 1_007], [8, 1_008]]);
  const pts = await pullAaveReserveStates(client(m), { venueId: 'v', pool: POOL, asset: USDC, aToken: ATOKEN, variableDebtToken: VDEBT, oracle: ORACLE, decimals: 6 }, [8, 7, 8], ts);
  assert.deepEqual(pts.map((p) => p.block), [7, 8]);
  const [a, b] = pts as [typeof pts[0], typeof pts[0]];
  assert.equal(a.row.available_liq, 7);
  assert.equal(a.row.utilization, Number((90n * 10n ** 18n) / 97n) / 1e18);
  assert.equal(b.row.utilization, Number((90n * 10n ** 18n) / 98n) / 1e18);
  assert.equal(a.extra.below_optimal, false, '90/97 = 92.8% ≥ 92%');
  assert.equal(b.extra.below_optimal, true, '90/98 = 91.8% < 92%');
  assert.equal(a.row.frozen, true);
  assert.equal(a.row.borrowing_enabled, false);
  assert.equal(a.row.active, true);
  assert.equal(a.row.deficit, null, 'a reverted optional read is null, never 0');
  assert.equal(a.row.accrued_to_treasury, 2.2, '2.0 scaled × 1.1 normalized income');
  assert.equal(a.row.supply_cap, 2_500_000_000);
  assert.equal(a.row.borrow_cap, null, 'stored 0 = no cap');
  assert.equal(a.row.optimal_usage_ratio, 0.92);
  assert.equal(a.row.borrow_rate, 0.138);
  assert.equal(a.extra.oracle_px_usd, 0.9998176);
  assert.equal(a.extra.reserve_factor_bps, 1000);
  assert.equal(a.row.ts, 1_007);
  await assert.rejects(pullAaveReserveStates(client(m), { venueId: 'v', pool: POOL, asset: USDC, aToken: addr(0xee), variableDebtToken: VDEBT, decimals: 6 }, [7], ts), /token addresses/);
  await assert.rejects(pullAaveReserveStates(client(m), { venueId: 'v', pool: POOL, asset: USDC, aToken: ATOKEN, variableDebtToken: VDEBT, decimals: 18 }, [7], ts), /decimals/);
});

// ---------------------------------------------------------------------------------------------------------------
// Flows
// ---------------------------------------------------------------------------------------------------------------

test('pullAaveFlowRows: every kind decoded with tx index; a USDC/USDC liquidation appears once', async () => {
  const t = (v: string | bigint) => toTopic(v);
  const user = addr(0x111);
  const logs: MockLog[] = [
    { address: POOL, blockNumber: 103, logIndex: 1, transactionIndex: 4, topics: [EV.aaveSupply.hash, t(USDC), t(user), t(7n)], data: encodeAbi(['address', 'uint256'], [addr(0x999), 5_000_000n]) },
    { address: POOL, blockNumber: 103, logIndex: 2, transactionIndex: 9, topics: [EV.aaveWithdraw.hash, t(USDC), t(user), t(addr(0x777))], data: encodeAbi(['uint256'], [2_000_000n]) },
    { address: POOL, blockNumber: 107, logIndex: 0, transactionIndex: 1, topics: [EV.aaveBorrow.hash, t(USDC), t(user), t(0n)], data: encodeAbi(['address', 'uint256', 'uint8', 'uint256'], [user, 1_000_000n, 2n, 138n * RAY / 1000n]) },
    { address: POOL, blockNumber: 107, logIndex: 3, transactionIndex: 2, topics: [EV.aaveRepay.hash, t(USDC), t(user), t(addr(0x888))], data: encodeAbi(['uint256', 'bool'], [400_000n, true]) },
    { address: POOL, blockNumber: 108, logIndex: 0, transactionIndex: 0, topics: [EV.aaveLiquidationCall.hash, t(USDC), t(USDC), t(user)], data: encodeAbi(['uint256', 'uint256', 'address', 'bool'], [700_000n, 735_000n, addr(0x222), false]) },
    { address: POOL, blockNumber: 108, logIndex: 4, transactionIndex: 5, topics: [EV.aaveLiquidationCall.hash, t(addr(0xe7)), t(USDC), t(user)], data: encodeAbi(['uint256', 'uint256', 'address', 'bool'], [10n, 11n, addr(0x222), true]) },
    { address: POOL, blockNumber: 109, logIndex: 0, transactionIndex: 0, topics: [EV.aaveFlashLoan.hash, t(addr(0x333)), t(USDC), t(0n)], data: encodeAbi(['address', 'uint256', 'uint8', 'uint256'], [addr(0x334), 9_000_000n, 0n, 4_500n]) },
    { address: POOL, blockNumber: 105, logIndex: 0, transactionIndex: 0, topics: [EV.aaveSupply.hash, t(USDT), t(user), t(0n)], data: encodeAbi(['address', 'uint256'], [user, 1n]) },
  ];
  const m = createMockRpc({ logs: (f) => filterLogs(logs, f) });
  const rows = await pullAaveFlowRows(client(m), POOL, USDC, 100, 110);
  assert.deepEqual(rows.map((r) => `${r.block}:${r.log_index}:${r.kind}`), ['103:1:supply', '103:2:withdraw', '107:0:borrow', '107:3:repay', '108:0:liquidation', '108:4:liquidation', '109:0:flash_loan']);
  const [sup, wd, bor, rep, liqBoth, liqDebt, fl] = rows as [typeof rows[0], typeof rows[0], typeof rows[0], typeof rows[0], typeof rows[0], typeof rows[0], typeof rows[0]];
  assert.equal(sup.user, addr(0x999));
  assert.equal(sup.on_behalf_of, user);
  assert.equal(sup.referral_code, 7);
  assert.equal(sup.tx_index, 4);
  assert.equal(wd.to, addr(0x777));
  assert.equal(bor.interest_rate_mode, 2);
  assert.equal(bor.borrow_rate_ray, 138n * RAY / 1000n);
  assert.equal(rep.use_atokens, true);
  assert.equal(rep.on_behalf_of, addr(0x888), 'repayer');
  assert.equal(liqBoth.asset_role, 'both');
  assert.equal(liqBoth.debt_to_cover_raw, 700_000n);
  assert.equal(liqDebt.asset_role, 'debt');
  assert.equal(liqDebt.receive_atoken, true);
  assert.equal(fl.target, addr(0x333));
  assert.equal(fl.initiator, addr(0x334));
  assert.equal(fl.premium_raw, 4_500n);
  assert.equal(fl.amount_raw, 9_000_000n);
  for (const r of rows) for (const v of Object.values(r)) assert.notEqual(v, undefined);
});

// ---------------------------------------------------------------------------------------------------------------
// Positions
// ---------------------------------------------------------------------------------------------------------------

test('positions: reserve list, e-modes, aToken-transfer discovery and the collateral-flag / $1,000 filter', async () => {
  const SUSDE = lc('0x9D39A5DE30e57443BfF2A8307A4256c8797A3497');
  const A = addr(0xa), B = addr(0xb), C = addr(0xc), D = addr(0xd);
  interface Tok { id: number; a: string; v: string; sym: string; dec: number; px: bigint }
  const tUSDC: Tok = { id: 0, a: addr(0x1a), v: addr(0x1b), sym: 'USDC', dec: 6, px: 100_000_000n };
  const tUSDT: Tok = { id: 1, a: addr(0x2a), v: addr(0x2b), sym: 'USDT', dec: 6, px: 100_000_000n };
  const tSUSDE: Tok = { id: 2, a: addr(0x3a), v: addr(0x3b), sym: 'sUSDe', dec: 18, px: 120_000_000n };
  const tok = new Map<string, Tok>([[USDC, tUSDC], [USDT, tUSDT], [SUSDE, tSUSDE]]);
  const S = 5_000;
  const bal: Record<string, Record<string, bigint>> = {
    [tSUSDE.a]: { [A]: 10_000n * 10n ** 18n, [B]: 5n * 10n ** 18n, [C]: 100n * 10n ** 18n, [D]: 0n },
    [tUSDC.v]: { [A]: 5_000_000_000n, [B]: 0n, [C]: 0n, [D]: 0n },
    [tUSDT.v]: { [A]: 0n, [B]: 2_000_000_000n, [C]: 500_000_000n, [D]: 0n },
    [tUSDC.a]: { [A]: 1_000_000n },
  };
  const cfgOf: Record<string, bigint> = { [A]: (1n << 5n) | 1n | (1n << 1n), [B]: 1n << 2n, [C]: (1n << 5n) | (1n << 2n), [D]: 0n };
  const transfers: MockLog[] = [A, B, C, D, '0x' + '0'.repeat(40)].map((u, i) => ({
    address: tSUSDE.a, blockNumber: 200 + i, logIndex: 0, topics: [EV.erc20Transfer.hash, toTopic(addr(0)), toTopic(u)], data: encodeAbi(['uint256'], [1n]),
  }));
  const m = createMockRpc({
    logs: (f) => filterLogs(transfers, f),
    code: (a, b) => (a === tSUSDE.a && typeof b === 'number' && b >= 150 ? '0x6080' : '0x'),
    call: (to, data, block) => {
      assert.equal(block, S);
      const s = sel(data);
      const entry = tok.get(to);
      if (to === POOL && s === E3_FN.getReservesList.hash) return encodeAbi(['address[]'], [[USDC, USDT, SUSDE]]);
      if (to === ORACLE && s === E3_FN.BASE_CURRENCY_UNIT.hash) return encodeAbi(['uint256'], [100_000_000n]);
      if (to === ORACLE && s === E3_FN.getAssetsPrices.hash) return encodeAbi(['uint256[]'], [[tUSDC.px, tUSDT.px, tSUSDE.px]]);
      if (to === POOL && s === FN.getReserveData.hash) {
        const a = args(['address'], data)[0] as string;
        const t = tok.get(a)!;
        return reserveData({ cfg: config({ ltv: 9000, lt: 9200, dec: t.dec }), varRate: 0n, ts: 0, id: t.id, aToken: t.a, vDebt: t.v, strat: STRAT });
      }
      if (entry && s === E3_FN.symbol.hash) return encodeAbi(['string'], [entry.sym]);
      if (entry && s === FN.decimals.hash) return encodeAbi(['uint8'], [BigInt(entry.dec)]);
      if (to === POOL && s === E3_FN.getEModeCategoryLabel.hash) return encodeAbi(['string'], [(args(['uint8'], data)[0] as bigint) === 2n ? 'sUSDe Stablecoins' : '']);
      if (to === POOL && s === E3_FN.getEModeCategoryCollateralConfig.hash) return encodeAbi(['(uint16,uint16,uint16)'], [[9000n, 9200n, 10300n]]);
      if (to === POOL && s === E3_FN.getEModeCategoryCollateralBitmap.hash) return encodeAbi(['uint128'], [(args(['uint8'], data)[0] as bigint) === 2n ? 1n << 2n : 0n]);
      if (to === POOL && s === E3_FN.getEModeCategoryBorrowableBitmap.hash) return encodeAbi(['uint128'], [(args(['uint8'], data)[0] as bigint) === 2n ? 3n : 0n]);
      if (to === POOL && s === E3_FN.getUserConfiguration.hash) return encodeAbi(['(uint256)'], [[cfgOf[args(['address'], data)[0] as string]!]]);
      if (to === POOL && s === E3_FN.getUserEMode.hash) return encodeAbi(['uint256'], [(args(['address'], data)[0] as string) === A ? 2n : 0n]);
      if (to === POOL && s === E3_FN.getUserAccountData.hash) return encodeAbi(['uint256', 'uint256', 'uint256', 'uint256', 'uint256', 'uint256'], [1_200_100_000_000n, 500_000_000_000n, 0n, 9200n, 9000n, 22n * 10n ** 17n]);
      if (s === FN.balanceOf.hash) return encodeAbi(['uint256'], [bal[to]?.[args(['address'], data)[0] as string] ?? 0n]);
      return { error: { code: -32000, message: `unexpected ${to} ${s}` } };
    },
  });
  const c = client(m);
  const { reserves, baseUnit } = await readReservesAt(c, POOL, ORACLE, S);
  assert.deepEqual(reserves.map((r) => [r.symbol, r.usd_yielding, r.in_task_list]), [['USDC', false, false], ['USDT', false, false], ['sUSDe', true, true]]);
  const emodes = await readEModesAt(c, POOL, S, reserves);
  assert.deepEqual(emodes.map((e) => [e.id, e.label, e.collateral_symbols, e.borrowable_symbols, e.ethena]), [[2, 'sUSDe Stablecoins', ['sUSDe'], ['USDC', 'USDT'], true]]);
  const res = await pullE3Positions(c, { pool: POOL, block: S, reserves, baseUnit, emodes, scanFloor: 100, salt: { salt: 'test', source: 'dev' } });
  assert.equal(res.stats.deploy_blocks.sUSDe, 150);
  assert.equal(res.stats.candidates, 4, 'the zero address is not a candidate');
  assert.equal(res.stats.holders_with_balance, 3);
  assert.equal(res.stats.with_usd_yielding_collateral_flag, 2, 'B holds sUSDe without the collateral flag');
  assert.equal(res.rows.length, 1, 'C has $500 of USDT debt, under the $1,000 floor');
  const r = res.rows[0]!;
  assert.equal(r.user, A);
  assert.equal(r.venue_id, `aave-v3:1:${USDC}`);
  assert.equal(r.debt_asset, 'USDC');
  assert.equal(r.collateral, 'sUSDe');
  assert.equal(r.size_usd, 5_000);
  assert.equal(r.usdc_debt_usd, 5_000);
  assert.equal(r.collateral_usd, 12_000 + 1, 'sUSDe 10,000 × $1.20 plus 1 aUSDC (collateral flag on reserve 0)');
  assert.equal(r.ltv, 5_000 / 12_001);
  assert.equal(r.lltv_or_lt, 0.92);
  assert.equal(r.health_factor, 2.2);
  assert.equal(r.emode_id, 2);
  assert.equal(r.emode_ethena, true);
  assert.ok(r.collateral_check_rel < 1e-12);
  assert.match(r.position_key, /^EV-3:aave:aave-v3:1:0xa0b8.*:[0-9a-f]{64}$/);
  assert.equal(res.stats.totals.debt_usd, 5_000);
});

// ---------------------------------------------------------------------------------------------------------------
// Exploit resolver
// ---------------------------------------------------------------------------------------------------------------

function exploitChain(o: { txTo?: string; amountOft?: bigint } = {}) {
  const K = E3_EXPLOIT_KIT;
  const REPORTED_BLOCK = 24_908_282;
  const tsOf = (b: number) => K.reportedTs + 12 * (b - REPORTED_BLOCK);
  const ATTACKER = addr(0xbad);
  const TX = '0x' + 'ab'.repeat(32);
  const amount = 116_500n * 10n ** 18n;
  const logs: MockLog[] = [
    { address: K.rseth, blockNumber: REPORTED_BLOCK + 3, logIndex: 7, transactionIndex: 12, transactionHash: TX, topics: [EV.erc20Transfer.hash, toTopic(K.rsethOftAdapter), toTopic(ATTACKER)], data: encodeAbi(['uint256'], [amount]) },
    { address: K.rseth, blockNumber: REPORTED_BLOCK + 40, logIndex: 1, transactionIndex: 2, topics: [EV.erc20Transfer.hash, toTopic(K.rsethOftAdapter), toTopic(addr(0x5))], data: encodeAbi(['uint256'], [4_500n * 10n ** 18n]) },
  ];
  const m = createMockRpc({
    blockTimestamp: tsOf, logs: (f) => filterLogs(logs, f),
    code: (a) => ([K.rseth, K.rsethOftAdapter, K.layerZeroEndpointV2] as string[]).includes(a) ? '0x6080' : '0x',
    call: (to, data) => {
      const s = sel(data);
      if (to === K.rseth && s === E3_FN.symbol.hash) return encodeAbi(['string'], ['rsETH']);
      if (to === K.rsethOftAdapter && s === E3_FN.token.hash) return encodeAbi(['address'], [K.rseth]);
      if (to === K.rsethOftAdapter && s === E3_FN.endpoint.hash) return encodeAbi(['address'], [K.layerZeroEndpointV2]);
      return { error: { code: -32000, message: 'unexpected' } };
    },
  });
  const tx = { hash: TX, from: addr(0xe1), to: o.txTo ?? K.layerZeroEndpointV2, input: E3_FN.lzReceive.hash + '00'.repeat(64), blockNumber: '0x' + (REPORTED_BLOCK + 3).toString(16), transactionIndex: '0xc' };
  const rc = {
    status: '0x1',
    logs: [
      { address: K.layerZeroEndpointV2, topics: [E3_EV.lzPacketDelivered.hash], data: encodeAbi(['(uint32,bytes32,uint64)', 'address'], [[30_101n, '0x' + '11'.repeat(32), 9n], K.rsethOftAdapter]), logIndex: '0x8' },
      { address: K.rsethOftAdapter, topics: [E3_EV.lzOFTReceived.hash, '0x' + '22'.repeat(32), toTopic(ATTACKER)], data: encodeAbi(['uint32', 'uint256'], [30_101n, o.amountOft ?? amount]), logIndex: '0x9' },
    ],
  };
  const fetch: FetchLike = async (url, init) => {
    const body = JSON.parse(init.body) as { id: number; method: string }[] | { id: number; method: string };
    const reqs = Array.isArray(body) ? body : [body];
    if (reqs.every((r) => r.method === 'eth_getTransactionByHash' || r.method === 'eth_getTransactionReceipt')) {
      const out = reqs.map((r) => ({ jsonrpc: '2.0', id: r.id, result: r.method === 'eth_getTransactionByHash' ? tx : rc }));
      const text = JSON.stringify(Array.isArray(body) ? out : out[0]);
      return { ok: true, status: 200, json: async () => JSON.parse(text) as unknown, text: async () => text };
    }
    return m.fetch(url, init);
  };
  return { c: createRpcClient({ url: 'mock://x', fetch, sleep: async () => {} }), REPORTED_BLOCK, TX, ATTACKER, amount };
}

test('resolveExploit: the adapter release through EndpointV2.lzReceive, with PacketDelivered and OFTReceived', async () => {
  const x = exploitChain();
  const ev = await resolveExploit(x.c);
  assert.equal(ev.reported.block, x.REPORTED_BLOCK);
  assert.equal(ev.block, x.REPORTED_BLOCK + 3);
  assert.equal(ev.ts, E3_EXPLOIT_KIT.reportedTs + 36);
  assert.equal(ev.tx_hash, x.TX);
  assert.equal(ev.tx_index, 12);
  assert.equal(ev.release.to, x.ATTACKER);
  assert.equal(ev.release.amount_raw, x.amount);
  assert.equal(ev.large_releases.length, 1, 'the 4,500 rsETH transfer is under EXPLOIT_MIN_RSETH');
  assert.equal(ev.packet.src_eid, 30_101);
  assert.equal(ev.oft_received.to, x.ATTACKER);
  assert.ok(ev.checks.every((k) => k.ok));
  await assert.rejects(resolveExploit(exploitChain({ txTo: addr(0x42) }).c), /not EndpointV2/);
  await assert.rejects(resolveExploit(exploitChain({ amountOft: 1n }).c), /OFTReceived amount/);
});

// ---------------------------------------------------------------------------------------------------------------
// Calls helpers, calm grid, queue walk
// ---------------------------------------------------------------------------------------------------------------

test('blockAtOrBefore and deployBlock: binary searches checked on chain, not on the slot estimate', async () => {
  // irregular block times: 12 s with every 10th slot missed (24 s gaps)
  const tsOf = (b: number) => 1_000_000 + 12 * b + 12 * Math.floor(b / 10);
  const m = createMockRpc({ blockTimestamp: tsOf, code: (_a, b) => (typeof b === 'number' && b >= 4_321 ? '0x60' : '0x') });
  const c = client(m);
  for (const target of [tsOf(5_000), tsOf(5_000) + 5, tsOf(9_999) - 1, tsOf(123)]) {
    const r = await blockAtOrBefore(c, target, { block: 100, ts: tsOf(100) });
    assert.ok(tsOf(r.number) <= target && tsOf(r.number + 1) > target, `ts ${target}`);
  }
  assert.equal(await deployBlock(c, addr(1), 1, 9_000), 4_321);
});

test('callAt: each call at its own block; a revert is { ok: false }', async () => {
  const m = createMockRpc({ call: (_to, _d, block) => (block === 3 ? { error: { code: 3, message: 'execution reverted' } } : encodeAbi(['uint256'], [BigInt(block as number)])) });
  const r = await callAt(client(m), [1, 2, 3].map((b) => ({ to: addr(9), sig: FN.totalSupply.sig, returns: ['uint256'], block: b })));
  assert.deepEqual(r.map((x) => (x.ok ? x.values[0] : 'err')), [1n, 2n, 'err']);
  assert.deepEqual(m.requests.map((q) => (q.params as unknown[])[1]), ['0x1', '0x2', '0x3']);
});

test('calmTargets: 30 UTC midnights before the start day and 24 top-of-hour points before start', () => {
  const start = Date.parse('2026-04-18T17:35:35Z') / 1000;
  const t = calmTargets(start);
  const daily = t.filter((x) => x.grid === 'daily');
  const hourly = t.filter((x) => x.grid === 'hourly');
  assert.equal(daily.length, 30);
  assert.equal(hourly.length, 24);
  assert.equal(new Date(daily[0]!.ts * 1000).toISOString(), '2026-03-19T00:00:00.000Z');
  assert.equal(new Date(daily[29]!.ts * 1000).toISOString(), '2026-04-17T00:00:00.000Z');
  assert.equal(new Date(hourly[0]!.ts * 1000).toISOString(), '2026-04-17T18:00:00.000Z');
  assert.equal(new Date(hourly[23]!.ts * 1000).toISOString(), '2026-04-18T17:00:00.000Z');
  assert.ok(t.every((x) => x.ts < start));
  const exact = calmTargets(Date.parse('2026-04-18T17:00:00Z') / 1000);
  assert.equal(new Date(exact[exact.length - 1]!.ts * 1000).toISOString(), '2026-04-18T16:00:00.000Z', 'a start on the hour excludes itself');
});

test('queueWalk: per market min(vault supply, market liquidity), liquidity floored at 0', () => {
  const m = (id: string, supply: bigint, tsa: bigint, tba: bigint) => ({
    id, withdrawIndex: Number(id), supplyIndex: null, cap: 0n, enabled: true, removableAt: 0n, supplyShares: 0n, supplyAssets: supply,
    marketTotalSupplyAssets: tsa, marketTotalBorrowAssets: tba, marketLastUpdate: 0n, params: { loanToken: '', collateralToken: '', oracle: '', irm: '', lltv: 0n }, idle: false,
  });
  const s = { markets: [m('0', 100n, 1_000n, 950n), m('1', 30n, 1_000n, 0n), m('2', 10n, 5n, 7n)] } as unknown as MetaMorphoVaultState;
  const q = queueWalk(s);
  assert.deepEqual(q.markets.map((x) => x.withdrawable), [50n, 30n, 0n]);
  assert.equal(q.total, 80n);
});

test('rng: deterministic', () => {
  const a = rng(7);
  const b = rng(7);
  for (let i = 0; i < 5; i++) assert.equal(a(), b());
});

// ---------------------------------------------------------------------------------------------------------------
// Cross-check
// ---------------------------------------------------------------------------------------------------------------

test('crossCheck: re-reads each sample on an endpoint other than the serving one and compares exactly', async () => {
  const value = (host: string) => (host === 'b' ? 41n : 42n);
  const mk = (host: string) => createMockRpc({ call: () => encodeAbi(['uint256'], [value(host)]) });
  const net = createMockNetwork({ a: mk('a'), b: mk('b') });
  const pool = createPublicPool({
    fetch: net, sleep: async () => {},
    endpoints: [
      { url: 'mock://a', maxBatch: 10, maxLogRange: 1_000, maxConcurrent: 1, logs: true, note: '' },
      { url: 'mock://b', maxBatch: 10, maxLogRange: 1_000, maxConcurrent: 1, logs: true, note: '' },
    ],
    routes: { '*': ['a', 'b'] },
  });
  const sample = { table: 't', column: 'x', key: 'k', call: { to: addr(5), sig: FN.totalSupply.sig, returns: ['uint256'], block: 10 }, pick: [0], stored: 42n };
  const cache = { dir: '', counters: { hits: 0, misses: 0, writes: 0, write_errors: 0, corrupt: 0 }, get: () => ({ result: '0x', host: 'a' }), put: () => true };
  const r = await crossCheck(pool, [sample], { cache, prefer: ['a', 'b'] });
  assert.equal(r[0]!.served_by, 'a');
  assert.equal(r[0]!.checked_on, 'b', 'never the serving host');
  assert.equal(r[0]!.checked, 41n);
  assert.equal(r[0]!.match, false);
  const r2 = await crossCheck(pool, [sample], { cache: { ...cache, get: () => ({ result: '0x', host: 'b' }) }, prefer: ['a', 'b'] });
  assert.equal(r2[0]!.checked_on, 'a');
  assert.equal(r2[0]!.match, true);
});
