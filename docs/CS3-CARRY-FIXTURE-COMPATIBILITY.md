# CS3 Carry fixture compatibility

**Date:** 2026-10-16 · **Scope:** test fixtures and their runtime evidence.

Seven test paths passed 212 tests across eight suites in separate parent-run
commands: zero failures and zero skips. This is scoped fixture compatibility
validation, not a full-suite run. Exact raw-log paths, SHA256 hashes, terminal
summaries and recorded commands are in [parent-results.json](experiments/carry-fixture-compatibility/parent-results.json).

| Path | Passed | Failed / skipped | Accepted raw log |
|---|---:|---:|---|
| `test/CS3MockTransmuterIdentity.t.sol` | 7 | 0 / 0 | [identity](/private/tmp/carry-fixture-identity-parent-retry.log) |
| `test/Cdp.t.sol` | 130 | 0 / 0 | [standalone Cdp](/private/tmp/carry-fixture-cdp-standalone-parent.log) |
| `test/CarrySpine.t.sol` — two suites | 15 | 0 / 0 | [Carry/Poke](/private/tmp/carry-fixture-spine-funded-parent.log) |
| `test/CS3Containment.t.sol` | 15 | 0 / 0 | [funded containment](/private/tmp/carry-fixture-consumers-20261016T050133.087524Z-5095/01-CS3Containment.forge.log) |
| `test/CS3CoverageGas.t.sol` | 5 | 0 / 0 | [funded gas](/private/tmp/carry-fixture-coverage-gas-funded-parent.log) |
| `test/CdpRouter.t.sol` | 24 | 0 / 0 | [router](/private/tmp/carry-fixture-cdp-router-parent.log) |
| `test/regression/ContainmentChainRecall.t.sol` | 16 | 0 / 0 | [funded recall](/private/tmp/carry-fixture-containment-recall-funded-parent.log) |

The original Carry suite inherited standalone Cdp tests after its own setup had
already wired the allocator. Two inherited recovery tests attempted another wire
and hit the intended set-once guard (`contracts/Cdp.sol::setCuratorAllocator`).
The repair extracts test-free setup/state/helpers into `CdpFixture`; `CdpTest`
and `CarrySpineTest` inherit that fixture separately (`test/Cdp.t.sol::CdpFixture`,
`test/CarrySpine.t.sol::CarrySpineTest.setUp`). All 145 original Cdp/Carry test
bodies remain unchanged; the standalone 130-test battery still executes.

```text
CdpFixture (test-free)
├─ CdpTest                  130 tests
└─ CarrySpineTest            10 tests
CS3Fixture
└─ CarrySpineWithdrawPokeTest  5 tests
```

`CS3MockTransmuter` now exposes cached `pairedAssetDecimals` and `pairedScale`,
using metadata and the shared normalizer (`test/CS3Fixture.sol::CS3MockTransmuter.constructor`).
Production-typed getter tests cover 0, 6, 18, 24 and 77 decimals, disabled-paired
identity defaults, and unsupported-decimal rejection. Their evidence concerns
identity getters and ABI/return types; the mock's conversion arithmetic was not
changed or proven equivalent to production (`test/CS3MockTransmuterIdentity.t.sol`).

Poke setup completes canonical vault wiring, curator acceptance and ownership
renunciation before listing (`test/CarrySpine.t.sol::CarrySpineWithdrawPokeTest.setUp`).
Local helpers then satisfy real admission backing before valid allocations.
They resolve the factory-created escrow and contribute only the positive shortfall
between `requiredBondForAum(trackedAum + incoming)` and `backedBond`, asserting
physical token movement and backing. They add no arbitrary bridge capital.
Where zero exposure is required, the helper reads and asserts it rather than writing it.
The 18-decimal assumption belongs only to these local test tokens/funding helpers;
it is not a production decimal restriction.

The funding anchors are `CarrySpineWithdrawPokeTest._fundRequiredPairedBond`,
`test/CS3Containment.t.sol::_fundedCvDeposit`,
`test/CS3CoverageGas.t.sol::_fundRequiredPairedBond`, and
`test/regression/ContainmentChainRecall.t.sol::_fundRequiredPairedBond`.
Four Containment test bodies change only deposit-helper call names, retaining
arguments, assertions and loss stimuli. Fourteen Recall test bodies gain setup
calls; original lines, amounts, rejected calls, assertions and hostile settings
remain in order. Gas fixture test bodies, thresholds, `_cool`, `_gasCold` and
`_gasWarm` remain unchanged; Recall's `_cappedUint` stipend remains unchanged.
Source-preservation inventories and fixture patches remain in
`/private/tmp/carry-fixture-compatibility`; the results JSON pins their paths and hashes.
Five gas tests passing does not establish that every logged headroom is positive
or that broader architecture questions are resolved.

The earlier consumer attempts recorded 31 passes and 29 admission failures:
Containment 4/11, Gas 2/3, Router 24/0 and Recall 1/15 (passed/failed).
Their raw logs and hashes remain in the historical-results section of the JSON;
the failures are not retroactively classified as passes.
The funded serial consumer runner passed Containment, then stopped with guard
exit86 during the Gas attempt. Later independent Gas and Recall runs supplied
the accepted terminal summaries above; the partial runner is not a full success.

Corrected targeted R4 run session34909 passed one test with 10,001 reported runs,
seed `0x5c3` supplied by the parent ([raw log](/private/tmp/carry-fixture-poke-10000-corrected-parent.log)).
It repeats an existing test and is not added to the 212-test primary total.
Earlier session90004 exited zero but matched no tests because the anchored
name filter missed the signature; it provides no pass evidence ([raw log](/private/tmp/carry-fixture-poke-10000-parent.log)).

All 216 final source/config inputs match the frozen [manifest](/private/tmp/carry-fixture-compatibility/FIXTURE_FUNDED_SOURCE_INPUTS.json),
SHA256 `fec79d1c37249e1a6bebfdcf312b68b78766a3805aa34ab463b862e2bceb3683`.
All 190 production sources are unchanged; the seven reviewed canonical test files
are byte-equal to scratch. Scratch config alone changes `src` from `contracts`
to `src-empty`; it matches the frozen baseline, not canonical configuration.
Current final pins do not imply every earlier path run executed all 216 inputs;
per-run input/command evidence is retained where a runner manifest recorded it.

The new identity file's targeted formatting check passed (parent-observed).
Known legacy formatting failures remain; there is no blanket formatting-green
claim. This work changes fixtures, not production code. It makes no full-system,
audit, activation, optimization or architecture-fix claim.
