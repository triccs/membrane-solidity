# Verified-property catalogue

A registry of properties currently anchored at each verification layer, with file:line pointers. Read this before adding a new property to avoid duplication.

When a property is added, link it here. When a property fails or is removed, remove the row.

## L1 — Lean theorems

| Property | Solidity site | Lean theorem |
|---|---|---|
| `mulRatio(n, num, den) ≤ n*num/den` | `contracts/lib/Math.sol` `mulRatio()` | `MembraneSpec/Arithmetic/DecimalMulRatio.exact` |
| `fee + (n − fee) == n` | `contracts/lib/Math.sol` `feeSplit()` | `MembraneSpec/Arithmetic/FeeSplit.exact` |
| additive over disjoint intervals | `contracts/lib/Math.sol` `accrueInterest()` | `MembraneSpec/Arithmetic/InterestAccrual.formula` |
| `isqrt` monotone + bounded | `contracts/lib/Math.sol` `isqrt()` | `MembraneSpec/Arithmetic/IsqrtMonotone.le` |
| `callerFee*repay ≤ coll` post-cap | `contracts/lib/Math.sol` `liqFeeCap()` | `MembraneSpec/Arithmetic/LiqFeeCap.safe` |
| VT/base round-trip | `contracts/lib/Math.sol` `vtRoundtrip()` | `MembraneSpec/Arithmetic/VTRate.roundtrip` |
| Waterfall sum-conservation | `contracts/lib/Math.sol` `trancheWaterfall()` | `MembraneSpec/Arithmetic/TrancheWaterfall.bounds` |

## L2 — Quint invariants (selection — full list in `specs/quint/`)

| Property | Module | Notes |
|---|---|---|
| `inv_max_ltv_capped` | `quint/organs/cdp.qnt` | maxLTV ≤ MAX_LTV_HARD_CAP across all collateral assets |
| `inv_rate_assurance_monotonic` | `quint/organs/ltv_disco.qnt` | VT/base rate non-decreasing over all state-changing actions |
| `inv_onboarding_borrows_capped` | `quint/solidity_lift/onboarding_borrow_cap.qnt` | Borrowing capped by lent-into-tranche during the 90-day window |
| `inv_temp_ltv_immutable` | `quint/solidity_lift/onboarding_window.qnt` | `temp_ltv` cannot change post-registration |
| `inv_fixed_rate_cap_holds` | `quint/solidity_lift/fixed_rate_cap.qnt` | Fixed-rate exposure ≤ 20% of total debt (Stream 6 lift) |
| Cross-organ revenue conservation | `quint/compositions/revenue_flow.qnt` | RevDist ↔ Disco ↔ Lender flow balances |

## L3 — Certora rules

| Spec file | Property |
|---|---|
| `certora/Fee.spec` | feeSplit exactness |
| `certora/Interest.spec` | accrueInterest formula matches Lean |
| `certora/Isqrt.spec` | isqrt monotone + bound |
| `certora/LiqFeeCap.spec` | post-cap fee never exceeds collateral leg |
| `certora/MulRatio.spec` | mulRatio one-ulp slack |
| `certora/VaultRate.spec` | vtRoundtrip safety |
| `certora/Waterfall.spec` | tranche waterfall sum conservation |

## L4 — Foundry property fuzz (selection)

| Property | Test |
|---|---|
| `recalculateFixedRate` clamp & monotone | `test/Stream3/CdpFixedRateSymbolic.t.sol::test_Fuzz_RecalculateClampMonotone` |
| `applyDeltaToCaps` inverse | `test/Stream3/CdpFixedRateSymbolic.t.sol::test_Fuzz_ApplyDeltaInverse` |
| Fixed-rate cap predicate correctness | `test/Stream3/CdpFixedRateSymbolic.t.sol::test_Fuzz_CapPredicateCorrectness` |
| Segment-split sum conservation | `test/Stream3/CdpFixedRateSymbolic.t.sol::test_Fuzz_SegmentSplitSumsConserved` |
| Bridge recovery funded target is invariant to installment partition | `test/BridgeRecoveryLedger.t.sol::testFuzz_FragmentedFundingMatchesCumulativeFormula` |

## L5 — Foundry stateful invariants

| Invariant | Handler |
|---|---|
| `invariant_fixedRateCapNeverExceeded` | `test/Stream3/CdpFixedRateProperty.t.sol` |
| `invariant_pegAndRegularRatesIdentical` | `test/Stream3/CdpFixedRateProperty.t.sol` |
| `invariant_segmentAmountConservation` | `test/Stream3/CdpFixedRateProperty.t.sol` |
| Rate-assurance (per organ) | `test/invariants/<Organ>Invariants.t.sol` (16 organs) |
| Post-op solvency (Invariant B) | wired into every position-touching external in `Cdp.sol` |
| Curator carry-ledger live exposure equals Registry cache and settled ordinary observed-funded RateIndex membership; elapsed time alone does not advance checkpoint ghosts | `test/invariants/CuratorRegistryInvariants.t.sol::invariant_live_exposure_membership_and_quantization` |
| Every touched Curator RateIndex band has exact swap-pop page, live AUM, and bitmap occupancy; abandoned bands are empty and no within-band order is assumed | `test/invariants/CuratorRegistryInvariants.t.sol::invariant_swap_pop_member_index_consistent` |
| Curator cheapest-9% indexed-AUM aggregates conserve independent checkpoint-scoped carry-ledger facts | `test/invariants/CuratorRegistryInvariants.t.sol::invariant_rate_index_aggregates_conserved` |
| Declared obligations, pending activation, primary recordPayment, and atomic settlement cannot buy ordinary observed rank | `test/invariants/CuratorRegistryInvariants.t.sol::invariant_declaration_and_payment_cannot_buy_rank` |
| Failed carry-ledger exposure validation rolls Registry cache, index membership, and ledger state back atomically | `test/invariants/CuratorRegistryInvariants.t.sol::invariant_exposure_publication_is_atomic` |

## L6 — Differential replay scenarios

Per-organ TraceReplay subclasses under `test/differential/`. Each replays Quint-generated ITF JSON and asserts state-hash equality at every step. See `test/differential/TraceReplay.t.sol` for the base.

## L7 — Mutation campaigns

| Target | Last run | Mutators | Raw / post-triage kill rate | Survivors closed |
|---|---|---|---|---|
| `contracts/lib/CdpFixedRate.sol` | 2026-06-09 | AOR | 98.4% / **100%** | 1 (see `mutation_campaign/CdpFixedRate/REPORT.md`) |

(Add a row per campaign as it completes. See `mutation_campaign/<target>/REPORT.md` for per-target details and `references/mutation-method.md` for the loop.)

### Properties added by L7 triage

| Property | Test | Came from survivor |
|---|---|---|
| `fixedRateAggregateCapHolds` rejects nonzero equal sums when `totalDebtAfter==0` | `test/Stream3/CdpFixedRate.t.sol::test_Cap_ZeroTotalDebt_NonzeroEqualSums_Rejects` | CdpFixedRate AOR line 401 `+ → -` |
| `fixedRateAggregateCapHolds` rejects asymmetric nonzero leg when `totalDebtAfter==0` | `test/Stream3/CdpFixedRate.t.sol::test_Cap_ZeroTotalDebt_OnlyRegularLeg_Rejects` | companion coverage to the above |
