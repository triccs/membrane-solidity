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
notice is required. The T41 notice-only implementation below adds clock APIs; final formatted selected native acceptance passed on 2026-10-31, as scoped below. No historical payout route or conformant recovery-funding activation follows.


### T41 notice-only implementation (PORT-ONLY; final formatted scoped verification 2026-10-31)

Owner decision: T41, 2026-10-15 (`AGENT_BOARD.md`, tag T41). The implementation adds only `requestRecoveryNotice(lotId)` and `recoveryNotice(lotId, owner)` to the historical ledger API. Notice verification below binds committed T41 source `25c18f2`; it does not validate the owner-index additions described next. Current notice line references are (`contracts/interfaces/IBridgeRecoveryLedger.sol:10-42`; `contracts/vaults/BridgeRecoveryLedger.sol:345-373`).

The request caller authenticates their own immutable historical entitlement: `floor(debitedNative × ownerSharesAtLot / totalSharesAtCheckpoint)` must be positive. Former owners remain eligible without current shares; a successor with no historical shares and an entitlement rounded to zero reject. Funding is unnecessary to start the notice. Each `(lotId, owner)` has an independent clock. Requests while CoolingDown or Open reject without resetting; at expiry a fresh request starts a fresh fourteen-day cooldown. `Open` means only `[requestedAt + 14 days, requestedAt + 16 days)` has been reached. It is neither a funded claim nor payout eligibility (`contracts/vaults/BridgeRecoveryLedger.sol:345-373`; `contracts/lib/CarryWithdrawalWindow.sol:request,expiryTimeOf`).

Two storage mappings, `_noticeClocks` and `_noticeRequestedAt`, are appended after `_outstandingNext`. Request changes only notice state and emits `RecoveryNoticeRequested`; it does not reserve liquidity, transfer assets, debit a claim, or mutate ledger funding. Existing escrow-only fact authentication remains. Future payout must independently require actual paired assets, current owner claims and aggregate live bridge floors, and persist downward claim caps; that route remains inactive (`contracts/vaults/BridgeRecoveryLedger.sol:53-54,345-373`).

| Verification | Observed result and boundary |
|---|---|
| Final formatted native verification | Parent verified 153 PASS across eight suites/seven roots, actual local FullSystem exit 0, nine runtimes/eight static initcodes. Session 44175 terminated 0 after 515.992486 seconds. RESULT SHA-256 `6893a34c38c652eda1e91e3e5614fce509d153e4b48a19373e1828691adbae80`. Parent script/proof: `/private/tmp/carry-recovery-notice-final-native-v2-20261031/parent_verify.py` and `PARENT_FINAL_NATIVE_VERIFICATION.json` in that directory. Parent matched 207 current/snapshot compiler inputs, 424 outputs, 22 logs, eight raw-log/ABI exact test inventories, eleven absent process groups and interface selectors. Six fuzz properties executed one 10,000 and five 256 cases, seed 0x5c3. T41 tested runtime bytes: BridgeRecoveryLedger 6472, CuratorVault 24192. Base 168ff968 plus eleven-file staged full diff 0c975b5a63c897c623e323a87ae2c158e1c85e4d87e7eb48148781f480a23e34 identifies tested source. Source freeze lifted after parent verification. Publication remains separate. |
| New notice Quint module | Parent-verified revised `specs/quint/solidity_lift/bridge_recovery_notice.qnt` passes typecheck and four deterministic scenarios. A configured 200×30 random run exited 0 without a reported violation (TypeScript backend, seed 41031); tool output was truncated and the complete random trace was not retained. Two valid lots, two historical owners plus a zero-cap successor, exact time through 32 days + 1 second; historical entitlement is assumed. No ownership arithmetic, uint64 overflow, custody, payout, full Solidity equivalence, symbolic or L6 proof. Earlier checks of a different draft remain historical only. Current parent receipt: `/private/tmp/t41-notice-model-draft/PARENT_MODEL_VERIFICATION.json`; model SHA-256 `8efb97c4a33737ee98b96f17b4ef72fb5e491f5b66b4b8a150cfa8ccc94ab7a2`. |
| Detector controls | Seven independent well-typed seeded controls fail the expected scenario: active reset, shortened cooldown, inclusive expiry, cross-key writes, funding resets, valid-request rejection and time-driven journal corruption. No campaign percentage. |
| Shared state machine (historical T41 validation) | At T41 validation, canonical registry contained 88 machines (previously 87), global pins unchanged. Six source CI mirrors were exported, three changed. Parent seven machine tests passed and comparison exited 0. Full source check remains red: 78 old errors/60 old warnings plus two expected landed-ASSUMED literal-trigger warnings, total 78 errors/62 warnings, unwaived. All five forbidden entries now have accurate enforced_by references. No global repin or CURRENT/Stage-5 promotion. |

Historical evidence: pre-format test/size receipt `f1845b0b…`, separate simulation `a5158dbc…` and failed resource-access receipt `b71c36d8…` retain their original scope and classifications. See shared board O-carry-notice1/2 and `membrane-board:knowledge/carry-maturity-validation-provenance.md` for original bindings and failure history. The failed attempt ran zero native phases.

Historical T38 funding results and pinned commit below remain evidence for their original funding lift, not current notice acceptance. Existing custody, funding-activation, dormant-boundary and full Carry/Stage-5 gates remain open. Final formatted native tests, sizes and local FullSystem simulation passed after parent verification. Production recovery integration remains open. Bounded model results do not establish Solidity equivalence. Dormant-boundary seven activation edges remain red, unwaived. Default-master Keeper postcommit drift remains a recorded red baseline of 372 diagnostics (359 missing references plus 13 history metadata); the earlier 359-only comparison base is unproven, not a waiver of the extra 13. See `/private/tmp/carry-keeper-postcommit-master-drift.stdout`. No full CI, formal proof, gas improvement, Stage-5 activation, production deployment or full Carry completion is claimed. Six old gas targets remain red, not remeasured.

### R46 historical-owner index (PORT-ONLY; scoped native verification passed)

The index has passed scoped native verification and remains prerequisite engineering for inactive reconciliation under settled mechanics. It is not R46 completion, a physical historical-claim reconciliation/payout path or a new composite debit/residue policy. Tested source identity is base `8a1fa109` plus full-HEAD diff `bed284be6abe2e3104fc178c70ce0df4f9532749b2c867d0f2277d84a02576b1`; task commit/publication is tracked on the shared board. Earlier T41 evidence remains bound to its original source.

| Index fact / API | Intended behavior and source |
|---|---|
| Append-only global index | `_historicalOwners`, `_historicalOwnerSeen` and `_lotHistoricalOwnerCounts` append after notice storage; `RecoveryLot` and existing fields are unchanged (`contracts/vaults/BridgeRecoveryLedger.sol:53-58`). A first accepted ownership fact with positive shares appends its owner once; zero-share facts, replays, burns and later return cannot duplicate the owner (`recordBridgeOwnershipChange`, lines 86-116). |
| Immutable lot prefix | Each positive new loss lot snapshots the global index length. Zero debit creates no lot; replay returns the original lot. Later owners cannot extend the old prefix (`contracts/vaults/BridgeRecoveryLedger.sol:134-171`). |
| Bounded client enumeration | `historicalOwnerCount()` and `historicalOwnerAt(index)` expose global count/one entry, with `InvalidHistoricalOwnerIndex` at out-of-range access. `lotHistoricalOwnerCount(lotId)` applies the normal lot guard and exposes its immutable prefix (`contracts/interfaces/IBridgeRecoveryLedger.sol:132-146`; `contracts/vaults/BridgeRecoveryLedger.sol:306-318`). Clients bound their own pages and read weights through existing `ownerSharesAtLot`. An entry can have zero weight in a particular lot. |
| Completeness obligation V-BRL-8 | For ledgers recording the index from initialization, every positive historical owner for a loss lot must occur exactly once within its captured prefix, and prefix historical weights must sum to that lot's checkpoint denominator. No migration/backfill is selected. Scoped regression coverage passed in `test/R46HistoricalOwnerIndex.t.sol`, including `testFuzz_EveryLotPrefixExactlyCoversHistoricalShareDenominator` at 10,000 runs; no universal/formal proof follows. |

Parent verified session 88997 exit 0 after 344.851461 seconds: 160 exact raw-log/ABI cases across eight roots/nine suites, 208 current/snapshot compiler inputs, 424 outputs, 22 logs, nine test ABIs, eleven absent groups and all interface target selectors. BO1+R46 properties ran 10,000 each, five others 256, seed 0x5c3. Nine runtimes/eight static initcodes passed; BridgeRecoveryLedger 6879 bytes, CuratorVault 24192. RESULT SHA-256 `69852db11c795d9cde52e5b9d4959686f51a9047d3ed10c2708d049497a6cfec`. Proof and parent verifier: `/private/tmp/r46-historical-owner-index-native-20261031/PARENT_FINAL_NATIVE_VERIFICATION.json` and `parent_verify.py` there. FullSystem was NOT executed in this test/size packet: wiring unchanged and real factory suites passed. Earlier T41 FullSystem remains historical evidence only. No current index-source FullSystem result, physical historical-claim reconciliation, payout, R46 completion, formal/full-CI acceptance or activation follows.

Parent verified 15 V2 bounded-model checks for adopted `specs/quint/solidity_lift/historical_owner_index.qnt`, SHA-256 `07bc0c0b829c03f78723182061cebd5a10de56daad784fb127adb30ab5a460f1`: typecheck, six scenarios, Rust-backend 10,000 samples × 40 steps at seed 460031 and six well-typed expected-QNT508 controls, including isolated reordering. Proof: `/private/tmp/r46-historical-owner-index-model-20261031/v2-ordering-20261031/PARENT_VERIFICATION.json`. V2 explicitly requires append-only ordering before the first loss; its reordering control passes V1 properties and fails the new ordering assertion. This closes a verification-coverage gap, not a code defect. V1 aa2dc49b and its thirteen parent checks remain historical. The model assumes fresh initialization and abstract checkpoints; it supplies no L6 replay, Solidity-equivalence, symbolic or full-formal proof, physical custody or payout result. Parent rehashed all 208 compiler inputs unchanged; native receipt 69852db1 remains the scoped code result.

Current canonical/source registries contain 89 machines. All 88 previous machines and global pins are unchanged; the new owner-index machine has three states/six transitions, all ASSUMED. Parent seven machine tests and six-mirror comparison passed. Current source conformance remains red: 78 unchanged errors/68 warnings, comprising the prior 62 warnings plus six existing-API literal-trigger warnings. All diagnostics remain unwaived, without CURRENT promotion or global repin.

Historical T41 canonical 88/model 78-errors62-warnings remains dated evidence for that source. Recorded parser drift 370/dormant seven-edge baselines remain unwaived; new source gate outcomes beyond the scoped native result remain open. Six old gas targets remain red, unremeasured. Reconciliation, payout/floor, pooled-E1 and atomic integration gates remain open, Stage 6 inactive and full Carry unfinished.

### R46 custody-free funding reconciliation facts (PORT-ONLY; bounded model and scoped native checks verified)

`BridgeFundingReconciler` is an inactive standalone allocation-facts component. Its interface, contract, tests and bounded model are implemented. Parent-verified native V2 covers 175 selected tests and selector/size checks, as detailed below. The fifteen new tests (thirteen deterministic/two fuzz) use independent bounded product/division, EACH job-owner delta, nonzero funding origins/residue partitions, progress sums/unchanged sealed facts, a three-job residue trace and interleaved lots (`test/R46BridgeFundingReconciler.t.sol`). No physical-current claim, debit, payout, floor, residue spending or activation follows.

| State / entry point | Source behavior and boundary |
|---|---|
| Binding and job state | Immutable ledger/factory/vault/authorized-recorder identities, `activeJob[lot]`, sealed funding/reserve, per-job snapshots/cursors/sums/processed flags/staged credits (`contracts/vaults/BridgeFundingReconciler.sol:14-27`; `contracts/interfaces/IBridgeFundingReconciler.sol:8-18`). Constructor/rechecks require initialized, code-bearing self-reported identities that stay equal. This does NOT authenticate canonical ledger/factory/kernel-instance provenance; that remains a future integration gate (constructor 29-44, binding guard 155-161). |
| `start(lotId)` | Permissionless. Snapshots actual cumulative funding F1, previous sealed F0/reserve R0, immutable lot identity/checkpoint/denominator and historical-owner prefix. Rejects active job, malformed snapshot, funding retreat or no new funding. No caller-selected amount/list (`contracts/vaults/BridgeFundingReconciler.sol:46-78`). |
| `process(jobId, expectedCursor, count)` | Permissionless canonical consecutive owner entries, count 1..min(32,remaining); exact cursor rejects stale/replayed pages. Each owner is processed once, including zero weight. Weight/credit guards reject invalid calls; EVM atomicity is structural, not an experimentally tested late-page dependency-failure result. Only job staging changes, not sealed lot state (`contracts/vaults/BridgeFundingReconciler.sol:80-116`). |
| `seal(jobId)` | Requires full prefix and weight sum equal to checkpoint denominator. Commits sealed F1/reserve, clears active job and seals output facts. No assets move and no user claim is created (`contracts/vaults/BridgeFundingReconciler.sol:118-132`). |
| Views / staging | `lotState` returns sealed funding/reserve facts, `jobProgress` exposes staging only. `ownerAllocation` rejects unsealed/unprocessed owners; a processed zero-weight owner returns zero (`contracts/vaults/BridgeFundingReconciler.sol:134-153`; `contracts/interfaces/IBridgeFundingReconciler.sol:78-88`). |

For immutable unique historical weights wi summing to denominator S, each owner job delta is `di = floor(F1*wi/S) - floor(F0*wi/S)`. Available source atoms are `A = R0 + (F1-F0)`; seal records `R1 = A - sum(di)`. Reserve is a no-custody source fact, not cash/current-owner inventory. Fresh sealed-chain and monotone-funding assumptions matter; no universal arithmetic/formal proof is claimed (`contracts/vaults/BridgeFundingReconciler.sol:94-129`).

F1 is fixed for the job. Later ledger funding may grow while old-lot identity/weights/prefix stay immutable; no global revision/freeze is used. One active job per lot serializes only reconciliation facts. Guards validate immutable dependencies and permit current funding at least F1, bounded by lot debit (`contracts/vaults/BridgeFundingReconciler.sol:163-180`).

The 32-owner limit bounds entries per process call only, not total job work or gas. A job traverses the complete historical prefix, including zero-weight past owners. Total catch-up cost/latency and future coordinator scheduling remain unverified integration work. There is no live Keeper incentive, eligibility or payment integration.

Static source/auth/paging/atomicity and math review is conditional on an actual immutable indexed ledger, unique weights summing to S, fresh sealed chain and monotone funding. It is not canonical authentication. Scoped native acceptance is recorded below against the frozen packet and unchanged resource guards. V2 bounded model expected-status checks are parent-verified below. Historical V1 checks do not establish independent Start-guard coverage. No CURRENT promotion or formal-completion claim follows.

Adopted V2 model `specs/quint/solidity_lift/funding_reconciliation.qnt`, SHA-256 `1e6538e4ebd533e73ce502d670adff6b79a5ec1a2a0118b93850c484f31c5365`, has 23 parent-verified expected-status checks: base typecheck, six scenarios, ten isolated well-typed negative-control detectors and Rust 10,000 samples × 40 steps at seed 460132. Proof: `/private/tmp/r46-funding-reconciler-model-20261031/v2-start-guards-20261031/PARENT_CURRENT_SOURCE_VERIFICATION.json`. Independent implementation/reference Start acceptance and oracle updates close V1 model 206af9c4 shared-Start coverage circularity; its nineteen passing parent checks remain dated history, not final V2 acceptance. This is bounded-model evidence, not compiler/native/full-width/L6/Solidity-equivalence or full formal proof.

Parent verified native V2 session 57563 exit 0 in 408.250921292 seconds: 175 tests/nine roots/ten suites, four 10,000 and five 256 properties at seed 0x5c3; 211 current/snapshot compiler inputs (prior 208 unchanged), 429 outputs, 24 logs, ten ABI/raw inventories, twelve absent groups. All thirteen new selectors and both interface targets match. Ten runtimes/nine static initcodes pass; reconciler runtime 5,683 bytes, ledger 6,879, CuratorVault 24,192. FullSystem was NOT run and wiring is unchanged. RESULT SHA-256 `29ec67a267abe4a10c4139cb23f52fd89190b39deb5638e75f92501e963449cc`; proof `/private/tmp/r46-funding-reconciliation-native-v2-20261031/PARENT_FINAL_NATIVE_VERIFICATION.json`.

Tested identity is base `2d4b5f0de1b49bdd17c1b41d6497566aeb7816e2` plus tracked full-index diff `5298b47d73a442c3791df640a466a93879045f734c0e21cf29eb40f0d99e4781` plus FROZEN `32666e43b1e8bb19830bd0e53fbc3c5603edb88c8c79ed4c2b6244ab7a2d643d` complete untracked-leaf and 211-input manifests. The tracked diff alone omits the three new Solidity/test files and adopted Quint, which were untracked at freeze. Actual task commit/publication is tracked on the shared Board. No full CI, production integration, physical claim/debit/payout, full R46/Carry or formal-completion claim follows.

Historical first native attempt 28291 failed prelaunch resource admission, not code execution: exit 2/INCONCLUSIVE after 2.064879333 seconds, `ValueError: insufficient prelaunch disk headroom`. RESULT SHA-256 `cf92fd12bea7a6a42671ac143fb2d2319747eba740fb6c9ea32364211981221d`; zero native phases/tests/invocations; no unresolved groups or outputs created. Proof: `/private/tmp/r46-funding-reconciliation-native-20261031/PARENT_FAILURE_VERIFICATION.json`. Original receipt/packet/manifests/guards stay immutable. The later clean V2 native result above supersedes retry-pending status, while this failed attempt remains immutable. No compiler, test, ABI or size result is inferred from this failure.

The model fixes four owners/two immutable lots, weights summing to each denominator, funding 0..6 and at most six jobs. It scales page cap 32 to 2 over a four-entry prefix: this is not a literal 32 proof. Authentication, immutable checkpoint lookup and complete prefix genesis are assumptions. Independent bounded quotient counting avoids implementation division in the oracle, but supplies no full-width primitive/overflow theorem, L6/ABI/Solidity equivalence, malicious-ledger proof or EVM fault-atomicity injection. Total catch-up cost/latency and coordinator incentives remain unverified.

Late-page dependency-failure rollback remains experimentally untested. Reviewed tests cover reachable prewrite rejection; structural EVM transaction atomicity does not replace fault-injection evidence.

`scripts/selector-conformance.json` classifies all thirteen interface functions against `BridgeFundingReconciler`; compiled selector checks now pass for both interface targets. This does not prove deployment wiring or canonical provenance authentication. Canonical 90 remains ASSUMED; conformance is unwaived at 78 unchanged errors/73 warnings (68 old + five expected triggers). Seven machine tests and all six mirror comparisons passed. Recorded drift 370/dormant 7 and six unremeasured gas targets remain red. Physical reconciliation/value-bearing integration and full R46/Carry remain open.

**Historical T41 timing coverage (pre-notice API):** `test/T41RecoveryNoticeTiming.t.sol` composes the real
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
