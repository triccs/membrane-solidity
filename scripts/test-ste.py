#!/usr/bin/env python3
"""Negative controls for the controlled-English gate (scripts/check-ste.py)."""
from pathlib import Path
import os
import subprocess
import tempfile

GATE = Path(__file__).resolve().with_name("check-ste.py")
GLOSSARY = """| Term | Meaning | Do not write |
|---|---|---|
| `CuratorVault` | vault | `curatorvault`, `curator vault` |
| Transmuter | PSM | `PSM` |
| organ | contract | |
"""
LONG_WRAPPED = ("one two three four five six seven eight nine ten\n"
                "eleven twelve thirteen fourteen fifteen sixteen seventeen\n"
                "eighteen nineteen twenty twentyone twentytwo twentythree twentyfour twentyfive twentysix.\n")


def world(d, skill_body, board_here="Short line.", board_rest="", skill="demo"):
    root = Path(d)
    (root / "docs").mkdir()
    (root / "docs/GLOSSARY.md").write_text(GLOSSARY)
    sk = root / ".claude/skills" / skill
    sk.mkdir(parents=True)
    (sk / "SKILL.md").write_text(
        "---\nname: x\ndescription: " + "long " * 40 + "; PSM\n---\n" + skill_body)
    (root / "AGENT_BOARD.md").write_text(
        f"# AGENT BOARD\n\n## START HERE\n\n{board_here}\n\n## 2026-01-01 — older\n\n{board_rest}\n")
    return root


def gate(root):
    env = {**os.environ, "SKILL_QA_ROOT": str(root)}
    p = subprocess.run(["python3", str(GATE)], capture_output=True, text=True, env=env)
    assert "Traceback" not in p.stderr, p.stderr
    return p.returncode, p.stdout


def case(name, ok, needle="", **kw):
    with tempfile.TemporaryDirectory() as d:
        rc, out = gate(world(d, **kw))
        assert (rc == 0) == ok and needle in out, (name, rc, out)


def main():
    case("clean text passes; frontmatter is not linted", True, skill_body="Run the tool. Read the result.\n")
    case("hard-wrapped long sentence is caught", False, "long-sentence", skill_body=LONG_WRAPPED)
    case("bold lead-in does not glue sentences", True,
         skill_body="1. **Read the whole tree first.** Run the tool now and then read every\n"
                    "   line it prints for the one node you want to open next today.\n")
    case("long wrapped paragraph before another block is caught", False, "long-sentence",
         skill_body=LONG_WRAPPED + "- Next item.\n")
    case("semicolon is caught", False, "semicolon", skill_body="Run it; read it.\n")
    case("banned glossary phrase is caught", False, "glossary", skill_body="The PSM holds capital.\n")
    case("case-insensitive ban is caught", False, "glossary", skill_body="Open the Curator Vault.\n")
    case("canonical term is never flagged", True, skill_body="Open the `CuratorVault`. The CuratorVault holds shares.\n")
    case("code fence is skipped", True, skill_body="Run this.\n\n```\na; b PSM curatorvault\n```\n")
    case("synonym rotation is caught", False, "synonym-rotation",
         skill_body="Check the file. Verify the output.\n")
    case("START HERE is in scope", False, "START HERE", skill_body="Run it.\n", board_here="The PSM is here.")
    case("older board chapters are out of scope", True, skill_body="Run it.\n", board_rest=LONG_WRAPPED + " a; b PSM")
    case("grandfathered skill is skipped", True, skill_body="a; b PSM\n", skill="show-me")
    case("asd-ste100 is no longer exempt", False, "semicolon", skill_body="a; b\n", skill="asd-ste100")
    case("ste-off region is skipped, glossary included", True,
         skill_body="Run it.\n\n<!-- ste-off -->\nSpin up the PSM; it is seamless.\n<!-- ste-on -->\n")
    case("text after ste-on is checked again", False, "glossary",
         skill_body="<!-- ste-off -->\nok; ok\n<!-- ste-on -->\nThe PSM.\n")
    print("check-ste.py: all negative controls behave")


if __name__ == "__main__":
    main()
