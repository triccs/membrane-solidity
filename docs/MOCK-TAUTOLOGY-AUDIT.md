# Mock-tautology audit — selector conformance, effect assertions, mock inventory

**Date:** 2026-07-30 · **Branch:** `claude/trusting-saha-8a1710` · **Artifacts:** `forge build` clean, 283 artifacts

## Why

Three shipped defects shared one root cause: the suite verifies that code does what it
does, not what it is *for*. All three passed 95% line / 90% branch coverage, 15 invariant
handler suites, Certora, Lean, Quint, and differential trace replay.

Coverage structurally cannot catch either shape:

- **Shape A — phantom selector.** `IFoo(addr).bar()` is type-checked against the
  *interface*, never against what `addr` implements. The call compiles, and at runtime
  either reverts hard or is swallowed by a `try/catch`. Tests pass because every test
  supplies its own mock implementing the phantom interface. The lines *do* execute —
  against a fiction.
- **Shape B — missing effect.** The code that should move value was never written, so
  there is no uncovered line to point at.

`contracts/RevenueDistributor.sol:824-832` already names this pattern verbatim —
"masked in tests by a mock that didn't pull — the mock-tautology blindspot" — and then
Shape A recurred in the same file.

## Headline

| | |
|---|---|
| Selector mismatches found | **9** (2 were the known seed; **7 new**) |
| Of those, live in the deploy graph today | **5** |
| Non-selector confirmed defects | **5** |
| Selector checks now enforced in CI | **294** |
| Interfaces classified | 89 in-repo / 14 external / 1 unimplemented |

The most severe finding is **not** a selector bug: `Transmuter.distributeSwapFees` lets
any caller annihilate the accrued swap-fee pot (**SEV-1**, below).

---

## Part A — Selector conformance

Method: for every interface declared under `contracts/`, diff its compiled ABI selectors
against the compiled ABI of the concrete contract wired to it in
`script/DeployFullSystem.s.sol`. All findings below are **CONFIRMED against compiled
ABI**, not inferred from source reading. Reproduce with
`python3 scripts/check-selector-conformance.py --advisory`.

### CONFIRMED — live in the deploy graph

| ID | Interface · selector | Target | Reality | Call site | Failure mode |
|---|---|---|---|---|---|
| **SC-1** | `ITransmuterJuniorCredit.creditJuniorRevenue(bytes32,uint256)` `0x74c734fd` | `Transmuter` | no such function; real entrypoint is `addRevenue(bytes32,bool,uint256)` (`Transmuter.sol:2212`) | `RevenueDistributor.sol:1089` | **silent** — `try/catch` parks funds in `heldTransmuterJuniorFor` |
| **SC-1** | `ITransmuterSeniorCredit.creditSeniorRevenue(bytes32,uint256)` `0x6bccfd96` | `Transmuter` | same | `RevenueDistributor.sol:1098` | **silent** |
| **SC-2** | `IStakingClaimer.claimRewards(address)` `0xef5cfb8c` | `Staking` | implements `claimRewards(address,address)` `0xf1e42ccd` — arity drift | `Vesting.sol:578`, `:593` | **hard revert** — no `try/catch` |
| **SC-3** | `IGovernanceForwarder.submitProposalOnBehalf(address,string,string)` `0x5fe031ea` | `Governance` | no on-behalf entrypoints at all; has `submitProposal(SubmitInput)` (`Governance.sol:251`) | `Vesting.sol:613` | **hard revert** |
| **SC-3** | `IGovernanceForwarder.castVoteOnBehalf(address,uint256)` `0x2a30271b` | `Governance` | has `castVote(uint256,VoteOption,uint256)` (`Governance.sol:319`) | `Vesting.sol:628` | **hard revert** |
| **SC-4** | `IPointsSystem.givePointsForManagerFee(address,uint256)` | `PointsSystem` | implements `awardManagerFee(address,uint256)` (`PointsSystem.sol:374`) — **pure name drift, identical arity** | `LtvDisco.sol:1336` | **silent** |
| **SC-4** | `IPointsSystem.givePointsForAffiliateFee(address,uint256)` | `PointsSystem` | implements `awardAffiliateFee(address,uint256)` (`PointsSystem.sol:360`) | `LtvDisco.sol:1367` | **silent** |
| **SC-5** | `ILiquidationEngineLastLiq.getLastLiquidationTimestampForAsset(bytes32)` | `LiquidationEngine` | **no per-asset timestamp exists anywhere**; `lastLiquidationResult()` (`:783`) carries none | `LtvDisco.sol:963` | **silent, FAIL-OPEN** |

**SC-2 / SC-3 are the worst blast radius.** Four `Vesting` entrypoints —
`claimFeesForContract`, `claimFeesForRecipient`, `submitProposal`, `castVote` — revert
unconditionally once wired. `script/DeployFullSystem.s.sol:560` wires the real `Staking`
and `Governance`. The interface NatSpec (`Vesting.sol:12-18`) still says *"Wired in Phase D
when `Staking.sol` lands"* — `Staking.sol` landed, and the stale interface was never
reconciled.

**SC-4 is provably intended wiring.** `DeployFullSystem.s.sol:590-591` grants `LtvDisco`
both `affiliateSource` and `managerSource` on `PointsSystem`, and `PointsSystem`'s auth
checks (`:361`, `:375`) require exactly that. The deploy authorizes a call that can never
land. Manager and affiliate points are silently never awarded; `PointsCreditFailed` fires
every time.

**SC-5 is a disabled safety control**, not just a dropped effect. The comment at
`LtvDisco.sol:957-961` explains it implements the LTVP-M-02 liquidation cooldown lockout,
preventing a Disco depositor from completing an unstake before the bad-debt cascade
reaches them. The `catch` at `:970` treats failure as *no recent liquidation* — fail-open —
so the lockout **never engages**. It cannot be trivially repointed: `LiquidationEngine`
does not record a per-asset liquidation timestamp at all.

### CONFIRMED — dormant, but armed

| ID | Interface · selector | Target | Why dormant | Risk |
|---|---|---|---|---|
| **SC-6** | `IDebtAuctionStarter.startMBRNSale(bytes32,uint256)` | `Auction` | `Auction` has `startMBRNSale(uint256,bytes32,uint256)` (`:602`). Both deploy scripts wire `debtAuction = address(0)` (`DeployFullSystem.s.sol:548`), so `_step8_badDebtCheck` early-returns at `LiquidationEngine.sol:1783` | wiring the real `Auction` reverts the **entire liquidation** — no `try/catch` at `:1789` |
| **SC-7** | `IRevenueDistributor.notifyStakingFee(address,uint256)` | `RevenueDistributor` | declared `Staking.sol:18`, no call site | declaration-only trap |
| **SC-7** | `IStakingVotingPower.votingPowerOf(address)` | `Staking` | declared `Governance.sol:16`, no call site | declaration-only trap |
| **SC-8** | `IEmissionsVoting.hasAnyVotes(address)` | *nothing* | **no implementer anywhere in the repo.** `DeployFullSystem.s.sol:569` wires `address(0)`, so the guard at `LtvDisco.sol:886` keeps `:888` dormant | wiring any real address breaks it permanently and silently |

### Inverse risk — loose `address` setters

54 sites assign a bare `address` parameter into an interface-typed state slot
(`x = IFoo(addressParam)`), bypassing compile-time checking entirely. Full list via
`--advisory`. This is the prevailing style here and is not itself a defect, but it is
*why* Part A had to be mechanized: every one of the nine findings above sits behind one of
these. Representative: `Vesting.sol:652,660`, `LiquidationEngine.sol:536-556`,
`Cdp.sol:885-891`.

### Advisory — divergent duplicate declarations

Three interface names are declared twice with different selector sets. All are benign
supersets today (both declarations conform), but they are a drift hazard: editing one
copy leaves the other stale.

| Interface | Declarations |
|---|---|
| `ITransmuterRefill` | `RevenueDistributor.sol:41` (3 sel) vs `interfaces/IPhaseD.sol:101` (1 sel) |
| `ILtvDiscoMbrnSink` | `Auction.sol:30` (2 sel) vs `IPhaseD.sol:44` (1 sel) |
| `ITransmuterAcquisitionView` | `Acquisition.sol:16` (2 sel) vs `IPhaseD.sol:147` (1 sel) |

---

## Part B — Effect-assertion sweep

Ranked by severity. Seeds #1–#3 from the brief are excluded (fixes in flight).

### SEV-1 — CONFIRMED **and worse than first reported**: permissionless *theft* of the swap-fee pot — FIXED

`contracts/Transmuter.sol:2159-2200` · `distributeSwapFees(bytes32[],bool[])`

**Escalation.** The original write-up below described annihilation (griefing). The remediation
pass found a strictly worse variant in the same function: the remainder rule at `:2183` is
`if (i == assets.length - 1) share = undist - distributed`. **With a one-element array that
condition is true at `i == 0`**, so a caller naming a single tranche receives the *entire* pot
regardless of its stake. That is value **extraction**, not just destruction — an attacker with a
dust position calls `distributeSwapFees([theirAsset],[theirJunior])` and exits against the
credited stake.

Empirically demonstrated against the pre-fix contract (ALICE 1/3 stake, BOB 2/3, 30e18 pot,
called by unrelated third party CAROL naming only ALICE's tranche):

```
[FAIL: partial caller may take only its pro-rata 10, not the whole 30:
       130000000000000000000 != 110000000000000000000]
[FAIL: pot must survive a zero-stake list: 0 != 30000000000000000000]
[FAIL: SwapFeesDistributed ... distributed: got=3e19 (expected 1e19),
       remaining: got=0 (expected 2e19)]
```

ALICE's stake went 100e18 → 130e18: she received the whole pot, 20e18 of it taken from BOB's
tranche. 7 of 12 tests fail pre-fix, all 12 pass post-fix; `fullCoverageDistributesEverything`
passes in **both**, confirming the legitimate path is unchanged.

**Fix** (three parts, all required): reject the degenerate empty shape; measure how much of
`totalTrancheStaked` the supplied list actually covers so the remainder-to-last rule applies
only on full coverage; retire only what was actually distributed. Duplicate tuples are also
rejected — a repeated tranche would be paid twice, since the second read sees the
already-credited stake.

Original analysis follows.


`undistributedFees = 0` at `:2199` is **unconditional and outside the loop**. The only
length check is `assets.length != juniors.length` (`:2163`), which two *empty* arrays
satisfy. Both early returns are then skipped (`undist != 0` at `:2165`, `totalStaked != 0`
at `:2170`), the loop body never runs, `distributed` stays 0 — and the pot is zeroed. The
CDT remains in the contract but is no longer claimable by any tranche. The function is
`external nonReentrant` with **no access control**. It then emits
`SwapFeesDistributed(0, 0)`, whose second field means *remaining*, asserting a complete
distribution that never happened.

A second path: passing a single tranche whose `ts.total_staked == 0` hits `continue`
(`:2178`), reaching the same unconditional wipe.

*Missing assertion:* `test/Transmuter.t.sol:1998-2026` is the only test. Its own comment
at `:2019` concedes it only "confirm[s] `distributeSwapFees` no-ops on empty pot", and its
sole assertion `assertEq(tr.undistributedFees(), 0)` (`:2025`) is satisfied trivially by
the early return at `:2166`. Should assert (a) the sum of `ts.total_staked` deltas equals
`undist`, and (b) a call with empty arrays reverts.

### SEV-2 — CONFIRMED: `compoundRewards()` cannot move value in any production variant

`contracts/vaults/DeploymentVaultBase.sol:899-928`

Two independent causes:

1. `_claimRewards()` (`:211-215`) is `virtual` with an **empty body**. Grep across
   `contracts/` returns exactly two references — the declaration and the single call site
   at `:900`. **No subclass overrides it**; the four `DeploymentVault*` subclasses override
   only `_venueDeposit`/`_venueWithdraw`/`_venueLiquid`/`_venueTotal`/`_venueSpender`/
   `_venueDepositCapacity`. So `tokens.length == 0` always, the loop at `:902-924` never
   runs, `_deployExcess()` at `:925` is skipped, and `:926` emits
   `RewardsCompounded(msg.sender, 0)`.
2. Even a correct hook would not deliver: `:913` only `forceApprove`s the router, but
   `UniswapV3SellWallRouter.sellToCdt` has no `transferFrom` — it swaps
   `IERC20(tokenIn).balanceOf(address(this))` (`:171`) and its NatSpec (`:155`) states the
   caller must transfer first. Push-vs-pull mismatch.

Aave V3 incentive rewards are permanently unclaimable; there is no sweep or rescue in the
hierarchy. This contradicts `contracts/interfaces/IDeploymentVault.sol:55-58`.

*Missing assertion:* `test/DeploymentVault/Intents.t.sol:286-290`
(`test_compoundRewards_assetRewardsCreditIdle`) calls the function and asserts **nothing at
all** — no balance, no `idleLedger`, no emit.

### SEV-2 — CONFIRMED but PARKED (Acquisition is unused this iteration)

**Owner decision, 2026-07-30: do not fix.** The Acquisition contract is not part of
the current iteration, so both findings below are recorded and left alone. They are
real and verified — if Acquisition is ever revived, start here, because the contract
cannot pay anyone out in its present state. Do not delete these entries; they are the
handover note. Neither is reachable from a live path today, so neither carries a
`waivers` entry (the selector register tracks ABI mismatches, not dead value paths).

### SEV-2 (parked) — `Acquisition.claim()` always mints zero and destroys the record

`contracts/Acquisition.sol:549-570`

`claimAmount = d.mbrn_claim_amount_set ? d.mbrn_claim_amount : 0` (`:556`), then
`delete _userDeposits[key]` (`:559-560`), then mints only `if (claimAmount > 0)` (`:563`).
`mbrn_claim_amount` has **no non-zero writer anywhere** — the only writes are the two
zeroing assignments at `:603-604`. The comment at `:653` says the value is materialized by
`_finalizeMbrnClaim`; that identifier appears **only in that comment**, nowhere in
`contracts/`, `test/`, or `script/`. The mint at `:564` is unreachable; the entitlement is
deleted regardless.

*Missing assertion:* `test/Acquisition.t.sol:607-616` asserts only
`assertFalse(aq.depositExists(...))`. Worse, `:624-636` **locks the bug in** with
`assertEq(mbrn.balanceOf(ALICE), preBal)` at `:634`.

### SEV-3 (parked, same reason) — `sendAcquisitionRewardsToDisco` never contacts Disco

`contracts/Acquisition.sol:576-620`

Name and event `RewardsSentToDisco` (`:617`) imply delivery to `LtvDisco`. The body sets
`disco_*` fields (`:605-610`) and mints to **`address(this)`** (`:614`). There is no call
to `ILtvDiscoForAcquisition.depositOnBehalf` — that interface is used only by
`submitDeposit` (`:425`). `Acquisition.sol` has no transfer or approve primitive at all, so
anything minted at `:614` is permanently stranded.

*Missing assertion:* `test/Acquisition.t.sol:685`, `:726` assert
`mbrn.balanceOf(address(aq)) == 0` — i.e. they assert nothing was minted — and never assert
the Disco mock received a deposit.

### SEV-3 — CONFIRMED: `Transmuter` affiliate fee is booked but never paid

`contracts/Transmuter.sol:1402-1414` (`enterVault` STEP 8)

Computes `affFee`, does `affiliatePaidCumulative[effRec][aff] += affFee` (`:1407`), emits
`AffiliatePaid(aff, affFee)` (`:1413`). The PORT NOTE at `:1408-1411` claims routing happens
"via a separate revenue-distributor flow" — **that flow does not exist**.
`affiliatePaidCumulative` has exactly two references repo-wide: its declaration (`:565`)
and the single write; **zero readers**. `RevenueDistributor.sol` contains no occurrence of
"affiliate" in any casing. Contrast `LtvDisco.sol:1354-1362`, which reads `_affiliates[user]`
and actually pays.

*Missing assertion:* `test/Transmuter.t.sol:2187` asserts
`assertEq(tr.affiliatePaidCumulative(ALICE, BOB), 1e18)` — the counter only, never
`cdt.balanceOf(BOB)`. And `test/Transmuter.t.sol:1009-1024`, named
`test_enterVault_emitsAffiliatePaidWhenSet`, contains **no `vm.expectEmit` at all**.

### SEV-3 — CONFIRMED: `LqProfileRegistry` solvency invariant is vacuous

`contracts/LqProfileRegistry.sol:307, :378, :411, :424`

Four `external` functions with **no access control** credit CDT-denominated ledgers from a
caller-supplied `amount`: `registerProfile`, `deposit`, `seedNative`, `fundPot`. Verified:
the file imports no `IERC20` and no `Tokenfactory` — it has **no token reference of any
kind**, so movement is definitionally impossible.

Blast radius is bounded, and worth stating precisely: none of the four has a production
caller. `LiqQueue` uses a disjoint leg API, and `_legDepth` (`:1394`) reads the leg book,
not `profiles[]`/`native[]`. This is a dead Quint-port ledger, not a live drain.

The real problem is the invariant: `test/LqProfile/LqProfileRegistryInvariants.t.sol:166`
asserts `assertLe(reg.cdtFilled(), reg.physIn() + reg.potFunded())` and `:171` asserts
`assertLe(reg.physConsumed(), reg.physIn())`. Both right-hand sides are permissionlessly
inflatable with no token ever arriving, so the solvency invariant is ledger-vs-ledger.
All four `test/LqProfile/*.t.sol` files contain **zero** `balanceOf` occurrences.

### SEV-4 — STRONG SUSPICION

| Location | Issue |
|---|---|
| `RevenueDistributor.sol:863-864` | `distributedTotal` unconditionally sums `juniorPortion + seniorOut + discoPortion` — the comment at `:861` calls these "physically-routed" — even when the credit failed and the value is still held. Independent of SC-1: wrong for any unwired sink. `test/RevenueDistributor.t.sol:923` calls `distribute()` and **discards the return value**. |
| `LiqQueue.sol:1595-1601`, `:1281-1289` | Ledgers zeroed into `total`, then payout guarded by `if (address(token) != address(0))`; the `LiquidationsClaimed`/`BidRetracted` events fire with non-zero `total` regardless. Reachable because `addQueue` (`:1043-1053`) has no zero-address guard, and none of the 82 `addQueue(` call sites in `test/` passes `address(0)`. |
| `Cdp.sol:1344-1349`, `:3587-3588` | Same shape, and the asymmetry proves it is an oversight: the custodied-USDC branch **reverts** on missing custody (`:1341`) while the ERC20 branch silently skips and emits `Withdraw` anyway. `pullFee` skips in *both* branches — and `LiqQueue.sol:1332-1337` explicitly assumes `pullFee` cannot silently no-op. |
| `LtvDisco.sol:2183-2188` | `pruneExpiredUnstakes` deletes the request row without releasing `pendingUnstakeVt`, which `_voterStake` subtracts (`:2540`) — permanently suppresses that user's voting weight. State leak, not value loss. |
| `Cdp.sol:2564-2591` | `setAffiliate` records a `fee` no code path ever reads. Honestly named, so lower priority than the `Transmuter` case above. |

### SEV-3 — CONFIRMED: two config fields wired at deploy, read by nobody

Found while scoping the SC-2/SC-3 fix. Same Shape B as the Staking seed — the mechanism was
declared and wired, but the code that populates it was never written.

| Field | Declared | Wired at deploy | Reality |
|---|---|---|---|
| `Staking.Totals.vestingContract` | `Staking.sol:90` | `DeployFullSystem.s.sol:347` sets `config.vestingContract` | **read at `Staking.sol:387`, written nowhere.** The vesting-contract term in `_weightedTotal` is permanently 0, so vesting allocations never earn the pro-rata staking fee share the Rust spec gives them (see the WHY comment at `Staking.sol:381-382`). |
| `Governance.Config.vesting_voting_power_multiplier` | `Governance.sol:98` | `DeployFullSystem.s.sol:353` | never read. `Governance` has no reference to `Vesting` at all — no import, no interface, no call. |

The first is the more interesting one: it means SC-2 was never the binding constraint on
Vesting's fee forwarders. Even with a correct selector *and* a working `Staking.claimRewards`,
`claimFeesForContract` would have claimed zero.

### Vesting dead-surface analysis (scoping input for SC-2/SC-3)

`addRecipient`, `addAllocation`, and `addVestedTransmutation` have **no caller anywhere**
outside `Vesting.sol` — not in `script/`, not in `contracts/`. So `isRecipient[]` is empty in
production, and each broken forwarder is dead for two-to-four independent reasons:

| Forwarder | Blocked by, in the order actually hit |
|---|---|
| `claimFeesForContract` (`:578`) | SC-2 phantom selector → `stakingTotals.vestingContract` always 0 → `Staking.claimRewards` moves nothing (seed #2) |
| `claimFeesForRecipient` (`:593`) | `isRecipient` empty → SC-2 → always 0 → seed #2 |
| `submitProposal` (`:609`) | `isRecipient` empty → SC-3 |
| `castVote` (`:625`) | `isRecipient` empty → SC-3 |

Also worth noting: the 1% founder revenue does **not** flow through `Vesting`. It is an
immutable skim in `RevenueDistributor` (`founderRevenueRecipient`, `:168`) pushed to
`FounderRevenue.sol`; `Vesting` only supplies the expiry timestamp
(`DeployFullSystem.s.sol:858`). The only live surface in `Vesting.sol` is the founder vest.

**Decision (owner, 2026-07-30):** delete the four forwarders and both phantom interfaces
rather than grow on-behalf entrypoints on `Governance`/`Staking`. Closes SC-2 and SC-3.
Whether the remaining dormant subsystems (allocations, transmutation vesting) should also go
is deferred.

### Per-contract asymmetry (payout-shaped fns : value-movement sites)

The Staking seed's signature — many payout-shaped functions, near-zero movement sites:

| Contract | Payout fns | Movement sites | Verdict |
|---|---|---|---|
| `LqProfileRegistry.sol` | 9 | **0** | SEV-3 above — no token reference at all |
| `Staking.sol` | 4 | 2 (1 outbound) | **seed #2**, fix in flight |
| `Acquisition.sol` | 6 | 2, **both unreachable** | SEV-2 + SEV-3 above |
| `Vesting.sol` | 5 | 3 | SC-2/SC-3 — 2 forwarders have no site |
| `RevenueDistributor.sol` | 5 | 3 direct + 3 delegated, **2 phantom** | SC-1 |
| `DeploymentVaultBase.sol` | 12 | 17 | `compoundRewards` is the gap |
| `Transmuter.sol` | 16 | 22 | affiliate path is the gap |
| `Cdp.sol` / `LtvDisco.sol` / `Auction.sol` / `LiqQueue.sol` | 18 / 18 / 11 / 7 | 23 / 10 / 12 / 1 + delegated | clean apart from the SEV-4 rows |
| `Debt`, `Collateral`, `CapController`, `SystemDiscounts`, `TranchePotAdapter`, `DiscoCapVoting`, `Governance`, `CuratorVaultFactory`, `LiquidationEscrow`, `FounderRevenue`, `PointsSystem`, `RedemptionEngine`, `CuratorRegistry`, `CuratorVault`, `LqBidderVault`, `PositionCustody`, `CdpRouter`, `UniswapV3SellWallRouter`, `RotationStrategist`, all 4 `DeploymentVault*` | — | — | verified clean (accrual-only by design, or every branch reaches a primitive) |

---

## Part C — Mock inventory

~60 mocks catalogued. **Signature fidelity is clean**: no mock diverges from its real
counterpart's implemented signatures. The risk is entirely in *integration coverage* —
mocks standing in for in-repo contracts on paths no test ever drives against the real thing.

### Risk set — in-repo substitutes with NO real-contract counterpart test

Ranked by protocol value flowing through the mocked path.

| Mock | Stands in for | Mocked seam |
|---|---|---|
| `MockTransmuter` / `RevertingTransmuter` / `HandlerTransmuter` (`test/RevenueDistributor.t.sol:77,86`; `test/invariants/RevenueDistributorInvariants.t.sol:70,78`) | `Transmuter` | **80% of protocol revenue.** No test anywhere wires a real `RevenueDistributor` to a real `Transmuter`. This mock is what hid SC-1. |
| `MockStaking` (`test/Vesting.t.sol:14`) | `Staking` | hid SC-2. Mock implements the *one-arg* `claimRewards`, so the arity drift is structurally invisible. |
| `MockGovernance` (`test/Vesting.t.sol:26`) | `Governance` | hid SC-3. |
| `MockDebtAuction` (`test/LiquidationEngine.t.sol:184`) | *nothing* | hid SC-6 — implements the 2-arg `startMBRNSale` that no production contract has. |
| `MockTransmuterPegSwap` / `MockPegSwap` (`test/Stream3/CdpFixedRateIntegration.t.sol:120`, `test/anvil/CdpFixedRatePegDebt.s.sol:149`) | `Transmuter` | the CDP peg-debt swap path is **never** driven against the real `Transmuter` |
| `MockDrawTracker` (`test/CuratorVault.t.sol:165`) | `Transmuter` | no test pairs a real `Transmuter` with a real `CuratorVault`/`CuratorRegistry` |
| `MockCollateral` / `MockCollateralI` / `DTMockCollateral` (`test/Transmuter.t.sol:16`, `test/invariants/TransmuterInvariants.t.sol:13`, `test/TransmuterDrawTracker.t.sol:13`) | `Collateral` | no test deploys real `Collateral` + real `Transmuter` together |
| `MockRevDist` (`test/CuratorRegistry.t.sol:32`, `test/invariants/CuratorRegistryInvariants.t.sol:30`), `MockReserveAbsorber` (`test/Cdp.t.sol:32`), `_MockReserve` (`test/regression/Bug03.t.sol:26`) | `RevenueDistributor` | **systemic**: no test in the suite pairs the real `RevenueDistributor` with `Cdp` or `CuratorRegistry` |
| `MockCdpRepay` (`test/DeploymentVault/Intents.t.sol:13`) | `Cdp` | no test deploys real `Cdp` + real `DeploymentVault*` |
| `MockLiteRegistry` (`test/LqBidderVault.t.sol:18`) | `CuratorRegistry` | never paired with the real registry |
| `MockAuctionCV`/`MockCdpSink`/`MockCapCdp` (`test/DiscoCapVoting.t.sol:14,19,28`), `MockCdp` (`test/FrontendLens.t.sol:20`) | `Auction`, `Cdp` | no test pairs real `DiscoCapVoting`/`FrontendLens` with a real `Cdp` |

### Structural gap

The **`Cdp ↔ LtvDisco ↔ Auction` bad-debt-cascade triangle is never exercised with more than
one real contract at a time.** Every `Cdp`-side test (`Cdp.t.sol`, `Bug03.t.sol`,
`Stream3/CdpFixedRateIntegration.t.sol`, `Stream4Fixture.t.sol`) mocks `LtvDisco` and
`LiquidationEngine`; `Auction.t.sol` mocks `Cdp`/`LtvDisco`/`RevenueDistributor`/`Debt`;
`LtvDisco.t.sol` mocks `Auction` and `Cdp`. `grep -rl "new Cdp(" test/ | xargs grep -l "new LtvDisco("`
returns empty.

By contrast the **`LiquidationEngine ↔ Cdp ↔ LiqQueue` triangle IS covered end-to-end** with
real contracts (`test/LiquidationWiring.t.sol:181,226`, `test/LiquidationQueueWiring.t.sol:144-240`)
— which is a good template for closing the gap above.

Also: `script/DeployFullSystem.s.sol` is the wiring source of truth and **no test file
instantiates it**. The four files that mention it
(`RedemptionEngineIntegration.t.sol:21`, `W6Stage3LqVirtualBid.t.sol:128`,
`CdpAvoidanceRateIntegration.t.sol:14`, `RevenueFlow.t.sol:136`) only cite it in comments
as a manual wiring-parity claim. The `deploy-conformance` CI job simulates it, but asserts
addresses, not behaviour.

### Legitimate external-dependency mocks (not risk)

`Mintable`/`Erc20Stub`/`MembraneToken` doubles, `MockV3`/`MockYearnV2`/`MockFiatToken`,
`MockExternalVenue` (`test/DeploymentVault/MockExternalVenue.sol:16`, self-documented as an
adversarial external ERC-4626), `MockVenue` (`test/CuratorVault.t.sol:29`),
`HonestVenue`/`LyingVenue`/`PartialVenue` (`test/Stream4/Stream4Fixture.t.sol:124-220`),
`LW_SwapRouter`/`QW_Oracle`-style oracle stubs.

Not mocks at all — thin wrappers over the real code, correctly excluded:
`TokenfactoryHarness` (`test/Tokenfactory.t.sol:10`), `OracleHarness` (`test/Oracle.t.sol:80`),
`AccessControlHarness` (`test/AccessControl.t.sol:10`), `RHHarness` (`test/Stream1/RouteHealth.t.sol:18`),
`LEPartialHarness` (`test/Stream4/PartialLiquidation.t.sol:11`), `QuoteGovHarness` (`test/Stream1/QuoteGovernance.t.sol:14`).

---

## Part D — The guardrail (implemented)

`scripts/check-selector-conformance.py` + `scripts/selector-conformance.json`, wired into
`.github/workflows/foundry.yml` in the `build-and-size` job (it reuses the `out/` artifacts
that job already builds; ABIs only, no deploy, no tests, a couple of seconds).

**Three enforced rules:**

1. **Conformance.** Every selector a mapped interface declares must exist in each backing
   contract's compiled ABI. 294 checks today.
2. **Completeness.** Every interface declared under `contracts/` and used as a call-target
   type must be classified `targets` / `external` / `unimplemented`. A new unclassified
   interface **fails the build**. This is the anti-rot rule — it is what stops the gate from
   decaying the way the original interfaces did. Notably, inheritance buys **no** exemption:
   `contract Transmuter is ITransmuterRefill` proves *Transmuter* implements it, not that
   the address actually wired at the call site is a Transmuter.
3. **Baseline.** The nine known mismatches sit in a `waivers` block — the defect register.
   The gate is **green on merge and red on anything new**, mirroring how
   `scripts/check-sizes.sh` baselines the known-red EIP-170 trio. Deleting a waiver is how a
   defect gets closed.

Plus two advisory reports under `--advisory`: divergent duplicate declarations, and the 54
loose `address` setters.

**Fail paths verified** (each temporarily injected, gate observed red, then reverted):

| Scenario | Expected | Got |
|---|---|---|
| waiver removed from a real defect | exit 1 | ✅ exit 1, names `IPointsSystem.givePointsForManagerFee` + call site |
| interface used but unclassified | exit 1 | ✅ exit 1 |
| map entry for a deleted interface | exit 1 | ✅ exit 1, "no longer declared under contracts/" |
| clean tree | exit 0 | ✅ exit 0 |

Selector computation is self-checked: `transfer(address,uint256)` → `0xa9059cbb`. The script
uses `pycryptodome` if present and falls back to a bundled pure-Python Keccak-256, so CI needs
no new dependency.

**This gate would have caught SC-1 through SC-7 mechanically, at compile time, with no test.**

### Not covered by Part D

The gate is static-ABI only. It cannot catch Shape B (missing effect) — SEV-1 through SEV-4
above need real assertions. The highest-leverage follow-up is a single integration test that
stands up `DeployFullSystem` and asserts **balance deltas** across the revenue path; that one
test would cover the Part C risk set's top four rows.

---

## Status — landed and verified 2026-07-30

Five work items were developed in isolated worktrees, then consolidated (they touched **zero
overlapping files**, so one build verifies all five).

| Work | Scope | Result |
|---|---|---|
| **SEV-1** `distributeSwapFees` theft + **SEV-3** affiliate | `Transmuter.sol` +120/−18 | ✅ 24/24; 7 tests proven to fail pre-fix |
| **SC-4** `givePointsFor*` → `award*` | `LtvDisco.sol`, `IPhaseD.sol` | ✅ phantom `IPointsSystem` deleted |
| **SC-2/SC-3** delete Vesting forwarders | `Vesting.sol` −1802 B, deploy updated | ✅ `initialize(address neutronProxy_)` |
| **SEV-3** LqProfileRegistry vacuous invariant | `test/LqProfile/*` +263 | ✅ 39/39, now token-backed |
| Part C real-contract revenue fixture | 3 new files, 1083 lines | ✅ 14/14 across seams 0–4 |

**Verification:** 509 tests in the affected suites + 93 invariant tests + 275 in adjacent suites,
0 failures. Selector gate PASS (289 checks, 8 waived, down from 13). Size gate PASS after a
justified baseline update — `Transmuter` +2 B for the security fix, `Vesting` **−1802 B** from
the deletion, `Cdp` −11 B.

**The before/after proof matters more than the pass count.** Reverting only
`contracts/Transmuter.sol` and re-running showed 7 of 12 tests failing with exact figures
(`130000000000000000000 != 110000000000000000000`). A test that passes both before and after a
fix proves nothing — that is the precise failure this audit exists to end, so every fix here was
held to it.

**Register now at 6 open defects** (from 11): SC-1 ×2, SC-5, SC-6, SC-7 ×2. SC-2, SC-3 and SC-4
are closed and their `targets` entries removed — the gate's stale-map-entry rule caught those
three deletions automatically, which is the anti-rot check earning its keep.

## Merge hazard — measured, 2026-07-30

The parallel SC-1 session is **uncommitted in the main repo** (`/Users/EBmic/membrane-solidity`,
branch `feat/w3-redemption-engine`): 138 files, +1178/−672. It fixes SC-1 the way this report
recommended — a single `ITransmuterAddRevenue.addRevenue(bytes32,bool,uint256)` replacing the
phantom pair. None of the other `claude/*` branches touch `RevenueDistributor.sol`.

Five files are edited on both sides. Comparing hunk offsets:

| File | This branch | SC-1 session | Verdict |
|---|---|---|---|
| `contracts/LtvDisco.sol` | 18, 23, 1336, 1367 | 414, 1249, 1416 | clean (49+ lines apart) |
| `contracts/Transmuter.sol` | 564, 690, 1401–1405, 2163–2198 | 608, 1542–1587 | clean (82+ apart) |
| `contracts/interfaces/IPhaseD.sol` | 293 | 121, 130 | clean (163 apart) |
| `script/DeployFullSystem.s.sol` | 560 | 270, 439, 824 | clean (121 apart) |
| `test/LtvDisco.t.sol` | 11, **711** | **712**, 718 | ⚠️ **CONFLICTS** |

**The one textual conflict is trivial.** Both sides append tests to the end of
`contract LtvDiscoTest`. Resolution: keep both, no semantic tension.

**The dangerous conflicts are the two git cannot see.** Both are cases where their fix
correctly invalidates an assertion of ours:

1. `test_Seam1_TrancheCredit_RealTransmuter_PinsSC1` and `test_Seam1_FlushHeld_CannotDrain_PinsSC1`
   (`test/RealRevenuePathWiring.t.sol`) **deliberately pin SC-1's broken behaviour** — they
   assert value lands in `heldTransmuterJuniorFor` and that `flushHeld` cannot drain it. Once
   their fix lands these MUST fail. Flip them: assert the Transmuter tranche's `total_staked`
   rises and the held ledger stays zero. `test_Seam1_TransmuterAddRevenue_IsTheWorkingEntrypoint`
   already asserts the post-fix behaviour and should keep passing — if it does not, the merge
   is wrong.
2. Their change makes `LtvDisco.addExcessYield` **revert** on a zero-VT pool
   (`NoClaimantsForAsset`). Our `test_Seam_DiscoExcessYield_RealLtvDisco_MovesCdtAndLedger`
   drives the real disco path; if its fixture leaves `assetTotalVT == 0` for `CDT_ASSET`, it
   will start reverting. Seed VT first, per their `_seed(ALICE, ATOM, 100e18)` fix to
   `test_addExcessYield_credits_pool`.

**Recommended order: land theirs first, then rebase this branch onto it.** Theirs is far
larger (138 files vs 19) and touches the organs this branch only grazes. Rebasing 19 files onto
138 is cheaper than the reverse, and it puts the two semantic flips in one reviewable commit
where the pinning comments explain themselves.

Worth surfacing from their diff — an independent instance of this audit's Shape B, already
found on their side: the disco revenue leg was keyed under `bytes32("CDT")`, which no depositor
holds VT against, so **20% of protocol revenue was silently destroyed** on every distribution.
Same class, different organ. Evidence the pattern is systemic, not a trio of one-offs.

Still queued behind SC-1 on `RevenueDistributor.sol`: the SEV-4 `distributedTotal`
overstatement and W8 `setTransmuter` (peg rotation, HP-61). Sequence, do not parallelise.

Minor pre-existing wart noted in passing: `scripts/check-sizes.sh` runs `forge build --sizes
--skip test`, which only skips `*.t.sol`, so plain-`.sol` helpers under `test/` land in the
production size baseline (16 `Mock*` contracts were already there; this change adds
`RW_DiscoLtv`/`RW_Oracle`). Cosmetic, out of scope here.

## Remaining, not yet dispatched

1. **SC-5** `LiquidationEngine` per-asset liquidation timestamp — fail-open safety control;
   needs new state, so it is design work rather than a repoint.
2. **SEV-2** `Acquisition.claim()` / `sendAcquisitionRewardsToDisco` — blocked on whether
   `mbrn_claim_amount` was ever meant to have a writer (`_finalizeMbrnClaim` exists only in a
   comment at `:653`).
3. **SEV-2** `compoundRewards` — needs both an overridable `_claimRewards` and a resolution of
   the push-vs-pull mismatch against `sellToCdt`.
4. **SC-6** add a test wiring the real `Auction` as `debtAuction` before anyone wires it for real.
5. **SEV-4** the four suspicions in the table above.

Nothing in this report was auto-fixed by the audit pass itself. Seeds #1 and #2 are being fixed
in parallel sessions (`docs/STAKING-REWARDS-PAYOUT-GAP.md` tracks seed #2).
