// E1 live pull → data/chain/e1/ (spec §5 E1 row and kit, §8.1 (c), §8.2 gate 1 tier = raw, MQ-7 "E1 USD-loop exposure").
// Run: NODE_USE_ENV_PROXY=1 node --experimental-strip-types --no-warnings src/sources/pull/run-e1.ts [options]   (npm run pull:e1)
// Options: --created-at=<ISO> (provenance time; default env RCD_CREATED_AT, else now), --out=<dir> (default data/chain/e1),
//   --no-crosscheck. Env: FORK_URL / RECORDER_RPC_URL (keyed archive endpoint, preferred; never printed), RCD_SALT (wallet-hash
//   salt; default the repo's DEV_SALT, not private), RCD_RPC_CACHE_DIR / RCD_RPC_CACHE=off (response cache).
// Every value is block-pinned and read through clientFromEnv() and its response cache, so a re-run costs only cache reads
// (plus the reverting probe calls, which the cache never stores). Tables are written only through writeChainTable().

import { canonicalCheck, chainDir, diffReport, sumReports, writeChainTable, type CanonicalCheckResult, type ChainRow, type ChainTableMeta } from '../chainStore.ts';
import { clientFromEnv, createRpcCache, defaultRpcCacheDir, describeClient, findBlockByTimestamp, type RpcCache, type RpcClient, type RpcReport } from '../rpc.ts';
import { resolveSalt, walletHash } from '../util.ts';
import { E1_ANCHORS } from '../events.ts';
import { FN } from './selectors.ts';
import { marketId } from './morpho.ts';
import { verifyContracts, type ContractCheck } from './common.ts';
import { callAt, readTokens, unitsOf, type TokenMeta } from './e1/calls.ts';
import { blockAtOrBefore, depthGrid, pullHeaders, range, resolveTsWindow, TS_SEARCH_BOUNDS, type GridPoint } from './e1/blocks.ts';
import {
  AAVE_CORE, CENSUS_WINDOW_TS, CHAINLINK_PROXIES, E1_CHAIN_ID, E1_CROSSCHECK, E1_PULLERS, E1_TOKENS, E1_WINDOW, E1_WINDOW_NOMINAL_TS,
  KIT_CURVE_USDE_USDC, KIT_ETH_USD_AGGREGATOR, MORPHO_BLUE, MORPHO_BLUE_DEPLOY_BLOCK, USD_STABLE_USD,
} from './e1/config.ts';
import {
  AAVE_EMODE_COLUMNS, AAVE_LIQUIDATION_COLUMNS, AAVE_PARAMS_COLUMNS, aaveContext, aaveEmodeRows, aaveParamRows, eModes, liquidationPreStates,
  liquidationRows, pullLiquidationLogs, reserveSnapshots,
} from './e1/aaveE1.ts';
import { describeFeeds, feedLeaves, type FeedNode } from './e1/feeds.ts';
import {
  classifyOracle, describeOracles, liquidationIncentive, MORPHO_LIQUIDATION_COLUMNS, MORPHO_MARKET_COLUMNS, MORPHO_ORACLE_COLUMNS, MORPHO_ORACLE_PATH_COLUMNS,
  morphoScope, oracleFeedAddresses, oraclePrices, oraclePx, pullMorphoLiquidations, stableUsd, type OracleClass,
} from './e1/morphoE1.ts';
import { aggregatorsOf, pullRounds, ROUND_COLUMNS, roundRows, seeds as pullSeeds, type Aggregator, type Round, type Seed } from './e1/rounds.ts';
import {
  CURVE_POOL_COLUMNS, CURVE_TRADE_COLUMNS, curvePoolRows, deepestPool, depthRows, discoverPools, feedProxies, pricePathRows, pullDepth, pullTrades, USDE_DEPTH_COLUMNS, USDE_MID_RULE,
  USDE_PRICE_PATH_COLUMNS, vaultRates, type DepthContext,
} from './e1/curveE1.ts';
import {
  CENSUS_COMPARE_COLUMNS, CENSUS_FEED_COLUMNS, compareCensus, compareKaskad, compareSeries, KASKAD_COMPARE_COLUMNS, loadCensus, loadCensusPrices, loadKaskad,
  minuteSeries, type LiqForCompare, type RoundLog,
} from './e1/census.ts';
import { roundInForce } from './e1/rounds.ts';
import { CROSSCHECK_COLUMNS, crossCheck, crossCheckLogs, type CrossCandidate } from './e1/crosscheck.ts';
import { E1_EV, E1_FN } from './e1/selectors.ts';
import { EV } from './selectors.ts';

/** Provenance note on every table built from RPC reads (chainStore.sumReports). */
export const RPC_ATTRIBUTION_NOTE = 'endpoints / requests / cache_hits / cache_misses = the client counters of the read stages that built this table (a stage shared by several tables is counted in each).';

export interface RunE1Options {
  client: RpcClient;
  dir: string;
  createdAt: string;
  env: Record<string, string | undefined>;
  crosscheck?: boolean;
  log?: (m: string) => void;
  /** Override the git info written into provenance (tests). */
  git?: ChainTableMeta['git'];
  /** The response cache the cross-check reads primary hosts from (default: the default cache dir; tests pass their own). */
  crossCheckCache?: RpcCache | null;
  /** Second-endpoint clients for the cross-check (tests); default: the client's endpoints, plus the public pool's. */
  crossCheckEndpoints?: RpcClient[];
  /** Third-party inputs (tests pass fixtures; default: the pinned files under .cache/). */
  thirdParty?: { census?: ReturnType<typeof loadCensus>; prices?: ReturnType<typeof loadCensusPrices> | null; kaskad?: ReturnType<typeof loadKaskad> | null };
  /** Window override (tests). */
  window?: { fromBlock: number; toBlock: number };
  nominal?: { start: number; end: number };
  censusTs?: { start: number; end: number };
}

export interface RunE1Result { tables: Record<string, number>; summary: Record<string, unknown> }

const DAY_TS = (t: number) => new Date(t * 1000).toISOString();

export async function runE1(o: RunE1Options): Promise<RunE1Result> {
  const c = o.client;
  const log = o.log ?? (() => {});
  const W = o.window ?? E1_WINDOW;
  const NOM = o.nominal ?? E1_WINDOW_NOMINAL_TS;
  const { salt, source: saltSource } = resolveSalt(o.env);
  const hash = (a: string) => walletHash(a, salt);
  const saltLabel = `wallet_hash salt: ${saltSource}${saltSource === 'dev' ? ' (DEV_SALT: NOT private; set RCD_SALT before publishing)' : ''}`;
  const tables: Record<string, number> = {};
  const summary: Record<string, unknown> = { client: describeClient(c) };
  const checks: { role: string; check: ContractCheck }[] = [];
  const cands: CrossCandidate[] = [];
  let canonical: CanonicalCheckResult | undefined;
  // RPC attribution (provenance endpoints / requests / cache hits per table): the reads are grouped into named stages
  // (stage(name) closes the reads since the previous mark into that stage), and each table names the stages that built
  // it. A stage shared by several tables is counted in each of them (RPC_ATTRIBUTION_NOTE).
  const stageRpc = new Map<string, RpcReport>();
  let stageMark: RpcReport = c.stats();
  const stage = (name: string): void => {
    const now = c.stats();
    const d = diffReport(stageMark, now);
    stageMark = now;
    const prev = stageRpc.get(name);
    stageRpc.set(name, prev ? sumReports([prev, d]) : d);
  };
  type WriteMeta = Omit<ChainTableMeta, 'created_at' | 'rpc' | 'git'> & { stages: readonly string[] };
  const write = (name: string, rows: readonly ChainRow[], meta: WriteMeta) => {
    const { stages, ...rest } = meta;
    const missing = stages.filter((x) => !stageRpc.has(x));
    if (missing.length) throw new Error(`run-e1: table ${name} names unclosed RPC stages ${missing.join(', ')}`);
    const rpc = stages.length ? sumReports(stages.map((x) => stageRpc.get(x)!)) : undefined;
    const notes = [...(rest.notes ?? []), stages.length ? `${RPC_ATTRIBUTION_NOTE} Stages: ${stages.join(', ')}.` : 'no RPC reads of its own: built from the tables it names (their entries carry the RPC counts)'];
    const e = writeChainTable(o.dir, name, rows, { ...rest, notes, created_at: o.createdAt, rpc, git: o.git, canonical: rest.canonical ?? canonical });
    tables[name] = e.rows;
    log(`e1: wrote ${name} (${e.rows} rows, ${e.bytes} bytes${e.gzip ? ', gzip' : ''})`);
    return e;
  };

  // ---------------------------------------------------------------------------------------------------------------
  // Blocks: every EV-1 header, the census window, the nominal clock times, the depth grid; canonical check
  // ---------------------------------------------------------------------------------------------------------------
  const headers = await pullHeaders(c, range(W.fromBlock, W.toBlock), (d, t) => log(`e1: headers ${d}/${t}`));
  const startTs = headers.get(W.fromBlock)!.timestamp;
  const endTs = headers.get(W.toBlock)!.timestamp;
  const census = await resolveTsWindow(c, o.censusTs ?? CENSUS_WINDOW_TS);
  const bounds = { lo: Math.min(TS_SEARCH_BOUNDS.lo, W.fromBlock - 20_000), hi: Math.max(TS_SEARCH_BOUNDS.hi, W.toBlock + 20_000) };
  const nominalStart = await findBlockByTimestamp(c, NOM.start, bounds);
  const nominalEnd = await findBlockByTimestamp(c, NOM.end, bounds);
  const grid = depthGrid(headers, W, NOM.start);
  const anchors = {
    window_start: { block: W.fromBlock, ts: startTs, iso: DAY_TS(startTs), events_ts: E1_ANCHORS.start.ts },
    window_end: { block: W.toBlock, ts: endTs, iso: DAY_TS(endTs), events_ts: E1_ANCHORS.end.ts },
    nominal_start_in_force: { block: nominalStart.number, ts: nominalStart.timestamp, iso: DAY_TS(nominalStart.timestamp), target: NOM.start },
    nominal_end_in_force: { block: nominalEnd.number, ts: nominalEnd.timestamp, iso: DAY_TS(nominalEnd.timestamp), target: NOM.end },
    census_window: { from: census.fromBlock, to: census.toBlock, from_ts: census.fromTs, to_ts: census.toTs },
    last_before_eth_fell: headers.has(E1_ANCHORS.lastBeforeEthFell.block) ? { block: E1_ANCHORS.lastBeforeEthFell.block, ts: headers.get(E1_ANCHORS.lastBeforeEthFell.block)!.timestamp } : null,
    first_aave_liquidation: headers.has(E1_ANCHORS.firstAaveLiquidation.block) ? { block: E1_ANCHORS.firstAaveLiquidation.block, ts: headers.get(E1_ANCHORS.firstAaveLiquidation.block)!.timestamp, events_ts: E1_ANCHORS.firstAaveLiquidation.ts } : null,
    eth_low: headers.has(E1_ANCHORS.ethLow.block) ? { block: E1_ANCHORS.ethLow.block, ts: headers.get(E1_ANCHORS.ethLow.block)!.timestamp, events_ts: E1_ANCHORS.ethLow.ts } : null,
  };
  summary.anchors = anchors;
  log(`e1: window ${W.fromBlock} (${DAY_TS(startTs)}) … ${W.toBlock} (${DAY_TS(endTs)}); census ${census.fromBlock}…${census.toBlock}; grid ${grid.length} blocks`);
  const anchorBlocks = [census.fromBlock, W.fromBlock, ...(anchors.last_before_eth_fell ? [anchors.last_before_eth_fell.block] : []), ...(anchors.eth_low ? [anchors.eth_low.block] : []), W.toBlock, census.toBlock];
  canonical = await canonicalCheck(c, anchorBlocks);
  summary.canonical = { endpoints: canonical.endpoints, blocks: canonical.blocks, mismatches: canonical.mismatches.length };
  if (canonical.mismatches.length) throw new Error(`pull e1: block hashes differ between endpoints at ${canonical.mismatches.map((m) => m.block).join(', ')}`);
  const outside = await pullHeaders(c, [census.fromBlock, census.toBlock, census.fromBlock - 1, nominalStart.number, nominalEnd.number].filter((b) => !headers.has(b)));
  const gridAt = new Map(grid.map((g) => [g.block, g]));
  const roleOf = (b: number): string[] => {
    const r: string[] = [];
    const g = gridAt.get(b);
    if (g) r.push(`grid:${g.kind}`);
    for (const [k, v] of Object.entries(anchors)) {
      if (v && 'block' in v && v.block === b) r.push(`anchor:${k}`);
    }
    if (b === census.fromBlock) r.push('census:first');
    if (b === census.toBlock) r.push('census:last');
    if (b === census.fromBlock - 1) r.push('census:seed');
    return r;
  };
  const allHeaders = new Map([...headers, ...outside]);
  stage('headers');
  write('blocks', [...allHeaders.entries()].sort((a, b) => a[0] - b[0]).map(([b, h]) => ({
    block: b, ts: h.timestamp, hash: h.hash, parent_hash: h.parentHash, in_ev1_window: b >= W.fromBlock && b <= W.toBlock, roles: roleOf(b),
  })), {
    sortKey: 'block', blocks: { from: Math.min(...allHeaders.keys()), to: Math.max(...allHeaders.keys()) }, puller: E1_PULLERS.blocks, stages: ['headers'],
    columns: ['block', 'ts', 'hash', 'parent_hash', 'in_ev1_window', 'roles'],
    labels: { grid: 'depth grid: the window\'s first block, the block in force (last ts ≤ tick) at every minute from the nominal 20:00:00Z for 3 h, every 10 minutes after, and the last block (a choice, e1/config.ts DEPTH_GRID)' },
    notes: [`anchors: ${JSON.stringify(anchors)}`, 'every EV-1 header (spec §5 window 23,549,570–23,552,570), plus the census window ends and the nominal-time blocks'],
  });

  // ---------------------------------------------------------------------------------------------------------------
  // Aave: context, reserve params and e-modes at start and end; the oracle sources
  // ---------------------------------------------------------------------------------------------------------------
  const ctx = await aaveContext(c, W.fromBlock);
  const ctxEnd = await aaveContext(c, W.toBlock);
  for (const k of [...ctx.checks, ...ctxEnd.checks]) checks.push({ role: k.address === ctx.pool ? 'aave_core_pool' : k.address === ctx.provider ? 'aave_addresses_provider' : k.address === ctx.oracle ? 'aave_oracle' : 'aave_data_provider', check: k });
  if (ctxEnd.reserves.length !== ctx.reserves.length || ctxEnd.oracle !== ctx.oracle) throw new Error('pull e1: Aave reserve list or oracle changed inside the window (not handled)');
  const tokens = await readTokens(c, ctx.reserves, W.fromBlock);
  const snapStart = await reserveSnapshots(c, ctx, W.fromBlock);
  const snapEnd = await reserveSnapshots(c, ctx, W.toBlock);
  const emStart = await eModes(c, ctx.pool, W.fromBlock);
  const emEnd = await eModes(c, ctx.pool, W.toBlock);
  const aaveSources = [...new Set([...snapStart.values(), ...snapEnd.values()].map((s) => s.source).filter((s): s is string => s !== null))];
  if (snapStart.get(E1_TOKENS.USDe)?.source !== AAVE_CORE.usdeSource || snapStart.get(E1_TOKENS.sUSDe)?.source !== AAVE_CORE.susdeSource) {
    throw new Error('pull e1: AaveOracle USDe / sUSDe sources differ from the spec kit');
  }
  stage('aave_state');

  // ---------------------------------------------------------------------------------------------------------------
  // Morpho: liquidations, scope, oracle structures
  // ---------------------------------------------------------------------------------------------------------------
  const mLiqs = await pullMorphoLiquidations(c, W.fromBlock, W.toBlock);
  const scope = await morphoScope(c, { liqs: mLiqs, startBlock: W.fromBlock, endBlock: W.toBlock, log });
  const marketById = new Map(scope.markets.map((m) => [m.id, m]));
  const scopeIds = [...scope.inScope.keys()].sort();
  const scopeOracles = [...new Set(scopeIds.map((id) => marketById.get(id)!.oracle))].sort();
  const structs = await describeOracles(c, scopeOracles, W.fromBlock);
  const morphoCheck = await verifyContracts(c, scopeIds.slice(0, 1).map((id) => ({
    address: MORPHO_BLUE, identity: { sig: FN.idToMarketParams.sig, args: [id], returns: ['address', 'address', 'address', 'address', 'uint256'] },
    expect: (v: unknown[]) => (marketId({ loanToken: String(v[0]) as `0x${string}`, collateralToken: String(v[1]) as `0x${string}`, oracle: String(v[2]) as `0x${string}`, irm: String(v[3]) as `0x${string}`, lltvWad: v[4] as bigint }) === id ? true : 'idToMarketParams does not hash to the id'),
  })), W.fromBlock);
  for (const k of morphoCheck) checks.push({ role: 'morpho_blue', check: k });
  if (morphoCheck.some((k) => !k.ok)) throw new Error('pull e1: Morpho Blue identity check failed');
  stage('morpho_scope');

  // ---------------------------------------------------------------------------------------------------------------
  // Feed graph: Aave sources, Morpho oracle feeds, the CHAINLINK_PROXIES
  // ---------------------------------------------------------------------------------------------------------------
  const proxies = await feedProxies(c, W.fromBlock);
  for (const k of proxies.checks) checks.push({ role: `chainlink_proxy:${CHAINLINK_PROXIES.find((p) => p.proxy === k.address)?.key}`, check: k });
  const feeds: Map<string, FeedNode> = await describeFeeds(c, [...aaveSources, ...oracleFeedAddresses(structs), ...CHAINLINK_PROXIES.map((p) => p.proxy)], W.fromBlock);
  const vaultAddrs = [...new Set([...structs.values()].flatMap((s) => [s.baseVault, s.quoteVault]).filter((v): v is string => v !== null))];
  const vaultTokens = vaultAddrs.length ? await readTokens(c, vaultAddrs, W.fromBlock) : new Map<string, TokenMeta>();
  const vaultSymbols = new Map([...vaultTokens].map(([a, t]) => [a, t.symbol]));
  // the class answers MQ-7 ("does the collateral leg follow a USDe market price?"), so only oracles of USDe-family markets get one
  const famOracles = new Set(scopeIds.filter((id) => scope.inScope.get(id)!.usdeFamily).map((id) => marketById.get(id)!.oracle));
  const oracleClass = new Map<string, OracleClass>([...famOracles].map((x) => [x, classifyOracle(x, structs, feeds, vaultSymbols)]));
  stage('feeds');

  const sourceInfo = new Map([...feeds.values()].map((n) => [n.address, { description: n.description, type: n.type }]));
  write('aave_params', aaveParamRows({ ctx, tokens, start: snapStart, end: snapEnd, emodesStart: emStart, emodesEnd: emEnd, sourceInfo }), {
    sortKey: 'asset', blocks: { from: W.fromBlock, to: W.toBlock }, puller: E1_PULLERS.aave, columns: AAVE_PARAMS_COLUMNS, stages: ['aave_state', 'feeds'],
    labels: { usd_class: 'USD_CLASS_RULES (e1/config.ts; a choice by symbol)', task_selected: 'USDe, sUSDe, PT-USDe-*, PT-sUSDe-*, USDC, USDT (task list); every reserve is written',
      oracle_price_usd: `AaveOracle.getAssetPrice / BASE_CURRENCY_UNIT (${ctx.baseCurrencyUnit}) at the window start` },
    notes: [`Aave v3 Core pool ${ctx.pool}, provider ${ctx.provider} (${ctx.marketId}), AaveOracle ${ctx.oracle}, data provider ${ctx.dataProvider}; params at ${W.fromBlock}, compared with ${W.toBlock}`,
      'caps in whole tokens (0 = no cap); debt_ceiling_raw has 2 decimals (ReserveConfiguration DEBT_CEILING_DECIMALS); emode ids from getEModeCategoryCollateralBitmap / BorrowableBitmap bit = reserve id'],
  });
  write('aave_emodes', aaveEmodeRows({ block: W.fromBlock, endBlock: W.toBlock, start: emStart, end: emEnd, symbolById: new Map(ctx.reserves.map((a) => [snapStart.get(a)!.reserve.id, tokens.get(a)!.symbol])) }), {
    sortKey: 'id', blocks: { from: W.fromBlock, to: W.toBlock }, puller: E1_PULLERS.aave, columns: AAVE_EMODE_COLUMNS, stages: ['aave_state'],
    notes: ['getEModeCategoryCollateralConfig(id) → (ltv, liquidationThreshold, liquidationBonus) in bps; every id 1…255 read, empty ids dropped'],
  });
  for (const a of ctx.reserves.slice(0, 60)) {
    const s = snapStart.get(a)!;
    if (s.priceRaw !== null) cands.push({ kind: 'aave_oracle_price', table: 'aave_params', block: W.fromBlock, to: ctx.oracle, sig: E1_FN.getAssetPrice.sig, args: [a], returns: ['uint256'], field: 'oracle_price_raw', valueIndex: 0, written: s.priceRaw });
  }
  for (const m of emStart) cands.push({ kind: 'aave_emode_bitmap', table: 'aave_emodes', block: W.fromBlock, to: ctx.pool, sig: E1_FN.eModeCollateralBitmap.sig, args: [BigInt(m.id)], returns: ['uint128'], field: 'collateral_bitmap', valueIndex: 0, written: m.collateralBitmap });

  // ---------------------------------------------------------------------------------------------------------------
  // Aave liquidations over the census window, with the N−1 account state
  // ---------------------------------------------------------------------------------------------------------------
  const aLiqs = await pullLiquidationLogs(c, ctx.pool, census.fromBlock, census.toBlock);
  const liqHeaders = await pullHeaders(c, [...new Set(aLiqs.map((l) => l.block))].filter((b) => !allHeaders.has(b)));
  for (const [b, h] of liqHeaders) allHeaders.set(b, h);
  const tsMap = new Map([...allHeaders].map(([b, h]) => [b, h.timestamp]));
  const pre = await liquidationPreStates(c, ctx, snapStart, aLiqs, (d, t) => log(`e1: liquidation pre-state ${d}/${t}`));
  const aRows = liquidationRows({ liqs: aLiqs, pre, ts: tsMap, tokens, ev1: W, hash, baseCurrencyUnit: ctx.baseCurrencyUnit });
  stage('aave_liquidations');
  write('aave_liquidations', aRows, {
    sortKey: ['block', 'log_index'], blocks: { from: census.fromBlock, to: census.toBlock }, puller: E1_PULLERS.aave, columns: AAVE_LIQUIDATION_COLUMNS, stages: ['aave_state', 'aave_liquidations'],
    labels: { wallet_hash: saltLabel, usd_class: 'collateral_usd_class / usd_yielding_collateral from USD_CLASS_RULES (e1/config.ts; by symbol)',
      window: `census window ${census.fromBlock}…${census.toBlock} (membrane-app evidence.json meta.window); in_ev1_window marks ${W.fromBlock}…${W.toBlock}` },
    notes: ['pre_* = state at block N−1 (eth_call at N−1 = the state the liquidating block starts from): getUserAccountData (base currency USD, 8 dp; health factor WAD), aToken / variable-debt balanceOf, getUserEMode',
      '*_price_pre_raw / *_price_post_raw = AaveOracle.getAssetPrice at N−1 / N (8 dp); repaid_usd_oracle_pre = debt_to_cover × debt_price_pre',
      'intra_block_seq = earlier LiquidationCalls of the same user in the same block; prior_same_block_seized_raw = their collateral seized of the same asset (membrane-app build-evidence.ts:373-380: the owner\'s enrichment subtracts it from pre_collateral_normalized)'],
  });
  aLiqs.forEach((l, i) => {
    const p = pre[i]!;
    if (i % 7 === 0 && p.account) cands.push({ kind: 'aave_pre_health_factor', table: 'aave_liquidations', block: l.block - 1, to: ctx.pool, sig: E1_FN.getUserAccountData.sig, args: [l.user], returns: ['uint256', 'uint256', 'uint256', 'uint256', 'uint256', 'uint256'], field: 'pre_health_factor_wad', valueIndex: 5, written: p.account.healthFactor });
    if (i % 7 === 3 && p.debtPricePre !== null) cands.push({ kind: 'aave_price_pre', table: 'aave_liquidations', block: l.block - 1, to: ctx.oracle, sig: E1_FN.getAssetPrice.sig, args: [l.debt], returns: ['uint256'], field: 'debt_price_pre_raw', valueIndex: 0, written: p.debtPricePre });
    if (i % 7 === 5 && p.collateralATokenRaw !== null) cands.push({ kind: 'aave_pre_atoken', table: 'aave_liquidations', block: l.block - 1, to: snapStart.get(l.collateral)!.reserve.aTokenAddress, sig: FN.balanceOf.sig, args: [l.user], returns: ['uint256'], field: 'pre_collateral_atoken_raw', valueIndex: 0, written: p.collateralATokenRaw });
  });
  const ev1Rows = aRows.filter((r) => r.in_ev1_window === true);
  const usdY = ev1Rows.filter((r) => r.usd_yielding_collateral === true);
  summary.aave_liquidations = {
    census_window: aRows.length, ev1: ev1Rows.length, ev1_repaid_usd_oracle_pre: ev1Rows.reduce((s, r) => s + ((r.repaid_usd_oracle_pre as number | null) ?? 0), 0),
    ev1_usd_yielding: usdY.length, ev1_usd_yielding_repaid_usd: usdY.reduce((s, r) => s + ((r.repaid_usd_oracle_pre as number | null) ?? 0), 0),
    ev1_usd_yielding_rows: usdY.map((r) => ({ block: r.block, collateral: r.collateral_symbol, debt: r.debt_symbol, repaid_usd: r.repaid_usd_oracle_pre, pre_hf: r.pre_health_factor })),
    census_window_usd_yielding: aRows.filter((r) => r.usd_yielding_collateral === true).length,
  };

  // ---------------------------------------------------------------------------------------------------------------
  // Morpho tables
  // ---------------------------------------------------------------------------------------------------------------
  const liqPx = await oraclePrices(c, mLiqs.flatMap((l) => [{ oracle: marketById.get(l.id)!.oracle, block: l.block - 1 }, { oracle: marketById.get(l.id)!.oracle, block: l.block }]));
  const pathPairs = scopeOracles.flatMap((x) => grid.map((g) => ({ oracle: x, block: g.block })));
  const pathPx = await oraclePrices(c, pathPairs);
  const pathOf = new Map<string, (bigint | null)[]>(scopeOracles.map((x, i) => [x, pathPx.slice(i * grid.length, (i + 1) * grid.length)]));
  const mHeaders = await pullHeaders(c, [...new Set(mLiqs.map((l) => l.block))].filter((b) => !allHeaders.has(b)));
  for (const [b, h] of mHeaders) { allHeaders.set(b, h); tsMap.set(b, h.timestamp); }
  stage('morpho_prices');
  const tok = (a: string) => scope.tokens.get(a)!;
  const mLiqRows: ChainRow[] = mLiqs.map((l, i) => {
    const m = marketById.get(l.id)!;
    const lt = tok(m.loanToken);
    const ct = tok(m.collateralToken);
    const pPre = liqPx[2 * i]!;
    const pPost = liqPx[2 * i + 1]!;
    const seizedLoanRaw = pPre === null ? null : (l.seizedAssets * pPre) / 10n ** 36n;
    const usd = stableUsd(lt.symbol);
    const lif = liquidationIncentive(m.lltv);
    return {
      block: l.block, ts: tsMap.get(l.block)!, tx_index: l.txIndex, log_index: l.logIndex, tx_hash: l.txHash, market_id: l.id, loan_symbol: lt.symbol,
      collateral_symbol: ct.symbol, usde_family: scope.inScope.get(l.id)!.usdeFamily, oracle_class: oracleClass.get(m.oracle)?.cls ?? null,
      caller_hash: hash(l.caller), borrower_hash: hash(l.borrower), repaid_assets_raw: l.repaidAssets, repaid_shares_raw: l.repaidShares,
      seized_assets_raw: l.seizedAssets, bad_debt_assets_raw: l.badDebtAssets, bad_debt_shares_raw: l.badDebtShares,
      repaid_units: unitsOf(l.repaidAssets, lt.decimals), seized_units: unitsOf(l.seizedAssets, ct.decimals), bad_debt_units: unitsOf(l.badDebtAssets, lt.decimals),
      repaid_usd: usd === null ? null : unitsOf(l.repaidAssets, lt.decimals) * usd, bad_debt_usd: usd === null ? null : unitsOf(l.badDebtAssets, lt.decimals) * usd,
      oracle_price_pre_raw: pPre, oracle_price_post_raw: pPost,
      seized_value_loan_units_pre: seizedLoanRaw === null ? null : unitsOf(seizedLoanRaw, lt.decimals), lltv: unitsOf(m.lltv, 18), lif_code: unitsOf(lif, 18),
      lif_implied: seizedLoanRaw === null || l.repaidAssets === 0n ? null : Number((seizedLoanRaw * 10n ** 12n) / l.repaidAssets) / 1e12,
    };
  });
  const usdLabel = `repaid_usd / bad_debt_usd = units × USD_STABLE_USD (${USD_STABLE_USD}; assumption) for USD-stable loan tokens (USD_STABLE_SYMBOLS); null otherwise`;
  write('morpho_liquidations', mLiqRows, {
    sortKey: ['block', 'log_index'], blocks: { from: W.fromBlock, to: W.toBlock }, puller: E1_PULLERS.morpho, columns: MORPHO_LIQUIDATION_COLUMNS, stages: ['morpho_scope', 'feeds', 'morpho_prices'],
    labels: { wallet_hash: saltLabel, usd: usdLabel, oracle_class: 'morpho_oracles.collateral_leg_class of the market\'s oracle' },
    notes: ['oracle_price_*_raw = IOracle.price() at N−1 / N (scale 1e36 + loanDec − collDec); lif_implied = seized × price_pre / 1e36 / repaid; lif_code = min(1.15, 1/(1 − 0.3·(1 − lltv))) (Morpho.sol:366-369)'],
  });
  const mByMarket = new Map<string, typeof mLiqs>();
  for (const l of mLiqs) mByMarket.set(l.id, [...(mByMarket.get(l.id) ?? []), l]);
  const minOf = (xs: readonly (bigint | null)[]) => {
    let best: { v: bigint; i: number } | null = null;
    xs.forEach((v, i) => { if (v !== null && (!best || v < best.v)) best = { v, i }; });
    return best as { v: bigint; i: number } | null;
  };
  const mMarketRows: ChainRow[] = scopeIds.map((id) => {
    const m = marketById.get(id)!;
    const lt = tok(m.loanToken);
    const ct = tok(m.collateralToken);
    const s = scope.inScope.get(id)!;
    const ts0 = scope.totalsStart.get(id) ?? null;
    const ts1 = scope.totalsEnd.get(id) ?? null;
    const ls = mByMarket.get(id) ?? [];
    const sum = (f: (l: (typeof mLiqs)[number]) => bigint) => ls.reduce((a, l) => a + f(l), 0n);
    const usd = stableUsd(lt.symbol);
    const cls = oracleClass.get(m.oracle) ?? null;
    const path = pathOf.get(m.oracle) ?? [];
    const mn = minOf(path);
    const p0 = path[0] ?? null;
    return {
      id, loan_token: m.loanToken, loan_symbol: lt.symbol, loan_decimals: lt.decimals, collateral_token: m.collateralToken, collateral_symbol: ct.symbol,
      collateral_decimals: ct.decimals, oracle: m.oracle, irm: m.irm, lltv_wad: m.lltv, lltv: unitsOf(m.lltv, 18), created_block: m.createdBlock,
      usde_family: s.usdeFamily, collateral_chain: (scope.chains.get(m.collateralToken) ?? [{ address: m.collateralToken, via: 'self' }]).map((x) => `${scope.symbols.get(x.address) ?? x.address}(${x.via})`),
      scope: [s.liquidated ? 'liquidated_in_ev1' : null, s.usdeFamily && s.borrowStart !== null ? 'usde_family_borrow' : null].filter((x): x is string => x !== null),
      start_block: W.fromBlock, total_supply_assets_start_raw: ts0?.totalSupplyAssets ?? null, total_borrow_assets_start_raw: ts0?.totalBorrowAssets ?? null,
      borrow_start_units: ts0 ? unitsOf(ts0.totalBorrowAssets, lt.decimals) : null, last_update_start: ts0 ? Number(ts0.lastUpdate) : null,
      end_block: W.toBlock, total_borrow_assets_end_raw: ts1?.totalBorrowAssets ?? null, borrow_end_units: ts1 ? unitsOf(ts1.totalBorrowAssets, lt.decimals) : null,
      liquidations: ls.length, repaid_units: unitsOf(sum((l) => l.repaidAssets), lt.decimals), seized_units: unitsOf(sum((l) => l.seizedAssets), ct.decimals),
      bad_debt_units: unitsOf(sum((l) => l.badDebtAssets), lt.decimals), repaid_usd: usd === null ? null : unitsOf(sum((l) => l.repaidAssets), lt.decimals) * usd,
      bad_debt_usd: usd === null ? null : unitsOf(sum((l) => l.badDebtAssets), lt.decimals) * usd,
      oracle_type: structs.get(m.oracle)?.type ?? null, oracle_class: cls?.cls ?? null, oracle_class_reason: cls?.reason ?? null, oracle_current: cls?.via ?? null,
      oracle_price_start_raw: p0, oracle_price_min_raw: mn ? mn.v : null, oracle_price_min_block: mn ? grid[mn.i]!.block : null,
      oracle_price_end_raw: path[path.length - 1] ?? null, oracle_min_vs_start: mn && p0 !== null && p0 > 0n ? Number((mn.v * 10n ** 12n) / p0) / 1e12 - 1 : null,
    };
  });
  for (const id of scopeIds) {
    const t = scope.totalsStart.get(id);
    if (t) cands.push({ kind: 'morpho_market_borrow', table: 'morpho_markets', block: W.fromBlock, to: MORPHO_BLUE, sig: FN.morphoMarket.sig, args: [id], returns: ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'], field: 'total_borrow_assets_start_raw', valueIndex: 2, written: t.totalBorrowAssets });
  }
  write('morpho_markets', mMarketRows, {
    sortKey: 'id', blocks: { from: MORPHO_BLUE_DEPLOY_BLOCK, to: W.toBlock }, puller: E1_PULLERS.morpho, columns: MORPHO_MARKET_COLUMNS, stages: ['morpho_scope', 'feeds', 'morpho_prices'],
    labels: { usd: usdLabel, usde_family: 'collateral whose PT → SY.yieldToken / ERC-4626 asset() / SY.assetInfo() chain reaches USDe (chain-backed); symbols prefiltered by MORPHO_USDE_PREFILTER (e1/config.ts)',
      scope: `every market with a Liquidate in ${W.fromBlock}…${W.toBlock}, plus USDe-family markets created by ${W.fromBlock} with ≥ MORPHO_MIN_BORROW_UNITS borrowed there`,
      oracle_path: 'oracle_price_min_* over the depth grid (blocks table roles grid:*)' },
    notes: ['markets from every CreateMarket log since Morpho Blue\'s deployment (block 18,883,124); totals = market(id) as stored (no accrual since lastUpdate)'],
  });
  const oracleMarkets = new Map<string, string[]>();
  for (const id of scopeIds) { const x = marketById.get(id)!.oracle; oracleMarkets.set(x, [...(oracleMarkets.get(x) ?? []), id]); }
  const describedOracles = [...structs.keys()].sort();
  // wrappers' primary / backup oracles serve the wrapper's markets
  const serves = new Map<string, string[]>();
  for (const [x, ms] of oracleMarkets) {
    serves.set(x, [...(serves.get(x) ?? []), ...ms]);
    const st = structs.get(x);
    if (st?.type === 'meta_primary_backup') for (const sub of [st.primary, st.backup, st.current]) if (sub && sub !== x) serves.set(sub, [...new Set([...(serves.get(sub) ?? []), ...ms])]);
  }
  write('morpho_oracles', describedOracles.map((x) => {
    const s = structs.get(x)!;
    const ms = oracleMarkets.get(x) ?? [];
    const famServed = (serves.get(x) ?? []).some((id) => scope.inScope.get(id)!.usdeFamily);
    const cls: OracleClass = famServed ? classifyOracle(x, structs, feeds, vaultSymbols) : { cls: 'unknown', reason: 'n/a: no USDe-family market uses this oracle', baseLeaves: [], quoteLeaves: [], via: null };
    return {
      oracle: x, block: s.block, type: s.type, markets: ms, usde_family_markets: ms.filter((id) => scope.inScope.get(id)!.usdeFamily),
      collateral_leg_class: famServed ? cls.cls : null, collateral_leg_reason: cls.reason, current_oracle: s.current, primary_oracle: s.primary, backup_oracle: s.backup,
      deviation_threshold_wad: s.deviationThreshold, base_vault: s.baseVault, base_vault_symbol: s.baseVault ? vaultSymbols.get(s.baseVault) ?? null : null,
      base_vault_sample: s.baseVaultSample, quote_vault: s.quoteVault, quote_vault_symbol: s.quoteVault ? vaultSymbols.get(s.quoteVault) ?? null : null,
      quote_vault_sample: s.quoteVaultSample, base_feeds: s.baseFeeds, quote_feeds: s.quoteFeeds, scale_factor: s.scaleFactor, price_raw: s.priceRaw,
      base_leaves: cls.baseLeaves.map((l) => ({ ...l })), quote_leaves: cls.quoteLeaves.map((l) => ({ ...l })),
    };
  }), {
    sortKey: 'oracle', blocks: { from: W.fromBlock, to: W.fromBlock }, puller: E1_PULLERS.morpho, columns: MORPHO_ORACLE_COLUMNS, stages: ['morpho_scope', 'feeds'],
    labels: { collateral_leg_class: 'market_price = a base-side leaf is a market price of a USDe-family asset or a Pendle AMM TWAP; fixed_or_fundamental = every base-side leaf is a rate, schedule, constant or another asset\'s market price (e1/morphoE1.ts classifyOracle); null = the oracle serves no USDe-family market (the class answers MQ-7 only)' },
    notes: ['types from which getters answered (MorphoChainlinkOracleV2 BASE_FEED_1 + SCALE_FACTOR; a primary/backup wrapper currentOracle + primaryOracle); wrappers\' primary and backup oracles are rows too'],
  });
  const pathRows: ChainRow[] = [];
  for (const x of scopeOracles) {
    const ms = oracleMarkets.get(x) ?? [];
    const m0 = marketById.get(ms[0]!)!;
    const ld = tok(m0.loanToken).decimals;
    const cd = tok(m0.collateralToken).decimals;
    const path = pathOf.get(x)!;
    const p0 = path[0] ?? null;
    grid.forEach((g, i) => {
      const v = path[i] ?? null;
      pathRows.push({ oracle: x, block: g.block, ts: g.ts, grid_kind: g.kind, price_raw: v, price: v === null ? null : oraclePx(v, ld, cd), scale_decimals: 36 + ld - cd,
        vs_start: v === null || p0 === null || p0 === 0n ? null : Number((v * 10n ** 12n) / p0) / 1e12 - 1 });
      if (v !== null && i % 37 === 0) cands.push({ kind: 'morpho_oracle_price', table: 'morpho_oracle_paths', block: g.block, to: x, sig: FN.oraclePrice.sig, args: [], returns: ['uint256'], field: 'price_raw', valueIndex: 0, written: v });
    });
  }
  write('morpho_oracle_paths', pathRows, {
    sortKey: ['oracle', 'block'], blocks: { from: grid[0]!.block, to: grid[grid.length - 1]!.block }, puller: E1_PULLERS.morpho, columns: MORPHO_ORACLE_PATH_COLUMNS, stages: ['morpho_scope', 'morpho_prices'],
    notes: ['price = price_raw / 10^scale_decimals (loan units per collateral unit) with the decimals of the first in-scope market using the oracle'],
  });
  const fam = mMarketRows.filter((r) => r.usde_family === true);
  summary.morpho = {
    liquidations: mLiqs.length, markets_liquidated: mByMarket.size, scope: scopeIds.length,
    usde_family_markets: fam.length, usde_family_borrow_start_units: fam.reduce((s, r) => s + ((r.borrow_start_units as number | null) ?? 0), 0),
    usde_family_borrow_start_units_by_class: fam.reduce<Record<string, number>>((acc, r) => { const k = String(r.oracle_class); acc[k] = (acc[k] ?? 0) + ((r.borrow_start_units as number | null) ?? 0); return acc; }, {}),
    usde_family_markets_by_class: fam.reduce<Record<string, number>>((acc, r) => { const k = String(r.oracle_class); acc[k] = (acc[k] ?? 0) + 1; return acc; }, {}),
    usde_family_market_price: fam.filter((r) => r.oracle_class === 'market_price').map((r) => ({ id: r.id, pair: `${r.collateral_symbol}/${r.loan_symbol}`, lltv: r.lltv, borrow_start: r.borrow_start_units, liquidations: r.liquidations, repaid: r.repaid_units, oracle_min_vs_start: r.oracle_min_vs_start })),
    usde_family_fixed: fam.filter((r) => r.oracle_class === 'fixed_or_fundamental').map((r) => ({ pair: `${r.collateral_symbol}/${r.loan_symbol}`, borrow_start: r.borrow_start_units, liquidations: r.liquidations })),
    usde_family_unknown: fam.filter((r) => r.oracle_class === 'unknown' || r.oracle_class === null).map((r) => ({ id: r.id, pair: `${r.collateral_symbol}/${r.loan_symbol}`, reason: r.oracle_class_reason })),
    usde_family_liquidations: mLiqRows.filter((r) => r.usde_family === true).map((r) => ({ block: r.block, pair: `${r.collateral_symbol}/${r.loan_symbol}`, repaid: r.repaid_units, seized: r.seized_units, bad_debt: r.bad_debt_units, oracle_class: r.oracle_class })),
  };

  // ---------------------------------------------------------------------------------------------------------------
  // Chainlink rounds over the census window
  // ---------------------------------------------------------------------------------------------------------------
  const liqAssets = [...new Set(aLiqs.flatMap((l) => [l.collateral, l.debt]))];
  const roots = new Set<string>([
    ...liqAssets.map((a) => snapStart.get(a)!.source).filter((s): s is string => s !== null),
    ...CHAINLINK_PROXIES.map((p) => p.proxy),
    ...[...scope.inScope.entries()].filter(([, v]) => v.usdeFamily).flatMap(([id]) => {
      const st = structs.get(marketById.get(id)!.oracle);
      const subs = st?.type === 'meta_primary_backup' ? [st.primary, st.backup].filter((x): x is string => x !== null).map((x) => structs.get(x)!) : st ? [st] : [];
      return subs.flatMap((s) => [...s.baseFeeds, ...s.quoteFeeds]);
    }),
  ]);
  const reach = new Map<string, FeedNode>();
  const walk = (a: string) => {
    const n = feeds.get(a);
    if (!n || reach.has(a)) return;
    reach.set(a, n);
    for (const k of ['aggregator', 'asset_to_usd', 'base_to_usd', 'peg_to_base', 'asset_to_peg', 'active', 'feed_1', 'feed_2']) if (n.pointers[k]) walk(n.pointers[k]!);
  };
  for (const r of roots) walk(r);
  let aggs: Aggregator[] = aggregatorsOf(reach);
  // a proxy that changed aggregator inside the census window contributes both
  const proxyNodes = [...reach.values()].filter((n) => n.type === 'chainlink_proxy');
  const aggEnds = await callAt(c, proxyNodes.flatMap((n) => [census.fromBlock, census.toBlock].map((b) => ({ to: n.address, sig: E1_FN.aggregator.sig, returns: ['address'], block: b }))));
  const aggAtEnds = proxyNodes.map((n, i) => {
    const a = aggEnds[2 * i]!;
    const b = aggEnds[2 * i + 1]!;
    return { proxy: n.address, first: a.ok ? String(a.values[0]).toLowerCase() : null, last: b.ok ? String(b.values[0]).toLowerCase() : null };
  });
  const changedAggs = aggAtEnds.filter((x) => x.first !== x.last || x.first !== reach.get(x.proxy)!.pointers.aggregator);
  if (changedAggs.length) {
    const extra = await describeFeeds(c, changedAggs.flatMap((x) => [x.first, x.last]).filter((a): a is string => a !== null && !reach.has(a)), W.fromBlock);
    for (const [a, n] of extra) { reach.set(a, n); feeds.set(a, n); }
    aggs = aggregatorsOf(reach);
    for (const x of changedAggs) for (const a of [x.first, x.last]) if (a && !aggs.some((g) => g.address === a)) { const n = reach.get(a); if (n?.decimals != null) aggs.push({ address: a, description: n.description, decimals: n.decimals, proxies: [x.proxy] }); }
  }
  summary.proxy_aggregator_changes = changedAggs;
  const rounds: Round[] = await pullRounds(c, aggs.map((a) => a.address), census.fromBlock, census.toBlock);
  const seedRows: Seed[] = await pullSeeds(c, aggs.map((a) => a.address), census.fromBlock - 1);
  const rHeaders = await pullHeaders(c, [...new Set(rounds.map((r) => r.block))].filter((b) => !allHeaders.has(b)));
  for (const [b, h] of rHeaders) { allHeaders.set(b, h); tsMap.set(b, h.timestamp); }
  tsMap.set(census.fromBlock - 1, allHeaders.get(census.fromBlock - 1)!.timestamp);
  stage('rounds');
  write('chainlink_rounds', roundRows({ aggs, rounds, seeds: seedRows, ts: tsMap, ev1: W }), {
    sortKey: ['aggregator', 'block', 'log_index'], blocks: { from: census.fromBlock - 1, to: census.toBlock }, puller: E1_PULLERS.rounds, columns: ROUND_COLUMNS, stages: ['feeds', 'rounds'],
    labels: { scope: 'aggregators under: the AaveOracle source of every asset in aave_liquidations, the CHAINLINK_PROXIES (e1/config.ts), and the feeds of USDe-family Morpho oracles' },
    notes: ['kind=round: AnswerUpdated(current, roundId, updatedAt) logs; kind=seed: latestRoundData() at the block before the census window (log_index −1)',
      `spec §5 kit ETH/USD aggregator ${KIT_ETH_USD_AGGREGATOR} is Aave's ETH/USD source; the public ETH/USD proxy ${CHAINLINK_PROXIES[0]!.proxy} reads aggregator ${feeds.get(CHAINLINK_PROXIES[0]!.proxy)?.pointers.aggregator}`],
  });
  for (const s of seedRows) cands.push({ kind: 'chainlink_seed', table: 'chainlink_rounds', block: s.block, to: s.aggregator, sig: E1_FN.latestRoundData.sig, args: [], returns: ['uint80', 'int256', 'uint256', 'uint256', 'uint80'], field: 'answer_raw', valueIndex: 1, written: s.answer });
  summary.rounds = Object.fromEntries(aggs.map((a) => [`${a.description} ${a.address}`, { census_window: rounds.filter((r) => r.aggregator === a.address).length, ev1: rounds.filter((r) => r.aggregator === a.address && r.block >= W.fromBlock && r.block <= W.toBlock).length }]));

  // oracle_feeds (after the aggregator walk so added nodes are included)
  const usedBy = new Map<string, string[]>();
  const use = (a: string | null | undefined, who: string) => { if (a) usedBy.set(a, [...new Set([...(usedBy.get(a) ?? []), who])]); };
  for (const a of ctx.reserves) use(snapStart.get(a)!.source, `aave:${tokens.get(a)!.symbol}`);
  for (const [x, s] of structs) for (const f of [...s.baseFeeds, ...s.quoteFeeds]) use(f, `morpho_oracle:${x}`);
  for (const p of CHAINLINK_PROXIES) use(p.proxy, `chainlink_proxy:${p.key}`);
  for (const a of aggs) use(a.address, 'round_log');
  write('oracle_feeds', [...feeds.values()].map((n) => ({
    address: n.address, block: n.block, type: n.type, description: n.description, decimals: n.decimals, latest_answer_raw: n.latest_answer_raw,
    latest_answer: n.latest_answer_raw !== null && n.decimals !== null ? unitsOf(BigInt(n.latest_answer_raw), n.decimals) : null,
    prices_symbol: n.prices_symbol, class: n.class, class_reason: n.class_reason, pointers: n.pointers, params: n.params, code_bytes: n.code_bytes,
    implementation: n.implementation, leaves: n.class === 'composite' ? feedLeaves(feeds, n.address).map((l) => ({ ...l })) : [], used_by: (usedBy.get(n.address) ?? []).sort(),
  })), {
    sortKey: 'address', blocks: { from: W.fromBlock, to: W.fromBlock }, puller: E1_PULLERS.feeds, stages: ['aave_state', 'feeds', 'rounds'],
    columns: ['address', 'block', 'type', 'description', 'decimals', 'latest_answer_raw', 'latest_answer', 'prices_symbol', 'class', 'class_reason', 'pointers', 'params', 'code_bytes', 'implementation', 'leaves', 'used_by'],
    labels: { class: 'market / fundamental / fixed / composite / unknown (e1/feeds.ts classifyNode; types from which getters answered)' },
    notes: ['roots: every AaveOracle source at the window start and end, every feed of an in-scope Morpho oracle, the CHAINLINK_PROXIES; pointers walked to the leaves (FEED_WALK_DEPTH)'],
  });
  for (const n of feeds.values()) if (n.latest_answer_raw !== null && n.type !== 'redstone') cands.push({ kind: 'feed_latest_answer', table: 'oracle_feeds', block: W.fromBlock, to: n.address, sig: E1_FN.latestAnswer.sig, args: [], returns: ['int256'], field: 'latest_answer_raw', valueIndex: 0, written: BigInt(n.latest_answer_raw) });
  summary.aave_usde_pricing = Object.fromEntries(ctx.reserves.filter((a) => /usde/i.test(tokens.get(a)!.symbol)).map((a) => {
    const s = snapStart.get(a)!.source!;
    return [tokens.get(a)!.symbol, { source: s, description: feeds.get(s)?.description ?? null, leaves: feedLeaves(feeds, s).map((l) => `${l.description ?? l.address} [${l.class}]`) }];
  }));

  // ---------------------------------------------------------------------------------------------------------------
  // Curve depth and the USDe price path
  // ---------------------------------------------------------------------------------------------------------------
  const disc = await discoverPools(c, W.fromBlock);
  for (const k of disc.checks) checks.push({ role: `curve_pool:${disc.pools.find((p) => p.pool === k.address)?.name ?? ''}`, check: k });
  stage('curve_pools');
  write('curve_pools', curvePoolRows(disc.pools, disc.tokens, W.fromBlock), {
    sortKey: 'pool', blocks: { from: W.fromBlock, to: W.fromBlock }, puller: E1_PULLERS.curve, columns: CURVE_POOL_COLUMNS, stages: ['curve_pools'],
    labels: { value_usd_assumed: `Σ balance × ERC-4626 rate × USD_STABLE_USD (${USD_STABLE_USD}; assumption, used only for the selection threshold)`,
      included: 'quote USDC/USDT, or value ≥ CURVE_LARGE_POOL_USD (e1/config.ts)' },
    notes: ['pools from the Curve MetaRegistry find_pools_for_coins((USDe | sUSDe), CURVE_PAIR_QUOTES) at the window start'],
  });
  const vr = await vaultRates(c, [...new Set(disc.pools.filter((p) => p.included).flatMap((p) => p.coins))], disc.tokens, W.fromBlock);
  const vaultAsset = new Map([...vr].filter(([, v]) => v !== null).map(([k, v]) => [k, v!.asset]));
  for (const [v, a] of vaultAsset) {
    const at = await readTokens(c, [a], W.fromBlock);
    if (at.get(a)!.decimals !== 18 || disc.tokens.get(v)!.decimals !== 18) throw new Error(`pull e1: vault coin ${v} or its asset is not 18 dp (rate scaling assumes 18)`);
  }
  const dctx: DepthContext = { pools: disc.pools, tokens: disc.tokens, vaultAsset, feedProxy: proxies.map };
  const depth = await pullDepth(c, dctx, grid, (d, t) => log(`e1: depth ${d}/${t}`));
  const deepest = deepestPool(dctx, depth.points, grid[0]!.block);
  stage('curve_depth');
  write('usde_depth', depthRows(dctx, depth.points, grid), {
    sortKey: ['pool', 'block'], blocks: { from: grid[0]!.block, to: grid[grid.length - 1]!.block }, puller: E1_PULLERS.curve, columns: USDE_DEPTH_COLUMNS, stages: ['feeds', 'curve_pools', 'curve_depth'],
    labels: { sizes: `DEPTH_SIZES_USD (e1/config.ts): USD sizes converted at USD_STABLE_USD (${USD_STABLE_USD}) per USDe and the coin's ERC-4626 rate`,
      usd: 'quote coin → USD with its Chainlink feed at the block (QUOTE_USD_FEED; ERC-4626 quote coins × convertToAssets); no $1 assumption in usde_usd_mid / avg_usd_per_usde' },
    notes: ['dy_raw[size] = get_dy(usde_index, quote_index, dx_raw[size]) (fees included); mid_sell / mid_buy = 1-unit get_dy each way; usde_usd_sell_1unit / usde_usd_buy_1unit = those quotes in USD per USDe; usde_usd_mid = their geometric mean (curveE1.ts USDE_MID_RULE: the fee cancels); slippage_bps_vs_mid = (1 − avg / usde_usd_mid) × 1e4 (fee and impact included)',
      'get_p0_raw / price_oracle0_raw: coin 1 in rate-adjusted coin-0 units (1e18), CurveStableSwapNG.vy:1427,1445'],
  });
  depth.points.forEach((d, i) => {
    if (i % 41 !== 0) return;
    const p = disc.pools.find((x) => x.pool === d.pool)!;
    const s = d.sizes[6]!;
    if (s.dyRaw !== null) cands.push({ kind: 'curve_get_dy', table: 'usde_depth', block: d.block, to: d.pool, sig: FN.curveGetDy.sig, args: [BigInt(p.u!), BigInt(p.q!), s.dxRaw], returns: ['uint256'], field: `dy_raw.${s.sizeUsd}`, valueIndex: 0, written: s.dyRaw });
  });
  const prices = o.thirdParty?.prices === undefined ? loadCensusPrices() : o.thirdParty.prices;
  const usdeKey = 'usde_usd';
  const usdeDec = proxies.map.get(usdeKey)!.decimals;
  const usdeFeed = new Map<number, number | null>(grid.map((g) => { const v = depth.feedAnswers.get(g.block)?.get(usdeKey) ?? null; return [g.block, v === null ? null : unitsOf(v, usdeDec)]; }));
  const ppRows = pricePathRows({ ctx: dctx, points: depth.points, grid, deepest, usdeFeed, membraneApp: prices ? { startTs: prices.startTs, step: prices.stepSeconds, values: prices.columns.usdeOnchain ?? [] } : null });
  write('usde_price_path', ppRows, {
    sortKey: 'block', blocks: { from: grid[0]!.block, to: grid[grid.length - 1]!.block }, puller: E1_PULLERS.curve, columns: USDE_PRICE_PATH_COLUMNS, stages: ['feeds', 'curve_pools', 'curve_depth'],
    labels: { usde_usd_deepest: `the deepest pool's mid in USD per USDe (curveE1.ts USDE_MID_RULE = ${USDE_MID_RULE}); usde_usd_kit = the kit pool's 1-unit sell quote in USD`, deepest_pool: `most USD out for a $${1_000_000} USDe-equivalent sale at the window start among the selected pools (DEEPEST_POOL_SIZE_USD)`,
      membrane_app: 'membrane-app@28c674d prices-1m.json columns.usdeOnchain (Curve USDe/USDC quote for 1 USDe, per minute): the value keyed by the minute that ENDS at the grid tick (its minute-end clock, measured: see findings curve.summary)' },
  });
  // trades of the selected pools in EV-1 (headers for their blocks)
  const tradeLogs = await pullTrades(c, disc.pools, disc.tokens, W.fromBlock, W.toBlock, (b) => tsMap.get(b) ?? allHeaders.get(b)?.timestamp, hash);
  stage('curve_trades');
  write('curve_trades', tradeLogs.rows, {
    sortKey: ['block', 'log_index'], blocks: { from: W.fromBlock, to: W.toBlock }, puller: E1_PULLERS.curve, columns: CURVE_TRADE_COLUMNS, stages: ['curve_pools', 'curve_trades'],
    labels: { wallet_hash: saltLabel }, notes: ['every TokenExchange of the selected curve_pools in EV-1 (spec §8.1 (c) "USDe trades"); price = quote units per USDe-family coin unit'],
  });
  const sells = tradeLogs.rows.filter((r) => r.usde_side === 'sell_usde');
  const pp = ppRows.filter((r) => r.usde_usd_deepest !== null);
  const minRow = pp.reduce<ChainRow | null>((a, r) => (!a || (r.usde_usd_deepest as number) < (a.usde_usd_deepest as number) ? r : a), null);
  const kitRows = ppRows.filter((r) => r.kit_minus_membrane_app !== null);
  summary.curve = {
    trades: tradeLogs.rows.length, usde_family_coin_units_sold: sells.reduce((a, r) => a + (r.sold_units as number), 0),
    lowest_trade_price: sells.reduce<ChainRow | null>((a, r) => (r.price_quote_per_usde_coin !== null && (!a || (r.price_quote_per_usde_coin as number) < (a.price_quote_per_usde_coin as number)) ? r : a), null),
    pools_listed: disc.pools.length, pools_selected: disc.pools.filter((p) => p.included).map((p) => ({ pool: p.pool, name: p.name, value_usd_assumed: p.valueUsd, reason: p.reason })),
    deepest_pool: deepest, usde_usd_min_deepest: minRow ? { value: minRow.usde_usd_deepest, block: minRow.block, ts: minRow.ts } : null,
    // the file prints 5 decimals: half a unit of the last digit is the tolerance
    kit_vs_membrane_app: { points: kitRows.length, max_abs_diff: Math.max(0, ...kitRows.map((r) => Math.abs(r.kit_minus_membrane_app as number))), within_5e6: kitRows.filter((r) => Math.abs(r.kit_minus_membrane_app as number) <= 5e-6 + 1e-12).length },
    kit_1unit_min: (() => { const k = ppRows.filter((r) => r.usde_usdc_kit_1unit !== null).reduce<ChainRow | null>((a, r) => (!a || (r.usde_usdc_kit_1unit as number) < (a.usde_usdc_kit_1unit as number) ? r : a), null); return k ? { usdc_per_usde: k.usde_usdc_kit_1unit, usd: k.usde_usd_kit, block: k.block, ts: k.ts } : null; })(),
  };

  // ---------------------------------------------------------------------------------------------------------------
  // Third-party comparisons: census (membrane-app), kaskad, census feed identity, Aave price anchor
  // ---------------------------------------------------------------------------------------------------------------
  const roundsOf = (agg: string): RoundLog => {
    const a = aggs.find((x) => x.address === agg);
    if (!a) throw new Error(`pull e1: aggregator ${agg} not pulled`);
    const rs = rounds.filter((r) => r.aggregator === agg).map((r) => ({ block: r.block, logIndex: r.logIndex, answer: unitsOf(r.answer, a.decimals), ts: Number(r.updatedAt) }));
    const s = seedRows.find((x) => x.aggregator === agg)!;
    return { aggregator: agg, label: `${a.description} ${agg}`, rounds: rs, seed: { block: s.block, logIndex: -1, answer: unitsOf(s.answer, a.decimals), ts: Number(s.updatedAt) } };
  };
  const aggUnder = (proxyOrSource: string | null | undefined): string | null => {
    if (!proxyOrSource) return null;
    const n = feeds.get(proxyOrSource);
    return n?.type === 'chainlink_proxy' ? n.pointers.aggregator ?? null : n?.type === 'chainlink_aggregator' ? n.address : null;
  };
  const wethSrcAgg = aggUnder(snapStart.get(E1_TOKENS.WETH)?.source);
  const cbbtcSrcAgg = aggUnder(snapStart.get(E1_TOKENS.cbBTC)?.source);
  const pubEth = aggUnder(CHAINLINK_PROXIES.find((p) => p.key === 'eth_usd')!.proxy);
  const pubBtc = aggUnder(CHAINLINK_PROXIES.find((p) => p.key === 'btc_usd')!.proxy);
  const logs: { label: string; eth: RoundLog; btc: RoundLog }[] = [];
  if (wethSrcAgg && cbbtcSrcAgg) logs.push({ label: 'aave_sources', eth: roundsOf(wethSrcAgg), btc: roundsOf(cbbtcSrcAgg) });
  if (pubEth && pubBtc) logs.push({ label: 'public_proxies', eth: roundsOf(pubEth), btc: roundsOf(pubBtc) });
  const forCompare: LiqForCompare[] = aLiqs.map((l, i) => {
    const r = aRows[i]!;
    const dt = tokens.get(l.debt)!;
    const p = pre[i]!;
    return {
      block: l.block, logIndex: l.logIndex, txHash: l.txHash, ts: r.ts as number, user: l.user, liquidator: l.liquidator, collateral: l.collateral, debt: l.debt,
      collSymbol: r.collateral_symbol as string, debtSymbol: r.debt_symbol as string, debtToCover: unitsOf(l.debtToCover, dt.decimals), debtToCoverRaw: l.debtToCover,
      liquidatedCollateralRaw: l.liquidatedCollateral, preColl: r.pre_total_collateral_base as number | null, preDebt: r.pre_total_debt_base as number | null,
      preHf: r.pre_health_factor as number | null, intraBlockSeq: r.intra_block_seq as number,
      repaidUsdOraclePre: r.repaid_usd_oracle_pre as number | null,
      repaidUsdOraclePost: p.debtPricePost === null ? null : (unitsOf(l.debtToCover, dt.decimals) * Number(p.debtPricePost)) / Number(ctx.baseCurrencyUnit),
    };
  });
  const censusData = o.thirdParty?.census ?? loadCensus();
  const cc = compareCensus({ census: censusData.rows, liqs: forCompare, logs, hash });
  write('census_compare', cc.rows, {
    sortKey: 'user_hash', blocks: { from: census.fromBlock, to: census.toBlock }, puller: E1_PULLERS.census, columns: CENSUS_COMPARE_COLUMNS, stages: ['aave_state', 'aave_liquidations', 'feeds', 'rounds'],
    labels: { wallet_hash: saltLabel, census: 'membrane-app@28c674d public/data/oct10-2025/evidence.json cohort, chain = mainnet',
      rule: 'census pricing (CENSUS_RULES, e1/config.ts; build-evidence.ts legPrices): events kept when coll, debt, hf > 0 at N−1 and the debt leg is priced; aaveClosedUsd = min(Σ debtToCover × price, debtUsd)' },
    notes: [`summary: ${JSON.stringify(cc.summary)}`],
  });
  summary.census_compare = cc.summary;
  const kaskad = o.thirdParty?.kaskad === undefined ? loadKaskad() : o.thirdParty.kaskad;
  if (kaskad) {
    const kc = compareKaskad(kaskad.liquidations, forCompare.filter((l) => l.block >= W.fromBlock && l.block <= W.toBlock));
    write('kaskad_compare', kc.rows, {
      sortKey: ['tx_hash', 'log_index'], blocks: { from: kaskad.from, to: kaskad.to }, puller: E1_PULLERS.census, columns: KASKAD_COMPARE_COLUMNS, stages: ['aave_state', 'aave_liquidations'],
      labels: { kaskad: 'mryavascann/kaskad@ae1a3e57 (PR #11 head) scripts/data/oct10-liquidations.json' },
      notes: [`summary: ${JSON.stringify(kc.summary)}`],
    });
    summary.kaskad_compare = kc.summary;
  }
  // census feed identity: which aggregator reproduces prices-1m.json's oracle columns; Aave's price at N−1 vs the round in force
  const feedRows: ChainRow[] = [];
  if (prices) {
    const series: { col: string; desc: string; tol: number }[] = [
      { col: 'ethOracle', desc: 'ETH / USD', tol: 0.005 + 1e-9 }, { col: 'btcOracle', desc: 'BTC / USD', tol: 0.005 + 1e-9 }, { col: 'stethEthOracle', desc: 'STETH / ETH', tol: 0.00005 + 1e-12 },
    ];
    for (const s of series) {
      for (const a of aggs.filter((x) => x.description === s.desc)) {
        const r = compareSeries(prices.columns[s.col] ?? [], minuteSeries(roundsOf(a.address), prices.startTs, prices.stepSeconds, prices.count), s.tol);
        feedRows.push({ check: 'census_minute_column', series: s.col, candidate: a.address, label: `${a.description} (proxies ${a.proxies.join(',') || '-'})`, points: r.points, equal: r.equal, max_abs_diff: r.maxAbsDiff, tolerance: s.tol, verdict: r.points > 0 && r.equal === r.points ? 'reproduces' : r.equal / Math.max(1, r.points) > 0.95 ? 'mostly' : 'differs' });
      }
    }
  }
  for (const [sym, asset] of [['WETH', E1_TOKENS.WETH], ['cbBTC', E1_TOKENS.cbBTC]] as const) {
    const legs = aLiqs.map((l, i) => ({ l, p: pre[i]! })).flatMap(({ l, p }) => [
      ...(l.collateral === asset && p.collPricePre !== null ? [{ block: l.block, price: p.collPricePre }] : []),
      ...(l.debt === asset && p.debtPricePre !== null ? [{ block: l.block, price: p.debtPricePre }] : []),
    ]);
    const cands2 = aggs.filter((a) => a.description === (sym === 'WETH' ? 'ETH / USD' : 'BTC / USD'));
    for (const a of cands2) {
      const rs = rounds.filter((r) => r.aggregator === a.address);
      const sd = seedRows.find((x) => x.aggregator === a.address)!;
      const seedR: Round = { aggregator: a.address, block: sd.block, txIndex: -1, logIndex: -1, txHash: '', roundId: sd.roundId, answer: sd.answer, updatedAt: sd.updatedAt };
      let equal = 0; let maxAbs = 0;
      for (const x of legs) {
        const r = roundInForce(rs, seedR, x.block, 0);
        const v = r ? r.answer : null;
        if (v !== null && v === x.price) equal++;
        if (v !== null) maxAbs = Math.max(maxAbs, Math.abs(Number(v - x.price)) / 10 ** a.decimals);
      }
      feedRows.push({ check: 'aave_getAssetPrice_N-1', series: sym, candidate: a.address, label: `${a.description} (proxies ${a.proxies.join(',') || '-'})`, points: legs.length, equal, max_abs_diff: maxAbs, tolerance: 0, verdict: legs.length > 0 && equal === legs.length ? 'reproduces' : equal > 0 ? 'partly' : 'differs' });
    }
  }
  write('census_feeds', feedRows, {
    sortKey: ['check', 'series', 'candidate'], blocks: { from: census.fromBlock - 1, to: census.toBlock }, puller: E1_PULLERS.census, columns: CENSUS_FEED_COLUMNS, stages: ['aave_state', 'aave_liquidations', 'feeds', 'rounds'],
    notes: ['census_minute_column: prices-1m.json column vs the candidate aggregator\'s minute-start-in-force answer (round updatedAt ≤ minute start; seed = latestRoundData before the window); tolerance = half the file\'s last printed digit',
      'aave_getAssetPrice_N-1: AaveOracle.getAssetPrice at block N−1 of every WETH / cbBTC leg in aave_liquidations vs the candidate\'s last round with block ≤ N−1 (exact integer equality)'],
  });
  summary.census_feeds = feedRows.map((r) => `${r.check} ${r.series} ${r.candidate}: ${r.equal}/${r.points} ${r.verdict}`);

  // ---------------------------------------------------------------------------------------------------------------
  // contracts + cross-check + findings
  // ---------------------------------------------------------------------------------------------------------------
  write('contracts', checks.map(({ role, check: k }) => ({
    role, address: k.address, block: k.block, code_bytes: k.code_bytes, identity_sig: k.identity_sig,
    identity: (k.identity ?? []).map((v) => (typeof v === 'bigint' ? v.toString() : Array.isArray(v) ? JSON.stringify(v, (_, x) => (typeof x === 'bigint' ? x.toString() : x)) : String(v))), ok: k.ok,
  })), {
    sortKey: ['role', 'address', 'block'], blocks: { from: W.fromBlock, to: W.toBlock }, puller: E1_PULLERS.run, columns: ['role', 'address', 'block', 'code_bytes', 'identity_sig', 'identity', 'ok'], allowDuplicateKeys: true,
    stages: ['aave_state', 'morpho_scope', 'feeds', 'curve_pools'],
    notes: ['eth_getCode non-empty + one identity read checked at the block (Aave at start and end; Curve pools coins(0) = the registry\'s; Chainlink proxies description(); Morpho Blue idToMarketParams hashes to the id)'],
  });

  if (o.crosscheck !== false && cands.length > 0) {
    const cache = o.crossCheckCache === undefined ? createRpcCache(defaultRpcCacheDir(o.env)) : o.crossCheckCache;
    const rows = await crossCheck(c, cands, { n: E1_CROSSCHECK.sample, seed: E1_CROSSCHECK.seed, cache, endpoints: o.crossCheckEndpoints });
    let id = rows.length;
    rows.push(await crossCheckLogs(c, { address: ctx.pool, topics: [EV.aaveLiquidationCall.hash], fromBlock: census.fromBlock, toBlock: census.toBlock }, 'aave_liquidations', ++id, { endpoints: o.crossCheckEndpoints }));
    rows.push(await crossCheckLogs(c, { address: MORPHO_BLUE, topics: [EV.morphoLiquidate.hash], fromBlock: W.fromBlock, toBlock: W.toBlock }, 'morpho_liquidations', ++id, { endpoints: o.crossCheckEndpoints }));
    rows.push(await crossCheckLogs(c, { address: aggs.map((a) => a.address), topics: [E1_EV.answerUpdated.hash], fromBlock: census.fromBlock, toBlock: census.toBlock }, 'chainlink_rounds', ++id, { endpoints: o.crossCheckEndpoints }));
    rows.push(await crossCheckLogs(c, { address: disc.pools.filter((p) => p.included).map((p) => p.pool), topics: [E1_EV.curveTokenExchange.hash], fromBlock: W.fromBlock, toBlock: W.toBlock }, 'curve_trades', ++id, { endpoints: o.crossCheckEndpoints }));
    stage('crosscheck');
    summary.crosscheck = { n: rows.length, eth_call: rows.filter((r) => r.kind !== 'logs').length, matched: rows.filter((r) => r.match === true).length, hosts: [...new Set(rows.flatMap((r) => [r.primary_host, r.second_host]))].filter(Boolean) };
    write('crosscheck', rows, {
      sortKey: 'check_id', blocks: { from: census.fromBlock - 1, to: census.toBlock }, puller: E1_PULLERS.crosscheck, columns: [...CROSSCHECK_COLUMNS], stages: ['crosscheck'],
      labels: { sample: `${E1_CROSSCHECK.sample} eth_call values, seeded PRNG ${E1_CROSSCHECK.seed}, stratified by kind; plus getLogs re-reads of the Aave, Morpho, Chainlink and Curve log filters` },
    });
  }

  const f = (key: string, value: unknown, table: string, note: string | null = null): ChainRow => ({ key, value: value === undefined ? null : JSON.parse(JSON.stringify(value, (_, v) => (typeof v === 'bigint' ? v.toString() : v))), table, note });
  write('findings', [
    f('window.start', anchors.window_start, 'blocks'), f('window.end', anchors.window_end, 'blocks'), f('window.nominal_start_block', anchors.nominal_start_in_force, 'blocks'),
    f('window.nominal_end_block', anchors.nominal_end_in_force, 'blocks'), f('census.window', anchors.census_window, 'blocks'),
    f('aave.usde_family_pricing', summary.aave_usde_pricing, 'aave_params'), f('aave.liquidations', summary.aave_liquidations, 'aave_liquidations'),
    f('morpho.summary', summary.morpho, 'morpho_markets'), f('rounds.counts', summary.rounds, 'chainlink_rounds'), f('curve.summary', summary.curve, 'usde_price_path'),
    f('census.compare', summary.census_compare, 'census_compare'), f('kaskad.compare', summary.kaskad_compare ?? null, 'kaskad_compare'),
    f('census.feeds', summary.census_feeds, 'census_feeds'), f('crosscheck', summary.crosscheck ?? null, 'crosscheck'),
    f('proxy_aggregator_changes', summary.proxy_aggregator_changes, 'chainlink_rounds'), f('canonical', summary.canonical, 'provenance'),
  ], { sortKey: 'key', blocks: { from: census.fromBlock - 1, to: census.toBlock }, puller: E1_PULLERS.run, columns: ['key', 'value', 'table', 'note'], stages: [],
    notes: ['the run summary as rows (recomputed from the other tables by run-e1.ts); every value names the table it comes from'] });
  return { tables, summary };
}

/** Grid block lookup used by tests. */
export function gridBlockAt(grid: readonly GridPoint[], t: number): number | null {
  return blockAtOrBefore(grid.map((g) => ({ block: g.block, ts: g.ts })), t)?.block ?? null;
}

// ---------------------------------------------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------------------------------------------

function parseArgs(argv: readonly string[]): { createdAt?: string; out?: string; crosscheck: boolean } {
  const o: { createdAt?: string; out?: string; crosscheck: boolean } = { crosscheck: true };
  for (const a of argv) {
    const [k, v] = a.split('=', 2) as [string, string | undefined];
    if (k === '--created-at' && v) o.createdAt = v;
    else if (k === '--out' && v) o.out = v;
    else if (k === '--no-crosscheck') o.crosscheck = false;
    else throw new Error(`run-e1: unknown option ${a}`);
  }
  return o;
}

const isMain = import.meta.url === `file://${process.argv[1]}`;
if (isMain) {
  const args = parseArgs(process.argv.slice(2));
  const env = process.env;
  const t = Date.now();
  const log = (m: string) => console.error(`[${((Date.now() - t) / 1000).toFixed(1)}s] ${m}`);
  const client = clientFromEnv(env, { log });
  const createdAt = args.createdAt ?? env.RCD_CREATED_AT ?? new Date().toISOString();
  runE1({ client, dir: args.out ?? chainDir('e1'), createdAt, env, crosscheck: args.crosscheck, log })
    .then((r) => {
      console.log(JSON.stringify({ tables: r.tables, summary: r.summary, rpc: client.stats(), chain_id: E1_CHAIN_ID, kit_pool: KIT_CURVE_USDE_USDC }, (_, v) => (typeof v === 'bigint' ? v.toString() : v), 2));
    })
    .catch((e) => {
      console.error(`run-e1 failed: ${(e as Error).stack ?? e}`);
      process.exitCode = 1;
    });
}
