# W6 — Transmuter-as-Liquidator: integration design of record

**Date:** 2026-07-22 · **Reworked:** 2026-07-24 · **Branch:** `feat/w3-redemption-engine`
**Rulings:** docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A9 HP-44..54.

> ## ⚠️ OWNER CORRECTION (2026-07-22) — supersedes the F2 "aggregate + recycle" model
>
> Owner, verbatim:
> * *"the 'tranche' isn't earning anything. The user who's deposit it is is
>   earning the collateral and will claim it in the LQ just like every other LQ
>   deposit."*
> * *"junior first is unnecessary. from the user perspective its all prorata."*
>
> A tranche depositor's election is an **ORDINARY PER-USER LQ BID**:
> `Bid.user` **IS** the depositor; consumption at a premium is pro-rata across
> every bid in that slot (escrowed and virtual, junior and senior, no priority);
> won collateral belongs to the **depositor** and is claimed through the normal
> `claimLiquidations`. **The tranche earns NOTHING from a fill.**
>
> On a fill the consumed CDT comes **off that depositor's tranche position** —
> shares burned at the live rate. That is the fix for the live C6 failure: the
> previous build transferred CDT out while the ledger still claimed it, so a
> later `seniorRefillEscrow += consumed` reserved against CDT that was gone.
>
> **DELETED by this correction:** the whole recycle path (`lqRecycleSink`,
> auction pre-push, keeper top-up), junior-first draw ordering, and the F2
> "aggregate transmuter-owned position".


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

## Value flow (HP-49, owner-corrected — a per-user bid inside the queue)

```
tranche depositor --toggleLqBid(asset,junior,amount,tier)--> Transmuter
    (a) bound check: sum_tier elected <= userStakeCdt(user,asset,junior)
    (b) LiqQueue.submitVirtualBid(asset, tier, amount, DEPOSITOR, junior)
        -> a REAL Bid record whose `Bid.user` IS the depositor, seated in the
           shadow slot `slots[asset][VIRTUAL_SLOT_BASE + tier]`.
           NO CDT is escrowed (HP-51 virtual escrow).
    (c) LqProfileRegistry.seedVirtual(asset, tier, +amount) — the depth ledger
        and the HP-51 pot clamp, kept in exact lockstep with (b).
    Stake is NOT moved yet (double-dip: it keeps its tranche revenue-share +
    waterfall role AND backs the bid) — it moves ON FILL.
    The elected `tier` IS the LiqQueue premium slot (asset, premium) — 1:1.

LqProfileRegistry.potUsable() <-- TranchePotAdapter <-- cdt.balanceOf(transmuter)
                                                       MINUS seniorRefillEscrow
    virtual depth = min(elected, usableCdt x 80% HP-47), re-queried at fill.
    ONE budget across every tier of EVERY asset — that shared-pot budget IS the
    cross-asset never-overstate seam (a fill on A shrinks belief on B).

LiqQueue.totalBidSupply(asset)   = escrowed native bids + believed virtual depth
    ^ THE SEAM. The LiquidationEngine already sizes the collateral it seizes off
      this view (LiquidationEngine.sol:1542-1545), so NO ENGINE CHANGE is needed.

LiqQueue.liquidate(asset, maxAmount, sentAmount):   [ONE walk, ascending premium]
    per slot p:
      slotDepth   = escrowedNative(p) + virtualDepth(asset, p)
      consume     = min(slotDepth, remaining budget)
      vPart/nPart = consume split PRO-RATA between the two legs      <-- same slot,
      slotColl    = sentAmount x consume / wantTotal                     same rate
      vColl/nColl = slotColl split at the SAME ratio
      virtual leg : registry.liquidateVirtual(asset,p,vPart) -> granted
                    (re-clamped to the LIVE pot x 80%: a drained pot deflates
                     the fill, partial, NEVER phantom)
                    THEN per-depositor, pro-rata by their own bid size:
                      transmuter.drawForLiquidation(BID.USER, asset, BID.JUNIOR,
                                                    share) -> drawn
                      (clamped to that depositor's remaining stake; a depositor
                       who exited since electing simply under-delivers)
                    vColl is then credited PER BID at drawn_i / filled, i.e. the
                    same collateral-per-CDT rate every escrowed bid receives.
      native  leg : _drainSlot / _partialDraw with nColl  (UNCHANGED Liquity P/S)
    then: burn ALL consumed CDT (escrowed + drawn) -> amountReceived -> the
          engine's totalRepaid -> _lrDebtRepaid -> Cdp LIFO drain
          (`Cdp._applyPartialLiquidation`, contracts/Cdp.sol:2221-2240).
          [PROPOSAL D3, merged 2026-09-20: this memo used to name
           `_lastResult.debtRepaid`. That STORAGE struct is gone; the handoff is
           the TRANSIENT `_lr*` scalars, read back through the same
           `lastLiquidationResult()` view. Same value, same instant — but it
           survives only for the transaction that wrote it, so anything reading
           it in a LATER transaction (e.g. a test under `forge test --isolate`)
           now reads zeros.]

Transmuter.drawForLiquidation(user, asset, junior, c):   THE LEDGER MOVES TOO
    vtBurn = ceil(c * vault_token_supply / total_staked)   (CEIL: pro-protocol)
    userTranches[user][asset][junior] -= vtBurn
    vault_token_supply                -= vtBurn
    total_staked                      -= c
    lqElectedTotal[user][asset][junior] -= c   (bound survives the fill exactly)
    send c CDT to the queue (which burns it)
  => rate' = (staked-c)/(supply-vtBurn) >= staked/supply, so
     `_assertRateNonDecreasing` holds — HONESTLY: the claim on the CDT left with
     the CDT. Mirrors `exitVault`'s own pricing (Transmuter.sol exit STEP 3).

won collateral --> the DEPOSITOR's own Bid.pendingLiquidatedCollateral
    --> LiqQueue.claimLiquidations(asset, [bidId])  --> paid to the depositor.
    There is NO recycle, NO sink, and NO tranche upside from a fill. The
    depositor's principal was spent and converted into their collateral claim
    (Liquity stability-pool semantics).
```

## The three forks — resolved

**F1. Fill CDT flow — internal-pot var vs real transmuter CDT.**
The W3 `LqProfileRegistry` models virtual escrow with an internal `pot` var
(funded only by the standalone `fundPot`). In the real integration the CDT lives
in the transmuter. **Resolution:** the registry stays the DEPTH ledger only
(never-overstate accounting); it returns the `consumed` CDT amount, and the
CONSUMER — **the `LiqQueue`** (HP-49; NOT the engine) — pulls exactly `consumed`
CDT from the transmuter via the authorized
`drawForLiquidation(user, asset, junior, amount)` path — PER DEPOSITOR, burning
that depositor's shares for exactly the CDT that left — then burns it as part of
the same STEP-5 burn it already applies to escrowed bidder CDT. The registry's
internal-pot decrement is bypassed for the transmuter path (the adapter's
`usableCdt` is the backing) and tracked on `extPotDrawn` so the standalone
internal-pot invariants are untouched.

*Rework note:* the consumption primitive is `liquidateVirtual(asset, tier,
amount)`, NOT the batched `liquidationEvent`. `liquidationEvent` also sweeps the
registry's permissionless `seedNative` pool and every permissionlessly
`registerProfile`'d cohort — none of which is backed by CDT the queue can draw —
so its `consumed` would overstate the real backing at the LQ seam.
`liquidateVirtual` touches ONLY the slot's transmuter-backed depth, and
re-applies the `pot × 80%` clamp at fill. The per-DEPOSITOR split of the granted
amount is then done off the queue's own `Bid` records, so identity lives in one
place (the bid) and depth in the other (the registry), and the two are mutated in
lockstep by `toggleLqBid` / `untoggleLqBid` / the fill.

**F2. Collateral attribution — per-user. RESOLVED BY OWNER CORRECTION
(2026-07-22); the earlier "aggregate pot / share-rate" answer is WITHDRAWN.**
The won collateral belongs to the **depositor whose position funded the fill**,
not to the pot and not to the tranche. Mechanically:

* `toggleLqBid` creates a REAL `LiqQueue.Bid` with `Bid.user == depositor`
  (`LiqQueue.submitVirtualBid`). Bids live in the shadow slot index
  `slots[asset][VIRTUAL_SLOT_BASE + premium]` so every existing per-slot
  primitive — `bidIndex`, `_removeBid`, `pendingCollateral`, `_accrueBid`,
  `claimLiquidations`, the `claimableCollateral` aggregate — applies verbatim.
* Within a slot the virtual leg is split PRO-RATA by bid size, and each
  depositor's CDT is drawn from THEIR OWN position. The shadow slot's Liquity
  P/S accumulators are deliberately left at genesis (P = 1e18, S = 0) and the
  leg is settled by DIRECT per-bid writes: the CDT for each bid comes from a
  different position and an individual draw can come up short, which a single
  uniform P/S decay cannot express. At genesis P/S the shared compute-on-read
  helpers degrade to the identity, so the read paths stay correct.
* What is shared with the escrowed bids is the **rate**:
  `vColl / vFilled == nColl / nFilled` in every slot (the owner's requirement,
  asserted by `invariant_same_premium_same_prorata_rate`), and within the
  virtual leg each depositor gets `vColl × drawn_i / filled`.
* There is **no `lqRecycleSink`**, no auction pre-push, and no keeper top-up.

Per-user *compounding* remains the **wrapper-vault** product (a curator vault
whose strategy is LQ bidding — `contracts/vaults/rulevaults/LqBidderVault.sol`).
The wrapper simply IS the depositor: it holds the position, its own `Bid.user` is
the vault address, and it claims and compounds.

**F3. Auction proceeds path — MOOT.** There are no proceeds to route: the
collateral never becomes tranche revenue. It is credited to the depositor's own
bid and drawn by `claimLiquidations`, in kind, on their own schedule. If a
depositor wants cash they sell it themselves (or use the wrapper vault, which
sells promptly and compounds). `Auction.startAuction`'s
`owner | positionsContract | stakingContract` gate
(`contracts/Auction.sol:420-423`) is therefore no longer on the critical path at
all — the blocker that forced the deferred OPTION-B push simply disappears with
the recycle.

## HP-47 guards (must hold in Stage 3)

- Per-epoch cap on the usable fraction of pot CDT: the registry's `USABLE_NUM/DEN`
  = 80% clamp IS this cap; re-queried at fill.
- ~~Junior-first consumption~~ **DELETED (owner, 2026-07-22): "junior first is
  unnecessary. from the user perspective its all prorata."** There is no
  junior/senior ordering anywhere. Junior- and senior-backed bids at the same
  premium are peers and are consumed strictly pro-rata by bid size; the premium
  ladder is the only ordering in the system. Asserted by
  `test_NoJuniorFirst_JuniorAndSeniorConsumedProRata`.
- Per-depositor never-overstate: a draw is clamped to the depositor's own
  remaining stake (`Transmuter.drawForLiquidation` returns what it honoured), so
  a depositor who exited since electing under-delivers rather than underflowing.
  Belief may overstate after an `exitVault`; a FILL never can.
- Premium fixed/bounded, not discretionary: the premium IS the depositor's
  elected LQ premium slot, structurally bounded by `LiqQueue.MAX_PREMIUM` (50)
  and by the queue's per-asset `maxPremium`. There is NO engine-side schedule and
  no owner lever. (The reverted HP-45 build carried a code constant
  `_tierPremiumWad` = 1/5/10% — that schedule no longer exists anywhere.)
- Stress hook: every fill must preserve `_assertRateNonDecreasing` — the share
  rate never decreases except on spec'd bad-debt events. The share burn is
  CEIL-rounded precisely so this holds for every NON-PARTICIPATING depositor
  (the drawing user eats the rounding dust). Asserted by
  `invariant_backstop_rate_nondecreasing`, which now models the corrected cycle
  (`drawForLiquidation(user, ...)` alone; there is no `addRevenue` leg).

## Staged plan

| Stage | Scope | Core-touch | Status |
|---|---|---|---|
| **1 — plumbing** | `TranchePotAdapter` (ILqPot over transmuter CDT); deploy `LqProfileRegistry` + adapter; `registry.initialize(adapter)`; deploy conformance | none (additive) | **DONE (this commit)** |
| **2 — per-user toggle** | Transmuter `toggleLqBid` → registry virtual bid (escrow=VIRT), double-dip; retract path | Transmuter (+bytecode; adapter-style helper if size-blocked) | designed, pending |
| ~~**3 (HP-45)** — separate engine cascade step~~ | ~~`LiquidationEngine._step4b_lqProfileBackstop` + engine-side premium schedule~~ | ~~LiquidationEngine (frozen core)~~ | **BUILT `6175c3c`, REVERTED 2026-07-24 — SUPERSEDED by HP-49** |
| ~~**3 (F2 aggregate)** — one transmuter-owned virtual blob + recycle~~ | ~~aggregate `seedVirtual` position, winnings → `lqRecycleSink` (Auction) → tranche; junior-first `drawForLiquidation`~~ | ~~LiqQueue + registry~~ | **BUILT `87cc9c0`/`d2034c8`, REWORKED 2026-07-22 — SUPERSEDED by the owner correction** |
| **3 — PER-USER LQ bids, share-burning fill** | `toggleLqBid` creates a real `Bid` owned by the depositor; the slot walk consumes it pro-rata with escrowed bids at the SAME rate; per-depositor `drawForLiquidation(user, ...)` BURNS THAT DEPOSITOR'S SHARES for exactly the CDT that left; winnings credited per bid and claimed via `claimLiquidations`; no recycle, no junior-first | LiqQueue + Transmuter (`drawForLiquidation` signature + ledger). **LiquidationEngine: ZERO change** | **DONE (owner-corrected rework)** |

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
| Wiring (SET-ONCE) | `LiqQueue.setLqBackstop(registry, transmuter)` — no sink |
| The seam the engine reads | `LiqQueue.totalBidSupply` = `escrowedBidSupply` + `virtualBidSupply` |
| Per-user bid write surface | `LiqQueue.submitVirtualBid` / `retractVirtualBid` (transmuter-only) |
| Where a depositor's bid lives | `slots[asset][LiqQueue.VIRTUAL_SLOT_BASE + premium]`, `Bid.user == depositor` |
| Slot-walk integration | `LiqQueue.liquidate` STEP 3b (ONE shared pot budget) and STEP 4 (per-slot pro-rata split) |
| Fill + per-depositor draw | `LiqQueue._fillVirtual` |
| Per-depositor collateral credit | `LiqQueue._creditVirtualCollateral` |
| The ledger decrement (the C6 fix) | `Transmuter.drawForLiquidation(user, asset, junior, amount)` |
| Depositor claims their winnings | `LiqQueue.claimLiquidations` (unchanged) |
| Depth belief (global pot budget) | `LiqQueue._virtualDepth` / `_virtualSupply` |
| Burn (native + drawn, one site) | `LiqQueue.liquidate` STEP 5 |
| Never-overstate ledger primitive | `LqProfileRegistry.liquidateVirtual` / `seedDepthOf` / `potUsable` |
| Unit tests | `test/W6Stage3LqVirtualBid.t.sol`, `test/TransmuterW6.t.sol` |
| Invariant gate | `test/invariants/LqVirtualBidInvariants.t.sol` |
