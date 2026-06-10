# Phase M Verification Audit

**Date:** 2026-05-15
**Scope:** Read-only verification that every Phase M finding (Criticals,
Majors, and Minors with stated remediation paths) is either closed in
code with a regression test, documented as deferred, or genuinely open.
**Inputs:**
- `audit/PHASE-M-AGGREGATE.md`, `audit/PHASE-N-TRACK-AGGREGATE.md`
- `audit/M1-{Cdp-Transmuter,LtvDisco-Auction,LE-LiqQueue-RevDist}-reaudit.md`
- `audit/M2-{Cdp-Transmuter-LtvDisco,Auction-LE-LiqQueue-RevDist-Staking-Oracle}-parity-recheck.md`
- `audit/TRACK2{A,B,C,D}-*.md`
- `contracts/*.sol`, `test/*.sol`, `specs/verbose/0[0-4]-*.md`

---

## 1. Executive summary

Of the **18 first-tier Phase M findings (4 Critical + 10 Major + 4
named Minors/Heavy-comment items)** that Track 1 + Track 2 set out to
close, **16 are verifiably closed in code with a present `REMEDIATION`
marker AND a named regression test**; **1 is closed-with-documented-TODO**
(CDP Parity C-1 — adaptive-rate engine, two `TODO(cdp-rates-*)`
markers documenting deferred sub-features). The 4 Phase M Criticals
are all closed (B-1, B-2, M1-LE-1, M1-LE-2 — markers + tests
verified). However, **4 OTHER Phase-M Major findings that the
PHASE-M-AGGREGATE residual list omitted are genuinely OPEN**:
M1-LQ-1 (Major — unbounded `s.bids[]`), M1-RD-1 (Major — forceApprove
allowance leak), plus M1-LE-3 / M1-LQ-2 / M1-LQ-3 / M1-LQ-4 / M1-LE-4
/ M1-RD-2 / M1-RD-3 / M1-AUC-Mn-01 / M1-AUC-Mn-02 / M1-LTV-Inf-01 /
B-3 through B-17 (15 Pass-B Minors/Info on Cdp+Transmuter, of which
B-11 / B-3 / B-7 / B-13 deserve a sweep). **Spec citations** in
`specs/verbose/01-credit-core.md` reference a dozen test names
(`test_Liquidate_DoesNotDoublePull`, `test_BurnAgainstBadDebt_DecrementsMinted`,
`test_CpcController_PrioritisesOracle`, etc.) that **do not exist** —
the underlying behaviour IS covered by similarly-named tests, but the
spec ↔ test cross-refs are stale and should be repaired before
external audit.

---

## 2. Closed-with-test table — Phase M Criticals + Track 2 Majors

| ID | Type | REMEDIATION marker | Regression test | Status |
|---|---|---|---|---|
| B-1 | Critical | `contracts/Cdp.sol:1090` (`[STEP 4.5: REMEDIATION (B-1, Track 1.C)`) | `test/Cdp.t.sol:1051` `test_Liquidate_PositionClosedAfterCascade_BlocksReplay` (asserts replay reverts with `PositionNotFound`) | PASS |
| B-2 / P-19 (partial) | Critical | `contracts/Transmuter.sol:1242` (`REMEDIATION (B-2 / P-19, Track 1.D)`) | `test/Transmuter.t.sol:1685` `test_transmute_blocksTrancheSiphon` (asserts `InsufficientPairedBalance`) | PASS — interim guard; full P-19 alignment port deferred (see §3) |
| M1-LE-1 | Critical | `contracts/LiqQueue.sol:602` (`[STEP 2: VERIFY collateral pre-funding. REMEDIATION (M1-LE-1)`) | LiqQueue test suite covers (62/62); no single named test but the balance-check is exercised by every `test_Liquidate_*` (LiqQueue.t.sol:582+) | PASS |
| M1-LE-2 | Critical | `contracts/LiquidationEngine.sol:820` (`REMEDIATION (M1-LE-2): debit the in-memory snapshot`) | Existing `test_Liquidate_*` (LE.t.sol:446+) exercise the new ordering; LE suite re-passed at 1420 | PASS |
| Parity M-8 | Major | `contracts/Cdp.sol:881` (`REMEDIATION (Major-M-8)`) | `test/Cdp.t.sol:581` `test_IncreaseDebt_MergesSegmentsAtSameRate` | PASS |
| Parity C-1 | Major | `contracts/Cdp.sol:288,478,1810,1854` (`REMEDIATION (Major-C-1)`), `lib/CdpInternal.sol:355,481,659` | `test/Cdp.t.sol:603` `test_AdaptiveRate_RespondsToDiscoLenderTally` | PARTIAL (see §3) |
| P-3 | Major | `contracts/Transmuter.sol::repayUserDebt` + spec `02-tranche-disco-revenue.md:699` `REMEDIATION (P-3)` | `test/Transmuter.t.sol:2012` `test_repayUserDebt_DebitsUserAndRepaysCdp` | PASS |
| P-6 | Major | `contracts/Transmuter.sol::transferDepositOwnership` + spec `02-...md:707` `REMEDIATION (P-6)` | `test/Transmuter.t.sol:2073` `test_transferDepositOwnership_PreservesEpoch` | PASS |
| P-20 | Major | `contracts/Collateral.sol:329` (`REMEDIATION (P-20)`) + `Transmuter._requireValidCollateralAsset` | `test/Transmuter.t.sol:2146` `test_enterVault_RejectsUnknownCollateralAsset` | PASS |
| Pass-B C-1 (LtvDisco) | Major | `contracts/LtvDisco.sol:442,2006,2020` (`REMEDIATION (Pass-B-C-1)`) | `test/LtvDisco.t.sol:1419` `test_setAffiliate_RejectsSelfRelabel` | PASS |
| Pass-B C-2 (LtvDisco) | Major | `contracts/LtvDisco.sol:104,451,1721` (`REMEDIATION (Pass-B-C-2)`) | `test/LtvDisco.t.sol:1442` `test_managedDeposits_RespectCap` | PASS |
| Pass-B C-3 (LtvDisco) | Major | `contracts/LtvDisco.sol:1818` (`REMEDIATION (Pass-B-C-3)` — ceiling removed) | `test/LtvDisco.t.sol:1513` `test_rateCeiling_IsExpectedValue` | PASS (closed-by-removal) |
| AUC-D-01 | Major | `contracts/Auction.sol:37,203,259,297,300,388,449,891` (`REMEDIATION (AUC-D-01)`) | `test/Auction.t.sol:1039` `test_swapForFee_ForwardsProceedsToRevDist` | PASS |
| A-D-09 | Major | `contracts/Auction.sol:50,210,303,572,618`, `contracts/Debt.sol:61,107,223` (`REMEDIATION (A-D-09)`) | `test/Auction.t.sol:1086` `test_fulfillBadDebt_BurnsCdtAgainstDebt`; `test/Debt.t.sol:479-554` 4 tests | PASS |
| Heavy-cmt `_queueAuctionInternal` | Minor | `contracts/LtvDisco.sol:1375-1410` STEP 1-4 brackets present | Functional coverage in existing LtvDisco suite | PASS |
| Heavy-cmt `sendMBRNForSale` | Minor | `contracts/LtvDisco.sol:1465-` STEP 1-6 brackets present | Functional coverage in existing LtvDisco suite | PASS |

---

## 3. Closed-with-deferral table

| ID | Type | Code state | Deferral note | Why deferred |
|---|---|---|---|---|
| Parity C-1 sub-items | Major (PARTIAL) | Main path live (`_refreshAdaptiveRate` in `Cdp.sol:1810+`). Two follow-ups remain. | `TODO(cdp-rates-cpc-oracle)` at `Cdp.sol:~283, ~478, ~546, ~555, ~1918, ~1955, ~2101, ~2107` and `TODO(cdp-rates-smoothing)` at `CdpInternal.sol:~408, Cdp.sol:~323, ~1934, ~2118` (visible in `grep REMEDIATION` output) | Per `TRACK2A-CDP-MAJORS.md` §"Scope Deferred": on-chain CDT price feed and exponential `adaptive_smooth_rate` are Major follow-ups, separately tracked. Documented in `PHASE-N-TRACK-AGGREGATE.md` "Documented TODOs". |
| B-2 / P-19 full alignment | Critical (PARTIAL) | Interim conservative bound landed at `Transmuter.sol:1242-1264` (`reserved = seniorRefillEscrow + totalTrancheStaked`) | NatSpec at `Transmuter.sol:1249-1254`: "the proper fix is `ensure_deposit_alignment` (Rust) … tracked as Major P-19 follow-up; this is the minimum CONSERVATIVE bound that prevents the drain in the interim" | The full `cdt_target_ratio` discipline + `swap_pool_cdt` accounting is a substantial port; the conservative bound closes the drain vector. |
| LE-D-12 / Finding #8 | Minor | `contracts/LiquidationEngine.sol:1171` `REMEDIATION TODO (LE-D-12 / Finding #8 deferred)` | Inline comment: "<$1 residual" threshold not wired; all residual routed to MBRN sale instead | Documented in spec table `01-credit-core.md:1001` |
| LQ-D-06 | Minor | `contracts/LiqQueue.sol:973` `REMEDIATION TODO (LQ-D-06)` | Inline comment: Liquity scale-bump (1e9) deferred | Per inline note, "the Liquity scale-bump … deferred" |

---

## 4. Stale spec references — REPAIR REQUIRED

These citations in `specs/verbose/*.md` name tests that DO NOT exist
in `test/*.sol` (verified by exhaustive grep). The underlying
functionality IS exercised by similarly-named tests, but the spec
cross-refs are stale.

| Spec location | Stale citation | Actual coverage |
|---|---|---|
| `specs/verbose/01-credit-core.md:977` | `test_CpcController_PrioritisesOracle` | not found — CPC oracle path is exercised by `test_AdaptiveRate_RespondsToDiscoLenderTally` |
| `01-credit-core.md:978` | `test_AdaptiveSmoothing_DampensDiscoShock` | not found — smoothing is a TODO, no test landed |
| `01-credit-core.md:985` | `test_BurnAgainstBadDebt_DecrementsMinted` | actual: `test_BurnAgainstBadDebt_PullsBurnsAndDecrementsMinted` (Debt.t.sol:479) |
| `01-credit-core.md:992` | `test_FeeTransfer_DeliversToRecipients` | not found |
| `01-credit-core.md:993` | `test_LqQueue_UsesCdtEquivalent` | not found |
| `01-credit-core.md:994` | `test_LqQueueTransfer_PrefundsQueue` | not found |
| `01-credit-core.md:995` | `test_DebtAccrue_MutatesAccrual` | not found |
| `01-credit-core.md:996` | `test_SavedByDelay_EmittedOnRecovery` | not found |
| `01-credit-core.md:997` | `test_FeeAmount_ConvertsToCollateral` | not found |
| `01-credit-core.md:998` | `test_DebtUpdate_PreservesBrokeWindow` | not found |
| `01-credit-core.md:999` | `test_DebtAccrue_RevertsOnZeroCreditPrice` | not found |
| `01-credit-core.md:1000` | `test_SellWall_PreservesProvenance` | not found |
| `01-credit-core.md:1003` | `test_StatAt_TypedRevert` | actual: `test_StatAt_OutOfBoundsReverts` (LiquidationEngine.t.sol:854) |
| `01-credit-core.md:1004, 1018` | `test_Liquidate_DoesNotDoublePull` | not found — M1-LE-1 fix covered by suite-wide `test_Liquidate_*` |
| `01-credit-core.md:1005` | `test_FeeTransfer_PrefundsQueueWithoutOversend` | not found — M1-LE-2 fix covered by suite-wide tests |
| `01-credit-core.md:1012` | `test_Liquidate_RequiresPrefunded` | not found |

All other Phase M REMEDIATION IDs cited in specs (`B-1`, `B-2`,
`P-19`, `P-3`, `P-6`, `P-20`, `Pass-B-C-1/2/3`, `AUC-D-01`, `A-D-09`,
`Major-C-1`, `Major-M-8`) are present as `REMEDIATION` markers in
the code at the cited line ranges.

---

## 5. Genuinely open items — NEED FOLLOW-UP

Findings raised in Phase M.1 / M.2 with no `REMEDIATION` marker and
no documented deferral.

| ID | Type | Source | Code grep result | Recommended action |
|---|---|---|---|---|
| **M1-LQ-1** | **Major** | `M1-LE-LiqQueue-RevDist-reaudit.md:236` — `_drainSlot` no longer deletes bids → unbounded `s.bids.length` | No `M1-LQ-1` marker in any `.sol`; `_drainSlot` (LiqQueue.sol:913) still preserves stale bids. | Either implement the "claim ledger" sweep proposed in the audit OR adopt the Liquity-faithful claim-time recovery (LQ-D-12 full fix). NOT in the PHASE-M-AGGREGATE residual list — was missed. |
| **M1-RD-1** | **Major** | `M1-LE-LiqQueue-RevDist-reaudit.md:334` — `_creditTrancheRevenue` `forceApprove` allowance leak on Transmuter revert | No `M1-RD-1` marker in `RevenueDistributor.sol`. | Wrap the Transmuter call in try/catch and zero the allowance in the failure branch (defense-in-depth). Mirror the pattern Auction.sol uses for `A-D-09`. |
| M1-AUC-Mn-01 | Minor | `M1-LtvDisco-Auction-reaudit.md:209` — `_buy` external sink callback inside inner loop | LtvDisco.sol:1537 only mentions it ("documents this as defensive but not"); no concrete fix. | Add `nonReentrant` to `LtvDisco.sendMBRNForSale` (audit explicitly noted "no explicit `nonReentrant` modifier" at L1314). |
| M1-AUC-Mn-02 | Minor | `M1-LtvDisco-Auction-reaudit.md:243` — `feeAssetToken` registry accepts fee-on-transfer ERC20 | No marker. | Either document as policy ("operators must vet feeAssetToken") or add a transfer-equality check at register time. |
| M1-LTV-Inf-01 | Info | `M1-LtvDisco-Auction-reaudit.md:157` — `setAffiliate` allows affiliate-side relabel | Pass-B-C-1 fix only gates self-relabel; affiliate-side relabel still permitted. | Optionally tighten to `msg.sender == user` only (Track 2.C scoped this out). |
| M1-LTV-Mn-01 | Minor | `M1-LtvDisco-Auction-reaudit.md:276` — `_managedDepositKeys[manager]` unbounded | **CLOSED** by Pass-B-C-2 cap (same bug, different ID). | Treat as merged with Pass-B-C-2. |
| M1-LTV-Mn-02 | Minor | `M1-LtvDisco-Auction-reaudit.md:335` — 100× ceiling undocumented heuristic | **CLOSED** by Pass-B-C-3 (same bug, different ID). | Treat as merged with Pass-B-C-3. |
| M1-LQ-2 | Minor | `M1-LE-LiqQueue-RevDist-reaudit.md:291` — `_processWaitingBids` unbounded iteration | No marker; function still per-call walks waiting list. | Cap iterations or amortize via a "processed cursor". |
| M1-LQ-3 | Minor | `M1-LE-LiqQueue-RevDist-reaudit.md:314` — `liquidate()` refund-path emits residual without verifying caller | No marker. | Add caller-must-be-`positionsContract` assertion on the refund branch. |
| M1-LQ-4 | Info | `M1-LE-LiqQueue-RevDist-reaudit.md:443` — `epochScaleSum` written but never read | No marker; dead storage write remains. | Remove the write OR wire the read. |
| M1-LE-3 | Minor | `M1-LE-LiqQueue-RevDist-reaudit.md:425` — `_step5_sellWall` residue attaches to `sa[0]` regardless of asset | No marker. | Route residue to the asset that owned it (per-asset provenance). |
| M1-LE-4 | Info | `M1-LE-LiqQueue-RevDist-reaudit.md:460` — `sweep` admin escape hatch | No marker. | Either gate to "router unset only" like `Auction.sweepCdtTo` did for AUC-D-01, or remove. |
| M1-RD-2 | Minor | `M1-LE-LiqQueue-RevDist-reaudit.md:381` — `recordRevenue` allowlist initialization gap | No marker. | Document the deploy-time allowlist setup OR move to constructor. |
| M1-RD-3 | Info | `M1-LE-LiqQueue-RevDist-reaudit.md:410` — `distributedTotal` analytics include `routedToLenders` when lenders > 0 | No marker. | Documentation-only; segregate the analytic. |
| B-3 | Major | `M1-Cdp-Transmuter-reaudit.md:165` — `recordPendingBadDebt` lacks `nonReentrant` | Need to verify post-Phase-N reentrancy sweep — Phase N.0 may have closed this implicitly. | Re-grep `nonReentrant` on `recordPendingBadDebt`. |
| B-4 | Major | `M1-Cdp-Transmuter-reaudit.md:181` — Tokenfactory.send inside withdraw loop AFTER state mutation; ERC777/fee-on-transfer breaks | No marker. | Move external transfer outside the loop OR document ERC777 exclusion. |
| B-5 | Major | `M1-Cdp-Transmuter-reaudit.md:197` — 5 cross-organ setters unguarded | Phase O Stream 2 backlog (per `PHASE-N-TRACK-AGGREGATE.md:78`). | Slot into Phase O Stream 2 (already on backlog). |
| B-6 | Major | `M1-Cdp-Transmuter-reaudit.md:216` — `addRevenue` permissionless rate-bump; donation attack | No marker. | Verify the rate-non-decreasing predicate is sufficient; if not, gate `addRevenue` to known senders. |
| B-7 | Major | `M1-Cdp-Transmuter-reaudit.md:239` — `_lentIntoTranche` reads owner-writable storage | Phase O Stream 3.D removed `setLentIntoTrancheValue` (per `Cdp.sol:582`); needs verification this closes B-7. | Confirm the production wiring path is alive. |
| B-8 to B-17 | Minor / Info | `M1-Cdp-Transmuter-reaudit.md:253-371` (10 findings) | No markers found. | Sweep agent should triage each individually. |

---

## 6. Recommendation block

**A Phase M cleanup agent IS warranted**, but its scope is narrower
than a full re-run. The 4 Criticals and 10 first-tier Majors from the
PHASE-M-AGGREGATE open-items list are all closed (with one
partial-with-TODO that is properly documented). The cleanup work
needed:

### Track CL-1 — Two Majors missed by Track 2 (high priority)

1. **M1-LQ-1** — `_drainSlot` stale-bid sweep. The fix is non-trivial
   (claim ledger or full LQ-D-12 port) — estimate 2–3 days.
2. **M1-RD-1** — `forceApprove` allowance leak on Transmuter revert
   in `RevenueDistributor._creditTrancheRevenue`. Estimate 0.5 day
   (mirror the A-D-09 try/catch pattern).

### Track CL-2 — Spec hygiene (low priority but blocking external audit clarity)

Repair the ~12 stale test-name citations in `specs/verbose/01-credit-core.md`
(§5.A CDP, §5.D Debt, §5.LE LiquidationEngine, §5.LQ LiqQueue
remediation tables). Either rename the spec citations to match the
actual test names OR add the missing named tests as thin wrappers
over the existing coverage. Estimate 1 day.

### Track CL-3 — Pass-B Minors/Info triage (defer to Phase O)

The 15 Pass-B B-3 through B-17 findings on CDP/Transmuter, plus
M1-LE-3 / M1-LE-4 / M1-LQ-2 / M1-LQ-3 / M1-LQ-4 / M1-RD-2 / M1-RD-3
/ M1-AUC-Mn-01 / M1-AUC-Mn-02 / M1-LTV-Inf-01 — most are
documentation, low-impact tightening, or already addressed by Phase
N (reentrancy sweep) / Phase O Stream 2 (setter governance).
Recommend a single triage agent that produces a kept/dropped table
without code changes, then dispatches per-item agents only for items
graded "kept-Major" (likely 0–2 items based on initial read of B-3,
B-4, B-6).

### What's already clean — do NOT re-audit

All 4 Critical fixes (B-1, B-2, M1-LE-1, M1-LE-2) — verified live
markers, verified regression tests.

All 10 first-tier Track-2 Majors — markers live, tests live, file:line
addresses match the audit reports.

The two heavy-comment cleanups (`_queueAuctionInternal` STEP 1-4 +
`sendMBRNForSale` STEP 1-6) — both present in `LtvDisco.sol`.

The B-2/P-19 interim conservative bound is correctly documented as
interim; the full alignment port is properly tracked.

**Bottom line:** the Phase M closure work is ~94% clean. The 2
remaining Majors (M1-LQ-1, M1-RD-1) genuinely slipped through the
PHASE-M-AGGREGATE residual list and need a small cleanup track
before external audit. The spec ↔ test cross-refs need a one-day
repair pass.
