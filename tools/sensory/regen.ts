// regen.ts — Agent B
//
// Orchestrates the sensory pipeline: extract -> load -> salience.
// Prints per-stage wall time + total, then final DB row counts per table.
// Exits non-zero if any stage fails.
//
// Flags:
//   --skip-extract   reuse the existing build/graph.jsonl (iterate on load/salience)
//
// Env overrides (honored by load/salience):
//   GRAPH_JSONL  path to the interchange file  (default tools/sensory/build/graph.jsonl)
//   GRAPH_DB     path to the sqlite db          (default tools/sensory/graph.db)

import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { load, resolveJsonlPath, resolveDbPath } from './graph/load.ts';
import { computeSalience } from './graph/salience.ts';

const SENSORY_DIR: string = import.meta.dirname;
const EXTRACT_TS: string = path.join(SENSORY_DIR, 'extract', 'extract.ts');

function fmtMs(ms: number): string {
  return `${(ms / 1000).toFixed(2)}s`;
}

function runStage(name: string, fn: () => void): number {
  const t0 = performance.now();
  fn();
  const dt = performance.now() - t0;
  console.log(`  [${name}] ${fmtMs(dt)}`);
  return dt;
}

function main(): void {
  const skipExtract = process.argv.includes('--skip-extract');
  const jsonlPath = resolveJsonlPath();
  const dbPath = resolveDbPath();

  console.log('regen: sensory pipeline');
  console.log(`  jsonl = ${jsonlPath}`);
  console.log(`  db    = ${dbPath}`);
  console.log(`  extract = ${skipExtract ? 'SKIPPED' : 'yes'}`);

  const total0 = performance.now();

  try {
    // ---- stage 1: extract (spawns Agent A's extractor) ----
    if (!skipExtract) {
      runStage('extract', () => {
        if (!existsSync(EXTRACT_TS)) {
          throw new Error(`extractor not found at ${EXTRACT_TS}`);
        }
        const r = spawnSync(
          process.execPath,
          ['--experimental-strip-types', EXTRACT_TS],
          { cwd: SENSORY_DIR, stdio: 'inherit', env: process.env },
        );
        if (r.error) throw r.error;
        if (r.status !== 0) {
          throw new Error(`extractor exited with status ${r.status}`);
        }
      });
    } else if (!existsSync(jsonlPath)) {
      throw new Error(`--skip-extract but no JSONL at ${jsonlPath}`);
    }

    // ---- stage 2: load ----
    runStage('load', () => {
      const s = load(jsonlPath, dbPath);
      console.log(
        `    loaded meta=${s.meta} files=${s.files} symbols=${s.symbols} ` +
          `(stubs=${s.fileStubs}) edges=${s.edges} skipped=${s.edgesSkipped}/${s.edgesTotal}`,
      );
    });

    // ---- stage 3: salience ----
    runStage('salience', () => {
      const s = computeSalience(dbPath);
      console.log(
        `    salience symbols=${s.symbols} blast_computed=${s.computedBlast} ` +
          `pagerank_sum=${s.pagerankSum.toFixed(6)}`,
      );
    });
  } catch (e) {
    console.error(`regen: FAILED — ${(e as Error).message}`);
    process.exit(1);
  }

  const total = performance.now() - total0;
  console.log(`  [total] ${fmtMs(total)}`);

  // ---- final DB stats ----
  printDbStats(dbPath);
}

function printDbStats(dbPath: string): void {
  const db = new DatabaseSync(dbPath);
  const tables = ['meta', 'files', 'symbols', 'edges', 'salience'];
  console.log('regen: DB row counts');
  for (const t of tables) {
    const row = db.prepare(`SELECT COUNT(*) AS c FROM ${t}`).get() as { c: number };
    console.log(`  ${t.padEnd(9)} ${row.c}`);
  }
  db.close();
}

main();
