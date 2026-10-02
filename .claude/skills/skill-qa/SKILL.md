---
name: skill-qa
description: The mandatory QA pass that runs AS PART OF creating or changing any skill in this repo (.claude/skills/*, mirrored to .agents/skills/*) and any script/tool/test a skill relies on — not a later review. Load it the moment you start writing a SKILL.md, and again whenever the check-skill-qa hook fires ("Skill-QA gate: you just changed skill …"). Covers: description/trigger testing, a dry run of the skill on real repo questions with ground truth, tool edge cases, a committed fixture test with negative controls (mutants must die), claim verification, mirror sync, and the hashed QA.md record that CI checks (scripts/check-skill-qa.py). Trigger phrases: "make a skill", "new skill", "update the skill", "add a skill for", "QA the skill", "does the skill work", "skill creation". A skill is not done — and must not be reported done — until this pass is PASS and stamped.
---

# skill-qa — QA is a step of skill creation, not a follow-up

**Rule:** a skill that you write or change is not finished until its `QA.md`
says `verdict: PASS` with current hashes. Do this pass in the same session that
writes the skill. Do it *before* you tell the user that the skill is done. The
`check-skill-qa.sh` PostToolUse hook reminds you on each skill write. CI runs
`scripts/check-skill-qa.py` and fails on a missing or stale record.

Why this skill exists: the `agent-board` skill (2026-10-02) shipped after a
happy-path check only. The first real QA found **6 defects**:

- Most tags did not resolve.
- A struck heading came before the live ruling.
- Headings showed stale status as current.
- An invalid regex crashed the tool.
- Output piped to `head` raised an error.
- There were no tests.

Its first test also let a mutant survive. Each step below exists because it
caught a real defect.

**Siblings.** A generic skill-authoring skill (for example `skill-creator`)
helps you *write* a skill. This skill is the acceptance gate for this repo. Use
both together. `membrane-validation-and-qa` owns evidence for protocol *code*.

## The pass (do the steps in order and record each one in QA.md)

1. **Trigger test.** Write 5 or more realistic user prompts that MUST load the
   skill. Write 3 or more that must NOT load it, because a sibling skill owns
   the job. Read the `description:` of each sibling. Record each overlap and
   which skill wins. The description says when to load the skill and lists
   trigger phrases. It is not a summary.
2. **Dry run on real tasks, with ground truth.** Do the SKILL.md steps
   *literally*, as a cold agent would. Use 3 or more real questions from this
   repo. Pick questions whose answer you can get another way, for example with
   grep or by reading the source. Record each question, the skill output, and
   whether the output is right. A place where you had to improvise is a defect
   in the SKILL.md text.
3. **Tool QA.** Do this step if the skill ships or names a script. Run each
   command on real data. Then run each edge case:
   - empty or missing input
   - an unknown id
   - an invalid regex or invalid arguments
   - unicode
   - output piped to `head` (SIGPIPE)
   - a path that contains an apostrophe
   - a clone directory with a different name

   **A traceback is never acceptable.** Print a clear message and exit non-zero.
4. **Fixture test and negative controls.** Commit a stdlib test
   (`scripts/test-<tool>.py`). It uses a synthetic fixture, no network and no
   Foundry. Add it to the `agent-tooling` job in
   `.github/workflows/foundry.yml`. That job has no Foundry steps, so a red
   Solidity step cannot skip it. Then mutate 3 or more guards or branches that the tool needs.
   Use `sed` on a copy. The test must go red for each mutant. **A surviving
   mutant means a missing test case.** Add the case and run again. Record each
   mutant and its result.
5. **Claim audit.** Run each command in the SKILL.md exactly as written. Check
   each `file:line`, count and "X does Y" against the current source. Put a
   date on each volatile fact.
6. **Controlled English.** Run `python3 scripts/check-ste.py`. It must pass for
   the new SKILL.md. It applies ASD-STE100 structural rules (25-word cap with
   wrapped lines joined, no semicolons, one verb per action) and the names in
   `docs/GLOSSARY.md`. Use the `asd-ste100` skill to rewrite the text. When you
   add a new term, add it to the glossary.
7. **Self-application.** If the skill defines a write procedure (house style,
   entry format, tag scheme), use it once for real. Then check the result with
   the tooling of the skill.
8. **Mirror.** Run `cp .claude/skills/<n>/SKILL.md .agents/skills/<n>/`. The
   gate fails on any difference.
9. **Record and stamp.** Write `.claude/skills/<n>/QA.md` from the template
   below. List each file that the skill depends on under `covers:`, with
   `PENDING`. Then run `python3 scripts/check-skill-qa.py --stamp <n>`. Then run
   `python3 scripts/check-skill-qa.py`. It must print PASS. Stamp LAST. Any
   later edit to a covered file makes the record stale. That is intended.

The verdict is PASS only if every step passed. If a step failed, write `FAIL`.
Then repair the skill and do the affected steps again. Never stamp only to
silence the gate.

## QA.md template

```markdown
---
skill: <name>
qa_date: YYYY-MM-DD
verdict: PASS
covers:
  - .claude/skills/<name>/SKILL.md: PENDING
  - scripts/<tool>.py: PENDING
  - scripts/test-<tool>.py: PENDING
---

# QA — <name>

## 1. Triggers   (should / should-not prompts, sibling overlap ruling)
## 2. Dry run    (question → output → ground truth → ✓/✗)
## 3. Tool edges (case → result)
## 4. Negative controls (mutant → killed/survived → change made)
## 5. Claims checked
## 6. Controlled English (check-ste result, glossary terms added)
## 7. Self-application
## Defects found during QA (and repaired)
## Known limits (accepted, with reason)
```

## Gate mechanics

- `scripts/check-skill-qa.py` is the CI gate. `--stamp <name>` hashes the
  covered files again.
- `scripts/test-skill-qa.py` holds the negative controls of the gate.
- `scripts/check-ste.py` is the controlled-English gate. `scripts/test-ste.py`
  holds its negative controls.
- `.claude/hooks/check-skill-qa.sh` is a PostToolUse reminder. It fires on
  writes to `.claude|.agents/skills/**`, and on writes to any file that a QA.md
  covers. It does not fire on QA.md.
- The skills that existed before 2026-10-02 are in `GRANDFATHERED` inside the
  gate. **Never add a name to that list.** When you make a substantive change
  to a grandfathered skill, do its QA and remove it from the list in the same
  change.
- A skill forked from outside the repo is ours. It passes the same gates as
  any other skill. Record its origin and our changes in a `FORK.md` in the skill
  folder, and keep its licence file.
