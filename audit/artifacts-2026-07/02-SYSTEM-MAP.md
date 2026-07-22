# System Map — membrane-solidity (as of 2026-07-05)

A reusable orientation doc for scoping future passes. 22 production contracts + 11 libs, ~27.9k LOC.

## Contract inventory (by cluster, with size + external/public entrypoint count)

### CDP core (the heart — most complex, most reviewed)
| Contract | LOC | ext/pub fns | Role |
|---|---:|---:|---|
| Cdp.sol | 4172 | 28 | Positions, collateral, debt, liquidation entry, bad-debt cascade |
| LtvDisco.sol | 3086 | 59 | Discount-vault staking, oracle-route voting, revenue distribution |
| Debt.sol | 382 | 8 | CDT mint/burn, daily-window quota, interest accrual forwarder |
| Collateral.sol | 411 | 9 | Collateral registry, autonomous onboarding, borrow gating |
| lib/CdpInternal.sol | 811 | – | Position math, solvency (`insolvent`), `satSub` |
| lib/CdpFixedRate.sol | 561 | – | Fixed-rate segment caps + aggregate cap check |

### Liquidation
| LiquidationEngine.sol | 1938 | 16 | Liquidation cascade orchestration, bad-debt sinks |
| LiqQueue.sol | 1387 | 8 | Liquity-style premium-tiered bid queue |
| Auction.sol | 1393 | 27 | Debt/collateral auctions |

### Stablecoin engine
| Transmuter.sol | 2877 | 25 | CDT↔paired PSM swap, tranche vaults, senior-refill escrow |

### Oracle stack
| Oracle.sol | 1076 | 15 | Median-of-routes + legacy 2-tier price resolution, circuit breaker |
| CdtOracle.sol | 195 | 6 | CDT peg price (LP + Chainlink boost) |
| TwalOracle.sol | 356 | 7 | Time-weighted average liquidity oracle |
| CreditPriceController.sol | 250 | 7 | Credit-price rate controller |
| oracle/ChainlinkAdapter.sol | – | – | Chainlink feed reads (boost-only) |
| oracle/UniswapV3Adapter.sol | – | – | UniV3 TWAP reads |
| oracle/DenomResolver.sol | – | – | Denomination→USD (currently unwired) |

### Revenue / staking / rewards
| RevenueDistributor.sol | 1263 | 17 | Revenue split across sinks + founder skim (STEP D-2.5) |
| Staking.sol | 601 | 14 | MBRN staking, per-deposit fee rewards, unbonding |
| Vesting.sol | 828 | 22 | Founder proportional vest (PORT-ONLY) + transmutation schedule |
| FounderRevenue.sol | 96 | 5 | Founder 1% revenue sink (PORT-ONLY) |
| PointsSystem.sol | 603 | 18 | Points accrual |
| SystemDiscounts.sol | 164 | 2 | Discount computation |

### Governance / access / caps / acquisition
| Governance.sol | 611 | 11 | Proposals, voting, timelocked execution (interim Phase-C) |
| CapController.sol | 297 | 4 | Supply-cap TWAP control law (PORT-ONLY) |
| Acquisition.sol | 780 | 19 | Acquisition windows, MBRN emission, disco rewards |
| lib/AccessControl.sol | 271 | – | 2-step owner transfer, one-shot init |
| lib/UpgradeDelay.sol | – | – | Announced-upgrade timelock |

### Vaults / routers / math
| vaults/DeploymentVaultBase.sol | 973 | – | ERC4626 base: idle/venue/CDT-buffer payout |
| vaults/DeploymentVault{4626,AaveV3,YearnV2,USDe}.sol | | | Venue adapters |
| vaults/DeploymentVaultFactory.sol | 210 | – | Clone factory + funded conformance probe |
| UniswapV3SellWallRouter.sol | 288 | 13 | Liquidation sell-wall DEX adapter |
| lib/V3PoolSelector.sol | 627 | – | UniV3 route discovery/ranking, harmonic-mean depth |
| lib/Math.sol | 221 | – | `mulRatio`, div-by-zero-guarded primitives |
| lib/DecimalNormalizer.sol | – | – | Decimal scaling (currently unwired) |
| lib/UsdcCustody.sol | 160 | – | Per-clone USDC custody |

## Cross-organ call graph (trust boundaries — where value crosses contracts)

```
Cdp ──liquidate──> LiquidationEngine ──_step4──> LiqQueue ──> (bidders)
 │                        │
 │                        ├─badDebt──> badDebtSink / transmuterAssign / debtAuction   [M2: no mutex]
 │                        └─sellCollateralViaWall──> UniswapV3SellWallRouter
 │
 ├─_absorbBadDebt──> RevenueDistributor, LtvDisco, TransmuterJunior, TransmuterSenior [H5: no try/catch]
 ├─pullFee/sellCollateralViaWall <──onlyEngine── LiquidationEngine                    [H6: unbounded amount]
 ├─getPrice/isPriceSafe──> Oracle ──routes──> UniV3Adapter/ChainlinkAdapter           [M1/H14]
 └─accrue──> Debt ; peg-debt bump <──accruePool── Acquisition                         [C5/H13]

RevenueDistributor ──STEP D-2.5──> FounderRevenue ; ──sinks──> Transmuter/LtvDisco/Staking
Vesting ──claimFeesFor*──> Staking.claimRewards                                       [C1: pays nothing]
DeploymentVaultFactory ──clone+init──> DeploymentVault* ; ──sellToCdt──> SellWallRouter
```

## Security surface quick-reference

- **Reentrancy guards:** 21 files use `nonReentrant`. Without it (by design, single-trusted-caller):
  CapController, CdtOracle, CreditPriceController, FounderRevenue.
- **Low-level calls:** 1 (`Governance.executeProposal` `target.call(data)` — CEI-ordered, status
  flipped before call).
- **`unchecked` hotspots:** Auction (10), LtvDisco (4), PointsSystem (2), Oracle (2), then
  TwalOracle/Transmuter/LiqQueue/Cdp (1 each). DecimalNormalizer's `unchecked` mul is a latent bug (L9).
- **Mint authority:** `Tokenfactory.mint(mbrn, ...)` reachable from Acquisition (C5), Vesting (C4),
  and role-gated CDT mint in Debt. Audit every mint site for an amount bound + caller gate.
- **Upgrade path:** UpgradeDelay announced-timelock; AccessControl one-shot `initialize` +
  2-step owner transfer + `renounceOwnership`.

## Where the tests don't reach (untested interaction surface)

- **LE ↔ LiqQueue** real interaction (C3): LE tests mock the queue; queue tests pre-size `sentAmount`.
- **Staking payout** (C1/H9): no test asserts token balance moves on `claimRewards`.
- **Bad-debt cascade fault isolation** (H5): no test wires a reverting absorber.
- **Multi-sink bad debt** (M2): no test wires two sinks simultaneously.
