// Cell scoring (src/replay/score.ts, spec §11 clean-story test, §7.1 verdicts, §12 hypotheses): the Material test on the
// MR-DESIGN siblings with and without holding days, the verdict ladder, and the hypothesis rows on real E4 cells.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { aggregateCells, cellDimsOfRow, cellHypothesis, cleanStory, families, familyKey, materialNearMiss, siblingMaterial, POLICY_STATUS_NOTE } from '../src/replay/score.ts';
import type { CellAggregate } from '../src/replay/score.ts';
import { cellKeyHash } from '../src/replay/rows.ts';
import { E4_CLASS_POINTS } from '../src/replay/grid.ts';
import type { CellSpec } from '../src/replay/grid.ts';
import { RATE_VARIANTS } from '../src/replay/rates.ts';
import { incumbentRows, loadE4Inputs, runMembraneCells } from '../src/replay/e4.ts';
import type { ReplayRow } from '../src/schema.ts';

/** A minimal aggregate: what the Material / clean-story logic reads. */
function agg(key: string, rate: ReplayRow['rate_scenario'], ov: ReplayRow['ov_scenario'], deltas: (number | null)[], gaps: (number | null)[],
  holdingDays: number | null, replays = deltas.length): CellAggregate {
  return { cell_key: key, family: 'f', first: { rate_scenario: rate, ov_scenario: ov } as ReplayRow, replays, deltas, gaps, holdingDays } as unknown as CellAggregate;
}

test('siblingMaterial: median of ΔSALR + gap·h/365 when h is known; sign agreement when it is not', () => {
  // h = 36.5 d: margins 100 − 1000/10 = 0, 200 − 50 = 150, 50 + 10 = 60 → median 60.
  const known = siblingMaterial(agg('a', 'MR-DESIGN-a-seed', 'ov0', [100, 200, 50], [-1000, -500, 100], 36.5));
  assert.equal(known.decided, 'pass');
  assert.ok(Math.abs(known.marginBps! - 60) < 1e-9);
  assert.equal(siblingMaterial(agg('a', 'MR-DESIGN-a-seed', 'ov0', [10], [-3650], 36.5)).decided, 'fail'); // 10 − 365 < 0
  assert.equal(siblingMaterial(agg('a', 'MR-DESIGN-a-seed', 'ov0', [10, 20], [5, 1], null)).decided, 'pass');
  assert.equal(siblingMaterial(agg('a', 'MR-DESIGN-a-seed', 'ov0', [-10, -20], [-5, 0], null)).decided, 'fail');
  assert.equal(siblingMaterial(agg('a', 'MR-DESIGN-a-seed', 'ov0', [10], [-5], null)).decided, 'incomplete');
  assert.equal(siblingMaterial(agg('a', 'MR-DESIGN-a-seed', 'ov0', [10, null], [1, 1], 3)).decided, 'incomplete');
  assert.equal(siblingMaterial(agg('a', 'MR-DESIGN-a-seed', 'ov0', [], [], 3)).decided, 'incomplete');
});

test('clean story: near_miss at best (One sentence is unsigned); Material fail → miss; missing sibling → incomplete; no member → miss', () => {
  const sib = (rate: 'MR-DESIGN-a-seed' | 'MR-DESIGN-a-track', ov: 'ov0' | 'ova', d: number) => agg(`${rate}/${ov}`, rate, ov, [d], [10], 10);
  const base = agg('code', 'MR-CODE', 'n/a', [5], [10], 10);
  const all = [base, sib('MR-DESIGN-a-seed', 'ov0', 5), sib('MR-DESIGN-a-seed', 'ova', 5), sib('MR-DESIGN-a-track', 'ov0', 5), sib('MR-DESIGN-a-track', 'ova', 5)];
  const ok = cleanStory(base, all);
  assert.deepEqual([ok.real, ok.material.result, ok.honest, ok.oneSentence, ok.verdict], ['pass', 'pass', 'pass', 'fail', 'near_miss']);
  assert.equal(ok.material.seedCellKey, 'MR-DESIGN-a-seed/ov0');
  assert.equal(ok.material.siblings.length, 4, 'a base cell (ov n/a) reads both ov siblings of both a variants');
  const bad = [...all.slice(0, 4), sib('MR-DESIGN-a-track', 'ova', -50)];
  const m = cleanStory(base, bad);
  assert.equal(m.material.result, 'fail');
  assert.equal(m.verdict, 'miss');
  assert.ok(m.material.marginBps! < 0 && materialNearMiss(m.material));
  assert.equal(cleanStory(base, all.slice(0, 4)).verdict, 'incomplete');
  // A sibling's own cell: only its own ov's two a variants are read.
  const own = cleanStory(all[2]!, all);
  assert.deepEqual(own.material.siblings.map((s) => `${s.rate}/${s.ov}`), ['MR-DESIGN-a-seed/ova', 'MR-DESIGN-a-track/ova']);
  assert.equal(cleanStory(agg('x', 'MR-CODE', 'n/a', [], [], 10, 0), all).verdict, 'miss');
});

test('real E4 cells: families group the rate siblings; hypothesis rows test each cell and record its a-seed sibling', () => {
  const inputs = loadE4Inputs({ clusterFilter: (id) => id.includes('/USDC/') && id.includes('/d0-1pp/') });
  const inc = incumbentRows(inputs);
  const spec: CellSpec = { block: 't', event: 'EV-4', oracle: 'incumbent', cls: E4_CLASS_POINTS[1]!, ltvMap: 'same_buffer', leg: 'master',
    policy: 'baseline', size: { size: '1x', rank: 'only' }, fill: 'back', tm: 'TM-unbound', rates: RATE_VARIANTS.master, kFirst: [12], kExp: [3600] };
  const pol: CellSpec = { ...spec, policy: 'restore_gap_scaled', rates: [RATE_VARIANTS.master[0]!] };
  const out = runMembraneCells(inputs, inc, [spec, pol]);
  // Every row's cell_key is the hash of its own dims.
  for (const r of out.rows) assert.equal(cellKeyHash(cellDimsOfRow(r)), r.cell_key);
  const aggs = aggregateCells(out.rows, out.delta);
  const fams = families(aggs);
  for (const a of aggs.values()) {
    const fam = fams.get(a.family)!;
    assert.ok(fam.includes(a));
    if (a.first.policy_scenario === 'baseline') assert.equal(fam.length, 5, 'MR-CODE + the 4 MR-DESIGN siblings');
    const h = cellHypothesis(a, fam, 1, 'e4');
    const res = JSON.parse(h.result) as { tested_cell_key: string; tests: { material: string } };
    assert.equal(res.tested_cell_key, a.cell_key);
    if (a.first.policy_scenario === 'baseline') {
      assert.equal(h.rung, 0);
      assert.equal(h.change, 'baseline replay');
      const seed = fam.find((x) => x.first.rate_scenario === 'MR-DESIGN-a-seed' && x.first.ov_scenario === (a.first.ov_scenario === 'n/a' ? 'ov0' : a.first.ov_scenario))!;
      assert.equal(h.cell_key, seed.cell_key);
      assert.ok(['near_miss', 'miss'].includes(h.verdict), h.verdict);
    } else {
      // The policy cell has no MR-DESIGN siblings in its own family: Material is incomplete, not guessed.
      assert.equal(h.rung, 7);
      assert.equal(h.change, 'policy:restore_gap_scaled');
      assert.equal(h.verdict, 'incomplete');
      assert.notEqual(familyKey(a.first), [...fams.keys()].find((k) => fams.get(k)!.some((x) => x.first.policy_scenario === 'baseline')));
    }
    if (a.replays > 0) assert.ok(a.salrBps.median !== null && a.calmGapBpsYr.median !== null && a.holdingDays !== null);
  }
});

test('recall_to_B cells (OQ-18 owner direction, not built) score with their own MR-DESIGN siblings and say what they are on every hypothesis row', () => {
  const inputs = loadE4Inputs({ clusterFilter: (id) => id.includes('/USDC/') && id.includes('/d0-1pp/') });
  const inc = incumbentRows(inputs);
  const spec: CellSpec = { block: 't', event: 'EV-4', oracle: 'incumbent', cls: E4_CLASS_POINTS[1]!, ltvMap: 'same_buffer', leg: 'master',
    policy: 'recall_to_B', size: { size: '1x', rank: 'only' }, fill: 'back', tm: 'TM-unbound', rates: RATE_VARIANTS.master, kFirst: [12], kExp: [3600] };
  const out = runMembraneCells(inputs, inc, [{ ...spec, policy: 'baseline' }, spec]);
  const aggs = aggregateCells(out.rows, out.delta);
  const fams = families(aggs);
  let n = 0;
  for (const a of aggs.values()) {
    if (a.first.policy_scenario !== 'recall_to_B') continue;
    const fam = fams.get(a.family)!;
    assert.equal(fam.length, 5, 'recall_to_B has its own MR-CODE + 4 MR-DESIGN siblings (the grid writes every rate for it)');
    const h = cellHypothesis(a, fam, 1, 'e4');
    assert.equal(h.rung, 7);
    assert.equal(h.change, 'policy:recall_to_B');
    assert.ok(h.notes.startsWith(POLICY_STATUS_NOTE.recall_to_B!), h.notes);
    assert.match(h.notes, /owner direction 2026-10-05 \(OQ-18\), not built/);
    n++;
  }
  assert.equal(n, 5);
});
