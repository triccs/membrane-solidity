# PointsSystem.sol — Security Audit (Phase E)

**Auditor**: evm-defi-audit skill
**Date**: 2026-05-10
**Contract**: `/Users/EBmic/membrane-solidity/contracts/PointsSystem.sol` (434 lines)
**Architecture**: Per-user points ledger + multi-token redemption. Four whitelisted earn paths (management / affiliate / manager / action). Owner-gated reward-token registration. Per-token redemption rate set via timelock.

---

## Executive summary

PointsSystem is the most reentrancy-relevant contract in this audit batch — it makes one external call per `redeem`, and that call goes to an *arbitrary* ERC-20 chosen by governance. Solodit checks SOL-Token-FE-1 through -16, SOL-AM-DA-1, and SOL-AM-ReentrancyAttack-2 apply directly.

Highest-impact findings:

1. **No `ReentrancyGuard` on `redeem`** (Major). The contract performs CEI correctly for the *same user, same token* case, but a malicious reward token with a transfer hook can re-enter the contract while holding `msg.sender = token`. If governance ever whitelists the token's address as an `actionSources[token]` entry (mis-config), the token can mint arbitrary points to itself or any address mid-transfer. The skill's debug-find #4 explicitly calls out the port's missing `nonReentrant` defenses; the recommendation stands here.
2. **Fee-on-transfer / paused / blocklisted reward tokens** (Major). Governance can register any ERC-20 as a reward token. Fee-on-transfer tokens leave the user short-changed (burns full points, transfers < expected). LUSD-style blocked addresses cause `_safeTransfer` to revert, which atomically restores points (safe), but the redemption is permanently impossible for those addresses. Paused tokens (USDC, USDT) freeze redemption entirely. No on-registration screening.
3. **Zero-token-amount silent burn** (Major). `redeem(token, points)` with a `tokenAmount = mulDiv(points, rate, 1e18) == 0` (when `points * rate < 1e18`) burns points but transfers nothing. The `_safeTransfer(token, to, 0)` short-circuit returns `true`. The user loses points for free. Griefing surface: a malicious actor allowlists themselves through any compromised earn-source and inflates targets' balances with dust, but the dust is non-redeemable — actual user-facing failure mode is mid-priced tokens with low rates.
4. **No `removeRewardToken`** (Major). Reward tokens are append-only via `addRewardToken`. If a registered token is later discovered malicious / migrated / paused, the only out is governance timelock-setting its rate to 0 (which causes `ZeroRate` revert in redeem). The `rewardTokens[]` array still contains the address; integrations relying on the iteration get the stale entry. Operationally fragile.

---

## Summary table

| # | Severity | Title | Category |
|---|----------|-------|----------|
| 1 | Major | No `ReentrancyGuard` on `redeem` (cross-fn / token-callback) | SOL-AM-ReentrancyAttack-2, SOL-Token-FE-7 |
| 2 | Major | Fee-on-transfer reward tokens drain user points without commensurate payout | SOL-Token-FE-6, SOL-AM-DA-1 |
| 3 | Major | `redeem` with `tokenAmount == 0` silently burns points | SOL-Basics-Math-2/5, SOL-AM-FrA-3 |
| 4 | Major | No `removeRewardToken` — append-only registry | Operational |
| 5 | Major | Single timelock slot shared by all per-token rate updates | Operational |
| 6 | Minor | `_safeTransfer` returns true on `amount == 0` even if the token doesn't exist | SOL-Token-FE-8 (honeypot analog) |
| 7 | Minor | `redemptionRates[token]` may be set before token is registered? No — guarded. (OK) | n/a |
| 8 | Minor | `_addPoints` allows zero-amount no-op events for some paths (`awardManagementPoints`) | Code health |
| 9 | Minor | `pauseRedemptions` is governance-direct and reversible; no time-bounded pause | UX |
| 10 | Minor | `awardActionPoints(user, type(uint256).max)` from compromised action source ⇒ inflation | SOL-Basics-Math-7 |
| 11 | Minor | Earn paths emit `(user, amount, source)` but `source` is a static string per path — no per-caller context | Observability |
| 12 | Informational | `previewRedeem` matches `redeem` math but reverts on edge instead of returning 0 | UX |
| 13 | Informational | `rewardTokens` array grows unbounded over governance lifetime | SOL-Basics-AL-9 (mild) |
| 14 | Informational | No event on owner-set source list toggles ⇒ event exists (good) | n/a |
| 15 | Informational | `redeem`'s `unchecked` is provably safe given the prior `bal < points` check | Code health |

---

## Detailed findings

### 1. No `ReentrancyGuard` on `redeem` (Major)

**Location**: `redeem` (lines 332–355), `_safeTransfer` (lines 360–366).

**Code**:
```solidity
function redeem(address token, uint256 points) external {
    ...
    uint256 bal = balances[msg.sender];
    if (bal < points) revert InsufficientPoints(bal, points);
    uint256 rate = redemptionRates[token];
    if (rate == 0) revert ZeroRate();
    uint256 tokenAmount = MembraneMath.mulRatio(points, rate, MembraneConstants.DECIMAL_FRACTIONAL);
    // Burn user points BEFORE the external call (CEI).
    unchecked {
        balances[msg.sender] = bal - points;
        totalPointsOutstanding -= points;
    }
    bool ok = _safeTransfer(token, msg.sender, tokenAmount);
    if (!ok) revert TokenTransferFailed(token, msg.sender, tokenAmount);
    emit PointsRedeemed(msg.sender, token, points, tokenAmount);
}
```

**Problem**: CEI is followed for the same-user, same-token path. But:

(a) A reward token can be an ERC-777-style contract with a `tokensReceived` hook. The hook fires *during* `transfer`. The hook can call back into `PointsSystem`. With the same `msg.sender` (the recipient), the hook's view of `balances[user]` is already debited — so calling `redeem` again sees the post-burn balance. **Single-user reentry is safe.**

(b) But the hook executes with `tx.origin == user` and `msg.sender == token`. If the token's address is *also* whitelisted via `setActionSource(token, true)` (governance misconfiguration), the hook can call `awardActionPoints(target, big_number)` to re-credit the same user's points balance. Then the outer `redeem` returns successfully. Repeat in a loop, drain the token pool.

(c) Cross-function reentry: while `_safeTransfer` is still executing, the token can call into `previewRedeem`, `rewardTokenCount`, `balances`, etc. — all view-only, so safe.

The skill (debug-find #4) already calls out the absence of `ReentrancyGuard` across the port. PointsSystem is the canonical case where the recommendation applies.

**Impact**: Conditional. Requires misconfiguration (token whitelisted as action source) OR a not-yet-listed pattern of token-callback abuse. Defense-in-depth is the right play.

**Recommendation**: Add OpenZeppelin's `ReentrancyGuard` and decorate `redeem` with `nonReentrant`. Cost: ~2.3k gas per call, well worth it.

---

### 2. Fee-on-transfer reward tokens drain user points without commensurate payout (Major)

**Location**: `redeem` (lines 332–355), `_safeTransfer` (lines 360–366).

**Problem**: `_safeTransfer` does not compare `balanceOf(to)` before vs. after the call. For a fee-on-transfer token, `tokenAmount` is debited from the contract but the user receives `tokenAmount * (1 - fee%)`. Points are still burned for the full `points`. The user is short-changed.

Donation-attack twin (SOL-AM-DA-1): a third party donating fee-on-transfer tokens to the PointsSystem's balance has no effect on redemption rate (rate is governance-fixed), so the *rate* is not manipulable. The donation attack as classically defined doesn't apply. But the fee-on-transfer asymmetry on the *user* side is real.

**Impact**: Any governance-registered fee-on-transfer token causes user-side loss on every redemption. Lossy for users; doesn't drain the contract.

**Recommendation**: Either (a) document that fee-on-transfer / rebasing reward tokens are explicitly forbidden, with a pre-registration screening, or (b) use a pre/post-balance pattern: snapshot `balanceOf(user)` before transfer, compute delta after, and revert if `delta < tokenAmount * (1 - tolerance)`.

---

### 3. `redeem` with `tokenAmount == 0` silently burns points (Major)

**Location**: `redeem` (lines 332–355), `_safeTransfer` (lines 360–366).

**Code**:
```solidity
uint256 tokenAmount = MembraneMath.mulRatio(points, rate, MembraneConstants.DECIMAL_FRACTIONAL);
...
bool ok = _safeTransfer(token, msg.sender, tokenAmount);  // amount == 0 path returns true silently
```

**Problem**: `mulRatio(points, rate, 1e18)` floors. If `points * rate < 1e18`, `tokenAmount == 0`. `_safeTransfer` short-circuits on `amount == 0` and returns `true`. `redeem` proceeds, burns the points, emits a normal `PointsRedeemed` event with `tokenAmount = 0`.

The user has just burned points for nothing.

Realistic trigger: low-rate token (e.g., a points-to-stablecoin rate of `1e9` = $1e-9 per point) + small `points` amount. `points = 5_000_000` (the management-per-action constant), `rate = 1e9`: `tokenAmount = 5_000_000 * 1e9 / 1e18 = 5e-3 = 0`. Round to zero, no payout, points consumed.

**Impact**: Direct user loss on small redemptions. Indirect grief vector: someone can construct a transaction that consumes all of a victim's points via a stripped-down rate token if the victim trusts the `previewRedeem` view (which produces the same `0`).

**Recommendation**: `if (tokenAmount == 0) revert ZeroRate();` (or a more specific `RedemptionRoundsToZero` error). Make this consistent across `redeem` and `previewRedeem`.

---

### 4. No `removeRewardToken` (Major / operational)

**Location**: `addRewardToken` (lines 255–261), `rewardTokens` array (line 150).

**Problem**: Reward tokens are append-only. There is no path to remove a registered token. If a token later turns out to be:
- Compromised (a security event in the issuer contract).
- Migrated to a new contract address.
- Paused indefinitely.
- Sanctioned (OFAC).

…the only mitigation is governance setting its `redemptionRates[token] = 0` (which causes redeem to revert with `ZeroRate`). But:
1. The array still references the stale token address.
2. The `rewardTokenRegistered[token]` flag remains `true` indefinitely.
3. Re-registering a replacement token at a *different* address requires the old one to remain in the array forever.

**Recommendation**: Add `function removeRewardToken(address token) external onlyOwner` that pops the array (swap-and-pop), clears the flag, and clears the rate. Document the irreversibility otherwise.

---

### 5. Single timelock slot shared by all per-token rate updates (Major / operational)

**Location**: `_applyConfigChange` (lines 380–403).

**Code**:
```solidity
if (fieldId == bytes32("points.redemption_rate")) {
    (address token, uint256 newRate) = abi.decode(newValue, (address, uint256));
    ...
}
```

**Problem**: The comment in the source acknowledges this: per-token rate updates share a single `bytes32("points.redemption_rate")` slot. Therefore:
- Only one rate change can be pending at a time across ALL tokens.
- If governance pre-commits a USDC rate change and wants to also pre-commit an MBRN rate change before the 14-day timelock unlocks, they cannot — `ChangeAlreadyPending` fires.
- If the protocol has, e.g., 5 reward tokens and needs to recalibrate all in response to a CDT price shift, it requires 5 sequential 14-day rounds.

**Impact**: Operational throughput limit. Not a security exploit but a real protocol-management bottleneck.

**Recommendation**: Encode the field id as `keccak256(abi.encodePacked("points.redemption_rate", token))` so each token gets its own pending slot. The comment in the source even drafts this alternative.

---

### 6. `_safeTransfer` returns true on `amount == 0` even if the token doesn't exist (Minor)

**Location**: lines 360–366.

**Problem**: The `if (amount == 0) return true` short-circuit fires BEFORE the `.call`. So for a token whose address has no code at all (rugged contract, mistakenly registered EOA), zero-amount paths still succeed. Combined with finding 3, this means dust-rate redemptions silently no-op even for a non-existent token. SOL-Token-FE-8 (Solmate honeypot analog).

**Recommendation**: Require `token.code.length > 0` at registration time (`addRewardToken`).

---

### 7. (RESERVED — no finding) `redemptionRates[token]` may be set before token is registered

Initially flagged, then dismissed: `_applyConfigChange` rejects with `TokenNotRegistered` if the token isn't registered (line 392). The rate cannot be set ahead. **No finding.**

---

### 8. `_addPoints` allows zero-amount events for `awardManagementPoints` (Minor)

**Location**: `awardManagementPoints` (lines 271–275), `_addPoints` (lines 313–317).

**Problem**: Unlike the other three earn paths, `awardManagementPoints` does NOT zero-check before calling `_addPoints`. The flat `MANAGEMENT_POINTS_PER_ACTION = 5_000_000` is non-zero so this is technically fine, but the asymmetry across paths is fragile to future edits.

**Recommendation**: Either remove the zero-checks from the other paths or add one here for consistency.

---

### 9. `pauseRedemptions` is governance-direct and reversible; no time-bounded pause (Minor)

**Location**: lines 411–414.

**Problem**: Governance can pause indefinitely. There is no auto-unpause / max-pause-duration. Combined with the timelock-only un-pause via `_applyConfigChange("points.paused", false)`, a malicious or stuck governance can hold the system in pause forever.

**Recommendation**: Bound pause duration with an automatic unpause after N days, OR allow `onlyOwnerOrGovernance` to unpause (currently only governance).

---

### 10. Compromised action source ⇒ unbounded inflation (Minor / trust)

**Location**: `awardActionPoints` (lines 305–310), `_addPoints` (lines 313–317).

**Problem**: A whitelisted `actionSources[caller]` can pass any `uint256 points` value. `_addPoints` uses checked `+=` so overflow reverts, but the practical max is `type(uint256).max` — a single call can hand a user effectively all points. Then the user can redeem against ALL configured tokens until each token's reserve is empty.

**Impact**: Standard governance-trust assumption. Mitigation is hygiene around what gets whitelisted. SOL-Basics-AC-2.

**Recommendation**: Optionally add a per-source `maxAwardPerCall` cap so a compromised whitelisted contract cannot inflate without bound.

---

### 11. Earn paths emit static `source` bytes32 — no per-caller context (Minor / observability)

**Location**: each earn path emits `PointsAwarded(user, amount, "management" | "affiliate" | "manager" | "action")`.

**Problem**: Off-chain monitoring cannot distinguish *which* contract within an allowlist awarded the points. For audit and forensics, the calling contract's address would be more useful.

**Recommendation**: Switch the third indexed argument to `msg.sender`, or add a fourth.

---

### 12. `previewRedeem` reverts on edge instead of returning 0 (Informational)

**Location**: lines 428–433.

**Problem**: `previewRedeem` reverts on `ZeroRate` whereas the natural return for a previewer is `0` with a sentinel. View functions that revert force callers to wrap in try/catch.

---

### 13. `rewardTokens` array grows unbounded over governance lifetime (Informational)

**Location**: line 150.

**Problem**: Combined with finding 4 (no remove). Off-chain iteration over `rewardTokens` is the only externally-observable list of tokens; growing without bound increases off-chain pagination cost. Internal contract usage is restricted to `rewardTokenCount` and indexed access. SOL-Basics-AL-9 mild.

---

### 14. (RESERVED — positive) Events exist on all source-list toggles

Initially flagged as missing — verified present in lines 187–190. **No finding.**

---

### 15. `redeem`'s `unchecked` is provably safe (Informational)

**Location**: lines 346–349.

**Verification**: The `bal < points` revert before the unchecked block guarantees `bal >= points`, so `bal - points` cannot underflow. `totalPointsOutstanding -= points` cannot underflow if `totalPointsOutstanding` is the exact sum of all `balances[*]` (invariant) and `balances[msg.sender] >= points`. The contract maintains this invariant strictly via `_addPoints` (only place that increments `totalPointsOutstanding`) and `redeem` (only place that decrements). **Invariant holds.** No finding.

---

## Positive observations

- **CEI is correctly followed in `redeem`**: balance debited before external call.
- **`_safeTransfer` handles non-standard return values**: accepts both `(no data)` and `(bool true)`, matching SOL-Token-FE-1 (USDT-style). Good.
- **Per-action allowlists** decouple permissions per earn path — better than a single registry.
- **`onlyOwner` for token registration; `onlyGovernance` for emergency pause; timelock for rate / persistent-pause** — three distinct admin surfaces, each with proportionate latency.
- **Atomic redemption**: failure of `_safeTransfer` reverts the balance decrement (no asymmetric loss).
- **Replay-by-signature is N/A**: redemption is balance-decrement-based. SOL-AM-ReplayAttack-1 vacuous.
- **No external calls on earn paths**: only `redeem` makes a `call`, simplifying the reentrancy surface.
- **`totalPointsOutstanding` invariant** is maintained by symmetric `_addPoints` / `redeem` updates. Off-chain monitoring can detect any drift.
- **`ZeroAddress` checks on all source setters and `addRewardToken`** — SOL-Basics-AC-2 well covered.
- **No `approve(0)` race surface** — contract is recipient, not approver.

---
