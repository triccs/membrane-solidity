// Third-party comparisons for E1 (task: "Compare the count and per-row amounts with membrane-app's census … and report
// matches/mismatches"; "report whether these are enough to rebuild the census's raw inputs"). No network: these functions
// take pulled rows and the pinned third-party files (.cache/, scripts/fetch-sources.sh).
//   census_compare   one row per mainnet census account and per Core account liquidated in the census window that the
//                    census does not hold: event counts and the census's own USD figure (aaveClosedUsd) recomputed from
//                    chain rows with the census's pricing rule (CENSUS_RULES: stables $1, ETH/BTC-like from the Chainlink
//                    round in force by the block/log-index rule, wstETH = ETH × wrap rate; aaveClosedUsd = min(Σ repaid,
//                    the row's debtUsd)), under each candidate round log.
//   kaskad_compare   one row per kaskad oct10-liquidations.json entry joined on (tx, log index).
//   census_feeds     which aggregator's round log reproduces the census's 1-minute oracle columns (prices-1m.json), and
//                    whether Aave's own getAssetPrice at block N−1 equals the round in force there (spec §7.2 known defect:
//                    "the round log matches 0 of 107 Aave per-block prices").

import { readFileSync } from 'node:fs';
import type { ChainRow } from '../../chainStore.ts';
import { cachePath } from '../../util.ts';
import { CENSUS_RULES, THIRD_PARTY } from './config.ts';
import { roundInForce } from './rounds.ts';

export interface CensusRow {
  chain: string; user: string; events: number; block: number; t0Ts: number; debtUsd: number; aaveClosedUsd: number; excluded: boolean;
  collSymbol: string; debtSymbol: string; liqLine: number; healthFactor: number;
}

export function loadCensus(path = cachePath(...THIRD_PARTY.census)): { rows: CensusRow[]; meta: Record<string, unknown> } {
  const e = JSON.parse(readFileSync(path, 'utf8')) as { meta: Record<string, unknown>; cohort: CensusRow[] };
  return { rows: e.cohort, meta: e.meta };
}

export interface PricesFile { startTs: number; stepSeconds: number; count: number; columns: Record<string, (number | null)[]> }

export function loadCensusPrices(path = cachePath(...THIRD_PARTY.prices)): PricesFile {
  return JSON.parse(readFileSync(path, 'utf8')) as PricesFile;
}

export interface KaskadRow { block: number; tx: string; logIndex: number; user: string; collateralAsset: string; debtAsset: string; debtToCover: string; collateralSeized: string; debtUsd: number; collateralUsd: number; liquidator: string }

export function loadKaskad(path = cachePath(...THIRD_PARTY.kaskadLiquidations)): { from: number; to: number; pool: string; liquidations: KaskadRow[] } {
  return JSON.parse(readFileSync(path, 'utf8')) as { from: number; to: number; pool: string; liquidations: KaskadRow[] };
}

/** A pulled Aave liquidation, as the comparisons need it (raw addresses stay in memory; rows carry hashes). */
export interface LiqForCompare {
  block: number; logIndex: number; txHash: string; ts: number; user: string; liquidator: string; collateral: string; debt: string;
  collSymbol: string; debtSymbol: string; debtToCover: number; debtToCoverRaw: bigint; liquidatedCollateralRaw: bigint;
  preColl: number | null; preDebt: number | null; preHf: number | null; intraBlockSeq: number;
  repaidUsdOraclePre: number | null; repaidUsdOraclePost: number | null;
}

/** A round log candidate: sorted rounds of one aggregator and its seed (the round in force at the window open). */
export interface RoundLog { aggregator: string; label: string; rounds: { block: number; logIndex: number; answer: number; ts: number }[]; seed: { block: number; logIndex: number; answer: number; ts: number } | null }

export type CensusLeg = 'stable' | 'eth' | 'btc' | 'wsteth' | null;

export function censusLeg(symbol: string): CensusLeg {
  if ((CENSUS_RULES.stables as readonly string[]).includes(symbol)) return 'stable';
  if ((CENSUS_RULES.wsteth as readonly string[]).includes(symbol)) return 'wsteth';
  if ((CENSUS_RULES.ethLike as readonly string[]).includes(symbol)) return 'eth';
  if ((CENSUS_RULES.btcLike as readonly string[]).includes(symbol)) return 'btc';
  return null;
}

/** The census's USD price of a debt leg at a liquidation (build-evidence.ts legPrices(...).liq): null when unpriced. */
export function censusDebtPrice(symbol: string, block: number, logIndex: number, eth: RoundLog, btc: RoundLog): number | null {
  const leg = censusLeg(symbol);
  if (leg === null) return null;
  if (leg === 'stable') return 1;
  const log = leg === 'btc' ? btc : eth;
  const r = roundInForce(log.rounds, log.seed, block, logIndex);
  if (!r) return null;
  return leg === 'wsteth' ? r.answer * CENSUS_RULES.wstethWrapRate : r.answer;
}

export const CENSUS_COMPARE_COLUMNS = [
  'user_hash', 'in_census', 'census_excluded', 'census_events', 'chain_events', 'chain_events_census_filter', 'events_match',
  'census_block', 'chain_first_block', 'chain_first_kept_block', 'first_block_match', 'census_coll_symbol', 'census_debt_symbol', 'chain_first_coll_symbol', 'chain_first_debt_symbol',
  'census_debt_usd', 'census_aave_closed_usd', 'rebuilt_aave_closed_usd', 'rebuilt_diff_usd', 'usd_match', 'round_log', 'chain_inverted_lt', 'note',
] as const;

/** Tolerance on aaveClosedUsd: the census rounds dollars to cents (spec §8.2 tier committed: ±0.005 USD) plus float noise. */
export const CENSUS_USD_TOLERANCE = 0.005 + 1e-6;

export interface CensusCompareResult { rows: ChainRow[]; summary: Record<string, unknown> }

/**
 * Per-account comparison over the census window. `logs` maps a label to the ETH and BTC round logs used for the census
 * pricing rule; the row keeps the label that reproduces the most accounts (a tie keeps the first label).
 */
export function compareCensus(o: { census: readonly CensusRow[]; liqs: readonly LiqForCompare[]; logs: readonly { label: string; eth: RoundLog; btc: RoundLog }[]; hash: (a: string) => string }): CensusCompareResult {
  if (o.logs.length === 0) throw new Error('census compare: no ETH/BTC round log to price the census rule with');
  const mainnet = o.census.filter((r) => r.chain === 'mainnet');
  const byUser = new Map<string, LiqForCompare[]>();
  for (const l of o.liqs) byUser.set(l.user, [...(byUser.get(l.user) ?? []), l]);
  for (const evs of byUser.values()) evs.sort((a, b) => a.ts - b.ts || a.intraBlockSeq - b.intraBlockSeq || a.logIndex - b.logIndex);
  const censusUsers = new Map(mainnet.map((r) => [r.user.toLowerCase(), r]));
  // events the census keeps: coll > 0, debt > 0, hf > 0 at N−1 and a priced debt leg (build-evidence.ts:442-451)
  const kept = (l: LiqForCompare, lg: { eth: RoundLog; btc: RoundLog }) => (l.preColl ?? 0) > 0 && (l.preDebt ?? 0) > 0 && (l.preHf ?? 0) > 0 && censusDebtPrice(l.debtSymbol, l.block, l.logIndex, lg.eth, lg.btc) !== null;
  const perLabel = o.logs.map((lg) => {
    let matched = 0;
    const rebuilt = new Map<string, { sum: number; closed: number | null; n: number; firstKept: number | null; unpriced: string[]; zeroState: number }>();
    for (const [u, evs] of byUser) {
      const k = evs.filter((l) => kept(l, lg));
      const sum = k.reduce((s, l) => s + l.debtToCover * censusDebtPrice(l.debtSymbol, l.block, l.logIndex, lg.eth, lg.btc)!, 0);
      const c = censusUsers.get(u);
      const closed = c ? Math.min(sum, c.debtUsd) : null;
      if (c && closed !== null && Math.abs(closed - c.aaveClosedUsd) <= CENSUS_USD_TOLERANCE) matched++;
      const unpriced = [...new Set(evs.filter((l) => censusDebtPrice(l.debtSymbol, l.block, l.logIndex, lg.eth, lg.btc) === null).map((l) => l.debtSymbol))].sort();
      const zeroState = evs.filter((l) => !((l.preColl ?? 0) > 0 && (l.preDebt ?? 0) > 0 && (l.preHf ?? 0) > 0)).length;
      rebuilt.set(u, { sum, closed, n: k.length, firstKept: k[0]?.block ?? null, unpriced, zeroState });
    }
    return { label: lg.label, matched, rebuilt };
  });
  const best = perLabel.reduce((a, b) => (b.matched > a.matched ? b : a));
  const rows: ChainRow[] = [];
  const users = [...new Set([...censusUsers.keys(), ...byUser.keys()])].sort();
  let eventsMatch = 0; let usdMatch = 0; let firstBlockMatch = 0; let notOnChain = 0; let notInCensus = 0;
  for (const u of users) {
    const c = censusUsers.get(u) ?? null;
    const evs = byUser.get(u) ?? [];
    const rb = best.rebuilt.get(u) ?? null;
    const first = evs[0] ?? null;
    const lt = first && first.preColl && first.preColl > 0 && first.preHf !== null && first.preDebt !== null ? (first.preHf * first.preDebt) / first.preColl : null;
    const eMatch = c ? rb !== null && rb.n === c.events : null;
    const uMatch = c && rb && rb.closed !== null ? Math.abs(rb.closed - c.aaveClosedUsd) <= CENSUS_USD_TOLERANCE : c ? false : null;
    const fbMatch = c && rb && rb.firstKept !== null ? rb.firstKept === c.block : c ? false : null;
    if (eMatch) eventsMatch++;
    if (uMatch) usdMatch++;
    if (fbMatch) firstBlockMatch++;
    if (c && !first) notOnChain++;
    if (!c) notInCensus++;
    let note: string | null = null;
    if (!c) {
      if (rb && rb.n === 0 && rb.unpriced.length && rb.zeroState === 0) note = `not in census: every event's debt leg is unpriced by the census rule (${rb.unpriced.join(', ')}; build-evidence.ts:446-451 drops it)`;
      else if (rb && rb.n === 0 && rb.zeroState > 0) note = `not in census: ${rb.zeroState} event(s) with zero collateral, debt or health factor at N−1${rb.unpriced.length ? `, the rest unpriced (${rb.unpriced.join(', ')})` : ''} (build-evidence.ts:442)`;
      else if (lt !== null && (lt < 0.3 || lt > 0.95)) note = `not in census: inverted LT ${lt.toFixed(4)} outside [0.3, 0.95] (build-evidence.ts:566)`;
      else note = 'not in census: reason not reproduced';
    }
    else if (!first) note = 'census account has no Core LiquidationCall in the census window';
    else if (eMatch === false) note = `event count: census ${c.events}, chain ${evs.length}, after the census filters ${rb?.n}`;
    else if (uMatch === false) note = `USD: rebuilt ${rb?.closed?.toFixed(2)} vs census ${c.aaveClosedUsd.toFixed(2)}`;
    rows.push({
      user_hash: o.hash(u), in_census: c !== null, census_excluded: c ? c.excluded : null, census_events: c ? c.events : null, chain_events: evs.length,
      chain_events_census_filter: rb ? rb.n : 0, events_match: eMatch, census_block: c ? c.block : null, chain_first_block: first ? first.block : null,
      chain_first_kept_block: rb?.firstKept ?? null,
      first_block_match: fbMatch, census_coll_symbol: c ? c.collSymbol : null, census_debt_symbol: c ? c.debtSymbol : null,
      chain_first_coll_symbol: first ? first.collSymbol : null, chain_first_debt_symbol: first ? first.debtSymbol : null,
      census_debt_usd: c ? c.debtUsd : null, census_aave_closed_usd: c ? c.aaveClosedUsd : null, rebuilt_aave_closed_usd: rb?.closed ?? null,
      rebuilt_diff_usd: c && rb && rb.closed !== null ? rb.closed - c.aaveClosedUsd : null, usd_match: uMatch, round_log: best.label,
      chain_inverted_lt: lt, note,
    });
  }
  return {
    rows,
    summary: {
      census_mainnet_rows: mainnet.length, chain_accounts: byUser.size, chain_events: o.liqs.length, events_match: eventsMatch, usd_match: usdMatch,
      first_block_match: firstBlockMatch, census_rows_not_on_chain: notOnChain, chain_accounts_not_in_census: notInCensus,
      round_log_used: best.label, usd_match_by_round_log: Object.fromEntries(perLabel.map((p) => [p.label, p.matched])),
      chain_events_dropped_by_census_rule: o.liqs.length - [...best.rebuilt.values()].reduce((a, r) => a + r.n, 0),
      not_in_census_reasons: rows.filter((r) => r.in_census === false).reduce<Record<string, number>>((acc, r) => { const k = String(r.note).replace(/\(.*$/, '').trim(); acc[k] = (acc[k] ?? 0) + 1; return acc; }, {}),
      census_events_total: mainnet.reduce((s, r) => s + r.events, 0),
    },
  };
}

export const KASKAD_COMPARE_COLUMNS = [
  'tx_hash', 'log_index', 'block', 'found', 'user_equal', 'liquidator_equal', 'assets_equal', 'debt_to_cover_equal', 'collateral_seized_equal',
  'kaskad_debt_usd', 'chain_repaid_usd_oracle_pre', 'chain_repaid_usd_oracle_post', 'rel_diff_pre', 'rel_diff_post', 'usd_within_cent_post',
] as const;

/** kaskad prints USD to cents: a value reproduces when |chain − kaskad| ≤ half a cent (plus float noise). */
export const KASKAD_CENT = 0.005 + 1e-6;

const x0 = (r: ChainRow) => r.kaskad_debt_usd as number;

export function compareKaskad(k: readonly KaskadRow[], liqs: readonly LiqForCompare[]): { rows: ChainRow[]; summary: Record<string, unknown> } {
  const at = new Map(liqs.map((l) => [`${l.txHash}:${l.logIndex}`, l]));
  const rows: ChainRow[] = k.map((x) => {
    const l = at.get(`${x.tx.toLowerCase()}:${x.logIndex}`) ?? null;
    const rel = (v: number | null) => (v === null || x.debtUsd === 0 ? null : v / x.debtUsd - 1);
    return {
      tx_hash: x.tx.toLowerCase(), log_index: x.logIndex, block: x.block, found: l !== null,
      user_equal: l ? l.user === x.user.toLowerCase() : null, liquidator_equal: l ? l.liquidator === x.liquidator.toLowerCase() : null,
      assets_equal: l ? l.collateral === x.collateralAsset.toLowerCase() && l.debt === x.debtAsset.toLowerCase() : null,
      debt_to_cover_equal: l ? l.debtToCoverRaw === BigInt(x.debtToCover) : null, collateral_seized_equal: l ? l.liquidatedCollateralRaw === BigInt(x.collateralSeized) : null,
      kaskad_debt_usd: x.debtUsd, chain_repaid_usd_oracle_pre: l?.repaidUsdOraclePre ?? null, chain_repaid_usd_oracle_post: l?.repaidUsdOraclePost ?? null,
      rel_diff_pre: rel(l?.repaidUsdOraclePre ?? null), rel_diff_post: rel(l?.repaidUsdOraclePost ?? null),
      usd_within_cent_post: l && l.repaidUsdOraclePost !== null ? Math.abs(l.repaidUsdOraclePost - x.debtUsd) <= KASKAD_CENT : null,
    };
  });
  const n = (f: (r: ChainRow) => boolean) => rows.filter(f).length;
  const absMax = (key: string) => Math.max(0, ...rows.map((r) => Math.abs((r[key] as number | null) ?? 0)));
  const keys = new Set(k.map((x) => `${x.tx.toLowerCase()}:${x.logIndex}`));
  return {
    rows,
    summary: {
      kaskad_rows: k.length, found: n((r) => r.found === true), all_fields_equal: n((r) => r.found === true && r.user_equal === true && r.liquidator_equal === true && r.assets_equal === true && r.debt_to_cover_equal === true && r.collateral_seized_equal === true),
      chain_rows_not_in_kaskad: liqs.filter((l) => !keys.has(`${l.txHash}:${l.logIndex}`)).length,
      usd_within_cent_post: n((r) => r.usd_within_cent_post === true), usd_within_cent_pre: n((r) => r.chain_repaid_usd_oracle_pre !== null && Math.abs((r.chain_repaid_usd_oracle_pre as number) - x0(r)) <= KASKAD_CENT),
      usd_max_abs_rel_diff_pre: absMax('rel_diff_pre'), usd_max_abs_rel_diff_post: absMax('rel_diff_post'),
      kaskad_debt_usd_total: k.reduce((s, x) => s + x.debtUsd, 0),
    },
  };
}

export const CENSUS_FEED_COLUMNS = ['check', 'series', 'candidate', 'label', 'points', 'equal', 'max_abs_diff', 'tolerance', 'verdict'] as const;

/** Minute-start-in-force answer of a round log at each minute of the census grid (prices-1m.json meta.oracleSemantics). */
export function minuteSeries(log: RoundLog, startTs: number, step: number, count: number): (number | null)[] {
  const all = [...(log.seed ? [log.seed] : []), ...log.rounds].sort((a, b) => a.ts - b.ts || a.block - b.block || a.logIndex - b.logIndex);
  const out: (number | null)[] = [];
  let k = 0;
  let cur: number | null = null;
  for (let i = 0; i < count; i++) {
    const t = startTs + step * i;
    while (k < all.length && all[k]!.ts <= t) { cur = all[k]!.answer; k++; }
    out.push(cur);
  }
  return out;
}

/** How many minutes of a census column a candidate round log reproduces within `tol` (the file prints 2 dp for USD feeds). */
export function compareSeries(census: readonly (number | null)[], mine: readonly (number | null)[], tol: number): { points: number; equal: number; maxAbsDiff: number } {
  let points = 0; let equal = 0; let maxAbsDiff = 0;
  for (let i = 0; i < census.length; i++) {
    const a = census[i];
    const b = mine[i];
    if (a === null || a === undefined || b === null || b === undefined) continue;
    points++;
    const d = Math.abs(a - b);
    if (d <= tol) equal++;
    if (d > maxAbsDiff) maxAbsDiff = d;
  }
  return { points, equal, maxAbsDiff };
}
