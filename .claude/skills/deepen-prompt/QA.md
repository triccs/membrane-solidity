---
skill: deepen-prompt
qa_date: 2026-10-17
verdict: PASS
covers:
  - .claude/skills/deepen-prompt/SKILL.md: 147dc017b389e1ffe2b7d3107fa18d6fbd0f53dc5017e026cd6ff1ea99f2472f
  - plugins/deepen-prompt/hooks/deepen-prompt.py: 8f87b9a80e6830c07e91a23f34e95286160e7cc82e9e63be0b74bba99253c8a8
  - plugins/deepen-prompt/tests/test_hook.py: 54efe5d9b670ac4e82d00f11bcbbc32fbc1b9cf8cdfe0e9a8029d56bfc1c5ffb
---

# QA — deepen-prompt (repo copy of the plugin skill)

The skill text lives in the plugin: `plugins/deepen-prompt/skills/deepen-prompt/SKILL.md`.
`.claude/skills/deepen-prompt/SKILL.md` and `.agents/skills/deepen-prompt/SKILL.md` are
symlinks to it, so there is one source. `.claude/settings.json` runs the plugin's hook
script for UserPromptSubmit. The full QA pass is `plugins/deepen-prompt/QA.md`
(sections 1–6 for v1.0.0, the v1.1.0 section for the repo copy and the dedupe, and
the v1.2.0 section for the oracle research step and its `claude plugin eval` A/B:
score 0.87 vs 0.43 for v1.1; traced source reads 8/9 vs 0/9).

## Checks for the repo copy
- The symlinked SKILL.md loads: a headless session in this repo listed skill
  `deepen-prompt` in its init event.
- The repo hook fires: the same session got the reminder from
  `${CLAUDE_PROJECT_DIR}/plugins/deepen-prompt/hooks/deepen-prompt.py`.
- One reminder with the plugin also installed: 2 hook runs, 1 reminder.
- `python3 scripts/check-ste.py` passes with the skill in scope (4 texts), v1.2 text included.
- The gate hashes the symlink target, so an edit to the plugin SKILL.md makes this record stale. That is intended.

## Known limits
- See `plugins/deepen-prompt/QA.md`, "Known limit" (plugin v1.0.0 still installed shows 2 reminders).
