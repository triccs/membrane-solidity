# Scheduled-binding predicate and permitted-writer review — 2026-10-30

## Scope and source identity

Authorized defensive review of the owner’s Membrane repository. This is static
source review and documentation correction. No contract, test, script, skill,
Board, economic rule or owner policy is changed. No test proposal is adopted.

Reviewed repository: `triccs/membrane-solidity`, source worktree
`cs3-stage5-source-conservation`, branch `feat/carry-scheduled-work-binding`,
HEAD `01d3d775e756cf1eaf74e20ce64b3b3b72ca4b21`.
Published native38, diagnostic coverage and four selected variations remain
executed evidence at `f20dcaabeac2291bd98378c9a30a8ba859dd2221`, not a new run at
review HEAD. The library, harness and three selected Solidity suites have no
source diff between those commits. KSWB SHA-256 remains
`a09089f57eb734f11249a61d3166d3c58ce0ace01076e0a539f0c48f1b362cb3`.
Existing Python prototype edits, output/cache deletions and untracked files
were outside this review and left untouched.

Finish condition: trace unresolved predicates to their actual permitted
writers and wrapper assumptions, separate source-only exclusions from executed
evidence, and correct the guide’s stale measurement status without closing a
coverage, mutation, formal or production gate.

## Evidence classes and current result

- **Executed, previously published:** native38 and separately recorded
  minimum-IR38 each report 38 PASS, 0 FAIL, 0 SKIP. M01–M04 report respectively
  22/16, 23/15, 14/24 and 8/30 PASS/predicted FAIL. Source:
  `docs/experiments/carry-binding-review-20261030/REVIEW.md:23–35`.
- **Diagnostic only:** LCOV186/192 lines and15/26 branches. Actual compiler
  input/output was retained, but minimum-IR source maps warn about accuracy.
  Apparent line220/branch251 gaps conflict with exercised paths. Coverage uses
  Forge’s fixed STATIC_FUZZ_SEED, distinct from native0x5c3. Source:
  `docs/experiments/carry-binding-review-20261030/README.md:27–44`.
- **Static witness/exclusion:** the writer analysis below establishes only
  implications of the unchanged sources, fixed real-family construction and
  current atomic test wrapper. It is not a new dynamic witness, universal
  unreachability proof or future-controller guarantee.
- **NOT RUN in this review:** compiler, native tests, coverage, mutation,
  symbolic solver, Lean, Quint/Apalache, archive verification and heavy jobs.
  Prior executed evidence is cited rather than rerun.

The four manual variations are individual detector observations. There is no
L7 inventory, qualifying denominator or aggregate kill rate. Source:
`docs/experiments/carry-binding-review-20261030/REVIEW.md:50`.

## Current wrapper and writer boundary

```text
fixed real factory/child/ledgers + private controller Binding.State
  authorizer -> admit(demand ID, shares, basis)
  keeper     -> start(ID)    -> beginStart -> real requestExit -> completeStart
             -> finalize(ID)-> beginFinalize -> real finalizeExit -> completeFinalize
             -> reconcile(ID) -> original-ticket observation/replay
  external venue/token callbacks -> wrapper entrypoints -> entered guard
```

`Binding.State` is private to the test controller, and constructor fixes the
factory, venue, asset, WorkRootLedger and predicted child. Activation accepts no
pins. Admission checks the fixed test authorizer. START/FINALIZE pass actual
child returns within the same public method. Source:
`test/helpers/KeeperScheduledWorkExecutionHarness.sol:17–53`, `:64–82`.
The authorizer stands in for missing production demand/basis provenance
(`:11–12`). Its permitted admission is not proof of economic-job uniqueness,
principal provenance or producer consumption.

The library alone writes configured pins/hash, demands, phase, active-demand
identity, entered guard and flight state (`contracts/lib/KeeperScheduledWorkBinding.sol:108–115`,
`:126–143`, `:155–162`, `:185–194`, `:214–219`, `:239–245`, `:264–274`, `:333–347`).
The harness exposes no external split begin/complete method. Callback rejection
therefore supports `_enter` reentrancy, not each wrong-flight arm. The instrumented
postcheck runs after library success and cannot establish natural library
postcondition mismatch reachability (`test/helpers/KeeperScheduledWorkExecutionHarness.sol:64–78`,
`:101–105`).

## Binding predicates: field-level source exclusions

These are conditional source arguments after successful configuration. They
assume the exact direct factory/child/ledger implementations, fixed chain ID,
atomic current harness, and no code or storage intervention. They do not
remove branch arms from a coverage denominator.

| Guard/data | Actual writer and stability condition | Evidence limit |
| --- | --- | --- |
| Factory, child and WorkRootLedger code presence (`L:355–356`) | Deployment/environment determine code existence. Child recognition separately compares current child codehash to the factory snapshot (`F:88–92`). | No code-absence negative run is established here. |
| Factory recognition, config-to-child entry and child runtime hash (`L:361`, `:367`, `:372`) | `createTerminal` rejects an existing config, then persists three registry records (`F:45–57`). These are write-once storage records in this source, not immutable variables. | Stability depends on the trusted factory code and no storage/code intervention. |
| Child factory/controller/venue/terminal asset/family/version/capabilities/finality/configurationHash/async ledger (`L:361–368`) | Constructor-assigned immutable child fields (`C:64–74`, `:117–129`), returned by `binding` (`C:140–154`). | A wrong initial tuple can reject configuration. Honest postconfiguration stability does not exercise each rejection arm. |
| Intermediate and bridge asset (`L:362–363`) | Literal zero in the real child’s accessors and binding (`C:132–154`). | Applies to this family, not arbitrary implementations. |
| AsyncExitLedger vault and WorkRootLedger vault (`L:368–369`) | Constructor-set ledger identities (`A:100–106`; `W:12`). | Foreign-controller probe rejects a child controller mismatch, then foreign work-ledger vault mismatch. Matching tuple succeeds (`T:396–412`). Other conjuncts are not separately exercised. |
| Stored pins/hash and digest (`L:351`, `:371–373`) | Library configure writes pins/hash once (`L:108–115`). Digest includes `block.chainid`, controller address, pins, binding and factory runtime snapshot. | Fixed-chain-ID is essential. Unchanged complete inputs deterministically produce the same hash. Detecting changed inputs assumes non-collision; injectivity is not proved. No configured-storage corruption is exposed by the harness. |
| Venue runtime hash inside child binding | Constructor stores `venue_.codehash` (`C:128`), and `binding` returns that snapshot (`C:154`). | `_checkPins` does not compare current venue codehash. It must not be described as a live venue-runtime check. |

Abbreviations in this and later tables: `L` =
`contracts/lib/KeeperScheduledWorkBinding.sol`; `F` =
`contracts/vaults/ScheduledOneShot4626Factory.sol`; `C` =
`contracts/vaults/ScheduledOneShot4626.sol`; `A` =
`contracts/vaults/AsyncExitLedger.sol`; `W` =
`contracts/vaults/KeeperWorkRootLedger.sol`; `T` =
`test/KeeperScheduledWorkBinding.t.sol`; `H` =
`test/helpers/KeeperScheduledWorkExecutionHarness.sol`.

## Flight and native-transition predicates

| Predicate arms | Permitted writer/control path | Classification and limit |
| --- | --- | --- |
| `_flight`: `!entered` (`L:341`) | `_enter` sets true (`L:336`). Neither wrapper calls complete after `_leave`, and native failures bubble without catch (`H:64–78`). | Excluded by this atomic wrapper and normal EVM storage isolation. Not a future-controller guarantee. |
| `_flight`: demand ID differs (`L:341`) | Begin writes input ID (`L:156`, `:214`); wrapper forwards the same unchanged ID (`H:65–67`, `:72–74`). | No external split completion or direct storage setter exists. Callback rejection is not this mismatch-arm coverage. |
| `_flight`: operation differs (`L:341`) | START writes1, FINALIZE writes2 (`L:157`, `:215`); complete helpers ask for1/2 (`L:170`, `:227`). Settled observation leaves then skips complete (`L:204–207`; `H:75–76`). | Excluded by current literal-matched orchestration. Future misordering remains possible if a controller violates that obligation. |
| START ticket/count/returned ID/key/epoch (`L:177–178`) | Child increments epoch, derives key, opens one ledger ticket and returns/stores the resulting ID/key (`C:322–342`). Ledger increments count once (`A:175`). | Successful native return fixes these relationships. No new executed rejection coverage for each conjunct. |
| START snapshot balance/supply lower bounds and exact retirement (`L:179–180`) | Child rejects shares exceeding controller balance before request (`C:295`), then burns exactly shares (`C:340`). Shares cannot transfer between holders (`C:385–395`). | Oversized shares can make a snapshot guard false mathematically, but native rejection preempts library completion. Do not count that as library-arm coverage. |
| START ticket PENDING and zero receipts (`L:184`) | Child opens with immediate receipt0 (`C:334`); ledger initializes PENDING and cumulative receipts0 (`A:178`, `:187–188`). | Conditional exclusion after successful real-child return. |
| FINALIZE pending state/receipt0/active ID/key/epoch (`L:209–213`) | Child request owns active facts (`C:322–344`). Finalize records any measured positive receipt and immediately settles (`C:375–376`), without an intervening external call. | Real permissionless finalization reaches SETTLED observation first (`L:204`). No reachable partially recorded intermediate ledger state is established through this child. |
| FINALIZE returned ticket, SETTLED, receipt monotonicity/exact delta, unchanged count (`L:234–237`) | Child captures active ID (`C:349`), measures receipt (`C:369–373`), records exactly it, then settles (`C:375–376`; `A:212–216`, `:337–355`). Finalize opens no ticket. | Source-conditioned successful-return relationships, not separately executed false arms. |
| Terminal active ticket nonzero (`L:279`) | Authorizer can issue an unbound second request after direct settlement (`H:107–110`). | Existing reopened-request test is a real rejection path (`T:276–280`). It stops while the new ticket is active. |
| Terminal key nonzero with ticket zero (`L:279`) | Successful request sets both, successful finalize clears both (`C:341–342`, `:378–379`). | No key-only state writer exists in this child. Existing reopening stops at the earlier ticket-ID arm. |
| Terminal epoch differs with ID/key clear (`L:280`) | A later request increments epoch, then its permissionless finalize clears active fields without changing epoch (`C:322`, `:348–382`). | SOURCE-ONLY witness below is permitted by the current unbound helper. The epoch arm must not be classified universally unreachable. |
| Reconcile unsettled original ticket (`L:258`) | Real started ticket remains PENDING before direct settlement. | Existing pending reconcile rejection (`T:272–275`), not proof of every terminal guard. |

Source paths through start/finalize/reconcile and authorized admit encounter
`_enter` before flight writes (`L:333–337`). Unauthorized admit can fail the
outer `onlyAuthorizer` check first (`H:39–53`). Configure separately checks
entered first (`L:109`). `_leave` deletes flight and clears entered after
completion (`L:345–347`). Existing executed callback tests dynamically reenter
START only (`T:363`, `:383`), supporting that entered rejection without
covering each `_flight` false arm or dynamically exercising every entrypoint.

### Epoch-only terminal rejection: unexecuted source witness

```text
start D -> mature/direct-finalize ticket1
        -> authorizer unboundRequest ticket2
        -> mature/direct-finalize ticket2
        -> reconcile D
           original ticket1 SETTLED; active ID/key0; epoch advanced
           -> L280 epoch mismatch
```

This is an UNEXECUTED path through existing permitted methods, not a test pass,
new production defect or proposed recovery policy. It requires remaining funded
shares and maturation of both requests. The current test controller permits it
through `unboundRequest` (`H:107–110`). A binding-only controller without that
extra request route excludes this particular witness. The existing reopening
test does not isolate it because active ticket2 short-circuits the first OR
arm (`T:276–280`; `L:279–280`).

## Ticket-field predicates and ledger authority

Every ledger mutation is restricted to the immutable child vault (`A:95–97`,
`:381–382`). The child accepts request only from its immutable controller
(`C:291`, `:398–399`), while finalization is permissionless (`C:348`). Thus a
keeper cannot directly rewrite the ledger merely because its mutation methods
are externally callable.

| `_ticket` field arms (`L:314–319`) | Real permitted source writer | Source-conditioned conclusion |
| --- | --- | --- |
| venue, terminal asset, beneficiary, external key, retired units, reserved basis | Child open params from immutable venue/asset/controller, derived key and library-bound request inputs (`C:325–336`), copied at `A:179–186`. | Match committed request after actual return. Alternative initial beneficiary or basis requires a different controller/native route or implementation. Ledger beneficiary replacement requires vault authority (`A:290–294`), with no route in this child. |
| capabilities | Child constructor fixes0x03 (`C:105`, `:123`), open copies it (`C:325`; `A:177`). | Alternative family capability is not produced by this child. |
| intermediate asset, bridge asset, immediate receipt, bridge advance, staleAt | Child supplies literal zero (`C:328–329`, `:334–336`), copied by ledger (`A:181–182`, `:187–192`). | Ledger bridge-advance writer requires vault authority (`A:260–264`). Alternate ledger APIs alone do not show a child-accessible path. |
| attempts | Open initializes1 (`A:193`). | Rekick can update attempts/key (`A:268–285`) but needs ledger-vault authority and a corresponding child route. This child supplies neither a rekick route nor that capability. |
| cumulative intermediate receipts/consumed, returned receipt units, restored basis | Fresh ticket defaults zero. Intermediate receipt/consumption writers (`A:221–245`) and cancellation/restored-basis writers (`A:305–327`) require vault authority. | No corresponding route in this exact scheduled child is established. Source exclusion is conditional on unchanged child code and storage isolation. |

These arguments trace the real family rather than substituting an in-repo
ledger mock, direct storage mutation or malicious internal caller. They are
not semantic branch measurements. No arm has been removed from a denominator.

## Test-evidence limitations and remaining acceptance

The published review retains three dedicated-test gaps: zero shares, admission
before activation, and configuration while entered (`L:127`, `:334`, `:109`).
They remain source-reviewed proposals, uncompiled, unrun and unapplied here.
The partial-claim rollback test’s generic `expectRevert()` (`T:320`) accepts an
unintended earlier InvalidPhase under M03, although24 other suite failures detect
M03. That is a test-precision limitation, not a confirmed production defect.
Source: `docs/experiments/carry-binding-review-20261030/REVIEW.md:11–15`.

Exactly two broad `expectRevert()` calls occur in the three selected suites: malformed
request (`T:304`) and partial claim (`T:320`). Partial claim keeps native pending
state and intends `NativeRequestNotTerminal` (`C:365–366`). M03 instead fails
`_active` before the native call. The passing-test log has no nested trace, so
the earlier-error mechanism is source-corroborated by neighboring failures, not
a directly traced call stack. That test has no same-test fault-clear/finalize
retry. The malformed-request test does clear its fault and successfully retry
START (`T:312–313`), and it fails under M04. No additional demonstrated
wrong-error pass is established. The properties helper checks failure plus
four-byte length and selector (`test/KeeperScheduledWorkBindingProperties.t.sol:406–411`);
MultiDemand uses explicit selectors (`test/KeeperScheduledWorkBindingMultiDemand.t.sol:249–262`).

The prior eight selected properties at10,000 cases retain their bounded native
credit. Seven accepted symbolic checks, bounded Quint runs and B1 reachability
also retain their published scope. B1 established historical Java/Apalache
runtime and fourteen-action reachability, so Apalache must not be described as
never run. Halmos7 uses positive bounded shares, bounded basis including zero,
and an exact1:1 venue.
Changed-commitment rejection assumes distinct digests
(`test/KeeperScheduledWorkBindingProperties.t.sol:24`, `:90`, `:114`, `:143`, `:373`).
Lean remains UNVERIFIED: `NativeChecks` are assumptions, global active/entered/flight
state and failed rollback are omitted
(`specs/lean/MembraneSpec/Keeper/ScheduledWorkBinding.lean:5`, `:18–35`, `:128–130`).
This review does not reclassify them as
complete per-function coverage, Lean-accepted refinement or Apalache safety
proof. The six-layer library standard remains open: missing accepted pinned
Lean compilation/correspondence, complete property correspondence, qualifying
safety proof, individual semantic coverage dispositions and a qualifying
mutation inventory/rate are not supplied by this source review.
Sources: `docs/CS3-KEEPER-SCHEDULED-WORK-BINDING.md:141–145` (pre-correction
line numbers), `.agents/skills/formal-verification/SKILL.md:132–139`,
`docs/experiments/carry-scheduled-work-binding-symbolic7-20261030/README.md:14–33`,
`docs/experiments/carry-scheduled-work-binding-validation-20261029/b1-loopback/REVIEW.md:13–23`.

The guide correction marks the old NOT RUN measurement row historical and
links the newer published bounded evidence. It changes status only. No
KNOWN-BY-DESIGN ruling, production integration, economic choice, gas-target
resolution, optimization adoption, R45/R46 closure or Stage6 advancement follows.

## Preparation verification record

| Check | Status | Scope |
| --- | --- | --- |
| Review HEAD and relevant Solidity diff against tested commit | PASS, source inspection | HEAD01d3d775, relevant library/harness/three-suite diff empty againstf20dcaab. |
| Existing review and parent-proof hashes | PASS, local hash comparison | Existing coverage proof8d2fed1f… and M02–M04 proof91de5243… match published pins. |
| Predicate/writer and atomic-control review | Static review | Conditional source conclusions above. No dynamic witness added. |
| Documentation patch application precheck | PASS | `git apply --check` against review HEAD. No canonical file written. |
| Compiler/tests/coverage/mutation/formal/archive jobs | NOT RUN | No new execution evidence claimed. |
| Canonical publication and Board synchronization | Parent handoff | This preparer wrote temporary proposals only. Root owns final source verification and any authorized publication. |

## Parent publication checks

The parent read the actual proposal diff, spot-checked the cited writers and
wrapper, and obtained a separate nonauthor review. That review required the
zero-basis, authorized-admission and hash-determinism wording corrections above.
All corrected proposal hashes matched before application.

Parent checks passed: exact two-file application precheck, applied-byte hashes,
relative Markdown target existence, unchanged library/harness/three-suite source
against tested `f20dcaab`, and documentation whitespace validation. No compiler,
native test, solver, coverage or archive job ran in this continuation.
The new epoch-only sequence remains unexecuted. This is review evidence only.

## Terminal-record preservation: paper review only — 2026-10-30

A separate read-only review supports equality of an entire ABSTRACT settled
record at every finite prefix of the existing Lean relation. This is a paper
induction over the current definitions, not a written or compiler-accepted
full-record `StoreStep`/`Run` theorem.

Let key A hold settled record d. For an admitted abstract transition:

```text
same key A      -> terminal local step preserves exactly d
other key B    -> pointwise put leaves A unchanged
finite Run     -> induction composes these two cases
```

For the same key, an accepted admission retry returns exactly d
(`specs/lean/MembraneSpec/Keeper/ScheduledWorkBinding.lean:136–138`). This also covers
matching digests from different inputs. Stored-record preservation needs no
hash-injectivity assumption. START requires
COMMITTED, while FINALIZE and observation require STARTED (`:145–156`). Reconcile
is identity (`:157–158`). The existing `terminal_phase_cannot_reopen` theorem
actually concludes `after = some d` (`:214–223`), supporting full local abstract
record preservation rather than phase preservation alone. For a different key,
pointwise store update preserves the prior key (`:233–246`). Finite `Run`
composition (`:263–266`) supplies the paper induction. The existing published
run theorem is only `run_preserves_admission` (`:268–278`). The stronger
full-record run theorem has NOT been written or checked.

The concrete writer inventory independently supports preservation of prior
stored terminal records under the exact atomic wrapper and normal storage
isolation assumptions. Existing admission returns before new-demand writes
(`contracts/lib/KeeperScheduledWorkBinding.sol:130–141`). START writes only its
selected demand (`:185–192`). Terminal creation writes phase/evidence (`:241–242`,
`:271–272`), and terminal reconcile returns stored evidence (`:248–252`).
`completeStart` has no fresh phase check. Correct flight/controller sequencing
is therefore essential. This is not a library-alone theorem or a guarantee
about an arbitrary future controller.

Abstract equality is not a full Solidity refinement proof. Lean `Evidence`
(`specs/lean/MembraneSpec/Keeper/ScheduledWorkBinding.lean:88–94`) omits concrete
`actionKey`, `beforeHash` and `afterHash`
(`contracts/lib/KeeperScheduledWorkBinding.sol:39–55`). Concrete full-record
preservation and abstract full-record equality remain separate source arguments.
Lean compilation remains unverified. Failed-operation rollback, global
active/entered/flight state, native checks, provenance and economic-job
uniqueness remain outside this paper claim. No theorem, code, test or runtime
job was added or executed. Formal and production acceptance remain OPEN.
