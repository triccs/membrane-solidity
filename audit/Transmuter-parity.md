# Transmuter — Rust ↔ Solidity logic parity

**Auditor:** Claude Opus 4.7 (1M context)
**Date:** 2026-05-10
**Rust source:** `/Users/EBmic/membrane-core/contracts/transmuter/src/contract.rs` (1966 LOC) + `state.rs` (193 LOC)
**Solidity port:** `/Users/EBmic/membrane-solidity/contracts/Transmuter.sol` (1112 LOC)
**Spec floors:** `/Users/EBmic/membrane-core/specs/quint/organs/transmuter.qnt`, `/Users/EBmic/membrane-solidity/specs/BAD_DEBT_WATERFALL.md`
**Methodology:** Per-action walk of Rust `execute_*` against Solidity entrypoints; per-state-variable walk of Rust `state.rs` against Solidity storage; cross-checked with Quint to distinguish "Rust predates spec" vs "port-only bug".

---

## Summary

The Solidity port is NOT a 1:1 port of the Rust source. The two diverge at the design level because:

1. **The Rust contract predates the Quint spec.** Rust has no `switching_intents`, no `transmuter_manager`, no `pending_fee_change`, no senior-haircut snapshot ledger, no `epochId`. The Rust `ExitVault` is gated only on `info.sender` auth + `acquisition` branch — nothing else.
2. **The Solidity port implements the Quint spec, not the Rust contract.** The Quint spec is the canonical contract (per `SOLIDITY_PORT_GUIDE.md`), so this is the correct choice. But it means most of the port's surface area has NO Rust counterpart to validate against.
3. **The Solidity port also implements the new BAD_DEBT_WATERFALL.md §5 senior-haircut ledger** which is a Solidity-port-only feature (not in Rust, not in the Quint trans muter.qnt, but added by spec amendment 2026-05-07).
4. **Conversely, the Solidity port OMITS the Rust contract's core swap behaviour.** Rust's `execute_transmute` (the CDT↔paired-asset swap), `execute_add_revenue`, `execute_distribute_swap_fees`, `execute_repay_user_debt`, `execute_transfer_deposit_ownership`, `execute_set_affiliate`, `execute_add_to_rate_history`, `execute_update_volume_window` — none of these exist in the Solidity contract. The port replaces them with bad-debt absorption + manager/intent flow.

So the audit splits divergences into three buckets:

- **Intentional (haircut ledger, FIFO refill, new-entrant exclusion)** — these are port-only by design per BAD_DEBT_WATERFALL.md §5; the Rust source has nothing equivalent.
- **Quint-spec-driven (intents, manager fees, requestTrancheUpdate)** — the port implements Quint actions absent from Rust; comparison is against Quint, not Rust.
- **Unintentional (missing core swap functionality, missing volume/rate-history/affiliate/revenue logic, intent-not-enforced-on-exit, off-by-one event payloads)** — port drops or breaks Rust behavior without spec justification.

The most consequential unintentional divergences (Critical or Major):

| ID | Severity | Title |
|---|---|---|
| P-1 | **Critical** | `execute_transmute` (the actual swap!) is not ported at all — the contract cannot perform its primary function |
| P-2 | **Critical** | Switching-intent gate not enforced on `exitVault` (the canonical Quint `tranche_entry_covered` predicate is referenced but never called) |
| P-3 | **Major** | `execute_repay_user_debt` not ported — CDP-driven debt repayment via Transmuter funds is dead |
| P-4 | **Major** | `execute_add_revenue` not ported — there is no way to push asset revenue into a tranche (the "rate goes up over time" mechanic) |
| P-5 | **Major** | `execute_distribute_swap_fees` not ported — swap-fee distribution to tranche holders absent |
| P-6 | **Major** | `execute_transfer_deposit_ownership` not ported — acquisition cannot reassign its deposits |
| P-7 | **Major** | `setAffiliate` external API is gone; `enterVault` emits `AffiliatePaid(addr, 0)` literally zero — affiliate accounting fully broken |
| P-8 | **Major** | Rust `execute_assign_bad_debt` (CDP-callable, no `_info` auth!) is preserved in `assignBadDebt` but Rust is missing access control too — both ports allow ANYONE to call assign_bad_debt up to `max_assignable`. This is a Rust-side bug propagated forward. |
| P-9 | **Major** | Rate-history (`RATE_HISTORY`, `execute_add_to_rate_history`) not ported — no on-chain conversion-rate snapshot ledger for off-chain consumers |
| P-10 | **Major** | Volume-window ledger (`VOLUME_WINDOW`, `VOLUME_HISTORY`, `apply_volume_update`) not ported — TWAP/MEV consumers downstream have no source |
| P-11 | **Major** | Junior absorb in `assignBadDebt` matches Rust order (junior-first then senior) — confirmed parity, but the Solidity port adds an extra senior-haircut-epoch branch absent from Rust (per BAD_DEBT_WATERFALL §5; intentional). |
| P-12 | **Major** | Rust's `execute_exit_vault` includes a `RateAssurance` self-callback only when `remaining_total > 0 OR remaining_acq > 0`. Solidity ALWAYS calls `_assertRateNonDecreasing` per touched tranche even when both are zero — minor surface-area divergence but a different semantics (Rust skips when tranche is fully drained; Solidity always runs but the function itself skips zero-supply). Parity-equivalent in practice; flag for invariant testing. |
| P-13 | **Minor** | Rust uses `info.sender` checks; Solidity uses `msg.sender`. Same primitive. No divergence. |
| P-14 | **Minor** | Rust manages the affiliate cap via `AFFILIATE_LIMIT = 10` in `state.rs`; Solidity port has no such cap (because no affiliates). |
| P-15 | **Minor** | Block-time use: Rust `env.block.time.seconds()` → Solidity `block.timestamp`. Both consistent. No divergence. |
| P-16 | **Minor** | The "three-map manager state" called out in the audit prompt — Rust has NO manager state. Quint has `transmuter_manager`, `transmuter_manager_fee`, `managed_users`, `pending_fee_change`. Solidity ports them as `transmuterManager`, `transmuterManagerFee`, `managedUsers` + `managedUserCount` + `pendingFeeChange`. Quint count is implicit (Set size); Solidity counter is correct. |
| P-17 | **Minor** | Solidity has both `assignBadDebt` AND split `absorbFromJunior` / `absorbFromSenior`. Rust has only `execute_assign_bad_debt` as the combined router. The split is needed for BAD_DEBT_WATERFALL.md §1-4 cascade. Intentional. |

The previously-identified findings from `Transmuter-findings.md` (T-1 through T-13) remain in scope; the parity audit cross-references them where they map onto a Rust-vs-Solidity divergence.

---

## Divergences

### P-1 (Critical) — `execute_transmute` (CDT↔paired-asset swap) is not ported

**Rust location:** `contract.rs:937-1094` (158 LOC).

**Rust behavior.** This is the contract's namesake function. It segregates incoming funds (either CDT or paired_asset), applies the configurable `usage_fee` to non-allowlisted callers (revert if fee=1.0 and not allowlisted; revert if fee=0), checks `ensure_contract_balance` on the output side, swaps 1:1, tracks `DEPLOYED_PAIRED_ASSET` for allowlisted deployment venues, appends a `TransmuteSnapshot` to `TRANSMUTE_HISTORY` (capped), updates the `VOLUME_WINDOW`, and routes the fee to either:
- `revenue_distributor_addr` (when `send_swap_fee == true`) via a `SetPromises` cross-organ message, with `revenue_distributor_fee_percentage` of the fee + the rest staying as pending, OR
- the tranche pool via `UNDISTRIBUTED_FEES += fee` (when `send_swap_fee == false`).

The CDT→paired_asset direction is restricted to `CDP` only or the contract itself.

**Solidity port.** No `transmute` function exists. No swap. No fee accounting. No volume tracking. No paired-asset balance tracking. No CDP→Transmuter swap path. The deposit_pair (`paired_asset_denom`) is declared in the config struct but never read.

**Impact.** The Transmuter cannot perform its primary function. CDP cannot redeem bad CDT for paired_asset via the transmuter. Allowlisted callers cannot transmute. The `revenue_distributor_addr` is wired but never receives the per-swap fee allocation.

**Recommendation.** Port `execute_transmute` end-to-end. Port the volume window / TRANSMUTE_HISTORY ledger. Port `DEPLOYED_PAIRED_ASSET` tracking. Port the fee distribution branch. Without this, the contract is fundamentally incomplete.

---

### P-2 (Critical) — Switching-intent gate not enforced on `exitVault`

**Rust location:** `contract.rs:512-703` (`execute_exit_vault`). The Rust function has no concept of switching intents. Its only gates are (a) `info.sender == env.contract.address` when `user.is_some()`, (b) `is_acquisition` branch, (c) per-tranche `USER_TRANCHES` sufficient balance.

**Quint location:** `transmuter.qnt:451-531` (`ExitVault`). The Quint action gates on `is_acquisition or all_entries_covered`, where `all_entries_covered` calls `tranche_entry_covered(switching_intents, user_switching_intents, collateral_onboarding_end, effective_user, denom, junior, vt_amount, block_time)` for EVERY entry. The predicate enforces:

- Junior exit OR senior-during-onboarding → requires a READY intent matching the (denom, vt_amount) tuple.
- Senior post-onboarding → no intent needed.

**Solidity location:** `Transmuter.sol:669-741` (`exitVault`) + helper `_requireExitPermitted:1103-1110`.

```solidity
function _requireExitPermitted(address, bytes32 asset, bool junior, uint256) internal view {
    if (config.collateral_contract == address(0)) return;
    bool inOnboarding = ICollateral(config.collateral_contract).isAssetInOnboarding(asset);
    if (!junior && !inOnboarding) return;
    if (inOnboarding) revert AssetInOnboarding(asset);
    // Junior post-onboarding: contract-level permit; intent-cover is
    // enforced by the executeSwitch + exitVault sequencing.
}
```

The function checks ONLY onboarding (delegating to the Collateral contract). It NEVER reads `switchingIntents` or `userIntentIndex`. The comment claims "intent-cover is enforced by the executeSwitch + exitVault sequencing" — but there is no sequencing enforcement anywhere on-chain. A junior holder can call `exitVault` directly, post-onboarding, without ever opening a switching intent.

**Impact.** The 14d + 2d delay on junior exits — the core mechanism designed to prevent juniors from front-running a bad-debt event — is not enforced. A junior who sees a liquidation cascade beginning can immediately exit, leaving senior holders to absorb 100% of the residual.

**This is the unenforced advisory-flow pattern documented as debug-find #15 in `evm-defi-audit/SKILL.md`** ("Advisory intent flow — request stored, never read"). The audit confirms it is a port-only bug, not a Rust convention. The Rust source predates the intent design; the Quint spec adds it; the Solidity port implements the request/execute/cancel surface but skips the read on the exit path.

**Recommendation.** Port the Quint `tranche_entry_covered` predicate into a Solidity helper. Call it from `exitVault` for each entry. Mark consumed intents (e.g., `executedIntents[user][kind][asset][vtAmount]`) in `executeSwitch`, and consume them in `exitVault`. Alternative: collapse the flow into a single `switchVault(id)` entrypoint and forbid direct junior exits.

This is also documented as **T-4 in `Transmuter-findings.md`**; the parity audit confirms it.

---

### P-3 (Major) — `execute_repay_user_debt` not ported

**Rust location:** `contract.rs:1148-1222`. CDP-or-position-owner-only call. The function recursively invokes `execute_exit_vault` to harvest the user's retrievable CDT, then sends a `CDP.Repay` message with that CDT, and refunds any excess to the position owner. Cross-organ debt repayment from tranche balances.

**Solidity port.** No equivalent. The interface defines no `repayUserDebt`. CDP cannot route user-tranche CDT to debt repayment.

**Impact.** Position owners (and CDP) cannot use tranche funds to pay down debt directly via the Transmuter. They must `exitVault` to a recipient, then re-call CDP `repay` themselves — adds a transaction and an external send round-trip.

**Recommendation.** Port the function. Auth: `msg.sender == positionOwner || msg.sender == cdp_contract`. Inside, call `exitVault` with `effectiveUser = positionOwner, recipient = address(this)`, harvest the CDT, then `cdpContract.repay(...)` with it.

---

### P-4 (Major) — `execute_add_revenue` not ported

**Rust location:** `contract.rs:724-767`. Anyone (with funds) can deposit CDT or paired_asset to bump a tranche's `total_staked` by the deposited amount. This is the rate-rise mechanism for tranche holders — yield accrues by adding stake while keeping `vault_token_supply` constant.

**Solidity port.** No equivalent.

**Impact.** Tranche conversion rates can never increase from external revenue. The only way to increase `total_staked` in the Solidity port is via `enterVault` (which also mints shares 1:1, so the rate is preserved, not increased). Tranche holders earn nothing.

**Recommendation.** Port `addRevenue(asset, junior, amount)` with `safeTransferFrom(msg.sender, address(this), amount)` and `trancheStates[asset][junior].total_staked += amount; totalTrancheStaked += amount;`. Gate via the funding source (RevenueDistributor or governance) as appropriate.

---

### P-5 (Major) — `execute_distribute_swap_fees` not ported

**Rust location:** `contract.rs:771-823`. When `send_swap_fee == false`, swap fees accumulate in `UNDISTRIBUTED_FEES`. This function distributes the accumulator proportionally across all tranches via `multiply_ratio(tranche.total_staked, total_tranche_staked)`, with the last tranche receiving the remainder to avoid rounding loss.

**Solidity port.** No equivalent.

**Impact.** Even if the missing `transmute` and `addRevenue` were ported, there's no way to distribute accumulated swap fees. Tranche holders still earn nothing.

**Recommendation.** Port the function once `transmute` and fee accumulation exist. Use the same proportional+last-remainder algorithm.

---

### P-6 (Major) — `execute_transfer_deposit_ownership` not ported

**Rust location:** `contract.rs:1226-1293`. Acquisition-contract-only. Decrements `ACQUISITION_DEPOSIT_TOTAL` and converts the amount to (CDT, paired_asset) per the current balance ratios, sending them to the new owner.

**Quint location:** `transmuter.qnt:711-741`. Concrete spec.

**Solidity port.** No equivalent. Acquisition deposits cannot be reassigned without unwinding them entirely.

**Impact.** The Acquisition→Transmuter→Disco handoff pattern documented in `SOLIDITY_PORT_GUIDE.md` "Acquisition" section ("`SendAcquisitionRewardsToDisco` calls Disco's `submitDeposit(..., MANAGER=user)`") cannot be implemented end-to-end without this entrypoint.

**Recommendation.** Port the function. Note: Rust's implementation has a known oddity (it sends the CDT to `new_owner` immediately rather than crediting them to a tranche), which the Solidity port could preserve OR could fix.

---

### P-7 (Major) — `setAffiliate` external API gone; `enterVault` emits `AffiliatePaid(addr, 0)`

**Rust location:** `contract.rs:1297-1373`. External `set_affiliate` with auth (`msg.sender == affiliate_address` for updates), capped at `AFFILIATE_LIMIT = 10` per user. Internal `add_affiliate_from_deposit` called from `enterVault` with the `affiliate_fee` from config.

**Solidity port.** `enterVault` accepts an `bytes32 affiliate` parameter (line 594) but the only use is `if (affiliate != bytes32(0)) emit AffiliatePaid(address(uint160(uint256(affiliate))), 0);` (line 655) — emitting a literal zero amount. No affiliate state is recorded. No external `setAffiliate`. No `AFFILIATES` map.

**Impact.** Affiliate fee accounting is fully broken. Affiliates registered off-chain receive no on-chain receipts. The `affiliate_fee` config field is dead.

**Recommendation.** Port `AFFILIATES` map (capped at 10/user). Port `setAffiliate`. In `enterVault`, call internal `_addAffiliateFromDeposit` and emit `AffiliatePaid` with the ACTUAL paid amount (computed from `affiliate_fee * funds`).

---

### P-8 (Major) — `assignBadDebt` missing access control (in BOTH Rust and Solidity port)

**Rust location:** `contract.rs:827-894`.

```rust
fn execute_assign_bad_debt(
    deps: DepsMut,
    _env: Env,
    _info: MessageInfo,   // <-- info is unused!
    collateral_denom: String,
    amount: Uint128,
) -> Result<Response, ContractError> {
    let config = CONFIG.load(deps.storage)?;
    // ... no auth check anywhere ...
```

The Rust function discards `info` and performs no caller authentication. Anyone can call `execute_assign_bad_debt(asset, amount)` up to `max_assignable = junior.total_staked + senior.total_staked`, draining both tranches into a CDT send to `cdp.fulfill_bad_debt`. The Quint spec adds `sender == config.cdp_contract` as a precondition (`transmuter.qnt:601`), but Rust doesn't enforce it.

**Solidity location:** `Transmuter.sol:396-434`.

```solidity
function assignBadDebt(bytes32 asset, uint256 amount) external onlyCdp {
```

The Solidity port adds `onlyCdp` modifier — restoring the Quint-required access gate. **The port is MORE correct than Rust here.** This is a positive divergence; the Solidity port fixes the Rust auth bug.

**Recommendation.** No change needed in Solidity. Flag for the Rust source to backport `info.sender == config.cdp_contract` check. Note in the parity log that this is a "Solidity port fix" of a Rust-side vulnerability.

---

### P-9 (Major) — Rate-history ledger not ported

**Rust location:** `state.rs:48-49` defines `RATE_HISTORY` (capped vec) and `LAST_RATE_UPDATE` (Timestamp). `contract.rs:1109-1144` `execute_add_to_rate_history` (once-per-day rate-limited) appends a daily conversion-rate snapshot — `total_deposit_value / total_tranche_staked` scaled to 1e12. The history serves off-chain consumers and downstream Foundry invariants.

**Solidity port.** No `rateHistory` map. No `lastRateUpdate`. No `addToRateHistory` function.

**Impact.** Off-chain consumers (UIs, analytics, governance dashboards) have no on-chain source for historical conversion rates. Downstream invariants that rely on `RATE_HISTORY` for monotone-rate assertions cannot fire.

**Recommendation.** Port both state + function. Use `mapping(uint256 => RateEntry) public rateHistory;` with `nextRateEntryId` as the index. Apply the 1-per-day rate limit as `require(block.timestamp >= lastRateUpdate + 1 days)`.

---

### P-10 (Major) — Volume-window ledger not ported

**Rust location:** `state.rs:32-35` defines `CUMULATIVE_VOLUME`, `TRANSMUTE_HISTORY`, `VOLUME_HISTORY`, `VOLUME_WINDOW`. `contract.rs:1098-1105` `execute_update_volume_window` rolls the current window onto history and starts a new one. `apply_volume_update` (state.rs:78-102) increments per-direction (cdt_swapped/received, paired_swapped/received) on every swap.

**Solidity port.** None of these exist.

**Impact.** No TWAP source for paired_asset price. No swap-flow analytics. The `DEPLOYED_PAIRED_ASSET` accumulator is also missing, which is downstream of volume tracking.

**Recommendation.** Port if a TWAP consumer is part of the deployment plan, OR delete the unused `paired_asset_denom` config field and document the omission as intentional.

---

### P-11 — `assignBadDebt` waterfall: junior-first then senior

**Rust location:** `contract.rs:852-873`.

```rust
// Junior
if !remaining.is_zero() {
    let junior_loss = std::cmp::min(remaining, junior.total_staked);
    junior.total_staked = junior.total_staked.checked_sub(junior_loss)?;
    ...
    remaining = remaining.checked_sub(junior_loss)?;
}
// Senior
if !remaining.is_zero() {
    let senior_loss = std::cmp::min(remaining, senior.total_staked);
    senior.total_staked = senior.total_staked.checked_sub(senior_loss)?;
}
```

**Solidity location:** `Transmuter.sol:396-434` (`assignBadDebt`).

```solidity
uint256 jLoss = amount > j.total_staked ? j.total_staked : amount;
uint256 jResidual = amount - jLoss;
uint256 sLoss = jResidual > s.total_staked ? s.total_staked : jResidual;
```

Same order, same `min` semantics, same per-tranche `total_staked` decrement. **Parity confirmed.** Then Solidity adds the senior-haircut-epoch bump for any `finalResidual > 0` (lines 418-429), which is the new BAD_DEBT_WATERFALL §5 mechanic — intentional divergence.

**Recommendation.** No change.

---

### P-12 — Rate assurance call surface

**Rust location:** `contract.rs:476-484` (enter), `contract.rs:629-637` (exit). The self-call to `execute_rate_assurance` is conditioned on `!remaining_total.is_zero() || !remaining_acq.is_zero()` (i.e., skipped when both are zero, which would mean fully drained).

**Solidity location:** `Transmuter.sol:739` (exit), `Transmuter.sol:657-659` (enter). Always loops over `trancheAssets` and calls `_assertRateNonDecreasing`. Inside the assertion:

```solidity
if (ts.vault_token_supply == 0) {
    delete trancheRateAssurance[asset][junior];
    return;
}
if (ra.pre_vault_token_supply == 0) {
    delete trancheRateAssurance[asset][junior];
    return;
}
```

The post-check skips trivially when supply is zero, matching Rust's behavior. **Functionally equivalent.** Solidity is slightly more verbose but no semantic divergence.

**Recommendation.** No change.

---

### P-13 — Manager state shape

**Rust state.rs:** No manager state at all (Rust predates the design).

**Quint state:** `transmuter_manager: Addr -> Addr`, `transmuter_manager_fee: Addr -> Decimal`, `managed_users: Addr -> Set[Addr]`, `pending_fee_change: Addr -> FeeChangeRequest`. Four maps, with the implicit invariant `inv_managed_users_consistency`.

**Solidity port:** `transmuterManager`, `transmuterManagerFee`, `managedUsers (manager → user → bool)`, `managedUserCount (manager → count)`, `pendingFeeChange`. Five maps. The split `managedUsers` + `managedUserCount` is the correct EVM port of Quint's `Set[Addr]` since EVM has no iterable sets — counting is necessary for the `managedUserCount[mgr] == 0` empty check in `clearTransmuterManagerFee`. **Faithful Quint port.**

**Recommendation.** No change. Cross-reference: the `inv_managed_users_consistency` invariant should be lifted into a Foundry handler test that asserts `count == sum(managedUsers[mgr][*] ? 1 : 0)` after every mutation.

---

### P-14 — Manager-fee change window

**Rust:** Not in Rust source.

**Quint:** `transmuter.qnt:806-871` — branches: decrease → instant apply + emit `Ev_ManagerFeeChanged(instant=true)`; increase → `pending_fee_change` row with `unlock = now + switching_period`, `expire = unlock + switching_execution_window`, emit `Ev_ManagerFeeRequestCreated`.

**Solidity:** `requestManagerFeeChange` (Transmuter.sol:835-860).

```solidity
if (newFee <= currentFee) {
    transmuterManagerFee[msg.sender] = newFee;
    emit ManagerFeeChanged(msg.sender, currentFee, newFee, true);
    return;
}
if (pendingFeeChange[msg.sender].active) revert PendingFeeChangeAlreadyActive();
uint64 nowTs = uint64(block.timestamp);
uint64 unlock = nowTs + config.switching_period;
uint64 expire = unlock + config.switching_execution_window;
pendingFeeChange[msg.sender] = FeeChangeRequest({
    manager: msg.sender,
    new_fee: newFee,
    created_at: nowTs,
    unlock_time: unlock,
    expire_time: expire,
    active: true
});
```

**Parity confirmed.** `block.timestamp` correctly used. Decrease=instant, increase=pending. Same window math.

Note: the Solidity port adds a `!pendingFeeChange[msg.sender].active` precondition that the Quint spec does not have explicitly — Quint allows overwriting a pending request. This is a minor port-time tightening (prevents griefing); flag for spec acknowledgement.

**Recommendation.** Update Quint spec to either (a) add the `not pending_fee_change.contains(sender)` precondition, or (b) remove the precondition from Solidity. The current divergence is a permission-narrowing in the port that doesn't affect safety.

---

### P-15 — `assignBadDebt` event payload

**Rust attrs:** `attr("action", "assign_bad_debt")`, `attr("collateral_denom", ...)`, `attr("amount", ...)`, `attr("total_loss", ...)`. Four attributes.

**Solidity event:** `event AssignedBadDebt(bytes32 indexed asset, uint256 jSlash, uint256 sSlash, uint256 residual);` Four fields, but the field SET differs.

| Rust attribute | Solidity field |
|---|---|
| `collateral_denom` | `asset` (renamed; same) |
| `amount` | (not in event; called via params) |
| `total_loss` | `jSlash + sSlash` (split into two indices) |
| (not in Rust) | `residual` (new; from BAD_DEBT_WATERFALL §5) |

**Parity divergence: minor.** Solidity preserves the (jSlash, sSlash) split as separate event fields, which is MORE informative than Rust's combined `total_loss`. The `residual` field is a new-mechanic addition. Off-chain consumers must be updated.

**Recommendation.** Document the event-payload divergence in the per-organ port note. Affiliate consumers / indexers must read `jSlash + sSlash` for the Rust-compat `total_loss`.

---

### P-16 — `enterVault` event payload

**Rust attrs:** `attr("action", "enter_vault")`, `attr("deposit_amount", ...)`, `attr("recipient", ...)`.

**Solidity event:** `event EnteredVault(address indexed sender, address indexed recipient, uint256 fundsCdt, uint256 fundsPaired, bytes32 affiliate);`

The Solidity event splits the deposit into `(fundsCdt, fundsPaired)` — more granular than Rust's combined `deposit_amount`. Adds an indexed `affiliate` field that has no Rust counterpart.

**Recommendation.** This is a richer event; OK. Document. Affiliate field is currently load-bearing zero (see P-7).

---

### P-17 — Snapshot-ledger and FIFO refill (intentional port-only)

**Rust:** No equivalent. Rust's `AssignBadDebt` simply slashes junior then senior and lets the residual be unhandled (the function reverts if `amount > max_assignable`).

**Solidity port:** `absorbFromSenior` opens a new haircut epoch with `epochId[asset] = newEpoch`, snapshots `snapshotShares[newEpoch][asset] = vault_token_supply`, records `outstandingClaim[newEpoch][asset] = residual`, advances FIFO via `oldestOpenEpoch[asset]`. `refillSeniorClaim` drains FIFO. `claimRefill` loops over all epochs. `_materializeSeniorSnapshots` lazily takes the per-user share snapshot. `seniorJoinedAtEpoch[asset][user] = currentEpoch + 1` excludes new entrants.

This is BAD_DEBT_WATERFALL.md §5 ported verbatim. **Intentional divergence.** No Rust comparison applicable.

**Sub-finding (carried over from `Transmuter-findings.md` T-2/T-3):** The `claimRefill` loop and `_materializeSeniorSnapshots` loop are unbounded (`for e = 1; e <= latest`), gas-DoS at scale. The Rust source has nothing analogous, so there's no "more efficient design in Rust" to port; the fix must be invented (cursor pattern). This is debug-find #3 in `evm-defi-audit/SKILL.md`.

**Recommendation.** Add a per-user cursor `lastClaimedEpoch[user][asset]` and `lastMaterializedEpoch[user][asset]`. Loop from `cursor + 1` to `latest` instead of `1` to `latest`. This is a known port-time fix; spec-level mention belongs in BAD_DEBT_WATERFALL.md §5 (gas notes).

---

### P-18 — `transmuter_manager` vs Rust admin

**Rust admin model:** `ensure_owner(config, sender)` (contract.rs:1675-1680) — single-owner gated `execute_update_config`. No per-user manager concept.

**Solidity admin model:** `MembraneAccessControl` (two-role split + timelock), per-user `transmuterManager` (manager subsystem), plus `updateOperationalConfig` and timelocked `_applyConfigChange`.

**Divergence:** Solidity has THREE distinct admin axes (owner, governance, per-user manager), Rust has one (owner). Quint defines the two-role split and the manager subsystem; Solidity follows Quint.

**Recommendation.** No change. Document that Rust is single-axis and the port adds two new axes per Quint.

---

### P-19 — `enterVault` Rust deposit-alignment check absent in Solidity

**Rust location:** `contract.rs:387-392` (`ensure_deposit_alignment`) — when the contract has pre-existing tranche stake OR acquisition balance, Rust requires the new deposit's `(deposit_a / (deposit_a + deposit_b))` ratio to be within `composition_leeway` of `cdt_target_ratio`, OR move composition closer to target.

**Solidity location:** `enterVault` (Transmuter.sol:587-660). No `ensure_deposit_alignment`. No composition check. No `cdt_target_ratio` read.

**Impact.** Depositors can arbitrarily skew the contract's CDT/paired_asset composition. Combined with the missing `transmute` function (P-1), this is currently moot, but as soon as `transmute` is ported the absence becomes load-bearing — attackers can deposit only paired_asset, exhausting the CDT side of the swap pool.

**Recommendation.** Port `ensureDepositAlignment` once `transmute` exists. Tie it to a real `cdt_target_ratio` config field (currently declared but unused).

---

### P-20 — Rust `validate_collateral_denoms` calls Collateral organ; Solidity has no equivalent

**Rust location:** `contract.rs:1652-1673` — `enterVault` validates that every (denom, junior) tuple's denom is in `basket.collateral_types` via a cross-organ query to `config.collateral_contract`.

**Solidity location:** `enterVault` has NO denom validation. Any caller can supply an arbitrary `bytes32` asset and the contract will silently accept it, creating ghost tranches indexed by junk asset IDs.

**Impact.** Storage pollution. Tranches indexed by `bytes32("attacker's-fake-asset")` would be created. While they cannot be slashed by `assignBadDebt` (CDP-only auth), they accumulate `vault_token_supply` and `total_staked` indefinitely. Combined with absent `addRevenue` (P-4) and missing transmute (P-1), the immediate impact is bounded — but it's a design hole.

**Recommendation.** Add `ICollateral(config.collateral_contract).isValidCollateral(asset)` (or equivalent) at the top of `enterVault` and `requestTrancheUpdate`.

---

## Positive observations (port-as-fix)

1. **`assignBadDebt` access control.** Rust drops `info`; Solidity adds `onlyCdp`. The Solidity port closes a Rust-side vulnerability. Recommend backporting to Rust.
2. **Two-role admin split.** Solidity introduces `owner` + `governance` from `MembraneAccessControl`; Rust has only `owner`. This is the Amendment 4 change applied at the port; correct.
3. **Timelocked Cat-A config fields.** Solidity routes `transmuter.cdp`, `transmuter.acquisition`, `transmuter.collateral`, `transmuter.revdist`, `transmuter.cdtdenom`, `transmuter.paired` through `_applyConfigChange` with timelock. Rust mutates these via `update_config` unconditionally. The port hardens.
4. **FIFO senior-haircut refill ledger.** New, by spec. Cleanly separates the haircut residual into per-epoch outstanding claims, snapshot per-user senior shares, and tracks per-user paid bookkeeping. The intentional port-only feature is well-structured (modulo the unbounded loops in P-17).
5. **Manager-binding guard in `exitVault`.** Solidity adds `if (mgr != address(0) && mgr == msg.sender && effectiveUser != msg.sender) revert NotIntentOwner();` (line 688). Quint also has this (`transmuter.qnt:486-489`). Faithful port.
6. **Net-zero check in `requestTrancheUpdate`** (line 796): `if (added != removed) revert NetZeroViolation(...);` matches Quint `added_vt == removed_vt`. Port preserves the protocol-essential invariant.

---

## Open questions

1. **Is the omission of `transmute` intentional?** If the Solidity port intentionally relocates the swap to a different contract (e.g., a future `TransmuterSwap` organ), this needs to be documented in `SPEC_MAP.md` and `BAD_DEBT_WATERFALL.md`. If not, P-1 is a Critical port-completion gap.
2. **Is the affiliate flow intentionally dropped?** If yes, remove the `affiliate` parameter from `enterVault` and the `AffiliatePaid` event. If no, port `SetAffiliate` and accumulate per-user affiliate state.
3. **Is the senior-haircut-on-`assignBadDebt` divergence (Solidity opens an epoch; Rust does not) consistent with BAD_DEBT_WATERFALL.md §5?** The spec says the senior-haircut residual flows from `absorbFromSenior` only — but the Solidity `assignBadDebt` (legacy combined router) ALSO opens an epoch when its residual > 0. This duplicates the haircut-open path. Either route `assignBadDebt` through `absorbFromJunior` + `absorbFromSenior` to consolidate the path, OR document that both routes preserve invariants.
4. **Should `clearTransmuterManagerFee` be gated?** Both Rust and Quint don't gate it — anyone can call it for a manager with no users. The Solidity port preserves this. Minor griefing risk. Spec acknowledgement OK; explicit comment desirable.

---

## File references

- Rust source: `/Users/EBmic/membrane-core/contracts/transmuter/src/contract.rs`, `/Users/EBmic/membrane-core/contracts/transmuter/src/state.rs`, `/Users/EBmic/membrane-core/contracts/transmuter/src/error.rs`
- Solidity port: `/Users/EBmic/membrane-solidity/contracts/Transmuter.sol`
- Quint spec: `/Users/EBmic/membrane-core/specs/quint/organs/transmuter.qnt`
- Bad-debt spec: `/Users/EBmic/membrane-solidity/specs/BAD_DEBT_WATERFALL.md`
- Prior findings: `/Users/EBmic/membrane-solidity/audit/Transmuter-findings.md`
- Audit skill (debug-finds): `/Users/EBmic/membrane-solidity/.claude/skills/evm-defi-audit/SKILL.md` §15
