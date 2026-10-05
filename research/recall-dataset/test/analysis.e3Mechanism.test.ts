// The E3 mechanism analysis (analysis/e3-mechanism.md, analysis/e3-mechanism.json): the scripts rebuild every number of
// the committed JSON from committed files and the recorded chain reads (no RPC), the JSON's invariants hold, every
// dollar amount the page quotes is a JSON value, and every conclusion carries claim / how and why / evidence / what
// would refute it / scope.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { buildE3Mechanism, CHAIN_READS_FILE, MECHANISM_JSON, ANALYSIS_DIR } from '../analysis/scripts/e3Mechanism.ts';
import { serialize } from '../analysis/scripts/buildE3Mechanism.ts';
import { createFill } from '../src/venues/fill.ts';
import { generatedMissing } from './_generated.ts';

const committedText = readFileSync(MECHANISM_JSON, 'utf8');
const committed = JSON.parse(committedText) as Record<string, any>;
// buildE3Mechanism reads the generated data/replays.csv.gz; a fresh clone runs npm run build first.
const GENERATED = generatedMissing();
const built = (GENERATED ? null : await buildE3Mechanism()) as Awaited<ReturnType<typeof buildE3Mechanism>>;
const dtest = (GENERATED ? (name: string) => test(name, { skip: GENERATED }) : test) as typeof test;

dtest('the scripts rebuild analysis/e3-mechanism.json byte for byte from committed files and the recorded reads', () => {
  assert.equal(serialize(built), committedText);
  const sha = createHash('sha256').update(readFileSync(CHAIN_READS_FILE)).digest('hex');
  assert.equal(committed.inputs.chain_reads.sha256, sha);
});

test('Q1: every AaveOracle price at every tick equals its source formula on the recorded components; sources unchanged', () => {
  const fc = committed.q1.formula_check;
  assert.equal(fc.ticks, 512);
  assert.equal(fc.checked, fc.ticks * fc.assets);
  assert.equal(fc.exact, fc.checked);
  assert.deepEqual(fc.mismatches, []);
  for (const o of committed.q1.oracle) {
    assert.equal(o.source_same_at_end, true, o.symbol);
    // no USD-loop collateral is priced from its own market (only stables read their own feed)
    if (['USDe', 'sUSDe', 'eUSDe', 'syrupUSDT', 'sDAI'].includes(o.symbol) || o.symbol.startsWith('PT-')) assert.equal(o.asset_market_price_is_input, false, o.symbol);
  }
  const usde = committed.q1.oracle.find((o: any) => o.symbol === 'USDe');
  assert.equal(usde.leaf_feed, 'usdt / usd');
});

test('Q1: the held model matches the chain at the start; the lowest read HF stays above 1; no LiquidationCall hit a loop', () => {
  const a = committed.q1.accounts;
  assert.equal(a.start_check.loops, 214);
  assert.ok(a.start_check.hf_rel_err_median < 1e-9);
  assert.ok(a.start_check.hf_rel_err_max < 2e-4);
  assert.ok(a.aggregate.hf_min_read.min > 1.005);
  assert.equal(a.aggregate.below_read['below_1.005'], 0);
  assert.equal(a.liquidation_calls.on_loops, 0);
  assert.ok(a.liquidation_calls.in_window > 0);
  const s = a.status_at_end;
  assert.equal(s.held + s.closed + s.debt_down + s.debt_up + s.collateral_changed, 214);
  // the decomposition is exact: the four terms sum to the model total
  for (const p of [...a.closest_read, ...a.closest_held]) {
    for (const d of [p.at_min, p.held_at_end]) {
      assert.ok(Math.abs(d.collateral_market_bps + d.collateral_accrual_bps - d.debt_price_bps - d.debt_accrual_bps - d.model_total_bps) < 1e-3);
    }
  }
  // the closest loop needed far more than the window's worst USDT/USD move
  const dn = committed.q1.drop_needed[0];
  const usdt = dn.quantities.find((q: any) => q.quantity === 'Chainlink USDT / USD');
  assert.ok(usdt.ratio_needed_to_observed > 5);
});

test('Q1: the exploit did not touch the loops\' prices; rsETH followed ETH/USD with a constant ratio', () => {
  const nt = committed.q1.lock.not_touched;
  assert.equal(nt.loops_with_rseth, 0);
  assert.equal(nt.loop_emodes_containing_rseth, 0);
  assert.deepEqual(nt.usd_oracle_inputs_with_eth, []);
  assert.equal(nt.rseth_ratio_moved, false);
  assert.ok(Math.abs(nt.rseth_vs_eth_end_rel_pct) < 1e-6);
  for (const e of nt.emode_lt_changed) assert.equal(e.start[1], e.end[1], `e-mode ${e.id} LT`);
});

test('Q2: the 10 engine runs re-run to their 52 committed rows; all cure, none sells; the DV idle USDC alone covers R_cure', () => {
  const q = committed.q2;
  assert.equal(q.committed_rows.total, 52);
  assert.equal(q.committed_rows.engine_runs, 10);
  assert.equal(q.committed_rows.members, 2);
  assert.equal(q.calls.length, 10);
  assert.equal(q.calls.reduce((a: number, c: any) => a + c.committed.rows, 0), 52);
  for (const c of q.calls) {
    assert.ok(c.committed.max_rel_diff < 1e-7, `${c.member_key8} ${c.venue} ${c.leg} ${c.fill}`);
    assert.equal(c.cured, true);
    assert.equal(c.lane, 'recall_only');
    const s = c.sources;
    // E = (converted USDC) × (1 − fee) + CV CDT buffer; converted = CV idle + DV idle + venue
    assert.ok(Math.abs(s.cv_idle_usdc + s.dv_idle_usdc + s.external_venue - c.usdc_converted) < 1e-5);
    assert.ok(Math.abs(c.usdc_converted - c.transmuter_fee + s.cv_cdt_buffer - c.delivered_cdt) < 1e-5);
    assert.ok(c.delivered_cdt >= c.r_cure);
  }
  for (const d of q.cure_dependence) {
    assert.ok(d.dv_idle_net_master > d.r_cure);
    assert.equal(d.zero_venue.cured, true);
    assert.ok(d.ltv_call < d.ltv_call_threshold_buffer_only_master);
  }
});

test('Q2: front < back at the lock call is the §6.3 position semantics plus B1, not a fill defect', () => {
  const q = committed.q2;
  const lock = q.calls.filter((c: any) => c.block === q.fill_rule_block.block && c.venue === 'aave_usdc' && c.leg === 'master');
  const front = lock.find((c: any) => c.fill === 'front');
  const back = lock.find((c: any) => c.fill === 'back');
  assert.ok(front.delivered_cdt < back.delivered_cdt);
  // the block's only USDC event is an inflow: front sees the start, back the end
  assert.ok(q.fill_rule_block.usdc_events.every((e: any) => e.kind === 'repay' || e.kind === 'supply'));
  assert.equal(back.venue_block.front, back.venue_block.observed_start);
  assert.equal(back.venue_block.back, Math.min(back.venue_block.request, back.venue_block.observed_end));
  // B1: the DV asked more than the venue could pay at the block start, so the fixed withdraw paid 0
  assert.equal(front.dv_withdraw.over_ask_reverted, true);
  assert.ok(front.dv_withdraw.attempt > front.dv_withdraw.venue_can_pay && front.dv_withdraw.venue_can_pay > 0);
  assert.ok(q.fill_rule_block.probe_fixed_front.external_venue > 0);
  // front at a block = back one state change earlier: equal outcome counts over the sensitivity window
  const sens = q.sensitivity.find((x: any) => x.member_key8 === front.member_key8);
  assert.equal(sens.by_rule.front.full_delivery, sens.by_rule.back.full_delivery);
  assert.equal(q.lock_block_stats.start_ge_request, q.lock_block_stats.end_ge_request);
  // and fill.ts itself: one block with start 100 and an inflow of 1,000, a request of 2,000
  const flows = [{ block: 1, startLiquidity: 100, inflows: 1000, withdraws: 0, borrows: 0 }];
  assert.equal(createFill('front', flows).request(1, 2000).filled, 100);
  assert.equal(createFill('back', flows).request(1, 2000).filled, 1100);
  assert.equal(createFill('prorata', flows).request(1, 2000).filled, 1100);
});

dtest('the page quotes only JSON values, and every conclusion states claim, mechanism, evidence, refutation and scope', () => {
  const md = readFileSync(join(ANALYSIS_DIR, 'e3-mechanism.md'), 'utf8');
  const nums = new Set<string>();
  const walk = (x: unknown): void => {
    if (typeof x === 'number') nums.add(x.toFixed(2));
    else if (Array.isArray(x)) x.forEach(walk);
    else if (x && typeof x === 'object') Object.values(x).forEach(walk);
  };
  walk(committed);
  const missing: string[] = [];
  for (const m of md.matchAll(/\$([0-9][0-9,]*\.[0-9]{2})(?![0-9])/g)) {
    const v = m[1]!.replace(/,/g, '');
    if (!nums.has(Number(v).toFixed(2))) missing.push(m[0]);
  }
  assert.deepEqual(missing, []);
  const sections = md.split(/\n### /).filter((s) => /^C\d+\./.test(s));
  assert.equal(sections.length, 13);
  for (const s of sections) {
    const id = s.slice(0, s.indexOf('.'));
    for (const part of ['**Claim.**', '**How and why.**', '**What would refute']) assert.ok(s.includes(part), `${id} ${part}`);
    if (id !== 'C12') for (const part of ['**Evidence.**', '**Scope.**']) assert.ok(s.includes(part), `${id} ${part}`);
  }
  assert.ok(md.includes('32056e97') && md.includes('236cdf97'));
  // the to-B conclusion and table say what it is: the owner's direction, not built, with OQ-18 (a) and (b) open
  const c13 = sections.find((x) => x.startsWith('C13.'))!;
  assert.match(c13, /owner's direction of 2026-10-05/);
  assert.match(c13, /not built/);
  assert.match(c13, /OQ-18 \(a\) fees in the ask and \(b\) dMin on the ask are open/);
  assert.match(md, /### T5\. The same 10 calls under the to-B ask/);
});

// ---- Release 0.2.3: the recall ask (spec §8.2 "Recall sizing", OQ-18) ------------------------------------------------
test('Q2 to B: the 10 calls re-run under recall_to_B to their committed rows; the ask is D − B·C; all cure at about B', () => {
  const q = committed.q2;
  // the baseline rows are the 0.2.2 rows: the policy filter keeps master's full-debt ask only
  assert.match(q.committed_rows.filter, /policy_scenario = baseline/);
  assert.equal(q.committed_rows_to_b.total, 52);
  assert.equal(q.committed_rows_to_b.engine_runs, 10);
  assert.equal(q.calls_to_b.length, q.calls.length);
  const B = 0.9 - 0.03;
  for (let i = 0; i < q.calls.length; i++) {
    const f = q.calls[i];
    const t = q.calls_to_b[i];
    const tag = `${t.member_key8} ${t.venue} ${t.leg} ${t.fill}`;
    assert.deepEqual([t.member_key8, t.venue, t.leg, t.fill, t.block], [f.member_key8, f.venue, f.leg, f.fill, f.block], `${tag}: same call`);
    assert.equal(f.policy, 'baseline');
    assert.equal(t.policy, 'recall_to_B');
    // the committed rows (6 decimals in the JSON: a $0.58 keeper ramp rounds at 7e-7 relative)
    assert.ok(t.committed.rows >= 5 && t.committed.max_rel_diff < 1e-6, `${tag}: committed rows`);
    // the Step 1.5 target: the whole debt under baseline, D − B·C at the pre-recall state under recall_to_B
    assert.ok(Math.abs(f.step15_target - f.debt_pre) < 1e-5, `${tag}: master asks up to the whole debt`);
    assert.ok(Math.abs(t.step15_target - (t.debt_pre - B * t.collateral_usd_pre)) < 1e-5, `${tag}: to-B target = D − B·C`);
    assert.ok(t.step15_target > t.r_cure && t.step15_target < f.probe_ask, `${tag}: R_cure < the to-B ask < the full-debt ask`);
    assert.ok(Math.abs(t.probe_ask - t.step15_target) < 1e-5, `${tag}: the probe does not bind`);
    // cures on the recall-only lane at about B, never below it; X = 0; fees and the Transmuter fee smaller
    assert.equal(t.cured, true);
    assert.equal(t.lane, 'recall_only');
    assert.ok(t.landing_ltv >= B && t.landing_ltv < B + 0.001, `${tag}: lands at about B (${t.landing_ltv})`);
    if (f.dv_withdraw.over_ask_reverted) {
      // the full-debt front call at the lock was cut to the DV's idle USDC by the B1 over-ask (C8): the to-B call recalls more and pays more
      assert.ok(t.delivered_cdt > f.delivered_cdt && t.fees.from_collateral > f.fees.from_collateral, `${tag}: B1 cut the full-debt call`);
    } else {
      assert.ok(t.fees.from_collateral < f.fees.from_collateral && t.transmuter_fee <= f.transmuter_fee, `${tag}: fees`);
    }
    assert.ok(Math.abs(t.fees.base - t.delivered_cdt) < 1e-5, `${tag}: fee base min(R_liq, E) = E`);
    assert.ok(t.vault_claim_end > f.vault_claim_end, `${tag}: more principal stays deployed`);
    assert.equal(t.sources.dv_cdt_buffer_stranded, 0);
    assert.equal(t.dv_withdraw.over_ask_reverted, false);
  }
  // the fill rule no longer changes the lock call: front delivers what back delivers
  const lock = q.calls_to_b.filter((c: any) => c.block === q.fill_rule_block.block && c.venue === 'aave_usdc' && c.leg === 'master');
  assert.equal(lock.length, 3);
  assert.equal(new Set(lock.map((c: any) => c.delivered_cdt)).size, 1);
});

