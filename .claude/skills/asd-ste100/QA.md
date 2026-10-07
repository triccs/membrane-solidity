---
skill: asd-ste100
qa_date: 2026-10-06
verdict: PASS
covers:
  - .claude/skills/asd-ste100/SKILL.md: ac3ef284ca643b46a61b5f6662696059999db2775ce3bc779728660a5324e94c
  - .claude/skills/asd-ste100/scripts/ste-lint.py: 7a605411432334322cb1b0973cfc7d10a8bf356445250edf648feff5e1dff99b
  - .claude/skills/asd-ste100/FORK.md: 0181a422d5cf2b46c4a825f3d855746bcbbdccd18b9aaf666bbc6e4f7af01329
  - scripts/check-ste.py: 7de93b961328492d550110b3b12b3727ad32ee6be589783bcc238d5efc1bde29
  - scripts/test-ste.py: 2bc8e2b80f9f791a26683b9f803d683bb58d79f0897656244d392121bdcc3a45
  - docs/GLOSSARY.md: 107ef2a7ecae5db3326c5c5a6f6f2ead7dcdc489bdf0b9544649db10152910d3
---

# QA — asd-ste100 (repo-owned fork)

Forked from danyuchn/asd-ste100-skill @ `7d4a135` (MIT). Every upstream file
was read in full before the first commit. `FORK.md` lists our changes.

## 1. Triggers
Must load: "rewrite this so an agent cannot misread it", "STE100 this
section", "check-ste failed in CI", step 6 of skill-qa, "simplify this tool
description". Must NOT load: "which doc owns X" (membrane-docs-and-writing),
"write a design memo" (docs-and-writing, STE-flavored at most), marketing copy.
Overlap with `membrane-docs-and-writing`: that skill owns which doc and house
conventions. This skill owns sentence-level rewrites and the linter. Both load
for agent-facing docs. docs-and-writing §3 points here.

## 2. Dry run (real repo text, fork linter vs upstream linter)
| Text | Upstream long-sentence | Fork long-sentence |
|---|---|---|
| `membrane-run-and-operate/SKILL.md` | 0 | 18 |
| board node 2 (Q1 chapter) | 0 | 4 |
| `docs/GLOSSARY.md` | 0 | 0 (0 violations total) |
The upstream count of 0 is the defect: those files are hard-wrapped.
The skill rewrote its own SKILL.md from 39 violations to 0 on the first pass.
Hedges kept. No new facts added.

## 3. Tool edges (`scripts/ste-lint.py`)
| Case | Result |
|---|---|
| missing file | message, rc 2 |
| `--baseline` with no value | message, rc 2 |
| `\| head` | clean |
| empty stdin | 0 violations, rc 0 |
| ste-off region | skipped, line numbers kept (selftest) |

## 4. Negative controls
Linter `--selftest` has 5 new fork cases. Mutants on the fork code:
| Mutant | Result |
|---|---|
| prose unit not flushed at a block boundary | killed |
| emphasis strip removed | killed |
| ste-off lines not blanked | killed |
| ste-on does not end the region | killed |
| table cells not measured | killed |
| joined prose units not measured | killed |
| check-ste glossary ignores ste-off | killed |
`scripts/test-ste.py`: 16 cases, incl. "asd-ste100 is no longer exempt",
"ste-off skips glossary", "text after ste-on is checked again".

## 5. Claims checked
Each command in SKILL.md was run as written. The hard and advisory rule lists
match `RULES` and `_long_finding` in the linter. The synonym groups listed
name one word from each of the 10 `SYNONYM_GROUPS` (the word we prefer, e.g. "remove" from delete/remove/erase). The scope table matches
`scope()` in check-ste.py.

## 6. Controlled English
SKILL.md passes `scripts/check-ste.py`. The skill is no longer exempt.

## 7. Self-application
The skill was used to rewrite its own SKILL.md (39 → 0).

## Defects found during QA
1. Upstream sentence-length check never fired on hard-wrapped Markdown. Fixed
   in the linter.
2. Bold lead-ins were glued to the next sentence. Fixed.
3. Three crash edges. Fixed.
4. A skill that teaches the rules could not quote bad examples without failing
   its own gate. Added ste-off regions.

## Known limits (accepted)
- Synonym groups are generic verbs. An adjective use can trigger them
  ("correct" vs "fix"). Reword.
- Passive voice and present perfect stay advisory.
- No ASD dictionary (licence). Lexical rules are advice only.
- `references/` and `examples/` are upstream text and are not gated.

## Re-QA 2026-10-06 (glossary meaning-column edit only)
Owner ruling 2026-10-06 moved the board to `triccs/membrane-board`. Two
`docs/GLOSSARY.md` rows changed in the Meaning column only: "board" now names
that repo, and "quadratic voting" cites board task Q3 (it was Q1 on the old
board copy here). The "Do not write" column is unchanged, so no ban changed.
Re-ran: `ste-lint.py --selftest`, `scripts/test-ste.py` (all negative controls
behave), `scripts/check-ste.py` (3 texts pass), `scripts/test-skill-qa.py`.
All pass. Same verdict.
