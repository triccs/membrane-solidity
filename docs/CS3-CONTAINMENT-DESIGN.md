# CS-3 v2 — the containment flow

**Date:** 2026-09-07
**Branch:** `feat/coverage-containment-curatorvault`
**Status:** DESIGN + IMPLEMENTATION. Rulings C1–C6 below are made on this branch;
C1 and C2 answer the two questions the board left open under T15.

Upstream authority, in precedence order:

1. `AGENT_BOARD.md` (worktree `carry-spine-risk-review`, branch
   `docs/carry-spine-risk-review`) — **ruling T15**, the containment fork table
   (board §"CONTAINMENT — easy or not depends on ONE fork"), and the open-item
   list at board §"🔴 OPEN — the containment flow has NOT been designed".
2. `docs/CARRY-SPINE-OFFSET-DESIGN.md` §3.2 (H3) — carries a NOT-RATIFIED banner;
   the board supersedes it where they differ.

---

## 1. The rule

> Coverage — the reduced (zero) rate on deployed debt — is **unclaimable** unless
> the borrower's principal sits behind a **listed, `redemptionExposed`
> CuratorVault**.

Why. Capital deposited straight into a `DeploymentVault` is in **no listed
vault**. `RedemptionEngine._walk` iterates `registry.bucketMembers(b)` and skips
anything not `registry.redemptionExposed(...)`
(`contracts/RedemptionEngine.sol:243,254`), so no redemption walk can ever reach
a direct DV depositor. Zero-rating that capital is zero-rating something the
protocol cannot test — which is the whole fake-venue class CS-3 exists to close.

## 2. What T15 settled, and what it actually costs in code

T15 took the **easy fork**: the borrower gets a *segregated, non-fungible
position* in the CuratorVault, i.e. `DeploymentVaultBase.depositPrincipal` moved
up one layer, unchanged. No per-depositor cost-basis ledger on an ERC-4626, no
"does coverage follow transferred shares?" question.

**The segregation property is already true in code.** `CuratorVault` shares are
non-transferable by construction:

| Guard | Line |
|---|---|
| `_update` reverts `SharesNotTransferable` unless mint/burn | `contracts/vaults/CuratorVault.sol:371-374` |
| `approve` reverts unconditionally | `:376-378` |
| `transferFrom` reverts unconditionally | `:380-387` |
| `_deposit` requires `receiver == caller` | `:417` |
| `_withdraw` requires `receiver == owner_ == caller` | `:436` |

So a CuratorVault share balance is *already* a per-owner, non-transferable
position. Nothing new needs to be invented to make it segregated; the only thing
missing was the cost basis. That is exactly why T15 calls this a port.

Consequence: **lender deposits and borrower deposits use the same entrypoint and
the same share ledger.** A lender accrues `depositPrincipal` too, harmlessly —
coverage only ever materialises for an address that Cdp has stamped in
`venueCoverageClaimedBy`. This is byte-for-byte how `DeploymentVaultBase` already
behaves (every depositor gets a principal entry; only stamped ones matter). T15's
"shares stay for lending curation only" is satisfied because the two roles never
contend: shares carry the pooled claim, `depositPrincipal` carries the cost basis.

---

## 3. Ruling C1 — direct-to-DeploymentVault deposits are ALLOWED, never coverage-eligible

**Ruled: allowed but never coverage-eligible.** Not refused.

Justification — refusing outright means gating `DeploymentVaultBase.deposit` /
`mint` to "listed CuratorVaults only", and that breaks four things that are not
part of this change:

| Breakage | Where |
|---|---|
| The factory's **funded conformance probe** deposits and half-withdraws as itself to prove a venue round-trips | `contracts/vaults/DeploymentVaultFactory.sol:238-253` |
| `repayUserDebt` LE recall is **per-user share based** — it burns `balanceOf(user)`. With only a CV depositing, there are no per-user DV positions left to recall | `contracts/vaults/DeploymentVaultBase.sol:546-633` |
| Every existing direct-deposit test | `test/CarryCoverage.t.sol`, `test/DeploymentVault/{Core,Recall,LEIntegration,Factory}.t.sol`, `test/invariants/DeploymentVaultInvariants.t.sol` |
| A DV is a generic ERC-4626 yield wrapper; refusing non-CV depositors makes it uncomposable for any other integrator | — |

The property in §1 is a statement about **coverage**, so it is enforced at the
**coverage seam**, which is where it is defined. A direct DV depositor is not
punished, not blocked, and not special-cased — they simply pay the full rate.

**The error lands on the CHARGE side**, which is the invariant the whole carry
spine is built on (`Cdp.sol:4082-4084`: "Every failure mode … contributes ZERO
coverage: errors land on the charge side, never the free side").

Enforcement is **two-layered**, matching the shape already used for
`venueCoverageClaimedBy` + `canonicalVenue`:

- **hard gate at registration** — `Cdp.registerDeploymentVenue` reverts
  `VenueNotCoverageEligible` for anything that is not a canonical, listed,
  redemption-exposed CuratorVault. A DV can never become one, so the revert is
  permanent and immediate rather than a silent zero.
- **soft gate at accrual** — `Cdp._positionCoverage` re-reads the predicate live
  and contributes 0 on any failure. Preserves the deliberate retroactivity of
  the allowlist: the owner unregistering a vault kills coverage in the next
  accrual without touching any position.

## 4. Ruling C2 — eligibility = owner-canonical AND listed AND `redemptionExposed`

`CuratorRegistry.list()` is **permissionless** — the only gate is
`IFactoryView(vaultFactory).isFactoryVault(vault)`
(`contracts/CuratorRegistry.sol:391-393`). Listing therefore proves *code
identity*, not *good behaviour*.

The economic machinery that is supposed to give listing teeth — φ (T9/T13/T16),
exclusion-on-failure (T6/T10), the tracked AUM denominator (T3) — is **not built
yet**; it is being built in the three sibling lanes. Shipping containment with
`isListed && redemptionExposed` as the only gate would, in the interim, make
coverage **permissionlessly claimable by anyone who can deploy and list a
CuratorVault** — strictly worse than what is on master today.

So eligibility is the **conjunction**:

```
coverageEligible(v)  ⟺  canonicalCoverageVault[v]        // owner-curated
                      ∧  registry.isListed(v)             // factory-minted, listed
                      ∧  registry.redemptionExposed(v)    // reachable by a walk
```

This is a **pure function of vault state with zero per-position memory**, which is
the no-reset requirement of `docs/CARRY-SPINE-OFFSET-DESIGN.md:129-133`.

It is also **strictly tightening**: the eligible set was `{canonical DVs}` and
becomes `{canonical listed exposed CVs}`, and those two sets are disjoint.
Coverage can only shrink, never grow, relative to master.

## 5. Ruling C3 — the DV leg of `canonicalVenue` is retired

`ICanonicalVenueSource.canonicalVenue(address)` keeps its selector and its
meaning — *"this address is an owner-blessed coverage venue"* — but its
implementation in `DeploymentVaultFactory` becomes the C2 predicate. A
DeploymentVault, canonical or not, is no longer a coverage venue.

The old `canonicalTarget` / `vaultTargetKey` machinery
(`DeploymentVaultFactory.sol:83,88,160-179`) is **retained, demoted**: it remains
the owner's audit record of which `(implId, venueData)` DV targets have been
reviewed, and it is the input to the owner's decision to canonicalise a CV whose
curator supplies into them. It no longer gates coverage on-chain. This is
recorded honestly rather than deleted — deleting just-merged curation surface to
make a diff smaller is the wrong trade.

Note what is *not* lost. The HP-38b mark-inflation defence never lived in
`canonicalTarget`; it lives in the `min(claim, principal)` cap inside
`coverageOf`, which is ported unchanged. An inflated mark cannot mint coverage
above what was actually deposited, at either layer.

## 6. Ruling C4 — Cdp reads containment through the existing seam

Cdp does **not** get a `curatorRegistry` wire. It keeps reading
`deploymentVaultFactory.canonicalVenue(v)` through `ICanonicalVenueSource`
(`Cdp.sol:4093`), and the factory consults the registry.

Reason: `Cdp` runtime is **47,698 B** against an EIP-170 ceiling of 24,576 B and
is a tracked launch blocker. One seam, one set-once wire, one deploy assertion —
and the Cdp diff stays at the registration gate plus a view.

Fail-safe direction: if the factory's `curatorRegistry` is unset, `canonicalVenue`
returns `false` and coverage is globally zero. A mis-wire charges everybody full
rate. It is also **deploy-fatal** (§8).

## 7. Ruling C5 — the CuratorVault must be LE-recallable

`p.deployedTo[]` is dual-purpose: it is both the coverage set *and* the set the
LiquidationEngine recalls from. Registering a CuratorVault in it therefore
requires the CV to answer the `IDeployableVenue` surface —
`retrievableCdt(address)` and `repayUserDebt(address,uint256)` — or the first
liquidation bans it via `Cdp.markVenueLiquidationFailed`, which *releases the
coverage stamp* (`Cdp.sol:2901-2905`).

`registerDeploymentVenue` already proves this at registration time: STEP 4 probes
`IDeployableVenue(venue).retrievableCdt(msg.sender)` and rejects on zero-or-revert
(`Cdp.sol:2675-2679`).

So the port up one layer is the **whole** carry surface, not just the ledger:

| Ported from `DeploymentVaultBase` | To `CuratorVault` |
|---|---|
| `depositPrincipal` + `_reducePrincipal` (`:152,1078-1081`) | new, identical |
| `coverageOf` = `min(convertToAssets(balanceOf(u)), depositPrincipal[u])`, 0 under guard (`:506-511`) | new, identical |
| `retrievableCdt` (`:488-493`) | new, CV liquidity basis |
| `repayUserDebt` LE recall incl. the R3 **pre-fee** `valueSpent` principal reduction (`:546-633`) | new, reusing `_pullForWithdraw` + the existing `drawTracker` transmute path |
| R4 `pokeCoverageAccrual` declared **ahead of** `nonReentrant` (`:185-211`) | new, on `_withdraw`'s public entrypoints |

**R4 matters here for exactly the same reason it mattered on the DV.** `_accruePosition`
clamps with `cov = min(covNow, p.coveredAtLastAccrual)` (`Cdp.sol:4140`), so a
coverage drop mid-window retro-charges the *entire* window at the reduced figure.
Poking `Cdp.accrue` before the withdraw shrinks the position settles the window at
the real coverage. The modifier must run **outside** `nonReentrant`, because
`coverageOf` returns 0 while the guard is entered and an in-guard poke would stamp
`coveredAtLastAccrual = 0` — strictly worse than doing nothing.

### C5a — wiring by set-once owner setters, not `CoreParams`

`CuratorVault` is constructor-immutable with a `CoreParams` struct
(`CuratorVault.sol:327-340`). The LE and Cdp addresses arrive via two `onlyOwner`
**set-once** setters instead of new `CoreParams` fields. Two reasons: it does not
disturb the factory / `RuleVaultFactory` / deploy-script / test construction
sites, and three sibling lanes are editing this contract concurrently. Precedent
is `Cdp.setDeploymentVaultFactory` (`Cdp.sol:1054-1061`) — `onlyOwner`, set-once,
reverts on re-wire.

Unset is fail-safe in both directions: no LE ⇒ `repayUserDebt` reverts and the
vault is simply un-recallable (it also cannot be registered, because a CV with no
funds fails the STEP-4 probe); no Cdp ⇒ the poke is a no-op, exactly as on the DV
(`DeploymentVaultBase.sol:1063`).

## 8. Ruling C6 — O7: the containment assertion is deploy-fatal, and an invariant

Board item O7: *"no coverage-claimed principal exists outside the
`redemptionExposed` set."* Precedent for deploy-fatality is the disco-oracle
wiring fix on master (`315db6e3`), where a mis-wire class was made
`_assertConformance`-fatal rather than merely tested.

**Deploy-conformance (`script/DeployFullSystem.s.sol::_assertConformance`)** — every
one of these is a `require`, so a revert exits `forge script` non-zero and fails CI:

1. `s.dvFactory.curatorRegistry() == address(s.curatorRegistry)` — the containment
   seam is wired. Unwired ⇒ coverage silently globally zero; that must not ship
   unnoticed in either direction.
2. `s.cdp.deploymentVaultFactory() == address(s.dvFactory)` — already present
   (`:1221-1224`), retained.
3. For the canonical coverage vault the sim registers: `canonicalCoverageVault`,
   `isListed`, and `redemptionExposed` are all true, **and**
   `s.dvFactory.canonicalVenue(cv)` is true — the conjunction actually composes.
4. **Negative assertion:** the sim's canonical DeploymentVault is NOT
   coverage-eligible — `!s.dvFactory.canonicalVenue(address(dv))`. This is the
   assertion that would have caught C3 being implemented as an `OR`.
5. `cv.liquidationEngine() == address(s.liquidationEngine)` and
   `cv.cdpContract() == address(s.cdp)` — C5's recall path and C5's poke are wired.

**Invariant (`test/invariants/CoverageContainmentInvariants.t.sol`)** — handler-driven,
ghost-tracked:

- `invariant_noCoverageOutsideExposedSet` — for every `(owner, venue)` the handler
  has ever stamped, either the stamp is 0 or the venue satisfies the full C2
  conjunction. This is O7 stated literally.
- `invariant_coverageNeverExceedsPrincipal` — the `min(claim, principal)` cap
  holds at the CV layer too, so no mark can mint coverage.
- `invariant_deploymentVaultNeverCovers` — a direct-to-DV depositor's position
  coverage is always 0, which is ruling C1 stated as an executable property.

These need `_positionCoverage` observable, so Cdp gains a thin PORT-ONLY view
`positionCoverage(uint256 positionId)` (positions are keyed by id alone, so the
owner argument sketched earlier was redundant).

---

## 9. The flow, before and after

```diff
  BEFORE (master a7c8d72f)                AFTER (containment)

  borrower                                 borrower
     │ borrow CDT                             │ borrow CDT
     │                                        │
-    ├─► DeploymentVault.deposit()            ├─► CuratorVault.deposit()
-    │      depositPrincipal[borrower]        │      depositPrincipal[borrower]   ← ported
-    │                                        │      (shares already non-transferable)
-    │                                        │            │
-    │                                        │            └─► venueCap/supplyQueue
-    │                                        │                 └─► DeploymentVault
     │                                        │                      └─► real venue
     │                                        │
     └─► Cdp.registerDeploymentVenue(dv)      └─► Cdp.registerDeploymentVenue(cv)
              ✓ canonicalVenue(dv)                     ✓ canonicalCoverageVault(cv)
                                                       ✓ registry.isListed(cv)
                                                       ✓ registry.redemptionExposed(cv)

  reachable by a redemption walk?           reachable by a redemption walk?
     ✗  no listed vault holds it               ✓  the CV IS the listed member
```

The DeploymentVault does not disappear and is not demoted as a *venue* — it stops
being a *coverage* venue and becomes what the board's structural note says it is:
a venue position of a CuratorVault, held through the existing `venueCap`
supply-queue machinery. `RedemptionEngine` and `CuratorRegistry` membership are
untouched.

## 10. Explicitly out of scope

- **DV-curation-as-a-shared-vault** — deferred by T15, a later feature, not a CS-3
  dependency. Not built here.
- **φ, the APR-denominated curator rate, exclusion-on-failure, the tracked AUM
  ledger** — sibling lanes.
- Any change to `RedemptionEngine` or `CuratorRegistry` membership.
