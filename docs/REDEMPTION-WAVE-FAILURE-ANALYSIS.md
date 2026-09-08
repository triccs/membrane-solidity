# Redemption Wave Failure Analysis

**Date:** 2026-09-07
**Branch:** `feat/coverage-containment-curatorvault`
**Status:** 🔴 **NOT RATIFIED** — analysis only. No code changed. Every design
option below is presented for an owner ruling, not adopted.

**Superseded input (2026-09-08):** the trailing-payment ring and its decay path
analyzed below were deleted by owner ruling T1. Queue/φ rank now uses declared
APR, and avoidance is the weighted cheapest 9% of exposed tracked AUM. The old
wave path remains below as historical threat-model evidence, not current code.

---

## 0. The question

> *"its more about being able to handle it if a redemption bricks and me knowing
> what happens if they do it waves bc its not just gonna be one that bricks at a
> time."*

Redemption failures are **correlated by construction**: the market stress that
makes one curator vault unable to source USDC makes all of them unable at once.
This memo asks what the machinery *does* in that regime.

Two owner rulings landed mid-analysis and are folded in (§7, §8):

- **R-A (bond floor):** slash stops being asymptotic; below a floor it takes the
  entire remaining bond.
- **R-B (slash proceeds):** slash proceeds go to the **redeemer**, not the
  `RevenueDistributor`. *(Not yet in code — `CuratorRegistry.sol:677` still
  transfers to `revenueDistributor`.)*

---

## 1. Verdict

**A wave does not converge. It accumulates.** The bucket queue is a
monotonically-growing set with no exit: nothing in `CuratorRegistry` ever sets
`isListed = false`, `redemptionExposed` is written once at listing and never
rewritten, and bucket membership is keyed on `realizedRate` alone — never on
bond, never on failure history. A vault that breaks in the first hour of a wave
is still first in the walk order a year later, still consuming every future
redeemer's gas budget, and (post-R-A) with nothing left to lose.

The three structural facts that make the wave regime qualitatively different
from the single-failure regime:

| # | Fact | Where |
|---|---|---|
| 1 | The walk visits the **most likely to fail vaults first**, by design | `RedemptionEngine.sol:228-234`, `CuratorRegistry.sol:404,564` |
| 2 | **Failing costs more gas than succeeding**, and serving-zero is the most expensive outcome of all | `CuratorVault.sol:1930-1932`, `RedemptionEngine.sol:279-287` |
| 3 | Queued claimants are **structurally subordinate to every future spot redeemer**, which makes cancel-and-re-redeem strictly dominant | `RedemptionEngine.sol:55-57,151,197-211` |

---

## 2. Walk economics under correlated failure — **CONFIRMED ADVERSE**

### 2.1 Who lives in the low buckets

`_walk` starts at `lowestNonEmptyBucket` and ascends (`RedemptionEngine.sol:228,234`).
Bucket index is `realizedRate / BUCKET_WIDTH_WAD` (`CuratorRegistry.sol:577-579`).

Bucket 0 is populated by three disjoint groups:

| Group | How it lands in bucket 0 | Line |
|---|---|---|
| **Freshly listed** | `list()` unconditionally `_bucketAdd(0, vault)` | `CuratorRegistry.sol:403-404` |
| **Stopped paying** | `realizedRate` returns `0` when `_trailingPayments == 0`; the 30-slot ring window rolls off in 30 days | `CuratorRegistry.sol:562-564`, `716-727` |
| **Never paid** | same | same |

So bucket 0 is simultaneously the **on-ramp for unproven vaults** and the
**sink for distressed vaults**. There is no third bucket for "broken".

### 2.2 The adverse selection is real

A vault entering distress stops settling protocol payments → its ring buffer
rolls off over ≤30 days → `realizedRate → 0` → on the next
`recordPayment` / `setAum` / `pokeRank` it is re-bucketed to 0
(`_recomputeBucket`, `CuratorRegistry.sol:733-756`) → **it moves to the front of
the redemption walk.**

`pokeRank` is permissionless (`CuratorRegistry.sol:631-634`), and `setAum` fires
on every deposit/withdraw, so in a wave (when withdrawals are heavy) the
down-migration is near-certain to happen.

> **The walk sorts vaults into exactly the order that maximises expected
> failure.** This is intentional (HP-38c: punish below-market payers first) and
> it is correct in the single-failure regime — the low payer *should* eat the
> redemption. In the wave regime it inverts: the walk spends its entire budget
> on the vaults least able to serve before it ever reaches a healthy one.

### 2.3 `MAX_WALK` does **not** bound the walk's gas

This is the most commonly-mis-stated property in the codebase's own comments
(HP-6 "the walk is bounded"). `MAX_WALK = 32` (`RedemptionEngine.sol:73`) bounds
**service attempts**, not gas. Three unbounded surfaces survive it:

| Surface | Mechanism | Line |
|---|---|---|
| **Empty-bucket scan** | outer loop runs `b = lo … hi` where `hi = _maxSeenBucket`, calling `registry.bucketMembers(b)` — an **external call — for every index, including empty ones**. `_maxSeenBucket` is monotone non-decreasing (only raised, `CuratorRegistry.sol:763`; never lowered). Once any vault ever reaches `MAX_BUCKET_INDEX = 2000`, every subsequent walk that does not terminate early pays ~2000 external calls. | `RedemptionEngine.sol:234-235`; `CuratorRegistry.sol:121-127,763` |
| **`totalAum` pre-pass** | the per-bucket pre-pass loops **all** `nMembers` calling `registry.redemptionExposed(vaults[i])` — one external staticcall each — and is **not** guarded by `walked < cap` | `RedemptionEngine.sol:242-244` |
| **Non-exposed members** | `if (!registry.redemptionExposed(vault)) continue;` skips **without** `++walked`, so an arbitrary number of CDT-denominated vaults consume gas while consuming zero walk budget | `RedemptionEngine.sol:254` |

Both loop bounds are attacker- and growth-controlled: `CuratorVaultFactory.createCuratorVault`
is `external` with **no auth, no fee, no cap, no rate limit**
(`CuratorVaultFactory.sol:60-71`), and `CuratorRegistry.list()` is permissionless
and bond-free (`CuratorRegistry.sol:391-410`).

The early-exit conditions (`walked < cap && remaining > 0`) fire in *normal*
operation — the walk serves and stops. **They stop firing precisely in a wave**,
when nothing serves and `remaining` never decreases. The gas blow-up is
correlated with the stress it is supposed to survive.

---

## 3. Failure costs more than success — **CONFIRMED, and the shape is bad**

### 3.1 Why an illiquid vault does not fail cheaply

The natural assumption is that an illiquid vault reverts early and cheaply. It
does not. `_withdrawFromVenue` wraps the venue withdrawal in `try/catch` and
**swallows the revert, returning 0** (`CuratorVault.sol:1922-1933`, early-returns
at `:1923` and `:1927`). Its caller `_pullForWithdraw` loops the whole
`withdrawQueue` (`CuratorVault.sol:1863-1871`, bounded at `MAX_QUEUE_LENGTH = 10`,
`:159`).

So in a wave an illiquid vault:
1. probes all 10 venues (`maxWithdraw` staticcall each),
2. attempts and fails a withdrawal on each (full gas cost of each reverted
   subcall is consumed, not refunded),
3. returns `usdcServed = 0` **without reverting** (`CuratorVault.sol:1100`),
4. and the engine then pays the **full slash cost** on top
   (`RedemptionEngine.sol:279-282`).

`serveRedemption` has **no insufficient-liquidity revert at all** — under-serve
is a return value, not an exception (`CuratorVault.sol:1100,1104,1107-1113`).

### 3.2 Cost table (INFERRED — not measured; `forge` not run)

| Outcome | Engine-side work | Vault-side work | Order of magnitude |
|---|---|---|---|
| Skip (non-exposed) | 1 staticcall, **no** walk-budget use | — | ~3k |
| `take == 0` (dust) | 1 staticcall, burns a walk slot | — | ~5k |
| **Clean serve (idle liquidity)** | 2 `forceApprove` SSTOREs, event | 1 staticcall, 3 SSTOREs, 2 transfers, `_checkHeldLedgers` | ~100–150k |
| **Serve from venues** | same | + up to 10 probes + 10 real withdrawals | ~250–450k |
| **Under-serve / serve-zero** | serve cost **+ full slash** | full venue-probe + 10 failed withdrawals | **~350–550k** |
| Hard revert (`_checkHeldLedgers`, ERC20) | `forceApprove(0)` + full slash | whatever it burned before reverting | ~60k + burned |

`slash` itself (`CuratorRegistry.sol:664-697`): `nonReentrant`, 2 bond SSTOREs,
a CDT `safeTransfer`, an external `recordRevenue` into a `nonReentrant`
distributor (O(1) pure bookkeeping — 2 SSTOREs, no loops, no synchronous
Transmuter/tranche/disco legs, `RevenueDistributor.sol:466-490`), a
`lastRampReset` SSTORE, `_assertVaultBounds`, `_checkInvariants` (a `balanceOf`
staticcall). **~60–75k.**

### 3.3 The super-linear shape

Let `f` = fraction of walked vaults that fail, `c_s` ≈ 150k (clean serve),
`c_f` ≈ 450k (fail + slash).

- Cost per walk ≈ `32 · (f·c_f + (1−f)·c_s)`
- **Progress** per walk ≈ `(1−f)` × served amount.
- **Cost per unit served** ≈ `(f·c_f + (1−f)·c_s) / (1−f)` → **diverges as
  `f → 1`.**

At `f = 0` a walk costs ~4.8M gas and fully serves. At `f = 0.9` it costs
~13.5M gas and serves a tenth. At `f = 1` it costs ~14.4M and serves **nothing**
— and the redeemer must then either open a claim or retry. That is the
super-linear degradation: **not the total gas, but the gas-per-unit-served,
which has a pole at total correlated failure.**

Compounding it: the redeemer pays the slash gas and **receives nothing** for it
today — proceeds go to the `RevenueDistributor` (`CuratorRegistry.sol:677`, and
`RedemptionEngine.sol:31-32` "never to the lender who triggers it"). In a wave,
redeeming means **subsidising protocol revenue with your own gas.** (R-B
reverses this; see §8.)

---

## 4. The claim queue under a wave — **HEAD-OF-LINE BLOCK CONFIRMED**

### 4.1 Mechanics

| Property | Behaviour | Line |
|---|---|---|
| Claim count | **Unbounded** array; one claim per partially-served `redeem` | `RedemptionEngine.sol:85,156-161` |
| Ordering | **Strict oldest-first.** `fulfillClaim` reverts `NotSeniorClaim` for anything but `nextSeniorClaim` | `RedemptionEngine.sol:176` |
| Unfillable head | `fulfillClaim(head)` with `served == 0` does **not** revert — it writes back the same `cdtRemaining`, leaves `active = true`, does not advance | `RedemptionEngine.sol:180-190` |
| Juniors | **Cannot be filled at all** while the head is active | `RedemptionEngine.sol:176` |
| Expiry / timeout | **None.** | — |
| Third-party cancel | **None.** `cancelClaim` requires `msg.sender == cl.lender` | `RedemptionEngine.sol:201` |
| Admin override | **None.** | — |

**A stuck head claim starves every claimant behind it indefinitely.** The only
release valve is the head lender's own `cancelClaim`. If that lender is a
contract without a `cancelClaim` passthrough (a router, an aggregator, a
vault-of-vaults), or an EOA with a lost key, **the entire claim queue is
permanently bricked** — there is no expiry, no admin path, no way for the
harmed juniors to act.

### 4.2 The dominant strategy is to abandon the queue

`redeem()` walks and serves the caller **immediately**; it does not divert
returning liquidity to queued claims (`RedemptionEngine.sol:55-57,151`). So:

```
                    returning vault liquidity
                              │
              ┌───────────────┴───────────────┐
              ▼                               ▼
     fresh redeem()  ◄── served FIRST    fulfillClaim(head)
     (anyone, anytime)                   (only the OLDEST claim)
```

A queued claimant is behind **every future spot redeemer, forever**. "Seniority"
orders claims *among themselves* while placing all of them behind the spot lane.

Therefore, for any claimant:

> `cancelClaim` → immediately `redeem()` again  **strictly dominates** waiting.

`cancelClaim` refunds the full `cdtRemaining` (`RedemptionEngine.sol:203-208`),
and the fresh `redeem` jumps the whole queue. The only cost is gas; the only
thing given up is a queue position that was worth nothing.

### 4.3 …which turns the wave into a churn loop — **THE WORST DYNAMIC**

Every cancel-and-re-redeem triggers **another full `_walk`**: another pass over
bucket 0, another 32 `serveRedemption` attempts against the same broken vaults,
another 32 slashes. With `N` claimants all running the dominant strategy, the
system performs `N` × (full failing walk) per round, indefinitely, while serving
approximately nothing.

**Net effect of a redemption wave, stated plainly:** curator bonds are ground
down by repeated slashing, redeemers burn millions of gas per attempt and
receive nothing, the claim queue is bypassed by design and can be permanently
bricked by one unresponsive head, and the broken vaults that caused all of it
remain at the front of the queue afterwards.

---

## 5. Re-walks and bond decay (pre-ruling behaviour)

`cap = bondOf[vault] / SLASH_DIVISOR` reads the **current** bond every call
(`CuratorRegistry.sol:670-672`, `SLASH_DIVISOR = 10` at `:130`) ⇒ **geometric
decay**, `bond_k = bond_0 · 0.9^k`.

| Touches `k` | Bond retained |
|---|---|
| 1 | 90.0% |
| 5 | 59.0% |
| 10 | 34.9% |
| 22 | 9.8% |
| 44 | 0.97% |
| 66 | 0.095% |

Integer division floors it: once `bond < 10` wei, `cap == 0` and `slashed == 0`
— the slash becomes a **no-op that still executes**, still writing
`lastRampReset` (`:692`) and still charging the caller the full call cost.

**Deterrence collapses exactly when it is needed.** The penalty is proportional
to what is *left*, not to the harm caused: a vault that fails a $10M redemption
with a $100k bond loses $10k; after 20 failures it loses ~$1.2k for the same
$10M failure.

### 5.1 Nothing forces exit — verified exhaustively

| Exit mechanism | Exists? | Evidence |
|---|---|---|
| Delisting | ❌ | `isListed[vault]` is only ever set `true` (`CuratorRegistry.sol:395`); never reset anywhere in the file |
| `redemptionExposed` auto-clear | ❌ | written once at listing (`:401`), never rewritten |
| Minimum bond floor | ❌ (pre-R-A) | no `MIN_BOND` constant exists |
| Bucket eviction on bond depletion | ❌ | `_bucketRemove` is driven purely by `realizedRate`; **completely independent of `bondOf`** (`:766-783`) |
| AUM cap enforcement | ❌ | **`aumCap` is never enforced.** It appears only in `beginUnbond`/`completeUnbond` (`:437,460`) and as an invariant floor (`:862`). `setAum` (`:533-543`) has **no cap check**, and `CuratorVault` deposit performs none. |

That last row deserves emphasis. `RedemptionEngine.sol:259-260` justifies asking
vaults for their full pro-rata share by "endogenous liquidity sizing via slash
risk (HP-39)". **There is no enforcement backing that claim** — a vault can
carry unlimited self-reported AUM against zero bond. And `reportedAum` is
self-declared (`setAum`, auth = `msg.sender == vault`), derived from
`totalAssets()` → `_venueAssets()` → `IERC4626(venue).convertToAssets(...)` on a
**curator-chosen venue address with no allowlist** (`_setCap`,
`CuratorVault.sol:1255-1263`, reached via `onlyCurator` `submitCap` at `:1220`).
The pro-rata weight in `_walk` is therefore attacker-controllable.

> Related docstring/code divergence: `MIN_AUM_DISCOVERY_BPS`
> (`CuratorRegistry.sol:138-143`) claims "gaming it then costs ≥3% of exposed TVL
> in bonded capital." It costs **nothing** — `reportedAum` is self-declared and
> unbonded.

**Conclusion (pre-ruling): a permanently-broken vault stays in bucket 0, is
walked first, and is re-slashed forever — a permanent tax on every future
redemption. The owner's framing is correct.**

---

## 6. Reflexivity — **the loop is real, and it runs BACKWARDS**

### 6.1 What slash does *not* do

`slash` does **not** call `_refreshAvoidanceRate`. Verified by reading
`:664-697` in full: it writes `bondOf`, `totalBonded`, transfers CDT, calls
`recordRevenue`, writes `lastRampReset`, asserts. The only three call sites of
`_refreshAvoidanceRate` (`:740,748,755`) are all inside `_recomputeBucket`,
reached only from `recordPayment` (`:525`) and `setAum` (`:541`).

Also: `lastRampReset` is **not an input to `avoidanceRate`.** It feeds
`rampOf` → `bondCurveWad` → `aumCap` only. Since `aumCap` is unenforced (§5.1),
**the ramp reset is currently a no-op penalty.**

So there is **no same-transaction rate reflexivity from slashing.** Good.

### 6.2 The real loop, and its sign

```
wave ─► vaults stop paying ─► realizedRate → 0 ─► migrate to bucket 0
                                                         │
     ┌───────────────────────────────────────────────────┘
     ▼
_refreshAvoidanceRate reads the LOWEST qualifying bucket   (CuratorRegistry.sol:802-834)
     │  AUM-weighted mean of realizedRate over members ≥3% of exposed AUM
     ▼
avoidanceRate → 0
     ▼
Cdp: destination = avoidanceRate, clamped to [min,max], smoothed   (Cdp.sol:4380-4408)
     ▼
every borrower's rate falls to minAdaptiveRate
```

Direction verified: `avoidanceRate()` **is** the destination rate
(`Cdp.sol:4380-4382`), clamped (`:4387-4388`), exponentially smoothed
(`:4398-4405`) into `currentAdaptiveRate[denom]`. Higher avoidance rate ⇒
borrowers pay more. In a wave, the lowest bucket's realized rate → 0, so
**avoidance rate → 0, so borrowers pay LESS.**

**Answer to "is there a feedback loop that amplifies?"** — Not the one you'd
fear. There is no rate *spike*. But the loop is **pro-cyclical in the wrong
direction**: at the exact moment lender liquidity is scarcest, the discovery
mechanism reads "the lowest bucket is paying nothing" and marks the borrower
rate **down** to `minAdaptiveRate`. Cheaper borrowing → more CDT minted → more
redemption demand → more vault stress. Whether this closes into a genuine
amplifier depends on `adjustmentSpeed` and the `minAdaptiveRate` floor, which
bound how fast and how far it can travel — **this is INFERRED, not verified.**

The loop does **not** close on the revenue side: no path routes `Cdp` interest
back into curator-vault `gain`/`realizedRate`. Vault gain is
`totalAssets() − lastSettledAssets` from ERC-4626 share prices
(`CuratorVault.sol:918`), and `declaredRate` is curator-self-declared and
explicitly informational (`CuratorRegistry.sol:545-557`).

> **Bonus:** evicting wiped vaults from `_bucketList` (§8.2) fixes this too — a
> non-serving vault would no longer set the borrower rate. One change, two bugs.

---

## 7. What actually bricks — precise taxonomy

| # | Failure | Contained? | User can retry? | Funds recoverable? | Next caller worse off? |
|---|---|---|---|---|---|
| **a** | single `serveRedemption` reverts | ✅ `try/catch` (`RedemptionEngine.sol:273,283`) | yes | yes | yes — vault stays in bucket 0 |
| **b** | whole `redeem()` OOGs | n/a — whole tx reverts | yes, with more gas | **yes, fully** — the `safeTransferFrom` at `:148` is rolled back | no |
| **c** | `slash` reverts in the catch on 1/64 gas | ❌ **NOT CONTAINED** | yes, with more gas | yes (tx reverts) | no |
| **d** | walk completes serving 0 | ✅ | yes | yes, via `cancelClaim` | yes — bonds decayed, nothing served |
| **e** | head claim permanently unfillable | ❌ **NOT CONTAINED** | **no** | **no, for juniors** | **yes — queue bricked forever** |

### 7.1 (c) is a live latent bug

`registry.slash(...)` is called **unwrapped** inside both the success branch
(`:280`) and the catch branch (`:285`). If it reverts, `_walk` reverts, and the
whole `redeem()` reverts.

The `try` at `:273` has **no `{gas: …}` cap**, so the vault receives 63/64 of
remaining gas under EIP-150. If it consumes all of it, the engine retains 1/64.
Slash needs ~60–75k. So the slash succeeds only while
`remaining_gas / 64 ≳ 70k`, i.e. `remaining_gas ≳ 4.5M`. **Deep in a 32-vault
walk, that condition fails** and the entire redemption reverts — a gas-griefing
DoS available to any single misbehaving vault.

`slash`'s own revert surfaces are otherwise well-controlled: the
`servedAssetDenom == 0` case deliberately skips `recordRevenue` rather than
reverting (`:679-688`, "slashing liveness is sacred"), and `recordRevenue`'s
only realistic reverts are `NotAuthorized` (a deploy-wiring failure, warned at
`:661-663`) and `ZeroAmount` (`RevenueDistributor.sol:471-477`).

**Adding `{gas: FIXED}` to the try at `:273` is correct independently of every
ruling below.**

### 7.2 (e) is the systemic one

See §4.1. No expiry, no third-party cancel, no admin override.

---

## 8. The rulings: floor, exclusion, and redeemer-paid slashing

### 8.1 The floor alone makes the wave regime **worse** — confirmed

The owner's reasoning is verified by code:

- `_walk` filters on `redemptionExposed` (`:243,254`) and `totalAum == 0`
  (`:245`). **There is no bond check anywhere in the walk.**
- `aumCap = BASE_CAP + bonded/curve` with `BASE_CAP = 100_000e18`
  (`CuratorRegistry.sol:99,479-485`) — **bond-free**. And unenforced anyway (§5.1).

So under R-A alone, a wiped vault becomes a **free failure**: still in bucket 0,
still walked first, still consuming ~450k gas per redemption, with a 100k CDT
notional cap and **zero remaining stake**. At least a bonded vault pays for its
failures. **Confirmed: floor-without-exclusion is a regression for waves.**

### 8.2 Q1 — does floor + exclusion converge? **Yes, and here is the rate**

Let `k*` = touches until the bond crosses the floor and is wiped:
`k* = ⌈ln(f) / ln(0.9)⌉` where `f` = floor as a fraction of starting bond.

Each vault is touched at most `k* + 1` times, then leaves the set. With `N`
correlated failures and ≤32 touches per walk:

**walks-to-clean ≈ `N · (k* + 1) / 32`**

| Floor `f` | `k*` | N=20 | N=50 | N=200 |
|---|---|---|---|---|
| 1% of bond | 44 | 28 walks | 71 walks | 282 walks |
| 10% | 22 | 14 | 35 | 138 |
| 25% | 14 | 10 | 24 | 94 |
| 50% | 7 | 5 | 13 | 50 |
| 100% (first failure terminal) | 1 | **2** | **4** | **13** |

**The key structural insight:** the floor's real job is *not* the terminal wipe
— it is setting `k*`, **the number of failures a broken vault is allowed to
inflict before it is removed.** Convergence time is linear in `k*`, and `k*` is
set entirely by the floor. The floor is a "how many strikes" dial wearing a
"how much punishment" costume.

**This has a sharp consequence.** Coupling the exclusion trigger to bond
exhaustion means the redeemers who eat the full `N · k*` failing walks are the
*early* ones — exactly the people already harmed by the wave — while the benefit
accrues to whoever redeems afterwards. The floor does nothing for the first
`k*` rounds.

> **Therefore: consider decoupling the exclusion trigger from the slash
> schedule.** Exclusion on a *failure count* (or a single hard failure, with
> re-entry by re-bonding) gives `k* = 1`-like convergence independently of how
> punitive the floor is. Bond-exhaustion-as-trigger is the wrong coupling. This
> is offered for ruling, not adopted — see Q1 in §9.

### 8.3 Q2 — where to check exclusion

| Option | Cost per walk | Verdict |
|---|---|---|
| In `_walk` (engine reads `bondOf`/`walkEligible`) | +1 **external staticcall + cold SLOAD per member per walk** (~4.7k), added to the **healthy** path too | ❌ taxes the common case |
| Filter in `bucketMembers` | 1 SLOAD per member, **inside** the owning contract (no cross-contract call), and *shrinks* the returned arrays so the engine's decode **and** the `totalAum` pre-pass both shrink | ⚠️ correct but still O(n) per walk |
| Overload `redemptionExposed` | — | ❌ **reject.** It is also the `_refreshAvoidanceRate` discovery filter (`:820`) and the `_totalExposedAum` accumulator basis (`:537`). Overloading it silently corrupts rate discovery and AUM bookkeeping. |
| **Evict from `_bucketList` at slash time** | **zero** — the vault is simply not in the set | ✅ **cheapest correct place** |

**Recommendation: mutate membership at slash-time (O(1), paid once by the
failing event) rather than filter at read-time (O(n), paid by every redeemer
forever).**

The machinery already exists and is already correct: `_bucketRemove`
(`:766-783`) handles swap-and-pop **and** `_minNonEmptyBucket` hint maintenance.
Re-entry is also already implemented — `_recomputeBucket` re-adds any vault with
`inBucketSet == false` (`:735-741`). The only new logic needed is:

1. on terminal wipe: `_bucketRemove(bucketIndexOf[v], v); inBucketSet[v] = false;`
2. gate re-entry on **re-bonding**, not on a dust payment — i.e. `_recomputeBucket`
   must refuse to re-add a zero-bond vault, and `postBond` (`:416-427`) becomes
   the re-entry trigger.

Without (2), a wiped vault re-enters bucket 0 on its next `setAum` — which the
vault itself calls on every deposit/withdraw. **This is the trap to avoid.**

### 8.4 Q3 — does exclusion strand anything? **No, if done right**

| Path | Depends on registry state? | Line |
|---|---|---|
| `CuratorVault.deposit` / `withdraw` / `redeem` (own depositors) | **No gating.** The only registry touch is the AUM sync, itself guarded by `if (registry.isListed(...))` | `CuratorVault.sol:819,828,1833` |
| `settleProtocolPayment` | → `registry.recordPayment`, which requires **`isListed[vault]`** | `CuratorVault.sol:915`; `CuratorRegistry.sol:513-514` |
| `postBond` (re-entry) | requires `isListed[vault]` | `CuratorRegistry.sol:417` |

✅ **A walk-excluded vault still serves its own depositors and is not frozen** —
exclusion is from the redemption *assignment* only, as required.

🔴 **But: exclusion MUST NOT be implemented as `isListed = false`.** That would
brick both `recordPayment` and `postBond` — i.e. it would destroy the vault's
only routes back into good standing, converting exclusion into a permanent,
unappealable death sentence. Bucket eviction (§8.3) does not touch `isListed`
and is therefore the safe shape.

### 8.5 Q4 — setting the floor (tradeoff only; not picked)

| Basis | `k*` behaviour | Pro | Con |
|---|---|---|---|
| **Absolute CDT** (e.g. 1,000 CDT) | `k*` varies with bond size: a 10M-bond vault needs `k* = 87`; a 5k-bond vault needs 15 | simplest; no new storage | 🔴 **the largest, most systemically dangerous vaults take the LONGEST to exclude** — backwards |
| **Fraction of `BASE_CAP`** (100k CDT) | same size-dependence, anchored to the bond-free cap | economically meaningful: "if your bond can't cover X% of the free cap, you shouldn't be assigned redemptions" | same backwards size-dependence |
| **Fraction of initial / high-water bond** | `k* = ⌈ln(f)/ln(0.9)⌉`, **constant across all vault sizes** | 🟢 the only basis giving **uniform, predictable convergence time** — the property §8.2 actually needs | needs a new high-water SSTORE, plus a policy answer for what resets it (`postBond`? `completeUnbond`?) |

The uniformity property is the one that answers "does a wave converge in bounded
time". A size-dependent floor makes the answer "it depends which vaults broke".

### 8.6 Q5 — floor + redeemer-paid slashing is **FARMABLE. Say it plainly: yes.**

Today there is no bounty: proceeds go to the distributor
(`CuratorRegistry.sol:677`). Under R-B, **the final slash on a wounded vault
pays the entire remaining bond to whoever triggers it.** That is a jackpot with
an attacker-controlled trigger.

The redeemer controls all three inputs:

| Input | Control | Line |
|---|---|---|
| `cdtAmount` → sizes `take` via pro-rata `bucketNeed` | full | `RedemptionEngine.sol:142,247,263` |
| `maxVaults` | full | `:142,224` |
| **forwarded gas** | full — **the `try` has no `{gas:}` cap** | `:273` |

**Attack A — oversize the ask.** `share = bucketNeed · aum_i / totalAum` where
`bucketNeed = remaining`. Pick `cdtAmount` large enough that `take` exceeds what
the target can serve; it under-serves; you collect. **The capital is not at
risk**: unserved CDT becomes a claim and `cancelClaim` refunds it in full
(`:203-208`). **Cost is gas; payoff is the bond.**

**Attack B — gas-starve a *healthy* vault into failure.** Because `:273`
forwards 63/64 of remaining gas with no cap, an attacker can tune the tx gas so
the vault burns its 63/64 inside `_pullForWithdraw`'s 10-venue loop and OOGs,
while the engine retains just over the ~70k the slash needs. Concretely: forward
≈3.9M so the vault gets ≈3.84M and the engine keeps ≈61k. **A solvent,
well-behaved vault is made to fail on demand, and the attacker takes its entire
remaining bond.** This is binary-searchable off-chain.

Attack B exists **only** if slash proceeds go to the redeemer. Under the current
distributor routing it is pure griefing with no payoff.

Mitigations to weigh (presented, not picked):
1. **`{gas: FIXED}` on the try at `:273`** — kills Attack B and fixes §7.1.
   Correct regardless of every other ruling.
2. **Bounded bounty**: pay the redeemer `min(k · gasCost, x% of slashed)`, send
   the remainder — especially the terminal wipe — to the distributor. Removes
   the jackpot while still compensating the gas.
3. **Never pay the terminal wipe to the redeemer.** Pay only the proportional
   `min(shortfall, bond/10)` leg; route the terminal remainder to the
   distributor. Keeps the incentive to crank without creating a kill-bounty.

---

## 9. Self-limiting factors — the even-handed side

Mechanisms that **already** contain a wave. These are real; do not over-build.

| Mechanism | Effect | Line |
|---|---|---|
| `try/catch` around `serveRedemption` | one reverting vault cannot DoS the walk | `RedemptionEngine.sol:273,283` |
| **G2 no-leak-on-under-serve** | the vault pulls `cdtKeep = min(usdcServed, cdtIn)` — **CDT is never lost to a vault that did not serve**. This is the single most important safety property here and it is correctly implemented. | `CuratorVault.sol:1107-1113` |
| `_withdrawFromVenue` try/catch + zero-probe early return | one dead venue never blocks the other nine | `CuratorVault.sol:1923,1927,1930-1932` |
| `MAX_QUEUE_LENGTH = 10` | per-vault venue loop is hard-bounded | `CuratorVault.sol:159` |
| `totalAum == 0` ⇒ skip bucket | a bucket of zero-AUM vaults is skipped **without burning walk budget** | `RedemptionEngine.sol:245` |
| `MAX_BUCKET_INDEX = 2000` | caps `_maxSeenBucket`; without it a dust-AUM vault maps to ~1e27 and permanently OOGs every walk (Bug08) | `CuratorRegistry.sol:120-127` |
| `MIN_AUM_DISCOVERY_BPS = 300` | a dust vault cannot alone set the borrower rate | `CuratorRegistry.sol:138-143,811,822` |
| avoidance-rate **hold-last** | an empty/dust discovery set leaves the rate untouched rather than zeroing it | `CuratorRegistry.sol:800-804,833` |
| `avoidanceRate()` is a **stored read that never reverts** | a sick registry cannot brick `Cdp` accrual | `CuratorRegistry.sol:620-625` |
| Rate **exponential smoothing** | no instantaneous rate flip from a destination shock | `Cdp.sol:4391-4405` |
| `minAdaptiveRate` clamp | bounds how far the §6.2 pro-cyclical loop can travel | `Cdp.sol:4387` |
| `cancelClaim` (G3) | CDT is **never permanently locked** for the claim's own lender | `RedemptionEngine.sol:197-211` |
| `_assertSolvent` tripwire | engine CDT balance must always cover `claimedCdt`; a ledger-bypassing drain reverts immediately | `RedemptionEngine.sol:297-300` |
| `maxVaults` caller-supplied | a redeemer can cap their own gas exposure… | `RedemptionEngine.sol:142,224` |
| `pokeRank` permissionless | anyone can refresh stale rankings before a walk | `CuratorRegistry.sol:631-634` |
| `slash` never reverts on unset denom | slashing liveness preserved over revenue attribution | `CuratorRegistry.sol:679-688` |

**Two of these are weaker than they look:**

- `maxVaults` only ever **lowers** the cap (`cap = min(maxVaults, MAX_WALK)`,
  `:224`). There is **no way to skip buckets or start higher** — the walk always
  begins at `lowestNonEmptyBucket`. **A redeemer cannot route around bucket 0.**
- `MAX_WALK` bounds service attempts, **not gas** (§2.3).

---

## 10. Verified vs inferred

### Verified — read directly from source
- Bucket-0 population (fresh + non-paying), `list()` → bucket 0, `realizedRate == 0` ⇒ bucket 0.
- Ascending walk order from `lowestNonEmptyBucket`.
- `totalAum` pre-pass and empty-bucket scan are **not** bounded by `MAX_WALK`.
- `serveRedemption` returns partial rather than reverting; `_withdrawFromVenue` swallows venue reverts.
- G2 `cdtKeep = min(usdcServed, cdtIn)`.
- Strict FIFO `fulfillClaim`; lender-only `cancelClaim`; no expiry / third-party cancel / admin override.
- `redeem()` serves the caller ahead of all queued claims.
- Geometric slash decay on **current** bond; `SLASH_DIVISOR = 10`.
- No delisting, no `MIN_BOND`, `redemptionExposed` written once, bucket membership independent of `bondOf`.
- **`aumCap` is never enforced** on `setAum` or deposit.
- `slash` does **not** touch `avoidanceRate`; `lastRampReset` feeds only `aumCap`.
- `avoidanceRate` → `Cdp` destination → clamp → smooth; **higher ⇒ borrowers pay more**.
- `slash` proceeds → `RevenueDistributor` (R-B not yet in code).
- `recordRevenue` is O(1) bookkeeping; only realistic reverts are `NotAuthorized` / `ZeroAmount`.
- `slash` is called **unwrapped** in both walk branches; the `try` has **no `{gas:}` cap**.
- Vault creation and listing are permissionless, uncapped, unbonded, unrated.
- Venue addresses are curator-chosen with **no allowlist**.
- Depositor withdraw/deposit paths do not depend on registry listing.

### Inferred — reasoned, not measured
- **All gas figures in §3.2.** `forge` was not run (another agent owns the build lane). Orders of magnitude only; the *ordering* of costs is structural, but the numbers need measurement.
- The ~4.5M-gas threshold in §7.1 follows from the 1/64 rule plus an estimated slash cost; the threshold is real, its exact value is not.
- Attack B's exact gas tuning (§8.6) is not empirically validated — the mechanism is sound, the numbers are illustrative.
- §6.2's pro-cyclical loop is directionally verified but whether it **amplifies** depends on `adjustmentSpeed` and `minAdaptiveRate`, which were not analysed.
- Convergence tables in §8.2 assume every touch lands the full 10% cap and every walk uses all 32 slots — an optimistic bound (real convergence is slower).
- Whether a curator-controlled fake ERC-4626 venue can inflate `totalAssets()` arbitrarily was inferred from the absence of a venue allowlist, not from an end-to-end trace.

### Test coverage — **the wave regime is untested**
`test/RedemptionEngine.t.sol`, `test/RedemptionEngineIntegration.t.sol`.
Every slashing test uses exactly one vault; every `slashCalls()` assertion checks
0 or 1, never ≥2 (`test/RedemptionEngine.t.sol:229,258,271,283`).

| Scenario | Covered? |
|---|---|
| >1 vault failing in the same walk | ❌ **none** |
| A claim that stays permanently unfillable | ❌ **none** (seniority tests show a senior blocking a junior, not an un-fillable head) |
| Repeated slashing of the same vault | ❌ **none** (`test_RealRedemption_SlashCappedAtTenPercentOfBond` tests a single incident) |
| Gas exhaustion / OOG in the walk | ❌ **none** |

> **Every conclusion in this memo about wave behaviour is derived from code
> reading, not from a passing or failing test.** The correlated-failure regime
> has no test coverage whatsoever.

---

## 11. What I think this implies *(opinion — separated deliberately)*

1. The queue is **not a queue**. It is a penalty box that the spot lane bypasses.
   Until `redeem()` either respects claim seniority or claims gain a genuine
   priority right to returning liquidity, the rational move is always to cancel
   and re-redeem — and that behaviour *is* the wave's damage mechanism.
2. Exclusion is the missing primitive, and it should be triggered by **failure**,
   not by **bond exhaustion**. Tying it to the slash schedule means the system
   only heals after it has already been maximally harmed.
3. `{gas: FIXED}` at `RedemptionEngine.sol:273` should ship regardless of
   everything else. It is a latent DoS today and becomes a theft vector under R-B.
4. Paying the terminal wipe to the redeemer creates a bounty to *finish off*
   vaults, and the trigger is attacker-controlled in three independent ways.
   Compensating gas and paying a jackpot are different designs.
5. `aumCap` being unenforced quietly invalidates the "endogenous liquidity
   sizing" justification for asking vaults for their full pro-rata share.

---

## 12. Ruling questions

**Q1 — Exclusion trigger: bond exhaustion, or failure count?**
Bond-exhaustion couples convergence time to the slash schedule: `N·(k*+1)/32`
walks, all paid by the earliest (most-harmed) redeemers. A failure-count trigger
(or single-hard-failure + re-bond re-entry) converges in ~`N/32` walks
regardless of how punitive the floor is. **Which trigger?**

**Q2 — Floor basis: absolute CDT, fraction of `BASE_CAP`, or fraction of
high-water bond?** Only the last gives convergence time independent of vault
size; the first two make the largest vaults the slowest to evict (§8.5).

**Q3 — Does the terminal wipe go to the redeemer?** Under R-B combined with
R-A this is farmable two ways, one of which (gas-starvation, §8.6 Attack B)
works against **healthy** vaults. Options: full bounty / bounded bounty
(`min(k·gasCost, x%)`) / proportional-leg-only with the terminal remainder to the
distributor.

**Q4 — Does the claim queue get an escape hatch?** Today one unresponsive head
lender bricks every junior claim permanently — no expiry, no third-party cancel,
no admin path (§4.1). Options: expiry-then-permissionless-cancel / anyone-can-cancel-
after-T / keep FIFO but let `redeem()` serve the head claim first.

**Q5 — Is `aumCap` meant to be enforced?** It is currently advisory
(§5.1), which removes the stated economic basis for asking a vault for its full
pro-rata share. Enforce it on `setAum`/deposit, or drop the HP-39 justification
from `RedemptionEngine.sol:259-260`?

---

*Analysis performed read-only. No contract, test, or spec was modified.
No `forge` invocation was made.*
