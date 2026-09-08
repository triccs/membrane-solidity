# Autonomous Oracle Risk Register — Permissionless Oracle Selection

**Date:** 2026-08-16 · **Repo:** membrane-solidity (branch `feat/auction-liquidation-fee-and-modes`, off master `fada45f`)
**Scope:** The risk surface of letting non-owners cause new price feeds to be
installed — the autonomous-onboarding oracle path that already ships
(LtvDisco → `Oracle.setRouteOracle`), and the **planned** `OracleTemplateFactory`
that generalizes it to ERC-4626-unwrap and PT-discount source types.

**This is an analytical register, not an implementation.** It enumerates
attack vectors against permissionless oracle selection, states the in-code (or
planned) bound on each, and records the residual an owner must accept or close.
It follows the register form of `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md`:
numbered vectors with stable IDs (cite as **AOR-N**, never renumber), each with
**Vector / Bound / Residual**, then a residual-risk summary table and explicit
open questions. Where a bound is not yet built, it is marked **[PLANNED]** and
must not be cited as a live control.

---

## Verdict

**Permissionless oracle *code* is a solved problem; permissionless oracle
*parameters and backing assets* are not.** The chassis already forbids a lister
from supplying oracle logic — every price source is protocol-authored, and the
one autonomous path (LtvDisco route pushes) can only assemble a median of
UniV3-TWAP routes it did not write (`Oracle.sol:868-905`). That kills the
malicious-code class outright (AOR-1). What survives is entirely *economic*:
a lister can still choose a **thin or self-created pool** to feed a
protocol-authored TWAP (AOR-2), or — under the planned factory — a **4626 share
token or PT that itself lies** through its `convertToAssets`/`previewRedeem`
surface (AOR-3/4/5/6). Those attacks route through honest code reading a
dishonest input. They are bounded, not eliminated, by the onboarding
containment (40% start LTV, borrow ≤ tranche stake, 90-day withdraw lock —
`Collateral.sol:167-215, 393-420`), the planned growth clamp, and per-family
caps. The single structural weakness is the interaction with the relative
liquidation buffer (AOR-8): the recovery margin is a *constant* 3.85% of
value that **thins as voted LTV rises**, and at the 90% hard cap it (6.4%)
sits below the worst PT clearing discount observed in the field (~7%).

---

## 1. What "autonomous oracle selection" means here

Three tiers of who can cause a feed to exist, from most to least trusted:

| Tier | Who acts | What they control | Where |
|---|---|---|---|
| **Owner add** (LAUNCH-ONLY, dies at renounce) | Protocol owner — genesis wiring only | Full `OracleSource` — pool, TWAP window, quote path | `Oracle.addAsset` / `editAsset` / `removeAsset` / `setAdapterSource` / `setOracleFactory` — all `onlyOwner` (`Oracle.sol:207+`); reject any window `< MIN_TWAP_SECS` = 3600s. **NOT an ongoing tier:** per the 2026-08-16 autonomy ruling these `onlyOwner` paths are genesis wiring that **dies at `renounceOwnership()`** (`AccessControl.sol:173`, gated on `initialize()` having run). Post-renounce, the ONLY way a feed comes into existence is Tier-2 (autonomous route push) or Tier-3 (template instantiation). Adding a genesis asset after renounce is a protocol redeploy, not an admin action. |
| **Autonomous route push** (LIVE) | LtvDisco, driven by depositor votes | The *active set* only — up to 5 UniV3 pools whose median TWAP becomes the price. Cannot supply code, cannot supply a non-UniV3 source, cannot drop the 1h TWAP floor. | `Oracle.setRouteOracle` — `onlyLtvDisco` (`Oracle.sol:868-874`); `activeRoutes.length ≤ 5` (`:875`); `twapSecs ≥ MIN_TWAP_SECS` (`:876`); read reports the median across survivors (`:1023-1041`). |
| **Template instantiation** ([PLANNED]) | Any autonomous lister | *Parameters only* against a protocol-authored template (UniV3-TWAP / ERC-4626-unwrap / PT-linear-discount). Code selection is impossible — the factory dispatches by template id, not by lister-supplied address. | `OracleTemplateFactory` [PLANNED]; `Adapter4626Base` [PLANNED]. |

Note the pluggable-adapter interface (`contracts/interfaces/IOracleSource.sol`,
with `UniswapV3Adapter.sol` / `ChainlinkAdapter.sol`) exists but has **zero
production consumers** — `.readPrice(` is called only from
`test/OracleAdapters.t.sol`. The planned factory is the intended first real
consumer; today the live autonomous surface is *only* the UniV3-TWAP median
route. `ChainlinkAdapter.canBePrimary()` already encodes that a feed can never
stand alone (`IOracleSource.sol:8-11, 24-27`) — a policy the factory inherits.

> **AMENDED 2026-08-16 (owner autonomy ruling) — the four residual Oracle
> governance powers were autonomized; `Oracle` now has ZERO governance
> callsites** (`grep onlyGovernance contracts/Oracle.sol` ⇒ empty). This
> register enumerated who can cause a *feed* to exist; the complementary
> operator surface — who could *override* a feed's price or breaker — is now
> closed too:
>
> | Former power | Prior auth | Disposition (2026-08-16) |
> |---|---|---|
> | `setFallbackPrice` | `onlyGovernance` | **DELETED.** No operator price-setting; the fallback tier is a live short-window UV3 query of the same pool (`_readUniswapWindow(src, fallbackStalenessS)`), so no human can inject a number. |
> | `forceClearFallback` | `onlyGovernance` | **DELETED.** Existed only to re-anchor a stored operator fallback (OR-6); with no stored fallback there is nothing to clear. |
> | `resetCircuitBreaker` | `onlyGovernance` | **Permissionless, bounded.** Anyone may reset once the on-chain `_deviationSignal` reconverges to `≤ maxDeviationPct` (trip/reset hysteresis). No standing governance power. |
> | `minQuoteLiqUsd` (AOR-2 / AOR-OQ-2 depth floor) | (implied governance) | **Launch-frozen.** `setMinQuoteLiqUsd` is `onlyOwner` launch-wiring that dies at `renounceOwnership()`; post-renounce the per-quote floors are immutable. |
>
> Net effect on the vectors below: the price/breaker path carries no
> emergency-operator override, so AOR-2's residual is bounded *only* by the
> autonomous controls (TWAP floor, medianization, onboarding containment) with
> no governance backstop — consistent with the register's Verdict. AOR-OQ-2
> (the missing per-route minimum-liquidity floor) is the live gap here; the
> `minQuoteLiqUsd` floor that partially addresses it is itself launch-frozen,
> so its calibration must be right at genesis.

---

## 2. Vectors

### AOR-1 — Malicious oracle *code* supplied by a lister

- **Vector.** A permissionless lister points the protocol at a contract they
  wrote whose `latestPrice()`/`readPrice()` returns whatever benefits them —
  the textbook "own oracle" attack. If listing accepted an arbitrary source
  address, one call mints against a fabricated price.
- **Bound.** **Structurally impossible on every tier.** `addAsset` is
  `onlyOwner` (`Oracle.sol:207`). The autonomous path (`setRouteOracle`,
  `onlyLtvDisco`, `Oracle.sol:868`) accepts a `V3PoolSelector.Route[]` — pool
  addresses interpreted by the protocol's *own* UniV3 TWAP reader, never a code
  pointer. The [PLANNED] factory dispatches on a template **id** to
  protocol-authored, owner-deployed adapter code; a lister supplies data params
  only. Codehash/factory gating suffices here (and a codehash allowlist is not
  even needed) precisely because the lister never gets to name an address that
  is *called as code* — the only lister-named addresses are *read as data*
  (a pool to `observe()`, a 4626 vault to `convertToAssets()`), and those are
  the subject of AOR-2/3, not this vector. The distinction is the whole game:
  gating *which code runs* is trivial; gating *which data that code trusts* is
  the residual register below.
- **Residual.** ~Zero for code substitution. Reintroduced only if the factory
  ever lets a lister register a *new template implementation* permissionlessly.
  **AMENDED 2026-08-16 (autonomy ruling) — supersedes the earlier "keep
  `registerImplementation` `onlyOwner`" recommendation.** The template *set* is
  not held immutable by a perpetual owner gate (that would be "owner-gated
  forever", which the ruling forbids); it is held immutable by **shape 2 — a
  template-FROZEN factory**. `OracleTemplateFactory.registerTemplate` is
  launch-wiring that the owner **seals with a one-way `freezeRegistration()`
  latch** (`contracts/oracle/OracleTemplateFactory.sol`); after the freeze the
  template set can NEVER change, so which adapter *code* families exist is fixed
  for the life of the factory. Adding a new template family later = deploy a NEW
  factory + re-point `Oracle.oracleFactory` (a versioning event), NOT an
  `onlyOwner` call on a live contract. This gives the same "no malicious code"
  guarantee with no standing admin power — the freeze is the autonomous
  substitute for "onlyOwner forever."
  **AMENDED AGAIN 2026-08-25 (owner ruling) — supersedes, IN INTENT, the
  "template set sealed FOREVER by shape 2" resting state above.** Oracle adapter
  TEMPLATES stay evolvable post-launch: the owner registers new templates directly
  with **NO vote** (pre-renounce, unchanged), and **MBRN voting from the LtvDisco
  stake** becomes the durable **post-renounce** path. The resting state is now
  **vote-gated**, not **frozen** — which also NARROWS the 2026-08-16 autonomy
  ruling that produced the text above, because an MBRN-staked vote is not a
  standing admin power and so is an allowed resting state where previously only
  the freeze was. **⚠ NOT BUILT: `TemplateVote` is a dated design ruling with a
  memo, not code — there is no `TemplateVote.sol`.** Everything above stays LIVE
  CURRENT BEHAVIOUR until it ships: the latch is real, one-way and permanent in
  the deployed `OracleTemplateFactory`, and this bound must still be cited as a
  live control on exactly that basis. Note the immutability correction the ruling
  rests on: `registerTemplate` only flips an enable-bit for kinds already compiled
  into the immutable factory, so it can NEVER add new adapter *code* — the real
  lever is making **`Oracle.setOracleFactory`** vote-executable (adopt a NEW
  factory carrying the new template code), with **`setAdapterSource`**
  vote-executable too, or new templates would be registerable yet un-attachable to
  any denom. Follow-ons: **TV-R1** vote weight = the LtvDisco capital-at-risk
  accumulator (MBRN staked behind live assets and slashable; idle wallet MBRN
  carries **zero** weight — deliberately keeping the one lever that can install new
  pricing code with the parties who lose money when it misprices); **TV-R2** that
  weight is block-number checkpointed and snapshotted at proposal creation;
  **TV-R3** the whole stack is a **LAUNCH BLOCKER**, needing LtvDisco and Oracle
  code changes that cannot be installed after `renounceOwnership()`. The AOR-1
  residual is **unchanged in shape but re-scoped**: "~Zero for code substitution"
  will continue to hold only because the vote payload is deliberately narrow
  (`registerTemplate` / `setAdapterSource` / `setOracleFactory` only, never an
  arbitrary batch) and a voter still cannot supply code directly — only adopt a
  factory whose templates a 33%-quorum / 66%-threshold stake vote approved. Sizing
  the new residual (what a captured supermajority can install) is work this
  register does not yet cover. → **Canonical source:
  `docs/TEMPLATE-VOTE-DESIGN.md`** (rulings §7, build order §8).

### AOR-2 — Thin or attacker-created UniV3 pool feeding an honest TWAP

- **Vector.** The lister cannot write the oracle, but they choose *which pool*
  the protocol-authored TWAP reads. Spin up a UniV3 pool for the asset, seed it
  thinly, and either (a) list it at a mispriced ratio so the mark is wrong from
  block one, or (b) manipulate its price across the TWAP window to move the mark
  at borrow/liquidation time.
- **Bound.** TWAP manipulation cost scales with *pool liquidity × window ×
  arbitrage bleed*. To shift an N-second arithmetic-mean tick by δ, the attacker
  must hold spot displaced for the full window, paying (i) the swap to move
  price into the thin book, (ii) the LP fee each block, and (iii) arbitrage
  giveback every block others correct it — so cost ≍ liquidity·δ·(blocks in
  window), and a 1h window (`MIN_TWAP_SECS` = 3600, ~300 blocks) makes a
  single-block flashloan useless. The chassis adds two multipliers: the
  **1h-per-route TWAP floor** (`Oracle.sol:161, 388-389`) and **medianization
  across up to 5 routes** — "manipulating one route cannot move the median"
  (`Oracle.sol:388-389, 733-740, 1023-1041`); a broken/zero-reading route is
  dropped, not counted (`Oracle.sol:931`). Attacking the mark then requires
  simultaneously displacing ≥⌈n/2⌉ of the survivor pools for a full hour.
- **Residual.** **Non-trivial and parameter-dependent.** The median defends
  against corrupting *one* route but not against a lister who seeds the *whole
  survivor set* thinly (all 5 routes cheap to move in concert), nor against a
  correctly-priced-but-shallow pool that a large liquidation itself moves. The
  missing control is a **minimum-liquidity / harmonic-mean-depth check per
  route** before a route may enter the active set — the code drops zero-reading
  routes but does not floor liquidity. Until that exists, the true bound is the
  onboarding containment (40% LTV, borrow ≤ tranche stake), not the TWAP.
  → open as **AOR-OQ-2**.

### AOR-3 — Malicious 4626 vault lying in `convertToAssets`/`previewRedeem` (the asset *is* the oracle) [PLANNED path]

- **Vector.** Under the ERC-4626-unwrap template, the share token's own
  `convertToAssets(1e18)` *is* the price primitive: mark(share) =
  sharePrice × mark(underlying). If the lister controls the vault, they inflate
  the reported share price (return a rich `convertToAssets`/`previewRedeem`),
  borrow against the inflated mark, and walk — the attack surface is the listed
  asset itself, not a pool.
- **Bound [PLANNED].** Four independent clamps compose:
  1. **Growth clamp** (`Adapter4626Base`): an *increase* in reported share
     price is accepted only up to `last × (1 + maxRate·Δt)` — a share price
     cannot jump; it can only ratchet at the template's max-yield rate. A vault
     claiming a 10× jump is read as the clamped value, so the borrow is sized to
     honest yield, not to the lie.
  2. **Independent underlying leg**: mark(underlying) is priced via the
     **TWAP path only** — the vault cannot also lie about what its assets are
     worth; the lie is confined to one multiplicand and bounded by clamp #1.
  3. **40% start LTV** (`MAX_STARTING_LTV` = 4e17, `Constants.sol:175`;
     enforced `Collateral.maybeOnboard`, `Collateral.sol:189-190`): even a mark
     inflated to the clamp ceiling over-borrows against 40 c on the dollar, not
     90.
  4. **Borrow ≤ tranche stake, 90-day withdraw lock**: during the window a
     position cannot borrow more than the tranche lent against the asset
     (`requireBorrowAllowed`, `Collateral.sol:406-420`) and cannot withdraw for
     90 days (`requireWithdrawAllowed`, `Collateral.sol:393-399`;
     `ONBOARDING_WINDOW_DURATION` = 90 days, `Collateral.sol:59`). The
     attacker's *own capital is locked* for the window — the mark lie has to
     out-run a 90-day clock and a stake ceiling to profit.
- **Residual.** The clamp bounds *how fast* a lie can be told, not *whether*.
  A patient attacker who ratchets the share price up at exactly `maxRate` for
  the full 90-day window builds a mark divergence of `maxRate × 90d` from the
  realizable value with no clamp trip, then defaults when the window opens. The
  bound holds only if `maxRate` is set below any plausible sustained real yield
  and the realizability probe (AOR-5) actually fires. → **AOR-OQ-3**.

### AOR-4 — Donation / first-depositor share-price inflation on a near-empty vault [PLANNED path]

- **Vector.** The classic 4626 inflation attack repurposed as an oracle attack:
  on a vault with tiny `totalSupply`, a direct token **donation** to the vault
  (or a 1-wei-share first deposit) spikes `convertToAssets(1e18)` discontinuously
  — assets rise, supply does not. If listed at that moment the share mark is
  arbitrarily high with no swap having moved a pool.
- **Bound [PLANNED].** Same growth clamp as AOR-3 blunts the *upward* spike
  (a donation-driven jump exceeds `last × (1+maxRate·Δt)` and is clamped to the
  ceiling), plus the **`previewRedeem`/`maxWithdraw` realizability probe**: the
  adapter marks at the *redeemable* value, so a donation that inflates
  `convertToAssets` but is not actually withdrawable (`maxWithdraw` unchanged)
  does not move the accepted mark. Near-empty vaults are additionally filtered
  by requiring a minimum realizable `maxWithdraw` before a mark is honored.
- **Residual.** The realizability probe defeats the *non-withdrawable* donation
  but not a genuine donation that IS withdrawable pro-rata (attacker donates,
  then owns most shares, so most of the donation is theirs to redeem) — that
  reduces to AOR-3's patient-ratchet with a funding cost equal to the donated
  amount, self-punishing at small size. The residual is the **cold-start
  window**: the first mark after listing has no `last` to clamp against; the
  seed value must come from the underlying-TWAP leg, never from the vault's own
  first `convertToAssets`. → **AOR-OQ-3**.

### AOR-5 — Clamp-griefing: adversarial donations to freeze upward marks (DoS on honest borrowers) [PLANNED path]

- **Vector.** The growth clamp cuts both ways. A griefer who does *not* hold the
  position can repeatedly **donate** to a legitimate 4626 vault so its reported
  share price keeps bumping the `last × (1+maxRate·Δt)` ceiling. Each donation
  trips the clamp, pinning the accepted mark at the stale ceiling while the true
  share price runs ahead — honest borrowers' collateral is under-marked, their
  borrowing capacity frozen, and in a real yield spike they are needlessly
  liquidation-adjacent. This is a liveness attack, not a theft.
- **Bound [PLANNED].** The clamp is **asymmetric by design**: it constrains
  *upward* marks only; downward moves are instant (`instant downward marks`).
  So the griefer can suppress capacity but can never push a victim *past*
  liquidation via the clamp — the worst outcome is denied upside, not a forced
  loss. Clamp lag is self-healing: once donations stop, the accepted mark
  catches up at `maxRate` per unit time.
- **Residual.** **Real and unpriced.** Griefing cost = the donated principal
  (recoverable by the griefer as a vault shareholder, so near-free at scale),
  and the harm — frozen borrow capacity, unnecessary liquidation risk during a
  genuine yield spike where honest share price legitimately outruns `maxRate` —
  falls on honest users. The clamp cannot distinguish an adversarial donation
  from a real yield jump; both look like "share price rose faster than
  `maxRate`." Mitigations (a hysteresis band, a donation-detection heuristic via
  `totalAssets` deltas without a corresponding strategy report, or simply a
  `maxRate` set generously above real yield so honest spikes never clamp) each
  trade AOR-3 tightness against AOR-5 liveness. This is the core clamp tension
  and it has no free setting. → **AOR-OQ-4**.

### AOR-6 — PT linear-discount basis risk (oracle marks above market) [PLANNED path]

- **Vector.** The PT (principal-token) template marks a fixed-maturity token by
  a **linear discount** to par: mark = par × (1 − discountRate × timeToMaturity).
  When the market's *implied yield* on the PT exceeds the template's fixed
  discount slope, the oracle marks the PT **above** its secondary-market price —
  a borrower can borrow against par-minus-a-little while the token trades lower,
  and the gap is uncollateralized until maturity or liquidation.
- **Bound.** The mechanism is **empirically validated at scale.** Morpho's
  linear-discount PT oracle ran ~18 months across the PT collateral set; the
  owner's stage41 backtest records **521 PT liquidations totaling $39M**, with
  **$1,979 average bad debt per liquidation event** — i.e. the discount basis
  held through real liquidations, clearing at close to mark. The USD0++ depeg —
  the adversarial stress case — **cleared at realized/oracle ≥ 0.975**, a
  <2.5% mark-to-realized gap even through a depeg. Critically, the material
  losses in that record came **not from the oracle basis but from underlying
  credit**: the RLP exposure lost **$5.7M** to the *collateral's own*
  insolvency, which is AOR-7, not an oracle-marking failure. Linear-discount
  basis risk, in the field, is a ~2.5%-tail phenomenon the liquidation buffer
  is meant to absorb.
- **Residual.** Bounded but **coupled to AOR-8.** The observed worst clearing
  discount (~2.5–7% across the tail) is the number that must sit *inside* the
  liquidation recovery margin. It usually does; where it does not — at high
  voted LTV, per AOR-8 — the basis becomes bad debt. Per-issuer/per-maturity
  caps keep any single PT's basis blow-up bounded to a family. → **AOR-OQ-1**.

### AOR-7 — Underlying-credit insolvency (no oracle survives it)

- **Vector.** The listed asset's *backing* goes bad: the 4626 vault's strategy
  is exploited, the PT's issuer defaults, the stablecoin underlying depegs
  permanently. Every clamp, TWAP, and discount curve above marks the *price*;
  none marks *solvency*. A correctly-functioning oracle will faithfully report
  the price of a worthless asset all the way down — and the RLP $5.7M loss in
  the Morpho record (AOR-6) is exactly this: the oracle worked, the credit
  didn't.
- **Bound.** **No oracle mechanism bounds this — only exposure caps do.**
  Per-family caps (per-issuer, per-maturity, per-strategy) are the sole control:
  they cap the *system's* loss to a fraction of one credit's collapse, and
  compose with the 40% start LTV and borrow-≤-tranche-stake window that cap a
  *new* asset's blast radius during its riskiest phase
  (`Collateral.sol:189, 406-420`). The onboarding window is, in effect, a
  probation period against exactly this.
- **Residual.** **Irreducible.** The register's honest statement: autonomous
  listing cannot make a bad credit safe; it can only bound how much of the book
  one bad credit reaches. The residual is entirely a **caps-calibration**
  question, and caps live outside the oracle. Sizing per-family caps against
  plausible correlated-default scenarios is the open work. → **AOR-OQ-5**.

### AOR-8 — Interaction with the relative liquidation buffer (the structural weakness)

- **Vector.** Every vector above is ultimately absorbed (or not) by the gap
  between the mark and the liquidation threshold. That gap is **not constant in
  value terms** — it is a constant *fraction*, and it *shrinks as voted LTV
  rises*. The immediate-liquidation threshold is
  `threshold = avgMaxLtv × (1 + avgMaxThresholdToDelay)`
  (`LiquidationEngine._immediateThreshold`, `LiquidationEngine.sol:2065-2067`:
  `avgMaxLtv + mulRatio(avgMaxThresholdToDelay, avgMaxLtv, 1e18)`). At the
  design's 4% delay buffer this is `maxLTV × 1.04`, so the **price tolerance is
  a constant 3.85%** of value regardless of asset — `(1.04 − 1)/1.04 = 0.0385`.
  Because the buffer is *relative* to `avgMaxLtv`, a **voted-LTV increase moves
  the threshold up in lockstep**, thinning the recovery margin between the
  threshold and full collateral value exactly when leverage is highest.
- **Bound.** The `MAX_LTV_HARD_CAP` = 9e17 (90%, `Constants.sol:23`) caps how
  far voted LTV can push the threshold. At the cap: threshold = 0.90 × 1.04 =
  0.936, so the **recovery margin is 6.4%** of value (1 − 0.936).
- **Residual.** **The binding one.** 6.4% at the hard cap is **below the worst
  observed PT clearing discount (~7%, AOR-6)** — meaning a PT (or any asset)
  listed near the 90% cap can, in the tail, clear a liquidation *below* the debt
  and generate bad debt *even though the oracle behaved correctly*. The relative
  buffer was tuned for a constant fractional tolerance; it silently under-
  provisions for high-LTV assets whose realizable-price tail exceeds 6.4%.
  Two levers, both outside the oracle: (a) cap voted LTV *per source type*
  below 90% for discount/unwrap assets so the margin stays above their tail
  (a UniV3-TWAP dollar and a PT should not share a 90% ceiling), or (b) make
  `avgMaxThresholdToDelay` a function of source-type tail rather than a flat 4%.
  → **AOR-OQ-1**, the highest-priority open question.

---

## 3. Residual-risk summary

| ID | Vector | Bound (control) | Residual after bound | Severity of residual |
|---|---|---|---|---|
| AOR-1 | Malicious oracle *code* | Launch-only owner add (dies at renounce); autonomous path is data-not-code; template set held immutable by a one-way `freezeRegistration()` latch (shape 2, not perpetual `onlyOwner`) — ⊘ **amended in intent 2026-08-25**: the seal is no longer meant to be permanent; a Disco-MBRN vote will re-point `setOracleFactory`. **NOT BUILT** — the latch is live and permanent in deployed code today, so the bound as written stays citable | ~Zero; adding a template family = new factory redeploy, not a live admin call. ⊘ Post-TemplateVote the redeploy becomes a governed 33%/66% stake vote over a narrow payload (`registerTemplate` / `setAdapterSource` / `setOracleFactory`); the "captured supermajority" residual is **not yet sized** | **Closed** — ⊘ re-opens for re-assessment when TemplateVote ships (see AOR-1 residual, AOR-OQ-6) |
| AOR-2 | Thin/attacker UniV3 pool → honest TWAP | 1h TWAP floor + ≤5-route median; zero-routes dropped | No min-liquidity floor; whole-survivor-set seeding; large-liq self-impact | **Medium** — parameter risk |
| AOR-3 | 4626 vault lies in `convertToAssets` | [PLANNED] growth clamp + independent underlying TWAP leg + 40% LTV + borrow≤stake + 90d lock | Patient ratchet at `maxRate` over the 90d window | **Medium** — bounded by `maxRate` calibration |
| AOR-4 | Donation / first-depositor share inflation | [PLANNED] growth clamp + `previewRedeem`/`maxWithdraw` realizability probe + min realizable filter | Withdrawable-donation case; cold-start seed must come from underlying TWAP | **Low–Medium** |
| AOR-5 | Clamp-griefing (donation DoS) + clamp lag in real spikes | [PLANNED] asymmetric clamp (instant down, never forces liquidation); self-heals | Near-free liveness attack; clamp can't tell grief from real yield spike | **Medium** — liveness, not solvency |
| AOR-6 | PT linear-discount basis (mark > market) | Empirically validated (Morpho 18mo: 521 liq / $39M / $1,979 avg; USD0++ ≥0.975); per-family caps | ~2.5–7% tail basis, coupled to AOR-8 margin | **Low–Medium** — proven mechanics |
| AOR-7 | Underlying-credit insolvency | **No oracle bound** — per-family caps + onboarding probation only | Irreducible; RLP $5.7M is the field example | **Structural** — caps only |
| AOR-8 | Relative liquidation buffer thins with voted LTV | `MAX_LTV_HARD_CAP` 90% ceiling; constant 3.85% tolerance | 6.4% margin at cap < ~7% PT tail → oracle-correct bad debt | **High** — the binding weakness |

**The three most binding residuals** (see summary at end):
AOR-8 (margin < tail at high LTV), AOR-7 (no oracle survives bad credit),
AOR-2 (no min-liquidity floor on autonomous routes).

---

## 4. Open questions (AOR-OQ-N — each gates the planned factory)

| ID | Question | Notes |
|---|---|---|
| AOR-OQ-1 | **Should voted LTV be capped *per source type*, below the global 90%, so the recovery margin exceeds each type's realizable-price tail?** | The binding question. At 90% the 6.4% margin is under the ~7% PT tail (AOR-6/AOR-8). Options: per-type LTV ceiling, or make `avgMaxThresholdToDelay` tail-indexed instead of flat 4%. Decide before any discount/unwrap template lists at high LTV. |
| AOR-OQ-2 | **What minimum-liquidity / depth floor must a UniV3 route clear to enter the autonomous active set?** | Today routes are dropped only for zero/broken reads (`Oracle.sol:931`), not for thinness. The median defends one corrupted route, not a uniformly thin survivor set. Needs a harmonic-mean-depth or TWAL floor per route. |
| AOR-OQ-3 | **What is `maxRate` (the 4626 growth-clamp slope), and what seeds the first mark?** | `maxRate` sets the AOR-3/AOR-5 tradeoff: too low freezes honest yield (grief-prone), too high lets a patient ratchet through. Cold-start mark must come from the underlying TWAP leg, never the vault's own first `convertToAssets` (AOR-4). |
| AOR-OQ-4 | **How does the clamp distinguish an adversarial donation from a genuine yield spike?** | AOR-5 has no free setting. Candidates: hysteresis band, `totalAssets`-delta-without-strategy-report heuristic, or a deliberately generous `maxRate`. Each trades AOR-3 tightness for AOR-5 liveness. |
| AOR-OQ-5 | **How are per-family (issuer/maturity/strategy) caps sized against correlated default?** | The only bound on AOR-7 and the tail of AOR-6. Caps live outside the oracle; must be modeled against plausible correlated-credit scenarios (the RLP-class event), not per-asset in isolation. |
| AOR-OQ-6 | ~~**Does template-registration stay `onlyOwner` forever?**~~ ~~**RESOLVED 2026-08-16 (autonomy ruling) — "onlyOwner forever" is rejected as an invalid resting state.**~~ ⊘ **RE-RESOLVED 2026-08-25 (owner ruling) — the resting state is VOTE-GATED, not FROZEN. This is the direct record of the 2026-08-16 autonomy ruling being NARROWED.** | **2026-08-16 (superseded in intent, kept for provenance):** the template set is sealed by **shape 2**, not a perpetual gate: `OracleTemplateFactory.registerTemplate` is launch-wiring, closed by a **one-way `freezeRegistration()` latch** (shipped in `contracts/oracle/OracleTemplateFactory.sol` + tests). After the freeze the set is immutable for the factory's life; a new template family requires a new factory deployment (versioning event) + re-pointing `Oracle.oracleFactory`. A lister still only *instantiates* templates with params, never registers code. **2026-08-25 (current ruling):** templates stay **evolvable** — the owner registers directly with **NO vote** pre-renounce (unchanged), and **MBRN voting off the LtvDisco stake** is the durable post-renounce path. What 2026-08-16 got right and keeps: "onlyOwner forever" is still rejected, and a voter still cannot supply code directly. What it got too strong: *frozen* is no longer the only autonomy-compatible resting state — an MBRN-staked vote is not standing admin power. The lever is `setOracleFactory` (+ `setAdapterSource`), never `registerTemplate` alone, which can only enable kinds already compiled into an immutable factory. Weight = Disco capital-at-risk, checkpointed (**TV-R1/TV-R2**); the stack is a **LAUNCH BLOCKER** (**TV-R3**) because it needs LtvDisco + Oracle code changes that `renounceOwnership()` makes impossible. **⚠ NOT BUILT — memo only, no `TemplateVote.sol`; the freeze latch is still permanent in the code that exists today.** → `docs/TEMPLATE-VOTE-DESIGN.md`. |

---

## Residual summary (the binding three)

1. **AOR-8 is the structural weakness.** The liquidation recovery margin is a
   constant 3.85% fractional tolerance that thins as voted LTV rises; at the
   90% hard cap it is 6.4% of value — *below* the ~7% worst-case PT clearing
   discount. A high-LTV listing can therefore generate bad debt with a perfectly
   honest oracle. Fix is a per-source-type LTV cap (AOR-OQ-1), not an oracle
   change.
2. **AOR-7 is irreducible.** No oracle bounds underlying-credit insolvency; the
   RLP $5.7M loss in the Morpho record is the proof. Per-family caps plus the
   90-day probation window are the only levers, and they live outside the
   oracle.
3. **AOR-2 is the live parameter gap.** The one *shipped* autonomous path
   (UniV3-TWAP median) has no minimum-liquidity floor — the median defends one
   corrupted route but not a uniformly thin survivor set, and the true bound
   today is the onboarding containment, not the TWAP.
4. **AOR-3/AOR-5 are the planned clamp's twin residuals** — a patient ratchet
   (theft, bounded by `maxRate`) and adversarial-donation griefing (liveness,
   near-free) — and they pull `maxRate` in opposite directions with no free
   setting.
5. **AOR-1 is closed and AOR-6 is empirically sound.** Malicious oracle *code*
   is structurally impossible (data-not-code + a freeze-sealed template set,
   shape 2 — see AOR-1 residual / AOR-OQ-6), and PT
   linear-discount mechanics are validated at scale — the residual there is the
   credit and the buffer, not the marking.
