# Red-team 05 — Subsidy farming and rate gaming: how zero-rate conditions and market-derived reference rates break

Research date: 2026-09-06. Scope: the historical record of (a) subsidised/zero-rate borrow programs
that were farmed, (b) utilisation and interest-rate manipulation, (c) rate/index/share-price used as
an oracle, (d) reflexive self-referential pricing, (e) wash activity against usage-measured benefits,
(f) attacker cost-of-capital arithmetic, (g) whether "productively deployed" is decidable on-chain.

Relevant to the carry-spine design: **zero borrow interest for "productively deployed" debt** +
**a market-derived reference rate**.

---

## VERDICT (read this first)

**1. "Is this capital productively deployed?" has never been made verifiable on-chain without an
allowlist. Not once.** The strongest existing approximation — Gearbox credit accounts — does not
verify productivity at all; it verifies *custody* (the funds never leave a contract the protocol
controls) and *destination* (a DAO-voted, audit-gated adapter list). Custody ≠ use. Any usable
adapter set must include a DEX, and a DEX adapter is a universal escape hatch: swap the debt into a
stablecoin inside the credit account and sit. See §7. If the design needs "productive" to be a
*predicate*, the honest answer is that it will be an allowlist, and it should be named as one.

**2. Every heuristic proxy for "real usage" ever deployed was farmed inside one incentive cycle.**
Compound's COMP-by-interest-paid lasted **15 days** (Jun 15 → Jun 30, 2020) before governance had to
rewrite the formula; ≥80% of outstanding DAI borrow was measured as recursive self-borrowing, and
DAI supplied to Compound reached **3x all DAI in existence**. The fix did not kill recursion — it
relocated it. See §1, §2.

**3. The attacker's budget scales with loan size; the cost of faking eligibility does not.** Faking
costs are essentially fixed (a contract deployment, gas, sybil addresses at cents each). The avoided
interest is `X · r`. Therefore the fake-to-budget ratio grows **linearly in X**, and the mechanism is
strongest exactly where it matters least. **Any eligibility predicate whose evasion cost is
size-independent is unconditionally gamed at scale.** The only predicates that survive are ones whose
evasion cost scales with X — i.e. require real capital genuinely at risk, proportional to the loan.
See §21–§23.

**4. A truly perpetual zero-rate loan of X is economically a grant of X.** PV of a perpetuity of
`X·r` discounted at the borrower's own cost of capital `r` is exactly `X`. So the *one-time* rational
spend to secure permanent eligibility approaches the entire principal, not the annual carry. Size the
eligibility gate against that number, not against `X·r`. **Counterintuitive.** See §22.

**5. A market-derived reference rate has two failure modes, and DeFi has hit both.** Reflexivity if
the protocol becomes large enough to move the market it reads (Sky/Spark: sets its own SSR *and*
supplies up to $50M/day into Aave explicitly to keep rates low — §17). Staleness-and-wrongness if it
does not (GHO's administered rate depegged it to ~$0.95–0.97 in 2023 and needed eight rate proposals
in eight months — §19). **A non-reflexive rate is not safe; it is just wrong more slowly.**

**6. The only fix with regulatory precedent is a usage cap, not a better formula.** IOSCO's 2023
"inverted pyramid" finding on Term SOFR: if referencing volume grows large relative to the underlying
transaction volume, the benchmark is undermined regardless of methodology. Their remedy is
**licensing restrictions on who may reference the rate** — i.e. bound the referencing notional against
the reference market's own depth. LIBOR's trimmed mean was demonstrably insufficient alone. See §20.

**7. Practical ranking of eligibility predicates, by cost-to-fake per claimed dollar:**

| Predicate | Cost to fake per $1 claimed | Verdict |
|---|---|---|
| Spot balance / snapshot in an approved venue | ~0 (flash loan, 0–5 bps for one block) | Worthless. Beanstalk class. |
| Destination-contract allowlist (Gearbox) | ~0 marginal; one-time gas ($30–90) | Verifies custody only |
| Time-weighted balance in approved venue | forgone yield spread × duration; often **0 or negative** | Weak unless the venue underpays |
| "Deployed" measured by LP/receipt-token holding | one wrapper deployment, then 0 | Wrapper holds idle funds, passes |
| Real capital at risk proportional to X (junior tranche, first-loss) | scales with X | **Only class that survives** |
| Governance/curator judgement | political, not economic | Honest allowlist; name it |

---

## 1. Zero-rate / subsidised borrow programs that were farmed

### §1 — Compound COMP, June 2020: the canonical case, gamed in 15 days

COMP was distributed to **borrowers as well as suppliers**, pro-rata to *interest paid*. That made
the effective borrow rate negative for any asset where COMP emissions exceeded interest.

| Metric | Before (Jun 15, 2020) | Peak (Jun 22) | After Prop 011/012 (Jul 2) |
|---|---|---|---|
| BAT supplied | ~$1.89M | **$333M** | $155M → $24M within days |
| BAT borrowed | — | $292M | $126M → $2M |
| BAT borrow APY | — | 14%+ | **0.17%** |
| ZRX supplied | ~$63M | ~$141M | — |

At peak, Compound held **63.5% of BAT's entire circulating market cap**. Gauntlet's own analysis on
the Compound forum put a *lower bound* of **≥80% of outstanding DAI borrow as 1-step recursive
self-borrowing**, with theoretical max leverage `1/(1−cf)` = 4x at a 75% collateral factor. DAI
supplied to Compound reached **3x all DAI in existence**; supply+borrow combined hit $1.4B = **7.7x**
DAI supply. One traced entity inflated measured TVL by **$82.6M** across five loop iterations using
fresh addresses, harvesting ~$550k of COMP; **≥25% of a $336M supply increase was funded by borrowing
from the same protocol.**

- https://www.comp.xyz/t/comp-distribution-speeds/899/21
- https://inca.digital/intelligence/tvl-inflation/
- https://www.coindesk.com/tech/2020/06/30 , https://doseofdefi.com/p/comp-comp-comp
- https://www.bankless.com/yield-farming-games

**Counterintuitive:** the governance fix (distribute by *dollars borrowed* rather than *interest
paid*) did **not** eliminate recursion. It moved it out of BAT/ZRX and into DAI, where it recovered
within days of a 20% reward cut. Changing the numerator of a usage metric relocates the farm; it does
not close it.

### §2 — Avalanche Rush / Aave-Benqi recursive loops, Aug 2021 →

$180M AVAX liquidity-mining program announced 2021-08-18; Benqi hit $1B TVL in a week. Contemporary
write-ups document explicitly negative real borrow rates (deposit AVAX at 8%, reward-APY on borrow
32% vs 5–9% actual interest). Notably the loop **outlived the incentive program by years**: a Feb
2023 Aave ARFC shows the sAVAX/wAVAX recursive strategy still yielding ~23.9% APY, with governance
actively tuning `Uoptimal` and the rate slope *specifically to price the loop out*.

- https://governance.aave.com/t/arfc-avalanche-wavax-interest-rate-upgrade/11561

**Takeaway for us:** the rate curve became the anti-farming instrument of last resort. If our design
pins the rate at zero for a qualifying class, we have surrendered that instrument for that class.

### §3 — Anchor Protocol (Terra/UST): the mirror-image failure. **Counterintuitive.**

Anchor's ~19.5–20% deposit rate was subsidised from a Yield Reserve. By late Jan 2022 deposits
(~$6.1B) massively exceeded borrows (~$1.5B), burning **$1.25–2M UST/day**; the reserve fell from
$73.4M (2021-12-26) to $37.9M in a month, took a **$450M** LFG top-up on 2022-02-18, then fell
$505M → $331M over 48 days (~$3.6M/day). Anchor emitted ANC *to subsidise borrowing* specifically to
rebalance, and ANC's price collapse ($3.50 → $1.63) blunted it.

The failure was **not** over-farming of a borrow subsidy — it was **too few takers for the subsidised
side**. A subsidy program can die from either direction, and the direction is set by which side you
subsidise relative to organic demand.

- https://thedefiant.io/news/defi/anchor-yield-reserve
- https://www.coindesk.com/markets/2022/01/28

### §4 — Alchemix, Abracadabra: 0% is real, and the loop is *officially productised*

Alchemix offers literal 0% interest at up to 90% LTV; the debt is repaid by vault yield and
Transmuter flow. Its own docs market "yield looping" as an **intended** use case. Abracadabra ships
a "Leverage Up" button that atomically loops ibTKN → MIM → swap → redeposit to ~10x. Abracadabra's
fee history shows the classic boom/bust: ~45% of ~$100M lifetime fees came from the one-time borrow
fee, concentrated almost entirely in Sep 2021–Feb 2022, collapsing after UST. A separate March 2024
CauldronV4 exploit ($6.49M) abused the borrow-share/asset accounting via `repayForAll` distorting
`totalBorrowAssets : totalBorrowShares`.

- https://threesigma.xyz (Abracadabra Mar-2024 exploit analysis)

**Relevant governance posture note:** Alchemix and Abracadabra chose to *sanction and productise* the
loop rather than police it. That is a coherent third option and cheaper than a detection arms race.

### §5 — Ethena/Aave sUSDe looping: the loop destroys its own yield

sUSDe yield > USDC borrow rate created a recursive arb reaching 8–10x effective leverage and 30%+ APR
at peak; the PT-sUSDe/Pendle variant reached ~9x (88.9% max LTV under e-mode) and ~60.8% theoretical
yield. **The mechanism is self-destroying by construction**: every dollar looped forces Ethena to
short more perp notional, compressing funding rates and therefore compressing the yield that funds
the loop. Chaos Labs flagged **$4.7B** of Ethena-linked Aave exposure as reflexive, with ~50% of USDe
supply in Aave leveraged loops. Outcome: earnings **−95% Q3→Q4 2025**; USDe supply **−70%
($14.8B → $4.44B) over 7 months to May 2026**; by April 2026 basis trading was **0.5% of backing**,
down from ~80% in early 2025. During the October 2025 unwind, loopers facing Aave margin calls could
not use the 7-day unstake cooldown and dumped sUSDe at **0.5–1.5% discounts to NAV**.

- https://aave.com/blog/ethena
- https://blockeden.xyz/blog/2026/03/13/ethena-usde-systemic-defi-collateral-concentration-risk/

### §6 — Iron Finance / TITAN, 2021-06-16: reflexive collapse, no exploit

IRON's redemption arbitrage used a stale **10-minute TWAP** of TITAN while TITAN's spot crashed, so
redemptions minted ever more near-worthless TITAN, crashing it further. TITAN went $65 → ~$0 in
hours; ~$2B TVL to near zero in a day. Confirmed by the team's own postmortem as a **design flaw, not
an exploit**.

- Iron Finance postmortem (2021-06-17); Federal Reserve FEDS Notes 2022-06-02; SSRN (Saengchote)

---

## 2. Utilisation and interest-rate manipulation

### §7 — Aave CRV squeeze (Avi Eisenberg), 2022-11-13→22

Borrowed 68M+ CRV (>30% of Aave's CRV liquidity) and dumped it. Draining essentially all liquidity
spiked the CRV borrow APR to **~300%**. The squeeze failed (CRV rebounded 75%, costing Eisenberg
~$20M) but still left **~$1.6M** (2.456M CRV) of bad debt.

- https://medium.com/@eigenphi/an-in-depth-analysis-of-how-aaves-1-6-million-bad-debt-was-created-ab74027ea108
- https://arxiv.org/html/2302.04068

### §8 — dTRINITY dLEND liquidity-index manipulation, 2026-03-18. **The most directly relevant incident in this document.**

Attacker drained the cbBTC pool down to **2 scaled units** of total supply, then repaid a flash loan
whose premium was large relative to that near-zero denominator. Aave's
`cumulateToLiquidityIndex` computes `premium / totalLiquidity`, so the index jumped
**6,226,622-fold in one transaction** — and because Aave liquidity indexes are **monotonically
increasing, the inflation was permanent**. A pre-positioned 1-scaled-unit balance became phantom
collateral: **$257,328.63** of undercollateralised dUSD borrowed plus a **$786,000** aToken
insolvency across 127 deposit/withdraw cycles.

- https://sit-cybersecurity.com/dtrinity-dlend-index-manipulation/

**Why it matters here:** this is the ERC-4626 donation attack performed against a *rate/index*, not a
vault share price. If our reference rate is derived from any `numerator / denominator` over live
protocol state, the denominator is an attack surface, and a monotonic accumulator makes the damage
**irreversible**.

### §9 — KelpDAO rsETH aftermath, 2026-04-20: utilisation weaponised by contagion

After ~$292M was drained, panicked withdrawals >$6B pushed Aave ETH/USDT/USDC pools to **100%
utilisation**, locking depositors out and forcing ~$300M of borrowing against their own trapped
funds. Not a deliberate rate attack — include as evidence that utilisation reaches pathological
values *without* anyone targeting it.

- https://coinmindai.com/kelpdao-hack-triggers-300m-aave-borrowing/

### §10 — UwU Lending → crvUSD upward depeg, 2024-06-10→12. **Counterintuitive.**

A liquidation cascade drove abnormal crvUSD demand; PegKeeper V2's **own deviation-check circuit
breaker blocked supply expansion during the spike**, pushing crvUSD *above* peg. Because siloed Curve
Lend markets price collateral against crvUSD rather than USD, the upward depeg falsely marked
unrelated collateral (e.g. sUSDe) as devalued and triggered liquidations in markets with no
connection to the original exploit. **A safety circuit breaker was the proximate cause of the
cross-market damage.**

- https://llamarisk.com/research/crvusd-incident-report-20240612

---

## 3. Rate-as-oracle: internal exchange rates and indexes consumed as prices

Every incident below shares one primitive: **a value computed as `assets ÷ shares` (or
`premium ÷ liquidity`) is trusted as a price, and the denominator can be driven near zero before the
numerator is inflated by donation.**

| # | Incident | Date | Loss | Mechanism |
|---|---|---|---|---|
| §11 | **Cream Finance / yUSD** | 2021-10-27 | **$130M** | Flash-borrowed $500M DAI → yUSD, withdrew most of the underlying 4-Curve LP basket to shrink the denominator, then **donated** ~$8.4M of LP directly to the yUSD contract. `pricePerShare` doubled; Cream read it as the crYUSD collateral price. Yearn recovered $9.4M. |
| §12 | **Sonne Finance** (Compound-V2 fork, Optimism) | 2024-05 | **~$20M** | Permissionlessly created empty market; flash-loaned and directly transferred ~35.5M VELO so the single wei of market token was priced at the whole donation, then exploited redemption rounding. Team's own postmortem: "the known donation attack." A whitehat recovered the remainder for ~$100 of gas. |
| §13 | **Venus / wUSDM** (zkSync) | 2025-02 | ~86 WETH | Loop-minted wUSDM, donated redeemed USDM into the low-liquidity 4626 vault, inflating PPS ~1.7x. |
| §14 | **Resupply** | 2025-06 | **$9.56–9.8M** | A crvUSD-wstUSR pair went live with a **$10M debt cap while the underlying vault held zero deposits**. 1h35m later: donate 2,000e18 crvUSD, deposit 2e18 to mint one wei of shares. `1e36 / oracle.getPrices()` **floored to zero**, and the solvency check read zero as *maximally safe*. Full $10M cap borrowed against one wei. **Counterintuitive: an arithmetic floor-to-zero was interpreted as "well within LTV".** |
| §15 | **Morpho PT-reUSD** | 2026-08-25 | **$36.39M liquidated**, ~$360K attacker profit | Wallet `0x854e…690d` bought YT-reUSD aggressively, pushing reUSD implied APY to ~20%. PT/YT move inversely, so PT-reUSD devalued. Morpho's **15-minute TWAP** on a thin long-dated PT pool (3.1M PT held vs 5.4M PT pushed in) absorbed the manipulated price inside the window, tipping a 90.9%-LTV borrower. Same actor (linked by shared gas-payment patterns) performed the liquidation. |
| §16 | **dTRINITY dLEND** (see §8) | 2026-03-18 | $1.04M | Aave `liquidityIndex` — an internal accounting rate — is the multiplier for every aToken redeemable balance, i.e. a rate consumed as an oracle. |

Sources: https://medium.com/cream-finance/post-mortem-exploit-oct-27-507b12bb6f8e ·
https://immunefi.com/blog/bug-fix-reviews/hack-analysis-cream-finance-oct-2021/ ·
https://www.zealynx.io/research/web3-attack-vectors/erc4626-inflation ·
https://www.openzeppelin.com/news/erc-4626-tokens-in-defi-exchange-rate-manipulation-risks ·
https://www.cryptotimes.io/2026/08/25/morphos-15-minute-twap-oracle-exploited-in-36-4m-liquidation-attack/ ·
https://docs.euler.finance/security/attack-vectors/donation-attacks/

**Convergent mitigations:** virtual shares / decimals offset; min(TWAP, spot); internal balance
accounting instead of raw `balanceOf`; caps bounded to *real circulating share count*; and — the one
Resupply proves is mandatory — **never let a market go live with a nonzero debt cap against a
zero-deposit vault**.

---

## 4. Reflexivity: the measurement moves the measured

```
      Sky sets SSR (administered) ──┐                 ┌── Aave / Morpho market rate ──┐
                                    ├─ funds SparkLend│                               │
      Spark Liquidity Layer ────────┘  via D3M        └── suppressed by Sky's OWN ────┘
      deploys ~$2.5B externally                           $50M/day supply, then read
                                                          back as "the market rate"
```

### §17 — Sky/Spark: a protocol that became the market it references

SparkLend's USDS borrow rate is **utilisation-independent** — D3M mints USDS on demand, so
utilisation can never move the rate; the SSR is the upper bound. Simultaneously the Spark Liquidity
Layer deploys **~$2.5B** into Aave, Morpho, CeFi and RWAs, and on Aave's USDS listing supplied **up to
$50M/day** with the explicitly stated effect of *"keeping borrowing rates low."* Sky therefore both
sets its administered rate **and suppresses the external rates that rate is benchmarked against**.
Guardrails are allowlist-shaped, not damping-shaped: pre-approved venues, per-venue `maxSlippage`
floors, per-venue rate-limit keys that revert until set. **Nobody in DeFi excludes own-protocol flow
from a reference rate.**

- https://docs.spark.fi/products/spark-liquidity-layer · https://alearesearch.io/reports/perspectives/spark

### §18 — crvUSD PegKeeper: self-reference written into the rate formula

The borrow rate is a function of crvUSD price **and** `DebtFraction` = PegKeeper debt ÷ total debt —
but PegKeeper debt is uncollateralised crvUSD the protocol itself minted. Boneh (arXiv 2407.13232 /
SSRN 4844212) calls this "an artificial utilisation signal that informs the interest rate, and is
subject to sustained offset": if PegKeepers exhaust their counterassets the signal **pins**, and only
a governance `sigma` change unsticks it. The paper's proposed fix is a **PID controller (damping)**,
not a different reference.

- https://arxiv.org/pdf/2407.13232

### §19 — GHO: the counterexample. **Counterintuitive.**

GHO's rate is *not* reflexive — Aave governance sets it statically — and that is exactly why it
depegged to **~$0.95–0.97 in 2023**: the low administered rate lagged Sky's DSR hike, users borrowed
GHO and rotated into sDAI, and governance chased the market with **eight rate proposals in eight
months**, overshooting by April 2024 to the most expensive stablecoin borrow on Aave.
**A non-reflexive rate is not safe; it is just wrong more slowly.**

### §20 — TradFi's answer, and the part everyone forgets

**LIBOR:** interquartile trimmed mean (top 4 / bottom 4 discarded), from a *hypothetical* question,
with **no requirement to corroborate against any transaction**, submitted by banks holding large
positions indexed to it. Barclays settled at **$453.6M**; SocGen paid a **$475M** CFTC penalty (2018);
industry-wide fines ran to roughly **$9B**. Barclays' submissions were often *in the discarded
quartile* and still mis-stated its true funding cost — **trimming alone is demonstrably
insufficient.**

**Wheatley (2012) fixes:** mandate a transaction-data hierarchy behind each submission; delete
thinly-traded currency/tenor pairs; publish individual submissions on a **3-month lag** to kill the
signalling incentive.

**The fallback problem is what actually killed LIBOR, and it is the one that will bite us.** ARRC's
closing report states a fully transactions-based LIBOR **could not be produced** — panellists kept
falling back to expert judgement, then began *leaving the panel*. **Volume-threshold benchmarks fail
by depopulation, not by manipulation.** Any "if insufficient real transactions, fall back to X" clause
in our reference rate *is* the rate, in the regime that matters.

**SOFR:** ~**$1T/day** across thousands of cleared repo transactions; the NY Fed publishes per-segment
volume and rate-distribution statistics daily so users can audit robustness in real time.

**IOSCO 2023-07-03, the "inverted pyramid" — the only regulator-documented reflexivity fix:**
referencing volume far exceeding underlying transaction volume undermines the benchmark regardless of
methodology. On Term SOFR: *"If reference to Term SOFR rates were to become too widespread, at the
expense of trading in the underlying SOFR derivatives markets, it would undermine the Term SOFR rates
themselves."* Recommended remedy: **licensing restrictions limiting which products or user groups may
reference the rate**, keeping usage proportionate to the market it measures.

- https://www.newyorkfed.org/medialibrary/media/research/staff_reports/sr667.pdf
- https://www.newyorkfed.org/medialibrary/Microsites/arrc/files/2023/ARRC-Closing-Report.pdf
- https://www.iosco.org/library/pubdocs/pdf/IOSCOPD738.pdf

**Transferable fixes, ranked by strength of evidence:**

| Rank | Fix | Precedent | Does DeFi do it? |
|---|---|---|---|
| 1 | **Cap reference share** — bound referencing notional against the reference market's own depth | IOSCO / Term SOFR | No |
| 2 | **Exclude own-protocol flow** from the reference | — | **No. Sky is the standing counterexample.** |
| 3 | **Damping / PID** rather than a direct read | crvUSD's own proposed remedy | Proposed, not shipped |
| 4 | **Lag publication** of components to kill signalling | Wheatley 3-month lag | No |
| 5 | Trimming | LIBOR | Insufficient alone — proven |

---

## 5. Wash activity: manufacturing the measured usage

### §21 — LooksRare, the cleanest natural experiment in DeFi

Two independent studies converge. arXiv 2212.01225 / IEEE (data to Jan 2022): wash trading was
**84.79% of LooksRare's total volume**; $3.32B of the $3.4B of wash volume detected *across all NFT
markets studied* was LooksRare alone (**97.4%**). ACM 2024 (doi 10.1145/3589335.3651580, data to
2023): **94.5% of ETH volume** (22.1% of trade count), peaking at **98.2% in Jan 2022**, falling to
69.5% by Jan 2023 as emissions stepped down.

**Cost-to-reward, measured:** 80% of LooksRare wash operations closed positive; mean gain on
successful runs **$1.055M** vs mean loss on failed runs **$3,374** — a **>300:1 asymmetry**. One
traced pair traded the same NFT 8 times for 5,733 ETH of notional in under an hour, paid 114.65 ETH
of fees + 0.356 ETH gas (**~$390K**), and claimed 388,641 LOOKS worth **~$1.49M**:
**net $1.1M on $390K of cost, a 3.8x return on faking.**

**Counterintuitive and load-bearing:** the *same NFTs, same transfer semantics, same chain* — OpenSea
and Blur, which paid **no volume reward**, showed wash rates of 0.5%/25.1% and 9.0%/29.9%
(count/volume) versus LooksRare's 22.1%/94.5% and X2Y2's 84.2% (volume). **The reward mechanism is
the causal variable, isolated by direct comparison.** Measuring usage *creates* the usage.

- https://arxiv.org/pdf/2212.01225 · https://doi.org/10.1145/3589335.3651580
- https://elenahoo.medium.com/looksrare-washing-trading-reward-simulation

dYdX runs a Chaos Labs wash-detection module explicitly because its trading-rewards program "creates
incentives for wash trading"
(https://chaoslabs.xyz/posts/dydx-chain-launch-incentives-program-wash-trading-detection).

### §22 — TVL inflation and points farming

Blast TVL peaked at **$2.2B in June 2024**, one month pre-TGE, and collapsed to **$65M (−97%)** within
weeks of the points-to-token conversion. Blast's own sybil mitigation zeroed wallets with
batch-creation / identical-funding patterns and haircut ambiguous ones to ≤50% — i.e. the team itself
judged a material share of that $2.2B as farmed. EigenLayer recursive restaking (looping LRTs like
eETH back into restaking) is mechanically confirmed but not publicly quantified; the eETH depeg showed
these loops unwind in minutes.

- https://defillama.com/protocol/blast-pre-launch-farm

### §23 — Sybil capture, and why publishing your heuristic is fatal

| Airdrop | Sybils identified | Share |
|---|---|---|
| Arbitrum (2023-03) | 148,595 confirmed of 624,136 EOA recipients | **21.8% of tokens (~253M ARB)**; a wider "same-person" cluster of 279,328 addresses captured **47.96% / 557M ARB** |
| LayerZero (2024-05) | 2M flagged → **803,093 confirmed** | ~13% of pool; confirmed sybils cut to 15% of allocation |
| Optimism | >17,000 wallets disqualified | 6.83% of eligible wallets |
| zkSync Era | 21,877 wallets in one ring | traded a closed-source token P2P on a private DEX to fake activity |

Per-address cost was a handful of L2 transactions (cents) against ARB then trading $1.20–1.80 —
**capture-to-cost ratios in the thousands-to-one.**

**Counterintuitive:** Arbitrum's anti-sybil heuristics (all txs within 48h, balance <0.005 ETH,
single-contract interaction) were **published**, and the GitHub thread documents them being
reverse-engineered in real time — a 99-address Disperse.app fan-out built explicitly around the
disclosed rules netted 63,500 ARB. **A published eligibility predicate is a specification for
satisfying it cheaply.** This applies directly to an on-chain "productively deployed" predicate,
which is *necessarily* public because it is enforced in a verifiable contract.

- Arbitrum Foundation sybil-detection repo; mirror.xyz/x-explore.eth analysis

### §24 — Flash-loan gaming of instantaneous metrics

**Beanstalk, 2022-04-17:** ~$1B of Aave flash loans → BEAN/3CRV LP → **>78% of governance weight in
one block** → pre-staged `emergencyCommit()` bypassing the timelock → **~$182M** drained, ~$76–80M
net, all inside **13 seconds / one block**. Cost was flash fee + gas on $1B notional against a
$76–80M payout: **hundreds-to-one.** MakerDAO 2020 (B.Protocol, 50,000 ETH flash loan → 13,000 MKR →
cast a vote) is the two-year-earlier demonstration.

**The reward-side analogue, at code level:** Code4rena 2024, Phi protocol
(github.com/code-423n4/2024-08-phi-findings/issues/194) — attacker buys (flash-loanable) shares,
triggers `CuratorRewardsDistributor.distribute()` mid-callback while holding the inflated balance,
claims a disproportionate reward, dumps in the same tx; the `SHARE_LOCK_PERIOD` was bypassed because
the lock-timestamp update was ordered *after* the exploitable external call.

**Standard mitigations** (OWASP SCWE-101 and the governance literature): snapshot at **proposal-creation
block**, not vote/execution; mandatory timelock; vote-escrow locking (structurally unsatisfiable by a
flash loan); and **time-weighted balances** — a 2026 paper argues a ~100-block / 1–7-day averaging
window reduces flash-loan influence to ~1/100th weight without imposing illiquidity costs on honest
participants, and is strictly superior to lock-ups.

---

## 6. Cost-of-capital arithmetic: what the attacker will rationally spend

### §25 — The recurring budget

An attacker seeking a zero-rate loan of `X` while avoiding a benchmark rate `r` saves `X · r` per
year. That is the ceiling on rational **annual** spend on faking eligibility.

| Loan size `X` | avoided r = 1% | avoided r = 5% |
|---|---|---|
| **$1M** | $10,000/yr — **$27/day** | $50,000/yr — **$137/day** |
| **$10M** | $100,000/yr — **$274/day** | $500,000/yr — **$1,370/day** |
| **$100M** | $1,000,000/yr — **$2,740/day** | $5,000,000/yr — **$13,699/day** |

### §26 — The one-time budget is far larger than the carry. **Counterintuitive.**

If eligibility, once obtained, is durable, the attacker is not buying an annual saving — they are
buying a **perpetuity**. PV of `X·r` per year discounted at the borrower's own cost of capital `d`:

```
PV = X·r / d        and if d = r (they discount at the rate they avoided):        PV = X
```

**A perpetual zero-rate loan of X is economically a grant of X.** The rational one-time spend to
secure permanent eligibility approaches the **entire principal** — $100M, not $5M/yr. Any gate that
can be passed once and then coasted on must be priced against `X`, not `X·r`. The corollary is a
design rule: **eligibility must be continuously re-proved, and re-proving must cost real money each
period**, or the perpetuity valuation applies.

### §27 — The cost side, and why the ratio only gets worse with size

| Faking method | Cost | Scales with X? |
|---|---|---|
| Deploy a compliant ERC-4626 wrapper holding idle funds | ~1–3M gas ≈ **$30–90 one-time** | **No** |
| Park capital in an approved venue that earns ≈ what idle earns | **≈ $0, possibly negative** | No |
| Circular deposit loop through the measurement | gas per iteration, cents on L2 | No |
| Flash loan to satisfy a spot snapshot | **0–5 bps for one block** (Aave 0.05%; Balancer/Morpho 0%) | Weakly |
| Sybil addresses | **cents each** (§23) | No |
| Monitoring/ops to keep the position "compliant" | say **$2–10k/yr** generously | No |

| `X` @ r=5% | Attacker annual budget | Generous faking cost | **Ratio** |
|---|---|---|---|
| $1M | $50,000 | $2,000 | **25 : 1** |
| $10M | $500,000 | $2,000 | **250 : 1** |
| $100M | $5,000,000 | $10,000 | **500 : 1** |

**This is the central quantitative finding.** The budget is `O(X)`; the evasion cost is `O(1)`. The
ratio grows linearly in loan size, so the predicate is **weakest exactly on the positions that matter
most**. Any design conversation that tests the gate on a $1M position and concludes "the economics
don't justify the effort" has tested the one case where it is nearly true.

**Design rule that follows:** the only eligibility predicates that survive at scale are those whose
cost-to-satisfy-falsely scales with `X` — i.e. that require **capital genuinely at risk in proportion
to the loan** (a junior/first-loss tranche, a bond forfeitable on a challenge, a duration lock with a
real forgone-yield spread). A predicate about *where funds sit* is size-independent and therefore
always defeated at large `X`.

---

## 7. The key question: is "productively deployed" verifiable on-chain without an allowlist?

### §28 — **No. Plainly, no mechanism has succeeded.**

No protocol, paper, or standard found in this research claims to decide "the borrower deployed this
productively" from on-chain state. The clearest statement of *why* comes from zLend (arXiv 2608.16856,
2026-08-17), which explicitly gives up on it: a wallet supplies *"a public, permanent, but
semantically flat transfer log in which income, savings, speculation, and debt service carry no
distinguishing label."* zLend therefore measures **capacity to repay**, not use of funds.

- https://arxiv.org/html/2608.16856

### §29 — Closest approximation: Gearbox credit accounts — and it is an allowlist

Borrowed funds never leave the Credit Account; all external calls route through adapters, which
**hard-override the `recipient` parameter** to the Credit Account so funds cannot be sent anywhere.
Registration path: deploy adapter → forum proposal → **audit report required** → DAO vote →
`allowedAdapters`. Whitelists are **per-Credit-Manager**; multi-venue adapters (e.g. the UniV3 router)
carry a *second* internal pool whitelist.

- https://docs.gearbox.finance/developers/adapter-development
- https://docs.gearbox.finance/core/adapters-integrations
- https://docs.gearbox.finance/developers/credit-configurator

**Failure modes — all structural, none fixable by tightening the list:**

| # | Failure mode | Why it is not fixable |
|---|---|---|
| a | **A whitelisted DEX adapter is a universal escape hatch.** Swap the debt into a stablecoin and sit. | The adapter set *must* include a DEX or the market is unusable. Gearbox's own docs warn a thin adapter set "will result in high slippage losses." |
| b | **Custody ≠ productivity.** The protocol knows *where* funds are, never whether they earn. | This is the guarantee Gearbox actually provides. It was never the stronger one. |
| c | **Governance throughput is the product ceiling.** No adapter ⇒ protocol unusable. | Each new venue costs an audit + a vote. |
| d | **Unilateral kill switches.** `forbidBorrowing()` and `forbidToken` are Pausable-Admin actions requiring **no DAO vote**. | Centralisation the allowlist model demands. |
| e | **Fragmentation.** Newer versions push the allowlist to per-market **curators**. | Decentralises the vote, multiplies trusted parties. |

### §30 — The four objections, in the order they bite

1. **Fungibility.** Money is a bearer claim; "these dollars" have no identity after one hop.
2. **Circularity.** Any measured destination becomes a farm target, and the measurement funds its own
   satisfaction. §1 (Compound, ≥80% recursive) and §21 (LooksRare, 94.5% wash, isolated against
   zero-reward controls) are the empirical proof. This is not a hypothetical.
3. **Wrapper contracts.** A compliant 4626 vault holding idle stables passes any "is it in an approved
   venue" check. Cost: one deployment, $30–90 (§27).
4. **Publication.** The predicate is enforced in a public contract, so it *is* a specification for
   satisfying it cheaply (§23, Arbitrum).

None of the four is a bug, and none survives allowlist tightening.

### §31 — What does not solve it, despite appearances

ZK attestations (Chainlink DECO/Teller PoC; zkDatabase; eprint 2026/1330) prove **pre-loan** facts —
income thresholds, KYC, collateral existence — sourced from an off-chain attester. They relocate trust
to the attestation issuer; **none proves post-disbursement use.** Goldfinch, Maple, TrueFi and
Centrifuge all place the judgement with an off-chain human and have the contract enforce a decision it
did not derive.

- https://chain.link/blog/undercollateralized-lending-teller-deco-poc · https://eprint.iacr.org/2026/1330.pdf

### §32 — What is left

The only allowlist-free levers that survive the record are **price levers, not detection levers**:
make idle debt *expensive* rather than trying to detect it. Concretely, the surviving design
primitives are:

1. **Continuous re-proof with a per-period cost** (defeats the perpetuity valuation of §26).
2. **A predicate whose false-satisfaction cost scales with `X`** — first-loss capital, a forfeitable
   bond, a duration lock with a genuine forgone-yield spread (defeats the `O(X)` vs `O(1)` asymmetry
   of §27).
3. **A cap on referencing notional relative to the reference market's own depth** (IOSCO, §20) — the
   only reflexivity fix with regulatory precedent.
4. **Exclusion of own-protocol flow from the reference rate** (nobody does this; Sky is the standing
   counterexample, §17).
5. **Time-weighted, never spot**, for any balance or state that gates a benefit (§24).
6. If an allowlist is chosen anyway, **name it as an allowlist**, document who governs it, and price
   the DEX-adapter escape hatch (§29a) into the design rather than assuming it away.

---

## Open gaps in this research

- No verified wash-trading percentage for Hashflow, Aevo or Vertex; Blast evidence is TVL-collapse
  only, not a measured wash rate.
- EigenLayer / Ethena loop double-counting confirmed mechanically but not quantified in dollars.
- No citable study of "$ cost to manufacture $1 of fake TVL" on a flash-loan cost basis; §27's figures
  are constructed from component costs, not lifted from a paper.
- A single unverified claim of "Compound 2024, $24M, quorum tunnelling" appeared in one source table
  and is **excluded** from the findings above pending a second source.
- No Aave/Compound/Euler/Silo/Morpho governance-forum thread specifically debating rate-curve
  *manipulation* (as opposed to rate-curve *tuning*) surfaced; §2's ARFC is tuning, not manipulation.
