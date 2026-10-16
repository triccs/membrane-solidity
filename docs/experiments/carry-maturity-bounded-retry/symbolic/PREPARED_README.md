# Prepared depth-three symbolic attempt (NOT EXECUTED)

Parent review/run only. No Java, Node, Quint, Forge, installation or model execution
was performed by the author. Python AST parsing and streamed file hashes only.

```text
hash-checked 07915a15 guard import → exclusive global lock → resource preflight
       → owned Node process group → cached launcher execs Java in same group
       → group absence + input postchecks → sealed terminal receipt
```

## Parent command

From any directory, with no inherited Foundry/Dapp or Java/Node/Quint overrides:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 /private/tmp/carry-maturity-symbolic-retry-20261016-2c19280a/run_symbolic.py
```

The local adapter calls the unchanged reviewed `execute` and `CancellationGuard`.
It does not copy the 592-line guard, copy source trees, change model domains, run
Forge or claim symbolic success from a process exit alone. Inspect the actual
Quint result/log before accepting a bounded result. Outputs use a fresh UUID
folder, exclusive launch/result/stdout/stderr files and before/after input pins.

`PINNED_INPUTS.json` identifies exact resolved paths, bytes and SHA-256 for Node,
Quint CLI/package/Apalache adapter/config, cached launcher/JAR, JDK executable,
model, reviewed resource guard and download-denial preload. These are selected
tool/input pins, NOT a full Node dependency or JDK/native-library closure.

## Exact invocation and isolation

Node runs the pinned CLI with `verify MODEL --backend=apalache
--apalache-version=0.56.1 --server-endpoint=127.0.0.1:PORT --max-steps=3
--invariant=safety`. Node heap is128MiB; `JVM_ARGS=-Xmx1024m` limits Java heap,
not total native JVM/Z3 memory. Existing guard additionally enforces aggregate
owned-group RSS2GiB, Data1.5GiB, memory25% prelaunch/15% live, sampled at0.2s.
The parent must keep one heavy job; resource probes fail closed. The global
lock is `/private/tmp/carry-foundry-global.lock`.

The minimal child environment fixes `QUINT_HOME=/Users/EBmic/.quint`,
`APALACHE_JAR` to the pinned cache JAR and PATH to the pinned JDK's bin directory
plus `/usr/bin:/bin`. It refuses inherited overrides rather than silently
applying them. Temporary JVM files use the fresh run's tmp directory.

Quint config.js:28-39 resolves that QUINT_HOME and exact version cache path.
Apalache.js:305-311 selects the existing cached launcher; otherwise its
:290-296 download path calls global `fetch`. The five-line `deny_download.cjs`
preload makes every fetch reject, so cache disappearance fails rather than
fetching a replacement. It does not disable localhost HTTP/2 gRPC, and is not an
OS-wide network sandbox or a general transitive-dependency security claim.

A fresh ephemeral localhost port is selected by binding then closing a socket.
This excludes an existing server at selection, but has a close-to-launch race:
another local process could bind it before Quint. Strict backend-server identity
is therefore NOT guaranteed by this recipe; if that race must be excluded,
parent must adjudicate before launch. The wrapper records this qualification.
It rejects visible Java/Apalache/Quint and Forge/solc/Anvil prelaunch processes;
`comm` inventory does not identify every arbitrary Node script by its arguments.

## Child lifecycle source evidence

- Pinned guard:execute starts Node with `start_new_session=True`, records its
  PGID, monitors that group, and on failure/cancellation invokes TERM then KILL
  after five seconds. It refuses a remaining group after the leader exits.
- Quint apalache.js:392-398 calls `spawn(exe,args,{shell:false,stdio})` without
  `detached`; its child inherits the owned group. :401-427 registers parent-exit
  termination but does not supply group-wide cleanup; the reviewed guard does.
- Cached apalache-mc:72 uses `exec java ... -jar ... server --port=PORT`.
  It does not launch a background/daemon group. Java remains the launcher's
  replacement process in the owned group. Actual runtime process behavior still
  requires observation; no runtime attestation is claimed from source inspection.
- TERM/HUP/INT are record-only and handled at safe guard checkpoints. Terminal
  sealing happens only after groups are absent. Post-seal signals are ignored;
  machine/process SIGKILL cannot guarantee terminal receipt persistence.

## Model/CLI scope

Installed cli.js:329-332 declares `--max-steps`; apalache.js:109 forwards it as
checker length. `--length` is not declared and the CLI is strict (:458).
The repository's old run_apalache_all.sh uses the stale spelling; do not use it.
The model already exports init/step/safety. Its amount0..6/time0..12/physical
capacity5/duration4 domains remain unchanged. Depth3 is bounded reachability,
not induction or full coverage of longer expiry/partial traces. Candidate uint
filtering remains a premise, not independent shared-overflow evidence. Backend
support for this model's list/fold operations and actual JDK operability are
unobserved until parent execution.

## Local interrupt/deadline repair (not executed)

The adapter adds SIGINT to the existing guard's record-only handler, saving its
previous handler in `cancellation.previous`; the existing context restores it.
No owned Popen occurs before installation. No imported guard file is changed.

A local snapshot wrapper checks monotonic elapsed time before and after every
resource probe, including monitor-loop probes. At600seconds it raises a local
`SymbolicTimeout`; existing execute exception handling cleans the owned group.
The receipt records `timed_out=true`, `symbolic_outcome=inconclusive`, exit124.
It cannot classify timeout as an invariant failure or verification success.
The cutoff is sampled, not a hard wall: probe/poll latency, TERM→KILL grace and
final hashing/receipt work may extend total wrapper duration beyond600seconds.
No asynchronous alarm or watchdog is installed.

Parent synthetic controls (no heavy process):

```sh
PYTHONDONTWRITEBYTECODE=1 python3 /private/tmp/carry-maturity-symbolic-preparation-20261016/test_symbolic_controls.py -v
```

Five test methods cover actual self SIGINT record/checkpoint/restore, pre-probe
expiry, post-probe expiry, unexpired forwarding and timeout classification.
These controls do not exercise real Node/Java cleanup; parent review/execution
is still required. Prior adapter/README images are preserved with suffix
`.before-interrupt-deadline`. Existing model/tool/preload pins are unchanged.

## Fresh candidate retry epoch (PREPARED, NOT EXECUTED)

This root clones the previous four preparation inputs. ORIGINS.json records
exact before-image origins/hashes and final payload hashes; the previous roots,
failed attempts and frozen imported guard remain untouched. The selected model
is unchanged candidate.qnt, SHA aadd77b68c73a72fb9a11bafc8f513f6f2f1ef92107b3265a6c89982392f4ab8.
The command adds explicit --main=carry_full_close_maturity because the file's
basename differs from its declared module. Domains, safety and depth3 stay
unchanged. The byte-identical download-denial preload is pinned at this new root.

The existing600s total sampled deadline, SIGINT handling, resource thresholds,
global lock, cached tools and Node128MiB/Java1GiB heap limits are unchanged.
A local wrapper records the last successful resource snapshot's owned-group rows
and PGID. It records only after the original probes pass; a probe/resource abort
still propagates unchanged. Rows can be empty after clean shutdown. This is a
sample, not an authentication of every intermediate process or executable.

The receipt preserves raw supervisor error, original resource-abort classification,
underlying Node exit code and final group absence. A post-leader Java residue
may therefore be diagnosed separately later; no exception is suppressed and no
nonzero residue result becomes symbolic success. An old snapshot alone cannot
establish why cleanup was needed. Parent must review actual symbolic logs even
when the wrapper exits0. No automatic symbolic success classification is added.

Prior transformation TS observations: helper phase21 passing = own7 pure controls
plus14 imported scenarios; standalone models add14 passing outcomes, for35 total.
All ten named negative runs failed with QNT508 at expectations. These are TS
controls, not symbolic proof; failed import/effect attempts remain preserved.
