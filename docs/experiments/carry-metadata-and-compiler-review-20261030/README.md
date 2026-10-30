# Carry metadata consistency and inconclusive compiler attempt — 2026-10-30

**Review evidence packet.** Metadata source consistency is parent-accepted. The subsequent compiler attempt is terminal and **INCONCLUSIVE**, with no accepted compiler result. No retry was made in this review round. No production contract, canonical test, owner choice or acceptance gate is changed.

```text
metadata source-entry review
    30 controls + 100 entries / 43 paths → PASS within source-consistency scope

fresh compiler pair, one attempt
    preflights + qualifying controls → launch
    CLI exit 2 / INCONCLUSIVE → named RESULT.json absent
                               ├── original stdout/stderr: empty
                               └── candidate files: absent
                                    → no accepted compiler observation
```

## Metadata result

All 100 selected raw-metadata source entries match their frozen variant bytes, length, SHA-256 and Keccak. Entry counts are 8, 42, 8 and 42 across 43 unique paths. Only Ledger differs between variants. Parent v2 controls passed all 30 tests and actual bindings exited 0. Valid output is byte-identical to the original result.

The [metadata draft](metadata/README.md) and its existing 26-file manifest are retained unchanged. Its publication hold, compiler-NOT-LAUNCHED wording and prospective relocation instructions describe preparation time, superseded by this wrapper's terminal account. No duplicate alias layer was added. Original v1, numeric-parser correction records, parent commands and logs remain retained.

| Metadata evidence | SHA-256 |
| --- | --- |
| `metadata/instrument/PARENT_v2_CHECKS.json` | `d8d20d492ea08046b057c7fc2ac4bf771845cbcc4e462f4508c257c420556830` |
| `metadata/instrument/results-v2.json` | `d31bd942ad2673c01c68dd8e01b548d6dab9d5fc2cb6c32c7ba66deb12c67165` |
| `metadata/instrument/metadata_source_binding.py` | `5035c348caff658b65e096e8febc87ef8f706ef588e362d608baa545490f2a86` |
| `metadata/instrument/test_metadata_source_binding.py` | `957c5067ccf0c8388a83073614cda624bb042e6369de7051fa2a4ddba96ca401` |

This is source consistency only. Declared closure membership does not independently establish import completeness, full compiler provenance, AST/ABI/source semantics, metadata-CID binding, bytecode authenticity or installed runtime equality.

## Compiler preparation and terminal observation

The frozen source epoch is `membrane-solidity@15e9203459bbe7ffb89d8c591ca1821abebac49a`. The explicit CS-3 worktree matched all 126 compiled-closure source pins and three config pins. The main checkout was unsuitable for those frozen inputs. The final frozen [PLAN](compiler-review/frozen-proposal/PLAN.json) SHA-256 is `79dd39819963d0e4330c0711b5d4c3763f7f36b516ae0686e1a876b3b156c7b5`.

Parent prelaunch receipt: [PARENT_79dd_PRELAUNCH.json](compiler-review/parent-observations/PARENT_79dd_PRELAUNCH.json), SHA-256 `0a08fe16743a76628664e5959fcd2852d116940e6ce25ea76f929375aee4718b`. Revised synthetic controls recorded 48 PASS and one explicit skip. Actual-`ps` controls passed 49 of 49. Input and actual resource preflights exited 0. These qualify preparation and do not constitute a compiler result.

The parent started the pair once, with native session 72573. The command terminated with exit 2. Retained [CLI stdout](compiler-review/parent-observations/compiler-command.stdout) reports `INCONCLUSIVE` and names an absolute `RESULT.json` path. **That result file does not exist.** The [run directory](compiler-review/frozen-proposal/runs/fresh-pair-01) contains only `original.stdout` and `original.stderr`, both zero bytes. No candidate files exist. Empty logs do not establish successful compilation or an accepted original-side result.

The post-run named-process scan found no visible compiler, solver or archive process. Its exact name pattern and observation scope are retained in the parent record, with an empty `terminal-heavy-processes.txt`. The full machine process listing remains private locally and is not published. Exact owned PGIDs and formal cleanup flags were not retained, so this scan is not accepted cleanup authentication. Data free space was 2,000,171,008 bytes, below the 2,147,483,648-byte reserve. The exact termination cause and terminal resource metrics were not retained. These observations do not identify the cause or justify inferring a disk-guard termination. No resource trace, cancellation classification or missing compiler receipt is reconstructed from inference.

The [parent terminal observation](compiler-review/parent-observations/PARENT_TERMINAL_OBSERVATION.json), SHA-256 `92fd324dc9a82653e340ba2d3099c84addbbbee735244671b58a8a8f55d669a1`, records the missing result, observed directory contents, command exit and process/disk observations. It is a parent observation, not an accepted supervisor receipt. H1/H2/H3 remain INCONCLUSIVE or untested. Source freeze is now released for review documentation only; production source bytes remain unchanged.

## Preserved failures and evidence layout

`compiler-review/frozen-proposal/` retains final PLAN, HANDOFF, runner, controls, helpers, configs, input descriptors, both complete embedded standard-JSON inputs, selected saved artifacts, preparation history and raw control failures. The inputs total 5,022,369 bytes and preserve both variant contents without a new reconstruction or alias layer. No duplicate historical full input JSON was present to omit.

`compiler-review/parent-observations/` retains parent control logs, input/resource preflights, raw CLI stdout/stderr and terminal process/disk observations. Historical preparation README/HANDOFF status fields and old pin manifests are preserved verbatim as records of their original stage. The top-level manifest enumerates actual retained publication files rather than imply all paths named by historical manifests still exist.

The earlier actual-OS group-zero fixture recorded 47 passing controls and one EPERM error during observation and SIGTERM cleanup. Its classification remains ENVIRONMENT_INCONCLUSIVE, cause unknown. It is not a deadlock proof. The later passing actual-`ps` revision supersedes readiness status and preserves the original failed evidence.

Receipt persistence/deadline corrections cleared independent review before the qualifying controls and launch. The actual attempt's missing result is a separate observed limitation; passing synthetic controls does not supply that missing receipt or explain its absence. No retry, archive build, installation or solver work is added by this publication.

## Review findings and publication checks

The missing accepted compiler result remains an evidence blocker. The retained files cannot authenticate historical bytecode or explain the facet delta.

The diagnostic also failed to retain its stop reason and terminal cleanup/resource fields when no result receipt was persisted. Future diagnostic work should retain a bounded fallback failure record and report whether the named receipt actually exists. This review records that limitation without reconstructing missing data.

The parent independently verified all copied payload hashes and replayed the relocated metadata instrument. Both commands exited 0. All 30 controls passed, and all 100 bindings across 43 paths reproduced the exact `d31bd942…` result. The [parent relocation receipt](parent-publication/PARENT_RELOCATION.json) and raw outputs preserve those checks. The parent inspected the scoped staged diff and verified the final payload manifest. Only review documentation and evidence are staged. Compiler execution was not repeated during relocation.

Compiler-cause and 598-byte facet-delta questions remain unresolved. Upstream AST/name sensitivity references in the retained metadata draft motivate a possible diagnostic direction; this attempt supplies no concrete counterexample or causal result.

Candidate **UNADOPTED**, six gas targets **RED**, Stage 6 inactive, full formal and production acceptance **OPEN**, and parked owner choices/R45/R46 remain unchanged. No policy decision or goal-completion claim follows.

Source destination: `docs/experiments/carry-metadata-and-compiler-review-20261030/`. Run metadata relocation commands from the source repository root, using fresh TMP result paths:

```sh
python3 -E -B docs/experiments/carry-metadata-and-compiler-review-20261030/metadata/instrument/test_metadata_source_binding.py --source-root "$PWD" > /private/tmp/carry-metadata-final-controls-new.json
python3 -E -B docs/experiments/carry-metadata-and-compiler-review-20261030/metadata/instrument/metadata_source_binding.py --source-root "$PWD" > /private/tmp/carry-metadata-final-results-new.json
```

Expected exits are 0 and 0. The bindings result must match `d31bd942ad2673c01c68dd8e01b548d6dab9d5fc2cb6c32c7ba66deb12c67165`. Relocated replay passed with the receipt above. Original absolute preparation paths remain historical provenance; the frozen compiler runner is not a portable replay authorization.
