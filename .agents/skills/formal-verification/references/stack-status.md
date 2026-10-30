# Formal-verification stack — current status

Snapshot of what is currently passing at each layer. Update this file when a new layer or target is added; do not let it drift.

## L0 — External-boundary conformance

| Hand-declared external interface | Caller | Conformance |
|---|---|---|
| `IAggregatorV3` (Chainlink) | `contracts/oracle/ChainlinkAdapter.sol` | `test/OracleAdapters.t.sol::test_IAggregatorV3_AbiMatches_Selectors` (pinned, always-on) + `test_IAggregatorV3_ForkConformance` (live ABI, skipped without `FORK_URL`) |

`UniswapV3Adapter` consumes the in-repo `V3PoolSelector` library (not a fresh hand-declared
external interface), so it inherits the existing V3 boundary coverage.

**Reproduce:**
```bash
forge test --match-test "_AbiMatches"
FORK_URL=$ETH_RPC forge test --match-test "_ForkConformance"
```

## L1 — Lean theorems

7 / 7 proofs build clean. Mathlib pin `d7317655e2826dc1f1de9a0c138db2775c4bb841` (Lean 4.13.0).

| File | Property |
|---|---|
| `specs/lean/MembraneSpec/Arithmetic/DecimalMulRatio.lean` | `mulRatio(n, num, den) ≤ n*num/den` (one-ulp slack) |
| `specs/lean/MembraneSpec/Arithmetic/FeeSplit.lean` | `fee + (n − fee) == n` exactly |
| `specs/lean/MembraneSpec/Arithmetic/InterestAccrual.lean` | additive over disjoint intervals |
| `specs/lean/MembraneSpec/Arithmetic/IsqrtMonotone.lean` | monotone + `isqrt(n)² ≤ n < (isqrt(n)+1)²` |
| `specs/lean/MembraneSpec/Arithmetic/LiqFeeCap.lean` | post-cap `callerFee*repay ≤ coll` |
| `specs/lean/MembraneSpec/Arithmetic/VTRate.lean` | `calcBase(calcVT(x,s,v),s,v) ≤ x` (round-trip safety) |
| `specs/lean/MembraneSpec/Arithmetic/TrancheWaterfall.lean` | `j_loss + s_loss == amount` when `amount ≤ j+s` |
| `specs/lean/MembraneSpec/Bridge/RustEncoding.lean` | Rust ↔ spec equivalence for the bridge serialization |

**Reproduce:**
```bash
( cd specs/lean && PATH=$HOME/.elan/bin:$PATH lake build )
```

## L2 — Quint + Apalache

- Typecheck: **42 / 42** files clean across both repos.
- Per-organ random fuzz: **8 / 8** organs `[ok]` at 50 steps × 300 samples.
- Per-invariant heavy fuzz: **112 / 112** invariants `[ok]` at 100 steps × 10 000 samples (1.12 M state explorations each).
- Composition fuzz: **5 / 5** cross-organ flows `[ok]` at 50 × 1 000.
- Apalache symbolic verify: **8 / 8** organs at length=5, **5 / 5** compositions at length=3.

**Reproduce:**
```bash
( cd specs && bash scripts/run_quint_all.sh )
( cd specs && bash scripts/run_apalache_all.sh )
```

## L3 — Halmos / Certora

| Dated target result | Scope and remaining gates |
| --- | --- |
| 2026-10-30 KSWB, source `9cd7adb`:7 existing Halmos checks PASS;8 assertion-query files/7 unique payloads, actual UNSAT; no blocked paths or bounded loops | `docs/experiments/carry-scheduled-work-binding-symbolic7-20261030/README.md`; bounded shared-property checks only, explicit digest-separation assumption; Lean/Apalache, coverage/mutation, production and full-formal acceptance remain OPEN. This dated row does not refresh the older general stack snapshots below. |

- Certora specs: 7 files under `certora/` covering the math primitives (`Fee`, `Interest`, `Isqrt`, `LiqFeeCap`, `MulRatio`, `VaultRate`, `Waterfall`).
- Halmos: per-target tests under `halmos/` (currently `CdpFixedRate.t.sol`). The same properties are mirrored as Foundry fuzz under `test/Stream3/CdpFixedRateSymbolic.t.sol` so they run in CI even when halmos isn't installed locally.

**Reproduce:**
```bash
halmos --match-contract CdpFixedRate
for s in certora/*.spec; do certoraRun "$s" --rule_sanity advanced; done
```

## L4 + L5 — Foundry property fuzz + invariants

- **1585 / 1585** tests passing as of 2026-06-09 (after Stream 6 + MBRN-discount removal + L7 kill tests for the CdpFixedRate AOR campaign).
- Per-organ invariant handlers under `test/invariants/*.t.sol`, all wired to the matching `contracts/invariants/<Organ>Invariants.sol` library.
- Invariant config: `runs=256, depth=50, fail_on_revert=false` (`foundry.toml`).
- Stress tests (LiqQueue 5.1) pass at 10 000 active bids with O(1) gas confirmed (≤ 600k per liquidate).
- Halmos symbolic checks mirrored as 256-run fuzz under `test/Stream3/CdpFixedRateSymbolic.t.sol`.

**Reproduce:**
```bash
forge test                                       # whole suite
forge test --match-test invariant_ -vv           # invariants only
```

## L6 — Differential trace replay

Per-organ TraceReplay subclasses under `test/differential/`. Each consumes ITF JSON traces emitted by Quint via the sibling repo's `membrane-core/specs/scripts/gen_traces.sh` (the script is NOT in this repo), replays them through the Solidity organ, and asserts state-hash equality at every step.

Currently green: `Cdp`, `LtvDisco`, `Debt`, `Collateral`, `Auction`, `Transmuter`, `LiqQueue`, `LiquidationEngine`. Caveat: the replay tests silently skip-and-PASS when a trace fixture is missing (`differential trace missing (skipped)`) — "green" only counts if fixtures were present.

**Reproduce:**
```bash
SOLIDITY_ROOT=$PWD bash /Users/EBmic/membrane-core/specs/scripts/gen_traces.sh
forge test --match-path 'test/differential/*.t.sol' -vv
```

## L7 — Mutation survival

slither-mutate is installed at `~/.venvs/slither/bin/slither-mutate`. Campaigns run via the sandbox runner [`scripts/mutation-sandbox.sh`](../../../scripts/mutation-sandbox.sh) so the canonical source is never mutated.

| Target | Mutators | Raw / post-triage | Date |
|---|---|---|---|
| `contracts/lib/CdpFixedRate.sol` | AOR | 98.4% / **100%** (1 survivor closed) | 2026-06-09 |
| `contracts/CreditPriceController.sol` | AOR,ROR,LOR | 87.1% / **100% killable** (3 real gaps closed, 6 equivalents) | 2026-06-23 |
| `contracts/CdtOracle.sol` | AOR,ROR,LOR | 69.2% / **100% killable** (~16 gaps closed, ~25 equivalents incl. output-inert clamp) | 2026-06-23 |

Reference artefacts:
- [`mutation_campaign/CdpFixedRate/REPORT.md`](../../../mutation_campaign/CdpFixedRate/REPORT.md)
- [`mutation_campaign/CreditPriceController/REPORT.md`](../../../mutation_campaign/CreditPriceController/REPORT.md)
- [`mutation_campaign/CdtOracle/REPORT.md`](../../../mutation_campaign/CdtOracle/REPORT.md)

**Notable L7 finding (2026-06-23):** the CdtOracle campaign proved the 4% inter-source clamp
is a NO-OP on `getPrice()` (the median is invariant under clamping toward the median). The
clamp is retained as monitoring-only and documented in `CdtOracle.getPrice` NatSpec; the
median itself is the manipulation resistance. Kept by design decision.

**Reproduce (always via sandbox):**
```bash
bash scripts/mutation-sandbox.sh <target.sol> '<test glob>' <name> \
  --mutators-to-run AOR,ROR,LOR,UOR \
  --contract-names <ContractName> --timeout 120 -v
```

Never invoke `slither-mutate` directly against `contracts/lib/...` from the project root — it rewrites the source in place and a mid-run abort will leave a mutant in the canonical tree.

## Open gates

- Mutation campaigns are run target-by-target as files become "release-ready." `contracts/lib/Math.sol`, `contracts/lib/CdpFixedRate.sol`, and the rate-assurance hooks in each organ are the priority targets for the gate.
- Halmos + Certora are not in CI; they run on-demand locally. CI runs Foundry on every PR.
