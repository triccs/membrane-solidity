#!/usr/bin/env python3
"""Denom-key conformance gate — cross-organ collateral-vs-credit denom mismatch.

WHY THIS EXISTS
---------------
Every denom in this protocol is a bare `bytes32`. Two DISJOINT key spaces share
that one type:

  * COLLATERAL denoms  -- "WETH", "ATOM", ... Registered in the Collateral
    organ. These key `trancheStates[asset][junior]`, `assetTotalMbrn[asset]`,
    `assetAuction[asset]`, `epochRevenueAccumulation[asset]`.
  * CREDIT / funds denoms -- "CDT", "USDC". These name the TOKEN that moves,
    never a per-asset state key.

Solidity cannot tell them apart, and the callee does not revert on a wrong key
-- it reads an empty slot and returns zero. Callers wrap these cross-organ
absorbers in `try/catch` by design (so one sick organ cannot brick liquidation),
so a zero return is indistinguishable from "there was nothing to absorb". The
result is value that silently goes nowhere, with every test still green.

THE INSTANCE (LE-D-16, 2026-08-26)
----------------------------------
`LiquidationEngine._step7_claimUpdate` routed residual bad debt with
`creditDenom` -- `bytes32("CDT")` in both deploy scripts -- into
`ICdpBadDebtSink.recordPendingBadDebt`. Waterfall steps 2-7 (disco revenue
stop, disco auction, junior revenue stop, junior slash, senior revenue stop,
senior slash) each read a structurally-empty slot, absorbed exactly ZERO, and
the entire loss fell through to the step-8 haircut -- opened under a phantom
asset with no tranche depositors.

Coverage could not catch it: the lines DO execute. The suite could not catch
it either, because every bad-debt test called the absorption entrypoint
DIRECTLY with a hand-picked collateral denom, so the engine's denom choice was
never exercised (the entrypoint-tautology blindspot, sibling of the
mock-tautology blindspot behind scripts/check-selector-conformance.py).

WHAT IT CHECKS
--------------
For every call site of a registered denom-keyed sink, the argument in the
collateral-key position must not resolve to a credit/funds denom. Local
aliases are followed (`bytes32 cd = creditDenom == bytes32(0) ? ... : ...;`
resolves through to `creditDenom`), which is exactly the shape that hid the
original defect behind a one-letter variable name.

Registered sinks, tokens and the accepted-red baseline live in
scripts/denom-key-conformance.json. An unwaived violation fails the build.

USAGE
-----
    python3 scripts/check-denom-key-conformance.py
    python3 scripts/check-denom-key-conformance.py --json
    python3 scripts/check-denom-key-conformance.py --list   # every call site seen

No `forge build` required -- this reads source, not artifacts.

Exit codes: 0 = clean, 1 = unwaived mis-key found, 2 = tooling error.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CONTRACTS = REPO / "contracts"
CONFIG = REPO / "scripts" / "denom-key-conformance.json"


def strip_comments(src: str) -> str:
    """Remove // and /* */ comments, preserving string literals and offsets.

    Offsets are preserved (comments become spaces) so reported line numbers
    still match the real file.
    """
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c in ('"', "'"):
            quote = c
            out.append(c)
            i += 1
            while i < n:
                out.append(src[i])
                if src[i] == "\\" and i + 1 < n:
                    out.append(src[i + 1])
                    i += 2
                    continue
                if src[i] == quote:
                    i += 1
                    break
                i += 1
            continue
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            while i < n and src[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if c == "/" and i + 1 < n and src[i + 1] == "*":
            while i < n and not (src[i] == "*" and i + 1 < n and src[i + 1] == "/"):
                out.append("\n" if src[i] == "\n" else " ")
                i += 1
            out.append("  ")
            i += 2
            continue
        out.append(c)
        i += 1
    return "".join(out)


def split_args(argstr: str) -> list[str]:
    """Split a call's argument list on TOP-LEVEL commas only."""
    args, depth, cur = [], 0, []
    for ch in argstr:
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        if ch == "," and depth == 0:
            args.append("".join(cur).strip())
            cur = []
            continue
        cur.append(ch)
    tail = "".join(cur).strip()
    if tail or args:
        args.append(tail)
    return args


def match_paren(src: str, open_idx: int) -> int:
    """Index of the ')' matching the '(' at open_idx, or -1."""
    depth = 0
    i = open_idx
    n = len(src)
    while i < n:
        ch = src[i]
        if ch in ('"', "'"):
            quote = ch
            i += 1
            while i < n and src[i] != quote:
                i += 2 if src[i] == "\\" else 1
            i += 1
            continue
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


FUNC_RE = re.compile(r"\bfunction\s+([A-Za-z_]\w*)\s*\(")


def enclosing_function(src: str, pos: int) -> str:
    """Name of the nearest `function` declaration at or before pos."""
    best = "<file scope>"
    for m in FUNC_RE.finditer(src, 0, pos):
        best = m.group(1)
    return best


def find_function_body(src: str, pos: int) -> str:
    """Rough body of the enclosing function: from its declaration to pos.

    Alias assignments always precede the use, so scanning backwards from the
    call site to the function header is sufficient and avoids brace matching.
    """
    start = 0
    for m in FUNC_RE.finditer(src, 0, pos):
        start = m.start()
    return src[start:pos]


ALIAS_RE_T = r"(?:bytes32|var)\s+{name}\s*=\s*([^;]+);"


def resolve_alias(expr: str, body: str, depth: int = 0) -> str:
    """Follow local `bytes32 x = <expr>;` bindings, up to 4 hops.

    Returns the accumulated text of everything the expression can be, so a
    ternary like `creditDenom == bytes32(0) ? bytes32("cdt") : creditDenom`
    contributes all of its branches.
    """
    if depth >= 4:
        return expr
    ident = expr.strip()
    if not re.fullmatch(r"[A-Za-z_]\w*", ident):
        return expr
    m = None
    for m2 in re.finditer(ALIAS_RE_T.format(name=re.escape(ident)), body):
        m = m2  # last binding before the call wins
    if not m:
        return expr
    rhs = m.group(1)
    return expr + " || " + resolve_alias(rhs, body, depth + 1)


def self_test() -> int:
    """Prove the gate still trips on the known-bad fixture.

    A conformance gate that silently degrades into a no-op is worse than none:
    it reports green forever. This asserts the three detection paths (direct
    identifier, aliased ternary, bare literal) all still fire, and that the
    correctly-keyed call in the same fixture does NOT fire.
    """
    fixture = REPO / "scripts" / "testdata" / "denom-key"
    if not fixture.is_dir():
        print(f"SELF-TEST TOOLING ERROR: fixture missing at {fixture}", file=sys.stderr)
        return 2

    import subprocess

    proc = subprocess.run(
        [sys.executable, str(Path(__file__).resolve()), "--root", str(fixture), "--json"],
        capture_output=True,
        text=True,
    )
    try:
        report = json.loads(proc.stdout)
    except Exception:  # noqa: BLE001
        print("SELF-TEST FAIL: gate produced no parseable report", file=sys.stderr)
        print(proc.stdout[-2000:], proc.stderr[-2000:], file=sys.stderr)
        return 2

    found = {(v["function"], v["callee"]) for v in report["violations"]}
    expected = {
        ("directMiskey", "recordPendingBadDebt"),
        ("aliasedMiskey", "recordPendingBadDebt"),
        ("literalMiskey", "assignBadDebt"),
    }
    missing = expected - found
    spurious = {f for f in found if f[0] == "correctKeying"}

    if missing or spurious:
        print("SELF-TEST FAIL: the detector has regressed.\n")
        for m in sorted(missing):
            print(f"  NO LONGER DETECTED: {m[0]}() -> {m[1]}()")
        for s in sorted(spurious):
            print(f"  FALSE POSITIVE on correctly-keyed call: {s[0]}() -> {s[1]}()")
        print("\nDo NOT fix this by editing the fixture — fix the detector.")
        return 1

    print(f"SELF-TEST OK: all {len(expected)} known-bad shapes detected, correct keying not flagged")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--json", action="store_true", help="machine-readable report")
    ap.add_argument("--list", action="store_true", help="print every call site inspected")
    ap.add_argument(
        "--root",
        default=None,
        help="scan this directory instead of contracts/ (used by the gate's own self-test)",
    )
    ap.add_argument(
        "--self-test",
        action="store_true",
        help="assert the gate still detects the known-bad fixture, then exit",
    )
    args = ap.parse_args()

    if args.self_test:
        return self_test()

    scan_root = Path(args.root).resolve() if args.root else CONTRACTS
    if not scan_root.is_dir():
        print(f"TOOLING ERROR: --root {scan_root} is not a directory", file=sys.stderr)
        return 2

    try:
        cfg = json.loads(CONFIG.read_text())
    except Exception as exc:  # noqa: BLE001
        print(f"TOOLING ERROR: cannot read {CONFIG}: {exc}", file=sys.stderr)
        return 2

    sinks: dict[tuple[str, int], dict] = {}
    for s in cfg["sinks"]:
        sinks[(s["name"], s["arity"])] = s
    by_name: dict[str, list[dict]] = {}
    for s in cfg["sinks"]:
        by_name.setdefault(s["name"], []).append(s)

    credit_tokens = cfg["creditDenomTokens"]
    waivers = {k: v for k, v in cfg.get("waivers", {}).items() if not k.startswith("_")}

    violations: list[dict] = []
    inspected: list[dict] = []
    waived_hit: set[str] = set()

    for path in sorted(scan_root.rglob("*.sol")):
        raw = path.read_text()
        src = strip_comments(raw)
        try:
            rel = str(path.relative_to(REPO))
        except ValueError:
            rel = str(path.relative_to(scan_root))

        for name, entries in by_name.items():
            for m in re.finditer(r"\.(" + re.escape(name) + r")\s*\(", src):
                open_idx = src.index("(", m.start())
                close_idx = match_paren(src, open_idx)
                if close_idx < 0:
                    continue
                call_args = split_args(src[open_idx + 1 : close_idx])
                spec = sinks.get((name, len(call_args)))
                if spec is None:
                    continue  # different overload / not a denom-keyed form

                idx = spec["denomArg"]
                if idx >= len(call_args):
                    continue
                arg = call_args[idx]
                line = src.count("\n", 0, m.start()) + 1
                fn = enclosing_function(src, m.start())
                body = find_function_body(src, m.start())
                resolved = resolve_alias(arg, body)

                rec = {
                    "file": rel,
                    "line": line,
                    "function": fn,
                    "callee": name,
                    "arg": arg,
                    "resolved": resolved.strip(),
                }
                inspected.append(rec)

                hits = [t for t in credit_tokens if t in resolved]
                if not hits:
                    continue

                key = f"{rel}::{fn}::{name}"
                rec["creditTokens"] = hits
                rec["why"] = spec["why"]
                rec["cite"] = spec["cite"]
                rec["key"] = key
                if key in waivers:
                    waived_hit.add(key)
                    rec["waived"] = waivers[key]
                    continue
                violations.append(rec)

    stale = sorted(set(waivers) - waived_hit)

    if args.json:
        print(json.dumps({"violations": violations, "staleWaivers": stale, "inspected": len(inspected)}, indent=2))
        return 1 if violations or stale else 0

    if args.list:
        print(f"Inspected {len(inspected)} denom-keyed call site(s):")
        for r in inspected:
            print(f"  {r['file']}:{r['line']}  {r['function']} -> {r['callee']}(arg[{r['arg']}])")
        print()

    if violations:
        print("DENOM-KEY CONFORMANCE: FAIL\n")
        print("A credit/funds denom is being passed where a COLLATERAL denom key is")
        print("required. The callee will read an empty slot and return zero; the")
        print("caller's try/catch will record that as 'absorbed nothing'.\n")
        for v in violations:
            print(f"  {v['file']}:{v['line']}  in {v['function']}()")
            print(f"    {v['callee']}(...) arg[{v['arg']}]")
            print(f"    resolves to a credit denom via: {', '.join(v['creditTokens'])}")
            print(f"    key space: {v['why']}")
            print(f"    see: {v['cite']}")
            print(f"    waiver key: {v['key']}")
            print()

    if stale:
        print("STALE WAIVERS (defect fixed or code moved -- delete these entries):")
        for k in stale:
            print(f"  {k}")
        print()

    if not violations and not stale:
        print(f"DENOM-KEY CONFORMANCE: OK ({len(inspected)} call sites inspected, {len(waivers)} waived)")
        return 0

    return 1


if __name__ == "__main__":
    sys.exit(main())
