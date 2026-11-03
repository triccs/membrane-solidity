# Lens native APR preview candidate — 2026-11-03

**Status: source candidate; native compilation, execution and acceptance UNVERIFIED.**

Scope: `O-carry-lens-native-apr-preview1`, from exact EF15
`ef15d946774860e74f378b1a501abcd4c57a2dfb` on
`fix/carry-lens-apr-native-units`. Worktree:
`/Users/EBmic/membrane-solidity/.claude/worktrees/carry-lens-apr-native-units`.
The initial tree was clean. No commits, staging, pushes, dependency installs,
native tools or hosted retries were performed by this implementation worker.
Canonical Board claim publication was reported by the parent at
`263eec7d5c4273b49b62eabb66c96ca00069bb3b`. This worker did not independently
verify that remote push. Parent production-diff review and a separate nonauthor review identified the
zero-gain overflow boundary in the initial candidate. This revision preserves
the old zero-gain preview behavior and adds a specific control.
The parent personally read all actual production, test and report content.
The separate nonauthor final source review found no remaining source blocker.
These are source reviews, not native acceptance.

## Observable condition and source mechanism

The preview must return the recognized deposit-native protocol obligation:
existing native arrears plus the lesser of native realized gain and the
canonical APR allowance converted to deposit-native units with floor rounding.
It does not promise available liquidity or post-swap CDT proceeds.

At EF15, `contracts/lens/VaultLens.sol:149-157` compares native gain directly
with canonical Registry allowance. For gain `100e6` and allowance `10e18`,
the old expression predicts `100e6`; the unit-correct obligation is `10e6`.
Existing settlement already converts with Floor at
`contracts/vaults/CuratorVault.sol:983-986` on EF15. Its conversion delegates
to `DecimalNormalizer.fromCanonical` at EF15 lines 2027–2028.

The candidate imports that existing helper into the Lens. A new read-only
`CuratorVault.assetDecimals()` getter exposes the exact constructor-cached
precision used by settlement. Lens reads this getter rather than mutable
live token metadata. Initialization, metadata acceptance, cached state,
settlement, rates, ranking, obligations and payouts are unchanged.
The original Lens saturated arrears addition is retained verbatim.
The raw Registry allowance read is preserved even for zero gain. Conversion is
skipped when gain is zero, so an otherwise overflowing high-decimal allowance
cannot change the zero recognized leg into a preview revert. Positive gain
retains the existing helper's checked conversion overflow behavior.

Candidate references:

- `contracts/lens/VaultLens.sol:32`: cached precision read seam.
- `contracts/lens/VaultLens.sol:153-166`: native conversion and unchanged cap/addition.
- `contracts/vaults/CuratorVault.sol:629-632`: cached precision getter.
- `contracts/vaults/CuratorVault.sol:989`: existing settlement Floor conversion, shifted only by the getter.
- `contracts/vaults/CuratorVault.sol:2032-2033`: existing helper, shifted only by the getter.
- `contracts/lib/DecimalNormalizer.sol:69-77`: existing conversion bounds, rounding and checked multiplication.

Deployment compatibility: positive-gain preview through the updated Lens
requires the new getter on its CuratorVault target. Historical vault bytecode
without that getter cannot answer a positive-gain preview through this Lens.
The zero-gain path does not call the getter. No fallback or metadata assumption
is added.
Runtime size, init-code and selector compatibility checks remain NOT RUN.

## Instance, class detector and wiring

`test/CuratorNativeDecimals.t.sol:251` adds
`test_LensAprPreviewUsesNativeSixDecimalAllowance`. It uses the existing real
CuratorVault and Allocator fixture. The Registry, draw tracker and venue are
existing test doubles. The test asserts the native preview, canonical allowance
consumption and actual CDT recipient balance delta after settlement.
This fixture alone cannot establish real Registry integration.

`test/VaultLensNativeApr.t.sol` adds a separate real CuratorVault, real
CuratorRegistry and real facet fixture. Only the external ERC20 is a test
boundary asset, with deliberately mutable decimals. The factory and draw-tracker
addresses are unused nonzero placeholders. No mock implements their behavior.
The Registry is uninitialized and the vault unlisted. Native idle accounting,
physical token balances, arrears and stored Registry allowance are explicitly
seeded to isolate the preview boundary. This does not prove production listing,
allocation, rate accrual, settlement or economic reachability of every seed.

Its independent expected-value oracle uses integer quotient/product, never the
production conversion helper. Ordinary Foundry discovery includes eleven tests in this new file
(twelve new tests including the existing-fixture instance):

- `testFuzz_NativeAprDecimalClass`: parameterized supported precision 0–77, representable allowance, gain and arrears.
- `test_NativeAprEighteenDecimalIdentityAndArrears`.
- `test_NativeAprZeroGainPreservesArrears`.
- `test_NativeAprZeroGainSkipsOverflowingAllowanceConversion` (77 decimals, max canonical allowance, zero and nonzero arrears).
- `test_NativeAprSubNativeAllowanceFloorsToZero`.
- `test_NativeAprUsesConstructorCachedPrecisionAfterMetadataChange` (6→255).
- `test_NativeAprSeventySevenDecimalBoundary`.
- `test_NativeAprHighDecimalConversionOverflowRevertsBeforeGainCap`.
- `test_NativeAprAboveEighteenDecimalsScalesUp` (24 decimals).
- `test_NativeAprArrearsAdditionAtUint256Boundary`.
- `test_NativeAprZeroAllowanceDoesNotRecognizeGain`.

The max-uint test reaches the representable addition boundary on a real vault.
It does not reach the saturation-overflow branch: totalAssets already subtracts
arrears from gross backing. Preservation of that branch is presently a source
comparison, not a claim of runtime branch coverage.

## Checks and held native protocol

| Check | Command / method | Exit | Result | Status |
| --- | --- | --- | --- | --- |
| Baseline identity | `git rev-parse HEAD`, `git branch --show-current`, `git status --short` | 0 | Exact EF15; named task branch; initially clean | PASS |
| Whitespace | `git diff --check` | 0 | No diagnostics | PASS |
| Settlement unchanged | Python removes exact new getter from current CV and compares the remainder with `git show HEAD:contracts/vaults/CuratorVault.sol` | 0 | Byte-for-byte equal | PASS, source only |
| Conversion/addition structure | Python asserts zero-gain conversion guard, preserved raw Registry read, cached getter + Floor and original saturation expression | 0 | Assertions pass | PASS, source only |
| Independent arithmetic illustration | Python 3.14.7, deterministic random seed 1518; 100 cases for each decimal 0–77 | 0 | 7,800 representable arithmetic cases; raw-unit model disagrees in 2,008 | PASS, arithmetic only |
| Concrete known answer | Python integer expressions for 100e6 gain / 10e18 allowance, sub-native floor and d77 overflow | 0 | 10e6 corrected vs 100e6 old; floor zero; multiplication exceeds uint256 bound | PASS, arithmetic only |
| Zero-gain boundary revision | Python checks guarded source shape, zero gain with d77/max allowance and arrears 0/7, and eleven new-file test identities | 0 | Returns arrears in arithmetic illustration; source guard preserved | PASS, source/arithmetic only |
| Compilation, runtime and test discovery | No native command run | — | Account-service/local-resource constraints | NOT RUN |
| Pre-fix RED and post-fix GREEN | No native command run | — | Account-service/local-resource constraints | NOT RUN |
| Class-detector native negative control | No mutation or native command run | — | Account-service/local-resource constraints | NOT RUN |
| Size, selectors, coverage, invariant and deployment gates | No native command run | — | Account-service/local-resource constraints | NOT RUN |

The parent personally passed exact five-file/hash, whitespace,
CV-minus-getter and original-addition checks, plus seven independent Fraction
known answers. Fraction checks are arithmetic evidence only. Retained parent
receipt: `/private/tmp/carry-lens-apr-native-parent-20261103/PARENT_CHECKS.json`,
SHA-256 `26eb1607abc05c141691da029c16fac0e9e4fcbb4a28d7b3828476556bb7c38f`.
That receipt binds the reviewed source/test bytes and the report before this
report-only review-status update. Source/test bytes remain frozen.

No arithmetic illustration is EVM evidence. There are no native logs, runtime
pass counts, compilation results, or claimed proof of detector effectiveness.
The 2,008 mismatches concern a Python raw-unit model, not a compiled mutant.

Native testing is already authorized. Account-service and local-resource
constraints block execution; no new permission requirement is introduced.
When hosted execution becomes available, the minimum native comparison is:

1. Run the six-decimal instance and the new real-boundary class suite on this candidate.
2. In an isolated candidate copy, replace only Lens's converted allowance
   expression with `ICuratorRegistryRateViews(cv.registry()).aprAllowance(vault)`.
   Retain the getter and all tests so compilation can still resolve their ABI.
3. Re-run the same tests. Require the six-decimal instance and independent class
   detector to fail by assertion. Retain exact output, seed, version and exit code.
4. Restore the conversion, rerun and retain GREEN output. Then run required
   repository gates and independent review. Do not infer their results now.

Intended focused commands, **NOT EXECUTED**:

```sh
forge test --match-contract CuratorNativeDecimalsTest --match-test test_LensAprPreviewUsesNativeSixDecimalAllowance -vv
forge test --match-contract VaultLensNativeAprTest --fuzz-runs 10000 -vv
```

`test/CuratorVault.t.sol` and `test/RealCuratorRevenueWiring.t.sol` contain
existing 18-decimal Lens controls and also require regression execution.
No new restriction is imposed on supported precision 0–77. Above-18 conversion
multiplication still reverts on uint256 overflow before gain capping when gain
is positive. Zero gain returns arrears without attempting conversion.

## Scope and evidence limits

The mandatory bug protocol has candidate instance, class and standard-discovery
artifacts. Its fail-first/negative-control evidence is incomplete until native
execution is available and performed. This finding is not closed or verified.

No canonical interfaces or specifications were broadened. The cached getter is
a public ABI addition. The sync-verbose-specs routing table has no CuratorVault
or Lens mapping, and the existing verbose files have no CuratorVault entry-point
section. No speculative spec edit was made within this narrow authorized scope.
The baseline lacks `scripts/selector-conformance.json`; selector validation was
not substituted with source inference or an invented map.

Board synchronization of this implementation report is the parent's handoff
responsibility. This worker has not edited or published Board knowledge.

Frozen source SHA-256 values:

| Path | SHA-256 |
| --- | --- |
| `contracts/lens/VaultLens.sol` | `d92c7a5b40099e79514bd8a1b82ba9062c1c0fed2b7ef065ada83d2d8a116f97` |
| `contracts/vaults/CuratorVault.sol` | `90e8ff2622f73f313f1cba2ec0458d68f37e745087ded49633aa00209a2e0755` |
| `test/CuratorNativeDecimals.t.sol` | `318356c49a89dd27c1879ecab1088ab4d93c3f2b994237334471b9cda1dddb15` |
| `test/VaultLensNativeApr.t.sol` | `3fa5d075f9f833a606d60bda60fef3768c37b2fd66f6a4fa0ba1d823b843e453` |
