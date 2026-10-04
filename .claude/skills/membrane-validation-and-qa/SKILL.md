---
name: membrane-validation-and-qa
description: >-
  The evidence standard for the membrane-solidity CDP/stablecoin port: what
  counts as proof, the "verified enough" bar per code tier, the confidence-tier
  vocabulary for findings, the full test-suite topology, the golden Bug01–07
  regression inventory, acceptance thresholds, and the checklists for ADDING a
  test of each kind. Load this WHEN you need to decide "is this claim/finding/fix
  actually verified?", when triaging or rating a finding's confidence, when asked
  "how do we know this is true / is this tested / what's the evidence", when
  adding or reviewing a test (unit / invariant / regression / kill / L0
  conformance), when writing a merge message that states a test count, or when
  deciding whether an artifact (lcov.info, a stack-status count, a cached failure
  list) is trustworthy as current-state. ALSO load it BEFORE writing any mock,
  stub, fake or test double that stands in for a contract in contracts/ (§7.2 —
  the mock-tautology rule: three production defects hid behind mocks that were
  the only implementer of a phantom interface); before declaring a new `interface
  I*` or adding a cross-contract call (it must be classified in
  scripts/selector-conformance.json); and whenever you assert on a return value
  or an emitted event for a function that moves value (§7.3 — assert the balance
  delta, not the announcement). Trigger phrases: "is this verified", "what counts
  as evidence", "confidence tier", "verified enough", "add a regression test",
  "kill test", "negative control", "golden test", "is this stale", "write a mock",
  "mock contract", "test double", "stub out", "does this test actually catch it",
  "prove the test fails first", "selector conformance", "phantom selector", "new
  interface". Complements — does not replace — the tooling and audit skills.
---

# membrane-validation-and-qa

The epistemics of this repo: **what counts as evidence, and how sure are we.**
This is a porting project — every organ is a Solidity port of a Rust/CosmWasm
contract in the sibling `membrane-core` repo, cross-checked against a Quint
formal spec. "Verified" here has a specific, tiered meaning; this skill defines
it and tells you how to produce evidence that clears the bar.

House terms defined once: **organ** = one top-level protocol contract
(`contracts/<Organ>.sol`, e.g. `Cdp`, `Transmuter`, `LtvDisco`); **Quint** =
the TLA+-family formal spec language the invariants are lifted from; **kill
test** = a test written to catch a specific mutation that survived a mutation
campaign; **L0…L7** = the verification layers defined in the `formal-verification`
skill; **PORT-ONLY** = a surface that exists in Solidity with no Rust
counterpart (never flagged as parity drift).

## When NOT to use this skill

- **You want to RUN a measurement tool** (coverage, mutation, invariant harness,
  differential replay) → `membrane-diagnostics-and-tooling`. This skill says what
  the *output* has to prove; that skill is the button-pressing runbook.
- **You want to define/gate the multi-layer proof stack itself** (Lean/Certora/
  Halmos/Quint, the six gates, mutation method) → the `formal-verification`
  skill. This skill *cross-references* its standard; it does not restate it.
- **You are performing a security audit pass** (finding bugs) →
  `evm-defi-audit` + `audit/artifacts-2026-07/`. This skill governs how you
  *rate and record* what an audit finds, not how you find it.
- **You are classifying/gating a change for merge** → `membrane-change-control`.
- **You want the epistemic discipline of *earning* a claim** (adversarial refutation, when an idea is "dead," how to reason to a verdict) → `membrane-research-methodology`. This skill owns the evidence standard + the canonical confidence-tier table; that one governs how you reason to the claim.

## 1. Confidence tiers — every claim carries one

Every load-bearing claim, finding, or fix note in this repo is tagged with one
of three confidence tiers. This vocabulary is the repo's, from
`audit/artifacts-2026-07/05-VERIFICATION-STATUS.md` (confirmed 2026-07-08):

| Tier | Meaning | Trust | When to re-check |
|---|---|---|---|
| **✔verified** | The synthesizer (the top-level model) personally re-read the cited source and confirmed the mechanism. | Highest. Used for all 7 Criticals in the 2026-07 pass. | Only if the cited lines changed. |
| **CONFIRMED** | A delegated (Sonnet-class) agent confirmed it by direct code reading; the synthesizer did **not** personally re-open it. | High, but spot-re-read the cited 1–3 lines before ticketing/acting. | Before acting on it as load-bearing. |
| **PLAUSIBLE** | Mechanism confirmed, but exploitability/truth depends on an external precondition (deploy-time config, a prior event having occurred). | Conditional. State the precondition explicitly. | Whenever the precondition's state is unknown. |

Rules that ride on the tiers:
- **Severity is PROPOSED, not adjudicated.** A finding's severity label is a
  proposal until economic impact is confirmed against the Rust source-of-truth
  (`membrane-core` @ `new-age-cdp`, tip `c87c2ff…` as of 2026-07-08) — except
  where `specs/SPEC_MAP.md` or a `specs/quint` module deliberately amended the
  behavior, in which case the **spec wins over the Rust**. Do not raise/lower a
  severity without that cross-check.
- **Never launder a tier.** If you cite a CONFIRMED claim in a synthesis, it
  stays CONFIRMED until *you* re-read the source and promote it to ✔verified.
- **De-scoped ≠ fixed ≠ open.** A finding on a contract the owner has ruled
  "not deployed" (Staking, Governance as of 2026-07-06) is **de-scoped**: the
  mechanism is still recorded as live-if-deployed, and re-deployment re-opens the
  gate. See `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` items 5, 9.

## 2. The "verified enough" standard (lives in `formal-verification`)

**The authoritative per-tier gate is `formal-verification` SKILL.md, section
"The standard for 'verified enough.'"** Do not restate or fork it — read it
there. Summary of what it requires, so you know which tier your target is in:

| Code tier | Gate (see `formal-verification` §standard for the full list) |
|---|---|
| **`contracts/lib/`** (math, constants, access control) | All **six** layers green: Lean theorem in NatSpec · Halmos **or** Certora rule · Foundry fuzz ≥10 000 runs · **mutation kill ≥ 90%** (AOR+ROR+LOR+UOR) · 100% line+branch (or each unreachable branch documented) · Quint module typechecks + Apalache ≥ length 3. |
| **`contracts/<organ>.sol`** (top-level organs) | Fuzz+coverage+Quint as above, **plus** L5 invariant suite green at **256 × 50**, L6 differential replay green for **≥ 5 scenarios/organ**, **mutation kill ≥ 80%** (AOR+ROR+LOR). |
| **Any contract calling a non-vendored external address** (adapters, oracle readers, DEX routers) | ALSO **L0 external-boundary conformance** for every hand-declared external interface. A green mock-based suite does **not** satisfy L0 — the mock encodes the same assumption as your interface. |

The one-line version, verbatim from that skill: *"A property suite that does not
kill ≥ 80% / 90% of mutants is not formally verified, no matter how many specs it
carries."*

## 3. Test-suite topology — where each kind of evidence lives

Verified against the `test/` tree as of 2026-07-08 (dirty working tree; dir
layout is stable, exact file counts are not — re-list before quoting a count).

| Location | Kind | What it proves | Caveats |
|---|---|---|---|
| `test/<Organ>.t.sol` (root) | Per-organ unit tests | Concrete behavior of one organ in isolation. Each test wires its **own** isolated stack. | Isolation is the trap: cross-organ wiring bugs are invisible here — that is why the deploy-conformance gate exists (§4). |
| `test/invariants/<Organ>Invariants.t.sol` | Stateful invariant suites, **Quint-mirrored** | Handler-fuzzed properties (`invariant_*`) mirroring Quint runner scenarios from `membrane-core`'s `specs/quint/tests/*_test.qnt`. Runs `256 × 50`. | `test/invariants/README.md` is **stale** — it calls these "empty TODO scaffolds"; the files are fully implemented (0 TODOs in sampled files as of 2026-07-08). No `vesting_test`/`revenue_distributor_test` Quint **runner** exists yet, but Vesting and RevenueDistributor DO have invariant scaffolds — `test/invariants/{Vesting,RevenueDistributor}Invariants.t.sol` (fully implemented, 0 TODOs) backed by `contracts/invariants/{Vesting,RevenueDistributor}Invariants.sol`; these mirror the organ `.qnt` modules directly rather than a `*_test.qnt` runner. |
| `test/differential/*TraceReplay.t.sol` | Quint ITF-JSON **trace replay** (L6) | The strongest "port matches spec" claim: replays spec-generated state transitions and asserts state-hash equality. | **Silent-skip trap:** if a trace fixture is missing, the test logs `differential trace missing (skipped)` and **passes** (`test/differential/CdpTraceReplay.t.sol:92`, `test/differential/LtvDiscoTraceReplay.t.sol:111`; `test/differential/README.md:47-49` — the skip lives in the concrete replay tests, NOT the base `TraceReplay.t.sol` harness). An upstream Quint-generation failure does NOT fail this suite. Fixtures are gitignored + regenerated via the sibling repo's `gen_traces.sh`. Never cite differential green without confirming the fixtures were present. |
| `test/regression/Bug01–07.t.sol` | **GOLDEN** regressions | Each pins one named, previously-real defect + the Quint invariant it violated. Closest thing to "certified" tests. | Must stay green forever. Enumerated in §5. |
| `test/DeploymentVault/L0Conformance.t.sol` | **L0 conformance** (ABI-pin + negative control) | Pinned-selector equality for hand-declared external interfaces (IERC4626, Aave V3 pool, sUSDe, Yearn V2), each with a negative control proving the detector detects drift. **Also carries a live-fork test** (`test_ForkConformance_AaveV3AndSUsde`, :151) probing real Aave V3 / sUSDe / Yearn V2 bytecode. | The gold-standard for external-boundary evidence. Pattern in §7. |
| `test/OracleAdapters.t.sol::test_IAggregatorV3_ForkConformance` | One of the FORK_URL-gated fork tests (the Chainlink aggregator one) | Live-bytecode ABI conformance for the Chainlink aggregator interface. | Gated on `FORK_URL` (`vm.envOr` + `vm.skip`); **never set in any CI workflow** → always skipped in CI despite the in-test "run in CI" comment. It is **not** the only fork test — at least two more, all FORK_URL-gated and CI-skipped: `L0Conformance.t.sol:151 test_ForkConformance_AaveV3AndSUsde` and `test/Stream1/RouteHealth.t.sol:130 test_Observe_ForkConformance`. Low-severity doc/behavior mismatch — flag, don't route around. |
| `test/Stream1/` · `test/Stream3/` · `test/Stream4/` · `test/DeploymentVault/` | Workstream suites | Oracle route-health (Stream1); CDP fixed-rate incl. a Foundry mirror of the Halmos symbolic properties so CI gets them without Halmos installed (Stream3 `CdpFixedRateSymbolic.t.sol`); deployment-vault recall/partial-liquidation (Stream4 + DeploymentVault). | — |
| `test/anvil/CdpFixedRatePegDebt.s.sol` | The only **live-chain** test (a forge *script*) | End-to-end against a real running anvil node via `script/anvil-test.sh`. | Not wired into any CI workflow — standalone dev-loop check. |
| `test/redteam/` | Graduated L8 red-team PoCs | Destination for confirmed adversarial PoCs from the L8 self-hardening loop (`.claude/workflows/audit-redteam.js`, `audit/seed-corpus/README.md`). | **Does not exist yet** as of 2026-07-08 — no PoC has graduated. Treat as the target path, not as existing evidence. |

Symbolic/formal layers outside `forge test` (governed by `formal-verification`):
`halmos/` (not in CI), `certora/*.spec` (push-to-main only, `CERTORA_KEY`-gated),
`specs/lean/**` (path-filtered CI).

## 4. Cross-organ wiring evidence: the deploy-conformance gate

Unit tests can't see wiring bugs because each wires its own isolated stack. The
**deploy-conformance gate** closes this: `.github/workflows/foundry.yml` runs
`forge script script/DeployLiquidationCore.s.sol` **and**
`script/DeployFullSystem.s.sol`, each ending in a conformance `require()` block —
`DeployFullSystem` via an `_assertConformance()` function (:532), `DeployLiquidationCore`
via inline `require()` checks (:242-246) under its "Deploy-conformance gate" comment
(it has no `_assertConformance` function). A `require` revert exits the script non-zero and fails the PR.

This is a **bug-to-hardening** gate: it was added after a real class of bug —
LiqQueue wired to the CDP instead of the Engine as `positionsContract`, making
every queue liquidation revert `NotPositionsContract` on mainnet, invisible to
unit tests. When you change any cross-organ wiring, **re-run the gate** and, if
you harden a new wiring invariant, add a check to `_assertConformance`
(DeployFullSystem) or the inline `require()` gate (DeployLiquidationCore, :242-246). Do not
add a wiring assertion to a unit test and call it covered — that's the exact
blind spot this gate exists to close.

## 5. GOLDEN regression inventory — `test/regression/Bug01–07`

Each file pins one named historical defect to its Quint invariant. Stable IDs;
never renumber. Verified from the NatSpec headers 2026-07-08.

| ID | Defect | Spec anchor |
|---|---|---|
| **Bug01**_ExpeditedExtensionTimeOrdering | Governance expedited-proposal extension updated `end_time` but not `delayed_end`/`expiration`, letting `end > delayed_end` slip past the time-ordering invariant. | `organs/governance.qnt:274-295` `inv_time_ordering` (`start ≤ end ≤ delayed_end ≤ expiration`) |
| **Bug02**_RestakeDoubleCount | Restake incremented `staking_totals.stakers` though Unstake never decremented it → Stake→Unstake→Restake left `stakers == 2×amount`. | Rust `contracts/staking/src/contract.rs:1362-1446` |
| **Bug03**_ResolvedDeltaTripleCount | Bad-debt `resolved_delta_for` triple-counted a resolved unit. | `compositions/bad_debt_flow.qnt:406-410` |
| **Bug04**_AuctionFulfillBadDebtDoubleIncrement | `auction_fulfill_bad_debt` double-incremented, breaking bad-debt conservation. | `compositions/bad_debt_flow.qnt:430-479` `inv_bad_debt_conserved_total` |
| **Bug05**_StartMBRNSaleInflightDoubleCount | `Msg_Auction_StartMBRNSale` in-flight double-count. | `compositions/bad_debt_flow.qnt:74-84` |
| **Bug06**_ClearFreezeRedundantDiscoPbdDrain | `ClearBadDebtFreeze` (meant to be purely a freeze-clear) redundantly drained disco pending-bad-debt. | `compositions/bad_debt_flow.qnt:354-356` |
| **Bug07**_AssignBadDebtFieldNameTypo | Cross-organ `AssignBadDebt` field-name typo (`denom` vs canonical `collateral_denom`) — caught at Quint typecheck, never reached the port. The regression is that the wiring **compiles + types** end-to-end with the canonical `(bytes32 asset, uint256 amount)` signature. | `compositions/bad_debt_flow.qnt:81-92` |

The pattern to copy when adding **Bug08**: NatSpec `@title BugNN_<ShortName>`,
`@notice` citing the exact defect + the Quint invariant (or Rust file:line) it
violated, plus a statement that the port fixes it and the test must stay green.
Hermetic — inline the mock cross-organ contracts (see Bug03) so the regression
survives fixture refactors elsewhere in `test/`.

## 6. Acceptance thresholds

Verified 2026-07-08 against `foundry.toml`, `.github/workflows/foundry.yml`,
`formal-verification` SKILL.md, and `.../references/mutation-method.md`.

| Metric | Threshold | Source | Enforced where |
|---|---|---|---|
| Coverage — line | **≥ 95%** (`MIN_LINE`) | `foundry.yml:64` | CI, hard-fails PR (parses the `\| Total` row; malformed row also fails). |
| Coverage — branch | **≥ 90%** (`MIN_BRANCH`) | `foundry.yml:65` | CI, hard-fails PR. |
| Invariant runs × depth | **256 × 50**, `fail_on_revert = false` | `foundry.toml` `[invariant]` | Every `forge test` on `test/invariants/*`. |
| Fuzz runs | **256** default; **≥ 10 000** required for `contracts/lib/` gate | `foundry.toml [fuzz]`; `formal-verification` §standard | CI (default) / manual for the lib gate. |
| Mutation kill — `contracts/lib/*` | **≥ 90%** post-triage | `mutation-method.md` | Manual, on-demand (NOT in CI). |
| Mutation kill — `contracts/<Organ>.sol` | **≥ 80%** post-triage | `mutation-method.md` | Manual, on-demand (NOT in CI). |
| Mutation kill — `contracts/invariants/*` | **≥ 90%** post-triage | `mutation-method.md` | Manual, on-demand (NOT in CI). |

**"Post-triage"** means survivors are classified before the ratio is computed:
*real gap* (write a kill test), *equivalent mutant* (documented with an argument
— e.g. CdtOracle's ±4% clamp proven equivalent because clamping toward the
median can't move the median — counts as killed), *untestable defensive code*
(upstream-invariant-protected, counts as killed), *time-oracle-dependency* (needs
`vm.warp`/mock). See `membrane-diagnostics-and-tooling` for how to run a campaign
and `formal-verification` for the triage taxonomy.

**Test-count convention.** Merge messages and workstream logs state the count as
`N/N passing (baseline + delta)` — e.g. `audit/STREAM3A-INIT-PATTERN.md:172`
"**1511 / 1511 passing** (1507 baseline + 4 new)"; `TRACK2C-LTVDISCO-MAJORS.md`
"baseline 1403/1403 ⇒ post-fix 1418/1418". State the baseline you started from and
the delta you added, both green. **The absolute total is volatile** — recorded
figures climb over time (1403 → 1420 → 1464 → 1511 → 1585 across 2026-06); do not
quote a stale total as current. Re-derive it with a fresh `forge test` run before
putting a number in a merge message; this session did not re-run the full suite.

## 7. Negative-control discipline — a detector without a proof-it-detects is INCOMPLETE

This is the bug-to-hardening protocol's hard rule (`evm-defi-audit` SKILL.md,
cross-ref `formal-verification`): every bug must produce **(a)** an instance
regression test, **(b)** a class detector, and **(c)** a **negative control**
proving the detector fails on the bug pre-fix. *"A Debug finds entry with no
enforceable hook is half a fix."*

The canonical shape is `test/DeploymentVault/L0Conformance.t.sol`: every ABI-pin
`test_*_AbiMatches` is paired with a `test_*_NegativeControl` asserting the
selector is **≠** a plausible-but-wrong variant. Verified pattern (line 45-52):

```solidity
/// @dev Negative control: the detector must FAIL on the wrong variant.
function test_IExternalVenue4626_NegativeControl() public pure {
    assertTrue(
        IExternalVenue4626.withdraw.selector != bytes4(keccak256("withdraw(uint256)"))
    );
}
```

If a positive assertion (`assertEq` on the real selector) can pass while a
subtly-wrong version would *also* pass, the assertion proves nothing. The
negative control is what makes it evidence. This applies beyond L0: any new
"detector" (invariant, kill test, conformance check) is **incomplete** until you
have shown it goes red on the defect it claims to catch.

### 7.1 The fail-first standard applies to ORDINARY tests, not just detectors

The rule above was on the books when three defects shipped anyway, because it
read as being about L0 selector pins. It is not. **Every fix lands with proof
its test fails on the pre-fix code**, produced mechanically:

```bash
git stash push -- contracts/<Organ>.sol     # revert ONLY production
forge build && forge test --match-test <name>   # must be RED — capture the output
git stash pop && forge build && forge test --match-test <name>   # must be GREEN
```

Paste the actual red output into the PR. Not "this would have failed" — the
failure text, with numbers. A test that passes both before and after a fix is
indistinguishable from no test, and that is the exact shape that let
`Staking.claimRewards` ship computing a payout it never transferred.

Worked example (2026-07-30, `Transmuter.distributeSwapFees`): the pre-fix run
produced `130000000000000000000 != 110000000000000000000` — a third party
naming one tranche received the entire fee pot. That number is what upgraded
the finding from "griefing" to "theft". Analysis alone had called it griefing.

### 7.2 Mock tautology — a mock cannot be the only implementer

**If a test double stands in for an in-repo contract, some test must exercise
that same path against the REAL contract.** Otherwise the double defines the
interface and the assertion is circular: it proves the mock does what the mock
does.

Three shipped defects had this shape. `RevenueDistributor` called
`creditJuniorRevenue`/`creditSeniorRevenue`; `Transmuter` implements neither
(the real entrypoint is `addRevenue(bytes32,bool,uint256)`). Every test passed
because every test supplied a mock implementing the phantom pair. Coverage
could not see it — **the lines DO execute, against a fiction.** Same for
`Vesting -> Staking`/`Governance` and `LtvDisco -> PointsSystem`.

Before writing a mock for an in-repo contract:

- [ ] Does the interface it implements appear in `scripts/selector-conformance.json`?
      If not, the gate will fail — classify it (`targets` / `external` /
      `unimplemented`). The `.claude/hooks/check-selector-conformance.sh`
      PostToolUse hook tells you at edit time; CI runs the full ABI diff.
- [ ] Does the real contract implement every selector the mock does? Check the
      compiled ABI, not the source:
      `jq -r '.abi[]|select(.type=="function")|.name' out/<X>.sol/<X>.json`
- [ ] Is there ANY test wiring the real contract on this path? If not, that is
      the risk, not the mock. `test/RealWiringFixture.sol` +
      `test/RealRevenuePathWiring.t.sol` are the template — real
      `RevenueDistributor`/`Transmuter`/`Cdp`/`Collateral`, external deps
      (ERC20s, oracles, venues) still mocked, which is legitimate.

Mocking an EXTERNAL dependency (ERC20, Chainlink, Uniswap, Aave/Yearn venue) is
fine and expected. The rule is about standing in for `contracts/`.

### 7.3 Assert the EFFECT, never the announcement

A test that asserts a return value or an emitted event has verified the
announcement, not the act. For any function whose purpose is to move value or
mutate durable state, assert a **balance or state delta**:

```solidity
uint256 before = cdt.balanceOf(BOB);
target.claimRewards(DENOM, BOB);
assertEq(cdt.balanceOf(BOB) - before, expected);   // effect
// NOT: assertEq(target.claimRewards(DENOM, BOB), expected);  // announcement
```

`Staking.claimRewards` computed `claimed`, advanced `lastIdx`, emitted
`RewardsClaimed`, and returned — with no mint or transfer anywhere. Its tests
asserted only the return value. There was no uncovered line to point at,
because **the missing code was never written**; coverage is structurally blind
to this. `Transmuter.enterVault` emitted `AffiliatePaid` on every affiliated
deposit while transferring nothing.

Cheap smell test per contract: count payout-shaped functions
(claim/withdraw/send/pay/transfer/credit/distribute/absorb/refill/sweep/skim)
against actual transfer/mint call sites. `Staking.sol` had one
`Tokenfactory.send` against several payout-shaped functions;
`LqProfileRegistry.sol` had nine and **no token reference at all**.

### 7.4 An invariant is only as strong as the states its handler can REACH

§7.1's fail-first standard applies to invariants too, and they fail it in a way
unit tests cannot: an invariant can be **structurally unable to observe its own
violation** and still report `[PASS] (runs: 256, calls: 12800)`. That output
looks like 12,800 units of evidence. It can be zero.

Worked example — `invariant_escrow_is_backed` (`test/invariants/TransmuterInvariants.t.sol`),
the documented C6 regression net. Diagnosed 2026-08-03: it could not have caught
C6, for **three independent, compounding reasons**, each of which had to be
fixed before the net would bind:

1. **The handler self-censored.** `liquidate_backstop` bounded its draw to
   `pot - escrow`, so it could never *request* a draw reaching past the escrow.
2. **The precondition never arose.** `deposit_senior` and `absorb_senior` shared
   a `[1, 10_000e18]` cap, but deposits COMPOUND across a depth-50 sequence
   while one absorb cannot — so `amount > total_staked` was unreachable,
   `residual` was always 0 (`Transmuter.sol:863`), no haircut epoch ever opened,
   and `refillSeniorClaim` consumed nothing. Escrow peaked at **1853 wei**
   against 1e18-scale balances.
3. **The violating shape was unconstructible.** Every deposit was CDT-funded
   (`_enter` passes `fundsPaired = 0`), so senior `total_staked` could never
   exceed the CDT in the pool. Since `drawForLiquidation` clamps to `staked`, a
   draw could not outrun the escrow-free CDT *by construction*. Only a
   paired-heavy pool (large stake, thin CDT backing) can violate C6.

**The rule:** an invariant ships with a **negative control** — break the guard it
protects, confirm the invariant FAILS, restore. If it still passes, the
invariant is decoration, and no number of runs changes that. Cheap to do:
`if (false && <guard>)`, re-run, revert.

When auditing an existing invariant, ask in this order — (a) can the handler
*request* the violating action, or do its `bound()` calls exclude it? (b) can the
*precondition* arise, or do the bounds make it unreachable? (c) can the handler
build the *state shape* the violation needs at all? Each is invisible in a green
run. And note `fail_on_revert = false` plus handler `try/catch` makes
`reverts: 0` unfalsifiable — measure landing rates with ghost counters read from
`afterInvariant()` (NOT from a temp invariant, which aborts on first failure and
reports one sequence as if it were the aggregate).

### 7.5 A probe is a promise — test it together with the path that keeps it

Any view that another organ ACTS ON before calling a value-moving function
(`retrievableCdt`, `maxWithdraw`, `_venueLiquid`, `instantLiquidity`) is a
promise. Test the pair, never the view alone: drive the caller's procedure
verbatim (read the probe, ask for what it reported, measure the BALANCE delta)
and assert `probe > 0 ⇒ delta > 0` plus `delta == ask` where the leg is 1:1.
Fuzz the venue's stress state (utilization, donation, pause, a CDT-only
buffer), because a probe is only wrong under stress, which is when it matters.
Template: `test/regression/RecallProbeSoundness.t.sol`.

A mock of an EXTERNAL venue (§7.2 says that is fine) must model the venue's
REAL binding constraint on the delivery path. Check it once against real
bytecode. The B1 mock of Aave V3 modelled the pre-3.1 pool: `withdraw` bounded
by the aToken's token balance. Since 3.1 the bound is the booked
`virtualUnderlyingBalance`, a checked subtraction that a donation cannot lift.
So the mock encoded the defect's own assumption, and every green test of
`_venueLiquid` was circular.

> **Incident (2026-10-04, B1/B2/B7, docs/RESEARCH-RECALL-COVERAGE-DATASET.md
> App. B).** Three venue probes disagreed with delivery, and a positive probe
> with a zero delta bans the venue for 1 day for EVERY position.
> B1: the Aave probe read `underlying.balanceOf(aToken)`. Against
> aave-v3-origin bytecode, a donation took the probe to 31,000 while the pool
> paid 0. B2: Morpho Vault V2 hard-codes `maxWithdraw` to 0, so a
> CuratorVault would supply it and never get the capital back. B7: a
> DeploymentVault pays a USDC CuratorVault in CDT, and the CuratorVault
> measured only USDC. The CDT stranded outside `totalAssets`, and the recall
> sent 0 after a positive probe. The detector is the probe-and-delivery fuzz
> above, not a per-venue fix.

## 8. HOW TO ADD a test — checklist per kind

**Unit** (`test/<Organ>.t.sol`)
- [ ] Add to the existing per-organ file; match its fixture/actor conventions
      (OWNER/GOV/ALICE/BOB, `_mintAndApprove`, `_depositAtom` helpers).
- [ ] Remember unit tests wire their own isolated stack — they can't catch
      cross-organ wiring; if the behavior is wiring-dependent, also touch §4.

**Invariant** (`test/invariants/<Organ>Invariants.t.sol` + `contracts/invariants/`)
- [ ] Add the handler **action** (one method per Quint action) to the `<Organ>Handler`.
- [ ] Add the **predicate**: a new `InvariantId` enum member in
      `contracts/invariants/Invariants.sol`. **Append only — never re-order
      existing IDs; `_SENTINEL_END` stays last** (`Invariants.sol:35`, `:214-215`).
      Off-chain tooling indexes by ordinal.
- [ ] Wire it into the organ's `safety()` aggregator (AND it with the rest).
- [ ] Mirror the Quint `inv_*` it comes from; the `test/invariants/README.md`
      catalog lists expected `inv_*` names per organ (naming differs: `inv_x`
      Quint vs `ORGAN_x` enum).

**Regression** (`test/regression/BugNN.t.sol`)
- [ ] Next sequential `BugNN`; never reuse/renumber an ID.
- [ ] NatSpec `@title BugNN_<ShortName>` + `@notice` citing the exact defect and
      the Quint invariant (`compositions|organs/*.qnt:lines`) or Rust file:line
      it violated, and that the port fixes it / must stay green forever.
- [ ] Hermetic: inline any mock cross-organ contracts (pattern: Bug03–Bug07).

**Kill test** (after a mutation campaign)
- [ ] One test per surviving *real-gap* mutant; the assertion must go red on the
      mutated line and green on canonical code (that IS its negative control).
- [ ] Placement is inconsistent across past campaigns (dedicated `*Kill.t.sol`
      for CdtOracle/CreditPriceController; inline additions to the organ's
      `.t.sol` for RevenueDistributor/Vesting; Stream3 file for CdpFixedRate).
      Name it per the campaign's REPORT.md and record the placement there so it's
      discoverable — the prescribed `kill-tests/` subfolder has never actually
      been used (it exists empty for CdpFixedRate). See
      `membrane-diagnostics-and-tooling` before running a campaign.

**L0 conformance** (any hand-declared interface to a non-vendored external contract)
- [ ] `test_<IName>_AbiMatches`: `assertEq(IName.fn.selector,
      bytes4(keccak256("<signature copied verbatim from the pinned source>")))`.
- [ ] `test_<IName>_NegativeControl`: assert the selector **≠** a plausible-but-
      wrong variant (proves the detector detects — §7). **Mandatory; the pin is
      not evidence without it.**
- [ ] Pin the source (versioned import path or deployed address) in a comment,
      and NAME the exact external contract the ABI matches (forbid incompatible
      variants — the SwapRouter v1-vs-02 `deadline` incident is why L0 exists;
      see `formal-verification` §L0).

## 9. Evidence hygiene — never cite a stale artifact as current

These files exist in the repo and read like current-state evidence but are NOT.
Verified stale 2026-07-08:

| Artifact | Trap | Do instead |
|---|---|---|
| `lcov.info` (repo root, tracked) | Dated **2026-05-09** (~2 months stale; predates the lens, founder-vest, and 4 of 5 mutation campaigns). CI does NOT regenerate or commit it — CI uses a transient `--report summary` uploaded as an artifact. | Run `bash scripts/coverage.sh` fresh; never read root `lcov.info` for a coverage claim. |
| `.claude/skills/formal-verification/references/stack-status.md` test count / L7 table | The "1585/1585 as of 2026-06-09" line and the L7 table predate the `RevenueDistributorFounder` + `VestingFounder` campaigns (2026-07-04) — under-reports coverage. | Re-run `forge test` for a live count; check `mutation_campaign/*/REPORT.md` mtimes for the true campaign set. |
| `cache/test-failures` | Forge's `--rerun` cache tied to the **dirty working tree**; lists whatever the last local run failed. Not a confirmed regression against clean HEAD. | Re-run `forge test` before treating any entry as a real failure. |
| `test/invariants/README.md` framing | Calls the suites "empty TODO scaffolds"; they are fully implemented. | Read the actual `*.t.sol` files; ignore the README's maturity framing. |
| `broadcast/**` · `cache/**/run-latest.json` | Reflect the last *local* run of a deploy script, not the checked-in script. | Re-run the script; don't read broadcast JSON as ground truth. |

**The rule:** every quantitative evidence claim (coverage %, mutation kill %,
test count, "green") carries **a date and the command that regenerates it**, or
it is not evidence. If you can't regenerate it this session, label it with its
artifact date and say so.

### 9.1 Never filter `forge test` output in a way that can hide `Compiling`

`via_ir = true` (foundry.toml) makes even a **two-file** incremental rebuild take
**~77 s** (measured 2026-08-03, `contracts/Transmuter.sol` + dependents). The
common repro idiom hides that entirely:

```bash
# WRONG — swallows the "Compiling N files" banner
for i in 1 2 3 4 5; do forge test --match-path X 2>&1 | grep -E "^\[FAIL"; done
# RIGHT — a rebuild can no longer masquerade as a slow run
for i in 1 2 3 4 5; do forge test --match-path X 2>&1 | grep -E "^\[FAIL|Compiling"; done
```

Consequence: if a contract is edited **while** such a loop is running, early
iterations report the pre-edit bytecode and later ones the post-edit bytecode.
That is indistinguishable from a flaky test, and it has already cost one full
investigation (`test_drawForLiquidation_F5_cannotDipIntoSeniorEscrow`, reported
2026-08-03 as "fails 2 of 5 runs"; the test was correct and deterministic).

**The tell — identical gas across failures.** A non-fuzz Foundry test is fully
deterministic: fixed `block.timestamp` (setUp uses an absolute `vm.warp`), no
fork, no `ffi`. So *the inputs cannot vary between runs*. If a "flaky" test
reports the **same gas number** on every failure, the thing that changed is the
**bytecode, not the inputs** — suspect a stale or mid-flight build before you
suspect test logic. Confirm it the cheap way: disable the guard under test,
rebuild, and check the gas matches the reported failure exactly.

Triage order for any "flaky Foundry test" claim here:

| Step | Command | Reads on |
|---|---|---|
| 1 | `stat -f "%Sm %N" -t "%H:%M:%S" contracts/X.sol out/X.sol/X.json` | artifact older than source ⇒ stale build |
| 2 | `ls -lt out/build-info/ \| head` | compiles clustered around the "flake" window ⇒ mid-flight edit |
| 3 | `stat -f "%Sm" cache/test-failures` | places the failure on the build timeline (see §9 table) |
| 4 | re-run ≥25× with `Compiling` in the grep | only now is "flaky" a real claim |

## Provenance and maintenance

Skill authored 2026-07-08 against the dirty working tree (HEAD `04ba404`).
Re-verify the volatile claim groups:

- **Confidence tiers / severity rule / de-scope rule** (§1):
  `sed -n '1,40p' audit/artifacts-2026-07/05-VERIFICATION-STATUS.md` and
  `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` items 5, 9.
- **"Verified enough" per-tier gates** (§2):
  `grep -n "standard for" .claude/skills/formal-verification/SKILL.md` then read
  that section — if its thresholds moved, this table is stale.
- **Test topology + silent-skip + fork-skip** (§3):
  `ls test/ test/invariants test/differential test/regression`,
  `grep -rn "skipped" test/differential/` (skip lives in `CdpTraceReplay.t.sol` / `LtvDiscoTraceReplay.t.sol`, not the base harness),
  `grep -n "FORK_URL" test/OracleAdapters.t.sol`. Confirm `test/redteam/`
  still absent: `ls test/redteam 2>&1`.
- **Golden Bug01–07** (§5): `grep -n "@title  Bug" test/regression/Bug0*.t.sol` —
  if a Bug08+ appears, extend the table; NatSpec headers carry the spec anchors.
- **Thresholds** (§6): `sed -n '/\[fuzz\]/,/include_push_bytes/p' foundry.toml`;
  `grep -n "MIN_LINE\|MIN_BRANCH" .github/workflows/foundry.yml`;
  `grep -n "≥ 9\|≥ 8\|kill rate" .claude/skills/formal-verification/SKILL.md`.
- **Test-count figure**: re-run `forge test` — the absolute total is always
  stale in prose; only the `N/N (baseline + delta)` *convention* is stable.
- **Stale-artifact dates** (§9): `ls -la lcov.info`;
  `ls -la mutation_campaign/*/REPORT.md` vs the stack-status doc's mtime.

Rust source-of-truth for parity/severity cross-checks: `membrane-core` @
`new-age-cdp` tip `c87c2ff70035603998fdb9d7d77d07b68339d8df` — but the SPEC wins
where `specs/SPEC_MAP.md` or `specs/quint` amendments deliberately diverge. Do
not use `membrane-core`'s dirty working tree as canonical.
