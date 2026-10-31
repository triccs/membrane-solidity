# Visibility-point observation correction — v2 PREPARED ONLY, NOT RUN

The first instrumented four-control attempt is preserved at `/private/tmp/carry-four-os-parent-e_thramn/RESULT.json` and `/private/tmp/carry-four-os-observer-preparation-20261030/` outputs. Root reports all four original tests PASS, but the gate INCONCLUSIVE because `descendant_identity_complete` was false: successful original real-PS calls briefly saw the descendant, while the observer only logged their byte counts. That attempt is not qualified and remains unchanged. Native cases remain 0.

`observe.reviewed-base.py` is the exact previously reviewed four-control observer, SHA256 `ea17d153b40552b8e9939b1c436ed8d6976392dabfc6b96ee0acc6eadb6c1cc5`. Only `probe`'s successful-return observational handling changes in `observe.py`. `ADAPTER_CHANGE.diff` is the complete actual delta. No candidate guard/driver/test/body/assertion/deadline/resource mock changes. No old records or preparation files were modified. No execution, compilation, tests, signals, OS probing or fixture jobs occurred during preparation.

After the original probe returns exactly once and its outcome is logged, the adapter recognizes only the exact existing `[PS, '-axo', 'pid=,pgid=,rss=,comm=']` command. It retains at most 32 rows for already-owned PGIDs, with the original PID/PGID and bounded executable name. The full/private process inventory is not retained. These original-format rows have no UID/starttime, and none is inferred. If an original row shows an uncaptured nonleader in a known owned group, the existing bounded inventory is called before returning the unchanged original value. Its separate `inventory` event records the fresh UID/starttime/state observation; it may still miss a member that disappears between observations. Parse/inventory failures mark telemetry incomplete and cannot replace the original return. No original probe is repeated and no signal is added.

All existing exact body whitelists, four distinct fixture identities, same-UID/starttime member checks, descendant predicate, four original outcome/count requirements, final empty group inventory, observer reaping, single-use output protection and original-call forwarding remain unchanged. Original PASS remains separate from telemetry acceptance. `README.before-v2.md` preserves the original supervision requirements in full.

Root-only command, after root and fresh-reader review and under the existing trusted parent wrapper:

```
/opt/homebrew/opt/python@3.14/bin/python3.14 -I -S -B /private/tmp/carry-four-os-parent-run-20261030-v2.py
```

The parent's selected child argv is unchanged except the new observer directory:

```
/opt/homebrew/opt/python@3.14/bin/python3.14 -I -S -B /private/tmp/carry-four-os-observer-preparation-20261030-v2/observe.py --real-group-liveness Controls.test_total_deadline_stops_and_cleans Controls.test_signal_cancellation_cleans Controls.test_sigint_cleans Controls.test_dead_leader_descendant_visible_to_real_group_inventory
```

The new parent file copies corrected SHA256 `8b37c84d066c3d331c5d70302937dd3aca90df057f12d4807abe0ef416dd3c44` with only the observer directory literal and expected new observer SHA updated. `PARENT_LITERAL_CHANGE.diff` shows those two substitutions. Its self SHA is computed at runtime as before. Publication lifecycle/resource code is unchanged.

Root must retain the existing global mutex, sampled 60s deadline, actual 2GiB combined outer-plus-all-observed-fixture RSS cap, actual 2GiB disk reserve, >=25% prelaunch / >=15% live RAM floors, <=1MiB diagnostics and <=16MiB data. Root's independent final identity-bound group inventory and outer-group absence/observer-reaping requirements remain mandatory. No outer-only RSS or kill scope covers separate-session fixtures/descendants. Do not invoke any helper CLI or compiler. Failed observations preserve all raw evidence and remain inconclusive.

The added observer PS is explicitly a scheduling/signal-choreography confound. This is one discriminating telemetry check at an already observed visibility point, not a blind retry, repair to test semantics, original-incident cause proof, unmodified-timing proof, or full native qualification. Fresh identity capture may still be unavailable; the descendant predicate is not weakened to avoid that result.
