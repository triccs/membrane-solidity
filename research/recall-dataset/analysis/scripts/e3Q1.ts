// Q1 of the E3 mechanism analysis: why no Aave v3 Core pure USD loop came near liquidation during the KelpDAO rsETH
// exploit and the Core USDC/USDT lock (analysis/e3-mechanism.md §Q1). Pure functions over the committed data/chain/e3
// tables and the recorded chain reads (analysis/e3-chain-reads.json, written by e3ChainReads.ts). No RPC.
//
// Sections:
//   oracleStructure   what AaveOracle prices each asset with (adapter type, inner feeds, ratio provider, caps, PT
//                     discount), and whether the source changed between the start and end blocks;
//   formulaCheck      at every tick, each asset's AaveOracle price rebuilt from its components (exact integers), so no
//                     input outside the listed feeds and ratios can have entered;
//   inputMoves        how far each input moved over the window;
//   accountPaths      every loop's HF path on the AaveOracle prices with its start balances, the aToken income index
//                     and the variable debt index; the hourly getUserAccountData reads of the closest accounts; the
//                     log decomposition of HF into collateral market move, collateral accrual, debt price move and
//                     debt accrual;
//   dropNeeded        for the closest loop: what move of which quantity alone takes HF to 1, against what the window did;
//   lockMechanics     how the lock formed (USDC flows by phase, utilization, the rate curve) and what the exploit
//                     did not touch (rsETH / ETH inputs, e-mode configs, LiquidationCalls on the loops).

import { loadChainTable } from '../../src/sources/chain.ts';
import type { E3Inputs } from '../../src/replay/e3.ts';
import { E3_LOCK_UTILIZATION } from '../../src/replay/e3.ts';
import { AAVE_BASE_DECIMALS, AAVE_ORACLE, E3_DEBT_SYMBOLS, E3_PRICE_SYMBOLS, modeledMinHf, shortKey } from './e3Common.ts';

// ---------------------------------------------------------------------------------------------------------------
// Recorded reads
// ---------------------------------------------------------------------------------------------------------------

export interface StaticRead { block: number; to: string; sig: string; arg: string | null; ok: boolean; values: string[] | null; host: string | null }

export interface ChainReads {
  schema: string;
  created_at: string;
  reader: string;
  reader_sha256: string;
  client: string;
  contracts: { aave_oracle: string; aave_pool: string };
  assets: Record<string, string>;
  blocks: { start: number; end: number; ticks: [number, number][] };
  static: StaticRead[];
  code: Record<string, { block: number; size: number; sha256: string }>;
  series_contracts: { ratio_adapters: string[]; pendle_adapters: string[]; leaf_feeds: string[]; debt_symbols: string[]; price_symbols: string[] };
  series: {
    prices_raw: (string[] | null)[];
    ratio: Record<string, (string | null)[]>;
    pendle_discount: Record<string, (string | null)[]>;
    feed_answer: Record<string, (string | null)[]>;
    debt_index_ray: Record<string, (string | null)[]>;
    income_index_ray: Record<string, (string | null)[]>;
  };
  accounts: {
    loop_keys: string[];
    start_end: Record<string, Record<string, { account: string[] | null; emode: string | null }>>;
    /** Per loop, per tick: [totalCollateralBase, totalDebtBase, healthFactor (wad)]. */
    hourly_fields: string[];
    hourly: Record<string, ([string, string, string] | null)[]>;
  };
  liquidation_calls: { from_block: number; to_block: number; topic0: string; rows: { block: number; tx_index: number; log_index: number; collateral_asset: string; debt_asset: string; debt_to_cover_raw: string; liquidated_collateral_raw: string; loop_key: string | null }[] };
  emode_configs: { block: number; id: number; ok: boolean; values: string[] | null; host: string | null }[];
  large_usdc_borrows: { min_raw: string; from_block: number; to_block: number; rows: { block: number; tx_index: number; log_index: number; amount_raw: string; emode: string | null; account: string[] | null }[] };
  series_hosts: Record<string, number>;
  stats: unknown;
}

function getStatic(r: ChainReads, to: string, sig: string, block: number, arg: string | null = null): string[] | null {
  const x = r.static.find((s) => s.to === to && s.sig === sig && s.block === block && s.arg === arg);
  return x && x.ok ? x.values : null;
}

const big = (s: string): bigint => BigInt(s);
const num = (s: string, dec: number): number => {
  const b = BigInt(s);
  const base = 10n ** BigInt(dec);
  return Number(b / base) + Number(b % base) / Number(base);
};
const bps = (x: number): number => Math.round(x * 1e4 * 1e4) / 1e4;
const round = (x: number, d: number): number => { const f = 10 ** d; return Math.round(x * f) / f; };
const iso = (ts: number): string => new Date(ts * 1000).toISOString().replace('.000Z', 'Z');

// ---------------------------------------------------------------------------------------------------------------
// Oracle structure
// ---------------------------------------------------------------------------------------------------------------

export type AdapterType = 'stable_cap_over_feed' | 'feed_passthrough_adapter' | 'capo_ratio_x_base' | 'pendle_linear_discount_x_base' | 'fixed_one_usd' | 'chainlink_feed';

export interface OracleNode {
  address: string;
  description: string;
  type: AdapterType;
  code_size: number;
  code_sha256: string;
  /** Inner aggregator this node multiplies or caps (null for a leaf feed or the fixed $1). */
  inner: string | null;
  ratio_provider: string | null;
  ratio_decimals: number | null;
  ratio_start: string | null;
  snapshot_ratio: string | null;
  snapshot_ts: number | null;
  max_yearly_growth_bps: number | null;
  price_cap_raw: string | null;
  /** The stable cap in USD (price_cap_raw / 1e8). */
  price_cap_usd: number | null;
  pendle_pt: string | null;
  maturity_ts: number | null;
  discount_rate_per_year: number | null;
  discount_start: number | null;
  is_capped_start: boolean | null;
  latest_answer_start: string | null;
}

export function classify(r: ChainReads, a: string, b: number): AdapterType {
  const has = (sig: string): boolean => getStatic(r, a, sig, b) !== null;
  const desc = (getStatic(r, a, 'description()', b)?.[0] ?? '').toLowerCase();
  if (has('getCurrentDiscount()')) return 'pendle_linear_discount_x_base';
  if (has('getRatio()')) return 'capo_ratio_x_base';
  if (has('getPriceCap()')) return 'stable_cap_over_feed';
  if (has('ASSET_TO_USD_AGGREGATOR()')) return 'feed_passthrough_adapter';
  if (has('aggregator()')) return 'chainlink_feed';
  if (desc === 'one usd') return 'fixed_one_usd';
  throw new Error(`e3Q1: cannot classify oracle node ${a}`);
}

export function oracleNode(r: ChainReads, a: string, b: number): OracleNode {
  const g = (sig: string): string | null => getStatic(r, a, sig, b)?.[0] ?? null;
  const type = classify(r, a, b);
  const code = r.code[a];
  if (!code) throw new Error(`e3Q1: no code read for ${a}`);
  return {
    address: a, description: g('description()') ?? '', type, code_size: code.size, code_sha256: code.sha256,
    inner: g('BASE_TO_USD_AGGREGATOR()') ?? g('ASSET_TO_USD_AGGREGATOR()'),
    ratio_provider: g('RATIO_PROVIDER()'), ratio_decimals: g('RATIO_DECIMALS()') === null ? null : Number(g('RATIO_DECIMALS()')),
    ratio_start: g('getRatio()'), snapshot_ratio: g('getSnapshotRatio()'),
    snapshot_ts: g('getSnapshotTimestamp()') === null ? null : Number(g('getSnapshotTimestamp()')),
    max_yearly_growth_bps: g('getMaxYearlyGrowthRatePercent()') === null ? null : Number(g('getMaxYearlyGrowthRatePercent()')),
    price_cap_raw: g('getPriceCap()'), price_cap_usd: g('getPriceCap()') === null ? null : num(g('getPriceCap()')!, AAVE_BASE_DECIMALS), pendle_pt: g('PENDLE_PRINCIPAL_TOKEN()'),
    maturity_ts: g('MATURITY()') === null ? null : Number(g('MATURITY()')),
    discount_rate_per_year: g('discountRatePerYear()') === null ? null : num(g('discountRatePerYear()')!, 18),
    discount_start: g('getCurrentDiscount()') === null ? null : num(g('getCurrentDiscount()')!, 18),
    is_capped_start: g('isCapped()') === null ? null : g('isCapped()') === 'true',
    latest_answer_start: g('latestAnswer()'),
  };
}

/** The chain of nodes from an asset's AaveOracle source down to its leaf feed (or the fixed $1). */
const chainCache = new WeakMap<ChainReads, Map<string, OracleNode[]>>();

export function sourceChain(r: ChainReads, symbol: string, b: number): OracleNode[] {
  let m = chainCache.get(r);
  if (!m) { m = new Map(); chainCache.set(r, m); }
  const key = `${symbol}|${b}`;
  const hit = m.get(key);
  if (hit) return hit;
  const out = sourceChainUncached(r, symbol, b);
  m.set(key, out);
  return out;
}

function sourceChainUncached(r: ChainReads, symbol: string, b: number): OracleNode[] {
  const src = getStatic(r, AAVE_ORACLE, 'getSourceOfAsset(address)', b, symbol)?.[0];
  if (!src) throw new Error(`e3Q1: no source for ${symbol} at ${b}`);
  const out: OracleNode[] = [];
  let cur: string | null = src;
  for (let d = 0; cur !== null && d < 6; d++) {
    const n = oracleNode(r, cur, b);
    out.push(n);
    cur = n.type === 'chainlink_feed' || n.type === 'fixed_one_usd' ? null : n.inner;
  }
  return out;
}

/** The leaf (market) feed an asset's price rests on: a Chainlink aggregator proxy, or null for the fixed $1. */
export function leafFeed(chain: readonly OracleNode[]): OracleNode | null {
  const last = chain[chain.length - 1]!;
  return last.type === 'chainlink_feed' ? last : null;
}

/** What could move the price, in words, from the node types (no other input exists: formulaCheck pins it). */
function movers(chain: readonly OracleNode[]): string[] {
  const out: string[] = [];
  for (const n of chain) {
    if (n.type === 'chainlink_feed') out.push(`Chainlink ${n.description.toUpperCase()} answer (a market-sourced feed)`);
    if (n.type === 'capo_ratio_x_base') out.push(`ratio provider ${n.ratio_provider} (contract accounting; capped at snapshot + ${(n.max_yearly_growth_bps ?? 0) / 100}%/yr growth)`);
    if (n.type === 'pendle_linear_discount_x_base') out.push(`time only: discount ${round((n.discount_rate_per_year ?? 0) * 100, 4)}%/yr × time to maturity (no Pendle market input)`);
    if (n.type === 'stable_cap_over_feed') out.push(`cap ${num(n.price_cap_raw!, AAVE_BASE_DECIMALS)} USD (binds only upward)`);
    if (n.type === 'fixed_one_usd') out.push('nothing: a constant $1');
  }
  return out;
}

export interface OracleRow {
  symbol: string;
  asset: string;
  source: string;
  source_same_at_end: boolean;
  price_start_usd: number;
  chain: OracleNode[];
  leaf_feed: string | null;
  can_move_it: string[];
  /** True when no DEX or lending-market price of the asset itself is an input (only USD feeds, ratios, time). */
  asset_market_price_is_input: boolean;
}

export function oracleStructure(r: ChainReads): OracleRow[] {
  return E3_PRICE_SYMBOLS.map((s) => {
    const chain = sourceChain(r, s, r.blocks.start);
    const srcEnd = getStatic(r, AAVE_ORACLE, 'getSourceOfAsset(address)', r.blocks.end, s)?.[0];
    const price = getStatic(r, AAVE_ORACLE, 'getAssetPrice(address)', r.blocks.start, s)?.[0];
    if (!price) throw new Error(`e3Q1: no start price for ${s}`);
    const leaf = leafFeed(chain);
    // The asset's own market price is an input only if the leaf feed is the asset's own feed (e.g. USDC/USD for USDC).
    const own = leaf !== null && leaf.description.toLowerCase().replace(/\s/g, '').startsWith(`${s.toLowerCase()}/`);
    return {
      symbol: s, asset: r.assets[s]!, source: chain[0]!.address, source_same_at_end: srcEnd === chain[0]!.address,
      price_start_usd: num(price, AAVE_BASE_DECIMALS), chain, leaf_feed: leaf ? leaf.description : null, can_move_it: movers(chain),
      asset_market_price_is_input: own,
    };
  });
}

// ---------------------------------------------------------------------------------------------------------------
// Formula check: every tick's AaveOracle price rebuilt from its components
// ---------------------------------------------------------------------------------------------------------------

export interface FormulaCheck { ticks: number; assets: number; checked: number; exact: number; mismatches: { symbol: string; tick: number; got: string; want: string }[]; note: string }

/**
 * Block timestamp of each tick block: the USDC utilization row of that block (the replay picks the last state-changing
 * block at or before each hour, src/replay/e3.ts loadE3Inputs), or the E3 anchors for the start and end blocks.
 */
export function tickBlockTs(r: ChainReads): number[] {
  const util = loadChainTable('e3', 'usdc_utilization');
  const ts = new Map(util.map((u) => [u.block, u.ts]));
  for (const a of loadChainTable('e3', 'anchors')) if (!ts.has(a.block)) ts.set(a.block, a.ts);
  return r.blocks.ticks.map(([b]) => {
    const t = ts.get(b);
    if (t === undefined) throw new Error(`e3Q1: tick block ${b} has no usdc_utilization row`);
    return t;
  });
}

export function formulaCheck(r: ChainReads): FormulaCheck {
  const syms = r.series_contracts.price_symbols;
  const fa = r.series.feed_answer;
  const mism: FormulaCheck['mismatches'] = [];
  let checked = 0;
  let exact = 0;
  for (let k = 0; k < r.blocks.ticks.length; k++) {
    const row = r.series.prices_raw[k];
    if (!row) throw new Error(`e3Q1: no prices at tick ${k}`);
    syms.forEach((s, i) => {
      const chain = sourceChain(r, s, r.blocks.start);
      const head = chain[0]!;
      const ans = (a: string): bigint => { const v = fa[a]?.[k]; if (!v) throw new Error(`e3Q1: no answer for ${a} at tick ${k}`); return big(v); };
      let want: bigint;
      switch (head.type) {
        case 'stable_cap_over_feed': { const b = ans(head.inner!); const cap = big(head.price_cap_raw!); want = b > cap ? cap : b <= 0n ? 0n : b; break; }
        case 'feed_passthrough_adapter': want = ans(head.inner!); break;
        case 'chainlink_feed': want = ans(head.address); break;
        case 'fixed_one_usd': want = 10n ** BigInt(AAVE_BASE_DECIMALS); break;
        case 'capo_ratio_x_base': {
          const base = ans(head.inner!);
          let ratio = big(r.series.ratio[head.address]![k]!);
          if (head.is_capped_start && head.max_yearly_growth_bps === 0) ratio = big(head.snapshot_ratio!); // growth 0: max ratio = snapshot
          want = (base * ratio) / 10n ** BigInt(head.ratio_decimals!);
          break;
        }
        case 'pendle_linear_discount_x_base': {
          const base = ans(head.inner!);
          const disc = big(r.series.pendle_discount[head.address]![k]!);
          want = (base * (10n ** 18n - disc)) / 10n ** 18n;
          break;
        }
      }
      checked++;
      const got = big(row[i]!);
      // the adapter's own latestAnswer at the tick must equal the AaveOracle price too
      const own = fa[head.address]?.[k];
      if (got === want && (own === undefined || big(own!) === got)) exact++;
      else mism.push({ symbol: s, tick: k, got: got.toString(), want: want.toString() });
    });
  }
  return {
    ticks: r.blocks.ticks.length, assets: syms.length, checked, exact, mismatches: mism.slice(0, 20),
    note: 'AaveOracle.getAssetsPrices at each tick equals the source formula on the recorded component reads (stable cap: min(feed, cap); CAPO: base × ratio / 10^dec, max ratio = snapshot when growth is 0; Pendle: base × (1 − discount); fixed: 1e8), and equals the source adapter\'s own latestAnswer',
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Input moves over the window
// ---------------------------------------------------------------------------------------------------------------

export interface SeriesMove { name: string; start: number; min: number; max: number; end: number; min_rel_pct: number; max_rel_pct: number; end_rel_pct: number; min_tick_iso: string }

function move(name: string, xs: readonly number[], ticks: readonly [number, number][]): SeriesMove {
  let mi = 0;
  for (let i = 1; i < xs.length; i++) if (xs[i]! < xs[mi]!) mi = i;
  const s = xs[0]!;
  const mn = Math.min(...xs);
  const mx = Math.max(...xs);
  const e = xs[xs.length - 1]!;
  return { name, start: s, min: mn, max: mx, end: e, min_rel_pct: round((mn / s - 1) * 100, 6), max_rel_pct: round((mx / s - 1) * 100, 6),
    end_rel_pct: round((e / s - 1) * 100, 6), min_tick_iso: iso(ticks[mi]![1]) };
}

export function inputMoves(r: ChainReads): SeriesMove[] {
  const out: SeriesMove[] = [];
  const t = r.blocks.ticks;
  const feeds = new Map<string, string>();
  for (const s of E3_PRICE_SYMBOLS) for (const n of sourceChain(r, s, r.blocks.start)) if (n.type === 'chainlink_feed') feeds.set(n.address, n.description.toUpperCase());
  for (const [a, d] of [...feeds].sort((x, y) => x[1].localeCompare(y[1]))) out.push(move(`feed ${d}`, r.series.feed_answer[a]!.map((v) => num(v!, 8)), t));
  for (const a of r.series_contracts.ratio_adapters) {
    const n = oracleNode(r, a, r.blocks.start);
    out.push(move(`ratio ${n.description}`, r.series.ratio[a]!.map((v) => num(v!, n.ratio_decimals!)), t));
  }
  for (const a of r.series_contracts.pendle_adapters) {
    const n = oracleNode(r, a, r.blocks.start);
    out.push(move(`PT factor (1 − discount) ${n.description}`, r.series.pendle_discount[a]!.map((v) => 1 - num(v!, 18)), t));
  }
  for (const s of r.series_contracts.debt_symbols) out.push(move(`variable debt index ${s}`, r.series.debt_index_ray[s]!.map((v) => num(v!, 27)), t));
  for (const s of E3_PRICE_SYMBOLS) {
    const xs = r.series.income_index_ray[s]!.map((v) => num(v!, 27));
    if (xs[xs.length - 1]! !== xs[0]!) out.push(move(`aToken income index ${s}`, xs, t));
  }
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Account paths and the HF decomposition
// ---------------------------------------------------------------------------------------------------------------

export interface Decomp {
  /** ln of each factor, in bps: HF_model(t)/HF(0) = exp((collateral_market + collateral_accrual − debt_price − debt_accrual)/1e4). */
  collateral_market_bps: number;
  collateral_accrual_bps: number;
  debt_price_bps: number;
  debt_accrual_bps: number;
  model_total_bps: number;
  /** ln(HF read on chain / HF model) in bps (null without an hourly read): position changes and LT mix. */
  residual_bps: number | null;
}

export interface AccountPath {
  key: string;
  key8: string;
  cluster_id: string;
  collateral: string;
  debt: string;
  debt_usd: number;
  collateral_usd: number;
  emode_id: number;
  emode_label: string | null;
  emode_lt: number | null;
  account_lt: number;
  emode_same_at_end: boolean | null;
  hf_start_read: number;
  /** Lowest HF read on chain at an hourly tick while the account had debt (getUserAccountData). */
  hf_min_read: number;
  hf_min_read_tick: number;
  hf_min_read_iso: string;
  /** Held-position counterfactual: the start balances, AaveOracle prices, aToken income and debt index growth. */
  hf_min_held: number;
  hf_min_held_iso: string;
  hf_end_held: number;
  /** The committed incumbent model of src/replay/e3.ts (USDT ratio × NAV; other debt flat), for comparison. */
  hf_min_release_model: number;
  /** First tick at which the read HF departs from the held model by more than POSITION_CHANGE_LN_TOL (null: never). */
  first_change_iso: string | null;
  /** First tick with zero debt (the loop was closed; null: never). */
  closed_iso: string | null;
  debt_end_over_start: number;
  status_at_end: 'held' | 'closed' | 'debt_down' | 'debt_up' | 'collateral_changed';
  /** Log decomposition at the tick of the lowest read HF; residual = ln(read / held model) (balance changes, LT mix). */
  at_min: Decomp;
  /** The same at the end tick of the held position (no residual: a held position's own path). */
  held_at_end: Decomp;
  /** Shares of the start collateral / debt value on each leaf feed or ratio, for the sensitivities. */
  exposure: Exposure;
}

export interface Exposure {
  collateral_by_feed: Record<string, number>;
  debt_by_feed: Record<string, number>;
  collateral_by_ratio: Record<string, number>;
  collateral_pt: number;
  debt_by_symbol: Record<string, number>;
}

interface Leg { symbol: string; amount: number }

export interface PathModel {
  /** HF on the AaveOracle prices with the start balances, aToken income and debt index growth. */
  hf: number[];
  decomp: (k: number) => Omit<Decomp, 'residual_bps'>;
  exposure: Exposure;
}

/** The per-symbol leaf feed address (or null for the fixed $1) and the price multiplier at a tick (price / leaf). */
function feedMaps(r: ChainReads): { leafOf: Map<string, string | null>; leafName: Map<string, string> } {
  const leafOf = new Map<string, string | null>();
  const leafName = new Map<string, string>();
  for (const s of E3_PRICE_SYMBOLS) {
    const leaf = leafFeed(sourceChain(r, s, r.blocks.start));
    leafOf.set(s, leaf ? leaf.address : null);
    if (leaf) leafName.set(leaf.address, leaf.description.toUpperCase());
  }
  return { leafOf, leafName };
}

export function pathModel(r: ChainReads, collateral: readonly Leg[], debt: readonly Leg[], lt: number): PathModel {
  const syms = r.series_contracts.price_symbols;
  const idx = new Map(syms.map((s, i) => [s, i]));
  const n = r.blocks.ticks.length;
  const price = (s: string, k: number): number => {
    const i = idx.get(s);
    if (i === undefined) throw new Error(`e3Q1: ${s} is not priced`);
    return num(r.series.prices_raw[k]![i]!, AAVE_BASE_DECIMALS);
  };
  const { leafOf, leafName } = feedMaps(r);
  const leaf = (s: string, k: number): number => { const a = leafOf.get(s); return a ? num(r.series.feed_answer[a]![k]!, 8) : 1; };
  const inc = (s: string, k: number): number => num(r.series.income_index_ray[s]![k]!, 27) / num(r.series.income_index_ray[s]![0]!, 27);
  const dIdx = (s: string, k: number): number => {
    const v = r.series.debt_index_ray[s];
    if (!v) throw new Error(`e3Q1: no debt index for ${s}`);
    return num(v[k]!, 27) / num(v[0]!, 27);
  };
  const C = (k: number): number => collateral.reduce((a, l) => a + l.amount * inc(l.symbol, k) * price(l.symbol, k), 0);
  const Cmkt = (k: number): number => collateral.reduce((a, l) => a + l.amount * price(l.symbol, 0) * (leaf(l.symbol, k) / leaf(l.symbol, 0)), 0);
  const D = (k: number): number => debt.reduce((a, l) => a + l.amount * dIdx(l.symbol, k) * price(l.symbol, k), 0);
  const Dacc = (k: number): number => debt.reduce((a, l) => a + l.amount * dIdx(l.symbol, k) * price(l.symbol, 0), 0);
  const C0 = C(0);
  const D0 = D(0);
  const hf: number[] = [];
  for (let k = 0; k < n; k++) hf.push((lt * C(k)) / D(k));
  const decomp = (k: number): Omit<Decomp, 'residual_bps'> => {
    const cm = Math.log(Cmkt(k) / C0);
    const ca = Math.log(C(k) / Cmkt(k));
    const dp = Math.log(D(k) / Dacc(k));
    const da = Math.log(Dacc(k) / D0);
    return { collateral_market_bps: bps(cm), collateral_accrual_bps: bps(ca), debt_price_bps: bps(dp), debt_accrual_bps: bps(da), model_total_bps: bps(cm + ca - dp - da) };
  };
  const byFeed = (legs: readonly Leg[], tot: number): Record<string, number> => {
    const m: Record<string, number> = {};
    for (const l of legs) {
      const a = leafOf.get(l.symbol);
      const k = a ? leafName.get(a)! : 'fixed $1';
      m[k] = round((m[k] ?? 0) + (l.amount * price(l.symbol, 0)) / tot, 9);
    }
    return m;
  };
  const byRatio: Record<string, number> = {};
  let pt = 0;
  for (const l of collateral) {
    const head = sourceChain(r, l.symbol, r.blocks.start)[0]!;
    const w = (l.amount * price(l.symbol, 0)) / C0;
    if (head.type === 'capo_ratio_x_base') byRatio[l.symbol] = round((byRatio[l.symbol] ?? 0) + w, 9);
    if (head.type === 'pendle_linear_discount_x_base') pt += w;
  }
  const bySym: Record<string, number> = {};
  for (const l of debt) bySym[l.symbol] = round((bySym[l.symbol] ?? 0) + (l.amount * price(l.symbol, 0)) / D0, 9);
  return { hf, decomp, exposure: { collateral_by_feed: byFeed(collateral, C0), debt_by_feed: byFeed(debt, D0), collateral_by_ratio: byRatio, collateral_pt: round(pt, 9), debt_by_symbol: bySym } };
}

function acctHf(v: readonly string[] | null): number | null {
  return v ? num(v[5]!, 18) : null;
}

export interface AccountsOut {
  start_check: { loops: number; hf_rel_err_max: number; hf_rel_err_median: number; note: string };
  status_at_end: Record<AccountPath['status_at_end'], number>;
  ever_closed: number;
  /** UTC day of each loop's first zero-debt tick: loops and their start debt (USD). */
  closures_by_day: Record<string, { loops: number; start_debt_usd: number }>;
  changed_before_end: number;
  emode_changed: number;
  liquidation_calls: { in_window: number; on_loops: number; by_pair: Record<string, number> };
  paths: AccountPath[];
  closest: AccountPath[];
  aggregate: {
    loops: number;
    debt_usd: number;
    hf_min_read: { min: number; p10: number; median: number; key8_of_min: string; iso_of_min: string };
    hf_min_held: { min: number; p10: number; median: number; key8_of_min: string; iso_of_min: string };
    below_read: Record<string, number>;
    below_held: Record<string, number>;
    held_end_decomp_median_bps: Omit<Decomp, 'residual_bps'>;
    held_end_decomp_range_bps: Record<string, [number, number]>;
    release_model_min: number;
  };
}

const quant = (xs: readonly number[], q: number): number => {
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.max(0, Math.floor(q * (s.length - 1))))]!;
};
const median = (xs: readonly number[]): number => {
  const s = [...xs].sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? s[m]! : (s[m - 1]! + s[m]!) / 2;
};

/** Threshold on |ln(HF read / HF held model)| above which a loop's balances (or LT mix) are taken to have changed. */
export const POSITION_CHANGE_LN_TOL = 1e-4;
/** How many accounts the closest table shows (the task asks for at least the 10 lowest). */
export const CLOSEST_N = 12;

export function accountPaths(r: ChainReads, inp: E3Inputs): AccountsOut {
  const startB = String(r.blocks.start);
  const endB = String(r.blocks.end);
  const emodeCfg = new Map(r.emode_configs.filter((e) => e.block === r.blocks.start && e.ok).map((e) => [e.id, num(e.values![1]!, 4)]));
  const emodes = new Map(loadChainTable('e3', 'emodes_start').map((e) => [e.id, e.label]));
  const n = r.blocks.ticks.length;
  const paths: AccountPath[] = [];
  const errs: number[] = [];
  let emodeChanged = 0;
  for (const s of inp.subjects) {
    const st = r.accounts.start_end[startB]![s.key];
    const en = r.accounts.start_end[endB]![s.key];
    const hourly = r.accounts.hourly[s.key];
    if (!st?.account || !hourly || hourly.length !== n) throw new Error(`e3Q1: missing account reads for ${s.key}`);
    const lt = num(st.account[3]!, 4);
    const coll: Leg[] = s.chain.collateral_assets.map((a) => ({ symbol: a.symbol, amount: a.amount }));
    const debt: Leg[] = s.chain.debt_assets.map((a) => ({ symbol: a.symbol, amount: a.amount }));
    const debtSyms = [...new Set(s.chain.debt_assets.map((d) => d.symbol))];
    for (const d of debtSyms) if (!(E3_DEBT_SYMBOLS as readonly string[]).includes(d)) throw new Error(`e3Q1: debt ${d} has no index series`);
    const pm0 = pathModel(r, coll, debt, lt);
    const hf0read = acctHf(st.account)!;
    errs.push(Math.abs(pm0.hf[0]! / hf0read - 1));
    // Calibrate the held model on the start read (one constant factor: the LT mix and rounding of the start balances),
    // so every later departure is a change in the account, not the start offset.
    const scale = hf0read / pm0.hf[0]!;
    const pm: PathModel = { ...pm0, hf: pm0.hf.map((h) => h * scale) };
    let kh = 0;
    for (let k = 1; k < n; k++) if (pm.hf[k]! < pm.hf[kh]!) kh = k;
    let kr = -1;
    let firstChange: number | null = null;
    let closed: number | null = null;
    for (let k = 0; k < n; k++) {
      const v = hourly[k];
      if (!v) throw new Error(`e3Q1: null hourly read for ${s.key} at tick ${k}`);
      const d = BigInt(v[1]);
      if (d === 0n) { if (closed === null) closed = k; if (firstChange === null) firstChange = k; continue; }
      const h = num(v[2], 18);
      if (firstChange === null && Math.abs(Math.log(h / pm.hf[k]!)) > POSITION_CHANGE_LN_TOL) firstChange = k;
      if (kr < 0 || h < num(hourly[kr]![2], 18)) kr = k;
    }
    if (kr < 0) throw new Error(`e3Q1: ${s.key} has no tick with debt`);
    const hMin = num(hourly[kr]![2], 18);
    const last = hourly[n - 1]!;
    const debtEnd = num(last[1], AAVE_BASE_DECIMALS);
    const debtStart = num(st.account[1]!, AAVE_BASE_DECIMALS);
    // held model end values in USD (base units): the model's own collateral and debt at the end tick
    const heldDebtEnd = debt.reduce((a, l) => a + l.amount * (num(r.series.debt_index_ray[l.symbol]![n - 1]!, 27) / num(r.series.debt_index_ray[l.symbol]![0]!, 27))
      * num(r.series.prices_raw[n - 1]![r.series_contracts.price_symbols.indexOf(l.symbol)]!, AAVE_BASE_DECIMALS), 0);
    let status: AccountPath['status_at_end'];
    if (BigInt(last[1]) === 0n) status = 'closed';
    else if (Math.abs(Math.log(num(last[2], 18) / pm.hf[n - 1]!)) <= POSITION_CHANGE_LN_TOL) status = 'held';
    else if (debtEnd < heldDebtEnd * (1 - 1e-3)) status = 'debt_down';
    else if (debtEnd > heldDebtEnd * (1 + 1e-3)) status = 'debt_up';
    else status = 'collateral_changed';
    const emodeSame = st.emode !== null && en?.emode !== null && en?.emode !== undefined ? st.emode === en.emode : null;
    if (emodeSame === false) emodeChanged++;
    const dMin = pm.decomp(kr);
    paths.push({
      key: s.key, key8: shortKey(s.key), cluster_id: s.row.cluster_id,
      collateral: s.chain.collateral_assets.map((a) => a.symbol).join('+'), debt: debtSyms.join('+'),
      debt_usd: round(s.chain.debt_usd, 2), collateral_usd: round(s.chain.collateral_usd, 2),
      emode_id: s.chain.emode_id, emode_label: emodes.get(s.chain.emode_id) ?? null, emode_lt: emodeCfg.get(s.chain.emode_id) ?? null,
      account_lt: lt, emode_same_at_end: emodeSame,
      hf_start_read: round(hf0read, 9),
      hf_min_read: round(hMin, 9), hf_min_read_tick: kr, hf_min_read_iso: iso(r.blocks.ticks[kr]![1]),
      hf_min_held: round(pm.hf[kh]!, 9), hf_min_held_iso: iso(r.blocks.ticks[kh]![1]), hf_end_held: round(pm.hf[n - 1]!, 9),
      hf_min_release_model: round(modeledMinHf(inp, s).hf, 9),
      first_change_iso: firstChange === null ? null : iso(r.blocks.ticks[firstChange]![1]),
      closed_iso: closed === null ? null : iso(r.blocks.ticks[closed]![1]),
      debt_end_over_start: round(debtEnd / debtStart, 9), status_at_end: status,
      at_min: { ...dMin, residual_bps: bps(Math.log(hMin / pm.hf[kr]!)) },
      held_at_end: { ...pm.decomp(n - 1), residual_bps: null },
      exposure: pm.exposure,
    });
  }
  const closest = [...paths].sort((a, b) => a.hf_min_read - b.hf_min_read).slice(0, CLOSEST_N);
  const minsRead = paths.map((p) => p.hf_min_read);
  const minsHeld = paths.map((p) => p.hf_min_held);
  const argmin = (f: (p: AccountPath) => number): AccountPath => paths.reduce((a, b) => (f(b) < f(a) ? b : a));
  const pr = argmin((p) => p.hf_min_read);
  const ph = argmin((p) => p.hf_min_held);
  const keys: (keyof Omit<Decomp, 'residual_bps'>)[] = ['collateral_market_bps', 'collateral_accrual_bps', 'debt_price_bps', 'debt_accrual_bps', 'model_total_bps'];
  const medDec = Object.fromEntries(keys.map((k) => [k, bps(median(paths.map((p) => p.held_at_end[k] / 1e4)))])) as Omit<Decomp, 'residual_bps'>;
  const rangeDec = Object.fromEntries(keys.map((k) => [k, [Math.min(...paths.map((p) => p.held_at_end[k])), Math.max(...paths.map((p) => p.held_at_end[k]))]])) as Record<string, [number, number]>;
  const statuses: AccountsOut['status_at_end'] = { held: 0, closed: 0, debt_down: 0, debt_up: 0, collateral_changed: 0 };
  for (const p of paths) statuses[p.status_at_end]++;
  const keyOfLoop = new Set(inp.subjects.map((x) => x.key));
  const inv = new Map(Object.entries(r.assets).map(([k, v]) => [v, k]));
  const byPair: Record<string, number> = {};
  for (const l of r.liquidation_calls.rows) {
    const k = `${inv.get(l.collateral_asset) ?? 'other'}→${inv.get(l.debt_asset) ?? 'other'}`;
    byPair[k] = (byPair[k] ?? 0) + 1;
  }
  const below = (xs: number[]): Record<string, number> => Object.fromEntries([1.005, 1.01, 1.02, 1.05].map((x) => [`below_${x}`, xs.filter((m) => m < x).length]));
  return {
    start_check: { loops: paths.length, hf_rel_err_max: Number(Math.max(...errs).toPrecision(6)), hf_rel_err_median: Number(median(errs).toPrecision(6)),
      note: 'held model HF at the start tick (positions_start balances × AaveOracle prices × the account LT read on chain) against Pool.getUserAccountData healthFactor at block 24,908,285; the held path is then scaled by read/model at the start, so a later departure is a change in the account' },
    status_at_end: statuses,
    ever_closed: paths.filter((p) => p.closed_iso !== null).length,
    closures_by_day: (() => {
      const m: Record<string, { loops: number; start_debt_usd: number }> = {};
      for (const p of paths) {
        if (p.closed_iso === null) continue;
        const d = p.closed_iso.slice(0, 10);
        const x = (m[d] ??= { loops: 0, start_debt_usd: 0 });
        x.loops++;
        x.start_debt_usd = round(x.start_debt_usd + p.debt_usd, 2);
      }
      return Object.fromEntries(Object.entries(m).sort());
    })(),
    changed_before_end: paths.filter((p) => p.first_change_iso !== null).length,
    emode_changed: emodeChanged,
    liquidation_calls: { in_window: r.liquidation_calls.rows.length, on_loops: r.liquidation_calls.rows.filter((l) => l.loop_key !== null && keyOfLoop.has(l.loop_key)).length,
      by_pair: Object.fromEntries(Object.entries(byPair).sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))) },
    paths, closest,
    aggregate: {
      loops: paths.length, debt_usd: round(paths.reduce((a, p) => a + p.debt_usd, 0), 2),
      hf_min_read: { min: round(Math.min(...minsRead), 9), p10: round(quant(minsRead, 0.1), 9), median: round(median(minsRead), 9), key8_of_min: pr.key8, iso_of_min: pr.hf_min_read_iso },
      hf_min_held: { min: round(Math.min(...minsHeld), 9), p10: round(quant(minsHeld, 0.1), 9), median: round(median(minsHeld), 9), key8_of_min: ph.key8, iso_of_min: ph.hf_min_held_iso },
      below_read: below(minsRead), below_held: below(minsHeld),
      held_end_decomp_median_bps: medDec, held_end_decomp_range_bps: rangeDec,
      release_model_min: round(Math.min(...paths.map((p) => p.hf_min_release_model)), 9),
    },
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Drop needed for the closest loop
// ---------------------------------------------------------------------------------------------------------------

export interface DropNeeded {
  key8: string;
  hf_min: number;
  hf_min_source: 'read' | 'model';
  hf_min_iso: string;
  uniform_collateral_drop_pct: number;
  quantities: { quantity: string; sensitivity: number; move_needed_pct: number | null; observed_worst_pct: number; observed_worst_iso: string; ratio_needed_to_observed: number | null; why: string }[];
  /** Continuously compounded APRs: the fastest hourly growth of the debt index mix, the window-average collateral accrual. */
  accrual: { borrow_apr_peak: number; collateral_accrual_apr: number; net_drift_apr: number; days_to_hf_1_at_peak: number | null; window_days: number };
  lt_cut_needed_pct_points: number;
}

/**
 * For one loop: the move in each input alone that takes its lowest HF to 1. Sensitivity s = ∂ln HF/∂ln q (collateral
 * share on q − debt share on q); the needed move is exp(−ln HF / s) − 1 when s > 0, none when s ≤ 0 (the input moves
 * collateral and debt together, or only debt the other way).
 */
export function dropNeeded(r: ChainReads, p: AccountPath, moves: readonly SeriesMove[]): DropNeeded {
  const useRead = p.hf_min_read <= p.hf_min_held;
  const hf = useRead ? p.hf_min_read : p.hf_min_held;
  const lnhf = Math.log(hf);
  const qs: DropNeeded['quantities'] = [];
  const feeds = new Set([...Object.keys(p.exposure.collateral_by_feed), ...Object.keys(p.exposure.debt_by_feed)]);
  for (const f of [...feeds].sort()) {
    if (f === 'fixed $1') continue;
    const s = (p.exposure.collateral_by_feed[f] ?? 0) - (p.exposure.debt_by_feed[f] ?? 0);
    const mv = moves.find((m) => m.name === `feed ${f}`);
    if (!mv) throw new Error(`e3Q1: no move for feed ${f}`);
    const need = s > 1e-12 ? (Math.exp(-lnhf / s) - 1) * 100 : null;
    qs.push({ quantity: `Chainlink ${f}`, sensitivity: round(s, 9), move_needed_pct: need === null ? null : round(need, 6),
      observed_worst_pct: s >= 0 ? mv.min_rel_pct : mv.max_rel_pct, observed_worst_iso: mv.min_tick_iso,
      ratio_needed_to_observed: need === null || mv.min_rel_pct === 0 ? null : round(need / (s >= 0 ? mv.min_rel_pct : mv.max_rel_pct), 3),
      why: s > 1e-12 ? 'this feed prices more collateral than debt' : 'this feed prices the debt as much as or more than the collateral: a fall cannot lower HF' });
  }
  for (const [sym, w] of Object.entries(p.exposure.collateral_by_ratio).sort()) {
    const head = sourceChain(r, sym, r.blocks.start)[0]!;
    const mv = moves.find((m) => m.name === `ratio ${head.description}`);
    if (!mv) throw new Error(`e3Q1: no ratio move for ${sym}`);
    const need = (Math.exp(-lnhf / w) - 1) * 100;
    qs.push({ quantity: `${sym} exchange rate (${head.ratio_provider})`, sensitivity: round(w, 9), move_needed_pct: round(need, 6), observed_worst_pct: mv.min_rel_pct,
      observed_worst_iso: mv.min_tick_iso, ratio_needed_to_observed: mv.min_rel_pct === 0 ? null : round(need / mv.min_rel_pct, 3),
      why: 'a fall needs a loss in the vault\'s own accounting (convertToAssets / exit rate); the window only shows growth' });
  }
  // Accrual: the fastest hourly growth of the loop's debt index mix over the window (annualized), against the pace of
  // its collateral accrual over the window; the days a held position needs at that net drift to reach HF = 1.
  const ticks = r.blocks.ticks;
  const bts = tickBlockTs(r);
  let peak = 0;
  for (let k = 1; k < ticks.length; k++) {
    // the index is read at the tick block, so its growth spans the block timestamps (not the tick clock)
    const dt = bts[k]! - bts[k - 1]!;
    if (!(dt > 0)) continue;
    let g = 0;
    for (const [sym, w] of Object.entries(p.exposure.debt_by_symbol)) {
      const v = r.series.debt_index_ray[sym]!;
      g += w * Math.log(num(v[k]!, 27) / num(v[k - 1]!, 27));
    }
    peak = Math.max(peak, (g * 365 * 86_400) / dt);
  }
  const days = (ticks[ticks.length - 1]![1] - ticks[0]![1]) / 86_400;
  const collApr = (p.held_at_end.collateral_accrual_bps / 1e4) * (365 / days);
  const drift = peak - collApr;
  return {
    key8: p.key8, hf_min: round(hf, 9), hf_min_source: useRead ? 'read' : 'model', hf_min_iso: useRead ? p.hf_min_read_iso : p.hf_min_held_iso,
    uniform_collateral_drop_pct: round((1 - 1 / hf) * 100, 6), quantities: qs,
    accrual: { borrow_apr_peak: round(peak, 6), collateral_accrual_apr: round(collApr, 6), net_drift_apr: round(drift, 6),
      days_to_hf_1_at_peak: drift > 0 ? round((lnhf / drift) * 365, 2) : null, window_days: round(days, 3) },
    lt_cut_needed_pct_points: round(p.account_lt * (1 - 1 / hf) * 100, 4),
  };
}

// ---------------------------------------------------------------------------------------------------------------
// Lock mechanics and what the exploit did not touch
// ---------------------------------------------------------------------------------------------------------------

export interface LockOut {
  anchors: Record<string, { block: number; ts: number; iso: string }>;
  usdc: { util_start: number; util_max: number; borrow_rate_start: number; borrow_rate_max: number; ir: { base_bps: number; slope1_bps: number; slope2_bps: number; optimal_bps: number }; days_at_or_above_999: string[] };
  usdt: { util_start: number; util_max: number; borrow_rate_start: number; borrow_rate_max: number; rows: number; proxy: string };
  flows_by_phase: Record<string, { supply: number; repay: number; withdraw: number; borrow: number; net_out: number; n: number }>;
  large_borrows: { rows: number; usd: number; by_emode_usd: Record<string, number>; zero_collateral_rows: number; note: string };
  not_touched: {
    loops_with_rseth: number;
    rseth_emodes: { id: number; label: string; collateral: readonly string[]; borrowable: readonly string[] }[];
    loop_emodes_containing_rseth: number;
    usd_oracle_inputs_with_eth: string[];
    rseth_ratio_moved: boolean;
    rseth_vs_eth_end_rel_pct: number;
    eth_usd_move: SeriesMove;
    emode_lt_changed: { id: number; start: string[]; end: string[] }[];
    liquidation_calls_on_loops: number;
    liquidation_calls_on_core_usdc_in_window: number;
  };
}

export function lockMechanics(r: ChainReads, inp: E3Inputs, oracle: readonly OracleRow[], moves: readonly SeriesMove[]): LockOut {
  const anchors = loadChainTable('e3', 'anchors');
  const S = r.blocks.start;
  const E = r.blocks.end;
  const lock = anchors.find((a) => a.name === 'lock_onset')!;
  const full = inp.fullLock!;
  const util = [...loadChainTable('e3', 'usdc_utilization')].sort((a, b) => a.block - b.block).filter((u) => u.block >= S && u.block <= E);
  const rs = loadChainTable('e3', 'reserve_state').filter((x) => x.block >= S && x.block <= E);
  const usdcRs = rs.filter((x) => x.venue_id.endsWith('0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48')).sort((a, b) => a.block - b.block);
  const usdtRs = rs.filter((x) => x.venue_id.endsWith('0xdac17f958d2ee523a2206206994597c13d831ec7')).sort((a, b) => a.block - b.block);
  const daily = loadChainTable('e3', 'usdc_utilization_daily');
  const startDay = iso(inp.startTs).slice(0, 10);
  const endDay = iso(inp.endTs).slice(0, 10);
  const lockDays = daily.filter((d) => d.day >= startDay && d.day <= endDay && d.max_utilization >= E3_LOCK_UTILIZATION).map((d) => d.day).sort();
  const flows = loadChainTable('e3', 'flows');
  const phases: [string, number, number][] = [['exploit_to_lock_onset', S, lock.block - 1], ['lock_onset_to_full_lock', lock.block, full.block - 1], ['full_lock_to_end', full.block, E]];
  const by: LockOut['flows_by_phase'] = {};
  for (const [name, a, b] of phases) {
    const x = { supply: 0, repay: 0, withdraw: 0, borrow: 0, net_out: 0, n: 0 };
    for (const f of flows) {
      if (f.block < a || f.block > b) continue;
      const amt = f.amount_raw === null ? 0 : num(f.amount_raw, 6);
      if (f.kind === 'supply') x.supply += amt;
      else if (f.kind === 'repay' && f.use_atokens !== true) x.repay += amt;
      else if (f.kind === 'withdraw') x.withdraw += amt;
      else if (f.kind === 'borrow') x.borrow += amt;
      else continue;
      x.n++;
    }
    x.net_out = x.withdraw + x.borrow - x.supply - x.repay;
    by[name] = { supply: round(x.supply, 2), repay: round(x.repay, 2), withdraw: round(x.withdraw, 2), borrow: round(x.borrow, 2), net_out: round(x.net_out, 2), n: x.n };
  }
  const lb = r.large_usdc_borrows.rows;
  const byEmode: Record<string, number> = {};
  for (const x of lb) byEmode[x.emode ?? 'unread'] = round((byEmode[x.emode ?? 'unread'] ?? 0) + num(x.amount_raw, 6), 2);
  const em = loadChainTable('e3', 'emodes_start');
  const rsethModes = em.filter((e) => e.collateral_symbols.includes('rsETH')).map((e) => ({ id: e.id, label: e.label, collateral: e.collateral_symbols, borrowable: e.borrowable_symbols }));
  const rsIds = new Set(rsethModes.map((e) => e.id));
  const loopsRs = inp.subjects.filter((s) => s.chain.collateral_assets.some((a) => a.symbol === 'rsETH')).length;
  const usdSyms = new Set(inp.subjects.flatMap((s) => [...s.chain.collateral_assets, ...s.chain.debt_assets].map((a) => a.symbol)));
  const ethInputs = oracle.filter((o) => usdSyms.has(o.symbol) && o.chain.some((n) => /eth/i.test(n.description))).map((o) => o.symbol);
  const rsethAdapter = oracle.find((o) => o.symbol === 'rsETH')!.source;
  const rr = r.series.ratio[rsethAdapter]!;
  const pr = r.series_contracts.price_symbols;
  const pRs = r.series.prices_raw.map((row) => num(row![pr.indexOf('rsETH')]!, 8));
  const pEth = r.series.prices_raw.map((row) => num(row![pr.indexOf('WETH')]!, 8));
  const emodeChanges: LockOut['not_touched']['emode_lt_changed'] = [];
  for (const e of r.emode_configs.filter((x) => x.block === S)) {
    const f = r.emode_configs.find((x) => x.block === E && x.id === e.id);
    if (f && JSON.stringify(f.values) !== JSON.stringify(e.values)) emodeChanges.push({ id: e.id, start: e.values ?? [], end: f.values ?? [] });
  }
  const loopUsers = new Set(inp.subjects.map((s) => s.chain.user.toLowerCase()));
  const liqWin = flows.filter((f) => f.kind === 'liquidation' && f.block >= S && f.block <= E);
  return {
    anchors: {
      exploit: { block: S, ts: inp.startTs, iso: iso(inp.startTs) },
      lock_onset: { block: lock.block, ts: lock.ts, iso: iso(lock.ts) },
      full_lock: { block: full.block, ts: full.ts, iso: iso(full.ts) },
      end: { block: E, ts: inp.endTs, iso: iso(inp.endTs) },
    },
    usdc: {
      util_start: round(util[0]!.utilization, 6), util_max: round(Math.max(...util.map((u) => u.utilization)), 6),
      borrow_rate_start: usdcRs[0]!.borrow_rate, borrow_rate_max: Math.max(...usdcRs.map((x) => x.borrow_rate)),
      ir: { base_bps: usdcRs[0]!.ir_base_bps, slope1_bps: usdcRs[0]!.ir_slope1_bps, slope2_bps: usdcRs[0]!.ir_slope2_bps, optimal_bps: usdcRs[0]!.ir_optimal_bps },
      days_at_or_above_999: lockDays,
    },
    usdt: { util_start: round(usdtRs[0]!.utilization, 6), util_max: round(Math.max(...usdtRs.map((x) => x.utilization)), 6),
      borrow_rate_start: usdtRs[0]!.borrow_rate, borrow_rate_max: Math.max(...usdtRs.map((x) => x.borrow_rate)), rows: usdtRs.length, proxy: 'hourly' },
    flows_by_phase: by,
    large_borrows: { rows: lb.length, usd: round(lb.reduce((a, x) => a + num(x.amount_raw, 6), 0), 2), by_emode_usd: byEmode,
      zero_collateral_rows: lb.filter((x) => x.account !== null && big(x.account[0]!) < 10n ** 8n).length,
      note: `USDC borrows ≥ $1M between the exploit (block ${S}) and the full lock (block ${full.block}); the borrower's e-mode and totals read at the borrow block (rows with < $1 of collateral are borrow-and-repay in one transaction)` },
    not_touched: {
      loops_with_rseth: loopsRs, rseth_emodes: rsethModes,
      loop_emodes_containing_rseth: inp.subjects.filter((s) => rsIds.has(s.chain.emode_id)).length,
      usd_oracle_inputs_with_eth: ethInputs,
      rseth_ratio_moved: rr.some((v) => v !== rr[0]),
      rseth_vs_eth_end_rel_pct: round((pRs[pRs.length - 1]! / pEth[pEth.length - 1]! / (pRs[0]! / pEth[0]!) - 1) * 100, 9),
      eth_usd_move: moves.find((m) => m.name === 'feed ETH / USD')!,
      emode_lt_changed: emodeChanges,
      liquidation_calls_on_loops: liqWin.filter((f) => f.user !== null && loopUsers.has(f.user.toLowerCase())).length,
      liquidation_calls_on_core_usdc_in_window: liqWin.length,
    },
  };
}
