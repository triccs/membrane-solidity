# Fresh paired Standard JSON compiler experiment — local review proposal

This packet prepares one original/candidate compiler pair. No compiler, Foundry,
solver, archive, optimization campaign, protocol adoption or production change
is authorized by preparing or reviewing it. Root alone may explicitly launch
after inspecting the actual files and independent review. Preparation and
controls use byte reads and fake Python subprocesses only.

```
original 126 sources ─┬─ same explicit fresh settings ─ solc Standard JSON ─ frozen output
candidate126 sources ┘  one Ledger content substitution                    │
                            compare complete pair / saved objects / +598 ─┘
```

The source root is explicitly frozen in PLAN.json and must remain at
15e9203459bbe7ffb89d8c591ca1821abebac49a. It is never inferred from the shell's
working directory. PREPARATION.json supplies the 126-path import-edge closure,
original SHA-256/byte pins and three configuration pins. Every path is reread
from that worktree. The original source sum must be 2,431,433 bytes. Published
paired-review payloads supply the only candidate Ledger substitution and four
independent saved-object comparators. Compiler source JSON embeds content;
there is no import callback, base-path, URL retrieval or filesystem include.

This is a new controlled invocation. Saved raw metadata supplies Solidity
0.8.28+commit.7893614a, Prague, optimizer enabled/200 runs, viaIR, empty
libraries, IPFS metadata and seven remappings. Metadata-only compilationTarget
is removed. Historical outputSelection, debug settings and expanded optimizer
details were not recovered. Equality with historical output is a hypothesis.
No fallback compiler, EVM setting or optimizer change is permitted.

PLAN.json freezes explicit leaf output selectors for only CuratorCarryLedger
and CuratorIncentiveFacet: ABI, metadata, storageLayout, ir, irOptimized,
methodIdentifiers, creation/runtime object, sourceMap and linkReferences, plus
runtime immutableReferences. All 126 source ASTs are requested separately.
Function debug data, creation immutableReferences and generatedSources are not
requested. Optional debug properties are not completeness requirements.

Output acceptance requires exit zero, parseable duplicate-free JSON, no
compiler severity-error entries, all 126 unique source IDs and source-unit ASTs
matching embedded source paths/byte spans, both exact selected contract keys,
every declared output field, nonempty IR/object/source maps, valid reference
bounds, expected compiler/settings/target metadata, matching ABI metadata and
Keccak-256 identity for each metadata source against embedded input content.
Raw complete stdout, stderr, input hashes and post-pins remain retained.
The JSON reader rejects NaN, Infinity, negative Infinity, floating-point
overflow and numeric-parser ValueError with controlled errors. Finite JSON
numbers remain valid. Comparison equalities and template-byte deltas remain
raw observations until terminal authentication succeeds.
Source-map syntax is checked. Attribution of generated-Yul source IDs is not
claimed without generatedSources. AST analysis is not a semantic equivalence
proof. References do not establish source/type identity. Object templates with
placeholders or immutable slots are not installed runtime.

H1 succeeds when both complete fresh compilations meet those requirements.
An incomplete original stops before candidate. Settings or Prague rejection,
malformed output, bound breach, cancellation or pin drift is INCONCLUSIVE.
H2 separately predicts exact textual object equality, after removing only the
saved artifact's 0x wrapper, for all four creation/runtime pairs. H3 predicts
fresh candidate facet runtime-template bytes minus fresh original equals 598.
A complete pair with different objects or delta REFUTES H2/H3. That result is
valid evidence, not an instrument failure. No source-region, optimizer-cause,
gas, deployment or runtime-behavior claim follows from any result.
Comparison, post-pin verification, final group checks, cancellation sealing
and terminal acceptance all recheck the same paired deadline. A late comparison,
post-pin check or seal cannot produce COMPLETE. Any terminal identity, group,
seal, cancellation or bound failure invalidates dependent hypothesis labels
to INCONCLUSIVE. Raw comparison booleans and byte deltas stay separately
retained and do not become authenticated PASS claims.

Success receipt publication has one explicit acceptance boundary. Terminal
preparation first leaves success unaccepted and cancellation active. The
supervisor serializes a bounded provisional success record to
`RESULT.pending.json`, closes it, and applies the postwrite disk check. A
pending file is never accepted evidence, even if its provisional fields say
COMPLETE or PASS. After staging, the supervisor rechecks pins, owned groups,
aggregate bytes, disk, the shared deadline and cancellation. It seals
cancellation, checks that seal and the deadline, then atomically renames the
pending file to `RESULT.json`. That rename commits acceptance.

Serialization, write, postwrite disk, pin, group, cancellation, deadline or
rename failure removes the pending file and invalidates dependent labels.
If storage permits, the final file instead records INCONCLUSIVE or CANCELLED.
If storage prevents even that failure receipt, there is no accepted success
receipt and the command fails. A failure receipt's own write failure can leave
only failure labels. Pending-file cleanup failure is reported explicitly.

There are no fallible resource/deadline checks after atomic acceptance, and
later console/context-cleanup exceptions do not reverse an accepted application
result into a failing exit. The acceptance eligibility cutoff is the final
deadline/cancellation check immediately before rename. OS scheduling, rename
return and process exit can follow that sampled cutoff. This does not promise
hard real-time return or power-loss durability. `elapsed_seconds` in a success
receipt describes terminal preparation. Receipt I/O is separately covered by
the same deadline checks before acceptance. Failures may overrun during cleanup.

The supervisor imports the pinned historical monitor unchanged. It reuses
memory/process parsing, resource snapshots, process-group termination and
cancellation functions. The old replay main, source Git checks and missing-FIX
logic are not called or disabled. This experiment has its own exact source,
configuration, compiler and package checks; it does not run the old replay.

The resource envelope is a 2 GiB owned compiler-process-group RSS cap, 25%
prelaunch and 15% live free-memory thresholds, and one 600-second monotonic
deadline for the total pair. Monitor probes have their unchanged three-second
timeouts. Sampling/probe/cleanup latency can overshoot the deadline; this is a
sampled stop condition, not an OS-enforced hard real-time limit. Cleanup gets
the monitor's bounded TERM/KILL grace and verifies the owned group is gone.
SIGTERM/HUP use unchanged deferred cancellation; SIGINT is registered with the
unchanged historical helper's install_interrupt function. Every owned group
is checked before cancellation seals. Escaped/daemonized process groups are not claimed to
be covered; the pinned solc is invoked directly without shell wrappers.

The global mutex is /private/tmp/carry-foundry-global.lock. Foreign visible
forge/anvil/solc processes refuse launch or stop the run. Parent environment
variables are discarded; only PATH, LANG, LC_ALL and isolated HOME/TMPDIR are
passed. No DYLD/LD/Python/Foundry/solc override is inherited. Each compiler
reads frozen stdin and has nonblocking stdout/stderr pipes. The supervisor
caps each stdout at 64 MiB and stderr at 8 MiB, each input at 16 MiB, and
aggregate experiment files at 256 MiB. These are experiment bounds, not
protocol-design or general process-memory guarantees.
The aggregate package/TMPDIR byte count is also sampled during quiet execution,
so a child cannot avoid sampling merely by emitting no output. Child temporary
file growth may exceed the cap between samples and is then stopped. This
sampled check is separate from hard per-write and stdout/stderr pipe bounds.

Disk is an aggregate FREE-SPACE FLOOR: at least 2 GiB (1.5 GiB plus 512 MiB
reserve) must remain on the Data volume before/after bounded writes and at
each sampled checkpoint. It is not a 2 GiB experiment-growth allowance.
The unchanged monitor's 1.5 GiB floor remains active underneath this stronger
check. Concurrent unrelated writers can consume free space between checks.
If the floor prevents even a terminal receipt, existing raw outputs remain,
the outer command exits two, and there is no successful-result claim.

Preparation:

1. Read builder, runner, monitor, Keccak helper, frozen settings and controls.
2. Run `python3 -B build_inputs.py` once. It never invokes the compiler.
3. Run `python3 -B test_controls.py`. Every subprocess is fake Python code.
   This mode uses a synthetic single-leader group-liveness oracle.
   Root must also run `python3 -B test_controls.py --real-group-liveness`.
   This second mode uses the saved unmocked pinned ps probe and process parser
   for every real member of the exact launched process groups. Real PIDs and
   PGIDs stay intact. RSS is overridden only in the explicit RSS-limit fixture.
   Memory/disk resource inputs and the deliberate foreign-process row remain
   synthetic fixtures. Real group TERM/KILL signals stay unchanged.
   A ps, parser or signalling failure makes that actual-OS control fail closed.
   Synthetic passes cannot replace that check. The runtime runner never uses
   the synthetic oracle. Parent may run this fake-only suite with elevated
   local observation/signalling permission if the sandbox blocks group checks.
   An actual-mode-only bounded descendant fixture proves that real inventory
   sees a same-group child after its leader exits and that group_gone refuses
   completion. It then cleans up that exact known fixture group with actual
   signals and verifies absence. This separate fixture cleanup does not prove
   that unchanged monitor.stop_group handles dead-leader descendants. Its
   internal group-zero liveness and leader-exit cleanup limitations remain.
4. Root independently runs both control modes and `run_pair.py --plan-sha256 <hash>`.
   Then root runs the same command with `--resource-preflight`. This second
   command acquires the real global lock and samples actual process/RAM/disk
   monitors, without launching a compiler. The preparation author does not
   run this real resource-monitoring mode.
5. A separate nonauthor reviews and attempts to refute the controls/plan.
6. Only root may then explicitly add `--execute --run-name fresh-pair-01`.

The final HANDOFF.json records actual commands, hashes and synthetic outcomes.
The parent must replace `<hash>` with the exact frozen PLAN.json SHA-256,
inspect the files and retain the exact final command and exit status.
Repeated execution requires a unique empty run name. Neither the plan nor
historical pins should be weakened to obtain a run.

Primary field documentation:
[compiler input](https://docs.soliditylang.org/en/v0.8.28/using-the-compiler.html#input-description),
[compiler output](https://docs.soliditylang.org/en/v0.8.28/using-the-compiler.html#output-description),
[metadata](https://docs.soliditylang.org/en/v0.8.28/metadata.html).

Board workflow was read and current carry provenance retrieved. This TMP-only
proposal is not a shared publication. Root owns any canonical/board handoff.
Production code and tests, owner policy, six RED gas targets, unadopted
optimization, inactive Stage 6 and open full formal/production acceptance
remain outside this experiment.
