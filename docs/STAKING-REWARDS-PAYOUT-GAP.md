# FINDING: staking fee rewards are unwired AND claim pays nothing

**Date:** 2026-07-06 · **Branch:** frontend-support-views (found during W2 pendingRewards work) · **Severity:** design-intent question / potential HIGH if staking revenue is intended

## Two independent gaps

1. **No producer.** `Staking.depositFee` (Staking.sol:346) auth-lists three fee sources — RevenueDistributor, positions (CDP), auction — "when wired". Repo-wide grep: **no production contract calls it**; RevenueDistributor.sol does not reference Staking at all. Only test/Staking.t.sol exercises it. The RevDist split routes revenue junior/senior/disco/reserve (BAD_DEBT_WATERFALL §1) + founder skim (STEP D-2.5); stakers receive nothing.

2. **No payout.** `Staking.claimRewards` (Staking.sol:402-416) computes `claimed`, **zeroes the user's accrual** (`lastIdx[user][i][denom] = cur`), emits `RewardsClaimed`, and returns — **no transfer, no mint**. Its own natspec says "total minted to `sendTo`". `depositFee` is likewise accounting-only (no token pull), so Staking never holds fee tokens to pay out.

## Consequences
- If staking fee revenue is INTENDED in the port: users who call `claimRewards` permanently burn their accrued rewards (accrual consumed, nothing received). Two fixes needed: (a) wire a fee source (RevDist leg or CDP/auction push: `safeTransfer` to Staking + `depositFee` call), (b) add `safeTransfer(denom, recipient, claimed)` (or mint) to `claimRewards`.
- If staking revenue was REMOVED by design (Rust-spec divergence like the MBRN-auction removal): the dead surface (`depositFee`, `claimRewards`, `accFeePerUnit`, `seenDenoms`, vestingRevMultiplier weighting) should be documented in known-by-design so audits don't re-flag, and ideally the misleading "minted to sendTo" natspec fixed. The frontend claims aggregator should then drop the staking-rewards leg entirely.

## Frontend note
The new `pendingRewards*` views (W2) are correct mirrors of the accrual math either way; today they will simply return 0 in production because no fees ever accrue.

## RESOLUTION (2026-07-06, protocol owner)
**KNOWN-BY-DESIGN: the Staking contract is not in use in the port — it earns nothing.**
No fee source will be wired; the payout-less `claimRewards` is dead surface, not a bug.
Consequences: parity audits must not flag staking revenue as drift; the frontend claims
aggregator's staking-rewards leg is naturally inert (staked totals stay 0) and the
pendingRewards views (W2) correctly return 0. The misleading "minted to sendTo" natspec
can be cleaned up whenever Staking.sol is next touched for real work.
