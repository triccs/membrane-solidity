# Recall Coverage Dataset — Research Data Spec

**Date:** 2026-10-03 (draft, @Trey) · completed 2026-10-04 · **Repo basis:** `membrane-solidity` master `32056e97`
**Status:** 🔴 **NOT RATIFIED** — data and research spec only. No contract, test or deploy script changes.
Every Membrane-mechanism claim cites `file:line` at `32056e97`. Line numbers in `Cdp.sol`,
`LiquidationEngine.sol` and `Transmuter.sol` drift; the function name is the stable anchor.
**The harness, its loaders and the pulled data live outside this repo** — see §8.1.

---

## 0. Read this first — what the completion changed

The Oct 3 draft was written against an assumed mechanism. Grounding it in the contracts changed six
load-bearing facts. The rest of the draft stands. Appendix A lists every change with its evidence.

1. **A USD loop gets no 8h window on Membrane as deployed.** All three launch USD collaterals (sUSDS,
   scrvUSD, syrupUSDC) are listed in the **no-delay class** (cap 96%, delay buffer 0), owner ruling
   2026-09-17 (`script/DeployFullSystem.s.sol:256-271`; `contracts/Collateral.sol:424-432`). Recall
   and liquidation happen in the **same transaction** at the first keeper call past max LTV. The 8h
   window applies only to the delayed class (cap ≤ 90%: volatile assets, autonomous listings).
2. **Recall is not a per-minute stream.** It runs once inside each keeper `Cdp.liquidate` call
   (`LiquidationEngine` Step 1.5). In the delayed class a mid-window recall that does not cure is
   **rolled back** (`TimerActive`, `LiquidationEngine.sol:1690`).
3. **The exposed slice is a step, not a line.** If the recall reaches the cure amount `D − M·C`, nothing
   is sold. If it misses by $1, the engine sells collateral to restore borrow LTV:
   `(D − E − B·C)/(1 − B)`. That is about 43% of collateral at M = 96%, B = 93%. The draft's
   `X = R(1 − RC)` understates X by about 14× in that case (§4.3).
4. **The recall venue is a `CuratorVault`, not Aave or Morpho directly.** Recall walks
   `CuratorVault` buffer → idle → `DeploymentVault` queue → external venue, then converts USDC→CDT through
   the Transmuter (1–5% usage fee, two caps). There is no DEX or AMM leg (`specs/AUTONOMOUS_COLLATERAL.md`
   §11.8.3). Pendle and DEX exits model **incumbent legs and Membrane's collateral sale**, never recall.
5. **Recall is first-come, not pro-rata.** Each breached position draws up to `min(claim, its full debt)`
   in keeper-call order (`CuratorVault.retrievableCdt`, `CuratorVault.sol:1398`). Only losses are
   pro-rata (through the share price).
6. **No bond pays a borrower's negative spread.** Bonds were dropped from CS-3 v2 (owner, 2026-09-06,
   `AGENT_BOARD.md` START HERE). The draft's claim rule "curator bonds pay first" is replaced (§14), and the
   bond questions move to owner policy (§13.2).

The biggest open decision is **OQ-1** (§13.2): keep the no-delay class for USD loops (then the dataset
measures atomic recall at the breach block), or list a delayed USD segment so the 8h story exists.

---

## 1. Purpose and users

One dataset measures how much of a position its venue can return before Membrane sells collateral, during
the events where that matters. It is the data layer under the exit forecaster's recall-covered vs exposed
split.

It has three jobs:

- **Win loopers now.** Free, wallet-connected forecasts and replays show a looper what their venue returns
  in a crisis. The wallet is the contact record.
- **Run early curation.** Early curation is automated rule-based vaults ("rule vaults", HP-55,
  `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md:356-370`). Their parameters are fixed at construction
  (`contracts/vaults/rulevaults/RotationStrategist.sol:8-31`). So this data picks the **constructor
  parameters of each new rule vault** (venue set, cadence, max shift, per-venue caps), the owner's
  pre-renounce coverage allowlist inputs (`DeploymentVaultFactory.registerCanonicalCoverageVault`,
  `:241-252`), and the **recommended borrower LTV per (collateral, `CuratorVault`)** that the forecaster
  shows. It never sets Membrane LTV: max LTV is a per-collateral parameter (`Constants.sol:23,32`).
- **Compound after launch.** Recall outcomes, forecast intent and the rule vaults' track record are
  first-party data that ratings providers cannot collect.

The data is a funnel: no paywall, no API product.

| User | Decision | What the data gives them |
| --- | --- | --- |
| Loopers (paying; marketed to first) | Which venue and LTV for a USD loop; whether to move it off Aave or Morpho | Recall-covered vs exposed split on their wallet; replays of their loop through past events |
| Rule-vault curation (internal) | Constructor parameters of new rule vaults; coverage allowlist inputs | Recall outcomes by `CuratorVault`, external venue, position size and window class |
| Curators (after the TVL assumption clears) | Which venues to list, at what parameters | The same data, plus the rule vaults' track record and aggregated demand |

"Curators arrive only above a TVL threshold" is a **go-to-market assumption, not a protocol gate**:
listing is permissionless, and the only TVL-like constant is the bond-free AUM tier
`BASE_CAP = 100_000e18` per vault (`contracts/CuratorRegistry.sol:130`). The threshold number is OQ-6.

**Loopers** here means same-denomination positions: USD-yielding collateral against USD debt. The
incumbent shape is a recursive loop (for example sUSDe collateral, USDC debt, re-bought). The Membrane
shape is a **carry**: USD collateral C, CDT debt D taken as peg debt (delivered as USDC,
`Cdp.increaseDebt(..., pegDebt=true)`, `Cdp.sol:1882-1898`), and deployed principal P ≤ D deposited
through `CuratorAllocator` into a coverage-eligible `CuratorVault` registered on the position (max 3,
`Cdp.registerDeploymentVenue`, `Cdp.sol:3220-3297`). Recall reaches only P. A Membrane position that
swapped its CDT into more collateral has P = 0 and nothing to recall. Every cell reports P/D.

---

## 2. Terms and symbols

One symbol per quantity. Bare "coverage" and bare "window" are banned in this spec: both collide with
repo names.

| Symbol / term | Meaning | Repo name / source | Do not confuse with |
| --- | --- | --- | --- |
| C, D, L | Collateral value (USD), CDT debt (USD at CDT = $1), LTV = D/C | CDP gate uses raw D/C (`CdpInternal.sol:323-330`) | Engine's credit-price-scaled LTV (`Cdp.sol:5170-5171`), differs when CDT ≠ $1 |
| M | Max LTV = the liquidation line (value-weighted) | `avgMaxLTV` / `currentMaxLTV` | draft's "liq_LTV" (same quantity; dropped) |
| B, g | Borrow LTV B = M − g; g = 0.03 absolute | `max_borrow_LTV`, `BORROW_LTV_GAP = 3e16` (`Constants.sol:34-39`) | draft's "borrowable_LTV" (same; dropped) |
| w | Per-asset delay buffer: 0 (no-delay class), 0.04 (owner-path volatile), 0.95 (autonomous listing) | `max_threshold_to_delay` (`Collateral.sol:50,348`; `DeployFullSystem.s.sol:254`) | the draft's constant "1.04" |
| T | Immediate threshold T = M·(1 + w) | `LiquidationEngine._immediateThreshold` (`:2554-2557`) | draft's "hard trigger" |
| W | Liquidation delay window: 8h from the **arming call**, or 0 in instant mode | `_liquidationDelay`, constructor arg `8 hours` (`DeployFullSystem.s.sol:199`) | onboarding window (90d), exclusion window (14d) |
| P | Deployed principal the position can recall (owner's claim in the `CuratorVault`) | `CuratorVault.depositPrincipal`, `retrievableCdt` (`:1398-1404`) | CS-1 carry coverage (`coverageOf`) |
| E_t | CDT recalled at keeper call t | `LiquidationEngine` Step 1.5 balance delta (`:1474-1513`) | — |
| R_cure | Cure amount: D − M·C | recall-only lane (`LiquidationEngine.sol:1623`) | — |
| R_liq | Collateral-sale target that restores LTV to B | `_getRepayQuantities` (`:2663-2737`) | — |
| X | Exposed slice: debt repaid by selling collateral at a call | — | fees (reported separately) |
| RC | Recall coverage: share of liquidation repayment funded by recall | *new term* | CS-1 coverage, bond coverage |
| `CuratorVault` | ERC-4626 vault that holds P and is the recall venue | `docs/GLOSSARY.md` | "curator vault", "yield venue" |
| `DeploymentVault` (DV) | Wrapper that deploys a `CuratorVault`'s USDC into one external venue | variants `DeploymentVaultAaveV3`, `…4626`, `…YearnV2`, `…USDe` | — |
| External venue | Aave v3 reserve, MetaMorpho / Euler / Vault V2, sUSDe, Pendle market | — | the `CuratorVault` |
| Exit model | Off-chain model of what a venue returns (was "exit adapter") | on-chain counterpart: each DV variant's `_venueLiquid()` (§11.8.1) | oracle adapters (`contracts/oracle/`) |
| Rule vault | Automated rule-based vault (HP-55), parameters immutable | `contracts/vaults/rulevaults/` | "Omakase selection" (human tier, HP-60) |
| H0…H5 | Versions of the external oct10 harness (draft's "v0", "v5") | external, §8.1 | P0…P3 |
| P0…P3 | Build phases of this dataset (draft's "v0"…"v3") | this spec | H0…H5 |
| EV-1…EV-4 | Events (draft's E1…E4; same order) | this spec | informal adversarial labels "E4–E8" in `specs/CAPITAL_LOSS_SURFACE.md` |
| Cell | One scored unit: event × cluster × protocol × collateral × venue × LTV band × size line × window class × oracle × rate scenario × policy scenario | this spec | — |

The event IDs keep the draft's numbering in the text (E1–E4) for readability; tables and data use
`EV-1`…`EV-4`.

---

## 3. The mechanism the dataset measures (grounded)

### 3.1 Window class

The class is fixed at listing by the immutable LTV cap (`Collateral._noDelay`, `Collateral.sol:424-426`).
A position never mixes the two classes (`Collateral.sol:789-792`).

| Class | Listing | w | W | Assets today |
| --- | --- | --- | --- | --- |
| **No-delay** | cap > 90% (≤ 96%) | 0 | **0**: recall and sale in the first keeper call past M | sUSDS, scrvUSD at cap 96%; syrupUSDC listed the same way but its supply cap is 0 (blocked, `DeployFullSystem.s.sol:247-248`) |
| Delayed, owner path | cap ≤ 90% | 0.04 by convention | 8h from arming; T = 1.04·M | WETH placeholder (`:272`), ATOM (core script) |
| Delayed, autonomous | `maybeOnboard`, cap 90% default | 0.95 | 8h from arming; T = 1.95·M (above 100% for M > 51.3%, so no practical immediate threshold) | any autonomously onboarded asset (`Collateral.sol:348`) |
| Undetermined | not listed | — | — | sUSDe, PT-sUSDe, PT-reUSD (no deploy-script listing) |

Opt-in: the owner of a **delayed-class** position can switch to instant mode while healthy
(`setInstantLiquidationMode`, `LiquidationEngine.sol:890-901`; reverts while a timer is armed or L > M). A
no-delay position can never obtain a delay. M itself moves: launch USD assets bootstrap at `temp_ltv`
86–88% and run up to the 96% cap once the Disco pool is covered, gliding ≤ 5pp per 14 days
(`Collateral.sol:522-562`; `DeployFullSystem.s.sol:243-251`).

### 3.2 Recall at a keeper call

| Fact | Evidence |
| --- | --- |
| Recall runs only inside a permissionless `Cdp.liquidate` call that passes the CDP gate L > M | `Cdp.sol:2256,2330-2346`; engine is Cdp-only (`LiquidationEngine.sol:1040-1072`) |
| It asks for **up to the full debt**, not the restore target: per venue `min(retrievable, D − already repaid)` | `LiquidationEngine.sol:1314-1320,1451-1454`; test `test/Stream4/VenueRecall_InstantLane.t.sol:286` |
| Venue order is the position's `deployedTo[]` (≤ 3); per venue the view gets 150k gas and the call 500k | `LiquidationEngine.sol:410-412,1412,1430,1458`; `Cdp.sol:207` |
| The engine applies its own CDT **balance delta**, never the venue's return value | `LiquidationEngine.sol:1474-1513`; `test/Stream4/VenueRecall_BalanceDelta.t.sol` |
| Cure: if post-recall L′ ≤ M, the recall commits, any timer is cleared, nothing else is seized, and the keeper is paid from collateral | recall-only lane, `LiquidationEngine.sol:1603-1657`; `test/regression/StableRecallCureKeeperPaid.t.sol` |
| Commit vs rollback (delayed class): the recall commits at the arming call, at any call whose recall cures, and at the break or expiry call. A mid-window call that does not cure reverts `TimerActive`, and the recall rolls back | `LiquidationEngine.sol:1590-1596,1661-1745,1690`; `Cdp.sol:2370` (no try/catch) |
| The window starts at the **arming call**, not the breach. Arming is unpaid. Liquidation is open in [t_arm + 8h, t_arm + 16h). At 16h the stale timer is cleared and the next call re-arms a fresh 8h | `LiquidationEngine.sol:1111-1131,1590-1596` |
| T is tested on the **post-recall** LTV. With a timer armed, a call where L > T but the recall pulls L′ to ≤ T without curing reverts: the position cannot be liquidated until expiry | `LiquidationEngine.sol:1576,1690` (not test-pinned; OQ-2) |
| Liquidation is blocked while any collateral price is unsafe and for 1h after a protocol unfreeze | `Cdp.sol:2349-2352,2264-2272` |

### 3.3 Return path and caps

```
position.deployedTo[] ─► CuratorVault (ERC-4626; borrowers and lenders share one share price)
                           │  buffer (CDT, 1:1) → idle USDC → withdrawQueue (≤ 10 entries, venueCap each)
                           ▼
                         DeploymentVault (one per external target, shared across CuratorVaults)
                           │  idle + buffer + _venueLiquid()
                           ▼
                         external venue (Aave v3 reserve, ERC-4626 vault, Yearn v2, sUSDe)
   USDC gathered ─► Transmuter.transmute(false): 1:1, usage fee 1% → 5% by utilization
```

| Bound on deliverable CDT | Rule | Evidence |
| --- | --- | --- |
| Owner claim | `min(depositPrincipal[owner], owner's pooled share value)`; keyed by **owner**, shared across that owner's positions | `CuratorVault.sol:1398-1404,1595-1606` |
| Gas | `CuratorVault` probe stops below 75k gas; measured cold walk 46.6k / 111.2k / 143.6k gas for 1 / 3 / 4 venues, so more than about 3 queue entries truncate a call's recall | `CuratorVault.sol:231,1422-1426,1528-1532` |
| DV instant liquidity | Aave: `min(aToken bal, USDC.balanceOf(aToken))`; ERC-4626: `min(maxWithdraw, previewRedeem(bal))`; Yearn v2: idle only; sUSDe: **0 whenever the cooldown is on** | `DeploymentVaultAaveV3.sol:52-56`; `DeploymentVault4626.sol:51-53`; `DeploymentVaultYearnV2.sol:75-81`; `DeploymentVaultUSDe.sol:143-148` |
| Transmuter LP floor | `cumulativePairedSwappedIn + offered ≤ cumulativePairedDeposited`; both counters only grow, so this is a **lifetime budget** shared with every public USDC→CDT swap | `Transmuter.sol:2019-2027` |
| Transmuter inventory | `cdt.balanceOf(transmuter) − seniorRefillEscrow ≥ received` | `Transmuter.sol:2085-2087` |
| Transmuter fee | `usage_fee + (MAX_USAGE_FEE − usage_fee)·u²`, u = swapped-in / deposited; deploy `usage_fee` 1%, `MAX_USAGE_FEE` 5%; borne by the liquidated borrower through the share burn | `Transmuter.sol:2385-2405`; `DeployFullSystem.s.sol:582`; `Constants.sol:43`; `CuratorVault.sol:1657-1687` |

There is no Transmuter "band": the `CreditPriceController` bands were removed 2026-07-21
(`CdpInternal.sol:465-469`).

Competing claimants on one `CuratorVault`: other breached positions (first-come), depositors who withdraw,
and the RedemptionEngine walk. **No priority rule exists between them** (`docs/STRESS-ACTOR-MATRIX.md:84-96`).
A lender redemption pays USDC out but leaves CDT in the vault buffer 1:1 less φ, which recall uses first
(`CuratorVault.serveRedemption`, `:1053-1103`).

### 3.4 Failure handling (already decided in code)

| Venue behaviour at a call | Result | Evidence |
| --- | --- | --- |
| `retrievableCdt` = 0 (honestly illiquid, frozen, cooling) | Skipped, no ban | `LiquidationEngine.sol:1438-1453` |
| Partial delivery (0 < delta < ask) | Applied, no ban, next venue | `test/Stream4/VenueRecall_Partial.t.sol:25` |
| View or call reverts, or delivers 0 after reporting liquidity | Pointer removed from the position, coverage stamp released, `CuratorVault` **banned for 1 day for every position** | `Cdp.markVenueLiquidationFailed` (`Cdp.sol:3510-3538,249`); `test/Stream4/VenueRecall_GlobalBan.t.sol` |
| Aave reserve at 100% utilization | DV `_venueLiquid` = 0; permissionless `emergencyDivest` after 24h of failed probes | `DeploymentVaultBase.sol:758-808`; `test/DeploymentVault/AaveV3.t.sol:295,313` |
| Venue loss (rug, write-down) | Vault depositors bear it pro-rata through the share price; the recall shortfall is sold from collateral; any residual goes to the per-asset bad-debt waterfall | `specs/AUTONOMOUS_COLLATERAL.md` §11.8.5, §11.8.7; `specs/BAD_DEBT_WATERFALL.md:69-127`; `test/DeploymentVault/LEIntegration.t.sol:143` |
| A frozen ERC-4626 venue that keeps quoting par | Stays at par in Membrane's books; coverage stays at principal (`coverageOf = depositPrincipal`) because exclusion-on-failure (T6/T10) is not built | `CuratorVault.sol:1441-1467,1501`; `DeploymentVaultBase.sol:308-314` |

### 3.5 Fees on a liquidation that recall touches

| Leg | Rule | Evidence |
| --- | --- | --- |
| Keeper ramp | `min((L_pre − ref)/L_pre, 20%)`; ref = M in instant mode, T in delayed mode (so 0 after expiry in-band) | `LiquidationEngine.sol:1821-1833` |
| Gas stipend | about $20 at 5 gwei, scales with basefee | `LiquidationEngine.sol:447-451,953-955` |
| Protocol `liqFee` | 1% at deploy, cap 5% | `DeployFullSystem.s.sol:198`; `LiquidationEngine.sol:420` |
| Fee base on a curing recall | `min(R_liq(D, C) at the pre-recall LTV, E)`; **paid from collateral even when X = 0** | `LiquidationEngine.sol:1645-1656`; `VenueRecall_InstantLane.t.sol:300-306` |
| Fee base on a sale | `min(repay target, C)`, which includes the recalled part | `LiquidationEngine.sol:1791-1805` |
| Transmuter usage fee | 1–5% on the recalled USDC (§3.3) | — |
| Sale discount | LiqQueue bids, then the sell wall (not traced for this spec) | `LiquidationEngine.sol:2013-2200` |

---

## 4. Metrics

Every metric answers one question: **when a position breaches, how much of the needed repayment does its
venue return before Membrane sells collateral?**

### 4.1 Keeper calls and the window

- **Breach:** the first block with raw L = D/C > M on Membrane's oracle.
- **Keeper latency:** a parameter `k_first` from breach to the first call, and `k_exp` from expiry to the
  liquidating call. Grid: `k_first ∈ {1 block, 60 s, 600 s}`, `k_exp ∈ {1 block, 3600 s}`.
- **No-delay class (all launch USD collateral):** one call at `t_breach + k_first`. W = 0.
- **Delayed class:** the arming call at `t_arm = t_breach + k_first`; a cure call at the first later block
  where the deliverable CDT reaches the remaining R_cure (keepers are paid on a cure, so assume they watch);
  a break call at the first block where the post-recall L′ > T; otherwise the expiry call at
  `t_arm + W + k_exp`.
- **Window (W):** `window_s = t_sale − t_breach` for the cell, reported with its class. For the no-delay
  class this is `k_first`, not 8h.

### 4.2 Recall E_t

At a call at block t, for each of the position's `CuratorVault`s v in `deployedTo[]` order:

```
E_t = min( D_rem ,  Σ_v min( claim_v(owner, t) , L_v(t) ) )

L_v(t) = cdtBuffer_v(t)
       + (1 − f(u_t)) · min( usdcIdle_v(t) + Σ_{q ∈ queue_v, gas-bounded} min(share_q , avail_q(t)) ,
                             LProom(t) ,  TMcdt(t) − escrow(t) )

avail_q(t) = dvIdle_q(t) + dvBuffer_q(t) + venueLiquid_q(t)      # venueLiquid from the external exit model, §6.2
```

`L_v(t)` is shared first-come by every claimant on v in that block (§3.3). The fee f(u) is borne by the
borrower; report it in `transmuter_fee_usd`, not inside E.

### 4.3 Cure, sale target and the exposed slice

| Quantity | Formula | Evidence |
| --- | --- | --- |
| Cure need | `R_cure = max(0, D − M·C)` | `LiquidationEngine.sol:1623` |
| Sale target | `R_liq(D, C) = (D − B·C)/(1 − B)` for L < 1; `D` for L ≥ 1; floored at `max(100 CDT, 50 × gas stipend)` | `_getRepayQuantities`, `:2663-2737` |
| Exposed slice | `X = 0` if `E ≥ R_cure`; else `X = R_liq(D − E, C)` | — |
| Code form of X | The engine keeps the pre-recall D in the sale target, so it sells about `E·(1 − (L′ − B)/(L′(1 − B)))` less than the consistent form. Replays use the code form `D_pre·(L′ − B)/(L′(1 − B)) − E` and report the gap | `LiquidationEngine.sol:1320,1760,2048-2051` |
| Recall coverage | `RC = E/(E + X)`: share of the liquidation repayment funded by recall. RC = 1 on a cure | — |
| Cure margin | `E − R_cure` (USD); negative means a sale | — |

**X is a step function of E.** At the cure point X jumps from about `C·(M − B)/(1 − B)` to 0. That is
42.9% of C at M = 96%, B = 93%, and 20% of C at the bootstrap M = 88%, B = 85%. Each recalled dollar
below the cure point displaces about `1/(1 − B)` dollars of sale (≈ $14 at B = 93%).

**Worked example** (no-delay, M = 96%, B = 93%, CDT = $1, fees ignored): C = $1,000,000, D = $962,000 at
the call.

| E | Cured? | X | Draft formula `R(1 − RC)` with R = D − B·C = $32,000 |
| --- | --- | --- | --- |
| ≥ $2,000 | yes | $0 (the engine still pulls up to $962,000 if the vault can deliver it) | — |
| $1,000 | no | ≈ $442,857 (code form ≈ $442,318) | $31,000 |
| $0 | no | $457,143 | $32,000 |

X is collateral **sold**, not collateral **lost**. The borrower's loss on X is the keeper ramp, the stipend,
`liqFee` and the sale discount. Report those in dollars beside X (§7.1, `replays`).

### 4.4 Draw on a vault (aggregate need)

- **S_v:** the sum, over Membrane positions that breach in the event and point at `CuratorVault` v, of
  `min(P_i, D_i)`, served **first-come in keeper-call order**. Report the outcome of the first, the median
  and the last position served.
- **Size lines** (pre-launch stand-in for S_v): **1x** = the cluster's median per-position draw
  `min(P, D)` at the event start block (§11 step 3). **10x** and **100x** = 10 and 100 such positions breaching
  in the same event. Print each line in dollars, as a share of the vault's deliverable `L_v(t_breach)`, and
  as a multiple of `BASE_CAP` (100,000 CDT bond-free AUM per vault, `CuratorRegistry.sol:130`).

### 4.5 Recommended LTV and SALR

- **Recommended LTV per (collateral, `CuratorVault`):** the highest borrower LTV with X = 0 across the event
  set, at the 10x size line, fill bound "back", `k_first` = 600 s. It is a forecaster recommendation and a
  rule-vault input. The protocol has no per-venue LTV parameter.
- **Stress-adjusted loop return (SALR):** realized net bps on the same equity through the event window
  `[start_ts, end_ts]`, on Aave, Morpho and Membrane. Components:

| Component | Incumbent loop | Membrane carry |
| --- | --- | --- |
| Collateral yield | per-block collateral rate × leveraged collateral | collateral rate × C |
| Venue yield | — | `CuratorVault` share-price change on P, net of protocol and curator legs (`CuratorVault.sol:885-939`) |
| Borrow cost | per-minute borrow-rate path from `venue_state` (rate spikes count) | rate scenario MR-CODE or MR-DESIGN (§4.6) |
| Liquidation loss | close factor, bonus or incentive at the event-block LLTV/LT | keeper ramp + stipend + `liqFee` + sale discount on X; fees on a curing recall |
| Unwind cost | DEX/AMM slippage to exit the loop at the window end | Transmuter fee on recalled USDC; forgone carry after a recall unwinds P (recall pulls up to the whole debt) |

### 4.6 Membrane borrow-rate scenarios

Run both on every Membrane line and label which. Never quote MR-CODE's 0% as "Membrane's borrow cost".

- **MR-CODE (master `32056e97`):** covered deployed debt accrues 0 (`Cdp._accruePosition` STEP 1b,
  `Cdp.sol:5975-5996`). Uncovered debt accrues the smoothed adaptive rate toward
  `CuratorRegistry.avoidanceRate()`, clamped to [0, 100%], fallback 1% (`Cdp._refreshAdaptiveRate`,
  `:6151-6187`; `:1030-1032`).
- **MR-DESIGN (CS-3 v2, owner-ruled 2026-09-06, not implemented):** deployed debt pays
  `max(0, a − o_v)`; `a` = depth-weighted average of the cheapest 9% of tracked AUM; genesis 1% is a seed,
  not a floor (`AGENT_BOARD.md` START HERE; `docs/CS3-PHI-APR-IMPLEMENTATION.md:74-80` "APR/depth stage —
  Pending"). The `a` path during an event is a labeled choice: `a-seed` (1% held) or `a-track`
  (Δa/Δy ≈ 0.17, the provisional pre-T5 simulator figure, `AGENT_BOARD.md:723-731`).

### 4.7 Reporting rules

- Show the exposed slice **in dollars** on every Membrane line, even at zero, with the fees beside it.
- Report the cure flag and the cure margin beside RC.
- Report instant-exit and cooling venues separately; never blend them into one headline. Use the
  protocol's bands: instant / coolingWithEta / structurallyIlliquid (`VaultLens.liquidityBands`,
  `contracts/lens/VaultLens.sol:172`).
- Give a median and range across the cell's replays (cluster members × keeper-latency grid), not a point.
  Report the three fill bounds (§6.3) as separate columns.
- Every Membrane line names its window class, rate scenario, M used (bootstrap `temp_ltv` or cap) and
  P/D.

---

## 5. Event set

Four events cover the ways a USD loop breaks: a wick, a frozen venue, a utilization lock and an oracle dip.
E1's data is in hand (external harness); E4 is the cheapest pull. Tiers: **V** = verified from chain data or
code, **L** = two or more indexed reports agree, **U** = unverified. News pages could not be fetched from the
completion session (egress blocked); figures marked L come from search-indexed text of the cited outlets.

| ID | Event | What broke | What it tests on Membrane | Data |
| --- | --- | --- | --- | --- |
| E4 (EV-4) | Morpho PT-reUSD-10DEC2026 oracle dip, Aug 25, 2026, Ethereum | A wallet bought YT-reUSD in 11 trades (04:28:47–04:37:35 UTC, 320,000 SY) [V]. Implied yield went 10.6% → ~20%; PT **spot** fell ~2.5–2.8% [V]. Two Morpho markets (USDC, USDT; LLTV 91.5% [V]) price PT with a market-creator oracle: min(900 s Pendle TWAP, 6%/yr discount to maturity) [L]. The TWAP leg was binding; the **oracle** had moved only −0.51% at the first liquidation [V]. Borrowers sat at HF 1.006–1.03 [V]. 33 liquidations repaid $36.14M, 04:37:47–04:51:23 UTC [L; USDC leg $35.19M V]. Pendle pool ~$8.97M [L]; borrows $52.2M reported [L] vs ~$76.8M chain-read [V, 3P] (MQ-7). No bad debt [L]. reUSD itself held its peg [L] | The PT listing class (no-delay, delayed 4%, autonomous) and the oracle choice; recall at breach from the `CuratorVault` | To pull: blocks 25,829,822–~25,829,936 per block; Pendle `UpdateImpliedRate` history since market creation |
| E3 (EV-3) | KelpDAO rsETH exploit, from Apr 18, 2026 17:35 UTC, Ethereum | Forged LayerZero message released 116,500 rsETH (~$292M) [L]. DeFi TVL −$13.21B in 48h, Aave −$8.45B [L, DefiLlama via CoinDesk]. Aave v3 Core USDC at ~99.9% utilization for ≥ 4 days: variable borrow ~13.8%, supply ~12.4%, < $3M available on Apr 22 [L]. Off the peg by May 4; end date unknown [U] | Multi-day zero recall from a pool venue under a `CuratorVault`; incumbent loops paying ~13.8% to stay open; Membrane spread under MR-CODE vs MR-DESIGN | To pull: from ~24,909,750 to the first block where USDC utilization stays below the kink (≤ ~25,026,270) |
| E2 (EV-2) | Stream xUSD collapse, Nov 2–12, 2025, Ethereum, Arbitrum, Plasma, Avalanche, Sonic | xUSD slipped below $1 on Nov 2 [L]. Nov 3: Stream disclosed a $93M fund-manager loss and halted deposits and withdrawals [L]. xUSD −77% to ~$0.26 within 24h [L]. ~$285M of loans against xUSD, xBTC and xETH across Euler, Silo, Morpho, Gearbox on ≥ 7 networks [L]. Elixir deUSD (~$68M lent to Stream) −98% on Nov 6 [L]. MEV Capital's Ethereum Morpho USDC vault realized ~3.6% bad debt from sdeUSD/USDC on Nov 12 [L] | Recall from a frozen venue (skip vs 24h ban, §3.4); a debt venue with indirect exposure (Ethereum: MEV Capital USDC vault via sdeUSD); sticky coverage (OQ-4) | To pull; multi-chain; venue ids not yet resolved (MQ-7) |
| E1 (EV-1) | Oct 10–11, 2025 cascade, Ethereum on-chain; Binance off-chain | On CEXs, 70% of 14h liquidations ($6.93B of $9.89B) landed in 40 min, 20:50–21:30 UTC [L, Amberdata]. On Aave v3 Core, 799 liquidations repaid $117.35M; 99.1% of that debt fell in 40 min, 20:53–21:33 UTC [V, 3P]. ETH −13.81% to $3,456.70 at 21:20:59 UTC [V, 3P]. USDe hit ~$0.65 **on Binance only**, after 21:36 UTC [L]; on-chain USDe held ~$0.996–0.999 [L]. Aave priced USDe and sUSDe from Capped USDT/USD (flat at $1.0003): USDe-family collateral saw $39.9K of liquidations [V, 3P]. sUSDe's cooldown was a fixed 7 days [L] | The 8h delay against a wick **on volatile, delayed-class collateral** (USD loops on Aave did not breach); recall from cooling venues (sUSDe DV = buffer only) | In hand (external harness); cross-check against blocks 23,549,570–23,552,570 |

Event classes for the `events` table: E1 `wick`, E2 `venue_freeze`, E3 `util_lock`, E4 `oracle_dip`.
Cross-asset BTC events for the 8-Hour Carry join in P2. "8-Hour Carry" is not defined in the repo; this spec
reads it as carry on **delayed-class** collateral, the only class with an 8h window.

**Block and address kit.** Block numbers marked ~ are slot-time estimates (±2,000 blocks for E2/E3).
Resolve them with `cast find-block <unix_ts>` before pulling.

| Event | Anchors | Addresses |
| --- | --- | --- |
| E4 | t0 25,829,822 (04:28:35 UTC); first manipulation 25,829,823; last 25,829,867; first liquidation 25,829,868 (04:37:47); last in 3P fixture 25,829,928; last reported ~25,829,936 (04:51:23) | Morpho Blue `0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb`; markets USDC `0x1e9d6146…fc64`, USDT `0x6acd1885…14ca` (full ids in the Wamia repo); oracle `0x217d6DdCDB95112C51657F6270e8C079CFDB51f0`; Pendle market `0x13285bcbc27f92b47b4edb99d744c07b48c977c0`; PT `0xeCfaFdC7741323a945A163ed068B5a3C43483957`; reUSD `0x5086bf358635b81d8c47c66d1c8b9e567db70c72`; Curve reUSD/USDC `0xf74c91b36c26543a0aa820bef407a577e5498bf0` |
| E3 | exploit ~24,909,750; Apr 22 00:00Z ~24,933,155; Apr 24 23:59Z ~24,954,640; May 4 23:59Z ~25,026,270 | Aave v3 Core Pool `0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2`; aEthUSDC `0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c`; variableDebtEthUSDC `0x72E95b8931767C79bA4EeE721354d6E99a61D004`; USDC `0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48`; IR strategy `0x9ec6F08190DeA04A54f8Afc53Db96134e5E3FdFB` (read per block) |
| E2 | Nov 2 00:00Z ~23,708,340; Nov 3 ~23,715,505; Nov 6 ~23,736,990; Nov 12 23:59Z ~23,787,130; non-Ethereum chains need their own lookups | not yet resolved (MQ-7) |
| E1 | 20:00Z Oct 10 = 23,549,570; last block before ETH fell 23,549,825; first Aave liquidation 23,549,836; ETH low 23,549,973; 06:00Z Oct 11 = 23,552,570 | Chainlink ETH/USD aggregator `0x7c7FdFCa295a787ded12Bb5c1A49A8D2cC20E3F8`; Aave USDe source `0xC26D4a1c46d884cfF6dE9800B6aE7A8Cf48B4Ff8`; USDe `0x4c9EDD5852cd905f086C759E8383e09bff1E68B3`; sUSDe `0x9D39A5DE30e57443BfF2A8307A4256c8797A3497`; Curve USDe/USDC `0x02950460e2b9529d0e00284a5fa2d7bdf3fa4d72` (confirm each pool existed on Oct 10) |

sUSDe's cooldown changed in mid-March 2026 from a fixed 7 days to a dynamic 1–7 days [L]. E3 and E4 must read
`cooldownDuration()` at the event block. Even the 1-day minimum exceeds 8h, so the cooldown path returns 0
inside any window in this event set.

---

## 6. Exit models

Each model turns block-level state into dollars returnable within a window at a slippage limit. They feed
two different things, and the draft blended them:

- **Membrane recall** (E_t, §4.2): the `CuratorVault` model in §6.1, with the external models supplying
  `venueLiquid_q(t)` for each DV.
- **Incumbent exits and Membrane's collateral sale** (X's sale discount; incumbent unwinds): the external
  models in §6.2, including the Pendle and DEX rows.

P0 needs §6.1 and the first five rows of §6.2.

### 6.1 Membrane recall model (`CuratorVault` → DV → Transmuter)

Inputs per block: `CuratorVault` buffer and idle, queue order and caps, share supply, the owner's
`depositPrincipal`; per DV: idle, buffer (default 5%, half pre-converted to CDT,
`DeploymentVaultBase.sol:254-255`), share of the external position, and the external model's
`venueLiquid`; Transmuter: `cumulativePairedDeposited`, `cumulativePairedSwappedIn`, CDT balance,
`seniorRefillEscrow`, `usage_fee`. Output: `L_v(t)` and the per-call E_t of §4.2.

Pre-launch there is no on-chain `CuratorVault` or Transmuter state. Run two return-leg scenarios:
`TM-unbound` (Transmuter caps never bind, fee 1%) and `TM-launch` (LP floor room and inventory at the
owner's launch figures, fee from u; OQ-8). Model the DV as the code does today (§3.3), including the probe
defects in Appendix B, and report the corrected-probe value beside it.

### 6.2 External exit models

| Venue type | Examples | Exit path | Capacity within W (model output) | State per event block | Validation (what a real exit got) |
| --- | --- | --- | --- | --- | --- |
| Pool lending | Aave v3 Core USDC, USDT | `Pool.withdraw` | `min(position, virtualUnderlyingBalance)`; 0 if paused. Inflows inside W: repays, liquidation repays, and supplies (only if not frozen and under the supply cap). **Borrowers compete with withdrawers** | `getVirtualUnderlyingBalance`, `getReserveData` (rates, indexes, flags, caps), `getInterestRateData`; logs Supply / Withdraw / Borrow / Repay / LiquidationCall / FlashLoan | Fork at the block: largest non-reverting `withdraw` = model ± 1 unit; each `Withdraw.amount` ≤ pre-tx available |
| Vault, queue walk | MetaMorpho V1.0/V1.1, Euler Earn | `withdraw`; queue walk; all or nothing per call | Σ over the withdraw queue of `min(vault supply_i, market available_i)`, capped by the position. Reallocation is neutral for the vault | `withdrawQueue`, `config(id)`, `market(id)`, `supplyShares`; logs MorphoBlue Supply / Withdraw / Borrow / Repay / Liquidate, vault Withdraw, reallocations | Fork: `maxWithdraw` = largest successful `withdraw`; each vault `Withdraw` decomposes into the inner market `Withdraw`s |
| Vault, adapters | Morpho Vault V2 | `withdraw` (idle + liquidity adapter); `forceDeallocate` for other adapters at ≤ 2% penalty | Below the penalty: idle + liquidity adapter. At ≥ penalty p: plus adapter liquidity × (1 − p). **Membrane-reachable = 0** (V2 hard-codes `maxWithdraw` = 0; Appendix B) | `liquidityAdapter`, adapters, `forceDeallocatePenalty` | Fork: largest successful `withdraw`; `forceDeallocate` + `withdraw` net |
| Pendle PT (collateral sale, incumbent unwind) | PT-sUSDe, PT-reUSD | `swapExactPtForSy` → SY redeem → underlying exit | Closed-form AMM depth at the slippage limit (below), **a lower bound** (limit orders are not reconstructable before 2026-03-11), chained to the SY output token's model. The AMM refuses pushes past `MAX_MARKET_PROPORTION` = 0.96 | `readState(router)` (router-specific fee), `_storage()`, PY index, `SY.exchangeRate`; logs Swap, UpdateImpliedRate, OrderFilledV2 | Replay every `Swap` in the window: predicted `netSyOut` = observed |
| Cooldown asset | sUSDe | `cooldownShares` → wait → `unstake`; or a DEX sale (collateral and incumbent paths only) | Cooldown leg: 0 if `cooldown_s` > W. DEX leg: Σ over pools of marginal depth at s, chained USDe → USDC. **Membrane recall from a sUSDe DV = its buffer only** | `cooldownDuration()` (from `CooldownDurationUpdated`); per pool `get_dy` / Quoter at the block, fee, A, balances | Replay each `TokenExchange` / `Swap`: `get_dy` at the pre-tx state = `tokens_bought` |
| Queued vault (P1) | Maple syrupUSDC, ERC-7540 (Centrifuge), reUSD queue mode | request → (permissioned) settle → claim | FIFO (Maple): processed shares beyond the queue ahead of Membrane inside W. Epoch pro-rata (7540): fill fraction × request if the epoch settles inside W. No settlement inside W ⇒ 0. Tails reach 30 days (Maple) or quarterly windows (reUSD) | Maple queue ids and requests; 7540 `pendingRedeemRequest`, `claimableRedeemRequest` (polled; no Claimable event); logs RequestCreated / RequestProcessed, RedeemRequest, Withdraw | Predicted vs realized latency per request in the 30 days before the event |
| Return leg to CDT | Transmuter | `transmute(false, …)` 1:1 | `min(venue output, LP floor room, CDT inventory − escrow)`; fee 100–500 bps by utilization, a separate column, never slippage | Transmuter counters (§6.1) | Unit-tested in repo (`test/Stream4/*`, `test/DeploymentVault/*`) |

**Pendle depth closed form** (Market V7 `MarketMathCore`): with τ = expiry − t,
`rateScalar = scalarRoot·365d/τ`, A = SY in asset terms, `p₀ = P/(P + A)`,
`rateAnchor = e^{lastLnImpliedRate·τ/365d} − logit(p₀)/rateScalar`, `E(x) = logit((P + x)/(P + A))/rateScalar + rateAnchor`,
fee factor `f = e^{lnFeeRateRoot·τ/365d}`. Depth at slippage s: `E* = E(0)/((1 − s)·f)`,
`x* = clip(σ(rateScalar·(E* − rateAnchor)), ≤ 0.96)·(P + A) − P`; `x* = 0` if `s ≤ 1 − 1/f`. Multi-block sales
report two bounds: no-recovery (sales stack) and full-recovery (each block uses the observed state).

**Chaining.** An exit that passes through several legs (PT → SY → sUSDe → USDC; sUSDe → USDe → USDC;
reUSD instant → sUSDe → …) returns the minimum over legs, with slippage compounded multiplicatively.

### 6.3 Fill rule

- **Inside Membrane:** first-come in keeper-call order (§3.3). This is code, not a modeling choice.
- **At the external venue** (Aave, Morpho, DEX): there is no queue. A withdrawal succeeds against the
  liquidity left at its position in the block, or it reverts. Report three bounds, each a separate column:
  - **front:** Membrane first in each recall block, `m(b) = min(D_rem, L′_start(b))`;
  - **pro-rata:** `m(b) = min(D_rem, V(b)·D_rem/(D_rem + Q(b)))`, with `V(b)` = start liquidity + inflows and
    `Q(b)` = observed Withdraw + Borrow amounts in b plus carried displaced demand;
  - **back:** Membrane gets only the end-of-block residual, `m(b) = min(D_rem, L′_end(b))`.
- **Queued venues:** the contractual rule (Maple FIFO; ERC-7540 pro-rata within a requestId).
- Evaluate `m(b)` only at the blocks where the harness's engine recalls (§8.2).

### 6.4 Slippage levels

Report **10, 50 and 200 bps** against the venue's NAV mark (par for USDC / USDT / USDe; `convertToAssets` for
sUSDe; the replay's oracle mark for PT). 10 bps is a normal stable swap. 50 bps is a stressed but orderly
exit, below the Transmuter's 100 bps base fee. 200 bps sits under Morpho's liquidation incentive at LLTV
91.5% (`1/(0.3·0.915 + 0.7) − 1` = 261.7 bps) and equals Vault V2's maximum force-deallocate penalty.
Par-exit venues (Aave, MetaMorpho, Euler, queued) are labeled `par` and show one value. Store DEX depth
curves against the pre-trade mid and record both `mid_px_usd` and `nav_px_usd`: in E1, depth vs mid and
depth vs par tell opposite stories.

### 6.5 Classification fit

The draft calls the exit model "prong 2 of the venue classification (the withdrawal path back to CDT)". No
venue classification exists in this repo (no "prong" anywhere). Until the owner cites its source (OQ-9),
this spec uses: prong 1 = underlying asset (`venues.underlying`), prong 2 = this section's models,
prong 3 = left to the classification layer. Prong-2 output maps to the protocol's three bands
(`VaultLens.liquidityBands`): instant, coolingWithEta, structurallyIlliquid.

---

## 7. Schema

### 7.1 Tables

Twelve tables. The first nine feed replays; the last three collect first-party data. Units: USD as
float64; rates as APR float (not WAD); LTVs as float 0–1; time as UTC int seconds; blocks as int64.
Every row from a proxy or an unvalidated model carries `proxy` and `proxy_err_usd`.

```text
venues          venue_id PK, chain_id, layer (external | dv | curator_vault), protocol, dv_variant (aave-v3 | erc4626 |
                yearn-v2 | susde | null), parent_venue_id, queue_index, adapter_type, asset, exit_asset,
                exit_chain (venue_id[]), exit_path, maturity_ts, underlying (prong 1), band (instant | cooling |
                illiquid), membrane_reachable (bool), fill_rule_contractual (none | fifo | prorata_epoch),
                venue_cap_usd, aum_cap_usd, dv_buffer_bps
events          event_id PK (EV-1..EV-4), name, chain_ids, start_ts, end_ts, start_block, end_block,
                class (wick | venue_freeze | util_lock | oracle_dip), notes
venue_state     venue_id, block, ts, tx_index_range, supply, borrow, available_liq, virtual_balance, deficit,
                utilization, supply_rate, borrow_rate, paused, frozen, supply_cap, borrow_cap, queue_depth,
                cooldown_s, ln_implied_rate, mid_px_usd, nav_px_usd, depth_curve (slippage_bps -> usd),
                cdt_buffer, usdc_idle, proxy (none | hourly | bound_best | bound_worst), proxy_err_usd
                PK (venue_id, block)
return_leg      block, ts, cumulative_paired_deposited, cumulative_paired_swapped_in, transmuter_cdt,
                senior_refill_escrow, usage_fee, util_fee, scenario (TM-unbound | TM-launch | onchain)  PK (block, scenario)
oracle_paths    event_id, oracle_id (incumbent | membrane_esa | fixed_curve | capped_discount), path (real |
                synthetic_repricing), block, ts, price_usd, market_px_usd, unpriceable (bool)  PK (event_id, oracle_id, path, block)
exit_curves     venue_id, event_id, start_block, window_s, slippage_bps, slippage_ref (nav | mid),
                aggregate_need_usd, fill_rule (front | prorata | back | contractual), amm_recovery (none | full | null),
                membrane_position_usd, returnable_usd, transmuter_fee_bps, proxy, proxy_err_usd
positions       position_key PK, event_id, protocol, chain_id, wallet_hash, collateral, debt_asset, ltv,
                size_usd, deployed_usd (P, Membrane only), lltv_or_lt, cluster_id, holding_days
replays         replay_id PK, cell_key, event_id, cluster_id, protocol (aave | morpho | membrane), collateral,
                venue_id, curator_vault_id, ltv, size_line (1x | 10x | 100x), size_usd, p_over_d, window_class
                (no_delay | delayed | delayed_optin_instant | n/a), m_used (temp_ltv | cap), k_first_s, k_exp_s,
                oracle_id, rate_scenario (MR-CODE | MR-DESIGN-a-seed | MR-DESIGN-a-track | n/a), tm_scenario,
                policy_scenario, t_breach_ts, t_arm_ts, t_sale_ts, window_s, cured, cure_margin_usd,
                r_cure_usd, r_liq_usd, recalled_usd, recall_rolled_back_usd, exposed_usd, exposed_code_form_usd,
                rc, keeper_fee_usd, protocol_fee_usd, transmuter_fee_usd, liq_discount_usd, venue_banned,
                fill_front_usd, fill_prorata_usd, fill_back_usd, salr_bps
hypotheses      hyp_id PK, ts, rung (1..7), change, cell_key, result, verdict (pass | near_miss | miss),
                notes                                                       -- the hypothesis log (§12)

recall_log      recall_id PK, chain_id, tx_hash, block, ts, log_index, position_id, owner_hash, curator_vault_id,
                call_kind (arm | cure | break | expiry | immediate), seconds_since_breach, amount_requested
                (CuratorVault.RecallServed.requested), amount_received (LiquidationEngine.VenueRecalled.recalled),
                skip_reason (VenueRecallSkipped.reason | null), venue_banned_until (Cdp.VenueLiquidationFailed |
                null), keeper_fee_usd, gas_truncated                         -- post-launch
intents         wallet_hash, source (forecast | replay), venue_id, curator_vault_id, collateral, ltv, size_usd, ts
funnel_events   wallet_hash, stage (connect | forecast | replay | alert | cohort | position), ts
```

`cell_key` is the hash of (event_id, cluster_id, protocol, collateral, venue_id, ltv band, size_line,
window_class, oracle_id, rate_scenario, tm_scenario, policy_scenario). A cell's replays vary only over
cluster members and the keeper-latency grid.

Public outputs use aggregates only. Per-wallet rows stay internal: wallets are stored as salted hashes,
with the raw address only in the internal store. Store, retention and access control are product-side
decisions outside this repo (OQ-10).

### 7.2 Loader contract

The existing price loaders' DataFrame contract lives with the harness (§8.1) and is not in this repo.
Until it is quoted verbatim here, this table is the contract for the new loaders.

| Loader | Returns | Index | Notes |
| --- | --- | --- | --- |
| `load_venue_state(venue_id, start, end)` | `venue_state` rows | `(venue_id, block)`, unique, sorted | Event-driven: `eth_call` at every block that holds a venue event, plus start and end, forward-filled. Hourly only for `util_lock` / `venue_freeze` after start + 1h, with `proxy=hourly` and `proxy_err_usd` = the largest intra-hour change rebuilt from logs |
| `load_return_leg(start, end, scenario)` | `return_leg` rows | `(block, scenario)` | Pre-launch: scenario rows only |
| `load_oracle_path(event_id, oracle_id, path)` | `oracle_paths` rows | `block` | E4 needs four oracles × two paths |
| `build_exit_curve(venue_id, event_id, window_s, slippage_bps, aggregate_need_usd, fill_rule)` | cumulative curve E_v(t), t ∈ [0, window_s], at the blocks the harness requests; `returnable_usd = E_v(window_s)` | `(venue_id, event_id, start_block, window_s, slippage_bps, aggregate_need_usd, fill_rule)` | Carries `membrane_reachable`, `exit_asset`, `proxy` |
| `build_recall(position, block)` | E_t and its parts (§4.2) | `(position_key, block)` | Membrane model, §6.1 |

Null policy: a missing field is null, never zero. A model that cannot run at a block writes
`proxy=bound_best` and `proxy=bound_worst` rows, never a single guess.

### 7.3 Post-launch sources

| Table | On-chain source |
| --- | --- |
| `recall_log` | `LiquidationEngine.VenueRecalled` (`:668`), `VenueRecallSkipped` (`:672`; reasons `banned`, `no_gas_view`, `view_revert`, `no_gas_call`, `call_revert`, `zero_delta`), `Cdp.VenueRecallSucceeded` (`:952`), `Cdp.VenueLiquidationFailed` (`:949`), `CuratorVault.RecallServed` (`:435`) |
| Live forecasts and alerts | `Cdp.positionDebt(positionId, owner)` → `venueRecallAmount` (`Cdp.sol:5098-5119`); `VaultLens.liquidityBands(vault)` (`VaultLens.sol:172`) |

---

## 8. Harness integration

### 8.1 Provenance

The oct10 harness (versions H0–H5), its price loaders and the TheGraph user-base script are **not in
`membrane-solidity`** or its git history. `docs/research-sims/`, cited by
`docs/RESEARCH-LIQ-EXIT-MODEL-SIM.md:3`, is also absent.

| Item | Location | Commit | Data vintage |
| --- | --- | --- | --- |
| oct10 harness H5 | *owner to fill* | | |
| TheGraph user-base script | *owner to fill* | | |
| E1 calibrated data | *owner to fill* | | |

The repo's own harness plan (`specs/SIMULATION_HARNESS_PROMPT.md`) is a different, unbuilt Foundry design
and is stale (it says the delay defaults to 1h, `:74`). Do not cite it as harness authority. Public
cross-checks used in this completion: kaskad PR #11 (Oct 10 Aave replay) and the Wamia repo (E4 chain
reads), §15.

### 8.2 Recall step

The recall step slots into the Membrane mechanism between breach and liquidation; the price loaders and
incumbent mechanisms stay as they are.

```mermaid
flowchart TD
    A["1 · Keeper call at block t<br/>no-delay: first call after L > M<br/>delayed: arm, cure, break or expiry call"] --> B["2 · Recall E_t<br/>CuratorVault buffer → idle → DeploymentVault queue<br/>→ Transmuter (fee 1–5%); first-come; up to the whole debt"]
    B --> C{"Cured?<br/>(D − E_t) / C ≤ M"}
    C -- yes --> C1["Commit E_t · clear any timer<br/>keeper and protocol fee from collateral · X = 0"]
    C -- no --> D{"Sell now?<br/>no-delay class, or post-recall L′ > T,<br/>or timer expired"}
    D -- yes --> E["3 · Sell the exposed slice<br/>X = R_liq(D − E_t, C) from collateral · commit E_t"]
    D -- "no: no timer" --> F["Arm the 8h timer · commit E_t · nothing sold"]
    D -- "no: timer active" --> G["Revert TimerActive<br/>E_t rolled back · nothing changes"]
    F -. next call .-> A
    G -. next call .-> A
```

Each minute the harness checks whether a keeper call happens (§4.1). At a call the vault returns what it
can deliver at that block. If that cures the position, nothing is sold. If not, a no-delay position sells
`R_liq − E` at once. A delayed position keeps only the recall made at arming until a later call cures,
the post-recall LTV breaks T, or the window expires; then it sells `R_liq − E`.

- **Replaces:** the flat venue capacity (%/hr) from H0. H5 does not model recall today.
- **Loader additions:** §7.2.
- **Borrower policy (was "controller policy"):** no on-chain controller schedules recall; its size is
  fixed by code. H0's idea (front-load at the breach price, throttle through freefall) becomes a
  **borrower-side** rule: withdraw from the `CuratorVault` and repay when LTV crosses B + δ, for
  δ ∈ {0.5pp, 1pp}. Test it against no self-action and label it borrower behaviour, not protocol.
- **Incumbent legs:** add a per-minute borrow-rate path (from `venue_state`) so SALR counts rate spikes.
  Pull each benchmark market's LLTV or e-mode LT at the event block.
- **Validation gate 1 (calibration):** with E = 0 for every venue, the harness must reproduce H5's results
  cell for cell.
- **Validation gate 2 (contract parity, P2):** the Python recall step must match the contracts on the anvil
  sandbox (`tools/sensory/sandbox/`) for four paths: a recall-only cure, a non-curing sale, a
  `TimerActive` rollback and a 24h ban. The sandbox has no venue or recall action yet
  (`tools/sensory/sandbox/actions.ts`); adding them is part of P2.
- **New outputs per cell:** the `replays` columns from `window_class` to `salr_bps` (§7.1).

---

## 9. Funnel and moat

Every looper surface is free and wallet-connected, and each ends in an action that moves the wallet one
stage closer to a position.

1. **Exit forecast on their wallet.** The recall-covered vs exposed split for their current venue: cure
   flag, E and X in dollars, with 1x/10x/100x size lines and a median plus range. It states the window
   class (a USD loop on Membrane today is no-delay).
2. **Replay of their own loop.** Their Aave or Morpho loop through E1–E4, beside a Membrane line that shows
   the exposed slice and the fees in dollars.
3. **Exit alerts via @MembraneAlertBot.** "Your venue's exit capacity fell below your position." Trigger:
   the deliverable `L_v(t)` (or `venueRecallAmount` after launch) falls below the position's R_cure at a
   2pp LTV shock. The handle, platform and owner are not in the repo (OQ-10).
4. **One article per event.** Each replay ships as an article-as-event: E4 for PT loopers, E3 for anyone
   whose USDC sat in a pinned pool.
5. **Founding cohort, if adopted.** A marketing list (not the R18 "cohort" on the board). Entry by running a
   forecast or replay, capped per wallet.

`funnel_events` tracks the stages: connect → forecast or replay → alert → cohort → position at launch.

What compounds after launch:

- **Recall log:** realized recalls on a borrower's clock (§7.3). Measured curves replace modeled ones,
  vault by vault.
- **Intent:** which venues and LTVs wallets simulate, aggregated. It shows demand for a venue before anyone
  lists it.
- **Rule-vault track record:** the constructor parameters this data chose, and what happened. It is the
  proof that brings curators in once the TVL assumption clears.

---

## 10. Build order

P0 ships the first looper article from data mostly in hand; each later phase opens behind a gate.

```mermaid
flowchart LR
    P0["P0 · First looper article<br/>H5 + recall step · E4 and E3"] --> G1{"G1"}
    G1 --> P1["P1 · Wallet surfaces<br/>all four events · forecast, replay, alerts · intent log"]
    P1 --> G2{"G2"}
    G2 --> P2["P2 · Curation inputs<br/>rule-vault parameters · recommended LTV<br/>contract parity · BTC events"]
    P2 --> G3{"G3"}
    G3 --> P3["P3 · Post-launch<br/>recall_log replaces modeled curves"]
```

| Phase | Scope | Gate to leave it |
| --- | --- | --- |
| **P0** | Calibrate H5 + recall step; §6.1 model; pool, vault queue-walk, Vault V2, PT and sUSDe models; real positions; E4 under four oracles; E3 under both rate scenarios; score; first article | **G1:** calibration gate passes (E = 0 reproduces H5 cell for cell); every exit model used by the passing cell passes validation at three blocks per event (§11 step 2); one cell passes the clean-story test; the article passes the claim constraints (§14); the hypothesis log holds every tested cell |
| **P1** | E1 and E2 replays; queued-vault model; wallet exit forecast, replay-your-loop and alerts; `intents` and `funnel_events` live | **G2:** all four events have a Membrane line, or the line is marked blocked by a named open question; every number shown on a wallet traces to `replays` / `exit_curves` keys and reproduces; the alert trigger is back-tested on E1–E4 (fires before the breach block for every breached cluster) with its calm-30-day false-alarm rate reported; per-wallet rows are internal only |
| **P2** | Recommended LTV per (collateral, `CuratorVault`); constructor parameters for new USDC-denominated rule vaults (the shipped flagship rule vault is CDT-denominated, so it cannot host recall, `DeployFullSystem.s.sol:900-904`); coverage allowlist inputs; Transmuter scenarios; anvil contract-parity gate; BTC events for the 8-Hour Carry | **G3:** contract-parity gate passes (§8.2); mainnet launch with at least one coverage-eligible `CuratorVault` allowlisted (pre-renounce ops step HP-A18, `DeployFullSystem.s.sol:900-906`); `recall_log` ingests the §7.3 events; Appendix B launch blockers fixed or waived by the owner |
| **P3** | Measured recall curves replace modeled ones; intent aggregates; rule-vault track record; curator pack | After P3, curators come in once TVL clears the threshold (OQ-6) |

Data pulls run on your side (archive RPC or indexer) and land as files through the loader contract.
The repo's fork tests already hit the exact venues (`test/DeploymentVault/L0Conformance.t.sol:145-170`,
Aave v3 Core and sUSDe); they are the base for exit-model validation.

---

## 11. Execution flow (P0)

Run P0 as a search for the wedge: every branch ends in a story to ship or a new test, never a stop.

```mermaid
flowchart LR
    S1["1 · Build<br/>calibrate H5 · exit models · real positions"] --> S2["2 · Replay<br/>E4 under four oracles · E3 under two rate scenarios"]
    S2 --> S3["3 · Score<br/>every cell vs the clean-story test"]
    S3 --> D{"A cell passes?"}
    D -- yes --> Ship["Ship the article · point the forecaster at that cluster"]
    D -- no --> L["Fallback ladder (§12)<br/>change one thing, cheapest rung first · log it"]
    L -- "rungs 1–2: re-score" --> S3
    L -- "rungs 3–7: new replay" --> S2
```

Each step has a done-when and a question to ask before moving on.

1. **Calibrate.** Add the recall step with E = 0 and rerun E1. Done when results match H5 cell for cell.
   Ask: if they don't match, what changed besides recall?
2. **Build the exit models** (§6.1 and pool, vault queue walk, Vault V2, PT, sUSDe). Done when each passes
   three blocks per event: the start block b₀, the block of minimum available (or maximum price impact)
   inside the window, and the window end. Pool and vault: on a fork, the largest non-reverting withdrawal
   equals the model within 1 token unit. AMM and DEX: every swap in the window replays exactly. Ask: does my
   "available" equal what a withdrawal actually got (Aave `Withdraw.amount`, MetaMorpho `Withdraw.assets`,
   Pendle `Swap.netSyOut`, Curve `TokenExchange.tokens_bought`)?
3. **Pick real positions.** Run the TheGraph user-base script for looper positions open at each event's
   start block. Cluster by collateral, LTV band, size and venue, and record the median holding time. Build
   each cluster's Membrane counterpart as a carry (C, D, P = D, one `CuratorVault` over the cluster's venue).
   Ask: would a looper recognize this position as theirs?
4. **Replay E4 under four oracles.**
   - (0) **Membrane's `ExpirySeriesAdapter`** as designed: banded market rate, TWAP ≥ 3600 s; a band breach
     makes the asset **unpriceable**, which halts borrows and liquidations (ESA-R1/R2,
     `docs/EXPIRY-SERIES-ADAPTER-DESIGN.md`; `contracts/oracle/ExpirySeriesAdapter.sol:17-50`). Treat the halt
     as extending W. This is the Membrane line.
   - (1) **The market's actual oracle** (the baseline that liquidated): a market-creator oracle returning
     min(900 s Pendle TWAP of ln implied rate, 6%/yr linear discount to the Dec 10, 2026 maturity). It is
     not a Morpho protocol rule. The TWAP leg was binding.
   - (2) The underlying TWAP on a fixed maturity curve.
   - (3) The underlying TWAP × a discount that follows Pendle's implied yield but moves at most a capped amount
     per hour. Set the cap to the 99th-percentile absolute hourly change in implied APY over the 30 days before
     2026-08-24, excluding hours with a single swap above 1% of pool TVL; also report the maximum.

   Pendle and Steakhouse reported that reUSD itself was unaffected; only the PT/YT market moved. Run each
   oracle through two paths: E4's real 14-minute spike, and a synthetic repricing where implied yield rises
   and stays up for days while reUSD stays flat. Run the Membrane line in each PT window class (no-delay,
   delayed 4%, autonomous 95%; OQ-7). For each, report breached positions, the exposed slice, and the largest
   gap between oracle and market price. Ask: which oracle ignores the spike but follows the repricing?
5. **Replay E3.** For each cluster, compare the Aave loop's cost at the pinned rate (variable borrow ~13.8%)
   with a Membrane carry whose P sits in a `CuratorVault` over the same Aave reserve (so P earns the ~12.4%
   supply rate and recalls ~0 during the lock). Run MR-CODE and MR-DESIGN. Ask: did any USD collateral breach
   during the lock? If not, the story is the spread, not recall.
6. **Score every cell** against the clean-story test. Pass: ship the article and point the forecaster at that
   cluster. Miss: go to the fallback ladder.

**Clean-story test.** A cell passes when all four hold:

- **Real:** the position class existed on-chain at the event.
- **Material:** if one such event lands inside a median holding period, Membrane still comes out ahead after
  the calm-period yield gap.
- **Honest:** the exposed slice, the fees and the calm-period gap sit next to the headline number, under
  MR-DESIGN.
- **One sentence:** it fits one sentence with one number a looper would repeat.

---

## 12. If there's no clean looper story

A miss is a location, not a verdict: it rules out one cell and points to the next. Change one thing at a
time, cheapest first, and rerun the clean-story test. Loopers stay the target through rung 4; every wedge must
still end in a borrower position.

| Rung | Change | Ask yourself | Output |
| --- | --- | --- | --- |
| 1 | **Segment:** re-cut the same replays by size, collateral, LTV band and venue | Which cluster lost the most per dollar, and what did those positions share? Would Membrane have changed that shared thing? | A passing cell, or near-misses ranked |
| 2 | **Metric:** days trapped, liquidation count, monitoring cost (gas, keeper and DeFi Saver fees), worst drawdown | What did loopers complain about after this event? Which complaint does Membrane remove by design? | The same replays, rescored |
| 3 | **Window:** the slow bleed, meaning negative-carry days over the last 12 months and who paid them | Which failure mode cost loopers the most in total, not the most dramatic one? | A spread-replay story |
| 4 | **Event:** add E2, utilization spikes, and E1's CEX vs on-chain marks | Which event do loopers still bring up unprompted? | A new replay |
| 5 | **Segment shift:** rekt loopers (wallets liquidated in E1–E4), PT loopers, BTC holders for the 8-Hour Carry | Who lost money in these events and is still active on-chain? | A new target cluster |
| 6 | **Offer:** one-click migration, unwind-fee rebate, alerts as the habit, a bonded spread floor for the cohort | What would make a looper move today if the mechanism edge were zero? What does staying cost them that they don't see? | An offer to test with the cohort |
| 7 | **Mechanism:** the design change that would have flipped the worst cell (first candidate: a delayed USD segment at cap ≤ 90%, w = 4%; OQ-1) | Which single change flips it? Is it already designed? What does it cost lenders and curators? | A design change, plus the replay that justifies it |

Rung 6's bonded spread floor and any rung-7 change are **new loss-bearing mechanisms**. Bonds were dropped
from CS-3 v2 (owner, 2026-09-06). Each needs an owner ruling and a `specs/CAPITAL_LOSS_SURFACE.md` row before
any handler (N2, `specs/README.md:233`). Test them as labeled counterfactual scenarios; never publish one as
Membrane's behaviour.

Rung 7 always returns an answer: the replay that justifies a design change becomes the story once the change
ships.

Rules so the agent never stalls:

- **Undecided policy:** run each option as a labeled scenario (`policy_scenario`), such as no-delay vs a
  delayed USD segment, or MR-CODE vs MR-DESIGN. Never wait on an item in §13.
- **Missing data:** use the nearest proxy (hourly snapshots under the §7.2 rule; best and worst case for an
  unvalidated model) and label it.
- **Hypothesis log:** one `hypotheses` row per test (rung, change, cell, result, verdict), so no cell runs
  twice and near-misses stay visible.
- **Stop:** at the first cell that passes. Report it with the failed cells beside it.

When stuck, ask:

- Am I measuring what loopers care about, or what Membrane is good at?
- Which loopers lost the most, and what single thing would have saved them?
- Is the answer missing, or the data? If the data, what proxy is close enough to decide?
- What is the cheapest test that would change my mind?
- Would this claim survive a skeptic choosing the window?

---

## 13. Open questions

Grounding answered three draft questions in code. Ten owner and modeling decisions remain. Each open item
has a scenario to run meanwhile, so none blocks P0. Owner-policy items should also be filed on the board
(`AGENT_BOARD.md`, via the `agent-board` skill), not in `specs/OPEN_QUESTIONS.md`.

### 13.1 Answered by code or design — model them, do not wait

- [x] **Frozen-venue recall.** An honestly illiquid venue is skipped with no ban; a venue that reports
  liquidity it cannot deliver gets its `CuratorVault` banned for 24h across all positions; Aave at 100%
  utilization reads 0 and `emergencyDivest` opens after 24h (§3.4). The policy question that remains is OQ-3.
- [x] **Venue-failure loss.** Vault depositors (the borrower-depositor included) bear it pro-rata through
  the share price; the recall shortfall is sold from collateral; any residual goes to the bad-debt waterfall.
  No curator first-loss exists on `CuratorVault` (`AlignedVaultBase.slashOnLoss` is not called;
  `contracts/vaults/AlignedVaultBase.sol:27-31,447-462`). E2's Membrane line can be modeled now. The gap
  that remains is OQ-4.
- [x] **Delay optionality.** Already optional for delayed-class positions: owner opt-in to instant mode while
  healthy (§3.1). Impossible for no-delay positions. For USD loops this becomes OQ-1.

### 13.2 Owner policy (open)

| ID | Question | Meanwhile run |
| --- | --- | --- |
| **OQ-1** | USD loops are no-delay (W = 0) under the 2026-09-17 ruling. The draft's premise was an 8h window. Keep no-delay (the dataset measures atomic recall at the breach block), or list a delayed USD segment (cap ≤ 90%, w = 4%) so the 8h story exists? | Baseline = no-delay. Counterfactual `policy_scenario = delayed_usd_segment`, never published as current behaviour |
| **OQ-2** | With a timer armed, a recall that pulls a position from above T back under T without curing reverts (`TimerActive`), so a position past T cannot be liquidated until expiry (`LiquidationEngine.sol:1576,1690`). Intended, or a defect? | Model as code; report affected cells |
| **OQ-3** | Is a 24h protocol-wide `CuratorVault` ban the right response when a venue freezes after its probe reported liquidity? One bad probe zeroes recall for every position in that vault for a day | Model the ban; report positions hit inside the 24h |
| **OQ-4** | Sticky coverage after venue loss: `coverageOf` is a principal ledger and exclusion-on-failure (T6/T10, static 14 days) is not built, so under MR-CODE debt stays zero-rated against lost capital | Show it on E2's MR-CODE line |
| **OQ-5** | Negative spread and bonds. The draft said "curator bonds pay first" and asked who posts the bond under rule-vault curation. The repo has no such seniority: bonds were dropped from CS-3 v2, the legacy curator bond is slashed only on redemption failure and paid to `RevenueDistributor` (`CuratorRegistry.sol:835-858,887-910`), and rule vaults are bond-free base tier (HP-56). Re-open bonds for rule vaults, or keep them dropped? | `policy_scenario` with and without a bonded spread floor, counterfactual only |
| **OQ-6** | The curator TVL threshold: the number and its source (go-to-market, not a protocol gate) | Use none; report the rule-vault track record against TVL |
| **OQ-7** | The PT listing class (no-delay, delayed 4%, autonomous 95%) and the `ExpirySeriesAdapter` band parameters for PT-reUSD / PT-sUSDe; the PT liquidity gate sizes the cap from Pendle depth (`docs/PT-LIQUIDITY-GATE-ADDENDUM.md`) | All three classes in E4 |
| **OQ-8** | Transmuter launch figures for the return leg: initial LP deposits (the LP floor budget), CDT inventory, `seniorRefillEscrow` | `TM-unbound` and `TM-launch` with the owner's figures when given |
| **OQ-9** | The venue classification source: where prongs 1–3 are defined (not in this repo) | §6.5 interim mapping |
| **OQ-10** | Product-side: the exit forecaster's home (the App, outside this repo), @MembraneAlertBot platform and owner, wallet-data store and retention | Hash wallets; keep per-wallet rows internal |

### 13.3 Modeling

| ID | Question | Proposal |
| --- | --- | --- |
| MQ-1 | Fill rule when recalling into a run | **Resolved:** first-come inside Membrane (code); front / pro-rata / back bounds at the external venue; contractual on queued venues (§6.3) |
| MQ-2 | SALR basis: the same capital at the user's own LTV, or each protocol at its own recommended LTV | Headline: same equity at the user's own LTV (it is the looper's question). Secondary column: each protocol at its own recommended LTV. Needs a call before G1 |
| MQ-3 | Incumbent LLTVs | Pull at the event block: Morpho `market(id).lltv` (immutable; E4 = 91.5%), Aave reserve LT and e-mode LT via `getReserveData` / e-mode config |
| MQ-4 | Keeper latency | Grid §4.1; replace with the `recall_log` distribution after launch |
| MQ-5 | M at the event | Run both the bootstrap `temp_ltv` (86–88%) and the 96% cap |
| MQ-6 | Rate scenario and the `a` path | MR-CODE and MR-DESIGN with `a-seed` and `a-track` (§4.6) |
| MQ-7 | Data conflicts and gaps | E4 borrows: read `market(id).totalBorrowAssets` for both markets at block 25,829,822 ($52.2M reported vs ~$76.8M chain-read). E3 end: first block after Apr 18 where Core USDC utilization stays below the kink (between Apr 23 and May 4). E1 USD-loop exposure: which Morpho sUSDe/USDe markets used market-price oracles on Oct 10, 2025 (if none, E1 has no USD-loop breach). E2: resolve vault and market ids per chain |

---

## 14. Claim constraints

Every public line follows these:

- **Never say the spread cannot go negative.** Under the CS-3 v2 design the borrower bears negative carry when
  the venue yields less than `a` (bounded, relative to the cheapest 9% slice; `docs/CARRY-SPINE-RISK-REVIEW.md:256-262`).
  **No bond pays it first.** Under the code on master, covered debt accrues 0% and venue losses fall
  pro-rata on vault depositors. Do not cite `docs/CARRY-SPINE-DESIGN.md:125` ("impossible by construction"):
  it predates CS-3 v2.
- **The exposed slice is sold from collateral; say so, in dollars.** A recall that cures still pays the keeper
  and protocol fee from collateral; say that too.
- **Borrow cost is not 0%.** Quote MR-DESIGN. If quoting the code, list what deploying costs: protocol and
  curator legs out of venue yield, the 1–5% Transmuter fee on recall, liquidation fees.
- **Four events are scenarios, not probabilities.**
- **Never promise a USD loop an 8h window on Membrane.** Launch USD collateral is no-delay. Any 8h line is
  labeled with its class.
- **Say that recall closes the loop.** Recall pulls up to the whole debt at breach, so a cured position is
  de-levered, not restored.
- **Name the venue chain:** the `CuratorVault`, then the external venue under it.

---

## 15. Sources

**Membrane code and docs** (master `32056e97`): every `file:line` above. Key anchors:
`contracts/LiquidationEngine.sol` (Step 1.5 venue recall, recall-only lane, `_immediateThreshold`,
`_getRepayQuantities`), `contracts/Cdp.sol` (`liquidate`, `registerDeploymentVenue`,
`markVenueLiquidationFailed`, `_accruePosition`), `contracts/Collateral.sol` (`_noDelay`, `maybeOnboard`),
`contracts/vaults/CuratorVault.sol` (`retrievableCdt`, `repayUserDebt`), `contracts/vaults/DeploymentVault*.sol`,
`contracts/Transmuter.sol` (`transmute`), `script/DeployFullSystem.s.sol` (launch listings),
`specs/AUTONOMOUS_COLLATERAL.md` §11, `docs/CS3-CONTAINMENT-DESIGN.md`, `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md`,
`AGENT_BOARD.md` START HERE.

**External contract sources** (read at HEAD on 2026-10-04): aave-dao/aave-v3-origin `8305565ae3`;
morpho-org/morpho-blue `8e26ca6a8d`, morpho-blue-irm `b9a580635f`, metamorpho-v1.1 `3b17547ee4`,
public-allocator `4e28094407`, vault-v2 `30ca75f6ab`; euler-xyz/euler-earn `ea3dacc05f`; pendle-finance/
pendle-core-v2-public `87685c89d0`; ethena-labs/bbp-public-assets `f3e56d5f06`; curvefi/stableswap-ng
`911b5b45e4`; maple-labs/withdrawal-manager-queue `2382e40633`; ethereum/ERCs ERC-7540; bgd-labs/aave-address-book
(`src/AaveV3Ethereum.sol`); duneanalytics/spellbook `5f54fcf41b`.

**Event sources.** "fetched" = read in full; "indexed" = known from search-indexed text only (the completion
session's egress proxy blocked news sites).

- **E4:** Crypto Daily, "PT-reUSD Slide Sparks $36.14M in Morpho Liquidations",
  https://cryptodaily.co.uk/2026/08/pt-reusd-morpho-liquidations-36m (indexed) · The Defiant, "Pendle oracle move
  liquidates $36 million", https://thedefiant.io/news/defi/pendle-oracle-move-liquidates-usd36-million (indexed) ·
  CryptoRank, "Pendle Clarifies reUSD Liquidations", https://cryptorank.io/news/feed/2af08-pendle-reusd-liquidations-pt-price-drop-oracle
  (indexed; source for "reUSD unaffected") · Coin Academy, https://coinacademy.fr/actu/defi-chute-3-pt-reusd-morpho-liquidations/
  (indexed; reports $36.4M) · Wamia replay repo (market ids, oracle, txs, liquidation reconciliation),
  https://github.com/HediKharouf0/Wamia @ `f54a161` (fetched).
- **E3:** CoinDesk, Kelp DAO exploit, https://www.coindesk.com/tech/2026/04/19/2026-s-biggest-crypto-exploit-kelp-dao-hit-for-usd292-million-with-wrapped-ether-stranded-across-20-chains
  (indexed) · CoinDesk, "The $13 billion DeFi wipeout in two days", https://www.coindesk.com/markets/2026/04/20/defi-tvl-drops-more-than-usd13-billion-in-two-days-following-kelp-dao-hack
  (indexed; source for $13.21B) · The Block, https://www.theblock.co/post/398577/circle-chief-economist-floats-higher-usdc-rates-on-aave-amid-kelpdao-fallout
  (indexed) · Aave governance ARFC, https://governance.aave.com/t/arfc-improve-liquidity-buffer-for-usdc-on-aave-v3-ethereum-core-raise-slope-2-lower-optimal-utilization/24684
  (indexed) · Kiln status, https://status.kiln.fi/incidents/01KPN7ACX5K88ETEJGYYF51SKB (indexed; off-peg by May 4) ·
  Dwellir, https://www.dwellir.com/blog/state-of-defi-april-2026 (indexed; says "$13 billion").
- **E2:** The Block, "Stream Finance halts withdrawals and deposits after $93 million loss disclosed",
  https://www.theblock.co/news/ecosystems/2025-11-04-stream-finance-halts-withdrawals-93-million-loss-377400 (indexed) ·
  Decrypt, "Stream Finance Stablecoin Plunges 77% After Protocol's Fund Manager Loses $93 Million",
  https://decrypt.co/347285/stream-finance-stablecoin-plunges-77-protocol-fund-manager-loses-93-million (indexed) ·
  The Block, "Analysts map $285M in potential exposure", https://theblock.co/post/377491/analysts-map-285m-in-potential-exposure-across-defi-after-stream-finances-93m-loss
  (indexed) · Arbitrum forum, https://forum.arbitrum.foundation/t/update-stream-finance-xusd-situation-and-impact-assessment/30206
  (indexed) · MEV Capital on X, https://x.com/MEVCapital/status/1988581694476071222 (indexed).
- **E1:** the oct10 harness's calibrated data (Chainlink rounds, Aave and Morpho liquidation events, USDe
  trades, Curve depth; location §8.1) · Amberdata, https://blog.amberdata.io/how-3.21b-vanished-in-60-seconds-october-2025-crypto-crash-explained-through-7-charts
  (indexed; source for the CEX 70%/40 min figure) · 21Shares, https://www.21shares.com/research/why-did-ethenas-stablecoin-remain-stable-onchain-but-depegged-on-binance
  (indexed) · kaskad Oct-10 Aave replay, https://github.com/mryavascann/kaskad/pull/11 @ `ae1a3e5` (fetched) ·
  Ethena dynamic cooldown, https://x.com/ethena/status/2032124964644798525 and
  https://governance.aave.com/t/llamarisk-insights-ethena-susde-dynamic-cooldown/24305 (indexed).

---

## Appendix A — Completion log (draft → completed)

| # | Draft text | Change | Evidence |
| --- | --- | --- | --- |
| A1 | W "is 8h, or less if LTV passes the hard trigger (liq_LTV × 1.04)" for USD loopers | W by class; USD loops are no-delay (W = 0); T = M·(1+w) with w per asset | §3.1; `DeployFullSystem.s.sol:256-271,1127`; `Collateral.sol:348,424-432` |
| A2 | "Each minute, funds the venue returns repay debt" | Recall at discrete keeper calls; mid-window non-curing recall rolls back | §3.2; `LiquidationEngine.sol:1690` |
| A3 | R = repayment to borrowable LTV; `X = R(1 − RC)`; `RC = min(1, E/S)` | R_cure, R_liq, step X, RC = E/(E+X), code form of X | §4.3; `LiquidationEngine.sol:1623,2663-2737` |
| A4 | "Every Membrane position in a venue recalls at once … pro-rata" | First-come per position, up to min(claim, D); only losses pro-rata | §3.3, §4.4; `CuratorVault.sol:1398-1404` |
| A5 | Adapter rows as Membrane recall paths (PT AMM, sUSDe DEX) | Split: §6.1 Membrane recall; §6.2 external models feed DV liquidity, incumbents and the collateral sale | `specs/AUTONOMOUS_COLLATERAL.md` §11.8.3; `DeploymentVaultUSDe.sol:143-148` |
| A6 | Pool capacity "supply minus borrows" | `virtualUnderlyingBalance`; borrowers compete too | aave-v3-origin `ReserveLogic.sol:163-165` |
| A7 | Vault row "Morpho, Euler vaults" | Split queue walk vs Vault V2; V2 reads 0 through the DV | vault-v2 `VaultV2.sol:708-715` |
| A8 | "Transmuter band and cap" | No band: 1:1, fee 1–5% by utilization, LP floor budget, inventory | §3.3; `Transmuter.sol:2019-2027,2085-2087,2385-2405` |
| A9 | sUSDe "7-day cooldown" as a constant | Dynamic 1–7 days since mid-March 2026; read per block | §5 |
| A10 | E1 "70% of liquidations in 40 minutes" | Labeled CEX; on-chain Aave Core 99.1% of debt in 40 min; USD loops did not breach | §5 |
| A11 | E4 "2.8% move under a 15-min TWAP oracle"; "Morpho's lower-of rule" | 2.8% is the PT spot move; the oracle moved −0.51% at the first liquidation; the lower-of oracle is the market creator's; added Membrane's ESA as oracle 0 | §5, §11 step 4 |
| A12 | E3 "Apr 18–24", "roughly 14%" | End unknown (Apr 23–May 4); 14% is the borrow APR, supply ~12.4% | §5 |
| A13 | E2 "Nov 3–8", single chain implied | Nov 2–12, multi-chain, $285M across xUSD/xBTC/xETH | §5 |
| A14 | "This data sets their venue allowlist, caps and per-venue safe LTV" | Picks constructor parameters of new rule vaults and a recommended borrower LTV; LTV is per collateral | §1; `RotationStrategist.sol:8-31` |
| A15 | "Curators arrive only above a TVL threshold" | Go-to-market assumption, not a gate; OQ-6 | `CuratorRegistry.sol:130` |
| A16 | "Negative spread is a seniority claim: curator bonds pay first"; bond-funding question | Replaced; bonds to OQ-5 | §14; `AGENT_BOARD.md` START HERE |
| A17 | "Borrow cost is not 0%" with "Model Membrane's borrow rate as designed" | Two labeled rate scenarios | §4.6 |
| A18 | Open questions "Venue-failure loss", "Frozen-venue recall", "Delay optionality" | Answered by code or design; residual policy in OQ-3, OQ-4, OQ-1 | §13.1 |
| A19 | "v0" for three things; "v5" | H0–H5 harness versions; P0–P3 phases | §2 |
| A20 | "Controller policy … front-loading" | No on-chain controller; becomes a borrower-side self-repay rule | §8.2 |
| A21 | Three embedded diagrams missing | Recall step (§8.2), build order (§10), P0 execution (§11) | — |
| A22 | Schema: eight tables, no types | Twelve tables with keys and units; loader contract; post-launch event sources | §7 |
| A23 | `recall_log.blocks_to_fill` | Recall is one transaction: `call_kind`, `seconds_since_breach` | §7.1 |
| A24 | 1x/10x/100x without a base; three slippage levels unnamed | Base = cluster median draw; 10/50/200 bps vs NAV | §4.4, §6.4 |
| A25 | "Prong 2 of the venue classification" | Not in repo; interim mapping; OQ-9 | §6.5 |

---

## Appendix B — Repo findings surfaced while grounding (not spec changes)

| # | Finding | Evidence | Effect on this dataset |
| --- | --- | --- | --- |
| B1 | `DeploymentVaultAaveV3._venueLiquid` uses `USDC.balanceOf(aToken)`, not Aave's `virtualUnderlyingBalance`. Any donation lifts the probe above what `withdraw` can pay; the over-sized withdraw reverts inside try/catch and the DV recalls **0** while real liquidity exists. If the `CuratorVault` then delivers 0 after probing liquidity, it is banned 24h | `contracts/vaults/DeploymentVaultAaveV3.sol:43-56`; aave-v3-origin `ReserveLogic.sol:163-165` | Model both the code probe and the corrected probe (§6.1) |
| B2 | `DeploymentVault4626._venueLiquid` uses `venue.maxWithdraw`, which Morpho Vault V2 hard-codes to 0, so a DV over a Vault V2 recalls nothing | `DeploymentVault4626.sol:51-53`; vault-v2 `VaultV2.sol:708-715` | `membrane_reachable = false` for V2 venues |
| B3 | A `susde` DV over real sUSDe (asset USDe) cannot be created by the factory: the deposit token must be USDC or CDT. The only test uses a CDT-asset mock | `DeploymentVaultFactory.sol:322-324`; `test/DeploymentVault/USDe.t.sol:21,39` | sUSDe stays an incumbent and collateral-sale model until fixed |
| B4 | `CuratorAllocator` requires an 18-decimal paired asset; real 6-dec USDC blocks the deposit route (board O4, open) | `contracts/CuratorAllocator.sol:69-71` | G3 launch blocker |
| B5 | Post-recall T test can block liquidation past T until expiry | §3.2; OQ-2 | Owner question |
| B6 | Doc drift: `specs/SIMULATION_HARNESS_PROMPT.md:74` (delay 1h); `docs/research-sims/` absent though cited; `specs/CAPITAL_LOSS_SURFACE.md:272` says E4 had no bad debt "because the discount-curve leg held" (a min() leg cannot hold a price up, and it was not binding); board node 4.11 "containment flow has NOT been designed" is stale (`docs/CS3-CONTAINMENT-DESIGN.md` is implemented); `specs/verbose/01-credit-core.md:2347-2349` describes the recall-only fee base wrongly; `DEFAULT_LIQUIDATION_DELAY_S` (`LiquidationEngine.sol:401`) is unused | as cited | Do not cite these as authority |
