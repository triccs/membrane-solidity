// Morpho Blue for E1 (spec §5 E1 row: "whether any Morpho sUSDe/USDe loop breached is MQ-7"; §8.1 (c): "no Morpho
// per-event rows"; MQ-7: "E1 USD-loop exposure: which Morpho sUSDe/USDe markets used market-price oracles on Oct 10, 2025").
//   morpho_liquidations  every Liquidate in EV-1 across all markets, decoded (EventsLib.sol:112-121), with the market's
//                        params and token symbols, oracle price at N−1 and N, and the code incentive factor.
//   morpho_markets       every market with a Liquidate in EV-1, plus every USDe-family collateral market (collateral whose
//                        PT → SY → yieldToken / ERC-4626 asset() / SY assetInfo() chain reaches USDe) with ≥ MORPHO_MIN_BORROW_UNITS borrowed
//                        at the window start; totals at start and end, liquidation sums, oracle classification.
//   morpho_oracles       each in-scope oracle's structure (MorphoChainlinkOracleV2 vaults and feeds, or a primary/backup
//                        wrapper) and the class of its collateral leg: market_price when a base-side leaf is a market price of
//                        a USDe-family asset or a Pendle AMM TWAP, fixed_or_fundamental when every base-side leaf is a rate,
//                        a schedule, a constant or a market price of another asset (e.g. USDT/USD standing in for USDe).
//   morpho_oracle_paths  price() of every in-scope USDe-family oracle at each depth-grid block (what the oracle did in the wick).
// MORPHO = morpho-org/morpho-blue@8e26ca6a8d:src (CreateMarket EventsLib.sol:35; market() Morpho.sol:60; idToMarketParams
// :70; IOracle.price() scale 1e36 + loanDec − collDec, IOracle.sol:11-14). MORPHO_ORACLE = morpho-org/morpho-blue-oracles
// MorphoChainlinkOracleV2.sol (price = SCALE_FACTOR · baseVault rate · baseFeed1 · baseFeed2 / (quoteVault rate · quoteFeeds)).

import { decodeLog, type AbiValue, type EventParam } from '../../abi.ts';
import { getLogs, hexToNumber, type RpcClient } from '../../rpc.ts';
import { EV, FN } from '../selectors.ts';
import { liquidationIncentiveFactor } from '../morpho.ts';
import { callAt, probeManyByCode, readTokensMaybe, unitsOf, type PinnedCall, type ProbeSpec, type TokenMeta } from './calls.ts';
import { E1_TOKENS, MORPHO_BLUE, MORPHO_BLUE_DEPLOY_BLOCK, MORPHO_MIN_BORROW_UNITS, MORPHO_USDE_PREFILTER, USD_STABLE_SYMBOLS, USD_STABLE_USD } from './config.ts';
import { feedLeaves, leafFollowsUsdeMarket, type FeedLeaf, type FeedNode } from './feeds.ts';
import { E1_FN } from './selectors.ts';

const EP = (type: string, name: string, indexed = false): EventParam => ({ type, name, indexed });
/** MORPHO EventsLib.sol:35 and :112-121. */
export const MORPHO_E1_EVENTS = {
  CreateMarket: [EP('bytes32', 'id', true), EP('(address,address,address,address,uint256)', 'marketParams')],
  Liquidate: [EP('bytes32', 'id', true), EP('address', 'caller', true), EP('address', 'borrower', true), EP('uint256', 'repaidAssets'),
    EP('uint256', 'repaidShares'), EP('uint256', 'seizedAssets'), EP('uint256', 'badDebtAssets'), EP('uint256', 'badDebtShares')],
} as const;

export interface MarketParams { id: string; loanToken: string; collateralToken: string; oracle: string; irm: string; lltv: bigint; createdBlock: number }

/** Every CreateMarket since Morpho Blue's deployment, through `toBlock`. */
export async function scanMarkets(c: RpcClient, toBlock: number): Promise<MarketParams[]> {
  const logs = await getLogs(c, { address: MORPHO_BLUE, topics: [EV.morphoCreateMarket.hash], fromBlock: MORPHO_BLUE_DEPLOY_BLOCK, toBlock });
  return logs.filter((l) => !l.removed).map((l) => {
    const d = decodeLog('CreateMarket', MORPHO_E1_EVENTS.CreateMarket, l);
    const p = d.marketParams as AbiValue[];
    return {
      id: String(d.id).toLowerCase(), loanToken: String(p[0]).toLowerCase(), collateralToken: String(p[1]).toLowerCase(), oracle: String(p[2]).toLowerCase(),
      irm: String(p[3]).toLowerCase(), lltv: p[4] as bigint, createdBlock: hexToNumber(l.blockNumber),
    };
  });
}

export interface MorphoLiquidation {
  block: number; txIndex: number; logIndex: number; txHash: string; id: string; caller: string; borrower: string;
  repaidAssets: bigint; repaidShares: bigint; seizedAssets: bigint; badDebtAssets: bigint; badDebtShares: bigint;
}

export async function pullMorphoLiquidations(c: RpcClient, fromBlock: number, toBlock: number): Promise<MorphoLiquidation[]> {
  const logs = await getLogs(c, { address: MORPHO_BLUE, topics: [EV.morphoLiquidate.hash], fromBlock, toBlock });
  return logs.filter((l) => !l.removed).map((l) => {
    const d = decodeLog('Liquidate', MORPHO_E1_EVENTS.Liquidate, l);
    return {
      block: hexToNumber(l.blockNumber), txIndex: hexToNumber(l.transactionIndex), logIndex: hexToNumber(l.logIndex), txHash: l.transactionHash.toLowerCase(),
      id: String(d.id).toLowerCase(), caller: String(d.caller).toLowerCase(), borrower: String(d.borrower).toLowerCase(),
      repaidAssets: d.repaidAssets as bigint, repaidShares: d.repaidShares as bigint, seizedAssets: d.seizedAssets as bigint,
      badDebtAssets: d.badDebtAssets as bigint, badDebtShares: d.badDebtShares as bigint,
    };
  }).sort((a, b) => a.block - b.block || a.logIndex - b.logIndex);
}

// ---------------------------------------------------------------------------------------------------------------
// Collateral underlying chain (USDe family, chain-backed)
// ---------------------------------------------------------------------------------------------------------------

export interface ChainStep { address: string; via: 'self' | 'pt_sy_yield_token' | 'erc4626_asset' | 'sy_asset_info' }

const UNDERLYING_PROBES: readonly ProbeSpec[] = [
  { key: 'sy', sig: E1_FN.ptSY.sig, returns: ['address'] },
  { key: 'asset', sig: E1_FN.asset.sig, returns: ['address'] },
];

/** Max steps of the PT → SY → yieldToken / asset() walk (a choice: PT → sUSDe → USDe is 2). */
export const UNDERLYING_DEPTH = 4;

/**
 * For each token, the chain of underlyings: a PT steps to SY().yieldToken(), an ERC-4626 to asset(). A yield token with no
 * asset() (e.g. tUSDe) steps to its SY's assetInfo().assetAddress (IStandardizedYield: the asset the SY accounts in), read
 * on chain at the PT step.
 */
export async function underlyingChains(c: RpcClient, tokens: readonly string[], block: number): Promise<Map<string, ChainStep[]>> {
  const chains = new Map<string, ChainStep[]>(tokens.map((t) => [t.toLowerCase(), [{ address: t.toLowerCase(), via: 'self' }]]));
  // token → the asset its SY reports (assetInfo), for the yield-token step that has no asset() of its own
  const syAsset = new Map<string, string | null>();
  let active = [...chains.keys()];
  for (let d = 0; d < UNDERLYING_DEPTH && active.length; d++) {
    const heads = active.map((t) => chains.get(t)!.at(-1)!.address);
    const p = await probeManyByCode(c, heads, UNDERLYING_PROBES, block);
    const sys = heads.map((_, i) => (p[i]!.sy ? String(p[i]!.sy![0]).toLowerCase() : null));
    const sysList = [...new Set(sys.filter((x): x is string => x !== null))];
    const yt = sysList.length ? await probeManyByCode(c, sysList, [
      { key: 'yt', sig: E1_FN.syYieldToken.sig, returns: ['address'] },
      { key: 'info', sig: E1_FN.syAssetInfo.sig, returns: ['uint8', 'address', 'uint8'] },
    ], block) : [];
    const ytOf = new Map(sysList.map((s, i) => [s, yt[i]!.yt ? String(yt[i]!.yt![0]).toLowerCase() : null]));
    const infoOf = new Map(sysList.map((s, i) => [s, yt[i]!.info ? String(yt[i]!.info![1]).toLowerCase() : null]));
    const next: string[] = [];
    active.forEach((t, i) => {
      const chain = chains.get(t)!;
      const head = chain.at(-1)!.address;
      const sy = sys[i];
      const y = sy ? ytOf.get(sy) ?? null : null;
      if (sy) syAsset.set(t, infoOf.get(sy) ?? null);
      const asset = p[i]!.asset ? String(p[i]!.asset![0]).toLowerCase() : null;
      const pending = chain.at(-1)!.via === 'pt_sy_yield_token' ? syAsset.get(t) ?? null : null;
      const ok = (a: string | null): a is string => a !== null && !/^0x0{40}$/.test(a) && a !== head;
      const step: ChainStep | null = ok(y) ? { address: y, via: 'pt_sy_yield_token' }
        : ok(asset) ? { address: asset, via: 'erc4626_asset' }
          : ok(pending) ? { address: pending, via: 'sy_asset_info' } : null;
      if (step && !chain.some((x) => x.address === step.address)) { chain.push(step); next.push(t); }
    });
    active = next;
  }
  return chains;
}

export function reachesUsde(chain: readonly ChainStep[]): boolean {
  return chain.some((s) => s.address === E1_TOKENS.USDe);
}

// ---------------------------------------------------------------------------------------------------------------
// Oracles
// ---------------------------------------------------------------------------------------------------------------

const ORACLE_PROBES: readonly ProbeSpec[] = [
  { key: 'baseVault', sig: E1_FN.baseVault.sig, returns: ['address'] },
  { key: 'baseVaultSample', sig: E1_FN.baseVaultSample.sig, returns: ['uint256'] },
  { key: 'quoteVault', sig: E1_FN.quoteVault.sig, returns: ['address'] },
  { key: 'quoteVaultSample', sig: E1_FN.quoteVaultSample.sig, returns: ['uint256'] },
  { key: 'baseFeed1', sig: E1_FN.baseFeed1.sig, returns: ['address'] },
  { key: 'baseFeed2', sig: E1_FN.baseFeed2.sig, returns: ['address'] },
  { key: 'quoteFeed1', sig: E1_FN.quoteFeed1.sig, returns: ['address'] },
  { key: 'quoteFeed2', sig: E1_FN.quoteFeed2.sig, returns: ['address'] },
  { key: 'scaleFactor', sig: E1_FN.scaleFactor.sig, returns: ['uint256'] },
  { key: 'primary', sig: E1_FN.primaryOracle.sig, returns: ['address'] },
  { key: 'backup', sig: E1_FN.backupOracle.sig, returns: ['address'] },
  { key: 'current', sig: E1_FN.currentOracle.sig, returns: ['address'] },
  { key: 'deviationThreshold', sig: E1_FN.deviationThreshold.sig, returns: ['uint256'] },
  { key: 'price', sig: FN.oraclePrice.sig, returns: ['uint256'] },
];

export interface OracleStructure {
  address: string; block: number; type: 'morpho_chainlink_v2' | 'meta_primary_backup' | 'unknown';
  baseVault: string | null; baseVaultSample: bigint | null; quoteVault: string | null; quoteVaultSample: bigint | null;
  baseFeeds: string[]; quoteFeeds: string[]; scaleFactor: bigint | null; priceRaw: bigint | null;
  primary: string | null; backup: string | null; current: string | null; deviationThreshold: bigint | null;
}

const nz = (v: AbiValue[] | null | undefined): string | null => {
  if (!v) return null;
  const a = String(v[0]).toLowerCase();
  return /^0x0{40}$/.test(a) ? null : a;
};

/** Structure of each oracle at `block`; wrappers' primary and backup oracles are described too (one level). */
export async function describeOracles(c: RpcClient, oracles: readonly string[], block: number): Promise<Map<string, OracleStructure>> {
  const out = new Map<string, OracleStructure>();
  let todo = [...new Set(oracles.map((o) => o.toLowerCase()))];
  for (let depth = 0; depth < 2 && todo.length; depth++) {
    const p = await probeManyByCode(c, todo, ORACLE_PROBES, block);
    const next: string[] = [];
    todo.forEach((a, i) => {
      const x = p[i]!;
      const type: OracleStructure['type'] = x.baseFeed1 && x.scaleFactor ? 'morpho_chainlink_v2' : x.current && x.primary ? 'meta_primary_backup' : 'unknown';
      const big = (v: AbiValue[] | null | undefined) => (v ? (v[0] as bigint) : null);
      const s: OracleStructure = {
        address: a, block, type, baseVault: nz(x.baseVault), baseVaultSample: big(x.baseVaultSample), quoteVault: nz(x.quoteVault), quoteVaultSample: big(x.quoteVaultSample),
        baseFeeds: [nz(x.baseFeed1), nz(x.baseFeed2)].filter((f): f is string => f !== null), quoteFeeds: [nz(x.quoteFeed1), nz(x.quoteFeed2)].filter((f): f is string => f !== null),
        scaleFactor: big(x.scaleFactor), priceRaw: big(x.price), primary: nz(x.primary), backup: nz(x.backup), current: nz(x.current), deviationThreshold: big(x.deviationThreshold),
      };
      out.set(a, s);
      if (type === 'meta_primary_backup') for (const o of [s.primary, s.backup, s.current]) if (o && !out.has(o)) next.push(o);
    });
    todo = [...new Set(next)];
  }
  return out;
}

export type CollateralLegClass = 'market_price' | 'fixed_or_fundamental' | 'unknown';

export interface OracleClass { cls: CollateralLegClass; reason: string; baseLeaves: FeedLeaf[]; quoteLeaves: FeedLeaf[]; via: string | null }

/**
 * Class of an oracle's collateral (base) leg (see the header). A wrapper takes the class of its current oracle; the
 * backup's class is named in the reason.
 */
export function classifyOracle(o: string, structs: ReadonlyMap<string, OracleStructure>, feeds: ReadonlyMap<string, FeedNode>, vaultSymbols: ReadonlyMap<string, string>): OracleClass {
  const s = structs.get(o);
  if (!s) return { cls: 'unknown', reason: 'oracle not described', baseLeaves: [], quoteLeaves: [], via: null };
  if (s.type === 'meta_primary_backup') {
    const cur = s.current ? classifyOracle(s.current, structs, feeds, vaultSymbols) : null;
    const bak = s.backup && s.backup !== s.current ? classifyOracle(s.backup, structs, feeds, vaultSymbols) : null;
    if (!cur) return { cls: 'unknown', reason: 'wrapper without a current oracle', baseLeaves: [], quoteLeaves: [], via: null };
    return { ...cur, via: s.current, reason: `wrapper: current oracle ${s.current} → ${cur.cls} (${cur.reason})${bak ? `; backup ${s.backup} → ${bak.cls}` : ''}` };
  }
  if (s.type !== 'morpho_chainlink_v2') return { cls: 'unknown', reason: 'not a MorphoChainlinkOracleV2 and not a primary/backup wrapper', baseLeaves: [], quoteLeaves: [], via: null };
  const baseLeaves: FeedLeaf[] = s.baseFeeds.flatMap((f, i) => feedLeaves(feeds, f, `BASE_FEED_${i + 1}`));
  const quoteLeaves: FeedLeaf[] = s.quoteFeeds.flatMap((f, i) => feedLeaves(feeds, f, `QUOTE_FEED_${i + 1}`));
  if (s.baseVault) baseLeaves.push({ address: s.baseVault, type: 'unknown', class: 'fundamental', prices_symbol: vaultSymbols.get(s.baseVault) ?? null, description: 'BASE_VAULT convertToAssets (ERC-4626 rate)', role: 'BASE_VAULT' });
  if (s.quoteVault) quoteLeaves.push({ address: s.quoteVault, type: 'unknown', class: 'fundamental', prices_symbol: vaultSymbols.get(s.quoteVault) ?? null, description: 'QUOTE_VAULT convertToAssets (ERC-4626 rate)', role: 'QUOTE_VAULT' });
  const desc = (l: FeedLeaf) => `${l.role} ${l.description ?? l.type} ${l.address} [${l.class}]`;
  if (baseLeaves.length === 0) return { cls: 'fixed_or_fundamental', reason: 'no base feed and no base vault: the collateral is priced at a constant (SCALE_FACTOR)', baseLeaves, quoteLeaves, via: null };
  // The base leg is a product of its leaves, so one USDe-family market leaf makes the collateral follow that market whatever
  // the other leaves are (an unclassified leaf beside it is named in the reason, not decisive).
  const mkt = baseLeaves.filter(leafFollowsUsdeMarket);
  const unk = baseLeaves.filter((l) => l.class === 'unknown');
  if (mkt.length) return { cls: 'market_price', reason: `base leg follows a USDe-family market price: ${mkt.map(desc).join('; ')}${unk.length ? `; also unclassified: ${unk.map(desc).join('; ')}` : ''}`, baseLeaves, quoteLeaves, via: null };
  if (unk.length) return { cls: 'unknown', reason: `unclassified base leaf: ${unk.map(desc).join('; ')}`, baseLeaves, quoteLeaves, via: null };
  return { cls: 'fixed_or_fundamental', reason: `base leg has no USDe-family market price: ${baseLeaves.map(desc).join('; ')}`, baseLeaves, quoteLeaves, via: null };
}

/** Every feed address referenced by the oracle structures (for describeFeeds). */
export function oracleFeedAddresses(structs: ReadonlyMap<string, OracleStructure>): string[] {
  return [...new Set([...structs.values()].flatMap((s) => [...s.baseFeeds, ...s.quoteFeeds]))];
}

// ---------------------------------------------------------------------------------------------------------------
// Market reads
// ---------------------------------------------------------------------------------------------------------------

export interface MarketTotals { totalSupplyAssets: bigint; totalSupplyShares: bigint; totalBorrowAssets: bigint; totalBorrowShares: bigint; lastUpdate: bigint; fee: bigint }

const MARKET_RET = ['uint128', 'uint128', 'uint128', 'uint128', 'uint128', 'uint128'];

export async function marketTotals(c: RpcClient, ids: readonly string[], block: number): Promise<Map<string, MarketTotals | null>> {
  const r = await callAt(c, ids.map((id): PinnedCall => ({ to: MORPHO_BLUE, sig: FN.morphoMarket.sig, args: [id], returns: MARKET_RET, block })));
  return new Map(ids.map((id, i) => {
    const x = r[i]!;
    if (!x.ok) return [id, null];
    const v = x.values as bigint[];
    return [id, v[4] === 0n ? null : { totalSupplyAssets: v[0]!, totalSupplyShares: v[1]!, totalBorrowAssets: v[2]!, totalBorrowShares: v[3]!, lastUpdate: v[4]!, fee: v[5]! }];
  }));
}

/** price() of each oracle at each block (null when it reverted). */
export async function oraclePrices(c: RpcClient, pairs: readonly { oracle: string; block: number }[]): Promise<(bigint | null)[]> {
  const r = await callAt(c, pairs.map((p): PinnedCall => ({ to: p.oracle, sig: FN.oraclePrice.sig, returns: ['uint256'], block: p.block })));
  return r.map((x) => (x.ok ? (x.values[0] as bigint) : null));
}

/** USD per loan-token unit under USD_STABLE_USD, or null when the loan token is not a USD stable by symbol. */
export function stableUsd(symbol: string): number | null {
  return USD_STABLE_SYMBOLS.includes(symbol) ? USD_STABLE_USD : null;
}

export interface MorphoScope {
  markets: MarketParams[];
  /** In-scope markets' tokens (decimals read on chain). */
  tokens: Map<string, TokenMeta>;
  /** Symbol of every token in any market (the chain walk's steps included where known). */
  symbols: Map<string, string>;
  chains: Map<string, ChainStep[]>;
  inScope: Map<string, { liquidated: boolean; usdeFamily: boolean; borrowStart: bigint | null }>;
  totalsStart: Map<string, MarketTotals | null>;
  totalsEnd: Map<string, MarketTotals | null>;
}

/** Markets in scope (see the header) with token metadata, underlying chains and totals at start and end. */
export async function morphoScope(c: RpcClient, o: { liqs: readonly MorphoLiquidation[]; startBlock: number; endBlock: number; log?: (m: string) => void }): Promise<MorphoScope> {
  const markets = await scanMarkets(c, o.endBlock);
  const byId = new Map(markets.map((m) => [m.id, m]));
  for (const l of o.liqs) if (!byId.has(l.id)) throw new Error(`pull e1: Liquidate on market ${l.id} with no CreateMarket log`);
  const all = await readTokensMaybe(c, [...new Set(markets.flatMap((m) => [m.loanToken, m.collateralToken]))], o.endBlock);
  const pre = [...new Set(markets.map((m) => m.collateralToken))].filter((t) => MORPHO_USDE_PREFILTER.test(all.get(t)!.symbol));
  const chains = await underlyingChains(c, pre, o.endBlock);
  const famIds = markets.filter((m) => m.createdBlock <= o.startBlock && reachesUsde(chains.get(m.collateralToken) ?? []) && all.get(m.loanToken)!.decimals !== null).map((m) => m.id);
  const liqIds = [...new Set(o.liqs.map((l) => l.id))];
  const totalsStartFam = await marketTotals(c, famIds, o.startBlock);
  const inScope = new Map<string, { liquidated: boolean; usdeFamily: boolean; borrowStart: bigint | null }>();
  for (const id of famIds) {
    const t = totalsStartFam.get(id);
    const dec = all.get(byId.get(id)!.loanToken)!.decimals!;
    if (t && unitsOf(t.totalBorrowAssets, dec) >= MORPHO_MIN_BORROW_UNITS) inScope.set(id, { liquidated: false, usdeFamily: true, borrowStart: t.totalBorrowAssets });
  }
  for (const id of liqIds) {
    const m = byId.get(id)!;
    const prev = inScope.get(id);
    inScope.set(id, { liquidated: true, usdeFamily: reachesUsde(chains.get(m.collateralToken) ?? []), borrowStart: prev?.borrowStart ?? null });
  }
  const ids = [...inScope.keys()];
  // every in-scope market's tokens must have decimals (never guessed)
  const tokens = new Map<string, TokenMeta>();
  for (const id of ids) for (const t of [byId.get(id)!.loanToken, byId.get(id)!.collateralToken]) {
    const x = all.get(t)!;
    if (x.decimals === null) throw new Error(`pull e1: decimals() of in-scope token ${t} failed`);
    tokens.set(t, { ...x, decimals: x.decimals });
  }
  const symbols = new Map([...all].map(([a, t]) => [a, t.symbol]));
  const steps = [...new Set([...chains.values()].flatMap((ch) => ch.map((x) => x.address)))].filter((a) => !symbols.has(a));
  if (steps.length) for (const [a, t] of await readTokensMaybe(c, steps, o.endBlock)) symbols.set(a, t.symbol);
  const totalsStart = await marketTotals(c, ids, o.startBlock);
  const totalsEnd = await marketTotals(c, ids, o.endBlock);
  o.log?.(`e1: morpho ${markets.length} markets; ${pre.length} prefiltered collateral tokens; ${famIds.length} USDe-family markets before the window; ${ids.length} in scope`);
  return { markets, tokens, symbols, chains, inScope, totalsStart, totalsEnd };
}

export const MORPHO_MARKET_COLUMNS = [
  'id', 'loan_token', 'loan_symbol', 'loan_decimals', 'collateral_token', 'collateral_symbol', 'collateral_decimals', 'oracle', 'irm', 'lltv_wad', 'lltv',
  'created_block', 'usde_family', 'collateral_chain', 'scope', 'start_block', 'total_supply_assets_start_raw', 'total_borrow_assets_start_raw',
  'borrow_start_units', 'last_update_start', 'end_block', 'total_borrow_assets_end_raw', 'borrow_end_units', 'liquidations', 'repaid_units',
  'seized_units', 'bad_debt_units', 'repaid_usd', 'bad_debt_usd', 'oracle_type', 'oracle_class', 'oracle_class_reason', 'oracle_current',
  'oracle_price_start_raw', 'oracle_price_min_raw', 'oracle_price_min_block', 'oracle_price_end_raw', 'oracle_min_vs_start',
] as const;

export const MORPHO_LIQUIDATION_COLUMNS = [
  'block', 'ts', 'tx_index', 'log_index', 'tx_hash', 'market_id', 'loan_symbol', 'collateral_symbol', 'usde_family', 'oracle_class',
  'caller_hash', 'borrower_hash', 'repaid_assets_raw', 'repaid_shares_raw', 'seized_assets_raw', 'bad_debt_assets_raw', 'bad_debt_shares_raw',
  'repaid_units', 'seized_units', 'bad_debt_units', 'repaid_usd', 'bad_debt_usd', 'oracle_price_pre_raw', 'oracle_price_post_raw',
  'seized_value_loan_units_pre', 'lltv', 'lif_code', 'lif_implied',
] as const;

export const MORPHO_ORACLE_COLUMNS = [
  'oracle', 'block', 'type', 'markets', 'usde_family_markets', 'collateral_leg_class', 'collateral_leg_reason', 'current_oracle', 'primary_oracle',
  'backup_oracle', 'deviation_threshold_wad', 'base_vault', 'base_vault_symbol', 'base_vault_sample', 'quote_vault', 'quote_vault_symbol',
  'quote_vault_sample', 'base_feeds', 'quote_feeds', 'scale_factor', 'price_raw', 'base_leaves', 'quote_leaves',
] as const;

export const MORPHO_ORACLE_PATH_COLUMNS = ['oracle', 'block', 'ts', 'grid_kind', 'price_raw', 'price', 'scale_decimals', 'vs_start'] as const;

/** Oracle price → loan units per collateral unit: raw / 10^(36 + loanDec − collDec) (IOracle.sol:11-14). */
export function oraclePx(raw: bigint, loanDec: number, collDec: number): number {
  const e = 36 + loanDec - collDec;
  return e >= 0 ? unitsOf(raw, e) : Number(raw) * 10 ** -e;
}

export function liquidationIncentive(lltv: bigint): bigint {
  return liquidationIncentiveFactor(lltv);
}
