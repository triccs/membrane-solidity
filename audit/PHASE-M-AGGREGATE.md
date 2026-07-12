# Phase M Aggregate Report — Reaudit + Parity Recheck

**Date:** 2026-05-10
**Inputs:** 4 background agents
- `M1-Cdp-Transmuter-reaudit.md` — Pass A (remediation verification) + Pass B (fresh findings)
- `M1-LtvDisco-Auction-reaudit.md`
- `M1-LE-LiqQueue-RevDist-reaudit.md`
- `M2-Cdp-Transmuter-LtvDisco-parity-recheck.md`
- `M2-Auction-LE-LiqQueue-RevDist-Staking-Oracle-parity-recheck.md`

**Test gate:** `forge test` → **1401 passed / 0 failed / 0 skipped**. The 36 "failing tests" noted in the earlier checkpoint were a stale capture; current tree is clean.

---

## Status snapshot (post-remediation)

| Lane | Closed | Partial | Open |
|---|---:|---:|---:|
| Phase G–L security remediation (Pass A) | 81 | 12 | 24 |
| Phase G–L parity remediation (M.2) | 65 | 7 | 31 (= 22 unintentional + 9 carried open) |
| Pass B new security findings | — | — | **2 Critical, 6 Major, 9 Minor, 8 Info** |

---

## Critical residual issues (must fix before external audit)

### B-1 / CDP — `liquidate()` does not mutate position state
- **File:** `contracts/Cdp.sol`
- **Symptom:** `liquidate()` records pending bad debt and routes the cascade, but never zeroes `position.collateralAmounts[i]` or reduces `position.debt`. The engine has no mutator either.
- **Impact:** *Replay-liquidation* — every call re-passes solvency and re-fires the 9-step cascade. The remediation map's claim that this was fixed via `recordPendingBadDebt` is incorrect; that function only marks the debt floor, it does not consume collateral.
- **Source:** `audit/M1-Cdp-Transmuter-reaudit.md` Pass B finding B-1.

### B-2 / Transmuter — `transmute()` paired→CDT siphons tranche-stake CDT (P-19 still OPEN)
- **File:** `contracts/Transmuter.sol`
- **Symptom:** The new `execute_transmute` port handles the swap, but `ensure_deposit_alignment` and `swap_pool_cdt` accounting from Rust were never ported (parity item P-19). Paired-asset deposits drain the CDT side of the swap pool.
- **Impact:** Tranche holders cannot later exit when reserves are gone. Composition-skew vector is now load-bearing because P-1 (`transmute`) is live.
- **Source:** `audit/M1-Cdp-Transmuter-reaudit.md` Pass B B-2 + `M2-Cdp-Transmuter-LtvDisco-parity-recheck.md` P-19.
- **DISPOSITION (2026-07-02) — CLOSED, design-intent + P-19 port.** The
  finding's premise (tranche stake must be exit-guaranteed in CDT) does not
  match the protocol design, per user confirmation: **all Transmuter assets
  are tranched and tranche deposits ARE the swap inventory** — providing
  `transmute` counterparty liquidity is how stakers earn yield. Stake is a
  denomination-blind value claim; exits pay via proportional /
  preferred-with-fallback. Staker protections are the usage fee, the USDC LP
  floor (STEP 2b), and the now-ported P-19 composition discipline
  (`cdtTargetRatio` + `compositionLeeway` + `_ensureDepositAlignment` in
  `enterVault` STEP 4c) which steers composition by gating deposits.
  Rust's separate `swap_pool_cdt` accumulator is intentionally NOT ported —
  under the confirmed design there is no reserved swap pool distinct from
  stake; only `seniorRefillEscrow` is reserved. The Track 1.D interim bound
  (`escrow + totalTrancheStaked`) over-reserved and effectively disabled
  swaps; it is replaced by an escrow-only bound in `transmute` STEP 4 and
  the `WithdrawAs.CDT` exit path. Accepted residual (documented): tranche
  LPs bear paired-asset depeg on swapped-in flow, bounded by the LP floor —
  inherent peg-pool exposure. Tests: `test_transmute_swapsAgainstTrancheCapital`,
  `test_transmute_seniorEscrowNeverSwappable`, `test_alignment_*`
  (`test/Transmuter.t.sol`). Do NOT re-flag swaps-consume-stake as a
  vulnerability in future passes.

### M1-LE-1 / LiquidationEngine — Step 3 collateral double-pull (would be Critical *if* the path were exercised end-to-end)
- **File:** `contracts/LiquidationEngine.sol` `_step3_lqQueueTransfer`
- **Symptom:** `_step3` does `pullFee(..., address(q))` (sends collateral directly to LiqQueue), but `LiqQueue.liquidate` then pulls again from `msg.sender` (the engine). The engine never holds the collateral nor approves the queue → second pull reverts.
- **Why tests still pass:** the integration tests mock `LiqQueue.liquidate` or fund the engine manually. The bug surfaces only when the real LiqQueue is wired in.
- **Fix:** either pull into the engine + `forceApprove(q)`, or remove the queue's internal pull.

### M1-LE-2 / LiquidationEngine — Step 9 → Step 3 ordering
- **File:** `contracts/LiquidationEngine.sol` `liquidate()`
- **Symptom:** Step 9 debits per-asset fees from the lockbox *before* Step 3 tries to pull the pre-fee `collateralAmounts[i]` snapshot. Lockbox is short by the fee amount → revert.
- **Fix:** reorder (Step 3 must run before Step 9), or recompute Step 3's expected pull amount.

---

## Major residual issues

| ID | Contract | Summary |
|---|---|---|
| C-1 (Partial) | CDP | `AdaptiveCurveIRM` is a shell. `currentAdaptiveRate[denom]` is anchored at `baseInterestRate`; TVL-standardized insurance ratio, credit-price controller, per-asset `pending_revenue.per_asset_rev` split all deferred. Interest no longer reacts to lender demand. |
| M-8 (Open) | CDP | `rate_segments[]` still unbounded. `increaseDebt` pushes one segment per call instead of merging into the existing variable segment (Rust `create_segments_from_split`). Linear gas growth → position DoS. |
| P-3 (Open) | Transmuter | `repayUserDebt` handler not ported. |
| P-6 (Open) | Transmuter | `transferDepositOwnership` not ported. |
| P-20 (Open) | Transmuter | `validateCollateralDenoms` guard not ported. With permissionless `addRevenue` (P-4) now live, callers can mint ghost tranches under arbitrary `bytes32` asset IDs that `addRevenue` will then credit. |
| Pass B C-1 | LtvDisco | Affiliate self-relabel (manager can set themselves as affiliate). |
| Pass B C-2 | LtvDisco | Unbounded `_managedDepositKeys` enabling manager-rotation DoS. |
| Pass B C-3 | LtvDisco | Unmotivated 100× rate ceiling. |
| AUC-D-01 (open) | Auction | `swapForFee` four-way proceeds router is still stubbed; admin `sweepCdtTo` is an escape hatch. |
| A-D-09 (open) | Auction | `fulfillBadDebt` keeps applied CDT in-contract instead of forwarding to the debt-burn site. Bad-debt conservation relies on out-of-contract reconciliation. |

---

## What landed cleanly (positive observations)

- **Phase G–L remediations: 81 / 117 findings CLOSED.** Roughly 70% close rate without regressions.
- **All seven previously-missing LtvDisco handlers** (`updateDeposit`, `addDepositTokenRevenue`, `setAffiliate`, `cleanManagerFee`, `pruneExpiredUnstakes`, `pruneExpiredLTVIntents`, `createQueue`/`removeQueue`) ported and tested.
- **LTVP-C-01** (permanent Disco freeze on MBRN-exhausted auction) closed by routing `clearBadDebtFreeze` from `Auction._terminateAsset` + `_clearMBRNSale`, with Disco-side idempotence.
- **LTVP-C-02** (post-slash entry haircut) closed via ERC4626-style `vtMinted = amount / (1 − lossIndex)` mint.
- **Transmuter P-1** (`execute_transmute`) ported end-to-end with volume window + rate history + fee distribution.
- **CDP parity gates C-2..C-6, M-9, Min-1, Min-3, M-5, M-6** all closed.
- **Oracle OR-6** (force-clear stale fallback) added with event + 300 s min TWAP.
- **RevenueDistributor** missing `forceApprove` before senior-tranche refill added.
- **Heavy-comment compliance:** A− across the board. `[STEP N]` brackets, `REMEDIATION (XX-D-NN)` markers, `OG_LIQUITY_REF` citations, Rust line citations consistently present. Two weak spots: `LtvDisco._queueAuctionInternal` + `Auction.sendMBRNForSale` still lack STEP brackets.

---

## Recommended Phase N scope (preserves user vision)

Given the user's explicit directive — *"runtime invariant checks to make sure users can't lose their money at all no matter what the bug is. These checks should be in every capital containing contract no matter the gas increase"* — the next phase has two tracks:

### Track 1 — Fix the four Criticals (gating)
1. CDP `liquidate()` position-state mutation (B-1).
2. ~~Transmuter `ensure_deposit_alignment` + `swap_pool_cdt` port (B-2 / P-19).~~ **CLOSED 2026-07-02** — alignment gate ported; `swap_pool_cdt` intentionally not ported (design intent: tranche capital IS swap inventory). See B-2 DISPOSITION above.
3. LE Step 3 collateral routing (M1-LE-1).
4. LE Step 9 ↔ Step 3 reorder (M1-LE-2).

### Track 2 — Expand `_checkInvariants()` coverage to every capital-containing contract
Today only 4 organs hook rate-assurance in production (CDP, Transmuter, LtvDisco, Acquisition). The user wants every capital-touching contract gated. Add post-op invariant calls to:

- **LiqQueue** — bid-pool conservation, premium-monotone walk.
- **Auction** — fee-asset conservation, MBRN-cap snapshot (already a library predicate; just wire it).
- **RevenueDistributor** — split-sums-to-one, routing conservation (predicates exist; wire them).
- **Staking** — total-stake = sum(per-user-stake) + restake-no-double-count.
- **Vesting** — total-allocation-under-cap, withdrawn-under-schedule (predicates exist; wire them).
- **Debt** — mint/burn balance vs. ERC20 totalSupply.
- **PointsSystem** — total-issued − total-redeemed = current-balance.

Library predicates already live under `contracts/invariants/`; the work is wiring them into each contract's state-changing functions and adding the revert path. Estimated 3–5 days per contract.

### Track 3 — Major residuals (P-3, P-6, P-20, M-8, C-1)
Port the four missing Rust handlers/guards and finish the rate engine. Roughly 2 weeks of focused work.

---

## Open items list (single source of truth)

**Critical (4):**
- [ ] CDP B-1 — `liquidate()` mutate position state
- [x] Transmuter B-2 / P-19 — CLOSED 2026-07-02 (alignment gate ported; escrow-only swap bound per design intent — see DISPOSITION)
- [ ] LE M1-LE-1 — Step 3 collateral routing
- [ ] LE M1-LE-2 — Step 9 ↔ Step 3 reorder

**Major (10):**
- [ ] CDP C-1 — finish AdaptiveCurveIRM
- [ ] CDP M-8 — bound `rate_segments[]`
- [ ] Transmuter P-3 — port `repayUserDebt`
- [ ] Transmuter P-6 — port `transferDepositOwnership`
- [ ] Transmuter P-20 — port `validateCollateralDenoms`
- [ ] LtvDisco Pass-B C-1 — block affiliate self-relabel
- [ ] LtvDisco Pass-B C-2 — bound `_managedDepositKeys`
- [ ] LtvDisco Pass-B C-3 — justify or remove 100× rate ceiling
- [ ] Auction AUC-D-01 — implement `swapForFee` proceeds router
- [ ] Auction A-D-09 — forward fulfilled CDT to debt-burn site

**Minor (15+):** see per-agent reports for the full list.

**Heavy-comment cleanup (2 spots):** `LtvDisco._queueAuctionInternal`, `Auction.sendMBRNForSale`.

---

## Production-readiness verdict

Per-organ:

| Organ | Ready for Phase N (Foundry handlers + Certora)? | Mainnet-ready? |
|---|---|---|
| CDP | Yes, with B-1 fixed | No until C-1 + M-8 land |
| Transmuter | Yes (B-2 / P-19 closed 2026-07-02) | No until P-3, P-6, P-20 land |
| LtvDisco | Yes | Close C-1/C-2/C-3 first |
| LiquidationEngine | No — fix M1-LE-1, M1-LE-2 first | Same |
| LiqQueue | Yes | Yes |
| Auction | Yes, with router stub note | No until AUC-D-01 + A-D-09 land |
| RevenueDistributor | Yes | Yes |
| Oracle | Yes | Yes |

**Overall:** **not mainnet-ready.** Four Criticals + ten Majors plus the expansion of runtime invariants per user directive must close first. External audit should follow Phase N completion, not precede it.
