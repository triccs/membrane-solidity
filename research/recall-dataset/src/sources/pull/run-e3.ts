// E3 (EV-3) live pull: resolves the EV-3 window on chain and writes the E3 chain tables under data/chain/e3/ (spec §5 E3
// row and EV-3 window rule, §6.2 pool and vault rows, §4.6 rate-scenario inputs, §8.1 (b), §11 steps 3 and 5).
//
//   NODE_USE_ENV_PROXY=1 node --experimental-strip-types --no-warnings src/sources/pull/run-e3.ts [--out=DIR] [--created-at=ISO]
//                                                                         [--only=util,reserve,flows,positions,prices,metamorpho,calm,susde,crosscheck]
//   (npm run pull:e3). FORK_URL / RECORDER_RPC_URL select a keyed endpoint (never printed); otherwise the public pool.
//
// Every value is an eth_call / eth_getLogs / header read pinned to a block; every contract is checked on chain (code +
// identity read) before use; re-runs are served from the response cache (.cache/rpc). Tables go through writeChainTable
// only (sorted, provenance with hosts, request counts and cache hits).

import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { canonicalCheck, chainDir, diffReport, sumReports, writeChainTable, type ChainRow, type ChainTableMeta } from '../chainStore.ts';
import { aaveVenueId } from '../events.ts';
import { clientFromEnv, describeClient, type RpcClient, type RpcReport } from '../rpc.ts';
import { resolveSalt } from '../util.ts';
import { AAVE_FLOW_COLUMNS, decodeReserveData, pullAaveFlowRows, pullAaveReserveStates, RESERVE_DATA_LEGACY, STABLE_ASSET_USD, type AaveReserveSeriesRef } from './aave.ts';
import { mustVerifyContracts, sameAddress, type ContractCheck } from './common.ts';
import { MM_FN, WALK_BASIS_STORED } from './metamorpho.ts';
import { FN } from './selectors.ts';
import { pullSusdeCooldown, pullSusdeCooldownHistory } from './susde.ts';
import { blockAtOrBefore, blockTimes, callAt, deployBlock, mustAt, rng } from './e3/calls.ts';
import { pullCalmHistory } from './e3/calm.ts';
import {
  CROSSCHECK_MIN_SAMPLES, CROSSCHECK_SEED, CURVE_USDE_USDC, E3_CHAIN_ID, E3_EXPLOIT_KIT, E3_FIRST_EVENTS_S, E3_HOURLY_STEP_BLOCKS, E3_KIT,
  E3_SPEC_ESTIMATES, E3_USDC_GRID_STEP_BLOCKS, E3_WINDOW_PAD_BLOCKS, EV3_END_FALLBACK_TOLERANCE_S, EV3_END_RUN_S, EV3_END_TOLERANCE_SENSITIVITY_S, SUSDS,
  USD_YIELDING_EXACT,
} from './e3/constants.ts';
import { pullConfigEvents } from './e3/config.ts';
import { crossCheck, type CrossSample } from './e3/crosscheck.ts';
import { resolveExploit } from './e3/exploit.ts';
import { pullE3MetaMorpho } from './e3/metamorpho.ts';
import { pullE3Positions, readEModesAt, readReservesAt, reserveRows } from './e3/positions.ts';
import { chooseUnderlyingPool, E3_UNDERLYING_POOL_RULE, pullUnderlyingPrices, UNDERLYING_PRICE_COLUMNS, UNDERLYING_SAMPLE_NOTE, vaultRefs } from './e3/prices.ts';
import { USDE_MID_RULE } from './e1/curveE1.ts';
import { E3_FN } from './e3/selectors.ts';
import { dailyUtilization, resolveEndRule, scanEv3, type EndRuleResult, type UtilPoint } from './e3/utilization.ts';

const STEPS = ['util', 'reserve', 'flows', 'positions', 'prices', 'metamorpho', 'calm', 'susde', 'crosscheck'] as const;
type Step = (typeof STEPS)[number];

/** Lower bound for aToken / sUSDe deploy-block searches: Morpho Blue's deploy block (Jan 2024) predates no Core PT reserve; Aave v3 Core went live earlier, so use block 16,000,000 (Nov 2022), before Aave v3 Ethereum. A search floor only: the deploy block itself is found on chain. */
export const E3_DEPLOY_SEARCH_FLOOR = 16_000_000;

/** Reporting threshold for "large" USDC withdrawals in the run summary (a choice; reporting only, no table depends on it). */
export const LARGE_WITHDRAW_USD = 50_000_000;

const iso = (ts: number) => new Date(ts * 1000).toISOString().replace('.000Z', 'Z');

function parseArgs(argv: readonly string[]): Record<string, string> {
  const o: Record<string, string> = {};
  for (const a of argv) {
    const m = /^--([a-z-]+)(?:=(.*))?$/.exec(a);
    if (m) o[m[1]!] = m[2] ?? 'true';
  }
  return o;
}

interface Ctx {
  c: RpcClient; out: string; createdAt: string; log: (m: string) => void; written: Record<string, number>;
}

/** Provenance note on a table whose RPC counts are a stage shared with other tables (chainStore.sumReports). */
export const RPC_SHARED_STAGE_NOTE = 'endpoints / requests / cache_hits / cache_misses = the client counters of the read stage(s) that built this table; a stage shared by several tables is counted in each.';

/** Writes one table. `rpc` is a RpcReport (the reads that built it), or the stats() mark before its own reads. */
function write(ctx: Ctx, name: string, rows: readonly Record<string, unknown>[], meta: Omit<ChainTableMeta, 'created_at'>, before: RpcReport, shared = false) {
  const rpc = shared ? before : diffReport(before, ctx.c.stats());
  const notes = shared ? [...(meta.notes ?? []), RPC_SHARED_STAGE_NOTE] : meta.notes;
  const e = writeChainTable(ctx.out, name, rows as unknown as ChainRow[], { ...meta, notes, created_at: ctx.createdAt, rpc });
  ctx.written[name] = e.rows;
  ctx.log(`e3: wrote ${e.file} (${e.rows} rows, ${e.bytes} bytes${e.gzip ? ', gzip' : ''}, cache hits ${e.cache_hits})`);
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  const only = args.only ? new Set(args.only.split(',') as Step[]) : new Set<Step>(STEPS);
  for (const s of only) if (!STEPS.includes(s)) throw new Error(`run-e3: unknown step ${s}`);
  const log = (m: string) => process.stderr.write(m + '\n');
  const c = clientFromEnv(process.env, { log });
  const ctx: Ctx = { c, out: args.out ?? chainDir('e3'), createdAt: args['created-at'] ?? new Date().toISOString(), log, written: {} };
  log(`e3: client ${describeClient(c)}; out ${ctx.out}`);
  const summary: Record<string, unknown> = { client: describeClient(c) };

  // ---- 0. start block: the exploit ------------------------------------------------------------------------------
  let before = c.stats();
  const ex = await resolveExploit(c);
  const S = ex.block;
  const St = ex.ts;
  log(`e3: exploit block ${S} (${iso(St)}), tx ${ex.tx_hash} index ${ex.tx_index}`);

  // ---- 1. contracts at the start block --------------------------------------------------------------------------
  const pool = E3_KIT.pool;
  const [prov, rev] = await callAt(c, [
    { to: pool, sig: E3_FN.ADDRESSES_PROVIDER.sig, returns: ['address'], block: S },
    { to: pool, sig: E3_FN.POOL_REVISION.sig, returns: ['uint256'], block: S },
  ]);
  const provider = (mustAt(prov!, 'ADDRESSES_PROVIDER')[0] as string).toLowerCase();
  const [pp, po, pm, pc] = await callAt(c, [
    { to: provider, sig: E3_FN.getPool.sig, returns: ['address'], block: S },
    { to: provider, sig: E3_FN.getPriceOracle.sig, returns: ['address'], block: S },
    { to: provider, sig: E3_FN.getMarketId.sig, returns: ['string'], block: S },
    { to: provider, sig: E3_FN.getPoolConfigurator.sig, returns: ['address'], block: S },
  ]);
  const configurator = (mustAt(pc!, 'getPoolConfigurator')[0] as string).toLowerCase();
  if (!sameAddress(mustAt(pp!, 'getPool')[0], pool)) throw new Error('run-e3: provider.getPool() is not the kit pool');
  const oracle = (mustAt(po!, 'getPriceOracle')[0] as string).toLowerCase();
  const [rdUsdc, rdUsdt] = await callAt(c, [
    { to: pool, sig: FN.getReserveData.sig, args: [E3_KIT.usdc], returns: [RESERVE_DATA_LEGACY], block: S },
    { to: pool, sig: FN.getReserveData.sig, args: [E3_KIT.usdt], returns: [RESERVE_DATA_LEGACY], block: S },
  ]);
  const usdcRd = decodeReserveData(mustAt(rdUsdc!, 'getReserveData(USDC)'));
  const usdtRd = decodeReserveData(mustAt(rdUsdt!, 'getReserveData(USDT)'));
  const underlyingIs = (asset: string) => (v: unknown[]) => (sameAddress(v[0], asset) ? true as const : `UNDERLYING_ASSET_ADDRESS() = ${String(v[0])}`);
  const checks: ContractCheck[] = await mustVerifyContracts(c, [
    { address: pool, identity: { sig: E3_FN.ADDRESSES_PROVIDER.sig, returns: ['address'] }, expect: (v) => (sameAddress(v[0], provider) ? true : 'provider') },
    { address: E3_KIT.aEthUSDC, identity: { sig: E3_FN.UNDERLYING_ASSET_ADDRESS.sig, returns: ['address'] }, expect: underlyingIs(E3_KIT.usdc) },
    { address: E3_KIT.variableDebtEthUSDC, identity: { sig: E3_FN.UNDERLYING_ASSET_ADDRESS.sig, returns: ['address'] }, expect: underlyingIs(E3_KIT.usdc) },
    { address: usdtRd.aTokenAddress, identity: { sig: E3_FN.UNDERLYING_ASSET_ADDRESS.sig, returns: ['address'] }, expect: underlyingIs(E3_KIT.usdt) },
    { address: usdtRd.variableDebtTokenAddress, identity: { sig: E3_FN.UNDERLYING_ASSET_ADDRESS.sig, returns: ['address'] }, expect: underlyingIs(E3_KIT.usdt) },
    { address: E3_KIT.usdc, identity: { sig: E3_FN.symbol.sig, returns: ['string'] }, expect: (v) => (v[0] === 'USDC' ? true : `symbol ${String(v[0])}`) },
    { address: E3_KIT.usdt, identity: { sig: E3_FN.symbol.sig, returns: ['string'] }, expect: (v) => (v[0] === 'USDT' ? true : `symbol ${String(v[0])}`) },
    { address: usdcRd.interestRateStrategyAddress, identity: { sig: FN.getInterestRateDataBps.sig, args: [E3_KIT.usdc], returns: ['(uint16,uint32,uint32,uint32)'] } },
    { address: configurator, identity: { sig: E3_FN.CONFIGURATOR_REVISION.sig, returns: ['uint256'] } },
    { address: oracle, identity: { sig: E3_FN.BASE_CURRENCY_UNIT.sig, returns: ['uint256'] }, expect: (v) => (v[0] === 100_000_000n ? true : `BASE_CURRENCY_UNIT ${String(v[0])}`) },
    { address: E3_KIT.susde, identity: { sig: E3_FN.asset.sig, returns: ['address'] }, expect: (v) => (sameAddress(v[0], E3_KIT.usde) ? true : `asset ${String(v[0])}`) },
    { address: SUSDS, identity: { sig: E3_FN.symbol.sig, returns: ['string'] }, expect: (v) => (v[0] === 'sUSDS' ? true : `symbol ${String(v[0])}`) },
    { address: CURVE_USDE_USDC, identity: { sig: E3_FN.coins.sig, args: [0n], returns: ['address'] }, expect: (v) => (sameAddress(v[0], E3_KIT.usde) ? true : `coins(0) ${String(v[0])}`) },
    { address: CURVE_USDE_USDC, identity: { sig: E3_FN.coins.sig, args: [1n], returns: ['address'] }, expect: (v) => (sameAddress(v[0], E3_KIT.usdc) ? true : `coins(1) ${String(v[0])}`) },
  ], S);
  if (!sameAddress(usdcRd.aTokenAddress, E3_KIT.aEthUSDC) || !sameAddress(usdcRd.variableDebtTokenAddress, E3_KIT.variableDebtEthUSDC)) {
    throw new Error('run-e3: USDC reserve tokens differ from the spec address kit');
  }
  const [dUsdc, dUsdt, dUsde] = await callAt(c, [E3_KIT.usdc, E3_KIT.usdt, E3_KIT.usde].map((a) => ({ to: a, sig: FN.decimals.sig, returns: ['uint8'], block: S })));
  const decUsdc = Number(mustAt(dUsdc!, 'USDC decimals')[0] as bigint);
  const decUsdt = Number(mustAt(dUsdt!, 'USDT decimals')[0] as bigint);
  const decUsde = Number(mustAt(dUsde!, 'USDe decimals')[0] as bigint);
  const poolRevision = Number(mustAt(rev!, 'POOL_REVISION')[0] as bigint);
  summary.contracts = { provider, oracle, configurator, market_id: mustAt(pm!, 'getMarketId')[0], pool_revision: poolRevision, usdc_strategy: usdcRd.interestRateStrategyAddress.toLowerCase(), decimals: { usdc: decUsdc, usdt: decUsdt, usde: decUsde } };

  // ---- 2. utilization at every state-changing block; the EV-3 end rule ----------------------------------------
  const usdcRef = { pool, asset: E3_KIT.usdc, variableDebtToken: E3_KIT.variableDebtEthUSDC };
  const scan = await scanEv3(c, usdcRef, { from: S - E3_WINDOW_PAD_BLOCKS, startBlock: S, padAfterEnd: E3_WINDOW_PAD_BLOCKS, log });
  const frontier = { block: scan.scanned.to, ts: scan.scanned.to_ts };
  const strictResolved = scan.rule.status === 'resolved';
  let rule: Extract<EndRuleResult, { status: 'resolved' }>;
  if (scan.rule.status === 'resolved') rule = scan.rule;
  else {
    const fb = resolveEndRule(scan.points, { startBlock: S, frontier, toleranceS: EV3_END_FALLBACK_TOLERANCE_S });
    if (fb.status !== 'resolved') throw new Error(`run-e3: neither the strict rule nor the ${EV3_END_FALLBACK_TOLERANCE_S} s fallback resolved by block ${frontier.block}`);
    rule = fb;
  }
  const sensitivity = EV3_END_TOLERANCE_SENSITIVITY_S.map((t) => {
    const r = resolveEndRule(scan.points, { startBlock: S, frontier, toleranceS: t });
    return r.status === 'resolved' ? { tolerance_s: t, end: r.end.block, end_iso: iso(r.end.ts), ignored: r.ignored_excursions, longest_ignored_s: r.longest_ignored_s } : { tolerance_s: t, end: null, status: r.status };
  });
  const END = rule.end.block;
  const windowFrom = S - E3_WINDOW_PAD_BLOCKS;
  const windowTo = END + E3_WINDOW_PAD_BLOCKS;
  const runUntil = await blockAtOrBefore(c, rule.run_until_ts, { block: END, ts: rule.end.ts });
  const pts = scan.points.filter((p) => p.block >= windowFrom && p.block <= windowTo);
  const inEvent = pts.filter((p) => p.block >= S && p.block <= END);
  const above = inEvent.filter((p) => !p.below);
  const tsMap = new Map<number, number>(pts.map((p) => [p.block, p.ts]));
  tsMap.set(S, St);
  const afterStart = scan.points.filter((p) => p.block >= S);
  const lockStats = {
    rule_used: strictResolved ? 'strict' : `fallback_tolerance_${EV3_END_FALLBACK_TOLERANCE_S}s`,
    strict: strictResolved ? { status: 'resolved', end: END } : { status: 'unresolved', scanned_to: frontier.block, scanned_to_iso: iso(frontier.ts), scanned_days: (frontier.ts - St) / 86_400 },
    tolerance_sensitivity: sensitivity,
    onset_block: rule.onset.block, onset_ts: rule.onset.ts, onset_iso: iso(rule.onset.ts), onset_utilization: rule.onset.utilization,
    end_block: END, end_ts: rule.end.ts, end_iso: iso(rule.end.ts), end_utilization: rule.end.utilization, run_until_ts: rule.run_until_ts, run_until_block: runUntil.number,
    ignored_excursions_in_run: rule.ignored_excursions, longest_ignored_excursion_s: rule.longest_ignored_s,
    broken_runs_before_end: rule.broken_runs, points_in_window: pts.length, points_scanned: scan.points.length, pre_event_reads: scan.pre_event_reads,
    points_start_to_end: inEvent.length, points_at_or_above_optimal: above.length,
    max_utilization: Math.max(...inEvent.map((p) => p.utilization)),
    first_util_ge_0_999: inEvent.find((p) => p.utilization >= 0.999)?.block ?? null,
    last_util_ge_0_999: [...inEvent].reverse().find((p) => p.utilization >= 0.999)?.block ?? null,
    optimal_bps_values: [...new Set(scan.points.map((p) => p.optimal_bps))], strategies: [...new Set(scan.points.map((p) => p.strategy))],
    rdu_rate_mismatches: scan.points.filter((p) => p.rdu_rate_match === false).length,
  };
  const daily = dailyUtilization(afterStart, frontier.ts);
  const endDay = iso(rule.end.ts).slice(0, 10);
  const relapseDays = daily.filter((d) => (d.day as string) > endDay && (d.above_optimal_share as number) >= 0.5).map((d) => `${d.day as string} ${(100 * (d.above_optimal_share as number)).toFixed(0)}%`);
  (lockStats as Record<string, unknown>).days_after_end_mostly_above_optimal = relapseDays;
  summary.window = { start: S, start_ts: St, start_iso: iso(St), end: END, end_ts: rule.end.ts, end_iso: iso(rule.end.ts), from: windowFrom, to: windowTo, lock: lockStats };
  log(`e3: lock onset ${rule.onset.block} (${iso(rule.onset.ts)}); END ${END} (${iso(rule.end.ts)}, ${lockStats.rule_used}); window ${windowFrom}-${windowTo}`);
  if (only.has('util')) {
    // usdc_utilization and usdc_utilization_daily are both built from the scan (one stage; each carries its counts)
    const utilStage = diffReport(before, c.stats());
    write(ctx, 'usdc_utilization', pts.map(utilRow), {
      sortKey: 'block', blocks: { from: windowFrom, to: windowTo }, puller: 'src/sources/pull/e3/utilization.ts',
      labels: { proxy: 'none: every row is eth_call at its block', utilization: 'borrowUsageRatio = debt/(vub+debt) (strategy definition)', below: 'debt·1e4 < optimal_bps·(vub+debt), exact' },
      notes: [
        'kind=event: every block with a USDC ReserveDataUpdated log (every reserve state change emits one); kind=pre_event/frontier/run_end_check: confirmation reads where the interest-drift bound reached optimal (utilization.ts).',
        `EV-3 END (constants.ts EV3_END_RUN_S=${EV3_END_RUN_S}, ${lockStats.rule_used}): onset ${rule.onset.block}, end ${END}, ${rule.broken_runs} broken runs before it.`,
      ],
    }, utilStage, true);
    write(ctx, 'usdc_utilization_daily', daily, {
      sortKey: 'day', blocks: { from: S, to: frontier.block }, puller: 'src/sources/pull/e3/utilization.ts',
      labels: { above_optimal_s: 'time at or above optimalUsageRatio, step function over state-changing blocks (drift ignored)', scope: `start to the end of the strict-rule scan (${frontier.block})` },
      notes: [
        strictResolved ? 'strict rule resolved' : `strict rule unresolved through ${iso(frontier.ts)}: see above_optimal_s per day`,
        `days after END (${endDay}) with ≥ 50% of the day at or above optimal: ${relapseDays.join(', ') || 'none'}`,
      ],
    }, utilStage, true);
  }

  // ---- 3. reserve_state: USDC every 25 blocks + first-6h events; USDT hourly --------------------------------
  before = c.stats(); // the grid headers below are read for reserve_state (and reused by later tables)
  const usdcSeries: AaveReserveSeriesRef = { venueId: aaveVenueId(E3_CHAIN_ID, E3_KIT.usdc), pool, asset: E3_KIT.usdc, aToken: E3_KIT.aEthUSDC, variableDebtToken: E3_KIT.variableDebtEthUSDC, oracle, decimals: decUsdc };
  const usdtSeries: AaveReserveSeriesRef = { venueId: aaveVenueId(E3_CHAIN_ID, E3_KIT.usdt), pool, asset: E3_KIT.usdt, aToken: usdtRd.aTokenAddress.toLowerCase(), variableDebtToken: usdtRd.variableDebtTokenAddress.toLowerCase(), oracle, decimals: decUsdt };
  const grid = (step: number) => {
    const out: number[] = [];
    for (let b = S - Math.floor(E3_WINDOW_PAD_BLOCKS / step) * step; b <= windowTo; b += step) out.push(b);
    return out;
  };
  const usdcGrid = grid(E3_USDC_GRID_STEP_BLOCKS);
  const firstEvents = pts.filter((p) => p.kind === 'event' && p.block >= S && p.ts < St + E3_FIRST_EVENTS_S).map((p) => p.block);
  const hourly = grid(E3_HOURLY_STEP_BLOCKS);
  const need = [...new Set([...usdcGrid, ...firstEvents, ...hourly])].filter((b) => !tsMap.has(b));
  for (const [b, t] of await blockTimes(c, need)) tsMap.set(b, t);
  if (only.has('reserve')) {
    const gridSet = new Set(usdcGrid);
    const evSet = new Set(firstEvents);
    const usdcPts = await pullAaveReserveStates(c, usdcSeries, [...new Set([...usdcGrid, ...firstEvents])], tsMap);
    const usdtPts = await pullAaveReserveStates(c, usdtSeries, hourly, tsMap);
    const evInfo = new Map(pts.filter((p) => p.kind === 'event').map((p) => [p.block, p]));
    const txRange = (b: number) => { const e = evInfo.get(b); return e && e.tx_index_min !== null ? `${e.tx_index_min}-${e.tx_index_max}` : null; };
    const rows = [
      ...usdcPts.map((p) => ({ ...p.row, tx_index_range: txRange(p.block), kind: gridSet.has(p.block) && evSet.has(p.block) ? 'grid+event' : gridSet.has(p.block) ? 'grid' : 'event', ...p.extra })),
      ...usdtPts.map((p) => ({ ...p.row, kind: 'hourly', ...p.extra })),
    ];
    write(ctx, 'reserve_state', rows, {
      sortKey: ['venue_id', 'block'], blocks: { from: windowFrom, to: windowTo }, puller: 'src/sources/pull/aave.ts',
      labels: {
        usd_assumption: `STABLE_ASSET_USD=${STABLE_ASSET_USD} (aave.ts): USD columns = token units × 1; oracle_px_usd holds the AaveOracle price; *_raw hold token units`,
        proxy: 'none: every row is eth_call at its block (venue_state proxy = none)',
        accrued_to_treasury: 'accruedToTreasury (scaled) × getReserveNormalizedIncome / RAY (Pool.mintToTreasury basis)',
      },
      notes: [
        `USDC: every ${E3_USDC_GRID_STEP_BLOCKS} blocks from ${usdcGrid[0]} (aligned on start ${S}) plus every state-changing block in the first ${E3_FIRST_EVENTS_S / 3600} h (kind event).`,
        `USDT (peer reserve): every ${E3_HOURLY_STEP_BLOCKS} blocks (~1 h at 12 s slots), kind hourly.`,
        'tx_index_range (USDC): min-max transaction index of the block\'s USDC ReserveDataUpdated logs; null on blocks without one.',
      ],
    }, before);
  }

  if (only.has('reserve')) {
    before = c.stats();
    const cfg = await pullConfigEvents(c, { configurator, assets: [E3_KIT.usdc, E3_KIT.usdt], fromBlock: windowFrom, toBlock: windowTo });
    const cfgTs = await blockTimes(c, cfg.map((x) => x.block));
    summary.config_events = cfg.map((x) => `${x.block} ${x.asset === E3_KIT.usdc ? 'USDC' : 'USDT'} ${x.event.split('(')[0]} ${(x.data_words ?? []).join('/')}`);
    write(ctx, 'config_events', cfg.map((x) => ({ ...x, ts: cfgTs.get(x.block)! })), {
      sortKey: ['block', 'log_index'], blocks: { from: windowFrom, to: windowTo }, puller: 'src/sources/pull/e3/config.ts',
      labels: { scope: 'PoolConfigurator events with asset ∈ {USDC, USDT}; RateDataUpdate from any emitter for those reserves' },
      notes: [`PoolConfigurator ${configurator} (provider.getPoolConfigurator() at ${S})`],
    }, before);
  }

  let largeWithdrawers: string[] = [];
  // ---- 4. flows ---------------------------------------------------------------------------------------------
  if (only.has('flows')) {
    before = c.stats();
    const flows = await pullAaveFlowRows(c, pool, E3_KIT.usdc, windowFrom, windowTo);
    const missing = [...new Set(flows.map((f) => f.block))].filter((b) => !tsMap.has(b));
    for (const [b, t] of await blockTimes(c, missing)) tsMap.set(b, t);
    const kinds: Record<string, number> = {};
    for (const f of flows) kinds[f.kind] = (kinds[f.kind] ?? 0) + 1;
    const LARGE_WITHDRAW_RAW = BigInt(LARGE_WITHDRAW_USD) * 10n ** BigInt(decUsdc); // USDC at $1 for this reporting threshold only
    const big = new Map<string, { n: number; usd: number; days: Set<string> }>();
    for (const f of flows) {
      if (f.kind !== 'withdraw' || f.amount_raw === null || f.amount_raw < LARGE_WITHDRAW_RAW || f.user === null) continue;
      const e = big.get(f.user) ?? { n: 0, usd: 0, days: new Set<string>() };
      e.n++;
      e.usd += Number(f.amount_raw) / 10 ** decUsdc;
      e.days.add(iso(tsMap.get(f.block)!).slice(0, 10));
      big.set(f.user, e);
    }
    largeWithdrawers = [...big].sort((a, b) => b[1].n - a[1].n).slice(0, 3).map(([u, e]) => `${u}: ${e.n} withdrawals ≥ $${LARGE_WITHDRAW_USD / 1e6}M on ${e.days.size} days, $${(e.usd / 1e6).toFixed(0)}M total`);
    summary.flows = { rows: flows.length, kinds, large_withdrawers: largeWithdrawers };
    write(ctx, 'flows', flows.map((f) => ({ ...f, ts: tsMap.get(f.block)! })), {
      sortKey: ['block', 'log_index'], blocks: { from: windowFrom, to: windowTo }, puller: 'src/sources/pull/aave.ts', columns: [...AAVE_FLOW_COLUMNS, 'ts'],
      labels: { wallets: 'raw addresses (spec §7.1 internal store); the build hashes them before any public output', amounts: `raw USDC units (${decUsdc} decimals)` },
      notes: ['Pool Supply / Withdraw / Borrow / Repay (reserve = USDC), LiquidationCall with USDC as debt or collateral (asset_role), FlashLoan of USDC; IPool.sol events.'],
    }, before);
  }

  // ---- 5. positions at the start block ----------------------------------------------------------------------
  let positionsOut: Awaited<ReturnType<typeof pullE3Positions>> | null = null;
  let reservesAt: Awaited<ReturnType<typeof readReservesAt>> | null = null;
  if (only.has('positions') || only.has('crosscheck')) {
    before = c.stats();
    reservesAt = await readReservesAt(c, pool, oracle, S);
    const emodes = await readEModesAt(c, pool, S, reservesAt.reserves);
    // reserves_start and emodes_start are built from the same reads (one stage; both carry its counts)
    const reserveStage = diffReport(before, c.stats());
    if (only.has('positions')) {
      write(ctx, 'reserves_start', reserveRows(reservesAt.reserves, emodes, reservesAt.baseUnit, S), {
        sortKey: 'id', blocks: { from: S, to: S }, puller: 'src/sources/pull/e3/positions.ts',
        labels: { usd_yielding: `USD_YIELDING_EXACT (${USD_YIELDING_EXACT.join(', ')}) or PT-* (constants.ts; spec §11 step 3 set plus the named additions); in_task_list: sUSDe, USDe, PT-sUSDe-*, PT-USDe-*, sUSDS` },
      }, reserveStage, true);
      write(ctx, 'emodes_start', emodes.map((e) => ({ block: S, ...e })), {
        sortKey: 'id', blocks: { from: S, to: S }, puller: 'src/sources/pull/e3/positions.ts',
        labels: { ethena: 'collateral bitmap holds a USDe / sUSDe / eUSDe reserve or a PT on them (constants.ts ETHENA_FAMILY_RE)' },
      }, reserveStage, true);
      before = c.stats();
      const salt = resolveSalt();
      positionsOut = await pullE3Positions(c, { pool, block: S, reserves: reservesAt.reserves, baseUnit: reservesAt.baseUnit, emodes, scanFloor: E3_DEPLOY_SEARCH_FLOOR, log, salt });
      summary.positions = positionsOut.stats;
      const positionStage = sumReports([reserveStage, diffReport(before, c.stats())]);
      write(ctx, 'positions_start', positionsOut.rows as unknown as Record<string, unknown>[], {
        sortKey: 'user', blocks: { from: E3_DEPLOY_SEARCH_FLOOR, to: S }, puller: 'src/sources/pull/e3/positions.ts',
        labels: {
          wallets: `raw addresses in user (spec §7.1 internal store); wallet_hash salted with ${salt.source === 'env' ? 'RCD_SALT' : 'DEV_SALT (NOT publishable)'}`,
          prices: 'AaveOracle getAssetsPrices at the start block (USD, BASE_CURRENCY_UNIT 1e8)',
          filter: 'collateral flag on a USD-yielding reserve with a balance, and USDC + USDT variable debt ≥ $1,000 at oracle prices',
          ltv: 'debt_usd / collateral_usd over every flagged reserve (all collateral, all debt)',
          size_usd: 'USDC + USDT variable debt at oracle prices',
          cluster_id: 'null: clustering is the build\'s (sources/clusters.ts)',
        },
        notes: [`discovery: aToken Transfer recipients from each aToken's deploy block (found on chain) to ${S}; ${positionsOut.stats.candidates} candidates, ${positionsOut.stats.holders_with_balance} with a balance at the start block.`],
      }, positionStage, true);
    }
  }

  // ---- 5b. underlying prices for the Membrane oracle (spec §8.2 P0: convertToAssets × the 3,600 s underlying TWAP) -------
  let priceOut: { rows: Record<string, unknown>[]; pool: { pool: string; usdeIndex: number; quoteIndex: number; usdeDecimals: number } } | null = null;
  if (only.has('prices')) {
    before = c.stats();
    const rs = reservesAt ?? await readReservesAt(c, pool, oracle, S);
    const bySym = new Map(rs.reserves.map((x) => [x.symbol, x.asset]));
    const wanted = [{ symbol: 'sUSDe', vault: E3_KIT.susde }, ...['syrupUSDT', 'sDAI'].map((sym) => {
      const a = bySym.get(sym);
      if (!a) throw new Error(`run-e3: ${sym} is not a Core reserve at ${S}`);
      return { symbol: sym, vault: a };
    })];
    const vr = await vaultRefs(c, wanted, S);
    const up = await chooseUnderlyingPool(c, S);
    summary.underlying_pool = { chosen: up.chosen.pool, quote: up.chosen.quoteSymbol, candidates: up.candidates.map((x) => ({ pool: x.pool, quote: x.quoteSymbol, quote_out_for_1m: x.quoteOutFor1m.toString() })) };
    const priceRows = await pullUnderlyingPrices(c, { pool: up.chosen, vaults: vr.refs, blocks: usdcGrid, ts: tsMap, quoteUsd: STABLE_ASSET_USD, log });
    priceOut = { rows: priceRows, pool: up.chosen };
    write(ctx, 'underlying_prices', priceRows, {
      sortKey: 'block', blocks: { from: usdcGrid[0]!, to: usdcGrid[usdcGrid.length - 1]! }, puller: 'src/sources/pull/e3/prices.ts', columns: UNDERLYING_PRICE_COLUMNS,
      labels: {
        pool: `${E3_UNDERLYING_POOL_RULE}: ${up.chosen.pool} (USDe/${up.chosen.quoteSymbol}); candidates ${up.candidates.map((x) => `${x.pool} ${x.quoteSymbol} ${x.quoteOutFor1m}`).join(', ')}`,
        mid: `usde_usd_mid = ${USDE_MID_RULE} (e1/curveE1.ts); quote coin at STABLE_ASSET_USD = ${STABLE_ASSET_USD} (assumption, aave.ts)`,
        grid: UNDERLYING_SAMPLE_NOTE,
        vault_rates: `convertToAssets(10^decimals) / 10^asset decimals: ${vr.refs.map((v) => `${v.symbol} (${v.vault}) → ${v.assetSymbol}`).join('; ')}`,
      },
      notes: ['spec §8.2 membrane_core: the build computes the 3,600 s TWAP of usde_usd_mid (replay/e3.ts) and multiplies by each collateral token\'s rate'],
    }, before);
  }

  // ---- 6. MetaMorpho: the largest USDC vault at the start block ----------------------------------------------
  let mmVault: string | null = null;
  let mmDecimals = 18;
  let mmHourly: Record<string, unknown>[] = [];
  if (only.has('metamorpho') || only.has('calm') || only.has('crosscheck')) {
    before = c.stats();
    const mm = await pullE3MetaMorpho(c, { asset: E3_KIT.usdc, startBlock: S, blocks: only.has('metamorpho') || only.has('crosscheck') ? hourly : [], ts: tsMap, log });
    // the four MetaMorpho tables are built from one pull (one stage; each carries its counts)
    const mmStage = diffReport(before, c.stats());
    mmVault = mm.vault;
    mmDecimals = mm.start.vaultDecimals;
    mmHourly = mm.hourly;
    summary.metamorpho = {
      vault: mm.vault, version: mm.start.version, name: mm.start.name, symbol: mm.start.symbol, total_assets: Number(mm.start.totalAssets) / 10 ** mm.start.assetDecimals,
      withdraw_queue_length: mm.start.withdrawQueue.length, idle_assets: Number(mm.start.idleAssets) / 10 ** mm.start.assetDecimals, scanned: mm.scanned,
      runner_up: mm.ranking.slice(1, 3).map((r) => ({ vault: r.vault, symbol: r.symbol, total_assets: Number(r.totalAssets) / 1e6 })),
    };
    if (only.has('metamorpho')) {
      write(ctx, 'metamorpho_ranking_start', mm.ranking.map((r, i) => ({ rank: i + 1, block: S, ...r })), {
        sortKey: 'rank', blocks: { from: S, to: S }, puller: 'src/sources/pull/e3/metamorpho.ts',
        labels: { universe: `MetaMorpho V1.0/V1.1 USDC vaults from CreateMetaMorpho logs (${mm.scanned} scanned); Vault V2 not ranked (metamorpho.ts)` }, notes: mm.rankingLabels,
      }, mmStage, true);
      write(ctx, 'metamorpho_vault_start', mm.startMarkets, {
        sortKey: 'withdraw_index', blocks: { from: S, to: S }, puller: 'src/sources/pull/e3/metamorpho.ts',
        labels: { supply_assets: 'toAssetsDown at the market\'s stored totals (no interest since market.lastUpdate)' }, notes: mm.start.labels,
      }, mmStage, true);
      write(ctx, 'metamorpho_hourly', mm.hourly, {
        sortKey: 'block', blocks: { from: hourly[0]!, to: hourly[hourly.length - 1]! }, puller: 'src/sources/pull/e3/metamorpho.ts',
        labels: { queue_walk_available: `spec §6.2 queue walk: Σ min(supply_assets, market totalSupply − totalBorrow) at stored totals (${WALK_BASIS_STORED})`, share_price: 'convertToAssets(share_price_probe_shares_raw) / 10^(asset decimals + 12)', proxy: 'none' },
      }, mmStage, true);
      write(ctx, 'metamorpho_markets_hourly', mm.marketsHourly, {
        sortKey: ['block', 'withdraw_index'], blocks: { from: hourly[0]!, to: hourly[hourly.length - 1]! }, puller: 'src/sources/pull/e3/metamorpho.ts',
        labels: { withdrawable_raw: `min(supply_assets_raw, market_liquidity_raw) (${WALK_BASIS_STORED})` },
      }, mmStage, true);
    }
  }

  // ---- 7. calm history ------------------------------------------------------------------------------------
  let calmRows: Record<string, unknown>[] = [];
  if ((only.has('calm') || only.has('crosscheck')) && mmVault) {
    before = c.stats();
    calmRows = await pullCalmHistory(c, { block: S, ts: St }, {
      pool, usdc: { asset: E3_KIT.usdc, variableDebtToken: E3_KIT.variableDebtEthUSDC, decimals: decUsdc },
      usdt: { asset: E3_KIT.usdt, variableDebtToken: usdtSeries.variableDebtToken, decimals: decUsdt },
      susde: E3_KIT.susde, usdeDecimals: decUsde, vault: mmVault, vaultDecimals: mmDecimals, vaultAssetDecimals: decUsdc,
    });
    if (only.has('calm')) {
      write(ctx, 'calm_history', calmRows, {
        sortKey: 'block', blocks: { from: calmRows[0]!.block as number, to: calmRows[calmRows.length - 1]!.block as number }, puller: 'src/sources/pull/e3/calm.ts',
        labels: {
          grid: 'daily: 00:00Z of each of the 30 UTC days before the start day; hourly: top of each of the 24 hours before start; block = last block with ts ≤ target_ts',
          usde_usdc_ema: '1 / Curve price_oracle(0) (coin 1 in coin-0 units)', susds_apy: '(ssr/1e27)^(365 d) − 1', mm_vault: 'largest MetaMorpho USDC vault at the start block',
        },
      }, before);
    }
  }

  // ---- 8. sUSDe cooldown ----------------------------------------------------------------------------------
  if (only.has('susde')) {
    before = c.stats();
    const cd = await pullSusdeCooldown(c, { susde: E3_KIT.susde, venueId: `susde:${E3_CHAIN_ID}:${E3_KIT.susde}` }, S, St);
    const dep = await deployBlock(c, E3_KIT.susde, E3_DEPLOY_SEARCH_FLOOR, S);
    const hist = await pullSusdeCooldownHistory(c, E3_KIT.susde, dep, windowTo);
    const ht = await blockTimes(c, hist.map((h) => h.block));
    summary.susde = { cooldown_s_at_start: cd.cooldownS, usde_per_share_at_start: cd.navUsdePerShare, history: hist.length, deploy_block: dep };
    write(ctx, 'susde_cooldown', [
      { kind: 'state_at_start', block: S, ts: St, cooldown_s: cd.cooldownS, previous_s: null, usde_per_share: cd.navUsdePerShare },
      ...hist.map((h) => ({ kind: 'CooldownDurationUpdated', block: h.block, ts: ht.get(h.block)!, cooldown_s: h.newS, previous_s: h.previousS, usde_per_share: null })),
    ], {
      sortKey: ['block', 'kind'], blocks: { from: dep, to: windowTo }, puller: 'src/sources/pull/susde.ts',
      labels: { usde_per_share: 'convertToAssets(1e18)/1e18 (USDe per sUSDe)' }, notes: [`sUSDe deploy block ${dep} (eth_getCode search); history to ${windowTo}`],
    }, before);
  }

  // ---- 9. anchors (with a canonical-chain check) -------------------------------------------------------------
  before = c.stats();
  const anchorBlocks = [ex.reported.block, S, rule.onset.block, END, runUntil.number, windowFrom, windowTo];
  const canonical = await canonicalCheck(c, anchorBlocks);
  const anchorTs = await blockTimes(c, [windowFrom, windowTo, ...anchorBlocks]);
  const anchors = [
    { name: 'exploit_reported_time', block: ex.reported.block, ts: ex.reported.block_ts, tier: 'exact', source: `last block with ts ≤ ${iso(ex.reported.ts)} (spec §5 [L] time)`, detail: null },
    {
      name: 'start_exploit', block: S, ts: St, tier: 'exact', source: 'chain: the rsETH OFT adapter release delivered through LayerZero EndpointV2.lzReceive (exploit.ts)',
      detail: {
        tx_hash: ex.tx_hash, tx_index: ex.tx_index, tx_from: ex.tx_from, tx_to: ex.tx_to, tx_selector: ex.tx_selector, block_hash: ex.block_hash,
        release_from: ex.release.from, release_to: ex.release.to, release_rseth_raw: ex.release.amount_raw, release_log_index: ex.release.log_index,
        packet_src_eid: ex.packet.src_eid, packet_sender: ex.packet.sender, packet_nonce: ex.packet.nonce, packet_receiver: ex.packet.receiver,
        oft_guid: ex.oft_received.guid, oft_to: ex.oft_received.to, large_releases_in_search: ex.large_releases.length,
        search_blocks: [ex.search.from_block, ex.search.to_block], transfers_scanned: ex.search.transfers_scanned, spec_estimate_block: ex.spec_estimate_block,
      },
    },
    { name: 'lock_onset', block: rule.onset.block, ts: rule.onset.ts, tier: 'rule', source: 'first state-changing block ≥ start with utilization ≥ optimal', detail: { utilization: rule.onset.utilization, optimal_bps: rule.onset.optimal_bps } },
    {
      name: 'end', block: END, ts: rule.end.ts, tier: strictResolved ? 'rule' : 'rule_fallback',
      source: strictResolved ? 'EV-3 end rule, strict (constants.ts)' : `EV-3 end rule FALLBACK: excursions above optimal shorter than ${EV3_END_FALLBACK_TOLERANCE_S} s ignored (constants.ts EV3_END_FALLBACK_TOLERANCE_S); the strict rule is unresolved through ${iso(frontier.ts)}`,
      detail: { utilization: rule.end.utilization, optimal_bps: rule.end.optimal_bps, broken_runs_before: rule.broken_runs, ignored_excursions: rule.ignored_excursions, longest_ignored_s: rule.longest_ignored_s, strict_resolved: strictResolved, strict_scanned_to: frontier.block, sensitivity },
    },
    { name: 'end_run_complete', block: runUntil.number, ts: runUntil.timestamp, tier: 'rule', source: `last block with ts ≤ end.ts + ${EV3_END_RUN_S} s`, detail: null },
    { name: 'window_from', block: windowFrom, ts: anchorTs.get(windowFrom)!, tier: 'exact', source: `start − ${E3_WINDOW_PAD_BLOCKS}`, detail: null },
    { name: 'window_to', block: windowTo, ts: anchorTs.get(windowTo)!, tier: 'exact', source: `end + ${E3_WINDOW_PAD_BLOCKS}`, detail: null },
    { name: 'spec_estimate_start', block: E3_SPEC_ESTIMATES.start, ts: null, tier: 'estimate', source: 'spec §5 (~24,909,750)', detail: { delta_blocks: E3_SPEC_ESTIMATES.start - S } },
    { name: 'spec_estimate_may4_end', block: E3_SPEC_ESTIMATES.may4End, ts: null, tier: 'estimate', source: 'spec §5 (≤ ~25,026,270)', detail: { delta_blocks: E3_SPEC_ESTIMATES.may4End - END } },
  ].map((a) => ({ ...a, iso_utc: a.ts === null ? null : iso(a.ts) }));
  write(ctx, 'anchors', anchors, {
    sortKey: 'name', blocks: { from: windowFrom, to: windowTo }, puller: 'src/sources/pull/run-e3.ts', canonical,
    labels: { contracts: checks.map((x) => `${x.address}:${x.identity_sig}`).join(' ') },
    notes: [
      `rsETH ${E3_EXPLOIT_KIT.rseth}, adapter ${E3_EXPLOIT_KIT.rsethOftAdapter}, EndpointV2 ${E3_EXPLOIT_KIT.layerZeroEndpointV2}; Core pool revision ${poolRevision}`,
      ...(largeWithdrawers.length ? [`largest repeated USDC withdrawers in the window: ${largeWithdrawers.join('; ')}`] : []),
    ],
  }, before);
  summary.canonical = { endpoints: canonical.endpoints, blocks: canonical.blocks, mismatches: canonical.mismatches.length };

  // ---- 10. cross-check a random sample against a second endpoint ---------------------------------------------
  if (only.has('crosscheck')) {
    before = c.stats();
    const R = rng(CROSSCHECK_SEED);
    const pick = <T>(xs: readonly T[]) => xs[Math.floor(R() * xs.length)]!;
    const samples: CrossSample[] = [];
    const ev = pts.filter((p) => p.kind === 'event');
    for (let i = 0; i < 6; i++) {
      const p = pick(ev);
      if (i % 2 === 0) samples.push({ table: 'usdc_utilization', column: 'vub_raw', key: String(p.block), call: { to: pool, sig: FN.getVirtualUnderlyingBalance.sig, args: [E3_KIT.usdc], returns: ['uint128'], block: p.block }, pick: [0], stored: p.vub_raw });
      else samples.push({ table: 'usdc_utilization', column: 'debt_raw', key: String(p.block), call: { to: E3_KIT.variableDebtEthUSDC, sig: FN.totalSupply.sig, returns: ['uint256'], block: p.block }, pick: [0], stored: p.debt_raw });
    }
    const rsPts = await pullAaveReserveStates(c, usdcSeries, Array.from({ length: 6 }, () => pick(usdcGrid)), tsMap);
    rsPts.forEach((p, i) => {
      const k = i % 3;
      if (k === 0) samples.push({ table: 'reserve_state', column: 'liquidity_index_ray', key: `${usdcSeries.venueId}:${p.block}`, call: { to: pool, sig: FN.getReserveData.sig, args: [E3_KIT.usdc], returns: [RESERVE_DATA_LEGACY], block: p.block }, pick: [0, 1], stored: p.extra.liquidity_index_ray });
      else if (k === 1) samples.push({ table: 'reserve_state', column: 'underlying_balance_raw', key: `${usdcSeries.venueId}:${p.block}`, call: { to: E3_KIT.usdc, sig: FN.balanceOf.sig, args: [E3_KIT.aEthUSDC], returns: ['uint256'], block: p.block }, pick: [0], stored: p.extra.underlying_balance_raw! });
      else samples.push({ table: 'reserve_state', column: 'atoken_supply_raw', key: `${usdcSeries.venueId}:${p.block}`, call: { to: E3_KIT.aEthUSDC, sig: FN.totalSupply.sig, returns: ['uint256'], block: p.block }, pick: [0], stored: p.extra.atoken_supply_raw! });
    });
    const usdtPts = await pullAaveReserveStates(c, usdtSeries, [pick(hourly), pick(hourly)], tsMap);
    for (const p of usdtPts) samples.push({ table: 'reserve_state', column: 'debt_raw', key: `${usdtSeries.venueId}:${p.block}`, call: { to: usdtSeries.variableDebtToken, sig: FN.totalSupply.sig, returns: ['uint256'], block: p.block }, pick: [0], stored: p.extra.debt_raw! });
    if (positionsOut && reservesAt && positionsOut.rows.length > 0) {
      const byAsset = new Map(reservesAt.reserves.map((r) => [r.asset, r]));
      for (let i = 0; i < 6; i++) {
        const r = pick(positionsOut.rows);
        const side = i % 2 === 0 ? 'collateral' : 'debt';
        const legs = side === 'collateral' ? r.collateral_assets : r.debt_assets;
        const leg = pick(legs);
        const res = byAsset.get(leg.asset)!;
        samples.push({ table: 'positions_start', column: `${side}:${leg.symbol}`, key: r.user, call: { to: side === 'collateral' ? res.a_token : res.variable_debt_token, sig: FN.balanceOf.sig, args: [r.user], returns: ['uint256'], block: S }, pick: [0], stored: leg.raw });
      }
    }
    if (mmVault && mmHourly.length) {
      for (let i = 0; i < 4; i++) {
        const h = pick(mmHourly);
        samples.push({ table: 'metamorpho_hourly', column: 'total_assets_raw', key: String(h.block), call: { to: mmVault, sig: MM_FN.totalAssets.sig, returns: ['uint256'], block: h.block as number }, pick: [0], stored: h.total_assets_raw as bigint });
      }
    }
    if (calmRows.length) {
      for (let i = 0; i < 4; i++) {
        const h = pick(calmRows);
        if (i % 2 === 0) samples.push({ table: 'calm_history', column: 'susde_usde_per_share_raw', key: String(h.block), call: { to: E3_KIT.susde, sig: FN.convertToAssets.sig, args: [10n ** 18n], returns: ['uint256'], block: h.block as number }, pick: [0], stored: h.susde_usde_per_share_raw as bigint });
        else samples.push({ table: 'calm_history', column: 'susds_ssr_ray', key: String(h.block), call: { to: SUSDS, sig: E3_FN.ssr.sig, returns: ['uint256'], block: h.block as number }, pick: [0], stored: h.susds_ssr_ray as bigint });
      }
    }
    if (priceOut && priceOut.rows.length) {
      for (let i = 0; i < 4; i++) {
        const h = pick(priceOut.rows);
        const pp = priceOut.pool;
        samples.push({ table: 'underlying_prices', column: 'dy_unit_sell_raw', key: String(h.block), call: { to: pp.pool, sig: FN.curveGetDy.sig, args: [BigInt(pp.usdeIndex), BigInt(pp.quoteIndex), 10n ** BigInt(pp.usdeDecimals)], returns: ['uint256'], block: h.block as number }, pick: [0], stored: h.dy_unit_sell_raw as bigint });
      }
    }
    if (samples.length < CROSSCHECK_MIN_SAMPLES) throw new Error(`run-e3: only ${samples.length} cross-check samples`);
    const res = await crossCheck(c, samples);
    const matches = res.filter((r) => r.match).length;
    summary.crosscheck = { samples: res.length, matches, mismatches: res.filter((r) => !r.match).map((r) => `${r.table}.${r.column}@${r.block}: ${r.stored} vs ${r.checked} (${r.error ?? ''})`), checked_on: [...new Set(res.map((r) => r.checked_on))], served_by: [...new Set(res.map((r) => r.served_by))] };
    write(ctx, 'crosscheck', res.map((r, i) => ({ i, ...r })), {
      sortKey: 'i', blocks: { from: Math.min(...res.map((r) => r.block)), to: Math.max(...res.map((r) => r.block)) }, puller: 'src/sources/pull/e3/crosscheck.ts',
      labels: { method: `seeded sample (seed ${CROSSCHECK_SEED}); each eth_call re-sent uncached to an endpoint other than the one that served the stored value; exact integer comparison` },
    }, before);
  }

  summary.tables = ctx.written;
  summary.rpc = c.stats();
  process.stdout.write(JSON.stringify(summary, (_k, v) => (typeof v === 'bigint' ? v.toString() : v), 2) + '\n');
}

function utilRow(p: UtilPoint): Record<string, unknown> {
  return {
    block: p.block, ts: p.ts, kind: p.kind, rdu_count: p.rdu_count, tx_index_min: p.tx_index_min, tx_index_max: p.tx_index_max,
    debt_raw: p.debt_raw, vub_raw: p.vub_raw, utilization: p.utilization, optimal_bps: p.optimal_bps, below_optimal: p.below,
    strategy: p.strategy, variable_borrow_rate_ray: p.variable_borrow_rate_ray, liquidity_rate_ray: p.liquidity_rate_ray,
    last_update_ts: p.last_update_ts, rdu_rate_match: p.rdu_rate_match,
  };
}

const isMain = process.argv[1] !== undefined && fileURLToPath(import.meta.url) === resolve(process.argv[1]);
if (isMain) {
  main().catch((e) => {
    process.stderr.write(`run-e3: ${(e as Error).stack ?? String(e)}\n`);
    process.exit(1);
  });
}
