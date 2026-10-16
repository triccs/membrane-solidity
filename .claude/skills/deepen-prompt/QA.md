---
skill: deepen-prompt
qa_date: 2026-10-16
verdict: PASS
covers:
  - .claude/skills/deepen-prompt/SKILL.md: 623a52f5fc6c71528ebd38e7178d7170274faebfae2f1e63e329eaeb68bd33db
  - .claude/hooks/deepen-prompt.py: 1548bc48ae621ca4c9c3a589636994b956aa5734aa0ce8960a58e8ca69b80642
  - scripts/test-deepen-prompt.py: c66b359edada35d17806d448569b0a71d5a59a8c75a9103ade89868666918799
---

# QA — deepen-prompt (2026-10-16)

Origin: a user-supplied meta-prompt ("a deeper version of this task, not a
bigger one", four questions, then rewrite). The user asked for it to run on
every prompt. A skill cannot run itself, so a UserPromptSubmit hook injects a
reminder and the skill holds the procedure. `.claude/settings.json` registers
the hook. It is not in `covers:` (any settings edit would stale this record).
`scripts/test-deepen-prompt.py` asserts the registration in CI instead.

## 1. Triggers
Should load (hook reminder present, or explicit words):
- "Create a state machine for all of membrane-solidity and membrane-app" (hook)
- "Add a governance param for the oracle staleness window" (hook)
- "deepen this prompt before you start"
- "what would a top professional do here that I'm not asking for?"
- "rewrite my prompt so it starts from raw material"
- "how would we know this result is right without trusting you?"

Should NOT load:
- "yes" / "push it" (hook: fewer than 4 words)
- "/code-review high" (hook: slash command)
- "raw: run the tests" (hook: opt-out)
- a sub-agent hand-back (hook: envelope prefix; found live, see defects)
- "is this finding verified?" → `membrane-research-methodology` owns the evidence bar
- "rewrite this skill step in controlled English" → `asd-ste100` owns wording

Overlap ruling: deepen-prompt deepens the TASK (scope, sources, checks) before
work starts. `asd-ste100` rewrites WORDING. `membrane-research-methodology`
judges a CLAIM after the work. When the hook fires on a prompt that a sibling
owns, deepen first, then the sibling does the work.

## 2. Dry run (SKILL.md steps done literally; ground truth by other means)
| Prompt | Skill output | Ground truth | |
|---|---|---|---|
| State machine of both repos, with assumed states | Four answers + rewrite in `specs/state-machine/STATE_MACHINE.md`. External check = `scripts/state-machine.py check` | Check passes `--strict --app` (85 machines, 1486 items). Independent seeded audit of 30 items: 19 correct, 10 imprecise, 1 wrong, all 11 fixed | ✓ |
| "What is the config-change timelock, and can governance shorten it?" | Step 3 says start from `contracts/lib/AccessControl.sol` + `Constants.sol`, not the config-flags skill. Step 5 check = grep the constants and the `_govOrTimelock` call sites | `DEFAULT_TIMELOCK_REQUEST_S = 14 days`, `EXECUTE_S = 2 days` (Constants.sol). `_govOrTimelock` has no call site, so governance cannot shorten it. Deepening also surfaced "THE TIMELOCK DIES WITH THE OWNER" (AccessControl.sol), which contradicts config-and-flags SKILL.md ("governed only by onlyGovernance + timelocked config changes") | ✓ |
| "Run the Transmuter tests" | Skip rule: one mechanical action. Step 4 rule (`which <tool>`) would have caught that forge is absent | `which forge` → nothing in this cloud container | ✓ |
| A sub-agent hand-back message | Hook fired (defect). After the fix the next hand-back arrived with no reminder | Observed live in this session | ✓ after fix |

## 3. Tool edges (`.claude/hooks/deepen-prompt.py`)
| Case | Result |
|---|---|
| Real task prompt, leading whitespace, unicode + emoji | reminder JSON, exit 0 |
| `raw:` / `RAW:` / `  raw:` prefix; `raw:` mid-prompt | silent / silent / silent / fires |
| `/command` with 7 words; `\n/command` | silent |
| 4 words / 3 words | fires / silent |
| `<agent-message`, "Another Claude session sent a message", `<task-notification`, `<wake ` prefixes; marker mid-prompt | silent; fires |
| `DEEPEN_PROMPT=off` / ` OFF ` / `on` | silent / silent / fires |
| stdin empty, `not json`, `[]`, `null`, `{"prompt": 5}`, no prompt key, invalid UTF-8 | silent, exit 0, empty stderr |
| stdout reader closed (SIGPIPE) | exit 0, empty stderr |
| Repo path with an apostrophe, other clone name | hook uses `${CLAUDE_PROJECT_DIR}` quoted; test resolves paths from its own location |

A traceback never reaches the user: an unexpected exception prints one
`deepen-prompt hook: internal error:` line to stderr and exits 0.

## 4. Negative controls (`scripts/test-deepen-prompt.py`, mutants made with sed on a copy)
| Mutant | Result |
|---|---|
| MIN_WORDS 4→3; `<` → `<=` | killed, killed |
| opt-out case-sensitive; drop slash exemption; no `.strip()` | killed ×3 (slash + strip needed new cases) |
| env opt-out broken; env not normalised | killed ×2 |
| drop JSON decode guard; drop dict guard; drop str guard | killed ×3 (needed the stderr-empty assertion) |
| wrong hookEventName | killed |
| drop envelope exemption; drop `<agent-message`; drop `<task-notification`; prefix → anywhere | killed ×4 |
| drop empty-text guard | survived → guard was redundant (`"".split()` has 0 words); guard removed |
| drop the SIGPIPE devnull redirect | survived → equivalent on Python 3.13 (buffer discarded after failed flush); kept per the Python SIGPIPE docs for other versions |

## 5. Claims checked
- Hook path, MIN_WORDS=4, `raw:`, `/`, envelope list, `DEEPEN_PROMPT=off`: read in the hook source.
- Registration under `UserPromptSubmit` in `.claude/settings.json`: asserted by the test.
- CI: `agent-tooling` job runs `python3 scripts/test-deepen-prompt.py` (`.github/workflows/foundry.yml`).
- "Check with `which <tool>`": `which forge quint lean halmos certoraRun slither` → none in the cloud container (2026-10-16).
- Raw-vs-digested table paths exist: `contracts/`, `script/`, `specs/quint/`, `specs/lean/`, `specs/verbose/`, `.claude/skills/`.

## 6. Controlled English
`python3 scripts/check-ste.py` passes. The verbatim user quote is inside a
`ste-off` region (a quotation cannot be rewritten). No new glossary terms.

## 7. Self-application
The state-machine task ran this procedure for real. The four answers and the
rewritten prompt are in `specs/state-machine/STATE_MACHINE.md`. Answer 4
produced `scripts/state-machine.py` and its negative controls
(`scripts/test-state-machine.py`). The external check found what the author
could not: 11 defects in a 30-item sample.

## 8. Mirror
`.agents/skills/deepen-prompt/SKILL.md` = `.claude/skills/deepen-prompt/SKILL.md`.

## Defects found during QA (and repaired)
1. The hook fired on a sub-agent hand-back (the harness delivers it through
   UserPromptSubmit). Added the envelope exemption, its tests and a SKILL.md line.
2. Five test gaps (survivors in step 4). Added cases.
3. A redundant empty-text guard. Removed.
4. The catch-all exception handler hid guard bugs from the test. It now writes
   one stderr line, and the test asserts empty stderr.

## Known limits (accepted)
- The hook is a reminder. The agent decides to apply the procedure. It cannot be enforced.
- Hooks load at session start. Sessions already open before this change do not run it.
- The envelope list is matched by prefix. Only `<agent-message` / "Another
  Claude session sent a message" was observed live. The other prefixes come
  from the harness formats seen in this session.
- A short prompt (< 4 words) that is a real task, e.g. "audit Cdp.liquidate", is not reminded. The user can say "deepen this".
