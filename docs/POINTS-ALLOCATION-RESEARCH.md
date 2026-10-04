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
| R13e | **MBRN's revenue link is the Disco.** MBRN is the required Disco deposit asset, and the Disco receives ~16% of protocol revenue. The rest goes to lenders, with no buybacks. Expected flow: lenders sell earned MBRN, and Disco curators/managers buy it to raise their managed capacity. | Recorded |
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

Algebra: with `E = c·R`, the per-MBRN Disco yield settles at `0.16·g/(staked·c)`. It is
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

## Sources

- [Gauntlet leaving Aave — Blockworks](https://blockworks.co/news/gauntlet-discontinues-work-at-aave) · [Aave governance post](https://governance.aave.com/t/gauntlet-is-leaving-aave/16700)
- [Chaos Labs leaves Aave — Cointelegraph](https://cointelegraph.com/news/defi-risk-manager-chaos-labs-leaves-aave-says-decision-not-made-haste?rand=6792)
- [DeFi Curators in 2025 — Chorus One](https://chorus.one/reports-research/defi-curators-in-2025-navigating-chaos-building-resilience) · [Morpho curators market structure — Summerstone](https://summerstone.xyz/research/morpho-curators-market-structure-january-2026) · [Gauntlet on DefiLlama](https://defillama.com/protocol/gauntlet) · [Morpho for Curators](https://morpho.org/curators) · [Institutionalizing risk curation (arXiv 2512.11976)](https://arxiv.org/html/2512.11976v1)
- [Stream Finance $93M loss — The Block](https://www.theblock.co/post/377491/analysts-map-285m-in-potential-exposure-across-defi-after-stream-finances-93m-loss) · [Tiger Research](https://reports.tiger-research.com/p/collapse-of-the-defi-jenga-the-stream-eng)
- [Phantom Liquidity in Decentralized Lending — Park & Stinner](https://www.researchgate.net/publication/371884534_Phantom_Liquidity_in_Decentralized_Lending) · [Mercenary capital — The Spotlite](https://thespotlite.net/mercenary-capital-in-liquidity-mining-the-defi-gold-rush-explained) · [Liquidity ponzinomics — Chainscore](https://chainscorelabs.com/blog/the-stablecoin-economy-regulation-and-adoption/algorithmic-stablecoin-future/the-hidden-cost-of-liquidity-incentive-ponzinomics)
- [Kelp DAO exploit → Aave liquidity crunch — Decrypt](https://decrypt.co/364849/kelp-dao-exploit-aave-liquidity-crunch-6-2-billion-withdrawal-panic) · [Circle economist 50% rate ceiling — Decrypt](https://decrypt.co/365353/circle-economist-50-rate-ceiling-snap-aave-usdc-liquidity-crisis) · [Aave borrowing spike — CoinDesk](https://www.coindesk.com/markets/2026/04/20/a-usd300m-borrowing-spike-on-aave-signals-liquidity-crunch-after-exploit) · [DeFi Saver incident note](https://help.defisaver.com/general/kelpdao-rseth-incident-april-2026)
- [Hyperliquid S1 2025 activity — Oak Research](https://oakresearch.io/en/reports/protocols/hyperliquid-hype-s1-2025-activity-report) · [HYPE airdrop retention — Otomato](https://otomato.xyz/blog/hype-airdrop-retention) · [Hyperliquid airdrop — The Block](https://www.theblock.co/post/328769/hyperliquid-airdrops-over-1-2-billion-worth-of-tokens-to-users-as-hype-crosses-4-billion-fdv) · [Hyperliquid airdrop guide 2026 — CopyTradeInsider](https://www.copytradeinsider.com/blog/hyperliquid-airdrop-guide-2026/)
- [Delphi: 94% of wallets dump within 90 days — Yahoo Finance](https://finance.yahoo.com/markets/crypto/articles/delphi-says-airdrops-over-94-094814921.html) · [Uniswap airdrop analysis — Tom Tunguz](https://tomtunguz.com/uniswap-airdrop-analysis/) · [Airdrops: Giving Money Away Is Harder Than It Seems (arXiv 2312.02752)](https://arxiv.org/html/2312.02752) · [Quest Love: blockchain loyalty programs (arXiv 2501.18810)](https://arxiv.org/pdf/2501.18810)
