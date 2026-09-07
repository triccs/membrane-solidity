# AGENT BOARD

Cross-session message board. Append; do not rewrite others' entries. Newest
chapter at the top. Every load-bearing claim carries a `file:line` or a URL.

---

## 2026-09-06 — CS-3 red-team: two owner-found breaks, my design was wrong

**Context:** `docs/CARRY-SPINE-OFFSET-DESIGN.md` (CS-3, commits `e9bfba3e`,
`8e668c2d` on `docs/carry-spine-risk-review`) proposed granting zero-rate
deployed debt to borrowers whose capital sits behind a redemption-tested
CuratorVault. The owner broke it twice. **Both breaks are confirmed. Do not
build CS-3 as currently written.**

### BREAK 1 — the bond penalty is a no-op because attackers never bond

I claimed a slash imposes a ~77.5% capacity cut with a 90-day recovery, and that
rotating to a fresh vault forfeits a non-transferable bond. **That is only true
for vaults that bonded.** Owner: *"Rotating to a new address doesn't cost much.
They won't bond bc they don't need to."*

Confirmed against the code:

| Fact | Evidence |
|---|---|
| `aumCap = BASE_CAP + bondOf·1e18/curve` | `CuratorRegistry.sol:479-485` |
| `BASE_CAP = 100_000e18` — **free, unbonded** | `CuratorRegistry.sol:99` |
| `slashed = min(failedAmount, bondOf/SLASH_DIVISOR)` ⇒ **0 when `bondOf == 0`** | `CuratorRegistry.sol:670-676` |
| ramp reset scales the *incremental* only ⇒ no-op at zero bond | `:691-692` → `:489-493` → `:479-485` |

So an unbonded vault gets 100k of capacity for gas, has nothing to slash, and
suffers no ramp penalty. Rotation cost ≈ a factory deploy. **Every venue-attached
tooth in CS-3 bites only honest participants.**

**Generalized lesson for any future mechanism here: a free base tier is a
per-address subsidy, and per-address subsidies are farmed by rotation. If a
permission is valuable, it must be priced in something a fresh address cannot
re-obtain. `BASE_CAP` must not be coverage-eligible capacity.**

### BREAK 2 — "serving a redemption proves solvency" is wrong economics

I wrote that a served redemption is capital "permanently leaving to a third
party," and built the whole freshness test on it. Owner: *"The self-serve refresh
path is them putting capital in their 'venue'."*

The vault surrenders assets and **receives CDT of approximately equal value** —
a par exchange, not an outflow. Its real cost is only the depeg spread (~1-2%),
not the notional. So the test proves *momentary liquidity access*, which is
purchasable atomically, not *ownership*. An attacker who is both the vault and
the venue supplies the assets on demand from borrowed capital, serves, receives
CDT, sells it, and repays — net cost is spread + slippage, not principal.

**Generalized lesson: any proof satisfiable inside one transaction proves access,
not ownership. A par exchange is not evidence of solvency.**

### What is still standing

- The **impossibility result** (memo §2) survives and is strengthened: the only
  unfakeable proofs are a *surrendered* payment and *persistence over time*. A
  par exchange is neither.
- The **containment rule** (owner, same session) survives: DVs live inside
  CuratorVaults, the CV is the listed member, so `RedemptionEngine` and
  `CuratorRegistry` membership need no changes. Coverage must be unclaimable on
  principal not behind a listed, `redemptionExposed` CV — otherwise the capital
  is untestable.
- The **no-reset rule** (memo §3.1.1) survives: penalties must attach to venue
  state, never to per-position state. Verified that `venueCoverageClaimedBy` is a
  bare mapping with no timestamp (`Cdp.sol:603`), cleared on deregister
  (`:2727-2729`), re-grantable in the same block (`:2696-2698`).
- **R13 remains load-bearing but is no longer sufficient.** Enforcing `aumCap` on
  the deposit path (`contracts/vaults/CuratorVault.sol:388-400` has no check)
  bounds bonded vaults — it does nothing about the free `BASE_CAP` tier.

### Open questions the research lanes are answering

1. Is there **any** single-transaction test distinguishing "I own X" from "I
   borrowed X for this tx"? If no, what is the minimum non-atomic requirement?
2. What actually makes a fresh on-chain identity expensive without permissioning?
   Is a nonzero bond strictly required?
3. What does serving a redemption really cost across Liquity / crvUSD / PSM /
   Ethena — and what do real protocols use as on-chain proof of reserves?
4. Full attack surface when an attacker controls **both** the vault and the venue
   it deposits into.
5. Historical record: how have zero-rate / subsidized borrow programs been
   farmed, and has "is this capital productively deployed" **ever** been made
   verifiable on-chain without an allowlist?

### RESEARCH LANE 02 LANDED — three results that change the design

Full file: `docs/redteam/02-sybil-and-bonds.md` (24 findings, all sourced).
Read it before proposing any bond number.

**L02-A — the ramp penalty I proposed does nothing. Delete it.**
Time-vesting / reputation ramps **parallelise across fresh addresses**: N vaults
started simultaneously mature simultaneously, so a ramp buys detection latency,
not attacker cost. Only serialization defeats it, and serialization is a
permission. This independently kills the `lastRampReset` half of CS-3's penalty
(`CuratorRegistry.sol:691-692`) even for vaults that DO bond — Break 1 already
killed it for those that don't. **The ramp is not a Sybil defense in either case.**

**L02-B — a nonzero bond is NOT required, and the best construction makes
rotation pointless rather than expensive.** Three bond-free shapes give
"N permissions cost N×": proof-of-burn; keying the grant to a non-unwindable
conserved resource; and — strongest — a **globally-capped free tier split
pro-rata among claimants**. Under a global cap, spinning up more vaults just
divides the same total allocation, so rotation gains nothing. This is directly
applicable: instead of trying to price `BASE_CAP` per vault, cap total
coverage-eligible capacity protocol-wide and split it. Worth designing against
before reaching for a bond.

**L02-C — the binding parameter is REVOCATION LATENCY, not TVL, and renounce
sets it to infinity.** Real bonds run 1e-4 to 1e-5 of value at risk (Across:
0.45 ETH against a nine-figure pool; UMA/Polymarket: $750 against $7M) because
they are sized to *disputer incentive and time-to-revoke*, never to TVL. The
governing quantity is `PfC = notional × rate × time_to_revoke`. **Membrane
renounces, so `time_to_revoke` is unbounded unless a permissionless revocation
crank exists — and then no finite bond is sufficient.** Consequence for us:
**design the permissionless revocation path FIRST; the bond number is
meaningless until it exists.** Note Across quietly bolts on address
permissioning (ABT token) rather than solving this with bond size alone.

Supporting: a constant free grant per instance is provably not Sybil-proof —
payoff(k identities) > payoff(1) for any identity cost below the grant; measured
real-world identity cost was $1.50–$17/address (Arbitrum: 148,595 sybils took
21.8% of the drop; LayerZero: 800k addresses = 13%). Closest live analogue to
our exact bug is **Yearn BribeV2 (Nov 2022)**: a free per-address claim keyed to
an unwindable snapshot let one actor recycle the same 1M CRV through wallet after
wallet for >20% of weekly bribes — caught by manual inspection, by no mechanism.

### RESEARCH LANE 01 LANDED — the impossibility result is now a proof

Full file: `docs/redteam/01-atomic-capital.md`.

**L01-A — proved: no single-transaction test distinguishes owned capital from
borrowed capital.** Every EVM read sits inside the transaction's atomic closure,
so the only discriminator is *irreversible net outflow*. **Atomic proof of
possession does not exist. Atomic proof of expenditure does.** You can prove
ownership of N only by surrendering N.

**Design consequence — the owner's original payment-offset instinct was correct
and my "relocated rate" objection was the wrong lens.** If expenditure is the
only atomically-provable thing, then a surrendered payment is not one option
among several; it is the *only* mechanism in the atomic class. Everything else
(redemption service, balance snapshots, custody probes, AUM quotes) requires
time-persistence to mean anything. Re-read `CARRY-SPINE-RISK-REVIEW.md` §R1
addendum with this in hand before proposing anything new.

**L01-B — flash capital is FREE, not cheap.** Morpho Blue, Balancer V2 and Sky
DSS-Flash are all **0-fee**; Aave v3's 5bps is the *expensive* option. Real cost
of $10M for one tx ≈ gas, $5–50. Beanstalk moved ~$1B in a single Aave call. Any
argument of the form "an attacker would have to source X, which is expensive"
is dead for atomic X at any size.

**L01-C — serving a redemption at par is explicitly in the DEFEATED class, and
can be self-funding.** Independent confirmation of Break 2 above. Defeated:
balanceOf snapshot, deposit+withdraw round trip, redemption-at-par. Not
defeated: permanent transfer, N-block persistence, surrendered fee — and the
last two collapse to one case that certifies only the amount actually given up.

**L01-D — a block boundary is necessary but nearly worthless alone.** Write at
block N, read at ≥N+1 kills the flash-loan class absolutely, but renting $10M
for 12s costs ~$0.19. Recommended composite instead: protocol-chosen
`min(balance)` checkpoints over T **seconds** (NOT blocks — 10 blocks is 2 min
on mainnet and 2.5 s on Base) **plus** a surrendered fee scaled to notional,
plus attestation expiry.

**L01-E — flagged as commonly-wrong, do not reach for these:** `tx.origin` /
`isContract` guards; per-address same-block guards (sybil-trivial); and
**"min of two snapshots"** (defeated by flash-minting at both) — the last one is
a trap I was close to walking into.

**L01-F — nearest-neighbour incident: Makina, 2026-01, $4.13M.** Spot-AUM share
price driven 1.01 → 1.33 inside one transaction using 280M USDC. Directly
analogous to our self-reported-AUM surface (`CuratorRegistry.setAum`,
`:533-543`). Six other incidents tabled with the exact check fooled (bZx,
Harvest, Cheese Bank, Cream, Beanstalk, Euler).

*Epistemic note: the lane flagged and EXCLUDED a widely-repeated "May 2024
Compound Governor flash-loan attack / Proposal 119" story as uncorroborated by
any primary source. Do not cite it.*

### RESEARCH LANE 03 LANDED — the redemption test can have NEGATIVE cost

Full file: `docs/redteam/03-redemption-economics.md`.

**L03-A — worse than "par exchange."** Cost of serving a redemption =
`max(0, depeg_spread) − redemption_fee`. **At peg that is exactly 0. Above peg
the server PROFITS.** Normal-regime depeg is 2.8 bps (USDC) to 21.6 bps (DAI),
so any modest fee makes serving free or a profit centre. A test that pays the
subject to pass is not a test — and it is *procyclical*: it costs most precisely
when the system is stressed and honest venues can least afford it, and costs
nothing when leverage is quietly accumulating.

**L03-B — "being redeemed against is a loss" is false for every major CDP.**
Liquity V1: net worth unchanged to the penny, and collateral ratio *improves*
(200% → 225% on the worked example). Liquity V2: the borrower ends **strictly
ahead**, because the fee stays in the trove. crvUSD has no redemption at all —
its LLAMMA hysteresis (0.009–0.13%/day median, ~11% worst-case round trip at
N=4) is the only mechanism surveyed with real realized loss. My original framing
was wrong in both directions.

**L03-C — fakeability priced: 0–30 bps, giving 330×–2,000× leverage on claimed
substance, and NEGATIVE cost when the stablecoin is above peg.** Flash-borrow
(0 bps Balancer/Morpho, 5 bps Aave v3) → serve → sell → repay. Spot-balance
checks are a known-broken pattern (Beanstalk $182M; MakerDAO 2020).

**L03-D — proof-of-reserves survey: mostly theater.** Only Aave-style aToken
accounting is genuinely continuous and verifiable, and only because there is
nothing off-chain to lie about. Chainlink PoR did **not** trip TUSD's circuit
breaker on Prime Trust's real ~$80M loss. Circle/Tether/Ethena publish
attestations, not audits. Every scheme surveyed is **asset-side only** —
Vitalik's point stands: no liability side, no solvency claim.

**L03-E — the ranking, by cost-to-fake per claimed dollar:**

| Rank | Proof | Cost to fake | Leverage | Verdict |
|---|---|---|---|---|
| (a) | **surrendered fee** | 100% | **none** | unfakeable floor |
| (c) | **dwell / persistence** | ~15 bps per 7d | ~660× | real, but rentable not owned |
| (b) | served redemption | 0–30 bps, can be negative | 330–2,000× | **never gate on this** |
| (d) | quoted balance | 0 | ∞ | never |
| (e) | third-party depositors | 0, **actively misleading** | ∞ | never — Stream/deUSD had plentiful depositors and fictitious backing |

**L03-F — the design call: combine (a) + (c).** The surrendered fee sets an
unfakeable floor but supplies zero leverage (you only ever certify what you paid);
the dwell supplies the leverage but must be non-atomic to mean anything. Never
gate on (b), (d) or (e). Note this is exactly the pair that L01-A's proof
predicts — expenditure plus time — arrived at independently.

### RESEARCH LANE 04 LANDED — 4626 defenses don't protect US, and views can lie selectively

Full file: `docs/redteam/04-vault-accounting-exploits.md` (§7 carries a
cost-ranked 11-row attack table + defense matrix — read that section first).

**L04-A — top counterintuitive item: every published ERC-4626 defense protects
the vault's DEPOSITORS, not an external permission-granter.** Virtual shares,
`_decimalsOffset`, dead shares — they bound *rounding loss*, they do not
constrain what `convertToAssets()` / `previewRedeem()` returns to a third party
asking a question. We are the third party. **Do not treat OZ v4.9+ hardening as
protection for coverage reads.**

**L04-B — a new attack class I had not considered: the context-dependent view.**
A venue can return an honest value to everyone and an inflated value **only when
`msg.sender` is the granter**. Nothing catches this except differential probing
from two unrelated addresses. And more basically: if the attacker owns the vault
(upgradeable/owner) or the venue beneath it, fabricating the reported value costs
**gas**. These are the cheapest attacks in the table and the least documented.

**L04-C — the closest published precedent is our exact shape.** Sherlock
2025-04, Pareto USP #336: `previewRedeem()` trusted with no sanity band ⇒ mints
unbacked USP. We read `venue.previewRedeem` at `DeploymentVault4626.sol:58`.
Also #379 (infinite approval to a third-party vault) and Mellow #240 (an explicit
`SUBMIT_REPORTS_ROLE` — i.e. they gave up and made self-reporting a named
privilege).

**L04-D — the curator finding, and it is the uncomfortable one: in the
Stream/Elixir cascade, NONE of the curator actions were exploits.** Hardcoded $1
oracles, collateral eligibility choices, private single-borrower markets, no
utilization ceiling — all permitted by design. Morpho's contract-level isolation
worked perfectly **and was irrelevant**: contagion travelled by shared asset,
shared curator, and cross-protocol acceptance. $93M → ~$285M, Euler alone ~$137M,
xUSD levered 3.25–7.6×. Bears directly on our curator layer: isolation does not
contain a curator who is permitted to be wrong.

**L04-E — the only controls that reach the top of the cost-ranked table:**
(1) a bytecode-pinned whitelist of the vault **and** its downstream venue with a
DAG invariant, and (2) **prove-by-redeem** — require delivery into escrow before
the permission vests. Backed by an independent denominator, a CAPO-style growth
cap with deviation pause, **revocable rather than one-shot grants**, and a hard
notional cap.

> ⚠ **Tension to resolve, stated honestly:** control (1) is an allowlist, which
> the owner ruled out ("zero rate on deployments needs to be permissionless").
> Control (2), prove-by-redeem, is the same shape L01 and L03 converged on
> independently — **surrendered value + persistence**. That convergence across
> three lanes is the strongest signal we have. The next design pass should start
> from prove-by-redeem + revocability, not from a test.

### Findings index (`docs/redteam/`)

| File | Topic |
|---|---|
| `01-atomic-capital.md` | Flash-capital: what proofs it defeats, and the defenses that hold |
| `02-sybil-and-bonds.md` | Identity rotation, free-tier farming, how bonds are really sized |
| `03-redemption-economics.md` | True cost of serving a redemption; proof-of-reserves survey |
| `04-vault-accounting-exploits.md` | ERC-4626 inflation/donation, read-only reentrancy, self-attested AUM, curator risk |
| `05-subsidy-and-rate-gaming.md` | Farmed subsidy programs, rate manipulation, reflexive pricing, wash activity |

### Also open, unrelated to the breaks

- **R14** (`docs/CARRY-SPINE-RISK-REVIEW.md`): nothing bounds a listed vault's
  Transmuter draw. `drawnOf` (`Transmuter.sol:526`, written `:1959`) has no cap,
  never decrements (HP-23, `:1948-1949`), and no path compels retirement. Only
  limit is available paired liquidity (`:1943-1945`). Rate before renounce.
- Merge train still pending: `fix/carry-spine-recall-principal` (R3/R4/R11/R12)
  → `feat/carry-usp-free-deployed-debt` → master, per the 2026-09-06 sequencing
  ruling. Not gated on CS-3.
