# Frozen-Collateral Isolation & Blacklist Auction (Phase B — any-denom)

> Canonical spec for the issuer-freeze pipeline. PORT-ONLY subsystem — no Rust
> or Quint counterpart (see `specs/SOLIDITY_PORT_GUIDE.md` PORT-ONLY register,
> and `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` §"Custody / issuer-freeze
> / blacklist auction" for the by-design framing parity audits must respect).
> Phase A (one `PositionCustody` clone per position, all custodied denoms)
> landed in commit `92a31ef`; Phase B adds mid-cascade freeze DISCOVERY and
> generalizes the auction from USDC to any collateral denom. Cross-organ
> mechanics (the `Cdp.liquidate` STEP 2.5/4.4/6/7 threading) are also specified
> in `specs/verbose/01-credit-core.md` §2.A.5/§2.A.12/§3.E — that document is
> canonical for the `Cdp`/`LiquidationEngine` side; this one is canonical for
> subsystem design intent, the auction lifecycle, and the security model.

## Provenance (dated)

- **2026-08-25 — custody design ruling.** Reactive-discovery custody
  (per-position clone on first custodied deposit) chosen over a Circle-probe
  design; sub-`CUSTODY_VALUE_FLOOR` ($5) positions stay pooled rather than
  cloned ("graft phase-b $5 floor + clone free-list"); every blacklisted
  asset, not just USDC, gets an auction; a keeper manual-probe lever was
  called for. The last of those four items is `probeFrozen`, below.
- **2026-08-27 — four rulings, implemented same day.** (1) STEP 7 auto-handoff
  — `Cdp.liquidate` opens the blacklist auction itself instead of depending on
  an unincentivized second call. (2) Zero-face-value auction escape —
  `Auction.startBlacklistAuction` accepts a worthless lot so
  `routeFrozenToBadDebt` (relaxed to no longer require a custody clone)
  remains reachable for a destroyed or pooled sub-floor balance. (3)
  `Cdp.probeFrozen` — the permissionless early-detection lever called for on
  2026-08-25. (4) `LiquidationEngine` fee-base cap — the insolvency caller-fee
  ramp is billed against seizable collateral, not full debt. Each is detailed
  in its own section below and in `specs/verbose/01-credit-core.md`.
- **2026-08-27 — custody value floor + clone recycling, grafted from
  `feat/custody-phase-b`** (owner-approved same day). Implements the
  "sub-`CUSTODY_VALUE_FLOOR` ($5) positions stay pooled" + "clone free-list"
  half of the 2026-08-25 ruling above, which the first batch above had
  deferred. Automatic promote/demote (`Cdp._reconcileCustody`), a
  recycle-not-destroy free-list on `Collateral`, a `PositionCustody`
  migration trio (`syncIn`/`sweepTo`/`isEmpty`), and a `closePosition`
  custody-routing fix the automatic floor made default-reachable. See
  "Custody value floor + clone recycling" below.

## Problem

An issuer (Circle, Tether, or any freezable ERC20) can freeze an address
holding collateral. Before this subsystem, a frozen transfer inside the
liquidation cascade reverted the whole liquidation, permanently bricking the
position (and its debt) — while the freeze-list probe only recognized
Circle's ABI, so only USDC could ever be detected.

## Detection — two sources, one verdict

`Cdp._isFrozenFor(positionId, denom)` is the single predicate every consumer
uses. It is the union of:

1. **Live probe** — `AssetFreezeList.isFrozen(token, holder)`
   (`contracts/lib/AssetFreezeList.sol`): raw-staticcall selector probes for
   Circle `isBlacklisted(address)` (0xfe575a87) and Tether
   `isBlackListed(address)` (0xe47d6060), against the position's custody
   clone (custodied denom) or the CDP itself (pooled denom). Unknown ABI ⇒
   "not frozen"; the probe never reverts.
2. **Recorded verdict** — `Cdp.observedFrozen[positionId][denom]`, written
   ONLY through the single internal setter `_markObservedFrozen`. Two paths
   reach it, covering issuers whose freeze ABI the live probe cannot read:
   - **Engine observation** — a real seizure transfer failed inside an
     engine-gated liquidation (the original Phase B path).
   - **Keeper probe** (owner ruling 2026-08-27) — the PERMISSIONLESS
     `Cdp.probeFrozen(positionId, denom)` runs the same self-transfer test
     OUTSIDE a liquidation and writes the same flag through the same setter.
     See "Permissionless early-detection lever" below.

```text
liquidate(pid)                                  # permissionless
└─ LiquidationEngine cascade
   ├─ step9 fees      ─┐
   ├─ step4 LiqQueue   ├─ Cdp.pullFee / Cdp.sellCollateralViaWall  (onlyEngine)
   └─ step5 sell wall ─┘        │
                                └─ SeizureTransfer.attempt / PositionCustody.seize
                                     ├─ transfer OK        → proceed
                                     ├─ genuine freeze     → frozenSkip=true
                                     │    → Cdp.observedFrozen[pid][denom] = true
                                     │    → engine masks asset (frozenSkip[i]),
                                     │      no ledger debit → reported INTACT in
                                     │      remainingAmounts → position keeps entry
                                     └─ any other failure  → revert (bubbled)
```

## The frozen verdict is unforgeable (SeizureTransfer guard stack)

`observedFrozen` gates a PERMISSIONLESS Dutch auction that decays to a 99%
discount, so a false "frozen" classification is a theft primitive. Guards in
`contracts/lib/SeizureTransfer.sol`:

- **Gas floor before the call** (`SEIZE_GAS_FLOOR = 400_000`): EIP-150 lets a
  caller underfund the outer call so the inner transfer OOGs (Code4rena
  Ambire #9). With ≥400k before the call the token receives ≥ ~393k — an
  order of magnitude above any real transfer — so an inner OOG cannot be
  attacker-induced. **After a failed call** the EIP-150 retained floor
  (floor/64) is re-checked; a breach reverts (`InsufficientSeizureGas`),
  never classifies.
- **Bounded returndata** (cap 132 bytes) against return-bombing tokens.
- **Recipient-failure discrimination**: an attacker-supplied recipient (e.g.
  a blacklisted liquidation caller collecting the caller fee) also reverts
  the transfer, but the SENDER isn't frozen. On failure: first ask the
  issuer's own freeze list; if the ABI is unknown, retry the SAME transfer
  to `address(this)` (self-transfer). Only "fails even to ourselves" is
  frozen; recipient-specific failures bubble as `SeizureTransferFailed`.
- ERC20 false-return (no-revert failure) counts as a failed transfer and
  goes through the same classification.

Write-site invariant: `observedFrozen` is written ONLY through the single
internal setter `_markObservedFrozen`. As of the 2026-08-27 keeper-probe
ruling there are THREE call sites, each carrying its own unforgeability
guard stack: `Cdp.pullFee` / `Cdp.sellCollateralViaWall` (both `onlyEngine`,
guarded by `SeizureTransfer.attempt`'s gas-floor + recipient-discrimination
stack above), and the PERMISSIONLESS `Cdp.probeFrozen` (guarded by
`SeizureTransfer.probeSelf`'s no-recipient-argument + gas-floor +
non-zero-balance stack — see "Permissionless early-detection lever" below).
Clearing happens on a real outbound transfer of that denom SUCCEEDING for
that position (withdraw path) OR on a `probeFrozen` call whose verdict comes
back not-frozen (symmetric self-heal) — either way clearing only narrows
auctionability, and a genuinely frozen denom can never reach either clear
because its transfer/self-transfer fails first. Do not add a write path that
bypasses `_markObservedFrozen` or lacks an equivalent unforgeability guard.

## Permissionless early-detection lever — `probeFrozen`

`Cdp.probeFrozen(uint256 positionId, bytes32 denom) → bool frozen`
(`Cdp.sol:3513-3548`, owner ruling 2026-08-27 — the fourth item called for in
the 2026-08-25 custody-design ruling) permissionlessly runs a blacklist check
against `positionId`'s holding of `denom` and RECORDS the verdict, so a
position whose funds the issuer has frozen can be liquidated EARLY instead of
waiting on a liquidation that can never start.

**The chicken-and-egg it breaks.** What was actually broken was DETECTION,
not valuation: `_isFrozenFor` already zeroes a frozen entry's price
(`_liquidationPrices`), which makes the position instantly insolvent, so for
a Circle/Tether-ABI asset the LIVE probe already enabled early liquidation
with no prior seizure. The hole was UNKNOWN-ABI tokens: `observedFrozen`
could previously ONLY be planted by a seizure inside `LiquidationEngine`,
reachable only through `liquidate`, which first demands insolvency at FULL
oracle price. The position could never be liquidated early, so the freeze
could never be recorded, so it could never be liquidated early. `probeFrozen`
breaks the cycle at the detection end.

**Deliberately NOT a liquidation-gate bypass.** The `insolvent` precondition
in `liquidate` is untouched. All `probeFrozen` does is write the flag; the
existing zeroed-price path then makes the position insolvent on its own.
Widening the liquidation gate directly would have been the larger and far
more dangerous change.

**Theft model — guard stack inherited from `SeizureTransfer.probeSelf`, plus
the gates only `Cdp.probeFrozen` itself can add:**

| Guard | Source | Purpose |
|---|---|---|
| No recipient argument at all | `probeSelf` (destination fixed at `address(this)`) | Deletes the recipient-discrimination attack class by construction, not by check — there is nowhere to put an attacker-supplied recipient. |
| Gas floor before AND after (`SEIZE_GAS_FLOOR = 400k`, EIP-150 63/64 retained-floor recheck) | `probeSelf` → `_guardedCall` | A caller cannot underfund the outer call to force an inner OOG and have it read as a freeze. |
| Non-zero balance required; probe moves EXACTLY 1 wei to itself | `probeSelf` | A zero-balance or zero-value probe would false-positive "frozen" on every honest / `require(amount>0)` token; the probe reverts (`ProbeRequiresBalance`) rather than guessing, so it fails toward the SAFE (not-frozen) side on every ambiguity. A 1-wei self-transfer moves no net value, so looping the call cannot grief. |
| Position must exist and must actually hold `denom` | `Cdp.probeFrozen` | The lever cannot be aimed at an arbitrary `(position, denom)` pair. |
| Holder derived from state, never caller-supplied | `Cdp.probeFrozen` | The probe runs against the position's own custody clone (custodied) or this contract (pooled) — never an address the caller passes in. |
| Single writer | `_markObservedFrozen` | Same setter the engine uses, so the flag means the same thing however it was earned. |
| Symmetric clear | `Cdp.probeFrozen` | A verdict that comes back `false` clears a stale `observedFrozen` with no gate needed (narrows auctionability only) — cheaper recovery than the withdraw-path self-heal, after which the owner can `Auction.cancelBlacklistAuction`. |

**Residual, accepted:** a token that explicitly forbids `to == msg.sender`
reads as frozen. That is not new surface — `SeizureTransfer.attempt`'s
suspenders leg at the self-transfer retry already classifies such a token
identically — so the prober inherits the subsystem's pre-existing
self-transfer discrimination assumption rather than adding a new one. The
state stays recoverable (a later successful probe, or a successful withdraw)
rather than terminal.

Full adversarial writeup: `specs/CAPITAL_LOSS_SURFACE.md` row CU-4. By-design
framing: `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` "Custody /
issuer-freeze / blacklist auction". Cross-organ threading (STEP 2.5/4.4/6/7 in
`Cdp.liquidate`): `specs/verbose/01-credit-core.md` §2.A.12, §3.E.

## Liquidation semantics with a frozen entry

- Known-frozen (probe or observed) entries are priced 0 in
  `_liquidationPrices`, so the solvency gate ignores them and the engine
  never asks to seize them (`positionCollateral` prices them 0).
- A freeze discovered mid-cascade masks the asset (`frozenSkip`) for the
  remaining steps; its ledger entry is never debited, so the engine reports
  it at full amount in `remainingAmounts` and `_applyPartialLiquidation`
  preserves the entry. A frozen position is NEVER fully closed
  (`Cdp.liquidate` STEP 4.5 guard) — the entry must survive for the auction.
- **Mid-cascade re-read (STEP 4.4, fixed 2026-08-27).** `Cdp.liquidate`
  snapshots the freeze verdict BEFORE the engine runs (STEP 2.5) so it can
  select frozen-aware prices — but that snapshot cannot see a freeze the
  engine only discovers AT the seizure transfer itself (the unknown-ABI
  case). `liquidate` re-reads the verdict immediately after the engine
  returns and ONLY promotes `false → true`. Without the re-read, a
  mid-cascade discovery fell through as a stale `false` and
  `_closePositionFully` wiped the position's collateral accounting —
  orphaning a clone that still physically held the frozen funds and leaving
  `quoteFrozenAuction` with an empty collateral list (the lot became
  unauctionable forever) — or, on a heavily-frozen position, the post-op
  solvency assert reverted the whole transaction and rolled back the
  `observedFrozen` write that had just been earned. See
  `specs/verbose/01-credit-core.md` §3.E for the full step-by-step.
- Pipeline: regular liquidation FIRST (seizes everything seizable), THEN the
  blacklist auction on the frozen remainder — as of the STEP 7 auto-handoff
  (owner ruling 2026-08-27) `Cdp.liquidate` opens that auction itself, in the
  SAME transaction, via a try/catch call to
  `IBlacklistAuctionStarter.startBlacklistAuction`; the permissionless
  `Auction.startBlacklistAuction` entrypoint remains available as a manual
  retry if the auto-handoff failed (unwired organ, already-live auction) —
  THEN `routeFrozenToBadDebt` for what the auction cannot sell.

## Blacklist auction (Auction.sol) — any-denom lot

- Gate: `Cdp.isPositionCollateralFrozen(pid)` (any collateral entry frozen —
  probe OR observed). Start is permissionless (called automatically by STEP 7
  of `Cdp.liquidate`, owner ruling 2026-08-27, and remains callable directly
  as a retry); see unforgeability above.
- **The lot is the whole clone**: settlement detaches the clone with
  everything in it, so `quoteFrozenAuction` prices EVERY custodied entry the
  position still holds at ORACLE value (`price × amount / 1e18`, same
  numeraire as debt) — this also fixed the old raw-unit quote that mispriced
  non-18-decimal/non-$1 denoms. Each entry is capped at the clone's LIVE
  balance.
- **Zero-face-value escape (owner ruling 2026-08-27).** `startBlacklistAuction`
  no longer rejects a `faceValue == 0` or clone-less quote — it OPENS. Two
  real states quote 0: a balance the issuer DESTROYED outright (Tether
  `destroyBlackFunds` — clone exists, holds nothing) and a POOLED sub-floor
  position (below `CUSTODY_VALUE_FLOOR`, no clone at all). Both are
  unsellable by construction, so the window that opens exists PURELY to
  expire into the bad-debt cascade below; `settleBlacklistAuction` refuses a
  zero-face lot outright (`NothingToAuction`), which is what keeps this from
  becoming a free-clone giveaway. Before this ruling the start-time rejection
  severed the only write-off path for these two states, since
  `routeFrozenToBadDebt` is `onlyAuction` and its sole caller
  (`concludeUnsoldBlacklistAuction`) requires an existing auction.
- The face value is a snapshot at start; the deliverable is whatever the
  clone holds at settlement. Buyers must check live clone balances (the
  auction never reverts on a drained clone).
- Sold: `extractFrozenCollateral` — proceeds repay debt (excess → owner),
  every custodied entry removed, clone detached to winner.
- Unsold/expired: `routeFrozenToBadDebt` — requires EVERY remaining entry to
  be FROZEN, custodied OR pooled (owner ruling 2026-08-27 relaxed the prior
  "custodied AND frozen" predicate — the Phase-A single-USDC-entry PHASE-C
  blocker — since a pooled-only frozen position has no custodied entry to
  satisfy it and was permanently stranded). A custody clone is no longer
  required at all: `_routeFrozenToBadDebtInternal` no-ops the detach when
  `clone == address(0)`. The invariant that still matters is unchanged: a
  position holding even one SEIZABLE (un-frozen) entry reverts
  `FrozenRoutingRequiresAllFrozen` — wiping that here would hand the owner's
  good collateral to the cascade. Bad debt keyed to the frozen denom; with
  several, split equally (keeps the last-resort path free of oracle-revert
  risk). Clone (if any) → protocol treasury.
- Un-freeze recovery: probe clears live; an observation clears on the next
  successful withdraw of the denom (`CollateralFreezeCleared`), after which
  `cancelBlacklistAuction` passes.

## Known limitations (accepted)

- A POOLED denom frozen at the CDP address is a protocol-wide crisis; it is
  detected (probe on `address(this)` + observation) and skipped by cascades.
  The auction still cannot SELL pooled balances (`quoteFrozenAuction` counts
  custodied entries only) — that part is unchanged. What changed 2026-08-27:
  the write-off path is now actually reachable. Before the zero-face-value /
  clone relaxation, `routeFrozenToBadDebt`'s "custodied AND frozen" predicate
  reverted `FrozenRoutingRequiresAllFrozen` for a pooled-only position (no
  custodied entry could ever satisfy it), so such a position was permanently
  stranded despite this document's earlier (aspirational, pre-fix) claim that
  it "ends via the bad-debt waterfall". It now genuinely does: any
  later-unfrozen pooled balance stays as unattributed surplus in the pool.
- Fee-provenance arrays (`callerFee*`/`protocolFee*`) exclude an asset whose
  freeze was discovered on its caller-fee leg; if discovered on the protocol
  leg, the already-moved caller leg is recorded and debited.
- A token that explicitly forbids `to == msg.sender` reads as frozen under
  `probeFrozen` / `SeizureTransfer.probeSelf`. Not new surface —
  `SeizureTransfer.attempt`'s self-transfer retry leg already classifies such
  a token identically during a real seizure — so the probe inherits the
  subsystem's pre-existing self-transfer discrimination assumption rather
  than adding one. Recoverable (a later successful probe, or a successful
  withdraw), never terminal.

**FIXED, no longer a limitation (2026-08-27):** a frozen entry discovered only
at the seizure transfer itself (mid-cascade, unknown-ABI case) used to be
full-closeable under a STEP-2.5-stale `frozen == false` — wiping the
position's collateral accounting and orphaning a still-funded clone. STEP
4.4's mid-cascade re-read in `Cdp.liquidate` closes this; see "Liquidation
semantics with a frozen entry" above and
`specs/verbose/01-credit-core.md` §3.E.

## Custody value floor + clone recycling (2026-08-27, grafted from `feat/custody-phase-b`)

Phase A cloned a `PositionCustody` for every position holding a custodied
denom, unconditionally. This batch adds a value floor below which a position
stays in the shared pool, plus a free-list so a clone a position outgrows
gets reused rather than abandoned.

### The floor

`MembraneDeploymentDefaults.CUSTODY_VALUE_FLOOR = 5e18`
(`contracts/lib/DeploymentDefaults.sol:81`) — 1e18-scaled USD, the same
credit-value units as `DEBT_MINIMUM = 100e18`
(`contracts/lib/DeploymentDefaults.sol:51`). A position is promoted into its
own clone only once `CdpInternal.collateralValue(...)` reaches the floor;
below it, custodied collateral sits in the shared CDP pool like any other
denom. The floor is deliberately far below `DEBT_MINIMUM`
(`DeploymentDefaults.sol:77-80`) so any position carrying real debt is
always isolated — only never-borrowed dust is ever left pooled. **Why a
floor at all**: without one, every dust deposit of a custodied denom mints a
permanent EIP-1167 clone, and EIP-6780 (Cancun) makes `SELFDESTRUCT` unable
to erase the code or storage of a contract created in an earlier
transaction — clone count would ratchet up forever with no reclaim path.

### `Cdp._reconcileCustody(positionId, p)` (`contracts/Cdp.sol:3611-3664`)

Runs at three action-time call sites — never on price drift alone:

| Site | Where | Direction |
|---|---|---|
| `deposit` STEP 2.5 | `Cdp.sol:1423-1428` | promote across the floor |
| `withdraw` STEP 3.5 | `Cdp.sol:1546-1551` | demote below the floor |
| `closePosition` STEP 6.5 | `Cdp.sol:2844-2851` | demote (a close only ever shrinks value) |

- **Threshold, no hysteresis** (`Cdp.sol:3626`): `wantIsolated = cv >=
  CUSTODY_VALUE_FLOOR`, the SAME `>=` comparison evaluated for both promote
  and demote. Flapping is bounded in practice by the action-time rule: each
  flip costs the actor a full deposit/withdraw/close.
- **PROMOTE** (`wantIsolated && !isolated`, `Cdp.sol:3629-3654`): acquires a
  clone via `_mintOrRecycleClone` (recycled off `Collateral`'s free-list when
  wired, else freshly minted), sets `custodyOf[positionId]`, then for every
  custodied denom the position already holds (`isCustodiedDenom[d]`) does a
  raw `Tokenfactory.send(tok, cloneAddr, amt)` followed by `c.syncIn(tok)`
  (`Cdp.sol:3652-3653`) — `syncIn`, not `pullIn`, because the funds move out
  of THIS contract's own pool, where no ERC20 allowance exists; `syncIn`
  credits exactly the balance delta that landed (fee-on-transfer safe, same
  shortfall shape as the pre-existing pooled path). Migrating the
  PRE-EXISTING pooled balance — not just future deposits — is the point:
  those are exactly the funds that accumulated below the floor and now need
  isolating.
- **DEMOTE** (`!wantIsolated && isolated`, `Cdp.sol:3655-3663`):
  `IPositionCustody(clone).sweepTo(address(this))`, `delete
  custodyOf[positionId]`, `_releaseClone(positionId, clone)` (returns the
  clone to `Collateral`'s free-list).
- **Demote is SKIPPED when the clone is frozen for any custodied denom**
  (`Cdp.sol:3659`, `_isCloneFrozenAnyCustodied`): a blacklisted clone cannot
  be swept (every `safeTransfer` out of it reverts), so attempting the demote
  would revert the user's whole withdraw/close and wedge the position. Such a
  clone is left in place for the blacklist-auction path — the mechanism
  designed to resolve it — instead.
- **Oracle-unset bailout, a deliberate divergence from `feat/custody-phase-b`**
  (`Cdp.sol:3617-3623`):
  ```solidity
  if (holdsCustodied) {
      if (address(oracle) == address(0)) return;
      ...
  }
  ```
  `_resolvePricesView` is revert-safe and returns all-zero prices when the
  oracle is unset, which would otherwise read as "worth $0" and DEMOTE every
  isolated position on its next action. `feat/custody-phase-b` would demote
  in this case; this port bails out entirely and leaves custody as-is —
  the fail-safe direction, since the worst case becomes "custody doesn't
  move" rather than "de-isolated on phantom price data."

### Clone recycling free-list (`contracts/Collateral.sol`)

Why recycle instead of destroy: EIP-6780 (Cancun) makes `SELFDESTRUCT`
unable to erase the code or storage of a contract created in an earlier
transaction, so a closed position's clone can never be reclaimed by
destruction. `Collateral` owns a free-list instead:

| Function | Signature / guard | Behavior |
|---|---|---|
| `wireCustody` | `Collateral.sol:487`, `onlyOwner`, one-shot | `if (custodyCdp != address(0) \|\| custodyImpl != address(0)) revert CustodyAlreadyWired();` (`:488`, error declared `:136`) — no post-launch repoint, ever. |
| `acquireClone` | `Collateral.sol:516`, `onlyCustodyCdp` | Pops from the tail of `_custodyFreeList` (`address[] private`, `:116`); re-validates each candidate — non-zero, `!detached()`, `cdp() == custodyCdp`, `!isEmpty()` (`:521-524`) — and SKIPS a failing candidate (`continue`) rather than reverting, so one poisoned free-list entry can never block acquisition. Mints fresh via `Clones.clone(custodyImpl)` + `initialize(custodyCdp)` (`:528-529`) only once the list is exhausted. |
| `releaseClone` | `Collateral.sol:546`, `onlyCustodyCdp` | `_custodyFreeList.push(clone)` (`:548`). |
| `custodyFreeListLength` | `Collateral.sol:553-555` | View of `_custodyFreeList.length`. |

### `PositionCustody` migration trio (`contracts/lib/PositionCustody.sol`)

| Member | Location | Behavior |
|---|---|---|
| `syncIn(address token)` | `:248`, `onlyCdp` | Credits the balance delta that actually landed since the last sync (used by promote, after a raw pool→clone transfer). |
| `sweepTo(address to)` | `:280`, `onlyCdp` | Sweeps every held token to `to`; `SweepIncomplete(token)` (declared `:121`, reverted `:290`) if a post-transfer balance check finds any residue — never leaves a partial sweep silently short. |
| `isEmpty()` | `:303`, view | Reads LIVE `balanceOf`, not an internal ledger — deliberate, so a direct/foreign-donated balance can't fool the free-list re-validation in `acquireClone`. |

### Hybrid deposit/withdraw/close routing

Owner ruling 2026-09-08 supersedes the earlier eager opt-in: explicit clone
creation respects the same $5 floor as automatic reconciliation.

- `ensureUsdcCustody(positionId)` is permissionless and `nonReentrant`. It
  reconciles existing collateral and returns the attached clone, or zero if
  the position remains pooled. It never creates an empty clone to bypass the floor.
- First deposits approve the CDP. The floor path moves already-recorded
  collateral from the pool into the clone internally, using `send` + `syncIn`.
- Once isolated, subsequent custodied deposits retain the approve-clone path.
  Clients must read the attached clone after promotion; they must not approve
  a zero return from `ensureUsdcCustody`.
- Reconciliation requires a complete, safe valuation of every collateral
  component. An unset oracle, failed price read, unsafe quote or failed safety
  read leaves custody and recycler state unchanged. An outage is not evidence
  that collateral is below $5; once valid quotes return, ordinary floor
  promotion/demotion resumes. Rate-engine zero-price fallbacks are unchanged.
- Pooled custodied-denom liquidation uses the CDP as the physical holder.
  Both fee extraction and sell-wall execution transfer from that holder when
  no clone is attached; an unskipped result may not silently omit the transfer.

### `closePosition` custody-routing fix

`withdraw` has always branched on `isCustodiedDenom[denom]` to route payout
through `IPositionCustody(clone).pushOut(...)` instead of the shared pool
(`Cdp.sol:1523-1531`). `closePosition`'s STEP 6 payout loop did NOT — it paid
out via unconditional `Tokenfactory.send` from the shared pool
(`Cdp.sol:2790-2841`), so closing an ISOLATED position either reverted (pool
short) or paid the closer out of OTHER USERS' pooled funds. This was
invisible under Phase A because custody required the explicit
`ensureUsdcCustody` opt-in; the automatic `$5` promotion makes isolation
default-reachable, turning a latent hole into one any depositor can hit.

Fixed (`Cdp.sol:2823-2831`):

```solidity
address custodyClone = custodyOf[positionId];
if (isCustodiedDenom[entry.asset_denom] && custodyClone != address(0)) {
    IPositionCustody(custodyClone).pushOut(address(token), msg.sender, payout);
} else {
    Tokenfactory.send(token, msg.sender, payout);
}
```

Same shape as `withdraw`'s existing branch. Regression test:
`test_Custody_ClosePosition_PaysFromCloneNotSharedPool`
(`test/CustodyFloorRecycling.t.sol:298`). Captured pre-fix RED:
`ERC20InsufficientBalance(cdp, 4e18, 6e18)`.

### Two sources of truth for the clone implementation (deliberate)

`Cdp.usdcCustodyImpl` (`Cdp.sol:457`, legacy name kept for ABI stability,
denom-agnostic now — the authoritative setter) and `Collateral.custodyImpl`
(`Collateral.sol:106`, the recycler's own copy) are independent storage
slots. The CDP mints a clone locally when `Collateral` is unwired, and
routes through the recycler when wired — so the two must agree once
`Collateral` is wired, but nothing on-chain enforces that after deploy. The
hazard is converted into a deploy-time gate instead:
`script/DeployFullSystem.s.sol:1002-1005`
(`_assertConformance`, defined `:974`) —

```solidity
require(
    s.collateral.custodyImpl() == s.cdp.usdcCustodyImpl(),
    "DEPLOY: collateral.custodyImpl must match cdp.usdcCustodyImpl"
);
```

Cross-reference: `specs/CAPITAL_LOSS_SURFACE.md` row CU-5
(`Collateral.wireCustody`); `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`
"Custody value floor + clone recycling"; cross-organ threading (the STEP
2.5/3.5/6.5 call sites): `specs/verbose/01-credit-core.md` §2.A.1/§2.A.2/§2.A.6.

## Test anchors

- `test/LiquidationWiring.t.sol` — unknown-ABI discovery + continue
  (`test_Liquidate_UnknownAbiFreeze_MarksObservedAndContinues`), recipient
  discrimination (`test_Liquidate_RecipientBlocked_BubblesRevert_NoFalseMark`),
  observation clearing (`test_Withdraw_ClearsObservedFrozen_AfterUnfreeze`),
  oracle-valued balance-capped quote
  (`test_Quote_OracleValued_AndCappedAtLiveCloneBalance`), probe-visible
  preservation (`test_Liquidate_FrozenUsdc_RealEngine_PreservesUsdc`).
- `test/UsdcBlacklistAuction.t.sol` (26 tests total) — full pipeline on the
  probe-visible USDC path: custody isolation
  (`test_Custody_BlacklistIsolatesOnePosition`,
  `test_Custody_DepositRoutesToClone`, `test_Custody_WithdrawPullsFromClone`),
  sold / unsold-to-bad-debt (`test_Auction_SoldPath`,
  `test_Auction_UnsoldRoutesToBadDebtAndProtocol`), regular-liquidation-first
  (`test_Liquidate_RegularFirst_LeavesFrozenResidualForAuction`), the full
  liquidate→auction→{sold,bad-debt} pipelines
  (`test_Pipeline_LiquidateThenAuctionThenBadDebt`,
  `test_Pipeline_LiquidateThenAuctionSold`), solvent-at-zero
  non-liquidatability (`test_Liquidate_SolventAtZero_NotLiquidatable`),
  zero-face-value escape
  (`test_Auction_DestroyedBalance_StartsUnsettleableAndRoutesToBadDebt`,
  `test_Auction_ZeroFaceValue_CanNeverBeSettled`), pooled-frozen routing
  (`test_RouteFrozenToBadDebt_PooledPositionWithNoClone`,
  `test_RouteFrozenToBadDebt_RevertsWhileAnySeizableEntryRemains`).
  **Landed** (previously "pending at last read" below, confirmed present in
  this spec sync): the STEP 4.4 mid-cascade freeze re-read
  (`test_Liquidate_MidCascadeFreeze_FullyReport_DoesNotWipePosition`,
  `test_Liquidate_MidCascadeFreeze_PartialAboveMaxLtv_DoesNotRevert`), the
  STEP 7 auto-handoff (`test_Liquidate_AutoStartsBlacklistAuction`,
  `test_Liquidate_SucceedsWhenAutoStartReverts`), and the `probeFrozen`
  suite — 3 positive (`test_ProbeFrozen_UnknownAbi_EnablesEarlyLiquidation`,
  `test_ProbeFrozen_CircleAbi_AnsweredByStaticcallLegNoTransfer`,
  `test_ProbeFrozen_ClearsStaleVerdictAfterUnfreeze`) plus 5 adversarial
  (informally "E4-E8" per `specs/CAPITAL_LOSS_SURFACE.md` row CU-4; the
  literal "E4"-"E8" labels do not appear in the source, only in that row's
  prose — `test_ProbeFrozen_GasGrief_RevertsRatherThanClassify`,
  `test_ProbeFrozen_ZeroBalance_RevertsProbeRequiresBalance`,
  `test_ProbeFrozen_WrongDenomOrPosition_Reverts`,
  `test_ProbeFrozen_RecipientDiscrimination_NotClassifiedAsFrozen`,
  `test_ProbeFrozen_HealthyPosition_CannotBeAuctioned`).
- `test/Stream4/PartialLiquidation.t.sol` — fee-base cap (owner ruling
  2026-08-27): `test_SeizeAll_TargetsFullDebt_MaximizesRecovery` (pinned
  instance, retuned 390→300 collateral recovered on debt 1000 / collateral
  400 / LTV 1.1) and `test_InsolvencyFees_NeverExceedSeizableCollateral`
  (new N1 class detector sweeping 4 insolvent LTV bands).
- `test/mocks/MockGhostFreezeToken.sol` — freezable ERC20 with NO freeze-list
  ABI (the probe-blind case).
- `test/CustodyFloorRecycling.t.sol` (4 tests, custody value floor + clone
  recycling, 2026-08-27) — promote migrates the pre-existing pooled balance
  (`test_Custody_PromoteOnCrossing_MigratesPreExisting`), a released clone is
  reused off the free-list (`test_Custody_RecyclesReleasedClone`), a
  sub-floor position stays pooled and is unaffected by a blacklist check
  against the pool address
  (`test_Custody_SubFloorStaysPooled_BlacklistNoOp`), and the STEP 6
  payout-routing fix (`test_Custody_ClosePosition_PaysFromCloneNotSharedPool`,
  captured pre-fix RED: `ERC20InsufficientBalance(cdp, 4e18, 6e18)`).
