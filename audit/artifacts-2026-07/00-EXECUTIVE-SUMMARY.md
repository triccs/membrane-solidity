# Executive Summary — 2026-07-05 security pass

> ## ✅ Remediation status (updated 2026-07-06)
> **All 5 in-scope criticals + 4 High findings are FIXED with regression tests; every affected
> suite is green.** Staking (C1, H9, H10) and Governance (C7, M3) were de-scoped by the owner —
> those contracts are not being deployed. See [06-REMEDIATION.md](06-REMEDIATION.md) for the
> fix + test map.
>
> | ID | Status | Test |
> |---|---|---|
> | C2 LtvDisco revenue snipe | ✅ fixed | `test_submitDeposit_C2_freshDepositCannotSnipeRevenue` |
> | C3 LE over-seizure | ✅ fixed | `test_LE_C3_QueueSeizureBoundedToBudget` + 2 rewritten |
> | C4 Vesting permissionless create | ✅ fixed | `test_AddAllocation_C4_NonOwnerCannotCreateViaTopUpPath` |
> | C5 Acquisition unbounded mint | ✅ fixed | `test_SendDisco_C5_SecondCallReverts` + rewritten happy-path |
> | C6 Transmuter escrow leak | ✅ fixed | `test_exitVault_C6_...` + `invariant_escrow_is_backed` |
> | H1 CDP ledger drift | ✅ fixed (6 sites) | `test_Repay_H1_LedgerTracksPrincipalNotInterest` |
> | H2 CDP segment DoS | ✅ fixed | `test_FixedSegments_H2_CappedPerPosition` |
> | H3 CDP fixed-cap ratchet | ✅ fixed (7 sites) | `test_FixedSegment_H3_EarlyRepayReleasesCap` |
> | H4 CDP fixed-cap denominator | ✅ fixed | `test_FixedCap_H4_EnforcedBasketWideNotPerPosition` |
> | H5 CDP cascade fault isolation | ✅ fixed | `test_BadDebt_Cascade_H5_RevertingAbsorberDoesNotBrick` |
> | H11 Vault silent partial payout | ✅ fixed | `test_withdraw_H11_RevertsBeyondRealLiquidity` |
> | H12 V3 route ranking (spot→TWAP) | ✅ fixed | `test_RouteTvl_H12_UsesTwapNotSpotLiquidity` |
> | H7 LiqQueue dust-bid min validation | ✅ fixed | `test_constructor_H7_RejectsZeroMinimumBid` |
> | H13 Chainlink sequencer + round checks | ✅ fixed | `test_chainlink_H13_*` (3) |
> | H14 Oracle deviation-anchor ratchet | ✅ fixed | rate-limit+clamp (65 Oracle green; ratchet test deferred — no median-commit harness) |
> | M1 Oracle breaker on route path | ✅ fixed | `getPrice` consults breaker on all paths |
> | M2 LE bad-debt double-booking | ✅ fixed | `test_Liquidate_BadDebt_*` (converted) |
> | M6 LtvDisco stale vote weight | ✅ fixed | `completeUnstake` clears over-stake votes |
> | L1 CDP daily-quota genesis brick | ✅ fixed | `test_WindowQuota_OnFreshBasket` |
> | L9 DecimalNormalizer unchecked mul | ✅ fixed | multiply now checked |
> | H6 LiqQueue premium dead code | 🟡 deferred | model re-architecture — see 06 |
> | H8 Transmuter post-wipeout shares | 🟡 deferred | conflicts w/ senior-refill epochs — see 06 |
> | H15, M4, M5, L2/L3/L5/L6/L7/L10–L14 | 🟡 reviewed | accepted / defense-in-depth / documented — see 06 |
> | C1/C7/H9/H10/M3 (Staking + Governance) | ⬜ de-scoped | not deploying |

## Counts (proposed severity, post-verification)

| Severity | Count | Notes |
|---|---:|---|
| Critical | 6 | + 1 conditional (Governance interim-stub), + 1 rated High after mitigation review (Oracle breaker) |
| High | 12 | mix CONFIRMED / PLAUSIBLE |
| Medium | 6 | |
| Low / Info | 10+ | defense-in-depth, dead code, style |

## Critical findings (fix before mainnet)

| # | Contract | Title | Status | File:line |
|---|---|---|---|---|
| C1 | Staking | `claimRewards` computes rewards, advances watermark, but **never transfers/mints** — rewards silently lost | CONFIRMED ✔verified | Staking.sol:402-416 |
| C2 | LtvDisco | Fresh deposit claims a pro-rata slice of the **entire historical** revenue pool (`revenueClaimedOf` never initialized at deposit) | CONFIRMED ✔verified | LtvDisco.sol:1193-1216, 659-764 |
| C3 | LiquidationEngine | Passes **full** collateral as `sentAmount` while capping only the CDT budget → partial liquidation drains 100% of collateral for a fraction of value, books fictitious bad debt | CONFIRMED ✔verified | LiquidationEngine.sol:1410-1415 ↔ LiqQueue.sol:713 |
| C4 | Vesting | `addAllocation` skips `onlyOwner` when `vp_provided==false`; a registered-but-unfunded recipient self-assigns cap-headroom MBRN, instantly vested (`{cliff:0,linear:0}`) | CONFIRMED ✔verified | Vesting.sol:322-351 |
| C5 | Acquisition | `sendAcquisitionRewardsToDisco` mints caller-supplied `boostedAmount` with only a `>0` check; no re-entry guard on `sent_to_disco` | CONFIRMED ✔verified | Acquisition.sol:575-605 |
| C6 | Transmuter | `PROPORTIONAL` + `PAIRED`-fallback withdrawals pay from **raw** CDT balance, not netting `seniorRefillEscrow` (the `CDT` branch does) → ordinary exits drain the bad-debt refill reserve | CONFIRMED ✔verified | Transmuter.sol:1412-1449 |
| C7* | Governance | `submitProposal`/`castVote`/`endProposal` trust **caller-supplied** voting power & total stake; `stakingVotingPower` set but never read → arbitrary-call takeover | CONFIRMED mechanism ✔verified | Governance.sol:251-467 |

\*C7 is a **documented interim Phase-C stand-in** for the not-yet-wired Staking integration. It is a
complete governance-bypass primitive *as written* — treat as Critical unless Governance is
confirmed unwired/not-deployed. Do not ship it live.

**Rated High after mitigation review (agent proposed Critical):**
- Oracle `getPrice` route/median path returns before `_enforcePriceSafe`, so `circuitBreaker[asset]`
  is never consulted for route-mode assets (Oracle.sol:387). Downgraded because CDP's primary
  solvency paths gate on `isPriceSafe()` separately — exposure is limited to consumers that call
  `getPrice()` without the `isPriceSafe()` guard. Still fix it.

## High findings (condensed — full detail in 01)

- **CDP debt-ledger drift** — `creditMinted`/`totalBorrowedAgainstAsset`/`debt_total` incremented
  principal-only but decremented principal+interest → onboarding-window borrow-cap **bypass** under
  normal repayment. `Cdp.sol:1333-1334` vs `1772-1777`. CONFIRMED.
- **CDP unliquidatable-position DoS** — unbounded fixed-rate segment growth makes `liquidate()`
  exceed block gas. `Cdp.sol:1585-1637`. CONFIRMED.
- **CDP fixed-rate cap never decrements** on early repay/close/liq → permanent fixed-rate feature
  DoS. `Cdp.sol` (only decrement site is `_accrueAndExpireSegments`). CONFIRMED.
- **CDP aggregate fixed-rate cap** compares global numerator to per-position denominator.
  `CdpFixedRate.sol:389-413`. CONFIRMED.
- **CDP bad-debt cascade** has no `try/catch` across 4 sibling absorbers → one revert bricks **all**
  liquidations. `Cdp.sol:2375-2460`. CONFIRMED.
- **CDP `pullFee`/`sellCollateralViaWall`** trust engine-supplied `amount` with no bound (missing
  defense-in-depth). `Cdp.sol:3239-3305`. CONFIRMED-missing-bound.
- **LiqQueue `liqPremium` dead code** — premium tier never affects payout rate; price-discovery
  mechanism inert. `LiqQueue.sol:408,445,713`. CONFIRMED.
- **LiqQueue gas-DoS** — unbounded bids-per-slot + unvalidated `minimumBid` bricks liquidations for
  an asset. `LiqQueue.sol:361,1078`. PLAUSIBLE.
- **Staking `withdrawMatured` swap-and-pop** desyncs index-keyed `lastIdx` → reward double-claim
  (undoes ST-1 fix). `Staking.sol:293-318`. CONFIRMED.
- **Staking `unstake(partial)`** ignores requested amount, unbonds the **entire** stake.
  `Staking.sol:264-286`. CONFIRMED.
- **Vault ERC4626 missing `maxWithdraw` bound** — full share-burn with silent partial payout;
  front-runnable. `DeploymentVaultBase.sol:330-360`. CONFIRMED.
- **V3PoolSelector route ranking** uses flash-manipulable spot `liquidity()`, not TWAP depth.
  `V3PoolSelector.sol:176-192`. CONFIRMED.
- **Acquisition `accruePool`** has no access control — anyone pins CDP peg-debt bump rate to max.
  `Acquisition.sol:474-507`. CONFIRMED.
- **Oracle `lastGoodMedian` ratchet** — anchor never decays → permissionless boiling-frog price
  walk within `maxDeviationPct` per step. `Oracle.sol:379-390`. CONFIRMED mechanism.
- **Transmuter post-wipeout share resurrection** — `total_staked==0` mints 1:1 against stale
  `vault_token_supply`, robbing the next depositor. `Transmuter.sol:1230-1239`. PLAUSIBLE.

See [01-FINDINGS.md](01-FINDINGS.md) for Medium/Low and full scenarios.

## The one-sentence takeaway

Reentrancy/CEI discipline and the ERC4626 inflation defense are strong, but there is a **cluster of
value-integrity bugs in the reward/withdrawal accounting** (Staking pays nothing, LtvDisco/Vesting/
Acquisition mint or pay too much, Transmuter/LE leak reserved or excess collateral) — the recurring
theme is *an accounting mutation without a correctly-bounded matching transfer*, the exact omission
class the `evm-defi-audit` skill's debug log calls the top LLM-auditor blind spot.
