// Contract test: the written tables against the spec's own §7.1 text (docs/RESEARCH-RECALL-COVERAGE-DATASET.md).
// Every enumeration and column list below is parsed from the spec, so a spec edit or a schema edit that drifts fails
// here. The only differences allowed are the named extensions (each a spec-change request, src/schema.ts).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

import { POLICY_SCENARIOS, PROVENANCE_LABELS } from '../src/schema.ts';
import type { HypothesisRow } from '../src/schema.ts';
import { HYPOTHESIS_COLUMNS, POSITION_COLUMNS, REPLAY_COLUMNS, TRANSMUTER_STATE_COLUMNS, VENUE_STATE_COLUMNS } from '../src/replay/rows.ts';

const SPEC = readFileSync(join(dirname(fileURLToPath(import.meta.url)), '..', '..', '..', 'docs', 'RESEARCH-RECALL-COVERAGE-DATASET.md'), 'utf8');
const TABLES = SPEC.slice(SPEC.indexOf('### 7.1 Tables'), SPEC.indexOf('### 7.2 Loader contract'));

/** The §7.1 column list of `table`: its block up to the next table name, parentheses and "PK …" stripped. */
function specColumns(table: string, next: string): string[] {
  const start = TABLES.indexOf(`\n${table} `);
  const end = TABLES.indexOf(`\n${next} `, start + 1);
  assert.ok(start >= 0 && end > start, `spec §7.1 block for ${table}`);
  let body = TABLES.slice(start + table.length + 1, end);
  body = body.replace(/PK \([^)]*\)/g, '');
  let prev = '';
  while (prev !== body) { prev = body; body = body.replace(/\([^()]*\)/g, ''); }
  return body.split(',').map((c) => c.replace(/\bPK\b/, '').replace(/--.*$/m, '').trim()).filter((c) => c.length > 0);
}

/** The alternatives of `name (a | b | …)` in §7.1. */
function specEnum(name: string): string[] {
  const m = new RegExp(`${name} \\(([^)]*)\\)`, 's').exec(TABLES);
  assert.ok(m, `spec §7.1 enumeration ${name}`);
  // Text after a ';' inside the parentheses is a note (e.g. "n/a only on gate 1 spec rows"), not an alternative.
  return m[1].split(';')[0].split('|').map((s) => s.trim());
}

test('policy_scenario: exactly the spec §7.1 list (no commit_partial_recall, no curator_first_loss)', () => {
  assert.deepEqual([...POLICY_SCENARIOS].sort(), specEnum('policy_scenario').sort());
});

test('replays columns: exactly the spec §7.1 list, bond_required_usd / bridge_required_usd included', () => {
  assert.deepEqual([...REPLAY_COLUMNS].sort(), specColumns('replays', 'hypotheses').sort());
});

test('hypotheses: the spec columns (tier included); verdict and tier enumerations, plus the named `incomplete` extension', () => {
  assert.deepEqual([...HYPOTHESIS_COLUMNS].sort(), specColumns('hypotheses', 'recall_log').sort());
  assert.deepEqual(specEnum('verdict'), ['pass', 'near_miss', 'miss', 'n/a']);
  assert.deepEqual(specEnum('tier'), ['raw', 'committed', 'n/a']);
  // compile-time: every spec verdict and tier is assignable; `incomplete` is the one named extension (score.ts).
  const v: HypothesisRow['verdict'][] = ['pass', 'near_miss', 'miss', 'n/a', 'incomplete'];
  const t: HypothesisRow['tier'][] = ['raw', 'committed', 'n/a'];
  assert.equal(v.length + t.length, 8);
});

test('transmuter_state: the spec columns; positions and venue_state: the spec columns plus the named extensions', () => {
  assert.deepEqual([...TRANSMUTER_STATE_COLUMNS].sort(), specColumns('transmuter_state', 'oracle_paths').sort());
  const pos = specColumns('positions', 'replays');
  assert.deepEqual([...POSITION_COLUMNS].filter((c) => !pos.includes(c)), ['venue_id']);
  assert.deepEqual(pos.filter((c) => !(POSITION_COLUMNS as readonly string[]).includes(c)), []);
  const vs = specColumns('venue_state', 'transmuter_state').map((c) => c.replace(/\s+.*$/, ''));
  assert.deepEqual([...VENUE_STATE_COLUMNS].filter((c) => !vs.includes(c)).sort(), ['accrued_to_treasury', 'active', 'borrowing_enabled']);
  assert.deepEqual(vs.filter((c) => !(VENUE_STATE_COLUMNS as readonly string[]).includes(c)), []);
});

test('proxy levels are the spec order only; fork_replay / slot_estimated are provenance labels', () => {
  const m = /Proxy order:\s*([^;]*);/.exec(TABLES);
  assert.ok(m);
  assert.deepEqual(m[1].split('<').map((s) => s.trim()), ['none', 'hourly', 'bound_best', 'bound_worst']);
  assert.ok(!/fork_replay|slot_estimated/.test(TABLES), 'the spec has no such level today (spec-change request)');
  assert.deepEqual(Object.values(PROVENANCE_LABELS), ['provenance:fork_replay', 'provenance:slot_estimated']);
});
