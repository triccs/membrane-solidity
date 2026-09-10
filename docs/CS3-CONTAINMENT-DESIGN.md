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

> **Scope of this claim (added 2026-09-07, read §12.3 before relying on it).**
> This is a statement about REACHABILITY: capital behind a listed,
> `redemptionExposed` vault is *in principle* addressable by a redemption walk,
> and capital in a bare DeploymentVault is not. That predicate is real and
> enforced. It is **not** a claim that a FAILED walk has consequences —
> exclusion-on-redemption-failure (T6/T10) is not implemented, `isListed` is
> never cleared and `slash` does not touch `redemptionExposed`. So the venue is
> *testable* but is not currently *tested*. Do not read §1 as a solvency
> guarantee.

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

## 2.1 Implemented authority cleanup (supersedes §§3–9 where they conflict)

Borrowers no longer register or deregister deployment venues.
`CuratorAllocator.allocate(positionId, vault, amount)` measures principal and
atomically calls `Cdp.bindCuratorAllocation`; Cdp accepts binding/sync callbacks
only from its set-once allocator. `CuratorAllocator.principalOf(owner, vault)` is
the sole interest amount authority.

DeploymentVaultFactory retains template registration and `isFactoryVault`
provenance. That provenance identifies template origin and is not permissioned
per-vault coverage approval. The former `canonicalTarget`,
`canonicalCoverageVault`, factory registry wire, and `canonicalVenue` coverage
authority are removed.

`deployedTo[]` remains a bounded recall-pointer list with one position binding
per `(owner, vault)`. A failed recall creates a **12-hour operational timeout
keyed by venue address**. It retains the existing pointer, binding, and
allocator-measured 0%-interest coverage because the principal remains deployed.
Only a final allocator principal burn releases the pointer and binding.

## 3. Historical C1 rationale — superseded by §2.1 where authority changed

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

Enforcement is at the **coverage stamp**, matching the shape already used for
`venueCoverageClaimedBy` + `canonicalVenue`:

- **at registration** — `Cdp.registerDeploymentVenue` STEP 4b evaluates
  eligibility and STEP 5 grants the `venueCoverageClaimedBy` stamp *only* if it
  holds. Registration itself always succeeds.
- **at accrual** — `Cdp._positionCoverage` re-reads the predicate live and
  contributes 0 on any failure. Preserves the deliberate retroactivity of the
  allowlist: the owner unregistering a vault kills coverage in the next accrual
  without touching any position.

> **⚠️ THE CORRECTION BELOW WAS ITSELF REVERSED. Read the OWNER RULING after it.**
> Both entries are kept because the round trip is the useful record: the same
> fact — `deployedTo[]` has two roles — supports either gate, and which one is
> right depends on whether a borrower can hold a DV position at all.
>
> **CORRECTION, 2026-09-07.** This was first built as a **hard revert** at
> registration, and that was wrong — it contradicted this very ruling. An
> adversarial test pass found why: `registerDeploymentVenue` is the ONLY writer
> of `p.deployedTo[]` (`Cdp.sol:2714`), and that array is dual-purpose — it is
> also what `LiquidationEngine._step1_5_venueRecall` walks. So rejecting a venue
> did not merely deny it coverage, it made a borrower's capital in that venue
> permanently **unrecallable at liquidation**, silently deleting Stream 4
> (DV-1..DV-5) for the entire DeploymentVault family. Strictly worse than the
> free-rate it was meant to prevent.
>
> The lesson generalises and is the same one §7/C5 records from the other
> direction: **`deployedTo[]` carries two independent roles — the recall set and
> the coverage set — and every gate on it must say which one it is gating.**
>
> **OWNER RULING, 2026-09-07 — supersedes the correction above. The gate is HARD
> again.** *"We are containing DVs in CVs so we don't need the LE to be able to
> see them anymore."*
>
> The correction assumed a borrower could hold a DeploymentVault position that
> the LE must still be able to recall. Under containment they cannot: the
> borrower deposits into the CuratorVault, and the CV holds DVs as ordinary
> ERC-4626 venue positions via `venueCap`/`supplyQueue`. Borrower capital reaches
> the LE *through* the CV, which pulls from its DV venues as an LP. So both roles
> of `deployedTo[]` are CuratorVault-only, nothing is severed, and the gate can
> be hard. Independent reason to prefer the revert over a silent skip:
> `MAX_DEPLOYMENT_VENUES_PER_POSITION` is 3, so tolerating an ineligible pointer
> burns a scarce slot and makes the LE walk a dead entry at every liquidation.
>
> **Consequence, still owed (rule N7):** this makes `DeploymentVaultBase`'s
> `depositPrincipal`, `coverageOf`, `repayUserDebt` and the R4
> `pokeCoverageAccrual` unreachable in production —
> `venueCoverageClaimedBy[owner][dv]` can never be nonzero. That needs a dated
> protocol-owner ruling in `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` so
> parity audits do not flag it as drift. The code is NOT to be deleted.

## 4. Historical C2 predicate — superseded by §2.1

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

> **What each leg actually proves (added 2026-09-07).** `canonicalCoverageVault`
> proves owner review. `isListed` proves code identity (factory-minted).
> `redemptionExposed` proves the vault is *classified* as redemption-serving —
> it is set once at listing (`CuratorRegistry.sol:401`) from `asset() != cdt`
> and is **never re-evaluated against behaviour**. None of the three legs is a
> solvency or liveness test, and none of them is ever revoked by a redemption
> failure. The conjunction is a real, enforced gate on WHO may claim coverage;
> it is not a control on whether that vault still holds the capital. See §12.3.

It is also **strictly tightening**: the eligible set was `{canonical DVs}` and
becomes `{canonical listed exposed CVs}`, and those two sets are disjoint.
Coverage can only shrink, never grow, relative to master.

## 5. Historical C3 predicate shape — superseded by §2.1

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
`canonicalTarget`. At the DV layer it lives in the `min(claim, principal)` cap
inside `coverageOf`. At the CuratorVault layer, **as of the F3 ruling (§12), it
is stronger still: there is no `claim` term at all**, so coverage is
`depositPrincipal` and an inflated mark is not merely capped, it is never read.
An inflated mark cannot mint coverage above what was actually deposited, at
either layer — by a cap on one and by construction on the other.

## 6. Historical C4 seam — superseded by §2.1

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
| `coverageOf` = `min(convertToAssets(balanceOf(u)), depositPrincipal[u])`, 0 under guard (`:506-511`) | new, then **DIVERGED by the F3 ruling (§12): the CuratorVault's is `depositPrincipal[u]` alone — no `claim` term, no venue read.** The `_reentrancyGuardEntered()` zero-return is unchanged. |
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

## 8. Historical C6 assertions — superseded by §2.1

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
- `invariant_coverageNeverExceedsPrincipal` — coverage never exceeds the
  cost-basis ledger, so no mark can mint coverage. Post-F3 (§12) this holds by
  EQUALITY at the CV layer rather than by a `min()`: `coverageOf` IS
  `depositPrincipal`. The invariant is kept as written because it still binds
  the DV layer, where the `min(claim, principal)` cap is live.
- `invariant_deploymentVaultNeverCovers` — a direct-to-DV depositor's position
  coverage is always 0, which is ruling C1 stated as an executable property.

These need `_positionCoverage` observable, so Cdp gains a thin PORT-ONLY view
`positionCoverage(uint256 positionId)` (positions are keyed by id alone, so the
owner argument sketched earlier was redundant).

---

## 9. Historical flow — superseded by §2.1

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

## 10. F2 — one queue walk, at the top (SHIPPED 2026-09-07)

`repayUserDebt` used to walk the `withdrawQueue` **twice, late**: once via
`convertToAssets(balanceOf(user))` for the claim cap and once via `_venueTotal()`
for the burn basis, both after `_pullForWithdraw` and the Transmuter conversion
had already spent most of the frame — protected by a `REPAY_RESERVE_GAS` constant
ported verbatim from a **one-venue** `DeploymentVaultBase`. The LE allots the
whole call 500k and applies a **12-hour operational venue timeout** on failure while retaining the pointer, binding, and 0%-interest coverage,
so an OOG there is the most expensive failure in the contract.

It now takes **one** walk, at the top, before any mutation:

```
uint256 taPre  = totalAssets();     // ONE walk, full budget available
uint256 supply = totalSupply();
uint256 claim  = shares.mulDiv(taPre + 1, supply + 10 ** _decimalsOffset(), Floor);
uint256 target = min(amount, claim);
...gather / convert / burn...
uint256 burn   = valueSpent.mulDiv(supply, taPre, Ceil);
```

`claim` reproduces the pinned `ERC4626._convertToAssets(shares, Floor)`
(`lib/openzeppelin-contracts/contracts/token/ERC20/extensions/ERC4626.sol:238-240`)
term for term, so it is bit-identical to the call it replaces. `taPre` **is** the
pre-deduction basis, so the `idleLedger + cdtBufferLedger + _venueTotal() +
valueSpent` reconstruction is deleted rather than re-derived — it was also
strictly worse, because a `_pullForWithdraw` that loses value to venue exit
slippage makes the reconstruction read LOW, which inflates `burn`.

Consequences:

- `REPAY_RESERVE_GAS` is a **flat 120,000** again (`CuratorVault.sol:214`),
  itemised in its NatSpec, because the mandatory tail is constant-cost at every
  queue length. `_repayReserveGas()` and the `PER_VENUE` term are deleted.
- The only surviving walk is the **optional** AUM report, moved inside the
  `AUM_SYNC_GAS`-capped `extSyncAum` self-call shim and fired only after the
  mandatory tail has already completed. It can no longer squeeze anything
  load-bearing.

## 11. The cost-basis debit is PRO-RATA BY SHARES, rounded UP (SHIPPED 2026-09-07)

`DeploymentVaultBase` debits `depositPrincipal` by the **assets** an exit
received (`:424`, `:445`, `:626`). That is only sound where assets and shares are
interchangeable. A CuratorVault share price moves, so the ported shape is a live
defect one layer up **and it errs on the free side**: deposit 100, the vault
halves, redeem the entire balance for 50 assets ⇒ `depositPrincipal == 50` on an
**emptied** position, i.e. residual coverage backed by nothing.

`CuratorVault._debitPrincipalProRata` (`:1757`) replaces it on **both** exit
paths (`_withdraw` and the `repayUserDebt` recall):

```
debit = mulDiv(principal, sharesBurned, sharesBefore, Ceil)
```

- **No `min` against an assets term.** That variant — the shape a sibling lane
  shipped at `CuratorAllocator.sol:318` — selects the assets term under loss, so
  principal-per-share ratchets upward without bound across repeated loss-exits
  (measured 1.0 → 1.5 → 2.5).
- `sharesBurned == sharesBefore` debits exactly `principal`, so a full exit lands
  on 0 with no residue (made structural by an explicit branch, not left to `Ceil`
  arithmetic).
- `Ceil` makes principal err **low**: many small exits drain it slightly fast,
  which is the charge side. `Floor` would leave it high — the free side.

Detectors: `test/CS3Containment.t.sol` §10 — full-exit-at-a-loss zeroes the
basis, a fuzzed exit/re-enter cycle never ratchets basis-per-share, one user's
loss-exit cannot move another's basis, tiny-exit rounding is strictly on the
charge side, and the LE recall path takes the same rule.

## 12. F3 — MEASURED, THEN RULED: `coverageOf` is a flow ledger (2026-09-07)

### 12.1 The measurement that decided it

The proposed fix was to delete the `claim` term from `coverageOf`, making it a
pure `depositPrincipal` flow ledger. That trades away the only on-chain
detection of an **unrealized** venue loss, and it was originally justified on an
unmeasured assumption: that a `MAX_QUEUE_LENGTH` fan-out cannot fit inside
`Cdp.VENUE_VIEW_GAS_LIMIT` (150,000, `Cdp.sol:209`, applied at `:4167`).

The assumption was not tested, so it was tested
(`test/CS3CoverageGas.t.sol`, cold, external staticcall, pre-ruling code):

| queue len | `coverageOf` cold, REAL `DeploymentVault4626` | completes under a real 150k stipend? |
|---|---|---|
| 1 | 46,553 | yes |
| 3 | 111,221 | yes |
| 4 | 143,555 | **NO** |
| 5 | 175,889 | **NO** |
| 10 | 337,560 | **NO** |

| queue len | `coverageOf` cold, cheapest-possible `MockVenue` (a strict floor) | completes? |
|---|---|---|
| 1 | 25,918 | yes |
| 3 | 49,316 | yes |
| 5 | 72,714 | yes |
| 10 | 131,210 | **NO** |

**The second column is the finding, not the first.** "Gas used when gas is
plentiful" was the wrong question. The walk is gas-FLOORED
(`VENUE_PROBE_GAS_FLOOR`), so under a stipend it never out-of-gassed — it
`break`s and fell back to `lastVenueTotal`. Past **three real venues** it
therefore stopped pricing venues at all on every accrual, while still presenting
as an authoritative mark. Demonstrated directly rather than argued: a real
500e18 venue loss taken **after** the cache was stamped read back through a 150k
stipend as the **full principal** — the degrade hid precisely the loss the mark
existed to detect.

### 12.2 The ruling

> **OWNER RULING, 2026-09-07: "F3 flow ledger seems like the answer."**

The choice was never *strong mark vs weak flow ledger*. It was **an honest
ledger versus a mark that silently degrades into a cache while still looking
authoritative.** Queue length is not being capped at 3 — a **venue skip-list** is
going in instead — so the mark could not have been rescued by bounding the
fan-out.

```
coverageOf(user)  =  depositPrincipal[user]      // one SLOAD, O(1), no external call
```

Measured after: **3,138 gas cold, identical at queue length 1, 5 and 10.**
`Cdp.positionCoverage` over three registered CVs of ten venues each fell from
319,600 to **69,205** cold.

### 12.3 The accepted tradeoff — historical predicate analysis

> **Current authority:** §2.1 supersedes the canonical predicate and manual
> registration discussion below. The live failure response is a 12-hour
> venue-address operational timeout that retains pointer, binding, and
> allocator-measured 0%-interest coverage.

Coverage is measured from `depositPrincipal` alone. There is no mark, so **an
unrealized loss is invisible**: a venue can halve with nobody exiting and
coverage still reads full principal, so the borrower keeps zero-rated debt
against capital that no longer exists. **This error lands on the FREE side** —
the side the rest of the carry spine refuses on principle (`Cdp.sol:4082-4084`).

The intended compensating control is **exclusion-on-redemption-failure (board
T6/T10)**: a vault that cannot serve loses `redemptionExposed` and therefore
coverage eligibility, because that leg is one of the three in the C2
conjunction.

> ### ⚠️ THAT CONTROL IS NOT IMPLEMENTED AS OF 2026-09-07.
>
> Verified by grep on this branch, not assumed:
>
> | Claim | Reality |
> |---|---|
> | a failing vault loses `redemptionExposed` | `redemptionExposed` has exactly **one** write site — `CuratorRegistry.sol:401`, at listing. Every other occurrence in `contracts/` is a read. |
> | a failing vault is delisted | `isListed` is set true at `CuratorRegistry.sol:395` and is **never set false anywhere in `contracts/`**. |
> | `slash` performs the exclusion | `CuratorRegistry.slash` (`:664-697`) touches **neither** flag. It debits the bond and resets the reputation ramp; that is all. |
> | there is some other exclusion entrypoint | There is no `delist` / `unlist` / `setRedemptionExposed` function anywhere in `contracts/`. |
>
> **A vault can fail every redemption forever, keep both flags, keep serving as
> a canonical coverage venue, and keep zero-rating its borrowers' debt.** With
> the `claim` term gone there is now no mechanism anywhere that detects a vault
> whose capital evaporated. Until T6/T10 ships, this free-side error is
> **UNDETECTED**.

**What does exist, neither of which closes the gap:**

| Mechanism | Why it is not the control |
|---|---|
| `DeploymentVaultFactory.unregisterCanonicalCoverageVault` (`:248`) | Kills the `canonicalCoverageVault` leg, so coverage dies at the next accrual. But it is `onlyOwner`, it requires the owner to notice off-chain and act, and it **freezes permanently at renounce**. Manual, not feedback. |
| `Cdp.markVenueLiquidationFailed` (`Cdp.sol:2937`) | Automatically drops the pointer and releases the coverage stamp — but it fires on a **liquidation recall** failure, not a redemption failure, and only for a position actually being liquidated. Adjacent, not equivalent. |

**Correction of the record.** An earlier draft of this section, and a comment in
`CuratorVault.coverageOf`, asserted the redemption test as a live control. That
was wrong: the codebase documented a safety property it did not implement. Both
have been rewritten to state the gap. The sentence must not be reintroduced
without a write site to back it.

**Independently corroborated — three lanes reached this by different routes,
which is why it should be treated as settled rather than re-litigated:**

| Record | What it says |
|---|---|
| `docs/STRESS-ACTOR-MATRIX.md:45-56` | Grep-verified the same three facts and concludes the free-side error has *"no detector at all"*, with manual `unregisterCanonicalCoverageVault` as the only revocation path. |
| `docs/STRESS-ACTOR-MATRIX.md:540-548` (RQ1) | Names `CuratorVault.sol:1453` and this document as the two places asserting the phantom control, and raises "implement the revocation control, or retract the F3 ruling's premise" as a ruling question. Its option (a) — have `slash` clear `redemptionExposed` — is noted there as also fixing AMP-1/AMP-3/AMP-4 and a pro-cyclical loop in one change. |
| `docs/REDEMPTION-WAVE-FAILURE-ANALYSIS.md:32-38` | Same fact from the redemption-wave direction. |

**This lane does not rule on the fix.** The flow ledger ships either way — the
measurement in §12.1 showed the mark was reading a stale cache past three real
venues, so it was never the protection it appeared to be and retaining it would
not have closed the gap. But note the consequence honestly: **F3 removed a
control that was already broken, and the control that was supposed to cover for
it does not exist.** The net exposure is unchanged by this lane and non-zero.
RQ1 is the owner's call.

**Two different claims, which this document previously blurred (see §1, §4):**

- The containment **PREDICATE** — `canonicalCoverageVault ∧ isListed ∧
  redemptionExposed` — is **real and enforced**, at registration
  (`Cdp.registerDeploymentVenue` STEP 4b, a hard revert) and live at every
  accrual (`Cdp._positionCoverage`). Capital in a bare DeploymentVault genuinely
  cannot claim coverage. Nothing in this section weakens that.
- The **FAILURE FEEDBACK** that was supposed to make the predicate
  self-correcting — a vault that stops being able to pay losing its exposure
  flag — **does not exist**. §1's "zero-rating something the protocol cannot
  test" is an argument about reachability by a redemption *walk*, which is a
  property of the predicate; it is **not** a claim that a failed walk has
  consequences. It currently has none.

**What survives regardless:** the loss is charged in full the moment it is
**realized**, because every exit debits the basis pro rata by shares (§11). And
HP-38b holds *more* strongly than before — a marked-**up** venue cannot mint
coverage, because no mark is read at all.

### 12.4 What was deleted, and what stayed

| Deleted | Why |
|---|---|
| the `claim` term in `coverageOf` | the ruling |
| `_boundedClaim(shares, degradeToCache)` | existed only to serve it |
| `lastVenueTotal` (storage slot + its SSTORE on every money path) | existed only as the claim walk's degrade target |
| `_reportAum(uint256)` | its only remaining job was the cache write; folded back into `_syncAum` at this containment stage. The 2026-09-08 tracked-AUM integration subsequently removed vault self-reporting entirely. |
| the claim half of `retrievableCdt` | the second bounded walk; the per-user bound is now `depositPrincipal[user]` (see below) |

| Kept | Why |
|---|---|
| `_liquidCdtBounded()` | `retrievableCdt` still owes the LE a liquidity figure — that walk is irreducible |
| `VENUE_PROBE_GAS_FLOOR`, `TRANSMUTER_TAIL_GAS_FLOOR` | still used by `_liquidCdtBounded`, so the "if nothing else uses them" condition does not fire |
| the `_reentrancyGuardEntered()` zero-return on both views | unchanged; read-only reentrancy still answers on the charge side |

**`retrievableCdt`'s per-user bound.** It became
`min(depositPrincipal[user], _liquidCdtBounded())`. This view is a *probe*, never
an authority: `repayUserDebt` STEP 0 recomputes the true pooled claim from a
fresh `totalAssets()` and caps the ask itself, and the LE balance-deltas its own
side. It remains a conservative, non-reverting liquidity probe for a genuine
depositor. Admission and interest coverage come from allocator-authenticated
binding and `principalOf`, not from this return value. Direction of error: after
gains it under-states (the safe side this view already documents); after losses
it over-states, which costs nothing because STEP 0 re-caps before a token moves.
Side benefit: dropping the second walk also brought `retrievableCdt` on 3 real
venues from 169,489 back under the 150k envelope to 141,622.

### 12.5 Regression detectors

- `test/CS3Containment.t.sol` §10 — `coverageOf` makes **no external call**,
  proved with a venue mock that reverts on every function (`balanceOf` included,
  which is what `_venueAssets` probes first) while holding a real position; plus
  a gas assertion (`< 5,000`) that no probe can be hiding inside it.
- `test/CS3Containment.t.sol` §10 — the accepted tradeoff itself is executable:
  an unrealized halving leaves coverage at full principal (asserted, so nobody
  later "discovers" it as a bug), while a realized exit retires the full share
  fraction.
- `test/CS3CoverageGas.t.sol` — `coverageOf` cost is **constant in queue
  length** at 1/5/10 real DeploymentVaults.
- `test/regression/ContainmentChainRecall.t.sol::test_F3_gasConstrainedCoverageRead_isGasIndependent`
  — under the real 150k envelope, at a six-venue fan-out that provably truncates
  `retrievableCdt`, the coverage read loses nothing.
- `test/CS3Containment.t.sol` §11 — the pro-rata/`Ceil` detectors are now
  **load-bearing**: with no `claim` cap, `depositPrincipal` IS the coverage, so a
  ratchet in the debit arithmetic is a direct free-coverage bug rather than
  something a `min()` absorbs.

## 13. Explicitly out of scope

- **DV-curation-as-a-shared-vault** — deferred by T15, a later feature, not a CS-3
  dependency. Not built here.
- **φ, the APR-denominated curator rate, exclusion-on-failure, the tracked AUM
  ledger** — sibling lanes.
- Any change to `RedemptionEngine` or `CuratorRegistry` membership.
