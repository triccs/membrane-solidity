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
| P1 | May behaviour-neutral gas edits grow `Cdp` by a few bytes? Cdp measures **54,518 B on the neutral branch `feat/liquidation-gas-neutral`** and **55,019 B on this proposal branch `proposal/liquidation-gas-behavioral` (D4 included)** — both numbers appear in this file and they are different branches, not a transcription error (EIP-170 limit 24,576; `audit/size-baseline.txt` still says 47,962, so `scripts/check-sizes.sh` is already red for it on master). | Three neutral Cdp items are built and proven but parked because they add bytes: transient reentrancy guard (−2,000 gas, +2 B), cached array lengths (−4,000, +8 B), no-op SSTORE guards (−2,400, +13–15 B). As one measured configuration: about −8,000 gas for +38 B. |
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


**F5 (found 2026-09-17 answering the owner's keeper-fee question) — the engine's caller-fee reference contradicts the 2026-08-16 ruling.** `contracts/LiquidationEngine.sol:1680` measures the ramp from `M × 1.04` in delayed mode (commit `6039d8c5`, 2026-08-15); the ruling a day later says from M on every path ("window width IS the window-path fee"). Effect today: `callerRate = 0` at both delayed-mode triggers, so the basefee stipend is the keeper's only pay there — which is why removing the stipend (owner lean) is not separable from this. Also the code normalises by L (`(L−ref)/L`), Euler-exact is `(L−M)/M` (3.85% vs 4.00% at the breach). **OWNER RULED 2026-09-17: "The fee % should be current LTV / max LTV − 1 on both triggers."** → to be implemented as its own fix branch off master (`fix/caller-fee-euler-exact-from-max-ltv`): reference AND normaliser = `avgMaxLtv` on every path; cap and stipend untouched (stipend removal stays a separate open decision).

## Fee rulings BUILT on `fix/caller-fee-euler-exact-from-max-ltv` (off master) — parent-verified 2026-09-17, refuted, decisions pending

| commit | ruling | verdict |
|---|---|---|
| `e3966935` | caller fee `(L − M)/M` on every path | mergeable as-is; N1 instance test fails on master (old ramp paid 0 on the whole timer-expiry path AND at the 4% breach; masked in tests by the stipend being 0 at forge's default basefee) |
| `eaa2249d` | stipend + `50 × stipend` chunk floor removed | clean, byte-identical floor logic; premise fails on insolvent positions (see below) |
| `0a666cb2` | `FEE_RAMP_CAP` deleted; equity cap `(caller+protocol) × repay ≤ max(0, C − D)` — **OWNER RULED 2026-09-18: NO cap at all** ("We rather the liquidation run then it pay the Keeper 0 at 100% LTV … either partial bad debt or full bad debt"); commit 5 replaces the equity bound with the physical bound only | **NOT mergeable as-is** — three design consequences for the owner: (1) from L ≈ 0.915 (M = 80%, partial repay) the keeper takes ALL remaining equity and the position lands at exactly 100% LTV; (2) the cap uses PRE-liquidation equity and the fee is computed BEFORE the queue sells at its premium, so when the cap binds post-liquidation equity is −(repaid × premium) — up to 30% of the repaid amount at LQ_MAX_PREMIUM; fix = take the fee after the queue/sell-wall legs settle; (3) positions at ≥ 100% LTV pay zero caller and protocol fee |
| `ef024220` | `temp_ltv ≥ 10%` at registration, both paths — **OWNER RULED 2026-09-18: floor Disco's output too** (commit 6); below-floor post-bootstrap = removal semantics → chip `task_ecc0d18f` | registration side complete; GAP: post-window `currentMaxLTV` returns Disco's average unfloored, so 0 < M < 10% is reachable (slashed pool at ratio 1e15) → every position liquidatable at L = 0.2%; recommend flooring Disco's output at 10% too |
| `5515483e` | **commit 5 — NO fee cap** (`_applyFeeCap` back to the physical bound `(caller+protocol) × repay ≤ collateralValue`, proportional scaling, `FeeCapHit` on either leg) | parent-verified 2026-09-18 (engine 68/68, invariants 29/29, Stream4, W6, Cdp 127/127; engine 22,046 B); **REFUTER: SHIP-BLOCKING as written** — the fee base on a SOLVENT position is the partial repay chunk, so the whole-lot regime `(L/M − 1 + liqFee) × (L−B)/(1−B) ≥ 1` is reachable while solvent for low-M assets (M = 50% → L ≥ 99%; M = 10%, the new floor → L ≥ 40%: a 60%-over-collateralised borrower loses 100% of collateral to fees and the full debt books as bad debt); at insolvency recovery is worse than the old 20% cap for every L > 1.2·M and zero past ≈ 2·M (full bad debt AND a paid keeper); fee monotone in L ⇒ keepers paid to wait; `liqFee == 0` ⇒ keeper paid 0 when the bound binds (single leg lands on `posAmount`, V-LE-04 drop). **Owner decision pending: bound = (1) `k × collateral`, k ≈ 50% governance; (2) equity while solvent, `k × collateral` at insolvency; (3) Euler-style governor rate cap.** Docs to fix either way: CAPITAL_LOSS citation "row L5" → A7/A7b (`LiquidationEngine.sol:393,2338`); `onboarding_ltv.qnt` unfloored divergence → PORT-ONLY; `_setPosition` must derive `currentLtv` from D/C |
| `5b4c4bcb` | **commit 6 — Disco output floored at 10%** (`currentMaxLTV`: nonzero Disco value below `MIN_STARTING_LTV` clamps up; zero → `temp_ltv` unchanged) | parent-verified (Collateral 53/53, invariants 19/19, LtvDisco 120/120; 8,476 B); refuter OK — every branch ≥ 1e17; end-to-end Cdp → currentMaxLTV → avgMaxLtv path still untested |

My run: engine 22,205 → 22,094 B, Collateral 8,352 → 8,446 B; 13 affected suites green; one unrelated pre-existing fuzz failure (`R22AllocatorCostBasis`, allocator code this branch does not touch — task chip spawned). Fixups queued (tests): vacuous Stream4 class detector (all fixtures at equity 0), fuzzes that set `currentLtv` independently of balances, `FeeCapHit` silent on protocol-only binds, stale docs (`03-KNOWN-BY-DESIGN.md:476`, `01-credit-core.md:2629`, `docs/CARRY-VAULT-FACTORY-DESIGN.md`).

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

### P2 refuter verdict (2026-09-17) — D3 stands; **D4 as built is NOT recommended**

An independent read-only refuter went through both commits; I re-opened every cited line.

**D4 (`c7e7f6d8`) weakens three safety checks, none of which its commit message discloses:**

1. **Post-op solvency assert is no longer live.** `_assertPositionSolventPostOp` now takes the collateral price
   from the memo (`contracts/Cdp.sol:4682`) and the credit price from the memo seed — i.e. the PRE-cascade
   snapshot — while its own header still says "LIVE oracle … deliberately INDEPENDENT" (`:4676`). A price that
   falls during the cascade lets a liquidation stand that STEP 6 used to revert; a price that rises now reverts one
   that used to pass.
2. **The engine's `AssetFrozen` hard stop goes blind to a breaker tripping during venue recall.** STEP 3 stamps
   `safe = 1` per denom (`:2098`); `_isPriceSafeView` then answers from the memo (`:4364`), and the engine reads it
   AFTER `_step1_5_venueRecall`'s external calls.
3. **The memo is still open across STEP 7's external call** (`startBlacklistAuction`, `:2262`; memo closed at
   `:2270`), so the blacklist auction's stored `frozenFaceValue` can be priced from the pre-cascade snapshot.
4. Every public Cdp view served to a third party mid-liquidation (`positionCollateral`, `positionCollateralValue`,
   `quoteFrozenAuction`) answers from the memo. No exploitable integrator found in this repo — unmodelled, not proven.
5. Gas design: the STEP-2b resolver's memo reads can never hit (pure overhead — the source of the +1,129 on a cheap
   oracle); the documented "unsafe = 2" encoding is never written (dead branches).

**D4-narrow design (2026-09-18), against the stable-collateral branch's replacement for STEP 6:** that branch swaps `_assertPositionSolventPostOp` for `LiquidationRaisedLtv` (`debtPost × cvPre > debtPre × cvPost`, worktree B `Cdp.sol:2236`) and RE-RESOLVES prices live at STEP 6. D4-narrow therefore: memo opened at STEP 2b, served ONLY to the engine-facing reads during STEP 4 (`positionCollateral`, `accrueAndReadDebt`, never `_isPriceSafeView`), closed BEFORE STEP 6, so the post-check reads live in both branches; the STEP-2b resolver skips the can't-hit memo reads; the dead `unsafe = 2` encoding goes. Expected saving vs D4-as-built: most of the −22k on the real adapter (the STEP 6 re-read costs one oracle round per denom). **D4-narrow BUILT `bbf83cc2` (2026-09-18; parent spot-checked the gate/close/live-assert; suite run pending):** safety axis never memoised; memo readable only from the engine's frame (`_liqMemoGate` = reader | epoch); closed at STEP 4.1 the instant `engine.liquidate` returns, so the post-op assert and the blacklist-auction quote read live; can't-hit reads removed; Cdp 55,019 → 54,677 B. Seven new tests, five of which FAIL on D4-as-built (third-party read served 40e18 vs live 20e18; auction lot 110e18 vs 105e18; post-op assert not reverting; breaker trip invisible). **Measured: −4,808 on the real Chainlink adapter (S7d) and +1,756 on every plain scenario** (vs no D4 at all); the design's ceiling is −7,342 because only 2 of D4's 7 removed reads may legally be memoised (3 safety reads and 2 post-op reads must stay live). **Recommendation: REJECT D4 (revert `c7e7f6d8` + `bbf83cc2` together), keep D3.** The 8k bar set above is structurally unreachable. **Queued rework, to be built and re-measured before this goes on the final list:** never memoise the
safety axis; the post-op assert reads live; close the memo before STEP 6; serve the memo only to the engine's own
reads; drop the can't-hit reads and the dead encoding. If the real-adapter saving falls below ≈ 8k, the
recommendation becomes "reject D4, keep D3".

**D3 (`52442726`) confirmed:** write sites map 1:1 in the same order relative to external calls; same-tx staleness
is strictly improved (`_lrValid = false` at the top of every run); transient slot bases are collision-free; no
off-chain reader of `lastLiquidationResult` in membrane-app. To fix on the branch: make the W6Stage3 assertion
isolate-clean (capture inside the call); pack the four small transient scalars into one word (≈ 4 TSTORE/TLOAD).
Noted, pre-existing: the engine→Cdp readback window is safe only because `_isFrozenFor` is `internal view`
(STATICCALL) — a load-bearing property nobody had written down. No storage-layout CI gate exists for the engine.

## Added 2026-09-17 (owner conversation): minimum debt, stablecoins, and new gas items

**Why gas is a product parameter here.** A position can pay its keeper only out of its buffer at the trigger, so `minimum liquidatable debt ≈ liquidation gas cost ÷ (1/maxLTV − 1)`. At the measured 760k gas and ETH ≈ $3,600: 1.5 gwei (2025 baseline) → $16–21 for 80%-LTV collateral and $98 at 96% LTV; 50 gwei → $550–680 / $3,300; ~450 gwei (reported peak on 2025-10-10, fees elevated ~9 h) → $4,900–6,100 / $29,500. The deploy script's position minimum is 20 CDT (`DEBT_MINIMUM = 20e18`, `script/DeployFullSystem.s.sol:192`), static, i.e. at the floor only in calm gas. On 10-10 blue-chip small positions could have waited out the spike (20–25% buffer vs a 12–15% move over ~9 h); 96%-LTV collateral cannot wait (a 4% depeg consumes the whole buffer).

**Owner ruling 2026-09-17:** stablecoin-collateral positions skip the delay/window; stable and volatile collateral never share a position; the stablecoin label is set at asset creation. Tracked as its own task (branch `feat/stable-collateral-no-delay-isolation`), not on this branch.

| # | Item | Expected effect | Status |
|---|---|---|---|
| D15 | **Deferred LiqQueue settlement (owner's idea).** A liquidation records what each tier consumed and received in one packed cumulative slot; the product/sum indexes are folded in before the next bid-set change in that tier (submit, retract, claim, waiting-bid promotion). Exact while a tier's bid set is fixed (pro-rata consumption composes); differs at wei level (fewer floors) and in when views update unless they fold pending in. Full drains stop looping over every bid — BEFORE D15, `_drainSlot` was O(bids in tier) with NO cap on active bids per tier, a liveness risk on its own; D15 deleted it (the name survives only in historical notes). | **BUILT + MEASURED: −31,596 steady, −157,003 on the 3-tier/two-drained shape, and a 200-bid drain goes 1,980,152 → 118,774 gas.** Bidder side pays it back at +68,148 on the first `submitBid` after a run of liquidations, +4,719 retract, +3,801 claim. Size +1,108 B. | **BUILT `0d2537e5`, parent-reproduced 2026-09-17:** S2 steady 602,517 → 570,921 (−31,596); S3 three tiers/two drained 926,092 → 769,089 (−157,003); 200-bid tier drain 1,980,152 → 118,774 (flat in bid count); bidder side pays once per pending era: submitBid worst +68,148, retract +4,719, claim +3,801. Differential vs the eager copy: worst 5,872 wei, bidder shortfall 0, masks bit-equal; all 13 affected suites green (my run). **REFUTED + FIXED 2026-09-17 (D15b).** The refuter found the MECHANISM sound and the EVIDENCE vacuous: the two headline differential numbers were logged and never asserted behind a ~1e15-wei tolerance; collateral conservation was vacuous (1e30 pre-minted to the queue); `claimLiquidations` was excluded from revert parity by a try/catch; the waiting-promotion test created no waiting bid. All four closed, plus the owner's LAZY-COMPACTION ruling and a `CumulativeDrawOverflow` cliff on `cumColl`. Re-measured `-isolate-P3-D15b`: liquidation path UNCHANGED to slightly cheaper (S2 steady 570,921 -> 570,679; S3 769,089 -> 768,883; batch N20 6,411,293 -> 6,406,472; worst regression S3b +280). Bidder side IMPROVED: submitBid worst +68,148 -> +48,260, 200-bid drain 118,774 -> 111,515. Differential now ASSERTS shortfall == 0 and worst 15,259 wei against a derived 448,641,864-wei bound. Size 23,509 B, 1,067 B under EIP-170. Still OPEN for the owner: the observable changes in the numbered list below, and the Rust-side port change.  **Fixups `549ee26e`…`08203abc` parent-reproduced 2026-09-18:** lazy compaction on claim/retract (owner ruling), counters zeroed at fold, differential now ASSERTS (worst deviation 15,259 wei vs derived bound 4.49e8; shortfall 0), escrow-funded conservation, claim in revert parity; LiqQueue 23,509 B (1,067 B under EIP-170); S2 steady 570,679 / S3 768,883 / batch N20 6,406,472 — identical in my run; 97+16+30+8+10 LiqQueue-side tests green. **SECOND REFUTER CLOSED `a933abd7`…`e8e80eb8` 2026-09-18:** (1) zero-at-fold REPLACED by a THRESHOLD RESET at 2^127 — zeroing re-armed a 20,000-gas zero→non-zero SSTORE on the LIQUIDATION path once per era (+17,088 MEASURED, invisible to every era-1-blind gas scenario); the prefix scheme is back and the 2^128 cliff is closed by the reset, pinned by a new `--isolate` test (era-2 draw after a fold 129,717 vs 132,127 with no fold; 146,805 under the reverted code). (2) Differential: floor count 4 → 6 (the two `/SCALE_FACTOR` divisions in the scale-bump regime), the amplification no longer divides by the run's own `productSnapshot` (self-widening) but by a constant `SCALE_FACTOR` floor that is asserted separately, and the headline assertions moved INTO the per-op comparison. (3) **`worstBidderShortfall == 0` IS REFUTED** — it had only ever been asserted over 40 fixed seeds; per-op, the 256-run fuzz finds a 486-wei shortfall on retractable principal and 30 wei on collateral received-or-owed (~3e-18 relative), caused by a partial retract mid-run reseeding the two floor chains. The bidder property is now a BOUND (tripwire 5,000, measured worst 486, bisected), not a direction. (4) Compaction: multi-id claim where a pop moves a later target, distinct principals, `tierMasks` after every pop. Re-measured `-isolate-P3-D15c`: S2 steady 570,691 (+12), S3 768,919 (+36), batch N20 6,406,712 (+240) — +12 gas per draw, 0.002%. LiqQueue 23,575 B, 1,001 B under EIP-170.  **Third batch `a933abd7`…`0f5e66ad` (2026-09-18):** threshold reset replaces zero-at-fold (era-2 draw after a fold 129,717 vs 132,127 with none; was 146,805), +12 gas/draw from codegen, LiqQueue 23,575 B (1,001 B headroom). Third refuter: contract behaviour has NO confirmed problem; the 2^128 cliff is closed and self-healing; test-side: the product-floor assertion was not a theorem (downgraded in the next batch), four stale "shortfall 0" sentences (being fixed). **Owner-facing sentence:** under D15 a bidder's payout can differ from the eager path by wei-level rounding in EITHER direction; measured worst shortfall 486 wei of CDT and 30 wei of collateral on ≈1.6e20-wei positions (≈3e-18), only when a partial retract lands between draws on an already-drawn tier; the missing wei is stranded as escrow dust and never reaches the protocol; the 5,000-wei figure is a fitted test tripwire, the only proven ceiling is ≈4.3e15 wei (4e-6 of a 1e21 bid)  **2026-09-18 parent run at 9b75cede: RED** — the differential fuzz hits a 492,314-wei bidder-facing collateral deviation on seed 1449679427 (10× the fitted 50,000 tripwire; earlier measured worst 15,259 state / 486 bidder). The deviation sentence above is SUSPENDED pending triage (reproduce → attribute → bisect across the fixup batches → fix or re-derive). Everything else on the branch (sizes, gas, Cdp/engine/invariant suites) reproduces  **Triage 1 (`3bb9eb31`, tests only, parent-verified 17/17 at three seeds):** the 492,314 wei is ROUNDING in the BIDDER'S FAVOUR — the eager path floors per draw and its error re-enters the next sum step × k/T (4,106 on a tier drawn to dust), so the eager reference strands 492,569 wei of delivered collateral where the deferred fold strands 255; inherent to D15 (bisect byte-identical at `0d2537e5`); conservation held; magnitude tripwire now derived per sequence. **Then my 3,000-run fuzz (seed 424242) found a bidder SHORTFALL of 9,859 wei of CDT (> the fitted 5,000)** — second triage running: derive the shortfall bound, adversarial 200-round steering test, bisect. Owner-facing sentence still suspended  **Triage 2 (`693e98fe`, tests only, parent-verified: 19/19, 3,000-run fuzz green at two fresh seeds, contract untouched).** FINAL OWNER-FACING SENTENCE: the deferred queue can pay a bidder less than the pre-D15 queue, and it does not need the bidder's retract — a bid that JOINS a tier carrying un-folded draws freezes a `productSnapshot` one wei off the eager chain's, and the next liquidation turns that wei into `value/P_snap` wei: worst found 9,859 wei on a 378e18 principal (2.6e-17) across 18,000+ fuzz runs. Neither side over-attributes, conservation holds on every op, and the missing wei are stranded as escrow dust — nobody is paid them. NOT steerable: the most an attacker can do is force a flush before every draw, which drives the deferred queue exactly onto the pre-D15 one (200-round test: 0 wei gap, 0 gain, 105M gas). All bidder-facing gates are now derived bounds (`6 × (draws+1) × ceil(maxSubmit / minProduct)`) plus a 1e-9 relative sanity cap; no fitted constant remains. Inherent to D15 (bisect byte-identical at `0d2537e5`) |
| D16 | **Remove the keeper stipend** (`STIPEND_REF_VALUE`, `_gasStipendValue`, the `stipend / repayValue` term in the caller rate, and the gas-indexed chunk floor `50 × stipend` — `dMin` becomes `liqDebtMinimum` alone). | keeper pay = `(L/M − 1) × repaid chunk` only; minimum debt must be sized so that covers gas at the accepted depth | **OWNER RULED 2026-09-17: remove** — "if we choose the correct params for min debt then the % fee will always cover it." Ships with F5 on `fix/caller-fee-euler-exact-from-max-ltv` (second commit). Sizing rule for the param: `liqDebtMinimum ≥ gas$ ÷ ((L*/M − 1) × repayFraction(L*))` at the deepest LTV L* you accept before a keeper acts |
| D17 | **Make every position able to pay for its own liquidation.** Preferred: an absolute keeper buffer `B` in the trigger — liquidatable when `collateralValue ≤ debt ÷ maxLTV + B`, `B` = liquidation gas × stress basefee × ETH price per chain. Minimum debt then becomes a UX choice; spam is self-funding; fixes 96%-LTV collateral too; every gas reduction lowers `B` one-for-one. Alternatives: per-asset static minimum sized for stress gas (≈ $600 volatile / $3,300 at 96% LTV at 50 gwei — Liquity/Maker territory); cap on aggregate sub-floor debt; protocol-paid stipend for sub-floor positions; Base for the small-position product. | removes the unliquidatable band instead of shrinking it | **owner lean 2026-09-17: probably NO to the static buffer** (same objection as the stipend). With a pure %-fee a position pays its keeper only if it is large ⇒ small users must be POOLED (G3+G5), not buffered |
| G1 | **Batch liquidation entrypoint that shares fixed costs** (one price resolution, one queue walk, one escrow move and burn for N positions). Measured today through a plain wrapper: marginal 405k per extra position vs 760k alone. | est. 200–250k marginal per position | to build |
| N4 | **Skip the venue-recall external call when the accrual already proved nothing is recallable** (sweep finding 2026-09-18): `accrueAndReadDebt` reads `deployedTo.length` (`Cdp.sol:4563`), then `_step1_5_venueRecall` calls `getDeployedTo` again (`LiquidationEngine.sol:1392`) — slot map shows the same slot cold then warm. | ≈ −2,900 per liquidation without venues, byte-identical trace minus one CALL frame | building (neutral) with G4c (restore G4b's share-0 cost, ≤ +50) and the G4b revert-proof fix |
| G2 | **Mark-then-settle liquidation** (deferred state applied to Cdp): the keeper tx records the repay per position and fills the queue once for the batch; per-position collateral attribution settles lazily. | est. 50–70k marginal per position | design |
| G3 | **Lite positions**: packed two-slot layout for single-collateral, no-venue positions (liquidation touches ~3 slots instead of ~25). | large cut in Cdp's 178k self gas for small positions | **owner direction 2026-09-17: merge with G5** into one product — a separate, minimal collateral/position contract (fewer knobs, lowest possible minimum debt and capital cost, delay KEPT). Memo first: `docs/LITE-BUCKET-CDP-MEMO.md` (in progress); plan posted on the Agent Board for outside review |
| G4 | **One keeper transaction instead of two on the timer path**: batch arming, or pay the armer from the eventual stipend (`LiquidationTimer.caller` already records them). | halves keeper tx count for small positions | design — **stays relevant**: owner keeps the delay, so the two-tx keeper flow stays; for buckets one arm covers every user in the bucket  **Design mapped 2026-09-18 (verified seams):** today the arm is a full `liquidate` call — accrual write, an UNCONDITIONAL venue-recall external call (`_step1_5_venueRecall`, even with no venue), `positionCollateral`, then the `TimerStarted` early exit at `LiquidationEngine.sol:1070` returns before `_step9_feeTransfer` (`:1093`) — so the armer is never paid, and `LiquidationTimer.caller` is WRITTEN (`:1578`) but never READ anywhere (dead data in the 22.1k arm SSTORE). Proposal G4 = (a) `armTimer(owner, positionId)` / `armTimers(owner[], id[])`: accrual + `positionCollateral` + timer write only, skipping venue recall and result stashing; the batch shares the only cross-position reads (oracle price per denom, credit price) through one transient memo; (b) at `DelayExpired`/`BrokeWindow`, split the caller fee between the closer (`p.caller`) and the armer (`_timers[key].caller`, read before the `delete` at `:1585`) with a second `pullFee` leg per asset — the split ratio is an OWNER PARAMETER. Behaviour changes: arming no longer triggers venue recall; the closer's fee is shared. Collides with the stable-collateral branch's `recallOnly` lane in `_step2_collateralAssess` — build against whichever merges first  **BUILT + MEASURED 2026-09-18 on `proposal/liquidation-gas-behavioral` (G4a `e14b15d1`, G4b next commit); notes `gas-audit/P5-G4-PROGRESS.md`, results `membrane-isolate-P5-G4.json`.** G4a: a single arm goes **364,836 -> 251,815 (-113,021, -31.0%)**; batched through `Cdp.armTimers` at N=20 it is **164,521/position (-54.9% vs today)**. The batch memo pays only at scale and mostly on a real oracle: N5 stub **+1,971** (COSTS), N20 stub -9,545, N20 real Chainlink adapter **-137,543** (-6,877/position); only the CDT credit price shares, because `positionCollateral` is `view` and cannot seed the memo. G4b: the split costs **+33,285** on `BrokeWindow` (one extra `pullFee` leg to a cold, zero-balance armer). **SHIP QUESTION FOR THE OWNER: on the `DelayExpired` path the caller fee is ZERO absent the gas stipend** — `callerRate = (L - refLtv)/L` and the classification requires `L <= refLtv` — so G4b can only pay an armer on `BrokeWindow`, or out of the stipend that **D16 removes**. After D16 the arm stays unfunded on exactly the path the delay mechanism exists for. COSTS: share 0 is NOT free — **+918** on every scenario that reaches Step 9 (+848 S1, +18,360 on `S6_batch_N20`), +22 on Cdp-only lifecycle scenarios (selector dispatch). SIZE: engine **21,565 -> 23,668 B, only 908 B of EIP-170 headroom left** (G4a +1,147, G4b +956); the stable-collateral branch also grows the engine, so the two may not both fit — the headroom lever is to rebuild `_arm` on `_step1_debtAccrue` + `_step2_collateralAssess` rather than hand-rolling the classification. Cdp 54,677 -> 55,056.  **BUILT `e14b15d1` (G4a) + `0cbdf3d2` (G4b), parent-reproduced 2026-09-18 (27/27 new tests, engine/Cdp/invariant suites green, every S9 number identical):** arm via `liquidate` 364,836 → `armTimer` 251,815 (−31%); `armTimers` N20 via Cdp 164,521/position (−55%); the shared memo pays only at N20 on the real adapter (−137,543) and COSTS +1,971 at N5 on the stub; armer share 0 → 5000 at BrokeWindow +33,285 (second cold ERC20 leg). COSTS: share 0 is not free — +918 on every fee-paying liquidation (S1 555,128 → 555,976; S6 N20 +18,360) from via-IR re-layout of `_step9_feeTransfer`; engine 21,565 → 23,668 B (908 B headroom; the stable-collateral branch also grows the engine). Divergence to rule on: `liquidate` arms ANY below-threshold LTV with no timer (healthy or not); `armTimer` refuses healthy positions (`ArmNotAtRisk`). Branch artefact: on this branch DelayExpired pays a zero caller fee (old ramp), so the split bites only at BrokeWindow — with the fee fix merged, expiry pays `(L−M)/M` and the armer share applies there too. `liquidate` is permissionless on this branch; the N12 Cdp-only gate (other branch) must cover the arm entrypoints when merged. **Refuter (2026-09-18): G4a PASSES** (eligibility parity holds branch by branch; `ArmNotAtRisk` is safe — nothing relied on healthy-position arming; fuzz to be made two-sided across amnesty/frozen/instant). **G4b: DO NOT SHIP AS WRITTEN — CRITICAL:** the armer `pullFee` leg has no try/catch and `SeizureTransfer.attempt` bubbles a recipient-specific failure as a revert (`lib/SeizureTransfer.sol:99-105`), so an attacker who arms at-risk positions with a hostile address bricks their liquidation for up to 2×delay; fix (queued): revert-proof armer leg, share falls back to the closer, `ArmerFeeSkipped`. Freeze tail untested; `SEIZE_GAS_FLOOR` re-checked per guarded call (2N). SIZE: engine + G4 + stable-collateral = 24,717 B (141 B OVER EIP-170) — stable-collateral first, then rebuild `_arm` on `_step1`/`_step2` to buy back most of +1,147 B. Once the fee fix lands, DelayExpired pays `(L−M)/M` (2.5% at a 2%-over-max breach) so the armer share is real money on both paths |
| G5 | **Pooled LTV-bucket vault** for very small borrowers: one position per bucket, share accounting per user, one liquidation deleverages everyone pro-rata. | dollar-scale minimums on mainnet | merged into G3 (above) |
| Q1 | **Stable-class max LTV 96% / borrow LTV 93%** (board 2026-09-17, handed to this session; `MAX_LTV_HARD_CAP` is 90% at `contracts/Constants.sol:23`). Needs: every site the 90% cap binds (LtvDisco vote bounds, `currentMaxLTV`, Quint `COL.inv_max_ltv_hard_cap`), CAPITAL_LOSS rows A3–A5, and an N2 CAPITAL_LOSS row BEFORE the handler. | stable buckets at 96% | **queued LAST** (owner: "add this to the end of the queue"); depends on the stable-label branch and on D16/F5 for keeper break-even at 96%  **Impact map 2026-09-18 (explorer, spot-checks pending):** single global constant `MAX_LTV_HARD_CAP = 9e17` (`contracts/lib/Constants.sol:23`) binds at `Collateral._registerAsset:285`, `currentMaxLTV:389`, `LtvDisco.createQueue:790` + `queryAverageLTV:1716`, Cdp borrow-LTV derivation (`ltv − BORROW_LTV_GAP`, `:1443`, `:4782`), invariants (Collateral/Cdp), Quint (`access_control.qnt:51`, `collateral.qnt:143`, `cdp.qnt:858,1152`, `param_governance.qnt:31,88`), CAPITAL_LOSS rows A3–A5. **HARD DEPENDENCY:** the class key `AssetParams.is_stablecoin` (immutable, `isStablecoin()`, `requireSameCollateralClass`) exists ONLY on `feat/stable-collateral-no-delay-isolation` — Q1 must be built on top of that branch. Design: `STABLE_MAX_LTV_HARD_CAP = 96e16` beside the volatile 90%, branched on the label at the four binding sites + invariants/Quint + a new CAPITAL_LOSS row BEFORE the handler (N2). Arithmetic at 96/93 with `repay = D(L−B)/(L(1−B))`: repay 51.8% of debt at L = 96.5%, 72.9% at 98%, full close only at ≥ 100%; seized collateral incl. 4% + 1% + LQ premium ≤ 82% of C at 98% → fees never exhaust collateral before 100%. Tests pinning 90% that MUST change: `test/Constants.t.sol:14`, `CollateralInvariants.t.sol:32-81`, `CdpInvariants.t.sol:310-325`, `Collateral.t.sol:108,287`, `LtvDisco.t.sol:1050,1672,1705,1730`, `regression/DiscoOracleWiring.t.sol:84` |

**P1 refuter notes (proposal commits D1/D2/D10/D14):** stated changes and mechanics confirmed. To fix on the branch: D14's constructor narrows two defaults without the new cap check; D2 invalidates the seed-corpus anchor CDP-C-6; D1 leaves a dead `inv_stats_capped` predicate; D1's commit body wrongly says `timerStartedAt` is unrecoverable (`LiquidationTimerStarted` carries it). For the ruling: accepting D1 or D2 is a TWO-REPO change (the drift gate diffs this repo's Quint tree against membrane-core's); and D1 could save ≈ 2k more because `StatsAppended` duplicates `LiquidationOutcomeFinalized` on the main path.


## P3 batch — D15 is BUILT and measured on `proposal/liquidation-gas-behavioral`

Full evidence — design, exactness argument, differential output, every test edit —
in `gas-audit/P3-PROGRESS.md`. Also on this branch: `fixup(P1)` (`6cc99e56`) closing
the three P1-refuter items (constructor cap guard — 0 B, 0 gas; seed-corpus CDP-C-6
re-anchor; the dead `inv_stats_capped` deletion).

**What D15 does.** `LiqQueue.liquidate` now only RECORDS, per tier, the CDT consumed
and the collateral received, into one packed never-zeroed slot. The Liquity
product/sum/epoch/scale indexes and the `epochScaleSum` entry are folded in ONCE,
before that tier's next bid-set change (`submitBid`, `retractBid`,
`claimLiquidations`, waiting-bid promotion); views fold on read. A full drain is just
`totalBidAmount` hitting zero — **no walk over the tier's bids at all**.

| scenario | P2 (D3+D4) | P3 (D15) | delta |
|---|--:|--:|--:|
| S2 steady | 602,517 | 570,921 | **−31,596** |
| S2 steady fee0 (the production config) | 585,726 | 554,130 | **−31,596** |
| S1r registry-wired fee0 | 634,675 | 603,111 | −31,564 |
| S3 — 3 tiers, two drained | 926,092 | **769,089** | **−157,003** |
| S3b — 30-tier walk | 719,101 | 687,679 | −31,422 |
| batch N5 / N20 | 1,850,501 / 6,448,964 | 1,819,205 / 6,411,293 | −31,296 / −37,671 |
| **`liquidate` draining a 200-bid tier** | **1,980,152** | **118,774** | **−1,861,378** |

That last row is the liveness item: there is no cap on active bids per tier, so the
eager drain was unbounded. Measured flat on the deferred side — 20 bids 118,768 vs
200 bids 100,670.

**Where the cost went.** On a tier carrying three unsettled draws: `submitBid`
232,207 → 300,355 (**+68,148**), `retractBid` 121,220 → 125,939 (+4,719),
`claimLiquidations` 84,831 → 88,632 (+3,801). Paid ONCE per pending era by whoever
acts first, not per liquidation.

**How exact it is — measured, not argued.** `test/LiqQueueDeferredDifferential.t.sol`
drives identical op sequences against a verbatim copy of the pre-D15 contract
(`contracts/test-harness/LiqQueueEagerReference.sol`) and the new one, asserting after
EVERY op. 257 fuzz runs plus a 720-op deterministic run, all green:
- worst `|deferred − eager|` over every compared quantity: **5,872 wei**;
- worst case where a BIDDER came out lower on the deferred side: **0**;
- bit-equal every time: whether an op reverts and with which error, and BOTH tier masks.

The differential caught two REAL defects in the first cut, neither of them rounding
(both fixed, both now pinned by the oracle): a dust-only tier whose dead records made
it consumable was being allocated an entire `sentAmount` for 767 wei; and `_accrueBid`
was resurrecting retired records. See P3-PROGRESS.

**Six things need your ruling:**

1. **A drained bid's record now SURVIVES** as a dead old-epoch entry until its owner
   next acts (it reads back as zero principal and carries its full collateral share).
   `claimableCollateral` and `DrainedClaimAccrued` become write-never/never-emitted:
   the share sits on the bid itself. Consequence: a drained bidder claims with
   `claimLiquidations(asset, [bidId])`; the empty-array form now reverts `ZeroAmount`
   for them. `retractBid` on such a record succeeds returning 0 and pops it, where it
   used to revert `BidNotFound`. `SlotDrained` moves to flush time.
2. **RULED 2026-09-17 — LAZY COMPACTION ("Do the lazy compaction on claim/retract").**
   D15's first cut inverted `test_LiqQueue_DrainCyclesDoNotAccumulateStaleBids`, which
   had pinned the M1-LQ-1 remediation (`bids.length` back to 0 after every drain). The
   ruling put the bound back on the other side of the trade: `claimLiquidations` and
   `retractBid` now swap-pop a dead record as they pay it out (re-keying the moved
   tail, never touching `liveBids`, never touching a live record), so after a drain
   cycle in which every owner settles, **`bids.length == liveBids`** again. The test
   asserts that property AND the gas one. Unsettled records still sit in the array —
   that is storage their submitter paid for and it is no longer a gas vector, because
   no path walks the tier.
3. **`getSlot(...).activeBids` is now the RAW array length** and counts dead records.
   The live count is a new view, `liveBidCount(asset, premium)`. Everything
   load-bearing — the consume walk, the R1 masks, the invariant — was restated on the
   live count, so their meaning is unchanged; but an off-chain reader of `getSlot`'s
   6th value sees a different number.
4. **Size, RESTATED AGAINST EIP-170.** `LiqQueue` 21,881 -> 23,509 -> **23,575 B**
   (D15 +1,108, first fixup +520, second fixup +66 for the threshold-reset
   branch). The earlier "689 B OVER budget" line measured it
   against **22,300 B, which was the LiquidationEngine's budget, not LiqQueue's**.
   The only hard ceiling is EIP-170's 24,576 B, and LiqQueue is **1,001 B under
   it** (initcode 24,303 B, 24,849 B under the 49,152 B initcode limit). It is
   deployable; `scripts/check-sizes.sh` flags it on the BASELINE rule, not the
   limit. Measured, not inferred:

```
$ forge build --sizes --skip CuratorAprRate.t.sol     # rows grepped out of forge's box, verbatim
| Contract                                                                           | Runtime Size (B) | Initcode Size (B) | Runtime Margin (B) | Initcode Margin (B) |
| Cdp                                                                                | 55,019           | 55,937            | -30,443            | -6,785              |
| LiqQueue                                                                           | 23,575           | 24,303            | 1,001              | 24,849              |
| LiqQueueEagerReference                                                             | 21,881           | 22,609            | 2,695              | 26,543              |
| LiquidationEngine                                                                  | 21,565           | 22,146            | 3,011              | 27,006              |
| LiquidationEscrow                                                                  | 3,057            | 3,319             | 21,519             | 45,833              |
| LtvDisco                                                                           | 46,869           | 47,794            | -22,293            | 1,358               |
| Transmuter                                                                         | 50,826           | 52,383            | -26,250            | -3,231              |
```

   The known-red EIP-170 trio (Cdp 55,019 on THIS branch / LtvDisco 46,869 /
   Transmuter 50,826) is unchanged by D15 and by either fixup. `Cdp` is 54,518 B
   on the neutral branch; the 501-byte gap is D4, not drift. Shrink levers for LiqQueue are listed
   in P3-PROGRESS; none is measured, and size deltas here are NOT additive.
5. **`totalBidSupply` is no longer bit-equal to the eager path** once a bid has been
   fully retracted off a drawn tier — by the same wei-scale mechanism as finding F2,
   in the deferred path's favour (it strands less). Worst measured 5,872 wei.
6. **PORT-ONLY divergence — RUST ONLY, not Quint (corrected 2026-09-17).** The Rust
   reference (`bid.rs:591-684` `execute_pool_liquidation`, `bid.rs:687-752`
   `set_slot_total`) settles EAGERLY inside the walk, so accepting D15 is a two-repo
   change on the Rust side, like D1 and D2. **Quint is NOT a second site.** The earlier
   wording named `organs/liq_queue.qnt` as an eager settler; it is not one. That spec
   declares `epoch_scale_sum` (`liq_queue.qnt:96`), initialises it empty (`:102`) and
   thereafter only ever carries it forward unchanged as a frame condition (`:294, :339,
   :352, :447, :480, :525, :543, :676`) — there is no `.put`/`.set` on it anywhere in
   the file. It does not model the Liquity index at all, so it has nothing to defer.
   (The old citation also closed `execute_pool_liquidation` at `:680`; that line is the
   `new_product` arm of a ternary — the function's own closing brace is `:684`.)
