# Keeper boundary regressions — 2026-10-30

Two test-only strengthenings passed all 38 actual tests across three selected Keeper roots. Production code and activation are unchanged.
The partial-claim test now requires the precise native error, clears the fault and retries. The STARTED-demand test requires epoch rejection after both tickets settle.
These are isolated fixture boundary checks, not production reachability, global-storage proof, full protocol correctness or activation acceptance.

Tested base: `cd819a791590801745df235bc2bb024d2e85f5df`.
Overlay test SHA-256: `59327173df19f99e2d1678bf041f6c6c82f572497dcc93568a84f4ebb832b0e0`.
Patch SHA-256: `0ea9d7e159e1c865c8e4b193b257fa8107bc5303c6daaa778cd4cb1945d902fb`.
Frozen identity SHA-256: `62adea5bc2fa292feb9cd012810678d09843c9506ea7123344827f83d5980ff2`.

## Actual verification

Tools were Forge 1.5.1 (`b0a9dd9`) and solc 0.8.28. Normal settings used optimizer 200, `via_ir=true`, dynamic test linking and 256 fuzz runs.

Accepted v2 receipt: `/private/tmp/carry-keeper-combined-regressions-20261030-v2/execution/RESULT.json`.
RESULT SHA-256: `6eaf14f91fdbe6a61583026f2c2a15b79180b8767ed5bcb0a7132a6d789c9a0c`.
Actual results were 18 basic, 13 multidemand and seven property-root tests: 38 PASS, no failures/skips.
Nine actual fuzz properties each ran 256 cases, with requested seed `0x5c3`. These are executed outcomes, not just compiled test names.
`/private/tmp/carry-keeper-combined-regressions-20261030-v2/PARENT_POST_EXECUTION_REVIEW.json` records parent reparsing and rehashing.
It authenticates 57 inputs, comprising 54 Solidity files and three configuration inputs, 75 native files, ten phase logs and 38 compiled ABI signatures.
Source/configuration/dependency pins matched before and after execution. Parent working process inventory confirmed all five recorded groups absent.
Independent Sol review matched the actual results and retained evidence. Five preparation controls passed after correcting the real-Gitlink control.
The pre-control-fix preparation remains preserved.

v1 ended INCONCLUSIVE/exit 2 on resource-probe PermissionError, with empty phases and no Forge/project created.
Its RESULT SHA-256 is `d0682b91a5dfd01ffb241db4390ea0ccb86cb28fe44f8294aee9f090e4a17723`.
A proper-read-permission `/bin/ps` discriminator passed. v2 used identical code and guards, without weakening enforcement or rewriting v1.

## Retained commands and limits

Exact argv is in v2 `phases[].command`. Normalized paths below abbreviate only the executable, compiler and execution directory.
`EXECUTION` is that receipt's execution directory, and `SOLC_0_8_28` is its pinned solc executable. Configuration commands ran from `EXECUTION/project`.

```sh
forge config --json
forge test --root EXECUTION/project --use SOLC_0_8_28 --offline -j 1 --fuzz-seed 0x5c3 --match-path test/KeeperScheduledWorkBinding.t.sol -vv --out EXECUTION/native-out --cache-path EXECUTION/native-cache
forge test --root EXECUTION/project --use SOLC_0_8_28 --offline -j 1 --fuzz-seed 0x5c3 --match-path test/KeeperScheduledWorkBindingMultiDemand.t.sol -vv --out EXECUTION/native-out --cache-path EXECUTION/native-cache
forge test --root EXECUTION/project --use SOLC_0_8_28 --offline -j 1 --fuzz-seed 0x5c3 --match-path test/KeeperScheduledWorkBindingProperties.t.sol -vv --out EXECUTION/native-out --cache-path EXECUTION/native-cache
forge config --json
```

Elapsed native time was 71.519 seconds. Across 307 samples, peak RSS was 417,103,872 bytes, minimum free disk 2,779,152,384 bytes and minimum free RAM 38 percent.
Maximum sample gap was 1.632 seconds. Owned data totaled 6,474,720 bytes. These are sampled observations, not OS hard bounds.
This result establishes no full compiler-identity, gas benchmark, economics, pooled entitlement, historical payout or Stage-5 activation claim.
