# Stress Actor Matrix — who feels each level, what it costs them, what they do next

**Date:** 2026-09-07
**Branch:** `feat/coverage-containment-curatorvault`
**Status:** 🔴 **NOT RATIFIED** — analysis only. No contract, test, script or spec
was modified. No `forge` invocation was made. Every design option below is
presented for an owner ruling, not adopted.

> **The owner's request, verbatim:** *"The most important thing for us to map is
> how each party experiences each level of stress: lender, borrower and curator."*

Upstream authority, in precedence order:

1. `AGENT_BOARD.md` (worktree `carry-spine-risk-review`) — rulings T1–T17, R18.
2. `docs/CS3-CONTAINMENT-DESIGN.md` — rulings C1–C6, and §12.3 (the F3 flow-ledger
   tradeoff), which this memo re-opens on a point of fact.
3. `docs/REDEMPTION-WAVE-FAILURE-ANALYSIS.md` — the correlated-failure regime.

Everything analysed to date has been mechanism-level: gas, reverts, slashes. That
says *what breaks*. This memo says *who feels it* and — the only column that
matters — **whether their rational response dampens the stress or amplifies it.**

---

## 0. The headline, before the tables

Three results, in order of how much they should change the design:

**H1 — The owner's premise on the borrower's rate is now half-false, and the
surviving half points the other way.** The prompt assumed *"coverage reads fail
under stress ⇒ coverage 0 ⇒ borrower charged the FULL rate exactly when their
deployment is impaired."* As of the F3 ruling (`CS3-CONTAINMENT-DESIGN.md:389-470`,
shipped 2026-09-07) that is no longer how it works. `coverageOf` is now **one
SLOAD of `depositPrincipal[user]`** (`contracts/vaults/CuratorVault.sol:1468-1470`)
— it does not touch a venue, cannot fail on venue illiquidity, and does not fall
when the venue's assets evaporate. **Coverage is not fragile under stress. It is
STICKY under stress.** The borrower keeps zero-rated debt against capital that no
longer exists. That is an error on the FREE side and it was accepted knowingly
(`CuratorVault.sol:1443-1456`) — *conditional on a compensating control that does
not exist.* See H2.

**H2 — The compensating control the F3 ruling depends on was never implemented.**
`CuratorVault.sol:1453` and `CS3-CONTAINMENT-DESIGN.md:459-462` both assert: *"a
listed vault that cannot serve a redemption is slashed and loses
`redemptionExposed`, which breaks the C2 conjunction and kills the coverage
predicate outright at the next accrual."* Grep-verified across `contracts/`:
`redemptionExposed[...]` is assigned in **exactly one place**, at listing
(`contracts/CuratorRegistry.sol:401`). `slash()` (`CuratorRegistry.sol:664-697`)
never touches it. `isListed[...]` is likewise set true at
`CuratorRegistry.sol:395` and **never set false anywhere**. The redemption test
*is* run, the vault *is* slashed, and the coverage predicate
(`DeploymentVaultFactory.canonicalVenue`, `:284-298`) **does not notice**. The
same fact is independently recorded in the wave analysis
(`REDEMPTION-WAVE-FAILURE-ANALYSIS.md:32-38`). So the free-side error has **no
detector at all**, and the only way to revoke coverage is a manual owner
`unregisterCanonicalCoverageVault` (`DeploymentVaultFactory.sol:248-251`).

**H3 — "Lender" is two actors with opposite exposures, and collapsing them hides
the design's central asymmetry.** The CDT holder redeeming and the CuratorVault
depositor supplying capital share no state, no contract surface, and no risk. The
depositor is **insulated from slashing by construction** and experiences a
redemption as **turnover, not loss** — both confirmed below. In a crisis the
depositor is calm, the redeemer is desperate, and the curator is the only party
actually bleeding. Everything downstream follows from that.

---

## 1. STEP 1 — The actors, defined from the code

There are **four**, not three — and a fifth the design assumes into existence
without paying for.

| # | Actor | Contract surfaces they touch | Where their money actually sits | What they are exposed to |
|---|---|---|---|---|
| **A1** | **Redeemer** — CDT holder exercising redemption | `RedemptionEngine.redeem` `:142-164`, `fulfillClaim` `:170-191`, `cancelClaim` `:197-211` | CDT in their wallet → on a partial serve, held by the engine as `claimedCdt` `:159` against a `Claim` struct `:79-83` | Redemption **availability** and gas. Not to venue solvency. |
| **A2** | **Vault depositor** — supplies capital to a `CuratorVault` for ERC-4626 shares | `CuratorVault.deposit/mint` (`_deposit` `:696-707`), `withdraw/redeem` (`:797`, `:806` → `_withdraw` `:716-737`) | Pro-rata share of `totalAssets()` = `idleLedger` + `cdtBufferLedger` + `_venueTotal()` (`:675-676`, state `:338,:349`) | **Venue solvency.** Not to the curator's bond, not to the peg. |
| **A3** | **Borrower** — CDP position with a coverage-claimed deployment | `Cdp.borrow/repay/accrue` (`accrue` permissionless `:2364`); *and, as a consequence,* `CuratorVault` as a depositor | Debt segments in `Cdp` **plus** `depositPrincipal[owner]` inside the CuratorVault (`CuratorVault.sol:1470`) | Their rate, their coverage stamp, and venue solvency — **they are A2 as well.** |
| **A4** | **Curator** — runs the vault, posted the bond | `CuratorRegistry.postBond` `:416-427`, `beginUnbond` `:433-447`, `completeUnbond` `:451-476`, `declareRate` `:549`; `CuratorVault.declareCuratorFee` `:1016-1027`, `declareProtocolRate` `:1006-1009`, `settleProtocolPayment` `:893-997` | **CDT bond held segregated by the registry** (`bondOf[vault]`, `:675`) + a claim on future `curatorFeeWad` of realized gain (`CuratorVault.sol:393`) | The bond (slashable), the fee stream, and their own reputation/AUM. **Not** the depositors' principal. |
| **A5** | **Keeper** — *assumed, never funded* | `pokeRank` `:631`, `pokeVenueProbe` (`DeploymentVaultBase.sol:800`), `emergencyDivest` (`:762`), `applyCuratorFee` `:1030`, `settleProtocolPayment` `:893`, `rebalanceBuffer` `:1154`, `fulfillClaim` `:170` | Nothing. | Nothing — **and is paid nothing.** Grep-verified: no fee, tip, or bounty exists on any of these paths. |

### 1.1 The A1/A2 split is itself a finding

| | **A1 Redeemer (CDT holder)** | **A2 Depositor (vault LP)** |
|---|---|---|
| Claim is on | the system's aggregate redemption capacity | one specific vault's assets |
| Hurt by venue loss? | **No** — the shortfall is a curator slash, they keep their CDT (`RedemptionEngine.sol:279-287`, `cancelClaim` `:197-211`) | **Yes** — directly, through share price |
| Hurt by curator slash? | No | **No** — see §3 |
| Hurt by redemption? | n/a | **No** — par swap, see §3 |
| Wants, in a crisis | assets *out* of the vault, now | to be first in the withdraw queue |
| Priority rule between them | **none exists** | **none exists** |

Calling both "the lender" would predict they behave alike in a crisis. They do
the opposite: the redeemer is forced into a high-gas retry loop, the depositor
faces an ordinary bank-run first-mover race, and **they compete for the same
`idleLedger`.**

### 1.2 A3 is A2 — the overlap nobody has priced

A borrower with a coverage-claimed deployment holds `depositPrincipal` in the
same vault they are exposed to as a depositor. Their exit path
(`CuratorVault._withdraw` `:716-737` → `_debitPrincipalProRata` `:1731-1743`,
called at `:733`) **destroys their own coverage as a side effect** — the same
SLOAD that pays their rate discount. So A3 cannot run on the vault without
simultaneously switching their own interest bill on. That coupling is a genuine
dampener (§6) and the only one in the system that was designed on purpose.

---

## 2. STEP 2 — Stress levels, anchored to code thresholds

| Level | Definition | The line that defines it |
|---|---|---|
| **L0** | Buffer covers redemptions, venues liquid. | `_refillBuffer` `CuratorVault.sol:748-759` maintains `idle+cdtBuffer ≥ totalAssets×bufferTargetWad` |
| **L1** | **Buffer drained — and this is the DEPLOYED state, not a stress state.** `bufferTargetWad == 0` at every production site ⇒ `_refillBuffer` is a hard no-op on every withdraw, and `rebalanceBuffer` sweeps 100% of `cdtBufferLedger` back into venues. Venues still liquid. | `script/DeployFullSystem.s.sol:778` (Containment Coverage Vault) and `:986` (Rotation Strategist Vault), both `bufferTargetWad: 0`; no-op path `CuratorVault.sol:747-759`; sweep `:1154-1187` |
| **L2** | ≥1 venue cannot pay. `_withdrawFromVenue` try/catch swallows (`CuratorVault.sol:1901,1923,1930-1932`); `serveRedemption` returns `got < take`; **first slash.** | `RedemptionEngine.sol:279-282` → `CuratorRegistry.slash` `:664-697`, cap `bond/SLASH_DIVISOR`, `SLASH_DIVISOR = 10` (`:130`) |
| **L3** | Correlated. Many vaults stop paying ⇒ `realizedRate → 0` ⇒ they migrate into bucket 0 ⇒ **the walk visits them first, by design**; bond exhausted (`slash` returns 0 once `bondOf == 0`); `avoidanceRate → 0`. | walk order `RedemptionEngine.sol:228-234`; bucket keying `CuratorRegistry.sol:404,564`; `_refreshAvoidanceRate` `:802-834` |
| **L4** | Redemption effectively unavailable: every walk serves ≈0, claims accumulate, FIFO head-of-line block, cancel-and-re-redeem churn. | `fulfillClaim` reverts unless `claimId == nextSeniorClaim` `:176`; churn doctrine `:54-57` |

**Note on L1.** The system does not *degrade into* L1 under stress. It **ships in
L1.** Every conclusion below about "the buffer absorbs the first wave" is
therefore unavailable to us: there is no buffer. L0 is a test-fixture state only
(`test/CuratorVaultFactory.t.sol:57`, `test/RuleVaultFactory.t.sol:128`,
`test/RealCuratorRevenueWiring.t.sol:66,196` set `1e17`; the production script
does not).

---

## 3. Dynamic 2 — Is the depositor insulated? **Yes, on both counts. Verified.**

**Slashing: the depositor is untouched.** `slash()` lives entirely in
`CuratorRegistry.sol:664-696` and mutates only `bondOf[vault]` (`:675`),
`totalBonded` (`:676`), and transfers the registry's own segregated CDT to
`revenueDistributor` (`:677`). It never calls into `CuratorVault`, never touches
`totalAssets()`, `idleLedger`, `cdtBufferLedger`, `_venueTotal()`, or
`totalSupply()`. The bond is CDT posted by the curator via `postBond`
(`:416-427`) and held by the registry, not by the vault. **Share price is
invariant across a slash.**

**Being redeemed against: turnover, not loss.** `serveRedemption`
(`CuratorVault.sol:1062-1105`) delivers the asset out and pulls CDT in at 1:1
with `cdtKeep = min(usdcServed, cdtIn)` (`:1084`) — the vault cannot lose CDT to
a serve it did not make. `lastSettledAssets` moves only by the peg mismatch
(`:1091-1101`, "Profit-neutral baseline"). Module docstring `:121` states it
directly: *"serveRedemption = in-place swap, position not closed."* This confirms
the R18 claim and the board's `WHY R18 HITS US AND NOT LIQUITY V2` §Difference 1:
in Liquity V2 redemption destroys the leveraged position the borrower was paying
to keep, so the queue bottom is painful; here the vault surrenders assets and
receives CDT at par, **so the queue bottom is comfortable and someone will always
sit in it.**

**The asymmetry this creates, stated plainly:**

| Event | Depositor | Curator |
|---|---|---|
| Venue illiquid, redemption under-served | **no P&L** | bond −10% (`SLASH_DIVISOR=10`), `lastRampReset` reset `:692` |
| Repeated shortfalls | **no P&L** | bond → 0 |
| Venue takes a *realized* loss | share price falls | fee base falls |
| Venue takes an *unrealized* loss | **invisible** (no mark, `:1468-1470`) | invisible |

The depositor is calm in a crisis. The curator bleeds first, alone, and — see §5
— cannot leave.

---

## 4. Dynamic 1 — The borrower's rate under stress. **THE most important cell.**

The two forces do not act on the same number, and one of them cannot reach
existing debt at all.

### 4.1 Force 1 — coverage. It is a live, retroactive, 0↔1 switch on realized interest.

`Cdp._accruePosition` STEP 1b, `contracts/Cdp.sol:4207-4219` (read directly):

```
covNow = _positionCoverage(p)                       // Cdp.sol:4155-4173
cov    = min(covNow, p.coveredAtLastAccrual)        // :4209  — errors land on CHARGE
gross  = cov >= principalDebt ? 0                   // :4212
                              : gross·(principalDebt − cov)/principalDebt   // :4214
p.coveredAtLastAccrual = covNow                     // :4218  (inside `gross>0` only)
```

Every path that makes `_positionCoverage` contribute zero:

| # | Path | Line | **Fires under market stress?** |
|---|---|---|---|
| Z1 | `deploymentVaultFactory` unset | `Cdp.sol:4157` | no (wiring) |
| Z2 | stamp not held by this position (`venueCoverageClaimedBy`) | `:4161` | no |
| Z3 | `canonicalVenue` false | `:4162-4163` | **only via owner action — see §4.2** |
| Z4 | `canonicalVenue` reverts / OOG under `VENUE_VIEW_GAS_LIMIT = 150_000` (`:209`) | `:4164-4166` | no (pure storage reads, `DeploymentVaultFactory.sol:284-298`) |
| Z5 | `coverageOf` reverts / OOG | `:4167-4171` | **no — it is 1 SLOAD, 3,138 gas measured** (`CS3-CONTAINMENT-DESIGN.md:435-437`) |
| Z6 | vault's reentrancy guard entered ⇒ returns 0 | `CuratorVault.sol:1469` | **yes, but only inside a vault call — mitigated by declaring the poke ahead of `nonReentrant`, `:797-813`** |
| Z7 | `depositPrincipal[user] == 0` | `:1468-1470` | only after an exit |
| Z8 | principal debited pro-rata on the borrower's own withdraw/redeem | `:1731-1743`, called `:733` | **yes — borrower's own choice** |
| Z9 | principal debited by LE recall (`repayUserDebt`, pre-fee `valueSpent`, R3) | `:1562-1634` | **yes — outside the borrower's control** |
| Z10 | owner `unregisterCanonicalCoverageVault` | `DeploymentVaultFactory.sol:248-251` | manual |
| Z11 | registry unwired / `isListed` false / `redemptionExposed` false | `DeploymentVaultFactory.sol:284-298` | **NEVER — neither flag is ever set false (§0/H2)** |
| Z12 | owner deregisters the venue pointer | `Cdp.sol:2773-2775` | manual |

**Verdict on Force 1: it does not fire on market stress.** After F3, coverage
survives venue illiquidity, venue insolvency, failed redemptions, slashes, and
probe failures. It falls only on (a) the borrower's own exit, (b) a liquidation
recall, or (c) a manual owner revocation. The premise that stress zeroes coverage
was true of the *mark-based* `coverageOf` that F3 deleted; it is not true of the
flow ledger that replaced it.

**Two ratchets that still bite, when it does fire:**

- **The two-window ratchet.** `p.coveredAtLastAccrual = covNow` at `:4218`
  executes only inside `if (gross > 0 && principalDebt > 0)` (`:4207`). A single
  zero-coverage accrual stamps `0`; the *next* window then computes
  `cov = min(covNow_recovered, 0) = 0` and is **also** charged in full. Restoring
  coverage costs **two** full-rate windows, not one. Verified by direct read.
- **The unbounded retroactive gap.** `elapsed = block.timestamp − p.lastAccrued`
  (`Cdp.sol:4181`) has no ceiling, and `covNow` is sampled **at settlement**, not
  through the window. If coverage is 0 when someone finally pokes, the *entire*
  gap is billed uncovered — including the sub-period in which coverage was
  intact. There is **no per-accrual rate-change limiter** anywhere in
  `_accruePosition` (`:4175-4250`).

### 4.2 Force 2 — the avoidance rate. Real, but it cannot reach existing debt.

Chain: `CuratorRegistry._refreshAvoidanceRate` (`:802-834`) → `avoidanceRate()`
view (`:623-625`) → `Cdp._refreshAdaptiveRate` (`:4373-4410`) →
`currentAdaptiveRate[denom]` → `_positionEffectiveRate` (`:4309-4345`) →
`CdpInternal.computeBorrowRate` (`:402-419`) → **`newSeg.rate` stamped at
`Cdp.sol:1592`.**

`avoidanceRate()` is a **full replacement of the destination**, not a floor or a
delta (`Cdp.sol:4380-4382`), clamped to `[minAdaptiveRate, maxAdaptiveRate]`
(`:4387-4388`) and exponentially smoothed (`:4398-4405`).

**The decisive fact: `_accruePosition` never re-reads `currentAdaptiveRate`.**
The rate is a stamp taken at segment creation (`Cdp.sol:1592`), and
`_positionEffectiveRateView` (`Cdp.sol:4274-4300`) — the function that *would*
re-read it — has zero call sites (grep-verified dead code). So a collapsing
avoidance rate **cannot lower the bill on debt the borrower already has.** It
only prices *new* borrows.

Speed asymmetry, from the deploy defaults `minAdaptiveRate=0`,
`maxAdaptiveRate=1e18`, `adjustmentSpeed=1e18`, `baseInterestRate=1e16`
(`Cdp.sol:878-888`) and the smoother at `CdpInternal.sol:564-605`:

| Direction | Bound | Consequence |
|---|---|---|
| **Down** | `errAbs = (current−dest)/current ≤ 1e18` always (dest ≥ 0) ⇒ `multiplier ≥ e^{−Δt}` | at most ≈ **−0.27%/day relative**, ≈ −63% over a full year |
| **Up** | `errAbs` unbounded, `exponent` capped at 1.0 (`:591`) | up to **≈2.67× in a single refresh** |

`minAdaptiveRate = 0` at deploy: **there is no floor stopping the adaptive rate
from reaching 0.** (`computeBorrowRate` maps *exactly* 0 back to
`baseInterestRate` at `CdpInternal.sol:412`, but any nonzero dust passes through.)

### 4.3 The net — symbolic, in the code's own variables

Over window `Δt`, `P = Σ seg.amount` across both pools (`Cdp.sol:4190-4193`),
`d = systemDiscounts.getDiscountFor(owner)`:

```
gross   = Σᵢ segᵢ.amount · segᵢ.rate · Δt / (1e18 · YEAR)     // MembraneMath.accrueInterest, Cdp.sol:4264
cov     = min(_positionCoverage(p), p.coveredAtLastAccrual)   // :4208-4209
gross'  = cov ≥ P ? 0 : gross·(P−cov)/P                       // :4211-4215
charged = gross'·(1e18 − d)/1e18                              // :4228
```

Borrower with debt `D`, fully covered at L0, stamped rate `r₀`:

| State | Charged over Δt |
|---|---|
| coverage intact, avoidance normal | **0** |
| coverage 0, avoidance normal | `D·r₀·Δt/YEAR·(1−d)` |
| coverage 0, avoidance **collapsed** | `D·r₀·Δt/YEAR·(1−d)` — **identical.** `r₀` is a stamp. |
| coverage intact, avoidance collapsed | **0** |

They are **not two scalings of one rate.** Coverage is a multiplicative
`(P−cov)/P` on *realized interest of existing debt*, live at every accrual, range
1.0→0. Avoidance sets the rate of *future segments only*, through a smoother
capped at ~1/e per year downward.

### 4.4 **VERDICT: PRO-CYCLICAL, but not by the mechanism the owner feared.**

- **On existing deployed debt:** neither force fires. Coverage holds (§4.1),
  avoidance cannot reach the stamp (§4.2). The borrower's bill under L2–L4 is
  **still zero.** The rate is not marked *up* at peak stress — it stays at zero
  against impaired capital.
- **On new debt:** `avoidanceRate → 0` marks new borrows **down** toward
  `minAdaptiveRate = 0` at exactly the moment liquidity is scarcest. The wave
  analysis records the same direction and sign
  (`REDEMPTION-WAVE-FAILURE-ANALYSIS.md:308-340`): *"at the exact moment lender
  liquidity is scarcest, the historical discovery mechanism read 'the lowest
  bucket is paying nothing' and marked the borrower rate down."* Owner rulings
  T1/T2 later deleted that trailing-decay mechanism; current discovery samples
  the weighted cheapest 9% by declared APR.
- **Net:** at L3, the marginal cost of new leverage falls toward zero **and** the
  cost of existing deployed leverage is already zero **and** nothing revokes
  coverage. Every price signal the borrower sees says *borrow more, stay
  deployed.* That is pro-cyclical on both legs, and it is worse than the
  "punished at the wrong moment" story in the prompt, because a borrower punished
  at the wrong moment at least deleverages. **This borrower levers up.**
- The one force that *does* mark a borrower up under stress fires on **Z9, the
  liquidation recall** — i.e. on the borrower who is already being liquidated,
  retroactively over an unbounded unpoked window, for two windows. See §7.

---

## 5. Dynamic 3 — The curator death spiral

**The spiral exists in shape, and the arrest is partial and accidental.**

| Step | Mechanism | Line |
|---|---|---|
| 1. Shortfall | `got < take` | `RedemptionEngine.sol:279-282` |
| 2. Slash | `slashed = min(failedAmount, bond/10)` | `CuratorRegistry.sol:671-672`, `SLASH_DIVISOR=10` `:130` |
| 3. Ramp reset | `lastRampReset[vault] = now` — "HP-29: any slash resets the ramp" | `:692` |
| 4. Rate drops | vault stops paying ⇒ `realizedRate → 0` ⇒ **migrates to bucket 0** | `:404,:564` |
| 5. **Walked first** | walk starts at `lowestNonEmptyBucket`, ascending | `RedemptionEngine.sol:228-234` |
| 6. → step 1 | more shortfalls, on the vault least able to serve | — |

**What arrests it — and it is not reassuring:**

- **The slash is bounded per incident** at 10% of bond, and reaches **zero once
  the bond is zero** (`min(failedAmount, bond/10)` evaluates to 0 at `bond == 0`).
  The spiral terminates by the curator **running out of skin**, not by the vault
  recovering. Past that point the vault is a permanent zero-cost gas sink at the
  head of every future walk.
- **The ramp reset is currently a no-op penalty.** `lastRampReset` feeds
  `rampOf → bondCurveWad → aumCap` only (`:489-501`), and the wave analysis
  records `aumCap` as unenforced
  (`REDEMPTION-WAVE-FAILURE-ANALYSIS.md:298-306`, board ruling Q5 open). Constants
  for the record: `RAMP_DURATION_S = 90 days` (`:109`), `BOND_CURVE_START_WAD =
  20e16` → `BOND_CURVE_FLOOR_WAD = 5e16` (`:103,:106`), `BASE_CAP = 100_000e18`
  bond-free (`:99`).
- **There is no venue skip-list / 12h cooldown in this worktree.** Grep-verified
  negative across `contracts/`: no `12 hours`, `43200`, `skipVenue`,
  `venueSkipUntil`, `cooldown`, `quarantine`. That mechanism is **ruled but
  unshipped**, living on `feat/redemption-resilience`
  (`AGENT_BOARD.md:2296-2313`). The nearest shipped analogue is
  `DIVEST_TRIGGER_WINDOW = 24 hours` (`DeploymentVaultBase.sol:84`) gating
  permissionless `emergencyDivest` (`:762-768`) after a continuously-failing
  probe (`_noteProbeFailure` `:791-796`, `pokeVenueProbe` `:800-808`) — a 24h
  *abandon-the-venue* escalation, not a retry cooldown. **The premise that the
  skip-list shrinks the curator's liquidity further does not apply to this
  branch, and should be re-examined when it lands.**

**Exit mid-stress: BLOCKED. This is the finding in §5.**

`beginUnbond` (`CuratorRegistry.sol:433-447`) is vault-only (`:434`), declares a
lower `newCap`, and sets `readyTime = now + WINDDOWN_DELAY_S`, `WINDDOWN_DELAY_S
= 7 days` (`:112`, `:440`). `completeUnbond` (`:451-476`) reverts on **both**:

1. `block.timestamp < readyTime` (`:454`) — the 7-day timer; **and**
2. `reportedAum[vault] > newCap` (`:455`) — **the AUM must actually be wound
   down.**

Condition 2 is the trap. Winding AUM down means pulling capital out of venues —
which is precisely what is impossible at L2–L4. **A curator whose venues are
illiquid cannot reduce AUM, therefore cannot complete unbond, therefore cannot
retrieve the bond that is being slashed 10% at a time.** There is no override, no
emergency path, and no expiry. The rational response is in §6/AMP-4.

---

## 6. STEP 3 — THE MATRIX

Legend for column (d): **⊖ DAMPEN** · **○ NEUTRAL** · **⊕ AMPLIFY** ·
**⊕⊕ STRONG AMPLIFY**

### A1 — REDEEMER (CDT holder)

| L | (a) Observes | (b) Costs | (c) Rational next move | (d) |
|---|---|---|---|---|
| L0 | full serve | gas only | redeem when CDT < peg | ⊖ arbitrage restores peg |
| L1 | full serve, but every unit comes from a live venue walk (no buffer) — `_refillBuffer` no-op `:747-759` | higher gas per unit | same | ○ |
| L2 | partial fill; a `Claim` opened for the remainder `:156-161`; **no fee, no compensation** | gas for the whole failed walk; CDT locked in the claim | **cancel and re-redeem** — the engine serves a fresh caller immediately rather than diverting to the queue (`:54-57`) | **⊕⊕** churn: each retry re-walks bucket 0 and re-slashes |
| L3 | walk serves ≈0; bucket-0 corpses consume the budget first `:228-234` | gas rises super-linearly; nothing recovered | retry harder, raise gas price, or exit CDT on the open market | **⊕⊕** peg pressure + gas spiral |
| L4 | serves 0; senior claim un-cranked bricks all juniors `:176` | full loss of optionality; CDT held by engine | `cancelClaim` `:197-211` and sell CDT | ⊕ peg break |

**Gas incidence (Dynamic 4).** The redeemer pays for everything and captures
almost none of it:

| Call | Payer | Beneficiary | Payer captures? |
|---|---|---|---|
| `redeem` walking 32 vaults, serving little | redeemer | redeemer (partially) | partial — pays full walk cost on a near-zero fill |
| **`slash` inside the walk** (`:280`,`:285`) | **the redeemer**, in their own tx | `RevenueDistributor` (`CuratorRegistry.sol:677`) | **NOTHING.** Explicit in the module docstring `RedemptionEngine.sol:31-32`. |
| `fulfillClaim` (permissionless `:170`) | any caller | the claim's `lender` | **nothing**, if cranked by a third party |
| `cancelClaim` (`:201`, self-only) | the lender | same address | yes |
| `pokeRank`, `pokeVenueProbe`, `emergencyDivest`, `applyCuratorFee`, `settleProtocolPayment`, `rebalanceBuffer` | any caller | vault / registry / depositors / curator / protocol | **nothing — grep-verified, no reward exists on any of them** |

**The redeemer is the protocol's unpaid enforcement arm.** They pay the gas to
discover and punish a failing vault, and the punishment is routed to the
`RevenueDistributor`. Every additional vault the walk discovers to be broken
makes their own transaction more expensive and their fill no better.

**And the walk's gas is not bounded by `MAX_WALK`.** `MAX_WALK = 32`
(`RedemptionEngine.sol:73`) caps `cap` at `:224`, but `walked` is incremented
only inside the per-member serve loop (`:288`) or the zero-take branch (`:267`).
The outer bucket loop `continue`s at `:237` (`nMembers == 0`) and `:245`
(`totalAum == 0`) **without touching `walked`** — each iteration still costing an
external `registry.bucketMembers(b)` call at `:235`. The real ceiling on the
bucket scan is `MAX_BUCKET_INDEX = 2000` (`CuratorRegistry.sol:127`). This
matches §2.3 of the wave analysis. Per-vault, `serveRedemption` is called with
**no gas specifier** (`:273`), and inside the vault `_pullForWithdraw`
(`CuratorVault.sol:1842-1851`) walks up to `MAX_QUEUE_LENGTH = 10` venues
(`:159`), each `_withdrawFromVenue` also uncapped (`:1901`, docstring `:1859`:
*"No gas cap: the walk must not false-fail"*).

### A2 — VAULT DEPOSITOR

| L | (a) Observes | (b) Costs | (c) Rational next move | (d) |
|---|---|---|---|---|
| L0 | share price rises with carry | — | hold | ⊖ |
| L1 | unchanged; `withdraw` pulls live from venues | slightly worse withdraw gas | hold | ○ |
| L2 | **share price unchanged** (slash is off-balance-sheet, §3; serve is par turnover) — the vault looks *fine* | **nothing yet** | **withdraw first**, because `idleLedger` is drained first-come | **⊕** classic first-mover run on idle liquidity |
| L3 | `withdraw` reverts or partially fails as venues fail; unrealized loss still **invisible** (`:1468-1470`) | realized loss crystallises only on exit | race for whatever idle exists; compete directly with A1 redeemers | **⊕⊕** run + no priority rule between A1 and A2 |
| L4 | cannot exit | full venue loss, unmarked | wait, or sell shares OTC at a discount | ○ (nothing left to accelerate) |

**Depositors are the calmest actor in the system until L3, and their calm is
manufactured by the absence of a mark.** They do not see the loss and they do not
eat the slash. The design's own docstring (`CuratorVault.sol:1443-1456`) accepted
this on the strength of a detector that does not exist (§0/H2).

### A3 — BORROWER (coverage-claimed deployment)

| L | (a) Observes | (b) Costs | (c) Rational next move | (d) |
|---|---|---|---|---|
| L0 | zero-rated debt | 0 | stay deployed | ⊖ |
| L1 | zero-rated debt | 0 | stay deployed | ○ |
| L2 | **zero-rated debt, unchanged.** Coverage is a `depositPrincipal` SLOAD and does not notice the venue failing (Z5, Z11) | **0** | **stay deployed AND borrow more** — new segments price off a falling `avoidanceRate` `:4380-4382` | **⊕⊕** free existing leverage + cheapening new leverage, at peak stress |
| L3 | still zero-rated; new borrows price toward `minAdaptiveRate = 0` (`Cdp.sol:878-888`) | 0 | maximise deployed debt | **⊕⊕** the single largest amplifier in the matrix |
| L3′ | **if** they try to exit the vault: `_debitPrincipalProRata` `:1731-1743` kills their own coverage (Z8) ⇒ rate turns on, retroactively over the unpoked window (`:4181`), for **two** windows (`:4209`,`:4218`) | full-rate interest on the whole gap | **do not exit** | **⊖ the one deliberate dampener** — but it dampens by locking capital in, which is A2's problem |
| L4 | LE recall fires: `repayUserDebt` cuts principal by **pre-fee** `valueSpent` (R3, `:1562-1634`) ⇒ Z9 | rate on, retroactive, two windows, on a position already being liquidated | nothing available | ⊕ procyclical on the liquidated borrower specifically |

### A4 — CURATOR

| L | (a) Observes | (b) Costs | (c) Rational next move | (d) |
|---|---|---|---|---|
| L0 | fee accrues on realized gain (`settleProtocolPayment` `:893-997`, protocol paid first `:917-934`) | — | grow AUM | ⊖ |
| L1 | same | — | grow AUM | ○ |
| L2 | first slash: −10% of bond `:671-672`; ramp reset `:692`; **no gain ⇒ fee 0 and `owedProtocol` arrears accrue `:939`** | bond, fee, and a growing protocol debt | **stop declaring rate** (nothing forces payment) | **⊕** but `realizedRate → 0` drops them into bucket 0 ⇒ **walked first** `:228-234` ⇒ more slashes |
| L3 | bond draining 10% per incident; `beginUnbond` started but `completeUnbond` reverts on `reportedAum > newCap` `:455` | bond → 0 over ~k incidents; capital trapped | **abandon the address**: let the bond go to zero, list a fresh vault at `BASE_CAP = 100_000e18` (`:99`) with **no bond** | **⊕⊕** the dead vault stays listed forever (`isListed` never false, `:395`) at the head of every future walk |
| L4 | vault is a zero-bond zero-liquidity corpse | nothing left to lose | ignore it; it costs them nothing | **⊕⊕** permanent gas tax on every future redeemer |

**The curator's L3 move is the R18 "queue shield" in its most degenerate form.**
The board established that sitting at the queue head is *comfortable* here
(par exchange, `AGENT_BOARD.md:1029-1054`) where in Liquity V2 it is *painful*.
A wiped curator at the head of bucket 0 is the shield with the marginal cost of
shielding driven to literally zero — no bond left to slash, no fee to forgo.
**φ (T9/T13/T16/T17) prices the shield for a solvent vault; it does not exist yet
on this branch, and it is unclear it would price a vault that has already been
zeroed.** Flagging that as an open interaction, not a claim.

### A5 — KEEPER

| L | Reality |
|---|---|
| all | Six permissionless cranks exist, all load-bearing at L2–L4, **none pays anything.** At L3 gas prices, the keeper is precisely the actor who stops showing up — which is why the retroactive-gap charge (§4.1) lands on borrowers at the worst possible moment, and why `fulfillClaim` sits un-cranked and bricks the FIFO. **The design's liveness assumptions are unfunded.** |

---

## 7. STEP 4a — Amplifying cells, ranked by severity

| # | Cell | Mechanism | Severity | Why it amplifies |
|---|---|---|---|---|
| **AMP-1** | **A3 × L2–L4** — borrower keeps zero-rated debt and is offered cheaper new debt | Coverage is a `depositPrincipal` SLOAD (`CuratorVault.sol:1468-1470`) that ignores venue failure; `redemptionExposed`/`isListed` are never revoked (`CuratorRegistry.sol:395,401`) so the C2 conjunction never breaks; `avoidanceRate → 0` marks new borrows down (`Cdp.sol:4380-4382`, `minAdaptiveRate = 0` `:878-888`) | **CRITICAL** | Every price signal at peak stress says *lever up*. Free existing leverage **and** cheapening marginal leverage, with no detector on either. |
| **AMP-2** | **A1 × L2–L4** — cancel-and-re-redeem churn | `redeem` serves a fresh caller ahead of the FIFO queue (`RedemptionEngine.sol:54-57,151`); `cancelClaim` is free (`:197-211`); `fulfillClaim` is FIFO-gated (`:176`) with no keeper reward | **HIGH** | Waiting is strictly dominated. Every retry re-walks bucket 0 (unbounded by `MAX_WALK`, `:237,:245`) and re-triggers slashes the redeemer pays for and does not receive. Cost rises super-linearly while fills do not. |
| **AMP-3** | **A4 × L3** — curator abandons the address | `slash → 0` once `bondOf == 0` (`:671-672`); `BASE_CAP = 100_000e18` bond-free (`:99`); nothing ever sets `isListed = false` (`:395`) | **HIGH** | Exit is free for the curator and permanent for everyone else: the corpse stays first in the walk order forever. Confirms the board's BREAK 1 ("they won't bond bc they don't need to"). |
| **AMP-4** | **A4 × L2–L3** — curator stops paying to conserve liquidity | `realizedRate → 0` ⇒ bucket 0 ⇒ walked first (`:228-234`, `:404,:564`) | **HIGH** | **The queue punishes conservation.** The vault that reduces its declared rate to survive is the one the engine drains first. The self-preserving move and the system-preserving move point in opposite directions. |
| **AMP-5** | **A2 × L2–L3** — depositor run on `idleLedger` | slash invisible to share price (§3); no mark on unrealized loss (`:1468-1470`); `_refillBuffer` no-op at `bufferTargetWad = 0` (`script/DeployFullSystem.s.sol:778,986`) | **MEDIUM-HIGH** | First-mover advantage on a shrinking idle pool, and depositors compete head-on with redeemers for it **with no priority rule between them.** |
| **AMP-6** | **A5 × L3–L4** — keepers stop cranking | no reward on any of the six permissionless paths (grep-verified) | **MEDIUM** | Withdrawal of the unpaid actor is what converts a partial-serve regime (L2) into a bricked one (L4), and what makes the retroactive-gap charge maximal. |

---

## 8. STEP 4b — Cells where an actor is punished for something outside their control

| Actor | Punishment | Line | Outside their control because |
|---|---|---|---|
| **Borrower** | Entire unpoked gap billed at the terminal coverage state | `Cdp.sol:4181` (no elapsed cap), `covNow` sampled at settlement `:4208` | Poking is permissionless (`:2364`) and **unpaid** — nobody's job |
| **Borrower** | **Two** full-rate windows to recover from one zero-coverage accrual | `:4209` (min) + `:4218` (stamp inside `gross>0`) | The second window is charged on coverage that has already returned |
| **Borrower being liquidated** | `depositPrincipal` cut by **pre-fee** `valueSpent` ⇒ coverage falls further than the value actually recovered | `CuratorVault.sol:1562-1634` (R3) | The Transmuter usage fee is not theirs to avoid. *(Note: this was a deliberate hardening — the alternative left principal inflated and coverage erring FREE. Recorded here as incidence, not as a defect.)* |
| **Depositor** | Their vault is walked first because the **curator** stopped declaring a rate | `RedemptionEngine.sol:228-234`, `CuratorRegistry.sol:404,564` | Bucket position is keyed on `realizedRate` alone — never on bond, never on failure history |
| **Redeemer** | Pays gas to slash a vault; proceeds go to `RevenueDistributor` | `RedemptionEngine.sol:31-32,280,285` → `CuratorRegistry.sol:677` | They are the enforcement mechanism and are not the beneficiary |
| **Junior claimants** | Permanently bricked behind an unresponsive senior claim | `RedemptionEngine.sol:176` | A stranger's inaction; no expiry, no third-party cancel, no admin path |
| **Curator** | Cannot retrieve bond while venues are illiquid | `CuratorRegistry.sol:454,455` | Winding AUM below `newCap` requires the exact liquidity that L2–L4 denies |
| **Curator** | Slashed for a venue failure their `try/catch` correctly routed around | `RedemptionEngine.sol:279-282` (slash on shortfall, cause-blind) | Shortfall is measured on the outcome, not on conduct |

---

## 9. STEP 4c — Where incentives CONFLICT, and what arbitrates

| # | Conflict | The two sides | Arbitrated by |
|---|---|---|---|
| **C-I** | Redeemer vs curator | Redeemer wants assets out now; curator wants to not be slashed for a venue's illiquidity | `slash` fires cause-blind on shortfall (`:279-282`), proceeds to `RevenueDistributor`. **Neither party's cost is compensated by the other.** Board Q3 open. |
| **C-II** | **Redeemer vs depositor** — *the unarbitrated one* | Both draw on the same `idleLedger`: A1 through `serveRedemption → _pullForWithdraw` (`CuratorVault.sol:1074,1842-1851`), A2 through `_withdraw` (`:716-737`) | **NOTHING.** No priority rule, no reservation, no buffer (`bufferTargetWad = 0`). Arbitrated purely by block ordering and gas price. This is the cleanest unmanaged conflict in the system. |
| **C-III** | Borrower vs the system's liquidity | The borrower's zero rate requires their capital to *stay* in the vault (Z8); system liveness requires that capital to be withdrawable | Only the LE recall path (ruling C5, `CuratorVault.sol:1562-1634`). The borrower is structurally the **stickiest** depositor precisely when stickiness is most harmful. |
| **C-IV** | Curator vs protocol | Both are paid only from realized gain; under stress gain is 0 | `settleProtocolPayment` pays **protocol first** (`:917-934`, HP-30) and defers the remainder to `owedProtocol` arrears (`:939-947`, R11). Genuinely arbitrated — the one conflict with a rule. Curator can still front-run a storm by raising `curatorFeeWad` through the 7-day gate (`CURATOR_FEE_GATE_S = 7 days`, `:403`, `:1016-1027`). |
| **C-V** | Keeper vs everyone | Six cranks that everyone needs and nobody pays for | **NOTHING.** No reward exists on any path (grep-verified negative). |
| **C-VI** | Curator vs curator (queue position) | Under R18, sitting at the queue head shields everyone behind you at a cost that is *comfortable* here and *painful* in Liquity V2 (`AGENT_BOARD.md:1029-1054`) | **NOTHING on this branch.** φ (T16/T17 — linear `swapFee × (1 − o_v/a)`, ≥50bp, routed to the Transmuter) is ruled but unshipped. |

---

## 10. Verified vs inferred

### Verified — read directly from source in this worktree

- `coverageOf(user) { if (_reentrancyGuardEntered()) return 0; return depositPrincipal[user]; }` — `CuratorVault.sol:1468-1470`. Read personally.
- The accepted free-side tradeoff and its stated compensating control — `CuratorVault.sol:1443-1456`. Read personally.
- `redemptionExposed[...]` assigned **only** at `CuratorRegistry.sol:401`; `isListed[...] = true` only at `:395`; **neither ever set false anywhere in `contracts/`.** Grep-verified personally.
- `canonicalVenue` = `canonicalCoverageVault ∧ isListed ∧ redemptionExposed`, all failures ⇒ false — `DeploymentVaultFactory.sol:284-298`. Read personally.
- STEP 1b coverage arithmetic, the `min()`, and `p.coveredAtLastAccrual = covNow` nested inside `if (gross > 0 && principalDebt > 0)` — `Cdp.sol:4207-4219`. Read personally; the two-window ratchet follows directly.
- `_positionCoverage` with `VENUE_VIEW_GAS_LIMIT` try/catch on both legs — `Cdp.sol:4155-4173`. Read personally.
- Segment rate is a stamp at borrow time — `Cdp.sol:1585-1596`. Read personally.
- The `_walk` bucket loop `continue`s at `:237`/`:245` without incrementing `walked` — `RedemptionEngine.sol:228-250`. Read personally.
- `bufferTargetWad: 0` at `script/DeployFullSystem.s.sol:778` and `:986`; no other production `CuratorVault` deploy site.
- Slash touches only `bondOf`/`totalBonded`/transfer — `CuratorRegistry.sol:664-696`. Depositor state untouched.
- `completeUnbond` double gate: `readyTime` (`:454`) **and** `reportedAum > newCap` (`:455`); `WINDDOWN_DELAY_S = 7 days` (`:112`).
- `SLASH_DIVISOR = 10` (`:130`), `BASE_CAP = 100_000e18` (`:99`), `RAMP_DURATION_S = 90 days` (`:109`), `MAX_WALK = 32` (`RedemptionEngine.sol:73`), `MAX_BUCKET_INDEX = 2000` (`CuratorRegistry.sol:127`), `MAX_QUEUE_LENGTH = 10` (`CuratorVault.sol:159`), `CURATOR_FEE_GATE_S = 7 days` (`:403`), `VENUE_VIEW_GAS_LIMIT = 150_000` (`Cdp.sol:209`), `DIVEST_TRIGGER_WINDOW = 24 hours` (`DeploymentVaultBase.sol:84`).
- **No venue skip-list / 12h cooldown exists in `contracts/` on this branch.** Grep-verified negative.
- **No redemption fee exists.** Grep-verified negative across `RedemptionEngine.sol` and `serveRedemption`; the swap is 1:1 at peg (`CuratorVault.sol:1084,1089`). No Liquity-style dynamic base rate.
- **No keeper reward exists** on `pokeRank`, `pokeVenueProbe`, `emergencyDivest`, `applyCuratorFee`, `settleProtocolPayment`, `rebalanceBuffer`, `fulfillClaim`. Grep-verified negative.
- Deploy defaults `minAdaptiveRate = 0`, `maxAdaptiveRate = 1e18`, `adjustmentSpeed = 1e18`, `baseInterestRate = 1e16` — `Cdp.sol:878-888`.

### Inferred — reasoned, not measured

- **The ~0.27%/day downward / ~2.67× upward asymmetry** in the adaptive-rate smoother is arithmetic on the deploy defaults and `CdpInternal.sol:564-605`, **not a measured figure**. Governance can retune `adjustmentSpeed`/`minAdaptiveRate` (`Cdp.sol:4507-4520`).
- **`_positionEffectiveRateView` (`Cdp.sol:4274-4300`) is dead code** — grep-verified zero call sites in `contracts/` only; test harnesses not swept.
- **Worst-case walk gas** (32 vaults × 10 venues × uncapped inner calls) follows from the absence of any gas specifier at `RedemptionEngine.sol:273` and `CuratorVault.sol:1901`, plus standard EVM all-but-1/64 forwarding. **Not profiled.**
- **AMP-2's "super-linear" cost shape** is carried over from `REDEMPTION-WAVE-FAILURE-ANALYSIS.md:151-174`, which itself flags its cost table as inferred. Not re-derived here.
- **Whether AMP-1 closes into a genuine leverage spiral** depends on how much new borrowing capacity exists at L3 (`CapController`, LTV limits) — **not analysed in this pass.** The direction of the signal is verified; the magnitude is not.
- Board rulings T1–T17/R18 and their simulator numbers (φ ≥50bp, 5%-cohort collapse threshold, `a` 0.395% → 1.223%) are quoted from `AGENT_BOARD.md`; **the simulator was not re-run.**

### What would settle the open magnitudes

| Question | What settles it |
|---|---|
| Does AMP-1 actually produce more leverage, or is it capped elsewhere first? | An invariant/fuzz run over `CapController` + LTV headroom at `avoidanceRate → minAdaptiveRate`, measuring realized new debt at L3 vs L0. The wave regime is recorded as **untested** (`REDEMPTION-WAVE-FAILURE-ANALYSIS.md:601-618`). |
| How expensive is the AMP-2 churn loop, really? | A gas profile of `redeem` against N bucket-0 corpses, sweeping N — the bucket-scan cost at `:235` is the term that is not bounded by `MAX_WALK`. |
| How many slashes until a curator abandons (AMP-3)? | `k* = ceil(log(bond_min/bond_0)/log(0.9))` is trivially computable, but the *decision* threshold depends on the value of the vault's future fee stream, which is not a code quantity. |
| Does the C-II race actually bind? | A test that runs `withdraw` and `serveRedemption` against the same `idleLedger` in one block. |

---

## 11. STEP 4d — The ruling questions

**RQ1 — Implement the revocation control, or retract the F3 ruling's premise.**
`CuratorVault.sol:1453` and `CS3-CONTAINMENT-DESIGN.md:459-462` both state that a
vault which cannot serve a redemption *loses `redemptionExposed`*. It does not
(`CuratorRegistry.sol:401` is the only write; `slash` `:664-697` never touches
it). The free-side coverage error was accepted **on the strength of this
detector.** Options: (a) have `slash` clear `redemptionExposed` — cheap, and it
simultaneously evicts the vault from `_refreshAvoidanceRate`'s discovery set
(`:820`) and from the walk's AUM basis (`RedemptionEngine.sol:243,254`), fixing
AMP-1, AMP-3, AMP-4 and the §6.2 pro-cyclical loop in one change; (b) a
failure-count or bond-exhaustion trigger (board Q1); (c) accept the free-side
error explicitly and say so in the docstring, deleting the claim that a detector
exists. **Doing nothing is not one of the options** — the code currently asserts
a control it does not have.

**RQ2 — Should the borrower's rate be a function of coverage *at accrual* or
coverage *through the window*?** Today `covNow` is sampled at settlement and the
entire unpoked gap is billed at that terminal state (`Cdp.sol:4181,4208`), and
the `:4218` stamp placement costs **two** windows to recover from one. Both
punish the borrower for the absence of an unpaid keeper (A5). Options: cap
`elapsed`; move the `coveredAtLastAccrual` write outside the `gross > 0` guard;
or fund the poke.

**RQ3 — Should a slashed vault keep its position at the HEAD of the redemption
walk?** The queue is keyed on `realizedRate` alone (`CuratorRegistry.sol:404,564`),
so the vault that stops paying to conserve liquidity is drained first (AMP-4),
and a zero-bond corpse taxes every future redeemer forever (AMP-3). This is the
same eviction the wave analysis proposes in its §8.2 and notes fixes two bugs at
once.

**RQ4 — Does the slash go to the redeemer who paid for it?** Today the redeemer
funds discovery and enforcement and the `RevenueDistributor` collects
(`RedemptionEngine.sol:31-32` → `CuratorRegistry.sol:677`). Board Q3 flags the
full-bounty variant as farmable. Options: full bounty / bounded bounty
`min(k·gasCost, x%)` / proportional-leg-only with the remainder to the
distributor. **Any of them is better than the current "pay to punish, receive
nothing."**

**RQ5 — Is `completeUnbond`'s AUM precondition (`CuratorRegistry.sol:455`)
correct under stress, or does it manufacture zombie curators?** It requires the
curator to produce exactly the liquidity that L2–L4 denies, so the bond is
trapped while being slashed 10% at a time — which makes abandon-the-address
(AMP-3) the dominant strategy and directly undercuts the bond's purpose. Options:
a time-only escape after a long delay; allow unbond with a haircut; or accept
zombies and say so.

**RQ6 (lower, but cheap) — should `bufferTargetWad` ship at 0?** Both production
vaults do (`script/DeployFullSystem.s.sol:778,986`), which means the deployed
system has no cushion, `rebalanceBuffer` sweeps every CDT received from a serve
straight back into venues (`CuratorVault.sol:1154-1187`), and the A1-vs-A2
liquidity race (C-II) has nothing to arbitrate over. A nonzero target is the only
mechanism in the codebase that would reserve anything.

---

*Analysis performed read-only. No contract, test, script or spec was modified.
No `forge` invocation was made. All `file:line` references are against worktree
`gallant-euclid-90ad6d`, branch `feat/coverage-containment-curatorvault`, as of
2026-09-07.*
