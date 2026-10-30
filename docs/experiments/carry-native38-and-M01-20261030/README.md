Parent completion — 2026-10-30

The parent verified the evidence archives and retained the checks in `PARENT_FINAL_PORTABLE_REVIEW.json`. This directory publishes review records only. No production or test implementation is adopted.

The tested source remains `f20dcaabeac2291bd98378c9a30a8ba859dd2221`. The current commit changes documentation and retained evidence only. Full formal acceptance, owner decisions, six RED gas targets and inactive Stage 6 remain unchanged.

The original preparation README is retained as `PRE_PUBLICATION_README.md` with SHA-256 `92aeecd2b50f7a100e0bbde34c822fd9f49934b3aa5494c9685b6587bcb83ab7`. Frozen proposal manifests and handoff files preserve their earlier names, hashes and preparation status. The final `MANIFEST.json` authenticates current filenames. Historical absolute command paths are not the portable entry point.

For portable verification, run `python3 -I -S -B package_evidence.py verify --part part1 --plan archive-plan.json --archive native38-M01-part1.tar.gz` from this directory, then repeat for part2. Default verification needs no original temporary outputs. Optional `--check-origins` requires retained original paths and can refuse removed outputs by design.

Historical preparation notes follow. Their statements describe the earlier preparation stage.

---

# Native38 baseline and M01 retained evidence

Dated outer-metadata supersession, 2026-10-30. Proposed publication destination:
`docs/experiments/carry-native38-and-M01-20261030/`.

Both private archives were actually created and parent-verified in portable and
origins modes, with exit0 for every recorded check. `PUBLICATION_STATUS.json`
binds their exact bytes/hashes and parent check receipts. This refresh did not
build, extract or verify an archive. The archive payloads, frozen archive plan
and raw receipts are unchanged.

`results.json` and `MEASUREMENT.json` retain their historical proposal states;
they do not describe current archive-creation status. The prior README and
manifest are retained verbatim under `outer-metadata-before-refresh-20261030/`.
Current outer hashes are in `PROPOSAL_SHA256.json`.

## Accepted retained scope

The ordinary native baseline has38 PASS,0 FAIL,0 SKIP. Its original wrapper2 and
first coverage export failure remain unchanged; parent phase-only acceptance
does not promote that failed wrapper. M01 has22 PASS and16 predicted FAIL, native
exit1/wrapper0. It is one bounded manual detector, not a full L7 denominator.

A separate later coverage-recording epoch completed38 PASS and retained actual
compiler I/O; accepted diagnostic coverage and M02/M03/M04 belong to
`docs/experiments/carry-binding-review-20261030/`. Neither packet claims full
formal completion or semantic reachability from coverage percentages.

All73 M01 output/cache payloads were retained in these verified archives before
parent removed their regenerable live origins. The cleanup receipt and exact
counts are pinned by `PUBLICATION_STATUS.json`. Portable validity does not need
those origins; optional M01 origins checks now refuse missing files by design.
Do not restore or rebuild removed M01 outputs for publication. Original Native38
baseline outputs remain a separate live dependency of the accepted recorder
proof, not a dependency of portable archive verification.

The source epoch is `f20dcaabeac2291bd98378c9a30a8ba859dd2221`; KSWB production
source and canonical Ledger fec1 remain unchanged. Python13 prototype test edits
remain uncommitted and unadopted. Three Solidity test additions remain temporary,
unrun and unapplied; no41-test pass is claimed. R45/R46 remain open, six gas
targets RED, the candidate unadopted and Stage6 inactive. This is evidence
publication and review only; no owner or economic decision changed.

The original bounded helper preserves128MiB raw per part,60s per operation,
portable default verification, optional origins checks,1MiB maximum compressed
writes and2GiB aggregate disk floor/reserve. Runtime toolchain bytes are not made
portable by this packet; original source/tool pins and trust qualifications remain.
