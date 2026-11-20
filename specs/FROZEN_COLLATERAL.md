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

- **2026-09-18 — CUSTODY IS DEFAULT-ON (PORT-ONLY N4).** Owner ruling: "All
  collateral custodied… we cannot trust depositors or curators to flag an asset
  as blacklistable, and they may not even know — so detection stays abstract
  and we custody everything." The opt-in registry is gone. See "Default-on
  custody" below for the full model, the motivating defect, and the three
  companion changes the inversion required.
- **2026-09-19 — three rulings on the default-on fallout (PORT-ONLY N4).**
  (1) THE AUCTION LOT IS THE FROZEN ENTRIES ONLY — `quoteFrozenAuction` prices
  only entries `_isFrozenFor` says are frozen, and `extractFrozenCollateral`
  evacuates the healthy custodied balances back into the CDP pool before
  `detach`, so one frozen denom no longer puts a position's whole basket on a
  99%-off block (closes the SCA-L6 amplifier — option (2) in
  `docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md`). (2) DEPOSITS
  ALWAYS ROUTE THROUGH THE CDP — the user approves the CDP and never a
  per-position clone address. (3) NO POOLED-HOLDER FALLBACK — the two
  2026-09-18 widenings (`_isFrozenFor`'s `address(this)` fallback and
  `probeFrozen`'s pooled probe) are REVERTED and `NoProbeHolder` is restored,
  because a pooled verdict is a SHARED verdict. Plus: `setUsdcCustodyImpl`
  rejects `address(0)`. Each is detailed in its own section below.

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

**NO POOLED FALLBACK FOR A CUSTODIED DENOM (owner ruling 2026-09-19,
PORT-ONLY N4).** The holder derivation is exactly
`isCustodiedDenom(denom) ? custodyOf[positionId] : address(this)`, and
NOTHING ELSE. A working-tree change briefly added
`if (holder == address(0)) holder = address(this);` to `_isFrozenFor`, on the
theory that a sub-floor position's custodied collateral physically sits in the
shared pool and should therefore be probed there. **That widening is
REVERTED**, and the revert is the safety property:

- **A pooled verdict is a SHARED verdict.** One issuer action against the
  CDP's own address would flip EVERY sub-floor position to frozen — and
  therefore auctionable at up to a 99% discount — in a single transaction.
- **The gap it closed does not matter.** `CUSTODY_VALUE_FLOOR` ($5, `5e18`)
  sits deliberately BELOW `DEBT_MINIMUM` (library default `100e18`; the SHIPPED deploy wires `debtMinimum = 20e18`, `script/DeployFullSystem.s.sol:192,394`) —
  `contracts/lib/DeploymentDefaults.sol:51,81`, and the dev note at `:77-80`
  states the property outright. A position carrying ANY debt is therefore
  always above the floor and always isolated in its own clone. Only
  never-borrowed dust is ever pooled, and dust carrying no debt is not
  liquidatable in the first place, so there is nothing a freeze verdict on it
  could enable.
- **If the case ever did become reachable**, the remedy is ordinary
  individual liquidation — never a pooled verdict standing in for a
  per-position one.

So a custodied denom on a clone-less position derives holder `address(0)`,
which `AssetFreezeList.isFrozen` short-circuits to `false`. That is the
intended answer, not an oversight. **Consequence:** a pooled position can now
read frozen ONLY through `observedFrozen`, which for it can only be planted by
a real engine-gated seizure failure — per-position evidence rather than a
shared verdict. Pinned by
`test/CustodyFloorRecycling.t.sol::test_Custody_SubFloorStaysPooled_BlacklistNoOp`
("Otherwise one issuer action against the CDP would flip every sub-floor
position to auctionable at once") and by
`test/UsdcBlacklistAuction.t.sol::test_PoolBlacklist_DoesNotFreezeASubFloorPosition`.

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
(`Cdp.sol:3690-3740`, owner ruling 2026-08-27 — the fourth item called for in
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

**`NoProbeHolder` RESTORED (owner ruling 2026-09-19, PORT-ONLY N4).** For a
CUSTODIED denom whose position owns no clone, `probeFrozen` reverts
`NoProbeHolder(positionId, denom)` — the error declaration
(`Cdp.sol:741`) is restored along with the branch (`Cdp.sol:3722`). The
2026-09-18 default-on work had briefly made this leg probe the SHARED POOL
instead; **that widening is reverted.** Probing the pool is a shared verdict
standing in for a per-position one: one issuer action against the CDP's own
address would have let a keeper mark `observedFrozen` on every sub-floor
position it cared to name, flipping them all to auctionable at once. Refusing
costs nothing real, for the same floor-vs-minimum reason given under
"Detection" above — `CUSTODY_VALUE_FLOOR` ($5) sits below `DEBT_MINIMUM`
($100) (`contracts/lib/DeploymentDefaults.sol:51,81`), so only never-borrowed,
non-liquidatable dust can ever be in this state. The derivation here must stay
in lockstep with `_isFrozenFor`; the pooled leg that remains is reachable only
for a denom with no wired ERC20, which the `assetToken == 0` check already
rejects, and is kept because `isCustodiedDenom` is a predicate rather than a
constant.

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
- **The lot is the FROZEN ENTRIES ONLY** (owner ruling 2026-09-19, PORT-ONLY
  N4; closes the SCA-L6 amplifier — option (2), CHOSEN and implemented, in
  `docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md`). **It used to be
  the WHOLE CLONE**: settlement detached the clone with everything in it, so
  `quoteFrozenAuction` priced EVERY custodied entry the position still held,
  frozen or not. Under default-on custody that became indefensible — ONE
  frozen denom would put the position's ENTIRE basket on a permissionless
  99%-off block. `quoteFrozenAuction` now prices only the entries for which
  `_isFrozenFor(positionId, denom)` is true, and `extractFrozenCollateral`
  EVACUATES the healthy custodied balances out of the clone before handing the
  container over, so quote and delivered lot are the SAME SET. Unchanged:
  entries are valued at ORACLE value (`price × amount / 1e18`, same numeraire
  as debt — this fixed the old raw-unit quote that mispriced
  non-18-decimal/non-$1 denoms) and each entry is capped at the clone's LIVE
  balance.
- **The predicate is `_isFrozenFor`, and `observedFrozen` COUNTS toward it**
  — deliberately, on two grounds. (a) It is the SAME predicate
  `extractFrozenCollateral` uses to decide what to evacuate and what to
  remove (and the same one `routeFrozenToBadDebt` and `_liquidationPrices`
  use), so quote and delivery describe the same SET — a quote narrower than
  the delivery would sell a winner a basket that is not the basket they get,
  which is precisely the defect class this change closes. SAME SET IS NOT THE
  SAME MOMENT, and this bullet used to stop one step short: the predicate was
  evaluated at auction START on the pricing side and at SETTLEMENT on the
  delivery side, which is a divergence the shared predicate does nothing
  about. See "Settlement-time repricing" below. (b) It is the ONLY
  detection an unknown-ABI issuer has, so excluding it would make such
  collateral permanently unauctionable and re-open the PHASE-C hole.
  `observedFrozen` is sticky, so a stale flag could in principle price a
  since-unfrozen entry into the lot; that is bounded by the two
  permissionless cures that already exist (`probeFrozen` clears a stale flag
  symmetrically, `withdraw` clears it on the self-heal path) plus the owner's
  `Auction.cancelBlacklistAuction`.
- **Settlement-time repricing (owner-approved 2026-09-19) — the timing half
  of "same set".** `startBlacklistAuction` stamps `frozenFaceValue` from the
  start-time quote (`Auction.sol:1044`) and the Dutch curve decayed off that
  fixed number, while `Cdp.extractFrozenCollateral` recomputes the delivered
  lot from `_isFrozenFor` at settlement — and `settleBlacklistAuction`
  (`Auction.sol:1151`) takes only a `positionId`, with no minimum-received and
  no expected-lot. So anyone could shrink the lot after the bid was priced and
  the winner would pay the full start price for less. The best-placed caller
  is the BORROWER: `probeFrozen` is permissionless and CLEARS a stale
  `observedFrozen` on a healthy live probe, so the borrower keeps the entry
  AND still has the proceeds applied to their own debt. **THIS AXIS DID NOT
  EXIST BEFORE THE FROZEN-ONLY LOT**: the whole-clone lot priced every
  custodied entry and delivered the whole clone, so freeze state entered
  neither side. **THE FIX.** `Auction._effectiveFrozenFace` re-reads
  `Cdp.quoteFrozenAuction` at settlement, and both `blacklistAuctionPrice` and
  `settleBlacklistAuction` decay THAT number — with no cap against the start
  snapshot (owner ruling 2026-09-19, "charge for what's delivered, simple") —
  refusing with `NothingToAuction` when the re-read is 0 (otherwise a
  fully-unfrozen lot hands the container over for free). **INVARIANT: whenever
  the delivered lot can be valued at settlement, the winner pays the
  discounted oracle face of the lot ACTUALLY DELIVERED — exactly, not merely
  at most.** True because the charge is `mulRatio(liveFace, 1 - d)` and
  `liveFace` comes from the same `quoteFrozenAuction`, over the same
  `_isFrozenFor` predicate and the same live clone balances, that
  `extractFrozenCollateral` uses two calls later in the same transaction to
  decide what stays in the container; priced set and delivered set are the same
  set. Exact to `mulRatio`'s floor (at most 1 wei of CDT, never in the buyer's
  favour). The one branch that qualifies it is a lot that cannot be valued
  live — see UNKNOWN IS NOT ZERO below.
  (RESTATED 2026-09-19; two weaker forms are retired. "The winner can never
  pay for an entry they do not receive" was FALSE under the old `min` cap by
  SUBSTITUTION: a priced entry A unfreezes, an entry B of equal-or-greater
  value freezes in its place, the live face does not fall, `min` returns the
  snapshot, and the winner pays the full start price for a basket containing
  no A. "The winner never pays MORE than the discounted oracle face of the lot
  delivered" was true but one-sided — it permitted paying arbitrarily LESS,
  which is exactly what the cap did whenever the lot GREW. Under the equality,
  per-entry payment holds again as a corollary, because the charge is derived
  from nothing but the delivered set.) Enforced in `Auction`, not `Cdp`,
  because the CDP's only refund channel is `sendExcessTo` — the position
  owner, i.e. the griefer — so refunding an over-charge there would pay the
  attack. No new storage on either organ beyond the one packed `bool` below;
  the start snapshot is a degraded-oracle FALLBACK, not a ceiling and not the
  charge.
- **UNKNOWN IS NOT ZERO (2026-09-19).** `Cdp._resolvePricesView`
  (`Cdp.sol:5768`) maps every pricing failure — tripped circuit breaker,
  unsafe/stale feed, missing route, reverting adapter, unset oracle — to a
  price of 0, and `quoteFrozenAuction` accumulated `faceValue` over those
  zeros. A frozen entry whose feed degraded mid-auction therefore contributed
  NOTHING to the charge while remaining frozen, and so remaining inside the
  container handed to the winner: **the winner got it free.** Fixing any one
  route is not the fix, because they all collapse to the same 0 at the
  consumer. `quoteFrozenAuction` now returns a fourth value, `bool
  fullyPriced`, false whenever a frozen entry with a non-zero deliverable
  amount resolved to a zero price; `Auction._effectiveFrozenFace` DISCARDS the
  live face in that case — it is neither floored nor blended in. A degraded
  oracle must never silently discount the charge, because the delivered set
  does not shrink with it. (An entry whose deliverable amount is 0 —
  `destroyBlackFunds` — does NOT set the flag: it delivers nothing, so 0 is a
  valuation, not an unknown.)
- **AND A DEGRADED SNAPSHOT IS NOT A CEILING EITHER (2026-09-19).**
  `startBlacklistAuction` used to read the start quote's `fullyPriced` and
  throw it away, so an auction OPENED during an outage stamped an understated
  `frozenFaceValue` — and, because that snapshot then acted as a ceiling, the
  lot stayed cheap for the whole seven-day window even after the oracle
  recovered. The flag is now stored on the auction record as
  `BlacklistAuction.startFullyPriced` (one `bool`, packed into an existing
  slot), and the fallback is conditional on it. The start is still ALLOWED
  while degraded: `startBlacklistAuction` is the only door into the write-off
  (`routeFrozenToBadDebt` is `onlyAuction` and
  `concludeUnsoldBlacklistAuction` needs an existing auction), so refusing a
  degraded start would strand the position. The whole rule:

  | live quote | start snapshot | charge |
  | --- | --- | --- |
  | `fullyPriced` | — | the DISCOUNTED LIVE FACE of the lot actually delivered |
  | degraded | `startFullyPriced` | the snapshot — the last trustworthy number |
  | degraded | degraded | **REVERT `BlacklistLotUnpriceable`** |
  | always | | revert `BlacklistPriceAboveMax` if the price exceeds the buyer's `maxPrice` |

  The revert is deliberate and loud: there is no honest number, a buyer's
  ceiling bounds an over-charge and never an under-charge, and the party
  losing an under-charge is the BORROWER, who is not the caller and consents
  to nothing. The window is seven days — there is room for pricing to recover,
  and expiry routes to the bad-debt cascade. Selling something we cannot price
  is worse than waiting.
- **"WORTH ZERO" AND "CANNOT PRICE" STAY DISTINGUISHABLE.** A lot genuinely
  worth nothing is PRICEABLE: `quoteFrozenAuction` `continue`s on a zero
  deliverable amount before it ever looks at a price, so a destroyed balance
  and a pooled position with no clone return `fullyPriced == true` with a face
  of 0. That lot is refused with `NothingToAuction` and expires into the
  bad-debt cascade — the zero-face escape below. A lot nobody can value never
  reaches that check: it reverts `BlacklistLotUnpriceable` one step earlier,
  inside `_effectiveFrozenFace`, and waits for the feed. Two states, two
  errors, two remedies; never fold one into the other.
- **THE PUBLIC VIEW REVERTS, IT DOES NOT SIGNAL.**
  `blacklistAuctionPrice` propagates `BlacklistLotUnpriceable`, because its
  contract is "the number settlement charges" and in that state settlement
  charges nothing. Every available sentinel is a lie a caller would act on:
  `0` is already taken by the genuinely worthless lot (re-conflating exactly
  the two values `fullyPriced` exists to separate) and `type(uint256).max`
  reads as a price to anyone who does not special-case it. A typed revert is
  catchable, and the view already reverts `BlacklistAuctionNotFound`.
- **BUYER CONSENT IS EXPLICIT (2026-09-19).** `settleBlacklistAuction` is now
  `settleBlacklistAuction(uint256 positionId, uint256 maxPrice)` and reverts
  `BlacklistPriceAboveMax(positionId, price, maxPrice)` before any state is
  cleared or any CDT moves. It previously inferred consent from a ceiling the
  buyer never saw — they signed an ERC20 allowance and the contract spent
  whatever the decay curve said at inclusion. A second PARAMETER, not an
  overload: pre-launch, an ABI break is acceptable, but an overload would have
  left the consent-free entrypoint live for every integrator who did not opt
  in, which is a SILENT break. Changing the selector makes stale callers fail
  loudly.
- **RESIDUAL CLOSED, NOT ACCEPTED (owner ruling 2026-09-19).** This used to
  read "an entry that FREEZES mid-auction still travels for free" — equivalently,
  "a lot that GROWS between start and settlement is still charged the smaller
  start face". It no longer does: the `min(liveFace, startSnapshot)` cap is
  GONE, and a grown lot is charged at its larger live face. The cap's only
  reason was that `settleBlacklistAuction` had no `maxPrice`, so charging above
  the start face would spend a standing allowance on unseen terms; the buyer
  now states that ceiling themselves, so the stand-in is redundant — and it was
  never free, because it paid for itself one-sidedly out of the BORROWER's
  collateral. Owner ruling: "charge for what's delivered, simple." Do not
  re-add the cap; the growth case is pinned by
  `N12BlacklistAuctionSolvent_ChargeForWhatIsDeliveredTest`
  (`test/regression/N12BlacklistAuctionSolvent.t.sol`).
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
  then THREE ORDERED STEPS (owner ruling 2026-09-19, PORT-ONLY N4):
  1. **EVACUATE** every NON-frozen custodied balance out of the clone into
     the CDP's shared pool via `PositionCustody.pushOut` — the exact reverse
     of the promote's raw-transfer + `syncIn`, balance-sourced rather than
     amount-sourced so a fee-on-transfer shortfall or partial seizure cannot
     revert it on a balance that is not there.
  2. **REMOVE ONLY THE FROZEN ENTRIES** from the position
     (`_removeFrozenCustodiedCollateral` — the renamed `_removeUsdcCollateral`,
     one call site). The healthy entries STAY on the position, still
     collateral, still backing its debt.
  3. **`detach(winner)`** and clear `custodyOf`. The clone now holds only what
     was sold.

  The frozen entries are NOT evacuated and cannot be — every `safeTransfer` of
  a frozen balance reverts, and that immovability is the entire reason the
  CONTAINER changes hands instead of the tokens. The position is left POOLED,
  which is the already-specified, already-tested sub-floor state; its next
  `deposit`/`withdraw`/`closePosition` runs `_reconcileCustody` and
  re-promotes it into a fresh clone with the healthy balances migrated back.
  **Re-promoting inline was rejected on purpose:** this is an `onlyAuction`
  settlement tail, and a revert here would strand a winner who has already
  paid — do not add an unbounded external call to it.
- **Residuals of the frozen-only lot, recorded honestly:**
  - *Start-vs-settle drift — WAS A DEFECT, CLOSED 2026-09-19 (owner-approved).*
    This bullet used to end "the whole-clone lot had exactly the same drift, so
    narrowing the set does NOT introduce the timing gap." That is FALSE on the
    freeze axis, which is the whole of it: the whole-clone lot priced every
    custodied entry and delivered the whole clone, so freeze state entered
    NEITHER side and could not move them apart. `Auction` stamps
    `frozenFaceValue` at START (`Auction.sol:1044`) while
    `extractFrozenCollateral` recomputes the lot at SETTLEMENT, and
    `settleBlacklistAuction` (`Auction.sol:1151`) takes only a `positionId` —
    no minimum-received, no expected-lot — so the bidder paid for N entries and
    could receive M<N with no revert. Anyone could shrink the lot for the price
    of gas; the BORROWER best of all, since `probeFrozen` is permissionless and
    CLEARS a stale `observedFrozen` on a healthy live probe, leaving them the
    entry AND the proceeds against their own debt. CLOSED by
    `Auction._effectiveFrozenFace` — see "Settlement-time repricing" above.
    The other half — an entry that FREEZES between start and settlement
    travelling for free — WAS accepted as a bidder-favourable residual and is
    now CLOSED too (owner ruling 2026-09-19): the `min` cap against the start
    snapshot is gone, so a lot that grew is charged at its larger live face.
    Both directions of the drift now move the charge with the lot.
  - *Evacuation is LOUD, not classify-and-continue.* Step 1 uses `pushOut`,
    not `seize`. A denom whose issuer publishes no freeze-list ABI and that
    carries no `observedFrozen` flag reads healthy, so if it is in fact frozen
    its transfer reverts and settlement reverts with it. Deliberate: the
    alternative would silently hand the winner an entry the quote never
    priced, at the borrower's expense. Nobody is stranded — the bidder's CDT
    is pulled inside the same transaction, so a revert simply means the buy
    did not happen — and the cure is the permissionless `probeFrozen`, which
    records `observedFrozen` so the next auction classifies and sells the
    entry correctly. Loud and recoverable beats silent and irreversible.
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
  **The protocol treasury is `contracts/ProtocolTreasury.sol` (board Q94,
  owner ruling 2026-11-19: "created at deploy since no one owns it").** It has
  no owner. `DeployFullSystem` creates it and sets `Cdp.protocolTreasury`.
  `claim(clone, token)` and `sweep(token)` are permissionless and pay a
  set-once `sink` only. Both revert `SinkUnset` until `setSink` runs: once, by
  the Cdp's current owner, never after the renounce. Where recovered tokens
  go (the sink) is an open owner decision. With no sink, tokens in a detached
  clone stay there.
  **The frozen-only lot does NOT change when this guard's state is
  reachable.** `Auction.concludeUnsoldBlacklistAuction` is the sole caller
  (`onlyAuction`, `Auction.sol:1208`) and it runs INSTEAD OF
  `extractFrozenCollateral`, never after it — so when the guard evaluates, no
  extraction has happened, nothing has been evacuated, and the basket reads
  bit-identically to the pre-change shape. What DOES change is the state a
  SOLD auction leaves behind: the position keeps its healthy custodied
  entries, and those entries make this guard FAIL if the position is later
  auctioned again and that second auction goes unsold. That is the correct
  answer, not a regression — a position with live, seizable collateral belongs
  in ordinary liquidation, and `_routeFrozenToBadDebtInternal` would otherwise
  write that collateral off into the cascade.
- Un-freeze recovery: probe clears live; an observation clears on the next
  successful withdraw of the denom (`CollateralFreezeCleared`), after which
  `cancelBlacklistAuction` passes.

## Known limitations (accepted)

- A POOLED denom frozen at the CDP address is a protocol-wide crisis; it is
  detected (probe on `address(this)` + observation) and skipped by cascades.
  The auction still cannot SELL pooled balances (`quoteFrozenAuction` counts
  custodied entries only — and, since 2026-09-19, only the FROZEN ones among
  them) — that part is unchanged. What changed 2026-08-27:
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

## Default-on custody (2026-09-18, PORT-ONLY N4)

**Owner ruling.** "All collateral custodied… we cannot trust depositors or
curators to flag an asset as blacklistable, and they may not even know — so
detection stays abstract and we custody everything." Detection was already
abstract (`AssetFreezeList` probes both the Circle and Tether ABIs and gives up
quietly on anything else, and `observedFrozen` covers unknown ABIs); custody was
not. This closes that asymmetry.

**The motivating defect.** `isCustodiedDenom` was a written mapping with exactly
ONE writer, `Cdp.setCustodiedDenom` — `onlyOwner`, and deliberately NOT a
timelocked config field, so it froze at `renounceOwnership` along with every
other launch-window setter. An asset onboarded autonomously after renounce could
therefore never be custodied by anyone. "All collateral custodied" was true for
whatever the owner remembered to flag inside the launch window and false forever
after. The design records carry no argument for keeping the opt-in: the only
recorded objection — that registering a denom flips deposits to "approve the
CLONE" — was already resolved by the `CUSTODY_VALUE_FLOOR` work, which routes a
first deposit through the pool under the ordinary "approve the CDP" flow and lets
the CDP migrate the funds itself on promote.

### The model

`isCustodiedDenom` is no longer storage. It is a derived predicate with the
IDENTICAL external signature (`isCustodiedDenom(bytes32) returns (bool)`), so the
public ABI and all fourteen internal read sites are unchanged:

```solidity
function isCustodiedDenom(bytes32 denom) public view returns (bool) {
    return address(assetToken[denom]) != address(0);
}
```

- **There is NO custody configuration axis.** The inversion first replaced the
  opt-IN registry with an opt-OUT (`isCustodyExempt` + `setCustodyExempt`); a
  follow-on owner ruling the same day (2026-09-18) removed that too — "there is
  no need for exemptions." So the predicate is a SINGLE conjunct over
  `assetToken`, `mapping(bytes32 => bool) public isCustodyExempt` and
  `setCustodyExempt(bytes32,bool)` are deleted along with
  `setCustodiedDenom(bytes32,bool)`, and no state variable, setter, event or
  timelock field speaks about custody at all.
- Event `CustodiedDenomUpdated(bytes32,bool)` and its short-lived successor
  `CustodyExemptUpdated(bytes32,bool)` are both deleted. There is nothing to
  emit: the audit trail for a denom becoming custodied is
  `AssetTokenUpdated`, emitted by `setAssetToken`, which is the activation.
- The external ABI is unaffected throughout. A `public` mapping and a
  same-signature `public view` generate the same selector, so every external
  reader of `isCustodiedDenom(bytes32)` sees no change across either step.

**Deployment consequence (the headline).** Nothing about custody has to be done
before `renounceOwnership`, and nothing about it can be done after. Custody is
not a launch-window checklist item and cannot be mis-configured
(`script/DeployFullSystem.s.sol`, the note beside
`setCdpBlacklistExtraction`).

**The `assetToken != address(0)` conjunct is load-bearing twice over.** It
preserves exactly what the deleted `CustodyConfigInvalid` guard protected — a
denom with no wired ERC20 has nothing to custody, and `_isFrozenFor` /
`probeFrozen` would reach for a token at `address(0)` — converting that
precondition from a call-time check into a structural impossibility. And it is
simultaneously the mechanism that makes autonomous assets custodied for free:
`LtvDisco._bootstrapAsset` STEP BA-7 (`contracts/LtvDisco.sol:3141-3162`) calls
`ICdpSelfWire(cdp).setAssetToken(asset, token)` — verified, and note it is gated
on `bytes32(uint256(uint160(token))) == asset`, which holds for autonomous assets
because the denom IS the token address, and does not hold for legacy
bytes32-label denoms (those are launch-wired by the owner and equally covered).
The wire IS the activation.

`CustodyConfigInvalid` is deleted, not silently dropped — it had no other call
site and nothing can emit it any more.

### The enumeration array is gone

`custodiedDenoms` + `_custodiedDenomIdx` (the swap-and-pop bookkeeping
`setCustodiedDenom` maintained) are deleted along with `custodiedDenomCount()`.
Under default-on there is no registry to enumerate — every wired
denom is custodied — so no array could be maintained. A repo-wide grep
(`contracts/`, `contracts/lens/`, `script/`, `test/`) found NO reader outside
`Cdp.sol`, so nothing external needed a derived view.

The one substantive consumer was `_removeUsdcCollateral`, which walked the GLOBAL
list to remove custodied collateral from ONE position. It now walks that
position's own `p.collateral_assets` — and, since the frozen-only-lot ruling
of 2026-09-19, it is named `_removeFrozenCustodiedCollateral` and filters on
`isCustodiedDenom(d) && _isFrozenFor(positionId, d)` rather than
`isCustodiedDenom(...)` alone, so a SOLD auction removes only the entries that
actually leave with the clone (`Cdp.sol:3976`; one call site, in
`extractFrozenCollateral`). Position-walking is
correct under default-on and strictly cheaper (a position holds at most
`MAX_COLLATERAL_ASSETS = 9` entries; the global list could be long and mostly
irrelevant to the position). The walk is BACK-TO-FRONT because
`_removeCustodiedCollateral` splices via swap-with-last-then-pop: descending
means every index above the hole has already been inspected, so the entry swapped
down is never one still owed a visit.

### Three companion changes the inversion required — ONE SURVIVED, TWO WERE REVERTED

Default-on made three code paths reachable that the opt-in had kept dormant.
The reasoning at the time was that none of them widened behaviour relative to
the then-shipped configuration (which registered zero custodied denoms) — each
was framed as PRESERVING that outcome under the new default. **Item 1 stands.
Items 2 and 3 were REVERTED the next day by owner ruling 2026-09-19 (PORT-ONLY
N4)**, because "preserves today's outcome" was the wrong frame for them: what
they preserved was a SHARED, pool-address freeze verdict, and under default-on
that verdict would have governed every sub-floor position at once. Both entries
are kept below with their original claim intact, followed by the revert and its
reasoning.

1. **`REMEDIATION (custody-unmintable)`** — `_reconcileCustody`'s promote branch
   is gated on `_custodyMintable()` (mirrors `_mintOrRecycleClone`'s own
   precondition: recycler wired to this CDP, or a local `usdcCustodyImpl`). With
   no clone source the position STAYS POOLED instead of reverting
   `CustodyImplUnset`. Without this, a missing custody wire would become a hard
   revert on deposit / withdraw / close — a brick on the capital path caused by
   the ABSENCE of config. The fallback lands in the sub-floor pooled state, which
   is already specified, tested, freezable and auctionable. Production cannot
   reach the branch: `_assertConformance` makes an unset `usdcCustodyImpl`
   deploy-fatal. Same stance as the neighbouring
   `REMEDIATION (custody-oracle-outage)` bail — when custody cannot be moved
   safely, do not move it.
2. **~~Holder fallback in `_isFrozenFor`~~ — REVERTED 2026-09-19.** *What it
   said:* the holder derivation
   `isCustodiedDenom(denom) ? custodyOf[positionId] : address(this)` returns
   `address(0)` for a sub-floor position (custodied denom, no clone yet), and
   `AssetFreezeList.isFrozen` short-circuits a zero account to `false`; under
   default-on that would be a silent detection gap over EVERY sub-floor
   position, so `if (holder == address(0)) holder = address(this)` restores the
   holder the shipped config already used for those positions.
   *Why it is gone:* a pooled verdict is a SHARED verdict. Because the fallback
   pointed every clone-less position at the same address, ONE issuer action
   against the CDP would have flipped every sub-floor position to frozen — and
   therefore auctionable at up to 99% off — in a single transaction. The
   "detection gap" it closed is not a gap that matters: `CUSTODY_VALUE_FLOOR`
   ($5) sits deliberately below `DEBT_MINIMUM` (library default `100e18`; the SHIPPED deploy wires `debtMinimum = 20e18`, `script/DeployFullSystem.s.sol:192,394`)
   (`contracts/lib/DeploymentDefaults.sol:51,81`, dev note `:77-80`), so any
   position carrying debt is always isolated, only never-borrowed dust is ever
   pooled, and dust with no debt is not liquidatable in the first place. If the
   case ever did become reachable, the remedy is ordinary individual
   liquidation. The derivation is back to clone-or-`address(this)`, NOTHING
   ELSE (`Cdp.sol:3607`).
3. **~~`probeFrozen` probes the pool when there is no clone~~ — REVERTED
   2026-09-19; `NoProbeHolder` RESTORED.** *What it said:* the
   `clone == address(0)` leg used to revert `NoProbeHolder`; under default-on
   that would make the keeper lever refuse every sub-floor position,
   apparently contradicting the 2026-08-27 ruling this function's pooled
   branch exists for ("below `CUSTODY_VALUE_FLOOR` the collateral never left
   the shared pool; those positions are the spam-tier minimum and may be
   frozen and auctioned like any other"), so the derivation was widened to
   match the fallback in item 2 and `NoProbeHolder` was deleted as
   unreachable. *Why it is gone:* it is the WRITE side of the same shared
   verdict. Probing the pool would have let a keeper plant `observedFrozen` —
   a sticky, per-position flag — on every sub-floor position it cared to name,
   off one issuer action against the CDP's address. The error declaration
   (`Cdp.sol:741`) and the revert (`Cdp.sol:3722`) are both restored, and the
   derivation must stay in lockstep with `_isFrozenFor`. Refusing costs
   nothing real, for the floor-vs-minimum reason in item 2. CU-4's
   unforgeability stack is untouched either way: the holder was, and remains,
   derived from state and never caller-supplied.

**Item 1 got a hard edge instead of a revert: `setUsdcCustodyImpl` now rejects
`address(0)`** (`ZeroAddress`, `Cdp.sol:1109`; owner ruling 2026-09-19,
PORT-ONLY N4). Unsetting the implementation was the ONLY way to reach
`_custodyMintable() == false` on a correctly-deployed system, and in that state
item 1's early return silently leaves an above-floor position POOLED. That
early return exists to keep a MISSING wire from bricking the capital path on a
mis-deployed system, not to absorb a LIVE misconfiguration of a running one.
With zero rejected, the un-mintable state is unreachable after a correct
deploy, so the early return can never hide anything.

### Not changed

`CUSTODY_VALUE_FLOOR` and all promote/demote logic are untouched. Sub-floor
positions stay pooled — standing owner ruling, "sub-floor positions are
spam-tier". Default-on makes the floor MORE load-bearing, not less: see "Why a
floor at all" below.

### CLOSED BY CONSTRUCTION: the route-cleared-before-funds-moved hazard

**Status: CLOSED 2026-09-18** by the removal of the exemption lever. Recorded
here in full because it was an open, unruled hazard for part of that day, it is
the reason the removal is a SAFETY change and not just less code, and because
one nearby transition that looks identical is still live (below).

**The hazard.** `withdraw` and `closePosition` choose the payout SOURCE from
`isCustodiedDenom(d)` before they reconcile custody:

| flow | payout decision | custody reconcile |
| --- | --- | --- |
| `withdraw` | STEP 3, `Cdp.sol:1665` — `wClone = isCustodiedDenom(d) ? custodyOf[pid] : address(0)` | STEP 3.5, `:1688` |
| `closePosition` | STEP 6, `:2641` — `isCustodiedDenom(d) && custodyClone != address(0)` | STEP 6.5, `:2659` |

So anything that flipped `isCustodiedDenom(d)` from TRUE to FALSE while positions
still held that denom inside clones made the next withdraw/close pay from the
SHARED POOL while the funds sat in the CLONE — reverting when the pool was short,
and paying the withdrawer out of OTHER POSITIONS' pooled balance of that token
when it was not. Same class as the 2026-08-27 `closePosition` custody-routing
bug, reached through config rather than code. (A DEPOSIT taken first would have
self-healed: it pulls at STEP 2 and reconciles at STEP 2.5, so the funds land in
the pool before anything reads the route. The hazard was strictly the
withdraw/close order.)

**Why it is now unreachable.** `isCustodiedDenom` is MONOTONIC. It reduces to the
single conjunct `assetToken[denom] != address(0)`, and:

- `assetToken` is declared once (`Cdp.sol:466`) and written at exactly ONE site,
  `setAssetToken` (`Cdp.sol:1079`, assignment at `:1082`);
- that write is create-once — `if (address(assetToken[denom]) != address(0))
  revert AssetTokenAlreadyWired(denom);` (`Cdp.sol:1081`), so a non-zero entry
  can never be cleared OR repointed;
- there is no `delete` on it, no second writer, no loop that clears it, no
  `assembly`/`sstore` in `Cdp.sol` at all, no `fallback`/`delegatecall`, and no
  initializer that touches it (`initialize` wires only the organ addresses);
- the one cross-organ caller, `LtvDisco._bootstrapAsset` STEP BA-7
  (`contracts/LtvDisco.sol:3151`, interface at `:35`), goes through that same
  guarded setter;
- `setCustodyExempt` — the only thing that could ever have produced a true →
  false flip — is deleted.

Therefore `isCustodiedDenom(d)` transitions false → true at most once, never back.
The STEP-3-before-STEP-3.5 ordering is still there and is still the thing that
*would* be exploited, but no reachable state change feeds it. Pinned by
`test_DefaultOn_CustodyPredicateIsMonotonic`
(`test/UsdcBlacklistAuction.t.sol`). **Re-open this section** if a second
`assetToken` writer appears, the create-once guard is relaxed, an unset/delete
path is added, or any owner- or governance-drivable conjunct is re-introduced
into the predicate.

**What is STILL LIVE, and must not be confused with the above.** The per-DENOM
transition is closed; the per-POSITION one is not, and is safe for a different
reason. A position that drops below `CUSTODY_VALUE_FLOOR` DEMOTES:
`_reconcileCustody` sweeps the clone and clears the pointer, so `custodyOf[pid]`
goes to zero and `wClone` / `custodyClone` becomes `address(0)` even though the
denom is still custodied. The ordering makes that safe, and in the opposite way:

1. On the withdraw/close that TRIGGERS the demote, STEP 3 / STEP 6 still sees a
   non-zero `custodyOf` and pays out of the CLONE. Only afterwards does STEP 3.5
   / STEP 6.5 sweep the remainder into the pool and clear the pointer.
2. On every LATER withdraw/close the pointer is already zero AND the funds are
   already pooled, so the pool leg pays from where the tokens actually are.
3. Within the demote branch itself, `sweepTo(address(this))` precedes `delete
   custodyOf[positionId]` unconditionally, so there is no window in which the
   route is cleared while the funds are still in the clone.

That is exactly the property the deleted `setCustodyExempt` violated: it cleared
the ROUTE without moving the FUNDS. The demote always moves the funds first.
See `specs/CAPITAL_LOSS_SURFACE.md` row CU-1.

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

**The 2026-09-18 default-on ruling makes the floor MORE load-bearing, not
less.** Under the old opt-in the dust-ratchet was bounded to whatever denoms the
owner had registered — in the shipped deploy, none. Under default-on EVERY denom
with a wired ERC20 is custodied, so the floor is now the only thing standing
between a spam campaign and an unbounded, unreclaimable clone population across
the whole collateral set. The floor is therefore a launch-critical parameter
rather than a nicety, and the free-list (below) is what keeps the bounded
population reusable. Neither the floor's value nor the promote/demote logic was
touched by the inversion.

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
  custodied denom the position already holds (`isCustodiedDenom(d)`) does a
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
| `wireCustody` | `Collateral.sol:511`, `onlyOwner`, one-shot | `if (custodyCdp != address(0) \|\| custodyImpl != address(0)) revert CustodyAlreadyWired();` (`:512`, error declared `:160`) — no post-launch repoint, ever. |
| `acquireClone` | `Collateral.sol:540`, `onlyCustodyCdp` | Pops from the tail of `_custodyFreeList` (`address[] private`, `:121`); re-validates each candidate — non-zero, `!detached()`, `cdp() == custodyCdp`, `!isEmpty()` (`:547-550`) — and SKIPS a failing candidate (`continue`) rather than reverting, so one poisoned free-list entry can never block acquisition. Inspects at most `MAX_FREE_LIST_SCAN` (5, `:140`) candidates per call (`:543`) before falling through. Mints fresh via `Clones.clone(custodyImpl)` + `initialize(custodyCdp)` (`:554-555`) once the list is exhausted OR the scan bound is hit. |
| `releaseClone` | `Collateral.sol:572`, `onlyCustodyCdp` | `_custodyFreeList.push(clone)` (`:574`). |
| `custodyFreeListLength` | `Collateral.sol:579-581` | View of `_custodyFreeList.length`. |

#### The scan bound `MAX_FREE_LIST_SCAN` (2026-09-19) — why the skip alone was not enough

Skipping a bad candidate keeps ONE poisoned entry from blocking acquisition;
it does nothing about MANY. Each candidate costs three external staticcalls
(`detached()`, `cdp()`, `isEmpty()`) and `isEmpty()` itself walks that clone's
`_tokens` list, so an unbounded scan is a gas-denial surface on the capital
path. Anyone able to get clones released — closing or demoting their OWN
positions, which is permissionless by design — and then donating 1 wei to each
released clone builds a prefix that is never acceptable (`isEmpty()` reads live
`balanceOf` and `_tokens` is never pruned, so the donation is permanent and
nobody can move it: the clone is bound to no position and only the CDP could
push it out). A long enough prefix runs `acquireClone` out of gas. The revert
rolls the `pop()`s back with it, so the prefix is PERMANENT and every promote
is bricked — i.e. every deposit into a position above `CUSTODY_VALUE_FLOOR`.

**This belongs to the 2026-09-18 default-on change, not to the original
recycler.** Before default-on nothing was custodied unless an owner registered
the denom, so on the shipped configuration no clone was ever minted or
released and `_custodyFreeList` was provably always empty — the loop existed
but had no reachable input. Default-on makes released clones ordinary, which
is precisely what makes a poisoned free-list reachable, so the bound ships
with that change rather than being recorded as a pre-existing issue.

**SELF-DRAINING, and that is deliberate.** The bounded scan still POPS every
candidate it inspects, so a poisoned prefix is consumed 5 entries per
acquisition rather than being stepped over and left in place. The attack
degrades from a permanent brick to a rent: the attacker must fund and poison 5
fresh promote/demote cycles to tax ONE victim promote by ~95k gas, and a
recyclable clone sitting deeper in the list is reached after
`ceil(prefix / 5)` acquisitions. The cap is NOT zero on purpose — recycling
must survive it, because EIP-6780 makes a clone un-reclaimable and a dead
recycler would ratchet the clone population with cumulative rather than
concurrent positions.

Pinned by `test_Custody_FreeListScanIsBounded_PoisonedHeadCannotBrickPromote`,
`test_Custody_PoisonedPrefixSelfDrains_DeepCloneEventuallyReached` and
`test_Custody_ScanCap_StillRecyclesHeadClone`
(`test/CustodyFloorRecycling.t.sol`).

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
- **THE USER ONLY EVER APPROVES THE CDP** (owner ruling 2026-09-19, PORT-ONLY
  N4). Every deposit — pooled or custodied, first or fiftieth — pulls from the
  depositor to the CDP under the ordinary `approve(cdp)` flow
  (`Cdp.sol:1442`). When the position is ALREADY isolated the funds are then
  moved on into its clone INTERNALLY, with the same raw-transfer + `syncIn`
  pattern `_reconcileCustody`'s PROMOTE branch uses — from the CDP's own pool,
  where no allowance exists and none should be required.
  **What this replaces:** the previous shape called
  `IPositionCustody(clone).pullIn(token, msg.sender, amount)` for an
  already-isolated position, and `pullIn` does
  `safeTransferFrom(from, address(this) /* the CLONE */)` — so the depositor
  had to hold an allowance against a PER-POSITION address that does not exist
  until the position does and is discoverable only by reading `custodyOf`.
  That integration break is why custody registration was deferred in the first
  place (commit `74b0c183`); under default-on custody it would have hit every
  depositor on every top-up rather than a configured minority. The earlier
  guidance here — "once isolated, subsequent custodied deposits retain the
  approve-clone path; clients must read the attached clone after promotion" —
  is therefore WITHDRAWN: clients approve the CDP and nothing else.
  `PositionCustody.pullIn` still exists, but the CDP no longer calls it.
  **Fee-on-transfer:** `credited` is still the balance DELTA the CDP actually
  received (audit fix F4), never the nominal amount, so a skimming token can
  never over-collateralize the position; the clone leg forwards `credited` and
  lets `syncIn` credit the clone's own landed delta. A token that skims a
  SECOND time on the internal hop leaves the clone fractionally short of the
  position's recorded collateral — which is exactly the pre-existing
  FEE-ON-TRANSFER CAVEAT documented on `_reconcileCustody`'s promote branch.
  Inherited, not newly introduced.
- A custodied denom on a NOT-yet-isolated position (first deposit, or one
  still under `CUSTODY_VALUE_FLOOR`) simply stays pooled. The floor path then
  moves already-recorded collateral from the pool into the clone internally,
  using `send` + `syncIn`, once the position is actually worth isolating —
  minting a clone in the deposit loop would defeat the floor, since every dust
  deposit would create a permanent, EIP-6780-undestroyable clone.
- Reconciliation requires a complete, safe valuation of every collateral
  component. An unset oracle, failed price read, unsafe quote or failed safety
  read leaves custody and recycler state unchanged. An outage is not evidence
  that collateral is below $5; once valid quotes return, ordinary floor
  promotion/demotion resumes. Rate-engine zero-price fallbacks are unchanged.
- Pooled custodied-denom liquidation uses the CDP as the physical holder.
  Both fee extraction and sell-wall execution transfer from that holder when
  no clone is attached; an unskipped result may not silently omit the transfer.

### `closePosition` custody-routing fix

`withdraw` has always branched on `isCustodiedDenom(denom)` to route payout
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
if (isCustodiedDenom(entry.asset_denom) && custodyClone != address(0)) {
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
- `test/UsdcBlacklistAuction.t.sol` (32 `test*` functions as of 2026-09-19,
  including the three new ones listed at the end of this bullet) — full pipeline on the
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
  **2026-09-19 (PORT-ONLY N4):** frozen-only lot
  (`test_FrozenOnlyLot_HealthyCustodiedEntryStaysWithThePosition`), CDP-only
  deposit approval (`test_Deposit_SecondDepositNeedsOnlyACdpApproval`), and the
  no-pooled-verdict refusal
  (`test_PoolBlacklist_DoesNotFreezeASubFloorPosition`).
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
  **2026-09-19 (PORT-ONLY N4), the free-list scan bound** — the promote-path
  gas DoS is closed with a 45-entry poisoned list under an EXPLICIT 400k gas
  ceiling at the call site
  (`test_Custody_FreeListScanIsBounded_PoisonedHeadCannotBrickPromote`; the
  ceiling is deliberate, because `foundry.toml`'s 1e13 `block_gas_limit` turns
  an unbounded loop into an OOM rather than a test failure), the prefix drains
  itself 5 entries per acquisition until a deeper recyclable clone is reached
  (`test_Custody_PoisonedPrefixSelfDrains_DeepCloneEventuallyReached`), and the
  cap does not break ordinary recycling — asserted on
  `CustodyCloneAcquired.recycled`
  (`test_Custody_ScanCap_StillRecyclesHeadClone`).
