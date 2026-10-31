# Missing cleanup telemetry — PREPARED, NOT RUN

This diagnostic selects exactly the existing `Controls.test_total_deadline_stops_and_cleans` in real-group-liveness mode. It imports the original files unchanged, including the existing 0.1s deadline, 10s sleep, resource mocks, assertions and teardown. No compiler/native cases are selected. No source/board/frozen record is changed.

Parent-only command, after independent review and under the existing global mutex and current `guard.execute` / `SampledDeadline` actual-resource supervision:

```
/opt/homebrew/opt/python@3.14/bin/python3.14 -B /private/tmp/carry-cleanup-probe-trace-20261030-review1/observe.py --real-group-liveness Controls.test_total_deadline_stops_and_cleans
```

Parent must enforce 60s total, actual 2GiB aggregate group RSS, actual 2GiB disk floor, 25% prelaunch / 15% live free RAM, total diagnostic files <=1MiB, total run data <=16MiB. This script does not replace that supervision or create another resource harness. Do not run if those constraints cannot be enforced using the existing guard. The selected original control retains its original synthetic resource mocks; those mocks do not supply parent resource acceptance.

Finish criterion: one original test result/error and its exact raw traceback retained, one captured fixture PID=PGID, same-UID and starttime identity, all original killpg outcomes (including EPERM) retained unconverted, inventory immediately before/after original stop_group terminal behavior, and complete final real OS group inventory. Missing identity/inventory/trace fails telemetry acceptance. Wrapper exit 0 requires original PASS, complete telemetry and empty final group inventory; exit 1 retains original failed unit classification with complete clean telemetry; exit 2 is wrapper/incomplete telemetry or residual members. `summary.json` preserves original unittest exit/classification separately. Failed traces are never removed. Final absence is group-inventory evidence tied to previously captured identity, not a signal-0 error converted into absence.

Competing hypotheses to discriminate: (1) the signal-0 EPERM follows a successful original SIGTERM and inventory shows no captured group; (2) EPERM occurs while the known group remains; (3) original Popen/identity acquisition or real process observation is itself incomplete. The trace can discriminate a newly observed outcome only. It cannot establish why the original incident happened; observer I/O and inventory can change scheduling, notably within the original 0.1s wall deadline. A second observed PASS is not a repair, original-incident root-cause proof, or native-launch acceptance.

The shim forwards each original Popen/killpg unchanged and logs its outcome before extra OS observations. It wraps original stop_group/probe without replacing exceptions or return values. Popen records omit environment values (only existing keys are retained), retained OS rows include only known fixture PGIDs, and no full process argument/environment list is retained. Real `/bin/ps` observation adds short-lived observation processes. It adds no signals. A timed-out observation closes its pipe and records failure; it never kills the observer. Passive final observation may wait up to 12s for the original fixture's existing sleep, within a local 45s cutoff and parent's 60s outer bound.

Bounds: trace 640KiB; raw unittest 128KiB; summary <=approximately 16KiB under row/fault limits; dependencies and this preparation are small. Transient ps reads <=256KiB per observation; only <=32 owned-group rows are retained. Estimated typical RSS <100MiB and data <1MiB; these are estimates, not measured acceptance. Guard supervision remains necessary for the existing test subprocess/teardown. Standard-library behavior is identified by pinned Python executable; exact source modules and ps executable are pinned in `dependencies.json`.

No test, compiler, solver, cleanup, process signal, or diagnostic experiment was executed during preparation. Independent reviewer and root execution are outstanding.
