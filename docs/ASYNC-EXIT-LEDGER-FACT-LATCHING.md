# Async-exit ledger fixed-fact latching

## Status

This document closes the source-map and proof-design stage for the dormant
`Latch async family facts once` simplification. The isolated A/B measurement is
also closed in `ASYNC-EXIT-LEDGER-FACT-LATCHING-MEASUREMENT.md`: neither shape
is accepted. This memo does not select an implementation, change production
behavior, activate an async family, or alter economic policy.

## Current shape

Six dormant direct families create one private `AsyncExitLedger` from inside
each child constructor: Scheduled, Streaming, Push, Cancellable, Auction, and
Intermediate. Synchronous does not use the ledger. The ledger binds its creating
child as immutable `VAULT`, and only that child may mutate ticket facts
(`contracts/vaults/AsyncExitLedger.sol:81-103,381-383`). Representative child
construction is at `contracts/vaults/ScheduledOneShot4626.sol:117-130`; the other
five use the same one-child/one-ledger pattern.

`IAsyncExitLedger.OpenParams` has twelve components and `Ticket` has twenty-three
components (`contracts/interfaces/IAsyncExitLedger.sol:36-75`). The public
`ticket(uint256)` view returns the exact rich tuple, while `TicketOpened` emits
the fixed identity facts beside the ticket-local facts
(`contracts/vaults/AsyncExitLedger.sol:31-45,109-111,195-209`). Any candidate
must preserve those outputs unless a separate interface migration is explicitly
approved.

Every reachable family open repeats the same child-wide facts:

- `capabilities`;
- `venue`;
- `terminalAsset`;
- `intermediateAsset` (nonzero only for Intermediate); and
- `bridgeAsset` (zero for all six current profiles).

The exact open calls are at
`contracts/vaults/ScheduledOneShot4626.sol:324-338`,
`StreamingClaim4626.sol:334-348`, `PushStreaming4626.sol:358-372`,
`CancellableStreaming4626.sol:341-355`,
`AuctionStreaming4626.sol:394-408`, and
`IntermediateSettlement4626.sol:403-417`.

The current ticket mapping value is inferred from declaration order as nineteen
storage words. Its fixed prefix consumes four complete address words plus the
packed capability/state/venue word before the ticket-local external key. Exact
post-candidate layouts must be taken from compiler output; this source-level
count is not measurement evidence.

## Facts that may be latched once

The five child-wide identity facts above may be passed into a ledger constructor
and stored once. The ledger must synthesize the unchanged `Ticket` output and
`TicketOpened` fields from those latches. It must not query the child or factory
at runtime. The current ledger has no outgoing-call dependency, and a child
under construction has no deployed runtime that a new ledger can query
(`contracts/vaults/AsyncExitLedger.sol:7-10`; representative construction at
`contracts/vaults/StreamingClaim4626.sol:127-140`).

If the legacy `open(OpenParams)` entrypoint remains, it must compare every fixed
argument to the latch and reject a mismatch before consuming a ticket ID or
external key. Silently ignoring a mismatch would hide a corrupted child call
and could make the event disagree with the rich ticket view. Existing input
validation and error ordering are visible at
`contracts/vaults/AsyncExitLedger.sol:155-209` and exercised at
`test/AsyncExitLedger.t.sol:122-160`.

Removing the five fixed fields from `OpenParams` would change the tuple selector
and calldata shape. Exact whole-interface compatibility therefore requires the
legacy entrypoint as a validating wrapper, or a separate compact entrypoint
while retaining the old one.

## Facts that remain ticket-local evidence

- `beneficiary` is historical claim identity. The generic ledger permits
  succession without changing value or progress
  (`contracts/vaults/AsyncExitLedger.sol:290-295`;
  `test/AsyncExitLedger.t.sol:456-471`). A single mutable ledger beneficiary
  would rewrite older tickets. The safest first candidate leaves it per ticket.
- `externalKey` is opening/re-kick history. Venue-scoped replay permanently
  retains every consumed key even after Auction replaces the current key
  (`contracts/vaults/AsyncExitLedger.sol:268-287,376-379`).
- Chain ID and request/attempt epochs are historical inputs. Scheduled and
  streaming keys include opening-time chain ID; Auction work roots and later
  attempt keys may be formed under different chain IDs
  (`contracts/vaults/AuctionStreaming4626.sol:347-408,571-578,675-677`).
- retired units, reserved basis, immediate receipt, cumulative receipts,
  intermediate receipts/consumption, bridge advance, returned units, state,
  timestamps, deadlines, and attempts are opening-time or evolving lifecycle
  facts. Receipt totals cannot prove finality, and restored basis cannot recover
  returned units because floor rounding is many-to-one.
- `bridgeAdvance` remains per-ticket even if `bridgeAsset` is latched. The
  generic ledger supports later advances
  (`contracts/vaults/AsyncExitLedger.sol:259-265`;
  `test/AsyncExitLedger.t.sol:432-450`). All six current families leave the
  feature unreachable, so retiring it would be a separate profile decision.

Three smaller derivation candidates are independent of fixed-fact latching:

1. terminal `realizedYield` and `realizedLoss` can be reconstructed from state,
   receipts, basis, and cancellation restoration using the existing settlement
   formulas (`contracts/vaults/AsyncExitLedger.sol:313-355`);
2. `restoredPrincipalBasis` can be reconstructed from retained returned units,
   retired units, and basis with the existing exact-full-return/floor-pro-rata
   formula (`contracts/vaults/AsyncExitLedger.sol:309-318`); and
3. `attempts` can expose `1 + reKickCount`, avoiding the opening write while
   retaining an actual counter for Auction re-kicks
   (`contracts/vaults/AsyncExitLedger.sol:193,268-287`).

These require separate mutation witnesses and measurements. They must not be
bundled into the first fixed-fact candidate merely to inflate its result.

## Provenance boundary

Constructor latches are attested by the under-construction child; they are not
self-authenticating. A lookalike may create its own correctly bound ledger.
Canonical provenance therefore remains the conjunction:

```text
selected family factory mapping
  + registered/current child runtime codehash
  + exact child immutable binding
  + ledger.vault() == child
  + ledger fixed facts == child fixed facts
```

Representative factory checks are at
`contracts/vaults/StreamingClaim4626Factory.sol:79-93`. Foreign-factory and
direct-lookalike negatives are exercised at
`test/StreamingClaim4626Family.t.sol:276-307` and
`test/IntermediateSettlement4626Family.t.sol:480-520`.

`AsyncAdapterDescriptor.conforms` currently compares capabilities, venue, and
the three asset identities against the rich ticket tuple
(`contracts/vaults/AsyncAdapterDescriptor.sol:66-77`). Synthesizing those fields
preserves that comparison, but the descriptor has no production consumer and is
not a substitute for factory-child-ledger provenance.

## Candidate measurements

Both shapes were measured in isolated copies from the same frozen tree. The
result is recorded in `ASYNC-EXIT-LEDGER-FACT-LATCHING-MEASUREMENT.md`; the
descriptions below remain the semantic boundary for any later redesign.

### Candidate A — in-place fixed-binding generation

Change `AsyncExitLedger` itself to receive the five facts in its constructor,
retain the legacy rich ticket/event/open ABI, validate legacy fixed inputs, and
store only ticket-local facts. This is the smallest code shape, but intentionally
retires the generic ability to mix venues, assets, and capability profiles in
one ledger. The current generic test proves that behavior exists by opening the
same external key under a second venue
(`test/AsyncExitLedger.t.sol:163-176`). Candidate A therefore requires an
explicit compatibility finding, not merely a gas result.

### Candidate B — separate fixed-binding ledger generation

Keep the generic `AsyncExitLedger` unchanged and add a fixed-binding generation
for the six direct families. This preserves generic semantics but adds another
implementation surface. Measure whether the extra code/audit surface is
justified by per-ticket savings and whether common logic can be shared without
changing the local-family/no-new-shared-inheritance boundary.

Neither candidate is accepted until measurement establishes a material benefit
without semantic weakening.

## Required proof and measurement

1. Exact normalized interface ABI, raw 23-word ticket returndata, event topic and
   data, validation order, and mismatch rollback.
2. Two or more request epochs, chain-ID change between epochs, chain-ID change
   before Auction re-kick, cancellation then a new request, beneficiary A→B
   without bleed into another ticket, and venue replacement through a new child.
3. Permanent venue-scoped replay for every prior key and exact current key after
   re-kick.
4. No `CALL`, `STATICCALL`, token movement, or callback dependency from ledger
   views or mutations.
5. Factory mapping, child immutable binding, ledger binding, live runtime
   codehash, STOP-prefixed stores where applicable, initcode, CREATE2 prediction,
   and direct-lookalike rejection.
6. Before/after ticket storage layout and writes, `open` gas, ticket-read gas,
   ledger creation/runtime size, and every affected child/factory
   creation/runtime size. Gas remains diagnostic and never overrides correctness.
7. Mutants for wrong constructor latch, ignored fixed-input mismatch, wrong
   synthesized output/event, global-beneficiary bleed, wrong venue replay scope,
   current-chain key recomputation, and a runtime child-read dependency.
8. Family, composition, provenance, dormancy, spec, and fresh independent review
   gates after any canonical edit.

Any accepted generation is fresh-deployment-only. Changing ledger construction
changes child initcode, child and ledger addresses/codehashes, same-salt CREATE2
predictions, factory embedded child bytecode, and the STOP-prefixed stores used
by Push, Cancellable, Auction, and Intermediate. Existing child-ledger pairs and
historical claims must remain untouched.
