# Sensory Phase 1 — Build Contract

Fixed interfaces for the three builders (extractor, graph, MCP server). Do not
deviate from names, paths, or shapes here; if something is impossible, stop and
report rather than improvising a different shape.

## Environment (verified)

- Node v23.5.0 — use built-in `node:sqlite` (`DatabaseSync`). NO better-sqlite3.
- TypeScript executed directly via `node --experimental-strip-types` — use
  **erasable syntax only**: no `enum`, no namespaces, no parameter properties.
  ESM (`"type": "module"`), `.ts` extensions in relative imports.
- solc binary: `/Users/EBmic/Library/Application Support/svm/0.8.28/solc-0.8.28`
  (path contains a space — always quote). Verified: standard-JSON with
  `outputSelection: {"*": {"": ["ast"]}}` runs parse+analysis only (has
  `referencedDeclaration`), skips codegen (immune to via-IR stack-too-deep).
- Repo root: `/Users/EBmic/membrane-solidity`. Sources: `contracts/` (91 files)
  + `script/`. Remappings: `forge remappings` (run it; do not hardcode).
- ONE standard-JSON compilation of all sources ⇒ AST `id`s are unique across
  the whole run. All cross-references use these solc ids.

## Layout & ownership

```
tools/sensory/
  CONTRACT.md            (this file)
  package.json           (scaffolded — deps already installed)
  extract/extract.ts     ← Agent A: solc driver + AST walk → build/graph.jsonl
  graph/load.ts          ← Agent B: JSONL → graph.db (DDL below)
  graph/salience.ts      ← Agent B: churn/complexity/blast/pagerank → salience
  regen.ts               ← Agent B: orchestrates extract→load→salience, prints timing
  mcp/server.ts          ← Agent C: stdio MCP server over graph.db
  build/graph.jsonl      (gitignored, extractor output)
  graph.db               (gitignored)
```

Agents touch ONLY their own files. Shared helpers get duplicated, not imported
across ownership lines.

## Interchange: `build/graph.jsonl`

One JSON object per line. Three record types.

```jsonc
{"t":"meta","git_head":"<rev-parse HEAD>","dirty":false,"generated_at":"<iso>","solc":"0.8.28"}

{"t":"file","path":"contracts/Cdp.sol","lang":"solidity","kind":"src","loc":4591}
// kind: src (contracts/) | script (script/) | lib (lib/ pulled in via imports)

{"t":"symbol","ast_id":12345,"file":"contracts/Cdp.sol","kind":"function",
 "name":"_creditPriceForController",
 "qualified":"Cdp._creditPriceForController(uint256)",
 "parent_ast_id":9001,              // enclosing contract's ast_id, null for top-level
 "selector":"0xabcdef12",           // functionSelector/eventSelector when solc provides; else null
 "signature":"function _creditPriceForController(uint256 controllerId) internal view returns (uint256)",
 "visibility":"internal","mutability":"view",
 "natspec":"first 400 chars of docstring or null",
 "start_line":4506,"end_line":4560,
 "branches":7}                      // count of IfStatement|Conditional|ForStatement|WhileStatement|DoWhileStatement|&&|`||` in body; 0 for non-functions
// symbol kind: contract|interface|library|function|modifier|event|error|storage_var|struct|enum|constant

{"t":"edge","src_ast_id":12345,"dst_ast_id":777,"kind":"calls","resolved":1,"site_line":3702}
// edge kind: calls|inherits|imports|reads|writes|emits|uses_modifier|overrides
// resolved: 1 if dst is a definition with a body/implementation;
//           0 if dst is an interface/abstract/virtual-without-body declaration
//           (record the edge to the declaration — never guess an implementation)
```

Edge extraction policy (A):
- `calls`: FunctionCall / modifier-style calls where the callee expression's
  `referencedDeclaration` resolves to FunctionDefinition. Internal + external.
- `reads`/`writes`: Identifier/MemberAccess whose `referencedDeclaration` is a
  VariableDeclaration with `stateVariable:true`. `writes` when it is the LHS of
  Assignment, operand of ++/--/delete, or base of `.push`/`.pop`; else `reads`.
- `emits`: EmitStatement → EventDefinition.
- `inherits`: ContractDefinition.baseContracts (contract→contract).
- `overrides`: FunctionDefinition.baseFunctions.
- `uses_modifier`: FunctionDefinition.modifiers → ModifierDefinition.
- `imports`: ImportDirective, file-level — src/dst are the SourceUnit ast_ids;
  loader maps SourceUnits to files.
- Edges into lib/ symbols are kept (lib symbols are records too).

## SQLite DDL (B creates; C reads — exactly this)

```sql
CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
-- keys: schema_version='1', git_head, dirty, generated_at, solc

CREATE TABLE files(
  id INTEGER PRIMARY KEY, path TEXT UNIQUE NOT NULL,
  lang TEXT NOT NULL, kind TEXT NOT NULL, loc INT NOT NULL);

CREATE TABLE symbols(
  id INTEGER PRIMARY KEY,          -- = solc ast_id, verbatim
  file_id INT NOT NULL REFERENCES files(id),
  kind TEXT NOT NULL, name TEXT NOT NULL, qualified TEXT NOT NULL,
  parent_id INT REFERENCES symbols(id),
  selector TEXT, signature TEXT, visibility TEXT, mutability TEXT,
  natspec TEXT, start_line INT, end_line INT, branches INT NOT NULL DEFAULT 0);
-- qualified is NOT unique-constrained (overload edge cases); C dedups in queries.

CREATE TABLE edges(
  src INT NOT NULL, dst INT NOT NULL, kind TEXT NOT NULL,
  resolved INT NOT NULL DEFAULT 1, site_line INT,
  PRIMARY KEY(src, dst, kind, site_line)) WITHOUT ROWID;
-- src/dst reference symbols.id but WITHOUT enforced FK (imports use SourceUnit
-- ids mapped to file-symbol stubs; B decides stub representation and documents
-- it in a comment in load.ts).

CREATE TABLE salience(
  symbol_id INT PRIMARY KEY REFERENCES symbols(id),
  churn_90d INT NOT NULL DEFAULT 0,      -- commits touching the file, last 90d
  complexity REAL NOT NULL DEFAULT 1,    -- 1 + branches
  hotspot REAL NOT NULL DEFAULT 0,       -- churn_90d * complexity
  blast_radius INT NOT NULL DEFAULT 0,   -- transitive INCOMING calls|uses_modifier
                                         -- dependents + direct readers of storage
                                         -- vars this symbol writes
  pagerank REAL NOT NULL DEFAULT 0,      -- over calls edges, damping 0.85, 30 iters
  computed_at TEXT);

CREATE INDEX idx_sym_name ON symbols(name);
CREATE INDEX idx_sym_kind ON symbols(kind);
CREATE INDEX idx_edge_src ON edges(src, kind);
CREATE INDEX idx_edge_dst ON edges(dst, kind);
```

DB path: `tools/sensory/graph.db`. B writes atomically: build into
`graph.db.tmp`, then rename over.

## MCP server (C) — server name `membrane-code-graph`, stdio

Use `@modelcontextprotocol/sdk` (installed). Every tool response is JSON with
this envelope:

```jsonc
{"stale": false,            // true when meta.git_head != current `git rev-parse HEAD`
 "git_head": "abc123",      // what the graph was built from
 "result": { ... },
 "truncated": false, "total": 12}   // when paginating
```

`stale` check: exec `git rev-parse HEAD` at most once per 5s (cache). A stale
graph answer must still be returned — flagged, never blocked.

Tools (input → result). All name params accept bare name (`_creditPriceForController`),
`Contract.name`, or full qualified; ambiguous matches return the candidate list
instead of picking one — after two preference tiers: non-lib over lib, then
implementations over pure interface-member declarations (safe: a declaration's
callers still surface via the selector-class dynamic expansion).

1. `get_symbol {name, limit=10}` → matches: `[{qualified, kind, file, start_line,
   end_line, signature, selector, visibility, mutability, natspec}]`
2. `get_callers {name, limit=25, offset=0}` → `[{qualified, file, site_line, resolved, kind}]`
3. `get_callees {name, limit=25, offset=0}` → same shape
4. `blast_radius {name, max_depth=10}` → `{confirmed: n, dynamic: m, unresolved_sites: k,
   dependents: [{qualified, file, depth, hotspot, via: "static"|"dynamic"}]
   /* hotspot desc, cap 50 */}`
   BFS over incoming calls|uses_modifier; plus depth-1 readers of storage vars
   the symbol writes.
   **Selector-class expansion (dynamic dispatch honesty):** this codebase
   implements interfaces structurally (e.g. Cdp satisfies
   ILiquidationPositionView without inheriting it), so `overrides` edges cannot
   link them. When expanding a visited node X whose `selector` is non-null,
   ALSO expand over incoming calls to every other symbol sharing X's selector
   (the ABI-level dispatch class). Dependents reached through such a hop — or
   through any resolved=0 edge — carry `via:"dynamic"` and taint everything
   downstream of them; they count in `dynamic`, never in `confirmed`.
   `unresolved_sites` counts the dynamic/resolved=0 edges themselves.
   Never fold dynamic into confirmed; never drop it silently either.
5. `storage_touchers {name}` → `{readers: [...], writers: [...]}` same row shape as callers
6. `hotspots {n=15}` → `[{qualified|path, hotspot, churn_90d, complexity, blast_radius}]`
7. `repo_map {token_budget=2000}` → markdown string: contracts grouped, symbols
   ranked by pagerank, signatures only, truncated to ~budget*4 chars, ends with
   `… +N more symbols` when cut.

No tool ever returns file contents. Paginate everything; hard cap 200 rows.

## Commands (final wiring, done by integrator — not the agents)

- `npm run regen` (in tools/sensory) = `node --experimental-strip-types regen.ts`
- `.mcp.json` at repo root registers the server. Post-commit hook installed by
  integrator.

## Acceptance (integrator runs)

Regen < 60s on this repo; `blast_radius("_creditPriceForController")` matches an
independently produced manual trace; stale flag flips when HEAD moves.
