# Spec: Membrane Protocol — Architecture and Cross-Cutting Concerns

> Reading order: **this document first**. Every other spec file under
> `specs/verbose/*-*.md` (per-contract internals) presumes the protocol-level
> identity defined here. Cross-references throughout cite Solidity sources
> by `contracts/<file>.sol:<line>` and the canonical design notes under
> `specs/`, `audit/`, and `specs/quint/solidity_lift/`.

## 0. What this protocol is

### 0.1 The vision (verbatim, from the user directive)

> "a lending protocol as the demand driver for a decentralized stablecoin.
> All common lending exploit paths are blocked autonomously. Disco is used
> to autonomously manage the LTVs of our collateral. The protocol is built
> to be as autonomous as possible. Decentralized. It has runtime invariant
> checks to make sure users can't lose their money at all no matter what
> the bug is. These checks should be in every capital containing contract
> no matter the gas increase due to the safety benefits."

### 0.2 The reserve-currency goal

CDT — the protocol's stablecoin — is to be a credible reserve currency for
DeFi. Reserve-currency status is not a feature; it is the **emergent
property of two compounding guarantees**:

```
G1.  The system never loses user capital to a single point of failure
     (admin key, oracle, parameter mis-set, reentrancy, governance vote).

G2.  The system continues to function — issuing, redeeming, liquidating,
     accruing — under conditions that take the wider protocol design
     space offline (admin gone, governance gone, individual organs
     bricked, external venues compromised).
```

The "lives thru the cycles of the universe" target is a literal
expression of G2: the protocol must outlive the team. The mechanism is
**autonomous control systems + capital-at-risk governance + immutability
by user choice**. No admin can drain user funds; no admin can stop a
user from operating on their existing deployment; bug fixes ship as new
versions users opt into.

### 0.3 Immutability by user choice, not by admin rigidity

The classic protocol immutability story is "renounce the upgrade key,
freeze forever, hope nothing breaks." Membrane rejects that posture.
Versioned deployments are immutable; **users migrate between versions
of their own volition**. The protocol is iOS-akin: the user is on the
version they chose; new versions ship; the user reviews and upgrades
when they want; old versions keep working until the user moves.

Reference: §4 below — "The iOS-akin upgrade model". The 79 owner-gated
functions inventoried in `audit/PHASE-N-TRACK-AGGREGATE.md` will be
re-classified during Phase O Stream 3 into (A) constructor-only,
(B) autonomous, (C) control systems / constants, (D) constructor
allowlists, (E) autonomous circuit-breaker freezes — leaving zero
residual owner authority over capital.

---

## 1. Architectural invariants — the protocol's identity

The eight protocol-level claims below are what every per-contract spec
must collectively prove. Each invariant is restated mathematically,
mapped to participating contracts, given a proof obligation, and
classified by current verification status.

### INV-1 — No admin can drain user funds.

**Mathematical statement.**

```
∀ tx t, ∀ external sender s ∈ {owner, governance, manager, oracle_operator}:
    user_balance_total(post(t)) ≥ user_balance_total(pre(t)) − Σ legitimate_actions(t)
```

where `legitimate_actions(t)` is the set of user-initiated debits
(repayments, voluntary withdrawals, liquidation losses against
already-undercollateralized positions, bad-debt absorption per the
waterfall).

Equivalently, no path exists in the call graph from any admin role to a
net-negative change in `Σ user_balances` that is not mediated by either
(a) user action, (b) the bad-debt waterfall, or (c) a market-driven
liquidation.

**Participating contracts.** All capital-containing organs:
`Cdp.sol`, `Debt.sol`, `Transmuter.sol`, `LtvDisco.sol`, `Auction.sol`,
`LiquidationEngine.sol`, `LiqQueue.sol`, `RevenueDistributor.sol`,
`Staking.sol`, `Vesting.sol`, `Acquisition.sol`, `Collateral.sol`,
`PointsSystem.sol`.

**Proof obligation.** Conjunction of every per-organ
`AC.inv_no_unilateral_capital_loss_path` predicate, indexed in
`contracts/invariants/Invariants.sol:InvariantId._no_unilateral_capital_loss_path_*`.
Each row of `specs/CAPITAL_LOSS_SURFACE.md` Table A/B must carry at
least one mitigation in `{TL, GOV, CAP, WIN}`.

**Current verification status.**
- Foundry runtime: the per-organ `inv_no_unilateral_capital_loss_path_*`
  predicates are wired into `_checkInvariants()` in all 11 capital-
  containing contracts (`audit/PHASE-N1-INVARIANTS.md`).
- Quint random fuzz + Apalache symbolic at length 5 covers every row in
  `CAPITAL_LOSS_SURFACE.md`.
- Not yet covered by a single theorem-prover claim — Phase O Stream 3
  reduces the surface (owner role decommissioning) so the remaining
  claim becomes tractable.

### INV-2 — Post-op invariant or revert on every capital-touching external.

**Mathematical statement.**

```
∀ contract C ∈ capital_containing_contracts,
∀ external state-changing function f of C,
∀ caller a, ∀ state s, ∀ args x:
   let (s', revert?) = f(s, a, x) in
       revert? ∨ inv_C(s')
```

where `inv_C` is the conjunction of the cheap (≤ a few SLOADs, no
unbounded iteration) predicates from the relevant organ's
`<Organ>Invariants.sol` library, classified per
`audit/PHASE-N1-INVARIANTS.md`.

**Participating contracts and functions.** Every state-changing
external on each contract in the table at
`audit/PHASE-N0-REENTRANCY.md` "Coverage table". The 7 contracts that
gained `_checkInvariants()` in Phase N.1 (LiqQueue, Auction,
RevenueDistributor, Staking, Vesting, Debt, PointsSystem) join the
4 that already had rate-assurance hooks (CDP, Transmuter, LtvDisco,
Acquisition). Wired functions per organ are listed in
`audit/PHASE-N1-INVARIANTS.md` "Per-contract wiring tables".

**Proof obligation.**
1. For every wired external `f`: snapshot final state, evaluate every
   wired predicate, revert with `InvariantViolation_<predicate>` on
   failure.
2. For every NON-wired predicate (ghost / expensive): demonstrate the
   property is preserved by structural invariants at the write site —
   per `audit/PHASE-N1-INVARIANTS.md` "Reason if not" columns.

**Current verification status.**
- Foundry: 1420 / 1420 tests passing post-wiring
  (`audit/PHASE-N-TRACK-AGGREGATE.md`).
- Halmos symbolic: `CdpInvariants` library predicates are checked
  symbolically (per `specs/SPEC_MAP.md` Halmos rows).
- Apalache symbolic: per-organ at length 5.

The user-stated directive — *"checks should be in every capital
containing contract no matter the gas increase"* — is satisfied
structurally by this invariant.

### INV-3 — Bad-debt waterfall conservation.

**Mathematical statement.** For any single bad-debt event of size `X`
against asset `a` triggered at `CDP.pending_bad_debt[a] := X`:

```
X  ==  reserve_drained
     + disco_cdt_fulfilled         (actual CDT recovered by auction fills)
     + junior_slashed_total        (cascade + auction-termination)
     + senior_slashed_total        (cascade + auction-termination)
     + senior_haircut_claim        (residual; refilled by future revenue)
```

with auxiliary hard cap (enforced per fill and at runtime):

```
mbrn_used[a] ≤ mbrn_allocated[a] ≤ mbrn_under_asset_snapshot[a]
deposit_loss_index[a] ≤ 1.0     (saturates when fully slashed)
```

and refill monotonicity (per cycle `i = 1, 2, …`):

```
senior_haircut_claim(i) == senior_haircut_claim(i-1)
                         − senior_revenue_routed_to_refill(i)
```

**Participating contracts.** `Cdp.sol` (router via internal
`_absorbBadDebt`), `RevenueDistributor.sol` (`absorbFromReserve` +
`refillSeniorClaim`), `LtvDisco.sol` (`queueAuction`, slash via
`deposit_loss_index`, `sendMBRNForSale`, `clearBadDebtFreeze`),
`Auction.sol` (`startMBRNSale`, `buySuppliedMBRN`, `fulfillBadDebt`),
`Transmuter.sol` (`absorbFromJunior`, `absorbFromSenior`,
`refillSeniorClaim`), `Debt.sol` (`burnAgainstBadDebt`).

**Proof obligation.**
1. The five external absorbers, called in order by `Cdp._absorbBadDebt`,
   each return `(absorbed, residual)` with `absorbed + residual ==
   incoming_residual`.
2. `Auction.fulfillBadDebt` clamps `applied = min(sentCdt, outstanding)`.
3. `LtvDisco._applyDepositSlash` reverts on
   `mbrn_used + mbrn_paid_out > mbrn_allocated`.
4. `Transmuter.refillSeniorClaim` strictly subtracts from
   `outstandingClaim`; `RevenueDistributor.distribute` calls it first.

**Current verification status.**
- Quint module `specs/quint/solidity_lift/bad_debt_waterfall.qnt`
  encodes the conservation in `inv_bad_debt_conservation` and the hard
  cap in `inv_mbrn_sold_bounded_by_deposits`.
- Foundry runtime: predicate wired in `RevenueDistributor`, `Transmuter`,
  `LtvDisco`, `Cdp` `_assertRateAssurance()` hooks per
  `BAD_DEBT_WATERFALL.md` lines 391-397.
- Apalache symbolic: length-5 verification target (Phase A.5 pending).
- Lean: `TrancheWaterfall.lean` proves `waterfall_bounds` and
  `waterfall_nonneg` over the per-step `min`-chain
  (`specs/lean/MembraneSpec/Arithmetic/TrancheWaterfall.lean`).

See §2 below for the per-step formalization.

### INV-4 — Autonomous collateral onboarding is deterministic in
asset address + on-chain market state.

**Mathematical statement.** For an asset `a` onboarded post-launch via
the permissionless path (path 2 in `AUTONOMOUS_COLLATERAL.md`):

```
∀ caller c, ∀ block t, ∀ params p submitted by c:
    asset_record(a) == derive_record(a, V3_pool_state(t))
```

where `derive_record` is a deterministic function of:
- `a` itself (`asset.denom`),
- the V3 pool selection over `factories(a / CDT) ∪ factories(a / WETH)`
  satisfying TVL ≥ `MIN_BOOTSTRAP_LIQUIDITY` and observation history
  ≥ `MIN_TWAP_SECS = 300`,
- `temp_ltv := f(realized_volatility_24h(chosen_pool, t))` capped at
  `MAX_LTV_HARD_CAP = 90 %` per
  `contracts/lib/Constants.sol:23`,
- `onboarding_window_end := t + 90 days`,
- `bad_debt_freeze := false`,
- `max_ltv_cap := MAX_LTV_HARD_CAP`.

**No field is caller-controlled.** Per
`AUTONOMOUS_COLLATERAL.md` §7 table (lines 285-292), the surface is zero.

**Participating contracts.** `Collateral.sol` (`maybeOnboard`,
onlyLtvDisco), `LtvDisco.sol` (`bootstrapAssetIfNeeded`,
`_bootstrapAsset`, vote machine), `Oracle.sol` (`setRouteOracle`,
`getMedianRoutePrice`), `V3PoolSelector` library,
`DecimalNormalizer` library, `Transmuter.sol` (`enterVault`
bootstrap hook). `Cdp.sol`, `Transmuter.sol`, `LtvDisco.sol`
consume the record via `Collateral.isValidCollateral`,
`currentMaxLTV`, `projectedStartingLtv`.

**Proof obligation.**
1. `bootstrapAssetIfNeeded(asset)` reverts unless a V3 route
   satisfying the filters exists; record is computed from on-chain
   state only.
2. `Collateral.maybeOnboard` is the **only** writer of new asset
   records post-construction (genesis stays on `addAssetAtInstantiate`).
3. `updateAsset` rejects any write to `temp_ltv` or
   `onboarding_window_end` (`COL.inv_onboarding_end_immutable`,
   InvariantId `COL_onboarding_end_immutable`).
4. `currentMaxLTV(a, t)` returns `temp_ltv` while
   `t < onboarding_window_end[a]`, else the averaged Disco-derived value
   per `AUTONOMOUS_COLLATERAL.md` §1 + §4.

**Current verification status.**
- Spec: complete, `AUTONOMOUS_COLLATERAL.md` §7-§8.
- Quint: modules `onboarding_ltv.qnt`, `onboarding_window.qnt`,
  `onboarding_borrow_cap.qnt`, `rate_induction.qnt`,
  `empty_lender_routing.qnt`, `onboarding_oracle_voting.qnt`,
  `param_governance.qnt`, `upgrade_path.qnt` under
  `specs/quint/solidity_lift/`.
- Solidity: **LANDED** in Phase O Stream 1. `addAssetAutonomous`
  deleted; `Collateral.maybeOnboard` is `onlyLtvDisco` and
  idempotent. See §3.7 for full surface.
- Status: **complete** for the core spec invariants. Three deferrals
  documented in §3.7 (Phase O.1.A/B/C).

### INV-5 — Reentrancy discipline: guard or `onlyX` callback.

**Mathematical statement.** Let `MutatingExternals(C)` be the set of
external/public state-changing functions of contract `C`. For every
`f ∈ MutatingExternals(C)`:

```
holds_nonReentrant(f)  ∨  ∃ X ∈ ProtocolContracts. f is onlyX-gated
```

with the proof obligation that if `f` is `onlyX`-gated and not
`nonReentrant`, then a `// REENTRANCY: intra-protocol callback gated by
onlyX; nonReentrant would deadlock` comment is present in source.

**Participating contracts.** All 17 contracts in the Phase N.0
coverage table (`audit/PHASE-N0-REENTRANCY.md` lines 17-35).

**Counts.**
- 172 mutating externals → 121 gained `nonReentrant` in Phase N.0.
- 16 intra-protocol callbacks correctly annotated with the canonical
  comment.
- 8 contracts gained `ReentrancyGuard` inheritance.
- Pure single-slot setters with no external call are explicitly
  excluded from the rule.

**Proof obligation.**
1. Every entry in `audit/PHASE-N0-REENTRANCY.md` "Intra-protocol
   callback sites" table (lines 48-69) carries the canonical comment.
2. Every other mutating external on every contract has `nonReentrant`.
3. The 9-step liquidation cascade and the 5-step bad-debt waterfall
   (the two cross-organ flows that depend on safe-via-`onlyX`
   reentrancy) traverse only the annotated callbacks.

**Current verification status.**
- Foundry: 1420 / 1420 tests pass under the discipline. No callback
  was guarded by mistake (no deadlock at cascade points).
- Manual audit: `audit/PHASE-N0-REENTRANCY.md` complete.
- Not theorem-proved end-to-end; OZ ReentrancyGuard's per-contract
  `_status` slot is the runtime witness.

### INV-6 — Frozen core; flexibility lives in third-party extension contracts.

**Statement.** The protocol's stateful contracts (the 17 organs) are
deployed once and never modified after `renounceOwnership` completes
post-`initialize`. There is no in-protocol upgrade, no `migrateFromV`,
no version registry. New product surfaces ship as **extension
contracts** built against the protocol's stable public mutator + view
surface — the Bitcoin "frozen core + L2 innovation" model.

**Participating contracts.** All 17 stateful organs (Cdp, Debt,
Transmuter, LtvDisco, Collateral, Oracle, LiquidationEngine, LiqQueue,
Auction, RevenueDistributor, Acquisition, Staking, Vesting,
PointsSystem, SystemDiscounts, Governance, TwalOracle). Each one's
`initialize(...)` fixes its cross-organ wiring once; `renounceOwnership`
then zeroes the owner slot for the life of the deployment.

**Proof obligation.**
1. Each organ's `initialize(...)` flips `_initialized = true` exactly
   once and reverts thereafter (`AlreadyInitialized`).
2. `renounceOwnership` is `whenInitialized`-gated and sets
   `owner = address(0)`; every `onlyOwner` path subsequently reverts
   `NotOwner`.
3. No `migrateFromV`, `markPositionMigrated`, `migratedAway`,
   `versionRegistry`, or `onlyRegisteredVersion` exists in the
   codebase (grep-clean across `contracts/`).
4. The view surface on the 5 stateful user-facing organs is sufficient
   for an external extension contract to reconstruct any per-user
   state: `Cdp.position`, `Transmuter.userTranches`,
   `LtvDisco.backingDeposits`, `Acquisition.getDeposit`,
   `Vesting.getAllocation` / `getSchedule`.

**Current verification status.**
- Spec: §4 below + `AUTONOMOUS_COLLATERAL.md` §9 ("frozen-core +
  extension surface") + §10 (extension surface catalog).
- Code: Stream 3.A init pattern + renounceOwnership LANDED; Stream
  3.B/3.C (migration / VersionRegistry) DELETED in the frozen-core
  pivot. The 5 stateful contracts retain no migration plumbing.
- Tests: previously-required `test/Stream3/Migrate*.t.sol` and
  `test/Stream3/VersionRegistry*.t.sol` deleted. The Stream 3.A init
  / renounce tests still pass.
- Status: **complete (post-pivot, 2026-05-15)**.

### INV-7 — Capital-at-risk parameter governance.

**Mathematical statement.** Partition the per-asset parameter space
into four classes per `AUTONOMOUS_COLLATERAL.md` §8:

```
P_const   := { p | p is a Solidity `constant`, immutable }
P_carg    := { p | p is governed by addresses with active capital in
                   asset a's tranche / Disco slot }
P_control := { p | p is computed by a continuous control system
                   from on-chain market state }
P_owner   := ∅           (owner-residual is empty by construction)
```

**Required property.**

```
∀ asset a, ∀ parameter p of a:
    p ∈ P_const  ∨  p ∈ P_carg  ∨  p ∈ P_control
```

and `P_owner = ∅` post Phase O Stream 3.

**Participating contracts.** All 13 organs. The 90 `onlyOwner`/
`onlyGovernance` callsites enumerated by
`grep -rn 'onlyOwner|onlyGovernance' contracts/*.sol | wc -l`
(2026-05-11 count) decompose into the five Phase O Stream 3
categories listed in §4 below.

**Proof obligation.** Every `setX` function on a deployed contract is
either:
- (A) cross-organ wiring → moved into constructor + `renounceOwnership`,
- (B) registration of an asset/oracle/manager → autonomous,
- (C) parameter override → replaced by a control system or pinned to a
  `MembraneConstants` value,
- (D) allowlist add/remove → moved into constructor,
- (E) circuit breaker (e.g. `setBasketFrozen`) → replaced by an
  autonomous freeze condition.

**Current verification status.**
- Spec: complete (`AUTONOMOUS_COLLATERAL.md` §8).
- Code: 79 owner-gated functions currently exist
  (`audit/PHASE-N-TRACK-AGGREGATE.md` line 78). Each requires
  classification + replacement.
- Status: **future work**, Phase O Stream 2 + Stream 3.

### INV-8 — Founder mint authority is ratio-bounded and end-frozen (PORT-ONLY).

**Mathematical statement.** The founder vest path (the only
non-protocol-driven MBRN mint authority) can never have minted more
than 9% of the non-founder supply basis observed at any of its claims,
and once the vest is finalized at/after the 4-year end the ceiling is
FROZEN — it never grows with supply again:

```
pre-finalize:
  founderMinted ≤ FOUNDER_VEST_RATIO · max over claims t of ( v(t) · basis(t) )
      where basis(t) = totalSupply(t) − founderMinted(t)
            v(t)     = min(elapsed(t) / FOUNDER_VEST_DURATION_S, 1)
post-finalize (finalizeFounderVest, permissionless, t ≥ start + 4y):
  founderMinted ≤ founderFinalEntitlement
      where founderFinalEntitlement = max(⌊9% · basis(t_finalize)⌋, founderMinted(t_finalize))
```

At every pre-finalize claim site the tighter bound
`founderMinted ≤ ⌊9% · basis⌋` holds post-mint (claim-site-only:
external `BURNER_ROLE` burns can transiently break the plain bound
with no founder action). Claims at/after the end auto-finalize first,
so no claim is ever paid from a rebased basis past the end.

**Participating contracts.** `Vesting.sol` (mint path + claim-site
check), `Tokenfactory.sol`/`MembraneToken` (MINTER_ROLE surface),
`RevenueDistributor.sol` (the sibling 1% revenue skim, auto-expiring
at `founderVestStart + FOUNDER_VEST_DURATION_S` — strictly bounded by
construction, `feeSplit` floor).

**Proof obligation.** `VestingInvariants.inv_founder_minted_under_ratio`
at the claim site (pre-finalize) and
`VestingInvariants.inv_founder_minted_under_final` in the global
`_checkInvariants()` tail (post-finalize; burn-robust); ghost max-basis
form in the L5 handler suite
(`invariant_founder_minted_under_max_basis`) and
`quint/organs/vesting.qnt::inv_founder_minted_under_max_basis` +
`inv_founder_final_frozen`;
basis-invariance-under-own-claims (the algebraic core: a claim grows
supply and founderMinted equally, so the basis — and hence the
entitlement — is fixed under founder action) via
`testFuzz_FounderBasis_InvariantUnderOwnClaims`.

**Current verification status.**
- Foundry runtime: claim-site check wired (`Vesting.sol`
  `withdrawFounderUnlocked`); L5 ghosts green at 256×50.
- Quint: state + actions + invariant in `organs/vesting.qnt`
  (typecheck-clean; Apalache pending a Java runtime on CI).
- See `03-auxiliary-economic.md` §3.7 for the full property set.

---

## 2. The 5-step bad-debt waterfall — formalized

Canonical document: `specs/BAD_DEBT_WATERFALL.md`. Cross-references:
`AUTONOMOUS_COLLATERAL.md` §6.

### 2.0 Cascade structure

When `Cdp.pending_bad_debt[a]` becomes non-zero, the CDP routes the
amount through internal `_absorbBadDebt(a, X)`. The cascade is a
fold over five absorbers, each typed:

```
absorbStep_i :: (asset a, residual r_{i-1}) ⟶ (absorbed s_i, residual r_i)
                where s_i + r_i == r_{i-1}
                  and 0 ≤ s_i ≤ r_{i-1}
```

with the conservation `Σ_{i=1..5} s_i = X` at termination.

### 2.1 Step 1 — Reserve drain (synchronous, auto)

**Operation.** Drain CDT from `RevenueDistributor.reserve_accumulation`
up to `min(X, reserve_accumulation)`; burn the drained CDT against
`CDP.pending_bad_debt[a]`.

**Contracts.** `RevenueDistributor.absorbFromReserve(amount) →
absorbed` (callable only by CDP, `nonReentrant`).
Source: `contracts/RevenueDistributor.sol` (per
`BAD_DEBT_WATERFALL.md` §1 lines 82-92).

**Bookkeeping.**
```
RevenueDistributor.reserve_accumulation -= s_1
Debt.burnAgainstBadDebt(s_1)         ⟹ CDT.totalSupply -= s_1
CDP.pending_bad_debt[a]              -= s_1
```

**Conservation.** Every CDT drained burns 1:1.

**Removed in port.** Rust `WithdrawReserve` operator action is
**removed**; reserve has exactly one exit path.

**Quint reference.** `quint/solidity_lift/bad_debt_waterfall.qnt:99-101`.

### 2.2 Step 2 — Disco auction (depositor-funded; discount curve)

**Operation.** Cascade reservation at 1:1 parity:
```
reservedCdt = min(r_1, mbrn_under_asset_snapshot[a])
mbrn_allocated = reservedCdt
```
Auction sells MBRN sourced from Disco's per-asset deposit pool at the
discount curve; depositor balances are slashed pro-rata via
`deposit_loss_index[a]` on each fill. **No TWAP. No oracle dependency.**

**Contracts.** `LtvDisco.queueAuction(a, residual) → reservedCdt`
(`onlyCdp`, `nonReentrant`). `Auction.startMBRNSale` →
`Auction.buySuppliedMBRN` → `LtvDisco.sendMBRNForSale` (callback,
`NotAuction`-gated; per `audit/PHASE-N0-REENTRANCY.md` line 62).

**Per-asset withdrawal freeze.** While auction is active,
`backing_deposits[a]` and `user_deposits[a]` are frozen against
withdrawals (other assets liquid).

**Hard cap (runtime-enforced, INV-3 sub-invariant):**
```
mbrn_used[a] ≤ mbrn_allocated[a] ≤ mbrn_under_asset_snapshot[a]
deposit_loss_index[a] ≤ 1.0
```

**Bookkeeping (per fill of `M` MBRN at discount `d`).**
```
buyer_cdt_paid                  = M × (1 − d)
Auction.MBRNSale.cdt_fulfilled  += buyer_cdt_paid
LtvDisco.mbrn_used[a]           += M
LtvDisco.deposit_loss_index[a]  += M / mbrn_under_asset_snapshot[a]
Debt.burnAgainstBadDebt(buyer_cdt_paid)
```

**Termination.** When either `mbrn_used == mbrn_allocated`
(case (a)) or `cdt_fulfilled == cdt_bad_debt` (case (b)).
Case (a) produces `shortfall = reservedCdt − cdt_fulfilled` which
**flows back into the cascade at step 3** synchronously via
`Cdp.handleAuctionShortfall(a, shortfall)` (`onlyLtvDisco`).

**Conservation.** The auction's discount cost is accounted as shortfall;
no `uncovered_carry`, no inter-event coupling.

**Quint reference.** `quint/solidity_lift/bad_debt_waterfall.qnt`
actions `TriggerCascade`, `AuctionFill`, `TerminateAuction`.

### 2.3 Step 3 — Junior tranche slash (synchronous, auto)

**Operation.** Reduce `Transmuter.tranche_states[(a, junior=true)].
total_staked` by `min(r_2, junior.total_staked)`. `vault_token_supply`
unchanged — share count constant, per-share base value drops.

**Contracts.** `Transmuter.absorbFromJunior(a, amount) → absorbed`
(`onlyCdp`, `nonReentrant`).

**Conservation.** 1:1 against `pending_bad_debt`.

### 2.4 Step 4 — Senior tranche slash (synchronous, auto)

**Operation.** Same as §2.3 applied to `(a, junior=false)`. If
`amount > senior.total_staked`, senior tranche fully drained, residual
flows to step 5.

**Contracts.** `Transmuter.absorbFromSenior(a, amount) →
(absorbed, residual)` (`onlyCdp`, `nonReentrant`).

### 2.5 Step 5 — Senior haircut claim, refilled from future revenue

**Operation.** Residual `r_4` recorded as a claim against future
senior-bound revenue, with a snapshot of seniors-of-record at the
haircut moment. New entrants enter `epochId + 1` and are excluded by
construction.

**Contracts.**
- `Transmuter.absorbFromSenior` records the haircut +
  bumps `epochId[a]`, populates `shareAtSnapshot[user]`.
- `RevenueDistributor.distribute(a)` calls
  `Transmuter.refillSeniorClaim(a, seniorPortion) → consumed` BEFORE
  crediting new-epoch senior revenue normally.

**Bookkeeping.**
```
consumed = min(seniorPortion, outstandingClaim)
outstandingClaim -= consumed
∀ user u with shareAtSnapshot[u] > 0:
    claimRefilled[u] += consumed × shareAtSnapshot[u] / snapshotShares
remainder = seniorPortion − consumed   (distributes normally)
```

**Stacking haircuts.** FIFO across outstanding claims. Snapshots are
immutable; withdrawn senior shares do not retroactively reduce a user's
snapshot share, but stop earning new-epoch revenue.

**Quint reference.** `quint/solidity_lift/bad_debt_waterfall.qnt:220-246`
`RefillSeniorHaircut`.

### 2.6 Cross-cutting interactions with autonomous onboarding

Per `AUTONOMOUS_COLLATERAL.md` §6:

1. §2 hard lock + bad-debt freeze: both reinforce; lifts when latest of
   (auction end, window end) reached.
2. §3 borrow cap + tranche slash: borrow cap reads post-slash
   `lent_into_tranche(a)`; tighter borrowing during recovery.
3. §4 rate-averaging + Disco slash: averaged rate self-corrects after
   `comparativeSupply(a)` drops.
4. §5 empty-lender routing + auction shortfall: senior-haircut refill
   takes precedence over empty-lender Disco redirect.

---

## 3. Autonomous collateral onboarding — formalized

Canonical: `specs/AUTONOMOUS_COLLATERAL.md`.

### 3.1 §1 — Initial LTV from Disco

**Predicate.**
```
∀ asset a:
    currentMaxLTV(a, t) =
        if onboarding_window_end[a] == 0   ∨  t ≥ onboarding_window_end[a]
            then averaged_disco_ltv(a, t)
            else temp_ltv[a]
```
where `averaged_disco_ltv` is the §4 average over Disco's
`queueAverageLTV(a)` and the lending pool's comparative ratio.

**Affected functions.** `Collateral.currentMaxLTV(a)`, consumed by
`Cdp.Deposit`, `Cdp.Withdraw`, `Cdp.IncreaseDebt`, `Cdp.Liquidate`.

**Invariant predicate.** `COL.inv_max_ltv_bounded`,
`COL.inv_max_ltv_hard_cap`
(`contracts/invariants/Invariants.sol:InvariantId.COL_max_ltv_bounded`).

**Quint module.** `quint/solidity_lift/onboarding_ltv.qnt`.

**Open follow-ups.** Concrete formula for `averaged_disco_ltv` (the
Disco / lending-pool average weighting) is pending; `Cdp` C-1 partial
remediation in `audit/PHASE-N-TRACK-AGGREGATE.md` line 40 lands the
helpers `discoComparativeRate`, `lendingPoolComparativeRate`,
`averageInducedRate` in `CdpInternal.sol`.

### 3.2 §2 — 90-day onboarding window: hard no-withdraw lock

**Predicate.**
```
∀ asset a, ∀ t < onboarding_window_end[a]:
    Cdp.Withdraw(position, a)              reverts
    Transmuter.requestTrancheUpdate(a, *)  reverts
    LtvDisco.requestUnstake(a, *)          reverts
    LtvDisco.acquisitionUnstake(a, *)      reverts
```
`Transmuter.assignBadDebt` still proceeds (slashes are not
withdrawals).

**Affected functions.** Per `AUTONOMOUS_COLLATERAL.md` §2 lines 116-120.

**Invariant predicate.**
`TR_onboarding_exit_gated`, `DI_bad_debt_freezes_withdrawals`,
`COL_autonomous_windows_in_future_when_created`.

**Quint module.** `quint/solidity_lift/onboarding_window.qnt`.

### 3.3 §3 — Borrow cap during onboarding

**Predicate.**
```
∀ asset a, ∀ t < onboarding_window_end[a],
∀ Cdp.IncreaseDebt(a, amount):
    total_borrowed_against(a) + amount  ≤  lent_into_tranche(a)
```

**Affected functions.** `Cdp.IncreaseDebt`.

**Quint module.** `quint/solidity_lift/onboarding_borrow_cap.qnt`.

### 3.4 §4 — Averaged rate-induction

**Predicate.**
```
induced_rate(a) = (disco_ratio(a) + lending_pool_ratio(a)) / 2
induced_rate(a) ≤ MembraneConstants.MAX_INTEREST_RATE_BPS
              ∧ ≤ MembraneConstants.MAX_COMPARATIVE_RATE
```

**Affected functions.** `Cdp` base interest rate per asset; LTV inputs
to `currentMaxLTV(a)`; cross-asset spread accruals.

**Invariant predicate.** `DBT_interest_rate_capped`,
`DBT_borrow_limit_pct_capped`.

**Quint module.** `quint/solidity_lift/rate_induction.qnt`.

### 3.5 §5 — Empty-lender excess-yield routing

**Predicate.**
```
if lenders_for(a) == 0:
    disco_take += lender_share_of_revenue(a)
else:
    distribute lender_share normally
```

**Affected functions.** `RevenueDistributor.distribute(a)`.

**Quint module.** `quint/solidity_lift/empty_lender_routing.qnt`.

### 3.6 §6 — Bad-debt waterfall cross-cutting

See §2.6 above.

### 3.7 §7 — Permissionless onboarding via V3 oracle (Stream 1 LANDED)

**Status:** Code shipped (`audit/STREAM1-ONBOARDING.md`,
`audit/STREAM1-O1AB.md`).
**1464/1464** tests passing; `forge build` clean. Phases O.1.A and
O.1.B are now **landed**; O.1.C-revisit-if-needed is the only remaining
tracked item.

**Determinism rule.** Zero caller-controlled parameters. Inputs allowed:
asset address, `block.timestamp`, V3 factory address
(`LtvDisco.v3Factory`), V3 pool state, quote-token set
(`LtvDisco.quoteTokens` — USDC / USDT / WETH).

**Oracle selection — vote-driven top-5 with median TWAP.**

```
on first Disco deposit for unknown asset:
  bootstrapAssetIfNeeded(asset)
    enumerate routes via V3PoolSelector.enumerateCandidateRoutes
    pick highest-averaged-TVL initial active route
    startingLtv = projectedStartingLtv(asset)          // ≤ 4e17 (40 %)
    Collateral.maybeOnboard(asset, route, startingLtv, windowEnd)

post-bootstrap, anyone can:
  proposeRoute(asset, route)             // 2-hop max
  voteRoute(asset, routeIdx, weight)     // weight ≤ Disco stake in asset's slot
  unvoteRoute(asset, routeIdx, weight)

every vote triggers _recomputeActiveSet → Oracle.setRouteOracle(top 5)
price = Oracle.getMedianRoutePrice(asset) = median TWAP across 5 routes
```

**Locked parameters.**

| Setting | Value | Source |
|---|---|---|
| Vote weight | Disco stake in asset's slot only | `LtvDisco.voteRoute:L2226` |
| Top-N | 5 | `LtvDisco.activeRouteIndices: uint256[5]` |
| Recompute trigger | Every vote / unvote / propose | `_recomputeActiveSet:L2290` |
| Hops | 2 max | `proposeRoute:L2208` |
| Min TWAP | 1 hour | `Oracle.MIN_TWAP_SECS = 3600` |
| Starting-LTV cap | 40 % | `MembraneConstants.MAX_STARTING_LTV = 4e17` |
| Bootstrap-LTV source | Disco peer-ranked TVL × volInverse | `projectedStartingLtv:L2569` (O.1.A — full peer-ranking algorithm) |
| Score function | `bestTvl × volInverse / 1e18` (O.1.A) | `LtvDisco._scoreAsset:L2467` |
| Peer enumeration | onboarded-and-out-of-window assets (excludes new) | `Collateral.peersForOnboarding:L272` |
| Genesis votability flip (O.1.B) | Owner forwards `markGenesisAssetsVotable` → `markAssetsBootstrapped` | `Collateral.sol:314`, `LtvDisco.sol:2638` |
| Median safety | 3-of-5 collusion required to move median | `Oracle.getMedianRoutePrice:L831` |
| Median resilience (O.1.B) | Single-route revert ⇒ survivor median; all-routes-fail ⇒ legacy fallback | `Oracle._tryMedian:L428`, `getMedianRoutePrice:L831` |
| Deviation anchor (O.1.B) | `lastGoodMedian` gate (`maxDeviationPct`) — excessive drift falls through to legacy | `Oracle.getPrice:L378-388`, `commitMedianPrice:L861` |
| Unified cascade tail (O.1.B) | `UnknownAsset` (unconfigured) vs `PriceUnavailable` (transient) | `Oracle.getPrice:L416-419` |

**Affected functions (LANDED).** `Collateral.maybeOnboard` (replaces
`addAssetAutonomous`, **onlyLtvDisco**, idempotent),
`Collateral.peersForOnboarding` (Phase O.1.A peer enumeration),
`Collateral.markGenesisAssetsVotable` (Phase O.1.B owner-only genesis flip),
`LtvDisco.bootstrapAssetIfNeeded` / `_bootstrapAsset`,
`LtvDisco.proposeRoute` / `voteRoute` / `unvoteRoute` /
`_recomputeActiveSet` / `projectedStartingLtv` (rewritten in O.1.A),
`LtvDisco._scoreAsset` (O.1.A — peer-ranking scoring function),
`LtvDisco.markAssetsBootstrapped` (O.1.B — Collateral-only votability flip),
`LtvDisco.oracleSyncDiverged` / `pokeOracleSync` (O.1.C),
`Oracle.setRouteOracle` / `getMedianRoutePrice` (resilient — survivor median),
`Oracle.getPrice` (unified cascade — median → legacy → UnknownAsset / PriceUnavailable),
`Oracle._tryMedian` (catches `NoRouteSurvivors` for fall-through),
`Oracle.lastGoodMedian` / `lastGoodMedianAt` / `commitMedianPrice` (O.1.B deviation anchor),
`Transmuter.enterVault` (calls `bootstrapAssetIfNeeded`),
new libraries: `V3PoolSelector` (with `routeVolProxy` for O.1.A scoring),
`DecimalNormalizer`.

**Invariant predicates** (Quint module
`quint/solidity_lift/onboarding_oracle_voting.qnt`):
`inv_route_max_2_hops`, `inv_active_size_bounded`,
`inv_active_sorted_by_votes`, `inv_only_disco_stakers_vote`,
`inv_vote_weight_bounded_by_stake`, `inv_median_well_defined`.

**Three Stream 1 deferrals (tracked in `audit/STREAM1-ONBOARDING.md`,
`audit/STREAM1-O1AB.md`).**

1. **`projectedStartingLtv` peer-weighting math — COMPLETE (Phase O.1.A).**
   Pin at `MAX_STARTING_LTV` removed. Peer-ranking algorithm shipped:
   `_scoreAsset(asset) = bestTvl × volInverse / 1e18`; rank against
   `Collateral.peersForOnboarding` (onboarded-and-out-of-window peers);
   `result = (rank × 1e18 / |peers|) × MAX_STARTING_LTV / 1e18`.
   Edge cases: `|peers| == 0 ⇒ MAX_STARTING_LTV / 2`; unscoreable
   asset ⇒ `0`. Tests: `test/Stream1/StartingLtv.t.sol`
   (`ProjectedStartingLtvPeerRankedTest`).
2. **Unified price path — COMPLETE (Phase O.1.B).**
   `Oracle.getPrice` now runs the median → legacy 2-tier → `UnknownAsset`
   / `PriceUnavailable` cascade. The median path is resilient
   (`NoRouteSurvivors` is caught by `_tryMedian` and triggers
   fall-through). A new `lastGoodMedian` anchor — advanced by the
   permissionless `commitMedianPrice` — gates against excessive median
   drift. Genesis assets graduate via `Collateral.markGenesisAssetsVotable
   → LtvDisco.markAssetsBootstrapped`. Tests:
   `test/Stream1/UnifiedPricePath.t.sol`.
3. **Oracle-sync silent-divergence risk — COMPLETE (Phase O.1.C).**
   Emits `OracleRouteSyncFailed(asset, count)`, sets
   `oracleSyncDiverged[asset]`, emits `OracleRouteSyncRecovered`
   on next success. `pokeOracleSync(asset)` permissionless retry
   re-pushes the active set. Tests in `test/Stream1/RouteVoting.t.sol`.
   **Pending revisit-if-needed:** operational signal review may surface
   a need for additional event surface; revisit per monitoring.

### 3.8 §8 — Capital-at-risk parameter governance

**Param classification** (per `AUTONOMOUS_COLLATERAL.md` §8 table
lines 314-319):

```
P_const   = { MAX_LTV_HARD_CAP, MIN_UNSTAKING_PERIOD_S, MIN_TWAP_SECS,
              MAX_INTEREST_RATE_BPS, MAX_COMPARATIVE_RATE, MAX_USAGE_FEE,
              MAX_REVDIST_PERCENTAGE, MAX_MAX_MGT_FEE, MAX_LIQ_FEE,
              MAX_AFFILIATE_FEE, MAX_PRICE_DEVIATION_PCT,
              MAX_DAILY_BORROW_PCT, MIN_SWITCHING_PERIOD_S,
              MAX_ORACLE_STALENESS_S, DAILY_WINDOW_S, … }
              defined in contracts/lib/Constants.sol

P_carg    = { per-asset max_ltv (within MAX_LTV_HARD_CAP),
              per-asset liq_fee (within MAX_LIQ_FEE),
              swappable peripheral contract addresses
              (Oracle routes, etc.), any future param requiring
              evolution within a hard cap }
              gated by capital-at-risk vote with weight =
              sqrt(usdValueAtRisk(holder) × timeStaked), where
              usdValueAtRisk(holder) = transmuterTvlUSD(holder)
                                     + ltvDiscoTvlUSD(holder);
              14 d + 2 d timelock per MembraneAccessControl.

P_control = { currentMaxLTV(a), induced_rate(a),
              senior_haircut_claim[a], deposit_loss_index[a],
              currentAdaptiveRate[a], borrowWindow.minted_in_window,
              creditPrice(t)              (continuous CPC) }
              computed from on-chain state; no vote, no admin.

P_owner   = ∅                              (post Phase O Stream 3)
```

**Vote-weight formula.** The `P_carg` vote weight is computed in USD
value at risk, not token counts:

```
voteWeight(holder) = sqrt(usdValueAtRisk(holder) × timeStaked)

usdValueAtRisk(holder) =
    transmuterTvlUSD(holder)   // sum of holder's tranche stake
                               // (all junior/senior, all assets),
                               // USD-valued via on-chain oracle
  + ltvDiscoTvlUSD(holder)     // sum of holder's LtvDisco deposits,
                               // USD-valued via on-chain oracle
```

**On-chain oracle valuation.** Both TVL terms are read via on-chain
oracle calls against the voter's currently-locked positions in the
Transmuter and LtvDisco contracts. The same Oracle routes used for
collateral pricing supply the USD valuation; token-price moves
propagate directly into vote weight in real time.

**Sybil-resistance.** The only path to vote weight is to commit real
value to Transmuter or LtvDisco — both of which are post-mint locked
capital at real protocol risk (CDT depeg / bad-debt absorption in
Transmuter; slot-level liquidation shortfall in LtvDisco). Raw CDT
balance is rejected as a vote base because CDT is self-mintable by
any collateral holder, making weight purchase free. Raw MBRN balance
is rejected because it would entrench pre-launch acquisition cohorts
whose tokens carry no current protocol risk. The Transmuter-TVL +
Disco-TVL base requires capital that is simultaneously locked,
USD-valued, and exposed to protocol loss.

**Decisions governed by `P_carg` capital-at-risk votes:**
- Per-asset LTV, within `MAX_LTV_HARD_CAP` (already governed via
  Disco slot allocation per Stream 1).
- Per-asset liquidation fee, within `MAX_LIQ_FEE`.
- Swappable peripheral contract addresses — Oracle routes (§3.7),
  and any other peripheral whose swap surface is exposed to capital-
  at-risk voters by design.
- Any future param introduced that needs evolution within a
  pre-declared hard cap.

**Decisions explicitly NOT subject to `P_carg` votes** (per the
frozen-core model — §4):
- Hard caps in `contracts/lib/Constants.sol` (the `P_const` class).
  No vote can raise `MAX_LTV_HARD_CAP`, `MAX_LIQ_FEE`,
  `MIN_UNSTAKING_PERIOD_S`, etc.
- Cross-organ wiring — frozen at `initialize(...)` and locked by
  `renounceOwnership()` (Phase O Stream 3.A).
- The bytecode of any deployed contract. Code evolution happens by
  the iOS-akin opt-in migration to a fresh deployment (§4), not by
  vote.

**iOS-akin upgrade path.** See §4 below.

**Affected functions.** Every `setX` on every contract — see §4.

**Invariant predicate.**
`*_no_unilateral_capital_loss_path` (per organ).

---

## 4. Frozen core + extension surface

The protocol substrate (the 17 stateful organs) is deployed once and
frozen forever; new product surfaces ship as **third-party extension
contracts** built against the protocol's stable public mutator + view
surface. This is the Bitcoin "frozen L1 + L2 innovation" model — and
it replaces an earlier draft of this section that proposed an iOS-
akin opt-in migration mechanism with a `VersionRegistry`. That model
is gone; the four substream pieces that remain are:

1. **Stream 3.A — one-shot `initialize` cross-organ wiring + irrevocable
   renounce** (described in §4.1 below). Cross-organ pointers are
   set once, then the owner role is dropped. The protocol graph is
   permanent.
2. **Stream 3.D — autonomous circuit breakers** (replaces manual
   `setBasketFrozen` / similar; described in §4.2 below). No human
   can pause the protocol.
3. **Extension surface** — every per-user state mapping has a public
   getter; every user mutator is callable by either the user or a
   contract acting on the user's behalf with the user's ERC20
   approvals. Catalogued in `AUTONOMOUS_COLLATERAL.md` §10.
4. **No version registry, no `migrateFromV`** — deleted under the
   frozen-core pivot. There is no in-protocol upgrade. To deploy a
   new protocol substrate, a fresh tuple of organs is deployed and
   users opt in by withdrawing from the old deployment and depositing
   into the new one (the old deployment keeps running indefinitely).

### 4.1 One-shot `initialize` cross-organ wiring (Phase O Stream 3.A — LANDED)

Every cross-organ address setter is folded into a single owner-only
`initialize(...)` external per contract. The legacy per-sibling
`setX(address)` setters are deleted.

```solidity
// Before (pre Stream 3.A)
function setRevenueDistributor(address a) external onlyOwner { ... }
function setLtvDisco(address a) external onlyOwner { ... }
function setTransmuter(address j, address s) external onlyOwner { ... }
function setOracle(address a) external onlyOwner { ... }
function setLiquidationEngine(address a) external onlyOwner { ... }
function setAuctionContract(address a) external onlyOwner { ... }

// After (Phase O Stream 3.A — LANDED 2026-05-11)
function initialize(
    address auction,
    address liquidationEngine_,
    address ltvDisco_,
    address oracle_,
    address revenueDistributor_,
    address transmuterJunior_,
    address transmuterSenior_
) external onlyOwner {
    if (_initialized) revert AlreadyInitialized();
    // ... validate critical addresses, assign all state ...
    _initialized = true;
    emit Initialized(msg.sender);
}
```

After `initialize(...)` flips `_initialized = true`, the deployment
script calls `renounceOwnership()` (which is `onlyOwner whenInitialized`).
At that point `owner = address(0)` and every `onlyOwner` path reverts
`NotOwner`. The protocol graph is frozen.

**Owner is renounced, never transferred.** The end-state is
`owner == address(0)`, not `owner == governanceContract`. There is no
handoff to a DAO, timelock, or multisig. Any doc, comment, or runbook
step describing an ownership *transfer* to governance is stale.

**The timelock dies with the owner — this is intended.**
`requestConfigChange` and `cancelConfigChange` are both `onlyOwner`
(`AccessControl.sol:205`, `:225`). Once the owner slot is zeroed, **no
new timelocked config change can ever be opened on any organ**, so every
field reachable only through `_applyConfigChange` is permanently frozen
at its renounce-time value. The 14d+2d timelock is therefore a
**launch-window tuning instrument, not an ongoing governance mechanism**.

This satisfies rather than violates the project rule that nothing may be
owner-gated outside launch: the owner gate on `requestConfigChange` is
precisely what guarantees the path cannot outlive launch. Widening it to
`onlyOwnerOrGovernance` would violate that rule by minting a permanent
admin parameter path. Parameters that must keep moving after launch are
**capital-aware** — LtvDisco, the adaptive-rate controller, and cap
controllers respond to protocol state, with no admin in the loop.

Two operational consequences for the launch runbook (see
`script/DeployFullSystem.s.sol` items F/G):
1. Any field whose launch value must differ from its constructor default
   must complete a full request → 14d → execute cycle **before** renounce.
   Budget ≥16 days between wiring and renounce when that applies.
2. A request still pending at renounce survives it. `executeConfigChange`
   is permissionless, so anyone can land it inside its 2-day window, and
   `cancelConfigChange` is gone — it can no longer be stopped. Verify the
   pending set is empty before renouncing.

**What survives renounce.** Only the hand-written `onlyGovernance`
functions, and they are deliberately circuit-breaker shaped rather than
parameter-setting: `Oracle.setFallbackPrice` / `resetCircuitBreaker` /
`forceClearFallback` / `setMinQuoteLiqUsd`, `Debt.tripCircuitBreaker`,
`LtvDisco.setRouteHealthGate`, `PointsSystem.pauseRedemptions`,
`Cdp.setCreditPrice` (`onlyOwnerOrGovernance`, so gov-only after
renounce), plus `updateGovernance` (governance rotates itself). Note that
`_govOrTimelock` — the predicate that would grant governance a *generic*
immediate bypass of the timelock — has **no callsite anywhere in
`contracts/`**; it is retained only for Quint parity. Governance cannot
move a timelocked field.

**Cross-organ wiring inventory (Phase O Stream 3.A) — complete:**
17 contracts refactored, 33 cross-organ `setX(address)` setters
deleted, replaced by a single per-contract `initialize(...)`. Per-asset
onboarding setters (`setAssetToken`, `setFeeAssetToken`,
`setCollateralToken`) remain as Category B work for Stream 3.B.
**Category C parameter overrides + Category E circuit-breaker freezes
landed in Phase O Stream 3.D (2026-05-12) — see §4.7.** Examples now
deleted from the codebase: `Cdp.setBasketFrozen`,
`Cdp.setLentIntoTrancheValue`, `Cdp.setLentIntoTrancheView`,
`Cdp.setCpcTargetCreditPrice`, `SystemDiscounts.setStaticDiscount`,
`Acquisition.setMbrnClaimAmount`, `LiqQueue.updateConfig`,
`RevenueDistributor.setLendersFor`,
`RevenueDistributor.setRevenueDispersalWindow`.

**Init args policy.** Critical addresses (oracle, liquidation engine,
revenue distributor, CDP — the contracts whose absence makes the
parent unusable) are REQUIRED non-zero. Optional siblings (transmuter,
ltvDisco, auction, points-system, emissions-voting oracle) accept
`address(0)` so deployment scripts and tests can stand up partial
graphs that silently no-op the corresponding integration. Each
`initialize` documents required vs optional in NatSpec.

**One-shot guarantee.** `initialize` reverts `AlreadyInitialized` on
second call; `renounceOwnership` reverts `NotInitialized` if called
before `initialize`. These two predicates jointly enforce: the graph
is wired exactly once, and ownership is dropped only after wiring is
sealed.

### 4.2 The 79 owner-gated functions — classification

Per `audit/PHASE-N-TRACK-AGGREGATE.md` line 78 ("79 owner-gated
functions"), the current inventory (90 callsites as of 2026-05-11
grep) decomposes into five categories:

**Category A — cross-organ wiring → one-shot `initialize` (Phase O
Stream 3.A — COMPLETE).** All 33 cross-organ setters folded into 17
per-contract `initialize(...)` externals. Examples (now deleted from
the codebase): `Cdp.setRevenueDistributor`, `Cdp.setLtvDisco`,
`Cdp.setTransmuter`, `Cdp.setOracle`, `Cdp.setLiquidationEngine`,
`Cdp.setAuctionContract`, `Auction.setCdpShortfallHandler`,
`Auction.setLtvDiscoSink`, `Auction.setLtvDiscoContract`,
`Auction.setRevenueRouter`, `Auction.setDebtBurnSite`,
`Acquisition.setTransmuter`, `Acquisition.setLtvDisco`,
`Debt.setAuction`, `Debt.setRevenueDistributor`,
`LtvDisco.set{Cdp,Auction,Acquisition}Contract`,
`LtvDisco.setRevenueDistributor`,
`LtvDisco.set{Emissions,LiquidationEngine,PointsSystem}Contract`,
`LtvDisco.set{Oracle,Collateral,V3Factory,Weth,QuoteTokens}Stream1`,
`Transmuter.setLtvDiscoStream1`, `Collateral.setLtvDiscoContract`,
`Collateral.setDiscoOracle`, `Oracle.setLtvDiscoContract`,
`RevenueDistributor.setCdpContract`, `RevenueDistributor.setTransmuter`,
`RevenueDistributor.setDiscoExcessYield`,
`Staking.setRevenueDistributor`, `Governance.setStakingContract`,
`Vesting.set{Neutron,Staking,Governance}{Proxy,Contract}`,
`LiquidationEngine.set{LiqQueue,DebtAuction,BadDebtSink,
TransmuterAssign,PositionView,FeeExtractor,ProtocolFeeRecipient}`,
`LiqQueue.setPositionsContract`, `SystemDiscounts.setStaking`.
Each contract's `initialize` is guarded by `_initialized` and emits
`Initialized(msg.sender)`. Post-init, the deploy script calls
`renounceOwnership()` (which itself requires `_initialized == true`).

**Category B — asset/oracle registrations → autonomous.** Examples:
`Collateral.addAssetAtInstantiate`, `Collateral.addAssetAutonomous`
(replaced by V3-pool path per §3.7), `Cdp.setAssetToken`,
`Cdp.registerSupplyCap`, `Auction.setFeeAssetToken`,
`Oracle.registerAsset`, `TwalOracle.registerAsset`. Migration: trigger
on capital-at-risk deposit, or move to constructor for genesis assets.

**Category C — parameter overrides → control systems / constants
(Phase O Stream 3.D — COMPLETE 2026-05-12).** Examples deleted:
`Cdp.setCpcTargetCreditPrice` → `Cdp.CPC_TARGET_CREDIT_PRICE`
constant pinned to `MembraneConstants.DECIMAL_FRACTIONAL`
(`contracts/Cdp.sol:113`);
`RevenueDistributor.setRevenueDispersalWindow` + the underlying
storage slot → `MembraneConstants.REVENUE_DISPERSAL_WINDOW_S = 1 day`
(`contracts/lib/Constants.sol`); the constructor `windowS` argument
on `RevenueDistributor` was removed at the same time.
`SystemDiscounts.setStaticDiscount` + the per-user `staticDiscounts`
mapping → deleted (`contracts/SystemDiscounts.sol`).
`RevenueDistributor.setLendersFor` → autonomous view
`lendersFor(asset)` reading the wired `ILenderCountSource lendingPool`
(`contracts/RevenueDistributor.sol:774`).
`Cdp.setLentIntoTrancheValue` / `Cdp.setLentIntoTrancheView` →
autonomous view via `ITransmuterTrancheView.trancheTotalStaked` on
the wired Transmuter (`contracts/Cdp.sol:_lentIntoTranche`).
`Acquisition.setMbrnClaimAmount` → deleted; the field is now
autonomous-only.
The CPC oracle path remains (`Cdp.setCreditPrice` is still owner
gated; tracked as `TODO(cdp-rates-cpc-oracle)`); the `Collateral`
max_ltv arm is governed inside hard caps and remains on the
timelocked path.

**Category D — allowlists → constructor.** Examples:
`Transmuter.allowlist` setters, `Staking.fee-source allowlist`.
Migration: list seeded once at construction. `LiqQueue.updateConfig`
(a monolithic owner-set on queue config) was deleted in Phase O
Stream 3.D (`contracts/LiqQueue.sol`); field-level updates remain
available via the timelocked `_applyConfigChange` path.
`PointsSystem`'s four source-registry allowlists (owner-gated
`setXxxSource` toggles) moved out of this category entirely per owner
ruling 2026-08-19: the rewritten `PointsSystem.sol` has no allowlist
and no owner at all — its two wired peers (`cdp`, `ltvDisco`) are set
once via a deployer-gated one-shot `initialize`, i.e. the Category A
shape (`PointsSystem.sol:274-284`; `specs/verbose/03-auxiliary-economic.md`
§6.5).

**Category E — circuit-breaker freezes → autonomous (Phase O
Stream 3.D — COMPLETE 2026-05-12).** Examples deleted:
`Cdp.setBasketFrozen` → autonomous flag
`basketFrozenAutonomous` flipped only by
`_tryAutonomousFreezeFromInvariantBreach` /
`triggerAutonomousFreeze`, cleared via the permissionless
`tryClearBasketFreeze` (`contracts/Cdp.sol`). The freeze-timer
accounting + 1-hour post-unfreeze liquidation grace are preserved.
Regression tests: **NO REGRESSION TEST (named)** — the
`test_AutonomousFreeze_*` regression tests were deleted as part of
the Stream 3.D revert (see `test/Cdp.t.sol:1341-1347`). Invariant
breaches now revert the current transaction directly via
`_assertCollateralRateAlignment`; coverage is provided by
`test/Cdp.t.sol::test_View_PendingRevenue_FromDebtBasket` and the
runtime `_checkInvariants` wiring exercised across the Cdp suite.
`Debt.tripCircuitBreaker` and `Oracle` breaker reset remain pending
classification — tracked outside this stream.

This classification is the work program for Phase O Stream 3.

---

## 5. Runtime invariant catalog

Source of truth: `contracts/invariants/Invariants.sol:InvariantId`.
The enum is the canonical ID space; new invariants append only, never
re-order. Total: 184 invariants across 14 organs as of 2026-05-11
(per the `_SENTINEL_END` index).

Each library lives at `contracts/invariants/<Organ>Invariants.sol`.
Each entry below is keyed `<ORGAN_ID>` ↔ predicate library function ↔
cost class ↔ wiring status ↔ cross-references.

### 5.1 Cost classes

```
cheap     := ≤ a few SLOADs, no unbounded iteration; safe to revert at
             runtime on every state-changing external.
expensive := full state replay (e.g. accrued-interest formula); kept
             test-only.
ghost     := iterates a mapping / list; preserved structurally at the
             write site; kept test-only.
structural:= encoded by the contract's call graph (e.g. "only Positions
             contract calls Liquidate"); witnessed by the auth gate.
```

### 5.2 Wiring policy

From `audit/PHASE-N1-INVARIANTS.md`:

> "Cheap predicates (≤ a few SLOADs, no unbounded iteration) revert
> with a named `InvariantViolation_*` custom error on failure.
> Expensive and ghost predicates remain test-only per the PHASE-N1
> budget."

The most expensive `_checkInvariants()` is `Debt`'s at 9 SLOADs;
`Auction`'s at 7 SLOADs; rest at 3-5.

### 5.3 Per-organ tables (selected; full table per
`audit/PHASE-N1-INVARIANTS.md`)

#### CDP (14 invariants)

| ID | Predicate | Cost | Wired? | Cross-ref |
|---|---|---|---|---|
| `CDP_position_solvent_before_mint` | `CdpInvariants.positionSolventBeforeMint` | cheap | yes | INV-2 |
| `CDP_credit_minted_nonneg` | `CdpInvariants.creditMintedNonneg` | cheap | yes | INV-2 |
| `CDP_pending_revenue_nonneg` | — | cheap | yes | — |
| `CDP_pending_bad_debt_nonneg` | — | cheap | yes | INV-3 |
| `CDP_max_positions_per_user` | — | structural | yes | — |
| `CDP_affiliate_limit` | — | cheap | yes | — |
| `CDP_affiliate_fees_capped` | — | cheap | yes | INV-7 |
| `CDP_liq_fee_capped` | — | cheap | yes | INV-7 |
| `CDP_max_ltv_capped` | — | cheap | yes | INV-4 |
| `CDP_position_debt_at_minimum_or_zero` | — | cheap | yes | — |
| `CDP_supply_caps_respected` | — | cheap | yes | — |
| `CDP_liquidation_stats_capped` | — | cheap | yes | — |
| `CDP_owner_governance_distinct` | — | structural | yes | INV-1 |
| `CDP_no_unilateral_capital_loss_path` | composite | structural | yes | INV-1 |

#### Bad-debt waterfall predicates (cross-cutting)

| ID | Site | Cost | Wired? | Source |
|---|---|---|---|---|
| MBRN sale hard cap | `LtvDisco._applyDepositSlash` | cheap | yes | `BAD_DEBT_WATERFALL.md` §2.2 |
| `deposit_loss_index ≤ 1.0` | `LtvDisco` storage write | cheap | yes | §2.2 |
| `cdt_fulfilled ≤ cdt_bad_debt` | `Auction.fulfillBadDebt` clamp | cheap | yes | §2.3 |
| `senior_haircut_claim` monotone decreasing | `Transmuter.refillSeniorClaim` | structural | yes | §5 |
| `AU_no_cdt_in_fee_auctions` | `Auction.startAuction` | cheap | yes | INV-7 |
| `AU_mbrn_sale_summed_consistent` | `Auction` per-fill | cheap | yes | INV-3 |

#### LiqQueue (15 invariants)

Wired predicates per `audit/PHASE-N1-INVARIANTS.md` §1.

#### Auction (9)
#### LtvDisco (22)
#### Transmuter (27)
#### Acquisition (10)
#### Debt (7)
#### Staking (9)
#### Vesting (6)
#### RevenueDistributor (8)
#### LiquidationEngine (10)
#### Collateral (7)
#### Governance (11)
#### PointsSystem (5 — structural register)

Per-contract spec files (`specs/verbose/01-cdp.md` etc.) enumerate the
full per-organ table, including the predicate library file:line, the
write-site that motivates the property, and the test that exercises it.

---

## 6. Reentrancy taxonomy

### 6.1 The Phase N.0 discipline

From `audit/PHASE-N0-REENTRANCY.md`:

> "nonReentrant is applied to every external/public state-changing
> function except (a) pure single-slot setters with no external call
> and (b) intra-protocol callbacks gated by `onlyX` (CDP, Auction,
> Engine, RevenueDistributor, Acquisition, etc.) where the auth
> modifier already prevents reentrancy by external attackers and adding
> a guard would deadlock the cross-organ cascade."

### 6.2 Counts

- 172 mutating externals total across 17 contracts.
- 121 received `nonReentrant` in the Phase N.0 sweep.
- 16 intra-protocol callbacks documented with canonical comments.
- 8 contracts added `ReentrancyGuard` inheritance + import.
- 0 deadlocks observed; 0 test regressions.

### 6.3 Cascade-callback pairs

The 9-step liquidation cascade and the 5-step bad-debt waterfall
traverse a graph of cross-organ callbacks. Each pair is gated by an
`onlyX` modifier where `X` is a fixed protocol contract; the
`nonReentrant` guard is intentionally omitted to avoid deadlock.

Per `audit/PHASE-N0-REENTRANCY.md` lines 54-69:

| Callback | Auth gate | Rationale |
|---|---|---|
| `Cdp.recordPendingBadDebt` | `onlyEngine` | LiquidationEngine ⟶ CDP; cascade entry |
| `Debt.recordAccruedInterest` | `onlyCdp` | CDP ⟶ Debt; per-position interest booking on accrual |
| `Debt.mintBorrow` | `onlyCdp` | CDP ⟶ Debt; mint flow |
| `Debt.settleRevenue` | `onlyCdp` | CDP ⟶ Debt; ledger draw-down when a repayment's interest slice is collected/written off (replaces deleted `takeRevenue`) |
| `LtvDisco.depositOnBehalf` | `NotAcquisition` | Acquisition ⟶ Disco |
| `LtvDisco.addRevenue` | `NotRevenueDistributor` | RevDist ⟶ Disco |
| `LtvDisco.addBadDebt` | `NotCdp` | CDP ⟶ Disco (cascade step 2 entry) |
| `LtvDisco.queueAuction` | `NotCdp` | CDP ⟶ Disco; auction reservation |
| `LtvDisco.sendMBRNForSale` | `NotAuction` | Auction ⟶ Disco; per-fill slash |
| `LtvDisco.clearBadDebtFreeze` | `NotAuction` | Auction ⟶ Disco; termination |
| `RevenueDistributor.toggleBadDebtFulfillment` | `onlyCdp` | CDP ⟶ RevDist |
| `Staking.depositFee` | `NotFeeSource` allowlist | revenue producers ⟶ Staking |
| `PointsSystem.onDebtAction` | `NotCdp` (immutable, one-shot) | CDP ⟶ PointsSystem; borrower-class volatility-window hook (`repay`, both `increaseDebt` overloads) |
| ~~`PointsSystem.awardManagerFee`~~ | **DELETED** — removed from the contract AND `IPointsAwardable` (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 — per-user manager machinery removed from the base organs; RiskManager class now accrues only via `awardCuratorFee` + RiskManager-class affiliate legs) | — |
| `PointsSystem.awardLenderRevenue` | `msg.sender ∈ {ltvDisco, transmuter}` (both immutable, one-shot) | LtvDisco ⟶ PointsSystem (depositor revenue) or Transmuter ⟶ PointsSystem (realized appreciation, POINTS ONLY); Lender-class weight |
| `PointsSystem.awardAffiliateFee` | `NotAffiliateSource` (`msg.sender ∈ {ltvDisco, cdp, transmuter}`, immutable, one-shot) **or** `curatorRegistry.isListed(msg.sender)` | LtvDisco / CDP / Transmuter ⟶ PointsSystem (each an immutable peer), or any listed VenueVault ⟶ PointsSystem; caller-specified class weight |
| `PointsSystem.awardCuratorFee` | `NotListedVault` (`curatorRegistry.isListed(msg.sender)`) | VenueVault ⟶ PointsSystem; RiskManager-class weight |
| `PointsSystem.sacrificeRatioWad` (view, owner design 2026-08-20) | none — open read | LtvDisco / Cdp / Transmuter / any listed VenueVault ⟶ PointsSystem; every fee-backed payer reads its payee's election in the SAME call that both moves the fee and awards points (`03-auxiliary-economic.md` §6.4bis) |

Reworked 2026-08-19 (owner ruling): the prior four-allowlist auth model
(`awardManagementPoints` / `awardAffiliateFee` / `awardManagerFee` /
`awardActionPoints`, each gated by its own `mapping(address => bool)`)
is deleted. `awardManagementPoints` and `awardActionPoints` have no
successor — the borrower class is now driven by `onDebtAction`, a new
CDP⟶PointsSystem hook. **`awardAffiliateFee` DOES have a successor**
(superseding an earlier 2026-08-19 draft ruling that dropped it
entirely): it now takes an explicit `Class class_` parameter and
accrues weight in the class of the actor whose activity generated the
fee — `LtvDisco.sol` STEP 3 pays the affiliate split in CDT exactly as
before and now also passes `Class.Lender`. A new `awardCuratorFee` hook
was added the same day (curator layer, RiskManager class), gated on
`curatorRegistry.isListed(msg.sender)` rather than a single immutable
peer, since the caller set (listed vaults) is open-ended by design.

**Widened again 2026-08-20** (owner ruling, "no dormant flows:
affiliates paid & pointed for borrowing, lending and risk management"):
the `cdp` peer in `awardAffiliateFee`'s auth check went from
authorized-but-unused to a LIVE call site (`Cdp.forwardInterestRevenue`'s
interest-carve, `Class.Borrower`); `transmuter` was ADDED as a fourth
immutable peer, both for `awardLenderRevenue` (realized tranche
appreciation, POINTS ONLY — no CDT moves on this call) and
`awardAffiliateFee` (`Class.Lender`); and `awardAffiliateFee` gained
the SAME `curatorRegistry.isListed` OR-branch `awardCuratorFee` already
used, so a listed `VenueVault` can report its own curator's affiliate
cut (`Class.RiskManager`) without a fifth immutable peer. Every hook is
one-shot-wired via `initialize` (now 5-arg — `transmuter` added) rather
than a toggleable allowlist. See
`specs/verbose/03-auxiliary-economic.md` §6.2, §6.2bis, §6.3, §9.5.

Additionally, some cross-contract callbacks (e.g.,
`Transmuter.absorbFromJunior` with `onlyCdp + nonReentrant`,
`Transmuter.refillSeniorClaim` with `onlyRevenueDistributor +
nonReentrant`) retain `nonReentrant` for additional CEI hardening at
the receiving contract. This does **not** deadlock because OZ
`ReentrancyGuard` uses a per-contract `_status` slot. The user's
"deadlock" rule is interpreted conservatively but the existing guards
that test green are kept in place.

### 6.4 The two large intra-protocol flows

**Bad-debt waterfall (5 steps; cascading + async).**

```
Cdp._absorbBadDebt
  → RevenueDistributor.absorbFromReserve            [onlyCdp]
  → LtvDisco.queueAuction                            [NotCdp]
      → Auction.startMBRNSale                        [onlyLtvDisco]
        → ... user calls buySuppliedMBRN ...         (async, nonReentrant)
          → LtvDisco.sendMBRNForSale                 [NotAuction]
          → Debt.burnAgainstBadDebt                  (CDT burn)
        → Auction._terminateAsset
          → LtvDisco.clearBadDebtFreeze              [NotAuction]
          → Cdp.handleAuctionShortfall               [onlyLtvDisco]
  → Transmuter.absorbFromJunior                      [onlyCdp + nonReentrant]
  → Transmuter.absorbFromSenior                      [onlyCdp + nonReentrant]
                                                       (records haircut + epoch bump)
  → (later) RevenueDistributor.distribute(a)
      → Transmuter.refillSeniorClaim                 [onlyRevenueDistributor + nonReentrant]
```

**9-step liquidation cascade.** Documented in
`audit/M2-Auction-LE-LiqQueue-RevDist-Staking-Oracle-parity-recheck.md`
and `quint/organs/liquidation_engine.qnt`. Step order: 1 (initiate) →
2 (debt-mark) → 9 (fee cap + capture) → 3 (LiqQueue transfer) → 4
(LiqQueue execute) → 5 (sell-wall) → 6 (close-position) → 7 (sell
collateral) → 8 (deployable venue). Each step is `onlyX`-gated to its
predecessor.

---

## 7. The verification stack

### 7.1 Today's stack

| Tool | Scope | What it proves | Pin |
|---|---|---|---|
| Quint typecheck | Every `.qnt` module under `specs/quint/` | Module wellformedness | latest |
| Quint random fuzz | Per-organ, ≥ 10 000 samples × ≥ 100 steps | Invariant holds on random walk | latest |
| Apalache symbolic | Per-organ at length 5; compositions at length 3 | Bounded-depth symbolic check | JDK 17+, latest |
| Lean | 7 theorems on `Math.sol` primitives | Arithmetic monotonicity / conservation | `leanprover/lean4:v4.13.0`, Mathlib master |
| Halmos | `CdpInvariants` symbolic | Predicate over symbolic state | — |
| Foundry | 1420 tests, invariant runs 256 × depth 50 | Concrete + handler-fuzz | latest |

**Lean theorem inventory** (`specs/lean/MembraneSpec/Arithmetic/`):
- `VTRate.lean` — `roundtrip_le`, `roundtrip_identity_at_unit_rate`,
  `mint_empty_pool`
- `IsqrtMonotone.lean` — `isqrt_le_isqrt`, `isqrt_bounds`,
  `isqrt_strict_mono_lower_bound`
- `FeeSplit.lean` — `fee_le_input`, `fee_split_exact`
- `InterestAccrual.lean` — `accrued_additive`, `accrued_zero`,
  `accrued_mono_elapsed`
- `TrancheWaterfall.lean` — `waterfall_bounds`, `waterfall_nonneg`
- `LiqFeeCap.lean` — `liq_fee_cap_safe` (both `min` arms)
- `DecimalMulRatio.lean` — `multiplyRatio_eq_div`, `multiplyRatio_le`,
  `multiplyRatio_eq_iff_div`

### 7.2 The Tama / Verity migration target

Tama / Verity (v0.1.x, alpha) is the theorem-proving framework toward
which the spec stack will migrate. Under Tama, each contract is written
three times:

```
1. Code        — the deployed Solidity (or its Verity-native form).
2. Spec        — the per-organ + protocol-level invariants (this set
                  of documents).
3. Proof       — a machine-checked proof that (code, spec) align.
```

The current Quint+Apalache+Halmos triple addresses (2) and a bounded-
length form of (3). The Lean theorems on math primitives are already in
the (1, 2, 3) shape and survive the migration verbatim — they may
either stay in Lean or port to Verity-native arithmetic.

**Replacement plan.**
- Quint + Apalache + Halmos for the Solidity side: replaced by Tama
  proof obligations once the framework is mature.
- Lean (math): stays. Tama can consume Lean proofs as oracles for the
  arithmetic carve-out.
- Foundry: stays. Runtime invariant wiring continues to provide a
  defense-in-depth runtime check independent of the proof stack.

The proof-second / code-third / spec-first ordering means: write spec
(this stack), prove against spec, then audit the code's adherence to
the proven spec.

---

## 8. Glossary

**Capital-at-risk vote.** A governance vote where weight is computed
from the voter's currently-locked USD value across Transmuter and
LtvDisco:
`voteWeight = sqrt(usdValueAtRisk × timeStaked)` with
`usdValueAtRisk = transmuterTvlUSD + ltvDiscoTvlUSD`, both USD-valued
via on-chain oracle. Used for the `P_carg` parameter class (§3.8).

**CDP.** Collateralized Debt Position. The lending primitive. Source:
`contracts/Cdp.sol`.

**CDT.** The protocol's stablecoin. Source: `contracts/Debt.sol`
(borrowed flow); `contracts/CDT.sol` (ERC20 token; shared across
versions).

**MBRN.** The protocol's governance / staking / Disco-deposit token.
Source: shared across versions; minted via `Staking.lock` /
`Acquisition.claim` / `Vesting.withdrawUnlocked`.

**Disco (LTV Disco).** The slot-based MBRN deposit pool that
backs collateral risk per LTV slot. Source: `contracts/LtvDisco.sol`.
Slots are LTV buckets; depositors choose a slot and earn / absorb
proportional to slot risk.

**Disco depositors.** Holders of `LtvDisco` BackingDeposit / UserDeposit
positions for an asset. They vote on V3 oracle routes (§3.7) and absorb
the §2.2 bad-debt waterfall step.

**Transmuter.** The two-tranche (junior, senior) vault that absorbs
bad debt at §2.3-§2.4. Source: `contracts/Transmuter.sol`.

**Junior tranche.** First-loss tranche in the Transmuter (per asset).
Absorbs §2.3 of the waterfall before the senior tranche.

**Senior tranche.** Second-loss tranche (per asset). Absorbs §2.4 of
the waterfall; receives haircut claim from §2.5 if drained.

**Tranche state.** `Transmuter.tranche_states[(asset, junior)]` storage
struct: `total_staked`, `vault_token_supply`, last-rate, etc.

**Vault token (VT).** ERC4626-style share token for a tranche position.
`base_value = total_staked × (1 − slash_index) / vault_token_supply`.

**Comparative supply.** Disco's metric for "how much MBRN is deposited
against asset `a` relative to other assets" — input to averaged-rate
induction (§3.4).

**Comparative ratio.** Lending pool's mirror metric, used in the same
average.

**Queue (LiqQueue).** The Liquity-style bid auction queue per asset.
Liquidators post bids at premiums; consumption goes lowest-premium-first.
Source: `contracts/LiqQueue.sol`.

**Premium (LiqQueue).** The discount a liquidator is willing to accept
on collateral. 1 % increments, range 1-50 %.

**Slot (LtvDisco).** An LTV bucket in Disco. Slots have weights
proportional to `1 / (deposits_above + epsilon) × isqrt(slot.weight)`.

**Bid (LiqQueue).** A liquidator's offer to take collateral at a given
premium.

**Sell-wall (LiquidationEngine step 5).** Fallback path for residual
collateral when LiqQueue cannot consume the full liquidation.

**Fee extractor (Auction `swapForFee`).** Converts non-CDT fee assets
into CDT via a discount auction, routes proceeds to RevDist via the
canonical four-way split.

**Sink.** A target address for a routed flow. Examples:
`Auction.ltvDiscoSink`, `RevenueDistributor.discoExcessYield`.

**MBRN sale (Auction `startMBRNSale`).** The step-2 auction. Sells MBRN
sourced from Disco deposits at the discount curve, in exchange for CDT
that burns against `pending_bad_debt`.

**Allocation (Auction).** A per-asset bad-debt allocation in
`MBRNSale.asset_allocations`. Fields: `cdt_bad_debt` (target),
`cdt_fulfilled` (recovered so far), `mbrn_allocated` (cap).

**Acquisition window.** A time window during which `Acquisition`
accepts CDT/asset deposits in exchange for vested MBRN. Source:
`contracts/Acquisition.sol`.

**Basket.** The collateral basket. A versioned mapping of asset → params
(LTV, supply cap, liq fee, oracle, etc.). Source:
`contracts/Cdp.sol` `basket`, `contracts/Collateral.sol`.

**Freeze timer (`bad_debt_freeze`).** Per-asset flag set when an
LtvDisco auction is running; blocks tranche / Disco withdrawals for
that asset.

**Post-unfreeze grace.** Period after `clearBadDebtFreeze` during
which the auction's slashed `deposit_loss_index[a]` continues to apply
to view balances; the freeze flag drops but the loss is permanent.

**Reserve.** `RevenueDistributor.reserve_accumulation` — the CDT pot
that absorbs §2.1 of the waterfall. Default split 4 %.

**Senior haircut claim.** A per-asset ledger entry representing the
residual after senior slash (§2.5). Refilled from senior-bound revenue
over future cycles; new entrants excluded by snapshot.

**Epoch (Transmuter senior).** Monotonic counter incremented on every
haircut. Deposits at `epochId` are recorded in `shareAtSnapshot`;
deposits at `epochId + 1` are not.

**Hard cap (MembraneConstants).** A Solidity `constant` that bounds a
parameter regardless of governance / timelock. Source:
`contracts/lib/Constants.sol`. Examples: `MAX_LTV_HARD_CAP = 90 %`,
`MAX_LIQ_FEE = 10 %`, `MAX_INTEREST_RATE_BPS = 100 % / yr`,
`MAX_USAGE_FEE = 5 %`, `MIN_SWITCHING_PERIOD_S = 7 d`.

**Rate assurance.** The "VT-rate never decreases during a single
operation" property. Source: each organ's `_assertRateAssurance()`.

**Control system.** A continuous on-chain computation that responds
to market signals without admin input. Examples: `currentMaxLTV(a)`,
`induced_rate(a)`, credit-price controller (CPC), `senior_haircut_
claim[a]`, `deposit_loss_index[a]`.

**CPC (Credit-Price Controller).** [removed 2026-07-21 — the under-peg
rate-bump controller (`CdpInternal.applyCreditPriceController`) was
deleted; peg defense is repay-remint arbitrage + inventory bounds, not a
rate bump. `CPC_TARGET_CREDIT_PRICE` / `creditPriceSnapshot` survive only
for debt-valuation/solvency reads via `_creditPriceForController`.]

**TWAL.** Time-Weighted Average Liquidity. Sampled from Uniswap V3
pool depth; feeds supply caps. Source: `contracts/TwalOracle.sol`.

**V3 oracle (per §3.7).** Uniswap V3 pool used as the price feed for an
autonomously-onboarded asset. Selected by deterministic ranking; voted
on (top-5 routes) by asset-specific Disco depositors; median TWAP
across the chosen routes.

**`projectedStartingLtv(a)`.** Read-only view: what `temp_ltv` would be
if `addAssetAutonomous(a)` were called at the next block. Used by
prospective Disco depositors / lenders.

**90-day onboarding window.** The post-launch hard-no-withdraw lock on
fresh assets per §3.2. Stamps `onboarding_window_end = T + 90 d`.

**Migration (`migrateFromV`).** User-initiated atomic transition of a
position from version `v` to version `v+1`. See §4.3.

**VersionRegistry.** The append-only (or future-governance-extensible)
list of deployed protocol versions. See §4.5.

**`MINTER_ROLE` (CDT / MBRN).** OZ-style role granted to each version's
`Debt` (for CDT) and `Acquisition` / `Vesting` (for MBRN). Non-revocable
from outside the role-holding version (§4.4).

**P_const / P_carg / P_control / P_owner.** The four parameter classes
of §3.8. `P_owner` is empty by design.

---

## 9. Verification obligations summary

Flat list of every protocol-level property. Per-contract specs
(`specs/verbose/01-*.md` etc.) ground each entry in concrete Solidity.

### INV-1 — No admin can drain user funds

| ID | Statement | Affected fns | Difficulty | Status |
|---|---|---|---|---|
| INV-1.0 | `Σ user_balances` is non-decreasing modulo legitimate debits | all capital-containing externals | high | partial — Foundry per-organ; not yet single proof |
| INV-1.1 | Every CAPITAL_LOSS_SURFACE.md Cat A/B row carries ≥ 1 mitigation | each `setX` + admin fn | medium | structural — table-checked in spec |
| INV-1.2 | `owner ≠ governance` per organ | `_initAccessControl` | low | done — runtime predicate |
| INV-1.3 | Per-organ `inv_no_unilateral_capital_loss_path_*` | each organ's `_checkInvariants` | medium | runtime-wired (Phase N.1) |

### INV-2 — Post-op invariant or revert

| ID | Statement | Affected fns | Difficulty | Status |
|---|---|---|---|---|
| INV-2.0 | Every state-changing external on a capital-containing contract runs `_checkInvariants()` last or reverts | per `audit/PHASE-N1-INVARIANTS.md` wiring tables | medium | done (Phase N.1) |
| INV-2.1 | All cheap predicates from `<Organ>Invariants.sol` are wired into the post-op block | per `audit/PHASE-N1-INVARIANTS.md` "Wired? = YES" rows | low | done |
| INV-2.2 | Ghost / expensive predicates have a structural witness at the write site | per "Reason if not" column | medium | spec-checked; Phase O verifies |

### INV-3 — Bad-debt waterfall conservation

| ID | Statement | Affected fns | Difficulty | Status |
|---|---|---|---|---|
| INV-3.0 | `X == reserve + cdt_fulfilled + junior + senior + haircut` per event | `_absorbBadDebt`, 5 absorbers, `handleAuctionShortfall` | high | partial — Quint + runtime; full proof Phase O |
| INV-3.1 | `mbrn_used ≤ mbrn_allocated ≤ snapshot` per asset, always | `_applyDepositSlash` | medium | runtime-wired |
| INV-3.2 | `deposit_loss_index[a] ≤ 1.0` | storage write site | low | structural |
| INV-3.3 | `senior_haircut_claim` monotone non-increasing in absence of new event | `refillSeniorClaim` | low | structural |
| INV-3.4 | `cdt_fulfilled ≤ cdt_bad_debt` per allocation | `fulfillBadDebt` clamp | low | structural |
| INV-3.5 | No `uncovered_carry`, no inter-event coupling | each event self-settles | low | structural |

### INV-4 — Autonomous onboarding determinism

| ID | Statement | Affected fns | Difficulty | Status |
|---|---|---|---|---|
| INV-4.0 | `asset_record(a)` is a function of `(a, V3_pool_state)` only | `LtvDisco.bootstrapAssetIfNeeded` → `Collateral.maybeOnboard` (onlyLtvDisco) | medium | **complete** — Stream 1 landed; quint module `onboarding_oracle_voting.qnt` typechecks |
| INV-4.1 | `temp_ltv` and `onboarding_window_end` set exactly once | `addAssetAutonomous`, `updateAsset` reject | low | runtime predicate |
| INV-4.2 | `temp_ltv ≤ MAX_LTV_HARD_CAP` | hard cap check | low | done |
| INV-4.3 | `currentMaxLTV(a, t)` returns `temp_ltv` during window, else averaged Disco | `Collateral.currentMaxLTV` | medium | spec done; partial code (CDP C-1 partial) |
| INV-4.4 | §3 borrow cap during onboarding | `Cdp.IncreaseDebt` | low | spec done; quint module exists |
| INV-4.5 | §2 hard withdrawal lock during window | tranche / Disco unstake | low | spec done; partial code |
| INV-4.6 | §5 empty-lender routing | `RevenueDistributor.distribute` | low | spec done |

### INV-5 — Reentrancy discipline

| ID | Statement | Affected fns | Difficulty | Status |
|---|---|---|---|---|
| INV-5.0 | Every mutating external has `nonReentrant` ∨ is `onlyX`-gated intra-protocol callback with canonical comment | 172 fns | medium | done (Phase N.0) |
| INV-5.1 | The 9-step cascade and 5-step waterfall traverse only annotated callbacks | per §6.4 | low | runtime-tested |

### INV-6 — Opt-in migration

| ID | Statement | Affected fns | Difficulty | Status |
|---|---|---|---|---|
| INV-6.0 | Users on version `v` are unaffected by deployment of `v+1` | constructor; absence of admin write paths | medium | future (Phase O Stream 3) |
| INV-6.1 | `migrateFromV` is atomic and pulls only `msg.sender`'s position | `migrateFromV` per organ | low | future |
| INV-6.2 | `MINTER_ROLE` for CDT / MBRN is non-revocable from outside the role-holding version | role grant in constructor | low | future |
| INV-6.3 | `VersionRegistry` is owned by `address(0)` after deployment | `VersionRegistry` ctor | low | future |

### INV-7 — Capital-at-risk governance

| ID | Statement | Affected fns | Difficulty | Status |
|---|---|---|---|---|
| INV-7.0 | Every per-asset param belongs to `P_const ∪ P_carg ∪ P_control` | each `setX` audit | medium | spec done; code pending Phase O Stream 2 |
| INV-7.1 | `P_owner = ∅` post Phase O Stream 3 | inventory of 79 owner-gated fns | medium | future |
| INV-7.2 | `P_const` values pinned in `contracts/lib/Constants.sol` | each constant | low | done |
| INV-7.3 | `P_carg` votes are weighted by capital-at-risk in the relevant asset | governance vote module | medium | future |
| INV-7.4 | `P_control` recomputes on-chain without admin input | each control system | medium | partial (CDP C-1 partial; CPC oracle TODO) |

---

## 10. The curator layer (PORT-ONLY) {#curator-layer}

<a id="sec-10"></a>

Added W2 (2026-07-21). PORT-ONLY — **no Rust / CosmWasm analogue**; the design
of record is `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` (HP-N rulings) and
`docs/W2-SCAFFOLD.md`. Registered in the KNOWN-BY-DESIGN register
(`audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`, "Curator layer — W2"); parity
audits must not flag it as drift. `.qnt` specs are intentionally not extended
(N4). This is the honey-pot *deployment-vault* market: curators run bonded
ERC-4626 vaults over protocol venue wrappers, are ranked by realized payments,
and are slashed on failed redemptions.

### 10.1 Organs {#curator-organs}

- **`CuratorVaultFactory`** (`contracts/CuratorVaultFactory.sol`) — trivial
  CREATE2 factory. Its constructor splits `type(CuratorVault).creationCode` at
  20,000 bytes across two immutable runtime stores. Each store prefixes its
  shard with a STOP sentinel so an arbitrary shard boundary cannot begin with
  EIP-3541's forbidden `0xEF`; `_curatorVaultInitCode` copies both shards from
  offset one, reconstructs the exact template bytes, appends
  `abi.encode(params)`, and enforces the 49,152-byte EIP-3860 initcode ceiling
  (`contracts/CuratorVaultFactory.sol:8-21,57-60,75-88,129-156`).
  `createCuratorVault(params, salt)` then deploys that exact reconstruction with
  CREATE2 and records `isCuratorVault[addr]=true`; prediction hashes the same
  reconstruction, so the split changes neither predicted addresses nor deployed
  vault code (`contracts/CuratorVaultFactory.sol:90-126`).
  `isFactoryVault` is an ALIAS of `isCuratorVault` so the registry's committed
  `IFactoryView` listing gate consumes this factory unchanged. Constructor-based,
  so — unlike the clone/UUPS `DeploymentVaultFactory` — there is **no funded
  conformance probe**: `CuratorVault` is fully immutable (no proxy, no upgrade
  path), CREATE2 fixes the creation bytecode, and the template audit covers each
  byte-identical instance (HP-52).
- **`CuratorRegistry`** (`contracts/CuratorRegistry.sol`) — the economic organ:
  listing (factory-gated), CDT bonds → AUM-cap curve, exact declared-APR
  ordering within 0.5% buckets, segmented APR allowance, and bond slashing.
  Actual payments are cumulative observability only. SET-ONCE wired to the
  RevenueDistributor + factory + redemption engine (W3). Bond-curve /
  slash-cap / bucket-width are **code constants with no setters**
  (`specs/CAPITAL_LOSS_SURFACE.md` HP-A1/A2). Also implements
  `IAvoidanceRateSource` (W3, HP-35b): `avoidanceRate()` returns the stored,
  floor-rounded tracked-AUM-weighted `declaredRate` of the cheapest 9% of
  redemption-exposed AUM, including a partial boundary vault. It is seeded to
  1% and holds the last valid value on a zero or inconsistent fill.
  Factory recognition and `list(vault)` remain permissionless, but listing does
  not grant incentive authority. The registry owner must explicitly enable each
  reviewed CuratorVault instance. This opt-in is the trust boundary around the
  vault's configured curator, allocator, timelocked caps, and queues: only a
  configuration constrained to trusted venues may be enabled. This is an
  explicit registry-owner trust decision; cap and queue admission do not
  independently authenticate venue factories. Pooled-family incentive
  integrations remain outside the current scope. PointsSystem enforces
  the resulting `incentivesEnabled[vault]` bit on curator, affiliate, and
  listed-vault loss reports (`contracts/CuratorRegistry.sol:448-451,496-515`;
  `contracts/vaults/CuratorVault.sol:1331-1427`;
  `contracts/PointsSystem.sol:581-690,721-735`).
- **`CuratorVault`** (`contracts/vaults/CuratorVault.sol`) — ERC-4626 over
  venue-address-keyed wrappers, non-transferable shares, decimals-offset
  inflation defense, net-zero reallocate, gains-only profit tracker, CDT buffer,
  in-place `serveRedemption`. Reimplemented from MetaMorpho SHAPE only
  (`docs/CURATOR-LAYER-MAPPING.md`), not forked. `settleProtocolPayment`
  force-converts the deposit-asset cut to CDT via the public `transmute()` path
  (W3, owner ruling: payment must be CDT; the conversion fee reducing the
  recorded amount is the redemption-rank penalty). Counted deposits must route
  through `CuratorAllocator`; direct deposit and mint fail closed. The allocator
  measures canonical CDT/paired-asset inflow, while vault shares and coverage
  principal remain with the user. Every ordinary or LE-driven share burn
  atomically debits routed principal and `trackedAum`; no venue mark or
  arbitrary AUM level reaches the ranking path.
  **Curator incentive facet:** each vault constructor creates one fixed
  per-instance facet and stores its address once in the namespaced layout,
  `CuratorIncentiveFacet` and initializes it by `delegatecall`; the facet rejects
  direct calls through an immutable self-address guard
  (`contracts/vaults/CuratorVault.sol:573-584,1098-1106`;
  `contracts/vaults/CuratorIncentiveFacet.sol:32-73`). Its state is isolated at
  `keccak256("membrane.curator.vault.incentives.v1")` in
  `CuratorIncentiveStorage.Layout`, including curator proposal, affiliate,
  own-share TWA, four fee buckets, per-venue and total deployed principal, one
  vault-wide loss incident, and retryable pending loss
  (`contracts/vaults/CuratorIncentiveStorage.sol:4-39`). A third-party
  curator becomes liable only after accepting the owner's proposal; an
  affiliate likewise accepts the curator's proposal and share. Either active
  payee may self-renounce future authority only after all deployed venue
  principal retires. Replacement or removal of an accepted role has the same
  guard, so accepted historical risk cannot be shed; a first appointment may
  accept already-deployed risk because no incumbent is being replaced.
  Renunciation preserves the stored beneficiary address so previously buffered
  fees remain payable to their historical payees
  (`contracts/vaults/CuratorIncentiveFacet.sol:77-178`;
  `contracts/vaults/CuratorVault.sol:1111-1129,1434-1453`).
  Supply and withdrawal use observed pre/post asset and venue-share balances.
  Principal is retired only when the vault's actual venue shares decrease, and
  only `retiredPrincipal > assetsReceived` queues realized loss; a mark decline
  or failed view alone cannot slash
  (`contracts/vaults/CuratorIncentiveFacet.sol:282-366`;
  `contracts/vaults/CuratorVault.sol:1988-2062`). The first realized loss fixes
  one allocator-measured, vault-wide managed-AUM denominator in
  `lossSlashBasis`. Cumulative loss, the fixed basis, and applied slash survive
  venue ordering and partial exits until `totalVenuePrincipal == 0`; retiring or
  recovering one venue cannot reset the incident. A final lossless retirement
  clears it only with no pending batch; a final lossy retirement clears it only
  after successful processing. Loss processing is one atomic
  delegatecall: exact registry slash, authorized curator and
  affiliate point reports, oldest-first fee-buffer absorption, then pending-batch
  clear. Its bond target uses current `bondOf(vault) + lossSlashApplied`, so a
  top-up during the open incident joins liability; only the target less prior
  applied slash is due. Venue and exit fragmentation therefore cannot change
  total liability (`contracts/vaults/CuratorIncentiveStorage.sol:33-39`;
  `contracts/vaults/CuratorIncentiveFacet.sol:310-334,368-407,471-478`;
  `contracts/CuratorRegistry.sol:919-949`). An incentive-disabled vault skips
  only unauthorized PointsSystem writes, so disabled hooks cannot freeze an
  exit. Any other failure preserves the whole batch for permissionless
  `retryCuratorLoss` (`contracts/vaults/CuratorVault.sol:1148-1159`).
  Both curator and affiliate legs are sacrifice-adjusted and buffered. A bounded
  four-slot ring represents 30-day epochs with a three-epoch vest; any caller may
  release mature amounts to the stored historical beneficiaries, including after
  a permitted post-retirement curator or affiliate self-renunciation
  (`contracts/vaults/CuratorIncentiveFacet.sol:111-178,205-269,435-468`;
  `contracts/vaults/CuratorVault.sol:1111-1151`). Skin uses only the curator's
  time-weighted own shares and caps down immediately when those shares exit
  (`contracts/vaults/CuratorIncentiveFacet.sol:171-175,221-227,413-426`;
  `contracts/vaults/CuratorVault.sol:605-614`). Registry bond is excluded from
  skin because permissionless `postBond` records no payer ownership and
  `completeUnbond` returns release to the vault, not an attributable payer
  (`contracts/CuratorRegistry.sol:521-584`).
  PointsSystem's vesting, skin, multiplier, discount, decay, and slope numbers
  remain `OWNER_TBD_*` proposals pending an owner launch ruling
  (`contracts/PointsSystem.sol:343-397`).
  Ordinary withdraw/redeem paths process prior loss, perform the venue pull,
  process loss created by that same pull, and only then quote and burn. A
  terminal exit drains withdrawable or provably worthless positions and then
  proves that every queued venue has a readable zero share balance and zero
  recorded principal before the final quote. Queue removal additionally needs a
  zero cap and the same proof; failed views do not prove retirement. A nonzero
  venue asset return without an observed share burn reverts the delegated frame.
  Redeem includes the newly absorbed fee buffer in the exiting user's assets, so
  the loss-realizing redeemer receives first-loss recovery
  (`contracts/vaults/CuratorVault.sol:790-855,1395-1427,2002-2019`;
  `contracts/vaults/CuratorIncentiveFacet.sol:310-366`).
  The public selectors stay on CuratorVault. Fee gating and custody-moving buffer
  release, plus measured venue supply/withdraw/redeem, execute inside the fixed
  facet by delegatecall and mutate only the namespaced layout; direct facet calls
  reject (`contracts/vaults/CuratorVault.sol:1067-1170,2030-2062`;
  `contracts/vaults/CuratorIncentiveFacet.sol:66-73,177-397`).
  **Owed-protocol arrears ledger (R11, owner ruling 2026-09-06 — carry-spine
  risk review):** the settle gathers both legs from INSTANT liquidity only, so
  under engineered illiquidity the allowance-capped recognized protocol leg
  can exceed what is gatherable. `lastSettledAssets = totalAssets()` previously
  advanced unconditionally, marking the gain recognized and making the unpaid
  remainder permanently uncharge­able — a curator-depositor could dodge the
  protocol leg by draining the venue ahead of the permissionless crank, and the
  forgiven leg hid an unpaid transfer from cumulative payment observability.
  The shortfall now accrues to `uint256 public owedProtocol`
  (deposit-asset units; a bare scalar — single `asset()`, single curator, single
  sink) and is paid FIRST on the next settle, ahead of that window's protocol
  leg and ahead of any curator leg, via `protocolPay = owedProtocol + windowPay`
  in front of the existing protocol-first `min()`. Events
  `ProtocolPaymentOwed(added, totalOwed)` / `ProtocolArrearsPaid(paid,
  remainingOwed)`. **Invariant:** `Σ gathered protocol legs + owedProtocol ==
  Σ intended protocol legs` — no leg is ever forgiven (telescoping identity
  `owedProtocol' = (owedProtocol + windowPay) - actual`). Not an admin
  parameter — no setter exists, so N2 does not apply. Ordering and posture are
  otherwise unchanged: protocol-first survives. Owner ruling 2026-09-08 sets
  `windowPay = min(checkpointedAprAllowance, gain)` and consumes that full
  recognized leg before gathering; unused allowance and the exact remainder
  carry forward, while arrears cannot spend allowance twice. Two carve-outs: a
  zero-gain settle now proceeds when arrears exist (restitution of an
  already-recognized obligation, not a new charge), and on that path the
  snapshot is reduced by exactly what left the vault
  (`_zeroFloorSub(lastSettledAssets, actual)`) rather than re-based to
  `totalAssets()`, which would drop the baseline below an unrecovered venue loss
  and silently forgive it.
- **`RedemptionEngine`** (`contracts/RedemptionEngine.sol`, W3) — fast-lane
  lender liquidity: walks the registry buckets ascending, pro-rata by AUM per
  0.5% bucket (HP-25), in-place `serveRedemption` swaps sized to each vault's
  `instantLiquidity()`, slash-on-under-serve (HP-8), seniority claim queue
  (HP-6). The sole slasher + sole `serveRedemption` caller.
  φ prices the queue-head shield on actual service: its base is the larger of
  the live Transmuter utilization quote and 50 bp (capped at 5%), tapering
  linearly to zero as the vault's canonical `declaredRate` reaches the avoidance
  rate. The quote is read once per walk under 30k gas; failure uses 50 bp. The
  lender receives USDC at par, while one aggregated plain-CDT transfer
  replenishes the immutable Transmuter reserve without creating fee-ledger or
  tranche claims (`RedemptionEngine._walk`, owner T9/T13/T16/T17, 2026-09-08).
- **`LqProfileRegistry`** (`contracts/LqProfileRegistry.sol`, W3) — STANDALONE
  LQ cross-asset profile system (HP-50/51/52/52b/53); port of
  `specs/quint/solidity_lift/lq_profiles.qnt`, gas-gated at C=32 (HP-54). The
  transmuter/LiqQueue consumer is W6; the `ILqPot` escrow seam is zero until then.

### 10.2 Who-calls-whom {#curator-wiring}

| Edge | Call | Auth | Anchor |
|---|---|---|---|
| factory → vault | two STOP-sentinel shards reconstructed exactly + constructor args, CREATE2 from factory | permissionless | `contracts/CuratorVaultFactory.sol:75-156` |
| registry → factory | `IFactoryView.isFactoryVault(vault)` on `list` | — (view gate) | — |
| listing caller → registry | `list(vault)` grants registry membership without incentive authority | permissionless, factory-recognition gated | `contracts/CuratorRegistry.sol:496-515` |
| owner → registry | `setIncentivesEnabled(vault, enabled)` explicitly opts a reviewed, trusted/configuration-constrained CuratorVault into hooks | registry owner only; pooled families out of scope | `contracts/CuratorRegistry.sol:448-451`; `contracts/vaults/CuratorVault.sol:1331-1427` |
| vault → registry | `checkpointAprAllowance(self)` before settlement branches; `recordPayment(self, amt)` after an actual transfer (cumulative observability only) | listed vault, self | HP-5/38c, R11 |
| user → allocator → vault | `allocate(vault, amount)` then `deposit(amount, user)` | permissionless user; vault admits wired allocator only | HP-A21 |
| vault → allocator → registry | `onSharesBurned` then O(1) `debitAum` on ordinary exit / LE recall | listed vault; wired allocator only | HP-A21 |
| vault → registry | `declareRate` | listed vault, self | HP-5 |
| vault → incentive facet | `delegatecall` for curator/affiliate consent, the fee gate and custody, measured venue deltas, fee ring and pending loss | vault wrappers only; direct facet calls reject | `contracts/vaults/CuratorVault.sol:1067-1170,2030-2062` |
| facet → registry + PointsSystem | exact `slashAmountOnLoss`; `reportCuratorLoss` for curator and affiliate; curator/affiliate fee awards | listed CuratorVault explicitly enabled by registry owner | `contracts/vaults/CuratorIncentiveFacet.sol:205-250,368-407` |
| any caller → vault | `retryCuratorLoss`; `withdrawBufferedFees` mature release | permissionless cranks; funds route to the historical beneficiaries stored with the liabilities | `contracts/vaults/CuratorVault.sol:1132-1159` |
| vault → registry | `bondCurve` / `aumCap` reads | — (view) | HP-7/37c |
| engine → registry | `slash(vault, failedAmount)` | redemption engine ONLY | HP-8 |
| engine → registry | `bucketMembers` / `lowestNonEmptyBucket` walk | — (view) | HP-38c |
| registry → revdist | `safeTransfer` + `recordRevenue("CDT", slashed)` | must be on `revenueSources` allowlist (R-1) | HP-8 |
| vault → drawTracker | `drawForVault` buffer re-conversion (seam) | — (W4 Transmuter M3) | HP-23 |
| cdp → registry | `avoidanceRate()` via `IAvoidanceRateSource` seam | — (view, SET-ONCE wired) | HP-35b |
| engine → vault | `serveRedemption(usdc, cdtIn, lender)` | redemption engine ONLY | HP-3 |

Deploy wiring (`script/DeployFullSystem.s.sol`): registry
`constructor(owner, gov, cdt)`; the `RedemptionEngine` is deployed in
`_wireCurator` first, then `initialize(revdist, curatorFactory, engine)`
(SET-ONCE — no post-init setter); `cdp.setAvoidanceRateSource(registry)`; then
`revdist.setRevenueSource(registry, true)` — **required**, or every `slash`
reverts `NotAuthorized` on the `recordRevenue` hand-off. `_assertConformance`
asserts the registry is initialized with the factory + revdist addresses and is
allowlisted as a revenue source.

### 10.3 Registry state (selected) {#curator-registry-state}

| Var | Meaning | Anchor |
|---|---|---|
| `isListed[v]` / `allVaults` | listing set + enumeration | — |
| `incentivesEnabled[v]` | false after permissionless listing; explicit registry-owner opt-in for a reviewed CuratorVault trust/configuration boundary | `contracts/CuratorRegistry.sol:448-451,496-515` |
| `bondOf[v]` / `totalBonded` | segregated CDT bond; conservation vs held balance | HP-8 |
| `lastRampReset[v]` | reputation clock (listing or last slash) | HP-29/37c |
| `declaredRate[v]` / `lastDeclareTime[v]` | canonical annual WAD APR + 7d gate | HP-5 |
| `accruedAprAllowance[v]` / `aprAllowanceRemainder[v]` / `lastAllowanceCheckpoint[v]` | segmented APR allowance, exact denominator remainder, and segment boundary | T4 |
| `trackedAum[v]` / `trackedInflow[v]` / `trackedOutflow[v]` | allocator-routed principal ledger; ranking denominator and redemption weight | HP-A21 |
| `bucketIndexOf[v]` / `inBucketSet[v]` | declared-APR 0.5% bucket membership; members exactly sorted by `(declaredRate,address)` | HP-25 |
| `pendingUnbond[v]` | winddown (lower cap + 7d delay) | HP-27 |

Constants: `BASE_CAP = 100_000e18`, curve `20e16 → 5e16` linear over
`RAMP_DURATION_S = 90 days`, `BUCKET_WIDTH_WAD = 5e15` (0.5%),
`DISCOVERY_DEPTH_BPS = 900`, `APR_ALLOWANCE_DENOMINATOR = 1e18 * 365 days`,
and `SLASH_DIVISOR = 10`. The trailing payment ring is deleted.

### 10.4 Invariants {#curator-invariants}

Predicates in `contracts/invariants/CuratorRegistryInvariants.sol`; runtime
`_checkInvariants` + per-vault asserts on the money paths; fuzzed by
`test/invariants/CuratorRegistryInvariants.t.sol`.

| ID | Predicate | Cost | Cross-ref |
|---|---|---|---|
| bond conservation | `cdt.balanceOf(registry) ≥ totalBonded` | cheap | INV-1 |
| ramp bounded | `rampOf(v) ∈ [0, 1e18]` | cheap | HP-37c |
| curve bounded | `bondCurveWad ∈ [5e16, 20e16]` | cheap | HP-37c |
| cap monotone | `aumCap(v) ≥ BASE_CAP` for listed | cheap | HP-7 |
| bucket = rate/width | `bucketOf(v) == declaredRate(v) / BUCKET_WIDTH_WAD` (clamped at the top bucket) | cheap | HP-25 |
| exact member order | adjacent members increase by `(declaredRate,address)` | bounded scan | T1 |
| allowance remainder canonical | `aprAllowanceRemainder(v) < APR_ALLOWANCE_DENOMINATOR`; saturated allowance has zero remainder | cheap | T4 |
| owner ≠ governance | two-role split | structural | INV-1 |
| V-PHI-1 | `0 ≤ φ(actualServed) ≤ 5% × actualServed`; fee rounding favors the vault | arithmetic | HP-A20 |
| V-PHI-2 | `vault CDT retained + φ routed == USDC actually served`; claim ledger retains only unserved CDT | cross-organ | T16/T17 |
| V-PHI-3 | fee key is the same canonical `declaredRate` used by bucket rank; φ is zero at/above avoidance | structural | R18 |
| V-PHI-4 | one 30k-capped live quote per walk; revert/OOG/code-less source falls back to 50 bp | external-boundary | HP-A20 |
| V-CVI-1 | Every facet mutation executes in vault storage by delegatecall; direct calls revert; incentive state is confined to the fixed namespaced slot while the public ABI stays on CuratorVault | structural | `contracts/vaults/CuratorVault.sol:1067-1170,2030-2062`; `contracts/vaults/CuratorIncentiveStorage.sol:4-46` |
| V-CVI-2 | Permissionless listing does not enable hooks; each reviewed CuratorVault requires explicit registry-owner opt-in within a trusted/configuration-constrained venue boundary, and pooled families remain out of scope | cross-organ | `contracts/CuratorRegistry.sol:448-451,496-515`; `contracts/vaults/CuratorVault.sol:1331-1427`; `contracts/PointsSystem.sol:581-735` |
| V-CVI-3 | A realized loss is queued only from measured venue-share retirement and equals `max(retiredPrincipal - assetsReceived, 0)`; one vault-wide managed-AUM basis and cumulative loss persist until all deployed venue principal retires | arithmetic | `contracts/vaults/CuratorIncentiveFacet.sol:282-366,368-407,471-478` |
| V-CVI-4 | Exact slash, enabled curator-and-affiliate point reports, buffer absorption, and pending-loss clear are atomic; bond top-ups join an open incident through current bond plus applied slash; disabled points authority cannot block exits; failed processing remains retryable | cross-organ | `contracts/vaults/CuratorIncentiveFacet.sol:368-407`; `contracts/CuratorRegistry.sol:919-949`; `contracts/vaults/CuratorVault.sol:1148-1159` |
| V-CVI-5 | Accepted curator and affiliate roles cannot be removed or renounced while deployed principal remains; first appointment may accept existing risk, and buffered fees later release once to their historical payees | arithmetic | `contracts/vaults/CuratorIncentiveFacet.sol:77-178,435-468` |
| V-CVI-6 | Skin is own-share TWA only; same-block deposits do not wash in and exits cap the accumulator immediately; registry bond never enters the numerator | arithmetic | `contracts/vaults/CuratorIncentiveFacet.sol:171-175,221-227,413-426` |
| V-CVI-7 | A loss realized by an exit is absorbed before its final quote/burn; terminal exit and queue removal require readable zero venue shares plus zero recorded principal, and nonzero asset return requires a measured share burn | cross-organ | `contracts/vaults/CuratorVault.sol:790-855,1395-1427,2002-2019`; `contracts/vaults/CuratorIncentiveFacet.sol:310-366` |
| V-CVI-8 | Incentive settlement preserves protocol-first arrears, allowance carry/remainder, exact-once payment attribution, and proportional φ on actual service | cross-organ | `contracts/vaults/CuratorVault.sol:922-1029,1173-1215`; `contracts/CuratorRegistry.sol:620-684,798-827,997-1129` |

**Verification status.** V-CVI-1 through V-CVI-8 have focused L4 Foundry
coverage in `test/CuratorVaultIncentivesIntegration.t.sol:190-433`; exact shard
reconstruction is separately asserted in `test/CuratorVaultFactory.t.sol:87-106`.
No CuratorVault incentive L7 mutation campaign is recorded in the current
property catalogue, so these obligations are executable regression coverage,
not a formal-verification or mutation-survival claim.

### 10.5 Cross-cut with W1 rate machinery {#curator-w1-seam}

The W1 removals (CreditPriceController + CdtOracle delete, under-peg bump delete,
interest-*destination* delete) are HP-1 + HP-19: the repay-remint arb floor
replaces the redemption/CPC peg mechanism, so the redemption queue manages
liquidity *timing* only. `Cdp.avoidanceRateSource` / `IAvoidanceRateSource` is
the intentional config-fallback seam fed by the registry's cheapest-9%-depth,
tracked-AUM-weighted declared APR (HP-35b). An unwired source (`address(0)`)
uses the base-rate fallback by design.

### 10.6 Rule vaults — LqBidderVault (W7 Template 2) {#rule-vaults-lqbidder}

Updated 2026-09-02 (static tiers + dual crank + NAV-dip fix; design of record
`docs/LQBIDDER-STATIC-TIER-DUAL-CRANK-DESIGN.md`, loss rows
`specs/CAPITAL_LOSS_SURFACE.md` HP-A15). PORT-ONLY (N4). A zero-discretion
ERC-4626 vault (asset = CDT, `contracts/vaults/rulevaults/LqBidderVault.sol`)
that pools depositor CDT into ONE Transmuter tranche and elects LQ premium
tiers by rule on its own stake ("the wrapper IS the depositing user", HP-49).
No owner, no setter; deployed CREATE2 via `RuleVaultFactory`/`LqBidderDeployer`
(bytes in this contract count DOUBLE — the deployer embeds its creation code).

- **Static tier ladder** (owner ruling 2026-09-02): `_tiers`/`_weights` are
  immutable and bid AS-AUTHORED by `elect()`. The former adaptive floor
  (slippage EMA + failure ratchet + `effectiveTiers` lift) is DELETED — it was
  frozen-within-crisis at real fill rates and the ratchet was a grief-to-inert
  surface. Constructor precondition: the queue must exist and every rung
  ∈ `[MIN_PREMIUM, queue.maxPremium]`, else `BadLadder` (a rung the queue
  would silently refuse must fail at deploy). `lowestTier` (public immutable)
  anchors every floor below.
- **Dual-crank exit** (owner ruling 2026-09-02): two permissionless venues
  compete to convert won collateral, both bound by the SAME solvency floor
  `oracleValue·100/(100+lowestTier)`:
  1. `compound()` — the 2026-08-05 router ruling's swap leg
     (`UniswapV3SellWallRouter.sellToCdtFrom`, oracle-floored). Failed sale =
     hold, no fee, no state.
  2. `kickAuction()`/`takeAuction()` — vault-embedded Dutch auction (the
     existing `Auction.sol` decays the WRONG way and has no oracle input —
     verified 2026-09-02). Price = live-oracle value × a multiplier decaying
     linearly from `auctionStartMultWad` (CAP: (1,2]·WAD) to the floor over
     `auctionDuration` (CAP: 1h..3d). Oracle-anchored at BOTH ends ⇒ no
     below-floor window in a falling market. Kicker (not taker) earns the
     `crankFeeBps` estimated-gain fee per take.
- **In-kind fallback trigger**: `distributeInKind()` accrues an
  EXPIRED-UNFILLED auction remainder to holders of record
  (`accClaimPerShareWad`) — revealed-price evidence the floor doesn't clear,
  replacing the deleted `noProfitableTier()` estimate. Fresh winnings can
  never be forced in-kind.
- **NAV completeness** (H-2 analogue fix): `totalAssets() = idleLedger +
  tranchePosition() + pendingCollateralValue()`, the last term floor-marking
  pending collateral in all three locations — vault-held + auction escrow
  (one balance term), the queue's drained aggregate, the registry's
  closed-leg aggregate, and per-rung open-leg pendings via
  `virtualBidOf`/`pendingCollateral`. Oracle-unsafe ⇒ 0, never a revert.
  Holder-earmarked `totalPendingCollateral` is excluded (it is personal
  claim, not share NAV). Regression + fuzz class detector:
  `test/LqBidderVaultNavDip.t.sol`.
- **Invariants (tested, not yet formalized):** collateral conservation
  `balanceOf ≥ totalPendingCollateral + auctionAmount`; no crank sells
  auction escrow (yBOLD-#146 sibling,
  `test_compound_doesNotSellAuctionEscrowedCollateral_ybold146`); share-price
  fill-conversion invariance (`testFuzz_navDip_roundTripCannotExtract`).

### 10.7 Carry-spine — free deployed debt (CS-1/CS-2, W-carry) {#carry-spine}

Added 2026-09-06 (owner directive; design of record `docs/CARRY-SPINE-DESIGN.md`,
loss rows `specs/CAPITAL_LOSS_SURFACE.md` HP-A16/A17). PORT-ONLY (N4): no Rust
analogue — the Rust protocol has no zero-rated deployed-debt discount. Makes
the carry USP's spine present-tense true: debt is zero-rated to the extent it
is covered by the position owner's deployed PRINCIPAL in canonical factory
venues, so deployed debt is FREE and negative carry is impossible by
construction (HP-43(1); the charge can never exceed the realized gain).

The CDP-side surface (`_positionCoverage`, `_accruePosition` STEP 1b,
`_accrueSegments` principalSum, `venueCoverageClaimedBy`, the SET-ONCE
`deploymentVaultFactory`, events `DeploymentVaultFactorySet`/`CoverageApplied`)
is specified in **01-credit-core.md §2.A.12, §3.F, §7.9**; the coverage
interface `ICarryCoverage.sol` (`ICarryCoverage` + `ICanonicalVenueSource`) in
**04-infrastructure.md §5.1**. Quint lift:
`specs/quint/solidity_lift/carry_spine.qnt` (`inv_deployed_cost_zero`,
`inv_charge_le_gain`, `inv_no_retro_free`, `inv_no_negative_carry`,
`inv_snapshot_sound`). SPEC_MAP rows `CS.port.*`.

**Deploy wiring** (`script/DeployFullSystem._wireCarrySpine`, run at the end of
`_wire` after the curator + rule-vault frames): deploy the
`DeploymentVaultFactory` with the four owner-audited templates (`erc4626`,
`aave-v3`, `yearn-v2`, `susde`); register ONE canonical CDT venue in-sim so the
allowlist path is exercised end-to-end; then `cdp.setDeploymentVaultFactory(...)`
(SET-ONCE — the CDP's coverage predicate reads this factory only). Before this
frame the DeploymentVault wrapper family was never in the canonical deploy, so
deployed debt could not be zero-rated in the shipped system. `_assertConformance`
reverts the sim if `cdp.deploymentVaultFactory() != dvFactory`, if the factory
is missing the wrapper templates, or if the in-sim canonical target is not
live — so "deployed debt is free" can never ship as dead surface again (the
pre-2026-09-06 state).

**Withdraw auto-poke (R4, owner ruling 2026-09-06 — carry-spine risk review).**
`Cdp.accrue` is permissionless, but no venue deposit/withdraw routes through
`CdpRouter`, so an EOA could not atomically settle its covered window before a
withdrawal shrank coverage. Because STEP 1b charges a window at
`min(coverage now, coverage at last accrual)`, a withdraw landing first
retro-charged the WHOLE elapsed window at the post-withdraw coverage — up to a
full window of avoidance-rate interest on coverage the borrower actually had.
`DeploymentVaultBase.withdraw` / `redeem` therefore fire
`_pokeCoverageAccrual(owner_)` (modifier `pokeCoverageAccrual`, seam interface
`ICdpAccruePoke`): read `venueCoverageClaimedBy(owner_, address(this))` and, if
this vault holds the stamp, `accrue(owner_, [positionId])`.

Two properties are load-bearing:
- **Runs OUTSIDE the vault's `nonReentrant` guard** — declared ahead of
  `nonReentrant` in the modifier list. `coverageOf` returns 0 while the guard is
  entered (read-only-reentrancy charge-side fallback), so a poke fired from
  inside the guard would report ZERO coverage and stamp
  `coveredAtLastAccrual = 0` — strictly worse than doing nothing. Safe because
  `cdpContract` is factory-wired (never user-supplied), `Cdp.accrue` is itself
  `nonReentrant`, and everything reachable from it is either a STATICCALL view
  or the `onlyCdp` `Debt.recordAccruedInterest` (no callbacks, no transfers);
  and because the poke is the FIRST statement, no vault state has yet been read
  or cached.
- **Best-effort, never blocking.** Skipped when `cdpContract` is unset or
  code-less (the extcodesize precheck on a value-returning call reverts in the
  CALLER, where `try/catch` cannot reach it) and when the stamp is 0 (no wasted
  gas for non-participants). Stamp-read and `accrue` are both gas-capped
  (`EXT_VIEW_GAS` / `ACCRUE_POKE_GAS = 800_000`) and wrapped in `try/catch`; an
  uncapped call that OOG'd would consume 63/64 of the remaining gas and strand
  the withdrawal even though `catch` ran. Every failure mode degrades to exactly
  the pre-R4 behavior — the charge side.

| Edge | Call | Auth | Anchor |
|---|---|---|---|
| deploy → cdp | `setDeploymentVaultFactory(factory)` | owner, SET-ONCE | CS-1 / HP-A16 |
| cdp → factory | `canonicalVenue(vault)` via `ICanonicalVenueSource` seam | — (view, gas-capped try/catch) | CS-1 |
| cdp → vault | `coverageOf(owner)` via `ICarryCoverage` seam | — (view, gas-capped try/catch) | CS-1 |
| vault → cdp | `venueCoverageClaimedBy(owner, self)` then `accrue(owner, [pid])` via `ICdpAccruePoke` seam, on `withdraw` / `redeem` | — (permissionless, gas-capped try/catch, pre-guard) | R4 |

**V-EXT-CODE-1 — code-less high-level-call boundary.** A Solidity high-level
call performs caller-frame code/returndata validation that a surrounding
`try/catch` cannot contain. The tolerant calls covered by V-EXT-CODE-1 probe
`target.code.length` first and take their documented fallback; mandatory
fee-sacrifice elections fail closed instead of paying an unsacrificed amount.
The CuratorVault recall is the value-moving edge case: with a code-less paired
converter, STEP 1 may still serve its existing CDT buffer, but STEP 2 does not
pull idle/venue assets that cannot be converted (`CuratorVault.sol:1608-1655`).
The wired class detector is `scripts/check-trycatch-codesize.py`; focused
boundaries live at `test/VolatilityTracker.t.sol:112`,
`test/DiscoVault.t.sol:624`, and `test/CuratorVault.t.sol:756`.

---

## Appendix A — File index

Spec layer:
- `/Users/EBmic/membrane-solidity/specs/AUTONOMOUS_COLLATERAL.md` —
  canonical for §3 of this document.
- `/Users/EBmic/membrane-solidity/specs/BAD_DEBT_WATERFALL.md` —
  canonical for §2.
- `/Users/EBmic/membrane-solidity/specs/CAPITAL_LOSS_SURFACE.md` —
  Cat A/B mitigation table referenced by INV-1.
- `/Users/EBmic/membrane-solidity/specs/SPEC_MAP.md` —
  invariant → Rust file:line index.
- `/Users/EBmic/membrane-solidity/specs/quint/solidity_lift/*.qnt` —
  Quint encodings of §2 and §3 properties.
- `/Users/EBmic/membrane-solidity/specs/lean/MembraneSpec/Arithmetic/` —
  7 theorem files on math primitives.

Audit layer:
- `/Users/EBmic/membrane-solidity/audit/PHASE-M-AGGREGATE.md` —
  Phase M findings.
- `/Users/EBmic/membrane-solidity/audit/PHASE-N-TRACK-AGGREGATE.md` —
  Phase N + Tracks 1-2 closure summary.
- `/Users/EBmic/membrane-solidity/audit/PHASE-N0-REENTRANCY.md` —
  source for §6.
- `/Users/EBmic/membrane-solidity/audit/PHASE-N1-INVARIANTS.md` —
  source for §5 wiring tables.

Code layer:
- `/Users/EBmic/membrane-solidity/contracts/` — 17 organ contracts.
- `/Users/EBmic/membrane-solidity/contracts/invariants/Invariants.sol` —
  canonical `InvariantId` enum (§5).
- `/Users/EBmic/membrane-solidity/contracts/lib/Constants.sol` —
  `P_const` source of truth (§3.8).
- `/Users/EBmic/membrane-solidity/contracts/lib/AccessControl.sol` —
  two-role split + 14d+2d timelock infra.

Per-contract verbose specs (siblings of this file):
- `01-cdp.md`, `02-debt.md`, `03-transmuter.md`, `04-ltv-disco.md`,
  `05-collateral.md`, `06-oracle.md`, `07-liquidation-engine.md`,
  `08-liq-queue.md`, `09-auction.md`, `10-revenue-distributor.md`,
  `11-acquisition.md`, `12-staking.md`, `13-vesting.md`,
  `14-points-system.md`, `15-system-discounts.md`, `16-governance.md`,
  `17-twal-oracle.md`.

This document is the protocol-level entry; the per-contract specs
ground each invariant above in code-level detail.


### Points and pooled management integration (owner decision 2026-09-08)

Current `CuratorVault` remains the sole external-venue pool, created through
`RuleVaultFactory is CuratorVaultFactory`; its carry, containment, recall,
redemption φ and arrears behavior are preserved. Curator alignment is now live
through the vault's fixed delegatecall facet and namespaced storage;
the current loss, fee, skin, vesting, and authorization obligations are
V-CVI-1 through V-CVI-8 in §10.4
(`contracts/vaults/CuratorVault.sol:573-591,779-842,922-1029,1083-1155`;
`contracts/vaults/CuratorIncentiveFacet.sol:18-309`).
The additional factories are
`DiscoVaultFactory` for pooled MBRN backing management and `TrancheVaultFactory`
for pooled CDT tranche management. Both inherit `AlignedVaultBase` and explicitly
report `redemptionCapable() == false`; listing them does not grant carry coverage.
Their shared points/fee/affiliate/loss machinery is specified in
`03-auxiliary-economic.md` §6.4quinquies–sexies. The older external-venue template
is historical source at commit `5b24a291`; no separate VenueVault is deployed or
compiled.

`CuratorRegistry.recordPayment` preserves the current template's existing
transfer-then-record flow and accepts only the listed vault itself
(`contracts/CuratorRegistry.sol:620-684`).
`settlePayment` remains the atomic registry boundary for a listed vault that
approves CDT: one pull, one revenue attribution, and one `_recordPayment` call.
CuratorVault does not use that pull boundary: it transfers CDT once and calls
`recordPayment` once, while `owedProtocol`, consumed allowance, carried remainder,
and φ remain on their existing exact-once paths
(`contracts/vaults/CuratorVault.sol:922-1029,1173-1215`;
`contracts/CuratorRegistry.sol:620-684,798-827,997-1129`).
DiscoVault/TrancheVault have no protocol-payment leg; their ordinary reward
settlements do not call either registry payment method. Source:
`contracts/CuratorRegistry.sol` (`recordPayment`, `settlePayment`),
`contracts/vaults/DiscoVault.sol` (`processRevenue`),
`contracts/vaults/TrancheVault.sol` (`settle`), and
`script/DeployFullSystem.s.sol` (`_wireCurator`).
