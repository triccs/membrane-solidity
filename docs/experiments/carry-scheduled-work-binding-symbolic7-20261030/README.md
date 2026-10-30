# KSWB: seven bounded symbolic checks (2026-10-30)

All seven existing Halmos checks actually passed at source
`9cd7adbcd054ea3b9fb04d2b2c346005a36c7e5c`. The parent accepted the focused
results after controls and fresh independent receipt/code/log/compiler/tool
reviews delivered in the coordinating chat; no separate physical reviewer
reports are asserted. The root review record is retained as
`batch/preparation/PARENT_REVIEWED_RESULTS.json` through the case map, SHA256
`4fdfc85d40b2f8bea422ec6d6203b480c73d01b9c35e2c86eddb32d33175f21e`. The source property bodies and owner decisions are unchanged. Raw
receipts retain their original parent-review-required classifications and
preparation manifests retain their original pre-run statuses; `results.json`
records the later acceptance without rewriting those raw records.

| Check | Total/success/blocked paths | Emitted assertion-query files | Unique query payloads | Wrapper seconds |
| --- | --- | --- | --- | --- |
| check_UnknownCalls | 1/1/0 | 0 | 0 | 30.886 |
| check_AdmissionReplay | 4/1/0 | 0 | 0 | 28.043 |
| check_ChangedCommitment | 9/1/0 | 2 | 1 | 28.234 |
| check_CommittedCalls | 4/1/0 | 0 | 0 | 33.710 |
| check_StartedCalls | 9/1/0 | 0 | 0 | 32.273 |
| check_ExecutedHistory | 23/4/0 | 2 | 2 | 40.840 |
| check_ObservedHistory | 34/8/0 | 4 | 4 | 48.149 |

Every wrapper and all five phases exited0; every result has zero models and
zero bounded loops. Eight emitted assertion-query files have seven unique
payloads. Each emitted query has actual UNSAT output with only the expected
get-model-unavailable diagnostic. The two ChangedCommitment query files have
the same SHA256 (`03bafeabb8a4b73267dfb7acf839579a2538f940310426caa5f71930078c06ce`).
These are not eight independent theorems. Zero-file cases are compatible with
concrete simplification; they are actual Halmos call/assertion checks, not
external Z3 proofs. Review found no ignored unsupported code in these paths.
`test/KeeperScheduledWorkBindingProperties.t.sol:143` explicitly assumes digest
separation for ChangedCommitment. This is not a Keccak injectivity proof.

## Retained identity and trust boundary

Each run has1248 matching current/copy before/after input hashes, exact52
compiler input/output sources with matching ASTs, and all66 out/cache files
unchanged before/after Halmos. All seven selected symbolic artifacts have SHA256
`9982d4ca3f146507ab90a75878eaaf1a50de658941a7ba2d4747b77ab2137e31`.
The copied pre-status memo remains authenticated in the per-case input maps;
this later status publication does not replace that input.

Frozen plans preserve raw-file and canonical plan hashes, adapter code, full
source/package/tool pins, settings and command arguments. Tool/package records
cover1281 distinct physical files (1283 records including duplicate guard/helper)
and1263 package files. Installed package and tool payloads remain external
pinned requirements and are not copied into this packet. The installed base
Python framework/libpython/stdlib and OS libraries remain explicitly UNPINNED
platform trust. This is not complete runtime/import-closure authentication.

All runs retain raw phase/config/Forge/Halmos stdout/stderr, JSON results, launch
records, SMT query/response files, full build-info, all source inputs and all
out/cache payloads. Raw stderr contains331 lines per run and37 Forge lint blocks
with the same precompile multiset. ScheduledOneShot4626.sol:114 unsafe-cast lint,
OpenZeppelin5740 stdout and test-contract size warnings in build-info remain
retained and are not waived. Adapter controls, function proofs, root preflight
and parent result metadata remain raw. The batch result summary's pending
review field is historical; the accepted table here records the later review.

`results.json` records actual resource metrics per run: all peak sampled RSS
values are below605MB, minimum free memory36%, minimum disk headroom2209415168
bytes, and maximum sample gap4.427431s. These are sampled observations, not
continuous bounds. Receipts report owned groups gone/sealed and zero signals.
The root review record confirms a fresh check found all30 owned process groups
from the six-check batch absent, with source/output/raw-phase hashes, selected
artifact and canonical plans passing. Its preparatory schema assumption failed
before writing a record and is transparently retained in that review record.

## Content-addressed packet and admission

`archive-plan.json` supplies complete per-case maps of physical origin, relative
path, bytes and SHA256 to `objects/<sha256>`, plus exact object origins and
existing dependency archive references. Objects are streamed from existing
physical regular files; no payload tree is materialized. The native13 and older
content/dependency archives are hash-pinned external references and not duplicated.
The original native13 current-Git-source epoch versus legacy missing-diff refusal
remains unchanged.

The first single-archive plan had957 whole-file objects,9382 mapped records
and213068904 unique payload bytes. Its actual check-plan correctly REFUSED
the unchanged128MiB cap; no archive was created. Seven distinct full build-info
files alone total158263045 bytes. `refusal_history` retains that plan's hash,
counts, refusal and resolution. Raw payloads were not normalized.

The accepted representation partitions the same957 whole-file objects plus the root review record into
TWO disjoint archives with unchanged128MiB raw-payload cap PER ARCHIVE:

| Archive | Whole-file objects | Raw payload bytes |
| --- | --- | --- |
| `evidence-part1.tar.gz` |475 |106536137 |
| `evidence-part2.tar.gz` |483 |106536145 |
| Total |958 |213072282 |

All9382 original mappings plus the root review record mapping are preserved.
Every per-case mapping explicitly names its archive and `objects/<sha256>`
member. The two parts cover every object exactly once, with no duplicated object
payload, segmentation, nested compression or compressed-size cap substitution.
Compression-to-counter estimated22984791 total bytes before partition and the
small final root review record; the parent's sequential builds produced the actual sizes below. A conservative combined compressed upper bound is214142334 bytes.
The parent builds each part directly in the final owned evidence directory, then
verifies it, avoiding duplicate archive disk use. The preparation built no archive; the parent subsequently built and verified both.

The archives now exist. For replay, choose an empty owned output directory because
creation refuses existing outputs. Portable verification of the published files
requires only the `verify` commands. The original parent commands were:

```sh
EVIDENCE="$PWD/docs/experiments/carry-scheduled-work-binding-symbolic7-20261030"
for PART in part1 part2; do
  python3 "$EVIDENCE/package_evidence.py" create --part "$PART" --plan "$EVIDENCE/archive-plan.json" --archive "$EVIDENCE/evidence-$PART.tar.gz"
  python3 "$EVIDENCE/package_evidence.py" verify --part "$PART" --plan "$EVIDENCE/archive-plan.json" --archive "$EVIDENCE/evidence-$PART.tar.gz"
  python3 "$EVIDENCE/package_evidence.py" verify --part "$PART" --check-origins --plan "$EVIDENCE/archive-plan.json" --archive "$EVIDENCE/evidence-$PART.tar.gz"
done
```

Each archive creation and verification has its own60-second deadline. Default verification is portable
and checks object names, regular headers, sizes, SHA256 and gzip CRC/trailer
without requiring original temporary paths. `--check-origins` additionally checks
all per-case mapped physical origins before/after verification. `create` checks all mapped origins for its part before/after writing;
`check-plan` checks all mapped origins (or one part with `--part`). Every compressed write is at most1MiB and
requires1.5GiB floor plus512MiB reserve to remain afterward. No guard is lowered;
existing outputs are never overwritten and no cleanup is performed.

## Remaining gates

These seven bounded checks close only their named shared-property scope. Full
formal completion, Lean, Apalache, coverage/mutation and production acceptance
remain OPEN. R45/R46, the six gas failures, canonical Ledger `fec1` and the
unadopted composite-commitments candidate remain unchanged. No owner economic
choice or settled fourteen-day notice/two-day window is changed.

## Parent publication checks

Both parts were created sequentially in the final directory. Each create,
portable verify and verify-with-origins exited 0. No payload was extracted.

| Archive | Compressed bytes | SHA256 |
| --- | --- | --- |
| `evidence-part1.tar.gz` | 11371987 | `e988a54ac799ee1ebb7d7a8643ec61667ac8a46b7015d563bb1b340840b723fa` |
| `evidence-part2.tar.gz` | 11533913 | `13ddecd45fb158db34c65ab52f01d1862f3d41ff3bf4cd69aa76dc78f0762a3e` |

`PARENT_PART1.json`, `PARENT_PART2.json` and the raw parent logs retain the actual
commands, timings and disk observations. `PARENT_PREFLIGHT.json` records the
parent's six synthetic controls and whole-plan validation. The independent
review found that the earlier verifier could discard prefetched trailing bytes.
The fixed verifier drains the open tar stream before closing it. Parent controls
reproduce the old rejection gap and pass all six checks after the fix; see
`PARENT_PREFETCH_CONTROL.json`. Separate nonauthor in-memory checks also rejected
a hidden member after the first tar end marker. These checks concern evidence
preservation and do not change the seven contract check results.

`MANIFEST.json` pins this packet, excluding itself. Independent review statements
are preserved as attributed coordinating-chat conclusions, rather than invented
raw reviewer files. The six-check batch's archived `PARENT_REVIEWED_RESULTS.json`
records the parent's actual receipt/hash/group recheck, including a preparatory
schema-assumption refusal before any record write. That refusal was not a
symbolic test failure.
