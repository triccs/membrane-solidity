# Queued-demand binding: native13 evidence (2026-10-30)

This publication retains the focused thirteen-test native result for source
`5c8ea15a486731f42a0f0e91242f45dbc67c90d8`, with a new current-Git-source
epoch. It is not a successful replay of the historical runner. The unchanged
historical runner still exits2 because its required `FIX.diff` is absent.
`profile/historical-refusal.stdout` retains that refusal.

## Accepted scope

| Observation | Retained evidence |
| --- | --- |
| 13 PASS,0 FAIL,0 SKIP; wrapper0/native0; fuzz256 seed0x5c3 | `native/result.json`, `native/forge-test.stdout` |
| Exact52 compiler input/output sources and six selected artifacts | `native/result.json` → `compiled_identity`; full build-info and those six artifact JSONs |
| All1248 origin/copy before/after hashes match;1231 library namespace entries backed by 733 unique objects unchanged | `native/result.json` hash maps; all1248 copied inputs under `native/project/` |
| All18 committed project identity leaves | Seventeen reused copied leaves plus `git-identity-extra/test/KeeperScheduledWorkBinding.t.sol`; `profile/CURRENT_GIT_SOURCE_IDENTITY.json` |
| Current-source controls and selective dependency restoration | `profile/FUNCTION_CONTROLS.json`, `PURE_CONTROLS.json`, `PARENT_CONTROLS.stdout`, `PARENT_PLANNING.json`, `PARENT_RESTORATION.json`, raw restoration receipt and plans/helper |
| Parent prototype Python run:10 PASS in0.453s | `prototype/parent-tests.log`; scope in `docs/CS3-BRIDGE-COMPOSITE-COMMITMENTS-PROTOTYPE.md` |

The accepted independent read-only source review checked exact source/artifact
hashes, ABI, storage layout and bytecode, including the internal library's empty
layout AST proof. Review acceptance is limited to this focused result. Raw
OpenZeppelin unreachable-code warning5740 remains at `native/forge-test.stdout:4-8`.
The full build-info also retains four runtime/initcode warnings for two TEST
contracts. No warning was suppressed or rewritten in the retained evidence.

Observed elapsed time was27.9727s; peak sampled process-group RSS604667904 bytes;
minimum disk headroom2820382720 bytes; minimum free memory35%;193 samples, with
maximum gap0.756439s. These are sampled observations. Owned groups were
independently confirmed gone and sealed, with no cancellation signal.

## Identity and archive

- Result SHA256: `86fa8d742d4b7cb67311fe331035ab537b614adbe1bd289e9c4b05ffe9e6beab`.
- Current-source profile SHA256: `fe08a1c5c0f624cc97ee97a3d81e920f42f36a2a31c0267359c2a3a4ab1f61d7`.
- Git identity SHA256: `c49ce7957aa744fbe262bc8b4fb9e79b79927c74d1d88da70ef5cda07048bec9`.
- Frozen plan SHA256: `8d09309eba785d4889e40867c38b2dc6e16a5c394cd4633d152e97fed106657b`.

`archive-plan.json` lists1290 members,41204467 total input bytes, exact origins,
native original origins where applicable, names, sizes and SHA256 hashes.
`package_evidence.py` creates deterministic gzip/USTAR output with zero timestamps
and ownership; its separate streaming verifier checks every member without extracting anything.
Default verification is portable: names, headers, sizes, SHA256 hashes, gzip CRC
and trailer are checked against the retained plan with no original paths needed.
The explicit `--check-origins` option adds independent before/after hashes of
all original physical files for publication-time conservation checks. All operations have a60-second deadline; inputs
are capped at128MiB. Origins must be physical unique regular files. Existing
outputs are never overwritten and no cleanup is performed. Absolute origins in
the plan describe the original host and may legitimately disappear or change
after publication; only `create`, `check-plan` and optional `--check-origins`
verification require those original files.

From the repository root, after reviewing the plan and choosing the existing
physical destination directory:

```sh
python3 docs/experiments/carry-scheduled-work-binding-native13-20261030/package_evidence.py create --plan "$PWD/docs/experiments/carry-scheduled-work-binding-native13-20261030/archive-plan.json" --archive "$PWD/docs/experiments/carry-scheduled-work-binding-native13-20261030/evidence.tar.gz"
python3 docs/experiments/carry-scheduled-work-binding-native13-20261030/package_evidence.py verify --plan "$PWD/docs/experiments/carry-scheduled-work-binding-native13-20261030/archive-plan.json" --archive "$PWD/docs/experiments/carry-scheduled-work-binding-native13-20261030/evidence.tar.gz"
python3 docs/experiments/carry-scheduled-work-binding-native13-20261030/package_evidence.py verify --plan "$PWD/docs/experiments/carry-scheduled-work-binding-native13-20261030/archive-plan.json" --archive "$PWD/docs/experiments/carry-scheduled-work-binding-native13-20261030/evidence.tar.gz" --check-origins
```

The copied pre-run memo SHA256 is
`18e01c4141723af86e28855d21f7d7ab86f2e618b4ec74da1ce59e54a0594f54`;
it stays at `native/project/docs/CS3-KEEPER-SCHEDULED-WORK-BINDING.md`.
The later published status edit does not alter that authenticated pre-run author
identity. All profile, launch, config, stdout/stderr, Forge and restoration
receipts remain raw. Unselected standalone artifacts are omitted because the
full build-info retains compiler output. The existing content/dependency
archives are referenced, not duplicated; `external_archives` pins their durable
paths, bytes and hashes.

Full formal, production integration, coverage/mutation, gas and remaining
acceptance gates remain open. Economic questions stay parked; the canonical
Ledger is unchanged, the composite-commitments candidate is unadopted, R45/R46
remain OPEN and six outstanding gas failures remain unresolved.
