# Red-team 02 — Identity rotation, free-tier farming, and how bonds are actually sized

Scope: permissionless on-chain registries that grant a per-instance FREE base capacity plus a
bonded incremental. Question behind the research: an attacker who posts no bond gets the free
base tier, has nothing to slash, and can spin up a fresh vault address for gas.

---

## VERDICT (read this, skip the rest if you're in a hurry)

1. **A constant free grant per instance is provably not Sybil-proof.** Not "risky" — provably.
   The formal condition for Sybil-proofness is that payoff with k identities must be ≤ payoff
   with 1 identity. A grant that is `constant × instance_count` is linear in identity count, so
   it fails the condition for *any* identity cost below the grant value. The only fixes are:
   make the grant **sublinear in identity count** (global pro-rata cap), or make it a function
   of a **conserved, non-duplicable resource** (capital / burn). (F13)

2. **A nonzero bond is NOT required.** Three bond-free constructions achieve N-permissions-cost-N×:
   proof-of-burn (a bond you never get back), capital-keying (grant = f(deployed principal), and
   capital genuinely doesn't duplicate), and a **globally-capped pro-rata free tier** (total free
   capacity is fixed; splitting it across N vaults yields exactly the same total). The third is
   the only one that is both free and permissionless. (F13, F14)

3. **Time-vesting / ramp does NOT make rotation expensive.** Counterintuitive and load-bearing:
   ramps run in **parallel** across addresses. N fresh vaults started on the same day all finish
   the same ramp on the same day. Time-vesting buys you *detection latency*, not *N× cost*. Only
   a serialized global queue makes time costly, and a serialized queue is a permission. (F12)

4. **Real bonds are sized to disputer incentive and revocation latency, NOT to value at risk.**
   Across secures a nine-figure HubPool with a **~0.45 ETH** bond. UMA's Polymarket integration
   used a **$750** bond on a **$7M** market. Both are ~4 orders of magnitude under TVL. They work
   (when they work) because a *separate* mechanism bounds the damage: Across's ABT token
   restricts who may propose at all, and UMA escalates to a token vote. Where that second
   mechanism failed (UMA/Polymarket, Mar 2025), the bond did nothing. (F6, F7, F10)

5. **The binding parameter for us is revocation latency, not TVL.** For a rate exemption, profit
   from cheating = `exempt_notional × rate × time_until_revoked`. That is a *flow*, unbounded in
   duration. If revocation is permissionless and fast, PfC per instance is small and a token bond
   suffices. **If revocation requires governance and governance is renounced, PfC is unbounded and
   no finite bond is sufficient.** Design the crank before you design the bond. (F8, F15)

6. **Gas is not a cost floor.** Documented sybil farms funded thousands of fresh addresses at
   **$1.50–$17 each**. Assume a fresh vault costs an attacker ~$5–50 all-in and design from there. (F2)

---

## Part 1 — Free-tier farming: it happens, at scale, for pennies

| # | Case | What was free per instance | Farmed scale | Attacker cost/identity | Source |
|---|---|---|---|---|---|
| F1 | **Arbitrum ARB airdrop** (Mar 2023) | Airdrop allocation per qualifying address | **148,595** sybil addresses received **~253M ARB (21.8% of the airdrop)**; 279,328 same-person addresses held 47.96% of tokens | see F2 | [x-explore](https://paragraph.com/@x-explore/advanced-analysis-for-arbitrum-airdrop) |
| F2 | **Arbitrum funding-pattern forensics** | — | 2,997 addresses funded with identical **0.00114–0.00116 ETH (~$2)** → 1.83M ARB. 1,114 addresses bridged identical **~$4** via Hop → 1.08M ARB. One address funded **1,274** wallets via Disperse at **$8** each → 1.059M ARB. 9,483 addresses funded via Disperse overall → 10.98M ARB | **$1.50 – $17** | [x-explore](https://paragraph.com/@x-explore/advanced-analysis-for-arbitrum-airdrop) |
| F3 | **LayerZero ZRO** (May 2024) | Airdrop per address | **~800,000** addresses flagged sybil = **13% of 6M eligible**; initial detection flagged **>2M** before false-positive tuning | gas + $0.01 bridge hops | [The Defiant](https://thedefiant.io/news/defi/layerzero-labs-identifies-800-000-potential-sybil-addresses-in-public-list) / [LayerZero](https://medium.com/layerzero-official/addressing-sybil-activity-a2f92218ddd3) |
| F4 | **Hop Protocol** (May 2022) | Airdrop per address | **10,253 of 43,058** eligible addresses (23.8%) were sybils | gas | [Beosin](https://beosin.com/resources/a-closer-look-at-the-anti-sybil-mechanism-under-the-arbitrum?lang=en-US) |
| F5 | **Connext NEXT** (Aug–Sep 2023) | Airdrop per address | **5,725 of 62,070** eligible removed, recovering **5.9M NEXT**; largest single cluster **>200 wallets** | gas | [Stakeridoo](https://www.stakeridoo.ch/connext-sybil-hunter-program/) |
| **F5b** | **Yearn BribeV2 → yBribe** (Nov 2022) — *the closest analogue to our shape* | Per-address bribe claim keyed to `slope` (locked amount) instead of `bias` (veCRV balance) | One user claimed **>20% of weekly SPELL bribes across multiple wallets** while holding tiny veCRV in each. Exploit: lock 1M CRV for the **7-day minimum**, vote, withdraw, **cycle the same CRV through wallet after wallet, claiming perpetually on each** | gas per wallet; **capital was reusable** | [Yearn disclosure](https://github.com/yearn/yearn-security/blob/master/disclosures/2022-11-01.md) |

**F5b is the finding to internalise.** It is not an airdrop. It is a *live protocol permission keyed
to a per-address measure that did not decay and was not exclusive*. The capital was recycled across
identities because the permission checked a snapshot the attacker could unwind. Any per-vault free
tier keyed to a snapshot the vault can unwind after the check has the same shape.

> **Counterintuitive:** every one of F1–F5 was caught *after the fact* by off-chain graph analysis
> (Louvain community detection on funder/sweep edges) plus **discretionary human exclusion**. None
> of the on-chain mechanisms stopped it. Discretionary exclusion is not available to a renounced
> contract. **Post-hoc sybil filtering is not a mechanism we can port.**

---

## Part 2 — How bonds are actually sized

### 2a. The stated design rule

The canonical rule everyone cites is **Cost of Corruption (CoC) > Profit from Corruption (PfC)**,
with a safety factor. Formally, in the restaking literature the attack-profitability condition is
that net profit from corrupting a set of services `A` must exceed total stake of the attacking
operators `B`; a network is `γ`-secure when it is overcollateralized by `(1+γ)`.

- EigenLayer sufficient condition: `∀v, (1+γ)·Σ_{s∈∂v} π_s / (α_s · σ_∂s) ≤ 1`
  — [arXiv 2408.00928](https://arxiv.org/html/2408.00928v1)
- "An AVS's slashing penalty set too low relative to the profit from corruption makes attacks
  economically rational despite the shared security model." — [ChainScore / ELIP-002](https://chainscorelabs.com/protocol/eigenlayer/standards-and-improvement-proposals/shared-security-allocation-model)
- ELIP-002 gives AVSs **maximally flexible** slashing (any operator, any reason, no protocol veto)
  and explicitly pushes bond sizing onto each AVS — [ELIP-002](https://github.com/eigenfoundation/ELIPs/blob/main/ELIPs/ELIP-002.md)

**The hard part is bounding `π_s` (PfC), and every source admits it.** "Determining the appropriate
level of economic security is not straightforward… for a bridge PfC could be bound by pool TVL,
whereas for an oracle it is bound by the total value secured across external DeFi protocols."
— [Kenton, AVS Challenges](https://mirror.xyz/kenton.eth/4ixe8ca9d25nLCCschjfGA5D66VNQw_kKJoLQs5U-1w)

### 2b. What bonds are actually set to

| # | System | Bond | Value it nominally guards | Ratio | What actually bounds the damage | Source |
|---|---|---|---|---|---|---|
| F6 | **Across HubPool** | **~0.45 ABT (≈0.45 ETH, ~$1.5k)** to propose; same to dispute | Entire cross-chain LP pool (nine figures) | **~10⁻⁵** | The **ABT token's custom `transferFrom` restricts which addresses may propose at all** — an explicit permissioning layer bolted on top of the bond. Plus a challenge window + UMA DVM escalation | [Across docs](https://docs.across.to/introduction/security) |
| F7 | **UMA OO on Polymarket** | **$750 USDC.e** proposer bond, equal disputer bond | $7M open interest on the Ukraine minerals market | **~10⁻⁴** | UMA token-weighted DVM vote. It failed (see F10) | [SettleRisk post-mortem](https://settlerisk.com/blog/uma-ukraine-minerals-dispute-post-mortem) |
| F8 | **UMA OOv3, general** | `getMinimumBond = finalFee / burnedBondPercentage`; at 50% burn the **min bond = 2× final fee**; mainnet final fee ≈ **$1,500** | Whatever the integrator secures | integrator's choice | UMA's own guidance: *"There are no exact answers to how high or low your bond should be"* — the only firm rule is bond > final fee **so that disputers have an incentive to dispute** | [UMA docs](https://docs.uma.xyz/developers/setting-custom-bond-and-liveness-parameters), [OOv3.sol](https://github.com/UMAprotocol/protocol/blob/dd9d1fa988d8520ad36db145db13591e9a104fa9/packages/core/contracts/optimistic-oracle-v3/implementation/OptimisticOracleV3.sol) |
| F9 | **Kleros appeals** | `appealCost = feeForJuror × (2·currentJurors + 1)`; **loser pays 2×, winner pays 1×**; jurors 3→7→15→31→63 | Dispute value | escalating | **Escalating bond** — repeated challenge gets exponentially more expensive, and the *challenging* side always pays double | [Kleros docs](https://docs.kleros.io/court/appeals) |
| F10 | **Across Prime (bonded relayer)** | Bond **caps in-flight exposure**: `securityDeposit ≥ cumulativePayments − confirmedCumulativePayments` | Exactly the bond, by construction | **1:1 by design** | The turnstile contract *refuses* payments that would exceed the bond. Bond = hard cap on value at risk, reusable once the fill confirms | [Paradigm](https://www.paradigm.xyz/2025/05/across-prime) |

> **F10 is the cleanest design in the whole survey and the one most transferable to us.** Across
> Prime doesn't try to make the bond ≥ PfC by estimating PfC. It makes the contract *enforce*
> `value_at_risk ≤ bond` at admission time. Contention is handled explicitly (the paper calls out
> that Orbiter's competing design fails precisely because it doesn't). The bond is then reusable
> the instant the obligation clears, so capital efficiency doesn't collapse.

### 2c. The bond-sizing rule, restated honestly

```
bond  ≥  PfC  =  value_extractable_per_unit_time  ×  time_until_revocation
```

Nobody in the survey sizes a bond against TVL. They size it against **the flow the attacker can
extract before the mechanism stops them**. That means:

- Short, permissionless revocation ⇒ small bond works (Across: hour-scale bundle challenge window).
- Slow or governance-gated revocation ⇒ the bond must scale with the delay.
- **Revocation impossible (renounced governance) ⇒ PfC is unbounded in time ⇒ no finite bond works.**

---

## Part 3 — Why rotation is cheap, and what actually makes it expensive

### 3a. What transfers to a fresh address

| Transfers (attacker keeps it) | Does NOT transfer (attacker rebuilds) |
|---|---|
| **Capital** — same ETH/USDC funds vault #2 after vault #1 is done | Accumulated on-chain reputation / score |
| **Code** — same CREATE2 bytecode, deterministic addresses, batch deploy | Accrued stake within the specific registry |
| **Strategy / operational know-how** | Elapsed vesting or ramp *already completed* |
| **The exploit itself** | Whitelist membership, prior approvals |
| **Time, if ramps run in parallel** (see F12) | — |

### 3b. Mechanisms that make a new identity costly WITHOUT permissioning

| # | Mechanism | Cost per extra identity | Works? | Notes / source |
|---|---|---|---|---|
| F11 | **Proof-of-burn** | Exactly the burn, N× for N identities, unrecoverable | **Yes — strictly** | Described as "the most secure way" to price identities; the objection is aesthetic (destroys supply), not mechanical. [Rechained, MDPI Sensors 21(9):3257](https://www.mdpi.com/1424-8220/21/9/3257) |
| F12 | **Time-vesting reputation / ramp** | **~0 marginal** | **No** | *Counterintuitive.* Ramps parallelise. N vaults launched together finish together. Only serialization creates cost, and serialization is a permission. Time buys detection latency only. |
| F13 | **Sublinear / pro-rata grant ("pie shrinking with crowding")** | Splitting yields **zero** extra | **Yes — and it's free** | The formal Sybil-proof condition is: payoff with k identities ≤ payoff with 1. Reward distribution `r(n) = 1/n`-shaped mechanisms are the symmetric, prior-free, budget-independent, Pareto-optimal Sybil-proof family. [Mazorra & Della Penna, arXiv 2301.12813](https://export.arxiv.org/pdf/2301.12813v3.pdf) |
| F14 | **Keying the grant to a conserved resource (capital / value locked)** | N× the capital | **Yes** | Same paper: mechanisms that use *value locked or burned* to determine reward are the Sybil-proof family. Capital transfers, but it can't be in two vaults at once — **provided the check is not unwindable after the fact (see F5b).** |
| F15 | **Escalating bonds** | Superlinear in repeat attempts | **Partly** | Kleros: loser pays 2×, jury size 2n+1 per round. Escalation punishes *repeat challenge on one dispute*, not *fresh identities*. Only helps if escalation is keyed to something that survives rotation. [Kleros](https://docs.kleros.io/court/appeals) |
| F16 | **Negative-reputation-by-default** | 0 to create, but new identity starts worthless | **Yes, but it's a permission in disguise** | Douceur's 2002 result stands: you cannot prevent forged identities in software alone. "If an account is free, there is no financial penalty for behaving badly — when reputation is ruined the old identity is discarded and a new one created, a blank slate." Practitioners surveyed **prefer financial staking over graph algorithms** because graph analysis is computationally intensive and stake filters most attackers immediately. [Kärtner thesis](https://www.theseus.fi/bitstream/handle/10024/910212/Kartner_Hans.pdf?sequence=2) |
| F17 | **Resource burning with churn-aware pricing (Ergo)** | Adversary spends `Θ(x²)` where honest spends `O(x)` | **Yes, academically** | Entry cost set to `(all-ID join rate)/(estimated good join rate)`, plus periodic purges that re-charge everyone. Honest cost is the **square root** of adversary cost. Requires a global purge primitive — heavy for a DeFi registry. [Bankrupting Sybil Despite Churn, arXiv 2010.06834](https://ar5iv.labs.arxiv.org/html/2010.06834) |
| F18 | **Unique Stake (exclusivity)** | Reallocation, not duplication | **Yes, for the slashable half** | *Counterintuitive tradeoff, worked example from EigenLayer:* voting by **Total Stake** forces an attacker to bring **301 ETH** but nothing is slashable. Voting by **Unique Stake** lets the attacker in for **30.1 ETH** — a **10× cheaper attack** — but that 30.1 ETH is actually destroyed. Requiring *both* gets you 301 ETH entry AND 30.1 ETH burned. **Entry cost and punishment cost are different knobs; a free tier has neither.** [EigenLayer](https://blog.eigencloud.xyz/introducing-the-eigenlayer-security-model/) |

---

## Part 4 — Counterexamples: where bonds and slashing did not work

| # | Incident | Failure mode | Numbers | Source |
|---|---|---|---|---|
| F19 | **UMA / Polymarket Ukraine minerals** (25 Mar 2025) | **Bond irrelevant — the attacker bought the adjudicator instead.** A whale voted **5M UMA across 3 accounts = 25% of votes** to resolve a factually false "Yes". Accumulating ~1.3M UMA cost **>$2M** — vastly more than the **$750** bond, and the bond never bound anything | $7M market, $750 bond (ratio 9,300:1). Largest winner **+$55k**, largest loser **−$73k**. Polymarket refused refunds: "not a market failure" | [CoinDesk](https://www.coindesk.com/markets/2025/03/26/polymarket-suffers-uma-governance-attack-after-rouge-actor-becomes-top-5-token-staker), [SettleRisk](https://settlerisk.com/blog/uma-ukraine-minerals-dispute-post-mortem) |
| F20 | **Same, structural** | Voters have **no stake in the correct answer**. Their incentive is to vote with the majority (to earn rewards), not for accuracy. Slashing of incoherent voters *creates clustering*, it doesn't create truth | Two addresses controlled **>half the votes** in the contemporaneous Fort Knox market | [Decrypt](https://decrypt.co/311634/polymarket-allegations-oracle-manipulation) |
| F21 | **Yearn BribeV2** (see F5b) | **No bond existed at all.** A free per-address claim keyed to an unwindable snapshot. Discovered by a manual "routine check", not by any mechanism | One address >20% of weekly SPELL bribes via multiple wallets; capital recycled indefinitely | [Yearn](https://github.com/yearn/yearn-security/blob/master/disclosures/2022-11-01.md) |
| F22 | **Curve GaugeController "vote and withdraw"** (orig. Trail of Bits TOB-CURVE-DAO-004) | Voting power reusable across gauges within an epoch because `last_user_vote` was recorded but never enforced. **Fixed only by a 10-day vote-change delay** — a *rate limit*, not a bond | Full voting power usable on every gauge in one epoch | [C4 finding](https://github.com/code-423n4/2023-08-verwa-findings/issues/450) |
| F23 | **Restaking cascade risk** | Slashing that *does* trigger can be the attack: a malicious operator willing to be slashed can attack pooled services **sequentially** until the network's stake is exhausted, if the network is not sufficiently overcollateralized | — | [arXiv 2408.00928](https://arxiv.org/html/2408.00928v1) |
| F24 | **EigenLayer in practice** | Slashing shipped but is **cold**. Cited operators (P2P.org $3.2B, Figment $1.7B delegated) report **zero recorded slashing incidents**; top 10 operators hold 40–60% of delegated stake. A stick that has never swung is an untested assumption, and concentration means it may be politically unswingable | 94% restaking market share, >$15B TVL | [BeyondOTC](https://beyondotc.com/blog/restaking-yield-eigenlayer-risk-framework-institutional-allocators/) |

> **The pattern across F19–F24:** the bond was never the thing that failed. What failed was the
> *adjudication or revocation layer sitting behind the bond*. A bond is a pointer to a
> punishment process; if the process is capturable (F19/F20), absent (F21), or never exercised
> (F24), the bond number is decoration.

---

## Part 5 — The answer to our actual question

> *If a valuable permission (an interest-rate exemption on borrowed funds) is granted per-vault,
> what is the minimum design that makes obtaining it N times cost ~N times as much? Is a nonzero
> bond required?*

### 5.1 Frame it correctly first: the exemption is a flow, not a stock

```
PfC(one vault)  =  free_base_capacity  ×  exempt_rate  ×  time_until_revoked
```

Three parameters, and **only the first two are ours to set if governance is renounced.** Under
renouncement `time_until_revoked → ∞` unless revocation is permissionless and crankable. So:

**Before sizing any bond, answer: who can turn a rogue vault's exemption off, and how fast, with
no governance?** If the answer is "nobody", stop — no bond is sufficient (F8, F19, F24).

### 5.2 The four constructions, ranked

| Construction | N identities cost | Bond? | Permissionless? | Verdict |
|---|---|---|---|---|
| **A. Global free-tier cap, split pro-rata across all free-tier vaults** | **N× nothing — total is invariant** | **No** | Yes | **Best. This is the Sybil-proof family (F13).** Total system-wide free exemption is a fixed constant `C`. Each free vault gets `C / n_free` (or `C × its_share_of_a_conserved_quantity`). Splitting into N vaults yields exactly `C`. Rotation becomes **pointless**, not expensive — a strictly stronger property. Cost: honest small vaults get diluted as `n` grows, so `C` must be sized against the diluted case. |
| **B. Free tier keyed to a conserved resource the vault already holds** (deployed principal, non-unwindable TVL) | N× the capital | No | Yes | **Good (F14), with one lethal caveat: the check must not be unwindable.** F5b is exactly this construction done wrong — the snapshot was recyclable, so the same 1M CRV farmed wallet after wallet. Requires the keyed quantity to be *locked for the exemption's duration*, which is economically a bond in everything but name. |
| **C. Proof-of-burn per registration** | **Exactly N× the burn** | No (burn ≠ bond — unrecoverable) | Yes | **Works, strictly (F11).** Simplest to reason about, hardest to sell: honest vaults pay real money for a permission they'd get free elsewhere. Right answer if the exemption's value is large and the free tier's whole purpose is bootstrapping. |
| **D. Constant free base tier per vault, unbonded** | **N × $5 of gas** | No | Yes | **Broken (F13). This is the current shape.** Provably not Sybil-proof for any identity cost below the grant's value, and F2 says identity cost is $1.50–$17 in practice. |

### 5.3 Concrete minimum design

**Answer to "is a nonzero bond required": no — but a nonzero *conserved-resource consumption* is,
and there are exactly three flavours of it: burn it, lock it, or cap the total and share it.**

The minimum design that is both free at the margin and Sybil-proof:

1. **Cap total free exemption system-wide at a constant `C`**, not per vault. Per-vault free
   capacity = `C × w_i / Σw`, where `w_i` is a conserved, non-duplicable weight (deployed
   principal, or `1` if you want pure equal-split). This alone kills rotation: N vaults share `C`.
2. **Bonded incremental sits strictly above `C`**, sized against the flow, not TVL:
   `bond_i ≥ incremental_capacity_i × exempt_rate × max_revocation_latency × (1+γ)`.
   Copy Across Prime's structural trick (F10): make the contract **refuse** to grant capacity
   whose PfC exceeds the posted bond, rather than trying to estimate PfC after the fact.
3. **A permissionless revocation crank** with a bounded window, so `max_revocation_latency` is a
   real number and not `∞`. Anyone can call it; the caller is paid from the slashed bond
   (UMA's rule: the disputer must have an incentive to dispute — F8).
4. **Do not rely on identity heuristics, ramps, or reputation.** F1–F5 show heuristics only work
   with discretionary post-hoc exclusion, which a renounced contract cannot do. F12 shows ramps
   parallelise. F16 shows fresh identities are free by Douceur's theorem.

### 5.4 If you keep a constant per-vault free tier anyway

Then the free tier's value must be **below the attacker's all-in cost of a fresh vault**, and you
must be honest about that number. Using F2's empirical $1.50–$17 per farmed address, plus vault
deployment and the operational cost of running a fake vault, budget **$5–50**. So a constant free
tier is only safe if:

```
free_base_capacity × exempt_rate × time_until_revoked   <   ~$50
```

For a 5% rate exemption revoked in 30 days, that caps the free base at roughly
`$50 / (0.05 × 30/365)` ≈ **$12k of notional**. If revocation takes a year, ≈ **$1k**. If
revocation is impossible, **$0**. Anything above that is farmable at a profit, and F1–F5 say it
*will* be farmed within weeks of being worth it.

---

## Sources

- x-explore, Arbitrum airdrop sybil analysis — https://paragraph.com/@x-explore/advanced-analysis-for-arbitrum-airdrop
- Beosin, Arbitrum/Hop anti-sybil mechanism — https://beosin.com/resources/a-closer-look-at-the-anti-sybil-mechanism-under-the-arbitrum?lang=en-US
- LayerZero, Addressing Sybil Activity — https://medium.com/layerzero-official/addressing-sybil-activity-a2f92218ddd3
- The Defiant, LayerZero 800k sybil list — https://thedefiant.io/news/defi/layerzero-labs-identifies-800-000-potential-sybil-addresses-in-public-list
- Stakeridoo, Connext Sybil Hunter results — https://www.stakeridoo.ch/connext-sybil-hunter-program/
- Yearn security disclosure, BribeV2 → yBribe — https://github.com/yearn/yearn-security/blob/master/disclosures/2022-11-01.md
- Code4rena, GaugeController vote-and-withdraw (TOB-CURVE-DAO-004) — https://github.com/code-423n4/2023-08-verwa-findings/issues/450
- UMA, Setting Custom Bond and Liveness Parameters — https://docs.uma.xyz/developers/setting-custom-bond-and-liveness-parameters
- UMA, OptimisticOracleV3.sol (`getMinimumBond`) — https://github.com/UMAprotocol/protocol/blob/dd9d1fa988d8520ad36db145db13591e9a104fa9/packages/core/contracts/optimistic-oracle-v3/implementation/OptimisticOracleV3.sol
- Across, Security Model and Verification — https://docs.across.to/introduction/security
- Across, Disputing Root Bundles — https://docs.across.to/introduction/security/disputing-root-bundles
- Paradigm, Across Prime (bonded relayer model) — https://www.paradigm.xyz/2025/05/across-prime
- Kleros, Appeals (escalating asymmetric bonds) — https://docs.kleros.io/court/appeals
- EigenLayer, Introducing the EigenLayer Security Model (Total vs Unique Stake) — https://blog.eigencloud.xyz/introducing-the-eigenlayer-security-model/
- EigenLayer ELIP-002, Slashing — https://github.com/eigenfoundation/ELIPs/blob/main/ELIPs/ELIP-002.md
- ChainScore, Shared Security Allocation Model — https://chainscorelabs.com/protocol/eigenlayer/standards-and-improvement-proposals/shared-security-allocation-model
- Kenton, AVS Challenges: Securing a Sustainable Future (CoC vs PfC) — https://mirror.xyz/kenton.eth/4ixe8ca9d25nLCCschjfGA5D66VNQw_kKJoLQs5U-1w
- BeyondOTC, EigenLayer risk framework — https://beyondotc.com/blog/restaking-yield-eigenlayer-risk-framework-institutional-allocators/
- "How much should you pay for restaking security?", arXiv 2408.00928 — https://arxiv.org/html/2408.00928v1
- Mazorra & Della Penna, "The Cost of Sybils, Credible Commitments, and False-Name Proof Mechanisms", arXiv 2301.12813 — https://export.arxiv.org/pdf/2301.12813v3.pdf
- "Bankrupting Sybil Despite Churn" (Ergo), arXiv 2010.06834 — https://ar5iv.labs.arxiv.org/html/2010.06834
- Rechained, MDPI Sensors 21(9):3257 (proof-of-burn identity pricing) — https://www.mdpi.com/1424-8220/21/9/3257
- Kärtner, "Analysis of fraud-resistance in decentralized reputation systems" — https://www.theseus.fi/bitstream/handle/10024/910212/Kartner_Hans.pdf?sequence=2
- CoinDesk, Polymarket UMA governance attack — https://www.coindesk.com/markets/2025/03/26/polymarket-suffers-uma-governance-attack-after-rouge-actor-becomes-top-5-token-staker
- SettleRisk, $7M Ukraine minerals post-mortem — https://settlerisk.com/blog/uma-ukraine-minerals-dispute-post-mortem
- Decrypt, Polymarket oracle manipulation allegations — https://decrypt.co/311634/polymarket-allegations-oracle-manipulation
