# Broader native candidate diagnostic — prepared, not executed

Only this README and `run_native_integration.py` are prepared. No source tree,
artifact/cache, configuration query or test has been copied or executed by the
author. Parent must inspect the actual source and test instrumentation before launch.

## Fixed scope and parent command

From any directory, after all other Forge/solc/Anvil work is terminal:

```sh
python3 /private/tmp/carry-full-close-candidate-native-integration-20261016/run_native_integration.py
```

The source template is the untouched
`/private/tmp/carry-full-close-candidate-integration`. `SOURCE_INPUTS.json` must
have SHA-256 `28b3202cc47c6a46ad4ecbe65ba3c96b443ab2ef94d0b5992ec9b257e18d28e0`.
At parent launch, the runner verifies and independently copies exactly 1,445
pinned files: 190 production, 21 tests, 1,231 dependency files, three configs.
The sole production delta is the existing candidate Ledger
`49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13`.
There is no refresh to master/R40, configuration/cap edit, artifact reuse,
hardlinking, or mutation of the old source/results. Each run creates a unique
exclusive `runs/candidate-native-integration-<UUID>/project` with empty out/cache.

The exact old 14-contract integration selector is retained. Offline Forge uses
`-j 1`, seed `0x5c3`, and 256 fuzz cases. It expects 284 outcomes: 212 fixture
family, 34 Ledger, eight equivalence, 12 composition, ten R15Observed (seven
inherited E1), one R15Tracked, seven R22. The newer seven-test maturity invariant
suite is not in this frozen closure. The expectation is recorded separately from
observed pass/fail/skip lines and suite summaries. Zero test exit with a count
mismatch is a runner error. Even 284 passing outcomes are not automatic adoption,
whole-project correctness, artifact authentication, or a gas result.

## Serialized preflight and resource aborts

An advisory exclusive lock at `/private/tmp/carry-foundry-global.lock` spans the
whole invocation. Visible Forge, solc/versioned solc and Anvil processes outside
the owned group cause refusal, before launch and during every monitored phase.
Other tools do not automatically honor this lock. Root must remain the only
operator of heavy jobs. Existing native37 runners use different advisory locks.
No process belonging to another job is terminated.

The operational thresholds are reviewed for this 8-GiB laptop, not protocol policy:

| Signal | Required before each phase | Live abort |
|---|---|---|
| Data free | at least 1.5 GiB | below 1.5 GiB |
| `memory_pressure -Q` system-wide free | at least 25% | below 15% |
| Sum of owned process-group RSS (`ps`, KiB converted to bytes) | no existing owned phase | greater than 2 GiB |

`sysctl hw.memsize` must confirm 8 GiB. Resource probes fail closed on unavailable,
failed, timed-out or unrecognized output. Live monitoring targets 0.2-second
sampling; probe runtime is not hard real-time. The result records sample count,
maximum observed gap, minimum disk/memory-free and peak group RSS. Probes use a
three-second timeout, so a stuck probe can delay fail-closed termination. These
checks cannot guarantee an OOM-free laptop or account for unrelated process
memory except through system-wide free percentage. Parent must assess probe
latency before trusting a large via-IR compilation.

A resource/monitor abort records exit 86 and its reason. Only the owned phase
process group receives SIGTERM, followed after at most five seconds of waiting
by SIGKILL if it remains. Children are monitored even if their Forge leader
exits first. Fresh source copying is also checked between groups of 50 files.
Nothing is deleted on refusal, abort or test failure.

## Effective configuration and input identity

All inherited `FOUNDRY_`/`DAPP_` keys are refused, with key names recorded.
The only added override is `FOUNDRY_DYNAMIC_TEST_LINKING=false`. Three serial
monitored `forge config --json` queries run before testing: frozen copied default,
frozen copied native, current canonical default. Frozen default/native key sets
must match and differ only in dynamic linking true to false. Canonical/frozen
keys must match and differ only, if at all, in remappings. Any other difference
refuses the test rather than rewriting inputs.

A textual transitive import walk starts at every frozen production/test Solidity
file. Each edge must resolve to the same logical relative file under native and
canonical effective remappings. Bytes must match except the explicitly pinned
candidate/original Ledger pair, recorded as the sole allowed variant delta. Every used file must belong to the
pinned manifest. Canonical Ledger is checked against original `fec1a31a...` while
the copied candidate remains pinned. Canonical dependency symlinks may resolve
outside its worktree only for `lib/` logical paths, and still require exact byte
identity to the independently copied pinned file. Contextual remappings and
unsupported import syntax refuse rather than guess. Extra unrelated dependency
files are not whole-project authenticated by this graph. This textual check is
not the compiler's resolver or a machine proof of all possible import behavior.

Source-template, copied source/config and canonical config byte hashes are checked
before/after. Forge, resource-probe executables and the runner have before/after
SHA-256 records. Forge must match pinned
`f5457831a5740157932b8324cb8fd05390941ad23ef0db092acd074f1753bd07`.
These explicit executable hashes do not authenticate a compiler child binary
selected internally by Forge. Artifact/metadata follow-up must retain that scope.

Each receipt directory contains exact config stdout/stderr, import graph,
`launch.json`, test stdout/stderr and `result.json`. Output paths are exclusive.
Failures preserve partial phase logs and primary diagnostics. Test receipts mark
native build mode, actual compiler file-count messages and preprocessor warnings.
A nonzero test exit remains nonzero, with observed counts preserved. Source changes
or zero-exit selection mismatch also stop a successful runner exit. No result sets
an acceptance claim. A source-keccak/metadata/CBOR verifier is a separate follow-up,
not implemented or substituted by this runner.

## Parent instrumentation review before execution

Pure `parse_memory` and `parse_processes` functions can be tested from an external
parent harness by importing the module (no main side effects). Process fixtures
must include the testing process PID. Cover malformed/unavailable probes,
threshold equalities, foreign heavy processes, grouped RSS sums, override refusal,
lock contention, termination of child groups and receipt persistence. Review the
canonical import graph before committing to the expensive test phase. No author
instrumentation tests, Forge/config calls, memory probes, Node or compiler runs
were performed. The only author check is Python AST syntax parsing.

## Cancellation and bounded final parsing (repair of preserved initial epoch)

The parent preserved the initial runner/README as `.initial` files. This revision
adds cooperative SIGTERM and SIGHUP handling. The handler only records a pending
request in guard state and NEVER raises asynchronously or mutates the result
dictionary. Synchronous `check()` calls raise cancellation at safe prelaunch,
copy, config/import and live-monitor checkpoints. The result records the received
signal and a nonzero exit of `128 + signal`. Cleanup cannot be interrupted by
repeated TERM/HUP requests. Previous handlers are restored on invocation exit.
No OS signal mask or pre-exec hook is used. Popen creation retains the scoped
parent deferral and checks pending cancellation after assigning the owned handle.

After validation and owned-group cleanup, the runner confirms those groups are
gone. Only then does `seal()` set `sealed=True` FIRST and freeze pending
cancellation. Pre-cutoff pending cancellation determines the nonzero terminal
exit. Subsequent TERM/HUP signals are intentionally ignored until handlers are
restored because owned work is finished. This cutoff precedes the final result
write, so late signals cannot mutate the terminal report or turn it into a
contradictory cancellation result. An unresolved/unobservable owned group prevents
sealing and forces a nonzero cleanup-error receipt. Parent must investigate it.
SIGKILL and host failure remain outside cooperative guarantees.

`digest` hashes files through 64-KiB reads. `scan_log_streams` consumes binary
streams through bounded readline calls, and `scan_log_paths` opens log files
without loading them whole. The parser caps each line at 64 KiB including its
newline, total parsed bytes at 64 MiB, retained summaries at 256 lines/64 KiB,
and compilation-message count at 256. Invalid UTF-8 also refuses complete parsing.
If a cap is exceeded, counts are explicitly partial, `log_parse_complete=false`,
and a zero-exit test cannot become a successful runner result. Original full log
bytes remain on disk unchanged. A prior test failure, resource abort or
cancellation remains nonzero and retains the parsing qualification. No full-log
join or read_text remains in final counters/summaries/warning parsing.

Parent synthetic checks may call the pure `scan_log_streams` with `io.BytesIO`
and small explicit bounds. Cover mixed stdout/stderr, oversized single lines,
total-byte/summary bounds, invalid UTF-8, partial counters and unchanged raw bytes.
Actual sleeping-child SIGTERM/SIGHUP checks must use the CancellationGuard passed
to `execute` and verify group termination plus a terminal nonzero receipt. Cover
repeated signals during exception-entry/TERM-to-KILL cleanup, synchronous safe
checkpoints, the process-creation window and the documented terminal-write cutoff. Author only parsed
Python syntax; no synthetic, subprocess, resource-probe or compiler tests ran.

Machine shutdown, power loss, SIGKILL of the runner, and uncatchable host failure
are outside cooperative cleanup guarantees. No signal mask or pre-exec hook is
used, including during child creation. Parent must still inspect process state
after any externally forced termination.
