Parent completion — 2026-10-30

The parent verified the evidence archives and retained the checks in `PARENT_ARCHIVE_REVIEW.json`. This directory publishes review records only. No production or test implementation is adopted.

The tested source remains `f20dcaabeac2291bd98378c9a30a8ba859dd2221`. The current commit changes documentation and retained evidence only. Full formal acceptance, owner decisions, six RED gas targets and inactive Stage 6 remain unchanged.

The original preparation README is retained as `PRE_PUBLICATION_README.md` with SHA-256 `55d0b310cef5318a8c8016136bf7935a6aa093697690c29493e516faf01161cd`. Frozen proposal manifests and handoff files preserve their earlier names, hashes and preparation status. The final `MANIFEST.json` authenticates current filenames. Historical absolute command paths are not the portable entry point.

For portable verification, run `python3 -I -S -B package_evidence.py verify --part part1 --plan archive-plan.json --archive binding-review-part1.tar.gz` from this directory, then repeat for part2. Default verification needs no original temporary outputs. Optional `--check-origins` requires retained original paths and can refuse removed outputs by design.

Historical preparation notes follow. Their statements describe the earlier preparation stage.

---

# Scheduled-binding review evidence — 2026-10-30

Review and independent challenge only. Proposed destination:
`docs/experiments/carry-binding-review-20261030/`.
The packet is PREPARED, not built by this preparer. No compiler, solver, native
rerun, archive build, extraction or archive verification ran during preparation.
`REVIEW.md` is the verbatim parent review note; raw evidence remains unchanged.
The cited `PREDICATE_MATRIX.md` is retained verbatim both beside this README
and as a source-review archive object.

| Completed evidence | Observed result | Scope |
| --- | --- | --- |
| Recorded minimum-IR coverage |38 PASS,0 FAIL,0 SKIP;186/192 lines,15/26 branches | Diagnostic counts, actual same-invocation compiler I/O; source-map warnings retained |
| M02 caller-attribution variation |23 PASS,15 predicted FAIL | One manual detector |
| M03 active-demand variation |14 PASS,24 predicted FAIL | One manual detector |
| M04 supply-transition variation |8 PASS,30 predicted FAIL | One manual detector |
| Earlier M01, external prior packet |22 PASS,16 predicted FAIL | One manual detector; archived separately |

All four deliberately incorrect variants are manual probes, NOT a full L7
inventory or kill-rate denominator. Native exit1 is expected for the variants;
wrapper0 means successful evidence collection. The parent and separate model
reviews accepted the bounded results; this is not an external audit.

Coverage uses Forge's fixed STATIC_FUZZ_SEED, distinct from ordinary native
seed0x5c3. Minimum-IR warns that source mappings may be inaccurate: the apparent
line220/branch251 gaps conflict with exercised paths. Counts do not prove semantic
reachability, universal unreachability or full library coverage. The captured
compiler input/output, source ASTs, selected ABI/layout/metadata/bytecodes and
parent proof are retained; the derived envelope is NOT Forge build-info or a
later recompilation. The earlier wrapper2/export failure remains historical.

The concrete precision gap is the unqualified `expectRevert()` at canonical
`test/KeeperScheduledWorkBinding.t.sol:320-327`: M03's wrong InvalidPhase can pass
that partial-claim test, while24 other suite failures detect M03. This is a
supported test-quality limitation, not a confirmed production defect. Three
source-reviewed Solidity test additions remain temporary, unrun and unapplied;
no41-test pass is claimed. The draft and patch are retained only as review
artifacts. The locally modified Python13 prototype test remains uncommitted and
unadopted; its snapshot is outside these Solidity compiler inputs.

Tested source remains `f20dcaabeac2291bd98378c9a30a8ba859dd2221`.
Canonical KSWB SHA256 remains
`a09089f57eb734f11249a61d3166d3c58ce0ace01076e0a539f0c48f1b362cb3`;
canonical Ledger remains fec1. No production/test implementation or owner policy
was changed by this packet. R45/R46 remain open, six gas targets RED, the
optimization candidate unadopted and Stage6 inactive. Full formal/production
acceptance remains open.

## Retention and portability

The plan preserves every regular file in the completed coverage and three new
variant run trees: copied inputs, raw phases/configurations/logs/receipts, native
compiler content/outputs/cache, actual recorder I/O and derived views. It also
preserves frozen plans, recorder/source/tool-pin manifests, controls, parent
proofs and the parent reproof script. Rejected preparation versions remain raw.
The parent M02–M04 review record is pinned as91de5243…; no review rerun occurred.

Whole-file objects are hash-deduplicated and streamed directly from existing
physical origins; no raw payload tree was materialized. The two parts contain
1090 unique objects,236646975 raw bytes and5383 file mappings. Part1 has
118323535 raw bytes and part2 has118323440, each below the unchanged128MiB cap. Object payloads are disjoint.
`archive-plan.json` binds every case/path to its archive/member/hash/size.

The existing Native38/M01 packet is an external hash-pinned dependency, not
rebuilt or duplicated. Its two actual archives are37eab1e0… and fdea0003…;
its updated outer status records parent create/portable/origins checks and later
M01 cleanup. Removed M01 outputs are not needed or reconstructed. Historical
`results.json` remains unmodified; current status is `PUBLICATION_STATUS.json`.

The helper is reused from that proven packet with ONLY packet format and archive
basenames changed; `HELPER.diff` shows the exact constants. No new helper logic
or tests were introduced. Default verification is portable and needs no live
origins; `--check-origins` is optional and may later fail after authorized cleanup.
Each part has a60-second deadline; compressed writes are at most1MiB and preserve
1.5GiB floor plus512MiB reserve (2GiB aggregate). No guard is raised or bypassed.
Installed runtime binaries/packages and base Python/OS libraries remain external
requirements; source/tool pins do not establish a portable runtime closure.

Parent must run source `check-plan`, then create and verify sequentially, directly
in the final owned packet directory to avoid duplicate archive disk use. Exact
commands and hashes are in `HANDOFF.json`; proposed source destination is above.
