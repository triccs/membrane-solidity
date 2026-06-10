# Phase O Stream 3.A — Test Followups Closure

**Date:** 2026-05-15
**Baseline (entry):** 1507 / 1507 passing.
**Result:** 1511 / 1511 passing.
**Scope:** Close the two `TODO(stream3a-followup)` items deferred during
Stream 3.A. No `contracts/*.sol` changes; tests only.

---

## Items closed

### 1. `test/regression/Bug03.t.sol::test_Conservation_AcrossAllCapacityProfiles`

**Symptom (entry):** The cascade-conservation fuzz loop ran exactly one
iteration before breaking. The original (pre-Stream-3.A) version reset the
mocks per iter and used the `setX(address)` setters to re-wire `cdp`; under
the one-shot `initialize` pattern, `cdp` cannot be rewired after init.

**Fix:** Refactored the per-fixture deploy / wire flow out of `setUp` into
a `_deployGraph()` internal helper. The loop now invokes `_deployGraph()`
at the top of each iteration `i > 0` (the first iter re-uses the
`setUp`-deployed fixture). Each iteration therefore operates on a FRESH
`cdp + collateral + debt + sysd + cdt + 5 mocks + disco stub` graph,
wired via one-shot `initialize`. The `break` after iter-1 is gone and all
5 capacity profiles (`{100, 1_000, 1_000_000, 1, 7}`) now exercise the
conservation invariant `amountIn == reserve + disco + junior + senior +
haircut`.

**Cost:** Test gas climbed from ~197k (single iter) to ~50M (5 full graph
deploys + 5 cascades). Still negligible relative to suite budget.

**Files:**
- `/Users/EBmic/membrane-solidity/test/regression/Bug03.t.sol`

### 2. `test/LtvDisco.t.sol::test_clearBadDebtFreeze_silent_when_cdp_unwired`

**Symptom (entry):** The body was a conservative pair of assertions
(`callCount` unchanged + asset not frozen) — the comment acknowledged the
silent-skip branch was "verified by code inspection" only.

**Investigation:** The original test commented "calls into CDP only when
shortfall > 0 AND cdpContract != 0". That guard NO LONGER EXISTS in the
contract — the LTV-C-01 audit fix moved the CDP shortfall handoff out of
Disco entirely (it's now owned by `Auction._terminateAsset` →
`cdpShortfallHandler.handleAuctionShortfall`). Current
`clearBadDebtFreeze` never references `cdpContract`; the only silent-skip
branch is the `!a.active` early return at `LtvDisco.sol:1573-1576`.

**Spec divergence note:** the test name's "silent when cdp unwired"
framing is preserved because it is still a meaningful property — it
asserts that `cdpContract == address(0)` does not break the freeze-lift
hook. The contract-side change is that this property is now SHAPED by
"function does not reference cdpContract" rather than "function has an
explicit `cdpContract == 0` guard". The test NatSpec updates the doc-link
to reference the current line range (`LtvDisco.sol:1566-1595`) and
explains the post-audit shape.

**Fix:** Replaced the conservative body with material assertions on a
fresh disco built with `cdpContract = address(0)`:
- `expectEmit` the documented silent-skip event:
  `AuctionFreezeLifted(ATOM, 0, 50e18, 0)`.
- `clearBadDebtFreeze(ATOM, 50e18)` does NOT revert.
- `assertFalse(d2.isAssetFrozen(ATOM))`.
- Destructure `d2.assetAuction(ATOM)` and assert every field is its
  zero-value default (`mbrnUnderAssetSnapshot`, `mbrnAllocated`,
  `mbrnUsed`, `cdtFulfilled`, `reservedCdt` all `0`, `active` `false`).
- `cdp.callCount()` unchanged from baseline (Disco synthesizes no
  CDP-shaped call).
- Sanity-check `d2.cdpContract() == address(0)` to keep the
  "cdp-unwired" premise tight against future contract drift.

**Files:**
- `/Users/EBmic/membrane-solidity/test/LtvDisco.t.sol`

---

## Acceptance gates

- `forge build` — clean (no errors; only pre-existing lint notes).
- `forge test` — **1511 / 1511 passing** (≥ 1507 baseline, gained
  coverage on the Bug03 loop iterations).
- `Bug03.t.sol` conservation loop iterates over all 5 capacity profiles.
- `test_clearBadDebtFreeze_silent_when_cdp_unwired` exercises the
  silent-skip branch with 8 material assertions on the post-call state.
- Verbose specs (`specs/verbose/*`) reference neither test name; no spec
  sync needed under `.claude/skills/sync-verbose-specs/SKILL.md`.

## Spec sync per `sync-verbose-specs`

Ran `grep` against `specs/verbose/` for `Bug03`,
`test_clearBadDebtFreeze_silent_when_cdp_unwired`, and
`stream3a-followup`: zero hits. The only references live in
`audit/STREAM3A-INIT-PATTERN.md` (the parent stream report, now annotated
with a `Followups closed` section). No `specs/verbose/0[0-4]-*.md`
material change is required because:

- No state variables added/removed/renamed.
- No external functions added/removed/renamed.
- No precondition / invariant / REMEDIATION marker shifted.
- No cross-organ call surface changed.

All changes are test-only.

## Constraint observance

- DID NOT modify any `contracts/*.sol`.
- DID NOT modify other test files (only the two named files +
  `audit/STREAM3A-INIT-PATTERN.md` annotation).
- The Bug03 scenario IS reconstructable under the frozen-core model via
  per-iter redeployment; no "BUG SCENARIO OBSOLETE" note needed.
- For LtvDisco the contract has no `cdpContract == 0` guard but DOES
  have a more general silent-skip (`!a.active` early return) that is the
  semantic successor; the test was restored against the actual current
  behavior with the NatSpec updated to match.
