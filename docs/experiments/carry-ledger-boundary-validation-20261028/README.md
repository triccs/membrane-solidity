# Carry Ledger boundary validation snapshot — 2026-10-28

The four successor test sources are COMMITTED and PUSHED in `e5265cf9`. This evidence packet preserves their exact validation snapshot. Independent parent archive verification is recorded in `PARENT_ARCHIVE_REVIEW.json`. Original and candidate native runs each passed **66 tests across seven suites**, raw Forge exit 0 and wrapper exit 0. Both include the unchanged native gas benchmarks. Instrumented candidate coverage passed **65 tests**, excluding only `test_Gas_ColdWorstBranchWithdrawalBatchFitsReserveSchedule` from instrumentation. The exclusion does not alter either native selection.

```text
exact 1,246-input maps ├─ original native:  66 PASS, 42 compiled sources
                      ├─ candidate native: 66 PASS, 42 compiled sources
                      └─ candidate coverage:65 PASS, 43 compiled sources
first guard86 refusal → precompiler, no tests executed, retained unchanged
```

Original receipt SHA is `9b85e5d4217ce12cb1c5ee17fc8aa49ac0a549f14b4d00b5ce06a8af770d9811`. Candidate SHA is `4afc6787eb00e398cc1d41113a7f5f4eb306ab1f954e48370d722e22f6c87e19`. Coverage SHA is `3e7e012cc7c2370c784fa76fe887f213d652994d1320632049cd204742a42986`. All three native/coverage terminal receipts and their separate `parent-review.json` files are archived under `runs/`. The parent verified all 1,246 physical inputs, exact named PASS outcomes/phase hashes, native compiler artifacts/build-info and cleanup/sealed cancellation. Coverage also rechecked its own candidate native66 baseline before/after. The initial wrapper86 headroom refusal remains an inconclusive precompiler refusal, not a test failure.

Supplied Ledger LCOV records are **LF439/LH428; BRF92/BRH82**. LCOV SHA is `ce48591e6a3fb1a1bb3ce982333923b316979c875a96d65e7ee5eb9a23681a44`. This adds two emitted branch hits compared with the earlier61-test coverage snapshot. It does not resolve source-AST denominator completeness, return-line mapping gaps, unvalidated raw function fields or every unreachable/test gap. Whole-Ledger coverage acceptance remains OPEN. Exact LCOV and the full supplied line/branch/uncovered records are retained, without automatic waivers or a percentage/gate claim.

The successor extends the earlier62-test snapshot with four boundary tests. The current four added test files contain 19 tests: six Journal, five temporal, four share-history and four boundary cases. Exact source bytes, before-formatting images and formatting diffs are archived. Journal data deliberately distinguishes modern withdrawal batches/raw observation lots from legacy converted-reward receipts. The source commit and this packet do not change production contracts or economics. The [earlier expanded62 packet](../carry-ledger-expanded-validation-20261028/README.md) and [paired saved-IR packet](../carry-maturity-ir-diagnostic-20261028/README.md) remain separate immutable epochs.

The [archive](evidence.tar.gz) has **831 regular members**, 72,504,027 payload bytes and 8,189,079 compressed bytes, SHA `d0385ce2a61d427e5b575359c94a8beeffd93882a47c4954d44e402cffcca95d`. Its [external manifest](EVIDENCE_MANIFEST.json) records every exact origin, length, SHA and deterministic header. It contains all **749 content-addressed input objects**, both complete1,246-path maps including1,231 library paths each, runner `2819f8c913f39cc314ad8da42aef23c3d0daa0b2e3013005cfce4202387eb717`, manifest `951e2d3d70efc32496f24c2122e4243af7a05fba9563d4b75e9f08f9034f6f33`, exact helpers/input pins, all raw configs/logs/receipts/reviews, first guard86 refusal, native selected Ledger artifacts and both complete42-source compiler input/output/build-info records with AST. Unselected regenerable native artifacts had already been cleared after parent verification, as recorded in each native parent review. This packet does **not** claim that every separate serialized artifact remains live or is individually archived.

No full cache tree or toolchain executable is included. Current compiler binary SHA remains `81515b0e53deaa266d549545ccaac0a5a96e6d4e8201c77f673b2c710976d9ea`; historical compiler binary hash remains unknown. The missing historical dependency metadata pin remains explicitly UNAVAILABLE, while all actual current source bytes are retained and hash-bound. These distinctions do not make known historical compiler outputs unknown.

Packaging streamed directly from checked origins with a 1 GiB free-Data floor and a compressed cap below64 MiB. Minimum observed free Data space was 2,167,595,008 bytes. It launched no Forge/compiler/Slither/Node/Java process and removed no originals. Author standalone verification passed for all831 members/current origins, both source maps and exact source/log/receipt/compiler-proof bindings. Seven synthetic archive controls passed. The parent independently verified all 831 regular members and their then-current origins, both input maps and all 749 objects. The parent reran all seven archive controls and the standalone packet checks successfully. Parent-reported source-format checking and 30 successor instrument controls are separate checks, not new compilation by this packager.

Portable, standard-library Python verification:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 test_archive_controls.py
PYTHONDONTWRITEBYTECODE=1 python3 verify_archive.py
```

Optional `--check-origins` requires every recorded absolute origin to retain or restore exact bytes, including any later formatted test sources or cleaned compiler outputs. Default verification is portable and uses archive bytes. Saved execution adapters still contain absolute paths and require fresh reviewed relocation before reuse. The verifier checks raw named outcomes and exact bound compiler-proof bytes, but does not rerun native tests, establish installed-runtime identity or solve producer/source-AST coverage semantics.

Canonical Ledger remains `fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8`; experimental candidate remains `49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13`, unadopted. Full mutation, broad formal, named-size and other acceptance gates remain open. Paired saved-IR ordinary-field identity is complete in its separate packet, while the optimizer trigger/full+598-byte explanation remains unresolved. R45/R46 and parked owner choices are unchanged.
