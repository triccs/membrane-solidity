---
name: skill-qa
description: The mandatory QA pass that runs AS PART OF creating or changing any skill in this repo (.claude/skills/*, mirrored to .agents/skills/*) and any script/tool/test a skill relies on — not a later review. Load it the moment you start writing a SKILL.md, and again whenever the check-skill-qa hook fires ("Skill-QA gate: you just changed skill …"). Covers: description/trigger testing, a dry run of the skill on real repo questions with ground truth, tool edge cases, a committed fixture test with negative controls (mutants must die), claim verification, mirror sync, and the hashed QA.md record that CI checks (scripts/check-skill-qa.py). Trigger phrases: "make a skill", "new skill", "update the skill", "add a skill for", "QA the skill", "does the skill work", "skill creation". A skill is not done — and must not be reported done — until this pass is PASS and stamped.
---

# skill-qa — QA is a step of skill creation, not a follow-up

**Rule:** a skill you wrote or changed is unfinished until its `QA.md` says
`verdict: PASS` with fresh hashes. You run this pass in the same session that
writes the skill, *before* telling the user it is done. The
`check-skill-qa.sh` PostToolUse hook reminds you on every skill write; CI
(`scripts/check-skill-qa.py`) fails on a missing or stale record.

Why it exists: the `agent-board` skill (2026-10-02) shipped after a happy-path
check and the first real QA found **6 defects**. Most of its tags didn't
resolve, a struck-through heading outranked the live ruling, headings showed
out-of-date status, an invalid regex crashed it, piping its output errored,
and it had no tests. Its first test also let a mutant survive. Every step
below is there because it caught something.

**Siblings.** A generic skill-authoring skill (e.g. `skill-creator`) helps
you *write* a skill; this one is the repo's acceptance gate and runs alongside
it — load both. Validating protocol *code* claims is `membrane-validation-and-qa`.

## The pass (in order; record each in QA.md)

1. **Trigger test.** Write ≥5 realistic user prompts that SHOULD load the
   skill and ≥3 that should NOT (adjacent jobs owned by sibling skills). Read
   every sibling `description:` and confirm no overlap or say who wins.
   Description = when to load + trigger phrases, not a summary.
2. **Dry run on real tasks — with ground truth.** Follow the SKILL.md
   *literally*, as a cold agent would, on ≥3 real questions from this repo
   (pick ones whose answer you can establish independently, e.g. by grep or
   by reading the source). Record question → what the skill produced →
   correct? Any place you had to improvise is a doc defect.
3. **Tool QA** (if the skill ships or names a script). Run every command on
   real data, then the edges: empty/missing input, unknown id, invalid regex
   or args, unicode, `| head` (SIGPIPE), a path with an apostrophe, a
   different clone directory name. **No tracebacks, ever** — a clear message
   and a non-zero exit.
4. **Fixture test + negative controls.** Commit a stdlib test
   (`scripts/test-<tool>.py`, synthetic fixture, no network, no Foundry) and
   wire it into `.github/workflows/foundry.yml` next to the other self-tests.
   Then mutate each guard/branch you rely on (≥3 mutants, `sed` on a copy) and
   confirm the test goes red for each. **A surviving mutant = a missing case;
   add it and re-run.** Record the mutants and their outcome.
5. **Claim audit.** Every command in the SKILL.md is executed as written;
   every `file:line`, count, or "X does Y" is checked against the source
   today. Date-stamp anything volatile.
6. **Self-application.** If the skill defines a write protocol (house style,
   entry format, tag scheme), apply it once for real and verify with the
   skill's own tooling.
7. **Mirror.** `cp .claude/skills/<n>/SKILL.md .agents/skills/<n>/` — the
   gate fails on any difference.
8. **Record + stamp.** Write `.claude/skills/<n>/QA.md` (template below),
   list every file the skill depends on under `covers:` with `PENDING`, then
   `python3 scripts/check-skill-qa.py --stamp <n>` and
   `python3 scripts/check-skill-qa.py` (must print PASS). Stamp LAST — any
   later edit to a covered file makes the record stale on purpose.

Verdict is PASS only if every step passed; otherwise write `FAIL`, fix the
skill, and redo the affected steps. Never stamp to silence the gate.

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
## 4. Negative controls (mutant → killed/survived → fix)
## 5. Claims checked
## 6. Self-application
## Defects found during QA (and fixed)
## Known limits (accepted, with reason)
```

## Gate mechanics

- `scripts/check-skill-qa.py` — CI gate; `--stamp <name>` re-hashes covers.
- `scripts/test-skill-qa.py` — the gate's own negative controls.
- `.claude/hooks/check-skill-qa.sh` — PostToolUse reminder on writes to
  `.claude|.agents/skills/**` or to any file a QA.md covers (not on QA.md).
- Skills that existed before 2026-10-02 are in `GRANDFATHERED` inside the
  gate. **Never add to that list.** When you substantively change a
  grandfathered skill, QA it and remove it from the list in the same change.
