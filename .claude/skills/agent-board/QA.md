---
skill: agent-board
qa_date: 2026-10-06
verdict: PASS
covers:
  - .claude/skills/agent-board/SKILL.md: 8ce0147234023019af157833dfdfa51916b149cf18cd0a6582667c2a0bc8ee99
---

# QA — agent-board (pointer, 2026-10-06)

Owner ruling 2026-10-06: all board usage goes to `triccs/membrane-board`. This
pass replaced the full read/write skill with a pointer. The board,
`scripts/board.py` and `scripts/test-board.py` left this repo. The full skill,
the tool and its fixture test live in that repo. The tool there is
byte-identical to the one removed here (`diff` against `origin/master` 32056e97).
The QA of the full skill (2026-10-02) is in git history at 6ad6d140.

## 1. Triggers
Should load: "is R15 still open?", "what did we rule on open fees?", "add a
task to the board", "what's open right now?", "what is T16?", "where is the
board?", cold session start. Should NOT: "why was the SwapRouter ABI reverted"
(`membrane-failure-archaeology` first), "run the tests"
(`membrane-run-and-operate`), "write a design memo" (`membrane-docs-and-writing`).
The description keeps the old trigger phrases. Only the body changed.

## 2. Dry run (followed SKILL.md literally from the clone root; ground truth = grep)
| Question | Skill output | Truth | |
|---|---|---|---|
| Is Q2 open, and where? | `tag Q2` → 5.4 L407 "FIX Q2 … sUSDe cooldown" | `grep -n 'FIX Q2'` → L407 | ✓ |
| What is T16? | `tag T16` → 360.16 RULED "redemption fee only", T14 struck | register row L5293 "T14 → T16" | ✓ |
| Next free task tag? | `tags Q` → Q3 | only Q1, Q2 exist | ✓ |
Step 1 (`git pull --rebase --autostash origin main`) ran clean on the Mac clone.

## 3. Tool edges
The skill ships no tool in this repo. The commands it names were re-run in a
clone with a different directory name (scratchpad `mb-peek`): unknown id →
message, exit 1. Unknown tag → message, exit 1. Invalid regex `(` → literal
search. `toc | head -1` → exit 141 (SIGPIPE), no traceback.

## 4. Negative controls
No tool in this repo, so no fixture test here. `scripts/test-board.py` in
`triccs/membrane-board` passes on the real board. The four mutants of
2026-10-02 apply to the same, unchanged tool.

## 5. Claims checked
- "This repo does not carry the board, board.py or test-board.py" — `git rm` in this change.
- "Git ignores the repo-root symlink" — `/AGENT_BOARD.md` added to `.gitignore` in this change.
- "1,070 entries in a fork" — board chapter "2026-10-05 — BOARD WAS SPLIT IN TWO" (L3).
- Each command in "Read and write" ran as written from the clone root.

## 6. Controlled English
`python3 scripts/check-ste.py` passes (3 texts). `scripts/test-ste.py` passes.
The glossary row for "board" now names the repo.

## 7. Self-application
Q2 (sUSDe cooldown, 2026-10-07 UTC) was written with this procedure:
pull, insert, `tag Q2` resolves, `test-board.py` passes, commit, push
(membrane-board 6aeb140).

## 8. Mirror
`.agents/skills/agent-board/SKILL.md` = `.claude/skills/agent-board/SKILL.md`.

## Known limits (accepted)
- A cloud session without `triccs/membrane-board` attached cannot read the
  board. The skill tells it to ask the user to attach the repo.
- `scripts/check-ste.py` lints the board's START HERE only when a board file
  sits at this repo root. CI has none, so CI no longer lints the board.
