# Known red on the integration baseline

**Baseline:** `d21d7847` (`fix/q102-batch5`), CI run 45535259594, read 2026-12-20. **Machine list:** `known-red.json`. **Rule:** `docs/INTEGRATION-BRANCH.md`.

**79 tests fail in 7 of 13 chunks.** 71 distinct names are in the logs. Chunk 8 reports 31 failures and its log names 25.

The grouping below is by test name and message. No test was diagnosed. Each group needs an owner before launch.

## CI jobs

| Job | State on the baseline | Why |
|---|---|---|
| agent tooling gates | failure | State-machine conformance: the mirrored machines name functions that no longer exist |
| build / size gate | cancelled | The runner is shut down before the build ends. Three contracts are over the EIP-170 limit in any case |
| cold monolithic build gate | failure | The runner is shut down before the build ends |
| coverage | failure | The coverage build fails with a stack-depth error |
| deploy conformance (sim) | success |  |
| test (aggregate) | failure | Fails because test chunks fail |

## Failing tests by chunk

| Chunk | Failing tests |
|---|---|
| 5-dv-regr-diff | 16 |
| 6-stream-1-4 | 10 |
| 8-root-a | 31 |
| 9-root-b | 1 |
| 10-root-c | 12 |
| 11-root-d | 3 |
| 13-misc | 6 |

## Gas ceilings and gas snapshots (25)

| Chunk | Test | First message |
|---|---|---|
| 5-dv-regr-diff | `test_Gas_RepayUserDebt_WorstCase` | repayUserDebt exceeds Cdp.VENUE_CALL_GAS_LIMIT: 532571 >= 500000 |
| 5-dv-regr-diff | `test_Gas_claimUnstake_permissionlessMatureCrank` | claimUnstake gas ceiling: 84295 >= 50000 |
| 5-dv-regr-diff | `test_Gas_delayedExit_twoCallLifecycle` | async exit lifecycle gas ceiling: 236349 >= 185000 |
| 5-dv-regr-diff | `test_Gas_startCooldown_permissionlessDivestedCrank` | startCooldown gas ceiling: 152045 >= 140000 |
| 5-dv-regr-diff | `test_R136_5000Voters_allCount_andApplyCapGasIsFlat` | applyCap uses under 1 % of a transaction: 186429 >= 167772 |
| 8-root-a | `test_CallbackSnapshotsAndExactDepositRequestProgressCancelOrder` | ExternalCallFailed(0x40e58ee5) |
| 8-root-a | `test_GasAndBytecodeCeilings` x2 | assertion failed: 189539 >= 175000 |
| 8-root-a | `test_GasTailCursor_RealEmptyHeadsEventuallyReachHealthyTail` | healthy tail starved: 0 != 1000000000000000000000 |
| 8-root-a | `test_Gas_GainBearingFiveFactRedemptionFitsExistingCeiling` | gain-bearing five-fact journal exceeded existing ceiling: 2624661 >= 2460000 |
| 8-root-a | `test_Gas_HealthyFiveRealOwnerlessChildren` | healthy scale deferred unexpectedly: 1000000000000000000000 != 5000000000000000000000 |
| 8-root-a | `test_Gas_HealthyTenRealOwnerlessChildren` | first call served fewer than five healthy children: 1000000000000000000000 < 5000000000000000000000 |
| 8-root-a | `test_Gas_ScanFreeFirstMaturityCheckpointPersistentColdState` | checkpoint stipend lacks measured headroom: 534188 >= 525000 |
| 8-root-a | `test_Gas_TenChildrenIdleLiquidityServesWithoutVenueDrain` | idle-liquidity route gas ceiling: 1031267 >= 300000 |
| 8-root-a | `test_gas_coverageOf_isConstantInQueueLength_pairedInstance` | EvmError: Revert |
| 8-root-a | `test_gas_positionCoverage_threeVenues_tenVenueVaults` | EvmError: Revert |
| 8-root-a | `test_gas_retrievableCdt_bothInstances_mockVenues` | EvmError: Revert |
| 9-root-b | `test_R61_cycledDeposit_4000DeadVoters_applyCapGasIsThatOfOneVoter` | applyCap uses under 1 % of a transaction: 188742 >= 167772 |
| 11-root-d | `test_Gas_ColdRequestAndFinalize` | assertion failed: 503671 >= 500000 |
| 11-root-d | `test_Gas_ColdRequestAndProgress` | assertion failed: 511068 >= 500000 |
| 13-misc | `test_snapshot_R55` | r55_worst_call: liquidation gas rose above the committed snapshot: 5669651 > 4685802 |
| 13-misc | `test_snapshot_multiSlot` | multi_slot: liquidation gas rose above the committed snapshot: 1275209 > 1152565 |
| 13-misc | `test_snapshot_sharedPrincipal` | shared_principal: liquidation gas rose above the committed snapshot: 2004319 > 1741509 |
| 13-misc | `test_snapshot_smallFullClose` | small_full_close: liquidation gas rose above the committed snapshot: 797900 > 700390 |
| 13-misc | `test_snapshot_typical` | typical: liquidation gas rose above the committed snapshot: 1432345 > 1248368 |
| 13-misc | `test_snapshot_underwaterClose` | underwater_close: liquidation gas rose above the committed snapshot: 869750 > 741687 |

## Curator and carry accounting (declared rate, APR allowance, pending curator loss, allocator wiring) (27)

| Chunk | Test | First message |
|---|---|---|
| 5-dv-regr-diff | `testFuzz_R22_LossyBurnDebitsPureShareProRata` | PendingCuratorLoss(); counterexample |
| 5-dv-regr-diff | `test_R15_ExitCannotManufactureRate` | precondition: declared APR is canonical: 0 != 100000000000000000 |
| 5-dv-regr-diff | `test_R15_VenueMarkdownCannotBuyTopOfLadder` | precondition: declared APR is canonical: 0 != 100000000000000000 |
| 5-dv-regr-diff | `test_R22_AttackerCannotMoveAnotherMintersPrincipal` | PendingCuratorLoss() |
| 5-dv-regr-diff | `test_R22_LossyFullExitZerosAllocatorPrincipalAndTrackedAum` | PendingCuratorLoss() |
| 5-dv-regr-diff | `test_R22_MarkdownCannotDecoupleCostBasisBooks` | PendingCuratorLoss() |
| 8-root-a | `test_Allocate_CreditsActualReceivedWhenInputTokenChargesFee` | PairedAssetIdentityMismatch(0x5991A2dF15A8F6A256D3Ec51E99254Cd3fb576A9, 0x1aF7f588A501EA2B5bB3feeFA744892aA2CF |
| 8-root-a | `test_Allocate_RejectsFactoryVaultWithNonCanonicalAssetBeforeTransfer` | PairedAssetIdentityMismatch(0x5991A2dF15A8F6A256D3Ec51E99254Cd3fb576A9, 0x1aF7f588A501EA2B5bB3feeFA744892aA2CF |
| 8-root-a | `test_Allocate_RejectsVaultWithForeignRegistryBeforeTransfer` | EvmError: Revert |
| 8-root-a | `test_BadDebtRecoveryDue_RequiresActivePositionLiquidationContext` | CuratorAllocatorAlreadyWired() |
| 8-root-a | `test_CallbacksLogsAndInstructionOrder` | ExternalCallFailed(0x39018b8e) |
| 8-root-a | `test_CheckpointRejectsCounterIdentityTerminalAndAttemptContradictions` | ExternalCallFailed(0x39018b8e) |
| 8-root-a | `test_DepositBorrowAndCarry_FixedDestinationAndImmediateZeroInterestCoverage` | EvmError: Revert |
| 8-root-a | `test_ImmediatePartialAndImmediateTerminal` x2 | ExternalCallFailed(0x39018b8e) |
| 8-root-a | `test_Liquidate_TerminalBadDebtWithSurvivingDeploymentRecordsExactPositionCap` | CuratorAllocatorAlreadyWired() |
| 10-root-c | `test_AprAllowance_CapLimitsPaymentBelowGain` | lens applies allowance cap: 9808219178082191780 != 10000000000000000000 |
| 10-root-c | `test_AprAllowance_CarriesAcrossPositiveGainSettlements` | first unused slice carries: 58082191780821917808 != 60000000000000000000 |
| 10-root-c | `test_AprAllowance_PartialLiquidityConsumesOnceAndCarriesArrears` | unpaid half becomes arrears: 48082191780821917808 != 50000000000000000000 |
| 10-root-c | `test_AprAllowance_UnboundedAprCapsAtGainAndCarriesUnused` | unbounded APR allowance exceeds gain: 0 <= 100000000000000000000 |
| 10-root-c | `test_AprAllowance_ZeroGainSettlementPreservesElapsedHorizon` | live half-year allowance: 48082191780821917808 != 50000000000000000000 |
| 10-root-c | `test_CanonicalListedPrimaryVaultRoutesExactNativeAmountWithoutAdminToggle` | EvmError: Revert |
| 10-root-c | `test_CanonicalVaultFeeOnTransferPullRevertsAtomically` | EvmError: Revert |
| 10-root-c | `test_DeclareProtocolRate_SetsRegistryRateAnd7dGateBites` | registry declaredRate set via wrapper: 0 != 100000000000000000 |
| 10-root-c | `test_ListedPrimaryVaultWithWrongDistributorWireIsRejected` | EvmError: Revert |
| 10-root-c | `test_OwnerfulPrimaryFactoryVaultIsRejected` | EvmError: Revert |
| 10-root-c | `test_PrimaryVaultBoundToDifferentRegistryIsRejected` | EvmError: Revert |
| 10-root-c | `test_UnlistedPrimaryVaultIsRejectedBeforePull` | EvmError: Revert |

## Liquidation recall lanes (stable carry, stream 1 to 4) (13)

| Chunk | Test | First message |
|---|---|---|
| 5-dv-regr-diff | `test_StableCarry_RecallCures_Commits_KeeperPaid_NoTimer_NoSeizure` | a SETTLEABLE result was stashed |
| 5-dv-regr-diff | `test_VolatileCarry_RecallCures_KeeperPaid_NoTimerOnHealthyPosition` | settleable result, not the timer-only lane |
| 6-stream-1-4 | `test_ArmedTimer_RecallCures_ClearsTimer_PaysKeeper` | NOT the SavedByDelay lane |
| 6-stream-1-4 | `test_CreditPriceBelowPeg_RawLtvGovernsPay` | paid lane, not a revert |
| 6-stream-1-4 | `test_Delayed_RecallCures_PaysKeeper_NoTimerOnHealthyPosition` | settleable result |
| 6-stream-1-4 | `test_Delayed_RecallLeavesInBand_ArmsTimer_Unchanged` | timer-only lane |
| 6-stream-1-4 | `test_FeeBase_CappedAtOrdinaryTarget` | whole debt recalled: 0 != 950000000000000000000 |
| 6-stream-1-4 | `test_OptInInstant_RecallCures_CommitsRecall_NoTimer` | keeper paid on the recall: 0 !~= 973684210526315789500 (max delta: 1000000, real delta: 973684210526315789500) |
| 6-stream-1-4 | `test_RecallCures_CollateralExhausted_StampsDiscoClock_AndCloses` | settleable result, not the timer-only lane |
| 6-stream-1-4 | `test_SavedByDelay_NoRecall_StaysUnpaid` | timer-only lane: nothing debited, nobody paid |
| 6-stream-1-4 | `test_ZeroWindow_RecallCures_CommitsRecall_PaysKeeper_NoTimer` | settleable result |
| 6-stream-1-4 | `test_ZeroWindow_RecallDoesNotCure_ProceedsToCascade` | cascade result stashed |
| 11-root-d | `test_DebtDecrement_BacksTheBurn_ThroughTheRealCascade` | debt repaid = escrowed bid + virtual fill: 0 != 76000000000000000000 |

## Other (6)

| Chunk | Test | First message |
|---|---|---|
| 5-dv-regr-diff | `setUp` | EvmError: Revert |
| 5-dv-regr-diff | `test_R124_control_wiredRouter_wallSells_andTheRecordMatches` | the wall repaid: 0 <= 0 |
| 5-dv-regr-diff | `test_R124_noRouter_thinBid_lands_andOnlyTheQueueIsPaid` | the queue repaid the whole bid: 0 != 50000000000000000000000 |
| 8-root-a | `setUp` | EvmError: Revert |
| 8-root-a | `test_Correctness_CorrelatedFailuresRemainVenueLocalAtServiceStipend` | failed child not isolated: 0 <= 3888000 |
| 8-root-a | `test_CorrelatedRealChildren_RevertMalformedAndZeroProgressAreVenueLocal` | failed child not isolated: 0 <= 3888000 |

## Found by the fuzzer after checkpoint 0 (1)

These tests fail on the base commit when the counterexample is replayed. They are red only in a run where the fuzzer finds the case.

| Chunk | Test | What happens | State |
|---|---|---|---|
| 5-dv-regr-diff | `testFuzz_R22_LedgerTracksShareBasisAcrossSequences` | Two mark-downs leave the venue at 1 wei. The next allocation overflows in the test venue. `venueTotal` reads the failed call as 0. `CuratorVault.deposit` reverts with panic 0x11. | Not diagnosed. Seeds are in `known-red.json`. |
