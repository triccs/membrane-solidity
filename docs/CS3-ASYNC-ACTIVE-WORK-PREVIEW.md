# Async Active Work Preview — observational foundation

**Date:** 2026-10-15. **Scope:** standalone descriptor foundation under integration on `feat/carry-async-work-preview`.

`AsyncActiveWorkPreview` is a standalone, ownerless, stateless observational
descriptor. Six entry points select six decoder families explicitly. The caller
chooses both decoder and adapter. Self-reported bindings and runtime checks do
not authenticate provenance, establish an allowlist, or admit a vault. The
contract has no custody, authorization, rewards, executable mutator calldata,
or production wiring (`contracts/vaults/AsyncActiveWorkPreview.sol:3-10,76-98`).
It is a KQ=1 subset foundation. Full keeper preflight remains unbuilt.

## Result and phase meanings

The result carries decoder family, phase/reason, target, ticket/work identity,
observation fingerprint, `notBefore`, action enum and `actionAmount`
(`contracts/vaults/AsyncActiveWorkPreview.sol:40-53`).

| Phase | What the observation establishes | Limit |
|---|---|---|
| UNKNOWN | A required read, encoding, runtime or state-consistency check failed | Target, action, amount and fingerprint are zeroed. Ticket/work identity may remain populated. |
| WAITING | No active ticket, an observed time threshold is unmet, or no objective progress exists | It may have no future deadline. It does not predict eventual progress. |
| CALLABLE | A candidate action exists with observed public state consistent | Public reads cannot establish claimability, private snapshots or converter execution. |
| READY | Push/auction progress or an eligible unchanged auction expiry is observed | Execution, exact transfer, payout and subsequent external return values can still fail. |

No active ticket returns WAITING/NO_ACTIVE_WORK with a nonzero fingerprint,
zero action target and no action. UNKNOWN returns no usable version. These are
distinct outcomes (`contracts/vaults/AsyncActiveWorkPreview.sol:100-132,422-430,432-440`;
`test/AsyncActiveWorkPreview.t.sol:37-64`).

## Decoder families

For every family, no ticket means WAITING. A failed required check means UNKNOWN.
Zero `actionAmount` below means no numeric argument is described. It is not a
zero payout estimate. Only aggregate intermediate conversion supplies an amount
(`test/AsyncActiveWorkPreview.t.sol:58-64`).

| Caller-selected family | Candidate action | Readiness rule | `actionAmount` unit |
|---|---|---|---|
| 1 — Scheduled | FINALIZE_EXIT | Before venue maturity: WAITING/NOT_MATURE. At maturity: CALLABLE/PRIVATE_SNAPSHOT_UNAVAILABLE. Private snapshot equality is not observable. | Zero, unused |
| 2 — Streaming | PROGRESS_EXIT | Positive adapter remaining claim must equal venue remaining claim with nonterminal status. Then CALLABLE/CLAIMABILITY_UNAVAILABLE. | Zero, unused |
| 3 — Cancellable | PROGRESS_EXIT | Positive remaining receipt units must match venue units and ACTIVE status. Then CALLABLE. No cancellation action is offered. | Zero, unused |
| 4 — Intermediate | CLAIM_INTERMEDIATE or CONVERT_INTERMEDIATE | Nonterminal native request: CALLABLE claim. Terminal request with outstanding intermediate units: CALLABLE conversion only if physical input covers all outstanding units. Terminal with none: WAITING/NO_OBJECTIVE_PROGRESS. | Conversion uses the full outstanding raw intermediate-token units. Claim uses zero. |
| 5 — Push | CHECKPOINT_EXIT | READY when native remaining units decrease or cumulative paid increases. Newly reported payment must be physically present above the adapter's inert balance. Otherwise WAITING/NO_OBJECTIVE_PROGRESS. | Zero, unused |
| 6 — Auction | CHECKPOINT_EXIT or REKICK_EXIT | Observed progress/terminal state takes checkpoint priority, with receipt backing checks. Otherwise unchanged expiry is READY for rekick only with matching stale deadline, capability and incrementable attempt counter. Before expiry: WAITING/NOT_MATURE. | Zero, unused |

Source: `contracts/vaults/AsyncActiveWorkPreview.sol:202-219,221-237` (families 1–3),
`:239-287` (4), `:289-315` (5), and `:317-374` (6). Auction checkpoint backing
checks differ from rekick: depleted inert backing alone does not prevent an
unchanged eligible rekick (`test/AsyncActiveWorkPreview.t.sol:380-403`).

CALLABLE/READY do not promise successful execution. Tests observe CALLABLE
before a hidden converter fault makes conversion revert. Another test observes
READY before taxed transfer policy makes checkpoint revert with balances intact
(`test/AsyncActiveWorkPreview.t.sol:294-306,360-376`).

## Bounded reads and observation versions

Each external read uses a fixed selector, fixed expected word count and bounded
`staticcall`. Return length must match exactly. Only expected successful bytes
are copied; revert bytes and oversized return data are not allocated. Decoded
addresses, booleans, enums and narrow integer fields are checked for canonical
ranges. Failures become UNKNOWN (`contracts/vaults/AsyncActiveWorkPreview.sol:134-200,376-430`).

Scalar/native reads receive 30,000 gas each. The 23-word ledger ticket read
receives 75,000 gas because its struct can span nineteen cold storage slots.
These are per-read budgets, not a measured total preview-call cost
(`contracts/vaults/AsyncActiveWorkPreview.sol:70-73,166-186,394-420`).

`stateVersion` hashes the observation domain, chain, preview address, family,
adapter/codehash, successful target/input/result reads and returned work state.
Threshold eligibility enters the fingerprint rather than raw block time.
It is an observation fingerprint, not an execution nonce or an executor-enforced
current-state guarantee. Unobserved execution policy can change without a new
fingerprint (`contracts/vaults/AsyncActiveWorkPreview.sol:100-106,419,432-440`;
`test/AsyncActiveWorkPreview.t.sol:79-102,456-480`).

Every result sets `yieldEstimateAvailable=false`, meaning the yield estimate is
unknown. The numeric `grossYieldEstimate=0` is an unused placeholder, not a zero
yield estimate. No profit or reward quote is produced (`test/AsyncActiveWorkPreview.t.sol:32-35`).

## Retained evidence and remaining work

The positive run passes 24/24 tests across seven suites, including six cold
ledger-ticket tests. Each cold test cools all nineteen ticket slots and the
ledger account before preview. An isolated 30,000-gas ticket-read control
reports zero passes/six failures: every cold observation becomes UNKNOWN.
The 75,000-gas source is restored for the retained positive evidence
(`test/AsyncActiveWorkPreview.t.sol:17-30`;
`/private/tmp/carry-async-preview-positive.log:29-74`;
`/private/tmp/carry-async-preview-low-read-budget.log:29-53`).

`/private/tmp/carry-async-preview-positive-evidence.json` records the retained
positive artifact backup `/private/tmp/carry-async-preview-positive-artifact.json`.
The artifact hash below identifies that backup. The parent full-family run
rebuilt the restored 75,000-gas source. Its current artifact at
`/private/tmp/carry-async-preview-validation/out/AsyncActiveWorkPreview.sol/AsyncActiveWorkPreview.json`
now matches the positive backup hash and sizes below. The negative-control
artifact is not the current build. Retained positive evidence records:

| Evidence | Value |
|---|---|
| Source SHA-256 | `5d84dc5e8133e135cd2396a29d6b77f4dfb2f80a6b2bbd3146cdf5c4b7ddc825` |
| Positive log SHA-256 | `327000d9dbeaea32ca19a054fe56e92fa6f1e2536dd5f839195d246a20a85000` |
| Artifact SHA-256 | `15619c7c73786336b60dbbf8a6e964e61a2a80bea0030c23927d28d8c9305eb1` |
| Runtime / creation bytes | 12,016 / 12,042; no constructor arguments |

The parent full-family coexistence run passes 149/149 across seven suites,
with zero failures or skips (`/private/tmp/carry-async-preview-full-family.log:226`).
Log SHA-256 is
`88493468fedeb17e034e90118c782e9d6375f4e8af64294f970a0abae58f7edb`.
The helper source is unchanged from the controlled positive/negative runs.

Test gas includes fixture and preview deployment. It is not preview view-call
gas. Neither bytecode size nor these passing tests establishes a quality or gas
acceptance threshold. Canonical source/test integration is complete. Parent
format/source, dormancy and its self-test, and full compiled selector gates PASS
against the integrated files. ABI-only compilation covers 250 sources and 454
artifacts without errors. The selector gate passes 799 checks with the same
three baseline waivers; no new waiver was added
(`/private/tmp/carry-async-selector-full.log:7-8,44`). ABI-only artifacts do not
supply bytecode-size or execution-gas evidence. The dormant gate remains unchanged. No
production wiring, activation or economic decision follows. Full KQ=1 keeper
preflight remains unbuilt. Generic future-adapter requirements remain
requirements, with no claim of 99% coverage or demonstrated future-adapter
compatibility.
