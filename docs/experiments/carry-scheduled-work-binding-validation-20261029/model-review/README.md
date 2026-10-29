# Canonical machine source comparison — 2026-10-29

This is a static compatibility comparison against two distinct source states. It is not a protocol execution, runtime proof, or authorization to restore APIs removed by the owner.

| Source state | Actual result |
|---|---|
| Active review branch | Canonical check and restored source-mirror checker both exited 1: 78 existing-machine errors, none attributed to the new binding by the parent review. These failures remain open. |
| Committed `82d6ba697b3e505c8d71bd7d7fe7a665ffbacef1`, exact four-path snapshot | Canonical checker exited 0: 87 machines, 1,534 states+transitions (1,262 CURRENT; 272 ASSUMED), zero warnings. App references were not checked. |

The pinned source result shows that the current canonical model resolves against that historical committed source selection. It does not make active-branch conformance pass. It does not decide whether intentionally removed APIs should return. No such APIs were restored by this measurement.

The snapshot included only `contracts/`, `script/DeployFullSystem.s.sol`, `script/DeployLiquidationCore.s.sol`, and `scripts/check-sizes.sh`. The retained measurement manifest records all 122 Git blob IDs, file SHA-256 values, modes and sizes: 2,951,276 source bytes. No installed dependency, build output or cache was copied.

`active-checks/` retains the six original root-run logs: active canonical/source checks, before/after mirror comparison, canonical controls, and restored-checker controls. Export completed and compare-after exited 0; that is mirror synchronization, not source conformance. `pinned-canonical-check.stdout` records the separate historical result. `result.json` is the measurement record; `supervision/` holds the guarded launch, original result, V3 runner and frozen plan. Preflight history remains under `preflight-history/`.

Both raw results remain unchanged. The supervisor exited 0 after 1.9737025 seconds with no resource abort or timeout, all owned groups gone, and cancellation cutoff sealed. App references remain unchecked; no compiler, prover or protocol runtime result is claimed here.
