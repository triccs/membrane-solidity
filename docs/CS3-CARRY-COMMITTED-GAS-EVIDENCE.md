# Carry full-close committed-state gas evidence

**Date:** 2026-10-16. **Evidence branch:** `test/carry-committed-gas-evidence`, based on `3c1f01a5`.
**Result:** in the measured real-factory redemption fixture, the scratch candidate reduced full-close charged gas by **67,780** and added **48** charged gas to partial close. These are actual local transaction receipts against reviewed committed genesis state. They are not production fee estimates or authorization to adopt the candidate. Canonical production is unchanged.

## Charged transaction results

| Fixture and branch | Original charged gas | Candidate charged gas | Candidate minus original |
|---|---:|---:|---:|
| Real-factory route, full close | 1,193,040 | 1,125,260 | −67,780 |
| Real-factory route, partial close | 1,314,863 | 1,314,911 | +48 |
| Ledger unit seam, full close | 158,278 | 106,322 | −51,956 |
| Ledger unit seam, partial close | 174,265 | 174,304 | +39 |
| Ledger unit seam, increase | 185,133 | 185,172 | +39 |

All **10 accepted transactions** succeeded: original/candidate real reports contain two cases each; original/candidate unit reports contain three each. Every aggregate has `family_status: completed`. The earlier failed real transaction is retained separately and is not counted as an accepted case. Exact copied reports and four real/six unit case objects are under [results/](experiments/carry-committed-gas/results/), `real-receipts/` and `unit-receipts/`; [MEASUREMENTS.json](experiments/carry-committed-gas/MEASUREMENTS.json) gives the comparisons.

At the observed 2,000,000,000 wei gas price, real full-close native fees were **2,386,080,000,000,000 → 2,250,520,000,000,000 wei**, and partial-close fees **2,629,726,000,000,000 → 2,629,822,000,000,000 wei**. Each run checked the sender's native balance decrease equals `receipt.gasUsed × effectiveGasPrice`. Physical paired receipt and CDT spent were exactly 1,000e18 for full close and 500e18 for partial close; exposure and before/after maturity arrays matched between variants. See `real-receipts/{original,candidate}-{full,partial}.json`, fields `receipt`, `native_fee_paid`, `paired_received`, `cdt_spent`, `maturity_before` and `maturity_after`.

The real fixture retains the real Registry, factory-created ownerless CuratorVault, factory-bound Carry clone, provenance checks and real redemption engine/deployment-vault flow. It still uses named **draw, CDP, allocator, revenue, token and venue test seams** from `fixtures/imports/CarryRedemptionGasHarness.t.sol`. In particular, it is not a production Transmuter/CDP or live-venue transaction. The ledger unit fixture instead uses a cloned ledger and named token/factory fixtures with an authorized **EOA registry/vault seam** (`fixtures/ExportLedgerBranchState.t.sol:7`). Its branch costs are not a substitute for the real-factory route or for production measurements.

The parent independently recomputed all ten receipt statuses, gas, sender/target, genesis and native-fee identities. For all four real cases it also summed receipt ERC20 transfer logs to obtain the net lender paired receipt/CDT debit and matched the reported amounts; see `audits/parent-final-measurement-verification.json` (SHA-256 `7802430a35db6e176c1c5eaa9fe07c5eeb370df528aef4466813b03a1f5f8db1`).

All receipt runs used `--receipts-only`. Gross-before-refund and the pre-cap refund counter are explicitly `NOT_OBSERVED`. Charged receipt savings are observed; neither the refund counter nor the reason for every difference between harness and transaction deltas is inferred.

## Gross harness evidence and six retained failures

The unchanged gas harness measured full-close gross savings of 84,725 and ordinary partial-call overhead of 48. These `gasleft` observations are separate from the charged receipts above. Temporary writes to persistent storage may earn refunds. Terminal continuation calls differed by −2,410 gross gas. Per-call values and raw-log line numbers are retained in [fresh-candidate-gas-evidence.json](experiments/carry-committed-gas/audits/fresh-candidate-gas-evidence.json), `metric_comparison`.

| Gross harness measurement | Original | Candidate |
|---|---:|---:|
| One-child full close | 1,344,544 | 1,259,819 |
| Idle-liquidity full close | 957,144 | 872,419 |

Original and fresh candidate each ran **25 tests: 19 passed, six failed, zero skipped**, with identical test statuses. None of the six failures was skipped, relaxed or reclassified as green (`logs/carry-candidate-fresh-gas-parent.log:447–460`).

| Failed test | Retained failure |
|---|---|
| `test_CorrelatedRealChildren_RevertMalformedAndZeroProgressAreVenueLocal` | Correlated nine-failure ceiling: 917,025 ≥ 600,000 |
| `test_GasTailCursor_RealEmptyHeadsEventuallyReachHealthyTail` | Healthy tail served zero |
| `test_Gas_HealthyFiveRealOwnerlessChildren` | First call served one child, not five |
| `test_Gas_HealthyOneRealOwnerlessChild` | Candidate 1,259,819 ≥ 525,000 ceiling |
| `test_Gas_HealthyTenRealOwnerlessChildren` | First call served fewer than five children |
| `test_Gas_TenChildrenIdleLiquidityServesWithoutVenueDrain` | Candidate 872,419 ≥ 300,000 ceiling |

Four old candidate gas-importing artifacts retained original Ledger code despite an updated standalone Ledger artifact. Those stale gas results are excluded. The copied audit SHA-256 is `079a60d246565b2fd3fbc3f71723c4f37317a9ac70f5dbeef42ac516de95e6a2` (`audits/stale-candidate-gas-artifact-audit.json`). The exact Foundry invalidation cause was not established. The fresh build's four importing gas artifacts contain complete local candidate creation code in both creation and deployed bytecode, omit complete original creation code and carry candidate Ledger metadata digest `8de7b3f95e8bb2dfdf85ef74780f66b20fdbf25d3837acf8d4f258717ad45f80`. Full hashes and offsets are in `audits/fresh-candidate-gas-evidence.json`, `importing_artifacts`. A matching source or standalone artifact alone was not accepted as executed identity.

## Export fidelity and the failed first transaction

The first real transaction failed with status zero, 30,282 charged gas and `ERC20InsufficientBalance` (`0xe450d38c`): lender `0x1e4de2`, exported balance zero, needed 1,000e18. Its report remains `results/failed-original-real-unresolved.json`, SHA-256 `7053a3c8db7c121b3efbf03f0c23b99991af75bf9121345d1ec528c11719a9fb`; the filename preserves its historical unresolved-stage label, not the final conclusion. It was not an out-of-gas observation at the unchanged 3,000,000 cap.

The unchanged fixture already minted 1,000,000e18 CDT in automatic setup (`fixtures/historical-gross-run/CarryRedemptionGasHarness.t.sol:329`). Inspection established that the old raw export omitted that known lender balance and total-supply storage, and two setup-created code accounts. The converter retained the raw state; it did not remove those accounts or slots. A diagnostic extra mint produced 2,000,000e18 and was removed rather than accepted as the fix. The zero exported lender balance explains the failed transfer. The internal reason `dumpState` omitted those setup writes is not established.

The accepted exporter now overrides automatic setup with an empty function and calls `super.setUp()` first inside the exporter test (`fixtures/ExportRealRedemptionState.t.sol:8`). Only the two measurement-project gas fixture declarations add `virtual`; the setup body is byte-identical to canonical. The one-token declaration adaptation is `fixtures/measurement-setup-virtual-only.patch`. Historical gross runs used unchanged fixture SHA-256 `2192bc44167d47026e47ff09951fdde26ae48bf0bd0b7c624164141b84173141`; transaction export used adapted fixture `05122816d3e3065c4c28a15a2d8f15ed50bb976425564f9599c48f01f7d9c6b3`. No canonical test or production source was changed for this adaptation.

Both accepted real exporters passed their one test. Original/candidate fixture-export gas was 25,473,771/25,485,192, **not measured transaction gas**. Both raw exports have 29 accounts and omit the harness account; the converter records absence rather than deleting another account. The checked CDT storage has eight keys versus four in the old export and six in the extra-mint diagnostic; it restores the exact original 1,000,000e18 funding and total supply without an added mint. Revenue sink `0x5991a2df15a8f6a256d3ec51e99254cd3fb576a9` and redemption facet `0x1f88f48585ad6754e59c03debd4502399e33ff50` are also restored. Raw hash/storage/code observations are in [REAL_EXPORT_CONTEXT_STATE.json](experiments/carry-committed-gas/audits/REAL_EXPORT_CONTEXT_STATE.json). This establishes the checked state restoration and successful routes, not complete export faithfulness for every possible fixture or slot.

## Reviewed identity and provenance epochs

The original Ledger source SHA-256 is `fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8`; candidate is `49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13`. The exact scratch proposal specializes `_recordMaturityChange` at `afterExposure == 0`; see [candidate-ledger-proposal.patch](experiments/carry-committed-gas/candidate-ledger-proposal.patch). This report does not establish arbitrary-storage equivalence, resolve the corrupted-storage detection proof obligation, or authorize adoption.

The final strict comparison checks identical account sets, metadata, storage, native balances and nonces. The parent authenticated all **16 real and three unit code differences** against the expected variant artifacts or recorded metadata-only differences. See copied `inputs/final-real/PARENT_PRESTATE_IDENTITY_REVIEW.json` (SHA-256 `451a59c2589d65dde459ef485bbd8532a3c0a6e21062278141d388979ef9b9f2`), strict comparison `COMMITTED_PRESTATE_REVIEW.json` (`d0957cb5265f89a59f78be67103fae617b4fef39c8eb674daa4d52064e5078b3`) and local-only approval (`0d9a0ebb17adda78440f573391aab8b0458a141e8f139f651a5c803935051a4f`). The exact review checker is copied as `scripts/review_prestate_identity.py`, SHA-256 `aa2b106315e4527d99e9f7cb4d9b7032b8d7348484569caef18bb0638be2e831`.

| Provenance epoch | Prepared manifest SHA-256 | Scope |
|---|---|---|
| Accepted six unit transactions | `d75b88755791785c2fa93f697410e1760ca30791b8cb10d06ab1f9b023c4551b` | Earlier unchanged unit fixture/genesis; no retrospective relabeling with later real exporter |
| Superseded extra-mint preparation | `7e8d5aecdeeb682ac5a39b62618e5e4f909f70f1d6eae11159f7324a38813da1` | Historical diagnostic preparation, not accepted real measurement |
| Accepted four real transactions | `e6b3b769b2cbbe26101d787434a705f1e86745b5949b6622f576558bee7982ce` | Same-test setup exporter and reviewed regenerated real genesis |

All accepted transactions used runner SHA-256 `0f3a396dff9855959742346f7d00e71c380a30fad2d18639f5b566e22a9258c3`. Unit genesis hashes remain the ones recorded in the unit reports. The unit exporter is `57c0a62ec8418255bed2fd39d182c4c246e99f732a8ca1314026a4bd4c259930`; final real exporter is `602fc66f08ecae1d6385d3909364decb7958fefa53e79866e84f83e81520633c`. Historical real sources remain under `fixtures/historical-unit-run/` and `fixtures/historical-extra-mint/`. [ORIGINS.json](experiments/carry-committed-gas/ORIGINS.json) pins copied files, original machine paths, raw logs and hashes; `SHA256SUMS.json` freezes the bundle payloads.

## Reproduction boundary

This is an audit bundle, **not a portable standalone project**. Exact scripts/fixtures are copied for review and retain their machine ROOT/import assumptions. Do not run them directly from bundle locations. The measured root was `/private/tmp/carry-full-close-transaction-measurement`, with independent `projects/original` and `projects/candidate`. Full source/config/dependency SHA maps are copied under `inputs/`; production trees, dependencies, out/cache and complete genesis allocations are not duplicated. Solidity 0.8.28, optimizer 200, via IR, Prague and dynamic test linking are pinned. Installed Anvil SHA-256 is `78b8a09a4582e79a0450f892055bf0a91f9af3041b697f77aa5ecf7f8b45c12b`; installed help/version captures are included.

Reproduction requires those pinned local roots, serial guarded exporter tests, fresh actual dumps/runtime-size inspection, strict prestate comparison, identity review and an approval marker bound to that exact review. At the measured root the relevant commands are:

```sh
forge test --root /private/tmp/carry-full-close-transaction-measurement/projects/original --offline -j 1 --match-path test/ExportRealRedemptionState.t.sol -vv
forge test --root /private/tmp/carry-full-close-transaction-measurement/projects/candidate --offline -j 1 --match-path test/ExportRealRedemptionState.t.sol -vv
python3 /private/tmp/carry-full-close-transaction-measurement/prepare_genesis.py original
python3 /private/tmp/carry-full-close-transaction-measurement/prepare_genesis.py candidate
python3 /private/tmp/carry-full-close-transaction-measurement/compare_prestate.py
python3 /private/tmp/carry-full-close-transaction-measurement/review_prestate_identity.py
```

After fresh review/approval, serial receipt commands use `run_local.py original real --port 18545 --receipts-only` and `candidate real --port 18546 --receipts-only`; unit runs use `original unit --port 18547 --receipts-only` and `candidate unit --port 18548 --receipts-only`. Existing results/node logs require explicit preservation; the runner refuses overwrite. Use the parent's existing 1.5 GiB disk guard and one-compiler slot; bare commands above identify the workload rather than supersede those controls.

A completed report establishes that cleanup control flow completed; it is not a separate process-exit attestation. The runner uses only its owned localhost node and an unlocked EOA, with no contract impersonation, EIP-170/EIP-3607 bypass or production RPC. The converter still rejects every oversized retained runtime and validates required code/EOA sender, removing only the explicitly identified test harness if present. No local receipt result proves live deployment viability, full production wiring, universal history/maturity equivalence or acceptance of the candidate. Six architecture targets remain red.
