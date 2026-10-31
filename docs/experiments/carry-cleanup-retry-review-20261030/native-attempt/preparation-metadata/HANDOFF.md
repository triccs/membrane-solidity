# Retryguard preparation — FINAL REVIEWED INPUTS; native NOT RUN

This is a lean isolated review runner for the three selected cases. FINAL_ROOT_REVIEW.json records completed prerequisites and limits.
The only execution-code selection change is TOOL_PINS.tools.guard: the externally
pinned monitor.py is 28,996 bytes, SHA256
b5d55f0e99f2c84668f8c5de4cac61e47924da14c432576f0c6374f2b42f2a4b.
It adds only `except PermissionError: pass` to the existing five-second null-probe
retry loop. It retains absence checks, TERM/KILL behavior and timers. V2 actual-OS evidence is
retained byte-exact; root and bounded independent qualification review completed.

Original preparation and all 107 files, including history, remain in place at
/private/tmp/carry-proposal-native-review-20261030/preparation. Original manifest
SHA256 remains 30ca01db5b312e93989eda15099024533e7ebb9ee07325e83f5115e29c3a5e9c.
ORIGINAL_TREE_INTEGRITY.json pins every original file; the old tree was compared
before/after new preparation and remained byte-exact. No historical trees or old
control receipts were duplicated. Original prepare_inputs.py was not rerun.

The new driver.py and controls.py are byte-identical to the original freeze:
- driver.py SHA256 6fc72211445350fcf854075a4bd971de22b0db46aa2a1800776889f578bd169c
- controls.py SHA256 312612a33820615f452db663f4d2fd7a50787486a39f98eeab93af434ff6023c

Exactly six selected Solidity origin paths in the three INPUTS.json files now
point at copied leaves in this new directory. All six leaf bytes/SHA256, other
origins, compile inputs, CURRENT_INPUTS and GIT_ROUTE are unchanged. TOOL_PINS
changes only guard path/bytes/SHA256. OLD_NEW_DIFF.json and SELECTED_ORIGIN_DIFF.json
record the explicit semantic differences. No protocol or economic changes exist.

The unchanged driver was run only with --prepare after bootstrapping a manifest.
It authenticated the current dirty source and Git route and recomputed FRESH_PLAN:
54 compiler sources, 1250 full inputs, 1231 library namespace paths, 38 AST tests
across three roots, one selected runtime test per case. New FRESH_PLAN is byte-
identical to the old freeze. INTEGRITY_REPORT.json retains the command/exit/output
and post-preparation index fingerprint. Source HEAD remains
cd819a791590801745df235bc2bb024d2e85f5df on feat/carry-scheduled-work-binding;
the dirty/index freeze is preserved. No source or Git writes were performed.

Expected singleton test: test_PartialNativeClaimRollsBackReceiptsAndProgress.

    baseline       original test + canonical implementation   -> native exit 0
    proposal       exact-error/retry test + canonical impl    -> native exit 0
    proposal-M03   same test + activeDemandId = d.rootId       -> native exit 1

Proposal still requires exact native error assertions plus retry trace fragments;
M03 still requires the exact InvalidPhase() versus NativeRequestNotTerminal(...)
error mismatch. COMMANDS.json retains identical selection/semantics with new
representative execution paths. Actual argv is constructed by driver.command.
FRESH_PLAN's inherited commands are metadata, not the selected runtime entrypoint.

Unchanged lifecycle/resource policy: nonblocking shared
/private/tmp/carry-foundry-global.lock; one heavy job; 600 seconds total including
terminal validation/publication; 2 GiB process-group RSS; 25% prelaunch/15% live RAM;
2 GiB live disk floor plus 512 MiB and source-copy prelaunch headroom. Aggregate
512 MiB and per-log 16 MiB checks are sampled and can overshoot between samples.
The old guard error string still says 1.5 GiB; unchanged driver numerically raises
the live floor to 2 GiB. Cancellation, group-absence checks, pending receipt and
atomic acceptance are unchanged. No new publisher, hooks or adaptation added.

Root-reported prior evidence is referenced in PROVENANCE.json, not rerun here:
9 synthetic candidate controls PASS; baseline expected EPERM ERROR; incorrect-
absence variant FAIL. First four instrumented candidate OS controls ALL PASS, but
/private/tmp/carry-four-os-parent-e_thramn/RESULT.json has INCONCLUSIVE observational
qualification because descendant identity is missing. It does not qualify this
preparation. V2 receipt /private/tmp/carry-four-os-parent-k9p_uh9h/RESULT.json is now retained
with raw summary/trace/unittest output, observer/control sources and parent runner
under evidence/os-v2/. It atomically accepts four-instrumented-candidate-os-controls-
pass / exit 0, four PASS, terminal-preparation elapsed 2.557 seconds, native cases 0, known groups absent.
Root reports complete four leader+descendant identities and observers reaped.
Bounded independent review of the actual record completed. Observer scheduling is
confounded (instrumentation may alter scheduling); this is not whole-unmodified-
timing or native-driver proof. EVIDENCE_SOURCES.json pins origin/bytes/SHA256 for
all retained V2 and parent semantic/class-negative receipts/sources. Root alone
decides final qualification. Failed V1 telemetry and original evidence remain
untouched at their original paths.

Root completed the following prerequisites. Fresh source/resource validation still applies at execution:
1. Run all 17 unchanged preparation controls against this new directory.
2. Run all 9 guard controls against this exact pinned candidate.
3. Independently review and accept the retained V2 actual-OS receipt including
   descendant identity and limited instrumented scope; prior V1 is insufficient.
4. Recheck fresh resources, all pins, current source/dirty/index identity and Git
   route; complete independent review.
5. Update provenance and recompute a reviewed final manifest to include the
   qualification state. The final manifest authenticates reviewed inputs, not native outcomes.
6. Root alone may then decide to invoke --execute once, with the literal final
   manifest SHA256. execution/ must not already exist; no retry/removal authorized.

Root control command (no controls run by preparation author):

    python3 -I -S -B /private/tmp/carry-proposal-native-review-retryguard-20261030/preparation/controls.py

Conditional root execution entrypoint (NOT RUN):

    python3 -I -S -B /private/tmp/carry-proposal-native-review-retryguard-20261030/preparation/driver.py --execute --manifest-sha256 FINAL_REVIEWED_MANIFEST_SHA256

Keep fresh root receipts/wrapper logs outside this manifest-pinned preparation,
use new filenames, retain bounds. --prepare is not a launch step after finalizing
MANIFEST. Missing/nonzero/inconclusive receipt is never acceptance.

DEPENDENCIES.json enumerates actual absolute dependencies and traps. In particular,
coverage_profile.dependencies still authenticates original guard.py through the
old tool manifest even though the driver loads candidate monitor.py. Both old and
new guards must survive. Historical manifest, parser, pure helpers, actual settings
build-info, 1231 library object paths, tools, source and authenticated Git route are
external dependencies. This directory is not self-contained. Historical helper
CLIs must not be invoked as this runner. Preserve all referenced absolute paths.

Preparation-author actions below are historical. Root control results are in FINAL_ROOT_REVIEW.json.
Executed by preparation author: AST syntax parsing, source/pin/integrity metadata assertions, and
new driver --prepare only. NOT RUN: 17 preparation controls, 9 guard controls,
actual OS controls by this author, compiler/native contracts, solvers, archive jobs.
Retained OS receipts were run by root, not this author. Native count
is zero. No signals, deletion, canonical repo, Board, old preparation, or old
history writes occurred. Shared Board synchronization was not attempted under
root's explicit restriction; the preparation-author handoff was local and provisional. Current root qualification is FINAL_ROOT_REVIEW.json.
