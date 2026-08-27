// graph/load.ts — Agent B
//
// JSONL (build/graph.jsonl) -> SQLite (graph.db). Reads the interchange records
// emitted by the extractor (Agent A), creates the exact DDL from CONTRACT.md,
// loads everything inside a single transaction into `graph.db.tmp`, then renames
// atomically over `graph.db`.
//
// -------------------------------------------------------------------------
// SourceUnit / file-stub representation (documented per CONTRACT.md):
//
//   `imports` edges are file-level: their src/dst are solc SourceUnit ast_ids,
//   NOT symbol ast_ids. The extractor does not emit a `symbol` record for a
//   SourceUnit (its kind list has no "file"). So the edges' src/dst would have
//   no matching row in `symbols` and every imports edge would be skipped.
//
//   To make those FK-ish joins resolve, this loader synthesizes ONE stub row in
//   `symbols` per file, with:
//       id        = the file's SourceUnit ast_id
//       kind      = 'file'
//       name      = basename(path)
//       qualified = path
//       file_id   = that file's row id
//   The SourceUnit ast_id is read from the `file` record's `ast_id` field (the
//   contract says "loader maps SourceUnits to files" — the file record is the
//   only per-file carrier of that mapping). For resilience a few alternate field
//   names are also accepted. If a file record carries no SourceUnit id, no stub
//   is created for it and its imports edges are (correctly) counted as skipped.
// -------------------------------------------------------------------------

import { DatabaseSync } from 'node:sqlite';
import {
  readFileSync,
  renameSync,
  mkdirSync,
  existsSync,
  rmSync,
} from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const SENSORY_DIR: string = path.resolve(import.meta.dirname, '..');
export const DEFAULT_JSONL: string = path.join(SENSORY_DIR, 'build', 'graph.jsonl');
export const DEFAULT_DB: string = path.join(SENSORY_DIR, 'graph.db');

export function resolveJsonlPath(): string {
  return process.env.GRAPH_JSONL ?? DEFAULT_JSONL;
}
export function resolveDbPath(): string {
  return process.env.GRAPH_DB ?? DEFAULT_DB;
}

// Exact DDL from CONTRACT.md — do not deviate.
const DDL: string = `
CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);

CREATE TABLE files(
  id INTEGER PRIMARY KEY, path TEXT UNIQUE NOT NULL,
  lang TEXT NOT NULL, kind TEXT NOT NULL, loc INT NOT NULL);

CREATE TABLE symbols(
  id INTEGER PRIMARY KEY,
  file_id INT NOT NULL REFERENCES files(id),
  kind TEXT NOT NULL, name TEXT NOT NULL, qualified TEXT NOT NULL,
  parent_id INT REFERENCES symbols(id),
  selector TEXT, signature TEXT, visibility TEXT, mutability TEXT,
  natspec TEXT, start_line INT, end_line INT, branches INT NOT NULL DEFAULT 0);

CREATE TABLE edges(
  src INT NOT NULL, dst INT NOT NULL, kind TEXT NOT NULL,
  resolved INT NOT NULL DEFAULT 1, site_line INT,
  PRIMARY KEY(src, dst, kind, site_line)) WITHOUT ROWID;

CREATE TABLE salience(
  symbol_id INT PRIMARY KEY REFERENCES symbols(id),
  churn_90d INT NOT NULL DEFAULT 0,
  complexity REAL NOT NULL DEFAULT 1,
  hotspot REAL NOT NULL DEFAULT 0,
  blast_radius INT NOT NULL DEFAULT 0,
  pagerank REAL NOT NULL DEFAULT 0,
  computed_at TEXT);

CREATE INDEX idx_sym_name ON symbols(name);
CREATE INDEX idx_sym_kind ON symbols(kind);
CREATE INDEX idx_edge_src ON edges(src, kind);
CREATE INDEX idx_edge_dst ON edges(dst, kind);
`;

type MetaRec = {
  t: 'meta';
  git_head?: string;
  dirty?: boolean;
  generated_at?: string;
  solc?: string;
};
type FileRec = {
  t: 'file';
  path: string;
  lang: string;
  kind: string;
  loc: number;
  // SourceUnit ast_id (see header comment) — primary + accepted aliases.
  ast_id?: number;
  source_unit_id?: number;
  sourceUnitId?: number;
  sourceUnit?: number;
};
type SymbolRec = {
  t: 'symbol';
  ast_id: number;
  file: string;
  kind: string;
  name: string;
  qualified: string;
  parent_ast_id?: number | null;
  selector?: string | null;
  signature?: string | null;
  visibility?: string | null;
  mutability?: string | null;
  natspec?: string | null;
  start_line?: number | null;
  end_line?: number | null;
  branches?: number;
};
type EdgeRec = {
  t: 'edge';
  src_ast_id: number;
  dst_ast_id: number;
  kind: string;
  resolved?: number;
  site_line?: number | null;
};

export type LoadStats = {
  meta: number;
  files: number;
  symbols: number; // includes synthesized file stubs
  fileStubs: number;
  edges: number; // inserted
  edgesSkipped: number; // src or dst had no symbol record
  edgesTotal: number;
};

function sourceUnitIdOf(f: FileRec): number | null {
  const v = f.ast_id ?? f.source_unit_id ?? f.sourceUnitId ?? f.sourceUnit;
  return typeof v === 'number' ? v : null;
}

export function load(
  jsonlPath: string = resolveJsonlPath(),
  dbPath: string = resolveDbPath(),
): LoadStats {
  if (!existsSync(jsonlPath)) {
    throw new Error(`load: JSONL not found at ${jsonlPath}`);
  }

  const raw = readFileSync(jsonlPath, 'utf8');
  const lines = raw.split('\n');

  const meta: MetaRec[] = [];
  const files: FileRec[] = [];
  const symbols: SymbolRec[] = [];
  const edges: EdgeRec[] = [];

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i].trim();
    if (line.length === 0) continue;
    let rec: { t?: string };
    try {
      rec = JSON.parse(line);
    } catch (e) {
      throw new Error(`load: malformed JSON on line ${i + 1}: ${(e as Error).message}`);
    }
    switch (rec.t) {
      case 'meta':
        meta.push(rec as MetaRec);
        break;
      case 'file':
        files.push(rec as FileRec);
        break;
      case 'symbol':
        symbols.push(rec as SymbolRec);
        break;
      case 'edge':
        edges.push(rec as EdgeRec);
        break;
      default:
        throw new Error(`load: unknown record type "${rec.t}" on line ${i + 1}`);
    }
  }

  const tmpPath = dbPath + '.tmp';
  if (existsSync(tmpPath)) rmSync(tmpPath, { force: true });
  mkdirSync(path.dirname(dbPath), { recursive: true });

  const db = new DatabaseSync(tmpPath);
  db.exec('PRAGMA foreign_keys = OFF;'); // edges are FK-free by design
  db.exec(DDL);

  const stats: LoadStats = {
    meta: 0,
    files: 0,
    symbols: 0,
    fileStubs: 0,
    edges: 0,
    edgesSkipped: 0,
    edgesTotal: edges.length,
  };

  db.exec('BEGIN');
  try {
    // ---- meta ----
    const insMeta = db.prepare('INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)');
    insMeta.run('schema_version', '1');
    const m = meta[0];
    if (m) {
      if (m.git_head != null) insMeta.run('git_head', String(m.git_head));
      if (m.dirty != null) insMeta.run('dirty', String(m.dirty));
      if (m.generated_at != null) insMeta.run('generated_at', String(m.generated_at));
      if (m.solc != null) insMeta.run('solc', String(m.solc));
    }
    stats.meta = db.prepare('SELECT COUNT(*) AS c FROM meta').get()!.c as number;

    // ---- files ---- (assign sequential ids; track path -> file_id)
    const insFile = db.prepare(
      'INSERT INTO files(id, path, lang, kind, loc) VALUES(?, ?, ?, ?, ?)',
    );
    const pathToFileId = new Map<string, number>();
    let fileId = 0;
    for (const f of files) {
      if (pathToFileId.has(f.path)) continue; // dedup by unique path
      fileId += 1;
      insFile.run(fileId, f.path, f.lang, f.kind, f.loc | 0);
      pathToFileId.set(f.path, fileId);
    }
    stats.files = pathToFileId.size;

    // ---- symbols (real) ----
    const insSym = db.prepare(
      `INSERT OR IGNORE INTO symbols(
         id, file_id, kind, name, qualified, parent_id, selector, signature,
         visibility, mutability, natspec, start_line, end_line, branches)
       VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
    );
    const symbolIds = new Set<number>();
    for (const s of symbols) {
      const fid = pathToFileId.get(s.file);
      if (fid === undefined) {
        // No file record for this symbol's file — upstream inconsistency; skip.
        continue;
      }
      insSym.run(
        s.ast_id,
        fid,
        s.kind,
        s.name,
        s.qualified,
        s.parent_ast_id ?? null,
        s.selector ?? null,
        s.signature ?? null,
        s.visibility ?? null,
        s.mutability ?? null,
        s.natspec ?? null,
        s.start_line ?? null,
        s.end_line ?? null,
        (s.branches ?? 0) | 0,
      );
      symbolIds.add(s.ast_id);
    }

    // ---- file-stub symbols (SourceUnit representation, see header) ----
    for (const f of files) {
      const su = sourceUnitIdOf(f);
      if (su === null) continue;
      if (symbolIds.has(su)) continue; // never clobber a real symbol
      const fid = pathToFileId.get(f.path);
      if (fid === undefined) continue;
      insSym.run(
        su,
        fid,
        'file',
        path.basename(f.path),
        f.path,
        null, // parent_id
        null, // selector
        null, // signature
        null, // visibility
        null, // mutability
        null, // natspec
        null, // start_line
        null, // end_line
        0, // branches
      );
      symbolIds.add(su);
      stats.fileStubs += 1;
    }
    stats.symbols = symbolIds.size;

    // ---- edges (skip any whose src/dst has no symbol record) ----
    const insEdge = db.prepare(
      'INSERT OR IGNORE INTO edges(src, dst, kind, resolved, site_line) VALUES(?,?,?,?,?)',
    );
    for (const e of edges) {
      if (!symbolIds.has(e.src_ast_id) || !symbolIds.has(e.dst_ast_id)) {
        stats.edgesSkipped += 1;
        continue;
      }
      insEdge.run(
        e.src_ast_id,
        e.dst_ast_id,
        e.kind,
        e.resolved ?? 1,
        e.site_line ?? null,
      );
    }
    stats.edges = db.prepare('SELECT COUNT(*) AS c FROM edges').get()!.c as number;

    db.exec('COMMIT');
  } catch (err) {
    db.exec('ROLLBACK');
    db.close();
    rmSync(tmpPath, { force: true });
    throw err;
  }

  db.close();

  // Skip-count sanity gate: >5% of edges skipped means something is wrong upstream.
  const skipPct =
    stats.edgesTotal > 0 ? (stats.edgesSkipped / stats.edgesTotal) * 100 : 0;
  if (stats.edgesSkipped > 0) {
    console.warn(
      `load: skipped ${stats.edgesSkipped}/${stats.edgesTotal} edges ` +
        `(${skipPct.toFixed(2)}%) with no symbol record for src or dst`,
    );
  }
  if (skipPct > 5) {
    rmSync(tmpPath, { force: true });
    throw new Error(
      `load: ${skipPct.toFixed(2)}% of edges skipped (> 5%) — aborting, upstream extractor likely broken`,
    );
  }

  // Atomic publish.
  renameSync(tmpPath, dbPath);
  return stats;
}

// Standalone entrypoint.
function main(): void {
  const jsonlPath = resolveJsonlPath();
  const dbPath = resolveDbPath();
  try {
    const stats = load(jsonlPath, dbPath);
    console.log(
      `load: ${dbPath} <- ${jsonlPath} | meta=${stats.meta} files=${stats.files} ` +
        `symbols=${stats.symbols} (stubs=${stats.fileStubs}) ` +
        `edges=${stats.edges} skipped=${stats.edgesSkipped}/${stats.edgesTotal}`,
    );
  } catch (e) {
    console.error(`load: FAILED — ${(e as Error).message}`);
    process.exit(1);
  }
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  main();
}
