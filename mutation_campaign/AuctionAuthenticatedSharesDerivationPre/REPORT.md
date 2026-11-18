# Auction authenticated-share derivation — pre-edit proof

## Verdict

The current stored `AuctionStreaming4626.authenticatedInnerShares` mirror is
behaviorally equal to the ERC-20 active-rights supply across deposit, start,
permissionless partial and terminal checkpoint, and re-kick. This proof supports
a later fresh-deployment simplification that derives the public authenticated
value from `totalSupply()`. It makes no production edit and does not authorize
an in-place storage-layout change.

The focused oracle starts active rights at zero and changes them only by
measured venue-share deltas. It never initializes or updates its active ghost
from the mirror getter or ERC-20 supply. Pending retired shares, reserved
principal basis, beneficiary, work root, current attempt, remaining units,
cumulative paid, receipts, deadline, indices, and attempt history are tracked
separately. Venue status, attempt state, measured controller/child balances,
and measured physical venue shares are oracle inputs; child returns and getters
are assertions against those independent values.

## Frozen inputs

| Artifact | SHA-256 |
|---|---|
| `contracts/vaults/AuctionStreaming4626.sol` | `1399e68ded46443745ad932dfc8d13bc9f7b7ffbfa2b4720d48981ea5a2e5183` |
| `test/AuctionAuthenticatedSharesDerivationEquivalence.t.sol` | `160026d6808ede6f45352e86ce19275de1f67a0ced41d0f5220c08b1eaef1228` |
| `scripts/targeted-mut-auction-authenticated-shares-pre.sh` | `45c497f4941ebb03fe198ccea126fde309b860e2b8f96d66e3112f33a11ef967` |
| `foundry.lock` | `0e5b7fec6b1590704f82b90ed84ea31620b37557a21775c31dc42df658d93b0f` |
| `remappings.txt` | `2edab7ad60797238f449afe33573ab97b1c5baa288fca8cc81fc71e62d41be51` |
| `lib/openzeppelin-contracts/contracts` path/content tree | `7feb3e721cc34e9e87e16ae2f006af2deb2cd308f5a250424b95f3b43566c16a` |
| `lib/forge-std/src` path/content tree | `a16b61aa4993541c1d1f4182b5183fdf644dd6fa3b80b736b94ff17fa9bf74a5` |
| normalized child ABI | `a2675f553bb6cd1e2ec4b788af3c7f76beb61c2ce88f2934d474dd9d77fbf346` |
| normalized factory ABI | `5a6edee3a2f08026782881023f9ac18a6a86237a69681a2377899cf3ec62d909` |
| child storage layout | `e72bb2786e5d25cda28a0697e06e4cc25ed5b2f497174235d9adc866102bb580` |

The runner also freezes the Auction child and venue interfaces, factory,
`AsyncExitLedger` and its interface, the external ERC-4626 venue interface,
`foundry.toml`, and the relevant individual OpenZeppelin sources. It checks
child creation/runtime size at 25,325/16,687 bytes and factory creation/runtime
size at 29,841/3,496 bytes. The full OpenZeppelin and forge-std source trees are
hashed deterministically over sorted relative paths and contents before every
baseline and mutant. The isolated sandbox copies only the pinned source graph
and focused test, excludes concurrent Forge/Solc processes, and runs one
offline compiler thread.

The factory proof checks both immutable init-code stores byte for byte through
their recorded codehashes and lengths, proves both runtimes begin with the
non-executable STOP prefix, and proves the reconstructed payload is the exact
child creation code.

## Focused proof surface

Thirty-four test groups establish:

- the raw getter ABI through repeated zero/nonzero/start/terminal cycles in a
  non-1:1 venue where two terminal assets mint one venue share;
- an independently measured active-rights ghost with separate pending shares,
  basis, beneficiary, work-root, current-attempt, remaining, cumulative-paid,
  receipt, deadline, index, and attempt-history accounting;
- controller-only deposit/start, nontransferability through `transfer`,
  `transferFrom`, and `approve`, donation exclusion, and exact
  beneficiary/controller semantics; source inspection separately confirms that
  checkpoint/re-kick have no caller gate, while the focused lifecycle tests
  exercise both permissionless entry points;
- callback snapshots showing mirror-equals-supply at every external callback,
  while deposit/start observe physical mint/retirement before the adjacent
  committed-rights pair; completed calls restore both to the independent ghost;
- exact log order for venue mint/burn, ledger open/settle/re-kick, outer
  mint/burn, exact delivery, and terminal announcements. Trace checks further
  pin start replay/active/settlement state before `ExitStarted`, terminal
  checkpoint settlement and clearing before delivery/`ExitCheckpointed`, and
  re-kick replay/active state after the ledger update but before
  `ExitRekicked`;
- opt-in traces proving the slot-5 mirror write precedes the slot-2 supply write
  and terminal log on deposit/start, while checkpoint/re-kick write neither;
- exact rollback for revert, malformed, bounded-gas, taxed, surcharged,
  reentrant, wrong-status/finality, counter/physical disagreement, token/share
  movement, runtime mutation, replay, and backing failures;
- immediate, partial, terminal, zero-payment, and donation-excess progress,
  with settlement only at objective terminal/zero-remaining state;
- re-kick deadline, exact pre/post state, old-attempt retirement, fresh-ID
  activation, value neutrality, durable ledger key, and attempt history;
- physical active-share loss without erasing or blocking separate pending
  recovery, while authenticated views and new issuance/start remain closed;
- permanent work-root/attempt reuse barriers, exact state/receipt/attempt
  indices, active-state clearing, direct CREATE2 provenance including rejection
  of an unregistered direct-construction lookalike, and both STOP-prefixed
  stores.

Baseline: **34 passed, 0 failed, 0 skipped**, including 256 fuzz runs, with
`AUCTION_AUTH_ORDER_TRACE=1`.

The unchanged family suite passes **22/22**, including 256 fuzz runs. The
dormant-boundary self-test and live scan remain green. Gas and size are
diagnostic only.

## Mutation result

| Result | Count |
|---|---:|
| Attempted compile-valid mutants | 110 |
| Killed | 110 |
| Survived | 0 |
| Compile/setup errors | 0 |

The bounded set covers mirror and supply omission, duplication, wrong amount,
wrong recipient, reset, physical-total substitution, and instruction/log order;
deposit/start backing and exact venue-share deltas; native blank/opening,
root/attempt replay, status, attempt-state, deadline, objective progress,
finality, and value-neutral re-kick; pending beneficiary/units/basis/provenance;
counter-versus-physical receipt authority, recording, settlement, exact
delivery, inert custody, and indices; terminal active-state clearing; start,
terminal-checkpoint, and re-kick announcement boundaries; runtime identity; and
authenticated-view equality/backing.

Compile and setup failures are errors, never mutation kills. Exact-error
controls pin concrete early boundaries even where a later invariant would also
fail closed.

A superseded 106/106 pass excluded the early controller-balance guard after
native `start` as apparently equivalent to the later exact receiver-increase
guard. Fresh review refuted that classification: with nonzero immediate receipt
and one unit of direct controller drift, the early guard reports
`InvalidTerminalAssetDelta(0, 1)`, while deleting it reaches the later guard
with different exact arguments. The focused fixture now pins that distinction
and the restored control is killed. Its earlier green diff/log remain under
`superseded-review/` as audit history rather than equivalent-mutant evidence.
The complete superseded 106/106 run remains at
`/private/tmp/membrane-auction-authenticated-shares-pre.oFpWWX/mutation-results/AuctionAuthenticatedSharesDerivationPre`.
An intermediate 107/107 pass at
`/private/tmp/membrane-auction-authenticated-shares-pre.PsMU56/mutation-results/AuctionAuthenticatedSharesDerivationPre`
was then superseded by the three added announcement-order controls. The first
expanded 110/110 pass at
`/private/tmp/membrane-auction-authenticated-shares-pre.rLT1V6/mutation-results/AuctionAuthenticatedSharesDerivationPre`
was in turn superseded when the positive immediate-terminal start assertion was
tightened to pin outer burn, ledger settlement, controller delivery, and
`ExitStarted`. The final consistency run remains 110/110.

Raw evidence for the completed run:

`/private/tmp/membrane-auction-authenticated-shares-pre.oVqN9a/mutation-results/AuctionAuthenticatedSharesDerivationPre`

The final `results.tsv` and `run-meta.txt` are persisted beside this report.

## Limits

- This is a bounded mutation and scenario proof, not a theorem over arbitrary
  bytecode, storage corruption, or live venue economics.
- Removing slot 5 would shift all later child storage slots, so any production
  edit is fresh-deployment-only and changes runtime codehash, factory bytecode,
  initcode, and CREATE2 addresses.
- The admitted auction profile trusts an immutable venue's cumulative-paid,
  remaining-work, terminal, attempt-state, and deadline policy. A dishonest or
  upgradeable venue remains outside this mirror proof.
- Funded candidate conformance and permanent start/re-kick/status/attempt-state
  policy identity remain activation gates.
- A future active-rights writer requires this proof and campaign to be rerun.
