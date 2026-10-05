// Contract test: the written tables against the spec's own §7.1 text (docs/RESEARCH-RECALL-COVERAGE-DATASET.md).
// Every enumeration and column list below is parsed from the spec, so a spec edit or a schema edit that drifts fails
// here. Release 0.2.0's named extensions (positions.venue_id; venue_state.active / borrowing_enabled /
// accrued_to_treasury; the `incomplete` verdict; fork_replay / slot_estimated as provenance labels; the mixed-proxy-sides
// rule; m_used = n/a on E1 rows) are now spec text (spec appendix A57), so the written columns and enums must equal the
// spec's exactly, and the spec's wording of each former extension is asserted below.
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

test('hypotheses: the spec columns (tier included); the verdict enumeration includes `incomplete`, tier is raw | committed | n/a', () => {
  assert.deepEqual([...HYPOTHESIS_COLUMNS].sort(), specColumns('hypotheses', 'recall_log').sort());
  assert.deepEqual(specEnum('verdict'), ['pass', 'near_miss', 'miss', 'incomplete', 'n/a']);
  assert.deepEqual(specEnum('tier'), ['raw', 'committed', 'n/a']);
  // compile-time: every spec verdict and tier is assignable to the row type, and nothing else is.
  const v: HypothesisRow['verdict'][] = ['pass', 'near_miss', 'miss', 'incomplete', 'n/a'];
  const t: HypothesisRow['tier'][] = ['raw', 'committed', 'n/a'];
  assert.deepEqual([...v].sort(), [...specEnum('verdict')].sort());
  assert.deepEqual([...t].sort(), [...specEnum('tier')].sort());
  // The verdict note: n/a only on gate 1 spec rows; incomplete = a test that cannot be decided from the data held.
  assert.match(TABLES, /n\/a only on gate 1 spec rows/);
  assert.match(TABLES, /`incomplete` = a test cannot be decided\s+from the data held/);
  // Gate 1 census_compat verdict: the §8.2 rule, at tier = committed the rounding envelope, literal verdict in result.
  assert.match(TABLES, /at `tier = committed`, the rounding envelope\), with the literal ±0\.005 verdict recorded in `result`/);
});

test('transmuter_state, positions and venue_state: exactly the spec columns (venue_id and the Aave reserve flags are spec columns)', () => {
  assert.deepEqual([...TRANSMUTER_STATE_COLUMNS].sort(), specColumns('transmuter_state', 'oracle_paths').sort());
  assert.deepEqual([...POSITION_COLUMNS].sort(), specColumns('positions', 'replays').sort());
  assert.ok(POSITION_COLUMNS.includes('venue_id'));
  assert.match(TABLES, /venue_id \(the market or reserve borrowed from\)/);
  const vs = specColumns('venue_state', 'transmuter_state').map((c) => c.replace(/\s+.*$/, ''));
  assert.deepEqual([...VENUE_STATE_COLUMNS].sort(), [...vs].sort());
  for (const c of ['active', 'borrowing_enabled', 'accrued_to_treasury'] as const) assert.ok(vs.includes(c), c);
});

test('proxy levels are the spec order only; fork_replay / slot_estimated are provenance labels; the mixed-sides rule', () => {
  const m = /Proxy order:\s*([^;]*);/.exec(TABLES);
  assert.ok(m);
  const order = m[1].split('<').map((s) => s.trim());
  assert.deepEqual(order, ['none', 'hourly', 'bound_best', 'bound_worst']);
  // The spec names both tags as labels without an error bound, not proxy levels; schema.ts keeps them out of Proxy.
  const tags = /Provenance tags without an error bound are labels, not proxy levels:([\s\S]*?)\n\n/.exec(TABLES);
  assert.ok(tags, 'spec §7.1 names the provenance tags');
  assert.match(tags[1], /`fork_replay`/);
  assert.match(tags[1], /`slot_estimated`/);
  for (const l of ['fork_replay', 'slot_estimated']) assert.ok(!order.includes(l), `${l} is not a proxy level`);
  assert.deepEqual(Object.values(PROVENANCE_LABELS), ['provenance:fork_replay', 'provenance:slot_estimated']);
  // Inputs on both sides keep proxy = bound_worst and bound neither side (label proxy_sides_mixed, membraneRun.ts).
  assert.match(TABLES, /keeps `proxy = bound_worst` by the same rule, but it bounds the outcome on\s+neither side/);
  assert.match(TABLES, /`proxy_sides_mixed`/);
});

test('n/a on replays: the column notes name the rows that carry it (incumbent, census_compat, E1 spec m_used)', () => {
  assert.deepEqual(specEnum('return_leg'), ['master', 'carry', 'dex_nonusdc', 'n/a']);
  assert.deepEqual(specEnum('m_used'), ['temp_ltv', 'cap', 'n/a']);
  assert.match(TABLES, /E1 `spec` rows\s+carry `m_used = n\/a`/);
  assert.match(TABLES, /`census_compat` rows carry `return_leg`, `m_used`, `rate_scenario` and `tm_scenario` =\s+n\/a/);
});
