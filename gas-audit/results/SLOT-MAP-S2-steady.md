# SLOT MAP — `S2_bandBreach_steady` (and `S1r_bandBreach_registryWired_steady`)

**Branch** `feat/liqqueue-tier-bitmap` @ `5dd3ed9c` (R1 tier bitmap landed) · **Date** 2026-09-16
**Baseline** S2 steady cold `--isolate` = **775,517** gas (GAS_AUDIT §8), refund 104,800.
**Source data** `slots-S2_bandBreach_steady.jsonl` (467 storage accesses, execution order),
`slots-S1r_bandBreach_registryWired_steady.jsonl` (499), produced by
`GasAttribution.slotsStart()/slotsStop()` + `test_slots_*` in
`test/gas-audit/MembraneLiquidateGas.t.sol`, mapped by `gas-audit/tools/slot_map.py`.

> **Nothing under `contracts/` was changed.** This document is measurement + proposals only.

---

## 0. Method and its validation

Every storage access of the measured `Cdp.liquidate` call is dumped in execution order with
`{seq, depth, ctx, label, account, slot, isWrite, prev, new, cold}`. Slots are attributed by
generating candidates from `forge inspect <C> storageLayout --json`:

```
plain      slot                                -> label
struct     base + memberSlot                   -> member
mapping    keccak256(key32 ‖ slot32)           -> value      (over the scenario key universe)
dyn array  keccak256(slot32) + i·elemSlots     -> element i  (length lives at `slot`)
```

Key universe: actor addresses (`ALICE 0x1111`, `KEEPER 0x4444`, `BIDDER 0x5555`,
`PRIMER_* 0x6666/0x7777`, `OWNER 0xA11CE`, `GOV 0xB0B`) + every labelled contract address;
`uint` keys 0..63 (position ids 1/2, premium tiers 0..30, array indices); `bytes32("WETH")`,
`bytes32("CDT")`, …; `keccak("MINTER_ROLE"/"BURNER_ROLE")`; composite keys
`keccak(abi.encode(pid, owner))` etc.

**Gas per access** is computed with the full EIP-2929 / EIP-2200 / EIP-3529 model
(cold SLOAD 2,100 · warm 100 · SSTORE_SET 20,000 · SSTORE_RESET 2,900 · dirty 100 ·
clear refund 4,800 · restore-to-original refund 19,900 / 2,800), tracking `original` and
`current` per slot.

> **Model validation:** the modelled refund total is **104,800** — *exactly* the
> `vm.lastCallGas().gasRefunded` the harness measured for S2. Same for S1r (104,800).
> The per-slot gas numbers below are therefore not estimates; they are the EVM's own
> arithmetic applied to a recorded access trace.

**Headline:** modelled storage gas for S2 steady = **644,300 gross / 539,500 net of refunds**,
against a 775,517-gas transaction. **Storage is ~70% of the net cost of a Membrane
liquidation** (83% of gross). Calls, memory, events and compute are the other 30%.

### 0a. Attribution coverage

| contract (label) | accesses | attributed | unattributed |
|---|--:|--:|--:|
| Cdp (`cdp`) | 228 | 228 | 0 |
| LiqQueue (`liqQueue`) | 75 | **74 auto + 1 by hand** | 0 |
| LiquidationEngine (`engine`) | 67 | 67 | 0 |
| Debt (`debt`) | 24 | 24 | 0 |
| MembraneToken WETH (`weth`) | 23 | 23 | 0 |
| LiquidationEscrow (`escrow`) | 17 | 17 | 0 |
| Collateral (`collateral`) | 12 | 12 | 0 |
| MembraneToken CDT (`cdt`) | 6 | 6 | 0 |
| SystemDiscounts / LtvDisco | 2 / 2 | 2 / 2 | 0 |
| price stub (`oracle`) | 11 | 0 | **11** |
| **S2 total** | **467** | **456 + 1** | **11** |
| *S1r adds:* LqProfileRegistry | 22 | 22 | 0 |
| *S1r adds:* Transmuter | 2 | 0 | **2** |
| **S1r total** | **499** | **488 + 1** | **13** |

Unattributed remainder:

| slot | account | pattern | why unresolved |
|---|---|---|---|
| `0x8d591c72…8fe7` | LiqQueue | 1 write, `0→x`, cold, seq 266 | `epochScaleSum[_epochScaleKey(asset, premium, epoch, scale)]` (`LiqQueue.sol:2036` / `:2140`, key builder `:2403`) — a 4-tuple `keccak` key outside the generator's key universe. Attributed **by hand** from the write site and sequence position; cost 22,100. |
| 3 slots × 11 accesses | `oracle` | 3 cold + 8 warm reads | the fixture's `RW_Oracle` one-SLOAD price **test stub** (`test/RealWiringFixture.sol`), not a production contract — no `storageLayout` exists. Production shape is measured separately as S7d (+60,022 over the stub). |
| 1 slot × 2 accesses | Transmuter (S1r) | 1 cold + 1 warm read | `Transmuter` layout inspected, but the slot is inside a nested mapping whose key is a runtime-derived tranche id; 2,200 gas, not material. |

---

## 1. S2 steady — per contract

Ranked by gross storage gas. `net` = gas − refund. Full 137-row tables in §5.

| contract | slots | gross | **net** | refund | share of 539,500 net |
|---|--:|--:|--:|--:|--:|
| **Cdp** | 55 | 223,600 | **181,000** | 42,600 | 33.6% |
| **LiquidationEngine** | 27 | 171,800 | **157,800** | 14,000 | 29.2% |
| **LiqQueue** | 19 | 93,800 | **91,000** | 2,800 | 16.9% |
| Debt | 11 | 49,900 | **30,000** | 19,900 | 5.6% |
| WETH (MembraneToken) | 5 | 43,400 | **23,500** | 19,900 | 4.4% |
| LiquidationEscrow | 5 | 22,900 | **17,300** | 5,600 | 3.2% |
| Collateral | 6 | 13,200 | 13,200 | 0 | 2.4% |
| CDT (MembraneToken) | 3 | 12,200 | 12,200 | 0 | 2.3% |
| price stub | 3 | 7,100 | 7,100 | 0 | 1.3% |
| SystemDiscounts | 2 | 4,200 | 4,200 | 0 | 0.8% |
| LtvDisco | 1 | 2,200 | 2,200 | 0 | 0.4% |
| **total** | **137** | **644,300** | **539,500** | **104,800** | |

### 1a. Cdp — variable groups

| group | slots | gross | net | code site(s) | does the liquidation need it? |
|---|--:|--:|--:|---|---|
| `_positions[2]` header + arrays (`position_id, owner, exists, borrowAsset, lastAccrued, pending_interest, total_interest_accrued, coveredAtLastAccrual, deployedTo.length, {collateral_assets, rate_segments, peg_rate_segments}.length`) | 12 | 74,500 | 54,600 | ptr `Cdp.sol:2000`; accrual `:4918-4990`; `_loadMemPosition` `:4686-4700`; partial `:2301-2391` | **Yes** — this is the position. But 44 of the accesses are *repeat warm reads of three `.length` slots* (see **C11**). |
| `_positions[2].collateral_assets[0].*` (7 unpacked fields) | 7 | 21,000 | 21,000 | `:4770`, `:5219`, `:2375-2390`, `:4622-4623` | **Yes.** GAS_AUDIT §3 already notes `CAsset` is 7 slots; cold either way, so packing helps deposit, not liquidation. |
| `_positions[2].rate_segments[0].{amount,rate}` | 2 | 8,100 | 8,100 | `:5000-5007`, `:2331-2340` | Yes (per-position rate segments are the mechanism). |
| `repayPropagation.{targetOwner,targetPositionId,caller,totalRepaid,active}` | 5 | 36,700 | **16,800** | write `:2072-2078` and `:2186`; decl `:410` | **NO — nothing reads it.** `grep -rn repayPropagation contracts/` returns only the two write sites and a comment. 2 of the 5 writes are **no-ops**. → **C2** |
| invariant-config snapshot (`owner, governance, liqFee, affiliateFeeMax, liquidationStatLimit, liquidationStatsLength, pendingBadDebt`) | 7 | 17,800 | 17,800 | `_checkCollateralRateAlignment` `:4557-4561`, `:4569`, `:4533` | Needed *by the in-line invariant predicate*, not by the liquidation. 6 separate cold slots for 5 small scalars. → **C3** |
| supply-cap bookkeeping (`supplyCapIndex[WETH], supplyCaps.length, supplyCaps[0].{asset_denom,cap,current,debt_total}`) | 6 | 19,200 | 19,200 | read `:4535-4540`; write `:2367-2368`, `:2386-2387`; `supplyCapIndex` re-read `:2266, :2281, :2366, :2385` | The two writes are semantic (cap headroom must fall). The 4 `supplyCapIndex` reads and the 4-slot unpacked `SupplyCap` are not. → **C9** |
| freeze / custody probe state (`observedFrozen[2][WETH], isCustodiedDenom[WETH], custodyOf[2], assetToken[WETH], freezeTimer`) | 5 | 11,900 | 11,900 | `_isFrozenFor` `:3486-3491`, called from `:2030`, `:2111` and inside `positionCollateral`; `freezeTimer` `:2005` | Load-bearing per the USDC custody ruling, but the verdict is recomputed ≥3× per call. 14 of 19 accesses are warm repeats. → **C12** |
| organ pointers + denoms (`oracle, debtContract, collateral, systemDiscounts, liquidationEngine, deploymentVaultFactory, cdtDenom, creditPriceSnapshot`) | 8 | 19,100 | 19,100 | `:4768/:5217`, `:4984/:3743`, `:4537/:4632`, `:4967`, `:2045-2126`, `:4897`, `:5177` | Yes, but each is a full 32-byte slot holding a 20-byte address; 7 cold reads. → **C7** |
| `totalBorrowedAgainstAsset[WETH]`, `collateralRateAssurance[WETH]` | 2 | 10,000 | 10,000 | `:2363-2365`, `:2382-2384` | Yes (per-asset accounting). |
| OZ `ReentrancyGuard` (ERC-7201 namespace) | 1 | 5,100 | 2,300 | `nonReentrant` on `Cdp.liquidate` | Yes as a guard; no as *persistent* storage. → **C8** |

### 1b. LiquidationEngine — variable groups

| group | slots | gross | net | code site(s) | needed? |
|---|--:|--:|--:|---|---|
| **`_stats` ring append** (`_stats.length`, `_stats[1].{blockTime,positionId,positionOwner,debtRepaid,timerStartedAt}`) | 6 | **96,000** | **96,000** | `_appendStat` `LiquidationEngine.sol:2444-2452`, called from `:776, :1374, :1439, :2082`; `LIQUIDATION_STATS_CAP = 500` at `:339` | **NO on-chain reader.** Only `statsLength()` `:850` and `statAt()` `:856`, both `external view`; no lens contract surfaces it. 4 of the 6 writes are `0→x` at 20,000 each because the ring has not wrapped — **the first 500 liquidations of any deployment pay 96k each**, ~26k after wrap. → **C1** |
| `_lastResult.*` (5 scalars + 2 arrays: `positionId, owner, debtRepaid, fullyLiquidated, remainingDenoms[.length,0], remainingAmounts[.length,0]`) | 8 | 41,900 | **30,700** | write `:915`, `:972-978`, `:1008-1016`; read back by `Cdp.sol:2126` → `lastLiquidationResult()` `:1026` | **Load-bearing today**, but only because the engine cannot return a value to Cdp. Measured churn 30.7k net — GAS_AUDIT R2 estimated 25k. → confirms **R2** |
| engine config (`positionView, liqQueue, cdtToken, feeExtractor, protocolFeeRecipient, liqFee, liqDebtMinimum, residualDustValue, creditDenom`) | 9 | 19,600 | 19,600 | decls `:397,:413,:423,:435,:441,:444,:452,:460,:463`; reads `:1083,:1155,:1309,:1865 / :1680,:1717 / :1157 / :1538,:1567,:1681,:1761,:1859,:1994 / :1570 / :2421 / :976,:2074,:2158 / :2079,:2172` | Yes, but **9 cold SLOADs for 9 separate slots** holding 5 addresses + 3 small uints + 1 bytes32. → **C6** |
| `lastLiquidationTimestampForAsset[WETH]` | 1 | 5,000 | 5,000 | write `:1003` | **Load-bearing** — read on-chain by `LtvDisco.completeUnstake()` (`contracts/LtvDisco.sol:967-972`, state-changing, gates `revert LiquidationLockout`). **GAS_AUDIT R6 must NOT drop this one.** |
| `_timers[key(ALICE,2)].active`, `_instantMode[key]` | 2 | 4,200 | 4,200 | `:1332`, `:1338` | Yes (delay/band mechanism). Confirms R12: 1 packed slot, 1 cold read on the breach path. |
| OZ `ReentrancyGuard` | 1 | 5,100 | 2,300 | `nonReentrant` on `liquidate` | → **C8** |

### 1c. LiqQueue — variable groups

| group | slots | gross | net | code site(s) | needed? |
|---|--:|--:|--:|---|---|
| `slots[WETH][1].{sumSnapshot, productSnapshot, totalBidAmount, bids.length, currentEpoch, currentScale}` + `epochScaleSum[…]` | 7 | 61,000 | 61,000 | `_drainSlot` `:2021-2079`, `_partialDraw` `:2106-2183`, `epochScaleSum` `:2036`/`:2140` | **Yes** — read back by `claimLiquidations()` → `_accrueBid` `:1682` → `_calculateLiquidatedCollateral` `:1989,:1998`. This is the mechanism. |
| **`queues[WETH].maxPremium`** | 1 | **5,900** | 5,900 | loop bounds `:1437`, `:1497`; `_rangeMask` args `:1436`, `:1494`, `:1465` | 1 cold + **38 warm** reads: it is re-SLOADed on *every iteration* of both `0..maxPremium` walks. → **C10** |
| `activeTierMask[WETH]`, `waitingTierMask[WETH]` | 2 | 4,300 | 4,300 | R1 index, `:1436`, `:1494` | Yes — this is R1 and it is cheap (4.3k buys the 154k saving). |
| queue/config pointers (`config.positionsContract, collateralToken[WETH], lqRegistry, lqTransmuter, queues[WETH].{exists,bidThreshold}`) | 6 | 13,200 | 13,200 | `:1390`, `:1407`, `:1455`, `:1460`, `:1391` | Yes. `exists` is re-read by `_checkInvariantsForQueue` `:2457`. |
| invariant config (`owner, governance, config.maximumWaitingBids`) | 3 | 6,600 | 6,600 | `_checkInvariants` `:2419-2424` **and** `_checkInvariantsForQueue` `:2456-2469` (called `:1604`) — the latter calls the former, so all three are read **twice** | Needed by the predicate only. → **C3** |
| OZ `ReentrancyGuard` | 1 | 5,100 | 2,300 | `nonReentrant` on `liquidate` | → **C8** |

### 1d. Debt, Escrow, tokens, Collateral

| group | slots | gross | net | code site(s) | needed? |
|---|--:|--:|--:|---|---|
| **Debt `_checkInvariants()` config snapshot** (`basket.debt_cap, basket.base_interest_rate, borrow_limit_pct, borrowWindow.{window_start, minted_at_window_start, minted_in_window}, owner, governance`) | 8 | **17,100** | 17,100 | `Debt.sol:452-466`, run on *every* Debt entrypoint; the liquidation enters Debt 5× | **NO** — the liquidation only *decreases* `cdt_minted` (`Debt.sol:358-363`) and moves revenue. The borrow cap / daily-window / rate predicates cannot be newly violated by a decrease. 57% of Debt's storage gas. → **C3** / **C5** |
| Debt ledger (`basket.{cdt_minted, pending_revenue, last_accrued}`) | 3 | 32,800 | 12,900 | `:360`, `recordAccruedInterest`, `settleRevenue` | Yes. `pending_revenue` is written `0→x` then `x→0` inside the same tx (net 2,500, gross 22,400) — the write-then-clear is real, not avoidable without R8. |
| Escrow `collateralHeld[weth]`, `ordinaryEscrowTotal`, `biddingEscrowTotal`, `queue`, guard | 5 | 22,900 | 17,300 | `LiquidationEscrow.sol:251-252`, `:262-263`, `:269-274`; tripwires `_assertCdtBacked` `:154`, `_assertCollateralBacked` `:161` | Yes (same-tx solvency tripwire, genuinely read back). `biddingEscrowTotal -= 0` is a **no-op write** on this path; `collateralHeld[weth]` is re-read by the tripwire one line after being written (`:274` then `:161/:276`) although `held` is already in scope. |
| WETH `_balances[{cdp, KEEPER, OWNER, liqQueue, escrow}]` | 5 | 43,400 | 23,500 | stock OZ `ERC20._update` (`lib/openzeppelin-contracts/…/ERC20.sol:176-204`) | `_balances[liqQueue]` is `0→x` then `x→0` in the same tx — **the redundant LiqQueue custody hop**, gross 22,300 / net 2,400 + a 7,972-gas `transfer` frame. Confirms **R4a**. `_balances[cdp]` carries **8 warm reads** = the `balanceOf` tripwires around `pullFee`. |
| CDT `_balances[escrow]`, `_totalSupply`, `_roles[BURNER_ROLE].hasRole[escrow]` | 3 | 12,200 | 12,200 | `burn` `contracts/lib/Tokenfactory.sol:53` → `AccessControl.sol:76-78` | `MembraneToken` adds **no** transfer hook, blacklist or pause storage — it is stock OZ ERC20 + `AccessControl` (`Tokenfactory.sol:38-56`, zero own storage vars). The only membrane-specific cost is **one cold role SLOAD (2,100) per `burn`**. The 6 reverted `isBlacklisted`/`isBlackListed` probes are *not* in the token — they are `AssetFreezeList.isFrozen` (`contracts/lib/AssetFreezeList.sol:33-37`) probing the collateral asset. → see **C13** |
| Collateral `assets[WETH].{denom,temp_ltv,max_threshold_to_delay,oracle_source}`, `assetExists`, `discoOracle` | 6 | 13,200 | 13,200 | `currentMaxLTV` ×2 | Yes; R11 already removes the second (warm) call. |

---

## 2. S1r (production shape: `LqProfileRegistry` backstop wired) — delta only

S1r adds **32 accesses / +47,300 gross storage gas** over S2 (691,600 vs 644,300); measured
transaction cost 855,126 vs 775,517 (+79,609).

| contract | S2 gross | S1r gross | Δ | what it is |
|---|--:|--:|--:|---|
| **LqProfileRegistry** | — | **38,300** | **+38,300** | the per-call *draw session* |
| LiqQueue | 93,800 | 98,400 | +4,600 | `lqRegistry`/`lqTransmuter` pointers + `slots[WETH][0].bids.length` (the registry-wired walk stays full by design, `LiqQueue.sol:1494`) |
| CDT | 12,200 | 14,400 | +2,200 | extra balance touch on the pot leg |
| Transmuter | — | 2,200 | +2,200 | 1 cold read |

**`LqProfileRegistry` breakdown — 38,300 gas, 8 slots, and 9 of its 22 accesses are no-op SSTOREs:**

| variable | slots | gross | writes | code site |
|---|--:|--:|---|---|
| `_drawPremium` | 1 | 22,200 | 1× `0→x`, **1× no-op** | `LqProfileRegistry.sol:1073`, opened `:1479` |
| `_drawV.length`, `_drawP.length` | 2 | 4,800 | **4× no-op** | `:1070-1071`, `delete` `:1476-1477` and `:1611-1612` |
| `_drawOpen`, `_drawAsset` | 2 | 4,700 | **4× no-op** | `:1074`, `:1072`, `:1478-1480`, `:1613` |
| `biddingEscrowTotal`, `lqPot`, `liquidator` | 3 | 6,600 | — | reads |

The draw session is **opened at `:1476-1480` and closed at `:1611-1613` inside the same call**.
It is, by construction, intra-transaction state living in persistent storage. → **C7**

Everything in §1 applies unchanged to S1r: Cdp (223,600), engine (171,800), Debt (49,900),
WETH (43,400), escrow (22,900) are byte-identical between the two scenarios.

---

## 3. Ranked NEW reduction candidates

Scale: **S** < 1 day, **M** = days, **L** = interface/spec refactor.
Risk: **none** = no observable change to what any borrower/bidder/keeper receives;
**review** = observable but non-economic (ABI, events, spec mirrors, defence-in-depth).
Savings are **net of refunds** against S2 steady = 775,517 (the S2 refund 104,800 is far below
the EIP-3529 cap of 155,103, so refunds are fully realised and net is the right unit).

| # | candidate | saving | size | risk | file:line |
|---|---|--:|---|---|---|
| **C1** | **Stop persisting the `_stats` ring.** Emit `StatsAppended` (already emitted) and delete the array write. Measured: 6 slots, **96,000 gas**, of which 88,400 is four `0→x` SSTOREs — and it stays 96k for the **first 500 liquidations of a deployment** (`LIQUIDATION_STATS_CAP = 500`), dropping to ≈26k only after the ring wraps. No on-chain reader exists: `statsLength()`/`statAt()` are `external view`, no lens surfaces them. *(This is GAS_AUDIT R6, but R6 estimated −30k — the measured figure is 3.2× that, and R6's other item, `lastLiquidationTimestampForAsset`, must NOT be dropped: `LtvDisco.completeUnstake` reads it on-chain.)* | **−96,000** (−26,000 post-wrap) | S | **review** — Quint mirrors `liquidation_stats` (`qnt:153-156`); `statAt`/`statsLength` are ABI | `LiquidationEngine.sol:2444-2452`, cap `:339`, readers `:850`, `:856`; reader-sweep negative across `contracts/`, `contracts/lens/` |
| **C2** | **Delete `Cdp.repayPropagation` (write-only state).** 5 slots written every liquidation — `targetOwner` 5,000, `targetPositionId` 5,000, `caller` 2,200 (**no-op**), `totalRepaid` 2,200 (**no-op**), `active` 0→x→0 2,400 net. `grep -rn "repayPropagation" contracts/` returns **only the two write sites and a comment**. | **−16,800** | S | **review** — it is `public`, so the auto-getter leaves the ABI; nothing in `contracts/` or `contracts/lens/` reads it | `Cdp.sol:410` (decl), `:2072-2078`, `:2186` |
| **C3** | **Pack the Debt / Cdp / LiqQueue *invariant-config* scalars into one slot each.** Three contracts snapshot their config from separate cold slots on every entrypoint: Debt 8 slots / 17,100 (`Debt.sol:452-466`), Cdp 7 slots / 17,800 (`Cdp.sol:4557-4561`, `:4569`, `:4533`), LiqQueue 3 slots / 6,600 read **twice** — 18 slots / 41,500 in total (`:2419-2424` + `:2456-2469`). Suggested packs: Debt `{debt_cap uint128, borrow_limit_pct uint64, base_interest_rate uint64}` + `BorrowWindow{window_start uint64, minted_at_window_start uint96, minted_in_window uint96}`; Cdp `{liquidationStatLimit uint32, liquidationStatsLength uint32, liqFee uint96, affiliateFeeMax uint96}` (32 B exactly). | **−16,800** (8 fewer cold SLOADs) | M | **none** (layout-only; contracts are pre-launch and non-upgradeable) | `Debt.sol:452-466`; `Cdp.sol:418,421,424,428` (decls), `:4557-4569`; `LiqQueue.sol:2419-2424`, `:2456-2469` |
| **C4** | **Move the `LqProfileRegistry` draw session to transient storage (EIP-1153).** `_drawV/_drawP/_drawAsset/_drawPremium/_drawOpen` are opened and closed inside one call; 38,300 gas and **9 no-op SSTOREs** on the production (S1r) shape. `prague` is already the EVM target. | **−30,000** (S1r only; 0 on S2) | S/M | **none** — the session cannot span transactions by construction (`revert NoOpenDraw` at `:1608`) | `LqProfileRegistry.sol:1070-1074` (decls), open `:1476-1480`, close `:1611-1613` |
| **C5** | **Gate `Debt._checkInvariants()` on the mint side.** `decreaseOutstanding` (`Debt.sol:358-363`) and `settleRevenue` only reduce `cdt_minted` / move revenue, yet each runs the full predicate set, reading `debt_cap`, `base_interest_rate`, `borrow_limit_pct` and all three `borrowWindow` fields. A monotone decrease cannot newly violate `inv_debt_under_cap`, `inv_minted_in_window_under_quota` or `inv_window_wellformed`. Alternative to C3's Debt half — **do not add the two together**. | **−12,600** (alt. to C3-Debt) | S | **review** — weakens defence-in-depth on a non-mint path | `Debt.sol:358-363`, `:452-482` |
| **C6** | **Pack the LiquidationEngine config into the address slots.** 9 separate cold SLOADs (19,600) for 5 addresses + 3 small uints + 1 bytes32. Current order: `positionView(413) … creditDenom(463)`. Proposed: `{feeExtractor, liqFee uint96}` · `{positionView, liqDebtMinimum uint96}` · `{liqQueue, residualDustValue uint96}` · `{protocolFeeRecipient, liquidationDelay uint64}` · `{cdtToken}` · `{creditDenom}` — 9 slots → **5**. *(Extends GAS_AUDIT R10, which packed only 6 of the 9 and never counted `positionView`/`liqQueue`/`cdtToken` as per-liquidation cold reads — they are.)* | **−8,400** | S | **none** (constructor/setters only) | decls `LiquidationEngine.sol:397,413,423,435,441,444,452,460,463`; reads `:1083,:1155,:1309,:1538,:1567,:1570,:1680,:1717,:2074,:2079,:2421` |
| **C7** | **Same trick on Cdp's organ pointers.** `collateral(437)`, `debtContract(438)`, `systemDiscounts(439)`, `liquidationEngine(444)` each occupy a full slot beside `liqFee(421)`, `affiliateFeeMax(418)`, `liquidationStatLimit(424)`, `liquidationStatsLength(428)`. Pairing each address with one small uint removes 4 cold SLOADs. Overlaps C3's Cdp half — take whichever is implemented, not both. | **−8,400** (alt. to C3-Cdp) | M | **none** | `Cdp.sol:418,421,424,428,437-444` |
| **C8** | **Transient reentrancy guards** (`ReentrancyGuardTransient`; target is already `prague`). Measured, not estimated: 5 guard entries (Cdp, engine, LiqQueue, escrow ×2) = 23,500 gross / **9,500 net** after the 14,000 restore-to-original refund; transient costs ≈1,500. **GAS_AUDIT R5(a) estimated −30k; the measured net is −8,000.** Report the corrected number. | **−8,000** | S | **none** | `Cdp.sol:5`, `LiquidationEngine.sol:6`, `LiqQueue.sol:6`, `LiquidationEscrow.sol:5` |
| **C9** | **Pack `SupplyCap` + cache `supplyCapIndex`.** `SupplyCap{bytes32 asset_denom; uint256 cap; uint256 current; uint256 debt_total}` = 4 slots, all cold-read and 2 of them written (5,000 each, 19,200 total). `{denom bytes32}` + `{cap uint128, current uint128}` + `{debt_total uint256}` → 3 slots collapses one cold read and merges the two writes into one warm slot. `supplyCapIndex[denom]` is separately re-derived **4×** (`:2266, :2281, :2366, :2385`). | **−5,000** | M | **review** — `uint128` bound on caps (7.9e28 at 18 dp; fine for every listed asset, but it is a hard cap) | `Cdp.sol:349-350` (decls), reads `:4535-4540`, writes `:2367-2368`, `:2386-2387` |
| **C10** | **Hoist `q.maxPremium` out of the LiqQueue walk bounds.** Measured **1 cold + 38 warm** reads of one slot (5,900 gas): `for (uint256 p = 0; p <= q.maxPremium; ++p)` re-SLOADs the storage pointer field every iteration, twice (`:1437`, `:1497`), plus 3 `_rangeMask` arguments. A `uint256 mp = q.maxPremium;` local before the walks keeps 1 cold read. | **−3,700** | **S (one-line)** | **none** | `LiqQueue.sol:1436-1437`, `:1465`, `:1494`, `:1497` |
| **C11** | **Cache the three `_positions[id].*.length` slots.** `collateral_assets.length` 1 cold + **24 warm**, `rate_segments.length` 1+15, `peg_rate_segments.length` 1+5 — 44 warm re-reads (4,400) because each is a loop bound or a re-derived `.length` in a different helper. | **−4,000** | S/M (many loops) | **none** | `Cdp.sol:4918`, `:5000-5007`, `:4770`, `:5219`, `:2062-2063`, `:2331-2340`, `:2347-2357`, `:2375-2377`, `:4622-4623` |
| **C12** | **Memoise the `_isFrozenFor(positionId, denom)` verdict for the tx.** `observedFrozen[2][WETH]`, `isCustodiedDenom[WETH]`, `custodyOf[2]`, `assetToken[WETH]` = 11,900 gas across **19 accesses, 14 of them warm repeats** (1,400) because the verdict is recomputed at `:2030`, `:2111` and inside `positionCollateral`. The 5 cold reads are unavoidable on first touch; the repeats are not. Pairs with GAS_AUDIT R9 (which removes the 6 reverted staticcalls, −6k) — together ≈ −7.4k. | **−1,400** | S | **review** — the custody ruling makes the probe load-bearing; memoising within one tx does not change the verdict, but it does freeze it across the engine callback | `Cdp.sol:3486-3491`, call sites `:2030`, `:2111`, `:4298` |
| **C13** | **Drop redundant `balanceOf` tripwires on the collateral path.** `weth._balances[cdp]` shows **8 warm reads** (GAS_AUDIT: 8 `balanceOf` = 7,352 gas at ≈919 each, mostly call overhead not storage) around the 3 `pullFee` legs and the seizure transfer. `MembraneToken` is stock OZ ERC20 with **no** transfer hook (`contracts/lib/Tokenfactory.sol:38-56` — zero own storage), so a pre/post balance delta adds nothing a `SafeERC20` return check does not. | **−3,700** (4 of 8) | S | **review** — this is the "compute-but-no-transfer" tripwire the repo deliberately installed for fee-on-transfer / freeze-list tokens; keep it for custodied denoms | `Cdp.sol:4331` (`pullFee`), `contracts/lib/SeizureTransfer.sol:97`, `:166` |
| **C14** | **Guard the measured no-op SSTOREs.** Beyond C2's and C4's: `Cdp._positions[id].coveredAtLastAccrual = covNow` writes the value already stored (2,200 incl. the cold touch, `Cdp.sol:4960`); `LiquidationEscrow.biddingEscrowTotal -= b` with `b == 0` (100, `:252`); `Cdp._recalledDebtThisLiq = 0` when already 0 (`:2087`). `LiqQueue._setTierBit` / `_syncTierBitAfterPop` (`:2264`, `:2297`) already use the correct guarded-write pattern — copy it. | **−2,400** | S | **none** | `Cdp.sol:4960`, `:2087`; `LiquidationEscrow.sol:252`; pattern `LiqQueue.sol:2264-2271` |
| **C15** | **Collapse the `_checkInvariantsForQueue` → `_checkInvariants` double read.** The outer function calls the inner one, and both independently SLOAD `owner`, `governance` and `config.maximumWaitingBids`; `queues[asset]` is also re-derived at `:2457` although `liquidate` already holds the pointer from `:1391`. | **−300** | **S (one-line)** | **none** | `LiqQueue.sol:2419-2424`, `:2456-2469`, called `:1604` |

### 3a. Totals and overlaps

| bundle | Σ | note |
|---|--:|---|
| Risk **none**, no overlaps: C6 + C8 + C10 + C11 + C14 + C15 | **−26,800** | pure plumbing; C10/C15 are one-liners |
| + C3 (invariant-config packing, supersedes C5 and C7) | **−43,600** | |
| + **review** items C1 + C2 + C12 + C13 | **−161,500** | C1 alone is 96,000 |
| S1r/production shape additionally: C4 | **−30,000** | registry-side only |
| C9 (uint128 cap bound) | −5,000 | judgement call |

**C1–C15 are disjoint from R1–R11 except where flagged**: C1 re-measures and *corrects*
R6 (96k not 30k, and R6's second item must be kept); C8 corrects R5(a) *downwards*
(−8k not −30k); C6 extends R10; C12 pairs with R9. The §1b measurement of `_lastResult`
churn (30,700 net) independently confirms R2's 25k estimate.

Applying the risk-**none** bundle + C3 + C1 + C2 to the post-R1 baseline:
775,517 − 43,600 − 96,000 − 16,800 ≈ **619,000**, before any of R2–R11.

---

## 4. Things the map rules out

- **`MembraneToken` transfer hooks (brief item h): there are none.** `MembraneToken`
  (`contracts/lib/Tokenfactory.sol:38-56`) declares **zero storage variables of its own** and
  overrides neither `_update` nor `transfer`; it is stock OZ ERC20 + `ERC20Permit` +
  `AccessControl`. The only membrane-specific storage cost on the path is **one cold role
  SLOAD per `burn`** (`Tokenfactory.sol:53` → `AccessControl.sol:76-78`). The 6 reverted
  blacklist probes live in `contracts/lib/AssetFreezeList.sol:33-37`, not the token.
  There is no free bit anywhere in its layout to pack a future flag into.
- **The timer/band state is already minimal** — 2 slots, 4,200 gas, 1 cold read on the breach
  path. Confirms R12; nothing to do.
- **`activeTierMask`/`waitingTierMask` (R1) cost 4,300 gas** to save 154,443. Confirmed cheap.
- **`epochScaleSum`, `productSnapshot`, `sumSnapshot`, `currentEpoch`, `currentScale`** are
  genuinely read back by `claimLiquidations()` (`LiqQueue.sol:1682`, `:1989`, `:1998`) —
  not dead bookkeeping.
- **`LiquidationEscrow`'s ledgers are read back in the same transaction** by
  `_assertCdtBacked` (`:154`) and `_assertCollateralBacked` (`:161`), so they are a live
  tripwire, not write-only state. Only the `collateralHeld` re-read one line after its own
  write (`:274` → `:161`) is redundant.

---

## 5. Full per-slot tables

Machine-generated from `slots-<scenario>.rollup.tsv` (137 / 149 rows). Sorted by gross gas
within each contract. `writes` classes: `0→x` 20,000 · `x→y` 2,900 (+2,100 if cold) ·
`x→0` 2,900 with 4,800 refund · `no-op` 100.

### 5a. S2_bandBreach_steady

#### `cdp` — 55 slots, 223,600 gross / **181,000 net** storage gas (refund 42,600)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `_positions[2].pending_interest` | `0x5d6016…d725` | 1 | 5 | 1×0→x, 1×x→0 | 22,700 | 2,800 |
| `_positions[2].total_interest_accrued` | `0x5d6016…d726` | 1 | 3 | 1×0→x | 22,400 | 22,400 |
| `repayPropagation.active` | `0x000000…0012` | 1 | 1 | 1×0→x, 1×x→0 | 22,300 | 2,400 |
| `_positions[2].rate_segments[0].amount` | `0x3589e7…ec5c` | 1 | 6 | 1×x→y | 5,600 | 5,600 |
| `_positions[2].collateral_assets[0].asset_amount` | `0xd88d57…4e73` | 1 | 5 | 1×x→y | 5,500 | 5,500 |
| `_positions[2].lastAccrued` | `0x5d6016…d729` | 1 | 2 | 1×x→y | 5,200 | 5,200 |
| `OZ ReentrancyGuardUpgradeable ($.._status) — ERC-7201 namespace "openzeppelin.storage.ReentrancyGuard"` | `0x9b779b…5f00` | 1 | 0 | 2×x→y | 5,100 | 2,300 |
| `supplyCaps[0].debt_total` | `0xf3f7a9…6ee6` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `supplyCaps[0].current` | `0xf3f7a9…6ee5` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `liquidationStatsLength` | `0x000000…0017` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `repayPropagation.targetOwner` | `0x000000…000e` | 1 | 0 | 1×x→y | 5,000 | 5,000 |
| `repayPropagation.targetPositionId` | `0x000000…000f` | 0 | 0 | 1×x→y | 5,000 | 5,000 |
| `totalBorrowedAgainstAsset[b32("WETH")]` | `0x274e5a…70d2` | 1 | 0 | 1×x→y | 5,000 | 5,000 |
| `collateralRateAssurance[b32("WETH")]` | `0x739f22…5d92` | 1 | 0 | 1×x→y | 5,000 | 5,000 |
| `_positions[2].collateral_assets.length` | `0x5d6016…d722` | 1 | 24 | — | 4,500 | 4,500 |
| `_positions[2].rate_segments.length` | `0x5d6016…d723` | 1 | 15 | — | 3,600 | 3,600 |
| `_positions[2].collateral_assets[0].asset_denom` | `0xd88d57…4e72` | 1 | 12 | — | 3,300 | 3,300 |
| `oracle` | `0x000000…0022` | 1 | 8 | — | 2,900 | 2,900 |
| `debtContract` | `0x000000…001a` | 1 | 7 | — | 2,800 | 2,800 |
| `_positions[2].peg_rate_segments.length` | `0x5d6016…d724` | 1 | 5 | — | 2,600 | 2,600 |
| `isCustodiedDenom[b32("WETH")]` | `0x45c5e9…173b` | 1 | 5 | — | 2,600 | 2,600 |
| `assetToken[b32("WETH")]` | `0x54ac7d…d5cd` | 1 | 5 | — | 2,600 | 2,600 |
| `liquidationEngine` | `0x000000…0020` | 1 | 5 | — | 2,600 | 2,600 |
| `_positions[2].rate_segments[0].rate` | `0x3589e7…ec5d` | 1 | 4 | — | 2,500 | 2,500 |
| `_positions[2].collateral_assets[0].max_borrow_LTV` | `0xd88d57…4e74` | 1 | 4 | — | 2,500 | 2,500 |
| `_positions[2].collateral_assets[0].max_threshold_to_delay` | `0xd88d57…4e78` | 1 | 4 | — | 2,500 | 2,500 |
| `_positions[2].position_id` | `0x5d6016…d720` | 1 | 3 | — | 2,400 | 2,400 |
| `_positions[2].collateral_assets[0].max_LTV` | `0xd88d57…4e75` | 1 | 3 | — | 2,400 | 2,400 |
| `_positions[2].collateral_assets[0].rate_index` | `0xd88d57…4e76` | 1 | 3 | — | 2,400 | 2,400 |
| `_positions[2].collateral_assets[0].peg_rate_index` | `0xd88d57…4e77` | 1 | 3 | — | 2,400 | 2,400 |
| `supplyCapIndex[b32("WETH")]` | `0x143ac1…14ab` | 1 | 3 | — | 2,400 | 2,400 |
| `supplyCaps.length` | `0x000000…0008` | 1 | 3 | — | 2,400 | 2,400 |
| `_positions[2].exists` | `0x5d6016…d727` | 1 | 2 | — | 2,300 | 2,300 |
| `_positions[2].owner` | `0x5d6016…d721` | 1 | 2 | — | 2,300 | 2,300 |
| `observedFrozen[2][b32("WETH")]` | `0x82ed07…89e6` | 1 | 2 | — | 2,300 | 2,300 |
| `_recalledDebtThisLiq` | `0x000000…0006` | 0 | 1 | **1×no-op** | 2,300 | 2,300 |
| `cdtDenom` | `0x000000…0034` | 1 | 2 | — | 2,300 | 2,300 |
| `custodyOf[2]` | `0x462891…653d` | 1 | 2 | — | 2,300 | 2,300 |
| `_positions[2].coveredAtLastAccrual` | `0x5d6016…d72b` | 1 | 0 | **1×no-op** | 2,200 | 2,200 |
| `repayPropagation.caller` | `0x000000…0010` | 1 | 0 | **1×no-op** | 2,200 | 2,200 |
| `repayPropagation.totalRepaid` | `0x000000…0011` | 0 | 0 | **1×no-op** | 2,200 | 2,200 |
| `_positions[2].deployedTo.length` | `0x5d6016…d72a` | 1 | 1 | — | 2,200 | 2,200 |
| `liquidationStatLimit` | `0x000000…0016` | 1 | 1 | — | 2,200 | 2,200 |
| `collateral` | `0x000000…0019` | 1 | 1 | — | 2,200 | 2,200 |
| `freezeTimer.startTime` | `0x000000…0004` | 1 | 0 | — | 2,100 | 2,100 |
| `deploymentVaultFactory` | `0x000000…0039` | 1 | 0 | — | 2,100 | 2,100 |
| `systemDiscounts` | `0x000000…001b` | 1 | 0 | — | 2,100 | 2,100 |
| `_positions[2].borrowAsset` | `0x5d6016…d728` | 1 | 0 | — | 2,100 | 2,100 |
| `pendingBadDebt` | `0x000000…0005` | 1 | 0 | — | 2,100 | 2,100 |
| `supplyCaps[0].asset_denom` | `0xf3f7a9…6ee3` | 1 | 0 | — | 2,100 | 2,100 |
| `supplyCaps[0].cap` | `0xf3f7a9…6ee4` | 1 | 0 | — | 2,100 | 2,100 |
| `owner` | `0x000000…0000` | 1 | 0 | — | 2,100 | 2,100 |
| `governance` | `0x000000…0001` | 1 | 0 | — | 2,100 | 2,100 |
| `liqFee` | `0x000000…0015` | 1 | 0 | — | 2,100 | 2,100 |
| `affiliateFeeMax` | `0x000000…0014` | 1 | 0 | — | 2,100 | 2,100 |

#### `engine` — 27 slots, 171,800 gross / **157,800 net** storage gas (refund 14,000)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `_stats[1].positionOwner` | `0x0e4562…a218` | 1 | 1 | 1×0→x, 1×x→y | 22,300 | 22,300 |
| `_stats[1].blockTime` | `0x0e4562…a216` | 1 | 0 | 1×0→x | 22,100 | 22,100 |
| `_stats[1].positionId` | `0x0e4562…a217` | 0 | 0 | 1×0→x | 22,100 | 22,100 |
| `_stats[1].debtRepaid` | `0x0e4562…a219` | 0 | 0 | 1×0→x | 22,100 | 22,100 |
| `_lastResult.remainingDenoms.length` | `0x000000…0008` | 1 | 3 | 1×0→x, 1×x→0 | 5,400 | 2,600 |
| `_lastResult.remainingAmounts.length` | `0x000000…0009` | 1 | 3 | 1×0→x, 1×x→0 | 5,400 | 2,600 |
| `_lastResult.fullyLiquidated` | `0x000000…0007` | 1 | 2 | 1×0→x, 1×x→0 | 5,300 | 2,500 |
| `_lastResult.remainingAmounts[0]` | `0x6e1540…c7af` | 0 | 2 | 1×0→x, 1×x→0 | 5,300 | 5,300 |
| `_stats.length` | `0x000000…001c` | 1 | 2 | 1×x→y | 5,200 | 5,200 |
| `_lastResult.remainingDenoms[0]` | `0xf3f7a9…6ee3` | 0 | 1 | 1×0→x, 1×x→0 | 5,200 | 2,400 |
| `OZ ReentrancyGuardUpgradeable ($.._status) — ERC-7201 namespace "openzeppelin.storage.ReentrancyGuard"` | `0x9b779b…5f00` | 1 | 0 | 2×x→y | 5,100 | 2,300 |
| `_lastResult.positionId` | `0x000000…0004` | 0 | 1 | 1×x→y | 5,100 | 5,100 |
| `_lastResult.owner` | `0x000000…0005` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `_lastResult.debtRepaid` | `0x000000…0006` | 0 | 1 | 1×x→y | 5,100 | 5,100 |
| `lastLiquidationTimestampForAsset[b32("WETH")]` | `0x580ed2…cc81` | 0 | 0 | 1×x→y | 5,000 | 5,000 |
| `positionView` | `0x000000…000e` | 1 | 2 | — | 2,300 | 2,300 |
| `feeExtractor` | `0x000000…0010` | 1 | 2 | — | 2,300 | 2,300 |
| `residualDustValue` | `0x000000…0016` | 1 | 2 | — | 2,300 | 2,300 |
| `liqQueue` | `0x000000…000a` | 1 | 1 | — | 2,200 | 2,200 |
| `_stats[1].timerStartedAt` | `0x0e4562…a21a` | 1 | 0 | **1×no-op** | 2,200 | 2,200 |
| `cdtToken` | `0x000000…0012` | 1 | 0 | — | 2,100 | 2,100 |
| `_instantMode[key(ALICE(owner),pid=2)]` | `0x8fccc7…ffb1` | 1 | 0 | — | 2,100 | 2,100 |
| `_timers[key(ALICE(owner),pid=2)].active` | `0x171915…b486` | 1 | 0 | — | 2,100 | 2,100 |
| `liqDebtMinimum` | `0x000000…0015` | 1 | 0 | — | 2,100 | 2,100 |
| `liqFee` | `0x000000…0014` | 1 | 0 | — | 2,100 | 2,100 |
| `protocolFeeRecipient` | `0x000000…0013` | 1 | 0 | — | 2,100 | 2,100 |
| `creditDenom` | `0x000000…0017` | 1 | 0 | — | 2,100 | 2,100 |

#### `liqQueue` — 19 slots, 93,800 gross / **91,000 net** storage gas (refund 2,800)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `slots[b32("WETH")][1].sumSnapshot` | `0x8d14f7…f89d` | 1 | 1 | 1×0→x | 22,200 | 22,200 |
| `?` | `0x8d591c…8fe7` | 0 | 0 | 1×0→x | 22,100 | 22,100 |
| `queues[b32("WETH")].maxPremium` | `0x143ac1…14ac` | 1 | 38 | — | 5,900 | 5,900 |
| `slots[b32("WETH")][1].totalBidAmount` | `0x8d14f7…f89f` | 1 | 3 | 1×x→y | 5,300 | 5,300 |
| `OZ ReentrancyGuardUpgradeable ($.._status) — ERC-7201 namespace "openzeppelin.storage.ReentrancyGuard"` | `0x9b779b…5f00` | 1 | 0 | 2×x→y | 5,100 | 2,300 |
| `slots[b32("WETH")][1].productSnapshot` | `0x8d14f7…f89e` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `queues[b32("WETH")].exists` | `0x143ac1…14af` | 1 | 2 | — | 2,300 | 2,300 |
| `activeTierMask[b32("WETH")]` | `0x4124f7…85a5` | 1 | 2 | — | 2,300 | 2,300 |
| `lqRegistry` | `0x000000…0010` | 1 | 1 | — | 2,200 | 2,200 |
| `owner` | `0x000000…0000` | 1 | 1 | — | 2,200 | 2,200 |
| `governance` | `0x000000…0001` | 1 | 1 | — | 2,200 | 2,200 |
| `config.maximumWaitingBids` | `0x000000…0008` | 1 | 1 | — | 2,200 | 2,200 |
| `config.positionsContract` | `0x000000…0004` | 1 | 0 | — | 2,100 | 2,100 |
| `collateralToken[b32("WETH")]` | `0x7b3528…0f38` | 1 | 0 | — | 2,100 | 2,100 |
| `waitingTierMask[b32("WETH")]` | `0x739f22…5d92` | 1 | 0 | — | 2,100 | 2,100 |
| `slots[b32("WETH")][1].bids.length` | `0x8d14f7…f89a` | 1 | 0 | — | 2,100 | 2,100 |
| `slots[b32("WETH")][1].currentEpoch` | `0x8d14f7…f8a1` | 1 | 0 | — | 2,100 | 2,100 |
| `slots[b32("WETH")][1].currentScale` | `0x8d14f7…f8a2` | 1 | 0 | — | 2,100 | 2,100 |
| `queues[b32("WETH")].bidThreshold` | `0x143ac1…14ae` | 1 | 0 | — | 2,100 | 2,100 |

#### `escrow` — 5 slots, 22,900 gross / **17,300 net** storage gas (refund 5,600)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `OZ ReentrancyGuardUpgradeable ($.._status) — ERC-7201 namespace "openzeppelin.storage.ReentrancyGuard"` | `0x9b779b…5f00` | 1 | 1 | 4×x→y | 8,200 | 2,600 |
| `collateralHeld[weth]` | `0x7af47a…b69d` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `ordinaryEscrowTotal` | `0x000000…0001` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `biddingEscrowTotal` | `0x000000…0002` | 1 | 1 | **1×no-op** | 2,300 | 2,300 |
| `queue` | `0x000000…0000` | 1 | 1 | — | 2,200 | 2,200 |

#### `debt` — 11 slots, 49,900 gross / **30,000 net** storage gas (refund 19,900)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `basket.pending_revenue` | `0x000000…0005` | 1 | 2 | 1×0→x, 1×x→0 | 22,400 | 2,500 |
| `basket.cdt_minted` | `0x000000…0004` | 1 | 3 | 1×x→y | 5,300 | 5,300 |
| `basket.last_accrued` | `0x000000…0008` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `basket.debt_cap` | `0x000000…0006` | 1 | 2 | — | 2,300 | 2,300 |
| `basket.base_interest_rate` | `0x000000…0007` | 1 | 1 | — | 2,200 | 2,200 |
| `borrowWindow.minted_in_window` | `0x000000…000b` | 1 | 0 | — | 2,100 | 2,100 |
| `borrowWindow.minted_at_window_start` | `0x000000…000a` | 1 | 0 | — | 2,100 | 2,100 |
| `borrowWindow.window_start` | `0x000000…0009` | 1 | 0 | — | 2,100 | 2,100 |
| `owner` | `0x000000…0000` | 1 | 0 | — | 2,100 | 2,100 |
| `governance` | `0x000000…0001` | 1 | 0 | — | 2,100 | 2,100 |
| `borrow_limit_pct` | `0x000000…000c` | 1 | 0 | — | 2,100 | 2,100 |

#### `weth` — 5 slots, 43,400 gross / **23,500 net** storage gas (refund 19,900)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `_balances[liqQueue]` | `0x41d5b2…7ae3` | 1 | 1 | 1×0→x, 1×x→0 | 22,300 | 2,400 |
| `_balances[cdp]` | `0xfed6ea…fbef` | 1 | 8 | 3×x→y | 6,000 | 6,000 |
| `_balances[escrow]` | `0x879c1e…92c9` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `_balances[KEEPER]` | `0x97aade…30f2` | 1 | 0 | 1×x→y | 5,000 | 5,000 |
| `_balances[OWNER]` | `0x9ee878…298c` | 1 | 0 | 1×x→y | 5,000 | 5,000 |

#### `cdt` — 3 slots, 12,200 gross / **12,200 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `_balances[escrow]` | `0x879c1e…92c9` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `_totalSupply` | `0x000000…0002` | 1 | 0 | 1×x→y | 5,000 | 5,000 |
| `_roles[BURNER_ROLE].hasRole[escrow]` | `0x07aa46…7cb7` | 1 | 0 | — | 2,100 | 2,100 |

#### `collateral` — 6 slots, 13,200 gross / **13,200 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `assetExists[b32("WETH")]` | `0x88e06a…b3dc` | 1 | 1 | — | 2,200 | 2,200 |
| `assets[b32("WETH")].denom` | `0x6c6dba…2d26` | 1 | 1 | — | 2,200 | 2,200 |
| `assets[b32("WETH")].temp_ltv` | `0x6c6dba…2d27` | 1 | 1 | — | 2,200 | 2,200 |
| `assets[b32("WETH")].max_threshold_to_delay` | `0x6c6dba…2d28` | 1 | 1 | — | 2,200 | 2,200 |
| `assets[b32("WETH")].oracle_source` | `0x6c6dba…2d29` | 1 | 1 | — | 2,200 | 2,200 |
| `discoOracle` | `0x000000…0007` | 1 | 1 | — | 2,200 | 2,200 |

#### `systemDiscounts` — 2 slots, 4,200 gross / **4,200 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `timedPeriod.startTime` | `0x000000…0004` | 1 | 0 | — | 2,100 | 2,100 |
| `timedPeriod.discount` | `0x000000…0005` | 1 | 0 | — | 2,100 | 2,100 |

#### `disco` — 1 slots, 2,200 gross / **2,200 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `assetTotalMbrn[b32("WETH")]` | `0x580ed2…cc81` | 1 | 1 | — | 2,200 | 2,200 |

#### `oracle` — 3 slots, 7,100 gross / **7,100 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `?NO-LAYOUT(oracle)` | `0x000000…0001` | 1 | 4 | — | 2,500 | 2,500 |
| `?NO-LAYOUT(oracle)` | `0xa3f3b5…b90a` | 1 | 2 | — | 2,300 | 2,300 |
| `?NO-LAYOUT(oracle)` | `0xe43aea…f2c2` | 1 | 2 | — | 2,300 | 2,300 |

### 5b. S1r_bandBreach_registryWired_steady

#### `cdp` — 55 slots, 223,600 gross / **181,000 net** storage gas (refund 42,600)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `_positions[2].pending_interest` | `0x5d6016…d725` | 1 | 5 | 1×0→x, 1×x→0 | 22,700 | 2,800 |
| `_positions[2].total_interest_accrued` | `0x5d6016…d726` | 1 | 3 | 1×0→x | 22,400 | 22,400 |
| `repayPropagation.active` | `0x000000…0012` | 1 | 1 | 1×0→x, 1×x→0 | 22,300 | 2,400 |
| `_positions[2].rate_segments[0].amount` | `0x3589e7…ec5c` | 1 | 6 | 1×x→y | 5,600 | 5,600 |
| `_positions[2].collateral_assets[0].asset_amount` | `0xd88d57…4e73` | 1 | 5 | 1×x→y | 5,500 | 5,500 |
| `_positions[2].lastAccrued` | `0x5d6016…d729` | 1 | 2 | 1×x→y | 5,200 | 5,200 |
| `OZ ReentrancyGuardUpgradeable ($.._status) — ERC-7201 namespace "openzeppelin.storage.ReentrancyGuard"` | `0x9b779b…5f00` | 1 | 0 | 2×x→y | 5,100 | 2,300 |
| `supplyCaps[0].debt_total` | `0xf3f7a9…6ee6` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `supplyCaps[0].current` | `0xf3f7a9…6ee5` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `liquidationStatsLength` | `0x000000…0017` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `repayPropagation.targetOwner` | `0x000000…000e` | 1 | 0 | 1×x→y | 5,000 | 5,000 |
| `repayPropagation.targetPositionId` | `0x000000…000f` | 0 | 0 | 1×x→y | 5,000 | 5,000 |
| `totalBorrowedAgainstAsset[b32("WETH")]` | `0x274e5a…70d2` | 1 | 0 | 1×x→y | 5,000 | 5,000 |
| `collateralRateAssurance[b32("WETH")]` | `0x739f22…5d92` | 1 | 0 | 1×x→y | 5,000 | 5,000 |
| `_positions[2].collateral_assets.length` | `0x5d6016…d722` | 1 | 24 | — | 4,500 | 4,500 |
| `_positions[2].rate_segments.length` | `0x5d6016…d723` | 1 | 15 | — | 3,600 | 3,600 |
| `_positions[2].collateral_assets[0].asset_denom` | `0xd88d57…4e72` | 1 | 12 | — | 3,300 | 3,300 |
| `oracle` | `0x000000…0022` | 1 | 8 | — | 2,900 | 2,900 |
| `debtContract` | `0x000000…001a` | 1 | 7 | — | 2,800 | 2,800 |
| `_positions[2].peg_rate_segments.length` | `0x5d6016…d724` | 1 | 5 | — | 2,600 | 2,600 |
| `isCustodiedDenom[b32("WETH")]` | `0x45c5e9…173b` | 1 | 5 | — | 2,600 | 2,600 |
| `assetToken[b32("WETH")]` | `0x54ac7d…d5cd` | 1 | 5 | — | 2,600 | 2,600 |
| `liquidationEngine` | `0x000000…0020` | 1 | 5 | — | 2,600 | 2,600 |
| `_positions[2].rate_segments[0].rate` | `0x3589e7…ec5d` | 1 | 4 | — | 2,500 | 2,500 |
| `_positions[2].collateral_assets[0].max_borrow_LTV` | `0xd88d57…4e74` | 1 | 4 | — | 2,500 | 2,500 |
| `_positions[2].collateral_assets[0].max_threshold_to_delay` | `0xd88d57…4e78` | 1 | 4 | — | 2,500 | 2,500 |
| `_positions[2].position_id` | `0x5d6016…d720` | 1 | 3 | — | 2,400 | 2,400 |
| `_positions[2].collateral_assets[0].max_LTV` | `0xd88d57…4e75` | 1 | 3 | — | 2,400 | 2,400 |
| `_positions[2].collateral_assets[0].rate_index` | `0xd88d57…4e76` | 1 | 3 | — | 2,400 | 2,400 |
| `_positions[2].collateral_assets[0].peg_rate_index` | `0xd88d57…4e77` | 1 | 3 | — | 2,400 | 2,400 |
| `supplyCapIndex[b32("WETH")]` | `0x143ac1…14ab` | 1 | 3 | — | 2,400 | 2,400 |
| `supplyCaps.length` | `0x000000…0008` | 1 | 3 | — | 2,400 | 2,400 |
| `_positions[2].exists` | `0x5d6016…d727` | 1 | 2 | — | 2,300 | 2,300 |
| `_positions[2].owner` | `0x5d6016…d721` | 1 | 2 | — | 2,300 | 2,300 |
| `observedFrozen[2][b32("WETH")]` | `0x82ed07…89e6` | 1 | 2 | — | 2,300 | 2,300 |
| `_recalledDebtThisLiq` | `0x000000…0006` | 0 | 1 | **1×no-op** | 2,300 | 2,300 |
| `cdtDenom` | `0x000000…0034` | 1 | 2 | — | 2,300 | 2,300 |
| `custodyOf[2]` | `0x462891…653d` | 1 | 2 | — | 2,300 | 2,300 |
| `_positions[2].coveredAtLastAccrual` | `0x5d6016…d72b` | 1 | 0 | **1×no-op** | 2,200 | 2,200 |
| `repayPropagation.caller` | `0x000000…0010` | 1 | 0 | **1×no-op** | 2,200 | 2,200 |
| `repayPropagation.totalRepaid` | `0x000000…0011` | 0 | 0 | **1×no-op** | 2,200 | 2,200 |
| `_positions[2].deployedTo.length` | `0x5d6016…d72a` | 1 | 1 | — | 2,200 | 2,200 |
| `liquidationStatLimit` | `0x000000…0016` | 1 | 1 | — | 2,200 | 2,200 |
| `collateral` | `0x000000…0019` | 1 | 1 | — | 2,200 | 2,200 |
| `freezeTimer.startTime` | `0x000000…0004` | 1 | 0 | — | 2,100 | 2,100 |
| `deploymentVaultFactory` | `0x000000…0039` | 1 | 0 | — | 2,100 | 2,100 |
| `systemDiscounts` | `0x000000…001b` | 1 | 0 | — | 2,100 | 2,100 |
| `_positions[2].borrowAsset` | `0x5d6016…d728` | 1 | 0 | — | 2,100 | 2,100 |
| `pendingBadDebt` | `0x000000…0005` | 1 | 0 | — | 2,100 | 2,100 |
| `supplyCaps[0].asset_denom` | `0xf3f7a9…6ee3` | 1 | 0 | — | 2,100 | 2,100 |
| `supplyCaps[0].cap` | `0xf3f7a9…6ee4` | 1 | 0 | — | 2,100 | 2,100 |
| `owner` | `0x000000…0000` | 1 | 0 | — | 2,100 | 2,100 |
| `governance` | `0x000000…0001` | 1 | 0 | — | 2,100 | 2,100 |
| `liqFee` | `0x000000…0015` | 1 | 0 | — | 2,100 | 2,100 |
| `affiliateFeeMax` | `0x000000…0014` | 1 | 0 | — | 2,100 | 2,100 |

#### `engine` — 27 slots, 171,800 gross / **157,800 net** storage gas (refund 14,000)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `_stats[1].positionOwner` | `0x0e4562…a218` | 1 | 1 | 1×0→x, 1×x→y | 22,300 | 22,300 |
| `_stats[1].blockTime` | `0x0e4562…a216` | 1 | 0 | 1×0→x | 22,100 | 22,100 |
| `_stats[1].positionId` | `0x0e4562…a217` | 0 | 0 | 1×0→x | 22,100 | 22,100 |
| `_stats[1].debtRepaid` | `0x0e4562…a219` | 0 | 0 | 1×0→x | 22,100 | 22,100 |
| `_lastResult.remainingDenoms.length` | `0x000000…0008` | 1 | 3 | 1×0→x, 1×x→0 | 5,400 | 2,600 |
| `_lastResult.remainingAmounts.length` | `0x000000…0009` | 1 | 3 | 1×0→x, 1×x→0 | 5,400 | 2,600 |
| `_lastResult.fullyLiquidated` | `0x000000…0007` | 1 | 2 | 1×0→x, 1×x→0 | 5,300 | 2,500 |
| `_lastResult.remainingAmounts[0]` | `0x6e1540…c7af` | 0 | 2 | 1×0→x, 1×x→0 | 5,300 | 5,300 |
| `_stats.length` | `0x000000…001c` | 1 | 2 | 1×x→y | 5,200 | 5,200 |
| `_lastResult.remainingDenoms[0]` | `0xf3f7a9…6ee3` | 0 | 1 | 1×0→x, 1×x→0 | 5,200 | 2,400 |
| `OZ ReentrancyGuardUpgradeable ($.._status) — ERC-7201 namespace "openzeppelin.storage.ReentrancyGuard"` | `0x9b779b…5f00` | 1 | 0 | 2×x→y | 5,100 | 2,300 |
| `_lastResult.positionId` | `0x000000…0004` | 0 | 1 | 1×x→y | 5,100 | 5,100 |
| `_lastResult.owner` | `0x000000…0005` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `_lastResult.debtRepaid` | `0x000000…0006` | 0 | 1 | 1×x→y | 5,100 | 5,100 |
| `lastLiquidationTimestampForAsset[b32("WETH")]` | `0x580ed2…cc81` | 0 | 0 | 1×x→y | 5,000 | 5,000 |
| `positionView` | `0x000000…000e` | 1 | 2 | — | 2,300 | 2,300 |
| `feeExtractor` | `0x000000…0010` | 1 | 2 | — | 2,300 | 2,300 |
| `residualDustValue` | `0x000000…0016` | 1 | 2 | — | 2,300 | 2,300 |
| `liqQueue` | `0x000000…000a` | 1 | 1 | — | 2,200 | 2,200 |
| `_stats[1].timerStartedAt` | `0x0e4562…a21a` | 1 | 0 | **1×no-op** | 2,200 | 2,200 |
| `cdtToken` | `0x000000…0012` | 1 | 0 | — | 2,100 | 2,100 |
| `_instantMode[key(ALICE(owner),pid=2)]` | `0x8fccc7…ffb1` | 1 | 0 | — | 2,100 | 2,100 |
| `_timers[key(ALICE(owner),pid=2)].active` | `0x171915…b486` | 1 | 0 | — | 2,100 | 2,100 |
| `liqDebtMinimum` | `0x000000…0015` | 1 | 0 | — | 2,100 | 2,100 |
| `liqFee` | `0x000000…0014` | 1 | 0 | — | 2,100 | 2,100 |
| `protocolFeeRecipient` | `0x000000…0013` | 1 | 0 | — | 2,100 | 2,100 |
| `creditDenom` | `0x000000…0017` | 1 | 0 | — | 2,100 | 2,100 |

#### `liqQueue` — 21 slots, 98,400 gross / **95,600 net** storage gas (refund 2,800)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `slots[b32("WETH")][1].sumSnapshot` | `0x8d14f7…f89d` | 1 | 1 | 1×0→x | 22,200 | 22,200 |
| `?` | `0x8d591c…8fe7` | 0 | 0 | 1×0→x | 22,100 | 22,100 |
| `queues[b32("WETH")].maxPremium` | `0x143ac1…14ac` | 1 | 38 | — | 5,900 | 5,900 |
| `slots[b32("WETH")][1].totalBidAmount` | `0x8d14f7…f89f` | 1 | 3 | 1×x→y | 5,300 | 5,300 |
| `OZ ReentrancyGuardUpgradeable ($.._status) — ERC-7201 namespace "openzeppelin.storage.ReentrancyGuard"` | `0x9b779b…5f00` | 1 | 0 | 2×x→y | 5,100 | 2,300 |
| `slots[b32("WETH")][1].productSnapshot` | `0x8d14f7…f89e` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `lqRegistry` | `0x000000…0010` | 1 | 5 | — | 2,600 | 2,600 |
| `queues[b32("WETH")].exists` | `0x143ac1…14af` | 1 | 2 | — | 2,300 | 2,300 |
| `activeTierMask[b32("WETH")]` | `0x4124f7…85a5` | 1 | 1 | — | 2,200 | 2,200 |
| `lqTransmuter` | `0x000000…0011` | 1 | 1 | — | 2,200 | 2,200 |
| `owner` | `0x000000…0000` | 1 | 1 | — | 2,200 | 2,200 |
| `governance` | `0x000000…0001` | 1 | 1 | — | 2,200 | 2,200 |
| `config.maximumWaitingBids` | `0x000000…0008` | 1 | 1 | — | 2,200 | 2,200 |
| `config.positionsContract` | `0x000000…0004` | 1 | 0 | — | 2,100 | 2,100 |
| `collateralToken[b32("WETH")]` | `0x7b3528…0f38` | 1 | 0 | — | 2,100 | 2,100 |
| `waitingTierMask[b32("WETH")]` | `0x739f22…5d92` | 1 | 0 | — | 2,100 | 2,100 |
| `slots[b32("WETH")][0].bids.length` | `0x588ad1…14e2` | 1 | 0 | — | 2,100 | 2,100 |
| `slots[b32("WETH")][1].bids.length` | `0x8d14f7…f89a` | 1 | 0 | — | 2,100 | 2,100 |
| `slots[b32("WETH")][1].currentEpoch` | `0x8d14f7…f8a1` | 1 | 0 | — | 2,100 | 2,100 |
| `slots[b32("WETH")][1].currentScale` | `0x8d14f7…f8a2` | 1 | 0 | — | 2,100 | 2,100 |
| `queues[b32("WETH")].bidThreshold` | `0x143ac1…14ae` | 1 | 0 | — | 2,100 | 2,100 |

#### `escrow` — 5 slots, 22,900 gross / **17,300 net** storage gas (refund 5,600)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `OZ ReentrancyGuardUpgradeable ($.._status) — ERC-7201 namespace "openzeppelin.storage.ReentrancyGuard"` | `0x9b779b…5f00` | 1 | 1 | 4×x→y | 8,200 | 2,600 |
| `collateralHeld[weth]` | `0x7af47a…b69d` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `ordinaryEscrowTotal` | `0x000000…0001` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `biddingEscrowTotal` | `0x000000…0002` | 1 | 1 | **1×no-op** | 2,300 | 2,300 |
| `queue` | `0x000000…0000` | 1 | 1 | — | 2,200 | 2,200 |

#### `debt` — 11 slots, 49,900 gross / **30,000 net** storage gas (refund 19,900)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `basket.pending_revenue` | `0x000000…0005` | 1 | 2 | 1×0→x, 1×x→0 | 22,400 | 2,500 |
| `basket.cdt_minted` | `0x000000…0004` | 1 | 3 | 1×x→y | 5,300 | 5,300 |
| `basket.last_accrued` | `0x000000…0008` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `basket.debt_cap` | `0x000000…0006` | 1 | 2 | — | 2,300 | 2,300 |
| `basket.base_interest_rate` | `0x000000…0007` | 1 | 1 | — | 2,200 | 2,200 |
| `borrowWindow.minted_in_window` | `0x000000…000b` | 1 | 0 | — | 2,100 | 2,100 |
| `borrowWindow.minted_at_window_start` | `0x000000…000a` | 1 | 0 | — | 2,100 | 2,100 |
| `borrowWindow.window_start` | `0x000000…0009` | 1 | 0 | — | 2,100 | 2,100 |
| `owner` | `0x000000…0000` | 1 | 0 | — | 2,100 | 2,100 |
| `governance` | `0x000000…0001` | 1 | 0 | — | 2,100 | 2,100 |
| `borrow_limit_pct` | `0x000000…000c` | 1 | 0 | — | 2,100 | 2,100 |

#### `weth` — 5 slots, 43,400 gross / **23,500 net** storage gas (refund 19,900)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `_balances[liqQueue]` | `0x41d5b2…7ae3` | 1 | 1 | 1×0→x, 1×x→0 | 22,300 | 2,400 |
| `_balances[cdp]` | `0xfed6ea…fbef` | 1 | 8 | 3×x→y | 6,000 | 6,000 |
| `_balances[escrow]` | `0x879c1e…92c9` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `_balances[KEEPER]` | `0x97aade…30f2` | 1 | 0 | 1×x→y | 5,000 | 5,000 |
| `_balances[OWNER]` | `0x9ee878…298c` | 1 | 0 | 1×x→y | 5,000 | 5,000 |

#### `cdt` — 4 slots, 14,400 gross / **14,400 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `_balances[escrow]` | `0x879c1e…92c9` | 1 | 1 | 1×x→y | 5,100 | 5,100 |
| `_totalSupply` | `0x000000…0002` | 1 | 0 | 1×x→y | 5,000 | 5,000 |
| `_balances[transmuter]` | `0x39b3ea…3219` | 1 | 1 | — | 2,200 | 2,200 |
| `_roles[BURNER_ROLE].hasRole[escrow]` | `0x07aa46…7cb7` | 1 | 0 | — | 2,100 | 2,100 |

#### `collateral` — 6 slots, 13,200 gross / **13,200 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `assetExists[b32("WETH")]` | `0x88e06a…b3dc` | 1 | 1 | — | 2,200 | 2,200 |
| `assets[b32("WETH")].denom` | `0x6c6dba…2d26` | 1 | 1 | — | 2,200 | 2,200 |
| `assets[b32("WETH")].temp_ltv` | `0x6c6dba…2d27` | 1 | 1 | — | 2,200 | 2,200 |
| `assets[b32("WETH")].max_threshold_to_delay` | `0x6c6dba…2d28` | 1 | 1 | — | 2,200 | 2,200 |
| `assets[b32("WETH")].oracle_source` | `0x6c6dba…2d29` | 1 | 1 | — | 2,200 | 2,200 |
| `discoOracle` | `0x000000…0007` | 1 | 1 | — | 2,200 | 2,200 |

#### `lqRegistry` — 8 slots, 38,300 gross / **38,300 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `_drawPremium` | `0x000000…0024` | 0 | 0 | 1×0→x, **1×no-op** | 22,200 | 22,200 |
| `_drawV.length` | `0x000000…0021` | 1 | 1 | **2×no-op** | 2,400 | 2,400 |
| `_drawP.length` | `0x000000…0022` | 1 | 1 | **2×no-op** | 2,400 | 2,400 |
| `_drawOpen` | `0x000000…0025` | 1 | 1 | **2×no-op** | 2,400 | 2,400 |
| `_drawAsset` | `0x000000…0023` | 0 | 0 | **2×no-op** | 2,300 | 2,300 |
| `biddingEscrowTotal` | `0x000000…001e` | 1 | 1 | — | 2,200 | 2,200 |
| `lqPot` | `0x000000…000e` | 1 | 1 | — | 2,200 | 2,200 |
| `liquidator` | `0x000000…0013` | 1 | 1 | — | 2,200 | 2,200 |

#### `systemDiscounts` — 2 slots, 4,200 gross / **4,200 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `timedPeriod.startTime` | `0x000000…0004` | 1 | 0 | — | 2,100 | 2,100 |
| `timedPeriod.discount` | `0x000000…0005` | 1 | 0 | — | 2,100 | 2,100 |

#### `disco` — 1 slots, 2,200 gross / **2,200 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `assetTotalMbrn[b32("WETH")]` | `0x580ed2…cc81` | 1 | 1 | — | 2,200 | 2,200 |

#### `transmuter` — 1 slots, 2,200 gross / **2,200 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `?` | `0x000000…0028` | 1 | 1 | — | 2,200 | 2,200 |

#### `oracle` — 3 slots, 7,100 gross / **7,100 net** storage gas (refund 0)

| variable / field | slot | coldR | warmR | writes | gas | net |
|---|---|--:|--:|---|--:|--:|
| `?NO-LAYOUT(oracle)` | `0x000000…0001` | 1 | 4 | — | 2,500 | 2,500 |
| `?NO-LAYOUT(oracle)` | `0xa3f3b5…b90a` | 1 | 2 | — | 2,300 | 2,300 |
| `?NO-LAYOUT(oracle)` | `0xe43aea…f2c2` | 1 | 2 | — | 2,300 | 2,300 |
