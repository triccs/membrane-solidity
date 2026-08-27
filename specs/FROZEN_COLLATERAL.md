# Frozen-Collateral Isolation & Blacklist Auction (Phase B — any-denom)

> Canonical spec for the issuer-freeze pipeline. PORT-ONLY subsystem — no Rust
> or Quint counterpart (see `specs/SOLIDITY_PORT_GUIDE.md` PORT-ONLY register).
> Phase A (one `PositionCustody` clone per position, all custodied denoms)
> landed in commit `92a31ef`; this phase adds mid-cascade freeze DISCOVERY and
> generalizes the auction from USDC to any collateral denom.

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
2. **Engine observation** — `Cdp.observedFrozen[positionId][denom]`, written
   ONLY when a real seizure transfer failed inside an engine-gated
   liquidation. This covers issuers whose freeze ABI the probe cannot read.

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

Write-site invariant: `observedFrozen` is set ONLY in `Cdp.pullFee` /
`Cdp.sellCollateralViaWall` (both `onlyEngine`), and cleared ONLY when a real
outbound transfer of that denom SUCCEEDS for that position (withdraw path —
clearing narrows auctionability, and a genuinely frozen denom can never reach
the clear because its transfer reverts first). Never add another write path.

## Liquidation semantics with a frozen entry

- Known-frozen (probe or observed) entries are priced 0 in
  `_liquidationPrices`, so the solvency gate ignores them and the engine
  never asks to seize them (`positionCollateral` prices them 0).
- A freeze discovered mid-cascade masks the asset (`frozenSkip`) for the
  remaining steps; its ledger entry is never debited, so the engine reports
  it at full amount in `remainingAmounts` and `_applyPartialLiquidation`
  preserves the entry. A frozen position is NEVER fully closed
  (`Cdp.liquidate` step 4.5 guard) — the entry must survive for the auction.
- Pipeline: regular liquidation FIRST (seizes everything seizable), THEN the
  blacklist auction on the frozen remainder, THEN `routeFrozenToBadDebt` for
  what the auction cannot sell.

## Blacklist auction (Auction.sol) — any-denom lot

- Gate: `Cdp.isPositionCollateralFrozen(pid)` (any collateral entry frozen —
  probe OR observed). Start is permissionless; see unforgeability above.
- **The lot is the whole clone**: settlement detaches the clone with
  everything in it, so `quoteFrozenAuction` prices EVERY custodied entry the
  position still holds at ORACLE value (`price × amount / 1e18`, same
  numeraire as debt) — this also fixed the old raw-unit quote that mispriced
  non-18-decimal/non-$1 denoms. Each entry is capped at the clone's LIVE
  balance, so a balance the issuer destroyed outright (Tether
  `destroyBlackFunds`) quotes 0 ⇒ `NothingToAuction`.
- The face value is a snapshot at start; the deliverable is whatever the
  clone holds at settlement. Buyers must check live clone balances (the
  auction never reverts on a drained clone).
- Sold: `extractFrozenCollateral` — proceeds repay debt (excess → owner),
  every custodied entry removed, clone detached to winner.
- Unsold/expired: `routeFrozenToBadDebt` — requires EVERY remaining entry to
  be custodied AND frozen (replaces the Phase-A single-USDC-entry PHASE-C
  blocker with the predicate that comment prescribed). Bad debt keyed to the
  frozen denom; with several, split equally (keeps the last-resort path free
  of oracle-revert risk). Clone → protocol treasury.
- Un-freeze recovery: probe clears live; an observation clears on the next
  successful withdraw of the denom (`CollateralFreezeCleared`), after which
  `cancelBlacklistAuction` passes.

## Known limitations (accepted)

- A POOLED denom frozen at the CDP address is a protocol-wide crisis; it is
  detected (probe on `address(this)` + observation) and skipped by cascades,
  but the auction cannot extract pooled balances (`quoteFrozenAuction` counts
  custodied entries only) — such a position ends via the bad-debt waterfall
  once its debt is written off, and any later-unfrozen pooled balance stays
  as unattributed surplus in the pool.
- A frozen entry worth ≤ `residualDustValue` at discovery can still be
  full-closed (dust floor); the dust rides the orphaned clone.
- Fee-provenance arrays (`callerFee*`/`protocolFee*`) exclude an asset whose
  freeze was discovered on its caller-fee leg; if discovered on the protocol
  leg, the already-moved caller leg is recorded and debited.

## Test anchors

- `test/LiquidationWiring.t.sol` — unknown-ABI discovery + continue
  (`test_Liquidate_UnknownAbiFreeze_MarksObservedAndContinues`), recipient
  discrimination (`test_Liquidate_RecipientBlocked_BubblesRevert_NoFalseMark`),
  observation clearing (`test_Withdraw_ClearsObservedFrozen_AfterUnfreeze`),
  oracle-valued balance-capped quote
  (`test_Quote_OracleValued_AndCappedAtLiveCloneBalance`), probe-visible
  preservation (`test_Liquidate_FrozenUsdc_RealEngine_PreservesUsdc`).
- `test/UsdcBlacklistAuction.t.sol` — full pipeline (liquidate → auction →
  sold / bad-debt) on the probe-visible USDC path.
- `test/mocks/MockGhostFreezeToken.sol` — freezable ERC20 with NO freeze-list
  ABI (the probe-blind case).
