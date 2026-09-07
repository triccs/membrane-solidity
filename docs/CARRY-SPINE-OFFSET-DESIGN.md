# Carry-Spine CS-3: Redemption-Tested Coverage — Design Memo

**Date:** 2026-09-06 · **Repo:** membrane-solidity (`docs/carry-spine-risk-review`)
**Scope:** how deployed debt earns its zero rate **permissionlessly**, without
ruining avoidance-rate discovery and without putting carry traders into silent
negative carry. Supersedes the R1 mechanism slot in
`docs/CARRY-SPINE-RISK-REVIEW.md`.

> ## ⛔ DO NOT BUILD — two load-bearing arguments in this memo are FALSE
>
> Owner red-team, 2026-09-06, both confirmed against the code. See
> `AGENT_BOARD.md` for the full write-up.
>
> 1. **The bond/slash penalty is a no-op.** §6 A8 claims a ~77.5% capacity cut
>    and a 90-day recovery. That only bites vaults that BONDED. `BASE_CAP =
>    100_000e18` is granted free and unbonded (`CuratorRegistry.sol:99,479-485`),
>    and `slashed = min(failedAmount, bondOf/SLASH_DIVISOR)` is **zero** at
>    `bondOf == 0` (`:670-676`). An attacker never bonds, takes the free tier,
>    and rotates to a fresh vault for gas. Every tooth in this memo bites only
>    honest participants.
> 2. **"A served redemption is capital permanently leaving" is wrong economics.**
>    It is a par exchange — the vault surrenders assets and receives CDT of
>    ~equal value. Real cost is the depeg spread, not the notional. So the
>    freshness test (§3.2, §4, §6 A7) proves momentary liquidity ACCESS, which is
>    purchasable atomically, not ownership. An attacker who is both the vault and
>    the venue supplies the assets on demand from borrowed capital.
>
> Still standing: the impossibility result (§2), the containment rule (§3.1), the
> no-reset rule (§3.1.1), and R13 as necessary-but-insufficient (§7). Research
> lanes in `docs/redteam/` are open against the questions this raises.

**This is a memo only. No contract was written.** Every diff below is a
PROPOSAL, not applied. The hardening branch `fix/carry-spine-recall-principal`
(R3/R4/R11/R12) is separate work and is not gated on this memo.

## Provenance

| Date | Ruling | Where |
|---|---|---|
| 2026-09-06 | "Zero rate on deployments needs to be permissionless." | `CARRY-SPINE-RISK-REVIEW.md` §R1 |
| 2026-09-06 | Withdraw-now challenges REJECTED — "venues aren't always gonna be liquid, that's why we had the bond setup." Do not re-propose. | §R1 addendum |
| 2026-09-06 | Payment-offset is the R1 model; discovery must not peg to its own output. | §R1 addendum |
| 2026-09-06 | Architecture correction: price-makers and offset-claimers **share** the CuratorVault class ⇒ capital-type discovery split is LOAD-BEARING. | §R1 addendum |
| 2026-09-06 (later) | **Goal restated:** permissionless deployment vaults, no ruin incentives for the avoidance rate, and "the carry trade experience is positive carry or a closed position." | this memo |
| 2026-09-06 (later) | **Deployments go INSIDE the redemption-exposed set** (not a parallel immune system, not offset-only). | this memo §3 |
| 2026-09-06 (later) | **Coverage lapses if untested** — zero-rate requires a fresh pass, not presumed innocence. Sizing left open. | this memo §4 |
| 2026-09-06 (later) | **Containment:** "to play DVs inside CuratorVaults, it has to be impossible to deposit from them outside of the CVs" — DVs are venue positions of a listed CV, never listed themselves. | §3.1 C1, §6 O7 |
| 2026-09-06 (later) | **Attack A7** (owner): "an adversary can bring capital back into the venue every month to continue getting a free loan." | §3.2, §6 A7 |
| 2026-09-06 (later) | **Attack A8** (owner): "if they ever get hit with a rate boost after failing a redemption they'll just fully repay and redeploy." | §3.1.1, §6 A8 |

The last three rulings **supersede** the earlier instruction that wrapper
payments must never enter `CuratorRegistry` buckets. They must now enter the
*bucket* (it is the ladder rung), while staying out of the *discovery weight*.
§5 draws that line precisely. Newest dated ruling wins (house precedence rule 3).

---

## Verdict

**Possible, and mostly already built.** The immune system this needs exists and
is merged — it sits one layer up, at the CuratorVault/RedemptionEngine boundary,
and it is bonded, objective, and governance-free. The deployment layer is not
missing a mechanism; it is *outside* the one that exists. CS-3 is therefore
scoped as **admission to an existing subsystem plus one new rule**, not a new
subsystem.

| Property the owner required | Delivered by | Mechanism |
|---|---|---|
| Permissionless venue eligibility | YES | Bond + list; no owner allowlist, no voters, no discretion |
| No ruin of the avoidance rate | YES | Rung uses full AUM; discovery weight excludes coverage-claimed principal (§5) |
| Positive carry or a closed position | YES | Zero charge while tested; on lapse the rate snaps up **forward-only**, which is the closure signal |
| No governance | YES | The test is a redemption; the penalty is `slash()`; neither has a human in the loop |

---

## 1. The three findings that set the shape

### 1.1 The immune system already exists, with teeth

`RedemptionEngine._walk` already detects and punishes a failed redemption. It
does not revert; it slashes and continues:

```solidity
RedemptionEngine.sol:273   try ICuratorVault(vault).serveRedemption(take, take, lender) returns (uint256 got)
RedemptionEngine.sol:277       remaining -= got;
RedemptionEngine.sol:279   if (got < take) {
RedemptionEngine.sol:280       registry.slash(vault, take - got);
RedemptionEngine.sol:281       emit VaultSlashed(vault, take - got, slashed);
RedemptionEngine.sol:288   ++walked;
```

`slash()` debits `bondOf[vault]` and resets `lastRampReset[vault]`
(`CuratorRegistry.sol:670-696`). This is bond + objective test + automatic
penalty with **zero governance** — the Disco-style "bonded decision makers"
shape, minus the deciders. Adding bonded voters on top would be strictly worse:
it reintroduces a curated set, capital-weighted, frozen at renounce.

### 1.2 The ladder is already sorted by the right quantity, in the right direction

The rung is trailing **settled** payments over AUM, and the walk takes the
lowest payers first:

- `realizedRate(vault)` = annualized trailing settled CDT payments ÷ reported
  AUM (`CuratorRegistry.sol:559-571`), explicitly *not* the vault's
  self-declared rate (`:546-547`).
- `bucketOf(vault) = realizedRate(vault) / BUCKET_WIDTH_WAD`
  (`CuratorRegistry.sol:577-580`), `BUCKET_WIDTH_WAD = 5e15` = **0.5%**
  (`:118`).
- The walk is "lowest realized-rate first" (`RedemptionEngine.sol:217-218`);
  within a bucket, pro-rata by AUM (`:240,263-264`).

**Consequence, and it is the load-bearing one:** a free-riding venue that pays
nothing sits in bucket 0 and is therefore redeemed **first, on every
redemption**. The test is aimed at the free-rider by construction. An earlier
draft of this review argued the opposite — that a faker would sit at the bottom
of the queue and never be reached. That was backwards and is withdrawn.

### 1.3 The deployment layer is outside the tested set

Confirmed, three ways:

- `CuratorRegistry.list()` gates membership on
  `IFactoryView(vaultFactory).isFactoryVault(vault)`
  (`CuratorRegistry.sol:392`), and the deploy-conformance block pins
  `vaultFactory` to the **CuratorVaultFactory** instance
  (`script/DeployFullSystem.s.sol:1141`).
- `DeploymentVaultFactory` keeps its own, separate `isFactoryVault` mapping
  (`contracts/vaults/DeploymentVaultFactory.sol:69,258`) that the registry
  never consults.
- No `DeploymentVault*` implements `serveRedemption` — only `CuratorVault.sol:83`
  does. `redemptionExposed[vault]` (`RedemptionEngine.sol:243,254`) is only ever
  set by `list()` (`CuratorRegistry.sol:401`).

So the choice was never "carry UX vs permissionless venues." It was **placement**.

---

## 2. The impossibility result (record it so it is not re-litigated)

Let `a` = avoidance rate, `y` = a venue's true yield, `o` = its settled payment
rate, `s` = the wrapper's gains-only skim rate.

Under a pure payment-offset (`charge = max(0, a − o)`), the borrower's total
cost is `max(s·y, a)`. It is bounded by `a`, so **deploying is always weakly
better than not deploying** — but absolute carry is `y − a < 0` whenever
`y < a`, silently and indefinitely. That fails "positive carry or a closed
position."

The obvious repair — cap the charge at the borrower's realized gains — makes
carry non-negative but **reopens A4 exactly**: a fake venue reports zero gains,
is charged zero, and free perpetual CDT leverage returns. Generalizing:

> **Yield is only verifiable through what a venue actually pays or actually
> returns. Any charge capped by unverifiable yield is the A4 leak with an extra
> step.**

Therefore the only two unfakeable proofs of substance are **settled payment**
and **realized redeemability**. CS-3 accepts both and requires one of them.
There is no third proof, and no gains-cap parameter (`θ`) rescues one — a `θ`
below 1 is a deliberately priced, permanent leak, and `θ = 1` is just the
offset again.

---

## 3. Mechanism — admission to the redemption-exposed set

**The offset stops being the price and becomes the ordering.**

```
  realized settled payments / AUM  ─────►  bucketOf()  ─────►  ladder rung
                                                                  │
                          ┌───────────────────────────────────────┤
                          ▼                                       ▼
                 redemption order                        staleness window T(k)
              (lowest rung walked first)              (tight at rung 0, ∞ when
                          │                            the rung already pays ≥ a)
                          ▼
                  serveRedemption()
                   ├─ got == take  ──►  PASS: freshness stamp refreshed, charge stays 0
                   └─ got <  take  ──►  FAIL: slash() + coverage lapses (§4)
```

### 3.1 Proposed changes (PROPOSAL, not applied)

**Containment rule (owner, 2026-09-06 — load-bearing):** deployment vaults are
NOT listed themselves. The **CuratorVault is the listed, redemption-exposed
member**; DVs are its venue positions, allocated through the existing
`venueCap[venue]` supply-queue machinery (`contracts/vaults/CuratorVault.sol`
`_supplyToQueue`). The walk hits the CV; the CV pulls from its DV positions.
`RedemptionEngine` and `CuratorRegistry` membership need **no changes at all**.

The precondition that makes this sound: **coverage must be unclaimable on capital
that is not behind a listed CV.** A borrower depositing straight into a DV would
hold capital no redemption can ever reach — untestable, therefore A4 with the
front door open. See C1.

| # | Change | Where | Note |
|---|---|---|---|
| C1 | **Coverage requires redemption exposure**: a position's deployed principal is coverage-eligible only while it sits behind a listed, `redemptionExposed` CuratorVault. Direct-to-DV deposits may remain legal but are never coverage-eligible. | `Cdp._positionCoverage` (`Cdp.sol:~4090-4098`); coverage cost-basis ledger moves up from `DeploymentVaultBase.depositPrincipal` to the CV layer | The single most important rule in this memo. Commingles borrower and lender capital in one CV by design — which is precisely why §5's capital-type split is load-bearing, not optional |
| C2 | ~~Widen the registry factory gate~~ **DROPPED** | — | Superseded by the containment rule: DVs are never listed, so `CuratorRegistry.sol:392` and the deploy-conformance pin at `script/DeployFullSystem.s.sol:1141` are untouched |
| C3 | Bond and rung come from the CV's existing listing | `CuratorRegistry.bondOf`, `aumCap` (`:479-485`) | No new bond machinery at all. Gated on R13 (§7) |
| C4 | Freshness stamp `lastPassedAt[vault]`, written on a full `got == take` serve | `CuratorRegistry` | The only genuinely new state |
| C5 | Coverage predicate consults venue state only; on lapse the charge resumes at the next rung's rate, **forward-only** | `Cdp._positionCoverage` / `_accruePosition` STEP 1b (`Cdp.sol:~4090-4145`) | Forward-only is mandatory (§6 O2). **Zero per-position memory** — see the no-reset rule below |
| C6 | Discovery weight excludes coverage-claimed principal | `CuratorRegistry.avoidanceRate()` | §5 |

### 3.1.1 The no-reset rule

**Eligibility and the lapse charge must be pure functions of VENUE state. No
per-position or per-(owner,venue) memory may exist, because the borrower controls
that lifecycle and will reset it.**

Verified today: `venueCoverageClaimedBy` is a bare
`mapping(owner => mapping(venue => positionId))` with no timestamp
(`Cdp.sol:603`); it is granted set-if-unclaimed (`:2696-2698`) and cleared on
deregister (`:2727-2729`) and on liquidation-fail (`:2908-2910`). A borrower can
deregister and re-register in the same block and get a fresh claim. No strike,
cooldown, or penalty state survives a close+reopen anywhere in the coverage
machinery. The only persistent penalties that exist are venue-scoped:
`globalVenueBannedUntil` (`Cdp.sol:619,2916-2917`, checked `:2663-2666`,
`VENUE_BAN_DURATION` = 1 day, `:231`) and the curator-side slash chain (§6 A8).

Corollary: **a newly listed venue starts UNPROVEN.** Coverage is earned by a
pass, never granted by default — otherwise venue rotation is a free reset.

### 3.2 What is deliberately NOT built

- No challenge, no challenger stake, no griefing rate-limit. The test is organic
  redemption demand. (Owner ruling: challenges rejected.)
- **No self-serve freshness path. This is the load-bearing omission** (owner
  attack, 2026-09-06: "an adversary brings capital back into the venue every
  month to continue getting a free loan"). A venue may not prove liveness on
  demand, because any on-demand proof is a round trip — capital in, stamp,
  capital out — priced at one dwell period, and without a dwell it is
  flash-passable. Freshness is earned ONLY by serving a real redemption, where
  the assets **permanently leave to a third party**, or by paying into the
  exempt tier. Monthly re-hydration then buys nothing: there is no transaction
  to spend the re-hydrated capital on.
- Consequently no dwell rule and no idle-capital requirement are needed. Serving
  a redemption is a **par exchange** — costless to a solvent venue, impossible
  for a faker — so the HP-39 idle-drag anti-pattern is avoided entirely. That
  argument holds for organic redemptions ONLY; it does not extend to any
  self-serve proof, and an earlier draft of this memo wrongly implied it did.
- No voting, no curated set, no owner allowlist beyond bootstrap (§8).

---

## 4. The freshness rule, and why the window must scale with the rung

The owner's ruling is **coverage lapses if untested**. A flat window breaks the
wrong vaults, for a structural reason:

> Scarce redemption volume tests the **bottom** of the ladder (lowest realized
> rate first). Under a flat window, free-riders would be tested constantly while
> honest high-payers — walked last, or never — would silently lapse. Exactly
> inverted.

The fix unifies the two proofs from §2: **substance is proven either by paying
or by being redeemable.** A vault that pays has already produced unfakeable
evidence and owes no redeemability upkeep. So:

```
  k_exempt = ceilDiv(avoidanceRate, BUCKET_WIDTH_WAD)        // derived, not a constant

  T(k) = ∞                        for k >= k_exempt          // pays ≥ avoidance: exempt
  T(k) = T_BASE << k              for k <  k_exempt          // doubles per bucket
```

With today's genesis numbers (`a` = 1%, `BUCKET_WIDTH_WAD` = 0.5%,
`CuratorRegistry.sol:118`), `k_exempt = 2`:

| Bucket | Realized rate | Obligation |
|---|---|---|
| 0 | < 0.5% | Must pass a redemption every `T_BASE` |
| 1 | 0.5% – 1% | Must pass every `2 × T_BASE` |
| ≥ 2 | ≥ 1% (= full avoidance) | **Exempt** — already paid full freight |

`k_exempt` is *derived from the live avoidance rate*, so the rule re-sizes
itself if the rate moves and stays correct after renounce. That is the property
that makes this shippable pre-renounce.

**The faker's decision problem becomes binding in both directions:** pay real
money (climb to bucket ≥ 2, exempt) or hold real assets (stay redeemable on a
tight clock). There is no third branch, which is §2's impossibility result
turned into a mechanism.

**Accept the consequence, and say it out loud in the copy.** In a long calm
market with no redemption flow, sub-exempt venues lapse — including honest ones.
That is not a defect; it is the rule stated plainly:

> **Zero-rate deployed debt is earned by supporting the peg, or by paying.**

A venue that does neither loses the zero rate. This is a stronger and more
honest USP than "free because your venue was allowlisted," and it is the reason
no self-serve refresh may exist — a refresh path would let a venue claim the
benefit of peg support without ever supplying any. If the calm-market lapse rate
proves too punishing in practice, the escalation is a protocol-initiated
micro-redemption crank that keeps the ladder exercised — a **liveness** device,
not a test device, and explicitly out of scope here.

---

## 5. Capital-type discovery split (LOAD-BEARING)

Two different denominators, for two different purposes. Conflating them is what
pegs the rate to its own output.

| Quantity | Denominator | Used for |
|---|---|---|
| `realizedRate(vault)` → rung | **Full** reported AUM (`CuratorRegistry.sol:559-571`) | Redemption order, freshness window |
| Discovery weight in `avoidanceRate()` | **AUM − Σ coverage-claimed principal** | Setting the avoidance rate itself |

Rationale (owner, 2026-09-06 architecture correction): an offset-claiming
borrower's rational payment is *exactly* the current avoidance rate — paying
more buys nothing — so if that capital carried discovery weight the rate would
peg to its own output and freeze at genesis. Splitting by **capital type**
rather than vault type survives both architectures: offset-claiming capital is a
price-taker wherever it sits; unmarked capital is the price-maker. Measurable
today from `venueCoverageClaimedBy` + `depositPrincipal`.

Thin-set fallback is unchanged: hold-last + genesis seed (HP-35).

## 5.1 Wrapper gains-only skim leg

The wrapper's payment leg stays **gains-only** (HP-30: principal is never
touched) and settles **real tokens** — a realized transfer to RevDist, never a
quote. Quotes are what A4 forges; settled tokens are what it cannot
(`DeploymentVault4626.sol:25/39/58` is the forgeable surface — HP-38b). The
per-vault offset rate is `annualized settled payments / AUM`, which is
definitionally `realizedRate()` and so needs no second computation.

Settled payments therefore **do** flow into the registry bucket (they are the
rung). They are excluded only from the discovery *weight*, per the table above.

---

## 6. Security considerations

| # | Risk | Disposition |
|---|---|---|
| **A4** behave-then-backdoor | A venue honors the creation probe, then returns deposits to its owner while quoting `claim = principal` (`DeploymentVaultFactory.sol:238-252`; one-tx flash-deposit-drain, ~zero capital). | **Closed.** The faker sits in bucket 0, is redeemed first on every walk, and lapses within `T_BASE` if no walk occurs. Either branch prices it. |
| **O1** Dormancy | Above peg, no redemptions run for weeks — precisely when leverage accumulates. | **Closed by §4.** Coverage lapses on the clock, not on demand. This is why the owner rejected "free until a failure." |
| **O2** Retroactivity | Charging from the deploy date on a lapse is a solvency shock, not a nudge — and a *worse* negative-carry outcome than the model it replaces. | **Charge is forward-only** from the lapse/failure timestamp. Non-negotiable; it is what makes "or a closed position" a real option rather than a fait accompli. |
| **O3** Honest illiquidity | sUSDe cooldown drives `maxWithdraw` to 0 (`DeploymentVaultUSDe.sol:144`); today's engine slashes on shortfall with no exit-window allowance. Only the USDe adapter declares a window (`:22-28,61-103`); base/4626/Aave/Yearn have none (`DeploymentVaultBase.sol:400`, `DeploymentVault4626.sol:52`). | **OPEN — the sharpest residual risk.** Mitigation: the adapter template declares its venue's exit window, and the freshness clock (not the slash) honors it. Requires an exit-window field on the template family. This is the owner's own 2026-09-06 illiquidity objection, and it applies to the redemption-test model exactly as it applied to challenges. |
| **O4** Slash does not move the rung | `slash()` touches `bondOf` + `lastRampReset` (capacity ramp) but never the payment-fed bucket (`CuratorRegistry.sol:670-696` vs `:577-580`). A vault that fails a redemption keeps its rung — and therefore its staleness window. | **Wiring gap; must close.** Under §4 the rung *sets the obligation*, so a failure that leaves the rung untouched leaves the obligation untouched. Fail ⇒ demote at least one bucket, or clamp the freshness window to `T_BASE` until a pass. |
| **O5** Coverage read failure | Any view revert / OOG. | Unchanged from CS-1: `try/catch` + gas cap ⇒ coverage 0 ⇒ **charge side** (`Cdp.sol:209` `VENUE_VIEW_GAS_LIMIT`). |
| **O6** | ~~Widened factory gate~~ | C2 dropped. | **Moot** under the containment rule — DVs are never listed, so `CuratorRegistry.sol:392` and the deploy pin at `DeployFullSystem.s.sol:1141` are untouched. Replaced by O7. |
| **O7** | Uncontained deposit side-door | A borrower deposits straight into a `DeploymentVault`, bypassing every CuratorVault. That capital sits in no listed vault, so no redemption walk can ever reach it — coverage on untestable capital, i.e. A4 with the front door held open. | **Closed by C1**: coverage is unclaimable unless the principal sits behind a listed, `redemptionExposed` CV. Needs a deploy-conformance `require` plus an invariant asserting no coverage-claimed principal exists outside the exposed set, and the cost-basis ledger must move to the CV layer or the two accountings will silently disagree. |
| **A7** | **Monthly re-hydration** (owner, 2026-09-06) | The faker returns capital to the venue once per `T(k)`, passes the freshness test, withdraws, and free-rides the rest of the window. At zero dwell it is flash-passable and costs ~nothing. | **Closed by §3.2**: there is NO self-serve freshness path. Freshness is earned only by an organic redemption, where the assets leave permanently to a third party. Re-hydrated capital has nothing to spend itself on. The attack is fatal to *any* on-demand proof — which is exactly why none is offered. |
| **A8** | **Repay-and-redeploy** (owner, 2026-09-06) | After a lapse or failure the borrower fully repays the charged debt and redeploys fresh, resetting the clock. Forward-only charging (O2) then makes the penalty only as long as one repay cycle — ~one tx. | **Closed by §3.1.1**: the penalty is venue-attached and the borrower holds no resettable state. Redeploying into the punished venue changes nothing; rotating to a fresh venue costs a new non-transferable bond (`CuratorRegistry.sol:393,396`) and starts unproven at ramp 0. The existing slash chain is already severe: bond debited up to 10% (`SLASH_DIVISOR`, `:670-676`), `lastRampReset` reset unconditionally (HP-29, `:691-692`), cap multiplier collapsing ×20 → ×5 (`bondCurveWad` 5%→20%, `:489-493` feeding `:479-485`) — a **~77.5% cut to incremental AUM cap**, recoverable only by waiting the full `RAMP_DURATION_S` = **90 days** (`:109`), with no shortcut anywhere in the contract. |

---

## 7. Interaction with R13 — the AUM cap must actually bind

R13 is confirmed a **GAP** (owner ruling 2026-09-06), and it is now on CS-3's
critical path rather than beside it.

- The bond→AUM-cap curve `aumCap()` (`CuratorRegistry.sol:479-485`) is enforced
  **only** on cap *reduction*: `beginUnbond` (`:437-443`) and `completeUnbond`
  (`:455`).
- There is **no** inflow gate: `CuratorVault._deposit`
  (`contracts/vaults/CuratorVault.sol:388-400`) has no cap check, no
  `maxDeposit`/`maxMint` override exists (so OZ's default
  `type(uint256).max` applies), and `_syncAum` (`:960-965`) **self-reports**
  `registry.setAum(totalAssets())` into a setter that stores whatever it is
  given (`CuratorRegistry.sol:533-543`).

Why CS-3 cares: under §4 and §5, **AUM is a denominator** — of `realizedRate`
(the rung) and of the discovery weight. An unenforced cap is a free denominator.
Inflating AUM deflates `realizedRate`, which pushes a vault *down* the ladder
into more frequent testing — self-punishing, so not the attack — but it also
dilutes the discovery weight, which is the rate-ruin vector the owner named.
**Enforce `aumCap` on the deposit path before CS-3 leans on either number.**

**Upgraded 2026-09-06 — R13 is not a dependency, it is the TEETH.** The
venue-attached penalty that defeats repay-and-redeploy (§6 A8) is delivered
entirely through the cap: a slash debits the bond AND resets the ramp
(`CuratorRegistry.sol:670-676,691-692`), which collapses the cap multiplier from
×20 to ×5 (`:489-493` → `:479-485`) for a hard 90 days (`RAMP_DURATION_S`,
`:109`). That is a ~77.5% cut to how much capital the venue may hold — which is
precisely the punishment a faker cannot escape by rotating positions. **But the
cap is not enforced on inflow, so today that entire penalty is INERT**: a slashed
venue's cap falls and nothing stops it from holding the same AUM anyway. Fixing
R13 is what converts the existing, already-merged slash chain from a number into
a consequence. Nothing else in CS-3 supplies venue-attached teeth.

**Separately surfaced, and larger than R13:** nothing bounds a listed vault's
Transmuter draw. `drawnOf` (`Transmuter.sol:526`, written `:1959`) is never
compared to `aumCap` or any cap; the only constraint on `drawForVault` is
available paired liquidity (`Transmuter.sol:1943-1945`), and `drawnOf` never
decrements — profits do not reduce it (HP-23, `:1948-1949`) and nothing forces
retirement. HP-28 is explicit that the cap is "regardless of transmuter usage"
(`docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md:192`). Enforcing `aumCap` on inflow
bounds draw only **transitively** (drawn USDC lands in `idleLedger`,
`CuratorVault.sol:806`, which feeds `totalAssets`, `:373-374`). If a
draw-specific bound is wanted it is its own item. **Filed as R14.**

---

## 8. Allowlist demotion

`DeploymentVaultFactory.registerCanonicalVenueTarget` (onlyOwner) demotes from
*eligibility mechanism* to **launch bootstrap rail**: it seeds the initial venue
set during the pre-renounce window so the system is not empty at genesis, and it
freezes at renounce like every other config sink. After CS-3 lands, eligibility
is bond + list + pass-a-redemption, and the allowlist grants nothing that the
permissionless path does not. R2's retro-charge semantics survive as the teeth
for a caught fake venue (`CARRY-SPINE-RISK-REVIEW.md` §R2); the accrue-sweep
runbook still applies to honest delists.

## 8.1 Probation + Disco MBRN veto (optional, composable)

Offsets activate only after ~90d of clean settled payments per target
(asset-onboarding precedent), with a veto during probation sourced from Disco
MBRN stake (precedent: template-governance ruling 2026-08-25 — owner + Disco
MBRN vote; renounce-proof). This is defense-in-depth **on top of** §4, not a
replacement — §4 already binds without it. Recommend shipping CS-3 without
probation and holding it as a pre-renounce escalation if bucket-0 abuse shows up
in practice.

---

## 9. Open parameters — owner ruling required

N2 rows go into `specs/CAPITAL_LOSS_SURFACE.md` **before** any handler is
written. Recommendations below are the memo's, not rulings.

| Param | Recommend | Reasoning | Mitigation class |
|---|---|---|---|
| `T_BASE` (bucket-0 staleness window) | **30 days** | Bounds a bucket-0 free-rider's untested leverage to `a × T_BASE` ≈ **0.08%** of covered debt at the 1% genesis rate. Matches the asset-onboarding cadence precedent. 14d is the conservative alternative (halves the bound, doubles honest-venue upkeep); 90d is too loose — it is 0.25% and a full quarter of free leverage. | **CAP** (code constant) |
| Window growth per bucket | **×2** | Geometric, so a vault paying half the avoidance rate owes half the upkeep. Linear would under-reward partial payers. | **CAP** |
| `k_exempt` | **Derived:** `ceilDiv(avoidanceRate, BUCKET_WIDTH_WAD)` | Deriving it rather than fixing it is what keeps the rule correct after renounce. A hardcoded bucket index would freeze against a moving rate. | **CAP** (structural — no setter) |
| Lapse charge | **Rung `k+1` rate, forward-only** | Owner's mechanic. Excluding the venue's own rung is what stops a faker pricing its own charge. Forward-only per §6 O2. | **CAP** |
| Deployment-vault bond size | **Reuse `CuratorRegistry` curve unchanged** | No new machinery, and the curve is already audited. Gated on R13 being enforced (§7). | **CAP** |
| Exit-window allowance (O3) | **Per-adapter declared** | Only USDe declares one today. The alternative — a single global grace — would be sized for the slowest venue and would blanket-protect fakers. | **CAP** |
| Probation length / veto threshold (§8.1) | **Defer** | Not required for the mechanism to bind. Rule only if bucket-0 abuse appears. | **GOV** + **WIN** |
| Skim cadence | **Permissionless, unscheduled** | The skim is gains-only and settles real tokens; forcing a cadence adds a crank without adding a guarantee. Freshness is already clocked by `T(k)`. | **N/A** |

---

## 10. Recommended sequencing

1. Land the hardening branch `fix/carry-spine-recall-principal` (R3/R4/R11/R12)
   → spine → master, per the 2026-09-06 sequencing ruling. **Not gated on this
   memo.**
2. Owner rules §9's open parameters, principally `T_BASE`.
3. N2 rows into `specs/CAPITAL_LOSS_SURFACE.md` (HP-A18) **before** any handler.
4. **Fix R13 first — it is the teeth, not a dependency (§7).** Enforce `aumCap`
   on the deposit path, own branch, N1 artifacts. Until this lands the entire
   venue-attached penalty is inert and A8 (repay-and-redeploy) stays open.
5. Close O4 (failure must move the rung) — cheap, and §4 does not bind without it.
6. Resolve O3 (per-adapter exit window) — the sharpest residual risk.
7. Build CS-3 C1 + C3–C6 on its own branch off master, **before renounce**. C1
   (the containment rule) is the largest single item: it moves the coverage
   cost-basis ledger from `DeploymentVaultBase` up to the CuratorVault layer.

**The single most important decision for the owner is `T_BASE`.** Every other
parameter is derived, structural, or deferrable; `T_BASE` alone sets how much
free leverage an untested venue gets, and it cannot be changed after renounce.
