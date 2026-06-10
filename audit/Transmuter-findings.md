# Transmuter.sol — Security Audit

**Auditor:** Claude Opus 4.7 (1M context)
**Date:** 2026-05-10
**Target:** `/Users/EBmic/membrane-solidity/contracts/Transmuter.sol` (1112 lines)
**Methodology:** `evm-defi-audit` skill — Step-2 scans A–H + Solodit 109-check matrix.

---

## Executive summary

Transmuter is the per-asset junior/senior tranche vault, the manager subsystem (14d+2d
fee-change flow), the switching-intent system, and the senior-haircut snapshot ledger
that backs BAD_DEBT_WATERFALL.md §5. The contract is dense (1112 LOC), uses lazy
snapshots to keep the bad-debt accounting bounded in storage, and gates senior
absorbs/junior absorbs/refill via `onlyCdp`/`onlyRevenueDistributor`.

The contract has two **Critical** issues — a confirmed gas-DoS in the per-user claim
loop (already on file), and a brand-new **`requestTrancheUpdate` exploit**
that mutates per-tranche `vault_token_supply` with no link to any user's balance,
enabling a manager to manipulate conversion rates for free. Two **Major** issues
involve the switching-intent system being purely advisory (intent never enforced on
exit) and `_materializeSeniorSnapshots` reproducing the same unbounded-epoch DoS
during ordinary senior exits. Five **Minor** issues cover front-running on
`seniorJoinedAtEpoch`, missing `ReentrancyGuard`, the `enterVault` permissionless
recipient credit (forced senior-join-epoch lock), and rate-assurance vacuity in
absorb paths.

### Findings summary

| # | Severity | Title |
|---|---|---|
| T-1 | **Critical** | `requestTrancheUpdate` mutates per-tranche `vault_token_supply` without touching `userTranches` — manager can manipulate conversion rate |
| T-2 | **Critical** | `claimRefill` unbounded epoch loop — gas-DoS as `epochId[asset]` grows (previously identified) |
| T-3 | **Major** | `_materializeSeniorSnapshots` reproduces the same unbounded-epoch loop during every senior exit / requestTrancheUpdate |
| T-4 | **Major** | Switching-intent system is purely advisory — `exitVault` never validates an intent has been executed |
| T-5 | **Major** | `refillSeniorClaim` violates CEI — `safeTransferFrom` happens AFTER all `outstandingClaim` mutations |
| T-6 | **Minor** | `enterVault` permits arbitrary callers to credit shares to a `recipient` and lock their `seniorJoinedAtEpoch` |
| T-7 | **Minor** | No `ReentrancyGuard`; `cdt.safeTransferFrom` / `safeTransfer` calls intermix with state mutation in `enterVault`, `exitVault`, `claimRefill`, `refillSeniorClaim` |
| T-8 | **Minor** | `assignBadDebt` snapshot uses POST-slash `vault_token_supply` for `snapshotShares`; identical to pre-slash since slashes don't touch supply — but the assumption is fragile |
| T-9 | **Minor** | `_assertRateNonDecreasing` snapshot in absorb paths is vacuous (snapshot taken AFTER mutation) — protection is documentation-only |
| T-10 | **Informational** | `seniorJoinedAtEpoch` is set only once per (asset, user); a fully-exited user re-entering retains a stale pre-haircut value (defused by snapshot=0 but smell) |
| T-11 | **Informational** | `executeSwitch` deletes the intent on consumption but `pruneExpiredIntent` can race with `executeSwitch` — both are permissionless and idempotent, low impact |
| T-12 | **Informational** | `clearTransmuterManagerFee` permissionless — accepted per spec but unguarded against grief calls |
| T-13 | **Informational** | `userPrincipalBase` is incremented on every non-acquisition deposit but never decremented on exit — accounting drift |

---

## Detailed findings

### T-1 (Critical) — `requestTrancheUpdate` mutates per-tranche vault_token_supply without touching userTranches

**Location:** `Transmuter.sol:750-806`.

**Issue.** `requestTrancheUpdate` is the manager-driven net-zero share reshuffle for a
user. The function:
1. Validates `added == removed` (sum equality).
2. For each remove entry: subtracts `removeAmounts[i]` from `trancheStates[asset][junior].vault_token_supply`.
3. For each add entry: adds `addAmounts[i]` to `trancheStates[asset][junior].vault_token_supply`.

It NEVER touches `userTranches[user][asset][junior]`. This means:
- The user's individual share balance is unchanged regardless of the reshuffle.
- The per-tranche `vault_token_supply` is mutated by an arbitrary (manager-supplied)
  amount, with the only constraint being the cross-tranche sum equality.

The conversion rate is `total_staked / vault_token_supply`. If a manager calls with
e.g. `removeAssets=[A], removeAmounts=[500], addAssets=[B], addAmounts=[500]`:
- Tranche A goes from `(1000 staked, 1000 supply, rate=1.0)` to `(1000 staked, 500 supply, rate=2.0)`.
- Tranche B goes from `(1000 staked, 1000 supply, rate=1.0)` to `(1000 staked, 1500 supply, rate=0.667)`.

Existing holders of A's shares now have 2× their previous claim on staked CDT.
Holders of B's shares have ~33% less. The `_assertRateNonDecreasing` check at the
tail of the function reverts on tranche B (rate decreased), partially mitigating —
but only if the dilution tranche has existing holders subject to the check. If the
manager picks a dilution tranche where the rate-assurance check is vacuous (e.g.,
tranche with no holders, or one the manager fully controls), the inflation goes
through.

**Concrete exploit:**
1. Manager onboards a new junior tranche (rate 1.0).
2. Manager calls `requestTrancheUpdate` removing supply from the new tranche (which
   has only the manager's own deposit) and adding supply to an established tranche
   where the manager's user has a share.
3. Established tranche's rate falls; new tranche's rate rises (it has only the
   manager's funds, so the manager is harming themselves but the rate-assurance
   check on the new tranche passes — its rate went UP).
4. Manager exits the established tranche at the diluted rate — actually receives
   LESS, not more. Wait — let me re-trace.

Actually re-tracing: ADDING `vault_token_supply` lowers rate (more shares, same
stake). REMOVING `vault_token_supply` raises rate. So an attacker wants the tranches
they hold to have REMOVE (rate up). The dilution side (ADD) must pass rate-assurance,
meaning its rate must not DROP. But adding supply with constant stake DROPS rate.
So the rate-assurance check WILL revert.

**Caveat — bypass via empty dilution side.** When the post-state has
`vault_token_supply == 0`, the rate-assurance check at lines 1056-1059 SKIPS
(`if (ts.vault_token_supply == 0) { delete ...; return; }`). So if the dilution
tranche is COMPLETELY drained to zero by the remove operation:
- removeAssets includes a tranche with non-zero current supply; removeAmounts ≥
  current supply forces the supply to 0 (line 786-789 saturates: `if (ts.vault_token_supply >= removeAmounts[i]) ts.vault_token_supply -= removeAmounts[i]; else ts.vault_token_supply = 0;`).
- Rate-assurance on the drained side skips.
- Inflation tranche gains supply, rate non-decreasing required — fails.

So actually only the REMOVE side can be drained. Let me re-think — the goal is:
RAISE the rate on a tranche the attacker holds. That requires REMOVING supply.
Remove succeeds in raising rate. Rate-assurance on the remove side passes
(rate went UP). The add side has supply increased → rate DOWN → rate-assurance
fails. UNLESS the add side started empty and has 0 staked: pre-rate undefined,
check skips (line 1063: `if (ra.pre_vault_token_supply == 0) return;`).

**Exploit (refined):**
1. Setup: tranche A holds (1000 staked, 1000 supply, rate 1.0). Attacker (managed
   user) holds 100 shares of A. Tranche B is brand-new: (0 staked, 0 supply).
2. Manager calls `requestTrancheUpdate(user, addAssets=[B], addAmounts=[500],
   removeAssets=[A], removeAmounts=[500])`.
3. Pre-rate of B is undefined (`pre_vault_token_supply == 0`) — rate-assurance
   skips. Pre-rate of A is 1.0; post-rate of A is `1000 / 500 = 2.0` — passes
   (non-decreasing).
4. Net-zero check: added=500 == removed=500 — passes.
5. Now A has (1000 staked, 500 supply) — rate 2.0. Attacker still holds 100 shares
   of A. Attacker calls `exitVault(asset=A, vt=100)` → receives
   `100 * 1000 / 500 = 200` CDT. (Previously would have received 100.)

Tranche A is now `(800 staked, 400 supply)` — still rate 2.0. Other A holders
each gain proportionally too, but the attacker pre-loaded their share count via
the manager flow.

**Wait** — for the attacker to be a "managed user", `transmuterManager[user] == msg.sender`. The user must opt-in via `setTransmuterManager(manager)`. So the
manager must be authorized by the user. The exploit is **manager attacks their
own users** — which the manager subsystem is supposed to prevent via the 14d+2d
fee-change window. But `requestTrancheUpdate` has NO timelock.

Even constrained to a manager attacking their own users: a malicious manager
performs the inflation, exits the user's shares at the inflated rate, and the
"stolen" CDT lands in the user's recipient address (or wherever exitVault sends
it). The manager profits only if they can capture the recipient (e.g., they ARE
the user). But the manager-binding guard in `exitVault` (line 687-688) forbids
the manager from being `msg.sender` when `effectiveUser != msg.sender`. So the
manager cannot directly cause the exit.

**But the user themselves can call exitVault** post-inflation and profit. The
manager-user pair becomes a profit pair against OTHER users of tranche A: the
inflation steals from other A holders to enrich the manager's user.

**Realistic attack vector:**
1. Attacker becomes a manager. User-victim signs up under attacker's management
   (via `setTransmuterManager`).
2. Attacker calls `requestTrancheUpdate(victim, ...)` to inflate tranche A's rate.
3. Other A holders' implicit per-share stake is diluted.
4. Attacker (or victim) exits victim's A shares — receives more CDT than fair share.
5. Effective theft from non-victim A holders.

**Severity:** Critical. The manager-only gate is not sufficient — anyone can become
a manager, and managed-user count > 0 is the only requirement (any
user willing to opt-in suffices). The exploit drains other tranche holders.

**Recommendation.** The function name `requestTrancheUpdate` suggests it should
mutate USER shares, not tranche aggregates. Either:
- Move the mutation to `userTranches[user][asset][junior]` and only mutate
  `trancheStates.vault_token_supply` by the SAME delta (so per-share rate is
  preserved); OR
- If the intent is to physically reshuffle pool supply (cross-tranche), gate the
  function under timelock/governance, not manager.

The spec at Quint:958-1020 should be re-read for intent. The current Solidity
implementation does not match what a "net-zero tranche update" should mean for a
single user.

**Related:** SOL-Basics-AC-2 (improper access control on state-mutating call),
SOL-Basics-Math-5 (rounding via supply manipulation), SOL-AM-PMA-1 (rate
manipulation via supply ratio).

---

### T-2 (Critical) — `claimRefill` unbounded epoch loop (gas-DoS)

**Location:** `Transmuter.sol:485-536`.

**Issue (previously identified; confirmed in this audit).** The function loops
`for (uint256 e = 1; e <= latest; e++)` where `latest = epochId[asset]` and
`epochId` is monotonically increasing across the contract's lifetime. Each
iteration performs SLOADs of `snapshotShares`, `seniorJoinedAtEpoch`,
`shareAtSnapshot`, `_initialResidualAt`, `outstandingClaim`, `_epochClaimPaid` —
on the order of 6 SLOADs per iteration (~12,600 gas per iteration including some
SSTOREs for the lazy snapshot). At Ethereum's 30M block gas limit, the function
becomes uncallable after ~2,000 epochs.

**Severity:** Critical. The function is the SOLE user-facing payout for senior
haircut refills (per BAD_DEBT_WATERFALL.md §5.2). DoS = permanent loss of refund
entitlement.

**Recommendation.** Add `mapping(address => mapping(bytes32 => uint256)) public
lastClaimedEpoch` cursor; loop from `lastClaimedEpoch[user][asset] + 1` to `latest`,
and update the cursor at function tail. Optionally cap iterations per call (claim
up to `MAX_CLAIM_EPOCHS_PER_CALL` epochs and require user to call again for the
rest).

**Related:** SOL-Basics-AL-9 (block gas limit), SOL-Basics-AL-12 (dust-funds
mishandling under cumulative iteration).

---

### T-3 (Major) — `_materializeSeniorSnapshots` reproduces the unbounded-epoch DoS during every senior exit

**Location:** `Transmuter.sol:561-571`, called from `exitVault:709`.

**Issue.** Every senior exit (`exitVault` with `trancheJunior[i] == false`) invokes
`_materializeSeniorSnapshots(effectiveUser, trancheAssets[i])`, which loops
`for (uint256 e = 1; e <= latest; e++)`. The loop writes
`shareAtSnapshot[e][asset][user] = currentSenior` and `snapshotted[e][asset][user] = true`
(two SSTOREs) for every unsnapshotted epoch.

A user who has never interacted post-haircut will touch every epoch on their first
exit. Subsequent exits are O(new epochs since last interaction), but the WORST
CASE is still unbounded as `epochId` grows.

**Severity:** Major. Senior exits become gas-expensive (or impossible) for any
user who has held senior shares through many haircut epochs without interacting.
The user is locked out of their funds.

**Recommendation.** Same cursor pattern as T-2: track `lastMaterializedEpoch[user][asset]`,
loop from there to `latest`. Combined fix with T-2 would share the cursor.

**Related:** SOL-Basics-AL-9.

---

### T-4 (Major) — Switching-intent system is purely advisory; `exitVault` never validates an intent

**Location:** `Transmuter.sol:899-946` (request/execute/cancel) vs `exitVault:669-741`.

**Issue.** The 14d+2d switching-intent flow is supposed to gate senior
"onboarding exits" and junior-to-senior transitions per BAD_DEBT_WATERFALL.md
§5 and the Quint spec (Quint:291-321 intent-binding predicate).

`requestSwitch` stores `SwitchingIntent { kind, data, unlock_time, expire_time }`.
`executeSwitch(id)` validates the window and DELETES the intent — but does NOT
trigger any vault state change. The doc comment says:

> The actual VT burn / mint happens via subsequent calls into `exitVault` /
> `enterVault` (the intent acts as a permission grant); here we simply consume
> the intent and emit the witness.

But `exitVault` never reads `switchingIntents` or `userIntentIndex`. It checks
`_requireExitPermitted` (which only checks asset onboarding status), and the
manager-binding guard — nothing else. **A user can call `exitVault` directly for
ANY senior tranche outside the onboarding window without ever opening a switching
intent.**

The doc comment at line 1097-1110 effectively waves this off as "intent-cover is
enforced by the executeSwitch + exitVault sequencing" — but there's no
sequencing enforcement in the contract. An off-chain agent COULD enforce it, but
on-chain anyone can bypass.

**Severity:** Major. The 14d+2d delay on senior exits — the core mechanism
preventing senior holders from front-running a haircut event — is not enforced.
A senior holder who sees a liquidation cascade beginning can immediately exit
without delay. Combined with the `absorbFromSenior` slash, this means **early
senior holders escape the haircut and late senior holders eat the entire residual**.

This is a textbook front-running-the-haircut pattern (SOL-AM-FrA-2: actions
requiring two separate transactions are at risk of front-running between them —
here the "two transactions" are abstracted into intent+exit, but the second is
unguarded).

**Recommendation.** Either:
1. In `exitVault`, for senior-tranche exits and junior-to-senior transitions,
   require a matching executed intent — track `executedIntents[user][kind][asset]`
   set in `executeSwitch` and consumed in `exitVault`.
2. OR inline the intent flow into a single `switchVault(id)` entrypoint that
   atomically validates the window AND performs the exit, and remove the standalone
   `exitVault` for senior tranches.

**Related:** SOL-AM-FrA-2 (front-running between two-tx actions), SOL-Defi-Lending-6
(grief liquidation by front-running).

---

### T-5 (Major) — `refillSeniorClaim` violates CEI; `safeTransferFrom` after state mutation

**Location:** `Transmuter.sol:439-475`.

**Issue.** The function fully mutates `outstandingClaim`, `oldestOpenEpoch`, and the
local `consumed` accumulator BEFORE pulling CDT from `msg.sender` at line 472:

```
if (consumed > 0) {
    cdt.safeTransferFrom(msg.sender, address(this), consumed);
    seniorRefillEscrow += consumed;
}
```

CDT is the protocol's own token (via Tokenfactory). Today it's a plain ERC20 with
no transfer hooks. But if CDT is ever upgraded to include hooks (ERC777, ERC1363,
or Tokenfactory adds a transfer-callback), reentrancy from `msg.sender` (the
RevDist) into `refillSeniorClaim` again could:
- See `outstandingClaim` already decremented for the first invocation.
- Decrement further on a new "consumed" path that hasn't actually paid.
- Result in `outstandingClaim` going below the actually-funded refill total.

**Severity:** Major. Defensive issue today, exploitable if CDT gains hooks.

**Recommendation.** Add `ReentrancyGuard` to both `refillSeniorClaim` and
`claimRefill` (which has the same issue at line 532's `cdt.safeTransfer(user, owed)`
following the `seniorRefillEscrow -= owed` SSTORE — actually that path IS
state-mutated-before-call, so CEI is OK there; the concern is reentrancy across
functions, e.g., reentrant `claimRefill` during a hooked `refillSeniorClaim`).

**Related:** SOL-AM-ReentrancyAttack-2 (untrusted external call reentrancy).

---

### T-6 (Minor) — `enterVault` permits arbitrary callers to credit shares to a `recipient` and lock their `seniorJoinedAtEpoch`

**Location:** `Transmuter.sol:587-660`, especially line 647-649.

**Issue.** `enterVault` accepts an arbitrary `recipient`. The funds come from
`msg.sender` (line 614), but the shares are credited to `effRec = recipient`. For
senior tranches:

```
if (seniorJoinedAtEpoch[trancheAssets[i]][effRec] == 0) {
    seniorJoinedAtEpoch[trancheAssets[i]][effRec] = currentEpoch + 1;
}
```

An attacker can pay 1 wei to deposit a tiny senior position on behalf of any
recipient. This locks `seniorJoinedAtEpoch[asset][recipient]` to `currentEpoch + 1`.

**Impact analysis:** the value `currentEpoch + 1` corresponds to "joined just after
the most recent haircut". For the victim's claim entitlement:
- For epoch `e < currentEpoch + 1` (past haircuts), the victim is EXCLUDED — but
  the lazy snapshot would have given them 0 anyway (since they had no senior
  shares).
- For epoch `e >= currentEpoch + 1` (future haircuts), the victim is INCLUDED.

So the lock has no apparent claim-attribution impact. **However**, the lock is
permanent (`seniorJoinedAtEpoch` is never reset, even on full exit), and it
prevents the victim from being re-credited as "joined later" if they exit and
re-enter. A victim who wants to join AFTER an upcoming haircut to skip the haircut
loss would have their effective join-epoch reverted to the earlier attacker-set
value. **Defused** because the snapshot was already taken at 0 — but the
invariant is fragile.

A separate concern: an attacker can grief the victim by spamming small senior
deposits across many assets, polluting their `seniorJoinedAtEpoch` mapping. No
direct loss, but storage pollution + unexpected accounting.

**Severity:** Minor. No direct loss; design smell.

**Recommendation.** Require `recipient == msg.sender` OR the recipient to have
explicitly authorized the deposit (e.g., signature-based delegation, or
`recipient == address(this).callerOnDeposit()` pattern). Alternatively, allow
attacker-credited deposits but isolate the `seniorJoinedAtEpoch` write to
self-initiated entries only.

**Related:** SOL-AM-FrA-1 (resource creation + interaction in one call).

---

### T-7 (Minor) — No `ReentrancyGuard` across all token-touching paths

**Location:** Whole contract.

**Issue.** Confirmed from prior audit logs. The contract uses CEI in most paths,
but does NOT inherit OZ `ReentrancyGuard`. External-touching functions:
- `enterVault` — `cdt.safeTransferFrom` (line 614) at a known offset; rest of
  state mutation follows. CEI inverted (asset pull BEFORE share credit).
  Reentrancy from CDT hook could observe inconsistent state.
- `exitVault` — `cdt.safeTransfer(rcpt, stake)` (line 725) AFTER state mutation.
  CEI OK.
- `claimRefill` — `cdt.safeTransfer(user, owed)` AFTER state mutation. CEI OK.
- `refillSeniorClaim` — `cdt.safeTransferFrom` AFTER state mutation (see T-5).

**Severity:** Minor (today; depends on CDT's transfer hook behaviour). Already
acknowledged in the codebase debug-find log.

**Recommendation.** Inherit `ReentrancyGuard` and apply `nonReentrant` to
`enterVault`, `exitVault`, `claimRefill`, `refillSeniorClaim`, and any future
asset-touching function.

**Related:** SOL-AM-ReentrancyAttack-2.

---

### T-8 (Minor) — `assignBadDebt` and `absorbFromSenior` use post-slash `vault_token_supply` for `snapshotShares`

**Location:** `Transmuter.sol:377-388`, `Transmuter.sol:421-428`.

**Issue.** When a residual opens a new haircut epoch, the snapshot is taken as:

```
uint256 vts = s.vault_token_supply;
snapshotShares[newEpoch][asset] = vts;
```

`s.vault_token_supply` is read AFTER the slash. The slash mechanic only mutates
`s.total_staked`, NOT `s.vault_token_supply` (per BAD_DEBT_WATERFALL.md §5 design).
So pre-slash and post-slash supply are identical, and the snapshot is correct.

**Risk:** if a future code change introduces ANY mutation of `vault_token_supply`
in the slash path (e.g., via a future haircut variant), the snapshot becomes wrong.

**Severity:** Minor. Documentation-dependent invariant.

**Recommendation.** Add an inline assertion at the snapshot point:

```
assert(s.vault_token_supply == prevSupplyBeforeSlash);
```

Or capture the supply BEFORE the slash starts and use that. Or add a unit-test
fixture that exercises a future-evolved slash path.

---

### T-9 (Minor) — `_assertRateNonDecreasing` snapshot in absorb paths is vacuous

**Location:** `Transmuter.sol:344-349`, `:368-371`, `:414-417`.

**Issue.** The absorb paths take the rate snapshot AFTER the slash:

```
absorbed = ...;
j.total_staked -= absorbed; totalTrancheStaked -= absorbed;
_snapshotRateAssurance(asset, true, j);   // <-- snapshot AFTER mutation
emit JuniorAbsorbed(...);
_assertRateNonDecreasing(asset, true);
```

This makes the post-condition vacuous — post-state IS pre-state at the time the
snapshot is taken. The check passes trivially. The doc comment acknowledges this
explicitly (lines 1043-1048).

**Severity:** Minor. The pattern is intentional and documented, but it means
`_assertRateNonDecreasing` provides NO actual safety in the absorb paths — it's
purely a structural witness. A reviewer might assume the check protects against
rate drops when in fact it cannot.

**Recommendation.** Remove the dead snapshot+assert calls from absorb paths and
add a comment "rate intentionally degrades here; assertion skipped". OR change
the absorb paths to snapshot BEFORE the slash and assert `postRate >= preRate *
slashFactor` for some explicit `slashFactor` — would catch arithmetic bugs in
the slash math.

---

### T-10 (Informational) — Stale `seniorJoinedAtEpoch` on re-entry after full exit

**Location:** `Transmuter.sol:647-649`.

**Issue.** `seniorJoinedAtEpoch[asset][effRec]` is set only on first deposit
(when current value is 0). On full exit, the user's `userTranches` goes to 0 but
`seniorJoinedAtEpoch` is preserved. On re-entry, the user retains their stale
join-epoch.

This is defused today because:
- The snapshot via `_materializeSeniorSnapshots` during the exit captures the
  user's pre-exit balance for past epochs.
- After the snapshot, future epochs see `userTranches = 0` until re-entry, and
  any post-re-entry haircut is a new epoch the user IS included in.

**Severity:** Informational. Smell but no direct loss.

**Recommendation.** Reset `seniorJoinedAtEpoch[asset][user]` to 0 when
`userTranches[user][asset][false]` drops to 0 in `exitVault`. Then re-entry
sets a fresh, correct value.

---

### T-11 (Informational) — Race between `executeSwitch` and `pruneExpiredIntent`

**Location:** `Transmuter.sol:922-956`.

Both functions delete `switchingIntents[id]` and `userIntentIndex[user][id]`.
They are permissionless. If executed in the same block, the second reverts (the
intent is already gone). Low impact since both produce the same end-state.

**Recommendation.** Make `pruneExpiredIntent` idempotent (early-return on missing
intent rather than revert).

---

### T-12 (Informational) — `clearTransmuterManagerFee` is permissionless

**Location:** `Transmuter.sol:888-891`.

Anyone can clear a manager's stored fee record once they have no users. Doesn't
matter much (managers have no balance to lose; the fee is recomputed on next
fee-change request). Listing for completeness.

---

### T-13 (Informational) — `userPrincipalBase` never decreases on exit

**Location:** `Transmuter.sol:620`.

`userPrincipalBase[msg.sender] += funds` is bumped in `enterVault`, but no exit
path ever decreases it. The mapping monotonically grows. If it's used as a
divisor or basis elsewhere (e.g., in fee computation), it drifts out of sync with
the user's actual position.

The audit found no usage of `userPrincipalBase` in any read path within
Transmuter.sol. If unused externally, dead state — wastes SSTOREs. If used by a
peer organ, the drift is a bug.

**Recommendation.** Either (a) decrement on exit, or (b) delete the field if
unused.

---

## Positive observations

1. **Onboarding lock is hard-gated**. `_requireExitPermitted` delegates to
   `Collateral.isAssetInOnboarding` and reverts during the onboarding window —
   the highest-risk capital state is locked properly.
2. **Manager-binding guard** at `exitVault:687-688` correctly prevents a manager
   from directly exiting their managed user's balance — an important
   trust-boundary check.
3. **Rate-assurance everywhere except absorbs**. 8 call sites all snapshot the
   pre-state and assert non-decreasing post-rate — strong defense against
   accidental rate-drop bugs.
4. **Net-zero check on `requestTrancheUpdate`** prevents pure inflation/deflation —
   though the per-tranche manipulation surface (T-1) is still open.
5. **FIFO drain via `oldestOpenEpoch`** keeps the refill loop bounded per-call,
   even if the global epoch counter grows.
6. **Two-step owner transfer** via `proposeOwnerTransfer / acceptOwnerTransfer`
   (SOL-Basics-AC-4 compliance).
7. **Owner-governance distinctness invariant** enforced at construction and on
   every privilege transfer.
8. **`onlyCdp` / `onlyRevenueDistributor` modifiers** on every absorb/refill
   entrypoint — clean access boundaries.

---

## Scan coverage notes

| Scan | Result |
|---|---|
| A — Access control surface | All admin-style functions properly gated; `requestTrancheUpdate` and `enterVault` permissionless-by-design but T-1 and T-6 flag manager/recipient quirks. |
| B — Reentrancy / CEI | `enterVault` violates CEI (pull-before-credit); other paths CEI-compliant. No `ReentrancyGuard`. |
| C — ERC20 quirks | Only CDT (protocol-owned). No fee-on-transfer / rebasing exposure. `safeTransfer` used consistently. |
| D — Unbounded iteration | T-2 (`claimRefill`), T-3 (`_materializeSeniorSnapshots`); other loops bounded by user-supplied array length. |
| E — Math + precision | `(vt * staked) / supply` division at lines 632, 717 — rounds down (gives user fewer shares / fewer payouts); correct for safety bias. No div-by-zero (zero-supply branch handled). |
| F — Oracle | N/A — no oracle reads. |
| G — Donation / first-depositor | First-depositor on a new tranche: `if (vts == 0 || ts == 0) newShares = trancheAmounts[i]` — defends against share-inflation by minting 1:1. Acceptable. |
| H — Signature replay | N/A — no signature recovery. |

---

## File path reference

- Audited contract: `/Users/EBmic/membrane-solidity/contracts/Transmuter.sol`
- Access control library: `/Users/EBmic/membrane-solidity/contracts/lib/AccessControl.sol`
- Constants: `/Users/EBmic/membrane-solidity/contracts/lib/Constants.sol`
- Spec reference: `/Users/EBmic/membrane-solidity/specs/BAD_DEBT_WATERFALL.md` §§3-5
