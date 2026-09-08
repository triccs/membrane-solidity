---
name: membrane-build-and-env
description: >-
  Recreate the membrane-solidity build environment from scratch and survive its
  build traps. Load this WHEN: cloning the repo fresh; a build/compile fails
  ("stack too deep", "no default toolchain configured", missing submodule,
  unknown OZ import path); you need to install or verify an optional toolchain
  (Foundry, Quint, Apalache, Lean/elan, Certora, Halmos, slither-mutate);
  `forge build --sizes` exits 1 with "exceed the runtime size limit (EIP-170)"
  and you need to build/test AROUND it (the size-reduction fix itself is
  membrane-launch-campaign); `forge coverage` dies with stack-too-deep; you hit the vendored-vs-submodule
  OpenZeppelin provenance question; or you need to wire the sibling membrane-core
  repo for drift/differential tooling. Trigger phrases: "set up the repo",
  "won't build", "clone with submodules", "via_ir", "build despite EIP-170",
  "which forge version", "install Lean/Quint/Certora".
---

# membrane-build-and-env

Imperative runbook for standing up a working membrane-solidity build and
navigating its known build traps. Run every command from the repo root
`/Users/EBmic/membrane-solidity` unless stated otherwise.

Membrane is a CDP/stablecoin protocol being ported from Rust/CosmWasm
(the sibling `membrane-core` repo) to Solidity. You do NOT need to know
CosmWasm, Quint, or Lean to build and test the Solidity — the optional
toolchains below are only for the formal-verification layers.

## When NOT to use this skill

- **Running scripts / deploying / anvil flow / mainnet checklist** →
  `membrane-run-and-operate`.
- **Measuring things** (coverage numbers, mutation kill-rate, invariant/fuzz
  harness, differential replay) → `membrane-diagnostics-and-tooling`.
- **Fixing the EIP-170 size violations** (the size-reduction effort itself) →
  `membrane-launch-campaign`. This skill only tells you the failure is *expected*
  and how to build around it.
- **Adding/changing a config flag or foundry.toml axis** → `membrane-config-and-flags`.
- **The Rust source-of-truth / branch policy for membrane-core** →
  `membrane-port-semantics`.

---

## 0. TL;DR — minimum path to a green build

```bash
git clone --recurse-submodules <repo-url> membrane-solidity
cd membrane-solidity
foundryup                      # installs/updates forge+cast (CI floats "stable")
forge build                    # ~10 min clean under via_ir; artifacts land in out/
forge test -vvv                # no secrets required
```

`forge build` (plain) SUCCEEDS. `forge build --sizes` FAILS on purpose right
now (EIP-170 — see §4). That failure is a known launch-readiness item, not a
broken checkout.

---

## 1. Clone and submodule provenance (the vendored-OZ trap)

Two of the three `lib/` dependencies are git submodules; the third is
**vendored as committed source files**. Getting this wrong is the #1
first-clone failure.

| `lib/` entry | Kind | Pin | How it arrives |
|---|---|---|---|
| `forge-std` | submodule | v1.16.1 (`620536f…`) | `--recurse-submodules` |
| `openzeppelin-contracts-upgradeable` | submodule | v5.6.1 (`7bf4727…`) | `--recurse-submodules` |
| `openzeppelin-contracts` (plain) | **VENDORED** (959 tracked files, no `.git`) | frozen at the committed snapshot | normal `git clone` (it's just files) |

Verified: `.gitmodules` lists only `forge-std` and
`openzeppelin-contracts-upgradeable`. `lib/openzeppelin-contracts/` has **no
`.git`** and is tracked directly by the outer repo (`git ls-files
lib/openzeppelin-contracts | wc -l` → 959, as of 2026-07-08). Pins for the two
submodules live in `foundry.lock`.

**Trap:** do NOT run `forge install openzeppelin/openzeppelin-contracts` or
try to convert the vendored copy into a submodule. The remapping points at the
vendored path and the frozen snapshot is intentional. `remappings.txt`:

```
forge-std/=lib/forge-std/src/
@openzeppelin/contracts/=lib/openzeppelin-contracts/contracts/
@openzeppelin/contracts-upgradeable/=lib/openzeppelin-contracts-upgradeable/contracts/
```

(The middle line — `@openzeppelin/contracts/` — is the **vendored** path; `remappings.txt`
holds no comments, so the block above is a byte-accurate reproduction of the file.)

### If you already cloned without `--recurse-submodules`

Symptom: unresolved `forge-std/…` or `@openzeppelin/contracts-upgradeable/…`
imports (but plain `@openzeppelin/contracts/…` still resolves, because it's
vendored — a useful discriminator).

```bash
git submodule update --init --recursive
```

Verify all three lib dirs are populated:

```bash
ls lib/forge-std/src lib/openzeppelin-contracts/contracts lib/openzeppelin-contracts-upgradeable/contracts
```

---

## 2. Foundry (forge / cast) — version policy

| Fact | Value (as of 2026-07-08) | Source |
|---|---|---|
| Local `forge --version` | `1.5.1-stable` (commit `b0a9dd9…`) | measured |
| CI Foundry version | floats `stable` (`foundry-rs/foundry-toolchain@v1`, `version: stable`) | `.github/workflows/foundry.yml` |
| Exact forge pin in repo | **none** — `foundry.lock` pins only the two lib submodules, not the forge binary | `foundry.lock` |

```bash
foundryup            # gets current "stable"; matches CI's floating channel
forge --version
cast --version
```

**Risk to know:** because both CI and local track a floating `stable`, a forge
release can change behavior (compiler wiring, `--sizes` accounting, coverage
source-maps) with no pin to fall back to. If a build breaks after a `foundryup`
and nothing in the tree changed, suspect a forge bump first. There is no
committed exact version to reproduce against — treat `1.5.1-stable` as the
last-known-good reference, not a guarantee.

---

## 3. `forge build` — expectations under via_ir

`foundry.toml` compiles with:

| Setting | Value |
|---|---|
| `solc_version` | `0.8.28` |
| `via_ir` | `true` |
| `optimizer` / `optimizer_runs` | `true` / `200` |
| `block_gas_limit` | `9999999999999` (lifted for the 10k-iteration LiqQueue stress port; per-call gas is still asserted ≤600k inside that test) |

- **Clean build:** slow under via_ir. Reported ~9m40s clean (NOT re-measured
  this session — re-time with the command in §Provenance if you need a current
  number). Budget ~10 minutes and don't kill it.
- **Incremental build:** sub-second to a few seconds once `out/` is warm.
- Plain `forge build` exits 0 on the current tree (verified 2026-07-08 — the
  `--sizes` run compiled every artifact successfully; only the size *gate*
  fails, see §4).

---

## 4. `forge build --sizes` FAILS by design (EIP-170)

This is expected right now. Three organs exceed the 24,576-byte runtime limit.

**Verified `forge build --sizes` output, current dirty working tree,
2026-07-08 (numbers move as the bad-debt-waterfall rework lands — re-measure
before quoting):**

| Contract | Runtime bytes | Margin vs 24,576 | Status |
|---|---:|---:|---|
| `Cdp` | 49,802 | −25,226 | **OVER** |
| `LtvDisco` | 48,144 | −23,568 | **OVER** (2026-07-11 refresh; was 47,068 / −22,492) |
| `Transmuter` | 37,910 | −13,334 | **OVER** |
| `LiquidationEngine` | 18,836 | +5,740 | ok |
| `RevenueDistributor` | 13,793 | +10,783 | ok |

> Canonical byte table (with initcode margins + reduction targets): `membrane-launch-campaign` §1.2. These figures are duplicated here for convenience and rot together as the WIP lands — re-measure with `forge build --sizes` and treat §1.2 as source of truth.

Command terminates with exit code **1** and:

```
Error: some contracts exceed the runtime size limit (EIP-170: 24576 bytes)
```

**Trap — piping masks the failure.** `forge build --sizes | tail` returns the
*pipe's* exit code (0), hiding the error. If you script a size check, don't
pipe, or use `set -o pipefail`:

```bash
set -o pipefail
forge build --sizes            # exit 1 today; you WANT to see that non-zero
```

**Implications:**
- CI `.github/workflows/foundry.yml` Build step runs `forge build --sizes`, so
  it currently gates on size and would go red on this tree. This is a tracked
  launch-readiness item, not a checkout problem.
- To build/test without the size gate, use plain `forge build` / `forge test`.
- The size-reduction effort itself → `membrane-launch-campaign`. The anvil/
  deploy workaround for oversized runtime code → `membrane-run-and-operate`.

---

## 5. `forge test` — no secrets required

```bash
forge test -vvv
```

Verified: CI runs `forge test -vvv` with no secrets and no env setup beyond
Foundry + submodules (`.github/workflows/foundry.yml`). The only workflow that
needs a secret is Certora (`CERTORA_KEY`), and it *skips itself* when the key
is absent (`.github/workflows/certora.yml`). Nothing in the Foundry test path
reads an API key, RPC URL, or private key.

### Multicall3 etch trap (local anvil only)

`script/DeployLocalExtras.s.sol` etches the **canonical Multicall3 runtime
bytecode** at `0xcA11bde05977b3631167028862bE2a173976CA11` via `vm.etch`,
rather than compiling Multicall3 from source. Reason, verbatim from the script
`@dev`: the canonical Multicall3 source is solc 0.8.12 and *cannot compile*
under this repo's solc 0.8.28 / default-EVM settings because **`block.difficulty`
is a hard error post-Paris**. The etch path is idempotent (a code-length guard
makes a second call a no-op) and is PORT-ONLY tooling excluded from parity
audits. Public chains already have Multicall3 at that address, so `run()` is a
no-op there. Exercised end-to-end by `test/DeployLocalExtras.t.sol`
(`test_Etch_InstallsWorkingMulticall3`). Full deploy/anvil flow →
`membrane-run-and-operate`.

---

## 6. Coverage build trap (stack-too-deep → `--ir-minimum`)

Do NOT run bare `forge coverage`. Coverage instrumentation adds source-map
stack slots that push wide-state functions over the EVM stack limit, producing
**stack-too-deep** in `contracts/Acquisition.sol` (~line 407) and the
V3PoolSelector IR path. Use the shipped runner, which forces `--ir-minimum`:

```bash
./scripts/coverage.sh          # = forge clean && forge coverage --ir-minimum --no-match-coverage 'test/|script/'
```

CI applies the same `--ir-minimum --no-match-coverage 'test/|script/'` flags
(`.github/workflows/foundry.yml`). Interpreting coverage *numbers* / thresholds
→ `membrane-diagnostics-and-tooling`.

### Stale root `lcov.info` trap

The repo root ships an `lcov.info` **dated May 9 (2026)** — verified stale as
of 2026-07-08. NEVER read it as current coverage; regenerate via
`./scripts/coverage.sh` first. It predates hundreds of subsequent edits.

---

## 7. via_ir stack-too-deep — fix patterns

When your own contract edit trips `CompilerError: Stack too deep` (via_ir is
already on, so you're past the easy wins), the patterns used across this repo:

1. **Scope-block locals** — wrap intermediate computations in `{ ... }` so their
   stack slots are freed before the next block. Cheapest fix; try first.
2. **Extract to an `internal`/`library` helper** — move a sub-computation into a
   pure/`internal` function so its locals live in a separate frame. This repo
   pushes heavy math into pure libraries under `contracts/lib/` (e.g.
   `CdpFixedRate.sol`, `Math.sol`) partly for exactly this reason.
3. **Struct-pack call arguments** — collapse many parameters/locals into a single
   memory struct passed by reference instead of many stack values.

Any new `contracts/lib/` math helper is also a change-control gate — see
`formal-verification` (the merge gate on `contracts/lib/`) before landing one.

---

## 8. Optional toolchains (formal-verification layers)

None of these are needed for `forge build` / `forge test`. Install only the
layer you're working on. Install + verify pairs:

| Toolchain | Install | Verify | Local status (2026-07-08) |
|---|---|---|---|
| **Quint** (spec typecheck/run) | `npm i -g @informalsystems/quint` | `quint --version` → `0.32.0` | present, 0.32.0 |
| **Apalache** (Quint model checker) | JDK 17+ then the Apalache release; needs a JDK 17+ on PATH | `apalache-mc version` | UNVERIFIED — not probed this session |
| **Lean 4** (Math.sol theorems) | `elan` toolchain manager (installs the pinned Lean) | `cd specs/lean && lake --version` (bare `lean --version`/`lake --version` outside the project errors "no default toolchain configured" — see the trap below; `elan default stable` fixes it) | elan 4.2.1; lean+lake present |
| **Certora CLI** (`.spec` verification) | `pip install certora-cli` + export `CERTORAKEY` | `certoraRun --version` | **NOT installed locally** |
| **Halmos** (symbolic) | `pip install halmos` | `halmos --version` | **NOT installed locally** — mirrored as Foundry fuzz, so optional |
| **slither-mutate** (mutation) | isolated venv (see below) | `slither --version` → `0.11.5` (slither-mutate has no `--version`; it shares the `slither-analyzer` package version — bare `slither-mutate --version` errors "codebase required", exit 2) | present in a venv; path machine-specific |

### Lean specifics (the pin that rots)

- Toolchain pin: `specs/lean/lean-toolchain` → `leanprover/lean4:v4.13.0`.
- Mathlib pin: in `specs/lean/lakefile.lean`, `require mathlib from git … @
  "v4.13.0"` — pinned to a **git tag**, not a commit hash. There is **no
  committed `lake-manifest.json`** (verified absent 2026-07-08), so the tag in
  `lakefile.lean` is the single source of the Mathlib version.
- Build: `cd specs/lean && lake build`.
- **Trap — `no default toolchain configured`:** if `elan` was installed with
  `--default-toolchain none` (as CI does), `lean --version` outside the project
  errors. Fix: `elan default stable`, or just build from inside `specs/lean/`
  where the `lean-toolchain` file selects the version.
- **Trap — Mathlib bumps break proofs.** This pin needs *active maintenance*: a
  Mathlib update has previously required proof repair. The update procedure is
  documented in `lakefile.lean` header comments (`lake update mathlib` → capture
  the new rev → update the tag → sync `lean-toolchain`). Do not bump casually.
- Lean CI fires only on changes to `contracts/lib/Math.sol`, `specs/lean/**`, or
  `.github/workflows/lean.yml` itself (`.github/workflows/lean.yml` `paths:`).

### slither-mutate venv

Verified present at `~/.venvs/slither/bin/slither-mutate`, version **0.11.5**
(2026-07-08). **This exact path is machine-specific** — it's a personal venv,
not committed to the repo. On a fresh machine, create your own isolated venv
(keep it out of the Foundry env to avoid dependency clashes) and install
`slither-analyzer`. Mutation *method and how to read kill-rate* →
`membrane-diagnostics-and-tooling` and the `formal-verification` skill
(`references/mutation-method.md`).

### Certora

Certora needs `CERTORAKEY` in the environment. Confs live in `certora/conf/`
(`Fee`, `Interest`, `Isqrt`, `LiqFeeCap`, `MulRatio`, `VaultRate`, `Waterfall`).
CI (`.github/workflows/certora.yml`) auto-skips with a warning when
`CERTORA_KEY` is unset, so absence never fails a PR.

---

## 9. Sibling `membrane-core` repo (Rust source of truth)

Drift and differential tooling expect the Rust repo checked out **as a sibling
directory**.

| Fact | Value | Source |
|---|---|---|
| Expected local path | `/Users/EBmic/membrane-core` (sibling of this repo) | verified present |
| Canonical branch | `new-age-cdp` | verified checked out locally |
| Canonical tip | `c87c2ff70035603998fdb9d7d77d07b68339d8df` | verified 2026-07-08 |

Branch policy, the "SPEC amendments win over Rust where they diverge" rule, and
"never treat a dirty membrane-core working tree as canonical" → owned by
`membrane-port-semantics`. Do not restate those rulings here; wire the repo and
defer.

**Known drift-CI defect — flag, do NOT route around.** `.github/workflows/drift.yml`
checks out `membrane-core` with **no `ref:`**, so CI pulls its *default branch*
(`main`, ~11 months stale as of 2026-07-08) rather than the canonical
`new-age-cdp` tip. This means the automated Quint baseline-tree parity check
(`membrane-core/specs/quint/** ⊆ membrane-solidity/specs/quint/**`, subtrees
`lib organs shared infrastructure compositions tests`, with `solidity_lift/`
allowed only on the Solidity side) diffs against a stale core. Treat a green
drift check as necessary-not-sufficient. Fixing the workflow is a change-control
item, not something to silently patch — see `membrane-change-control`.

---

## 10. First-clone smoke checklist

Run top to bottom; each line should pass before the next.

- [ ] `git submodule status` → `forge-std` and `openzeppelin-contracts-upgradeable` present, no `-`/`+` prefix
- [ ] `ls lib/openzeppelin-contracts/contracts` → non-empty (vendored files present)
- [ ] `forge --version` → prints (matches CI `stable`)
- [ ] `forge build` → exits 0 (budget ~10 min clean)
- [ ] `forge build --sizes` → exits **1** with the EIP-170 error (expected — §4)
- [ ] `forge test -vvv` → passes, no secrets
- [ ] `ls -d ../membrane-core` → sibling Rust repo present (for drift tooling)

---

## Provenance and maintenance

Every volatile claim above, with a one-line re-verification command. Re-run
before trusting a number older than the "as of 2026-07-08" stamp; the working
tree is under active rework.

| Claim group | Re-verify command |
|---|---|
| Submodule vs vendored provenance & pins | `cat .gitmodules foundry.lock; git ls-files lib/openzeppelin-contracts | wc -l` |
| Remappings / compiler settings | `cat remappings.txt foundry.toml` |
| Local forge version + CI floats stable | `forge --version; grep -n version .github/workflows/foundry.yml` |
| Clean-build time (~9m40s, not re-measured) | `forge clean && time forge build` |
| EIP-170 sizes + exit 1 | `set -o pipefail; forge build --sizes; echo "exit=$?"` |
| Coverage runner / stale lcov | `cat scripts/coverage.sh; ls -l lcov.info` |
| Toolchain versions present | `quint --version; elan --version; (cd specs/lean && lake --version); ~/.venvs/slither/bin/slither --version` (bare `lean --version` errors "no default toolchain configured" outside the project — run lake from `specs/lean/` or `elan default stable` first; `slither-mutate` has no `--version` — use `slither`) |
| Lean + Mathlib pins | `cat specs/lean/lean-toolchain; grep -n mathlib specs/lean/lakefile.lean; ls specs/lean/lake-manifest.json` |
| Certora / Halmos absent locally | `command -v certoraRun halmos || echo "absent"` |
| Sibling membrane-core tip/branch | `git -C ../membrane-core rev-parse --abbrev-ref HEAD; git -C ../membrane-core rev-parse HEAD` |
| drift.yml stale-default-branch defect | `grep -n -A6 'Checkout (Core)' .github/workflows/drift.yml` (confirm no `ref:`) |
