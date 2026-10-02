#!/usr/bin/env python3
"""Regression checks for scripts/board.py against a synthetic board (no Foundry needed)."""
from pathlib import Path
import os
import subprocess
import tempfile

TOOL = Path(__file__).resolve().with_name("board.py")
REAL = Path(__file__).resolve().parent.parent / "AGENT_BOARD.md"

FIXTURE = """# AGENT BOARD

## ▶ START HERE

### Ruling index

| Tag | Subject |
|---|---|
| T1 | first ruling, no heading of its own |
| T3 | rules over R7; R7 is closed |

### Open defects

| ID | Status |
|---|---|
| **R7** | closed by T3 |

## 2026-01-02 — 🟡 OPEN TASK Q4: do the thing

Gist line for Q4.

```
## not a heading (inside a fence)
```

### 🔑 T5 — the live ruling

## 2026-01-01 — older chapter

### 🔴 R7 — the defect

Body cites T1 and T2. Also **O-X-1** filed.

### ~~T2~~ — SUPERSEDED BY T3

Plain prose mentions N9 here.

### ~~T5~~ — RETRACTED, kept so it is not re-derived
"""


def run(board, *args, ok=True):
    env = {**os.environ, "AGENT_BOARD": str(board)}
    p = subprocess.run(["python3", str(TOOL), *args], capture_output=True, text=True, env=env)
    assert (p.returncode == 0) == ok, (args, p.returncode, p.stdout, p.stderr)
    assert "Traceback" not in p.stderr, p.stderr
    return p.stdout


def main():
    with tempfile.TemporaryDirectory(prefix="board-") as d:
        b = Path(d) / "AGENT_BOARD.md"
        b.write_text(FIXTURE)
        toc = run(b, "toc")
        assert "not a heading" not in toc, "fenced '#' parsed as heading"
        assert "2       L18-27" in toc, toc            # Q4 chapter spans to the line before next ##
        assert "{SUPERSEDED}" in toc and "{BLOCKER}" in toc and "{OPEN}" in toc, toc
        assert "## not a heading" in run(b, "get", "2"), "fenced content dropped from get"
        shallow = run(b, "get", "3", "--shallow")
        assert "Body cites" not in shallow and "children: 3.1" in shallow, shallow
        # register-only tag resolves; register row carries CURRENT status over heading emoji
        assert "register" in run(b, "tag", "T1")
        r7 = run(b, "tag", "R7")
        assert "closed by T3" in r7 and "defines    3.1" in r7, r7
        # a struck heading never outranks a live one, and is labelled
        assert "{SUPERSEDED}" in run(b, "tag", "T2")
        t5 = [l for l in run(b, "tag", "T5").splitlines() if l.startswith("defines")]
        assert len(t5) == 2 and "live ruling" in t5[0], t5
        assert "cited      3.2" in run(b, "tag", "N9"), "prose-only tag unresolved"
        assert "body       3.1" in run(b, "tag", "O-X-1")
        run(b, "tag", "Z99", ok=False)
        run(b, "get", "9.9", ok=False)
        assert "hit(s)" in run(b, "find", "(inside"), "invalid regex must fall back to literal"
        assert "next free: Q5" in run(b, "tags", "Q")
        refs = run(b, "refs", "3.1")
        assert "T1       → register" in refs and "T2       → 3.2 (SUPERSEDED)" in refs, refs
        assert '"children"' in run(b, "json")
    # the real board parses and every line from the first chapter on is covered
    if REAL.exists():
        out = run(REAL, "toc", "--depth", "1").splitlines()[1:]
        spans = [tuple(map(int, l.split()[1][1:].split("-"))) for l in out]
        for (a, e), (n, _) in zip(spans, spans[1:]):
            assert n == e + 1, f"gap/overlap between L{e} and L{n}"
        assert spans[-1][1] == len(REAL.read_text().splitlines())
    print("board.py: all checks passed")


if __name__ == "__main__":
    main()
