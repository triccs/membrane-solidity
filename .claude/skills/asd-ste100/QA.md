---
skill: asd-ste100
qa_date: 2026-10-02
verdict: PASS
covers:
  - .claude/skills/asd-ste100/SKILL.md: 406626aa8b9a534d15b59eb8c8f4d151a7e339984b604c1df697f3a310fa3ddd
  - .claude/skills/asd-ste100/scripts/ste-lint.py: e9166793b7165ed2d6039946d7c0bdcc5e11bf8d82719bb866324ff12efb603f
  - .claude/skills/asd-ste100/PATCHES.md: 1bfcafe657188230f33ced0313c2ba927ed6ff71954f1e0060f60a2a34e80fdb
---

# QA — asd-ste100 (vendored)

Source: github.com/danyuchn/asd-ste100-skill @ `7d4a135a` (2026-09-08), MIT.
Every vendored file was read in full before commit. The linter is stdlib only.
It makes no network calls and writes no files.

## 1. Triggers
Should load: "rewrite this so an agent cannot misread it", "STE100 this
section", "simplify this tool description", the check-ste CI failure, step 6
of skill-qa. Should NOT: "which doc owns X" (membrane-docs-and-writing),
marketing copy. Overlap with `membrane-docs-and-writing`: that skill owns
WHICH doc and house conventions. This skill owns sentence-level rewrites. Both
load for agent-facing docs. Its pointer to the glossary is in §3.

## 2. Dry run (real repo text)
| Text | Result | Check |
|---|---|---|
| AGENT_BOARD.md START HERE | 21 violations → 0 | Each ruling row re-read against its source chapter. Meaning unchanged. Hedges kept ("likely moot"). |
| agent-board SKILL.md | 20 → 0 | Dry run of that skill repeated: 5/5 answers unchanged |
| skill-qa SKILL.md | 13 → 0 | Pass steps unchanged in content, now 9 steps |

## 3. Tool edges (`scripts/ste-lint.py`)
| Case | Before | After local patch |
|---|---|---|
| empty stdin | clean, rc 0 | same |
| missing file | FileNotFoundError traceback | message, rc 2 |
| `--baseline` with no value / `x` | IndexError / ValueError | message, rc 2 |
| `\| head` | BrokenPipeError | clean |
| unicode | ok | ok |
`--selftest` passes after the patches. It runs in CI.

## 4. Negative controls
Upstream `--selftest` is the fixture suite for `lint()`. The repo-side
mutants are in `skill-qa/QA.md` §5b (they target `check-ste.py`).

## 5. Claims checked
"stdlib-only": imports are json, re, sys. "never flags hedges": selftest
asserts it. "checks sentence length": true per LINE only. See Known limits.

## 6. Controlled English
Vendored text keeps its upstream wording (`VENDORED` in check-ste.py).

## Defects found during QA
1. The sentence-length cap never fires on hard-wrapped Markdown, because the
   linter splits per line. Repaired in `scripts/check-ste.py`. Candidate for
   an upstream issue.
2–4. Three crash edges. Patched locally, listed in PATCHES.md.

## Known limits (accepted)
- The synonym groups are generic verbs. Adjective uses can trigger them,
  e.g. "CORRECT" vs "fix". Accept and reword.
- Passive voice and present perfect are advisory only. The gate ignores them.
- No ASD dictionary (licence). Lexical rules are a direction, not a check.
