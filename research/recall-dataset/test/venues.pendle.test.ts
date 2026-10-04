// Pendle V2 AMM math (pendle-core-v2-public@87685c89d0 MarketMathCore.sol). Two kinds of check:
//  1. Hand-derived: a stated market state whose expected numbers were computed step by step from the source formulas
//     (values in comments). The cache holds no Swap amounts or market reserves for E4 (Wamia's attack-receipts.json has
//     log addresses and counts only), so no swap is replayed against chain output here.
//  2. Real-data identity: Wamia's E4 replay (.cache/wamia @ f54a161) logs each step's implied yield, read from
//     `_storage().lastLnImpliedRate`, and the PT spot price. The exchange-rate identity PT = e^{−ln·τ/yr} must reproduce
//     every logged price with the market's expiry (2026-12-10T00:00Z, config/addresses.json).
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, existsSync } from 'node:fs';
import {
  pendlePreCompute, pendleMidRate, swapExactPtForSy, swapSyForExactPt, pendleDepthAtSlippage, pendleDepthBySearch,
  pendleSlippageForSale, pendleMaxPtSale, pendleDepthModel, ptPriceFromLnImpliedRate, impliedApy, PendleRevertError,
  PENDLE_MAX_MARKET_PROPORTION,
} from '../src/venues/pendle.ts';
import type { PendleMarketState } from '../src/venues/pendle.ts';
import { SECONDS_PER_YEAR } from '../src/venues/math.ts';

const close = (a: number, b: number, tol = 1e-10) => assert.ok(Math.abs(a - b) <= tol * Math.max(1, Math.abs(b)), `${a} != ${b}`);

// τ = 0.25 yr; 1,000,000 PT; 900,000 SY at index 1.1 (990,000 asset); scalarRoot 10; implied 10% (ln 1.1);
// lnFeeRateRoot 0.001; reserveFeePercent 80.
const T0 = 1_700_000_000;
const m: PendleMarketState = {
  totalPt: 1_000_000, totalSy: 900_000, scalarRoot: 10, expiry: T0 + 0.25 * SECONDS_PER_YEAR,
  lnFeeRateRoot: 0.001, reserveFeePercent: 80, lastLnImpliedRate: Math.log(1.1), pyIndex: 1.1,
};

describe('exchange-rate identities', () => {
  it('rateScalar = scalarRoot·yr/τ = 40; ρ(0) = e^{ln(1.1)·0.25} = 1.1^0.25 by construction of rateAnchor', () => {
    const c = pendlePreCompute(m, T0);
    close(c.rateScalar, 40);
    close(c.totalAsset, 990_000);
    close(pendleMidRate(m, T0), Math.pow(1.1, 0.25), 1e-14);
    close(c.rateAnchor, 1.0238624306881077);   // ρ0 − logit(1e6/1.99e6)/40
    close(c.feeRate, Math.exp(0.001 * 0.25));
  });
  it('PT price = 1/ρ(0) = (1 + APY)^(−τ)', () => {
    close(ptPriceFromLnImpliedRate(Math.log(1.1), 0.25 * SECONDS_PER_YEAR), Math.pow(1.1, -0.25), 1e-15);
    close(impliedApy(Math.log(1.1)), 0.1, 1e-15);
  });
});

describe('swapExactPtForSy (sell 10,000 PT)', () => {
  const t = swapExactPtForSy(m, 10_000, T0);
  it('executes the whole trade at ρ(x) of the post-trade proportion: ρ = 1.0246162566423749', () => {
    close(t.preFeeExchangeRate, 1.0246162566423749);
  });
  it('fee = A·(φ − 1)/φ with A = x/ρ(x); net asset = A/φ', () => {
    close(t.feeAsset, 2.439632896545849);
    close(t.netAssetToAccount, 9757.311820559391);
    close(t.netSyToAccount, 8870.28347323581);
    close(t.netSyToReserve, 1.7742784702151628);  // fee · 80/100 / index
  });
  it('writes reserves and the new lastLnImpliedRate from the same anchor (selling PT raises the yield)', () => {
    close(t.after.totalPt, 1_010_000);
    close(t.after.totalSy, 900_000 - 8870.28347323581 - 1.7742784702151628);
    close(t.after.lastLnImpliedRate, 0.09724866300635632);
    assert.ok(impliedApy(t.after.lastLnImpliedRate) > 0.1);
  });
  it('buying PT back pays more than selling it got (fee both ways)', () => {
    const b = swapSyForExactPt(t.after, 10_000, T0);
    assert.ok(-b.netSyToAccount > t.netSyToAccount);
  });
});

describe('depth at slippage (spec §6.2 closed form)', () => {
  it('mid, 50 bps: x* = 96,932.63 PT; the exact trade at x* slips exactly 50 bps', () => {
    const d = pendleDepthAtSlippage(m, T0, 0.005, 'mid', 1);
    close(d.ptIn, 96932.6276134376, 1e-9);
    close(d.assetOut, 94177.00935293095, 1e-9);
    close(d.proceedsUsdAtLimit, d.assetOut, 1e-9);          // x*·(1 − s)/ρ(0): the spec's mid dollars
    close(pendleSlippageForSale(m, T0, d.ptIn, 'mid'), 0.005, 1e-9);
    assert.equal(d.proxy, 'bound_worst');
  });
  it('closed form = exact-trade search', () => {
    for (const s of [0.001, 0.005, 0.02]) close(pendleDepthAtSlippage(m, T0, s, 'mid', 1).ptIn, pendleDepthBySearch(m, T0, s, 'mid'), 1e-8);
  });
  it('x* = 0 when s ≤ 1 − 1/φ (the fee alone exceeds it)', () => {
    const sMin = 1 - 1 / Math.exp(0.001 * 0.25);
    assert.equal(pendleDepthAtSlippage(m, T0, sMin * 0.99, 'mid', 1).ptIn, 0);
    assert.ok(pendleDepthAtSlippage(m, T0, sMin * 1.01, 'mid', 1).ptIn > 0);
  });
  it('NAV reference: ρ*_nav = 1/((1 − s)φπ_nav); at π_nav = 0.97, s = 50 bps → x* = 229,072.99, usd = x*(1 − s)π_nav', () => {
    const d = pendleDepthAtSlippage(m, T0, 0.005, 'nav', 1, 0.97);
    close(d.ptIn, 229072.99170240806, 1e-9);
    close(d.usdAtRef, 229072.99170240806 * 0.97, 1e-9);
    close(d.proceedsUsdAtLimit, 221089.79794157913, 1e-9);   // x*·(1 − s)·π_nav
    close(d.assetOut, d.proceedsUsdAtLimit, 1e-9);          // at x* the trade nets exactly the limit
    close(pendleSlippageForSale(m, T0, d.ptIn, 'nav', 0.97), 0.005, 1e-9);
    // NAV above the market: no depth at 50 bps when ρ(0) > ρ*_nav
    assert.equal(pendleDepthAtSlippage(m, T0, 0.005, 'nav', 1, 1.0).ptIn, 0);
  });
  it('0.96 max proportion: x_max = 0.96·1.99M − 1M = 910,400; beyond it the AMM reverts', () => {
    close(pendleMaxPtSale(m, T0), 910_400);
    const d = pendleDepthAtSlippage(m, T0, 0.5, 'mid', 1);
    assert.equal(d.clippedAtMaxProportion, true);
    close(d.ptIn, 910_400);
    assert.ok(0.96 === PENDLE_MAX_MARKET_PROPORTION);
    assert.throws(() => swapExactPtForSy(m, 910_401, T0), (e: unknown) => e instanceof PendleRevertError && e.reason === 'MarketProportionTooHigh');
  });
  it('expired market reverts', () => {
    assert.throws(() => swapExactPtForSy(m, 1, m.expiry), (e: unknown) => e instanceof PendleRevertError && e.reason === 'MarketExpired');
  });
  it('as a DepthModel: depthAt(slippageFor(usd)) round-trips; above the cap slippageFor is null', () => {
    const dm = pendleDepthModel('pt-test', m, T0, 'mid', 1);
    const usd = 50_000 / pendleMidRate(m, T0);
    const s = dm.slippageFor(usd)!;
    close(dm.depthAt(s * 1e4), usd, 1e-7);
    assert.equal(dm.slippageFor(1e9), null);
  });
});

describe('Wamia E4 replay: implied yield ↔ PT spot identity on every logged step', () => {
  const root = new URL('../.cache/wamia/', import.meta.url);
  const files = ['fixtures/pilot-pendle-timeseries.json', 'results/baseline-historical/timeseries.json'];
  const have = files.every((f) => existsSync(new URL(f, root)));
  const EXPIRY = Date.UTC(2026, 11, 10) / 1000; // PT-reUSD-10DEC2026, config/addresses.json pendle.expiry
  it('timeseries steps reproduce ptSpotPrice from lastLnImpliedRate to 1e-12', { skip: have ? false : 'Wamia cache not fetched (scripts/fetch-sources.sh)' }, () => {
    const pilot = JSON.parse(readFileSync(new URL(files[0], root), 'utf8')) as { impliedYield: number; ptSpotPrice: number }[];
    const hist = JSON.parse(readFileSync(new URL(files[1], root), 'utf8')) as { timestamp: number; impliedYield: number; ptSpotPrice: number }[];
    // The pilot file has fork block numbers and no timestamps; pair each pilot step with the first replay step that logged
    // the same implied yield (the same swap; later idle ticks repeat the yield at later timestamps) and use its timestamp.
    const tsByYield = new Map<number, number>();
    for (const h of hist) if (!tsByYield.has(h.impliedYield)) tsByYield.set(h.impliedYield, h.timestamp);
    let n = 0;
    let pairedPilot = 0;
    for (const h of hist) {
      close(ptPriceFromLnImpliedRate(Math.log(1 + h.impliedYield), EXPIRY - h.timestamp), h.ptSpotPrice, 1e-12);
      n++;
    }
    for (const p of pilot) {
      const ts = tsByYield.get(p.impliedYield);
      if (ts === undefined) continue;
      pairedPilot++;
      close(ptPriceFromLnImpliedRate(Math.log(1 + p.impliedYield), EXPIRY - ts), p.ptSpotPrice, 1e-12);
      n++;
    }
    assert.ok(n > 20, `only ${n} steps checked`);
    assert.ok(pairedPilot >= 10, `only ${pairedPilot} pilot steps paired`);
  });
});
