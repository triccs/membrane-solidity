# W6 — Transmuter-as-Liquidator: integration design of record

**Date:** 2026-07-22 · **Branch:** `feat/w3-redemption-engine`
**Rulings:** docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A9 HP-44..54.
**Architecture decision (owner, 2026-07-22): Option B — virtual bids via
`LqProfileRegistry`.** The transmuter's tranche CDT stays in the pot (it keeps
backing swaps/exits — the HP-49 double-dip), virtual bids are serviced at fill
via the HP-51 min-of clamp. This is what the W3 `LqProfileRegistry` was built
for; it requires touching the liquidation flow (an "engine change"), overriding
HP-49's early "no engine changes" simplification — which the owner acknowledged
is mutually exclusive with HP-51's "CDT stays in the pot".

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

## Value flow (Option B)

```
tranche depositor --toggleLqBid(asset,junior,amount,tier)--> Transmuter
    registers a VIRTUAL bid in LqProfileRegistry (escrow=VIRT), keyed to the
    depositor's tranche stake. Stake is NOT moved (double-dip: it keeps its
    tranche revenue-share + waterfall role AND backs the bid).

LqProfileRegistry.usableCdt() <-- TranchePotAdapter <-- cdt.balanceOf(transmuter)
    virtual depth = min(commitments, usableCdt × 80% HP-47), re-queried at fill.

liquidation of asset X (LiquidationEngine cascade):
    1. LiqQueue premium bids first (physical, competition → cheaper premiums)
    2. LqProfileRegistry virtual backstop: engine calls liquidationEvent(X,tier,
       need) → returns `consumed` CDT. Engine pulls `consumed` CDT FROM THE
       TRANSMUTER POT (new authorized path) to repay the liquidated debt.
    3. bad-debt cascade last (unchanged).
    Order is HP-45's "one more liquidity-source step behind an interface".

won collateral (for the consumed virtual bids) --> Auction (HP-46B recycle)
    --> proceeds --> tranche pot --> share rate rises (HP-44a: aggregate, the
    share rate captures the premium; no per-user collateral attribution for the
    transmuter's position).
```

## The three forks — resolved

**F1. Fill CDT flow — internal-pot var vs real transmuter CDT.**
The W3 `LqProfileRegistry` models virtual escrow with an internal `pot` var
(funded only by the standalone `fundPot`). In the real integration the CDT lives
in the transmuter. **Resolution:** the registry stays the DEPTH ledger only
(never-overstate accounting); `liquidationEvent` returns the `consumed` CDT
amount, and the CONSUMER (`LiquidationEngine`) pulls exactly `consumed` CDT from
the transmuter via a new authorized `drawForLiquidation(asset, junior, amount)`
path and uses it to repay the liquidated debt. The registry's internal-pot
decrement is bypassed for the transmuter path (the adapter's `usableCdt` is the
backing); `_potUsable` already takes `min(internal pot, external usableCdt)`, so
setting the internal pot high and relying on the external view is correct — but
the SET-ONCE `initialize(adapter)` wiring means the external view governs. Stage
3 adds a registry mode where a wired `lqPot` makes fills draw against the
external view rather than the internal var (small registry change, invariant
re-checked).

**F2. Collateral attribution — per-user vs pot/share-rate.**
HP-44a + HP-46B: the transmuter's won collateral accrues to the **pot**, and the
**share rate captures the premium** — aggregate, no per-user tracking. The
registry's per-cohort `sumSnapshot` (S) is therefore NOT the payout path for the
transmuter position; it remains depth bookkeeping. Per-user compounding is the
**wrapper-vault** product (a curator vault with an LQ-bidding strategy — standard
curator machinery, zero bespoke stability-pool tokenization, HP-49). Direct-LQ
depositors (physical, in LiqQueue) keep LiqQueue's existing per-user attribution.

**F3. Auction proceeds path — instant vs epoch-batched.**
`Auction` proceeds route via `RevenueDistributor.recordRevenue` →
`distribute()` → `Transmuter.addRevenue(asset, junior, amount)` — epoch-batched,
not same-block. **Resolution (v1):** accept the existing revenue path — proceeds
DO return to the tranche and raise the share rate, just epoch-deferred, which is
acceptable for a premium-compounding backstop. `Auction.startAuction` needs an
authorized caller holding the won collateral; the engine (or a thin recycler)
routes it. A same-block direct-to-tranche path is a v2 option if the deferral
proves material.

## HP-47 guards (must hold in Stage 3)

- Per-epoch cap on the usable fraction of pot CDT: the registry's `USABLE_NUM/DEN`
  = 80% clamp IS this cap; re-queried at fill.
- Junior-first consumption: the engine consumes junior-tranche-backed virtual
  depth before senior (matches the risk hierarchy).
- Premium fixed/bounded, not discretionary: tier is an election, premium per tier
  is bounded (LqProfileRegistry tiers).
- Stress hook: every liquidate→pull→auction→proceeds cycle must preserve
  `_assertRateNonDecreasing` (Transmuter.sol:2739) — the share rate never
  decreases except on spec'd bad-debt events. Extend the existing invariant
  harness, don't invent new.

## Staged plan

| Stage | Scope | Core-touch | Status |
|---|---|---|---|
| **1 — plumbing** | `TranchePotAdapter` (ILqPot over transmuter CDT); deploy `LqProfileRegistry` + adapter; `registry.initialize(adapter)`; deploy conformance | none (additive) | **DONE (this commit)** |
| **2 — per-user toggle** | Transmuter `toggleLqBid` → registry virtual bid (escrow=VIRT), double-dip; retract path | Transmuter (+bytecode; adapter-style helper if size-blocked) | designed, pending |
| **3 — consumption + recycle** | `LiquidationEngine` registry backstop step (junior-first) + `drawForLiquidation` pull from transmuter + won-collateral → Auction → tranche; F1 registry external-pot mode; HP-47 guards + rate-assurance | LiquidationEngine + Transmuter (frozen core) | designed, pending owner go on the frozen-core diff |

Stage 3 is the frozen-core change; it lands behind the formal-stack gate (extend
the Transmuter rate-assurance invariant harness) and a KNOWN-BY-DESIGN /
CAPITAL_LOSS_SURFACE row for the liquidation-backstop path.
