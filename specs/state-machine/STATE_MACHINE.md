# Membrane state machine — membrane-solidity + membrane-app

Pinned: membrane-solidity `16e12329`, membrane-app (`The-Membrane/membrane-app`) `27753ea1` — 2026-10-16.

Source of truth: [`machines.json`](machines.json). Everything below the
"generated" marker is rendered from it by `python3 scripts/state-machine.py render`.
Edit the JSON, not the tables.

## How this was asked for (deepen-prompt, applied 2026-10-16)

Original prompt: *"Create a state machine for all of membrane-solidity and
membrane-app. Part of that state machine should be assumed states as much as
current states since we are in dev."*

```text
Deepen (field: protocol systems architecture — formal state modeling of an EVM DeFi protocol and its dApp)
1. Professional moves:
   - One machine per entity lifecycle (Position, Liquidation, Transmuter, peg regime, oracle route,
     config change, deployment, app transaction ...), composed through cross-machine guards.
     One global graph explodes and hides the guards.
   - Every transition carries trigger (external function or user action), actor (role), guard
     (the revert/modifier) and effect. Every machine lists its forbidden transitions, tied to the
     InvariantId / revert that enforces them, or flagged "not enforced in code".
   - Every state and transition is tagged CURRENT (in code at the pinned commit, cited path#symbol)
     or ASSUMED (dev plan, cited to its basis: board tag, design doc, TODO, app expectation).
     Assumed items get the same detail as current ones.
   - Map the app <-> contract seam both ways: app states with no contract backing, and contract
     states the app never shows.
2. Rawest material: contracts/**/*.sol, script/Deploy*.s.sol, contracts/invariants/Invariants.sol;
   membrane-app hooks/, services/, contracts/abis, Tx components, middleware.ts, TODO.md;
   board entries by tag (triccs/membrane-board); git log of both repos.
   (not: .claude/skills/*, specs/verbose/*, SPEC_MAP.md, READMEs, architecture summaries)
3. Methods and tools: grep/regex extraction of every external/public mutating function (forge is not
   installed in this environment); parallel per-domain extraction lanes; one JSON registry as the
   single source; Mermaid stateDiagram-v2 rendered from it (assumed states dashed); a stdlib checker.
4. External check: the source code, via scripts/state-machine.py check. It fails when a CURRENT
   trigger does not exist as an external/public mutating function, when a ref does not resolve,
   when a transition names an undeclared state, or when this doc drifts from the registry. It warns
   (fails with --strict) when an ASSUMED trigger has landed in code, or when an in-scope mutating
   function is neither modeled nor explicitly excluded.
Rewritten prompt: "Build the state machine of membrane-solidity and membrane-app as per-entity
machines. Start from the Solidity source, deploy scripts and invariant IDs, the app's hooks/ABIs/
transaction components, and the board — not from skills or spec summaries. For each machine give
states and transitions with trigger, actor, guard and effect, plus forbidden transitions tied to
their enforcement. Tag every item CURRENT (cited path#symbol at a pinned commit) or ASSUMED (cited
to its basis), with equal weight. Map the app-contract seam and list the gaps both ways. Keep it in
one JSON registry, render Mermaid from it, and ship a checker that lets the code, not the author,
say whether it is right."
```

## How to use it

```bash
python3 scripts/state-machine.py check                       # contracts side (CI-safe, no app clone)
python3 scripts/state-machine.py check --app ../membrane-app # also resolve app: refs
python3 scripts/state-machine.py check --strict              # also fail on unmodeled / landed-assumption
python3 scripts/state-machine.py coverage                    # every in-scope mutating fn -> machine
python3 scripts/state-machine.py render                      # after editing machines.json
```

When an ASSUMED trigger lands in code, `check` says "promote to CURRENT". Change
its `status`, replace `basis` with a `ref`, and render. A planned change to a
function that already exists (a new guard, a new fee) is an ASSUMED transition
with `"modifies": true`: the checker then requires the function to exist and
does not ask for promotion. Delete the item when the change lands. When a design is
retired, delete its ASSUMED items. Do not leave them as history.

**Legend.** Dashed italic state = ASSUMED. Edge label suffix `(assumed)` =
ASSUMED transition. `[*]` = outside the system (not created / destroyed).
Trigger `Contract.fn` = external entry point on that contract. Other triggers
(`time`, `price-move`, `deploy-script`, `user:` …) are not code-checkable.

<!-- BEGIN GENERATED: scripts/state-machine.py render -->
<!-- END GENERATED -->
