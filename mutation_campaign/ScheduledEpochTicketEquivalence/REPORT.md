# Scheduled epoch / ticket-count characterization

Date: 2026-10-15 (America/New_York). Scope: test-only evidence for the conditional
ledger-backed mirror candidate in `docs/CS3-CARRY-PRELIMINARY-SIMPLIFICATION.md:642-659,699-705`.
No production counter, ABI, custody, routing, economic parameter, or activation changes.

## Inputs and mechanism

Canonical source: `002253e976e780f0923abfc9a7369fc77cca34f1`, clean
`fix/carry-drift-gate-status` checkout at
`/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation`.
`ScheduledOneShot4626.requestExit` increments `requestEpoch` immediately before
opening the real child-owned ledger ticket
(`contracts/vaults/ScheduledOneShot4626.sol:322-338`);
`AsyncExitLedger.open` increments `ticketCount`
(`contracts/vaults/AsyncExitLedger.sol:175`). Reverts restore both writes.

The proof uses the actual family factory, terminal and ledger and named imports
of the existing family fixture's `SOSToken`, `SOSVenue`, and `SOSRawDeployer`,
without inheriting its test suite
(`test/ScheduledEpochTicketEquivalence.t.sol:5-34,53-85`).
The isolated Forge root has empty `src`, the exact seven-file production import
closure, and a `lib` symlink to the existing repository libraries. Configuration:
Solc 0.8.28, optimizer enabled / 200 runs, via-IR, Prague, dynamic test linking,
one compilation job, offline mode, default 256 fuzz runs.

| Input | SHA256 / manifest |
|---|---|
| Final proof test | `a4b450376e732fd49877ef195b817e6ac7d69b79ae1d0ffb05dc77fb272cd30d` |
| Original Scheduled source | `5ad3aa6bc5dcc53acf5abd655eb4e441aaa12bd779ac95ba10995bf2f60c081e` |
| Mutated Scheduled source | `844673ed58a93b9d33467bd8c11b446f37242ed56083912a6970063fa986160c` |
| Full baseline input manifest | `/private/tmp/carry-scheduled-epoch-proof/PROOF_INPUT_HASHES.json`, SHA256 `4e875e4236966dcb6a1cfd9b38adf24767f8ad6a477f330d0ed5623fd6ba7892` |
| Canonical source hashes | `/private/tmp/carry-scheduled-epoch-proof/SOURCE_MANIFEST.json` |
| Control comparison | `/private/tmp/carry-scheduled-epoch-mutant/CONTROL_COMPARISON.json` |

The control comparison checks all 52 hashed inputs. Its only delta is the
Scheduled source line in `epoch-plus-two.patch`; proof, fixture, configuration,
and dependency inputs are identical. The control root uses independent copied
files, with no shared output/cache or hardlinks to baseline sources.

## Executed checks

The parent executed each command through
`python3 /private/tmp/run-carry-forge-guarded.py LOG COMMAND`, without additional
`FOUNDRY_*` environment overrides:

```sh
forge test --root /private/tmp/carry-scheduled-epoch-proof --offline -j 1 --match-path test/ScheduledEpochTicketEquivalence.t.sol -vv
forge test --root /private/tmp/carry-scheduled-epoch-proof --offline -j 1 --match-path test/ScheduledEpochTicketEquivalence.t.sol --match-test testFuzz_BoundedLifecycleCountsAndKeys --fuzz-runs 10000 -vv
forge test --root /private/tmp/carry-scheduled-epoch-mutant --offline -j 1 --match-path test/ScheduledEpochTicketEquivalence.t.sol -vv
```

| Check | Observed result | Log SHA256 |
|---|---|---|
| Corrected baseline, nine tests | 9 pass, 0 fail, 0 skipped | `200acdec031f33ff8ed3e26044286f29bce0e7af901cc23d5e85da3c547de22e` |
| Dedicated bounded lifecycle fuzz | 10,000 runs pass, 0 failures/skips; 11.46 s | `bb4ef0878a2fab5c932b45504cd9bb306a28a4375c6b52cafe843eddd032faba` |
| Isolated `epoch += 2` control | 1 pass, 8 fail, 0 skipped; expected exit 1 | `35423cfa2c1f6352b81511b0da487eb23432276f69afd16dd76c6369045ace65` |

Logs respectively: `/private/tmp/carry-scheduled-epoch-corrected-parent.log`,
`/private/tmp/carry-scheduled-epoch-fuzz-10000.log`, and
`/private/tmp/carry-scheduled-epoch-mutant-parent.log`.
Both compiling runs report successful Solc compilation despite nonfatal Solar
preprocessor warnings; the fuzz rerun reused unchanged compilation artifacts.

## What the tests detect

The test asserts `requestEpoch == ledger.ticketCount()` and exact external-key
continuity after repeated delayed completion, malformed/mismatched requests,
ledger-open failure, premature/failed finalization, taxed transfers, active
request rejection, and hostile callback attempts
(`test/ScheduledEpochTicketEquivalence.t.sol:88-175,195-254`).
The bounded fuzz lifecycle samples 1–12 cycles, 1–10e18 units per cycle and
0–90 additional days after maturity. Each cycle also tries premature finalization
(`test/ScheduledEpochTicketEquivalence.t.sol:177-192`).

The nonproduction mutation changes only `++requestEpoch` to `requestEpoch += 2`.
All eight identity-sensitive tests fail with observed `2 != 1`; the independent
ordinary request/settlement viability test still passes with real receipt-balance
and settled-state assertions
(`test/ScheduledEpochTicketEquivalence.t.sol:38-49`). This separates a detector
failure from a universally broken lifecycle. The directly constructed lookalike
also exhibits counter equality on baseline while remaining unauthenticated by
the real factory: equality supplies no factory provenance authority
(`test/ScheduledEpochTicketEquivalence.t.sol:53-85`).

The initial suite exposed a test timing bug rather than a production defect.
Capturing `block.timestamp` before `vm.warp` was optimized so the restore warp
reused the overflow timestamp (trace
`/private/tmp/carry-scheduled-epoch-overflow-trace.log:80,129`). The first expected
ledger revert and rollback assertions already passed. The only correction was
`uint256 originalTime = vm.getBlockTimestamp();` at proof line 115; assertions
and production inputs were preserved.

## Limits

This is Scheduled-family characterization with one deliberate mutation, not a
formal proof or a mutation-campaign kill-rate claim. The fixture supplies venue
behavior; there is no live external ABI/fork conformance evidence. The tests do
not cover every interleaving, counter overflow/reset policy, storage corruption,
ledger replacement, other adapter families, or their immediate-terminal,
partial-finality, re-kick, cancellation and push paths. There is no claim that
those paths belong to Scheduled or need adding to it. Fresh independent review
reported no blocking issue within this characterization scope. Mirror retirement
still requires a separately reviewed implementation and its affected gates;
these results supply no retirement or activation authorization.
