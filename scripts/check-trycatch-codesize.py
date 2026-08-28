#!/usr/bin/env python3
"""try/catch non-contract-guard gate  ("the try/catch does not catch it" class).

WHY THIS EXISTS
---------------
A high-level external call in Solidity — `IFoo(addr).bar()` — does NOT compile
to a bare CALL. solc emits an `extcodesize(addr)` check FIRST, and reverts if
the target has no code. That check executes in the CALLER'S frame, BEFORE the
call is dispatched, so a surrounding `try { } catch { }` does not contain it:
the catch clause only ever sees a revert that came back FROM the callee.

The consequence is a silent semantic inversion. Code written and reviewed as

    // optional; failures tolerated
    try IAuction(auctionContract).start(...) { } catch { }

actually means "revert the entire transaction if `auctionContract` is an EOA,
a not-yet-wired placeholder, or a test double that is a plain address". The
comment says optional. The bytecode says mandatory.

WHY `!= address(0)` IS NOT A FIX
--------------------------------
The reflexive guard is `if (addr != address(0)) { try ... }`. It does not help.
`address(0)` has no code, but so does EVERY EOA and every address that has not
been deployed to yet. The zero check only excludes ONE of the infinitely many
code-less addresses; the extcodesize revert fires on all the rest. A zero-guard
is therefore reported by this gate as `zero-guard-only`, NOT as safe — and it
is reported loudly, because it is the shape most likely to be mistaken for a
fix during review.

The only guards that actually work:
  * `if (addr.code.length == 0) { ...bail... }` before the try  — the house
    convention already used at CuratorRegistry.sol:_isRedemptionExposed,
    CuratorVault.sol:_venueAssets/_venueMaxWithdraw/_supplyToVenue, and the
    three lens files, where it is commented "LOAD-BEARING".
  * a low-level `.call` / `.staticcall` / `.delegatecall`, which returns
    `(true, "")` against a code-less address instead of reverting.
  * a self-call on `this`, where the callee is provably this contract.

FOUND IN PRODUCTION
-------------------
contracts/Cdp.sol STEP 7 (the blacklist-auction auto-start). A test wired
`auctionContract` to a non-contract; the try/catch failed to contain the
extcodesize revert and the ENTIRE liquidation reverted. Fixed in place with
`auctionContract.code.length != 0`. This gate turns that one fix into a
mechanically enforced rule so the next one cannot be written.

WHAT IT CHECKS
--------------
Every `try <target>.<method>(...)` site under contracts/ is classified:

  SAFE      a `<target>.code.length` read appears earlier in the same function;
            or the target is `this`; or the call is low-level; or the try wraps
            a `new` expression (creation cannot hit extcodesize on the target).
  REPORTED  anything else. Sub-classified `zero-guard-only` when the function
            contains a `!= address(0)` / `== address(0)` test on the same target
            and nothing stronger, since that is the actively misleading case.

A reported site is fatal unless it carries a waiver in
scripts/trycatch-codesize.json. That `waivers` block IS the defect register:
green on merge, red on anything new. Deleting a waiver is how a defect closes.
A waiver that no longer matches any site is ALSO fatal — a stale entry is how
a register rots into decoration.

USAGE
-----
    python3 scripts/check-trycatch-codesize.py

    --json       machine-readable report
    --advisory   also print the SAFE inventory and the waived register in full
    --self-test  run the embedded fixture (one vulnerable + one guarded
                 snippet) and assert the detector flags exactly one. This is
                 what stops the gate from rotting green if the parser breaks.

Exit codes: 0 = clean, 1 = unwaived site / stale waiver / self-test failure,
2 = tooling error. No compiled artifacts needed — source only, runs in ~1s.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CONTRACTS = REPO / "contracts"
MAP_PATH = REPO / "scripts" / "trycatch-codesize.json"

# How far back, in lines, a `code.length` read still counts as guarding a try
# site. The search is additionally clamped to the enclosing function, so this
# only matters inside very long functions. Generous on purpose: a false SAFE is
# worse than a false report only if the window is so wide it spans unrelated
# control flow, and 120 lines is already past any function worth having.
GUARD_WINDOW_LINES = 120

# ---------------------------------------------------------------------------
# Solidity source handling  (same shape as check-selector-conformance.py)
# ---------------------------------------------------------------------------


def strip_comments_and_strings(src: str) -> str:
    """Blank out comments and string literals, preserving byte offsets and lines."""
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif c == "/" and i + 1 < n and src[i + 1] == "*":
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("".join(ch if ch == "\n" else " " for ch in src[i:j]))
            i = j
        elif c in "\"'":
            quote, j = c, i + 1
            while j < n and src[j] != quote:
                if src[j] == "\\":
                    j += 1
                j += 1
            j = min(j + 1, n)
            out.append("".join(ch if ch == "\n" else " " for ch in src[i:j]))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def line_of(src: str, idx: int) -> int:
    return src.count("\n", 0, idx) + 1


# ---------------------------------------------------------------------------
# Enclosing-function resolution
# ---------------------------------------------------------------------------

FUNC_DECL = re.compile(
    r"\b(?:function\s+([A-Za-z_$][A-Za-z0-9_$]*)|(constructor)|(receive)\s*\(|(fallback)\s*\()"
)


def function_spans(src: str):
    """[(body_start_offset, name)] for every function-like declaration, in order.

    body_start is the offset of the `{` that opens the body (or the decl offset
    for an abstract/interface declaration ending in `;`, which never contains a
    try anyway).
    """
    spans = []
    for m in FUNC_DECL.finditer(src):
        name = m.group(1) or m.group(2) or m.group(3) or m.group(4)
        brace = src.find("{", m.end())
        semi = src.find(";", m.end())
        if brace < 0:
            continue
        if 0 <= semi < brace:
            continue  # declaration only, no body
        spans.append((brace, name))
    return spans


def enclosing_function(spans, idx: int):
    """(body_start, name) of the innermost preceding function-like decl."""
    best = (0, "<file-scope>")
    for brace, name in spans:
        if brace <= idx:
            best = (brace, name)
        else:
            break
    return best


# ---------------------------------------------------------------------------
# try-site extraction
# ---------------------------------------------------------------------------

TRY_KW = re.compile(r"\btry\b")
IDENT_TAIL = re.compile(r"[A-Za-z0-9_$]")


def _skip_ws(src: str, i: int) -> int:
    while i < len(src) and src[i] in " \t\r\n":
        i += 1
    return i


def _match_group(src: str, i: int) -> int:
    """`i` points at an opening bracket; return offset just past its match."""
    pairs = {"(": ")", "[": "]", "{": "}"}
    close = pairs[src[i]]
    depth, j = 0, i
    while j < len(src):
        if src[j] in pairs:
            depth += 1
        elif src[j] in ")]}":
            depth -= 1
            if depth == 0:
                return j + 1
        j += 1
    return len(src)


def try_expression_extent(src: str, start: int) -> int | None:
    """Given the offset just past the `try` keyword, return the offset one past
    the end of the try's call expression (i.e. past its closing `)`).

    Handles `IFoo(a).m{value: v}(x)` — the call-options brace must not be
    mistaken for the body brace — and stops at `returns` / the body `{`.
    """
    i = _skip_ws(src, start)
    n = len(src)
    last_close = None
    while i < n:
        c = src[i]
        if c in "([":
            j = _match_group(src, i)
            if c == "(":
                last_close = j
            i = j
            continue
        if c == "{":
            # call-options brace only if the matching `}` is followed by `(`
            j = _match_group(src, i)
            k = _skip_ws(src, j)
            if k < n and src[k] == "(":
                i = j
                continue
            return last_close  # body brace: expression already ended
        if src.startswith("returns", i) and not IDENT_TAIL.match(src[i - 1] or " "):
            return last_close
        if c == ";":
            return last_close
        i += 1
    return last_close


def split_call(expr: str):
    """`IFoo(a).m(x)` -> ('IFoo(a)', 'm').  Returns (None, None) if not a member call."""
    # Locate the argument list: the LAST top-level `(...)` group.
    depth = 0
    arg_open = None
    for i, c in enumerate(expr):
        if c in "([{":
            if depth == 0 and c == "(":
                arg_open = i
            depth += 1
        elif c in ")]}":
            depth -= 1
    if arg_open is None:
        return None, None
    head = expr[:arg_open]
    # strip a trailing call-options brace: `.m{value: v}`
    head = re.sub(r"\{[^{}]*\}\s*$", "", head).rstrip()
    # last top-level `.`
    depth, dot = 0, -1
    for i, c in enumerate(head):
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == "." and depth == 0:
            dot = i
    if dot < 0:
        return None, None
    return head[:dot].strip(), head[dot + 1 :].strip()


CAST = re.compile(r"^\s*([A-Za-z_$][A-Za-z0-9_$]*)\s*\((.*)\)\s*$", re.S)


def has_top_level_comma(s: str) -> bool:
    depth = 0
    for c in s:
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == "," and depth == 0:
            return True
    return False


def unwrap_target(target: str) -> str:
    """`IFoo(address(v))` -> `v`.  `payable(x)` -> `x`.  `venues[i]` -> `venues[i]`."""
    cur = target.strip()
    for _ in range(6):
        m = CAST.match(cur)
        if not m:
            break
        inner = m.group(2).strip()
        if not inner or has_top_level_comma(inner):
            break
        # `IFoo(a)` / `address(a)` / `payable(a)` are all single-arg casts here.
        cur = inner
    return cur.strip()


LOW_LEVEL = {"call", "staticcall", "delegatecall"}

# `IFoo cv = IFoo(vault);` / `address v = venues[i];` — a local that aliases
# another expression, so a guard on either one guards both.
ALIAS = re.compile(
    r"\b([A-Za-z_$][A-Za-z0-9_$]*)\s+(?:memory\s+|storage\s+|calldata\s+)?"
    r"([A-Za-z_$][A-Za-z0-9_$]*)\s*=\s*([^;=][^;]*);"
)


def collect_try_sites(files):
    """[(relpath, line, func, raw_expr, target, base, method)] over `files`."""
    sites = []
    for path, rel in files:
        src = strip_comments_and_strings(path.read_text(encoding="utf-8"))
        spans = function_spans(src)
        for m in TRY_KW.finditer(src):
            end = try_expression_extent(src, m.end())
            if end is None:
                continue
            expr = src[m.end() : end].strip()
            if re.match(r"^new\b", expr):
                sites.append((rel, line_of(src, m.start()), enclosing_function(spans, m.start())[1],
                              expr, "", "", "new", src, m.start()))
                continue
            target, method = split_call(expr)
            if target is None:
                continue
            base = unwrap_target(target)
            body_start, fname = enclosing_function(spans, m.start())
            sites.append((rel, line_of(src, m.start()), fname, expr, target, base, method,
                          src, m.start()))
    return sites


# ---------------------------------------------------------------------------
# Classification
# ---------------------------------------------------------------------------

CODE_LEN = re.compile(r"\.\s*code\s*\.\s*length")


def _norm(s: str) -> str:
    return re.sub(r"\s+", "", s)


def expr_before(text: str, idx: int) -> str:
    """Walk backwards from `idx` and return the primary expression ending there.

    Consumes identifiers, `.` member access, and balanced `(...)` / `[...]`
    groups, so `address(v).code.length`, `cfg.venue.code.length` and
    `venues[i].code.length` all yield the right operand. A regex cannot do this
    correctly — a lazy character class happily swallows `if (` and then the
    operand no longer matches the try target.
    """
    def ws(j):
        while j > 0 and text[j - 1] in " \t\r\n":
            j -= 1
        return j

    def ident(j):
        while j > 0 and (IDENT_TAIL.match(text[j - 1]) or text[j - 1] == "$"):
            j -= 1
        return j

    def open_of(j):  # j-1 is `)` or `]`; return index of its opener
        depth, k = 0, j - 1
        while k >= 0:
            if text[k] in ")]":
                depth += 1
            elif text[k] in "([":
                depth -= 1
                if depth == 0:
                    return k
            k -= 1
        return -1

    j = end = ws(idx)
    while True:
        j = ws(j)
        if j > 0 and text[j - 1] in ")]":
            k = open_of(j)
            if k < 0:
                break
            j = ws(k)
            j = ident(j)  # cast name / array name, if any
        elif j > 0 and (IDENT_TAIL.match(text[j - 1]) or text[j - 1] == "$"):
            j = ident(j)
        else:
            break
        k = ws(j)
        if k > 0 and text[k - 1] == ".":
            j = k - 1
            continue
        break
    return text[j:end].strip()


def guard_region(src: str, body_start: int, try_start: int) -> str:
    """Text from the enclosing function's `{` (clamped to GUARD_WINDOW_LINES)
    up to the try statement."""
    lo = max(body_start, try_start)
    lo = body_start
    region = src[lo:try_start]
    lines = region.split("\n")
    if len(lines) > GUARD_WINDOW_LINES:
        region = "\n".join(lines[-GUARD_WINDOW_LINES:])
    return region


def classify(site):
    rel, line, func, expr, target, base, method, src, off = site
    if method == "new":
        return "safe", "new-expression", ""
    if method in LOW_LEVEL:
        return "safe", "low-level-call", ""
    nb = _norm(base)
    if nb in ("this", "address(this)"):
        return "safe", "self-call", ""

    body_start, _ = enclosing_function(function_spans(src), off)
    region = guard_region(src, body_start, off)

    # The guard is frequently written on the raw `address` and the try then goes
    # through an interface-typed local:
    #     if (vault.code.length == 0) return v;
    #     ICuratorVaultViews cv = ICuratorVaultViews(vault);
    #     try cv.totalAssets() ...
    # `cv` and `vault` are the same address, so follow local aliases (two hops)
    # before deciding the site is unguarded. Without this the gate would report
    # the very files that document the convention — FrontendLens, RuleVaultLens,
    # VaultLens — and a gate that flags its own exemplars gets switched off.
    equivalents = {nb}
    for _ in range(2):
        for name in list(equivalents):
            if not re.fullmatch(r"[A-Za-z_$][A-Za-z0-9_$]*", name):
                continue
            for am in ALIAS.finditer(region):
                if am.group(2) != name:
                    continue
                equivalents.add(_norm(unwrap_target(am.group(3))))

    for m in CODE_LEN.finditer(region):
        raw = expr_before(region, m.start())
        if _norm(raw) in equivalents or _norm(unwrap_target(raw)) in equivalents:
            return "safe", "code-length-guarded", ""

    # zero-guard-only: a `== address(0)` / `!= address(0)` test on the same base.
    # Reported, never safe — see the module docstring. address(0) is one of the
    # infinitely many code-less addresses.
    flat = _norm(region)
    zero_forms = (nb + "!=address(0)", nb + "==address(0)",
                  "address(" + nb + ")!=address(0)", "address(" + nb + ")==address(0)",
                  "address(0)!=" + nb, "address(0)==" + nb)
    if nb and any(f in flat for f in zero_forms):
        return "report", "zero-guard-only", (
            "`!= address(0)` present but that covers ONE code-less address; "
            "every EOA and every undeployed address still reverts in this frame"
        )
    return "report", "unguarded", ""


# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------


def waiver_keys(rel: str, line: int, func: str):
    base = Path(rel).name
    return [f"{rel}:{func}", f"{base}:{func}", f"{rel}:{line}", f"{base}:{line}"]


def run(files, waivers):
    sites = collect_try_sites(files)
    safe, reported, waived = [], [], []
    used_waivers = set()
    for s in sites:
        rel, line, func, expr, target, base, method = s[:7]
        verdict, kind, note = classify(s)
        rec = {
            "file": rel, "line": line, "function": func, "target": base or target,
            "method": method, "kind": kind, "note": note,
            "snippet": re.sub(r"\s+", " ", expr)[:100],
        }
        if verdict == "safe":
            safe.append(rec)
            continue
        hit = next((k for k in waiver_keys(rel, line, func) if k in waivers), None)
        if hit:
            used_waivers.add(hit)
            rec["waiver_key"] = hit
            rec["reason"] = waivers[hit]
            waived.append(rec)
        else:
            reported.append(rec)
    stale = sorted(set(waivers) - used_waivers)
    return sites, safe, reported, waived, stale


# ---------------------------------------------------------------------------
# Self-test fixture — the gate must not be able to rot green
# ---------------------------------------------------------------------------

FIXTURE_VULNERABLE = """
// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
interface IAuction { function start(uint256 id) external; }
contract Vulnerable {
    address public auctionContract;
    function autoStart(uint256 id) external {
        // The zero-guard is the trap: it excludes address(0) and nothing else.
        if (auctionContract != address(0)) {
            try IAuction(auctionContract).start(id) {} catch {}
        }
    }
}
"""

FIXTURE_GUARDED = """
// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
interface IAuction { function start(uint256 id) external; }
contract Guarded {
    address public auctionContract;
    function autoStart(uint256 id) external {
        if (auctionContract.code.length == 0) return; // house convention
        try IAuction(auctionContract).start(id) {} catch {}
    }
    function selfCall(uint256 id) external {
        try this.autoStart(id) {} catch {}
    }
}
"""


def self_test() -> int:
    ok = True
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        (d / "Vulnerable.sol").write_text(FIXTURE_VULNERABLE, encoding="utf-8")
        (d / "Guarded.sol").write_text(FIXTURE_GUARDED, encoding="utf-8")
        files = [(d / "Vulnerable.sol", "Vulnerable.sol"), (d / "Guarded.sol", "Guarded.sol")]
        sites, safe, reported, waived, stale = run(files, {})

    print("=" * 78)
    print("SELF-TEST — embedded fixture")
    print("=" * 78)
    print(f"  try sites parsed : {len(sites)}   (expected 3)")
    print(f"  reported         : {len(reported)} (expected 1)")
    print(f"  safe             : {len(safe)}    (expected 2)")
    for r in reported:
        print(f"    ! {r['file']}:{r['line']} {r['function']}  [{r['kind']}]  {r['snippet']}")
    for r in safe:
        print(f"    . {r['file']}:{r['line']} {r['function']}  [{r['kind']}]  {r['snippet']}")

    if len(sites) != 3:
        print("  FAIL: parser did not find all three try sites — extraction is broken.")
        ok = False
    if len(reported) != 1:
        print("  FAIL: expected exactly one reported site.")
        ok = False
    elif reported[0]["file"] != "Vulnerable.sol":
        print("  FAIL: the reported site is not the vulnerable fixture.")
        ok = False
    elif reported[0]["kind"] != "zero-guard-only":
        print(f"  FAIL: expected kind 'zero-guard-only', got '{reported[0]['kind']}'.")
        print("        `!= address(0)` MUST NOT be classified as a fix.")
        ok = False
    kinds = {r["kind"] for r in safe}
    if kinds != {"code-length-guarded", "self-call"}:
        print(f"  FAIL: safe kinds were {sorted(kinds)}, expected code-length-guarded + self-call.")
        ok = False

    print()
    print("RESULT: " + ("PASS — detector still discriminates." if ok else "FAIL — GATE IS ROTTEN."))
    return 0 if ok else 1


# ---------------------------------------------------------------------------


def main() -> int:
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    ap.add_argument("--json", action="store_true", help="machine-readable output")
    ap.add_argument("--advisory", action="store_true",
                    help="also print the SAFE inventory and the full waived register")
    ap.add_argument("--self-test", action="store_true",
                    help="run the embedded fixture; non-zero if the detector stops discriminating")
    args = ap.parse_args()

    if args.self_test:
        return self_test()

    if not CONTRACTS.is_dir():
        print("[trycatch-codesize] contracts/ not found.", file=sys.stderr)
        return 2
    try:
        conf = json.loads(MAP_PATH.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        print(f"[trycatch-codesize] cannot read {MAP_PATH}: {exc}", file=sys.stderr)
        return 2
    waivers = {k: v for k, v in conf.get("waivers", {}).items() if not k.startswith("_")}

    files = [(p, str(p.relative_to(REPO))) for p in sorted(CONTRACTS.rglob("*.sol"))]
    sites, safe, reported, waived, stale = run(files, waivers)

    by_kind = {}
    for r in safe:
        by_kind[r["kind"]] = by_kind.get(r["kind"], 0) + 1
    report = {
        "try_sites": len(sites),
        "safe": len(safe),
        "safe_by_kind": by_kind,
        "waived": waived,
        "reported": reported,
        "stale_waivers": stale,
    }
    if args.json:
        print(json.dumps(report, indent=2))
        return 1 if (reported or stale) else 0

    print("=" * 78)
    print("TRY/CATCH NON-CONTRACT-GUARD GATE")
    print("=" * 78)
    print("  A high-level call emits extcodesize(target) BEFORE the call. That check")
    print("  reverts in THIS frame, so the surrounding try/catch never sees it.")
    print("  `!= address(0)` does not fix it. `target.code.length` does.")
    print()
    print(f"  try sites scanned              : {len(sites)}")
    print(f"  safe                          : {len(safe)}")
    for k, v in sorted(by_kind.items()):
        print(f"      {k:<26}: {v}")
    print(f"  accepted-red baseline (waived): {len(waived)}")
    print(f"  UNWAIVED                      : {len(reported)}")
    print()

    if waived:
        zero = [w for w in waived if w["kind"] == "zero-guard-only"]
        print("-" * 78)
        print(f"BASELINE — {len(waived)} unguarded try site(s), waived"
              + (f"  ({len(zero)} of them zero-guard-only)" if zero else ""))
        print("-" * 78)
        print("  Recorded in scripts/trycatch-codesize.json under `waivers`. These do")
        print("  NOT fail the build; anything NEW does. Delete a waiver to close its")
        print("  defect — add the `.code.length` guard and the entry becomes stale,")
        print("  which this gate also fails on.")
        if args.advisory:
            for w in waived:
                flag = "  <-- ZERO-GUARD ONLY" if w["kind"] == "zero-guard-only" else ""
                print(f"\n  - {w['file']}:{w['line']}  {w['function']}()  "
                      f"target `{w['target']}`.{w['method']}(){flag}")
                print(f"      waiver key : {w['waiver_key']}")
                print(f"      {w['reason']}")
        else:
            seen = {}
            for w in waived:
                seen.setdefault(w["waiver_key"], []).append(w["line"])
            for key, lines in sorted(seen.items()):
                print(f"    {key}  (lines {', '.join(str(x) for x in lines)})")
            print("\n  Re-run with --advisory for each waiver's provenance and consequence.")
        print()

    if reported:
        print("-" * 78)
        print(f"FAIL — {len(reported)} try site(s) with no non-contract guard")
        print("-" * 78)
        for r in reported:
            print(f"\n  ! {r['file']}:{r['line']}  {r['function']}()")
            print(f"      try   : {r['snippet']}")
            print(f"      target: `{r['target']}`  [{r['kind']}]")
            if r["note"]:
                print(f"      NOTE  : {r['note']}")
            print(f"      fix   : `if ({r['target']}.code.length == 0) {{ ...bail... }}` "
                  "before the try,")
            print("              or waive it in scripts/trycatch-codesize.json with the")
            print("              address's provenance and the real consequence.")
        print()

    if stale:
        print("-" * 78)
        print(f"FAIL — {len(stale)} stale waiver(s): no matching try site")
        print("-" * 78)
        print("  Either the site was fixed (delete the waiver — that is how a defect")
        print("  closes) or it moved/renamed (re-key it). A register that keeps dead")
        print("  entries stops being a register.")
        for k in stale:
            print(f"    ? {k}")
        print()

    if args.advisory and safe:
        print("-" * 78)
        print(f"ADVISORY — {len(safe)} try site(s) already safe")
        print("-" * 78)
        for r in safe:
            print(f"    {r['file']}:{r['line']:<5} {r['kind']:<20} {r['function']}()  "
                  f"`{r['target']}`.{r['method']}()")
        print()

    if reported or stale:
        print("=" * 78)
        print("RESULT: FAIL")
        print("=" * 78)
        return 1
    print("=" * 78)
    print("RESULT: PASS — every try site is guarded or on the recorded baseline.")
    print("=" * 78)
    return 0


if __name__ == "__main__":
    sys.exit(main())
