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

test('delayed: a break attempt that the recall pulls under T rolls back (baseline) or commits (commit_partial_recall)', () => {
  // Arm at L 0.92. At block 50 the price falls to 0.97 → L = 0.9485 > T = 0.936. Venue liquidity 30,000
  // appears at block 50: L′ = 890k/970k = 0.9175 ∈ (M, T] → TimerActive.
  const pos = { owner: 'a', collateralUnits: 1_000_000, debtUsd: 920_000, deployedUsd: 30_000 };
  const path = mkPath(3000, (i) => (i >= 50 ? 0.97 : 1));
  const base = runEpisode(pos, path, delayed(), [new ScheduledVenue('v', 50, 30_000)], constantSale(0));
  const attempt = base.calls.find((c) => c.reason === 'break_attempt')!;
  assert.equal(attempt.outcome.kind, 'timer_active');
  assert.equal(attempt.outcome.reverted, true);
  assert.equal(base.recall_rolled_back_usd, 30_000);
  // Expiry call: recall 30k again (commits), L′ ≤ T → DelayExpired sale on the code-form target.
  assert.equal(base.t_sale_ts, 60 + 28_800 + 3600);
  assert.equal(base.recalled_usd, 30_000);
  const C = 970_000;
  close(base.exposed_usd, (920_000 * (890 / 970 - 0.87)) / ((890 / 970) * 0.13) - 30_000, 1e-6);

  const cpr = runEpisode(pos, path, delayed({ policy: 'commit_partial_recall' }), [new ScheduledVenue('v', 50, 30_000)], constantSale(0));
  const att2 = cpr.calls.find((c) => c.reason === 'break_attempt')!;
  assert.equal(att2.outcome.kind, 'timer_active');
  assert.equal(att2.outcome.reverted, false);
  assert.equal(cpr.recall_rolled_back_usd, 0);
  // The committed recall leaves L = 0.9175 ≤ T: no paid call until expiry, which then sells the consistent form —
  // LARGER than the baseline's code form here, because the baseline recalls the same 30k again at the selling
  // call and the code form keeps it in the target (spec §4.3: code form = consistent − E·(1 − f)).
  assert.equal(cpr.t_sale_ts, 60 + 28_800 + 3600);
  close(cpr.exposed_usd, (890_000 - 0.87 * C) / 0.13, 1e-6);
  assert.ok(cpr.exposed_usd > base.exposed_usd);
  assert.ok(cpr.labels.includes('counterfactual:commit_partial_recall'));
});

test('OQ-2: liquidity present mid-window but gone at expiry — commit_partial_recall shrinks the later sale', () => {
  // Same setup, but the venue's 30k is reachable only in blocks [50, 60).
  const pos = { owner: 'a', collateralUnits: 1_000_000, debtUsd: 920_000, deployedUsd: 30_000 };
  const path = mkPath(3000, (i) => (i >= 50 ? 0.97 : 1));
  const base = runEpisode(pos, path, delayed(), [new ScheduledVenue('v', 50, 30_000, 60)], constantSale(0));
  const cpr = runEpisode(pos, path, delayed({ policy: 'commit_partial_recall' }), [new ScheduledVenue('v', 50, 30_000, 60)], constantSale(0));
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
  assert.ok(c.labels.some((l) => l.startsWith('master_lanes_with_carry')));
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
