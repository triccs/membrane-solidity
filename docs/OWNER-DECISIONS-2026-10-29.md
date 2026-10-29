# Owner decisions — 2026-10-29

**Date:** 2026-10-29 · **Repo:** membrane-solidity, branch `test/owner-decision-pocs` (base `master` 70f965e4)
**Scope:** Four open defects that need an owner ruling before anyone fixes them. Each item gives the claim, the PoC test, the code sites, the fix options and what is still open.

**This is a memo only. No production contract logic was changed.** The one source edit is NatSpec in `UniswapV3SellWallRouter.sol` (§3, owner-ruled). Every PoC asserts the CURRENT defective behaviour, so the suite stays green. Each PoC is named `test_POC_<id>_…` and **will flip** when its fix lands. At that point, rewrite it as the N1 instance regression.

Contract work is paused (Q41-M2, 2026-10-25). Nothing here lifts that pause.

## Decision list

| # | Item | Decision needed | PoC reproduced? |
|---|---|---|---|
| 1 | Q41-W2 — 9-slot dust DoS | Pick one or more of options A–D | Yes, 2 tests |
| 2 | Oracle safeguards (Q26-R36/R38/R39/R43) | (a) Which items go in first; (b) the reference feed for the pause; (c) the fallback option for item 6 | Items 4–8: yes, 8 tests. Items 1–3: no (they are missing features, see §2.3) |
| 3 | Sell-wall NatSpec | None — done per owner ruling | n/a (doc fix) |
| 4 | PR #24 — `protocolTreasury` unset at deploy | Which treasury address, and whether to change the fallback | Yes, 1 test |

Sizes below are runtime bytecode from this branch's build (EIP-170 limit 24,576 B): `Cdp` 57,070 (already over), `LtvDisco` 46,869 (already over), `LiquidationEngine` 21,997 (**2,579 B headroom**), `Oracle` 21,049 (**3,527 B headroom**). Byte deltas in the tables are estimates, not measurements.

---

## 1. Q41-W2 — anyone can fill a victim's 9 position slots with 1-wei deposits

### Claim
`Cdp.deposit(0, victim, funds)` is permissionless and opens a position OWNED BY `victim` (`Cdp.sol:1473-1505`). `userPositionIds[owner]` is capped at `MAX_POSITIONS_AMOUNT = 9` (`Cdp.sol:159`, check at `:1482-1484`). The only write to `userPositionIds` is the push at `Cdp.sol:1493`. Nothing pops an entry: not a full withdraw, not a close, not a liquidation (`p.exists = false` at `:2588` and `:5033` leave the index alone). Nine 1-wei deposits lock the victim out of opening positions forever. The victim cannot self-rescue by withdrawing the dust. Funds are not at risk. Cost to the griefer: 9 wei of any registered collateral plus gas.

Any contract that opens positions for a user (CdpRouter `depositAndBorrow`, `CdpRouter.sol:144`; a future migrator adapter) is a victim the same way.

### PoC
| Test | Shows |
|---|---|
| `test/Cdp.t.sol::test_POC_Q41W2_ThirdPartyDustFillsVictimSlots` | BOB opens 9 positions owned by ALICE for 9 wei total. ALICE's `deposit(0, …)` reverts `TooManyPositions`, still after 365 days. |
| `test/Cdp.t.sol::test_POC_Q41W2_EmptyingPositionsDoesNotFreeSlots` | ALICE withdraws all 9 dust positions to zero collateral. The slots stay used and the next open still reverts. |

Both run in every suite that inherits `CdpTest` (8 suites), like every other `CdpTest` test. **PR #22 dependency: none.** The PoCs deposit and withdraw with zero debt, so the new `max_borrow_LTV` gate on withdraw cannot fire.

### Rust parity (membrane-core `new-age-cdp` c87c2ff)
- Deposit to any owner is **intended in Rust**: "Anyone can deposit, to any position" (`contracts/cdp/src/positions.rs:59-60`); `validate_position_owner` accepts any address (`packages/membrane/src/helpers.rs:322-328`). Same 9 cap (`positions.rs:48`, check `:182`).
- Rust **removes an emptied position** from the owner's list: on full withdraw (`positions.rs:519-532`) and on repay/close (`positions.rs:883-891`). So in Rust the victim CAN self-rescue: withdraw the dust and the slot frees.
- **The Solidity defect is the missing removal, not the permissionless deposit.** Rust has the grief too, but it is curable by the victim.

### Options (no choice made)
| Opt | Change | Size delta (est.) | Parity impact | Trade-offs |
|---|---|---|---|---|
| A | **Free the slot when a position empties** (full withdraw / close / liquidation / bad-debt route): swap-and-pop `userPositionIds[owner]`. Needs an index map `positionIndex[id]` or an O(9) scan. | Cdp +300–500 B | **Restores Rust parity** (`positions.rs:519-532`, `:883-891`) | Victim can self-rescue, but must spend 9 withdraw txs per griefing round, and the griefer can redo it each time (cost 9 wei + gas each side). Removes the "permanent" part only. Touches 4 exit paths; each needs a test. |
| B | **Only the owner or an approved operator may open a NEW position** for `positionOwner` (`positionId == 0` ⇒ `_authorizedFor(positionOwner)`). Top-ups to existing positions stay permissionless. | Cdp +60–120 B | Diverges from Rust (`positions.rs:59-60`) ⇒ **PORT-ONLY**, needs a KNOWN-BY-DESIGN entry (N4). | Kills the grief outright. Breaks "gift a position to an address" flows; CdpRouter already requires operator consent for the borrow leg only (`CdpRouter.sol:124-126`), so a deposit-only router call would newly need operator approval. A migrator must be an approved operator. |
| C | **Minimum collateral value on a new position** (e.g. debt-minimum-sized, valued at the oracle). | Cdp +150–300 B (oracle read on open) | Diverges from Rust (no min deposit on open) ⇒ PORT-ONLY | Makes the grief cost 9 × min instead of 9 wei; does not remove it. Adds an oracle dependency to `deposit`, which is today the cure path for underwater positions (STEP 1.5 comment `Cdp.sol:1510-1516`) — must apply only to `positionId == 0`. A new loss-bearing param ⇒ CAPITAL_LOSS_SURFACE row first (N2). |
| D | **Owner can close dust positions others opened for them**: a `closeEmptyPosition(id)` that the owner calls to drop an empty (or third-party-opened) position from the index. | Cdp +200–350 B | PORT-ONLY | Same self-rescue as A with one explicit call per slot; smaller blast radius than A (no change to existing exit paths). Still an unpaid round of victim txs per griefing round. |

**Combinations.** A + B gives Rust's exit behaviour and closes the grief. A alone is the parity-only fix. Q41-M2's `evict` (MEDIUM-2) overlaps D; decide together.
**Size note.** Cdp is already 32 KB over EIP-170 (launch-campaign owns that); any option here adds to the split work.

### Fixed vs open
- Fixed: mechanism, cost (9 wei), Rust behaviour.
- Open: the option; whether the transfer patch (Q41-M2) is the planned self-rescue; whether operator-opened positions (migrator) must keep working without approval.

---

## 2. Oracle and liquidation safeguards (spec Q26-oracle-spec; rulings Q26-R36, R38, R39; R43 via Q26-alert-M2)

Source spec: membrane-board `knowledge/membrane-oracle-liquidation-safeguards.md` (2026-10-27). Two-way doors per the spec.

### 2.1 Requirement → current code → PoC

| Spec item | What master does today | Code site that changes | PoC |
|---|---|---|---|
| 1. One-sided 1% deviation pause vs an independent reference | Nothing. No reference feed, no pause. `ChainlinkAdapter` exists but is "SECONDARY ONLY" (`contracts/oracle/ChainlinkAdapter.sol:8-11`). | New reference read + gate at the liquidation entry: `Cdp.liquidate` solvency gate (`Cdp.sol:2330`) or `LiquidationEngine._step2_collateralAssess` (`LiquidationEngine.sol:1536`, STEP 2 at `:1560`). Reference config in `Oracle` (new state). | Not reproducible — missing feature (§2.3). |
| 2. Remember band touches during a pause | Nothing. A band touch is only seen when someone calls `liquidate`; classification is on the call (`LiquidationEngine.sol:1560-1576`, STEP 5 `:1693`). | New per-position "touched band at t" record in `LiquidationEngine` (beside `LiquidationTimer`, `:374-378`) and a STEP-2 branch that treats a remembered touch as `aboveThreshold` after the pause lifts. | Not reproducible — missing feature. |
| 3. At a ~2 h cap stay paused and escalate | Nothing. | Same gate as item 1 plus an event / keeper-alert path. | Not reproducible — missing feature. |
| 4. Per-observation tick clamp | Mean tick = Δcumulative / window, no bound, on both paths: route `V3PoolSelector._hopTwapLiq` (`V3PoolSelector.sol:381-399`) and legacy `Oracle._readUniswap` STEP RU-3 (`Oracle.sol:641-652`). | Those two functions. A true per-observation clamp needs `observe` at several `secondsAgos` (or a TWAL-style accumulator, cf. `TwalOracle.sol`) — gas per read rises with the sample count. | `test_POC_R39_NoTickClampShortSpikeMovesTwapOnePct` — 36 s (3 blocks) at tick −10,100 in a flat hour moves the served price −1.0% on both paths. |
| 5. Spot-vs-TWAP or harmonic-mean-liquidity check per route | The read path never reads `slot0` and, with the default `minQuoteLiqUsd == 0`, ignores the harmonic-mean liquidity it already computes (`Oracle._scanSurvivors`, `Oracle.sol:984-1013`; floor check `:1001-1003`). | `_scanSurvivors` (drop or down-weight a route whose `slot0` tick differs from the TWAP tick by > X). | `test_POC_R39_NoSpotVsTwapOrLiquidityCheck` — spiked TWAP served while spot reads 1.0 and window liquidity is 1 unit; floor off by default. |
| 6. Remove or protect the single-pool fallback | When the median moves > `maxDeviationPct` (5%) from `lastGoodMedian`, `getPrice` serves the legacy single pool (`Oracle.sol:447-475`, STEP GP-1a → GP-2; `isPriceSafe` mirror `:535-559`). The anchor moves at most 5%/h (`commitMedianPrice`, `:1111-1153`; `ANCHOR_UPDATE_INTERVAL` `:190`). | `getPrice` / `isPriceSafe` GP-1a/IPS-1 branch. | `test_POC_R39_SinglePoolFallbackServedInCrash` — honest 5-route crash of −7.7%: served price is the pushed single pool (−25.9%) and `isPriceSafe` is true; median returns only after a 1 h re-anchor. `test_POC_R39_SinglePoolFallbackWithSeededFallbackGoesDark` — with an operator fallback seeded, the same crash makes the asset revert (oracle dark). |
| 7. Minimum observation cardinality per route | `Oracle` never checks cardinality. A route whose `observe(3600)` reverts is dropped silently and the median is taken over whatever survives, down to one route (`_scanSurvivors` `:993`, `getMedianRoutePrice` `:1094-1100`). `LtvDisco` checks `MIN_OBS_CARDINALITY = 3600` only at active-set ENTRY when `routeHealthGateEnabled` (`LtvDisco.sol:2165`, `:2610-2628`); `Oracle.addAsset` / `_validateSource` (`Oracle.sol:756-773`) accept any pool. | `_scanSurvivors` (min survivor count, e.g. 3-of-N, else fail) and `_validateSource` (cardinality floor on legacy pools). | `test_POC_R39_LowCardinalityRoutesDropOutOfMedian` — 2 honest cardinality-1 routes forced to revert ⇒ median = the one manipulated route (−18%), served by `getPrice`; `addAsset` accepts a cardinality-1 pool. |
| 8. Paid timer start and timer clearing; min time before clear (default 4 h, user-adjustable) | TimerStarted lane returns before Step 9 fees (`LiquidationEngine.sol:1714-1745`; Step 9 at `:1134`/`:1782`). `clearRecoveredTimer` is permissionless, unpaid, no minimum age (`:926-948`). | Those two sites + a per-position `minClearAge` (new state). | `test/LiquidationEngine.t.sol`: `test_POC_R43_TimerStartPaysKeeperNothing`, `test_POC_R43_ClearRecoveredTimerUnpaidNoMinAge` (cleared at age 1 s by an arbitrary address), `test_POC_R43_StaleTimerRedipLiquidatesAtOnce` (uncleared recovered position is `DelayExpired` on a shallow hour-9 re-dip; cleared control gets a fresh `TimerStarted`). |

PoC file for items 4–7: `test/Stream1/OracleSafeguardsPoc.t.sol` (uses `MockV3Pool`, which reports attacker-chosen cumulatives — it models what a pool reports after manipulation, not the cost; costs come from R39).

### 2.2 Options per decision

| Decision | Options | Size / parity notes |
|---|---|---|
| Reference feed for items 1–3 | (a) Chainlink via the existing `ChainlinkAdapter` promoted from secondary to "reference-only" role; (b) a new keeper-pushed CEX TWAP (trust in the pusher; R36/R38 used Binance 1 h TWAP); (c) none — ship 4–8 only | All PORT-ONLY (Rust has no such pause). Gate in LE costs part of its 2.6 KB headroom; gate in Cdp adds to an already-over contract. New governance params ⇒ CAPITAL_LOSS_SURFACE rows first (N2). |
| Item 6 fallback | (a) Remove GP-2 for route-mode assets (fail closed = oracle dark in a crash until the anchor catches up, ≤ 1 h per 5%); (b) keep GP-2 but require it to agree with the median within X (protect); (c) serve the median and use the anchor gap only to raise an alert | (a) is smallest (−bytes). (a) and (b) both mean liquidations pause during genuine > 5%/h crashes — interacts with item 1's pause, so decide together. |
| Item 7 | (a) Minimum survivor count in `_scanSurvivors`; (b) cardinality floor in `_validateSource` for legacy pools; (c) both | Oracle +100–300 B. |
| Item 4 | (a) Multi-sample clamp in the read path; (b) TWAL accumulator; (c) defer, rely on items 1–3 + 5 | (a) raises read gas per route by ~N observe samples. |
| Item 8 | Owner design is set (paid keeper, 4 h default, user-adjustable). Open: fee source and size for a no-seizure lane | LE +400–900 B (est.) against 2.6 KB headroom. |

### 2.3 Why items 1–3 have no PoC
They are absent features, not wrong behaviour of an existing check. A unit test can only show "there is no pause", which proves nothing beyond reading the code. Their need rests on R36/R38 data (mainnet history, 3 dislocation events), which a unit test cannot reproduce. The nearest on-chain-visible symptom (a timer-start becoming an immediate liquidation after a band touch) is what `test_POC_R43_StaleTimerRedipLiquidatesAtOnce` shows for item 8.

### 2.4 Fixed vs open
| | Status |
|---|---|
| One-sided pause (never pause when oracle > reference) | Fixed (R38) |
| Pause threshold 1% below reference | Fixed (R38) |
| Remember band touches during a pause | Fixed (R38 D4) |
| At the ~2 h cap: stay paused and escalate, never resume at the oracle | Fixed (R39) |
| Add tick clamp, spot-vs-TWAP or HM-liquidity check, min cardinality; remove or protect single-pool fallback | Fixed in principle (R39); mechanism per item open (§2.2) |
| Paid timer start/clear; min clear age 4 h default, user-adjustable | Fixed (owner design, R43) |
| Do NOT: 2 h TWAP instead of a pause; outlier-only pause; $25–50M per-route depth floor | Fixed (rejected) |
| Which reference feed | **Open** |
| Exact cap length (~2 h) | Open (stated as approximate) |
| **Cost of a deliberate > 1% downward push under the full safeguard set** | **Open — unmeasured** |
| **Behaviour on permissionless assets (band default w = 95e16, not 4e16)** | **Open — unmeasured** |
| Prospective evidence from D14 oracle-gap logging (live since 2026-10-27) | Open — waiting for the next dislocation |

---

## 3. UniswapV3SellWallRouter NatSpec — "no sandwich vector" (DONE)

`sellToCdtFrom` NatSpec (`UniswapV3SellWallRouter.sol:195-198` on master) claimed the oracle floor gives "full protection" and "no sandwich vector". At the default `maxSlippage = 90%` (`:78`, owner-ruled intentional) the floor only blocks a near-total loss; a sandwich can take up to ~90% of `expectedCdt`. Comment corrected to say so and that callers must pass their own `minCdtOut`. No logic change. Spec-sync skipped: cosmetic.

---

## 4. PR #24 — `Cdp.protocolTreasury` is never set at deploy; post-renounce the frozen-USDC bad-debt route reverts

### Claim
`_routeFrozenToBadDebtInternal` hands the unsold clone to `protocolTreasury == 0 ? owner : protocolTreasury` (`Cdp.sol:5036`). `DeployFullSystem.s.sol` never calls `setProtocolTreasury` (`Cdp.sol:1229`, `onlyOwner`). After `renounceOwnership` (`AccessControl.sol:197-202`) `owner == 0`, so `PositionCustody.detach(0)` reverts `ZeroAddress` (`PositionCustody.sol:329`). `Auction.concludeUnsoldBlacklistAuction` → `Cdp.routeFrozenToBadDebt` therefore always reverts: an unsold frozen position can never reach the bad-debt cascade, and its debt stays on the books. After renounce nobody can set the treasury.

### PoC
`test/UsdcBlacklistAuction.t.sol::UsdcBlacklistAuction_TreasuryUnsetPocTest::test_POC_PR24_UnsetTreasuryAfterRenounceBricksBadDebtRoute` — treasury cleared, Cdp renounced, auction expires unsold, `concludeUnsoldBlacklistAuction` reverts `ZeroAddress`; `setProtocolTreasury` then also reverts.

### Options
| Opt | Change | Size | Trade-offs |
|---|---|---|---|
| A | Deploy script sets the treasury (e.g. `FounderRevenue`, the RevenueDistributor reserve, or the governance multisig) and its conformance block `require`s it non-zero | 0 B (script only) | Smallest. Choosing the address IS the decision. A multisig recipient is a trusted party holding recovered USDC. |
| B | A + make the setter governance-timelocked instead of `onlyOwner` so it survives renounce | Cdp +100–200 B | New loss-bearing param ⇒ CAPITAL_LOSS_SURFACE row (N2). |
| C | Change the fallback at `:5036` to a contract address that always exists (e.g. RevenueDistributor) | Cdp ~+20 B | Removes the zero-owner trap even if the deploy forgets; needs that contract able to `claim` from the clone. |

Open: which address receives recovered frozen USDC.

---

## Recommended sequencing
1. §4 option A is a deploy-script change with no contract logic; it can go in when the pause lifts.
2. §1: decide A vs B (or both) together with Q41-M2's `evict`.
3. §2: decide the reference feed and the item-6 fallback first; they decide whether liquidations pause in a genuine crash. **The single most important open number is the cost of a > 1% downward push under the full set.**
