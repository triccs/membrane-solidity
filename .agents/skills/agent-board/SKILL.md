---
name: agent-board
description: Where AGENT_BOARD.md (the cross-session board of rulings, wrong turns, open defects and open tasks) lives and how to reach it. Since 2026-10-06 the board lives ONLY in the private repo triccs/membrane-board, not in this repo. Load this at session start, before re-deriving or re-proposing anything ("was this ruled?", "did we try X?", "is R15 still open?", "what is T16?"), before filing a finding or task, and when the user says "add to the board", "check the board", "what's open". It sends you to that repo's own agent-board skill, which holds the read and write procedure.
---

# agent-board — the board lives in triccs/membrane-board

Owner ruling 2026-10-06: all board usage goes to the repo `triccs/membrane-board`.
This repo does not carry the board, `scripts/board.py` or `scripts/test-board.py`.
Do not add a board file to this repo. Do not make a second board.

## Reach the board

- **On the Mac.** The clone is `/Users/EBmic/membrane-board`. The paths
  `/Users/EBmic/AGENT_BOARD.md` and `AGENT_BOARD.md` at the root of this repo
  are symlinks to the file in the clone. Git ignores the repo-root symlink.
- **In a cloud session.** Attach `triccs/membrane-board` as a repository. If it
  is not attached, ask the user to attach it. Do not write board text into this
  repo instead.

## Read and write

Follow the `CLAUDE.md` of that repo and its `agent-board` skill
(`.claude/skills/agent-board/SKILL.md` in that repo). Run each command from the
root of the clone. In short:

1. Run `git pull --rebase --autostash origin main`.
2. Read the tree, not the text. Run `python3 scripts/board.py toc --depth 2`.
   Then run `python3 scripts/board.py get <id>` for only the nodes that you need.
3. After a write, `python3 scripts/board.py tag <TAG>` must resolve to your
   node. Then `python3 scripts/test-board.py` must pass.
4. Commit with the message `board: <TAG> <one-line claim>`. Then run
   `git push origin HEAD:main`.
5. If the push is rejected, pull with rebase and push again. Do not force-push.

An edit is shared only after the push. Cloud agents see the copy on GitHub only.

## Why the board moved

Cloud agents could not see the board on the Mac. A board copy in this repo also
diverged from the Mac board. Two live boards lose knowledge. The split of
2026-10-05 left 1,070 entries in a fork.
