# Optional Keeper reserve custody

Manual Keeper reserve funding and historical-tenure withdrawals now have a physical paired-token escrow. This feature is PORT-ONLY. The structural delivery extraction, forwarding path and strengthened fixtures have scoped native evidence on the final staged source (2026-10-31): 205 selected tests across 11 suites, followed by a separate passing deployment/size continuation. The original combined job remains deadline-INCONCLUSIVE. The dormant-boundary and Rust-drift gates remain red and unwaived. This is scoped coding verification, not full Carry/Stage-5 completion or deployment. No new gas, coverage, Quint, Apalache or L6 result is claimed. See the current evidence and limits below.

## Construction and token identity

`CuratorVaultFactory` pins a nonzero implementation with its `implementationSelf()` identity and code hash. Creation clones a deterministic per-vault reserve ledger before the CuratorVault CREATE2 call, publishes its mapping for constructor lookup, then initializes it with that vault and its Carry ledger. `predictKeeperExecutionReserveLedger` uses the same domain-separated salt. This adds a constructor dependency and requires compatible new factory/vault creation, not migration of existing vaults (`contracts/CuratorVaultFactory.sol:169-219,243-267,396-418`; `contracts/vaults/CuratorVault.sol:609-620`).

The vault's incentive storage appends `keeperReserveFactory`, `keeperReserveLedger` and `keeperReserveOperationNonce`. Existing fields remain in order. The four modifier-free vault wrappers share the no-argument `_forwardKeeperReserve`, which performs standard direct delegatecall without dynamic-bytes packing. It bubbles exact revert data, derives the expected return size from the original selector, and returns exactly zero or 32 bytes, reverting on short return data. Its assembly return terminates the wrapper after supply-leaf guard cleanup, so wrappers must have no pending modifiers or cleanup. There is no external/value effect before the supply-facet guard. They delegate through four thin incentive-facet facades. Each supply entrypoint applies `delegated nonReentrant` in the vault storage context, guarding the entire value flow without nesting the same guard (`contracts/vaults/CuratorIncentiveStorage.sol:114-116`; `contracts/vaults/CuratorVault.sol:1127-1172`).

The escrow is created lazily through `ensureKeeperExecutionReserveEscrow`, callable by the recognized CuratorVault itself. The factory's species flag excludes LqBidderVaults without requiring listed or ownerless admission. Ledger/factory/vault/Carry bindings must agree. The factory resolves `vault.registry().transmuter().pairedAsset()` and fails on unresolved code, without fallback to `vault.asset()`. Creation before registry wiring is therefore allowed, but funding before canonical resolution fails. The permanent escrow pins immutable vault, token and reserve ledger. Reusing it with a different current canonical token reverts (`contracts/CuratorVaultFactory.sol:327-367`; `contracts/vaults/KeeperExecutionReserveEscrow.sol:15-31`).

Both paired-asset and CDT-asset vaults fund the actual canonical paired reserve token. Amounts use raw native units without WAD conversion. The L4 test spans decimals 0..77 and passed 10,000 runs in V7 with seed `0x5c3` (`test/KeeperReserveCustody.t.sol:testFuzz_ReserveRoundTripPreservesSegregation`).

The factory constructor deploys immutable `CuratorEscrowDeployer`, whose factory-only `deployBond` and `deployKeeper` hold both escrow creation bytecodes. Factory maps, events, ledger initialization, salts and caller authentication remain with the factory. The helper adds no owner or funding policy (`contracts/CuratorVaultFactory.sol:219,327-367`; `contracts/vaults/CuratorEscrowDeployer.sol:9-28`).

```text
CuratorVault API → shared terminating forwarder (0/32-byte return)
  → IncentiveFacet thin delegate facade
    → SupplyFacet delegated + nonReentrant (vault context)
      → factory → immutable factory-only CuratorEscrowDeployer → pinned escrow
      → ledger accounting + exact token custody
```

Guard-chain sources: `contracts/vaults/CuratorVault.sol:1129-1172`; `contracts/vaults/CuratorIncentiveFacet.sol:136-152,431-438`; `contracts/vaults/CuratorSupplyFacet.sol:115-178`.

## API and authority

| Vault entrypoint | Authority and behavior |
|---|---|
| `contributeKeeperReserve(amountNative)` | Any sponsor with token allowance may fund a positive amount. Shares belong to the active consenting curator tenure, not the sponsor. Authenticated factory/Carry/ledger bindings and active tenure are checked. |
| `configureKeeperReserve(enabled, floorNative)` | Active consenting curator only. Updates the ledger's enabled floor without releasing existing job locks. |
| `requestKeeperReserveWithdrawal(tenureId, shares)` | The immutable historical tenure curator requests positive owned shares. Current curator status is unnecessary. |
| `executeKeeperReserveWithdrawal(tenureId, amountNative)` | Historical tenure curator only. Ledger clocks, original request caps, current share value, locks and enabled floor govern execution. Escrow pays that caller exactly. |

Sources: `contracts/vaults/CuratorSupplyFacet.sol:115-178,181-245`; `contracts/vaults/KeeperExecutionReserveLedger.sol:201-205,255-316`.

Voluntary funding does not require ownerlessness, admission/listing, allowlisting or a drawTracker match. A CDT-asset vault with drawTracker zero may fund after canonical paired-token resolution. The earlier suggested full-admission gate was explicitly withdrawn as an engineering preference, not settled policy. Funding confers no admission, liquidity, zero-interest, fee eligibility or work authority (`contracts/CuratorVaultFactory.sol:327-351`; `contracts/vaults/CuratorVault.sol:1127-1147`).

Withdrawals reuse the pinned escrow token and historical Carry tenure. They do not resolve current registry/Transmuter or recheck current curator/admission. Former and returning curator tenures remain separate. The execution window is `[requestedAt + 14 days, requestedAt + 16 days)`. Current value and original native/share caps are rechecked, so later funding cannot inherit an earlier withdrawal window (`contracts/vaults/CuratorSupplyFacet.sol:151-178,217-241`; `contracts/vaults/KeeperExecutionReserveLedger.sol:255-316`).

## Custody and rollback

Funding checks escrow balance at least booked `availableNative`, pulls directly from the sponsor, requires exact sponsor debit and escrow credit, rechecks active tenure, then records ledger ownership. Nonce-derived domain-separated operation IDs bind the vault. Any later rejection reverts the transfer, ID and ledger writes atomically (`contracts/vaults/CuratorSupplyFacet.sol:115-140,244-245`).

Withdrawal records the authenticated ledger debit before escrow release. Only the immutable vault may release. Escrow verifies pre-release backing for the booked remainder plus payout, exact escrow debit and recipient credit, then post-release backing. Reverting token behavior rolls back the ledger transition (`contracts/vaults/CuratorSupplyFacet.sol:158-178`; `contracts/vaults/KeeperExecutionReserveEscrow.sol:34-49`).

Held balance must be **at least**, not equal to, booked reserve. Direct ERC20 donations are unbooked surplus. They neither mint tenure shares nor become implicit spendable credit. Escrow custody remains separate from vault NAV, buffer, principal and feeBuffer (`contracts/vaults/CuratorSupplyFacet.sol:122-140,170-178`; `contracts/vaults/KeeperExecutionReserveEscrow.sol:38-49`).

## V7 structural protocol-payment delivery extraction (scoped native verified, 2026-10-31)

The cohesive payment-delivery branch now resides in the existing IncentiveFacet. This selects no owner or economic policy. The current scoped native evidence includes the boundary suite, the five broader legacy payment suites and affected runtime checks; it does not establish a full repository gate pass.

`settleProtocolPayment` remains permissionless and `nonReentrant` on CuratorVault. Only when `actual > 0` does it use normal typed delegation to `deliverProtocolPayment(actual, asset, cdt, registry, tracker, revenueDistributor)`. The vault passes canonical bindings as arguments, following existing facet patterns without new external self-getter calls. The facet requires `delegated` and has no inner reentrancy guard. Vault custody and the Registry's authenticated caller remain CuratorVault. Recognition, idle accounting, protocol arrears, curator priority and baseline math stay in CuratorVault (`contracts/vaults/CuratorVault.sol:961-1058`; `contracts/vaults/CuratorIncentiveFacet.sol:330-360`).

Delivery preserves the old order: CDT transfer then Registry record, or paired approval → `transmute(false, actual, vault)` → approval zero → native balance debit measurement → CDT transfer → Registry record. The shared `contracts/interfaces/ITransmuteSwap.sol:11-13` retains the old interface name and signature. No public CuratorVault method or fallback is added.

Seven standalone boundary tests use actual CuratorVault and IncentiveFacet with unit Registry/converter mocks. They cover direct implementation rejection, both guarded callback branches, paired net output/native debit, and atomic rollback on Registry or transfer failure. All seven passed in V7. Five broader legacy payment suites passed 112 tests, and both local deployment simulations exited zero (`test/CuratorProtocolDeliveryBoundary.t.sol:113-202`).

The custody suite still contains nine tests, including one fuzz property. Two existing tests now check the returned withdrawal ID against permanent ledger facts and fund a legitimate one-shot callback that must fail with the exact reentrancy error. These strengthened assertions passed in V7 (`test/KeeperReserveCustody.t.sol:214-219,460-496`).

## Integration limits and UI

The first pre-refactor native attempt compiled over-limit runtimes for vault, incentive facet and both factories. Its partial first root was 7 PASS/2 FAIL and the full run was unaccepted. Retained old-source diagnostic v3 reproduced both withdrawal failures. Parent trace review confirmed zero elapsed time after the second requests in both cases, without establishing a compiler-level cause.

Main native v2 terminated exit 2, classification inconclusive. Its custody root passed nine tests, including 10,000 property runs. The factory root passed 32 tests and failed two. These partial results do not constitute overall acceptance. RESULT SHA-256 is `906f5ded701b7d61c9d09b58f3fded755268915cf111bce5658453a309fd8b2b` at `/private/tmp/carry-keeper-reserve-custody-native-20261030-v2/execution/RESULT.json`.

Failed-v2 raw observations measured CuratorVault runtime at 24,672 bytes, exceeding EIP-170 by 96 bytes. The other seven measured runtimes were under the limit. These are historical failed-build observations, not sizes of the latest source. Exact sizes and artifact hashes remain in `/private/tmp/carry-keeper-reserve-custody-native-20261030-v2/PARENT_RAW_SIZE_OBSERVATIONS.json`.

Historical v3 passed all 86 tests and its deployment/conformance phase, but overall acceptance failed at CuratorVault 24,656 bytes, 80 over EIP-170. V4, v5 and v6 stopped at raw-size preflight with CuratorVault respectively 24,690, 24,647 and 24,684 bytes, over by 114, 71 and 108. None of those three reached behavior tests or deployment. Their receipts remain under `/private/tmp/carry-keeper-reserve-custody-native-20261030-v{3,4,5,6}/execution/RESULT.json`.

These are historical measurements of earlier frozen sources. They are retained as failed attempts, not current V7 outcomes.

### Current scoped evidence (2026-10-31)

Current proof is split across two terminal runs on the final staged source. The original combined job reached its deadline at 600.158 seconds and remains **INCONCLUSIVE**, receipt SHA-256 `cb169328a1dc73bc8a6f4f62ba1c2640c99294fb1bbda0f0168fae25bd028575`. Its 205 tests across exactly 11 roots passed, independently checked in `/private/tmp/carry-keeper-combined-final-native-20261031/PARENT_205_COMPONENT_VERIFICATION.json`; unfinished phases are not promoted to passes. The first deployment continuation failed bootstrap before any native phase (five cache paths where two were expected), and remains a failed attempt.

Clean V2 continuation `/private/tmp/carry-keeper-deploy-size-continuation-20261031-v2/execution/RESULT.json` exited 0 (terminal session 81620, 250.877911 seconds), SHA-256 `9ac000882de48ba69a3d32cc7638112ce905b62d2639695dc2f9623911fc0761`. It reused the verified 205-test component and ran **zero new tests**. `/private/tmp/carry-keeper-deploy-size-continuation-20261031-v2/PARENT_FINAL_SOURCE_VERIFICATION.json` verifies 214 current/snapshot compiler-input hashes, 692 original evidence hashes, 371 fresh outputs, eight phase logs and absence of four owned process groups. Outputs were freshly built without copying artifacts/cache; effective configuration stayed unchanged. Frozen input SHA-256 is `97424fff5e6bacc4d805d54a70f1ef1aa3668c602608160315174b83d95caff5`; tested full-HEAD diff SHA-256 is `d09935ef1b523d87747f32dc1e2a4644c499485995188f3b5489c233c9c870c4`, before this documentation finalization.

| Check | Current result and scope |
|---|---|
| Native selected tests | Final combined component: 205 PASS across 11 suites/roots (93 main + 112 legacy). Overall original job remains deadline-INCONCLUSIVE; clean continuation ran zero new tests. |
| Fuzz | Custody property 10,000 runs; ten other properties 256 runs each; seed `0x5c3`. |
| Local deployment simulation | `DeployFullSystem` and `DeployLiquidationCore` each exit 0. No broadcast/deployment claim. |
| Affected runtime and static initcode | Eight runtimes and seven static argument-inclusive initcode checks pass. CuratorVault runtime is 24,192 bytes, 384 below EIP-170. |
| Dynamic CuratorVault construction | Source guard, successful tested factory creates and oversized-input rejection are covered. No universal numeric argument-inclusive constructor bound is claimed. |
| Selector compatibility | Source-only selector check exits 0. Six focused compiled interface/target pairs pass; delivery selector `834d39eb` has no public vault collision. This is not the full repository compiled selector gate. |
| Historical guard detector control | Isolated baseline 1 PASS, comparison 1 intended failure; production guard remains. This is one detector confidence control, not a mutation campaign or percentage. |
| Dormant boundary | Current precommit rerun exits 1: unchanged seven activation edges, unwaived. Raw report `/private/tmp/carry-keeper-final-dormant.stdout`, SHA-256 `aa6a13aef33ad032618ebef1459d0caa4e8d23c7f50f07462d57b01f245e9e1e`. Manual production custody is wired; broader activation remains unfinished. |
| Rust drift | Current default master-target precommit run exits 1: 372 diagnostics = 359 identical missing-reference diagnostics + 13 history-selected metadata DRIFT lines, all unwaived. Raw report `/private/tmp/carry-keeper-final-drift.stdout`, SHA-256 `08a5c18ec750f5cc7dcbac8afa533fd2a6b8cc9047538fa0f70050b1c37c5a0d`. |

The current default drift run uses `bash specs/scripts/check_drift.sh` without an override, at precommit HEAD `e7bb09974b925da7c331f2877098dbf6c7f93db9`. Effective base is `origin/master` (`70f965e4092a29b0959c4ceec0370ca032484f83`), merge-base `3203e8f5be0624ffc0cb6ec943c5096f4afc7a9d`. Its history selection ignores staged changes. Independent triage found the same 359 missing-reference diagnostics plus 13 metadata lines selected from that history; no new Keeper code/documentation regression was identified. Parser backtick mismatches and other stale source pins remain unwaived. The earlier 359-only report, SHA-256 `9e0d53d00a0366d8f55f458320bd0da5b01522f4f26217e38e199f3e0d366e98`, is historical evidence only: its command/effective base is unproven. The 372 count is a precommit observation and must be rechecked after committing if history-selected metadata changes. No base override or parser repair is applied. Source-only selectors still exit 0; the 205-test component, both fresh simulations and size checks remain unchanged.

Historical pre-final-source evidence only: V7 main receipt `/private/tmp/carry-keeper-reserve-custody-native-20261030-v7/execution/RESULT.json`, SHA-256 `ebe52763c544aea56882c06af1ac42ba08ce922f48c3d03b4cc2a379a9a9d663`. Legacy receipt: `/private/tmp/carry-protocol-delivery-legacy-native-20261030/execution/RESULT.json`, SHA-256 `4274b15788ba4afdb7ed75e4513a033877c95e35808a9a85d0823700a4f3053f`. Guard-control receipt: `/private/tmp/carry-keeper-guard-detector-control-20261030-v3/execution/RESULT.json`, SHA-256 `437e917ee3978302fad0ddcfae885ca0269b9cca4ca85044afbbd96b16be1230`.

The six older gas targets were not remeasured and their retained results are unchanged. No full repository CI, formal verification, new coverage, mutation percentage, redemption gas, full Carry/Stage-5 completion or deployment/broadcast result follows from these selected checks.

The existing reserve ledger still holds no tokens. Its budget/keeper-debit facts remain accounting primitives. No public vault work-budget locking, spending or keeper payout endpoint is exposed by these four wrappers. Physical manual funding does not authenticate productive work or activate automatic Keep (`contracts/vaults/CuratorVault.sol:1127-1172`; `contracts/vaults/KeeperExecutionReserveLedger.sol:configureReserve,lockBudget,debitExecution`).

Full fee routing still requires a real authenticated source/liability coordinator. Aggregate historical gain is insufficient. Existing earned/funded curator and affiliate claims are not redirected by manual custody. No source allowance, points boost, historical recovery/payout, R46/floor policy or full Stage-5 activation follows from this feature. Existing K2 work-root no-custody rows remain about that ledger, not this escrow.

UI must show the canonical paired reserve token and native decimals even for CDT-asset vaults. Label sponsorship as a gift to the active tenure without a sponsor claim. Show the fourteen-day notice, half-open two-day execution window, execution-time revaluation, locks and floor. Keep former/returning tenures separate. Explain that direct token sends earn no credit and direct users to the funding entrypoint. Promise no automatic Keep, fee routing, points boost or recovery at this stage.
