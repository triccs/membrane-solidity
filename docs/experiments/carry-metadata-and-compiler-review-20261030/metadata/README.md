# Selected metadata source consistency — 2026-10-30

**TMP publication draft. Do not publish until the compiler experiment is terminal.** Source HEAD `15e9203459bbe7ffb89d8c591ca1821abebac49a` remains pinned. Parent metadata controls and actual source-entry review passed. No compiler experiment result is claimed here.

All 100 selected raw-metadata source entries match their variant's frozen source bytes, lengths, SHA-256 and Keccak values. The four selected artifacts contain 8, 42, 8 and 42 entries across 43 unique paths. Only Ledger differs between the two variants. This extends the earlier [paired review](../carry-paired-artifact-review-20261030/README.md) from two Ledger source-entry checks to all source entries of these four metadata objects.

```text
four selected artifact raw-metadata objects
    └── 100 source entries / 43 unique paths
         ├── exact frozen variant bytes + SHA-256
         └── metadata Keccak equality
              → source consistency PASS
              → compiler/bytecode/CID/runtime authentication OPEN
```

## Finish condition and provenance

Before implementation, the instrument required authenticated input manifest, preparation record, reused diagnostic helper and six selected input files. It required exact compilation targets and source counts, declared-closure membership for every source entry, and exactly 100 entry records across 43 paths. Original/candidate byte and SHA pins must differ only at Ledger. The retained [instrument preparation README](instrument/README.md) records these conditions and the explicit source root.

The physical source root is `/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation`. Source HEAD is contextual. Each relevant file is authenticated separately. The main checkout is unsuitable for the frozen source pins. Historical missing origin paths are not reopened or silently replaced. Original/candidate Ledger bytes come from the already authenticated paired packet blobs, and the remaining 42 paths come from the explicit root.

The manifest and helper remain unchanged. All source-entry reads are bounded, descendant symlinks and traversal are refused, and strict JSON rejects duplicate keys and nonfinite numbers. The declared root remains a trust boundary: hostile concurrent directory swaps after validation are outside this instrument's protection.

## Parent evidence

| Check | Observed result | Evidence |
| --- | --- | --- |
| Synthetic controls | 30 PASS, exit 0 | `instrument/PARENT_v2_CHECKS.json`, control logs |
| Actual source bindings | 100 entries, 43 paths, exit 0 | same receipt, `instrument/results-v2.json` |
| Per-artifact counts | 8 / 42 / 8 / 42 | same receipt |
| Corrected valid output | Byte-identical to original result | `instrument/CORRECTION_CHECKS.json` |
| Final checker and control pins | Parent-authenticated | `FROZEN_COMPONENT_PINS.json` |
| Relocated packet replay | PENDING | Parent must run after authorized publication preparation |

Parent receipt SHA-256: `d8d20d492ea08046b057c7fc2ac4bf771845cbcc4e462f4508c257c420556830`.
Result SHA-256: `d31bd942ad2673c01c68dd8e01b548d6dab9d5fc2cb6c32c7ba66deb12c67165`.
Checker SHA-256: `5035c348caff658b65e096e8febc87ef8f706ef588e362d608baa545490f2a86`.
Controls SHA-256: `957c5067ccf0c8388a83073614cda624bb042e6369de7051fa2a4ddba96ca401`.

Independent review cleared the core source-binding instrument. An additional numeric input exposed plain `ValueError` handling for a 5,000-digit integer. The narrow correction converts that parser failure to controlled INCONCLUSIVE and adds four controls. It does not change valid binding behavior. Historical v1, root original outputs, initial parent logs and correction records remain retained under `instrument/`.

## Replay

Use the existing Python environment with the pinned Crypto wrapper dependency. The parent receipt preserves the actual interpreter and command arguments. Run from the source repository root with fresh TMP output paths:

```sh
python3 -E -B docs/experiments/carry-metadata-source-review-20261030/instrument/test_metadata_source_binding.py \
  --source-root "$PWD" > /private/tmp/carry-metadata-relocated-controls-new.json
python3 -E -B docs/experiments/carry-metadata-source-review-20261030/instrument/metadata_source_binding.py \
  --source-root "$PWD" > /private/tmp/carry-metadata-relocated-results-new.json
```

Both expected exits are 0. Compare the result to the recorded `d31bd942…` SHA-256. This replay reads the sibling paired packet and the frozen preparation record at their canonical relative paths. It is not a compiler or EVM execution.

## What remains open

The 43 unique paths belong to the pinned declared 126-path closure. This instrument does not independently reconstruct imports or authenticate a full compiler-input inventory. It does not parse Solidity or establish AST/ABI/source semantic binding, metadata-CID binding, compiler identity, bytecode authenticity, installed runtime equality or deployed-state behavior. The Keccak wrapper check does not independently authenticate its native implementation or build.

Read-only compiler preflight separately matched all 126 frozen closure sources and three configs in the explicit worktree. Matching inputs does not establish a completed compiler experiment. Four prelaunch runner blockers were identified before any compiler launch: nonfinite JSON, late processing deadlines, quiet package growth and stale PASS after terminal invalidity. Fake-child group controls require parent-approved actual operating-system observation before execution. Compiler status is PENDING and source HEAD must remain unchanged until the experiment is terminal.

The 598-byte facet template delta remains unexplained. The parent checked these pinned primary sources:

- Solidity v0.8.28 [FullInliner](https://github.com/ethereum/solidity/blob/v0.8.28/libyul/optimiser/FullInliner.cpp#L80-L130) discusses IDs/names and inlining-order sensitivity, with stable call-depth sorting as mitigation.
- [IR generation](https://github.com/ethereum/solidity/blob/7893614a/libsolidity/codegen/ir/Common.cpp#L40-L100) uses IDs in generated names. [AST documentation](https://github.com/ethereum/solidity/blob/v0.8.28/libsolidity/ast/AST.h#L70-L90) scopes AST IDs to a compilation run.
- The official standard-JSON [input](https://docs.soliditylang.org/en/v0.8.28/using-the-compiler.html#input-description) and [output](https://docs.soliditylang.org/en/v0.8.28/using-the-compiler.html#output-description) descriptions define compiler diagnostic fields.

These sources make source-set-sensitive compiler naming a plausible diagnostic direction. That is an inference, not a concrete counterexample, demonstrated cause or explanation of this 598-byte delta. No new compiler observation is supplied by these references.

No production contract, canonical test, owner choice or policy is changed. Candidate **UNADOPTED**, six gas targets **RED**, Stage 6 inactive, full formal and production acceptance **OPEN**, and parked owner choices/R45/R46 remain unchanged.

## Handoff

This draft and all copied metadata evidence remain under TMP. No canonical source or Board files were edited. The parent owns final compiler-terminal reconciliation, publication authorization, relocated replay, staged-diff review and canonical Board/knowledge synchronization. Preserve the frozen source epoch while that work is pending.
