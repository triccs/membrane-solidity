# CS-3 Carry preliminary simplification review

Status: preliminary, production-unwired, and subordinate to the final Stage-7
review. This memo does not approve a production change or resolve a parked owner
decision.

## Review boundary

The current Carry branch contains production containment and phi behavior plus
dormant accounting and venue-family components. Simplification is acceptable
only when it preserves authenticated accounting, exact conservation, claim
continuity, permissionless progress, failure isolation, and the settled
borrower, curator, and lender guarantees. Gas and bytecode measurements may
rank equivalent implementations; they cannot decide correctness.

## New blocking accounting question: lifetime native-unit totals

Seven Carry ledgers keep monotone lifetime totals or analytics in native units:

- `PairedRevenueCreditLedger.totalCreditedNative` and
  `totalConsumedNative`;
- the global liability, funding, indexing, and materialization totals in
  `LenderYieldAllocationLedger`;
- `PendingUserYieldLedger.totalFundedNative`,
  `totalPendingConsumedNative`, and `totalClaimedNative`;
- the global, contributor, and curator-tenure contribution totals plus the
  spent and withdrawn totals in `KeeperExecutionReserveLedger`;
- the original and retired exposure totals at increment, position-vault,
  position, vault, and global scopes in `PositionCarryExposureLedger`;
- `CuratorCarryLedger.eligibleYieldBySource`, which is lifetime analytics for
  each source rather than a current obligation; and
- each `SacrificeLedger.PaidYieldTranche.totalInputNative`, which is the
  lifetime native input recorded for one lender-yield tranche.

At 77 decimals, a raw amount near `uint256.max` represents only about one whole
token. A valid cycle can therefore clear its current credit, liability, or
pending claim and still saturate a lifetime total, causing the next valid cycle
to revert. `test/CarryStage5CompositionInvariant.t.sol` directly characterizes
this for paired credit, the allocator's liability total, and pending user-yield
funding. It does not yet prove the same boundary independently for the
allocator's funding, indexing, or materialization totals. Focused tests also
characterize the keeper-reserve contribution total, E1's original-exposure
total, and the ordinary authenticated-receipt path into
`eligibleYieldBySource`. The small-decimal composition property is intentionally
limited to exact handling of small opaque raw-unit facts across metadata values
0 through 77. `test/LenderYieldLedger.t.sol` separately characterizes the
`SacrificeLedger` paid-yield total and rollback boundary.

Repair requires an explicit aggregate meaning. Reasonable directions include:

1. remove lifetime amount totals and use per-record conservation plus events;
2. reset or epoch conservation totals only after every current obligation in
   that domain is settled; or
3. keep global analytics in a bounded normalized unit while preserving exact
   native amounts in records and claims.

These choices change getter and conservation semantics. This memo does not pick
one. Production activation remains blocked until the chosen form is exact for
all supported decimals and cannot reject a valid later cycle because of cleared
history.

## Dormant Stage-5 provenance boundary

`CarryStage5ProvenanceManifest` now records the read-only proof shape for a
future atomic factory deployment. It pins runtime codehashes and requires
two-sided implementation/factory/vault identity for the five Carry ledgers and
paired-vault BO1 recovery clone, including its authorized escrow and the
escrow's reverse vault/Registry/asset/recovery links,
the factory-published liability authority address and codehash, canonical
Registry↔factory/Transmuter and Transmuter↔SacrificeLedger bindings, exact
paired asset, and exact paired-credit factory/implementation/authority with an
EIP-1167 runtime. Bounded exact-32-byte staticcalls contain every failed probe
(`contracts/vaults/CarryStage5ProvenanceManifest.sol:85-191,196-389`).

This is 41/41-test evidence for a read-only view of the factory-created dormant
graph; runtime/creation size is 12,128/16,226 bytes. The manifest calls no
mutator and does not activate Stage-5 payments or recovery. It therefore does
not alter this review's result: all economic,
routing, cardinality, lifetime-total repair, and activation choices remain
parked (`test/CarryStage5ProvenanceManifest.t.sol:350-583`;
`scripts/check-carry-dormant-boundaries.py`).

## Owner-independent candidates to characterize

These candidates appear derivable from existing facts. E1 live derivation,
lender-split derivation, allocation-result/origin derivation, keeper
processed-flag derivation, and the narrow intermediate native-terminal
derivation are now implemented and have the bounded evidence recorded below;
the remaining candidates still need a mutation test, gas/size measurement, and
fresh review before implementation.

| Candidate | Current duplication | Expected benefit | Required proof |
| --- | --- | --- | --- |
| Derive E1 live exposure — implemented, dormant | The increment getter already derived live exposure. Four redundant live mirrors existed only at position-vault, position, vault, and global scope | Four storage roots and eight aggregate writes removed. Runtime size fell 3,662 → 3,263 bytes; creation size fell 3,855 → 3,456 bytes. This does not repair saturation of the lifetime original and retired counters | The four aggregate live getters now derive exact `original - retired`; the increment getter continues the same derivation. ABI metadata/signatures, replay, over-retirement, lifetime original/retired counters, and the cleared-max blocker remain unchanged; owner choice 7 remains parked |
| Derive lender split fields — implemented, dormant | `LenderYieldAllocationLedger` stored total, junior, and senior due/funded even though the settled 80/20 complement and cumulative-prefix funding determine them | Liability storage fell from 9 to 5 words and funding-record storage from 9 to 7 words; the two senior aggregate roots were removed | The legacy ABI, replay results, events, and rich views remain exact. Junior is `floor(total × 80 / 100)` per liability and senior is its complement; historical funding deltas and lot IDs are reconstructed in O(1) from the cumulative funded prefix and `firstLotId`. Global junior aggregates remain stored so separate liabilities are never rerounded as one global amount |
| Derive allocation result fields — implemented, dormant | Allocation lots persisted indexed and unallocated whole/fraction results derived from amount, share-seconds, and stored index terms; funding records repeated the fixed vault binding | Allocation-lot storage fell from 12 to 8 words and funding-record storage from 7 to 6 words; runtime/creation size fell 9,713/9,759 → 9,485/9,531 bytes (-228/-228) | Rich views reconstruct bit-identical values, including native and `1e36` fractional residue; all 61 public ABI entries remain exact |
| Derive keeper processed flags from positive amounts — implemented, dormant | Successful withdrawals and executions already require and permanently retain a positive `amountNative`; the adjacent `processed` word repeated presence | Withdrawal and execution records each fall from 2 storage words to 1; creation/runtime size fell 3,121/3,075 → 2,981/2,935 bytes (-140/-140) | The public 36-entry ABI and raw getter tuples remain exact. `processed` is `amountNative != 0`; validation order, ordered execution identity, exact replay after depletion, conflict precedence, events, aggregates, and contribution behavior remain unchanged |
| Derive pending-claim processed flags from cursors | Pending claims advance a monotone user cursor | One fewer slot per user-lot claim | Zero-entitlement pending claims remain distinguishable from unprocessed claims; replay stays exact |
| Derive the intermediate native-terminal mirror — implemented, dormant | `IntermediateSettlement4626` stored `nativeTerminal` beside the active ticket and remaining-claim facts that determine it in every reachable state | One storage word and the claim/clear mirror writes are removed; the ABI-compatible getter derives `activeTicketId != 0 && activeRemainingClaim == 0`. Claim gas falls 2,075 and conversion gas falls 1,597; creation/runtime each rise one byte | Reachable-state, callback-ordering, rollback, two-cycle, exact normalized-ABI/raw-returndata, pre/post 17/17 mutation, family/composition/provenance, dormancy, gas/size, and fresh-review gates passed. This is a fresh-deployment-only layout change and does not approve broader mirror removal or production activation |
| Derive synchronous authenticated inner shares — implemented, verified, dormant | `SynchronousTerminal4626` stored an authenticated-share mirror beside the nontransferable ERC-20 supply and updated both by the same measured venue-share delta | The unchanged `authenticatedInnerShares()` ABI now returns `totalSupply()`; the mirror word and paired mint/burn writes are removed. Creation/runtime size falls 11,425/9,552 → 11,223/9,350 bytes (-202/-202); cold `maxWithdraw` falls 15,895 → 13,731 (-2,164) and cold `withdraw` falls 96,739 → 94,144 (-2,595) | Parent-focused 7/7, family 13/13, exact normalized ABI, fresh five-slot layout, parent-reproduced pre/post 30/30 mutation, Stage-5 composition 11/11 at 10,000 fuzz runs, provenance 30/30, 279-shape/live dormancy, and fresh independent refutation pass. Gas is diagnostic only, and the layout/codehash/CREATE2/initcode change is fresh-deployment-only |
| Derive scheduled authenticated inner shares — implemented, verified, dormant | `ScheduledOneShot4626` stored an authenticated-share mirror beside active ERC-20 rights, while retired rights already moved into a separate `AsyncExitLedger` ticket before final receipt | The unchanged `authenticatedInnerShares()` ABI now returns `totalSupply()`; slot 5, paired deposit/request mirror writes, and redundant equality guards are removed while physical backing remains independent. Child creation/runtime falls 20,929/12,400 → 20,759/12,230 bytes (-170/-170); cold request falls 462,009 → 459,483 (-2,526), while cold finalize remains 116,114 | Post-edit delta-built active and pending ghosts pass 11/11, the family passes 22/22, and the frozen campaign kills 39/39 compile-valid mutants with zero survivors/errors. Exact ABI, fresh shifted layout, factory provenance, callback/event and instruction order, rollback, cancellation absence, exact delivery, backing, runtime identity, and fresh-deployment limits are covered. Gas is diagnostic only |
| Derive streaming authenticated inner shares — implemented, verified, dormant | `StreamingClaim4626` stored an authenticated-share mirror beside active ERC-20 rights, while retired rights and cumulative partial receipts already lived in a separate `AsyncExitLedger` ticket | The unchanged `authenticatedInnerShares()` ABI now returns `totalSupply()`; slot 5 and the paired deposit/request mirror writes are removed while physical backing remains independent. Child creation/runtime falls 21,343/12,804 → 21,207/12,668 bytes (-136/-136); cold request falls 469,406 → 466,880 (-2,526), while partial progress remains 150,183 | The post-edit measured-delta active ghost plus separate pending shares/assets/basis/beneficiary/request/provenance-key/receipt ghosts pass 16/16; the family passes 15/15; Stage-5 composition passes 11/11 at 10,000 fuzz runs; provenance passes 30/30; dormancy passes; and the frozen serial campaign kills 55/55 compile-valid mutants with zero survivors/errors. Exact ABI, shifted layout, callbacks/event/instruction order, repeated partial progress, terminal clearing, delivery, backing, rollback, runtime identity, and direct factory provenance are covered. Gas is diagnostic only |
| Derive push authenticated inner shares — implemented, verified, dormant | `PushStreaming4626` stored an authenticated-share mirror beside the nontransferable ERC-20 active-rights supply and changed both by the same measured venue-share delta | The unchanged `authenticatedInnerShares()` ABI now returns `totalSupply()`; the mirror word, paired deposit/request writes, and redundant equality guards are removed while physical backing stays independent. Child creation/runtime falls 22,279/13,658 → 22,152/13,531 bytes (-127/-127); factory creation falls 26,795 → 26,668 (-127), while factory runtime remains 3,496 | The post-edit measured-delta active ghost plus separate pending shares/basis/beneficiary/work-root/native-ID/remaining/cumulative-paid/receipt ghosts pass 16/16; the family passes 21/21 plus 256 fuzz; Stage-5 composition passes 11/11 at 10,000 fuzz runs; provenance passes 30/30; dormancy passes; and the frozen serial campaign kills 70/70 compile-valid mutants with zero survivors/errors. Exact ABI, shifted layout, callbacks/event/instruction order, counter and donation boundaries, immediate/partial/terminal progress, exact clearing/delivery, rollback, runtime identity, direct CREATE2 provenance, and STOP-prefixed factory init-code stores are covered. Gas is diagnostic only |
| Derive cancellable authenticated inner shares — implemented, verified, dormant | `CancellableStreaming4626` stored an authenticated-share mirror beside the nontransferable ERC-20 active-rights supply and changed both by the same measured deposit, request, and cancellation-return deltas | The unchanged `authenticatedInnerShares()` ABI now returns `totalSupply()`; the mirror word, paired deposit/request/cancel writes, and redundant equality guards are removed while physical backing and pending/cancellation state stay independent. Child creation/runtime falls 22,870/14,302 → 22,728/14,160 bytes (-142/-142); factory creation falls 27,386 → 27,244 (-142), while factory runtime remains 3,496 | The post-edit measured-delta active ghost plus separate pending shares/basis/beneficiary/native-ID/external-key/remaining/receipt and cancellation-return evidence pass 16/16; the family passes 24/24 plus 256 fuzz; Stage-5 composition passes 11/11 at 10,000 fuzz runs; provenance passes 30/30; dormancy passes; and the frozen serial campaign kills 80/80 compile-valid mutants with zero survivors/errors. Exact ABI, shifted layout, callbacks/event/instruction order, partial and terminal progress, exact cancellation return/remint, final-state clearing and exact delivery, request/cancel announcement order, rollback, runtime identity, direct CREATE2 provenance, and STOP-prefixed factory init-code stores are covered. Gas is diagnostic only |
| Derive auction authenticated inner shares — implemented, verified, dormant | `AuctionStreaming4626` stored an authenticated-share mirror beside the nontransferable ERC-20 active-rights supply and changed both by the same measured deposit/start delta | The unchanged `authenticatedInnerShares()` ABI now returns `totalSupply()`; the mirror word, paired deposit/start writes, and redundant equality guards are removed while physical backing and native auction state stay independent. Child creation/runtime falls 25,325/16,687 → 25,198/16,560 bytes (-127/-127); factory creation falls 29,841 → 29,714 (-127), while factory runtime remains 3,496 | The post-edit zero-origin measured-delta active ghost plus separate pending shares/basis/beneficiary/work-root/current-attempt/remaining/cumulative-paid/receipt/deadline/history ghosts pass 34/34 plus 256 fuzz; the family passes 22/22 plus 256 fuzz; Stage-5 composition passes 11/11 at 10,000 fuzz runs; provenance passes 30/30; dormancy passes; and the frozen serial campaign kills 103/103 compile-valid mutants with zero survivors/errors. Exact ABI, shifted layout, callbacks/log and instruction order through start/checkpoint/re-kick announcements, immediate/partial/terminal progress, re-kick value neutrality, replay, donations, rollback, backing/runtime identity, registered CREATE2 and unregistered direct-construction lookalike provenance, and both STOP-prefixed stores are covered. Gas is diagnostic only |
| Derive intermediate authenticated inner shares — implemented, verified, dormant | `IntermediateSettlement4626` stored an authenticated-share mirror beside the nontransferable ERC-20 active-rights supply and changed both only by the same measured deposit and request deltas | The unchanged `authenticatedInnerShares()` ABI now returns `totalSupply()`; the mirror word, paired deposit/request writes, and redundant equality guards are removed while physical backing and every native/intermediate pending, custody, and conversion fact remain independent. Slots 6–13 shift to 5–12. Child creation/runtime is 26,181/16,955 bytes and factory creation/runtime is 30,746/3,545 bytes | The post-edit focused suite passes 26/26 with two 256-run fuzz properties; the family passes 21/21 with two 256-run fuzz properties; native-terminal passes 9/9; Stage-5 composition passes 11/11 with four 10,000-run fuzz properties; provenance passes 30/30; and 279-shape/live dormancy passes. The frozen campaign kills 92/92 compile-valid mutants with zero survivors/errors; two zero-clear equivalents are excluded, not counted as kills. Selected-address cold gas is 221,788/529,413/212,910/220,185 for deposit/request/claim/conversion and remains diagnostic only. Fresh independent refutation found no remaining finding. The layout/codehash/initcode/factory/CREATE2 change is fresh-deployment-only, arbitrary-storage/future-writer claims remain outside the proof, and no activation, wiring, deployment, or economic decision is made |
| Latch async family facts once | Per-child `AsyncExitLedger` tickets repeat fixed controller, venue, asset, capability, and beneficiary facts; current families do not use bridge advances or beneficiary mutation | Less ticket calldata/storage and smaller ledger surface | The ledger remains dedicated to one immutable child and claim continuity is preserved |
| Remove unused dormant reward and descriptor surfaces | `recordConvertedReward` has no authenticated denominator/caller; `AsyncAdapterDescriptor` has no production consumer and overlaps direct immutable family bindings | Smaller dormant review and activation surface | Provenance manifests do not depend on the descriptor; reward support returns only with the settled bounded profile |
| Remove or bound source-level lifetime eligible-yield analytics | `CuratorCarryLedger.eligibleYieldBySource` is incremented by authenticated receipts but is not a current claim or obligation | Prevent historical analytics from rejecting a later valid receipt and reduce a permanent write | Events and receipt lots retain exact history; any replacement getter has an explicit bounded or epoch meaning |
| Remove or bound tranche-level lifetime paid-yield analytics | `SacrificeLedger.PaidYieldTranche.totalInputNative` survives settlement of current distribution state | Prevent cleared historical input from rejecting a later valid allocation | Allocation records and events retain exact facts; current distributable state and any replacement analytics have explicit meanings |

E1 evidence is deliberately narrower than a final verification claim. The
parent-focused equivalence run passed 23/23 at 10,000 fuzz runs before the later
conservation-view expansion; the final parent-run expanded suite passed 24/24
at 10,000 fuzz runs. Exact ABI comparison was clean, including metadata and
signatures. The final parent-run targeted campaign killed all 15 live-expression
and conservation-tuple mutants, with no survivor, runner error, or compile-only
kill (`test/PositionCarryExposureDerivationEquivalence.t.sol`;
`mutation_campaign/E1LiveDerivation/REPORT.md`). Exact pre-refactor bytecode
measurement recorded 91,462 gas saved on one cold increment and 9,348 on one
cold recovery. Reading all four aggregate live getters cost 8,924 more gas,
while reading all four conservation views saved 9,090. These measurements are
secondary evidence; equivalence and mutation failure remain the acceptance
gates. The implementation remains a dormant no-custody satellite with no
production construction, mutation call site, deployment wiring, or activation
(`contracts/vaults/PositionCarryExposureLedger.sol:13-229`;
`scripts/check-carry-dormant-boundaries.py`).

The lender-split compaction is also complete within the dormant boundary.
`Liability` and `FundingRecord` keep their exact public tuple shapes while the
implementation stores compact 5-word and 7-word records. Liability views derive
the per-liability split from `totalDue` and `fundedNative`; funding views derive
the original installment deltas and junior/senior lot IDs from
`cumulativeFundedAfter`, `amountNative`, and `firstLotId` in O(1). Only the two
senior aggregate roots were removed: `totalJuniorDue` and
`totalJuniorFunded` remain stored, and global senior totals are their exact
complements, preserving the sum of each liability's floor rather than rerounding
the global total (`contracts/vaults/LenderYieldAllocationLedger.sol:35-69,193-205,290-314,398-439,602-613`;
`contracts/interfaces/ILenderYieldAllocationLedger.sol:7-30,78-83,119-123`).

Correctness gates passed before gas was considered: the parent derivation suite
passed 10/10 at 10,000 fuzz runs, the legacy ledger suite passed 14/14 at 10,000,
Stage-5 composition passed 11/11 at 10,000, provenance passed 30/30, and the
frozen ABI comparison was exact. The pre-refactor negative control killed 15/15
mutants and the post-refactor campaign killed 19/19; a separate fresh source
review found no issue (`test/LenderYieldAllocationDerivationEquivalence.t.sol:118-402,615-741`;
`mutation_campaign/LenderSplitDerivationPre/REPORT.md`;
`mutation_campaign/LenderSplitDerivationPost/REPORT.md`). Runtime/creation size
moved from 9,645/9,691 to 9,713/9,759 bytes, both +68. Exact cold gas changed as
follows: `recordLiability` 264,929 → 193,965 (-70,964), `recordFunding` 786,321 →
679,859 (-106,462), liability view 4,099 → 4,035 (-64), funding-record view 3,306
→ 4,109 (+803), senior aggregate view 828 → 1,000 (+172), and liability
conservation 2,436 → 2,347 (-89). These measurements are evidence after the
equivalence, replay, composition, provenance, ABI, mutation, and review gates;
they did not select the implementation.

The allocation-result/origin compaction is likewise complete within the dormant
boundary. `CompactAllocationLot` retains identity and interval facts plus
`amountNative`, `totalShareSeconds`, `indexWhole`, and `indexFraction` in 8
storage words rather than 12. `allocationLot` derives `indexedNative`,
`indexedFraction`, `unallocatedNative`, and `unallocatedFraction` with
overflow-safe `Math.mulDiv` and `mulmod`; `CompactFundingRecord` drops the
repeated origin and uses 6 words rather than 7, while `fundingRecord` restores
`originVault` from the ledger's immutable `vault` binding
(`contracts/vaults/LenderYieldAllocationLedger.sol:30-63,428-474,564-631`;
`contracts/interfaces/ILenderYieldAllocationLedger.sol:20-47,119-127`). The
61/61 ABI comparison is exact, and events, replay/funding hashes, materialized
claims, aggregate conservation, and lifetime-total semantics are unchanged.

Correctness gates passed before state-gas evidence was considered: the parent
result suite passed 12/12 at 10,000 fuzz runs, the earlier split suite 10/10 at
10,000, the legacy suite 14/14 at 10,000, Stage-5 composition 11/11 at 10,000,
and provenance 30/30. The dormancy self-test covered 279 shapes and the live
scan was green; the pre-refactor campaign killed 18/18 mutants and the
post-refactor campaign killed 22/22, with a clean fresh source review
(`test/LenderYieldAllocationResultDerivationEquivalence.t.sol:136-588,676-787`;
`scripts/targeted-mut-lender-allocation-result-pre.sh`;
`mutation_campaign/LenderAllocationResultDerivationPre/REPORT.md`;
`scripts/targeted-mut-lender-allocation-result-post.sh`;
`mutation_campaign/LenderAllocationResultDerivationPost/REPORT.md`;
`scripts/check-carry-dormant-boundaries.py`). Runtime/creation size fell
9,713/9,759 → 9,485/9,531 bytes (-228/-228). In the parent paired gas run,
`recordFunding` moved 443,703 → 392,442 (-51,261) for senior-only, 387,928 →
336,667 (-51,261) for junior-only, and 621,348 → 541,126 (-80,222) for both.
First `allocationLot` reads for exact, fractional, and whole-residue cases each
saved 8,006 gas; repeat reads saved 6. Funding-record first/repeat reads saved
21; fresh/replay preflight saved 16/2,016; replay writes, paging, and
conservation saved 15 or 16. The first/repeat labels describe identical
same-test ordering with `vm.cool(address)` and are not a strict proof that every
slot was cold or warm. State gas remains secondary evidence after correctness.

The keeper-operation compaction is complete within the dormant boundary.
`KeeperExecutionReserveLedger` now stores one permanently positive amount for
each successful withdrawal and ordered `(ticketId, executionId)` execution,
rather than an amount plus a redundant processed word. `withdrawalFacts` and
`executionFacts` retain their exact raw `(uint256 amountNative, bool processed)`
return shape and derive `processed` as `amountNative != 0`. The public 36-entry
ABI, validation order, replay and conflict precedence, events, aggregates,
contribution behavior, and conservation semantics remain unchanged
(`contracts/vaults/KeeperExecutionReserveLedger.sol:35-36,99-218`;
`contracts/interfaces/IKeeperExecutionReserveLedger.sol:4-52`).

The focused equivalence proof passed 12/12 at 10,000 fuzz runs, the legacy
ledger suite 13/13, Stage-5 composition 11/11 at 10,000, and provenance 30/30.
The pre- and post-refactor targeted campaigns each killed 25/25 mutants, and a
fresh source review was clean
(`test/KeeperOperationProcessedDerivationEquivalence.t.sol:145-489,587-650`;
`test/KeeperExecutionReserveLedger.t.sol:91-309`;
`mutation_campaign/KeeperProcessedDerivationPre/REPORT.md`;
`mutation_campaign/KeeperProcessedDerivationPost/REPORT.md`). The exact
same-source paired harness at `/private/tmp/keeper-processed-gas-measure` passed
13/13 on the parent rerun and emitted the identical digest
`0x336645...bf17b`. First `recordWithdrawal` moved 73,842 → 51,461
(-22,381), and first `debitExecution` moved 74,639 → 52,258 (-22,381).
Exact replay after depletion saved 2,112 for each path: withdrawal 7,661 →
5,549 and execution 7,755 → 5,643. First/cached `withdrawalFacts` moved
5,621/1,660 → 3,512/1,551 (-2,109/-109), while `executionFacts` moved
5,722/1,764 → 3,613/1,655 (-2,109/-109). Creation/runtime size fell
3,121/3,075 → 2,981/2,935 bytes (-140/-140). The `vm.cool` first/cached
labels are a same-test paired diagnostic, not proof that every slot was cold or
warm. Gas is secondary evidence and did not drive correctness. The ledger
remains a dormant no-custody satellite with no production construction,
mutation call site, deployment wiring, or activation.

### Stage-6 async lifecycle-mirror derivation and characterization

The Stage-6 pass found one next-sized local derivation and rejected a broad
"recompute fixed fields" rewrite. An active external key is an opening-time
historical fact, not merely the current hash formula. The scheduled, pull,
intermediate, and cancellable families include `block.chainid` when they create
the key (`contracts/vaults/ScheduledOneShot4626.sol:320-344`;
`contracts/vaults/StreamingClaim4626.sol:329-354`;
`contracts/vaults/IntermediateSettlement4626.sol:395-420`;
`contracts/vaults/CancellableStreaming4626.sol:336-361`). Recomputing a getter
with the current `block.chainid` can therefore change a live ticket's key after
a chain-ID change. The shared ledger retains the exact opened `externalKey` in
the ticket (`contracts/interfaces/IAsyncExitLedger.sol:51-75`), so a
ledger-backed getter may preserve the historical value, but it replaces a local
read with an external call and changes gas, failure, and callback-time behavior.
That form needs a separate family-specific proof; it is not approved here.

The families must retain every prior observation used to authenticate native
progress: scheduled unlock/pending snapshots, streaming and cancellable
remaining-work snapshots, auction and push remaining/cumulative-payment state,
auction deadlines, intermediate outstanding units, and donation-excluding inert
terminal balances (`contracts/vaults/ScheduledOneShot4626.sol:296-343,347-380`;
`contracts/vaults/StreamingClaim4626.sol:326-353,363-405`;
`contracts/vaults/AuctionStreaming4626.sol:373-429,449-585`;
`contracts/vaults/IntermediateSettlement4626.sol:425-534`;
`contracts/vaults/CancellableStreaming4626.sol:364-458`;
`contracts/vaults/PushStreaming4626.sol:339-383,400-460`). Native IDs and the
progress, receipt, state, and attempt counters also remain stored: zero-receipt
progress and distinct state-only transitions make them non-derivable from
cumulative value. Permanent native-request, work-root, attempt, and ledger
external-key reuse barriers remain historical replay facts
(`contracts/vaults/AsyncExitLedger.sol:268-287,376-379`;
`contracts/vaults/AuctionStreaming4626.sol:95-107`;
`contracts/vaults/PushStreaming4626.sol:82-89`).

Runtime codehash baselines and factory provenance mappings also remain stored.
Replacing a creation-time baseline with the current codehash would erase the
comparison that detects mutation, while deriving a reverse factory fact from a
child's self-report would let a counterfeit contract claim provenance
(`contracts/vaults/StreamingClaim4626.sol:64-83,151-175`;
`contracts/vaults/StreamingClaim4626Factory.sol:18-26,46-80`; the other family
factories use the same configuration-to-child, child-to-configuration, and
runtime-codehash shape). Cancellation, bridge, beneficiary-succession, ticket
state, timestamps, final classification, and receipt facts remain explicit
history in the policy-neutral ledger (`contracts/interfaces/IAsyncExitLedger.sol:51-75,103-117`;
`contracts/vaults/AsyncExitLedger.sol:212-357`).

Per-ticket latching or a family-specialized `AsyncExitLedger` is a separate
design. The present ledger accepts ticket-specific capabilities, venue/assets,
beneficiary, bridge facts, cancellation, and re-kick behavior; moving family
bindings into its constructor changes that general contract and its construction
surface (`contracts/interfaces/IAsyncExitLedger.sol:36-75,96-117`;
`contracts/vaults/AsyncExitLedger.sol:100-103,155-209`). Removing
`AsyncAdapterDescriptor` is likewise a separate surface retirement: it removes
the descriptor ABI rather than deriving a compatible mirror
(`contracts/interfaces/IAsyncAdapterDescriptor.sol:8-30`;
`contracts/vaults/AsyncAdapterDescriptor.sol:19-77`). Neither change belongs in
this lifecycle-mirror pass.

Historically, `authenticatedInnerShares == totalSupply()` was a strong separate
candidate across all seven executable families. Before the local derivation
batches, each family treated equality as a hard share invariant while using
authenticated inner shares as the independently maintained side. The frozen
pre-edit proofs preserve that evidence for all seven families. All seven current
implementations now derive the getter from supply. Push's current active-rights
surface is the derived getter plus the deposit mint and request burn as its sole
writers; Cancellable adds only the measured cancellation remint, while
Intermediate has the same deposit-mint/request-burn writer set and retains its
separate native/intermediate lifecycle facts
(`mutation_campaign/SynchronousAuthenticatedSharesDerivationPre/REPORT.md`;
`mutation_campaign/ScheduledAuthenticatedSharesDerivationPre/REPORT.md`;
`mutation_campaign/StreamingAuthenticatedSharesDerivationPre/REPORT.md`;
`mutation_campaign/PushAuthenticatedSharesDerivationPre/REPORT.md`;
`mutation_campaign/CancellableAuthenticatedSharesDerivationPre/REPORT.md`;
`mutation_campaign/AuctionAuthenticatedSharesDerivationPre/REPORT.md`;
`contracts/vaults/PushStreaming4626.sol:190-192,296,374`;
`contracts/vaults/CancellableStreaming4626.sol:180-182,286,357,457-459`;
`contracts/vaults/AuctionStreaming4626.sol:212-245,598-608`;
`contracts/vaults/IntermediateSettlement4626.sol:99-110,309-346,361-425,577-584`).
Removing that side also removes an independent corruption detector, so the
Intermediate edit required its own post mutation and review proof rather than
inheriting another family's result. The completed evidence is recorded below.

The narrow `IntermediateSettlement4626.nativeTerminal` derivation is complete.
The stored mirror was removed and the unchanged interface is now implemented by
an ABI-compatible getter returning
`activeTicketId != 0 && activeRemainingClaim == 0`
(`contracts/interfaces/IIntermediateSettlement4626.sol:77-82`;
`contracts/vaults/IntermediateSettlement4626.sol:99-107,206-208`). This identity
holds in every contract-reachable state: request opening stores a nonzero ticket
and positive remaining work; a successful claim rejects inconsistent native
status, then stores the strictly reduced remaining value before it can settle;
and clearing sets the ticket to zero. Native terminal state with no outstanding
intermediate units clears in the claim call, while terminal state with positive
outstanding intermediate units remains callback-readable as true through exact
aggregate conversion and clears only after delivery and post-transfer checks
(`contracts/vaults/IntermediateSettlement4626.sol:395-423,426-481,487-568`;
`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:54-207`). Failed
claim, status, runtime, and conversion paths roll back the retained facts, and a
second full lifecycle proves that the derivation does not retain stale terminal
state (`test/IntermediateNativeTerminalDerivationEquivalence.t.sol:97-176`).

The focused equivalence suite passed 9/9; the family passed 21/21; Stage-5
composition passed 11/11; provenance passed 30/30; and the 279-shape dormancy
self-test plus live scan were green.
Normalized ABI comparison was exact, including the unchanged selector and raw
one-word boolean returndata. The frozen pre-edit and hardened post-edit
compile-valid campaigns each killed 17/17 targeted mutants, and fresh review
found no remaining defect
(`test/IntermediateNativeTerminalDerivationEquivalence.t.sol`;
`mutation_campaign/IntermediateNativeTerminalDerivationPre/REPORT.md`;
`mutation_campaign/IntermediateNativeTerminalDerivationPost/REPORT.md`;
`scripts/check-carry-dormant-boundaries.py`). These focused results establish the
narrow derivation only; they are not full-system proof or independent security
review.

Gas and size are diagnostics and never override correctness. Cold request gas
moves 524,890 → 524,890; claim moves 209,598 → 207,523 (-2,075), conversion
moves 212,002 → 210,405 (-1,597), and child creation/runtime move
26,302/17,076 → 26,303/17,077 bytes (+1/+1). Removing the storage word changes
the concrete layout, so this dormant direct-deployment family may use the new
layout only for fresh deployments; it is not an in-place migration claim. The
factory authenticates the exact active build's `creationCode`, so its two
STOP-prefixed initcode stores must be rebuilt from the exact eventual deployment
build rather than reused from an older template
(`contracts/vaults/IntermediateSettlement4626Factory.sol:7-14,40-47,65-104`;
`test/IntermediateSettlement4626Family.t.sol:1083-1090`). No activation, wiring,
economic policy, deployment, or owner decision changed.

#### Cross-family authenticated-share mirror

The initial source map found seven direct families declaring and writing
`authenticatedInnerShares`: Synchronous, Scheduled, Streaming, Auction, Push,
Cancellable, and Intermediate. All seven now derive the value from the
nontransferable active-rights supply; Intermediate's local post-edit mutation,
composition, provenance, dormancy, and fresh-review gates remain pending. The
frozen pre-edit source maps proved
`authenticatedInnerShares == totalSupply()` at every completed call and at
every external-call, callback, and event boundary. The only temporary gap was
inside one instruction sequence, between an adjacent mirror write and internal
`_mint` or `_burn`; no call or log occurred in that gap. In current Push code,
the ABI-compatible getter directly reads supply and the measured deposit mint
and request burn update that single committed-rights ledger
(`contracts/vaults/PushStreaming4626.sol:190-192,296,374`;
`mutation_campaign/PushAuthenticatedSharesDerivationPost/REPORT.md`).
Cancellable cancellation is included: exact returned shares are reminted after
durable ledger cancellation and before `ExitCancelled` is emitted
(`mutation_campaign/SynchronousAuthenticatedSharesDerivationPre/REPORT.md`;
`mutation_campaign/ScheduledAuthenticatedSharesDerivationPre/REPORT.md`;
`mutation_campaign/StreamingAuthenticatedSharesDerivationPre/REPORT.md`;
`mutation_campaign/PushAuthenticatedSharesDerivationPre/REPORT.md`;
`mutation_campaign/AuctionAuthenticatedSharesDerivationPost/REPORT.md`;
`contracts/vaults/AuctionStreaming4626.sol:278-315,330-440,598-608`;
`contracts/vaults/CancellableStreaming4626.sol:180-182,286,357,457-460`;
`contracts/vaults/IntermediateSettlement4626.sol:108-110,329-346,373-425`). Donations,
loss, and pending native rights altered neither side in the frozen pre-edit
states and do not alter derived active supply now. This is a rights/supply
identity, not a claim about physical backing or solvency.

The dedicated Cancellable post-edit proof closes the cancellation-specific
measurement gap. Its active ghost starts at zero and changes only by measured
venue-share deltas; pending shares, basis, beneficiary, native request ID,
external key, remaining work, and receipts stay in separate ghosts.
Cancellation-return rights are measured from independent venue-share and
outer-share deltas. Partial progress followed by cancellation restores only
the measured remaining shares and pro-rata basis. Callback snapshots preserve
getter-equals-supply, including the request and cancel windows where physical
venue shares move before the later committed-rights burn or remint. The focused
suite passes 16/16 with opt-in instruction traces, the family passes 24/24 plus
256 fuzz runs, Stage-5 composition passes 11/11 at 10,000 fuzz runs, provenance
passes 30/30, and the frozen post-edit campaign kills 80/80 compile-valid
mutants with zero survivors/errors
(`test/CancellableAuthenticatedSharesDerivationEquivalence.t.sol`;
`mutation_campaign/CancellableAuthenticatedSharesDerivationPost/REPORT.md`;
`contracts/vaults/CancellableStreaming4626.sol:180-213,250-288,302-460,487-494`).
The ABI is unchanged; storage layout, runtime codehash, factory creation code,
initcode, and CREATE2 addresses change for fresh deployments only.

The final local pre-edit batch proved the same reachable-state identity for
`IntermediateSettlement4626` before the production edit. The independent
active-rights ghost starts at zero and changes only by measured venue-share
deltas. Pending retired shares, reserved basis, beneficiary, native request ID,
external provenance key, remaining native work, intermediate receipts and
custody, conversion input/output, terminal delivery, and replay history remain
separate. The test never initializes or repairs that ghost from the stored
mirror, its getter, or `totalSupply()`; those values are assertions against the
independent reconstruction
(`contracts/vaults/IntermediateSettlement4626.sol:99,305-343,358-423,426-536`;
`test/IntermediateAuthenticatedSharesDerivationEquivalence.t.sol`).

Pre-edit callback snapshots pinned mirror-equals-supply and the pending facts visible at
the external boundary. During the request callback, native physical retirement
has already occurred while the wrapper's committed-rights mirror and supply are
still unchanged; transaction completion then pins both to the reduced active
ghost. A claim callback leaves active rights unchanged and still sees the prior
wrapper pending state until the successful native call returns. Exact traces
then require receipt recording, outstanding/intermediate progress, remaining
work, and terminal settlement to commit before `IntermediateClaimed`. Short,
excess, and zero terminal economic outcomes follow the production
classification rules; they are not described as rollback failures.

The trace-enabled pre-edit focused suite passed 26/26. It covers non-1:1 repeated
lifecycles, live deposit during pending work, donations, controller and
nontransferability rules, physical active-share loss with pending recovery,
zero receipt/output, malformed/reverting/taxed/status/finality failures with
atomic rollback, exact all-outstanding conversion, exact delivery, replay,
runtime mutation, registered CREATE2 provenance, unregistered lookalikes, and
both STOP-prefixed stores' exact byte, codehash, length, and creation-code
reconstruction. The hardened one-thread runner kills all 98 compile-valid
controls with zero survivors and zero compile/setup errors. Fresh review found
that the first numeric 98/98 run's zero-receipt ordering mutant removed the
ordinary claim event and therefore failed before its stated witness. That run
is superseded. The corrected control preserves ordinary announcements, moves
only the zero-receipt announcement before settlement, and fails the exact
post-announcement remaining-slot clear. Parent reproduction passes the focused
26/26 trace suite, family 21/21 and native-terminal 9/9 suites, Stage-5
composition 11/11 at 10,000 fuzz runs, provenance 30/30, and 279-shape/live
dormancy. Target, test, corrected runner, interfaces, factory, ledger, compiler
configuration, complete OpenZeppelin and forge-std source trees, normalized
ABIs, storage layout, and bytecode sizes are pinned in the completed report
(`mutation_campaign/IntermediateAuthenticatedSharesDerivationPre/REPORT.md`). The two
omitted zero assignments in `_settleAndClear` are preserved as excluded diffs:
every claim or conversion settlement entry has already proved both fields zero,
so counting their removal as a semantic kill would overstate the proof. That
campaign established the candidate boundary; it is not the post-edit proof.

Production now implements the measured candidate. The ABI-compatible
`authenticatedInnerShares()` getter returns `totalSupply()`; the stored mirror,
paired deposit/request writes, and mirror-equality guards are gone. Physical
venue-share backing remains independent, and request identity, remaining native
work, intermediate custody, conversion accounting, terminal delivery, and replay
state remain stored separately (`contracts/vaults/IntermediateSettlement4626.sol:99-110,243-275,309-346,361-538,554-584`).
The removed word shifts slots 6–13 to 5–12. Current child creation/runtime is
26,181/16,955 bytes and factory creation/runtime is 30,746/3,545 bytes.
Selected-address cold gas is 221,788 for deposit, 529,413 for request, 212,910
for claim, and 220,185 for conversion. The post-edit focused suite passes 26/26
with two 256-run fuzz properties, the family passes 21/21 with two 256-run fuzz
properties, and native-terminal derivation passes 9/9. Stage-5 composition
passes 11/11 with four 10,000-run fuzz properties, provenance passes 30/30,
and the 279-shape dormancy self-test plus live scan are green. The frozen post
campaign kills all 92 compile-valid mutants with zero survivors/errors; the two
zero-clear equivalents remain excluded rather than counted as kills
(`mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/REPORT.md`;
`mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/equivalent-mutants/RATIONALE.md`).
Fresh independent refutation found no remaining Critical, Major, Minor, or
Advisory issue
(`mutation_campaign/IntermediateAuthenticatedSharesDerivationPost/FRESH_REVIEW.md`).

Removing the mirror discards an independent detector for off-invariant
storage corruption and future bugs; arbitrary-storage equivalence is not
claimed. Astra recommends one shared, independent ghost-accounting proof,
followed by local ordered batches: Synchronous → Scheduled → Streaming → Push →
Cancellable → Auction → Intermediate. The batches must not introduce new shared
inheritance.

The post proof must assert total supply and beneficiary balances against
observed native deltas, including callback/event boundaries and rollback. Its
negative controls must be compile-valid omit, duplicate, wrong-amount,
wrong-recipient, cancellation-remint, getter, backing-guard, and ordering
mutants. Proving only that a replacement getter returns `totalSupply()` is
tautological and insufficient. Any implementation is fresh-deployment-only:
storage layout, runtime codehash, CREATE2 addresses, and factory initcode stores
change. Because `totalSupply()` is virtual, the proof must freeze dependency,
source, and compiler hashes. The measured implementation does not authorize
activation, wiring, deployment, owner policy, or any economic decision; those
remain separate gates.

The first local batch, `SynchronousTerminal4626`, now removes the stored mirror
and its paired deposit/withdraw/redeem writes while preserving the exact
`authenticatedInnerShares()` ABI as a getter over `totalSupply()`
(`contracts/vaults/SynchronousTerminal4626.sol:93-95,199-301`). Supply still
changes only through `_mint` and `_burn` amounts derived from measured venue
share deltas. Physical-backing checks, exact native-asset deltas, zero-output
retirement, callback snapshots, event ordering, and atomic rollback remain in
place (`contracts/vaults/SynchronousTerminal4626.sol:120-139,199-301,311-368`;
`test/SynchronousAuthenticatedSharesDerivationEquivalence.t.sol:260-423`). The
change deliberately loses the stored mirror as an independent detector of
arbitrary storage corruption or future bugs; it does not claim arbitrary-state
equivalence or prove physical solvency.

Parent verification covers the focused derivation suite (7/7), the legacy
family suite (13/13), exact normalized ABI, the fresh five-slot storage layout,
and both frozen pre- and post-edit compile-valid mutation campaigns (30/30
killed each, zero survivors/errors). Stage-5 composition passes 11/11 at 10,000
fuzz runs, the adjacent provenance manifest passes 30/30, and the dormancy
self-test/live scan pass 279 activation shapes and the current production tree.
Fresh independent refutation found no Critical, Major, or Minor defect for the
exact implementation on fresh direct deployments. Paired diagnostics record
creation/runtime size 11,425/9,552 → 11,223/9,350 bytes (-202/-202), cold
`maxWithdraw` 15,895 → 13,731 (-2,164), and cold `withdraw` 96,739 → 94,144
(-2,595). Gas is diagnostic only. Removing the word changes storage layout,
runtime codehash, factory bytecode, CREATE2 addresses, and exact initcode
stores, so the result is valid only for fresh deployments. The proof does not
cover arbitrary storage corruption, future mint/burn writers, or any external
venue's live economics; candidate-specific funded/fork conformance remains an
activation prerequisite.

The second local batch, `ScheduledOneShot4626`, now derives
`authenticatedInnerShares()` from the nontransferable ERC-20 supply. The stored
mirror, paired deposit/request writes, and redundant equality guards are gone;
the physical venue-share backing check remains separate. The concrete ABI is
unchanged, including the retained legacy error. Retired shares, expected
terminal assets, reserved basis, and beneficiary rights remain in a separate
`AsyncExitLedger` ticket until objective finality
(`contracts/vaults/ScheduledOneShot4626.sol:58,76-80,167-177,253-270,301-345`).

The post-edit independent oracle starts active rights at zero and changes them
only by measured venue-share deltas. Eleven focused groups cover two non-1:1
lifecycles, separate pending shares/assets/basis/beneficiary rights, donations,
controller-only and nontransferable rights, callbacks and exact cross-contract
event order, shifted storage and supply/log instruction order, request and
finalize rollback, physical active-share loss with pending recovery, zero and
short terminal settlement, cancellation absence, direct CREATE2 provenance,
permissionless keeper finalization, runtime mutation, and offset-tax exact
delivery (`test/ScheduledAuthenticatedSharesDerivationEquivalence.t.sol`).

The focused suite passes 11/11, the existing family passes 22/22, and the frozen
compile-valid post-edit campaign kills 39/39 with zero survivors or errors. The
OpenZeppelin and forge-std source trees, compiler configuration, interfaces,
factory, ledger, test, normalized ABIs, storage layout, and production source
are hash-pinned; final summary metadata is persisted in
`mutation_campaign/ScheduledAuthenticatedSharesDerivationPost`. The unchanged
child ABI hash is `7751bf32…176b0`; the fresh layout hash is
`04a63559…8274e`, with request state shifted to slots 5–9. Child
creation/runtime is 20,759/12,230 bytes, factory runtime is 23,136 bytes, and
cold request/finalize diagnostics are 459,483/116,114 gas. Removing the word
changes layout, codehash, initcode, factory bytecode, and CREATE2 addresses, so
this is fresh-deployment-only. The proof does not activate the family, recover
the removed mirror's arbitrary-corruption detector, or prove live venue
economics (`mutation_campaign/ScheduledAuthenticatedSharesDerivationPost/REPORT.md`).

The third local batch, `StreamingClaim4626`, now derives
`authenticatedInnerShares()` from the nontransferable ERC-20 active-rights
supply. The stored mirror and paired deposit/request writes are gone; physical
venue-share backing remains an independent check. The concrete ABI is
unchanged, including the retained legacy error. Native request identity and
remaining work remain child-local; retired shares, reserved basis, beneficiary,
external provenance key, and cumulative partial receipts remain separate in
the child-owned `AsyncExitLedger`
(`contracts/vaults/StreamingClaim4626.sol:58,64-82,177-187,250-284,299-413`).

The independent active ghost starts at zero and changes only by measured
venue-share deltas. Sixteen focused groups cover a non-1:1 venue, two complete
cycles, repeated partial progress, separate pending facts, donations,
controller and nontransferability rules, callbacks, exact event and shifted
storage/supply/log instruction order, request and progress rollback, physical
active-share loss with pending recovery, zero/short terminal classification,
permissionless progress, request-ID reuse rejection, cancellation absence,
exact recipient delivery on both balance sides, runtime mutation, a
post-`maxDeposit` callback-created backing deficit, and direct CREATE2
provenance (`test/StreamingAuthenticatedSharesDerivationEquivalence.t.sol`).

The trace-enabled focused suite passes 16/16, the family passes 15/15, Stage-5
composition passes 11/11 at 10,000 fuzz runs, provenance passes 30/30, and the
279-shape self-test and live dormancy scan pass. The frozen one-thread post-edit
campaign kills 55/55 compile-valid mutants with zero survivors or errors.
Target, test, runner, interfaces, factory, ledger, compiler configuration,
complete OpenZeppelin and forge-std source trees, normalized ABIs, fresh
storage layout, and bytecode sizes are pinned; final results and run metadata
are persisted in `mutation_campaign/StreamingAuthenticatedSharesDerivationPost`.
Child creation/runtime falls 21,343/12,804 → 21,207/12,668 bytes, factory
creation/runtime falls 24,055/23,720 → 23,919/23,584 bytes, cold request falls
469,406 → 466,880 gas, and partial progress remains 150,183 gas. These are
diagnostics only. The shifted layout, codehash, initcode, factory bytecode, and
CREATE2 addresses make the result fresh-deployment-only. No activation, wiring,
policy, or economic behavior changed
(`mutation_campaign/StreamingAuthenticatedSharesDerivationPost/REPORT.md`).

The fourth local measurement batch removes `PushStreaming4626`'s stored
`authenticatedInnerShares` mirror and makes the unchanged getter return the
nontransferable ERC-20 supply. Deposit and request no longer write a second
active-rights word; physical venue-share backing remains an independent check,
and the legacy `ShareInvariantMismatch` error stays in the concrete ABI. The
independent active ghost starts at zero and changes only by measured non-1:1
venue-share deltas; pending retired shares, reserved basis, beneficiary,
work-root/native-ID, remaining work, cumulative-paid counter, and receipts stay
separate. Pending remaining work and cumulative paid are reconstructed from
venue status, and receipt ghosts use measured controller balance increases;
child returns and getters are checked against those independent values
(`contracts/vaults/PushStreaming4626.sol:63,81-88,190-200,260-298,312-464`;
`test/PushAuthenticatedSharesDerivationEquivalence.t.sol`).

Sixteen focused groups cover repeated cycles, controller and nontransferability
rules, counter authority and donation exclusion, immediate partial and terminal
requests, objective zero-pay progress, exact state/receipt indices and terminal
clearing, cross-contract event order, supply/log instruction order,
request/checkpoint rollback, physical active-share loss with pending recovery,
zero/short/excess receipt classification, exact delivery, runtime mutation,
request replay/provenance, cancellation absence, and direct CREATE2 factory
facts. Callback snapshots prove the derived getter equals supply at both venue
callbacks; the request callback occurs after physical venue-share retirement
but before the later committed-rights burn, while transaction completion pins
both against the independently measured active-rights ghost. Immediate terminal logs additionally
pin ledger open, committed-rights burn, ledger settlement, exact controller
delivery, and final announcement order. The factory facts include both immutable
init-code stores' STOP prefix, exact codehash/length, and exact reconstruction
of the child creation code.

The trace-enabled focused suite passes 16/16, the existing family passes 21/21
plus 256 fuzz runs, Stage-5 composition passes 11/11 at 10,000 fuzz runs,
provenance passes 30/30, and the 279-shape self-test and live dormancy scan pass.
The frozen one-thread post-edit campaign kills 70/70 compile-valid mutants with zero
survivors or errors. Target, test, runner, interfaces, factory, ledger, compiler
configuration, complete OpenZeppelin and forge-std source trees, normalized
ABIs, fresh shifted storage layout, and bytecode sizes are pinned; final results and
run metadata are persisted in
`mutation_campaign/PushAuthenticatedSharesDerivationPost`. Child creation/runtime
falls 22,279/13,658 → 22,152/13,531 bytes; factory creation falls 26,795 →
26,668 bytes and factory runtime remains 3,496 bytes. These are diagnostics only.
The shifted layout, codehash, initcode, factory bytecode, and CREATE2 addresses
make the result fresh-deployment-only. The canonical factory source is unchanged,
but its embedded `type(PushStreaming4626).creationCode` regenerates for future
deployments. No activation, wiring, policy, or economic behavior changed. A
venue counter that is initially underfunded but later covered by donated custody
remains a venue-trust boundary, not an authenticated-share derivation issue
(`mutation_campaign/PushAuthenticatedSharesDerivationPost/REPORT.md`).

Further ledger-backed candidates remain conditional rather than approved:
`requestEpoch` or `workEpoch` may track the ledger ticket count, an active ticket
may be recoverable from the latest nonterminal ledger ticket, push/auction replay
facts may correspond to domain-separated used external keys, and intermediate
outstanding units equal cumulative receipts minus cumulative consumption
(`contracts/vaults/AsyncExitLedger.sol:82,92-93,113-153,175-193,221-257`). Each
substitution adds a cross-contract read or changes an independently stored
commitment. It needs a separate family proof over immediate terminal, delayed,
partial, re-kick, cancellation, rollback, hostile callback, and counterfeit
provenance paths before implementation. The auction `workEpoch` candidate has
[a source-linked characterization](CS3-CARRY-AUCTION-WORK-EPOCH-CHARACTERIZATION.md)
covering successful-boundary/callback equality with its own immutable ledger;
compiled family checks and negative controls remain required before substitution.

These compactions do not resolve or move the parked lifetime/index/materialization
semantics, origin-vault-to-tranche mapping, funding-installment cardinality,
production activation, wiring, or owner decisions.

The remaining candidates remain small characterization targets
because their correctness can be refuted by mutations without choosing
production routing or economic policy.

## Atomic-cutover-only candidates

The following may reduce calls or token movements, but cannot land as isolated
cleanup:

- remove legacy `CuratorVault.owedProtocol` only when OP1 becomes the sole
  current lender-liability scalar in the atomic Stage-5 cutover;
- authenticate paired revenue at `RevenueDistributor` while allowing one
  direct origin-to-Transmuter pull, avoiding intermediate custody; and
- send settlement CDT directly from the Transmuter to `RevenueDistributor`
  when the vault can prove the distributor's exact balance increase before
  recording payment.

Each path must preserve exact balance deltas, source-credit identity, allowance
cleanup, rollback, decimal handling, and current claim/NAV continuity.

## Owner-blocked candidates

- Merging OP1 recognition records with lender-allocation liabilities would
  choose the parked origin-vault-to-tranche identity and funding-cardinality
  rules.
- Pruning or ring-buffering share-time history requires a maximum delayed-
  receipt horizon and a materialize-before-prune rule. Without both, it can
  erase an exiter's claim or admit a late depositor to old yield.

BO1 recovery-lot ordering, excess repayment, native-atom residue and pre-funding
withdrawal notice are settled by owner rulings T38–T41
(`docs/CS3-BRIDGE-RECOVERY-LEDGER.md:60-80`). Physical recovery remains unbuilt
behind R45/R46 receipt reconciliation and preservation of historical ownership;
these are implementation gates, not unresolved owner policy.

## Rejected simplifications

- Deriving vault custody from raw token balances would admit donations into
  authenticated NAV and defeat the held-ledger tripwire.
- Combining every async venue into one capability-rich adapter would merge
  incompatible native finality and receipt authorities.
- Clearing bridge ownership on full depletion contradicts BO1 historical
  recovery continuity. Physical bridge claim remains zero at zero backing, but
  a separate nonphysical recovery entitlement must survive.

## Next evidence

For an owner-independent candidate, first write an equivalence or mutation
test against the current implementation. Measure storage writes, runtime size,
and gas only after equivalence is green. Apply one simplification at a time and
rerun the affected conservation, replay, decimal, contract-size, dormancy, and
fresh-review gates. The final Stage-7 review must reassess the complete wired
path; this preliminary inventory is not a final verdict.

## Scheduled epoch characterization evidence (2026-10-15)

The first conditional mirror candidate now has test-only Scheduled-family
evidence against source `002253e976e780f0923abfc9a7369fc77cca34f1`.
The actual family factory, terminal and ledger satisfy
`requestEpoch == ledger.ticketCount()` across the nine characterization tests,
including delayed completion, request/finalization rollback, hostile callbacks,
and external-key continuity (`test/ScheduledEpochTicketEquivalence.t.sol:25-254`).
A directly constructed lookalike preserves the same identity while failing real
factory provenance, so equality supplies no provenance authority
(`test/ScheduledEpochTicketEquivalence.t.sol:53-85`).

The corrected baseline passed 9/9 with zero skips, and the bounded lifecycle
passed 10,000 fuzz runs (1–12 cycles, 1–10e18 units, 0–90 extra days after
maturity). In an isolated control changing only the epoch increment from one
to two, eight identity checks failed while the ordinary lifecycle viability
check passed. Exact commands, hashes, logs, scope limits and the test-only
timestamp-capture correction are recorded in
`mutation_campaign/ScheduledEpochTicketEquivalence/REPORT.md`.

This is characterization of one family and one deliberate mutation, not an
all-family equivalence or formal-proof claim. No production mirror was retired;
substitution, routing, custody, activation, overflow/reset policy and economic
decisions remain outside this evidence. Any retirement still needs its own
implementation review and affected gates.

## Streaming epoch characterization evidence (2026-10-15)

The Streaming-family candidate now has test-only evidence against production
source `163a7375`. The real factory, terminal and ledger preserve
`requestEpoch == ledger.ticketCount()` through repeated partial progress,
terminal completion and rollback. Domain-separated external keys retain their
native request ID and ledger-count identity while requests use nonsequential
native IDs. The tests observe physical token receipts, zero-receipt strict
native progress and terminal loss; counter equality in a directly constructed
lookalike supplies no factory provenance authority
(`test/StreamingEpochTicketEquivalence.t.sol:34-260`).

The parent ran and inspected 10/10 focused tests plus 15/15 existing family
tests with zero skips, and the bounded repeated-partial test passed 10,000 fuzz
runs (1–6 cycles, 2–8 progress calls per cycle). An independent sandbox changing
only the epoch increment from one to two compiled successfully: all nine
identity tests failed while ordinary partial lifecycle viability passed.
The latter observes physical partial and final receipts without mirror or key
formula assertions. Exact commands, SHA-256 inputs, raw-log references and
scope limits are recorded in
`mutation_campaign/StreamingEpochTicketEquivalence/REPORT.md`.

This is one family's characterization with one targeted negative control. The
copied key formula checks compatibility with the current formula; it is not
formal proof, live venue ABI conformance or evidence for other families. No
production mirror retirement, routing, custody, activation, overflow/reset
policy or economic decision is authorized by this evidence. A substitution
still requires its own implementation review and affected gates.
