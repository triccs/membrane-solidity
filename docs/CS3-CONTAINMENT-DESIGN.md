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

## 3. Current authority: allocator-measured principal

Borrowers cannot manually register or deregister deployment venues. The sole
entry path is `CuratorAllocator.allocate(positionId, vault, amount)`, which
measures actual principal and atomically calls `Cdp.bindCuratorAllocation`. Cdp
accepts the callback only from its set-once allocator and reads
`CuratorAllocator.principalOf(owner, vault)` as the sole interest amount
authority. Vault `coverageOf` marks and factory/registry declarations do not
control the amount.

This closes the self-declaration surface: a borrower cannot insert an arbitrary
recall pointer or choose a `deployedAmount`. Cdp also enforces position
ownership/operator authority, positive measured principal, an inactive
venue-address ban for allocation increases, the three-pointer cap, and one
position binding per `(owner, vault)`.

## 4. Factory provenance is identity, not permission

DeploymentVaultFactory registers audited implementation templates and records
`isFactoryVault` for instances it creates. CuratorAllocator uses this provenance,
plus immutable asset/CDT/allocator wiring checks, before accepting an allocation.
The listing says what code produced a vault; it is not a permissioned per-vault
approval.

The former `canonicalTarget`, `canonicalCoverageVault`, curator-registry wire,
and `canonicalVenue` coverage predicate are removed. Cdp has no factory-authored
coverage authority. Direct borrower calls into DeploymentVaults do not create
carry coverage because only allocator callbacks can create a Cdp binding.

## 5. Bounded recall pointer and single-position binding

`deployedTo[]` remains the LiquidationEngine's bounded recall list. On a first
positive allocation, Cdp inserts `(vault, principal)` and stamps
`venueCoverageClaimedBy[owner][vault] = positionId`. Further allocation to the
same bound position refreshes the informational amount from allocator principal.
The same owner/vault principal cannot cover a second position.

Allocator-authenticated burns call `syncCuratorPrincipal`. Partial burns update
telemetry. When measured principal reaches zero, Cdp releases the stamp and
removes the pointer; only then may that owner/vault pair bind to another position.

## 6. Failed recall is a 12-hour operational ban

A failed or zero-delta liquidation recall sets
`globalVenueBannedUntil[vault] = block.timestamp + 12 hours`. The key is the
venue address, so one failure pauses retries protocol-wide. The ban also blocks
new/increased allocations during the window.

The principal is still deployed. Therefore failure deliberately retains the
existing pointer, single-position binding, and allocator-measured 0%-interest
coverage. The ban expires automatically; it is not a coverage revocation or a
borrower deregistration mechanism.

## 7. CuratorVault remains LiquidationEngine-recallable

`CuratorVault.setCdpContract(address)` is set-once. The vault derives the
LiquidationEngine live from Cdp and exposes `retrievableCdt` / `repayUserDebt`.
`retrievableCdt` is a bounded liquidity probe, not an admission or coverage
authority. `repayUserDebt` caps service to the user's claim, and the engine
measures only its observed CDT balance delta before Cdp retires debt.

## 8. Deploy and invariant enforcement

Deploy conformance asserts registered factory templates, instance provenance,
and reciprocal Cdp/CuratorAllocator wiring. It does not assert a canonical
per-vault allowlist.

`CoverageContainmentInvariants` is allocator-driven and checks that positive
measured principal has exactly one binding and bounded pointer, burns conserve
and eventually release both, a 12-hour ban retains pointer/binding/coverage, and
rebind is possible only after measured principal reaches zero.

## 9. Current flow

```text
borrower → CuratorAllocator.allocate(positionId, CuratorVault, amount)
         → factory template provenance + immutable wiring checks
         → measured principalOf(user, vault)
         → Cdp.bindCuratorAllocation
         → bounded deployedTo recall pointer + unique position binding

LiquidationEngine → retrievableCdt / repayUserDebt
                  → observed CDT balance delta → Cdp.applyVenueRecall
                  └ failure → 12h venue-address ban; binding stays
```

## 10. F2 — one queue walk, at the top (SHIPPED 2026-09-07)

`repayUserDebt` used to walk the `withdrawQueue` **twice, late**: once via
`convertToAssets(balanceOf(user))` for the claim cap and once via `_venueTotal()`
for the burn basis, both after `_pullForWithdraw` and the Transmuter conversion
had already spent most of the frame — protected by a `REPAY_RESERVE_GAS` constant
ported verbatim from a **one-venue** `DeploymentVaultBase`. The LE allots the
whole call 1.2m and applies a **12-hour operational venue ban** on failure,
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

### 12.3 The accepted tradeoff under allocator authority

The gas measurement still explains why vault marks cannot serve as the interest
amount oracle: an unrealized venue loss may not be visible through a bounded
fan-out. The current implementation makes that limitation explicit.
`CuratorAllocator.principalOf` is a flow ledger and the sole amount authority; a
failed recall does not pretend that deployed principal disappeared.

A recall failure instead creates a 12-hour operational venue-address ban. It
pauses recall and new/increased allocation while retaining the pointer, binding,
and 0%-interest treatment. Realized exits debit allocator principal, and the final
burn removes the pointer and binding. This document makes no separate
factory/registry exclusion claim: the canonical allowlist and borrower
registration mechanisms described in earlier drafts were removed by owner
ruling.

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
side. It must remain a conservative, non-reverting liquidity probe for a genuine
depositor. Admission and interest coverage come from the allocator-authenticated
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
