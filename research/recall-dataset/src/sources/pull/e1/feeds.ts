// Oracle feed graph (spec §5 E1: "Aave priced USDe from Capped USDT/USD … sUSDe from Capped sUSDe/USDT/USD"; MQ-7: "which
// Morpho sUSDe/USDe markets used market-price oracles on Oct 10, 2025"). Every node is read on chain at one block: its
// getters are probed (a revert = the getter does not exist), its type follows from which getters answer, and its pointers
// (aggregator, CAPO sub-feeds, ratio providers, Pendle markets) are walked to the leaves. A node's price class says what its
// answer follows:
//   market       a market price of the pair it describes (Chainlink / RedStone market feeds, a Pendle AMM TWAP of a live PT)
//   fundamental  an exchange or redemption rate (ERC-4626 convertToAssets, CAPO ratio providers, "exchange rate" feeds)
//   fixed        a deterministic schedule or constant (Pendle linear discount, a hard-coded 1:1, the Pendle rate of a PT whose
//                market expired at or before the block: PendlePYOracleLib returns the post-maturity rate, not a TWAP)
//   composite    a product of other nodes (CAPO adapters); see its leaves
//   unknown      no rule matched (reported, never guessed)
// Types are inferred from getters (selectors in e1/selectors.ts), not from a pinned source; the rule is in feedType().

import type { AbiValue } from '../../abi.ts';
import { getBlock, getCode, type RpcClient } from '../../rpc.ts';
import { bytes32Ascii, callAt, eip1167Implementation, probeManyByCode, type ProbeSpec } from './calls.ts';
import { usdClassOf } from './config.ts';
import { E1_FN } from './selectors.ts';

const P = (key: string, f: { sig: string }, returns: string[]): ProbeSpec => ({ key, sig: f.sig, returns });

/** Getters probed on every feed node (a revert means "not this type"). */
export const FEED_PROBES: readonly ProbeSpec[] = [
  P('description', E1_FN.description, ['string']),
  P('decimals', { sig: 'decimals()' }, ['uint8']),
  P('latestAnswer', E1_FN.latestAnswer, ['int256']),
  P('aggregator', E1_FN.aggregator, ['address']),
  P('typeAndVersion', E1_FN.typeAndVersion, ['string']),
  P('assetToUsd', E1_FN.assetToUsdAggregator, ['address']),
  P('baseToUsd', E1_FN.baseToUsdAggregator, ['address']),
  P('ratioProvider', E1_FN.ratioProvider, ['address']),
  P('getRatio', E1_FN.getRatio, ['int256']),
  P('isCapped', E1_FN.isCapped, ['bool']),
  P('getPriceCap', E1_FN.getPriceCap, ['int256']),
  P('pendlePT', E1_FN.pendlePrincipalToken, ['address']),
  P('capoMaturity', E1_FN.capoMaturity, ['uint256']),
  P('discountRatePerYear', E1_FN.discountRatePerYear, ['uint256']),
  P('maxDiscountRatePerYear', E1_FN.maxDiscountRatePerYear, ['uint256']),
  P('currentDiscount', E1_FN.getCurrentDiscount, ['uint256']),
  P('pegToBase', E1_FN.pegToBase, ['address']),
  P('assetToPeg', E1_FN.assetToPeg, ['address']),
  P('pendleMarket', E1_FN.pendleMarket, ['address']),
  P('twapDuration', E1_FN.twapDuration, ['uint32']),
  P('linearPT', E1_FN.linearPT, ['address']),
  P('baseDiscountPerYear', E1_FN.baseDiscountPerYear, ['uint256']),
  P('linearMaturity', E1_FN.linearMaturity, ['uint256']),
  P('redstoneFeedId', E1_FN.redstoneFeedId, ['bytes32']),
  P('feed1', E1_FN.feed1, ['address']),
  P('feed2', E1_FN.feed2, ['address']),
  P('activeOracle', E1_FN.activeOracle, ['address']),
  P('rateOracle', E1_FN.rateOracle, ['address']),
  P('ghoPrice', E1_FN.ghoPrice, ['uint256']),
];

export type FeedType =
  | 'chainlink_proxy' | 'chainlink_aggregator' | 'capo_stable' | 'capo_ratio' | 'capo_pendle_linear' | 'capo_peg_to_base'
  | 'pendle_twap' | 'pendle_linear_discount' | 'pendle_rate_adapter' | 'redstone' | 'feed_switch' | 'constant' | 'unknown';
export type PriceClass = 'market' | 'fundamental' | 'fixed' | 'composite' | 'unknown';

export interface FeedNode {
  address: string;
  block: number;
  code_bytes: number;
  implementation: string | null;
  type: FeedType;
  description: string | null;
  decimals: number | null;
  latest_answer_raw: string | null;
  /** Sub-feeds and referenced contracts by role (aggregator, asset_to_usd, base_to_usd, ratio_provider, peg_to_base, asset_to_peg, pendle_pt, pendle_market, linear_pt). */
  pointers: Record<string, string>;
  params: Record<string, string | boolean | number>;
  /** The asset whose price the node reports, when it can be read off the node (Chainlink description base, RedStone feed id, 'PT' for a Pendle TWAP). */
  prices_symbol: string | null;
  class: PriceClass;
  class_reason: string;
}

const s = (v: AbiValue[] | null | undefined): string | null => (v ? String(v[0]) : null);
const addr = (v: AbiValue[] | null | undefined): string | null => {
  const a = s(v)?.toLowerCase() ?? null;
  return a && !/^0x0{40}$/.test(a) ? a : null;
};

/** A description naming a Pendle PT rate read from the market (an AMM TWAP), e.g. "PT eUSDe 29MAY2025 PtToSyRate adapter". */
export const PENDLE_RATE_RE = /PtTo(Sy|Asset)Rate/i;

/** Which getters answered → type (first match wins). */
export function feedType(p: Record<string, AbiValue[] | null>): FeedType {
  if (p.feed1 && p.feed2 && p.activeOracle) return 'feed_switch';
  if (p.ghoPrice) return 'constant';
  if (p.rateOracle && PENDLE_RATE_RE.test(s(p.description) ?? '')) return 'pendle_rate_adapter';
  if (p.pendlePT && p.discountRatePerYear) return 'capo_pendle_linear';
  if (p.ratioProvider && p.baseToUsd) return 'capo_ratio';
  if (p.pegToBase && p.assetToPeg) return 'capo_peg_to_base';
  if (p.assetToUsd && (p.isCapped || p.getPriceCap)) return 'capo_stable';
  if (p.pendleMarket && p.twapDuration) return 'pendle_twap';
  if (p.linearPT && p.baseDiscountPerYear) return 'pendle_linear_discount';
  if (p.redstoneFeedId) return 'redstone';
  if (p.aggregator) return 'chainlink_proxy';
  if (p.typeAndVersion && /aggregator/i.test(s(p.typeAndVersion) ?? '')) return 'chainlink_aggregator';
  return 'unknown';
}

/** A description or feed id naming an exchange/redemption rate rather than a market price (a choice; the words are the feeds' own). */
export const FUNDAMENTAL_RE = /exchange rate|fundamental|redemption|\bnav\b|ratio/i;
/** A description naming a constant (a choice; the words are the feeds' own, e.g. "Dummy feed with 12 decimals"). */
export const CONSTANT_RE = /dummy|constant|fixed price/i;

/**
 * The Pendle market behind a PT-rate leaf and its maturity at the block the node is read at (chain reads: the market's
 * expiry() and the block's timestamp). Null when the node is not a Pendle TWAP / rate adapter or its market is not known.
 */
export interface PendleMaturity { market: string; expiry: number; blockTs: number }

/** True when the PT's market has matured at the block: Pendle's isExpired() is expiry ≤ block.timestamp. */
export function pendleExpired(m: PendleMaturity | null | undefined): boolean {
  return !!m && m.expiry <= m.blockTs;
}

/**
 * Class of a PT-rate leaf whose market matured at or before the block (pendle-core-v2-public PendlePYOracleLib
 * getPtToAssetRateRaw: `if (expiry <= block.timestamp) return PMath.ONE`; getPtToSyRate divides that by the SY / PY
 * index). After maturity the answer no longer reads the AMM's TWAP, so the leaf is not a market price.
 */
export const EXPIRED_PT_CLASS: PriceClass = 'fixed';

export function classifyNode(type: FeedType, description: string | null, feedId: string | null, maturity: PendleMaturity | null = null): { cls: PriceClass; reason: string } {
  if ((type === 'pendle_twap' || type === 'pendle_rate_adapter') && pendleExpired(maturity)) {
    const m = maturity!;
    return {
      cls: EXPIRED_PT_CLASS,
      reason: `Pendle market ${m.market} matured at ${new Date(m.expiry * 1000).toISOString()} (expiry() ${m.expiry} ≤ block ts ${m.blockTs}): the PT rate is the post-maturity rate (PendlePYOracleLib: PMath.ONE asset per PT), not an AMM TWAP`,
    };
  }
  switch (type) {
    case 'chainlink_proxy':
    case 'chainlink_aggregator':
      return FUNDAMENTAL_RE.test(description ?? '')
        ? { cls: 'fundamental', reason: `Chainlink feed "${description}" names a rate` }
        : { cls: 'market', reason: `Chainlink market feed "${description}"` };
    case 'redstone':
      return FUNDAMENTAL_RE.test(feedId ?? '')
        ? { cls: 'fundamental', reason: `RedStone feed id "${feedId}" names a rate` }
        : { cls: 'market', reason: `RedStone market feed id "${feedId}"` };
    case 'pendle_twap': return { cls: 'market', reason: 'Pendle AMM TWAP of the PT (PendleChainlinkOracle: market(), twapDuration())' };
    case 'pendle_linear_discount': return { cls: 'fixed', reason: 'linear discount to maturity (PT(), baseDiscountPerYear()): deterministic in time' };
    case 'pendle_rate_adapter': return { cls: 'market', reason: `Pendle PT rate from the market oracle (oracle(); "${description}"): an AMM TWAP` };
    case 'feed_switch': return { cls: 'composite', reason: 'two-feed switch (FEED_1, FEED_2, getActiveOracle): answers from the active feed' };
    case 'constant': return { cls: 'fixed', reason: 'constant price getter (GHO_PRICE)' };
    case 'capo_stable': return { cls: 'composite', reason: 'CAPO stable adapter: min(sub-feed, price cap)' };
    case 'capo_ratio': return { cls: 'composite', reason: 'CAPO ratio adapter: base feed × capped ratio provider rate' };
    case 'capo_pendle_linear': return { cls: 'composite', reason: 'CAPO Pendle adapter: sub-feed × (1 − linear discount to maturity)' };
    case 'capo_peg_to_base': return { cls: 'composite', reason: 'CAPO peg adapter: asset/peg feed × peg/base feed' };
    default:
      if (CONSTANT_RE.test(description ?? '')) return { cls: 'fixed', reason: `no getter pattern; description "${description}" names a constant` };
      if (FUNDAMENTAL_RE.test(description ?? '')) return { cls: 'fundamental', reason: `no getter pattern; description "${description}" names a rate` };
      return { cls: 'unknown', reason: 'no getter pattern matched' };
  }
}

/** The asset a node prices, from its own description or feed id (null for composites and rates). */
export function pricesSymbol(type: FeedType, description: string | null, feedId: string | null): string | null {
  if (type === 'chainlink_proxy' || type === 'chainlink_aggregator') {
    const m = /^\s*([^/]+?)\s*\/\s*/.exec(description ?? '');
    return m ? m[1]!.trim() : null;
  }
  if (type === 'redstone') return feedId ? feedId.replace(/_FUNDAMENTAL$/i, '') : null;
  if (type === 'pendle_twap' || type === 'pendle_linear_discount' || type === 'pendle_rate_adapter') return 'PT';
  return null;
}

/** Every PUSH20 constant in a contract's runtime code (immutables and hard-coded addresses), in code order, unique. */
export function codeAddressConstants(code: string): string[] {
  const b = Buffer.from(code.replace(/^0x/, ''), 'hex');
  const out: string[] = [];
  for (let i = 0; i < b.length; i++) {
    const op = b[i]!;
    if (op >= 0x60 && op <= 0x7f) {
      const n = op - 0x5f;
      if (n === 20 && i + 20 < b.length) {
        const a = '0x' + b.subarray(i + 1, i + 21).toString('hex');
        if (!/^0x0{40}$/.test(a) && !out.includes(a)) out.push(a);
      }
      i += n;
    }
  }
  return out;
}

/**
 * The Pendle market of each PT-rate node and its expiry at `block`. A PendleChainlinkOracle names its market (market());
 * a PtTo*Rate adapter passes it to its rate oracle as a code constant (getPtToSyRate(market, duration)), so the adapter's
 * PUSH20 constants other than the rate oracle are probed and the one that answers both expiry() and readTokens() (an
 * IPMarket) is its market. Every value is a chain read at `block`.
 */
export async function pendleMaturities(c: RpcClient, nodes: readonly { address: string; type: FeedType; pointers: Record<string, string>; code: string }[], block: number): Promise<Map<string, PendleMaturity>> {
  const pend = nodes.filter((n) => n.type === 'pendle_twap' || n.type === 'pendle_rate_adapter');
  const out = new Map<string, PendleMaturity>();
  if (pend.length === 0) return out;
  const cands = new Map<string, string[]>();
  for (const n of pend) {
    if (n.pointers.pendle_market) cands.set(n.address, [n.pointers.pendle_market]);
    else cands.set(n.address, codeAddressConstants(n.code).filter((a) => a !== n.address && a !== n.pointers.rate_oracle));
  }
  const all = [...new Set([...cands.values()].flat())];
  if (all.length === 0) return out;
  const r = await callAt(c, all.flatMap((a) => [
    { to: a, sig: E1_FN.ptExpiry.sig, returns: ['uint256'], block },
    { to: a, sig: E1_FN.marketReadTokens.sig, returns: ['address', 'address', 'address'], block },
  ]));
  // expiry of each candidate that is an IPMarket (expiry() and readTokens() both answer), else absent
  const expiryOf = new Map<string, number>();
  all.forEach((a, i) => {
    const e = r[2 * i]!;
    if (e.ok && r[2 * i + 1]!.ok) expiryOf.set(a, Number(e.values[0] as bigint));
  });
  const blockTs = (await getBlock(c, block)).timestamp;
  for (const n of pend) {
    const ms = (cands.get(n.address) ?? []).filter((a) => expiryOf.has(a));
    if (ms.length !== 1) continue; // none or ambiguous: no maturity (the class stays the type's own)
    out.set(n.address, { market: ms[0]!, expiry: expiryOf.get(ms[0]!)!, blockTs });
  }
  return out;
}

/** Depth of the pointer walk (a choice: CAPO → proxy → aggregator is 3; one level of margin). */
export const FEED_WALK_DEPTH = 4;

/**
 * Describes every address in `roots` and the feeds they point to, at `block`. Pointer roles that are feeds are walked;
 * ratio providers, PTs and Pendle markets are recorded as pointers only (they are tokens or markets, not feeds).
 */
export async function describeFeeds(c: RpcClient, roots: readonly string[], block: number): Promise<Map<string, FeedNode>> {
  const out = new Map<string, FeedNode>();
  let frontier = [...new Set(roots.map((r) => r.toLowerCase()))];
  for (let depth = 0; depth < FEED_WALK_DEPTH && frontier.length; depth++) {
    const todo = frontier.filter((a) => !out.has(a));
    const codes = await c.batch(todo.map((a) => ({ method: 'eth_getCode', params: [a, '0x' + block.toString(16)] })));
    const probes = await probeManyByCode(c, todo, FEED_PROBES, block);
    const next: string[] = [];
    const staged: { a: string; code: string; type: FeedType; description: string | null; feedId: string | null; pointers: Record<string, string>; params: Record<string, string | boolean | number>; decimals: number | null; latest: string | null }[] = [];
    todo.forEach((a, i) => {
      const code = codes[i]!.ok && typeof codes[i]!.result === 'string' ? (codes[i]!.result as string) : '0x';
      const p = probes[i]!;
      const type = feedType(p);
      const description = s(p.description);
      const feedId = p.redstoneFeedId ? bytes32Ascii(String(p.redstoneFeedId[0])) : null;
      const pointers: Record<string, string> = {};
      const put = (k: string, v: string | null, walk: boolean) => { if (v) { pointers[k] = v; if (walk) next.push(v); } };
      put('aggregator', addr(p.aggregator), true);
      put('asset_to_usd', addr(p.assetToUsd), true);
      put('base_to_usd', addr(p.baseToUsd), true);
      put('peg_to_base', addr(p.pegToBase), true);
      put('asset_to_peg', addr(p.assetToPeg), true);
      put('ratio_provider', addr(p.ratioProvider), false);
      put('pendle_pt', addr(p.pendlePT), false);
      put('pendle_market', addr(p.pendleMarket), false);
      put('linear_pt', addr(p.linearPT), false);
      put('active', addr(p.activeOracle), true);
      put('feed_1', addr(p.feed1), true);
      put('feed_2', addr(p.feed2), true);
      put('rate_oracle', addr(p.rateOracle), false);
      const params: Record<string, string | boolean | number> = {};
      for (const k of ['getRatio', 'getPriceCap', 'capoMaturity', 'discountRatePerYear', 'maxDiscountRatePerYear', 'currentDiscount', 'twapDuration', 'baseDiscountPerYear', 'linearMaturity', 'ghoPrice'] as const) {
        if (p[k]) params[k] = String(p[k]![0]);
      }
      if (p.isCapped) params.isCapped = Boolean(p.isCapped[0]);
      if (feedId) params.redstoneFeedId = feedId;
      if (p.typeAndVersion) params.typeAndVersion = String(p.typeAndVersion[0]);
      staged.push({ a, code, type, description, feedId, pointers, params, decimals: p.decimals ? Number(p.decimals[0] as bigint) : null, latest: s(p.latestAnswer) });
    });
    const mat = await pendleMaturities(c, staged.map((x) => ({ address: x.a, type: x.type, pointers: x.pointers, code: x.code })), block);
    for (const x of staged) {
      const m = mat.get(x.a) ?? null;
      if (m) {
        if (!x.pointers.pendle_market) x.pointers.pendle_market = m.market;
        x.params.pendleExpiry = m.expiry;
        x.params.blockTs = m.blockTs;
      }
      const { cls, reason } = classifyNode(x.type, x.description, x.feedId, m);
      out.set(x.a, {
        address: x.a, block, code_bytes: Math.max(0, (x.code.length - 2) / 2), implementation: eip1167Implementation(x.code), type: x.type,
        description: x.description, decimals: x.decimals, latest_answer_raw: x.latest,
        pointers: x.pointers, params: x.params, prices_symbol: pricesSymbol(x.type, x.description, x.feedId), class: cls, class_reason: reason,
      });
    }
    frontier = [...new Set(next)];
  }
  return out;
}

export interface FeedLeaf { address: string; type: FeedType; class: PriceClass; prices_symbol: string | null; description: string | null; role: string }

/** The non-composite nodes under `root` (walking feed pointers; ratio providers become 'fundamental' leaves, CAPO Pendle discounts 'fixed' leaves). */
export function feedLeaves(nodes: ReadonlyMap<string, FeedNode>, root: string, role = 'root'): FeedLeaf[] {
  const n = nodes.get(root.toLowerCase());
  if (!n) return [{ address: root.toLowerCase(), type: 'unknown', class: 'unknown', prices_symbol: null, description: null, role }];
  if (n.class !== 'composite') return [{ address: n.address, type: n.type, class: n.class, prices_symbol: n.prices_symbol, description: n.description, role }];
  const out: FeedLeaf[] = [];
  // a switch answers from its active feed only; the other feed is a pointer, not a leaf
  for (const k of n.type === 'feed_switch' ? ['active'] : ['aggregator', 'asset_to_usd', 'base_to_usd', 'peg_to_base', 'asset_to_peg']) {
    const a = n.pointers[k];
    if (a) out.push(...feedLeaves(nodes, a, `${role}.${k}`));
  }
  if (n.pointers.ratio_provider) out.push({ address: n.pointers.ratio_provider, type: 'unknown', class: 'fundamental', prices_symbol: null, description: 'ratio provider (exchange rate)', role: `${role}.ratio_provider` });
  if (n.type === 'capo_pendle_linear') out.push({ address: n.address, type: n.type, class: 'fixed', prices_symbol: 'PT', description: 'linear discount to maturity', role: `${role}.discount` });
  return out;
}

/** True when a leaf is a market price of a USDe-family asset or of a PT (follows a USDe market move). */
export function leafFollowsUsdeMarket(l: FeedLeaf): boolean {
  if (l.class !== 'market') return false;
  if (l.prices_symbol === 'PT') return true;
  return l.prices_symbol !== null && usdClassOf(l.prices_symbol) === 'usde_family';
}

/** Raw code of each address at `block` (for proxies: EIP-1167 implementation). */
export async function codeSize(c: RpcClient, address: string, block: number): Promise<{ bytes: number; implementation: string | null }> {
  const code = await getCode(c, address, block);
  return { bytes: Math.max(0, (code.length - 2) / 2), implementation: eip1167Implementation(code) };
}
