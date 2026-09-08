# Deployment-Vault Honey-Pot Model — Design Memo

**Date:** 2026-07-12 · **Repo:** membrane-solidity (branch `feat/remove-redemption-pricing`, off master `fb3f663`)
**Scope:** The v2 economic model — zero-interest CDT borrows, protocol revenue from deployment-vault yield skims, payment-ranked redemptions for lender liquidity, and a two-layer (venue-wrapper / curator) vault architecture.

**This is a memo only. No vault-economics code was written.** It records the
decisions settled across six protocol-owner design passes on 2026-07-12, each
stamped below. Every mechanism here is a PROPOSAL pinned to the existing
chassis; nothing in this memo is applied. The in-flight bad-debt-waterfall WIP
was checkpointed in `fb3f663` and is NOT touched by this memo.

**Superseded rate policy (2026-09-08):** owner rulings T1/T2 replaced this
memo's trailing-payment rank and lowest-bucket discovery proposal. Current code
uses canonical declared APR, exact `(declaredRate,address)` order, and the
weighted cheapest 9% of exposed tracked AUM. The 30-day payment ring is deleted;
`recordPayment` is cumulative observability only. Historical rows below remain
as design provenance and are not current behavior.

## Verdict

**Feasible on the existing chassis: YES, substantially** — ~70% of the vault
infrastructure already exists audit-hardened (STREAM6,
`audit/STREAM6-DEPLOYMENT-VAULT-IMPL.md:19-33`). The genuinely new build is:
the curator layer (a MetaMorpho variant), the payment-rank + redemption engine,
the bond/slash machinery, and the zero-base-interest cutover. The single
number that must be stress-tested before implementation is **revenue
sufficiency** (HP-OQ-1).

---

## 1. Problem statement (why v1's cycle fails)

The standard lending-market cycle — lenders → borrowers → deployment → fees —
failed in v1 because borrowers never paid enough to attract lenders, and by
the time rates rose enough to pay lenders, the rates had killed the borrowers.
Interest is a tax on *debt*: it binds whether or not the borrower's capital is
producing. The model also had no answer for loopers and no answer for the
acquisition model. (Protocol owner, 2026-07-12.)

Competitive benchmark: Flex (flexmeow.com, Yearn-adjacent, Liquity-v2-style
fixed-rate market). Its live yvUSD/USDC loop market shows borrowers under a
credible redemption threat voluntarily surrender ~90%+ of gross collateral
yield to lenders. The auction mechanism works; the lesson is where the skim
should sit.

## 2. The inversion

**Charge zero interest on CDT borrows. Skim the deployment yield instead.**
A vault skim is a tax on *production*: the user's share is never negative, so
borrow-and-deploy is weakly dominant for anyone holding collateral, and
protocol revenue scales with deployed AUM instead of rate pain. The honey pot
(the resource pile competition forms around) moves from the borrow side to the
deployment vaults — people compete to build vaults for CDT, vaults pay the
protocol, the protocol pays lenders, capital routes back. (Owner raw notes,
2026-07-12: gold-rush framing.)

Solvency containment that makes this safe: **a venue loss never reaches
lenders directly.** Borrowed CDT is backed by the borrower's CDP collateral,
not by the deployed USDC — a venue loss eats the depositor's equity first,
then their collateral via the existing liquidation recall
(`LiquidationEngine.sol` `_step1_5_venueRecall`, ~:893-990). Lenders are not
the backstop.

## 3. Architecture — two layers (Morpho mapping)

| Layer | Analogue | What it is | Economics |
|---|---|---|---|
| **Venue wrappers** | Morpho Blue markets | Minimal single-venue adapters, instantiated permissionlessly from owner-audited templates (`DeploymentVaultFactory.createVault`, ~:137-196, funded deposit→withdraw conformance probe). Rate invariants live in the template base; instances carry parameters only. | **Feeless.** Creators build to use (optionally a one-time listing bounty). Maximum experimentation surface. |
| **Curators** | MetaMorpho vaults | The economic actors: allocate across venue wrappers, post the bond, set the protocol payment %, occupy the redemption rank, hold the CDT buffer, face borrowers/depositors. | Charge **the** ongoing curator fee (market-priced by deposit competition). Yield-curation is paid here; no double fees. |

Collateral-risk curation is the *other* side of the market and is paid from
protocol fees via the existing `disco_ratio` leg of the RevenueSplit
(LtvDisco participants set per-asset LTVs). (Owner, 2026-07-12: "yield
curators get paid the vault fee; collateral risk managers get paid from
protocol fees — see LtvDisco.")

Build decision: **curator layer = MetaMorpho variant.** Both references are
open source — MetaMorpho GPL-2.0; Morpho Blue converted BUSL-1.1 → GPL-2.0 on
2026-01-01. Borrow: role structure (owner/curator/allocator/guardian +
timelocks), supply/withdraw queues, per-market timelocked caps, fee mechanics.
Build fresh: payment-% ranking, bond→capacity gate + slash, in-place
redemption swap, CDT buffer. **Licensing:** GPL-2.0 is copyleft — any copied
code files must carry GPL headers inside this MIT repo; decide
copy-vs-reimplement per file at implementation time.

## 4. Settled decisions (stable IDs — cite as HP-N, never renumber)

All rulings: protocol owner, 2026-07-12, across six design passes.

| ID | Decision | Rationale |
|---|---|---|
| HP-1 | **Zero base interest on CDT borrows.** | Tax production, not debt; borrow demand becomes unconditional; kills the v1 rate-death loop. |
| HP-2 | **Protocol + lenders paid from vault yield skims.** Three-way split: protocol (largest), vault users, curator. **IMPLEMENTED 2026-08-19** (owner re-ruling: "venue yield is split to user, protocol and curator where the protocol fee is what sets the avoidance rate"): `CuratorVault.settleProtocolPayment` pays the protocol leg (declaredRate, CDT-converted, ranked) then the curator leg (`curatorFeeWad`, deposit asset, UN-ranked — only the protocol cut feeds `recordPayment`/HP-35b), residual stays in the vault as the user cut; protocol-first on partial liquidity (HP-38c teeth never shorted). Curator fee is curator-declared per HP-36/§A4: increases gated `CURATOR_FEE_GATE_S = 7d`, decreases instant. Same change fixed a dead seam — a plain CuratorVault could never call `registry.declareRate` (auth is msg.sender==vault, no wrapper existed) so `declaredRate` sat at 0 forever: new `declareProtocolRate` onlyCurator wrapper. New frozen-template version; pre-mainnet, no migration story needed. **Curator-affiliate leg added 2026-08-20** (owner ruling, "no dormant flows"): `setCuratorAffiliate(affiliate, shareWad)` lets the curator carve a WAD share OF THEIR OWN fee leg (`curatorActual`) to a declared affiliate at settlement — deposit-asset transfer, UN-ranked, pointed `RiskManager` class via `awardAffiliateFee`, never touching the protocol or user cuts. | The honey pot; where the money is made is where it's collected. |
| HP-3 | **Redemption = in-place swap** (vault venue USDC ↔ exiting lender's CDT). Position NOT closed; the vault ends up holding CDT = automatic buffer top-up; re-converts to venue USDC when inventory recovers via the vault-permitted direction. User-yield drag is temporary/inventory-cyclical and market-covered (publish realized vs headline user APY). | Lender gets USDC; nothing is force-unwound; the drag prices the curator's payment choice. |
| HP-4 | **Redemption threat STAYS** as the auction's enforcement. Growth-rationing-as-replacement was proposed and overruled: when vault yields spike, deployment drains inventory fastest exactly when lenders want out — without redemption, lender liquidity is a funded promise (over-incentivized, lose-lose). | Liquidity must be a priced mechanism, not a promise. |
| HP-5 | **Redemption ordering: % payment rate** (trailing REALIZED payments ÷ AUM), size-neutral. Declared-% changes gated ~7 days (Flex premature-rate-adjustment precedent). | Answers "large vaults always redeemed last"; ranking by what actually arrived is ungameable except by paying. |
| HP-6 | **Redemptions execute inline in the exiting lender's withdraw tx** (no standing keeper bounty). Walk is bounded per tx; partial fills carry over. | The party demanding liquidity pays the gas for producing it. |
| HP-7 | **Bond scales capacity**: bond size sets the curator's AUM cap. Bond is a listing requirement, segregated, non-yielding. | Otherwise no reason to bond; ambition self-collateralizes. Precedents: THORChain node bonds (bond ≥ secured capital; RUNE-reflexivity failure argues FOR a stable-denominated bond), Lido CSM (bond caps validator count), ETH validators/EigenLayer/UMA/rollup bonds. |
| HP-8 | **Slash condition is conjunctive**: below-market payment AND redemption failure. Slash amount = the failed withdrawal amount, capped at 10% of bond per incident (~10 strikes). **Slashed CDT routes through the RevenueDistributor** — never to the lender (they'd game it; principle: never pay the party who can trigger the condition). | Vaults learn to stay redeemable; deterrent proportional to harm, bounded per incident, fatal on repetition. |
| HP-9 | **Failed-redemption compensation = seniority**: the delayed lender gets first claim on incoming USDC from lower-rated vaults OR into the transmuter (system-wide, not just the failed vault). Fulfillment is keeper-cranked; keeper costs paid from the slashed funds. | Compensation in the asset the lender wanted; failure finances its own cleanup. |
| HP-10 | **Rule: no CDT-denominated obligations to non-borrowers pre-integration.** Venues are USDC-denominated until CDT earns integrations; a lender expecting USDC cannot be compensated in CDT. | "CDT is only as useful as the thing they can trade for it." |
| HP-11 | **Vault buffer held as CDT** (not idle USDC). Zero carry cost at 0% interest; serves the CDT-denominated obligations (RepayCdp intents, CDT exits, redemption settlements); venue is the USDC source. Buffer % is an instance parameter priced by deposit competition. | No rebalance gas waste; redemption output (HP-3) is literally a buffer top-up. |
| HP-12 | **CDT→USDC only terminates in registered vaults.** USDC leaves the system only via vault-user withdrawal under vault liquidity rules. | Kills the free-USDC-ATM parasite (mint at 0% → swap → walk). The earlier "swap-tier vault" idea is DEAD — a swap vault whose USDC exits immediately isn't redeemable (owner caught this). |
| HP-13 | **Non-vault USDC→CDT pays a utilization-curve fee** on recall-budget tightness (congestion pricing). Vault-originated conversions (recalls, intents, redemptions) are free. | Public swaps consume the finite recall budget (the monotone accumulator, `Transmuter.sol` STEP-4 floor, ~:1563-1571) that vault operations depend on. |
| HP-14 | **Capacity follows borrower routing to curators at flow time.** Vaults cannot hold/reserve transmuter capacity — nothing to squat on. (Pre-allocation-by-rank was proposed and withdrawn.) | Anti-kingmaking by construction; no recycling machinery needed. |
| HP-15 | **Anti-kingmaking principles**: rank on % rate never absolute totals; no grandfathering — rank recomputed continuously from trailing realized payments; seniority is rented, never owned. Never freeze small players. | "The hierarchy must be fluid and competitive." Freezing happens to *underpaying* players of any size. |
| HP-16 | **Acquisition model correctly understood**: MBRN *yield* paid to attract lenders when liquidity is scarce — not a purchase, not revenue-funded. With redemptions providing priced lender liquidity it is mostly obsolete (optional bootstrap topper only). | Two earlier framings in session memory were wrong; this is the corrected, final one. |
| HP-17 | **Fee ledger (v3, final of session)**: protocol fees fund lender yield + disco share (collateral-risk curation) + machine. Nothing else. | Every other split in the system is market-discovered (Morpho lesson: set mechanisms, not numbers). |
| HP-18 | **Demand emerges; savings-yield manufacturing is DEAD as a strategy.** Six structural demand sources, none a funded yield promise: curator bonds (∝ declared capacity), vault CDT buffers, repay-remint arb working capital, redemption CDT settlements, debt-as-under-peg-buyer, CDT-denominated venues (later). | "Trying to manufacture that is why it's hard — the 0-interest base allows CDT demand to emerge itself." |
| HP-19 | **Peg defense needs no redemption mechanism**: (a) repay-remint arb floor survives 0% interest (buy CDT at 0.97 → extinguish $1.00 debt → re-borrow free → redeploy: discount capture, not rate urgency, is what makes debtors buy under peg); (b) issuance is bounded by transmuter inventory; (c) the redemption queue manages liquidity *timing* only. | Widens the redemption-pricing (CPC) removal scope — see §7. |

## 5. Existing chassis (verified 2026-07-12; re-grep before implementation)

| Piece | Where | Status |
|---|---|---|
| Permissionless vault instantiation from owner-audited templates, funded conformance probe | `DeploymentVaultFactory.sol` `createVault` ~:137-196; `registerImplementation` onlyOwner ~:119-123 | Built (STREAM6) |
| Deposit asset = USDC or CDT per instance | `DeploymentVaultFactory.sol` ~:147-149 | Built |
| Non-transferable 4626 shares (anti-hollow-out) | `DeploymentVaultBase.sol` ~:257-282; rationale `IDeploymentVault.sol:13-15` | Built |
| YieldIntent modes incl. RepayCdp | `IDeploymentVault.sol:21-26`; fulfillment `DeploymentVaultBase.sol` ~:820-891 | Built |
| Keeper fee on intents (≤5%) — the ONLY existing skim; **no protocol fee exists in vaults yet** | `DeploymentVaultBase.sol` ~:65, ~:852-855 | Built; protocol split is NEW |
| Liquidation venue recall (single-user, onlyLiquidationEngine) | `LiquidationEngine.sol` `_step1_5_venueRecall` ~:893-990; `DeploymentVaultBase.sol` `repayUserDebt` ~:454-456 | Built; the redemption engine is a NEW caller path with different semantics (HP-3) |
| Recall capacity already mirrors the transmuter LP-floor bound | `DeploymentVaultBase.sol` ~:427-444 | Built; becomes load-bearing at redemption scale (HP-OQ-2) |
| Buffer machinery | `DeploymentVaultBase.sol` `rebalanceBuffer` ~:598-599 | Built; HP-11 re-denominates it as CDT |
| Revenue intake rail for vault payments | `RevenueDistributor.recordRevenue` ~:481 (allowlist-gated) | Built; curators become allowlisted sources |
| One-directional vault swap (paired→CDT only) | `DeploymentVaultBase.sol:19-21` | Built; HP-12/HP-13 formalize the system-wide direction policy |

Not built (the implementation surface): curator layer (MetaMorpho variant),
payment-% ledger + trailing-realized ranking, redemption walk + inline
execution, bond registry + capacity gate + slash routing, seniority-claim
queue, utilization-curve swap fee, zero-interest cutover.

## 6. Open questions (HP-OQ-N — each gates implementation)

| ID | Question | Notes |
|---|---|---|
| HP-OQ-1 | **Revenue sufficiency** — can the market-discovered protocol share fund lender yield + disco share + machine at plausible venue yields and Flex-like splits? | The ONE administered obligation left. Model before the curator layer is coded. MBRN emissions are only a bootstrap topper (HP-16). |
| HP-OQ-2 | **Monotone-accumulator policy at redemption scale** — redemption swaps and vault re-conversions consume the lifetime paired→CDT budget (`Transmuter.sol` ~:1563-1571, never decremented). | Redemption engine (HP-3/HP-4) makes this load-bearing. Fix, exempt vault paths, or make it a windowed budget — decide before the engine is built. |
| HP-OQ-3 | **Bond denomination fork** — CDT bond (demand leg, stable sizing, THORChain reflexivity lesson weighs FOR it; works under HP-8/HP-9 since the lender is compensated by seniority, not the bond) vs USDC bond early (simpler under HP-10). | Owner-undecided as of 2026-07-12. |
| HP-OQ-4 | **Venue-wrapper creator incentive** — feeless wrappers rely on curators building what they need; is a one-time listing bounty needed for coverage? | Low stakes; decide at implementation. |
| HP-OQ-5 | **Zero-interest cutover scope** — what existing rate machinery survives? Adaptive rate, fixed-rate segments, acquisition bump, basket base-interest, under-peg CPC bump are all candidates for removal under HP-1 + HP-19. | Intersects the `feat/remove-redemption-pricing` branch; sequence there. |

## 7. What this model obsoletes / impacts

| Surface | Impact | Where tracked |
|---|---|---|
| Redemption pricing (CreditPriceController + CdtOracle) | Removal already ruled; HP-19 removes its last rationale. Verified delete-list exists. | `feat/remove-redemption-pricing` branch; removal-scope memory/inventory |
| Under-peg rate bump (`applyCreditPriceController`, cpc_multiplier/margin) | Candidate for removal under HP-19 (repay-remint floor replaces it). | HP-OQ-5 |
| Basket interest + revenue auto-pull (`Debt.takeRevenue` ~:224, `RevenueDistributor._pullBasketRevenue` ~:531, fixed in `fb3f663`) | Mooted by HP-1 (no base interest → no basket revenue). The `recordRevenue` rail it feeds is exactly what curator payments use. | This memo |
| Acquisition (MBRN lender yield) | Mostly obsolete per HP-16; optional bootstrap only. | This memo |
| Forced redemptions / yielding-collateral rate skim (earlier session's per-collateral `r = s·y` design) | Superseded: the vault skim is the generalized, venue-side version of the same capture. | Session memory (yielding-collateral strategy) |

## 8. Recommended sequencing

1. **Model HP-OQ-1** (revenue sufficiency) — a spreadsheet-grade model, not code.
2. **MetaMorpho/Blue contract-mapping memo** — contract-by-contract against the
   curator-layer requirements; reuse-vs-reimplement + licensing call per file.
   (Next artifact after this memo, per owner.)
3. **Execute the CPC removal branch** (`feat/remove-redemption-pricing`),
   scoped by HP-19/HP-OQ-5 — decide the under-peg machinery's fate inside it.
4. Decide HP-OQ-2 (accumulator) and HP-OQ-3 (bond denomination).
5. CAPITAL_LOSS_SURFACE rows for: curator listing/ban/slash, bond registry,
   redemption engine — **before** handlers are written (N2 gate).
6. Curator-layer implementation.

The single most important decision for the owner: **HP-OQ-1.** Everything else
in this system is market-discovered; if the protocol share the market discovers
cannot fund the fee ledger (HP-17), the model needs a floor mechanism, and that
should be known before any code.

---

# Addendum — 2026-07-13 design session (OQ resolutions + new rulings)

All rulings protocol owner 2026-07-13 unless marked PROPOSAL (mine, pending
ratification). IDs continue HP-20+; never renumber.

## A1. OQ resolutions

| OQ | Resolution |
|---|---|
| HP-OQ-1 | Split changed (HP-20); y* becomes a UI filter tag, not a gate (HP-21); waterfall split PROPOSAL to cut y* (HP-32). Sufficiency dashboard still wanted. |
| HP-OQ-2 | Resolved as HP-23 — per-vault draw budget, not blanket exemption. |
| HP-OQ-3 | **Ruled: CDT bond.** (Fork dissolved by HP-8/HP-9 — bond is an obligation to the protocol, whose book is CDT-native.) |
| HP-OQ-4 | **Ruled: no wrapper bounty at launch.** Closed. |
| HP-OQ-5 | Staged deletion ratified in the main, BUT some interest machinery survives to implement HP-31 (reference rate on undeployed CDT). Cutover list re-scoped there. |

## A2. New rulings

| ID | Decision |
|---|---|
| HP-20 | **RevenueSplit: disco 20%, reserve 0%, lenders (junior+senior) 80%.** Reserve leg deleted — bad-debt absorption has other sources. |
| HP-21 | **y\* (recommended venue yield) is a frontend filter tag** — a design tag passed to the UI layer — NOT a protocol listing gate. Sub-y\* vaults exist; the UI de-emphasizes them. |
| HP-22 | **Acquisition model fully retired.** The "MBRN bootstrap topper" was the acquisition model; owner: no use for it. No MBRN emissions leg in this design. (Supersedes the residual in HP-16.) |
| HP-23 | **Accumulator = per-vault draw budget.** Each vault tracks `transmuterDrawn` (cumulative gross CDT→USDC taken; profits do NOT decrease it) and may retire (paired→CDT) only up to that figure. External-USDC deposits create NO retirement budget (else the vault is a laundering conduit past the anti-issuance guard). Vault instances must expose their deposit asset so the tracker knows which rules bind. Public path keeps the global monotone guard + the HP-13 utilization fee. |
| HP-24 | **Private vaults allowed** (owner-only deposits; curator fee moot ≈ 0). Protocol payment % still applies — privacy is a deposit-access choice, not a fee exemption. |
| HP-25 | **Redemption distribution is bucketed pro-rata per 0.5%-point payment-rate buckets**, ascending from the low side. Kills marginal rate-jumping (paying 1bp more to leapfrog) and makes redemption exposure queryable ex-ante — required for offchain venues planning liquidity. |
| HP-26 | **[REVERSED same-day — see HP-34]** ~~Self-reported revenue on a declared settlement timetable — venues may report revenue that settles to the vault by a declared deadline, enabling offchain lending facilities as venues.~~ Owner reversal 2026-07-13: too trusted; rules cannot be enforced within the system. Kept for history only. |
| HP-27 | **Bond exit path**: unbonding = declared-cap winddown below the new bond level + a delay window covering pending redemption/slash/settlement claims. Bond is never withdrawable while cap-consuming exposure is live. |
| HP-28 | **Universal bond-based cap**: ALL vaults — USDC, CDT-denominated, LP, private — are AUM-capped by bond × multiplier, regardless of transmuter usage. (Answers "how do we cap the CDT-denominated ones": by bond, same as everyone.) |
| HP-29 | **Reputation multiplier**: bond-per-cap multiplier starts strict (malicious actors must be harmed) and loosens with a clean track record (age × no-slash × payment consistency) — more cap per bond over time. Hard multiplier ceiling (~3x); any slash resets it. ⚠ Recorded HP-15 tension: reputation favors incumbents. Mitigation: new entrants start at base multiplier but compete in the same rate-ranked queue; the multiplier buys capital efficiency, never rank. |
| HP-33 | **LP vaults are a first-class deployable class** (e.g., CDT/USDC DEX positions). Rationale: they absorb secondary-market CDT selling (pool takes in CDT, releases USDC) and redemption can recover the USDC side — curator-funded secondary liquidity instead of protocol-owned-liquidity programs. Their two-asset holdings fit the in-place redemption swap (HP-3) natively. |

## A3. Proposals pending owner ratification

| ID | Proposal |
|---|---|
| HP-30 | **Charge on gains only.** Protocol % applies to realized positive yield; no charge in loss periods; losses still liquidate normally. Gaming analysis: under-reporting gains to dodge payment is self-punishing on-chain (ranking uses realized payments — dodging = sliding to the redemption front + capacity freeze); for offchain venues the HP-26 timetable + bond covers it. Makes low-yield CDT integration vaults viable ("as low yield as you want"), which the honey pot needs. |
| HP-31 | **Reference rate on undeployed CDT** — the workaround answer. Once CDT is useful, borrowers mint and use it directly, never touching vaults; at 0% base that's free. Rule: debt NOT covered by `retrievableCdt` in the position's registered venues (the existing `registerDeploymentVenue` hook is the detector) accrues a reference rate = **smoothed low-percentile (~25th) of realized vault payment rates, long TWAP (30–90d), per-epoch step cap, absolute ceiling** — "mute the peaks" by construction: undeployed borrowers pay the calm floor of the deployment market, never its spikes. The SAME number is the minimum payment floor for CDT-denominated vaults — this closes the shell-vault dodge (parking CDT in a self-owned near-zero-% vault saves nothing vs. the reference rate). OQ-5 survivor set: per-position accrual + the existing exponential smoothing machinery, re-pointed at this reference rate; adaptive destination logic (disco/insurance ratios, CPC bump) still dies. |
| HP-32 | **Waterfall split instead of pro-rata** to cut y\*: protocol fee pays lenders first up to target `c`, then disco toward its 20% target, overflow → decide (lender bonus / buffer). Effect: sufficiency becomes `p ≥ c/u` instead of `p ≥ c/(0.8u)` — y\* drops ~1.5 points (e.g. 9.3% → 7.8% at c=5.5%, u=0.9). Cost: disco is paid from overflow, so collateral-risk curation is under-paid in tight periods. |

## A4. What is actually limitable (the permissions boundary)

Owner question: "if people can do any ERC-4626 vault, can we actually limit
anything?" The enforceable list is short by design:

| Limitable (on-chain) | How |
|---|---|
| Template code | Owner-audited implementations only (factory gate) |
| Transmuter draw | Bond×multiplier cap + HP-23 per-vault draw/retire tracker |
| Retirement budget | `retired ≤ drawn` per vault (HP-23) |
| Listing / rank / redemption-queue membership | Realized-payment ledger + declared-% gate (7d) |
| Bond + slash + exit friction | HP-7/8/9/27 |
| AUM cap | HP-28, universal |

**Not limitable, by design:** what the vault does with drawn USDC downstream
(any strategy, offchain per HP-26), where user deposits come from, private
deposit gating (HP-24), how curators split user/owner shares. The protocol
controls the tap and the register; everything downstream is free. That IS the
honey pot — do not try to extend control past this list.

## A5. Revised sequencing deltas

- Sufficiency model (HP-OQ-1) now targets the HP-20 split, and should model
  HP-32 waterfall as scenario B.
- The removal-branch stage 3 (interest machinery) is re-scoped by HP-31: keep
  accrual + smoothing, delete destination logic. Stage list in §8 otherwise
  stands.
- New pre-code N2 rows: bond registry/multiplier (HP-29), draw tracker
  (HP-23), self-report settlement (HP-26).

## A6. Second-batch rulings (2026-07-13, later same session)

| ID | Decision |
|---|---|
| HP-34 | **Offchain vaults/venues are disallowed — HP-26 REVERSED.** Too trusted; the system cannot set enforceable rules for them. Also disallowed as a second hop (a curator deploying into an offchain facility one level down is the same systemic risk). Profit tracking must be **onchain and standardized within the vault template** — this is also what makes HP-30 (no charge on losses) real, since losses must be mechanically observable. Posture toward inevitable workarounds (an onchain 4626 wrapping an offchain-backed token is not preventable): maximize friction and bound the blast radius — recognize yield only on **realized, withdrawable** share-price gains (not quoted marks); redemption serviceability requirements economically filter slow offchain-backed tokens out of the redemption-exposed set; no offchain-oriented templates will ever be shipped. NOTE: a forthcoming owner design doc contains an offchain-vault section — per owner, that section is to be ignored; this ruling stands. |
| HP-35 | **Avoidance rate (ratifies + amends HP-31).** Base rate on undeployed CDT = the **lowest** realized vault payment rate — named the *avoidance rate* — market-disciplined because a too-low payer settles upward under redemption pressure. Deployed borrowers pay only their vault's rate (the deployment incentive IS the absence of extra cost). Peaks muted by keeping the existing control system (smoothing) AND keeping the **fixed-rate segment machinery, re-based**: fixed rates quote off the new base within its existing multiplier structure. Empty-market rate discovery: **hold the last discovered rate** — if it's too high, that itself forces new deployment (deploy to undercut); genesis needs a one-time config seed. Guards (PROPOSAL, needed to keep "lowest" honest): (a) discovery set = **redemption-exposed vaults only** (transmuter-drawing/USDC-side) — CDT-denominated vaults are bound by the avoidance rate as their % floor but excluded from setting it, since they face no redemption discipline; (b) de-minimis AUM threshold for rate-eligibility (a dust vault must not set the system rate). |
| HP-36 | **HP-32 waterfall REJECTED.** "The problem with a target c is finding a target c" — an administered lender target violates set-mechanisms-not-numbers. The ratio split (HP-20) stays: lender arrival/exit against the 80% slice IS the market discovery of c. Sufficiency dashboard reports realized lender yield vs external benchmarks; the market clears via flows. |
| HP-37 | **Bond sizing re-ruled (amends HP-29 magnitudes).** Bond requirement ≈ **5–10% of AUM cap at MAXIMUM** (≈10–20x multiplier), with the strict phase **phasing out quickly** — a years-long reputation ramp would make new vaults nearly impossible. Alternative under consideration: a **bond-free base cap** (permissionless experimentation tier; a vault's blast radius at base cap is its own depositors, already contained per §A4 — sybil shells without depositors are harmless since deposits, not caps, are the scarce resource), with bonds required only to **boost past the base cap**. Principle: the barrier to entry must stay small — bonds exist ONLY to make the permissionless nature safe, not to gate innovation. |
| HP-30 | **Ratified**, with the HP-34 dependency made explicit: gains-only charging requires the standardized onchain profit tracking; "loss" means realized vault-level loss per the standard tracker, never a quoted drawdown. |
| HP-35b | **Avoidance rate = the pro-rata (AUM-weighted) rate of the lowest 0.5% bucket** (owner, amends HP-35). Reuses the HP-25 bucket structure. Both HP-35 guards collapse into it for free: bucket membership derives from the redemption queue, so non-redemption-exposed (CDT-denominated) vaults are excluded automatically, and AUM-weighting makes dust vaults numerically irrelevant — no separate de-minimis rule needed. |
| HP-38 | **[REJECTED same-session]** ~~Settle-before-rank ("combo" redemption call)~~ — owner: settlement mid-walk promotes vaults out of the bucket, the redeemable AUM evaporates under the lender, fills go partial, and the lender must call multiple withdrawals chasing a moving target. The lender must never pay gas for the vaults' bookkeeping cadence. |
| HP-38b | **[WITHDRAWN — gameable]** ~~Rank on accrued, not settled.~~ Owner asked whether accrued ranking can be gamed: **yes.** The tracker *code* is audited template, but its *input* is the venue's quoted share price, and the curator picks (and can control) the venue — accrued is a curator-influenceable claim, settled is a fact (tokens at the RevDist). A lying venue can show high accrued forever, rank safely, and never pay. Do not rank on claims. |
| HP-38c | **Rank on settled only + permissionless settle crank.** `settleProtocolPayment()` is permissionlessly callable by anyone — keepers, and crucially **rival curators in the same bucket, who have a direct incentive to crank laggards** (push them down the rank / expose non-payers). Cadence unfairness dissolves: a vault is always one public crank away from current, and being redeemed while sitting on unsettled payments is self-inflicted. A vault self-settling ahead of an incoming redemption to jump buckets is the system *working* — it escaped by actually paying, and the lender's walk carries into the next bucket per HP-6. Gaming reduces to "pay to rank," which is the design's whole point. |
| HP-37c | **HP-37 RULED (owner): combo structure.** Bond-free base cap (permissionless experimentation tier), and above it the cap-raise bond requirement starts tight and **loosens linearly with clean track record — reputation is priced**, not granted. Slash resets the ramp (HP-29). HP-29's anti-kingmaking constraint stands: reputation buys capital efficiency (less bond per cap), never rank. Parameters TBD at implementation: base-cap size, starting bond % (~10 per HP-37b analysis), floor % (~2–3), ramp length, reset severity. |

## A7. 2026-07-19 design cycle — buffers, Disco governance, rates & duration

| ID | Decision / analysis |
|---|---|
| HP-39 | **Withdrawal buffer lives at the vault/venue layer, not the protocol** (owner direction, analysis concurs it is enough). No forced protocol-wide 10% idle (that is exactly the yield drag this design exists to avoid). The distributed equivalent: each vault instance declares an **instant-liquidity fraction** as a standardized, queryable parameter; the effective system buffer = transmuter idle inventory (first stop, already congestion-priced by the HP-13 utilization fee) + Σ vault instant-liquidity across the redemption-exposed set (second stop, reachable pro-rata via the HP-25 buckets). Buffer sizing is endogenous: an under-buffered vault is a redemption-failure (slash) waiting to happen, so vaults self-size against their declared exposure. UI publishes aggregate withdrawal capacity so lenders see serviceable exit depth ex-ante. |
| HP-40 | **Disco manager skin-in-the-game metric** (owner): each Disco manager's own capital in the tranches they manage, as an absolute figure and as % of their managed TVL, published as a standard queryable metric (UI surface + tracker view). No mechanism change — pure visibility. |
| HP-41 | **PROPOSAL (owner-initiated, guardrails mine): deposit-pro-rata supply-cap voting in Disco.** Owner: caps are "too important a parameter to not control" — concur: LTV is the *price* of collateral risk and caps are the *quantity*; the same capital that eats collateral losses should set both, and LtvDisco's deposit-weighted LTV averaging is already the exact primitive — extend it to caps. Guardrails required: (a) vote weight from **time-committed/locked** deposits only (whale-deposit→vote→exit gaming); (b) per-epoch cap-change rate limit; (c) the code-immutable global hard ceiling stays above any voted value; (d) HP-40 skin metric published alongside every cap vote. |
| HP-42 | **Rates: no tbill oracle — venue competition IS the risk-free-rate transmission** (owner preference, mechanism articulated). The market user's BUG-3 complaint (rate curves calibrated for a low-rate era paying lenders sub-tbill at target utilization) is a disease of *administered rate curves*. This design has **no rate model, only rate discovery**: lender yield = 80% of vault payments; vault payments are bid off external venue yields; and stablecoin venue yields already arbitrage against tbills — capital leaves any venue paying under RFR, so vault payments (and hence the avoidance rate, HP-35b) settle above it endogenously. A rate curve can go stale; a competitive bid cannot. Bonus properties: tbill moves transmit smoothly (venue yields drift, no oracle jumps), and the mechanism is **unit-agnostic** — CDT-denominated venues discover CDT-native rates identically, which matters "as we evolve away from USD one day." Anti-goal recorded: never add an RFR oracle; if lender yield sits below tbills at equilibrium, that is the sufficiency dashboard (HP-OQ-1) saying the venue set is inadequate — fix the venue set, not the rate. |
| HP-43 | **Duration (BUG-4 answer): three layers, no new machinery.** (1) *Deployed borrowers have structural duration safety*: gains-contingent charging (HP-30) means cost is a fraction of realized yield — a deployed borrower can never "wake up to an 18% borrow rate" because the charge cannot exceed the gain; negative carry is impossible by construction (stronger than any fixed-rate promise, and the Kelp-class stuck-carry failure mode is fee-free here). (2) *Undeployed borrowers*: the avoidance rate is smoothed + step-capped (HP-35), so shocks are bounded and slow. (3) *Explicit duration*: the retained fixed-rate segment machinery (1/3/6-month, HP-35) quotes locks off the avoidance rate within its multiplier — real fixed-term borrowing survives the cutover. Not offered (deliberately, for now): fixed-term *lender* products (Term-style); lender duration is a future product question, not a launch gap. |
| HP-37b | **Bond-% sizing analysis (owner asked: is 5% too high or too low — the number matters).** The number depends on the bond's JOB, and the job is deterrence, NOT loss backstop: curators never custody funds (the audited template does), so theft-scale malice is contained by template audit + depositor opt-in (§A4), and no affordable bond % could backstop AUM anyway — do not pretend it does. What the bond deters: redemption-grief and process failures. Grief gain ≈ curator fee on delayed AUM ≈ 0.5% × cap × (delay/yr) ≈ ~0.01% of cap per grief-week — even a 1–2% bond with 10%-per-incident slashing over-deters by orders of magnitude. Empirical anchor: Lido CSM (the structurally comparable case — permissionless non-custodial bonded operators) settled at ≈4–8% bond per validator; THORChain's >100% applies only because nodes custody funds — irrelevant here. **Verdict: 5% is the right order of magnitude (matches CSM); 2–3% is defensible after the reputation phase-down; never justify any % as a backstop.** The real permissionless-safety variables are template audit quality and base-cap size, not the bond %. |

## A8. Implementation backlog (added 2026-07-19 — the build plan of record)

Workstreams W1–W5, each a branch-sized unit with its own change-control gates.
All new surface is PORT-ONLY (N4): tag at introduction, no Rust analogue, no
.qnt edits (Quint tree is downstream of Rust).

| WS | Scope | Depends on | Delegation shape |
|---|---|---|---|
| **W0 — gates** | **Step 1: commit this memo** (done 2026-07-19 — the design record must be durable before further design batches or any build). Then: absorb the owner's final design batch (one more incoming — expect further HP-N addenda; the offchain-vault section in it is pre-ruled ignored per HP-34); sufficiency model (HP-OQ-1 go/no-go); N2 CAPITAL_LOSS rows (bond/slash registry, draw tracker, redemption engine, HP-41 cap voting); parameter pins (base cap, bond start/floor %, ramp length, avoidance genesis seed, TWAP/step-cap); MetaMorpho mapping memo. | — | Main-loop analysis + sonnet explorers over Morpho repos |
| **W1 — cutover/removal** (= `feat/remove-redemption-pricing`, extended) | Stage 1: CPC + CdtOracle delete (ruled). Stage 2: under-peg bump delete (HP-19). Stage 3: interest *destination* logic delete; keep accrual + smoothing + fixed segments; re-point base rate at an `IAvoidanceRateSource` seam (config-fallback stub until W3 ships). Measure EIP-170 relief per stage. | Stage 3 needs only the seam interface, not W3 itself | Opus implementation, main-loop review, per-stage commit + spec-sync |
| **W2 — curator layer** (MetaMorpho variant; NEW contracts, no Cdp size pressure) | Roles+timelocks, supply/withdraw queues over venue wrappers, per-market caps; standardized profit tracker (HP-34/HP-30: realized-withdrawable recognition, permissionless `settleProtocolPayment`, gains-only charge); payment ledger + trailing realized % + 7d declared-% gate; bond registry (base cap, bond-to-boost, linear reputation ramp HP-37c, 10%-per-incident slash → RevDist HP-8, exit winddown HP-27); CDT buffer (HP-11). | W0 complete (mapping memo, params, N2 rows) | Largest build; opus agents per module, Fable architecture/review; full verification ladder per module |
| **W3 — redemption engine + rate discovery** | 0.5% buckets + pro-rata distribution (HP-25); inline bounded walk in lender withdraw w/ carry-over (HP-6); in-place swap (HP-3); seniority claim queue + keeper fulfillment funded by slash (HP-9); avoidance rate = lowest-bucket AUM-weighted (HP-35b), hold-last + genesis seed, feeding the W1 seam; settle cranks (HP-38c). | W2 tracker + payment ledger | Opus + main-loop; heavy invariant/fuzz work |
| **W4 — transmuter changes** | Per-vault draw/retire tracker (HP-23); CDT→USDC terminates only in registered vaults (HP-12); utilization-curve fee on public USDC→CDT (HP-13); accumulator exemption for vault flows. | Tracker interface agreed w/ W2; otherwise independent | Opus; Transmuter is EIP-170-red — measure sizes |
| **W5 — Disco side** | Skin-in-game metric views (HP-40); deposit-pro-rata cap voting w/ guardrails (HP-41, after ratification). | HP-41 ratification | Small-medium, independent |

Ordering: W0 → (W1 ∥ start W2 scaffold) → W2 → W3 → W4 can interleave after
its tracker interface is pinned → W5 anytime post-ratification. Every
workstream: tests + invariants + deploy-sim wiring requires + verbose-spec
sync + KNOWN-BY-DESIGN/PORT-ONLY entries + mutation targets for the money
paths (tracker, slash, redemption swap).

## A9. Transmuter-as-liquidator (added 2026-07-19, owner-initiated — PROPOSAL set)

Owner ask: let transmuter tranche CDT liquidate CDP positions and take the
collateral into the tranche — Liquity-style compounding-liquidation yield —
as a *supplement* to LiqQueue, without merging contracts. Historic blockers:
multi-asset-per-bid stability-pool replacement + the "liquidate and compound
vault" wrappers that needed complex vault-token tracking.

| ID | Analysis / proposal |
|---|---|
| HP-44 | **Both historic blockers dissolve in this system's structure.** (a) *No per-user tracking is needed*: Liquity needs P/S product-sum math because deposits (LUSD) and gains (ETH) are different units per-user; transmuter tranche shares (`trancheStates[asset][junior]`, Transmuter.sol:225, `vault_token_supply`/`total_staked`) are **denomination-blind value claims over the pot** — a liquidation is just a composition change (CDT burned to repay debt, collateral in at discount), the share rate captures the premium, and compounding is automatic. The bug class that killed the old vault-token attempt cannot exist because there is no per-user liquidation state at all. (b) *The multi-asset-one-bid problem is gone*: tranches are already per-collateral-asset — asset X's tranche only ever liquidates asset X collateral. This is Liquity v2's per-branch pool structure, already built. |
| HP-45 | **Architecture: no merge.** LiquidationEngine gains one more liquidity-source step behind an interface (same pattern as LiqQueue / venue recall): order = LiqQueue premium bids first (competition → cheaper premiums for borrowers), transmuter-CDT backstop second (fixed Liquity-style premium), bad-debt cascade last. Narrative shift: tranche capital stops being only the loss-eater at the end of the waterfall and becomes the premium-earner earlier in it. |
| HP-46 | **The one real design fork — what happens to received collateral.** Option A: retain in pot; exits pay pro-rata **in-kind** across all held assets (max Liquity upside — hold the discounted collateral; preserves the no-oracle-at-exit property; cost: exit UX pays N assets, exit loops). Option B: **instant Dutch-auction recycle via the existing Auction contract** — collateral auctions immediately, proceeds (CDT/USDC) return to the tranche; pot stays two-asset outside auction windows; exits unchanged; premium compounds as cash; loses collateral-retention upside; near-zero new state. **Recommend B first** (most stress-testable), A later as an opt-in per-tranche flag if retention demand is real. NEVER: oracle-valued exits over a multi-asset pot (imports oracle-manipulation surface into the one contract that deliberately has none). |
| HP-47 | **Guards**: per-epoch cap on the fraction of tranche CDT usable for liquidations (protects USDC→CDT swap-side inventory); junior-first consumption (matches the risk hierarchy — junior earns the premium first and eats losses first); premium fixed/bounded, not discretionary. **Stress-test hook that already exists**: `trancheRateAssurance` / `_assertRateNonDecreasing` (Transmuter.sol:~90,230) — the invariant "share rate never decreases except spec'd bad-debt events" is precisely the property a liquidate→auction→proceeds cycle must preserve; the fuzz/invariant harness extends the existing machinery rather than inventing new. |
| HP-48 | **Honey-pot interaction**: this adds a fourth lender-yield leg (swap fees + revenue share + 80% of vault payments + liquidation premium) — direct HP-OQ-1 sufficiency relief, funded by borrower liquidations rather than the fee ledger. W-numbering: slots as **W6** in §A8 (depends only on the engine interface, parallel to W2-W5). |
| HP-49 | **RULED (owner, 2026-07-19) — corrected architecture, supersedes HP-45 and narrows HP-44.** Two separations: (1) **Transmuter backstops the LiquidationQueue from inside it**: the transmuter deposits tranche CDT as its own LQ bids at premiums it chooses — same functionality as any bidder, its liquidity simply sits in the LQ. No engine changes, no new liquidity-source interface: the integration is transmuter→LQ client-side (one authorized bid path). **Participation is PER-USER, not pooled** (owner, 2026-07-19 — this corrects a same-day deposit-weighted-election misreading, superseded within hours): each tranche depositor toggles an amount of their own stake into LQ bidding at a premium tier they individually pick, or stays out; the transmuter holds no premium opinion and deposits nothing on its own. Rationale: alpha lives at the margin — a user who knows a low-premium fill is profitable must be able to move THEIR liquidity down-tier to capture flow; an averaged tranche premium buries the signal under the herd. Accepted complexity, and where it actually lands: **the LQ already owns per-user-per-premium-slot pro-rata bid accounting** (the Liquity-style P/S product-sum machinery) — fills and collateral attribution reuse it; won collateral goes to the individual user (no auto-compounding; wrapper vaults are the passive product). There is NO stake split (owner, 2026-07-19): **the same capital multi-uses — double-dipping is intended.** Toggled CDT keeps its full tranche role (revenue share, waterfall exposure) AND earns liquidation gains, because it bears the risks of both simultaneously. One deposit = one principal carrying multiple risk/reward streams. Bids retractable; junior/senior status preserved across toggles. Collateral the transmuter wins accrues to the pot — HP-44(a)'s no-per-user-tracking property holds *for the transmuter's own position* (share rate captures the premium), and the HP-46 fork (recommend B: auction-recycle) governs the winnings. **CORRECTED (owner, 2026-07-22) — the preceding sentence is WITHDRAWN.** Verbatim: *"the 'tranche' isn't earning anything. The user who's deposit it is is earning the collateral and will claim it in the LQ just like every other LQ deposit."* and *"junior first is unnecessary. from the user perspective its all prorata."* So: the election IS an ordinary per-user LQ bid (`Bid.user` == the depositor); on a fill the consumed CDT comes OFF THAT DEPOSITOR'S POSITION (share burn at the live rate — Liquity stability-pool semantics, and the fix for the C6 `invariant_escrow_is_backed` failure); the won collateral is the DEPOSITOR'S, claimed with `claimLiquidations`. The tranche earns nothing from a fill, there is NO recycle (HP-46 is moot on this path), and there is NO junior-first ordering. See docs/W6-TRANSMUTER-LIQUIDATOR-DESIGN.md. (2) **User-facing compounding liquidations are NOT native**: LQ collateral goes to the bid owner and the liquidating contract needs the user's CDT amount — per-user compounding inside the transmuter is out. Instead, **a wrapper vault is created around LQ bidding**: a curator vault whose venue/strategy is LQ bids — deposit CDT, bid, win collateral, sell promptly, compound, pay the protocol % like any vault. LQ becomes a listed venue in the honey-pot; ALL standard curator machinery (4626 shares, tracker, ranking, bond) covers it with zero bespoke stability-pool tokenization — the old vault-token-tracking failure is avoided by selling won collateral promptly (short NAV-valuation window), an instance/template design detail. |
| HP-50 | **RULED (owner, 2026-07-19): one deposit backs MULTIPLE assets' liquidation queues simultaneously** (per-asset premium elections on a single shared principal — "the same way it's used in multiple tranches"). This is THE new, complex infrastructure, and it lands **foundationally in the LiquidationQueue**, not the transmuter. The accounting regimes, honestly framed: (i) *global pool, no per-asset selection* (thUSD-style: every deposit backs every asset pro-rata) — simple P/S math, but kills the per-asset alpha expression that motivated per-user premiums; (ii) *per-(asset,tier) siloed deposits* — simple, but kills the capital efficiency (1 deposit can't back N assets); (iii) *shared principal + per-asset elections* — the target. (iii)'s hard core: when asset A's liquidation consumes a user's principal, that user's effective depth in assets B..N shrinks too, but B..N's tier totals are stale until reconciled — cross-set lazy-depletion composition does NOT reduce to per-tier product/sum indices (participant sets overlap but differ per event). Candidate mechanisms: bounded-staleness with cranked reconciliation rounds + conservative haircuts on stale totals; or a capped participation set (deposit backs ≤ K assets) with eager cross-tier total updates. **The safety invariant that must hold under ANY mechanism: the queue must never believe it has more consumable CDT than exists** — understatement is safe (bids under-fill), overstatement is queue insolvency. This component gets the FULL formal stack before code: Quint model of the cross-asset depletion, invariant fuzz harness, mutation targets — this is the "stress-tested out the wazoo" gate made concrete. Related detail to pin: virtual bids (CDT stays in the pot, LQ holds a claim serviced on fill) vs physical transfer — virtual maximizes the multi-use philosophy (same CDT backs swaps until consumed) but creates a swap-vs-fill race needing a commitment-solvency rule; physical is simpler but single-purposes the capital. |
| HP-51 | **RULED (owner, 2026-07-19): physical in the transmuter, virtual in the LQ** — the CDT stays in the transmuter's pot (it uses the capital more: swaps, exits) and the LQ holds virtual bid claims serviced at fill time. Commitment-solvency rule satisfying HP-50's never-overstate invariant: the LQ values transmuter-backed depth conservatively as min(aggregate virtual commitments, current pot CDT × usable fraction (HP-47 cap)), re-queried at fill; a swap-drained pot deflates bids gracefully (partial fill, never a phantom fill). Understatement is the safe direction by construction. |
| HP-52 | **PROPOSAL — cohort/profile accounting to make eager cross-updates efficient** (owner: doubts eager can be efficient, agrees it beats a crank if achievable). Exact per-user eager updates via pairwise-overlap aggregates blow up combinatorially (each event needs triple-intersection masses). But if users participate via **profiles** — registered (asset→tier) participation sets — every cohort is homogeneous: one event on tier T multiplies a single depletion factor per profile registered on T, and per-(asset,tier) totals are sums over the ≤C registered profiles. Event gas = O(profiles-on-that-tier), a few SSTOREs each, bounded by a per-tier profile registry cap (~32); user principal = deposit × Π(their profile's factors) — Liquity-style product math WITHIN each cohort, where it is exact. Profile creation permissionless up to the registry cap (dust minimums as anti-spam); popular combos aggregate, bespoke views create new profiles — alpha expression preserved. Changing participation = leave profile (realize) + join another. Fallback if registry-cap UX proves too tight: the cranked-reconciliation regime from HP-50. |
| HP-52b | **RULED (owner, 2026-07-19): displacement-by-size eviction + empirical cap.** "Unregistered" defined precisely: the profile is only a registry entry — the deposit never lives in it. Eviction of profile P from a tier slot leaves the deposit fully intact (still in the tranche: revenue share, waterfall, all other legs of P live) and only PAUSES the displaced leg's liquidation exposure (not counted in tier depth, no fills, no depletions) with accrued gains/losses preserved in a frozen factor snapshot; nothing force-realized. Re-entry = member re-elects into a registered profile (lazy migration from the snapshot on next touch) or the profile outgrows the new smallest incumbent. The pause is unavoidable: the registry slot IS the participation (being in the event loop is what participating physically means). Registry DEDUPES — one profile per unique combo (duplicates can't register; joining the existing combo is forced) — so displacement only hits genuinely distinct strategies and the paused capital is the tier's smallest slice by construction. Optional incubation slots (young profiles displacement-exempt) deferred from v1. **Cap number C: a CODE CONSTANT found empirically** by gas-profiling the real implementation — worst case = event on a full registry with max-leg profiles, including the interaction with the HP-6 withdraw-walk bound (multi-tier walk × C profile updates); not a governance knob. |
| HP-53 | **RULED (owner, 2026-07-19): the profile system is LQ-native and capital-source-agnostic, and single-leg strategies are never registry-restricted.** (1) Multi-asset profiles are equally available to **direct LQ-only depositors** — the transmuter is just one participant class whose escrow is virtual (HP-51) while direct deposits are physical; principal accounting is identical, only escrow location differs. (2) **Single-(asset,tier) strategies live in the tier's native bid pool** — the LQ's existing per-slot Liquity-style P/S machinery — which is ONE aggregate regardless of bidder count (one update per event), so it needs no cap and is exempt from the registry and from displacement: a plain single-asset bidder can never be evicted. Event loop per liquidation = 1 native-pool update + ≤C profile updates; tier depth = native pool + Σ profile contributions (each split across physical and virtual escrow). |
| HP-54 | **Gate (owner, 2026-07-19): heavy gas-cost analysis is a named precondition for the HP-50/52/53 component** — a parameterized benchmark suite (full registry × max-leg profiles × event loop; withdraw-walk × tiers × C updates; settle cranks; eviction path) run before the design is declared implementable, producing the empirical cap C (HP-52b) and the walk bounds (HP-6). Sits alongside the formal-stack gate (Quint + invariant fuzz + mutation). **RESULT (2026-07-21, docs/HP54-GAS-REPORT.md):** benchmarked against Layout A (eager cross-tier updates — a lazy product is impossible cross-asset per HP-50). Event cost linear in C×legs (~1,093 gas/incumbent×extra-leg = one warm cross-leg SSTORE); governing worst case = 5-tier walk × C=32 × legs=4 = **908,733 gas**. C=32 CONFIRMED. Formal-stack gate also met: specs/quint/solidity_lift/lq_profiles.qnt clean at 20k×25, never-overstate invariant proven to bite. |


## A10. HP-OQ-1 sufficiency verdict (2026-07-21, live market data)

Inputs (DefiLlama API + FRED/TradingEconomics, pulled 2026-07-21): 3-mo
T-bill **3.80%**; blue-chip stablecoin venues at RFR-parity or below — Aave
v3 USDC 3.25% ($190M), Sky sUSDS 3.60% ($4.75B), Ethena sUSDe 3.98%
($1.58B); curated Morpho USDC vaults 3.4–5.0% (up to ~7% for high-yield
variants); >10% only in unverified/exotic venues (Saturn 27%/$76M,
APXUSD 13.9%/$154M — incentive composition unconfirmed). yvUSD data
low-confidence (7.2% on $2.9M per DefiLlama; does not reconcile with the
July tweet figures — likely a different vault mode). The 2024-era 500bps
DeFi-over-RFR spread is gone; structural spread today ≈ 0–150bps.

Recomputed break-even (formula: y* = c/(0.8u) + s_u + s_c, HP-20 split):
lender outside option c ≈ **4.0–4.5%** (not the 5.5–6% assumed pre-data),
u = 0.85–0.9 → required p ≈ 5.6–6.6% → **y\* ≈ 6.9–8.0%**, roughly 2 points
easier than the pre-data estimate. But the venue side compressed too: the
passive blue-chip set (3.3–4%) can NEVER clear y\*.

**Verdict: CONDITIONAL GO.** The model clears iff the deployed venue set
sustains a weighted y ≥ ~7% — i.e., sufficiency is a *curation* outcome,
not a market given. Three structural reliefs make that credible: (1) the
whole thesis is that curators hunt spread — passive parity venues are
exactly what the ranking starves; (2) our two **endogenous venues** (HP-49
LQ-bidder vaults earning liquidation premia; HP-33 LP vaults earning
fees) produce yield uncorrelated with the compressed lending curve;
(3) CDT-denominated venues consume zero lender capital (pure numerator).
Lender pitch is also easier at compressed rates: paying lenders ~4.3–5%
is a visible premium over every blue-chip alternative AND over T-bills —
the BUG-3 "why would I?" test passes with a thinner y than assumed.

Gate for launch (feeds HP-21 UI tagging and W2 listing): the sufficiency
dashboard tracks **spread**, `y_weighted − c_realized`, not absolute
levels; launch venue set must clear y_weighted ≥ 7% or lender yield lands
sub-T-bill and BUG-3 bites. HP-OQ-1 status: resolved as a monitored
condition, not a blocker.

## A11. Parameter pins (owner, 2026-07-21)

| Parameter | Pin | Note |
|---|---|---|
| Registry cap C (HP-52b) | **32, CONFIRMED** (was provisional) | HP-54 gas profiling done (2026-07-21, docs/HP54-GAS-REPORT.md): worst case = 5-tier withdraw walk × C=32 × legs=4 = **908,733 gas** (45% of a 2M/liquidation budget, 1.09M headroom); linear break-even ≈ C≈70, C≥64 unsafe at legs=4. 32 stands. |
| Bond-free base AUM cap (HP-37c) | **$100k** (owner, 2026-07-21) | The zero-bond experimentation tier; blast radius = own depositors only (§A4). |
| Bond curve (HP-37c) | **Start 20% of incremental cap → floor 5%, LINEAR ramp over 3 months** of clean record; slash resets the ramp | Supersedes the earlier "5–10% max" phrasing — stricter entry, fast phase-down. |
| Avoidance-rate genesis seed (HP-35) | **1%** | The borrower rate when no deployments exist; first deployer paying above it captures the rank. SET-ONCE per HP-A8. |
| Declared-% change gate | 7 days (HP-5, unchanged) | — |
| Redemption bucket width | 0.5% (HP-25, unchanged, code constant) | — |

W0 gate status: **CLOSED** (owner, 2026-07-21). The "final design batch" was
the §A9 liquidation-queue work — already absorbed as HP-44..54. All pins in.
Next per §A8 ordering: W2 scaffold.

## A12. Automated rule-based strategies (owner-initiated, 2026-07-22)

Driver: SEC warning (x.com/cryptographicas/status/2079951557081104895) — a
curator exercising discretion over others' deployed assets may be a fund
manager. Owner ruling: do NOT remove human curators; ADD automated rule-based
strategies as a first-class curator class, across disco, tranches, and
deployment vaults — enabling bootstrap without legal entities.

| ID | Decision / analysis |
|---|---|
| HP-55 | **RULED: automated rule-based vaults are a first-class curator class** alongside human curators. A rule-based vault exercises zero discretion post-deploy: strategy logic is an audited template, parameters are rules, no entity decides deployment of user assets — infrastructure, not asset management. Human curators remain the competitive discretionary tier. |
| HP-56 | **The role collapse (design).** Our curator machinery already treats curation as a parameter-set, so automation = collapsing roles onto rules: curator role → immutable rule contract (or absent — rules baked into the template); allocator → **permissionless crank** executing the deterministic rule (owner's "rebalance on deposits" = the supplyQueue walk IS deposit-time rebalancing; add a crankable rule-driven reallocate, e.g. sort venues by trailing realized yield within caps); owner → renounced post-deploy; guardian → unnecessary (nothing discretionary to revoke). Even the declared payment % can be a rule (auto-target a rank off the public ledger), bounded by the existing 7d gate + template rate caps (guards against reflexive rate wars between rule vaults). Bond: base-cap tier ($100k, bond-free) or deployer/protocol-seeded; slash mechanics unchanged — a rule vault is arguably SAFER on redemption serviceability since the buffer rule cannot get lazy. |
| HP-57 | **Performance framework: mostly already built.** The HP-34 standardized tracker + settled-payment ledger + realized-vs-headline APY publication rank automated and human vaults by IDENTICAL machinery — performance comparison is native, no separate framework needed. Addition: a standard performance view (net realized APY, drawdown, redemption-service record) via the existing lens pattern. |
| HP-58 | **Scope: all three curation surfaces.** (1) Deployment vaults: venue-rotation rule templates. (2) Tranches/LQ: automated profile election = a wrapper vault that elects premium tiers by rule — fully consistent with HP-49's per-user model, since the wrapper IS the depositing user. (3) Disco: ALREADY automated — lender-driven LTV averaging is the in-repo precedent that this whole pattern generalizes; deposit-weighted cap voting (HP-41) extends it. |
| HP-59 | **Bootstrap plan**: launch with flagship automated vaults occupying the honey pot day one (e.g. blue-chip rotation, LQ-bidder auto-compounder, LP range manager) — no entity recruitment required; human curators join to beat the rules. Slots as **W7** in §A8 (depends on W2 machinery only; parallel to W3). |

W7 scope clarification (owner Q&A, 2026-07-22): TWO template classes to
build — (1) deployment-rotation rule templates; (2) the tranche/LQ wrapper
vault (deposit aggregation + rule-based profile election + prompt collateral
disposal + compounding) — which GENERALIZES the HP-49 LQ-bidder vault, not a
new invention. ONE optional — disco vote automation (disco needs no wrapper
to be automated: deposit-weighted LTV averaging is already rule-native; a
wrapper only automates the choice itself). ZERO new role machinery: cranks
are permissionless + keeper-fee-paid everywhere (rivals already incentivized
per HP-38c); the rule IS the curator; the only human act remaining is
template audit/registration. Human discretionary curators = competition,
not operations.

Open (decide at W7 design time): rule-parameter immutability vs
narrow-band tunability; crank gas economics (existing ≤5% keeper-fee
pattern is the candidate); whether flagship bonds are protocol-seeded.

W7 RESOLUTION (2026-07-23, build): rule-parameter immutability question
**RESOLVED to full immutability** — every rule parameter is
`immutable`/constructor-fixed with NO owner/guardian/setter on either
template (trustless zero-discretion). Built as NEW contracts under
`contracts/vaults/rulevaults/` (PORT-ONLY N4), riding the frozen core
unchanged: `RotationStrategist` (Template 1) is a permissionless-crank
ALLOCATOR on a standard `CuratorVault`; `LqBidderVault` (Template 2) is a
CDT ERC-4626 wrapper that IS the depositing tranche user (HP-49), valuing
NAV at the tranche share rate and electing tiers by rule via `toggleLqBid`.
Both cranks permissionless; both flagships deployed + listed + owner
renounced in `_wireRuleVaults`. The one deploy-wiring seam: the registry's
trusted factory is the `RuleVaultFactory` SUPERSET (mints byte-identical
`CuratorVault`s AND recognizes `LqBidderVault`s) so Template 2 rides the
same listing/payment machinery without editing the frozen `CuratorRegistry`.
See `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` § "Curator layer — W7".

## A13. Mycelium naming + peg-rotation transition (2026-07-22)

| ID | Decision / finding |
|---|---|
| HP-60 | **Naming (owner):** **Mycelium** = the full-stack carry-trade design (zero-interest borrow → deployment vaults → curator layer → redemption/lender yield — the whole network). **Omakase selection** = curated deployment vaults that are NOT automated and have governors (the discretionary human-curator tier of HP-55). Automated rule-based vaults (HP-55..59) are the other tier; both rank on identical machinery. |
| HP-61 | **FINDING — there is NO automatic peg-rotation transition today, and the wiring actively blocks one.** Verified 2026-07-22: the Transmuter address is baked `immutable` in three organs — `CapController.sol:59`, `TranchePotAdapter.sol:39`, `DeploymentVaultFactory.sol:44` — and is SET-ONCE with an explicit `SinkAlreadyWired` revert in `RevenueDistributor.sol:1238-1240`. One-shot-initialized elsewhere (`Cdp.sol:890-891` junior/senior absorbers, `LiquidationEngine.sol:548`, `Acquisition.sol:632`, `DeploymentVaultBase.sol:185` per-instance) with only `Cdp.setTransmuterForPeg` (`:980`) freely re-settable. Consequence: rotating the peg quote today = **redeploying CapController + TranchePotAdapter + DeploymentVaultFactory + RevenueDistributor**, and every existing paired-asset deployment vault stays permanently bound to the old Transmuter (vaults are constructor-immutable by W2 design). That is a system migration, not a rotation — a direct conflict with the adaptable/rotatable-peg thesis, which is settled strategy. Note two things that DO survive rotation untouched: CDT-denominated vaults are already peg-agnostic (`transmuter == address(0)`, `DeploymentVaultBase.sol:85,180`) and the avoidance rate is unit-agnostic by construction (HP-42). Mycelium's *economics* rotate fine; its *wiring* does not. |
| HP-62 | **PROPOSAL — PegRouter indirection.** Introduce one permanent router address that every organ points at instead of a Transmuter; the router resolves to the active Transmuter per quote. Immutable/SET-ONCE wiring then becomes CORRECT rather than fatal (organs bind once, forever, to the router). Rotation = the router flips its active pointer; zero organ re-wiring. Retrofit cost: the four immutable/SET-ONCE organs above must be redeployed ONCE to adopt the router — do it before mainnet, not after. |
| HP-63 | **PROPOSAL — Transmuter registry with content-addressed dedup** (directly answers "don't duplicate"): `id = keccak256(quoteDenom, pairedAsset)` → address, plus an enumerable list of every Transmuter ever deployed and its lifecycle status (`Pending`/`Active`/`WindDown`). Deployment reverts on an existing id, so a quote/paired pair can never be double-deployed. Same content-addressed pattern validated in docs/CURATOR-LAYER-MAPPING.md (Morpho Blue market ids). The registry is the router's backing store. |
| HP-64 | **PROPOSAL — rotation rules.** (a) **Draws route to `active`; retires route to the Transmuter the position drew from** — W4 budgets (`drawnOf`/`retiredOf`) are per-Transmuter storage, so retirement MUST return to its origin or budgets desync and the anti-issuance guard breaks. (b) Old Transmuter enters **WindDown**: retirement + LP exits only, no new draws. (c) The active-pointer flip is gated: the incoming Transmuter must pass a live conformance probe AND a minimum-inventory threshold before it can go active. (d) **Automatable vs not — the honest split:** plumbing (discovery, dedup, routing switch, origin-retire routing, wind-down activation) can be fully automatic; **LP capital migration cannot** — inventory does not teleport, and the new peg's liquidity should be *earned*, not moved by decree. Designed correctly, the moment real inventory exists in the new Transmuter, the whole stack routes there with no re-wire. |

N2 obligation (before any handler): the router's active-pointer flip is a
capital-loss surface — a flip to an empty or hostile Transmuter strands
every organ's peg liquidity. Row needs **TL + GOV + CAP** (conformance +
min-inventory gate as the CAP). Add to specs/CAPITAL_LOSS_SURFACE.md as
HP-A11 when W8 is scoped.

W-numbering: this is **W8 — peg rotation**. Depends on nothing in W3/W7;
but its retrofit (four organs adopt the router) is cheapest BEFORE mainnet
wiring is finalized, so it should land pre-launch, not post.

## A14. Correction to HP-64(a) — budgets are per-ASSET, not per-instance (2026-07-22)

Owner challenge: "keeping W4 sound can result in tons of issues — how are
you going to ensure out goes back in the same way?" Correct: HP-64(a)
("retires route to the Transmuter the position drew from") is WITHDRAWN. It
is unenforceable (paired assets are fungible; a vault's USDC has been
deployed, compounded, partially withdrawn and commingled — there is no
per-instance token to send back) and it introduces a liveness trap in the
liquidation path (`repayUserDebt` pinned to a wind-down instance can fail →
bad-debt cascade). Replacement:

| ID | Decision |
|---|---|
| HP-65 | **The physical constraint does the routing.** A Transmuter only accepts its own paired asset, so a vault holding USDC can only retire at a USDC-paired Transmuter — routing is determined by ASSET, never by a bookkeeping rule about instance lineage. During a quote rotation the old and new Transmuters pair *different* assets, so cross-retirement was never possible in the first place; the rule was solving a non-problem while creating real ones. |
| HP-66 | **Budget key = (vault, pairedAsset), held in the PegRouter — not per Transmuter instance.** Durable across instance redeploys (a fresh instance would otherwise have `drawn == 0` and reject every legitimate retirement, stranding vaults). Any live Transmuter pairing that asset may serve the retirement. The anti-issuance property the budget actually protects (no CDT released beyond what was drawn) is a SYSTEM property per asset, not a per-venue one — binding it per-venue over-constrains and buys nothing. |
| HP-67 | **Wind-down cannot complete while obligations are outstanding.** A Transmuter may not finish wind-down while `Σ(drawn − retired)` in its paired asset is nonzero unless a live successor for that asset assumes the obligation. This is the enforceable version of "out goes back in": not token tracing, but *the exit is gated on the ledger closing*. |
| HP-68 | **Debt-retiring conversions are budget-exempt.** A paired→CDT conversion whose CDT is immediately consumed by a CDP repayment (liquidation recall `repayUserDebt`, `RepayCdp` intent fulfillment) is provably non-inflationary — the CDT is burned against debt in the same transaction. It is exempt from the budget and may execute at any live Transmuter for the asset. The budget continues to gate *buffer top-ups*, where the CDT stays in circulation — which is the only case it was ever protecting. This removes the liquidation-path liveness dependency entirely. |
| HP-69 | **If an asset leaves the system entirely** (no live Transmuter pairs it), residual budget is written off, not honored: it can never inflate, because nothing will accept the asset. Vault escape is the secondary market. |

**Implementation consequence (good news):** the W4 draw-tracker logic
relocates from `Transmuter` to the PegRouter, which becomes the
`ITransmuterDrawTracker` implementer. `CuratorVault` already codes against
that interface at a settable address — **no vault-side change**, and the W4
tests transfer with the logic. This also relieves ~5.1 KB of the Transmuter's
EIP-170 debt that W4 added.
