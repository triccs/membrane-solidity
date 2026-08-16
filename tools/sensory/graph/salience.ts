// graph/salience.ts — Agent B
//
// Computes per-symbol salience signals into the `salience` table:
//   churn_90d   commits touching the symbol's file in the last 90 days
//   complexity  1 + branches
//   hotspot     churn_90d * complexity
//   blast_radius transitive INCOMING calls|uses_modifier dependents,
//                PLUS depth-1 readers of storage vars the symbol writes
//                (computed for function/modifier/storage_var kinds; else 0)
//   pagerank    over `calls` edges, damping 0.85, 30 iterations, uniform init
//
// Reads and writes an existing graph.db (built by load.ts).

import { DatabaseSync } from 'node:sqlite';
import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const SENSORY_DIR: string = path.resolve(import.meta.dirname, '..');
const REPO_ROOT: string = path.resolve(SENSORY_DIR, '..', '..');
const DEFAULT_DB: string = path.join(SENSORY_DIR, 'graph.db');

const DAMPING = 0.85;
const PR_ITERS = 30;
// Kinds whose blast radius is meaningful (others get the DDL default of 0).
const BLAST_KINDS = new Set(['function', 'modifier', 'storage_var']);

export function resolveDbPath(): string {
  return process.env.GRAPH_DB ?? DEFAULT_DB;
}

// ONE git invocation. `--name-only --pretty=format:` prints, per commit, the
// changed paths (one per line) separated by blank lines. A path appears at most
// once per commit, so counting occurrences == commits touching that path.
function gitChurn(repoRoot: string): Map<string, number> {
  const counts = new Map<string, number>();
  let out: string;
  try {
    out = execFileSync(
      'git',
      ['log', '--since=90.days', '--name-only', '--pretty=format:'],
      { cwd: repoRoot, encoding: 'utf8', maxBuffer: 256 * 1024 * 1024 },
    );
  } catch {
    return counts; // not a git repo / git unavailable -> zero churn
  }
  for (const line of out.split('\n')) {
    const p = line.trim();
    if (p.length === 0) continue;
    counts.set(p, (counts.get(p) ?? 0) + 1);
  }
  return counts;
}

function addToSet<K, V>(m: Map<K, Set<V>>, k: K, v: V): void {
  let s = m.get(k);
  if (s === undefined) {
    s = new Set<V>();
    m.set(k, s);
  }
  s.add(v);
}

export type SalienceStats = {
  symbols: number;
  computedBlast: number;
  pagerankSum: number;
  computed_at: string;
};

export function computeSalience(dbPath: string = resolveDbPath()): SalienceStats {
  if (!existsSync(dbPath)) {
    throw new Error(`salience: db not found at ${dbPath}`);
  }
  const db = new DatabaseSync(dbPath);

  // ---- load rows ----
  const files = db.prepare('SELECT id, path FROM files').all() as {
    id: number;
    path: string;
  }[];
  const symbols = db.prepare('SELECT id, file_id, kind, branches FROM symbols').all() as {
    id: number;
    file_id: number;
    kind: string;
    branches: number;
  }[];
  const edges = db.prepare('SELECT src, dst, kind FROM edges').all() as {
    src: number;
    dst: number;
    kind: string;
  }[];

  // ---- churn (file -> count), symbols inherit their file's churn ----
  const churnByPath = gitChurn(REPO_ROOT);
  const churnByFileId = new Map<number, number>();
  for (const f of files) churnByFileId.set(f.id, churnByPath.get(f.path) ?? 0);

  // ---- adjacency for blast radius ----
  // incoming[dst] = set of direct dependents (callers/modifier-users) of dst.
  const incoming = new Map<number, Set<number>>();
  // writesByFn[src] = set of vars src writes.
  const writesByFn = new Map<number, Set<number>>();
  // readersByVar[var] = set of symbols that read var.
  const readersByVar = new Map<number, Set<number>>();
  // out-adjacency + out-degree for pagerank (calls only).
  const outCalls = new Map<number, number[]>();
  const outDeg = new Map<number, number>();

  const symbolIdSet = new Set<number>(symbols.map((s) => s.id));

  for (const e of edges) {
    if (e.kind === 'calls' || e.kind === 'uses_modifier') {
      addToSet(incoming, e.dst, e.src);
    } else if (e.kind === 'writes') {
      addToSet(writesByFn, e.src, e.dst);
    } else if (e.kind === 'reads') {
      addToSet(readersByVar, e.dst, e.src);
    }
    if (e.kind === 'calls' && symbolIdSet.has(e.src) && symbolIdSet.has(e.dst)) {
      let arr = outCalls.get(e.src);
      if (arr === undefined) {
        arr = [];
        outCalls.set(e.src, arr);
      }
      arr.push(e.dst);
      outDeg.set(e.src, (outDeg.get(e.src) ?? 0) + 1);
    }
  }

  // ---- blast radius per node (reverse BFS over calls|uses_modifier) ----
  function blastOf(n: number): number {
    const visited = new Set<number>();
    const queue: number[] = [];
    for (const d of incoming.get(n) ?? []) if (d !== n) queue.push(d);
    let head = 0;
    while (head < queue.length) {
      const d = queue[head++];
      if (d === n || visited.has(d)) continue;
      visited.add(d);
      for (const p of incoming.get(d) ?? []) {
        if (p !== n && !visited.has(p)) queue.push(p);
      }
    }
    // depth-1 readers of storage vars this symbol writes.
    for (const v of writesByFn.get(n) ?? []) {
      for (const r of readersByVar.get(v) ?? []) {
        if (r !== n) visited.add(r);
      }
    }
    return visited.size;
  }

  const blast = new Map<number, number>();
  let computedBlast = 0;
  for (const s of symbols) {
    if (BLAST_KINDS.has(s.kind)) {
      blast.set(s.id, blastOf(s.id));
      computedBlast += 1;
    } else {
      blast.set(s.id, 0);
    }
  }

  // ---- pagerank over calls edges (damping 0.85, 30 iters, uniform init) ----
  const ids = symbols.map((s) => s.id);
  const N = ids.length;
  const pr = new Map<number, number>();
  const init = N > 0 ? 1 / N : 0;
  for (const id of ids) pr.set(id, init);

  for (let iter = 0; iter < PR_ITERS; iter++) {
    // Dangling mass (nodes with no outgoing calls) is redistributed uniformly,
    // so the vector keeps summing to 1.
    let dangling = 0;
    for (const id of ids) {
      if ((outDeg.get(id) ?? 0) === 0) dangling += pr.get(id)!;
    }
    const base = (1 - DAMPING) / N + (DAMPING * dangling) / N;
    const next = new Map<number, number>();
    for (const id of ids) next.set(id, base);
    for (const [src, dsts] of outCalls) {
      const share = (DAMPING * pr.get(src)!) / dsts.length;
      for (const dst of dsts) next.set(dst, next.get(dst)! + share);
    }
    for (const id of ids) pr.set(id, next.get(id)!);
  }
  let prSum = 0;
  for (const id of ids) prSum += pr.get(id)!;

  // ---- write salience ----
  const computed_at = new Date().toISOString();
  db.exec('BEGIN');
  try {
    db.exec('DELETE FROM salience');
    const ins = db.prepare(
      `INSERT INTO salience(
         symbol_id, churn_90d, complexity, hotspot, blast_radius, pagerank, computed_at)
       VALUES(?,?,?,?,?,?,?)`,
    );
    for (const s of symbols) {
      const churn = churnByFileId.get(s.file_id) ?? 0;
      const complexity = 1 + (s.branches ?? 0);
      const hotspot = churn * complexity;
      ins.run(
        s.id,
        churn,
        complexity,
        hotspot,
        blast.get(s.id) ?? 0,
        pr.get(s.id) ?? 0,
        computed_at,
      );
    }
    db.exec('COMMIT');
  } catch (err) {
    db.exec('ROLLBACK');
    db.close();
    throw err;
  }
  db.close();

  return { symbols: N, computedBlast, pagerankSum: prSum, computed_at };
}

function main(): void {
  const dbPath = resolveDbPath();
  try {
    const s = computeSalience(dbPath);
    console.log(
      `salience: ${dbPath} | symbols=${s.symbols} blast_computed=${s.computedBlast} ` +
        `pagerank_sum=${s.pagerankSum.toFixed(6)}`,
    );
  } catch (e) {
    console.error(`salience: FAILED — ${(e as Error).message}`);
    process.exit(1);
  }
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  main();
}
