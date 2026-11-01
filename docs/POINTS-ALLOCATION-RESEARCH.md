# Points Allocation — Is Each Class Worth What We Pay It?

**Date:** 2026-10-03 · **Repo:** membrane-solidity (`claude/clever-davinci-twexno`)
**Scope:** the owner's question (2026-10-03) is not "what multiplier does each class get" (that
is `docs/POINTS-VALUE-FLOW-SIM.md` S1). It is whether paying each class buys what we want:
- **Curators:** do points retain talent?
- **Lenders:** do points keep lenders *liquid*?
- **Borrowers:** should borrowers get ownership/retention points, as Hyperliquid's users did?

Companion to `docs/CURATOR-POINTS-ACQUISITION-PLAN.md`. A memo only; it settles nothing.

**Evidence caveat.** The web sources below are secondary (news, research blogs, aggregator
summaries). The network proxy blocked the primary PDFs (SNB/arXiv) and several news sites, so
those claims are only as good as the search abstracts. Treat the numbers as directional and
re-verify before quoting them externally.

---

## 0. Rulings and findings recorded this round

| # | Item | Status |
|---|---|---|
| R12 | **No burn cap.** A curator who loses 500K of a 1M book "does not deserve 90% of their rewards"; points are for *preserving* talent. | Applied: `PointsSystemV2.reportCuratorLoss` burns `lossRatio × U` uncapped. F-6's cap proposal is withdrawn. |
| F-10 | **The rate hike only exists if a failure lands on chain, and the redeemer controls whether it does.** | Verified in code below. **Not safe to assume** until fixed. |

### F-10 — evidence (`feat/curator-incentives-integration` @ `e6ebedc5`)

- Lender redemption is routed through `RedemptionEngine.routeRedemption(recipient, cdtAmount,
  minServedOut, maxVaults)`, which only the Transmuter may call.
- Inside `_walk`, an under-serving vault triggers `registry.recordPhiBreach(vault)` (`got <
  requestedNative`). That is the hike.
- After the walk: `if (pairedOutNative < minServedOut) revert SlippageExceeded(...)`. A revert
  **erases the phi trip with the rest of the transaction.**

So the hike happens only when **all three** hold:
1. a redeemer submits at all (the owner's concern: a UI that pre-simulates a shortfall may stop
   the user from submitting);
2. their `minServedOut` is at or below what was actually served, so the slippage check doesn't
   revert (a strict "all or nothing" setting erases every failure);
3. `maxVaults` reaches the failing vault.

Lenders redeem Transmuter shares for USDC and receive a partial fill when the walk can't serve
it all. A lender who needs liquidity takes the partial fill, which is why the signal works
(owner, R14: partial fills are a reality, not an assumption). The frontend default just has to
not block it.

**Options, all needing a ruling:**
- **(a) Permissionless probe.** `probe(vault)` asks a vault to serve a fixed small notional and
  records a breach if it under-serves. It is paid a gas bounty out of the phi charge (F-2). Its
  outcome is independent of any redeemer's slippage choice. This is the most robust option.
- **(b) Record outside the revert.** Persist the breach before the slippage check, e.g. in a
  separate call the engine makes first. This is not possible inside one atomic transaction, so
  it reduces to (a).
- **(c) Frontend policy only.** Default `minServedOut` to the simulated amount and always
  submit. This is cheapest, but a third-party UI or bot can opt out, so the signal is opt-in.

**Recommendation:** (a). Until it exists, the "hike → capital comes back" loop in S5 is a
hypothesis, not a mechanism.

---

## 1. Curators — does paying them retain talent?

### Evidence for the owner's thesis

- **Risk talent leaves when it is under-resourced, even from the biggest protocol.**
  - Gauntlet left Aave in Feb 2024 after four years, citing "inconsistent guidelines and
    unwritten objectives".
  - Chaos Labs, Aave's primary risk manager since 2022, announced its exit in 2026. It cited a
    "fundamental misalignment" and Aave "underinvesting in risk relative to its scale", after
    three years with "zero material bad debt".

  Two consecutive risk teams walked. That is direct support for spending to *retain* risk
  judgment.
- **Curation is concentrated and thin-margin.**
  - The top three Morpho curators (Steakhouse, Sentora, Gauntlet) hold ~76% of curated TVL; the
    top ten hold ~89%.
  - Revenue conversion is low: Gauntlet ~1.5% of fees, Steakhouse ~6.9%.
  - Morpho takes no revenue share and does not pay curators. Curators earn their own fee, plus
    protocol token incentives where a protocol chooses to pay them (Morpho, Euler and Silo all do
    some).

  A retention stream is a real differentiator in a market where the incumbents run on thin
  on-chain margins.

### Evidence against, or limits

- **Paying curators does not buy judgment.** In November 2025 Stream Finance (xUSD) lost $93M:
  - xUSD fell ~77%.
  - Elixir's deUSD fell ~98%.
  - Curators with Stream exposure included TelosC (~$124M), Elixir (~$68M) and MEV Capital
    (~$25M).
  - Morpho took ~$700K of bad debt from one MEV Capital vault.

  Curators who were paid well still curated badly. A retention stream rewards *whoever is
  curating*, and that only helps if the stream is lost when judgment fails.
- **TVL follows distribution, not quality.** Concentration at the top reflects distribution
  partnerships as much as risk skill. Weighting points by protocol revenue (R11) pays scale.

### What this means for the design

The thesis survives, but only as **retention paired with forfeit-on-failure**. Our design
already has the pairing:
- The 4-year vesting stack is what a curator walks away from.
- The uncapped burn (R12) is what a bad curator loses.
- Tenure is what a churner resets.

The Stream case is the test: under R12, a curator with xUSD exposure that realized a 50% loss
would burn 50% of their stack. **This is the strongest argument for R12 over any cap.**

Open: is the 300K/epoch level right? There is no external benchmark for "MBRN per retained
curator". Reframe the number as **the cost of losing a top curator vs. the stream we pay them.**
Measure it once there are real curators: what share of a top curator's total income do our
points represent? If it is small, the stream does not retain anyone.

---

## 2. Lenders — does pay keep them liquid?

### Evidence

- **Incentives inflate both sides of the book and leave when they end.** Account-level study of
  Aave/Compound liquidity mining (Park & Stinner, "Phantom Liquidity in Decentralized Lending"):
  - Mining attracts deposits *and* borrows.
  - Users deposit and re-borrow the same token to farm both sides: "phantom" liquidity, ~18% of
    deposits and ~32% of loans, with peaks above 65%.
  - Withdrawals follow the end of the program.

  Paying lenders without a liquidity condition buys circular, non-withdrawable capital.
- **Mercenary half-life.** Industry analyses report that the average liquidity miner stays
  ~15 days and that <10% of incentivized TVL remains after emissions end. These are secondary
  figures.
- **What actually trapped lenders: the April 2026 Kelp/rsETH incident on Aave.**
  - An exploiter posted ~$292M of unbacked rsETH as collateral and borrowed real assets.
  - Over $6B was withdrawn in ~24h.
  - ETH, USDT and USDC pools pinned at **100% utilization for days**, with billions of
    stablecoins unwithdrawable.
  - Stable borrow rates rose only ~3% → ~14%, because the rate curve's post-kink slope was too
    shallow to clear the market.
  - Circle's economist proposed raising slope 2 from ~10% to ~50% and lowering the optimal
    utilization from 92% to 85%, so the pool "clears through price instead of through the
    withdrawal queue".

  **Liquidity during a crunch came from the rate mechanism, or failed to come from it. Incentive
  pay played no part.**

### What this means for the design

The owner's thesis is confirmed: **lender pay matters only to the degree the mechanism keeps
lenders liquid.**
1. **The 25K lender-revenue bucket pays most when liquidity matters least.** It is pro-rata
   realized appreciation, earned in calm markets. R2 keeps it for fee sacrifice, which is a
   legitimate reason. But it should be **recorded as a sacrifice-market subsidy, not a liquidity
   incentive**, and not sized against liquidity goals.
2. **The 50K acquisition bucket is the liquidity spend**, and only if its trigger fires in a
   real crunch. Note what the Kelp incident says about our trigger: Aave's stablecoin pools sat
   at **100%**, so a 90% Transmuter-utilization gate would have fired. The open question (R10)
   is whether *recallable* deployed debt would have made it a false alarm.
3. **The rate mechanism is the load-bearing piece, and F-10 says ours can be switched off from
   the frontend.** The lesson from Aave is that a hike too slow or too low turns a lending pool
   into a withdrawal queue. Our hike is both **ceilinged** (S5: it stops at the 9%-slice spread)
   and **opt-in** (F-10). Fix those before tuning points.
4. **No double-sided farming here:** acquisition pays supply present during scarcity (A3'),
   never borrow, so the phantom-liquidity loop has nothing to farm on our side.

---

## 3. Borrowers — retention/ownership points, as Hyperliquid did?

### Evidence

- **Hyperliquid's airdrop retained the users who mattered, not most wallets.**
  - The Nov 2024 airdrop gave ~31% of supply to ~90K+ users, with no VC allocation.
  - By wallet count, ~72% of recipients are gone.
  - But wallets holding ~68.7% of the drop still hold.
  - About 11.8% of recipient wallets are active in the last 30 days, holding ~37% of HYPE.
  - The user base kept growing after the drop: ~291K → ~518K addresses in H1 2025, and ~1.17M
    users by March 2026.
- **The typical airdrop does not retain anyone.**
  - Delphi: 78–94% of recipient wallets across six major tokens sold most of their allocation
    within 90 days.
  - Uniswap: ~75% sold within 7 days, and ~7% of wallets still hold.
  - A blockchain loyalty-program study found participation fell ~93.5% between the snapshot
    announcement and the airdrop.
- **Why Hyperliquid differed, per the analyses:**
  1. A best-in-class product (users stay for the exchange, not the token).
  2. Fee-funded buybacks: the Assistance Fund has bought back over $1.16B of HYPE, so holding
     the token is holding a revenue stream.
  3. No VC unlock overhang.

  Ownership retained users **because** the token was a claim on a growing revenue stream from a
  product they already preferred.

### What this means for the design

The owner's proposal is to treat borrowers like lenders (ownership points) and assert that
lender share is enough for liquidity.
1. **Ownership retains only on top of a competitive product and a revenue-linked token.** Without
   the second, the Delphi base rate applies: borrowers dump within 90 days. **What links MBRN to
   protocol revenue (buyback, burn, fee share)?** This repo does not answer that, and it decides
   whether borrower points can retain anyone.
2. **The current borrower weight is not a retention weight.** It pays *debt retired across
   volatility windows*: deleveraging into volatility, a risk-reduction behaviour. Switching to
   ownership points means a different weight:
   - **Interest actually paid** is wash-resistant, because it is a real cost.
   - Debt outstanding × time is not: it is farmable by depositing and re-borrowing, the phantom
     loop above.
3. **Vesting for borrowers is the Hyperliquid lesson inverted.** Hyperliquid's drop was liquid.
   It retained through value accrual, not locks. Recommend **liquid** borrower points weighted
   by interest paid, if the revenue link exists. If it doesn't, keep the bucket small; its job is
   then marketing, not retention.
4. **"Lender share is enough to guarantee liquidity" is not something points can assert.**
   Per §2, liquidity is guaranteed by the rate path plus redemption, and F-10 shows that path is
   currently UI-dependent. Make that assertion only after F-10 is fixed and the simulation shows
   the hike clearing a Kelp-sized withdrawal.

---

## 4. Decisions this feeds

| # | Question | Evidence says |
|---|---|---|
| D-1 | Fix F-10 (probe + bounty) before relying on the hike | Required. The hike is otherwise opt-in |
| D-2 | Keep 300K curator retention | Defensible *with* R12 + vesting; measure points as a share of top-curator income once live |
| D-3 | 25K lender revenue | Keep for sacrifice (R2), but label it a sacrifice subsidy, not liquidity |
| D-4 | 50K acquisition | The only lender liquidity spend; validate the trigger against a Kelp-shaped event in sim |
| D-5 | Borrower points | Liquid, weighted by interest paid. Only meaningful if MBRN has a revenue link |
| D-6 | MBRN revenue link (buyback/burn) | Prerequisite for any ownership-retention thesis (borrowers *and* lenders) |

## 5. Round 2 — owner rulings and the rate-ceiling answer (2026-10-03)

### R13 rulings

| # | Ruling | Applied |
|---|---|---|
| R13a | **No probe bounty.** Tripping and rate hikes carry no fee to pay it from. F-10 option (a) is rejected. | Recorded |
| R13b | **Working assumption: at 100% utilization, lenders will partially withdraw, and that trips the failing vaults.** So trips reveal recallability without a probe. | Recorded. Stress-tested below |
| R13c | **The rate hike must be separate from redemption tripping**, but must still account for recallability. | Design below |
| R13d | **Curator 300K stands.** Curators earn ~3–5% fees, so a points boost worth ~1% of AUM is a ~20% income lift. What matters is the share of protocol inflation, and that share only matters if it improves the product (retention) or makes the protocol money (liquidity). | Recorded |
| R13e | **MBRN's revenue link is the Disco.** MBRN is the required Disco deposit asset, and the Disco receives ~16% of protocol revenue (**superseded 2026-11-01: 20%**, matching the coded `disco_ratio 20e16`). The rest goes to lenders, with no buybacks. Expected flow: lenders sell earned MBRN, and Disco curators/managers buy it to raise their managed capacity. | Recorded |
| R13f | **Borrower bucket 50K → 5K.** Borrower points help the product only by de-risking (deleveraging into volatility to avoid liquidation), so the bucket stays on the debt-retired weight and shrinks. | `PointsSystemV2.BUDGET_BORROWER = 5_000e18`; sim updated. Steady state is now 330K/epoch (curators 300K = 91%), plus up to 50K acquisition |

### "Can a vault only be tripped once? Doesn't that cap the rate?" — yes, it is capped

Code on `feat/curator-incentives-integration` @ `e6ebedc5`:

1. **Not literally once.** `CuratorPhiFacet.trip`:
   - During the 12-hour lock, a re-trip only ratchets the rank if the avoidance band is strictly
     higher, with no new charge.
   - After the lock, a new incident opens whenever `avoidanceRate > ordinaryRate`.
   - So a vault can be tripped many times.
2. **But every trip sets the vault's rank to the *current* `a`, never above it.**
   `phiRankRate[vault] = avoidanceRate`, and the registry feeds that phi rank into the rate index
   (`_syncRateIndex(..., phiRankRate[vault])`).
3. **`a` is the depth-weighted average of the cheapest 9%, so lifting members to `a` only moves
   `a` toward the marginal rate at 9% depth.** That is the S5 result: 1.19% → 2.41% and stop.
   Past that point `a` rises only if vaults **themselves** pay more, and two clocks gate that:
   - declared-rate **increases need a 7-day notice** (`DECLARED_RATE_NOTICE_S`);
   - observed rates use a **14-day window** (`CuratorRateIndex.OBSERVATION_WINDOW`).
4. **On top of that,** the borrower side smooths again (`Cdp._refreshAdaptiveRate`
   exponential smoothing).

**Verdict: the owner is right.** Undeployed-debt rates are **ceilinged** by the 9%-depth quantile
of current vault rates, and **slow** (7-day + 14-day + smoothing). Aave's Kelp crunch ran for
days with rates stuck at a too-low ceiling (~14%). Our design reproduces that failure mode: the
mechanism that should clear the market can't move far or fast enough.

### Design: a separate surcharge that reads trips as evidence

R13c resolves into one rule: **trips are the input, not the output.**

```
signal    illiquid = (Transmuter util_TWAP ≥ U_GATE)  AND  (a serve shortfall in the last W)
          // util alone over-reads recallable deployment (R10); a shortfall means the recall
          // was tried and failed.
          // A shortfall cannot be faked (board T6); its absence while util is high means no
          // one is trying to exit. Both directions are correct readings.
surcharge s(t):  ds/dt = K_P·(util − U_GATE) + K_D·max(0, Δutil_fast)   while illiquid
                 ds/dt = −K_DOWN·s                                       when liquidity returns
                 (liquidity returns = no shortfall for W AND util < U_RELEASE)
charge    undeployed debt pays  avoidance + s      // deployed carry debt untouched (CS-1)
cap       s ≤ S_MAX, set HIGH (Kelp lesson: a low ceiling is what stranded Aave lenders)
```

- **Separate from tripping (R13c).** The phi trip keeps doing what it does: re-ranking and
  charging the failing vault. The surcharge is its own state in the rate path, and never edits
  vault ranks.
- **Accounts for recallability (R10).** It needs a real shortfall, not just high utilization,
  so a fully recallable book never fires it.
- **No bounty (R13a).** It runs on the trips that R13b says lenders produce anyway.
- **Not ceilinged by the 9% quantile.** It grows with the time spent and the severity of the
  crunch, up to `S_MAX`.

**Two things must hold for this to work:**
1. **Count every shortfall, not only phi trips.** `recordPhiBreach` early-returns for vaults
   **above** avoidance (F-1b), and those are exactly the ones a deep walk reaches in a crunch.
   The engine already sees `got < requestedNative` for every vault. Emit or record a shortfall
   timestamp regardless of phi eligibility, so the signal has a single writer.
2. **Partial fills carry the signal (R14: a reality, not an assumption).** `routeRedemption`
   reverts the whole transaction, trip included, only when `served < minServedOut`. A lender who
   takes the partial fill records the shortfall. UI default: **accept partial fills** (ruled yes,
   R14). Nuance: 100% utilization can also be reached on the borrow side (PSM swaps draining the
   paired asset, as in Kelp), so 100% does not by itself prove a partial was taken. But the first
   lender who tries to exit at 100% gets a partial fill or nothing.

**Interaction with points (A3'):** acquisition points fire on util ≥ 90% (the cheap, capped,
early response). The surcharge fires on util + shortfall (the uncapped, evidence-gated
response). Points lead, and the surcharge follows only if recall actually fails. That is the
ordering F-4 asked for.

### Critique of R13d/R13e (owner asked for QA)

- **R13d is consistent with the evidence**, and "share of inflation" is the right frame. With
  R13f, curators take **91% of steady-state inflation** (300K of 330K). That is a deliberate
  bet that curator retention and the Disco *are* the product.
- **R13e makes lenders structural MBRN sellers and Disco curators structural buyers.** That is
  a coherent flywheel, but it has one exposure. All MBRN inflation (330–380K/epoch) dilutes the
  Disco's ~16% revenue share per MBRN. So **Disco revenue must grow faster than MBRN supply**,
  or the per-MBRN Disco yield falls and the buyer side weakens. The value-flow sim should add a
  per-MBRN Disco yield line under inflation. Not done yet; flagged.

## 6. Round 3 — R14 (2026-10-03)

| # | Ruling | Effect |
|---|---|---|
| R14a | **Acquisition points fire only after recalls fail.** No shortfall means liquidity still exists, so paying for it is unnecessary. | Acquisition and the surcharge share **one** gate: `util ≥ U_GATE AND a serve shortfall in the last W`. Supersedes A3'/F-4 "points on utilization alone" |
| R14b | **Partial fills are a reality**, not an assumption. Lenders redeem Transmuter shares for USDC and take partial fills. | §1 F-10 and §5 reworded |
| R14c | **Yes** to the separate util+shortfall surcharge, to "accept partial" as the UI default, and to modelling supply from zero. | Surcharge build sits on `feat/curator-incentives-integration` (shortfall record in `RedemptionEngine._walk`, surcharge read in the Cdp rate path). Not touched here, per the instruction to leave that branch alone. Supply model: S8 |

**QA of R14a (owner asked for critique, not agreement).** Accepted, with the trade-off stated:
- With one shared gate, points **lose all lead time**. They fire at the same moment as the
  surcharge, so their only job is to *amplify* the scarcity yield: the lender sees points + a
  rising rate together.
- The original design reason for points ("reduce how much hike is needed") now holds only
  *during* the crunch, not before it.
- Upside: no points are paid against a recallable book, and the acquisition contract gets
  simpler because it reads the same signal.
- Net: correct for the money spent. The cost is that the first lenders in a crunch see only the
  rate, until the first shortfall.

**S8 — supply from zero (`docs/POINTS-VALUE-FLOW-SIM.md`).**
- Epoch 1 mints at most **180K circulating**: 130K liquid + up to 50K acquisition. The 200K
  vested accrual is locked and unlocks at 1/48 per epoch per tranche.
- Steady-state accrual is 330K, or 380K with full acquisition. The "25 + 75 + 300 = 400K" figure
  counted pre-R13 buckets.
- Using the S1 revenue ramp and a 50% Disco stake, the Disco earns **~$1.6–2.6 per staked MBRN
  per year** while revenue is growing (months 1–36).
- **It falls ~35% (to ~$1.09) by month 48**, once revenue plateaus at the mature scenario,
  because supply keeps growing ~34%/yr.

**Finding:** fixed buckets plus linear issuance mean the Disco-yield flywheel (R13e) weakens as
soon as revenue growth slows. Options:
- (a) an emission decay schedule (e.g. buckets step down per year);
- (b) gate bucket sizes on revenue growth;
- (c) accept it, on the view that a mature protocol needs less acquisition.

Not decided; flagged for the owner.

## 7. Round 4 — R15 (2026-10-03)

### R15a — points accrue before the surcharge (built)

Owner: points must lead rates, so that people who value points can enter before people who
value rates. They are different users, weighted differently.

**Built on `feat/curator-incentives-integration`:** `contracts/LiquidityStressController.sol`.
- **One gate shared with acquisition.** `stressed()` = Transmuter util ≥ 90% **and** a
  redemption shortfall in the last 3 days.
- **Points-first lead.** For `OWNER_TBD_POINTS_LEAD_S` (2 days) after the gate opens, the
  surcharge is frozen while acquisition points accrue. After the lead, the surcharge grows at
  `K_P × (util − 90%)` per day, up to `S_MAX`.
- **Hold, then decay.** The surcharge holds until **released** (no shortfall for 3 days **and**
  util < 85%), then decays proportionally. Decay is measured from the moment the last shortfall
  aged out, not from the last checkpoint. That was a bug the tests caught; fixed.
- **Superseded by R16a** (lag): ~~**Charging needs no CDP change.** The controller *is* the CDP's `IAvoidanceRateSource`:
  `avoidanceRate() = registry.avoidanceRate() + surcharge`. The CDP already applies that
  destination only to undeployed debt (CS-1). Caveat: the CDP's own smoothing
  (`adjustmentSpeed`) and `maxAdaptiveRate` clamp still sit on top, so the delivered rate lags
  the controller. Tune them together.~~
- **`RedemptionEngine.lastShortfallAt`** is written on every under-serve, phi-eligible or not
  (closes F-1b).
- **Tests:** 6 tests, including a two-sided fuzz ("no rise without a shortfall, at any util";
  "never above S_MAX"). Negative controls: 5/5 mutants killed:
  - gate without the shortfall half
  - no lead
  - decay from the last checkpoint
  - no cap
  - decay without the release check (this one survived the first pass; a test was added)
- **Not built yet:** the acquisition-points contract that reads `stressed()` / `gateOpenedAt`.
  It still waits on its own build; the gate it needs now exists.

### R15b — the PSM-drain point, corrected against code

- `Transmuter.transmute` restricts CDT→paired to the CDP or the contract itself
  (`TR.inv_cdt_paired_swap_restriction`). A user cannot swap CDT→USDC directly.
- The borrow-side drain is **peg-debt borrowing**: `Cdp.increaseDebt(..., pegDebt=true)` mints
  CDT and swaps it to USDC through the Transmuter.
- That debt is undeployed unless covered, so it pays avoidance + surcharge. The owner is right
  that the drain is priced.
- And as the owner says, the model never needed 100% utilization to prove a partial fill. The
  gate requires an actual shortfall.

### R15c — "spend capped by revenue" (sim S9)

The owner's rule: total emission scales with revenue; the class split does not. S9 tests it:

| Rule | Behaviour |
|---|---|
| Fixed buckets | Per-MBRN Disco yield decays ~1/t once revenue stops growing |
| ∝ revenue **level** | **Worse.** Issuance scales with revenue, so supply reaches 42.6M by month 72 vs 23.8M for fixed buckets. Tying spend to revenue level scales dilution, it doesn't cap it |
| ∝ revenue **growth** | Least bad, but the 200K retention floor alone still dilutes after growth stops |

Algebra: with `E = c·R`, the per-MBRN Disco yield settles at `0.20·g/(staked·c)` (20% Disco share, ruled 2026-11-01). It is
**proportional to the revenue growth rate g**. Holding it at maturity needs issuance → 0 (a
decaying tail) or a revenue-funded sink. R13e rules out buybacks today.

**Recommendation for the owner:**
- Total = `c·max(0, ΔR)` (pays for growth), plus a curator-retention floor that itself decays
  on a schedule.
- Or keep fixed buckets with a published decay tail.

Either way, "revenue-capped" has to mean *growth*, not *level*.

### R15d — flywheel check: does each party get pulled by the other two?

| Edge | Mechanism in this protocol | Holds? |
|---|---|---|
| Curators → borrowers | Vaults let borrowers deploy CDT at zero rate (CS-1 carry). Curator competition sets the avoidance rate | ✓ strong |
| Lenders → borrowers | Transmuter liquidity: peg-debt borrowing and CDT exits | ✓ |
| Borrowers → lenders | ~84% of revenue (borrower interest + vault payments) goes to lenders | ✓ |
| Curators → lenders | Vault protocol payments are lender yield; the redemption lane is lender liquidity | ✓ |
| Borrowers → curators | Deployed borrower CDT **is** curator AUM | ✓ |
| Lenders → curators | Lender capital is Transmuter inventory, not vault AUM. Lenders are redemption *counterparties* to vaults, not their supply | ✗ weak |

**Result:**
- **Borrowers** are pulled by curators + lenders (two parties) ✓.
- **Lenders** are pulled by borrowers + curators ✓.
- **Curators** are pulled by **borrowers only**. The lender edge is missing.

Curator points (300K, 91% of steady-state) are what **substitute for the missing edge**. That
is the structural justification for the owner's curator-heavy split, and it supports
"attract borrowers and curators; lenders follow".

**Bootstrap order:** points pull curators → curators give borrowers zero-rate carry →
borrower revenue pulls lenders.

**Where it can break (flag):** F-5. Curator weight per protocol $ lifts declared rates, which
lifts the avoidance rate, which raises what **undeployed** borrowers pay. That weakens the
curators → borrowers edge for undeployed borrowers. Deployed borrowers pay only
`max(0, a − o_v)`, so they gain. Watch the undeployed share in the sim before launch.

## 8. Round 5 — R16 (2026-10-03)

### R16a — the surcharge must not lag (built; R15a's charging path replaced)

The owner is right, and the code shows the lag was worse than "smoothing":

- `Cdp._accrueSegments` charges each segment at **its borrow-time `seg.rate`**. A
  destination change (the R15a path: controller as `IAvoidanceRateSource`) reaches only
  **new** segments, and only after `adjustmentSpeed` smoothing and the `maxAdaptiveRate`
  clamp. Existing undeployed debt never paid it. The surcharge missed exactly the debt it
  was aimed at.

**Built on `feat/curator-incentives-integration`:**

- `LiquidityStressController` no longer feeds a rate. It keeps an **exact cumulative index
  `∫ s dt`** (piecewise: flat → linear ramp → cap kink → hold → linear decay, each piece
  integrated in closed form), via `checkpoint()` / `cumulativeNow()`.
- `Cdp._accruePosition` charges `uncoveredPrincipal × Δindex / (1e18 × YEAR)` on **every**
  accrual, on top of segment interest. Existing debt pays from the second stress exists.
- The charge applies **after** SystemDiscounts. It is a liquidity penalty, not interest a
  promo should shrink.
- **Covered (deployed) principal never pays it.** It uses the same `min(now, last)` coverage
  as CS-1, so a mid-window deposit can't dodge it.
- **No back-charge.** The snapshot is stored `+1` (0 = never seen); the no-debt early return
  moves it, so new debt starts at the current index.
- **A broken controller cannot block accrual.** It charges nothing and keeps the snapshot,
  so the missed window is charged on the next good read.
- Wired: `DeployFullSystem` deploys the controller after the redemption engine, calls
  `cdp.setStressController` (SET-ONCE), and adds a conformance `require`.
- **Tests:**
  - Controller: 14 tests, including "a single gap across the cap equals dense touches".
    8/8 mutants killed.
  - Cdp integration: `test/CdpStressSurcharge.t.sol` covers existing debt charged, covered =
    0, partial = uncovered only, no back-charge, a reverting index catches up, and SET-ONCE.
- The tests also caught a real bug. A checkpoint in the **same block** as the last update
  returned before stamping the gate's open time, which pushed the lead back. Fixed.

**QA, for the owner to weigh:**

1. **It now charges debt taken before the stress.** That is the intent: undeployed debt is
   what holds Transmuter USDC. The borrower's exits are to deploy (coverage) or repay.
   - The cost to price: at the `S_MAX` placeholder (100% APR), one week costs ≈1.9% of
     principal.
   - It books into `pending_interest`, so it **erodes health**. A long stretch at the cap
     can push marginal undeployed positions into liquidation.
   - Recommend an `S_MAX` that, over the longest plausible stretch, stays inside the
     liquidation buffer. Sim it in S10.
2. **Where the money goes.** It routes through `recordAccruedInterest`, so it is revenue,
   and ~84% reaches lenders. The stuck party is the one paid. Good.

### R16b — points lead until the bucket is full, max 2 days (built)

- The lead ends at `min(gateOpenedAt + 2d, acquisition.capReachedAt())`, read through the
  new optional seam `IAcquisitionCapView`. The seam is SET-ONCE on the controller and wrapped
  in try/catch; while it is unwired, the 2-day maximum applies.
- A cap time earlier than the current gate opening is ignored as stale.
- **Requirement on the acquisition contract (not built yet):** its bucket must be **per
  stress stretch**, with `capReachedAt` reset when a new stretch opens (it can read
  `gateOpenedAt`).
  - If the bucket is per 30-day epoch, a second stretch in the same epoch would start with
    the bucket already full.
  - The lead would then default to 2 days during which **no points can accrue**, which is a
    dead window.
  - Alternative: treat "already full at open" as lead = 0. Say which you prefer. I recommend
    per-stretch budgets, since they also let the bucket size scale with how long liquidity is
    stuck.

### R16c — "what triggers the gate if util is the condition that arrives second?"

The gate is a **state read**, not an event. `stressed()` = util ≥ 90% **and** a shortfall
within 3 days.

- The redemption failure leaves a **3-day stamp** (`lastShortfallAt`). If util crosses 90%
  any time inside that window, the next `checkpoint()` that sees both opens the gate.
- **Who checkpoints:**
  - Every Cdp accrual: every borrow, repay, withdraw, liquidation, or `accrue` poke.
  - Plus `checkpoint()` itself, which is permissionless (keepers, UI).
- **Open time = first observation.** It is never back-dated, so late detection only delays
  the surcharge. It can never cut the points lead short.
- **Residual gap:** in a quiet market with no Cdp touches, detection waits for a keeper.
  - Cheap fix: also call `checkpoint()` from the Transmuter's withdraw/deposit path (util
    changes there) and from `RedemptionEngine` on shortfall. That makes both halves
    self-reporting.
  - Not done here, because it touches two more contracts on someone else's branch. It is
    one line each; say the word.
- Acquisition points must read the **same** `gateOpenedAt`, so points and surcharge share
  one clock.

### R16d — points as marketing spend

Agreed, and this resolves R15c's open question:

- "Spend while marginal revenue > marginal cost" is the growth-linked rule (`c·max(0, ΔR)`)
  with `c` set by measured return instead of fixed. It is not the level-linked rule that S9
  showed scales dilution.
- Cycling issuance with vesting is coherent. Tranches mint on release, so a low-issuance
  epoch doesn't break anyone's schedule, and new tranches are earned only when curators earn
  revenue.

**QA:**

1. **Measuring "profitable" needs attribution.** Revenue per MBRN emitted per class, over
   trailing epochs, is the workable proxy. It is noisy, so use a multi-epoch average to avoid
   whipsawing the budget.
2. **The cost side is in MBRN at market price.** In a downturn, the price falls and the same
   dollar budget mints more MBRN, so dilution rises exactly when revenue is down. Cap the
   budget in **MBRN**, not dollars, and let the dollar cost float down.
3. **Vesting releases are procyclical sell pressure.** Earlier tranches keep releasing into a
   downcycle while new issuance pauses. That is acceptable, but it is the case to sim (S10),
   not assume.

### R16e — buybacks: where MBRN demand should come from instead

I agree there should be no protocol buyback: revenue already has owners (~16% Disco, rest
lenders). The lever is requiring MBRN for **access to better terms**:

| Party | Requirement | Net buy pressure? |
|---|---|---|
| Disco depositors | Already: MBRN is the deposit asset for a pro-rata revenue share | Yes. This is the anchor |
| Lenders (revenue + acquisition points) | **Boost**, Curve-style: points weight = `min(0.4·x + 0.6·X·m/M, x)`, where `m/M` is the share of MBRN staked | Partly. See below |
| Curators | MBRN stake for points **boost** / listing priority. **Not** as first-loss bond: MBRN falls when the protocol fails, so it is wrong-way collateral. Keep bonds in CDT (R11 C-6) | Partly |
| ~~Borrowers~~ | ~~Rate discount by MBRN staked~~ — **withdrawn in R17-4** (threshold flip; already removed in Phase O Stream 7) | — |

**Your caveat, made concrete.** A boost mostly **recycles** emissions: recipients stake the
MBRN they were paid. Net buying happens only where the MBRN a boost requires exceeds what
that party has received. That is:
- **new entrants**,
- **large capital** (boost demand scales with position size, while points are a fixed
  bucket),
- **borrowers** (who get almost no points, 5K).

So the honest ranking of demand sinks is:
1. Disco pro-rata revenue (already there),
2. borrower rate discounts (new),
3. boosts (mostly recycling).

### R16f — flywheel: lenders do pull curators; F-5 closed

- **Accepted.** Transmuter liquidity is the redemption counterparty capacity a vault book can
  safely scale into. More lender USDC means more AUM curators can carry without trips. The
  R15d "Lenders → curators ✗" row becomes ✓, and every party now has two pullers.
- **Consequence:** the curator 300K is no longer "substituting for a missing edge". Its
  justification is **retention** alone (R8/R12), which is exactly what R16d's ROI test should
  measure.
- **F-5 closed.** A higher avoidance rate is rate discovery, bounded by USDC yield elsewhere:
  - Curators can't pay more than their vault capital earns.
  - Undeployed borrowers can always deploy instead of paying it.
  - The undeployed rate therefore converges to the opportunity cost of USDC, which is the
    right price for holding lender liquidity hostage.

## 9. Round 6 — R17 (2026-10-04)

### R17-wire — Transmuter and redemption-path checkpoints (built)

- **Nine Transmuter liquidity entrypoints now checkpoint the gate:** `enterVault`,
  `exitVault`, `transmute`, `drawForVault`, `drawCarryForVault`, `retireForVault`,
  `convertRecallForVault`, `redeemTrancheShares` and `drawForLiquidation`.
- **The checkpoint runs before and after.**
  - *Before* closes the elapsed interval under the old utilization. Without it, the next
    checkpoint would apply the new reading backwards over the whole interval.
  - *After* sees the new utilization and shortfall stamp, so the gate opens in the same
    transaction whichever condition arrives second. A test shows this: shortfall stamped
    first, then a deposit pushes utilization to 100%, and the gate opens inside that deposit.
- **Redemption path.** `RedemptionEngine.routeRedemption` has exactly one caller,
  `Transmuter.redeemTrancheShares` (`msg.sender == transmuter`). That function's after-call
  checkpoint already sees the stamp `_walk` just wrote, in the same transaction.
  - A second call inside the engine would add nothing.
  - It would also need a new ownerless setter (the engine has no owner) to break the
    controller ↔ engine constructor cycle. So the hook lives at the redemption path's only
    entrypoint.
- **Best-effort.** It uses `try/catch`, so a reverting controller never bricks a lender or
  vault flow (tested).
- **Hardening found while testing.** `try/catch` cannot catch a call to a **codeless**
  address, and both slots are SET-ONCE. An EOA set by mistake would have bricked every
  Transmuter flow and every Cdp accrual permanently. Both setters now revert with
  `StressControllerNotContract`.
- **Size.** The Transmuter is in the known-red EIP-170 trio, and this grows it slightly: one
  modifier, two internal jumps per entrypoint. Recorded rather than hidden.

### R17-1 — surcharge cap at 100%

Agreed. A cap below what clears the market leaves lenders stuck. One check that makes 100%
safer than it looks:

- Surcharge-driven liquidations are filled by **CDT** drawn from LQ-electing tranche
  positions (`drawForLiquidation` debits the lender's own tranche CDT). They are not filled
  from paired USDC.
- So they **lower** `total_staked` without touching free USDC, and they hand electing
  lenders collateral, which is a second exit for stuck lenders.

The surcharge therefore cannot feed the USDC shortage it is pricing. The lever to tune is the
growth speed `K_P` (how fast it climbs), not the ceiling.

### R17-2 — per-stretch buckets, and the inflation variability worry

The concern is right: event-driven emission, paid to lenders who sell (they have no sink),
during stress, when MBRN is weakest. Three changes bound it without giving up "points first":

1. **Fixed envelope, variable timing.**
   - Per-stretch buckets draw from a rolling **50K / 30-day envelope**, and each stretch's
     bucket is `min(per-stretch size, remaining envelope)`.
   - Total inflation stays exactly what the value-flow table says; only *when* it lands
     varies.
   - Bucket size is also the dial between points-first and rates-first: a smaller bucket
     fills sooner, so the surcharge starts sooner (R16b).
2. **Pay acquisition points as vested MBRN.** Reuse `CuratorVestingLedger`, which mints on
   release, so unvested points are not supply.
   - Release starts **after the stretch is released**, over e.g. 30–60 days.
   - The unvested part is forfeited if the lender exits during the stretch. Their job was to
     stay liquid until it resolved.
   - This moves the selling out of the stress window and into recovery, and pays only the
     liquidity that stayed.
3. **A sink that fires in the same window** (R17-4, lender exit priority). Emission and burn
   then peak together.

Not built: this is the spec for the acquisition contract.

### R17-4 — time discounts, and sinks that don't create a threshold

**What exists today.**
- `SystemDiscounts` is a single **global timed promo window** (start, end, discount), the
  same for everyone.
- The MBRN-stake discount curve was **already removed** (Phase O Stream 7, comment at
  `contracts/SystemDiscounts.sol` top), for essentially your reason.
- So my R16e "borrower discount by MBRN staked" row is withdrawn.

**Agreed on the mechanism.** A stake-for-discount is a revenue rebate with a break-even.
Above it, every large borrower flips and protocol revenue falls on exactly the biggest
accounts.

**What works instead.** Sinks that **price something the protocol already rations**, sold by
auction and paid in MBRN that is **burned**:
- There is no fixed break-even, because the price is the clearing bid.
- No existing revenue is rebated. The sink monetizes a queue that today is first-come, where
  the race value leaks to gas and MEV.

| Party | Rationed resource | Sink | When it bites |
|---|---|---|---|
| Lenders | **Exit liquidity while the gate is stressed.** Free USDC is partial-filled today, first-come | Per-window MBRN-bid priority for the stressed free-USDC allocation; bids burned | Only in stress, the same window as acquisition emission. Countercyclical to it, which answers R17-2's worry |
| Borrowers | **Borrow capacity under binding caps** (deposit-voted supply caps / onboarding cap) | MBRN-bid priority for capped borrow capacity; bids burned | Only when demand exceeds caps (growth phases) |
| Curators | Listing / ladder priority (already competitive via declared rates) | Optional: MBRN-bid tie-break for bucket placement | Rarely; low priority |

**Risks to weigh:**
1. The exit-priority auction makes "who gets out first in a crunch" explicitly pay-to-win.
   That already happens via gas and MEV. The auction redirects that value to a burn and makes
   it visible. It is still a design choice for you, not a technicality.
2. Both sinks need a short auction window (per block or per hour), which adds a step to exits
   and borrows during exactly the moments users are stressed. Keep the default path
   (unprioritized, pro-rata partial fill) free, so the auction is opt-in.
3. Neither sink is built. Both are **contract-sized** changes (a queue on the Transmuter
   stress path; a cap-allocation auction on the Cdp), and the Transmuter and Cdp are
   EIP-170 red.

## 10. Round 7 — Lender exit-priority auction (2026-10-07)

**Provenance.** This round turns R17-4's lender row (§9) into a spec. Four designs (batch, mevtax,
queue, split) were each reviewed by three lenses (adversary, engineering, economics), and the
synthesis then went through one critic pass (17 items). Every critic correction is applied below.
Line numbers refer to CII = `feat/curator-incentives-integration` @ `b45e735b`, plus the PoC commit
`ef15d946`. MAIN = `claude/clever-davinci-twexno`. Only the PoC (§10.1) was executed (forge, on the
TransmuterTest fixture). All design byte and gas figures are estimates. Decision IDs are prefixed
`XD` so they do not collide with the GLP/POL memo's D1–D34 (LOCKDROP-V2-DESIGN.md §12).

**Owner framing (2026-10-07).** The owner likes the lender auction because it makes a race that
already exists visible. Today, whoever lands first in a stressed block takes Pool A USDC, and
the race value goes to gas and MEV. The principle from ruling 2 applies: the game users are in has
to benefit them and, by existing, benefit the protocol. Surfacing a hidden game qualifies. The
borrower capped-capacity auction is **rejected**.

Honest framing for the copy: **coercing exits to pro-rata (§10.4, free lane) is what ends the
race.** The auction is an optional express lane on top of that, and it is *how* the race becomes
visible and priced. Do not pitch the auction as the fairness mechanism.

### 10.1 CONFIRMED: wallet CDT → paired at 1:1, fee-free, through a tranche

| | |
|---|---|
| **PoC** | `test/PocCdtToPairedViaTranche.t.sol` (CII `ef15d946`). An LP has deposited 1000 USDC. CAROL holds only wallet CDT. `transmute(true, …)` reverts for her (STEP-1, Transmuter.sol:1852-1856). In one transaction, `enterVault(CAROL, 100 CDT, 0, senior)` followed by `exitVault(…, WithdrawAs.PAIRED)` pays her 100 paired. |
| **Why it works** | PAIRED pays all-USDC whenever Pool A covers the stake (the `_selectExitPayout` final `else`, :4243-4246). STEP-1 gates only `transmute`. The launch deposit gates are open: the CapController cap starts at 0, which means unlimited (CapController.sol:99; Transmuter.sol:1446-1451), and `setCompositionTarget` (:3640) is never called, so `compositionLeeway == 0` skips STEP 4c (:1474-1476). DeployFullSystem.s.sol:340 has only a comment. |
| **Status** | Confirmed on the fixture. **Not yet replayed on the deploy config.** The test PASSES while the gap is open, and flips once it is closed. |
| **Link to this design** | This is the path the exit-auction adversary used for its flash attack. It has a quieter in-stress form too. Under the PROPORTIONAL exit, a deposit of X CDT that is then exited pays `X·P/(C+P+X)` in USDC and leaves everyone else at `r' = P/(C+P+X) < P/(C+P)`. Repeating the loop drains the free lane geometrically. **Coercion alone does not close it.** |

**Closure, all three required:**
1. **Set the launch deposit gates regardless** (XD8): the CapController cap and
   `setCompositionTarget` at deploy. They *bound* the volume a converter can push through. They
   do not close the path, because a deposit that moves toward target still passes 4c.
2. **CDT-entry ledger, amount-scoped, Pool A always-on (§10.4, H2).** Shares funded by CDT exit
   CDT-first in every regime. This closes the PoC outside stress.
3. **Free-lane coercion plus stamped-CDT reservation while live.** Stamped CDT is excluded from
   the `r` denominator, so a CDT deposit cannot dilute other exiters' share.

### 10.2 Scored comparison

Scores run 0–10. "Fatal" is the count each reviewer marked fatal (adversary / engineering /
economics). "Roots" is the count after removing duplicates.

| Design | Adv | Eng | Econ | Mean | Fatal | Roots | Verdict |
|---|---|---|---|---|---|---|---|
| **batch**: hourly custodial CDT queue, `transmute` settle | 3.5 | 3 | 3 | 3.2 | 3/4/4 | 6 | Weakest. The queue turns any CDT into a par claim (laundering), rewards running, its geometric drain never lets the gate release, and a failed settle strands escrow. |
| **mevtax**: posted EIP-1559-style MBRN price for express USDC | 4 | 6 | 4 | 4.7 | 2/0/2 | 2 | Cleanest engineering. It is a posted price, not a battle. Its trackers can stick at 0, and it has about 7 h of dead time at open. **Plan B** (XD14). |
| **queue**: non-custodial FIFO tickets, reserve inside the Transmuter | 3 | 6 | 4 | 4.3 | 3/1/2 | 4 | Reservations can be squatted for free through `transferDepositOwnership` shuttling. Strict `seq` ordering is a race to file. Most Transmuter bytes (1.2–2.2 KB). |
| **split**: free pro-rata lane plus an hourly uniform-price express lane on *improvements* | 3 | 5 | 4 | 4.0 | 2/2/3 | 5 | **Base.** Every fatal can be fixed inside the design. No custody, no reservation, and the Transmuter never calls the lane. All 17 critic items also fit inside it. |

**What all reviews agree on:**
- Coercing PAIRED to PROPORTIONAL is the real fairness win. It removes order dependence on every
  chain, and it removes the silent zero-USDC cliff at :4245.
- Coercion keyed only on the latch leaves three holes: the gate-edge drain, dust-stamp
  keep-alive, and the CDT re-entry loop (§10.1).
- The "never worse" promise must be stated in payout units, `r = P/(C_eff+P)`.
- Proceeds to MBRN holders are the biggest optics risk. The burn is small in USD but not in MBRN at
  launch valuations (§10.5).

### 10.3 Base, grafts, drops, and critic corrections

**Base: split.** Only *improvements* in the free-USDC ratio are allocated: a share `f` goes to the
free lane and `1−f` to express. Winners are filled atomically through `exitVault`, with the
recipient pinned to the user.

**Grafted:**

| From | Idea |
|---|---|
| mevtax | The lane calls `exitVault` as the user, with the recipient pinned. The Transmuter never calls the lane. Fills are measured by balance delta. A failed controller read falls back to a local rule and never reverts. |
| batch | K-th price rule: the clearing price is the lowest accepted bid, so a shill has to win and pay. Escrow is locked across the window. A timeout unwinds an unsettled window. |
| queue (eng) | An **Incinerator**: about 10 lines, holds BURNER_ROLE, and can burn only its own balance. The lane holds no role, because `MembraneToken.burn(from, …)` can burn any holder (lib/Tokenfactory.sol:53-55). |
| queue | `unallocatedPairedRevenue` only ever increments (Transmuter.sol:3029), so it is never a Pool A inflow in the sims. |
| adversary | Liquidity snapshots kept in the LSC, which is not size-limited. Changed to the **previous block** by critic #3. |
| adversary | High-water reference `r_hw` that never falls within a stretch. |
| POL review (memo §6) | A new per-user, one-way `noPrivilegedExit` opt-out kept in the LSC (DESIGNED: exists nowhere in code; proposed in the POL review). The POL holder and the GLP escrow set it; the lane rejects their bids. POL never bids. |
| prior art | MBRN-constant `MIN_PRICE`. Bids must be placed before the window starts. Cancels take effect at the next window. |

**Critic corrections applied:**

| # | Defect | Change in §10.4 |
|---|---|---|
| 1 | `C` was read live, so CDT leaving the pool counted as "new USDC". The exploit: exit X as CDT, settle, express-fill, re-deposit X from a second address. | `r` uses `C_eff = cdtFree − stampedCdtReserve`, taken from previous-block snapshots: `P = min(P_live, P_prev)` and `C_eff = max(C_live, C_prev)`. A re-deposit is stamped and reserved, so it cannot dilute. The LSC records `r_open` in the checkpoint that sets `gateOpenedAt` (LSC.sol:186). S10 added. Fallback if the Quint model finds a residual: capacity from net Pool A arrivals. |
| 2 | An unfilled window resold the same improvement, and a flash CDT deposit before `settle` zeroed capacity. | After **every** settle, `r_hw = max(r_hw, r*)`, whether or not anything filled. Stamped CDT is outside `C_eff`. |
| 3 | The block-open snapshot depends on ordering: a top-of-block donation followed by `exitVault` escapes liveness. `checkpoint()` is permissionless (LSC.sol:154). On Arbitrum `block.number` is the L1 block. | Liveness, the edge clause and capacity all read the **previous block's** snapshot. Chain-specific keying is in XD16. |
| 4 | While latched with util between 85% and 90%, coercion was off and the edge clause only bit at 90%, so each refill reopened a prize of about 5%·T. | While `gateOpenedAt != 0`, an uncoerced PAIRED exit is allowed only if post-exit util is below `U_RELEASE`. Mutant added. |
| 5 | The ledger skipped Pool B: CDT → `enterVault` → `redeemTrancheShares` at par. TrancheVault exposes this through `redeemForPaired` (vaults/TrancheVault.sol:468). | During a live stretch, ladder redemption serves only unstamped shares for CDT that entered this stretch. TrancheVault is stamped as `effRec` (:682). Test added. |
| 6 | I10/L8 ("the lane writes no gate input") is false. Fills move P and T, and both feed `utilizationWad()` (LSC.sol:119-123) and the surcharge slope (:196-197). | L8 is restated as a bound (§10.4). Surcharge-extension payoff added to S2/S3. |
| 7 | I12 misread the acquisition plan. Acquisition points go to wrapper deposits only (CURATOR-POINTS-ACQUISITION-PLAN.md:684, 689). No forfeit hook exists in `exitVault`, and nothing implements `capReachedAt`. | Express fills do not touch acquisition points. XD12 measures net stretch inflow at the Transmuter. The "urgent burn, patient earn" pitch is cut (§10.11). |
| 8 | H3 (block peg/carry draws while live) reverses R15's pricing ruling, and carry has no try (Cdp.sol:1962-1964). | Moved to owner decision XD3; the recommendation is **not** to adopt it. |
| 9 | The stamp and the lane conflicted (the lane's fill got CDT and the guard reverted), and units were mixed (per-tranche `previewSettledBalance` against a per-user CDT value). | The stamp is kept in **vault-token shares per (user, asset, junior)**. The lane pays PAIRED only on unstamped shares and clamps bids to them. |
| 10 | A permanently reverting LSC view would coerce every PAIRED exit forever. | On catch, coerce only if a **locally computed** util (`_freePairedBalance`, `totalTrancheStaked`) is at or above `U_RELEASE`. The edge clause falls back to `P_live`. |
| 11 | Book squatting: 32 tiny, high-price bids shut out real ones. | The book ranks and evicts by notional (`price·qty`). `MIN_QTY` is a share of expected cap. Added to S4. |
| 12 | Bids armed before a stretch versus "old bids never fill"; the LSC has no `stretchId`. | The LSC gets a monotonic `stretchCount`. A bid placed while `gateOpenedAt == 0` binds to the next stretch. |
| 13 | A dust ladder shortfall opens the gate (RedemptionEngine.sol:340-342), and the auction adds a motive. | `MIN_SHORTFALL` applies to **opening** the gate as well as keep-alive (XD4). |
| 14 | MBRN uses plain `AccessControl` (Tokenfactory.sol:6, 38). The item-F revoke is only a comment (DeployFullSystem.s.sol:156-158). | Admin renounce and role cleanup are a prerequisite (XD10). There is a dead-address burn fallback. |
| 15 | No kill switch for a lane that can exit any user. | One-way `disableLane` in the LSC (XD9). Conformance asserts `exitLane` is set before handoff. |
| 16 | Several parameters had no sizing method. | Sizing rules added in §10.4. |
| 17 | Hidden decisions: deposit gates, `unallocatedPairedRevenue`, and third-party CDT deposits. | Deposit gates are now confirmed open by the PoC, so H2 is required (XD7, XD8). The revenue lever is XD13. Amount-scoped stamps let third-party deposits through, so the `CdtEntryThirdParty` revert is dropped and routers work. |

**Dropped:**
- **batch:** the custodial queue, `transmute` admission, FLUSH with `rho=1`, the stretch-keyed
  lane, and the empty-round catch.
- **mevtax:** the posted price as the primary mechanism, and the κ priority-fee module.
- **queue:** reservations, the strict-`seq` slice, burning at allocation, the down-ratcheting
  baseline, and pay-as-bid.
- **split as written:**
  - the address-wide stamp with `max()` propagation (1-wei griefing);
  - spot `ρ_s` after each settle;
  - `ρ_s = 0` in window 0;
  - `MIN_PRICE = 1 wei`;
  - instant evict-and-refund;
  - catch-all fill failure;
  - `P/T` units.
- **First synthesis:** the block-open (same-block) snapshot, the `CdtEntryThirdParty` revert,
  the sender-revert on `transferDepositOwnership`, H3 as adopted, and I12.

### 10.4 Final spec

**Liveness.**

- `live ⇔ gateOpenedAt != 0 AND util_prev ≥ U_RELEASE (85%)`, where
  `util_prev = 1 − min(P_live, P_prev)/T_live` and `P_prev` is the previous block's snapshot.
- Utilization is fresh because `stressCheckpointed` runs before the body (Transmuter.sol:2092-2097).
- **Edge clause** (denomination only):
  - While latched, PAIRED is coerced unless post-exit util is below `U_RELEASE`.
  - While unlatched, PAIRED is coerced if post-exit util is at or above `U_GATE` (90%).
  - This closes the "drain at 89%, then open the gate" bundle.
- **Gate materiality** (XD4): only a shortfall of at least `MIN_SHORTFALL` stamps
  `lastShortfallAt`, for opening and for keep-alive alike.

**Snapshots (LSC).**
- On the first `checkpoint()` in a block, the LSC rolls `cur → prev` and stores
  `(uint64 block, uint128 P, uint128 C_eff, uint128 T)`.
- Reads use `prev`, so neither a flash deposit nor a top-of-block donation can move them.
- A donation that persists for a block is exposed to every other exiter, so it is a real cost.

**What is allocated.**
- Pool A only: `_freePairedBalance()`, paid out by `exitVault` STEP 3b (:1768).
- Pool B (the ladder, which pays vault USDC at RedemptionEngine.sol:169) stays first-come in v1,
  apart from the stamp rule. This is disclosed.

**CDT-entry ledger (H2; closes §10.1).**
- `enterVault` with `fundsCdt > 0` adds the vault-token shares it mints to
  `stampedVt[effRec][asset][junior]` and adds `fundsCdt` to `stampedCdtReserve`. The stamp
  is on the recipient and amount-scoped, so a third-party gift carries exactly its own stamp and
  no grief is possible.
- `exitVault`:
  - Stamped shares go out first, as CDT drawn from the reserve.
  - Unstamped shares follow `withdrawAs`, which is coerced while live.
  - This applies **in every regime**, so the PoC flips (XD7).
- `cdtFree` used by `_selectExitPayout` excludes `stampedCdtReserve`, in the same way it
  excludes `seniorRefillEscrow`.
- `transferDepositOwnership` carries `min(stamp, transferred)` to the receiver. The receiver gets
  matching shares, so carrying the stamp is not griefing.
- Ladder: while live, CDT that entered in the current stretch (tagged with `stretchCount`) is not
  redeemable through `redeemTrancheShares`.
- Pooled wrappers (vaults/TrancheVault.sol:708, LqBidderVault.sol:997) already exit CDT-only.
  TrancheVault's `redeemForPaired` is limited only by the in-stretch ladder rule.
- Haircut accounting for the reserve (stamped shares written down below the reserved CDT) needs
  to be specified in Quint before code is written.

**Express lane: ExitExpressLane satellite** (PORT-ONLY, no owner, code constants only).

*Windows and bids*
- Window `k = [opened + kW, opened + (k+1)W)`, with `W = 1h`.
- `bid(asset, junior, qty, price)` escrows `ceil(price·qty)` MBRN. Permit goes through try/catch
  with an allowance fallback.
- A bid is eligible for window `k` only if placed before the window starts. A bid armed while
  unlatched binds to the next `stretchCount`.
- `cancel` takes effect from the next window. Released escrow can be claimed only after the current
  settle, which defeats flash-loan eviction.
- `MAX_BOOK = 32`, ranked by notional, and `qty ≥ MIN_QTY`.
- Bid-time checks: unstamped claim ≥ `qty`; a junior bid needs a covered JuniorExit intent; the
  asset is not onboarding; the user has not set `noPrivilegedExit`.

*Capacity*
- `r = P/(C_eff+P)`, read from `prev` snapshots.
- `r_hw` is seeded from the LSC's `r_open`.
- If `r_e > r_hw`: `r* = r_hw + f·(r_e − r_hw)` and `cap = (P − r*(C_eff+P))/(1 − r*)`.
  Otherwise `cap = 0`.
- After every settle, `r_hw = max(r_hw, r*, r_post)`. Dips (borrower draws, CDT exits that later
  reverse) never lower the bar, so they consume express capacity first.

*Clearing*
- Re-clamp each bid to the user's unstamped `previewSettledBalance` shares.
- Allocate up to `cap` and `MAX_FILLS = 16`, with the marginal price filled pro-rata.
- `p* = max(MIN_PRICE, lowest accepted price)`.
- Unsold capacity stays with the free lane, which follows because `r_hw` advances to `r*`.

*Settlement*
- `settle()` is permissionless and `nonReentrant`. For each winner:
  - `require(gasleft() ≥ FILL_GAS_FLOOR)`, otherwise the whole settle reverts;
  - re-read `P` and re-cap the fill;
  - `try this.fill` → `exitVault(user, user, [asset], [junior], [vt], PAIRED)`;
  - a CDT delta above 1 native unit reverts the fill.
- Only user-attributable selectors are caught: InsufficientShares, onboarding, intent, and token
  blacklist. The user forfeits `FAIL_BOND_BPS` of escrow to the burn, and the capacity stays free.
- Systemic errors revert the settle: the reentrancy guard, `NotIntentOwner` on lane auth, an empty
  revert, or OOG.
- Burn: `Σ p*·delivered` plus bonds goes to the Incinerator, then one `burnAll()`. The refund is
  `(price − p*)·delivered`.
- `skip(k)` after `UNSETTLED_TIMEOUT`: no fills, no burn, and all escrow becomes withdrawable.
- When the stretch ends, the book becomes refundable.
- No keeper pay (R13a).

*Pricing*
- Prices are MBRN-wei per 1e18 canonical USDC. There is no oracle and no MBRN/USD read.
- `MIN_PRICE` is a floor, not a USD reserve. The optional `MAX_PRICE` cap is XD5.

**Parameter sizing (critic #16).**
- `FILL_GAS_FLOOR`: worst-case `exitVault` gas, measured with the sacrifice ledger wired, a points
  flush and two LSC checkpoints, plus 20% headroom.
- `FAIL_BOND_BPS`: set so that forcing a settle revert costs more than the value of one window's
  delay at S4's `p*`.
- `UNSETTLED_TIMEOUT`: at least `6W`.
- `MAX_BOOK` and `MIN_QTY`: from S4.

**Transmuter hooks (all PORT-ONLY; the Transmuter is EIP-170 red, so record the delta, do not
hide it):**

| Hook | Where | What | Est. bytes |
|---|---|---|---|
| H1 | `exitVault` STEP 1 (:1649-1656), via a helper writing back into `withdrawAs` | One typed `try exitLaneTerms()`. `isLane = lane==msg.sender && live` (the LSC returns `lane=0` after `disableLane`). `authOk ‖= isLane`. If `isLane` and the recipient is not the user, revert. Coerce when live or when the edge clause holds. On catch, use the local-util rule. Emits `ExitCoerced`. | 550–800 |
| H2 | `enterVault` STEP 7b, `exitVault` STEP 3b, `transferDepositOwnership`, `redeemTrancheShares` | The CDT-entry ledger and the reserve exclusion in `cdtFree` | 450–700 |
| H3 | *Only if XD3 is adopted* | Revert peg/carry/vault draws while live | 200–300 |
| | | **Total without H3** | **≈1.0–1.5 KB** |

**LSC changes (not size-limited):**
- `setExitLane` (deployer-only, SET-ONCE, code check);
- a code check on `setAcquisition` (the codeless try at :143 cannot be caught);
- previous-block snapshots, `r_open`, and `stretchCount`;
- `disableLane` (XD9);
- `setNoPrivilegedExit()` (per-user, one-way; read by the lane at bid time and in clearing);
- `exitLaneTerms() view returns (bool live, address lane, uint128 pPrev)`.

Add to `selector-conformance.json`: `IExitLaneGate` → [LiquidityStressController] and
`IIncinerator` → [Incinerator].

**Deploy.**
1. Deploy `Incinerator(mbrn)` and grant it BURNER_ROLE after the LSC deploy
   (DeployFullSystem.s.sol:1300-1305).
2. Call `setExitLane`.
3. `_assertConformance` checks:
   - the incinerator holds BURNER_ROLE, and no address on the known-address list holds MBRN
     BURNER/MINTER apart from the exact minter set {GLP CappedMinter, PointsSystemV2, Vesting}
     (memo P2);
   - `LSC.exitLane() == lane`;
   - the lane's immutables;
   - `transmuter.stressController() == LSC`;
   - the CapController cap and composition target are nonzero (XD8).

**Failure handling: a broken satellite never blocks an exit.**

| Failure | Effect |
|---|---|
| LSC view reverts | Coerce only if local util ≥ 85%; the lane is unrecognized |
| Lane reverts or is mis-wired | Only express stops; the Transmuter never calls the lane |
| Incinerator role missing | Settle reverts, and `skip` refunds |
| PROPORTIONAL itself | Cannot brick: it is clamped after the shortfall check (:4216) |

**Invariants (Quint organ spec plus Foundry handler):**

| ID | Statement |
|---|---|
| L1 | Free floor after each settle: `r ≥ r_hw_prev + f·max(0, r_e − r_hw_prev) − ε`, where `r` is measured on `C_eff`. |
| L2 | A non-lane exit while live pays no more USDC than PROPORTIONAL on `C_eff`. Stamped shares pay CDT only, in every regime. |
| L3 | The lane exits only live, eligible, non-opted-out bidders, to themselves, `≤ qty` of unstamped shares, with a CDT delta of at most 1 native unit. |
| L4 | `ΔMBRN.totalSupply = −(Σ p*·delivered + bonds)`. The Incinerator holds 0 after `burnAll`. Lane balance ≥ escrow plus refunds. |
| L5 | No fill crosses a `stretchCount` boundary. |
| L6 | While live, Pool A USDC leaves only through `exitVault` and the peg/carry/vault draw paths (§10.12). |
| L7 | I1, I2, `(T+D)/S`, escrow backing, paired-revenue backing, and `stampedCdtReserve ≤ cdt.balanceOf` all hold. |
| L8 | Not live when `util_prev < U_RELEASE`. Express fills per window take at most `(1−f)` of the measured ratio improvement. |
| L9 | A same-block deposit or donation cannot raise capacity or skip the edge clause. |
| L10 | A reverted or skipped window burns nothing, and all escrow can be withdrawn after the timeout. |
| L11 | A CDT deposit followed by any exit or ladder path returns paired ≤ the paired share of unstamped shares (closes §10.1). |

### 10.5 The burn, honestly, against the 50K acquisition emission

A bidder pays at most the CDT discount `d`: the alternative to express is the coerced CDT share,
sold at `1−d`. So the burn is at most `d·(1−f)·ΔU`, where ΔU is the Pool A refill during the
stretch.

The table below assumes T = $100M, a refill from 92% to 85% util (ΔU ≈ $7M), `f = 1/2`, and
that every unit of capacity sells at `d`, which is an upper bound. With few bidders, `p*` sits
near `MIN_PRICE`. The envelope is the rolling 50K MBRN / 30 days (MAIN
docs/POINTS-ALLOCATION-RESEARCH.md:651). The L10 column uses the GLP cost model's launch price
($0.448, `…/scratchpad/lockdrop/out.txt` T1; G5 = $2.48, G10 = $4.96).

| `d` | Burn (USD) | MBRN at L10 $0.45 | MBRN at $1 (× envelope) | MBRN at $8 | MBRN at $20 |
|---|---|---|---|---|---|
| 0% (CDT ≥ par, S3) | 0 | 0 | 0 | 0 | 0 |
| 0.5% | $17.5K | 39K (0.78×) | 17.5K (0.35×) | 2.2K (0.04×) | 0.9K (0.02×) |
| 1% | $35K | 78K (1.6×) | 35K (0.70×) | 4.4K (0.09×) | 1.8K (0.04×) |
| 2% | $70K | 156K (3.1×) | 70K (1.4×) | 8.8K (0.18×) | 3.5K (0.07×) |
| 3% | $105K | 234K (4.7×) | 105K (2.1×) | 13.1K (0.26×) | 5.3K (0.11×) |
| 5% | $175K | 391K (7.8×) | 175K (3.5×) | 21.9K (0.44×) | 8.8K (0.18×) |

**Launch scale.** At T = $15M (the GLP sim TVL; ΔU ≈ $1.05M) every USD cell is ÷6.7: d = 5% burns
≈ $26K, which is ≈ 59K MBRN at L10 (1.2× envelope).

What this means:
- **Small in USD; in MBRN, large relative to emission at launch valuations.** Only from about $8
  does the burn stay under half of one stretch's acquisition emission.
- Against the 2.0M circulating MBRN at month 12 (POINTS-VALUE-FLOW-SIM.md:148): d = 5% at
  T = $100M is 8.75% of supply at $1 and 19.5% at L10. It is noise only at G-row prices or
  launch-scale T.
- Emission and burn peak in the same window, which answers R17-2's timing worry. They do not net
  out.
- **Pitch it as transparency with a burn as by-product, never as a supply sink.** The burn spends
  no protocol revenue, so it does not conflict with the no-buyback ruling.

### 10.6 User explanation and FAQ

> While the stress gate is on, every lender who exits gets the same USDC fraction of the
> Transmuter's free cash no matter who transacts first, and at least half of every newly arrived
> dollar goes into that shared fraction. The rest is sold once an hour at one public clearing price
> to lenders who bid MBRN for an all-USDC exit; that MBRN is burned, every bid, price and burn is
> on-chain, and the vault-recall ladder stays first-come.

- **"I asked for USDC and got mostly CDT. Scam?"**
  - USDC is scarce, so everyone exiting now gets the same fraction, shown live and marked by
    `ExitCoerced` on your exit.
  - Before this, a bot would have taken all of it and you would have received 100% CDT.
  - CDT you deposited always comes back as CDT. This is not a stress rule: the Transmuter does not
    convert CDT into USDC through deposits.
- **"Whales cut the line, and the burn pumps your bag."**
  - Bidders can take at most `1−f` of *newly arrived* USDC. They cannot take what was already
    there.
  - Winners pay one clearing price, and nobody receives it.
  - The rules are fixed in code with no admin. The only control is a one-way off switch.
  - Yes, the burn helps MBRN holders. Before this, the same value went to block builders.
- **"My fraction went down."** It can fall from borrower draws (unless XD3 is adopted) or from
  ladder activity. It cannot fall because of express fills.
- **"I bid and wasn't filled."** That costs nothing. The bid stands for the next window, or you can
  cancel it and get the escrow back after the settle.
- **"I'm in a TrancheVault / acquisition wrapper."** The wrapper is the Transmuter user, so you
  cannot bid in v1 (XD12). The free lane applies to the wrapper's exits.

### 10.7 Test plan

Assert balance deltas, never events. Use the real LSC, MBRN and Transmuter, with the gate opened by
real flows (no mock tautology).

1. **PoC flip.**
   - `PocCdtToPairedViaTranche` must now show 0 paired for stamped shares, both unstressed and live.
   - Replay it on the DeployFullSystem config with the gates unset (it passes once H2 is removed)
     and with the gates set (bounded, still closed by H2).
2. A latched PAIRED exit pays exactly PROPORTIONAL on `C_eff`. An unlatched PAIRED exit of
   unstamped shares is unchanged (rerun the existing PAIRED suite).
3. Edge bundles:
   - PAIRED at 89%, then a stamp, then a checkpoint: coerced.
   - Latched at 87%, a refill to 84%, then PAIRED that would push back above 85%: coerced
     (critic #4).
4. Snapshot attacks:
   - flash deposit → PAIRED → unwind;
   - top-of-block donation → PAIRED (critic #3);
   - flash deposit → settle.
   None changes coercion or capacity.
5. Ledger attacks:
   - CDT exit / re-deposit from a second address → settle (critic #1, S10);
   - CDT deposit → PROPORTIONAL loop;
   - CDT deposit → `redeemTrancheShares` while live (critic #5);
   - a third-party CDT gift → the victim's unstamped payout is unchanged;
   - a dust `transferDepositOwnership` → the receiver's unstamped payout is unchanged.
6. A no-fill window advances `r_hw`, and the next window does not resell it (critic #2).
7. LSC view reverts or runs out of gas: coerced only if local util ≥ 85%. At 0% util, PAIRED is
   unchanged (critic #10).
8. Settle with a gas-starved caller, inside a Transmuter-locked context, and with the role missing:
   each reverts and does not advance the window. The timeout refunds.
9. Junior bid with no intent; user-attributable fill failure (bond forfeited, capacity free); flash
   eviction round trip; notional eviction against 32 dust bids (critic #11).
10. A bid armed outside a stretch fills only in the next `stretchCount`. A `gateOpenedAt` reuse does
    not refill old bids (critic #12).
11. A dust shortfall below `MIN_SHORTFALL` neither opens nor keeps the gate (critic #13).
12. `disableLane` → H1 no longer recognizes the lane, and coercion is unaffected.
13. L1–L11 fuzzed with more than 100 actors. Deploy sim: dropping the role grant, `setExitLane`,
    the cap or the composition target makes conformance fail. Gas snapshot for settle with 16 fills
    (estimate 7–9.5M, under the 16.7M EIP-7825 cap). `forge build --sizes` delta, recorded.

**Mutation negative controls.** Each mutant must fail at least one test:
- delete the coercion line;
- legacy behaviour on catch;
- remove the edge clause;
- change the latched edge threshold to `U_GATE`;
- read `P_live` or the same-block snapshot instead of `prev`;
- use live `C` instead of `C_eff`;
- leave `stampedCdtReserve` in `cdtFree`;
- skip the stamp in any regime;
- skip the stamp check in `redeemTrancheShares`;
- stamp address-wide with `max()`;
- remove the recipient pin;
- drop `live` from `isLane`;
- ignore `disableLane`;
- advance `r_hw` only on fills;
- seed `r_hw = 0`;
- pay-as-bid;
- K+1 pricing;
- evict by price instead of notional;
- remove the gas floor;
- catch all errors in fill;
- remove the per-fill re-cap;
- `burnAll` burns `from = user`;
- remove the `setAcquisition` code check;
- apply `MIN_SHORTFALL` only to keep-alive.

### 10.8 Simulations needed (before any parameter is fixed)

Grid: `f ∈ {1/2, 2/3, 3/4}`, `W ∈ {30m, 1h, 2h}`, `MIN_PRICE`, `MAX_FILLS`/`MIN_QTY`.

| # | Scenario | Read |
|---|---|---|
| S1 | Kelp-style freeze, T=100M, gate at 92%, Pool B drip only; edge clause on vs off | Pool A at gate open, and who captured it |
| S2 | Refill via deposits only (CDT < $1) | Path of `r`, time to `U_RELEASE`, surcharge paid, and the payoff to bidders of extending the surcharge (critic #6) |
| S3 | Refill via repay swaps (CDT ≥ par) | Same, plus burn (expected ≈ 0) |
| S4 | One bidder vs many; ring at floor; 32-dust book | Burn, top-3 share, `p*`, book exclusion |
| S5 | `d ∈ {0.5,1,2,3,5}%` × MBRN at $1/$8/$20 | Burn vs the 50K envelope (§10.5) |
| S6 | Dust-stamp keep-alive at util 60% | Hours of coercion after recovery (target 0) |
| S7 | Second stretch within 30 days with the envelope spent | Burn with no matching emission |
| S8 | MBRN −50% within a stretch | USD cost of express, concentration |
| S9 | Manufactured improvement (one-block deposit, then express) | Attacker net vs the free lane |
| S10 | CDT exit / re-deposit round trip (critic #1) | Free-lane `r` before vs after (must not fall) |
| S11 | §10.1 loop at launch config, gates unset vs set, H2 off vs on | USDC extracted per block; time to drain Pool A |

### 10.9 Risks

1. **The burn is small in USD, not in MBRN at launch valuations** (§10.5).
2. Liquid MBRN sits mostly with curators and insiders, so expect Timeboost/Hyperliquid-style
   concentration.
3. `f < 1` slows release by about `1/(0.85f+0.15)` to `1/f` (1.7–2× at `f = 1/2`), which lengthens
   the borrower surcharge.
4. **Coercion alone ends the race.** The auction is a chosen express lane, and the copy must say so.
5. Pool B stays a race outside the stamp rule, and racers will migrate there.
6. Cutoff censorship remains (L1 builders, the OP/Base sequencer).
7. Regulatory read: paid-priority redemption on a stablecoin-adjacent facility.
8. Bytes: +1.0–1.5 KB on an EIP-170-red Transmuter. H2 is needed regardless of the auction (§10.1).
9. The always-on ledger is a PORT-ONLY divergence from Rust `calculate_withdrawal_assets`.

### 10.10 Owner decisions

| # | Decision | Recommendation |
|---|---|---|
| XD1 | `f` | Hard rule `f ≥ 1/2`. Placeholder 1/2; final value from S2/S3. Use 2/3 if the release slowdown exceeds 1.5×. |
| XD2 | Edge clause (latched: post-exit below 85%; unlatched: post-exit at or above 90%) | **Adopt.** It is denomination only, and without it the largest prize is still raced. |
| XD3 | H3: deny peg-debt, carry and vault draws while live. This conflicts with R15 (draws priced at the undeployed rate) and R16 (carry is the surcharge escape route), and carry has no try (Cdp.sol:1962-1964). | **Do not adopt.** Keep R15/R16 pricing. Draws already consume express capacity first (`r_hw` never falls). Disclose in the FAQ. Re-open only if S1 shows draws empty Pool A. |
| XD4 | Liveness = latch AND `util_prev ≥ 85%`; `MIN_SHORTFALL` for gate open and keep-alive | **Adopt both.** Materiality is a separate RedemptionEngine/LSC change. |
| XD5 | `MIN_PRICE` floor; `MAX_PRICE` cap | Floor: adopt, value from S4/S5. Cap: only if S8 shows extremes. |
| XD6 | Proceeds (no owner ruling yet) | **Recommend** 100% burn in v1. It is not a buyback, since no revenue is spent. Re-decide after the first real stretch; the alternative is a split to free-lane exiters. |
| XD7 | CDT-entry ledger scope | **Always-on for Pool A; in-stretch only for Pool B.** This closes §10.1 in every regime. Alternatives: stretch-only plus a min-hold (leaves the unstressed PoC open for patient converters), or deposit gates only (bounds, does not close). |
| XD8 | Launch deposit gates: CapController cap and `setCompositionTarget` | **Set at deploy regardless of XD7**, with values from S11. Add them to `_assertConformance`. |
| XD9 | Lane kill switch | **Adopt:** a one-way `disableLane` in the LSC with no re-enable. Caller: a guardian address SET-ONCE at deploy, named by the owner (MBRN Governance controls nothing today, memo §4.9). Same row as memo D31. Zero Transmuter bytes. |
| XD10 | MBRN authority before any burn | **Launch prerequisite:** revoke MINTER_ROLE from Auction, Staking and the v1 PointsSystem (DeployFullSystem.s.sol:617-621; this contradicts supply-from-zero, R14); grant only the memo P2 set; implement the item-F revoke and admin renounce (only a comment today, :156-158); use the dead-address burn fallback if MBRN is not a MembraneToken. |
| XD11 | Pause express while a haircut epoch is open | Adopt if a cheap epoch view exists; otherwise v2. |
| XD12 | Acquisition and wrappers | Measure net stretch inflow at the Transmuter (`totalTrancheStaked`, Pool A), not per wrapper. Wrapper pass-through bids: v2. |
| XD13 | Release `unallocatedPairedRevenue` (Transmuter.sol:3016-3031) into Pool A during stress | Not in v1. It is a liquidity lever that needs its own analysis. |
| XD14 | Plan B | Keep mevtax's posted price if settle gas or complexity fails review. It would need every fix above. |
| XD15 | Pool B v2 ("recall eagerly, park in Pool A") | Defer, and disclose. |
| XD16 | Target chain and snapshot keying | L1/OP: `block.number`. Arbitrum: the L2 block number (ArbSys), not L1 `block.number`. Re-check the per-transaction gas cap. The chain itself is memo D10. |
| XD17 | Legal | Get a legal read before launch (same as memo D34). |

### 10.11 Superseded by owner rulings

- **Borrower capped-capacity MBRN auction** (R17-4 table, row 2): rejected (2026-10-07).
- **Curator MBRN tie-break and any recall priority lane** (R17-4 row 3): ruling 4 allows a lane only
  for illiquid-but-solvent venues and calls it mostly redundant there (lenders withdraw, borrowers
  get recalled); the recommendation is none in v1 (memo §8.2). Insolvent venues get no lane, only
  immediate pro-rata loss marking plus a withdrawal pause (ruling 4).
- **"Urgent exiters burn MBRN, patient lenders earn MBRN"** (I12): cut. It misread the acquisition
  plan (critic #7), and any reward for not exiting is a points boost (ruling 2: no boosts).
- **Burn as a supply sink or MBRN-value pitch:** cut. It is a by-product of transparency (§10.5), in
  line with no-buybacks.

### 10.12 TransmuterDrawTracker diagnosis (2026-10-06, fixed in CII `b45e735b`)

Both failures were **test bugs** that predate R16/R17. No production code changed.

| Test | Root cause | Fix | Negative control |
|---|---|---|---|
| `testFuzz_arbitraryCirculatingCdtCannotReachCarrySelector` | False positive. The counterexample caller `0x2222` is this file's `ALLOW` fixture, which `setUp` pre-funds with 1e24 paired, and the assert checked an absolute balance. | Assert the caller's and the Transmuter's paired **deltas**. Pin the counterexample (`test_carrySelector_prefundedFixtureCallerStillRejected`). | Restoring the absolute assert fails the pinned test. Removing `onlyCdp` fails 3 tests. |
| `TransmuterRawExposureIntegrationTest.setUp` | The `RawExposureAllocator` mock lacked `pairedAsset/pairedAssetDecimals/pairedScale`, which `CuratorVaultFactory._assertOrganIdentity` reads (added in `e6ebedc5`). | The mock carries the paired identity. Its 3 tests run and pass. | — |

**No non-CDP carry path.** `drawCarryForVault` is `onlyCdp` (Transmuter.sol:2299-2301). The fuzz
shows that arbitrary circulating CDT gets `NotCdp`, with no carry exposure, no registry exposure and
no paired movement.

**Audit list: every site where paired leaves the Transmuter (CII `b45e735b`):**

| # | Site | Reached from | Auth | Covered by §10 |
|---|---|---|---|---|
| 1 | `exitVault` STEP 3b, :1768 | Any staker (self, self-call, acquisition, Cdp: :1651-1656) | Intent or onboarding gates, except the acquisition/Cdp bypass (:1667) | Coercion, H2, lane. **§10.1 PoC path.** |
| 2 | `_transmuteCore` STEP 5, :1973, via `transmute(true)` :1815-1823 | Public | STEP-1: self or Cdp only (:1852-1856); Cdp is fee-exempt (:1866-1867) | Cdp peg-debt draw (Cdp.sol:1997), XD3 |
| 3 | Same, via `drawForVault` :2275-2290 | Listed vaults | `_requireListedVault` (registry) | XD3 |
| 4 | Same, via `drawCarryForVault` :2299-2312 | Cdp only (Cdp.sol:1962-1964) | `onlyCdp` | XD3 |
| 5 | `_distributeFeeFromSwap` :4099 | Paired→CDT swap fee slice | Config; `_assertPairedRevenueBacked` | Revenue, not Pool A |

Pool B (`redeemTrancheShares` :2369) sends Transmuter **CDT** to the RedemptionEngine. The paired it
pays comes from vaults (RedemptionEngine.sol:169), not from Transmuter inventory. Open item: the
acquisition/Cdp any-user `exitVault` bypass (:1651-1656, :1667) has no caller in CII (POL review).
Deleting it is cheaper than guarding it and also narrows H1's surface.

## Sources

- [Gauntlet leaving Aave — Blockworks](https://blockworks.co/news/gauntlet-discontinues-work-at-aave) · [Aave governance post](https://governance.aave.com/t/gauntlet-is-leaving-aave/16700)
- [Chaos Labs leaves Aave — Cointelegraph](https://cointelegraph.com/news/defi-risk-manager-chaos-labs-leaves-aave-says-decision-not-made-haste?rand=6792)
- [DeFi Curators in 2025 — Chorus One](https://chorus.one/reports-research/defi-curators-in-2025-navigating-chaos-building-resilience) · [Morpho curators market structure — Summerstone](https://summerstone.xyz/research/morpho-curators-market-structure-january-2026) · [Gauntlet on DefiLlama](https://defillama.com/protocol/gauntlet) · [Morpho for Curators](https://morpho.org/curators) · [Institutionalizing risk curation (arXiv 2512.11976)](https://arxiv.org/html/2512.11976v1)
- [Stream Finance $93M loss — The Block](https://www.theblock.co/post/377491/analysts-map-285m-in-potential-exposure-across-defi-after-stream-finances-93m-loss) · [Tiger Research](https://reports.tiger-research.com/p/collapse-of-the-defi-jenga-the-stream-eng)
- [Phantom Liquidity in Decentralized Lending — Park & Stinner](https://www.researchgate.net/publication/371884534_Phantom_Liquidity_in_Decentralized_Lending) · [Mercenary capital — The Spotlite](https://thespotlite.net/mercenary-capital-in-liquidity-mining-the-defi-gold-rush-explained) · [Liquidity ponzinomics — Chainscore](https://chainscorelabs.com/blog/the-stablecoin-economy-regulation-and-adoption/algorithmic-stablecoin-future/the-hidden-cost-of-liquidity-incentive-ponzinomics)
- [Kelp DAO exploit → Aave liquidity crunch — Decrypt](https://decrypt.co/364849/kelp-dao-exploit-aave-liquidity-crunch-6-2-billion-withdrawal-panic) · [Circle economist 50% rate ceiling — Decrypt](https://decrypt.co/365353/circle-economist-50-rate-ceiling-snap-aave-usdc-liquidity-crisis) · [Aave borrowing spike — CoinDesk](https://www.coindesk.com/markets/2026/04/20/a-usd300m-borrowing-spike-on-aave-signals-liquidity-crunch-after-exploit) · [DeFi Saver incident note](https://help.defisaver.com/general/kelpdao-rseth-incident-april-2026)
- [Hyperliquid S1 2025 activity — Oak Research](https://oakresearch.io/en/reports/protocols/hyperliquid-hype-s1-2025-activity-report) · [HYPE airdrop retention — Otomato](https://otomato.xyz/blog/hype-airdrop-retention) · [Hyperliquid airdrop — The Block](https://www.theblock.co/post/328769/hyperliquid-airdrops-over-1-2-billion-worth-of-tokens-to-users-as-hype-crosses-4-billion-fdv) · [Hyperliquid airdrop guide 2026 — CopyTradeInsider](https://www.copytradeinsider.com/blog/hyperliquid-airdrop-guide-2026/)
- [Delphi: 94% of wallets dump within 90 days — Yahoo Finance](https://finance.yahoo.com/markets/crypto/articles/delphi-says-airdrops-over-94-094814921.html) · [Uniswap airdrop analysis — Tom Tunguz](https://tomtunguz.com/uniswap-airdrop-analysis/) · [Airdrops: Giving Money Away Is Harder Than It Seems (arXiv 2312.02752)](https://arxiv.org/html/2312.02752) · [Quest Love: blockchain loyalty programs (arXiv 2501.18810)](https://arxiv.org/pdf/2501.18810)
