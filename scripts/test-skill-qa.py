#!/usr/bin/env python3
"""Negative controls for the skill-QA gate (scripts/check-skill-qa.py)."""
from pathlib import Path
import os
import subprocess
import tempfile

GATE = Path(__file__).resolve().with_name("check-skill-qa.py")

QA = """---
skill: demo
qa_date: 2026-10-02
verdict: {verdict}
covers:
  - .claude/skills/demo/SKILL.md: PENDING
  - scripts/demo.py: PENDING
---
body
"""


def gate(root, *args):
    env = {**os.environ, "SKILL_QA_ROOT": str(root)}
    p = subprocess.run(["python3", str(GATE), *args], capture_output=True, text=True, env=env)
    assert "Traceback" not in p.stderr, p.stderr
    return p.returncode, p.stdout


def world(d, verdict="PASS", qa=True, mirror=True):
    root = Path(d)
    sk = root / ".claude/skills/demo"
    sk.mkdir(parents=True)
    (sk / "SKILL.md").write_text("skill\n")
    (root / "scripts").mkdir()
    (root / "scripts/demo.py").write_text("print(1)\n")
    (root / ".agents/skills/demo").mkdir(parents=True)
    if mirror:
        (root / ".agents/skills/demo/SKILL.md").write_text("skill\n")
    if qa:
        (sk / "QA.md").write_text(QA.format(verdict=verdict))
        assert gate(root, "--stamp", "demo")[0] == 0
    return root


def expect(rc_out, ok, needle=""):
    rc, out = rc_out
    assert (rc == 0) == ok and needle in out, (ok, needle, rc, out)


def main():
    with tempfile.TemporaryDirectory() as d:
        expect(gate(world(d)), True, "fresh PASS")
    with tempfile.TemporaryDirectory() as d:
        expect(gate(world(d, qa=False)), False, "no QA.md")
    with tempfile.TemporaryDirectory() as d:
        expect(gate(world(d, verdict="FAIL")), False, "not PASS")
    with tempfile.TemporaryDirectory() as d:
        root = world(d)
        (root / "scripts/demo.py").write_text("print(2)\n")  # edit a covered tool after QA
        expect(gate(root), False, "changed after QA")
    with tempfile.TemporaryDirectory() as d:
        root = world(d)
        (root / ".claude/skills/demo/SKILL.md").write_text("edited\n")
        expect(gate(root), False, "stale")
    with tempfile.TemporaryDirectory() as d:
        expect(gate(world(d, mirror=False)), False, "missing mirror")
    with tempfile.TemporaryDirectory() as d:
        root = world(d)
        (root / ".agents/skills/demo/SKILL.md").write_text("drift\n")
        expect(gate(root), False, "mirror differs")
    with tempfile.TemporaryDirectory() as d:
        root = world(d)
        qa = root / ".claude/skills/demo/QA.md"
        qa.write_text(qa.read_text().replace("  - .claude/skills/demo/SKILL.md", "  - x/SKILL.md"))
        expect(gate(root), False, "must include")
    print("check-skill-qa.py: all negative controls behave")


if __name__ == "__main__":
    main()
