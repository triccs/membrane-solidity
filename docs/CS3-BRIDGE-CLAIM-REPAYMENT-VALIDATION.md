# Bridge claim repayment validation — 2026-10-30

The tested T39/R45 claim/refill slice passed 55 selected tests, including 10,000 actual fuzz runs. Activation and full recovery integration remain open.

Tested base: `cd819a791590801745df235bc2bb024d2e85f5df`. Tested tracked diff before this validation note, using full-index SHA-256: `fd275d3190733a50a02b3ec61c175fcad3adfad2cb03cd76e998692e789b6edb`. Untracked Quint SHA-256: `ee36dcb0042300e57e08c7245a17c7f46f923c9f5c5cbd1f6abd9e2e2f70c5b5`.

## Tested behavior

Explicit Escrow `BRIDGE_REFILL` and `CLAIM_REPAYMENT` routes separate gifts from historical claim funding. Claim repayment requires exact receipt, caps funding at remaining deficit, refunds only excess, and preserves FIFO journal/deficit coherence with segregated historical custody. It creates no new shares, `bridgeAvailable` credit or current-owner windfall. Successful zero-due calls consume their operation IDs. Reverted transactions can retry the same ID. No historical payout behavior is claimed.

## Native evidence

v3 RESULT: `/private/tmp/carry-bridge-parent-native-20261030-v3/execution/RESULT.json`, SHA-256 `789e09e5a081873d227024fda1a5c0d85f23229bba1b7638e8803fdc7cbe641d`. Native exit was 0 with 55 PASS, zero failures/skips: sixteen BO1/claim tests including 10,000 actual fuzz runs, plus 39 Escrow tests. Normal configuration and dynamic linking were bound. Actual Escrow runtime measured 18,735 bytes. Unit/fuzz gas observations are not lender gas benchmarks.

`/private/tmp/carry-bridge-parent-native-20261030-v3/PARENT_POST_EXECUTION_REVIEW.json` records independent root reparsing, all phase-log hashes, 162 native snapshot files, 95 compiler inputs, executor identity and four currently absent phase groups. Frozen identity SHA-256 is `8f601828d21f9d928264ab43982c55298a3c8b33328bf876287caad681be5e3d`. Seven pure controls passed in `/private/tmp/carry-claim-parent-v3-controls-3aa7afwk.log`.

v1 refused before Forge because Git abbreviated object headers changed from eight to nine characters. Source leaves were unchanged. `/private/tmp/carry-claim-fingerprint-diagnostic-yy57kla3/DIAGNOSTIC.json` preserves the cause. v2/v3 use full-index fingerprints and width regressions. Earlier v2 passed 54/54 before adding the property, with RESULT SHA-256 `b5ca321f16f61a9ac87a2f4a587b1cf6fcadbbd2f02f3109505ed9a8d6dc0cae`.

## Reproducible commands and environment

Actual native argv is retained in `phases[].command` of `/private/tmp/carry-bridge-parent-native-20261030-v3/execution/RESULT.json`. The following commands normalize executable paths and the execution directory only. `SOLC_0_8_28` denotes the pinned compiler executable, and `EXECUTION` denotes that receipt's execution directory.

Tools were Forge 1.5.1 commit `b0a9dd9` and solc 0.8.28. Effective configuration used optimizer enabled with 200 runs, `via_ir=true`, dynamic test linking enabled and one job. The first root explicitly requested 10,000 fuzz runs with seed `0x5c3`. The second used its exact normal defaults, with neither fuzz override added. Pre/post `forge config --json` observations from `EXECUTION/project` authenticate the retained effective configuration.

```sh
forge config --json
forge test --root EXECUTION/project --use SOLC_0_8_28 --offline -j 1 --fuzz-runs 10000 --fuzz-seed 0x5c3 --match-path test/CuratorBridgeRecoveryBO1.t.sol -vv --out EXECUTION/native-out --cache-path EXECUTION/native-cache
forge test --root EXECUTION/project --use SOLC_0_8_28 --offline -j 1 --match-path test/CuratorBondEscrow.t.sol -vv --out EXECUTION/native-out --cache-path EXECUTION/native-cache
forge config --json
```

Exact Quint argv from `/private/tmp/carry-claim-parent-quint-fqx8klqp/RESULTS.json`, run from the tested source worktree:

```sh
/opt/homebrew/bin/quint --version
/opt/homebrew/bin/quint typecheck specs/quint/solidity_lift/bridge_claim_custody.qnt
/opt/homebrew/bin/quint test specs/quint/solidity_lift/bridge_claim_custody.qnt
/opt/homebrew/bin/quint run specs/quint/solidity_lift/bridge_claim_custody.qnt --invariant=safety --max-steps=20 --max-samples=300 --seed=20261030
```

Resource observations are sampled, not OS hard bounds. Neither successful selected tests nor bounded model runs establish continuous containment or full-system correctness.

## Model and boundary checks

Parent ran Quint 0.32 typecheck and thirteen deterministic scenario tests. A separate random run checked 300 samples of twenty steps at seed `20261030`. Evidence: `/private/tmp/carry-claim-parent-quint-fqx8klqp/RESULTS.json`. The model covers Claim/Refill with two seeded lots, two escrows/callers and abstract token/share deltas. It establishes no live withdrawal, payout, R46, uint256, L6 equivalence or Apalache result.

A private copy omitted one pull-receipt guard. Twelve scenarios passed and one failed with expected QNT508. `/private/tmp/carry-claim-parent-quint-negative-v4db7dfj/PARENT_REVIEW.json` verifies that result. The first wrapper wrongly expected `1 failing` rather than `1 failed`. Its assertion failure remains preserved, without rewriting the actual model outcome.

Source-only selector classification exited 0. Actual v3 ABI pair `/private/tmp/carry-claim-v3-selector-pair-h1gx_far.json` reports 55 interface and 57 implementation selectors, with `missing: {}`. The full selector map has not run. Candidate/base drift both exit 1 with byte-identical logs, SHA-256 `9e0d53d00a0366d8f55f458320bd0da5b01522f4f26217e38e199f3e0d366e98`. Documented R44 contributes 359 missing-Rust diagnostics and prevents Solidity Part 2. No source gate is waived.

The dormant-boundary gate intentionally remains exit 1 on the new call. Shared registry pins `82d6ba69` and app `27753ea1` exclude Escrow/RecoveryLedger. Nearby CuratorVault bridge state remains ASSUMED. No global repin or mirror promotion follows. The claim/refill coding slice is tested, while activation and atomic recovery integration remain open. R46, historical payout/spending, residue floors and fragmentation remain unimplemented. E1 exit/API composition and pooled borrower entitlement remain separate engineering/policy boundaries. Stage 6 is inactive and six gas targets remain red.

## UI contract for later activation

Show explicit route choice and gross/funded/excess amounts in native paired-asset decimals. Refresh remaining-deficit and FIFO-page quotes before submission. Reject replay of successful IDs and permit same-ID retry after a reverted transaction. Do not promise historical payout or restored liquidity before R46 and activation are accepted.
