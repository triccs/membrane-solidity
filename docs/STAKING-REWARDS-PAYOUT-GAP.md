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

## ADDENDUM (2026-07-30) — re-raised, re-confirmed de-scoped

C1 was independently rediscovered and re-reported. Re-verified against source: the resolution
above still holds, and the staking contract is confirmed not in the current deployment version.
No contract logic changed. The misleading natspec was cleaned up per the authorization above
(`Staking.sol` header item (1), the `lastIdx` declaration, and the `claimRewards` block now state
plainly that the function accrues without paying, and cite C1 + the two revival blockers).

Three things surfaced during that pass that are **not** logged in `audit/artifacts-2026-07/`
or `audit/Staking-parity.md`. Recorded here so the next audit doesn't re-derive them:

1. **Revival ordering is load-bearing.** H9 (`withdrawMatured` swap-and-pop desyncs the
   index-keyed `lastIdx`, `Staking.sol:304-308`) is *masked* by C1. Adding a payout to
   `claimRewards` without fixing H9 first converts a dormant accounting bug into a live
   overpayment: a deposit relocated into a popped slot inherits the removed deposit's stale
   watermark and over-claims the full pre-stake delta, defeating the ST-1 anti-dilution fix.
   H9 already notes this; flagging it here because C1 is the finding people start from.
2. **`Lock.lockedUntil` has no enforcement anywhere.** Written at `:430`/`:446`, range-checked
   in `_validateLock` (`:667`), read only by `inv_lock_within_ceiling_inv` — which is `ghost`
   and never called by `_checkInvariants` (`:649-652`). It is **never compared against
   `block.timestamp`**. `unstake` (`:277-279`) gates on `perpetualLockDays` only, so a timed
   term lock can be unstaked in the same block it is created. Quint's `Unstake`
   (`staking.qnt:161-167`, `:259-291`) checks no locks either, so the perpetual gate is
   port-added and the timed case was never built. Distinct from ST-13/ST-17/ST-20, which cover
   lock *refresh* drift rather than the missing timestamp comparison. Inert while Staking is
   undeployed; would be a live product defect on any deployment that accepts term locks.
3. **`Vesting`'s staking interface has the wrong signature.** `IStakingClaimer.claimRewards(address)`
   (`Vesting.sol:20`, called at `:580` and `:596`) is one-arg; the real
   `Staking.claimRewards(address,address)` is two-arg. Different selector, so if
   `stakingContract` were ever set these would **revert**, not silently pay nothing — which
   corrects C1's note that it "breaks `Vesting.claimFeesFor*`" and `02-SYSTEM-MAP.md:73`'s
   `Vesting ──claimFeesFor*──> Staking.claimRewards [C1: pays nothing]`. Inert today only
   because `stakingContract` defaults to `address(0)` and the forwarders revert `StakingNotSet`.

Also re-confirmed as **not** bugs: `stake`'s MBRN pull vs. totals update (`:225` vs `:236`) is
1:1; the `restake`/totals-underflow theory does not hold, since `unstake` never decrements
`stakingTotals.stakers` (nothing to re-add, no underflow path), consistent with Quint leaving
`staking_totals` untouched in both actions.

Reference for any future revival: the Rust original takes fee assets from CosmWasm `info.funds`
in `deposit_fee` (`membrane-core/contracts/staking/src/contract.rs:312-322`) and pays them out
via `BankMsg::Send` in `create_rewards_msgs` (`:1834`) — so ERC20 `safeTransfer` of the fee
asset is the faithful mechanism, not a Tokenfactory mint. It also pays **all** accrued denoms
per call (cf. ST-5) and separately mints MBRN as staking interest (cf. ST-7). A revival needs a
`denom != address(mbrn)` guard, or rewards would be paid out of staked principal — `depositFee`
currently accepts any non-zero denom and the deploy script wires the fee allowlist to live CDP
and Auction addresses (`script/DeployFullSystem.s.sol:345-349`).
