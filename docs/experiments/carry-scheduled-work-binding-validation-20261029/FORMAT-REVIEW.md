# Retained patch formatting

The full staged `git diff --check` returned 2 with eight whitespace diagnostics in two retained unified-diff records:

- `helper-compile/preparation/keeper-binding-loopback-compile-PREPARED.diff`
- `model-review/preflight-history/runner-V2-TO-V3.diff`

The parent checked every reported line. Each contains exactly one `0x20` byte: the unified-diff context marker for an empty line. These original evidence bytes remain unchanged.

A second staged check excluded only those two exact raw records and returned 0 for the remaining files. No repository formatting setting, CI rule or protocol acceptance gate changed. Active source conformance and remaining formal/integration gates stay open.
