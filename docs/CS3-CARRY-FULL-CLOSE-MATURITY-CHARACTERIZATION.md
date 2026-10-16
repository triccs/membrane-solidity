# Full-close maturity characterization

**Date:** 2026-10-16. **Status:** test-only preservation; candidate is not integrated.
**Branch:** `test/carry-full-close-maturity-equivalence`, based on published `45355d66`.

## Result and scope

Both frozen versions pass the same eight tests, with zero failures or skips.
The canonical production Ledger remains unchanged. No optimization or gas saving is accepted.
The six architecture gas ceilings remain red. This is not full Carry completion or permission for recovery activation.

| Parent run | Result | Fuzz runs | Seed |
|---|---|---|---|
| Original 3887 | 8/8 PASS | 10,001, including one old-counterexample replay | `0x5c3` |
| Candidate 35642 | 8/8 PASS | 10,000 | `0x5c3` |

Logs are `/private/tmp/carry-full-close-original-fixture-corrected-parent.log:6,32-34`
and `/private/tmp/carry-full-close-candidate-fixture-corrected-parent.log:6,32-34`.
Six deterministic normalized snapshots are byte-equal. All fuzz traces were **not** compared.
Comparison evidence is `/private/tmp/carry-full-close-semantic-comparison.json`.

## Preserved tests and candidate

`test/CarryFullCloseMaturityEquivalence.t.sol:28-59` covers young, exact-expiry, mature and mixed/partially consumed closes.
Lines 61-133 cover same-time refill/grace and later refill/history/withdrawal provenance.
Lines 135-218 cover existing validation, cumulative overflow and a bounded lot-model fuzz property.
Lines 220-242 check event identity/data, exact cumulative history and final scalar/lot storage.
The test checks modern batch commitments, exact receipt fields and authenticated raw observation lots.

The inert patch is `docs/experiments/carry-full-close-maturity-candidate.patch`.
It adds six lines after the tracked-exposure guard in `contracts/vaults/CuratorCarryLedger.sol:836`.
It directly resets maturity state on full close, emits the existing event, and returns.
It does not change storage layout. It skips the old `fromMature` corrupted-state guard at lines 849-850.
The argument is restricted to reachable valid states; fresh source review found no blocker, which is not a proof.
Arbitrary corrupt-storage equivalence and preservation of every guard are not established.
History/events, close/refill and grace must remain equivalent before any adoption.

The patch has zero context. Scratch application requires `git apply --unidiff-zero`.
It is retained for reproduction only; do not apply it to canonical production as an accepted change.

## Fixture corrections and failed runs

Session 93203 failed compilation only, error 9553, at two missing explicit `uint64` casts. No tests ran.
Original input `cb168bf85e1718923f844233da7068113769a124b736308ec509bb2952ab1ae5`
and its manifests remain in each scratch root's `failed-compile-93203/`.
The cast-only test hash was `dcd8f1e051695cb5495731542af89e5f668e454313ad28caed049f036bfc17f6`.
Original session 18068 then compiled and ran 4 PASS/4 FAIL, with no candidate run at that checkpoint.
Test-side cached `block.timestamp` reads across `vm.warp` and obsolete legacy receipt expectations caused those fixture failures.
The corrected test uses `vm.getBlockTimestamp()` and exact modern withdrawal-batch/raw-lot authentication.
Timestamp/event/cumulative, conservation and history assertions remain; snapshot hashes now use modern batch commitments.
The failed runtime test/manifests remain under each root's `failed-runtime-18068/`.
Exact repair evidence: `/private/tmp/carry-full-close-runtime-fixture-repair.{patch,json}`.

## Frozen provenance

Roots: `/private/tmp/carry-full-close-maturity-original` and `/private/tmp/carry-full-close-maturity-candidate`.
All 1,442 inputs per root were hash-verified. The only production source delta is the six-line candidate patch.

| Artifact | SHA-256 |
|---|---|
| Original Ledger | `fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8` |
| Candidate Ledger | `49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13` |
| Identical test | `af4ce7b1c20c821e4e91ec1b26432a7a4224dd1d86f106ff11e6695b0ba5a205` |
| Original combined inputs | `7c36f17db939ad8e2ea64f904db9f8807067f0b74bb0a71a1194279a27399c74` |
| Candidate combined inputs | `9c98fa6e63ed7fa91870134e1e852b6811479ff23384c61a7c6dcac1e3d4d962` |
| Identical test manifest | `944b78219e59ad3001a76a4a7616c39a7deff414872e9b00484e1bf62112bba9` |
| Original passing log | `65a8162395e7be9cd881e7a40e6350598a61542ac7cad57c68f6ec91964eed22` |
| Candidate passing log | `2d570138f9a52eac62559ac5a9adb210675543ca7247f0e7888069a8803d3d9e` |
| Comparison JSON | `7571b536dacc633a9be64da7773b794e412c3ee772d1e8af11afb2c7231848c2` |

## Remaining gates

Original affected-suite session 55379 stopped under the disk guard, exit 86, below 1.5 GiB free.
`/private/tmp/carry-full-close-original-affected-suites-parent.log` records compilation starting only.
No compile success or broader runtime acceptance is claimed. Candidate broader suites and gas harness have not run.
Committed-state transaction receipts/refunds, partial/top-up overhead and fresh refutation remain adoption gates.
Transient zero/nonzero/zero writes are refund-eligible under [EIP-3529](https://eips.ethereum.org/EIPS/eip-3529).
Gross `gasleft` headroom does not establish charged lender-fee savings.
Pinned local Vm API cold marking does not establish fresh-transaction original-value/refund semantics.

The refund-aware harness is file-only prepared at `/private/tmp/carry-full-close-transaction-measurement`.
Its `README.md:83-133` gives exact parent phases. No exporters, Anvil or measurements have run.
Source/genesis/runtime-size checks and parent review marker precede any owned localhost execution, with no public broadcast.
Test draw-seam results would not be real Transmuter results. The Ledger EOA route measures unit cost only.
Raw refund counter/cap regime may be unavailable; charged receipts and native-fee identity are separate evidence.
R45/R46 and parked owner choices remain gates. No economic policy, physical activation or production retirement is selected.
