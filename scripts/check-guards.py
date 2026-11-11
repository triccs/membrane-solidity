#!/usr/bin/env python3
"""Bug -> guard registry gate (audit/guards.jsonl).

WHY THIS EXISTS
Every bug this repo has found is recorded somewhere (audit/*-findings.md, the
2026-07 audit artifacts, test/regression/ headers). Whether a test still pins
each one was, until this file, only answerable by re-reading all of them. The
registry makes the answer a line per finding, and this gate keeps it honest:

  1. SCHEMA   every row has id, source, class, status, guards, note (+ optional
              severity); status in {guarded, unguarded, by-design, wont-fix};
              guard kind in {test, invariant, gate, certora, quint, halmos};
              ids unique; `source` is `path:line` and that line exists.
  2. GUARDS   every guard `path` exists; every `symbol` is DECLARED in that file
              (`function S`, `rule S`, `invariant S`, or for Quint `def/val/run/
              temporal S`). A guard whose test was renamed or deleted fails here
              instead of silently guarding nothing. `guarded` needs >= 1 guard;
              `unguarded` must have none (a guard on an unguarded row is a
              contradiction - one of them is wrong).
  3. RATCHET  against audit/guards-baseline.json: the unguarded count may never
              rise and the total finding count may never fall (rows are not
              deleted to make numbers look better). Lowering unguarded / adding
              rows is always allowed; re-baseline with --update-baseline.

It prints counts by status and by severity, and the list of unguarded
high-or-critical findings. "High-or-critical" is severity in {critical, high,
major}: the pre-2026-07 per-contract audits use Critical/Major/Minor/Info and
the 2026-07 audit uses Critical/High/Medium/Low, so Major is that scale's High.

A symbol check proves the guard EXISTS, not that it is correct or passing -
that is what `scripts/verify.sh --full` (the test run) is for.

Usage:
  scripts/check-guards.py                    # gate
  scripts/check-guards.py --json             # machine-readable report
  scripts/check-guards.py --update-baseline  # rewrite the ratchet baseline
  --root DIR / --registry F / --baseline F   # overrides (tests use these)

Exit codes: 0 = clean, 1 = schema/guard/ratchet failure, 2 = tooling error
(registry or baseline missing/unreadable).
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from collections import Counter
from pathlib import Path

STATUSES = ("guarded", "unguarded", "by-design", "wont-fix")
KINDS = ("test", "invariant", "gate", "certora", "quint", "halmos")
REQUIRED = ("id", "source", "class", "status", "guards", "note")
OPTIONAL = ("severity",)
HIGH = ("critical", "high", "major")
SOURCE_RE = re.compile(r"^(?P<path>[^:]+):(?P<line>\d+)$")


def decl_re(symbol: str) -> re.Pattern:
    s = re.escape(symbol)
    return re.compile(rf"\b(?:function|rule|invariant|def|val|run|temporal)\s+{s}\b")


def load_rows(path: Path) -> tuple[list[dict], list[str]]:
    rows, errs = [], []
    for n, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip():
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError as e:
            errs.append(f"{path.name}:{n}: invalid JSON ({e.msg})")
            continue
        if not isinstance(obj, dict):
            errs.append(f"{path.name}:{n}: row is not an object")
            continue
        obj["_line"] = n
        rows.append(obj)
    return rows, errs


def check_rows(rows: list[dict], root: Path) -> list[str]:
    errs: list[str] = []
    seen: dict[str, int] = {}
    file_cache: dict[Path, str | None] = {}

    def text(p: Path) -> str | None:
        if p not in file_cache:
            try:
                file_cache[p] = p.read_text(errors="replace")
            except OSError:
                file_cache[p] = None
        return file_cache[p]

    for r in rows:
        where = f"line {r['_line']} ({r.get('id', '?')})"
        missing = [k for k in REQUIRED if k not in r]
        if missing:
            errs.append(f"{where}: missing key(s) {missing}")
            continue
        extra = set(r) - set(REQUIRED) - set(OPTIONAL) - {"_line"}
        if extra:
            errs.append(f"{where}: unknown key(s) {sorted(extra)}")
        for k in ("id", "source", "class", "note"):
            if not isinstance(r[k], str) or not r[k].strip():
                errs.append(f"{where}: `{k}` must be a non-empty string")
        sev = r.get("severity")
        if sev is not None and (not isinstance(sev, str) or sev != sev.lower()):
            errs.append(f"{where}: `severity` must be a lowercase string or null")
        if r["id"] in seen:
            errs.append(f"{where}: duplicate id (first at line {seen[r['id']]})")
        seen.setdefault(r["id"], r["_line"])
        if r["status"] not in STATUSES:
            errs.append(f"{where}: status {r['status']!r} not in {STATUSES}")

        m = SOURCE_RE.match(r["source"]) if isinstance(r["source"], str) else None
        if not m:
            errs.append(f"{where}: source {r['source']!r} is not `path:line`")
        else:
            src = text(root / m["path"])
            if src is None:
                errs.append(f"{where}: source file {m['path']} does not exist")
            elif not 1 <= int(m["line"]) <= src.count("\n") + 1:
                errs.append(f"{where}: source line {m['line']} past end of {m['path']}")

        guards = r["guards"]
        if not isinstance(guards, list):
            errs.append(f"{where}: `guards` must be a list")
            continue
        if r["status"] == "guarded" and not guards:
            errs.append(f"{where}: status guarded but no guards")
        if r["status"] == "unguarded" and guards:
            errs.append(f"{where}: status unguarded but lists guards")
        for g in guards:
            if not isinstance(g, dict) or "kind" not in g or "path" not in g:
                errs.append(f"{where}: guard {g!r} needs `kind` and `path`")
                continue
            if g["kind"] not in KINDS:
                errs.append(f"{where}: guard kind {g['kind']!r} not in {KINDS}")
            if set(g) - {"kind", "path", "symbol"}:
                errs.append(f"{where}: guard has unknown key(s) {sorted(set(g) - {'kind', 'path', 'symbol'})}")
            body = text(root / g["path"])
            if body is None:
                errs.append(f"{where}: guard path {g['path']} does not exist")
                continue
            sym = g.get("symbol")
            if sym is None:
                if g["kind"] != "gate":
                    errs.append(f"{where}: {g['kind']} guard {g['path']} needs a `symbol`")
            elif not decl_re(sym).search(body):
                errs.append(f"{where}: symbol `{sym}` not declared in {g['path']}")
    return errs


def summarize(rows: list[dict]) -> dict:
    by_status = Counter(r.get("status") for r in rows)
    by_sev: dict[str, Counter] = {}
    for r in rows:
        by_sev.setdefault(r.get("severity") or "unrecorded", Counter())[r.get("status")] += 1
    unguarded_high = [
        {"id": r["id"], "severity": r.get("severity"), "class": r.get("class"),
         "source": r.get("source"), "note": r.get("note")}
        for r in rows
        if r.get("status") == "unguarded" and (r.get("severity") or "") in HIGH
    ]
    return {
        "total": len(rows),
        "by_status": {s: by_status.get(s, 0) for s in STATUSES},
        "by_severity": {k: dict(v) for k, v in sorted(by_sev.items())},
        "unguarded_high": unguarded_high,
        "unguarded_ids": sorted(r["id"] for r in rows if r.get("status") == "unguarded"),
    }


def ratchet(summary: dict, baseline: dict) -> list[str]:
    errs = []
    b_ung, b_tot = baseline.get("unguarded"), baseline.get("total")
    if not isinstance(b_ung, int) or not isinstance(b_tot, int):
        return ["baseline must carry integer `unguarded` and `total`"]
    ung = summary["by_status"]["unguarded"]
    if ung > b_ung:
        new = sorted(set(summary["unguarded_ids"]) - set(baseline.get("unguarded_ids", [])))
        errs.append(f"RATCHET: unguarded rose {b_ung} -> {ung} (new: {', '.join(new) or 'n/a'})")
    if summary["total"] < b_tot:
        errs.append(f"RATCHET: total findings fell {b_tot} -> {summary['total']} (rows are never deleted)")
    return errs


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--json", action="store_true", help="machine-readable report")
    ap.add_argument("--update-baseline", action="store_true", help="rewrite the ratchet baseline")
    ap.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    ap.add_argument("--registry", default=None, help="default: <root>/audit/guards.jsonl")
    ap.add_argument("--baseline", default=None, help="default: <root>/audit/guards-baseline.json")
    a = ap.parse_args()

    root = Path(a.root)
    reg = Path(a.registry) if a.registry else root / "audit/guards.jsonl"
    base = Path(a.baseline) if a.baseline else root / "audit/guards-baseline.json"
    if not reg.is_file():
        print(f"check-guards: registry {reg} not found", file=sys.stderr)
        return 2

    rows, errs = load_rows(reg)
    errs += check_rows(rows, root)
    summary = summarize(rows)

    if a.update_baseline:
        if errs:
            print("check-guards: refusing to baseline a registry with errors:", file=sys.stderr)
            for e in errs:
                print("  " + e, file=sys.stderr)
            return 1
        base.write_text(json.dumps({
            "total": summary["total"],
            "unguarded": summary["by_status"]["unguarded"],
            "unguarded_ids": summary["unguarded_ids"],
        }, indent=2) + "\n")
        print(f"check-guards: baseline written to {base} "
              f"(total {summary['total']}, unguarded {summary['by_status']['unguarded']})")
        return 0

    try:
        baseline = json.loads(base.read_text())
    except (OSError, json.JSONDecodeError) as e:
        print(f"check-guards: cannot read baseline {base}: {e}", file=sys.stderr)
        return 2
    errs += ratchet(summary, baseline)

    if a.json:
        print(json.dumps({"ok": not errs, "errors": errs, "baseline": {
            "total": baseline.get("total"), "unguarded": baseline.get("unguarded")}, **summary}, indent=2))
        return 1 if errs else 0

    s = summary
    print(f"GUARD REGISTRY: {s['total']} findings  " +
          "  ".join(f"{k}={v}" for k, v in s["by_status"].items()))
    print("by severity (status counts):")
    for sev, c in s["by_severity"].items():
        print(f"  {sev:<14} " + "  ".join(f"{k}={c.get(k, 0)}" for k in STATUSES))
    print(f"unguarded high-or-critical ({len(s['unguarded_high'])}):")
    for u in s["unguarded_high"]:
        print(f"  {u['id']:<12} {u['severity']:<9} {u['class']}")
    print(f"ratchet: unguarded {s['by_status']['unguarded']} (baseline {baseline.get('unguarded')}), "
          f"total {s['total']} (baseline {baseline.get('total')})")
    if errs:
        print(f"FAIL - {len(errs)} problem(s):")
        for e in errs:
            print("  " + e)
        return 1
    print("CHECK-GUARDS: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
