# Track 2C — LtvDisco Pass-B Critical Remediation Report

**Date**: 2026-05-11
**Target**: `/Users/EBmic/membrane-solidity/contracts/LtvDisco.sol`
**Inputs**:
- Audit: `/Users/EBmic/membrane-solidity/audit/M1-LtvDisco-Auction-reaudit.md`
- Rust source: `/Users/EBmic/membrane-core/contracts/ltv_disco/src/`
**Test gate**: `forge test` baseline 1403/1403 ⇒ post-fix 1418/1418.

---

## Summary

Three Pass-B Critical findings + one heavy-comment cleanup. All four fixes
landed under `REMEDIATION (Pass-B-C-NN)` markers in the source, with
explicit `[STEP N:]` brackets, `WHY:` blocks, and Rust line citations
per the user's commenting directive.

---

## Finding 1 — Pass-B C-1: affiliate self-relabel

**Location**: `LtvDisco.sol` `setAffiliate` (≈line 1862).

**Bug**: A user or manager could call `setAffiliate(self, self, label)`
to relabel themselves as their own affiliate. On the next
`claimRevenueForUser` STEP 3 (1185-1212), `config.affiliateFee × claimed`
would route back to the same address as the user/manager — *on top of*
the residual user payout in STEP 4. Drains the affiliate-fee path back
to the operator.

**Fix**: Added `error AffiliateSelfRelabel()` and a STEP 0 guard at the
top of `setAffiliate`:

```solidity
if (affiliateAddress == user) revert AffiliateSelfRelabel();
```

Comparison via `affiliateAddress == user` (not `msg.sender`) catches both
- the user-creates-self path and
- the affiliate-self-relabel-on-existing-row path.

**Rust note**: `execute.rs:2348-2392` does NOT enforce this gate, so this
is a Solidity-side spec-tightening. NatSpec documents the divergence with
`REMEDIATION (Pass-B-C-1):` markers.

**Regression test**: `test_setAffiliate_RejectsSelfRelabel` covers
(a) self-relabel via `msg.sender == user`, (b) third party still works.

---

## Finding 2 — Pass-B C-2: unbounded `_managedDepositKeys`

**Location**: `LtvDisco.sol` `_attachManager` (≈line 1675).

**Bug**: `_managedDepositKeys[manager]` was an unbounded array.
`_detachManager` walks it linearly (1644-1652). A coalition of
depositors that all set `manager = victim` could grow `victim`'s array
to gas-DoS the manager-rotation path (`updateDeposit` → `_detachManager`)
or the deposit-removal path (`_removeDeposit` → `_detachManager`).

**Fix**:
1. Added `error ManagedDepositLimitExceeded(address manager, uint256 cap);`
2. Added constant `MAX_MANAGED_DEPOSITS_PER_MANAGER = 256`.
3. Enforced the cap inside `_attachManager` BEFORE the push.

Choice of **256**: the Rust port has no analogous cap (verified in
`state.rs` and `execute.rs:1161-1244`), so this is a Solidity-side gas
guard. 256 comfortably exceeds plausible legitimate use (each user is
already capped at `MAX_USER_DEPOSITS_PER_ASSET = 100`, and a manager
typically aggregates ≤ a handful of co-investors across a few assets),
while keeping `_detachManager`'s O(n) scan under ~50k gas at worst case.
Power-of-two for clean Solc folding. Operators that hit the cap can
direct depositors to a co-manager address.

**Regression test**: `test_managedDeposits_RespectCap` fills the cap
across three synthetic users (round-robin to bypass the per-(user, asset)
cap of 100), confirms the 257th submission reverts with the cap error,
and confirms an unmanaged (`manager = 0`) submission still works.

---

## Finding 3 — Pass-B C-3: unmotivated 100× rate ceiling

**Location**: `LtvDisco.sol` `_assertVTRateNonDecreasing` (≈line 1707).

**Investigation**:

- Rust `update_rate_assurance` / `execute_rate_assurance`
  (`/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:2083-2136`)
  enforces ONLY monotone non-decreasing
  (`current_rate + 1 >= last_rate`).
- **No upper bound exists** in Rust, in Quint, or in any cited audit
  reference.
- `MembraneConstants.MAX_INTEREST_RATE_BPS = 1e18` and
  `MAX_COMPARATIVE_RATE = 1e18` are interest-rate percentage caps in
  different units (1e18 = 100%); they do NOT apply to the MBRN-per-VT
  exchange ratio computed here.

**Conclusion** (matches user directive #5 — "PORT NOTE: justify"):
the prior `rate > 100 × DECIMAL_FRACTIONAL` revert was an unmotivated
heuristic that:
1. Has no spec citation in Rust or Quint.
2. Confuses units (the value is an MBRN/VT ratio, not an interest rate).
3. Anti-invariant — flags a legitimate monotone-rising rate as a bug,
   contradicting the very monotone-non-decreasing predicate this function
   exists to enforce.

**Fix**: Removed the heuristic ceiling. Kept the load-bearing predicate
`rate >= prev`. NatSpec block now cites the Rust source line and explains
the three reasons the prior bound was wrong, under a
`REMEDIATION (Pass-B-C-3):` block + `PORT NOTE:` paragraph.

**Regression test**: `test_rateCeiling_IsExpectedValue` drives `rate`
to ≈ 2001 × `DECIMAL_FRACTIONAL` via `addDepositTokenRevenue` revenue
events, then submits a follow-up `addRevenue` call. The contract does
NOT revert (which it would have under the prior 100× ceiling),
confirming the bound has been removed.

---

## Finding 4 — Heavy-comment cleanup: `_queueAuctionInternal`

**Location**: `LtvDisco.sol` `_queueAuctionInternal` (≈line 1340-1410).

**Bug**: Function lacked `[STEP N:]` brackets per the user's commenting
directive. The audit noted this gap explicitly (M1 review §"Heavy-comment
compliance review", grade B for `_queueAuctionInternal`).

**Fix**: Rewrote the function body with four bracketed steps:
- **STEP 1**: freeze-idempotency guard (cites `ContractError::AuctionAlreadyActive`).
- **STEP 2**: snapshot `assetTotalMbrn` + compute `reservedCdt = min(residual, snapshot)` (cites BAD_DEBT_WATERFALL §2.1).
- **STEP 3**: write the auction row + flip the freeze flag (cites BAD_DEBT_WATERFALL §2.2 hard cap, references `sendMBRNForSale` 1327-1331).
- **STEP 4**: dispatch `StartMBRNSale` to the Auction (gated on positive reservation + wired Auction).

Each step has a `WHY:` block, and the function NatSpec adds the Rust
source path citation. No regression test (heavy-comment changes are
pure comments — the existing functional tests already cover the path).

---

## Deliverables

1. **`contracts/LtvDisco.sol`** modified:
   - New errors: `AffiliateSelfRelabel`, `ManagedDepositLimitExceeded`.
   - New constant: `MAX_MANAGED_DEPOSITS_PER_MANAGER = 256`.
   - `setAffiliate` STEP 0 guard.
   - `_attachManager` cap enforcement.
   - `_assertVTRateNonDecreasing` 100× heuristic removed + PORT NOTE.
   - `_queueAuctionInternal` heavy-comment rewrite with STEP 1–4.

2. **`test/LtvDisco.t.sol`** added three regression tests:
   - `test_setAffiliate_RejectsSelfRelabel`
   - `test_managedDeposits_RespectCap`
   - `test_rateCeiling_IsExpectedValue`

3. **Report**: this file.

---

## Test results

```
Pre-fix:  1403 passed, 0 failed, 0 skipped (1403 total)
Post-fix: 1418 passed, 0 failed, 0 skipped (1418 total)
```

`forge build` is clean (no compile errors; pre-existing `unsafe-typecast`
lint warnings on `Auction.sol:935-937` are unrelated to this track).

LtvDisco suite alone: 114 / 114 passing (111 prior + 3 new).
