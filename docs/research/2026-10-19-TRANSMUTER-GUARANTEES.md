# Transmuter guarantees: verification against the code

**Date:** 2026-10-19. **Status:** read-only verification. No contract, script or test changed.
Nothing here was executed (forge is not installable in this cloud container). Every claim is a
static read of the cited line.

**Owner design point (this session).** CDT↔USDC trades at 1:1 as often as possible, so users can
treat Membrane like plain lending and never notice CDT. All Transmuter liquidity sits at 1:1. LPs
take the USDC asset risk and are paid for it. A USDC depeg must never reduce CDT backing: the
Transmuter swaps, it never mints, so USDC is never collateral.

**Refs read.**

| Name | Ref | Note |
|---|---|---|
| master | `origin/master` `70f965e4` (2026-10-17) | Since `16e12329` only `Transmuter.sol` and `TrancheVault.sol` changed under `contracts/`. |
| INT | `origin/feat/curator-incentives-integration` `ef15d946` | Unfinished carry/curator work. |
| ROUTE | `origin/feat/price-only-cdt-route` `c503fd5e` | INT plus one commit (V3 decimal normalization). The CDT route seam itself (T37) is in a Mac worktree and is **not pushed**. |

Cites without a ref prefix are master.

---

## Guarantee 3: no CDT oracle or liquidation pricing reads from the Transmuter

### Verdict

| Scope | Result |
|---|---|
| Direct reads, all three refs | **Holds.** No pricing code reads Transmuter state. |
| CDT credit price today, all three refs | **Holds trivially.** No CDT route exists or can be installed, so the credit price is the 1.0 snapshot. |
| CDT credit price once the T37 route lands | **Breaks by proxy** unless T25 (the USDC-depeg breaker) also lands. Arbitrage through the Transmuter's 1:1 sets the price of every CDT pool while LP CDT lasts. |

### 3.1 Direct reads: none

A search for `Transmuter`, `cumulativePaired*`, `seniorRefillEscrow`, `currentUtilizationFeeWad`,
`CapController`, `getStateView` and `drawTracker` finds **zero** references, on all three refs, in:

- `Oracle.sol`, `oracle/*` (adapters), `TwalOracle.sol`, `VolatilityTracker.sol`
- `lib/V3PoolSelector.sol` (route discovery and TWAP)
- `lib/CdpInternal.sol` (solvency math)
- `UniswapV3SellWallRouter.sol`

The pricing contracts that do mention the Transmuter use it for something other than price:

| Contract | Use | Cite | Pricing? |
|---|---|---|---|
| LiquidationEngine | `transmuterAssign.assignBadDebt` routes residual bad debt to the tranches | `LiquidationEngine.sol:2407-2416` | No. Loss routing. |
| LiqQueue | the Transmuter supplies bid **capital**: `drawForLiquidation` pulls tranche CDT to fill a bid; `potUsable()` sizes that depth | `LiqQueue.sol:1152`, `:1645`, `:2021` | No. Collateral per CDT is set by the engine at oracle price (`LiquidationEngine.sol:2072-2074`). |
| Auction, Collateral, LtvDisco | comments only | — | No. |
| Vault recall views (`CuratorVault`, `DeploymentVaultBase`) | size a liquidation recall from the Transmuter's LP floor, escrow and CDT balance | `vaults/CuratorVault.sol:1535-1555` | Capacity, not price. The recall itself converts at the Transmuter's 1:1. |

The recall row is the one place where liquidation **execution** uses the Transmuter's price. It is
the intended design: deployed USDC returns at par, debt and CDT supply fall together, and the LPs
carry any USDC depeg (consistent with T25's "recalls exempt").

### 3.2 The CDT credit price: where it comes from and what it feeds

**Source** (`Cdp.sol:6212-6226`, the same code at INT/ROUTE `Cdp.sol:5322`):

1. `oracle.getPrice(cdtDenom)`, if the Oracle is wired and `isPriceSafe(cdtDenom)` is true;
2. else `creditPriceSnapshot` (default `1e18`, set by owner or governance, `Cdp.sol:1046`, `:1272`);
3. else the peg.

`cdtDenom = bytes32("CDT")` at deploy (`DeployFullSystem.s.sol:450`).

**Why no CDT route exists today.**

- Oracle routes are installed only by Disco (`setRouteOracle`, `onlyLtvDisco`), and
  `LtvDisco.proposeRoute` requires a bootstrapped asset (`LtvDisco.sol:2381-2386`).
- Disco keys an autonomously onboarded asset by its token address:
  `denom = bytes32(uint160(token))` (`LtvDisco.sol:3027-3034`, `:3154`). Onboarding the CDT token
  as collateral would therefore install a route under a different key, not `bytes32("CDT")`.
- No pushed ref has a price-only CDT route seam (searched `priceOnly`, `cdtRoute`, `CDT route` in
  `LtvDisco.sol`, `Oracle.sol`, `V3PoolSelector.sol`, `Cdp.sol`).

So on every pushed ref the credit price is the snapshot, 1.0.

**What the credit price feeds.**

| Consumer | Uses credit price? | Cite |
|---|---|---|
| Borrow gate (`_increaseDebt`) | **No.** `CdpInternal.insolvent` compares raw debt (1 CDT = $1) with collateral. | `Cdp.sol:2008`; `CdpInternal.sol:323-330` |
| Liquidation entry gate (`Cdp.liquidate`) | **No.** Same raw `insolvent`. | `Cdp.sol:2330` |
| Post-operation solvency assert | Yes, but it can only add a revert. The raw gate already binds when the credit price is below 1. | `Cdp.sol:5535-5545`, `:5585-5610` |
| Liquidation engine: position LTV | **Yes.** `currentLtv = debt × creditPrice / collateral`. | `Cdp.sol:5130-5171` (`positionCollateral`) |
| Liquidation engine: debt read | **Yes.** | `Cdp.sol:5095-5120` (`accrueAndReadDebt`, `positionDebt`) |
| Liquidation engine: collateral per CDT | **Yes.** `maxAmount = coll × price / creditPrice`; `sentColl = consumeCdt × creditPrice / price`. | `LiquidationEngine.sol:2036-2040`, `:2072-2074` |

So a credit price pulled down by a USDC depeg **cannot** let anyone mint more CDT against the
same collateral. Minting backing is safe. It **does** change liquidation pricing:

- the engine sees a lower LTV than the Cdp gate does (the change-control N13 mismatch), so a
  liquidation the Cdp admits can be under-sized or stall in the engine;
- queue bidders receive less collateral per CDT repaid.

### 3.3 The proxy channel: how the T37 route would read the Transmuter

T37 (2026-10-15): Disco stakers choose the market routes that supply CDT's price. R42 (open,
blocker): the route's first quote asset is not yet chosen. Once the route lands, the credit
price becomes `oracle.getPrice(bytes32("CDT"))`, a TWAP median over the chosen CDT pools.

In a USDC depeg with the public USDC→CDT side open:

1. arbitrageurs buy USDC below $1 and swap it for CDT at 1:1 in the Transmuter;
2. they sell that CDT in **any** CDT pool (CDT/USDC, CDT/USDT, CDT/DAI, CDT/WETH) for as long as
   that beats USDC's market price;
3. so every CDT pool is pulled toward USDC's price until LP CDT runs out or the LP floor binds;
4. the CDT route's TWAP follows, in proportion to how much of its window the drain covers;
5. the credit price falls and the liquidation engine prices debt with it (3.2).

This needs no code read of the Transmuter. The route reads pools whose price the Transmuter sets.
Choosing a non-USDC quote for the CDT route (R42) does not stop it, because the arbitrage exits
through any CDT pool.

**Corollary: the 2026-09-11 deadband quote cannot defend against this.** The post-activation
Transmuter quote uses `q = CDT price / USDC price` (board, 2026-09-11 owner decision "CapController-gated
Transmuter quote with 1% deadband"). During the drain the Transmuter
itself pins `q` near 1, so the quote stays at par and the drain continues. The guard is circular.

### 3.4 Second weakness: the Oracle's numeraire

- The Oracle converts a route's TWAP to USD only when the route's terminal quote has its own
  exogenous price. Otherwise it returns the raw TWAP, which treats that quote as exactly $1
  (`Oracle.sol:1049-1064`).
- The deploy's quote tokens are USDC, USDT and DAI (`DeployFullSystem.s.sol:771-781`,
  `_v3RouteSource`). The script gives none of them an exogenous price (no `setAdapterSource` or
  `setFallbackPrice` call for them).
- So the Oracle's unit is "the stablecoin a route ends in, taken as $1". A USDC depeg shows up only
  as disagreement between USDC-, USDT- and DAI-quoted routes, which the median absorbs.
- T25 needs a USDC price that is not quoted in USDC. None is wired today.

### 3.5 What keeps guarantee 3 true once the route lands

| # | Change | Why | Class |
|---|---|---|---|
| 1 | **Build T25 before the CDT route goes live:** close public USDC→CDT and every cross-denomination exit (R32, T26) while USDC < $0.99. Recalls stay open and fee-free. | It removes step 1 of 3.3. With entry closed, CDT pools float to CDT's own value. It is the only change that cuts the proxy channel at its source. | Code + immutable constant |
| 2 | **Give T25 a USDC price that is not USDC-quoted:** a median of USDC/USDT and USDC/DAI V3 TWAPs, or Chainlink USDC/USD. | 3.4: today the Oracle cannot see a USDC depeg in USD. | Code; the source is an owner decision (architecture decision D10 makes Chainlink boost-only) |
| 3 | **Pre-float, value debt at par in the liquidation engine**, as the Cdp gate already does (`CdpInternal.insolvent`). For example, floor the engine's credit price at 1.0 until CapController activates. | It closes the N13 engine/gate mismatch. A depeg-driven drag cannot then reach liquidation pricing even if 1 and 2 fail. | Code; owner decision (interacts with the float design) |
| 4 | **R42 first quote: not USDC.** | It does not cut the channel (3.3), but it keeps the Transmuter's paired asset out of the route's direct pool. | Owner decision (R42) |

### 3.6 Tests that pin it

| ID | Test | Pass condition |
|---|---|---|
| T-G3a | Static gate: CI greps the pricing contracts listed in 3.1 for any Transmuter reference. | Zero hits, or a register entry with a reason. Same pattern as the selector-conformance gate. |
| T-G3b | Unit, after the T37 seam lands: a CDT route on a mock CDT/USDT pool; simulate a USDC depeg with the public entry side open; arbitrage drains LP CDT. | **Fails today by design** (the credit price falls). Passes once T25 closes entry. |
| T-G3c | Engine/gate consistency: credit price set to 0.87; a position the Cdp gate calls insolvent. | The engine liquidates it with a repay size equal to the par-valued case (needs change 3). |

### 3.7 Conflict with guarantee 4 (for the owner)

Guarantee 4 expects arbitrageurs to drain the LPs' CDT at 1:1 in a depeg. T25 (ruled 2026-10-10)
closes the public USDC→CDT side when USDC is more than 1% below peg, which prevents that drain for
non-deployed capital. They cannot both stand as written.

- If T25 stands, guarantee 3 holds once the route lands. LPs do not absorb a USDC depeg through
  public swaps (only through recalls).
- If the drain is allowed (guarantee 4), guarantee 3 needs change 3 at minimum, and the
  credit-price drag in 3.3 is real for the length of the drain.

The drain also does not make CDT rise relative to USDC **while it runs**: arbitrage sells the
drained CDT into the market, so CDT tracks USDC until LP CDT is gone. CDT rises only afterwards.

---

## Closure: owner rulings T43–T50 (2026-10-31)

The owner closed the design. These rulings supersede 3.5 and 3.7 where they differ. Full text and
rationale: board `triccs/membrane-board` chapter "RULINGS T43–T50" and
`knowledge/transmuter-design-point.md`. No code implements them yet.

| Tag | Ruling | Effect on this memo |
|---|---|---|
| T43 | T25 stands. LP USDC risk must never degrade CDT stability or the Transmuter product; a peg signal freezes swaps. G4 is rewritten: no 1:1 drain. | Resolves 3.7 in favour of T25. |
| T44 | T25's USDC price: Chainlink USDC/USD **and** a V3 USDC/USDT TWAP. Closes if either is below $0.99 or stale. | Answers 3.5 change 2. Needs a D10 exception and heartbeat-based staleness. |
| T45 | The credit price is fixed at 1.0 forever. No float. A peg change means a new Transmuter. Remove `setCreditPrice`; drop the 2026-09-11 deadband quote. | Supersedes 3.5 change 3 (stronger: par always, not only pre-float). G3 holds structurally. R54 closes for debt valuation. |
| T46 | The CDT route aggregates every quote (median), each converted by its own USD price. | Supersedes 3.5 change 4 (R42 first quote). |
| T47 | CDT-side breaker: while the route reads CDT < $0.99, every CDT→USDC conversion at par freezes (public exits, carry draws, peg borrows). | The route's only on-chain use. |
| T48 | Disco's 20% USDC leg converts to CDT; that conversion never freezes. | Closes the T33 open question. |
| T49 | G1 covers peg/carry debt and USDC-based collateral. No nonzero supply cap without a live oracle route and sell-wall path. | — |
| T50 | A CuratorVault converts USDC→CDT at par only up to its outstanding draw (`drawnOf − retiredOf`). | PR #21's `convertForCarry` has no draw budget today (`contracts/Transmuter.sol:2452-2465` on `feat/t25-usdc-depeg-breaker`); direct deposits reach a vault through `CuratorAllocator.allocate` (`contracts/CuratorAllocator.sol:77-98`). |

Tests in 3.6 change accordingly: T-G3b and T-G3c are moot under T45. Add a test that the credit price
cannot leave 1.0, and that no setter exists.

| Tag | Ruling (owner, 2026-10-31, follow-up) | Effect |
|---|---|---|
| T51 | Carry yield returns to the RevenueDistributor as USDC; it pays system obligations or goes through the T28 split. | Removes the yield conversion in `settleProtocolPayment` (`contracts/vaults/CuratorVault.sol:955`), which T50 would otherwise push onto the public swap. |
| T52 | An LP exit above its proportional share is a swap: that part pays 5 bp and passes the swap gates (extra CDT: LP floor + T25; extra USDC: pocket + T47). Exits never halt. | Restates T26 with the fee explicit. PR #21 gates only the extra-CDT side and charges no fee (`contracts/Transmuter.sol:1892-1901` on its branch). |

| Tag | Ruling (owner, 2026-11-01) | Effect |
|---|---|---|
| T53 | A liquidation recall goes before a lender redemption when both need the same scarce USDC in one CuratorVault. | Code enforcement open; depends on the unset CDT-buffer and USDC-liquidity targets. |
| T54 | A recall converts USDC→CDT at par only up to live exposure. The remainder uses the public swap (5 bp; T25-frozen in a depeg, then collateral sale). | Removes INT's `convertRecallForVault` par path for the remainder. |
| T50 (corrected) | The par-conversion budget is live exposure, `drawnOf − retiredOf − redeemedOf`, not `drawnOf − retiredOf`. | Matches INT `Transmuter._liveVaultExposure`. |
