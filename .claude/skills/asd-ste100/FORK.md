# Fork record: asd-ste100

This skill is our own fork. We change it as we need. Do not sync it with
upstream.

- Upstream: https://github.com/danyuchn/asd-ste100-skill
- Forked from: commit `7d4a135a199a5d7447c4886bcd7ffe742a627bc9` (2026-09-08)
- Licence: MIT. Keep `LICENSE`. It holds the upstream copyright notice.

## Changes from upstream

| Date | File | Change | Why |
|---|---|---|---|
| 2026-10-02 | `scripts/ste-lint.py` | long-sentence measures each paragraph or list item whole. Wrapped lines are joined first. | Upstream counted per line. A hard-wrapped sentence never reached the cap. |
| 2026-10-02 | `scripts/ste-lint.py` | Emphasis markers are removed before the sentence split. | A bold lead-in such as `**Read it.** Run it.` was counted as one sentence. |
| 2026-10-02 | `scripts/ste-lint.py` | Text between `<!-- ste-off -->` and `<!-- ste-on -->` is skipped. | A skill that teaches the rules must quote bad examples. |
| 2026-10-02 | `scripts/ste-lint.py` | Bad `--baseline`, an unreadable path and `\| head` exit cleanly. | Each one raised a traceback. |
| 2026-10-02 | `SKILL.md` | Rewritten for this repo, in controlled English. Adds the scope table, glossary, CI gate and fork notes. | The skill must pass its own gate. |

`references/` and `examples/` are upstream text without changes. The gate
does not check them.

## How to change this skill

1. Edit the file.
2. For a linter change, add a case to `selftest()` in `scripts/ste-lint.py`.
3. Add a row to the table above.
4. Run the `skill-qa` pass. Stamp `QA.md`.
