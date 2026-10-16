# Streaming epoch / ticket identity characterization

Date: 2026-10-15. Runtime status: **parent executed the baseline, bounded fuzz and negative control**.
Immutable production input: commit `163a7375` (originally read on
`fix/carry-empty-redemption-probe`), rooted at
`/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation`.
This is test-only characterization before deciding whether to substitute the
Streaming-family epoch mirror. No production substitution, activation, policy,
all-family equivalence, live venue conformance or formal-verification claim.

## Target and detector

The current request path increments `requestEpoch`, incorporates it alongside
native request ID in the domain-separated external key, then opens its bound
ledger ticket (`contracts/vaults/StreamingClaim4626.sol:332-350`). Progress updates
native remaining claim and cumulative receipts without opening another ticket;
terminal completion settles the same ticket and clears active identity
(`contracts/vaults/StreamingClaim4626.sol:359-404`).

`test/StreamingEpochTicketEquivalence.t.sol` uses real factory, terminal and
AsyncExitLedger with named SCToken / SCVenue / SCRawDeployer fixtures imported
from the existing family test. It inherits only forge-std Test. Ten tests:

- independent partial lifecycle viability without mirror/key assertions (:34);
- repeated partial cycles, delayed claims, native IDs 41 onward, original-key
  retention and physical receipts (:51);
- zero-receipt strict native progress followed by final loss (:72);
- malformed request, unexpected immediate receipt and bad-status rollback (:87);
- ledger-open timestamp failure after epoch calculation (:107);
- failed progress after a real partial receipt, including malformed/nonvoid/OOG
  claim, no native progress, malformed post-status and taxed partial/terminal
  payout rollback (:118);
- active-request rejection and reused native ID rollback, then native ID 100
  with ledger ID 2 (:156);
- hostile request/progress callbacks (:176);
- a directly deployed lookalike satisfying counter identity while rejected by
  the genuine factory (:191);
- bounded fuzz: 1–6 cycles, 2–8 partial claims each, positive claim step 1–1e18
  (:233).

Each ordinary progress assertion observes controller token balance increase,
empty terminal custody, ledger receipts, active identity and native remaining
claim, rather than trusting the returned receipt alone (:262). Zero receipts
keep the ledger pending; positive partial receipts change it to partially
claimed (:296). The independent viability witness intentionally avoids both
identity checks and the key formula in setUp and its test body.

## Isolated negative control

Baseline root: `/private/tmp/carry-streaming-epoch-proof`.
Mutant root: `/private/tmp/carry-streaming-epoch-proof-mutant`.
Both use empty `src`, isolated outputs/cache paths, solc 0.8.28, optimizer 200,
viaIR, Prague, dynamic test linking and the same existing read-only library
symlink. Source/fixture files are ordinary independent copies, not hardlinks.

`epoch-plus-two.patch` is a zero-context patch changing exactly one production
line. Reconstruct with `git apply --unidiff-zero epoch-plus-two.patch` from a
copy of the immutable production input:

```diff
-        uint256 epoch = ++requestEpoch;
+        uint256 epoch = (requestEpoch += 2);
```

`SOURCE_MANIFEST.json` confirms all seven copied production files and the named
fixture match canonical SHA-256 inputs. Each root's `PROOF_INPUT_HASHES.json`
hashes the complete Solidity import closure, test, config and remappings.
`INPUT_COMPARISON.json` records 49 identical hashed inputs and the single
Streaming terminal source delta out of 50 inputs. Output/cache are independent;
no compiler or test command has been executed by the author; the parent executed and inspected the runtime results below.

Predetermined acceptance: baseline 10/10 passing (fuzz at 256 runs); independent
viability 1/1 passing under the +2 mutant; mutated focused suite 1 passing and
9 failing on identity assertions. Existing full family suite must also run on
baseline; it is imported for fixtures but is not duplicated or inherited.
This targeted control is detector evidence, not a general mutation kill rate.

## Parent-run runtime evidence

The parent independently read the complete focused source, checked the canonical
source/import manifests and one-line negative-control delta, ran formatting and
all three commands serially, and read their terminal results. A fresh reviewer
checked the formatted test hash and reported no blocking source finding.

- Baseline: 10/10 focused tests plus 15/15 existing family tests, zero skips,
  exit 0. Baseline fuzz used 256 runs.
- Bounded repeated-partial fuzz: 10,000 runs, one passing test, zero skips,
  22.32 seconds suite CPU time, exit 0.
- Epoch+2 control: compilation succeeded, expected exit 1; independent ordinary
  partial lifecycle viability passed, all nine identity tests failed with
  `2 != 1`, zero skips. The unchanged viability test still exercised three
  physical partial receipts followed by the final physical receipt.

Foundry emitted Solar preprocessing warnings in fresh baseline/mutant builds;
solc subsequently reported successful compilation and tests executed. These
warnings are retained in the raw logs and were not treated as test failures.
Foundry also wrote one failed-fuzz record relative to the calling worktree:
`cache/fuzz/failures/StreamingEpochTicketEquivalenceTest/testFuzz_BoundedPartialCyclesPreserveCountsAndKeys`.
The parent removed only that verified generated file (SHA-256 `f59ab8aab72a7b07e4873caa756fe75bcc39db961558f12a745c80e1bb0dd0d1`); isolated compiler outputs/cache did not contain all Foundry persistence. No source changed.
This is one deliberately selected negative control, not a mutation kill rate.
The copied key formula establishes byte compatibility of this candidate with
the existing key formula over tested traces; it is not an independent proof
that the production formula is a correct design.

Exact parent commands (serial, first two in the baseline root, last in mutant):

```sh
python3 /private/tmp/run-carry-forge-guarded.py /private/tmp/carry-streaming-epoch-parent.log forge test --root /private/tmp/carry-streaming-epoch-proof --offline -j 1 --match-path 'test/Streaming*.t.sol' -vv
python3 /private/tmp/run-carry-forge-guarded.py /private/tmp/carry-streaming-epoch-fuzz-10000.log forge test --root /private/tmp/carry-streaming-epoch-proof --offline -j 1 --match-path test/StreamingEpochTicketEquivalence.t.sol --match-test testFuzz_BoundedPartialCyclesPreserveCountsAndKeys --fuzz-runs 10000 -vv
python3 /private/tmp/run-carry-forge-guarded.py /private/tmp/carry-streaming-epoch-mutant-parent.log forge test --root /private/tmp/carry-streaming-epoch-proof-mutant --offline -j 1 --match-path test/StreamingEpochTicketEquivalence.t.sol -vv
```

Logs are local scratch evidence, not portable repository artifacts:

```text
/private/tmp/carry-streaming-epoch-parent.log
sha256 08ed965e48f193ae5605ab9c4e6e62d54661f484b49a50b73d6fc5d8c23e9d65
/private/tmp/carry-streaming-epoch-fuzz-10000.log
sha256 bfc6e006d83f4151a5857222a91bba27828737d42bb1ca4cb92d32166bf14c76
/private/tmp/carry-streaming-epoch-mutant-parent.log
sha256 9e5a27ef1bf9cf84ce775df4d28526cc57a991dae7c1b6ae87e0e99c654e0eeb
```

Input SHA-256 anchors:

```text
baseline contracts/vaults/StreamingClaim4626.sol
1b4be7a0a0adb3fefd2d767f750ed724923d37edb651e4153b6b55c1bd95daa6
mutant contracts/vaults/StreamingClaim4626.sol
81300d08645c664fd28b11ca2533be7131183402578a874929739cf9faa38b27
test/StreamingClaim4626Family.t.sol
054c7123599bf7b39de87c1fd5f58ff19bb3f06e17984acf6fb4e567e95c85f0
test/StreamingEpochTicketEquivalence.t.sol
b0cc920bda100a7ba0515e67594e232be44e6b1abfb9cf983979183ab41b4b4f
foundry.toml
e1a81a174322c6bf19dccabc17c8c3545bb20c56bc5e0295abc4c7127ff4c651
remappings.txt
2edab7ad60797238f449afe33573ab97b1c5baa288fca8cc81fc71e62d41be51
SOURCE_MANIFEST.json
b7ccb3b71e95135f2d0c0774aebc40ef669f6dfc191c88500a11262023e47d14
baseline PROOF_INPUT_HASHES.json
06f1b0738027cb8acca66e62a850cda838f4852523a4fcf975122232991c70d4
```

The manifests remain in the scratch roots. Canonical integration adds only the
new focused test, this report and its patch, and a narrow preliminary-memo
append. Canonical branch `test/carry-streaming-epoch-equivalence` descends from
report commit `7560a0cc`; these production inputs still match `163a7375`.

Cancellation and re-kick are outside this pull-only Streaming family's native
surface. Unsupported native paths, other families, overflow/reset policy,
live ABI conformance and any production mirror retirement remain unproven.
No storage-write, gas or runtime-size saving is claimed or measured here.
Production substitution still requires its own implementation review and gates.
