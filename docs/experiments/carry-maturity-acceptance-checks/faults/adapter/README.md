# Eight serial full-close fault observations — PREPARED, NOT EXECUTED

Only parent may launch. No Forge, compiler, Node, Java or controls were executed
by the author; Python AST parsing and read-only source/hash checks only. All80
frozen original/candidate input hashes matched during preparation. No source
copy, mutation, out/cache creation or existing-root edit occurred.

```text
original-positive8 → candidate-positive8 → F01 → F02 → F03 → F04 → F05 → F06
                 independent fresh40-file project per case, no shared outputs
```

## Parent commands (one at a time; stop/review any inconclusive result)

```sh
python3 run_case.py original-positive
python3 run_case.py candidate-positive
python3 run_case.py F01_omit_queue_reset
python3 run_case.py F02_omit_mature_reset
python3 run_case.py F03_wrong_maturity_event
python3 run_case.py F04_restart_grace
python3 run_case.py F05_do_not_coalesce_close_history
python3 run_case.py F06_delete_physical_backing
```

Run from this preparation directory (or use its absolute run_case.py path).
Each case directory is exclusive: an existing case refuses overwrite. Fault
cases require successful original and candidate positive receipts with the same
runner and preparation pins. Never stack faults. The exact substitutions,
patches and resulting Ledger hashes remain pinned in external FAULT_CONTROLS.json;
PINS.json also pins the prior preparation, its full input manifest, Forge,
07915a15 resource guard and reviewed68dd deadline/SIGINT helper. Selected
external paths must remain available; this is a local execution recipe.

The adapter independently copies exactly40 pinned files with exclusive writes,
rejects symlinks via the unchanged inspect helper, checks independent inode
identity, and changes only one Ledger substitution for a fault case. Original
and copied inputs are rehashed afterward. No artifact/cache reuse is performed.
Each project contains37 source files and three byte-identical configs; the
focused native test selection is expected to compile36 sources, excluding the
invariant test. It selects the entire eight-test equivalence contract, offline
-j1, seed0x5c3 and fuzz256. Only FOUNDRY_DYNAMIC_TEST_LINKING=false is added;
inherited Foundry/Dapp overrides are refused. No cap/assertion/config edits.

## Assertion observations, not exit-code kills

A positive requires compiler-success output plus eight exact source-declared
test names passing and Forge exit0. A fault observation requires the same eight
named outcomes, compiler-success output, Forge exit1 and the named detector's
specific assertion reason/values. Fresh source review locates first detectors:

| Control | First line | Expected assertion observation |
|---|---:|---|
| F01 | T246 | Live maturity700 !=0 |
| F02 | T246 | Live maturity700 !=0 (stored mature survives) |
| F03 | T230 | Exact96-byte event payload: first word1 vs0, remaining words0 |
| F04 | T85 | Grace start1036900 !=100 |
| F05 | T66 | Checkpoint count2 !=1 |
| F06 | T237 | `lot array pruned: 0 !=1` |

T is the pinned CarryFullCloseMaturityEquivalence.t.sol. Numeric scientific
annotations may be present; exact values must still match. An unexpected error
representation fails closed as inconclusive for parent diagnosis, without
relaxing detectors. Other selected failures remain in outcomes for parent
review; `expected-assertion-observed` is not a claim that every failure has been
attributed. Compile errors, unrelated failures without the expected detector,
resource abort, cancellation, parse failure and timeout cannot count as a
successful observation. Eight passes under a fault are labeled survived.
There is no mutation percentage or comprehensive AOR/ROR/LOR denominator here.
No selected artifact/metadata/runtime identity verifier is added by this adapter.

## Operational boundary

One case per process, one global exclusive lock. The pinned07915 guard owns
process-group creation, 0.2s resource sampling, 1.5GiB Data floor, memory25%
prelaunch/15% live and RSS2GiB ceiling, fail-closed probes, foreign Forge/solc/
Anvil refusal and TERM→5s→KILL cleanup. The reviewed helper adds record-only
SIGINT and a600s sampled deadline per case (including preparation/monitoring).
Timeout is exit124/inconclusive. Probe, cleanup and final evidence-write latency
can exceed the sampled deadline. No watchdog, inherited signal mask or preexec.

All TERM/HUP/INT requests are deferred to safe checkpoints. Final group absence,
source/tool postchecks and terminal cancellation sealing precede the exclusive
result write. Late post-seal signals are ignored; SIGKILL cannot guarantee a
receipt. Wrapper exit0 means positive-pass or a specific expected assertion
observation; inspect `classification` and raw Forge exit before interpreting it.
Root must review actual raw failures and run controls before relying on tooling.
