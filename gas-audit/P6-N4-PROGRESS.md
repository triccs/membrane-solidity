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
