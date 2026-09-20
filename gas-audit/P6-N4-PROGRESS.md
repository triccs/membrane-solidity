# P6 / N4 + G4c + G4b-fixup — the venue-recall call, the share-0 regression, and the hostile armer

Worktree `.claude/worktrees/gas-audit-liquidation`, branch
`proposal/liquidation-gas-behavioral`, baseline `b005e68d`.
Gas baseline for every number below: `gas-audit/results/membrane-isolate-P5-G4.json`.
Every run uses `ATTR_SUFFIX=-isolate-P6-N4`; results in
`gas-audit/results/membrane-isolate-P6-N4.json`.

---

## N4 — skip the venue-recall external call when the position has no venues

### The defect

`Cdp.accrueAndReadDebt` (step 1) walks `p.deployedTo` inside
`_retrievableVenueCdt` to produce `venueRecallAmount`. One step later
`_step1_5_venueRecall` calls `cdp.getDeployedTo(positionId)` — a SECOND external
call over the SAME array — and returns immediately when the list is empty. The
slot map records it: `_positions[2].deployedTo.length` is read cold in accrual
and warm again in recall (`gas-audit/results/SLOT-MAP-S2-steady.md:295`).

### Which gate is provably neutral — (a) is REFUTED, (b) SHIPS

The task offered two gates. They are not equivalent.

**(a) `venueRecallAmount == 0` — NOT neutral. Refuted by experiment, not argued.**

`_retrievableVenueCdt` (`contracts/Cdp.sol:4560`) swallows a per-venue failure
with a bare `catch {}` and contributes 0. So `venueRecallAmount == 0` is
reachable on a position that HAS venues, and for those venues
`_step1_5_venueRecall` still has observable work to do:

| shape | `venueRecallAmount` | what recall still does |
|---|---|---|
| venue's `retrievableCdt` reverts / OOGs / has no code | 0 | `cdp.markVenueLiquidationFailed(...)` — **a CDP STORAGE WRITE** (`globalVenueBannedUntil[venue]`) — plus `VenueRecallSkipped(…,"view_revert")` |
| venue is globally banned and reports 0 | 0 | `VenueRecallSkipped(…,"banned")` |
| `deployedTo[i].venue == address(0)` | 0 | same as row 1 (the extcodesize check inside `try` reverts and is caught) |
| `gasleft()` below the reserve | 0 | `VenueRecallSkipped(…,"no_gas_view")` |

Measured rather than reasoned (reason-vs-test discipline): the gate was
temporarily set to `p.venueRecallAmount == 0` and `test/Stream4/*` run — **16
tests went red**, including `test_ViewRevert_MarksFailedAndBans`,
`test_CallRevert_MarksFailedAndBans`, `test_BannedVenue_SkippedNextLiquidation`
and `test_FailedVenue_CascadeContinuesToNextVenue`. Gate restored, all 59 green.
(Some of those 16 are a mock artefact — `MockPositionAndVenueView._venueRecall`
is set independently of `pushVenue` — but the ban/skip rows above hold on the
REAL `Cdp` and are the load-bearing ones.)

**(b) `venueCount == 0` — neutral, and shipped.**

`ILiquidationPositionView.accrueAndReadDebt` gains a 4th return,
`venueCount`, populated from the `deployedTo.length` that
`_retrievableVenueCdt` already loads (it now returns it; zero extra SLOAD).
`LiquidationPropagation` carries it from step 1 to step 1.5, and step 1.5 gates
on it at exactly the point the `getDeployedTo` call used to sit.

Proof of neutrality: `venueCount == 0` ⟺ `getDeployedTo(positionId).length == 0`
(both read `_positions[positionId].deployedTo`; `Cdp.getDeployedTo`
`contracts/Cdp.sol:3284` is a straight memory copy of that array). When the
array is empty the old code reached `if (venues.length == 0) return p;` having
made no storage write, emitted no event and thrown no revert — so the gate
removes exactly one CALL frame and nothing else. When the array is non-empty the
call is made exactly as before.

The `catch` arm is preserved too: a `positionView` that does not implement the
venue surface returns `venueCount == 0` from its own `accrueAndReadDebt` and
still reaches `return p` — the same outcome the caught revert produced.

**Selector impact: none.** Return types are not part of a Solidity selector, so
`accrueAndReadDebt(uint256,address)` keeps its selector; only the return tuple
grows. `scripts/check-selector-conformance.py` and
`scripts/check-denom-key-conformance.py` are both green.

**Stable-collateral `recallOnly` lane (worktree
`stable-collateral-no-delay-isolation`, read-only) is safe.** There
`_step1_5_venueRecall` is still called from `_liquidate` right after
`_step1_debtAccrue` (`:937`), and `p.recallOnly` is set later, inside
`_step2_collateralAssess` (`:1416`). The gate fires only when the position has
ZERO venues — a recall that CURES necessarily has a venue — so no curing recall
can be skipped. Gating on the amount (option a) would NOT have been safe there,
which is a second reason it was rejected.

### Interface change and the implementers updated

`ILiquidationPositionView.accrueAndReadDebt` → `(totalDebt, creditPrice,
venueRecallAmount, venueCount)`.

| implementer / call site | change |
|---|---|
| `contracts/Cdp.sol:4305` (real) | returns `venueCount` from `_retrievableVenueCdt`'s new 2nd return |
| `contracts/Cdp.sol:4560` `_retrievableVenueCdt` | now returns `(total, venueCount)`; `positionDebt` ignores the 2nd |
| `contracts/LiquidationEngine.sol` `_step1_debtAccrue` | destructures 4, stores `p.venueCount` |
| `contracts/LiquidationEngine.sol` `_arm` | `(td, cp,,)` — drops it, no recall on the arm path |
| `test/LiquidationEngine.t.sol` `MockPositionView` | returns 0 — has no venue surface |
| `test/invariants/…/MirrorView` | returns 0 — has no venue surface |
| `test/Stream4/Stream4LEFixture.t.sol` `MockPositionAndVenueView` | returns `_deployedTo[positionId].length` — derived from the SAME mapping `getDeployedTo` reads, never from the independently-settable `_venueRecall` |
| `test/Cdp.t.sol`, `test/integration/RevenueDistributionIntegration.t.sol` | extra `,` in the destructuring |

### New tests

- `test/Stream4/VenueRecall.t.sol::test_N4_NoVenue_GetDeployedToIsNeverCalled` —
  `vm.expectCall(..., "getDeployedTo(uint256)", 0)`: the frame is gone.
- `…::test_N4_WithVenue_GetDeployedToStillCalledExactlyOnce` — count 1, recall
  still runs in full.
- `test/Stream4/DeploymentVenue.t.sol::test_N4_VenueCount_MirrorsGetDeployedToLength`
  — the interface contract on the REAL `Cdp`, across 0 / 2 / 1 venues.
- `…::test_N4_RevertingVenue_ZeroRecallAmountButNonZeroCount` and
  `…::test_N4_EmptyVenue_ZeroRecallAmountButNonZeroCount` — the two real-`Cdp`
  shapes where the amount is 0 and the count is not. These are the regression
  that pins the gate to the COUNT.

### Gas — `--isolate`, `membrane-isolate-P6-N4.json` vs `membrane-isolate-P5-G4.json`

| scenario | P5-G4 | P6-N4 | delta |
|---|---:|---:|---:|
| `S1_timerExpiry_steady` | 555,976 | 552,461 | **−3,515** |
| `S1r_bandBreach_registryWired_steady` | 621,234 | 617,719 | −3,515 |
| `S2_bandBreach_steady` | 572,236 | 568,721 | −3,515 |
| `S2_bandBreach_virgin` | 674,836 | 671,321 | −3,515 |
| `S3_bandBreach_3slots_virgin` | 770,464 | 766,949 | −3,515 |
| `S3b_bandBreach_walk30_virgin` | 689,516 | 686,001 | −3,515 |
| `S5_smallPosition_debtZeroed_steady` | 540,663 | 537,148 | −3,515 |
| `S6_batch_N1_steady` | 593,948 | 590,433 | −3,515 |
| `S6_batch_N5_steady` | 1,825,784 | 1,808,209 | **−17,575** (−3,515/pos) |
| `S6_batch_N20_steady` | 6,437,612 | 6,367,312 | **−70,300** (−3,515/pos) |
| `S7b/S7c/S7d` oracle shapes | — | — | −3,515 each |
| `S9_brokeWindow_noSplit` | 521,632 | 518,117 | −3,515 |
| `S9_brokeWindow_withArmerSplit` | 554,917 | 551,402 | −3,515 |
| `S9_expiry_withArmerSplit` | 556,096 | 552,581 | −3,515 |
| `S9_armViaLiquidate_single` | 364,836 | 361,202 | −3,634 |
| **`S9_armTimer_single`** | 251,815 | 251,863 | **+48** |
| **`S9_armTimers_N5`** | 895,887 | 896,131 | **+244** (+49/pos) |
| **`S9_armTimers_N20`** | 3,290,420 | 3,291,435 | **+1,015** (+51/pos) |
| every `S8_*` Cdp-only lifecycle | — | — | **0** |

−3,515 beats the −2,900 estimate: the removed frame is a CALL plus the
`DeploymentVenue[]` memory copy `getDeployedTo` builds and ABI-encodes.

**The cost side, stated plainly:** the G4a arm path pays **+48 to +51 per arm**
because `accrueAndReadDebt` now returns a 4th word it discards. It is the ABI
encode/decode of that word, not work. A dedicated arm-only accrual entrypoint
would buy it back at the price of a selector and bytecode; not worth it against
−3,515 on every liquidation. No `S8_*` (Cdp-only) scenario moves — `positionDebt`
is untouched externally.

### Sizes

| contract | P5-G4 | P6-N4 | delta | EIP-170 headroom |
|---|---:|---:|---:|---:|
| `LiquidationEngine` | 23,668 | 23,729 | +61 | 847 |
| `Cdp` | 55,056 | 55,106 | +50 | n/a (already over; known-red trio) |

### Suites

Full `forge test --skip CuratorAprRate.t.sol`: **4,289 passed / 10 failed / 4
skipped**. All 10 failures are PRE-EXISTING — reproduced byte-identically (same
gas, same messages) on the baseline by reverse-applying this change:

- 8 × `test/UsdcBlacklistAuction.t.sol` `AssetTokenAlreadyWired` (known-red, see
  the asset-token-denom-injectivity memory)
- `test/invariants/CoverageContainmentInvariants.t.sol::test_handlerReachesRealCoverage_andIsBlockedOnTheDV`
- `test/regression/R22AllocatorCostBasis.t.sol::testFuzz_R22_LedgerBoundedOnBothSides`

Both deploy sims (`DeployLiquidationCore`, `DeployFullSystem`) pass.

---

## G4c — restore G4b's share-0 cost. **NO COMMIT: both variants missed the bar.**

Goal: get the share-0 path back to within +50 of the pre-G4b numbers, which after
N4's −3,515 are S1 **551,613**, S2 **567,803**, S6_N20 **6,348,952**.
G4b's overhead to recover: **+848 / +918 / +18,360**.

### Variant table (`--isolate`, each variant built and measured on its own)

| variant | S1 | vs pre-G4b | S2 | vs pre-G4b | S6_N20 | vs pre-G4b | engine size |
|---|---:|---:|---:|---:|---:|---:|---:|
| G4b as written (post-N4) | 552,461 | +848 | 568,721 | +918 | 6,367,312 | +18,360 | 23,729 |
| **V1** — early branch, share-0 takes the EXACT pre-G4b loop body | 552,434 | **+821** | 568,456 | **+653** | 6,362,012 | +13,060 | **24,003 (+274)** |
| **V2** — split lifted into an `internal _settleCallerFee` | 552,371 | **+758** | 568,643 | **+840** | 6,365,752 | +16,800 | **23,666 (−63)** |
| target | ≤551,663 | ≤+50 | ≤567,853 | ≤+50 | ≤6,349,952 | ≤+50/pos | ≤23,668 |

Neither variant comes close. V1 recovers 27 of 848 and COSTS 274 B of bytecode
(the duplicated loop body). V2 recovers 90 of 848 and SAVES 63 B.
Share-5000 got no worse in either (V2: `S9_brokeWindow_withArmerSplit` −116,
`S9_expiry_withArmerSplit` −90).

### Why — the +918 was never in the loop

The task's hypothesis was via-IR stack re-layout of the per-asset loop. The
attribution diff refutes it. `attr-S1_timerExpiry_steady-isolate-P4-D4n.json`
(pre-G4b) vs `…-P5-G4.json`, EVERY counter:

```
TOTALS          (no change at all)
PER-ACCOUNT     engine: warmSloads 15 -> 16 (+1)
```

No extra calls, no extra cold SLOADs, no extra SSTOREs, no extra logs, no extra
log bytes. So of the +918:

- **~100 gas** is one genuinely new warm SLOAD — `_armerFeeShare`, which packs
  into `protocolFeeRecipient`'s already-warm slot and is read on every
  DelayExpired/BrokeWindow close because those are exactly the outcomes that
  carry an armer.
- **~818 gas is pure EXECUTION** — no state access at all. It is the via-IR
  code-shape cost of G4b's OTHER change: `address armer` added to
  `LiquidationPropagation`, the memory struct threaded through all nine step
  functions, plus the widened `_step9_feeTransfer` frame. Restructuring the
  caller-fee block cannot reach it, which is exactly what V1 and V2 measured.

**Per the task's own instruction, NOTHING is committed as G4c.** The lever that
would actually work is removing the `armer` field from the propagation struct
(read `_timers[key].caller` at step 9 instead) — that trades ~818 gas of
execution for a storage read on the paths that carry an armer, and needs the
owner's call, not a neutral commit.

**V2's `_settleCallerFee` extraction IS kept — but as part of the fixup commit
below, not as a gas commit.** It earns its place there structurally (the
try/catch and the fallback leg belong in their own frame) and it happens to pay
back −78..−116 gas and −63 B on the way.

---

## FIXUP (G4b) — the armer leg can never revert the cascade

### The CRITICAL, reproduced

`SeizureTransfer.attempt` classifies only the SENDER as frozen and bubbles a
RECIPIENT-specific failure as `SeizureTransferFailed`
(`contracts/lib/SeizureTransfer.sol:99-105`). G4b's armer `pullFee` leg had no
try/catch, and `p.armer` is `LiquidationTimer.caller` — set by whoever armed the
timer, which is permissionless and batchable through `Cdp.armTimers`. So an
attacker could arm every at-risk position with a transfer-hostile address
(hook-reverting contract, issuer-blacklisted account) and brick their
liquidation for up to 2×delay, the stale-timer amnesty being the only escape.

Measured, not argued: the two new tests were added and run against the
UNFIXED engine first —

```
[FAIL: RecipientTransferFailed(0x…3333)] test_G4bFix_HostileArmer_DoesNotBrickLiquidation()
[FAIL: RecipientTransferFailed(0x…3333)] test_G4bFix_HostileArmer_CloserReceivesTheArmerShare()
```

— the WHOLE `liquidate` reverts. Both pass after the fix.

### The fix

The armer leg runs inside `try`. A genuine ISSUER freeze (the `bool` return)
keeps today's freeze-tail semantics exactly. A REVERT redirects the armer's
share to the CLOSER — never left in the position, which would silently
under-charge the borrower's penalty and break the `armerAmt + closerAmt ==
callerAmt` identity — and emits
`ArmerFeeSkipped(positionId, armer, asset, amount, reason)`.

**Indexer semantics change (d):** `CallerFeePaid` now carries the partial
(closer) leg, and on a redirect it is emitted TWICE for one asset; the sum over
an asset still equals the undivided caller fee, and `callerFeeDenoms/Amounts`
still records the full moved amount as one entry. `ArmerFeeSkipped` must be read
alongside it.

The catch's fallback leg keeps the closer's semantics: it may still revert, but
only on `p.caller` — `msg.sender`, and exactly what the pre-G4b single leg did.

### `SEIZE_GAS_FLOOR` (e) — answered, not tested

`SEIZE_GAS_FLOOR = 400_000` is re-checked inside every `SeizureTransfer`
guarded call, so a split cascade makes **2N** caller-axis guarded calls instead
of N (3N on the redirect path). A deep multi-asset cascade therefore reaches the
floor one asset earlier than before, and `InsufficientSeizureGas` bubbles — the
same DoS class this fixup closes for the hostile armer.

Two mitigating facts: the extra leg exists ONLY when `armerFeeShare != 0` (the
default is 0), the position carries an armer, and the outcome is
DelayExpired/BrokeWindow; and the new `try` now CATCHES an
`InsufficientSeizureGas` raised by the ARMER leg and redirects to the closer,
whose own leg re-checks the floor. **Not tested**: the G4 harness drives
`MockFeeExtractor`, which never enters `SeizureTransfer`, so the floor is
unreachable from it. Expressing it needs a real-extractor multi-asset fixture —
flagged for the owner, not built here.

### Other test work in this commit

- **Freeze tail (b), previously zero coverage**:
  `test_G4b_FreezeTail_CloserLegFrozen_NothingRecordedNothingDebited` (nothing
  moved ⇒ nothing recorded, no M1-LE-2 debit, asset keeps its full amount for
  the blacklist auction) and
  `test_G4b_FreezeTail_ArmerLegFrozen_CloserLegRecordedAndDebited` (only the leg
  that MOVED is recorded and debited — recording the undivided `callerAmt` would
  debit collateral that never left the lockbox). Both pass on G4b as written;
  they pin behaviour that had none.
- **Two-sided eligibility fuzz (c)**:
  `testFuzz_G4a_EligibilityParity_TwoSided(uint256 rawLtv, uint8 rawMode)` — the
  twin-engine comparison over plain / amnesty / frozen / instant.
  **It found a trap worth recording.** The naive property "`armTimer` never
  leaves a timer where `liquidate` did not" FAILS at a deep breach on the
  amnesty axis — not because `armTimer` armed anything, but because it reverts
  `ArmAboveWindow` AFTER the amnesty `delete`, so the rollback RESTORES the
  stale timer while `liquidate` succeeds and clears it. "A timer is present" is
  not "this call wrote one" whenever a timer pre-exists, which is precisely why
  the single-sided fuzz never met it. The property is now stated correctly:
  on success, `armTimer` armed ⇒ `liquidate` armed; on revert, the timer state
  is byte-identical to the pre-call snapshot.

### Gates

- `scripts/trycatch-codesize.json`: the new `try ext.pullFee(...)` is waived
  STRUCTURAL with provenance — the CLOSER leg calls the same `ext` unguarded one
  line earlier at every share below 10_000, so reaching the armer try proves
  `ext` has code; at share == 10_000 exactly the catch's fallback reverts
  immediately after, the same outcome as pre-fixup. Gate goes 11 → 10 unguarded
  sites (the other 10 pre-existing, gate already red at baseline).
- `scripts/selector-conformance.json`: `ILiquidationEngineArm` classified →
  `LiquidationEngine`. It was left unclassified by G4a (`e14b15d1`) and the
  PostToolUse hook flagged it on every edit. Gate exit is 2 both before and
  after — an unrelated pre-existing "no artifact for VenueVaultFactory".
- `scripts/check-swallowed-catch.sh`: the new catch is NOT flagged (it emits).
  Its FAIL is pre-existing (DiscoVault/TrancheVault `claimLenderPoints`).

### Final gas and size (vs `membrane-isolate-P5-G4.json`, i.e. N4 + V2 + fixup)

| scenario | P5-G4 | final | delta |
|---|---:|---:|---:|
| `S1_timerExpiry_steady` | 555,976 | 552,371 | **−3,605** |
| `S2_bandBreach_steady` | 572,236 | 568,640 | −3,596 |
| `S2_bandBreach_virgin` | 674,836 | 671,240 | −3,596 |
| `S3_bandBreach_3slots_virgin` | 770,464 | 766,868 | −3,596 |
| `S5_smallPosition_debtZeroed_steady` | 540,663 | 537,067 | −3,596 |
| `S6_batch_N5_steady` | 1,825,784 | 1,807,804 | −17,980 |
| `S6_batch_N20_steady` | 6,437,612 | 6,365,692 | **−71,920** |
| `S9_brokeWindow_noSplit` (share 0) | 521,632 | 518,027 | −3,605 |
| `S9_brokeWindow_withArmerSplit` (share 5000) | 554,917 | 551,318 | −3,599 |
| `S9_expiry_withArmerSplit` (share 5000) | 556,096 | 552,491 | −3,605 |
| `S9_armViaLiquidate_single` | 364,836 | 361,182 | −3,654 |
| `S9_armTimer_single` | 251,815 | 251,854 | **+39** |
| `S9_armTimers_N20` | 3,290,420 | 3,291,418 | **+998** |
| every `S8_*` Cdp-only lifecycle | — | — | **0** |

| contract | P5-G4 | final | delta | EIP-170 headroom |
|---|---:|---:|---:|---:|
| `LiquidationEngine` | 23,668 | **24,037** | +369 | **539** |
| `Cdp` | 55,056 | 55,106 | +50 | n/a (known-red) |

**SIZE WARNING for the owner.** The engine is now 24,037 B with 539 B of
headroom. GAS_DECISIONS already records `engine + G4 + stable-collateral =
24,717 B`, i.e. 141 B OVER EIP-170 at 23,668; at 24,037 that merge is ~510 B
over. The fixup is not optional (it closes a CRITICAL), so the headroom must
come from the lever already named there: rebuild `_arm` on `_step1_debtAccrue` +
`_step2_collateralAssess` instead of hand-rolling the classification.

### Suites

Full `forge test --skip CuratorAprRate.t.sol`: **4,294 passed / 10 failed / 4
skipped**. The 10 are the SAME pre-existing set as before commit 1, reproduced
byte-identically on the baseline. G4 suite 32/32. Both deploy sims pass.
