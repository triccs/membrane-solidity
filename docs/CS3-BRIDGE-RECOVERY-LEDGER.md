# CS-3 Carry — Bridge Recovery Facts

Status: debit-side facts are wired for newly created paired vaults. The ledger has
no custody or payout; production recovery funding and lender-yield debit activation
remain separate work.

## Purpose

The live `CuratorBondEscrow` has one physical bridge-share pool. When lender-yield
coverage consumes the final paired-asset unit, it clears that live pool and advances
its share epoch. The vault-level `bridgeDeficit` survives, but the old share pool no
longer identifies the owners of a later recovery. Reusing the same live pool would
also let a successor refill capture historical recovery or let historical owners
capture the successor's new capital.

`BridgeRecoveryLedger` records the missing facts. The live escrow now journals
its share changes and actual clipped lender-yield debits atomically:

- every positive debit opens one immutable source-keyed recovery lot;
- the lot fixes its ownership epoch, checkpoint, total shares, and native amount;
- per-owner share history remains queryable after full depletion closes the epoch;
- a later live-share refill or succession occurs in a new epoch and cannot alter an
  earlier lot;
- named recovery-funding allocations increase segregated recovery backing and reduce
  current recovery due without minting or changing live shares; and
- an owner's funded target is always
  `floor(lot.fundedNative * ownerSharesAtCheckpoint / totalSharesAtCheckpoint)`.

The last rule uses the cumulative funded prefix. Splitting one repayment into several
installments therefore cannot change the final owner target. `Math.mulDiv` keeps the
calculation valid across the full `uint256` input domain.

## Boundedness and replay

Ownership lookup performs a binary search over only the named owner's history in the
lot's closed epoch. Batch target reads and funding records require caller-supplied lot
IDs and are capped at 32 entries. No function enumerates owners or all historical
lots.

Ownership mutations, debit sources, and repayment records have independent permanent
identities. Exact replay is idempotent; conflicting reuse reverts. A zero debit may
consume its source identity but creates no lot or entitlement.

## Deliberately absent policy

The factory pins one reviewed recovery implementation, creates a clone before
the escrow, then initializes it after the vault has code. The escrow is the sole
writer of live ownership and debit facts. A failed journal call rolls back the
escrow's transfer and shares. The production `CuratorVault` does not yet call the
escrow lender-yield debit, so no live lender payment is implied by this wiring.

The ledger accepts allocations already selected by a future authenticated coordinator.
It does not decide:

- which recovery lot receives aggregate repayment first;
- how physical payment above `bridgeDeficit` is rejected, capped, refunded, or routed;
- who owns native-atom division residue;
- whether an unfunded recovery owner may begin the fourteen-day cooldown;
- the lender-tranche history key or installment aggregation policy; or
- lifetime analytics/reset semantics.

It has no token interface, fallback receiver, payout, claim, withdrawal, owner, or
upgrade path. `recoveryBackingNative` is a current segregated accounting fact; a future
atomic cutover must add authenticated custody and its decrement on payment. The source
gate permits only the factory's initialization and escrow's ownership/debit fact
calls; it still rejects recovery-funding calls and unrelated construction or
mutation.
Initialization makes one bounded factory identity `staticcall`; the recording
mutators make no outgoing calls. A future coordinator must record a full-depletion
debit before closing its ownership epoch with a zero-share mutation, because a
closed epoch has no current shares from which to snapshot a new lot. The escrow
now observes this order.

## Evidence

`test/BridgeRecoveryLedger.t.sol` covers clone authentication, two-owner partial and
full depletion, immutable historical checkpoints, successor refill isolation, distinct
lot snapshots, zero-debit identity, exact replay/conflict, unauthorized mutation,
bounded pages, cumulative funding, neutral residue, full-precision arithmetic, and a
256-run fragmented-funding property. The focused suite passes 15/15.

`test/CuratorBridgeRecoveryBO1.t.sol` passes 5/5 and covers multi-owner/full-
depletion facts, a withdrawal burn before a later debit snapshot, explicitly
named test-only recovery-funding installments across succession, zero-debit
identity, and rollback on an inexact paired-asset transfer.
`test/CuratorVaultFactory.t.sol` checks the pinned clone, binding and escrow
authentication. `scripts/check-carry-dormant-boundaries.py --self-test` and its
production scan constrain these sites while keeping funding and payout dormant.
