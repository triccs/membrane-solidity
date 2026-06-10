# Membrane port — logic-parity audit (Solidity ↔ Rust source)

5 parallel agents, each comparing a Solidity contract against its Rust source of truth in `/Users/EBmic/membrane-core/contracts/`. Distinct from the prior security audit — this pass catches MISSING logic, not vulnerability patterns.

## Aggregate

| Contract | Critical | Major | Minor | Intentional drift | Report |
|---|---:|---:|---:|---:|---|
| Cdp | 6 | 8 | 5 | – | [Cdp-parity.md](Cdp-parity.md) |
| LtvDisco | 2 | 4 | 6 | 5 | [LtvDisco-parity.md](LtvDisco-parity.md) |
| Transmuter | ≥3 | ≥4 | ≥4 | 4 | [Transmuter-parity.md](Transmuter-parity.md) |
| Auction | 3 | 4 | 4 | 3 | [Auction-parity.md](Auction-parity.md) |
| LiquidationEngine | 4 | 5 | 3 | 2 | [LiquidationEngine-parity.md](LiquidationEngine-parity.md) |
| LiqQueue | 3 | 4 | 5 | 3 | [LiqQueue-parity.md](LiqQueue-parity.md) |
| RevenueDistributor | 1 | 7 | ≥4 | 4 | [RevenueDistributor-parity.md](RevenueDistributor-parity.md) |
| Staking | 0 | 12 | 5 | 3 | [Staking-parity.md](Staking-parity.md) |
| Oracle | 0 | 5 | 7 | 8 | [Oracle-parity.md](Oracle-parity.md) |
| **Total drift** | **≥22** | **≥53** | **≥43** | **32** | **≥150 divergences** |

(`Intentional drift` = port-spec changes documented in BAD_DEBT_WATERFALL.md / AUTONOMOUS_COLLATERAL.md / OQ resolutions. Those are by design.)

## The four catastrophic gaps

These are entire feature sets MISSING from the port. Tests pass because they exercise the implemented surface; the missing surface has no tests to fail.

### 1. `Transmuter.execute_transmute` is not ported

The Transmuter's PRIMARY function — CDT ↔ paired-asset 1:1 swap with `usage_fee`, allowlist gates, deployment-venue tracking, fee distribution to RevDist — has zero Solidity implementation. The downstream surfaces (`addRevenue`, `distributeSwapFees`, rate-history, volume-window, deposit-alignment) are all missing as a consequence.

**Impact**: the protocol's stablecoin-swap engine doesn't exist on EVM. CDT cannot be redeemed for paired collateral through the canonical 1:1 path.

**Source**: `/Users/EBmic/membrane-core/contracts/transmuter/src/contract.rs` (search for `pub fn execute_transmute`).

### 2. CDP per-position interest accrual is unimplemented

`Cdp.sol`'s `accrue()` is a 4-line forwarder to `Debt.accrueInterest`. `RateSegment.rate` is hard-coded to `0` at every `IncreaseDebt` (Cdp.sol:520). `pending_interest` is decremented in repay paths but never incremented. The 1500-line Rust `rates.rs` (AdaptiveCurveIRM, per-asset rate index, credit-price-rate controller, discount application) is **entirely absent**.

**Impact**: borrowers owe zero interest forever. Every solvency check, liquidation trigger, and revenue accrual invariant is broken. Lenders earn nothing.

**Source**: `/Users/EBmic/membrane-core/contracts/cdp/src/rates.rs`.

### 3. RevenueDistributor doesn't route junior or senior tranche credits

`distribute()` computes `juniorPortion` and `seniorPortion - seniorConsumed` but never transfers them to the Transmuter tranche stakers. CDT stays in the RevDist contract permanently (and per security audit R-6, the donation balance is unreachable through any withdrawal path).

**Impact**: tranche stakers earn nothing on epochs without outstanding haircut claims. Reserve accumulates but the senior+junior incentive layer is dead.

**Source**: `/Users/EBmic/membrane-core/contracts/revenue-distributor/src/` (the `distribute` handler routing).

### 4. LtvDisco is missing 7 Rust handlers entirely

`updateDeposit`, `addDepositTokenRevenue`, `setAffiliate`, `cleanManagerFee`, `pruneExpiredUnstakes`, `pruneExpiredLTVIntents`, and the queue-creation pair are absent. `claimRevenueForUser` is drastically simplified — no manager fee, no affiliate split, no compound swap.

**Impact**: deposit lifecycle is incomplete; affiliate accounting is missing on this side too; pruning paths that prevent unbounded queue growth aren't there.

**Source**: `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs`.

## High-impact drift (not "missing" but "wrong")

| Site | Drift | Impact |
|---|---|---|
| `Cdp` repay/accrue | Frozen-basket guard missing | Attacker can mutate debt bookkeeping while basket is paused. |
| `Cdp.liquidate` | 1-hour post-freeze grace period dropped | Free-for-all in the first block after governance unfreeze. |
| `Cdp` withdraw/borrow/liquidate | No `priceSafe` / asset circuit-breaker consult | Tripped oracles don't block borrows. |
| `Cdp._assertCollateralRateAlignment` | Reads `Cdp.pendingRevenue` (field moved to Debt) | Rate-assurance invariant is vacuous — passes trivially. |
| `Cdp` post-deposit | Supply-cap registered but ratio check missing on every action | Caps are decorative. |
| `LtvDisco.submitDeposit` | No ERC4626-style entry scaling | Fresh deposits to a slashed asset get instantly haircut by historical `loss_index`. |
| `LtvDisco.requestUnstake` | `EmissionsVoting.HasAnyVotes` consult missing | Users can unstake while emissions-voting weight is active. |
| `LtvDisco.completeUnstake` | `LiquidationEngine.GetLastLiquidationTimestampForAsset` consult missing | Users can escape post-liquidation bad-debt allocation. |
| `Transmuter.exitVault` | `tranche_entry_covered` (switching-intent) gate not read | Juniors front-run bad-debt events with no 14d delay. |
| `Transmuter` affiliate accounting | `AffiliatePaid(addr, 0)` literal zero; no state, no setter | Affiliate flow broken. |
| `Transmuter.assignBadDebt` | Port ADDS `onlyCdp` auth that Rust lacks | Port FIXES a Rust security bug — backport to Rust. |
| `LiquidationEngine` step 1 | `positionView.positionDebt` is `view` only; Rust mutates | Stale debt → wrong solvency classification → under-liquidation. |
| `LiqQueue._drainSlot` | Deletes `bidIndex` + writes write-only `epochScaleSum`; Rust uses second-portion math at claim time | Bidder funds permanently lost on every slot drain. |
| `Auction.swapForFee` / `startAuction` | No `safeTransferFrom` or `safeTransfer` | Compute-but-no-transfer (already in security audit Class A). |
| `RevenueDistributor` | Junior+senior portions stranded; no read site after compute | (See catastrophic gap #3.) |
| `Staking.stake` | `lastIdx[user][i][denom] = 0` on stake | New stakers earn the full pre-stake accumulator delta on next claim. MEV-exploitable flash-stake. |
| `Oracle.tripCircuitBreaker(observedPrice)` | Permissionless; caller-fabricated price | Free DoS per asset. |
| `Oracle.setFallbackPrice` | Deviation gate vs cached prior with no escape hatch | Post-flash-crash, governance cannot republish in one step. |

## Bug class summary (combined with security audit)

This consolidates the two passes — the security audit's three classes plus the parity audit's discoveries:

### Class A — Compute but no transfer (Translation Rule 1 violation)
8 sites across Cdp, Auction, LiqQueue, LiquidationEngine. Documented + scan rule in `SOLIDITY_PORT_GUIDE.md`.

### Class B — Caller-supplied oracle / time inputs (Translation Rule 2 violation)
3 sites in Cdp (withdraw/increaseDebt/liquidate prices), 1 in LE, 1 in Cdp.accrue (caller-supplied `elapsed`).

### Class C — Write-only state / dead reads
- Switching intents written, never read on exit (Transmuter).
- Senior haircut held written, no withdraw path (RevDist).
- `epochScaleSum` written, no reader (LiqQueue).
- Junior+senior tranche portions computed, never routed (RevDist).
- `Cdp.pendingRevenue` read but never written (after field migration to Debt) — rate-assurance vacuous.

### Class D (NEW) — Entire Rust handlers absent
- `Transmuter.execute_transmute` and downstream swap surface.
- `Cdp.rates.rs` — AdaptiveCurveIRM + per-asset rate index + credit-price controller.
- `LtvDisco`: 7 handlers (deposit lifecycle, pruning, affiliate, manager-fee cleanup).
- `Auction`: arbitrary-collateral path (post-Phase D wiring still pending).
- `Cdp` FREEZE_TIMER and grace-period gate.

### Class E (NEW) — Cross-organ safety queries skipped
- LtvDisco unstake misses EmissionsVoting + LiquidationEngine timestamp checks.
- Cdp misses Oracle.isPriceSafe / asset CB consultation.
- LE step-1 uses view-only debt read instead of mutating accrue.

### Class F (NEW) — Port fixes Rust security bugs (backport candidates)
- `Transmuter.assignBadDebt` adds `onlyCdp` (Rust missing).

## Remediation strategy

The port has the SHAPE correct but the IMPLEMENTATION incomplete. Tests pass because they exercise the implemented surface. Recommended path:

### Phase G — Fill the missing implementations (largest cluster of work)

Spawn agent per Class-D gap:
1. Port `Transmuter.execute_transmute` + downstream swap surface from `/Users/EBmic/membrane-core/contracts/transmuter/src/`. Highest priority — this is the stablecoin's primary function.
2. Port `Cdp.rates.rs` (AdaptiveCurveIRM, per-asset rate index, credit-price controller, discount application).
3. Port the 7 missing LtvDisco handlers.
4. Wire the Auction arbitrary-collateral path (fee auctions' input side).
5. Add CDP `FREEZE_TIMER` and the 1-hour liquidation grace gate.

### Phase H — Class A fixes (compute-but-no-transfer)

Wire `safeTransfer*` / `mint` / `burn` at the 8 confirmed sites. Each fix is 2–5 lines; the existing tests will need updates to account for the actual transfers.

### Phase I — Class B fixes (oracle/time inputs)

Replace caller-supplied params with internal `_resolvePrices()` calling `Oracle.getPrice`. Replace caller-supplied `elapsed` with `block.timestamp - last_accrued`. Update tests to deploy a `MockOracle`.

### Phase J — Class C + E fixes (write-only state + cross-organ queries)

Wire the read side OR remove the write surface. Add the missing EmissionsVoting / LiquidationEngine / Oracle cross-organ queries.

### Phase K — Standalone criticals

Oracle CB permissionlessness, Disco freeze symmetry, LtvDisco ERC4626 entry scaling, Transmuter epoch cursor, PointsSystem redeem zero-amount, Staking lastIdx initialization, switching-intent gate on exitVault, `_drainSlot` rewrite to match Rust's second-portion math, RevDist tranche routing.

### Phase L — Defensive

Add `nonReentrant` on LiqQueue collateral paths and PointsSystem.redeem. Tighten coverage gate from 95/90 → 99/95 after fixes land.

## Estimated wall time

Single engineer:
- Phase G (missing logic): **6–8 weeks**. `execute_transmute` alone is ~3 weeks; AdaptiveCurveIRM another 2; LtvDisco backlog 1–2.
- Phase H+I+J+K combined: **2–3 weeks**.
- Phase L: **1 week**.

Two engineers paired: cut Phase G to 4 weeks; everything else to ~2 weeks. Plus 30% buffer for invariant rediscovery.

The port-plan estimate of "15-18 weeks for one focused engineer" was correct on paper but the parallel-agent execution skipped substantial functionality. Closing the parity gap is most of the remaining work.

## Per-contract reports

- [Cdp-parity.md](Cdp-parity.md) · [Cdp-findings.md](Cdp-findings.md)
- [LtvDisco-parity.md](LtvDisco-parity.md) · [LtvDisco-findings.md](LtvDisco-findings.md)
- [Transmuter-parity.md](Transmuter-parity.md) · [Transmuter-findings.md](Transmuter-findings.md)
- [Auction-parity.md](Auction-parity.md) · [Auction-findings.md](Auction-findings.md)
- [LiquidationEngine-parity.md](LiquidationEngine-parity.md) · [LiquidationEngine-findings.md](LiquidationEngine-findings.md)
- [LiqQueue-parity.md](LiqQueue-parity.md) · [LiqQueue-findings.md](LiqQueue-findings.md)
- [RevenueDistributor-parity.md](RevenueDistributor-parity.md) · [RevenueDistributor-findings.md](RevenueDistributor-findings.md)
- [Staking-parity.md](Staking-parity.md)
- [Oracle-parity.md](Oracle-parity.md) · [Oracle-findings.md](Oracle-findings.md)
- [TwalOracle-findings.md](TwalOracle-findings.md) · [PointsSystem-findings.md](PointsSystem-findings.md)
- [README.md](README.md) — security audit aggregate.
