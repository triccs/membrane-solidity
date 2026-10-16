# QA — deepen-prompt plugin (v1.0.0, 2026-10-16)

History: built as a repo skill in membrane-solidity (`.claude/skills/deepen-prompt`
+ `.claude/hooks/deepen-prompt.py`, QA'd and stamped 2026-10-16, commit
c2b1fd85). Same day the user asked for it to be global, so it became this
plugin. The repo-level skill, hook and settings registration were removed in
the same change, which leaves one source and no double reminder. The repo
skill-QA gate (`scripts/check-skill-qa.py`) covers `.claude/skills/` only. This
file is the QA record for the plugin. CI runs `tests/test_hook.py`.

## 1. Triggers
Should load (hook reminder present, or explicit words):
- "Create a state machine for all of membrane-solidity and membrane-app" (hook)
- "this should be a global skill, not just in membrane-solidity" (hook)
- "deepen this prompt before you start"
- "what would a top professional do here that I'm not asking for?"
- "how would we know this result is right without trusting you?"

Should NOT load:
- "yes" / "push it" (hook: fewer than 4 words)
- "/code-review high" (hook: slash command)
- "raw: run the tests" (hook: opt-out)
- a sub-agent hand-back (hook: envelope prefix)
- a request to rewrite wording only, or to judge whether a finished claim is verified

## 2. Dry run (SKILL.md steps done literally; ground truth by other means)
| Prompt | Skill output | Ground truth | |
|---|---|---|---|
| State machine of both repos, with assumed states | Four answers + rewrite in `specs/state-machine/STATE_MACHINE.md`. External check = `scripts/state-machine.py check` | Check passes `--strict --app` (85 machines, 1486 items). Seeded audit of 30 items: 19 correct, 10 imprecise, 1 wrong, all fixed | ✓ |
| "What is the config-change timelock, and can governance shorten it?" | Start from `contracts/lib/AccessControl.sol` + `Constants.sol`, not a skill. Check = grep the constants and `_govOrTimelock` call sites | 14 days + 2 days. `_govOrTimelock` has no call site. Also surfaced "THE TIMELOCK DIES WITH THE OWNER", which contradicts a repo skill | ✓ |
| "Make it a global skill" | Check = the hook fires from a directory outside any repo, and does not fire for `raw:` | See section 3, end-to-end rows | ✓ |
| "Run the Transmuter tests" | Skip rule: one mechanical action. Step 4 (`which <tool>`) would catch the missing forge | `which forge` → nothing in the cloud container | ✓ |

## 3. Tool edges
| Case | Result |
|---|---|
| `tests/test_hook.py` cases: real prompt, whitespace, unicode, `raw:` (any case, leading space), `/command`, 3 vs 4 words, 4 envelope prefixes and a mid-prompt marker, `DEEPEN_PROMPT=off`/` OFF `/`on`, 7 malformed stdin payloads, closed stdout | all pass, exit 0, empty stderr |
| Clone path with an apostrophe (`it's other-clone`) | test passes, hook output correct |
| `claude plugin validate --strict` on the plugin and on the repo-root marketplace | both pass |
| `claude plugin details` after a user-scope install | 1 skill, 1 UserPromptSubmit hook, ~261 always-on tokens |
| End-to-end: headless `claude -p` in a scratch dir outside any repo | init lists plugin `deepen-prompt`, skill `deepen-prompt:deepen-prompt`. The reminder is in the transcript. The model answers "YES" to "did a reminder tell you to load deepen-prompt?" |
| End-to-end negative control: same, prompt prefixed `raw:` | no reminder in the transcript. The model answers "NO" |

## 4. Negative controls (mutants made with sed on a copy, run against `tests/test_hook.py`)
Rerun after the move to the plugin layout: 12 of 12 killed.
- MIN_WORDS 4→3; `<` → `<=`
- opt-out case-sensitive; slash exemption dropped; no `.strip()`
- envelope exemption dropped; env opt-out broken
- dict guard dropped; str guard dropped; wrong hookEventName
- the reminder names the wrong skill (`deepen-prompt` instead of `deepen-prompt:deepen-prompt`)
- `hooks.json` with `CLAUDE_PROJECT_DIR` instead of `CLAUDE_PLUGIN_ROOT`

From the repo-skill pass: dropping the empty-text guard was an equivalent
mutant, so the guard was removed. Dropping the SIGPIPE devnull redirect is
equivalent on Python 3.13. The redirect stays, per the Python SIGPIPE docs.

## 5. Claims checked
- Hook: MIN_WORDS=4, `raw:`, `/`, envelope list, `DEEPEN_PROMPT=off` (read in `hooks/deepen-prompt.py`).
- `hooks/hooks.json` registers UserPromptSubmit with `${CLAUDE_PLUGIN_ROOT}` (asserted by the test).
- The skill that the reminder names exists (asserted by the test).
- The install commands in README.md: `claude plugin marketplace add <folder>` and
  `claude plugin install deepen-prompt@triccs-tools --scope user` ran here.
  Installing from GitHub (`--marketplace triccs/membrane-solidity`) reads the
  default branch, so it works once this change is on master. Before the merge,
  installing from the branch URL ran in a cloud container: `claude plugin
  marketplace add "https://github.com/triccs/membrane-solidity.git#claude/amazing-noether-v857ej"
  --sparse .claude-plugin plugins`, then install. The plugin was enabled at user
  scope. So a cloud setup script can reach the private repo.

## 6. Controlled English
`python3 scripts/check-ste.py plugins/deepen-prompt/skills/deepen-prompt/SKILL.md` passes.

## Defects found during QA (and repaired)
1. The hook fired on a sub-agent hand-back. Fixed with the envelope exemption.
2. Five test gaps (survivors). Fixed with new cases.
3. A redundant empty-text guard. Removed.
4. The catch-all handler hid guard bugs from the test. It now writes one stderr line, and the test asserts empty stderr.
5. The session did not get the reminder after its working directory left the
   repo. That was the repo-scope limit, and the reason for the move to a plugin.

## Known limits (accepted)
- The hook is a reminder. The agent decides to apply the procedure.
- Hooks load at session start. A session that is already open does not pick up the install.
- Cloud containers start fresh. They need the setup-script lines in README.md, or the account-level plugin settings.
- Envelope prefixes are a heuristic. Only `<agent-message` / "Another Claude session sent a message" was observed live.
- A real task under 4 words is not reminded. The user can say "deepen this".

## v1.1.0 (2026-10-16): repo copies and one reminder per prompt

The user asked for the skill in membrane-solidity and membrane-app as repo
skills, as well as the plugin. Repo skills and repo hooks load in cloud
sessions without an account step.

- membrane-solidity: `.claude/skills/deepen-prompt/SKILL.md` is a symlink to
  this plugin's SKILL.md, and `.claude/settings.json` runs this plugin's hook
  script. One source.
- membrane-app: a marked copy of the SKILL.md and the hook script.
- Dedupe: with the plugin and a repo copy, two hook runs see the same prompt.
  Each run claims a marker for (session, prompt) with `O_CREAT | O_EXCL`. Only
  the creator prints. A claim older than 10 s does not count. If the marker
  folder cannot be written, the hook prints.
- Tests added: second run silent; another session or prompt fires; an aged
  claim fires; 4 concurrent runs print exactly once; an unwritable folder fires.
- Mutants (all killed): dedupe off, non-atomic create, session left out of the
  key, claims never expire, TTL 0, unwritable folder suppresses.
- End-to-end in membrane-solidity, headless, plugin installed AND repo hook:
  with the plugin cache at v1.0.0 (no dedupe), 2 reminders. That is the
  version-skew case, and it is why the version is now 1.1.0. With both copies
  current: 2 hook runs, 1 reminder, and the model counted 1. Init listed both
  `deepen-prompt` (repo, through the symlink) and `deepen-prompt:deepen-prompt`.
- Known limit: a machine with the plugin still at v1.0.0 shows 2 reminders in a
  repo that has a copy, until `claude plugin update deepen-prompt@triccs-tools`.
