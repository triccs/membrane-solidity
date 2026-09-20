# Full Findings — 2026-07-05

Format per finding: **[SEV] Title** — status — `file:line` — scenario — load-bearing lines.
Status legend: ✔verified = re-read against source by the synthesizer; CONFIRMED = agent-confirmed by
direct code reading; PLAUSIBLE = mechanism confirmed, exploitability depends on external precondition.

---

## Critical

### C1 [Critical] Staking.claimRewards never moves tokens — ✔verified
`Staking.sol:402-416`. Computes `claimed`, advances `lastIdx[msg.sender][i][denom] = cur`, emits
`RewardsClaimed`, but performs **no** transfer or mint of `denom`. The contract imports no
`IERC20`/`SafeERC20` for reward denoms. Every claim silently zeroes the entitlement (watermark
advances) while paying nothing. Breaks `Vesting.claimFeesFor*` which forward into it.
```
claimed += MembraneMath.mulRatio(list[i].amount, cur - last, DECIMAL_FRACTIONAL);
lastIdx[msg.sender][i][denom] = cur;   // watermark advances, no transfer follows
```

### C2 [Critical] LtvDisco revenue-pool snipe by a fresh deposit — ✔verified
`LtvDisco.sol:1193-1216` (`_claimRevenueInternal`), `:659-764` (`submitDeposit`). Entitlement is a
static `share = pool * userVt / totalVt` minus `already = revenueClaimedOf[user][asset]`, which
defaults to **0** for any never-claimed address. `submitDeposit` never checkpoints
`revenueClaimedOf` for a new deposit, so a brand-new depositor immediately claims their pro-rata
slice of the **entire lifetime** `revenuePoolOf[asset]` — revenue earned by prior depositors.
Deposit large → claim same block → unstake after cooldown. Classic uninitialized reward-debt.
```
uint256 share = MembraneMath.mulRatio(pool, userVt, totalVt);
uint256 already = revenueClaimedOf[user][asset];   // 0 for a fresh depositor
```

### C3 [Critical] LE→LiqQueue over-seizure / fictitious bad debt — ✔verified
`LiquidationEngine.sol:1388-1416` ↔ `LiqQueue.sol:713`. `_step4_lqQueue` caps `maxAmount` (the CDT
budget) to `remainingTarget`, but passes the **full, uncapped** `collAmount` as the `sentAmount`
pool argument. `LiqQueue.liquidate` distributes all of `sentAmount` pro-rata to CDT consumed, so the
entire collateral is given away regardless of how small `maxAmount` is. Partial liquidation of a
$200k-collateral position needing $1k repaid gives bidders **all** the collateral for $1k, then the
un-repaid debt (which had ample collateral) is booked as bad debt. Front-runnable: bid right before
`liquidate()` lands to capture the whole seizure. Untested — LE tests mock the queue; queue tests
pre-size `sentAmount`. The inline comment at `:1385` shows a prior fix corrected arg 2 (`maxAmount`)
but left arg 3 (`collAmount`) uncapped.
```
(amountSold, amountReceived) = q.liquidate(p.collateralAssets[i], maxAmount, collAmount, p.positionOwner);
//                                                                ^cap'd    ^FULL, uncapped
```

### C4 [Critical] Vesting.addAllocation permissionless instant-vest mint — ✔verified
`Vesting.sol:322-351`. The `onlyOwner` gate is nested in `if (vp_provided)`. With
`vp_provided==false` and `a.exists==false` (recipient registered via owner-only `addRecipient` but
not yet funded — a normal interim state), **any caller** creates an allocation with
`{cliff_days:0, linear_days:0}` = fully vested immediately, for any `amount` up to cap headroom, then
`withdrawUnlocked()` mints it. Mint target is `recipient`, so exploitable by a registered recipient
self-funding, or by front-running the owner's intended `addAllocation`.
```
if (vp_provided) { if (msg.sender != owner) revert NotOwner(); }   // skipped when vp_provided=false
VestingPeriod memory vp = vp_provided ? vp_in : VestingPeriod({cliff_days: 0, linear_days: 0});
```

### C5 [Critical] Acquisition unbounded MBRN mint — ✔verified
`Acquisition.sol:575-605`. `sendAcquisitionRewardsToDisco` mints caller-supplied `boostedAmount`
with only a `>0` check and no relation to deposit size / accrued pool / emission cap. `d.sent_to_disco`
is set but never read as a re-entry guard, and the `withdraw()` clawback burn is dead code
(commented out at `:465-469`). Repeated calls on one min-deposit mint arbitrary MBRN to the contract.
```
d.claimed_mbrn_amount = boostedAmount;
if (boostedAmount > 0) Tokenfactory.mint(mbrn, address(this), boostedAmount);
```

### C6 [Critical] Transmuter seniorRefillEscrow leak on default/paired withdrawals — ✔verified
`Transmuter.sol:1412-1449`. The `CDT` branch (`:1431-1433`) correctly nets
`cdtFree = cdtAvail - seniorRefillEscrow`. The `PROPORTIONAL` branch (`:1414`, the enum default) and
the `PAIRED`-insufficient fallback (`:1447`) pay from **raw** `cdt.balanceOf(this)` with no escrow
subtraction. Ordinary exits therefore skim the escrowed senior-refill fund; a later `claimRefill`
(`:1027`) can revert for insufficient balance, permanently denying bad-debt-affected senior
claimants. This is an **inconsistency bug** (one of three branches honors the reservation), NOT the
by-design "tranche capital is swap inventory" behavior — see 03.
```
// PROPORTIONAL (default): raw balance, escrow NOT netted
uint256 cdtBal = cdt.balanceOf(address(this));
// CDT branch (correct): uint256 cdtFree = cdtAvail > reserved ? cdtAvail - reserved : 0;
```

### C7 [Critical — conditional] Governance accepts caller-supplied voting power — ✔verified
`Governance.sol:251-467`. `submitProposal` uses `input.submitter_voting_power` /
`input.total_system_stake`; `castVote`/`endProposal` use caller-supplied `voting_power` /
`total_voting_power`. `stakingVotingPower` is set in `initialize` but read nowhere. An attacker
forges power to auto-activate, self-clear quorum, and `executeProposal` does `target.call(data)` for
attacker-chosen calls — full takeover with zero stake. **Caveat:** code comments frame this as an
interim Phase-C stand-in until Staking is wired. Live as written; do not deploy without wiring real
stake reads.
```
uint256 initialAligned = _quadraticApply(input.submitter_voting_power);   // caller-supplied
```

---

## High

### H1 [High] CDP debt-ledger drift → onboarding borrow-cap bypass — CONFIRMED
`Cdp.sol:1333-1334` (increment) vs `:1772-1777`, `:1969`, `:2054`, `:2171-2178`, `:2664-2671`,
`:2945-2951` (decrements). Increments add **principal only**; decrements subtract principal+interest
(LIFO from `pending_interest`), saturating at 0. `creditMinted`, `totalBorrowedAgainstAsset[asset]`,
`supplyCaps[].debt_total` drift below truth. A repay of accrued interest frees phantom headroom, so
`Collateral.requireBorrowAllowed` (`Collateral.sol:365-378`) approves borrows past the true
onboarding-window tranche cap. Also deflates `creditMinted`, weakening the `_checkCollateralRateAlignment`
capital-loss circuit breaker over time.

### H2 [High] CDP unliquidatable-position DoS via unbounded fixed segments — CONFIRMED
`Cdp.sol:1585-1637`. Fixed segments (`_pushFixedSegment`) never merge (unlike the variable bucket's
Major-M-8 fix). Owner can accumulate unbounded `rate_segments`/`peg_rate_segments`; every debt path
including permissionless `liquidate()` is `O(segments)`. Past a threshold, `liquidate()` exceeds
block gas → position permanently unliquidatable → socialized bad debt. Fix: per-position segment cap
or fixed-segment merging.

### H3 [High] CDP fixed-rate cap ledger only ratchets up — CONFIRMED
`Cdp.sol:1548-1549` (increment) vs `:3737-3771` (only decrement site, natural expiry only). Early
repay/close/partial-liq/venue-recall pop segments but never call `applyDeltaToCaps`, so
`fixedRateCaps.*.amount` accumulates phantom debt until `fixedRateAggregateCapHolds` (`:1513-1520`)
permanently reverts all fixed/peg-debt borrows — self-worsening, non-recoverable feature DoS.

### H4 [High] CDP aggregate fixed-rate cap: global numerator vs per-position denominator — CONFIRMED
`CdpFixedRate.sol:389-413`, called `Cdp.sol:1502-1520`. `ceilingAbs = totalCap * totalDebtAfter`
where `totalDebtAfter` is the **calling position's** debt, compared against `existing` = the
**basket-wide** fixed total. The 20% cap isn't enforced against system debt; a large position
unlocks disproportionate shared capacity while small positions get blocked. Compounds H3.

### H5 [High] CDP bad-debt cascade has no fault isolation — CONFIRMED
`Cdp.sol:2375-2460` (`_absorbBadDebt`). Sequential un-`try/catch`ed external calls into
`revenueDistributor`, `ltvDisco`, `transmuterJunior`, `transmuterSenior` (other cross-organ reads in
the file *are* wrapped). One absorber revert (bug/pause/upgrade) bricks `liquidate()` system-wide.
Wrap each step so a broken absorber degrades to a larger residual/haircut.

### H6 [High] CDP pullFee/sellCollateralViaWall unbounded amount (defense-in-depth) — CONFIRMED-missing-bound
`Cdp.sol:3239-3251`, `:3272-3305`. `onlyEngine`, but move pooled collateral using engine-supplied
`amount`/`amounts[]` with no bound vs the position's stored collateral or a basket sanity limit. Any
LiquidationEngine bug/compromise drains the pooled balance of an asset across **all** positions.
Missing CDP-side guardrail is confirmed; exploitability conditional on the (out-of-scope) engine.

### H7 [High] LiqQueue liqPremium is dead code — CONFIRMED
`LiqQueue.sol:408,445` (stored) vs `:713,1147,1192-1210` (payout). `PremiumSlot.liqPremium` never
enters the collateral-per-CDT rate; every tier pays the same. Since consumption is lowest-premium-
first and premium confers no benefit, all rational bidders bid `MIN_PREMIUM`, defeating tiered
price-discovery and concentrating the C3 windfall on the first low-premium bidder.

### H8 [High] LiqQueue gas-DoS via unbounded bids-per-slot — PLAUSIBLE
`LiqQueue.sol:1078-1095` (`_drainSlot` full bid walk), `:361`/`:309-317` (`minimumBid` set with no
bound check). If `minimumBid` is low/0, dust-bid a target slot with thousands of entries; the next
full drain exceeds block gas and reverts the atomic `liquidate()` permanently — durable liquidations
DoS for that asset.

### H9 [High] Staking withdrawMatured swap-and-pop desyncs lastIdx → double-claim — CONFIRMED
`Staking.sol:293-318` × `:402-416`. `lastIdx` is keyed by **array index**; swap-and-pop moves the
last deposit into slot `i` but leaves `lastIdx[user][i]` holding the removed deposit's stale
snapshot. Next `claimRewards` over-pays the moved deposit by the entire pre-stake delta — undoes the
ST-1 anti-dilution fix. Currently masked by C1 (no transfer); becomes live the moment C1 is fixed.

### H10 [High] Staking unstake(partial) unbonds entire stake — CONFIRMED
`Staking.sol:264-286`. `reqAmount` is validated (`>0`, `<=total`) but never used to select deposits;
the loop marks **every** non-perpetual deposit `unstakeStartTime`. A partial-unstake caller loses all
vote power and, if they don't `restake()` in time, `withdrawMatured()` sweeps the whole stake. The
`UnstakeStarted(reqAmount)` event misreports the effect.

### H11 [High] Vault ERC4626 missing maxWithdraw/maxRedeem bound — CONFIRMED
`DeploymentVaultBase.sol:330-360` vs OZ `ERC4626Upgradeable:242-260`. Reimplemented `withdraw`/`redeem`
burn shares for the **full** requested `assets` then `_payout` transfers only what it could collect
(idle+venue+CDT buffer), with **no revert on shortfall**. Under venue illiquidity the user burns 100%
of shares for a partial (or zero) payout; the `Withdraw` event still reports full `assets`. The
`rateAssured` modifier passes because under-payment *raises* the rate. Front-runnable by draining
liquidity ahead of a victim withdraw.

### H12 [High] V3PoolSelector ranks routes by manipulable spot liquidity — CONFIRMED
`V3PoolSelector.sol:176-192` (`routeTvl`). Ranks candidate oracle routes by current in-range
`liquidity()` — inflatable within one block via JIT mint/burn — instead of the harmonic-mean TWAP
depth the same file computes for a different consumer (`_hopTwapLiq`, `:296-330`). An attacker
JIT-inflates a shallow/attacker pool at the ranking block to get it chosen as the asset's canonical
price route. Downstream impact depends on whether Oracle re-validates with the harmonic-mean floor.

### H13 [High] Acquisition accruePool has no access control — CONFIRMED
`Acquisition.sol:474-507`. No owner/keeper modifier; anyone can pin the CDP peg-debt `bump_rate` to
`_effectiveBumpCap()` at will and reset accrual timers, forcing CDP debt interest to the ceiling
outside the intended cadence. Inputs are bounded so it's not a mint primitive, but it's an
unauthorized economic lever.

### H14 [High] Oracle lastGoodMedian anchor never decays — CONFIRMED mechanism / PLAUSIBLE exploit
`Oracle.sol:379-390`, `:1034-1056`. `lastGoodMedianAt` is write-only; the deviation gate measures
each new median against the **last committed** value with no time floor and permissionless
`commitMedianPrice` every block. Repeated in-tolerance commits re-anchor from the already-moved
price, walking the reported price arbitrarily far while each step stays within `maxDeviationPct`.
Feasibility depends on deployment `maxDeviationPct` and cost of sustaining majority-route TWAP moves.

### H15 [High] Transmuter post-wipeout share resurrection — PLAUSIBLE
`Transmuter.sol:1230-1239` (`enterVault` STEP 7), interacting with `absorbFromJunior/Senior`
(`:664-702`) which zero `total_staked` but keep `vault_token_supply`. `enterVault` treats
`total_staked==0` as "first depositor" and mints 1:1, splitting the new deposit pro-rata across all
outstanding (stale, worthless) shares → next depositor loses most of their value to pre-wipeout
shareholders. `_assertRateNonDecreasing` doesn't catch it (rate only rises, 0→positive).

---

## Medium

### M1 [Medium] Oracle circuit breaker not consulted on route path — CONFIRMED ✔verified
`Oracle.sol:366-422`. STEP GP-1 returns the median before `_enforcePriceSafe`/`circuitBreaker`
checks (only STEP GP-2 legacy path checks them). A tripped breaker is ineffective for route-mode
assets in `getPrice()`. Mitigated for CDP by separate `isPriceSafe()` gating; exposure is direct
`getPrice()` consumers. (Agent proposed Critical; rated Medium-High here after mitigation review.)

### M2 [Medium] LiquidationEngine bad debt double-bookable across sinks — CONFIRMED
`LiquidationEngine.sol:1697-1708`, `:1743-1757`. `badDebtSink.recordPendingBadDebt`,
`transmuterAssign.assignBadDebt`, and `debtAuction.startMBRNSale` each get the **full** `badDebt`
with no mutual exclusion. Canonical deploy shouldn't wire `debtAuction`, but nothing prevents
`badDebtSink` + `transmuterAssign` both live → every shortfall counted twice.

### M3 [Medium] Governance removeCompletedProposal lets submitter veto a Passed proposal — PLAUSIBLE
`Governance.sol:502-525`. `by_submitter` is OR'd unconditionally regardless of `p.status`, so the
original submitter can delete their own proposal even after it passed and awaits execution —
denial-of-execution overriding the vote. May be intended "author can withdraw"; inconsistent with
Passed semantics.

### M4 [Medium] CapController TWAP subtraction not wraparound-safe — CONFIRMED (impractical)
`CapController.sol:171-213`, `:265-291`. `uint96` truncating accumulator, but `_twap` widens to
`uint256` and subtracts checked; a wrap between window slots underflows → permanent DoS of
`_evaluateControlLaw`. ~centuries to trigger at realistic rates; defense-in-depth. Do the diff in
`unchecked` mod-2^96 space.

### M5 [Medium] CDP admin-key concentration on collateral wiring — CONFIRMED
`Cdp.sol` `setAssetToken`/`setSellWallRouter`/`setUsdcCustodyImpl` are plain
`onlyOwner`, no timelock (unlike the 14-day `_applyConfigChange` fields). Pre-renounce, a
compromised owner can repoint an active denom's ERC20 mid-flight, corrupting balance-delta
accounting. Centralization risk; lock per-asset token wiring like cross-organ wiring.

> **Updated 2026-09-18 (default-on custody, then the removal of the custody lever entirely).**
> The custody setter is NO LONGER IN THIS LIST, and not because it was overlooked. It was first
> inverted (`setCustodiedDenom` → the opt-out `setCustodyExempt`) and then DELETED the same day on
> an owner ruling that exemptions are unnecessary. `isCustodiedDenom` is now the derived single
> conjunct `assetToken[denom] != address(0)`, so there is no custody admin param for this finding
> to cover. That narrows M5's surface by one setter.
>
> `setAssetToken` gained weight instead: it is now the activation for custody as well as for
> balance accounting. Note, in M5's own terms, that it is the ONE setter here that already has the
> hardening M5 asks for — it is create-once, reverting `AssetTokenAlreadyWired` (`Cdp.sol:1068`),
> so the "repoint an active denom's ERC20 mid-flight" scenario does NOT apply to it; the
> mid-flight-repoint concern is live for `setSellWallRouter` / `setUsdcCustodyImpl` only. That
> same create-once guard is what makes `isCustodiedDenom` monotonic — see N2 row CU-1, which
> closed a withdraw/close payout-routing loss path as a result.
>
> **Amended 2026-09-19.** `setUsdcCustodyImpl` now rejects `address(0)` (`ZeroAddress`). That does
> NOT make it create-once and does NOT retire M5's concern for it — a compromised pre-renounce
> owner can still REPOINT it to another live address, and CU-2 remains the row for that. What the
> guard removes is the distinct UNSET hazard that default-on custody created: with no
> implementation wired, `_custodyMintable()` is false and `_reconcileCustody`'s promote branch
> silently early-returns, leaving above-floor positions POOLED. That early-return exists to keep a
> never-wired system from bricking its capital path, not to absorb a running system being un-wired,
> and with zero rejected the un-mintable state is unreachable after a correct deploy
> (`_assertConformance`, `script/DeployFullSystem.s.sol:1363`).

### M6 [Medium] LtvDisco stale vote weight after unstake — CONFIRMED
`LtvDisco.sol:2387-2402` (`voteRoute`) vs `:824-978` (unstake paths). Nothing decrements
`votes`/`totalVotesByRoute` on unstake; a user votes full stake for a favorable oracle route then
fully unstakes, keeping influence over `_recomputeActiveSet`'s top-5 (the price feed) with zero
backing — degrades the stake-weighted-route invariant.

---

## Low / Informational

- **L1** CDP daily-mint quota bricks if `cdt_minted==0` at deploy/window-roll (`Debt.sol:148-152,
  177-204,369-373`) — documented trap in `test/Debt.t.sol:78-84`, no on-chain recovery. Add a
  genesis carve-out.
- **L2** CDP primary solvency (`CdpInternal.insolvent`, `:326-336`) treats 1 CDT = $1, unlike the
  credit-price-aware post-op check (`Cdp.sol:3486-3489`) — inconsistent semantics, secondary check
  tends to catch it.
- **L3** CDP `withdraw` pushes tokens per-asset before the aggregate solvency check (`Cdp.sol:1198`
  vs `:1223`) — CEI violation, safe today under `nonReentrant`+atomicity.
- **L4** CDP `freezeTimer` read but never written (`Cdp.sol:267,1816-1822`) — 1h post-unfreeze
  liquidation grace is dead; fails open.
- **L5** CDP `setAffiliate` self-update branch unreachable (`Cdp.sol:2318-2345`) — over-restrictive,
  not a hole.
- **L6** RevenueDistributor `distributedTotal` counts undelivered held portions (`:792-798`) —
  analytics over-report; funds conserved, recoverable via `flushHeld`.
- **L7** Vesting `_scheduleWeeks` append-only, never pruned (`Vesting.sol:132-136,428-458`) —
  unbounded gas growth, self-DoS only.
- **L8** Staking JIT-stake reward capture, no minimum eligibility window (`Staking.sol:214-259`) —
  MasterChef front-running; mitigated by 7-day unbonding on withdrawal.
- **L9** DecimalNormalizer scale-up mul inside `unchecked` despite "checked" comment
  (`DecimalNormalizer.sol:20-24,41-44`) — dead code (unwired); fix before use, esp. >18-dec tokens.
- **L10** UsdcCustody `initialize` has no caller restriction (`UsdcCustody.sol:98-105`) — clone
  hijack if deploy+init not atomic; add `onlyFactory` defense-in-depth.
- **L11** Transmuter `deployedPairedAsset` not netted from available paired balance despite comment
  (`Transmuter.sol:1561-1565`) — stated safety property not enforced; reconcile.
- **L12** DenomResolver par-fallback depeg blind spot (`DenomResolver.sol:26-31`) — currently
  unwired; a USDC/USDT-denominated route without the USD feed treats depeg as $1.
- **L13** ChainlinkAdapter: no L2 sequencer-uptime check (`:49-75`), no `answeredInRound`
  completeness check (`:53-61`) — boost-only adapter; add both if deploying to an L2.
- **L14** Vault `pokeVenueProbe`/`emergencyDivest` sustained-illiquidity griefing
  (`DeploymentVaultBase.sol:640-686`) — capital-intensive, low-payoff DoS.

---

## Positives worth trusting (calibration)

- Reentrancy: every user-facing state-mutating entrypoint in CDP/Collateral/vaults carries
  `nonReentrant`; un-guarded internals are single-trusted-caller gated and nested in guarded frames.
  CDT is plain OZ ERC20 (no transfer hooks).
- ERC4626 inflation/first-depositor attack neutralized: `_decimalsOffset()=3` virtual shares +
  factory-forced funded conformance probe with permanent dead shares; `totalAssets()` uses internal
  ledgers so token donations are inert.
- Rounding directions in vault previews / debt burns consistently favor protocol over exiting user.
- Oracle median-of-routes + per-route 1h TWAP floor + deviation gate resist single-route/flash
  manipulation on the price-resolution path itself.
- CapController monotonic ratchet + weekly cap + min-protocol-age + min-external-ratio bound
  worst-case TWAP-sampling weakness.
- UniswapV3SellWallRouter: TWAP-oracle slippage floor, balance-capped `amountIn`, correct
  `forceApprove`/reset, `nonReentrant`.
