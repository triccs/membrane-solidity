# Money-paths-2 mutation campaign (Transmuter, Cdp, Oracle, LiqQueue, CapController)

**Date:** 2026-10-29
**Method:** targeted, hand-picked semantic mutants on load-bearing money-path
functions only, not whole contracts. This is the `scripts/targeted-mut-*.sh` model
used by `docs/W3-MUTATION-REPORT.md`: mutate one line in place, run the target's
suites, ALWAYS restore (`trap EXIT`, then `git diff --quiet` after every restore).
**Kill criterion:** a mutant is KILLED iff the suite goes RED on it. A run that
fails to compile counts as stillborn, not as a kill (none occurred).
**Production code:** unchanged. This branch adds scripts, tests and this doc only.

## Runners

| Campaign | Runner | Suites in the sandbox |
|---|---|---|
| Transmuter | `scripts/targeted-mut-transmuter.sh` | `Transmuter`, `TransmuterDrawTracker`, `TransmuterPairedDecimals`, `TransmuterGlobalSenior`, `TransmuterW6`, `Hp50SharedPrincipal`, `invariants/TransmuterInvariants`, **`TransmuterMoneyPathKill` (new)** |
| Cdp (+ `CdpInternal`) | `scripts/targeted-mut-cdp.sh` | `Cdp`, `Cdp.ltvGlide`, `LiquidationWiring`, `LiquidationQueueWiring`, `SupplyCapDecimals`, `invariants/CdpInvariants`, `regression/Bug03`, **`CdpMoneyPathKill` (new)** |
| Oracle | `scripts/targeted-mut-oracle.sh` | `Oracle`, `Oracle4626Adapter`, `Stream1/{MedianTwap,RouteHealth,RouteVoting,UnifiedPricePath}`, **`OracleMoneyPathKill` (new)** |
| LiqQueue | `scripts/targeted-mut-liqqueue.sh` | `LiqQueue`, `LiqQueueDeferredDifferential`, `invariants/LiqQueueInvariants` |
| CapController | `scripts/targeted-mut-capcontroller.sh` | `CapController`, `invariants/CapControllerInvariants`, **`CapControllerKill` (new)** |

Shared helpers: `scripts/mut-sandbox-lib.sh`. Invariant suites run at 32 x 25
(override with `FOUNDRY_INVARIANT_RUNS/DEPTH`). `MUT_ONLY='<ERE>'` re-runs a
subset of mutants, for example the survivors after a kill test is added.

### Three runner facts that change the numbers (read before reusing the model)

1. **`dynamic_test_linking = true` makes every in-place mutant falsely
   SURVIVE.** With forge 1.3.5, the incremental rebuild after a mutation
   recompiled ONLY the mutated contract ("Compiling 1 files"), and the tests
   ran against the stale linked bytecode. Probe: Transmuter
   `fee = (amount * uf)` -> `(amount + uf)` PASSED
   `test_transmute_pairedToCdt_chargesUsageFee` with linking on, and FAILED it
   (`100 != 1e18`) with linking off. `mut-sandbox-lib.sh` forces
   `FOUNDRY_DYNAMIC_TEST_LINKING=false`. **The older `targeted-mut-*.sh` scripts
   do not set this.** Whether their past results are affected depends on whether
   `dynamic_test_linking` was on when they ran (it is on in `foundry.toml` now).
   They should be re-run with the flag off before their numbers are cited again.
2. **Sparse sandbox.** Under `via_ir`, mutating `CapController.sol` and running
   one suite against the full `test/` tree recompiled 193 files (about 7 min per
   mutant on this 2-core box). Each campaign copies ONLY its suites (plus
   test-local imports) into `.mutsbx-<name>/` at the same depth as `test/`, so
   `../contracts/...` imports still resolve. It then points
   `FOUNDRY_SRC/TEST/SCRIPT/OUT/CACHE_PATH` there and disables the optimizer
   (semantics-preserving, about 4x faster). Result: 20 s to 2 min per mutant.
3. **Baseline gate.** Each runner first runs the unmutated sandbox and refuses
   to mutate if it is red. This caught
   `test_LiqQueue_D15_DrawAfterFold_CostsTheSameAsDrawWithoutFold`, a gas-threshold
   test (`> 100000` gas). It is red with the optimizer off on canonical code
   (`91116 <= 100000`), so it is excluded from the LiqQueue runs. A first LiqQueue
   pass without the gate credited it as a killer of 33 mutants. The numbers below
   come from the gated re-run.

## Result

| Organ (functions) | Mutants | Killed by pre-existing suite | Closed by new kill tests | Equivalent / unreachable | Post-triage kill rate |
|---|---|---|---|---|---|
| Transmuter: `_transmuteCore`, `_distributeFeeFromSwap`, `_currentUtilizationFeeWad`, `drawForVault`/`retireForVault`, `enterVault` cap/tallies, `_creditTranche`/`_burnShares`, `exitVault` split, `_shrinkSideTotals` | 40 | 26 | 12 | 2 (TM04, TM39) | **100%** (38/38 killable) |
| Cdp: `_increaseDebt`, `repay`, `liquidate`, `_applyPartialLiquidation`, `_closePositionFully`, Invariant B; `CdpInternal.insolvent`/`avgMaxLTV` | 37 | 19 | 18 | 0 | **100%** (37/37) |
| Oracle: `getPrice`, `_resolvePrice`, `_enforcePriceSafe`, `isPriceSafe`, `tripCircuitBreaker`, `_readUniswap`/`_tickToPrice`, `_isFresh`, `_deviationPct`, `_normalizedRoutePrice`, `_medianOf`, `commitMedianPrice` | 30 | 16 | 11 | 3 (OR10, OR18, OR27) | **100%** (27/27) |
| LiqQueue: `submitBid`, `retractBid`, `liquidate`, `claimLiquidations`, P/S accrual (`_calculateRemainingBid`, `_calculateLiquidatedCollateral`, `_slotView`, `_recordDraw`, `_processWaitingBids`) | 36 | 33 | 1 | 2 (LQ24, LQ35) | **100%** (34/34) |
| CapController: `updateOnSwap`, `_writeObservation`, `_evaluateControlLaw`, `_twap` | 16 | 4 | 9 | 3 (CC11, CC13, CC16) | **100%** (13/13) |
| **Total** | **159** | **98** | **51** | **10** | **100%** (149/149 killable) |

Raw kill rate before this branch's tests: Transmuter 65%, Cdp 51%, Oracle 53%,
CapController 25%, LiqQueue 92%. The repo gate for organs is >= 80% post-triage
(`membrane-validation-and-qa` section 6). Transmuter, Cdp, Oracle and
CapController were all below it on the existing suite. LiqQueue was already
well covered: its differential fuzz (`testFuzz_IdenticalOpSequences`) and the
D15 rounding-class suites kill most accrual mutants.

**No survivor revealed a production bug.** All 10 equivalent or unreachable
mutants sit on defensive clamps or on rails that are dead under the current
constants. Every survivor was either a test
gap (closed by a new test that is green on canonical code and red on the
mutant), or an equivalent or unreachable mutant (argued below).

## Mutants and how they were killed

### Transmuter (`contracts/Transmuter.sol`)

| ID | Mutation | Killed by |
|---|---|---|
| TM01 | STEP-1 gate `cdtIn && gated` -> `\|\|` | `test_transmute_allowlistedSkipsFee`, `test_transmute_pairedToCdt_chargesUsageFee` |
| TM02 | fee `amount * uf` -> `amount + uf` | `test_transmute_pairedToCdt_chargesUsageFee` |
| TM03 | `effectiveOffered = amount - fee` -> `amount` | `test_transmute_pairedToCdt_chargesUsageFee` |
| TM04 | `uf >= 1e18` -> `uf > 1e18` | **equivalent** (below) |
| TM05 | CDP dropped from fee exemption | `test_transmute_cdpCdtToPairedAllowed` |
| TM06 | HP-13 curve applied to the wrong direction | `test_utilizationFee_appliedOnPublicSwapOnly` |
| TM07 | LP floor `>` -> `>=` | `test_utilizationFee_atOneEqualsMax`, `test_retireForVault_exemptFromLpFloor_whilePublicPathReverts` |
| TM08 | LP floor ignores the incoming amount | same |
| TM09 | LP floor applied to vault retire (HP-23) | `test_retireForVault_exemptFromLpFloor_whilePublicPathReverts` |
| TM10 | decimal scale direction swapped | `test_transmute_cdtToPairedScalesDown`, `..._pairedToCdtScalesUp` |
| TM11 | paired-balance check inverted | `test_transmute_cdpCdtToPairedAllowed` |
| TM12 | free-CDT check `<` -> `<=` | **`test_Kill_SwapExactlyAllFreeCdt_Succeeds` (new)** |
| TM13 | LP-floor accumulator dropped | `test_utilizationFee_atHalfEqualsBasePlusQuarterGap` |
| TM14 | accumulator charges gross `amount` | **`test_Kill_LpFloorAccumulator_ChargesNetOfFee` (new)** |
| TM15 | venue outflow books CDT units as paired | **`test_Kill_VenueOutflow_BookedInPairedUnits` (new, 6-dec)** |
| TM16 | venue return no longer decrements | **`test_Kill_VenueReturn_DecrementsDeployedPaired` (new)** |
| TM17 | RevDist slice `fee * pct` -> `fee + pct` | **`test_Kill_SwapFeeRouted_SplitsInFeeDenom` (new)** |
| TM18 | remainder = whole fee (double count) | same |
| TM19 | RevDist paid in the wrong denom | same |
| TM20 | local fee pot side swapped | `test_transmute_pairedToCdt_chargesUsageFee` |
| TM21 | `u^2` -> `u` | `test_utilizationFee_atHalfEqualsBasePlusQuarterGap` |
| TM22 | curve drops `baseFee +` | `test_utilizationFee_appliedOnPublicSwapOnly` |
| TM23 | `u > 1e18` clamp dropped | **`test_Kill_UtilizationFee_ClampedWhenSwapsPrecedeFirstLpDeposit` (new)** |
| TM24 | retire budget widened by `usdcIn` | `test_retireForVault_externalUsdcCreatesNoBudget` |
| TM25 | `drawnOf += cdtIn` (CDT units) | **`test_Kill_DrawBudget_BookedInPairedUnits` (new, 6-dec)** |
| TM26 | `retiredOf` not committed | `test_retireForVault_revertsOverBudget` |
| TM27 | cap comparison `>` -> `<` | **`test_Kill_CapGate_AdmitsAtCap_RefusesPastCap` (new)** |
| TM28 | deposit's CDT counted as paired | **`test_Kill_CapGate_CdtDepositNotCountedAsPaired` (new)** |
| TM29 | tranche sum check `!=` -> `>` | `test_enterVault_revertsSumMismatch` |
| TM30 | LP accumulator += `funds` | `test_equalDollarsMintEqualShares` |
| TM31 | `fundsPaired` not scaled | `test_alignmentGateComparesDollars` |
| TM32 | share-mint ratio inverted | `test_tithe_electionChangeTakesEffectAtNextTouch` |
| TM33 | `TrancheWiped` guard inverted | `test_alignment_*` |
| TM34 | burn ratio inverted | `test_absorbFromSenior_stackedHaircuts_FIFO` |
| TM35 | over-burn guard `vt > bal + 1` | **`test_Kill_ExitOneMoreShareThanHeld_RevertsInsufficientShares` (new)** |
| TM36 | exit shortfall guard halved | `test_exitShortfallGuardCountsPairedValue` |
| TM37 | proportional split uses paired value | `test_exitVault_F4_proportionalPaysRecipientFullStake` |
| TM38 | exit ignores senior-refill escrow | `test_exitVault_C6_proportionalDoesNotDrainSeniorEscrow` |
| TM39 | `pairedOut <= pairedBal` clamp dropped | **equivalent** (below) |
| TM40 | `_shrinkSideTotals` cuts by the paired tally | `test_exit_partial_reduces_tallies_proportionally` |

### Cdp (`contracts/Cdp.sol`, `contracts/lib/CdpInternal.sol`)

| ID | Mutation | Killed by |
|---|---|---|
| CD01 | borrow insolvency pre-flight dropped | `test_IncreaseDebt_RevertWhenInsolvent` |
| CD02 | borrow `debtMinimum` halved | **`test_Kill_Borrow_BelowDebtMinimum_Reverts` (new)** |
| CD03 | `totalBorrowedAgainstAsset +=` dropped | `test_IncreaseDebt_BorrowCapDuringOnboarding_AllowsUnderCap` |
| CD04 | supply-cap `debt_total +=` dropped | **`test_Kill_Borrow_BooksSupplyCapDebtTotal` (new)** |
| CD05 | tail-merge `+=` -> `=` | `test_IncreaseDebt_MergesSegmentsAtSameRate` |
| CD06 | non-peg mint goes to `msg.sender` (operator) | **`test_Kill_OperatorBorrow_MintsToOwner` (new)** |
| CD07 | single-borrow-asset pin dropped | **`test_Kill_Borrow_SecondAssetLedger_Reverts` (new)** |
| CD08 | repay clamp to current debt dropped | `test_Repay_ExcessRefunded` |
| CD09 | excess refund dropped | `test_Repay_ExcessRefunded` |
| CD10 | interest-first split dropped | `test_ForwardInterest_*` |
| CD11 | burns interest as principal | `test_ForwardInterest_*` |
| CD12 | `pending_interest -=` dropped | **`test_Kill_Repay_InterestOnly_DebitsInterestNotPrincipal` (new)** |
| CD13 | LIFO segment drain halved | `test_Repay_PartialDrainsLifo` |
| CD14 | `_retireDebt(effectiveAmount)` | **`test_Kill_Repay_InterestOnly_DebitsInterestNotPrincipal` (new)** |
| CD15 | per-asset ledger debited by `effectiveAmount` | `test_Repay_H1_LedgerTracksPrincipalNotInterest` |
| CD16 | post-repay dust check dropped | **`test_Kill_Repay_LeavingDust_Reverts` (new)** |
| CD17 | liquidate solvency gate dropped | `test_Liquidate_RevertSolvent` |
| CD18 | post-unfreeze grace shortened | `test_Liquidate_RevertWithin1hPostUnfreezeGrace` |
| CD19 | LTV-must-not-rise check loosened 2x | `test_Liquidate_RaisingLtv_Reverts` |
| CD20 | venue-recall netting dropped | `test_F1_VenueRecall_PartialLiq_RetiresRecallOnce` |
| CD21 | full-vs-partial branch `&&` -> `\|\|` | `test_F1_PartialLiquidation_ReducesAndStaysOpen` |
| CD22 | partial `principalRepaid = debtRepaid` | **`test_Kill_PartialLiq_RetiresPrincipalNetOfInterest` (new)** |
| CD23 | partial `_retireDebt(debtRepaid)` | same |
| CD24 | `rem > orig` never-increase clamp dropped | **`test_Kill_PartialLiq_RemainingNeverExceedsHeld` (new)** |
| CD25 | seized collateral not debited from ledgers | **`test_Kill_PartialLiq_SeizureDebitsCollateralLedgers` (new)** |
| CD26 | full close retires interest as principal | **`test_Kill_FullClose_RetiresPrincipalOnly` (new)** |
| CD27 | full close retires nothing | same |
| CD28 | full close leaves `exists = true` | `test_Liquidate_PositionClosedAfterCascade_BlocksReplay` |
| CD29 | Invariant-B solvent early-return widened 2x | **`test_Kill_InvB_RefusesBorrowPastLineAtCreditPrice` (new)** |
| CD30 | `_ratioWorsened` operands transposed | `testFuzz_RatioWorsened_ZeroCollateralBranches` |
| CD31 | `_ratioWorsened` `>` -> `>=` | `testFuzz_RatioWorsened_ZeroCollateralBranches` |
| CD32 | `postColl == 0` branch loses `preColl != 0` | `testFuzz_RatioWorsened_*`, **`test_Kill_InvB_ZeroCollateralBranches` (new)** |
| CD33 | `preColl == 0` branch returns false | **`test_Kill_InvB_ZeroCollateralBranches` (new)** |
| CD34 | `_solvencyPair` ignores maxLTV | **`test_Kill_InvB_RefusesBorrowPastLineAtCreditPrice` (new)** |
| CI01 | `insolvent` `>` -> `>=` | **`test_Kill_Insolvent_ExactlyAtLine_IsSolvent` (new)** |
| CI02 | `cv == 0` returns false | `test_CdpInternal_InsolventNoCollatWithDebt` |
| CI03 | `avgMaxLTV` stops weighting | `test_Liquidate_*` (real-engine USDC suites) |

### Oracle (`contracts/Oracle.sol`)

| ID | Mutation | Killed by |
|---|---|---|
| OR01 | `getPrice` top-level breaker gate dropped | **`test_Kill_TrippedBreaker_BlocksRouteMedianPrice` (new)** |
| OR02 | adapter `ok=false` ignored | `test_oracle_adapterUnsafe_revertsAndUnsafe` |
| OR03 | median anchor band ignored in `getPrice` | `test_ExcessiveDeviation_FallsThroughToLegacy` |
| OR04 | USD-par cap inverted | `test_GetPrice_UsdParCapsAtOne` |
| OR05 | legacy `_enforcePriceSafe` call dropped | `test_GetPrice_OracleSourcesDisagree` |
| OR06 | stale fallback served | `test_ResolvePrice_FallbackStaleSkipped` |
| OR07 | fallback preferred over a live UV3 | `test_ResolvePrice_PrefersUniswap` |
| OR08 | disagreement bound doubled | `test_GetPrice_OracleSourcesDisagree` |
| OR09 | stale check `&&` inverted | `test_GetPrice_FallbackUsedWhenUniswapDown` |
| OR10 | `_enforcePriceSafe` breaker check dropped | **equivalent** (below) |
| OR11 | `isPriceSafe` breaker check dropped | **`test_Kill_TrippedBreaker_StaysUnsafeAfterSourcesReconverge` (new)** |
| OR12 | `isPriceSafe` disagreement bound doubled | `test_IsPriceSafe_FalseOnDeviation` |
| OR13 | `isPriceSafe` ignores the median anchor | **`test_Kill_MedianOutsideAnchorBand_IsUnsafe` (new)** |
| OR14 | `isPriceSafe` adapter forced true | `test_oracle_adapterUnsafe_revertsAndUnsafe` |
| OR15 | trip threshold halved | **`test_Kill_Trip_BelowThreshold_Reverts` (new)** |
| OR16 | trip without a UV3 reading | `test_TripCircuitBreaker_RevertsWhenUv3Down` |
| OR17 | staleness window doubled | `test_GetPrice_RevertsWhenStale` |
| OR18 | `updatedAt == 0` guard dropped | **equivalent** (below) |
| OR19 | deviation denominator `lo` -> `hi` | `test_GetPrice_OracleSourcesDisagree` |
| OR20 | negative tick rounded up | **`test_Kill_NegativeFractionalTick_RoundsDown` (new)** |
| OR21 | tick delta order swapped | `test_GetPrice_UsdParCapsAtOne` |
| OR22 | sub-18 decimals scaled down | **`test_Kill_SixDecimalAsset_ScaledUp` (new)** |
| OR23 | inversion flag inverted | `test_GetPrice_UsdParCapsAtOne` |
| OR24 | terminal-quote normalization dropped | **`test_Kill_RouteNormalizedByExogenousQuotePrice` (new)** |
| OR25 | endogenous-quote exclusion dropped | same |
| OR26 | even median takes the upper middle | **`test_Kill_EvenMedian_IsMeanOfMiddlePair` (new)** |
| OR27 | insertion sort comparator inverted | **equivalent** (below) |
| OR28 | anchor jumps to the new median | **`test_Kill_AnchorStepBoundedAndRateLimited` (new)** |
| OR29 | anchor update ignores the 1h interval | same |
| OR30 | broken-TWAP route not skipped | `test_FiveRoutes_ThreeRevert_MedianOverSurvivors` |

### LiqQueue (`contracts/LiqQueue.sol`)

| ID | Mutation | Killed by |
|---|---|---|
| LQ01 | min-bid halved | `test_SubmitBid_RejectsBelowMinimum` |
| LQ02 | premium cap + 1 | `test_SubmitBid_RevertsPremiumAboveMax` |
| LQ03 | every bid admitted active | `test_ClaimLiquidations_SkipsWaiting`, `test_MultiTier_WithWaitingPromotion` |
| LQ04 | active tier total not increased | `testFuzz_IdenticalOpSequences`, `test_BatchDrawsOnOneTier_Accumulate` |
| LQ05 | bid pulls half the CDT | `testFuzz_IdenticalOpSequences` |
| LQ06 | bid id not advanced | `test_ClaimLiquidations_PartialAccrual` |
| LQ07 | retract owner check dropped | `test_RetractBid_RevertsNotOwner` |
| LQ08 | retract clamp dropped | `test_RetractBid_AmountAboveBidClampsToBid` |
| LQ09 | dust-residue check dropped | `test_RetractBid_RejectsDustResidue` |
| LQ10 | tier total not debited on retract | `testFuzz_IdenticalOpSequences` |
| LQ11 | retract does not pay accrued collateral | `test_DrainedBid_SurvivesAsDeadRecord_AndPaysTheSame` |
| LQ12 | retract skips accrual | `testFuzz_IdenticalOpSequences` |
| LQ13 | `wantTotal` not clamped to supply | `test_ClaimLiquidations_DrainsAccrued` |
| LQ14 | slot collateral pro-rated by supply | `test_BatchDrawsOnOneTier_Accumulate` |
| LQ15 | CDT budget debited by half | `test_Liquidate_LowestPremiumFirst` |
| LQ16 | refund of unallocated collateral dropped | **`test_Kill_EmptyQueue_RefundsAllCollateral`, `test_Kill_RoundingDust_RefundedNotStranded` (new)** |
| LQ17 | consumed CDT not burned | `test_Liquidate_BurnsCdt` |
| LQ18 | walk starts at max premium | `test_ClaimLiquidations_DrainsAccrued` |
| LQ19 | slot consumes beyond budget | `test_BatchDrawsOnOneTier_Accumulate` |
| LQ20 | waiting bids never promoted on liquidate | `test_MultiTier_WithWaitingPromotion` |
| LQ21 | claim owner check dropped | `test_ClaimLiquidations_RevertsNotOwner` |
| LQ22 | claim does not zero the paid amount | `test_D15_JoinMidDivergence_Seed424242_IsRoundingClass` |
| LQ23 | duplicate bid ids accepted | `test_ClaimLiquidations_RejectsDuplicates` |
| LQ24 | aggregate not zeroed on claim | **equivalent** (below) |
| LQ25 | claim pays half | `test_ClaimLiquidations_DrainsAccrued` |
| LQ26 | remaining bid ignores product | `testFuzz_IdenticalOpSequences` |
| LQ27 | scale-bump divide dropped | `test_LQ_D_12_ScaleBumpDuringPartialDraw` |
| LQ28 | cross-epoch wipe dropped | `test_CompactionGas_DeadVsLiveRecord` |
| LQ29 | second-scale portion ignored | `test_ScaleBumps_ReachScaleDiffTwo` |
| LQ30 | second portion not scaled | `test_ScaleBumps_ReachScaleDiffTwo` |
| LQ31 | sum update not product-weighted | `test_BatchDrawsOnOneTier_Accumulate` |
| LQ32 | product not shrunk | `test_BatchDrawsOnOneTier_Accumulate` |
| LQ33 | draw does not reduce tier total | `test_BatchDrawsOnOneTier_Accumulate` |
| LQ34 | draw does not book collateral | `test_ClaimLiquidations_DrainsAccrued` |
| LQ35 | accrual `+=` -> `=` | **equivalent** (below) |
| LQ36 | wait period ignored | `test_WaitingBids_PromoteOnLiquidate` |

### CapController (`contracts/CapController.sol`)

| ID | Mutation | Killed by |
|---|---|---|
| CC01 | external ratio from the in-Transmuter share | `testFuzz_capActivates_livenessAboveThreshold`, **`test_Kill_Twap_EqualsConstantExternalRatio` (new)** |
| CC02 | same-hour dedup dropped | `test_updateOnSwap_SameBucket_Dedup` |
| CC03 | cumulative not time-weighted | `testFuzz_capActivates_livenessAboveThreshold` |
| CC04 | control law reads the post-write timestamp | `testFuzz_capActivates_livenessAboveThreshold` |
| CC05 | 180-day age gate reduced to deploy time | **`test_Kill_MinProtocolAge_GatesTheLastHourBeforeDay180` (new)** |
| CC06 | activation gated on the FAST window | **`test_Kill_BaselineWindowMustFillBeforeActivation` (new)** |
| CC07 | 10% min-external threshold dropped | **`test_Kill_BelowMinExternalThreshold_CapStaysZero` (new)** |
| CC08 | gap = target (not target - cap) | **`test_Kill_FirstCapStep_ExactLevelTerm` (new)** |
| CC09 | derivative term sign inverted | `testFuzz_CapMonotone`, `testFuzz_CapBounded` |
| CC10 | 7-day elapsed clamp dropped | **`test_Kill_LargeGap_ElapsedClampedToSevenDays` (new)** |
| CC11 | 5pp weekly rail dropped | **unreachable** (below) |
| CC12 | per-week instead of per-year rate | **`test_Kill_FirstCapStep_ExactLevelTerm` (new)** |
| CC13 | `newCap <= 1e18` ceiling dropped | **unreachable in a test horizon** (below) |
| CC14 | TWAP `/ (elapsed + 1)` | **`test_Kill_Twap_EqualsConstantExternalRatio` (new)** |
| CC15 | TWAP tail index off by one | `testFuzz_capActivates_livenessAboveThreshold` |
| CC16 | `n > count` clamp dropped | **redundant** (below) |

## Survivor triage: equivalent and unreachable mutants

Each mutant below survived and could not be killed by a test. The argument
for each is stated so it can be checked. None of them hides a bug. The rails
they exercise are dead code under the current constants, so a governance
change to those constants would make them live again (noted per item).

- **TM04 (`uf >= 1e18` -> `uf > 1e18`, `Transmuter.sol:2052`).** `uf` is
  either `config.usage_fee` or `_currentUtilizationFeeWad()`, and both are
  `<= MAX_USAGE_FEE = 5e16`. `updateOperationalConfig` and `_validateConfig`
  (`Transmuter.sol:3448`, `:3620`) cap the config. The curve returns at most
  `maxFee`. `uf == 1e18` is unreachable, so `>=` and `>` agree on every
  reachable input.
- **TM39 (`if (pairedOut > pairedBal) pairedOut = pairedBal;` dropped,
  `Transmuter.sol:1881`).** Every `withdrawAs` branch sizes `cdtOut` so that
  `stake - cdtOut <= pairedVal = pairedBal * sc`. PROPORTIONAL gives
  `stake * pairedVal / available <= pairedVal` because `stake <= available`.
  For the CDT and PAIRED branches, either `cdtOut = stake - pairedVal` or
  `pairedVal >= stake`. So `pairedOut = (stake - cdtOut) / sc <= pairedBal`
  always holds, and the clamp is defensive.
- **OR10 (`_enforcePriceSafe` breaker check dropped, `Oracle.sol:591`).** Both
  callers already reject a tripped asset first: `getPrice` at `:425`, and
  `whenPriceSafe` is not applied to any function (grep: only the definition
  and NatSpec). It is a redundant second check.
- **OR18 (`_isFresh` `updatedAt == 0` guard dropped, `Oracle.sol:728`).** Every
  `_isFresh` call is guarded by `fb.valid &&` (`:552`, `:580`, `:597`). The
  only writer of a valid fallback stamps `updatedAt: block.timestamp`
  (`:280`), which is never 0 on a live chain. Defensive.
- **OR27 (insertion-sort comparator inverted, `Oracle.sol:1164`).** Sorting
  descending instead of ascending gives the same middle element (odd n) and
  the same middle pair (even n, then averaged). The median is
  order-direction invariant.
- **LQ24 (`claimableCollateral[asset][msg.sender] = 0` dropped,
  `LiqQueue.sol:1915`).** Proposal D15 made `claimableCollateral`
  WRITE-NEVER on a fresh deploy (`LiqQueue.sol:538-541`). No code path writes
  it, so `aggregate` from it is always 0 and the reset is a no-op. Kept only
  for ABI stability. If a migration ever seeds the mapping, this becomes live.
- **LQ35 (`pendingLiquidatedCollateral += liquidated` -> `=`,
  `LiqQueue.sol:2155`).** Every caller of `_accrueBid` (`retractBid` `:1492`,
  `claimLiquidations` `:1877`) zeroes `pendingLiquidatedCollateral` right after
  reading it, or pops the record. Waiting-bid promotion copies a waiting bid
  that never accrued, so its pending is 0. The field is therefore always 0 on
  entry to `_accrueBid`, and `+=` equals `=`. The view at `:2108` uses its own
  `+` and is unaffected.
- **CC11 (5pp weekly rail dropped, `CapController.sol:259`).** The rail binds
  only if `rateOfChange > WEEKLY_CAP * YEAR / WEEK = 2.607e18`. But
  `rateOfChange = levelTerm + derivTerm <= 1e18 + 1e18`, because the gap and
  the TWAP difference are both ratios `<= 1e18` and `LEVEL_SPEED = DERIVATIVE_MULT
  = 1e18`. The rail is dead under the current constants. Raising either speed
  constant above ~1.3 makes it live: re-run CC11 then.
- **CC13 (`newCap <= 1e18` ceiling dropped, `CapController.sol:263`).** The
  cap is reachable in principle, but a hourly-step simulation of the shipped
  control law at a sustained 100% external ratio reaches 0.44 after 30 weeks,
  0.63 after 52 weeks and 0.78 after 80 weeks. It approaches 1 asymptotically,
  over many years. A Foundry test that crosses 1e18 needs more than about
  10^5 observation writes. That is beyond a reasonable test budget, and the
  existing `testFuzz_CapBounded` / invariant `cap_bounded_by_one` hold over
  the reachable horizon. It is recorded as unreachable in test, not as
  equivalent.
- **CC16 (`n > count` clamp dropped, `CapController.sol:277`).** Every
  `_twap(window)` call is preceded by `count >= _windowSlots(window)` (`:164`,
  `:165`, `:226`, and the control law only reads FAST after the BASELINE
  check, with BASELINE > FAST). So `n <= count` already holds and the clamp
  never fires.

## New kill tests (all green on canonical code)

| File | Tests | Kills |
|---|---|---|
| `test/TransmuterMoneyPathKill.t.sol` | 10 (two contracts; one uses a 6-decimal USDC) | TM12, TM14, TM15, TM16, TM17, TM18, TM19, TM23, TM25, TM27, TM28, TM35 |
| `test/CdpMoneyPathKill.t.sol` | 13 (inherits `CdpTest`; adds an `InvBHarness`) | CD02, CD04, CD06, CD07, CD12, CD14, CD16, CD22-CD27, CD29, CD32-CD34, CI01 |
| `test/OracleMoneyPathKill.t.sol` | 9 | OR01, OR11, OR13, OR15, OR20, OR22, OR24, OR25, OR26, OR28, OR29 |
| `test/CapControllerKill.t.sol` | 8 | CC01, CC05-CC08, CC10, CC12, CC14 (some are also killed by older tests) |
| `test/LiqQueueMoneyPathKill.t.sol` | 2 | LQ16 |
| **Total** | **42** | |

The kill test for each mutant was confirmed by re-running that mutant with
`MUT_ONLY` after the test was added: RED on the mutant, GREEN on canonical
code. That pair is its negative control.

**Coordination with open PRs.** PR #22 (borrow line = `max_borrow_LTV`) changes
which line `increaseDebt`/`withdraw` gate on. The two Cdp tests that touch the
line were written to hold under both rules:
`test_Kill_Insolvent_ExactlyAtLine_IsSolvent` uses a 35% borrow and moves the
PRICE onto the liquidation line, and
`test_Kill_InvB_RefusesBorrowPastLineAtCreditPrice` uses a 40% borrow priced
at CDT = 2.0. No survivor here duplicates a PR #25 PoC. Those PoCs target route
manipulation and the single-pool crash fallback, and assert current
(vulnerable) behaviour. The Oracle kill tests here pin current CORRECT
behaviour (breaker latch, anchor step, normalization, tick math).

## Full suite

`scripts/test-chunked.sh` (THREADS=1, `--skip test/CuratorAprRate.t.sol`,
fork-only suites excluded), 2026-10-29, default `foundry.toml` profile
(optimizer on): **193 suites, 4848 passed, 0 failed, 1 skipped**. The master
baseline is 4676 / 0 / 1 across 187 suites. The +172 is the 42 new kill tests
plus 130 `CdpTest` tests that run a second time because `CdpMoneyPathKillTest`
inherits that fixture (the same pattern as `Cdp.ltvGlide.t.sol`).

## Reproduce

```
export PATH=$HOME/.foundry/bin:$PATH
bash scripts/targeted-mut-transmuter.sh   # 40 mutants
bash scripts/targeted-mut-cdp.sh          # 37
bash scripts/targeted-mut-oracle.sh       # 30
bash scripts/targeted-mut-liqqueue.sh     # 36
bash scripts/targeted-mut-capcontroller.sh  # 16
# optional: MUT_ONLY='TM12_cdt_avail_ror|TM14_accum_gross' to re-run a subset;
# MUT_LOG=<dir> for per-mutant logs; MUT_OUT_ROOT=<dir> for sandbox out/cache.
```

Measured 2026-10-29 on a shared 2-core box: about 2 min per Transmuter, Cdp
or LiqQueue mutant, and 20-40 s per Oracle or CapController mutant.
