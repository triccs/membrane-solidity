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
and isolate actual child-venue redemption failures behind venue-address-keyed
12-hour retry timers.

### 10.1 Organs {#curator-organs}

- **`CuratorVaultFactory`** (`contracts/CuratorVaultFactory.sol`) — trivial
  CREATE2 factory. The deployment script splits
  `type(CuratorVault).creationCode` into two external immutable runtime stores
  before constructing the factory. Each store prefixes its shard with a STOP
  sentinel so an arbitrary shard boundary cannot begin with EIP-3541's
  forbidden `0xEF`; `_curatorVaultInitCode` copies both shards from offset one,
  reconstructs the exact template bytes, appends
  `abi.encode(params, deploymentVaultFactory, sharedIncentiveFacet)`, and enforces the 49,152-byte
  EIP-3860 initcode ceiling (`contracts/CuratorVaultFactory.sol:8-25,62-73,96-123,172-199`;
  `script/DeployFullSystem.s.sol:636-649`).
  `createCuratorVault(params, salt)` then deploys that exact reconstruction with
  CREATE2 and records `isCuratorVault[addr]=true`; prediction hashes the same
  reconstruction, so the split changes neither predicted addresses nor deployed
  vault code (`contracts/CuratorVaultFactory.sol:125-170`). The factory commits
  to the reconstructed template's length and hash; production conformance checks
  those values against that build's `type(CuratorVault).creationCode` for the
  specific deployed factory (`contracts/CuratorVaultFactory.sol:62-67,105-123`;
  `script/DeployFullSystem.s.sol:1572-1577,1605-1615`). `isCuratorVault` records
  provenance immediately, while `isFactoryVault` remains false until that
  instance's temporary setup owner is removed
  (`contracts/CuratorVaultFactory.sol:75-82,140-157`). Constructor-based
  CuratorVaults have no proxy or upgrade path; the external-store commitment is
  the deployment-time template check, rather than the funded proxy conformance
  probe used by `DeploymentVaultFactory`. For each paired-asset CuratorVault,
  the same creation transaction deploys and records one immutable
  `CuratorBondEscrow` bound to the predicted vault, Registry, and paired asset;
  CDT vaults retain a zero escrow (`contracts/CuratorVaultFactory.sol:145-164`).
- **`CuratorRegistry`** (`contracts/CuratorRegistry.sol`) — the economic organ:
  listing (factory-gated), CDT bonds → AUM-cap curve, segmented declared-APR
  allowance, and observed-funded/phi redemption ranking in bounded 0.1%-point
  bands. Actual payments are cumulative observability only and cannot buy rank.
  SET-ONCE wired to the RevenueDistributor + factory + redemption engine +
  Transmuter (W3). Bond-curve / bucket-width are **code constants with no setters**
  (`specs/CAPITAL_LOSS_SURFACE.md` HP-A1/A2). Also implements
  `IAvoidanceRateSource` (W3, HP-35b): `avoidanceRate()` returns the stored,
  floor-rounded band-weighted mean of the cheapest 9% of matured eligible
  Transmuter exposure, including a partial boundary band. Every positive live
  exposure remains independently redeemable at its effective observed/phi
  band; the $5 floor affects avoidance weight only. The rate is seeded to 1%
  and holds the last valid value when selected discovery depth is zero
  (`contracts/CuratorRegistry.sol:945-972,1293-1373`;
  `contracts/CuratorRateIndex.sol:155-165,288-358,427-468`).
  Factory recognition and `list(vault)` remain permissionless. Listing a
  primary CuratorVault-factory instance automatically sets
  `incentivesEnabled[vault]`; there is no registry-owner approval or disable
  switch. Instances recognized only by an extra factory remain listable for
  shared AUM/discovery plumbing with incentives disabled, pending a separate
  family-specific model (`contracts/CuratorRegistry.sol:239-245,533-569`;
  `test/CuratorRegistry.t.sol:268-285`;
  `test/PointsPooledRegistryIntegration.t.sol:120-125`). PointsSystem enforces
  that factory-derived bit on curator, affiliate, and listed-vault loss reports
  (`contracts/PointsSystem.sol:581-690,721-735`).
  Primary paired-asset vaults also use their factory-created escrow for a
  separate native-paired bond and lender-bridge reserve. Registry AUM admission
  resolves and validates the factory's canonical escrow, then delegates both
  ceil-rounded reserve calculations and the combined live-backing check to that
  escrow. The bridge ledger credits nontransferable shares to the curator active
  when funded and has its own fourteen-day-plus-two-day withdrawal window. This
  does not replace the legacy CDT reputation bond used by the curve and existing
  loss machinery
  (`contracts/CuratorRegistry.sol:638-670,821-838,1500-1516`;
  `contracts/vaults/CuratorBondEscrow.sol:50-81,130-208,345-468,470-560,754-761`).
  Every primary CuratorVault ordinary rate increase is vault-scoped pending
  state for seven days while the old rate remains active. Replacing it restarts
  the notice; declaring at or below the active rate clears it, with equality a
  no-op and a decrease immediate subject to the active φ downward lock. A
  φ-forced avoidance-rate increase remains immediate. The pending state survives
  curator succession and may be activated permissionlessly or by the existing
  settlement, APR, observed-rate refresh, and redemption checkpoint paths. Late
  activation splits allowance exactly at the original deadline, preserves one
  division remainder, and retains saturation semantics
  (`contracts/CuratorRegistry.sol:816-860,1094-1122,1150-1170,1374-1420`;
  `contracts/CuratorPhiFacet.sol:58-118,261-271`;
  `contracts/lib/CuratorPhiStorage.sol:20-28`).
- **`DirectVenueFamilyFactory` / `DirectVenueFamilyBinding` (dormant
  provenance foundation)** — one permissionless, ownerless factory fixes one
  family ID, version, capability byte, and finality-profile hash, then deploys
  the embedded binding creation code directly with CREATE2. The child stores
  the creating factory plus family, venue, asset, capability, finality, and
  semantic-configuration facts as immutables; required venue/terminal and
  nonzero optional asset addresses must carry runtime code
  (`contracts/vaults/DirectVenueFamilyFactory.sol:7-25,37-76,79-135`;
  `contracts/vaults/DirectVenueFamilyBinding.sol:6-24,26-64,89-91`). The
  semantic hash intentionally excludes factory identity. Canonicality requires
  the selected factory's exact mapping, the child's immutable factory, and
  current-versus-registered runtime codehash together; `conforms` alone cannot
  admit a child (`contracts/interfaces/IDirectVenueFamilyBinding.sol:4-31,63-65`;
  `contracts/vaults/DirectVenueFamilyFactory.sol:122-130`). Neither contract
  holds assets or executes a venue, and neither is wired into deployment,
  CuratorVault admission, or any production call path. Concrete family
  selectors, capability values, finality predicates, custody implementations,
  deployment, and wiring remain later slices.
- **`SynchronousTerminal4626Factory` / `SynchronousTerminal4626` (dormant
  executable family)** — an ownerless, permissionless direct-CREATE2 factory
  deploys a one-layer terminal ERC-4626 child. The child is itself the
  factory-authenticated custodian, with the venue and terminal asset fixed in
  immutable provenance and both intermediate/bridge assets fixed to zero
  (`contracts/vaults/SynchronousTerminal4626Factory.sol:7-24,34-93`;
  `contracts/vaults/SynchronousTerminal4626.sol:14-16,43-116`). Deposits and
  exits trust exact measured token/inner-share deltas rather than venue return
  values, clear the transient venue allowance to zero, derive the unchanged
  `authenticatedInnerShares()` ABI directly from `totalSupply()`, and leave raw terminal or inner
  share donations inert. `withdraw` is exact-or-revert; `redeem` retires the
  exact inner rights even when a successful quote proves zero value. Failed or
  gas-griefed bounded inner quotes remain distinct from known zero and cannot
  retire rights. Conversion, deposit-preview, and withdrawal-preview views
  forward the matching canonical inner ERC-4626 selectors while execution
  remains measured (`contracts/vaults/SynchronousTerminal4626.sol:120-139,151-199,199-301,316-414`).
  Shares are nontransferable (`contracts/vaults/SynchronousTerminal4626.sol:303-314`).
  Selected-factory mapping, immutable child factory, and registered/current
  runtime codehash form the admission provenance conjunction; that proves the
  child implementation, not the external venue's semantics. No production
  deployment, wiring, or admission consumes the family. Funded/fork
  candidate-conformance remains required before activation. The derivation and
  family suites pass 7/7 and 13/13; exact ABI is unchanged. Cold direct gas is
  13,731 for `maxWithdraw` and 94,144 for `withdraw`, and child runtime is 9,350
  bytes. Gas is diagnostic only. Post-edit mutation and composition/provenance
  gates remain pending; removal changes layout/codehash/CREATE2/initcode and is
  fresh-deployment-only (`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:260-423`;
  `test/SynchronousTerminal4626Family.t.sol:185-519`).
- **`StreamingClaim4626Factory` / `StreamingClaim4626` (dormant pull-only
  executable family)** — an ownerless permissionless direct-CREATE2 factory
  fixes one controller, venue, terminal asset, runtime codehash, and exact
  `request(uint256)`, `claim(uint256,address)`, and
  `status(address,uint256)` profile. Each child permits one controller-opened
  request at a time and permanently consumes its native request ID. START
  retires exact authenticated venue shares, burns the same nontransferable child
  shares, and opens one child-owned `AsyncExitLedger` ticket with
  controller-supplied basis (`contracts/interfaces/IStreamingClaimVenue.sol:4-9`;
  `contracts/vaults/StreamingClaim4626.sol:19-140,243-355`). Permissionless
  progress must strictly reduce the exact stored native remaining claim,
  preserve unrelated active shares, and measures only the in-call net terminal
  receipt. Partial receipts remain unclassified until objective
  `terminal && remainingClaim == 0`; token balance, return value, or donation
  alone cannot prove progress or finality
  (`contracts/vaults/StreamingClaim4626.sol:357-412`;
  `test/StreamingClaim4626Family.t.sol:345-521`). The profile has no push,
  cancellation, cooldown, re-kick, intermediate, reward, admin/upgrade, or
  production path. Fixed-gas/exact-return calls bound venue behavior. Activation
  requires repeated-partial candidate conformance, immutable implementation
  identity beyond proxy runtime codehash, and an in-flight controller-accounting
  integration that journals each net venue ingress/egress exactly once. Its
  inherited net-realizable, limit-aware quotes are not an unqualified ERC-4626
  compliance claim (`contracts/vaults/StreamingClaim4626.sol:178-281,460-529`;
  `test/StreamingClaim4626Family.t.sol:276-657`). The focused suite passes
  15/15; cold request/partial-progress gas is 469,406/150,183, and child/factory
  runtime is 12,804/23,720 bytes (856 bytes below EIP-170).
- **`AuctionStreaming4626Factory` / `AuctionStreaming4626` (dormant push-only
  auction family)** — the factory reconstructs exact child creation code from
  two immutable STOP-prefixed stores and deploys a controller/venue/terminal
  binding with CREATE2. A stable native work root owns the monotone
  cumulative-paid receipt authority across retired per-attempt IDs. START
  retires exact inner shares; permissionless CHECKPOINT forwards only the
  native counter delta and settles only at objective terminal state; REKICK
  preserves root, remaining work, and cumulative payment while replacing an
  expired attempt (`contracts/vaults/AuctionStreaming4626Factory.sol:7-185`;
  `contracts/vaults/AuctionStreaming4626.sol:332-586`). Active NAV is the
  reserve-aware value of authenticated inner shares only, pending/inert assets
  do not inflate it, and controller deposits remain live during an auction.
  Exact rollback and reentrancy coverage includes taxed/token-callback delivery,
  malformed/gas-griefed venue calls, contradictory status, runtime mutation,
  and invalid re-kick transitions (`test/AuctionStreaming4626Family.t.sol:411-704`).
  Venue calls are bounded, while token behavior remains a candidate-conformance
  caveat and controller integration needs an in-flight guard. The family is
  unwired and undeployed. Its 22/22 focused tests plus 256 fuzz runs pass; cold
  start/checkpoint/re-kick gas is 697,221/147,275/155,216. Child/factory runtime
  is 16,687/3,496 bytes and argument-inclusive initcode is 25,549/29,969 bytes.
- **`PushStreaming4626Factory` / `PushStreaming4626` (dormant direct
  push-streaming family)** — immutable CREATE2 provenance binds one controller,
  venue, terminal asset, capability `0x11`, and the exact request/status profile.
  Only the controller deposits or requests; checkpointing is permissionless.
  The venue-native monotone `cumulativePaid` counter for the exact request is the
  sole receipt authority, so immediate and repeated pushes are recognized while
  donations and unrelated transfers remain inert. Objective native terminal
  state with zero remaining units alone settles; zero-pay state progress is
  valid. Active NAV values authenticated live venue shares and stays open to
  controller deposits during a request (`contracts/interfaces/IPushStreamingVenue.sol:4-14`;
  `contracts/vaults/PushStreaming4626.sol:191-295,309-461`). Activation requires
  a direct immutable venue that atomically increments the matching counter only
  for exact request payments, ignores ambient transfers, and permanently freezes
  terminal/counter state. ERC-20 custody cannot authenticate sender provenance,
  and runtime codehash alone cannot prove mutable storage policy. The family has
  no timeout, claim call, cancellation, re-kick, deadline, intermediate, reward,
  admin, or production wiring. Its 21/21 tests plus 256 fuzz runs pass; the
  shared ledger passes 17/17 plus 10,000 fuzz. Cold request/checkpoint gas is
  512,576/130,982; child/factory runtime is 13,659/3,497 bytes, creation is
  22,280/26,796 bytes, and argument-inclusive initcode is 22,504/26,924 bytes.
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
  Each CuratorVault immutably pins the exact `DeploymentVaultFactory` supplied
  by its own factory. Activating a new nonzero venue cap asks only that pinned
  factory's `isFactoryVault(venue)`; a self-attested venue or an identical child
  from another factory cannot enter the queue
  (`contracts/vaults/CuratorVault.sol:563-586`;
  `contracts/vaults/CuratorIncentiveFacet.sol:44-52,109-126`;
  `test/CuratorVenueProvenance.t.sol:42-109`). This establishes lineage, not a
  frozen template set: `DeploymentVaultFactory.registerImplementation` remains
  owner-only and mutable during the prelaunch ownership window
  (`contracts/vaults/DeploymentVaultFactory.sol:57-65,114-124`). A launch-time
  template freeze or ownership renunciation is therefore a separate unresolved
  deployment decision, not an invariant of this admission check.
  **Curator incentive facet:** the factory creates one fixed shared facet and
  passes its address to every vault constructor, which stores it once in the
  namespaced layout and initializes it by `delegatecall`; the facet rejects
  direct calls through an immutable self-address guard
  (`contracts/vaults/CuratorVault.sol:573-584,1098-1106`;
  `contracts/vaults/CuratorIncentiveFacet.sol:32-73`). Its state is isolated at
  `keccak256("membrane.curator.vault.incentives.v1")` in
  `CuratorIncentiveStorage.Layout`, including curator proposal, affiliate,
  own-share TWA, four fee buckets, per-venue and total deployed principal, one
  vault-wide loss incident, and retryable pending loss
  canonical paired-asset scaling, and fractional curator-fee carry
  (`contracts/vaults/CuratorIncentiveStorage.sol`). A third-party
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
- **`AsyncExitLedger`** (`contracts/vaults/AsyncExitLedger.sol`) — dormant,
  immutable, no-custody accounting satellite bound to one vault. Its per-ticket
  capability bitset is fixed at open and composes request/claim, cooldown,
  cancellation, auction re-kick, and push modes. Tickets retain exact native
  `uint256` raw facts for retired receipt units, reserved basis, terminal and
  intermediate receipts/conversions, bridge advance, beneficiary, venue-scoped
  external keys, attempts, and soft staleness
  (`contracts/interfaces/IAsyncExitLedger.sol:8-57`;
  `contracts/vaults/AsyncExitLedger.sol:155-209`). Positive reserved basis requires
  nonzero retired receipt units, so no principal basis can be opened without its
  carrying venue claim units (`contracts/vaults/AsyncExitLedger.sol:166-168`).
  External keys remain consumed
  permanently per venue, including after re-kick; stale status never erases the
  claim (`contracts/vaults/AsyncExitLedger.sol:117-127,268-287,376-379`). Bridge
  advances are raw curator-funding facts and do not update venue
  `lastProgressAt` (`contracts/vaults/AsyncExitLedger.sol:259-266`). Partial
  cancellation restores floor-pro-rata basis and exact full return absorbs all
  residue; only fulfilled basis is classified. Settlement and cancellation require
  no outstanding intermediate units, but the bound vault remains responsible for
  attesting that no native venue claim remains before final classification
  (`contracts/vaults/AsyncExitLedger.sol:298-358,385-388`). No production factory,
  CuratorVault, DeploymentVault, or venue calls this ledger, and it performs no
  token movement. Flex is a potential later adapter use, not current wiring
  (`docs/CS3-GAIN-CAP-ACCOUNTING-DESIGN.md` §3.5-3.6).
- **Protocol-payment delivery facet extraction (PORT-ONLY, V7 scoped native verified 2026-10-31).** Positive `actual` delivery uses typed delegation from guarded `CuratorVault.settleProtocolPayment` to existing `CuratorIncentiveFacet.deliverProtocolPayment`. Canonical asset/CDT/Registry/tracker/distributor bindings pass as arguments. Recognition, idle, arrears, curator priority and baseline accounting remain in the vault. Facet `delegated` execution has no inner guard and retains vault custody and Registry caller identity. CDT transfer/record or paired approve/convert(false)/approve-zero/native-debit/CDT-transfer/record ordering is preserved. Shared `ITransmuteSwap` keeps the old signature, with no new public vault selector or fallback. Seven standalone boundary tests and strengthened custody assertions passed. Combined scoped native evidence is 205 selected tests across 11 suites (93 main + 112 legacy), both local simulations exit 0, eight runtimes/seven static argument-inclusive initcode checks pass, and CuratorVault is 24,192 bytes (384 margin). Six focused compiled selector pairs and source-only exit 0 do not establish the full compiled selector gate; tested dynamic constructor success/oversized-input rejection establishes no universal numeric bound. Dormant scan seven edges and current default master-target precommit Rust drift 372 diagnostics (359 missing references + 13 history-selected metadata lines) remain red/unwaived; no full CI/formal/new coverage/new gas/full Carry/Stage-5/deployment or economic decision follows (`contracts/vaults/CuratorVault.sol:961-1058`; `contracts/vaults/CuratorIncentiveFacet.sol:330-360`; `contracts/interfaces/ITransmuteSwap.sol:11-13`; `test/CuratorProtocolDeliveryBoundary.t.sol:113-202`; `docs/CS3-KEEPER-RESERVE-CUSTODY.md`).
- **Optional manual Keeper reserve custody (PORT-ONLY, scoped native verified 2026-10-31).** Factory-pinned deterministic reserve-ledger clones are mapped before vault CREATE2 and initialized afterwards. The vault constructor appends factory/ledger references and an operation nonce in incentive storage. A lazy permanent escrow pins vault, canonical registry→Transmuter paired token and reserve ledger. Recognized vault species/bindings authenticate voluntary funding without admission/ownerlessness/drawTracker eligibility. Four vault and incentive facades forward without preguard external/value effects into supply-facet delegated/nonReentrant entrypoints in vault context. Immutable factory-only CuratorEscrowDeployer holds both escrow creation bytecodes without changing factory maps/salts/auth. Sponsor tokens mint active-tenure ledger shares only after exact transfer checks. Historical tenure owners withdraw through existing clocks, locks, floor and caps with exact escrow debit/recipient credit. Direct donations stay unbooked and held balance remains at least booked reserve. Withdrawal does not depend on current registry/admission/curator. Work-budget spending, source-authenticated fee routing and keeper payout remain unexposed. V7 custody fuzz passed 10,000 runs with seed 0x5c3 (ten other properties: 256 each). Isolated guard baseline passes/comparison fails as intended with production guard retained; no campaign percentage. Scoped native evidence and retained failed attempts are in the memo; no full CI/formal/new coverage/new gas/full Carry/Stage-5/deployment result follows (`contracts/CuratorVaultFactory.sol:243-267,327-367`; `contracts/vaults/CuratorVault.sol:609-620,1127-1172`; `contracts/vaults/CuratorIncentiveStorage.sol:114-116`; `contracts/vaults/CuratorIncentiveFacet.sol:136-152`; `contracts/vaults/CuratorSupplyFacet.sol:115-245`; `contracts/vaults/CuratorEscrowDeployer.sol:9-28`; `contracts/vaults/KeeperExecutionReserveEscrow.sol:15-49`; `docs/CS3-KEEPER-RESERVE-CUSTODY.md`).
- **`KeeperExecutionReserveLedger`**
  (`contracts/vaults/KeeperExecutionReserveLedger.sol`) — no-custody accounting,
  per-vault contribution, withdrawal, and keeper-execution facts. The following
  ABI and gas figures describe the earlier processed-derivation baseline, not
  the current tenure-share extension. Successful
  withdrawals and executions require a positive amount and retain that amount
  permanently, so their mappings now use 1 storage word per operation instead
  of an amount plus a redundant processed word. The raw `withdrawalFacts` and
  `executionFacts` getters keep their exact `(uint256 amountNative, bool
  processed)` return shape and derive `processed` as `amountNative != 0`.
  Execution identity remains the ordered
  `keccak256(abi.encode(ticketId, executionId))` pair. The public 36-entry ABI,
  auth→identity→nonzero→replay/conflict→reserve→write/event order, exact replay
  after depletion, conflict precedence, events, aggregates, contribution
  behavior, and conservation semantics are unchanged
  (`contracts/interfaces/IKeeperExecutionReserveLedger.sol:4-52`;
  `contracts/vaults/KeeperExecutionReserveLedger.sol:35-36,99-218`). The
  focused proof passed 12/12 at 10,000 fuzz runs, legacy 13/13, Stage-5
  composition 11/11 at 10,000, provenance 30/30, and both targeted mutation
  campaigns 25/25; fresh review was clean. The exact same-source paired harness
  at `/private/tmp/keeper-processed-gas-measure` passed 13/13 on the parent
  rerun with identical digest `0x336645...bf17b`. First withdrawal/execution
  writes each saved 22,381 gas (73,842 → 51,461 and 74,639 → 52,258), while
  exact replay after depletion saved 2,112 on each path (7,661 → 5,549 and
  7,755 → 5,643). First/cached withdrawal reads moved 5,621/1,660 →
  3,512/1,551 (-2,109/-109), and execution reads moved 5,722/1,764 →
  3,613/1,655 (-2,109/-109). Creation/runtime size fell 3,121/3,075 →
  2,981/2,935 bytes (-140/-140). The `vm.cool` labels describe a same-test
  paired diagnostic, not proof that every slot was cold or warm; gas is
  secondary evidence and did not drive correctness. No production contract or
  deploy script constructed or mutated the ledger in that historical optimization.
  The compaction itself added no activation or wiring
  (`test/KeeperOperationProcessedDerivationEquivalence.t.sol:145-489,587-650`;
  `mutation_campaign/KeeperProcessedDerivationPost/REPORT.md`).
  The current extension credits contributions to the active curator tenure,
  records nontransferable shares and historical pre-spend owner checkpoints,
  requires a ticket/execution-specific budget lock before each productive
  debit, and guards vault-authenticated withdrawals with a 14-day cooldown,
  exact half-open 2-day window, live owner value, enabled floor, and surviving
  job locks. Partial execution retains only the request's unburned shares in
  the original window; the native-value snapshot prevents later funding from
  inheriting eligibility through mint rounding. The old
  ownerless withdrawal selector now reverts. Full reserve depletion closes
  live shares while preserving prior owners' execution-loss facts across
  succession/refill. The ledger holds no tokens and pays no recovery. Current factory and SupplyFacet
  production paths wire manual contributions, configuration and historical withdrawals,
  without source-fee routing or work spending. Historical focused reserve tests
  passed 15/15, including four bounded 256–257-run fuzz properties. Getter
  compatibility passed 2/2 and dormancy self-tests passed 320 activation shapes.
  The current production scan is red with seven unfinished activation edges (`test/KeeperExecutionReserveLedger.t.sol`;
  `test/KeeperOperationProcessedDerivationEquivalence.t.sol`).
- **`KeeperWorkRootLedger`**
  (`contracts/vaults/KeeperWorkRootLedger.sol`) — dormant, no-custody K2 fact
  journal. A vault-bound caller commits each work root's immutable fee-funded
  ceiling and per-stage base maxima once. Ordered `(vault, root, stage,
  attempt/progress index)` action keys exclude quote version; START and FINALIZE
  use index zero, while PROGRESS and REKICK use distinct positive indices.
  A source yield lot fixes one venue recognition identity and a cumulative
  `floor(grossYield * 500 / 10_000)` allowance. Fee-derived credits consume both
  that lot's allowance and the work root's frozen fee ceiling once; voluntary
  base and supplemental credits have distinct provenance. A paid START requires
  the full configured FINALIZE base budget to have been locked in the journal;
  progress and re-kick actions cannot consume that action's budget. Voluntary
  zero-reward START and FINALIZE facts remain recordable without funding. A
  successful action key records at most one payment; changing quote version
  cannot reopen it. The ledger does not hold assets or authenticate source
  yield, productive work, physical budget locks, quote curves, priority, or
  payouts. Later source-linked reserve recovery is separately parked. Parent
  focused verification passes 9/9 including 256 fuzz runs; the expanded
  dormancy gate passes 320 activation shapes and its production scan is green
  (`test/KeeperWorkRootLedger.t.sol`; `scripts/check-carry-dormant-boundaries.py`).
  A separate test-only atomic coordinator checks exact FINALIZE fact/reserve
  lock equality before paid START, full rollback on late rejection by either
  journal, one-time START/FINALIZE debits, source-credit replay and allowance,
  and historical tenure ownership after depletion/refill. Its 10/10 focused
  tests do not prove physical assets or production work authentication
  (`test/KeeperWorkRootReserveComposition.t.sol`).
- **Production VC1 refill boundary** — `CuratorBondEscrow.contributeBridge`
  credits exact paired assets to live bridge backing and mints active-curator
  shares without reducing `bridgeDeficit`. The same received unit therefore
  cannot also repay an old recovery claim. New paired vaults have a factory-
  pinned, escrow-bound recovery ledger; bridge contributions and withdrawals
  journal live share ownership, and the escrow's lender-yield debit journals
  the actual clipped loss before full-depletion epoch reset. Journal failure
  reverts the escrow transaction. No production `CuratorVault` path yet calls
  that lender-yield debit, so this is a debit-capable substrate, not live
  lender-yield funding. An unactivated explicit `CLAIM_REPAYMENT` executable
  now enforces exact receipt, FIFO funding, separate historical custody, and
  exact excess refund. The one-argument refill remains compatible. Recovery
  payout, BD1-directed recovery, R46 later-advance ownership, and atomic
  activation remain unbuilt
  (`contracts/CuratorVaultFactory.sol`; `contracts/vaults/CuratorBondEscrow.sol`;
  `test/CuratorBridgeRecoveryBO1.t.sol`).
- **`BridgeRecoveryLedger`**
  (`contracts/vaults/BridgeRecoveryLedger.sol`) — dormant, no-custody BO1/VC1
  ownership facts for one future CuratorVault bridge. Each positive named debit
  fixes an immutable ownership epoch, checkpoint, total-share denominator, and
  native amount. Per-owner checkpoint history remains readable after full
  depletion closes the live epoch, so a successor refill cannot capture an old
  recovery lot and an old owner cannot capture the successor's live shares.
  Named-lot funding changes only current recovery due, segregated recovery
  backing, and each lot's cumulative funded prefix; it never changes live
  shares. Owner targets use overflow-safe cumulative-prefix flooring, making the
  final target independent of funding installment partition. Owner reads use a
  binary search over that owner's history, while batch funding and target reads
  are capped at 32 caller-supplied lot IDs. Authenticated source proceeds fund
  only their source-linked loss lot; unattributed repayment funds the oldest
  outstanding lots first, requiring each nonfinal lot in a page to be completed
  before the next lot is funded. T39 caps `CLAIM_REPAYMENT` at remaining
  `bridgeDeficit` and refunds only the excess above that cap; the unactivated
  escrow candidate enforces exact transfer and custody while the ledger itself
  remains no-custody. Separately, this dormant ledger caps funding by the
  remaining historical lot debit and `recoveryDueNative`. The candidate escrow
  checks exact due/deficit and backing/custody equality before and after a
  contribution, rejecting old counter-only funded state. Atomic activation
  remains a gate. The 32-lot page is only an execution bound; final repayment
  installment aggregation and fragmentation remain unsettled. T40 settles that
  BO1 native-atom allocation residue stays reserved
  in its historical loss lot for possible later cumulative funding. T41
  (2026-10-15) permits a historical contributor to start the fourteen-day
  withdrawal notice while unfunded, as notice only: it neither pays early nor
  reserves liquidity. Execution requires actual recovered paired assets,
  a matured notice, a current owner claim, and the aggregate live bridge floor;
  the half-open two-day execution window expires; funding after expiry requires
  a new notice. This is settled policy. The T41 clock-only implementation adds
  independent historical-owner request/read APIs; scoped native verification passed
  on 2026-10-31 after parent verification.
  The voluntary custody candidate remains unactivated and no payout route exists.
  Lender-tranche history key, installment aggregation and
  fragmentation policy, and lifetime-total/reset semantics remain open. The
  ledger exposes no payout or withdrawal. The factory now constructs and
  initializes one clone per paired vault, and its escrow alone journals share
  changes and debit facts. The candidate's recovery-funding call is rejected by
  the unchanged production boundary gate; payout remains dormant. The gate
  restricts initialization, ownership/debit recording, and construction
  (`contracts/interfaces/IBridgeRecoveryLedger.sol`;
  `contracts/vaults/BridgeRecoveryLedger.sol`;
  `test/BridgeRecoveryLedger.t.sol`;
  `docs/CS3-BRIDGE-RECOVERY-LEDGER.md`).
  Parent verified final formatted receipt `6893a34c…`: 153 tests across eight
  suites/seven roots, actual local FullSystem simulation, nine runtime/eight
  static argument-inclusive initcode checks. BO1 fuzz ran 10,000 cases and five
  properties 256 each, seed 0x5c3. No broadcast occurred. Tested source is base
  `168ff968` plus staged full diff `0c975b5a…`; no notice commit is assigned here.
  Full receipt/parent bindings and historical evidence are in the notice memo.
  This is scoped native evidence, not full CI or formal completion.
  The revised two-lot/two-owner notice model passed parent-verified
  typecheck, four scenarios, seven well-typed seeded failures and 200 random
  samples × 30 configured steps at seed 41031. The random run exited 0 without a reported
  violation, but complete trace output was not retained. It assumes entitlement and bounds time to 32 days + 1 second; no ownership
  arithmetic, overflow, custody, symbolic or L6 proof is claimed. T38 results
  and pins remain historical funding evidence. At T41 validation, the machine was
  ASSUMED with 88 canonical machines and six exported mirrors (three
  changed), global pins unchanged. Seven machine tests and comparison passed.
  Full source check is red 78 old errors/60 old warnings plus two expected
  landed-ASSUMED warnings, totaling 78 errors/62 warnings, all unwaived.
  Dormant 7/drift 372 baselines remain red and unwaived. No global repin, full
  Carry, gas improvement or Stage-5 promotion follows
  (`docs/CS3-BRIDGE-RECOVERY-LEDGER.md`, notice implementation section;
  `specs/SPEC_MAP.md`, BRL.notice rows).
- **R46 historical-owner index (scoped native verified)** — automatic unique
  ever-positive-owner enumeration and immutable loss-lot prefix passed scoped
  native verification. Tested source is base `8a1fa109` plus full-HEAD diff
  `bed284be6abe2e3104fc178c70ce0df4f9532749b2c867d0f2277d84a02576b1`;
  task commit/publication is tracked on the shared board. Prefix clients read one owner/count at a time and
  use existing historical weights. V-BRL-8 requires complete unique historical
  membership and prefix weights summing to the checkpoint denominator for
  ledgers indexed from initialization. Zero-weight entries are allowed; no
  migration/backfill is selected. This is prerequisite engineering for inactive
  reconciliation, not R46 completion or a new debit/payout/residue policy
  (`contracts/vaults/BridgeRecoveryLedger.sol:56-58,86-116,134-171,306-318`;
  `contracts/interfaces/IBridgeRecoveryLedger.sol:132-146`;
  `test/R46HistoricalOwnerIndex.t.sol`; index section of the bridge-recovery memo).
  Parent verified receipt 69852db1: 160 cases/eight roots/nine suites, 208 inputs,
  424 outputs/22 logs/nine ABI inventories, eleven absent groups, two 10k/five 256
  properties, nine runtimes/eight static initcodes; BridgeRecoveryLedger 6879/CV 24192.
  FullSystem was NOT run here; wiring unchanged, real factory suites passed.
  Earlier T41 FullSystem remains historical. No physical historical claims/payout,
  full CI/formal/R46 completion or activation follows. Full parent proof in memo.
  Parent verified 15 V2 model checks for `solidity_lift/historical_owner_index.qnt`
  (07bc0c0b): typecheck/six scenarios/Rust 10k×40 seed 460031/six expected QNT508
  controls including isolated reorder. Append-only ordering before first loss is
  now explicit; the old V1 aa2dc49b checks remain historical. Full hash/proof in memo.
  Fresh initialization/abstract checkpoints; no L6, Solidity-equivalence or full
  formal proof. Parent rehashed 208 compiler inputs unchanged; native 69852 stands.
  Canonical/source 89 machines preserve old 88/global pins, adding one ASSUMED
  three-state/six-transition machine. Parent 7 machine tests/compare 0 passed.
  Current conformance remains red 78 unchanged errors/68 warnings (prior 62 plus
  six existing-API triggers), all unwaived. Historical T41 canonical 88/78/62 and
  recorded parser drift 370/dormant 7 retain their original scope.
- **Inactive `BridgeFundingReconciler` (bounded model and scoped native checks verified)** —
  standalone custody-free allocation facts, permissionless start/process/seal.
  Fixed F1 and prior sealed F0/R0 produce cumulative owner deltas and residual
  source atoms; no physical claim or value route. Pages are canonical/consecutive,
  at most 32 entries per call, but each job walks the full historical prefix,
  including zero-weight past owners. Total catch-up cost/latency, coordinator
  scheduling and any future incentives are unverified. There is no live Keeper
  payment/eligibility integration. Funding may grow without global freeze under
  immutable historical dependencies; one active job per lot serializes facts only.
  Canonical ledger/factory/kernel provenance remains an integration gate: the
  constructor checks code-bearing self-reported identities, not canonicality.
  Native V2 29ec67a2 has 175 tests/nine roots/ten suites, ten runtimes/nine
  static initcodes and all interface selectors parent-verified. Reconciler
  runtime 5,683 bytes; ledger 6,879/CV 24,192. FullSystem was not run.
  Model V2 has 23 parent-verified checks; cf92fd12 stays historical/zero-phase. No R46/payout/floor/residue-spending/activation or
  full formal/CI acceptance follows (`contracts/vaults/BridgeFundingReconciler.sol:14-180`;
  `contracts/interfaces/IBridgeFundingReconciler.sol:8-88`;
  `test/R46BridgeFundingReconciler.t.sol`; funding-facts section of the bridge memo).
- **`LenderYieldAllocationLedger`**
  (`contracts/vaults/LenderYieldAllocationLedger.sol`) — dormant, no-custody,
  per-vault historical lender allocation. Liability creation fixes junior at
  `floor(80%)` and senior as the exact complement; LF1 funding applies the ratio
  to the cumulative funded prefix, so installment partitioning cannot move value
  between tranches. Each nonzero delta records a fixed earning-interval lot and
  allocates from `SacrificeLedger` share-time, not current balances or its
  current-supply paid-yield index. Whole-native plus `1e36` fractional accounting
  exposes AR1 residue, and a persistent cursor materializes at most 32 lots per
  user call (`contracts/vaults/LenderYieldAllocationLedger.sol:17-24,137-175,220-358,421-481`;
  `test/LenderYieldAllocationLedger.t.sol:260-371,485-561`). Liability-source
  replay and settlement-consumption replay are independent exact identities.
  There is no custody, claim, production caller, or production factory
  activation. `trancheAsset` remains opaque because production origin-vault →
  Transmuter-key mapping is still an owner decision. Production must derive one
  allocation from each canonical vault-liability record so the senior rounding
  complement cannot be recreated through duplicate semantic liabilities, and
  must authenticate an aggregation or installment-cardinality rule before
  funding can create permanent lots. The verified split and result compactions
  store each liability in 5 words instead of 9 and each allocation lot in 8
  instead of 12. The earlier split compaction moved each funding record 9 → 7
  words; origin derivation now moves it 7 → 6.
  The public `Liability` and `FundingRecord` ABI tuples, replay values, and events
  are unchanged: liability split fields are reconstructed from `totalDue` and
  `fundedNative`, while each historical funding delta and lot ID is reconstructed
  in O(1) from its cumulative prefix and `firstLotId`. The two senior aggregate
  roots are removed; the junior roots remain so global views preserve the sum of
  per-liability floors instead of globally rerounding (`contracts/vaults/LenderYieldAllocationLedger.sol:35-69,193-205,290-314,398-439,602-613`;
  `contracts/interfaces/ILenderYieldAllocationLedger.sol:7-30,78-83,119-123`).
  Allocation lots retain identity/time, amount/share-seconds, and both index
  terms; their four indexed/unallocated whole/fraction results derive with
  overflow-safe `Math.mulDiv`/`mulmod`. Funding views derive `originVault` from
  the immutable ledger vault. The 61/61 ABI, events, hashes, replay,
  materialization, aggregates, and lifetime semantics remain exact and no
  production activation or wiring was added
  (`contracts/vaults/LenderYieldAllocationLedger.sol:30-63,428-474,564-631`).
- **`CuratorYieldLiabilityLedger`**
  (`contracts/vaults/CuratorYieldLiabilityLedger.sol`) — dormant, no-custody,
  per-vault exact native-amount journal. `recordRecognitions` records amounts
  already computed by the production Registry/Vault gain-cap and APR-allowance
  path; `recordFunding` records an already-proven physical native-asset debit;
  `recordCancellations` records an already-selected permanent cancellation.
  Every record has its own exact-once source key and bounded cursor.
  `lenderYieldDue` is the sole current aggregate: recognition adds to it, while
  funding and cancellation subtract from it without selecting or iterating
  historical recognition lots. Historical facts remain queryable, but the
  journal stores no lifetime aggregate totals that could overflow after a fully
  cleared maximum-value cycle.
  The satellite does not derive amounts from APR, exposure, elapsed time,
  decimals, rounding residue, or curator tenure, and it cannot novate a vault
  obligation into personal curator debt. Registry/Vault remain the production
  amount authority. No production caller creates, funds, or cancels journal
  entries; cancellation therefore does not choose cross-leg priority. OP1
  activation remains unwired pending the atomic legacy `owedProtocol` cutover.
- **`CarryStage5ProvenanceManifest`**
  (`contracts/vaults/CarryStage5ProvenanceManifest.sol`) — dormant, read-only
  preview of the complete Stage-5 deployment provenance conjunction. Its
  constructor pins runtime codehashes and exact implementation addresses; for a
  candidate vault, `verify` requires the factory's five Carry satellite
  mappings and paired-vault BO1 recovery mapping, each EIP-1167 runtime
  codehash, and each clone's
  implementation/factory/vault identity to agree. It also requires initialized
  satellites, Carry links and asset/Registry bindings, and the
  factory-published liability authority address plus codehash. The BO1 clone's
  authorized escrow and the factory's escrow mapping must agree in both
  directions, including escrow vault, Registry, and paired asset
  (`contracts/vaults/CarryStage5ProvenanceManifest.sol:85-191,196-333`).
  The graph additionally proves canonical Registry↔factory/Transmuter,
  Transmuter↔SacrificeLedger, vault↔paired-asset, and exact paired-credit
  factory/implementation/authority bindings, including the paired-credit
  clone's EIP-1167 runtime (`contracts/vaults/CarryStage5ProvenanceManifest.sol:295-327`).
  Every probe is a 50,000-gas `staticcall` and succeeds only on exactly 32 bytes;
  revert, malformed, short, or oversized return data fails the status without
  escaping the view (`contracts/vaults/CarryStage5ProvenanceManifest.sol:14,357-389`).
  The primary factory now constructs and maps the dormant satellites, including
  paired-vault BO1 recovery. The manifest neither constructs satellites nor
  calls a mutator. The 41/41 focused tests and 12,128/16,226-byte
  runtime/creation measurements prove read-only graph conformance, not
  Stage-5 payment, recovery funding, or payout activation; owner-open economic
  choices remain parked (`test/CarryStage5ProvenanceManifest.t.sol:350-583`;
  `scripts/check-carry-dormant-boundaries.py`).
- **`PositionCarryExposureLedger`**
  (`contracts/vaults/PositionCarryExposureLedger.sol`) — dormant, no-custody
  E1 satellite retaining every Transmuter exposure increment by permanent ID,
  borrower position, and source CuratorVault. Recovery can retire only the
  named increment. Original and retired lifetime counters remain stored at the
  increment, position-vault, position, vault, and global scopes; live exposure
  is derived exactly as `original - retired` at every scope. The increment view
  already used that derivation, while the four aggregate live mirrors and their
  eight writes have been removed without changing ABI metadata or signatures.
  Runtime/creation size fell from 3,662/3,855 to 3,263/3,456 bytes. The immutable
  coordinator is the only writer, identical retry is idempotent, conflicting
  reuse fails closed, and amounts are opaque native units
  (`contracts/interfaces/IPositionCarryExposureLedger.sol:4-69`;
  `contracts/vaults/PositionCarryExposureLedger.sol:6-229`). Coordinator binding
  alone does not authenticate economic facts. Production activation is blocked
  until an atomic coordinator derives deterministic IDs from canonical
  draw/recovery lifecycle facts and proves the position/vault origin and exact
  rollback. No production organ or deployment constructs or mutates it; the
  dormancy gate covers construction, typed calls, aliases, selectors, and exact
  low-level signatures (`scripts/check-carry-dormant-boundaries.py`).
- **`CarryLens`** (`contracts/lens/CarryLens.sol`) — stateless, read-only,
  fail-contained Carry UX aggregation. Availability flags distinguish unknown
  facts from economic zero, canonical source bindings are rechecked, and
  position/redemption arrays are bounded. `keeperFloorAvailable` is explicitly
  false while Stage 5 is dormant. `currentPositionCoverage` and destination
  entries are current CDP/allocator facts; no E1 history authority or
  history-available claim is exposed. The lens has no accounting write or
  production deployment wiring (`contracts/lens/CarryLens.sol:147-298,300-637`;
  `test/CarryLens.t.sol:411-701`).
- **`AsyncActiveWorkPreview`** (`contracts/vaults/AsyncActiveWorkPreview.sol`) —
  standalone ownerless, stateless observations through six caller-selected ABI
  decoders (`:76-98`). Fixed-budget exact-length reads check narrow-field
  encodings and self-reported bindings (`:70-73,134-200,394-420`), without
  authenticating provenance or admission. UNKNOWN clears action/target/amount
  and version. WAITING, CALLABLE and READY describe observed conditions, not
  successful execution or payout. Only intermediate conversion supplies an
  action amount, in raw intermediate units (`:202-374,422-430`). The version
  is an observation fingerprint, not an execution nonce (`:432-440`). The
  helper adds no custody, authorization, reward quote, executable mutator
  calldata or production wiring. Full KQ=1 remains unbuilt and no activation
  follows. Source is pinned by `CV.port.async_active_work_preview` in
  `specs/SPEC_MAP.md`; validation and limits are recorded in
  `docs/CS3-ASYNC-ACTIVE-WORK-PREVIEW.md`.
- **`RedemptionEngine`** (`contracts/RedemptionEngine.sol`, W3) — fast-lane
  lender liquidity: accepts only the bound Transmuter's share-authorized route,
  walks the registry's redemption index by current realized-rate rank, and
  requests service pro-rata by canonical AUM. Each vault stages native paired
  asset to the Engine; the Engine proves that reported service is covered by
  the paired-asset increase and by the net CDT pulled, without letting an
  unsolicited token donation count as service or halt the walk. It aggregates
  service, transfers once to the recipient, and refunds every unserved or
  sub-native canonical CDT unit to the Transmuter. Partial or reverting outer
  vault service does not exclude or slash that CuratorVault; exact child-venue
  failures are isolated inside the vault. The compatibility `claims` surface is
  read-only and no new deferred claim can be opened
  (`contracts/RedemptionEngine.sol:125-177,185-303`;
  `contracts/vaults/CuratorVault.sol:1187-1245`;
  `test/TransmuterShareRedemption.t.sol:500-596,723-758`). A positive
  under-avoidance assignment invokes the Registry φ state machine after service
  only when actual service is smaller than the assignment; full service is not
  an incident;
  it never withholds lender or vault settlement. Before each service attempt,
  the Engine gives the Registry rate checkpoint 525,000 gas and retains its
  EIP-150 margin plus the complete service/post-service envelope. A successful
  checkpoint that moves a vault to another band may be reused
  only if that same vault is the immediately returned candidate in this walk;
  the local retry marker clears for a different candidate, gas deferral, or
  service, and every replacement candidate receives its own checkpoint. This
  removes one redundant cold idle-route checkpoint without suppressing the
  first maturity/phi publication or the swap-pop membership check. It does not
  meet the idle-route gas aspiration (`test/CarryRedemptionGasHarness.t.sol`).
  The fixed checkpoint envelope covers
  the persistent-cold first-maturity transition that both expires the bootstrap
  band and inserts newly eligible AUM into the avoidance tree (measured 464,311
  gas; pinned by the direct class detector and lender-route regression in
  `CarryRedemptionGasHarness.t.sol`). A second detector composes phi expiry,
  first positive avoidance insertion, and the natural maximum 604,800-lot
  maturity-search depth; it uses 463,566 gas. Its outer call gives each CuratorVault a
  fixed 1,200,000-gas service stipend and retains 350,000 gas plus EIP-150 and
  call overhead before starting another service call. Inside CuratorVault, each
  child withdrawal is capped at 200,000 gas with a 180,000-gas tail reserve, so
  a hostile venue cannot consume the share-burn and settlement budget
  (`contracts/RedemptionEngine.sol:60-72,231-345`;
  `contracts/vaults/CuratorIncentiveFacet.sol:73-74,431-467`). The paired bond's
  `MAX_PHI_WAD = 5e14` reserve floor and draw/admission gates are live. The
  bridge floor is also live: it is the exact native-unit ceil-rounded
  fourteen-day carry on Registry `redemptionExposure` at the vault's current
  effective observed/phi annual rate, with zero required at zero exposure or a zero rate.
  AUM admission checks proposed AUM plus current exposure; each Transmuter draw
  checks exact native-rounded post-draw exposure before value moves. The
  ordinary φ/loss bond remains sized from proposed/current `trackedAum`.
  Bootstrap, observed-funded publication, and phi effective-rate override are
  live (`contracts/CuratorRegistry.sol:820-884,952-972,1100-1156`;
  `contracts/Transmuter.sol:2220-2247,2488-2506`;
  `contracts/vaults/CuratorBondEscrow.sol:470-560,754-761`). The
  escrow's Registry-only `debitPhi` primitive is live for exact, idempotent
  ordinary-bond transfers without bridge consumption or a vault recap callback.
  The Registry/facet writes the declaration and redemption-only `phiRankRate` to
  the avoidance snapshot, opens the twelve-hour decrease lock, records any
  shortfall as `owedPhi`, and accepts permissionless exact repayment. Owed φ
  blocks new Transmuter draws and ordinary-bond withdrawal while lender
  redemption remains live. Paid value uses the paired-only RevenueDistributor
  path, with end-to-end balance checks and atomic rollback. When the incident
  override is released, a cleared `phiRankRate` is a sentinel and redemption
  ranking falls back to the vault's ordinary rate; it is not bucket zero. The
  implemented fee-recognition guard also reads Registry `owedPhi(vault)` before
  curator/affiliate fee math: nonzero debt suppresses new fee lots, fractional
  remainder mutation, and fee-backed points until cleared, after which only
  prospective gains are recognized. Historical funded lots remain claimable,
  and a failed Registry read reverts the settlement atomically
  (`contracts/vaults/CuratorIncentiveFacet.sol:310-334`;
  `test/CuratorVaultIncentivesIntegration.t.sol:954-1055`). This narrow guard
  neither diverts would-be curator economics into `owedPhi` nor pauses funding
  of preexisting unfunded lots; the complete Stage-5 waterfall remains pending.
- **`LqProfileRegistry`** (`contracts/LqProfileRegistry.sol`, W3) — STANDALONE
  LQ cross-asset profile system (HP-50/51/52/52b/53); port of
  `specs/quint/solidity_lift/lq_profiles.qnt`, gas-gated at C=32 (HP-54). The
  transmuter/LiqQueue consumer is W6; the `ILqPot` escrow seam is zero until then.

### 10.2 Who-calls-whom {#curator-wiring}

| Edge | Call | Auth | Anchor |
|---|---|---|---|
| factory → vault | two STOP-sentinel shards reconstructed exactly + constructor args including the pinned DeploymentVaultFactory and shared incentive facet, CREATE2 from factory | permissionless | `contracts/CuratorVaultFactory.sol` |
| caller → direct-family factory | `createBinding(venue, terminalAsset, intermediateAsset, bridgeAsset)`; direct CREATE2 construction, then mapping/runtime-codehash registration | permissionless; dormant identity-only surface | `contracts/vaults/DirectVenueFamilyFactory.sol:49-76` |
| consumer → direct-family factory/child | `bindingFor`, `bindingConfigurationHash`, `bindingRuntimeCodehash`, `isFactoryBinding`, `binding`, `conforms` | view only; no production consumer is wired | `contracts/vaults/DirectVenueFamilyFactory.sol:122-135`; `contracts/vaults/DirectVenueFamilyBinding.sol:66-86` |
| caller → synchronous-terminal factory | `createTerminal(venue, terminalAsset)`; direct CREATE2 construction, then configuration/runtime-codehash registration | permissionless; dormant executable family | `contracts/vaults/SynchronousTerminal4626Factory.sol:43-59` |
| user → synchronous-terminal child → terminal ERC-4626 | exact-delta `deposit`, `withdraw`, or `redeem`; child is custodian and `authenticatedInnerShares()` derives outer supply | self-owned exits; nontransferable shares; no production consumer is wired | `contracts/vaults/SynchronousTerminal4626.sol:93-95,199-314` |
| caller → streaming-claim factory | `createTerminal(controller, venue, terminalAsset)`; direct CREATE2 construction, then configuration/runtime-codehash registration | permissionless; dormant pull-only family | `contracts/vaults/StreamingClaim4626Factory.sol:46-76` |
| controller/keeper → streaming child → venue | controller-only exact-delta `deposit`/`requestExit`; permissionless `progressExit` must strictly reduce native remaining work and can pay only the controller | one live request; no production consumer is wired | `contracts/vaults/StreamingClaim4626.sol:243-412` |
| caller → auction-streaming factory | `createTerminal(controller, venue, terminalAsset)` from exact immutable STOP-prefixed creation-code stores | permissionless factory surface; dormant and undeployed | `contracts/vaults/AuctionStreaming4626Factory.sol:46-185` |
| controller/keeper → auction-streaming child → venue | controller-only `deposit`/`startExit`; permissionless `checkpointExit`/`rekickExit`; stable root cumulative-paid counter authenticates receipts and objective native terminal state settles | one live root; no production consumer is wired | `contracts/vaults/AuctionStreaming4626.sol:269-586` |
| caller → push-streaming factory | `createTerminal(controller, venue, terminalAsset)`; exact immutable CREATE2 construction and provenance registration | permissionless; dormant and undeployed | `contracts/vaults/PushStreaming4626Factory.sol:18-157` |
| controller/keeper → push-streaming child → venue | controller-only `deposit`/`requestExit`; permissionless `checkpointExit`; exact native cumulative-paid delta authenticates pushed receipts | one live request; no production consumer is wired | `contracts/vaults/PushStreaming4626.sol:256-461` |
| future canonical coordinator → position-carry exposure ledger | `recordIncrement` / `recordRecovery` with permanent deterministic lifecycle IDs | coordinator-only; dormant because no canonical coordinator or production wiring exists | `contracts/vaults/PositionCarryExposureLedger.sol:62-150`; `scripts/check-carry-dormant-boundaries.py` |
| UI/indexer → CarryLens → canonical Carry sources | fail-contained rate, coverage, exposure, borrower, and bounded venue-redemption reads | view only; unavailable flags are not economic zero | `contracts/lens/CarryLens.sol:300-637` |
| registry → factory | `IFactoryView.isFactoryVault(vault)` on `list` | — (view gate) | — |
| factory → bond escrow | deploy one immutable vault/Registry/paired-asset-bound escrow and record `bondEscrowOf[vault]` | paired-asset CuratorVault creation only | `contracts/CuratorVaultFactory.sol:145-164` |
| listing caller → registry | `list(vault)` grants registry membership; primary CuratorVault-factory provenance also activates its incentive hooks | permissionless, factory-recognition gated; extra pooled factories remain outside this incentive model | `contracts/CuratorRegistry.sol`; `contracts/vaults/CuratorVault.sol` |
| vault → registry | `checkpointAprAllowance(self)` before settlement branches; `recordPayment(self, amt)` after an actual transfer (cumulative observability only) | listed vault, self | HP-5/38c, R11 |
| user → allocator → vault | `allocate(vault, amount)` then `deposit(amount, user)` | permissionless user; vault admits wired allocator only | HP-A21 |
| vault → allocator → registry | `onSharesBurned` then O(1) `debitAum` on ordinary exit / LE recall | listed vault; wired allocator only | HP-A21 |
| vault → registry | `declareRate` | listed vault, self | HP-5 |
| vault → incentive facet | `delegatecall` for curator/affiliate consent, the fee gate and custody, measured venue deltas, fee ring and pending loss | vault wrappers only; direct facet calls reject | `contracts/vaults/CuratorVault.sol:1067-1170,2030-2062` |
| facet → registry + PointsSystem | exact `slashAmountOnLoss`; `reportCuratorLoss` for curator and affiliate; curator/affiliate fee awards | listed primary-factory CuratorVault, activated automatically on permissionless listing | `contracts/vaults/CuratorIncentiveFacet.sol` |
| any caller → vault | `retryCuratorLoss`; `withdrawBufferedFees` mature release | permissionless cranks; funds route to the historical beneficiaries stored with the liabilities | `contracts/vaults/CuratorVault.sol:1132-1159` |
| vault → registry | `bondCurve` / `aumCap` reads | — (view) | HP-7/37c |
| allocator → registry → bond escrow | `creditAum` validates the factory-bound escrow and calls `enforceCoverage(nextAum, redemptionExposure[vault])`: ordinary bond uses proposed AUM, bridge uses current live exposure | allocator only; applies to incentive-enabled redemption-exposed vaults; zero/code-less escrow fails closed | `contracts/CuratorRegistry.sol:826-842`; `contracts/vaults/CuratorBondEscrow.sol:542-560` |
| paired CuratorVault → Transmuter → bond escrow | `drawForVault` rounds to the exactly representable paired-native draw, computes cumulative post-draw exposure, then calls centralized `enforceCoverage(trackedAum, postDrawExposure)` before token movement | listed redemption-exposed vault; zero, code-less, or underfunded escrow fails closed | `contracts/Transmuter.sol:2220-2247,2488-2506` |
| engine → registry | `nextRedemptionBucket` / `redemptionBucketAum` walk | — (view) | HP-38c |
| engine → RateIndex | `bandMemberAtOrNone(bucket, cursorIndex)` candidate read | — (view); constructor pins the Registry-bound immutable index | `contracts/RedemptionEngine.sol:126-138,246`; `contracts/CuratorRateIndex.sol:639-650` |
| registry → revdist | `safeTransfer` + `recordRevenue("CDT", slashed)` | must be on `revenueSources` allowlist (R-1) | HP-8 |
| authorized paired source → RevenueDistributor → Transmuter | `recordPairedRevenue(amount)` then `acceptPairedRevenue(amount)` in exact native units | source must be on `transmuterOnlyRevenueSources`; production bridge source is not wired | `contracts/RevenueDistributor.sol:511-535`; `contracts/Transmuter.sol:2861-2877` |
| vault → drawTracker | `drawForVault` buffer re-conversion (seam) | — (W4 Transmuter M3) | HP-23 |
| cdp → registry | `avoidanceRate()` via `IAvoidanceRateSource` seam | — (view, SET-ONCE wired) | HP-35b |
| engine → vault | `serveRedemption(pairedOutNative, canonicalCdtIn, engine)`; the Engine aggregates native paired output and transfers once to the lender | redemption engine ONLY | HP-3 |

The redemption walker reads one candidate at a time directly from
`CuratorRateIndex.bandMemberAtOrNone(bucket, cursorIndex)`, returning
`(found, vault, liveExposure)` (`contracts/RedemptionEngine.sol:246`;
`contracts/CuratorRateIndex.sol:639-650`). The engine constructor reads the
Registry's existing `rateIndex()` getter, requires deployed index code and a
`registry()` backlink equal to the supplied Registry, then pins that address in
its private immutable `_rateIndex`. Before pinning, a typed
`bandMemberAtOrNone(0, type(uint256).max)` probe must return
`(false, address(0), 0)`; an unsupported older index fails construction
(`contracts/RedemptionEngine.sol:54,126-138`;
`contracts/CuratorRegistry.sol:1297-1299`). A valid band with an absent cursor,
including a cursor past a swap-pop-shortened band, returns `false` and zero
values; an invalid band retains the RateIndex validation revert. The bounded
`redemptionBucketSlice` page remains available for read-only pagination
(`contracts/CuratorRegistry.sol:899-905`).

This is a scalar read-path change: ranking, freshness, checkpointing and cursor
semantics remain unchanged. After checkpoint-driven reindexing, the walker
restarts from the first live bucket; service-time membership changes retain
swap-pop-safe cursor advancement (`contracts/RedemptionEngine.sol:270-296,361-366`).
The direct call requires a freshly deployed compatible RateIndex exposing the
new selector and a new Engine deployment; it does not retrofit existing
immutable deployments. This code change does not activate production wiring. The controlled
2026-10-15 harness comparison measures savings of 13,046–17,841 gas on the
four recorded redemption routes; all six architecture ceilings remain red
(`docs/CS3-CARRY-REDEMPTION-GAS-HARNESS.md`, controlled scalar-read measurement).
Validation retains 298 core passes and six baseline gas failures. Tracker,
phi, live-route and corrected seven-day-notice revenue suites pass. Original
R15/R22 fixtures retain identical baseline/candidate failures and require
separate meaningful observed-rate and canonical-factory fixture repair.
The local `DeployFullSystem` conformance simulation passes without RPC,
broadcast or activation. Gas has no correctness authority. Counts, raw logs,
validation limits and the simulation hash are recorded in
`docs/CS3-CARRY-REDEMPTION-GAS-HARNESS.md`, “Controlled scalar-read measurement —
2026-10-15”.

Deploy wiring (`script/DeployFullSystem.s.sol`): registry
`constructor(owner, gov, cdt)`; the `RedemptionEngine` is deployed in
`_wireCurator` first, then `initialize(revdist, curatorFactory, engine)`
(SET-ONCE — no post-init setter); `cdp.setAvoidanceRateSource(registry)`; then
`revdist.setRevenueSource(registry, true)` authorizes legacy loss revenue, and
`revdist.setTransmuterOnlyRevenueSource(registry, true)` authorizes native paired
φ revenue. `_assertConformance` checks both source gates together with the
Registry's factory, Transmuter, and RevenueDistributor wiring.

The paired-revenue route is a reserve foundation separate from the live escrow
custody and withdrawal floor.
`RevenueDistributor.recordPairedRevenue` pulls exact native paired units only
from `transmuterOnlyRevenueSources` and forwards the whole amount to the
Transmuter without the CDT distribution split or a usage fee. The Transmuter
credits `unallocatedPairedRevenue`, subtracts it from every free-paired balance,
and fails closed if physical custody falls below that reserve
(`contracts/RevenueDistributor.sol:511-535`;
`contracts/Transmuter.sol:2861-2877,4028-4040`). DeployFullSystem explicitly
authorizes the Registry on this path. The production φ trip and repayment routes
use it with exact Registry balance restoration checks. Bridge advances,
receivables, automatic recovery, and junior/senior allocation remain
unimplemented.

### 10.3 Registry state (selected) {#curator-registry-state}

| Var | Meaning | Anchor |
|---|---|---|
| `isListed[v]` / `allVaults` | listing set + enumeration | — |
| `incentivesEnabled[v]` | set automatically when permissionless `list(v)` recognizes `v` through the primary CuratorVault factory; extra-factory families remain false | `contracts/CuratorRegistry.sol:239-245,533-569` |
| `bondOf[v]` / `totalBonded` | segregated CDT bond; conservation vs held balance | HP-8 |
| factory `bondEscrowOf[v]` / escrow `totalBonded`, `bridgeAvailable`, `historicalCustody` | canonical native-paired bond and live bridge custody for a primary paired vault; the unactivated historical bucket backs FIFO claim repayment without minting current shares; ordinary bond floor uses proposed/current `trackedAum`, live bridge floor uses Registry `redemptionExposure` at the current effective observed/phi rate; live ledgers have independent shares and current-excess-capped withdrawals | `contracts/CuratorVaultFactory.sol:89,145-164`; `contracts/vaults/CuratorBondEscrow.sol:130-295,345-468,470-560,754-761` |
| factory `carryLedgerOf[v]` / ledger exposure checkpoints and raw observation lots | deterministic per-CV ledger bound to the configured Registry before vault deployment; Registry hard-checkpoints primary-factory Transmuter exposure before its own mutation; positive authenticated-withdrawal yield creates one provenance-preserving raw lot | `contracts/CuratorVaultFactory.sol:168-192`; `contracts/CuratorRegistry.sol:1293-1328`; `contracts/CuratorRegistryRateFacet.sol:22-45`; `contracts/vaults/CuratorCarryLedger.sol:385-472,634-673` |
| `lastRampReset[v]` | reputation clock (listing or last slash) | HP-29/37c |
| `declaredRate[v]` / `lastDeclareTime[v]` | active annual WAD APR obligation/cap and policy timestamp; primary increases use separate seven-day pending notice and do not buy observed rank | `contracts/CuratorRegistry.sol:820-864,1375-1422` |
| direct-family factory immutables | nonzero `familyId`, `familyVersion`, `capabilities`, and `finalityProfileHash`; fixed for the factory lifetime | `contracts/vaults/DirectVenueFamilyFactory.sol:17-20,37-47` |
| direct-family binding immutables | creating factory, family ID/version, venue, terminal/intermediate/bridge assets, capabilities, finality-profile hash, and semantic configuration hash | `contracts/vaults/DirectVenueFamilyBinding.sol:15-24,45-63` |
| `_bindingFor`, `bindingConfigurationHash`, `bindingRuntimeCodehash`, `allBindings` | exact post-construction provenance mapping, registered runtime codehash, and append-only enumeration | `contracts/vaults/DirectVenueFamilyFactory.sol:22-25,70-74` |
| synchronous-terminal factory provenance | family/version/capability/finality immutables plus exact config → child, reverse config, registered runtime codehash, and append-only enumeration | `contracts/vaults/SynchronousTerminal4626Factory.sol:16-24,43-93` |
| synchronous-terminal child custody | immutable factory/venue/terminal asset with zero intermediate/bridge; the ABI-compatible `authenticatedInnerShares()` view derives the counted inner rights from outer `totalSupply()` | `contracts/vaults/SynchronousTerminal4626.sol:43-50,85-123,316-354` |
| streaming-claim factory provenance | family/version/`REQUEST_CLAIM`/finality immutables plus exact config → child, reverse config, registered runtime codehash, and append-only enumeration | `contracts/vaults/StreamingClaim4626Factory.sol:9-27,46-99` |
| streaming-claim active request | one ticket, permanent domain-separated external key/native request ID, stored remaining claim, and monotonically increasing progress index; positive partial receipts live in the child-owned `AsyncExitLedger` until objective terminal settlement | `contracts/vaults/StreamingClaim4626.sol:76-83,296-412` |
| auction-streaming provenance | exact immutable STOP-prefixed creation-code stores; family/profile/controller/venue/terminal facts; config/runtime registries | `contracts/vaults/AuctionStreaming4626Factory.sol:7-185` |
| auction-streaming active work | one stable root/ticket, fresh permanently retired per-attempt IDs, monotone cumulative-paid receipt counter, nonincreasing remaining units, reserve-aware active share NAV, and inert terminal excess | `contracts/vaults/AuctionStreaming4626.sol:76-97,214-586` |
| push-streaming provenance | exact immutable creation-code stores and family/profile/config/runtime registration bind controller, venue, terminal asset, and capability `0x11`; activation additionally requires direct immutable counter/payment policy | `contracts/vaults/PushStreaming4626Factory.sol:18-157`; `contracts/vaults/PushStreaming4626.sol:120-188` |
| push-streaming active request | one live ticket and permanently retired request IDs; monotone native remaining/cumulative-paid status, reserve-aware authenticated-share NAV, and inert ambient terminal custody | `contracts/vaults/PushStreaming4626.sol:191-295,309-461` |
| intermediate-settlement provenance | exact immutable creation-code stores and family/profile/config/runtime registration bind controller, venue, converter, intermediate asset, and terminal asset; activation separately requires direct-immutable fixed-policy canonical converter provenance because codehash cannot prove storage policy | `contracts/vaults/IntermediateSettlement4626Factory.sol:17-128`; `contracts/vaults/IntermediateSettlement4626.sol:149-235` |
| intermediate-settlement active request | one live ticket and permanently retired native request ID; `authenticatedInnerShares()` derives active rights from `totalSupply()`, physical venue-share backing remains independent, and stored native remaining/outstanding intermediate units advance only through wrapper calls; native terminality derives exactly as `activeTicketId != 0 && activeRemainingClaim == 0`, and active NAV excludes pending receipts | `contracts/vaults/IntermediateSettlement4626.sol:99-110,206-208,243-275,309-346,361-538,577-584` |
| `accruedAprAllowance[v]` / `aprAllowanceRemainder[v]` / `lastAllowanceCheckpoint[v]` | segmented APR allowance, exact denominator remainder, and segment boundary | T4 |
| `trackedAum[v]` / `trackedInflow[v]` / `trackedOutflow[v]` | allocator-routed principal ledger for APR obligations and cap enforcement; it is neither redemption weight nor avoidance-discovery weight | `contracts/CuratorRegistry.sol:786-818` |
| `redemptionExposure[v]` / RateIndex vault state | Transmuter-published live redemption weight; floor-rounded effective observed/phi band; swap-pop member index with no within-band sorting promise; matured eligible exposure separately enters avoidance depth | `contracts/CuratorRegistry.sol:1293-1373`; `contracts/CuratorRateIndex.sol:288-323,487-493,590-692` |
| `pendingUnbond[v]` | winddown (lower cap + fourteen-day delay) | `contracts/CuratorRegistry.sol:166-167,641-689` |

Constants: `BASE_CAP = 100_000e18`, curve `20e16 → 5e16` linear over
`RAMP_DURATION_S = 90 days`, `WINDDOWN_DELAY_S = 14 days`,
`BUCKET_WIDTH_WAD = 1e15` (0.1 percentage point), terminal band `10_000`, and
`DISCOVERY_DEPTH_BPS = 900`. The allowance denominator remains
`1e18 * 365 days`; the trailing payment ring is deleted.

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
| live membership + quantization | carry-ledger live exposure equals Registry cache and RateIndex live membership; stored ordinary observed-funded band/eligibility equal the last successful checkpoint ghosts, even while time advances lazily | bounded scan | V-CRI-1 |
| swap-pop member index | every touched band has exactly the three-vault ghost membership, array page, live AUM, and bitmap successor; no within-band ordering is required | bounded scan | V-CRI-2 |
| index conservation | tree root AUM/weighted-band AUM and cheapest-9% selection equal independently captured checkpoint ghosts, including the $5 floor and partial boundary | bounded scan | V-CRI-3 |
| rank cannot be purchased | declaration, pending activation, primary `recordPayment`, and atomic `settlePayment` leave ordinary observed rate and settled membership unchanged | cheap / negative control | V-CRI-4 |
| exposure publication atomic | carry-ledger prior-state checkpoint plus post-write live-state validation either publish Registry exposure/index membership together or roll every authority back | stateful / negative control | V-CRI-5 |
| allowance remainder canonical | `aprAllowanceRemainder(v) < APR_ALLOWANCE_DENOMINATOR`; saturated allowance has zero remainder | cheap | T4 |
| owner ≠ governance | two-role split | structural | INV-1 |
| V-CVI-1 | Every facet mutation executes in vault storage by delegatecall; direct calls revert; incentive state is confined to the fixed namespaced slot while the public ABI stays on CuratorVault | structural | `contracts/vaults/CuratorVault.sol:1067-1170,2030-2062`; `contracts/vaults/CuratorIncentiveStorage.sol:4-46` |
| V-CVI-2 | Permissionless listing automatically enables hooks only for a primary-factory CuratorVault; extra-factory families remain listed but disabled under this incentive model | cross-organ | `contracts/CuratorRegistry.sol:239-245,533-569`; `contracts/PointsSystem.sol:581-735`; `test/CuratorRegistry.t.sol:268-285`; `test/PointsPooledRegistryIntegration.t.sol:120-125` |
| V-CVI-3 | A realized loss is queued only from measured venue-share retirement and equals `max(retiredPrincipal - assetsReceived, 0)`; one vault-wide managed-AUM basis and cumulative loss persist until all deployed venue principal retires | arithmetic | `contracts/vaults/CuratorIncentiveFacet.sol:282-366,368-407,471-478` |
| V-CVI-4 | Exact slash, enabled curator-and-affiliate point reports, buffer absorption, and pending-loss clear are atomic; bond top-ups join an open incident through current bond plus applied slash; disabled points authority cannot block exits; failed processing remains retryable | cross-organ | `contracts/vaults/CuratorIncentiveFacet.sol:368-407`; `contracts/CuratorRegistry.sol:919-949`; `contracts/vaults/CuratorVault.sol:1148-1159` |
| V-CVI-5 | Accepted curator and affiliate roles cannot be removed or renounced while deployed principal remains; first appointment may accept existing risk, and buffered fees later release once to their historical payees | arithmetic | `contracts/vaults/CuratorIncentiveFacet.sol:77-178,435-468` |
| V-CVI-6 | Skin is own-share TWA only; same-block deposits do not wash in and exits cap the accumulator immediately; registry bond never enters the numerator | arithmetic | `contracts/vaults/CuratorIncentiveFacet.sol:171-175,221-227,413-426` |
| V-CVI-7 | A loss realized by an exit is absorbed before its final quote/burn; terminal exit and queue removal require readable zero venue shares plus zero recorded principal, and nonzero asset return requires a measured share burn | cross-organ | `contracts/vaults/CuratorVault.sol:790-855,1395-1427,2002-2019`; `contracts/vaults/CuratorIncentiveFacet.sol:310-366` |
| V-CVI-8 | Incentive settlement preserves protocol-first arrears, allowance carry/remainder, and exact-once payment attribution | cross-organ | `contracts/vaults/CuratorVault.sol:961-1058`; `contracts/CuratorRegistry.sol:620-684,798-827` |
| V-CVI-9 | A newly activated venue is recognized by the exact DeploymentVaultFactory immutably pinned into its CuratorVault; self-attestation and byte-identical children from another factory fail closed. This proves lineage only while the pinned factory owner can still replace registered implementations prelaunch | cross-organ | `contracts/vaults/CuratorIncentiveFacet.sol:109-126`; `contracts/vaults/DeploymentVaultFactory.sol:57-65,114-124`; `test/CuratorVenueProvenance.t.sol:42-109` |
| V-CVI-10 | Every primary paired vault's AUM admission and Transmuter draw require its factory-recorded escrow to remain canonical and code-bearing; zero/code-less escrow fails closed, physical paired balance covers `totalBonded + bridgeAvailable + historicalCustody`, the ordinary bond covers the proposed/current tracked-AUM floor, and the bridge covers the current or exact post-draw live-exposure floor | cross-organ | `contracts/CuratorRegistry.sol:826-842`; `contracts/Transmuter.sol:2220-2247,2488-2506`; `contracts/vaults/CuratorBondEscrow.sol:470-560,754-761`; `test/CuratorBondGate.t.sol:275-303,374-448` |
| V-DVF-1 | Factory construction rejects zero family ID/version/capabilities/finality hash; child construction requires runtime code at venue and terminal asset and at every nonzero optional asset | structural | `contracts/vaults/DirectVenueFamilyFactory.sol:37-47`; `contracts/vaults/DirectVenueFamilyBinding.sol:26-43,89-91`; `test/DirectVenueFamilyFactory.t.sol:143-174` |
| V-DVF-2 | Prediction and deployment use the same direct embedded creation code, constructor tuple, semantic config hash, and CREATE2 formula; duplicate semantic configurations cannot append twice | structural | `contracts/vaults/DirectVenueFamilyFactory.sol:49-68,79-120`; `test/DirectVenueFamilyFactory.t.sol:61-140` |
| V-DVF-3 | Failed child construction leaves mappings, runtime-codehash registration, enumeration, and predicted address code empty, and the same configuration remains retryable | structural / atomicity | `contracts/vaults/DirectVenueFamilyFactory.sol:53-76`; `test/DirectVenueFamilyFactory.t.sol:434-456` |
| V-DVF-4 | Canonicality is the conjunction of selected-factory configuration mapping, child factory fact, and unchanged registered runtime codehash. Equal semantic hashes, self-attested `conforms`, foreign-factory children, and runtime mutation cannot satisfy it | cross-contract provenance | `contracts/interfaces/IDirectVenueFamilyBinding.sol:7-8,63-65`; `contracts/vaults/DirectVenueFamilyFactory.sol:122-130`; `test/DirectVenueFamilyFactory.t.sol:176-211,248-287` |
| V-DVF-5 | Factory and child expose only the enumerated identity/deployment ABI: no custody/execution, fallback/receive, proxy/clone, owner/admin, initializer, upgrade, or delegate target exists; production deployment and admission remain absent | structural / dormancy | `contracts/vaults/DirectVenueFamilyFactory.sol:49-135`; `contracts/vaults/DirectVenueFamilyBinding.sol:66-91`; `test/DirectVenueFamilyFactory.t.sol:458-524` |
| V-ST4626-1 | Permissionless CREATE2 prediction/deployment and duplicate rejection agree on the semantic configuration; canonical admission requires the selected factory mapping, immutable child factory, and unchanged registered runtime codehash | cross-contract provenance | `contracts/vaults/SynchronousTerminal4626Factory.sol:43-93`; `test/SynchronousTerminal4626Family.t.sol:206-249` |
| V-ST4626-2 | The child fixes one terminal ERC-4626 and terminal asset, reports zero intermediate/bridge assets, and rejects a code-less venue/asset or a venue whose `asset()` does not equal the terminal asset | structural | `contracts/vaults/SynchronousTerminal4626.sol:54-116`; `test/SynchronousTerminal4626Family.t.sol:251-266` |
| V-ST4626-3 | Every deposit/withdraw transfer and inner-share change uses exact balance deltas; venue return values cannot create rights, transient allowance ends at zero, and any short/taxed/reentrant failure rolls the whole operation back | stateful / external boundary | `contracts/vaults/SynchronousTerminal4626.sol:199-301,338-379`; `test/SynchronousTerminal4626Family.t.sol:268-281,309-332,389-414` |
| V-ST4626-4 | The unchanged `authenticatedInnerShares()` ABI derives outer `totalSupply()` exactly; supply and beneficiary balances change only by measured venue-share deltas. Raw terminal and inner-share donations are inert, while split exits and venue donation rounding conserve every authenticated right and asset. Physical-backing checks remain independent; the removed mirror no longer detects arbitrary storage corruption or future off-invariant bugs | arithmetic / conservation | `contracts/vaults/SynchronousTerminal4626.sol:93-95,120-139,199-301,316-354`; `test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:260-423`; `test/SynchronousTerminal4626Family.t.sol:283-346,442-486` |
| V-ST4626-5 | `withdraw` is exact-or-revert; `redeem` retires exactly the requested inner rights including a proven zero-value claim; bounded quote failure is distinct from known zero and cannot retire rights | external boundary / conservation | `contracts/vaults/SynchronousTerminal4626.sol:151-199,241-301,398-414`; `test/SynchronousTerminal4626Family.t.sol:295-387` |
| V-ST4626-6 | Shares cannot transfer or approve, and the child has no owner/admin/initializer/upgrade/arbitrary-execute surface | structural | `contracts/vaults/SynchronousTerminal4626.sol:303-314`; `test/SynchronousTerminal4626Family.t.sol:488-507` |
| V-ST4626-7 | The family remains absent from production deployment/admission/call paths; child provenance does not authenticate venue semantics, so funded/fork candidate conformance is required before activation | cross-organ / dormancy | `test/SynchronousTerminal4626Family.t.sol:185-519` |
| V-ST4626-8 | Bounded `convertToShares`, `previewDeposit`, and `previewWithdraw` forward the matching inner ERC-4626 selectors; immediate previews bound the measured mint/burn in the two-holder donation-rounding regression | external boundary | `contracts/interfaces/IExternalVenue4626.sol:18-35`; `contracts/vaults/SynchronousTerminal4626.sol:125-130,174-195`; `test/SynchronousTerminal4626Family.t.sol:442-486` |
| V-SOS4626-1 | Permissionless CREATE2 construction fixes one controller, venue, terminal asset, exact request/claim/status ABI profile, venue runtime codehash, and child-owned AsyncExitLedger; selected-factory mapping plus immutable child factory and unchanged registered runtime codehash establish child provenance | cross-contract provenance | `contracts/interfaces/IScheduledOneShotVenue.sol:4-10`; `contracts/vaults/ScheduledOneShot4626Factory.sol:7-99`; `test/ScheduledOneShot4626Family.t.sol:227-268` |
| V-SOS4626-2 | Only the immutable controller may deposit or request; the caller-owned native request ABI prevents third-party slot poisoning, requires an empty native slot and unchanged terminal balances, retires the exact requested inner shares, burns the same authenticated child shares, and reserves the supplied principal basis in the child-owned ledger | stateful / conservation | `contracts/interfaces/IScheduledOneShotVenue.sol`; `contracts/vaults/ScheduledOneShot4626.sol:283-345`; `test/ScheduledOneShot4626Family.t.sol:313-359,575-584` |
| V-SOS4626-3 | Every request receives a unique local epoch/external key, only one request can be active, and maturity gates finalization without locally expiring the durable ticket or its rights | stateful / replay | `contracts/vaults/ScheduledOneShot4626.sol:283-347`; `test/ScheduledOneShot4626Family.t.sol:293-348` |
| V-SOS4626-4 | Finalization is permissionless but claims into child custody, requires the exact opening status before the call, an objectively cleared native status afterward, and no claim-time change to unrelated active inner shares, then forwards the exact measured receipt only to the immutable controller; a preexisting active-share loss cannot block the separate pending recovery | external boundary / finality | `contracts/vaults/ScheduledOneShot4626.sol:347-381`; `test/ScheduledOneShot4626Family.t.sol:429-505` |
| V-SOS4626-5 | Reverting, malformed, gas-griefed, partial, taxed, reentrant, or status-mutating execution rolls back all venue, token, ticket, and active-slot progress; zero or short receipt becomes terminal yield/loss only after objective native-state clearance | stateful / atomicity | `contracts/vaults/ScheduledOneShot4626.sol:349-381,417-511`; `test/ScheduledOneShot4626Family.t.sol:350-445,447-522` |
| V-SOS4626-6 | The dormant family exposes no reward, cancellation, re-kick, streaming, intermediate-asset, owner/admin/upgrade, or production-wiring path; candidate-specific funded lifecycle conformance remains required and stable proxy codehash alone cannot authenticate proxy implementation semantics | cross-organ / dormancy | `contracts/vaults/ScheduledOneShot4626.sol:199-228,271-280,383-394`; `test/ScheduledOneShot4626Family.t.sol:227-544` |
| V-SC4626-1 | Permissionless CREATE2 construction fixes one controller, venue, terminal asset, exact pull ABI/finality profile, venue runtime codehash, and child-owned AsyncExitLedger; factory mapping, immutable child factory, and unchanged registered runtime codehash establish child provenance | cross-contract provenance | `contracts/interfaces/IStreamingClaim4626.sol:6-82`; `contracts/vaults/StreamingClaim4626Factory.sol:7-99`; `test/StreamingClaim4626Family.t.sol:276-316` |
| V-SC4626-2 | Only the immutable controller may deposit or open the one live request; START preserves terminal balances, retires exact authenticated venue shares, burns the same child shares, requires positive nonterminal native work, and permanently consumes a unique native request ID and domain-separated ledger key | stateful / conservation / replay | `contracts/vaults/StreamingClaim4626.sol:243-355`; `test/StreamingClaim4626Family.t.sol:318-361,523-546` |
| V-SC4626-3 | Every permissionless progress call matches pre-state to the stored remaining claim, requires a strict native remaining-claim decrease, preserves unrelated active venue shares, and authenticates only the exact in-call net terminal receipt; donations, return values, or token movement without native progress cannot advance the ticket | external boundary / finality | `contracts/vaults/StreamingClaim4626.sol:357-412`; `test/StreamingClaim4626Family.t.sol:363-442,506-521` |
| V-SC4626-4 | Partial receipts remain pending and unclassified; settlement and gain/loss classification occur only when the native state proves `terminal && remainingClaim == 0`, while zero receipt is progress only when remaining claim objectively decreases | arithmetic / finality | `contracts/vaults/StreamingClaim4626.sol:357-412`; `test/StreamingClaim4626Family.t.sol:363-409` |
| V-SC4626-5 | Fixed-gas action/status calls and exact return shapes make reverting, malformed, gas-griefed, taxed, reentrant, or inconsistent post-state paths atomic; no local deadline expires the request | stateful / atomicity | `contracts/vaults/StreamingClaim4626.sol:448-529`; `test/StreamingClaim4626Family.t.sol:425-504,548-608` |
| V-SC4626-6 | The family exposes no push, cancellation, cooldown, re-kick, intermediate, reward, owner/admin/upgrade, or production-wiring surface. Activation requires funded repeated-partial candidate conformance, immutable implementation identity beyond proxy codehash, and exact in-flight controller journaling of net venue ingress/egress; inherited net-realizable/limit-aware quotes are not an unqualified ERC-4626 compliance claim | cross-organ / dormancy | `contracts/vaults/StreamingClaim4626.sol:143-241,414-560`; `test/StreamingClaim4626Family.t.sol:276-657` |
| V-AS4626-1 | Factory reconstruction accepts only the exact child template from immutable STOP-prefixed stores, and CREATE2 fixes controller, venue, terminal asset, family/profile, and runtime provenance | structural / provenance | `contracts/vaults/AuctionStreaming4626Factory.sol:7-185`; `test/AuctionStreaming4626Family.t.sol:318-356` |
| V-AS4626-2 | START retires exact authenticated inner shares and opens one stable work root; CHECKPOINT recognizes only monotone native cumulative-paid deltas and settles only at objective terminal state; donations and excess remain inert | stateful / conservation / finality | `contracts/vaults/AuctionStreaming4626.sol:332-525`; `test/AuctionStreaming4626Family.t.sol:391-467` |
| V-AS4626-3 | REKICK preserves the root, remaining work, and cumulative payment while retiring the expired attempt and permanently consuming a fresh per-root attempt ID | stateful / replay | `contracts/vaults/AuctionStreaming4626.sol:527-586`; `test/AuctionStreaming4626Family.t.sol:469-520` |
| V-AS4626-4 | Active NAV excludes pending receipts and inert excess while valuing authenticated active shares; controller deposits remain available during live work without changing its receipt facts | arithmetic / accounting | `contracts/vaults/AuctionStreaming4626.sol:214-318`; `test/AuctionStreaming4626Family.t.sol:411-443,523-549` |
| V-AS4626-5 | Taxed delivery, token callbacks, malformed/gas-griefed venue returns, runtime mutation, contradictory status, invalid attempt transitions, and re-kick asset/share movement roll back all child, ledger, venue, and token progress | stateful / atomicity / reentrancy | `contracts/vaults/AuctionStreaming4626.sol:449-680`; `test/AuctionStreaming4626Family.t.sol:551-704` |
| V-AS4626-6 | The family remains unwired and undeployed; the dormancy gate permits only declarations/tests and child-private ledger open/record/settle/re-kick. External venue calls are bounded, token calls require candidate conformance, and controller integration requires an in-flight guard | cross-organ / dormancy | `scripts/check-carry-dormant-boundaries.py`; `test/AuctionStreaming4626Family.t.sol:293-735` |
| V-PS4626-1 | Factory/config/runtime provenance fixes one controller, venue, terminal asset, capability `0x11`, and exact request/status finality profile; direct immutable venue payment/counter policy is separately required because codehash cannot prove mutable storage semantics | cross-contract provenance / policy | `contracts/vaults/PushStreaming4626Factory.sol:18-157`; `contracts/interfaces/IPushStreamingVenue.sol:4-14` |
| V-PS4626-2 | Controller-only request retires exact authenticated shares, permanently consumes the native ID, and recognizes only its native cumulative-paid value; permissionless checkpoints forward only strict counter deltas and settle only at objective terminal/zero remaining | stateful / conservation / finality | `contracts/vaults/PushStreaming4626.sol:309-461`; `test/PushStreaming4626Family.t.sol` |
| V-PS4626-3 | Immediate and repeated pushes are supported; zero-pay remaining-work progress is valid, while ambient donations, unrelated transfers, and excess custody are inert and cannot create progress or NAV | stateful / receipt authentication | `contracts/vaults/PushStreaming4626.sol:339-388,410-451`; `test/PushStreaming4626Family.t.sol` |
| V-PS4626-4 | Authenticated active venue shares alone define live NAV and controller deposits remain available during a request; exact deltas, bounded calls, runtime checks, and reentrancy guards make invalid transitions roll back atomically | arithmetic / atomicity | `contracts/vaults/PushStreaming4626.sol:191-295,400-461`; `test/PushStreaming4626Family.t.sol` |
| V-PS4626-5 | The family is unwired and undeployed; the gate pins factory construction and child request/checkpoint, allowing only child-private ledger open/record-terminal/settle. The suite passes 21/21 plus 256 fuzz; ledger 17/17 plus 10,000 fuzz; gas 512,576/130,982; runtime 13,659/3,497; argument-inclusive initcode 22,504/26,924 bytes | cross-organ / dormancy | `scripts/check-carry-dormant-boundaries.py`; `test/PushStreaming4626Family.t.sol` |
| V-IS4626-1 | Factory/config/runtime provenance fixes one controller, venue, converter, intermediate and terminal asset, and native request/claim/status profile; activation additionally requires canonical direct-immutable fixed-policy converter provenance because runtime codehash cannot authenticate storage semantics | cross-contract provenance / policy | `contracts/vaults/IntermediateSettlement4626Factory.sol:17-128`; `contracts/vaults/IntermediateSettlement4626.sol:149-235` |
| V-IS4626-2 | Only the controller deposits or opens the one live request; permissionless claims require wrapper-observed strict native progress, preserve unrelated active shares, record exact intermediate receipts, and keep native finality distinct from intermediate exhaustion. The unchanged `nativeTerminal()` ABI derives exactly as `activeTicketId != 0 && activeRemainingClaim == 0` in every reachable state | stateful / conservation / finality | `contracts/vaults/IntermediateSettlement4626.sol:206-208,302-483`; `test/IntermediateSettlement4626Family.t.sol`; `test/IntermediateNativeTerminalDerivationEquivalence.t.sol` |
| V-IS4626-3 | Conversion is forbidden until objective native terminal and must consume the exact entire outstanding intermediate amount in one aggregate call, closing caller-selected floor-rounding partitioning | arithmetic / finality | `contracts/vaults/IntermediateSettlement4626.sol:485-535`; `test/IntermediateSettlement4626Family.t.sol` |
| V-IS4626-4 | Every conversion rechecks converter asset binding/runtime, proves exact input consumption, output/return equality, zero allowance, exact controller delivery, and matching ledger facts; terminal zero output is allowed as objectively realized loss | external boundary / accounting | `contracts/vaults/IntermediateSettlement4626.sol:485-559,586-607`; `test/IntermediateSettlement4626Family.t.sol` |
| V-IS4626-5 | Active NAV is reserve-aware and live deposits remain available; bounded exact-shape calls, callbacks, mutation checks, token deltas, and reentrancy guards make invalid venue/converter transitions roll back atomically. Autonomous venue-side progress fails closed because only wrapper calls update native state | stateful / atomicity / liveness | `contracts/vaults/IntermediateSettlement4626.sol:237-341,423-535,617-705`; `test/IntermediateSettlement4626Family.t.sol` |
| V-IS4626-6 | The family is unwired and undeployed; the detector permits declarations/tests, factory-local construction, and child-private ledger open/record-intermediate/settle only. Mutable-rate AMM/auction converters need a separately owner-reviewed fixed policy; no economic activation decision is selected. Native-terminal derivation evidence is focused 9/9, family 21/21, Stage-5 composition 11/11, provenance 30/30, exact normalized ABI, green 279-shape/live dormancy, and frozen pre-edit 17/17 plus hardened post-edit 17/17 compile-valid mutants. Current selected-address cold deposit/request/claim/conversion gas is 221,788/529,413/212,910/220,185; child creation/runtime is 26,181/16,955 bytes and factory creation/runtime is 30,746/3,545 bytes. Gas is diagnostic and never overrides correctness | cross-organ / dormancy | `scripts/check-carry-dormant-boundaries.py`; `test/IntermediateSettlement4626Family.t.sol`; `test/IntermediateNativeTerminalDerivationEquivalence.t.sol`; `mutation_campaign/IntermediateNativeTerminalDerivationPre/REPORT.md`; `mutation_campaign/IntermediateNativeTerminalDerivationPost/REPORT.md` |
| V-IS4626-7 | The unchanged `authenticatedInnerShares()` ABI derives `totalSupply()` exactly. The stored mirror, paired deposit/request writes, and redundant equality guards are removed while physical venue-share backing and native/intermediate pending, custody, conversion, delivery, and replay facts remain independent. Slots 6–13 shift to 5–12. The focused suite passes 26/26 with two 256-run fuzz properties, the family passes 21/21 with two 256-run fuzz properties, native-terminal passes 9/9, Stage-5 composition passes 11/11 with four 10,000-run fuzz properties, provenance passes 30/30, and 279-shape/live dormancy passes. The frozen post campaign kills 92/92 compile-valid mutants with zero survivors/errors; two zero-clear equivalents are excluded rather than counted as kills. Fresh independent refutation found no remaining finding. The layout/codehash/initcode/factory/CREATE2 change is fresh-deployment-only; arbitrary-storage and future-writer claims remain outside the proof, gas is diagnostic only, and no activation, wiring, deployment, or economic decision follows | stateful / conservation / fresh deployment | `contracts/vaults/IntermediateSettlement4626.sol:99-110,243-275,309-346,361-538,554-584`; `test/IntermediateAuthenticatedSharesDerivationEquivalence.t.sol`; `scripts/targeted-mut-intermediate-authenticated-shares-post.sh`; `mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/REPORT.md`; `mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/FRESH_REVIEW.md`; `mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/equivalent-mutants/RATIONALE.md` |
| V-CS4626-1 | Factory reconstruction and CREATE2 bind the exact child template, controller, venue, terminal asset, family/version, capability `0x05`, finality profile, configuration hash, and registered runtime codehash; activation also requires a direct immutable venue policy because proxy codehash cannot authenticate mutable implementation semantics | cross-contract provenance / policy | `contracts/vaults/CancellableStreaming4626Factory.sol:18-162`; `contracts/interfaces/ICancellableStreaming4626.sol:6-84` |
| V-CS4626-2 | Only the controller deposits, opens the one live request, or cancels it; request opening retires exact authenticated venue shares, moves no terminal asset, requires exact ACTIVE native status, and permanently consumes a unique request ID and ledger key | stateful / conservation / replay | `contracts/vaults/CancellableStreaming4626.sol:246-361`; `test/CancellableStreaming4626Family.t.sol:393-430,606-648` |
| V-CS4626-3 | Permissionless progress requires the exact stored ACTIVE pre-state, a strict remaining-unit decrease, exact preservation of unrelated active shares, and records only the in-call terminal receipt; settlement requires objective SETTLED/zero native state | external boundary / finality | `contracts/vaults/CancellableStreaming4626.sol:364-416`; `test/CancellableStreaming4626Family.t.sol:430-478,649-717` |
| V-CS4626-4 | Cancellation accepts only exact ACTIVE-to-CANCELLED/zero native state, no terminal-asset movement, and exact return of every still-pending venue share; prior receipts remain classified against fulfilled basis while returned shares restore the remaining floor-pro-rata basis and controller ownership | arithmetic / cancellation | `contracts/vaults/CancellableStreaming4626.sol:418-459`; `test/CancellableStreaming4626Family.t.sol:430-505,555-606` |
| V-CS4626-5 | Cancellation assumes returned venue shares remain par-valued for admission. Haircut, penalty, terminal-asset, partial-return, or mixed-return cancellation needs another immutable profile; no timeout authorizes or terminalizes cancellation | cross-organ / policy | `contracts/vaults/CancellableStreaming4626.sol:418-459`; `test/CancellableStreaming4626Family.t.sol:555-606` |
| V-CS4626-6 | The family is unwired and undeployed; the gate permits declarations/tests, factory-local construction, and child-private ledger open/record-terminal/settle/cancel only. It exposes no intermediate, push, reward, re-kick, cooldown, owner/admin, or upgrade path. Evidence is 24/24 plus 256 fuzz, ledger 17/17 plus 10,000 fuzz, gas 507,041/140,439/122,323, runtime 14,160/3,496, creation 22,728/27,244, and argument-inclusive initcode 22,952/27,372 bytes | cross-organ / dormancy | `scripts/check-carry-dormant-boundaries.py`; `test/CancellableStreaming4626Family.t.sol:338-850` |
| V-CVI-11 | A redemption child can consume at most 200,000 gas; the outer vault derives its accounting reserve from staged receipt facts plus the failure/cursor tail, exact child failures remain venue-local, and an outer journal failure atomically rolls back rather than becoming a venue timeout. Before service, the Engine reserves EIP-150 plus the full service/post-service envelope and gives the Registry 525,000 gas. An immediately retried same vault may reuse only its own successful band-moving checkpoint; a replacement receives its own checkpoint. Both the persistent-cold first-maturity transition and the natural-maximum 604,800-lot search composed with phi expiry and first positive avoidance insertion must remain below that frame | cross-organ / bounded liveness | `contracts/RedemptionEngine.sol:60-72,231-345`; `contracts/vaults/CuratorRedemptionFacet.sol`; `test/CarryRedemptionGasHarness.t.sol` |
| V-CVI-12 | Bond and live bridge refills mint separate nontransferable claims to the curator active when funded; each ledger has an independent fourteen-day cooldown and half-open two-day withdrawal window, with request and execution capped by the requester's live claim and that ledger's current excess. The unactivated claim-repayment route mints no current shares | stateful | `contracts/vaults/CuratorBondEscrow.sol:130-208,213-295,345-468,563-609`; `test/CuratorBondEscrow.t.sol`; `test/CuratorBondGate.t.sol:305-331,450-477` |
| V-CVI-13 | For every primary-factory CV exposure transition, the factory-bound ledger validates and checkpoints the exact prior exposure before Registry membership or exposure state changes; same-timestamp writes coalesce, no-ops append nothing, checked exposure-seconds arithmetic cannot wrap, and any failure rolls the full transition back | cross-organ | `contracts/CuratorVaultFactory.sol:168-185`; `contracts/CuratorRegistry.sol:1161-1176`; `contracts/vaults/CuratorCarryLedger.sol:385-432`; `test/CuratorVaultFactory.t.sol:222-278`; `test/CuratorCarryLedger.t.sol:95-145` |
| V-CVI-14 | Each positive `realizedYield` entry from an authenticated withdrawal batch creates exactly one append-only raw observation lot retaining the original interval and batch identity; zero yield, converted rewards, donations, principal, and loss create none; frozen-upper reads are capped at 32 | stateful | `contracts/vaults/CuratorCarryLedger.sol:435-472,634-673`; `test/CuratorCarryLedger.t.sol:151-195,205-223,335-381` |
| V-CVI-15 | Bridge sizing is decimal-generic and live-exposure-only: sub-native draw dust creates zero exposure; 0/6/18-decimal ceil conversion, cumulative draws, AUM admission, and cooled withdrawals preserve `bridgeAvailable >= bridgeFloor(redemptionExposure)`; a failed pre-movement check rolls back all token and exposure state | arithmetic / cross-organ | `contracts/CuratorRegistry.sol:826-842,1161-1176`; `contracts/Transmuter.sol:2220-2247`; `contracts/vaults/CuratorBondEscrow.sol:405-468,487-560,595-609`; `test/CuratorBondGate.t.sol:188-237,275-303,374-510,668-736` |
| V-CVI-16 | While Registry `owedPhi(vault) > 0`, gain settlement recognizes no new curator or affiliate fee, mutates no fractional fee remainder, awards no fee-backed points, and creates no funded or unfunded fee lot; clearing resumes prospective recognition without reviving suppressed economics, historical funded claims remain pullable, and a failed Registry read reverts the whole settlement | cross-organ | `contracts/vaults/CuratorIncentiveFacet.sol:310-334`; `test/CuratorVaultIncentivesIntegration.t.sol:954-1055` |
| V-CVI-17 | Every exact `BRIDGE_REFILL` receipt that mints live curator shares increases only physical `bridgeAvailable` and leaves the pre-existing `bridgeDeficit` unchanged, including partial/full depletion, succession, and third-party sponsorship; debit replay and bridge withdrawal floors remain independent | stateful / cross-organ | `contracts/vaults/CuratorBondEscrow.sol:160-208,299-342,405-468`; `test/CuratorBondEscrowLenderYieldDebit.t.sol:162-193,282-297`; `test/CuratorBondEscrow.t.sol` |
| V-CRN-1 | Every primary CuratorVault ordinary increase remains pending seven days at the old active rate; replacement restarts the deadline, equality/decrease clears pending, decrease is φ-lock-gated, and a φ-forced avoidance increase is immediate | stateful / cross-facet | `contracts/CuratorRegistry.sol:816-860`; `contracts/CuratorPhiFacet.sol:58-90,261-271`; `contracts/lib/CuratorPhiStorage.sol:20-28` |
| V-CRN-2 | Pending notice is vault-keyed across succession and direct permissionless apply plus settlement/APR/refresh/redemption checkpoints converge on the same activation; proposal/replacement/cancellation/immature apply leave APR checkpoint state unchanged | cross-organ | `contracts/CuratorRegistry.sol:821-860,1094-1122,1150-1170,1374-1420` |
| V-CRN-3 | Late activation splits accrual exactly at original `validAt`, carries one division remainder, and preserves saturation; CarryLens reports active/pending/deadline/matured without promoting declared notice into observed-funded rank | arithmetic / UX | `contracts/CuratorPhiFacet.sol:93-118`; `contracts/lens/CarryLens.sol:186-198,315-338` |
| V-AEL-1 | Every mutation is restricted to the immutable bound vault; the ledger has no custody, token movement, owner, upgrade, or outgoing arbitrary call path | structural | `contracts/vaults/AsyncExitLedger.sol:7-10,81-115,381-383`; `test/AsyncExitLedger.t.sol:54-80` |
| V-AEL-2 | Every open/re-kick external key is a permanent venue-scoped replay guard; soft stale/rekick changes liveness status without deleting ticket value facts or claim rights | stateful | `contracts/vaults/AsyncExitLedger.sol:117-127,268-287,376-379`; `test/AsyncExitLedger.t.sol:163-190,332-392` |
| V-AEL-3 | Positive reserved basis requires nonzero retired units; pending receipts never recognize yield or loss; settlement and cancellation preserve exact basis/receipt conservation, partial returned units restore floor-pro-rata basis, and full return restores all residue | arithmetic | `contracts/vaults/AsyncExitLedger.sol:129-168,298-358`; `test/AsyncExitLedger.t.sol:122-160,191-331,517-581` |
| V-AEL-4 | Outstanding intermediate units forbid a terminal transition, and every terminal ticket rejects later mutation; production integration must attest that no venue-native claim remains before calling the final classifier | cross-organ | `contracts/vaults/AsyncExitLedger.sol:221-257,337-388`; `test/AsyncExitLedger.t.sol:393-431,474-516` |
| V-AEL-5 | Bridge advances and beneficiary succession do not change `lastProgressAt`; curator funding or payee administration cannot masquerade as venue recovery | stateful | `contracts/vaults/AsyncExitLedger.sol:259-266,290-296`; `test/AsyncExitLedger.t.sol:432-473` |
| V-CPD-1 | Positive protocol delivery preserves outer vault guard, vault custody/canonical caller, original delivery order, rollback and vault-only recognition/idle/arrears/curator/baseline accounting. Direct implementation calls reject. Seven boundary tests passed in V7 (2026-10-31); broader scoped evidence and unwaived gates remain in the custody memo | cross-organ / reentrancy / atomicity | `contracts/vaults/CuratorVault.sol:961-1058`; `contracts/vaults/CuratorIncentiveFacet.sol:330-360`; `test/CuratorProtocolDeliveryBoundary.t.sol:113-202` |
| V-KERC-1 | Manual funding credits active-tenure shares only after exact sponsor debit/escrow credit and tenure recheck; held reserve is at least booked, while donations mint no shares | cross-organ / custody, scoped native V7 | `CuratorSupplyFacet.contributeKeeperReserve`; `KeeperReserveCustody.t.sol` |
| V-KERC-2 | Historical owner withdrawal obeys the 14-day plus half-open 2-day request, current/original caps, locks and enabled floor; exact release failure rolls back ledger and physical effects | cross-organ / time, scoped native V7 | `CuratorSupplyFacet.executeKeeperReserveWithdrawal`; `KeeperExecutionReserveEscrow.release` |
| V-KERC-3 | Factory clone/predictor and immutable escrow binding preserve actual paired-token identity for both CDT/paired vaults, without current-registry dependency on withdrawals or implicit admission/work authority | provenance / architecture, scoped native V7 | `CuratorVaultFactory.ensureKeeperExecutionReserveEscrow`; `docs/CS3-KEEPER-RESERVE-CUSTODY.md` |
| V-KERL-1 | Every successful guarded withdrawal/execution stores a permanently positive amount, so `processed == (amountNative != 0)` reconstructs each raw getter tuple without a separate presence word; the former ownerless withdrawal selector is preserved only as an unconditional revert | structural / replay | `contracts/vaults/KeeperExecutionReserveLedger.sol`; `test/KeeperOperationProcessedDerivationEquivalence.t.sol` |
| V-KERL-2 | Only the bound vault can record funding, configure reserve constraints, lock/release a job budget, debit that same job once, or withdraw against a matured owner request; execution identity is the full ordered ticket/execution pair, and replay/conflict remains stable after depletion | stateful / ordering | `contracts/vaults/KeeperExecutionReserveLedger.sol`; `test/KeeperExecutionReserveLedger.t.sol` |
| V-KERL-3 | Contributions mint nontransferable shares to the active curator tenure; productive spending reduces all live owner values pro rata while pre-debit checkpoint ownership remains queryable after full depletion and successor refill | stateful / historical ownership | `contracts/vaults/KeeperExecutionReserveLedger.sol`; `test/KeeperExecutionReserveLedger.t.sol` |
| V-KERL-4 | Withdrawal is bounded by the original share and native-value snapshot, current owner value, existing job locks, and the enabled floor; a partial execution leaves only its remaining original request eligible in the 14-day cooldown plus half-open 2-day window, and later funding never inherits the old window | stateful / arithmetic / time | `contracts/vaults/KeeperExecutionReserveLedger.sol`; `test/KeeperExecutionReserveLedger.t.sol` |
| V-KWR-1 | One work root fixes its fee-funded ceiling and per-stage base maxima; stable action identity includes bound vault, root, stage, and attempt/progress index but excludes quote version, and a paid action cannot pay again | stateful / replay | `contracts/vaults/KeeperWorkRootLedger.sol`; `test/KeeperWorkRootLedger.t.sol` |
| V-KWR-2 | A recognized venue/yield receipt creates at most one source lot; keeper-first escrow, curator-owned reserve, and direct yield reward credits share its floored 500-bps allowance. Root-bound credits also consume the assigned root's immutable fee ceiling and stage budget; rootless ordinary-reserve prefunding consumes neither. A credit ID cannot change its source, route, amount, or root-binding on replay; untagged source credits are unavailable. Voluntary base/supplement credits do not consume source allowance | arithmetic / provenance | `contracts/vaults/KeeperWorkRootLedger.sol`; `test/KeeperWorkRootLedger.t.sol`; `test/KeeperWorkRootReserveComposition.t.sol` |
| V-KWR-3 | Paid START requires a fully locked FINALIZE base budget; PROGRESS and REKICK cannot use that reserved action budget; zero-reward START and FINALIZE remain recordable without funding, and no production contract constructs or mutates the dormant journal | stateful / liveness / dormancy | `contracts/vaults/KeeperWorkRootLedger.sol`; `test/KeeperWorkRootLedger.t.sol`; `scripts/check-carry-dormant-boundaries.py` |
| V-KWR-4 | The test-only atomic coordinator requires exact equality between the configured FINALIZE budget and both journal locks before paying START; late failure in either ledger rolls back the other ledger's facts, including a source credit, and both under- and over-reservation reject. A keeper-first source credit does not mint curator reserve shares; a curator-reserve source credit does | cross-ledger / atomicity | `test/KeeperWorkRootReserveComposition.t.sol` |
| V-KWR-5 | A rootless source-tagged ordinary-reserve fact can precede every work root. The test-only coordinator records that fact and active-curator-tenure reserve shares atomically; invalid tenure rolls back the source charge, replay cannot mint again, and later job locking observes actual available reserve. Rootless and root-bound reserve credits share one route total and source-lot allowance, while this fixture proves no source-to-job assignment or physical custody | cross-ledger / provenance / dormancy | `contracts/vaults/KeeperWorkRootLedger.sol`; `test/KeeperWorkRootLedger.t.sol`; `test/KeeperWorkRootReserveComposition.t.sol` |
| V-KWR-6 | A view-only source verifier accepts only an exact positive Carry raw-observation lot and full receipt from a caller-pinned ledger for the expected vault. Its stable K2 identities include Carry address, batch/entry coordinates, and receipt hash; donated value and zero-yield withdrawals cannot become source yield. It reports the Carry asset and native-unit amount without converting to paired-asset units or claiming fee eligibility | provenance / denomination | `contracts/lib/KeeperCarrySourceReceipt.sol`; `test/KeeperCarrySourceReceipt.t.sol` |
| V-BRL-1 | Every positive source-keyed debit fixes one immutable ownership epoch/checkpoint, total-share denominator, and native amount; zero debit consumes identity without creating entitlement, and exact replay cannot create another lot | stateful / replay | `contracts/vaults/BridgeRecoveryLedger.sol`; `test/BridgeRecoveryLedger.t.sol::test_SourceKeyedLotSnapshotsExactOwnership,test_ZeroDebitConsumesIdentityWithoutCreatingEntitlement` |
| V-BRL-2 | Full depletion closes but never deletes historical per-owner ownership; later epoch shares cannot alter an old lot or acquire its funded target | stateful / succession | `contracts/vaults/BridgeRecoveryLedger.sol`; `test/BridgeRecoveryLedger.t.sol::test_FullDepletionClosesEpochWithoutErasingHistoricalOwners,test_DifferentLotsKeepTheirOwnOwnershipCheckpoints` |
| V-BRL-3 | Source-authenticated recovery proceeds can fund only their linked loss lot; unattributed funding advances oldest outstanding lots first and may cross to the next only after fully funding the current head. Funding changes no live-share fact and computes owner targets from the cumulative funded prefix with full-precision flooring; native-atom residue remains reserved in its historical loss lot. Bounded pages never enumerate all owners or lots. The unactivated escrow candidate invokes FIFO funding, but the unchanged production boundary gate rejects that call; payout remains dormant | arithmetic / liveness / ordering / dormancy | `contracts/vaults/BridgeRecoveryLedger.sol`; `contracts/vaults/CuratorBondEscrow.sol:213-295`; `test/BridgeRecoveryLedger.t.sol`; `scripts/check-carry-dormant-boundaries.py` |
| V-BRL-4 | Every new paired vault binds one pinned recovery clone to its escrow; live bridge mints, withdrawal burns, and actual clipped lender-yield debits journal atomically, including zero-debit identity and full-depletion succession | stateful / rollback | `contracts/CuratorVaultFactory.sol`; `contracts/vaults/CuratorBondEscrow.sol`; `test/CuratorVaultFactory.t.sol`; `test/CuratorBridgeRecoveryBO1.t.sol` |
| V-BRL-5 | An explicit voluntary claim repayment accepts exact native paired units, funds exactly the deficit-capped complete FIFO page, refunds only excess, creates no live shares or bridge availability, and reserves historical custody in the escrow backing requirement. Before and after funding, escrow deficit equals ledger due and escrow custody equals ledger backing; replay, bad page, or inexact transfer rolls the transaction back. This is an unactivated component obligation, not a historical payout or atomic-cutover proof | cross-organ / custody / rollback | `contracts/vaults/CuratorBondEscrow.sol`; `contracts/vaults/BridgeRecoveryLedger.sol`; `test/CuratorBridgeRecoveryBO1.t.sol` |
| V-BRL-6 | Positive immutable historical entitlement authenticates only the caller's per-lot notice, including an unfunded former owner; zero, successor-without-history and rounded-zero caps reject. Active requests cannot reset, expired requests restart the full 14-day cooldown; Open denotes only the half-open 2-day clock window | temporal / historical authority; final formatted native/model evidence, no formal equivalence | `contracts/vaults/BridgeRecoveryLedger.sol:345-373`; `test/T41ProductionRecoveryNotice.t.sol`; `solidity_lift/bridge_recovery_notice.qnt:inv_historical_authority,inv_request_result,inv_window_age` |
| V-BRL-7 | Notice writes are isolated by lot/owner and leave journal funding unchanged; accepted funding/replay leaves clocks unchanged. No reservation, funded claim, claim debit or physical payout follows; future execution must separately enforce actual paired assets, current claims, aggregate live bridge floors and downward caps | separation / atomicity; final formatted native/model evidence, production payout inactive | `contracts/vaults/BridgeRecoveryLedger.sol:53-54,345-373`; `solidity_lift/bridge_recovery_notice.qnt:inv_journal_preserved,inv_funding_clock_preserved,inv_time_frame,inv_atomic_noop` |
| V-BRL-8 | Every accepted first positive owner appends once to a durable global index. Each positive loss lot captures an immutable prefix covering every owner with positive historical shares, and the sum of prefix historical weights equals its checkpoint denominator. Burns, returns, replay and epoch succession cannot lose owners or extend old prefixes. Zero-weight entries are allowed; completeness requires indexing from initialization, without migration/backfill | stateful completeness / replay / succession; scoped native 160 passed, no formal equivalence | `contracts/vaults/BridgeRecoveryLedger.sol:56-58,86-116,134-171,306-318`; `contracts/interfaces/IBridgeRecoveryLedger.sol:132-146`; `test/R46HistoricalOwnerIndex.t.sol::testFuzz_EveryLotPrefixExactlyCoversHistoricalShareDenominator` |
| V-BFR-1 | Accepted start/process/seal calls recheck initialized code-bearing ledger/factory/vault/recorder identities against constructor pins. Read-only views do not run this binding guard. Canonical instance provenance must be authenticated by future integration; equality/code checks alone do not establish it | binding / cross-organ; bounded model and scoped native checks verified | `contracts/vaults/BridgeFundingReconciler.sol:29-44,155-180`; `test/R46BridgeFundingReconciler.t.sol` |
| V-BFR-2 | Permissionless progress consumes exactly the next canonical 1..32 prefix entries with exact cursor and no duplicate owner, including zero weights. Progress mutates staging only; sealed outputs require full prefix and weight sum S. EVM rollback is structural; reviewed prewrite rejection checks are not late-page dependency-failure fault-injection evidence. Unsealed/unprocessed owner facts cannot be approved | paging / atomicity / sealing; bounded model and scoped native checks verified | `contracts/vaults/BridgeFundingReconciler.sol:46-153`; `test/R46BridgeFundingReconciler.t.sol` |
| V-BFR-3 | Under immutable unique weights summing to S and a fresh monotone sealed chain, each job records owner delta floor(F1*w/S)-floor(F0*w/S), with R1=R0+(F1-F0)-sum(delta). Reserve remains a source fact and can release prior atom residue without creating physical claims or spending authority | arithmetic / conservation; bounded model and scoped native checks verified | `contracts/vaults/BridgeFundingReconciler.sol:94-129`; `test/R46BridgeFundingReconciler.t.sol` |
| V-BFR-4 | Fixed immutable lot dependencies permit later funding growth without global revision/freeze. One active job per lot serializes reconciliation facts only; the 32-entry cap bounds one call, not full-prefix catch-up cost/latency. Future scheduling/canonical authentication/incentives remain open, with no live Keeper payment or value-bearing activation | concurrency / operational liveness; unverified integration | `contracts/vaults/BridgeFundingReconciler.sol:46-57,80-92,163-180`; `docs/CS3-BRIDGE-RECOVERY-LEDGER.md` |
| V-LYA-1 | Every liability fixes junior at `floor(totalDue × 80 / 100)` and senior as the complement; cumulative-prefix funding preserves the final split under every installment partition. Compact storage reconstructs the exact legacy liability/funding tuples, immutable-vault origin, and lot IDs in O(1), while retained junior aggregate roots prevent global rerounding | arithmetic | `contracts/vaults/LenderYieldAllocationLedger.sol:193-205,248-260,290-314,428-442,638-655`; `test/LenderYieldAllocationDerivationEquivalence.t.sol:118-212,372-402,615-741`; `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:374-400,676-710` |
| V-LYA-2 | Every funded lot allocates only from historical SacrificeLedger share-time for its immutable interval; current balances and the current-supply paid-yield index cannot redirect it | stateful | `contracts/vaults/LenderYieldAllocationLedger.sol:243-258,421-469`; `test/LenderYieldAllocationLedger.t.sol:318-371` |
| V-LYA-3 | Whole-native plus `1e36` fractional indexing preserves indexed value plus explicit AR1 residue equal to funded value; the 8-word lot retains the index basis and reconstructs all four result fields with overflow-safe `Math.mulDiv`/`mulmod`; bounded cursor materialization is page-partition invariant and never exceeds indexed ownership | arithmetic | `contracts/vaults/LenderYieldAllocationLedger.sol:52-63,453-473,556-631`; `test/LenderYieldAllocationLedger.t.sol:485-561`; `test/LenderYieldAllocationResultDerivationEquivalence.t.sol:297-370,552-588,713-787` |
| V-LYA-4 | Liability and consumption replay accept only identical facts, conflicts and overfunding cannot consume another source credit, and all mutation remains bound-vault-only with no custody | cross-organ | `contracts/vaults/LenderYieldAllocationLedger.sol:121-218,275-296,483-489`; `test/LenderYieldAllocationLedger.t.sol:233-258,373-483` |
| V-LYA-5 | Production derives exactly one allocation from each canonical vault-liability record and bounds or aggregates authenticated funding installments before they append permanent lender lots | cross-organ / liveness | dormant activation obligation; `contracts/vaults/LenderYieldAllocationLedger.sol:150-191,202-289,326-357` |
| V-S5PM-1 | A paired Stage-5 provenance status is valid only when the fixed factory, five Carry satellites, BO1 recovery clone, and bond escrow agree on runtime codehash where applicable, implementation, factory, vault, initialization, authorized escrow, reverse recovery link, asset/Registry facts, and the factory-published liability authority address plus codehash | structural / cross-organ | `contracts/vaults/CarryStage5ProvenanceManifest.sol:196-333`; `test/CarryStage5ProvenanceManifest.t.sol:350-505` |
| V-S5PM-2 | Canonical Registry↔factory/Transmuter, Transmuter↔SacrificeLedger, paired asset, and paired-credit factory/implementation/authority identity are conjunctive; every external probe is a bounded exact-32-byte staticcall whose failure yields an invalid status | structural / failure isolation | `contracts/vaults/CarryStage5ProvenanceManifest.sol:295-389`; `test/CarryStage5ProvenanceManifest.t.sol:438-565` |
| V-PCE-1 | Every increment is isolated by permanent ID, borrower position, and source vault; recovery retires only the named increment, and every live getter derives exact `original - retired` from the stored lifetime counters | stateful / conservation | `contracts/vaults/PositionCarryExposureLedger.sol:74-226`; `test/PositionCarryExposureLedger.t.sol:126-293,313-406`; `test/PositionCarryExposureDerivationEquivalence.t.sol:147-299` |
| V-PCE-2 | Only the immutable code-bearing coordinator may mutate; identical retries are idempotent, conflicting ID reuse and over-retirement revert atomically, and the ledger has no custody or outgoing call surface | structural / replay | `contracts/vaults/PositionCarryExposureLedger.sol:13-60,62-150`; `test/PositionCarryExposureLedger.t.sol:44-124,199-287` |
| V-PCE-3 | Production activation requires canonical coordinator authenticity and collision-free deterministic lifecycle IDs tied atomically to the real Transmuter draw/recovery; neither is supplied by the dormant ledger itself | cross-organ / dormancy | `scripts/check-carry-dormant-boundaries.py`; no production caller or constructor wiring |
| V-CL-1 | CarryLens is stateless and read-only, checks canonical bindings, bounds dynamic result sets, and treats false availability as unknown; keeper-floor and historical E1 facts remain unavailable rather than zero-valued authority | structural / UX | `contracts/lens/CarryLens.sol:147-298,300-637`; `test/CarryLens.t.sol:411-701` |
| V-AAWP-1 | Six explicit caller-selected decoders remain bounded read-only observations; exact return lengths and narrow fields fail closed to UNKNOWN, action/amount describe candidates only, and stateVersion neither authenticates the target nor guarantees execution | structural / observation boundary | `contracts/vaults/AsyncActiveWorkPreview.sol:76-200,202-374,394-440`; `test/AsyncActiveWorkPreview.t.sol:17-64,294-306,360-376,496-512` |
| V-CVF-1 | Each CuratorVault factory reconstructs both STOP-prefixed external code-store shards exactly; its stored length/hash match the active build's creation code, CREATE2 prediction includes the pinned DeploymentVaultFactory constructor argument, and all initcode/store size ceilings hold | structural | `contracts/CuratorVaultFactory.sol:96-123,160-199`; `script/DeployFullSystem.s.sol:1572-1577,1605-1615`; `test/CuratorVaultFactory.t.sol:239-264,285-310,320-326` |
| V-CRI-1 | At every successful Transmuter exposure sync or complete ordinary-rate refresh, independently read carry-ledger live exposure equals the Registry cache and RateIndex live amount; stored ordinary observed-funded band and mature eligible weight equal checkpoint-scoped ghosts until another explicit settlement | structural / lazy-state | `contracts/CuratorRateIndex.sol:155-165,288-323`; `test/CuratorRateIndex.t.sol`; `test/invariants/CuratorRegistryInvariants.t.sol:207-273,359-423,530-533,643-672` |
| V-CRI-2 | Every band touched by the bounded handler has exact swap-pop member count/page, live AUM, and bitmap successor occupancy matching the three current settled ghosts; abandoned bands are empty and member order has no semantic meaning | stateful | `contracts/CuratorRateIndex.sol:487-493,590-692`; `test/invariants/CuratorRegistryInvariants.t.sol:215-272,674-725,944-962` |
| V-CRI-3 | Avoidance-tree `(aum, bandAum)` aggregates conserve the independently captured mature exposure facts, and cheapest-9% selection includes the exact partial boundary amount without treating elapsed time alone as settlement | arithmetic / stateful | `contracts/CuratorRateIndex.sol:427-478,694-810`; `test/invariants/CuratorRegistryInvariants.t.sol:729-775` |
| V-CRI-4 | Declared obligations, pending-rate activation, primary cumulative-payment telemetry, and atomic settlement cannot move ordinary observed rank; only a complete authenticated observed-rate or exposure publication changes this harness's membership | cross-organ / negative control | `contracts/CuratorRegistry.sol:719-784,820-884,952-972,1100-1156`; `test/CuratorRegistry.t.sol:668-805`; `test/invariants/CuratorRegistryInvariants.t.sol:275-357,790-795,913-942` |
| V-CRI-5 | Transmuter exposure publication checkpoints the factory-bound carry ledger before Registry exposure/index mutation and validates the resulting live state; a checkpoint or validation failure rolls ledger, Registry cache, and RateIndex membership back atomically | cross-organ / negative control | `contracts/CuratorRegistry.sol:1293-1369`; `contracts/CuratorRegistryRateFacet.sol:22-45,78-86`; `test/invariants/CuratorRegistryInvariants.t.sol:799-801,964-971` |
| V-RE-SCALAR-1 | Engine pins the code-bearing Registry-bound RateIndex at construction after an exhausted-cursor capability probe returns false/zero/zero; scalar reads return the exact indexed vault/live exposure or explicit absence for a valid exhausted cursor, preserve invalid-band reverts, and leave checkpoint/reindex/service cursor behavior unchanged | structural / cross-organ | `contracts/RedemptionEngine.sol:54,126-138,237-296,361-366`; `contracts/CuratorRateIndex.sol:639-650` |

V-CRI-1 through V-CRI-5 deliberately model ordinary observed-funded ranking;
their bare bounded vaults cannot reach a real phi incident. Phi override,
membership migration, and release back to ordinary rank are instead exercised
on the paired-vault stack in `test/CuratorPhiIntegration.t.sol:693-735,790-809`.

**E1 live-derivation status.** A parent-focused equivalence run passed 23/23 at
10,000 fuzz runs before the conservation-view expansion; the final parent-run
expanded suite passed 24/24 at 10,000. Exact ABI metadata/signatures compare
clean. The final parent-run targeted campaign killed all 15 live-expression and
conservation-tuple mutants, with no survivor, runner error, or compile-only kill
(`mutation_campaign/E1LiveDerivation/REPORT.md`). Exact pre-refactor bytecode
measurement saved 91,462 gas on one cold increment and 9,348 on one cold
recovery; four aggregate live reads cost 8,924 more, while four conservation
reads saved 9,090. Gas evidence does not replace the equivalence and mutation
gates.
The lifetime original/retired counters and cleared-max saturation blocker are
unchanged; their repair semantics remain parked as owner choice 7.

**Lender-split derivation status.** Parent verification passed 10/10 derivation
tests at 10,000 fuzz runs, 14/14 legacy tests at 10,000, 11/11 composition tests
at 10,000, and 30/30 provenance tests; the exact ABI comparison was identical.
The pre-refactor and post-refactor negative controls killed 15/15 and 19/19
mutants, and a fresh source review was clean
(`test/LenderYieldAllocationDerivationEquivalence.t.sol`;
`mutation_campaign/LenderSplitDerivationPre/REPORT.md`;
`mutation_campaign/LenderSplitDerivationPost/REPORT.md`). Runtime/creation moved
9,645/9,691 → 9,713/9,759 bytes (+68/+68). Exact cold gas moved:
`recordLiability` 264,929 → 193,965 (-70,964), `recordFunding` 786,321 → 679,859
(-106,462), liability view 4,099 → 4,035 (-64), funding-record view 3,306 →
4,109 (+803), senior aggregate 828 → 1,000 (+172), and conservation 2,436 →
2,347 (-89). Gas was measured only after the correctness gates passed. Lifetime,
index/materialization, tranche-cardinality, activation, and owner-decision
boundaries are unchanged.

**Allocation-result/origin derivation status.** Parent verification passed
12/12 result tests, 10/10 prior split tests, 14/14 legacy tests, and 11/11
Stage-5 composition tests at 10,000 fuzz runs, plus 30/30 provenance tests. The
61/61 ABI comparison was exact, the 279-shape dormancy self-test and live scan
were green, the pre/post targeted campaigns killed 18/18 and 22/22 mutants, and
fresh source review was clean
(`mutation_campaign/LenderAllocationResultDerivationPre/REPORT.md`;
`mutation_campaign/LenderAllocationResultDerivationPost/REPORT.md`).
Runtime/creation fell 9,713/9,759 → 9,485/9,531 bytes (-228/-228). State-gas
measurements were secondary and their first/repeat labels reflect same-test
ordering with `vm.cool(address)`, not strict all-slot cold/warm proof. No
activation, wiring, lifetime-semantic, or owner decision changed.

**Intermediate native-terminal derivation status.** The stored mirror was
removed and the interface-compatible getter now derives
`activeTicketId != 0 && activeRemainingClaim == 0`. The focused 9/9 proof covers
idle, open nonterminal, partial claims with and without receipts, native terminal
with outstanding conversion, same-call terminal clear, failed
status/runtime/claim/conversion rollback, two lifecycles, callback-time reads,
and exact selector/raw returndata. Family 21/21, Stage-5 composition 11/11,
provenance 30/30, exact normalized ABI, the 279-shape/live
dormancy gate, and frozen pre 17/17 plus hardened post 17/17 compile-valid
mutation campaigns are green;
fresh review found no defect
(`test/IntermediateNativeTerminalDerivationEquivalence.t.sol`;
`mutation_campaign/IntermediateNativeTerminalDerivationPre/REPORT.md`;
`mutation_campaign/IntermediateNativeTerminalDerivationPost/REPORT.md`). Cold
request gas is 524,890 → 524,890; claim is 209,598 → 207,523 (-2,075), conversion is
212,002 → 210,405 (-1,597), and child creation/runtime is
26,302/17,076 → 26,303/17,077 bytes (+1/+1). Gas is diagnostic and never
overrides correctness. Removing the word changes concrete storage layout, so
only fresh deployments may use this layout; the exact creation-code stores must
be rebuilt for the eventual deployment build
(`contracts/vaults/IntermediateSettlement4626Factory.sol:7-14,40-47,65-104`).
This narrow evidence is not full-system proof and makes no activation, wiring,
economic-policy, deployment, or owner decision.

**Intermediate authenticated-share derivation status.** The unchanged
`authenticatedInnerShares()` ABI now returns `totalSupply()`. The stored mirror,
paired deposit/request writes, and redundant equality guards are removed, while
physical venue-share backing and every native/intermediate pending, custody,
conversion, delivery, and replay fact remain independent
(`contracts/vaults/IntermediateSettlement4626.sol:99-110,243-275,309-346,361-538,554-584`).
Slots 6–13 shift to 5–12. Child creation/runtime is 26,181/16,955 bytes and
factory creation/runtime is 30,746/3,545 bytes. Selected-address cold gas is
221,788/529,413/212,910/220,185 for deposit/request/claim/conversion. The
post-edit focused suite passes 26/26 with two 256-run fuzz properties, the
family passes 21/21 with two 256-run fuzz properties, and native-terminal
passes 9/9. Stage-5 composition passes 11/11 with four 10,000-run fuzz
properties, provenance passes 30/30, the 279-shape dormancy self-test plus live
scan are green, and the frozen post campaign kills 92/92 compile-valid mutants
with zero survivors/errors. The two zero-clear equivalents are excluded rather
than counted as kills
(`mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/REPORT.md`;
`mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/equivalent-mutants/RATIONALE.md`).
Fresh independent refutation found no remaining Critical, Major, Minor, or
Advisory issue. Gas is diagnostic only; arbitrary
storage corruption and future off-invariant supply writers remain outside the
proof; the storage/codehash/initcode/factory/CREATE2 change is
fresh-deployment-only; and no activation, wiring, deployment, or economic
decision follows.

**Verification status.** V-CVI-1 through V-CVI-8 have focused L4 Foundry
coverage in `test/CuratorVaultIncentivesIntegration.t.sol:190-433`. V-CVI-9 is
covered by `test/CuratorVenueProvenance.t.sol:42-109`; V-CVI-10 is covered by
the focused paired-bond and lender-bridge tests in `test/CuratorBondGate.t.sol`
and `test/CuratorBondEscrow.t.sol`. V-CVI-11's correctness properties are
covered by the journal-rollback, positive-head deferral, and cold
first-loss/failure composition regressions in
`test/CarryRedemptionGasHarness.t.sol`. The same harness is intentionally 16/22:
the one-lot and natural-maximum-cardinality checkpoint detectors plus the real
lender-route regression pass, while six performance/architecture ceilings
remain red after authenticated exposure
checkpointing; generic nested DeploymentVault recall still does not fit the
fixed child envelope, and the formerly borderline ten-child idle path now
exceeds its ceiling because redemption closure also writes exact exposure
history. V-CVI-12 is covered by the escrow suite. V-CVI-13 and V-CVI-14 feed
the live RateIndex: exposure checkpoints determine immediate redemption
membership and matured avoidance weight, while complete frozen-upper
observation refreshes publish observed-funded rate atomically. Hard rollback
remains mandatory; gas ceilings remain guardrails. Focused coverage is in
`test/CuratorVaultFactory.t.sol`, `test/TransmuterDrawTracker.t.sol`,
`test/CuratorCarryLedger.t.sol`, `test/CuratorRateStage4.t.sol`, and
`test/invariants/CuratorRegistryInvariants.t.sol`.
V-CVI-15 is covered by `test/CuratorBondGate.t.sol`: the suite exercises 0, 6,
and 18 paired-asset decimals, sub-native dust, current-exposure AUM admission,
exact post-draw rollback, cumulative draws, and a cooled withdrawal that is
recapped by the later live floor. The bridge rate source is Registry
`effectiveRate`: active phi overrides ordinary bootstrap/observed-funded rate.
V-CVF-1's external-store
reconstruction, size bounds, CREATE2 formula, and oversized-initcode rejection
are covered by `test/CuratorVaultFactory.t.sol:239-264,285-310,320-326`.
V-CRI-1 is covered by the separate sub-floor redemption-membership,
zero-avoidance-weight, and explicit eligibility-lag regressions in
`test/CuratorRateIndex.t.sol`.
V-AEL-1 through V-AEL-5 are covered by the focused 17-test lifecycle,
authorization, replay, overflow-rollback, and 10,000-run conservation fuzz suite
in `test/AsyncExitLedger.t.sol`. They prove only the dormant raw-fact ledger;
production finality attestation, venue hooks, custody, routing, and economics are
not implemented or proven.
V-LYA-1 through V-LYA-4 are covered by
`test/LenderYieldAllocationLedger.t.sol`. This proves the dormant allocator's
arithmetic, history, pagination, replay, rollback, and conservation only; it
does not activate custody, payout, a production caller/factory, or the unresolved
origin-vault → Transmuter tranche-key policy.
V-SOS4626-1 through V-SOS4626-6 have 22/22 focused tests in
`test/ScheduledOneShot4626Family.t.sol`. Cold request and finalization measure
462,009 and 116,114 gas respectively; child and factory runtime sizes are 12,400
and 23,306 bytes. This is dormant local conformance only: no production path
admits the family, and activation still requires funded candidate-specific
lifecycle conformance beyond runtime codehash identity. Its inherited
fail-closed/net-realizable quote behavior is not an unqualified ERC-4626
compliance claim; fee-exclusive conversions and limit-independent previews
remain an activation-review item.
V-SC4626-1 through V-SC4626-6 are exercised by
`test/StreamingClaim4626Family.t.sol`, including repeated partial receipt,
strict remaining-claim progress, terminal classification, active-share
preservation, donation, malformed/gas/reentrancy rollback, and provenance
cases. The focused suite passes 15/15; cold request/partial-progress gas is
469,406/150,183, and child/factory runtime is 12,804/23,720 bytes. This is
dormant local evidence only. No production caller admits or uses the family,
and no funded candidate lifecycle, controller callback, proxy implementation
commitment, or strict ERC-4626 quote-compliance claim exists.
No CuratorVault incentive L7 mutation campaign is recorded in the current
property catalogue, so these obligations are executable regression coverage,
not a formal-verification or mutation-survival claim.

### 10.5 Cross-cut with W1 rate machinery {#curator-w1-seam}

The W1 removals (CreditPriceController + CdtOracle delete, under-peg bump delete,
interest-*destination* delete) are HP-1 + HP-19: the repay-remint arb floor
replaces the redemption/CPC peg mechanism, so the redemption queue manages
liquidity *timing* only. `Cdp.avoidanceRateSource` / `IAvoidanceRateSource` is
the intentional config-fallback seam fed by the registry's cheapest-9%-depth,
matured-exposure-weighted effective observed/phi APR bands (HP-35b). An unwired
source (`address(0)`) uses the base-rate fallback by design.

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
`RuleVaultFactory is CuratorVaultFactory`; its carry, containment, recall, and
arrears behavior are preserved. Curator alignment is now live
through the vault's fixed delegatecall facet and namespaced storage;
the current loss, fee, skin, vesting, and authorization obligations are
V-CVI-1 through V-CVI-8 in §10.4
(`contracts/vaults/CuratorVault.sol:573-591,779-842,922-1029,1083-1155`;
`contracts/vaults/CuratorIncentiveFacet.sol:18-309`).
The additional factories are
`DiscoVaultFactory` for pooled MBRN backing management and `TrancheVaultFactory`
for pooled CDT tranche management. Both inherit `AlignedVaultBase` and explicitly
report `redemptionCapable() == false`; listing them does not grant carry coverage.
`TrancheVault` nevertheless exposes a separate, non-ERC-4626
`redeemForPaired` exit for its senior side only. The recipient must equal the
caller. The request is capped by both `previewRedeem(maxWrapperShares)` and the
vault's live senior net claim, then routes the vault's internal Transmuter shares
through the share-only redemption seam. After the call, the wrapper measures the
actual pre/post senior-claim decrease, burns the ceil inverse against the pre-call
OZ virtual-asset/share snapshot, debits its baseline by that same measured loss,
and rechecks backing. This makes any inner ceil-rounding representability loss
fall on the exiting wrapper user rather than remaining holders
(`contracts/vaults/TrancheVault.sol:68-82,420-498`;
`test/TrancheVaultPairedRedemption.t.sol:193-355`). Standard CDT
`withdraw`/`redeem` behavior and the registry classification remain unchanged;
there is no pooled junior paired-redemption policy.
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
`recordPayment` once, while `owedProtocol`, consumed allowance, and carried
remainder remain on their existing exact-once paths
(`contracts/vaults/CuratorVault.sol:961-1058`;
`contracts/CuratorRegistry.sol:620-684,798-827`).
DiscoVault/TrancheVault have no protocol-payment leg; their ordinary reward
settlements do not call either registry payment method. Source:
`contracts/CuratorRegistry.sol` (`recordPayment`, `settlePayment`),
`contracts/vaults/DiscoVault.sol` (`processRevenue`),
`contracts/vaults/TrancheVault.sol` (`settle`), and
`script/DeployFullSystem.s.sol` (`_wireCurator`).
