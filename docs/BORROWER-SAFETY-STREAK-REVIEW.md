# Borrower Safety Streak: Critique and QA

**Date:** 2026-11-01 · **Repo:** membrane-solidity (`claude/clever-davinci-twexno` @ `6026d98e`)

**Scope:** this memo reviews the owner's "Safety Streak points for borrowers" proposal, submitted alongside R19 (`docs/CURATOR-POINTS-ACQUISITION-PLAN.md:34`). The owner asked for critique and QA, not agreement. The memo:
- grades every premise;
- scores three candidate builds, each reviewed through four lenses (adversary, economics, engineering, user);
- reports a Monte Carlo;
- recommends what to do instead.

It settles nothing. The decisions are listed in §9. This doc is the target of the R19 row.

**Path keys.**
- MAIN = this repo.
- CII = `feat/curator-incentives-integration` @ `ef15d946`.
- V1 = `the-membrane/membrane-core`.

**Evidence caveat.**
- Every market and behaviour input in the sims is an assumption. Only code constants are cited as fact.
- Some results held across the elasticity, MBRN-price and bucket scans: deadweight shares, farm capture, the T0 cycle, forfeit size and the direction of bunching. The size of any behaviour change did not hold and is illustrative only.
- **The sign of the crash bad-debt effect is not structural either.** It depends on whether the response function moves cure triggers or target LTVs. It also depends on levered borrowers checking their positions only every 48h (§4).
- **The sim's book has no re-entry.** A fully liquidated borrower never comes back, and no new borrowers arrive. That assumption is stronger than the 55–70% non-return figure that W2 rejects. 18–23% of the streak's crash bad-debt increase comes from it.
- The streak sim's book is 25% stable collateral. MAIN's launch book is 100% stable (P9), so the deadweight shares below understate the launch case.
- Web sources come from the prior-art brief and were not re-fetched. Gadzinski & Liuzzi and ACP 2003 were read from abstracts only.
- The code facts in §2 and §5.8 were re-read this pass. So were the §5 hook and line facts: `Collateral.sol:523-540`, `Constants.sol:221, :248, :275`, `Cdp.sol:1969, :2073-2112, :5053-5069`. Other cites come from the review lenses and were spot-checked.

**Sim artifacts** (stdlib, seeded). Committed under `tools/simulations/streak/` (run from the repo root):

| Artifact | Path |
|---|---|
| Streak MC (T0 to T4) | `tools/simulations/streak/streak_sim.py`, output `tools/simulations/streak/streak_sim_out.txt` |
| Guard MC | `tools/simulations/streak/guard_sim.py`, output `tools/simulations/streak/guard_sim_out.txt` |
| Guard keeper economics | `tools/simulations/streak/eng_guard_keeper_out.txt` |
| Guard protocol ledger / incidence | `tools/simulations/streak/econ_guard_review_out.txt` |
| Guard UX / fairness | `tools/simulations/streak/ux_guard_lens_out.txt` |
| Hardened σ-line (T2 and K=3 proxy), means and seeds | `tools/simulations/streak/hardened_t2k3_out.txt`, `tools/simulations/streak/hardened_t2k3_seeds_out.txt` |
| Critic checks: crash bad-debt decomposition, exposure at the crash hour, survivorship, per-seed high/$5 and T4 rows | `tools/simulations/streak/critic/baddebt_decomp.py`, `tools/simulations/streak/critic/exposure.py`, `tools/simulations/streak/critic/survivor.py`, `tools/simulations/streak/critic/seeds_high.py`; outputs alongside as `*_out.txt` |
| Guard borrower net under spec pricing (critic follow-up) | `tools/simulations/streak/critic/guard_net_spec.py`, `tools/simulations/streak/critic/guard_net_components.py`; outputs alongside as `*_out.txt` |

---

## 1. Bottom line

- **Don't build the streak, in any variant.**
  - **It is an inframarginal transfer.**
    - T1–T3 and the lever-up variants pay 69–95% of their MBRN to positions that were liquidated in neither run. They pay 81–98% to borrowers who already qualified without points. These are the K rows; across the full grid the ranges are 69–97% and 81–100%.
    - The K=3 σ-ramp proxy for the hardened Leg A pays 65–86% inframarginally.
  - **It fails on incentives.**
    - The forfeit equals 0.2–4.6% of the liquidation loss a borrower already takes, so it reverses no moral hazard.
    - The line causes bunching (E).
    - Tenure is a time-weighted boost (§7).
  - **Its crash bad-debt effect depends on how borrowers respond, so it is not a reason on its own.**
    - In the sim's tested response, T1 and T2 as built raise bad debt in a 2-day −39% crash by $50–92K on a $60K base. They save 0–2 positions, so the Disco nets −$37K to −$88K in a crash year.
    - Levered borrowers drive the increase. They check their position every 48h, and the response lowers their cure trigger. That keeps levered debt alive into the gap: +88–108% levered debt at the crash hour.
    - Where the response moves target LTV deep enough (the K=3 proxy at high/$5), crash bad debt falls $50.6K, lower in 8 of 8 seeds. Even there, the Disco's +$78K is below the roughly $300K a year of MBRN paid.
- **Most premises fail.**
  - Today's points don't reward "showing up". They pay debt retired in volatility windows, and they also pay for liquidations (verified in code).
  - The 55–70% Aave statistic has no source and is contradicted. It most likely comes from our own lockdrop-unlock figure (LOCKDROP :45).
  - Under R1 the Disco stakers are the curators who set caps, so that part of W3 stands. But the junior tranche sits behind the reserve and the Disco.
  - There is no borrower acquisition bucket.
  - $2k is not the debt minimum (that is 20e18).
  - The launch collateral has no cure window at all.
- **Fix today's machine before launch, whatever else is decided.**
  - It credits liquidations as "retired" debt.
  - A $1M repay-in/re-borrow-out cycle takes 70–75% of the bucket.
  - The deploy wires v1, which pays the same leak at 33.3K MBRN per epoch, 6.7× V2's 5K.
- **Leave the borrower 5K unminted at launch (BS-3), and offer the Guard as the borrower product.**
  - **De-risk Credit (§5)** is the only candidate worth a full simulation.
    - What it is: a liquid, per-action credit for bringing a position back below a watch line after the market pushed it above. It is measured atomically in a periphery router and counts only uncovered debt. It has no multiplier, and on paper it has no unfixed fatal flaw.
    - Its proxy (T4) did worse than the streak at high/$5: crash bad debt +$156.2K in 8 of 8 seeds, and Disco −$131.4K.
    - T4 is as inframarginal as the streak (91–96%). In a crash it paid 59–66% of its MBRN to positions that were liquidated later.
    - Ship it only if SF-1 passes all four bars (§8):
      1. Disco net is at least the MBRN paid, at the owner's crash-year weight, for each asset's Disco.
      2. Farm share is at most 10% at MBRN $5.
      3. Crash bad debt is no higher than with no points. This bar is expected to fail under the current response model.
      4. MBRN paid per liquidated position avoided is no more than the borrower loss avoided.
  - **Guard:** a pre-committed auto-deleverage. It is the only lever with a large mechanical effect.
    - As published, borrower liquidation loss plus guard cost falls 62–84%.
    - Under the spec's oracle-priced keeper pay plus L1 gas, liquidated positions fall only 6–21% (default-on). Borrower loss plus guard cost still falls 46–69%, because guard fires shrink the liquidations that still happen: liquidation volume −57% to −80%. This assumes keepers take only the bonus they need.
    - It costs the owner most of the 1% liquidation fee.
- **O2 verdict.**
  - **Streak:**
    - It fails the user prong, since the pay is inframarginal.
    - Its tenure multiplier is a boost.
    - It fails the protocol prong under the §8 bar in every tested row, because no row's Disco gain covers its MBRN. The sign of its bad-debt effect, though, depends on behaviour.
  - **De-risk Credit:** not a boost. Its protocol benefit is unproven, and its proxy fails.
  - **The exchange rate.** "Disco gets 20%" (R19) means $5 of new interest is needed per $1 of new bad debt just to keep the Disco whole. R16's "spend while profitable" adds the MBRN spent on top of that.

## 2. Premise check

| # | Claim (proposal) | Grade | Evidence |
|---|---|---|---|
| P1 | "Borrower points today mostly reward showing up" | **Does not hold; the reality is worse** | (1) Both machines pay only debt retired across a volatility window (MAIN `PointsSystemV2.sol:338-380`, v1 `PointsSystem.sol:795-805`), so holding debt earns 0. (2) The machine also pays for liquidations: `_closePositionFully` sets `exists=false` but never clears `owner` (CII `Cdp.sol:2432-2482`; MAIN `:2588`); `position()` still returns that owner (CII `:4307-4321`; MAIN `:5053-5066`); and `_settle` credits `initialDebt − currentDebt` whenever owner ≠ 0 (MAIN `PointsSystemV2.sol:373-380`). The comment "a deleted position reads owner 0" is only true of MockCdp (`test/PointsSystem.t.sol:37, :642`). (3) A 1-wei repay arms any position's window (CII `Cdp.sol:2026-2034`). (4) Sim D: liquidations are 0–1.6% of the weight when arming is organic, and 50–75% if liquidated borrowers arm their own windows. Sim I: cycling takes 70–75% of the bucket. |
| P2 | "This flips moral hazard: reward only from staying safe" | **Does not hold** | (1) The forfeit is 0.2–4.6% of the liquidation loss per event (G), and 20–700× smaller than the 0.95–4.7% of debt a liquidation already costs (asis_build A). (2) A per-$-day weight pays borrowers to add debt inside the line. The lever-up variants raise liquidated positions by 28–36% and crash bad debt by $99–213K at high/$5 (K). (3) The line causes bunching: debt in the 1pp just inside it rises from 5.2% to 20–54%, and the worst one-day exit from 44% to 79% (E, E2). |
| P3 | "Buffer: below borrow LTV minus a margin, never entering the cure window" | **Holds with caveat** | (1) Borrow LTV = maxLTV − 3pp (MAIN `Constants.sol:39`). (2) The cure window, i.e. the delay band, sits above the liquidation line (CII `LiquidationEngine.sol:2284-2289`), so "never entering" adds nothing beyond the buffer test. (3) Entering the band writes nothing on chain. A timer exists only if a keeper calls `liquidate` (`hasArmedTimer` CII LE `:761`), and stale timers are cleared after 2× the delay (`:1379-1383`). (4) Sim F: 27–37% of band visits are never armed, and 56–57% of out-of-buffer episodes last less than a day. |
| P4 | "Tenure multiplier, same shape as curator tenure" | **Does not hold** | (1) The curator weight is a whole-year step: 1.2 throughout year 1, then 1.47, 1.73 and 2.0 (MAIN `lib/CuratorTenure.sol:31-36`). (2) Inside a fixed R9 bucket it is zero-sum and has exactly no effect for the first 12 months. (3) T3's risk outcomes equal T2's by construction. The sim's response function ignores tenure and gives T3 the same points value as T2 (`streak_sim.py:264-304`; V_T3 = V_T2 = 0.384%), so the sim can't say whether tenure changes behaviour. (4) It is a time-weighted boost; see §7. |
| P5 | "Vest per position and wallet, so close-and-reopen doesn't keep a clean record" | **Does not hold** | (1) Closing before trouble means repaying, which is the de-risking R13f pays for. (2) Per-position records let a borrower isolate the forfeit. A safe/risky split keeps 21–28× the points at the same liquidation loss in calm markets, and doubles crash liquidation volume (J). (3) `CuratorVestingLedger` is keyed by address only (MAIN `:108`). |
| W1 | "Insurance already proved this works" (no-claims bonuses) | **Holds with caveat** | (1) Most of the drop in claims comes from selection and claim suppression. Abbring–Chiappori–Pinquet 2003 find no moral hazard (https://ideas.repec.org/a/tpr/jeurec/v1y2003i4p767-820.html); Dionne et al. 2013 find an effect only for drivers with under 15 years' experience (https://www.cirrelt.ca/DocumentsTravail/CIRRELT-2010-40.pdf). (2) Telematics is where behaviour measurably changes, because it pays on observed driving: Jin & Vasserman (https://www.nber.org/papers/w29096), Soleymanian et al. 2019 (https://econpapers.repec.org/RePEc:inm:ormksc:v:38:y:2019:i:1:p:21-43). LTV is observable, so pay on the observed act, not on "no liquidation yet". |
| W2 | "55–70% of liquidated Aave borrowers never come back" | **Does not hold** | (1) No source found. (2) Gadzinski & Liuzzi 2025 (25,798 Aave liquidations) find that liquidated users keep transacting (https://ideas.repec.org/a/eee/ecolet/v255y2025ics016517652500374x.html). (3) Bank of Canada SAP 2026-13 finds that volume recovered after the August 2024 wave (https://www.bankofcanada.ca/wp-content/uploads/2026/04/sap2026-13.pdf). (4) Probable origin: LOCKDROP's "55–70% leaves within 30 days" of unlocked lockdrop capital (`docs/LOCKDROP-V2-DESIGN.md:45, :108, :557`), which describes a different population. (5) The streak sim itself assumes 100% non-return (no re-entry); see the evidence caveat. |
| W3 | "A safer book lets curators run higher caps and leaves less bad debt for junior" | **Holds only if the book gets safer** | (1) Under R1, Disco stakers are the risk curators (`docs/CURATOR-POINTS-ACQUISITION-PLAN.md:16`), and they vote caps with time-committed MBRN in each asset's Disco (CII `DiscoCapVoting.sol:48-69`). So "curators run higher caps" is the right mechanism. (2) Bad debt is per asset. It hits the reserve first (deploy default 0%), then that asset's Disco, then junior (`specs/BAD_DEBT_WATERFALL.md:69-100, :168`). Junior gains only after the Disco does. (3) Whether the streak makes the book safer depends on how borrowers respond. T1/T2 raised crash bad debt at med/$1 (8 of 8 seeds). The K=3 proxy at high/$5 lowered it (8 of 8) (§4). |
| W4 | "Rewards process, not P&L" (Sierra) | **Does not hold** | (1) Pause and forfeit fire on outcomes. Price explains 84% of the health-factor decline before a liquidation (BoC, above). (2) Pay depends on when the position is sampled. On the same price path, a borrower who checkpoints every 30 days earns 0.84× / 0.59× / 0.43× what a daily checkpointer earns at LTV 0.50 / 0.60 / 0.65 (`fairness_sim.py`). (3) "Sierra" appears nowhere in MAIN, CII or V1. |
| G1 | Goal: "fewer liquidations" | **Wrong metric** | Liquidations are how the book de-risks, and fewer liquidations does not mean less bad debt (W3, §4). Measure bad debt and borrower liquidation loss per $ of debt instead. |
| G2 | Goal: "longer borrower tenure" | **Conflicts with R13f; consistent with R12** | R13f limits the bucket to risk reduction and set retention weights aside (`docs/POINTS-ALLOCATION-RESEARCH.md:241`). R12 judges borrower pay on "ownership (as Hyperliquid did)" (`docs/CURATOR-POINTS-ACQUISITION-PLAN.md:27`). Which one governs is an owner call (BS-13). |
| Q2 | Premise: "streaks versus acquisition" | **Does not hold** | No borrower acquisition bucket exists. The 50K acquisition bucket is lender-side and fires only after recalls fail (plan R14, `:29`). |
| Q5 | Premise: "the $2k minimum debt" | **Does not hold** | (1) Cdp `debtMinimum` is 20e18 (MAIN `script/DeployFullSystem.s.sol:192, :441`; CII `:200, :407`; the library default is 100e18 at `contracts/lib/DeploymentDefaults.sol:51`). (2) $2k is the liquidation engine's partial-liquidation chunk floor (MAIN Deploy `:486`; CII `:452`), and also a V1 test fixture (`contracts/cdp/src/testing/integration_tests.rs:1828`). |
| P9 | Implicit: the book this design targets | **Mismatch** | (1) MAIN launch collateral is two live yield-bearing stables, sUSDS and scrvUSD. syrupUSDC is listed with a supply cap of 0 until its decimals gate clears (Deploy `:248`). All are bootstrap LTV 86–88%, 96% cap, no-delay class (Deploy `:213-271`; `Collateral.sol:424-426`). When the Disco pool is below its 1,000 MBRN floor, the line falls back from the cap to the bootstrap LTV (Deploy `:243`; `Constants.sol:275`), gliding at most 5pp per 14 days (`Constants.sol:221, :248`). WETH is a placeholder (Deploy `:208-212`). (2) No-delay assets have no cure window. (3) VolatilityTracker opens about 0 windows a year on stables (sim W), so today's machine has almost no organic base at launch. (4) A fixed margin sits 53–58σ from the line for stables against about 2.9σ for WETH (asis_build D), so it pays carry loopers for being safe by default. |

## 3. Scored comparison of the three builds

The lens scores and fatal counts (in brackets) are as each reviewer reported them. The lens outputs don't record which way the scale runs, and the means (3.9–4.25) don't separate the designs. The verdicts rest on the fatal-flaw table and §4, not on the scores.

| Design | Adversary | Economics | Engineering | User | Mean | Fatal flaws: raw / distinct / unfixed / unproven | Verdict |
|---|---|---|---|---|---|---|---|
| **A. Literal streak**, account-wrapped (SS-L) | 4 (2) | 4 (1) | 4 (2) | 4 (1) | 4.0 | 6 / 4 / 0 / 1 (A4) | **Reject.** 81–98% inframarginal, forfeit 0.2–4.6% of loss, bunching (E), tenure boost (§7) |
| **B. Hardened**: σ-distance interest streak (Leg A) + seasoned de-risk credit (Leg B), checked against LE counters | 3.5 (2) | 4 (2) | 4 (1) | 4 (1) | 3.9 | 6 / 4 / 1 (B1) / 1 (B2) | **Drop Leg A** because of B1 and inframarginality (T2 81–98%, K=3 proxy 65–86%). Graft Leg B's LE counter and its liquidation exclusion |
| **C. Pre-committed Guard + co-pay** | 4 (2) | 4 (2) | 4 (2) | 5 (1) | 4.25 | 7 / 4 / 0 once the co-pay weight is replaced | **Keep the Guard as a product.** Replace the co-pay weight (§5) |

| Fatal flaw | Lenses | Fixable? |
|---|---|---|
| A1. The safety test uses *uncovered* debt, but liquidation uses *total* debt. A WETH position at LTV 0.79 with ≥8.9% coverage reads SAFE, and liquidations that only recall venue CDT never register as a seizure. | Adv, Eng | Yes: test on total debt, and treat any debt or coverage drop the account did not cause as a seizure. |
| A2. Dressing: `Cdp.deposit` has no msg.sender authorisation (CII `Cdp.sol:1477-1505`), and observations run *after* the forwarded call. So flash-deposit → checkpoint → withdraw marks the interval SAFE. | Adv, User | Yes, inside the account: judge each interval on the amounts stored at its start. |
| A3. The forfeit can be escaped. Detection is lazy, and neither unclaimed closed epochs nor `release()` trigger an observation. | Eng (majors from all lenses) | Yes |
| A4. Fails the O2 protocol test under the tested response. T1 crash bad debt is +$57.7K (+96%), and Disco net −$54.6K against $55K of MBRN paid. T1 saves 0 positions in a crash at any bucket size (H). Break-even is at about 19% crash years. All of the increase comes from levered borrowers whose cure trigger the response lowers (`critic/baddebt_decomp.py`). | Econ | **Unproven.** It depends on behaviour assumptions (§4) |
| B1. Leg A's sample can be dressed in one transaction, because deposit and withdraw fire no hook. Fixing that needs a Cdp hook, and Cdp is 57,070 B against the 24,576 B limit (`audit/size-baseline.txt:14`). | Adv, Eng | **No** |
| B2. Leg A's crash bad debt. At med/$1 it is +$63.5K (T2) and +$65.6K (K=3 σ-ramp proxy), positive in 8 of 8 seeds. At high/$5, T2 is +$50.0K (positive in only 6 of 8), and the K=3 proxy is −$50.6K (lower in 8 of 8; −34.9 liquidated positions; +$139K interest). | Econ | **Unproven.** It depends on behaviour (§4). Even the K=3 high row's Disco gain (+$41.7K normal / +$78.4K crash) is below the roughly $300K a year of MBRN it pays |
| B3. Leg B can be cycled for free. Covered debt pays 0 (CII `Cdp.sol:5073-5098`), and the seasoning bank re-ages repaid dollars. A $1M farm takes 88–93% of Leg B. | Adv, Econ | Yes: cap at uncovered debt, gate on LTV, net re-borrows over a rolling window, no bank. |
| B4. Leg B seasoning stops while S=0, so positions at 0.72–0.80 never season. That excludes exactly the borrowers R13f targets. | User | Yes |
| C1. The "2.92% wash floor" is fictional. An owner can keep their own guard at bonus 0, and in-kind payment has no AMM leg. A one-transaction loop takes 88–99% of the bucket for $180–1,800 of gas, and a W-sitter takes 51–84%. | Adv, Econ, Eng | Yes: §5 price attribution at genesis, uncovered-only, persistence. |
| C2. The co-pay is inframarginal and leans toward risk. 62–72% goes to the levered cohort, worth 5.4–5.6% of their debt a year, which is more than their 4% interest. Careful borrowers get 0–0.2%. | Econ | Yes: under attribution, positions never at or below W earn 0. |
| C3. Two defences can't be observed on chain: the time-averaged collateral cap and the Dutch-auction clock. "Harden later" is impossible with immutable wiring. | Eng | Yes: ship attribution at genesis, and use an LTV-indexed bonus. |
| C4. Per-epoch unfairness: 79–89% of guard cost lands in epochs where the bucket covers under 50% of it. | User | Yes: the credit stops being a co-pay of cost. |

## 4. Monte Carlo

**Setup.**
- Book: 500 positions, $20M, 365 days in 4-hour steps, 8 seeds (4 antithetic pairs), normal and crash regimes.
- Assets: ETH-like (σ 70%, jumps), BTC-like (σ 55%, correlation 0.8), and a yield-dollar (σ 2%, maxLTV 0.88). Crash regime: ETH falls about 39% over 2 days, then runs at 1.6× volatility for 30 days.
- VolatilityTracker is replicated from CII `VolatilityTracker.sol:112-134, :270-397`.
- Liquidation follows the code: 4% band, 8h delay, timer armed only by a keeper (P_ARM 0.5 per 4h, assumed), restore-to-B partial liquidations, $2k chunk floor.
- Borrower types, all assumed. Careful borrowers check every 8h, average every 24h, levered every 48h; passive borrowers never check (`streak_sim.py:102-107`).
- A fully liquidated position never re-enters, and no new borrowers arrive.
- Response elasticity κ = 0.1 / 0.3 / 1.0 pp of LTV per unit of (points $ / carry).

**Treatments.**
- T0: today's machine.
- T1: literal streak, fixed margin.
- T2: σ-scaled line (ETH line ≈ 0.66).
- T3: T2 plus tenure. Identical to T2 by construction (P4).
- T4: action credit for cures while LTV is above the T2 line, netted per epoch, never paid for a liquidation. It has no attribution and no persistence. Its response shortens monitoring and pulls cure triggers toward the line; targets don't move.
- T1u / T2u: as T1 / T2, plus borrowers already inside the line lever up toward it.
- K=3 proxy: the σ-ramp attractor for hardened Leg A. Line at K=3σ, with a 15% σ floor for stables (`hardened_t2k3.py`).

**Baseline, no borrower points** (mean of 8 seeds)

| Regime | ETH return / max drawdown | ETH windows/yr | Liquidated positions | Liquidation volume | Bad debt | Interest | Disco 20% | Owner liquidation fee | Borrower liquidation loss |
|---|---|---|---|---|---|---|---|---|---|
| normal | −19% / −44% | 132 | 136.5 | $6.19M | $97 | $567K | $113K | $61.8K | $323K |
| crash | −51% / −64% | 151 | 221.9 | $9.43M | $60.4K | $452K | $90K | $89.0K | $618K |

**Effect against no points.**
- Disco net = 20% × Δinterest − Δbad debt, because the Disco is first loss after a 0% reserve.
- Each cell reads normal / crash. The first block is med/$1/5K, with points paid of about $53–61K a year. At high/$5, points paid are about $255–300K a year.
- **Paid to never-liquidated:** the share of points paid to positions liquidated in neither run.
- **Inframarginal:** the share paid to borrowers who qualified anyway.
- **Paid to later-liquidated:** the share paid to positions liquidated in the treatment run.
- **Break-even:** the crash-year share at which Disco net = 0.
- **Crash seeds:** the number of the 8 crash seeds in which bad debt rose. n/c = not checked; n/r = not reported by that script.

| T | ΔLiquidated positions | ΔBad debt | Disco net | Paid to never-liquidated | Inframarginal | Paid to later-liquidated | Break-even crash share | Crash seeds ΔBad > 0 |
|---|---|---|---|---|---|---|---|---|
| T0 | −0.8% / −6.5% | +$0.1K / −$0.4K | −$9.5K / −$10.2K | 98% / 88% | 27% / 45% | 1% / 6% | never positive | n/c |
| T1 | −2.3% / 0.0% | +$0.2K / **+$57.7K** | +$12.7K / **−$54.6K** | 91% / 81% | 95% / 97% | 9% / 19% | 19% | 8 of 8 |
| T2 (T3 identical) | −9.3% / −0.7% | +$0.1K / **+$63.5K** | +$20.4K / **−$56.7K** | 94% / 82% | 93% / 98% | 4% / 17% | 27% | 8 of 8 |
| T2u | −9.2% / +0.2% | +$0.1K / +$67.9K | +$22.3K / −$60.4K | 94% / 79% | 94% / 98% | 4% / 19% | 27% | n/c |
| T4 | −1.1% / −5.1% | +$0.5K / +$29.3K | +$6.8K / −$21.2K | 66% / 16% | 96% / 94% | 31% / 66% | 24% | 4 of 8 (seeds 2 and 6, +$116K and +$96K, carry the mean) |
| K=3 proxy | −9.5% / −4.6% | +$0.1K / +$65.6K | +$23.8K / −$54.0K | n/r | 85% / 86% | n/r | 31% | 8 of 8 |
| *high/$5:* | | | | | | | | |
| T1 | −2.7% / 0.0% | +$0.5K / +$92.2K | +$18.4K / −$87.6K | 89% / 82% | 89% / 91% | 10% / 18% | 17% | n/c |
| T2 | −41.7% / −0.8% | −$0.1K / +$50.0K | +$41.8K / −$37.1K | 82% / 79% | 81% / 95% | 8% / 20% | 53% | 6 of 8 |
| T4 | −32.4% / −14.6% | −$0.1K / **+$156.2K** | +$54.0K / **−$131.4K** | 42% / 15% | 91% / 92% | 30% / 59% | 29% | 8 of 8 |
| T1u | **+31.0% / +35.8%** | +$0.4K / **+$212.8K** | +$53.9K / −$208.7K | 80% / 76% | 91% / 90% | 19% / 24% | 21% | n/c |
| K=3 proxy | −73.6% / −15.7% | −$0.1K / **−$50.6K** | +$41.7K / **+$78.4K** | n/r | 65% / 73% | n/r | never negative | 0 of 8 |

At low/$0.25, where borrowers barely respond, crash ΔBad is −$18 (T1) and −$31 (T2). So the effect needs a behaviour change; it is not mechanical.

**Other sections of the streak sim**

| Section | Result |
|---|---|
| R. Robustness (crash, med/$1) | Bad debt against no points, with every cure forced to repay: T1 +75%, T2 +71%, T4 +45%. With every cure forced to deposit: T1 +136%, T2 +147%, T4 +67%. T1 and T2 are above baseline in 8 of 8 seeds. |
| Crash mechanism (critic decomposition, med/$1) | All of T1's +$57.7K comes from levered borrowers whose cure trigger the response lowers. For T2, +$65.4K comes from that group, and −$1.9K from average borrowers. Debt outstanding at the crash hour is +9.4% (T1) / +13.2% (T2) / +6.0% (T4) in total, but levered debt is +88% / +108% / +50%. Bad debt per $ of debt at the crash goes from 32bp to 57bp (T1), 58bp (T2) and 45bp (T4). 18–23% of the T1/T2 increase comes from borrowers who were fully liquidated before the crash in the no-points run and, in this sim, never return. |
| H. Bucket size (2.5K / 5K / 10K) | Spend scales with the bucket, but the "paid to never-liquidated" share stays at 90–95% (normal) and 81–82% (crash). T1 avoids 0.0 liquidated positions in a crash at every size. |
| I. Farms | T0 window cycle: a $1M farm takes 70–75% of the bucket (4.3–4.5% a year at $1, 21–23% at $5); $5M takes 92–93%. T2 riskless covered stable farm at 50% LTV (zero rate): $5M takes 21–24%, $20M takes 51–56%. T3 adds 1–2pp. T4: nothing to farm in this model. The §5.5 vectors added by the critic are not simulated. |
| J. Sybil split | Points at $1, for a single position / same-wallet split / two-wallet split: normal $21 / $441 / $584; crash $14 / $8 / $32. Liquidation volume, single → split: normal $153K → $151K, crash $129K → $252K. |
| E / E2. Bunching | Debt in the 1pp just inside the line: none 5.2%, T1 med 9.3%, T1 high 20.3%, T2 high 21.3%, T1u high 54.1%. The bins from 0 to +5pp above the line empty out. Largest one-day exit from the buffer: 44% with no points, 47–50% under T1, 79% under T1u high. |
| G. Forfeit | Average forfeit is $1–40 per liquidation, against an average loss of $458–1,200: 0.2–4.6%. |
| F. Observability | 63–73% of band visits get a timer armed. 56–57% of out-of-buffer episodes last under one day. |
| D. T0 exposure | The deploy wires v1 with a borrower class of 100K/3 per epoch (MAIN `PointsSystem.sol:213, :221`; Deploy `:503`), so every T0 leak is 6.7× larger than at V2's 5K. |

**Guard sim** (`guard_sim.py`; 400 positions, ETH only, hourly steps, 6 seeds). It runs on a different world from the streak sim, so compare the two directionally only.

| Variant (default-on unless noted) | Normal: liquidated positions | Crash: liquidated positions | Crash bad debt | Borrower loss + guard cost (normal / crash) |
|---|---|---|---|---|
| No guard | 138.5 | 235.3 | $36.9K | $533K / $779K |
| As published (keeper always fires, paid at spot) | 35.2 (−75%) | 99.5 (−58%) | $8.1K (−78%) | −68% / −62% |
| 100% adoption, as published | 0 | 33.7 | $442 | −84% / −83% |
| 100% adoption, as published, 2% bonus | 0 | 33.7 | $404 | −54% / −58% |
| Voluntary, careful + average borrowers only | 130.3 | 144.7 | $25.4K | −0% / −23% |
| Levered borrowers keep the default only 20% of the time | 86.2 | 139.8 | | −31% / −36% |
| Spec pricing (oracle in kind), 0.5% max bonus, no gas | 48.5 (−65%) | 200.7 (−15%) | $27.4K (−26%) | −74% / −53% |
| Spec pricing + L1 gas, 0.5% max bonus | 130.7 (−6%) | 214.7 (−9%) | $28.2K (−24%) | −64% / −46% |
| Spec pricing + L1 gas, 2% max bonus | 122.0 (−12%) | 195.7 (−17%) | $12.4K (−66%) | −69% / −57% |
| Spec pricing + L1 gas, 5% max bonus | 113.3 (−18%) | 186.7 (−21%) | $8.8K (−76%) | −68% / −59% |
| Spec pricing, no gas (L2-like), 2% max bonus | 41.7 (−70%) | 163.5 (−31%) | $10.7K (−71%) | −74% / −61% |

Notes on the spec-pricing rows:
- **Cost basis.** Borrower cost assumes the keeper is paid exactly the bonus it needs, as with competitive bidding. A stepped ramp pays at least that, so these figures are lower bounds on cost (`critic/guard_net_spec.py`).
- **Why liquidated positions barely fall.** Guard fires shrink the liquidations rather than prevent them: liquidation volume falls 57–80% with L1 gas (`critic/guard_net_components.py`).
- **Per cohort.** Every cohort's net falls, except careful borrowers in the crash at a 0.5% cap (+1% on a $1.9K base).

**Guard ledger.** These are the Guard's protocol figures against no guard, default-on, per $20M of book:
- The owner's liquidation fee falls by $80–93K a year as published, and by $71–89K under spec pricing plus L1 gas.
- The total ledger is −$77K to −$97K a year as published.
- The Disco comes out at −$3.2K (normal) and +$26.2K (crash) as published, and at +$6.2K in the crash under spec pricing.

**What dominates.**
1. **Inframarginal spend dominates every streak variant.** 69–95% of the pay goes to positions that were never liquidated, and 81–98% to borrowers who qualified anyway. The K=3 proxy is 65–86% inframarginal. The share doesn't move with bucket size (H). T4, the credit's proxy, is just as inframarginal (91–96%). At $1, the bucket is worth 0.07–1.6% of debt a year, too little to change borrower behaviour. For at-risk borrowers, the Guard itself is worth 4–28% of debt a year.
2. **The sign of crash bad debt depends on how borrowers respond.**
   - Responses that move cure triggers raised it: T1, T2 and T4 at med/$1, in 8, 8 and 4 of 8 seeds, and under both forced cure methods. Defending the line keeps levered debt, monitored every 48h, alive into the 2-day gap.
   - A response that moves target LTV deep enough (the K=3 proxy at high/$5) lowered it in 8 of 8 seeds.
   - This sim's mechanism is isolated (critic decomposition above). It has not been re-run with re-entry, new borrowers, or monitoring that reacts during the crash (SF-4).
3. **A farm takes the bucket whenever the weight has no real cost behind it.** The T0 cycle takes 70–75%, the covered streak farm 21–58%, and a self-keeping guard co-pay 50–99%. Only weights tied to a real, price-driven action (T4, §5) resisted the farms that were simulated.
4. **The only large effect is the Guard, and it depends on keeper economics, not points.** On L1, keeper pay at the oracle price cuts the drop in liquidated positions to 6–21%. Borrower loss plus guard cost still falls 46–69% (default-on) if keepers take only the bonus they need.

## 5. Candidate design: De-risk Credit, plus the Guard as product

The recommendation is to leave the borrower 5K unminted at launch (BS-3). This section specifies the only credit worth simulating (SF-1). It ships only if every SF-1 bar passes.

| Component | Grafted from | Why |
|---|---|---|
| Pay per action, liquid, no multiplier, no time weight | Guard design, T4 | The only weights in the sims with no simulated farm and no O2 boost |
| Price attribution. The snapshot is taken with LTV at or below W, and freezes W_S. Credit is paid on `min(L_pre, L_price-only)`, with per-asset max(snapshot, pre-action) amounts | Guard design, required at genesis (Adv, Eng); critic pass | Kills one-transaction loops, withdraw ping-pong, flash dressing, collateral swaps and line-cut excursions without any Cdp hook |
| Cap at uncovered debt retired | SS-L, hardened | Kills the zero-rate covered-debt farms |
| Cap on MBRN per $ of weight; the excess is left unminted | Critic pass | Stops one actor from taking a thin epoch |
| LiquidationEngine monotone liquidation counter | Hardened | MAIN removed `statAt` (MAIN LE `:1015`). One primitive fixes T0 and voids pending credit |
| 14-day persistence; voided credit is left unminted | Adversary fix + SS-L forfeit rule | Stops same-owner re-borrow cycling. It does not stop re-levering by a mid-window withdraw, on a sibling wallet, or on a new position touched once (§5.5). Nobody is paid when someone else is liquidated |
| Guard (opt-in auto-deleverage) | Guard design | The only large mechanical effect |
| **Dropped:** $-day state pay, σ line, tenure, forfeit of earned points, the VolatilityTracker gate, the seasoning bank, co-pay on cost | | Each has an unfixed fatal flaw or no measured value |

**5.1 Safety definition.**
- Lines, all read from the **live** line: the value-weighted `Collateral.currentMaxLTV(asset)`, after `pokeLtv` (MAIN `Collateral.sol:556, :608`). Not the cached `positionCollateral.avgMaxLtv`, which liquidation refreshes before it judges (MAIN `Cdp.sol:2292`).
  - M = live maxLTV.
  - B = M − 3pp, the borrow LTV.
  - W = M − 8pp, the watch line. For WETH at 0.80: W = 0.72, B = 0.77.
- **The live line moves for reasons other than price.** Its target is the Disco vote (`discoOracle.queryAverageLTV`), with `temp_ltv` as the fallback (MAIN `Collateral.sol:523-540`). It glides up to 5pp per 14 days (`Constants.sol:221, :248`). On the launch stables it falls from the 96% cap to the 88% bootstrap LTV when the Disco pool drops below its floor (Deploy `:243`; `Constants.sol:275`). A line cut puts snapshotted positions above W with no price move.
- Snapshot S = (debt D_S, per-asset amounts a_S,i, and W_S = W at that moment).
  - It is taken at any router touch, or by a permissionless `checkpoint(id)`, while L ≤ W.
  - It must be at least 1 block old when used.
- L_price-only = cp × D_S / Σ max(a_S,i, a_pre,i) × P_i,now.
  - This is "your LTV now if your debt hadn't changed and you had kept at least your snapshot collateral".
  - Taking the larger amount per asset means a withdrawal, or a swap into another asset after the snapshot, can only lower it.
  - The snapshot price doesn't enter, so a third party re-snapshotting can't hurt anyone.
- L_attr = min(L_pre, L_price-only), measured against the floor W* = max(W_S, W_now). Only price-driven excursions above W count. A position opened above W has no snapshot and earns 0. Whether line cuts should earn instead is an owner decision (BS-16).
- No σ in the reward. Attribution already separates the assets: stables rarely drift 8pp, while ETH often does. On the stable-only launch book, though, price excursions almost never happen, so epochs may be nearly empty (§5.5).

**5.2 Accrual and tenure.**
- w = V_pre × max(0, min(L_attr, B) − max(L_post, W*)), capped at cp × uncovered debt retired.
- V_pre × ΔL equals the repay-equivalent debt for both repays and guard fires.
- Only repays executed through the router earn. A guard fire is one such repay plus a withdraw.
- Deposit-only de-risking earns 0. A withdraw fires no hook, so deposit credit can't be made wash-proof. Disclose this.
- Weight is written at action time into the epoch in which it matures (action + 14 days). R9 still holds (a fixed bucket, a floating per-point price), with one exception. MBRN per $ of weight is capped at a ceiling set from SF-1, and budget above the ceiling is left unminted.
- **No tenure, multiplier or vesting.** Points are liquid once final (research `:205-211`, D-5 at `:227`).

**5.3 Pause, break, forfeit.**
- There is no streak, so nothing pauses or breaks.
- Pending credit (the 14 days after the action) is cut pro rata by:
  - **(a) A rise in the owner's principal** above its post-action level. Principal means debt net of growth in `total_interest_accrued`.
    - For the credited position, `finalize` re-reads `positionDebt` and `position()`. Both are views; no Cdp bytes are needed (MAIN `Cdp.sol:5053-5069`). The accrual total only grows (`:6019`).
    - `finalize` re-reads rather than trusting the hook, for three reasons. The V2 hook reports debt *before* the action and *including* interest (`Cdp.sol:1969, :2112`). It can't tell a borrow from a repay. And anyone can fire it with a 1-wei repay, because there is no `msg.sender` check (`:2073-2112`).
    - Re-borrows on the owner's other positions are netted through the hook's `positionOwner` argument (MAIN `PointsSystemV2.sol:338-343`). A borrow there is seen only at that position's next hook. That includes a closed-and-reopened position, so a new position touched once before `finalize` is missed.
  - **(b) A liquidation of that position**, via the LE counter, with s = dLiq / (dLiq + debt after).
  - **(c) A fall at `finalize` in that position's collateral amounts** below the post-action amounts: a re-lever by withdrawal. A withdraw-and-restore inside the window isn't seen.
- Voided weight leaves `bucketWeight` unchanged and is never minted, so nobody gains from someone else's liquidation.
- Final credit is never clawed back. No oracle-fault carve-out is needed: at most 14 days of pending credit is at stake.

**5.4 Observability.**
- On chain, exactly:
  - every credited action, measured atomically in one transaction (`positionCollateral` before and after, `positionDebt`, `positionCoverage` at MAIN `Cdp.sol:5926`);
  - snapshots, including W_S;
  - principal and collateral at `finalize`, through views;
  - re-borrows on the owner's other positions, through the existing hook (MAIN `Cdp.sol:1969`). These are lagged by one action and include interest, so they are netted;
  - liquidations, through the new LE counter.
- Needs a keeper: nothing for the credit. Guard fires need paid keepers (§5.9).
- Not observed, by design: unrouted direct repays, deposits, withdraw-and-restore inside a window, sibling wallets, and band visits.
- If the oracle is unsafe, the router reverts and no credit is paid.

**5.5 Gaming defences.**

| Vector | Defence | Residual |
|---|---|---|
| Borrow and then fire in one transaction; repay then re-borrow | Attribution (snapshot at or below W, ≥1 block old) + pending void on any owner-level rise in principal, read at `finalize` | Re-borrowing on a sibling wallet, or on a new position touched only once before `finalize`. Without principal netting, voids would fire on interest alone, or on a third party's 1-wei repay |
| W-sitter cycling, including keeping your own guard at bonus 0 | Attribution + uncovered-only + 14-day persistence + the `finalize` collateral check | Real carry cost. An uncovered W-sitter took 8% of the bucket at $1 *before* persistence (adversary sim). Re-levering by a mid-window withdraw-and-restore, or on a sibling wallet, is unseen |
| Re-lever by withdrawal after the price rises (a withdraw fires no hook) | `finalize` voids pro rata on any fall in collateral below the post-action amounts | A withdraw-and-restore inside the window. Not simulated (SF-1) |
| Collateral swap after the snapshot: deposit a low-volatility asset, withdraw ETH, sit at B on the low-vol asset, and keep an option on ETH falls | Per-asset max(a_S,i, a_pre,i) in L_price-only, so the swap raises the denominator | Applies once two same-class assets with different volatility are listed. Not simulated (SF-1) |
| Governance line cut. A Disco voter who borrows votes M down, or unstakes below the 1,000 MBRN floor, repays, then reverses | Measure against W* = max(W_S, W_now), so line cuts don't earn (BS-16) | If the owner wants line cuts to earn, this farm is open, and on the stable launch book it is nearly the only way to earn. Not simulated (SF-1, SF-2) |
| Thin-epoch capture. On the stable launch book almost no price excursions happen, so one actor's weight takes the whole 5K | Cap on MBRN per $ of weight; the excess is left unminted | The level of the ceiling (SF-1) |
| Zero-rate covered-debt cycling (CS-1) | Cap at uncovered debt retired | None |
| Withdraw ping-pong; flash-dressing the snapshot | `min()` with L_price-only; per-asset max amounts; inflating the snapshot only lowers the credit | None |
| Liquidation counted as retirement | Only router actions credit; the LE counter voids pending credit | Liquidations after the 14 days. T4 paid 59–66% of its crash MBRN to positions liquidated later in the run |
| Bounty for pushing a rival into liquidation | Voided weight is unminted, not redistributed | None |
| Sybil split across wallets | Weight is linear in V; each wallet needs its own snapshot and its own price drift | No gain from splitting, except escaping per-owner re-borrow netting |
| Waiting above W rather than acting below it | W is 8pp under the line (about a 10% ETH drop from liquidation) | Pre-emptive de-risking below W earns 0. Accepted. |
| Thin-asset TWAP push | `getPrice` is a TWAP of at least 1h (MAIN `Oracle.sol:181`), and `isPriceSafe` is required | Turn credit off for thin assets |
| Dust | Linear weight; minimum action size; per-$ cap | Regressive on L1 gas. In thin epochs, see above |

**5.6 Bucket split.**
- **Borrower 5K: leave it unminted at launch (BS-3).** If SF-1 later passes every bar (§8), point the creditor at the router through the timelock (§5.7).
- Streak 0%. Tenure 0. The volatility-window weight is retired.
- Move the Borrower-class affiliate leg out of the bucket (MAIN `PointsSystemV2.sol:280-282`). It pays frontends, not borrowers.
- Don't enlarge the bucket (R9, R16).

**5.7 Contract surface.** No Cdp bytes are needed; principal and interest are read through the existing views.
1. **LiquidationEngine (MAIN, 21,997 B):** add `liquidatedDebtOf[_timerKey]`, a monotone counter written once per outcome. It must include step-1.5 venue-recall drains, with no double count at the step-8 recompute. Estimated +150–300 B. Not compiled.
2. **DeRiskRouter / Guard periphery:**
   - Functions: `checkpoint`, `repayAndCredit`, `fire`, `finalize`.
   - Credit is restricted to the owner or the owner's guard.
   - Each version is immutable, and so are its constants (W offset, persistence, minimum action, per-$ cap).
3. **PointsSystemV2 successor, before deploy:**
   - Replace `:338-380` with `creditDeRisk(owner, positionId, w)`, gated to a set-once creditor. Re-pointing it goes through the house 14d+2d timelock, so routers can be versioned and the credit can stay off at launch.
   - `onDebtAction` becomes an O(1) per-owner debt-change recorder. Drop `observeMany` and the `volTracker` requirement.
4. **Wiring:**
   - Swap the successor into the one-shot setters before launch (F-9; MAIN `Cdp.sol:1101-1106`, Deploy `:801-807`).
   - Register it in `selector-conformance.json`, `size-baseline.txt` and `_assertConformance`.

**5.8 Fix to the existing machine (mandatory under any decision).**
- **Preferred:** make the F-9 swap a hard launch gate. The window machine then disappears with V2's replacement weight.
- **If v1 ships:** patch v1 `_settle` (`PointsSystem.sol:795-805`) and V2 `_settle` (`:373-380`):
  - subtract the LE counter delta;
  - pay 0 when the collateral list is empty or frozen (a stopgap for full liquidations only);
  - cap at uncovered principal;
  - net re-borrows per owner over a rolling 2-epoch window.
- Add negative controls against the **real** Cdp and LE (§8). MockCdp hides this bug.

**5.9 The Guard (product; decided separately).**
- Build it as an opt-in periphery auto-deleverage. Precedent: Morpho pre-liquidation (https://docs.morpho.org/build/borrow/concepts/preliquidation). It needs no MBRN.
- Required fixes:
  - Store trigger and target as offsets below the live line.
  - Withdraw strictly pro rata, so the keeper picks neither asset nor amount.
  - Bound custody: balance-delta pulls only, zero residual, as `CdpRouter` does.
  - Pay keepers an LTV-indexed bonus ramp (mirroring the LE caller ramp, CII LE `:1553-1566`) plus a basefee-indexed stipend.
  - Give the owner an emergency disenroll.
  - Let users tighten the trigger immediately.
  - On MAIN, enrolment takes 3 transactions. There is no `permitPositionOperator` (`setPositionOperator` only, `:1444`), and the operator grant is blanket per owner.
- Launch only where SF-3 shows that keepers will participate *and* that borrower net cost falls for every cohort.

## 6. Answers to Q1–Q5

| Q | Recommendation |
|---|---|
| Q1. Fixed buffer or volatility-scaled? | **Neither, as a line that defines the reward.** Any state line causes bunching (E). Use a fixed W = live maxLTV − 8pp only as the floor of a band, frozen at the snapshot, and pay for price-driven moves back below it. Attribution already treats assets differently: stables rarely cross, ETH often does. VolatilityTracker can't supply σ in any case: `meanVolatility` reads 1.01–1.66% for true σ from 2% to 100% (hardened_sigma Part 1). If σ is wanted as a UX default for Guard triggers, use fixed per-class constants, not a poke-steerable EWMA. |
| Q2. Streaks versus acquisition? | **The premise is wrong.** There is no borrower acquisition bucket (the 50K is lender-side, R14). The real split is inside the 5K: leave it unminted at launch, 0% streak, and move the affiliate leg out. Judge any split by bad debt plus borrower liquidation loss avoided per MBRN, not by points paid. T2 spent $4.7K per liquidated position avoided, against about $2.4K of borrower loss per position (K, B). If the owner reads the proposal as reopening R13f toward R12's "borrowers = ownership", the research doc's candidate is a liquid weight on interest actually paid (`docs/POINTS-ALLOCATION-RESEARCH.md:202-211`, D-5 at `:227`). It is wash-resistant because interest is a real cost, and covered debt pays none. It is not analysed here (BS-13). |
| Q3. Does a cure window that recovers on its own break the streak or pause it? | **Moot, because there is no streak.** If a streak is built anyway, pause it and never break it (streak-repair evidence: Silverman & Barasch 2023, https://academic.oup.com/jcr/article/49/6/1095/6623414). But self-recovery can't be seen on chain: entering the band writes nothing, 27–37% of visits are never armed, and stale timers clear at 2× the delay. Launch assets have no cure window at all. |
| Q4. Partial liquidations and multi-collateral positions? | A partial liquidation earns 0 and voids s = dLiq / (dLiq + debt after) of that position's pending credit. Nothing final is touched. Multi-collateral: the live line is value-weighted across assets, and L_price-only uses, per asset, the larger of the snapshot and pre-action amounts at current prices. So baskets work natively, and swapping assets after the snapshot can't create credit. MAIN forbids mixing delay-class and no-delay-class collateral (`Collateral.sol:789-792`). Fix the current machine's credit for liquidations first (§5.8). |
| Q5. Does the $2k minimum stop dust gaming? | **The premise is wrong.** The debt minimum is 20e18, and $2k is the liquidation chunk floor (P-row Q5 in §2). Dust isn't the main threat. The real vectors are size with zero-cost debt (a covered farm takes 21–58% of a streak bucket) and dressing the sampled state. Linear weights pay dust nothing extra *per dollar within an epoch*. In a thin epoch, though, any weight takes the whole bucket, so cap MBRN per $ of weight (§5.2). Don't raise `debtMinimum` for points. |

## 7. O2 verdict

O2 (LOCKDROP `:16`) requires that a game benefit users AND, by its existence, the protocol; or that it surface a game already being played.

| Design | Benefits users? | Benefits the protocol by existing? | Boost? | Second-order market it spawns |
|---|---|---|---|---|
| Safety Streak (any variant) | Mostly an inframarginal transfer. 69–95% of pay goes to positions never liquidated, and 81–98% to borrowers who qualified anyway | **Not under the §8 bar.** No tested row's Disco gain covers its MBRN. Under the tested trigger-moving response, crash bad debt is +$50–92K, and the Disco goes negative above 17–27% crash years. The K=3 proxy at high/$5 lowers bad debt (Disco +$41.7K / +$78.4K), but that is below the roughly $300K a year it pays | **Yes**: tenure is a time-weighted boost. Precedents: "×1.15 weight for a 90-day hard commit: a weight boost" (LOCKDROP `:569`), and "any reward for not exiting is a points boost" (research `:1172-1173`). D13 is open (LOCKDROP `:526`). Its recommendation would exempt *curator* tenure as retention pay under R12. Borrower tenure fits that exemption only if the owner sets aside R12's "borrowers = ownership" and R13f's risk-reduction limit (BS-4) | Resale of aged streak accounts (the Curve boost-market pattern); checkpoint-policing and griefing bots; safe/risky sybil splits; carry-trade parking at the line |
| De-risk Credit (candidate) | Intended as liquid pay for deleveraging after the market moves you. The T4 proxy (no attribution, no persistence) was 91–96% inframarginal, and in a crash paid 59–66% of its MBRN to positions liquidated later in the run. The 14-day void only catches liquidations inside the pending window | **Unproven, and its proxy fails.** T4 raised crash bad debt +$29.3K at med/$1 (4 of 8 seeds) and +$156.2K at high/$5 (8 of 8; Disco −$131.4K). Paying for deleveraging down to W is not expected to fix this. T4 already credited cures from above the T2 line (about 0.66 for ETH, deeper than W = 0.72), and its response moves cure triggers, which is the channel that drives the streak's crash bad debt. Hence BS-3: unminted at launch | **No**: per action, no time weight | A keeper market for guard fires (below) |
| Guard (product) | Yes. Borrower liquidation loss plus guard cost falls 62–84% as published, and 46–69% (default-on) under spec pricing plus L1 gas, if keepers take only the bonus they need | **Split.** The Disco gains in a crash (+$6–33K). The owner loses $71–122K a year in liquidation fees per $20M of book. It passes only if fee revenue taken from liquidated users isn't counted as protocol benefit (BS-7), and the result also depends on BS-15 | No | **Surfaces an existing game.** Liquidators take a caller-fee ramp of up to 20% (`FEE_RAMP_CAP 2e17`, MAIN LE `:440`) and queue premiums of up to 30% (Deploy `LQ_MAX_PREMIUM`) from inattentive borrowers. The guard lets borrowers pre-sell that de-risking at a posted bonus. |

**R19 (Disco 20%).**
- The Disco takes 20% of interest (19.8% net) and is first loss after a 0% reserve. Any borrower game therefore needs **$5 of new interest per $1 of new bad debt** just to keep the Disco whole. T1 in a crash generates $0.27 of interest per $1 of bad debt.
- **Points are spend.** R16 calls points "marketing spend (spend while profitable)" (`docs/CURATOR-POINTS-ACQUISITION-PLAN.md:31`). So the bar in §8 also nets out the MBRN paid. For example, T1 in a normal year has Disco +$12.7K against $58.4K of points.
- **The Disco is per asset.** Stakers share "revenue attributed to their asset" (LOCKDROP `:415`), and bad debt is booked per asset (`specs/BAD_DEBT_WATERFALL.md:71-76`). The sim's book-wide netting of stable interest against ETH/BTC bad debt therefore overstates every Disco figure here.
- **Liquidation fees.** The fees go to the owner, not to the Disco (CII Deploy `:734`; LOCKDROP `:415`). Whether R19's "20% of revenue" is meant to include them is an owner question (BS-15).

Separately, the 7-day declared-rate notice (CII `CuratorRegistry.sol:171`; LOCKDROP `:429`) remains the O2-clean borrower pitch candidate under the "surface a game" prong, with no MBRN. It is not analysed here (BS-11).

## 8. Copy, dashboard, tests, sim follow-ups

**User copy (De-risk Credit, only if SF-1 passes).** "When the market pushes your loan above the watch line and you bring it back, by hand or with Guard, you earn a share of this month's borrower MBRN in proportion to how far you moved it back. The credit becomes final and liquid after 14 days. Nothing is earned for liquidations, for zero-rate covered debt, for changes to the line itself, or for debt you add back or collateral you withdraw within those 14 days."

**User copy (Guard).** "Guard sells part of your collateral earlier and more cheaply than a liquidation would; it does not prevent selling. You set the trigger and target, can tighten them at any time, and can turn Guard off at any time."

**Dashboard.**
- Live line and watch line, each shown as the % price drop away (cached against live line), plus the watch line frozen at your snapshot.
- Snapshot status: "eligible to earn" or "no snapshot below W".
- The credit band available right now.
- Pending credit, with its maturity date and what would void it.
- Epoch-to-date weight, and the MBRN estimate as a *range* (R9), with the per-$ cap.
- Uncovered against covered debt.
- A notice that direct Cdp repays, collateral top-ups and line changes don't earn.
- Guard:
  - health: operator granted, allowance, trigger valid against the live line, oracle safe;
  - next-fire preview: what gets sold and the cost;
  - fire history, showing the price at the fire and the price now.

**Tests.** All run against the real Cdp, LE and Oracle (no MockCdp). Each must pass on the broken variant and fail on the fix.
1. T0 negative controls:
   - window → partial liquidation → settle gives 0;
   - window → full liquidation → settle gives 0 (today it pays `initialDebt`);
   - a 1-wei repay arming someone else's window, followed by their liquidation, gives 0;
   - repay-in/re-borrow-out across 2 windows nets to 0;
   - retiring covered debt gives 0.
2. Credit negative controls:
   - borrow then fire in the same transaction gives 0;
   - a position opened above W gives 0;
   - withdraw ping-pong gives 0;
   - a flash-dressed snapshot gives credit at or below the undressed amount;
   - a collateral swap after the snapshot (deposit a low-vol asset, withdraw ETH, sit at B) followed by an ETH fall gives 0;
   - a Disco LTV cut, or the floor fallback, after the snapshot gives 0 with no price move;
   - a re-borrow within 14 days voids pro rata, and one after 14 days does not;
   - a re-borrow on another position of the same owner within 14 days voids pro rata;
   - a collateral withdrawal before `finalize` voids pro rata;
   - interest accrual alone, and a third party's 1-wei repay, void nothing;
   - in a near-empty epoch, the per-$ cap binds and the excess stays unminted;
   - a liquidation during pending voids s, leaves `bucketWeight` unchanged, and Σminted ≤ budget holds;
   - a direct `Cdp.repay` gives 0;
   - an unsafe oracle reverts.
3. Positive control: a price drift from 0.70 to 0.775 followed by a repay to 0.72 earns exactly V × 5pp.
4. LE counter:
   - a liquidation that only recalls venue CDT increments the counter exactly once;
   - a mutant that removes the dLiq subtraction fails a test.
5. Guard:
   - a glide or Disco LTV cut between enrol and fire still fires, and post-LTV ends below the new M;
   - a non-pro-rata withdraw reverts;
   - over-deleveraging reverts;
   - custody is checked by balance deltas;
   - a revoked allowance reverts cleanly;
   - forge gas report at 1, 3 and 9 assets.

**Sim follow-ups.**
- **SF-1:** simulate §5 as specified.
  - **Farms to include:** W-sitter, alternating-wallet, covered cycling, re-lever by withdrawal, sibling position and close-and-reopen, collateral swap after the snapshot, a Disco voter who also borrows and cuts the line, and thin-epoch capture.
  - **Response and population variants:** add the re-entry and crash-reactive variants from SF-4.
  - **Constant sensitivity ranges:**
    - W offset: 5 / 8 / 12pp;
    - persistence: 7 / 14 / 30 days;
    - minimum action: $20 / $500 / $2k;
    - credit capped at B or at M;
    - per-$ MBRN cap: none, or the 50th / 90th percentile of organic epochs.
  - **Pass bars, set now.** Owner decisions are flagged.
    1. Disco net is at least the $ value of MBRN paid (R16; the owner may substitute protocol net). It is computed per asset's Disco, at the owner's crash-year weight (BS-14; 25% proposed). The weight decides the outcome: T4 at med/$1 breaks even at 24% and fails, while T2 at 27% passes a plain "Disco ≥ 0" bar.
    2. Farm share is at most 10% at MBRN $5.
    3. Crash bad debt is no higher than with no points. This is expected to fail under the current response model, which moves cure triggers rather than targets (§4). It can pass only if a defensible response model moves targets.
    4. MBRN $ per liquidated position avoided is no more than the borrower loss avoided per position (about $2.4K in sim B). Report the inframarginal share alongside. T4 at med/$1 spent $35.4K (normal) and $4.7K (crash).
- **SF-2:** a stable-only launch book (96% cap, no delay) with depeg jumps, the 96% → 88% floor fallback, and the line-cut farm.
- **SF-3:** Guard with gated keeper pay (oracle in kind, a stepped LTV ramp rather than competitive bids, stipend), correlated keeper misses, and L1 against L2 gas. Pass bar: borrower net (liquidation loss + guard cost) falls against no guard for every cohort. At a 0.5% cap, careful borrowers are +1% in the crash today.
- **SF-4:** the crash bad-debt mechanism is isolated in this sim: levered borrowers whose cure trigger moves, with 48h monitoring and no re-entry. Re-run with re-entry of liquidated borrowers or new borrower arrivals, and with levered monitoring that reacts during the crash. Report whether the sign holds for T1, T2, T4 and the K=3 proxy.
- **SF-5:** fork or analogue measurements:
  - position lifetimes;
  - the share of debt already below W;
  - a retention cohort: liquidated wallets that borrow again within 30, 90 and 180 days, against near-miss wallets that weren't liquidated.
- **SF-6:** refresh S1's `disco_share_of_interest = 0.5` (`tools/simulations/points_value_flow.py:74-78`), which is stale against R19.

## 9. Owner decisions and top risks

| # | Decision | Recommendation |
|---|---|---|
| BS-1 | Build the Safety Streak (any state-paid $-day variant)? | **No.** It is inframarginal (§4), its forfeit is 0.2–4.6% of loss, it causes bunching, tenure is a boost, and Leg A has the unfixed B1. Its crash bad-debt effect depends on behaviour (A4 and B2 are unproven) and is not part of this reason |
| BS-2 | Fix the window machine before launch | **Yes. Make the F-9 swap a hard launch gate.** If v1 ships, patch v1 (it pays 33.3K a month on the leak) |
| BS-3 | Borrower 5K at launch | **Leave it unminted now.** Enable the De-risk Credit (§5) later through the timelocked creditor, only if SF-1 passes all four bars. Bar 3 is expected to fail, and the credit's proxy (T4) did worse than the streak at high/$5. Record that this sets aside R13f's "debt retired in vol windows" weight for now |
| BS-4 | Tenure multiplier for borrowers | **No.** It is zero-sum, inert in year 1, and a time-weighted boost under O2. D13 is open, and its recommendation would exempt curator tenure as retention pay under R12 (LOCKDROP `:526`). Extending that to borrowers would conflict with R12's "borrowers = ownership" and R13f's risk-reduction limit, so it needs an explicit owner call |
| BS-5 | LE liquidation counter (about +200 B) | **Yes.** Needed for both BS-2 and the credit |
| BS-6 | Build the Guard; chain choice (D10) | **Yes, as a product with no MBRN.** Launch only where SF-3 shows that keepers fire at a bonus ramp of 5% or less *and* that borrower net cost falls for every cohort |
| BS-7 | Guard's cost to liquidation-fee revenue ($80–122K a year per $20M as published; $71–89K under spec pricing plus L1 gas) | **Accept, with an optional 0.25% protection fee to revenue** (about $21–27K a year). It depends on BS-15 |
| BS-8 | Guard on by default, given LOCKDROP's "never auto-move" (`:74, :161, :456`) | **Offer it in the borrow flow with explicit consent.** Publish the benefit at realistic opt-out rates (−31% / −36%) |
| BS-9 | Move the Borrower affiliate leg out of the bucket | **Yes** |
| BS-10 | Retention statistic and success metrics | **Drop the 55–70% figure.** Use bad debt and borrower liquidation loss per $ of debt, plus the retention cohort from SF-5 |
| BS-11 | 7-day declared-rate notice as the borrower O2 pitch | **Analyse in a separate memo** (no MBRN) |
| BS-12 | Sim reproducibility | **Done 2026-11-01:** streak, guard and critic sims committed under `tools/simulations/streak/`. |
| BS-13 | Purpose of the borrower bucket. R13f says risk reduction only. R12 says "borrowers = ownership". The proposal's showing-up/acquisition/tenure framing reads as R12 | **Owner call.** If R12 governs, evaluate the research doc's liquid interest-paid weight (`docs/POINTS-ALLOCATION-RESEARCH.md:202-211`, D-5 `:227`) as a separate SF-1 arm. It is not simulated here |
| BS-14 | Crash-year weight for SF-1 bar 1 | **Owner sets it.** 25% is proposed. It decides the outcome: T4 at med/$1 breaks even at 24%, T2 at 27% |
| BS-15 | Does R19's "20% of revenue" include the 1% liquidation fee, which goes to the owner today (CII Deploy `:734`)? | **Owner call.** It changes the Guard's Disco ledger and BS-7 |
| BS-16 | Do governance line cuts (Disco vote, floor fallback, glide) earn credit? | **No. Freeze W at the snapshot (W* = max(W_S, W_now)).** If yes, accept the Disco-voter-borrower farm and test it in SF-1/SF-2 |
| BS-17 | Credit constants: W = M − 8pp, 14 days, minimum action size, credit capped at B, per-$ MBRN cap | **Set only after the SF-1 sensitivity runs.** Each router version freezes them, and changes need a new router through the 14d+2d timelock |

**Top risks.**
1. **The live leak ships.** v1 is wired, and its 33.3K-per-epoch borrower class pays out on liquidated debt and window cycles.
2. **Borrower points can raise crash bad debt.** Every tested response that moves cure triggers raised it (T1, T2 and T4, including the credit's proxy, which did so in 8 of 8 seeds at high/$5). Only a deep target move lowered it. The candidate credit is untested (SF-1), and its mechanism is not yet stress-tested against re-entry and crash-reactive monitoring (SF-4).
3. **Guard keeper economics on L1.** Liquidated positions fall only 6–21% at a 0.5–5% bonus. Borrower net still falls 46–69% under competitive keeper pay, but a stepped ramp is untested (SF-3).
4. **The launch book is stable-only with no delay.** Volatility windows almost never open, there is no cure window, and fixed buffers pay carry loopers. Line cuts and thin epochs are the main gaming surface for any credit, and depeg risk is unsimulated (SF-2).
5. **No tuning after launch.** The setters are one-shot and V2 has no tunables. The bucket split is final at deploy. Credit constants change only through a new router version behind the timelock.
6. **Guard blast radius:** a blanket per-owner operator plus a wallet allowance, under default-on adoption.

## Critic items rejected

- **Item 5 fix, "use per-asset min(a_S,i, a_pre,i) in L_price-only".** It runs the wrong way.
  - The min shrinks the denominator, which raises L_price-only. A borrower who withdraws after the snapshot then gets L_price-only = L_pre, and earns B − W with no price move. That reopens withdraw ping-pong.
  - A full swap divides by zero.
  - Per-asset **max** is the conservative choice, and §5.1 uses it. The evidence in item 5 is accepted in full.
- **Item 2, "SF-1 bar 3 is expected to fail by construction".** Only partly right. The failure is expected under the sim's current T4 response model, which moves cure triggers rather than targets (`streak_sim.py:288-298`). It is not inherent to the credit, and a response that moves targets could pass. §8 states it that way.
- **Item 2, "the T2 line is about 0.645 for ETH".** The sim's line is 0.80·exp(−2·0.70·√(7/365)) ≈ 0.66 (`streak_sim.py:86, :96, :115-116`). The conclusion is unaffected.
- **Item 9, "the streak variants pay 69–95% to never-liquidated positions".** That holds for the K-summary rows. Across the full grid the range is 69–97% (T2 and T3 at low/$0.25 and low/$1, normal regime). The doc gives both.
- **Item 4, "the Dust row in §5.5 ('linear weights pay dust nothing extra')".** That quote is from §6 Q5, not §5.5. The thin-epoch substance is accepted, and both places are fixed.
- **Item 8, by implication, that keeper-viable bonuses might erase the borrower benefit.** The follow-up run (`critic/guard_net_spec.py`) shows that under spec pricing plus L1 gas, borrower loss plus guard cost still falls 46–69% default-on. The reporting fix and the per-cohort bar are accepted.
- **Minor cites.** R1 is at `docs/CURATOR-POINTS-ACQUISITION-PLAN.md:16`, not `:17`. The liquidation-fee recipient is CII `script/DeployFullSystem.s.sol:734`; `:731` is the start of the call.