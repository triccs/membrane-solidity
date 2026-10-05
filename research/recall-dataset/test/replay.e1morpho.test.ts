// E1 Morpho per-event rows (src/replay/e1morpho.ts): the USD-loop screen of the owner's Oct 10 Morpho pull, the CSV ↔
// chain cross-check, the observed incumbent line, the Membrane counterparts on the market's own oracle path, MQ-7, and
// the privacy rule. Expected values are derived by hand from the committed rows (cited inline), not from the engine.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import {
  E1M_BLOCK_READS, E1M_START_READS, debtAtLiquidationRaw, e1MorphoClassPoints, e1MorphoLoopClass, e1MorphoOraclePath,
  e1MorphoOraclePathRows, e1MorphoProxyEntries, e1MorphoVenueRows, inEv1Window, runE1Morpho,
} from '../src/replay/e1morpho.ts';
import { expandRuns, seriesSha256 } from '../src/sources/blockRuns.ts';
import { loadChainTable } from '../src/sources/chain.ts';
import { E1_CHAIN_ANCHORS } from '../src/sources/events.ts';
import { morphoHealthFactor } from '../src/incumbents/morphoBlue.ts';
import type { E1MorphoPosition } from '../src/replay/e1morpho.ts';
import { e1SpecConfig, E1_K_EXP_S, E1_K_FIRST_S } from '../src/replay/e1.ts';
import { liquidationIncentiveFactor } from '../src/incumbents/morphoBlue.ts';
import { loadOct10Morpho } from '../src/sources/oct10Morpho.ts';
import { DEV_SALT } from '../src/sources/util.ts';
import { POSITION_COLUMNS, REPLAY_COLUMNS } from '../src/replay/rows.ts';

const env = { RCD_SALT: undefined };
const out = runE1Morpho({ env });
const MARKET = '0xdc5333039bcf15f1237133f74d5806675d83d9cf19cfd4cfdd9be674842651bf';
const TX1 = '0x1be0073541e0b186e32064854b533124dc4a3b3d004c865d746eaef26a023601';
const TX2 = '0x7d7f397c088841f8c6803f86f50223c40c19e21c782a730276185dd45820079a';
const byTx = (tx: string): E1MorphoPosition => {
  const p = out.positions.find((x) => x.events.some((e) => e.csv.tx_hash === tx));
  assert.ok(p, `position for ${tx}`);
  return p;
};
const rel = (a: number, b: number): number => Math.abs(a - b) / Math.abs(b);

test('Morpho LIF at LLTV 0.915 = 1/(1 − 0.3·(1 − 0.915)) = 1/0.9745 = 1.026167… (Morpho.sol:365-369)', () => {
  const byHand = 1 / 0.9745;
  assert.ok(Math.abs(liquidationIncentiveFactor(0.915) - byHand) < 1e-15);
  assert.ok(Math.abs(byHand - 1.026167265264238) < 1e-15);
  for (const tx of [TX1, TX2]) assert.ok(Math.abs(byTx(tx).events[0]!.lif - byHand) < 1e-15);
});

test('screen: the two mainnet sUSDe/USDT rows and one Base USD LP row are the EV-1 USD loops; sUSDf/USDf is outside the window', () => {
  const s = out.screen;
  assert.equal(s.rows, 886);
  assert.deepEqual(s.inWindow, { mainnet: 247, base: 581 });
  assert.deepEqual(s.byClass.usd_loop, { rows: 2, inWindow: 2 });
  assert.deepEqual(s.byClass.usd_loop_beyond_lists, { rows: 2, inWindow: 1 });
  const sel = s.candidates.filter((c) => c.selected).map((c) => `${c.chain}:${c.collateral}/${c.loan}@${c.block}`).sort();
  assert.deepEqual(sel, ['base:sAMM-USDC/cUSDO/USDC@36685467', 'mainnet:sUSDe/USDT@23550175', 'mainnet:sUSDe/USDT@23551745']);
  const susdf = s.candidates.find((c) => c.collateral === 'sUSDf')!;
  // Block 23,546,538 (09:48Z) is before the EV-1 start block 23,549,570.
  assert.equal(susdf.block, 23_546_538);
  assert.equal(susdf.selected, false);
  assert.equal(inEv1Window({ chain: 'mainnet', block_number: 23_546_538, ts: 0 }), false);
  // The classifier on the symbols that matter.
  assert.equal(e1MorphoLoopClass('sUSDe', 'USDT').cls, 'usd_loop');
  assert.equal(e1MorphoLoopClass('PT-sUSDE-27NOV2025', 'USDC').cls, 'usd_loop');
  assert.equal(e1MorphoLoopClass('sUSDf', 'USDf').cls, 'usd_loop_beyond_lists');
  assert.equal(e1MorphoLoopClass('cbBTC', 'sUSDS').reason, 'collateral_not_usd_yielding');
  assert.equal(e1MorphoLoopClass('sUSDe', 'WETH').reason, 'debt_not_usd');
  assert.equal(s.collateralDecision['wstETH'], 'not_usd_yielding');
});

test('every mainnet CSV row in EV-1 is one of the chain pull\'s 247 Liquidate logs, raw amounts and borrower hash equal', () => {
  const x = out.csvVsChain;
  assert.equal(x.chainRows, 247);
  assert.equal(x.csvMainnetInWindow, 247);
  assert.equal(x.matched, 247);
  assert.equal(x.csvOnly, 0);
  assert.equal(x.chainOnly, 0);
  assert.deepEqual(x.mismatches, []);
  assert.equal(x.borrowerHashChecked, true);
});

test('incumbent line from the observed Liquidate: repaid, seized, bad debt and the LIF cost, by hand from the CSV rows', () => {
  // CSV row 1: repaid_assets 199825180042 (USDT, 6 dp), seized_assets 171407194885159727233553 (sUSDe, 18 dp), bad debt 0.
  const p1 = byTx(TX1);
  const e1 = p1.events[0]!;
  assert.equal(e1.repaidUsd, 199_825.180042);
  assert.ok(rel(e1.seizedUnits, 171_407.194885159727233553) < 1e-15);
  assert.equal(e1.badDebtUsd, 0);
  // The oracle moved inside block 23,550,175: Morpho priced the liquidation at price() after the block,
  // morpho_liquidations.oracle_price_post_raw 1196297848934422917786750 / 1e24 (scale 36 + 6 − 18).
  assert.equal(e1.pxLiqSource, 'oracle_post');
  const pxPost = 1.19629784893442291778675;
  assert.ok(rel(e1.pxLiq, pxPost) < 1e-15);
  // seized · px / repaid reproduces the LIF (1.0261672652561 vs 1.0261672652642: Morpho's integer rounding).
  assert.ok(rel((171_407.194885159727233553 * pxPost) / 199_825.180042, 1 / 0.9745) < 1e-9);
  // LIF cost = seized · px − repaid = 205,054.058532… − 199,825.180042 = 5,228.878491 (≈ repaid · (LIF − 1) = 5,228.878493).
  assert.ok(Math.abs(e1.lifCostUsd - 5_228.878491) < 1e-6);
  assert.ok(Math.abs(e1.lifCostUsd - 199_825.180042 * (1 / 0.9745 - 1)) < 1e-5);
  const r1 = p1.incumbentRow;
  assert.equal(r1.protocol, 'morpho');
  assert.equal(r1.n_calls, 1);
  assert.equal(r1.exposed_usd, 199_825.180042);
  assert.equal(r1.liq_discount_usd, e1.lifCostUsd);
  assert.equal(r1.bad_debt_usd, 0);
  assert.equal(r1.t_sale_ts, 1_760_133_695);
  // HF < 1 first at the liquidation block itself: 1.196298 is below the line price D/(units·LLTV) = 1.197865 (hand,
  // next test), and every earlier path price (≥ 1.199229 on the grid) is above it.
  assert.equal(r1.t_breach_ts, 1_760_133_695);
  assert.equal(r1.breach_to_sale_s, 0);
  // CSV row 2: repaid 126029093 (126.029093 USDT), seized 108041190131275642137 (108.041190… sUSDe); price after the
  // block 1197015022678562528036684 / 1e24; cost 108.041190131275642137 · 1.197015022678562528036684 − 126.029093 = 3.297835.
  const p2 = byTx(TX2);
  const e2 = p2.events[0]!;
  assert.equal(e2.repaidUsd, 126.029093);
  assert.ok(rel(e2.seizedUnits, 108.041190131275642137) < 1e-15);
  assert.ok(Math.abs(e2.lifCostUsd - 3.297834655) < 1e-8);
  // The $126 position was liquidatable from the same block (1.196298 < 126.019234 / (115 · 0.915) = 1.197614) and was
  // liquidated 18,948 s later (03:17:23Z): no liquidator took it for 5.3 h.
  assert.equal(p2.incumbentRow.t_breach_ts, 1_760_133_695);
  assert.equal(p2.incumbentRow.breach_to_sale_s, 1_760_152_643 - 1_760_133_695);
});

test('start position: the start-block reads equal the CSV pre-reads; debt = toAssetsUp(shares) at the stored totals, by hand', () => {
  const p1 = byTx(TX1);
  const csv = p1.events[0]!.csv;
  const read = E1M_START_READS.positions[`${TX1}:38`]!;
  assert.equal(read.collateral, csv.pre_collateral_raw);
  assert.equal(read.borrowShares, csv.pre_borrow_shares);
  // SharesMathLib.toAssetsUp: ceil(shares · (totalBorrowAssets + 1) / (totalBorrowShares + 1e6)).
  const shares = 169918243666355611n;
  const tba = 886051122123n;
  const tbs = 753453930946288242n;
  const num = shares * (tba + 1n);
  const den = tbs + 1_000_000n;
  const debtRaw = (num + den - 1n) / den;
  assert.equal(debtRaw, 199821441347n);
  assert.equal(p1.start.debtUsd, 199_821.441347);
  // L_i = 199,821.441347 / (182,311.046720733667663059 · 1.201881692050219244311944) = 199,821.441347 / 219,116.309312 = 0.911942…
  const units = 182_311.046720733667663059;
  const px0 = 1.201881692050219244311944;
  assert.ok(rel(p1.start.ltv, 199_821.441347 / (units * px0)) < 1e-14);
  assert.ok(Math.abs(p1.start.ltv - 0.9119423468488888) < 1e-12);
  assert.ok(Math.abs(p1.start.equityUsd - 19_294.867965162) < 1e-6);
  assert.ok(p1.start.hf > 1, 'healthy at the start block');
  assert.equal(p1.row.ltv, p1.start.ltv);
  assert.equal(p1.row.size_usd, 199_821.441347);
  assert.equal(p1.row.lltv_or_lt, 0.915);
  assert.equal(p1.row.venue_id, `morpho-blue:1:${MARKET}`);
  assert.equal(p1.row.cluster_id, 'EV-1/morpho/sUSDe/other');
  assert.equal(byTx(TX2).row.cluster_id, 'EV-1/morpho/sUSDe/not_looper:debt_below_min');
});

test('one Membrane counterpart recomputed by hand: the E1 line point (M = LLTV 0.915, no_delay), same_ltv, for the $199.8K position', () => {
  const p1 = byTx(TX1);
  const run = p1.membrane.find((m) => m.point.source === 'e1_line' && m.ltvMap === 'same_ltv')!;
  const r = run.row;
  // Counterpart (spec §11 step 3): C = equity, L = L_i, D = L·C, units = C / px0.
  const Li = 0.9119423468488888;
  const C = 19_294.867965162;
  const D = Li * C; // 17,595.807174
  const M = 0.915;
  assert.equal(r.window_class, 'no_delay');
  assert.equal(r.m_value, M);
  assert.ok(rel(r.size_usd, D) < 1e-9);
  // Breach: D/C at a block = L_i · px0 / px > M ⇔ px < L_i · px0 / M = 1.197865 (= the incumbent's own line price).
  // The path is price() at EVERY block (E1M_BLOCK_READS), so the times are exact to the block (spec §4.1). Block
  // 23,550,175 (1.196298, the liquidation block) breaches but block 23,550,176 (1.198127, the next block, 12 s later) is
  // back under M: a recovered wick, no call. Block 23,550,189 (ts 1,760,133,863, 22:04:23Z, px 1.195692940337566) is the
  // first block with L > M after it; the call is the next block, 23,550,190 (ts 1,760,133,875, same price): one block,
  // breach_to_sale_s = k_first = 12. On the pull grid alone (every 5 blocks) these were 22:04:59Z and 22:05:59Z (60 s).
  assert.equal(r.t_breach_ts, 1_760_133_863);
  assert.equal(r.t_sale_ts, 1_760_133_875);
  assert.equal(r.breach_to_sale_s, E1_K_FIRST_S);
  assert.equal(r.n_calls, 1);
  const pxCall = 1.195692940337566331127031;
  const px0 = 1.201881692050219244311944;
  const Ccall = C * (pxCall / px0);
  const L = D / Ccall; // 0.916662
  const B = M - 0.03;
  const target = (D * (L - B)) / (L * (1 - B)); // repay to B, above the 2,000 minimum
  const ramp = (L - M) / L; // instant mode: ref = M
  const keeper = ramp * target;
  const protocol = 0.01 * target;
  const stipend = 20;
  const landing = (D - target) / (Ccall - keeper - stipend - protocol - target); // sale at the oracle value, no discount
  assert.ok(Math.abs(target - 5_285.0162482751) < 1e-6);
  assert.ok(rel(r.exposed_usd, target) < 1e-9);
  assert.ok(rel(r.keeper_fee_usd, keeper) < 1e-9);
  assert.ok(Math.abs(keeper - 9.5848089235) < 1e-8);
  assert.equal(r.stipend_usd, stipend);
  assert.ok(rel(r.protocol_fee_usd, protocol) < 1e-9);
  assert.ok(rel(r.landing_ltv!, landing) < 1e-9);
  assert.ok(Math.abs(landing - 0.8902758617295) < 1e-10);
  assert.equal(r.liq_discount_usd, 0);
  assert.equal(r.recalled_usd, 0); // E = 0
  assert.equal(r.cured, false);
  assert.equal(r.proxy, 'bound_best'); // the sale clears at the oracle value (E1_SALE_PROXY)
  assert.equal(r.k_first_s, E1_K_FIRST_S);
  assert.equal(r.k_exp_s, E1_K_EXP_S);
  // Membrane fees vs the Morpho LIF cost on the same equity: $82.43 vs $5,228.88.
  assert.ok(Math.abs(keeper + stipend + protocol - 82.4349714063) < 1e-8);
});

test('class points: the five MQ-5 points under both maps and the E1 line point; same_ltv above M is infeasible with no replay', () => {
  const pts = e1MorphoClassPoints(0.915);
  assert.deepEqual(pts.map((p) => `${p.windowClass}@${p.M}:${p.ltvMaps.join('+')}`), [
    'no_delay@0.88:same_ltv+same_buffer', 'no_delay@0.96:same_ltv+same_buffer', 'delayed_w04@0.86:same_ltv+same_buffer',
    'delayed_w04@0.9:same_ltv+same_buffer', 'delayed_w95@0.4:same_ltv+same_buffer', 'no_delay@0.915:same_ltv',
  ]);
  for (const tx of [TX1, TX2]) {
    const p = byTx(tx);
    assert.equal(p.membrane.length, 11);
    const inf = p.membrane.filter((m) => m.row.infeasible);
    // L_i ≈ 0.912 > M at 0.88, 0.86, 0.90 and 0.40 (same_ltv).
    assert.deepEqual(inf.map((m) => m.point.M).sort(), [0.4, 0.86, 0.88, 0.9]);
    for (const m of inf) {
      assert.equal(m.ltvMap, 'same_ltv');
      assert.equal(m.row.n_calls, 0);
      assert.equal(m.row.k_first_s, null);
      assert.equal(m.result, null);
    }
  }
  // same_buffer: L = M − (0.915 − L_i), the incumbent's 0.31 pp buffer under each M.
  const sb = byTx(TX1).membrane.find((m) => m.point.M === 0.96 && m.ltvMap === 'same_buffer')!;
  assert.ok(Math.abs(sb.row.ltv - (0.96 - (0.915 - 0.9119423468488888))) < 1e-12);
  // The E1 spec config: master, TM-unbound, one-block latencies, deploy fees (the census rows' config).
  const cfg = e1SpecConfig('no_delay', 0.915);
  assert.equal(cfg.returnLeg, 'master');
  assert.equal(cfg.tm, 'TM-unbound');
  assert.equal(cfg.kFirstS, 12);
  assert.equal(cfg.kExpS, 12);
  assert.equal(cfg.liqFee, 0.01);
  assert.equal(cfg.stipendUsd, 20);
  assert.equal(cfg.liqDebtMinimum, 2000);
  assert.equal(cfg.w, 0);
});

test('delayed classes arm at 22:04:35Z (the call block); EV-1 ends before the 8 h expiry; the after-pull blocks show the expiry sale', () => {
  const p1 = byTx(TX1);
  const d = p1.membrane.find((m) => m.point.windowClass === 'delayed_w04' && m.point.M === 0.9 && m.ltvMap === 'same_buffer')!;
  assert.equal(d.row.t_breach_ts, 1_760_133_863); // block 23,550,189, 22:04:23Z
  assert.equal(d.row.t_arm_ts, 1_760_133_875); // block 23,550,190, 22:04:35Z
  assert.equal(d.row.t_sale_ts, null);
  assert.equal(d.row.exposed_usd, 0);
  assert.ok(d.afterPull);
  // Expiry call = arm + W + k_exp = 1,760,133,875 + 28,800 + 12 = 1,760,162,687 (06:04:47Z), after the EV-1 end
  // 1,760,162,615 (block 23,552,570). Past the pull every block is read: block 23,552,576 has ts 1,760,162,627 + 5·12 =
  // 1,760,162,687 (the anchor at 23,552,571), still at 1.197015, where D/C > 0.90: the expiry sale lands on that block.
  assert.equal(d.afterPull.expiryCallTs, 1_760_133_875 + 28_800 + 12);
  assert.equal(d.afterPull.t_sale_ts, 1_760_162_687);
  assert.ok(d.afterPull.exposed_usd > 0);
  assert.equal(d.afterPull.unresolved, null);
  const reads = E1M_BLOCK_READS['0xe47e36457d0cf83a74ae1e45382b7a044f7abd99']!;
  assert.equal(reads.runs.at(-1)!.price_raw, '1197015022678562528036684');
  assert.ok(reads.runs.at(-1)!.block <= 23_552_576);
  // The autonomous point at M = 0.40 recovers under M before its expiry: no sale even after the pull.
  const a = p1.membrane.find((m) => m.point.windowClass === 'delayed_w95' && m.ltvMap === 'same_buffer')!;
  assert.equal(a.afterPull!.t_sale_ts, null);
});

test('Base row: positions and the incumbent row only (no oracle path), LTV at the price Morpho\'s LIF implies', () => {
  const b = out.positions.find((p) => p.chain === 'base')!;
  assert.equal(b.row.collateral, 'sAMM-USDC/cUSDO');
  assert.equal(b.row.chain_id, 8453);
  assert.equal(b.row.cluster_id, 'EV-1/morpho/sAMM-USDC_cUSDO/not_looper:debt_below_min');
  assert.equal(b.membrane.length, 0);
  assert.match(b.membraneSkipped!, /Base is not in the E1 chain pull/);
  const e = b.events[0]!;
  assert.equal(e.pxLiqSource, 'implied_from_lif');
  // LIF(0.86) = 1/(1 − 0.3·0.14) = 1/0.958; cost = repaid · (LIF − 1) = 175.627758 · 0.0438413… = 7.699756.
  assert.ok(Math.abs(e.lifCostUsd - 175.627758 * (1 / 0.958 - 1)) < 1e-9);
  assert.ok(Math.abs(e.pxLiq - (175.627758 / 0.958) / 0.000090509769878727) < 1e-3);
  // Debt at the liquidation (regression: 0.2.1 wrote the CSV's PRE-accrual 174.560128, so the position was healthy, HF
  // 1.00612, at the very price Morpho liquidated it). Morpho accrues inside liquidate() before _isHealthy, so the debt is
  // the shares at the repay's post-accrual share price: ceil(175,627,758 · 98,124,034,669,716 / 98,124,034,131,395)
  // = 175,627,758 + ceil(0.9635) = 175,627,759 raw = 175.627759 USDC.
  assert.equal(e.csv.pre_debt_assets_raw_preaccrual, '174560128');
  assert.equal(debtAtLiquidationRaw(e.csv), 175_627_759n);
  assert.equal(b.row.size_usd, 175.627759);
  assert.equal(b.start.basis, 'at_liquidation_post_accrual_debt_implied_price');
  // Collateral 0.000100823666035339 LP units × px 2,025,499.72 = $204.218307; LTV = 175.627759 / 204.218307 = 0.8600001.
  const coll = 100823666035339 / 1e18;
  assert.ok(Math.abs(b.row.ltv - 175.627759 / (coll * e.pxLiq)) < 1e-12);
  assert.ok(Math.abs(b.row.ltv - 0.8600001) < 1e-7);
  assert.ok(b.row.ltv > 0.86, 'unhealthy at the price it was liquidated at, as Morpho\'s _isHealthy found it');
  assert.ok(morphoHealthFactor(coll, b.row.size_usd, e.pxLiq, 0.86) < 1);
  // Equity $28.59 (not $29.66); the LIF cost is 26.9% of it.
  assert.ok(Math.abs(b.start.equityUsd - 28.590548) < 1e-5);
  assert.ok(Math.abs(e.lifCostUsd / b.start.equityUsd - 0.2693) < 1e-4);
  assert.equal(b.incumbentRow.size_usd, 175.627759);
});

test('debtAtLiquidationRaw: ceil(repaid · pre_shares / repaid_shares); refuses a repay with no shares or more shares than held', () => {
  assert.equal(debtAtLiquidationRaw({ repaid_assets: '100', repaid_shares: '100', pre_borrow_shares: '100' }), 100n);
  assert.equal(debtAtLiquidationRaw({ repaid_assets: '10', repaid_shares: '3', pre_borrow_shares: '7' }), 24n); // 70/3 = 23.3 → 24
  assert.throws(() => debtAtLiquidationRaw({ repaid_assets: '0', repaid_shares: '0', pre_borrow_shares: '7' }), /repaid_shares = 0/);
  assert.throws(() => debtAtLiquidationRaw({ repaid_assets: '10', repaid_shares: '8', pre_borrow_shares: '7' }), /> pre_borrow_shares/);
});

test('every-block oracle path: one tick per EV-1 block, equal to the grid and the liquidation prices; a tampered run fails', () => {
  const ORACLE = '0xe47e36457d0cf83a74ae1e45382b7a044f7abd99';
  const path = out.paths.find((x) => x.oracle === ORACLE)!;
  const reads = E1M_BLOCK_READS[ORACLE]!;
  const { start, end } = E1_CHAIN_ANCHORS;
  assert.equal(path.resolution, 'every_block');
  assert.equal(path.path.ticks.length, end.block - start.block + 1); // 3,001
  path.path.ticks.forEach((t, i) => assert.equal(t.block, start.block + i));
  assert.equal(path.gridChecked, 224);
  assert.equal(path.liquidationPricesChecked, 4); // 2 Liquidates × (pre, post)
  assert.equal(path.afterPull.length, reads.toBlock - end.block); // 300 blocks past the pull
  // The recorded runs reproduce their sha256; the reads cover every block, 3,301 in all.
  const series = expandRuns(reads.runs, reads.fromBlock, reads.toBlock);
  assert.equal(series.length, reads.reads);
  assert.equal(seriesSha256(reads.fromBlock, series), reads.sha256);
  assert.equal(reads.crosscheck.mismatches, 0);
  // The wick and the breach, by block (read by hand from the runs): 23,550,175 at 1.196298, 23,550,176 at 1.198127,
  // 23,550,189 at 1.195693.
  const px = (b: number): number => path.path.ticks[b - start.block]!.collateralPx;
  assert.ok(Math.abs(px(23_550_174) - 1.199229274613400) < 1e-12);
  assert.ok(Math.abs(px(23_550_175) - 1.196297848934423) < 1e-12);
  assert.ok(Math.abs(px(23_550_188) - 1.198127208726083) < 1e-12);
  assert.ok(Math.abs(px(23_550_189) - 1.195692940337566) < 1e-12);
  // Every tick's ts is data/chain/e1 blocks' ts for that block.
  const ts = new Map(loadChainTable('e1', 'blocks').map((b) => [b.block, b.ts]));
  for (const t of path.path.ticks) assert.equal(t.ts, ts.get(t.block));
  // Negative controls: a run whose price differs from the grid, or runs that miss the recorded sha256, are refused.
  const grid = loadChainTable('e1', 'morpho_oracle_paths');
  const liqs = loadChainTable('e1', 'morpho_liquidations').filter((l) => l.market_id === MARKET);
  // (a) the run that ends the wick (block 23,550,176) moved 2 blocks later: the sha256 no longer matches; with a matching
  // sha256 the grid sample at 23,550,177 (1.198127) disagrees.
  const k = reads.runs.findIndex((r) => r.block === 23_550_176);
  const shifted = { ...reads, runs: reads.runs.map((r, i) => (i === k ? { ...r, block: 23_550_178 } : r)) };
  assert.throws(() => e1MorphoOraclePath(ORACLE, grid, liqs, 24, ts, shifted), /sha256/);
  const series2 = expandRuns(shifted.runs, reads.fromBlock, reads.toBlock);
  assert.throws(() => e1MorphoOraclePath(ORACLE, grid, liqs, 24, ts, { ...shifted, sha256: seriesSha256(reads.fromBlock, series2) }),
    /grid .* at block 23550177/);
  // (b) the wick run itself moved 1 block later: the Liquidate's post price at 23,550,175 disagrees.
  const w = reads.runs.findIndex((r) => r.block === 23_550_175);
  const late = reads.runs.map((r, i) => (i === w ? { ...r, block: 23_550_176 } : i === w + 1 ? { ...r, block: 23_550_177 } : r));
  const series3 = expandRuns(late, reads.fromBlock, reads.toBlock);
  assert.throws(() => e1MorphoOraclePath(ORACLE, grid, liqs, 24, ts, { ...reads, runs: late, sha256: seriesSha256(reads.fromBlock, series3) }),
    /liquidation post .* at 23550175/);
  // (c) an oracle with no recorded block reads is refused (no grid-only fallback).
  assert.throws(() => e1MorphoOraclePath(`0x${'0'.repeat(40)}`, grid, liqs, 24, ts), /no every-block price\(\) reads/);
});

test('MQ-7: 10 of 32 USDe-family markets used a market-price oracle; only sUSDe/USDT 0.915 was liquidated (2 logs, $199,951.21, no bad debt)', () => {
  const q = out.mq7;
  assert.equal(q.usdeFamilyMarkets, 32);
  assert.equal(q.marketPriced.length, 10);
  assert.equal(q.fixedOrFundamental.markets, 22);
  assert.equal(q.fixedOrFundamental.liquidations, 0);
  const hit = q.marketPriced.filter((m) => m.liquidations > 0);
  assert.deepEqual(hit.map((m) => m.market_id), [MARKET]);
  assert.equal(hit[0]!.oracle, '0xe47e36457d0cf83a74ae1e45382b7a044f7abd99');
  assert.equal(q.liquidatedMarketPriced.logs, 2);
  // 199,825.180042 + 126.029093 = 199,951.209135 (the two CSV rows).
  assert.ok(Math.abs(q.liquidatedMarketPriced.repaidUsd - 199_951.209135) < 1e-6);
  assert.equal(q.liquidatedMarketPriced.badDebtUsd, 0);
  assert.ok(Math.abs(q.liquidatedMarketPriced.lifCostUsd - (5_228.878491 + 3.297835)) < 1e-5);
  assert.equal(q.csvRowsInUsdeFamily, 2);
  assert.equal(q.csvAgreesWithChain, true);
  assert.match(q.answer, /only sUSDe\/USDT 0\.915 had liquidations/);
});

test('privacy: no clear wallet address leaves the module; wallet_hash = sha256(salt:address)', () => {
  const tables = JSON.stringify([out.positionRows, out.replays, e1MorphoVenueRows(out), e1MorphoOraclePathRows(out), e1MorphoProxyEntries(out)]);
  for (const r of loadOct10Morpho().rows) {
    assert.ok(!tables.includes(r.borrower), 'borrower address in a table');
    assert.ok(!tables.includes(r.caller), 'caller address in a table');
  }
  const p1 = byTx(TX1);
  const addr = p1.events[0]!.csv.borrower;
  assert.equal(p1.row.wallet_hash, createHash('sha256').update(`${DEV_SALT}:${addr}`).digest('hex'));
  assert.equal(out.hashSalt, 'dev');
});

test('rows: unique replay ids, every row EV-1, Membrane rows E = 0 on the incumbent oracle, looper cells only from the looper', () => {
  assert.equal(out.replays.length, 3 + 2 * 11);
  assert.equal(new Set(out.replays.map((r) => r.replay_id)).size, out.replays.length);
  for (const r of out.replays) {
    assert.equal(r.event_id, 'EV-1');
    assert.equal(r.oracle_id, 'incumbent');
    if (r.protocol === 'membrane') {
      assert.equal(r.venue_id, 'none');
      assert.equal(r.p_over_d, 0);
      assert.equal(r.recalled_usd, 0);
      assert.equal(r.mechanism, 'spec');
      assert.equal(r.tm_scenario, 'TM-unbound');
    }
  }
  const looperCells = new Set(byTx(TX1).membrane.map((m) => m.row.cell_key));
  assert.equal(out.usdLoopCells.length, 11);
  for (const c of out.usdLoopCells) assert.ok(looperCells.has(c));
  assert.equal(out.positionRows.length, 3);
  const path = e1MorphoOraclePathRows(out);
  assert.equal(path.length, 3001); // one row per block of EV-1, 23,549,570 … 23,552,570 (E1M_BLOCK_READS)
  assert.equal(e1MorphoVenueRows(out).length, 2);
  // Each row has exactly its table's columns (build.ts writes them with REPLAY_COLUMNS / POSITION_COLUMNS).
  for (const r of out.replays) assert.deepEqual(Object.keys(r).sort(), [...REPLAY_COLUMNS].sort());
  for (const r of out.positionRows) assert.deepEqual(Object.keys(r).sort(), [...POSITION_COLUMNS].sort());
});
