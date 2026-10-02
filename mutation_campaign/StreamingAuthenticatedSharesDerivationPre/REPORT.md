# Streaming authenticated-share derivation — pre-edit proof

## Verdict

The current stored `StreamingClaim4626.authenticatedInnerShares` mirror is
behaviorally equal to the ERC-20 active-rights supply across deposit, request,
partial progress, and objective terminal settlement. This proof supports a
later fresh-deployment simplification that derives the public authenticated
value from `totalSupply()`. It does **not** authorize an in-place layout change,
and this checkpoint makes no production edit.

The focused oracle starts active rights at zero and changes them only by
measured venue-share deltas. It never initializes or updates its active ghost
from `authenticatedInnerShares()` or `totalSupply()`. Pending shares, native
remaining assets, reserved principal basis, beneficiary, request identity, and
cumulative terminal receipts are tracked separately through `AsyncExitLedger`.

## Frozen inputs

| Artifact | SHA-256 |
|---|---|
| `contracts/vaults/StreamingClaim4626.sol` | `bc9102423be3ce271a45397d7f5efa2c4b361feb91697cccf3c993e145957d54` |
| `test/StreamingAuthenticatedSharesDerivationEquivalence.t.sol` | `7502f6dc3dd4f4ee94557a10c17fd6f4df8a16fcfc1eb70d868547061a9b014f` |
| `scripts/targeted-mut-streaming-authenticated-shares-pre.sh` | `3fc622acd9c45034a93bd234e09e9dadc4a5da2e980a58f13ee6f51ec3b3877a` |
| `foundry.lock` | `0e5b7fec6b1590704f82b90ed84ea31620b37557a21775c31dc42df658d93b0f` |
| `remappings.txt` | `2edab7ad60797238f449afe33573ab97b1c5baa288fca8cc81fc71e62d41be51` |
| `lib/openzeppelin-contracts/contracts` path/content tree | `7feb3e721cc34e9e87e16ae2f006af2deb2cd308f5a250424b95f3b43566c16a` |
| `lib/forge-std/src` path/content tree | `a16b61aa4993541c1d1f4182b5183fdf644dd6fa3b80b736b94ff17fa9bf74a5` |
| normalized child ABI | `5fa9f37b1ce19c311b137cf9d8adaefb88825f445026a6d3dde8b6a18cef5e7c` |
| normalized factory ABI | `a8ea5ce490107448e1788dabafbcb6ba747c8e6d81971eb42aea873ee3df553d` |
| child storage layout | `2c88f9e613d3e32dffa581d1b30b632aa09fe2e8bb8425dfee13bfe627aa4cb9` |

The runner also freezes both Streaming interfaces, the factory,
`AsyncExitLedger` and its interface, the external ERC-4626 venue interface,
`foundry.toml`, and the relevant individual OpenZeppelin sources. It checks
child creation/runtime size at 21,343/12,804 bytes and factory creation/runtime
size at 24,055/23,720 bytes. Complete OpenZeppelin and forge-std source trees
are hashed deterministically over sorted relative paths and contents before
every baseline and mutant. The isolated sandbox copies only the pinned source
graph and focused test, excludes concurrent Forge/Solc processes, and runs one
offline compiler thread.

## Focused proof surface

Sixteen test groups establish:

- the exact raw getter ABI through two complete zero/nonzero/zero cycles in a
  non-1:1 venue where two terminal assets mint one venue share;
- an independently measured active-rights ghost, with separate pending
  shares/assets/basis/beneficiary/request/receipt ghosts across repeated
  partial progress and objective terminal settlement;
- controller-only funding and retirement, nontransferable wrapper rights,
  inert terminal-asset and venue-share donations, and operation-delta
  attribution after preexisting child custody;
- callback snapshots and exact deposit, request, partial-progress, and terminal
  cross-contract event ordering;
- opt-in debug traces showing slot 5 mirror writes precede slot 2 supply writes
  and terminal announcement logs on deposit and request;
- exact rollback for malformed/reverting/short/status/finality/taxed paths,
  including physical venue shares, ticket count/key/epoch, active state, and
  child/controller/venue terminal-token balances;
- a deposit callback that destroys active physical shares after `maxDeposit`
  succeeds but before the post-transfer backing guard;
- pending recovery despite a separate physical loss on remaining active
  shares, with issuance staying closed while backing remains deficient;
- request-time child and controller asset immobility, permanent native request
  consumption, unique local epochs/keys, permissionless progress attribution,
  cancellation-capability absence, and direct CREATE2 factory provenance;
- progress receipt measurement that excludes a preexisting child donation,
  rejects claim-time child balance decrease, and preserves active shares;
- both sides of exact child-to-controller delivery: a child surcharge is caught
  even when the receiver increase is exact, while an offsetting direct venue
  payment cannot hide a taxed short receipt;
- zero and short terminal receipts classified against the separately reserved
  principal basis only at objective finality; and
- venue runtime mutation closes views, deposit, request, and progress.

Baseline: **16 passed, 0 failed, 0 skipped** with
`STREAMING_AUTH_ORDER_TRACE=1`.

The unchanged family suite passes **15/15**. Its cold request and partial
progress diagnostics remain 469,406 and 150,183 gas. The dormant-boundary
self-test passes all 279 activation shapes, and the live scan remains green.
Gas and size are diagnostics only.

## Mutation result

| Result | Count |
|---|---:|
| Attempted compile-valid mutants | 54 |
| Killed | 54 |
| Survived | 0 |
| Compile/setup errors | 0 |

The bounded set covers mirror and supply omission, duplication, wrong amount,
wrong recipient, donated-physical-total substitution, and announcement order;
deposit backing after the transfer callback; exact request retirement,
child/controller immobility, native-open and request-reuse guards, pending
beneficiary/units/basis, provenance keys, and active request facts; progress
identity, status/finality/direction/active-share/objective-progress guards,
measured receipt deltas, receipt recording, progress indexing, settlement and
state clearing, including the external provenance key; both inner exact-send
balance guards; runtime identity on every
boundary; and authenticated-view backing.

The first 49-mutant run killed 47 controls and correctly exposed two missing
regressions: native request-ID reuse and a `maxDeposit` runtime mutation whose
alternate mock lacked a readable balance. Both were repaired before this final
frozen run. A fresh independent refutation then identified the missing terminal
external-key clearing control, which was added before the final 54-mutant run.
Compile or setup failures are errors, never mutation kills.

Five kills are exact early-error or selector controls rather than demonstrations
that the mutant completes an unsafe transition: request backing after the
explicit guard is removed, progress after the child-direction guard is removed,
and deposit/request/progress after runtime-identity guards are removed. The
suite pins their intended fail-closed surface and exact error; the remaining
runtime or arithmetic check still rolls these particular scenarios back.

Raw evidence for the completed run:

`/private/tmp/membrane-streaming-authenticated-shares-pre.sHkCMY/mutation-results/StreamingAuthenticatedSharesDerivationPre`

The final `results.tsv` and `run-meta.txt` are persisted beside this report.

## Limits

- This is a bounded mutation and scenario proof, not a theorem over arbitrary
  bytecode, storage corruption, or live venue economics.
- Removing slot 5 would shift later child storage slots, so any contemplated
  production edit is fresh-deployment-only and changes runtime codehash,
  factory bytecode, initcode, and CREATE2 addresses.
- The proof establishes the current direct factory and mock venue semantics.
  Funded repeated-partial candidate conformance remains an activation gate.
- A future writer outside the measured mint/burn state machine requires this
  proof and campaign to be rerun.
