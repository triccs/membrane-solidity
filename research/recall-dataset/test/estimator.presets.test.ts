// estimator/presets.json and the estimator's explanation layer: the committed presets are what build-presets.ts builds
// from the committed chain tables; every preset runs; the E3 and E1 presets reproduce the dataset's own mechanism numbers;
// every conclusion carries claim / how / evidence / refute / scope; the module stays browser-safe.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

import { buildPresets, stringifyPresets, PRESETS_PATH } from '../estimator/build-presets.ts';
import { chainProvenance } from '../src/sources/chain.ts';
// @ts-ignore: plain JavaScript module
import * as est from '../estimator/estimator.js';

const HERE = dirname(fileURLToPath(import.meta.url));
const ESTIMATOR_JS = join(HERE, '..', 'estimator', 'estimator.js');
const file = JSON.parse(readFileSync(PRESETS_PATH, 'utf8'));
const presets: any[] = est.resolvePresets(file);
const byId = (id: string): any => {
  const p = presets.find((x) => x.id === id);
  assert.ok(p, `preset ${id}`);
  return p;
};
const run = (p: any, over: Record<string, unknown> = {}): any => {
  const { note: _note, ...pos } = p.example;
  return est.estimate(est.withPreset(p, { ...pos, ...over }));
};

test('presets.json is current: build-presets.ts rebuilds it byte for byte from the committed tables', () => {
  assert.equal(stringifyPresets(buildPresets()), readFileSync(PRESETS_PATH, 'utf8'));
});

test('every preset names its source tables with the sha256 their provenance records; stresses are labelled HYPOTHETICAL', () => {
  assert.ok(presets.length >= 10);
  for (const ev of ['EV-1', 'EV-3', 'EV-4']) assert.ok(presets.some((p) => p.event === ev && !p.hypothetical), `an observed ${ev} preset`);
  for (const ev of ['EV-1', 'EV-3', 'EV-4']) assert.ok(presets.some((p) => p.event === ev && p.hypothetical), `a hypothetical ${ev} stress`);
  for (const p of presets) {
    assert.ok(p.sources.length > 0, `${p.id} sources`);
    for (const s of p.sources) {
      const m = /^data\/chain\/(e[134])\/([a-z0-9_]+)\.jsonl(\.gz)?$/.exec(s.table);
      if (!m) { assert.match(s.table, /^src\//, `${p.id}: ${s.table}`); continue; }
      const prov = chainProvenance(m[1] as 'e1' | 'e3' | 'e4');
      assert.equal(s.sha256, prov!.tables[m[2]!]!.sha256, `${p.id}: ${s.table} sha256`);
      assert.ok(s.filter.length > 0 && s.reduction.length > 0);
    }
    if (p.hypothetical) {
      assert.match(p.label, /HYPOTHETICAL/);
      assert.match(p.summary, /HYPOTHETICAL/);
      assert.ok(p.notes.some((n: string) => /Hypothetical/.test(n)), `${p.id} says what is hypothetical`);
    } else {
      assert.doesNotMatch(p.label, /HYPOTHETICAL/);
    }
  }
});

test('every preset runs with its example position, and every conclusion has a claim, how, evidence, refute and scope', () => {
  for (const p of presets) {
    const e = run(p);
    assert.ok(e.conclusions.length >= 3, `${p.id}: conclusions`);
    for (const c of e.conclusions) {
      for (const k of ['claim', 'how', 'evidence', 'refute', 'scope']) assert.ok(typeof c[k] === 'string' && c[k].length > 20, `${p.id}/${c.id}: ${k}`);
      if (!c.id.startsWith('incumbent_')) assert.match(c.scope, /master 32056e97/, `${p.id}/${c.id}: the scope names the code base`);
      assert.match(c.scope, /scenario, not a probability/, `${p.id}/${c.id}`);
    }
    assert.ok(e.why.length >= 3);
    const s = e.membrane.summary;
    const headline = e.conclusions.find((c: any) => ['cure', 'sale', 'full_close', 'monotone_lock'].includes(c.id));
    if (headline) assert.match(headline.claim, /\$/, `${p.id}: the headline gives dollars`);
    if (s.outcome === 'cured') assert.match(headline.claim, /fees? from collateral|fees from collateral|keeper and protocol fees/);
  }
});

test('E3 sUSDe+USDe member: the call inside the USDC lock cures from the DeploymentVault idle USDC (the dataset mechanism)', () => {
  const p = byId('E3-member-sUSDe+USDe');
  const e = run(p);
  const c = e.membrane.calls[0];
  // 2026-04-22T07:35:35Z = the E3 start 2026-04-18T17:35:35Z + 86 h; R_cure $17.38; DV idle $5,046.32 (analysis/e3-mechanism, data/replays rows)
  assert.equal(p.anchor.ts + c.t, Date.parse('2026-04-22T07:35:35Z') / 1000);
  assert.equal(c.kind, 'cure');
  assert.ok(Math.abs(c.rCureUsd - 17.38) < 0.005, `R_cure ${c.rCureUsd}`);
  assert.ok(Math.abs(c.vault.dvIdleUsed - 5046.32) < 0.005, `DV idle ${c.vault.dvIdleUsed}`);
  assert.ok(c.vault.dvIdleUsed * 0.99 > 80 * c.rCureUsd, 'the idle USDC alone, net of the 1% fee, is over 80× R_cure');
  assert.equal(e.membrane.summary.exposedUsd, 0);
  assert.equal(e.counterfactuals.zeroVenue.outcome, 'cured', 'with the external venue at $0 the call still cures');
  assert.ok(Math.abs(e.membrane.summary.fees.fromCollateralUsd - 543.33) < 0.005);
  const cure = e.conclusions.find((k: any) => k.id === 'cure');
  assert.match(cure.refute, /does not need the external venue/);
});

test('E3 PT-sUSDE-7MAY2026 member: it calls before the full lock, Aave pays, and the cure de-levers to ~0.054', () => {
  const p = byId('E3-member-PTsUSDE7MAY2026');
  const e = run(p);
  const c = e.membrane.calls[0];
  assert.equal(p.anchor.ts + c.t, Date.parse('2026-04-18T23:35:35Z') / 1000);
  assert.equal(c.kind, 'cure');
  assert.ok(c.vault.venuePaid > 1e6, 'Core USDC held $510M at this call; the DV withdrew what it asked');
  assert.ok(Math.abs(e.membrane.summary.fees.fromCollateralUsd - 10545.90) < 0.01);
  assert.ok(e.membrane.summary.landingLtv > 0.05 && e.membrane.summary.landingLtv < 0.06);
});

test('E1 sUSDe/USDT preset reproduces the dataset E1 line point: sale at 22:04:35Z, X $5,285, fees $82, landing 0.8903', () => {
  const p = byId('E1-sUSDe-USDT');
  const e = run(p);
  const s = e.membrane.summary;
  assert.equal(s.outcome, 'sold');
  assert.equal(new Date((p.anchor.ts + s.saleT) * 1000).toISOString(), '2025-10-10T22:04:35.000Z');
  assert.ok(Math.abs(s.exposedUsd - 5285) < 1, `X ${s.exposedUsd}`);
  assert.ok(Math.abs(s.fees.fromCollateralUsd - 82) < 1);
  assert.equal(s.landingLtv.toFixed(4), '0.8903');
  assert.ok(e.incumbent.morpho.liquidated);
});

test('hypothetical frozen-venue stress: recall comes from the DV buffers only (the venue pays $0 at every call)', () => {
  for (const id of ['E4-stress-frozen-venue', 'E3-stress-frozen-3pct', 'E1-stress-ETH-frozen-venue']) {
    const e = run(byId(id));
    for (const c of e.membrane.calls) if (c.vault) assert.equal(c.vault.venuePaid, 0, `${id}: venue paid at ${c.t}`);
  }
});

test('the explanation keeps the spec §14 constraints', () => {
  const texts: string[] = [];
  for (const p of presets) {
    for (const leg of ['master', 'carry']) {
      const e = run(p, { returnLeg: leg });
      if (leg === 'carry') assert.match(e.codeBase, /not one system on any branch yet/);
      texts.push(e.codeBase, ...e.why, ...e.conclusions.flatMap((c: any) => [c.claim, c.how, c.evidence, c.refute, c.scope]));
    }
  }
  const all = texts.join('\n');
  assert.doesNotMatch(all, /cannot go negative/i);
  for (const m of all.matchAll(/borrow limit/g)) {
    const ctx = all.slice(Math.max(0, (m.index ?? 0) - 40), (m.index ?? 0) + 12);
    assert.match(ctx, /not a borrow limit|no borrow limit|borrow_limit_at_B/, `"borrow limit" in: ${ctx}`);
  }
  for (const m of all.matchAll(/DEX return leg/g)) {
    const ctx = all.slice(Math.max(0, (m.index ?? 0) - 40), (m.index ?? 0) + 15);
    assert.match(ctx, /Neither code base has|no DEX/i, `"DEX return leg" in: ${ctx}`);
  }
  assert.doesNotMatch(all, /restores the position|position is restored/i);
  for (const k of est.CLAIM_CONSTRAINTS) assert.ok(typeof k === 'string' && k.length > 10);
});

test('estimate is deterministic, and estimator.js imports nothing and touches no Node API (it must run in a browser)', () => {
  const p = byId('E4');
  assert.equal(JSON.stringify(run(p)), JSON.stringify(run(p)));
  const srcText = readFileSync(ESTIMATOR_JS, 'utf8');
  assert.doesNotMatch(srcText, /^\s*import\s/m);
  assert.doesNotMatch(srcText, /\brequire\(|\bprocess\.|node:|\bBuffer\b|\bglobalThis\.process\b/);
});

test('withPreset merges one level deep; resolvePresets resolves every shared series', () => {
  const p = byId('E4');
  const inp = est.withPreset(p, { collateralUsd: 1, ltv: 0.5, venue: { shareOfVenue: 0.5 } });
  assert.equal(inp.venue.shareOfVenue, 0.5);
  assert.ok(Array.isArray(inp.venue.series) && inp.venue.series.length > 10, 'the preset venue series is kept');
  const text = JSON.stringify(presets);
  assert.doesNotMatch(text, /\$series/);
  assert.throws(() => est.resolvePresets({ series: {}, presets: [{ input: { x: { $series: 'missing' } } }] }), /unknown series/);
});

test('input errors are refused with a message (no silent default for a required field)', () => {
  assert.throws(() => est.estimate({ ltv: 0.9, price: { dropPct: 1 } }), /collateralUsd/);
  assert.throws(() => est.estimate({ collateralUsd: 1, price: { dropPct: 1 } }), /debtUsd or ltv/);
  assert.throws(() => est.estimate({ collateralUsd: 1, ltv: 0.5 }), /price/);
  assert.throws(() => est.estimate({ collateralUsd: 1, ltv: 0.5, price: { dropPct: 1 }, windowClass: 'weekly' }), /windowClass/);
  assert.throws(() => est.estimate({ collateralUsd: 100, ltv: 0.5, price: { dropPct: 1 }, dv: { usdcIdleUsd: 60, cdtBufferUsd: 60 } }), /exceed P/);
  assert.throws(() => est.estimate({ collateralUsd: 1, ltv: 0.5, price: { dropPct: 1 }, params: { liqFee: 0.2 } }), /liqFee/);
  const e = est.estimate({ collateralUsd: 1_000, ltv: 0.5, price: { dropPct: 1 } });
  assert.ok(e.defaultsUsed.some((d: any) => d.key === 'venue' && /no venue input/.test(d.source)));
});

test('README finding 2: in the hypothetical 3% drop at the lock, the DV over-asks Aave (B1) and the venue pays $0; the DV idle cures', () => {
  const e = run(byId('E3-stress-USDe-3pct-at-lock'));
  const c = e.membrane.calls[0];
  assert.equal(new Date((byId('E3-stress-USDe-3pct-at-lock').anchor.ts + c.t) * 1000).toISOString(), '2026-04-19T06:35:35.000Z');
  assert.ok(Math.abs(c.venueLiquidUsd - 169_152.49) < 0.005);
  assert.ok(Math.abs(c.vault.venueRequested - 175_554.47) < 0.005);
  assert.equal(c.vault.venuePaid, 0);
  assert.equal(c.vault.venueOverAskReverted, true);
  assert.equal(c.vault.strandedDvCdt, 22_000);
  assert.equal(e.membrane.summary.recalledUsd, 21_780);
  assert.equal(c.kind, 'cure');
  assert.ok(Math.abs(e.membrane.summary.final.claimUsd - 836_000) < 1e-6);
  // without the B1 excess the same call is paid by Aave
  const ok = est.estimate(est.withPreset(byId('E3-stress-USDe-3pct-at-lock'), { ...(({ note: _n, ...x }) => x)(byId('E3-stress-USDe-3pct-at-lock').example), venue: { probeExcessUsd: 0 } }));
  assert.ok(ok.membrane.calls[0].vault.venuePaid > 100_000);
});

test('README finding 3: on E4 the walk never binds; a frozen venue still cures from the DV idle but lands near M; Morpho does not liquidate', () => {
  const e = run(byId('E4'));
  const c = e.membrane.calls[0];
  assert.equal(new Date((byId('E4').anchor.ts + c.t) * 1000).toISOString(), '2026-08-25T04:44:23.000Z');
  assert.equal(c.kind, 'cure');
  assert.ok(c.venueLiquidUsd > 9_887_000 && c.vault.venuePaid === c.vault.venueRequested);
  assert.equal(e.membrane.summary.landingLtv.toFixed(4), '0.0537');
  assert.equal(e.incumbent.morpho.liquidated, false);
  const walkMin = Math.min(...byId('E4').input.venue.series.map((p: any) => p.usd));
  assert.ok(walkMin > 9_887_000, `walk min ${walkMin}`);
  const f = run(byId('E4-stress-frozen-venue'));
  assert.equal(f.membrane.summary.outcome, 'cured');
  assert.equal(f.membrane.summary.landingLtv.toFixed(4), '0.8786');
  assert.ok(Math.abs(f.membrane.summary.recalledUsd - 2190.1275) < 1e-6);
});
