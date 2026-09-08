# Carry-Spine CS-3 v2: Recurring Notional-Scaled Offset

> **Historical proposal — superseded (protocol owner decision 2026-09-08).** Retained for research provenance; this memo is not implementation authority. The owner reaffirmed that κ usage caps and a trailing payment window remain excluded from current code and specifications. Current containment is described in `docs/CS3-CONTAINMENT-DESIGN.md`; the active containment and redemption φ risk rows are in `specs/CAPITAL_LOSS_SURFACE.md`. The unratified proposals below must not restore those removed mechanisms.

**Date:** 2026-09-06 (v2 — supersedes v1 of the same date) · **Repo:**
membrane-solidity (`docs/carry-spine-risk-review`)
**Scope:** how deployed debt earns a reduced rate permissionlessly, without
ruining avoidance-rate discovery, and without granting free perpetual leverage.

> ## ⚠ NOT RATIFIED — do not build
>
> The owner has **not** signed off on this mechanism (stated 2026-09-06). Earlier
> answers on individual sub-questions were not sign-off on the whole, and the
> memo was written as though they were. Four later rulings change it materially
> and are NOT yet folded in — see `AGENT_BOARD.md`:
> 1. **APR-denominated curator payment** — `min(declaredApr·AUM·Δt/YEAR, gain)`.
> 2. **The 30-day trailing window is DELETED**, not shortened: with a
>    time-proportional payment, `realizedRate ≡ declaredApr`. Smoothing survives
>    only on the borrower side (`Cdp._refreshAdaptiveRate`).
> 3. **`avoidanceRate` = depth-weighted average of the cheapest X% of AUM**,
>    replacing the lowest-bucket mean + 3% dust floor.
> 4. **AUM must NOT be self-reported** — derive it from protocol-observed flows.
>    This supersedes R13-as-the-fix and is a larger architectural change than
>    anything below.

**This is a memo only. No contract was written.** Diffs are PROPOSALS.

**v1 is withdrawn.** It proposed redemption-tested coverage; the owner broke it
twice and five research lanes confirmed the breaks. §1 records what was wrong so
it is not re-proposed. The full evidence is in `AGENT_BOARD.md` and
`docs/redteam/01`–`05`.

---

## Verdict

**The owner's original payment-offset was correct.** It satisfies all seven
constraints the research produced; the review's "it's just the avoidance rate
relocated" objection was the wrong lens, because relocation is the *price* of
being the only claim that cannot be faked. v2 is that mechanism plus the three
things it lacked: **a protected denominator, a usage cap, and containment.**

| Constraint | Source | v2 satisfies it by |
|---|---|---|
| Cost **recurring**, never one-time | L05-A | offset is a *trailing-window* rate; stop paying ⇒ it decays to 0 |
| Cost **scales with notional** | L05-B | both legs are rates on notional; eligibility costs `o × D` |
| Only **surrendered value** is provable | L01-A | `o` is computed from settled tokens, never a quote |
| Persistence **non-atomic, in seconds** | L01-D | window `W` in seconds; a one-tx payment contributes `payment/W` ≈ 0 |
| Grants **revocable** | L04-E | revocation is automatic decay — no governance action exists |
| Never gate on quotes / redemption service / third-party depositors | L03-E | none of the three appears anywhere in the predicate |
| Reference rate needs a **usage cap** | L05-E | §4 |

---

## 1. What v1 got wrong (do not re-propose)

| # | v1 claim | Why it was false |
|---|---|---|
| 1 | A slash imposes a ~77.5% capacity cut and 90-day recovery | Only against vaults that **bonded**. `BASE_CAP = 100_000e18` is free (`CuratorRegistry.sol:99,479-485`) and `slashed = min(amt, bondOf/SLASH_DIVISOR)` = 0 at zero bond (`:670-676`). Attackers never bond. |
| 2 | A served redemption is capital permanently leaving | It is a par exchange. Cost = `max(0, depeg_spread) − redemption_fee` — **exactly 0 at peg, a profit above peg** (L03-A). Liquity V1 leaves net worth unchanged and *improves* CR; V2 leaves the borrower ahead. |
| 3 | The ramp reset is a penalty | Ramps **parallelise** across fresh addresses; N vaults started together mature together. Time buys detection latency, not attacker cost (L02-A). |
| 4 | A freshness test proves substance | No single-tx test distinguishes owned from borrowed capital. Atomic proof of *possession* does not exist (L01-A). Flash capital is **0-fee** on Morpho Blue / Balancer V2 / Sky DSS-Flash (L01-B). |
| 5 | Rotation is expensive | Identity cost measured at $1.50–$17/address in real farms (L02). Making identity expensive is the wrong goal — see §4. |

---

## 2. The impossibility result (retained, now proved)

Every EVM read sits inside the transaction's atomic closure, so the only
discriminator is **irreversible net outflow**. You can prove ownership of `N`
only by surrendering `N`. Atomic proof of possession does not exist; atomic
proof of expenditure does (`docs/redteam/01-atomic-capital.md`).

Corollary, and the reason v1 died: **any charge capped by unverifiable yield is
the A4 leak with an extra step.** There is no third proof.

Second, sharper corollary (L05-A): **a perpetual zero-rate loan of `X` is
economically a grant of `X`** — the present value of `X·r` discounted at `r` is
`X`. So a rational attacker's one-time spend for durable eligibility approaches
the *entire principal*, not the annual carry. **No one-time proof can ever be
sufficient**, regardless of how expensive it is.

---

## 3. Mechanism

Deployed debt covered by `min(claim, principal)` in a contained venue accrues:

```
  charge(borrower) = max(0, avoidanceRate − offset(vault))          [continuous]

  offset(v) = settledPayments(v, W) · YEAR
              ─────────────────────────────────────────────────
              W · max( reportedAum(v),
                       coverageClaimedPrincipal(v),                  ← H1 floor
                       MIN_DENOM )
```

- `settledPayments(v, W)` counts **real tokens transferred** to RevDist over the
  trailing window `W`, gains-only (HP-30 — principal never touched). Never a
  quote, never a balance, never a preview.
- Stop paying ⇒ the trailing sum decays ⇒ `offset → 0` ⇒ the charge returns to
  the full avoidance rate. **Revocation is the default state, not an action.**
- A payment made inside one transaction contributes `payment / W` to the rate —
  so flash capital buys a rounding error. This is why `W` is in **seconds**.

### 3.1 H1 — denominator protection (fixes R15)

`realizedRate` today is `settled payments ÷ reportedAum`
(`CuratorRegistry.sol:559-571`) where `reportedAum` is pushed by the vault via
`setAum` (`:533-543`), which validates nothing. That is the `assets ÷ shares`
primitive with an attacker-controlled denominator — the exact shape that
inflated Aave's `liquidityIndex` 6.2-million-fold and permanently in dTRINITY
(2026-03), and behind Cream/yUSD $130M, Resupply $9.8M, Morpho PT-reUSD $36.4M,
Makina 2026-01.

**Fix: floor the denominator at the coverage-claimed principal.** This is the
elegant part — the denominator can never be smaller than the notional being
subsidised. A vault that under-reports AUM to inflate its rate finds the floor
binding at exactly the amount it is trying to exempt. Structural, not a magic
constant. **Apply the same floor to `realizedRate` itself**, since it also sets
`bucketOf` (`:577-580`) and therefore redemption order.

### 3.2 H3 — containment and no-reset (retained from v1, both survived)

- **Containment** (owner ruling): coverage is unclaimable unless the principal
  sits behind a listed, `redemptionExposed` CuratorVault. DVs are venue
  positions of a CV, never listed themselves — so `RedemptionEngine` and
  `CuratorRegistry` membership are untouched. Without this, capital sits where
  nothing can reach it.
- **No-reset**: eligibility must be a pure function of **vault** state, with
  **zero** per-position memory. Verified that `venueCoverageClaimedBy` is a bare
  mapping with no timestamp (`Cdp.sol:603`), cleared on deregister (`:2727-2729`),
  re-grantable in the same block (`:2696-2698`) — so any position-scoped penalty
  is reset by repay-and-redeploy.

---

## 4. H2 — the usage cap, which does double duty

This is the piece v1 lacked entirely, and it answers *"rotating to a new address
doesn't cost much"* — correctly, by conceding the point.

```
  Σ coverageClaimedPrincipal  ≤  κ · discoveryWeightedAum

  where discoveryWeightedAum = Σ over listed vaults of
                               ( AUM − coverageClaimedPrincipal )     ← §5
```

**When the cap binds, offsets pro-rate down across ALL claimants** — never
first-come-first-served, never per-address.

Two independent research results land on this same construction:

1. **IOSCO usage cap (L05-E).** Both reflexive and non-reflexive reference rates
   fail — Sky sets its own SSR while supplying $50M/day into the Aave rate it
   reads; GHO depegged to $0.95 across eight rate proposals in eight months. The
   only fix with regulatory precedent is bounding *referencing notional* against
   the *depth of the reference market*. Not a better formula — a cap.
2. **Globally-capped tier split pro-rata (L02-B).** The strongest bond-free
   anti-Sybil construction found. Its property is decisive here:

> **You do not make identity expensive. You make the total grant fixed and split
> it.** Under a global cap, spinning up more vaults divides the same allocation.
> Rotation stops being expensive and starts being **pointless** — which is a
> strictly stronger guarantee, and the only one that survives $1.50/address
> identity costs.

`κ` is therefore the single most important parameter in the design: it directly
bounds how much subsidised leverage the protocol can ever grant, in aggregate,
against capital that is actually setting the price.

---

## 5. Capital-type discovery split (retained, load-bearing)

Two denominators, two purposes. Conflating them pegs the rate to its own output.

| Quantity | Denominator | Used for |
|---|---|---|
| `offset(v)`, `realizedRate(v)` | `max(reportedAum, coverageClaimedPrincipal, MIN_DENOM)` | the offset itself; ladder rung |
| Discovery weight in `avoidanceRate()` | `AUM − coverageClaimedPrincipal` | setting the avoidance rate |

An offset-claiming borrower's rational payment is *exactly* the current avoidance
rate — paying more buys nothing — so if that capital carried discovery weight the
rate would peg to its own output and freeze at genesis. Splitting by **capital
type** rather than vault type survives both architectures (owner, 2026-09-06
architecture correction). Measurable today from `venueCoverageClaimedBy` +
`depositPrincipal`. Thin-set fallback unchanged: hold-last + genesis seed (HP-35).

---

## 6. What this does and does not promise

**Does:** deploying is *always weakly better* than not deploying — cost is
`max(0, a − o) ≤ a` at every yield level, for every venue. The offset is
published per-vault before the borrower commits. Exit is permissionless and
immediate. Eligibility can never be bought durably.

**Does not:** absolute positive carry. Carry is negative iff venue yield <
avoidance, bounded to `(y − a)`, self-correcting as sub-avoidance venues are
abandoned. **This cannot be fixed** — §2 proves any yield-capped charge reopens
the leak. The honest USP is therefore:

> Deployed debt costs at most the avoidance rate, less whatever your venue pays.
> You always do better deployed than idle, you see the number before you commit,
> and you can leave at any time.

**Not "free".** "Free" is only true when `o ≥ a`, and L05-A says a durable free
grant is economically a gift of the principal. Marketing must not claim it
unconditionally — see R5 handoffs.

---

## 7. Residual risks

| # | Risk | Disposition |
|---|---|---|
| V-1 | **Context-dependent views** — a venue returns an inflated value only when `msg.sender` is the granter (L04-B). | **Not applicable to v2**: the predicate reads settled token flows, not views. This is the main reason v2 is safer than v1. |
| V-2 | Payment-source laundering — the "payment" is funded by the borrower's own capital in a circle. | It is still surrendered value leaving to RevDist, so it is still a real cost at the notional-scaled rate. Circularity is priced, not free. **Verify no path returns RevDist funds to the payer.** |
| V-3 | `κ` set too high ⇒ the reference rate is dominated by the notional referencing it. | Hard `CAP`; frozen at renounce. This is the failure mode IOSCO exists to prevent. |
| V-4 | Curator permitted-to-be-wrong (L04-D) — in the Stream/Elixir cascade **none** of the curator actions were exploits; contagion travelled by shared asset, shared curator, cross-protocol acceptance, and Morpho's isolation was irrelevant. | Out of scope for CS-3, but it means containment (§3.2) buys correctness, not safety. Flag for the curator-risk pass. |
| V-5 | R14 — nothing bounds a listed vault's Transmuter draw (`drawnOf`, `Transmuter.sol:526,:1959`, never decrements, no forced retirement). | Independent of CS-3. Rate before renounce. |

---

## 8. Open parameters — owner ruling required

N2 row HP-A18 in `specs/CAPITAL_LOSS_SURFACE.md` must be **rewritten** for these
before any handler (the existing row describes v1's dead params).

| Param | Recommend | Reasoning | Class |
|---|---|---|---|
| **`κ`** (usage cap) | **1.0** to start | Coverage-claimed notional ≤ price-maker capital. **The most important number in the design** — it alone bounds total subsidised leverage. Above 1.0 the referencing notional starts dominating the reference market (V-3). | **CAP** |
| `W` (trailing window) | **30 days** | Long enough that a one-tx payment is `1/2.6M` of the rate; short enough that revocation completes in a month. Shorter ⇒ noisier offsets and harsher on lumpy payers. | **CAP** |
| `MIN_DENOM` | small, non-zero | Backstop only — the real protection is the coverage-claimed-principal floor (§3.1), which is structural. | **CAP** |
| Cap-bind behaviour | **pro-rata, never FCFS** | FCFS re-creates a per-address race and reopens rotation. Pro-rata is what makes rotation pointless (§4). | **CAP** (structural) |
| Allowlist | **demote to launch bootstrap** | Seeds a non-empty genesis set; grants nothing the permissionless path does not; freezes at renounce. | **GOV** + **WIN** |

---

## 9. Sequencing

1. **R15 first** — floor the `realizedRate` denominator (§3.1). It is against
   already-merged code and the offset is built on that quantity.
2. Owner rules `κ` and `W`.
3. Rewrite N2 row HP-A18 for the v2 params, **before** any handler.
4. R13 (enforce `aumCap` on the deposit path) — bounds AUM from above; note it
   does **not** address the near-zero floor, which is R15's job.
5. Build: offset accrual + trailing window + the `κ` cap with pro-rata binding +
   containment (§3.2) + discovery split (§5).
6. R14 rated independently, before renounce.

**The single decision that matters is `κ`.** `W` is tuning; the denominator floor
and pro-rata binding are structural; `κ` is the only number that sets how much
subsidised leverage can exist at all, and it cannot be changed after renounce.
