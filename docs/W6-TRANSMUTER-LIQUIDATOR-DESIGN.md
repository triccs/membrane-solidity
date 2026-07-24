# W6 — Transmuter-as-Liquidator: integration design of record

**Date:** 2026-07-22 · **Reworked:** 2026-07-24 · **Branch:** `feat/w3-redemption-engine`
**Rulings:** docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A9 HP-44..54.

**Architecture decision (owner, 2026-07-22, RESTATED 2026-07-24 — AUTHORITATIVE):
HP-49. The transmuter backstops the LiquidationQueue FROM INSIDE IT.** Its
tranche CDT is an ORDINARY BID in the LQ's own premium slots — consumed in the
same `LiqQueue.liquidate()` slot walk as every other bid, at the premium the
DEPOSITOR ELECTED, receiving collateral through the same Liquity P/S pro-rata
attribution the LQ already uses. One flow, one premium ladder, one collateral
split. The ONLY special case is HP-51 virtual escrow: the CDT stays in the pot
(it keeps backing swaps/exits — the double-dip), so the LQ holds a VIRTUAL bid
whose depth it believes only up to `pot × 80%` (re-queried live) and whose CDT is
PULLED AT FILL TIME via `Transmuter.drawForLiquidation`.

Owner restatement (2026-07-22): *"I want the transmuter's liquidity to be used
within the LiquidationQueue's flow, not separately. So when liquidations flow
through the liquidation queue, transmuter held deposits should get collateral
splits the same way LQ held deposits do."*

> ### ⚠️ HP-45 was BUILT, then REVERTED as SUPERSEDED. Do not re-propose it.
>
> Commit `6175c3c` implemented HP-45: a SEPARATE cascade step
> `LiquidationEngine._step4b_lqProfileBackstop`, inserted between
> `_step4_lqQueue` and `_step5_sellWall`, with its OWN engine-side fixed premium
> schedule (`_tierPremiumWad` = 1% / 5% / 10%) and its own collateral seizure +
> recycle path. That made the transmuter a *deeper liquidity tier behind* the
> queue rather than a *peer inside* it — a second premium ladder and a second
> collateral-attribution mechanism.
>
> **HP-49 explicitly supersedes HP-45** (§A9): *"the transmuter deposits tranche
> CDT as its own LQ bids at premiums it chooses — same functionality as any
> bidder, its liquidity simply sits in the LQ. **No engine changes**, no new
> liquidity-source interface."*
>
> The 2026-07-24 rework reverted the engine to byte-identical-to-pre-Stage-3
> (`git diff 6175c3c~1 -- contracts/LiquidationEngine.sol` is EMPTY) and moved
> the whole seam into `contracts/LiqQueue.sol`. The earlier note in this
> document that HP-45 "overrides HP-49's no-engine-changes simplification" is
> WITHDRAWN: HP-51's "CDT stays in the pot" is NOT mutually exclusive with "no
> engine changes" — the pot draw happens inside `LiqQueue.liquidate`, and the
> engine needs no change because it already sizes its collateral seizure off
> `LiqQueue.totalBidSupply()`, which now simply reports the virtual depth as
> part of the queue's supply. That view IS the seam.

## Why a design note before code (frozen-core gate)

W6 touches the frozen liquidation core (`LiquidationEngine`) and the
size-constrained `Transmuter` (EIP-170 trio). Per change-control, the value-flow
is pinned here and the three genuine forks are resolved BEFORE the handler is
written. The surface mapping is in the W6 explorer output; the load-bearing
facts: LiqQueue bids are 100% physical (`submitBid` pulls CDT, LiqQueue.sol:544);
there is no code path from `LiqQueue.liquidate` into
`LqProfileRegistry.liquidationEvent`; `Auction.startAuction` auth is
`owner|CDP|staking` (Auction.sol:421-423) and its proceeds route epoch-batched
via `RevenueDistributor.recordRevenue`.

## Value flow (HP-49 — inside the queue)

```
tranche depositor --toggleLqBid(asset,junior,amount,tier)--> Transmuter
    seeds AGGREGATE VIRTUAL depth on LqProfileRegistry slot (asset,tier)
    (escrow=VIRT, F2: ONE protocol-owned profile per slot, no per-user
    profiles). Stake is NOT moved (double-dip: it keeps its tranche
    revenue-share + waterfall role AND backs the bid).
    The elected `tier` IS the LiqQueue premium slot (asset, premium) — 1:1.

LqProfileRegistry.potUsable() <-- TranchePotAdapter <-- cdt.balanceOf(transmuter)
    virtual depth = min(elected seed, usableCdt × 80% HP-47), re-queried at fill.

LiqQueue.totalBidSupply(asset)   = escrowed native bids + believed virtual depth
    ^ THE SEAM. The LiquidationEngine already sizes the collateral it seizes off
      this view (LiquidationEngine.sol:1542-1545), so NO ENGINE CHANGE is needed.

LiqQueue.liquidate(asset, maxAmount, sentAmount):   [ONE walk, ascending premium]
    per slot p:
      slotDepth   = escrowedNative(p) + virtualDepth(asset, p)
      consume     = min(slotDepth, remaining budget)
      vPart/nPart = consume split PRO-RATA between the two peers   <-- same slot,
      slotColl    = sentAmount × consume / wantTotal                   same rate
      vColl/nColl = slotColl split at the SAME ratio
      virtual leg : registry.liquidateVirtual(asset,p,vPart) -> filled
                    (re-clamped to the LIVE pot × 80%: a drained pot deflates
                     the fill, partial, NEVER phantom)
                    transmuter.drawForLiquidation(asset, junior, ...) JUNIOR-FIRST
      native  leg : _drainSlot / _partialDraw with nColl  (UNCHANGED Liquity P/S)
    then: burn ALL consumed CDT (escrowed + drawn) -> amountReceived -> the
          engine's totalRepaid -> _lastResult.debtRepaid -> Cdp LIFO drain
          (`Cdp._applyPartialLiquidation`, contracts/Cdp.sol:2221-2240).

won collateral (the virtual leg's pro-rata share) --> lqRecycleSink = Auction
    --> proceeds --> tranche pot --> share rate rises (HP-44a/F2: aggregate, the
    share rate captures the premium; no per-user collateral attribution for the
    transmuter's position).
```

## The three forks — resolved

**F1. Fill CDT flow — internal-pot var vs real transmuter CDT.**
The W3 `LqProfileRegistry` models virtual escrow with an internal `pot` var
(funded only by the standalone `fundPot`). In the real integration the CDT lives
in the transmuter. **Resolution:** the registry stays the DEPTH ledger only
(never-overstate accounting); it returns the `consumed` CDT amount, and the
CONSUMER — **the `LiqQueue`** (HP-49; NOT the engine) — pulls exactly `consumed`
CDT from the transmuter via the authorized
`drawForLiquidation(asset, junior, amount)` path, then burns it as part of the
same STEP-5 burn it already applies to escrowed bidder CDT. The registry's
internal-pot decrement is bypassed for the transmuter path (the adapter's
`usableCdt` is the backing) and tracked on `extPotDrawn` so the standalone
internal-pot invariants are untouched.

*Rework note:* the consumption primitive is `liquidateVirtual(asset, tier,
amount)`, NOT the batched `liquidationEvent`. `liquidationEvent` also sweeps the
registry's permissionless `seedNative` pool and every permissionlessly
`registerProfile`'d cohort — none of which is backed by CDT the queue can draw —
so its `consumed` would overstate the real backing at the LQ seam.
`liquidateVirtual` touches ONLY the slot's single transmuter-owned aggregate
seed, and re-applies the `pot × 80%` clamp at fill.

**F2. Collateral attribution — per-user vs pot/share-rate.**
HP-44a + HP-46B: the transmuter's won collateral accrues to the **pot**, and the
**share rate captures the premium** — aggregate, no per-user tracking. Inside the
queue this means the virtual leg's collateral is NOT run through the slot's
per-bid P/S attribution (there is no per-user bid to attribute to); it is summed
across the walk and routed once to a SINGLE beneficiary (`lqRecycleSink`). What
IS shared with the native bids is the **rate**: `vColl / vFilled ==
nColl / nFilled` in every slot, which is the owner's requirement and is asserted
by `invariant_same_premium_same_prorata_rate`. The
registry's per-cohort `sumSnapshot` (S) is therefore NOT the payout path for the
transmuter position; it remains depth bookkeeping. Per-user compounding is the
**wrapper-vault** product (a curator vault with an LQ-bidding strategy — standard
curator machinery, zero bespoke stability-pool tokenization, HP-49). Direct-LQ
depositors (physical, in LiqQueue) keep LiqQueue's existing per-user attribution.

**F3. Auction proceeds path — instant vs epoch-batched.**
`Auction` proceeds route via `RevenueDistributor.recordRevenue` →
`distribute()` → `Transmuter.addRevenue(asset, junior, amount)` — epoch-batched,
not same-block. **Resolution (v1, OPTION-B DEFERRED):** accept the existing revenue path —
proceeds DO return to the tranche and raise the share rate, just epoch-deferred,
which is acceptable for a premium-compounding backstop. A SYNCHRONOUS handoff is
still blocked: `Auction.startAuction` auth is
`owner | positionsContract | stakingContract` (`contracts/Auction.sol:420-423`)
and the `LiqQueue` is none of them, so the queue **pushes** the won collateral to
`lqRecycleSink` (the Auction) and the sink consumes it in its trusted-top-up mode
out-of-band. `LqVirtualFilled(...)` records the fill and its collateral for the
keeper. With no sink wired (or in accounting-only mode) the winnings are parked
in the queue's `claimableCollateral` ledger instead of being sent. A same-block
direct-to-tranche path is a v2 option if the deferral proves material.

## HP-47 guards (must hold in Stage 3)

- Per-epoch cap on the usable fraction of pot CDT: the registry's `USABLE_NUM/DEN`
  = 80% clamp IS this cap; re-queried at fill.
- Junior-first consumption: the QUEUE draws junior-tranche CDT before senior
  (`LiqQueue._fillVirtual`, junior capacity = `trancheStates(asset,true).
  total_staked`) — matches the risk hierarchy.
- Premium fixed/bounded, not discretionary: the premium IS the depositor's
  elected LQ premium slot, structurally bounded by `LiqQueue.MAX_PREMIUM` (50)
  and by the queue's per-asset `maxPremium`. There is NO engine-side schedule and
  no owner lever. (The reverted HP-45 build carried a code constant
  `_tierPremiumWad` = 1/5/10% — that schedule no longer exists anywhere.)
- Stress hook: every liquidate→pull→auction→proceeds cycle must preserve
  `_assertRateNonDecreasing` (Transmuter.sol:2739) — the share rate never
  decreases except on spec'd bad-debt events. Extend the existing invariant
  harness, don't invent new.

## Staged plan

| Stage | Scope | Core-touch | Status |
|---|---|---|---|
| **1 — plumbing** | `TranchePotAdapter` (ILqPot over transmuter CDT); deploy `LqProfileRegistry` + adapter; `registry.initialize(adapter)`; deploy conformance | none (additive) | **DONE (this commit)** |
| **2 — per-user toggle** | Transmuter `toggleLqBid` → registry virtual bid (escrow=VIRT), double-dip; retract path | Transmuter (+bytecode; adapter-style helper if size-blocked) | designed, pending |
| ~~**3 (HP-45)** — separate engine cascade step~~ | ~~`LiquidationEngine._step4b_lqProfileBackstop` + engine-side premium schedule~~ | ~~LiquidationEngine (frozen core)~~ | **BUILT `6175c3c`, REVERTED 2026-07-24 — SUPERSEDED by HP-49** |
| **3 — LQ-native virtual bids + recycle** | `LiqQueue` consumes transmuter virtual depth INSIDE its slot walk at the depositor's elected premium, pro-rata with native bids at the SAME rate; `liquidateVirtual` + junior-first `drawForLiquidation`; won collateral → `lqRecycleSink` (Auction) → tranche; HP-47 guards + rate-assurance | LiqQueue + LqProfileRegistry (additive views/primitive). **LiquidationEngine: ZERO change. Transmuter: ZERO change** | **DONE (rework)** |

Stage 3 is the LiqQueue change; it lands behind the formal-stack gate — the
existing Transmuter rate-assurance harness
(`invariant_backstop_rate_nondecreasing`), the LqProfileRegistry never-overstate
invariants, and the new LQ-native gate
`test/invariants/LqVirtualBidInvariants.t.sol` (bid conservation, virtual fills
pot-backed 1:1, the never-overstate seam extended into the queue, collateral
claim coverage + conservation, and same-premium-same-rate) — plus a
KNOWN-BY-DESIGN / CAPITAL_LOSS_SURFACE row for the path.

## Where the code lives (rework)

| Concern | Site |
|---|---|
| Wiring (SET-ONCE) | `LiqQueue.setLqBackstop(registry, transmuter, sink)` |
| The seam the engine reads | `LiqQueue.totalBidSupply` = `escrowedBidSupply` + `virtualBidSupply` |
| Slot-walk integration | `LiqQueue.liquidate` STEP 3b (pot budget + junior cap) and STEP 4 (per-slot pro-rata split) |
| Fill + junior-first draw | `LiqQueue._fillVirtual` |
| Depth belief (global pot budget) | `LiqQueue._virtualDepth` / `_virtualSupply` |
| Burn (native + drawn, one site) | `LiqQueue.liquidate` STEP 5 |
| HP-46B recycle | `LiqQueue.liquidate` STEP 5b → `lqRecycleSink` |
| Never-overstate ledger primitive | `LqProfileRegistry.liquidateVirtual` / `seedDepthOf` / `potUsable` |
| Unit tests | `test/W6Stage3LqVirtualBid.t.sol` |
| Invariant gate | `test/invariants/LqVirtualBidInvariants.t.sol` |
