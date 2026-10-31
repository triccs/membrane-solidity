# Isolated cleanup-probe retry proposal — REVIEW ONLY, NOT ADOPTED

All semantic and actual OS controls are NOT RUN. Native cases remain 0. Only static AST/source comparison was performed during preparation. No repository, frozen guard/helper/driver/test, historical record, diagnostic, or board file was changed. Do not invoke historical-helper.py as a CLI: its main launches a historical native experiment.

## Narrow candidate

`candidate/monitor.py` copies the original guard SHA256 `07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89` and adds only two lines to the existing `stop_group` null-signal probe handler:

```diff
         except ProcessLookupError:
             return
+        except PermissionError:
+            pass
         time.sleep(0.1)
```

Permission denial is inconclusive. It continues the existing bounded loop; it does not establish process-group absence. Initial SIGTERM errors, existing ProcessLookupError returns, SIGKILL errors, the 5s loop deadline, 0.1s sleep and `proc.wait(timeout=5)` retain their original source and behavior. No other function/constant changes. The existing post-stop real inventory remains the absence check in the driver/test.

`baseline/` contains exact copies of monitor.py, run_pair.py, test_controls.py, historical-helper.py and keccak.py from `/private/tmp/carry-fresh-solc-context-proposal-20261030`. `candidate/` copies the same five files; only monitor.py's two-line change and run_pair.py's single expected monitor SHA literal differ. Original helper and keccak pins remain unchanged. Full actual source delta is `PROPOSED_CHANGE.diff`; original-to-copy mapping, hashes and commands are in `MANIFEST.json`.

Context supplied by the root: diagnostic trace events 7/8/9/11/12/15 report TERM success, poll None, signal-0 EPERM, same-UID/starttime zombie inventory, later poll -15, and empty final inventory. Its original selected control ERROR and native 0 remain recorded in `/private/tmp/carry-cleanup-trace-parent-gd3jp6gi/PARENT_DIAGNOSTIC.json`. This proposal does not overwrite that result or claim every EPERM is the same situation. The diagnostic's observer scheduling confound persists.

## Required review-tool workflow gates (not repository CI)

Root and separate reviewer must read the actual patch first. Then root runs these commands in order, retaining exact stdout/stderr/exit codes in a fresh parent evidence directory. Each Python invocation uses the pinned executable and isolated startup. No helper CLI and no compiler command is part of this workflow.

Static scope and pin gate — expected PASS (preparation report is not a replacement):

```
/opt/homebrew/opt/python@3.14/bin/python3.14 -I -S -B /private/tmp/carry-cleanup-probe-retry-proposal-20261030/check_scope.py
```

Regression against unchanged baseline — expected one unittest ERROR, exit 1, specifically original null-probe PermissionError. A different error is INCONCLUSIVE. This is the exact same test/assertions later used against the candidate:

```
/opt/homebrew/opt/python@3.14/bin/python3.14 -I -S -B /private/tmp/carry-cleanup-probe-retry-proposal-20261030/test_probe_retry.py --guard-path /private/tmp/carry-cleanup-probe-retry-proposal-20261030/baseline/monitor.py RetryRegression.test_eperm_then_esrch_preserves_exact_original_calls
```

Candidate regression plus class detector — expected 9 tests PASS, exit 0:

```
/opt/homebrew/opt/python@3.14/bin/python3.14 -I -S -B /private/tmp/carry-cleanup-probe-retry-proposal-20261030/test_probe_retry.py --guard-path /private/tmp/carry-cleanup-probe-retry-proposal-20261030/candidate/monitor.py
```

The regression checks the exact TERM/poll/probe/sleep/poll/probe sequence and original-call counts on EPERM then ESRCH. The class detector rejects early return on EPERM alone, preserves initial TERM permission denial, pins 50 original loop iterations over the existing five seconds under a deterministic clock, preserves KILL and wait failure paths, rejects unrelated poll/wait permission errors, and preserves initial/probe ESRCH returns. All these tests use synthetic call/clock models and launch no process or signal; they prove modeled semantics only, never actual OS cleanup or native readiness.

This is the local 3-artifact protocol: regression = `RetryRegression`, class detector = `ProbeClassControls`, wiring = this mandatory ordered scope/red/green/actual-OS workflow. No repository CI integration or production adoption is claimed.

Only after static/red/green acceptance, root may run the unchanged four existing real OS controls against candidate copies under actual-resource parent supervision:

```
/opt/homebrew/opt/python@3.14/bin/python3.14 -I -S -B /private/tmp/carry-cleanup-probe-retry-proposal-20261030/candidate/test_controls.py --real-group-liveness -v Controls.test_total_deadline_stops_and_cleans Controls.test_signal_cancellation_cleans Controls.test_sigint_cleans Controls.test_dead_leader_descendant_visible_to_real_group_inventory
```

The corresponding exact baseline control copies are available by replacing only `/candidate/test_controls.py` with `/baseline/test_controls.py`; do not repeat a baseline OS experiment without a new discriminating reason and root authorization. The original four control bodies, 0.1s deadline, 10s sleep, assertions and resource mocks are byte-identical. The candidate's monitor update changes imported cleanup semantics only.

## Actual OS requirements and limits

Root must hold the existing global mutex and use current trusted `guard.execute` / `SampledDeadline` supervision with actual 2GiB aggregate RSS cap, actual 2GiB free-disk floor, 25% prelaunch / 15% live free-RAM thresholds, <=60s total, <=1MiB diagnostic output and <=16MiB total experiment data. Never use these unit tests' existing resource mocks as actual-resource evidence. Do not change their mocked values or deadlines.

Fixture groups use separate sessions. Root must track each launched fixture PID/PGID, UID and starttime, track the dead-leader fixture's descendant group, and sum actual outer plus all fixture-group RSS from the parent OS inventory. An outer-only monitor or kill scope does not cover these nested groups. Root must retain original-call outcomes, failure traces and identity-bound before/after/final real group inventories, and independently verify final outer-group absence and all observer reaping. Missing identity/inventory or residual members fails acceptance. Never infer absence from EPERM or an uncaptured PID's disappearance. Do not signal unrelated/reused identities. No new observational shim or resource harness is supplied here.

The dead-leader/descendant test uses its own explicit cleanup and asserts real inventory. Passing it does not establish that pinned/candidate `stop_group` handles a dead leader, descendant SIGKILL, inaccessible groups, or arbitrary permission boundaries. This change adds no new cleanup policy for those cases. Persistent EPERM follows existing bounded termination/failure behavior; no permission denial is reclassified as verified absence. A candidate OS PASS would be four local control results, not native-driver acceptance. Native cases remain 0 until separately authorized and evidenced.

Estimated semantic run RSS <100MiB and data <1MiB; four controls typically <150MiB and small outputs, but these are unmeasured estimates. Parent bounds are mandatory. No timers, jobs, fixtures, signals, semantic controls, compilers or solvers were started during preparation.
