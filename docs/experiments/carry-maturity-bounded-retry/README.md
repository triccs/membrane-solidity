# Carry maturity bounded-model continuation

**Date:** 2026-10-16. **Scope:** indexed-fold compatibility controls and one
finite depth-three symbolic retry. The parent reviewed backend result is
**NoError / no violation found**, with underlying Node exit0. The supervising
wrapper still exited **86**, preserving its post-leader Java-residue error.
Neither status is rewritten to hide the other.

```text
original dynamic-range model → backend input error (historical)
       ↓ indexed-fold rewrite, unchanged domains/transitions
TS controls: 35 positive outcomes +10 expected QNT508 failures
       ↓
bounded retry: states 0–3, 63 split IDs/state, NoError; Node0
       ↓
owned Java residue → wrapper 86 → cleanup complete, terminal sealed
```

## Model and transformation scope

[Original](model/original.qnt) SHA-256 is
`df5390fc1138d1f21db7ead08f9403b1e15ba9ff1c9944730f1d101da295993b`;
[indexed-fold candidate](model/candidate.qnt) is
`aadd77b68c73a72fb9a11bafc8f513f6f2f1ef92107b3265a6c89982392f4ab8`.
[TRANSFORMATIONS.json](model/TRANSFORMATIONS.json) records nine grouped
transformations covering ten generated-range folds. Binary searches retain
physical length+1 iterations. Prefix checks retain expired elements before head.
Domains, state, transitions, safety conjunction and existing scenarios are unchanged.
The separate [helper import copy](model/candidate_control_import.qnt) differs
from the candidate only in its module declaration, as pinned in the
[control manifest](controls/CONTROL_COMMANDS.json).

The original domains remain duration 4, clock 0..12, exposure 0..6 and physical
capacity 5. Accepted transitions still filter shared coordinate/history uint
bounds through `uints(candidate)`. Thus this result does not independently
establish shared arithmetic overflow freedom. The fold-equivalence argument is
for represented reachable records; some filtered helpers can be defined for
malformed bounds where original indexed access was undefined. The unchanged
representation guard continues rejecting invalid bounds. Source-linked induction
is separate evidence in the [proof memo](../../CS3-CARRY-FULL-CLOSE-MATURITY-PROOF.md).

## TS controls and preserved preparation failures

The [parent control review](controls/PARENT_CONTROL_REVIEW.json), SHA-256
`d964701d75d3cb4a461b37fb6ac40532377c9a7989bc70872161bdb8aa3e8682`,
checks all 13 phase logs in the
[completed attempt](controls/runs/controls-664021e2bdb44845b30484a46c6869c4/result.json).
The helper phase actually selected **21**, not its planned 7: seven local pure
comparisons/rejection controls plus 14 imported positive scenarios. The two
standalone model phases repeat those 14 scenarios, giving **35 passing outcomes**
in total, not 35 distinct properties. Each of ten negative runs selected one
named control and failed with QNT508 at its expectation. These are model faults,
not Solidity mutants or an empirical mutation kill-rate denominator.

Two failed attempts remain byte-exact:
[module collision](controls/runs/controls-7dac49512d8b48d192b787f40e511045/result.json)
and [simultaneous-initializer effect conflict](controls/runs/controls-8c091111f44c4b67a139bac51d9f2e89/result.json).
Neither reached a semantic comparison. Driver, manifest and runner before-images
are under [controls/history](controls/history/). Repairs changed the derived
module name/import and initialized only the original mutable state; comparisons
use pure functions and explicit records. Frozen models were not changed.
Historical manifests retain their original planned selection counts.

The successful control receipt records all 11 selected input/tool identities and
four staged model/negative files unchanged, no timeout/resource abort/cancellation,
and owned groups absent with the terminal cutoff sealed.

## Bounded backend result and lifecycle boundary

The [parent bounded review](symbolic/PARENT_BOUNDED_REVIEW.json), SHA-256
`1b16306f5f7a063dd31417ea298e8ef23bb1b64de5090e389ce7a3d18747c893`,
records states **0,1,2,3**, with split invariant IDs 0..62 at each state. Those are
**63 backend split IDs**, not 63 independently authored protocol invariants.
[Raw stdout](symbolic/runs/run-2d7d01e4b6524ba099e640a90b1fc7ed/quint-verify.stdout),
[stderr](symbolic/runs/run-2d7d01e4b6524ba099e640a90b1fc7ed/quint-verify.stderr),
backend logs and the [terminal receipt](symbolic/runs/run-2d7d01e4b6524ba099e640a90b1fc7ed/result.json)
preserve the exact observations. Receipt SHA-256 is
`47dfad5598f69042783b2557dfdf40134e35197220706ece61c9fafcd0924c2e`.

The command uses explicit `--main=carry_full_close_maturity`, Apalache 0.56.1,
`--max-steps=3` and `--invariant=safety`; installed CLI maps max-steps to backend
length. It uses Node 128 MiB/Java 1 GiB heaps, a 600 s sampled deadline and the frozen
resource guard. Exact argv/environment/tool/input pins are in the copied launch,
runner and input records; no toolchain was executed while assembling this bundle.

Node exited 0, then the guard raised exactly `ResourceAbort: child group remains
after leader exit`. Its last successful resource snapshot showed only owned
Java PID 915 in PGID 895, RSS 591,757,312 bytes. Minimum Data free was 3,212,238,848 bytes,
minimum memory 39%, peak owned-group RSS 625,328,128 bytes. Across 598 samples the
maximum sample gap was 0.400 s. These stayed within the 1.5 GiB Data floor,
25% prelaunch/15% live memory floors and 2 GiB RSS ceiling. No timeout/cancellation
was recorded. Final group absence and sealed cancellation status are explicit.
All 11 selected input/tool pins matched before/after. The raw resource-abort flag,
execution-error classification and wrapper 86 remain preserved; parent backend
review is a separate classification, not a suppressed supervisor failure.

## Provenance and limits

[MANIFEST.json](MANIFEST.json) maps each copied payload to its exact absolute
origin, byte count, SHA-256 and evidence purpose. It excludes itself. Raw copied
records, including historical absolute paths and output padding, are unchanged.
[tools](tools/) contains selected guard/helper Python source, not tool binaries.
No JAR, Node/JDK executable, full Node dependencies, Solidity compiler outputs or caches
are bundled. Scripts are the exact local adapters as run, with machine-specific
paths; this is an auditable evidence bundle, not a standalone portable toolchain.

This finite check is **not induction, full-domain arithmetic verification,
Solidity execution, model-to-EVM L6 replay, whole-gate completion or candidate
adoption**. It does not close mutation/coverage, manual/CI, gas architecture,
owner-policy or R45/R46 physical implementation gates. Existing published evidence
is unchanged. The historical original-model backend input error is preserved
under [history/original-symbolic](history/original-symbolic/).

Before archive repackaging, the parent verified all 83 payload files against the then-current manifest and all 82 copied payloads against their exact origins. That historical verification is packaging evidence, not an additional model/toolchain execution. The later archive/member layout requires the parent recheck described below.

## Byte-preserving whitespace packaging repair

The existing whitespace gate rejected trailing diagnostic padding in the historical module-collision attempt's `helper-controls.stderr`. Only that offending raw log is now stored at its original relative member path inside [raw-whitespace-logs.tar.gz](raw-whitespace-logs.tar.gz); no log bytes were stripped and no whitespace policy waiver was added. [RAW_LOG_ARCHIVE_MANIFEST.json](RAW_LOG_ARCHIVE_MANIFEST.json) records the exact original source, preserved scratch copy, member byte count/SHA256 and deterministic PAX/gzip parameters. The archive has one regular0444 member,103,011 uncompressed bytes. Existing attempt receipts and stdout remain unmodified. The parent verified the archive’s one member metadata/mode/path/hash against the exact original and preserved scratch bytes, all 84 payload hashes, all 81 copied origins and the exact inventory. The prior 83/82 verification counts describe the earlier unpackaged layout; the final index/hash/whitespace gate remains a separate parent check.
