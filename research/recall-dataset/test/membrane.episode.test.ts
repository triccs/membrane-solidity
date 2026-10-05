// Episode runner tests (spec §4.1 keeper schedule, §4.3 outcome fields, §4.4 first-come). Hand-derived values.
import { test } from 'node:test';
import assert from 'node:assert/strict';

import type { PricePath, RecallPull, RecallVenue, Tick, MembraneConfig } from '../src/common/contracts.ts';
import { makeConfig } from '../src/membrane/params.ts';
import { runEpisode, runEpisodes, KEEPER_RULES } from '../src/membrane/episode.ts';
import { FixedVenue, constantSale } from '../src/membrane/mocks.ts';
import { buildSyntheticCuratorVault } from '../src/membrane/curatorVault.ts';

const close = (a: number, b: number, tol: number, msg?: string): void => {
  assert.ok(Math.abs(a - b) <= tol, `${msg ?? ''} expected ${b} ± ${tol}, got ${a}`);
};

/** A path of `n` ticks, 12 s apart, block = index; price from `px(i)`; optional unpriceable set. */
function mkPath(n: number, px: (i: number) => number, unpriceable: Set<number> = new Set()): PricePath {
  const ticks: Tick[] = [];
  for (let i = 0; i < n; i++) {
    const p = px(i);
    ticks.push({ block: i, ts: 12 * i, collateralPx: p, marketPx: p, unpriceable: unpriceable.has(i) });
  }
  return { id: 'test', ticks, proxy: 'none' };
}

/** A venue whose deliverable appears at `fromBlock` (journaled like a reverting tx). */
class ScheduledVenue implements RecallVenue {
  readonly id: string;
  fromBlock: number;
  toBlock: number;
  amount: number;
  taken = 0;
  journal: number[] = [];
  constructor(id: string, fromBlock: number, amount: number, toBlock = Infinity) {
    this.id = id; this.fromBlock = fromBlock; this.amount = amount; this.toBlock = toBlock;
  }
  avail(block: number): number {
    return block >= this.fromBlock && block < this.toBlock ? Math.max(0, this.amount - this.taken) : 0;
  }
  probe(block: number): number { return this.avail(block); }
  pull(block: number, _o: string, ask: number): RecallPull {
    const d = Math.min(ask, this.avail(block));
    this.taken += d;
    this.journal.push(d);
    return { delivered: d, fromBuffer: d, converted: 0, transmuterFee: 0, strandedCdt: 0, reverted: false };
  }
  rollback(): void { for (const d of this.journal) this.taken -= d; this.journal = []; }
  commit(): void { this.journal = []; }
}

const noDelay = (over: Partial<MembraneConfig> = {}): MembraneConfig =>
  makeConfig({ windowClass: 'no_delay', M: 0.96, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 60, kExpS: 3600, ...over });
const delayed = (over: Partial<MembraneConfig> = {}): MembraneConfig =>
  makeConfig({ windowClass: 'delayed_w04', M: 0.9, returnLeg: 'master', tm: 'TM-unbound', kFirstS: 60, kExpS: 3600, ...over });

// D = 950,000 on 1,000,000 units: L = 0.95 at px 1; px = 0.95/0.962 puts L at 0.962.
const PX962 = 0.95 / 0.962;
const POS = { owner: 'subject', collateralUnits: 1_000_000, debtUsd: 950_000, deployedUsd: 0 };

test('no-delay: breach, k_first latency, one call that sells; first-episode timing fields', () => {
  const path = mkPath(40, (i) => (i >= 10 ? PX962 : 1));
  const r = runEpisode(POS, path, noDelay(), [], constantSale(0));
  assert.equal(r.t_breach_ts, 120);                      // block 10
  assert.equal(r.t_sale_ts, 180);                        // first tick ≥ 120 + 60
  assert.equal(r.breach_to_sale_s, 60);
  assert.equal(r.t_arm_ts, null);
  assert.equal(r.n_calls, 1);
  assert.equal(r.cured, false);
  assert.equal(r.recalled_usd, 0);
  // X at the call: (D − B·C)/(1 − B) with C = 1e6·PX962
  const C = 1_000_000 * PX962;
  close(r.exposed_usd, (950_000 - 0.93 * C) / 0.07, 1e-6);
  assert.equal(r.rc, 0);
  assert.ok(r.landing_ltv! > 0.93 && r.landing_ltv! < 0.96);
  assert.equal(r.episodes.length, 1);
  assert.ok(r.labels.includes(`keeper:${KEEPER_RULES[0]}`));
});

test('recovered wick: L ≤ M at the call block → no call; the next L > M is a new breach', () => {
  // L > M at blocks 10-11 only (recovers before 120 + 60 = 180); breaches again from block 20.
  const path = mkPath(40, (i) => ((i >= 10 && i < 12) || i >= 20 ? PX962 : 1));
  const r = runEpisode(POS, path, noDelay(), [], constantSale(0));
  assert.equal(r.t_breach_ts, 240);
  assert.equal(r.t_sale_ts, 300);
  assert.equal(r.n_calls, 1);
});

test('a dip inside the k_first window does not reset the breach: only the call block counts', () => {
  // L > M at block 10, ≤ M at 12-13, > M again from 14: the call at block 15 (ts 180) keeps t_breach = 120.
  const path = mkPath(40, (i) => (i >= 10 && !(i === 12 || i === 13) ? PX962 : 1));
  const r = runEpisode(POS, path, noDelay(), [], constantSale(0));
  assert.equal(r.t_breach_ts, 120);
  assert.equal(r.t_sale_ts, 180);
});

test('unpriceable ticks block calls: the call lands on the first priceable tick', () => {
  const path = mkPath(40, (i) => (i >= 10 ? PX962 : 1), new Set([15, 16, 17]));
  const r = runEpisode(POS, path, noDelay(), [], constantSale(0));
  assert.equal(r.t_sale_ts, 12 * 18);
  assert.equal(r.unpriceableTicks, 3);
});

test('no-delay cure: the recall reaches R_cure → cured, RC = 1, the whole debt is recalled; fees leave C and the claim falls', () => {
  const cv = buildSyntheticCuratorVault({ clusterId: 'k', venueId: 'v', variant: 'b0', returnLeg: 'carry', policy: 'baseline',
    depositors: [{ owner: 'subject', principalUsd: 1_000_000 }], tm: 'TM-unbound', externalLiquidity: (_b, r) => r, entryKind: 'dv' });
  const path = mkPath(30, (i) => (i >= 10 ? PX962 : 1));
  const r = runEpisode({ ...POS, deployedUsd: 1_000_000 }, path, noDelay(), [cv], constantSale(0));
  assert.equal(r.cured, true);
  assert.equal(r.rc, 1);
  assert.equal(r.exposed_usd, 0);
  assert.equal(r.t_sale_ts, null);
  assert.equal(r.breach_to_sale_s, null);
  // probe = min(1e6, 0.95·1e6) = 950,000 = the whole debt → recalled in full (carry: fee-free)
  close(r.recalled_usd, 950_000, 1e-6);
  assert.equal(r.transmuter_fee_usd, 0);
  assert.ok(r.keeper_fee_usd + r.stipend_usd + r.protocol_fee_usd > 0, 'a curing recall still pays fees from collateral');
  assert.ok(r.finalState.collateralUnits < 1_000_000);
  assert.equal(r.finalState.debtUsd, 0);
  // claim reduced as the code does: 950,000 of value burned, principal pro rata
  close(cv.owner('subject').principalUsd, 50_000, 1e-6);
  assert.ok(r.cure_margin_usd! > 0);
});

test('delayed: the first call arms; a cure call lands at the first block where the deliverable reaches R_cure', () => {
  // D 920k / C 1e6 → L 0.92 ∈ (M, T]; from block 5. Venue liquidity of 30,000 appears at block 100.
  const pos = { owner: 'a', collateralUnits: 1_000_000, debtUsd: 920_000, deployedUsd: 30_000 };
  const v = new ScheduledVenue('v', 100, 30_000);
  const path = mkPath(200, () => 1);
  const r = runEpisode(pos, path, delayed(), [v], constantSale(0));
  assert.equal(r.t_breach_ts, 0);
  assert.equal(r.t_arm_ts, 60);                  // first tick ≥ 0 + 60
  assert.equal(r.cured, true);
  assert.equal(r.n_calls, 2);
  assert.equal(r.calls[1].reason, 'cure');
  assert.equal(r.calls[1].outcome.ts, 1200);     // block 100: R_cure = 20,000 ≤ 30,000 deliverable
  assert.equal(r.recalled_usd, 30_000);
  assert.equal(r.t_sale_ts, null);
});

test('delayed: with nothing to recall, the expiry call at t_arm + W + k_exp sells (DelayExpired, stipend only)', () => {
  const pos = { owner: 'a', collateralUnits: 1_000_000, debtUsd: 920_000, deployedUsd: 0 };
  const path = mkPath(3000, () => 1); // 36,000 s
  const r = runEpisode(pos, path, delayed(), [], constantSale(0.01));
  assert.equal(r.t_arm_ts, 60);
  assert.equal(r.t_sale_ts, 60 + 28_800 + 3600);
  assert.equal(r.breach_to_sale_s, 60 + 28_800 + 3600);
  const sale = r.calls.find((c) => c.reason === 'expiry')!;
  assert.equal(sale.outcome.lane, 'DelayExpired');
  assert.equal(r.keeper_fee_usd, 0, 'ramp from T is 0 below T');
  close(r.stipend_usd, 20, 1e-9);
  assert.ok(r.liq_discount_usd > 0);
});

test('delayed: a mid-window call at D/C > T that the recall pulls under T rolls back (baseline) or commits (commit_partial_recall_unpaid)', () => {
  // Arm at L 0.92. At block 50 the price falls to 0.97 → L = 0.9485 > T = 0.936. Venue liquidity 30,000
  // appears at block 50: L′ = 890k/970k = 0.9175 ∈ (M, T] → TimerActive.
  const pos = { owner: 'a', collateralUnits: 1_000_000, debtUsd: 920_000, deployedUsd: 30_000 };
  const path = mkPath(3000, (i) => (i >= 50 ? 0.97 : 1));
  const base = runEpisode(pos, path, delayed(), [new ScheduledVenue('v', 50, 30_000)], constantSale(0));
  const attempts = base.calls.filter((c) => c.reason === 'mid_window_above_T' || c.reason === 'poke');
  // §4.1: a call at every tick in (t_arm, t_arm + W) with pre-recall D/C > T and deliverable > 0: blocks 50 … 2404
  // (ts 600 … 28,848 < t_arm + W = 28,860), every one reverting TimerActive, sent by the borrower or a bot. The 7
  // ticks that are also the hourly calls (t_arm + n·3,600) carry the reason `poke`: one call each, not two.
  assert.equal(attempts.length, 2404 - 50 + 1);
  assert.equal(attempts.filter((c) => c.reason === 'poke').length, 7);
  assert.ok(attempts.every((c) => c.outcome.kind === 'timer_active' && c.outcome.reverted && c.sender === 'borrower_or_bot'));
  assert.equal(attempts[attempts.length - 1].outcome.ts, 28_848);
  // The largest rolled-back recall per episode, not the sum of 2,355 re-probes of the same 30k.
  assert.equal(base.recall_rolled_back_usd, 30_000);
  assert.equal(base.episodes[0].midWindowCalls, attempts.length);
  // Expiry call: recall 30k again (commits), L′ ≤ T → DelayExpired sale on the code-form target.
  assert.equal(base.t_sale_ts, 60 + 28_800 + 3600);
  assert.equal(base.recalled_usd, 30_000);
  const C = 970_000;
  close(base.exposed_usd, (920_000 * (890 / 970 - 0.87)) / ((890 / 970) * 0.13) - 30_000, 1e-6);

  const cpr = runEpisode(pos, path, delayed({ policy: 'commit_partial_recall_unpaid' }), [new ScheduledVenue('v', 50, 30_000)], constantSale(0));
  const att2 = cpr.calls.filter((c) => c.reason === 'mid_window_above_T');
  assert.equal(att2.length, 1, 'once the recall commits the vault has nothing left to deliver: no further mid-window call');
  assert.equal(att2[0].outcome.kind, 'partial_recall');
  assert.equal(att2[0].outcome.reverted, false);
  assert.equal(cpr.recall_rolled_back_usd, 0);
  // The committed recall leaves L = 0.9175 ≤ T: no paid call until expiry, which then sells the consistent form —
  // LARGER than the baseline's code form here, because the baseline recalls the same 30k again at the selling
  // call and the code form keeps it in the target (spec §4.3: code form = consistent − E·(1 − f)).
  assert.equal(cpr.t_sale_ts, 60 + 28_800 + 3600);
  close(cpr.exposed_usd, (890_000 - 0.87 * C) / 0.13, 1e-6);
  assert.ok(cpr.exposed_usd > base.exposed_usd);
  assert.ok(cpr.labels.includes('counterfactual:commit_partial_recall_unpaid'));
});

test('OQ-2: liquidity present mid-window but gone at expiry — commit_partial_recall_unpaid shrinks the later sale', () => {
  // Same setup, but the venue's 30k is reachable only in blocks [50, 60).
  const pos = { owner: 'a', collateralUnits: 1_000_000, debtUsd: 920_000, deployedUsd: 30_000 };
  const path = mkPath(3000, (i) => (i >= 50 ? 0.97 : 1));
  const base = runEpisode(pos, path, delayed(), [new ScheduledVenue('v', 50, 30_000, 60)], constantSale(0));
  const cpr = runEpisode(pos, path, delayed({ policy: 'commit_partial_recall_unpaid' }), [new ScheduledVenue('v', 50, 30_000, 60)], constantSale(0));
  // baseline: the recall is thrown away at block 50; at block 60 the liquidity is gone, L = 0.9485 > T, so a paid
  // BrokeWindow call sells R_liq(920k, 970k) = (920,000 − 0.87·970,000)/0.13 at once. Fees (ramp from T) leave
  // it at 90.18% > M, so a second episode arms and sells at its expiry.
  assert.equal(base.recall_rolled_back_usd, 30_000);
  assert.equal(base.t_sale_ts, 720);
  assert.equal(base.calls.find((c) => c.outcome.ts === 720)!.outcome.lane, 'BrokeWindow');
  close(base.episodes[0].exposedUsd, (920_000 - 0.87 * 970_000) / 0.13, 1e-6);
  assert.equal(base.episodes.length, 2);
  // committed: L′ = 0.9175 ≤ T, so the sale waits for expiry and sells (890,000 − 0.87·970,000)/0.13:
  // 30k of committed recall displaces 30,000/(1 − B) ≈ 230,769 of sale.
  assert.equal(cpr.recalled_usd, 30_000);
  assert.equal(cpr.t_sale_ts, 60 + 28_800 + 3600);
  assert.equal(cpr.episodes.length, 1);
  close(cpr.exposed_usd, (890_000 - 0.87 * 970_000) / 0.13, 1e-6);
  close(base.episodes[0].exposedUsd - cpr.episodes[0].exposedUsd, 30_000 / 0.13, 1e-6);
});

// ---------------------------------------------------------------------------------------------------------
// §4.1 hourly mid-window calls (delayed_w04, M 0.9, T 0.936, W 8h, k_poke 3,600 s) — hand-derived
// Position: 1,000,000 units at $1, D = 920,000 (L 0.92 ∈ (M, T]); R_cure = 920,000 − 900,000 = 20,000.
// Breach at ts 0, arming call at ts 60 (k_first 60 s): t_arm = 60. Hourly calls fall at 60 + n·3,600, n = 1…7;
// the expiry call at t_arm + W + k_exp = 60 + 28,800 + 3,600 = 32,460. Ticks every 12 s, price flat at $1.
// ---------------------------------------------------------------------------------------------------------

const POKE_POS = { owner: 'p', collateralUnits: 1_000_000, debtUsd: 920_000, deployedUsd: 10_000 };
const EXPIRY_TS = 60 + 28_800 + 3600;

test('§4.1 poke under _unpaid: an hourly call commits a 10k partial recall; the expiry sale is sized on the reduced debt', () => {
  // The vault can deliver 10,000 only in blocks [100, 400) (ts 1,200 … 4,788): < R_cure, so no paid cure call;
  // the first hourly call (ts 3,660, block 305) is the only call that can reach it.
  const path = mkPath(3000, () => 1);
  const venue = () => new ScheduledVenue('v', 100, 10_000, 400);
  const base = runEpisode(POKE_POS, path, delayed(), [venue()], constantSale(0));
  const un = runEpisode(POKE_POS, path, delayed({ policy: 'commit_partial_recall_unpaid' }), [venue()], constantSale(0));
  for (const r of [base, un]) {
    assert.deepEqual(r.calls.map((c) => c.reason), ['first', 'poke', 'expiry'], 'later pokes have nothing to recall');
    assert.equal(r.calls[1].outcome.ts, 3660);
    assert.equal(r.calls[1].sender, 'borrower_or_bot');
    assert.equal(r.t_arm_ts, 60);
    assert.equal(r.t_sale_ts, EXPIRY_TS);
    assert.equal(r.calls[2].outcome.lane, 'DelayExpired');
  }
  // baseline: the poke reverts TimerActive (10k rolled back); expiry sells (920,000 − 0.87·1,000,000)/0.13 = 384,615.38
  assert.equal(base.calls[1].outcome.revertReason, 'TimerActive');
  assert.equal(base.recall_rolled_back_usd, 10_000);
  assert.equal(base.recalled_usd, 0);
  close(base.exposed_usd, 50_000 / 0.13, 1e-6);
  close(base.exposed_usd, 384_615.38, 0.01);
  // _unpaid: the poke commits; D = 910,000 at expiry → (910,000 − 870,000)/0.13 = 307,692.31; nobody is paid for it.
  assert.equal(un.calls[1].outcome.kind, 'partial_recall');
  assert.equal(un.recall_rolled_back_usd, 0);
  assert.equal(un.recalled_usd, 10_000);
  assert.equal(un.episodes[0].partialRecalledUsd, 10_000);
  close(un.exposed_usd, 40_000 / 0.13, 1e-6);
  close(un.exposed_usd, 307_692.31, 0.01);
  close(base.exposed_usd - un.exposed_usd, 10_000 / 0.13, 1e-6, 'each committed dollar displaces 1/(1 − B) of sale (§4.3)');
  assert.equal(un.keeper_fee_usd, 0, 'ramp from T is 0 at L′ 0.91 < T, and the poke pays nobody');
  close(un.stipend_usd, 20, 1e-9);
  close(un.protocol_fee_usd, 0.01 * (40_000 / 0.13), 1e-6);
  assert.equal(un.cured, false);
  close(un.rc!, 10_000 / (10_000 + 40_000 / 0.13), 1e-12);
});

test('§4.1 poke under _paid: the keeper is paid E·(ramp + liqFee) from collateral, no stipend; the sale follows from the new C', () => {
  const path = mkPath(3000, () => 1);
  const r = runEpisode(POKE_POS, path, delayed({ policy: 'commit_partial_recall_paid' }), [new ScheduledVenue('v', 100, 10_000, 400)],
    constantSale(0));
  assert.deepEqual(r.calls.map((c) => c.reason), ['first', 'poke', 'expiry']);
  const poke = r.calls[1];
  assert.equal(poke.sender, 'keeper');
  assert.equal(poke.outcome.kind, 'partial_recall');
  // ramp = (0.92 − 0.90)/0.92 = 1/46 at the raw pre-recall L; fee = 10,000·(1/46 + 1%) = 217.39 + 100.00
  close(poke.outcome.fees!.keeperRampUsd, 10_000 / 46, 1e-9);
  close(poke.outcome.fees!.protocolUsd, 100, 1e-9);
  assert.equal(poke.outcome.fees!.stipendUsd, 0);
  const C1 = 1_000_000 - 10_000 * (1 / 46 + 0.01);                 // 999,682.6087
  close(poke.outcome.collateralUnitsAfter, C1, 1e-6);
  // expiry: D 910,000 on C1 → L′ 0.910289 ≤ T; X = (910,000 − 0.87·C1)/0.13 = 309,816.39
  const X = (910_000 - 0.87 * C1) / 0.13;
  close(r.exposed_usd, X, 1e-6);
  close(r.exposed_usd, 309_816.39, 0.01);
  close(r.keeper_fee_usd, 10_000 / 46, 1e-9, 'the sale itself pays no ramp (L′ < T)');
  close(r.protocol_fee_usd, 100 + 0.01 * X, 1e-6);
  close(r.stipend_usd, 20, 1e-9, 'stipend on the sale only');
  assert.equal(r.recall_rolled_back_usd, 0);
});

test('§4.1 hourly calls: n = 1…7 only (none at or after t_arm + W); baseline rolls back the largest recall, not the sum', () => {
  // The 10k stays deliverable through expiry: every hourly call re-probes it.
  const path = mkPath(3000, () => 1);
  const base = runEpisode(POKE_POS, path, delayed(), [new ScheduledVenue('v', 100, 10_000)], constantSale(0));
  const pokes = base.calls.filter((c) => c.reason === 'poke');
  assert.deepEqual(pokes.map((c) => c.outcome.ts), [3660, 7260, 10_860, 14_460, 18_060, 21_660, 25_260]);
  assert.ok(pokes.every((c) => c.outcome.reverted && c.outcome.revertReason === 'TimerActive' && c.outcome.rolledBack === 10_000));
  assert.equal(base.recall_rolled_back_usd, 10_000, 'max per episode, not 7 × 10,000');
  assert.equal(base.n_calls, 9);                                   // arm + 7 pokes + expiry
  assert.equal(base.episodes[0].midWindowCalls, 7);
  // The expiry call recalls the 10k itself and sells the code form: 920,000·(0.91 − 0.87)/(0.91·0.13) − 10,000.
  const code = (920_000 * 0.04) / (0.91 * 0.13) - 10_000;
  close(base.exposed_usd, code, 1e-6);
  // _unpaid commits it at the first poke; the expiry recalls nothing and sells the consistent form (40,000/0.13).
  // §4.3: with the same liquidity still there at the sale, committing early makes the sale LARGER by
  // E·(1 − (L′ − B)/(L′(1 − B))) = 10,000·(1 − 0.04/0.1183) = 6,618.77.
  const un = runEpisode(POKE_POS, path, delayed({ policy: 'commit_partial_recall_unpaid' }), [new ScheduledVenue('v', 100, 10_000)],
    constantSale(0));
  assert.deepEqual(un.calls.map((c) => c.reason), ['first', 'poke', 'expiry']);
  close(un.exposed_usd, 40_000 / 0.13, 1e-6);
  close(un.exposed_usd - base.exposed_usd, 10_000 * (1 - 0.04 / (0.91 * 0.13)), 1e-6);
  close(un.exposed_usd - base.exposed_usd, 6618.77, 0.01);
});

test('§4.1 poke at a tick with D/C ≤ M is skipped (no liquidation call passes the Cdp gate); the next hour fires', () => {
  // Price 1.05 in ts [3,600, 3,700): L = 0.876 < M at the first hourly tick (3,660); back to $1 after.
  const path = mkPath(3000, (i) => (12 * i >= 3600 && 12 * i < 3700 ? 1.05 : 1));
  const r = runEpisode(POKE_POS, path, delayed({ policy: 'commit_partial_recall_unpaid' }), [new ScheduledVenue('v', 100, 10_000)],
    constantSale(0));
  assert.deepEqual(r.calls.map((c) => c.reason), ['first', 'poke', 'expiry']);
  assert.equal(r.calls[1].outcome.ts, 7260);
  assert.equal(r.calls[1].outcome.kind, 'partial_recall');
  assert.equal(r.t_arm_ts, 60, 'the timer was not cleared (the solvent-branch call is not sent)');
});

test('repeat episodes: a second breach after a sale opens a new episode; sums cover both, timing the first', () => {
  // Sale at 180 lands near 94.4%; at block 40 the price falls 3% more → new breach.
  const path = mkPath(80, (i) => (i >= 40 ? PX962 * 0.97 : i >= 10 ? PX962 : 1));
  const r = runEpisode(POS, path, noDelay(), [], constantSale(0.005));
  assert.equal(r.episodes.length, 2);
  assert.equal(r.n_calls, 2);
  assert.equal(r.t_sale_ts, 180);
  assert.equal(r.episodes[1].tBreachTs, 480);
  close(r.exposed_usd, r.episodes[0].exposedUsd + r.episodes[1].exposedUsd, 1e-9);
  assert.equal(r.cured, false);
});

test('LiquidationRaisedLtv: a no-delay position in the lock band reverts; the keeper retries when a call would commit', () => {
  // M 96%, stipend 0: lock band above 97.51%. L jumps to 0.98 at block 10 (call reverts), falls to 0.97 at 30.
  const cfg = noDelay({ stipendUsd: 0 });
  const path = mkPath(60, (i) => (i >= 30 ? 0.95 / 0.97 : i >= 10 ? 0.95 / 0.98 : 1));
  const r = runEpisode(POS, path, cfg, [], constantSale(0));
  assert.equal(r.raised_ltv_revert, true);
  close(r.raisedLtvRevertLtvs[0], 0.98, 1e-12);
  assert.equal(r.calls[0].reason, 'first');
  assert.equal(r.calls[1].reason, 'retry');
  assert.equal(r.t_sale_ts, 360);
  assert.equal(r.n_calls, 2);
});

test('first-come across owners on one CuratorVault: the serve order decides who cures', () => {
  // Two owners, 500k each; the venue pays at most 30k per block (cumulative seam). Each position needs
  // R_cure = 2,000 + … but recalls up to its whole debt: the first caller takes the block's liquidity.
  const build = () => buildSyntheticCuratorVault({ clusterId: 'k', venueId: 'v', variant: 'b0', returnLeg: 'carry',
    policy: 'baseline', depositors: [{ owner: 'a', principalUsd: 500_000 }, { owner: 'b', principalUsd: 500_000 }],
    tm: 'TM-unbound', externalLiquidity: (_b, r) => Math.min(r, 30_000), entryKind: 'dv' });
  const pa = { owner: 'a', collateralUnits: 1_000_000, debtUsd: 950_000, deployedUsd: 500_000 };
  const pb = { owner: 'b', collateralUnits: 1_000_000, debtUsd: 950_000, deployedUsd: 500_000 };
  const path = mkPath(20, (i) => (i >= 5 ? PX962 : 1));
  const [ra, rb] = runEpisodes([pa, pb], path, noDelay(), [build()], constantSale(0));
  // a: DV idle 12.5k + CDT 12.5k (stranded? no: idle first) + 30k venue → ≥ R_cure (≈ 1,975) → cured
  assert.equal(ra.cured, true);
  assert.ok(ra.recalled_usd > rb.recalled_usd, 'the first caller takes the block’s liquidity');
  const [rb2, ra2] = runEpisodes([pb, pa], path, noDelay(), [build()], constantSale(0));
  close(rb2.recalled_usd, ra.recalled_usd, 1e-6);
  close(ra2.recalled_usd, rb.recalled_usd, 1e-6);
});

test('carry vs master on the same path: master pays the Transmuter fee on recall, carry does not', () => {
  const run = (leg: 'master' | 'carry') => {
    const cv = buildSyntheticCuratorVault({ clusterId: 'k', venueId: 'v', variant: 'b0', returnLeg: leg, policy: 'baseline',
      depositors: [{ owner: 'subject', principalUsd: 100_000 }], tm: 'TM-unbound', externalLiquidity: (_b, r) => r, entryKind: 'dv' });
    return runEpisode({ ...POS, deployedUsd: 100_000 }, mkPath(30, (i) => (i >= 10 ? PX962 : 1)),
      noDelay({ returnLeg: leg }), [cv], constantSale(0));
  };
  const m = run('master');
  const c = run('carry');
  // probe = 0.95·100,000 = 95,000; master converts 95,000 USDC at 1% → delivers 94,050
  close(m.transmuter_fee_usd, 950, 1e-6);
  close(m.recalled_usd, 94_050, 1e-6);
  assert.equal(c.transmuter_fee_usd, 0);
  close(c.recalled_usd, 95_000, 1e-6);
  assert.ok(c.labels.includes('master_lanes_and_ban_with_carry_return_leg'));
  assert.ok(c.labels.includes('cv-syn-k-v-b0:synthetic_curator_vault'));
  assert.ok(c.labels.includes('cv-syn-k-v-b0:tm:TM-unbound'));
});

test('venue ban persists across the episode: a zero-delta venue is skipped by later calls', () => {
  const silent = new FixedVenue({ id: 's', balance: 0, reported: 100, silent: true });
  const path = mkPath(80, (i) => (i >= 40 ? PX962 * 0.97 : i >= 10 ? PX962 : 1));
  const r = runEpisode(POS, path, noDelay(), [silent], constantSale(0));
  assert.equal(r.venue_banned, true);
  assert.equal(silent.asks.length, 1, 'banned for 24h: the second episode skips it');
  assert.deepEqual(r.finalState.deployedTo, [], 'master removes the pointer');
});

test('carry line: master\'s 1-day ban with the pointer removed by default; carry_ban_12h bans 12h and keeps the pointer', () => {
  const path = mkPath(80, (i) => (i >= 40 ? PX962 * 0.97 : i >= 10 ? PX962 : 1));
  for (const [policy, banS, pointer] of [['baseline', 86_400, []], ['carry_ban_12h', 43_200, ['s']]] as const) {
    const silent = new FixedVenue({ id: 's', balance: 0, reported: 100, silent: true });
    const bans = new Map<string, number>();
    const r = runEpisode(POS, path, noDelay({ returnLeg: 'carry', policy }), [silent], constantSale(0), { bans });
    assert.equal(r.venue_banned, true);
    assert.equal(bans.get('s'), 180 + banS, 'banned at the first call (ts 180)');
    assert.deepEqual(r.finalState.deployedTo, [...pointer]);
    assert.equal(silent.asks.length, 1, 'the second episode (ts 480) skips the banned venue either way');
    assert.ok(r.labels.includes('master_lanes_and_ban_with_carry_return_leg'));
  }
});

test('recall_to_B (owner direction 2026-10-05, not built): the position lands at B, a later fall re-breaches it, and a venue that pays less then sells', () => {
  // D = 950,000 on 1,000,000 units. Blocks 10–29 at L = 0.962; from block 30 the price falls to 0.95 (L ≈ 0.967 after the
  // first cure's fees). The venue pays up to $2M until block 25 and nothing after (the worst side of a pull end).
  const path = mkPath(50, (i) => (i >= 30 ? 0.95 : i >= 10 ? PX962 : 1));
  const run = (policy: 'baseline' | 'recall_to_B') => {
    const v = new ScheduledVenue('v', 0, 2_000_000, 25);
    return runEpisode({ ...POS, deployedUsd: 950_000 }, path, noDelay({ policy }), [v], constantSale(0));
  };
  const b = run('baseline');
  const t = run('recall_to_B');
  // baseline (master today): the call at block 15 asks the whole debt, gets it, and the position is closed out of debt.
  assert.equal(b.episodes.length, 1);
  assert.equal(b.cured, true);
  close(b.recalled_usd, 950_000, 1e-6);
  assert.equal(b.exposed_usd, 0);
  // recall_to_B: the call at block 15 asks D − B·C = 950,000 − 0.93 × 987,525.99 = $31,600.83 and lands at 0.930378 after fees
  const C15 = 1_000_000 * PX962;
  const ask = 950_000 - 0.93 * C15;
  close(t.calls[0]!.outcome.recallTarget, ask, 1e-6);
  const fee = ask * ((0.962 - 0.96) / 0.962 + 0.01) + 20;
  close(t.episodes[0]!.landingLtv!, (950_000 - ask) / (C15 - fee), 1e-9);
  assert.deepEqual(t.episodes.map((e) => e.outcome), ['cure', 'sale']);
  assert.equal(t.cured, false);                          // a second breach at block 30 meets a venue that pays 0
  const sale = t.calls.find((c) => c.outcome.kind === 'sell')!;
  assert.equal(sale.outcome.E, 0);
  assert.equal(sale.outcome.venues[0]!.skip, 'zero_retrievable');
  assert.ok(t.exposed_usd > 400_000, `X ${t.exposed_usd}`);
  close(t.recalled_usd, ask, 1e-6);
  assert.equal(t.landing_ltv, t.episodes[0]!.landingLtv); // landing_ltv is the first episode's
});
