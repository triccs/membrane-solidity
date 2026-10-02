---
skill: skill-qa
qa_date: 2026-10-02
verdict: PASS
covers:
  - .claude/skills/skill-qa/SKILL.md: 91b050baff82f3b84cc4a9d6fbbb906a3afb05a68a0e77770ee06d3eb03c95ac
  - scripts/check-skill-qa.py: 7456e90304f9b9ca6c011d95c7dabc1855db55abde4796b3b79e9134bfaa9485
  - scripts/test-skill-qa.py: 1ec60b77aea0ee7876fa646a8764389fa9271a6e020ca5992c77824398126f13
  - scripts/check-ste.py: 7de93b961328492d550110b3b12b3727ad32ee6be589783bcc238d5efc1bde29
  - scripts/test-ste.py: 2bc8e2b80f9f791a26683b9f803d683bb58d79f0897656244d392121bdcc3a45
  - docs/GLOSSARY.md: fba95e7d0be64845b4b98901ff2f3bc961e302754c8f39ee9fec0c3774ecfd63
  - .claude/hooks/check-skill-qa.sh: ad5c0fbbabf7b39df8dd09804dd43306fd514703c959b97483bf9643e6294d8b
---

# QA — skill-qa

## 1. Triggers
Should load: "make a skill for X", "update the agent-board skill", "QA the
skill", the hook's "Skill-QA gate" message, editing scripts/board.py (covered
file). Should NOT: "is this finding verified" (membrane-validation-and-qa),
"run coverage" (diagnostics-and-tooling). Sibling ruling in SKILL.md: a generic
skill-creator writes; this gates; validation-and-qa owns protocol-code evidence.

## 2. Dry run
Applied the pass to `agent-board` (its QA.md is the worked example): found 7
defects + 1 surviving mutant the happy-path check had missed. Applied it to
itself (this file).

## 3. Tool edges — hook (`.claude/hooks/check-skill-qa.sh`)
| Input | Result |
|---|---|
| write to `.claude/skills/agent-board/SKILL.md` | reminder |
| write to `.agents/skills/foo/SKILL.md` | reminder |
| write to `.claude/skills/x/QA.md` | silent (end of pass) |
| write to `contracts/Cdp.sol` | silent |
| write to `scripts/board.py` (covered by a QA.md) | reminder for agent-board |
| non-JSON stdin | silent, exit 0 |
| path containing an apostrophe | exit 0 (payload passed via argv, not interpolated) |
| clone dir not named membrane-solidity | repo root derived from hook path |
Registered in `.claude/settings.json` PostToolUse (valid JSON).

## 4. Negative controls (`scripts/test-skill-qa.py`)
Behaviour cases: fresh PASS ok; no QA.md, FAIL verdict, covered tool edited,
SKILL.md edited, mirror missing, mirror drift, SKILL.md not covered → all red.
Mutants on the gate: hash compare, verdict check, mirror compare, QA.md
existence → all 4 killed.

## 5. Claims checked
"6 defects" in SKILL.md's why-paragraph = the 6 listed in agent-board QA
§Defects 1–6 (7th, status keywords, found later). Grandfather list = the 20
skills present before 2026-10-02 (`ls .claude/skills`). CI step added to
foundry.yml after the swallowed-catch self-test.

## 5b. Controlled-English step (added 2026-10-02, second pass)
New step 6 + `scripts/check-ste.py` (wraps the vendored `ste-lint.py`, adds
`docs/GLOSSARY.md` bans). `scripts/test-ste.py`: 14 behaviour cases.
Mutants on check-ste.py:
| Mutant | Result |
|---|---|
| paragraph flush dropped | **survived** → added "long paragraph before another block" → killed |
| emphasis strip dropped | **survived** → bold-lead case rebuilt to sum > 25 words → killed |
| canonical-term exemption dropped | killed |
| grandfather/vendored skip dropped | killed |
| START HERE end bound dropped | killed |
| upstream hard rules ignored | killed |
Defects found in the gate's first draft: case-insensitive ban flagged the
canonical `CuratorVault` itself; upstream per-line length check never fires
on hard-wrapped Markdown (wrapper joins lines); bold lead-ins glued to the
next sentence.
This SKILL.md itself passes `check-ste.py`.

## 5c. Fork of asd-ste100 (2026-10-02, third pass)
"VENDORED" exemption removed from check-ste.py and from SKILL.md step text.
Forked skills now pass the same gates, with a `FORK.md`. Sentence-length
logic moved from check-ste.py into the linter (mutants: asd-ste100/QA.md §4).
SKILL.md still passes check-ste.

## 6. Self-application
This record; gate run green after stamp.

## Known limits (accepted)
- `--stamp` can be run without doing the pass; the gate proves freshness, not
  diligence. The QA.md body is the reviewable evidence.
- Grandfathered skills are unchecked until next substantive edit.
