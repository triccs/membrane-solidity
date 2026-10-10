"""Write-only state scan: a PROTOTYPE class detector for the H6 shape.

The H6 shape: a storage variable or struct field is WRITTEN by state-changing
code but never READ by state-changing code. Two live instances on origin/master
motivated it (docs/research/2026-10-10-CDT-ENTRY-CIRCULATION-EXIT-VALUES.md §11):

  * LiqQueue `liqPremium`        — a bidder sets it; payout never reads it (H6).
  * Transmuter `pendingPairedRevenue` — USDC fees accumulate; nothing spends them.

A value that only views and events read cannot change who gets paid. That is
either dead code or a hole.

This is a regex heuristic, not a compiler pass. It strips comments and strings,
tracks function bodies by brace depth, and classifies each occurrence of a name
as a write, a non-view read, an event-only read, or a view read. Known limits:

  * names shared by several structs/contracts are merged (a read of `amount`
    anywhere clears every `amount`), so it UNDER-reports;
  * reads through a getter of another contract are not traced (cross-contract
    consumers clear nothing), so it can OVER-report for `public` state that
    another organ reads via its getter;
  * assembly is ignored.

The production gate should use the solc AST (forge `ast = true`) instead.

Usage:  python3 -I docs/research/write_only_state_scan.py <contracts-dir> [--json]
"""
import json
import os
import re
import sys

SKIP_DIRS = ("test-harness", "interfaces", "mocks")
DECL_SKIP = ("function", "event", "error", "modifier", "struct", "enum", "using",
             "constructor", "receive", "fallback", "return", "emit", "if", "for",
             "while", "require", "revert", "else", "unchecked", "assembly", "delete")
TYPE_RE = r"(?:mapping\s*\(.*?\)|[A-Za-z_][\w.]*(?:\s*\[[^\]]*\])*)"
STATE_DECL = re.compile(
    r"^\s*" + TYPE_RE +
    r"\s+((?:public|private|internal|constant|immutable|override|transient)\s+)*([A-Za-z_]\w*)\s*(=[^;]*)?;\s*$")
FIELD_DECL = re.compile(r"^\s*" + TYPE_RE + r"\s+([A-Za-z_]\w*)\s*;\s*$")
WRITE_AFTER = re.compile(r"^(\s*(\[[^\]]*\]|\.[A-Za-z_]\w*))*\s*(=(?!=)|\+=|-=|\*=|/=|\|=|&=|\+\+|--|\.push\s*\(|\.pop\s*\()")


def strip(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    src = re.sub(r"//[^\n]*", "", src)
    src = re.sub(r'"(?:\\.|[^"\\])*"', '""', src)
    return src


def scan_file(path):
    """Return (decls, uses). decls: list of (name, kind, file, line).
    uses: list of (name_or_field, ctx, kind, file, line)."""
    src = strip(open(path, encoding="utf-8").read())
    lines = src.split("\n")
    decls, uses = [], []
    depth = 0
    container = []          # stack of (kind, depth_at_open)
    fn_stack = []           # stack of (is_view, depth_at_open)
    pending = ""            # header text waiting for its "{"
    for ln, line in enumerate(lines, 1):
        stripped = line.strip()
        # Declarations at contract level (depth == contract depth + 1) or in a struct.
        top = container[-1] if container else None
        if top and top[0] == "struct" and depth == top[1] + 1:
            m = FIELD_DECL.match(line)
            if m:
                decls.append((m.group(1), "field", path, ln))
        elif top and top[0] == "contract" and depth == top[1] + 1 and not fn_stack:
            first = stripped.split(" ", 1)[0] if stripped else ""
            if first not in DECL_SKIP:
                m = STATE_DECL.match(line)
                if m and not re.search(r"\b(constant|immutable)\b", line):
                    decls.append((m.group(2), "state", path, ln))
        # Uses inside function bodies.
        if fn_stack:
            in_view = fn_stack[-1][0]
            is_emit = bool(re.match(r"\s*emit\b", line))
            for m in re.finditer(r"(?<![\w$])(\.)?([A-Za-z_]\w*)", line):
                name = m.group(2)
                rest = line[m.end():]
                before = line[:m.start()]
                if WRITE_AFTER.match(rest) or re.search(r"(\bdelete\s+|\+\+|--)\s*$", before):
                    # A write inside a view/pure function can only touch memory.
                    kind = "viewwrite" if in_view else "write"
                elif is_emit:
                    kind = "emit"
                elif in_view:
                    kind = "view"
                else:
                    kind = "read"
                uses.append((name, kind, path, ln))
        # Track containers and functions by braces, header first.
        pending += " " + stripped
        for ch in line:
            if ch == "{":
                hdr = pending
                if re.search(r"\b(contract|library|abstract\s+contract)\s+\w+", hdr) and not fn_stack and \
                        not (container and container[-1][0] == "contract" and depth > container[-1][1]):
                    container.append(("contract", depth))
                elif re.search(r"\bstruct\s+\w+\s*$", hdr.split("{")[0]) or re.search(r"\bstruct\s+\w+\s*\{?$", hdr):
                    container.append(("struct", depth))
                elif re.search(r"\b(function|constructor|modifier|receive|fallback)\b", hdr) and not fn_stack:
                    # Only an EXTERNAL/PUBLIC view is a pure getter. An internal or
                    # private view helper is called by mutators, so its reads count.
                    view = bool(re.search(r"\b(view|pure)\b", hdr)) and \
                        bool(re.search(r"\b(external|public)\b", hdr))
                    fn_stack.append((view, depth))
                pending = ""
                depth += 1
            elif ch == "}":
                depth -= 1
                if fn_stack and fn_stack[-1][1] == depth:
                    fn_stack.pop()
                elif container and container[-1][1] == depth:
                    container.pop()
                pending = ""
            elif ch == ";":
                pending = ""
    return decls, uses


def main():
    root = sys.argv[1]
    want_json = "--json" in sys.argv
    decls, uses = [], []
    for dp, dns, fns in os.walk(root):
        if any(s in dp.split(os.sep) for s in SKIP_DIRS):
            continue
        for fn in fns:
            if fn.endswith(".sol"):
                d, u = scan_file(os.path.join(dp, fn))
                decls += d
                uses += u
    tally = {}
    for name, kind, path, ln in uses:
        t = tally.setdefault(name, {"write": 0, "read": 0, "emit": 0, "view": 0, "viewwrite": 0, "write_at": []})
        t[kind] += 1
        if kind == "write" and len(t["write_at"]) < 3:
            t["write_at"].append(f"{os.path.relpath(path, root)}:{ln}")
    seen, hits = set(), []
    for name, kind, path, ln in decls:
        if name in seen:
            continue
        seen.add(name)
        t = tally.get(name)
        if t and t["write"] > 0 and t["read"] == 0:
            hits.append({"name": name, "decl": f"{os.path.relpath(path, root)}:{ln}", "kind": kind,
                         "writes": t["write"], "view_reads": t["view"], "emit_reads": t["emit"],
                         "write_at": t["write_at"]})
    hits.sort(key=lambda h: (h["decl"], h["name"]))
    if want_json:
        print(json.dumps(hits, indent=1))
    else:
        for h in hits:
            print(f"{h['decl']:55s} {h['kind']:5s} {h['name']:34s} w={h['writes']} view={h['view_reads']} emit={h['emit_reads']}")
        print(f"\n{len(hits)} write-only candidates ({len(seen)} distinct declared names scanned)")


if __name__ == "__main__":
    main()
