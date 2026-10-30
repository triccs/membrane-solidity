# Scheduled demand-to-execution binding: intermediate implementation

Date: 2026-10-29. Branch: `feat/carry-scheduled-work-binding`, based on `bc256da0`.
Status: current bounded evidence records native38, separate recorded coverage
and four selected manual variations at tested source `f20dcaab`; see
[current review status](#current-bounded-review-status--2026-10-30). The
[static predicate review](experiments/carry-binding-predicate-review-20261030/REVIEW.md)
uses documentation/evidence source `01d3d775`. Historical native13 and bounded
Quint Stage A results remain below.
Production integration and remaining formal/acceptance gates remain open.
This is a technical binding slice, not a new economic ruling or full KQ completion.

## Boundary and assumptions

`KeeperScheduledWorkBinding` is an INTERNAL storage library. It binds an opaque,
preauthenticated demand ID, shares and principal basis once, then records evidence
from the real Scheduled child and its real AsyncExitLedger. Admission does not
establish production demand provenance. The test controller's fixed authorizer
stands in for the missing demand/basis producer; two different authorized IDs
being different economic jobs remains an upstream obligation. No basis is derived
from vault AUM, assets received or a keeper argument.

```text
trusted demand producer [production dependency OPEN]
  -> controller admission -> permanent demand facts/root identity
    -> beginStart -> real child request -> completeStart
    -> beginFinalize -> real child finalize -> completeFinalize
    -> direct child finalize race -> observe same settled ticket/root
```

The production library contains no request/finalize call, callback hook or
low-level substitute. Existing dormancy enforcement is unchanged. Only the test
controller performs the actual typed child mutations, inside ONE public atomic
method. Keepers supply only a demand ID. They cannot supply bindings, shares,
basis, roots, snapshots, productive flags, payout recipients or arbitrary calls.

The library captures its own prestate in controller STORAGE and leaves its guard
entered across the native call. Complete helpers verify that guard, demand and
operation, re-read immutable bindings and actual child/ledger poststate, then
commit evidence and clear the guard. There is no external split API. A future
production controller must guarantee atomic orchestration: a begin that returns
without completing would strand its guard. The library cannot prove the future
caller's authorization, code wiring or correct orchestration. Those are explicit
integration obligations, not proof supplied by this test harness.

## Identity and fixed bindings

The root ID is exactly:

```text
keccak256(abi.encode(ROOT_DOMAIN, chainid, address(this), authenticatedDemandId))
```

Child, factory, binding hash, work ledger, quote version and native request epoch
are excluded from root identity. Full binding pins, root, demand ID, shares and
basis are committed separately in permanent `factsHash`. Identical admission is
idempotent; changed amounts or basis conflict. Reconfiguration is unsupported.
This does not authorize cross-family replacement, reopening or migration.

The test controller fixes factory, venue and asset at construction, creates a real
WorkRootLedger bound to itself, and predicts the child. The real factory creates
the child after the controller exists; then no-argument activation verifies the
constructor-fixed pins once. The library verifies real factory membership/runtime
recognition, the complete child configuration/family/controller binding, the
child-owned AsyncExitLedger, and the controller-bound WorkRootLedger. It hashes
those addresses and binding fields and revalidates them around each operation.
The controller's trusted factory selection is an assumption, never a keeper choice.

Root IDs here are LOCAL identity commitments. They are not configured, funded
RootLedger roots. Evidence uses the real `WorkRootLedger.actionKey(root, stage, 0)`.
No call creates an economic root, funds a budget, changes a finalize lock, records
a payment (including zero payment), recognizes a fee or chooses a reward curve.
An action key or receipt supplies no payout entitlement. `executingCaller` is
observed call provenance only, not a decided payee.

## Lifecycle and actual evidence

START captures epoch, ticket count, controller child-share balance and child total
supply. After the actual request, it verifies one new active ticket, one epoch
advance, exact retired child shares, actual returned IDs, and matching PENDING
ledger facts for the committed basis/shares/controller/venue/assets. The existing
Scheduled child owns native ABI, runtime, inner-share and token-movement checks;
this library does not duplicate that venue protocol.

FINALIZE captures the same pending ticket's actual receipt state. After native
finalization it verifies the same settled ticket, unchanged request epoch/count,
cleared active fields and matching returned receipt delta. Yield/loss are read
from the authentic settled ledger. The evidence includes stable root/action key,
demand, binding hash, ticket/key/epoch, shares/basis, receipt/yield/loss, call
provenance and before/after hashes. None is a keeper-supplied snapshot.

Direct permissionless child finalization remains possible. A subsequent wrapper
finalize observes SETTLED and makes no native call; explicit reconcile does the
same. Observation is recorded as `EXTERNAL_SETTLEMENT_OBSERVED`, with zero
`executingCaller`, not as observer execution. Reconcile replay returns existing
evidence without overwriting attribution or issuing another execution event.
Execution replay cannot reopen the demand. Later legitimate demands have distinct
roots/tickets while earlier evidence stays unchanged.

Only this one request/finalize lifecycle is supported. Partial claims, replacement,
REKICK, PROGRESS, cancellation, altered beneficiary/bridge/intermediate facts and
controller succession are unsupported. An externally reopened native request
before reconciliation fails closed, retaining the original root; this is not a
claim of general recovery/migration semantics. Ordinary failed or premature calls
revert atomically and can retry the original demand.

## Test scope and evidence status

The suite uses real in-repo factory, child, AsyncExitLedger and WorkRootLedger.
Only external venue/token boundaries are doubled, reusing the existing
`SOSToken`/`SOSVenue` fixture and adding external token/venue callback fixtures. The venue fixture subclasses the existing venue and hooks its inherited ERC20 request burn; it does not copy or replace the request implementation. The
negative configuration probe invokes only the internal binding check, never
pretending to be a production controller or mocking an in-repo contract.

Seventeen deterministic tests cover fixed activation/root identity, admission replay and
conflicts, opaque zero ID/zero basis, real request binding, duplicate/unknown/
competing demands, unbound native requests, premature retry and actual settlement,
objective zero-receipt final settlement/loss (without payment facts), direct-finalize observation, unsupported external reopening, later independent
demands, malformed request rollback, partial-claim rollback, controller post-check
rollback, START venue-burn and FINALIZE token callback reentrancy, and foreign controller/ledger binding rejection.

One additional real-lifecycle property (18 tests total) bounds shares to the funded
1..1000e18 range, accepts arbitrary authenticated uint256 basis and varies zero
payout. It compares independent branch-difference yield/loss expectations with
actual ledger/evidence facts, checks permanent root/ticket identity and replayed
admission, and confirms economic payment/root facts remain untouched. Arbitrary
basis is explicitly a trusted-producer assumption, not a policy or AUM rule.
The focused run executed this property256 times. A separate eight-body property
run executed it10,000 times alongside seven narrower shared properties.
Those seven exercise bounded ranges with exact payout. The main lifecycle
property retains full uint256 basis and the zero-payout boolean.

The controller post-check test deliberately reverts OUTSIDE the library after a
successful atomic child/library operation. This is instrumented controller-fault
atomicity coverage. It is not a naturally reachable honest-family poststate
mismatch and does not establish independent reachability of every defensive
postcondition. No production fault or callback hook was added for it.

### Local validation record

| Check | Observed result | Identity and limit |
| --- | --- | --- |
| Queued-demand native13 (2026-10-30) |13 PASS,0 FAIL,0 SKIP; wrapper0/native0, fuzz256 seed0x5c3. | New current-Git-source epoch at `5c8ea15a`; receipt `86fa8d74`. Exact52 compiler sources, six selected artifacts,1248 conserved physical inputs and1231 unchanged library namespace entries backed by 733 unique objects. See `docs/experiments/carry-scheduled-work-binding-native13-20261030/README.md`. |
| Focused native V2 |70 PASS,0 FAIL,0 SKIP across four suites. Wrapper0/native0. | Receipt d36bfbda.54 compiler sources, nine artifacts and1249 conserved physical inputs. |
| Eight selected native properties |8 PASS at10,000 cases each, seed0x5c3. Raw Forge0. | Original wrapper e60b0e75 remains INCONCLUSIVE2 for its55-versus53 source expectation. Separate receipt19aff authenticates exact53 sources, eight artifacts and1250 conserved inputs. |
| Quint Stage A V4 | Typecheck0,18 distinct directed tests×100 PASS. Simulation10,000 samples, max30 steps, one thread. | Receipt553d3eeb binds model eeb5060f,19,781 bytes. Bounded execution, not symbolic proof. |
| Lean | Pinned Lean v4.13.0 compiler and bundled Std are unavailable. | No installation or theorem-verification claim. |
| Halmos KSWB (2026-10-30) |7 existing checks PASS at source `9cd7adb`; all wrappers and all five phases0, zero models/blocked paths/bounded loops. | Eight emitted assertion-query files, seven unique payloads, actual UNSAT; zero-file cases include concrete simplification. Shared property bodies unchanged. See `docs/experiments/carry-scheduled-work-binding-symbolic7-20261030/README.md` for assumptions, raw evidence and remaining gates. |
| Stage B: loopback B1 | One server and one CHECK produced a fourteen-action both-EXECUTED witness. Wrapper exit 0. | Receipt `4f70a2d0`. Finite source-projection reachability only. Nonauthor Sol source review accepted this bounded result. |
| Library mutation/coverage (historical, before the published 2026-10-30 review packet) | NOT RUN at that stage. | See the current status below. Remaining library and acceptance gates stay open. |

### Current bounded review status — 2026-10-30

The published [review packet](experiments/carry-binding-review-20261030/REVIEW.md)
records ordinary native38 and the separate recorded minimum-IR run, each with
38 PASS, 0 FAIL and 0 SKIP. Diagnostic coverage reports 186/192 lines and 15/26
branches. The actual same-invocation compiler input/output was retained.
Minimum-IR warns that source maps may be inaccurate, and apparent line220 and
branch251 gaps conflict with exercised paths. These counts do not close the
library coverage gate or prove semantic reachability or universal unreachability.
The coverage seed is Forge's fixed STATIC_FUZZ_SEED, separate from native seed0x5c3.

Four selected manual variations produced M01:22 PASS/16 predicted FAIL,
M02:23/15, M03:14/24 and M04:8/30. They are individual detector observations,
not an L7 inventory or aggregate mutation denominator. The original wrapper2
and first coverage-export failure remain historical, separately preserved.
See the packet's [README](experiments/carry-binding-review-20261030/README.md)
for retained evidence, archive verification and limits.

Those executed results remain pinned to tested source
`f20dcaabeac2291bd98378c9a30a8ba859dd2221`. The subsequent documentation/evidence
source reviewed here is `01d3d775e756cf1eaf74e20ce64b3b3b72ca4b21`.
This guide is an input in historical frozen validation plans. Their archives
preserve its original bytes. The updated guide and current documentation HEAD
must not replace those historical pins. Code/test identities remain unchanged;
any new native epoch requires fresh source pins. This is documentation
provenance, not a waiver or new runtime acceptance.

The [predicate/writer review](experiments/carry-binding-predicate-review-20261030/REVIEW.md)
is static review, not another native or coverage run. The partial-claim
unqualified-revert precision gap and three source-reviewed, unrun guard-test
proposals remain open. No test proposal is adopted by this status correction.
Full formal/production acceptance and owner decisions remain open. Stage6 remains inactive.

The53-source property run omitted only unselected `AsyncExitLedger.t.sol` and
`KeeperWorkRootLedger.t.sol`. Three compiled test AST classes contain18,7 and22
bodies. Runtime selection executed eight bodies, not all compiled declarations.
The posthoc reader verified retained execution and exact compiler identity.
It did not rerun native work or promote the original wrapper's classification.
Parent controls and separate Sol review checked source conservation, artifacts,
settings, raw results and cleanup. Earlier546 config refusal,227 fixture failure
and913 pre-copy headroom refusal remain separate historical outcomes.

Stage A V4 uses model eeb5060f after renaming two reserved `next` parameters and
their two references. Model21d previously failed actual typecheck with QNT101.
The earlier83a resource refusal stopped before phases. Neither old receipt changes.
V4's three CLI phases exited0. Sampled safety held with31-state traces.
Witnesses recorded STARTED1195, OBSERVED435, EXECUTED39 and both EXECUTED0.
Zero witnesses do not prove unreachability or branch coverage.
Fifteen tool/model pins,4,664 package files,14 evidence hashes, copied/source
identity and before/after hashes were checked by a separate Sol reviewer.

Loopback B1 completed on 2026-10-29 with receipt
`4f70a2d09462b4180b137682eb76a786618fb9ac43300ef3eb7d0d77fbc4fb00`.
One owned server and one CHECK produced fourteen actions, comprising seven forms
twice, reaching both demands EXECUTED. The finite projection permits the observed
root collision. This is no cryptographic collision or safety claim.
All 35 before/after pins match. Listener evidence captures owned PID 11377 at
loopback. No abort or timeout occurred. Owned groups were gone and sealed.
The 2,164 resource samples include a 2.186-second maximum gap. Resource bounds
are sampled observations. Nonauthor Sol source review accepted the bounded
reachability result by independently decoding all fifteen states and fourteen
edges. See the parent-retained `b1-loopback/REVIEW.md` for scope and limits.
First receipt `501a335a` remains an inconclusive identity refusal with empty
phases, no server or CHECK, and no completed before/after control pair.
Raw runtime and source evidence are retained at
`docs/experiments/carry-scheduled-work-binding-validation-20261029/b1-loopback/`.
This commit publishes the retained evidence. Broader acceptance gates remain open.
The seven bounded Halmos checks are complete within their stated scope. Full
formal completion and the remaining acceptance gates stay open.

Evidence paths and full receipt hashes:

- Focused70: `/private/tmp/carry-scheduled-binding-validation-85f5f6b504574524b8e4235b05781adf/result.json`, SHA `d36bfbda709f129e7d38708526f079e87df128c51b9109cea3f1413df4b34aab`.
- Separate property identity: `/private/tmp/carry-scheduled-binding-fuzz10k-posthoc53-identity.json`, SHA `19aff3b5a3619d5877317c123f7751dbf8adcff90331e2bad284f77d241066de`.
- Original property wrapper: `/private/tmp/carry-scheduled-binding-fuzz10k-validation-fbdbd32880f44fbe8b73ff084f633f9a/result.json`, SHA `e60b0e75cd5a182045d4f3563b2585b597532bdfe618f3da9bdadd1f3d6ae4b8`.
- Stage A V4: `/private/tmp/keeper-binding-quint-stage-a-459108216f6e411da9cde0632dd4e05e/result.json`, SHA `553d3eebf6efee93bda504ab9a25fe1ba46c51c73198429f53c1197a2e8323ce`.
- Loopback B1: `docs/experiments/carry-scheduled-work-binding-validation-20261029/b1-loopback/run/result.json`, SHA `4f70a2d09462b4180b137682eb76a786618fb9ac43300ef3eb7d0d77fbc4fb00`.
- Executed model: `specs/quint/solidity_lift/keeper_scheduled_work_binding.qnt`, SHA `eeb5060fff21a8b9960bb13bf612d030792d3d323e4abe680021f61ae02612e3`.

The historical native source-freeze memo416f is retained separately at
`/private/tmp/carry-scheduled-binding-native-sourcefreeze-memo416f.md`.
This updated status memo does not change that historical freeze or its results.
Old focused compiler outputs are archived losslessly. Missing loose output paths
must not be treated as missing evidence. Retention archive SHA is
`abf94be97890e136c49c5192519f0277db6d3b2d3ec931dd434082262f742000`.

No coverage, mutation or full formal-completion claim follows. The formal skill's
six library gates still govern any verified-enough or merge claim. Lean/NatSpec,
symbolic pre/postconditions, mutation, complete coverage and model proof remain
open. Native10k and bounded model execution do not replace those gates.

Suggested parent checks (under the existing resource guard/tool pins):

```bash
python3 scripts/check-carry-dormant-boundaries.py
python3 scripts/check-selector-conformance.py
forge fmt --check contracts/lib/KeeperScheduledWorkBinding.sol test/helpers/KeeperScheduledWorkExecutionHarness.sol test/KeeperScheduledWorkBinding.t.sol
forge test --match-path test/KeeperScheduledWorkBinding.t.sol -vv
```

Broader affected-family/ledger tests and repository gates follow the parent’s
change-control decision. No existing gate, resource floor, native flag or config
was changed to accommodate this work.

## Requirements and dependencies

- [Stage4 packet](CS3-CARRY-STAGE4-DECISION-PACKET.md),908–939 and1039–1047:
  actual transition revalidation and lifetime identity independent of quote/version.
- [Bounty stress](CS3-KEEPER-BOUNTY-STRESS-TEST.md),16–37 and163–165:
  durable demand-root boundary and no economic reward from stale/no-op/fragmentation.
- [Gain-cap design](CS3-GAIN-CAP-ACCOUNTING-DESIGN.md),1427–1453 and1593–1615:
  single controller custody and immutable Scheduled family/controller/ledger wiring.
- `IScheduledOneShot4626.sol:36–75`, `IAsyncExitLedger.sol:51–98`,
  `ScheduledOneShot4626Factory.sol:44–99`, `ScheduledOneShot4626.sol:283–381`:
  actual family interfaces and native lifecycle reused here.
- `KeeperWorkRootLedger.sol:144–166,306–338`: action identity is distinct from
  economic root creation and payment state changes.

Production persistent demand creation, per-request principal-basis authentication
and consumption, real controller forwarding/cutover, economic root terms, reward
curve, funding, payout and `minReward` handling remain **OPEN**. The library does
not create a satellite production controller or an additional custodian. No owner
economic decision has been inferred from the test authorizer or its literal data.

The queued-demand native13 publication retains the exact pre-run memo (SHA256
`18e01c4141723af86e28855d21f7d7ab86f2e618b4ec74da1ce59e54a0594f54`)
inside its archive, so this later status edit does not replace tested author
identity. It is a new current-Git-source epoch, not historical replay equivalence.
The untouched historical runner still refused the missing `FIX.diff` with exit2.
The accepted result covers the named thirteen-test suite and exact compiler
identity, ABI, storage layout and bytecode checks; it does not close full formal,
production, gas or remaining acceptance gates.

The 2026-10-30 symbolic7 publication records a new bounded execution at source
`9cd7adbcd054ea3b9fb04d2b2c346005a36c7e5c`, retaining the exact copied pre-status
memo. `check_ChangedCommitment` assumes explicit digest separation in
`test/KeeperScheduledWorkBindingProperties.t.sol:143`; it does not prove Keccak
injectivity. Halmos success closes these seven named checks only. Lean, Apalache,
coverage/mutation and production/full-formal acceptance remain open for this
slice. No owner choice, canonical Ledger, economic candidate or gas gate changes.
