// membrane-code-graph — stdio MCP server over tools/sensory/graph.db (Agent C).
// Read-only. Serves the 7 tools defined in tools/sensory/CONTRACT.md.
// Erasable-TS only (no enum/namespace/param-props), ESM, no new npm deps.

import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import { DatabaseSync } from "node:sqlite";
import { execFileSync } from "node:child_process";
import { statSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, resolve } from "node:path";

// ── paths ────────────────────────────────────────────────────────────────
// this file lives at tools/sensory/mcp/server.ts
const HERE = dirname(fileURLToPath(import.meta.url)); // tools/sensory/mcp
const REPO_ROOT = resolve(HERE, "../../.."); // repo root (for git rev-parse)
const DB_PATH = process.env.GRAPH_DB
  ? resolve(process.env.GRAPH_DB)
  : resolve(HERE, "../graph.db"); // default tools/sensory/graph.db

const HARD_CAP = 200; // no tool ever returns more than 200 rows

// ── db handle: reopen READONLY when the file is atomically replaced ────────
// regen builds graph.db.tmp then renames over graph.db; the inode/mtime
// changes, so a per-request stat + mtime compare is enough to detect it.
type Row = Record<string, any>;
type DbState = {
  db: DatabaseSync;
  mtimeMs: number;
  gitHead: string | null;
  // symbol id → the OTHER symbol ids sharing its 4-byte selector (the
  // ABI-level dispatch class). Built once per db open; only classes with ≥2
  // members are recorded. This links structurally-implemented interfaces
  // (Cdp satisfies ILiquidationPositionView without inheriting it, so no
  // overrides edge exists — selector identity is the only bridge).
  selectorClass: Map<number, number[]>;
};
let dbState: DbState | null = null;

function buildSelectorClasses(db: DatabaseSync): Map<number, number[]> {
  const bySelector = new Map<string, number[]>();
  const rows = db
    .prepare("SELECT id, selector FROM symbols WHERE selector IS NOT NULL")
    .all() as Row[];
  for (const r of rows) {
    const arr = bySelector.get(r.selector as string);
    if (arr) arr.push(r.id as number);
    else bySelector.set(r.selector as string, [r.id as number]);
  }
  const classMap = new Map<number, number[]>();
  for (const members of bySelector.values()) {
    if (members.length < 2) continue;
    for (const id of members) classMap.set(id, members.filter((m) => m !== id));
  }
  return classMap;
}

type DbOpen =
  | { ok: true; db: DatabaseSync; gitHead: string | null; selectorClass: Map<number, number[]> }
  | { ok: false; error: string };

function openDb(): DbOpen {
  let st: ReturnType<typeof statSync>;
  try {
    st = statSync(DB_PATH);
  } catch {
    return {
      ok: false,
      error: `graph.db not found at ${DB_PATH} — run \`npm run regen\` in tools/sensory`,
    };
  }
  if (!dbState || dbState.mtimeMs !== st.mtimeMs) {
    if (dbState) {
      try {
        dbState.db.close();
      } catch {
        /* ignore */
      }
    }
    const db = new DatabaseSync(DB_PATH, { readOnly: true });
    let gitHead: string | null = null;
    try {
      const r = db.prepare("SELECT value FROM meta WHERE key='git_head'").get() as Row | undefined;
      gitHead = r ? (r.value as string) : null;
    } catch {
      /* meta table absent → treated as unknown head */
    }
    dbState = { db, mtimeMs: st.mtimeMs, gitHead, selectorClass: buildSelectorClasses(db) };
  }
  return { ok: true, db: dbState.db, gitHead: dbState.gitHead, selectorClass: dbState.selectorClass };
}

// ── stale check: `git rev-parse HEAD`, cached 5s ──────────────────────────
let gitCache: { head: string | null; at: number } = { head: null, at: 0 };
function currentHead(): string | null {
  const now = Date.now();
  if (now - gitCache.at < 5000) return gitCache.head;
  let head: string | null = null;
  try {
    head = execFileSync("git", ["rev-parse", "HEAD"], { cwd: REPO_ROOT, encoding: "utf8" }).trim();
  } catch {
    head = null;
  }
  gitCache = { head, at: now };
  return head;
}

// ── envelope + result plumbing ────────────────────────────────────────────
function envelope(gitHead: string | null, result: unknown, extra?: Record<string, unknown>): Row {
  const cur = currentHead();
  const stale = gitHead != null && cur != null && gitHead !== cur;
  return { stale, git_head: gitHead, result, ...(extra || {}) };
}
function content(obj: unknown) {
  return { content: [{ type: "text" as const, text: JSON.stringify(obj) }] };
}
function dbErrorContent(msg: string) {
  return content({ stale: false, git_head: null, error: msg });
}
function clampLimit(n: number): number {
  if (!Number.isFinite(n) || n <= 0) return 1;
  return Math.min(Math.floor(n), HARD_CAP);
}

// ── name resolution (shared by all symbol-taking tools) ───────────────────
const SYM_COLS =
  "s.id, s.qualified, s.kind, s.name, s.parent_id, s.start_line, s.end_line, s.signature, s.selector, s.visibility, s.mutability, s.natspec, f.path AS file, f.kind AS file_kind";

// Try exact `qualified`, then `Contract.name` (qualified stripped of its
// signature) match, then bare `name`. Returns candidate rows (deduped by id).
function resolveCandidates(db: DatabaseSync, name: string): Row[] {
  const dedup = (rows: Row[]): Row[] => {
    const m = new Map<number, Row>();
    for (const r of rows) m.set(r.id as number, r);
    return [...m.values()];
  };
  // 1. exact qualified (handles full `Cdp.foo(uint256)` form)
  let rows = db
    .prepare(`SELECT ${SYM_COLS} FROM symbols s JOIN files f ON f.id = s.file_id WHERE s.qualified = ?`)
    .all(name) as Row[];
  if (rows.length) return dedup(rows);
  // 2. `Contract.name` form: qualified with its "(args)" signature stripped.
  //    substr up to the first '(' , or the whole qualified when there is none.
  rows = db
    .prepare(
      `SELECT ${SYM_COLS} FROM symbols s JOIN files f ON f.id = s.file_id
       WHERE (CASE WHEN instr(s.qualified,'(') > 0
                   THEN substr(s.qualified, 1, instr(s.qualified,'(') - 1)
                   ELSE s.qualified END) = ?`
    )
    .all(name) as Row[];
  if (rows.length) return dedup(rows);
  // 3. bare name
  rows = db
    .prepare(`SELECT ${SYM_COLS} FROM symbols s JOIN files f ON f.id = s.file_id WHERE s.name = ?`)
    .all(name) as Row[];
  return dedup(rows);
}

// Collapse candidates to a single symbol, preferring non-lib when a bare name
// resolves to one src/script symbol that also shows up in lib/ — that counts
// as unique. Then, among non-lib ties, prefer implementations over pure
// interface-member declarations: `accrueAndReadDebt` matching both
// Cdp.accrueAndReadDebt (contract) and ILiquidationPositionView.accrueAndReadDebt
// (interface decl) resolves to the implementation — the declaration's callers
// still surface through selector-class (dynamic-dispatch) expansion, so
// nothing is silently lost. Only a genuine >1 clash after both preference
// tiers is ambiguous.
function pickUnique(
  db: DatabaseSync,
  cands: Row[]
): { kind: "none" } | { kind: "one"; sym: Row } | { kind: "ambiguous"; cands: Row[] } {
  if (cands.length === 0) return { kind: "none" };
  if (cands.length === 1) return { kind: "one", sym: cands[0] };
  const nonLib = cands.filter((c) => c.file_kind !== "lib");
  let pool = nonLib.length ? nonLib : cands;
  if (pool.length === 1) return { kind: "one", sym: pool[0] };
  // implementation-over-declaration tier: drop candidates whose enclosing
  // parent symbol is an interface, when at least one non-interface remains
  const parentKind = db.prepare("SELECT kind FROM symbols WHERE id = ?");
  const nonDecl = pool.filter((c) => {
    if (c.kind === "interface") return false;
    const pid = c.parent_id ?? null;
    if (pid == null) return true;
    const p = parentKind.get(pid) as Row | undefined;
    return !p || p.kind !== "interface";
  });
  if (nonDecl.length) pool = nonDecl;
  if (pool.length === 1) return { kind: "one", sym: pool[0] };
  return { kind: "ambiguous", cands: pool.slice(0, 10) };
}
function ambiguousResult(cands: Row[]) {
  return {
    ambiguous: cands.map((c) => ({
      qualified: c.qualified,
      kind: c.kind,
      file: c.file,
      start_line: c.start_line,
    })),
  };
}

// ── server + tools ────────────────────────────────────────────────────────
const server = new McpServer({ name: "membrane-code-graph", version: "1.0.0" });

// 1. get_symbol — search; returns all matches (a plural lookup, not resolved
//    to one symbol; ambiguity is expressed by simply listing the matches).
server.registerTool(
  "get_symbol",
  {
    description:
      "Look up symbols by bare name, Contract.name, or full qualified signature. Returns matching definitions with location, signature, selector, visibility, mutability and natspec.",
    inputSchema: { name: z.string(), limit: z.number().int().optional() },
  },
  async (args) => {
    const db = openDb();
    if (!db.ok) return dbErrorContent(db.error);
    const lim = clampLimit(args.limit ?? 10);
    const cands = resolveCandidates(db.db, args.name);
    const matches = cands.slice(0, lim).map((c) => ({
      qualified: c.qualified,
      kind: c.kind,
      file: c.file,
      start_line: c.start_line,
      end_line: c.end_line,
      signature: c.signature,
      selector: c.selector,
      visibility: c.visibility,
      mutability: c.mutability,
      natspec: c.natspec,
    }));
    return content(
      envelope(db.gitHead, { matches }, { truncated: cands.length > lim, total: cands.length })
    );
  }
);

// row shape shared by get_callers/get_callees
const EDGE_ROW_SQL = (joinCol: string, matchCol: string) =>
  `SELECT s.qualified, f.path AS file, e.site_line, e.resolved, e.kind
   FROM edges e JOIN symbols s ON s.id = ${joinCol} JOIN files f ON f.id = s.file_id
   WHERE ${matchCol} = ? AND e.kind IN ('calls','uses_modifier')
   ORDER BY e.resolved DESC, s.qualified, e.site_line`;

// 2. get_callers — incoming calls|uses_modifier edges into the symbol, PLUS
//    dynamic-dispatch callers: incoming calls to every OTHER member of the
//    target's selector class (structural interface implementations have no
//    overrides edge; the shared 4-byte selector is the link). Static rows get
//    via:"static"; selector-class rows get via:"dynamic" and resolved:0.
server.registerTool(
  "get_callers",
  {
    description:
      "Symbols that call (or apply, for modifiers) the target — incoming call-graph edges. Callers that reach the target only through a same-selector declaration (dynamic dispatch across a structural interface) are included with via:\"dynamic\".",
    inputSchema: {
      name: z.string(),
      limit: z.number().int().optional(),
      offset: z.number().int().optional(),
    },
  },
  async (args) => {
    const db = openDb();
    if (!db.ok) return dbErrorContent(db.error);
    const picked = pickUnique(db.db, resolveCandidates(db.db, args.name));
    if (picked.kind === "none") return content(envelope(db.gitHead, { not_found: args.name }));
    if (picked.kind === "ambiguous")
      return content(envelope(db.gitHead, ambiguousResult(picked.cands)));
    const id = picked.sym.id as number;
    const lim = clampLimit(args.limit ?? 25);
    const off = Math.max(0, Math.floor(args.offset ?? 0));

    const staticRows = (db.db.prepare(EDGE_ROW_SQL("e.src", "e.dst")).all(id) as Row[]).map(
      (r) => ({ ...r, via: "static" })
    );
    const classStmt = db.db.prepare(
      `SELECT s.qualified, f.path AS file, e.site_line
       FROM edges e JOIN symbols s ON s.id = e.src JOIN files f ON f.id = s.file_id
       WHERE e.dst = ? AND e.kind = 'calls'
       ORDER BY s.qualified, e.site_line`
    );
    const dynamicRows: Row[] = [];
    for (const member of db.selectorClass.get(id) ?? []) {
      for (const r of classStmt.all(member) as Row[]) {
        dynamicRows.push({
          qualified: r.qualified,
          file: r.file,
          site_line: r.site_line,
          resolved: 0,
          kind: "calls",
          via: "dynamic",
        });
      }
    }
    const all = [...staticRows, ...dynamicRows];
    const rows = all.slice(off, off + lim);
    return content(
      envelope(db.gitHead, rows, { truncated: off + rows.length < all.length, total: all.length })
    );
  }
);

// 3. get_callees — outgoing calls|uses_modifier edges from the symbol.
server.registerTool(
  "get_callees",
  {
    description: "Symbols the target calls (or modifiers it applies) — outgoing call-graph edges.",
    inputSchema: {
      name: z.string(),
      limit: z.number().int().optional(),
      offset: z.number().int().optional(),
    },
  },
  async (args) => {
    const db = openDb();
    if (!db.ok) return dbErrorContent(db.error);
    const picked = pickUnique(db.db, resolveCandidates(db.db, args.name));
    if (picked.kind === "none") return content(envelope(db.gitHead, { not_found: args.name }));
    if (picked.kind === "ambiguous")
      return content(envelope(db.gitHead, ambiguousResult(picked.cands)));
    const lim = clampLimit(args.limit ?? 25);
    const off = Math.max(0, Math.floor(args.offset ?? 0));
    const all = db.db.prepare(EDGE_ROW_SQL("e.dst", "e.src")).all(picked.sym.id as number) as Row[];
    const rows = all.slice(off, off + lim);
    return content(
      envelope(db.gitHead, rows, { truncated: off + rows.length < all.length, total: all.length })
    );
  }
);

// 4. blast_radius — BFS over incoming calls|uses_modifier with selector-class
//    expansion (dynamic-dispatch honesty), plus depth-1 readers of storage
//    vars the symbol writes. Two phases:
//      Phase A (static): BFS over resolved=1 incoming calls|uses_modifier
//        edges only — this set is `confirmed`.
//      Phase B (full): same BFS but ALSO traversing resolved=0 edges and, for
//        every expanded node X, incoming `calls` edges to every OTHER member
//        of X's selector class. Each such edge is a dynamic hop and counts in
//        unresolved_sites. Nodes reached only in phase B are via:"dynamic" —
//        the taint is inherent to the traversal: everything discovered
//        downstream of a dynamic hop is absent from the static set, so "once
//        dynamic, always dynamic" falls out. A node reachable BOTH ways is
//        honestly static (phase A membership decides `via`).
//    Class members themselves are never enqueued as dependents (interface
//    declarations aren't dependents; their callers are).
server.registerTool(
  "blast_radius",
  {
    description:
      "Transitive incoming call/modifier dependents of a symbol (BFS to max_depth) plus direct readers of storage it writes, ranked by hotspot. Dependents reachable only through dynamic dispatch (same-selector declarations, resolved=0 edges) are reported with via:\"dynamic\" and counted in `dynamic`, never folded into `confirmed`. unresolved_sites counts the dynamic edges themselves.",
    inputSchema: { name: z.string(), max_depth: z.number().int().optional() },
  },
  async (args) => {
    const db = openDb();
    if (!db.ok) return dbErrorContent(db.error);
    const picked = pickUnique(db.db, resolveCandidates(db.db, args.name));
    if (picked.kind === "none") return content(envelope(db.gitHead, { not_found: args.name }));
    if (picked.kind === "ambiguous")
      return content(envelope(db.gitHead, ambiguousResult(picked.cands)));
    const targetId = picked.sym.id as number;
    const maxDepth = Math.max(1, Math.floor(args.max_depth ?? 10));

    const incoming = db.db.prepare(
      "SELECT src, resolved FROM edges WHERE dst = ? AND kind IN ('calls','uses_modifier')"
    );
    const incomingCalls = db.db.prepare(
      "SELECT src FROM edges WHERE dst = ? AND kind = 'calls'"
    );

    // Phase A — static BFS (resolved=1 edges only)
    const staticDepth = new Map<number, number>();
    staticDepth.set(targetId, 0);
    {
      let frontier = [targetId];
      let d = 0;
      while (frontier.length && d < maxDepth) {
        d++;
        const next: number[] = [];
        for (const node of frontier) {
          for (const e of incoming.all(node) as Row[]) {
            if (e.resolved === 0) continue;
            const src = e.src as number;
            if (!staticDepth.has(src)) {
              staticDepth.set(src, d);
              next.push(src);
            }
          }
        }
        frontier = next;
      }
    }

    // Phase B — full BFS (resolved=0 edges + selector-class expansion)
    const fullDepth = new Map<number, number>();
    fullDepth.set(targetId, 0);
    let unresolved = 0;
    {
      let frontier = [targetId];
      let d = 0;
      while (frontier.length && d < maxDepth) {
        d++;
        const next: number[] = [];
        const discover = (src: number) => {
          if (!fullDepth.has(src)) {
            fullDepth.set(src, d);
            next.push(src);
          }
        };
        for (const node of frontier) {
          for (const e of incoming.all(node) as Row[]) {
            if (e.resolved === 0) unresolved++;
            discover(e.src as number);
          }
          // dynamic hops: callers of every other member of node's selector
          // class (the members themselves are NOT enqueued)
          for (const member of db.selectorClass.get(node) ?? []) {
            for (const e of incomingCalls.all(member) as Row[]) {
              unresolved++;
              discover(e.src as number);
            }
          }
        }
        frontier = next;
      }
    }

    // depth-1 readers of storage vars the target writes (static by nature)
    const writes = db.db
      .prepare("SELECT DISTINCT dst FROM edges WHERE src = ? AND kind = 'writes'")
      .all(targetId) as Row[];
    const readStmt = db.db.prepare("SELECT DISTINCT src FROM edges WHERE dst = ? AND kind = 'reads'");
    for (const w of writes) {
      for (const r of readStmt.all(w.dst as number) as Row[]) {
        const rid = r.src as number;
        if (!staticDepth.has(rid)) staticDepth.set(rid, 1);
        if (!fullDepth.has(rid)) fullDepth.set(rid, 1);
      }
    }
    staticDepth.delete(targetId);
    fullDepth.delete(targetId);

    const info = db.db.prepare(
      `SELECT s.qualified, f.path AS file, COALESCE(sal.hotspot, 0) AS hotspot
       FROM symbols s JOIN files f ON f.id = s.file_id
       LEFT JOIN salience sal ON sal.symbol_id = s.id WHERE s.id = ?`
    );
    const deps: Row[] = [];
    let confirmed = 0;
    let dynamic = 0;
    for (const [id, depth] of fullDepth) {
      const r = info.get(id) as Row | undefined;
      if (!r) continue;
      const isStatic = staticDepth.has(id);
      if (isStatic) confirmed++;
      else dynamic++;
      deps.push({
        qualified: r.qualified,
        file: r.file,
        depth: isStatic ? staticDepth.get(id) : depth,
        hotspot: r.hotspot,
        via: isStatic ? "static" : "dynamic",
      });
    }
    deps.sort((a, b) => (b.hotspot as number) - (a.hotspot as number) || (a.depth as number) - (b.depth as number));
    const capped = deps.slice(0, 50);
    return content(
      envelope(
        db.gitHead,
        { confirmed, dynamic, unresolved_sites: unresolved, dependents: capped },
        { truncated: deps.length > 50, total: deps.length }
      )
    );
  }
);

// 5. storage_touchers — readers/writers of a storage variable.
server.registerTool(
  "storage_touchers",
  {
    description:
      "For a storage variable, the symbols that read it and the symbols that write it (same row shape as get_callers).",
    inputSchema: { name: z.string() },
  },
  async (args) => {
    const db = openDb();
    if (!db.ok) return dbErrorContent(db.error);
    const picked = pickUnique(db.db, resolveCandidates(db.db, args.name));
    if (picked.kind === "none") return content(envelope(db.gitHead, { not_found: args.name }));
    if (picked.kind === "ambiguous")
      return content(envelope(db.gitHead, ambiguousResult(picked.cands)));
    const id = picked.sym.id as number;
    const touchers = (edgeKind: string): Row[] =>
      db.db
        .prepare(
          `SELECT s.qualified, f.path AS file, e.site_line, e.resolved, e.kind
           FROM edges e JOIN symbols s ON s.id = e.src JOIN files f ON f.id = s.file_id
           WHERE e.dst = ? AND e.kind = ?
           ORDER BY s.qualified, e.site_line LIMIT ?`
        )
        .all(id, edgeKind, HARD_CAP) as Row[];
    return content(envelope(db.gitHead, { readers: touchers("reads"), writers: touchers("writes") }));
  }
);

// 6. hotspots — top symbols by salience hotspot (churn * complexity).
server.registerTool(
  "hotspots",
  {
    description: "Top code hotspots ranked by salience (churn_90d * complexity), with blast_radius.",
    inputSchema: { n: z.number().int().optional() },
  },
  async (args) => {
    const db = openDb();
    if (!db.ok) return dbErrorContent(db.error);
    const n = clampLimit(args.n ?? 15);
    const rows = db.db
      .prepare(
        `SELECT s.qualified, f.path AS path, sal.hotspot, sal.churn_90d, sal.complexity, sal.blast_radius
         FROM salience sal JOIN symbols s ON s.id = sal.symbol_id JOIN files f ON f.id = s.file_id
         ORDER BY sal.hotspot DESC, sal.blast_radius DESC LIMIT ?`
      )
      .all(n) as Row[];
    return content(envelope(db.gitHead, rows, { total: rows.length }));
  }
);

// 7. repo_map — markdown, contracts grouped and ordered by summed pagerank,
//    symbols ranked by pagerank, truncated to ~token_budget*4 chars.
server.registerTool(
  "repo_map",
  {
    description:
      "A markdown map of the codebase: src/script contracts ordered by summed pagerank, each listing its symbols (signatures) by pagerank desc, truncated to roughly token_budget tokens.",
    inputSchema: { token_budget: z.number().int().optional() },
  },
  async (args) => {
    const db = openDb();
    if (!db.ok) return dbErrorContent(db.error);
    const budget = Math.max(200, Math.floor(args.token_budget ?? 2000));
    const cap = budget * 4; // ~4 chars/token

    const contracts = db.db
      .prepare(
        `SELECT s.id, s.name, f.path FROM symbols s JOIN files f ON f.id = s.file_id
         WHERE s.kind IN ('contract','interface','library') AND f.kind IN ('src','script')`
      )
      .all() as Row[];
    const memStmt = db.db.prepare(
      `SELECT s.signature, s.qualified, COALESCE(sal.pagerank, 0) AS pr
       FROM symbols s LEFT JOIN salience sal ON sal.symbol_id = s.id
       WHERE s.parent_id = ? ORDER BY pr DESC, s.qualified`
    );
    const groups = contracts.map((c) => {
      const members = memStmt.all(c.id as number) as Row[];
      const sum = members.reduce((a, m) => a + (m.pr as number), 0);
      return { c, members, sum };
    });
    groups.sort((a, b) => b.sum - a.sum);

    const totalSymbols = groups.reduce((a, g) => a + g.members.length, 0);
    let out = "";
    let printed = 0;
    let truncated = false;
    outer: for (const g of groups) {
      const header = `## ${g.c.name}  (${g.c.path})\n`;
      if (out.length + header.length > cap) {
        truncated = true;
        break;
      }
      out += header;
      for (const m of g.members) {
        const line = `- ${m.signature || m.qualified}\n`;
        if (out.length + line.length > cap) {
          truncated = true;
          break outer;
        }
        out += line;
        printed++;
      }
    }
    if (truncated) out += `… +${totalSymbols - printed} more symbols\n`;
    return content(envelope(db.gitHead, out, { truncated, total: totalSymbols }));
  }
);

// ── boot ───────────────────────────────────────────────────────────────────
const transport = new StdioServerTransport();
await server.connect(transport);
