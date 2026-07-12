# Mutation Campaign Report — VestingFounder

- **Target:** `contracts/Vesting.sol` (founder proportional vest + freeze added; full contract mutated)
- **Tests:** `**/*Vesting*.t.sol` (unit + fuzz + L5 invariant suite)
- **Mutators:** AOR, ROR, LOR (`--timeout 120`)
- **Campaign result:** 216 / 247 caught = **87.4%** (gate: ≥ 80% ✓)
- **Post-triage effective:** 218 / 247 = **88.3%** after 2 kill-tests added (verified: each fails against its target mutant, passes on canonical)

## Survivor triage (31)

### Killed post-campaign (2) — real test gaps, both PRE-EXISTING paths

| Mutant | Line | Gap | Kill test |
|---|---|---|---|
| AOR_4 | `_unlockedAmount` linear branch: `unlocked - withdrawn` → `+` | No test made TWO partial claims both inside the linear window (TwoStagedClaims' 2nd claim hits the fully-vested branch) | `test_WithdrawUnlocked_TwoPartialClaims_BothMidLinear` |
| AOR_0 | `verifyTransmutationBalance`: `oldMbrnReceived - mintedMbrn` → `+` | No test re-entered a transmutation entrypoint after `mintedMbrn > 0` | `test_TransmutationPath_ReentersAfterMint_BalanceHolds` |

### Equivalent / no-observable-diff (29)

- **uint `> 0` ⇒ `!= 0` / `>= 0` / `<= 0` / `< 0` gates** (`unlocked`, `totalUnlocked`, `n`, `amount`, `amountToMint`): unsigned domain makes these identical or funnels into the same downstream revert.
- **Loop-bound rewrites** (`i < len` ⇒ `i != len`; swap-and-pop `i != len-1` variants incl. `len±1`, `len*/1`): identical iteration or harmless self-assignment.
- **Boundary no-ops**: `nowTs <= start` (elapsed 0 ⇒ 0 anyway), `elapsed <= cliff_s` (sinceCliff 0 ⇒ 0), `linear_s < 0`/duplicated-condition forms, founder `elapsed >= DURATION` clamp at equality (same value), founder `entitled <= founderMinted` min-clamp at equality (no-op assign), LOR operand-swap on the auto-finalize condition (no side effects).
- **Founder-path survivors are ALL in this class** — every non-equivalent founder mutant was caught by the unit/fuzz/L5 stack.
- **Known remaining strictness gaps** (accepted, pre-existing, low value): `newTotal >= cap` (exactly-at-cap allocation), `newCap <= totalAllocated` (timelock cap == allocated), `fieldId >=` on the single config field. Each needs timelock plumbing for one boundary wei of behavior; documented instead of tested.
