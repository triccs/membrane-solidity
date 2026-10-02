# Async-exit ledger fixed-fact latching measurement

## Status

This document records the isolated A/B measurement authorized by
`ASYNC-EXIT-LEDGER-FACT-LATCHING.md`. It does not select an architecture or
change the canonical contracts. Candidate A is not acceptable in its measured
form because one affected factory has only nineteen bytes of EIP-170 runtime
headroom. Candidate B was subsequently wired through all six families in an
isolated successor and fully measured, but its Streaming factory has only sixty
bytes of EIP-170 runtime headroom and it adds a second complete ledger
implementation. Neither margin is deployment-quality, and neither candidate is
selected.

All gas results are diagnostics. Correctness, provenance, deployability, and
interface compatibility remain hard gates.

## Frozen inputs

The isolated roots were copied from the same dirty worktree into
`/private/tmp/async-latch-measure.rWsoUq`:

- `baseline` retained the generic ledger, whose source SHA-256 is
  `4e6bc0035a9dfda40480984642c7be0ec572d35401f60f6a1e60acee9c698018`;
- `candidate-a` replaced that ledger in place, whose source SHA-256 is
  `3979ab0b6167e9366d73740aeba01b42eb9c998f539be7447075ea19fc8e6759`;
  and
- `candidate-b` retained the generic ledger byte-for-byte and added
  `FixedBindingAsyncExitLedger.sol`, SHA-256
  `c43087bb723884762ea5e14b7217816928280d83f4db493f84a331581128c6bb`.

Candidate B's focused measurement test SHA-256 is
`3af8d6ddaa1608f8cdf4fbe7aa3db30afe0d402e9cd016930556ab51eb3ca129`.
The normalized non-constructor ABI hash is
`9c2b10b55451d0e3c7e95d5610c5159b3e04898bb7b7282facb7984cf55debb9`
for the baseline, Candidate A, and Candidate B fixed ledger. Candidate A and
Candidate B change the concrete constructor from one argument to six; they do
not preserve constructor ABI or deployment identity.

The later family-wired continuation lives at
`/private/tmp/async-latch-candidate-b-family-wiring-20260921`. Formatting the
separate fixed ledger changed its source SHA-256 to
`cee035ca30f1e30aa715d1fbdd78ad29955d7f7f404c4068eedd9982cdf80d61`
without changing the measured 7,140-byte creation or 6,589-byte runtime. The
generic ledger source and its test remain byte-identical at
`4e6bc0035a9dfda40480984642c7be0ec572d35401f60f6a1e60acee9c698018`
and `32fbc74b4908a050d000626c0e345f71192a24b16c7b59418b8f302fe8cb18ba`.
The parent result manifest is
`measurement/parent-results.json`, SHA-256
`01160aebd330b47477322cf4da28058f39ae6dd9845a9a2d98325a8db66da007`;
it records the compiler lane, exact artifact and bytecode hashes, ABI checks,
sizes, test counts, and per-log hashes (`parent-results.json:1-302`).

## Compiler-backed ledger measurements

| Shape | Ticket storage | Creation bytes | Runtime bytes | Delta from baseline |
| --- | ---: | ---: | ---: | ---: |
| Generic baseline | 19 slots / 608 bytes | 6,242 | 6,088 | — |
| Candidate A, in place | 15 slots / 480 bytes | 7,181 | 6,632 | +939 / +544 bytes |
| Candidate B, separate fixed ledger | 15 slots / 480 bytes | 7,140 | 6,589 | +898 / +501 bytes |

Both fixed shapes remove four ticket storage words while preserving the rich
twenty-three-word `ticket()` return. The saving comes from latching
capabilities, venue, terminal asset, intermediate asset, and bridge asset once,
then synthesizing them in the view and event. Beneficiary and bridge advance
remain ticket-local.

The baseline `test_OpenRecordsEveryExactFactAndImmediateReceiptWithoutRecognition`
used 354,180 test gas. The same test under Candidate A used 300,076, a reduction
of 54,104 gas (15.3%). This is a same-test aggregate, not a protocol-level
economic verdict. Candidate B's focused trace measured 233,204 gas for a
scheduled-profile open and 232,664 for an intermediate-profile open; rich reads
measured 18,575 and 18,617 gas. Those focused numbers are not directly
comparable to the larger baseline test body.

## Candidate A family and factory effect

Candidate A wires the six dormant families to the in-place fixed ledger. Child
runtime is unchanged because the ledger is created in each child constructor,
but child creation bytecode and factory-embedded creation bytecode grow.

| Contract | Baseline creation/runtime | Candidate A creation/runtime | Runtime headroom |
| --- | ---: | ---: | ---: |
| Scheduled child | 20,759 / 12,230 | 21,732 / 12,230 | 12,346 |
| Scheduled factory | 23,470 / 23,136 | 24,443 / 24,109 | 467 |
| Streaming child | 21,207 / 12,668 | 22,180 / 12,668 | 11,908 |
| Streaming factory | 23,919 / 23,584 | 24,892 / 24,557 | **19** |
| Push child | 22,152 / 13,531 | 23,125 / 13,531 | 11,045 |
| Push factory | 26,668 / 3,496 | 27,641 / 3,496 | 21,080 |
| Cancellable child | 22,728 / 14,160 | 23,701 / 14,160 | 10,416 |
| Cancellable factory | 27,244 / 3,496 | 28,217 / 3,496 | 21,080 |
| Auction child | 25,198 / 16,560 | 26,171 / 16,560 | 8,016 |
| Auction factory | 29,714 / 3,496 | 30,687 / 3,496 | 21,080 |
| Intermediate child | 26,181 / 16,955 | 27,163 / 16,955 | 7,621 |
| Intermediate factory | 30,746 / 3,545 | 31,728 / 3,545 | 21,031 |

The nineteen-byte Streaming factory margin is too small to treat Candidate A as
deployment-quality. Passing gas and lifecycle tests cannot override that hard
deployability constraint. Candidate A also intentionally retires generic
multi-venue and multi-capability reuse inside one ledger, so accepting it would
still require an explicit compatibility ruling even after code-size work.

## Candidate B family and factory effect

Candidate B keeps the generic ledger and wires the separate fixed generation
through all six dormant families. Every child and factory ABI and method-ID set
is identical to baseline. Child runtime lengths are unchanged; the direct
Scheduled and Streaming factories grow at runtime because they embed child
creation code. The four STOP-store factories keep the same runtime lengths but
require regenerated child templates and identities. Exact artifact and bytecode
hashes are recorded per row in `parent-results.json:4-256`.

| Contract | Baseline creation/runtime | Candidate B creation/runtime | Runtime headroom |
| --- | ---: | ---: | ---: |
| Scheduled child | 20,759 / 12,230 | 21,691 / 12,230 | 12,346 |
| Scheduled factory | 23,470 / 23,136 | 24,402 / 24,068 | 508 |
| Streaming child | 21,207 / 12,668 | 22,139 / 12,668 | 11,908 |
| Streaming factory | 23,919 / 23,584 | 24,851 / 24,516 | **60** |
| Push child | 22,152 / 13,531 | 23,084 / 13,531 | 11,045 |
| Push factory | 26,668 / 3,496 | 27,600 / 3,496 | 21,080 |
| Cancellable child | 22,728 / 14,160 | 23,660 / 14,160 | 10,416 |
| Cancellable factory | 27,244 / 3,496 | 28,176 / 3,496 | 21,080 |
| Auction child | 25,198 / 16,560 | 26,130 / 16,560 | 8,016 |
| Auction factory | 29,714 / 3,496 | 30,646 / 3,496 | 21,080 |
| Intermediate child | 26,181 / 16,955 | 27,122 / 16,955 | 7,621 |
| Intermediate factory | 30,746 / 3,545 | 31,687 / 3,545 | 21,031 |

The separate generation improves the Streaming factory margin from Candidate
A's nineteen bytes to sixty bytes. Forty-one additional bytes do not make the
factory deployment-quality. The second complete ledger implementation also
remains an audit and maintenance cost even though the generic generation is
preserved.

## Verification

Candidate A passed:

- 18/18 ledger tests, including the 10,000-run conservation fuzz;
- 125/125 affected family tests across Scheduled, Streaming, Push,
  Cancellable, Auction, and Intermediate; and
- five 256-run family fuzz tests.

The four first-run ledger failures were fixture-only. Solidity selected the old
`ledger` receiver before `_params` rebound the fixture. Constructing params
before `ledger.open(params)` fixed those tests without changing Candidate A
production code.

Candidate B's completed parent verification passed 264/264 with zero failures
and zero skips:

- 3/3 focused fixed-ledger tests covering all five fixed-input mismatch
  rollbacks before ID/key consumption, exact rich ticket/event synthesis,
  twenty-three-word raw returndata, Scheduled and Intermediate bindings,
  creation and runtime size, open gas, and rich-read gas;
- 17/17 generic-ledger compatibility tests;
- 125/125 family tests across Scheduled, Streaming, Push, Cancellable, Auction,
  and Intermediate; and
- 119/119 adjacent authenticated-share equivalence tests.

The exact counts and SHA-256 for every test log are recorded in
`parent-results.json:275-302`. Compilation completed under solc 0.8.28, via-IR,
optimizer runs 200, and `FOUNDRY_JOBS=1`; the global size command exited one
only for the pre-existing oversized Cdp and Transmuter contracts. The generic
`AsyncExitLedger` creation/runtime bytecode remains byte-identical at
6,242/6,088 bytes. The whole Foundry artifact JSON differs with build context
and is not claimed identical.

## Candidate B continuation and measurement boundary

Automatic approval review rejected both attempts to substitute Candidate B
into the six family constructors inside the isolated measurement tree. The
original measurement therefore added only the separate ledger and focused test;
its report correctly left family and factory effects unmeasured. The later,
explicitly authorized continuation reconstructed Candidate B in the isolated
successor, wired all six families, regenerated the affected compiler artifacts,
and ran the full family and adjacent suites. The table above and
`parent-results.json` replace the old unmeasured state; they are measured from
Candidate B itself, not inferred from Candidate A.

The creation-gas values emitted around Foundry's transformed `new` expression
are not used: the trace routes construction through the `deployCode` cheatcode,
so the surrounding `gasleft()` delta does not include nested deployment gas.
Bytecode length and the trace-reported call gas remain usable.

## Result

Neither candidate is canonical:

```text
Candidate A
  four ticket slots saved
  all affected tests pass
  -> Streaming factory has 19 bytes of EIP-170 headroom
  -> generic multi-profile behavior retired
  -> park

Candidate B
  four ticket slots saved
  generic ledger preserved
  -> second full ledger implementation added
  -> all six families and adjacent proofs pass
  -> Streaming factory has 60 bytes of EIP-170 headroom
  -> park
```

Candidate A's nineteen-byte margin and Candidate B's sixty-byte margin are both
too small for deployment-quality. Candidate B also adds a second full ledger
implementation. Any continuation needs a code-size-safe deployment shape and
the full proof matrix from the design memo. No production edit should be made
from this measurement alone.
