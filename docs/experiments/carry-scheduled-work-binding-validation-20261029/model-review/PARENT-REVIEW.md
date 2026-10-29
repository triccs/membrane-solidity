# Parent review record — 2026-10-29

This note records the parent-reported review and the retained raw observations. It is not a fabricated standalone reviewer transcript.

The parent executed V3 and reported a separate independent review of all 122 snapshot files against Git blob IDs and SHA-256 values, the 2,951,276-byte payload, and exact copied metadata. That review measured 3,497,984 bytes of owned allocation, below the accepted 33 MiB output allowance. The active canonical/source conformance failures were not relabeled.

Retained immutable raw record identities:

- `supervision/result.json`: SHA-256 `1657b4e77300d53eedd86dae8a7ee4e424258c59e6020c506fd15385d0a76bb8`.
- `result.json`: SHA-256 `c66687a2d1aefcc0980b7a0623dd410f35ccab3bd347060b0d9aa7d0d397f035`.

The note author read both records and the actual pinned checker summary. The supervisor records exit 0, pinned-source checker exit 0, conserved inputs, no resource/timeout flag, all owned groups gone and sealed cancellation. The actual checker summary is 87 machines, 1,534 states+transitions, 1,262 CURRENT, 272 ASSUMED, zero warnings, app references unchecked.

Preflight disposition:

1. V1 was never executed. Review rejected its unenforced total-output allowance. Its script and plan are retained as unexecuted preparation history.
2. V2 was launched but refused during input preflight: `/usr/bin/git` is the installed macOS read-only launcher with 77 hard links. No guard phase, source snapshot or checker phase ran; no runtime receipt is claimed for that refusal. The original V2 script and plan are retained unchanged. The separate parent reproduction log is retained as `preflight-history/V2-parent-reproduction.log`; it is a reproduction, not an initial-run receipt. Its exact command was the pinned Python with `-I -S -B /private/tmp/run_pinned_machine_review_V2.py --execute`, exit 1 before any guard/snapshot/check phase.
3. V3 permits that exact installed tool role only: `/usr/bin/git`, regular mode `100755`, 119,008 bytes, 77 links, SHA-256 `ff99dc588a41939618815b1c65ea0f3a95a22f1867e7c5d648c5e70ffa6036d1`. It retains no-symlink and before/after identity checks. Owned scripts, inputs and outputs remain strict single-link files. Actual V2-to-V3 diffs record the change.

V3 retains the 32 MiB regular source cap, 40 MiB memory-only tar cap, bounded outputs below the 33 MiB reserve, original 1.5 GiB Data floor, mutex and resource/deadline guard. The source compatibility result does not authorize API restoration, change economics, prove runtime behavior or resolve active conformance failures.
