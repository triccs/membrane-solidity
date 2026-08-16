// Sensory Phase 1 — Agent A: solc-driven AST extractor.
// Produces tools/sensory/build/graph.jsonl per tools/sensory/CONTRACT.md.
//
// One standard-JSON compilation of every root under contracts/ + script/.
// We inline ONLY the root file contents; solc loads imported libs from disk
// via --base-path/--include-path. outputSelection {"*":{"":["ast"]}} runs
// parse+analysis only (has referencedDeclaration, immune to via-IR codegen).
//
// Interchange note (flagged to integrator/Agent B): each `file` record carries
// an extra additive field `ast_id` = the SourceUnit's solc id. `import` edges
// reference SourceUnit ast_ids (per the contract), and this field is the only
// SourceUnit-id -> file mapping available to the loader. Fixed fields are
// unchanged; this is purely additive.

import { spawnSync } from "node:child_process";
import { readFileSync, mkdirSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
import path from "node:path";

const ROOT = "/Users/EBmic/membrane-solidity";
const SOLC =
  "/Users/EBmic/Library/Application Support/svm/0.8.28/solc-0.8.28";
const OUT = path.join(ROOT, "tools/sensory/build/graph.jsonl");

type Any = any;

// ---------------------------------------------------------------------------
// source collection
// ---------------------------------------------------------------------------
function listSol(dir: string): string[] {
  const res = spawnSync("find", [dir, "-name", "*.sol", "-type", "f"], {
    cwd: ROOT,
    encoding: "utf8",
  });
  return res.stdout
    .split("\n")
    .map((s) => s.trim())
    .filter(Boolean);
}

function git(args: string[]): string {
  const r = spawnSync("git", args, { cwd: ROOT, encoding: "utf8" });
  return (r.stdout || "").trim();
}

function forgeRemappings(): string[] {
  const r = spawnSync("forge", ["remappings"], { cwd: ROOT, encoding: "utf8" });
  return (r.stdout || "")
    .split("\n")
    .map((s) => s.trim())
    .filter(Boolean);
}

// ---------------------------------------------------------------------------
// line mapping: byte-offset -> 1-based line, per file
// ---------------------------------------------------------------------------
function newlineIndex(buf: Buffer): number[] {
  const nl: number[] = [];
  for (let i = 0; i < buf.length; i++) if (buf[i] === 0x0a) nl.push(i);
  return nl;
}
function lineAt(nl: number[], offset: number): number {
  // number of newlines strictly before offset, + 1
  let lo = 0;
  let hi = nl.length;
  while (lo < hi) {
    const mid = (lo + hi) >> 1;
    if (nl[mid] < offset) lo = mid + 1;
    else hi = mid;
  }
  return lo + 1;
}
function locCount(buf: Buffer): number {
  // total lines = newline count + (trailing content without newline ? 1 : 0)
  let n = 0;
  for (let i = 0; i < buf.length; i++) if (buf[i] === 0x0a) n++;
  if (buf.length > 0 && buf[buf.length - 1] !== 0x0a) n++;
  return n;
}
function parseSrc(src: string): { start: number; len: number; file: number } {
  const [a, b, c] = src.split(":");
  return { start: +a, len: +b, file: +c };
}

// ---------------------------------------------------------------------------
// small AST helpers
// ---------------------------------------------------------------------------
function walkNodes(node: Any, cb: (n: Any) => void): void {
  if (!node || typeof node !== "object") return;
  if (typeof node.nodeType === "string") cb(node);
  for (const k in node) {
    const v = node[k];
    if (Array.isArray(v)) {
      for (const e of v) if (e && typeof e === "object") walkNodes(e, cb);
    } else if (v && typeof v === "object" && typeof v.nodeType === "string") {
      walkNodes(v, cb);
    }
  }
}

function natspecOf(n: Any): string | null {
  const d = n.documentation;
  if (!d) return null;
  const text = typeof d === "string" ? d : d.text;
  if (!text) return null;
  return String(text).slice(0, 400);
}

function cleanType(ts: string): string {
  if (!ts) return "";
  let s = ts;
  s = s.replace(/\bstruct\s+/g, "").replace(/\bcontract\s+/g, "");
  s = s.replace(/\benum\s+/g, "");
  s = s
    .replace(/ storage ref/g, "")
    .replace(/ storage pointer/g, "")
    .replace(/ memory/g, "")
    .replace(/ calldata/g, "");
  return s.trim();
}
function paramStr(p: Any): string {
  const t = cleanType(p.typeDescriptions ? p.typeDescriptions.typeString : "");
  return p.name ? `${t} ${p.name}` : t;
}
function fnDisplayName(fn: Any): string {
  if (fn.kind === "constructor") return "constructor";
  if (fn.kind === "fallback") return "fallback";
  if (fn.kind === "receive") return "receive";
  return fn.name;
}
function fnSignature(fn: Any): string {
  const ins = (fn.parameters?.parameters || []).map(paramStr).join(", ");
  const outs = (fn.returnParameters?.parameters || []).map(paramStr).join(", ");
  const kw =
    fn.kind === "function"
      ? "function"
      : fn.kind === "constructor"
        ? "constructor"
        : fn.kind === "fallback"
          ? "fallback"
          : fn.kind === "receive"
            ? "receive"
            : "function";
  let s = kw + (fn.kind === "function" ? " " + fn.name : "") + `(${ins})`;
  if (fn.visibility && fn.kind === "function") s += " " + fn.visibility;
  if (fn.stateMutability && fn.stateMutability !== "nonpayable")
    s += " " + fn.stateMutability;
  if (outs) s += ` returns (${outs})`;
  return s;
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------
function run(): void {
  const t0 = Date.now();

  const roots = [...listSol("contracts"), ...listSol("script")];
  const remappings = forgeRemappings();

  const sources: Record<string, { content: string }> = {};
  for (const rel of roots) {
    sources[rel] = { content: readFileSync(path.join(ROOT, rel), "utf8") };
  }

  const input = {
    language: "Solidity",
    sources,
    settings: { remappings, outputSelection: { "*": { "": ["ast"] } } },
  };

  const res = spawnSync(
    SOLC,
    ["--standard-json", "--base-path", ROOT, "--include-path", "lib"],
    {
      input: JSON.stringify(input),
      maxBuffer: 500 * 1024 * 1024,
      encoding: "utf8",
    },
  );
  if (res.error) {
    console.error("solc spawn error:", res.error);
    process.exit(1);
  }
  let out: Any;
  try {
    out = JSON.parse(res.stdout);
  } catch (e) {
    console.error("solc did not return JSON. stderr:\n", res.stderr);
    process.exit(1);
  }
  const errs = (out.errors || []).filter((e: Any) => e.severity === "error");
  if (errs.length) {
    console.error(`solc reported ${errs.length} error(s):`);
    for (const e of errs.slice(0, 40))
      console.error(e.formattedMessage || e.message);
    process.exit(1);
  }

  const srcs: Record<string, Any> = out.sources || {};

  // per-file buffers + newline indices for line mapping.
  const fileBuf: Record<string, Buffer> = {};
  const fileNl: Record<string, number[]> = {};
  for (const rel of Object.keys(srcs)) {
    const buf = readFileSync(path.join(ROOT, rel));
    fileBuf[rel] = buf;
    fileNl[rel] = newlineIndex(buf);
  }

  // -------- pass 1a: global id -> node index --------
  const nodeById = new Map<number, Any>();
  for (const rel of Object.keys(srcs)) {
    walkNodes(srcs[rel].ast, (n) => {
      if (typeof n.id === "number") nodeById.set(n.id, n);
    });
  }

  const isStateVar = (id: number | null | undefined): boolean => {
    if (id == null) return false;
    const d = nodeById.get(id);
    return !!(d && d.nodeType === "VariableDeclaration" && d.stateVariable);
  };

  // baseVarRef: descend an lvalue expression to the reference node whose
  // referencedDeclaration is a state variable (through IndexAccess bases and
  // MemberAccess of a struct field). Returns the reference node or null.
  function baseVarRef(node: Any): Any {
    let cur = node;
    while (cur && typeof cur === "object") {
      const nt = cur.nodeType;
      if (nt === "Identifier" || nt === "MemberAccess") {
        if (isStateVar(cur.referencedDeclaration)) return cur;
        if (nt === "MemberAccess") {
          cur = cur.expression;
          continue;
        }
        return null;
      }
      if (nt === "IndexAccess" || nt === "IndexRangeAccess") {
        cur = cur.baseExpression;
        continue;
      }
      return null;
    }
    return null;
  }

  // -------- pass 1b: write-target reference node ids --------
  const writeRefIds = new Set<number>();
  function markWrite(lvalue: Any): void {
    if (!lvalue) return;
    if (lvalue.nodeType === "TupleExpression") {
      for (const c of lvalue.components || []) if (c) markWrite(c);
      return;
    }
    const ref = baseVarRef(lvalue);
    if (ref && typeof ref.id === "number") writeRefIds.add(ref.id);
  }
  for (const rel of Object.keys(srcs)) {
    walkNodes(srcs[rel].ast, (n) => {
      if (n.nodeType === "Assignment") markWrite(n.leftHandSide);
      else if (
        n.nodeType === "UnaryOperation" &&
        (n.operator === "++" || n.operator === "--" || n.operator === "delete")
      )
        markWrite(n.subExpression);
      else if (
        n.nodeType === "MemberAccess" &&
        (n.memberName === "push" || n.memberName === "pop")
      )
        markWrite(n.expression);
    });
  }

  // -------- resolution helper for call/override targets --------
  function resolvedForFn(fnNode: Any): number {
    if (!fnNode) return 0;
    if (fnNode.implemented === false) return 0;
    const scope = nodeById.get(fnNode.scope);
    if (scope && scope.nodeType === "ContractDefinition") {
      if (scope.contractKind === "interface") return 0;
      if (scope.abstract && !fnNode.body) return 0;
    }
    return 1;
  }

  // -------- output accumulators --------
  const fileRecs: Any[] = [];
  const symRecs: Any[] = [];
  const edgeRecs: Any[] = [];

  function classifyFileKind(rel: string): string {
    if (rel.startsWith("script/")) return "script";
    if (rel.startsWith("contracts/")) return "src";
    return "lib";
  }

  // file records (+ SourceUnit ast_id for import-edge mapping)
  for (const rel of Object.keys(srcs)) {
    const ast = srcs[rel].ast;
    fileRecs.push({
      t: "file",
      path: rel,
      lang: "solidity",
      kind: classifyFileKind(rel),
      loc: locCount(fileBuf[rel]),
      ast_id: ast.id,
    });
  }

  // -------- pass 2: symbols + edges via contextual walk --------
  function emitBranches(body: Any): number {
    let n = 0;
    if (!body) return 0;
    walkNodes(body, (x) => {
      const nt = x.nodeType;
      if (
        nt === "IfStatement" ||
        nt === "Conditional" ||
        nt === "ForStatement" ||
        nt === "WhileStatement" ||
        nt === "DoWhileStatement"
      )
        n++;
      else if (
        nt === "BinaryOperation" &&
        (x.operator === "&&" || x.operator === "||")
      )
        n++;
    });
    return n;
  }

  // ctx: { rel, nl, contractNode, owner }
  function line(rel: string, src: string): number {
    return lineAt(fileNl[rel], parseSrc(src).start);
  }

  function emitSymbol(n: Any, rel: string, contractNode: Any): void {
    const nt = n.nodeType;
    const parentId = contractNode ? contractNode.id : null;
    const sp = parseSrc(n.src);
    const start_line = lineAt(fileNl[rel], sp.start);
    const end_line = lineAt(fileNl[rel], sp.start + Math.max(0, sp.len - 1));
    let kind = "";
    let name = "";
    let qualified = "";
    let selector: string | null = null;
    let signature: string | null = null;
    let visibility: string | null = null;
    let mutability: string | null = null;
    let branches = 0;

    const cName = contractNode ? contractNode.name : path.basename(rel);

    if (nt === "ContractDefinition") {
      kind =
        n.contractKind === "interface"
          ? "interface"
          : n.contractKind === "library"
            ? "library"
            : "contract";
      name = n.name;
      qualified = n.name;
      signature =
        (n.abstract ? "abstract " : "") + `${n.contractKind} ${n.name}`;
    } else if (nt === "FunctionDefinition") {
      kind = "function";
      name = fnDisplayName(n);
      const argTypes = (n.parameters?.parameters || [])
        .map((p: Any) =>
          p.typeDescriptions ? p.typeDescriptions.typeString : "",
        )
        .map((s: string) => cleanType(s))
        .join(",");
      qualified = contractNode
        ? `${cName}.${name}(${argTypes})`
        : `${path.basename(rel)}.${name}(${argTypes})`;
      selector = n.functionSelector ? "0x" + n.functionSelector : null;
      signature = fnSignature(n);
      visibility = n.visibility || null;
      mutability = n.stateMutability || null;
      branches = emitBranches(n.body);
    } else if (nt === "ModifierDefinition") {
      kind = "modifier";
      name = n.name;
      qualified = contractNode ? `${cName}.${name}` : name;
      const ins = (n.parameters?.parameters || []).map(paramStr).join(", ");
      signature = `modifier ${name}(${ins})`;
      visibility = n.visibility || null;
    } else if (nt === "EventDefinition") {
      kind = "event";
      name = n.name;
      qualified = contractNode ? `${cName}.${name}` : name;
      const ins = (n.parameters?.parameters || []).map(paramStr).join(", ");
      signature = `event ${name}(${ins})`;
      selector = n.eventSelector ? "0x" + n.eventSelector : null;
    } else if (nt === "ErrorDefinition") {
      kind = "error";
      name = n.name;
      qualified = contractNode ? `${cName}.${name}` : name;
      const ins = (n.parameters?.parameters || []).map(paramStr).join(", ");
      signature = `error ${name}(${ins})`;
      selector = n.errorSelector ? "0x" + n.errorSelector : null;
    } else if (nt === "StructDefinition") {
      kind = "struct";
      name = n.name;
      qualified = contractNode ? `${cName}.${name}` : name;
      signature = `struct ${name}`;
    } else if (nt === "EnumDefinition") {
      kind = "enum";
      name = n.name;
      qualified = contractNode ? `${cName}.${name}` : name;
      signature = `enum ${name}`;
    } else if (nt === "VariableDeclaration" && n.stateVariable) {
      kind = n.constant ? "constant" : "storage_var";
      name = n.name;
      qualified = contractNode ? `${cName}.${name}` : name;
      selector = n.functionSelector ? "0x" + n.functionSelector : null;
      visibility = n.visibility || null;
      mutability = n.mutability || null;
      const t = cleanType(
        n.typeDescriptions ? n.typeDescriptions.typeString : "",
      );
      const q = n.constant ? " constant" : n.mutability === "immutable" ? " immutable" : "";
      signature = `${t} ${n.visibility}${q} ${n.name}`.replace(/\s+/g, " ").trim();
    } else {
      return;
    }

    symRecs.push({
      t: "symbol",
      ast_id: n.id,
      file: rel,
      kind,
      name,
      qualified,
      parent_ast_id: parentId,
      selector,
      signature,
      visibility,
      mutability,
      natspec: natspecOf(n),
      start_line,
      end_line,
      branches,
    });
  }

  function pushEdge(
    src: number,
    dst: number,
    kind: string,
    resolved: number,
    site_line: number,
  ): void {
    if (src == null || dst == null) return;
    edgeRecs.push({
      t: "edge",
      src_ast_id: src,
      dst_ast_id: dst,
      kind,
      resolved,
      site_line,
    });
  }

  // recursive contextual walk
  function walk(node: Any, rel: string, contractNode: Any, owner: number | null): void {
    if (!node || typeof node !== "object" || typeof node.nodeType !== "string")
      return;
    const nt = node.nodeType;
    let nextContract = contractNode;
    let nextOwner = owner;

    // ----- symbol emission + context updates -----
    if (nt === "ContractDefinition") {
      emitSymbol(node, rel, null);
      nextContract = node;
      nextOwner = node.id;
      // inherits edges
      for (const bc of node.baseContracts || []) {
        const ref = bc.baseName?.referencedDeclaration;
        if (ref != null && nodeById.has(ref))
          pushEdge(node.id, ref, "inherits", 1, line(rel, bc.src));
      }
    } else if (nt === "FunctionDefinition") {
      emitSymbol(node, rel, contractNode);
      nextOwner = node.id;
      // overrides edges (baseFunctions -> base declarations)
      for (const bf of node.baseFunctions || []) {
        const b = nodeById.get(bf);
        pushEdge(node.id, bf, "overrides", resolvedForFn(b), line(rel, node.src));
      }
      // uses_modifier edges
      for (const m of node.modifiers || []) {
        const ref = m.modifierName?.referencedDeclaration;
        const d = ref != null ? nodeById.get(ref) : null;
        if (d && d.nodeType === "ModifierDefinition")
          pushEdge(
            node.id,
            ref,
            "uses_modifier",
            d.body ? 1 : 0,
            line(rel, m.src),
          );
      }
    } else if (nt === "ModifierDefinition") {
      emitSymbol(node, rel, contractNode);
      nextOwner = node.id;
    } else if (
      nt === "EventDefinition" ||
      nt === "ErrorDefinition" ||
      nt === "StructDefinition" ||
      nt === "EnumDefinition"
    ) {
      emitSymbol(node, rel, contractNode);
    } else if (nt === "VariableDeclaration" && node.stateVariable) {
      emitSymbol(node, rel, contractNode);
      // initializer expressions of a state var attribute to the var itself
      if (owner == null || owner === (contractNode ? contractNode.id : null))
        nextOwner = node.id;
    } else if (nt === "ImportDirective") {
      // file-level: src = importing SourceUnit id (owner at top is the unit id)
      const dst = node.sourceUnit;
      if (dst != null)
        pushEdge(node.scope, dst, "imports", 1, line(rel, node.src));
    }

    // ----- expression-level edges -----
    if (nt === "FunctionCall") {
      const callee = node.expression;
      const ref = callee ? callee.referencedDeclaration : null;
      if (ref != null) {
        const d = nodeById.get(ref);
        if (d && d.nodeType === "FunctionDefinition") {
          pushEdge(
            nextOwner as number,
            ref,
            "calls",
            resolvedForFn(d),
            line(rel, node.src),
          );
        }
        // public var getter calls resolve to a VariableDeclaration; those are
        // captured as `reads` by the generic reference handler below.
      }
    } else if (nt === "EmitStatement") {
      const ec = node.eventCall;
      const ref = ec && ec.expression ? ec.expression.referencedDeclaration : null;
      const d = ref != null ? nodeById.get(ref) : null;
      if (d && d.nodeType === "EventDefinition")
        pushEdge(nextOwner as number, ref, "emits", 1, line(rel, node.src));
    }

    // ----- reads / writes on state variables -----
    if (nt === "Identifier" || nt === "MemberAccess") {
      const ref = node.referencedDeclaration;
      if (isStateVar(ref)) {
        const kind = writeRefIds.has(node.id) ? "writes" : "reads";
        pushEdge(nextOwner as number, ref, kind, 1, line(rel, node.src));
      }
    }

    // ----- recurse -----
    for (const k in node) {
      const v = node[k];
      if (Array.isArray(v)) {
        for (const e of v)
          if (e && typeof e === "object" && typeof e.nodeType === "string")
            walk(e, rel, nextContract, nextOwner);
      } else if (v && typeof v === "object" && typeof v.nodeType === "string") {
        walk(v, rel, nextContract, nextOwner);
      }
    }
  }

  for (const rel of Object.keys(srcs)) {
    const ast = srcs[rel].ast;
    // top-level owner is the SourceUnit id (for free-function/file-level edges)
    walk(ast, rel, null, ast.id);
  }

  // -------- write JSONL: meta, files, symbols, edges --------
  const dirty = git(["status", "--porcelain"]).length > 0;
  const meta = {
    t: "meta",
    git_head: git(["rev-parse", "HEAD"]),
    dirty,
    generated_at: new Date().toISOString(),
    solc: "0.8.28",
  };

  mkdirSync(path.dirname(OUT), { recursive: true });
  const lines: string[] = [];
  lines.push(JSON.stringify(meta));
  for (const r of fileRecs) lines.push(JSON.stringify(r));
  for (const r of symRecs) lines.push(JSON.stringify(r));
  for (const r of edgeRecs) lines.push(JSON.stringify(r));
  writeFileSync(OUT, lines.join("\n") + "\n");

  const resolved0 = edgeRecs.filter((e) => e.resolved === 0).length;
  const ms = Date.now() - t0;
  console.error(
    `[extract] ${ms}ms  files=${fileRecs.length} symbols=${symRecs.length} edges=${edgeRecs.length} resolved0=${resolved0} -> ${OUT}`,
  );
}

if (
  process.argv[1] &&
  import.meta.url === pathToFileURL(process.argv[1]).href
) {
  run();
}

export { run };
