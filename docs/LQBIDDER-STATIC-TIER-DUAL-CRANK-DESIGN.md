# DESIGN — LqBidderVault: Static Tiers + Dual-Crank Exit (Swap ∥ Dutch Auction)

**Date:** 2026-09-02. **Status:** ACTIVE — this memo precedes the handler code (house rule, §5 of
membrane-change-control). **Basis:** `docs/RESEARCH-LIQ-EXIT-MODEL-SIM.md` (Monte Carlo, N=10,000
paths/cell) and three dated protocol-owner rulings recorded below. **Target:**
`contracts/vaults/rulevaults/LqBidderVault.sol`.

## 0. The owner rulings (provenance)

| # | Date | Ruling |
|---|---|---|
| R1 | 2026-09-02 | **Static tier ladder per vault — delete the adaptive floor.** The slippage-EMA/ratchet machinery is frozen-within-crisis at realistic fill rates (~1 fill/month) and the failure ratchet is a suspected grief-to-inert surface. Queue competition is the CURATORS' concern (deploy a differently-laddered vault), not the vault's. Per-collateral tiers are derived off-chain (premium-finder script; ETH@5% in Liquity is the calibration anchor) and baked immutable at construction. |
| R2 | 2026-09-02 | **Dual crank — add a Dutch-auction exit leg alongside the sellRouter swap crank ("allow either crank version").** The swap crank assumes an incentivized cranker but is most likely altruistic and won't fire under stress; auction takers are self-incentivized (searcher profit = the fill). Dual-crank = calm execution from the router + stress liveness from the auction. |
| R3 | 2026-08-05 | **The original router ruling STANDS for the swap leg**: use the Membrane router (`UniswapV3SellWallRouter.sellToCdtFrom`) with an oracle slippage floor; accept outside fulfillment only when it beats our route. The auction leg is consistent with that ruling's accept-outside-fulfillment-when-better clause, not a reversal (traced provenance: `RESEARCH-LIQ-EXIT-MODEL-SIM` provenance note + memory `liq-exit-model-sim`). |

Why now: the sim showed the hold-vs-sell floor is a **knife-edge** — the vault either sells within
hours (first-attempt slippage ≲ π/(1+π)) or never sells and rides the drawdown to −35.9% (BLEED) /
−77.3% (TERMINAL) with ~100% of paths unconverted (`RESEARCH-LIQ-EXIT-MODEL-SIM.md` finding 2). A
second, self-incentivized venue converts "no cranker under stress" from a ride-to-zero into a
bounded-concession exit, and venue aggregation converts World B into World A, which dominates on
mean AND CVaR-5% (finding 1, recommendation 2).

## 1. R1 — static tiers: what dies, what stays

### Deleted (the whole adaptive-floor organ)

| Surface | Was (file:line at HEAD `3769aa3f`) | Why it dies |
|---|---|---|
| `slippageEmaWad` + `slippageBootstrapWad` seed | `LqBidderVault.sol:225,337` | EMA learns only from realized (calm) sales; the cliff is set by stress slippage it never sees (sim finding: calm EMA understates the cliff). Frozen-within-crisis at ~1 fill/month. |
| `slippageAlphaWad`, `slippageMarginWad` immutables | `:195-196` | Only fed the EMA/floor. |
| `tierFloorRatchet` + `_recordFailedSale` | `:233,684-691` | Suspected grief-to-inert surface: non-slippage reverts (paused pool, missing balance) ratchet the floor up; a hostile window can park the vault. The bootstrap deadlock it solved dies with the EMA. |
| `_observeSlippage` + `SlippageObserved` / `SaleFailedTierRatchet` events | `:661-669,255-256` | No estimate left to feed. |
| `minProfitableTier`, `currentTierFloor`, `noProfitableTier`, `effectiveTiers` | `:579-638` | The ladder is used **as-authored**; there is no lift. `RuleVaultLens.saleFloorFor` switches from `effectiveTiers()` to `tiers()` (`contracts/lens/RuleVaultLens.sol:68`). |
| `MIN_SALE_GAS` / `InsufficientGasForSale` | `:163,709` | Existed solely to stop gas-shaped OOGs forging ratchet evidence (`:158-163`). With no ratchet, a failed sale has zero state effect — the guard has nothing to guard. |
| `MIN_EMA_SAMPLE` dust gate | `:175` | Guarded the EMA/ratchet against wei-donation poisoning (`:164-175`). Both consumers die; the auction leg gets its own dust gate (§2). |

### Kept

- **The oracle sale floor** — `saleFloor = oracleValue·100/(100+L)` inline in `_attemptSale`
  (`:736`) — this is the solvency guard and is now anchored on the **immutable lowest rung** `L`
  (new immutable `lowestTier`, computed once in the constructor) instead of the adaptive
  `_lowestEffectiveTier()`. Both cranks share it (§2).
- **The `accClaimPerShareWad` in-kind fallback** (`:238-245,884-894`) — but its *trigger* must be
  replaced: it fired on `noProfitableTier()`, which dies with the floor. New trigger in §2.4.
- `elect()` now bids `_tiers` raw — no effective-ladder lift (`:505` reads `_tiers` directly).
- `crankFeeBps` and the fee basis (bps of **estimated gain** = premium share of value moved, never
  gross) — unchanged (`:875,888`).

### New constructor check

Every rung must satisfy `MIN_PREMIUM ≤ tier ≤ liqQueue.getQueue(trancheAsset).maxPremium`, and the
queue must `exist`. Rationale: with no adaptive clamp, a rung above the queue ceiling would be
silently rejected by the queue forever — a mis-authored ladder must fail at deploy, not at `elect()`.
Deploy-order precondition holds: `DeployFullSystem.s.sol` adds the WETH queue (`:599`,
`LQ_MAX_PREMIUM = 30` at `:168`) before `createLqBidderVault` (`:835`); the deploy-conformance sim
gates regressions.

Zero-discretion status is unchanged: the ladder was already immutable; only the floor that *lifted*
it was state. Deleting state makes the vault MORE rule-like, not less.

## 2. R2 — the Dutch-auction crank leg

### 2.1 Why not the existing `Auction.sol`

Verified 2026-09-02: the reusable curve in `Auction.sol` decays the **wrong way** — the shared
primitive `_getDiscountRatio` (`Auction.sol:1236-1250`) grows a discount `d` over time and pays
`payout = paid·(1−d)` (`:498-505,838-843`), so the buyer's terms get *worse* with time and there is
**no oracle input anywhere** ("no TWAP, no oracle", `Auction.sol:90-91`). The one path that decays
downward (`_blacklistPrice`, `:1037-1042`) is a purpose-built USDC-blacklist helper with no oracle
anchor. `startAuction` auth is `owner|Cdp|Staking(=0)` (`:419-423`) — the vault isn't in the set.
`docs/W6-TRANSMUTER-LIQUIDATOR-DESIGN.md:203-211` already ruled the Auction recycle path off the
critical path (HP-49: "there is NO recycle"). **The auction leg is therefore vault-embedded** — a
~1-slot state machine, not a new organ; size headroom is ample (§4).

### 2.2 The mechanism (Yearn yBOLD pattern, oracle-anchored at both ends)

The price is a **multiplier curve over the live oracle**, not a frozen kick price:

```
mult(t) = floorMult + (startMult − floorMult) · (duration − elapsed) / duration
cost(amount, t) = oracleCdtValue(amount) · mult(t) / WAD       // oracle read at TAKE time
floorMult = 100·WAD / (100 + lowestTier)                       // ≡ the §1 sale floor
```

- **Kick above oracle**: `startMult = auctionStartMultWad > WAD` (immutable).
- **Decay down to the oracle-derived minimum**: at `t = duration` the price IS the existing
  `saleFloor` — the same solvency guard as the swap leg, so no venue can sell below
  `oracle·100/(100+L)`. Anchoring BOTH ends on the take-time oracle (not the kick-time quote) means
  a falling market cannot open a below-floor window mid-auction, and the oracle-unsafe case reverts
  the take exactly as it aborts the swap (`expectedCdtFor` reverts ⇒ "no information", same stance
  as `:93-97`).

### 2.3 Surfaces

| Fn | Auth | Behavior |
|---|---|---|
| `kickAuction()` | permissionless | Sweeps any expired auction back to free, claims from the queue (same `claimLiquidations` poke as `compound`), escrows `freeBal = balanceOf(this) − totalPendingCollateral` into a new auction (`auctionAmount/auctionStart/auctionKicker`). Reverts if an auction is still ACTIVE or if the lot's oracle value < dust (`MIN_KICK_VALUE = 1e15` CDT — donation-spam gate replacing `MIN_EMA_SAMPLE`). |
| `takeAuction(amount, maxCost)` | permissionless (searcher) | Requires ACTIVE. Pulls `cost` CDT (CEI, `maxCost` slippage guard for the taker), pays the kicker fee, compounds the net (`idleLedger += net; _enterTranche(net)`), transfers `amount` collateral out, `auctionAmount −= amount`. Partial takes allowed. |
| `distributeInKind()` | permissionless | Requires an EXPIRED auction with remainder > 0 — see §2.4. |

**Escrow accounting (the yBOLD-#146 sibling trap, closed by construction):** auction collateral
never leaves the vault, so every *other* balance reader must subtract it. There is exactly one
free-balance formula, factored into `_freeCollateral()`:

```
free = balanceOf(this) − totalPendingCollateral − activeAuctionEscrow()
activeAuctionEscrow() = auction ACTIVE ? auctionAmount : 0     // expiry auto-frees, no sweep tx needed
```

`compound()` sells only `free`; `kickAuction` escrows only `free`; `claimPending` touches only the
`totalPendingCollateral` earmark. yBOLD's issue #146 was the tend trigger ignoring auction-held
balance — our analogue would be `compound()` double-selling escrowed collateral; the single shared
formula is the class fix, and a regression test pins it.

**Crank-fee rule:** the taker needs no fee (their profit is the fill); the **kicker** is the cranker
being paid. On each take: `fee = cost·L/(100+L) · crankFeeBps/10_000` paid in CDT to
`auctionKicker` — same estimated-gain basis and same `crankFeeBps` immutable as the swap leg, so no
new fee axis. No fee on kick itself (kick is not state advance until a take lands; a kick-spam bot
earns nothing — same "no fee on no-op" rule as `compound`, `:857-859`).

### 2.4 The in-kind fallback's new trigger

Old trigger: `noProfitableTier()` — "the adaptive floor exceeds the queue ceiling" (`:884`). Dies
with the floor. New trigger: **an auction that expired with remainder** — the price walked every
level from `startMult·oracle` down to the floor and nobody took, which is direct market evidence
that even the floor doesn't clear. That is strictly better evidence than the old estimate (it is a
revealed price, not an inference from a router revert). `distributeInKind()` then accrues the
remainder to holders of record at the frozen split (`accClaimPerShareWad`), fee to the caller in
collateral — the existing parked-branch body (`:884-894`) verbatim, only the gate changes. Fresh
winnings can never be forced in-kind (the gate requires a full auction to have run and failed),
which closes the grief where a cranker skips conversion entirely to collect a collateral fee.

After expiry the three permissionless options compete on the same lot: `compound()` (swap it),
`kickAuction()` (re-auction it), `distributeInKind()` (hand it to holders). Whichever fires first
wins; all three advance state honestly.

### 2.5 New config axes (N2 — rows land in CAPITAL_LOSS_SURFACE **before** the handler)

| Param | Type | Caps (mitigation = CAP, code-immutable) | Loss vector if unbounded |
|---|---|---|---|
| `auctionStartMultWad` | immutable, per-vault | `WAD < m ≤ 2·WAD` | Too low ⇒ auction starts at/below oracle and fills instantly at no premium (foregone gain, not principal loss — floor still holds). Too high is harmless (just delays first fill). |
| `auctionDuration` | immutable, per-vault | `1 hours ≤ d ≤ 3 days` | Too short ⇒ instant expiry ⇒ everything routes in-kind (fallback becomes the main path); too long ⇒ collateral locked out of the swap crank for the whole window. |

Both are deployer-fixed on a no-owner vault: no governance can move them post-deploy, so CAP is the
whole mitigation story, same as `crankFeeBps ≤ 500` (`:332`).

## 3. The NAV-dip fix (H-2 analogue, folded in from chip task_6c8fe61d)

**Defect:** `totalAssets() = idleLedger + tranchePosition()` (`:419-421`) excludes won collateral in
all three places it can sit: (a) unclaimed at the queue/registry (tokens in `LiquidationEscrow`,
booked across `LiqQueue.claimableCollateral`/per-bid slots and `LqProfileRegistry` legs —
`LiqQueue.sol:1519-1603`), (b) vault-held awaiting sale, (c) auction-escrowed once §2 lands. A fill
debits the tranche position (CDT drawn off it) and credits collateral the NAV cannot see, so NAV
dips by the fill and jumps back (+premium) on conversion. Extraction: **deposit after fill** (mint
cheap shares, exit after compound) and its mirror **redeem during the dip** (exiting holder eats the
loss, remainder gains).

**Fix (venue-agnostic, pure-view valuation):** all three locations are readable without mutation —
verified 2026-09-02: `LiqQueue.claimableCollateral` is a public mapping (`LiqQueue.sol:459`),
`LqProfileRegistry.legClaimable` is a public mapping (`LqProfileRegistry.sol:1058`), and open-leg
per-bid pending is reachable via `LiqQueue.virtualBidOf(asset, tier, vault, junior, trancheAsset)`
(`LiqQueue.sol:1730-1736`) + `LiqQueue.pendingCollateral(asset, bidId)` (`LiqQueue.sol:1749-1759`,
O(1), no loop) — and leg pending is credited **synchronously in the fill tx**
(`LiqQueue.sol:1437` → `LqProfileRegistry.sol:1636`), so the view is live the block the fill lands.

`totalAssets()` therefore adds one term:

```
pendingCollValue = floorValue( (balanceOf(this) − totalPendingCollateral)   // vault-held + auction escrow
                             + claimableCollateral[asset][vault]            // drained aggregate
                             + legClaimable[asset][vault]                   // closed-leg aggregate
                             + Σ_tier pendingCollateral(asset, virtualBidOf(tier))  // open legs, ≤ #tiers reads
                             )
floorValue(amt) = try oracleCdtValue(amt) · 100/(100+lowestTier) catch → 0
```

The tier discount makes it the *guaranteed-realizable* value (the price the solvency floor will
accept), never an optimistic mark. Oracle-unsafe ⇒ 0 — degrades to today's conservative dip rather
than reverting every deposit (same "unsafe = no information" stance as the sale path).
`totalPendingCollateral` stays excluded — it is earmarked to specific holders, not vault NAV. Being
a pure view, the fix also corrects `previewDeposit`/`maxWithdraw`/`syncAum`, not just mutations.
The new `ILiqQueueView` selectors are classified in `scripts/selector-conformance.json` (gate §2b).

**Protocol (N1, three artifacts):** PoC/regression first — a Foundry test that deposits after a
simulated fill and shows the attacker's share-value gain post-compound (RED on the unfixed vault,
output pasted in the PR); then the fix; then the class detector — an invariant/property over the
harness: **share price is fill-conversion-invariant** (no `deposit`+`compound`+`redeem` sequence
around a fill nets the attacker more CDT than deposited, up to the premium earned pro-rata), wired
into `forge test` alongside the yBOLD-#146 sibling regression (`compound()` must not sell
auction-escrowed collateral).

## 4. Size + gates

Baseline at HEAD `3769aa3f` (`forge build --sizes`): LqBidderVault **15,563 B runtime / 18,412 B
initcode** — under EIP-170, but bytes count DOUBLE here: `LqBidderDeployer` embeds the full creation
code (`RuleVaultFactory.sol:18,27`), which is why the lens wave moved views out
(`RuleVaultLens.sol:46-48`). **Measured after landing (2026-09-02): 17,577 B runtime / 20,710 B
initcode — +2,014 B / +2,298 B.** The §1 deletion did NOT pay for §2+§3: the auction leg + the
`pendingCollateralValue` aggregation cost more than the adaptive floor saved. Accepted — margins
remain comfortable (vault 6,999 B; `LqBidderDeployer` 2,801 B runtime margin is the binding one to
watch on future growth), and no new contract breaches EIP-170 (the known-red trio is unchanged). Gates per membrane-change-control §6: full suite + deploy-conformance
sims (Params struct changes ⇒ `DeployFullSystem.s.sol:845-847` drops three fields), spec-sync to
`specs/verbose/00-protocol-architecture.md` (hook catch-all — LqBidderVault has no dedicated row),
selector-conformance re-run (the `ILqBidderVaultLensViews.effectiveTiers` seam changes), N2 rows
before the auction handler. PORT-ONLY status (N4) is unchanged — the vault already carries it
(`LqBidderVault.sol:114`).
