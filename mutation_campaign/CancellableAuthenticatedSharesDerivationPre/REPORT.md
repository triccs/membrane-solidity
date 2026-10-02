# Cancellable authenticated-share derivation — pre-edit proof

## Verdict

The current stored `CancellableStreaming4626.authenticatedInnerShares` mirror
is behaviorally equal to the ERC-20 active-rights supply across deposit,
request, permissionless partial and terminal progress, and controller-authorized
cancellation. This proof supports a later fresh-deployment simplification that
derives the public authenticated value from `totalSupply()`. It makes no
production edit and does not authorize an in-place storage-layout change.

The focused oracle starts active rights at zero and changes them only by
measured venue-share deltas. It never initializes or updates its active ghost
from the mirror getter or ERC-20 supply. Pending retired shares, reserved
principal basis, beneficiary, native request ID, external key, remaining work,
cumulative terminal receipts, and progress index are tracked separately.
Cancellation-return rights are measured independently from the venue-share and
controller outer-share deltas on each cancellation. Venue status and measured
controller/child balances are oracle inputs; child returns and getters are
assertions against those independent values.

## Frozen inputs

| Artifact | SHA-256 |
|---|---|
| `contracts/vaults/CancellableStreaming4626.sol` | `b29b9a74633fef99cfc994ae3628b3d6693bb7c925d18aaa4cd30aefcebe4e88` |
| `test/CancellableAuthenticatedSharesDerivationEquivalence.t.sol` | `2a51fb15d09cd392fe53f4156f8f1a71e53eb5b33175857919ea6413271edc35` |
| `scripts/targeted-mut-cancellable-authenticated-shares-pre.sh` | `b6493167d5499a4dbc98ded475b8ecddc5fb68c5bb0fd54a36e7fc943303f6fb` |
| `foundry.lock` | `0e5b7fec6b1590704f82b90ed84ea31620b37557a21775c31dc42df658d93b0f` |
| `remappings.txt` | `2edab7ad60797238f449afe33573ab97b1c5baa288fca8cc81fc71e62d41be51` |
| `lib/openzeppelin-contracts/contracts` path/content tree | `7feb3e721cc34e9e87e16ae2f006af2deb2cd308f5a250424b95f3b43566c16a` |
| `lib/forge-std/src` path/content tree | `a16b61aa4993541c1d1f4182b5183fdf644dd6fa3b80b736b94ff17fa9bf74a5` |
| normalized child ABI | `adf7efb88f2273f53b3f491baf4c05a7ecc89d6771bd148d91c7a57aca05befd` |
| normalized factory ABI | `5a6edee3a2f08026782881023f9ac18a6a86237a69681a2377899cf3ec62d909` |
| child storage layout | `a4f606e658da4db46f726a368e62b37f9b8c09e568ac78a7664b8a908e2620e2` |

The runner also freezes the Cancellable child and venue interfaces, factory,
`AsyncExitLedger` and its interface, the external ERC-4626 venue interface,
`foundry.toml`, and the relevant individual OpenZeppelin sources. It checks
child creation/runtime size at 22,870/14,302 bytes and factory creation/runtime
size at 27,386/3,496 bytes. The full OpenZeppelin and forge-std source trees
are hashed deterministically over sorted relative paths and contents before
every baseline and mutant. The isolated sandbox copies only the pinned source
graph and focused test, excludes concurrent Forge/Solc processes, and runs one
offline compiler thread.

The factory proof checks both immutable init-code stores byte for byte through
their recorded codehashes and lengths, proves both runtimes begin with the
non-executable STOP prefix, and proves the reconstructed payload is the exact
child creation code.

## Focused proof surface

Sixteen test groups establish:

- the raw getter ABI through repeated zero/nonzero/request/cancel/terminal
  cycles in a non-1:1 venue where two terminal assets mint one venue share;
- an independently measured active-rights ghost with separate pending
  shares/basis/beneficiary/native-ID/external-key/remaining/receipt and
  cancellation-return accounting;
- controller-only deposit, request, and cancel; permissionless progress;
  nontransferability; donation exclusion; and exact beneficiary/controller
  semantics;
- callback snapshots showing mirror-equals-supply at every external callback,
  while request observes physical retirement before the later committed-rights
  burn; completed calls restore both to the independent active-rights ghost;
- exact log order for venue mint/burn, ledger open/record/settle/cancel, outer
  mint/burn, exact delivery, and terminal announcements;
- opt-in traces proving the slot-5 mirror write precedes the slot-2 supply
  write and terminal log on deposit, request, and cancellation;
- exact rollback for revert, malformed, bounded-gas, taxed, surcharged,
  reentrant, wrong-status/finality, short/excess cancellation return,
  token-movement, share-movement, runtime-mutation, replay, and backing
  failures;
- exact remaining-share restoration on cancellation after partial progress,
  with only fulfilled basis classified and returned basis restored;
- physical active-share loss without erasing or blocking separate pending
  progress/cancel recovery, while authenticated views and new issuance/request
  remain closed;
- zero/short/excess terminal receipts classified only at objective settlement,
  permanent native request-ID consumption, exact active-state clearing, direct
  CREATE2 provenance, and both STOP-prefixed stores.

Baseline: **16 passed, 0 failed, 0 skipped** with
`CANCELLABLE_AUTH_ORDER_TRACE=1`.

The unchanged family suite passes **24/24**, including 256 cancellation
conservation fuzz runs. Its cold request/progress/cancel diagnostics remain
512,367/140,439/124,614 gas. The dormant-boundary self-test passes all 279
activation shapes and the live scan remains green. Gas and size are diagnostic
only.

## Mutation result

| Result | Count |
|---|---:|
| Attempted compile-valid mutants | 87 |
| Killed | 87 |
| Survived | 0 |
| Compile/setup errors | 0 |

The bounded set covers mirror and supply omission, duplication, wrong amount,
wrong recipient, reset, physical-total substitution, and instruction/log order;
deposit/request backing; exact venue-share deltas; child/controller asset
boundaries; native opening, replay, pre-state, objective progress, finality,
and cancellation state; pending beneficiary/units/basis/provenance; receipt
direction, measurement, recording, settlement, exact delivery, and progress
indices; cancellation authority, measured remaining-share return, ledger
cancellation, remint and basis restoration order; terminal active-state
clearing; runtime identity; and authenticated-view equality/backing.

Compile and setup failures are errors, never mutation kills. Exact-error
controls pin concrete early boundaries even where a later invariant would also
fail closed.

Raw evidence for the completed run:

`/private/tmp/membrane-cancellable-authenticated-shares-pre.UmLhHd/mutation-results/CancellableAuthenticatedSharesDerivationPre`

The final `results.tsv` and `run-meta.txt` are persisted beside this report.

## Limits

- This is a bounded mutation and scenario proof, not a theorem over arbitrary
  bytecode, storage corruption, or live venue economics.
- Removing slot 5 would shift all later child storage slots, so any production
  edit is fresh-deployment-only and changes runtime codehash, factory bytecode,
  initcode, and CREATE2 addresses.
- Cancellation admission assumes exact par-valued return of remaining venue
  shares. Haircut, penalty, asset-return, partial-return, or mixed-return
  cancellation requires a different immutable profile.
- Funded candidate conformance and permanent request/claim/cancel/status policy
  identity remain activation gates.
- A future active-rights writer requires this proof and campaign to be rerun.
