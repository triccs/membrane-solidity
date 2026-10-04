// External-venue liquidity from the chain pull (src/replay/liquidity.ts) and the exit curves (src/replay/exitCurves.ts):
// the §6.2 queue walk read from the pulled queue, the fill adapter's peek / commit semantics, the §6.3 bounds, the
// held-state label, and exit curves bounded by the need and growing with the window.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { FillLiquidity, HELD_PROXY, exitCurve, walkSeries } from '../src/replay/liquidity.ts';
import type { VenueSeries } from '../src/replay/liquidity.ts';
import {
  AMM_SLIPPAGE_BPS, CURVE_DEPTH_MIN_TOKENS, EXIT_NEEDS_USD, FILL_RULES, curveDepthTokens, curveExitCurves, parExitCurves, pendleExitCurves,
} from '../src/replay/exitCurves.ts';
import { loadChainTable, units } from '../src/sources/chain.ts';
import { loadE4Inputs } from '../src/replay/e4.ts';
import { loadE3Inputs } from '../src/replay/e3.ts';
import { curvePoolFromSpec } from '../src/venues/curve.ts';
import { E4_CHAIN_ANCHORS } from '../src/sources/events.ts';
import { createFill } from '../src/venues/fill.ts';

function hand(liq: number[], flows: { inflows?: number; withdraws?: number }[] = []): VenueSeries {
  const rows = liq.map((l, i) => ({ block: 100 + i, startLiquidity: l, inflows: flows[i]?.inflows ?? 0, withdraws: flows[i]?.withdraws ?? 0, borrows: 0 }));
  return { venueId: 'hand', rows, ts: new Map(rows.map((r, i) => [r.block, 1000 + 12 * i])), firstBlock: 100, lastBlock: 100 + liq.length - 1,
    proxy: 'none', heldProxy: HELD_PROXY, labels: [] };
}

test('FillLiquidity: a query peeks without committing; commits use the venue up; held past the last row is flagged', () => {
  const f = new FillLiquidity(hand([100, 100, 100]), 'back');
  assert.equal(f.query(100, 60), 60);
  assert.equal(f.query(100, 60), 60, 'a query leaves no trace');
  assert.equal(f.query(100, 150), 100);
  f.commit(100, 60);
  assert.equal(f.query(100, 100), 100, 'cumulative in-block: 60 committed + 40 more');
  assert.equal(f.query(100, 120), 100);
  assert.equal(f.query(101, 50), 40, 'the counterfactual venue keeps what Membrane took');
  assert.equal(f.usedAfterLastRow, false);
  f.commit(101, 40);
  assert.throws(() => f.query(100, 1), /before committed block/);
  assert.equal(f.query(110, 10), 0);
  assert.equal(f.usedAfterLastRow, true);
});

test('FillLiquidity: the cached advanced clone answers exactly as a fresh clone of the committed fill (any rule, any order)', () => {
  // Naive reference: every query clones the committed fill and replays every row since the last commit.
  const liq = Array.from({ length: 40 }, (_, i) => 50 + ((i * 37) % 90));
  const flows = liq.map((_, i) => ({ inflows: (i * 13) % 17, withdraws: (i * 29) % 41 }));
  for (let i = 0; i < liq.length - 1; i++) liq[i + 1] = Math.max(0, liq[i]! + flows[i]!.inflows - flows[i]!.withdraws);
  const s = hand(liq, flows);
  let seed = 7;
  const rnd = (): number => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed / 2147483648; };
  for (const rule of FILL_RULES) {
    const f = new FillLiquidity(s, rule);
    const ref = createFill(rule, s.rows);
    const refCommitted = new Map<number, number>();
    let block = 100;
    for (let step = 0; step < 400; step++) {
      // Mostly forward, sometimes back to the committed block, sometimes past the last row.
      const r = rnd();
      const qb = r < 0.15 ? block : block + Math.floor(rnd() * 6);
      const cum = rnd() * 120;
      const c = refCommitted.get(qb) ?? 0;
      const want = cum - c > 0 ? c + ref.clone().request(qb, cum - c).filled : Math.max(0, cum);
      assert.equal(f.query(qb, cum), want, `${rule} step ${step} block ${qb}`);
      if (rnd() < 0.2) {
        const usd = rnd() * 30;
        f.commit(qb, usd);
        ref.request(qb, usd);
        refCommitted.set(qb, (refCommitted.get(qb) ?? 0) + usd);
        block = qb;
      }
    }
    assert.ok(f.queries === 400);
  }
});

test('Fill.advanceTo then request equals request alone; it never moves past the open or a closed block', () => {
  const s = hand([100, 80, 120, 60], [{ withdraws: 30 }, { inflows: 50, withdraws: 10 }, { withdraws: 70 }, {}]);
  for (const rule of FILL_RULES) {
    const a = createFill(rule, s.rows);
    const b = createFill(rule, s.rows);
    a.request(100, 40);
    b.request(100, 40);
    a.advanceTo(100); // same block as the open one: no-op
    assert.deepEqual(a.clone().request(100, 10), b.clone().request(100, 10), rule);
    a.advanceTo(103);
    assert.deepEqual(a.clone().request(103, 25), b.clone().request(103, 25), rule);
    a.advanceTo(101); // behind what was processed: no-op, a later request at 103 is still valid
    assert.deepEqual(a.request(103, 25), b.request(103, 25), rule);
    assert.deepEqual(a.finish(), b.finish(), rule);
  }
});

test('§6.3 bounds on a block with competing withdrawals: front ≥ prorata ≥ back', () => {
  // 100 at block start, others withdraw 80 in the block.
  const s = hand([100, 20], [{ withdraws: 80 }]);
  const got = Object.fromEntries(FILL_RULES.map((r) => [r, new FillLiquidity(s, r).query(100, 60)]));
  assert.equal(got.front, 60);
  assert.ok(got.front! >= got.prorata! && got.prorata! >= got.back!, JSON.stringify(got));
  assert.equal(got.back, 20);
});

test('bbqUSDC queue walk = Σ min(vault supply_i, market available_i) over the pulled queue at every block', () => {
  const rows = loadChainTable('e4', 'metamorpho_largest_state').filter((r) => r.market === 'usdc');
  for (const r of rows) {
    let s = 0n;
    for (const q of r.queue) {
      const a = BigInt(q.supply_assets_raw);
      const b = BigInt(q.market_available_raw);
      s += a < b ? a : b;
    }
    assert.equal(s.toString(), r.walk_liquidity_raw, `block ${r.block}`);
  }
  const w = walkSeries('bbq', rows, 6);
  // Net flows rebuild each next block's start exactly.
  for (let i = 1; i < w.rows.length; i++) {
    const p = w.rows[i - 1]!;
    const c = w.rows[i]!;
    assert.ok(Math.abs(c.startLiquidity - (p.startLiquidity + p.inflows - p.withdraws - p.borrows)) < 1e-6 || i === 1);
  }
  const lo = Math.min(...rows.map((r) => units(r.walk_liquidity_raw, 6)));
  assert.ok(lo > 9e6, `walk low ${lo}`);
});

test('par exit curves: returnable ≤ need, non-decreasing in the window, front ≥ back; held windows carry the held proxy', () => {
  const inputs = loadE4Inputs();
  const t0 = E4_CHAIN_ANCHORS.t0.block;
  const windows = [0, 60, 600, 3600, 86_400];
  const rows = parExitCurves({ series: inputs.market.usdc.series, event: 'EV-4', startBlock: t0, windowsS: windows, needs: EXIT_NEEDS_USD, heldProxy: HELD_PROXY });
  assert.equal(rows.length, FILL_RULES.length * EXIT_NEEDS_USD.length * windows.length);
  for (const r of rows) assert.ok(r.returnable_usd >= 0 && r.returnable_usd <= r.aggregate_need_usd + 1e-6);
  for (const rule of FILL_RULES) for (const need of EXIT_NEEDS_USD) {
    const xs = rows.filter((r) => r.fill_rule === rule && r.aggregate_need_usd === need).sort((a, b) => a.window_s - b.window_s).map((r) => r.returnable_usd);
    for (let i = 1; i < xs.length; i++) assert.ok(xs[i]! >= xs[i - 1]! - 1e-9);
  }
  const at = (rule: string, need: number, w: number) => rows.find((r) => r.fill_rule === rule && r.aggregate_need_usd === need && r.window_s === w)!.returnable_usd;
  for (const need of EXIT_NEEDS_USD) for (const w of windows) assert.ok(at('front', need, w) >= at('back', need, w) - 1e-6);
  // The walk is pulled only to t0 + 600: a 1 d window reads the held state.
  const walk = parExitCurves({ series: inputs.walk, event: 'EV-4', startBlock: t0, windowsS: [0, 86_400], needs: [1e6], heldProxy: HELD_PROXY });
  assert.ok(walk.filter((r) => r.window_s === 0).every((r) => r.proxy === 'none'));
  assert.ok(walk.filter((r) => r.window_s === 86_400).every((r) => r.proxy === HELD_PROXY));
  assert.ok(walk.every((r) => r.returnable_usd === 1e6), 'bbqUSDC returns a $1M need at once');
  // A standing request never gets more than the venue's start liquidity plus later inflows.
  const pts = exitCurve(inputs.market.usdc.series, 'back', inputs.market.usdc.series.rows.find((r) => r.block >= t0)!.block, 1e12, [0]);
  assert.ok(pts[0]!.returnableUsd > 0 && pts[0]!.returnableUsd < 1e12);
});

test('Pendle and Curve exit curves: depth grows with the slippage allowed; capped at the need; one AMM sale on the pulled state', () => {
  const inputs = loadE4Inputs();
  const t0 = E4_CHAIN_ANCHORS.t0;
  const states = inputs.pendleRows.filter((r) => r.ts >= t0.ts).map((r) => ({ block: r.block, ts: r.ts, state: inputs.pendle.get(r.block)! }));
  const p = pendleExitCurves({ venueId: 'pendle', event: 'EV-4', startBlock: t0.block, startTs: t0.ts, windowsS: [0, 3600], needs: [1e5, 1e7],
    states, navPx: () => 0.97, assetUsd: 1 });
  assert.equal(p.length, 2 * 2 * AMM_SLIPPAGE_BPS.length * 2);
  for (const ref of ['mid', 'nav'] as const) for (const w of [0, 3600]) {
    const xs = AMM_SLIPPAGE_BPS.map((b) => p.find((r) => r.slippage_ref === ref && r.window_s === w && r.slippage_bps === b && r.aggregate_need_usd === 1e7)!.returnable_usd);
    for (let i = 1; i < xs.length; i++) assert.ok(xs[i]! >= xs[i - 1]!);
  }
  assert.ok(p.every((r) => r.returnable_usd <= r.aggregate_need_usd && r.proxy === 'bound_worst' && r.amm_recovery === 'full'));
  const curveRows = loadChainTable('e4', 'curve_state').filter((r) => r.ts >= t0.ts - 300);
  const c = curveExitCurves({ venueId: 'curve', event: 'EV-4', startBlock: t0.block, startTs: t0.ts, windowsS: [0], needs: [1e6], rows: curveRows,
    reusdDecimals: 18, usdcDecimals: 6, usdcUsd: 1 });
  const mid = AMM_SLIPPAGE_BPS.map((b) => c.find((r) => r.slippage_ref === 'mid' && r.slippage_bps === b)!.returnable_usd);
  assert.ok(mid[0]! > 0 && mid[0]! <= mid[1]! && mid[1]! <= mid[2]!, JSON.stringify(mid));
  // The depth search starts at one whole token (venues/curve.ts curveDepthModel reads 0 on an 18 → 6 decimals pool).
  const r0 = curveRows[0]!;
  const pool = curvePoolFromSpec({ balances: [r0.balance_reusd, r0.balance_usdc], decimals: [18, 6], assetRates: [units(r0.stored_rate_reusd_raw, 18), 1],
    A: Number(r0.A_precise) / 100, fee: Number(r0.fee_1e10) / 1e10, offpegFeeMultiplier: Number(r0.offpeg_fee_multiplier_1e10) / 1e10 });
  assert.ok(curveDepthTokens(pool, [18, 6], r0.reusd_px_usdc_spot, 1, 0.005) > CURVE_DEPTH_MIN_TOKENS);
  assert.equal(curveDepthTokens(pool, [18, 6], 10 * r0.reusd_px_usdc_spot, 1, 0.005), 0, 'a reference 10x the market is never reached');
});

test('E3 Aave Core USDC series: virtualUnderlyingBalance rebuilt from the Pool logs with no residual; the full lock is found', () => {
  const inp = loadE3Inputs();
  assert.ok(inp.aaveCheck.blocks > 20_000);
  assert.equal(inp.aaveCheck.residualBlocks, 0);
  assert.ok(inp.fullLock !== null && inp.fullLock.block > 24_911_164);
  assert.ok(inp.venueSeries.steakusdc.proxy === 'hourly');
  // At the full lock the reserve has (almost) nothing to withdraw: a $10M need waits.
  const st = inp.venueSeries.aave_usdc.rows.find((r) => r.block >= inp.fullLock!.block)!;
  const e = exitCurve(inp.venueSeries.aave_usdc, 'back', st.block, 1e8, [0]);
  assert.ok(e[0]!.returnableUsd < 1e8);
});
