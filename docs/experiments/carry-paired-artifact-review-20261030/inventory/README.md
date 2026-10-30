# Frozen source declaration inventory — review proposal, 2026-10-30

This TMP-only instrument independently enumerates top-level Solidity declarations
from authenticated source bytes. It leaves the original artifact comparator
unchanged. No production contract, canonical test, or owner choice is changed.

The pre-stated acceptance condition is exact equality between source-qualified
declaration identities and the frozen observed original artifact target set.
Scope is the 126-file compiled import closure recorded by `PREPARATION.json`:
45 `contracts/`, 73 `lib/`, and eight `test/` entries. Only the 45 production
source files are authenticated and enumerated. This is not a whole-repository
inventory or independent reconstruction of the import closure.

## Inputs and relocation

Repository source root:
`/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation`.
Observed HEAD: `98ac9b77cbe5046d7ce6a2fbe5c557b43a843d39`.
This HEAD is contextual. Every selected source is separately authenticated
against its `original_files` byte count and SHA-256 before enumeration.
Unrelated dirty output/cache deletions and a Python13 proposal modification
already existed in this checkout. They are outside this instrument's read set.

Historical manifest `origin` paths are absent. The explicit source root is an
authorized physical relocation, not a fallback to unpinned bytes. All 45 current
physical source files match frozen original bytes exactly. No historical file
or manifest is restored or rewritten. Each file's observed bytes, SHA-256 and
declarations are retained in `source-inventory-results.json:sources`.

Both input files are under
`docs/experiments/carry-maturity-acceptance-checks/extra-regressions/`.

| Input | SHA-256 |
| --- | --- |
| `PREPARATION.json` | `38d846129540c5cfe5cd2c36dfb1b3e0f861b3c2694818f5fa02ad120f7a6953` |
| `ORIGINAL_ARTIFACT_INVENTORY.json` | `b609140f244ce7307e6f055f96706809f4956a055f003af8b274b6312155d30f` |

## Reproduce

Run from the source root. Commands below write only the explicitly redirected
TMP result. The checker itself only reads files and prints JSON.

```sh
python3 -B /private/tmp/carry-paired-inventory-review-proposal-20261030/test_source_inventory.py
python3 -B /private/tmp/carry-paired-inventory-review-proposal-20261030/source_inventory.py \
  --preparation docs/experiments/carry-maturity-acceptance-checks/extra-regressions/PREPARATION.json \
  --inventory docs/experiments/carry-maturity-acceptance-checks/extra-regressions/ORIGINAL_ARTIFACT_INVENTORY.json \
  --source-root /Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation \
  > /private/tmp/carry-paired-inventory-review-proposal-20261030/source-inventory-results.json
```

Both commands exited 0. Eleven stdlib-only controls passed. The frozen source run
authenticated 45 files and found 142 declaration identities: 110 interfaces,
21 concrete contracts, eight libraries, and three abstract contracts.
The exact identity set equals the frozen observed inventory. Expected identities
come from source enumeration, without artifact filenames, ABI shape, deployed
bytecode, or an assumption that the declaration matches its source basename.

`contracts/CuratorVaultFactory.sol:CuratorVaultInitCodeStore` is included as a
concrete declaration at line 36. Constructor-only bodies and empty interfaces
need no ABI entries to be counted. The frozen production set has no duplicate
simple-name groups. A control independently requires identical names in different
source files to retain distinct qualified identities.

```text
frozen closure (126 paths)
├── contracts/ (45) → original byte pins → lexical declarations (142)
│                                        └── exact qualified-set equality
├── lib/ (73)                            ↑ frozen observed artifact identities
└── test/ (8)
```

## Failure behavior and limits

The instrument refuses manifest/source pin mismatches, duplicate identities,
missing or extra targets, malformed/unclosed comments or strings, mismatched
delimiters, missing declaration names/bodies, malformed inheritance-list shapes,
and unsupported source-unit constructs.
Comments and quoted text cannot create declarations. Delimiter scanning prevents
nested bodies from creating false top-level targets. Supported source-unit
constructs are known pragma modes, documented import forms, and
`contract`/`abstract contract`/`interface`/`library` declarations.
Free functions, source-level structs/enums/constants/types/errors/events and
`using` directives are explicitly refused rather than skipped.

Bodies and inheritance arguments are opaque except for lexical/delimiter checks.
Pragma checks recognize lexical shapes rather than complete version-range grammar.
This source-unit recognizer is not a complete Solidity grammar or semantic
validator. It accepts balanced but invalid examples such as
`contract C is B(;) {}` and `pragma solidity 0.8.24||; contract C {}`.
A control preserves this explicit limitation. Other balanced but invalid member,
inheritance-expression, and pragma syntax can remain undiagnosed. The matched set does
not establish compiler/AST/ABI/source binding, compilation, storage equivalence,
runtime behavior, or completeness beyond these 45 authenticated production paths.
The remaining 81 closure paths are counted, not authenticated or enumerated.
No compiler, native, solver, archive, install or child-agent job ran here.

Input reads are bounded before allocation. JSON files have a 16 MiB cap. Each
production source is capped by its frozen byte count, itself limited to 16 MiB.
The instrument checks file size before opening and reads at most `limit + 1`
bytes, refusing growth beyond the cap. The frozen hashes and exact byte-count
requirements remain unchanged. A control proves oversized files are refused
without opening and simulated post-stat growth uses a bounded read before refusal.

The original comparator's source-level coverage check remains unchanged at
`compare_paired_artifacts.py:96` and its frozen observed inventory check at
`compare_paired_artifacts.py:113`. This proposal is a separate review instrument,
not an adopted replacement or additional canonical gate.

## Handoff

Intended review-only destination:
`docs/experiments/carry-paired-artifact-review-20261030/`.
Files: `source_inventory.py`, `test_source_inventory.py`,
`source-inventory-results.json`, and this README.
The parent must review the actual files and rerun both commands before accepting
these delegated results. Shared Board publication is left to the parent because
this task authorizes writes only under the TMP proposal directory.
