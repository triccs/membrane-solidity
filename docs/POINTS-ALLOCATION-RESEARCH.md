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

Unused CDT is refunded (`unusedCdt`), so a partial fill costs the redeemer only gas. A lender who
needs liquidity has a reason to accept a partial fill, which is why the signal *can* work. But
it rests entirely on frontend defaults that the protocol does not control.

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

## Sources

- [Gauntlet leaving Aave — Blockworks](https://blockworks.co/news/gauntlet-discontinues-work-at-aave) · [Aave governance post](https://governance.aave.com/t/gauntlet-is-leaving-aave/16700)
- [Chaos Labs leaves Aave — Cointelegraph](https://cointelegraph.com/news/defi-risk-manager-chaos-labs-leaves-aave-says-decision-not-made-haste?rand=6792)
- [DeFi Curators in 2025 — Chorus One](https://chorus.one/reports-research/defi-curators-in-2025-navigating-chaos-building-resilience) · [Morpho curators market structure — Summerstone](https://summerstone.xyz/research/morpho-curators-market-structure-january-2026) · [Gauntlet on DefiLlama](https://defillama.com/protocol/gauntlet) · [Morpho for Curators](https://morpho.org/curators) · [Institutionalizing risk curation (arXiv 2512.11976)](https://arxiv.org/html/2512.11976v1)
- [Stream Finance $93M loss — The Block](https://www.theblock.co/post/377491/analysts-map-285m-in-potential-exposure-across-defi-after-stream-finances-93m-loss) · [Tiger Research](https://reports.tiger-research.com/p/collapse-of-the-defi-jenga-the-stream-eng)
- [Phantom Liquidity in Decentralized Lending — Park & Stinner](https://www.researchgate.net/publication/371884534_Phantom_Liquidity_in_Decentralized_Lending) · [Mercenary capital — The Spotlite](https://thespotlite.net/mercenary-capital-in-liquidity-mining-the-defi-gold-rush-explained) · [Liquidity ponzinomics — Chainscore](https://chainscorelabs.com/blog/the-stablecoin-economy-regulation-and-adoption/algorithmic-stablecoin-future/the-hidden-cost-of-liquidity-incentive-ponzinomics)
- [Kelp DAO exploit → Aave liquidity crunch — Decrypt](https://decrypt.co/364849/kelp-dao-exploit-aave-liquidity-crunch-6-2-billion-withdrawal-panic) · [Circle economist 50% rate ceiling — Decrypt](https://decrypt.co/365353/circle-economist-50-rate-ceiling-snap-aave-usdc-liquidity-crisis) · [Aave borrowing spike — CoinDesk](https://www.coindesk.com/markets/2026/04/20/a-usd300m-borrowing-spike-on-aave-signals-liquidity-crunch-after-exploit) · [DeFi Saver incident note](https://help.defisaver.com/general/kelpdao-rseth-incident-april-2026)
- [Hyperliquid S1 2025 activity — Oak Research](https://oakresearch.io/en/reports/protocols/hyperliquid-hype-s1-2025-activity-report) · [HYPE airdrop retention — Otomato](https://otomato.xyz/blog/hype-airdrop-retention) · [Hyperliquid airdrop — The Block](https://www.theblock.co/post/328769/hyperliquid-airdrops-over-1-2-billion-worth-of-tokens-to-users-as-hype-crosses-4-billion-fdv) · [Hyperliquid airdrop guide 2026 — CopyTradeInsider](https://www.copytradeinsider.com/blog/hyperliquid-airdrop-guide-2026/)
- [Delphi: 94% of wallets dump within 90 days — Yahoo Finance](https://finance.yahoo.com/markets/crypto/articles/delphi-says-airdrops-over-94-094814921.html) · [Uniswap airdrop analysis — Tom Tunguz](https://tomtunguz.com/uniswap-airdrop-analysis/) · [Airdrops: Giving Money Away Is Harder Than It Seems (arXiv 2312.02752)](https://arxiv.org/html/2312.02752) · [Quest Love: blockchain loyalty programs (arXiv 2501.18810)](https://arxiv.org/pdf/2501.18810)
