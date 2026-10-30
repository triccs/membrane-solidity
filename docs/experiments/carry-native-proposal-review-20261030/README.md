# Carry native proposal review packet — 2026-10-30

**REVIEW ONLY. All three native cases are NOT RUN.** No compiler, native contract test, solver or archive job was launched. Protocol and canonical tests remain untouched. Source feature epoch `cd819a791590801745df235bc2bb024d2e85f5df` (`feat/carry-scheduled-work-binding`) stays frozen. Intended publication destination: `docs/experiments/carry-native-proposal-review-20261030/` on a separate documentation branch. Publication does not authorize native launch, adoption, or restoration of any missing historical FIX.

| Selected case | Isolated inputs | Expected result, not observed |
|---|---|---|
| baseline | Original partial test and canonical implementation | PASS |
| proposal | Exact native error and retry test with canonical implementation | PASS |
| proposal-M03 | Same proposal test; isolated `activeDemandId = d.rootId` mutation | FAIL with exact `InvalidPhase()` mismatch |

Only `test_PartialNativeClaimRollsBackReceiptsAndProgress` is selected; the compiled AST inventory remains 38 test functions across three roots. These are source/artifact review expectations, not native outcomes. See `preparation/HANDOFF.md`, `preparation/COMMANDS.json` and `preparation/FRESH_PLAN.json` for precise selection, artifact checks and acceptance requirements.

`preparation/` is the entire exact frozen preparation, including both historical directories, raw earlier failures, corrected preparation/control records and current pins. Its original `MANIFEST.json` SHA-256 is `30ca01db5b312e93989eda15099024533e7ebb9ee07325e83f5115e29c3a5e9c`. No copied receipt was rewritten. `PACKAGE_MANIFEST.json` hashes every retained file except itself. `DEPENDENCIES.json` maps the six additional Python source dependencies to original absolute paths, bytes and SHA-256 from `preparation/TOOL_PINS.json`; executables and external configuration contents are excluded. The retained Git route record contains hashes/pointers only.

The parent independently ran 17 pure/simulated controls successfully (`PARENT_REVIEW.json`, `PARENT_CONTROLS.*`). Those checks support source, parser, provenance and simulated lifecycle review only. They do not establish actual OS process-group cancellation, resource containment, or compiler behavior. Independent source review was bounded clear; actual OS validation remains required before execution. No native RESULT exists in this packet.

The actual parent resource preflight held at **1,907,175,424 free bytes**, below the **2,147,483,648-byte (2 GiB)** numeric reserve (`PARENT_RESOURCE_PREFLIGHT.json`). The inherited guard error incorrectly says 1.5 GiB; the driver's numeric override is 2 GiB. `RESOURCE_ASSESSMENT.json` retains separate earlier/later observations and their differing byte counts without rewriting history. Chrome was active; no cleanup was authorized or performed. Scope questions remain pending. Root may continue the already-authorized isolated review execution after fresh disk/RAM/load checks and the required actual OS group/deadline/cancellation validation. This packet adds no broader implementation, relocation or adoption authority.

This is portable evidence, not a portable executable bundle. Frozen scripts and commands depend on original absolute paths, the original source/worktree and Git route, original pinned executables/configuration/artifacts and historical TMP machinery. The historical CLI limitations remain; do not treat earlier CLI examples as current launch commands. Merely relocating the copied Python files does not satisfy those dependencies or authentication. Historical preparation code is not a launch entrypoint; rerunning preparation would rewrite frozen planning evidence. Preserve raw failures and current pins when reviewing or devising a separately reviewed relocation plan.

```text
review packet
├── preparation/       exact frozen source/artifact plan + raw histories
├── dependencies/      six pinned Python sources; original-path mapping
├── PARENT_*           independent controls + actual held preflight
├── RESOURCE_ASSESSMENT.json
└── PACKAGE_MANIFEST.json
        native execution → NOT RUN
```
