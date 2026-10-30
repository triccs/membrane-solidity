# Actual OS control error review — 2026-10-30

REVIEW ONLY. Three controls passed and one errored. All three native/compiler cases remain NOT RUN.
Source feature epoch `cd819a791590801745df235bc2bb024d2e85f5df` remains frozen. No implementation change is proposed.
Planned publication: `docs/experiments/carry-os-control-error-review-20261030/` on a separate documentation branch.
Publication revision is recorded by Git history and Board tag O-carry-native3. Independent Sol challenge is complete within the source/evidence scope recorded in `REVIEW.json`. No universal correctness claim follows.

The parent ran four existing actual-OS controls once through current guard.execute, SampledDeadline, actual resources and shared global mutex.
SIGTERM, SIGINT and dead-leader descendant inventory controls passed. The deadline control errored.
The inner fixture requests a 0.1-second deadline (`sources/test_controls.py:129`). The outer monitor uses 600 seconds; actual wrapper elapsed was 1.090999957996246 seconds.
The inherited error wording says “600-second paired wall deadline”, without describing the fixture duration.
The expected wall-deadline RuntimeError was followed by PermissionError/EPERM in unchanged guard.stop_group at os.killpg(proc.pid, 0).
The child exited 1 and the parent correctly refused acceptance with wrapper exit 2 and classification inconclusive.
The inner fixtures exercise run_pair.execute_one, not complete current-driver/SampledDeadline timeout proof.
See `evidence/shared-os-controls.stderr:1` and `evidence/PARENT_OS_GATE.json`.

Actual trigger cause, source regression and final fixture cleanup are NOT established.
Only the outer process group 86754 is retained. The failing fixture PGID and final fixture inventory are missing.
Fixture sessions are outside the outer group RSS/kill scope. Three passing controls do not authenticate cleanup of the failed fixture.
No cleanup authentication claim follows. Do not weaken or bypass guards to obtain acceptance.
Minimum sampled free disk was 3,682,213,888 bytes, free RAM 53 percent and outer peak RSS 36,782,080 bytes.
Those observations do not establish a resource-triggered failure or continuous containment.

User-approved graceful Chrome quit and cache-only cleanup completed before this gate.
The cleanup report records 22 processes to zero, 850,903,040 allocated cache bytes removed and Data free 2,833,424,384 to 3,698,413,568 bytes.
The observed 864,989,184-byte increase is not attributed entirely to deletion.
The separate parent resource snapshot found 3,695,042,560 free bytes, initial headroom available and 50 percent free RAM.
That earlier snapshot passed resources only. Disk blocker remains cleared, while actual-OS control error currently holds native verification.
Review-only scope remains. Cleanup approval adds no implementation or adoption authority.
Already scoped unit-test review requires its recorded execution prerequisites, whose actual-OS gate has not passed.
No native, compiler, solver or archive job was launched for this gate. E1/R45/R46, Stage-5 ownership and atomic-cutover gates remain open.
Stage 6 remains inactive and full Carry remains unfinished.

`SOURCE_MAP.json` preserves exact original paths, bytes and hashes. Guard/helper match frozen TOOL_PINS entries.
The retained test_controls, run_pair and keccak are exact current source bytes. No executable, environment dump or full process inventory is included.
This is portable review evidence, not a portable execution bundle. Absolute-path imports, pinned tools/configuration and original filesystem state remain dependencies.
Actual trace monitor.py and historical-helper.py are mapped as exact byte aliases of retained guard.py/helper.py, without duplicate source bytes.
Historical/current CLI commands cannot be assumed executable after relocation. No run or rerun is requested by this packet.
Parent post-observation found 3,678,560,256 free bytes, 53 percent free RAM and zero members of known outer PGID 86754.
Source epoch/plan remained preserved, with no execution directory and zero native cases.
That observation does not authenticate failed-fixture cleanup. See `evidence/carry-post-os-control-parent-qsv3te_h.json:2-19`.
The packet retains 15 files, including this README and the manifest. `PACKAGE_MANIFEST.json` hashes all 14 other files. No large prior history is duplicated.

```text
four actual-OS controls
├── SIGTERM / SIGINT / dead leader → PASS
└── deadline → wall deadline → killpg(..., 0) EPERM → ERROR
    └── child 1 → parent wrapper 2 → verification HELD
```
