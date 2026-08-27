# Cadence — how often each sensory loop runs

Two loops, two clocks. Only one is automatic today.

```
proprioception (code graph)   post-commit hook → ~9s regen      AUTOMATIC, every commit
game loop (world + suites)    ./scheduled-run.sh                MANUAL — needs a schedule
```

The asymmetry is deliberate: regenerating the graph is cheap, side-effect-free,
and stale-is-worse-than-nothing, so it rides every commit. The game loop boots a
chain, deploys the protocol, and executes transactions — expensive enough that
running it on every commit would be waste, and slow enough that it must not sit
in the commit path.

## What to schedule, and why that cadence

`scheduled-run.sh` is the unit. Recommended:

| Trigger | Cadence | Rationale |
|---|---|---|
| **Contract change merged to master** | per-merge | The corpus exists to catch protocol regressions; a merge is the only event that can create one. This is the highest-value trigger by far. |
| **Nightly** | 1×/day, off-hours | Catches drift from dependency/tooling changes and non-contract causes (deploy script, oracle wiring). Off-hours matters — see contention below. |
| **Before a release/audit handoff** | on demand | Full corpus + a fresh `DIAGNOSES.md` pass. |
| Every commit | ✗ don't | Minutes of compute per commit, and pre-merge branches are expected to be red. |

Exit codes make it schedulable: `0` green, `1` reproducible failure (the signal
worth interrupting a human for), `2` infrastructure failure (sensor fault — do
NOT page anyone about protocol correctness; the instrument broke).

## Wiring options, cheapest first

1. **Git hook (local, zero infra).** A `post-merge` hook that fires only when
   `contracts/` changed:
   ```sh
   git diff --name-only HEAD@{1} HEAD | grep -q '^contracts/' && \
     tools/sensory/scheduled-run.sh &
   ```
   Backgrounded so merges stay fast. Same pattern as the existing post-commit
   graph hook (`install-hook.sh`).
2. **CI job.** The repo already has `.github/workflows/foundry.yml`. A separate
   workflow gated on `paths: contracts/**` can run the same script — it needs
   node 23 + anvil, both already available to Foundry actions. Keep it a
   *reporting* job, not a merge gate: sensory findings are interpreted, and the
   deterministic suite is what gates (SKILL.md §3 jurisdiction rule). The
   hypotheses that have been ratcheted into Foundry tests gate via the normal
   test job.
3. **Scheduled agent.** A cron-style routine that runs the script and, on exit
   1, opens a task with the failing suites and the `DIAGNOSES.md` conventions.
   This is the version that closes the loop without a human in it.

## Contention warning (learned the hard way)

This repo compiles with `via_ir`; a full build is memory- and disk-hungry. Two
concurrent Foundry builds on one machine will starve each other, and a starved
`forge script` deploy fails in a way that is **indistinguishable from a protocol
bug** at the observation layer — the world simply never comes up.

Mitigations, in order:
- Schedule off-hours / avoid overlapping with interactive sessions.
- `SKIP_REGEN=1` when the graph is already fresh (the hook keeps it fresh).
- The script exits `2` rather than `1` on world-boot failure precisely so this
  class never gets misread as a finding. If you see exit 2, check disk, check
  for a stale anvil on `:8546`, and check for concurrent `solc` processes
  before suspecting the protocol.

## Current state

Nothing schedules the game loop yet — it runs when an agent invokes it. The
script and exit-code contract exist so that wiring any of the three options
above is a few lines rather than a design exercise. Recommended next step:
option 1 (post-merge hook, contracts-only, backgrounded), then option 3 once
the corpus is stable enough that a red run reliably means something.
