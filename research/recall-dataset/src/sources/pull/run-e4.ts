// E4 live pull → data/chain/e4/ (spec §5 E4, §6.2, §8.1 (b), §11 steps 3–5, MQ-7). Run:
//   NODE_USE_ENV_PROXY=1 node --experimental-strip-types --no-warnings src/sources/pull/run-e4.ts [options]   (npm run pull:e4)
// Options: --created-at=<ISO> (provenance time; default env RCD_CREATED_AT, else now), --out=<dir> (default data/chain/e4),
//   --only=<step,…> (steps: positions,market,flows,pendle,curve,vaults,calm,crosscheck; context and blocks always run),
//   --no-crosscheck. Env: FORK_URL / RECORDER_RPC_URL (keyed archive endpoint, preferred; never printed), RCD_SALT (wallet-hash
//   salt; default the repo's DEV_SALT, not private), RCD_RPC_CACHE_DIR / RCD_RPC_CACHE=off (response cache).
// Every value is block-pinned and read through clientFromEnv() and its response cache, so a re-run costs only cache reads.
// Tables are written only through writeChainTable() (chainStore.ts), which merges each table's provenance.

import { canonicalCheck, chainDir, diffReport, writeChainTable, type CanonicalCheckResult, type ChainRow, type ChainTableMeta } from '../chainStore.ts';
import { clientFromEnv, createRpcCache, defaultRpcCacheDir, describeClient, type RpcCache, type RpcClient, type RpcReport } from '../rpc.ts';
import { resolveSalt } from '../util.ts';
import { E4_ANCHORS } from '../events.ts';
import { units } from './common.ts';
import { LOAN_TOKEN_USD, liquidationIncentiveFactor, MORPHO_EXTRA_FN } from './morpho.ts';
import { PT_ASSET_USD } from './pendle.ts';
import { FN } from './selectors.ts';
import { MM_FN, WALK_BASIS_STORED } from './metamorpho.ts';
import {
  calmTargets, curveGrid, headerReader, headersOf, hourlyTargets, marketGrid, resolveTimestamps, vaultWindowBlocks, type GridPoint,
} from './e4/blocks.ts';
import { E4_CALM, E4_CROSSCHECK, E4_FLOW_WINDOW, E4_GRID, E4_MARKETS, E4_PULLERS, E4_T0, LOOPER_MIN_DEBT_USD } from './e4/config.ts';
import { buildE4Context, e4ContractSpecs, type E4Context } from './e4/context.ts';
import {
  EPISODE_COLUMNS, FLOW_COLUMNS, LIQUIDATION_COLUMNS, makeHasher, MARKET_STATE_COLUMNS, marketStateRows, ORACLE_COLUMNS, oracleRows,
  POSITION_COLUMNS, pullFlows, pullMarketSeries, pullPositionsT0, type MarketSeries,
} from './e4/morphoE4.ts';
import {
  IMPLIED_RATE_COLUMNS, PENDLE_MARKET_COLUMNS, PENDLE_STATE_COLUMNS, PENDLE_SWAP_COLUMNS, pendleMarketRow, pendleStateRows,
  pullImpliedRateRows, pullPendleSeries, pullPendleSwapRows,
} from './e4/pendleE4.ts';
import { CURVE_STATE_COLUMNS, curveStateRows, pullCurveSeries } from './e4/curveE4.ts';
import {
  LARGEST_COLUMNS, ownerKinds, pullLargestSeries, pullVaultsT0, SUPPLIER_COLUMNS, supplierRows, VAULTS_T0_COLUMNS, vaultsT0Rows, type VaultsT0,
} from './e4/vaultsE4.ts';
import { CALM_COLUMNS, pullCalmHistory, type CalmPoint } from './e4/calmE4.ts';
import { CROSSCHECK_COLUMNS, crossCheck, crossCheckLogs, type CrossCandidate } from './e4/crosscheck.ts';

export const E4_STEPS = ['positions', 'market', 'flows', 'pendle', 'curve', 'vaults', 'calm', 'crosscheck'] as const;
export type E4Step = (typeof E4_STEPS)[number];

export interface RunE4Options {
  client: RpcClient;
  dir: string;
  createdAt: string;
  env: Record<string, string | undefined>;
  only?: readonly E4Step[];
  crosscheck?: boolean;
  log?: (m: string) => void;
  /** Override the git info written into provenance (tests). */
  git?: ChainTableMeta['git'];
  /** The response cache the cross-check reads primary hosts from (default: the client's default cache dir; tests pass their own). */
  crossCheckCache?: RpcCache | null;
}

export interface RunE4Result {
  tables: Record<string, number>;
  summary: Record<string, unknown>;
}

const USD_LABEL = `LOAN_TOKEN_USD=${LOAN_TOKEN_USD} (USDC/USDT at $1; assumption, src/sources/pull/morpho.ts)`;

export async function runE4(o: RunE4Options): Promise<RunE4Result> {
  const c = o.client;
  const log = o.log ?? (() => {});
  const want = (s: E4Step) => !o.only || o.only.includes(s);
  const { salt, source: saltSource } = resolveSalt(o.env);
  const hash = makeHasher(salt);
  const saltLabel = `wallet_hash salt: ${saltSource}${saltSource === 'dev' ? ' (DEV_SALT: NOT private; set RCD_SALT before publishing)' : ''}`;
  const tables: Record<string, number> = {};
  const summary: Record<string, unknown> = { client: describeClient(c) };
  let mark: RpcReport = c.stats();
  const cands: CrossCandidate[] = [];
  const MK = ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'];
  let canonical: CanonicalCheckResult | undefined;
  /** The RPC report of the last table written with its own reads; `shareRpc` tables (derived from the same reads) reuse it. */
  let lastRpc: RpcReport | null = null;
  type WriteMeta = Omit<ChainTableMeta, 'created_at' | 'rpc' | 'git'> & { rpc?: RpcReport; shareRpc?: boolean };
  const write = (name: string, rows: readonly ChainRow[], meta: WriteMeta) => {
    const { shareRpc, rpc: given, ...rest } = meta;
    const now = c.stats();
    let rpc: RpcReport;
    if (given) { rpc = given; mark = now; } else if (shareRpc && lastRpc) { rpc = lastRpc; } else { rpc = diffReport(mark, now); mark = now; }
    if (!shareRpc) lastRpc = rpc;
    const e = writeChainTable(o.dir, name, rows, { ...rest, created_at: o.createdAt, rpc, git: o.git, canonical: rest.canonical ?? canonical });
    tables[name] = e.rows;
    log(`e4: wrote ${name} (${e.rows} rows, ${e.bytes} bytes${e.gzip ? ', gzip' : ''})`);
    return e;
  };

  // ---- blocks: t0 header, the hourly grid and calm targets resolved on chain ----
  const t0 = E4_T0;
  const h0 = (await headersOf(c, [t0])).get(t0)!;
  if (h0.timestamp !== E4_ANCHORS.t0.ts) throw new Error(`pull e4: t0 timestamp ${h0.timestamp} differs from events.ts ${E4_ANCHORS.t0.ts}`);
  const read = headerReader(c);
  const anchor = { block: t0, ts: h0.timestamp };
  const hourly = hourlyTargets(h0.timestamp);
  const calmT = calmTargets(h0.timestamp);
  const extraTargets = { ev4End: h0.timestamp + 86_400, ev4sEnd: h0.timestamp + 7 * 86_400, minus24h: h0.timestamp - 86_400 };
  const resolved = await resolveTimestamps(read, [...hourly.map((x) => x.ts), ...calmT.map((x) => x.ts), ...Object.values(extraTargets)], anchor);
  const grid = marketGrid(t0, hourly.map((x) => ({ ...x, block: resolved.get(x.ts)!.block })));
  const gridMap = new Map<number, GridPoint>(grid.map((p) => [p.block, p]));
  const calmPts: CalmPoint[] = calmT.map((x) => ({ kind: x.kind, label: x.label, target_ts: x.ts, block: resolved.get(x.ts)!.block, ts: resolved.get(x.ts)!.ts }));
  const anchors = {
    t0: { block: t0, ts: h0.timestamp },
    ev4_end_t0_plus_24h: resolved.get(extraTargets.ev4End)!,
    ev4s_end_t0_plus_7d: resolved.get(extraTargets.ev4sEnd)!,
    t0_minus_24h: resolved.get(extraTargets.minus24h)!,
  };
  summary.anchors = anchors;
  log(`e4: grid ${grid.length} blocks (${grid[0]!.block}…${grid[grid.length - 1]!.block}); calm ${calmPts.length} blocks; EV-4 end ${anchors.ev4_end_t0_plus_24h.block}, EV-4s end ${anchors.ev4s_end_t0_plus_7d.block}`);
  const firstBlock = Math.min(calmPts[0]!.block, grid[0]!.block);
  const lastBlock = grid[grid.length - 1]!.block;
  // canonical-chain check of the anchor blocks on two endpoints (block hashes; attached to every table's provenance)
  const anchorBlocks = [firstBlock, anchors.t0_minus_24h.block, t0 - 300, t0, t0 + 600, t0 + E4_GRID.stepTo, anchors.ev4_end_t0_plus_24h.block, lastBlock];
  canonical = await canonicalCheck(c, anchorBlocks);
  summary.canonical = { endpoints: canonical.endpoints, blocks: canonical.blocks, mismatches: canonical.mismatches.length };
  log(`e4: canonical check ${canonical.endpoints.join(' vs ')}: ${canonical.mismatches.length} mismatches over ${canonical.blocks} blocks`);
  if (canonical.mismatches.length) throw new Error(`pull e4: block hashes differ between endpoints at ${canonical.mismatches.map((m) => m.block).join(', ')}`);
  const allBlocks = [...new Set([...grid.map((p) => p.block), ...calmPts.map((p) => p.block)])].sort((a, b) => a - b);
  const hdr = await headersOf(c, allBlocks);
  const tsMap = new Map<number, number>([...hdr].map(([b, h]) => [b, h.timestamp]));
  write('blocks', allBlocks.map((b) => {
    const h = hdr.get(b)!;
    const g = gridMap.get(b);
    const cl = calmPts.filter((p) => p.block === b);
    const roles = [...(g ? [`grid:${g.cadence}${g.hour !== null ? `:h${g.hour}` : ''}`] : []), ...cl.map((p) => `calm:${p.kind}:${p.label}`)];
    for (const [k, v] of Object.entries(anchors)) if (v.block === b) roles.push(`anchor:${k}`);
    return { block: b, ts: h.timestamp, hash: h.hash, parent_hash: h.parentHash, roles };
  }), {
    sortKey: 'block', blocks: { from: allBlocks[0]!, to: allBlocks[allBlocks.length - 1]! }, puller: E4_PULLERS.blocks,
    labels: { grid: `every block t0${E4_GRID.perBlockFrom}…t0+${E4_GRID.perBlockTo}; every ${E4_GRID.step}th to t0+${E4_GRID.stepTo}; hourly by timestamp to t0.ts+7d (a choice, src/sources/pull/e4/config.ts E4_GRID)`,
      calm: `daily (last block ≤ 00:00Z) for ${E4_CALM.days} days before t0's day and that day; hourly t0.ts − h·3600 for h = 1…${E4_CALM.hours}` },
    notes: [`anchors: ${JSON.stringify(anchors)}`],
  });

  // ---- context: every contract verified at the earliest, t0 and the last block used ----
  const beforeCtx = c.stats();
  const ctx: E4Context = await buildE4Context(c, { t0, t0Ts: h0.timestamp, verifyAt: [firstBlock, lastBlock], log });
  const ctxRpc = diffReport(beforeCtx, c.stats());
  summary.decimals = {
    USDC: ctx.markets.usdc.loanToken.decimals, USDT: ctx.markets.usdt.loanToken.decimals, PT: ctx.pendle.ptDecimals, SY: ctx.pendle.syDecimals,
    YT: ctx.pendle.ytDecimals, reUSD: ctx.reusd.decimals, SY_asset: `${ctx.pendle.syAsset.address} (${ctx.pendle.syAsset.decimals} dp)`,
  };

  const roleOf = new Map(e4ContractSpecs({ feed: ctx.oracle.baseFeed1, pendleFactory: ctx.pendle.factory }).map((s) => [s.address.toLowerCase(), s.role]));
  roleOf.set(ctx.pendle.router, 'pendle_router');
  write('contracts', ctx.checks.map((k) => ({
    role: roleOf.get(k.address) ?? 'unknown', address: k.address, block: k.block, code_bytes: k.code_bytes, identity_sig: k.identity_sig,
    identity: (k.identity ?? []).map((v) => (typeof v === 'bigint' ? v.toString() : Array.isArray(v) ? JSON.stringify(v, (_, x) => (typeof x === 'bigint' ? x.toString() : x)) : String(v))),
    ok: k.ok,
  })), {
    sortKey: ['role', 'block'], blocks: { from: firstBlock, to: lastBlock }, puller: E4_PULLERS.context, rpc: ctxRpc,
    columns: ['role', 'address', 'block', 'code_bytes', 'identity_sig', 'identity', 'ok'],
    notes: ['eth_getCode non-empty + one identity read checked against the address kit (spec §5) at each block; the router check is code + the market factory\'s fee override for it'],
  });
  write('morpho_markets', E4_MARKETS.map((m) => {
    const x = ctx.markets[m.key];
    return {
      market: m.key, id: m.id, venue_id: m.venueId, loan_token: x.loanToken.address, loan_symbol: x.loanToken.symbol, loan_decimals: x.loanToken.decimals,
      collateral_token: x.collateralToken.address, collateral_symbol: x.collateralToken.symbol, collateral_decimals: x.collateralToken.decimals,
      oracle: x.oracle, oracle_base_feed_1: ctx.oracle.baseFeed1, oracle_feed_description: ctx.oracle.feedDescription, oracle_scale_factor: ctx.oracle.scaleFactor,
      oracle_other_feeds: ctx.oracle.otherFeeds, irm: x.irm, lltv_wad: x.lltv, lltv: Number(x.lltv) / 1e18, lif_wad: liquidationIncentiveFactor(x.lltv),
      created_block: x.createdBlock, created_tx: x.createdTx,
    };
  }), { sortKey: 'market', blocks: { from: Math.min(ctx.markets.usdc.createdBlock, ctx.markets.usdt.createdBlock), to: t0 }, puller: E4_PULLERS.context, shareRpc: true });

  // ---- vaults at t0 (owner kinds for flows; largest vaults for the series and calm history) ----
  let vaults: VaultsT0 | null = null;
  if (want('vaults') || want('flows') || want('calm')) {
    vaults = await pullVaultsT0(c, ctx, log);
    summary.vaults = Object.fromEntries(E4_MARKETS.map((m) => [m.key, {
      holders: vaults!.holdings[m.key].vaults.map((v) => ({ vault: v.vault, symbol: v.symbol, version: v.version, supply: units(v.supplyAssets, vaults!.holdings[m.key].loanDecimals) })),
      scanned: vaults!.holdings[m.key].scanned, suppliers: vaults!.suppliers[m.key].suppliers.length, sharesComplete: vaults!.suppliers[m.key].sharesComplete,
      by_kind: Object.fromEntries([...vaults!.suppliers[m.key].suppliers.reduce((acc, s) => acc.set(s.kind, (acc.get(s.kind) ?? 0) + units(s.supplyAssets, ctx.markets[m.key].loanToken.decimals)), new Map<string, number>())]),
    }]));
    if (want('vaults')) {
      write('metamorpho_vaults_t0', vaultsT0Rows(ctx, vaults), {
        sortKey: ['market', 'rank'], blocks: { from: t0, to: t0 }, puller: E4_PULLERS.vaults, columns: VAULTS_T0_COLUMNS,
        labels: { supply_assets_basis: 'market totals at lastUpdate (interest since then not accrued; accrual_gap_raw = totalAssets − Σ market supply − lostAssets)', walk_basis: WALK_BASIS_STORED },
        notes: [...E4_MARKETS.flatMap((m) => vaults!.holdings[m.key].labels.map((l) => `${m.key}: ${l}`)),
          'walk_liquidity = Σ over the withdraw queue of min(vault supply_i, market_i supply − borrow) (spec §6.2 "Vault, queue walk")'],
      });
      write('market_suppliers_t0', supplierRows(ctx, vaults, hash), {
        sortKey: ['market', 'address_hash'], blocks: { from: Math.min(ctx.markets.usdc.createdBlock, ctx.markets.usdt.createdBlock), to: t0 },
        puller: E4_PULLERS.vaults, columns: SUPPLIER_COLUMNS, labels: { wallet_hash: saltLabel }, shareRpc: true,
        notes: E4_MARKETS.map((m) => `${m.key}: sharesComplete=${vaults!.suppliers[m.key].sharesComplete}; vault_v2=${vaults!.suppliers[m.key].vaultV2}; ${vaults!.suppliers[m.key].labels.join('; ')}`),
      });
    }
  }

  // ---- positions at t0 ----
  let positions: Awaited<ReturnType<typeof pullPositionsT0>> | null = null;
  if (want('positions') || want('crosscheck')) {
    positions = await pullPositionsT0(c, ctx, hash, 'EV-4', log);
    const checks = positions.checks.map((k) => ({
      market: k.market, users: k.users, borrowers: k.borrowers, collateral_only: k.collateral_only, loopers_size: k.loopers,
      sum_borrow_shares: k.sum_borrow_shares, total_borrow_shares: k.total_borrow_shares, shares_complete: k.shares_complete,
      sum_borrow_assets_stored: k.sum_borrow_assets_stored, total_borrow_assets_stored: k.total_borrow_assets_stored, diff_units_stored: k.diff_units_stored,
      sum_borrow_assets_accrued: k.sum_borrow_assets_accrued, total_borrow_assets_accrued: k.total_borrow_assets_accrued, diff_units_accrued: k.diff_units_accrued,
      total_borrow_stored: units(k.total_borrow_assets_stored, ctx.markets[k.market].loanToken.decimals),
      total_borrow_accrued: units(k.total_borrow_assets_accrued, ctx.markets[k.market].loanToken.decimals),
      borrow_rate_view_wad: k.borrow_rate_view_wad, elapsed_s: k.elapsed_s, sum_collateral_raw: k.sum_collateral, block: t0,
    }));
    summary.positions = checks;
    for (const b of positions.borrowers) {
      const m = E4_MARKETS.find((x) => x.key === b.key)!;
      cands.push({ kind: 'position', table: 'positions_t0', block: t0, to: ctx.morpho, sig: FN.morphoPosition.sig, args: [m.id, b.user], returns: ['uint256', 'uint128', 'uint128'], field: 'borrow_shares', valueIndex: 1, written: b.borrowShares });
    }
    if (positions.checks.some((k) => !k.shares_complete)) throw new Error('pull e4: Σ borrowShares ≠ totalBorrowShares (incomplete user universe)');
    if (want('positions')) {
      const posLabels = { usd: USD_LABEL, wallet_hash: saltLabel, looper_size: `is_looper_size = size_usd ≥ ${LOOPER_MIN_DEBT_USD} (spec §11 step 3)` };
      write('positions_t0', positions.rows, {
        sortKey: 'position_key', blocks: { from: Math.min(ctx.markets.usdc.createdBlock, ctx.markets.usdt.createdBlock), to: t0 }, puller: E4_PULLERS.morpho,
        columns: POSITION_COLUMNS, labels: posLabels,
        notes: ['debt = toAssetsUp(borrowShares) at totals accrued to t0.ts (MorphoBalancesLib.expectedMarketBalances, IRM borrowRateView at t0); *_stored use market() as stored',
          'ltv = debt / (collateral · oracle price / 1e36) (Morpho.sol:527-537); open_ts = the Borrow that opened the current episode (share replay from logs since market creation)',
          'cluster_id = unclustered: clustering is a build step (src/sources/clusters.ts)'],
      });
      write('positions_t0_checks', checks, {
        sortKey: 'market', blocks: { from: t0, to: t0 }, puller: E4_PULLERS.morpho, shareRpc: true,
        notes: ['MQ-7: total_borrow_* = market(id).totalBorrowAssets at t0 (stored, and accrued to t0.ts); Σ over borrowers of toAssetsUp(shares) exceeds it by at most one unit per borrower (rounding up)'],
      });
      write('position_episodes', positions.episodes, {
        sortKey: ['market', 'wallet_hash', 'open_block'], blocks: { from: Math.min(ctx.markets.usdc.createdBlock, ctx.markets.usdt.createdBlock), to: t0 },
        puller: E4_PULLERS.morpho, columns: EPISODE_COLUMNS, labels: { wallet_hash: saltLabel }, shareRpc: true,
        notes: ['an episode opens when a user\'s borrowShares go 0 → > 0 and closes when they return to 0 (Borrow +shares, Repay −shares, Liquidate −(repaidShares + badDebtShares)); spec §11 step 3 holding_days = close_ts − open_ts of closed episodes',
          'the markets were created < 365 days before t0, so every closed episode since creation is in the spec\'s 365-day window'],
      });
    }
  }

  // ---- market_state + oracle ----
  let series: MarketSeries | null = null;
  if (want('market')) {
    series = await pullMarketSeries(c, ctx, grid.map((p) => p.block), log);
    for (const p of series.points) {
      const m = E4_MARKETS.find((x) => x.key === p.key)!;
      cands.push({ kind: `market_${p.key}`, table: 'market_state', block: p.block, to: ctx.morpho, sig: FN.morphoMarket.sig, args: [m.id], returns: MK, field: 'total_borrow_assets', valueIndex: 2, written: p.market.totalBorrowAssets });
      if (p.rateAtTarget !== null) cands.push({ kind: 'irm_rate_at_target', table: 'market_state', block: p.block, to: ctx.markets[p.key].irm, sig: MORPHO_EXTRA_FN.irmRateAtTarget.sig, args: [m.id], returns: ['int256'], field: 'rate_at_target_wad', valueIndex: 0, written: p.rateAtTarget });
    }
    for (const [b, px] of series.oracle) cands.push({ kind: 'oracle', table: 'oracle', block: b, to: ctx.oracle.address, sig: FN.oraclePrice.sig, args: [], returns: ['uint256'], field: 'price_raw', valueIndex: 0, written: px });
    write('market_state', marketStateRows(ctx, series, tsMap, gridMap), {
      sortKey: ['venue_id', 'block'], blocks: { from: grid[0]!.block, to: lastBlock }, puller: E4_PULLERS.morpho, columns: MARKET_STATE_COLUMNS,
      labels: { usd: USD_LABEL, rates: 'borrow_rate = AdaptiveCurveIrm.borrowRateView × 365 d (APR; average since market.lastUpdate); supply_rate = borrow_rate · utilization · (1 − fee)',
        supply_borrow_basis: 'supply / borrow / utilization from market() as stored (no accrual since lastUpdate); *_accrued via MorphoBalancesLib; available_liq is accrual-invariant' },
    });
    write('oracle', oracleRows(ctx, series, tsMap, gridMap), {
      sortKey: 'block', blocks: { from: grid[0]!.block, to: lastBlock }, puller: E4_PULLERS.morpho, columns: ORACLE_COLUMNS, shareRpc: true,
      notes: [`Morpho oracle ${ctx.oracle.address} (MorphoChainlinkOracleV2-style; BASE_FEED_1 ${ctx.oracle.baseFeed1} "${ctx.oracle.feedDescription}", SCALE_FACTOR ${ctx.oracle.scaleFactor}); price = loan units per collateral unit`],
    });
  }

  // ---- flows + liquidations ----
  let flowsWindow: { from: number; to: number } | null = null;
  if (want('flows')) {
    const f = await pullFlows(c, ctx, hash, ownerKinds(vaults!), log);
    flowsWindow = f.window;
    const liq = f.liquidations;
    const liqByMarket = Object.fromEntries(E4_MARKETS.map((m) => {
      const xs = liq.filter((r) => r.market === m.key);
      return [m.key, { n: xs.length, repaid_usd: xs.reduce((s, r) => s + (r.repaid_usd as number), 0), bad_debt_usd: xs.reduce((s, r) => s + (r.bad_debt_usd as number), 0),
        incentive_usd: xs.reduce((s, r) => s + (r.incentive_usd as number), 0) }];
    }));
    const borrowersHit = new Set(liq.map((r) => r.borrower_hash));
    summary.liquidations = {
      n: liq.length, by_market: liqByMarket, distinct_borrowers: borrowersHit.size,
      first: liq.length ? { block: Math.min(...liq.map((r) => r.block as number)), ts: Math.min(...liq.map((r) => r.ts as number)) } : null,
      last: liq.length ? { block: Math.max(...liq.map((r) => r.block as number)), ts: Math.max(...liq.map((r) => r.ts as number)) } : null,
    };
    summary.flows = { n: f.rows.length, window: f.window };
    write('flows', f.rows, {
      sortKey: ['block', 'log_index'], blocks: f.window, puller: E4_PULLERS.morpho, columns: FLOW_COLUMNS,
      labels: { wallet_hash: saltLabel, owner_kind: 'from the t0 supplier and vault scan (market_suppliers_t0, metamorpho_vaults_t0); other_or_unknown otherwise; owner_address only for vaults / adapters' },
      notes: ['assets_units: loan-token units for supply / withdraw / borrow / repay, collateral (PT) units for supply_collateral / withdraw_collateral'],
    });
    write('liquidations', liq, {
      sortKey: ['block', 'log_index'], blocks: f.window, puller: E4_PULLERS.morpho, columns: LIQUIDATION_COLUMNS, labels: { usd: USD_LABEL, wallet_hash: saltLabel }, shareRpc: true,
      notes: ['oracle_price_raw = oracle.price() at the liquidation block (the oracle reads a TWAP fixed within a block); lif_implied = seized · oracle px / repaid; lif_code = min(1.15, 1/(1 − 0.3·(1 − lltv))) (Morpho.sol:366-369)'],
    });
  }

  // ---- Pendle ----
  if (want('pendle')) {
    write('pendle_market', [pendleMarketRow(ctx)], {
      sortKey: 'market', blocks: { from: ctx.pendle.deployBlock, to: t0 }, puller: E4_PULLERS.pendle, columns: PENDLE_MARKET_COLUMNS, rpc: ctxRpc,
      notes: ['scalarRoot and initialAnchor are internal immutables of PendleMarketV7 (:56-57); their source is the factory\'s CreateNewMarket log at the market\'s deployment block (found by eth_getCode binary search)'],
    });
    const ps = await pullPendleSeries(c, ctx, grid.map((p) => p.block), log);
    for (const x of ps) {
      cands.push({ kind: 'pendle_storage', table: 'pendle_state', block: x.block, to: ctx.pendle.market, sig: FN.pendleStorage.sig, args: [], returns: ['int128', 'int128', 'uint96', 'uint16', 'uint16', 'uint16'], field: 'last_ln_implied_rate_raw', valueIndex: 2, written: x.storage.lastLnImpliedRate });
      if (x.syExchangeRate !== null) cands.push({ kind: 'sy_exchange_rate', table: 'pendle_state', block: x.block, to: ctx.pendle.sy, sig: FN.syExchangeRate.sig, args: [], returns: ['uint256'], field: 'sy_exchange_rate_raw', valueIndex: 0, written: x.syExchangeRate });
    }
    write('pendle_state', pendleStateRows(ctx, ps, tsMap, gridMap), {
      sortKey: 'block', blocks: { from: grid[0]!.block, to: lastBlock }, puller: E4_PULLERS.pendle, columns: PENDLE_STATE_COLUMNS,
      labels: { pt_asset_usd: `PT_ASSET_USD=${PT_ASSET_USD} (the SY asset, ${ctx.pendle.syAsset.address}, at $1; assumption, src/sources/pull/pendle.ts)` },
      notes: ['pt_px_* = e^{−ln·τ} in SY-asset units per PT (τ = (expiry − ts)/365 d); TWAPs from observe([w, 0]) at the block; asset_per_sy uses YT.pyIndexCurrent (the market\'s swap index)'],
    });
    const sw = await pullPendleSwapRows(c, ctx, hash);
    summary.pendle_swaps = { n: sw.rows.length, window: sw.window, swaps_in_manipulation_blocks: sw.rows.filter((r) => r.kind === 'swap' && (r.block as number) >= E4_ANCHORS.firstManipulation.block && (r.block as number) <= E4_ANCHORS.lastManipulation.block).length };
    write('pendle_swaps', sw.rows, {
      sortKey: ['block', 'log_index'], blocks: sw.window, puller: E4_PULLERS.pendle, columns: PENDLE_SWAP_COLUMNS, labels: { wallet_hash: saltLabel },
      notes: ['Swap, Mint and Burn of the market (every reserve change; §6.2 swap replay); *_to_market = signed change of totalPt / totalSy (MarketMathCore.sol:266-267)'],
    });
    const ir = await pullImpliedRateRows(c, ctx, lastBlock);
    summary.pendle_implied_rate = { n: ir.length, from: ctx.pendle.deployBlock, to: lastBlock };
    write('pendle_implied_rate', ir, {
      sortKey: ['block', 'log_index'], blocks: { from: ctx.pendle.deployBlock, to: lastBlock }, puller: E4_PULLERS.pendle, columns: IMPLIED_RATE_COLUMNS,
      notes: ['every UpdateImpliedRate since the market\'s deployment (spec §5 E4 "Pendle UpdateImpliedRate history since market creation")'],
    });
  }

  // ---- Curve ----
  if (want('curve')) {
    const cg = curveGrid(t0, grid);
    const cs = await pullCurveSeries(c, ctx, cg, log);
    for (const x of cs) {
      cands.push({ kind: 'curve_balances', table: 'curve_state', block: x.block, to: ctx.curve.pool, sig: FN.curveGetBalances.sig, args: [], returns: ['uint256[]'], field: 'balance_usdc_raw', valueIndex: 0, element: 1, written: x.balances[1]! });
      cands.push({ kind: 'curve_price_oracle', table: 'curve_state', block: x.block, to: ctx.curve.pool, sig: FN.curvePriceOracle.sig, args: [0n], returns: ['uint256'], field: 'price_oracle_raw', valueIndex: 0, written: x.priceOracle });
    }
    const cts = await headersOf(c, cg.filter((b) => !tsMap.has(b)));
    for (const [b, h] of cts) tsMap.set(b, h.timestamp);
    write('curve_state', curveStateRows(ctx, cs, tsMap, gridMap), {
      sortKey: 'block', blocks: { from: cg[0]!, to: cg[cg.length - 1]! }, puller: E4_PULLERS.curve, columns: CURVE_STATE_COLUMNS,
      labels: { grid: 'every 25th block in [t0 − 300, t0 + 7,200] plus the hourly grid blocks (a choice, E4_CURVE_STEP)' },
      notes: ['reusd_nav_usdc = stored_rates[0] / 1e18 (the pool\'s rate oracle; equals SY-reUSD.exchangeRate); reusd_px_usdc_ema = NAV / price_oracle(0); see src/sources/pull/e4/curveE4.ts for the NAV source note'],
    });
  }

  // ---- largest MetaMorpho vault series ----
  if (want('vaults') && vaults) {
    const vb = vaultWindowBlocks(t0, grid);
    const ls = await pullLargestSeries(c, ctx, vaults, vb, tsMap, gridMap, log);
    summary.largest_vault_queue_changes = ls.queueChanges;
    for (const r of ls.rows) cands.push({ kind: 'vault_total_assets', table: 'metamorpho_largest_state', block: r.block as number, to: r.vault as string, sig: MM_FN.totalAssets.sig, args: [], returns: ['uint256'], field: 'total_assets_raw', valueIndex: 0, written: r.total_assets_raw as bigint });
    write('metamorpho_largest_state', ls.rows, {
      sortKey: ['market', 'block'], blocks: { from: vb[0]!, to: vb[vb.length - 1]! }, puller: E4_PULLERS.vaults, columns: LARGEST_COLUMNS,
      labels: { usd: USD_LABEL, supply_assets_basis: 'toAssetsDown at market totals as stored (no accrual since lastUpdate)', walk_basis: `${WALK_BASIS_STORED}; here accrual gap = total_assets_raw − market_assets_raw − (lost_assets_raw ?? 0)` },
      notes: [`largest vault per market by supply in that market at t0: ${JSON.stringify(vaults.largest)}`,
        'available_liq = walk_liquidity = Σ_i min(supply_i, market_i available) over the withdraw queue (§6.2); walk_before_e4 = the same sum over the queue entries ahead of the E4 market',
        `SetWithdrawQueue logs in the window: ${JSON.stringify(ls.queueChanges)}`],
    });
  }

  // ---- calm history ----
  if (want('calm') && vaults) {
    const rows = await pullCalmHistory(c, ctx, calmPts, vaults, log);
    for (const r of rows) if (r.sy_exchange_rate_raw !== null) cands.push({ kind: 'calm_sy_exchange_rate', table: 'calm_history', block: r.block as number, to: ctx.pendle.sy, sig: FN.syExchangeRate.sig, args: [], returns: ['uint256'], field: 'sy_exchange_rate_raw', valueIndex: 0, written: r.sy_exchange_rate_raw as bigint });
    write('calm_history', rows, {
      sortKey: ['kind', 'block'], blocks: { from: calmPts[0]!.block, to: Math.max(...calmPts.map((p) => p.block)) }, puller: E4_PULLERS.calm, columns: CALM_COLUMNS,
      labels: { calm_window: `${E4_CALM.days} days (bound: spec §11 calm gap averages 90 days)`, usd: USD_LABEL },
      notes: ['*_vault = the largest MetaMorpho vault of that market at t0 (by supply in the market); *_vault_apy_since_prev = share-price growth since the previous point of the same kind, annualized over 365 d'],
    });
  }

  // ---- cross-check on a second endpoint ----
  if (want('crosscheck') && o.crosscheck !== false && cands.length > 0) {
    const rows = await crossCheck(c, cands, { n: E4_CROSSCHECK.sample, seed: E4_CROSSCHECK.seed, cache: o.crossCheckCache === undefined ? createRpcCache(defaultRpcCacheDir(o.env)) : o.crossCheckCache });
    const fw = flowsWindow ?? { from: t0 - E4_FLOW_WINDOW.before, to: t0 + E4_FLOW_WINDOW.after };
    rows.push(await crossCheckLogs(c, { address: ctx.morpho, topics: [null, E4_MARKETS.map((m) => m.id)], fromBlock: fw.from, toBlock: fw.to }, 'flows'));
    summary.crosscheck = { n: rows.length, matched: rows.filter((r) => r.match === true).length, hosts: [...new Set(rows.flatMap((r) => [r.primary_host, r.second_host]))] };
    write('crosscheck', rows, {
      sortKey: 'check_id', blocks: { from: firstBlock, to: lastBlock }, puller: E4_PULLERS.crosscheck, columns: CROSSCHECK_COLUMNS,
      labels: { sample: `${E4_CROSSCHECK.sample} eth_call values, seeded PRNG ${E4_CROSSCHECK.seed}, stratified by kind; plus one getLogs re-read of the flow window` },
    });
  }
  return { tables, summary };
}

// ---------------------------------------------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------------------------------------------

function parseArgs(argv: readonly string[]): { createdAt?: string; out?: string; only?: E4Step[]; crosscheck: boolean } {
  const o: { createdAt?: string; out?: string; only?: E4Step[]; crosscheck: boolean } = { crosscheck: true };
  for (const a of argv) {
    const [k, v] = a.split('=', 2) as [string, string | undefined];
    if (k === '--created-at' && v) o.createdAt = v;
    else if (k === '--out' && v) o.out = v;
    else if (k === '--only' && v) {
      const xs = v.split(',').map((s) => s.trim()).filter(Boolean);
      for (const x of xs) if (!(E4_STEPS as readonly string[]).includes(x)) throw new Error(`run-e4: unknown step ${x} (steps: ${E4_STEPS.join(',')})`);
      o.only = xs as E4Step[];
    } else if (k === '--no-crosscheck') o.crosscheck = false;
    else throw new Error(`run-e4: unknown option ${a}`);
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
  runE4({ client, dir: args.out ?? chainDir('e4'), createdAt, env, only: args.only, crosscheck: args.crosscheck, log })
    .then((r) => {
      console.log(JSON.stringify({ tables: r.tables, summary: r.summary, rpc: client.stats() }, (_, v) => (typeof v === 'bigint' ? v.toString() : v), 2));
    })
    .catch((e) => {
      console.error(`run-e4 failed: ${(e as Error).stack ?? e}`);
      process.exitCode = 1;
    });
}
