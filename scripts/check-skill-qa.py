#!/usr/bin/env python3
"""Skill QA gate: every skill carries a FRESH QA record, written during creation.

For each `.claude/skills/<name>/` not in the grandfather list:
  - QA.md must exist, declare `verdict: PASS`, and list `covers:` files with a
    sha256 each. Every covered file must still hash to the recorded value — any
    edit after QA makes the record stale and the gate red until QA is re-run.
  - SKILL.md must be among the covered files.
  - the `.agents/skills/<name>/` mirror (if present) must equal `.claude/`.

  scripts/check-skill-qa.py                 check all skills (CI)
  scripts/check-skill-qa.py --stamp NAME    re-hash NAME's covered files into its
                                            QA.md (only AFTER the QA pass is done)

Root override for tests: SKILL_QA_ROOT=<repo root>.
"""
from __future__ import annotations

import hashlib
import os
import re
import sys
from pathlib import Path

ROOT = Path(os.environ.get("SKILL_QA_ROOT") or Path(__file__).resolve().parent.parent)
SKILLS = ROOT / ".claude" / "skills"
MIRROR = ROOT / ".agents" / "skills"
# Skills that predate the gate (2026-10-02). Do not add to this list: a new
# skill gets QA'd during creation. Remove a name once it has its own QA.md.
GRANDFATHERED = {
    "evm-defi-audit", "formal-verification", "membrane-architecture-contract",
    "membrane-build-and-env", "membrane-change-control", "membrane-config-and-flags",
    "membrane-debugging-playbook", "membrane-defi-reference", "membrane-diagnostics-and-tooling",
    "membrane-docs-and-writing", "membrane-failure-archaeology", "membrane-launch-campaign",
    "membrane-port-semantics", "membrane-proof-and-analysis-toolkit", "membrane-research-frontier",
    "membrane-research-methodology", "membrane-run-and-operate", "membrane-validation-and-qa",
    "show-me", "sync-verbose-specs",
}
COVER = re.compile(r"^\s*-\s*(\S+)\s*:\s*([0-9a-f]{64}|PENDING)\s*$")


def sha(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def parse(qa: Path) -> tuple[dict, list[tuple[str, str]]]:
    text = qa.read_text(encoding="utf-8")
    m = re.match(r"---\n(.*?)\n---", text, re.S)
    if not m:
        return {}, []
    meta, covers, in_covers = {}, [], False
    for line in m.group(1).splitlines():
        if line.startswith("covers:"):
            in_covers = True
            continue
        if in_covers and (c := COVER.match(line)):
            covers.append((c.group(1), c.group(2)))
            continue
        in_covers = False
        if ":" in line:
            k, v = line.split(":", 1)
            meta[k.strip()] = v.strip()
    return meta, covers


def check(name: str) -> list[str]:
    errs = []
    sk = SKILLS / name
    qa = sk / "QA.md"
    if not qa.exists():
        return [f"{name}: no QA.md — run the `skill-qa` skill before shipping a skill"]
    meta, covers = parse(qa)
    if meta.get("verdict") != "PASS":
        errs.append(f"{name}: QA.md verdict is {meta.get('verdict')!r}, not PASS")
    paths = [p for p, _ in covers]
    if f".claude/skills/{name}/SKILL.md" not in paths:
        errs.append(f"{name}: QA.md covers: must include .claude/skills/{name}/SKILL.md")
    for rel, digest in covers:
        f = ROOT / rel
        if not f.exists():
            errs.append(f"{name}: covered file {rel} is missing")
        elif digest != sha(f):
            errs.append(f"{name}: {rel} changed after QA (stale) — re-run skill-qa, then --stamp {name}")
    mirror = MIRROR / name / "SKILL.md"
    if MIRROR.exists() and (sk / "SKILL.md").exists():
        if not mirror.exists():
            errs.append(f"{name}: missing mirror .agents/skills/{name}/SKILL.md")
        elif mirror.read_bytes() != (sk / "SKILL.md").read_bytes():
            errs.append(f"{name}: .agents/skills mirror differs from .claude/skills")
    return errs


def stamp(name: str) -> None:
    qa = SKILLS / name / "QA.md"
    text = qa.read_text(encoding="utf-8")
    meta, covers = parse(qa)
    if not covers:
        sys.exit(f"skill-qa: {qa} has no covers: list to stamp")
    for rel, old in covers:
        new = sha(ROOT / rel)
        text = re.sub(rf"(^\s*-\s*{re.escape(rel)}\s*:\s*){old}\s*$", rf"\g<1>{new}", text, count=1, flags=re.M)
    qa.write_text(text, encoding="utf-8")
    print(f"skill-qa: stamped {len(covers)} file(s) in {qa.relative_to(ROOT)}")


def main() -> None:
    if len(sys.argv) == 3 and sys.argv[1] == "--stamp":
        return stamp(sys.argv[2])
    errs = []
    for sk in sorted(p for p in SKILLS.iterdir() if p.is_dir()):
        if sk.name not in GRANDFATHERED:
            errs += check(sk.name)
    for e in errs:
        print(f"FAIL {e}")
    if errs:
        sys.exit(1)
    print("skill-qa: all non-grandfathered skills carry a fresh PASS record")


if __name__ == "__main__":
    main()
