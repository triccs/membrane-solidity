# O11 review and independent challenge — 2026-10-30

Scope: authorized defensive validation of the user's own Membrane Solidity repository. Review only. No adoption, policy change, or production implementation.

Tested source: `triccs/membrane-solidity`, branch `feat/carry-scheduled-work-binding`, commit `f20dcaabeac2291bd98378c9a30a8ba859dd2221`.
Relevant working-tree difference: three Python prototype test methods are modified locally, not committed. The Solidity test additions remain an unapplied temporary proposal.
The prototype is nonadopted. Canonical `CuratorCarryLedger.sol` remains `fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8`.

## Findings

1. **Test precision gap: partial-claim validation accepts the wrong error.** `test/KeeperScheduledWorkBinding.t.sol:316–327` uses unqualified `expectRevert()` at line320. The isolated M03 variation wrongly records the root as the active demand (`contracts/lib/KeeperScheduledWorkBinding.sol:190`). Finalization then stops at `_active` (`:329–330`), before the intended claim validation. The partial-claim test still passes (`M03/forge-test.stdout:23`). The wider suite detects M03 through 24 other failures. This is an evidenced test-quality limitation, not a confirmed production defect. Recommended follow-up: check the specific expected failure and preserve the rollback assertions.

2. **Three real guard cases lack dedicated executable evidence in this test epoch.** These are zero-share admission (`contracts/lib/KeeperScheduledWorkBinding.sol:127`), admission before configuration (`:334`), and configuration during an entered operation (`:109`). A source-reviewed three-test proposal exists. It was not applied, compiled, or run. Its predicted total of41 tests must not be reported as a passing suite.

3. **Coverage source mapping cannot justify mechanical closure.** The captured LCOV reports186/192 lines and15/26 branches. Minimum-IR warns that source maps can be inaccurate. The apparent gaps at line220 and branch251 conflict with existing exercised paths. Remaining internal defensive guards require predicate review. No general unreachability or full-coverage claim follows. See the retained `PREDICATE_MATRIX.md` and parent coverage proof.

No new source-backed production defect was confirmed in this bounded review. This does not provide a full Carry audit verdict.

## Completed validation

| Check | Observed result | Acceptance scope |
| --- | --- | --- |
| Ordinary native baseline |38 PASS,0 FAIL,0 SKIP | Existing scheduled-binding graph only |
| Captured instrumented run |38 PASS,0 FAIL,0 SKIP | Diagnostic, actual same-invocation compiler I/O |
| M01 terminal-evidence variation |22 PASS,16 predicted FAIL | One manual detector |
| M02 caller-attribution variation |23 PASS,15 predicted FAIL | One manual detector |
| M03 active-demand variation |14 PASS,24 predicted FAIL | One manual detector |
| M04 supply-transition variation |8 PASS,30 predicted FAIL | Wrong rejection of valid transition |
| Local nonadopted Python prototype |13 PASS | Three local test additions, not published implementation |

The parent recomputed the actual input maps, compiler source/settings/AST/artifact identities, raw-log hashes, exact failure sets and reasons, and retained baseline. Separate nonauthor Sol reviews challenged all four variations and the captured coverage. This is model-based independent review, not an external audit.

Every variation compiled38 selected test bodies from54 compiler sources and exactly one changed source input among1,250 mappings. Each retained eight selected artifacts and73 native outputs. Native process exit1 is expected for these deliberately incorrect variations. Wrapper0 means evidence collection succeeded, not that incorrect code passed.

The original baseline wrapper2 and failed first coverage export remain preserved. Their parent acceptance covers only the successful ordinary-native phase. The later compiler-recording run is separate evidence.

No additional compiler or solver job ran during final parent reproof. All recorded native process groups were confirmed absent. Resource limits and cancellation checks were preserved.

## Retained parent evidence

- `PARENT_M01_REVIEW.json`: `408d26979f9aaa3bf84d58f8012ede19a40149b0eb30f4bd51c346de61db6523`. Its pending-independent-review field is historical. Subsequent independent review accepted the result.
- `PARENT_M02_M04_REVIEW.json`: `91de5243afd3b3e26467d40de722ee354c01ffcffbcbe16fe0df1c427ae17d8c`.
- `PARENT_COVERAGE_REVIEW.json`: `8d2fed1f82a1d136299b34ea11b82fa592b856eeb8bc38bac592fa09176b3139`.
- M01 original receipt: `55dc01b63be29b940d54f36cd8b4cad4e5a8e6c13169f9a8e7c2e09a519f2b57`.
- M02 original receipt: `e92f3da2083d310bed6c8b84f68ddb1deb9729e5b8dbecbdf06068fd417c2f06`.
- M03 original receipt: `57935c797bf4fbd075fabc4350bfc1aae4a7a9c1618872763b445d2697e09a09`.
- M04 original receipt: `e662b1d540d6c765eec343cd11838e3efc049e9b879bcad82db80de273473932`.
- Captured coverage original receipt: `55fa442e7cc0e54cf180bb5155c87b5160703fd36cd79b2ac806dff9e7467949`.

No aggregate mutation denominator, full formal acceptance, production-size waiver, or Stage6 advancement is claimed. Six gas targets remain RED. The optimization candidate remains UNADOPTED. R45/R46 and owner decisions remain open. No design choices were made.
