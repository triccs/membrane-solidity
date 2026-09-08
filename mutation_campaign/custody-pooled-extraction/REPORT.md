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
