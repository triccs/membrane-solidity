// Cross-check of the owner's raw Oct 10 pull (inputs/oct10/, src/sources/oct10.ts) against the live E1 chain pull
// (data/chain/e1/, src/sources/chain.ts; provenance.json there). Spec §8.1 'Raw E1 pull' (OQ-14) and the gate 1
// tier = raw inputs (§8.2): the census read the owner's files, so before tier = raw is trusted their mainnet rows are
// joined to independently pulled chain rows.
//
//   Aave    owner aave_liquidations_enriched.csv (mainnet rows) ↔ e1/aave_liquidations, key (tx_hash, log_index)
//   Morpho  owner morpho_liquidations.csv (mainnet rows)        ↔ e1/morpho_liquidations, key (tx_hash, log_index)
//   Rounds  owner chainlink_rounds.csv                          ↔ e1/chainlink_rounds (kind = round), key (feed,
//           round_id); the owner's round_id is the proxy id phase_id << 64 | agg_round_id and the chain's round_id is
//           the aggregator's own, so the join is (aggregator, agg_round_id) after checking that decomposition on every
//           owner row and that the owner's feed label names the chain aggregator's description.
// Raw integers are compared exactly (bigint); wallets through the chain pull's own salted hash (wallet_hash with the
// salt its provenance names); a difference is explained only by a rule checked on every row (named below), else it is
// listed as unexplained. Off-mainnet owner rows have no chain counterpart here (the E1 pull is mainnet only).

import { writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { chainProvenance, chainSaltSource, loadChainTable } from '../sources/chain.ts';
import type { ChainLoadOptions, ChainRowOf } from '../sources/chain.ts';
import { DEV_SALT, walletHash } from '../sources/util.ts';
import { loadOct10Aave, loadOct10Morpho, loadOct10Rounds, oct10InputsSummary } from '../sources/oct10.ts';
import type { Oct10AaveRow, Oct10LoadOptions, Oct10MorphoRow, Oct10RoundRow } from '../sources/oct10.ts';
import type { Oct10Prices } from './censusData.ts';
import { GATE1_OUT_DIR, loadCensus } from './censusData.ts';

// ------------------------------------------------------------------------------------------------ constants

export const CROSSCHECK_FILE = 'oct10-crosscheck.json';
/** Version of the cross-check JSON shape. Bump when a field is added or a computed text changes. */
export const CROSSCHECK_VERSION = 2;
/** The owner's chain label for Ethereum mainnet (both CSVs). */
export const OWNER_MAINNET = 'mainnet';
/** How many unexplained differences are listed per field. */
export const CROSSCHECK_FIRST = 10;
/**
 * Owner feed label → the chain aggregator's description() (e1/chainlink_rounds `feed`). The owner labels the STETH/ETH
 * market feed 'wstETH/ETH'; its aggregator answers "STETH / ETH" (membrane-app build-evidence.ts:1655 says so too).
 */
export const OWNER_FEED_TO_CHAIN: Readonly<Record<string, string>> = {
  'ETH/USD': 'ETH / USD', 'BTC/USD': 'BTC / USD', 'wstETH/ETH': 'STETH / ETH',
};
/**
 * Float columns written from the same integer by two programs may differ in the last bits (Python float division vs
 * the puller's toUnits). ASSUMPTION (named): a difference within this relative bound is float formatting, not data.
 */
export const FLOAT_FORMAT_REL = 1e-15;

type ChainAave = ChainRowOf<'e1', 'aave_liquidations'>;
type ChainMorpho = ChainRowOf<'e1', 'morpho_liquidations'>;
type ChainRound = ChainRowOf<'e1', 'chainlink_rounds'>;

// ------------------------------------------------------------------------------------------------ field tallies

export interface CrosscheckFieldTally {
  compared: number;
  equal: number;
  /** explanation name → rows it explains (each explanation is a rule checked on the row, not assumed). */
  explained: Record<string, number>;
  unexplained: number;
  firstUnexplained: { key: string; owner: string; chain: string }[];
}

/**
 * Matched rows by their worst field: every field equal, at least one field different by a named rule (and none
 * unexplained), or at least one unexplained difference. A field count (CrosscheckFieldTally) says how often one column
 * differs; this says how many rows are equal in every field, so "matched" is never read as "equal".
 */
export interface CrosscheckRowTally {
  compared: number;
  allFieldsEqual: number;
  differByNamedRule: number;
  unexplained: number;
}

class Tally {
  readonly t: Record<string, CrosscheckFieldTally> = {};
  private readonly rowsSeen = new Set<string>();
  private readonly rowsRule = new Set<string>();
  private readonly rowsBad = new Set<string>();
  private get(f: string): CrosscheckFieldTally {
    return (this.t[f] ??= { compared: 0, equal: 0, explained: {}, unexplained: 0, firstUnexplained: [] });
  }
  /** Record one comparison; `explain` names the rule that accounts for a difference (null: unexplained). */
  add(f: string, key: string, owner: unknown, chain: unknown, equal: boolean, explain: string | null = null): void {
    const x = this.get(f);
    x.compared++;
    this.rowsSeen.add(key);
    if (equal) { x.equal++; return; }
    if (explain) { x.explained[explain] = (x.explained[explain] ?? 0) + 1; this.rowsRule.add(key); return; }
    x.unexplained++;
    this.rowsBad.add(key);
    if (x.firstUnexplained.length < CROSSCHECK_FIRST) x.firstUnexplained.push({ key, owner: String(owner), chain: String(chain) });
  }
  rows(): CrosscheckRowTally {
    const rule = [...this.rowsRule].filter((k) => !this.rowsBad.has(k)).length;
    return { compared: this.rowsSeen.size, allFieldsEqual: this.rowsSeen.size - rule - this.rowsBad.size, differByNamedRule: rule, unexplained: this.rowsBad.size };
  }
}

function relDiff(a: number, b: number): number {
  if (a === b) return 0;
  const m = Math.max(Math.abs(a), Math.abs(b));
  return m === 0 ? 0 : Math.abs(a - b) / m;
}

const lc = (s: string): string => s.toLowerCase();

export interface JoinCounts {
  owner: number;
  chain: number;
  matched: number;
  ownerOnly: { count: number; byReason: Record<string, number>; blocks: { min: number | null; max: number | null } };
  chainOnly: { count: number; byReason: Record<string, number>; blocks: { min: number | null; max: number | null } };
}

interface Window { from: number; to: number }

/** Join two keyed sets; an unmatched row's reason is whether its block lies outside the other side's window. */
function joinRows<O, C>(owner: readonly O[], chain: readonly C[], ok: (o: O) => string, ck: (c: C) => string,
  ob: (o: O) => number, cb: (c: C) => number, chainWindow: Window | null, ownerWindow: Window | null):
  { pairs: [O, C][]; counts: JoinCounts } {
  const cm = new Map<string, C>();
  for (const c of chain) {
    const k = ck(c);
    if (cm.has(k)) throw new Error(`crosscheck: duplicate chain key ${k}`);
    cm.set(k, c);
  }
  const seen = new Set<string>();
  const pairs: [O, C][] = [];
  const oOnly: number[] = [];
  const oReason: Record<string, number> = {};
  for (const o of owner) {
    const k = ok(o);
    if (seen.has(k)) throw new Error(`crosscheck: duplicate owner key ${k}`);
    seen.add(k);
    const c = cm.get(k);
    if (c) { pairs.push([o, c]); continue; }
    const b = ob(o);
    oOnly.push(b);
    const why = chainWindow && (b < chainWindow.from || b > chainWindow.to) ? 'outside_chain_pull_block_window' : 'missing_from_chain_pull';
    oReason[why] = (oReason[why] ?? 0) + 1;
  }
  const cOnly: number[] = [];
  const cReason: Record<string, number> = {};
  for (const c of chain) {
    if (seen.has(ck(c))) continue;
    const b = cb(c);
    cOnly.push(b);
    const why = ownerWindow && (b < ownerWindow.from || b > ownerWindow.to) ? 'outside_owner_block_range' : 'missing_from_owner_pull';
    cReason[why] = (cReason[why] ?? 0) + 1;
  }
  const mm = (xs: number[]) => ({ min: xs.length ? Math.min(...xs) : null, max: xs.length ? Math.max(...xs) : null });
  return {
    pairs,
    counts: {
      owner: owner.length, chain: chain.length, matched: pairs.length,
      ownerOnly: { count: oOnly.length, byReason: oReason, blocks: mm(oOnly) },
      chainOnly: { count: cOnly.length, byReason: cReason, blocks: mm(cOnly) },
    },
  };
}

function windowOf(table: string, opts: ChainLoadOptions): Window | null {
  const p = chainProvenance('e1', opts.root);
  const t = p?.tables[table];
  return t?.blocks ? { from: t.blocks.from, to: t.blocks.to } : null;
}

function blockRange(xs: readonly number[]): Window | null {
  return xs.length ? { from: Math.min(...xs), to: Math.max(...xs) } : null;
}

// ------------------------------------------------------------------------------------------------ Aave

export interface AaveCrosscheck {
  ownerRows: number;
  ownerByChain: Record<string, number>;
  ownerMainnetBlocks: Window | null;
  chainWindow: Window | null;
  join: JoinCounts;
  fields: Record<string, CrosscheckFieldTally>;
  rows: CrosscheckRowTally;
  /** The owner's intra_block_seq definition, checked on every owner row (all chains). */
  intraBlockSeq: { ownerPerBlockUserDebtAsset: number; ownerRows: number; chainPerBlockUser: number; chainRows: number };
}

export function crossAave(owner: readonly Oct10AaveRow[], chain: readonly ChainAave[], salt: string | null, opts: ChainLoadOptions): AaveCrosscheck {
  const byChain: Record<string, number> = {};
  for (const r of owner) byChain[r.chain] = (byChain[r.chain] ?? 0) + 1;
  const om = owner.filter((r) => r.chain === OWNER_MAINNET);
  const ownerWin = blockRange(om.map((r) => r.block_number));
  const chainWin = windowOf('aave_liquidations', opts);
  const { pairs, counts } = joinRows(om, chain, (o) => `${lc(o.tx_hash)}:${o.log_index}`, (c) => `${lc(c.tx_hash)}:${c.log_index}`,
    (o) => o.block_number, (c) => c.block, chainWin, ownerWin);
  // Earlier same-block liquidations of one user (chain side), for the owner's netting rule.
  const byBlockUser = new Map<string, ChainAave[]>();
  for (const c of chain) {
    const k = `${c.block}|${c.user_hash}`;
    const a = byBlockUser.get(k) ?? [];
    a.push(c);
    byBlockUser.set(k, a);
  }
  const t = new Tally();
  for (const [o, c] of pairs) {
    const key = `${o.tx_hash}:${o.log_index}`;
    t.add('block_number', key, o.block_number, c.block, o.block_number === c.block);
    t.add('ts', key, o.ts, c.ts, o.ts === c.ts);
    if (salt !== null) {
      const uh = walletHash(o.user, salt);
      t.add('user', key, uh, c.user_hash, uh === c.user_hash);
      const lh = walletHash(o.liquidator, salt);
      t.add('liquidator', key, lh, c.liquidator_hash, lh === c.liquidator_hash);
    }
    t.add('collateral_asset', key, o.collateral_asset, c.collateral_asset, lc(o.collateral_asset) === lc(c.collateral_asset));
    t.add('debt_asset', key, o.debt_asset, c.debt_asset, lc(o.debt_asset) === lc(c.debt_asset));
    t.add('collateral_symbol', key, o.collateral_symbol, c.collateral_symbol, o.collateral_symbol === c.collateral_symbol);
    t.add('debt_symbol', key, o.debt_symbol, c.debt_symbol, o.debt_symbol === c.debt_symbol);
    t.add('debt_to_cover_raw', key, o.debt_to_cover_raw, c.debt_to_cover_raw, o.debt_to_cover_raw === BigInt(c.debt_to_cover_raw));
    t.add('liquidated_collateral_raw', key, o.liquidated_collateral_raw, c.liquidated_collateral_raw,
      o.liquidated_collateral_raw === BigInt(c.liquidated_collateral_raw));
    t.add('receive_atoken', key, o.receive_atoken, c.receive_atoken, o.receive_atoken === c.receive_atoken);
    t.add('total_collateral_base_usd', key, o.total_collateral_base_usd, c.pre_total_collateral_base,
      o.total_collateral_base_usd === c.pre_total_collateral_base);
    t.add('total_debt_base_usd', key, o.total_debt_base_usd, c.pre_total_debt_base, o.total_debt_base_usd === c.pre_total_debt_base);
    // health factor: the chain row carries the WAD; the owner wrote a float.
    const hfWad = Number(BigInt(c.pre_health_factor_wad)) / 1e18;
    t.add('health_factor', key, o.health_factor, c.pre_health_factor_wad, o.health_factor === c.pre_health_factor,
      relDiff(o.health_factor, hfWad) <= FLOAT_FORMAT_REL ? 'float_formatting_of_the_same_wad' : null);
    // pre-position reads: the owner nets earlier same-block liquidations of the same user out of the N-1 read.
    const prior = (byBlockUser.get(`${c.block}|${c.user_hash}`) ?? []).filter((x) => x.log_index < c.log_index);
    const priorRepaid = prior.filter((x) => lc(x.debt_asset) === lc(c.debt_asset)).reduce((s, x) => s + BigInt(x.debt_to_cover_raw), 0n);
    const priorSeized = prior.filter((x) => lc(x.collateral_asset) === lc(c.collateral_asset))
      .reduce((s, x) => s + BigInt(x.liquidated_collateral_raw), 0n);
    t.add('prior_same_block_seized_raw (chain) = Σ earlier same-block seizures', key, priorSeized, c.prior_same_block_seized_raw,
      priorSeized === BigInt(c.prior_same_block_seized_raw));
    const cd = BigInt(c.pre_debt_vtoken_raw);
    t.add('pre_debt_raw', key, o.pre_debt_raw, c.pre_debt_vtoken_raw, o.pre_debt_raw === cd,
      priorRepaid > 0n && o.pre_debt_raw === cd - priorRepaid ? 'owner_nets_earlier_same_block_repaid_debt' : null);
    const cc = BigInt(c.pre_collateral_atoken_raw);
    t.add('pre_collateral_raw', key, o.pre_collateral_raw, c.pre_collateral_atoken_raw, o.pre_collateral_raw === cc,
      priorSeized > 0n && o.pre_collateral_raw === cc - priorSeized ? 'owner_nets_earlier_same_block_seized_collateral' : null);
    t.add('intra_block_seq', key, o.intra_block_seq, c.intra_block_seq, o.intra_block_seq === c.intra_block_seq,
      'definition: owner counts earlier same-block LiquidationCalls of the user with the same debt asset, the chain pull of the user');
  }
  // The two seq definitions, checked on every row.
  const seqOk = <R>(rows: readonly R[], group: (r: R) => string, log: (r: R) => number, seq: (r: R) => number): number => {
    const g = new Map<string, R[]>();
    for (const r of rows) {
      const k = group(r);
      const a = g.get(k) ?? [];
      a.push(r);
      g.set(k, a);
    }
    let n = 0;
    for (const a of g.values()) [...a].sort((x, y) => log(x) - log(y)).forEach((r, i) => { if (seq(r) === i) n++; });
    return n;
  };
  return {
    ownerRows: owner.length, ownerByChain: byChain, ownerMainnetBlocks: ownerWin, chainWindow: chainWin, join: counts, fields: t.t, rows: t.rows(),
    intraBlockSeq: {
      ownerPerBlockUserDebtAsset: seqOk(owner, (r) => `${r.chain}|${r.block_number}|${lc(r.user)}|${lc(r.debt_asset)}`, (r) => r.log_index, (r) => r.intra_block_seq),
      ownerRows: owner.length,
      chainPerBlockUser: seqOk(chain, (r) => `${r.block}|${r.user_hash}`, (r) => r.log_index, (r) => r.intra_block_seq),
      chainRows: chain.length,
    },
  };
}

// ------------------------------------------------------------------------------------------------ Morpho

export interface MorphoCrosscheck {
  ownerRows: number;
  ownerByChain: Record<string, number>;
  ownerMainnetBlocks: Window | null;
  chainWindow: Window | null;
  join: JoinCounts;
  fields: Record<string, CrosscheckFieldTally>;
  rows: CrosscheckRowTally;
}

export function crossMorpho(owner: readonly Oct10MorphoRow[], chain: readonly ChainMorpho[], salt: string | null, opts: ChainLoadOptions): MorphoCrosscheck {
  const byChain: Record<string, number> = {};
  for (const r of owner) byChain[r.chain] = (byChain[r.chain] ?? 0) + 1;
  const om = owner.filter((r) => r.chain === OWNER_MAINNET);
  const ownerWin = blockRange(om.map((r) => r.block_number));
  const chainWin = windowOf('morpho_liquidations', opts);
  const { pairs, counts } = joinRows(om, chain, (o) => `${lc(o.tx_hash)}:${o.log_index}`, (c) => `${lc(c.tx_hash)}:${c.log_index}`,
    (o) => o.block_number, (c) => c.block, chainWin, ownerWin);
  const t = new Tally();
  for (const [o, c] of pairs) {
    const key = `${o.tx_hash}:${o.log_index}`;
    t.add('block_number', key, o.block_number, c.block, o.block_number === c.block);
    t.add('ts', key, o.ts, c.ts, o.ts === c.ts);
    t.add('market_id', key, o.market_id, c.market_id, lc(o.market_id) === lc(c.market_id));
    if (salt !== null) {
      const b = walletHash(o.borrower, salt);
      t.add('borrower', key, b, c.borrower_hash, b === c.borrower_hash);
      const k = walletHash(o.caller, salt);
      t.add('caller', key, k, c.caller_hash, k === c.caller_hash);
    }
    t.add('repaid_assets', key, o.repaid_assets, c.repaid_assets_raw, o.repaid_assets === BigInt(c.repaid_assets_raw));
    t.add('repaid_shares', key, o.repaid_shares, c.repaid_shares_raw, o.repaid_shares === BigInt(c.repaid_shares_raw));
    t.add('seized_assets', key, o.seized_assets, c.seized_assets_raw, o.seized_assets === BigInt(c.seized_assets_raw));
    t.add('bad_debt_assets', key, o.bad_debt_assets, c.bad_debt_assets_raw, o.bad_debt_assets === BigInt(c.bad_debt_assets_raw));
    t.add('bad_debt_shares', key, o.bad_debt_shares, c.bad_debt_shares_raw, o.bad_debt_shares === BigInt(c.bad_debt_shares_raw));
    t.add('collateral_symbol', key, o.collateral_symbol, c.collateral_symbol, o.collateral_symbol === c.collateral_symbol);
    t.add('loan_symbol', key, o.loan_symbol, c.loan_symbol, o.loan_symbol === c.loan_symbol);
    t.add('lltv', key, o.lltv, c.lltv, o.lltv === c.lltv, relDiff(o.lltv, c.lltv) <= FLOAT_FORMAT_REL ? 'float_formatting' : null);
  }
  return { ownerRows: owner.length, ownerByChain: byChain, ownerMainnetBlocks: ownerWin, chainWindow: chainWin, join: counts, fields: t.t, rows: t.rows() };
}

// ------------------------------------------------------------------------------------------------ Chainlink

export interface RoundsCrosscheck {
  ownerRows: number;
  ownerByFeed: Record<string, number>;
  /** owner round_id == phase_id << 64 | agg_round_id on every row. */
  roundIdDecomposes: { rows: number; ok: number };
  /** The owner's feed label names the chain aggregator's description() (OWNER_FEED_TO_CHAIN). */
  feedLabel: { rows: number; ok: number; labels: Record<string, string> };
  aggregators: string[];
  chainWindow: Window | null;
  join: JoinCounts;
  fields: Record<string, CrosscheckFieldTally>;
  rows: CrosscheckRowTally;
  /**
   * The census's seed (prices-1m.json minute 0, build-evidence.ts:264-269) vs the chain's latestRoundData before the
   * window, per feed: equal exactly, or equal once the chain seed is rounded to the decimals the grid column is written
   * with (the most decimals of any cell of that column).
   */
  seeds: { feed: string; census: number | null; chainSeed: number | null; gridDecimals: number | null; equal: boolean; equalAtGridDecimals: boolean }[];
}

export function crossRounds(owner: readonly Oct10RoundRow[], chain: readonly ChainRound[], prices: Oct10Prices | null,
  opts: ChainLoadOptions): RoundsCrosscheck {
  const aggs = [...new Set(owner.map((r) => lc(r.aggregator)))].sort();
  const chainRounds = chain.filter((c) => c.kind === 'round' && aggs.includes(lc(c.aggregator)));
  const byFeed: Record<string, number> = {};
  let decomposes = 0, labelOk = 0;
  const descOf = new Map(chainRounds.map((c) => [lc(c.aggregator), c.feed]));
  const labels: Record<string, string> = {};
  for (const r of owner) {
    byFeed[r.feed] = (byFeed[r.feed] ?? 0) + 1;
    if (r.round_id === ((BigInt(r.phase_id) << 64n) | BigInt(r.agg_round_id))) decomposes++;
    const d = descOf.get(lc(r.aggregator));
    labels[r.feed] = d ?? '(aggregator not in the chain pull)';
    if (d !== undefined && OWNER_FEED_TO_CHAIN[r.feed] === d) labelOk++;
  }
  const ownerWin = blockRange(owner.map((r) => r.block_number));
  const chainWin = windowOf('chainlink_rounds', opts);
  const { pairs, counts } = joinRows(owner, chainRounds, (o) => `${lc(o.aggregator)}:${o.agg_round_id}`,
    (c) => `${lc(c.aggregator)}:${c.round_id}`, (o) => o.block_number, (c) => c.block, chainWin, ownerWin);
  const t = new Tally();
  for (const [o, c] of pairs) {
    const key = `${o.feed}:${o.round_id}`;
    t.add('block_number', key, o.block_number, c.block, o.block_number === c.block);
    t.add('log_index', key, o.log_index, c.log_index, o.log_index === c.log_index);
    t.add('tx_hash', key, o.tx_hash, c.tx_hash, c.tx_hash !== null && lc(o.tx_hash) === lc(c.tx_hash));
    t.add('updated_at_ts (= chain updatedAt)', key, o.updated_at_ts, c.updated_at, o.updated_at_ts === c.updated_at);
    t.add('updated_at_ts (= chain block ts)', key, o.updated_at_ts, c.ts, o.updated_at_ts === c.ts);
    t.add('answer (raw int)', key, o.answer, c.answer_raw, o.answer === BigInt(c.answer_raw));
    t.add('decimals', key, o.decimals, c.decimals, o.decimals === c.decimals);
    t.add('answer_float', key, o.answer_float, c.answer, o.answer_float === c.answer,
      relDiff(o.answer_float, c.answer) <= FLOAT_FORMAT_REL ? 'float_formatting_of_the_same_answer' : null);
  }
  const seeds: RoundsCrosscheck['seeds'] = [];
  if (prices) {
    const col: Record<string, string> = { 'ETH/USD': 'ethOracle', 'BTC/USD': 'btcOracle', 'wstETH/ETH': 'stethEthOracle' };
    for (const feed of Object.keys(byFeed).sort()) {
      const agg = owner.find((r) => r.feed === feed)?.aggregator;
      const s = chain.find((c) => c.kind === 'seed' && agg !== undefined && lc(c.aggregator) === lc(agg));
      const column = prices.columns[col[feed] ?? ''] ?? [];
      const v = column[0];
      const census = typeof v === 'number' ? v : null;
      const dec = column.reduce((m: number, x) => {
        if (typeof x !== 'number') return m;
        const str = String(x);
        return /e/i.test(str) ? m : Math.max(m, str.includes('.') ? str.length - str.indexOf('.') - 1 : 0);
      }, 0);
      const chainSeed = s ? s.answer : null;
      seeds.push({
        feed, census, chainSeed, gridDecimals: column.length ? dec : null, equal: census !== null && chainSeed !== null && census === chainSeed,
        equalAtGridDecimals: census !== null && chainSeed !== null && census === +chainSeed.toFixed(dec),
      });
    }
  }
  return {
    ownerRows: owner.length, ownerByFeed: byFeed, roundIdDecomposes: { rows: owner.length, ok: decomposes },
    feedLabel: { rows: owner.length, ok: labelOk, labels }, aggregators: aggs, chainWindow: chainWin, join: counts, fields: t.t, rows: t.rows(), seeds,
  };
}

// ------------------------------------------------------------------------------------------------ run

export interface Oct10Crosscheck {
  version: number;
  inputs: { owner: ReturnType<typeof oct10InputsSummary>; chain: { table: string; rows: number; sha256: string; blocks: Window | null }[] };
  salt: { source: 'dev' | 'env' | 'none'; walletsCompared: boolean; note: string };
  aave: AaveCrosscheck;
  morpho: MorphoCrosscheck;
  chainlink: RoundsCrosscheck;
  unexplained: number;
  conclusion: string[];
}

export interface CrosscheckOptions {
  oct10?: Oct10LoadOptions;
  chain?: ChainLoadOptions;
  /** prices-1m.json for the seed check (default: the pinned census file; null skips the seed check). */
  prices?: Oct10Prices | null;
  env?: Record<string, string | undefined>;
  write?: boolean;
  outDir?: string;
}

const CHAIN_TABLES = ['aave_liquidations', 'morpho_liquidations', 'chainlink_rounds'] as const;

/** Run the cross-check. No RPC: committed files only. */
export function crosscheckOct10(opts: CrosscheckOptions = {}): Oct10Crosscheck {
  const co = opts.chain ?? {};
  const env = opts.env ?? process.env;
  const src = chainSaltSource('e1', co.root);
  // The chain tables hash wallets with the salt their provenance names; the owner's addresses are hashed the same way.
  const salt = src === 'dev' ? DEV_SALT : src === 'env' ? (env.RCD_SALT && env.RCD_SALT.length > 0 ? env.RCD_SALT : null) : null;
  const prices = opts.prices === undefined ? loadCensus().prices : opts.prices;
  const aave = crossAave(loadOct10Aave(opts.oct10), loadChainTable('e1', 'aave_liquidations', co), salt, co);
  const morpho = crossMorpho(loadOct10Morpho(opts.oct10), loadChainTable('e1', 'morpho_liquidations', co), salt, co);
  const chainlink = crossRounds(loadOct10Rounds(opts.oct10), loadChainTable('e1', 'chainlink_rounds', co), prices, co);
  const prov = chainProvenance('e1', co.root);
  const unexplained = [aave.fields, morpho.fields, chainlink.fields]
    .reduce((s, fs) => s + Object.values(fs).reduce((a, f) => a + f.unexplained, 0), 0) +
    chainlink.seeds.filter((s) => !s.equalAtGridDecimals).length;
  const out: Oct10Crosscheck = {
    version: CROSSCHECK_VERSION,
    inputs: {
      owner: oct10InputsSummary(opts.oct10),
      chain: CHAIN_TABLES.map((t) => {
        const e = prov?.tables[t];
        return { table: `data/chain/e1/${e?.file ?? t}`, rows: e?.rows ?? 0, sha256: e?.sha256 ?? '', blocks: e?.blocks ? { from: e.blocks.from, to: e.blocks.to } : null };
      }),
    },
    salt: {
      source: src, walletsCompared: salt !== null,
      note: salt === null
        ? 'wallet columns not compared: the chain pull salt is not available (RCD_SALT unset for an env-salted pull)'
        : `owner addresses hashed with the chain pull's salt (${src}) and compared with user_hash / liquidator_hash / borrower_hash / caller_hash`,
    },
    aave, morpho, chainlink, unexplained, conclusion: [],
  };
  out.conclusion = concludeCrosscheck(out);
  if (opts.write) writeCrosscheck(out, opts.outDir ?? GATE1_OUT_DIR);
  return out;
}

function fieldLine(fs: Record<string, CrosscheckFieldTally>): string {
  return Object.entries(fs).map(([k, f]) => {
    const ex = Object.entries(f.explained).map(([e, n]) => `${n} ${e}`).join(', ');
    return `${k} ${f.equal}/${f.compared}${ex ? ` (+${ex})` : ''}${f.unexplained ? ` UNEXPLAINED ${f.unexplained}` : ''}`;
  }).join('; ');
}

function rowLine(r: CrosscheckRowTally): string {
  return `Matched rows: ${r.allFieldsEqual}/${r.compared} equal in every field, ${r.differByNamedRule} differ only by a named rule${r.unexplained ? `, ${r.unexplained} UNEXPLAINED` : ''}`;
}

function joinLine(j: JoinCounts): string {
  const r = (x: Record<string, number>) => Object.entries(x).map(([k, n]) => `${n} ${k}`).join(', ') || 'none';
  return `${j.matched} matched, ${j.ownerOnly.count} owner-only (${r(j.ownerOnly.byReason)}${j.ownerOnly.blocks.min !== null ? `; blocks ${j.ownerOnly.blocks.min}…${j.ownerOnly.blocks.max}` : ''}), ${j.chainOnly.count} chain-only (${r(j.chainOnly.byReason)})`;
}

function concludeCrosscheck(x: Oct10Crosscheck): string[] {
  const out: string[] = [];
  const a = x.aave, m = x.morpho, c = x.chainlink;
  out.push(`Aave mainnet LiquidationCalls, key (tx_hash, log_index): owner ${a.join.owner} rows (of ${a.ownerRows}; ${Object.entries(a.ownerByChain).filter(([k]) => k !== OWNER_MAINNET).map(([k, n]) => `${k} ${n}`).join(', ')} have no chain counterpart in the mainnet-only E1 pull) vs chain ${a.join.chain} (blocks ${a.chainWindow?.from}…${a.chainWindow?.to}): ${joinLine(a.join)}.`);
  out.push(`Aave fields on the matched rows: ${fieldLine(a.fields)}. ${rowLine(a.rows)}.`);
  out.push(`The owner's pre_debt_raw / pre_collateral_raw net the same user's EARLIER same-block liquidations out of the N-1 read (debt: the repaid amount on the same debt asset; collateral: the seized amount of the same collateral asset), where the chain pull keeps the N-1 read and records the earlier seizures in prior_same_block_seized_raw; the owner's intra_block_seq counts earlier same-block calls of the user on the same DEBT asset (holds on ${a.intraBlockSeq.ownerPerBlockUserDebtAsset}/${a.intraBlockSeq.ownerRows} owner rows, all chains), the chain's of the user (${a.intraBlockSeq.chainPerBlockUser}/${a.intraBlockSeq.chainRows}). The census reads intra_block_seq = 0 for its Aave-implied prices (build-evidence.ts:437), so meta.anchor depends on the owner's definition.`);
  out.push(`Morpho mainnet Liquidates, key (tx_hash, log_index): owner ${m.join.owner} rows (of ${m.ownerRows}; ${Object.entries(m.ownerByChain).filter(([k]) => k !== OWNER_MAINNET).map(([k, n]) => `${k} ${n}`).join(', ')} not on mainnet) vs chain ${m.join.chain} (the E1 pull's window, blocks ${m.chainWindow?.from}…${m.chainWindow?.to}; the owner's mainnet rows span ${m.ownerMainnetBlocks?.from}…${m.ownerMainnetBlocks?.to}): ${joinLine(m.join)}. Fields: ${fieldLine(m.fields)}. ${rowLine(m.rows)}.`);
  out.push(`Chainlink rounds, key (feed, round_id) = (aggregator, agg_round_id): owner ${c.join.owner} rounds (${Object.entries(c.ownerByFeed).map(([k, n]) => `${k} ${n}`).join(', ')}) vs chain ${c.join.chain} rounds of the same ${c.aggregators.length} aggregators: ${joinLine(c.join)}; round_id = phase_id << 64 | agg_round_id on ${c.roundIdDecomposes.ok}/${c.roundIdDecomposes.rows}; feed labels name the chain description on ${c.feedLabel.ok}/${c.feedLabel.rows} (${Object.entries(c.feedLabel.labels).map(([k, v]) => `${k} = "${v}"`).join(', ')}). Fields: ${fieldLine(c.fields)}. ${rowLine(c.rows)}.`);
  if (c.seeds.length) out.push(`Census seeds (prices-1m.json minute 0, the price in force before the first in-window round) vs the chain's latestRoundData before the window: ${c.seeds.map((s) => `${s.feed} ${s.census} vs ${s.chainSeed} (${s.equal ? 'equal' : s.equalAtGridDecimals ? `equal at the grid's ${s.gridDecimals} decimals` : 'DIFFER'})`).join('; ')}. The census prices a leg from the seed only before its feed's first in-window round (gate1-raw-report.json censusAudits.seedPriced, per census run).`);
  out.push(x.unexplained === 0
    ? `Unexplained differences: 0. Every matched raw integer, user, asset and round is identical; every other difference is a named, row-checked rule. ${x.salt.walletsCompared ? '' : '(Wallets not compared: no salt.)'}`.trim()
    : `Unexplained differences: ${x.unexplained} (listed per field in the JSON).`);
  return out;
}

/** JSON with bigint values written as decimal strings. */
export function crosscheckJson(x: Oct10Crosscheck): string {
  return JSON.stringify(x, (_k, v) => (typeof v === 'bigint' ? v.toString() : v), 1) + '\n';
}

export function writeCrosscheck(x: Oct10Crosscheck, outDir: string = GATE1_OUT_DIR): string {
  mkdirSync(outDir, { recursive: true });
  const p = join(outDir, CROSSCHECK_FILE);
  writeFileSync(p, crosscheckJson(x));
  return p;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const x = crosscheckOct10({ write: true });
  for (const l of x.conclusion) console.log(l);
  console.log(`wrote ${join(GATE1_OUT_DIR, CROSSCHECK_FILE)}`);
}
