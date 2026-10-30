# Three selected native cases — corrected publication, NATIVE NOT RUN

Supersedes47002ec4 preparation. Complete51files, original manifest and
13-control evidence remain byte-for-byte in history-47002ec4/.
This correction sanitizes Git environment, isolates system/global configuration,
disables replace objects and authenticates physical top-level/worktree/common
routing plus pointer/config hashes. FRESH_PLAN metadata now includes that route.
Compiler-source/config bytes, input substitutions and source epoch are unchanged.

The earlier correction superseded original09a86036 preparation. Complete original23files, original
manifest and seven-control evidence remain byte-for-byte in history-09a86036/.
The correction adapts the pending-write/atomic-rename acceptance pattern from
the pinned prior run_pair.py. Inputs and three-case semantics are unchanged.

Root owns native execution after resource recovery and independent source review.
No canonical source/test/Python13/Board changes, commit/push, compiler, solver,
archive or native-contract jobs were performed. Existing frozen tools/history
were read and never modified. Work is confined to this preparation directory.

Source epoch: cd819a791590801745df235bc2bb024d2e85f5df,
feat/carry-scheduled-work-binding. FRESH_PLAN.json is freshly recomputed using
pinned coverage_profile.plan: recursive imports/remappings,54 actual compiler
sources,1250 full input paths,1231 library namespace paths and38 AST test names.
CURRENT_INPUTS.json also pins dirty state (including unrelated Python13 edit).
TOOL_PINS.json pins existing monitor/deadline/config/Forge/solc/OS tools, current
Python/Git and proposal generation patch tool. MANIFEST.json pins this preparation.

    baseline       original partial test + canonical implementation -> expected PASS
    proposal       exact native error + retry + canonical implementation -> expected PASS
    proposal-M03   same test + activeDemandId=d.rootId -> expected InvalidPhase mismatch/FAIL

Only test_PartialNativeClaimRollsBackReceiptsAndProgress runs. Compiled AST
inventory remains all38 functions across all3 roots. Canonical test was copied,
then patched with exact PROPOSED_TEST.patch inside isolated proposal directories.
M03 changes exactly one occurrence in an isolated library copy. The original
historical M03 partial PASS remains earlier evidence; no unrelated sweep repeats.

Driver: driver.py, narrow adapter over unchanged pinned native_pilot parser,
coverage_profile config/compiler/source/AST/artifact checks, guard.execute and
CancellationGuard, and helper.SampledDeadline. It raises only guard.DISK_FLOOR
from1.5GiB to2GiB in memory, preserving source hash. Guard's inherited textual
error still mentions1.5GiB, but numeric enforcement is2GiB and controls check it.

Safety: one nonblocking shared /private/tmp/carry-foundry-global.lock, one heavy
job, shared600seconds from driver entry through validation/terminal publication,
2GiB process-group RSS,25% prelaunch/15% live RAM,2GiB live disk reserve plus
512MiB and source-copy headroom before each case. Aggregate experiment data has a sampled
512MiB threshold using max(logical,allocated), with sampled16MiB per-log
thresholds. These are sampled checks and can
overshoot between samples; no universal OS sandbox claim follows.

Full-vvvv nested traces are retained only inside bounds. Proposal acceptance
requires unordered trace-fragment presence for NativeRequestNotTerminal(1086400
and setClaimFault(0), plus the exact selected-test and compiled-source checks.
This is not a structural trace proof or an ordering proof. It also requires
all precise test assertions, native exit0 and strict complete singleton outcome.
M03 requires exact-error mismatch InvalidPhase() against that exact native error,
complete singleton FAIL/native exit1, and authenticated actual compiler artifacts.
All artifacts/cache are hashed and rechecked at finalization. Any other mismatch,
missing/partial/resource/drift output stops the experiment as INCONCLUSIVE.

Actual child process groups are stopped by inherited guard on error; terminal
acceptance probes all owned groups absent and seals cancellation after validation.
Success writes only RESULT.pending.json while cancellation remains active.
After write, the driver revalidates pins, groups, source, outputs, sampled bounds
and shared deadline. It then seals cancellation, checks deadline and atomically
renames pending to RESULT.json. No fallible checks follow that acceptance boundary.
Preacceptance failures invalidate classifications and remove pending success.
Receipt failure emits bounded CARRY_PROPOSAL_INCONCLUSIVE through command stderr.
Missing RESULT.json or nonzero wrapper status never constitutes acceptance.
RESULT classification always requires root review; no production/adoption claim.

Seventeen author pure/simulated controls passed in CONTROLS_GIT_FINAL.*.
Four focused provenance controls cover inherited Git redirection/config isolation,
wrong top-level/worktree routes and frozen route-config drift.
The earlier thirteen-control results remain in preserved history.
Six publication controls cover delayed serialization/write, postwrite failure,
cancellation during I/O, rename failure and successful atomic acceptance.
The original seven-control runs remain preserved separately.
They cover exact substitutions/current closure,38-vs1 selection,simulated disk/
RAM/RSS/deadline enforcement,strict parser incompleteness and bounded stderr.
They do NOT establish actual OS resource/group/cancellation enforcement. Root
must review inherited machinery and run appropriate real OS controls separately.

Root commands (replace MANIFEST_SHA with literal final manifest SHA from handoff):

    python3 -I -S -B /private/tmp/carry-proposal-native-review-20261030/preparation/controls.py

Do not redirect root controls over author pinned logs. Use fresh root-owned names.
After independent review and current resource preflight, root alone may invoke:

    python3 -I -S -B /private/tmp/carry-proposal-native-review-20261030/preparation/driver.py --execute --manifest-sha256 MANIFEST_SHA

Capture wrapper stdout/stderr OUTSIDE execution/ with new filenames; keep bounded.
The one execution directory must not already exist. No automatic retry/removal.
COMMANDS.json contains representative argv; actual commands are retained in each
phase/result, rooted at preparation/execution/<case>/project. No historical CLI
is invoked as current. --prepare is preparation-only and rewrites FRESH_PLAN, so
it is not a launch step after freezing the final manifest.

Unresolved blockers: resource recovery needs user-approved cleanup, independent
root source review, and real OS validation. No native/compiler execution result
exists yet. Board was read locally through current bounded register; no Board
sync/publication was attempted under explicit root prohibition of Board changes.

prepare_inputs.py is historical preparation-only generation code. It is not
an execution entrypoint. Current authentication belongs to driver.py identity.
