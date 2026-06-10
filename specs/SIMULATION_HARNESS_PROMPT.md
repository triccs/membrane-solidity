# Membrane Simulation Harness — Implementation Plan

## Context for the LLM

You are being asked to design and/or build a simulation harness for **Membrane Protocol**, an EVM-based DeFi lending protocol that issues CDT (BTC-backed decentralized stablecoin) and uses a tranched credit system called **Disco** (senior/junior tranches with an 80/20 revenue split, per-asset siloed loss attribution, three-layer tokenization via ERC-6909 buckets + position NFTs + named ERC-4626 vaults).

The protocol's architecture is **immutable core + modular periphery**. Risk managers slot into Disco permissionlessly and earn a share of revenue (currently ~16%) for setting parameters on lender-side tranches.

The simulation harness is NOT a replacement for unit tests, fuzzing, formal verification, or audits. It is a **separate resilience layer** that defends against failure modes those four cannot catch:

- **Spec being wrong** (code correct against incorrect specification)
- **Mechanism failures** under profit-seeking adversarial agents
- **Composability failures** at integration boundaries with other protocols
- **Silent state corruption** under real mainnet conditions (oracle latency, MEV, gas dynamics)
- **Governance attack vectors** (parameter changes, voter collusion, risk manager misalignment)

The harness must also serve as a **public good**: a credible artifact that survives any individual contributor leaving, runs continuously, produces public reports, and is callable/forkable by third parties (risk managers, integrators, skeptical institutions).

## High-level architecture

Build five layers. They share infrastructure (forked-mainnet runtime, agent framework, state diffing) but produce different artifacts and defend against different failure modes.

```
┌─────────────────────────────────────────────────────────┐
│  Layer E: Governance war games                          │
│  → Tests political/coordination failure modes           │
├─────────────────────────────────────────────────────────┤
│  Layer D: Mainnet-forked invariant monitor (continuous) │
│  → Catches silent state corruption                      │
├─────────────────────────────────────────────────────────┤
│  Layer C: Composability fuzzer                          │
│  → Maps cross-protocol value extraction paths           │
├─────────────────────────────────────────────────────────┤
│  Layer B: Historical replay with parameter sweeps       │
│  → Stress surface mapping                               │
├─────────────────────────────────────────────────────────┤
│  Layer A: Adversarial agent simulation                  │
│  → Profit-seeking agents vs mechanism                   │
└─────────────────────────────────────────────────────────┘
  Shared substrate: Foundry/Anvil fork runtime, agent API,
  state-diff snapshots, public dashboard sink
```

## Layer A: Adversarial agent simulation

**Goal:** Discover profit-seeking strategies the protocol designer did not anticipate. The CRV-on-Aave class of bug.

**Construction:**
- Each agent has: utility function (e.g., maximize USDC balance subject to capital cap and risk budget), observation of protocol state, action space (deposit, withdraw, borrow, repay, liquidate, vote, transfer), simple optimizer (greedy + lookahead, or a learned policy if compute allows).
- Agents are **not personas with scripted behavior**. They explore. The persona system is for marketing simulation; the agent system is for adversarial discovery.
- Run N agents in parallel for K simulated days against a fresh deployment of Membrane contracts.
- Vary agent counts, capital distributions, oracle volatility profiles, and external rate environments.

**Outputs:**
- Distribution of final protocol states across runs.
- Flagged anomalies: any agent that captures value exceeding a configurable threshold relative to its capital input, any state that violates a protocol invariant (see Layer D).
- Replay logs for every flagged run so a human can step through what the agent discovered.

**Specific scenarios to seed:**
- Agent farming MBRN emissions via deposit/withdraw oscillation
- Agent exploiting LTV state machine transitions (the staged-downward / exponential-upward design)
- Agent timing senior tranche withdrawals around cooldown windows
- Agent extracting value across Disco's bad debt waterfall (reserve factor → MBRN auction → junior USDC → revenue diversion → senior)
- Agent gaming the MBRN borrower discount sqrt curve
- Agent attacking the acquisition-based liquidity mechanism by manipulating rate spikes

## Layer B: Historical replay with parameter sweeps

**Goal:** Convert "we did the math on the parameters" into "we have evidence the math holds under conditions we didn't design for."

**Construction:**
- Curate a library of historical stress windows: LUNA collapse (May 2022), USDC depeg (March 2023), FTX collapse (Nov 2022), Kelp/rsETH incident (April 2026), any BTC > 15% daily move event, any major DEX liquidity drain event.
- For each window, capture: oracle price feeds at native frequency, gas prices, MEV bundles affecting lending protocols, liquidator participation data.
- Replay each window through Membrane contracts with parameter sweeps over: liquidation delay (default 1hr), LTV ramp rates, reserve factor, senior/junior split, cooldown duration, supply cap, MBRN discount curve parameters.
- Output is a multi-dimensional surface of (parameter combination) → (bad debt, liquidation cascade depth, withdrawal queue depth, MBRN price impact).

**Outputs:**
- Stress surfaces published as public reports, one per historical window.
- Per-asset surfaces (BTC senior, ETH senior, etc.) since yield is siloed.
- Identification of parameter regions where the protocol crosses bad-debt thresholds. Governance proposals that move parameters into these regions should be auto-flagged.

**Why this matters specifically for Membrane:** Per-asset siloing means each asset has its own stress surface. Risk managers slotting into BTC's senior tranche should be able to see BTC's surface independently of ETH's.

## Layer C: Composability fuzzer

**Goal:** Map value-extraction paths when Membrane tranche tokens are used as collateral, wrapped, or routed through other protocols. Defend against the Stream/xUSD failure pattern where curators on Morpho/Euler allocated to a leveraged stablecoin that then collapsed.

**Construction:**
- Build mock integration adapters for the protocols Membrane is likeliest to be composed into: Morpho Blue (isolated markets), Pendle (PT/YT splits), Euler V2 (cross-vault collateralization via EVC), generic ERC-4626 yield aggregators, Curve/Balancer pools.
- Deploy Membrane tranche tokens into each adapter. Run agents (Layer A) with action space extended to include the adapter actions.
- Specifically test boundary cases: tranche token used as Morpho collateral while underlying asset is being liquidated on Membrane; PT-tranche held while senior cooldown is active; tranche token in a Curve pool while withdrawal queue is deep.

**Outputs:**
- A "blast radius map" per tranche token: what happens externally if Membrane has an internal event.
- Reverse direction: what external events could cause internal Membrane events. (E.g., a Morpho vault holding senior tranche tokens forced to liquidate triggers a Membrane senior withdrawal cascade.)
- Documented composability rules: integration patterns Membrane endorses vs flags.

## Layer D: Mainnet-forked invariant monitor

**Goal:** Continuous runtime assertion that the protocol's invariants hold under real mainnet conditions. This is the most operationally important layer because it runs forever, not just before audits.

**Construction:**
- Foundry fork of Ethereum mainnet at the latest block, refreshed continuously (every block or every N blocks).
- Express every protocol invariant from the Layer 1 machine-readable contract specs as a runtime assertion. Examples:
  - Total CDT supply equals total CDT-denominated debt outstanding plus protocol-held buffer.
  - For each asset, senior tranche claims ≤ total deposits × (1 − junior coverage ratio).
  - For each Disco slot, manager fee + revenue split + protocol fee = 100%.
  - LTV state machine: no position's effective LTV exceeds its configured maximum at any block.
  - Bad debt waterfall ordering: reserve factor must be exhausted before MBRN auction triggers; MBRN auction must be capped before junior USDC is touched.
  - MBRN emissions cap not breached.
  - The acquisition-based liquidity mechanism's TWAP-funded cap is not bypassable.
- Each invariant has a severity (critical / warning / info) and an alerting channel.
- Maintain a public dashboard showing invariant uptime, last-violation timestamp, and current state.

**Outputs:**
- Continuous monitoring service running as protocol infrastructure.
- Public invariant-uptime dashboard (model: status pages for SaaS products).
- Auto-generated incident reports when invariants break, linking to the violating transaction.

**Why this is the strongest resilience contribution:** This is the layer underwriters and institutional integrators will actually care about. Audit reports are point-in-time. Invariant uptime is continuous evidence.

## Layer E: Governance war games

**Goal:** Test the Aave/Chaos failure mode. Code correctness does not prevent governance dysfunction. Membrane's positioning as a stable base layer with competition above depends on demonstrably-attack-resistant governance.

**Construction:**
- Scheduled adversarial governance simulations. Each scenario specifies an attacker capability (MBRN holdings %, coordination with other holders, control of a risk manager slot, control of a major lender position) and a goal.
- Run the scenario through a forked governance contract with realistic voter participation distributions.
- Sample scenarios:
  - MBRN whale with X% pushes proposal to increase reserve factor capture rate. What blocks it?
  - Three of the largest risk managers collude to vote a parameter change that benefits their slots. What blocks it?
  - Senior depositor coalition representing >$Y forces a cooldown reduction proposal. What blocks it?
  - Governance proposal to remove an asset isolation boundary. What blocks it?
  - Attacker buys MBRN during a low-liquidity window, votes, exits. Total cost vs total damage?

**Outputs:**
- Per-scenario reports: did the attack succeed, what stopped it, what governance change would have stopped it earlier.
- A scored "governance attack surface" published quarterly. This is the strongest possible institutional pitch artifact.

## Shared infrastructure requirements

- **Runtime:** Foundry + Anvil for forked-mainnet execution. The harness should be able to spin up a fresh fork in <30 seconds.
- **Agent API:** Standardized interface so a third party can write a new agent type and run it through Layers A and C. This is the moat-building move — risk managers run their own scenarios.
- **State diff snapshots:** Every run produces a structured diff (JSON) of before/after protocol state. These are the inputs to the dashboard and the replay tools.
- **Public dashboard sink:** A read-only frontend showing latest results from all five layers. Built to be embedded in third-party reports.
- **Reproducibility:** Every run is deterministic given a seed. Every public report links to the seed + commit hash that produced it.

## Deliverables ordered by resilience contribution

1. **Layer D (invariant monitor) first.** Continuous monitoring is the highest-ROI layer. Ship this before mainnet.
2. **Layer B (historical replay) second.** Produces the most credible public artifacts for institutional outreach.
3. **Layer A (adversarial agents) third.** Highest engineering complexity; biggest payoff in mechanism-discovery bugs.
4. **Layer C (composability fuzz) fourth.** Becomes critical as Membrane gets integrated into other protocols, but lower urgency pre-launch.
5. **Layer E (governance war games) fifth.** Most useful once MBRN is liquid and governance is active.

## Non-goals

- This is not a replacement for unit tests, fuzzing, formal verification, or third-party audits. Those continue.
- This is not a private internal tool. The artifacts must be public.
- This is not owned by any single risk manager or contributor. The protocol funds it as public infrastructure.

## Design questions to resolve before building

1. Where does the harness live operationally — protocol-funded contributor team, dedicated service provider, or fully on-chain bounty system?
2. What is the public dashboard's URL structure and who hosts it?
3. What is the alerting channel for Layer D critical invariant breaks — onchain trigger, Discord, paged human?
4. What is the minimum viable Layer D invariant set for mainnet launch? (Suggest: 10–15 critical invariants covering CDT supply, tranche accounting, bad debt waterfall, LTV state machine.)
5. Which historical windows are in the Layer B v1 library? (Suggest start: LUNA, USDC depeg, Kelp April 2026, two normal-volatility weeks as control.)
6. Agent compute budget — local-only or distributed? Determines how many agent-runs per day are feasible.

## What to send back

If you are the auditing LLM: a critique of which layers actually defend against which classes of audit-missed bugs, and where this overlaps with or duplicates existing audit practice.

If you are the building LLM: a concrete v1 build plan starting from Layer D, with file structure, library choices (Foundry components, agent framework, dashboard stack), and an estimated engineering scope in weeks.