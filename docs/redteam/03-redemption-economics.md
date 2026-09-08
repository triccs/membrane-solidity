# Red-team 03 — Redemption economics: what serving a redemption actually costs, and what it proves

Research date: 2026-09-06. Scope: Liquity V1/V2, crvUSD, MakerDAO/Sky PSM, Ethena USDe,
proof-of-reserve designs, flash-loan fakeability of a "served redemption".

---

## VERDICT (read this first)

**The correction was right, and it is worse than "closer to a par exchange."**

1. **Serving a redemption at par costs the server, in expectation, `max(0, depeg_spread) − redemption_fee`.**
   At peg that is **exactly zero**. Above peg it is **negative — the server profits**. It is a real
   cost only in the one regime where the stablecoin is already trading below par, i.e. the proof is
   *procyclical*: it is worthless as evidence in calm markets and only becomes expensive precisely
   when the system is already visibly stressed.

2. **"Capital permanently leaving to a third party" is factually wrong for every major CDP redemption
   mechanism.** In Liquity V1 the redeemed borrower's USD net worth is **unchanged to the penny** and
   their collateral ratio **improves**. In Liquity V2 the redeemed borrower ends up **strictly better
   off than neutral** — the fee stays in their trove. The only real loss is *forced deleveraging at a
   time you did not choose*, which is an optionality cost, not a principal cost.

3. **A single-transaction "I served a redemption" is fakeable for 0–30 bps** with a flash loan. It
   proves access to one block of atomic liquidity, which is rentable, not ownership of durable
   capital. This is the same class of defect as the Beanstalk ($182M) and MakerDAO-2020 governance
   flash-loan exploits: **any spot balance check with no time dimension is fakeable at ~0 marginal
   cost.**

4. **Practical ranking of proofs-of-substance** (cost-to-fake per claimed dollar):
   `(a) surrendered fee 100% >> (c) dwell 10–50 bps/period >> (b) served redemption 0–30 bps >>
   (d) quoted balance 0 >> (e) third-party depositors 0 (and actively misleading)`.
   **(a) is the only unfakeable one, but it has no leverage** — it proves substance equal to the fee
   and not one dollar more. **(c) dwell is the only candidate with useful leverage**, and it is
   rentable, not owned. See §5.

---

## 1. What a redemption does to the party redeemed against

### 1.1 Liquity V1 — dollar-neutral by construction

Redemption targets the **lowest-ICR trove first**, regardless of how far above the 110% minimum it
sits. Collateral is reduced by the USD value (at oracle price) equal to the debt cleared; debt is
reduced by the same nominal amount.
Source: https://docs.liquity.org/liquity-v1/faq/borrowing

Fee: `fee = (baseRate + 0.5%) × ETHdrawn`. `baseRate` decays with a **12h half-life**, spikes by
`redeemedLUSD / (2 × totalLUSD)` per redemption, floor 0.5%. **The redeemer pays the fee**, deducted
from the ETH they receive; it never touches the redeemed trove's books. Fee routes to LQTY stakers.
Source: https://docs.liquity.org/liquity-v1/faq/lusd-redemptions

Worked example — trove: 5 ETH @ $2,000 ($10,000 collateral), 5,000 LUSD debt, ICR 200%.
Redeemed for 1,000 LUSD:

| | Before | After |
|---|---|---|
| Collateral | 5.0 ETH = $10,000 | 4.5 ETH = $9,000 |
| Debt | 5,000 LUSD | 4,000 LUSD |
| **Net worth** | **$5,000** | **$5,000** |
| ICR | 200% | **225%** |

**Net worth unchanged. CR improves.** Liquity's own docs state borrowers redeemed against "do not
incur a net loss."
Source: https://www.liquity.org/blog/understanding-liquitys-redemption-mechanism

What the owner *actually* loses: **ETH upside exposure, involuntarily timed**. Redemptions cluster
exactly when LUSD is below peg — typically ETH downturns — so the deleveraging is forced at the worst
moment. That is an optionality loss, not a balance-sheet loss.

### 1.2 Liquity V2 (BOLD) — the borrower comes out *ahead*

| Dimension | V1 | V2 |
|---|---|---|
| Ordering | Lowest ICR first | **Lowest annual interest rate first**; ICR plays no role |
| Fee | `0.5% + baseRate`, 12h half-life | `min(0.5% + baseRate, 100%)`, **6h half-life**, steeper spike |
| Who keeps the fee | LQTY stakers (redeemer pays) | **The redeemed trove keeps it** |
| Small-trove griefing | possible | `unredeemable`/Zombie flag skips troves below MIN_DEBT |

V2 mechanics: `collFee = correspondingColl × redemptionRate`; the trove's collateral falls only by
`correspondingColl − collFee` while debt falls by the **full** amount. Liquity's own framing:
V1 `borrower_loss = fee + redeemer_gain`; V2 `borrower_loss = redeemer_gain` only.
Sources: https://docs.liquity.org/v2-faq/redemptions-and-delegation ,
https://github.com/liquity/bold/blob/a34960222df5061fa7c0213df5d20626adf3ecc4/contracts/src/TroveManager.sol ,
https://github.com/liquity/bold

> **CONTRADICTS INTUITION #1:** being redeemed against is not a loss. In V1 it is exactly neutral and
> improves your CR. In V2 it is a small *gain*. Any design that treats "I was redeemed against" or
> "I served a redemption" as evidence of sacrifice is mispricing the mechanism.

### 1.3 crvUSD — there is no redemption at all

crvUSD has **no mechanism analogous to redeeming against a borrower's collateral**. The peg tool is
**PegKeepers**, which only mint crvUSD into AMM pools when crvUSD > $1 and withdraw/burn when < $1.
They never touch individual positions; cost/risk sits with the protocol's debt facility, not
borrowers.
Source: https://docs.curve.finance/developer/crvusd/pegkeepers/overview

**LLAMMA soft-liquidation** is a continuous AMM rebalance, not a redemption: collateral is sold into
crvUSD as price enters a band, converted back on recovery.
Source: https://docs.curve.finance/developer/crvusd/llamma-explainer

Quantified hysteresis loss (this is the one mechanism here with a **real, unrecoverable** cost):

| Band count `N` | Median loss/day in soft-liq | Mean loss/day (fat tails) |
|---|---|---|
| N = 4–9 | **0.13%/day** | 1.1%/day |
| N = 36–50 | **0.009%/day** | 0.56%/day |
| N = 50 (Curve sim) | ~0.075%/day avg | — |
| N = 4, A = 50 | — | **worst-case round trip ≈ 11% of position** |

The 11% worst case is the basis for the 14% loan discount / 17% liquidation discount that caps CRV
max LTV at 83%.
Sources: https://github.com/saint-rat/curve-notebooks/blob/main/n_range_softliq_losses.ipynb ,
https://github.com/curvefi/llamma-simulator

> **CONTRADICTS INTUITION #2:** the mechanism that is *not* a redemption (LLAMMA) is the only one with
> a documented, material, realized loss. The mechanisms explicitly called "redemption" are neutral or
> positive for the party redeemed against.

### 1.4 MakerDAO / Sky PSM — a pure swap of one dollar-claim for another

Mechanics: `sellGem` (USDC→DAI/USDS) mints DAI 1:1 minus `tin`; `buyGem` (DAI/USDS→USDC) burns DAI
and releases USDC 1:1 plus `tout`.
`daiOut = usdcAmt·1e12·(1 − tin)`, `usdsIn = usdcAmt·1e12·(1 + tout)`.
Sources: https://mips.makerdao.com/mips/details/MIP29 ,
https://docs.spark.fi/dev/integration-guides/litepsm/how-it-works

Fee history: launched Dec-2020 with `tin` 1% decaying to 0.1% over 7 days, `tout` 0.1%. Both have
been governance-set to **0% for extended periods** and are **0 on the current Sky LitePSM /
UsdsPsmWrapper as of mid-2026**. Nonzero fees sweep to the `vow` surplus buffer.
Sources: https://github.com/makerdao/community/blob/master/governance/polls/USDC%20PSM%20Parameters%20Poll%20-%20December%2014%2C%202020.md ,
https://docs.spark.fi/dev/integration-guides/litepsm

**Neither direction is a loss to the PSM in par terms.** USDC→DAI: +$1 asset, +$1 liability.
DAI→USDC: −$1 liability, −$1 asset. What the PSM gives up is **composition/concentration risk**, not
value — DAI's USDC backing peaked above $3B (~50%+ of backing), which is precisely the exposure that
detonated in March 2023 when Circle's reserves froze at SVB.
Source: https://www.spark.money/glossary/peg-stability-module

### 1.5 Ethena USDe — par redemption, cost passed through in the quote

Only **whitelisted/KYC'd institutional counterparties** mint/redeem directly against
`EthenaMinting.sol` via signed EIP-712 orders at an oracle-quoted price. Retail exits via secondary
markets (Curve, Uniswap, Fluid).
Sources: https://docs.ethena.fi/technical-design/minting-usde ,
https://github.com/ethena-labs/bbp-public-assets/blob/main/contracts/contracts/EthenaMinting.sol

Redeemers receive backing assets roughly at par. Ethena's docs: **"Ethena earns no profit from
minting or redeeming USDe"** — slippage and hedge-execution costs are priced into the quote, no
separate protocol fee.
Source: https://docs.ethena.fi/overview/how-usde-works

What Ethena gives up on a redemption: it unwinds the matched short-perp hedge — funding P&L on the
closed short, exchange execution slippage, custodian/OES transfer friction. **No published bps
figure exists.**

Oct 10–11, 2025 stress episode: **~$1.9B redeemed in two days (~13% of the then-$14.6B float)**,
processed in an orderly fashion, Reserve Fund untouched. The headline **$0.65 print was confined to
Binance's internal orderbook-only oracle**; on-chain DEX pools held near $0.99 and the redemption
mechanism was never the constraint.
Sources: https://gov.ethenafoundation.com/t/usde-analysis-during-the-oct-10th-11th-volatility-event/706 ,
https://www.coindesk.com/markets/2025/10/11/ethena-s-usde-briefly-loses-peg-during-usd19b-crypto-liquidation-cascade

---

## 2. The par-exchange arithmetic — the crux

Vault surrenders asset X worth **$1.00** and receives **1 unit** of stablecoin S at par.

| Market price of S | Vault's realized P&L | Who arbitrages | Arb direction | Arb profit |
|---|---|---|---|---|
| **$0.97** (below peg) | **−3.0¢ (−3%)** — sold $1.00 of asset for $0.97 of market value | redeemer | buy S at $0.97 → redeem at par → receive $1.00 of X | **+3¢ − fee** |
| **$1.00** (at peg) | **0¢** — pure par exchange, zero economic transfer | nobody | — | 0 |
| **$1.02** (above peg) | **+2.0¢ (+2%)** — received $1.02 of market value for $1.00 of asset | minter | pay $1.00 of X → mint S at par → sell at $1.02 | **+2¢ − fee** |

**Corollary (confirmed, not refuted):**

> Serving a redemption is a real cost to the server **only** when S trades below peg, and that cost is
> **exactly `depeg_spread − redemption_fee`**. If `fee ≥ spread`, the redemption is a **wash or a net
> profit** to the server.

This is precisely why Sky/Maker ship a governance-settable `tout` and why Ethena prices slippage into
the quote — the fee is the defense, and it converts the cost to zero or negative.

**Actual depeg magnitudes to calibrate against** (mean absolute deviation, hourly panel 2020–2025):

| Stablecoin | Normal-regime MAD | Reversion half-life | Stress episode |
|---|---|---|---|
| USDC | **0.028%** (2.8 bps) | ~1.1 h | **−13% to ~$0.87** (Mar 2023, SVB) |
| USDT | 0.056% (5.6 bps) | — | — |
| DAI | **0.216%** (21.6 bps) | **~17.6 h** | followed USDC in Mar 2023 |
| USDe | — | — | $0.65 on ONE CEX oracle; ~$0.99 on-chain (Oct 2025) |

Sources: https://www.makroekonomika.lv/sites/default/files/2026-06/2_Leimane%26%20Kaulins.pdf ,
https://www.reuters.com/business/crypto-firm-circle-reveals-33-bln-exposure-silicon-valley-bank-2023-03-11/ ,
https://www.circle.com/pressroom/3-3-billion-of-usdc-reserve-risk-removed-dollar-de-peg-closes

> **CONTRADICTS INTUITION #3:** in normal conditions the cost of serving a redemption is **2–22 bps**,
> not "capital permanently leaving." A 5 bps redemption fee makes it free. A 25 bps fee makes it a
> profit centre.

---

## 3. Is serving a redemption fakeable with borrowed capital? — YES, for 0–30 bps

### Attacker cash flow, single atomic transaction

| # | Step | Cost |
|---|---|---|
| 1 | Flash-borrow asset X | **0 bps** (Balancer, Morpho Blue) / **5 bps** (Aave V3) / pool fee 5–30 bps (UniV3 flash swap) |
| 2 | Serve the protocol's redemption with X; receive S at par | **protocol redemption fee** (0 bps at Sky PSM today) |
| 3 | Sell S on a DEX for X-equivalent | **DEX slippage**, ~5–20 bps on a deep Curve pool for $10M |
| 4 | Repay flash loan + fee | — |
| | **Net cost to manufacture "I served a $10M redemption"** | **~5–30 bps ≈ $5k–$30k on $10M** |

**Leverage: ~330×–2,000× of claimed substance per dollar of real cost.** At peg with 0-fee
redemption on Balancer/Morpho flash liquidity, the marginal cost approaches **0**.

**Worse:** if S trades **above** peg, step 3 pays the attacker. The "proof" then has **negative cost**
— the protocol is paying people to generate evidence of their own solidity.

### What breaks it, ranked by robustness

| Defense | Effect | Robustness |
|---|---|---|
| **Non-atomic dwell / multi-block requirement** | Flash loans must repay same-block; forces the attacker to bear overnight price + liquidation risk | **Strong** — the only structural break |
| Redemption fee > value of what the proof unlocks | Makes the fake unprofitable, not impossible | Medium — depends on prize sizing |
| Thin S liquidity | Forces holding S across blocks → same as dwell | Medium — evaporates as liquidity grows |
| X has no flash market | Brittle; every liquid asset gets one | **Weak** |
| Depeg spread | Only bites below peg; zero or negative otherwise | **Weak / procyclical** |

### Precedent — spot balance checks are a known-broken pattern

- **Beanstalk, Apr 2022, $182M.** Flash-borrowed >$1B, deposited into the Silo to instantaneously own
  ~79% of voting weight, passed a malicious proposal, drained assets, repaid — one block.
  https://veridise.com/blog/audit-insights/flash_loan_governance_vulnerability_beanstalk_182m/
- **MakerDAO, Oct 2020.** BProtocol flash-borrowed $7M of MKR from dYdX to swing a whitelisting vote,
  then returned it.
  https://www.theblock.co/post/82721/makerdao-issues-warning-after-a-flash-loan-is-used-to-pass-a-governance-vote

**Conclusion:** a one-transaction served redemption proves the server could *rent* liquidity for one
block. It proves nothing about durable capital.

---

## 4. What real protocols use as proof that a party holds assets

| Mechanism | On-chain verifiable? | Cadence | Blunt verdict |
|---|---|---|---|
| **Chainlink PoR** | **Partial.** Cross-chain PoR (WBTC/BitGo) genuinely reads an on-chain address. Off-chain PoR is a DON-relayed custodian API report. | Deviation + heartbeat (WBTC ~10 min / 1%; TUSD 24 h / 5%) | **Theater for off-chain feeds.** Proves an address balance, never liabilities. Address lists are self-reported (Chainlink disclaims this). A custodian can flash assets into the monitored wallet before the snapshot and out after — undetectable between heartbeats. **Documented failure: TUSD's PoR circuit breaker did NOT trip on Prime Trust's real ~$80M loss**; it later tripped on an unrelated API glitch. https://docs.chain.link/data-feeds/proof-of-reserve , https://www.spark.money/research/stablecoin-real-time-attestation-chainlink |
| **MetaMorpho / Morpho curator** | Verifiable: market allocations, supply caps, timelocked config, share price. **Not** verifiable: the curator's off-chain diligence on collateral quality. | Real-time | **Transparency stops one layer above where it mattered.** Nov 2025 Stream Finance (xUSD): on-chain isolation held, yet ~15 vaults and Elixir's deUSD (65% of backing lent to Stream) absorbed hundreds of millions, because oracles hardcoded xUSD at $1 and allocation calls were opaque human judgment. https://tokenintel.org/reports/stream-finance-post-mortem-2026-05-21.html , https://pharos.watch/learn/case-studies/stream-elixir-contagion-2025/ |
| **Aave aToken accounting** | **Fully verifiable** — `totalSupply()` vs pool underlying, every block. | Real-time | **Not theater — the gold standard** for on-chain-native assets. Degrades to attestation-grade the moment RWA/off-chain treasury enters a market. |
| **Ethena USDe** | **No.** Dashboard self-reported; custodian attestations cover exchange-held collateral *existing*. | Monthly custodian attestation | Low-confidence by design: no Big-4 audit, no independent verification of funding P&L or counterparty concentration; nothing verifiable between attestations. https://stableregistry.com/research/usde-risk-assessment-2026/ |
| **Circle USDC / Tether USDT** | **No** — off-chain, CPA-signed. | USDC monthly (Deloitte); USDT quarterly (BDO, agreed-upon-procedures) | **Attestation ≠ audit.** A two-instant snapshot of one management assertion, not a GAAP audit of controls/custody. Neither issuer has published a completed full financial-statement audit of reserves as of mid-2026. Point-in-time reporting invites window dressing by construction. https://www.spark.money/tools/stablecoin-audit-transparency-comparison |
| **ZK-PoR (Binance / Vitalik design)** | Math is strong (zk-SNARK proves no negative-balance leaf in a Merkle tree of liabilities); asset side is still a self-reported wallet list. | Periodic snapshots | Vitalik's critique is the whole-category verdict: **PoR without proof-of-liabilities is meaningless** — you can prove $1B of assets while owing $2B, and no scheme above checks the liability side. https://crypto.news/vitalik-buterin-proposes-zk-snarks-to-strengthen-merkle-trees-proof-of-reserves/ , https://chainscorelabs.com/protocol/chainlink/risks-and-controversies/proof-of-reserve-verification-depth-and-false-assurance |

**The one-line takeaway for design:** every production "proof of reserves" in the market is a
**point-in-time asset snapshot with no liability side**. The only mechanism in the survey that is
continuously and fully verifiable is Aave-style on-chain accounting of an on-chain-native asset —
and that works because there is nothing off-chain to lie about, not because the proof is clever.

---

## 5. Ranking the candidate proofs-of-substance

Metric that matters: **cost-to-fake per dollar of claimed substance**, and whether the fake survives
atomicity.

| Rank | Candidate | Cost to fake (per $1 claimed) | Survives flash loan? | Where it fails |
|---|---|---|---|---|
| **1** | **(a) Surrender a fee/payment permanently** | **100% of the fee** — unfakeable | **Yes — breaks it** | **No leverage.** It proves substance *equal to the fee* and not one dollar more. It is a costly signal of *willingness to pay*, not evidence of a balance sheet. A sponsor can pay it for you. An attacker with a large enough prize simply pays it — then it is a price, not a gate. |
| **2** | **(c) Capital locked for a dwell period** | **~10–50 bps** per period (7 days @ 8% money-market rate ≈ **15 bps**) → ~660× leverage | **Yes — breaks it** (must repay same block) | **Rentable, not owned.** Proves *access to capital across time*, not ownership. Weak if the snapshot schedule is predictable (borrow, dwell over the checkpoint, return). Multi-block snapshots raise cost to holding-period price risk + carry — they make gaming risk-bearing, not impossible. https://arxiv.org/pdf/2505.00888 |
| **3** | **(b) Serve a redemption at par** | **0–30 bps** at peg; **NEGATIVE above peg** | **No — fully flash-loanable** | **Procyclical and sign-flipping.** Cost = `max(0, depeg) − fee`. Zero in calm markets (when you most need the evidence); negative above peg (the protocol pays for its own "proof"). Atomic in one tx, so it never demonstrates holding. See §3. |
| **4** | **(d) Quoted / previewed balance** | **0** | **No** | **Worthless.** A view function returns whatever the queried contract computes. If the queried vault is attacker-controlled, the number is arbitrary. Even for honest ERC-4626 vaults, `previewRedeem`/share price is manipulable by donation/inflation, and any spot `balanceOf` is a flash-loan snapshot. Same defect class as Beanstalk. |
| **5** | **(e) Third-party depositors present** | **gas only** (Sybil N addresses) | **No** | **Worst — actively misleading.** Costs nothing to fake, and worse than (d) because it *looks* like independent due diligence. It also inverts the risk: it uses other people's money as collateral for your claim. Exactly the Stream/deUSD failure — depositors were plentiful and present; the backing was fictitious. Third-party presence proves other people were fooled, not that assets exist. |

### Design implications

- **Combine (a) + (c), not either alone.** The fee gives an unfakeable floor with no leverage; the
  dwell gives leverage but is rentable. Together: `fee` bounds the minimum real sacrifice, `dwell`
  bounds the minimum non-atomic exposure. Neither alone is sufficient.
- **Do not use (b) as a gate.** If you must count served redemptions, count them only when the
  stablecoin is *below* peg and charge a redemption fee — otherwise you have built a mechanism that
  rewards attackers for producing evidence.
- **Never accept (d) or (e) as evidence of anything.** Treat a quoted balance as a display value and
  third-party depositors as a *correlated-risk* signal, not a solvency signal.
- **Every proof above is asset-side only.** None of them, including ours, checks liabilities. If a
  counterparty can hold the asset while owing more elsewhere, the proof is uninformative about
  solvency regardless of how expensive it is to produce.

---

## Contradictions of common intuition — summary

| # | Common intuition | Reality |
|---|---|---|
| 1 | Being redeemed against is a loss | Liquity V1: exactly **neutral**, CR *improves*. Liquity V2: borrower ends **ahead** (keeps the fee). |
| 2 | The named "redemption" mechanisms are the costly ones | crvUSD, which has **no redemption at all**, is the only one with a documented material realized loss (0.009–0.13%/day median soft-liq; ~11% worst-case round trip at N=4). |
| 3 | Serving a redemption is capital permanently leaving | It is a par exchange. Cost = `max(0, depeg) − fee` = **2–22 bps in normal regimes, 0 or negative with a modest fee.** |
| 4 | Proof-of-reserves proves solvency | It is an asset-side, point-in-time snapshot with **no liability side**. Chainlink's own TUSD feed did not trip on Prime Trust's real ~$80M loss. |
| 5 | On-chain transparency prevented the 2025 curator blowups | Morpho's on-chain isolation held perfectly and ~15 vaults still ate hundreds of millions, because the opaque layer (collateral quality, hardcoded $1 oracles) was never on-chain to begin with. |
