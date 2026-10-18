# R40 review PoCs (evidence archive)

These Foundry tests are the proofs of concept of the independent reviewer of the R40 fix. R40 is "zombie senior shares": membrane-solidity PR #12, merged as `82d6ba69`. The tests are kept as evidence for the board entries R25 and R47–R51 in `triccs/membrane-board`.

**Read this before you run them.** Most tests assert the ATTACK outcome ("observed: …"). A PASS means that the defect is still present. A FAIL at the attack assertion means that the defect is closed. Do not edit an assertion to make a test green.

Do not merge this directory into master as it is. The closed-finding tests below fail by design.

Run:

```
forge test --skip test/CuratorAprRate.t.sol --match-path 'test/r40review/*.t.sol' -vv
```

## Status on master `70f965e4` (contracts identical to `82d6ba69`), run 2026-10-18

| Test | Finding | Board | Result | Meaning |
|---|---|---|---|---|
| `R40Review.t.sol::test_F2_wipedSeniorWithGsExposure_neverReopens_vaultBricked` | F2 | R50 | PASS | open |
| `R40Review.t.sol::test_F2_wipedGlobalSenior_noRevenuePath_closedUntilEveryHolderExits` | F2 | R50 | PASS | open |
| `R40Review.t.sol::test_F3_bankedJuniorExitBudget_instantJuniorToSenior` | F3 | R25 | PASS | open |
| `R40Review.t.sol::test_F4_inflationRounding_victimLosesQuarter` | F4 | R48 | PASS | open |
| `R40ReviewLaunder.t.sol::test_F3b_freshSharesMoveThroughARipeIntentAfterOneHour` | F3b | R49 | PASS | open |
| `R40ReviewPooled.t.sol::test_P1_jitCapturesProRataShareOfPooledOrphanRevenue` | P1 | R51 | PASS | open |
| `R40ReviewPooled.t.sol::test_P3_zeroShareHaircut_refillIsUnclaimableForever` | P3 | R47 | PASS | open |
| `R40Review.t.sol::test_F1_moveIntoOrphanedTranche_moverGains` | F1 | R40 | FAIL | closed (`16e0b7f7`, `e34c48b3`) |
| `R40Review.t.sol::test_F1_oneWeiDepositCapturesOrphanSeniorRevenue_instant` | F1 | R40 | FAIL | closed (`16e0b7f7`, `e34c48b3`) |
| `R40ReviewF1Fix.t.sol::test_F1b_parkedJuniorRevenue_capturedByOneWeiHolderViaFlushHeld` | F1b | R40 | FAIL | closed (`e34c48b3`) |
| `R40ReviewF1Fix.t.sol::test_F1b_parkedSeniorRevenue_capturedInstantly` | F1b | R40 | FAIL | closed (`e34c48b3`) |
| `R40ReviewF1Fix.t.sol::test_F6_globalSeniorOrphanDust_blocksAssetSeniorRevenue` | F6 | R40 | FAIL | closed (`e34c48b3`) |
| `R40ReviewPooled.t.sol::test_P2_explicitSeniorDust_withGsExposure_noRevertNoHold` | F6 variant | R40 | PASS | asserts the safe outcome: the fix holds |
| `R40ReviewLedgerFuzz.t.sol::testFuzz_ledgerWired_moveNeverLowersOthers` | I1 | R40 | PASS | asserts the safe outcome (5,000 runs): the fix holds |

The committed regression twins of the closed findings assert the safe outcome. They are `test/regression/R40OrphanRevenue.t.sol` (F1b, F6) and the F1 tests in `test/TrancheMove.t.sol`.

`ProdLikeCollateral` is defined in `R40Review.t.sol`. The other files import it.
