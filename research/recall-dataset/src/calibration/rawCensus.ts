// mechanism = census_compat at tier = raw (spec §8.2 'Validation gate 1', §7.1 gate 1 rows, OQ-14): the census's
// input stage PORTED onto the typed loaders of the owner's raw pull (src/sources/oct10.ts), feeding the same
// census_compat walk as the committed tier (censusCompat.ts buildCensusInput + the vendored cureWalk).
//
// This is an independent re-implementation of membrane-app scripts/build-evidence.ts @ 28c674d (lines cited below),
// NOT the vendored copy (vendor/buildEvidence.ts): gate 1 at tier = raw compares this port with that copy's unrounded
// re-run (1e-9 relative) and with the published evidence.json (the spec's literal ±0.005 USD). Where the census code
// and its documented rule could part, the port implements the DOCUMENTED rule and the difference is named:
//   - round in force: the census walks the round log sorted by (ts, block, log) and stops at the first round that
//     neither leg can see (build-evidence.ts:302-316, 887-905). The port takes the last qualifying round by the
//     documented key (block, log_index on mainnet; updated_at_ts off mainnet) with no early stop, so a sort order that
//     broke the stop's assumption would show up as a census_bug row (gate1Raw.ts), not be copied;
//   - CSV fields: the census splits each line on ',' with no quoting (build-evidence.ts:338-343, 233-247); the port
//     reads the RFC 4180 parse (sources/oct10.ts). gate1Raw.ts audits that both give the same fields on every line.
// Everything else follows the census rule for rule; each function cites the lines it ports.

import type { Oct10AaveRow, Oct10RoundRow } from '../sources/oct10.ts';
import type { EvidenceCure, EvidenceRow, Oct10Prices } from './censusData.ts';
import {
  CENSUS_BAND,
  CENSUS_DEBT_MIN_USD,
  CENSUS_GAP,
  CENSUS_LT_MAX,
  CENSUS_LT_MIN,
  CENSUS_STABLES,
  CENSUS_WSTETH,
  CENSUS_ETH_LIKE,
  CENSUS_BTC_LIKE,
  buildCensusInput,
  censusCompatRun,
  censusCureDiagnostic,
  censusPriceClass,
} from './censusCompat.ts';
import type { CensusCompatResult, CensusInputFields, CensusInputOptions, CensusRowInput, PriceClass } from './censusCompat.ts';
import type { CureWalkInput } from './vendor/curePath.ts';
import { cureWalk } from './vendor/curePath.ts';
import { membraneRepayValue } from './vendor/membrane.ts';

// ------------------------------------------------------------------------------------------------ constants

/** The rounds-file column the census prices from (build-evidence.ts:244 `ans: rh.indexOf('answer_float')`). */
export const CENSUS_ROUND_PRICE_COLUMN = 'answer_float' as const;
/** Aave-implied price agreement: two users within this relative distance (build-evidence.ts:502). */
export const CENSUS_IMPLIED_AGREE_REL = 1e-6;
/** Distinct users that must agree before an implied price is kept (build-evidence.ts:497, 506). */
export const CENSUS_IMPLIED_MIN_USERS = 2;
/** meta.anchor.exactMatchToAnyRound: a round equals a recovered price within this relative distance (:947). */
export const CENSUS_EXACT_MATCH_REL = 1e-6;
/** wstETH market-feed movers: accounts whose closed USD moves by more than this (build-evidence.ts:1002). */
export const CENSUS_MOVER_USD = 1_000_000;
/** cureModel.bandSensitivity bands (build-evidence.ts:1498). */
export const CENSUS_SWEEP_BANDS: readonly number[] = [0.02, 0.04, 0.08];
/** meta.cureModel.cureCreditShareWithin* windows, minutes (build-evidence.ts:1769-1771). */
export const CENSUS_CREDIT_WINDOWS: readonly (readonly [string, number])[] = [['2min', 2], ['1h', 60], ['8h', 480]];
/** counterCreditAccounts margin, USD (build-evidence.ts:1155). Also the floor sweep's 'changed' margin (:1516, :1526). */
export const CENSUS_CENT_MARGIN_USD = 0.01;
/** The mainnet chain label in both CSVs; every other chain is priced on the timestamp proxy (build-evidence.ts:218-224). */
export const CENSUS_MAINNET = 'mainnet';
/** meta.anchor block rules (build-evidence.ts:1601-1606). */
export const CENSUS_ANCHOR_RULES = [['N-2', 'N-2'], ['N-1', 'N-1'], ['N', 'N'], ['N-logIndexFilter', 'N-logfilter']] as const;

/** r2 / r4 / r5 / r6 / r8 exactly as the census writes them (`+x.toFixed(k)`). */
export const fixed = (x: number, k: number): number => +x.toFixed(k);

// ------------------------------------------------------------------------------------------------ pricing

export type CensusFeed = 'ETH/USD' | 'BTC/USD' | 'wstETH/ETH';
export const CENSUS_FEEDS: readonly CensusFeed[] = ['ETH/USD', 'BTC/USD', 'wstETH/ETH'];
export type CensusLeg = CensusFeed | 'WSTETH' | 'STABLE' | null;

/** build-evidence.ts:273-282. */
export function censusFeedFor(sym: string): CensusLeg {
  if (CENSUS_STABLES.has(sym)) return 'STABLE';
  if (CENSUS_WSTETH.has(sym)) return 'WSTETH';
  if (CENSUS_ETH_LIKE.has(sym)) return 'ETH/USD';
  if (CENSUS_BTC_LIKE.has(sym)) return 'BTC/USD';
  return null;
}

export interface CensusRound { ts: number; block: number; log: number; p: number }

export interface CensusRoundLog {
  /** Rounds per feed, in the census's order (ts, block, log; build-evidence.ts:255-257). */
  byFeed: Map<CensusFeed, CensusRound[]>;
  /** Price in force before the first in-window round: the grid's minute-0 cell (build-evidence.ts:264-269). */
  seed: Record<CensusFeed, number>;
  /** prices-1m.json meta.wstethWrapRate (build-evidence.ts:149-154). */
  wrapRate: number;
  /** True when every feed's (ts, block, log) order is also its (block, log) order: the census's early stop is exact. */
  sortAgreesWithBlockOrder: boolean;
}

/** Build the round log from the typed rows (build-evidence.ts:226-269). Rows with another feed name are skipped. */
export function censusRoundLog(rounds: readonly Oct10RoundRow[], prices: Oct10Prices): CensusRoundLog {
  const byFeed = new Map<CensusFeed, CensusRound[]>();
  for (const r of rounds) {
    const feed = r.feed as CensusFeed;
    if (!CENSUS_FEEDS.includes(feed)) continue;
    const a = byFeed.get(feed) ?? [];
    a.push({ ts: r.updated_at_ts, block: r.block_number, log: r.log_index, p: r[CENSUS_ROUND_PRICE_COLUMN] });
    byFeed.set(feed, a);
  }
  let agrees = true;
  for (const a of byFeed.values()) {
    a.sort((x, y) => x.ts - y.ts || x.block - y.block || x.log - y.log);
    for (let i = 1; i < a.length; i++) {
      const p = a[i - 1]!, c = a[i]!;
      if (c.block < p.block || (c.block === p.block && c.log < p.log)) agrees = false;
    }
  }
  const col = (name: string): number => {
    const c = prices.columns[name];
    const v = Array.isArray(c) ? c[0] : undefined;
    if (typeof v !== 'number' || !Number.isFinite(v)) throw new Error(`rawCensus: prices-1m.json ${name}[0] is not a number`);
    return v;
  };
  const wrapRate = prices.meta.wstethWrapRate;
  if (!(typeof wrapRate === 'number' && wrapRate > 1)) throw new Error('rawCensus: prices-1m.json meta.wstethWrapRate missing');
  return {
    byFeed,
    seed: { 'ETH/USD': col('ethOracle'), 'BTC/USD': col('btcOracle'), 'wstETH/ETH': col('stethEthOracle') },
    wrapRate,
    sortAgreesWithBlockOrder: agrees,
  };
}

/**
 * Which rounds a reader at (chain, block, ts, log) can see. 'state' / 'liq' are the rebase pair
 * (build-evidence.ts:302-316: state = block <= N-1, liq = block < N or (block = N and log < the event's); off mainnet
 * ts < event ts and ts <= event ts); the rest are the meta.anchor block rules (build-evidence.ts:887-905).
 */
export type RoundRule = 'state' | 'liq' | 'N-2' | 'N-1' | 'N' | 'N-logfilter';

function sees(rule: RoundRule, r: CensusRound, chain: string, block: number, ts: number, log: number): boolean {
  if (chain !== CENSUS_MAINNET) {
    // build-evidence.ts:307-309 (state / liq) and :891-894 (anchor rules: only 'N' reads ts <= event ts).
    return rule === 'liq' || rule === 'N' ? r.ts <= ts : r.ts < ts;
  }
  switch (rule) {
    case 'state':
    case 'N-1': return r.block <= block - 1;
    case 'N-2': return r.block <= block - 2;
    case 'N': return r.block <= block;
    case 'liq':
    case 'N-logfilter': return r.block < block || (r.block === block && r.log < log);
  }
}

/** Documented-key order: (block, log) on mainnet, (ts, block, log) elsewhere. */
function later(a: CensusRound, b: CensusRound, chain: string): boolean {
  if (chain === CENSUS_MAINNET) return a.block > b.block || (a.block === b.block && a.log > b.log);
  return a.ts > b.ts || (a.ts === b.ts && (a.block > b.block || (a.block === b.block && a.log > b.log)));
}

/** The round a reader sees under `rule`: the LAST qualifying round by the documented key, or null when none qualifies. */
export function roundSeen(log: CensusRoundLog, feed: CensusFeed, rule: RoundRule, chain: string, block: number,
  ts: number, logIndex: number): CensusRound | null {
  let best: CensusRound | null = null;
  for (const r of log.byFeed.get(feed) ?? []) {
    if (!sees(rule, r, chain, block, ts, logIndex)) continue;
    if (best === null || later(r, best, chain)) best = r;
  }
  return best;
}

/** The price in force under `rule`: the round roundSeen picks, else the seed (build-evidence.ts:304-305). No early stop. */
export function roundInForce(log: CensusRoundLog, feed: CensusFeed, rule: RoundRule, chain: string, block: number,
  ts: number, logIndex: number): number {
  const r = roundSeen(log, feed, rule, chain, block, ts, logIndex);
  return r === null ? log.seed[feed] : r.p;
}

/** The feeds a symbol's leg reads (wstETH: ETH/USD, plus STETH/ETH in the market mode); none for stables / unpriced. */
export function legFeeds(sym: string, wsteth: WstethMode): CensusFeed[] {
  const f = censusFeedFor(sym);
  if (f === null || f === 'STABLE') return [];
  if (f === 'WSTETH') return wsteth === 'wrap' ? ['ETH/USD'] : ['ETH/USD', 'wstETH/ETH'];
  return [f];
}

export type WstethMode = 'wrap' | 'market';

/** Both legs of one event (build-evidence.ts:318-333): stables pinned at 1, unpriceable symbols null. */
export function censusLegPrices(log: CensusRoundLog, sym: string, chain: string, block: number, ts: number,
  logIndex: number, wsteth: WstethMode): { state: number; liq: number } | null {
  const f = censusFeedFor(sym);
  if (f === 'STABLE') return { state: 1, liq: 1 };
  if (f === null) return null;
  const pair = (feed: CensusFeed) => ({
    state: roundInForce(log, feed, 'state', chain, block, ts, logIndex),
    liq: roundInForce(log, feed, 'liq', chain, block, ts, logIndex),
  });
  if (f === 'WSTETH') {
    const e = pair('ETH/USD');
    if (wsteth === 'wrap') return { state: e.state * log.wrapRate, liq: e.liq * log.wrapRate };
    const w = pair('wstETH/ETH');
    return { state: e.state * w.state, liq: e.liq * w.liq };
  }
  return pair(f);
}

// ------------------------------------------------------------------------------------------------ events

export interface CensusEvent {
  ts: number; block: number; seq: number; log: number; chain: string; coll: number; debt: number; hf: number;
  csym: string; dsym: string; casset: string; dasset: string; repaidUsd: number;
}

export interface AaveImpliedPrice {
  sym: string; chain: string; block: number; ts: number; minLog: number;
  /** Mean of the agreeing users' implied prices. */
  p: number;
  users: number;
}

export interface ParsedCensusEvents {
  /** `${chain}:${user}` → events, in first-appearance order (the census's Map order). */
  accounts: Map<string, CensusEvent[]>;
  /** `${chain}|${block}|${asset}` → Aave's own price at N-1 where >= 2 users agree (build-evidence.ts:492-512). */
  implied: Map<string, AaveImpliedPrice>;
  /** Largest single Aave repay per collateral symbol, USD (build-evidence.ts:404, 463-466). */
  maxRepayByCollSymbol: Map<string, number>;
  /** Events whose debt symbol has no series (meta.unpricedEventsDropped). */
  unpricedDebtEvents: number;
  /** CSV data rows (meta.sourceEvents). */
  sourceEvents: number;
}

/** The census's parse loop (build-evidence.ts:425-512), on typed rows in file order. */
export function parseCensusEvents(rows: readonly Oct10AaveRow[], log: CensusRoundLog): ParsedCensusEvents {
  interface Group { sym: string; chain: string; block: number; ts: number; minLog: number; byUser: Map<string, number> }
  const candidates = new Map<string, Group>();
  const maxRepay = new Map<string, number>();
  const accounts = new Map<string, CensusEvent[]>();
  let unpriced = 0;
  for (const f of rows) {
    const { ts, chain } = f;
    const block = f.block_number;
    const coll = f.total_collateral_base_usd;
    const debt = f.total_debt_base_usd;
    const hf = f.health_factor;
    // build-evidence.ts:437-452: Aave's implied price candidates, seq 0 and a good position read only.
    if (f.intra_block_seq === 0 && f.position_read_ok) {
      const lg = f.log_index;
      const grab = (asset: string, sym: string, tag: string, v: number): void => {
        const k = `${chain}|${block}|${asset}`;
        let g = candidates.get(k);
        if (!g) {
          g = { sym, chain, block, ts, minLog: lg, byUser: new Map() };
          candidates.set(k, g);
        }
        if (lg < g.minLog) g.minLog = lg;
        g.byUser.set(tag, v);
      };
      const preC = f.pre_collateral_normalized;
      if (coll > 0 && preC > 0) grab(f.collateral_asset, f.collateral_symbol, f.user, coll / preC);
      const preD = f.pre_debt_normalized;
      if (debt > 0 && preD > 0) grab(f.debt_asset, f.debt_symbol, `debt:${f.user}`, debt / preD);
    }
    if (!(coll > 0 && debt > 0 && hf > 0)) continue; // :454
    const dp = censusLegPrices(log, f.debt_symbol, chain, block, ts, f.log_index, 'wrap');
    if (dp === null) { unpriced++; continue; } // :458-462
    const repaidUsd = f.debt_to_cover_normalized * dp.liq; // :463
    if (repaidUsd > (maxRepay.get(f.collateral_symbol) ?? 0)) maxRepay.set(f.collateral_symbol, repaidUsd); // :464-466
    const key = `${chain}:${f.user}`;
    const evs = accounts.get(key) ?? [];
    if (!accounts.has(key)) accounts.set(key, evs);
    evs.push({
      ts, block, seq: f.intra_block_seq, log: f.log_index, chain, coll, debt, hf, csym: f.collateral_symbol,
      dsym: f.debt_symbol, casset: f.collateral_asset, dasset: f.debt_asset, repaidUsd,
    });
  }
  // build-evidence.ts:492-512: keep groups where >= 2 users agree to 1e-6; the price is the mean of the largest cluster.
  const implied = new Map<string, AaveImpliedPrice>();
  for (const [k, g] of candidates) {
    const vals = [...g.byUser.values()].filter((v) => Number.isFinite(v) && v > 0).sort((a, b) => a - b);
    if (vals.length < CENSUS_IMPLIED_MIN_USERS) continue;
    let best: number[] = [];
    for (let i = 0; i < vals.length; i++) {
      const c = [vals[i]!];
      for (let j = i + 1; j < vals.length; j++) if (Math.abs(vals[j]! / vals[i]! - 1) < CENSUS_IMPLIED_AGREE_REL) c.push(vals[j]!);
      if (c.length > best.length) best = c;
    }
    if (best.length < CENSUS_IMPLIED_MIN_USERS) continue;
    implied.set(k, {
      sym: g.sym, chain: g.chain, block: g.block, ts: g.ts, minLog: g.minLog,
      p: best.reduce((a, b) => a + b, 0) / best.length, users: best.length,
    });
  }
  return { accounts, implied, maxRepayByCollSymbol: maxRepay, unpricedDebtEvents: unpriced, sourceEvents: rows.length };
}

// ------------------------------------------------------------------------------------------------ rows

/** One census account rebuilt from the raw pull, before the walk: the fields buildCensusInput reads, unrounded. */
export interface RawCensusInputRow extends CensusInputFields {
  key: string;
  events: number;
  block: number;
  logIndex: number;
  /** The first LiquidationCall's own timestamp (t0Ts is its grid minute). */
  eventTs: number;
  aaveImpliedCollUsers: number | null;
  /** Aave's implied debt price at N-1 (the aaveImplied anchor's debt level), not published by the census. */
  aaveImpliedDebt: number | null;
  anchorResidual: number | null;
  /** Σ Aave repaid USD over the account's episode, uncapped (each event: debt_to_cover x p_liq of the debt leg). */
  aaveRepaidUsd: number;
  /** That sum capped at this row's debtUsd (build-evidence.ts:619-622). */
  aaveClosedUsd: number;
  ltv0Snapshot: number;
  /** The census's own excluded test on these values (build-evidence.ts:615-617): ltv0 <= line. */
  excludedByRule: boolean;
}

export interface RawCensusMode {
  /** build-evidence.ts:524 (default true): false = the alignment corner, p_liq := p_state. */
  countBlockNRound?: boolean;
  /** build-evidence.ts:531 (default 'wrap'). */
  wsteth?: WstethMode;
  /** build-evidence.ts:538 (default 'chainlink'). */
  anchor?: 'chainlink' | 'aaveImplied';
}

/** The census's per-account input stage (build-evidence.ts:567-622), every account that passes the line filter. */
export function rawCensusInputRows(parsed: ParsedCensusEvents, log: CensusRoundLog, prices: Oct10Prices,
  mode: RawCensusMode = {}): RawCensusInputRow[] {
  const countN = mode.countBlockNRound ?? true;
  const wsteth = mode.wsteth ?? 'wrap';
  const anchor = mode.anchor ?? 'chainlink';
  const np = prices.columns.ethOracle.length;
  const out: RawCensusInputRow[] = [];
  for (const [key, evs] of parsed.accounts) {
    // :568 — stable on ties, so equal (ts, seq) keep file order (Array.prototype.sort is stable).
    const sorted = [...evs].sort((a, b) => a.ts - b.ts || a.seq - b.seq);
    const f = sorted[0]!;
    const lt = (f.hf * f.debt) / f.coll; // :570
    if (!(lt >= CENSUS_LT_MIN && lt <= CENSUS_LT_MAX)) continue; // :571
    const i0 = Math.max(0, Math.min(np - 1, Math.floor((f.ts - prices.startTs) / prices.stepSeconds))); // :171, :573
    const cp = censusLegPrices(log, f.csym, f.chain, f.block, f.ts, f.log, wsteth);
    const dp = censusLegPrices(log, f.dsym, f.chain, f.block, f.ts, f.log, wsteth);
    if (dp === null) throw new Error(`rawCensus: ${key} debt leg ${f.dsym} unpriced after the parse filter`);
    let pStateC: number | null = cp ? cp.state : null;
    let pLiqC: number | null = cp ? (countN ? cp.liq : cp.state) : null;
    let pStateD = dp.state;
    let pLiqD = countN ? dp.liq : dp.state;
    const impliedC = parsed.implied.get(`${f.chain}|${f.block}|${f.casset}`) ?? null; // :590
    const impliedD = parsed.implied.get(`${f.chain}|${f.block}|${f.dasset}`) ?? null; // :591
    const anchorResidual = impliedC && pStateC && pStateC > 0 ? impliedC.p / (cp ? cp.state : pStateC) - 1 : null; // :593-594
    if (anchor === 'aaveImplied') { // :596-608
      if (impliedC && cp && cp.state > 0) {
        const move = countN ? cp.liq / cp.state : 1;
        pStateC = impliedC.p;
        pLiqC = impliedC.p * move;
      }
      if (impliedD && dp.state > 0 && !CENSUS_STABLES.has(f.dsym)) {
        const move = countN ? dp.liq / dp.state : 1;
        pStateD = impliedD.p;
        pLiqD = impliedD.p * move;
      }
    }
    const rebaseColl = pStateC && pLiqC && pStateC > 0 ? pLiqC / pStateC : 1; // :610
    const rebaseDebt = !CENSUS_STABLES.has(f.dsym) && pStateD > 0 ? pLiqD / pStateD : 1; // :611
    const collateralUsd = f.coll * rebaseColl; // :612
    const debtUsd = f.debt * rebaseDebt; // :613
    const aaveRepaidUsd = sorted.reduce((s, e) => s + e.repaidUsd, 0);
    const aaveClosedUsd = Math.min(aaveRepaidUsd, debtUsd); // :619-622
    const sep = key.indexOf(':');
    out.push({
      key, chain: key.slice(0, sep), user: key.slice(sep + 1), events: sorted.length, t0Index: i0,
      t0Ts: prices.startTs + i0 * prices.stepSeconds, block: f.block, logIndex: f.log, eventTs: f.ts,
      collSymbol: f.csym, debtSymbol: f.dsym,
      pStateColl: pStateC, pLiqColl: pLiqC, pStateDebt: pStateD, pLiqDebt: pLiqD,
      aaveImpliedColl: impliedC ? impliedC.p : null, aaveImpliedCollUsers: impliedC ? impliedC.users : null,
      aaveImpliedDebt: impliedD ? impliedD.p : null, anchorResidual,
      collateralUsd, debtUsd, snapshotCollateralUsd: f.coll, snapshotDebtUsd: f.debt, rebaseColl, rebaseDebt,
      healthFactor: f.hf, liqLine: lt, ltv0Snapshot: f.debt / f.coll, aaveRepaidUsd, aaveClosedUsd,
      excludedByRule: debtUsd / collateralUsd <= lt,
    });
  }
  return out;
}

/** One census_compat row at tier = raw: an evidence.json-shaped row, every number unrounded, outputs from the walk. */
export type RawCensusRow = EvidenceRow & {
  logIndex: number;
  eventTs: number;
  aaveImpliedDebt: number | null;
};

/** The prices view a wstETH mode walks on: 'market' swaps the wstETH column for ETH/USD x STETH/ETH (build-evidence.ts:156-157). */
export function pricesForWsteth(prices: Oct10Prices, wsteth: WstethMode): Oct10Prices {
  if (wsteth === 'wrap') return prices;
  const eth = prices.columns.ethOracle as number[];
  const st = prices.columns.stethEthOracle as number[] | undefined;
  if (!Array.isArray(st)) throw new Error('rawCensus: prices-1m.json has no stethEthOracle column');
  return { ...prices, columns: { ...prices.columns, wstethOracle: eth.map((e, i) => e * st[i]!) } };
}

/** Run census_compat on one raw input row (optionally with build options / walk overrides) and complete the row. */
export function rawCensusRun(inputRow: RawCensusInputRow, prices: Oct10Prices, opts: CensusInputOptions<RawCensusInputRow> = {},
  over: Partial<CureWalkInput> = {}): { input: CensusRowInput<RawCensusInputRow>; res: CensusCompatResult; row: RawCensusRow } {
  const input = buildCensusInput(inputRow, prices, opts);
  const res = censusCompatRun(input, over);
  const cure: EvidenceCure | null = censusCureDiagnostic(input);
  const debtUsd = input.walk.debtUsd;
  // build-evidence.ts:619-622 on the debt basis this run walks (the alignment corner walks the snapshot debt).
  const aaveClosedUsd = Math.min(inputRow.aaveRepaidUsd, debtUsd);
  const row: RawCensusRow = {
    chain: inputRow.chain, user: inputRow.user, events: inputRow.events, t0Index: inputRow.t0Index, t0Ts: inputRow.t0Ts,
    // pLiq* are the anchors this run's ratios used (a buildCensusInput mode can move them); pState* stay the row's.
    block: inputRow.block, pStateColl: inputRow.pStateColl, pLiqColl: input.pLiqColl, pStateDebt: inputRow.pStateDebt,
    pLiqDebt: input.pLiqDebt, aaveImpliedColl: inputRow.aaveImpliedColl, aaveImpliedCollUsers: inputRow.aaveImpliedCollUsers,
    anchorResidual: inputRow.anchorResidual, collateralUsd: input.walk.collateralUsd, debtUsd,
    snapshotCollateralUsd: inputRow.snapshotCollateralUsd, snapshotDebtUsd: inputRow.snapshotDebtUsd,
    rebaseColl: inputRow.rebaseColl, rebaseDebt: inputRow.rebaseDebt, healthFactor: inputRow.healthFactor,
    liqLine: input.walk.line, ltv0: res.ltv0, ltv0Snapshot: inputRow.ltv0Snapshot, excluded: res.excluded,
    collSymbol: inputRow.collSymbol, debtSymbol: inputRow.debtSymbol, collClass: res.collClass, priced: res.priced,
    aaveClosedUsd, membraneClosedUsd: res.closedUsd, membraneOneRepayUsd: res.oneRepayUsd,
    aaveClosedFrac: aaveClosedUsd / debtUsd, membraneClosedFrac: res.closedUsd / debtUsd,
    outcome: res.outcome, closedAtIndex: res.closedAtIndex, minutesToFirstCure: res.minutesToFirstCure,
    breaches: res.breaches, sales: res.sales, cure, logIndex: inputRow.logIndex, eventTs: inputRow.eventTs,
    aaveImpliedDebt: inputRow.aaveImpliedDebt,
  };
  return { input, res, row };
}

// ------------------------------------------------------------------------------------------------ the census pass

/** The census's five whole-cohort runs (build-evidence.ts:792, 831, 985, 1007, 1021) on census_compat. */
export interface RawCensusPass {
  parsed: ParsedCensusEvents;
  log: CensusRoundLog;
  headline: RawCensusRow[];
  /** countBlockNRound = false, through buildCensusInput's own 'blockNMinus1' alignment on the headline rows. */
  alignment: RawCensusRow[];
  /** anchor = 'aaveImplied', through buildCensusInput's own anchor option (debt level = Aave's implied debt price). */
  aaveAnchored: RawCensusRow[];
  /** wsteth = 'market': the port's market pricing and the market wstETH series. */
  wstethMarket: RawCensusRow[];
  /** Per-sale cap = the largest single Aave repay on the collateral symbol (unrounded). */
  liquidityBound: RawCensusRow[];
  /** Headline sweeps (build-evidence.ts:1476-1535): closedUsd per row per knob, same order as headline. */
  sweeps: Record<string, number[]>;
  /** membraneRepayValue with the floor off, per headline row (build-evidence.ts:1520-1525). */
  oneRepayNoFloor: number[];
  /** The headline cureWalk inputs (kept for the walk-input comparison; ratios arrays included). */
  walkInputs: CureWalkInput[];
}

/** Sweep knobs, keyed as the report names them. */
export function censusSweeps(): [string, Partial<CureWalkInput>][] {
  return [
    ...CENSUS_SWEEP_BANDS.map((band): [string, Partial<CureWalkInput>] => [`band:${band}`, { band }]),
    ['noFloor', { debtMinimumUsd: 0 }],
    ['oneSale', { maxSales: 1 }],
    ['noEarlyClear', { noEarlyClear: true }],
  ];
}

export function runRawCensus(aave: readonly Oct10AaveRow[], rounds: readonly Oct10RoundRow[], prices: Oct10Prices): RawCensusPass {
  const log = censusRoundLog(rounds, prices);
  const parsed = parseCensusEvents(aave, log);
  const base = rawCensusInputRows(parsed, log, prices);
  const headline: RawCensusRow[] = [];
  const walkInputs: CureWalkInput[] = [];
  const sweeps: Record<string, number[]> = {};
  const knobs = censusSweeps();
  for (const [k] of knobs) sweeps[k] = [];
  const oneRepayNoFloor: number[] = [];
  for (const r of base) {
    const { input, row } = rawCensusRun(r, prices);
    headline.push(row);
    walkInputs.push(input.walk);
    for (const [k, over] of knobs) sweeps[k]!.push(cureWalk({ ...input.walk, ...over }).closedUsd);
    oneRepayNoFloor.push(membraneRepayValue(input.walk.debtUsd, input.walk.collateralUsd, Math.max(0, input.walk.line - CENSUS_GAP), 0));
  }
  const alignment = base.map((r) => rawCensusRun(r, prices, { alignment: 'blockNMinus1' }).row);
  const aaveAnchored = base.map((r) => rawCensusRun(r, prices, { anchor: 'aaveImplied', impliedDebtPx: (x) => x.aaveImpliedDebt }).row);
  const marketPrices = pricesForWsteth(prices, 'market');
  const wstethMarket = rawCensusInputRows(parsed, log, prices, { wsteth: 'market' }).map((r) => rawCensusRun(r, marketPrices).row);
  const liquidityBound = base.map((r) => rawCensusRun(r, prices, { maxRepayPerSaleUsd: parsed.maxRepayByCollSymbol.get(r.collSymbol) }).row);
  return { parsed, log, headline, alignment, aaveAnchored, wstethMarket, liquidityBound, sweeps, oneRepayNoFloor, walkInputs };
}

// ------------------------------------------------------------------------------------------------ meta totals

/** A cohort row as the census writes it (build-evidence.ts:722-775): the rounded values its totals sum. */
export interface CensusRoundedRow {
  chain: string; user: string; debtUsd: number; aaveClosedUsd: number; membraneClosedUsd: number;
  membraneOneRepayUsd: number; aaveClosedFrac: number; membraneClosedFrac: number; excluded: boolean; priced: boolean;
  outcome: string; closedAtIndex: number | null; minutesToFirstCure: number | null; sales: number; ltv0: number;
  liqLine: number; ltv0Snapshot: number; anchorResidual: number | null; collSymbol: string; collClass: PriceClass;
  healthFactor: number; t0Ts: number;
}

export function roundCensusRow(r: RawCensusRow): CensusRoundedRow {
  return {
    chain: r.chain, user: r.user, debtUsd: fixed(r.debtUsd, 2), aaveClosedUsd: fixed(r.aaveClosedUsd, 2),
    membraneClosedUsd: fixed(r.membraneClosedUsd, 2), membraneOneRepayUsd: fixed(r.membraneOneRepayUsd, 2),
    aaveClosedFrac: fixed(r.aaveClosedFrac, 5), membraneClosedFrac: fixed(r.membraneClosedFrac, 5), excluded: r.excluded,
    priced: r.priced, outcome: r.outcome, closedAtIndex: r.closedAtIndex, minutesToFirstCure: r.minutesToFirstCure,
    sales: r.sales, ltv0: fixed(r.ltv0, 5), liqLine: fixed(r.liqLine, 5), ltv0Snapshot: fixed(r.ltv0Snapshot, 5),
    anchorResidual: r.anchorResidual === null ? null : fixed(r.anchorResidual, 6), collSymbol: r.collSymbol,
    collClass: r.collClass, healthFactor: fixed(r.healthFactor, 6), t0Ts: r.t0Ts,
  };
}

const sum = (xs: readonly number[]): number => xs.reduce((a, b) => a + b, 0);
const median = (xs: readonly number[]): number => {
  if (!xs.length) return 0;
  const s = [...xs].sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? s[m]! : (s[m - 1]! + s[m]!) / 2;
};
const quant = (xs: readonly number[], f: number): number => {
  if (!xs.length) return 0;
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.floor(f * s.length))]!;
};

/**
 * The meta totals and sensitivity scalars census_compat recomputes at tier = raw, by evidence.json path, each with the
 * census's own arithmetic (cited). Paths not listed here are covered by the vendored re-run's byte-identity
 * (gate1Raw.ts), not recomputed by the port.
 */
export function censusMetaTotals(pass: RawCensusPass): Map<string, number | string> {
  const out = new Map<string, number | string>();
  const put = (path: string, v: number | string): void => { out.set(path, v); };
  const cohort = pass.headline.map(roundCensusRow);
  const inc = cohort.filter((r) => !r.excluded);
  const exc = cohort.filter((r) => r.excluded);
  const r2 = (x: number): number => fixed(x, 2);
  const aU = sum(inc.map((r) => r.aaveClosedUsd)); // :820
  const mU = sum(inc.map((r) => r.membraneClosedUsd)); // :821
  const mOne = sum(inc.map((r) => r.membraneOneRepayUsd)); // :822

  put('meta.sourceEvents', pass.parsed.sourceEvents);
  put('meta.accounts', inc.length);
  put('meta.cohortRows', cohort.length);
  put('meta.unpricedEventsDropped', pass.parsed.unpricedDebtEvents);
  // :1060-1111, :1571-1584
  put('meta.excluded.accounts', exc.length);
  put('meta.excluded.aaveClosedUsd', r2(sum(exc.map((r) => r.aaveClosedUsd))));
  put('meta.excluded.membraneOneRepayUsd', r2(sum(exc.map((r) => r.membraneOneRepayUsd))));
  put('meta.excluded.rebasedIntoBreach', cohort.filter((r) => !r.excluded && r.ltv0Snapshot <= r.liqLine).length);
  put('meta.excluded.rebasedOutOfBreach', exc.filter((r) => r.ltv0Snapshot > r.liqLine).length);
  put('meta.excluded.healthFactorAtSnapshotAtLeast1', exc.filter((r) => r.healthFactor >= 1).length);
  // :1133-1134
  const outcomes: Record<string, number> = {};
  for (const r of inc) outcomes[r.outcome] = (outcomes[r.outcome] ?? 0) + 1;
  for (const [k, v] of Object.entries(outcomes)) put(`meta.cureModel.outcomes.${k}`, v);
  // :1141-1157
  const creditOf = (r: CensusRoundedRow): number => Math.max(0, r.membraneOneRepayUsd - r.membraneClosedUsd);
  const curedRows = inc.filter((r) => r.minutesToFirstCure != null);
  const cureCreditTotal = sum(curedRows.map(creditOf));
  put('meta.cureModel.membraneOneRepayUsd', r2(mOne));
  put('meta.cureModel.delayCreditUsd', r2(mOne - mU));
  put('meta.cureModel.cureCreditGrossUsd', r2(sum(inc.map(creditOf))));
  put('meta.cureModel.counterCreditUsd', r2(sum(inc.map((r) => Math.max(0, r.membraneClosedUsd - r.membraneOneRepayUsd)))));
  put('meta.cureModel.counterCreditAccounts', inc.filter((r) => r.membraneClosedUsd > r.membraneOneRepayUsd + CENSUS_CENT_MARGIN_USD).length);
  put('meta.cureModel.cureCreditUsd', r2(cureCreditTotal));
  for (const [k, mins] of CENSUS_CREDIT_WINDOWS) {
    const within = sum(curedRows.filter((r) => (r.minutesToFirstCure as number) <= mins).map(creditOf));
    put(`meta.cureModel.cureCreditShareWithin${k}`, cureCreditTotal > 0 ? fixed((100 * within) / cureCreditTotal, 2) : 0);
  }
  put('meta.cureModel.fastCureAccounts', inc.filter((r) => r.minutesToFirstCure != null && r.minutesToFirstCure <= 2).length);
  // :1159-1176
  const gap: Record<string, { accounts: number; aave: number; mem: number; gap: number }> = {};
  for (const r of inc) {
    const g = (gap[r.outcome] ??= { accounts: 0, aave: 0, mem: 0, gap: 0 });
    g.accounts++;
    g.aave += r.aaveClosedUsd;
    g.mem += r.membraneClosedUsd;
    g.gap += r.aaveClosedUsd - r.membraneClosedUsd;
  }
  for (const [k, g] of Object.entries(gap)) {
    put(`meta.cureModel.gapByOutcome.${k}.accounts`, g.accounts);
    put(`meta.cureModel.gapByOutcome.${k}.aaveClosedUsd`, r2(g.aave));
    put(`meta.cureModel.gapByOutcome.${k}.membraneClosedUsd`, r2(g.mem));
    put(`meta.cureModel.gapByOutcome.${k}.gapUsd`, r2(g.gap));
  }
  // :1313-1365 headline sets
  const set = (prefix: string, rows: CensusRoundedRow[]): void => {
    const a = sum(rows.map((r) => r.aaveClosedUsd));
    const m = sum(rows.map((r) => r.membraneClosedUsd));
    const o = sum(rows.map((r) => r.membraneOneRepayUsd));
    put(`${prefix}.accounts`, rows.length);
    put(`${prefix}.aaveClosedUsd`, r2(a));
    put(`${prefix}.membraneOneRepayUsd`, r2(o));
    put(`${prefix}.membraneClosedUsd`, r2(m));
    put(`${prefix}.gapUsd`, r2(a - m));
    put(`${prefix}.gapPct`, a > 0 ? fixed((100 * (a - m)) / a, 2) : 0);
    put(`${prefix}.delayCreditUsd`, r2(o - m));
    put(`${prefix}.membraneClosesLess`, rows.filter((r) => r.membraneClosedFrac < r.aaveClosedFrac).length);
    put(`${prefix}.membraneClosesMore`, rows.filter((r) => r.membraneClosedFrac >= r.aaveClosedFrac).length);
    put(`${prefix}.aaveMedianFrac`, fixed(median(rows.map((r) => r.aaveClosedFrac)), 5));
    put(`${prefix}.membraneMedianFrac`, fixed(median(rows.map((r) => r.membraneClosedFrac)), 5));
  };
  const priced = inc.filter((r) => r.priced);
  set('meta.cureModel.priced', priced);
  set('meta.cureModel.allIncluded', inc);
  // :1437-1444
  put('meta.cureModel.headline.accounts', inc.length);
  put('meta.cureModel.headline.aaveClosedUsd', r2(aU));
  put('meta.cureModel.headline.membraneOneRepayUsd', r2(mOne));
  put('meta.cureModel.headline.membraneClosedUsd', r2(mU));
  put('meta.cureModel.headline.gapUsd', r2(aU - mU));
  put('meta.cureModel.headline.gapPct', fixed((100 * (aU - mU)) / aU, 2));
  // :1446-1455
  put('meta.cureModel.withExcludedKept.accounts', cohort.length);
  put('meta.cureModel.withExcludedKept.aaveClosedUsd', r2(sum(cohort.map((r) => r.aaveClosedUsd))));
  put('meta.cureModel.withExcludedKept.membraneOneRepayUsd', r2(sum(cohort.map((r) => r.membraneOneRepayUsd))));
  put('meta.cureModel.withExcludedKept.membraneClosedUsd', r2(sum(cohort.map((r) => r.membraneClosedUsd))));
  // :1227-1244
  const held = inc.filter((r) => r.closedAtIndex === null);
  put('meta.cureModel.heldWholeDay.accounts', held.length);
  put('meta.cureModel.heldWholeDay.debtUsd', r2(sum(held.map((r) => r.debtUsd))));
  put('meta.cureModel.heldWholeDay.aaveClosedUsd', r2(sum(held.map((r) => r.aaveClosedUsd))));
  const t0 = inc.filter((r) => r.outcome === 'sold-at-t0');
  put('meta.cureModel.soldAtT0.accounts', t0.length);
  put('meta.cureModel.soldAtT0.debtUsd', r2(sum(t0.map((r) => r.debtUsd))));
  put('meta.cureModel.soldAtT0.membraneClosedUsd', r2(sum(t0.map((r) => r.membraneClosedUsd))));
  put('meta.cureModel.soldAtT0.aaveClosedUsd', r2(sum(t0.map((r) => r.aaveClosedUsd))));
  // :1257-1259
  const floor = inc.filter((r) => r.debtUsd >= CENSUS_DEBT_MIN_USD);
  put('meta.cureModel.medians.debtAtLeastFloor.accounts', floor.length);
  put('meta.cureModel.medians.debtAtLeastFloor.membraneMedianFrac', fixed(median(floor.map((r) => r.membraneClosedFrac)), 5));
  put('meta.cureModel.medians.allIncluded.membraneMedianFrac', fixed(median(inc.map((r) => r.membraneClosedFrac)), 5));

  // :1476-1535 sweeps: UNROUNDED walk values summed over included (or priced) rows, by the headline's excluded flag.
  const sweep = (k: string, onlyPriced: boolean): number =>
    sum(cohort.map((r, i) => (r.excluded || (onlyPriced && !r.priced) ? 0 : pass.sweeps[k]![i]!)));
  CENSUS_SWEEP_BANDS.forEach((band, j) => {
    put(`meta.cureModel.bandSensitivity.${j}.membraneClosedUsd`, r2(sweep(`band:${band}`, false)));
    put(`meta.cureModel.bandSensitivityPriced.${j}.membraneClosedUsd`, r2(sweep(`band:${band}`, true)));
  });
  const noFloor = sweep('noFloor', false);
  put('meta.sensitivity.noDebtFloorMembraneClosedUsd', r2(noFloor));
  put('meta.sensitivity.debtFloorDeltaUsd', r2(mU - noFloor));
  put('meta.sensitivity.debtFloorAccountsChanged',
    cohort.filter((r, i) => !r.excluded && Math.abs(pass.sweeps.noFloor![i]! - r.membraneClosedUsd) > CENSUS_CENT_MARGIN_USD).length);
  put('meta.sensitivity.debtFloorOneRepayAccountsChanged',
    cohort.filter((r, i) => !r.excluded && Math.abs(pass.oneRepayNoFloor[i]! - r.membraneOneRepayUsd) > CENSUS_CENT_MARGIN_USD).length);
  const oneSale = sweep('oneSale', false);
  put('meta.sensitivity.singleSaleMembraneClosedUsd', r2(oneSale));
  put('meta.sensitivity.repeatSaleDeltaUsd', r2(mU - oneSale));
  put('meta.sensitivity.repeatSaleAccounts', inc.filter((r) => r.sales > 1).length);
  put('meta.sensitivity.maxSalesSeen', inc.reduce((m, r) => Math.max(m, r.sales), 0));
  const noEarly = sweep('noEarlyClear', false);
  put('meta.sensitivity.noEarlyClearMembraneClosedUsd', r2(noEarly));
  put('meta.sensitivity.noEarlyClearDeltaUsd', r2(noEarly - mU));
  put('meta.sensitivity.withExcludedAaveClosedUsd', r2(sum(cohort.map((r) => r.aaveClosedUsd))));
  put('meta.sensitivity.withExcludedMembraneClosedUsd', r2(sum(cohort.map((r) => r.membraneClosedUsd))));

  // :831-849 alignment corner (its own excluded flags)
  const alt = pass.alignment.map(roundCensusRow);
  const altInc = alt.filter((r) => !r.excluded);
  put('meta.sensitivity.alignment.blockNMinus1.accounts', altInc.length);
  put('meta.sensitivity.alignment.blockNMinus1.excludedAccounts', alt.length - altInc.length);
  put('meta.sensitivity.alignment.blockNMinus1.aaveClosedUsd', r2(sum(altInc.map((r) => r.aaveClosedUsd))));
  put('meta.sensitivity.alignment.blockNMinus1.membraneClosedUsd', r2(sum(altInc.map((r) => r.membraneClosedUsd))));

  // :964-978 rebuilt totals, :985-1022
  const rebuilt = (prefix: string, rows: RawCensusRow[]): { priced: number; allIncluded: number; pricedN: number; allN: number } => {
    const c = rows.map(roundCensusRow);
    const ri = c.filter((r) => !r.excluded);
    const rp = ri.filter((r) => r.priced);
    for (const [name, rs] of [['priced', rp], ['allIncluded', ri]] as const) {
      put(`${prefix}.${name}.accounts`, rs.length);
      put(`${prefix}.${name}.aaveClosedUsd`, r2(sum(rs.map((r) => r.aaveClosedUsd))));
      put(`${prefix}.${name}.membraneClosedUsd`, r2(sum(rs.map((r) => r.membraneClosedUsd))));
      put(`${prefix}.${name}.membraneOneRepayUsd`, r2(sum(rs.map((r) => r.membraneOneRepayUsd))));
    }
    return {
      priced: r2(sum(rp.map((r) => r.membraneClosedUsd))), allIncluded: r2(sum(ri.map((r) => r.membraneClosedUsd))),
      pricedN: rp.length, allN: ri.length,
    };
  };
  const pricedM = r2(sum(priced.map((r) => r.membraneClosedUsd)));
  const allM = r2(mU);
  // wstETH market feed (:985-1004, :1832-1847): published as priced / allIncluded scalars plus the movers.
  const mk = (() => {
    const c = pass.wstethMarket.map(roundCensusRow);
    const ri = c.filter((r) => !r.excluded);
    const rp = ri.filter((r) => r.priced);
    return { c, priced: r2(sum(rp.map((r) => r.membraneClosedUsd))), allIncluded: r2(sum(ri.map((r) => r.membraneClosedUsd))), pricedN: rp.length, allN: ri.length };
  })();
  put('meta.sensitivity.wstethMarketFeedMembraneClosedUsd.priced', mk.priced);
  put('meta.sensitivity.wstethMarketFeedMembraneClosedUsd.allIncluded', mk.allIncluded);
  put('meta.sensitivity.wstethMarketFeedMembraneClosedUsd.pricedDeltaUsd', r2(mk.priced - pricedM));
  put('meta.sensitivity.wstethMarketFeedMembraneClosedUsd.allIncludedDeltaUsd', r2(mk.allIncluded - allM));
  put('meta.sensitivity.wstethMarketFeedMembraneClosedUsd.pricedAccounts', mk.pricedN);
  put('meta.sensitivity.wstethMarketFeedMembraneClosedUsd.allIncludedAccounts', mk.allN);
  const baseBy = new Map(cohort.map((r) => [`${r.chain}:${r.user}`, r]));
  const movers = mk.c
    .map((r) => {
      const b = baseBy.get(`${r.chain}:${r.user}`);
      return { account: `${r.chain}:${r.user}`, collSymbol: r.collSymbol, deltaUsd: r2(r.membraneClosedUsd - (b?.membraneClosedUsd ?? 0)), wrap: b?.outcome ?? null, market: r.outcome };
    })
    .filter((x) => Math.abs(x.deltaUsd) > CENSUS_MOVER_USD)
    .sort((a, b) => b.deltaUsd - a.deltaUsd);
  movers.forEach((m, j) => {
    put(`meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.${j}.account`, m.account);
    put(`meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.${j}.collSymbol`, m.collSymbol);
    put(`meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.${j}.deltaUsd`, m.deltaUsd);
    if (m.wrap !== null) put(`meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.${j}.outcomeWrap`, m.wrap);
    put(`meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.${j}.outcomeMarketFeed`, m.market);
  });
  put('meta.sensitivity.wstethMarketFeedMembraneClosedUsd.movers.length', movers.length);
  // Aave-anchored rebuild (:1007-1008, :1849-1855)
  const an = rebuilt('meta.sensitivity.aaveAnchored', pass.aaveAnchored);
  put('meta.sensitivity.aaveAnchored.pricedDeltaUsd', r2(an.priced - pricedM));
  put('meta.sensitivity.aaveAnchored.allIncludedDeltaUsd', r2(an.allIncluded - allM));
  // Liquidity bound (:1018-1022, :1868-1881)
  const lb = rebuilt('meta.sensitivity.liquidityBound', pass.liquidityBound);
  put('meta.sensitivity.liquidityBound.pricedDeltaUsd', r2(lb.priced - pricedM));
  put('meta.sensitivity.liquidityBound.allIncludedDeltaUsd', r2(lb.allIncluded - allM));
  const caps = [...pass.parsed.maxRepayByCollSymbol.entries()]
    .map(([symbol, usd]) => ({ symbol, usd: r2(usd) }))
    .sort((a, b) => b.usd - a.usd);
  caps.forEach((c, j) => {
    put(`meta.sensitivity.liquidityBound.capTable.${j}.symbol`, c.symbol);
    put(`meta.sensitivity.liquidityBound.capTable.${j}.largestSingleAaveRepayUsd`, c.usd);
  });

  // meta.anchor (:879-960, :1589-1641)
  const log = pass.log;
  const points = [...pass.parsed.implied.values()].filter((g) => {
    const f = censusFeedFor(g.sym);
    return f !== null && f !== 'STABLE';
  });
  put('meta.anchor.recoveredPrices', pass.parsed.implied.size);
  put('meta.anchor.pointsWithAFeed', points.length);
  const residuals = (rule: RoundRule, only?: PriceClass): number[] => points
    .filter((g) => (only ? censusPriceClass(g.sym) === only : true))
    .map((g) => {
      const f = censusFeedFor(g.sym);
      const r = f === 'WSTETH'
        ? roundInForce(log, 'ETH/USD', rule, g.chain, g.block, g.ts, g.minLog) * log.wrapRate
        : roundInForce(log, f as CensusFeed, rule, g.chain, g.block, g.ts, g.minLog);
      return r && r > 0 ? 100 * (g.p / r - 1) : null;
    })
    .filter((x): x is number => x !== null);
  const block = (prefix: string, rule: RoundRule, only?: PriceClass): void => {
    const signed = residuals(rule, only);
    const abs = signed.map(Math.abs);
    put(`${prefix}.points`, signed.length);
    put(`${prefix}.medianAbsPct`, fixed(quant(abs, 0.5), 4));
    put(`${prefix}.p90AbsPct`, fixed(quant(abs, 0.9), 4));
    put(`${prefix}.maxAbsPct`, fixed(abs.length ? Math.max(...abs) : 0, 4));
    put(`${prefix}.over1Pct`, abs.filter((x) => x > 1).length);
    put(`${prefix}.medianSignedPct`, fixed(quant(signed, 0.5), 4));
  };
  for (const [name, rule] of CENSUS_ANCHOR_RULES) block(`meta.anchor.residualByBlockRule.${name}`, rule);
  block('meta.anchor.residualByPriceClass.exact', 'N-1', 'exact');
  block('meta.anchor.residualByPriceClass.proxied', 'N-1', 'proxied');
  put('meta.anchor.exactMatchToAnyRound', points.filter((g) => {
    const f = censusFeedFor(g.sym);
    const feed: CensusFeed = f === 'WSTETH' ? 'ETH/USD' : (f as CensusFeed);
    const scale = f === 'WSTETH' ? log.wrapRate : 1;
    return (log.byFeed.get(feed) ?? []).some((r) => Math.abs((r.p * scale) / g.p - 1) < CENSUS_EXACT_MATCH_REL);
  }).length);
  const coverage = (prefix: string, rows: CensusRoundedRow[]): void => {
    const w = rows.filter((r) => r.anchorResidual !== null);
    const all = sum(rows.map((r) => r.debtUsd));
    put(`${prefix}.accounts`, rows.length);
    put(`${prefix}.accountsAnchored`, w.length);
    put(`${prefix}.anchoredDebtUsd`, r2(sum(w.map((r) => r.debtUsd))));
    put(`${prefix}.anchoredShareOfDebt`, all > 0 ? fixed(sum(w.map((r) => r.debtUsd)) / all, 4) : 0);
  };
  coverage('meta.anchor.coverage.priced', priced);
  coverage('meta.anchor.coverage.allIncluded', inc);
  return out;
}

/** The 4% break band census_compat walks (re-exported for reports). */
export const RAW_CENSUS_BAND = CENSUS_BAND;
