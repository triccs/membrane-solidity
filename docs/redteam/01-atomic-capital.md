# Red-team 01 — Atomic capital: what borrowed money can fake, and what actually stops it

Research date: 2026-09-06. Scope: designing a proof-of-substance test for DeFi vaults.
Question: which "proofs of holding capital" survive an attacker who owns nothing and rents
everything for one transaction.

---

## VERDICT

**There is no single-transaction test that distinguishes "I own X" from "I borrowed X for this
transaction." Not one. The impossibility is structural, not an implementation gap.**

The only thing a single transaction can prove is **net outflow**, never **stock**. A flash loan
injects arbitrary notional into the attacker's atomic closure on the sole condition that the
notional leaves again before the transaction returns. Therefore any predicate satisfiable *while
holding* X is satisfiable by a party who owns 0 — the loan pays for itself. The only predicates
that are not satisfiable this way are the ones that force value to *irreversibly exit* the closure,
and those prove exactly the amount surrendered and not one wei more.

Consequences for the design:

1. **Atomic proof of possession does not exist. Atomic proof of expenditure does.** To prove
   ownership of $10M atomically you must give up $10M. Any cheaper atomic test is theatre.
2. **The minimum non-atomic requirement is one block boundary**: a value written at block N and
   read by the check at block ≥ N+1. That is a hard kill on flash loans (they cannot span a block)
   and it costs the honest user one extra transaction plus one block of latency.
3. **One block is necessary but weak.** It defeats *atomic* capital; it does not defeat *borrowed*
   capital. Renting $10M for one block via an ordinary overcollateralised borrow costs ~$0.19 of
   interest at 5% APR. The bar that actually costs an attacker money is **dwell time × price risk**,
   i.e. a time-weighted minimum balance over a window measured in *wall-clock time, not blocks*
   (a "10 block" dwell is 2 minutes on Ethereum and 2.5 seconds on Base).
4. **Practical recommendation for a proof-of-substance test:** `min(balance)` sampled at ≥2
   checkpoints the prover does not choose, spanning ≥ T seconds, **plus** a surrendered fee scaled
   to the claimed notional, **plus** expiry forcing re-proof. Each of the three defends a different
   half of the attack surface; none is sufficient alone.

---

## 1. What atomic capital costs in 2026

### 1.1 Sources and fees

| Source | Entry point | Fee | Cost to borrow $10M for one tx | Notes |
|---|---|---|---|---|
| **Morpho Blue** | `flashLoan(token, assets, data)` | **0 bps** | **$0** | Singleton — one call reaches the liquidity of *every* market at once. Repayment is a `safeTransferFrom` pull; no manual repay. |
| **Balancer V2 Vault** | `flashLoan()` | **0 bps** | **$0** | Still 0-fee. Depth reduced: protocol TVL fell ~$775M → ~$258M after the Nov 3 2025 exploit. |
| **Sky (Maker) DSS-Flash** | `flashLoan()` ERC-3156 / `vatDaiFlashLoan()` | **0 bps** (`toll` currently 0) | **$0** | Flash *mint*, not flash loan — capped only by the governance `line` debt ceiling (historically 500M DAI). Not liquidity-constrained. |
| **Uniswap v3** | `pool.flash()` | pool fee tier, 1–100 bps | $1,000 at the 0.01% tier | Cheapest on stable pairs; you also get the flash-swap variant (borrow one token, repay in either). |
| **Aave v3** | `flashLoanSimple()` / `flashLoan()` | **5 bps** (`FLASHLOAN_PREMIUM_TOTAL`, initialised at deployment to 0.05%, governance-adjustable; waived entirely for ACL-approved `flashBorrowers`) | $5,000 | Deepest and most multi-chain, but the *most expensive* of the majors. |

Gas for a flash-loan-wrapped exploit is 300–500k, i.e. **$5–50 at normal gas prices**.

### 1.2 The actual answer to "what does $10M for one transaction cost?"

**Approximately zero — gas only, $5–50.** Morpho, Balancer and Sky are all 0-fee. Aave's 5 bps is
the price of the *convenient* source, not the price of the *cheapest* source.

> ⚠️ **COMMONLY GOTTEN WRONG.** Threat models routinely price attacker capital at Aave's 5 bps and
> conclude "an attack needs >$5k of edge to be worth it on $10M." That is off by a factor of
> infinity. The correct assumption is: **notional is free and effectively unbounded up to the
> aggregate on-chain liquidity of the asset.** For USDC/USDT/DAI/WETH that is billions.

### 1.3 Practical size limit

Empirically demonstrated: the Beanstalk attacker took **350M DAI + 500M USDC + 150M USDT ≈ $1B in a
single `flashLoan()` call from Aave alone** in April 2022. Sources stack — nothing prevents an
attacker from combining Aave + Balancer + Morpho + Uniswap + Sky flash-mint in one transaction.
Assume the attacker's per-transaction notional in a major asset is **≥ $1B and costs nothing.**

Sources:
- https://aave.com/docs/aave-v3/guides/flash-loans
- https://github.com/morpho-org/morpho-blue (see `Morpho.sol::flashLoan`)
- https://developers.skyeco.com/protocol/liquidity/dai-flash-mint/
- https://github.com/chen4903/FlashLoan-Comparisons
- https://medium.com/balancer-protocol/nov-3-exploit-post-mortem-51dcbeb6b020
- https://immunefi.com/blog/bug-fix-reviews/hack-analysis-beanstalk-governance-attack-april-2022/

---

## 2. Classification: which "proofs of holding" are flash-defeatable

Define the **atomic closure** of a transaction = all state the transaction can read or write before
it returns. A flash loan is a device that places arbitrary notional inside the closure at a price of
zero, conditional on the notional leaving the closure again before the transaction ends.

| # | Candidate proof | Verdict | Why |
|---|---|---|---|
| **(a)** | `balanceOf` snapshot at the current block | **DEFEATED — trivially** | Both the flash borrow and the read are inside the closure. Cost: gas. This is the Beanstalk bug verbatim. |
| **(b)** | Deposit + withdraw round trip in one tx | **DEFEATED — and it is the attack, not the test** | The deposit-manipulate-withdraw shape *is* the canonical flash-loan exploit (Harvest, Cream, Makina). Requiring it as a "proof" hands the attacker the exact call sequence they wanted. |
| **(c)** | Serving a withdrawal/redemption at par in one tx | **DEFEATED — and it can be self-funding** | Flash-borrow, pay the redeemer, then extract equivalent value back out of the vault in the same transaction against the claim the payment just created. You are solvent for ~200µs of EVM time. |
| **(d)** | A transfer that permanently leaves the attacker's control | **NOT DEFEATABLE — conditionally** | The flash loan must be repaid in full before the callback returns; anything the attacker cannot claw back inside the closure must come from owned capital. **The condition is load-bearing:** "permanently" must mean *unreachable by this transaction*, not merely "sent somewhere." Sending value to a contract on which the attacker holds a redeemable claim is a round trip, i.e. case (b). |
| **(e)** | A value that must persist across N ≥ 1 blocks | **NOT DEFEATABLE by flash loans — by construction** | A flash loan cannot span a block boundary; the tx reverts. **But:** it does not prove ownership, it prices *rental*. A real 1-block borrow reproduces the state at ~$0.19 of interest on $10M. N-block persistence converts an impossibility into a cost — and on L2s the cost is 10–50× lower because blocks are 250ms–2s. |
| **(f)** | A payment/fee actually surrendered | **NOT DEFEATABLE — the only working atomic test** | It works *because it does not test holding at all.* It tests expenditure. It measures a different quantity from the one you asked about: willingness to lose money, not size of balance. **The notional it proves equals the amount burned, exactly.** |

> ⚠️ **COMMONLY GOTTEN WRONG (c).** "If they can honour a redemption at par they must be solvent" is
> the single most seductive false proof in this space. Solvency is a property of a *balance sheet
> over time*; a redemption served is a property of *one instant*. Flash loans make the instant free.

> ⚠️ **COMMONLY GOTTEN WRONG (d)/(f).** Practitioners treat "we take a fee" as a nuisance cost rather
> than a cryptographic primitive. It is the primitive. Cases (d) and (f) are the *same* case — the
> only atomic discriminator is irreversible net outflow from the closure.

Sources:
- https://docs.df3ndr.com/Book/3/11/4-flash_loans.html
- https://bugbounty.info/Attack-Surface/Web3/Oracle-Manipulation
- https://securitymath.com/blog/erc4626-share-inflation-attacks

---

## 3. Canonical defenses — cost to honest users vs. what they actually stop

| Defense | Actually stops | Does **not** stop | Cost to honest user | Real implementation |
|---|---|---|---|---|
| **Same-block guard** (`require(lastInteractionBlock[msg.sender] != block.number)`) | Single-address atomic deposit-manipulate-withdraw | An attacker using N addresses (it is keyed on `msg.sender`); anything spanning 2 blocks | Breaks batching, aggregators, smart-contract-wallet bundles, and any second legitimate op in the same block | Widely deployed; see DF3NDR pattern catalogue |
| **Deposit→withdraw cooldown** (`require(block.number > lastDepositBlock[msg.sender])`) | *All* single-transaction extraction against a share price | Multi-block attacks; entry manipulation | One block of latency; breaks atomic-exit composability | Same |
| **Checkpointed snapshot at a past block** (`getPastVotes(account, proposalSnapshot)`) | Capital acquired *after* the snapshot — the canonical governance fix | Capital acquired *before* the snapshot: borrow real, hold 1 block, vote. Snapshots stop flash loans, not renting | Must hold **and delegate** before the snapshot; late arrivals are disenfranchised; delegation UX is a known drop-off | OpenZeppelin `ERC20Votes` + `Governor`; Compound Governor Bravo |
| **TWAP / time-weighted value** | Atomic manipulation entirely; scales attack cost linearly with window | Patient capital; windows < 10 minutes are still attackable at scale; edge-of-window gaming | Slow to reflect genuine repricing — a real 20% move is under-recognised for the window length | Uniswap v3 `observe()`; explicitly *not* `slot0()` |
| **Vote-escrow / lock** (weight ∝ lock duration) | Atomic and short-horizon rental. Flash-loaned tokens have locktime 0 ⇒ weight 0 | A patient whale accumulating over months | Capital immobilised (veCRV: up to 4 years) | Curve `veCRV` |
| **Withdrawal delay / request-then-execute** | Atomic extraction, structurally | Slow drains; does nothing about *entry* manipulation | Two transactions plus the delay; Lido/Synthetix run 7–21 days | Lido, Synthetix, generic `requestWithdrawal`/`completeWithdrawal` |
| **Timelock between passing and execution** | Same-transaction execution of a passed proposal; buys human response time | Nothing, if nobody is watching. Beanstalk *had* a 24h proposal delay and still died | 24–72h on every governance action | Compound, Aave (7 days on the most sensitive actions) |
| **Commit-reveal** | Reveal-time flash borrowing **only if** the balance snapshot is not taken at reveal | Flash-minting at *both* snapshots. **The "min of two snapshots" idea is broken** — OpenZeppelin's own forum thread reaches this conclusion | Two transactions, a liveness requirement, and slashing risk if you fail to reveal | OZ forum thread on `ERC20Snapshot` + flash loans |
| **Share-price circuit breaker** (`Δ ≤ 5%/tx`) | Caps extraction per transaction. Would have blocked Makina (share price 1.01 → 1.33 in one tx) | A drip inside the threshold; genuine large repricings get reverted | False positives during real volatility; needs an operator to reset | Post-Makina pattern write-ups |
| **ERC-4626 virtual shares / decimal offset** | First-depositor and donation rounding theft | Flash-loan inflation of `totalAssets()` where `totalAssets()` reads *external* manipulable state (a strategy, an AMM pool) | A very small permanent yield leak to the virtual shares | OpenZeppelin `ERC4626` since v4.9 |

> ⚠️ **COMMONLY GOTTEN WRONG.** `tx.origin == msg.sender` / `isContract()` as a flash-loan guard.
> It is bypassable from a constructor (code size is 0 during construction), it breaks every
> smart-contract wallet and account-abstraction user, and it does not even target the right thing —
> a flash loan needs a contract only for the *callback*, and the attacker can arrange to be
> `tx.origin` of the outer call. OZ's own thread lands on "this feels like an anti-pattern."

> ⚠️ **COMMONLY GOTTEN WRONG.** Per-address same-block guards are advertised as flash-loan defenses.
> They are keyed on `msg.sender`, so they are sybil-defeated for free unless the guarded state is
> already per-address. They stop the *naive shape*, not the *attacker*.

> ⚠️ **NOTE ON GRANULARITY.** `block.number` is the correct granularity, not `tx`. Two transactions
> in the same block (a builder bundle) are *not* atomic for flash-loan purposes — the loan must
> repay inside its own transaction. So a same-block guard genuinely does bound the flash-loan class.
> What it does not bound is anyone willing to post collateral for 12 seconds.

Sources:
- https://docs.df3ndr.com/Book/3/11/4-flash_loans.html
- https://docs.df3ndr.com/Book/3/7/5-defensive_patterns.html
- https://forum.openzeppelin.com/t/erc20snapshot-and-flash-loans-swaps-mints/3094
- https://chainscorelabs.com/guides/governance-operations-architecture/on-chain-voting-mechanisms/how-to-design-a-voting-system-resistant-to-flash-loan-attacks
- https://docs.openzeppelin.com/contracts/5.x/erc4626
- https://dreamworksecurity.hashnode.dev/flash-loan-oracle-defense-patterns-what-every-defi-developer-should-learn-from-makina-finances-42m-exploit

---

## 4. Incidents where a solvency / liquidity / holdings check was passed with rented money

| Date | Protocol | Loss | Flash notional | **The exact check that was fooled** |
|---|---|---|---|---|
| **2020-02** | bZx | ~$350k (first), ~$650k (second) | 10,000 ETH (dYdX) | **Collateral valuation for the borrow limit**, read from a Uniswap v1 / Kyber spot price. "Your collateral is worth X" was true for one transaction. |
| **2020-10-26** | Harvest Finance | $24–34M | Multi-million USDC/USDT | **Vault share price** computed from Curve pool spot state. Deposit at a depressed price, withdraw at a restored one — a deposit+withdraw round trip (case (b)) in the same manipulated state. |
| **2020-11-06** | Cheese Bank | $3.3M | 21,000 ETH (dYdX) | **LP-token collateral price derived from `wEthBalance` of the pool** (`totalValue = wEthBalance × 2 × ethPrice`). Literally a `balanceOf` treated as proof of substance. The attacker then drained the entire TVL via ordinary `borrow()` calls. |
| **2021-10** | Cream Finance | $130M | flash-loan-funded deposit/borrow cycles | **`crYUSD.pricePerShare`** — a vault's own NAV. Each deposit/borrow cycle raised it; at the end it had doubled and backed a $130M borrow. The vault's self-reported holdings were the check. |
| **2022-04-17** | Beanstalk | $182M drained (~$80M net) | **~$1B** (350M DAI + 500M USDC + 150M USDT, Aave) | **Governance voting power = current `balanceOf`-derived stake at vote time**, via `emergencyCommit` with a 2/3 supermajority and no snapshot. Pure balance accounting; no oracle involved. |
| **2023-03** | Euler Finance | $197M | flash-loan-funded | **The solvency/health check was simply absent on one path** (`donateToReserves` performed no health check). The flash loan supplied the notional to make the hole large. |
| **2026-01-20** | Makina | $4.13M | **280M USDC** | **The vault's own share-price / AUM oracle trusted current-block spot state** via a Curve pool. Share price moved 1.01 → 1.33 inside one transaction. Note: MEV bots front-ran the original attacker and captured most of the proceeds. |

Pattern across all seven: **every one of them was a system asking "how much value is here right
now?" and accepting the answer.** Only bZx and Makina are conventionally "oracle" bugs; Beanstalk
and Cream were balance/NAV accounting, and Euler was a missing invariant. Treating this as
exclusively an oracle problem is the standard misdiagnosis.

Sources:
- https://github.com/tokendynamicsxyz/economic-security-exploits/blob/main/list.md
- https://peckshield.medium.com/cheese-bank-incident-root-cause-analysis-d076bf87a1e7 (via https://smartcontractshacking.com/hacks/cheese-bank-hack-2020)
- https://www.halborn.com/blog/post/top-oracle-manipuation-hacks-defi
- https://immunefi.com/blog/bug-fix-reviews/hack-analysis-beanstalk-governance-attack-april-2022/
- https://rekt.news/makina-rekt
- https://clawditor-docs.vercel.app/docs/knowledge-base/defi-exploits-2020-2024

> **Source hygiene note.** Several SEO-generated pages encountered during this research assert a
> "May 2024 Compound Governor flash-loan attack: 500,000 COMP borrowed from Balancer V2, Proposal
> 119." **No such incident is corroborated by any primary source and it should be treated as
> fabricated.** It is not included in the table above. Cite the seven rows, not that.

---

## 5. The rigorous argument: is there ANY single-transaction test?

**Claim.** Let `P` be any predicate evaluable by an EVM transaction `T`. If `P` is satisfiable by an
agent who owns `X` and does not lose it, then `P` is satisfiable by an agent who owns `0`.

**Proof sketch.**

1. Let `C(T)` be the atomic closure of `T` — all state readable or writable before `T` returns.
2. A flash lender `L` offers: transfer `X` into `C(T)`, invoke a callback, then require
   `balance_L(end) ≥ balance_L(start) + fee`. Fee is 0 at Morpho, Balancer and Sky.
3. Therefore for any `X ≤ liquidity(L)`, an agent with 0 owned capital can construct `T'` in which
   `X` is present in `C(T)` for the entire span of the check.
4. `P` is evaluated by EVM opcodes reading state. Every such read is inside `C(T)`. So `P`'s
   evaluation cannot distinguish `T` from `T'` — the observable state is identical.
5. The **only** distinguishing constraint is step 2's terminal condition: `T'` reverts unless `X`
   (plus fee) is returned to `L`. Hence `T'` fails exactly when `P` forces a **strictly positive
   net outflow of value from `C(T)` to a recipient outside `C(T)`**, since that outflow must be
   funded from capital that was not borrowed.
6. Therefore the *only* class of atomic predicates that discriminate ownership are those requiring
   irreversible net outflow — and the largest ownership they can certify is exactly the size of
   that outflow. ∎

**Corollaries the design must live with:**

- **Atomic ownership proof of notional `N` costs the honest prover `N`.** There is no leverage. If
  you want a $10M attestation and you are only willing to charge a $10k fee, you have proven $10k of
  substance and $0 of the other $9.99M.
- **"Check the balance before and after" is not a defense.** Both reads are inside `C(T)`.
- **Reverting on `msg.sender` heuristics is not a defense.** Heuristics are state reads too, and
  step 4 applies.
- **Randomised or unpredictable *timing of the check* does not help if the check is still atomic** —
  the attacker's transaction simply contains the flash loan wherever the check lands.

### 5.1 The minimum non-atomic requirement

| Requirement | Defeats flash loans? | Cost to a *borrowing* (non-flash) attacker for $10M | Verdict |
|---|---|---|---|
| Same transaction, any check | **No** | $0 | Useless |
| **≥ 1 block boundary** (write at block N, read at ≥ N+1) | **Yes, absolutely** | ~$0.19 interest (5% APR × 12s) + posting overcollateral for 12s | **Necessary minimum.** Kills the entire flash-loan class. Does not prove ownership. |
| ≥ N blocks | Yes | ~$0.19 × N on Ethereum; ~40× less per block on 2s L2s | **Denominate in seconds, not blocks** — a "10-block" rule is 2 minutes on mainnet and 2.5 seconds on Base. |
| **Time-weighted / `min(balance)` over window T, sampled at prover-uncontrolled checkpoints** | Yes | Interest + **price risk on $10M held for T**, which is the term that actually dominates | **The right shape.** Cost scales with T and with asset volatility, not with block count. |
| **Surrendered fee ∝ claimed notional** | Yes | Exactly the fee | **The only atomic component worth having.** Combine with the above; it is the piece that cannot be rented at any horizon. |

**Recommended composite for a proof-of-substance test:**

```
substance(prover, N) :=
      min over k checkpoints in [now - T, now] of balance(prover)      >= N      // (e) hardened
  AND checkpoints are protocol-chosen, not prover-chosen                          // no window edge gaming
  AND fee_surrendered(prover) >= f(N), irreversibly, outside the closure           // (f)
  AND the attestation expires and must be re-proved                               // caps the value of one rental
```

- The `min-over-checkpoints` term makes flash loans impossible and makes rental cost
  `T × (interest + price risk)`.
- Prover-chosen sampling reintroduces the atomic hole (they flash-borrow at the moment they choose
  to sample); the checkpoints must be protocol-scheduled or derived from state the prover does not
  control.
- The surrendered fee is the only term that is *unrentable at any horizon*, so it should be sized
  against the value the attestation unlocks, not against a notion of "reasonable UX cost."
- Expiry matters because a one-time rental of `T` seconds buys a permanent attestation otherwise —
  amortising the rental cost to zero over the attestation's lifetime.

---

## 6. Quick reference — the five things most likely to be gotten wrong here

1. **Atomic capital is free, not 5 bps.** Morpho / Balancer / Sky are all 0-fee. Never price the
   attacker at Aave's premium.
2. **Serving a redemption at par proves nothing.** It is the most convincing-looking false proof.
3. **`balanceOf` snapshots and NAV reads are the same bug** — Beanstalk and Cream had no oracle at
   all. This is not exclusively an oracle problem.
4. **"Min of two snapshots" does not work.** Flash-mint at both. (OpenZeppelin's own forum thread
   raises and then retracts this idea.)
5. **N-block dwell requirements are a *price*, not a *bar*, and their price collapses on L2s.**
   Denominate dwell in seconds.

---

### Source list (all findings above)

- Aave v3 flash loans, `FLASHLOAN_PREMIUM_TOTAL` = 0.05% at init — https://aave.com/docs/aave-v3/guides/flash-loans
- Morpho Blue `flashLoan` (0 fee, singleton) — https://github.com/morpho-org/morpho-blue
- Morpho Blue internals walk-through — https://taichiaudit.com/blog/morpho-internals-part-1-morpho-blue
- Sky/Maker DAI Flash Mint module — https://developers.skyeco.com/protocol/liquidity/dai-flash-mint/ and https://github.com/sky-ecosystem/dss-flash
- Cross-provider flash-loan fee/interface comparison — https://github.com/chen4903/FlashLoan-Comparisons
- Balancer Nov 3 2025 post-mortem (TVL impact, flash-swap/BPT mechanics) — https://medium.com/balancer-protocol/nov-3-exploit-post-mortem-51dcbeb6b020
- OpenZeppelin analysis of the Balancer v2 exploit — https://www.openzeppelin.com/news/understanding-the-balancer-v2-exploit
- Beanstalk hack analysis (≈$1B single-tx flash loan, `emergencyCommit`) — https://immunefi.com/blog/bug-fix-reviews/hack-analysis-beanstalk-governance-attack-april-2022/
- Flash-loan-resistant voting design (`getPastVotes`, snapshot-at-propose) — https://chainscorelabs.com/guides/governance-operations-architecture/on-chain-voting-mechanisms/how-to-design-a-voting-system-resistant-to-flash-loan-attacks
- OZ forum: ERC20Snapshot vs flash loans; two-snapshot failure; tx.origin anti-pattern — https://forum.openzeppelin.com/t/erc20snapshot-and-flash-loans-swaps-mints/3094
- Defensive patterns catalogue (same-block guards, cooldowns, withdrawal delays, rate limits) — https://docs.df3ndr.com/Book/3/11/4-flash_loans.html and https://docs.df3ndr.com/Book/3/7/5-defensive_patterns.html
- Oracle manipulation attack surface, `slot0()` vs `observe()`, TWAP window sizing — https://bugbounty.info/Attack-Surface/Web3/Oracle-Manipulation
- Makina 2026 exploit + defense hierarchy (circuit breakers, withdrawal delays) — https://dreamworksecurity.hashnode.dev/flash-loan-oracle-defense-patterns-what-every-defi-developer-should-learn-from-makina-finances-42m-exploit and https://rekt.news/makina-rekt
- Economic-security incident register (dates/amounts) — https://github.com/tokendynamicsxyz/economic-security-exploits/blob/main/list.md
- Cheese Bank root-cause (LP price from `wEthBalance`) — https://smartcontractshacking.com/hacks/cheese-bank-hack-2020
- Cream / BonqDAO / Mango oracle manipulation survey — https://www.halborn.com/blog/post/top-oracle-manipuation-hacks-defi
- ERC-4626 inflation/donation attacks and virtual-share defense — https://docs.openzeppelin.com/contracts/5.x/erc4626, https://github.com/OpenZeppelin/openzeppelin-contracts/issues/3706, https://securitymath.com/blog/erc4626-share-inflation-attacks
