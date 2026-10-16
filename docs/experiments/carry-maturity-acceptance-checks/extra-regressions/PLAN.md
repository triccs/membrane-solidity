# Extra native maturity regressions — preparation only

No compiler, Forge, tests, Node, Java, or Git was invoked. No source project was copied. PREPARATION.json pins two proposed projects and all static import edges; this directory contains manifests and this plan only.

## Selection and precise closure

| Selected contract | Declaration | Direct tests | Fuzz properties | Stateful invariants |
|---|---|---:|---:|---:|
| CuratorRateStage4Test | test/CuratorRateStage4.t.sol:35 | 15 | 0 | 0 |
| CarryLensTest | test/CarryLens.t.sol:416 | 19 | 0 | 0 |
| CuratorVaultFactoryTest | test/CuratorVaultFactory.t.sol:145 | 26 | 1 | 0 |
| CarryCoverageTest | test/CarryCoverage.t.sol:22 | 12 | 1 | 0 |

Expected selection: 72 outcomes per variant, 144 across the pair, two fuzz properties ×256 per variant, seed0x5c3. This is static declaration counting, not executed/discovered compiler output. Every test name and actual source line is enumerated in PREPARATION.json. Factory fuzz is :510; coverage fuzz is :223.

The recursively resolved closure is 126 Solidity files: 45 contracts, 73 dependency files, eight test/helper sources; plus three pinned configs in the import closure. The materialized input inventory additionally includes the entire already authenticated1231-file dependency tree, totaling1287 files per variant (1284 Solidity +3configs), so automatic remappings retain the frozen baseline presentation. There are326 static import statements/edges. All dependency/production bytes match completed integration manifests. Six added test files were absent from the prior frozen project and are newly pinned from canonical, explicitly identified as new snapshots rather than retrospectively authenticated prior inputs. The other two test/helper files are frozen baseline inputs. No unresolved imports were tolerated.

CarryCoverage.t.sol:6 imports DeploymentVault/DVFixture.sol and :7 imports MockExternalVenue.sol. DVFixture.sol:18 imports MockCollateral from ../Transmuter.t.sol. These are necessary compile inputs; TransmuterTest is not selected for execution. DVFixture (:25) inherits Test and declares no test/invariant methods. Other selected contracts inherit Test directly. The exact anchored match-contract selector in the manifest prevents imported TransmuterTest from expanding the outcome count. Actual compiler source inventory must still be checked after the parent build; the static closure is not an artifact claim.

## Exact pairing and baseline identity

Start from the completed candidate integration SOURCE_INPUTS.json SHA28b3202cc47c6a46ad4ecbe65ba3c96b443ab2ef94d0b5992ec9b257e18d28e0 and its independently copied, dependency-pinned lib bytes. The full original/candidate maps in PREPARATION.json differ only in contracts/vaults/CuratorCarryLedger.sol: original fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8; candidate49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13. New test snapshots are identical in both variants. All three configs are frozen baseline bytes; no remap/config/size override changes.

The completed native baseline receipt is pinned in PREPARATION.json with Forge SHA f5457831a5740157932b8324cb8fd05390941ad23ef0db092acd074f1753bd07, runner07915a15, its executable hashes, and config hashes. Use solc0.8.28+commit.7893614a, Prague, viaIRtrue, optimizer enabled200, same dependency bytes and effective config. Validate actual compiler identity/metadata; source manifest alone does not pin a solc executable. Only native FOUNDRY_DYNAMIC_TEST_LINKING=false is the intended baseline environment override; inspect inherited overrides and compare all111 effective keys against prior native config before execution. Do not authenticate a new compiler/runtime solely by old receipts.

## Parent-only guarded execution proposal

Root first verifies every current origin against both maps, then exclusively materializes source-only original/candidate projects with empty out/cache. Pair source cost is exactly 19,588,139 bytes (candidate 9,794,162; original 9,793,977), before filesystem overhead. Prep itself is small. Compiler/artifact output and peak RSS cannot be reliably predicted from text;126sources is smaller than the completed290source build but is not a resource guarantee. Reserve at least512MiB additional output headroom before launch beyond the hard1.5GiB disk floor, monitor actual growth, and stop on guards. The full pinned1231dependency tree is intentionally included; unselected production/tests and old out/cache are excluded. No compiler installation is needed.

Use the already-reviewed resource/cancellation guard, adapted only after parent review to1287inputs and this selector. Keep serial offline -j1 jobs, prelaunch memory≥25%, live memory≥15%, owned RSS≤2GiB, free disk≥1.5GiB, missing-probe/foreign-heavy refusal, bounded streaming, finite deadlines, owned-group cleanup, sealed terminal cancellation cutoff, exclusive logs and before/after pins. Root remains sole compiler operator. Existing wrapper main is tied to1445inputs and must not be reused unmodified.

Proposed supervised command per project:

```text
/Users/EBmic/.foundry/bin/forge test --root <fresh-original-or-candidate> --offline -j 1 --fuzz-seed 0x5c3 --fuzz-runs 256 --match-contract '^(CuratorRateStage4Test|CarryLensTest|CuratorVaultFactoryTest|CarryCoverageTest)$' --extra-output storageLayout -vv
```

The output selection is an explicit paired diagnostic addition, not a production setting change. Parent must check Forge supports this flag before relying on it, without silently falling back to different compilation. If it changes effective compilation settings beyond outputSelection, keep that separate and unresolved. Expected72PASS/0FAIL/0SKIP per variant; exactly two named fuzz workloads256 and no invariant campaigns. Any compile/resource/setup failure is inconclusive. Pin command/environment/toolchain/config, actual selected names, log hashes and all inputs before/after.

## Paired saved-artifact sizes and storage layout

Collect creation/runtime bytecode templates and storageLayout from the same successful paired compilations for CuratorCarryLedger, CuratorRateIndex, CarryLens, CuratorVaultFactory and CuratorVault (qualified source+contract names). Preserve artifact hashes, metadata sources/settings/compiler and rawMetadata→saved-runtime binding; report immutableReferences and linkReferences. Count decoded byte lengths, not hex characters; creation lengths exclude constructor arguments. Report original/candidate deltas per target. These are saved-template observations, not installed-runtime equality, gas measurements, forge --sizes gate completion, whole-system size acceptance, or adoption evidence.

Preserve full storageLayout JSON and compare slots, offsets, labels, encoding, referenced type structure and byte widths; retain compiler IDs/AST IDs separately rather than silently dropping unexplained differences. The six-line optimization introduces no state declarations, so unchanged semantic layout is the acceptance expectation, not a result. Any layout difference requires investigation before interpretation. No deploy/etch/runtime claim is proposed. State-dependent metadata and artifact adapters need fresh review for these targets; do not blanket-ignore metadata fields.

All runtime, compilation, layout and size observations remain NOT RUN. Parent should independently review this manifest/closure and launch only after resource headroom and the small-fixture adapter are approved.
