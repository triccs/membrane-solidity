# Liquidation gas — decisions for the owner

Rule in force (owner, 2026-09-16): any functional behaviour change is run through the owner, and
decisions are batched here at the end. Everything in this file is **NOT implemented on the
mainline gas branch**. Gas figures are net of refunds against the steady cold liquidation
(775,517 at the time of the sweep; 759,286 now) and come from the slot-level model in `gas-audit/results/SLOT-MAP-S2-steady.md`, which
reproduces the measured refund exactly (104,800) — they are EVM arithmetic on a recorded trace.

Shipped on `feat/liquidation-gas-neutral` (behaviour-neutral: identical traces, ABIs, storage layouts; suites unmodified; each separately refuted):

| Commit | Change | Steady cold liquidation (1% fixture fee) |
|---|---|--:|
| `5dd3ed9c` | R1 tier-occupancy bitmap in LiqQueue | 929,960 → 775,517 |
| `076fbce7` | N1 transient reentrancy guards (engine, queue, escrow) + hoisted queue walk bound | → 765,664 |
| `b71bf811` | C4 registry draw session in transient storage | registry-wired shape 845,269 → 814,613 |
| `1bc4d5f4` | C6 `liqFee` packed beside `feeExtractor` (ABI-identical getter) | → 763,599 (registry-wired 812,548) |
| `d09c0000` | N3 Debt hot config packed behind ABI-identical getters; escrow read-after-write removed | → **759,286** (registry-wired **808,235**) |

With your 2026-09-14 ruling applied (protocol liquidation fee 0; the engine already skips that leg): **742,495** plain, **791,444** registry-wired (the production configuration).

One disclosed edge in a shipped commit, for your acknowledgement: **C4** makes the registry's draw session transient, so `legCredit` can no longer be called in a *later transaction* than the `legConsume` that opened the session (it would revert `NoOpenDraw`). Under the deployed wiring the LiqQueue is the only caller and always pairs the two calls inside one loop iteration, so this is unreachable; it would only matter if `liquidator` were ever pointed at something else. Revert `b71bf811` alone if you would rather keep persistent sessions (cost: 30.7k gas per registry-wired liquidation).
A separate refuter verified the stronger statement: whenever the old code left a session open at the end of a transaction (the queue skips `legCredit` when nothing filled), that session was all-zero, so a later-transaction `legCredit` was a silent no-op; now it reverts. No value could move either way.

Two caveats the refuters raised on shipped commits (neither is a behaviour change):
- `1bc4d5f4` moves every `LiquidationEngine` storage variable declared after the old `liqFee` position up by one slot. No proxy or upgrade path exists, so only an off-chain tool reading raw slots would notice.
- `LqProfileRegistry` has no reentrancy guard of its own (pre-existing); its safety rests on `LiqQueue.liquidate` being `nonReentrant` and the only `liquidator`. If a second liquidator is ever wired, revisit both the guard and the transient session.

| # | Change | Gas per liquidation | What is observably different | Who is affected |
|---|---|--:|---|---|
| D1 | Stop persisting the engine's `_stats` ring; keep the `StatsAppended` event (optionally add `timerStartedAt` to it) | **−96,000** for a deployment's first 500 liquidations, −26,000 after the ring wraps | `statsLength()` / `statAt(i)` views go away (or return empty). History lives in events only | No on-chain reader, no lens, no app code. Quint spec mirrors `liquidation_stats` (`qnt:110`) and `inv_liquidation_stats_capped`, so the spec model changes. `lastLiquidationTimestampForAsset` is NOT part of this (LtvDisco reads it) |
| D2 | Delete `Cdp.repayPropagation` (written every liquidation, never read on-chain) | −16,800 | The public getter `repayPropagation()` disappears from the ABI | App ABI file lists it; no functional use found |
| D3 | Hand the liquidation result from the engine to Cdp as a return value (or transient storage) instead of the `_lastResult` storage stash | **BUILT + MEASURED: −28,482** (`52442726`; est. was −30,700) | `lastLiquidationResult()` no longer shows the last liquidation after the transaction. The legacy-engine fallback (decode failure → full close) must be preserved | 3 test files and 2 local mock engines; no app/lens reader |
| D4 | Resolve each price once per liquidation and reuse it (today: 11 oracle reads for one collateral; 6 `getPrice` + 5 `isPriceSafe`) | **BUILT + MEASURED (`c7e7f6d8`): −22,097 with the real Oracle+ChainlinkAdapter stack, but +1,129 against the gas suite's stub oracle and +22,580 on a 20-position batch.** Both estimates below were wrong — the real-stack one by ~2.3x, the stub one in SIGN. The memo's bookkeeping is a flat 3,602 gas/liquidation, so it pays only above ~515 gas per redundant oracle read. ~~−~50,000 with the real Chainlink adapter stack (69,895 measured for 11 reads); −~7,000 on the stub~~; several times more for a Pendle-PT source | The liquidation uses the price read at entry throughout. Today the engine re-reads after the venue-recall external calls. Identical for Chainlink and TWAP sources (cannot move intra-tx); for an ERC-4626-unwrap source a venue callback could move `convertToAssets` mid-tx and today's later read would see it | Closes a mid-transaction manipulation window rather than opening one, but it is a change in which price the second half of the path sees |
| D5 | Seize collateral CDP → Escrow directly, skipping the LiqQueue hop | −~10,000 | One fewer ERC-20 `Transfer` log per liquidation; LiqQueue never custodies collateral even transiently. Final balances identical | Indexers that follow token flow; the engine↔queue internal call contract |
| D6 | ~~Protocol liquidation fee accrues to a claimable balance instead of transferring each time~~ | moot | Owner ruled the protocol liquidation fee is 0 (2026-09-14, `318f3915` on `feat/qracing-gas-ceiling`); the engine already skips the leg when the amount is 0 | — |
| D7 | Fold the escrow's separate "receive collateral" booking into the seizure transfer | −~16,000 | Escrow `move(OP_RECEIVE_COLLATERAL)` call and its event disappear; ledger updated in the same step as the transfer | Touches the escrow `_move` seam that exists for EIP-170 reasons and the custody ruling |
| D8 | Event diet on the liquidation path (22 logs / 55 topics / 1,088 data bytes today, est. 37,579) | −~20,000 (design-dependent) | Fewer / merged events. Spec `01-credit-core.md` lists 7 of them as interface | No functional consumer in the app today; tests assert `CallerFeePaid`, `ProtocolFeePaid`, `DebtRetired`; two invariant suites hash `SlotConsumed`'s signature |
| D9 | Per-asset "probe for blacklist" flag (default ON for fiat-style tokens) + reuse the freeze verdict within the transaction | −6,000 − 1,400 | Tokens flagged off are never probed with `isBlacklisted`/`isBlackListed` (6 reverting staticcalls per liquidation today for tokens that lack both selectors) | The USDC custody ruling makes probing load-bearing for fiat-style tokens; a wrongly cleared flag would miss a freeze |
| D10 | Skip `Debt._checkInvariants()` on the decrease-only paths (`decreaseOutstanding`, `settleRevenue`) | −12,600 | A defence-in-depth revert is no longer evaluated when debt only goes down. A monotone decrease cannot newly violate the three invariants it checks | Anyone relying on the runtime assertion as a tripwire |
| D11 | Pack `SupplyCap` (`cap`, `current` as uint128) and cache `supplyCapIndex` | −5,000 | Public getter types narrow to uint128; caps bounded at 3.4e38 | ABI consumers of `supplyCaps(i)` |
| D12 | Drop 4 of the 8 `balanceOf` tripwires around the collateral transfers | −3,700 | Pre/post balance-delta checks on stock ERC-20 collateral are removed | They are the protection against fee-on-transfer / rebasing collateral short-delivery; keep them for any non-standard token |
| D14 | Give `setLiqDebtMinimum`, `setResidualDustValue` and `liquidationDelay` explicit upper bounds (they have none today) so the engine's hot config packs into the address slots | −6,300 | Owner calls with values above the new bounds would revert where today they are accepted (any sane value is far below a uint96 / uint64 bound) | Admin surface only. Without bounds the packing would silently truncate, so it was not done in the neutral lane; only `liqFee` (already capped at 5e16) can pack neutrally |
| D13 | **Bug fix, BUILT on isolated branch `fix/liqqueue-updatequeue-grow-reinit` (`fb1b778d`, one commit on top of the mainline gas tip), not merged.** `LiqQueue.updateQueue` grow re-initialised `productSnapshot = 1.0` on tiers that still held partially drawn bids after an earlier shrink | 0 (every gas scenario identical) | After the fix a grow leaves any tier with `productSnapshot != 0` untouched (one line). Pre-fix, reproduced by toggling the guard: tier P reset `999997e12 → 1e18`, Σ live bids 1,000,000 > escrowed 999,997, and the last bidder's retract panicked 0x11. `liqPremium`/`lastTotal` are write-only fields, so skipping them changes nothing | Owner-only path; pre-existing on master. Ships with a regression test and the grow direction added to the fuzz handler (unfixed, the fuzzer finds it in a 5-call sequence). A separate refuter could not break `productSnapshot == 0 ⟺ never initialised` (5 write sites, the only floor-to-zero path is clamped at 1) and confirmed no bid can ever sit in an uninitialised tier. **Note for your ruling:** the fix also removes an accidental owner lever — today a shrink→grow round trip resets a drawn tier's product to 1.0, which inflates existing bidders' claims above what the tier escrows; after the fix a round trip is a true no-op on tier state. The only view that changes is the intended one: `getSlot(...).productSnapshot` on a re-exposed live tier returns the drawn-down value instead of 1e18 |

Sum if everything above is approved: about −260,000 for the first 500 liquidations (−190,000 after the
stats ring wraps) on top of the neutral work, before the Pendle-PT oracle multiplier on D4.

## Policy questions (not behaviour changes, but yours to rule)

| # | Question | What hangs on it |
|---|---|---|
| P1 | May behaviour-neutral gas edits grow `Cdp` by a few bytes? Cdp measures 54,518 B on this branch (EIP-170 limit 24,576; `audit/size-baseline.txt` still says 47,962, so `scripts/check-sizes.sh` is already red for it on master). | Three neutral Cdp items are built and proven but parked because they add bytes: transient reentrancy guard (−2,000 gas, +2 B), cached array lengths (−4,000, +8 B), no-op SSTORE guards (−2,400, +13–15 B). As one measured configuration: about −8,000 gas for +38 B. |
| P2 | The size baseline file is stale on master for `Cdp` (+6,556 B) and `LiquidationEngine` (+1,083 B). Refresh it, or treat the gate as advisory until the launch-campaign shrink? | Until it is refreshed every PR that touches those contracts shows red for a reason unrelated to the PR. |

| P3 | Batch N1 (shipped, behaviour-neutral) puts EIP-1153 transient storage on the core liquidation path (engine, queue, escrow). The vault layer (`CuratorVault`, `DeploymentVaultBase`, `LqBidderVault`) already depended on it. | Deploy targets must support EIP-1153 (Ethereum mainnet and Base do). Worth one line in the deploy runbook; revert `076fbce7` if a non-1153 chain is ever targeted. |

Measured lesson for anyone doing byte-sensitive edits here: under via-IR at `optimizer_runs = 200` size deltas are not additive — hoisting one local in `LiqQueue.liquidate` alone cost +385 B, while the same hoist inside a three-item configuration cost +66 B. Select and measure configurations, never sum per-item deltas.

## Findings outside gas that need your eyes

| # | Finding | Status |
|---|---|---|
| F1 | **The LiqQueue invariant suite was vacuous for liquidations.** `setUp` never called `q.initialize(POSITIONS)`, the constructor zeroes `positionsContract`, so every fuzzed `liquidate` reverted `NotPositionsContract` into the handler's `try/catch`. Every draw-dependent invariant in `test/invariants/LiqQueueInvariants.t.sol` had only ever seen submit/retract sequences. | Fixed test-only on the mainline gas branch (`b7bac6fd`): queue initialised, liquidations sized to reach high tiers, ghost counters + a deterministic "actions land" test. On the shipped contracts the suite is 30/30 across three runs, and the R1 mask/supply invariants also hold at depth 200. |
| F2 | With liquidations landing, the tightness half of `invariant_total_bid_amount_matches_active_sum` (`totalBidAmount − Σ live ≤ number of bids`) is not a true invariant: per-retract floor residue accumulates. Green at the configured `runs=256, depth=50`; at depth 400 it fails `2 > 1` on a sequence with no resize at all. The safety half (`totalBidAmount ≥ Σ live`) always holds. | Pre-existing, not caused by any change here. Test-side I replaced the refuted clause with a true one (`gap ≤ bids + landed retracts/claims`, a handler ghost; holds at depth 400, which also measures the drift at ≤ 1 wei per accrual). Whether the contract should stop stranding that wei is your call. A refuter sized it from the code (not measured): about 1 wei per accrue-then-retract, because `_accrueBid` re-floors the bid and `totalBidAmount` is never debited for the lost wei; it is not lost to the protocol (it ends up with later bidders). It also noted the gap can be a whole bid, not a wei, when a bid is two scale steps or an epoch behind (`_calculateRemainingBid` returns 0 while `totalBidAmount` still carries it). A true invariant would be `gap ≤ bids + accrual count` with a handler ghost, or a value-conservation check against the escrow ledger. |
| F3 | `totalBidSupply()` counts wei dust left in a tier with no bids, but the consume step refuses it (`slotTotal = bids.length == 0 ? 0 : totalBidAmount`), so a dust-only tier makes the queue report a wei more fill capacity than it can deliver; the dust is folded into the tier again when a new bid arrives and is then burned with the proceeds going to the new bidders. | Pre-existing, wei-scale, preserved exactly by R1 (that is what the refuted first cut changed). Zeroing `totalBidAmount` when the last bid leaves would remove it — a behaviour change, so it is here rather than done. |
| F4 | While a tier is outside a shrunk premium window its CDT stays escrowed but `totalBidSupply()` / `escrowedBidSupply()` exclude it, so reported supply drops on a shrink and jumps back on a grow; the engine sizes seizures off that number. Bidders in an out-of-range tier can still retract and claim. | Pre-existing, by construction of the window; noted because resizing a live queue has visible side effects. |


## P2 batch — D3 and D4 are BUILT and measured on `proposal/liquidation-gas-behavioral`

| commit | item | S2 steady | S2 fee0 | S1r fee0 | S7d (real adapter) | size |
|---|---|--:|--:|--:|--:|---|
| `52442726` | D3 engine result → transient storage | −28,482 | −28,482 | −28,482 | −28,482 | LiquidationEngine −219 B |
| `c7e7f6d8` | D4 per-liquidation oracle price cache | **+1,129** | **+1,129** | **+1,129** | **−22,097** | **Cdp +722 B** |

Full evidence — design, reader sweeps, trace diffs, suite counts — in
`gas-audit/P2-PROGRESS.md`. Three things need your eyes:

1. **D4 is a REGRESSION against a cheap oracle.** It removes the same 7 redundant
   oracle reads on every scenario (11 reads per liquidation become 4), but its
   memo costs a flat 3,602 gas, so it only pays when a redundant read costs more
   than ~515 gas. The real Chainlink stack charges ~3,670 per warm read and D4
   wins by ~9x; the gas suite's stub charges ~350 and D4 loses. Judge it against
   the oracle you will actually deploy (a Pendle-PT source is heavier still) — or
   take D3 alone, which is unconditional.
2. **D4 grows `Cdp` by 722 B**, which is policy question P1 above. The first
   working implementation was +1,407 B; this is the smaller of the two.
3. **D3 disclosure:** `test/W6Stage3LqVirtualBid.t.sol`'s
   `test_DebtDecrement_BacksTheBurn_ThroughTheRealCascade` reads
   `lastLiquidationResult()` after the liquidating call returned. It passes in the
   repo's default mode (a whole test function is one transaction, so the
   transient record is still live) and FAILS under `--isolate`. No assertion was
   weakened to hide it.
