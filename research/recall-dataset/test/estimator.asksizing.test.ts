// The recall ask in the estimator's explanation layer (askSizing; spec OQ-18, §8.2 "Recall sizing", §14). The engine side
// (every target, ask and replay field against src/membrane/engine.ts policies recall_to_B / recall_to_cure) is
// test/estimator.engine.test.ts. Here: the default stays master's full-debt ask; a sized ask states its target and why it
// is smaller in `why`, beside master's full-debt ask on the same run; every text labels to_B as the owner's direction
// (2026-10-05), not built, and to_cure as a counterfactual; README findings 5 and 6 reproduce.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

import { PRESETS_PATH } from '../estimator/build-presets.ts';
// @ts-ignore: plain JavaScript module
import * as est from '../estimator/estimator.js';

const presets: any[] = est.resolvePresets(JSON.parse(readFileSync(PRESETS_PATH, 'utf8')));
const byId = (id: string): any => {
  const p = presets.find((x) => x.id === id);
  assert.ok(p, `preset ${id}`);
  return p;
};
const exampleOf = (p: any): any => { const { note: _n, ...x } = p.example; return x; };
const runPreset = (id: string, over: Record<string, unknown> = {}): any => est.estimate(est.withPreset(byId(id), { ...exampleOf(byId(id)), ...over }));
const concl = (o: any, id: string): any => o.conclusions.find((c: any) => c.id === id);
const texts = (o: any): string[] => [o.codeBase, ...o.why, ...o.conclusions.flatMap((c: any) => [c.claim, c.how, c.evidence, c.refute, c.scope])];
const near = (a: number, b: number, tol: number, msg: string): void => assert.ok(Math.abs(a - b) <= tol, `${msg}: ${a} vs ${b}`);

/** The spec §4.3 worked example: C $1M, D $962,000, M 0.96 (B 0.93), carry, no buffers, unlimited venue. */
const WORKED = { collateralUsd: 1_000_000, debtUsd: 962_000, windowClass: 'no_delay', M: 0.96, returnLeg: 'carry',
  dv: { usdcIdleUsd: 0, cdtBufferUsd: 0 }, price: { path: [{ t: 0, pxRatio: 1 }] }, clock: { tickS: 12, horizonS: 120 } };

test('the default ask is master\'s full-debt ask: no ask step, no full-debt counterfactual, the code base unqualified, version 1.2.0', () => {
  const o = est.estimate(WORKED);
  assert.equal(o.estimatorVersion, '1.2.0');
  assert.equal(o.input.askSizing, 'full_debt');
  assert.equal(o.input.askSizingDetail.policy, 'baseline');
  assert.equal(o.membrane.summary.askSizing, 'full_debt');
  assert.ok(o.defaultsUsed.some((d: any) => d.key === 'askSizing' && d.value === 'full_debt' && /LiquidationEngine\.sol:1314-1320/.test(d.source)));
  assert.equal(o.codeBase, est.CODE_BASE.carry);
  assert.ok(!o.why.some((w: string) => w.startsWith('Recall ask:')));
  assert.equal(o.counterfactuals.fullDebtAsk, undefined);
  assert.equal(concl(o, 'ask_sizing'), undefined);
  assert.match(o.why.join('\n'), /the engine asked \$913,900 \(up to the whole debt\)/);
  assert.equal(o.membrane.calls[0].recallTargetUsd, 962_000);
  // an explicit full_debt is the same run as the default (only defaultsUsed differs)
  const x = est.estimate({ ...WORKED, askSizing: 'full_debt' });
  assert.equal(JSON.stringify({ ...x, defaultsUsed: null }), JSON.stringify({ ...o, defaultsUsed: null }));
});

test('to_B on the worked example: the why steps state the $32,000 ask (D − B·C) and why it is smaller, then compare it with the full-debt ask', () => {
  const o = est.estimate({ ...WORKED, askSizing: 'to_B' });
  assert.equal(o.input.askSizingDetail.status, 'owner_direction_2026-10-05_not_built');
  assert.match(o.codeBase, /^master 32056e97 liquidation with the Carry 236cdf97 return leg.*recall ask sized down to B \(D − B·C\): the owner's direction of 2026-10-05 \(OQ-18\), not built$/);
  // step 2 (after Start): the ask rule, master's rule, why it is smaller, the open points
  const ask = o.why[1];
  assert.match(ask, /^Recall ask: askSizing 'to_B', the owner's direction of 2026-10-05 \(OQ-18\), not built\./);
  assert.match(ask, /Master 32056e97 asks every venue for min\(retrievable, D − repaid\).*LiquidationEngine\.sol:1314-1320, :1451-1454/);
  assert.match(ask, /It is smaller because a recall leaves the collateral in place: landing at B needs only D − B·C = D·\(L − B\)\/L/);
  assert.match(ask, /1\/\(1 − B\) = 14\.3× as much/);
  assert.match(ask, /D − B·C = \$962,000 − 0\.9300 × \$1\.00M = \$32,000, against the whole debt \$962,000; master's sale target from that state, R_liq, is \$457,143/);
  assert.match(ask, /OQ-18 \(a\) and \(b\) are open: a labelled modelling choice, not a ruling/);
  // the call step names the ask, its target and why it is that amount
  const call = o.why.find((w: string) => /keeper call \(first\)/.test(w));
  assert.match(call, /the engine asked \$32,000 \(the to-B ask: target D − B·C = \$962,000 − 0\.9300 × \$1\.00M = \$32,000, the debt a recall must repay to bring L down to B with C unchanged, not the whole debt \$962,000\)/);
  assert.match(call, /L′ = 0\.9300\. L′ ≤ M: the recall-only lane cures; .* = \$406\.53 from collateral; landing LTV 0\.9304/);
  assert.doesNotMatch(o.why.join('\n'), /\(up to the whole debt\)/);
  // the last Membrane step: the full-debt ask on the same run beside this one, in dollars
  const cmp = o.why.find((w: string) => w.startsWith('Full-debt ask'));
  assert.match(cmp, /master 32056e97 today\) → this run's to-B ask: outcome cured → cured; E \$913,900 → \$32,000; X \$0\.00 → \$0\.00; fees from collateral \$5,541\.83 → \$406\.53; Transmuter fee \$0\.00 → \$0\.00; landing LTV 0\.0484 → 0\.9304; the owner's vault claim at the end \$48,100 → \$930,000 of P \$962,000/);
  // the counterfactual is master's ask on the same input
  const fd = o.counterfactuals.fullDebtAsk;
  assert.equal(fd.askSizing, 'full_debt');
  near(fd.recalledUsd, 913_900, 1e-6, 'full-debt E');
  near(o.membrane.calls[0].recallTargetUsd, 32_000, 1e-9, 'target');
});

test('to_B: the ask_sizing conclusion has the claim standard: dollars and X beside the headline, the mechanism with code lines, the evidence, a refutation, the scope', () => {
  const o = est.estimate({ ...WORKED, askSizing: 'to_B' });
  const k = concl(o, 'ask_sizing');
  assert.ok(k);
  assert.match(k.claim, /^With the recall ask sized down to B \(the owner's direction of 2026-10-05, OQ-18; not built\), the call at t = 12s asked the vault for \$32,000 where master's full-debt ask, from the same state, asks for \$913,900\./);
  assert.match(k.claim, /This run ends cured: E \$32,000, X \$0\.00, fees \$406\.53 from collateral and \$0\.00 of Transmuter fee, landing LTV 0\.9304/);
  assert.match(k.claim, /with the full-debt ask \(master 32056e97 today\) it ends cured: E \$913,900, X \$0\.00, fees \$5,541\.83 from collateral/);
  assert.match(k.how, /LiquidationEngine\.sol:1314-1320, :1451-1454/);
  assert.match(k.how, /D − B·C = D\(L − B\)\/L of debt repaid, while master's sale needs D\(L − B\)\/\(L\(1 − B\)\)/);
  assert.match(k.how, /fee base min\(R_liq at the pre-recall L, E\) \(LiquidationEngine\.sol:1603-1657, :1653-1654\)/);
  assert.match(k.how, /OQ-18 \(a\) and \(b\) are open/);
  assert.match(k.evidence, /to-B ask target \$32,000, probe \$913,900, ask \$32,000/);
  assert.match(k.evidence, /counterfactuals\.fullDebtAsk, the same call \(same state\): ask \$913,900/);
  assert.match(k.refute, /test\/estimator\.engine\.test\.ts/);
  assert.match(k.refute, /A ruling on OQ-18 \(a\) .* or \(b\)/);
  assert.match(k.scope, /not built: never today's Membrane behaviour/);
  assert.match(k.scope, /scenario, not a probability/);
  // the cure conclusion says where the to-B ask stops, not "up to the whole debt"
  const cure = concl(o, 'cure');
  assert.match(cure.claim, /brought the position to LTV 0\.9304, B = 0\.9300 plus the fees: the to-B ask \(the owner's direction of 2026-10-05, OQ-18; not built\) stops at D − B·C = \$32,000/);
  assert.doesNotMatch(cure.how, /asks the CuratorVault for up to the whole debt/);
  assert.match(concl(o, 'recall_coverage').how, /\(L − B\)\/\(L − M\) times the cure need/);
});

test('to_cure: the why step states the cure-sized ask and why it is smaller; on master the Transmuter shortfall re-breaches until the stipend locks it', () => {
  const o = est.estimate({ ...WORKED, askSizing: 'to_cure' });
  const ask = o.why[1];
  assert.match(ask, /^Recall ask: askSizing 'to_cure', the spec §8\.2 counterfactual lower bound \(recall_to_cure\), not built\./);
  assert.match(ask, /It is smaller because it pays only for the cure, not for de-levering/);
  assert.match(ask, /target \$2,042\.89 = R_cure \$2,000\.00 \+ \$42\.89 for the fees, against the whole debt \$962,000/);
  assert.match(ask, /On the carry line the conversion is fee-free, so a full delivery lands at M/);
  assert.match(o.codeBase, /recall_to_cure, spec §8\.2\): a counterfactual lower bound, not built$/);
  assert.equal(o.membrane.summary.landingLtv.toFixed(6), '0.960000');
  const m = est.estimate({ ...WORKED, returnLeg: 'master', askSizing: 'to_cure', clock: { tickS: 12, horizonS: 240 } });
  assert.match(m.why[1], /On master the vault converts the USDC it gathers at the Transmuter fee while the target counts CDT/);
  assert.equal(m.membrane.summary.outcome, 'locked');
  assert.ok(m.membrane.summary.nEpisodes >= 5);
  // the first episode cures, so the lock is explained where it happens: in the later episodes
  assert.match(concl(m, 'cure').claim, /the landing LTV 0\.96002 is above M = 0\.9600: it re-breaches at t = 24s/);
  const later = concl(m, 'later_episodes');
  assert.match(later.claim, /The last episode stays open: its call at t = 2m12s reverted LiquidationRaisedLtv, so the run ends locked/);
  assert.match(later.how, /on the cure lane that happens when its fee from collateral exceeds E\/L/);
  assert.match(later.evidence, /The locking call: L 0\.9600002, lane recall_only, E \$19\.39 \(E\/L \$20\.19\), fees \$20\.19, D\/C 0\.96000019[0-9]* → 0\.96000019[0-9]*\./);
  const lc = m.membrane.calls.find((k: any) => k.kind === 'raised_ltv_revert');
  assert.ok(lc.monotone.post > lc.monotone.pre, 'the reverted cure raises D/C');
  assert.notEqual(later.evidence.match(/D\/C (\S+) → (\S+)\./)[1], later.evidence.match(/D\/C (\S+) → (\S+)\./)[2], 'the two D/C values print differently');
  assert.match(concl(m, 'ask_sizing').claim, /This run ends locked: .*with the full-debt ask \(master 32056e97 today\) it ends cured/);
});

test('to_B on a small position: the $16 ask is below the stipend, so the cure locks; the text names the open OQ-18 points and the full-debt result', () => {
  const o = est.estimate({ collateralUsd: 500, debtUsd: 481, windowClass: 'no_delay', M: 0.96, returnLeg: 'carry', askSizing: 'to_B',
    dv: { usdcIdleUsd: 0, cdtBufferUsd: 0 }, price: { path: [{ t: 0, pxRatio: 1 }] }, clock: { tickS: 12, horizonS: 120 } });
  assert.equal(o.membrane.summary.outcome, 'locked');
  const k = concl(o, 'monotone_lock');
  assert.match(k.claim, /The recall-only cure at t = 12s reverted LiquidationRaisedLtv/);
  assert.match(k.how, /the whole ask is D − B·C = \$16\.00 here; it adds no fee and has no dMin floor \(OQ-18 \(a\), \(b\) open/);
  assert.match(k.evidence, /to-B ask target \$16\.00/);
  assert.match(k.refute, /The same run with the full-debt ask \(master 32056e97 today\) ends cured: E \$456\.95/);
  assert.equal(o.counterfactuals.fullDebtAsk.outcome, 'cured');
  assert.match(concl(o, 'ask_sizing').claim, /This run ends locked: E \$0\.00.*with the full-debt ask \(master 32056e97 today\) it ends cured/);
});

test('every preset runs under to_B and to_cure: claim / how / evidence / refute / scope on every conclusion, labelled not built, §14 phrasing kept', () => {
  const all: string[] = [];
  for (const p of presets) {
    for (const askSizing of ['to_B', 'to_cure'] as const) {
      const o = runPreset(p.id, { askSizing });
      assert.match(o.codeBase, /not built/, `${p.id} ${askSizing}: code base`);
      assert.ok(o.why[1].startsWith('Recall ask:'), `${p.id} ${askSizing}: the ask step`);
      for (const c of o.conclusions) {
        for (const k of ['claim', 'how', 'evidence', 'refute', 'scope']) assert.ok(typeof c[k] === 'string' && c[k].length > 20, `${p.id}/${askSizing}/${c.id}: ${k}`);
        if (!c.id.startsWith('incumbent_')) {
          assert.match(c.scope, /master 32056e97/, `${p.id}/${askSizing}/${c.id}: code base`);
          assert.match(c.scope, /not built/, `${p.id}/${askSizing}/${c.id}: the scope says not built`);
        }
        assert.match(c.scope, /scenario, not a probability/);
      }
      const s = o.membrane.summary;
      if (s.nCalls > 0 && o.input.deployedUsd > 0) {
        const k = concl(o, 'ask_sizing');
        assert.ok(k, `${p.id} ${askSizing}: ask_sizing conclusion`);
        assert.match(k.claim, /X \$[0-9.,KM]+, fees \$[0-9.,KM]+ from collateral/, `${p.id} ${askSizing}: X and fees in dollars`);
        assert.ok(o.counterfactuals.fullDebtAsk, `${p.id} ${askSizing}: full-debt counterfactual`);
      }
      // a sized ask never asks for more than master's from the same first-call state
      const c0 = o.membrane.calls[0];
      if (c0 && c0.probeUsd !== null) assert.ok(c0.askUsd <= Math.min(c0.probeUsd, c0.debtUsd) * (1 + 1e-12), `${p.id} ${askSizing}: ask ≤ the full-debt ask`);
      all.push(...texts(o));
    }
  }
  const text = all.join('\n');
  assert.doesNotMatch(text, /cannot go negative/i);
  assert.doesNotMatch(text, /restores the position|position is restored/i);
  for (const m of text.matchAll(/borrow limit/g)) {
    const ctx = text.slice(Math.max(0, (m.index ?? 0) - 40), (m.index ?? 0) + 12);
    assert.match(ctx, /not a borrow limit|no borrow limit|borrow_limit_at_B/, `"borrow limit" in: ${ctx}`);
  }
  // no sized-ask text presents the full-debt ask as what this run did
  assert.doesNotMatch(text, /the engine asked \$[0-9.,KM]+ \(up to the whole debt\)/);
  assert.doesNotMatch(text, /Step 1\.5 asks the CuratorVault for up to the whole debt/);
  assert.ok(est.CLAIM_CONSTRAINTS.some((k: string) => /to_B .*owner's direction of 2026-10-05 \(OQ-18\), not built/.test(k)));
});

test('README finding 5: under the to-B ask (not built) the E3 sUSDe/USDe member cures with $6,745.23 asked instead of $191,760, and keeps most of its principal deployed', () => {
  const o = runPreset('E3-member-sUSDe+USDe', { askSizing: 'to_B' });
  const c = o.membrane.calls[0];
  assert.equal(new Date((byId('E3-member-sUSDe+USDe').anchor.ts + c.t) * 1000).toISOString(), '2026-04-22T07:35:35.000Z');
  assert.equal(c.kind, 'cure');
  near(c.recallTargetUsd, 6_745.23, 0.005, 'D − B·C');
  near(c.askUsd, 6_745.23, 0.005, 'ask');
  near(c.vault.dvIdleUsed, 5_046.32, 0.005, 'DV idle');
  near(c.vault.venuePaid, 1_698.91, 0.005, 'venue');
  near(c.vault.transmuterFee, 67.45, 0.005, 'Transmuter fee');
  near(c.committedRecallUsd, 6_677.78, 0.005, 'E');
  near(c.fees.fromCollateralUsd, 87.35, 0.005, 'fees from collateral');
  assert.equal(c.landingLtv.toFixed(4), '0.8706');
  near(o.membrane.summary.final.claimUsd, 195_107.60, 0.005, 'vault claim');
  const f = o.counterfactuals.fullDebtAsk;
  near(f.recalledUsd, 189_842.59, 0.005, 'full-debt E');
  near(f.fees.fromCollateralUsd, 543.33, 0.005, 'full-debt fees');
  near(f.fees.transmuterUsd, 1_917.60, 0.005, 'full-debt Transmuter fee');
  assert.equal(f.landingLtv.toFixed(4), '0.0537');
  near(f.final.claimUsd, 10_092.64, 0.005, 'full-debt vault claim');
  assert.match(concl(o, 'ask_sizing').evidence, /ask \$191,760/);
});

test('README finding 6: in the hypothetical 3% stress the to-B ask stays inside the venue\'s executable liquidity, so B1 does not fire and E is larger', () => {
  const o = runPreset('E3-stress-USDe-3pct-at-lock', { askSizing: 'to_B' });
  const c = o.membrane.calls[0];
  near(c.askUsd, 36_596.30, 0.005, 'to-B ask');
  near(c.vault.dvIdleUsed, 22_000, 1e-6, 'DV idle');
  near(c.vault.venueRequested, 14_596.30, 0.005, 'the DV asks the venue for the rest');
  near(c.vault.venuePaid, 14_596.30, 0.005, 'paid');
  assert.equal(c.vault.venueOverAskReverted, false);
  assert.equal(c.vault.strandedDvCdt, 0);
  near(c.committedRecallUsd, 36_230.34, 0.005, 'E');
  near(c.fees.fromCollateralUsd, 691.64, 0.005, 'fees from collateral');
  assert.equal(c.landingLtv.toFixed(4), '0.8710');
  near(o.membrane.summary.final.claimUsd, 843_403.70, 0.005, 'vault claim');
  const f = o.counterfactuals.fullDebtAsk;
  near(f.recalledUsd, 21_780, 1e-6, 'full-debt E (README finding 2)');
  near(f.cdtStrandedUsd, 22_000, 1e-6, 'full-debt stranded');
  near(f.final.claimUsd, 836_000, 1e-6, 'full-debt vault claim');
  const k = concl(o, 'ask_sizing');
  assert.match(k.how, /Here the full-debt ask over-asks the venue \(B1\): its DeploymentVault asked the venue for \$175,554, above the \$169,152 it could pay/);
  assert.match(k.how, /needed only \$14,596 from the venue, inside what it could pay, so the venue paid it: E is larger under the smaller ask \(\$36,230 against \$21,780\)/);
  // the mechanism is B1: with a correct probe (no excess) the full-debt ask is paid by Aave too
  const ok = runPreset('E3-stress-USDe-3pct-at-lock', { askSizing: 'full_debt', venue: { probeExcessUsd: 0 } });
  assert.equal(ok.membrane.calls[0].vault.venueOverAskReverted, false);
});

test('askSizing passes through withPreset and is refused when unknown', () => {
  const inp = est.withPreset(byId('E4'), { ...exampleOf(byId('E4')), askSizing: 'to_B' });
  assert.equal(inp.askSizing, 'to_B');
  assert.throws(() => est.estimate({ ...WORKED, askSizing: 'down_to_B' }), /askSizing must be full_debt \| to_B \| to_cure/);
});

test('estimate on 200 seeded random inputs per ask: no exception, no undefined / NaN text, a sized run never describes the full-debt ask as its own', () => {
  let a = 0x0a5c_0b18 >>> 0;
  const rnd = (): number => { a = (a + 0x6d2b79f5) >>> 0; let t = a; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
  const pick = <T>(xs: readonly T[]): T => xs[Math.floor(rnd() * xs.length)]!;
  const u = (lo: number, hi: number): number => lo + (hi - lo) * rnd();
  const seen: Record<string, number> = {};
  for (const askSizing of ['full_debt', 'to_B', 'to_cure'] as const) {
    for (let i = 0; i < 200; i++) {
      const windowClass = pick(['no_delay', 'delayed_w04', 'delayed_w95', 'delayed_optin_instant'] as const);
      const M = windowClass === 'no_delay' ? pick([0.96, 0.88]) : windowClass === 'delayed_w95' ? 0.4 : pick([0.9, 0.86]);
      const C = Math.exp(u(Math.log(300), Math.log(5e7)));
      const L0 = u(M - 0.1, M + 0.02);
      const path = [{ t: 0, pxRatio: 1, mktRatio: 1 }];
      let t = 0;
      let px = 1;
      for (let k = pick([1, 3, 6]); k > 0; k--) { t += Math.round(u(30, 14_000)); px = Math.max(0.1, px * (1 + u(-0.08, 0.04))); path.push({ t, pxRatio: px, mktRatio: pick([1, u(0.97, 1.01)]) }); }
      const P = pick([undefined, 0, L0 * C * u(0.01, 0.3), L0 * C]);
      const venue = pick([undefined, { liquidUsd: 0 }, { liquidUsd: C * u(0, 0.1) }, { atBreachUsd: 0, atExpiryUsd: C }, { liquidUsd: C * u(0, 0.1), probeExcessUsd: C * u(0, 0.05) }]);
      const input = { collateralUsd: C, ltv: L0, windowClass, M, returnLeg: pick(['master', 'carry']), askSizing,
        ...(P === undefined ? {} : { deployedUsd: P, ...(P === 0 ? { dv: { usdcIdleUsd: 0, cdtBufferUsd: 0 } } : {}) }), ...(venue ? { venue } : {}),
        transmuter: pick(['TM-unbound', 'TM-launch-1']), price: { path }, sale: pick([{ discountPct: 0.5 }, { discountPct: 3 }, { discountPct: 0.5, refuseWindows: [{ fromS: 0, toS: t }] }]),
        clock: { tickS: pick([60, 300, 600]) } };
      const o = est.estimate(input);
      const label = `${askSizing} input ${i}`;
      const all = texts(o).join('\n');
      assert.doesNotMatch(all, /undefined|NaN|\[object Object\]/, label);
      seen[`${askSizing}:${o.membrane.summary.outcome}`] = (seen[`${askSizing}:${o.membrane.summary.outcome}`] ?? 0) + 1;
      if (askSizing === 'full_debt') { assert.doesNotMatch(o.codeBase, /not built/, label); continue; }
      assert.match(o.codeBase, /not built/, label);
      assert.doesNotMatch(all, /the engine asked \$[0-9.,KM]+ \(up to the whole debt\)/, label);
      const s = o.membrane.summary;
      if (s.nCalls > 0 && o.input.deployedUsd > 0) assert.ok(concl(o, 'ask_sizing') && o.counterfactuals.fullDebtAsk, `${label}: ask_sizing beside the full-debt ask`);
    }
  }
  // the inputs reach the main outcomes under each sized ask
  for (const k of ['to_B:cured', 'to_B:sold', 'to_B:locked', 'to_cure:cured', 'to_cure:sold', 'to_cure:locked']) assert.ok((seen[k] ?? 0) >= 3, `${k} reached ${seen[k] ?? 0} times (${JSON.stringify(seen)})`);
});

// Audit 5 (page finding): the to_B landing text and the page's landing label read what the vault DELIVERED, not the probe cap.
test('E3-USDe under to_B: the vault delivers less than the to-B ask (DV CDT stranded B7, venue over-ask B1), and the cure text names that shortfall, not the fees', () => {
  const o = runPreset('E3-USDe', { askSizing: 'to_B' });
  const c = concl(o, 'cure');
  assert.ok(c, 'the run cures');
  const call = o.membrane.calls.filter((k: any) => k.episode === 0 && !k.reverted).at(-1);
  assert.ok(call.askUsd >= call.recallTargetUsd * (1 - 1e-12), 'the probe did not cap the ask');
  assert.ok(call.vault.strandedDvCdt > 0 && call.vault.venueOverAskReverted, 'B7 and B1 both fire');
  const short = call.askUsd - call.committedRecallUsd - call.vault.transmuterFee;
  near(short, call.vault.strandedDvCdt, 0.01, 'the shortfall beyond the Transmuter fee is the stranded CDT');
  assert.match(c.claim, /the vault delivered E = \$22,260 of the \$29,986 to-B ask/);
  assert.match(c.claim, /paid \$7,501\.12 of it from its CDT buffer, which the USDC vault does not credit \(stranded, B7\)/);
  assert.match(c.claim, /all-or-nothing withdraw paid \$0 \(B1\)/);
  assert.match(c.claim, /that \$7,501\.12 shortfall, not the fees, leaves L′ = 0\.8777 above B = 0\.8700/);
  assert.match(c.claim, /Master's full-debt ask on the same input lands at 0\.8779 \(counterfactuals\.fullDebtAsk\), the same landing/);
  assert.doesNotMatch(c.claim, /B = 0\.8700 plus the fees/);
  assert.doesNotMatch(c.how, /about B rather than far below it/);
  assert.match(c.how, /5\) The to-B ask stops at D − B·C = \$29,986, but the vault delivered E = \$22,260/);
  // the page label (site/client.js reads RecallEstimator.landingLabel)
  assert.match(est.landingLabel(o), /^above B: the vault delivered \$22,260 of the \$29,986 to-B ask \(DV CDT stranded \(B7\), venue over-ask paid \$0 \(B1\); to-B ask, not built\); the full-debt ask lands at the same LTV$/);
  const f = runPreset('E3-USDe', { askSizing: 'full_debt' });
  assert.match(est.landingLabel(f), /^above B: the vault delivered \$22,260 of the \$48,867 full-debt ask/);
  assert.doesNotMatch(est.landingLabel(f), /de-levered/);
  // the full-debt cure text agrees with its label: the same shortfall, not "de-levered", and compared with the calling LTV
  const fc = concl(f, 'cure');
  assert.match(fc.claim, /left the position at LTV 0\.8779 \(from 0\.9000 at the call; L0 0\.8994\), above B = 0\.8700: the vault delivered E = \$22,260 of the \$48,867 full-debt ask/);
  assert.doesNotMatch(fc.claim, /de-levered the position/);
  assert.match(fc.how, /5\) Recall asks for up to the whole debt, but the vault delivered E = \$22,260 .* neither de-levered to near 0 .* nor restored to B/);
  // a stress preset whose call comes after a further fall: the landing is above L0, so the text compares it with the calling LTV
  const s3 = concl(runPreset('E3-stress-frozen-3pct', { askSizing: 'full_debt' }), 'cure');
  assert.match(s3.how, /lands at 0\.8857, above B = 0\.8700: below the calling LTV 0\.9078/);
  assert.doesNotMatch(s3.how, /lower than L0/);
});

test('landingLabel: a delivered to-B ask reads "restored to about B"; the full-debt ask that lands below B reads "de-levered"; a cure above M is still liquidatable', () => {
  const tb = est.estimate({ ...WORKED, askSizing: 'to_B' });
  assert.equal(est.landingLabel(tb), 'restored to about B (to-B ask, not built)');
  assert.equal(est.landingLabel(est.estimate(WORKED)), 'de-levered, not restored');
  assert.equal(est.landingLabel(est.estimate({ ...WORKED, askSizing: 'to_cure' })), 'left at about M (to-cure ask, not built)');
  // a cured run whose first landing is above M (the fees of a small position after a pre-fee cure test): still liquidatable
  const above = { ...tb, membrane: { ...tb.membrane, summary: { ...tb.membrane.summary, landingLtv: 0.9606 } } };
  assert.equal(est.landingLabel(above), 'above M: still liquidatable at this price (to-B ask, not built)');
  // a run that does not cure has no label
  const locked = { ...tb, membrane: { ...tb.membrane, summary: { ...tb.membrane.summary, cured: false } } };
  assert.equal(est.landingLabel(locked), '');
});
