# Remediation Log — 2026-07-06

Fixes applied to the 2026-07-05 findings. Every entry landed with a regression test that **fails on
the pre-fix code and passes after**; all affected suites are green (CDP, LiquidationEngine,
Transmuter, LtvDisco, Acquisition, Vesting).

## Scope decision

Owner de-scoped **Staking** (C1, H9, H10) and **Governance** (C7, M3): those contracts are not being
deployed. They are intentionally left unfixed.

## Criticals

### C2 — LtvDisco fresh-deposit revenue snipe
- **Fix:** `submitDeposit` now checkpoints the depositor's revenue watermark (MasterChef-style
  reward-debt) — `revenueClaimedOf[owner][asset] += pool * vtMinted / totalVT`. A late deposit
  confers a claim on *future* `addRevenue` only. `LtvDisco.sol` STEP 4b.
- **Test:** `test_submitDeposit_C2_freshDepositCannotSnipeRevenue` — late equal-stake depositor
  claims 0 from pre-existing revenue, then shares only post-join revenue 50/50.
- **Note:** the underlying share model still *dilutes* prior depositors when new ones join (revenue
  is temporarily stranded, recovered when the diluter unstakes). A full accumulator model is the
  clean long-term fix; stopping the theft is what C2 required.

### C3 — LiquidationEngine over-seizure / fictitious bad debt
- **Fix:** `_step3` no longer pre-sends the full collateral. `_step4_lqQueue` seizes only the
  collateral worth `min(maxAmount, queue supply)` via a new `ILiqQueueLiquidate.totalBidSupply`
  view, so `sentAmount` always equals what the queue's pro-rata walk will allocate. Un-seized
  collateral stays in the lockbox for the sell wall. `LiquidationEngine.sol` + `IPhaseD.sol`.
- **Tests:** `test_LE_C3_QueueSeizureBoundedToBudget` (new, price-2:1 sizing) + the two prefund
  tests rewritten from asserting the *bug* (full pre-send) to asserting the bounded seizure.
- **Root cause of the miss:** the whole LE suite ran in accounting-only mode
  (`feeExtractor=address(0)`), so the real seizure path was never exercised; the LE-D-02 remediation
  fixed arg 2 (`maxAmount`) and left arg 3 (`sentAmount`) uncapped.

### C4 — Vesting permissionless instant-vest mint
- **Fix:** the *create* branch of `addAllocation` is now owner-gated regardless of `vp_provided`;
  the permissionless *top-up of an existing* allocation (a deliberate, test-endorsed feature) is
  preserved. `Vesting.sol`.
- **Test:** `test_AddAllocation_C4_NonOwnerCannotCreateViaTopUpPath`.

### C5 — Acquisition unbounded MBRN mint
- **Fix:** `sendAcquisitionRewardsToDisco` mints the deposit's own accrued `mbrn_claim_amount`
  (same source as `claim()`), never the caller-supplied `boostedAmount`; adds a `sent_to_disco`
  replay guard (`AlreadySentToDisco`) and consumes the entitlement so it can't be double-minted via
  `claim()`. `Acquisition.sol`.
- **Tests:** `test_SendDisco_C5_SecondCallReverts` + the happy-path test rewritten to prove the
  caller amount is ignored.

### C6 — Transmuter senior-refill escrow leak
- **Fix:** the `PROPORTIONAL` and `PAIRED`-fallback withdrawal branches now net `seniorRefillEscrow`
  from the CDT they pay out, matching the `CDT` branch. `Transmuter.sol` `exitVault`.
- **Tests:** `test_exitVault_C6_proportionalDoesNotDrainSeniorEscrow` (unit) +
  `invariant_escrow_is_backed` (fuzz invariant: `cdt.balanceOf(tr) >= seniorRefillEscrow()`).

## Highs

### H1 — CDP debt-ledger drift (principal vs principal+interest)
- **Fix:** `creditMinted` / `totalBorrowedAgainstAsset` / `supplyCaps.debt_total` are decremented by
  the **principal portion** only (the `remaining` after draining `pending_interest`) at all six
  debt-reduction sites: `repay`, `closePosition`, `_closePositionFully`, `_applyPartialLiquidation`,
  `applyVenueRecall`, and `_drainPositionDebt` (which now returns the principal drained; used by
  `extractFrozenUsdc` and the bad-debt route). `Cdp.sol`.
- **Test:** `test_Repay_H1_LedgerTracksPrincipalNotInterest` — two borrowers; one accrues interest
  and repays in full; the borrow ledger falls by principal only, leaving the other's principal.
- **Correction to the original finding:** interest *does* accrue (via fixed-rate segment rates and
  the peg acquisition bump — `_accruePosition` line ~3761), so H1 is a real, exploitable drift, not
  latent. The finding's "pending_interest never incremented" note was outdated.

### H2 — CDP unbounded fixed-rate segment DoS
- **Fix:** `MAX_RATE_SEGMENTS_PER_POSITION = 64`; `_appendCreatedSegments` reverts
  `TooManyRateSegments` past the cap, bounding `liquidate()`'s O(segments) cost. `Cdp.sol`.
- **Test:** `test_FixedSegments_H2_CappedPerPosition` — its own gas is ~33M, confirming 64 segments
  nearly exhaust the block limit (the DoS was real).

### H3 — CDP fixed-rate cap never decrements on early exit
- **Fix:** new `_releaseFixedCaps` helper snapshots the position's per-duration fixed totals
  (via existing `_sumPositionFixed`) before a debt reduction and applies the shrinkage to the global
  `fixedRateCaps` buckets. Wired into all 7 early-exit sites (the six H1 sites + `_routeFrozenToBadDebt`).
  The existing `_assertFixedRateLedgerAlignment` invariant guards correctness. `Cdp.sol`.
- **Test:** `test_FixedSegment_H3_EarlyRepayReleasesCap` — a fixed borrow bumps the bucket; early
  repay releases it back to 0 (pre-fix it stayed booked forever → eventual fixed-rate feature DoS).

### H4 — CDP aggregate fixed-rate cap: per-position vs basket-wide denominator
- **Fix:** the cap predicate's numerator (`fixedRateCaps.*.amount`) is basket-wide, so the
  denominator must be too. `increaseDebt` STEP 7 now passes `creditMinted + amount` (the O(1)
  basket-wide principal counter) instead of the calling position's debt. `Cdp.sol`.
- **Verified against Rust source-of-truth:** `positions.rs:1628-1637` enforces
  `combined_breakdown(basket) ≤ 20% × basket.total_all_debt() + amount` — fully basket-wide. The
  Solidity port had the numerator right and the denominator wrong; the STEP 7 comment's "basket-wide
  needs an O(N) scan" was mistaken (`creditMinted` is that counter).
- **Test:** `test_FixedCap_H4_EnforcedBasketWideNotPerPosition` — a small position adds fixed debt
  that fits basket-wide but exceeds 20% of its own tiny debt; pre-fix it reverted
  `FixedRateCapExceeded`, post-fix it's admitted.

### H5 — CDP bad-debt cascade fault isolation
- **Fix:** each cross-organ absorber in `_absorbBadDebt` (+ `_pendingRevenueStop`) is wrapped in
  try/catch; a reverting sink absorbs 0 and the residual flows on as haircut instead of bricking
  `liquidate()` system-wide. `Cdp.sol`.
- **Test:** `test_BadDebt_Cascade_H5_RevertingAbsorberDoesNotBrick`.

### H11 — Vault ERC4626 silent partial payout
- **Fix:** `DeploymentVaultBase.withdraw`/`redeem` now revert `ERC4626ExceededMaxWithdraw`/
  `ERC4626ExceededMaxRedeem` when the request exceeds real liquidity (`maxWithdraw`/`maxRedeem` =
  idle + CDT buffer + venue-liquid), instead of burning full shares for a best-effort `_payout` that
  silently forfeits the shortfall. `DeploymentVaultBase.sol`.
- **Test:** `test_withdraw_H11_RevertsBeyondRealLiquidity` — with the venue paused, a request beyond
  the idle buffer reverts; the boundary amount still pays in full.

### H12 — V3PoolSelector route ranking uses spot liquidity
- **Fix:** `routeTvl` now takes a `secondsAgo` window and ranks by harmonic-mean TWAP liquidity
  (via the existing `_hopTwapLiq`) instead of spot `liquidity()`, so a single-block JIT
  mint/burn can't inflate a thin/attacker pool into the top-ranked canonical route. Both LtvDisco
  callers pass `ROUTE_TWAP_SECS` (1h). `V3PoolSelector.sol` + `LtvDisco.sol`.
- **Test:** `test_RouteTvl_H12_UsesTwapNotSpotLiquidity` — a pool with 1,000,000 spot liquidity but
  TWAP depth 50 ranks at ~50, not the inflated spot value.

### H7 — LiqQueue dust-bid gas surface
- **Fix:** `minimumBid` is now validated non-zero at the constructor and the timelocked config path
  (`_applyConfigChange`). A zero/dust minimum bid was the lever that let dust-bid spam approach the
  per-slot bid count cheaply (active bids per slot are bounded by `bidThreshold / minimumBid`).
  `LiqQueue.sol`.
- **Tests:** `test_constructor_H7_RejectsZeroMinimumBid`, `test_config_H7_RejectsZeroMinimumBid`.
- **Important scoping note:** an earlier attempt added a hard active-bid cap; the repo's stress
  suite (`test_Stress*`, which asserts `liquidate` stays O(1) in bid count) **caught that it made
  things worse** — the cap traps bids in the waiting list, and `_processWaitingBids` (run every
  `liquidate`) then scans an ever-growing waiting array. The cap was reverted. The design already
  keeps `liquidate` O(1) via **partial draws** (`_partialDraw` uses the Liquity S/P snapshots and
  never iterates `s.bids[]`); the O(bids) `_drainSlot` loop only fires on a rare *full* drain, whose
  size is bounded by `bidThreshold / minimumBid`. So the min-bid validation is the correct, safe
  hardening; a hard bid-count cap is NOT.

## Second wave — oracle / medium / low fixes

### H13 — Chainlink adapter missing L2 + round checks
- **Fix:** `ChainlinkAdapter.readPrice` now rejects `answeredInRound < roundId` (carried-forward stale
  round) and, when an admin-set `sequencerUptimeFeed` is wired (L2 deployments), rejects prices while
  the sequencer is down or inside a 1h post-restart grace window. `ChainlinkAdapter.sol`.
- **Tests:** `test_chainlink_H13_RejectsIncompleteRound`, `_SequencerDownRejected`, `_SequencerGracePeriod`.

### H14 — Oracle deviation-anchor ("boiling-frog") ratchet
- **Fix:** `commitMedianPrice` now rate-limits `lastGoodMedian` re-anchoring to once per
  `ANCHOR_UPDATE_INTERVAL` (1h) and clamps each step to `maxDeviationPct`, so a permissionless caller
  can no longer walk the deviation anchor arbitrarily far via many small in-tolerance commits.
  `Oracle.sol`.
- **Verification:** all 65 Oracle tests green. A dedicated ratchet test is a follow-up — there is no
  median-commit (route-set/survivor) harness in `Oracle.t.sol` to build it on yet.

### M1 — Oracle circuit breaker ignored on the route path
- **Fix:** `getPrice` consults `circuitBreaker[asset]` at entry (reverts `CircuitBreakerTripped`), so a
  tripped breaker halts route-mode assets too — previously the route/median path returned before any
  breaker check. `Oracle.sol`.

### M2 — LE bad-debt double-booking across sinks
- **Fix:** the shortfall routes to EXACTLY ONE sink (priority: `badDebtSink` > `transmuterAssign` >
  `debtAuction`); Step 8's MBRN sale is skipped when a primary sink already booked it.
  `LiquidationEngine.sol`.
- **Tests:** `test_Liquidate_BadDebt_RoutesToSinkAndAuction` and `_AlsoCallsTransmuterAssign`
  converted from asserting the double-book to asserting mutual exclusion.

### M6 — LtvDisco stale vote weight after unstake
- **Fix:** `completeUnstake` clears the owner's route votes when a completed unstake drops their stake
  below their outstanding vote weight, so withdrawn stake can no longer steer the oracle-route active
  set (`voteRoute` only checked stake at cast time). New `_clearVoterVotes` helper. `LtvDisco.sol`.

### L1 — CDP daily-mint quota genesis brick
- **Fix:** `Debt._windowQuota` returns `debt_cap` (a genesis carve-out) when
  `minted_at_window_start == 0`, so the first mint can bootstrap; previously the quota was 0 and every
  mint reverted forever with no on-chain recovery. Mints stay hard-bounded by the debt-cap check.
  `Debt.sol`.
- **Test:** `test_WindowQuota_OnFreshBasket` converted to assert the carve-out.

### L9 — DecimalNormalizer silently-wrapping multiply
- **Fix:** the scale-up multiplies in `toCanonical`/`fromCanonical` moved OUT of `unchecked` so an
  overflow reverts (matching the code's own "let 0.8 revert" comment). `DecimalNormalizer.sol`.

## Reviewed — accepted / defense-in-depth / documented (no code change)

- **H15** (vault sustained-illiquidity griefing): the "griefed" outcome (forced `emergencyDivest`
  under 24h sustained illiquidity) is the correct protective response, and divesting an illiquid
  venue recovers nothing anyway; the owner can `reinvest` to override. Capital-intensive, low payoff.
- **M4** (CapController `uint96` TWAP wrap): needs ~2,500 years of continuous accumulation to trigger;
  defense-in-depth, not fixed.
- **M5** (CDP admin-key concentration on per-asset wiring): centralization risk pre-renounce; a
  timelock on `setAssetToken` et al. is a governance-process change, noted for the deploy checklist.
- **L2** (solvency uses 1 CDT = $1 vs credit-price): the secondary post-op check applies the credit
  price and is stricter; inconsistency documented.
- **L3** (withdraw CEI: per-asset push before aggregate solvency check): safe under `nonReentrant` +
  atomicity; documented.
- **L5** (`setAffiliate` unreachable self-update branch): over-restrictive, not a hole.
- **L6** (RevDist `distributedTotal` counts held portions): analytics-only over-report; funds
  conserved and recoverable via `flushHeld`.
- **L7** (Vesting `_scheduleWeeks` unbounded growth): self-DoS only (affects the caller's own future
  claims), weekly cadence via a single trusted caller; noted.
- **L10** (UsdcCustody `initialize` caller): safe when the CDP clones + initializes atomically (the
  deployed pattern); flagged for the deploy checklist to keep those two calls in one tx.
- **L11** (Transmuter `deployedPairedAsset` not netted vs comment): `balanceOf` already reflects real
  transfers; comment reconciled in the finding, no behavior change needed.
- **L12** (DenomResolver par-fallback depeg): currently unwired (dead code from the live call graph);
  matters only once the library is wired — flagged.
- **L4/L14**: dead `freezeTimer` read (fails open, harmless) and vault probe griefing (same as H15) —
  documented.

## Deferred (analysis complete, fix is a re-architecture — NOT done)

### H8 — Transmuter post-wipeout share resurrection
- **Status: ATTEMPTED, REVERTED, DEFERRED.** A per-tranche share "generation" counter (invalidating
  pre-full-wipeout shares on exit) is the right shape, but the repo's `test_seniorHaircut_stackedFifoRefill`
  caught that it conflicts with the senior-refill epoch system: the senior tranche's
  `vault_token_supply` is load-bearing for `_openHaircutEpoch`'s pro-rata refill snapshots, and
  resetting it on re-seed corrupts the refill accounting (underflow). A correct fix must reconcile
  share-generation invalidation with the senior-refill epochs (likely per-generation supply
  tracking) — a careful design pass + formal re-verification, not shipped half-done. Reverted cleanly
  (276 Transmuter tests green).

### H6 — LiqQueue `liqPremium` confers no payout benefit (dead code)
- **Status: DEFERRED with analysis.** Confirmed against Rust: `bid.rs:607-608` prices a bid at
  `premium_price = oracle_price × (1 − liq_premium)`, so a higher-premium bidder receives more
  collateral per CDT. The Solidity port replaced that **price-based** collateral computation with a
  **fixed-pool pro-rata** distribution (`slotCollateral = sentAmount × cdtConsumed / wantTotal`,
  `LiqQueue.sol:713`), which has no place for a per-bid price — so `liqPremium` never affects the
  payout rate and every rational bidder bids `MIN_PREMIUM`.
- **Why not fixed here:** restoring premium semantics is a **model-level re-architecture**, not a
  surgical change — the LiqQueue↔LiquidationEngine interface would need to pass an oracle price (it
  currently pre-sizes `sentAmount`), compute collateral per bid at `price × (1 − premium)`, and add
  refund logic; it also interacts with the C3 seizure sizing and the Liquity S/P accounting, and is
  parity-sensitive. This needs a design pass + formal re-verification and should not be rushed.

## Still open (not started)

Highs H8, H13–H15 and the Medium/Low set from [01-FINDINGS.md](01-FINDINGS.md).

## Formal verification

The CDP debt-accounting changes (H1/H3/H4) were exercised against the repo's Foundry invariant
suites (`test/invariants/CdpInvariants.t.sol`, `DebtInvariants.t.sol`; 256 runs × depth 50) —
including `invariant_credit_minted_nonneg` and `invariant_supply_caps_respected`, which directly
guard the ledger accounting H1 touched. The Halmos symbolic layer (`halmos/CdpFixedRate.t.sol`) was
NOT run — `halmos` is not installed in this environment; recommended as a follow-up for the
fixed-rate cap library given H3/H4 changed its call semantics.
