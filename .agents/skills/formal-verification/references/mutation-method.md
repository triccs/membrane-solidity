# Mutation-survival method — the empirical kill-rate gate

This is the L7 hardening loop. Read this before running any mutation campaign or interpreting one.

## Background

Mutation testing injects small syntactic faults ("mutants") into the source under test, then runs the test suite against each mutant. A **killed** mutant is one where at least one test now fails. A **survived** mutant compiles and passes every test — meaning the test suite would not have noticed if the original code were broken in that exact way.

Mutation **kill rate** = killed / (total − equivalent − untestable). The higher the kill rate, the stronger the test suite.

Reference paper for the slither-mutate operators: https://arxiv.org/abs/2006.11597.

## Mutator set we run

| Mutator | Operator | Why it matters |
|---|---|---|
| **AOR** | Arithmetic Operator Replacement (`+` ↔ `-` ↔ `*` ↔ `/` ↔ `%`) | Catches sign and direction bugs in math. Highest signal for `contracts/lib/`. |
| **ROR** | Relational Operator Replacement (`<` ↔ `<=` ↔ `>` ↔ `>=` ↔ `==` ↔ `!=`) | Catches off-by-one in cap checks, expiry timestamps, balance comparisons. |
| **LOR** | Logical Operator Replacement (`&&` ↔ `‖`) | Catches gating bugs in compound conditions (mutual-exclusion, multi-flag access control). |
| **UOR** | Unary Operator Replacement (e.g., `!x` → `x`, `-x` → `x`) | Catches inverted-condition bugs. |
| **LIR** | Literal Integer Replacement (perturb numeric constants) | Catches dependence on a specific magic number. Use sparingly — high false positives on protocol constants. |
| **ASOR** | Assignment Operator Replacement (`+=` → `-=`) | Same family as AOR, scoped to compound assignments. |

Standard campaign uses **AOR + ROR + LOR + UOR**. Add LIR when explicitly testing constant invariance.

Skip on first pass:
- **RR** (Revert Replacement) — removes `revert` statements. High false-positive on adversarial paths where the revert is "safety net for an upstream invariant."
- **CR** (Comment Replacement) — irrelevant.
- **MIA / MWA** — wraps statements in `if` or `while`. Solidity-syntax fragile.
- **FHR** (Function Header Replacement) — changes ABI; mostly fails to compile.
- **MVIE / MVIV** — variable initialization; noisy for state machines.

## Running a campaign — ALWAYS in an isolated sandbox

**slither-mutate rewrites the target source file in place.** If the campaign is killed mid-cycle (Ctrl-C, OOM, harness timeout, disk-full), the canonical source can be left in a mutated state. To make mutation testing safe-by-construction, we run inside a sandboxed copy of the project. The canonical tree is **never** mutated directly.

Use the runner at `scripts/mutation-sandbox.sh`:

```bash
bash scripts/mutation-sandbox.sh \
  contracts/lib/CdpFixedRate.sol \
  'test/Stream3/CdpFixedRate*.t.sol' \
  CdpFixedRate \
  --mutators-to-run AOR,ROR,LOR,UOR \
  --contract-names CdpFixedRate \
  --timeout 120 \
  -v
```

The runner:
1. Copies `contracts/`, `test/`, `lib/`, `script/`, `foundry.toml`, `remappings.txt`, `halmos/`, `certora/` into `/tmp/membrane-mut-sandbox-<name>/`.
2. Runs a baseline `forge test` inside the sandbox; aborts if not green.
3. Invokes slither-mutate inside the sandbox so it mutates only sandboxed files.
4. Copies the campaign results (`mutation_campaign/<name>/`) back to the canonical tree.
5. Leaves the sandbox in place at `/tmp/membrane-mut-sandbox-<name>` so you can inspect any surviving mutants directly.

**Never run `slither-mutate` against `contracts/lib/...` from the project root.** It will rewrite the source file. The sandbox runner is the only supported entry point.

### Direct invocation (when sandbox-script is unavailable)

If you must run slither-mutate without the runner — for instance from a fresh checkout where the script isn't present — perform the sandboxing manually:

```bash
SANDBOX=/tmp/mut-$(date +%s)
mkdir -p $SANDBOX && cp -r contracts test lib foundry.toml remappings.txt $SANDBOX/
cd $SANDBOX
~/.venvs/slither/bin/slither-mutate <target.sol> \
  --test-cmd "<focused forge test command>" \
  --mutators-to-run AOR,ROR,LOR,UOR \
  --contract-names <ContractName> \
  --timeout 120 \
  --output-dir mutation_campaign/<name> \
  -v 2>&1 | tee mutation_campaign/<name>.log
# When done, copy results back:
cp -r mutation_campaign/<name>/. $REPO/mutation_campaign/<name>/
```

Key knobs:
- **`--test-cmd`**: scope to the relevant test files. Running the full `forge test` per mutant is slow; use `--match-path 'test/<scope>/<files>*.t.sol'`.
- **`--timeout 120`**: per-mutant test deadline. Slither-mutate first times the baseline; pick a timeout that's 5-10× the baseline so genuinely-hung mutants are killed by timeout.
- **`--contract-names`**: when multiple contracts share a file, scope mutation to one.
- **`-v`**: prints kill/survive per mutant. Without it the campaign is silent until the end.

Slither-mutate writes:
- `mutation_campaign/<name>/mutations/` — every generated mutant as a `.sol` file with the diff.
- `mutation_campaign/<name>/log.txt` — per-mutant result.

## Reading the results

After the campaign completes, the log contains lines like:

```
INFO:Slither-Mutate:Mutant lineN.sol (AOR: + → -) KILLED by test_Foo
INFO:Slither-Mutate:Mutant lineM.sol (ROR: < → <=) SURVIVED
```

**Compute the kill rate:**
```bash
grep -c "KILLED" mutation_campaign/<name>.log
grep -c "SURVIVED" mutation_campaign/<name>.log
grep -c "TIMEOUT\|COMPILATION_FAILED" mutation_campaign/<name>.log
# kill_rate = killed / (killed + survived)   ; treat timeout/compile-fail as killed
```

**For each survivor:**
1. Open the mutant `.sol` file in `mutation_campaign/<name>/mutations/`.
2. Diff against the original. The change is one operator or literal.
3. Ask: *"If this mutant were the real code, what would be wrong with the contract's behavior? Which property does the original satisfy that this mutant doesn't?"*
4. Triage (see below).

## Survivor triage

| Class | How to recognise it | Action |
|---|---|---|
| **Real gap** | The mutant changes observable behavior but no test asserts on that behavior. Example: `>=` → `>` on a cap check — the boundary value is now allowed through, no test exercises the boundary. | Write a kill test that hits the exact value the mutant lets through. Re-run mutation; confirm it now kills. |
| **Equivalent mutant** | The mutant is semantically identical to the original. Example: `a * b` → `b * a` (commutative), or `x + 0` → `x - 0`. | Document in `<name>/equivalents.md` with the diff and a one-line justification. Counts as killed for gate purposes. |
| **Untestable defensive code** | The mutant changes a check whose precondition is enforced upstream and which is therefore unreachable in production. Example: `require(x > 0)` mutated to `require(x >= 0)` where `x` is computed as `1 + y` with `y` already ≥ 0. | Document with the upstream invariant. Counts as killed. |
| **Time / oracle / external dependency** | The mutant changes behavior that depends on something tests cannot control (block.timestamp arithmetic the test doesn't `vm.warp` over, oracle staleness paths). | Either add `vm.warp` / mock-oracle coverage to kill it, OR document why the path is exercised at the integration layer. |

The triaged list — survivors with their classification — is the campaign artifact. Commit it:

```
mutation_campaign/<name>/
├── REPORT.md           # high-level summary: kill rate, survivors by class
├── equivalents.md      # equivalent mutants with justification
├── untestable.md       # untestable defensive code with upstream invariants
└── kill-tests/         # the new tests authored to kill real-gap survivors
```

## The RL hardening loop

```
┌────────────────────────────────────────────────────────────────────────┐
│ Round N:                                                               │
│   1. Run mutation campaign with current test suite. Record kill rate.  │
│   2. Triage survivors into {real gap, equivalent, untestable}.         │
│   3. For each real-gap survivor:                                       │
│        a. Open the diff.                                               │
│        b. Author a test that fails on the mutant, passes on original.  │
│        c. Run that test alone against the mutant to confirm it kills.  │
│   4. Re-run campaign. New kill rate ≥ previous? If not, the new test   │
│      wasn't tight — fix it.                                            │
│   5. If kill rate ≥ gate threshold, stop. Otherwise, Round N+1.        │
└────────────────────────────────────────────────────────────────────────┘
```

This is the gradient. Each round shrinks the property gap. Specs that pass mutation testing are far stronger than specs that merely typecheck.

## Gate thresholds (project-wide)

| Code surface | Required kill rate |
|---|---|
| `contracts/lib/*` (math, constants, access control) | **≥ 90%** (after triage) on AOR + ROR + LOR + UOR |
| `contracts/<Organ>.sol` (top-level organs) | **≥ 80%** on AOR + ROR + LOR |
| `contracts/invariants/*` (predicate libraries) | **≥ 90%** — these are the kill set for the runtime invariants; they must themselves be tight |
| Differential / integration test files | n/a (these are the kill set, not the kill target) |

Below the threshold means the property suite is incomplete. The next session should round-trip the loop until the threshold is met.

## Cost notes

- A campaign on a ~250-LOC math library with AOR+ROR+LOR+UOR generates 50-150 mutants.
- Per-mutant time = `forge test` baseline + small fixed overhead ≈ baseline × 1.1.
- With an 18s baseline and 100 mutants, total ≈ 30 minutes wall clock.
- Run in background (`Bash run_in_background: true`), check `tail` of the log file every few minutes.
- Scope test runs as tightly as possible (`--match-path '<files>'`) — every saved second compounds 100×.

## Edge cases

- **Compilation failures.** Some mutants don't compile (e.g., AOR on bytes). Slither-mutate counts these separately from "killed." Treat as killed for the gate.
- **Test flakiness.** A test that occasionally fails under fuzz can spuriously "kill" mutants. Before a campaign, run the test suite three times with `--match-path` scoping; if all three are green, the suite is stable enough.
- **Stateful invariant tests.** These are slow per run. For stateful campaigns, scope to unit + property fuzz tests; let invariants come in as a separate, narrower campaign.
- **Foundry's `via_ir: true`** (this project) makes each mutant compile slower. Expect 1.5-2× the timing of equivalent non-IR projects.

## Why slither-mutate over Gambit

Both tools implement the same mutator family from the paper. Choosing slither-mutate here because:

1. **Python / pip** install — no Rust toolchain required, lighter on disk.
2. **Crytic-compile** integration uses the same compilation pipeline Slither itself uses, so it cooperates with Foundry's via_ir setup out of the box.
3. **Active maintenance** — last release tracks current Slither (0.11.5 as of 2026-05-20).
4. **Same operator set** as Gambit for the mutators we care about (AOR, ROR, LOR, UOR, LIR).

Gambit is the right call if you want a Certora-native flow (each mutant becomes a Certora harness). For the Foundry-first stack here, slither-mutate is the better fit. The technique is the same either way.
