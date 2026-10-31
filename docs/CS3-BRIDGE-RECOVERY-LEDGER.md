# CS-3 Carry — Bridge Recovery Facts

Status: debit-side facts are wired for newly created paired vaults. An unactivated
escrow candidate adds exact custody for voluntary FIFO claim repayment. The ledger
itself has no custody or payout; production recovery-funding and lender-yield debit
activation remain separate work.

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
- authenticated proceeds carrying a debit source key can fund only that source's
  loss lot, while unattributed repayment funding must serve outstanding lots in
  oldest-first order and cannot skip or partially cross an older lot; and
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

The ledger's `recordBridgeRecoveryFunding` selector accounts for unattributed
funding in FIFO lot order. `recordSourceBridgeRecoveryFunding` accounts for
already-authenticated source proceeds only against the lot created by that source;
neither selector authenticates custody or source provenance. Both selectors are
blocked by the production dormancy gate. The unactivated escrow candidate calls
only the unattributed FIFO selector; that call remains a known gate failure
until an atomic cutover is authorized.

The owner has settled the following economic policies. Executable payout remains
unbuilt:

- **Excess repayment (T39):** `CLAIM_REPAYMENT` may consume at most the remaining
  `bridgeDeficit`; refund only the amount above that cap. The unactivated escrow
  candidate implements exact receipt, FIFO funding, separate physical custody,
  and exact excess refund. Its gross `received` return includes the refunded
  portion; `funded` and `refunded` report the split. A zero-due call receives and
  refunds all units, permanently consumes its caller-scoped identity, and makes
  no ledger funding record.
- **Native-atom residue (T40):** after BO1 historical-owner allocations, keep
  indivisible residue reserved in its historical loss lot; later cumulative funding
  may absorb it. No owner receives that residue, and no sweep or payout path exists.

**Recovery withdrawal notice (T41, 2026-10-15):** a historical bridge
contributor may start the fourteen-day notice while their recovery is still
unfunded, anticipating that funding will arrive during the notice. This is
notice only: it neither pays early nor reserves liquidity. Execution requires
actual recovered paired assets, a matured notice, a current owner claim,
and the aggregate live bridge floor to remain satisfied. Execution has the
existing half-open two-day window; if funding arrives after it expires, a new
notice is required. No activated production notice, custody, or payout path is built.


**T41 timing coverage:** `test/T41RecoveryNoticeTiming.t.sol` composes the real
`CarryWithdrawalWindow` with the dormant `BridgeRecoveryLedger` journal.
The focused parent run passed 4/4 tests with zero failures or skips
(`/private/tmp/carry-t41-notice-parent.log`).

| Test | Timing evidence |
| --- | --- |
| `test_T41_UnfundedNoticeMaturesWithZeroClockEligibility` (`test/T41RecoveryNoticeTiming.t.sol:52`) | An unfunded notice matures with zero clock eligibility. |
| `test_T41_FundingDuringNoticeCannotBypassCooldown` (`test/T41RecoveryNoticeTiming.t.sol:64`) | Journal funding before maturity cannot bypass the fourteen-day cooldown. |
| `test_T41_FundingInsideWindowAllowsOnlyFundedClockAmount` (`test/T41RecoveryNoticeTiming.t.sol:78`) | Funding at the final second supports only the funded clock amount. |
| `test_T41_FundingAtExpiryRequiresRenewedNoticeAndCooldown` (`test/T41RecoveryNoticeTiming.t.sol:92`) | Funding at exact expiry requires a new notice and fourteen-day cooldown. |

This is single-owner, single-lot timing evidence. Journal funding is not
physical custody. Clock consumption neither pays assets nor debits a recovery
claim. These tests do not establish aggregate live bridge-floor enforcement,
physical payout eligibility, or multi-claim aggregation. The production
custody and activation gates above remain unchanged.

The remaining open policy choices are:

- the lender-tranche history key or installment aggregation policy, including
  lifetime totals and reset semantics.
- final historical repayment installment aggregation and fragmentation limits.
  The 32-lot per-call page is an execution bound, not an owner ruling on how
  many installments may fund one historical loss.

Separately, the dormant ledger constrains source-linked funding to the remaining
debit of that historical lot and unattributed funding to `recoveryDueNative`, with
FIFO lot ordering. The unactivated escrow candidate checks
`bridgeDeficit == recoveryDueNative` and
`historicalCustody == recoveryBackingNative` before and after repayment.
Existing counter-only funding fails that check; no migration of such state is
established. These checks do not complete the atomic activation gate.

It has no token interface, fallback receiver, payout, claim, withdrawal, owner, or
upgrade path. `recoveryBackingNative` is a current segregated accounting fact; the
candidate escrow mirrors it in unspendable custody, but a future atomic cutover
must establish payout and its decrement on payment. The source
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
bounded pages, source-linked funding, oldest-first unattributed funding, cumulative
owner targets, neutral residue, full-precision arithmetic, and fragmented-funding
properties.

`test/CuratorBridgeRecoveryBO1.t.sol` covers multi-owner/full-
depletion facts, a withdrawal burn before a later debit snapshot, source-linked
test-only funding installments across succession, zero-debit
identity, and rollback on an inexact paired-asset transfer.
`test/CuratorVaultFactory.t.sol` checks the pinned clone, binding and escrow
authentication. `scripts/check-carry-dormant-boundaries.py --self-test` and its
production scan constrain these sites while keeping funding and payout dormant.
