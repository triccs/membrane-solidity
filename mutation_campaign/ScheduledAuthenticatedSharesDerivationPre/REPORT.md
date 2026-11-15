# Scheduled authenticated-share derivation — pre-edit proof

## Verdict

The current stored `ScheduledOneShot4626.authenticatedInnerShares` mirror is behaviorally equal to the ERC-20 active-rights supply across the supported deposit/request/finalize state machine. The proof supports a later fresh-deployment simplification that derives the public authenticated value from `totalSupply()`. It does **not** authorize an in-place storage-layout upgrade, and this checkpoint makes no production edit.

The focused proof reconstructs active rights from measured venue-share deltas. It never initializes or updates its ghost from `authenticatedInnerShares()` or `totalSupply()`. Retired request rights, expected terminal assets, and reserved principal basis are tracked as separate pending ghosts through `AsyncExitLedger` until objective venue finality.

## Frozen inputs

| Artifact | SHA-256 |
|---|---|
| `contracts/vaults/ScheduledOneShot4626.sol` | `2a062524f06a4378c59817ef8c4a2c6c4fb7ea01040fbbd574b23ba26e973751` |
| `test/ScheduledAuthenticatedSharesDerivationEquivalence.t.sol` | `ef5867e5316107e25bb2a01ce15742ad2a120e267522b500483e0c8d8393a2c7` |
| `scripts/targeted-mut-scheduled-authenticated-shares-pre.sh` | `68b2c001d5a37a77d73dfd2053bf4468ab3644ea6617f4b1f3a8a19467ed3f05` |
| `foundry.lock` | `0e5b7fec6b1590704f82b90ed84ea31620b37557a21775c31dc42df658d93b0f` |
| `remappings.txt` | `2edab7ad60797238f449afe33573ab97b1c5baa288fca8cc81fc71e62d41be51` |
| `lib/openzeppelin-contracts/contracts` path/content tree | `7feb3e721cc34e9e87e16ae2f006af2deb2cd308f5a250424b95f3b43566c16a` |
| `lib/forge-std/src` path/content tree | `a16b61aa4993541c1d1f4182b5183fdf644dd6fa3b80b736b94ff17fa9bf74a5` |

The runner also freezes the Scheduled child and venue interfaces, the factory, `AsyncExitLedger` and its interface, `foundry.toml`, relevant individual OpenZeppelin sources, and normalized child/factory ABIs. The complete OpenZeppelin contracts and forge-std source trees are hashed deterministically over sorted relative paths plus file contents before every baseline and mutant. The sandbox copies only the exact Scheduled/ledger dependency graph and the focused test, symlinks those hash-pinned library trees, excludes concurrent Forge/Solc processes, and runs `FOUNDRY_JOBS=1 forge test --offline --threads 1`.

## Focused proof surface

Ten test groups establish:

- exact raw getter ABI across two complete zero/nonzero/zero request cycles;
- a non-1:1 venue where two terminal assets mint one venue share;
- an independently measured active-rights ghost plus separate pending shares, assets, and reserved-basis ghosts;
- controller-only funding and retirement, non-transferable wrapper rights, inert terminal-asset and venue-share donations, and operation-delta attribution after a donation;
- callback snapshots plus exact cross-contract event ordering for deposit, request, both finalize asset transfers, receipt recording, settlement, and finalization;
- opt-in debug traces showing slot 5 mirror writes precede slot 2 supply writes, which precede the terminal announcement log on deposit and request;
- atomic rollback of physical shares, ticket count/key/epoch, and relevant child/controller/venue asset balances for malformed/mismatched/short-retire/zero-unlock and child/controller-mutation requests, plus reverting/malformed/partial/status-mutated/taxed finalization paths;
- pending recovery despite a separate physical loss on remaining active shares, including a closed deposit path while backing remains deficient;
- inner exact-send enforcement even when a direct venue-to-controller top-up makes the outer aggregate controller delta appear correct;
- objective zero/short receipt settlement with reserved-basis loss classification, permissionless finalization attributed to the keeper while paying only the controller, unique request epochs/keys, direct CREATE2 factory provenance, lookalike rejection, and deliberate absence of cancellation capability.

Baseline: **10 passed, 0 failed, 0 skipped** with `SCHEDULED_AUTH_ORDER_TRACE=1`.

## Mutation result

| Result | Count |
|---|---:|
| Attempted compile-valid mutants | 37 |
| Killed | 37 |
| Survived | 0 |
| Compile/setup errors | 0 |

The bounded set covers mirror and outer-supply omission, duplication, wrong amounts, wrong recipients, physical-total substitution, and commit ordering; exact request share retirement, child and controller terminal-asset immobility, native-open/status matching, pending beneficiary/units/reserved basis, and key uniqueness; finalize request identity, objective finality, active-share preservation, inner exact receiver delivery, receipt recording, settlement, active-ticket clearing, and deficient-backing rejection.

The aggregate controller-delta check is not a substitute for `_sendExact`'s receiver-increase check. The focused offset-tax case has the venue pay one unit directly to the controller before a taxed child-to-controller transfer: the aggregate delta matches while the inner transfer is short, and the inner guard rejects it.

Raw evidence for the completed run:

`/private/tmp/membrane-scheduled-authenticated-shares-pre.VPeql5/mutation-results/ScheduledAuthenticatedSharesDerivationPre`

The final `results.tsv` and `run-meta.txt` are also persisted beside this report so the summary survives temporary-directory cleanup.

## Limits

- This is a bounded mutation and scenario proof, not a theorem over arbitrary bytecode or arbitrary storage corruption.
- Removing slot 5 shifts later child storage slots, so the contemplated production edit is fresh-deployment-only.
- The proof establishes the current direct factory and mock venue semantics. It does not claim live venue economic behavior or fork coverage.
- A future writer that bypasses the measured mint/burn state machine would require this proof and campaign to be rerun.
