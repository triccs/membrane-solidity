// Build estimator/presets.json: historical scenarios for estimator.js, reduced from committed chain tables only (no RPC).
//
//   node --experimental-strip-types --no-warnings estimator/build-presets.ts           # write estimator/presets.json
//   node --experimental-strip-types --no-warnings estimator/build-presets.ts --check   # exit 1 if the committed file differs
//
// Every preset is an `input` fragment for estimate(withPreset(preset, position)): the price path the Membrane oracle reads
// (pxRatio = price / price at the preset's t = 0), the incumbent's oracle path when it differs, the external venue's
// liquidity as a step series (USD at each point, held until the next), the DeploymentVault probe excess (Aave B1), the sale
// discount, the keeper latencies and the tick clock the dataset used, and the incumbent parameters. `sources` names the
// committed table, the filter and the reduction behind each series; `hypothetical: true` marks a stress that did not happen.
// The loaders verify every table's sha256 against data/chain/<event>/provenance.json before reading it.

import { writeFileSync, readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

import { loadChainTable, chainProvenance, units } from '../src/sources/chain.ts';
import type { ChainEvent } from '../src/sources/chain.ts';
import { E1_CHAIN_ANCHORS, E3_CHAIN_ANCHORS, E4_CHAIN_ANCHORS } from '../src/sources/events.ts';
import { loadE4Inputs, pendleSaleModel, E4_LOAN_DECIMALS } from '../src/replay/e4.ts';
import {
  loadE3Inputs, basketPath, basketRatio, legNavRatio, E3_K_FIRST_S, E3_K_EXP_S, E3_SALE_DISCOUNT_PROXY, E3_SALE_DISCOUNT_WORST, E3_USDC_DECIMALS,
  E3_AAVE_USDC_VENUE, E3_AAVE_USDT_VENUE, E3_TICK_STEP_S,
} from '../src/replay/e3.ts';
import type { E3Basket, E3Inputs } from '../src/replay/e3.ts';
import { E1M_BLOCK_READS, E1M_START_READS } from '../src/replay/e1morpho.ts';
import { toAssetsUp } from '../src/incumbents/morphoBlue.ts';
import { SLOT_S } from '../src/sources/blockRuns.ts';

const HERE = dirname(fileURLToPath(import.meta.url));
export const PRESETS_PATH = join(HERE, 'presets.json');
export const PRESETS_SCHEMA = 'recall-estimator-presets/1';

type Pt = { t: number; [k: string]: number };

export interface PresetSource { table: string; sha256: string | null; filter: string; reduction: string }
export interface Preset {
  id: string;
  label: string;
  event: 'EV-1' | 'EV-3' | 'EV-4';
  hypothetical: boolean;
  anchor: { block: number; ts: number; iso: string; what: string };
  summary: string;
  input: Record<string, unknown>;
  example: Record<string, unknown> & { note: string };
  sources: PresetSource[];
  notes: string[];
  context?: Record<string, unknown>;
}
export interface PresetsFile {
  schema: string; builtBy: string; codeBase: string; claim: string; reading: string;
  /** Every array longer than SERIES_MIN_POINTS, once; a preset holds {"$series": name} in its place (estimator.js resolvePresets). */
  series: Record<string, unknown[]>;
  presets: Preset[];
}

/** Arrays at least this long move to the shared `series` table. */
export const SERIES_MIN_POINTS = 8;
/** Stored precision: ratios and rates to 12 significant digits, USD to the cent. */
export const SIG_DIGITS = 12;
const r12 = (x: number): number => (Number.isFinite(x) ? Number(x.toPrecision(SIG_DIGITS)) : x);
const cents = (x: number): number => (Number.isFinite(x) ? Math.round(x * 100) / 100 : x);

/** Round every number of a point: `usd` to the cent, every other field (t excepted) to 12 significant digits. */
function roundPoint(p: Record<string, unknown>): Record<string, unknown> {
  const o: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(p)) o[k] = typeof v !== 'number' || k === 't' ? v : k === 'usd' ? cents(v) : r12(v);
  return o;
}

/** Move long arrays to `series` (one copy each, keyed by first use) and round their points. */
function extractSeries(presets: Preset[]): { series: Record<string, unknown[]>; presets: Preset[] } {
  const series: Record<string, unknown[]> = {};
  const byText = new Map<string, string>();
  const walk = (v: unknown, path: string): unknown => {
    if (Array.isArray(v)) {
      const arr = v.map((x, i) => (x !== null && typeof x === 'object' && !Array.isArray(x) ? roundPoint(walk(x, `${path}.${i}`) as Record<string, unknown>) : walk(x, `${path}.${i}`)));
      if (arr.length < SERIES_MIN_POINTS) return arr;
      const text = JSON.stringify(arr);
      let name = byText.get(text);
      if (name === undefined) { name = path; byText.set(text, name); series[name] = arr; }
      return { $series: name };
    }
    if (v !== null && typeof v === 'object') {
      const o: Record<string, unknown> = {};
      for (const [k, x] of Object.entries(v as Record<string, unknown>)) o[k] = walk(x, `${path}.${k}`);
      return o;
    }
    return v;
  };
  const out = presets.map((p) => ({ ...p, input: walk(p.input, `${p.id}.input`) as Record<string, unknown>, context: p.context === undefined ? undefined : walk(p.context, `${p.id}.context`) as Record<string, unknown> }));
  return { series, presets: out };
}

const iso = (ts: number): string => new Date(ts * 1000).toISOString().replace('.000Z', 'Z');

function sha(event: ChainEvent, table: string): string | null {
  const p = chainProvenance(event);
  return p?.tables[table]?.sha256 ?? null;
}
function src(event: ChainEvent, table: string, filter: string, reduction: string): PresetSource {
  const f = loadedFile(event, table);
  return { table: `data/chain/${event}/${f}`, sha256: sha(event, table), filter, reduction };
}
function loadedFile(event: ChainEvent, table: string): string {
  const p = chainProvenance(event);
  return p?.tables[table]?.file ?? `${table}.jsonl`;
}

/** Drop consecutive points with an equal value (a step series keeps its value until the next point). */
function dedupe(pts: Pt[], key: string): Pt[] {
  const out: Pt[] = [];
  for (const p of pts) if (out.length === 0 || out[out.length - 1]![key] !== p[key]) out.push(p);
  return out;
}

/** Value of the latest row with `block` ≤ b (rows sorted by block). */
function atOrBefore<T extends { block: number }>(rows: readonly T[], b: number): T | null {
  let lo = 0;
  let hi = rows.length - 1;
  if (rows.length === 0 || rows[0]!.block > b) return null;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (rows[mid]!.block <= b) lo = mid; else hi = mid - 1;
  }
  return rows[lo]!;
}

/** The example position breaches by a margin: L0 between the highest non-breaching start (M·min ratio) and M. */
function breachingLtv(M: number, minRatio: number): number {
  const safe = M * minRatio;
  return Number((safe + 0.4 * (M - safe)).toFixed(4));
}

// =====================================================================================================================
// E4: Morpho PT-reUSD-10DEC2026 oracle dip (Aug 25 2026)
// =====================================================================================================================

function e4Presets(): Preset[] {
  const inp = loadE4Inputs();
  const series = inp.paths.series.get('EV-4|incumbent');
  if (!series) throw new Error('build-presets: no EV-4 incumbent path');
  const ticks = series.path.ticks;
  const t0 = E4_CHAIN_ANCHORS.t0;
  if (ticks[0]!.block !== t0.block) throw new Error('build-presets: EV-4 path does not start at t0');
  const px0 = ticks[0]!.collateralPx;
  const path = ticks.map((t) => ({ t: t.ts - t0.ts, pxRatio: t.collateralPx / px0, mktRatio: t.marketPx === null ? 1 : t.marketPx / t.collateralPx }));
  const minRatio = Math.min(...path.map((p) => p.pxRatio));
  const minTick = ticks[path.findIndex((p) => p.pxRatio === minRatio)]!;
  // bbqUSDC queue walk (the DV's external venue), end of each pulled block from t0 on; the value at t0 holds for t = 0.
  const mm = loadChainTable('e4', 'metamorpho_largest_state').filter((r) => r.market === 'usdc').slice().sort((a, b) => a.block - b.block);
  const walk: Pt[] = [];
  const w0 = atOrBefore(mm, t0.block);
  if (!w0) throw new Error('build-presets: no bbqUSDC walk at t0');
  walk.push({ t: 0, usd: units(w0.walk_liquidity_raw, E4_LOAN_DECIMALS) });
  for (const r of mm) if (r.block > t0.block) walk.push({ t: r.ts - t0.ts, usd: units(r.walk_liquidity_raw, E4_LOAN_DECIMALS) });
  const walkPts = dedupe(walk, 'usd');
  const walkLast = mm[mm.length - 1]!;
  const walkMin = Math.min(...walkPts.map((p) => p.usd));
  // Pendle sell wall: the discount at each size, the largest over every EV-4 tick that fills it; refusals by tick.
  const sale = pendleSaleModel(inp, 'EV-4');
  const sizes = [1_000, 10_000, 100_000, 1_000_000, 5_000_000];
  const curve: { usd: number; discountPct: number }[] = [];
  const refusedBySize: Record<string, number> = {};
  for (const usd of sizes) {
    let worst = 0;
    let refused = 0;
    for (const t of ticks) {
      const d = sale.discount(t.block, usd);
      if (d === null) refused++; else if (d > worst) worst = d;
    }
    curve.push({ usd, discountPct: worst * 100 });
    refusedBySize[String(usd)] = refused;
  }
  // Refusal windows: ticks where even a $1,000 PT sale is refused (MarketProportionTooHigh: the pool at its PT cap).
  const refuseWindows: { fromS: number; toS: number }[] = [];
  for (let i = 0; i < ticks.length; i++) {
    if (sale.discount(ticks[i]!.block, 1_000) !== null) continue;
    const from = ticks[i]!.ts - t0.ts;
    const to = i + 1 < ticks.length ? ticks[i + 1]!.ts - t0.ts : from + SLOT_S;
    const last = refuseWindows[refuseWindows.length - 1];
    if (last && last.toS === from) last.toS = to; else refuseWindows.push({ fromS: from, toS: to });
  }
  const borrow = inp.borrowSteps.usdc.map((s) => ({ t: s.ts - t0.ts, aprPct: s.apr * 100 }));
  const markets = loadChainTable('e4', 'morpho_markets');
  const usdcMarket = markets.find((m) => m.loan_symbol === 'USDC');
  if (!usdcMarket) throw new Error('build-presets: no E4 USDC market');
  const lltv = usdcMarket.lltv;
  const anchor = { block: t0.block, ts: t0.ts, iso: iso(t0.ts), what: 'EV-4 t0 (E4_CHAIN_ANCHORS.t0)' };
  const sources = [
    src('e4', 'oracle', `oracle ${loadChainTable('e4', 'oracle')[0]!.oracle} (the PT-reUSD/USDC market oracle) price() at the EV-4 ticks t0 … t0 + 24 h (every block for 2 h, every 5th block after)`,
      'pxRatio = price / price(t0); built by src/replay/paths.ts (EV-4|incumbent), the path the dataset\'s E4 market-oracle replays read'),
    src('e4', 'pendle_state', 'Pendle PT-reUSD market state at each EV-4 tick', 'mktRatio = Pendle spot / oracle (paths.ts marketPx); the sale curve and refusals via src/replay/e4.ts pendleSaleModel'),
    src('e4', 'metamorpho_largest_state', 'market = usdc (bbqUSDC), blocks t0 … t0 + 600', 'venue.series: walk_liquidity_raw / 1e6 at the end of each block (the fill rule back), equal consecutive values merged; held after the last pulled block'),
    src('e4', 'market_state', 'market = usdc', 'incumbent.borrowAprPct: the hourly mean borrow APR (src/replay/e4.ts hourlyBorrowSteps)'),
    src('e4', 'morpho_markets', 'loan_symbol = USDC', `incumbent.morpho.lltv = ${lltv}`),
  ];
  const baseInput = {
    price: { path },
    venue: { series: walkPts },
    sale: { curve, refuseWindows },
    keeper: { kFirstS: 12, kExpS: 12 },
    clock: { tickS: 0, anchorTs: t0.ts },
    incumbent: { morpho: { lltv }, aave: false, borrowAprPct: borrow },
  };
  const exampleM = 0.9;
  const ex = { collateralUsd: 100_000, ltv: breachingLtv(exampleM, minRatio), windowClass: 'delayed_w04', M: exampleM,
    note: `A $100,000 position on the owner-path delayed line M = 0.90 whose start L0 the dip takes above M (the oracle low is ${((1 - minRatio) * 100).toFixed(2)}% below t0). The dataset's own counterparts post the looper's equity as collateral (spec §11 step 3).` };
  const common = [
    `The market oracle fell ${((1 - minRatio) * 100).toFixed(2)}% below its t0 value at ${iso(minTick.ts)} (block ${minTick.block}) and recovered; 20 loopers were liquidated on chain (data/RESULTS.md, E4).`,
    `bbqUSDC's queue walk held ${(walkMin / 1e6).toFixed(2)}M or more at every pulled block t0 … t0 + 600 (block ${walkLast.block}); past that the preset holds the last value (bound_best) — the twin preset gives the venue $0 there (bound_worst), as the dataset does (spec §7.2).`,
    `Sale: the Pendle AMM discount below mid at each size, the largest over every EV-4 tick that fills it (${curve.map((c) => `$${c.usd.toLocaleString('en-US')}: ${c.discountPct.toFixed(3)}%`).join(', ')}); the SY → USDC leg is at NAV (bound_best). Ticks where the AMM refuses the sale: ${JSON.stringify(refusedBySize)} by size; refuseWindows hold the ticks where even $1,000 is refused (the pool at its PT cap), when the liquidation call reverts (Cdp.sol:5321, no try/catch).`,
    'The dataset runs USDT loopers on the same bbqUSDC venue (B3: no USDT DeploymentVault); the clock is the EV-4 tick grid (clock.tickS = 0), so a call lands on the first grid tick at or after t_breach + k_first.',
  ];
  return [
    {
      id: 'E4', label: 'E4 · PT-reUSD oracle dip, bbqUSDC venue (held after the pull)', event: 'EV-4', hypothetical: false, anchor,
      summary: 'The Morpho PT-reUSD-10DEC2026 market oracle on Aug 25 2026, with recall through a CuratorVault → DeploymentVault → bbqUSDC (the largest USDC MetaMorpho vault), and the Pendle AMM as the sell wall.',
      input: baseInput, example: ex, sources, notes: common,
      context: { oracleLow: { t: minTick.ts - t0.ts, block: minTick.block, pxRatio: minRatio }, pendleRefusedTicksBySize: refusedBySize, walkLastPulledBlock: walkLast.block },
    },
    {
      id: 'E4-venue-zero-after-pull', label: 'E4 · same, bbqUSDC pays $0 after the pull end (worst side)', event: 'EV-4', hypothetical: false, anchor,
      summary: 'As E4, but the venue pays nothing after the last pulled block (t0 + 600 blocks): the worst side of the dataset\'s held-walk pair (spec §7.2).',
      input: { ...baseInput, venue: { series: [...walkPts, { t: walkLast.ts - t0.ts + SLOT_S, usd: 0 }] } }, example: ex, sources, notes: common,
    },
    {
      id: 'E4-stress-frozen-venue', label: 'E4 · HYPOTHETICAL: bbqUSDC frozen from t0', event: 'EV-4', hypothetical: true, anchor,
      summary: 'HYPOTHETICAL stress: the observed E4 oracle path with the external venue paying $0 from t0, so recall can draw only on the DeploymentVault\'s own buffers. This did not happen on Aug 25 2026.',
      input: { ...baseInput, venue: { liquidUsd: 0 } }, example: ex, sources,
      notes: ['Hypothetical: the venue never froze in E4 (its walk held $9.89M or more through the pull). Use it to see what the DV buffers alone deliver.', ...common.slice(0, 1)],
    },
  ];
}

// =====================================================================================================================
// E3: the KelpDAO rsETH exploit and the Aave Core USDC lock (Apr 18 – May 10 2026)
// =====================================================================================================================

interface E3Series { venue: Pt[]; excess: Pt[]; util: Pt[]; borrowUsdc: Pt[]; borrowUsdt: Pt[]; ticks: { block: number; ts: number }[] }

function e3Series(inp: E3Inputs): E3Series {
  const startTs = E3_CHAIN_ANCHORS.exploit.ts;
  const util = [...loadChainTable('e3', 'usdc_utilization')].sort((a, b) => a.block - b.block);
  const rs = loadChainTable('e3', 'reserve_state');
  const usdcRows = rs.filter((r) => r.venue_id === E3_AAVE_USDC_VENUE).slice().sort((a, b) => a.block - b.block);
  const usdtRows = rs.filter((r) => r.venue_id === E3_AAVE_USDT_VENUE).slice().sort((a, b) => a.block - b.block);
  const venue: Pt[] = [];
  const excess: Pt[] = [];
  const u: Pt[] = [];
  const bU: Pt[] = [];
  const bT: Pt[] = [];
  for (const tk of inp.ticks) {
    const t = tk.ts - startTs;
    const row = atOrBefore(util, tk.block);
    if (!row) throw new Error(`build-presets: no Core USDC state at block ${tk.block}`);
    venue.push({ t, usd: units(row.vub_raw, E3_USDC_DECIMALS) });
    excess.push({ t, usd: inp.b1Excess(tk.block) });
    u.push({ t, u: row.utilization });
    const ru = atOrBefore(usdcRows, tk.block);
    const rt = atOrBefore(usdtRows, tk.block);
    if (ru) bU.push({ t, aprPct: ru.borrow_rate * 100 });
    if (rt) bT.push({ t, aprPct: rt.borrow_rate * 100 });
  }
  return { venue, excess, util: u, borrowUsdc: dedupe(bU, 'aprPct'), borrowUsdt: dedupe(bT, 'aprPct'), ticks: inp.ticks };
}

/** Aave's price of a basket over its debt, relative to the start: legs at USDT/USD × their NAV ratio (CAPO adapters), debt at its oracle. */
function aaveRatioPath(inp: E3Inputs, basket: readonly E3Basket[], debt: 'USDC' | 'USDT'): Pt[] {
  const startTs = E3_CHAIN_ANCHORS.exploit.ts;
  const step = (s: { ts: number[]; px: number[] }, ts: number): number => {
    let v = s.px[0]!;
    for (let i = 0; i < s.ts.length && s.ts[i]! <= ts; i++) v = s.px[i]!;
    return v;
  };
  const usdt0 = step(inp.usdtOracle, startTs);
  const debtOracle = debt === 'USDC' ? inp.usdcOracle : inp.usdtOracle;
  const debt0 = step(debtOracle, startTs);
  const tot = basket.reduce((a, b) => a + b.usd, 0);
  return inp.ticks.map((tk) => {
    const usdtR = step(inp.usdtOracle, tk.ts) / usdt0;
    let num = 0;
    for (const b of basket) num += b.usd * usdtR * legNavRatio(b, inp.marks, tk.ts);
    return { t: tk.ts - startTs, pxRatio: num / tot / (step(debtOracle, tk.ts) / debt0) };
  });
}

function e3Presets(): Preset[] {
  const inp = loadE3Inputs();
  const ser = e3Series(inp);
  const startTs = E3_CHAIN_ANCHORS.exploit.ts;
  const anchor = { block: E3_CHAIN_ANCHORS.exploit.block, ts: startTs, iso: iso(startTs), what: 'EV-3 start: the rsETH exploit block (E3_CHAIN_ANCHORS.exploit)' };
  const lockT = inp.fullLock ? inp.fullLock.ts - startTs : null;
  const emodes = loadChainTable('e3', 'emodes_start');
  const em = (id: number): { lt: number; bonus: number; label: string } => {
    const e = emodes.find((x) => x.id === id);
    if (!e) throw new Error(`build-presets: no Aave e-mode ${id}`);
    return { lt: e.lt_bps / 10_000, bonus: e.bonus_bps / 10_000, label: e.label };
  };
  const aaveFee = (() => {
    const p = loadChainTable('e1', 'aave_params').find((x) => x.symbol === 'sUSDe');
    return p ? p.liquidation_protocol_fee_bps / 10_000 : 0.1;
  })();
  const membranePath = (basket: E3Basket[]): Pt[] => basketPath(inp, basket).ticks.map((t) => ({ t: t.ts - startTs, pxRatio: t.collateralPx }));
  const venueMin = Math.min(...ser.venue.map((p) => p.usd));
  const maxU = Math.max(...ser.util.map((p) => p.u));
  const lockHours = ser.util.filter((p) => p.u >= 0.999).length;
  const sources = [
    src('e3', 'underlying_prices', 'every 25th block of the window: the deepest Curve USDe pool mid and the vault rates (sUSDe convertToAssets, …)',
      'pxRatio = the membrane_core oracle (spec §8.2): NAV ratio × the 3,600 s TWAP of the USDe mid over its start value, at the dataset\'s hourly E3 ticks (src/replay/e3.ts basketPath)'),
    src('e3', 'usdc_utilization', 'Aave Core USDC, every state-changing block', 'venue.series: virtualUnderlyingBalance at the end of the latest state-changing block at or before each hourly tick (what the fill rule back reads)'),
    src('e3', 'reserve_state', 'Core USDC (grid + event rows) and USDT (hourly)', 'venue.probeExcessUsd: USDC.balanceOf(aToken) − virtualUnderlyingBalance at the latest row ≤ the tick (the B1 probe view, e3.ts b1Excess); incumbent oracle (oracle_px_usd) and borrow APR'),
    src('e3', 'emodes_start', 'the e-mode of each preset\'s collateral', 'incumbent.aave lt / bonus'),
    src('e1', 'aave_params', 'symbol = sUSDe', `incumbent.aave.protocolFee = ${aaveFee} (liquidation_protocol_fee_bps; read at the E1 block, the E3 pull does not carry it)`),
  ];
  const common = [
    `Core USDC utilization reached ≥ 99.9% at ${inp.fullLock ? iso(inp.fullLock.ts) : 'n/a'} (block ${inp.fullLock?.block ?? 'n/a'}); ${lockHours} of the ${ser.util.length} hourly ticks sit at ≥ 99.9%; the lowest hourly virtualUnderlyingBalance is $${(venueMin / 1e6).toFixed(2)}M (max utilization ${(maxU * 100).toFixed(3)}%).`,
    'At 100% utilization the DV\'s Aave view is 0 and an over-sized withdraw pays $0 (DeploymentVaultAaveV3.sol:43-56, B1); recall then comes from the DeploymentVault\'s idle USDC (2.5% of P by default) and the CuratorVault\'s own idle, not from Aave.',
    `Sale: a constant ${(E3_SALE_DISCOUNT_PROXY * 100).toFixed(1)}% discount (src/replay/e3.ts E3_SALE_DISCOUNT_PROXY, bound_best; the dataset's worst side is ${(E3_SALE_DISCOUNT_WORST * 100).toFixed(0)}%): no USDe depth curve is pulled for E3.`,
    `Clock: the dataset's hourly E3 ticks (E3_TICK_STEP_S = ${E3_TICK_STEP_S}), k_first ${E3_K_FIRST_S[0]} s, k_exp ${E3_K_EXP_S[0]} s; the venue and oracle values hold through each hour.`,
    'The Membrane oracle (membrane_core) reads the Curve USDe price; Aave priced USDe at Chainlink USDT/USD and sUSDe at USDT/USD × its exchange rate, so the incumbent path (price.incumbentPath) did not see the USDe market moves.',
  ];
  const venueInput = { series: ser.venue, probeExcessUsd: ser.excess };
  const clockInput = { tickS: 0, anchorTs: startTs };
  const keeperInput = { kFirstS: E3_K_FIRST_S[0]!, kExpS: E3_K_EXP_S[0]! };
  const saleInput = { discountPct: E3_SALE_DISCOUNT_PROXY * 100 };
  const pure = (symbol: string): E3Basket[] => [{ symbol, usd: 1, maturityTs: null, discount0: 0 }];
  const out: Preset[] = [];
  const mk = (id: string, label: string, basket: E3Basket[], emodeId: number, debt: 'USDC' | 'USDT', summary: string, example: Preset['example'], extraNotes: string[] = [], hyp = false,
    transform?: (p: Pt[]) => Pt[], venueOverride?: Record<string, unknown>): Preset => {
    const e = em(emodeId);
    let mp = membranePath(basket);
    let ip = aaveRatioPath(inp, basket, debt);
    if (transform) { mp = transform(mp); ip = transform(ip); }
    return {
      id, label, event: 'EV-3', hypothetical: hyp, anchor, summary,
      input: {
        price: { path: mp, incumbentPath: ip }, venue: venueOverride ?? venueInput, sale: saleInput, keeper: keeperInput, clock: clockInput,
        incumbent: { morpho: false, aave: { lt: e.lt, bonus: e.bonus, protocolFee: aaveFee }, borrowAprPct: debt === 'USDC' ? ser.borrowUsdc : ser.borrowUsdt },
      },
      example, sources, notes: [...extraNotes, `Incumbent: Aave e-mode ${emodeId} "${e.label}" (LT ${e.lt}, bonus ${e.bonus}), debt ${debt} at the observed Core ${debt} borrow APR.`, ...common],
      context: { utilizationHourly: dedupe(ser.util, 'u'), fullLock: inp.fullLock ? { t: lockT, block: inp.fullLock.block } : null },
    };
  };
  const usdeMin = Math.min(...membranePath(pure('USDe')).map((p) => p.pxRatio));
  out.push(mk('E3-USDe', 'E3 · USDe collateral, Aave Core USDC venue in the lock', pure('USDe'), 11, 'USDC',
    'USDe priced by the membrane_core oracle through the 21.3-day E3 window, recall through a CuratorVault → DeploymentVault → Aave Core USDC while Core USDC sat at ~100% utilization.',
    { collateralUsd: 1_000_000, ltv: breachingLtv(0.9, usdeMin), windowClass: 'delayed_w04', M: 0.9, note: `A $1M USDe position on M = 0.90 whose start the USDe TWAP low (${((1 - usdeMin) * 100).toFixed(3)}% below the start) takes above M.` }));
  const susdeMin = Math.min(...membranePath(pure('sUSDe')).map((p) => p.pxRatio));
  out.push(mk('E3-sUSDe', 'E3 · sUSDe collateral, Aave Core USDC venue in the lock', pure('sUSDe'), 2, 'USDC',
    'sUSDe (vault rate × the USDe TWAP) through the E3 window, recall through Aave Core USDC in the lock.',
    { collateralUsd: 1_000_000, ltv: breachingLtv(0.9, susdeMin), windowClass: 'delayed_w04', M: 0.9, note: 'A $1M sUSDe position on M = 0.90; the sUSDe exchange rate rises through the window, so it breaches only near the start.' }));
  // The two members whose counterparts called in the dataset (delayed_w04 M = 0.90, same_ltv; spec §11 step 3: C = equity, L = their LTV, P = D).
  const callers = inp.subjects.filter((s) => {
    if (!(s.chain.ltv <= 0.9)) return false;
    let mx = 0;
    for (const t of inp.ticks) mx = Math.max(mx, s.chain.ltv / basketRatio(s.basket, inp.marks, t.ts, 'oracle'));
    return mx > 0.9;
  }).sort((a, b) => b.equityUsd - a.equityUsd);
  for (const s of callers) {
    const sym = s.basket.map((b) => b.symbol).join('+');
    const debt = s.usdcDebt >= s.usdtDebt ? 'USDC' : 'USDT';
    const mp = membranePath(s.basket);
    const tMax = mp.reduce((a, p) => (s.chain.ltv / p.pxRatio > s.chain.ltv / a.pxRatio ? p : a), mp[0]!);
    out.push(mk(`E3-member-${sym.replace(/[^A-Za-z0-9+]/g, '')}`, `E3 · the ${sym} loop whose counterpart called (delayed 0.90, same LTV)`, s.basket, s.chain.emode_id, debt,
      `The Aave loop ${s.key.slice(-8)} (salted hash, dev salt) whose Membrane counterpart breaches M = 0.90 in E3 (spec §11 step 3: collateral = its equity, the same LTV, P = D). Its basket path and Aave's own oracle path.`,
      { collateralUsd: s.equityUsd, ltv: s.chain.ltv, windowClass: 'delayed_w04', M: 0.9,
        note: `Equity ${s.equityUsd.toFixed(2)} USD as collateral at L0 ${s.chain.ltv.toFixed(6)} (${((0.9 - s.chain.ltv) * 100).toFixed(4)} pp below M); highest LTV on the path ${(s.chain.ltv / tMax.pxRatio).toFixed(6)} at ${iso(startTs + tMax.t)}.` },
      [`Basket at the start: ${s.basket.map((b) => `${b.symbol} $${Math.round(b.usd).toLocaleString('en-US')}`).join(', ')}; Aave account LT ${s.row.lltv_or_lt}.`]));
  }
  // Hypothetical stresses.
  const drop = (pct: number) => (p: Pt[]): Pt[] => p.map((x) => (lockT !== null && x.t >= lockT ? { ...x, pxRatio: x.pxRatio * (1 - pct / 100) } : x));
  out.push(mk('E3-stress-USDe-3pct-at-lock', 'E3 · HYPOTHETICAL: the lock plus a 3% USDe drop at the full lock', pure('USDe'), 11, 'USDC',
    'HYPOTHETICAL stress: the observed E3 venue (Core USDC in the lock, the B1 view) with the USD collateral 3% lower from the first ≥ 99.9% utilization block on, on both the Membrane and the Aave path. No such drop happened in E3 (the USDe TWAP stayed within −0.109% … +0.034%).',
    { collateralUsd: 1_000_000, ltv: 0.88, windowClass: 'delayed_w04', M: 0.9, note: 'A $1M USDe position at L0 0.88 on M = 0.90: the 3% drop takes it to about 0.907, above M, while Core USDC is locked.' },
    ['Hypothetical: the 3% drop is applied to both price paths from the full-lock tick on; the venue, the B1 view and the borrow rate are the observed ones.'], true, drop(3)));
  out.push(mk('E3-stress-frozen-3pct', 'E3 · HYPOTHETICAL: Core USDC pays $0 and a 3% USDe drop at the full lock', pure('USDe'), 11, 'USDC',
    'HYPOTHETICAL stress: as the 3% stress, but the external venue pays nothing at any time, so recall draws only on the DeploymentVault and CuratorVault buffers.',
    { collateralUsd: 1_000_000, ltv: 0.88, windowClass: 'delayed_w04', M: 0.9, note: 'The same position: with the venue at $0, the DV idle USDC (2.5% of P) must cover R_cure for the call to cure.' },
    ['Hypothetical: venue liquidity $0 throughout; the observed Core USDC never fell to $0 of virtualUnderlyingBalance.'], true, drop(3), { liquidUsd: 0 }));
  return out;
}

// =====================================================================================================================
// E1: Oct 10 2025
// =====================================================================================================================

function e1Presets(): Preset[] {
  const t0 = E1_CHAIN_ANCHORS.start;
  const end = E1_CHAIN_ANCHORS.end;
  const anchor = { block: t0.block, ts: t0.ts, iso: iso(t0.ts), what: 'EV-1 start (E1_CHAIN_ANCHORS.start)' };
  const blocks = loadChainTable('e1', 'blocks');
  const tsOf = new Map(blocks.map((b) => [b.block, b.ts]));
  const oracle = '0xe47e36457d0cf83a74ae1e45382b7a044f7abd99';
  const reads = E1M_BLOCK_READS[oracle];
  if (!reads) throw new Error('build-presets: no E1 per-block reads');
  const scale = 10n ** 24n; // ORACLE_PRICE_SCALE 1e36 × 10^(loan 6 − collateral 18)
  const pxOf = (raw: string): number => Number(BigInt(raw) * 10n ** 12n / scale) / 1e12;
  const p0 = pxOf(reads.runs[0]!.price_raw);
  const susde: Pt[] = [];
  for (const run of reads.runs) {
    if (run.block > end.block) continue;
    const ts = tsOf.get(run.block);
    if (ts === undefined) throw new Error(`build-presets: no timestamp for E1 block ${run.block}`);
    susde.push({ t: ts - t0.ts, pxRatio: pxOf(run.price_raw) / p0 });
  }
  const mkts = loadChainTable('e1', 'morpho_markets');
  const mkt = mkts.find((m) => m.oracle.toLowerCase() === oracle && m.collateral_symbol === 'sUSDe' && m.loan_symbol === 'USDT');
  if (!mkt) throw new Error('build-presets: no sUSDe/USDT market for the E1 oracle');
  const susdeMin = Math.min(...susde.map((p) => p.pxRatio));
  const horizon = end.ts - t0.ts;
  // The looper's start position (E1M_START_READS, read on chain at the EV-1 start block): the largest borrow in the market.
  const mr = E1M_START_READS.markets[mkt.id];
  if (!mr) throw new Error('build-presets: no E1 start read for the sUSDe/USDT market');
  const posKey = Object.keys(E1M_START_READS.positions)
    .sort((a, b) => (BigInt(E1M_START_READS.positions[b]!.borrowShares) > BigInt(E1M_START_READS.positions[a]!.borrowShares) ? 1 : -1))[0]!;
  const pr = E1M_START_READS.positions[posKey]!;
  const debtUsd = Number(toAssetsUp(BigInt(pr.borrowShares), BigInt(mr.totalBorrowAssets), BigInt(mr.totalBorrowShares))) / 10 ** mkt.loan_decimals;
  const collUsd = (Number(BigInt(pr.collateral) / 10n ** 6n) / 10 ** (mkt.collateral_decimals - 6)) * p0;
  const looperLtv = debtUsd / collUsd;
  const looperEquity = collUsd - debtUsd;
  const sUSDeSources = [
    { table: 'src/replay/e1morpho.ts E1M_BLOCK_READS', sha256: reads.sha256, filter: `oracle ${oracle} price() at every block ${reads.fromBlock} … ${end.block}`, reduction: 'pxRatio = price / price at the EV-1 start; a run holds until the next run (run-length form, checked by the build against every grid sample)' },
    src('e1', 'blocks', 'blocks in EV-1', 'timestamp of each run\'s first block'),
    src('e1', 'morpho_markets', `oracle = ${oracle}, sUSDe/USDT`, `incumbent.morpho.lltv = ${mkt.lltv}`),
    { table: 'src/replay/e1morpho.ts E1M_START_READS', sha256: null, filter: `market ${mkt.id}, the largest borrow position at block ${E1M_START_READS.block}`,
      reduction: 'example: debt = toAssetsUp(borrowShares) at the stored market totals (E1M_DEBT_BASIS), collateral at the oracle start price; collateralUsd = equity, ltv = debt / collateral' },
  ];
  // ETH/USD Chainlink rounds.
  const rounds = loadChainTable('e1', 'chainlink_rounds').filter((r) => r.feed === 'ETH / USD').slice().sort((a, b) => a.block - b.block || a.log_index - b.log_index);
  const before = rounds.filter((r) => r.ts <= t0.ts);
  const start = before[before.length - 1];
  if (!start) throw new Error('build-presets: no ETH/USD round at or before the EV-1 start');
  const eth: Pt[] = [{ t: 0, pxRatio: 1 }];
  for (const r of rounds) if (r.ts > t0.ts && r.ts <= end.ts) eth.push({ t: r.ts - t0.ts, pxRatio: r.answer / start.answer });
  const ethPts = dedupe(eth, 'pxRatio');
  const ethMin = Math.min(...ethPts.map((p) => p.pxRatio));
  const weth = loadChainTable('e1', 'aave_params').find((x) => x.symbol === 'WETH');
  if (!weth) throw new Error('build-presets: no WETH Aave params');
  const ethSources = [
    src('e1', 'chainlink_rounds', `feed = "ETH / USD", rounds landed in EV-1 (and the last one before it, round ${start.round_id})`, 'pxRatio = answer / the answer in force at the EV-1 start, from each round\'s block timestamp'),
    src('e1', 'aave_params', 'symbol = WETH', `incumbent.aave: LT ${weth.lt_bps / 10_000}, bonus ${weth.liquidation_bonus_bps / 10_000}, protocol fee ${weth.liquidation_protocol_fee_bps / 10_000}`),
  ];
  const noVenue = 'No recall venue was pulled for E1 (the dataset runs E = 0 there): give venue yourself. Without it the venue is unlimited and recall is bound only by the probe haircut and P.';
  const ethInc = { morpho: false, aave: { lt: weth.lt_bps / 10_000, bonus: weth.liquidation_bonus_bps / 10_000, protocolFee: weth.liquidation_protocol_fee_bps / 10_000 } };
  return [
    {
      id: 'E1-sUSDe-USDT', label: 'E1 · sUSDe/USDT Morpho market oracle, every block', event: 'EV-1', hypothetical: false, anchor,
      summary: 'The sUSDe/USDT (LLTV 0.915) Morpho market oracle\'s price() at every block of EV-1 (Oct 10 2025 20:00Z – Oct 11 06:03Z): the market where the one USD looper was liquidated.',
      input: { price: { path: susde }, sale: { discountPct: 0 }, keeper: { kFirstS: 12, kExpS: 12 }, clock: { tickS: 12, horizonS: horizon, anchorTs: t0.ts },
        incumbent: { morpho: { lltv: mkt.lltv }, aave: false } },
      example: { collateralUsd: looperEquity, ltv: looperLtv, windowClass: 'no_delay', M: mkt.lltv, deployedUsd: 0,
        note: `The dataset's E1 line point for the one sUSDe/USDT looper (spec §11 step 3: collateral = its equity ${looperEquity.toFixed(2)} USD, its LTV ${looperLtv.toFixed(6)}, M = LLTV ${mkt.lltv}, no_delay, E = 0: no recall). The dataset row sells $5,285 at 22:04:35Z with $82 of fees, landing LTV 0.8903 (data/RESULTS.md, E1 Morpho). The incumbent here liquidates this equity-sized position, not the $${Math.round(collUsd).toLocaleString('en-US')} loop the chain liquidated.` },
      sources: sUSDeSources,
      notes: [`The oracle's low is ${((1 - susdeMin) * 100).toFixed(3)}% below its EV-1 start value.`, 'Sale at the oracle value, 0% discount (the dataset\'s E1 sale, census parity, bound_best).', noVenue,
        'clock.tickS = 12: one tick per block, as the dataset\'s E1 Morpho replays.'],
    },
    {
      id: 'E1-ETH-USD', label: 'E1 · Chainlink ETH/USD through the Oct 10 crash', event: 'EV-1', hypothetical: false, anchor,
      summary: 'Chainlink ETH/USD rounds through EV-1, for a volatile-collateral position (WETH on Aave is the incumbent).',
      input: { price: { path: ethPts }, keeper: { kFirstS: 12, kExpS: 12 }, clock: { tickS: 12, horizonS: horizon, anchorTs: t0.ts }, incumbent: ethInc },
      example: { collateralUsd: 1_000_000, ltv: breachingLtv(0.8, ethMin), windowClass: 'delayed_w04', M: 0.8,
        note: 'A $1M ETH-collateral position on the owner-path delayed line at 0.80 (the WETH placeholder temp_ltv, spec §3.1) whose start the crash takes above M.' },
      sources: ethSources,
      notes: [`ETH/USD fell ${((1 - ethMin) * 100).toFixed(2)}% below its EV-1 start value at the low.`, noVenue, 'Sale discount: the default 0.5% unless you set it (no ETH depth is pulled).'],
    },
    {
      id: 'E1-stress-ETH-frozen-venue', label: 'E1 · HYPOTHETICAL: ETH/USD crash with the venue paying $0', event: 'EV-1', hypothetical: true, anchor,
      summary: 'HYPOTHETICAL stress: the observed ETH/USD path with an external venue that pays nothing, so recall draws only on the DeploymentVault buffers.',
      input: { price: { path: ethPts }, venue: { liquidUsd: 0 }, keeper: { kFirstS: 12, kExpS: 12 }, clock: { tickS: 12, horizonS: horizon, anchorTs: t0.ts }, incumbent: ethInc },
      example: { collateralUsd: 1_000_000, ltv: breachingLtv(0.8, ethMin), windowClass: 'delayed_w04', M: 0.8, note: 'The same position as E1-ETH-USD.' },
      sources: ethSources,
      notes: ['Hypothetical: no venue data exists for E1; a frozen venue is a stress, not an observation.'],
    },
  ];
}

// =====================================================================================================================

export function buildPresets(): PresetsFile {
  const { series, presets } = extractSeries([...e4Presets(), ...e3Presets(), ...e1Presets()]);
  return {
    schema: PRESETS_SCHEMA,
    builtBy: 'research/recall-dataset/estimator/build-presets.ts (committed tables only, no RPC)',
    codeBase: 'Membrane runs on master 32056e97 (or a carry line: master 32056e97 liquidation with the Carry 236cdf97 return leg; not one system on any branch yet)',
    claim: 'Each preset is an observed scenario reduced to estimator inputs, or a labelled HYPOTHETICAL stress. Events are scenarios, not probabilities.',
    reading: 'Pass the parsed file to estimator.js resolvePresets(), then estimate(withPreset(preset, { collateralUsd, ltv, windowClass, M, ... })). t is seconds from the preset anchor; pxRatio is the oracle price over its value at t = 0; usd is held until the next point.',
    series, presets,
  };
}

/** JSON with one point per line inside arrays of points, so diffs stay readable. */
export function stringifyPresets(f: PresetsFile): string {
  const enc = (v: unknown, ind: string): string => {
    if (Array.isArray(v)) {
      if (v.length === 0) return '[]';
      const flat = v.every((x) => x === null || typeof x !== 'object' || (!Array.isArray(x) && Object.values(x as object).every((y) => y === null || typeof y !== 'object')));
      if (flat) return `[\n${v.map((x) => `${ind}  ${JSON.stringify(x)}`).join(',\n')}\n${ind}]`;
      return `[\n${v.map((x) => `${ind}  ${enc(x, `${ind}  `)}`).join(',\n')}\n${ind}]`;
    }
    if (v !== null && typeof v === 'object') {
      const es = Object.entries(v as Record<string, unknown>).filter(([, x]) => x !== undefined);
      if (es.length === 0) return '{}';
      return `{\n${es.map(([k, x]) => `${ind}  ${JSON.stringify(k)}: ${enc(x, `${ind}  `)}`).join(',\n')}\n${ind}}`;
    }
    return JSON.stringify(v);
  };
  return `${enc(f, '')}\n`;
}

function main(): void {
  const text = stringifyPresets(buildPresets());
  if (process.argv.includes('--check')) {
    const cur = readFileSync(PRESETS_PATH, 'utf8');
    if (cur !== text) { console.error('estimator/presets.json is stale: run node --experimental-strip-types estimator/build-presets.ts'); process.exit(1); }
    console.log('estimator/presets.json is current');
    return;
  }
  writeFileSync(PRESETS_PATH, text);
  const n = JSON.parse(text).presets.length;
  console.log(`wrote ${PRESETS_PATH} (${n} presets, ${(text.length / 1024).toFixed(0)} KiB)`);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) main();
