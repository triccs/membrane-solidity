#!/usr/bin/env python3
"""Controlled-English gate (ASD-STE100, "80% of the way") for agent-facing text.

Scope:
  - SKILL.md body of every skill that is not grandfathered or vendored
    (same list as scripts/check-skill-qa.py)
  - the START HERE chapter of AGENT_BOARD.md
Checks:
  - structural STE rules, from the vendored linter
    .claude/skills/asd-ste100/scripts/ste-lint.py (hard rules only)
  - one name per thing: banned phrases from docs/GLOSSARY.md

  scripts/check-ste.py                 check the scope (CI)
  scripts/check-ste.py FILE [FILE ...] check given files, same rules

Root override for tests: SKILL_QA_ROOT=<repo root>.
"""
from __future__ import annotations

import importlib.util
import os
import re
import sys
from pathlib import Path

ROOT = Path(os.environ.get("SKILL_QA_ROOT") or Path(__file__).resolve().parent.parent)
HERE = Path(__file__).resolve().parent
LINTER = HERE.parent / ".claude/skills/asd-ste100/scripts/ste-lint.py"
# Third-party skills keep upstream wording. They still need a QA record.
VENDORED = {"asd-ste100"}


def _load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


ste = _load("ste_lint", LINTER)
GRANDFATHERED = _load("check_skill_qa", HERE / "check-skill-qa.py").GRANDFATHERED


def glossary() -> list[tuple[str, re.Pattern, str]]:
    bans = []
    path = ROOT / "docs/GLOSSARY.md"
    if not path.exists():
        return bans
    for line in path.read_text(encoding="utf-8").splitlines():
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(cells) != 3 or not line.lstrip().startswith("|") or set(cells[0]) <= set("-: "):
            continue
        term = cells[0].strip("`")
        for phrase in re.findall(r"`([^`]+)`", cells[2]):
            case = 0 if phrase.isupper() or any(c.isupper() for c in phrase[1:]) else re.I
            bans.append((phrase, re.compile(rf"(?<![\w-]){re.escape(phrase)}(?![\w-])", case), term))
    return bans


def strip_frontmatter(text: str) -> tuple[str, int]:
    m = re.match(r"---\n.*?\n---\n", text, re.S)
    if not m:
        return text, 0
    return text[m.end():], m.group(0).count("\n")


MAX_WORDS = 25
BLOCK_START = re.compile(r"^\s*(#{1,6}\s|[-*+]\s|\d+[.)]\s|\|)")


def paragraphs(text: str):
    """Yield (first_line, joined_text) per prose unit: a paragraph or a list item.

    The upstream linter splits sentences per LINE, so a hard-wrapped sentence
    never trips its length cap. Join wrapped lines first. Skip fences, tables,
    headings.
    """
    unit, start, in_fence = [], 0, False
    for i, line in enumerate(text.splitlines(), 1):
        st = line.strip()
        if re.match(r"^(```|~~~)", st):
            in_fence = not in_fence
            if unit:
                yield start, " ".join(unit)
            unit = []
            continue
        if in_fence:
            continue
        if not st or st.startswith(("|", "#")) or BLOCK_START.match(line):
            if unit:
                yield start, " ".join(unit)
            unit = []
            if not st or st.startswith(("|", "#")):
                continue
            st = BLOCK_START.sub("", line).strip()
        if not unit:
            start = i
        unit.append(st)
    if unit:
        yield start, " ".join(unit)


def long_sentences(text: str):
    for line, para in paragraphs(text):
        prose = re.sub(r"`[^`]*`", "CODE", para).replace("**", "").replace("*", "")
        for sent in re.split(r"(?<=[.!?])\s+(?=[A-Z*`(\"])", prose):
            n = len(sent.split())
            if n > MAX_WORDS:
                yield line, n, " ".join(sent.split()[:8]) + " …"


def check_text(text: str, label: str, offset: int = 0) -> list[str]:
    out = []
    for line, n, head in long_sentences(text):
        out.append(f"{label}:{line + offset}: long-sentence: {n} words (cap {MAX_WORDS}), "
                   f"wrapped lines joined [{head}]")
    findings, _ = ste.lint(text, filename=label)
    for f in findings:
        if f["level"] == "advisory-free" and f["rule"] != "long-sentence":
            out.append(f"{label}:{f['line'] + offset}: {f['rule']}: {f['message']} [{f['match']}]")
    in_fence = False
    for i, line in enumerate(text.splitlines(), 1):
        if re.match(r"^\s*(```|~~~)", line):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        for phrase, rx, term in BANS:
            if any(m.group(0) != term for m in rx.finditer(line)):
                out.append(f"{label}:{i + offset}: glossary: write '{term}', not '{phrase}' (docs/GLOSSARY.md)")
    return out


def board_start_here() -> tuple[str, int] | None:
    board = ROOT / "AGENT_BOARD.md"
    if not board.exists():
        return None
    lines = board.read_text(encoding="utf-8").splitlines()
    start = next((i for i, l in enumerate(lines) if l.startswith("## ")), None)
    if start is None:
        return None
    end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("## ")), len(lines))
    return "\n".join(lines[start:end]), start


def scope() -> list[tuple[str, str, int]]:
    items = []
    skills = ROOT / ".claude/skills"
    for sk in sorted(p for p in skills.iterdir() if p.is_dir()):
        if sk.name in GRANDFATHERED or sk.name in VENDORED or not (sk / "SKILL.md").exists():
            continue
        body, off = strip_frontmatter((sk / "SKILL.md").read_text(encoding="utf-8"))
        items.append((body, f".claude/skills/{sk.name}/SKILL.md", off))
    if (sh := board_start_here()):
        items.append((sh[0], "AGENT_BOARD.md (START HERE)", sh[1]))
    return items


BANS = glossary()


def main() -> None:
    if sys.argv[1:]:
        items = []
        for p in sys.argv[1:]:
            body, off = strip_frontmatter(Path(p).read_text(encoding="utf-8"))
            items.append((body, p, off))
    else:
        items = scope()
    errs = [e for text, label, off in items for e in check_text(text, label, off)]
    for e in errs:
        print(e)
    if errs:
        print(f"\ncheck-ste: {len(errs)} violation(s). Rewrite per the asd-ste100 skill.")
        sys.exit(1)
    print(f"check-ste: {len(items)} agent-facing text(s) pass controlled English")


if __name__ == "__main__":
    main()
