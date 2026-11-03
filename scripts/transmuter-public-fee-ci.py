#!/usr/bin/env python3
"""Fixed EF15 public-fee/native-preview integration verification; native execution requires hosted Linux.

Only process/evidence primitives are ported from the published provenance below.
No O11 modes, tests, production code or baseline are imported.
"""
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import selectors
import time
import signal
import subprocess
import sys

BASE = 'ef15d946774860e74f378b1a501abcd4c57a2dfb'
APPROVED_PATCH_RECEIPT_SHA256 = '7cf9a5f23671b49b7e4a29a1efcf18504f235e83494eb6346e27f215852d71e4'
FOUNDRY = 'b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2'
STREAM_LIMIT = 16777216
EVIDENCE_LIMIT = 134217728
PROVENANCE = {'commit': '16b8c6a730182e7c34dc9d61eaf4d037492135fb', 'path': 'scripts/carry-start-frame-ci.py', 'file_sha256': '2fb2ca50acfe7a98014dd8f4d3e48337cdd969453969db453a591e5386ba459f', 'top_level_ast_sha256': {'require': '3556eb1cffa77b59708effb35bbbb8700a070e559f026d4a2e1d42d33d8d42dc', 'hosted': '3e58ee6e5af13b624ab112f5e8019f5241045a063ad83f0a455aca32f866d026', 'validated_tests': '08ea0646c973cc3f59715fb3200e67217b1379cdfeada7acd96d8e08bed504c3', 'results': 'bb78107066d064633ef7bd9531be0366fc50477a3c1201726e86b81d6bf302f7', 'collected_results': '7d355afb96567d2b1cd16e548454f75af5f8db1f9f23ce43e126125afe6d52e1', 'bounded_read': 'bfff545d58b4b4faf139a765ce004263433b618527ebe664b2761578ed07555c', 'digest': '8b3ca6b2a5d94762a1d7392c51e66a6b929417a378560c35a456c2d9d38422d2', 'budget': 'd2b58bd55ee7ba227f5362dec563ba0f46d100c82658a2b66689d08bd8810096', 'action_tool': '071ee1f4e4e414de53a88a47a6158623bcb82b3182102f91cee1876cd42c762e', 'release_identity': 'f6c43b12ab674443d31ce2169eaaa25258af3030dc5800d5b8e0bb62590d3ff5', 'OwnedChild': '6c1379fc27b5415595116422d67829a33be1f945f09665a3bace353b3796e83f'}, 'main_helpers_ast_sha256': {'save': '446c41e063b28a3b18656a8acb11e7db5b22234b0750a5f86d4f4ce252f93188', 'cancellation': 'a267cd6ffd4bcccf68b0626f66ff952c4b7d0abf5d74675124e2d2be8371075c', 'stop': '365d08d8a582db67c7c502a6c4183e50e4dd7c0e282bfb5855fd89f8b7664b6d', 'checkpoint': '11b572b8c8f5fc4f0f76d30a705bc3b83241c042b33f862885348291d1067b13', 'run': '911174cda40c43aacd64d30d132a384e0e1a6eb134ea71099758872d2048f94d'}, 'signal_registration_ast_sha256': '4abef620c43d046b83d5717277ecb521adc3aa2e9a38e531e502f276ce3059f5', 'finalization_ast_sha256': '96124b7dc7fa39e919e1fef1ac829488803441d3266fc2e996df38bd46c3186b'}
PRODUCTION_PATHS = ['contracts/Transmuter.sol', 'contracts/interfaces/ITransmuterDrawTracker.sol', 'contracts/lens/VaultLens.sol', 'contracts/vaults/CuratorVault.sol']
PRODUCTION_DIFF_SHA256 = 'b7cd0b86b340534a4d276dee0fc9973c3ff1f2c892b5dc5287d2980244652c84'
PRODUCTION_SOURCE_HASHES = {'contracts/Transmuter.sol': '666c1a6d196540cf628230ffe7b7cb3f181daa58188ca713068db7bb6efc858c', 'contracts/interfaces/ITransmuterDrawTracker.sol': '13ec0ff24535a5fe53e7c3ac1755a387f3245ad78a48ed4dafb901d2471c6387', 'contracts/lens/VaultLens.sol': 'd92c7a5b40099e79514bd8a1b82ba9062c1c0fed2b7ef065ada83d2d8a116f97', 'contracts/vaults/CuratorVault.sol': '90e8ff2622f73f313f1cba2ec0458d68f37e745087ded49633aa00209a2e0755'}
PRODUCTION_DIFF_ARGUMENTS = ['-c', 'core.quotePath=true', '-c', 'core.autocrlf=false', 'diff', '--no-ext-diff', '--no-textconv', '--binary', '--full-index', '--no-renames', '--diff-algorithm=myers', '--no-color', '--src-prefix=a/', '--dst-prefix=b/', '--unified=3', '-O/dev/null', 'ef15d946774860e74f378b1a501abcd4c57a2dfb', 'HEAD', '--', 'contracts', 'script']
PROTECTED = ['lib', 'specs/lean', 'foundry.toml', 'foundry.lock', 'remappings.txt', '.gitmodules', '.gitignore', '.github/workflows', 'scripts', 'test']
PROTECTED_EXCLUSIONS = [':(exclude)scripts/transmuter-public-fee-ci.py', ':(exclude)scripts/test_transmuter_public_fee_ci.py', ':(exclude).github/workflows/transmuter-public-fee.yml', ':(exclude)test/TransmuterFlatPublicFee.t.sol', ':(exclude)test/Transmuter.t.sol', ':(exclude)test/TransmuterDrawTracker.t.sol', ':(exclude)test/CuratorRecallRetirement.t.sol', ':(exclude)test/RealCuratorRevenueWiring.t.sol', ':(exclude)test/DeploymentVault/Recall.t.sol', ':(exclude)test/CuratorNativeDecimals.t.sol', ':(exclude)test/VaultLensNativeApr.t.sol']
TEST_SOURCE_HASHES = {'test/TransmuterFlatPublicFee.t.sol': 'b7ec5b262ae79d7dae136228bfb0900fd8264a752eed27251959106d327ad2ad', 'test/Transmuter.t.sol': '6b43bbab5846e0b0c255fda55b1d6666d663fee2c48fd79fcf5841bbfc98244c', 'test/TransmuterDrawTracker.t.sol': '4608a90890365133d8adb905879aa6a82e1526d8a1eb6732f8c9fec21dd94acf', 'test/CuratorRecallRetirement.t.sol': '79e90a48aea27f4b742b8fc4ffae7b56041e7c827f30cca273b725b856ade6ad', 'test/RealRevenuePathWiring.t.sol': 'cbb445d1d5316e64b7c43181b0f93fa64e4426202c54780a2c807beb3588cde0', 'test/RealCuratorRevenueWiring.t.sol': '6551e52f32f159e45f4ecb66355edf277c23df37ce61afceea63eabaf72f6443', 'test/DeploymentVault/Recall.t.sol': 'aaaa9b2eb60d0b3cec05f9c5c0d978682f20a271ab02e549cfa648730c88b34a', 'test/CuratorNativeDecimals.t.sol': '318356c49a89dd27c1879ecab1088ab4d93c3f2b994237334471b9cda1dddb15', 'test/VaultLensNativeApr.t.sol': '3fa5d075f9f833a606d60bda60fef3768c37b2fd66f6a4fa0ba1d823b843e453'}
MANIFEST = {
    'test/TransmuterFlatPublicFee.t.sol': {
        'TransmuterFlatPublicFeeZeroDecimalTest': set("""
            test_AllowlistDoesNotUnlockWalletCdtDirection test_AllowlistedPairedSwapIsFeeFree
            test_ContractSelfRemainsFeeExempt test_FlatFeeRealBalancesAndLocalPot
            test_FlatFeeRoutesToRealRevenueDistributor test_LegacyConfigZeroAndCapDoNotSetPublicRate
            test_LegacyFeeValidationRemainsCapped test_LpFloorRevertsBeforePullWithExactNetRequest
            test_NativeFeeQuantum test_UtilizationAndVolumeWindowDoNotChangePublicRate
        """.split()),
        'TransmuterFlatPublicFeeSixDecimalTest': set("""
            test_AllowlistDoesNotUnlockWalletCdtDirection test_AllowlistedPairedSwapIsFeeFree
            test_ContractSelfRemainsFeeExempt test_FlatFeeRealBalancesAndLocalPot
            test_FlatFeeRoutesToRealRevenueDistributor test_LegacyConfigZeroAndCapDoNotSetPublicRate
            test_LegacyFeeValidationRemainsCapped test_LpFloorRevertsBeforePullWithExactNetRequest
            test_NativeFeeQuantum test_SixDecimalHundredReceipt
            test_UtilizationAndVolumeWindowDoNotChangePublicRate
        """.split()),
        'TransmuterFlatPublicFeeEighteenDecimalTest': set("""
            test_AllowlistDoesNotUnlockWalletCdtDirection test_AllowlistedPairedSwapIsFeeFree
            test_ContractSelfRemainsFeeExempt test_FlatFeeRealBalancesAndLocalPot
            test_FlatFeeRoutesToRealRevenueDistributor test_LegacyConfigZeroAndCapDoNotSetPublicRate
            test_LegacyFeeValidationRemainsCapped test_LpFloorRevertsBeforePullWithExactNetRequest
            test_NativeFeeQuantum test_UtilizationAndVolumeWindowDoNotChangePublicRate
        """.split()),
        'TransmuterFlatPublicFeeTwentyFourDecimalTest': set("""
            test_AllowlistDoesNotUnlockWalletCdtDirection test_AllowlistedPairedSwapIsFeeFree
            test_ContractSelfRemainsFeeExempt test_FlatFeeRealBalancesAndLocalPot
            test_FlatFeeRoutesToRealRevenueDistributor test_LegacyConfigZeroAndCapDoNotSetPublicRate
            test_LegacyFeeValidationRemainsCapped test_LpFloorRevertsBeforePullWithExactNetRequest
            test_NativeFeeQuantum test_SubCanonicalBoundaryRetainsDustAndDoesNotChargeZeroOutput
            test_UtilizationAndVolumeWindowDoNotChangePublicRate
        """.split()),
    },
    'test/Transmuter.t.sol': {
        'TransmuterTest': set("""
            test_absorbFromJunior_drainedReturnsCapped test_absorbFromJunior_emptyTranche
            test_absorbFromJunior_happy test_absorbFromJunior_revertsNotCdp test_absorbFromSenior_noResidual
            test_absorbFromSenior_residualOpensEpoch test_absorbFromSenior_revertsNotCdp
            test_absorbFromSenior_stackedHaircuts_FIFO test_acquisitionView test_addRevenue_bumpsTrancheStake
            test_addRevenue_revertsZero test_addToRateHistory_dailyRateLimit
            test_alignment_allowsMovingTowardTarget test_alignment_allowsWithinLeeway_rejectsWorsening
            test_alignment_disabledByDefault test_alignment_effectiveTargetFloorFromDeployedPaired
            test_alignment_steersCompositionAfterSwapSkew test_applyConfigChange_acquisitionUpdate
            test_applyConfigChange_cdpUpdate test_applyConfigChange_cdpZeroReverts
            test_applyConfigChange_cdtDenom test_applyConfigChange_collateralUpdate
            test_applyConfigChange_pairedDenom test_applyConfigChange_revdistUpdate
            test_applyConfigChange_unknownReverts test_assertRateNonDecreasing_revertsOnDecrease
            test_assignBadDebt_revertsNotCdp test_assignBadDebt_routesJuniorThenSenior
            test_cancelSwitch_ownerOnly test_cancelSwitch_revertsUnknownId
            test_claimRefill_advancesCursorOnClosedEpoch test_claimRefill_cursorParksOnOpenEpoch
            test_claimRefill_excludesNewEntrants test_claimRefill_idempotent
            test_claimRefill_partialRefillCarriesEntitlement test_claimRefill_proRataPreHaircutDepositors
            test_claimRefill_userWithNoStakeNoOp test_constructor_revertsBadCfg
            test_constructor_revertsMaxMgtFeeCap test_constructor_revertsRevDistPctCap
            test_constructor_revertsSwitchingPeriodFloor test_constructor_revertsZeroToken
            test_distributeSwapFees_emitsTruthfulRemaining
            test_distributeSwapFees_emptyArraysCannotAnnihilatePot
            test_distributeSwapFees_fullCoverageAbsorbsRoundingRemainder
            test_distributeSwapFees_fullCoverageDistributesEverything
            test_distributeSwapFees_partialListGetsOnlyProRataShare
            test_distributeSwapFees_rejectsDuplicateTranche
            test_distributeSwapFees_repeatedPartialCallsConserveThePot
            test_distributeSwapFees_zeroStakedTrancheCannotAnnihilatePot
            test_enterVault_RejectsUnknownCollateralAsset test_enterVault_acquisitionPath
            test_enterVault_affiliateRegisteredAndNothingIsPaid test_enterVault_emitsAffiliateRegisteredWhenSet
            test_enterVault_juniorAndSenior test_enterVault_neverEmitsPhantomAffiliatePaid
            test_enterVault_revertsAmountsLengthMismatch test_enterVault_revertsLengthMismatch
            test_enterVault_revertsSumMismatch test_enterVault_revertsZeroFunds
            test_enterVault_revertsZeroFundsOnly test_enterVault_revertsZeroLength test_executeSwitch_happy
            test_executeSwitch_revertsAfterExpire test_executeSwitch_revertsBeforeUnlock
            test_executeSwitch_revertsUnknownId test_exitVault_C6_proportionalDoesNotDrainSeniorEscrow
            test_exitVault_acquisitionBypassesOnboarding test_exitVault_acquisitionStakeOverflowsDepositTotal
            test_exitVault_authRequiresSelfOrAcquisition test_exitVault_cdpBypassesIntentGate
            test_exitVault_decrementsPrincipalBase test_exitVault_juniorIntentBudgetConsumed
            test_exitVault_juniorRequiresIntent test_exitVault_resetsSeniorJoinedOnFullExit
            test_exitVault_revertsAmountsLengthMismatch test_exitVault_revertsInsufficientShares
            test_exitVault_revertsJuniorLengthMismatch test_exitVault_revertsSeniorDuringOnboarding
            test_exitVault_seniorPostOnboarding test_exitVault_supplyZeroPath
            test_materializeSnapshots_advancesCursor test_pruneExpiredIntent
            test_pruneExpiredIntent_idempotentOnUnknown test_reentrancyGuard_present
            test_refillSeniorClaim_FIFOAcrossStackedClaims test_refillSeniorClaim_fullDrainCapsAtOutstanding
            test_refillSeniorClaim_partialDrain test_refillSeniorClaim_revertsNotRevDist
            test_refillSeniorClaim_zeroNoOp test_repayUserDebt_DebitsUserAndRepaysCdp
            test_repayUserDebt_revertsZeroAmount test_requestSwitch_assignsId
            test_requestTrancheUpdate_netZeroOk test_requestTrancheUpdate_revertsAddLengthMismatch
            test_requestTrancheUpdate_revertsInsufficientUserShares test_requestTrancheUpdate_revertsNetZero
            test_requestTrancheUpdate_revertsNotOwner test_requestTrancheUpdate_revertsOnboarding
            test_requestTrancheUpdate_revertsRemoveLengthMismatch test_requireExitPermitted_noCollateralAllows
            test_seniorHaircut_exitBeforeHaircutSnapshotsCorrectly test_seniorHaircut_proRataAcrossManyUsers
            test_seniorHaircut_singleEpoch_stepwiseRefillToZero test_seniorHaircut_stackedFifoRefill
            test_setAffiliate_cappedAtLimit test_setAffiliate_registers test_setCompositionTarget_authAndBounds
            test_setDeploymentVenue_tracksOutflow test_transferDepositOwnership_PreservesEpoch
            test_transferDepositOwnership_revertsNotOwner test_transmute_allowlistedSkipsFee
            test_transmute_cdpCdtToPairedAllowed test_transmute_cdtToPairedRestrictedToCdp
            test_transmute_pairedToCdt_chargesUsageFee test_transmute_recordsHistoryAndVolume
            test_transmute_revertsInsufficientPaired test_transmute_revertsZeroAmount
            test_transmute_seniorEscrowNeverSwappable test_transmute_swapsAgainstTrancheCapital
            test_updateOperationalConfig_owner test_updateOperationalConfig_revertsCaps
            test_updateOperationalConfig_revertsMaxMgtFee test_updateOperationalConfig_revertsNotOwner
            test_updateOperationalConfig_revertsRevDistPct test_updateOperationalConfig_revertsSwitchingFloor
            test_updateVolumeWindow_rollsHistory
        """.split()),
        'TransmuterPhase234Tests': set("""
            testFuzz_tallies_accumulate_correctly testFuzz_tithe_identities
            test_absorbFromJunior_drainedReturnsCapped test_absorbFromJunior_emptyTranche
            test_absorbFromJunior_happy test_absorbFromJunior_revertsNotCdp test_absorbFromSenior_noResidual
            test_absorbFromSenior_residualOpensEpoch test_absorbFromSenior_revertsNotCdp
            test_absorbFromSenior_stackedHaircuts_FIFO test_acquisitionView test_addRevenue_bumpsTrancheStake
            test_addRevenue_revertsZero test_addToRateHistory_dailyRateLimit
            test_alignment_allowsMovingTowardTarget test_alignment_allowsWithinLeeway_rejectsWorsening
            test_alignment_disabledByDefault test_alignment_effectiveTargetFloorFromDeployedPaired
            test_alignment_steersCompositionAfterSwapSkew test_applyConfigChange_acquisitionUpdate
            test_applyConfigChange_cdpUpdate test_applyConfigChange_cdpZeroReverts
            test_applyConfigChange_cdtDenom test_applyConfigChange_collateralUpdate
            test_applyConfigChange_pairedDenom test_applyConfigChange_revdistUpdate
            test_applyConfigChange_unknownReverts test_appreciation_affiliateGetsFeeRatioAsPoints
            test_appreciation_depositorGetsRealizedGainAsPoints test_appreciation_flatPriceZeroAwardsNoRevert
            test_appreciation_partialExitApportionsBasis test_appreciation_pointsRevertExitStillSucceeds
            test_appreciation_pointsUnsetExitsUnchanged test_assertRateNonDecreasing_revertsOnDecrease
            test_assignBadDebt_revertsNotCdp test_assignBadDebt_routesJuniorThenSenior
            test_cancelSwitch_ownerOnly test_cancelSwitch_revertsUnknownId test_cdt_side_tracking_mixed_deposit
            test_cdt_side_tracking_pure_cdt_deposit test_cdt_side_tracking_pure_paired_deposit
            test_claimRefill_advancesCursorOnClosedEpoch test_claimRefill_cursorParksOnOpenEpoch
            test_claimRefill_excludesNewEntrants test_claimRefill_idempotent
            test_claimRefill_partialRefillCarriesEntitlement test_claimRefill_proRataPreHaircutDepositors
            test_claimRefill_userWithNoStakeNoOp test_constructor_revertsBadCfg
            test_constructor_revertsMaxMgtFeeCap test_constructor_revertsRevDistPctCap
            test_constructor_revertsSwitchingPeriodFloor test_constructor_revertsZeroToken
            test_denomination_choice_cdt_preferred test_distributeSwapFees_emitsTruthfulRemaining
            test_distributeSwapFees_emptyArraysCannotAnnihilatePot
            test_distributeSwapFees_fullCoverageAbsorbsRoundingRemainder
            test_distributeSwapFees_fullCoverageDistributesEverything
            test_distributeSwapFees_partialListGetsOnlyProRataShare
            test_distributeSwapFees_rejectsDuplicateTranche
            test_distributeSwapFees_repeatedPartialCallsConserveThePot
            test_distributeSwapFees_zeroStakedTrancheCannotAnnihilatePot
            test_drawForLiquidation_F5_clampsToEscrowFreeCdtWithoutReverting
            test_drawForLiquidation_F5_guardIgnoresRequestAndTestsClampedDraw
            test_drawForLiquidation_F5_ordinaryDrawStillPaysConsumerInFull
            test_enterVault_RejectsUnknownCollateralAsset test_enterVault_acquisitionPath
            test_enterVault_affiliateRegisteredAndNothingIsPaid test_enterVault_emitsAffiliateRegisteredWhenSet
            test_enterVault_juniorAndSenior test_enterVault_neverEmitsPhantomAffiliatePaid
            test_enterVault_revertsAmountsLengthMismatch test_enterVault_revertsLengthMismatch
            test_enterVault_revertsSumMismatch test_enterVault_revertsZeroFunds
            test_enterVault_revertsZeroFundsOnly test_enterVault_revertsZeroLength test_executeSwitch_happy
            test_executeSwitch_revertsAfterExpire test_executeSwitch_revertsBeforeUnlock
            test_executeSwitch_revertsUnknownId test_exitVault_C6_proportionalDoesNotDrainSeniorEscrow
            test_exitVault_F4_cdtBranchCombinesWhenNeitherLegCoversAlone
            test_exitVault_F4_multiTrancheExitIsAllOrNothing
            test_exitVault_F4_pairedCombinesWhenNeitherLegCoversAlone
            test_exitVault_F4_pairedFallsBackToCdtWhenPairedThin
            test_exitVault_F4_proportionalPaysRecipientFullStake
            test_exitVault_F4_proportionalShortfallDoesNotDipIntoEscrow
            test_exitVault_F4_revertsOnShortfallInsteadOfSilentUnderpay
            test_exitVault_F4_zeroPairedDeploymentCanStillExit test_exitVault_F4_zeroPairedDeploymentPaired
            test_exitVault_F4_zeroPairedDeploymentProportional test_exitVault_acquisitionBypassesOnboarding
            test_exitVault_acquisitionStakeOverflowsDepositTotal test_exitVault_authRequiresSelfOrAcquisition
            test_exitVault_cdpBypassesIntentGate test_exitVault_decrementsPrincipalBase
            test_exitVault_juniorIntentBudgetConsumed test_exitVault_juniorRequiresIntent
            test_exitVault_resetsSeniorJoinedOnFullExit test_exitVault_revertsAmountsLengthMismatch
            test_exitVault_revertsInsufficientShares test_exitVault_revertsJuniorLengthMismatch
            test_exitVault_revertsSeniorDuringOnboarding test_exitVault_seniorPostOnboarding
            test_exitVault_supplyZeroPath test_exit_cdt_when_available test_exit_full_reduces_tallies_to_zero
            test_exit_paired_when_available test_exit_partial_reduces_tallies_proportionally
            test_exit_proportional_splits_by_actual_balance
            test_history_juniorSeniorSwitchUpdatesBothIndependentHistories
            test_history_lifecycleAggregateAlwaysMatchesAuthoritativeSupplyIncludingFullWipe
            test_history_liquidationDrawAndRepaymentBurnFollowActualShares
            test_history_mintTransferOrdinaryExitAndFullExitRetainExactTime
            test_history_noOpAbsoluteSyncDoesNotAppendCheckpoints test_history_rejectsLateSacrificeLedgerWiring
            test_history_rejectsLateWiringAfterFullExit test_history_rejectsLateWiringAfterFullSlashLeavesShares
            test_history_validatesLedgerCodeAndExactBindingBeforeSetOnce test_initialize_with_cap_controller
            test_initialize_without_cap_controller test_materializeSnapshots_advancesCursor
            test_multiple_deposits_accumulate_tallies
            test_paidYieldMirrorExistingTransferAndExitHooksPreserveOwnership test_pruneExpiredIntent
            test_pruneExpiredIntent_idempotentOnUnknown test_reentrancyGuard_present
            test_refillSeniorClaim_FIFOAcrossStackedClaims test_refillSeniorClaim_fullDrainCapsAtOutstanding
            test_refillSeniorClaim_partialDrain test_refillSeniorClaim_revertsNotRevDist
            test_refillSeniorClaim_zeroNoOp test_repayUserDebt_C6_cannotRepayOutOfSeniorEscrow
            test_repayUserDebt_DebitsUserAndRepaysCdp test_repayUserDebt_revertsZeroAmount
            test_requestSwitch_assignsId test_requestTrancheUpdate_netZeroOk
            test_requestTrancheUpdate_revertsAddLengthMismatch
            test_requestTrancheUpdate_revertsInsufficientUserShares test_requestTrancheUpdate_revertsNetZero
            test_requestTrancheUpdate_revertsNotOwner test_requestTrancheUpdate_revertsOnboarding
            test_requestTrancheUpdate_revertsRemoveLengthMismatch test_requireExitPermitted_noCollateralAllows
            test_seniorHaircut_exitBeforeHaircutSnapshotsCorrectly test_seniorHaircut_proRataAcrossManyUsers
            test_seniorHaircut_singleEpoch_stepwiseRefillToZero test_seniorHaircut_stackedFifoRefill
            test_setAffiliate_cappedAtLimit test_setAffiliate_registers test_setCompositionTarget_authAndBounds
            test_setDeploymentVenue_tracksOutflow test_tallies_updated_on_enter_and_exit
            test_tithe_electionChangeTakesEffectAtNextTouch test_tithe_keeperFreeBoost_noCrankNeeded
            test_tithe_lossParipassu_claimsScaleUniformly test_tithe_orderIndependence_3userRegression
            test_tithe_pointsFlushFullYieldShare_depositorOnly test_tithe_previewMatchesActualExit
            test_tithe_transferMovesDebtProRata test_tithe_zeroRatioEveryone_bitIdenticalToLegacy
            test_transferDepositOwnership_PreservesEpoch test_transferDepositOwnership_revertsNotOwner
            test_transmute_allowlistedSkipsFee test_transmute_cdpCdtToPairedAllowed
            test_transmute_cdtToPairedRestrictedToCdp test_transmute_pairedToCdt_chargesUsageFee
            test_transmute_recordsHistoryAndVolume test_transmute_revertsInsufficientPaired
            test_transmute_revertsZeroAmount test_transmute_seniorEscrowNeverSwappable
            test_transmute_swapsAgainstTrancheCapital test_updateOperationalConfig_owner
            test_updateOperationalConfig_revertsCaps test_updateOperationalConfig_revertsMaxMgtFee
            test_updateOperationalConfig_revertsNotOwner test_updateOperationalConfig_revertsRevDistPct
            test_updateOperationalConfig_revertsSwitchingFloor test_updateVolumeWindow_rollsHistory
        """.split()),
    },
    'test/TransmuterDrawTracker.t.sol': {
        'TransmuterDrawTrackerTest': set("""
            testFuzz_arbitraryCirculatingCdtCannotReachCarrySelector
            test_carrySelector_prefundedFixtureCallerStillRejected
            test_drawCarryForVault_onlyCdpAndFixedDestination
            test_drawForVault_checkpointFailureRollsBackTokensAndCounters
            test_drawForVault_drawnAccountingIsMonotone test_drawForVault_happy
            test_drawForVault_revertsAfterDelist test_drawForVault_revertsInsufficientPaired
            test_drawForVault_revertsNotWiredWhileRegistryZero test_drawForVault_revertsUnlistedCaller
            test_owedPhiBlocksNewDrawButRetirementRemainsLive test_publicFee_appliedOnPublicSwapOnly
            test_publicFee_atHalfIsFiveBasisPoints test_publicFee_atOneIsFiveBasisPoints
            test_publicFee_atZeroIsFiveBasisPoints
            test_retireForVault_checkpointFailureRollsBackTokensAndCounters
            test_retireForVault_exemptFromLpFloor_whilePublicPathReverts
            test_retireForVault_externalUsdcCreatesNoBudget test_retireForVault_revertsNotWiredWhileRegistryZero
            test_retireForVault_revertsOverBudget test_retireForVault_withinBudget
            test_setCuratorRegistry_setOnce
        """.split()),
        'TransmuterRawExposureIntegrationTest': set("""
            test_ProductionCheckpointFailureRollsBackDrawAndTokenMovement
            test_ProductionCheckpointFailureRollsBackRedemptionCounter
            test_ProductionDrawRetireRedeemWritesExactExposureHistory
        """.split()),
    },
    'test/CuratorRecallRetirement.t.sol': {
        'CuratorRecallRetirementTest': set("""
            testFuzz_ClassDetector_RetirementEqualsMinActualAndExposure
            test_DownstreamRecallConversionFailureRollsBackEverything
            test_ExposureSyncFailureRollsBackRetirementSharesAndPrincipal
            test_ListedExtraFactoryCallerCannotConvertRecall
            test_NegativeControl_PublicPathChargesFeeAndUtilization
            test_PartialServiceReducesExposureOnlyByActualConvertedValue
            test_RecallRetirementIsExactAtDecimalBoundaries
            test_RecallRetiresExactExposureAndConvertsRemainderFeeFree
            test_ZeroRecallPreservesSharesPrincipalAndExposure
        """.split()),
    },
    'test/RealRevenuePathWiring.t.sol': {
        'RealRevenuePathWiringTest': set("""
            test_Distribution_ConservesEveryCollectedWei_AcrossRealOrgans
            test_Seam0_OldCanonicalCdtKey_IsDead_Tombstone
            test_Seam0_RealRepayCollectsCdtIntoRevDist_UnderCollateralDenom
            test_Seam1_FlushHeld_DeliversHeldCdt_SC1Fixed test_Seam1_SeniorHaircutRefill_RealTransmuter_MovesCdt
            test_Seam1_TrancheCredit_RealTransmuter_SC1Fixed
            test_Seam1_TransmuterAddRevenue_IsTheWorkingEntrypoint
            test_Seam3_RealCollateralGate_AcceptsOnboardedAsset
            test_Seam3_RealCollateralGate_RejectsGhostAsset_AddRevenue
            test_Seam4_PegDebt_RealCdpToRealTransmuter_SwapsCdtForPairedAsset
            test_Seam_DiscoExcessYield_RealLtvDisco_MovesCdtAndLedger
            test_Seam_FounderSkim_RealVault_ReceivesCdt
        """.split()),
    },
    'test/RealCuratorRevenueWiring.t.sol': {
        'RealCuratorRevenueWiringTest': set("""
            test_AprAllowance_CapLimitsPaymentBelowGain test_AprAllowance_CarriesAcrossPositiveGainSettlements
            test_AprAllowance_NonCdtPositiveGainPaysNetFlatFeeToRealRevenueDistributor
            test_AprAllowance_PartialLiquidityConsumesOnceAndCarriesArrears
            test_AprAllowance_UnboundedAprCapsAtGainAndCarriesUnused
            test_AprAllowance_ZeroGainSettlementPreservesElapsedHorizon test_DeclareProtocolRate_OnlyCurator
            test_DeclareProtocolRate_SetsRegistryRateAnd7dGateBites test_WalletCdtCannotRedeemThroughRealEngine
        """.split()),
    },
    'test/DeploymentVault/Recall.t.sol': {
        'DeploymentVaultRecallTest': set("""
            test_Gas_RepayUserDebt_WorstCase test_Gas_RetrievableCdt_WorstCase
            test_repay_cappedAtUserClaim_neverTouchesOthers test_repay_cdtVault_fullRecall_deliversToLE
            test_repay_onlyLiquidationEngine test_repay_recordsProbeFailureOnVenueWithdrawFailure
            test_repay_retrievableConsistentWithDelivery test_repay_usdcVault_convertsThroughTransmuter
            test_repay_venueBricked_servesBufferOnly test_repay_zeroRetrievable_returnsZeroNotRevert
            test_retrievable_cdtVault_minOfClaimAndLiquidity test_retrievable_neverExceedsUserClaim
            test_retrievable_returnsZeroWhileEntered test_retrievable_usdcVault_capsAtTransmuterLiquidity
            test_retrievable_usdcVault_respectsLpFloor
        """.split()),
    },
    'test/CuratorNativeDecimals.t.sol': {
        'CuratorNativeDecimalsTest': set("""
            test_AllocatorPrincipalAumAndVaultNavUseTheirDeclaredUnits
            test_RedemptionAndBufferRebalancePreserveNativeNavAndBaseline
            test_LensAprPreviewUsesNativeSixDecimalAllowance
            test_AprAllowanceIsConsumedCanonicallyWhileArrearsStayNative
            test_RetrievableAndRepayConvertClaimGatherAndSpendExactlyOnce
            test_RetrievableScalesNativeLpFloorOnlyAfterApplyingTheFloor
            test_SubNativeRecallDoesNotOverpayAndRetainsConversionDust
            test_AllocatorAcceptsEverySupportedPairedDecimalBoundary
            test_AllocatorAcceptsHighDecimalsThroughSeventySevenAndRejectsSeventyEight
        """.split()),
    },
    'test/VaultLensNativeApr.t.sol': {
        'VaultLensNativeAprTest': set("""
            testFuzz_NativeAprDecimalClass
            test_NativeAprEighteenDecimalIdentityAndArrears
            test_NativeAprZeroGainPreservesArrears
            test_NativeAprZeroGainSkipsOverflowingAllowanceConversion
            test_NativeAprSubNativeAllowanceFloorsToZero
            test_NativeAprUsesConstructorCachedPrecisionAfterMetadataChange
            test_NativeAprSeventySevenDecimalBoundary
            test_NativeAprHighDecimalConversionOverflowRevertsBeforeGainCap
            test_NativeAprAboveEighteenDecimalsScalesUp
            test_NativeAprArrearsAdditionAtUint256Boundary
            test_NativeAprZeroAllowanceDoesNotRecognizeGain
        """.split()),
    },
}


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def hosted(env, cwd, system):
    repo = env.get("GITHUB_REPOSITORY", "").split("/")
    require(len(repo) == 2 and all(re.fullmatch(r"[\w.-]+", x) for x in repo), "repository")
    exact = Path("/home/runner/work") / repo[1] / repo[1]
    require(system == "Linux" and env.get("RUNNER_OS") == "Linux"
            and env.get("RUNNER_ENVIRONMENT") == "github-hosted"
            and env.get("GITHUB_ACTIONS") == "true" and env.get("CI") == "true"
            and env.get("GITHUB_EVENT_NAME") == "pull_request"
            and env.get("GITHUB_WORKSPACE") == str(exact)
            and cwd == exact, "requires exact GitHub-hosted Linux PR workspace")


def validated_tests(raw, path, contract, expected):
    suites = json.loads(raw)
    require(isinstance(suites, dict) and set(suites) == {f"{path}:{contract}"}, "suite identity")
    tests = suites[f"{path}:{contract}"]["test_results"]
    require(isinstance(tests, dict) and len(tests) == len(expected) > 0, "nonzero test count")
    actual = {name.split("(", 1)[0] for name in tests}
    require(actual == expected, "named test coverage")
    return tests


def results(raw, path, contract, expected):
    tests = validated_tests(raw, path, contract, expected)
    require(all(test["status"] == "Success" for test in tests.values()), "test failure or skip")
    return sorted(tests)


def collected_results(raw, path, contract, expected, exit_code):
    tests = validated_tests(raw, path, contract, expected)
    statuses = [test["status"] for test in tests.values()]
    require(all(status in ("Success", "Failure") for status in statuses), "failure collection rejects skips")
    failed = "Failure" in statuses
    require(exit_code == (1 if failed else 0), "test result/exit status mismatch")
    return sorted(tests), failed


def bounded_read(path, limit=STREAM_LIMIT):
    with path.open("rb") as handle:
        raw = handle.read(limit + 1)
    require(len(raw) <= limit, "parsed file budget exceeded")
    return raw.decode()


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def budget(root, limit=EVIDENCE_LIMIT, file_limit=STREAM_LIMIT):
    total = 0
    for index, path in enumerate(root.rglob("*")):
        require(index < 30000 and not path.is_symlink(), "tree entry budget/symlink")
        if path.is_file():
            size = path.stat().st_size
            total += size
            require(size <= file_limit and total <= limit, "disk budget exceeded")


def action_tool():
    installation = (Path.home() / ".foundry").resolve()
    tool = (installation / "bin/forge").resolve(strict=True)
    require(tool.is_relative_to(installation) and os.access(tool, os.X_OK), "official installation path")
    with tool.open("rb") as handle:
        header = handle.read(20)
    require(len(header) == 20 and header[:6] == b"\x7fELF\x02\x01"
            and int.from_bytes(header[18:20], "little") == 62, "official x86-64 ELF required")
    return tool


def release_identity(raw):
    lines = raw.strip().splitlines()
    require(lines and lines[0] == "forge Version: 1.5.1-v1.5.1"
            and lines.count("Commit SHA: " + FOUNDRY) == 1
            and lines.count("Build Profile: maxperf") == 1, "exact Foundry identity")


class OwnedChild:
    """Never reap before ownership-checked group cleanup; cancellation is deferred."""
    def __init__(self, registry, args):
        self.proc = self.pid = self.anchor = None
        self.reaped = False
        registry.append(self)  # Before Popen: partial construction is registered.
        self.proc = subprocess.Popen(args, stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     start_new_session=True)
        self.pid = self.proc.pid
        self.anchor = self.identity()
        self.owned()

    def identity(self):
        parts = Path(f"/proc/{self.pid}/stat").read_text().rsplit(")", 1)[1].split()
        return int(parts[1]), int(parts[2]), parts[19]

    def owned(self):
        require(not self.reaped and self.proc is not None and self.anchor is not None
                and self.identity() == self.anchor
                and self.anchor[:2] == (os.getpid(), self.pid), "child ownership lost")

    def observed(self):
        self.owned()
        return os.waitid(os.P_PID, self.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)

    def group_alive(self):
        for path in Path("/proc").glob("[0-9]*/stat"):
            try:
                parts = path.read_text().rsplit(")", 1)[1].split()
                if int(parts[2]) == self.pid and parts[0] != "Z":
                    return True
            except (OSError, ValueError, IndexError):
                continue
        return False

    def close(self):
        if self.proc is None:  # Popen itself failed: no child exists.
            return
        self.owned()
        os.killpg(self.pid, signal.SIGKILL)  # Anchor remains unreaped, including normal exit.
        deadline = time.monotonic() + 5
        while self.observed() is None or self.group_alive():
            require(time.monotonic() < deadline, "bounded group cleanup failed")
            time.sleep(.02)
        self.owned()
        pid, status = os.waitpid(self.pid, os.WNOHANG)
        require(pid == self.pid, "nonblocking reap failed")
        self.reaped = True
        self.proc.returncode = os.waitstatus_to_exitcode(status)
        self.proc.stdout.close()
        self.proc.stderr.close()

    def capture(self, out, label, timeout, checkpoint):
        deadline = time.monotonic() + timeout
        sizes = [0, 0]
        with selectors.DefaultSelector() as selector, \
                (out / (label + ".log")).open("xb") as stdout, \
                (out / (label + ".stderr.log")).open("xb") as stderr:
            for index, pipe in enumerate((self.proc.stdout, self.proc.stderr)):
                os.set_blocking(pipe.fileno(), False)
                selector.register(pipe, selectors.EVENT_READ, (index, (stdout, stderr)[index]))
            while True:
                checkpoint()
                require(time.monotonic() < deadline, "command timeout")
                state = self.observed()
                for key, _ in selector.select(.05):
                    block = os.read(key.fileobj.fileno(), 65536)
                    if not block:
                        selector.unregister(key.fileobj)
                        continue
                    index, handle = key.data
                    sizes[index] += len(block)
                    require(sizes[index] <= STREAM_LIMIT, "output stream budget exceeded")
                    handle.write(block)
                    handle.flush()
                budget(out)
                for directory in (Path("out"), Path("cache")):
                    budget(directory, 2 * 1024**3, 256 * 1024**2)
                if state is not None and not selector.get_map():
                    require(state.si_code == os.CLD_EXITED, "command killed")
                    return state.si_status


def file_results(raw, path, contracts, exit_code):
    require(contracts and all(contracts.values()), "nonzero frozen manifest")
    suites = json.loads(raw)
    require(isinstance(suites, dict) and set(suites) == {f"{path}:{name}" for name in contracts},
            "exact contract-qualified suite set")
    named, failures = {}, []
    for contract, expected in contracts.items():
        single = json.dumps({f"{path}:{contract}": suites[f"{path}:{contract}"]})
        tests = validated_tests(single, path, contract, expected)
        statuses = {result["status"] for result in tests.values()}
        require(statuses <= {"Success", "Failure"}, "skipped or invalid test status")
        named[contract] = {name: result["status"] for name, result in tests.items()}
        if "Failure" in statuses:
            failures.append(contract)
    require(exit_code == (1 if failures else 0), "complete test results/exit-code mismatch")
    return named, failures


def verify_provenance():
    """Pure identity check; no external tools execute."""
    import ast
    module = ast.parse(Path(__file__).read_text())
    top = {node.name: node for node in module.body if isinstance(node, (ast.FunctionDef, ast.ClassDef))}
    nested = {node.name: node for node in top["main"].body if isinstance(node, ast.FunctionDef)}
    for scope, expected in ((top, PROVENANCE["top_level_ast_sha256"]),
                            (nested, PROVENANCE["main_helpers_ast_sha256"])):
        for name, identity in expected.items():
            require(hashlib.sha256(ast.dump(scope[name]).encode()).hexdigest() == identity,
                    "ported core AST changed: " + name)
    registration = next(node for node in top["main"].body if isinstance(node, ast.For)
                        and isinstance(node.target, ast.Name) and node.target.id == "sig")
    finalbody = next(node for node in top["main"].body if isinstance(node, ast.Try)).finalbody
    require(hashlib.sha256(ast.dump(registration).encode()).hexdigest() == PROVENANCE["signal_registration_ast_sha256"],
            "ported signal registration changed")
    require(hashlib.sha256(ast.dump(ast.Module(body=finalbody, type_ignores=[])).encode()).hexdigest()
            == PROVENANCE["finalization_ast_sha256"], "ported finalization/publication changed")


def main():
    root = Path.cwd().resolve()
    hosted(os.environ, root, platform.system())
    require(all(re.fullmatch(r"[0-9]+", os.environ.get(key, ""))
                for key in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT")), "run identity")
    out = root / ("carry-fee-preview-integration-evidence-" + os.environ["GITHUB_RUN_ID"]
                  + "-" + os.environ["GITHUB_RUN_ATTEMPT"])
    out.mkdir(exist_ok=False)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        output.write("owned=true\n")
    records, registry, cancelled = [], [], []
    finalizing = False
    verdict = {"status": "FAIL", "native_tests": "NOT RUN"}

    def save(name, value):
        raw = json.dumps(value, indent=2, sort_keys=True) + "\n"
        require(len(raw.encode()) <= STREAM_LIMIT, "metadata budget exceeded")
        temporary = out / (name + ".tmp")
        temporary.write_text(raw)
        temporary.replace(out / name)
        budget(out)

    def cancellation(signum, frame):
        if not cancelled:
            cancelled.append(signum)  # No exception/mask across Popen or registration.
        if finalizing:
            verdict.update(status="FAIL", error=f"cancelled during finalization: {signum}")
            raise RuntimeError(verdict["error"])

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, cancellation)

    def stop():
        for child in registry:
            if not child.reaped:
                child.close()

    def checkpoint():
        require(not cancelled, f"cancelled: {cancelled}")

    def run(label, args, timeout=60, accepted_exit_codes=(0,)):
        record = {"command": args, "label": label, "timeout_seconds": timeout}
        records.append(record)
        save("commands.json", records)
        try:
            checkpoint()
            child = OwnedChild(registry, args)
            checkpoint()
            record["exit_code"] = child.capture(out, label, timeout, checkpoint)
            require(record["exit_code"] in accepted_exit_codes, f"{label} failed")
            return bounded_read(out / (label + ".log"))
        except BaseException as error:
            record["error"] = f"{type(error).__name__}: {error}"
            raise
        finally:
            try:
                stop()
            finally:
                save("commands.json", records)

    def snapshot(label):
        command = ["git", "ls-files", "--recurse-submodules", "--", "contracts", "script", *PROTECTED]
        paths = run(label + "-inventory", command).splitlines()
        require(paths and len(paths) <= 30000 and len(paths) == len(set(paths)), "source inventory")
        hashes = {path: digest(root / path) for path in paths}
        save(label + "-hashes.json", hashes)
        return hashes

    before = None
    try:
        verify_provenance()
        save("provenance.json", PROVENANCE)
        save("approved-production.json", {"parent_receipt_sha256": APPROVED_PATCH_RECEIPT_SHA256,
             "baseline": BASE, "paths": PRODUCTION_PATHS, "diff_sha256": PRODUCTION_DIFF_SHA256,
             "source_sha256": PRODUCTION_SOURCE_HASHES, "git_arguments": PRODUCTION_DIFF_ARGUMENTS})
        save("manifest.json", {path: {contract: sorted(tests) for contract, tests in contracts.items()}
                               for path, contracts in MANIFEST.items()})
        save("context.json", {key: os.environ.get(key) for key in (
            "GITHUB_SHA", "GITHUB_REPOSITORY", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT",
            "PR_HEAD_SHA", "PR_BASE_SHA", "RUNNER_OS", "RUNNER_ENVIRONMENT", "FOUNDRY_PROFILE")})
        head = run("head", ["git", "rev-parse", "HEAD"]).strip()
        require(head == os.environ["GITHUB_SHA"], "tested merge SHA")
        parents = run("parents", ["git", "show", "-s", "--format=%P", "HEAD"]).split()
        require(parents == [os.environ["PR_BASE_SHA"], os.environ["PR_HEAD_SHA"]], "PR merge parents")
        require(not run("clean-source", ["git", "status", "--porcelain", "--untracked-files=no"]).strip(), "dirty source")
        run("protected-baseline", ["git", "diff", "--exit-code", BASE, "HEAD", "--", *PROTECTED, *PROTECTED_EXCLUSIONS])
        changed = run("production-paths", ["git", "diff", "--no-ext-diff", "--no-textconv", "--no-renames",
                                            "--name-only", BASE, "HEAD", "--", "contracts", "script"]).splitlines()
        require(sorted(changed) == sorted(PRODUCTION_PATHS), "exact approved production paths")
        production_diff = run("production-diff", ["git", *PRODUCTION_DIFF_ARGUMENTS])
        require(hashlib.sha256(production_diff.encode()).hexdigest() == PRODUCTION_DIFF_SHA256,
                "unapproved production diff")
        for path, expected in {**TEST_SOURCE_HASHES, **PRODUCTION_SOURCE_HASHES}.items():
            require(digest(root / path) == expected, "frozen input changed: " + path)
        run("dependencies", ["git", "submodule", "status", "--recursive"])
        dependency_lines = bounded_read(out / "dependencies.log").splitlines()
        require(dependency_lines and all(line.startswith(" ") for line in dependency_lines), "dependency pins")
        before = snapshot("before")
        forge = action_tool()
        tool_hash = digest(forge)
        save("tool.json", {"path": str(forge), "sha256": tool_hash})
        release_identity(run("forge-version", [str(forge), "--version"]))
        config = json.loads(run("forge-config", [str(forge), "config", "--json"]))
        require(os.environ.get("FOUNDRY_PROFILE") == "default" and config.get("solc") == "0.8.28"
                and config.get("optimizer") is True and config.get("optimizer_runs") == 200
                and config.get("via_ir") is True and config.get("dynamic_test_linking") is True,
                "normal EF15 compiler profile")
        suite_failures = []
        for index, (path, contracts) in enumerate(MANIFEST.items(), 1):
            label = f"suite-{index}"
            verdict["native_tests"] = "INCOMPLETE"
            raw = run(label, [str(forge), "test", "--match-path", path, "--json", "-vvv"], 850, (0, 1))
            named, failures = file_results(raw, path, contracts, records[-1]["exit_code"])
            save(label + "-results.json", {"path": path, "tests": named, "failed_contracts": failures})
            suite_failures.extend(f"{path}:{name}" for name in failures)
            require(action_tool() == forge and digest(forge) == tool_hash, "tool changed between suites")
            require(snapshot(label + "-source") == before, "source changed between suites")
        verdict.update(native_tests="FAIL" if suite_failures else "PASS", suite_failures=suite_failures)
        require(not suite_failures, "complete ordinary test failures collected")
    except BaseException as error:
        verdict.update(status="FAIL", error=f"{type(error).__name__}: {error}")
        raise
    finally:
        try:
            stop()
            if before is not None:
                require(snapshot("after") == before, "source changed during execution")
            finalizing = True
            checkpoint()
            if verdict["native_tests"] == "PASS" and "error" not in verdict:
                verdict["status"] = "PASS"
        except BaseException as error:
            verdict.update(status="FAIL", integrity_error=str(error))
            raise
        finally:
            try:
                save("verdict.json", verdict)
            except BaseException as error:
                # The original buffered writer is closed before FAIL reuses its path.
                verdict.update(status="FAIL", publication_error=str(error))
                save("verdict.json", verdict)
                raise


if __name__ == "__main__":
    require(sys.argv[1:] == [], "fixed lane accepts no selectors or overrides")
    main()
