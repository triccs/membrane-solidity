# W3 curator/redemption money-path mutation campaign

**Date:** 2026-07-22
**Method:** targeted, hand-picked semantic mutants on the load-bearing money-path
functions ONLY (not whole contracts) — the `scripts/targeted-mut-*.sh` model
(in-place mutate → run the relevant suite → restore). Runner:
`scripts/targeted-mut-w3.sh`.
**Kill criterion:** a mutant is KILLED iff the target's test suite goes RED.
**Suites used:** `test/RedemptionEngine*.t.sol` (unit + the new real-vault
integration), `test/CuratorRegistry.t.sol`, `test/CuratorVault.t.sol`. Forks
excluded (`OracleAdaptersTest|DeploymentVaultL0ConformanceTest|RouteHealthTest`).

## Result

| Target (functions) | Mutants | Killed | Kill rate |
|---|---|---|---|
| `RedemptionEngine._walk` + `cancelClaim` + `_assertSolvent` | 12 | 12 | **100%** |
| `CuratorRegistry._refreshAvoidanceRate` + `slash` | 9 | 9 | **100%** |
| `CuratorVault.serveRedemption` + `_checkHeldLedgers` | 6 | 6 | **100%** |
| **Total** | **27** | **27** | **100%** |

One survivor was found on the first pass (`CV06`, below); it revealed a real
test-coverage gap, which was closed with a new kill-test (no production code was
weakened). After that, the campaign is clean at 27/27.

## Mutants (all KILLED)

### RedemptionEngine (`contracts/RedemptionEngine.sol`)

| ID | Mutation | Path exercised | Killed by (representative) |
|---|---|---|---|
| RE01 | `remaining -= got;` → `remaining -= take;` (**G2 leak**) | `_walk` accounting | `test_Redeem_PartialOpensClaim`, integration `…UnderServe…` |
| RE02 | `bucketNeed * aums[i]` → `bucketNeed + aums[i]` | pro-rata (HP-25) | `test_Redeem_ProRataWithinBucket` |
| RE03 | `… / totalAum` → `… * totalAum` | pro-rata | `test_Redeem_ProRataWithinBucket` |
| RE04 | `share < aums[i]` → `share > aums[i]` | AUM cap | pro-rata / claim tests |
| RE05 | `if (take > remaining)` → `if (take < remaining)` | remaining cap | claim/served tests |
| RE06 | `if (got < take)` → `if (got > take)` (slash cond.) | slash-on-shortfall | `test_Redeem_SlashesUnderServingVault` |
| RE07 | `slash(vault, take - got)` → `slash(vault, got)` | slash amount | `test_Redeem_SlashesUnderServingVault` |
| RE08 | `b <= hi` → `b < hi` | walk upper bound | `test_Redeem_WalksAscendingLowestFirst` |
| RE09 | `maxVaults < MAX_WALK` → `maxVaults > MAX_WALK` | walk cap | `test_Redeem_MaxVaultsBounds` |
| RE10 | `if (!redemptionExposed)` → `if (redemptionExposed)` | exposed skip | `test_Redeem_SkipsNonExposedCdtVault` |
| RE11 | `claimedCdt -= refunded;` → `+=` | cancelClaim ledger | `test_CancelClaim_ReturnsCdtToLender` (solvency guard) |
| RE12 | `if (held < claimedCdt)` → `if (held > claimedCdt)` | `_assertSolvent` | `test_Guard_TripsOnEngineDrain` |

### CuratorRegistry (`contracts/CuratorRegistry.sol`)

| ID | Mutation | Path exercised | Killed by (representative) |
|---|---|---|---|
| CR01 | `… / 10_000` → `… * 10_000` (de-minimis scale) | 3% floor (G4) | `test_Avoidance_DeMinimisFloor_*` |
| CR02 | `aum < minAum` → `aum > minAum` | dust filter | `test_Avoidance_DeMinimisFloor_BlocksDustBelow3pct` |
| CR03 | `aum == 0 \|\| aum < minAum` → `… && …` | dust filter | `test_Avoidance_DeMinimisFloor_*` |
| CR04 | `if (!redemptionExposed[v])` → `if (redemptionExposed[v])` | CDT-vault exclusion (HP-35) | `test_Avoidance_CdtVaultExcludedFromWeighting` |
| CR05 | `realizedRate(v) * aum` → `realizedRate(v) + aum` | AUM-weighting | `test_Avoidance_LowestBucketAumWeighted` |
| CR06 | `weightedNumerator / totalAum` → `… * totalAum` | avoidance value | `test_Avoidance_LowestBucketAumWeighted` |
| CR07 | `bond / SLASH_DIVISOR` → `bond * SLASH_DIVISOR` | 10% slash cap (HP-8) | `test_Slash_CapsAtTenPercentOfBond` |
| CR08 | `failedAmount > cap` → `failedAmount < cap` | slash cap select | `test_Slash_CapsAtTenPercentOfBond` |
| CR09 | `bondOf[vault] = bond - slashed` → `bond + slashed` | bond debit | `test_Slash_*` / bond-conservation invariant |

### CuratorVault (`contracts/vaults/CuratorVault.sol`)

| ID | Mutation | Path exercised | Killed by (representative) |
|---|---|---|---|
| CV01 | `usdcServed < cdtIn` → `usdcServed > cdtIn` (**G2 cdtKeep**) | serveRedemption sizing | `test_ServeRedemptionPartialFillAndBufferCredit` |
| CV02 | `if (asset() == usdc)` → `if (asset() != usdc)` | USDC-serve branch | serve tests |
| CV03 | `usdcRequested < idleLedger` → `usdcRequested > idleLedger` | serve amount | serve tests |
| CV04 | `cdtBufferLedger += cdtKeep` → `-=` | buffer credit (HP-3) | `test_ServeRedemptionPartialFillAndBufferCredit` |
| CV05 | `if (cdtHeld < cdtBufferLedger)` → `>` | `_checkHeldLedgers` (CDT) | `test_Guard_TripsOnCdtBufferDrain` |
| CV06 | `if (assetHeld < idleLedger)` → `>` | `_checkHeldLedgers` (asset) | **`test_Guard_TripsOnIdleAssetDrain` (new)** |

## Survivor triage

**CV06 — `_checkHeldLedgers` asset-side ROR (`<` → `>`).** SURVIVED on the first
pass. Root cause: a genuine coverage gap, not an equivalent mutant. The CDT-side
tripwire had a dedicated trip test (`test_Guard_TripsOnCdtBufferDrain`, which
killed CV05), but the symmetric deposit-asset (`idleLedger`) tripwire had no test
that drives the violating state (`assetHeld < idleLedger`), so neither the `<`
nor the `>` form ever fired in the green suite.

**Fix (test only — no production change):** added
`test_Guard_TripsOnIdleAssetDrain` to `test/CuratorVault.t.sol`, mirroring the
CDT test: it sets an empty supply queue so a deposit stays as idle asset, drains
the vault's USDC below `idleLedger` with `deal`, and asserts the next money path
reverts `HeldLedgerMismatch`. Re-running the mutant with this test present ⇒
KILLED. This hardens a real exploit tripwire the suite previously left unverified.

No mutant revealed a production bug; every kill is against real, correct
behavior, and the one survivor was closed by adding coverage (not by weakening a
test or the guard).

## Reproduce

```
export PATH=$HOME/.foundry/bin:$PATH
bash scripts/targeted-mut-w3.sh      # prints KILLED/SURVIVED per mutant; ~6 min
```
