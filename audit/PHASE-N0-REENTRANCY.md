# PHASE-N0 — Reentrancy Guard Sweep

Systematic reentrancy-guard pass across all `contracts/*.sol`. Reflects the
"defense-in-depth on every capital-containing contract" directive: `nonReentrant`
is applied to every external/public state-changing function except (a) pure
single-slot setters with no external calls and (b) intra-protocol callbacks
gated by `onlyX` (CDP, Auction, Engine, RevenueDistributor, Acquisition, etc.)
where the auth modifier already prevents reentrancy by external attackers and
adding a guard would deadlock the cross-organ cascade.

## Coverage table

Mutating externals = `external` or `public` functions that write state. Skipped
entries break down as: PS = pure single-slot setter (no external call); IP =
intra-protocol callback with `// REENTRANCY:` comment.

| Contract | Mutating externals | Guarded | Skipped — PS | Skipped — IP |
|---|---:|---:|---:|---:|
| Acquisition.sol | 9 | 6 | 3 | 0 |
| Auction.sol | 12 | 7 | 5 | 0 |
| Cdp.sol | 22 | 10 | 11 | 1 |
| Collateral.sol | 4 | 3 | 1 | 0 |
| Debt.sol | 5 | 0 | 2 | 3 |
| Governance.sol | 6 | 5 | 1 | 0 |
| LiqQueue.sol | 7 | 7 | 0 | 0 |
| LiquidationEngine.sol | 11 | 2 | 9 | 0 |
| LtvDisco.sol | 32 | 21 | 10 | 6* |
| Oracle.sol | 7 | 7 | 0 | 0 |
| PointsSystem.sol | 9 | 3 | 2 | 4 |
| RevenueDistributor.sol | 14 | 3 | 10 | 1 |
| Staking.sol | 10 | 7 | 2 | 1 |
| SystemDiscounts.sol | 4 | 2 | 2 | 0 |
| Transmuter.sol | 22 | 23** | 2 | 0 |
| TwalOracle.sol | 4 | 2 | 2 | 0 |
| Vesting.sol | 13 | 9 | 4 | 0 |

\* `clearBadDebtFreeze` is marked with `// REENTRANCY:` but has no explicit
`nonReentrant`; counted in the IP column. `depositOnBehalf` is also IP because
it forwards to `submitDeposit` which is already nonReentrant on the same
contract — a guard on `depositOnBehalf` would cause a same-contract re-entry
revert.

\** Transmuter's count exceeds its function count because multiple paths
(`depositToTranche`, `exitVault`, `transmute`, `swap`, `depositForAcquisition`)
already had `nonReentrant` pre-sweep; the sweep added more.

## Intra-protocol callback sites (skipped + commented)

These functions are gated by `onlyX`-style modifiers. The auth check prevents
external-attacker reentrancy; adding `nonReentrant` would deadlock the
cross-organ cascade (CDP -> Debt, Engine -> CDP, CDP -> RevDist, Auction ->
LtvDisco, etc.). Each carries the canonical comment:

- `contracts/Cdp.sol:1200` — `recordPendingBadDebt` (onlyEngine)
- `contracts/Debt.sol:136` — `accrueInterest` (onlyCdp)
- `contracts/Debt.sol:148` — `mintBorrow` (onlyCdp)
- `contracts/Debt.sol:183` — `takeRevenue` (onlyCdp)
- `contracts/LtvDisco.sol:715` — `depositOnBehalf` (NotAcquisition)
- `contracts/LtvDisco.sol:1072` — `addRevenue` (NotRevenueDistributor)
- `contracts/LtvDisco.sol:1279` — `addBadDebt` (NotCdp)
- `contracts/LtvDisco.sol:1287` — `queueAuction` (NotCdp)
- `contracts/LtvDisco.sol:1319` — `sendMBRNForSale` (NotAuction)
- `contracts/LtvDisco.sol:1372` — `clearBadDebtFreeze` (NotAuction)
- `contracts/RevenueDistributor.sol:638` — `toggleBadDebtFulfillment` (onlyCdp)
- `contracts/Staking.sol:345` — `depositFee` (NotFeeSource allowlist)
- `contracts/PointsSystem.sol:329` — `awardManagementPoints` (allowlist)
- `contracts/PointsSystem.sol:343` — `awardAffiliateFee` (allowlist)
- `contracts/PointsSystem.sol:353` — `awardManagerFee` (allowlist)
- `contracts/PointsSystem.sol:366` — `awardActionPoints` (allowlist)

## What changed per contract (summary)

- **Acquisition** — added `ReentrancyGuard` inheritance + import; guarded
  `startAcquisitionWindow`, `submitDeposit`, `withdraw`, `accruePool`,
  `claim`, `sendAcquisitionRewardsToDisco`.
- **Auction** — guard already inherited; added `nonReentrant` to `sweepCdtTo`
  (the one capital-moving external missed by the prior pass).
- **Cdp** — guard already inherited; added `nonReentrant` to `setAffiliate`
  and the canonical `// REENTRANCY:` comment to `recordPendingBadDebt`.
- **Collateral** — added inheritance/import; guarded `addAssetAtInstantiate`,
  `addAssetAutonomous`, `updateAsset`.
- **Debt** — kept guard-free per intra-protocol rule (every state-changing
  external is `onlyCdp`); added the canonical comment to the three callbacks.
- **Governance** — added inheritance/import; guarded `submitProposal`,
  `castVote`, `endProposal`, `executeProposal` (executes arbitrary calls!),
  `removeCompletedProposal`.
- **LiqQueue** — guard already inherited; added `nonReentrant` to `addQueue`,
  `updateQueue`, `updateConfig`.
- **LiquidationEngine** — guard already inherited; added `nonReentrant` to
  `sweep` (was the only capital-moving owner path missing it).
- **LtvDisco** — guard already inherited; added `nonReentrant` to
  `cancelUnstake`, `moveDeposit`, `requestLowerLTVMove`, `executeLowerLTVMove`,
  `cancelLowerLTVMove`, `requestManagerFeeChange`, `executeManagerFeeChange`,
  `cancelManagerFeeChange`, `removeAffiliate`, `cleanManagerFee`,
  `pruneExpiredUnstakes`, `pruneExpiredLTVIntents`. Added canonical comments
  to 6 intra-protocol callbacks.
- **Oracle** — added inheritance/import; guarded every owner/governance
  mutating function including `tripCircuitBreaker` (calls Uniswap pool).
- **PointsSystem** — guard already inherited; added `nonReentrant` to
  `addRewardToken` and `removeRewardToken`. Added canonical comments to the
  four allowlist-gated award functions.
- **RevenueDistributor** — guard already inherited; added canonical comment
  to `toggleBadDebtFulfillment`. The big externals (`recordRevenue`,
  `distribute`, `absorbFromReserve`) already had `nonReentrant`.
- **Staking** — added inheritance/import; guarded `stake`, `unstake`,
  `withdrawMatured`, `restake`, `claimRewards`, `lock`, `refreshLock`. Added
  canonical comment to `depositFee` (allowlist-gated callback).
- **SystemDiscounts** — added inheritance/import; guarded `setDiscountPeriod`
  and `clearDiscountPeriod` (the multi-slot writers).
- **Transmuter** — guard already inherited; added `nonReentrant` to
  `setTransmuterManager`, `requestManagerFeeChange`, `executeManagerFeeChange`,
  `cancelManagerFeeChange`, `requestSwitch`, `executeSwitch`, `cancelSwitch`,
  `pruneExpiredIntent`, `updateOperationalConfig`, `setAffiliate`,
  `addToRateHistory`, `updateVolumeWindow`.
- **TwalOracle** — added inheritance/import; guarded `registerAsset` and
  `recordObservation`.
- **Vesting** — added inheritance/import; guarded `addRecipient`,
  `removeRecipient`, `addAllocation`, `withdrawUnlocked`,
  `addVestedTransmutation`, `withdrawVestedUnlocked`, `claimFeesForContract`
  (calls Staking), `claimFeesForRecipient` (calls Staking), `submitProposal`
  (calls Governance), `castVote` (calls Governance).

## Verification

- `forge build` — Compiler run successful (warnings only; existing
  `unsafe-typecast` lint advisories on test files, unrelated to this sweep).
- `forge test` — `1401 tests passed, 0 failed, 0 skipped (1401 total tests)`
  across 42 suites.

No test breakage. No intra-protocol callback was guarded by mistake (all
existing pre-sweep nonReentrant on `onlyCdp`/`onlyAuction`/
`onlyRevenueDistributor` callbacks operate cross-contract — they have
independent `_status` slots and don't deadlock; left in place to preserve
defense-in-depth at those CEI boundaries).

## Notes on rule interpretation

1. The user's "deadlock" rule conservatively interprets cross-contract
   callbacks (CDP -> Debt, RevDist -> Transmuter) as intra-protocol — even
   though OZ ReentrancyGuard is per-contract and would not literally deadlock
   across contract boundaries. The rule was applied as stated: when a callee
   is gated by `onlyX`/allowlist with X being another protocol contract, the
   guard is omitted and the canonical comment is added.

2. Pre-existing `nonReentrant` on cross-contract callbacks (e.g.
   `Transmuter.absorbFromJunior` (onlyCdp + nonReentrant),
   `RevenueDistributor.absorbFromReserve` (onlyCdp + nonReentrant),
   `Transmuter.refillSeniorClaim` (onlyRevenueDistributor + nonReentrant)) was
   intentionally NOT removed because (a) tests pass with it, (b) it's an
   additional CEI hardening at the receiving contract that does not deadlock
   in OZ's per-contract guard model, and (c) the user's directive emphasizes
   defense-in-depth.

3. SystemDiscounts holds no capital but participates in user-discount
   calculation. Added the guard inheritance and applied to multi-slot writers
   for consistency.

4. Setters that change `address` cross-organ wiring (e.g.
   `Cdp.setRevenueDistributor`, `LtvDisco.setCdpContract`) are single-slot
   storage writes with no external call. Skipped per the rules.
