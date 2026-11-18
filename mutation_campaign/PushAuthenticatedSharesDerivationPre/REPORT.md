# Push authenticated-share derivation — pre-edit proof

## Verdict

The current stored `PushStreaming4626.authenticatedInnerShares` mirror is
behaviorally equal to the ERC-20 active-rights supply across deposit, request,
immediate payment, repeated permissionless checkpoints, and objective terminal
settlement. This proof supports a later fresh-deployment simplification that
derives the public authenticated value from `totalSupply()`. It does **not**
authorize an in-place storage-layout change, and this checkpoint makes no
production edit.

The focused oracle starts active rights at zero and changes them only by
measured venue-share deltas. It never initializes or updates its active ghost
from `authenticatedInnerShares()` or `totalSupply()`. Pending retired shares,
reserved principal basis, beneficiary, native work root and ID, remaining
units, cumulative paid, and authenticated receipts are tracked separately
through `AsyncExitLedger` and the child state.
Initial pending remaining work and cumulative paid come from venue status,
while immediate and checkpoint receipts come from measured controller-balance
increases; child returns and getters are assertions against those independent
values rather than ghost inputs.

## Frozen inputs

| Artifact | SHA-256 |
|---|---|
| `contracts/vaults/PushStreaming4626.sol` | `1bf7b00cc669aba31cb43a01cc2879dda0762a496597d16351f873ee35246197` |
| `test/PushAuthenticatedSharesDerivationEquivalence.t.sol` | `0004030d4dced106115cd38991bde2e05c764bb09874da51964ebc3bf9eccfed` |
| `scripts/targeted-mut-push-authenticated-shares-pre.sh` | `0790c03bd9b43ae7a5f07c4ff7c373bf0c317c16b73306aed71eb342a1844bf1` |
| `foundry.lock` | `0e5b7fec6b1590704f82b90ed84ea31620b37557a21775c31dc42df658d93b0f` |
| `remappings.txt` | `2edab7ad60797238f449afe33573ab97b1c5baa288fca8cc81fc71e62d41be51` |
| `lib/openzeppelin-contracts/contracts` path/content tree | `7feb3e721cc34e9e87e16ae2f006af2deb2cd308f5a250424b95f3b43566c16a` |
| `lib/forge-std/src` path/content tree | `a16b61aa4993541c1d1f4182b5183fdf644dd6fa3b80b736b94ff17fa9bf74a5` |
| normalized child ABI | `d4741f24687cdfbad81ada30ec06a0660dd7d6a43a291b4f083219fe4a6d6430` |
| normalized factory ABI | `5a6edee3a2f08026782881023f9ac18a6a86237a69681a2377899cf3ec62d909` |
| child storage layout | `3ceda513d57f0f39d5e634264bad8ff59c7c9f69e0a712541342e77888995f1b` |

The runner also freezes the Push child and venue interfaces, factory,
`AsyncExitLedger` and its interface, external ERC-4626 venue interface,
`foundry.toml`, and the relevant individual OpenZeppelin sources. It checks
child creation/runtime size at 22,279/13,658 bytes and factory creation/runtime
size at 26,795/3,496 bytes. Complete OpenZeppelin and forge-std source trees
are hashed deterministically over sorted relative paths and contents before
every baseline and mutant. The isolated sandbox copies only the pinned source
graph and focused test, excludes concurrent Forge/Solc processes, and runs one
offline compiler thread.

The focused factory proof additionally checks the two immutable init-code
stores byte for byte through their recorded codehashes and lengths, proves both
runtimes begin with the non-executable STOP prefix, and proves their payload
lengths and reconstructed hash equal the exact child creation code.

## Focused proof surface

Sixteen test groups establish:

- the exact raw getter ABI through repeated zero/nonzero/zero cycles in a
  non-1:1 venue where two terminal assets mint one venue share;
- an independently measured active-rights ghost, with separate pending
  shares/basis/beneficiary/work-root/native-ID/remaining/cumulative-paid and
  receipt ghosts through immediate, partial, zero-pay, and terminal progress;
- controller-only deposit and request, permissionless checkpointing,
  nontransferable wrapper rights, and exclusion of raw terminal-asset and
  venue-share donations from authenticated receipts and active rights;
- callback snapshots proving mirror-equals-supply at each venue callback, while
  the request callback observes physical retirement before the later
  committed-rights burn; completed calls restore equality with the independently
  measured active-rights ghost, and logs prove exact deposit, request,
  immediate-terminal settlement, checkpoint, delivery, and announcement order;
- opt-in debug traces showing slot 5 mirror writes precede slot 2 supply writes,
  the terminal ERC-20 `Transfer`, and the terminal announcement on deposit and
  request;
- exact rollback for reverting, malformed, gas-exhausting, zero-ID, short-share,
  controller-mutation, contradictory-status, increasing-remaining,
  decreasing-counter, taxed, surcharged, and reentrant paths;
- a deposit callback that destroys active venue shares after `maxDeposit`
  succeeds but before the post-transfer backing guard;
- request-time counter/physical-receipt disagreement despite sufficient inert
  child custody, so the specific physical-receipt guard is independently
  observed;
- permanent native request-ID consumption, domain-separated work-root
  provenance, exact pending beneficiary/units/basis, cancellation absence,
  direct CREATE2 provenance, and STOP-prefixed factory init-code storage;
- physical active-share loss without erasing or blocking a separate pending
  recovery, while authenticated views and new issuance stay closed;
- immediate partial and immediate terminal requests, repeated checkpoints,
  receipt/state indices, inert custody updates, objective zero-pay remaining
  reduction, terminal settlement, and exact active-state clearing;
- exact controller delivery, preservation of active venue shares during token
  callbacks, and zero/short/excess receipts classified against reserved basis
  only at objective terminal state; and
- venue runtime mutation closing views, deposit, request, and checkpoint.

Baseline: **16 passed, 0 failed, 0 skipped** with
`PUSH_AUTH_ORDER_TRACE=1`.

The unchanged family suite passes **21/21**, including 256 native-unit terminal
conservation fuzz runs. Its cold request and checkpoint diagnostics remain
512,576 and 130,982 gas. The dormant-boundary self-test passes all 279
activation shapes, and the live scan remains green. Gas and size are
diagnostics only.

## Mutation result

| Result | Count |
|---|---:|
| Attempted compile-valid mutants | 70 |
| Killed | 70 |
| Survived | 0 |
| Compile/setup errors | 0 |

The bounded set covers mirror and supply omission, duplication, wrong amount,
wrong recipient, donated-physical-total substitution, and announcement order;
deposit backing after the transfer callback; exact request retirement,
controller immobility, native-ID validity/replay, terminal/remaining relations,
counter-authoritative receipt attribution, physical receipt, inert custody,
pending beneficiary/units/basis/provenance, settlement, indices, and active
facts, including immediate-terminal settlement before delivery; checkpoint
monotonicity, finality, objective progress, physical custody,
receipt recording, state/receipt indices, inert custody, settlement, exact
active-state clearing, and exact delivery; preservation of active venue shares
during request and checkpoint delivery; runtime identity on every transition;
and authenticated-view backing.

Compile and setup failures are errors, never mutation kills. The final stale
checkpoint-inert mutant retains a compile-valid reference to `nextInert`; a
plain deleted assignment changed via-IR stack allocation and did not compile.
Several runtime/backing controls pin exact early-error or selector behavior:
after those explicit guards are removed, another retained invariant may still
fail closed later. They are evidence for the concrete error boundary, not a
claim that every removed guard permits an unsafe transition.

Raw evidence for the completed run:

`/private/tmp/membrane-push-authenticated-shares-pre.ZQ3pBa/mutation-results/PushAuthenticatedSharesDerivationPre`

The final `results.tsv` and `run-meta.txt` are persisted beside this report.

## Limits

- This is a bounded mutation and scenario proof, not a theorem over arbitrary
  bytecode, storage corruption, or live venue economics.
- Removing slot 5 would shift all later child storage slots, so any contemplated
  production edit is fresh-deployment-only and changes runtime codehash,
  factory bytecode, initcode, and CREATE2 addresses.
- The venue cumulative-paid counter is the receipt authority. A dishonest
  counter that is underfunded at first but later covered by unrelated donated
  custody is a venue-trust boundary, not an authenticated-share mirror issue.
- The proof establishes the current direct factory and mock venue semantics.
  Funded candidate conformance and permanent counter/payment-policy identity
  remain activation gates.
- A future writer outside the measured mint/burn state machine requires this
  proof and campaign to be rerun.
