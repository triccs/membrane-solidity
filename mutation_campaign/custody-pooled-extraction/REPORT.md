# Custody pooled extraction regression and detector

2026-09-08. PORT-ONLY custody integration; no Rust or Quint custody analogue.

A healthy custodied-denom position below the $5 floor holds tokens in the CDP
pool and has no clone. Before the fix, `Cdp.pullFee` returned `false` without
transferring, and `sellCollateralViaWall` continued without setting `frozenSkip`.
`LiquidationEngine` treats both responses as successful extraction and debits
its remaining collateral. The fix chooses the clone only when attached;
otherwise both extraction routes use the existing guarded pooled transfer.

## Three artifacts

- Instance regressions: `test_Custody_PooledFeeActuallyTransfers` and
  `test_Custody_PooledSellWallActuallyTransfers` in
  `test/CustodyFloorRecycling.t.sol`. Each fails on an expected 1e18 recipient
  balance versus actual zero before the fix.
- Class detector: `testFuzz_Custody_ExtractionConservesTokens` varies requested
  amount, pooled/isolated holder, and fee/sell-wall route. It compares actual
  recipient and holder token balances, independent of the function's result.
- Wiring: all three are ordinary Foundry tests in the standard `test/` tree;
  `forge test` discovers them automatically.

## Negative control and validation

The regression tests and class detector were run against unmodified custody
code at integration checkpoint `9c83b838` before applying the fix. Both instance
regressions failed; the class detector failed on a pooled sell-wall request
for 96598173958200599 units with recipient balance zero. The separate owner-
policy regression also failed because explicit ensure created a clone at $4.

After the fix, the complete CustodyFloorRecycling suite passed: 8 tests,
0 failures, including 10,001 conservation fuzz cases (10,000 requested plus the
cached counterexample). Command:

```
forge test --match-path test/CustodyFloorRecycling.t.sol --fuzz-runs 10000 --threads 1 -vv
```

This is a targeted negative control, not a broad mutation campaign or a claim
of formal verification. Full integration validation is owned by the parent
all-branch merge task. Test outputs for this run are at
`/private/tmp/custody-regression-red-rerun.log` and
`/private/tmp/custody-regression-green.log` (ephemeral local evidence).

Compatibility validation also passed: 40 tests across
`UsdcBlacklistAuction.t.sol`, `LiquidationWiring.t.sol`, and
`integration/RevenueDistributionIntegration.t.sol`. Their first-deposit setup
now approves the CDP and reads the automatically attached clone afterward;
production subsequent-deposit approval routing is unchanged. Source-only
selector conformance and `DRIFT_BASE=eb6715d5` spec-drift checks passed (the
latter reports existing absent Rust-source references before `check_drift: clean`).
Full deploy simulation, full-suite execution and contract sizes were not run
in this custody lane due to the shared machine's disk/memory pressure.

## Independent-review follow-up: unavailable custody valuation

Fresh parent review found that the new permissionless reconcile trigger made
an existing `_reconcileCustody` fallback externally triggerable: with a
configured oracle whose `getPrice` reverts, `_resolvePricesView` substitutes
zero and an isolated position is swept into the pool and its clone recycled.
An unset-oracle check did not protect against a configured feed outage.

The additional instance regression is
`test_Custody_EnsureOracleRevertPreservesIsolation`. The class detector is
`testFuzz_Custody_UnavailableValuationCannotChangeIsolation`: it varies the
position amount, the failing mixed-collateral component (custodied USDC or
pooled ATOM), and the failure mode (price revert, unsafe price, safety-view
revert). It asserts unchanged clone identity, clone/pool balances and recycler
length during the failure, then restores valid below-floor pricing and asserts
that normal demotion resumes. Both tests are standard `forge test` cases.

Negative control: before the follow-up fix, both tests failed because the
permissionless ensure returned zero instead of the attached clone. The class
counterexample selected an unsafe USDC quote. Evidence:
`/private/tmp/custody-oracle-red.log`.

The fix reads complete safe prices locally within custody reconciliation and
returns before custody writes on any unavailable/unsafe component. The tolerant
`_resolvePricesView` helper and unrelated rate-engine semantics are unchanged.

Follow-up validation: all 10 CustodyFloorRecycling tests passed after the fix,
including 10,000 extraction-conservation fuzz cases and 10,001 unavailable-
valuation cases (the latter includes the cached negative counterexample).
Command: `forge test --offline --match-path test/CustodyFloorRecycling.t.sol
--fuzz-runs 10000 --threads 1 -vv`; output
`/private/tmp/custody-oracle-green.log`. This supersedes the earlier 8-test
floor result. The earlier 40-test compatibility run predates this follow-up;
no additional compatibility build was launched with only 176MiB disk free.
