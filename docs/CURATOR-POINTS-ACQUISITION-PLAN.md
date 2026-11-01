# Curator Points v2 + Lender Acquisition Re-entry — Implementation Plan

**Date:** 2026-10-02 · **Repo:** membrane-solidity (`claude/clever-davinci-twexno`)
**Source design:** "Curator Points & Lender Acquisition Model" (@Trey, 2026-09-30).
**Scope:** how to move `PointsSystem.sol` from the 100K/month thirds model to the
400K/period four-bucket model, and how to bring lender acquisition back without
reviving the old `Acquisition.sol`.

**Status:** plan + first unblocked slices landed (see "Progress" below). Items
marked **OWNER** need a ruling before the code that depends on them is written.

## Owner rulings (2026-10-02)

| # | Ruling | Effect on this plan |
|---|---|---|
| R1 | **Disco stakers earn from the curator pile.** LtvDisco depositors set LTVs — they ARE the risk curators. | `LtvDisco._claimRevenueInternal`'s `awardLenderRevenue` leg moves to the curator buckets (liquid `r` + vested `r·w`). Their realized revenue is `r`. §5's "ask" on Disco stakers is closed. |
| R2 | **Fee sacrifice stays.** Therefore lender **revenue** points stay; acquisition sits **on top of** lending-revenue points. | Transmuter tranche-appreciation points + `settleSacrifice` are kept. §5's "drop" proposals for the Transmuter and sacrifice are withdrawn. |
| R3 | **Affiliates keep points on lending revenue.** | Lender-class affiliate legs (Transmuter, LtvDisco) stay. |
| R4 | **The slash asset is MBRN** for the Disco deposit and for vested rewards. | `S` and `U` are commensurable, so the §3 C5 unit concern is closed. The mirror fires from the Disco slash path. |
| R5 | **The points price is a config conversion** (1 MBRN per point, or 1 MBRN per $, kept low; may need checking; dynamic not obviously needed). | §4 A5 uses that conversion constant for the fake-demand cost bound. It needs no oracle. |
| R6 | **Acquisition fills the Transmuter.** Transmuter utilization is the trigger. | §4 A2 is closed. |
| R7 | **Recycler model accepted** (2026-10-02, "that's how other lending protocols work"). **And a step-by-step rate hike on debt that is NOT deployed** is still required. | §4 A3' is adopted. §4 A6 adds an undeployed-debt rate step-up. That reverses HP-22's bump retirement **for undeployed debt only**. |
| R8 | **Points have different jobs.** Curator points retain talent. Lender points (acquisition) make supplying liquidity economic. Points as a whole exist so that **fee sacrifice can split fees to boost regular revenue**. The points→MBRN **conversion rate must therefore be adjustable**: at 1:1, the break-even is where large capital flips wholesale into sacrifice. | §1b (new). The A5 cost bound uses the same conversion. |
| R9 | **Buckets, not a conversion rate** (2026-10-02, supersedes R8's conversion half). Inflation is a **weighted distribution of where value flows**, not a price lever. A fixed MBRN bucket lets the per-point price float, instead of letting supplied MBRN float. A conversion at market price would over-mint. Sacrifice flipping is **fine**: flippers forgo revenue, and non-flippers get more of it. The flip point is set by the market, not priced at $1 in the protocol. **Value flow per period:** curator 300K (200K vested + 100K liquid), borrower 50K, lender **revenue** 25K (new), lender **acquisition** 50K. **Acquisition trigger = Rust's ~90% utilization**: MBRN accrues as an incentive to existing lenders, with no MBRN pool to be bought. **The surcharge is market-driven, not fixed steps.** It moves faster when the market moves faster, and it starts only **after the acquisition emission cap is hit**. | §1b rewritten (no conversion; fixed buckets). Q1 and Q4 closed. §4 A3' rate and A6 controller rewritten. The value-flow weighting goes to an audit (§1c). |
| R10 | (2026-10-02) **Lender illiquidity must not be raw Transmuter utilization.** Deployed debt can be returned or recalled, so 100% utilization with fully recallable deployment is not the same risk. Measure it with **protocol signals** from the avoidance-rate / redemption machinery, not per-venue probes. **Vault curators share the curator buckets** with Disco stakers. **Vault-curator weight = yield delivered to users** (not fee, not protocol revenue), so curators are pushed to cut fees. **A realized vault loss burns unvested points** the same way the MBRN slash does. Acquisition numbers → simulation. | §1d critique, recorded below **before** any build. |
| R11 | (2026-10-02) **C-1 corrected by the owner:** the avoidance rate is meant to be the **depth-weighted average of the cheapest 9% of AUM** (board T2), and a vault whose redemption fails is charged in a **state distinct from its declared rate**, so a hike is observable (board T6/T10). Asserting a full walk on chain is impractical (gas), so lender illiquidity is read from **redemption failures surfaced by walking through the vaults that will fail**; the UI sims ahead so users do not waste gas. The undeployed-debt hike exists and fires on redemption failure. It should **reset when liquidity returns**, not on utilization. **Vault-curator weight = protocol yield paid** (not user yield): it is harder to game, user yield is already competitive, and the curator-fee/protocol-fee split mirrors fee sacrifice, so C-4 is fixed. **C-5:** burn by ratio, with a ceiling at the bond percentage. **C-6:** no loss discount; keep the skin multiplier but on **bond only** (own vault shares don't take first loss); the 1% floor is likely implied by required bonds. | §1e (QA round 2). |
| R12 | (2026-10-03) **No burn cap.** Retention rewards preserve talent; a 50% book loss should burn 50% of the stack. F-6 is withdrawn. **Points allocation is judged on whether each class's pay buys its job:** curators = retention, lenders = liquidity (pay is worthless if the mechanism doesn't keep them liquid), borrowers = ownership (as Hyperliquid did). | Applied in V2. Research + F-10 in `docs/POINTS-ALLOCATION-RESEARCH.md`. |
| R13 | (2026-10-03) No probe bounty. Assume a 100%-util crunch makes lenders partially withdraw and trip vaults. The **rate hike must be separate from tripping** but still read recallability. Curator 300K stands (a share of inflation, not a level). MBRN's revenue link = the Disco (~16% of revenue; no buybacks). **Borrower bucket 50K → 5K** (risk-reduction only). | V2 + sim updated. Rate-ceiling analysis + surcharge design in `docs/POINTS-ALLOCATION-RESEARCH.md` §5. |
| R14 | (2026-10-03) Acquisition points fire **only after recalls fail** (same gate as the surcharge: util + shortfall). Partial fills are a reality. Yes to the util+shortfall surcharge, to the accept-partial UI default, and to supply from zero. | `docs/POINTS-ALLOCATION-RESEARCH.md` §6; sim S8. |
| R15 | (2026-10-03) Points accrue **before** the surcharge (points-first lead). PSM-drain corrected (peg-debt borrowing, priced at the undeployed rate). Spend capped by revenue (total scales; split fixed). Flywheel = two parties attract the third. The curator-incentives branch is OK to touch, with a board note. | `LiquidityStressController` + `RedemptionEngine.lastShortfallAt` built on `feat/curator-incentives-integration`; analysis in `docs/POINTS-ALLOCATION-RESEARCH.md` §7; sim S9. |
| R16 | (2026-10-03) The surcharge must **not lag**. The points lead lasts **until the acquisition bucket is full, max 2 days**. Points are **marketing spend** (spend while profitable; issuance cycles; vesting retains curators). **No protocol buybacks**: make the three parties need MBRN. **Lenders pull curators** (addressable market). A higher avoidance rate is **rate discovery** (F-5 closed). Wire freely. | Cdp charges `uncovered × Δ∫s dt` at accrual (no segment-rate lag). The controller is wired in `DeployFullSystem`, with the lead via `IAcquisitionCapView`, on `feat/curator-incentives-integration`. Answers in `docs/POINTS-ALLOCATION-RESEARCH.md` §8. |
| R17 | (2026-10-04) Add the Transmuter + redemption checkpoints. The surcharge cap leans 100% (a lower cap under-prices real illiquidity). Buckets are per stretch, but variable inflation paid to lenders who sell is dangerous. Marketing framing: yes. Stake-for-discount bricks the flywheel (threshold flip), but borrowers and lenders need real sinks. | Checkpoints on 9 Transmuter entrypoints (before + after; the redemption path is covered at its only caller). SET-ONCE setters reject codeless addresses. Envelope + vested acquisition payout + auction-priced burn sinks (lender exit priority in stress, borrower capped-capacity priority) in `docs/POINTS-ALLOCATION-RESEARCH.md` §9. |
| R18 | (2026-10-06/07) Lender exit-priority auction liked (surfaces an existing pay-to-win race); borrower cap auction rejected. **No points boosts**: an incentive game must benefit users AND, by existing, the protocol, or surface a game already played. No Aave rehypothecation. Lockdrop v2 raises lending capital; protocol-owned floor that forgoes yield when large and compounds when small. Curator recall lane: none for insolvent venues. | Exit auction in `docs/POINTS-ALLOCATION-RESEARCH.md` §10. Lockdrop, POL floor, venue-curator MBRN utility, per-group pitches, launch prerequisites and owner decisions in `docs/LOCKDROP-V2-DESIGN.md`. CDT→paired 1:1 PoC (`ef15d946`, curator-incentives branch). |
| R19 | (2026-11-01) **The Disco gets 20% of revenue** (supersedes R13's ~16%; matches the coded `disco_ratio 20e16`, 19.8% net of the 1% skim). Safety Streak borrower-points proposal submitted for QA. | Sim S9 and research-doc algebra updated to 20%; LOCKDROP D16 resolved. Streak review in `docs/BORROWER-SAFETY-STREAK-REVIEW.md`. |

Why lenders were getting points "in the Disco" (owner question): LtvDisco's
revenue claim calls `awardLenderRevenue` for **Disco depositors**
(`LtvDisco.sol` `_claimRevenueInternal` STEP 5), under the 2026-08-19 ruling
"depositors get points based on revenue". They were filed in the `Lender`
class only because the three-class split had no better home. R1 reclassifies
them as curators.

### Still open after R1–R9

| # | Question | Why it blocks |
|---|---|---|
| Q1 | ~~Lender budget~~ **CLOSED by R9:** 25K revenue bucket + 50K acquisition bucket, separate. | — |
| Q2 | **Vault curators** (Tranche/Venue/Disco **vault** curators, `awardCuratorFee`). Do they share the same curator pile as Disco stakers? Is their `r` the fee or the gross revenue of the vault they curate? Do L1 (skin floor/multiplier) and L3 (loss discount) survive? | Defines the second feeder into the curator buckets. |
| Q3 | **Vault-curator loss.** Vault bonds slash CDT, not MBRN. Does a vault realized loss also mirror into unvested points? Proposal: mirror only on the Disco MBRN slash (R4), and drop L2 forfeiture. | Decides who calls `applySlashMirror`. |
| Q4 | ~~Conversion constant~~ **CLOSED by R9:** no conversion. Fixed buckets; the per-point price floats. | — |
| Q5 | Disco loss is **pooled** (`addBadDebt` lowers an asset's MBRN/VT rate for every depositor). The mirror needs a per-curator `s` and `S`. Proposal: a lazy adapter reads the per-asset loss index (as `DiscoVault.depositLossIndex` does) and applies the mirror on the curator's next Disco touch. | Design of the slasher that calls `applySlashMirror`. Not an owner number; noted so the hook isn't assumed to exist. |

## Progress

| Step | State |
|---|---|
| `CuratorVestingLedger.sol`: per-tranche linear 4y, mint-on-release, slash mirror `min(s·U,S)`, conservation ledger | Landed, with tests. Not yet wired: PointsSystem v2 calls `addTranche` (blocked on Q1/Q2). The slasher is blocked on Q5. |
| `lib/CuratorTenure.sol`: step weight 1.2→2.0 as tabled | Landed, with tests. |
| §4 A1: delete the dead Acquisition organ and its Transmuter/LtvDisco branches | Landed. Runtime bytes: LtvDisco 46,869 → 44,710 (−2,159); Transmuter 52,195 → 51,716 (−479). Both are still over EIP-170. |
| `PointsSystemV2.sol` (2026-10-02): R9 buckets (200K vested / 100K liquid / 50K borrower / 25K lender revenue), Disco stakers → curator buckets with tenure (R1), vault curators by protocol $ with skin floor+multiplier (R11), L2/L3 dropped, vested claims → `CuratorVestingLedger`, realized loss → burn `s·U`, uncapped (R12). ABI-compatible with v1 payers. **Built alongside v1, not wired** (F-9: deploy swap after `feat/curator-incentives-integration` lands). 13 tests; 5/5 mutants killed. | Landed. Open-decision values are `OWNER_TBD_*` placeholders (tenure gap 3 epochs, skin floor/target/cap). |
| `tools/simulations/points_value_flow.py` → `docs/POINTS-VALUE-FLOW-SIM.md` (S1–S7). | Landed. It sizes the open decisions and decides none of them. |

## Verdict

**Points v2: feasible as a redeploy of `PointsSystem` plus one new ledger
contract.** Pre-mainnet, so no migration is needed. Every consumer wires
`PointsSystem` once at deploy (`Cdp.setPointsSystem`, `Transmuter.setPointsSystem`,
`LtvDisco` init, `CuratorRegistry.setPointsSystem`), so only the deploy script
changes on the wiring side.

**Acquisition: build it fresh as `LenderAcquisition.sol`. Do not revive
`contracts/Acquisition.sol`.** The old organ ports a different model: owner-opened
deposit windows, a cliff with clawback, and a `bump_rate` that pushed into CDP
rates (HP-22 retired it, `Cdp.sol` "acquisition bump retired"). It also has two
known defects: it never takes custody of deposits, and
`sendAcquisitionRewardsToDisco` mints to itself without forwarding
(`script/DeployFullSystem.s.sol`, "ACQUISITION REMOVED" block). It is not
deployed, and nothing in it maps onto demand-triggered windows.

## 1. Current state vs. target

| Axis | Today (`PointsSystem.sol`) | Target (design doc) |
|---|---|---|
| Emission per period | `EMISSIONS_PER_EPOCH = 100_000e18`, 30-day epochs | 400K cap per period |
| Split | Thirds: Borrower / Lender / RiskManager (`CLASS_BUDGET`) | Curator-vested 200K, curator-liquid 100K, Borrower 50K, Lender-acquisition 50K |
| Mint semantics | Pro-rata on closed epochs; zero-activity epochs never mint | Same ("ceiling, not pre-mint"). **Keep as is.** |
| Curator weight | `awardCuratorFee` = curator **net fee** × L1 skin × L3 discount × sacrifice | `r_i` = **revenue curated**. Liquid: `r_i`. Vested: `r_i · w_i(tenure)` |
| Curator vesting | L2: whole epoch claimable after `OWNER_TBD_VESTING_EPOCHS = 3`. All-or-nothing. | Each accrual is a tranche with its own 4-year linear timer |
| Loss consequence | L2 forfeits every unvested epoch on `reportCuratorLoss` | **Slash mirror:** burn `M = min(s·U, S)` of unvested. Nothing else forfeits. |
| Departure | No concept | Departure forfeits nothing; it stops new tranches and resets tenure |
| Lender points | `awardLenderRevenue` from LtvDisco + Transmuter, every epoch | **Only** acquisition windows. No revenue-based lender points. |
| Acquisition | Dead organ, not deployed | New demand-triggered contract, 50K cap |

## 1b. Buckets, not a conversion rate (R9 — supersedes the R8 proposal)

*The 2026-10-02 draft proposed `mint = points × c` with a governance-set `c`. Withdrawn.*

Every bucket stays a **fixed MBRN pie per epoch**, paid pro-rata to weight. That is today's
`BUDGET · w / W` claim formula, so nothing is priced in the protocol.

- **Value per point = `bucket · P / W`.** It floats with MBRN price and participation. That is the
  intent: "the price scales instead of the supplied MBRN scaling."
- **Sacrifice is self-balancing inside a bucket.** Suppose sacrificers flip. `W` rises, so value
  per point falls. Their forgone fees stay in the payer's pool and lift non-flippers' revenue. The
  flip point is wherever the market puts it. Nothing pins it at $1, and nothing over-mints,
  because the pie is fixed.
- **PointsSystem keeps "no owner, no tunables".** The R8 governance setter and its
  `CAPITAL_LOSS_SURFACE` row are no longer needed. Bucket sizes are code constants. Changing the
  value-flow weighting is a redeploy decision informed by the §1c audit.

## 1c. Value flow (R9) — the thing to audit

| Bucket | MBRN / 30-day epoch | Share of max | Form | Weight |
|---|---|---|---|---|
| Curator vested | 200,000 | 47.1% | 4-year tranches (`CuratorVestingLedger`) | revenue curated × tenure `w` |
| Curator liquid | 100,000 | 23.5% | Liquid | revenue curated (Disco stakers R1 + vault curators, per Q2) |
| Borrower | 5,000 (R13; was 50,000) | — | Liquid | debt retired across volatility windows (unchanged) |
| Lender revenue | 25,000 | 5.9% | Liquid | realized tranche appreciation + affiliates, sacrifice-boosted (R2/R3) |
| Lender acquisition | 50,000 | 11.8% | Liquid, rolling 7-day release | supply present while utilization ≥ ~90% (§4 A3'). **Mints only when triggered.** |
| **Max** | **425,000** | 100% | | |

Steady state (no scarcity): 375K per epoch, of which curators get 80%.

**Audit questions (owner asked, 2026-10-02):**
1. MBRN per $ of value each class generates: curator revenue vs lender revenue vs borrower
   debt retired.
2. Does the borrower bucket's weight (debt *retired* in volatility windows) still match what we
   want borrowers paid for?
3. Long-run dilution by class at realistic TVLs.

Measure these from the simulation harness or from fork traces before launch. Don't assume them.

## 1d. QA of R7–R10 — challenges to resolve before building (2026-10-02)

The owner asked for critique, not agreement. Each item gives the evidence and a recommendation.

**C-1. "% of curator AUM under the avoidance rate" is degenerate as stated.**
- The avoidance rate *is* the AUM-weighted realized rate of the lowest bucket that has a member
  holding ≥ 3% of exposed AUM (`CuratorRegistry._refreshAvoidanceRate`, `MIN_AUM_DISCOVERY_BPS =
  300`). By construction, the only AUM strictly below it is dust or members within that same
  lowest bucket. The metric reads ≈ 0% almost always.
- The direction is also suspect. Under the honey-pot design, **illiquid venues pay *above*
  avoidance to buy their way out of the redemption walk**. The walk goes lowest-payer first
  (`RedemptionEngine._walk`). Low payers are the ones *willing* to be redeemed. A high premium
  over avoidance is the illiquidity tell, not a rate below it.
- **Recommendation:** measure the outcomes of attempted recalls, which the protocol already
  emits, rather than rate positions:

| Signal | Source | Strength | Weakness |
|---|---|---|---|
| Unserved seniority claims, `claimedCdt` | `RedemptionEngine` | Direct: lenders who tried to exit and could not | **Fakeable for free.** `redeem(…, maxVaults)` lets the caller under-walk, so a 1-vault walk leaves a leftover that becomes a claim, and `cancelClaim` refunds it. Only usable as "claims that survived a FULL `MAX_WALK`", age-weighted. |
| Redemption shortfall slashes | `VaultSlashed` / `registry.slash` | A venue that could not deliver; costly to fake (the slasher loses bond) | Discrete and lagging |
| Avoidance-rate trend | `CuratorRegistry.avoidanceRate()` | Venues bidding up to avoid recall = scarcity of liquid venues | Slow. Realized rate is a **30-day trailing** payment ring (`PAYMENT_SLOTS = 30`, daily) |
| Transmuter utilization φ fee | `Transmuter.currentUtilizationFeeWad` | Already priced into every redemption | Measures PSM inventory, not recallability (the owner's objection) |

  Proposed lender-illiquidity gate:

  `Transmuter util ≥ 90%` **AND**
  (`full-walk unserved claims > 0 for ≥ T` **OR** `shortfall slashes in window` **OR**
  `avoidance TWAP rising past a band`)

  In words: the PSM is drained **and** the recall lane is failing.

  For cheap reads, the registry should keep running per-bucket AUM sums instead of scanning
  buckets.

**C-2. The R7 surcharge may already exist.**
- `Cdp._refreshAdaptiveRate` already sets the borrower-rate destination to `avoidanceRate()`,
  exponentially smoothed. CS-1 already zero-rates deployed (covered) debt.
- So when venues bid avoidance up, the undeployed-debt rate rises on its own, as a market-driven
  hike on undeployed debt only.
- What it lacks is speed: a 30-day trailing ring plus smoothing. It also has no tie to the
  acquisition cap.
- **Recommendation:** before building a second rate controller, decide whether A6 is
  (a) a faster input to the existing destination (e.g. `max(avoidance, avoidance × f(illiquidity))`)
  or (b) a separate surcharge. Two controllers chasing the same signal will oscillate. Option (a)
  is about one line in the destination and saves Cdp bytes.

**C-3. Yield-to-users weight has three holes.**
1. **Risk-seeking.** Gross yield rewards taking risk, which is the failure L1/L3 were built
   against. **Measure yield above the high-water mark** (net of losses). `AlignedVaultBase`
   already keeps an implicit HWM (`lastSettledAssets` is never lowered on loss).
2. **Wash yield.** A curator who is also the main depositor can pay "yield" into their own vault:
   a round trip that costs ~0 and earns points. **Count only yield attributable to external
   shares.** The skin measurement already isolates the curator's own shares.
3. **Venue yield is unverifiable.** Disco-staker revenue is CDP interest, a real cost to
   borrowers. Venue yield is whatever lands in the vault.
   - The HWM plus external-shares rule is the minimum defense.
   - Simulate a self-funded wash before ruling.

**C-4. One curator pie, two units, so one group takes it all.**
- The two weights are in different units:
  - Disco stakers are weighted by protocol revenue share.
  - Vault curators are weighted by user yield on AUM.
- Illustrative numbers: $100M vault AUM at 8% gives $8M/yr. Disco revenue might be ~$1M/yr. Vault
  curators would then take ~89% of the 300K.
- This is exactly the source doc's open decision 4 ("how risk curators and venue curators are
  measured on one scale").
- **Recommendation:** fixed **sub-buckets per curator type** (e.g. 150K/150K, set by the §1c
  audit), each pro-rata inside, rather than one pie.

**C-5. Vault-loss mirror units.**
- Vault losses are CDT/USD and unvested points are MBRN, so `min(s·U, S)` needs a price, which R9
  rejects.
- **Recommendation:** for vault losses, burn **`s·U`** (fraction of AUM lost → same fraction of
  unvested). It is unit-free and `reportCuratorLoss` already passes `s`.
- Cost: no 2×-slash cap. A 100% loss burns 100% of unvested.
- Fire **once per incident**. Today a redemption failure calls `registry.slash` →
  `reportCuratorLoss`, and a realized loss calls `reportCuratorLoss` + `slashOnLoss`, so one event
  can mirror twice.

**C-6. L1 / L3 explained (owner asked).**
- **L1 skin** = (bond + time-weighted own shares) ÷ managed TVL. Below 1% the curator earns zero
  points. Above it, a multiplier rises to 2× at 10%.
- **L3 loss score** discounts future awards after a realized loss (5× slope, max 75%) and decays
  50% per clean epoch.
- **Recommendation:**
  - **Drop L3.** The mirror (C-5) plus HWM yield (C-3) cover it.
  - **Drop the L1 multiplier.** Tenure is the boost now.
  - **Keep the L1 1% floor.** It is the only thing stopping zero-skin vault spam from farming the
    liquid curator bucket, which has no clawback.

**C-7. Acquisition now pays incumbents (A3'), so the trigger is the whole cost control.** With
C-1's gate, a fully recallable book never opens a window. That is good. But it means the 50K
bucket may rarely mint. Simulate the expected mint rate per year before ruling that 50K is the
right size.

## 1e. QA round 2 — R11 (2026-10-02)

**F-1 (CORRECTED 2026-10-02 — I was wrong).** The machinery exists on
`feat/curator-incentives-integration` (tip `e6ebedc5`, "snapshot in-progress CS-3 integration
for handoff"). I missed it because that branch was not on the remote when I first searched.

The branch is **9 commits ahead and 115 behind master** and has diverged. It touches 358 files.

What it implements (cited at that tip):

| Owner description | Branch implementation |
|---|---|
| Avoidance = cheapest 9% | `CuratorRateIndex.DISCOVERY_BPS = 900`: a depth-weighted segment tree over 0.1% bands, 14-day observation window, `MIN_INDEXED_AUM = 5e18` |
| A hiked rate lives in a state distinct from the curator's rate | `CuratorRegistry.effectiveRate` = `phiRankRate` override if set, else the observed `ordinaryRate`. `recordPhiBreach` forces `declaredRate ≥ avoidance` (`_reconcileForcedDeclaration`) |
| Triggered by a failed redemption | `RedemptionEngine` calls `registry.recordPhiBreach(vault)` when `got < requestedNative`. `CuratorPhiFacet.trip` charges `requiredBondForAum` from the paired-asset bond escrow and starts `PHI_LOCK_S = 12 hours` |
| Undeployed-debt hike | There is no separate Cdp surcharge. A tripped vault's rank is lifted to `a`, which lifts the cheapest-9% average, and `Cdp._refreshAdaptiveRate` (destination = avoidance) passes it to undeployed debt |
| Reset | `_releaseExpired`: a non-sticky override clears at the first checkpoint (redemption, yield, rate or sticky toggle) **after** the 12-hour lock. That is **time-based, not liquidity-based** |

**F-1a. The hike is self-limiting.**
- `trip` sets the failed vault's rank to the **current** `a`, and only fires if the vault was
  **below** `a` (`if (avoidanceRate <= currentRate) return`).
- Each failure therefore lifts sub-average members of the cheapest 9% *up to the average*. The
  average ratchets toward the top of the 9% slice and then stops. It does **not** scale with
  unmet redemption demand.
- **Consequence:** the R7 thesis ("as the rates hike we should get more capital") only holds up
  to the 9%-slice ceiling. Beyond that, nothing in the rate path escalates, so the points (or
  something else) have to carry the rest. Confirm with the branch's own
  `tools/simulations/observed_rate_outcomes.py` before ruling.

**F-1b. Failures above `a` leave no signal.** A vault that pays above avoidance and fails to
serve is not tripped. The walk reaches it only after the cheap slice, i.e. exactly when
liquidity is worst. For lender illiquidity (R10/R11), count `got < requested` events on **all**
vaults, not just phi trips.

**F-1c. The reset is 12 hours + the next checkpoint**, so a chronic failer can cycle out.
Stacking F-3's global liquidity condition onto `_releaseExpired`'s release is a small change on
that branch.

**F-8. The branch's skin definition contradicts R11.** It changes PointsSystem's
`skinRatioWad` to **own vault shares only** and **excludes bonds**. The reason is in
`CuratorRegistry.slashOnLoss` NatSpec on that branch: "Permissionless bond is excluded from
curator skin until its economic owner can be attributed". Bonds there are posted through a
permissionless `CuratorBondEscrow`.

R11 rules the opposite: **bond only, shares excluded**. Both cannot ship. Choose:
- **(a)** Make bond posting curator-only, so the owner is attributable. Then R11 stands.
- **(b)** Keep the branch's rule (own shares).
- **(c)** Count bond only for the curator-posted portion. That needs per-depositor bond
  accounting in the escrow.

I lean **(a)** if outside bonding has no product reason.

**F-9. Merge order.** That branch rewrites Transmuter (+1,046 lines), Cdp, CuratorRegistry,
CuratorVault and PointsSystem, and sits 115 commits behind master. This plan's A1 deletion edits
the same Transmuter and LtvDisco regions, and PointsSystem v2 rewrites the file it touches. Land
or rebase `feat/curator-incentives-integration` **first**, then rebase this branch onto it.
Otherwise both sides take a large conflict in Transmuter `enterVault` / `exitVault`.

**F-2. Nobody is paid to discover a failure, so the signal will be late.**
- A failure only lands on chain when someone redeems into a failing vault. The UI is told *not*
  to send users there, so its own sim suppresses the signal.
- HP-8 sends slashes to the RevenueDistributor, **never to the caller**. A dedicated prober earns
  nothing and pays the gas of a partial walk.
- **Recommendation:** pay the caller a small, gas-bounded bounty out of each failure's slash.
  - Faking a FAIL is essentially impossible (board T6: "cheap to fake a pass; essentially
    impossible to fake a fail"), so the bounty can't be farmed on solvent vaults.
  - A redemption against a solvent vault is a par exchange that pays nothing.
  - This **overrides HP-8 for the bounty portion**, so it needs an explicit ruling.

**F-3. "Reset when liquidity returns" needs a global release, not a per-vault pass.**
- T10's exclusion is a static 14-day timer. Releasing a vault on its next *successful* serve
  re-imports the PASS signal, which a flash loan can satisfy (board T6 / lane 03).
- **Recommendation:** release on BOTH conditions:
  1. the 14-day timer has run, with no new failure;
  2. a global liquidity condition holds, e.g. the seniority claim queue is empty **and**
     Transmuter paired is back above a band.

  The release then cannot be bought with a flash-loaned pass.

**F-4. Ordering points vs. hike: firing both on failure makes points pure top-up.**
- Points were meant to *reduce* the hike. The only signal that comes *before* failures is
  Transmuter utilization, which R10 rejected as the trigger.
- **Recommendation:** split by cost.
  - **Points** fire on `util ≥ 90%`. They are cheap, hard-capped at 50K/epoch, and the worst
    case is paying a recallable book a bounded amount.
  - **The hike** fires on **failure**, the proof-gated, uncapped response.

  Points then lead and do reduce the hike. Use R10's objection to bound the points cost, not to
  delay them.

**F-5. Protocol-yield weighting is wash-proof but feeds back into the rate.**
- Agreed it is the better weight: a dollar paid to the protocol is a real cost, so wash yield is
  gone. C-3 and C-4 are closed (both curator types are now in protocol-revenue dollars).
- **Three costs:**
  1. **Points now subsidize the rate input.**
     - Under T2, `a` is the cheapest 9% of *payment* rates. Points per protocol dollar lift every
       vault's optimal `declaredApr`.
     - So the cheapest 9% pay more, `a` rises, and undeployed borrowers pay more.
     - Points reach the borrower rate indirectly, which breaks the design rule that points never
       touch rates. The size is `bucket·P/W` per protocol $. **Simulate it.**
  2. **User yield is not protected.** With gain fixed, the curator can fund higher protocol
     payments from the **user** cut instead of the curator fee. "Won't reduce user yield" holds
     only if depositors move on yield differences. Keep a user-yield floor or watch it in the
     sim.
  3. **Double count.** A vault's protocol payment becomes protocol revenue, part of which is paid
     to Disco stakers as *their* weight. The same dollar earns curator points twice. That may be
     intended (two different jobs), but the value-flow audit should state it.

**F-6. A bond ceiling on the burn does not fix the small-AUM case by itself.**
- `slashOnLoss` already slashes the bond **by the loss ratio `s`**, so on the realized-loss path,
  "bond % slashed" = `s` and the ceiling changes nothing.
- It only bites on the redemption-failure path. There `slash` is
  `min(failed, bond / SLASH_DIVISOR)`, at most 10% of the bond per incident (HP-8).
- **[WITHDRAWN by R12, 2026-10-03: no cap.]** ~~Recommendation:~~ burn `min(s, BURN_CAP_PER_INCIDENT)·U` on **both** paths, with the cap equal
  to the 10% slash cap so they move together. Severe events then cost several incidents (a ratchet),
  and a shrunk curator isn't wiped out by one bad epoch on a small base.

**F-7. Bond-only skin, and the 1% floor is not implied.**
- Bond-only is right in principle: own shares are pari passu, not first-loss.
- But the bond is **not first-loss to users either**. Slashed bond CDT goes to the
  RevenueDistributor, not back to the vault (`CuratorRegistry.slash`, `safeTransfer(revenueDistributor…)`).
  It deters; it does not make users whole.
- **The real first-loss is the G fee buffer** (`AlignedVaultBase` "fee-first-loss buffer",
  `_absorbLossFromBuffer`). If the goal is "safer for users", skin should be **bond + buffered
  fees**.
- **The floor is not implied by required bonds.** Vaults up to `BASE_CAP = 100_000e18` AUM need
  **zero** bond (HP-7/37c, `CuratorRegistry` header). Without the floor, bond-free small vaults
  earn liquid curator points. Keep the floor explicitly.

## 2. Architecture

```
                 ┌──────────────── PointsSystem v2 (no owner) ────────────────┐
Cdp ─onDebtAction──▶ Borrower bucket (50K)      vol-window flow, unchanged       │
Aligned vaults ─awardCuratorRevenue──▶ CuratorLiquid (100K)  weight r            │
                 │                    CuratorVested (200K)   weight r·w(tenure) ─┼─▶ CuratorVestingLedger
                 │  tenure registry (firstCurationEpoch, lastActiveEpoch)        │     (tranches, linear 4y,
                 └───────────────────────────────────────────────────────────────┘      slash mirror burn)
Transmuter (view only) ◀─reads util/TVL── LenderAcquisition (50K cap, own MINTER_ROLE)
Lenders ─deposit──▶ AcquisitionVault wrapper ─▶ Transmuter tranche (normal path)
```

Three contracts, each enforcing its own per-period mint cap:

1. **`PointsSystem` v2.** Same skeleton: epoch clock, pro-rata `claim`, the
   borrower window machine, sacrifice. The `Class` enum is replaced by a
   `Bucket` enum: `Borrower`, `CuratorLiquid`, `CuratorVested`.
2. **`CuratorVestingLedger`** (new, PORT-ONLY). Holds the tranches. Claiming
   the `CuratorVested` bucket for an epoch does not mint. It writes a tranche
   `(startTs, amount, released)` into the ledger. The ledger mints on release.
   Unvested points therefore never exist as tokens: they can't be deposited into
   Disco, and the slash mirror is a "cancel-mint" with no token movement. This
   satisfies "Unvested tranches aren't deposited into Disco" and "burned, never
   sold" by construction. A separate contract keeps PointsSystem clear of
   EIP-170.
3. **`LenderAcquisition`** (new, PORT-ONLY) plus a thin **`AcquisitionVault`**
   wrapper over Transmuter tranche deposits. Detail in §4.

The 400K cap is the sum of four per-contract constants (200K + 100K + 50K in
PointsSystem, 50K in LenderAcquisition). Add a cross-contract invariant test
that minted-per-period across all three ≤ 400K.

## 3. Curator points — workstream C

### C1. Budget constants (PointsSystem)
- Replace `EMISSIONS_PER_EPOCH` / `CLASS_BUDGET` with `BUDGET_CURATOR_VESTED = 200_000e18`,
  `BUDGET_CURATOR_LIQUID = 100_000e18` and `BUDGET_BORROWER = 50_000e18`, plus `BUDGET_LENDER_REVENUE = 25_000e18` (R9). The 50K acquisition bucket lives in LenderAcquisition.
  `EPOCH_DURATION_S` stays 30 days unless the owner says "period" means something else.
- `claim(epoch, bucket)` keeps `budget[bucket] * w / total` (`PointsSystem.sol` `claim`).
  The cap-by-formula argument carries over unchanged.
- The constants stay hard-coded, consistent with the "no owner, no tunables"
  ruling. No CAPITAL_LOSS_SURFACE row is needed.

### C2. Revenue-curated feed (one call, two ledgers)
- Rename or replace `awardCuratorFee(curator, dollarValue, skin, gain)` with
  `awardCuratorRevenue(curator, revenueCurated)`. In one call it accrues:
  - `userWeight[e][CuratorLiquid][curator] += r`
  - `userWeight[e][CuratorVested][curator] += r · w(curator) / 1e18`
- Callers: `AlignedVaultBase` settle path (`awardCuratorFee` call site) and
  `DiscoVault` (its own `awardCuratorFee` site). Both currently pass `curatorNet`,
  the fee. The design splits by **revenue curated**, so the caller passes the
  gross revenue the vault realized, not the curator's cut. **OWNER:** "revenue
  curated" across risk vs. venue curators (open decision 4). Until that ruling,
  the plan assumes the gross realized revenue of the curated vault in CDT-value
  units, which is the same unit the Lender/Borrower feeds already use.
- **OWNER — the fate of L1/L3/sacrifice on the curator path.** The design doc
  doesn't mention them. Proposal:
  - Drop L3. The slash mirror replaces it as the loss consequence.
  - Keep the L1 floor-to-earn as a 0/1 gate only, so a no-skin vault earns
    nothing. Drop the multiplier, because tenure is now the boost.
  - Drop sacrifice on the curator path. Points are now on revenue curated, not
    on the curator's own fee, so there is no fee for them to give up.

  Each choice deletes code (size win). Each needs a dated ruling.

### C3. Tenure registry (PointsSystem)
- Storage: `firstCurationEpoch[curator]` and `lastActiveEpoch[curator]`. Both
  are written in `awardCuratorRevenue`.
- `w(curator)`: `years = (e − firstCurationEpoch) / 12`. Weight interpolates
  linearly from 1.2e18 to 2.0e18 over years 0 to 3 and holds at 2.0e18 from year
  3 on. That reproduces the table (Y1 1.2, Y2 1.47, Y3 1.73, Y4+ 2.0). **OWNER:**
  step (as tabled) vs. continuous per-epoch ramp. The table reads as step.
- Reset: if `e − lastActiveEpoch > GAP_EPOCHS`, set `firstCurationEpoch = e`.
  **OWNER:** gap length (open decision 2). Placeholder `OWNER_TBD_TENURE_GAP_EPOCHS = 3`.
- Tenure is keyed by **curator address**, not vault. A curator running several
  vaults shares one tenure. A fresh address starts at 1.2, which is the
  intended penalty for churning.
- Weight is read at accrual time. The tranche's size is fixed when it is
  claimed, so a later tenure change never rewrites history.

### C4. Tranches (CuratorVestingLedger)
- `PointsSystem.claim(epoch, CuratorVested)` computes `amount` as today. Instead
  of `Tokenfactory.mint` it calls `ledger.addTranche(curator, amount)`. Only
  PointsSystem may call `addTranche`.
- Tranche: `{uint64 start; uint128 amount; uint128 released}`. Linear over
  `VEST_DURATION = 4 * 365 days`. Start time is the claim time, which gives
  per-tranche timers. **OWNER:** linear vs. cliff (open decision 1). The plan
  assumes linear.
- `release()` is permissionless for self. It walks the curator's tranches and
  mints the vested-minus-released amount. Bounded at about 48 live tranches
  (12/yr × 4). Fully released tranches are swap-popped.
- **Unclaimed vested epochs:** add a permissionless
  `claimFor(curator, epoch, CuratorVested)`. A tranche only becomes a tranche
  when claimed, so a third party (or the vault on settle) must be able to start
  the curator's timer. Otherwise a curator could delay the claim to shift the
  timer. This is harmless, but it should be explicit.
- Departure: nothing to do. A curator with no new revenue accrues no new
  tranches. Old tranches keep vesting. Tenure resets via C3.

### C5. Slash mirror
- Hook: the existing loss bridge. `AlignedVaultBase._handleRealizedLoss` →
  `reportCuratorLoss(curator, lossRatioWad)`, and `CuratorRegistry.slash` →
  `reportCuratorLoss`. DiscoVault's `settleLoss` already routes through
  `_handleRealizedLoss`, so a curator's Disco-side loss already reaches this
  hook.
- Change the signature to `reportCuratorLoss(curator, s, S)`:
  - `s` = fraction slashed (WAD), as the vaults pass today.
  - `S` = amount slashed, in **MBRN/points units**.
- Ledger: `U = Σ(amount − vested(t))` over live tranches. Burn
  `M = min(s·U/1e18, S)` pro-rata across live tranches by scaling each tranche's
  `amount` (and `released` basis). The remaining vesting schedule keeps its
  shape. Nothing is minted or sold.
- Delete L2's eager `userWeight` zeroing loop and the `ForfeitMarker` claim
  gate. The mirror replaces them. Also delete `OWNER_TBD_VESTING_EPOCHS`.
- **OWNER — unit mismatch.** `S` is denominated in the slashed asset:
  - DiscoVault slashes MBRN, so `S` is directly commensurable with `U`.
  - TrancheVault, VenueVault and CuratorRegistry bonds slash CDT/stable value.
    Converting needs an MBRN price (TwalOracle), and the design doc's "reason in
    share, not price" says to avoid that.

  Options:
  - (a) Apply the mirror only to MBRN-denominated slashes.
  - (b) Cap with `s·U` only for non-MBRN slashes.
  - (c) Convert via TWAP.

  Recommend (b). It drops the `S` cap and keeps the 2x bound in spirit only for
  MBRN, so record it as a KNOWN-BY-DESIGN entry.
- **OWNER — open decision 5** (unvested < mirror amount). Under `min(s·U, S)`,
  `M ≤ s·U ≤ U` always holds, so "burn to zero" can't trigger and no
  future-tranche draw is needed. That decision only becomes live if the owner
  wants a flat `S` burn. Recommend closing it as "moot under the formula."

## 4. Lender acquisition — workstream A

### A1. Delete the dead surface first (size win, prerequisite)
- `Transmuter`:
  - Remove `acquisition_contract` from `TConfig`.
  - Remove the `isAcquisitionPath` branch in `enterVault`.
  - Remove `acquisitionDepositTotalValue` and `acquisitionDepositTotal()`.
  - Remove the `NotAcquisition` / `sender == acquisition_contract` exit and
    transfer-ownership bypasses.
  - Keep `vaultInfoForAcquisition()` (renamed `utilizationInfo()`) as the
    trigger read.

  Transmuter is one of the EIP-170 trio, so these are free bytes.
- `LtvDisco`: remove `depositOnBehalf` and its sibling (gated on
  `acquisitionContract`, unreachable since removal).
- Delete `contracts/Acquisition.sol`, `contracts/invariants/AcquisitionInvariants.sol`,
  `test/Acquisition.t.sol` and `test/invariants/AcquisitionInvariants.t.sol`.
- Mark the SPEC_MAP `AQ.*` rows and the `TR.inv_exit_user_is_sender` /
  `TR.inv_transfer_ownership_auth` acquisition clauses `[deprecated]`. Never
  renumber them.
- `specs/quint/organs/acquisition.qnt` goes historical. A new spec replaces it (§6).
- Update the archaeology note in `DeployFullSystem.s.sol` to point at this memo.

### A2. Which pool, which demand — OWNER
"Lenders" in this protocol are Transmuter tranche depositors. Their capital is
the PSM inventory. The existing utilization measure is
`1 − pairedBalance / totalTrancheStaked` (`Transmuter.vaultInfoForAcquisition`).

**OWNER:** confirm that the acquisition pool is the Transmuter. The alternative
is per-venue vaults, which would mean one window per venue and a per-vault
trigger. The plan assumes the Transmuter, global or per paired asset.

### A3. Recycling — why "new supply" can't be paid a premium (2026-10-02 rework)

The owner wants recyclers removed (2026-10-02), not priced in. The old mechanism accepted them.
A recycler withdraws an existing Transmuter position and redeposits it, usually from a fresh
address, so the redeposit looks like new supply.

**Impossibility.** Without identity, a recycled deposit is observationally identical to a new
one: same token, same amount, a fresh address, and a time of the attacker's choosing. Any payout
rule that pays a deposit more for being *new* therefore pays the recycler the same premium. The
earlier caps don't change this:
- Capping total rewards by **net** new pool supply bounds the pot.
- Measuring against a lookback high-water mark does the same.

Neither changes who shares the pot. The recycler's deposit takes a pro-rata cut of the premium
that honest newcomers generated. Their payoff is `d · P / D_gross > 0` whenever any real new
capital arrived. So the recycler still profits, and honest newcomers are diluted.

The rational equilibrium of any new-only premium is that every incumbent recycles. That pays
roughly all supply anyway, plus gas, churn and a self-inflicted withdrawal wave during the very
crunch the window exists to fix.

There are only two levers that actually remove the incentive:
1. **Stop distinguishing new from old.** Converting old to new then gains exactly zero.
2. **Make conversion cost more than the premium.** Exiting must forfeit something only an
   existing position holds.

The model below uses (1) as the base and (2) as the tiebreak, so recycling is strictly negative.

### A3'. Model: scarcity yield on continuous supply

| Element | Mechanism | Row of the design's assurance table it satisfies |
|---|---|---|
| **Who earns** | **Every** enrolled Transmuter LP position, old and new alike, time-weighted by its CDT-value balance while a window is open. No new/old distinction exists, so there is nothing to recycle *into*. | Recycling deposits, self-dealing via sybils (splitting addresses is weight-neutral) |
| **Recycling tiebreak** | Accrual releases per position on a rolling 7-day delay: points accrued at `t` release at `t + 7d`. **Any** balance decrease forfeits that position's unreleased accrual pro-rata to the amount removed. A recycler forfeits up to 7 days on the old position and restarts the clock on the new one, so the payoff is ≤ 0. | Recycling (strictly negative), JIT deposits |
| **Synchronized exit** | Release is per position and rolling, with no epoch-end release. | Synchronized exit |
| **Trigger** | TWAP of Transmuter utilization `u = 1 − paired/TVL` (R6). It **opens at `u ≥ 90%`** (Rust's threshold, R9) and closes at `u < CLOSE` (OWNER; e.g. 85%) once `MIN_WINDOW` has elapsed. | Trigger manipulation, trigger flapping |
| **Rate** | MBRN **accrues** toward the 50K/epoch acquisition bucket while the window is open, at `k · (u_twap − 90%) · TVL`, until the bucket is full (`acquisitionCapped = true`). It is paid pro-rata to time-weighted enrolled supply, and there is no MBRN pool to be bought (R9). | Rate, inflation creep |
| **Manipulation bound** | Pushing utilization up by `Δu` costs borrow interest `r_b · Δu · TVL`. The pusher's gain is at most `k · Δu · TVL · P_pt`, where `P_pt` is the configured points→$ conversion (R5). This holds even when the pusher owns 100% of supply. Requiring **`k · P_pt < r_b,min`** makes faking demand unprofitable at every margin. Because emission is linear in excess utilization, there is no cheap cliff at the threshold. | Trigger manipulation, self-dealing |
| **Cap** | ≤ the lender acquisition cap per period (Q1); nothing accrues while the window is closed; nothing carries forward. | Inflation creep |
| **Rates** | Read-only on the Transmuter. Points never enter a rate. | Rate-system interference |
| **Retention metric** | At window close, record enrolled supply; at close + 30 days, a permissionless checkpoint records the fraction still there. | Paying for capital that won't stay |

What changes versus the design doc: acquisition points pay **supply present** during scarcity,
not **supply added**. That is the incentive shape of a utilization-kink rate, paid in points
outside the rate system. Newcomers still see the full scarcity yield the moment they deposit,
which is the acquisition signal. Incumbents are paid not to leave during the crunch, which
covers the same unmet demand from the other side. Per point, it costs about what the old
mechanism cost in its recycling equilibrium, but with no churn and no honest-newcomer dilution.

**OWNER:** confirm that "supply present during scarcity" replaces "supply added during the
window" as the acquisition target.

### A4. Custody: why the acquisition contract should be the entrypoint but not the custodian

Owner direction (2026-10-02): deposits go through the acquisition contract itself, with no
separate wrapper. Agreed for the **entry path**. Under A3' it must **not** take custody, for
three reasons:

1. **New-entrant exclusion bypass.** `seniorJoinedAtEpoch` is set only when it is 0
   (`Transmuter.sol` `_creditTranche`, `if (seniorJoinedAtEpoch[asset][effRec] == 0)`). A pooled
   custodian joins once. Every later depositor through it would then inherit the custodian's old
   join epoch and claim senior refill for haircuts that predate them
   (BAD_DEBT_WATERFALL §5.3 exclusion defeated).
2. **Per-user semantics collapse onto one address.** These features are all keyed by the
   Transmuter-level user, so with a custodian they would key on the contract:
   - lender revenue points (`awardLenderRevenue(user, …)`)
   - fee sacrifice
   - affiliates
   - exit intents

   R2/R3 keep all of them per user.
3. **Incumbents would have to exit to enroll.** That is a recycle, which forfeits under A3'.

**Design.** The acquisition contract is a **router + observer**:
- **Deposit:** `deposit(...)` pulls funds and calls `Transmuter.enterVault(recipient = user, …)`.
  The user owns the shares, so all per-user semantics are preserved.
- **Incumbents:** `enroll()` registers an existing position with no exit.
- **Tracking:** the Transmuter fires one best-effort `onLpBalanceChange(user)` hook (try/catch,
  as with the PointsSystem hooks) at **every** writer of a user's stake. By N14 that includes
  increases as well as decreases:
  - `enterVault` (`_creditTranche`)
  - `exitVault`
  - `drawForLiquidation`
  - `repayUserDebt`
  - `transferDepositOwnership` (both sides)
  - `requestTrancheUpdate` (both legs)
- **Size:** the hook's bytes must be measured against the Transmuter's −479 B from A1.

**Pre-existing hole to close first.** `transferDepositOwnership` moves shares but **not**
`userPrincipalBase`. Only `enterVault`, `exitVault`, `drawForLiquidation` and `repayUserDebt`
write it. Any per-user CDT-value base used for accrual must therefore come from share value, or
the transfer must move the base. Otherwise the sender keeps accruing on capital it gave away.

### A5. Cost bound — buckets + surcharge (R9)

With no conversion, faking demand is bounded in two ways:
- **Ceiling.** At most 50K MBRN per epoch, split pro-rata across **all** enrolled supply, so the
  faker's take is `share × 50K`. Honest incumbents dilute the faker, the inverse of the old
  model.
- **Escalating cost.** Holding utilization above 90% long enough to fill the bucket arms the A6
  surcharge on undeployed debt. The faker's own borrow is undeployed: it drained paired asset
  through the PSM, which is what raises utilization. Every extra second of faked scarcity
  therefore costs a rising rate, while the points side is already capped.

So there is no price constant to tune. Still open: `k`, `CLOSE`, `MIN_WINDOW`, the TWAP window.

### A6. Undeployed-debt surcharge — market-driven controller (R7 + R9)

**Gate.** The surcharge moves up only while `acquisitionCapped`, i.e. after points have done all
they can for the epoch (R9; Rust's `pool_maxed → bump` ordering). It decays whenever the gate is
off or utilization is back under target.

**Control law.** Reuse `CapController`'s PD shape (`_evaluateControlLaw`: a level term plus a
derivative term built from a fast and a baseline TWAP), so the speed follows the market:
```
e      = u_baseTWAP − u_target                       // level: how far past target
ė      = max(0, u_fastTWAP − u_baseTWAP)             // derivative: how fast it is moving
db/dt  = K_P·e + K_D·ė         if acquisitionCapped and e > 0
db/dt  = −K_DOWN·b             otherwise              // proportional decay
b      ∈ [0, B_MAX]; elapsed per update clamped (CapController MAX_TIME_ELAPSED pattern)
```
- A faster run-up in utilization (large `ė`) makes the rate climb faster.
- A slow drift climbs slowly.
- As the market calms, the rate decays at a speed proportional to its own size.

**Charging.**
- `bumpIndex = ∫ b dt` is integrated lazily, piecewise-linear in `b` between updates.
- The Cdp stores `bumpIndexAtLastAccrual` per position and charges
  `uncoveredDebt · Δindex` in `_accruePosition` STEP 1b, using CS-1's `min(coverage)` base.
  Deployed carry debt is untouched.
- Existing segments are hit. Segment rates are unchanged.
- The surcharge is interest, so it flows to lenders through the normal revenue path.

**Parameters (OWNER):**
- `u_target` (90%, or the bucket-fill point)
- `K_P`, `K_D`, `K_DOWN`
- both TWAP windows
- `B_MAX`. The deleted organ used 9% by default and 100% at ≥ 10M TVL and > 90% utilization.

**Cost:**
- Cdp is 57,070 B runtime, so the Cdp side must stay at one view read plus one stored index.
- `CAPITAL_LOSS_SURFACE` row for `B_MAX` and the gains (CAP + TL).
- Recorded as the HP-22 reversal for undeployed debt only.

## 5. Lender revenue points — RESOLVED by R1–R3 (2026-10-02)

*(The 2026-10-02 draft proposed dropping lender-revenue points. Superseded.)*

| Feeder | Outcome |
|---|---|
| LtvDisco depositor revenue (`awardLenderRevenue` from LtvDisco) | **Moves to the curator buckets** (R1). Same call site, new bucket. |
| Transmuter tranche appreciation (`awardLenderRevenue` from the Transmuter) | **Kept**, Lender bucket (R2). |
| Lender-class affiliate legs (Transmuter, LtvDisco) | **Kept** (R3). The LtvDisco affiliate leg rides in the class of the activity, so it becomes curator-class with R1. Confirm with Q2. |
| Borrower-class affiliate leg (Cdp) | Kept, Borrower bucket. Not touched by this plan. |
| Fee sacrifice | **Kept** (R2). Its `(1+r)` multiplier applies to whichever bucket the fee lands in. |

Acquisition points are an additional Lender-side stream on top of revenue
points. The budget split between the two is Q1.

## 6. Spec, verification and docs obligations

| Artifact | Action |
|---|---|
| `specs/quint/shared/points_system.qnt` | Amend: bucket budgets, tenure weight, tranche ledger, slash-mirror action. New invariants: `inv_bucket_claimed_le_budget`, `inv_tranche_released_le_vested`, `inv_mirror_le_min_sU_S`, `inv_tenure_weight_bounds` (1.2 ≤ w ≤ 2.0). |
| `specs/quint/organs/lender_acquisition.qnt` (new) | Window open/close hysteresis, baseline, eligible = min(wrapper, net-new), cap, per-deposit release/forfeit. |
| Lean | `w(t)` monotone and bounded. The pro-rata sum is ≤ budget (reuse the existing class-budget lemma if present). |
| `contracts/invariants/PointsSystemInvariants.sol` + new `LenderAcquisitionInvariants.sol` | Mirror the Quint invariants. Foundry handlers for both. |
| `specs/SPEC_MAP.md` | New `TRP.port.*` rows. Points v2 and LenderAcquisition are PORT-ONLY. Deprecate the `AQ.*` rows. |
| `specs/README.md` | `Amendment N` entry. |
| `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` | Entries: forfeited acquisition points never mint; slash mirror is MBRN-only, fired from the Disco slash (R4); unvested points are not tokens; direct Transmuter depositors earn no acquisition points. |
| `scripts/selector-conformance.json` | Classify the new interfaces (`awardCuratorRevenue`, `reportCuratorLoss` 3-arg, `addTranche`, Transmuter `utilizationInfo`). |
| `specs/verbose/03-auxiliary-economic.md` | Via **sync-verbose-specs**. |
| `docs/CURATOR-INCENTIVE-ALIGNMENT.md` | Mark L2/L3 (and the L1 multiplier, if dropped) superseded by this plan, with the date. |
| Deploy | `DeployFullSystem`: deploy the ledger and LenderAcquisition + wrapper; grant both MINTER_ROLE; wire PointsSystem→ledger; extend `_assertConformance`. |

Tests to add, with balance-delta asserts, not events:
- Tranche linear release at t = 0, 1y, 4y, 5y
- Tenure ramp at each year boundary, and reset after a gap
- Slash mirror against `min(s·U, S)` at both arms
- Cross-contract ≤ 400K/period fuzz
- Acquisition:
  - JIT deposit/withdraw inside 7d → 0 minted
  - Recycle-into-window → 0 eligible
  - Flapping util → no reopen before `MIN_WINDOW`
  - Self-dealing borrow-to-trigger: emission < interest paid at the ruled price bound
  - Staggered release

## 7. Sequencing

| # | Step | Blocks on |
|---|---|---|
| 0 | Owner rulings: §3 C2 (L1/L3/sacrifice fate), §5 (lender revenue, Disco stakers, sacrifice), §4 A2 (pool), §4 A5 (price bound), §3 C5 (slash units) | — |
| 1 | A1 deletions (Acquisition organ, Transmuter/LtvDisco acquisition branches) + `forge build --sizes` before/after | none, can start now |
| 2 | Quint amendments for points v2 + lender_acquisition, with invariants | 0 |
| 3 | PointsSystem v2: buckets, `awardCuratorRevenue`, tenure, `awardLenderRevenue` → no-op | 0, 2 |
| 4 | CuratorVestingLedger + slash mirror; rewire vault loss bridge callers | 3 |
| 5 | LenderAcquisition + AcquisitionVault (reusing TrancheVault share math) | 0, 1, 2 |
| 6 | Invariant harnesses, kill tests, mutation pass on the three contracts | 3–5 |
| 7 | Deploy script + conformance gate + docs/KNOWN-BY-DESIGN/SPEC_MAP | 3–5 |
| 8 | Follow-up size pass: delete orphaned Lender-class call sites and sacrifice plumbing per the §5 rulings | 0, 7 |

**The single most important open decision (post-R1–R6):** Q1, the lender budget split. It is the last number PointsSystem v2's bucket table needs. Q2 is next: it defines the vault-curator feeder.

## Open decisions from the source doc → where they land

| Source-doc decision | Plan location | Default assumed |
|---|---|---|
| Vesting shape | C4 | Linear 4y per tranche |
| Tenure measurement / gap | C3 | Continuous from first curation; reset after 3 idle epochs (placeholder) |
| Tenure ramp | C3 | Step per year as tabled |
| Revenue curated scale | C2 | Gross realized vault revenue, CDT-value units |
| Slash mirror when U small | C5 | Moot under `min(s·U, S)` |
| Acquisition trigger/hysteresis/TWAP | A3 | `OWNER_TBD_` constants, no values assumed |
| Acquisition delay | A3 | 7 days, per deposit |
| Borrower 50K sufficiency | C1 | 50K constant; borrower flow logic unchanged |
