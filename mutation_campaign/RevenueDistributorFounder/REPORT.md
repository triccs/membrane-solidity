# Mutation Campaign Report — RevenueDistributorFounder

- **Target:** `contracts/RevenueDistributor.sol` (founder skim STEP D-2.5/D-5.5 added; full contract mutated)
- **Tests:** `**/*RevenueDistributor*.t.sol` (unit + L5 invariant suite)
- **Mutators:** AOR, ROR, LOR (`--timeout 120`)
- **Campaign result:** 189 / 252 caught = **75.0%** (below the 80% gate)
- **Post-hardening effective:** 204 / 252 = **81.0%** (gate ✓) after 9 kill-tests added; every claimed kill verified by applying the mutant and observing the suite fail; canonical suite green (65 passed).

## Kills added post-campaign (15)

| Mutants | Defect class | Kill test |
|---|---|---|
| ROR_60 (`sum !=` → `<`) | Constructor silently accepts an ABOVE-one split (timelock path was masked by the `_checkInvariants` tail + an unselective `expectRevert()`) | `test_Constructor_RejectsSplitAboveOne` (specific selector) |
| ROR_3 (skim gate → `timestamp != expiry`) | **Founder skim would run FOREVER past expiry** except the single expiry second — no test distributed strictly after expiry | `test_FounderSkim_OffStrictlyAfterExpiry` |
| AOR_0, AOR_1, ROR_1, ROR_2 (window `+`→`/`,`%`; `<`→`<=`,`==`) | Throttle never asserted to BLOCK; boundary never asserted OPEN | `test_Distribute_WindowThrottle_BlocksThenOpensAtBoundary` |
| ROR_26, ROR_27 (fieldId `==`→`<=`,`>=`) | Unknown-field routing: old test used one fieldId + garbage payload + unselective revert | `test_ConfigUpdate_UnknownField_LexicallyBelow` / `_LexicallyAbove` (valid split payloads + specific selector) |
| ROR_53, ROR_54, ROR_56 (`flushed > 0` gate) | Flush event emission never asserted | `test_FlushHeld_EmitsHeldRevenueFlushed` |
| ROR_23 (`absorbed > bal` → `==`) | R-5 clamp never exercised with counter > physical balance | `test_AbsorbFromReserve_ClampsToActualBalance` |
| ROR_16, ROR_18, ROR_20 (disco/junior/seniorOut `> 0` → `>= 0`) | Zero-portion branches would fire spurious zero-amount credit events | `test_Distribute_ZeroPortions_NoSpuriousEvents` (strict RD-log whitelist) |

## Equivalent / accepted survivors (48)

- **uint `>= 0`/`!= 0`/`< 0` gate variants** on `amount`, `absorbed`, `consumed`, `remainder`, `held`, `heldJunior/heldSenior`, `founderPortion`, `reservePortion`, `flushed >= 0/!= 0`: unsigned domain or zero-amount no-ops with no observable state/event diff.
- **ROR_8/9/11 (refill allowance-clear `> 0` → `<`,`<=`,`==`)**: verified NOT killable — STEP D-8 later `forceApprove`s the SAME spender (transmuter) and clears via its own paths, so the D-6 leftover exists only inside the tx between D-6 and D-8 with no external code running (`nonReentrant`). `test_Distribute_FullRefillNoPull_ClearsAllowance` was added anyway as a regression guard on the end-state property.
- **ROR_6 (`seniorPortion >= 0`)**: unreachable-equivalent — senior absorbs the split remainder, so `seniorPortion == 0` requires `amount == 0`, which reverts earlier (`ZeroAmount`).
- **`seniorConsumed >= seniorPortion` truncation at equality**: no-op assign.
- **Loop-bound `i != n` rewrites**: identical iteration.
- **`allowance` clears at the tranche/disco credit sites**: pulls consume the exact approval, so the leftover is always 0 — clear-gate variants are no-ops there.
