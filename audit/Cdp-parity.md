# CDP Rust vs Solidity parity audit

Scope: Side-by-side LOGIC PARITY between
- Rust truth: `/Users/EBmic/membrane-core/contracts/cdp/src/{contract.rs,positions.rs,liquidations.rs,rates.rs,risk_engine.rs,state.rs,reply.rs,circuit_breaker.rs,debt_manager.rs}`
- Solidity port: `/Users/EBmic/membrane-solidity/contracts/Cdp.sol` + `/Users/EBmic/membrane-solidity/contracts/lib/CdpInternal.sol`

Excluded by design (covered elsewhere):
- The Rust `fulfill_bad_debt` (CDT-burn + revdist untoggle) and the Rust `check_and_fulfill_bad_debt` per-asset Disco loop are intentionally replaced in the Solidity port by the 5-step reserve→disco→junior→senior waterfall documented in `specs/BAD_DEBT_WATERFALL.md`. Per user memory, that redesign is canonical.
- The 26 findings already cataloged in `Cdp-findings.md` (caller-supplied prices, no token transfers in deposit/repay/closePosition, accrue-elapsed griefing, etc.) are NOT redone here — this report only contains parity divergences the security audit missed.

## Summary

19 parity divergences found. 6 critical (logic broken), 8 major (subtle drift), 5 minor.

The three highest-impact themes the security audit missed:

1. **Per-position interest accrual is completely unimplemented in the port.** Rust `accrue()` rebuilds rate indices, runs the AdaptiveCurveIRM, splits accrued interest per cAsset into `pending_revenue.per_asset_rev`, charges position-level `pending_interest`, applies discounts, and rewrites segment deltas. The Solidity `accrue(elapsed)` is a four-line forwarder to `Debt.accrueInterest` and Solidity `RateSegment.rate` is *always* 0 (line `Cdp.sol:520`). Borrowers owe zero interest forever.

2. **Frozen-basket / circuit-breaker guards are missing on Repay and Accrue.** Rust gates Repay (`positions.rs:676`), IncreaseDebt (`positions.rs:1420`), and Liquidate (`liquidations.rs:68`) on `basket.frozen`; gates Withdraw + IncreaseDebt + Liquidate on per-asset circuit-breaker via `check_assets_not_frozen`. The Solidity port's `repay()` and `accrue()` have no `notFrozen` modifier, and no asset-level circuit-breaker checks exist anywhere.

3. **The 1-hour post-freeze grace period before Liquidate is silently dropped.** Rust `liquidate()` reads `FREEZE_TIMER` and reverts if `block.time - end_time < SECONDS_PER_DAY/24` (`liquidations.rs:73-82`). Solidity has no FREEZE_TIMER state and no grace gate, exposing liquidations to bad oracle data immediately after an unfreeze.

## Divergences

### C-1. Per-position interest accrual never executes; `RateSegment.rate` hard-coded to 0

- Rust: `rates.rs:949-1338` (`accrue`) and `debt_manager.rs:49-128` (`accrue_segments`) — on every position-touching action, this code path
  - bumps `basket.credit_price` based on TWAP delta (cpc),
  - rebuilds the per-asset rate index via `update_rate_indices`,
  - computes per-segment interest from `(rate_index_now / rate_index_prev)`,
  - adds the interest to `position.pending_interest` and to `basket.pending_revenue.total_pending`,
  - distributes per-asset interest to `basket.pending_revenue.per_asset_rev`,
  - applies the SystemDiscounts discount where configured,
  - and writes back negative deltas via `apply_discount_to_segments`.
- Solidity: `Cdp.sol:686-691` — `accrue(uint256 elapsed)` is a permissionless one-liner that just forwards to `Debt.accrueInterest(elapsed)` (which only bumps global `basket.pending_revenue`, never any position state). `Cdp.sol:520` pushes a fresh segment with `rate: 0` on every IncreaseDebt; no callsite writes a non-zero rate. `Cdp.sol:560-577` / `Cdp.sol:656-673` drain `pending_interest` LIFO but no callsite ever *increments* `pending_interest`.
- Divergence: Position-level interest accrual is completely missing. Borrowers never owe interest. `cAsset.rate_index` / `peg_rate_index` / `max_threshold_to_delay` fields exist on the struct but no callsite updates them. `basket.credit_price` does not exist as Solidity state at all.
- Impact: Borrowers borrow CDT and pay zero interest indefinitely. `pending_revenue` only receives system-wide debt × rate (the simplistic `Debt.accrueInterest` formula). Solvency checks always read `totalPositionDebt = principal`, never `principal + interest`, so positions remain solvent past their economic insolvency boundary. The AdaptiveCurveIRM (`rates.rs:60-126`), the TVL-standardized insurance ratios (`rates.rs:486-585`), and the credit-price-rate controller (`rates.rs:949-1112`) are all absent.
- Recommendation: Port `accrue` end-to-end. Either (a) call into a sibling `Rates.sol` organ that mirrors the Rust `rates.rs` (recommended — it's >1500 lines and is its own concern), or (b) implement at minimum the per-segment `amount += amount * rate * elapsed / SECONDS_PER_YEAR` accrual and write `pending_interest` from the discounted accrued interest. Without this, EVERY downstream solvency, liquidation, and revenue invariant is wrong.

---

### C-2. `Repay()` is missing the frozen-basket guard

- Rust: `positions.rs:675-676` — `if basket.frozen { return Err(ContractError::Frozen {}) }` at the top of `repay`.
- Solidity: `Cdp.sol:550` — `repay(...)` has no `notFrozen` modifier.
- Divergence: When a basket is frozen by governance (`setBasketFrozen(true)`), the Rust contract refuses repayments; the Solidity port still accepts them.
- Impact: Two angles. (a) When the basket is frozen because of a runaway oracle / debt panic, Rust freezes ALL state mutations (deposit, withdraw, repay, increaseDebt, liquidate); Solidity leaves repay open, breaking the invariant that frozen baskets are fully paused. (b) Combined with the existing C-1 (no debt actually pulled on repay), a frozen-basket attacker can still drain debt from position bookkeeping without paying anything.
- Recommendation: Add `notFrozen` to `repay()`.

---

### C-3. `Accrue()` is missing the frozen-basket guard and is permissionless

- Rust: `rates.rs:268-324` (`external_accrue_call`) — validates `position_owner`, loops over caller-supplied `position_ids`, calls `accrue` per position. `accrue` itself does NOT take a caller-supplied `elapsed` — it computes `time_elapsed = env.block.time.seconds() - rates.credit_last_accrued` (`rates.rs:964`).
- Solidity: `Cdp.sol:686-691` — `function accrue(uint256 elapsed) external`. No frozen check, no auth, no `block.timestamp - last_accrued` bound on elapsed, no per-position iteration, no `position_ids` parameter.
- Divergence: Three breakages simultaneously: (a) caller-controlled `elapsed` (already C-4 in `Cdp-findings.md` but never the parity angle); (b) no per-position accrual, so even if accrue worked, it would never bump per-position `pending_interest`; (c) no frozen-basket gate, so accrue can still inflate `Debt.pending_revenue` while the basket is frozen.
- Impact: After a freeze, an attacker can still call `accrue(huge)` and bump `pending_revenue`; then unfreeze-and-takeRevenue mints CDT out of nothing.
- Recommendation: Replace the parameter signature with `accrue(address positionOwner, uint256[] calldata positionIds)`. Compute `elapsed` inside `Debt.accrueInterest` from `block.timestamp - basket.last_accrued`. Add `notFrozen`. Iterate the per-position accrue loop matching the Rust `external_accrue_call`.

---

### C-4. `Liquidate()` skips the 1-hour post-freeze grace period

- Rust: `liquidations.rs:73-82` — reads `FREEZE_TIMER` and reverts when `block.time - freeze_timer.end_time < SECONDS_PER_DAY/24` (1 hour). The timer is written by `edit_basket` when the frozen flag flips on/off (`positions.rs:3372-3393`).
- Solidity: No `freezeTimer` storage anywhere in `Cdp.sol`; no grace gate; `liquidate()` flows straight into the engine.
- Divergence: The structural rule "you cannot liquidate within 1 hour of a basket unfreeze" is missing.
- Impact: When governance unfreezes a basket after an oracle-deviation freeze, every position recomputed at the now-revealed price is immediately liquidatable. Rust gives borrowers 1 hour to react (top up, repay, or close). Solidity gives them zero seconds — the keeper's same-block transaction wins, costing borrowers caller+protocol fees they should not owe.
- Recommendation: Add `Timer public freezeTimer;` storage. In `setBasketFrozen`, when `frozen` flips false, set `freezeTimer.end_time = block.timestamp`. In `liquidate`, revert if `block.timestamp < freezeTimer.end_time + 3600`.

---

### C-5. No asset-level circuit-breaker (`check_assets_not_frozen`) on Withdraw / IncreaseDebt / Liquidate

- Rust: `circuit_breaker.rs:152-229` (`check_assets_not_frozen`) batch-queries Oracle for each collateral asset, runs an auto-update freeze/unfreeze (10% deviation threshold) per asset, and reverts the calling action if any asset is currently frozen. Invoked in `positions.rs:414-420` (`withdraw`), `positions.rs:1456-1462` (`increase_debt`), `liquidations.rs:97-103` (`liquidate`).
- Solidity: The Oracle's `priceSafe(...)` modifier per the master plan IS the architectural replacement, but `Cdp.sol` does not invoke it. `withdraw`, `increaseDebt`, `liquidate` only call `Collateral.requireWithdrawAllowed` / `requireBorrowAllowed`, which are onboarding-window checks, not price-deviation checks. No `oracle.priceSafe(...)` consultation anywhere in `Cdp.sol`.
- Divergence: When a collateral asset's oracle starts deviating, Rust auto-freezes (per-asset, in-line) and blocks the action. Solidity neither auto-freezes nor consults the breaker.
- Impact: An attacker who can briefly skew an oracle's TWAP (or wait for a real volatility spike) can withdraw collateral / borrow against a manipulated price / trigger a fee-skimming liquidation — none of which Rust permits during deviation events.
- Recommendation: Wire a `whenPriceSafe(denom)` modifier (per `SOLIDITY_PORT_GUIDE.md` §Oracle) onto `withdraw`, `increaseDebt`, `liquidate`, applied per asset touched by the call. Alternatively, replicate the Rust `check_assets_not_frozen` loop using `oracle.priceSafe()` for each `funds[i].denom` (withdraw), each `p.collateral_assets[i].denom` (increaseDebt, liquidate).

---

### C-6. Position-level supply-cap checks dropped entirely on Deposit / Withdraw / Repay

- Rust: `risk_engine.rs:43-209` (`update_basket_tally`) does TWO things the Solidity port doesn't:
  1. **Deposit / mint (lines 154-207):** post-tally-update, re-derives per-asset basket ratios from oracle prices and asserts `ratio <= supply_cap_ratio` for each asset the depositor is touching (and also for `multi_asset_supply_caps`).
  2. **Withdraw (lines 56-129):** pre-tally-update, asserts the "over-cap assets must be fully withdrawn first" rule — if any cap is over-ratio and the user is withdrawing a non-over-cap asset, revert.
- Solidity: `Cdp.sol:425-427` only does `supplyCaps[idx].current += f.amount`; `Cdp.sol:471-474` only does `supplyCaps[idx].current = satSub(current, amount)`. The post-deposit ratio check, the multi-asset cap check, and the pre-withdraw over-cap-first rule are all absent.
- Divergence: Caps are registered (`registerSupplyCap`) and bumped but never enforced.
- Impact: An attacker can deposit arbitrary amounts of a low-cap collateral, pushing `current >> cap`, with no revert. Withdrawal ordering rules (used by Rust to mitigate cap overshoot in volatility events) are also unenforced.
- Recommendation: After every `supplyCaps[idx].current` write, fetch the asset's basket ratio (via the same oracle the rest of the system uses) and assert `current * 1e18 / totalCollateralValueInBasket <= supply_cap_ratio`. Mirror the over-cap-withdraw rule.

---

### M-1. `_assertCollateralRateAlignment` reads `pendingRevenue` storage that no callsite writes

- Rust: `basket.pending_revenue.total_pending` is bumped inside `accrue` (`rates.rs:1275`) on every interest accrual. It is decremented by `fulfill_bad_debt` / `check_and_fulfill_bad_debt` (`contract.rs:912-919`) and zeroed by `take_revenue` (`contract.rs:435-436`).
- Solidity: `Cdp.sol:110` declares `pendingRevenue` storage and `_assertCollateralRateAlignment` reads it (`Cdp.sol:861` `b.pending_revenue = int256(pendingRevenue)`). But NO callsite writes `pendingRevenue` anywhere in `Cdp.sol`. The Solidity port instead stores pending revenue on `Debt.sol::basket.pending_revenue`.
- Divergence: Storage layout split between Cdp and Debt but the invariant check still reads the now-dead `Cdp.pendingRevenue` field. The invariant passes vacuously (always zero) and `Debt.basket.pending_revenue` is never asserted.
- Impact: Composite invariants under CdpInvariants that depend on `pending_revenue_nonneg` or `supply_caps_respected` give false positives. The runtime rate-assurance defense advertised in the contract NatSpec (`Cdp.sol:43-48`) silently misses any divergence in actual pending revenue.
- Recommendation: Either move `pendingRevenue` accumulation back into `Cdp.sol` (matching Rust's `basket.pending_revenue` layout), or have `_assertCollateralRateAlignment` read from `Debt.basket()` via the existing `debtContract` reference.

---

### M-2. `setAffiliate` allows `fee == 0` in Rust; Solidity reverts

- Rust: `contract.rs:797-799` checks `affiliate_fee > config.affiliate_fee_max` and rejects only if above max. The zero-fee check (lines 802-804) is **commented out** — fee == 0 is explicitly allowed.
- Solidity: `Cdp.sol:700` — `if (fee == 0 || fee > affiliateFeeMax) revert AffiliateFeeAboveMax(fee, affiliateFeeMax);` — rejects both fee == 0 and fee > max.
- Divergence: A free-tier affiliate label (fee = 0, used for attribution / tagging without payout) is allowed in Rust, blocked in Solidity.
- Impact: Affiliates that want to track positions with zero payout (a common growth-marketing pattern; the Rust comment notes affiliates need this so they can reset `time_affiliated` on repays) cannot register on the Solidity port.
- Recommendation: Drop the `fee == 0` check. Use `fee > affiliateFeeMax` only.

---

### M-3. `setAffiliate` cannot update an existing affiliate's fee on the Solidity port

- Rust: `contract.rs:810-820` — if the affiliate is already in the list, only the caller (`msg.sender == affiliate_address`) may change the fee. Lines 833-851 then either replace the existing entry's `affiliate_fee` or append a fresh one.
- Solidity: `Cdp.sol:697-706` — unconditionally pushes a new entry every call. There is no "update fee for existing affiliate" branch and no "msg.sender == affiliate" auth.
- Divergence: The same affiliate can be inserted up to `AFFILIATE_LIMIT_PER_POS` (3) times with different fees on the Solidity port; the Rust version dedupes by `affiliate_address`.
- Impact: A position owner can grief by stuffing the affiliate list with the same affiliate to exhaust the limit, blocking real affiliate registrations. Fee updates by the affiliate themselves are impossible.
- Recommendation: Replicate the Rust find/update/append branch with auth `if (msg.sender != existing.affiliate) revert NotAffiliate();` on the update path.

---

### M-4. Affiliate `AFFILIATE_LIMIT` mismatch (10 vs 3)

- Rust: `contract.rs:44` — `const AFFILIATE_LIMIT: usize = 10;` enforced in `set_affiliate` (line 819). The error message even says "Can't add more than 3 affiliations but affiliations reset to only the latest one on repayments" — but the constant is 10. The deposit-side path enforces 3 (`positions.rs:233`). Comments and code disagree but the binding limit on `set_affiliate` is **10**.
- Solidity: `Cdp.sol:59` — `AFFILIATE_LIMIT_PER_POS = 3`. Enforced in `setAffiliate` (`Cdp.sol:701`).
- Divergence: Solidity is 7-slots more restrictive than Rust.
- Impact: Position owners with multiple affiliate partners get a 3-slot ceiling vs Rust's 10.
- Recommendation: Pick one canonical value. The Rust *error message* and the deposit path imply 3 was intended; the binding constant is 10. Resolve via the user / spec and align both.

---

### M-5. Withdraw allows duplicate-asset entries in `funds[]`

- Rust: `contract.rs:176` calls `duplicate_asset_check(assets.clone())?` on `Withdraw` before forwarding to `withdraw()`. Duplicates fail with `"No duplicate assets in Asset object lists"`.
- Solidity: `Cdp.sol:443-487` (`withdraw`) loops over `funds[]` and applies each entry independently. There is no duplicate check.
- Divergence: A withdraw of `[(WBTC, 5), (WBTC, 5)]` runs the inner loop twice. Solidity will succeed as long as both 5-amount decrements fit available collateral — the second call may end up subtracting more than the user intended in a single call boundary.
- Impact: User UX bug (a frontend-generated dup will silently double-withdraw) and a potential cap-bookkeeping drift (the `collateralRateAssurance` map is decremented twice). Not directly exploitable for theft because the position-side amount-availability check still bounds the second decrement to the remaining position balance, but it does break the rate-assurance read by double-decrementing it.
- Recommendation: Add a duplicate scan at the top of `withdraw`.

---

### M-6. `repay()` does not refund over-payment; reverts instead

- Rust: `positions.rs:898-916` — when the caller sends more CDT than the outstanding debt, the excess is sent back to `send_excess_to` (defaulting to `info.sender`) via a `withdrawal_msg` BankSend.
- Solidity: `Cdp.sol:556` — `if (amount > currentDebt) revert AmountAboveDebt(amount, currentDebt);` — over-payment reverts.
- Divergence: Rust gracefully refunds excess; Solidity reverts the whole call.
- Impact: Anyone who repays "max" must compute `currentDebt` off-chain and time their tx — if interest accrues between simulation and inclusion (when accrual lands per C-1), the tx reverts and the user must retry. The Rust UX is "send a generous CDT amount and the excess comes back".
- Recommendation: Replace the revert with `excess = amount - currentDebt; amount = currentDebt;` and refund `excess` to `msg.sender` (or a `sendExcessTo` parameter the Rust API uses).

---

### M-7. `setLentIntoTrancheView(address)` sets the field but `_lentIntoTranche` never reads it

- Rust: There is no direct equivalent — Rust calls `deps.querier.query_wasm_smart` into the Transmuter for tranche reads inline.
- Solidity: `Cdp.sol:335-355` — `setLentIntoTrancheView(address)` stores `_trancheViewExternal` but `_lentIntoTranche(asset)` (line 353) returns `_lentIntoTrancheStore[asset]`, an entirely separate storage location only written by `setLentIntoTrancheValue` (the test hook also noted in `Cdp-findings.md:M-4`).
- Divergence: The "production" wiring path (the external view) is reachable as a setter but the read path ignores it entirely. The only live source for `_lentIntoTranche` is the owner-writable test hook.
- Impact: Owner controls the borrow-cap input completely (covered by M-4 in `Cdp-findings.md`). But beyond that, the production wiring is *advertised* in the setter but dead — engineers reading the code may assume the view-based path is live when it isn't.
- Recommendation: Either delete `setLentIntoTrancheView` or have `_lentIntoTranche` actually call `ITransmuterTrancheView(_trancheViewExternal).lentIntoTranche(asset)`.

---

### M-8. `rate_segments[]` grows unboundedly across IncreaseDebt calls

- Rust: `debt_manager.rs:255-359` (`create_segments_from_split`) merges into an existing variable segment when one exists (`if let Some(segment) = existing_segments.iter_mut().find(|s| s.fixed_rate.is_none())`) and only pushes a fresh segment per fixed-rate duration.
- Solidity: `Cdp.sol:520` — `p.rate_segments.push(CdpInternal.RateSegment({amount: amount, rate: 0}));` — every `increaseDebt` pushes a new segment regardless of whether a variable segment already exists.
- Divergence: A position that calls `increaseDebt` 100 times will have 100 segments; the Rust equivalent will have 1 (if all variable) or up to 4 (variable + 1mo + 3mo + 6mo).
- Impact: Every `_loadMemPosition` / `totalPositionDebt` / `repay` loops over `rate_segments`, so the gas cost of *every* position-touching call grows linearly with the call count. Eventually the position can be DoS'd into being unliquidatable / unrepayable past the block gas limit. Same DoS shape as `Cdp-findings.md:M-6` (collateral entries) but on a separate array.
- Recommendation: Merge into the existing variable segment in `increaseDebt` (and once C-1 is fixed, into the matching fixed-rate segment per duration_months bucket).

---

### M-9. `liquidationStatsLength` increments without ring-buffer semantics; Rust drains oldest

- Rust: `liquidations.rs:185-193` — when `liquidation_stats.len() > stat_limit`, `liquidation_stats.drain(0..excess)` removes the oldest entries.
- Solidity: `Cdp.sol:621-625` — increments `liquidationStatsLength` until it equals `liquidationStatLimit`, then freezes the counter (matches `Cdp-findings.md:Min-1` shape but the divergence isn't just cosmetic — `Min-1` framed it as observability; the *parity* is that the Rust stat list dynamically maintains the most recent N, the Solidity counter dynamically maintains "the first N occurred".)
- Divergence: After reaching the cap, Rust keeps recording (drops oldest); Solidity stops recording.
- Impact: Off-chain observers / invariants depending on `liquidationStatsLength` getting fresh data are wrong after the first 500 liquidations. The `liquidation_stats` payload itself isn't ported, so this gap means the count metric stops tracking real liquidation events.
- Recommendation: `liquidationStatsLength = (liquidationStatsLength + 1)` always; if a stat array is being ported, use a circular buffer with `liquidationStatsLength % liquidationStatLimit` as the slot index.

---

### Min-1. `closePosition` accepts `closePercentage > DECIMAL_FRACTIONAL` as a revert, but Rust saturates

- Rust: `positions.rs:1904-1907` — `close_percentage = min(close_percentage, Decimal::one())`. Values above 100% are clamped, not rejected.
- Solidity: `Cdp.sol:647-649` — reverts with `ZeroAmount` if `closePercentage > DECIMAL_FRACTIONAL`.
- Divergence: Behavior on out-of-range input.
- Impact: UX nit — Rust gracefully closes 100% on a value of 150%, Solidity reverts.
- Recommendation: `closePercentage = closePercentage > 1e18 ? 1e18 : closePercentage;` matching Rust.

---

### Min-2. Liquidation `caller` field is `msg.sender` of Cdp.liquidate, not of LiquidationEngine.liquidate

- Rust: `liquidations.rs:152-176` — `info.sender` is propagated as the liquidator across the whole reply chain via the `LiquidationPropagation` struct; `info.sender` of the CDP `Liquidate` call is the caller.
- Solidity: `Cdp.sol:610-616` — `repayPropagation.caller = msg.sender;` is the caller of `Cdp.liquidate`. The engine's `liquidate(positionId, owner_)` is called immediately after and re-reads `msg.sender` (which is `address(this) == cdp`). So the engine's `LiquidationPropagation.caller` (at `LiquidationEngine.sol:409`) becomes the CDP contract, NOT the original keeper.
- Divergence: From the engine's perspective, every liquidation appears to be initiated by `cdp`, not by the actual keeper. Fee routing decisions made inside the engine that depend on `caller` end up routing fees to `cdp` itself.
- Impact: If any engine step pays the caller-fee to `caller`, the fee is paid to the CDP contract address (a black hole, since CDP has no withdrawal mechanism for that asset). Keepers receive zero.
- Recommendation: `liquidationEngine.liquidate(positionId, positionOwner, msg.sender)` — pass the original keeper through. Update `ILiquidationEngine` accordingly.

---

### Min-3. `setBasketFrozen` does not write the freeze timer

- Rust: `positions.rs:3372-3393` — when `frozen` flips, `FREEZE_TIMER.start_time = block.time` (on freeze) or `FREEZE_TIMER.end_time = block.time` (on unfreeze).
- Solidity: `Cdp.sol:322-324` — `basketFrozen = frozen;` only.
- Divergence: Freeze timer state never tracked.
- Impact: Combines with C-4: even if a grace gate is added, the timer that the gate consults is never updated.
- Recommendation: Pair with C-4 — write `freezeTimer.startTime` or `freezeTimer.endTime` based on the flip direction.

---

### Min-4. `currentPositionId` post-increment vs Rust's `position_id = current + 1; current += 1`

- Rust: `positions.rs:3595-3616` (`create_position`) — Rust builds the new position with `position_id = basket.current_position_id + 1` then `basket.current_position_id += 1`. The first position ever allocated has `position_id = 1`; subsequent positions step by 1.
- Solidity: `Cdp.sol:290` (constructor sets `currentPositionId = 1`); `Cdp.sol:379` (`finalPositionId = currentPositionId++`). The first position id is `1`, after assignment `currentPositionId == 2`.
- Divergence: Same observable id stream (1, 2, 3, …), but the Solidity port relies on the post-increment and the constructor seed = 1 simultaneously. If a future refactor changes either site without the other, position id 0 is allocated, which collides with the `positionId == 0` sentinel used in `deposit()` (line 377).
- Impact: Latent footgun (covered by `Cdp-findings.md:Min-2` in a different framing).
- Recommendation: `finalPositionId = ++currentPositionId;` initial state `currentPositionId = 0`, no `currentPositionId = 1` in the constructor. Or explicitly comment "do not change post-increment + seed = 1".

---

### Min-5. Liquidation propagation cleared on the same call rather than after the engine returns

- Rust: `state.rs:159` (`LIQUIDATION` Item) — the propagation struct lives in storage across the whole reply chain; cleared inside the final reply (`reply.rs:handle_liq_queue_reply` last-asset branch).
- Solidity: `Cdp.sol:610-633` — propagation is set, the engine is called synchronously, then `repayPropagation.active = false;` is written. The active flag is only meaningful for *parallel* readers; since the engine call is synchronous, no concurrent reader exists during the 9-step chain.
- Divergence: Tracking flag has no observable role on EVM (per Translation Rule 4, propagation should be memory, not storage). Holding storage at all is unnecessary.
- Impact: Wasted storage slot; minor footgun if a future code path reads `repayPropagation.active` to gate something (e.g., a callback). On CosmWasm the flag is meaningful across SubMsg boundaries; on EVM it's vestigial.
- Recommendation: Convert `LiquidationPropagation` to a memory struct passed into the engine. Remove the `active` field and the `repayPropagation` storage slot.

---

## Out-of-scope notes (not divergences, captured for completeness)

- `editBasket`, `editCAsset`, `setAcquisitionBumpRate`, `checkAndClearDebtDelta`, `setIntents`, `fulfillIntents`, `setDeploymentVenue`, `collateral_rate_assurance` are present in the Rust source but not in the Solidity port. Per `SOLIDITY_PORT_GUIDE.md` per-action table several are flagged `abstract` so the port has license to defer them. The acquisition-bump-rate plumbing is the most notable gap because `Acquisition.sol` is supposed to call into CDP for it per the per-organ note, but no such call exists. Tracked for future ports.
- The Rust `take_revenue` lives in CDP and drains `basket.pending_revenue.total_pending`; the Solidity equivalent lives in `Debt.takeRevenue` and reads `Debt.basket.pending_revenue`. Different organ layout but equivalent semantics (call out: it does mean M-1's stale `pendingRevenue` storage in CDP is dead weight). CORRECTION 2026-07-12: the original "not a divergence in behavior; only a layout move" verdict was WRONG — the layout note masked that the function had zero callers and inverted auth (`onlyCdp` vs Rust's revenue-distributor-only, cdp/src/contract.rs:411-457), so all interest revenue was orphaned. See RevenueDistributor-parity.md RDP-15 (escalated + fixed). Lesson: layout-move rows must verify the CALLER side moved with the callee.
- The 5-step Solidity bad-debt waterfall (`_absorbBadDebt`) replaces the Rust 3-step pending_revenue → per-asset Disco loop → revdist toggle. Per `BAD_DEBT_WATERFALL.md` and the user memory entry on bad-debt-waterfall, this redesign is canonical and intentional.
