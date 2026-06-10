# Staking — Rust↔Solidity Logic Parity Audit

**Auditor:** Claude Opus 4.7 (1M context)
**Date:** 2026-05-10
**Rust source:** `/Users/EBmic/membrane-core/contracts/staking/src/contract.rs` (2877 lines), `state.rs`.
**Solidity port:** `/Users/EBmic/membrane-solidity/contracts/Staking.sol` (455 lines).
**Reference docs:** `SOLIDITY_PORT_GUIDE.md` "Staking" section (Rules 1–4),
`quint/organs/staking.qnt`, `quint/lib/access_control.qnt:72`, Bug02 regression test.

---

## Executive summary

The Solidity port is a deliberate REDUCTION of the Rust staking contract.
Rust ships ~2900 lines of staking + delegations + emissions schedule +
governance interlock + buyback-and-burn + claim_as transmutation + dynamic
commission. Solidity ships ~450 lines that cover the MINIMUM safe surface:
stake / unstake / withdraw / restake / claim-by-denom / lock / refreshLock /
depositFee / votePower.

Three changes carry actual semantic divergence:

1. **Rewards accounting model:** Rust appends `FeeEvent { time, fee=amount_per_mbrn_staked }`
   to `FEE_EVENTS` and replays the list on every claim, filtering by
   `event.time_of_event > deposit.last_accrued`. Solidity keeps a per-denom
   global `accFeePerUnit[denom]` accumulator and per-deposit `lastIdx[user][i][denom]`
   snapshot — a Compound/MasterChef-style rate index. **Mathematically the
   same OUTPUT** as the Rust list-replay for the same fee sequence, but with
   one corner case: a new staker entering AFTER `depositFee` was called sees
   `lastIdx == 0` initially and claims the full pre-stake accumulator. This
   is documented in the contract NatSpec note (7) and is a known port deviation.
2. **Bug02 fix:** Rust `restake` re-adds the restaked amount to
   `staking_totals.stakers` (`totals.stakers += initial_restake - restake_amount`,
   line 1426), but `unstake` never DECREMENTED it — so the round-trip
   over-counts. Solidity `restake` clears `unstakeStartTime` only and leaves
   totals alone; totals are decremented in `withdrawMatured` instead. This
   is the correct Rust-spec invariant ("staking_totals.stakers is the sum of
   amounts of deposits not yet finalized via withdraw"), and matches the port
   intent documented in NatSpec point (2). The port is more correct than Rust.
3. **Unstake mechanic:** Rust collapses `unstake` and `withdraw_matured` into
   ONE entrypoint that checks per-deposit unstake_start_time elapsed; the
   port splits them into two distinct entrypoints (`unstake` marks,
   `withdrawMatured` finalizes). Both arrive at the same invariant.

### Divergences summary

| # | Severity | Class | Title |
|---|---|---|---|
| ST-1 | Major | Drift | New-staker overpay: per-MBRN rate index sets `lastIdx[user][i][denom] = 0` on stake, so first claim earns the full pre-stake `accFeePerUnit` history |
| ST-2 | Major | Intentional | Per-MBRN rate trick replaces Rust's FEE_EVENTS list replay; verified mathematically equivalent for same-fee sequence (modulo ST-1) |
| ST-3 | Major | Intentional (regression fix) | Bug02: Rust `restake` over-counts staking_totals; port leaves totals untouched in restake and decrements only at `withdrawMatured` |
| ST-4 | Major | Drift | `unstake(amount, hasActiveGovernanceLock)` marks ALL the user's non-perpetual deposits as unstaking; Rust marks SPECIFIC deposits matching `withdraw_amount` via `withdraw_from_state` |
| ST-5 | Major | Drift | `claimRewards(denom, sendTo)` is per-denom; Rust `claim_rewards(send_to, restake)` claims ALL denoms in one call. Port requires a loop on the caller side over each known denom |
| ST-6 | Major | Drift | Delegations entirely absent in port: `UpdateDelegations`, `DelegateFluidDelegations`, `DeclareDelegate`, plus the `DELEGATIONS` / `DELEGATE_CLAIMS` / `DELEGATE_INFO` storage. `Lock` skips delegation-handling. Governance commission flows omitted |
| ST-7 | Major | Drift | Emissions-rate / MBRN-inflation reward (`incentive_schedule`, `accumulate_interest` line 2778) entirely omitted — port has no MBRN-rewards accrual, only fee-share |
| ST-8 | Major | Drift | Buyback-and-burn (`BuybackAndBurn`, `buyback_and_burn`) + raw-CDT keep flag (`keep_raw_cdt`) omitted |
| ST-9 | Major | Drift | Governance-vote-lock interlock: Rust `unstake` queries `emissions_voting_contract.HasAnyVotes` and `can_this_addr_unstake` (checks for active proposals); port accepts `hasActiveGovernanceLock` as caller-supplied boolean — caller-supplied auth-equivalent input |
| ST-10 | Major | Drift | Rust `lock_stake(locked, amount)` SPLITS deposits to lock exactly `amount` MBRN; port `lock(lockOpt)` stamps the lock onto EVERY unlocked deposit indiscriminately |
| ST-11 | Major | Intentional | Port enforces `MIN_UNBONDING_PERIOD_S = 7 days` floor on `unstakingPeriodS` config; Rust has no floor (config holds `unstaking_period` as raw u64) — port is stricter, per `access_control.qnt:72`. Verified |
| ST-12 | Major | Intentional | `refreshLock` permissionless in both — verified |
| ST-13 | Minor | Drift | Rust `unstake` REFRESHES locks on all deposits before processing; port `unstake` does NOT refresh — perpetually-locked deposits' `lockedUntil` is not advanced before the unstake-mark loop |
| ST-14 | Minor | Drift | Vesting `Totals.vestingContract` is set via `setRevenueDistributor` indirectly? No — port stores `vestingContract` as a config address but never queries the vesting contract's balance. Rust queries `get_total_vesting` inside `deposit_fee` (line 1658) and updates `totals.vesting_contract` per call. Port hardcodes `vestingContract` total to 0 (read but never written) |
| ST-15 | Minor | Drift | `depositFee` weighted-total formula uses `vestingContract * vestingRevMultiplier` directly; Rust applies the multiplier AFTER setting `totals.vesting_contract` from the live query. Same result if `totals.vestingContract == get_total_vesting`, but port relies on external bookkeeping that doesn't exist |
| ST-16 | Minor | Drift | `votePower(user)` is a sum over user's deposits, counting unstaking ones as zero unless perpetual; Rust's vote query is more nuanced (via Governance query path); minor port simplification |
| ST-17 | Minor | Drift | Rust `Lock` perpetual-lock days CEILING is `config.lock_duration_ceiling` (DAYS) — Solidity `Lock.perpetualLockDays * 86_400 > ceiling` where ceiling is SECONDS in port — verified consistent if config tooling translates |
| ST-18 | Minor | Drift | Rust default `MIN_STAKE = 1_000_000` (1 MBRN as 6-decimal native token); Solidity port `MIN_STAKE = 1_000_000` (literal — but MBRN is typically 18-decimal ERC20). Unit divergence: 1 MBRN at 18 decimals is `1e18`, not `1_000_000` |
| ST-19 | Minor | Drift | `depositFee` per-MBRN computation: port returns `perUnit = mulRatio(amount, 1e18, weighted)`; Rust returns `decimal_division(amount, total)` then stored as the LiqAsset's `amount` field. Mathematically equivalent under fixed-point conversion, BUT the port short-circuits `weighted == 0 → perUnit = 0`, while Rust sets `total = max(total, 1)` for the same reason. Verified parity |
| ST-20 | Minor | Drift | `Lock.intendedLockDays` is set on first stake; refresh sets `lockedUntil = nowTs + intendedLockDays * 86400` only when `intendedLockDays > 0`. Rust `refresh_deposit_lock` checks `perpetual_lock.is_some()` rather than `intended_lock_days > 0`. Functional difference: if a deposit has `perpetualLockDays > 0` but `intendedLockDays == 0`, Rust refreshes; port skips |

---

## Detailed divergences

### ST-1 (Major) — New-staker overpay on per-MBRN rate index

**Solidity** (`Staking.sol:281-296` + `claimRewards:304-317`):

When a user stakes, `_deposits[user].push(d)` adds a deposit but does NOT
initialize `lastIdx[user][newIndex][denom]` for any seen denom. On first
claim:

```solidity
uint256 last = lastIdx[msg.sender][i][denom];  // = 0
if (cur > last) {
    claimed += amount * (cur - last) / 1e18;   // earns full history!
}
```

So a user staking immediately AFTER a `depositFee` call gets the full
pre-stake accumulator delta as a reward. Documented in NatSpec point (7) as a
known deviation.

**Rust** (`contract.rs:2716-2719`):

```rust
events_experienced = fee_events
    .filter(|event| event.time_of_event > deposit.last_accrued.unwrap_or(stake_time)
                 && event.time_of_event <= now)
```

Only fee events AFTER the deposit's stake_time are counted. No overpay.

**Impact:** Major economic exploit — flash-stake immediately before a known
fee deposit, claim, unstake. The pre-stake accumulator is split among all
existing stakers; a new entrant dilutes their claim by being granted the
same per-share rate as those who were present.

**Recommendation:** Snapshot `lastIdx[user][i][denom] = accFeePerUnit[denom]`
for every seen denom on stake. The cost is `O(denom_count)` per stake — the
NatSpec note correctly identifies the issue but defers the fix. Defer is
acceptable IF the denom set is provably bounded and small (e.g., CDT only).
The exploit vector requires the attacker to predict the next fee deposit;
in practice this is callable by RevenueDistributor/positions/auction, so MEV
front-run of `depositFee` is feasible.

Alternative: take a per-stake snapshot of `lastIdx` for the WHITELISTED denom
set at stake time (loop over a `seenDenoms[]` set tracked by `depositFee`).

---

### ST-2 (Major, Intentional) — Per-MBRN rate trick — VERIFIED equivalent (modulo ST-1)

**Rust** maintains `FEE_EVENTS: Item<Vec<FeeEvent>>` with per-event
`amount_per_staked_mbrn = amount / total_staked`. Claim loops over events
filtered by `event.time > deposit.last_accrued`, sums
`event.fee.amount * deposit.amount`. Then `trim_fee_events` is admin-callable
to truncate the history below the earliest `last_accrued`.

**Solidity** uses a single accumulator `accFeePerUnit[denom]` updated on each
`depositFee`; per-deposit `lastIdx[user][i][denom]` snapshots the value at
last claim. Claim adds `deposit.amount * (cur - last) / 1e18`.

The two are equivalent BY CONSTRUCTION (telescoping the sum
`Σ (event.fee.amount) = current - initial`), with two differences:
- Port has no `trim_fee_events` admin (`FEE_EVENTS` is unbounded in Rust;
  port has O(1) state per denom, no trimming needed).
- Port has the ST-1 overpay on entry.

Verified intentional per NatSpec point (1).

---

### ST-3 (Major, Intentional regression-fix) — Bug02 — VERIFIED

**Rust** (`contract.rs:1424-1427`):

```rust
let mut totals = STAKING_TOTALS.load(deps.storage)?;
totals.stakers += initial_restake - restake_amount;
STAKING_TOTALS.save(deps.storage, &totals)?;
```

Restake re-adds the restaked amount to totals. But `unstake` doesn't
decrement totals on the marking step (it only decrements on the withdrawable
amount at finalize). So:
- T0: stake 100 → totals.stakers = 100.
- T1: unstake (mark) → totals.stakers = 100 (unchanged).
- T2: restake → `totals.stakers += 100` → totals.stakers = 200. **Bug.**

**Solidity** (`Staking.sol:260-269`):

```solidity
function restake() external {
    ...
    for (uint256 i = 0; i < list.length; ++i) {
        if (list[i].unstakeStartTime != 0) {
            list[i].unstakeStartTime = 0;
        }
    }
}
```

Totals untouched. `stakingTotals.stakers` is set at `stake()` (line 195) and
decremented at `withdrawMatured()` (line 252) — round-trip invariant
preserved.

**Verified port-fix.** Regression test at `test/regression/Bug02.t.sol`.

---

### ST-4 (Major, Drift) — `unstake` marks ALL deposits

**Rust** (`contract.rs:625-697`, `unstake` → `withdraw_from_state` line 1939):
walks deposits and marks ONLY the specific deposits whose cumulative amount
satisfies `withdraw_amount`. Other deposits remain in their normal state.

**Solidity** (`Staking.sol:213-223`):

```solidity
uint64 nowTs = uint64(block.timestamp);
for (uint256 i = 0; i < list.length; ++i) {
    StakeDeposit storage d = list[i];
    if (d.locked.isLocked && d.locked.perpetualLockDays > 0) {
        continue; // perpetual lock: cannot enter unbonding
    }
    if (d.unstakeStartTime == 0) {
        d.unstakeStartTime = nowTs;
    }
}
```

The port marks EVERY non-perpetual deposit as unstaking. Then
`withdrawMatured` returns whatever is mature.

**Impact:** Major UX divergence. A user who only wants to unstake 50% of
their stake by amount cannot do so — the port marks 100%. Once marked, the
deposits are unbonding (no rewards? actually they still appear in
`_totalUserStake` and `votePower` excludes them). Voter loses vote-weight on
unrelated deposits.

The port DOES accept `mbrnAmount` as input but uses it only for the
`require(reqAmount <= total)` check; it doesn't actually limit the deposits
marked.

**Recommendation:** Walk deposits FIFO and mark only enough to satisfy
`reqAmount`. Or split a deposit (Rust pattern in `withdraw_from_state` and
`lock_stake`).

---

### ST-5 (Major, Drift) — Per-denom claim vs all-denoms

**Rust** `claim_rewards(send_to, restake)` claims ALL accumulated denoms for
the caller in one call (see `user_claims` building messages per asset).

**Solidity** `claimRewards(address denom, address sendTo)` requires one call
per denom. Caller must loop client-side.

**Impact:** UX/gas — multi-denom users pay more gas. No fund loss. Becomes
problematic if the denom set grows: forgotten denoms accrue but require
explicit per-denom claims to capture.

**Recommendation:** Add `claimAllRewards(address[] denoms, address sendTo)`
that loops. Or maintain a per-user seen-denoms set.

---

### ST-6 (Major, Drift) — Delegations omitted entirely

**Rust** (`contract.rs:876-1361, 287-294`): `UpdateDelegations`,
`DelegateFluidDelegations`, `DeclareDelegate`, plus
`DELEGATIONS`/`DELEGATE_CLAIMS`/`DELEGATE_INFO` storage. Commission flows
through delegations and decrements per-deposit rewards (line 2733
`get_delegation_commission`).

**Solidity:** entire delegation surface absent. `Config.maxCommissionRate` is
stored as config but unused. `votePower(user)` is a flat read of the user's
own deposits.

**Impact:** Functional gap — governance vote-delegation flows do not work in
the port. If the port is intended to ship without delegations (perhaps Gov
delegates via a separate contract), document explicitly.

---

### ST-7 (Major, Drift) — MBRN emissions omitted

**Rust** (`contract.rs:2778`): `accumulate_interest(deposit.amount, rate, elapsed)`
computes per-deposit MBRN-emissions rewards. The proxy mints MBRN to the
staker on claim.

**Solidity:** no `incentive_schedule`, no `accumulate_interest`. Port only
distributes fee-share via the per-MBRN rate index. Stakers do not earn MBRN
emissions in the port.

**Impact:** Major economic gap. The protocol's tokenomics may have depended
on staking emissions; without them, staking yield is fee-only.

**Recommendation:** Document explicitly that MBRN emissions are NOT minted on
claim in the port. If emissions are intended, port `accumulate_interest` and
the `osmosis_proxy.MintTokens` call.

---

### ST-9 (Major, Drift) — Governance interlock weakened

**Rust** (`contract.rs:633-649, 647-649` via `can_this_addr_unstake`): queries
`emissions_voting_contract.HasAnyVotes` and the governance contract for
active votes by the user. If active, REVERTS.

**Solidity** (`Staking.sol:203-204`): `unstake(mbrnAmount, hasActiveGovernanceLock)`
takes the lock state as a caller-supplied boolean.

**Impact:** Caller can pass `false` to skip the check, even if they have
active votes. The port is dependent on the caller acting honestly — which
defeats the purpose. The port's `IRevenueDistributor` import comment even
notes "interface stubbed here so the address can be wired up after Phase D"
— implying the actual on-chain query is deferred.

**Recommendation:** Wire the governance contract address (settable) and
query `governance.hasActiveProposals(user) || emissionsVoting.hasAnyVotes(user)`
inside `unstake`. Drop the caller-supplied arg.

---

### ST-10 (Major, Drift) — `lock` indiscriminate

**Rust** `lock_stake` (`contract.rs:2515-2588`) SPLITS deposits to lock
exactly `amount` MBRN, leaving the rest unlocked.

**Solidity** `lock(lockOpt)` (lines 325-335) stamps the lock onto every
currently-unlocked deposit — no amount parameter, no split.

**Impact:** User cannot partially lock. Functional gap.

**Recommendation:** Port the deposit-split pattern, accept an `amount`
parameter.

---

### ST-11 (Major, Intentional) — `MIN_UNBONDING_PERIOD_S = 7 days` — VERIFIED

**Solidity** (`Staking.sol:397-399, 447-449`):

```solidity
if (v < MembraneConstants.MIN_UNBONDING_PERIOD_S) {
    revert UnstakingPeriodTooShort(v, MembraneConstants.MIN_UNBONDING_PERIOD_S);
}
```

`MembraneConstants.MIN_UNBONDING_PERIOD_S = 7 days` per
`/Users/EBmic/membrane-solidity/contracts/lib/Constants.sol:77`. Validated at
construct and at config-change.

**Rust:** `unstaking_period` field is set without floor in `update_config`
(no equivalent floor check).

Port adds a hard cap from `quint/lib/access_control.qnt:72`. Verified
intentional, stricter than Rust.

---

### ST-12 (Major, Intentional) — `refreshLock` permissionless — VERIFIED

**Rust** (`contract.rs:61-105`): `refresh_lock(user, deposit_index)` — `user`
is Optional; if None, defaults to `info.sender`. Anyone can pass a user
string and refresh that user's locks.

**Solidity** (`Staking.sol:339-350`): `refreshLock(address user)` —
permissionless, walks `_deposits[user]` and re-stamps `lockedUntil`.

Verified port preserves the permissionless keeper semantics per
`SOLIDITY_PORT_GUIDE.md` Staking section point (4).

---

### ST-13 (Minor, Drift) — `unstake` does not refresh locks first

**Rust** (`contract.rs:650-657`): refreshes locks on all deposits BEFORE
processing `unstake`.

**Solidity:** does not refresh.

**Impact:** A user with `perpetualLockDays > 0` whose `lockedUntil` has
expired and was never refreshed could enter unbonding even though they're
perpetually locked. Pre-refresh in Rust prevents this. Port lock-check is
`d.locked.isLocked && d.locked.perpetualLockDays > 0` (line 216) — which
catches the perpetual case unconditionally, so the bug is masked. Still, the
behavioral semantics diverge for time-bounded locks at the boundary.

**Recommendation:** Call `refreshLock` semantics (the loop body) inline at
the top of `unstake`.

---

### ST-14 / ST-15 (Minor, Drift) — Vesting bookkeeping diverges

**Rust** (`contract.rs:1657-1668`): inside `deposit_fee`, queries
`vesting_contract` for `get_total_vesting`, writes
`totals.vesting_contract = vesting_total`, then transforms via the multiplier
for the rate calculation only.

**Solidity:** `stakingTotals.vestingContract` is a public storage var but
never written anywhere (no `setVestingTotal`, no on-chain query of the
vesting contract). It defaults to 0.

**Impact:** Vesting-contract holders effectively get NO share of fee revenue
in the port (their weight in `weighted` is zero). If the vesting contract was
intended to receive a multiplied share, the port silently drops it.

**Recommendation:** Either query the vesting contract inside `depositFee`
(port `IVesting.totalAllocated`) or accept a per-call `vestingTotal`
parameter from the trusted caller (RevenueDistributor). The latter avoids a
cross-contract query.

---

### ST-18 (Minor, Drift) — `MIN_STAKE` unit mismatch

**Rust:** `1_000_000` is 1 MBRN on Osmosis (6 decimals).

**Solidity:** `1_000_000` is `0.000000000001 MBRN` on an 18-decimal ERC20.
The intent ("must stake at least 1 MBRN") is broken.

**Recommendation:** Change to `1e18` (or use a constant scaled by
`mbrn.decimals()` if mixed-decimal).

---

## Conservation / invariant checks

**Per-MBRN rate trick:** Verified by induction. For a single user with one
deposit of amount `a` and a sequence of fees `(f_1, f_2, ...)` where
`f_k.perUnit = f_k.amount / W_k` (weighted total at fee time):

```
Σ_k a * f_k.perUnit  =  a * (accFeePerUnit_final - accFeePerUnit_initial)
```

Port's rate-index claim formula matches this identity — for deposits whose
`lastIdx` was correctly snapshotted on entry. ST-1 breaks the
`accFeePerUnit_initial = accFeePerUnit_at_stake` post-condition; the port
treats it as 0.

**Total invariant** (port):
```
stakingTotals.stakers
  == Σ over users u: Σ over i in _deposits[u]: _deposits[u][i].amount
    where deposit not yet withdrawn-via-withdrawMatured
```

Verified: stake adds; restake/unstake leave alone; withdrawMatured subtracts.
Bug02 fix preserved.

---

## Recommendations summary

| Action | Priority |
|---|---|
| Snapshot `lastIdx[user][i][denom]` on stake to avoid new-staker overpay | Major (ST-1) |
| Walk and mark deposits FIFO in `unstake` instead of all-deposits | Major (ST-4) |
| Wire governance contract address and query it inside `unstake`; drop caller-supplied boolean | Major (ST-9) |
| Port `lock_stake` deposit-splitting pattern with `amount` parameter | Major (ST-10) |
| Document or implement MBRN emissions / delegations explicitly | Major (ST-6, ST-7) |
| Refresh locks at top of `unstake` | Minor (ST-13) |
| Fix `MIN_STAKE` unit for 18-decimal MBRN | Minor (ST-18) |
| Query or accept vesting-contract total when computing weighted total in `depositFee` | Minor (ST-14, ST-15) |
| Add `claimAllRewards(address[] denoms)` convenience | Minor (ST-5) |
