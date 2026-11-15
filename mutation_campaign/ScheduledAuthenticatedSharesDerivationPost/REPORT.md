# Scheduled authenticated-share derivation — post-edit proof

## Verdict

`ScheduledOneShot4626.authenticatedInnerShares()` now derives the active-rights value directly from `totalSupply()`. The stored mirror, its paired deposit/request writes, and the redundant supply-equality guards are removed. Physical venue-share backing remains an independent requirement, and the request's retired shares, terminal assets, reserved principal basis, and beneficiary remain separate pending rights in `AsyncExitLedger` until objective finality.

The concrete child ABI is unchanged, including the retained `ShareInvariantMismatch` error. Removing the storage word shifts request state from slots 6–10 to slots 5–9, changes child and factory bytecode/codehashes and CREATE2 addresses, and is valid only for fresh deployments.

## Frozen inputs

| Artifact | SHA-256 |
|---|---|
| `contracts/vaults/ScheduledOneShot4626.sol` | `5ad3aa6bc5dcc53acf5abd655eb4e441aaa12bd779ac95ba10995bf2f60c081e` |
| `test/ScheduledAuthenticatedSharesDerivationEquivalence.t.sol` | `58235f0fee61dd6ee199b4d3e41382af99fa213732900ebe3b2a85b55bbbd206` |
| `scripts/targeted-mut-scheduled-authenticated-shares-post.sh` | `6db39d3dc56986fb2e1bcd7f9645ba85e00c07f5fb9e1d3021e131e5eb1f92d9` |
| normalized child ABI | `7751bf32aa27ee168999a4b80fe11410bc8788d0137140d57d50aa138f2176b0` |
| normalized factory ABI | `a8ea5ce490107448e1788dabafbcb6ba747c8e6d81971eb42aea873ee3df553d` |
| normalized child storage layout | `04a63559084526ae66c965a458bafa58ef26a8c79e2d87d998a76e408148274e` |
| `foundry.lock` | `0e5b7fec6b1590704f82b90ed84ea31620b37557a21775c31dc42df658d93b0f` |
| `remappings.txt` | `2edab7ad60797238f449afe33573ab97b1c5baa288fca8cc81fc71e62d41be51` |
| `lib/openzeppelin-contracts/contracts` path/content tree | `7feb3e721cc34e9e87e16ae2f006af2deb2cd308f5a250424b95f3b43566c16a` |
| `lib/forge-std/src` path/content tree | `a16b61aa4993541c1d1f4182b5183fdf644dd6fa3b80b736b94ff17fa9bf74a5` |

The runner also freezes the Scheduled child and venue interfaces, factory, `AsyncExitLedger` and its interface, external venue interface, `foundry.toml`, and the relevant individual OpenZeppelin sources. It hashes the complete OpenZeppelin contracts and forge-std source trees deterministically over sorted relative paths plus contents. The minimal sandbox contains only that exact dependency graph and the focused test, rejects concurrent Forge/Solc processes, and uses one compiler thread with offline dependencies. Compilation or setup failure is an error, never a killed mutant.

## Focused proof surface

Eleven test groups establish:

- exact raw getter ABI and two complete zero/nonzero/zero lifecycles through a non-1:1 venue where two assets mint one share;
- an active-rights ghost updated only by measured venue-share deltas, plus separate pending-share, pending-asset, reserved-basis, ticket, and beneficiary rights that are never initialized or updated from supply or the getter;
- controller-only deposit/request rights, nontransferability, inert terminal-asset and venue-share donations, and operation-delta attribution after donations;
- exact deposit, request, and finalize callback snapshots and cross-contract log ordering, including both terminal-asset transfers before receipt recording;
- opt-in deposit tracing with no terminal slot-5 write, the ERC-20 supply write before the terminal mint log, and request tracing with exactly one direct write to shifted slots 5–9, no slot-10 write, and the supply burn before the terminal burn log and request announcement;
- atomic rollback of physical venue shares, ticket count/key/epoch, active facts, and relevant token balances for malformed, mismatched, short, zero-unlock, controller/child mutation, revert, partial, taxed, status, and finality failures;
- pending recovery despite physical loss of unrelated active shares, with both later deposit and request closed while backing remains deficient;
- exact inner delivery even when a direct venue-to-controller top-up would make only the aggregate controller delta appear correct;
- objective zero/short settlement and exact reserved-basis loss classification;
- permissionless keeper finalization attributed to the caller while assets go only to the controller, unique request epochs and keys, cancellation-capability absence, and direct CREATE2 factory facts; and
- runtime-identity closure for views and every action, including a different runtime that still returns a nonzero `maxDeposit` result.

Baseline: **11 passed, 0 failed, 0 skipped** with `SCHEDULED_AUTH_ORDER_TRACE=1`. The existing Scheduled family also passes **22/22**; its cold request/finalize diagnostics are 459,483/116,114 gas. Child creation/runtime size is 20,759/12,230 bytes, and factory runtime is 23,136 bytes.

## Mutation result

| Result | Count |
|---|---:|
| Attempted compile-valid mutants | 39 |
| Killed | 39 |
| Survived | 0 |
| Compile/setup errors | 0 |

The bounded set covers wrong getter derivations; mint/burn omission, duplication, amounts, recipients, and ordering; reintroduced mirror storage and writes; shifted request layout; exact request deltas, unchanged child/controller assets, nonzero unlock, status matching, pending beneficiary/units/basis, and unique keys; final request identity, status, active-share preservation, exact inner delivery, receipt accounting, settlement, and active-ticket clearing; physical backing; and runtime identity on views, deposit, request, and finalization.

Raw evidence for the completed run:

`/private/tmp/membrane-scheduled-authenticated-shares-post.61FGUb/mutation-results/ScheduledAuthenticatedSharesDerivationPost`

The final `results.tsv` and `run-meta.txt` are persisted beside this report.

## Limits

- This is a bounded mutation and scenario proof, not a theorem over arbitrary bytecode or arbitrary storage corruption.
- Deriving from supply removes the mirror's ability to detect an arbitrary storage write or a future off-invariant mint/burn writer; such a writer requires this proof and campaign to be rerun.
- The slot shift, codehash, initcode, factory bytecode, and CREATE2 changes make the edit fresh-deployment-only.
- The proof covers the current direct factory and mock venue semantics. It does not activate the dormant family or establish a live external venue's economics.
