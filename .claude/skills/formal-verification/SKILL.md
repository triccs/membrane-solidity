---
name: formal-verification
description: Multi-layer formal-verification stack for the Membrane Solidity port — Lean theorems, Quint/Apalache spec, Halmos/Certora symbolic execution, Foundry property fuzz + invariants, and mutation-survival measurement as the empirical kill-rate metric. Use this skill BEFORE every spec or audit pass, AFTER any change to a math primitive or invariant, and AS THE GATE on merging anything into `contracts/lib/`. Defines the standard for "verified enough."
---

# Formal Verification Skill

The Membrane port carries multiple verification layers stacked on the same set of properties. This skill describes (a) what each layer guarantees and how to run it, (b) where the layers cross-check each other, and (c) the empirical mutation-survival measurement that gates "did we actually verify it?"

**Use this skill when:**
- Authoring a new spec module (Quint or verbose markdown).
- Modifying `contracts/lib/*` (math primitives, constants, access control).
- Closing an audit finding that touches an invariant.
- Adding a property test or a Certora rule.
- Before merging anything that claims to be "formally verified."

**Token rule:** read ONLY the reference file relevant to your current question.

## Reference files (read on demand)

| File | When to read |
|---|---|
| `references/stack-status.md` | Current pass/fail across all layers, with last-built dates. Read at session start. |
| `references/mutation-method.md` | How to run a mutation campaign, interpret survival, and harden specs to kill survivors. Read before any spec/test hardening pass. |
| `references/property-catalogue.md` | Catalogue of properties already verified at each layer with file:line anchors. Read before adding a new property to check it isn't a duplicate. |

---

## Verification layers — what each one is for

| Layer | Tool | Granularity | Confidence | When to use |
|---|---|---|---|---|
| **L1 — Theorem** | Lean 4 + Mathlib | Exact mathematical equality | Proof-grade | Math primitives in `contracts/lib/Math.sol`. Anchor every helper to a Lean theorem in its NatSpec. |
| **L2 — Symbolic state-machine** | Quint + Apalache | Reachable state predicates over the protocol state graph | Bounded model checking (length 3-5) | Per-organ and cross-organ invariants. The spec source of truth. |
| **L3 — Symbolic execution** | Halmos / Certora | Per-function pre/postconditions | SMT-decided | Bytecode-level rules over a single function. Use for the math library and for "no unilateral capital loss" rules. |
| **L4 — Property fuzz** | Foundry | Random inputs through real EVM | Statistical (10k+ runs) | Math libraries, state-transitions, the rate-assurance gates. |
| **L5 — Invariant suite** | Foundry stateful invariants | Random call sequences | Statistical (256 × 50 by default) | Cross-organ state conservation, post-op solvency. |
| **L6 — Differential** | Quint trace → ITF JSON → Foundry replay | State-hash equality | Trace-by-trace | Per-organ and cross-organ. Catches drift between Quint spec and Solidity impl. |
| **L7 — Mutation survival** | slither-mutate / Gambit | Test-suite completeness | Empirical kill-rate metric | THE gate. Measures whether L1-L6 actually fail on broken code. |
| **L8 — Audit recall** | `audit-recall` workflow + `audit/seed-corpus/` | Audit-agent completeness | Empirical recall/precision/Brier | Measures whether the *LLM auditor* (not the tests) catches real findings re-injected as mutants. Owned by the `evm-defi-audit` skill; gated before launch. |

L1-L6 verify the protocol against properties. **L7 verifies the properties themselves** (do the TESTS fail on broken code?). **L8 verifies the auditor** (does the AUDIT AGENT catch broken code?) — same mutation-survival philosophy, but the mutants are *real historical findings* and the detector is an audit agent, not the test suite. See `audit/seed-corpus/README.md`.

---

## Daily-driver commands

From `/Users/EBmic/membrane-solidity/`:

```bash
# L4 + L5 — fastest, runs on every change
forge test                                                 # full suite
forge test --match-path 'test/Stream3/*.t.sol' -vv         # focused
forge test --match-test invariant_                         # invariants only

# L6 — differential replay (regenerate fixtures if specs changed)
bash specs/scripts/gen_traces.sh
forge test --match-path 'test/differential/*.t.sol' -vv

# L3 — symbolic. Install with: cargo install --git https://github.com/a16z/halmos
halmos --match-contract CdpFixedRate
# Certora rules
for s in certora/*.spec; do certoraRun "$s" --rule_sanity advanced; done

# L2 — Quint typecheck + heavy fuzz (mirror dir)
( cd specs && for f in $(find quint -name "*.qnt"); do
    quint typecheck "$f" >/dev/null 2>&1 || echo "TYPECHECK FAIL: $f"
  done )
( cd specs && bash scripts/run_quint_all.sh )              # per-organ fuzz
( cd specs && bash scripts/run_apalache_all.sh )           # symbolic at length=5

# L1 — Lean (mirror dir)
( cd specs/lean && PATH=$HOME/.elan/bin:$PATH lake build )

# L7 — mutation campaign (ALWAYS via the sandbox runner; never in-place)
bash scripts/mutation-sandbox.sh <file.sol> '<test glob>' <name> \
  --mutators-to-run AOR,ROR,LOR,UOR \
  --contract-names <ContractName> --timeout 120 -v
# See references/mutation-method.md for why the sandbox is mandatory.
```

---

## The standard for "verified enough"

**`contracts/lib/` (math + constants + access control):** every function must have all six gates green:

1. Lean theorem cited in NatSpec.
2. Halmos OR Certora rule passing for the function's pre/postcondition.
3. Foundry property fuzz ≥ 10 000 runs.
4. Mutation campaign **kill rate ≥ 90%** on AOR + ROR + LOR + UOR mutators.
5. Coverage 100% lines + 100% branches (or each unreachable branch documented).
6. The Quint module the function implements typechecks and passes Apalache at length ≥ 3.

**`contracts/<organ>.sol` (top-level organs):** gates 3 through 6, plus:
- L5 invariant test suite green at 256 × 50.
- L6 differential replay green for ≥ 5 scenarios per organ.
- Mutation **kill rate ≥ 80%** on AOR + ROR + LOR.

A property suite that does not kill ≥ 80% / 90% of mutants is **not formally verified**, no matter how many specs it carries. That's the whole point of L7.

---

## The mutation-survival hardening loop (THE method)

This is the reinforcement-learning step the user explicitly requested. Read `references/mutation-method.md` for the full mechanics. Summary:

```
┌──────────────────────────────────────────────────────────────────────────┐
│ 1. Run slither-mutate on a contract                                      │
│ 2. For each SURVIVED mutant:                                             │
│      open the diff                                                       │
│      ask: "what property would the original code satisfy that this      │
│            mutant doesn't?"                                              │
│      author a test that fails on the mutant and passes on the original  │
│      re-run the same mutant — confirm it now KILLS                       │
│ 3. Re-run the full campaign                                              │
│ 4. Repeat until kill rate ≥ threshold (90% lib / 80% organ)              │
└──────────────────────────────────────────────────────────────────────────┘
```

Each surviving mutant is a **missing assertion**. Treat it as a finding. The loop is the empirical gradient that hardens specs over time.

### Survivor triage

| Survivor type | Action |
|---|---|
| **Real gap** — the mutated code passes every test but is semantically wrong | Author a kill test. The property is missing. |
| **Equivalent mutant** — the mutated code is semantically identical to the original (e.g., `a + b` → `b + a`) | Document in `mutation_campaign/<name>/equivalents.md` with the diff and why. Don't write a kill test. |
| **Untestable** — the mutated branch is unreachable (e.g., a defensive check on a value that's already bounded upstream) | Document with the upstream invariant that makes it unreachable. Counts as killed for gate purposes. |

A campaign report with all survivors triaged and the kill rate after triage is the artifact. Commit it under `mutation_campaign/<name>/REPORT.md`.

---

## When this skill is invoked

**During audit (`evm-defi-audit` skill):** after the security scan finds a candidate finding, run a focused mutation campaign on the affected file. If the finding's underlying assertion has high mutation-survival, the test suite never would have caught the bug class — that's a meta-finding worth raising alongside the original.

**During spec authoring (`sync-verbose-specs` skill):** when a verbose spec doc claims a property, point at the layer (L1-L6) that enforces it and at the L7 evidence (mutation kill rate on the relevant file). Specs that claim properties without an L7 anchor are weaker than they look.

**Standalone, before merging anything in `contracts/lib/`:** run the campaign, ensure the gate threshold holds, document survivors.

---

## Cross-references

- `evm-defi-audit/SKILL.md` — uses this skill's gate as part of severity weighting.
- `sync-verbose-specs/SKILL.md` — verbose-spec property claims should anchor to layers defined here.
- `specs/SPEC_MAP.md` — column per organ for each layer's status; updated by `scripts/check_drift.sh`.
- `mutation_campaign/<name>/REPORT.md` — per-target campaign artifacts.

---

## Provenance

This skill was authored 2026-05-20 to operationalize the request: *"Run Gambit (or equivalent) to inject faults into the implementation and measure what fraction the spec property suite kills. Use this measure as reinforcement learning to harden our specs."* The slither-mutate tool was chosen over Gambit because it's pip-installable, integrates directly with the Foundry test runner, and uses the same mutator set Gambit does (AOR, ROR, LOR, UOR, LIR, etc.) — see https://arxiv.org/abs/2006.11597.

The first campaign (CdpFixedRate.sol, 2026-05-20) is the reference artifact; see `mutation_campaign/CdpFixedRate/REPORT.md` for the survivor analysis and kill tests authored from it.
