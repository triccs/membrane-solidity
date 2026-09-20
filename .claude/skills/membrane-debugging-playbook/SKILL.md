---
name: membrane-debugging-playbook
description: >-
  Symptom-to-fix runbook for the membrane-solidity repo's recurring failure modes. Load this
  the moment a build, test, or deploy misbehaves and you need to know WHICH trap you hit and the
  exact command that discriminates it — before you start changing code. Concrete triggers:
  "CompilerError: Stack too deep" / stack-too-deep under via_ir (this is the FIRST stop for that error —
  discriminate a coverage-only non-issue, fixed with `--ir-minimum`, from a real `forge build` failure;
  the via_ir code-shape fix patterns then live in membrane-build-and-env §7); "some contracts exceed the
  runtime size limit (EIP-170: 24576 bytes)" on `forge build --sizes` — to tell the known
  Cdp/LtvDisco/Transmuter trio from a NEW over-size regression and unblock locally (the mainnet
  size-reduction plan is membrane-launch-campaign); a unit test is green but the same flow
  reverts on anvil/mainnet (suspected mock tautology); a cross-organ call reverts with
  `NotPositionsContract` or another wiring/auth error that no single unit test caught; "differential
  trace missing (skipped)" in test output; confusion about `cache/test-failures` or `forge test --rerun`;
  clean-clone / submodule / vendored-OZ build breakage; Multicall3 / `block.difficulty` compile error;
  a shell gate script (drift check) silently passing or dying on an apostrophe; or you are decoding a
  `-vvvv` trace / a custom-error selector / an `InvariantId` failure in this repo. Also load it when you
  suspect a "compute-but-no-transfer" (accounting mutation with no paired bounded transfer/mint/burn) bug.
---

# Membrane debugging playbook

Imperative triage for this repo's known failure modes. Every command runs from repo root
`/Users/EBmic/membrane-solidity`. Match your symptom in the master table, jump to the trap section,
run the **discriminating experiment**, then apply the fix pattern. Volatile facts are dated
`(as of 2026-07-08)`; re-verify them with the commands in **Provenance and maintenance** before
quoting them onward.

**Term glossary (defined once):**
- **organ** — one deployed protocol contract (Cdp, Transmuter, LtvDisco, LiquidationEngine,
  RevenueDistributor, LiqQueue, …). The full system is 21 organ contract types wired together at deploy time (count: `new X(` in `script/DeployFullSystem.s.sol`; see membrane-launch-campaign).
- **via_ir** — Foundry's Yul/IR compilation pipeline (`via_ir = true`, `foundry.toml`). Required for
  this repo's wide state structs; also the source of the stack-too-deep and coverage traps below.
- **EIP-170** — the 24,576-byte deployed-runtime-bytecode cap. Several organs breach it (see T2).
- **conformance gate / deploy sim** — a `forge script` that instantiates the whole organ graph and
  ends in `require()`-based `_assertConformance` checks; catches cross-organ wiring bugs unit tests miss.
- **differential trace replay** — Foundry tests that replay Quint-spec-generated JSON traces to prove
  the port matches the spec state-machine (Quint = the formal spec language; specs live in `specs/quint/`).

## When NOT to use this skill

- Running a **security audit pass** (hunting exploitable vulns, severity ratings, findings write-up) →
  use **evm-defi-audit** (repo-local). This playbook only cross-references its method for the one bug
  *class* (compute-but-no-transfer) that also shows up as a debugging symptom.
- Asking **"was this problem already fought / investigated / reverted?"** (root-cause history, dead
  ends, why a design was rejected) → use **membrane-failure-archaeology**.
- Deciding **whether a change is allowed / how it merges / which gate applies** → use
  **membrane-change-control**. This skill helps you diagnose; it never authorizes routing around a gate.
- The actual EIP-170 **size-reduction plan** for mainnet → use **membrane-launch-campaign** (T2 only
  gets you *unblocked locally*, not shipped).

## Where to look first (repo-specific trace anatomy)

Before matching a trap, orient with these repo facts:

| You see… | What it is here | First move |
|---|---|---|
| A bare 4-byte selector / named `revert CustomError()` in a `-vvvv` trace | Custom errors are declared **per-organ, at the top of each contract file** (e.g. `contracts/LtvDisco.sol` ~57 errors, `Transmuter.sol` ~44, `Cdp.sol` ~43), plus a few in `contracts/lib/*` — NOT in one central Errors.sol | `grep -rn 'error <Name>' contracts/` to find the declaration + its NatSpec |
| An invariant test fails naming a symbol like `CDP_...` / `TRANSMUTER_...` | Invariant IDs are enum members of `InvariantId` in `contracts/invariants/Invariants.sol` (the `_SENTINEL_END` marker must stay last) | Read the enum + the per-organ predicate lib `contracts/invariants/<Organ>Invariants.sol` |
| `forge test` seemed to only run a few tests | `forge test --rerun` reads `cache/test-failures` (see T6) | Confirm intent; run full `forge test -vvv` to reset |
| A whole gate "passed" but you expected work | A skipped/short-circuited script (T5 differential, T9 drift gate) | Grep the run log for skip/warn lines before trusting green |

Run failing tests verbosely for the trace: `forge test --match-test <name> -vvvv`.

## Master symptom → trap table

| ID | Symptom (what you literally see) | Trap | Is it a real bug to fix? |
|---|---|---|---|
| **T1** | `CompilerError: Stack too deep` on `forge build` or `forge coverage` | via_ir stack limit | No if coverage-only; a code-shape fix if on `forge build` |
| **T2** | `Error: some contracts exceed the runtime size limit (EIP-170: 24576 bytes)` on `forge build --sizes` | EIP-170 over-size | Known/accepted for the Cdp/LtvDisco/Transmuter trio; a **new** over-size contract IS a regression |
| **T3** | Unit test green, same flow reverts on anvil/mainnet | Mock tautology (compute-but-no-transfer) | **Yes** — production logic or the mock is wrong |
| **T4** | Cross-organ call reverts `NotPositionsContract` (or similar auth) that no unit test caught | Wiring/auth mismatch | **Yes** — deploy wiring bug |
| **T5** | `differential trace missing (skipped)` in test output, suite still green | Silent differential-replay skip | Not a code bug, but your L6 evidence is fake — treat as untested |
| **T6** | `forge test --rerun` runs a stale/tiny set; `cache/test-failures` lists failures | Rerun-cache misread | Usually **no** (tied to dirty tree) — re-run against clean state before believing it |
| **T7** | Clean clone won't build; missing OZ / forge-std / submodule paths | Submodule + vendored-OZ layout | No (env), but silent vendored-OZ edits ARE a supply-chain trap |
| **T8** | Multicall3 won't compile: `block.difficulty` error | Post-Paris source under 0.8.28 | No — use the etch pattern |
| **T9** | A gate script (drift check) "passes" doing nothing, or dies `xargs: unterminated quote` | Apostrophe kills shell gate under `set -e` | **Yes if you reintroduce it** — the gate silently protects nothing |
| **T11** | `Error (8936): Invalid character in string. If you are trying to use Unicode characters, use a unicode"..." string literal.` | A non-ASCII char (`—`, `⇒`, `×`, `≈`) inside a plain Solidity string literal — almost always an `assert*` message | No — transliterate to ASCII inside the literal, or use `unicode"..."` |
| **T10** | `Internal compiler error (CompilerStack.cpp:1417): Assembly exception for bytecode: Tag too large for reserved space` — names NO file | One TEST CONTRACT carries too many cases for solc 0.8.28 + via_ir | No — split the contract (see T10) |

---

## T1 — Stack too deep under via_ir

**Story.** `foundry.toml` runs `via_ir = true` (needed for wide state structs in Acquisition / Auction /
Vesting). The Yul stack still overflows on very wide functions and on coverage instrumentation, which
adds extra source-map slots. This surfaced twice: the CDP math helpers had to be lifted out of the main
contract, and `forge coverage` blows up unless run in minimum-IR mode.

**Discriminating experiment.**
```bash
forge build 2>&1 | grep -i "stack too deep"     # (A) fails here → real code-shape problem
bash scripts/coverage.sh 2>&1 | grep -i "stack" # (B) only coverage fails → tooling, use the script
```
- Branch **(A)** (fails on plain `forge build`): the function/library genuinely needs restructuring.
- Branch **(B)** (builds fine, only `forge coverage` overflows): a known tooling limit, not a code bug.

**Fix patterns actually used in this repo:**
1. **Helper-library split.** Move `internal pure`/`internal view` helpers into a `using X for …`
   library so the parser stack stays shallow. Canonical example: `contracts/lib/CdpInternal.sol` — its
   header states it carries the pure/structural helpers "out of the main contract so the parser stack
   stays comfortable while `via_ir = true` is on."
2. **Function extraction in deploy scripts.** Split a large-struct block into its own `internal`
   function to keep `run()` under the stack limit — e.g. `_deployAcquisition` in
   `script/DeployFullSystem.s.sol` ("its three constructor structs are large").
3. **Coverage: use `--ir-minimum` via the wrapper.** Never call `forge coverage` bare. Run
   `bash scripts/coverage.sh` — it does `forge clean && forge coverage --ir-minimum
   --no-match-coverage 'test/|script/'`. Source maps are slightly less precise under `--ir-minimum`;
   line/branch numbers stay accurate (see the script header comment).

---

## T2 — `forge build --sizes` fails (EIP-170 over-size)

**Story.** Three organs exceed the 24,576-byte runtime cap. `forge build --sizes` therefore exits
non-zero — and `.github/workflows/foundry.yml` runs that exact command. This is a **known, accepted
condition** at HEAD, not a fresh break: the deploy tooling routes around it at execution time. It is
NOT fixed by this skill.

**Sizes (as of 2026-07-08; LtvDisco dirty refreshed 2026-07-11):**

| Organ | Runtime size (HEAD `04ba404` / dirty working tree) | Over by (dirty) |
|---|---|---|
| `Cdp` | ~46.6 KB / ~49.8 KB | ~25 KB |
| `LtvDisco` | ~42.3 KB / ~48.1 KB | ~23.6 KB |
| `Transmuter` | ~34.9 KB / ~37.9 KB | ~13.3 KB |

Dirty-tree figures reconcile with membrane-architecture-contract §6 and the canonical
byte table in membrane-launch-campaign §1.2 (source of truth; LtvDisco grew +1,076 B
to 48,144 B on 2026-07-11 — re-verify: `forge build --sizes`).

**Discriminating experiment.**
```bash
forge build --sizes 2>&1 | grep -iE "exceed|Cdp|LtvDisco|Transmuter"
```
- If the only over-limit contracts are the **known trio** (Cdp / LtvDisco / Transmuter): expected —
  proceed with the local workaround below.
- If a **different or new** contract is over-limit: that is a real regression you introduced — reduce
  its size now, do not route around it.

**Local workaround (to keep working, NOT the mainnet fix).** Deploy against a node with the cap lifted:
```bash
anvil --code-size-limit 49152          # lift EIP-170 on the node (49152 = 2x the cap)
forge script <YourScript> --disable-code-size-limit   # and on the script side
```
Both are already wired in `script/anvil-test.sh` (`anvil … --code-size-limit 49152`, then the forge
script with `--disable-code-size-limit`). Its header documents the rationale ("known dev-time overhead
… standard handling pattern for forge scripts that touch the full graph").

**The real fix (size reduction for a green CI + mainnet deploy) is out of scope here → membrane-launch-campaign.**

---

## T3 — Test green but production broken (mock tautology / compute-but-no-transfer)

**Story (the disco double-transfer, cost: a guaranteed mainnet revert masked by a passing suite).**
`RevenueDistributor.distribute()` moved CDT to the LtvDisco sink with `safeTransfer(disco, x)` and *then*
called the sink's `addExcessYield(x)`. But the real `LtvDisco.addExcessYield` **pulls** via
`safeTransferFrom(msg.sender, address(this), amount)` (`contracts/LtvDisco.sol:1418`) — so value would
move **twice**, and with no allowance set the pull would **revert in production**. Unit tests were green
only because `MockDisco.addExcessYield` recorded `totalReceived += amount` and never pulled — a mock that
encoded the wrong assumption. Logged as evm-defi-audit Debug find #27.

**Discriminating experiment — does the real callee PULL or RECEIVE?**
```bash
# 1. Look at the real sink you're calling. Does it pull its own funds?
grep -n "safeTransferFrom(msg.sender" contracts/LtvDisco.sol   # addExcessYield at ~1414 (pull at ~1418) → PULLS
# 2. Look at how the caller feeds it.
grep -n "_creditDisco\|forceApprove\|safeTransfer(" contracts/RevenueDistributor.sol
```
- Real callee **pulls** (`safeTransferFrom(msg.sender, …)`) → the caller must `forceApprove` then call,
  and must **NOT** also `safeTransfer`. If the caller does both, that is the bug.
- Real callee **receives** (expects funds already sent) → the caller must `safeTransfer` first and must
  NOT approve. Mismatch either way = the bug.

Confirm the mock is faithful: a mock for a pull-style sink MUST pull. In this repo the fixed
`MockDisco` (in `test/RevenueDistributor.t.sol`) holds an `IERC20 _cdt` + `setCdt`, and its
`addExcessYield` does `_cdt.transferFrom(msg.sender, address(this), amount)` "Production-faithful."

**Fix pattern.** Route pull-style sinks through the approve-then-pull helper: `_creditDisco`
(`contracts/RevenueDistributor.sol:1051`) does `forceApprove` + let the sink pull, mirroring the
already-correct `_creditTrancheRevenue` path. Then add a **conservation assertion** to the test
(`balanceOf(sink)` increases by exactly one portion; `rdBefore - rdAfter == routed portions`) so
push/pull drift fails on day one. Restoring the old `safeTransfer` must make the faithful mock
under-receive / revert (negative control).

**This is an instance of the dominant bug class in this repo — see "Omission-detection discipline" below.**

---

## T4 — Cross-organ auth revert (`NotPositionsContract` class): wiring bug invisible to unit tests

**Story.** Each unit test wires its *own* isolated organ stack, so a mismatch in who-calls-whom is
invisible to them. On the real graph, `LiqQueue.liquidate` is called by the **LiquidationEngine**, not
the CDP — but the queue was once initialized with the CDP as its `positionsContract`, so every queue
liquidation would revert `NotPositionsContract()` (`contracts/LiqQueue.sol:264`, guard at `:653`) on
mainnet. Separately, the full 20-organ deploy surfaced missing CDT `BURNER_ROLE` grants to LiqQueue and
RevenueDistributor that the narrower core deploy never needed.

**Discriminating experiment — run the deploy-conformance sims (they catch what units can't):**
```bash
forge script script/DeployLiquidationCore.s.sol   # core slice
forge script script/DeployFullSystem.s.sol        # full 20-organ graph
```
Each ends in a `require()`-based `_assertConformance` block. A revert there means a wiring bug. The
core script asserts, among others (`script/DeployLiquidationCore.s.sol:242-246`):
```
require(queuePositionsContract == address(engine), "DEPLOY: LiqQueue.positionsContract must be the engine");
require(address(engine.liqQueue())   == address(liqQueue), "...");
require(address(engine.positionView())== address(cdp), "...");
```
- Deploy sim **reverts** → read the failing `require` string; it names the exact mis-wire (who should
  call/own/hold-role for whom). Fix the wiring, re-run the sim.
- Deploy sim **passes** but a unit test still reverts on auth → the bug is inside a single organ's own
  access control, not cross-organ wiring; grep the error name and read the guard.

**Fix pattern.** Correct the wiring/role grant in the deploy script, then let the conformance
`require` prove it. New cross-organ auth edges must be added to the relevant `_assertConformance` so the
CI deploy-sim gate protects them (this is a bug-to-hardening gate — see membrane-change-control).

---

## T5 — `differential trace missing (skipped)` — a suite that is green for the wrong reason

**Story.** The differential replay tests (`test/differential/CdpTraceReplay.t.sol:92`,
`LtvDiscoTraceReplay.t.sol:111`) consume Quint-generated JSON trace fixtures. Those fixtures are
`.gitignore`d and regenerated by a sibling-repo script. When a fixture is **absent**, the test emits
`emit log_named_string("differential trace missing (skipped)", path)` and **passes**. So an upstream
trace-generation failure does not fail the suite — your strongest "port matches spec" evidence silently
evaporates while everything looks green.

**Discriminating experiment.**
```bash
forge test --match-path 'test/differential/*.t.sol' -vv 2>&1 | grep -i "differential trace missing"
ls test/differential/traces/    # are the fixtures actually present?
```
- Match found / `traces/` empty → the L6 replay **did not run**. Do not claim differential coverage.
- No match and fixtures present → replay actually executed; the green is real.

**Fix pattern.** Regenerate the fixtures before trusting the layer. The generator lives in the sibling
`membrane-core` repo and hardcodes a developer home path
(`SOLIDITY_ROOT="${SOLIDITY_ROOT:-/Users/EBmic/membrane-solidity}"`), so on any other machine you MUST
export `SOLIDITY_ROOT` pointing at this repo, or it no-ops into the wrong location. See
`test/differential/README.md` for the regeneration flow. (Diagnostics depth → membrane-diagnostics-and-tooling.)

---

## T6 — `cache/test-failures` and `forge test --rerun` misread

**Story.** `forge test --rerun` re-runs only the tests recorded in `cache/test-failures` — a
pipe-delimited list written by the last local `forge test`. That file is tied to whatever working tree
was checked out then. This repo's tree is heavily dirty (hundreds of modified files vs HEAD, as of
2026-07-08), so the cached failures may reflect in-progress edits, not a clean-HEAD regression.

**Discriminating experiment.**
```bash
cat cache/test-failures    # e.g. test_A|test_B|test_C — pipe-delimited, no newline
# Re-run those tests explicitly, then decide against clean state:
forge test --match-test "test_Liquidate_BadDebt_RoutesToCascade" -vvvv
```
- Fails on a clean checkout of HEAD too → genuine regression, debug it.
- Fails only against the dirty tree → it belongs to the in-flight change; fix or set it aside with the
  change, don't file it as a HEAD regression.

**Fix pattern.** Don't quote `cache/test-failures` as a bug report. Reset your picture with a full
`forge test -vvv`; use `--rerun` only as a fast inner loop while iterating on the *same* tree state.

---

## T7 — Clean-clone / submodule / vendored-OZ build failures

**Story.** Dependency layout is mixed, which trips fresh clones and hides provenance:

| Dependency | How it's vendored | Trap |
|---|---|---|
| `lib/forge-std` | real git submodule (pinned tag) | needs `--recurse-submodules` |
| `lib/openzeppelin-contracts-upgradeable` | real git submodule (pinned tag) | needs `--recurse-submodules` |
| `lib/openzeppelin-contracts` (non-upgradeable) | **committed inline (~959 regular files), NOT a submodule, NOT in `foundry.lock`** | `forge update`/lockfile tooling is **blind** to it; a silent edit to vendored OZ source would not show up in the submodule-pin workflow |

**Discriminating experiment / recreate from scratch.**
```bash
git clone --recurse-submodules <repo>     # or, after a plain clone:
git submodule update --init --recursive
forge build                                # first build auto-resolves any missing submodule
```
- Build fails on missing `forge-std`/OZ-upgradeable paths → submodules not fetched; run the
  `submodule update` line.
- Build fails on `@openzeppelin/contracts/…` paths → the **vendored** copy is missing/edited; it is
  supposed to be committed inline (`remappings.txt` points at `lib/openzeppelin-contracts/contracts/`).
  If it's mysteriously changed, suspect a silent local edit — diff it against upstream `5.6.1`.

**Note.** A cold `forge build` (no `out/`/cache) takes ~9–10 minutes here (187 sources, via_ir,
optimizer). The incremental cached build is sub-second. Full env recreation → membrane-build-and-env.

---

## T8 — Multicall3 compile failure (`block.difficulty`)

**Story.** Anvil-local tooling needs Multicall3 at its canonical address. Its real source is Solidity
0.8.12 and uses `block.difficulty`, which is a **hard compile error** under this repo's 0.8.28 /
post-Paris settings. So you cannot compile the source into the local stack.

**Discriminating experiment.**
```bash
grep -n "block.difficulty\|etch\|Multicall3" script/DeployLocalExtras.s.sol
```
If you're staring at a `block.difficulty` compile error while trying to add Multicall3, this is it.

**Fix pattern.** Do **not** compile the source — `vm.etch` the canonical runtime bytecode at the
well-known Multicall3 address, exactly as `script/DeployLocalExtras.s.sol` does (it stores the verbatim
`eth_getCode` runtime bytecode and etches it; idempotent no-op on any real chain that already has it).
This is anvil-only PORT tooling, excluded from parity audits.

---

## T9 — Apostrophes break a shell gate under `set -e` (the drift-gate story)

**Story.** `specs/scripts/check_drift.sh` (the SPEC_MAP drift gate, run by `.github/workflows/drift.yml`)
once trimmed table cells with `echo "$cell" | xargs`. `xargs` parses its input as shell words, so an
apostrophe in any SPEC_MAP source/note cell (e.g. "every organ's safety") threw
`xargs: unterminated quote` and, under `set -e`, **killed the whole gate before the real drift check
ever ran** — the parity gate was silently doing nothing. The header comment at
`specs/scripts/check_drift.sh:16-20` records this; the fix is a quote-safe parameter-expansion `trim()`
(`:21-24`).

**Discriminating experiment.**
```bash
bash specs/scripts/check_drift.sh 2>&1 | tail -20   # does it reach the drift check, or die early?
grep -n "xargs\|trim()" specs/scripts/check_drift.sh # any new echo|xargs reintroduced?
```
- Output shows `xargs: unterminated quote` or the script exits before Part 2 → an apostrophe (or any
  quote char) in a SPEC_MAP cell is killing it under `set -e`.
- Reaches the actual line-range/drift comparison → healthy.

**Fix pattern.** Trim with pure parameter expansion, never `echo | xargs`, in any gate script that
consumes human-written cells:
```bash
trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }
```
General principle: gate scripts run under `set -e`; a single unhandled shell-parse error makes the gate
pass-by-dying. Prefer expansion/`printf` over `echo`, and quote everything.

**Related standing issue (flag, don't route around).** `.github/workflows/drift.yml` checks out the
sibling `membrane-core` repo with **no `ref:`** (`drift.yml:23-28`), so it pulls membrane-core's
**default branch**, not the canonical parity branch `new-age-cdp`. The default branch is ~11 months
stale (as of 2026-07-08), so the Quint baseline-tree parity check compares against outdated specs. This
is a known open issue — raise it through membrane-change-control; do not silently "fix" it by editing
the workflow without change-control sign-off.

---

## T10 — `Tag too large for reserved space` (solc ICE, no file named)

**Symptom.** `forge build` dies with:
`Error: Internal compiler error (/solidity/libsolidity/interface/CompilerStack.cpp:1417):Assembly exception for bytecode: Tag too large for reserved space`
It names **no file, no line, no contract** — which is what makes it look catastrophic. It is not.

**Cause.** A single contract has accumulated more jump tags than solc 0.8.28 reserves for
them under `via_ir`. In this repo it is essentially always a **test** contract that has grown
too many cases sitting on top of a large `setUp()` fixture — not a `contracts/` source file,
and not a bug in the code under test.

**Fix.** Split the test contract: move the fixture (state, `setUp`, helpers) into an
`abstract contract XBase is Test`, then put the cases across 2-3 small concrete contracts
inheriting it. Move the test bodies VERBATIM — the point is to keep the evidence identical
and only change how it is packaged.

**Discriminating it from T1/T2.** T1 (`Stack too deep`) names a function; T2 (EIP-170) names
contracts and byte counts; T10 names nothing at all.

**Ranking suspects — rank by CONTRACT SIZE, not by how much you changed.** This is the part
that costs a cycle if you get it backwards. A brand-new 600-line test file is NOT automatically
the culprit, and splitting it may not help; a **+35-line edit to an existing ~1000-line test
contract** is far more likely to be what tipped the limit. List every test file that changed
since the last green build, sort by the size of the largest contract in each, and suspect the
top of that list first.

**Bisecting it cheaply.** The ICE aborts before artifacts are written, so every attempt pays a
full ~15-25 min via_ir compile — do not brute-force it. Two moves that pay for themselves:
(1) if `contracts/` is unchanged since a known-green build, the culprit is a TEST file by
elimination — no build needed to establish that; (2) use `forge build --skip <basename>` to
exclude suspects non-destructively instead of moving files around, and halve the candidate set
per build.

> **Incident.** First hit on the single-CuratorVault incentive integration (`6603ada4`) — the
> cases were split across contracts and the build went green. Hit again 2026-09-18 while adding
> two ~600-line N12 regression suites AND making a +35-line fixture repair to the ~1000-line
> `UsdcBlacklistAuctionTest`. The wrong guess was made first: both new suites were split, the
> build stayed red, and a `--skip`-based bisect then showed the culprit was the *repaired*
> file — the big pre-existing contract that a small edit had tipped over, not the new code.
> Cost: two full compiles. Rank by contract size first.

---

## T11 — `Invalid character in string` (non-ASCII in a Solidity string literal)

**Symptom.** `forge build` fails with `Error (8936): Invalid character in string. If you are
trying to use Unicode characters, use a unicode"..." string literal.` It DOES name the file,
line and column, so it is cheap to fix — the cost is that it usually appears in a batch and
each round trip is a full via_ir compile.

**Cause.** Solidity's plain `"..."` literal accepts ASCII only. An em dash, `⇒`, `×`, `≈`, a
curly quote — the characters that make prose readable — are legal in comments and NatSpec but
illegal in a string. In this repo they arrive in `assertEq(..., "message")` third arguments,
because the house style writes assertion messages as sentences.

**Fix.** Transliterate inside the literal (`—`→`-`, `⇒`→`=>`, `×`→`x`, `≈`→`~`), or make it a
`unicode"..."` literal. Do NOT strip the characters from comments and NatSpec — they are fine
there, and that is where the prose belongs.

**Do it in one pass.** solc reports only the first few, so fixing them one at a time costs a
15-25 min compile each. Sweep every file you touched with a script that rewrites non-ASCII
ONLY inside double-quoted spans on non-comment lines, then build once. Bitten twice in one
session (2026-09-18) — the second time after a compile had already been spent on the first.

---

## Omission-detection discipline (the dominant bug class here)

The single most common serious bug in this port is **compute-but-no-transfer**: an accounting mutation
(`p.amount ±`, `creditMinted ±`, `debt_total ±`) with **no paired, amount-bounded** ERC20/mint/burn — or
its mirror, a transfer that isn't bounded by the amount just computed (T3 is one instance; C3
over-seizure was another). The Quint spec is a state-machine abstraction that elides token movements, so
the porter must wire them inline. `specs/SOLIDITY_PORT_GUIDE.md` §"Rule 1" and "Rule 2" name this
directly: `Msg_BankSend`/tokenfactory ops → inline ERC20 call (Rule 1); `prices: List[...]` params →
inline oracle query (Rule 2). Its own note: these omissions were "the source of the highest-severity
bugs" in the 2026-05-10 audit (5 compute-but-no-transfer + 2 caller-supplied-oracle-input instances).

**Mechanical parity-table method.** For every state-mutating function, build this table before you
trust it:

| Accounting mutation in the fn | Paired token effect | Amount-bounded to the mutation? |
|---|---|---|
| `p.collateralAmount -= seize` | `collateral.safeTransfer(to, seize)` | yes — same `seize` |
| `creditMinted += x` | `cdt.mint(to, x)` | yes — same `x` |
| `debtTotal -= repay` | *(none)* ← **suspect: is a burn/transfer missing?** | — |

A mutation row with an empty or unbounded token-effect column IS the finding.

**Grep countercheck.** After writing/reviewing a handler, confirm each balance-changing branch has a
paired call:
```bash
# List accounting mutations vs token movements in one organ, eyeball the pairing:
grep -nE "(\+=|-=|\.mint\(|\.burn\(|safeTransfer|safeTransferFrom|forceApprove)" contracts/<Organ>.sol
```
For the full audit-grade version of this method (severity, exploit construction, negative controls) →
**evm-defi-audit** (repo-local, Debug find #22 = the omission-detection mandate; #27 = the disco case).
Turning a found bug into a permanent gate (regression + class detector + negative control) is the
**bug-to-hardening protocol** in **formal-verification** — do not skip it.

---

## Provenance and maintenance

This skill is verified against the current (dirty) working tree as of **2026-07-08** (HEAD `04ba404`).
Prefer the stable anchors (function names, doc section names, error names) over raw line numbers in the
churny files (`Cdp.sol`, `Transmuter.sol`, `LiquidationEngine.sol`, `LtvDisco.sol`,
`RevenueDistributor.sol`). Re-verify each volatile group:

| Claim group | Re-verification command |
|---|---|
| T1 via_ir split still in place | `sed -n '1,16p' contracts/lib/CdpInternal.sol; grep -n 'ir-minimum' scripts/coverage.sh` |
| T2 EIP-170 sizes / which organs breach | `forge build --sizes 2>&1 \| grep -i 'exceed\|Cdp\|LtvDisco\|Transmuter'` (basic-regex `\|` alternation — do NOT add `-E`, which makes `\|` a literal) |
| T2 local-workaround flags | `grep -n 'code-size-limit\|disable-code-size-limit' script/anvil-test.sh` |
| T3 disco pull-vs-receive + fixed mock | `grep -n 'addExcessYield\|safeTransferFrom(msg.sender' contracts/LtvDisco.sol; grep -n '_creditDisco\|forceApprove' contracts/RevenueDistributor.sol` |
| T4 conformance requires + error | `grep -n 'require(\|NotPositionsContract' script/DeployLiquidationCore.s.sol contracts/LiqQueue.sol` |
| T5 differential skip message | `grep -rn 'differential trace missing' test/differential/` |
| T6 rerun cache | `cat cache/test-failures` |
| T7 dependency layout | `cat .gitmodules; grep openzeppelin remappings.txt; git ls-files lib/openzeppelin-contracts \| wc -l` |
| T8 etch pattern | `grep -n 'block.difficulty\|etch' script/DeployLocalExtras.s.sol` |
| T9 drift-gate trim + missing ref | `grep -n 'xargs\|trim()' specs/scripts/check_drift.sh; sed -n '20,30p' .github/workflows/drift.yml` |
| Omission-detection rules | `grep -n 'Rule 1\|Rule 2' specs/SOLIDITY_PORT_GUIDE.md` |

If a re-verification command's output no longer matches the text above, update the trap section and
re-date this file. A wrong runbook is worse than none.
