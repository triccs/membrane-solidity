# Streaming authenticated-share derivation — post-edit proof

## Verdict

`StreamingClaim4626.authenticatedInnerShares()` now derives the exact
nontransferable ERC-20 active-rights supply. The stored mirror, its deposit and
request writes, and the redundant equality checks are removed. Physical venue
share backing remains an independent check, and pending shares, native
remaining assets, reserved principal basis, beneficiary, request identity,
external provenance key, and cumulative receipts remain separate. Native
request identity and remaining work stay child-local; pending accounting stays
ledger-backed.

This is a fresh-deployment-only result. Removing the word shifts later child
storage, changes child and factory bytecode, and changes CREATE2 addresses. It
does not authorize activation, wiring, deployment, or policy changes. The
legacy `ShareInvariantMismatch` error remains declared so the concrete child
ABI is unchanged.

## Frozen inputs

| Artifact | SHA-256 |
|---|---|
| `contracts/vaults/StreamingClaim4626.sol` | `1b4be7a0a0adb3fefd2d767f750ed724923d37edb651e4153b6b55c1bd95daa6` |
| `test/StreamingAuthenticatedSharesDerivationEquivalence.t.sol` | `a158dd4e772275ca575f7557c5bec3c4f198b721ff0a788cc7e891b4981eabf2` |
| `scripts/targeted-mut-streaming-authenticated-shares-post.sh` | `60af7e73b185085663c3aaaa18c272c3c29c02ba7f9ac59883704bc6ff19d7d9` |
| `foundry.lock` | `0e5b7fec6b1590704f82b90ed84ea31620b37557a21775c31dc42df658d93b0f` |
| `remappings.txt` | `2edab7ad60797238f449afe33573ab97b1c5baa288fca8cc81fc71e62d41be51` |
| `lib/openzeppelin-contracts/contracts` path/content tree | `7feb3e721cc34e9e87e16ae2f006af2deb2cd308f5a250424b95f3b43566c16a` |
| `lib/forge-std/src` path/content tree | `a16b61aa4993541c1d1f4182b5183fdf644dd6fa3b80b736b94ff17fa9bf74a5` |
| normalized child ABI | `5fa9f37b1ce19c311b137cf9d8adaefb88825f445026a6d3dde8b6a18cef5e7c` |
| normalized factory ABI | `a8ea5ce490107448e1788dabafbcb6ba747c8e6d81971eb42aea873ee3df553d` |
| child storage layout | `71558faf4ed8f77c0e3eed5e3f64165a5e62be57a8e3efb32fcd3eb7b4db1072` |

The runner also freezes both Streaming interfaces, the factory,
`AsyncExitLedger` and its interface, the external ERC-4626 venue interface,
`foundry.toml`, the relevant OpenZeppelin sources, and exact child/factory
creation and runtime sizes. It deterministically hashes complete OpenZeppelin
and forge-std source trees, rejects concurrent Forge/Solc processes, and runs
one offline compiler thread in an isolated sandbox.

## Focused proof surface

Sixteen trace-enabled groups establish:

- the exact raw getter ABI over two zero/nonzero/zero cycles in a two-assets-per-share venue;
- active rights reconstructed only from measured venue-share deltas, with pending shares/assets/basis/beneficiary/request/key/receipt ghosts kept separate;
- controller-only funding and retirement, nontransferability, inert donations, exact callbacks and cross-contract event ordering, and atomic rollback;
- no removed slot-5 mirror write on deposit, with the ERC-20 supply write before the terminal announcement;
- the shifted request layout, with epoch and active facts written in slots 5–9 and the supply burn before the terminal announcement;
- repeated permissionless partial progress, objective finality, exact external-key and terminal-state clearing, request-ID reuse rejection, and direct CREATE2 provenance;
- physical active-share loss with pending recovery, post-transfer callback-created backing loss, zero/short terminal receipts, exact basis classification, runtime mutation, and exact child-to-controller delivery on both balance sides.

Baseline: **16 passed, 0 failed, 0 skipped** with
`STREAMING_AUTH_ORDER_TRACE=1`. The legacy family passes **15/15**. Stage-5
composition passes **11/11** at 10,000 fuzz runs, provenance passes **30/30**,
and the 279-shape self-test and live dormancy scan pass.

## Mutation result

| Result | Count |
|---|---:|
| Attempted compile-valid mutants | 55 |
| Killed | 55 |
| Survived | 0 |
| Compile/setup errors | 0 |

The bounded set covers derived-getter value sources; mint/burn omission,
duplication, amount, recipient, and announcement order; explicit removed-slot
writes and mirror-word reintroduction; shifted request layout; request deltas,
asset immobility, native-open/reuse, beneficiary, retired units, basis,
provenance, and active facts; progress identity, finality, monotonicity,
active-share preservation, receipt measurement/recording/delivery, indexing,
settlement, and terminal clearing including the external key; backing and
runtime guards on every boundary; and authenticated-view backing.

An initial 55-mutant run killed 54 and exposed one equivalent omission:
removing the explicit terminal `activeRemainingClaim = 0` leaves the same state
because the immediately preceding assignment has already committed the
objectively terminal `afterRemaining == 0`. The final campaign replaces that
invalid omission with a non-equivalent terminal-state corruption mutant. Five
kills pin exact early-error or selector behavior while retained downstream
checks still fail closed. Compile and setup failures are errors, never kills.

Raw evidence for the completed run:

`/private/tmp/membrane-streaming-authenticated-shares-post.5MYt25/mutation-results/StreamingAuthenticatedSharesDerivationPost`

The final `results.tsv` and `run-meta.txt` are persisted beside this report.

## Diagnostics and limits

Child creation/runtime falls from 21,343/12,804 to 21,207/12,668 bytes
(-136/-136). Factory creation/runtime falls from 24,055/23,720 to
23,919/23,584 bytes (-136/-136). Cold request falls from 469,406 to 466,880
gas (-2,526), while partial progress remains 150,183 gas. Gas and size are
diagnostics only.

This is a bounded mutation and scenario proof, not a theorem over arbitrary
bytecode, storage corruption, or live venue economics. Removing the mirror
also removes an independent detector for arbitrary storage corruption and
future off-invariant mint/burn writers. Funded repeated-partial candidate
conformance remains an activation gate.
