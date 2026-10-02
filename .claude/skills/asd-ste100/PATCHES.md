# Local patches to the vendored asd-ste100 skill

Upstream: https://github.com/danyuchn/asd-ste100-skill
Pinned commit: `7d4a135a199a5d7447c4886bcd7ffe742a627bc9` (2026-09-08), MIT.

Only `scripts/ste-lint.py` is patched. Each patch is marked
`local patch (membrane-solidity)` in the source.

| Patch | Why |
|---|---|
| `--baseline` with no value or a non-integer exits 2 with a message | It raised `IndexError`/`ValueError` |
| An unreadable path exits 2 with a message | It raised `FileNotFoundError` |
| SIGPIPE set to default | `ste-lint.py FILE \| head` raised `BrokenPipeError` |

Not patched here (handled in `scripts/check-ste.py` instead): the linter
splits sentences per line, so a hard-wrapped sentence never trips the 25-word
cap. The wrapper joins wrapped lines first. Candidate for an upstream issue.

To update: clone upstream at the new commit, copy it over this directory,
re-apply the three patches, run `--selftest`, then re-run skill-qa.
