# AGENT BOARD

## ▶ START HERE — cold-start index (2026-09-06 session close)

Read this section first. Then get the tagged entries with `scripts/board.py`
(`toc`, then `get <id>` or `tag <TAG>`). Do not read the file from top to
bottom. The `agent-board` skill gives the full procedure. Every load-bearing
claim has a `file:line` or a URL. **Nothing in this file is speculative unless
it says so.**

### The settled CS-3 v2 design (all owner-ruled this session)

```
payment   min(declaredApr · AUM · Δt/YEAR,  gain)   APR-denominated; the cap is on
                                                    the AMOUNT, so no APR estimation
charge    max(0, a − o_v)                           borrower side; clamped + smoothed
                                                    in Cdp._refreshAdaptiveRate
a         depth-weighted avg of cheapest X=9% AUM   genesis 1% is a SEED, not a floor
AUM       protocol-TRACKED, never self-reported     kills R15 at the root
φ         swapFee × (1 − o_v/a), ≥50bp, on          makes the queue bottom painful;
          redemption below `a`  →  TRANSMUTER       linear; never credited to o_v
coverage  SEGREGATED position in the CuratorVault   containment = a port, not a design
exclusion static 14 days on redemption failure

DROPPED:  κ · 30d trailing window · T_BASE · declaredApr bounds · open fee ·
          close fee · bonds · challenges · ramp penalty · redemption-PASS tests
```

### Ruling index

| Tag | Subject |
|---|---|
| T1 | Trailing window REMOVED (not shortened). Smoothing stays on the borrower side only. |
| T2 / T12 | `a` = depth-weighted average of the cheapest **X = 9%** of AUM. A low X lowers the R18 threshold. |
| T3 | **The protocol tracks AUM. A vault never self-reports it.** This replaces R13 as the remedy. |
| T4 | Payment is APR-denominated. The FORGIVEN state is retracted. R11 as merged needs no change. |
| T5 | Curator anchor = queue position vs redemption volume, **not** the aggregate rate |
| T6 / T10 | Exclusion on redemption FAILURE. The window is a **static 14 days**. |
| T7 → T8 | Setter/taker separation. **R17 is DEAD.** The construction separates the roles. |
| T9 / T13 | **φ** = Transmuter fee on redemptions below `a`. Linear. **≥50 bp.** |
| T11 | **κ DROPPED** — both justifications dissolved |
| T14 → T16 | φ applies to **redemption only**. Open and close fees are REJECTED as scope creep. |
| T15 | `CuratorVault` IS ERC-4626. Its shares are for **lending curation only**. |
| T17 | **φ goes to the Transmuter**, not RevDist. |
| T18 | Venue recall asks only for the liquidation amount, down to borrow LTV after fees. The keeper is paid on the whole ask. Change proposed, not merged. |

### Open tasks

| ID | Task | Entry |
|---|---|---|
| **Q1** | Remove quadratic voting from all voting areas: Governance flag, Quint, §8 spec, skills. Attackers have the incentive and the time to split stake into many wallets. Defenders have neither. So quadratic voting helps attackers. | `scripts/board.py tag Q1` |

### Open defects (none block the merged spine)

| ID | Severity | Status |
|---|---|---|
| **LtvDisco initcode −213 B** | 🔴 possible mainnet-undeployable (EIP-3860) | open, unrelated to CS-3 |
| **R15** | denominator self-reported | closed by T3's tracked AUM |
| **R13** | `aumCap` unenforced on inflow | superseded by T3 |
| **R14** | nothing bounds Transmuter draw | open, rate before renounce |
| **R16** | bucket-membership manipulation | likely moot under T2's depth-average — verify |
| **R18** | queue shield | closed by φ (T9/T13/T16) |
| **R17** | free-rider capture | **DEAD** (T8) — do not re-derive |
| **R19** | LE partial recall then sale sized on stale debt (Low) | fix proposed on `fix/le-partial-recall-sale-sizing`, waits for owner sign-off |
| **R20** | fee legs raise LTV, so a deep breach cannot be liquidated | open, found while testing R19, needs owner triage |
| **O9** | a venue that delivers less than the recall ask leaves the position above borrow LTV | filed under T18, needs an owner decision |

### Corrections I made this session (do not repeat them)

1. **PASS and FAIL are asymmetric.** Lane 03 proved that a passed redemption
   proves almost nothing. I wrongly killed the FAIL branch too. Never gate a
   benefit on a pass. Always gate a penalty on a failure.
2. **I flagged R17 three times in three shapes** (free-rider capture →
   self-dealing → dead). I reasoned about *who the actors might be*, not about
   *what the mechanism forces*. Ask: does an assumption separate the roles, or
   does the construction?
3. **My T8 "dominance" argument was wrong** — suppression's drain cost saturates
   while its benefit is linear in queue position ⇒ increasing returns.
4. **The FORGIVEN state was invented** — `min(aprAmount, gain)` already caps at
   what was earned. R11 as merged needs no change.
5. **The open-fee exploration was scope creep** on a problem T13 had solved.

### Shipped and merged

Carry spine is **on master** (`a7c8d72f`). Tests: 3824 passed / 0 failed /
3 skipped. Selector PASS (waivers unchanged at 3). Coverage 89.36/69.87. Both
deploy sims green. Hardenings R3/R4/R11/R12 included.

**Simulator + spec artifact:**
`https://claude.ai/code/artifact/6ce411fd-7a60-4bdb-98d4-aa670e57d0ff`
(source `docs/cs3-v2-simulator.html` — φ curve explorer is Part 1.5).
**Research:** `docs/redteam/01`–`05` (atomic capital, sybil/bonds, redemption
economics, vault accounting, subsidy gaming).

---


Cross-session board. Append only. Do not rewrite the entries of other
sessions. The newest chapter goes at the top. Every load-bearing claim carries a `file:line` or a URL.

---

## 2026-10-05 — 🟡 RULING T18 (OQ-18): venue recall asks only for the liquidation amount — change proposed, owner merge needed [T18,R19,O9]

Step 1.5 now asks the venues for the debt that lands the position at borrow LTV B after this call's fees. Before, it asked for up to the full debt. The change is on branch `claude/affectionate-rubin-3yvdb9`, stacked on R19. It is NOT merged.

### Owner direction and rulings (2026-10-05)

- Direction, verbatim: "The engine needs to only ask for what needs to be liquidated, not full debt." and "I should ask for the liquidation amount which is current LTV down to borrowable LTV."
- OQ-18a: the ask INCLUDES this call's fees. The position lands at B after the fee legs.
- OQ-18b: NO debt-minimum floor on the ask. A shortfall that Step 2 sells still gets the floor.
- OQ-18c, verbatim: "The Keeper should be paid the total ask pre-anything." The lanes keep their rules.
- OQ-18d: the SAME rule at every LTV, insolvency included.

### What changed

- `LiquidationEngine._recallAsk`: `r = (D − B·C + B·s) / (1 − B·ρ·P)`. ρ is the ramp plus liqFee at the raw pre-recall LTV, measured from max LTV. When Step 9's fee-base cap binds, `r = D − B·(C − ρ·C − s)`.
- Step 1.5 sends `min(retrievable, recallAsk − totalRepaid)` per venue.
- The recall-only lane bills the keeper on `recallAsk`, even when the venues cure the position with less.
- `_rampRate` is shared by Step 9 and `_recallAsk`, so the ask uses the exact Step-9 rate (N13.2).
- The lane a call takes does not change. If the venues cover the ask, the old full-debt ask also cured. If they cannot, both asks recall the same amount.

### Evidence (2026-10-05)

- **Full suite** `forge test --skip CuratorAprRate`: 4694 passed, 1 failed, 4 skipped (186 suites). The failure was `LEIntegration` pinning the old ask. It was updated and re-run green with the 7 other touched suites (46 of 46). R19 baseline: 4687.
- **Negative control:** with R19's `LiquidationEngine.sol` swapped back in, 17 of 31 tests in the three touched suites fail. The instance test recalls 3,800 against an ask of 384. The class detector `testFuzz_RecallAsk_LandsAtB_AfterFees` fails on its first run. `test_PartialVenue_ShortfallSoldByStep2` passes on both engines, because the shortfall lane does not change.
- **Gates:** `scripts/check-sizes.sh` passes after the LiquidationEngine row moves 21,997 → 22,575 B (+578 B, 2,001 B under EIP-170). Both deploy-conformance sims pass. `check_drift.sh` is clean.

### Branch scan (the owner asked for it first)

All 25 remote branches were scanned on 2026-10-05. None changed the ask. `feat/curator-incentives-integration` (Carry, B18) still asks for the full debt. Port T18 when Carry merges. `claude/sharp-planck-n89k87` (liqFee removal) edits the same recall-only lane, so expect a merge conflict there.

### I was wrong about

- **I first sized the ask from the Cdp's price-scaled `currentLtv`.** The Stream-4 mock stages a canned POST-recall LTV, so a pre-recall read saw the cured value and asked for 0. Off peg, the scaled LTV can read under B while the Cdp's raw gate let the call in. The ask now uses the raw ratio from amounts × prices, as `CdpInternal.insolvent` and the recall-only lane do.
- **I assumed a venue delivers what it is asked.** On master it does not. The CuratorVault pays the Transmuter usage fee out of the delivery, so the engine receives 99% of the ask in the fixture. Every "lands exactly at B" test failed by exactly 0.99999%. That ratio was the tell. This is now O9.
- **I proposed keeping the 2026-09-17 fee base, min(sale target, recalled).** The owner ruled the keeper is paid on the whole ask. My question also used too much jargon. Ask the owner in plain terms.
- **I stashed `contracts/` while a build was running** (to run a gate on the base). The compile had read its input already, so no harm was done. Do not do this (validation skill §9.1).

### Filed, not fixed

- **O9 (needs an owner decision).** When a venue delivers less than the ask, the position lands above B. Two causes: the master return-leg conversion fee (1% to 5%), and a cure with less than the ask, which still bills the whole ask. Example: 81% on an 80% line with a 1% fee lands about 0.04 points above B (`test_VenueConversionFee_LandsJustAboveB_KeeperPaidOnFullAsk`). The engine does not top up. The Carry return leg is fee-free, so it lands exactly at B.
- **Confirm the LTV measure.** Raw and price-scaled LTV are equal on peg. If CDT were more than M/B above peg (about 3% to 4%), a fully delivered ask would miss the recall-only lane, and Step 2 would sell instead.
- **Pre-existing, not touched:** the unguarded-mutator gate is red on the base (`Collateral.pokeLtv`, see R19). `test/CuratorAprRate.t.sol` does not compile (O8).

## 2026-10-05 — 🟡 DEFECT R19: LE partial recall then sale is sized on stale debt (Low) — fix proposed, owner sign-off needed [R19,R20]

The main lane sized the sale on the Step-1 debt with the post-recall LTV, so it under-sold by `r × (1 − f(L1))`. A fix and three N1 artifacts are on branch `fix/le-partial-recall-sale-sizing`. It is NOT merged.

Origin: the 2026-10-04 "LE DEFECT (Low, CONFIRMED by static read)" entry on the owner's local board. This chapter records the results.

### What was done

- **Instance regression (real path, no mocked organ):** `test/regression/LePartialRecallSaleSizing.t.sol`. It drives `Cdp.liquidate` → LE Step 1.5 → the real CuratorVault/DeploymentVault recall → LiqQueue sale.
- **Pre-fix RED, measured:**

  | Case | L0 → L1 | Sale pre-fix | Restore-to-B sale | Pre-fix result |
  |---|---|---|---|---|
  | worked example 1 | 90% → 85% | 2,704.9 | 2,956.1 | sale-only landing 78.0%, not 77.0% |
  | worked example 2 | 99% → 81% | 251.1 | 1,343.5 | above the 80% line after the call |
  | pre-recall insolvent | 103.4% → 81% | **0** | 1,286.0 | sells nothing, keeper still billed |

- **Fix (proposed):** `_getRepayQuantities(p, debt)` takes the debt explicitly. The main lane sets `repayTarget = totalRepaid + target(totalDebt − totalRepaid, L1)` (`contracts/LiquidationEngine.sol`, `_step2_collateralAssess`). The recall-only lane passes the pre-recall `totalDebt`, and its result is unchanged.
- **Class detector:** `testFuzz_PartialRecall_SaleLandsAtBorrowLtv`. It checks that the sale-only landing is B, two-sided. It kills M0 (the original), M1 (no add-back, under-sale) and M2 (stale debt plus add-back, over-sale). Provenance: `mutation_campaign/le-partial-recall-sale-sizing/REPORT.md`.
- **Post-fix suite:** `forge test --skip CuratorAprRate` gives 4687 passed, 0 failed, 4 skipped (185 suites).

### Behaviour changes the owner must approve

- **Fee base** grows by exactly `r × (1 − f(L1))`. It stays below the base of the same breach with no venue (`x − r·B/(1 − B) < x`). The fee rate does not change.
- **Debt floor** now uses live debt. If live debt is `< 2 × dMin` and the restore chunk is `< dMin`, the whole post-recall remainder is sold. Pre-fix, the floor could pick `dMin ≤ r` and sell nothing.
- With no recall in the call, the result is byte-for-byte the old expression.

### I was wrong about

- **I thought `--gas-limit 30000000` was safe for every run.** It is not. The test contract's own deployment runs out of gas at that limit (`constructor() OutOfGas`). Use the repo default for this suite.
- **I expected the fixed case 1 to land under the line.** It does not. The sale lands at exactly 77.0%, but the Step-9 fee legs then take the position to 80.37%, above the 80% line. The `_getRepayQuantities` comment says fees leave the position "marginally above B … still below maxLtv". That is false when L1 is about 85% or higher on an 80% line. This led to R20.

### Filed, not fixed

- **R20 (open, severity not rated).** With NO venue, a keeper call on an 80%-line position at L0 = 90% or 95% reverts `LiquidationRaisedLtv` (`0xdc23909c`). The probe ran on the real fixture. Cause: Step 9 takes `(callerRate + liqFee) × repayValue` of collateral on top of the sale. When `L × (1 + f) ≥ 1`, any sale raises the LTV, and `Cdp.liquidate` STEP 6 reverts. On an 80% line with a 1% protocol fee, the bound is L ≳ 89.6%. On a 90% line it is L ≳ 94.5%. Such a position cannot be liquidated until the price recovers or the position passes 100%. A throwaway probe found this (not committed). It needs an owner ruling before any fix.
- **O8: `test/CuratorAprRate.t.sol` breaks the build on master `32056e97`.** It calls a 3-argument `CuratorRegistry.initialize` and the removed `setAum`. It is the intentionally-RED CS-3 v2 target file (`d76438a0`), but it fails to COMPILE, so a plain `forge test` cannot run.
- **Pre-existing unguarded-mutator hook flag:** `Collateral.pokeLtv(bytes32)` (`contracts/Collateral.sol:608`) is not classified in `scripts/unguarded-mutators.json`. This change did not touch it.

## 2026-10-02 — 🟡 OPEN TASK Q1: remove quadratic voting from all voting areas

**Owner ask (2026-10-02):** remove quadratic voting wherever it exists. Not
started.

**Why (owner, 2026-10-02):** quadratic voting is supposed to protect us by
making it a hassle for attackers to gain voting power, since they have to split
their stake across many wallets (N wallets · √(x/N) = √(N·x) > √x). But that
hassle doesn't fall on both sides equally. Attackers have both the incentive
and the time. They are getting paid for the attack, so splitting wallets is part
of the job, and they have already priced its cost into the attack before
starting. Defenders (honest, passive holders) have neither: no payoff for
splitting just to keep their weight, and no reason to spend time on it. So the
hassle mostly stops the side that has no incentive or time to deal with it. Defenders vote with one wallet, attackers
with many, and attackers gain *relative* weight. The rule ends up making
attacks easier, so drop it. Use linear weighting, with the 66% supermajority
(`docs/TEMPLATE-VOTE-DESIGN.md:160,165`, which already recommended DROP) and
weight based on capital at risk (§8) as the real defenses. Do not re-propose a
sqrt/quadratic transform as an anti-whale or anti-sybil measure.

Verified present (grep, this date):

- **Live code** — `Governance.sol`: `quadratic_voting` config flag (`:106`),
  `_quadraticApply` (`:531-535`, `isqrt` when on) applied on submit (`:257`)
  and on vote (`:339`); header notes `:21`, `:26-27`, `:35`. Flag is `false`
  in `DeployFullSystem.s.sol:535`, so production is linear today — this is
  dead-flag removal, not a behaviour change on the deployed config.
- **Tests** — `test/Governance.t.sol:56,629,643` (two `test_Quadratic_*`
  cases), `test/invariants/GovernanceInvariants.t.sol:115`,
  `test/regression/Bug01.t.sol:47` (struct literal field).
- **Spec** — `specs/quint/organs/governance.qnt:92,316,361` +
  `specs/quint/tests/governance_test.qnt:33`; `specs/verbose/03-auxiliary-economic.md`
  §1.2 (`:96-103`) and VO-G7 (`:2223`); `SOLIDITY_PORT_GUIDE.md:193,406`.
- **Design target** — `AUTONOMOUS_COLLATERAL.md` §8: capital-at-risk weight is
  `sqrt(usdValueAtRisk × timeStaked)` (the `sqrt` is the quadratic diluter;
  `:420` calls it "the standard quadratic-vote" pattern). Must become linear in
  the spec too, or the next port re-introduces it.
- **Skills** — `membrane-defi-reference` §8.1/§8.2 (`:554-592`, `:644`),
  `membrane-architecture-contract:227`; mirror in `.agents/skills/`.
- **NOT voting:** `Staking.sol:135` ("quadratic dedupe scan") and
  `04-infrastructure.md:623,2068` (quadratic FV cost) — leave alone.
- `MembraneMath.isqrt` (`contracts/lib/Math.sol:103-113`) — check for other
  callers before deleting; its only documented user is Governance.

**Gates this touches:** `.sol` + `.qnt` change ⇒ spec sync + SPEC_MAP row
(membrane-change-control); `Config` struct change ⇒ every literal in tests and
both deploy scripts; Lean `IsqrtMonotone` stays (math lib), its Governance
citation goes.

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

### RESEARCH LANE 05 LANDED — all five in. The two results that decide the design.

Full file: `docs/redteam/05-subsidy-and-rate-gaming.md` (32 sourced findings).

**L05-A — a perpetual zero-rate loan of X is economically a GRANT OF X.** PV of
`X·r` discounted at `r` **is X**. So an attacker's rational one-time spend to
secure *durable* eligibility approaches the entire principal — not the annual
carry, which is what I was implicitly pricing against all session. **Consequence:
no one-time proof can ever be sufficient. Eligibility must be re-proved with a
real, recurring, per-period cost.** This is the single hardest constraint found
all day, and it retroactively invalidates every "the faker would have to spend
Y once" argument in the memo.

**L05-B — the scaling result: attacker budget is O(X), evasion cost is O(1).**
At r = 5% the fake-to-budget ratio runs **25:1 at $1M, 250:1 at $10M, 500:1 at
$100M**. Any fixed-cost predicate is weakest exactly where it matters most. Fixed
bonds, fixed dwell sizes and fixed test amounts are all disqualified — the cost
of eligibility must scale with the notional it exempts.

**L05-C — "productively deployed" has NEVER been made verifiable on-chain
without an allowlist.** Gearbox is the closest and it verifies *custody +
destination*, not productivity — and a whitelisted DEX adapter is a universal
escape hatch (swap to stables inside the credit account and sit). Answering the
open question directly: the honest answer is *none*.

**L05-D — every usage heuristic ever shipped was farmed inside one cycle.**
Compound COMP lasted 15 days (≥80% of DAI borrow recursive; DAI supplied = 3× the
DAI in existence). LooksRare hit 94.5% wash volume against zero-reward controls
at 0.5–9% — proving the reward *causes* the measured activity rather than
revealing it.

**L05-E — on the reference rate, both directions fail.** Reflexive fails (Sky
sets its own SSR while supplying $50M/day into the Aave rate it reads);
non-reflexive also fails (GHO depegged to $0.95, eight rate proposals in eight
months). The only fix with regulatory precedent is IOSCO's **usage cap**:
bound referencing notional against the depth of the reference market. Not a
better formula — a cap. Directly applicable to `avoidanceRate()`.

### 🔴 R15 — NEW, and it is against ALREADY-MERGED code, not CS-3

**`realizedRate` is an `assets ÷ shares` primitive with an attacker-controlled,
self-reported denominator.**

`realizedRate(vault)` = annualized trailing settled payments ÷ **`reportedAum`**
(`CuratorRegistry.sol:559-571`), and `reportedAum` is whatever the vault pushed
via `setAum` (`:533-543`), which validates nothing. A near-zero denominator
yields an enormous rate — which sets `bucketOf` (`:577-580`) and therefore
redemption ordering, i.e. **a vault can buy the top of the ladder and be redeemed
last, for free.**

Lane 05 documents this exact primitive being exploited repeatedly:
**dTRINITY (2026-03) inflated Aave's `liquidityIndex` 6.2-million-fold and
PERMANENTLY via a near-zero denominator**; Cream/yUSD $130M; Resupply $9.8M;
Morpho PT-reUSD $36.4M. Lane 04 independently flagged the same shape
(Makina 2026-01, share price 1.01 → 1.33 in one tx).

**This is not a CS-3 concern — it is live on master today.** Rate it before the
merge train, and note it interacts with R13: enforcing `aumCap` bounds AUM from
above but does nothing about a floor near zero.

---

## SYNTHESIS — where the next design pass must start

All five lanes converge. Nothing in CS-3's mechanism survives; three of its
*constraints* do.

| Requirement | Source | Kills |
|---|---|---|
| Cost must be **recurring**, never one-time | L05-A | every "faker spends Y once" argument |
| Cost must **scale with notional** | L05-B | fixed bonds, fixed dwell, fixed tests |
| Only **surrendered value** is atomically provable | L01-A | balance/custody/quote proofs |
| Persistence must be **non-atomic, in seconds** | L01-D | block-count guards |
| Grants must be **revocable**, not one-shot | L04-E | permanent eligibility |
| Never gate on quotes, redemption service, or third-party depositors | L03-E | the entire CS-3 test |
| Reference rate needs a **usage cap**, not a better formula | L05-E | reflexivity patches |

**That set describes a recurring, notional-scaled, surrendered payment with
revocable eligibility — i.e. the owner's original payment-offset, with the two
things it was missing: revocability and a usage cap.** Start there.

### OPEN — carry-stability / rate-volatility (owner raised 2026-09-06, UNRESOLVED)

Owner: *"Without absolute positive carry, our avoidance rate is as volatile as
the venues in play. That's not a great user experience at all."* **No fix chosen
— owner dismissed the options and the decision is pending. Do not implement
anything here.** Verified facts only, below.

**Already exists (may not be widely known):** the borrower-facing rate is
**already clamped and smoothed**. `Cdp._refreshAdaptiveRate` (`Cdp.sol:4309-4325`)
reads `avoidanceRate()` (`:4317`), clamps into
`[minAdaptiveRate, maxAdaptiveRate]`, then applies
`CdpInternal.adaptiveSmoothRate` exponential smoothing before accrual. The
registry's own output is **unsmoothed** and can jump between consecutive calls,
but that raw jumpiness does not reach the borrower directly. Falls back to
`ratesConfig.baseInterestRate` if `avoidanceRateSource` is unwired.

**Three distinct volatility sources:**

| # | Source | Evidence | Smoothing helps? |
|---|---|---|---|
| 1 | 30-day trailing payment window, annualized **×12.2** — one lumpy settled payment spikes a vault's `realizedRate` for a full month | `PAYMENT_WINDOW_S = 30 * 1 days` (`CuratorRegistry.sol:146-149`); `realizedRate` `:562-571` | partly — lags it |
| 2 | The rate is the **AUM-weighted mean of the LOWEST non-empty bucket only**, filtered to `redemptionExposed` and `aum ≥ MIN_AUM_DISCOVERY_BPS` (300 = 3%), else hold-last | `_refreshAvoidanceRate` `:802-834`, `:820`, `:825`, `:143`; genesis `GENESIS_AVOIDANCE_RATE_WAD = 1e16` (1%) `:136`, seeded `:365` | no — a thin set, and bucket-composition changes are discrete jumps |
| 3 | **Procyclicality** — `a` is what vaults pay to avoid being redeemed, so it rises with redemption pressure while venue yields do not. Squeezes carry hardest in stress and pushes deleveraging into stress. | structural | **no — smoothing a procyclical signal only lags it. Speed and range are boundable; a correlation sign is not.** |

**Separate finding: `declaredRate` does NOT feed `avoidanceRate()`.** The
aggregation is built entirely from `realizedRate` (payment-window based), so the
7-day `DECLARE_GATE_S` (`CuratorRegistry.sol:115`, gating `declareRate` `:551-556`)
does **not** throttle a vault's contribution to the borrower-facing rate — only
the 30-day payment window does. ⚠ Check this against N2 row **HP-A17**, which
cites "the registry's own 7d `DECLARE_GATE_S` on the protocol rate" as a **WIN**
mitigation; if that gate does not reach the borrower-facing path, the row's
mitigation story is weaker than written. (`declaredRate` IS read by
`CuratorVault.settleProtocolPayment` for the protocol leg — the finding is scoped
to the avoidance-rate path, not to the split.)

**Options put to the owner and NOT chosen** (recorded so they are not
re-derived): (a) gains-cap the charge at `θ ×` the borrower's realized gains —
delivers absolute positive carry and decorrelates from `a`; newly affordable only
because the `κ` usage cap bounds A4's payoff to bounded pro-rata dilution rather
than unbounded free leverage; (b) tighten the existing clamp/smoothing, lengthen
the payment window, switch from lowest-bucket-mean to a median across buckets —
cheapest, existing machinery, but bounds speed only, not sign; (c) both.

### RULED 2026-09-06 — APR-DENOMINATED CURATOR RATE (resolves the volatility ask)

Owner: the curator chooses the rate, but it must **(1) not automatically scale
with yield** (so not a flat %), and **(2) not exceed the yield unless it is the
protocol's base avoidance rate**.

**Mechanism — no APR estimation anywhere:**

```
protocolPay = min( declaredApr × AUM × Δt / YEAR ,  gain )
                   time-proportional term            raw amount cap
```

- **Doesn't scale with yield**: double the yield, first term unchanged.
- **Never exceeds yield**: the cap is on the AMOUNT, so no estimator is involved.
- **Rate property emerges from the `min`**: over any horizon,
  `effective o = min(declaredApr, realized yield APR)`. Underearn ⇒ the gain cap
  binds and the paid rate IS the yield; overearn ⇒ the APR term binds.
- Requirement (2)'s exception is the borrower-side statement: cost exceeds yield
  ONLY at the base avoidance rate, which is the irreducible case from §2's
  impossibility result.

**Do NOT annualize a single settlement flow to estimate yield APR.** Settlement
is permissionless and `Δt` is curator-controlled, so settling right after a yield
event gives tiny `Δt` / large `g` / enormous implied APR — the ×12.2 spike
relocated into the cap. The error is ASYMMETRIC: overshoot loosens the cap (lets
`o` inflate and cheapen borrower debt beyond what is real), undershoot tightens
it (charge-side, safe). Unbiased-on-average with curator-controlled variance and
a one-sided exploit is not safe to gate on. The `min`-on-amounts form avoids the
question entirely.

**Side benefit:** kills volatility source #1. `realizedRate` becomes
≈ `declaredApr` — near-deterministic rather than a noisy quotient — so discovery
reads a stable number by construction.

#### ✅ RETRACTED — the "FORGIVEN state" below was my error (owner caught it)

**There is no over-pull, so no forgiven state exists.** `min(aprAmount, gain)`
already caps the payment at what was earned; the cap binding is the rule working,
not a shortfall. The only shortfall cause remains R11's original one — the gain
existed but the vault could not move it (illiquidity) — which is arrears.
Arrears also cannot violate requirement (2): each period's intended is ≤ that
period's gain, so **cumulative paid ≤ cumulative earned** however long arrears
carry. **R11 as merged (`ce5d3413`) is CORRECT and needs no change.**

#### ~~CONFLICT with R11~~ — SPURIOUS, retained only so it is not re-derived

R11's arrears ledger treats **any** shortfall as owed. Under APR-denomination
there are two shortfall causes and they must be distinguished, or cumulative
payment exceeds yield and requirement (2) breaks:

| `protocolPay > actual` because | Treatment |
|---|---|
| vault had the gain, lacked liquidity | **ARREARS (owed)** — R11 as shipped |
| vault never earned the gain | **FORGIVEN (not owed)** — new, required |

#### Curator motives for raising the declared rate (owner asked for the full set)

1. **Avoid redemptions** — pay more, rank higher, walked later. The intended one.
2. **Attract borrower flow (benign, wanted)** — a higher `o` lowers deployed-debt
   cost for borrowers behind that vault, so curators compete to cheapen borrower
   debt. Keep this incentive.
3. **🔴 Manipulate `avoidanceRate` via BUCKET MEMBERSHIP (new, adversarial).**
   `_refreshAvoidanceRate` (`CuratorRegistry.sol:802-834`) averages only the
   **lowest non-empty bucket**, filtered at `MIN_AUM_DISCOVERY_BPS = 300` (3%,
   `:143`). So the declared rate also chooses whether a vault is in the set that
   *defines* `a`. A borrower-heavy curator wants `a` low and can park a
   just-over-3% vault paying near-zero in the floor bucket to drag it down; a
   lender-heavy curator wants `a` high and can exit the floor set by raising its
   rate. Cheap because the defining set is thin by construction. **Distinct from
   R15** (that is the denominator; this is set composition). Needs its own pass.

### OWNER RULINGS 2026-09-06 (late) — CS-3 v2 is NOT RATIFIED

Owner: *"I'm not certain I signed off on the CS-3 v2 mechanism bc it likely
changes with these other points."* **Correct — he did not.** Earlier answers on
individual sub-questions were not sign-off on the whole; the memo was written as
though they were. `docs/CARRY-SPINE-OFFSET-DESIGN.md` now carries a NOT RATIFIED
banner. Four rulings below change it materially and are **not yet folded in**.

**T1 — the 30-day trailing window is DELETED, not shortened.** Owner: *"the vault
which is paying the rate to the protocol shouldn't be smoothed, only the direct
debt costs should be smoothed."* Correct, and it falls out of the APR rule: the
window exists ONLY to convert lumpy payment events into a rate. Make the payment
time-proportional and `realizedRate ≡ declaredApr` — there is nothing left to
smooth. `PAYMENT_WINDOW_S` / the 30-slot ring buffer
(`CuratorRegistry.sol:146-149`) becomes dead surface. Smoothing survives on the
**borrower side only** (`Cdp._refreshAdaptiveRate`, `Cdp.sol:4309-4325`).
Kills volatility source #1 at the root rather than lagging it.

**T2 — `avoidanceRate` = depth-weighted average of the cheapest X% of AUM**,
replacing the lowest-non-empty-bucket mean + `MIN_AUM_DISCOVERY_BPS` 3% dust
floor (`_refreshAvoidanceRate`, `:802-834`, `:143`). Same construction an order
book uses for VWAP-to-depth. Removes the bucket-boundary cliff and the dust
threshold, and **makes R16 expensive**: to move the rate you must control X% of
AUM, not squeeze a dust vault into a thin bucket. Kills volatility source #2.
New param: X.

**T3 — 🔴 AUM MUST NOT BE SELF-REPORTED. Derive it from protocol-observed
flows.** Owner: *"we should be able to track the assets that were sent to the
vault alongside any shortfalls… if we just force all deployment/curator vault
allocations to go through our mint flow we can track that as well since the
self-reporting of AUM was raising its own problems."* This is the strongest item
in the session and it **supersedes R13-as-the-fix**: capping AUM bounds it from
ABOVE, and the paying direction is the FLOOR. A tracked-flow ledger
(`trackedAum[vault]` ++ on observed inflow, −− on observed outflow/shortfall,
never written by the vault) removes `setAum` (`:533-543`) and the spot
`totalAssets()` read entirely, so the dTRINITY / Makina / Cream primitives have
nothing to grip. `drawnOf` (`Transmuter.sol:526,:1959`) already supplies the
transmuter leg. Implied rule = the containment rule generalized: **capital that
did not enter through a tracked path does not count.** Larger architectural
change than anything currently in the memo. **Closes R15 at the root.**

**T4 — APR-denominated payment (see the ruling section above), with the FORGIVEN
state retracted.**

**Still undecided:** `κ` (usage cap), X (the depth percentage), `declaredApr`
bounds, and whether the base avoidance rate remains an absolute floor.

### 🔑 T5 — THE CURATOR ANCHOR IS QUEUE POSITION, NOT `a` (owner, 2026-09-06)

Owner: *"Liquity v2's redemption incentive doesn't collapse its rates though so
why would it for us?"* This is the most useful correction of the session and it
invalidates a modelling assumption I made, plus possibly R17.

**Why Liquity V2 doesn't collapse:** a trove's rate is its OWN PRIVATE COST. It
is redeemed lowest-rate-first, so the consequence lands on the participant that
chose the low rate. Nobody else's price is set by it. **A private cost cannot
collapse — each participant bears its own choice.**

**Why CS-3 v2 as written could:** `a` is a PUBLIC PRICE derived from the cheapest
X%, charged to borrowers — and under §5's discovery split the free-riders both
dominate that set and benefit from the low price. **A public price derived from
the cheapest participants collapses when those participants are its
beneficiaries.** That is the R17 shape.

**The modelling error:** I had curators anchoring on `a(t−1)` — a RELATIVE
quantity with no floor, which chases itself down. That produced the degenerate
fixed point the first simulator hit, which the build agent then patched with an
invented "affordability anchor". **The real anchor was available all along:
curators race QUEUE POSITION against expected REDEMPTION VOLUME** — an ABSOLUTE
quantity, which cannot chase itself.

**The curator's real cost of being redeemed** (reconciles with L03-A, where
serving a redemption is a par exchange costing ~0): redemption **drains AUM, and
AUM is the curator's fee base.** So the decision rule is

```
maximise:  curatorFeeRate · E[AUM retained]  −  payment
```

a well-defined interior optimum that never references `a`. Rates do not collapse
for the same reason Liquity's do not.

**⚠ R17 IS THEREFORE IN QUESTION, NOT CONFIRMED.** Under the corrected anchor,
free-riders sit at the bottom of the queue and **bleed AUM to every redemption**,
which shrinks exactly the discovery weight that gave them capture. Free-riding is
not costless. The simulator is being re-run with the queue-position anchor to
determine whether R17 survives, and if so to characterise the precise
(X, κ, redemption volume, free-rider share) region where `a` still collapses —
that region, not manipulation cost, would be the real constraint on X.
**Do not act on R17 until that re-run reports.**

**Also ruled (owner, same message):**
- The genesis 1% is a **SEED, not a floor** — used only when discovery has no
  qualifying data (hold-last). Treating it as a permanent floor would force cost
  above yield in low-yield regimes for no reason.
- **`declaredApr` needs NO upper bound** — the gain cap already binds what a
  curator can actually pay; declaring more just means "pay 100% of gains", which
  is the curator-fee question already ruled as market discipline (R7). One fewer
  parameter.
- Consequence worth keeping: because `a` is built from payments each capped at
  their own venue's yield, **`a` inherits the cap** —
  `a ≤ weighted-avg(y_i)` over the cheap slice. So negative carry means
  RELATIVE underperformance vs the cheapest slice, not "yield below 1%". That is
  the closest thing to absolute positive carry the impossibility result permits.

**Artifact (owner's working tool):** the CS-3 v2 spec + live param simulator is
published at `https://claude.ai/code/artifact/6ce411fd-7a60-4bdb-98d4-aa670e57d0ff`
(source `docs/cs3-v2-simulator.html`). First run reproduced the headline: stress
crash moved market yield −290 bps while `a` moved −41 bps (Δa/Δy ≈ 0.17 — falls
with the market, far from 1:1). It also showed the X trade-off is genuine:
R16 manipulation cost 5.9% of AUM at X=30 → 12.3% at X=100, but negative-carry
cells 1.6% → 14.8%. X is not a "set it high" parameter. **Both numbers predate
the T5 correction and must be re-read after the re-run.**

### 🔑 T6 — EXCLUSION-ON-FAILURE closes R17 (owner, 2026-09-06)

Owner: *"if the free-rider's redemption fails, they get slingshot back to the
avoidance rate that doesn't include them in the calculation."* Correct, and it
was in his own v1 ladder proposal (`CARRY-SPINE-RISK-REVIEW.md` §R1 addendum).
**I dropped it when writing v2 and should not have.**

**The rule:** a vault whose redemption FAILS is (a) excluded from the `a`
computation, and (b) its borrowers are charged `a` computed **excluding that
vault**. So a free-rider sets the number but does not receive the number — which
is exactly the property whose absence makes a public price collapsible (T5).

**🔴 The error I made, and the lesson: PASS and FAIL are ASYMMETRIC signals.**
Lane 03 (`docs/redteam/03-redemption-economics.md`) proved that *passing* a
redemption proves almost nothing — par exchange, flash-satisfiable, sometimes
profitable (cost = `max(0, depeg_spread) − redemption_fee`, ≤ 0 at or above peg).
I generalised that to "the redemption test is worthless" and killed the whole
mechanism. **Wrong.** Failing is a high-precision NEGATIVE signal: you do not
accidentally fail if you hold the assets. Cheap to fake a pass; essentially
impossible to fake a fail.

> **Correct reading of L03: discard the PASS branch, keep the FAIL branch.**
> Never gate a benefit on passing. Always gate a penalty on failing.

**R17 is therefore CLOSED for the case that matters**, and narrowed rather than
merely killed:

| Vault type | Depresses `a`? | Redemption fails? | Verdict |
|---|---|---|---|
| **Hollow** (can't serve) | yes | **yes** | **Attack — closed by exclusion.** Sets the number, charged `a_excl_self` |
| **Solvent non-payer** (real assets, chooses not to pay) | yes | no | **Not an attack — this is price discovery.** Low redemption pressure ⇒ nobody must pay to avoid it ⇒ `a` → 0 ⇒ leverage unpriced because it does not yet need pricing. `a` rises when the peg is pressured and vaults bid for queue position. Same countercyclicality the owner flagged from the borrower side. |

**Wiring note:** the machinery already exists — `RedemptionEngine._walk` detects
shortfall and slashes (`RedemptionEngine.sol:273-288`). What is missing is the
exclusion write, not the detection. Interacts with O4 (a failure must move the
vault's standing, `CuratorRegistry.slash` `:670-696` touches `bondOf` and
`lastRampReset` but not the discovery set).

**Still open on this thread:** whether exclusion is permanent, decaying, or
lasts until a subsequent successful serve — and note that "until a successful
serve" re-imports the weak PASS branch as a *release* condition, which may be
acceptable since it releases a penalty rather than granting a benefit. Owner
ruling needed.

### 🔑 T7 — SETTER/TAKER SEPARATION reframes R17 (owner, 2026-09-06)

Owner: *"our 'public price' rate is not public for the curators, its private for
them, private for the setters. The public price is pricing people who can't set
it."*

**This supersedes the T5 framing of the collapse risk.** A curator's decision is
entirely private — payment out of gains vs redemption protection — and `a` never
enters it. Borrowers face the public price and **cannot set it**. The two sets
are disjoint, so the "cheapest participants set a price they themselves benefit
from" pathology does not apply.

**Stronger: free-riding is strictly dominated.** A borrower's charge is
`max(0, a − o_v)` — their OWN vault's rate, not just the aggregate:

```
o_v ↑  →  that vault's borrowers charged LESS  →  borrower capital migrates in
       →  curator AUM ↑ → fee income ↑,  and queue position ↑ → less drain

o_v = 0 →  its own borrowers charged the MOST, least AUM, worst queue position;
           the benefit of a depressed `a` is a DIFFUSE positive externality
           shared by every curator, while every cost is CONCENTRATED on the
           free-rider. No individual can move `a` enough to pay for its own
           queue position.
```

So rate-depression is **under-provided, not farmed** — a collective-action
problem whose individual incentive points away from free-riding.

**🔴 The real residual: SELF-DEALING.** The separation holds only where
curator ≠ borrower. A curator who is also the borrower behind their own vault is
both setter and taker, and the split collapses. Same vector as R11's engineered
illiquidity (curator controls both the fee and the liquidity). **Note the
containment rule PUSHES borrowers into curator vaults, making self-dealing easier
rather than harder** — a cost of containment I had not priced.

**R17 restated:** not "free-riders capture the cheap slice" (which a correct
private-incentive model says will not happen) but **"a self-dealing
curator-borrower is simultaneously setter and taker."** Narrower, checkable, and
the open question is quantitative: what share of AUM must a self-dealer control,
at what `κ` and `X`, before depressing `a` nets positive after its own
queue-position and AUM-drain costs? Simulator re-tasked with exactly that.

### ✅ T8 — R17 IS DEAD. The setter/taker split is ENFORCED, not assumed (owner)

Owner: *"The private/public split doesn't collapse. Curator = deployer or
curation owner, its the same incentives. Borrower = non-deployed borrower."*

**Role definitions (authoritative):** Curator = deployer or curation owner —
**same incentives, one class**. Borrower = the **non-deployed** borrower.

**This kills R17 outright, and my self-dealing residual (T7) with it.** The split
is not an assumption about who happens to be whom — the mechanism enforces it,
because *being deployed is exactly what puts you in the paying class*:

```
deployed      → operates through a vault → IS a curator/deployer
              → charge = max(0, a − o_v) → lowering it requires PAYING o_v
              → bears queue position privately              ← SETTER

not deployed  → in no vault, no o_v      → pays full `a`
              → cannot influence `a`                        ← TAKER
```

A deployed borrower **never receives the taker's price at all**, so there is no
seam to self-deal through. My "curator-borrower is both setter and taker"
imagined capturing the taker's benefit while holding setter's control — but the
taker's "benefit" is paying full freight. Nothing to capture. The two classes are
**exhaustive and disjoint by construction.**

**Dominance argument (why suppressing `a` is never worth it, at any size):** to
zero your charge you need `o_v ≥ a`. *Paying* costs `a × your own AUM` and is
targeted. *Suppressing* `a` requires controlling X% of TOTAL AUM at near-zero
rates — which sets your own `o_v` to zero, so you then need `a ≈ 0` across the
whole cheap slice, while eating redemption drain on all of that AUM. Strictly
dominated. (Simulator asked to verify numerically rather than assume it.)

**Retract T7's containment worry too, and note the direction of the error:** I
claimed containment makes self-dealing easier. Wrong, and backwards —
containment pushes borrowers into the class that **pays**, which is the correct
place for them.

**Standing lesson from T5→T8:** before flagging a mechanism as collapsible, ask
whether the roles are separated *by assumption* or *by construction*. I flagged
R17 three times in three different shapes (free-rider capture → self-dealing →
dead) because I kept reasoning about identities instead of about what the
mechanism forces. The public price is also **escapable by deploying** — which is
the USP, not a leak.

### 🔴 R18 — THE QUEUE SHIELD. Simulator result, 2026-09-06. The real defect.

Simulator (`docs/cs3-v2-simulator.html`, rebuilt under the T5 queue-position
anchor) confirms **R17 is withdrawn outright** — the setter/taker split holds as
ruled, and discovery-weight capture is simply not the mechanism (X sweep is flat:
0.396% → 0.422% across X = 10–100%). The benign dynamic is confirmed too:
~10–12 distinct `o` levels across 16 vaults, none pinned at zero, borrower-flow
elasticity bids `o_v` up.

**What replaces it is a QUEUE problem, not a pricing-capture problem.**

```
walk order = lowest `o` first
   → an o=0 cohort stands at the HEAD and ABSORBS the redemption stream
   → and absorbing is FREE for it: serving is a par exchange (L03-A)
   → once cohort AUM share > per-period volume,
     paying vaults' measured exposure = 0.00%
   → every curator's private motive to pay dies AT ONCE  →  a → 0
```

**Standing first in the queue is not a punishment — it is a SERVICE to everyone
behind you.** A solvent non-payer shields the payers, removing the only reason
anyone pays.

**⚠ This overturns the T6-era conclusion that a solvent non-payer is "price
discovery, not an attack." It IS the attack.** Collapse arrives at a **5%-of-AUM**
non-payer cohort (discovery weight 10% against X = 40%). `a` prices only on a
ridge: it dies below the ridge (shield) and above it (~4× cohort share, where
everyone is redeemed regardless of position, so paying buys nothing).

**🔴 The dominance argument I asserted in T8 FAILS, and the reason is scale.**
Suppression's drain cost **saturates** — an `o=0` position absorbs ~24%/yr of
system AUM *whatever its size* — while its benefit is **linear in queue
position**, so suppression has **increasing returns**. You never need X% of AUM,
only enough to stand in front of the queue. The comparison reduces to

```
        φ  >  a₀ · s / V              (independent of leverage)
```

Break-even friction: **8 bp at cohort share s = 5%, rising to 77 bp at 45%**
(12-seed median 18 → 166 bp) — against lane 03's measured real friction of
**0–22 bp**. **And because φ* scales with `a₀`, there is NO fee level at which
the mechanism is both worth attacking and safe from it.** It cannot be tuned out.

**THE PRESCRIPTION — one missing quantity.** `φ`: **an economic cost per unit
redeemed, borne by the redeemed vault, proportional to its position. Nothing in
the mechanism creates one today.** This closes the loop with lane 03: the ladder
can only price if *being redeemed costs something*, and a par exchange costs
nothing. Designing φ is the next open problem, and it is upstream of every
parameter.

**T6 — NULL RESULT (agent reported this against its own earlier draft).**
Toggling exclusion-on-failure moves `a` by **0.3 bp** (0.412% vs 0.409%) even
while excluding 37% of the book, because **the shield cohort PASSES its
redemptions** — solvent, merely non-paying. T6 remains correct as a rule and
costs nothing, but this simulator is **not evidence for it**, and it does nothing
against the shield.

**X and κ are NOT the binding constraints.** X moves `a` by 2.6 bp across a
tenfold change in depth and cannot rescue a collapsed rate; κ sizes the subsidy,
not its price. **Pick X on R16 manipulation cost alone** — the
R16-vs-negative-carry trade-off flagged earlier was measuring the wrong thing.

**Three load-bearing modelling choices, all flagged in-page — read before
trusting the numbers:** (1) flow-vs-flow objective with annualized drain capped
at AUM, because the NPV-of-permanent-loss framing has no pure equilibrium
(Bertrand–Edgeworth) and produced an artifact crawling at exactly the probe step;
(2) curators integrate the walk over a fat-tailed volume belief, without which
escape is binary and no interior optimum exists; (3) non-payer declarations are
**endogenous outputs, not hard-coded** — they still come out 0, because the
penalty for not paying is proportional to `a` and therefore self-destructs.
Secondary: adversarial cohorts pinned to AUM share (a redemption is a par
exchange, so the refund is turnover, not loss — its economic cost is entirely
φ); 24-period burn-in; constant total AUM; sub-linear capital attachment.

### 🔑 T9 — φ FOUND: transmuter swap fee on redemption of a non-payer (owner, 2026-09-06)

Owner: *"What if we made it so that a redeem when you are paying 0% charges the
transmuter's swap fee?"* **This is the missing φ from R18, and it is better than
anything proposed in-thread.**

```
redeemed vault paying 0%  →  charged the transmuter swap fee on the redeemed amount
     ├─ borne by the REDEEMED vault                     ✓ R18 requirement
     ├─ proportional to amount redeemed                 ✓ R18 requirement
     └─ targets exactly the shield cohort, nobody else  ✓

break-even from the sim:  8 bp (cohort s=5%) … 77 bp (s=45%)
transmuter usage fee:     up to MAX_USAGE_FEE = 5e16 = 5% (`lib/Constants.sol:34`)
                          ⇒ clears break-even by ~10–60×
```

Uses an existing, already-parameterised fee — **no new knob** — and it destroys
the shield economics because absorbing the redemption stream stops being free.
Closes the loop opened by L03-A (a par exchange costs nothing, therefore the
queue cannot price).

**Two conditions it needs to actually work:**
1. **GRADUATE it, do not cliff it.** A trigger of "paying exactly 0%" is defeated
   by paying 1 wei/yr. φ must decline in `o_v` — e.g. `swapFee × (1 − o_v/a)` —
   so partial payment buys partial relief. This also supplies the
   "proportional to position" property the R18 break-even called for.
2. **The fee MUST NOT count toward `o_v`.** Otherwise a vault buys its own rate by
   being redeemed and the shield becomes a payment channel. It is revenue to
   RevDist, never a settled payment for discovery purposes.

### OWNER RULINGS 2026-09-06 (late) — parameters

**T10 — exclusion window is a STATIC 14 DAYS.** Resolves the T6 open question
("permanent, decaying, or until a successful serve?"). A fixed window never
re-imports the weak PASS branch as a release condition. Simpler and strictly
safer.

**T11 — κ SHOULD PROBABLY BE DROPPED.** Owner: *"I'm still unsure what we need k
for?"* Both justifications have dissolved:

| κ was for | Status |
|---|---|
| IOSCO — stop referencing notional dominating the rate | **Redundant** — the discovery split already excludes coverage-claimed principal from discovery weight by construction |
| Anti-Sybil — fixed grant split pro-rata makes rotation pointless | **Dead with R17/T8** — rotation gains nothing anyway |

What remains is a **revenue budget** ("the protocol will not forgo more than
κ × price-maker capital in interest") — a fiscal choice, not a security control.
The simulator concurs independently: κ sizes the subsidy, not its price. Drop it
unless a budget cap is wanted for its own sake. It was my parameter, not a
requirement.

**T12 — X ≈ 9%, on volatility grounds.** Owner: *"the attack scenario is
secondary to general vol and vol is already smoothed for the non-deployed
borrowers."* Consistent with the sim: X moves `a` by only 2.6 bp across a
tenfold depth change, the borrower path is already clamped + smoothed
(`Cdp._refreshAdaptiveRate`, `Cdp.sol:4309-4325`), and R18 shows the real threat
runs through the QUEUE, not through depth. **⚠ Interaction to respect: low X
LOWERS the R18 collapse threshold.** Collapse hit at a 5%-of-AUM cohort carrying
10% discovery weight against X = 40%; at X = 9% a cohort of about that size fills
the entire slice, so `a` → 0 directly rather than gradually. **X = 9% is safe
only conditional on φ (T9) existing.**

### 🔴 OPEN — the containment flow has NOT been designed

Owner asked directly. Honest answer: **no.** Containment is a one-line requirement
(memo C1 / §3.2), not a designed flow. Nothing exists for:
- how a borrower's position maps to CuratorVault shares;
- where the coverage cost-basis ledger lives once it moves up from
  `DeploymentVaultBase.depositPrincipal` to the CV layer;
- how direct-to-DV deposits are refused, or merely excluded from coverage;
- the deploy-conformance assertion + invariant that no coverage-claimed principal
  exists outside the `redemptionExposed` set (memo §6 O7).

This is a real design task and it is a prerequisite for CS-3, since coverage
eligibility depends on it.

### 📌 WHY R18 HITS US AND NOT LIQUITY V2 (asked twice — write it down properly)

Same queue shape, two different consequences. **Either difference alone would be
survivable; together they are R18.**

**Difference 1 — what redemption DOES to the redeemed party.**

| | Liquity V2 | CS-3 v2 |
|---|---|---|
| Mechanically | trove's debt repaid, collateral taken at par | vault hands assets over, receives CDT at par |
| Who bears it | **the borrower loses their LEVERAGED POSITION** — involuntarily closed, the exact thing they were paying to keep | **depositors are made whole**; the curator loses only future fees. Capital left at par ⇒ **turnover, not loss** |
| So the queue bottom is | **painful** ⇒ nobody volunteers to sit there ⇒ the queue self-organises | **comfortable** ⇒ someone always will — and while they do they **shield everyone behind them** |

A 0-rate Liquity trove is volunteering to have its position destroyed. A 0-rate
vault of ours is volunteering to process withdrawals at par, which costs it
~nothing and may be exactly what its depositors want.

**Difference 2 — what the rate IS.** In Liquity the rate is ONLY a private cost,
so it drifting down is harmless — cheap borrowing when the peg is strong is the
mechanism working, and Liquity's rates do fall in calm periods with nothing
breaking. For us `a` is ALSO the public price charged to undeployed borrowers and
the protocol's brake on leverage, so the same benign drift zeroes our revenue and
our leverage brake.

φ (T9) attacks difference 1 directly: it makes the queue bottom painful, which is
the property Liquity gets for free.

### CONTAINMENT — easy or not depends on ONE fork (owner asked: "easy scope no?")

| | Borrower holds CV **shares** | Borrower holds a **segregated position** in the CV |
|---|---|---|
| Cost basis | ERC-4626 shares carry none ⇒ need a new per-depositor principal ledger | `DeploymentVaultBase.depositPrincipal` **moved up one layer, unchanged** |
| Share transfers | does coverage follow the shares? new question | non-fungible ⇒ does not arise |
| `venueCoverageClaimedBy` | per-owner-per-venue stops mapping (a CV allocates across many venues) | maps directly, per-owner-per-CV |
| Scope | **moderate** — real accounting work | **easy — a port, not a design** |

**Recommendation: segregated position.** It sidesteps every hard part at once and
reuses the ledger that already exists. Still to specify either way: the
deploy-conformance assertion + invariant that no coverage-claimed principal
exists outside the `redemptionExposed` set (memo §6 O7), and whether direct-to-DV
deposits are refused outright or merely made coverage-ineligible.

### ✅ T13 — φ RESULT: linear curve, ≥50 bp, closes R18. But φ is NOT free.

Simulator Part 1.5 (curve explorer) + Part 2 (φ engine). Artifact republished.

**Curve choice: LINEAR.** At a 5% cohort, X = 9%:

| shape | resulting `a` |
|---|---|
| **linear** | **1.70%** |
| concave / shoulder | 1.16% |
| convex | 0.60% — weakest graduated shape at EVERY size (discounts fastest near zero) |
| cliff | **0.025% — fails** |

Concave edges ahead only at a 20% cohort (0.79% vs linear 0.65%).
**Graduated-vs-cliff is the whole result; the choice among graduated shapes is
second order.**

**The cliff is confirmed broken numerically** (T9 condition 1): its argmin is the
smallest positive declaration that exists — 0.12 bp on the grid, 1 wei in a
contract — so φ never fires and the shield survives intact.

**φ CLOSES R18.** φ OFF at X = 9% collapses at a 5% cohort (0.395% → 0.012%;
0.000% at 10%+; 12-seed median 0.000%). φ ON (linear, 500 bp): **no cohort from
2.5% to 45% collapses** (1.70 / 1.15 / 0.65 / 0.28%; 12-seed median 1.61% at
s = 5%).

**The mechanism is deterrence, not punishment — and this is the good news:** the
cohort's *endogenous* declaration moves 0.000% → 1.70%. **It stops being a
non-payer rather than being out-priced as one.** φ is mostly never collected
(0–4 bp/yr).

**Fee ladder — the parameter answer:** 0 / 5 / 10 / 25 bp **still collapse**;
**50 bp is the first rung that prices**; 500 bp is the ceiling. So φ needs
**≥ ~50 bp** — an order of magnitude under `MAX_USAGE_FEE` (500 bp,
`lib/Constants.sol:34`), but **2–5× above lane 03's measured 0–22 bp of natural
friction**, i.e. it must be a real added fee, not a repackaging of existing
friction.

**Attacker optima** (defaults a = 41 bp, s = 5%, V = 2%/mo, fee = 500 bp):
φ OFF → 0 bp; cliff → 0.1 bp; **linear / convex / concave / shoulder all → 5.2 bp
(13% of `a`)**. The graduated shapes coincide because **the attacker buys QUEUE
POSITION, not relief** — it climbs only until the redemption stream stops reaching
it. They separate only in the NO-ESCAPE regime (V > ~15.8%/mo), where
linear/concave/shoulder force 100% of `a` and convex stops at 89% (74% at p = 4).

#### ⚠ Two things the agent explicitly did not oversell — read before ruling

1. **φ IS NOT NEUTRAL.** With **no attacker at all**, φ lifts `a` from 0.395% to
   **1.223%** — roughly 3×. That is a **real cost to every borrower**, paid
   permanently, to insure against a cohort that may never appear. φ is a
   deterrent, not a revenue line (collects 0–4 bp/yr). **This is the trade-off to
   rule on, and it is not obviously worth it at low attack probability.**
2. **φ fails in two corners:** a volatile market with a 20% cohort (`a` = 0.046%
   — better than dead, but not pricing), and above the ridge at 16%/mo volume
   where φ ON (0.50%) sits *marginally below* φ OFF (0.60%).

**Modelling choices (flagged in-page):** Part 1.5 is partial equilibrium — one
vault moving against a book frozen uniform on [0, a] — and integrates the same
fat-tailed volume belief as the main sim; without that belief, queue escape is a
step function and **every shape lands identically**, which is why the belief
integration is load-bearing. In Part 2, φ is priced off the last printed `a`,
enters each private objective as `−φ(d)·drain`, is deducted from AUM, does **not**
return through the reallocation pool, and is **never** credited to `o_v`,
discovery weight or `a` (T9 condition 2 — honoured). A reference toggle was added
because **φ is denominated in the rate it defends**: floored at genesis it is
stronger at small fees and weaker at large ones.

### 💰 T17 — φ ROUTES TO THE TRANSMUTER, not RevDist (owner, 2026-09-06)

Owner: *"Deployment venues are taking no fee from the transmuter but this
redemption fee should go straight to the transmuter whether or not it has to pass
through it."*

**⚠ CORRECTION — this supersedes T9 condition 2's "revenue to RevDist" wording
and every earlier statement in this file that φ goes to RevDist.** φ is paid to
the **Transmuter**, unconditionally, regardless of whether the redemption path
actually routes through it.

**Rationale (owner's, and it closes a real gap):** deployment vaults consume
Transmuter liquidity via `drawForVault` (`Transmuter.sol:1950-1961`) and pay the
Transmuter **nothing** for it — `drawnOf` (`:526,:1959`) never decrements and no
path compels retirement (HP-23, `:1948-1949`; this is R14's surface). φ restores
the missing payment leg to the party actually supplying the liquidity.

**Unchanged by this:** φ is still **never credited to `o_v`, discovery weight, or
`a`** (T9 condition 2's substance). It is a payment to the Transmuter, not a
settled payment for rate discovery — otherwise the shield becomes a payment
channel.

**Note the interaction with R14:** routing φ to the Transmuter partially
compensates the unbounded-draw exposure but does **not** bound it. R14 still needs
its own ruling before renounce.

### ✅ T16 — φ IS RULED: REDEMPTION FEE ONLY. Thread closed, do not reopen.

Owner: *"So 'fee on redemptions below avoidance' should be fine then, why are we
complicating this further? That charges the shielder. But it increases the cost
of a portion of the bottom 9%. I think that's worth it."*

**RULED — final:** φ = fee on every redemption below the current avoidance rate,
linear graduation `swapFee × (1 − o_v/a)`, ≥ 50 bp. **No open fee. No close fee.**
T14 below is superseded — the open-fee exploration was scope creep on a problem
already solved by T13, and is **rejected, not deferred**.

**Owner's cost analysis, accepted and correct:** the fee charges the shielder; the
spillover falls on part of the bottom X% (honest low-payers inside the discovery
slice). That is the entire deadweight, it is bounded to that slice, and it is the
price of the queue bottom being **painful instead of comfortable** — the property
Liquity V2 gets for free.

**Reframe worth keeping on T13's "3× cost" headline:** φ moves `a` from 0.395% to
**1.223%**, which is ≈ the **1% `GENESIS_AVOIDANCE_RATE_WAD`
(`CuratorRegistry.sol:136`) the owner already configured as the intended level.**
So φ is not distorting the rate away from intent — it holds it near where it was
designed to sit. **The 0.395% no-φ figure is the anomaly**: a rate that low barely
functions as a leverage brake or a revenue line. φ is not insurance bought at 3×;
it is what makes the rate land where it was specified.

**Still recorded, not re-litigated (T13):** φ's two failure corners — a volatile
market with a 20% cohort (`a` = 0.046%, better than dead but not pricing), and
above the ridge at 16%/mo volume where φ ON (0.50%) sits marginally below φ OFF
(0.60%).

### ~~T14~~ — SUPERSEDED BY T16. Retained only so the open-fee is not re-proposed.

**"Fee every redemption below the current avoidance rate" is already the ruled
design** — the linear curve `φ = swapFee × (1 − o_v/a)` is zero at `o_v = a` and
rises continuously below it. Ruled and simulated (T13): linear, ≥ 50 bp.

**Opens vs closes are ASYMMETRIC:**

```
OPEN fee   → taxes AUM ACCUMULATION at low `o`.
             The shield's power IS its AUM share, so this attacks the
             mechanism at its SOURCE.                                  ✓
CLOSE fee  → taxes AUM DISSOLUTION at low `o`. Penalises a bad vault for
             SHRINKING and adds exit friction to depositor capital
             (HP-39 shape) ⇒ makes the shield STICKIER.                ✗ reject
```

**The open fee may be the CHEAPER φ that T13 said to look for.** T13's headline
problem is that redemption-φ costs ~3× baseline `a` even with **no** attacker,
because it is a permanent expected cost priced into every vault's rate forever.
An open fee is paid **only during accumulation** — a steady-state honest vault
pays nothing, while a cohort growing into shield size pays continuously. Same
target, far better cost profile. **Simulate before ruling.**

Three things to check first:
1. Borne by the **vault** ⇒ griefing vector: deposit into a rival's low-paying
   vault to tax it.
2. Borne by the **depositor** ⇒ user-facing entry friction.
3. Either way it penalises honest **new** vaults, which start with no payment
   history and therefore low `o` (same class as "a new venue starts unproven").

### T15 — CuratorVault DOES mint shares; containment scoping RULED

**Verified:** `CuratorVault` is ERC-4626 — `_deposit` pulls assets and mints via
`super` (`contracts/vaults/CuratorVault.sol:388-400`); no `maxDeposit`/`maxMint`
override, so OZ defaults apply.

**Owner scoping ruling** — shares are needed only for lending curation:

| Surface | Needs shares? | Decision |
|---|---|---|
| **Lending curation** (pooled lender capital) | yes — fungible claims on a pool | keep ERC-4626 as-is |
| **Borrower deployment** (containment) | **no** | **SEGREGATED POSITION** — `DeploymentVaultBase.depositPrincipal` moved up one layer, unchanged |
| **DV curation as a vault** | yes, eventually | **DEFERRED** — later feature, not a CS-3 dependency |

**This settles the containment fork in favour of the easy branch.** It removes the
per-depositor cost-basis ledger work and the share-transfer question entirely, and
`venueCoverageClaimedBy` maps directly per-owner-per-CV. Containment is now a
port, not a design.

Still to specify: the deploy-conformance assertion + invariant that no
coverage-claimed principal exists outside the `redemptionExposed` set (memo §6
O7), and whether direct-to-DV deposits are refused outright or merely made
coverage-ineligible.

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
- **R4 + R11 LANDED and GREEN** on `fix/carry-spine-recall-principal`
  (`ff351602` R4 auto-poke, `ce5d3413` R11 owed ledger; branch now carries
  R3 `dc403c02`, R12 `bde0cc95` too). Gates: `forge test` **3824 passed / 0
  failed / 3 skipped** (baseline 3698; +7 new tests +119 inherited `CdpTest`
  cases via the new `CarrySpineWithdrawPokeTest is CdpTest` fixture), selector
  conformance PASS with **no waiver added** (still 3 baseline), both deploy sims
  exit 0, bare `forge build` clean. Pre-fix RED pasted in both commit bodies
  (R4: `821917808219178082` = exactly 2× one window — the extra window charged;
  R11: 2.0 CDT delivered against 98,999 intended = 99.998% of the leg forgiven).
  Verbose specs synced (§10.1/§10.2/§10.7) + `SPEC_MAP` row
  `DV.port.withdraw_accrual_poke`.
  - **Reentrancy finding worth keeping:** the naive R4 placement was a live
    footgun. `coverageOf` returns 0 while the vault's guard is entered
    (`DeploymentVaultBase.sol:454`), so a poke fired *inside* `nonReentrant`
    would have stamped `coveredAtLastAccrual = 0` — **strictly worse than doing
    nothing**. The poke modifier is therefore declared AHEAD of `nonReentrant`.
    Safe because the callee is the factory-wired `cdpContract` (never
    user-supplied), `Cdp.accrue` is itself `nonReentrant`, and everything
    reachable is `view` (STATICCALL) except `Debt.recordAccruedInterest`
    (`onlyCdp`, no further external calls).
  - `Cdp.accrue(address, uint256[])` takes **position IDs, not venues** — the
    stamp yields the id directly (0 = unstamped ⇒ skipped).
  - The extcodesize try/catch trap is live here: a value-returning call to a
    code-less address reverts in the CALLER, where `try/catch` cannot reach it.
    `cdpAddr.code.length == 0` guard added.
  - Gas cap `ACCRUE_POKE_GAS = 800_000` kept deliberately: an uncapped `accrue`
    that OOG'd would burn 63/64 of remaining gas and strand the withdrawal even
    though `catch` ran — the opposite of "never blocks".
  - **One design call flagged for owner review:** on a zero-gain (arrears-only)
    settle, R11 reduces the snapshot by what actually left
    (`_zeroFloorSub(lastSettledAssets, actual)`) rather than re-basing to
    `totalAssets()`. Re-basing would drop the baseline below an unrecovered venue
    loss and silently forgive it. Curator cap stays `gain − windowPay`, not
    `gain − protocolPay`: arrears outrank the curator in payment ORDER but must
    not shrink its cap.
  - N2 confirmed not applicable (`owedProtocol` has no setter; accounting ledger,
    not a loss-bearing admin param). `CuratorVault.sol` has no SPEC_MAP row at
    all, so no `Last synced commit` bump applied.
- **MERGE TRAIN COMPLETE — the carry spine is on master.** Nothing pushed.
  - `ffc2cf5d` — `Merge fix/carry-spine-recall-principal: R3/R4/R11/R12
    carry-spine hardenings` (clean, **0 conflicts** — the fix branch was cut from
    spine tip `f44de61d` and the spine had not moved).
  - `a7c8d72f` — `Merge feat/carry-usp-free-deployed-debt: the carry USP made
    present-tense true …` into master. Master was an ancestor of the spine, so
    the merged tree is byte-identical to the gated spine tree
    (`git diff master spine` = 0).
  - Gates on the merged spine: bare `forge build` exit 0; **3824 passed / 0
    failed / 3 skipped** (identical to the fix-branch tip ⇒ no cross-interaction
    regression); selector conformance **PASS**, waiver register unchanged at 3
    (the branch added `ICdpAccruePoke → Cdp` as a *classification*, not a
    waiver); `scripts/coverage.sh` **89.36 line / 69.87 branch**, up +0.02pp /
    +0.14pp on the 89.34/69.73 baseline — still red against the 95/90 gate,
    pre-existing; both deploy sims exit 0.

### 🔴 NEW LAUNCH BLOCKER — `LtvDisco` initcode now breaches EIP-3860

Measured on the merged tree: **`LtvDisco` initcode margin is −213 B.** The
change-control skill §3 records **+90 B** as of 2026-07-11, so the table is stale
and the drift accumulated across earlier merges — **not** this one.

Why this is worse than the known runtime red: EIP-170 (24,576 B runtime) is the
*accepted* baseline the whole repo runs against, and dev paths route around it at
execution time (`anvil --code-size-limit`, `forge script
--disable-code-size-limit`). **EIP-3860 caps INITCODE at 49,152 B, and a breach
means the contract cannot be deployed on mainnet at all.** The green deploy sims
do **not** disprove this — they run with the size limit disabled.

Runtime sizes on the merged tree for the known trio: Cdp 47,698 / LtvDisco
48,447 / Transmuter 45,331 B. Hand to **membrane-launch-campaign**; re-measure
and refresh its byte table, which is the source of truth and is now wrong.

### ⚠ Master's tree changed: 780 `out/` artifacts untracked

The spine untracks 780 `out/` build artifacts from master, inherited from
`f44de61d` (781 deletions, zero re-adds). **`out/` is not in `.gitignore` on
either branch**, so it now shows as untracked noise after any build. Functionally
harmless; named explicitly in the merge message rather than landed silently.
Needs an ignore-or-restore decision — deliberately not improvised.

- **R15 not fixed** (correctly): pre-existing on master, not introduced by the
  spine, so it did not block the merge. It IS on CS-3 v2's critical path.

---

### 🟢 GLOBAL SENIOR TRANCHE landed on `feat/global-senior-tranche` → master via PR #6 (2026-09-27/28) — retro (N11)

Ruling: untranched deposit ⇒ global senior position that auto-grows as assets
are added. Memo `docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md` (§11 = review ledger).
Also: paired-decimals O2 in the Transmuter; pre-existing refill over-claim fixed.
Full suite 4,678 pass / 0 fail (CuratorAprRate.t.sol excluded — it does not
compile at base, pre-existing). Transmuter +1,369 B runtime, baseline bumped.

**I was wrong about the allocation rule.** First draft: equal weight `G/N` over
graduated assets, sold in the memo as "cannot be steered". An adversarial
reviewer showed `N` is permissionless (autonomous onboarding) — junk listings
dilute GS's revenue share on real assets and park GS exposure on junk.
Replaced by decaying RevDist-only senior-revenue weights. Trigger that should
have caught it: *any weight whose denominator is a COUNT of permissionless
objects is attacker-controlled.*

**I was wrong that reusing the senior machinery was "free".** The reuse
inherited a CRITICAL pre-existing bug: `claimRefill` snapshots lazily from the
current balance, and nothing pinned the snapshot on a share INCREASE — only on
decreases. The q-racing sink tops up every crank, so GS would have drained
refill escrow by accident. Fixed + regressions + escrow-ledger invariant;
negative control (fix reverted) goes red on all three. New rule N14.

Rejected: debt weights (`totalBorrowedAgainst` is decremented before the
cascade reaches the senior step); full-notional "reinsurance" (N× leverage);
a separate GS ledger (duplicates the epoch machinery — the sentinel key reuses it).

Filed, NOT fixed (need rulings): O-GS-1 GS repay/transfer; O-GS-3 (RULED 2026-09-28: exclusion confirmed) coverage
start at window END (confirm); O-GS-4 post-graduation ramp; O-GS-5
`distributeSwapFees` partial lists re-split the omitted tranche's share
(pre-existing, amplified — GS likely the largest tranche); O-GS-6 64-epoch
cursor stranding (pre-existing). Vault-family decimals (O4) still OPEN.
q-racing sink rewrite LANDED on `claude/nice-fermat-qh18kf` (`d68d0832`, owner
approved 2026-09-28); constructor is now `(transmuter, usdc, treasury)`.
2026-09-28 rulings: O-GS-3 confirmed. Peg rotation = new Transmuter
per peg asset with its own immutable `pairedAsset`/`pairedScale`, and the
post-debt-minting infra (vaults, the q-racing sink) is re-deployed against
it — the sink is one-per-peg by design. O-GS-1/4/5/6 → one follow-up task;
all decimals work (vault families, paired > 18-dec, non-1:1 peg) → a separate task.
