# Intermediate authenticated-share derivation — pre-edit proof

## Verdict

The current stored `IntermediateSettlement4626.authenticatedInnerShares`
mirror is behaviorally equal to the ERC-20 active-rights supply across deposit,
native exit request, partial and terminal intermediate claims, aggregate
conversion, and terminal settlement. This proof supports isolated measurement
of a later fresh-deployment simplification that derives the authenticated value
from `totalSupply()`. It makes no production edit and does not authorize an
in-place storage-layout change.

The focused oracle starts active rights at zero and changes them only by
measured non-1:1 venue-share deltas. It never initializes or updates its active
ghost from the mirror getter or ERC-20 supply. Pending retired shares, reserved
principal basis, beneficiary, native request identity, external key, remaining
native work, intermediate receipts and custody, conversion input/output,
terminal delivery, and progress are tracked separately. Venue status, measured
controller/child balances, and measured physical venue shares are oracle
inputs; child returns and getters are assertions against those independent
values.

## Frozen inputs

| Artifact | SHA-256 |
|---|---|
| `contracts/vaults/IntermediateSettlement4626.sol` | `effa42c2592042170f901ea97e792d3b5ee383efd8af667826270f9d637c5476` |
| `test/IntermediateAuthenticatedSharesDerivationEquivalence.t.sol` | `fbd7b248c7a04e35b78f1ba7ec897be2cf9352594b216a622dc0183a0ffb3909` |
| `scripts/targeted-mut-intermediate-authenticated-shares-pre.sh` | `b963c756fbff1ce27c53e389a6eb8c1321758e4de7024603bed52b90fce90b51` |
| `foundry.lock` | `0e5b7fec6b1590704f82b90ed84ea31620b37557a21775c31dc42df658d93b0f` |
| `remappings.txt` | `2edab7ad60797238f449afe33573ab97b1c5baa288fca8cc81fc71e62d41be51` |
| `lib/openzeppelin-contracts/contracts` path/content tree | `7feb3e721cc34e9e87e16ae2f006af2deb2cd308f5a250424b95f3b43566c16a` |
| `lib/forge-std/src` path/content tree | `a16b61aa4993541c1d1f4182b5183fdf644dd6fa3b80b736b94ff17fa9bf74a5` |
| normalized child ABI | `bfd66120821d10078077d500ace2588c3e1589ccc659f53cb3fb02bf518bf2d1` |
| normalized factory ABI | `41bb4da752bbffa925ce4f60eb18a2282d4df3185bcee9d0131b4c139d108d52` |
| child storage layout | `d2ead34cef3db9b807f4f5c95a628822c547039ef863b259b9932c70301a108a` |

The runner also freezes the Intermediate child, venue, converter, async-ledger,
and external ERC-4626 interfaces; factory; `AsyncExitLedger`; `foundry.toml`;
and the relevant individual OpenZeppelin sources. It checks child
creation/runtime size at 26,303/17,077 bytes and factory creation/runtime size
at 30,868/3,545 bytes. The full OpenZeppelin and forge-std source trees are
hashed deterministically over sorted relative paths and contents before every
baseline and mutant. The isolated sandbox copies only the pinned source graph
and focused test, rejects concurrent Forge/Solc processes, and runs one offline
compiler thread.

The factory proof checks both immutable init-code stores byte for byte through
their recorded codehashes and lengths, proves both runtimes begin with the
non-executable STOP prefix, and proves the reconstructed payload is the exact
child creation code.

## Focused proof surface

Twenty-six test groups establish:

- the raw getter ABI through repeated zero/nonzero/request/claim/conversion
  cycles in a non-1:1 venue;
- an independently measured active-rights ghost with separate pending shares,
  basis, beneficiary, native request/key/remaining work, intermediate custody,
  conversion amounts, terminal delivery, and progress;
- controller-only deposit/request, nontransferability, donation exclusion,
  exact retirement, one live request, and permanent native-request replay
  protection;
- callback snapshots showing mirror-equals-supply at every external callback,
  while request observes physical venue-share retirement before the adjacent
  committed-rights pair; completed calls restore both to the independent ghost;
- exact event and instruction order for deposit, request, ordinary claim,
  terminal zero-receipt claim, conversion, delivery, ledger settlement, and
  active-state clearing;
- partial claims, native finality, intermediate custody, one exact aggregate
  conversion, zero-intermediate and zero-terminal objective loss progress, and
  exact settlement once;
- exact rollback for revert, malformed, bounded-gas, taxed, surcharged,
  reentrant, wrong-status/finality, token/share movement, runtime mutation,
  replay, backing, converter return, allowance, and consumption failures;
- active NAV and live deposit pricing that exclude pending reserve while
  preserving independent active backing and recovery;
- direct CREATE2 provenance, registered-family binding, lookalike rejection,
  normalized ABI/storage layout, bytecode/initcode limits, both STOP-prefixed
  stores, and exact creation-code reconstruction.

Parent baseline: **26 passed, 0 failed, 0 skipped**, including two 256-run fuzz
properties, with `INTERMEDIATE_AUTH_ORDER_TRACE=1`.

Parent composition evidence also passes:

- Intermediate family: **21/21**, including both 256-run fuzz properties;
- native-terminal derivation: **9/9**;
- Stage-5 composition: **11/11**, including four 10,000-run fuzz properties;
- Stage-5 provenance manifest: **30/30**;
- dormant-boundary self-test: **279 activation shapes**, plus a clean live
  production scan.

Gas and size are diagnostic only and never override correctness.

## Mutation result

| Result | Count |
|---|---:|
| Attempted compile-valid mutants | 98 |
| Killed | 98 |
| Survived | 0 |
| Compile/setup errors | 0 |

The bounded set covers mirror and supply omission, duplication, wrong amount,
wrong recipient, reset, physical-total substitution, and instruction/log order;
deposit/request backing and exact venue-share deltas; native opening, replay,
remaining-work, progress, and finality; pending beneficiary/units/basis/key;
intermediate receipt attribution and custody; converter binding, runtime,
allowance, exact input/output and return; controller delivery; terminal ledger
settlement and active-state clearing; runtime identity; and authenticated-view
equality/backing.

Compile and setup failures are errors, never mutation kills. Exact-order
controls pin concrete callback-visible and announcement boundaries even where a
later invariant would also fail closed.

Fresh review found that the first 98/98 run's
`claim_zero_receipt_announce_before_settle` control removed the ordinary claim
event and therefore failed before reaching its stated zero-receipt witness.
That run at
`/private/tmp/membrane-intermediate-authenticated-shares-pre.lfEz3k/mutation-results/IntermediateAuthenticatedSharesDerivationPre`
is superseded. The control now preserves ordinary claim announcements and
moves only the terminal zero-receipt announcement before settlement. In the
final run it compiles, passes the ordinary claim path, and fails the zero-receipt
trace because the last remaining-slot clear occurs after the announcement.
Independent re-review found no remaining blocker.

Two earlier diagnostics are also superseded and are not completion evidence:

- `/private/tmp/membrane-intermediate-authenticated-shares-pre.PsKpPT`:
  63 killed, 27 survivors, 8 setup errors;
- `/private/tmp/membrane-intermediate-authenticated-shares-pre.WKHm3M`:
  96 killed, 1 survivor, 0 errors.

Raw evidence for the completed run:

`/private/tmp/membrane-intermediate-authenticated-shares-pre.Lyi9Cf/mutation-results/IntermediateAuthenticatedSharesDerivationPre`

The final `results.tsv` and `run-meta.txt` are persisted beside this report and
are byte-identical to the raw evidence. Their SHA-256 values are respectively
`856cb58ade02a2033463711adb5a2f779395a53ddf557ed98d1b629f1eac3d08`
and `e5eaa2c3363a290a12ed93da7d3515479b27ed2dde93d109e4f6aefa73f841ea`.

## Equivalent controls

`settle_remaining_not_cleared` and `settle_outstanding_not_cleared` remain
reviewable but excluded from the counted controls. Every reachable
`_settleAndClear` entry already has both fields at zero. Removing either
redundant assignment changes no callback-visible or completed state, return,
log, or revert. Exact diffs and the path proof are in
`equivalent-mutants/RATIONALE.md`.

## Limits

- This is a bounded mutation and scenario proof, not a theorem over arbitrary
  bytecode, storage corruption, or live venue/converter economics.
- Removing the mirror shifts later child storage slots, so any production edit
  is fresh-deployment-only and changes runtime codehash, factory bytecode,
  initcode, and CREATE2 addresses.
- The admitted Intermediate profile trusts immutable venue status semantics and
  a fixed-policy converter. Dishonest, mutable-policy, or upgradeable venues and
  converters remain outside this proof.
- Candidate measurement must preserve exact physical-backing, native-delta,
  callback, settlement, provenance, and rollback behavior. This report does not
  authorize activation or production wiring.
- A future active-rights writer requires this proof and campaign to be rerun.
