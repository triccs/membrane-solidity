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
| **L0 — External-boundary conformance** | Fork test / pinned-selector assertion | Hand-declared interface vs the REAL external ABI | Bytecode-grade (fork) or signature-pinned | EVERY in-repo-declared interface to a non-vendored external contract (Uniswap, Chainlink, any DEX/router). The one thing L1–L8 structurally cannot catch. |
| **L1 — Theorem** | Lean 4 + Mathlib | Exact mathematical equality | Proof-grade | Math primitives in `contracts/lib/Math.sol`. Anchor every helper to a Lean theorem in its NatSpec. |
| **L2 — Symbolic state-machine** | Quint + Apalache | Reachable state predicates over the protocol state graph | Bounded model checking (length 3-5) | Per-organ and cross-organ invariants. The spec source of truth. |
| **L3 — Symbolic execution** | Halmos / Certora | Per-function pre/postconditions | SMT-decided | Bytecode-level rules over a single function. Use for the math library and for "no unilateral capital loss" rules. |
| **L4 — Property fuzz** | Foundry | Random inputs through real EVM | Statistical (10k+ runs) | Math libraries, state-transitions, the rate-assurance gates. |
| **L5 — Invariant suite** | Foundry stateful invariants | Random call sequences | Statistical (256 × 50 by default) | Cross-organ state conservation, post-op solvency. |
| **L6 — Differential** | Quint trace → ITF JSON → Foundry replay | State-hash equality | Trace-by-trace | Per-organ and cross-organ. Catches drift between Quint spec and Solidity impl. |
| **L7 — Mutation survival** | slither-mutate / Gambit | Test-suite completeness | Empirical kill-rate metric | THE gate. Measures whether L1-L6 actually fail on broken code. |
| **L8 — Audit recall** | `audit-recall` workflow + `audit/seed-corpus/` | Audit-agent completeness | Empirical recall/precision/Brier | Measures whether the *LLM auditor* (not the tests) catches real findings re-injected as mutants. Owned by the `evm-defi-audit` skill; gated before launch. |

L1-L6 verify the protocol against properties. **L7 verifies the properties themselves** (do the TESTS fail on broken code?). **L8 verifies the auditor** (does the AUDIT AGENT catch broken code?) — same mutation-survival philosophy, but the mutants are *real historical findings* and the detector is an audit agent, not the test suite. See `audit/seed-corpus/README.md`.

**L0 is different in kind** from L1-L8: those all verify our OWN code against properties. L0 verifies that the *boundary assumption* — a hand-declared interface to a contract we do NOT own and did NOT vendor — matches reality. If the boundary is wrong, every other layer verifies the wrong thing (see below).

---

## L0 — External-boundary conformance (the mock-tautology blindspot)

> A self-written mock of an external contract is written to satisfy YOUR interface. The mock and the interface encode the **same assumption**. So every test that runs against the mock — fuzz, invariant, differential, even a surviving-mutant kill test — passes whether or not your interface matches the real deployed ABI. **L7 mutation survival is 0% and the bug is still there**, because the mutation operates on your code, never on the boundary.

**Provenance (why this layer exists).** `UniswapV3SellWallRouter` shipped a hand-declared `ISwapRouter.ExactInputParams` with a `deadline` field (the original SwapRouter **v1** ABI), while its deploy address pointed at **SwapRouter02**, which dropped `deadline`. 15 unit + 3 integration tests were green — against a mock that matched the wrong interface. A real call would mis-encode calldata and revert. Caught only by manual inspection during a "does it actually work on deploy" review — exactly the failure mode L0 closes.

### The gate (mandatory for any contract that calls a non-vendored external address)

1. **Enumerate** every hand-declared external interface and split vendored from hand-rolled:
   ```bash
   grep -rnE "interface I[A-Za-z0-9]+" contracts/ --include=*.sol   # all declared interfaces
   # A hand-declared interface that is CALLED via a stored/settable/constructor
   # address (not vendored under lib/) is an UNVERIFIED ASSUMPTION until step 2.
   grep -rnE "I[A-Za-z0-9]+\((swapRouter|oracle|router|factory|feed|[a-z]+Contract)\)\." contracts/
   ```

2. **Each must have ONE of:**
   - **(a) Fork-conformance test** (gold standard): `vm.createSelectFork(<RPC>)`, call the real canonical contract at its mainnet address THROUGH the declared interface, assert it executes (doesn't revert on decode). Opt-in/skipped when `FORK_URL` is unset, but written and run in CI with an RPC. Proves selector + struct layout against live bytecode.
   - **(b) Pinned-selector conformance test** (no RPC, always runnable): assert `IExternal.fn.selector == bytes4(keccak256("<canonical signature copied verbatim from the pinned source>"))`. Any struct/arg drift changes the selector and **fails the test**. Pin the source (`@uniswap/v3-periphery@<ver>::ISwapRouter`, or the deployed address) in the test comment. Example: `test/UniswapV3SellWallRouter.t.sol::test_ISwapRouter_AbiMatchesV1`.

3. **Deploy-address discipline:** the external-address constant/param must NAME the exact contract whose ABI the interface matches and forbid incompatible variants in a comment (e.g. "SwapRouter v1 `0xE592…`; NOT SwapRouter02 `0x68b3…`, which dropped `deadline`").

If none of (a)/(b) exist for a hand-declared external interface, the integration is **NOT verified**, no matter how green the mock-based suite is. A green suite over a self-mock is L0-blind by construction.

---

## Daily-driver commands

From `/Users/EBmic/membrane-solidity/`:

```bash
# L0 — external-boundary conformance
forge test --match-test "_AbiMatches"                      # pinned-selector tests (no RPC)
FORK_URL=$ETH_RPC forge test --match-test "_ForkConformance"  # live-ABI fork tests (needs RPC)

# Deploy-conformance gate — cross-organ wiring auth (require() block in the script)
forge script script/DeployLiquidationCore.s.sol --sender 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38

# Spec drift / port-parity gate — SPEC_MAP rows vs the .sol they cite.
# Part 2 validates every `*.sol:lines` row (file exists + range in-bounds), so
# `RDP.port.*` rows make the gate live for the port. DRIFT_BASE defaults to
# origin/main; set it to your merge base in a feature branch.
DRIFT_BASE=master bash specs/scripts/check_drift.sh

# L4 + L5 — fastest, runs on every change
forge test                                                 # full suite
forge test --match-path 'test/Stream3/*.t.sol' -vv         # focused
forge test --match-test invariant_                         # invariants only

# L6 — differential replay (regenerate fixtures if specs changed)
# gen_traces.sh lives in the SIBLING repo (membrane-core), NOT here; it writes into the tree
# named by SOLIDITY_ROOT — export it explicitly or it may target the wrong checkout.
SOLIDITY_ROOT=$PWD bash /Users/EBmic/membrane-core/specs/scripts/gen_traces.sh
forge test --match-path 'test/differential/*.t.sol' -vv
# TRAP: missing fixtures log "differential trace missing (skipped)" and PASS — confirm
# fixtures exist before citing L6 green (details: membrane-diagnostics-and-tooling).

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

**Any contract that calls a non-vendored external contract (adapters, oracle readers, DEX routers):** ALSO **L0 — external-boundary conformance** for every hand-declared external interface (fork-conformance test OR pinned-selector test). A green mock-based suite does NOT satisfy this gate — the mock is part of your assumption, not a check on it.

A property suite that does not kill ≥ 80% / 90% of mutants is **not formally verified**, no matter how many specs it carries. That's the whole point of L7.

---

## The bug-to-hardening protocol (every bug patches the workflow)

**Rule: no bug is "fixed" until the workflow can catch its CLASS on its own.** A fix that only repairs the one instance leaves the next variant free to bypass the suite. This applies to EVERY bug, from ANY source — audit finding, fork/deploy review, user report, manual inspection, a mutation survivor, a production incident. The mutation loop (below), L0, and L8 are all *instances* of this one rule.

Every bug produces **three artifacts** before it is considered closed:

1. **Instance regression** — a test that fails on the bug and passes on the fix. Necessary, never sufficient (it only pins the one occurrence).
2. **Class detector** — a mechanical check that catches the *category*, not the single occurrence. Pick the cheapest that is real:
   - a conformance/assertion test (e.g. L0 pinned-selector for external-ABI drift),
   - a mutation kill test (L7) when the bug is a missing property,
   - an audit scan + a `Debug finds` grep-hook in `evm-defi-audit/SKILL.md` when it's an LLM-auditor blind spot,
   - a NEW layer/section (the way L0 was created) when no existing detector covers the class.
3. **Wiring** — the detector runs in the standard workflow (`forge test`), not only in prose. If it genuinely cannot (needs an RPC/fork), name it `_ForkConformance` and gate it in CI. **A class that is documented but not enforced still bypasses the suite and is INCOMPLETE.**

**Then prove the detector works** — flip the code (or the golden) to the broken variant and confirm the detector FAILS; restore and confirm it passes. This is the L7 philosophy applied to the detector itself; skipping it ships a detector that may not detect. (Example: the L0 selector test was negative-controlled against the SwapRouter02 signature.)

### Route by source — where the class detector + provenance live

| Bug source | Class detector home | Provenance log |
|---|---|---|
| Math / invariant / missing property | L7 kill test + campaign report | `mutation_campaign/<name>/REPORT.md` |
| External-contract ABI / boundary | L0 conformance test (`_AbiMatches` / `_ForkConformance`) | L0 section above |
| Deploy / cross-organ wiring auth mismatch (wrong contract authorized as a caller; unit tests wire their OWN stacks and can't see it) | `require()` conformance block at the end of the deploy script (assert each cross-organ authorization), enforced by the `forge script <Deploy>.s.sol` sim gate | the deploy script + this row |
| LLM-auditor missed it | `evm-defi-audit` scan + seed corpus | `evm-defi-audit/SKILL.md` `## Debug finds` + `audit/seed-corpus/` |
| Spec ↔ impl drift | L6 differential scenario | `specs/SPEC_MAP.md` |
| Test-harness foot-gun (prank/warp/etc.) | — | `evm-defi-audit/SKILL.md` `## Debug finds` |
| New class, no detector exists | **create the layer/scan**, then record it | the skill you extended |

The provenance entry is mandatory and must name: the instance, the class, the detector (with its test name or grep), and where it's wired. "Fixed in a commit" with no detector is not closed — it is a latent regression.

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
