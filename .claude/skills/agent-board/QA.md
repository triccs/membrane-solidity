---
skill: agent-board
qa_date: 2026-10-02
verdict: PASS
covers:
  - .claude/skills/agent-board/SKILL.md: dd23ddbcc1b8154df899874deeea087e69f8b6138a7f9ec8f3e6406af2bbea42
  - scripts/board.py: 3b274cdccd047a51e6afdc40f2c34acfe612a8da1355e77ae1306909dc46d3c3
  - scripts/test-board.py: 65857ba0f8ce809c17e9adef9a2c2acded5b75b625f5cdcb1a7aecef7f52871f
---

# QA — agent-board

## 1. Triggers
Should load: "is R15 still open?", "what did we rule on open fees?", "add a
task to the board", "what's open right now?", "what is T16?", cold session
start. Should NOT: "why was the SwapRouter ABI reverted" (failure-archaeology
first), "run the tests" (run-and-operate), "write a design memo"
(docs-and-writing). Overlap with `membrane-failure-archaeology` on "did we
already try X" — ruled in SKILL.md *Siblings*: archaeology = settled chronicle,
board = live; board wins when newer.

## 2. Dry run (followed SKILL.md literally; ground truth = grep)
| Question | Skill output | Truth | |
|---|---|---|---|
| Is R15 still open? | `tag R15` → register L57 "closed by T3" | L57 | ✓ |
| Open/close fees accepted? | `find open.fee` → 4.16 T16 RULED; `refs` → T14 SUPERSEDED | L1160 "No open fee. No close fee." | ✓ |
| q-racing sink constructor? | `find q-racing` → 4.23 → `get` | L1371 `(transmuter, usdc, treasury)` | ✓ |
| What is rule N14? | `tag N14` → cited 4.23 | L1359 "New rule N14" | ✓ |
| Next free task tag | `tags Q` → Q2 | only Q1 exists | ✓ |
Cold start `get 1` = 97 lines vs 1,376 for the whole board.

## 3. Tool edges
Unknown id → message, exit 1. Unknown tag → message, exit 1. Invalid regex
`(` → literal search, stderr note. `| head` → no BrokenPipe traceback (SIGPIPE
default). `#` inside ``` fences ignored. `AGENT_BOARD=` override works.
Real-board top-level spans are contiguous and end at EOF (asserted in test).

## 4. Negative controls (`scripts/test-board.py`)
| Mutant | Result |
|---|---|
| fence toggle disabled | killed |
| register first-cell match disabled | killed |
| live-before-struck ordering removed | **survived** → added T5 live/struck fixture → killed |
| prose-citation fallback disabled | killed |

## 5. Claims checked
"~1.4k lines" (1,376), START HERE ~100 (97), SYNTHESIS ~900 (893), R15
heading 🔴 vs register "closed by T3" — all true 2026-10-02. Every command in
the Commands block executed.

## 6. Self-application
Q1 entry written with the write protocol; `tag Q1` → register L50 + node 2;
`tags Q` → next free Q2.

## Defects found during QA (all fixed)
1. `tag`/`refs` resolved only heading tags — T1–T4, T10–T12, R3/R4/R12–R14/R16,
   N14, O-GS-* unresolvable. → resolution ladder incl. START HERE register.
2. Struck headings listed as definitions (T16 → `~~T14~~`). → live sorted first, labelled.
3. Heading emoji presented as status though stale (R15). → register row shown first + warning.
4. Invalid regex crashed `find`. → literal fallback.
5. `| head` raised BrokenPipeError. → SIGPIPE default.
6. No test, not in CI. → `scripts/test-board.py` + foundry.yml step.
7. Missing status keywords (RULED/RULINGS/DEAD without emoji). → keyword fallback.

## Known limits (accepted)
- Node ids are positional; SKILL.md says cite tags, not ids.
- `refs` can list a superseded node as a location for a tag bolded in its body
  (e.g. T13 → 4.17); it is labelled SUPERSEDED.
- Register = the START HERE chapter's tables only; a tag registered elsewhere
  resolves via `defines/body/cited`.
