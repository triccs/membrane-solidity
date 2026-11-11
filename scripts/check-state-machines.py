#!/usr/bin/env python3
"""Implicit state-machine coverage gate: every `enum` in contracts/ vs the proof corpora.

WHY THIS EXISTS
`specs/state-machine/machines.json` (checked by scripts/state-machine.py) is the
CURATED map of the protocol's machines: someone decided what the states are.
This script is the MECHANICAL complement. It does not trust anyone's list; it
parses the source for the two shapes a state machine leaves behind and asks of
each one "does any invariant or formal artefact even mention it?".

WHAT IS PARSED (heuristic - documented so nobody over-reads the output)
  ENUMS  every `enum Name { A, B, ... }` under contracts/ (test-harness/
         excluded). Each enum is a candidate state space. Several are input
         selectors, not lifecycles (e.g. WithdrawAs, VoteOption); the parser
         cannot tell, so the table lists all of them.
  FLAGS  every state-like storage FLAG: a contract-scope declaration (directly
         inside a contract/abstract contract/library body, not constant or
         immutable) of type `bool`, one of the parsed enums, or `mapping(...
         => bool|Enum)`; plus `bool`/enum fields of structs declared in
         contracts/. Status-as-uint fields (`uint8 status`) are NOT detected.
         Flags are reported (`--flags`, and always in --json) but are not
         ratcheted: their names (`paused`, `initialized`) are too generic for a
         name count to mean anything.

WHAT IS COUNTED (per enum)
  transitions  sites in contracts/ that ASSIGN a member of the enum:
               `x = Name.Member` / `x = Contract.Name.Member` (not `==`), plus
               `return Name.Member`. A crude proxy for "edges".
  inv refs     occurrences of `Name` (type name, or qualified `Name.Member`) in
               test/invariants/
  test refs    the same in the rest of test/
  formal refs  the same in halmos/ (plus any test/ file declaring a halmos
               `function check_`), certora/, specs/quint/. Quint models rename
               members (`PS_Active`), so only the TYPE name is matched there.
  UNCOVERED    inv refs + formal refs == 0.

WHAT A REFERENCE COUNT PROVES - AND DOES NOT
  A zero proves no invariant or formal artefact names the type: the state
  space is unproven by construction. A non-zero proves only that the name
  appears - not that any property constrains its transitions, and an enum
  that shares a name with another (WithdrawAs x3) shares its counts. Treat
  UNCOVERED as a to-do list, never "covered" as a proof.

RATCHET  audit/state-machines-baseline.json lists the UNCOVERED enums (keyed
`Name@path`). A new UNCOVERED enum fails the gate; covering one passes and
should be re-baselined (--update-baseline).

Usage:
  scripts/check-state-machines.py [--json] [--flags] [--update-baseline] [--root DIR] [--baseline F]
Exit codes: 0 = clean, 1 = ratchet failure (new UNCOVERED enum), 2 = tooling error.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from collections import Counter
from pathlib import Path

ENUM_RE = re.compile(r"\benum\s+([A-Za-z_]\w*)\s*\{([^}]*)\}", re.S)
BLOCK_HEAD_RE = re.compile(r"\b(abstract\s+contract|contract|library|interface|struct)\s+([A-Za-z_]\w*)")


def strip_comments(src: str) -> str:
    """Blank // and /* */ comments and string literals, keeping offsets and newlines."""
    out, i, n = [], 0, len(src)
    while i < n:
        c = src[i]
        if src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i)); i = j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", src[i:j])); i = j
        elif c in "\"'":
            j = i + 1
            while j < n and src[j] != c:
                j += 2 if src[j] == "\\" else 1
            j = min(j + 1, n)
            out.append(c + re.sub(r"[^\n]", " ", src[i + 1:j - 1]) + (c if j <= n else "")); i = j
        else:
            out.append(c); i += 1
    return "".join(out)


def line_of(src: str, pos: int) -> int:
    return src.count("\n", 0, pos) + 1


def sol_files(root: Path, sub: str) -> list[Path]:
    d = root / sub
    return sorted(p for p in d.rglob("*.sol")) if d.is_dir() else []


def contract_sources(root: Path) -> list[tuple[str, str]]:
    out = []
    for p in sol_files(root, "contracts"):
        rel = p.relative_to(root).as_posix()
        if "/test-harness/" in rel:
            continue
        out.append((rel, strip_comments(p.read_text(errors="replace"))))
    return out


def parse_enums(sources: list[tuple[str, str]]) -> list[dict]:
    enums = []
    for rel, src in sources:
        for m in ENUM_RE.finditer(src):
            members = [x.strip() for x in m.group(2).split(",") if x.strip()]
            enums.append({"name": m.group(1), "members": members, "file": rel,
                          "line": line_of(src, m.start()), "key": f"{m.group(1)}@{rel}"})
    return enums


def parse_flags(sources: list[tuple[str, str]], enum_names: set[str]) -> list[dict]:
    """Walk brace depth; collect bool/enum statements at contract scope and in structs."""
    types = "bool|" + "|".join(sorted(enum_names)) if enum_names else "bool"
    stmt_re = re.compile(
        rf"^\s*(?:(?P<map>mapping\s*\(.*=>\s*(?:{types})\s*\))|(?P<t>{types}))\b(?P<rest>[^;]*)$", re.S)
    flags = []
    for rel, src in sources:
        stack: list[str] = []  # kinds of open blocks
        stmt_start = 0
        for i, c in enumerate(src):
            if c == "{":
                head = src[stmt_start:i]
                hm = None
                for hm in BLOCK_HEAD_RE.finditer(head):
                    pass
                kind = hm.group(1).split()[-1] if hm and hm.end() >= len(head.rstrip()) - 200 and \
                    not re.search(r"\b(function|modifier|constructor|event|error|if|for|while)\b", head[hm.end():]) else "other"
                stack.append(kind)
                stmt_start = i + 1
            elif c == "}":
                if stack:
                    stack.pop()
                stmt_start = i + 1
            elif c == ";":
                scope = stack[-1] if stack else None
                if scope in ("contract", "library", "struct"):
                    stmt = src[stmt_start:i]
                    m = stmt_re.match(stmt)
                    if m and not re.search(r"\b(constant|immutable|function|event|error|return)\b", stmt):
                        name_m = re.search(r"([A-Za-z_]\w*)\s*(?:=.*)?$", m.group("rest").strip(), re.S)
                        if name_m:
                            flags.append({
                                "name": name_m.group(1),
                                "type": (m.group("map") or m.group("t")).replace("\n", " "),
                                "scope": "struct-field" if scope == "struct" else "storage",
                                "file": rel, "line": line_of(src, stmt_start + len(stmt) - len(stmt.lstrip())),
                            })
                stmt_start = i + 1
    return flags


def corpus_texts(root: Path) -> dict[str, list[str]]:
    inv, other, halmos = [], [], []
    for p in sol_files(root, "test"):
        t = strip_comments(p.read_text(errors="replace"))
        rel = p.relative_to(root).as_posix()
        if rel.startswith("test/invariants/"):
            inv.append(t)
        elif re.search(r"\bfunction\s+check_\w+", t):
            halmos.append(t)
        else:
            other.append(t)
    def read_all(sub: str, pats: tuple[str, ...]) -> list[str]:
        d = root / sub
        if not d.is_dir():
            return []
        return [p.read_text(errors="replace") for pat in pats for p in sorted(d.rglob(pat))]

    halmos += read_all("halmos", ("*.sol",))
    certora = read_all("certora", ("*.spec", "*.sol", "*.conf"))
    quint = read_all("specs/quint", ("*.qnt",))
    return {"inv": inv, "test": other, "halmos": halmos, "certora": certora, "quint": quint}


ASSIGN_RE = re.compile(r"(?<![=!<>+\-*/%&|^])=(?!=)")


def transition_sites(src: str, enum: str) -> list[str]:
    """Members of `enum` PRODUCED by an assignment or a return statement.

    A `Name.Member` occurrence counts when it is not an operand of ==/!= and its
    enclosing statement (text since the previous `;`, `{` or `}`) either starts
    with `return` (tuples and ternaries included) or has an `=` before it.
    Emits, reverts and mapping keys are uses, not transitions, and do not count.
    """
    out = []
    for m in re.finditer(rf"\b(?:\w+\.)?{re.escape(enum)}\.([A-Za-z_]\w*)\b", src):
        before, after = src[max(0, m.start() - 4):m.start()], src[m.end():m.end() + 4]
        if re.search(r"[=!]=\s*$", before) or re.match(r"\s*[=!]=", after):
            continue
        start = max(src.rfind(c, 0, m.start()) for c in ";{}") + 1
        stmt = src[start:m.start()]
        if re.match(r"\s*return\b", stmt) or ASSIGN_RE.search(stmt):
            out.append(m.group(1))
    return out


class Corpus:
    """Identifier-token counts for one corpus, built once (name lookups are O(1))."""

    def __init__(self, texts: list[str]):
        self.files = len(texts)
        self.names: Counter = Counter()
        self.pairs: Counter = Counter()
        for t in texts:
            self.names.update(IDENT_RE.findall(t))
            self.pairs.update(PAIR_RE.findall(t))


IDENT_RE = re.compile(r"[A-Za-z_]\w*")
PAIR_RE = re.compile(r"([A-Za-z_]\w*)\s*\.\s*([A-Za-z_]\w*)")
FORMAL = ("halmos", "certora", "quint")


def analyse(root: Path) -> dict:
    sources = contract_sources(root)
    enums = parse_enums(sources)
    names = {e["name"] for e in enums}
    corp = {k: Corpus(v) for k, v in corpus_texts(root).items()}
    for e in enums:
        n = e["name"]
        e["transitions_by_member"] = {}
        for _, src in sources:
            for mem in transition_sites(src, n):
                e["transitions_by_member"][mem] = e["transitions_by_member"].get(mem, 0) + 1
        e["transitions"] = sum(e["transitions_by_member"].values())
        e["inv_refs"] = corp["inv"].names[n]
        e["test_refs"] = corp["test"].names[n]
        e["formal_by_corpus"] = {k: corp[k].names[n] for k in FORMAL}
        e["formal_refs"] = sum(e["formal_by_corpus"].values())
        e["member_refs"] = {m: {k: corp[k].pairs[(n, m)] for k in ("inv", "test", "halmos", "certora")}
                            for m in e["members"]}
        e["shared_name"] = sum(1 for x in enums if x["name"] == n) > 1
        e["uncovered"] = e["inv_refs"] + e["formal_refs"] == 0
    flags = parse_flags(sources, names)
    flag_names = {f["name"] for f in flags}
    writes: Counter = Counter()
    write_re = re.compile(r"\b([A-Za-z_]\w*)\b(?:\[[^\]]*\])*\s*=(?!=)")
    for _, src in sources:
        writes.update(w for w in write_re.findall(src) if w in flag_names)
    for f in flags:
        n = f["name"]
        f["write_sites"] = writes[n]
        f["inv_refs"] = corp["inv"].names[n]
        f["test_refs"] = corp["test"].names[n]
        f["formal_refs"] = sum(corp[k].names[n] for k in FORMAL)
        f["uncovered"] = f["inv_refs"] + f["formal_refs"] == 0
    return {"enums": enums, "flags": flags,
            "corpora_files": {k: c.files for k, c in corp.items()}}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--flags", action="store_true", help="also print the storage-flag table")
    ap.add_argument("--update-baseline", action="store_true")
    ap.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    ap.add_argument("--baseline", default=None, help="default: <root>/audit/state-machines-baseline.json")
    a = ap.parse_args()
    root = Path(a.root)
    if not (root / "contracts").is_dir():
        print(f"check-state-machines: no contracts/ under {root}", file=sys.stderr)
        return 2
    base = Path(a.baseline) if a.baseline else root / "audit/state-machines-baseline.json"
    res = analyse(root)
    uncovered = sorted(e["key"] for e in res["enums"] if e["uncovered"])

    if a.update_baseline:
        base.write_text(json.dumps({"uncovered": uncovered}, indent=2) + "\n")
        print(f"check-state-machines: baseline written to {base} ({len(uncovered)} uncovered)")
        return 0
    try:
        baseline = set(json.loads(base.read_text())["uncovered"])
    except (OSError, json.JSONDecodeError, KeyError, TypeError) as e:
        print(f"check-state-machines: cannot read baseline {base}: {e}", file=sys.stderr)
        return 2
    new = sorted(set(uncovered) - baseline)
    fixed = sorted(baseline - set(uncovered))
    ok = not new

    if a.json:
        print(json.dumps({"ok": ok, "new_uncovered": new, "no_longer_uncovered": fixed,
                          "uncovered": uncovered, **res}, indent=2))
        return 0 if ok else 1

    print(f"STATE MACHINES: {len(res['enums'])} enums, {len(res['flags'])} state-like flags "
          f"(corpus files: {res['corpora_files']})")
    hdr = f"{'enum':<22} {'members':>7} {'trans':>5} {'inv':>5} {'test':>5} {'formal':>6}  {'':<9} where"
    print(hdr)
    print("-" * len(hdr))
    for e in sorted(res["enums"], key=lambda x: (not x["uncovered"], x["name"])):
        tag = "UNCOVERED" if e["uncovered"] else ""
        shared = " (name shared)" if e["shared_name"] else ""
        print(f"{e['name']:<22} {len(e['members']):>7} {e['transitions']:>5} {e['inv_refs']:>5} "
              f"{e['test_refs']:>5} {e['formal_refs']:>6}  {tag:<9} {e['file']}:{e['line']}{shared}")
    if a.flags:
        print(f"\nstate-like flags ({sum(f['uncovered'] for f in res['flags'])} uncovered, advisory):")
        for f in sorted(res["flags"], key=lambda x: (x["file"], x["line"])):
            print(f"  {'UNCOVERED' if f['uncovered'] else '         '} {f['name']:<34} {f['scope']:<12} "
                  f"w={f['write_sites']:<3} inv={f['inv_refs']:<4} formal={f['formal_refs']:<3} {f['file']}:{f['line']}")
    print(f"ratchet: {len(uncovered)} UNCOVERED (baseline {len(baseline)})")
    if fixed:
        print(f"  no longer uncovered (re-baseline to lock in): {', '.join(fixed)}")
    if new:
        print("FAIL - new UNCOVERED enum(s): give each an invariant or formal reference, or re-baseline with a reason:")
        for k in new:
            print("  " + k)
        return 1
    print("CHECK-STATE-MACHINES: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
