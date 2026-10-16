# CS-3 Carry: current one-child redemption gas attribution

Evidence recorded 2026-10-15 against source `9c5fa0c33500abc6b6ac21ab898e76644519b73c`.
This note records a measurement, with no production change or optimization approved.

## Result and scope

The unchanged `test_Gas_HealthyOneRealOwnerlessChild` compiled successfully and ran alone:
**0 passed, 1 failed**. Its measured redemption cost remained **1,344,544 gas ≥ 525,000**
(the whole-test gas was 1,412,604). See `/private/tmp/carry-current-one-child-attribution.log:2-3,269-270,1648-1654`.
The existing ceiling is `test/CarryRedemptionGasHarness.t.sol:609`; the test entry is `:965`.

This is one cold fixture using the real Registry, RateIndex, CuratorVault and ownerless children.
Exposure retirement is called by **test `CarryGasDrawSeam`, not the real Transmuter**
(`test/CarryRedemptionGasHarness.t.sol:99,188`; trace `:1562`). These numbers are neither a
universal lower bound nor exact mainnet gas. All checks, reserves, caps, thresholds and history
remain intact; this report changes no source or fixture.

## Disjoint inclusive frames

All trace line numbers below refer to `/private/tmp/carry-current-one-child-attribution.log`.
These three frames are disjoint; each reported cost includes its own descendants.

| Frame | Gas | Trace line |
|---|---:|---:|
| `CuratorRegistry.checkpointVaultRate` | 440,219 | 1284 |
| `CuratorVault.serveRedemption` | 496,578 | 1345 |
| Test `CarryGasDrawSeam.recordVaultRedemption` | 191,229 | 1562 |

The predeclared diagnostic holds for this trace: checkpoint plus retirement is
**440,219 + 191,229 = 631,448**, already **106,448 above 525,000**, excluding the disjoint
service frame. This does not establish that either call can be removed or replaced.

| Nested frame (inclusive; do not add to parent totals) | Gas | Trace line |
|---|---:|---:|
| Initial `CuratorRateIndex.syncVault` | 277,468 | 1305 |
| `CuratorRedemptionFacet.measuredWithdraw` | 131,482 | 1390 |
| Carry-ledger clone `recordVenueWithdrawalBatch` | 176,612 | 1520 |
| `CuratorVault.applyRedemptionState` | 87,170 | 1526 |
| Carry-ledger clone `recordExposureCheckpoint` during retirement | 146,343 | 1571 |
| Retirement `CuratorRateIndex.syncVault` | 18,438 | 1587 |

The clone frames include their implementation delegatecalls (`:1521,1572`); counting both
would double count. The withdrawal receipt reports principal recovery and zero realized yield/loss (`:1522-1523`).

## Reproduction and input provenance

The parent ran this Forge payload through its compiler/disk guard wrapper, retaining the expected exit 1:

```bash
forge test --root /private/tmp/carry-current-one-child-attribution --offline -j1 --match-path test/CarryRedemptionGasHarness.t.sol --match-contract CarryRedemptionHealthyGasHarnessTest --match-test test_Gas_HealthyOneRealOwnerlessChild -vvvv
```

The independent root contains 190 production Solidity files matching canonical source and exactly
three unchanged fixture files: `test/CarryRedemptionGasHarness.t.sol`,
`test/DeploymentVault/MockExternalVenue.sol`, and `test/mocks/MockDeploymentVaultProvenance.sol`.
The frozen manifest binds every input; after-run verification confirms production, fixtures,
configuration and 1,231 runtime dependency hashes remained unchanged. All 455 Solidity files
present in canonical libraries match the complete primary runtime; supplemental paths are enumerated.
The runtime resolves `/Users/EBmic/membrane-solidity/lib`, with clean canonical gitlink pins
`forge-std=620536fa5277db4e3fd46772d5cbc1ea0696fb43` and
`openzeppelin-contracts-upgradeable=7bf4727aacdbfaa0f36cbd664654d0c9e1dc52bf`.
OpenZeppelin contracts uses the vendored canonical tree. No dependency substitution was introduced.

The only config delta is `src="src-empty"` instead of `src="contracts"` for the test import closure.
Solc is `0.8.28+commit.7893614a`, viaIR enabled, optimizer 200 runs, EVM Prague.
Independent out/cache copies originated in `/private/tmp/carry-scalar-candidate`; they were not hardlinked.
The parent run rebuilt the affected closure: the original facet artifact is **8,704 creation / 8,638 runtime bytes**,
replacing the copied probe artifact. All ten metadata source keccaks match actual inputs, establishing
original-source linkage; the rejected probe test and its artifact directory were excluded.

| SHA256 evidence | Digest |
|---|---|
| Trace log (`/private/tmp/carry-current-one-child-attribution.log`) | `6e142f6378490ab1d8e5b06ce1a63ba19b71784f3ab4a143136599bb5a513a1c` |
| Frozen input manifest (`/private/tmp/carry-current-one-child-attribution-manifest.json`) | `d0fc2cbc7a274d51d178c44307427fac8764074b3ec439dd68ebd7e7826b5981` |
| After-run verification (`/private/tmp/carry-current-one-child-attribution-after-run.json`) | `cc664ef10e688475552db2d85af799ad3fce9a5e1deb6e9c7a571e287abf6ac0` |
| Regenerated `out/CuratorRedemptionFacet.sol/CuratorRedemptionFacet.json` in the independent root | `7b9b44912eac13c3d5b17f15b5f4ab392548a1930129969cac1c5278415f82cc` |
| Original `contracts/vaults/CuratorRedemptionFacet.sol` | `d56dd5132002f308b71ae3fcd018c9321d8b712d122938df03ad956e7a23fc5a` |
| Unchanged `test/CarryRedemptionGasHarness.t.sol` | `2192bc44167d47026e47ff09951fdde26ae48bf0bd0b7c624164141b84173141` |
| Measurement `foundry.toml` | `5ff25b6ad7d4d11a53cd02ac37a49dda3a0d592b108d8c9e450952d5694b68bd` |

## Next diagnostic only

Inspect the ordered storage writes inside `CuratorCarryLedger.recordExposureCheckpoint`
(`contracts/vaults/CuratorCarryLedger.sol:411`) to attribute its cost. No proposed substitution,
checkpoint bypass, reserve reduction or history change is approved by this measurement.
