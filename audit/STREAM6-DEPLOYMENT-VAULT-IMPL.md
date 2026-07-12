# STREAM 6 — DeploymentVault reference implementation (§11.8)

**Scope:** the venue side of the deployment-vault system. Stream 4 shipped
the CDP/LE machinery (`IDeployableVenue`, Step 1.5 recall, bans); Stream 6
ships the vaults themselves: EIP-4626 (USDC or CDT) → one external yield
venue, unwound on demand by the LiquidationEngine.

**Canonical spec:** `specs/AUTONOMOUS_COLLATERAL.md` §11.8.
**Quint:** `specs/quint/solidity_lift/deployment_vault.qnt` (typechecks;
`safety` passes 3000 traces × 50 steps randomized run).
**Prerequisite landed in the same stream:** Transmuter P-19 full fix
(composition targeting; escrow-only swap bound) — see the B-2/B-11
DISPOSITION in `M1-Cdp-Transmuter-reaudit.md` and `TRP.port.*` SPEC_MAP rows.

**Layout note (2026-07-02):** the vault family lives in `contracts/vaults/`
— new venue variants accumulate there. Canonical implIds:
`erc4626` (generic 4626 incl. **Yearn V3**), `yearn-v2`, `aave-v3`, `susde`.

## Deliverables (DV-8 .. DV-17)

| ID | What | Where |
|---|---|---|
| DV-8 | `DeploymentVaultBase` — abstract 4626 vault: non-transferable shares, internal ledgers (donation-inert), buffer + refill-on-withdraw, `retrievableCdt`/`repayUserDebt`, yield-intent system, checkpoint ring + APR, two-layer divest, Phase N.1 terminal invariants + rate-assurance | `contracts/vaults/DeploymentVaultBase.sol` |
| DV-9 | Venue variants (hooks only): generic external ERC-4626, Aave V3 (aToken-read model, no `getReserveData`), sUSDe (cooldown ⇒ illiquid + cooldown cranks) | `contracts/vaults/DeploymentVault4626.sol`, `DeploymentVaultAaveV3.sol`, `DeploymentVaultUSDe.sol` |
| DV-10 | Permissionless factory: owner-registered implementations, ERC-1967 proxy per vault, creator-owned, funded conformance probe + permanent dead shares, registry consumed by the router | `contracts/vaults/DeploymentVaultFactory.sol` |
| DV-11 | Delayed-UUPS ownership: announce → 2d → execute, one-shot per announce, `renounceUpgrade()` = permanently immutable | `contracts/lib/UpgradeDelay.sol` |
| DV-12 | Router surface for vault reward-compounding: `onlyCdp` extended to factory-registered vaults (same oracle-floor bound; no fee/price authority added) | `contracts/UniswapV3SellWallRouter.sol` (`vaultFactory`, `setVaultFactory`) |
| DV-13 | L0 boundaries: `IExternalVenue4626` (pinned vs OZ IERC4626 + literal keccak), `IAaveV3PoolMinimal` (supply/withdraw pins), `IStakedUsdeMinimal` (cooldown pins); negative controls per family; FORK_URL-gated fork conformance | `contracts/interfaces/*`, `test/DeploymentVault/L0Conformance.t.sol` |
| DV-14 | Test battery: 88 tests — core/4626 semantics, recall (+ Transmuter conversion vs the REAL Transmuter), intents, 15-cell reentrancy matrix, factory, real-LE e2e (`engine.liquidate` Step 1.5 against the real vault), gas pins | `test/DeploymentVault/*` |
| DV-15 | Invariant fuzz: 5 properties × 256 runs × 50 depth (ledgers-backed, claims-covered, retrievable≤claim, no-value-creation, buffer bounds); handler asserts `repayUserDebt` NEVER reverts for the LE | `test/invariants/DeploymentVaultInvariants.t.sol` |
| DV-16 | L7 targeted mutation: 12/12 KILLED (clamps, delta theft, guard drop, donation pricing, divest window, intent checkpoint, P-19 escrow bound + target floor, upgrade gate, Yearn share-rounding + idle-cap) | `scripts/targeted-mut-deployvault.sh` |
| DV-17 | Yearn V2 variant: share-denominated venue (`pricePerShare` valuation, round-UP share conversion, `_venueLiquid` = yVault idle funds only — strategy-locked funds are valued but not counted liquid), deposit-limit respected upfront + mid-tx-race degrade-to-idle; L0 pins + negative control (`withdraw(uint256,address)` ≠ 4626's 3-arg) + yvUSDC fork probe; 9-test unit suite. Yearn V3 is 4626 → `DeploymentVault4626`. | `contracts/vaults/DeploymentVaultYearnV2.sol`, `contracts/interfaces/IYearnV2VaultMinimal.sol`, `test/DeploymentVault/YearnV2.t.sol` |

## Security posture (decisions of record)

1. **Non-transferable shares** — mint/burn only, `receiver == msg.sender`,
   no approvals. Closes pre-liquidation share-transfer hollowing of
   `retrievableCdt` + every allowance vector. `deployedAmount` staleness is
   harmless (informational, `Cdp.sol:2444`).
2. **`repayUserDebt` is `onlyLiquidationEngine` AND `nonReentrant`** — the
   Phase N.0 onlyX carve-out is inapplicable: the body calls untrusted
   external code, and the LE wraps the call in gas-metered try/catch (a
   guard revert degrades to a ban, never a cascade deadlock). Best-effort,
   revert-free, no DEX swaps ever; Transmuter is the only conversion.
3. **Gas envelopes pinned by test**: `retrievableCdt` < 150k even against
   a gas-griefing venue (`EXT_VIEW_GAS` caps per probe);
   `repayUserDebt` < 500k including a live Transmuter conversion
   (`test_Gas_*` in `test/DeploymentVault/Recall.t.sol`).
4. **Read-only reentrancy** — all liquidity views return conservative
   values (`retrievableCdt` → 0 = the LE's skip path) while the transient
   guard is entered.
5. **Donation inertness** — `totalAssets()` reads internal ledgers, never
   `balanceOf`; inflation attack countered by `_decimalsOffset()=3` + the
   factory's permanent dead-shares seed.
6. **retrievableCdt is conservative by construction** for USDC vaults:
   mirrors the LIVE Transmuter STEP-4 bound + LP floor, haircut at
   `MAX_USAGE_FEE` (over-estimating triggers bans; under-estimating only
   shifts recall to collateral sale). Same-tx consistency with
   `repayUserDebt` is what the LE relies on (verified:
   `test_repay_retrievableConsistentWithDelivery`).
7. **Divest** — owner anytime + permissionless after a 24h persistent
   probe failure; withdrawals + recall NEVER pausable; deposits only.
8. **Intents** — principal is never keeper-touchable (per-user rate
   checkpoint, set-time checkpoint kills pre-intent yield extraction);
   front-running the LE moves at most the user's own yield
   (`test_fulfill_onlyYieldEvenIfKeeperFrontRunsLiquidation`).
9. **Creator-owned upgradeability** — 2-day announce window (withdrawals
   never pausable ⇒ guaranteed exit window), renounce-to-immutable.
   Depositors trust the creator; the protocol core does not.

## Known limitations / follow-ups

- **Reentrancy matrix cells are partially auth-masked**: several inner
  payloads fail on `ReceiverMustBeSender`/allowance before reaching the
  guard. The guard itself is mutation-verified via the view-conservatism
  kill (`withdraw_guard_drop` → `test_matrix_views_conservativeUnderReentrancy`).
- **Ceil-vs-floor burn rounding mutants** at 18-decimals are below unit
  observability; covered directionally by `rateAssured` + invariant fuzz,
  not by a dedicated wei-scale kill test yet.
- **Fork conformance** (`test_ForkConformance_AaveV3AndSUsde`) is
  FORK_URL-gated and must run in CI with an RPC before any variant ships.
- **Aave/USDe variants have no dedicated unit suites yet** (hooks are
  exercised via the 4626 variant + L0 pins); per-venue fork gas benchmarks
  are the onboarding gate for real venues.
- **CDP-side mint-into-venue intents** (Rust `fulfill_intents` parity) —
  deliberately deferred (user decision 2026-07-01).
- **`depositCdt()` entry via Transmuter `cdtIn=true`** — deferred; the
  restriction is peg/LP-exit defense and needs its own analysis.
- **DeployFullSystem.s.sol wiring** (factory + implementations + router
  `setVaultFactory`) — not yet added to the deploy script.
