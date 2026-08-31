# Photo Finish LIVE — economic-design research pass

**Date:** 2026-08-29. **Method:** deep-research workflow (102 agents): 5 search angles → 20 sources fetched → 99 falsifiable claims extracted → top 25 adversarially verified (3 independent refutation votes each; 23 confirmed, 2 killed). Exa-backed search. Claims below are tiered:

- **[V]** — survived 3-vote adversarial verification (vote recorded).
- **[E]** — extracted verbatim from a fetched source but *not* adversarially verified (didn't make the top-25 budget).
- **[C]** — company-reported / promotional figure, no independent audit found. Treat as the official narrative, not a measurement.

A deliberate honesty note up front: **the adversarial half of this research question mostly failed to verify.** The sweep for P2W complaints, whale dominance, bot farms, wash trading, and bet manipulation produced *zero confirmed claims* — not because the game is clean, but because the durable public record is dominated by Third Time's own blog/docs plus a handful of secondary sources; Discord/Reddit complaint archaeology needs a dedicated follow-up (see Open questions). What we do have well-verified is the **design** of the economy, its **patch history**, one **infrastructure failure**, and a **measured token-price collapse**.

---

## a. Executive summary

Photo Finish LIVE (Third Time Games, Solana; real-money launch 2023-04-24/26, official Kentucky Derby license) ran a deliberately **split two-track economy**, and the split is the single most important design fact:

1. **$DERBY** — a non-crypto, deposit-only game dollar, hard-pegged at **80 DERBY = $1** ("that will never change"), redeemable for USDC anytime (historically 1% Beamo fee), locked in-ecosystem via Solana token extensions. *Every core gameplay flow is denominated in DERBY*: race entry fees, purses, breeding, marketplace trades, and pari-mutuel "picks." **[V 3-0]** The gameplay economy was therefore fully insulated from token-price volatility.
2. **$CROWN** — a fixed-supply (250M, on-chain mint `GDfnEsia2WLAW5t8yx2X5j2mkfA74i5kwGdDuZHt7XmG`) speculative token whose primary utility was **staking on racetracks for a share of the DERBY entry-fee rake** — a rake-share, never a burn. **[V 3-0]**

The DERBY side worked as designed as far as any source shows: dollar-stable purses, no gameplay-currency inflation story, entry fees split 80% to winners / 20% to track owners (CROWN stakers) during a declared zero-platform-fee "growth phase" (2023-04 → May 2024), with 100% of breeding + marketplace fees recycled into purse subsidies. **[V 3-0]**

The CROWN side is the cautionary tale. Faucets were **front-loaded, calendar-scheduled, and gameplay-independent**: 50% of supply (125M) emitted flat over exactly 2 years to rarity-ranked staked PFP NFTs (ended 2025-03-21), plus a 22% (55M) ecosystem treasury paying "CROWN stimmies" to *every race entrant* (decaying 10%/season). CROWN had **no sink at all** other than the staking lockup itself. Measured outcome: ATH ~$1.94–1.98 on 2024-02-27/28 → ~$0.0023 by 2026-08-09, a **−99.7% collapse** (CoinGecko/CMC price series). **[E]** The gameplay economy demonstrably outlived its speculative token.

Horse (NFT) supply was actively managed and stands in sharp contrast to predecessor ZED RUN's uncapped breeding (420k horses bred, $400M cumulative volume, eventually shut down **[E]**): Gen-0 was hard-capped at 5,000 via one-shot Filly breeding (~4,450 actual), and a Season-9 patch made late-redeemed Gen-0 tickets spawn **already-retired, breed-only** horses — closing a race-entry faucet while preserving collectible value. **[V 3-0 / 2-1]**

Business scale (all company-reported **[C]**): ~$4.2M race-entry fees by Nov 2023 → $12M by May 2024 → $50M "racing fees" by May 2025; horse sales $5.3M → $20M → $23M over the same checkpoints; total VC raised only $5.5M. A claimed 91% 60-day retention (Nov 2023, told to a promotional blogger) is unaudited and should be treated as marketing.

---

## b. Economy flow map

```
                        USDC deposits (players)
                                 │                       ┌──────────────────────────────┐
                                 ▼                       │  redemption → USDC anytime   │
        ╔════════════════════════════════════════════╗   │  (historically 1% Beamo fee) │
        ║  $DERBY — game dollar, 80 = $1, non-crypto ║◄──┤  peg = issuer policy, NOT    │
        ║  deposit-only, locked in-ecosystem         ║   │  market forces; "100%        │
        ╚════════════════════════════════════════════╝   │  collateralized" is unaudited│
             │            │              │               └──────────────────────────────┘
             │            │              │
   race entry fees   breeding fees   marketplace     pari-mutuel "picks"
             │       (20% stud rake  fee (5%)        (pooled escrow, dynamic odds,
             │        or 8,000 flat)     │            ~15–30 min window at race lock;
             │            │             │            rake WAIVED if it would push
             │            └──────┬──────┘            a winning bet below break-even)
             │                   │
       ┌─────┴─────┐   100% recycled → purse subsidies      [growth phase 2023-04→2024-05]
       │           │   (Season 6+ re-cut: 40% purse juice /
   80% purses   20% track owners   40% season-end rebates /
   (winners)    = CROWN stakers    10% pari-pot juice / 10% marketing)
                [post-growth: 0–10%, platform takes the rest]

        ╔════════════════════════════════════════════╗
        ║  $CROWN — fixed 250M, speculative/staking  ║
        ╚════════════════════════════════════════════╝
   FAUCETS (scheduled, gameplay-independent):
     • 50% (125M) → staked PFP NFTs, FLAT emission, rarity-ranked fixed
       allocation, exactly 2 yrs (2023-03-22 → 2025-03-21)
     • 22% (55M) ecosystem → "CROWN stimmies" to EVERY race entrant,
       pool decays 10%/season
     • 28% (70M) team + investors, 1-yr lock (unlocked 2024-05-01)
   SINKS: none. No burn anywhere. Only lockup (staking) + market sell.
   RESULT: ATH $1.94–1.98 (2024-02) → $0.0023 (2026-08), −99.7%.

   NFT supply valve: Gen-0 tickets ≤ 5,000 (one-shot Filly breeding,
   ~4,450 actual) → Season 9 patch: late tickets spawn RETIRED
   (breed-only, never race) horses.
```

The load-bearing observation: **every DERBY flow is a transfer or a rake-share — nothing is burned**. The only true exits from the DERBY loop are the post-growth-phase platform take and the 1% withdrawal fee. On the CROWN side there is *no sink at all*, and the faucet was a fixed calendar schedule. The economy's "inflation control" lived entirely in (i) the dollar peg on the gameplay currency, (ii) the NFT supply cap, and (iii) the 10%/season stimmy decay.

## Verified findings by question

### 1. Economy shape & inflation history

- **Dual-token, hard dollar unit of account** — as summarized above. Design lineage: the Feb-2022 pre-launch model (Economy Deep Dive, Lead Systems Designer Paul Nirenberg, 2022-02-03) described DERBY as an "inflationary currency… in essence a stable coin with $1 = 1 DERBY"; the shipped 80:1 fixed-redemption design dates from ~Beta 3 (2023-03). **[V]** ⚠️ Refuted framing (do not repeat): "DERBY is inflationary with sinks" describes the 2022 *plan* only, not the shipped game (vote 1-2 refuted). Also refuted 0-3: "CROWN's core sink is track licenses" — CROWN utility is staking for revenue share, not a license purchase or burn.
- **CROWN schedule**: 250M fixed; 50% staking (4.8M/28-day season × 26 seasons, 2023-03-22 → 2025-04-24), 28% team/investors (1-yr lock → 2024-05-01), 22% ecosystem (4.23M/season ≈ 1 yr, volume-variable). **[V 3-0 ×4]** All emissions completed by mid-2025; pages read in 2026 describe a game whose emission schedules have fully run out.
- **Patch/season history (dated)**:
  - 2023-04-25 "growth phase" declared: 0% platform fee, 100% fee recycling, 1M-DERBY minimum purse guarantee (first season only, Third Time tops up shortfall). **[V 3-0]**
  - Season 6 (2023-08): recycled pool re-cut to 40% purse juicing / 40% season-end rebate airdrops / 10% pari-mutuel pot juicing / 10% marketing. **[V 3-0]**
  - Post-growth-phase (Jan-2024 docs): track-owner (staker) share cut from 20% to "anywhere from 0% to 10%" as the platform began taking its cut. **[V 3-0]**
  - Season 9: Gen-0 ticket nerf (retired-horse spawn — see §5). **[V 2-1]**
  - 2025-03/04: staking + ecosystem emissions end by schedule.
- **Did it inflate?** DERBY can't inflate (peg + deposit-backed, per issuer). CROWN didn't inflate in supply (fixed cap) but the *distribution schedule acted like inflation*: a flat 2-year faucet into a token with no sink. Price series **[E]**: ATH $1.94–1.98 (2024-02-27/28) → −96% within the emission window → $0.0023 (2026-08-09). Whether emissions *caused* the collapse wasn't adjudicated (open question), but the shape — price peak just before the team/investor unlock (2024-05-01) and steady decay through the emission tail — is consistent with scheduled-faucet sell pressure.

### 2. What worked

- **The dollar-denominated gameplay loop.** Racing volume grew every year the record covers (entry fees $4.2M → $12M → $50M cumulative **[C]**) *while CROWN fell 99%* — strong evidence the DERBY insulation did its job. Purses stayed meaningful in dollar terms regardless of token price.
- **Subsidize-first, extract-later sequencing.** Zero platform fee + 100% recycle + stimmies for 12 months, then ramp the platform take. Third-party analytics (aipaddock.com) **[V 3-0]**: "with crown stimmies 67% of horses are profitable" — the decaying participation subsidy is what made average horse ownership EV-positive during bootstrap.
- **Stake-for-real-cashflow.** CROWN staking paid ~$612k of *DERBY* (real, dollar-pegged gameplay revenue) to stakers by Season 7 (~Nov 2023) **[V 3-0, company-reported]**; Solana's May-2024 case study cites $5M cumulative "track earnings." Staking that pays a share of actual game rake is a fundamentally healthier claim than staking that pays emissions — PFL had both, and only the emissions side collapsed.
- **Claiming races [E]**: entering a claiming race doubles as a forced-sale listing at the claim price — anyone can buy your entered horse at that price before the race. Elegant anti-sandbagging + marketplace-liquidity mechanic: you cannot enter a weak field with a strong horse without pricing the horse at that field's level.
- **Retention** — claimed 91% at 60 days (Nov 2023) **[C]**; avg deposit >$1,250 **[C]**. Unaudited; directionally the game is still operating in 2026 on ~$5.5M total raised, which is itself a sustainability signal.

### 3. What broke

- **The speculative token.** −99.7% from ATH **[E]**. No sink, flat scheduled faucet, emissions ending on a calendar date. The game survived; the token did not.
- **Rarity-only reward allocation (perverse but confirmed by the company itself)**: each PFP carried a *fixed lifetime CROWN allocation in metadata set purely by rarity rank* — so the 8 utility-less Spooky Studs (which cannot breed) earn the highest per-NFT yield in the whole 15,008-piece collection. **[V 3-0]** Reward weight keyed to collectible rarity instead of utility/participation is a design smell PFL shipped and documented.
- **Third-party staking dependency**: Cardinal Labs shut down abruptly 2023-06-28 → staking rewards disrupted ~2.5 months (to 2023-09-12), staggered chaos (~40% of PFPs kept "mining" until a forced deposit return 2023-08-26/27; some stakers got zero from an empty Cardinal treasury), forcing an in-house staking rebuild + retroactive reconciliation. **[V 3-0, independently confirmed by Cointelegraph/CryptoSlate]** Before the outage ~75% of the collection was staked, 10M+ CROWN mined in ~3 months.
- **What did NOT verify**: P2W, whale dominance, bots, wash trading, mint-price collapse, bet manipulation — zero confirmed claims either way. One community-sourced hint **[E, single blog]**: players complained about "needing to beat the 20% CROWN race rake"; the community-blogger response was that subsidies cut the effective rake to ~10–15%. Absence of confirmed complaints is absence of durable public record, not evidence of a clean game.

### 4. Betting (pari-mutuel "picks")

Thinner than hoped — the priority-4 questions about rake percentage and manipulation were largely unanswerable from durable sources. What the record shows:

- Pari-mutuel pooled escrow, bettors vs each other, decimal odds, dynamic as money lands. **[E, official wagering guide 2022-11-17]**
- Betting window ~15–30 min opens at race lock. **[E, official whitepaper]**
- **Rake-waiver patch [E, official]**: the rake is *waived when it would make a winning bet pay worse than break-even* — an explicit UX guard against the small-pool pathology where the house cut turns a correct pick into a loss.
- Pool juicing: from Season 6, 10% of the recycled fee pool topped up pari-mutuel pots. **[V 3-0]**
- Betting is a **transfer, not a sink** — pool minus rake goes to winning bettors; rake (where taken) is revenue-share, not burn.
- Racing-your-own-horse-to-lose / owner-betting-against-own-horse: **no confirmed evidence of either the exploit or a shipped countermeasure.** Open question.

### 5. Breeding / generations / supply control

- **Genesis cap keyed to the scarcer parent**: Studs (10,000) bred unlimited; each Fine Filly (5,000) bred exactly once, then permanently converted to a Marvelous Mare — Gen-0 tickets hard-capped at 5,000, on-chain enforced; ~4,450 actual (unbred Fillies force-converted at window close). **[V 3-0]**
- **Season-9 nerf**: late-redeemed Gen-0 tickets spawn an **already-retired horse — can breed, can never race**. Removes the race-entry faucet while preserving bloodline/collectible value. (Inflation-control motive is our inference; the source states only the mechanic.) **[V 2-1]**
- Breeding fees: 20% rake on the player-to-player stud market, or 8,000 DERBY (~$100) flat in-house; 100% recycled to purses during growth phase. **[V 3-0]**
- Contrast baseline **[E, Naavik Dec-2021]**: ZED RUN's uncapped, immortal-horse breeding → 420k horses, breeding revenue peaked Sept 2021 then fell two straight months; the studio later shut the original game and relaunched (ZED Champions, 2025). Uncapped supply into fixed demand is the genre's canonical death spiral; PFL's cap is the direct response.

### 6. Business results

All **[C]** unless noted — company or partner reported, never independently audited; no independent user counts survived verification:

| Checkpoint | Horse sales | Race entry fees | Breeding/stud | Other |
|---|---|---|---|---|
| Season 1 launch slate (2023-04) | — | ≤ $660k *upper bound* if every scheduled race filled **[V 3-0]** | — | 2,510 races scheduled |
| Nov 2023 (S7) | >$5.3M | ~$4.2M | >$1.5M stud | $612k paid to stakers **[V]**; 2.5M page views/mo; avg deposit >$1,250; claimed 91% 60-day retention |
| May 2024 (Solana case study) | >$20M | >$12M | >$3M stud | $5M track earnings; ~70M CROWN staked |
| May 2025 (Accelerate, self-reported) | $23M | $50M "racing fees" | $18.5M "breeding fees" | — |

Note the discontinuities: horse sales nearly flat 2024→2025 (marketplace cooling) while "racing fees" 4×'d and "breeding fees" 6×'d — either racing/breeding genuinely became the economy's center of gravity post-marketplace, or the 2025 figures use different accounting categories. Unresolved.

Funding **[E, PRWeb]**: $3.5M seed (2022-03, London Venture Partners, Coinbase Ventures) + $2M Seed Plus (2023-10/11, Sfermion lead) = **$5.5M total** — the entire operation runs on less than many single-token treasuries, which makes the fee-flow numbers more plausible as the actual business.

---

## c. Steal this / avoid this — mapped onto q-racing

Our mechanics: **BYTES** arcade token (purses, rewards), **CDT-priced pet minting** (fee → revenue distributor), **PvP wagers**, **parimutuel spectator betting**, **single-elim tournaments with burned entry fees**, **daily maze rewards**, **Ghost challenge** (a burn-and-mint wager vs the house AI: stake is burned on every attempt, first win of the day mints stake × multiplier, and the multiplier decays per attempt 180% → 100% floor — `PocketGP.challengeGhost`). Note the Ghost is a *bet*, not staking; q-racing currently has **no staking surface at all**.

| # | PFL fact (tier) | Verdict | Application to q-racing |
|---|---|---|---|
| 1 | All gameplay flows in a hard-pegged game dollar; speculative token fully quarantined; game outlived a −99.7% token crash **[V+E]** | **STEAL** | Keep the *unit of account* stable: price mints, wagers, and tournament entries in CDT terms. If BYTES purses are meant to feel like money, either peg BYTES's faucet/sink rates to CDT value at emission time, or accept that purse *value* rides BYTES price. PFL proves the quarantine is what lets gameplay survive token winter. |
| 2 | Entry fees 80% → winners / 20% → stakers of the venue; staking pays a share of real rake, in the stable unit **[V]** | **STEAL (if/when)** | No current q-racing analog — the Ghost is a wager, not staking, and nothing else locks BYTES for yield. *If* a holder-yield surface is ever added (track sponsor, season pass, tournament backer), copy this shape exactly: pay it a cut of *real wager/entry flow* in the flow's own denomination, never BYTES emissions. $612k of real DERBY to stakers by month 7 is the proof the claim is bankable; PFL's emission-paid staking is the half that died. |
| 3 | 50% of token supply on a flat, calendar-scheduled, gameplay-independent 2-year faucet; token −99.7% **[V+E]** | **AVOID** | Never calendar-schedule BYTES emissions. Key every BYTES faucet to activity (races run, wagers settled, value moved — consistent with our points-system value-moved weighting). A faucet that runs whether or not anyone plays is sell pressure with a countdown clock, and the end date itself becomes a cliff event. |
| 4 | Reward allocation keyed to NFT rarity alone → 8 utility-less PFPs out-earn everything **[V, company-confirmed]** | **AVOID** | Never let pet cosmetics/rarity set reward weight. q-racing rewards must key to performance (races, maze times, wager volume) — brain quality earns via winning, not via being rare. |
| 5 | CROWN had zero sinks; every DERBY flow was a transfer/rake-share, no burn anywhere **[V]** | **STEAL the diagnosis** | We already have the two sinks PFL never had: **tournament entry burns**, and the **Ghost** (stake burned on every attempt; mint only on the first win of the day, capped at 1.8× — so retries and losses are net burn, and grinding past the first win is pure burn). Keep both, and audit every BYTES flow the way PFL's map reads: label each edge faucet / transfer / sink, and require the sinks' throughput to scale with activity — ours do, PFL's didn't exist. |
| 6 | "CROWN stimmies" to every entrant, pool decaying 10%/season; made 67% of horses EV-positive during bootstrap **[V]** | **STEAL** | Direct template for **daily-maze rewards**: a participation subsidy *designed from day one to decay on a printed schedule* bootstraps the habit loop, and the printed decay prevents the entitlement cliff. (The Ghost multiplier's per-attempt daily decay is a different animal — an anti-grind EV clamp on a wager, which PFL had no analog for: stimmies paid every entrant unconditionally. The shared principle is only "print the decay schedule in advance.") |
| 7 | Growth-phase sequencing: 0% platform fee + 100% fee recycle for 12 months, then ramp the take from 20%-to-stakers down to 0–10% **[V]** | **STEAL** | Route 100% of CDT mint fees through the revenue distributor back into BYTES purses/subsidies at launch; take the protocol cut only after the racing loop is self-sustaining. Publish the phase end-date like PFL did — the pre-announced regime change went through without any recorded revolt. |
| 8 | Genesis supply capped by the scarcer parent + one-shot breeding, on-chain enforced (≤5,000, ~4,450 actual) **[V]** | **STEAL** | CDT mint pricing alone is a soft cap; PFL shows a *hard structural cap* on the genesis cohort is what protects early owners and the ZED-RUN comparison shows what uncapped supply does. Consider a hard cap or epoch-capped pet mints with the CDT fee as the secondary throttle. |
| 9 | Season-9 patch: late genesis tickets spawn retired, breed-only horses **[V 2-1]** | **STEAL** | The general pattern: when a faucet must close retroactively, *demote the asset's active utility but preserve its collectible/generative value*. For us: pets can be retired from ranked racing while their trained brain retains breeding/derivation value. Far better community-wise than voiding assets. |
| 10 | Pari-mutuel rake waived when it would push a winning bet below break-even **[E, official]** | **STEAL** | Adopt verbatim in spectator parimutuel: `if netPayout(winner) < stake: rake = 0` for that pool. Costs little (only fires in small pools), removes the worst bettor experience ("I picked right and lost money"), which is exactly the experience that kills a thin-liquidity betting product at launch. |
| 11 | Claiming races: entry = forced-sale listing at the tier's claim price **[E, official]** | **STEAL (adapt with care)** | The mechanism only deters sandbagging if the claim **removes the real asset**. A brain-*copy* claim was considered and rejected (2026-08-29): the sandbagger keeps brain + winnings, correction is slow dilution, clones aggravate the known tie-break bias, and copy-claims degenerate into a royalty that *rewards* sandbagging. Live options: (B) claim **transfers the trained Q-table** — pet survives, untrained — as an opt-in high-purse "claiming class"; or skip the market mechanism in default brackets and use (D) an eps handicap keyed to in-bracket winrate (racing's weight-for-age, via the existing per-racer `raceEps`) + (E) forced promotion after N wins, with the CDT mint fee already taxing smurf re-rolls. |
| 12 | Staking infra outsourced to Cardinal Labs → 2.5-month outage when the provider died **[V]** | **AVOID** | Every reward pipe (purse payouts, daily-maze rewards, Ghost mint/burn) stays in-protocol in our own contracts. No third-party reward/lockup dependency, ever. (For us this is cheap to honor — we already build everything in-house.) |
| 13 | "100% collateralized" DERBY is an unaudited issuer promise; peg enforced by policy, not market **[V, caveat]** | **STEAL the upgrade** | Anything PFL asserts by fiat, we can prove on-chain: mint-fee routing through the revenue distributor, purse funding, burn totals — surface them as verifiable views (lens pattern). "Don't trust the treasurer" is a differentiator a Solidity game gets for free. |
| 14 | Betting is a transfer, not a sink; pots juiced from recycled fees (10% from S6) **[V]** | **NEUTRAL/STEAL** | Keep spectator-bet rake modest and visible, recycle a slice into pot juicing during bootstrap (mirrors #7). Don't count wager rake as a supply sink — it's revenue routing. The burn (#5) is the sink. |
| 15 | No confirmed record on own-horse bet manipulation, and no confirmed countermeasure either **[gap]** | **DESIGN AHEAD** | We can't crib their answer — design ours explicitly: consider blocking/handicapping owner bets against their own entrant, commit-reveal on pet form, or settlement-time exposure caps. Our determinism (Q-learning brain is inspectable) makes "tanking" *more* detectable than a horse RNG — build the detector. |

## d. Open questions worth a follow-up

1. **CROWN collapse causality**: overlay the price series against the emission schedule and the 2024-05-01 team/investor unlock — did the faucet drive the drawdown, or did it track the broad 2024–26 GameFi beta? Needs on-chain holder-flow data, and current (2025–26) DAU/race-volume now that all emissions have ended.
2. **Pari-mutuel integrity**: did owner-vs-own-horse manipulation actually occur, and what (if anything) did Third Time ship against it? Also the exact pari-mutuel rake percentage over time — never confirmed. Requires Discord/archived-community archaeology, not open-web search.
3. **Community-complaint record**: dedicated sentiment sweep (Discord exports, Reddit, X archives, aipaddock forums) with archived-post citations for P2W/whales/bots/wash-trading and Gen-0 ticket / horse-price history. This pass could not adversarially check the rosy official narrative because the complaint record didn't surface in durable sources.
4. **DERBY reserve integrity**: is "100% collateralized" verifiable via Beamo or on-chain? Any withdrawal delays/failures, especially after the platform started taking fees in 2024?
5. **2025 accounting discontinuity**: reconcile "racing fees $50M / breeding $18.5M" (Accelerate 2025) against the May-2024 categories ($12M entry fees / $3M stud) — real 4–6× growth or category redefinition?

## Appendix (2026-08-29): q-racing fairness simulation — what the engine actually says

Follow-up to the sandbagging/handicap thread. Harness: `test/FairnessSim.t.sol` (research sim, not a regression test) — LEGEND track (par 18), 18 brains across three training regimes, ~7k head-to-head duels at Wagers-format 2-car races. Three runs (v1 rookie, v2/v3 legend). n=100 per cell → ±5pp noise; single-track, single-engine-config — directional, not precise.

**Measured findings:**

1. **Skill on a fixed track is bimodal, not a spectrum.** Every brain that converges finds the same racing line (min-greedy exactly 20 steps, all 7 convergers across 3 runs; means 20.5–21.0 at eps 4). Everything else is a dud that never finishes. Deliberately "sloppy" training (fixed eps 45/60, no decay) does NOT create slow-but-finishing brains — it creates duds (11/12), and the rare converger finds the same line. There is no natural 1–4-step bestSteps gap between healthy brains.
2. **Consequences of bimodality**: healthy vs healthy ≈ coin flip (44–53% across all measured cells); healthy vs dud = 100–0 (100/100 races); dud vs dud = arbitrary and wildly pair-idiosyncratic (9%–52% across pairs — progress-ranking of two broken policies).
3. **A bestSteps-keyed handicap is dead on this evidence** (correcting the idea floated earlier in this thread): bestSteps cannot discriminate healthy brains — they all have the same value. The wager gate that follows from the data is a **finish-reliability certification** (e.g. ≥K finishes in last M races, on-chain readable), routing duds to `clearHead` instead of stakes races — not a bestSteps window and not a handicap.
4. **Asymmetric eps (handicap) is a well-conditioned knob if ever needed** (cross-tier exhibitions, Ghost-style challenges): on a fair pair, +4→−5pp, +6→−16pp, +8→−26pp, saturating at a ~25–30% floor — each point ≈ 2–3pp, and it can never fully kill a pet (even eps-16 wins ~1 in 4).
5. **Symmetric randomness does not change fairness between EVEN opponents**: win rate flat (50–57%) across shared eps 0→16 on a near-50/50 pair. Nuance from the repo's own prior measurement (`PocketGP.sol` weather comment, Pro circuit, 4-car): symmetric weather *does* erode a favorite against a field — trained pet 83% in calm → 51% at 6% → 40% at 15%, with 15 chosen as the cap because at 22% skill stops mattering. So: shared noise can't unbalance an even match, but it compresses favorites in multi-car fields — that's its spectacle value, deliberately capped. Its real economic job is bet-market unpredictability — the race seed must be fixed *after* spectator betting closes, or deterministic simulation lets sharps buy certainty.
6. **Sandbagging-by-brain-strength is a non-problem on fixed tracks at current settings** — there is no strong-vs-weak spectrum to exploit among certified-healthy pets. The manipulation surface that remains is **informational**: brains are public and the engine is deterministic, so the *accepting* side of an open Wagers challenge can simulate the matchup and accept only +EV duels (adverse selection against casual challengers, especially dud owners). Open design item: blind/commit-reveal matching or post-accept seed, plus the dud gate.

Caveats: results may differ on daily-maze geometry (MazeGen), in 4-car fields (collision/line-conflict dynamics), or if engine constants change. Re-run the harness after any engine change.

Follow-up (2026-08-29): the one-shared-line problem is SOLVED at the track-design layer — texture-distinct near-equal alternate lines give converged brains a real spread (min-greedy 19 vs 21, two line fingerprints, faster brain wins 76% of gap≥1 duels, 0 duds) and multi-start tracks are a lottery unless training rotates starts (54% → 70%). See `research/line-spread-tracks.md`, harness `test/LineSpreadSim.t.sol`, candidates `script/TrackDataCandidates.sol`.

**Follow-up (2026-08-29): the finding-6 open design item is closed — commit-then-reveal seeding now covers every money race.** Audit of the actual code found Wagers already had the post-accept future-blockhash seed (accept fixes `settleBlock`, bets close strictly before it); the live hole was the **staked Ghost challenge**, which seeded from `mix()` (`blockhash(n-1) ^ timestamp`) in the same tx that paid out — fully pre-simulable, making the first-win-of-day payout a guaranteed stake × 1.8 faucet per address (~+400 BYTES/day at MAX_STAKE) with the decay multiplier never applying, since losing tries were simply never submitted. Shipped (`PocketGP.challengeGhost`/`settleGhost`, tests in `test/SeedCommit.t.sol`): (a) ghost challenges are commit → permissionless settle on `blockhash(targetBlock)`; decay is charged at commit, so the burn IS the try; (b) the committer's brain (`train`/`trainBatch`/`clearHead`) is frozen while a commit is pending — with the seed public after `targetBlock`, a mutable Q-table would let the player perturb-and-resimulate until the known outcome flips, the same exploit one block later; (c) both Ghost and Wagers **re-arm** to a fresh future block when the seed block ages past the EVM's 256-block blockhash horizon, instead of voiding (a free roll for the expected loser) or racing on the zero hash (one shared farmable seed). Two honest limits, both accepted: the block **proposer** of `targetBlock` can still grind the hash (arcade-scale stakes; adding a VRF is an explicit non-goal — cf. the Cardinal Labs lesson above); and seed-hiding does not remove the *acceptor's* simulate-across-seeds edge in Wagers — but per findings 1/2 that edge is only decisive in healthy-vs-dud pairings, which the `healthOf == 3` gate already excludes; among certified-healthy brains the matchup is a coin flip over seeds. Residual (documented, unfixed): a Sybil second pet could perturb the shared Ghost brain between commit and settle to regrind the opponent side; bounded by the ≤1-paid-win/day cap, gas, and molting cadence.

## Refuted claims (do not cite as fact)

- "DERBY is designed as an inflationary in-game currency with sinks" — true only of the Feb-2022 pre-launch plan; the shipped game is a hard-pegged, deposit-backed game dollar. (Vote 1-2.)
- "CROWN's core sink is seasonal racetrack licenses / the only way to buy a license" — CROWN's utility is staking for a revenue share; there is no license-purchase sink and no burn. (Vote 0-3.)

## Sources

**Primary (Third Time):** [Real Money Racing deep dive](https://thirdtimegames.com/real-money-racing/) (2023-04-25) · [DERBY docs](https://thirdtimegames.com/docs/ecosystem/derby/) (2024-01) · [Economy Deep Dive](https://thirdtime.medium.com/photo-finish-economy-deep-dive-66f033980485) (2022-02-03) · [CROWN whitepaper guide](https://thirdtimegames.com/a-beginners-guide-to-crown-whitepaper/) · [Whitepaper tokenomics](https://thirdtimedev.gitbook.io/photo-finish-2-nft-horse-racing-whitepaper/our-platform/tokenomics) · [History of PFL](https://thirdtimegames.com/docs/about-us/history-of-photo-finish-live/) · [Staking-rewards-are-back postmortem](https://thirdtimegames.com/at-long-last-staking-rewards-are-back/) (2023-09) · [Wagering guide](https://thirdtimegames.com/a-beginners-guide-to-photo-finish-live-wagering/) (2022-11-17) · [Race wagering whitepaper](https://thirdtimedev.gitbook.io/photo-finish-2-nft-horse-racing-whitepaper/our-platform/race-wagering)

**Secondary:** [Solana Foundation case study](https://solana.com/news/case-study-photo-finish-live) (2024-05-04) · [Solana Compass — Accelerate 2025 talk](https://solanacompass.com/learn/accelerate-25/ship-or-die-at-accelerate-2025-photo-finish-live-ryan-duguid-third-time-entertainment) (2025-05) · CoinGecko/CMC/Tokenomist (CROWN price + vesting) · [Naavik ZED RUN deep dive](https://naavik.co/digest/dec-2021-zed-run/) (2021-12) · [PRWeb Seed-Plus release](https://www.prweb.com/releases/third-time-entertainment-creators-of-photo-finish-live-the-official-game-of-the-kentucky-derby-close-2-million-seed-plus-round-led-by-sfermion-301971041.html) (2023-10/11) · Cointelegraph/CryptoSlate (Cardinal Labs shutdown, 2023-06)

**Community/blog (lower confidence):** [Jeff Opdyke](https://jeffopdyke.medium.com/photo-finish-live-the-web3-horse-racing-game-generating-tens-of-thousands-in-passive-income-84e0f2616e5f) (2023-11, promotional) · [YB the Commish "Blueprints"](https://medium.com/@ybthecommish/photo-finish-live-the-blueprints-133c2379627e) (2024-08, effective-rake analysis) · aipaddock.com (player analytics, stimmy profitability)
