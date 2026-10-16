# CS-3 Carry: exposure checkpoint write attribution

Evidence recorded 2026-10-15; integration base `9f81de8b`, production input source `9c5fa0c3`.
This is diagnostic test coverage and compiler layout evidence. No production optimization is accepted.

## Observed frame and assertions

Corrected parent run 1370 compiled successfully and **passed 1/1** (`/private/tmp/carry-exposure-write-attribution-corrected-parent.log:3,269-270,1888-1890`).
The unchanged healthy one-child fixture uses real Registry, RateIndex, CuratorVault, factory-bound
Carry clone and ownerless child vault. Retirement is invoked through test `CarryGasDrawSeam`,
not the real Transmuter (`test/CarryRedemptionGasHarness.t.sol:99,188`). This is one fixture observation.
The earlier uninstrumented ceiling failure remains recorded in [gas attribution](CS3-CARRY-REDEMPTION-GAS-ATTRIBUTION.md).
Recorder-instrumented test gas is not a benchmark or evidence of savings.

The test asserts physical lender payout, full service, no unused CDT, no healthy-child retry,
zero retired Registry/Carry exposure and zero post-close maturity state
(`test/CarryExposureWriteAttribution.t.sol:33-65`). It requires exactly one successful full-close
checkpoint, plus nonempty checkpoint/write observations; it does not pin the observed write count (`:68-106`).

The parent inspected successful clone CALL **access 214, depth 6**, with exposure `1000e18 -> 0`.
All selected writes are in implementation DELEGATECALL **215, depth 7**, using the clone's storage;
sibling **216 is excluded**. Selection rejects reverted accesses/writes and other storage accounts
(`test/CarryExposureWriteAttribution.t.sol:74-78,109-142`; diagnostic log `:272-285`).
The same-clone root-depth `Resume` branch exists in the collector but was **not runtime exercised**.

```text
Registry -> Carry clone CALL [214, depth 6]
             -> implementation DELEGATECALL [215, depth 7]: 13 selected writes
           sibling [216]: outside selected frame
```

## Compiler-mapped slots and ordered writes

The successful frame contains **13 writes to 9 slots: 12 value changes and 1 no-op**.
These are runtime observations (`diagnostic log:273-294`), mapped using the pinned compiler's
[raw storage layout](experiments/carry-exposure-write-attribution/storage-layout.json), not field-order inference.
The layout has 27 storage entries. Four scalar slots were written twice, from zero to nonzero to zero:

| Decimal (hex) slot | Compiler label | Observed transitions | Writes |
|---|---|---|---:|
| 17 (`0x11`) | `_maturityHead` | `0 -> 1 -> 0` | 2 |
| 19 (`0x13`) | `_maturityBaseAmount` | `0 -> 1000e18 -> 0` | 2 |
| 20 (`0x14`) | `_maturityBaseTimestampAmount` | `0 -> nonzero -> 0` | 2 |
| 21 (`0x15`) | `_matureExposure` | `0 -> 1000e18 -> 0` | 2 |
| 18 (`0x12`) | `_maturityTail` | `1 -> 0` | 1 |
| 14 (`0x0e`) | `_exposureCheckpoints` length | `1 -> 2` | 1 |

The remaining three writes are history element 1. Compiler types specify a 96-byte struct,
with `timestamp` at member slot 0, `liveExposure` at 1, and `cumulativeExposureSeconds` at 2.
Solidity dynamic-array addressing gives `keccak256(abi.encode(uint256(14))) + 3 * 1` =
`0xbb7b4a454dc3493923482f07822329ed19e8244eff582cc204f8554c3620c400`.
The `...c400` timestamp and `...c402` cumulative fields each change once;
`...c401` live exposure records the sole `0 -> 0` no-op (`diagnostic log:283-285`).
Thus this close appends history; the observation does not justify removing or coalescing writes.

## Reproduction, compile repair and source linkage

The parent serialized the corrected run through its compiler/disk guard, with this exact command:

```bash
python3 /private/tmp/run-carry-forge-guarded.py /private/tmp/carry-exposure-write-attribution-corrected-parent.log forge test --root /private/tmp/carry-exposure-write-attribution --offline -j 1 --match-path test/CarryExposureWriteAttribution.t.sol -vvvv
```

The earlier run 91305 failed compilation with Solidity error 9582. Its command differed only in
log path (`/private/tmp/carry-exposure-write-attribution-parent.log`) and the old test input below.
The repair imports `VmSafe` and qualifies `AccountAccessKind` through its declaring interface;
assertions/filter logic are unchanged, with formatter wrapping only. See scratch
`TEST_HELPER_COMPILE_REPAIR.json`; the failed compile is not counted as a passing runtime run.

The 1,426-entry scratch `PROOF_INPUT_HASHES.json` binds 190 production files, 4 test inputs
(original three-file fixture plus this diagnostic), 1,231 library files and `foundry.toml`.
Production and original fixture bytes are unchanged. Config retains optimizer 200 runs, viaIR,
Prague and closure-limited `src="src-empty"`. Library provenance is the same pinned primary runtime
recorded in the preceding gas-attribution report; scratch manifests retain absolute path references.

After the test, the parent ran `python3 /private/tmp/carry-exposure-write-attribution/layout-evidence/run-layout.py`.
It used solc `0.8.28+commit.7893614a.Darwin.appleclang`, selected **only** CarryLedger `storageLayout`,
and verified all eight inline import-closure inputs against metadata keccaks and frozen SHA256s.
The query retains optimizer/viaIR/Prague/remappings; it requests no bytecode or test compilation.
The raw compiler layout is copied byte-for-byte into this report's portable artifact directory.

| SHA256 evidence/input | Digest |
|---|---|
| Passing diagnostic test | `15e34e9d3627ff1936b07c1fd38a094fef79d0d945b6a380fb277b0f101dee3c` |
| Earlier failed-compile test | `acbc9f0dbaaafb7bed43843a3637d6ac68476c9d5128b80023766fcce238e5cc` |
| `contracts/vaults/CuratorCarryLedger.sol` | `fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8` |
| Scratch `foundry.toml` | `5ff25b6ad7d4d11a53cd02ac37a49dda3a0d592b108d8c9e450952d5694b68bd` |
| Corrected diagnostic log | `bfaf3b5f039223da993486b512746093cbe7393b6163b11b46bd06b441bc97f7` |
| Earlier compiler-failure log | `455ab613be77ef2ba70a15510bf062b3d08d65fe2f3d4b29d397d77c17a2dc15` |
| Scratch `PROOF_INPUT_HASHES.json` | `23eccd8a00c7285f7b2deaab57f5967ed4fecd480aaca7f2e7a28e90f515237d` |
| Diagnostic `out/CuratorCarryLedger.sol/CuratorCarryLedger.json` | `7ff7766a134470f5f6ba389becaecf7815f5cc8850a76c6fc0fc713c65122c23` |
| Layout `input.json` | `8bae3df04c5a4a025427c1197635bc87688e3eb7bddf1aa70420419cdb4492d9` |
| Layout `manifest.json` | `2ffe82ba49e90638c6694d1a29f2b9d1a6fb8dbb159f0acd41bfff02c3fcc9b8` |
| Layout `execution.json` | `c3364484ca8d130f892d3b0074cf993ba8f1ab736a5ac4ef17a5cc79f3adc0db` |
| Raw compiler `storage-layout.json` (published copy) | `d59d91bd2256ad21cf6fd82c5f00d10d0e8a67b0743dde485303687188d28612` |
| `/Users/EBmic/Library/Application Support/svm/0.8.28/solc-0.8.28` | `81515b0e53deaa266d549545ccaac0a5a96e6d4e8201c77f673b2c710976d9ea` |

## Limit

No production code, reserves, caps, thresholds, accounting or history policy changed.
This evidence does not establish equivalent behavior for a proposed optimization, a gas saving,
or correctness of the unexercised root-Resume collector path. Any candidate needs separate verification.
