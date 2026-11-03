# Carry public-fee and native-preview integration candidate

Prepared 2026-11-03. Integration acceptance is OPEN. Native tests, negative controls, size gates and selector gates are NOT RUN for this combined source. The account service prevented earlier component jobs from starting; no local native execution or hosted retry supplies substitute evidence.

## Immutable source provenance

Baseline: `ef15d946774860e74f378b1a501abcd4c57a2dfb` (EF15).
The integration source is `a5aa0d99c109933a64a82bcd283d78717437aef9`, parent `7d5047cb93cfd3ca405307fceb76577dfa362ef4` (public-fee PR32), with only reviewed `8ed96b31c751284c581a1d594e42cd3b99b72c69` (native-preview PR33) cherry-picked with provenance. This report and the CI adaptation are later infrastructure preparation; neither component review constitutes combined native acceptance.

Component records remain historical evidence at their immutable commits: [PR32](https://github.com/triccs/membrane-solidity/pull/32) and its source documentation at `7d5047cb93cfd3ca405307fceb76577dfa362ef4`; [PR33](https://github.com/triccs/membrane-solidity/pull/33) and [native-preview report](https://github.com/triccs/membrane-solidity/blob/8ed96b31c751284c581a1d594e42cd3b99b72c69/audit/artifacts-2026-11/LENS-NATIVE-APR-PREVIEW.md). Existing component reports are preserved without relabeling them as integration results.

The parent-approved canonical production diff against EF15 covers exactly `contracts/Transmuter.sol`, `contracts/interfaces/ITransmuterDrawTracker.sol`, `contracts/lens/VaultLens.sol`, and `contracts/vaults/CuratorVault.sol`. Its SHA256 is `b7cd0b86b340534a4d276dee0fc9973c3ff1f2c892b5dc5287d2980244652c84`; the approval receipt SHA256 is `7cf9a5f23671b49b7e4a29a1efcf18504f235e83494eb6346e27f215852d71e4`. The runner embeds the receipt's exact canonical Git arguments, baseline, four source hashes and diff hash. Any other production or script diff fails. Protected dependencies, Lean, configuration, old workflows, scripts and tests remain baseline-pinned with exactly eleven exclusions: three owned CI paths and eight approved test paths. Unchanged RealRevenuePathWiring remains protected.

## Fixed hosted verification plan

Each row runs the whole file using `forge test --match-path PATH --json -vvv`. No contract/test selectors, extra modes or compiler, gas, size or fuzz overrides are accepted.

| File under test/ | Concrete contract-qualified identities |
| --- | ---: |
| TransmuterFlatPublicFee.t.sol | 42 (10 + 11 + 10 + 11) |
| Transmuter.t.sol | 307 (127 + 180, including inherited tests) |
| TransmuterDrawTracker.t.sol | 25 (22 + 3) |
| CuratorRecallRetirement.t.sol | 9 |
| RealRevenuePathWiring.t.sol | 12, including real-CDP Seam4 |
| RealCuratorRevenueWiring.t.sol | 9 |
| DeploymentVault/Recall.t.sol | 15 |
| CuratorNativeDecimals.t.sol | 9, CuratorNativeDecimalsTest |
| VaultLensNativeApr.t.sol | 11, VaultLensNativeAprTest |
| Total | 439 |

The Ubuntu 24.04 job ceiling is 150 minutes. Nine sequential command caps of 850 seconds total 127.5 minutes; these are bounds, not measured runtimes. Official Foundry action `dba66c27052e63476d886f22216e119ba7e615bf` installs v1.5.1; the runner checks exact release commit `b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2`, maxperf binary identity and official resolved installation path/ELF. The compiler profile remains `default`; checkout uses the tested PR merge and recursive pinned dependencies, contents-read permission and no persisted credentials.

Complete ordinary test failures are collected across all nine files and fail the overall verdict. Compilation faults, invalid JSON, missing/extra/empty identities, skips, source/tool changes, resource or ownership failures and cancellation abort immediately. No suite can pass through absent or fabricated results. Source/config/native-input snapshots run before, between and after suites. Actual merge SHA and parent identities remain checked.

The bounded process/evidence core retains published `16b8c6a730182e7c34dc9d61eaf4d037492135fb` function-AST provenance in the runner and controls. Ownership is verified before signaling, shutdown is bounded before reap, deferred cancellation is checked during execution/finalization, and interrupted buffered verdict writes unwind before FAIL publication. Raw streams are capped at 16 MiB each; evidence at 128 MiB and 30,000 entries; native output/cache trees retain their existing 2 GiB and per-file 256 MiB limits. The unique `carry-fee-preview-integration-evidence-RUN-ATTEMPT` directory is exclusively created, retained on failure, and never reuses an existing output directory.

## Preparation evidence and limits

The pure controls pass: 27 tests, including exact nine-command success; every ordinary failure position and all positions together; inherited/multiclass identities; incomplete/fatal results in appended suites; pre-native source/diff/config failures; process ownership/resource bounds; and live, final-hash, buffered-write and post-publication cancellation. Pure controls use simulated children and result payloads; they do not establish native or protocol acceptance.

Before freeze, static checks compare all original seven manifests and safe-core ASTs to the immutable source, verify the approved canonical production diff and all source hashes, enforce the exact four-file owned diff, and check whitespace. Hosted execution, native negative controls, size and selector gates remain NOT RUN. No deploy, merge or broader rollout decision is made here.
