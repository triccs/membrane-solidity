// E3 runner (src/replay/e3.ts) on the chain pull: pure USD loops on Aave v3 Core, their incumbent rows on the observed
// borrow index, the membrane_core basket path, and Membrane rows over the Aave Core USDC and steakUSDC venues.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  E3_AAVE_USDC_VENUE, E3_END, E3_K_FIRST_S, E3_RELEASE_GRID, E3_START, E3_STEAK_VENUE, E3_UNDERLYING_TWAP_S, basketPath, basketRatio, e3CalmPoints,
  e3IncumbentRows, e3Marks, e3OraclePathRows, e3PairingFamilyKey, e3RateDrift, expandE3Grid, isE3UsdFamily, legNavRatio, loadE3Inputs, runE3Cells, underlyingRatio,
} from '../src/replay/e3.ts';
import { twap } from '../src/replay/paths.ts';
import { RATE_VARIANTS, variantKey } from '../src/replay/rates.ts';
import { loadChainTable } from '../src/sources/chain.ts';

test('collateral leg marks: vault NAV from the pulled rate, a PT accretes linearly to par, the oracle adds the USDe TWAP', () => {
  // two samples: sUSDe rate 1.0 → 1.1, the USDe mid 1.0 → 0.9 at t = 10,000 (the oracle's 3,600 s TWAP lags it)
  const m = e3Marks([{ ts: 0, usde_usd_mid: 1, vault_rates: { sUSDe: 1 } }, { ts: 10_000, usde_usd_mid: 0.9, vault_rates: { sUSDe: 1.1 } }], 5_000);
  assert.equal(legNavRatio({ symbol: 'USDe', usd: 1, maturityTs: null, discount0: 0 }, m, 20_000), 1);
  assert.ok(Math.abs(legNavRatio({ symbol: 'sUSDe', usd: 1, maturityTs: null, discount0: 0 }, m, 20_000) - 1.1) < 1e-12);
  const pt = { symbol: 'PT-x', usd: 1, maturityTs: 5_100, discount0: 0.02 };
  assert.ok(Math.abs(legNavRatio(pt, m, 5_100) - 1 / 0.98) < 1e-12);
  assert.ok(Math.abs(legNavRatio(pt, m, 5_050) - 0.99 / 0.98) < 1e-12);
  // the USDe leg follows the 3,600 s TWAP (spec §8.2): half the hour at 0.9 → 0.95; a USDT / DAI underlying stays at $1
  assert.ok(Math.abs(underlyingRatio('USDe', m, 11_800) - 0.95) < 1e-12);
  assert.ok(Math.abs(underlyingRatio('sUSDe', m, 13_600) - 0.9) < 1e-12);
  assert.equal(underlyingRatio('syrupUSDT', m, 13_600), 1);
  const basket = [{ symbol: 'USDe', usd: 1, maturityTs: null, discount0: 0 }, { symbol: 'sUSDe', usd: 3, maturityTs: null, discount0: 0 }];
  assert.ok(Math.abs(basketRatio(basket, m, 20_000, 'nav') - (1 + 3 * 1.1) / 4) < 1e-12);
  assert.ok(Math.abs(basketRatio(basket, m, 20_000, 'oracle') - (0.9 + 3 * 1.1 * 0.9) / 4) < 1e-12);
  assert.ok(isE3UsdFamily('sUSDe') && isE3UsdFamily('syrupUSDT') && isE3UsdFamily('sDAI') && !isE3UsdFamily('WETH'));
});

const inp = loadE3Inputs();

test('E3 inputs: pure USD loops in clusters; mixed-collateral accounts listed, not scored; hourly ticks over the window', () => {
  const pos = loadChainTable('e3', 'positions_start');
  // audit 0.2.0 R2-data: the syrupUSDT / sDAI / eUSDe loops are discovered (354 = 336 + 18) and scored when pure
  assert.equal(pos.length, 354);
  assert.ok(pos.some((p) => p.collateral_assets.some((a) => a.symbol === 'syrupUSDT')));
  assert.equal(inp.subjects.length + inp.mixed + inp.positions.filter((p) => p.cluster_id.includes('not_looper')).length, pos.length);
  assert.ok(inp.subjects.some((s) => s.basket.some((b) => b.symbol === 'syrupUSDT')));
  assert.equal(inp.positions.length, pos.length);
  for (const s of inp.subjects) {
    assert.ok(s.basket.every((b) => isE3UsdFamily(b.symbol) || b.symbol.startsWith('PT-')));
    assert.ok(s.equityUsd > 0 && s.usdcDebt + s.usdtDebt > 0);
    assert.ok(!s.row.cluster_id.includes('mixed_collateral'));
  }
  assert.equal(inp.ticks[0]!.block, E3_START.block);
  assert.equal(inp.ticks[inp.ticks.length - 1]!.block, E3_END.block);
  for (let i = 1; i < inp.ticks.length; i++) assert.ok(inp.ticks[i]!.ts > inp.ticks[i - 1]!.ts && inp.ticks[i]!.block >= inp.ticks[i - 1]!.block);
  assert.ok(inp.susdeApr > 0 && inp.susdeApr < 0.2);
  assert.ok(inp.y0.aave_usdc > 0 && inp.y0.steakusdc > 0);
});

const inc = e3IncumbentRows(inp);

test('E3 incumbent: loops pay the observed variable index; none reaches HF < 1; no LiquidationCall hits them', () => {
  assert.equal(inc.check.loopers, inp.subjects.length);
  assert.equal(inc.check.belowOne, 0);
  assert.ok(inc.check.minHf > 1 && inc.check.minHf < 1.05, `${inc.check.minHf}`);
  assert.equal(inc.check.observedLiquidations, 0);
  assert.ok(inc.check.borrowGrowth.usdc > 0.003 && inc.check.borrowGrowth.usdc < 0.006);
  assert.ok(inc.check.borrowGrowth.usdt > 0.003 && inc.check.borrowGrowth.usdt < 0.006);
  assert.equal(inc.rows.length, inp.subjects.length);
  assert.ok(inc.rows.every((r) => r.protocol === 'aave' && r.event_id === 'EV-3' && r.n_calls === 0 && r.salr_bps !== null));
  assert.equal(inc.salr.size, inp.subjects.length);
});

test('E3 Membrane: membrane_core follows the pulled USDe TWAP (it can fall); SALR and the calm gap on every feasible row', () => {
  // audit 0.2.0 R4: the P0 basket is no longer non-decreasing by construction — a USDe leg moves with the Curve TWAP
  const usde = inp.subjects.find((s) => s.basket.length === 1 && s.basket[0]!.symbol === 'USDe')!;
  const pu = basketPath(inp, usde.basket);
  assert.ok(pu.ticks.some((t, i) => i > 0 && t.collateralPx < pu.ticks[i - 1]!.collateralPx - 1e-9), 'a USDe-only basket falls on some tick');
  for (const t of pu.ticks) assert.ok(Math.abs(t.collateralPx - twap(inp.marks.usdeMid, t.ts, E3_UNDERLYING_TWAP_S) / inp.marks.usdeTwap0) < 1e-12);
  for (const s of inp.subjects.slice(0, 20)) {
    const p = basketPath(inp, s.basket);
    assert.equal(p.proxy, 'bound_best');
    assert.ok(e3CalmPoints(inp, s, 'aave_usdc').length >= 20);
  }
  // the EV-3 membrane_core oracle_paths rows (the USDe leg at every keeper tick)
  const op = e3OraclePathRows(inp);
  assert.equal(op.length, inp.ticks.length);
  assert.ok(op.every((r) => r.event_id === 'EV-3' && r.oracle_id === 'membrane_core' && r.proxy === 'bound_best' && r.price_usd > 0.99 && r.price_usd < 1.01));
  const cells = expandE3Grid(E3_RELEASE_GRID);
  assert.ok(cells.every((c) => c.rates.map(variantKey).join() === RATE_VARIANTS[c.leg].map(variantKey).join()));
  const cluster = inp.subjects.find((s) => s.row.cluster_id.includes('/sUSDe/USDC/'))!.row.cluster_id;
  const small = { ...inp, subjects: inp.subjects.filter((s) => s.row.cluster_id === cluster) };
  const pick = cells.filter((c) => c.cls.M === 0.96 && c.ltvMap === 'same_buffer' && c.fill === 'back');
  const out = runE3Cells(small, inc, pick);
  const variants = pick.reduce((a, c) => a + c.rates.length, 0);
  assert.equal(out.rows.filter((r) => r.bound !== 'worst').length, small.subjects.length * variants * E3_K_FIRST_S.length);
  for (const r of out.rows) {
    assert.ok([E3_AAVE_USDC_VENUE, E3_STEAK_VENUE].includes(r.venue_id));
    assert.ok(r.salr_bps !== null && r.calm_gap_bps_yr !== null);
    assert.equal(r.holding_days_median, null);
    assert.ok(out.delta.has(r.replay_id));
  }
  // MR-DESIGN charges a on the debt, so its SALR sits below MR-CODE's on the same run.
  const code = out.rows.filter((r) => r.venue_id === E3_AAVE_USDC_VENUE && r.return_leg === 'master' && r.rate_scenario === 'MR-CODE');
  const seed = out.rows.filter((r) => r.venue_id === E3_AAVE_USDC_VENUE && r.return_leg === 'master' && r.rate_scenario === 'MR-DESIGN-a-seed' && r.ov_scenario === 'ov0');
  assert.equal(code.length, seed.length);
  for (let i = 0; i < code.length; i++) assert.ok(seed[i]!.salr_bps! < code[i]!.salr_bps!);
  assert.ok(e3RateDrift(inp) > 0 && e3RateDrift(inp) < 0.01);
});

test('E3 grid: baseline, recall_to_B (owner direction 2026-10-05, not built) and recall_to_cure in every block, every venue, leg, fill and rate', () => {
  const cells = expandE3Grid(E3_RELEASE_GRID);
  for (const b of E3_RELEASE_GRID) assert.deepEqual(b.policies, ['baseline', 'recall_to_B', 'recall_to_cure'], b.id);
  const key = (c: (typeof cells)[number]): string => [c.cls.windowClass, c.cls.M, c.ltvMap, c.leg, c.venue, c.fill].join('|');
  const base = cells.filter((c) => c.policy === 'baseline');
  for (const pol of ['recall_to_B', 'recall_to_cure'] as const) {
    const twins = new Map(cells.filter((c) => c.policy === pol).map((c) => [key(c), c]));
    assert.equal(twins.size, base.length, pol);
    for (const c of base) {
      const t = twins.get(key(c))!;
      assert.ok(t, `${pol} twin of ${key(c)}`);
      assert.equal(t.rates.map(variantKey).join(), c.rates.map(variantKey).join());
      assert.equal(e3PairingFamilyKey(t), e3PairingFamilyKey(c));
    }
  }
  for (const v of ['aave_usdc', 'steakusdc'] as const) assert.ok(cells.some((c) => c.venue === v && c.policy === 'recall_to_B'));
  assert.ok(cells.some((c) => c.leg === 'carry' && c.policy === 'recall_to_B'));
});
