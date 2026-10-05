# E3: why no Aave USD loop came near liquidation, and how recall delivered in the USDC lock

E3 is the KelpDAO rsETH exploit of 2026-04-18 (block 24,908,285, 17:35:35Z) and the lock of Aave v3 Core USDC and USDT
that followed (both reserves at 100% utilization; Core USDC at or above 99.9% on the five UTC days 2026-04-19 to
2026-04-23). The window ends at block 25,061,022 (2026-05-10T00:11:35Z, the end rule's labeled fallback). E3 is a
scenario, not a probability.

This page answers two questions from the owner:

1. How did the Aave USD loops not get near liquidation?
2. How was debt recalled if utilization was 100%?

Each conclusion below states the claim, then how and why it happens, the evidence that shows it, what would refute it,
and what it does not show. Every number comes from `analysis/e3-mechanism.json`. That file is rebuilt, with no RPC
call, from the committed tables (`data/chain/e3`, `data/replays.csv.gz`) and from the block-pinned chain reads recorded
in `analysis/e3-chain-reads.json.gz` (see "Reproduce").

**Code basis.** A "master" line models master `32056e97`. A "carry" line models master `32056e97` liquidation with the
Carry `236cdf97` return leg, bonds and rates; that combination is not one system on any branch yet. The venue chain of
every Membrane line is: the synthetic `CuratorVault`, its DeploymentVault (DV), then the external venue under it (Aave
Core USDC, or steakUSDC as the sensitivity). Wallets appear as the last 8 hex characters of their salted hash (dev salt,
not publishable).

## The answers in plain words

**Q1.** No Aave loop came near liquidation because Aave never priced the loops' collateral at a price that the exploit
or the lock moved. Aave priced USDe at the Chainlink USDT/USD feed, sUSDe at USDT/USD times the sUSDe vault's own
exchange rate, and each PT at USDT/USD times a fixed, time-based discount. No USDe, sUSDe or PT market price is an
input. Over the 21.3 days USDT/USD moved at most −0.078%, the exchange rates only rose, and the PT discounts only shrank.
Most loops owe USDT, which Aave prices with the same USDT/USD feed, so a USDT move cancels. The one input that did move
against the loops was the borrow rate: it went to 14% while the reserves were at 100% utilization. A loop that held its
position lost a median of 17.7 bps of health factor (HF) over the whole window. The closest loop started at HF 1.0079
and its lowest hourly HF was 1.0074. To liquidate it, USDT/USD had to fall 0.735%, which is 9.4 times the worst move in
the window. Of the next ten lowest HFs, nine were set by the account owners themselves (they borrowed more or took
collateral out, down to about HF 1.01), not by the event. 109 of the 214 loops repaid all their debt during the window,
86 of them on the five lock days. None of the 212 LiquidationCalls on Aave Core in the window hit a loop.

**Q2.** Recall delivered in two ways, and neither needed the locked Aave pool to cure the position. The larger member
(a PT-sUSDE-7MAY2026 loop) called at 2026-04-18T23:35:35Z, 3.6 h before the lock began. Core USDC still held $510.2M
then, so its DV withdrew all that it asked. The other member (an sUSDe/USDe loop) called at 2026-04-22T07:35:35Z,
inside the lock. Its cure needed $17.38. Its DV held $5,046.32 of idle USDC outside Aave, and that alone cured it. Aave
paid more only when the call sat after a borrower's $180,483.60 repay in the same block ("back" and "prorata"). A call
placed before that repay ("front") found $7,484.09 in Aave, and the DV asked for $13,886.07 (the B1 probe defect), so the
Aave withdraw reverted and paid $0. With zero Aave liquidity both members still cure: the DV idle USDC, net of the 1%
Transmuter fee, is 83 times and 287 times their R_cure. Aave liquidity decided only how far the recall de-levered each
position (landing LTV 0.054 with it, 0.878 without it) and how large the fees were. Every one of the 10 calls sold $0 of
collateral (X = $0) and still paid fees from collateral: $10,545.90 or $543.33 per call on the back runs, plus the master
Transmuter fee.

**Q2 under the to-B ask** (the owner's direction of 2026-10-05, OQ-18; **not built**). Master asks each vault for up to the
whole debt. Re-run with the ask sized down to B (D − B·C at the pre-recall state, B = 87%), the PT member's call asks
$132,886.64 instead of up to $3,952,527.16, and the sUSDe member's asks $6,745.23 instead of up to $201,852.83. Both still
cure from the same sources (the DV's idle USDC first, then Aave), sell $0, pay $1,374.68 and $87.35 of fees from
collateral plus $1,328.87 and $67.45 of master Transmuter fee, land at LTV 0.8706 (about B) instead of 0.0537, and leave
$3,819,640.52 and $195,107.60 of the borrower's principal deployed instead of $197,626.36 and $10,092.64. Under the to-B
ask the fill rule no longer matters at the lock call: the $1,698.91 the DV needs from Aave is inside what Aave held before
the repay, so front pays the same as back; that is the one call where the to-B ask recalls and pays more than the
full-debt ask, whose front run B1 cut to the idle cash (C13, T5).

## Conclusions

### C1. Aave priced every USD-loop collateral from a Chainlink USD feed and contract values; no market price of USDe, sUSDe or a PT is an input

- **Claim.** At the start and the end of the window, the AaveOracle source of each asset that the 214 loops post or owe
  is a fixed formula over a Chainlink USD feed (USDT/USD, USDC/USD, DAI/USD or PYUSD/USD), a vault exchange rate, a
  linear PT discount, or a constant $1.
- **How and why.** `AaveOracle.getSourceOfAsset` names one adapter per asset (table T1). The adapter types are the
  Aave CAPO contracts (`bgd-labs/aave-capo@008de183`): `PriceCapAdapterStable.latestAnswer` = min(feed, cap);
  `PriceCapAdapterBase.latestAnswer` = base × min(ratio, maxRatio) / 10^dec (sUSDe: `convertToAssets`, syrupUSDT:
  `convertToExitAssets`, sDAI: Pot `chi`); `PendlePriceCapAdapter.latestAnswer` = base × (1 − discountRatePerYear ×
  time to maturity / year). The USDe source ("Capped USDT/USD") passes the Chainlink USDT/USD answer through. USDtb is a
  constant $1 ("ONE USD"). So the only market-sourced inputs are the Chainlink USD feeds of the stablecoins.
- **Evidence.** (1) The sources and their getters at blocks 24,908,285 and 25,061,022 (`oracle_reads`, `q1.oracle`;
  every source is the same at both blocks). (2) At all 512 hourly ticks, for all 16 priced assets, the AaveOracle price
  equals the formula rebuilt from the recorded component reads, exactly in integers: 8,192 of 8,192 (`q1.formula_check`).
  An input outside the listed feeds and ratios would break that equality.
- **What would refute it.** One tick where `getAssetsPrices` differs from the rebuilt formula; or a source that changed
  inside the window between two ticks (the reads pin the start, the end and every hour, not every block).
- **Scope.** It says nothing about the DEX price of USDe during the window. The Membrane P0 oracle (`membrane_core`)
  does read a Curve USDe price (C11), so this conclusion is about Aave only.

### C2. Over the window the oracle inputs moved little, and held positions lost a median 17.7 bps of HF, mostly from borrow-rate accrual

- **Claim.** Over the whole window, the HF of a loop that kept its start balances changed by −46.4 bps to +1.3 bps
  (median −17.7 bps). Debt accrual was the largest term; the market move cancelled for USDT-debt loops.
- **How and why.** HF = LT × Σ collateral × price / Σ debt × price. The analysis splits ln(HF_t/HF_0) into four exact
  terms (`e3Q1.ts` `pathModel`): the collateral market move (each leg's Chainlink feed), the collateral accrual (vault
  exchange rate, PT discount decay, aToken supply income), the debt price move, and the debt accrual (the variable
  borrow index). The borrow index grew fast because Core USDC and USDT sat at 100% utilization, where the rate curve
  (base 0, slope1 4%, slope2 10%, optimal 92%, `reserve_state` ir_* columns) gives 4% + 10% = 14%.
- **Evidence.** Input moves over the window (`q1.input_moves`): USDT/USD −0.078% at its lowest (2026-04-29T19:35:35Z),
  −0.046% at the end; sUSDe exchange rate +0.245%; syrupUSDT +0.268%; PT factors +0.198% to +0.271%; USDC debt index
  +0.417%, USDT +0.460%, USDe +0.456%; USDe aToken income +0.323%. The median held-loop split at the end
  (`q1.accounts.aggregate.held_end_decomp_median_bps`): collateral market −4.56, collateral accrual +28.33, debt price
  −4.56, debt accrual +45.85, total −17.66 bps. The held model is checked against `Pool.getUserAccountData` at the start
  block for all 214 loops: median relative error 1.1e-13, largest 1.1e-4 (`q1.accounts.start_check`).
- **What would refute it.** A held loop (status `held`, 74 loops) whose hourly HF read departs from the held model by
  more than 1 bp before the end; or a borrow index that grew faster than the 14% curve allows.
- **Scope.** Hourly ticks only. A held position is a counterfactual for the 142 loops whose balances changed at some
  hour (C4).

### C3. The closest loop needed a 0.735% fall in Chainlink USDT/USD, 9.4 times the worst move in the window

- **Claim.** Loop `7f0470dd` had the lowest HF of the 214: 1.007882 at the start, 1.007405 at its lowest hourly read
  (2026-04-29T19:35:35Z). Nothing in the window came near the move that would liquidate it.
- **How and why.** This loop posts sUSDe and a dust amount of USDe (e-mode 24 "PT-sUSDe Stablecoins Nov 2025", LT 92%, account
  LT 0.9199) and owes USDtb, which Aave prices at a constant $1. So a fall in USDT/USD lowers its collateral and not its
  debt (sensitivity 1.0). At HF 1.007405 a fall of 1 − 1/HF = 0.735% in USDT/USD, or a 0.735% loss in the sUSDe exchange
  rate, takes HF to 1. Accrual alone would need 29.6 more days at its fastest debt-rate hour (13.3% a year, against 4.2%
  a year of collateral accrual).
- **Evidence.** `q1.drop_needed[0]`: needed USDT/USD −0.735%; worst observed −0.078% at 2026-04-29T19:35:35Z, the same
  hour as the loop's lowest HF; ratio 9.4. The sUSDe exchange rate never fell (`q1.input_moves`). The decomposition at the
  lowest hour (`q1.accounts.closest_read[0].at_min`): collateral market −7.83 bps, collateral accrual +14.67, debt
  accrual +11.56, total −4.73 bps, residual 0 (the account had not changed). For the closest loop that owes USDT
  (`1ff99f01`, held all window, lowest HF 1.008480 at the end), USDT/USD has sensitivity 0: no USDT/USD move can
  liquidate it; it needed a 1.64% loss in the sUSDe exchange rate or 33.7 more days at 14% (`q1.drop_needed[1]`).
- **What would refute it.** A block between two hourly ticks where USDT/USD (or the sUSDe rate) fell by 0.7% or more; a
  governance change to LT 91.3% or less for e-mode 24 (it needed a cut of 0.68 points); the e-mode configs read at both
  ends show no LT change (`q1.lock.not_touched.emode_lt_changed`: only e-mode 34's bonus changed, 103.2% to 102.7%).
- **Scope.** It does not say how a USDT/USD depeg would have gone; the window did not have one.

### C4. The lowest HFs were set by the account owners, and most loops de-levered; no LiquidationCall hit a loop

- **Claim.** After `7f0470dd` and `1ff99f01`, nine of the next ten lowest HFs (1.0087 to 1.0100) came from the
  accounts' own actions, not from prices or accrual. The tenth, `4f9100ff`, drifted from 1.009894 to 1.009450 by price
  and accrual and repaid all its debt in the next hour. 109 of the 214 loops ($916.9M of the $1.465B of start debt) repaid
  all their debt during the window; 86 of them ($757.2M) did so on the five lock days. 0 of the 212 LiquidationCalls on
  Aave Core in the window hit a loop.
- **How and why.** If an account borrows more or withdraws collateral, its read HF falls below the held model of its
  start balances. That gap is the residual term. The nine accounts reach their lowest HF with residuals of −13 bps to
  −7,985 bps, while their price-and-accrual terms are −0.9 to −11.5 bps. Several stop at HF 1.0100 (for example `b14b9c53`
  went from HF 2.24 to 1.0100 in 4 hours and then repaid all its debt), which is what a position manager targeting
  HF 1.01 does. With USDC and USDT at 14%, many loops repaid instead of paying that rate.
- **Evidence.** `q1.accounts.closest_read` (lowest read HF, the residual at that hour, the first hour the account
  changed, the hour it closed); `q1.accounts.status_at_end`: held 74, closed 106, debt down 16, debt up 6, collateral
  changed 12; `q1.accounts.closures_in_lock_days`; `q1.accounts.liquidation_calls`: 212 Pool LiquidationCall logs in
  blocks 24,908,285 to 25,061,022, 0 with a loop's user, mostly WETH collateral (WETH→USDC 43, WETH→USDT 33), as ETH/USD
  fell up to 5.5% (`q1.input_moves`).
- **What would refute it.** A row of `data/chain/e3/flows` with kind = liquidation in the window whose user is one of the
  214 loops: that covers the 86 of the 212 LiquidationCalls that touch Core USDC (`q1.lock.not_touched`), and it can be
  re-checked offline from committed files. For the other 126, `analysis/e3-chain-reads.json.gz` keeps only the live
  reader's loop match (`liquidation_calls.rows[].loop_key`, null on every row), not the user, so that part rests on the
  reader: a re-read of those logs (`analysis/scripts/e3ChainReads.ts`, an RPC pull) that finds a loop's user would refute
  it. Or a closest account whose residual is near 0 at its lowest hour while its HF is below its held model by more than
  1 bp.
- **Scope.** The analysis does not say why an owner acted, and hourly reads miss intra-hour lows. The release's own
  incumbent model (`src/replay/e3.ts` `e3IncumbentRows`) gives a lower minimum, 1.0065, because it leaves out aToken
  income on USDe, USDC and USDT collateral and holds non-USDC/USDT debt flat (`q1.accounts.aggregate.release_model_min`).

### C5. The exploit reached the USD loops only through USDC/USDT liquidity and the borrow rate

- **Claim.** No loop holds rsETH, no USD-loop price has an ETH or rsETH input, the rsETH price itself followed ETH/USD
  with a constant ratio, and the e-mode LTs did not change. The lock came mostly from suppliers withdrawing.
- **How and why.** rsETH is collateral only in e-mode 3 (borrows WETH, wstETH, ETHx) and e-mode 42 (borrows USDC, USDT);
  no loop is in either. The rsETH source is CAPO over Chainlink ETH/USD × an rsETH ratio that stayed at 1.069610 at every
  tick. Between the exploit and the lock onset (2026-04-19T03:12:47Z, block 24,911,164) Core USDC lost $551.2M net:
  $746.6M withdrawn and $184.4M borrowed against $74.0M supplied and $305.8M repaid. From the onset to the full lock
  (05:32:11Z, block 24,911,858) it lost $220.2M more.
- **Evidence.** `q1.lock.not_touched` (loops with rsETH 0; loop e-modes with rsETH 0; USD-loop oracle chains with an ETH
  input: none; rsETH ratio moved: false); `q1.lock.flows_by_phase` (from `data/chain/e3/flows`); `q1.lock.large_borrows`:
  the 41 USDC borrows of $1M or more before the full lock ($255,970,797.63) came from e-mode 0 ($199,081,458.23), e-mode 2
  ($42,060,488.43), e-mode 36 ($10,828,850.95) and e-mode 29 ($4,000,000.00); none from e-mode 42.
- **What would refute it.** A USD-loop price with an ETH input at any tick; a large pre-lock USDC borrow by an account in
  e-mode 42.
- **Scope.** The collateral of the e-mode 0 borrowers is not read, so whether some of it was rsETH is not shown. This
  does not explain the exploit itself.

### C6. The PT member's recall came before the lock: Core USDC held $510.2M at its call block

- **Claim.** Member `473e5c7b` (PT-sUSDE-7MAY2026) called at block 24,910,079 (2026-04-18T23:35:35Z), 6.0 h after the
  exploit and 3.6 h before the lock onset. Every fill rule and both venues paid the DV's whole request.
- **How and why.** At that block Core USDC started with $510,222,263.93 available and the only flow was a $45.66
  withdraw (utilization 82.6% at the block end). The DV asked for $3,656,087.62 after its idle USDC; front, prorata and
  back all fill it because each is at least that large (`src/venues/fill.ts:150-157`). steakUSDC held $11,705,518.93
  (hourly walk) at the same time.
- **Evidence.** `q2.calls` rows 1–5 (`member_key8` `473e5c7b`): `venue_block`, `sources`, `dv_withdraw`; each re-run
  equals its committed `data/replays.csv.gz` rows (26 rows, largest relative difference 1.0e-9).
- **What would refute it.** Core USDC holding less than $3,656,087.62 at block 24,910,079; or a call at another block
  of that hour getting less. The release calls on hourly ticks (see "Gaps"), so the sensitivity runs every USDC
  state-changing block from 22:45:35Z to 00:35:35Z (282 blocks): all 282 deliver in full under every rule
  (`q2.sensitivity[0]`).
- **Scope.** This member says nothing about recall in a lock.

### C7. The sUSDe member's recall inside the lock came from its DV idle USDC, plus a same-block repay when the call sat after it

- **Claim.** Member `50835ba8` (sUSDe + USDe) called at block 24,934,010 (2026-04-22T07:35:35Z), 74.1 h into the full
  lock (utilization 99.990% at the block end). Under back and prorata it delivered $189,842.59; under front $4,995.86.
  All five runs cured.
- **How and why.** The CuratorVault has no buffer of its own (`b0`). Its DV holds 5% of P as a buffer, half USDC and half
  pre-converted CDT (`DeploymentVaultBase.sol:254-255`): $5,046.32 idle USDC, $5,046.32 CDT, and $191,760.19 in the venue.
  The engine asks for up to the whole debt (`LiquidationEngine.sol:1314-1320,1451-1454`), capped by the vault probe at
  95% of what the DV reports (`CuratorVault.sol:1546-1551`, B15): $191,760.19. The DV pays its idle USDC first, then the
  venue, then its CDT buffer (`DeploymentVaultBase._payout :729-756`). In block 24,934,010 the only Core USDC event was
  a repay of $180,483.60 (tx index 244, log 969): available liquidity went from $7,484.09 to $187,967.69. A call after
  the repay (back) or sharing the block pro rata with no competing outflow (prorata) gets the DV's $186,713.87. A call
  before the repay (front) sees $7,484.09.
- **Evidence.** `q2.calls` rows 6–10; `q2.fill_rule_block.usdc_events`; `q2.fill_rule_block.vub_path`: the repay was
  taken by others within 72 seconds (a $26,157.13 withdraw at block 24,934,012 and a $150,000.00 withdraw at block
  24,934,016 left $13,744.78). steakUSDC, not an Aave reserve, held $25,801,845.22 at that hour (row 8).
- **What would refute it.** A Core USDC event in block 24,934,010 other than the repay; or a re-run that does not equal
  the committed rows (each of the 26 matches to 4.3e-8 or better).
- **Scope.** Under back, the $186,713.87 Membrane takes is liquidity that real withdrawers took in the next blocks; the
  fill carries their demand forward (`fill.ts` displaced demand), and their cost is not measured here.

### C8. "front" delivering $4,995.86 while "back" delivered $189,842.59 is the intended §6.3 semantics, not a fill bug

- **Claim.** The three fill rules place Membrane's withdraw at different positions in the call block. In a block whose
  only flow is an inflow, front (before it) is the low case and back (after it) is the high case. `fill.ts` implements
  the spec formulas exactly. Two other mechanisms make front pay $0 from Aave rather than $7,484.09: the B1 probe and
  the DV's fixed-amount withdraw.
- **How and why.** Spec §6.3: front m = min(r, Λ_start), back m = min(r, Λ_end), prorata m = min(r, V·r/(r + Q)).
  `fill.ts:153-155` codes the same three lines. Under front the DV's own view of the venue is USDC.balanceOf(aToken),
  which is $6,401.98 above Aave's virtualUnderlyingBalance (B1, `DeploymentVaultAaveV3.sol:43-56`): $7,484.09 + $6,401.98
  = $13,886.07. The DV asks Aave for that fixed amount; Aave can pay $7,484.09; the withdraw reverts inside the DV's
  try/catch and pays $0 (`curatorVault.ts:573`). The DV then pays its $5,046.32 idle USDC and $5,046.32 of its CDT buffer,
  which a USDC CuratorVault does not credit (B7, stranded, a loss to the vault's depositors). 1% Transmuter fee on
  $5,046.32 leaves $4,995.86.
- **Evidence.** `q2.calls[8].dv_withdraw`: after idle $17,733.45, DV view $13,886.07, attempt $13,886.07, venue could pay
  $7,484.09, paid $0, over-ask reverted. With the corrected probe (`policy_scenario = probe_fixed`) the same front call
  delivers $12,281.05 (`q2.fill_rule_block.probe_fixed_front`). Front is not an upper or lower bound in general: the
  series builder sets each block's start liquidity to the previous state-changing block's end (`liquidity.ts:220-238`),
  so front at a block equals back one state change earlier. Over the 123 state-changing blocks from 06:45:35Z to
  08:35:35Z (breach + 600 s to the call + 1 h), front, prorata and back each deliver in full in 16 blocks and the DV
  idle only in 107 (`q2.sensitivity[1]`); over the 10,439 state-changing blocks of the lock days, 3,899 had at least $186,713.87 at the
  block start and the same 3,899 at the block end (`q2.lock_block_stats`).
- **What would refute it.** A block where `fill.ts` returns a value different from the §6.3 formula on the same loader
  row; or a lock block where the start liquidity differs from the previous state-changing block's end. Neither occurs.
- **Scope.** The spec calls the three rules "bounds". They bracket the true position only when all flows in the block
  have one sign; with an inflow then an outflow, the most liquid moment is inside the block and no rule reaches it. That
  is a wording gap in the spec, not a code defect (see "Gaps").

### C9. The cure did not depend on Aave liquidity at all; Aave liquidity set only how far the position was de-levered and the fees

- **Claim.** In all 10 calls the DV idle USDC, net of the master 1% Transmuter fee, was at least 83 times R_cure. With
  zero Aave liquidity both members still cure.
- **How and why.** Cure needs E ≥ R_cure = D − M·C (`LiquidationEngine.sol:1623`; recall-only lane `:1603-1657`). The
  DV idle USDC is paid first and does not sit in Aave, so a call cures from the buffer alone whenever
  L_call ≤ M / (1 − (1 − f) × 2.5% × P/D) = 1.0254·M on master (1.0256·M on carry). Both calls were far inside that:
  pre-recall LTV 0.900268 and 0.900078, against a threshold of 0.922840. The engine holds the counterpart's debt flat
  inside the event (covered debt accrues 0% on master, `Cdp._accruePosition` STEP 1b; the MR-DESIGN rates enter SALR
  only), so only the oracle moved L.
- **Evidence.** `q2.cure_dependence`: R_cure $1,174.89 vs DV idle net $97,825.05 (83.3×); R_cure $17.38 vs $4,995.86
  (287.4×). A re-run with zero Aave liquidity at every block cures both, delivering $97,825.05 and $4,995.86, landing LTV
  0.8782 and 0.8781 (`zero_venue`). A DV with no buffer under front and the code probe recalls $0, arms the 8 h timer
  instead of curing, and the CuratorVault is banned for 1 day on master (`q2.dv_buffer_zero`); with probe_fixed it cures
  with $7,335.15.
- **What would refute it.** A call whose R_cure exceeds the DV idle USDC net of the fee (none of the 10); or a DV whose
  idle USDC was below $1,186.76 / $17.56 at the call (it was set by the §6.1 synthetic vault at 2.5% of P and nothing
  drew it before the call).
- **Scope.** The DV buffer here is the §6.1 synthetic layout (bufferBps 500, half CDT), not an observed vault. A deeper
  price fall would push R_cure past the buffer; E3 does not have one (C12).

### C10. Fees were 7 to 142 times R_cure because the engine recalls up to the whole debt

- **Claim.** On master, back: the PT member paid $48,094.91 against R_cure $1,174.89 (40.9×); the sUSDe member paid
  $2,460.93 against $17.38 (141.6×). On carry (no Transmuter fee on the recall conversion): $10,545.90 and $543.33.
- **How and why.** (1) The ask is up to the whole debt, not R_cure (§3.2 Step 1.5), so E is 94% of D ($3,717,351.79 of
  $3,952,527.16; $189,842.59 of $201,852.83). (2) On a curing recall the keeper ramp, stipend and protocol fee are
  charged from collateral on min(R_liq at the pre-recall LTV, E) (`LiquidationEngine.sol:1645-1656`): R_liq =
  $1,022,204.89 and $51,886.39, so liqFee 1% = $10,222.05 and $518.86, ramp (L − M)/L = $303.85 and $4.47, stipend
  $20.00. (3) On master the recalled USDC converts through the public Transmuter path at 1% (1–5% by utilization,
  `Transmuter.sol:2385-2405`): $37,549.01 and $1,917.60, borne through the borrower's share burn. Each DV also pays the
  public fee when it pre-converts half its buffer (`rebalanceBuffer`, `DeploymentVaultBase.sol:711`) on both code bases,
  and the probe haircuts 5% on both (B15); these rows do not charge the pre-conversion fee.
- **Evidence.** `q2.calls[*].fees` (base, ramp rate, each leg, `total_over_r_cure`); the committed `keeper_fee_usd`,
  `stipend_usd`, `protocol_fee_usd`, `transmuter_fee_usd` match.
- **What would refute it.** A fee base other than min(R_liq, E) in the engine's cure lane (`engine.ts:533`).
- **Scope.** Recall de-levers rather than restores: the position lands at LTV 0.0537 (master) or 0.0451 (carry), not at
  M. Front lands at 0.8781 because it recalled only $4,995.86. Under the to-B ask (the owner's direction of 2026-10-05,
  OQ-18; not built) the same calls ask only D − B·C and pay $1,374.68 + $1,328.87 and $87.35 + $67.45 on master, back
  (C13).

### C11. The Membrane calls came from a 0.007% to 0.09% dip in the Curve USDe TWAP, against counterparts that started 0.003 to 0.056 points below M

- **Claim.** Both members breached M = 90% on the membrane_core oracle on moves that Aave's oracle could not see.
- **How and why.** The counterpart keeps the loop's LTV (`same_ltv`, `membraneRun.ts:78-94`): 0.899968 and 0.899443
  against M = 90%, while on Aave the same loops had LT 92% and HF 1.022 and 1.023. membrane_core is the vault rate ×
  the 3,600 s TWAP of the deepest Curve USDe pool mid (spec §8.2 P0, `bound_best`), so a USDe market wiggle moves it. The
  PT member needed a 0.0035% fall and got −0.0049% at the breach tick (USDe TWAP −0.0072%, PT accretion +0.0023%). The
  sUSDe member needed 0.062% and got −0.067% (USDe TWAP −0.087%, sUSDe rate +0.020%). Both start above B = M − 3 points =
  87%: they are feasible only because B is not a borrow limit on master (a borrower can borrow up to M, OQ-16).
- **Evidence.** `q2.members[*].counterpart` (L0, `gap_to_M_pp`, `basket_drop_to_breach_pct`, `above_B`) and
  `q2.members[*].breach` / `.call` (basket, NAV and USDe-TWAP ratios, LTV).
- **What would refute it.** A breach tick where the USDe TWAP ratio is at or above 1.
- **Scope.** The two incumbents themselves repaid their Aave loops: the PT loop at 2026-04-19T10:35:35Z, the sUSDe loop at
  2026-04-22T10:35:35Z, 3 h after its counterpart's call (`q1.accounts.members_incumbent`).

### C12. What E3 cannot show, and the stress that would show it

- **Claim.** E3 cannot show a freeze combined with a USD-collateral price fall, because R_cure stayed below the DV buffer
  in every call (C9) and Aave's oracle had no price shock (C1–C3).
- **How and why.** A cure from the buffer needs L_call ≤ 1.0254·M. To test recall when it needs the frozen venue, the
  price must push L_call past that while the venue is locked.
- **Proposal** (`stress_proposal`, id `EV-3x-freeze-usd-drop`). Venue: the observed Core USDC series from the full lock
  (block 24,911,858) through 2026-04-23, under front, prorata and back, plus a zero-liquidity floor, with the B1 probe and
  with probe_fixed. Shock: multiply the Curve USDe mid by (1 − δ), δ ∈ {0.5%, 1%, 2%, 3%, 5%, 10%}, from
  2026-04-20T00:00:00Z or from block 24,934,010, held 1 h or 24 h (membrane_core turns the step into a 1 h ramp); a second
  shock cuts the sUSDe exchange rate by δ. Positions: the 214 loops at the release class points, same_ltv and
  same_buffer, 1x and 10x, master and carry, DV bufferBps 500 and 0. Keeper: every block for 2 h after the shock,
  k_first 12 s and 600 s. Incumbent twin: Chainlink USDT/USD × (1 − δ) for USDC-, USDtb- and PYUSD-debt loops, and the
  sUSDe rate shock, through the Aave rule liquidator. Predictions, written before running: calls with L_call ≤ 1.0254·M
  cure from the buffer under every rule; above it, under front and zero, a cure needs the block's start liquidity to
  cover the shortfall (in the observed lock 37.4% of state-changing blocks had at least $186,713.87, median
  $29,666.67); a delayed-class call that does not cure arms the 8 h timer, a mid-window partial recall is rolled back on
  today's code, and the expiry sale is the exposed slice X, reported in dollars with its fees.
- **What would refute the prediction.** A buffer-only cure above 1.0254·M, or a front-rule cure in a block whose start
  liquidity is below the shortfall.

### C13. Under the to-B ask (owner direction 2026-10-05, not built), both calls ask only D − B·C, cure from the same sources, and land at about B

- **Claim.** Re-run with `policy_scenario = recall_to_B` (the owner's direction of 2026-10-05, OQ-18; **not built**), the
  PT member's call asks $132,886.64 instead of up to its whole debt of $3,952,527.16, and the sUSDe member's asks
  $6,745.23 instead of up to $201,852.83. Both cure on the recall-only lane and sell $0 (X = $0). On master, back:
  - PT member `473e5c7b`: the DV pays its $98,813.18 of idle USDC and withdraws $34,073.46 from Aave Core USDC; E =
    $131,557.77 after the Transmuter fee; fees $1,374.68 from collateral plus $1,328.87 of Transmuter fee (full-debt ask:
    $10,545.90 + $37,549.01); landing LTV 0.8706 (full-debt ask: 0.0537); the borrower's vault claim after the call is
    $3,819,640.52 of P $3,952,527.16 (full-debt ask: $197,626.36).
  - sUSDe member `50835ba8`: the DV pays its $5,046.32 of idle USDC and withdraws $1,698.91 from Aave; E = $6,677.78;
    fees $87.35 + $67.45 (full-debt ask: $543.33 + $1,917.60); landing LTV 0.8706 (full-debt ask: 0.0537); claim
    $195,107.60 of P $201,852.83 (full-debt ask: $10,092.64).
  Under the to-B ask the three fill rules give the same call for both members. At the lock call the full-debt front run
  was cut to the DV's idle USDC by the B1 over-ask (C8), so there the to-B call recalls more ($6,677.78 against
  $4,995.86) and pays more ($87.35 + $67.45 against $70.39 + $50.46); its vault claim left is still larger ($195,107.60
  against $191,760.19, because the full-debt front run also spends the DV's stranded CDT).
- **How and why.** Master's Step 1.5 runs with the target set to the whole debt (`LiquidationEngine.sol:1314-1320`) and
  sends each venue min(retrievable, target − repaid) (`:1451-1454`); the vault probe (95% of what the vault can gather,
  B15) is then the binding cap. recall_to_B sets the target to D − B·C at the pre-recall state (`src/membrane/engine.ts`
  `recallToBTarget`; spec §8.2 "Recall sizing", OQ-18), with B = M − 3 points = 87%: a recall leaves C in place, so
  landing at B needs D − B·C = D·(L − B)/L of debt repaid (a sale needs 1/(1 − B) times as much, because it sells
  collateral as it repays). That target is below the probe, so the ask equals it. It exceeds R_cure = D − M·C because
  B < M, so a vault that delivers it leaves L′ ≤ M and the recall-only lane cures (`:1603-1657`) on the fee base
  min(R_liq, E) = E (`:1653-1654`): $6,677.78 instead of R_liq $51,886.39 for the sUSDe member. The master Transmuter fee
  is 1% of the converted USDC (`Transmuter.sol:2385-2405`), so it shrinks with the ask. The DV pays its idle USDC first
  (`DeploymentVaultBase._payout :729-756`), so only the remainder reaches Aave: at the lock call the remainder
  ($1,698.91) is below the $7,484.09 Aave held before the repay, so under front the DV's fixed-amount withdraw no longer
  over-asks (B1, `DeploymentVaultAaveV3.sol:43-56`) and Aave pays it.
- **Evidence.** `q2.calls_to_b` (10 re-runs, in the order of `q2.calls`): `step15_target`, `probe_ask`, `sources`,
  `dv_withdraw`, `fees`, `landing_ltv`, `vault_claim_end`. Each equals its committed `recall_to_B` rows
  (`q2.committed_rows_to_b`: 52 rows, 10 engine runs; largest relative difference 1.2e-8 for the PT member and 6.7e-7
  for the sUSDe member, where the JSON's 6 decimals round its $0.58 keeper ramp). Table T5 lists the 10 calls.
- **What would refute it.** A to-B re-run whose Step 1.5 target differs from D − B·C at the pre-recall state; one that
  does not equal its committed recall_to_B rows; or a to-B cure whose landing LTV is below B (its ask would have exceeded
  D − B·C).
- **Scope.** recall_to_B is the owner's direction of 2026-10-05 (OQ-18), not built: it is never today's Membrane
  behaviour. The ask is pre-fee with no dMin floor; OQ-18 (a) fees in the ask and (b) dMin on the ask are open and are not
  ruled here, so the call's fees and the Transmuter fee leave the position slightly above B (0.8706 against 0.87). The
  position keeps its leverage, 3 points under M: a further fall of the USDe TWAP would breach M again, which E3 did not
  have. The cures still did not need the locked pool (C9): the DV idle USDC covers R_cure under either ask.

## Evidence tables

### T1. AaveOracle sources at block 24,908,285 (unchanged at block 25,061,022)

| asset | source | adapter | inner feed | what can move it | start price |
| --- | --- | --- | --- | --- | --- |
| USDe | `0xc26d…4ff8` "Capped USDT/USD" | passes Chainlink USDT/USD through | USDT / USD | the USDT/USD feed only | $1.0004 |
| sUSDe | `0x42bc…86ec` "Capped sUSDe / USDT / USD" | CAPO: base × sUSDe `convertToAssets`, ratio cap +50%/yr from 1.1505 (not capped) | USDT / USD (via the USDe source) | USDT/USD; the vault's own accounting | $1.22822407 |
| eUSDe | `0xc7ad…62a2` "Capped eUSDe / USDe / USD" | CAPO, growth 0%/yr: capped at ratio 1.0 | USDT / USD | USDT/USD only | $1.0004 |
| PT-sUSDE-7MAY2026 | `0xa0dc…1b40` | Pendle linear discount 4.02%/yr × time to 2026-05-07 | Capped USDT/USD (cap $1.04) | USDT/USD; time | $0.99838732 |
| PT-USDe-27NOV2025 | `0x6a19…0c3f` | Pendle linear discount 7.51%/yr; matured (discount 0) | Capped USDT/USD | USDT/USD | $1.0004 |
| PT-USDe-7MAY2026 | `0x0a72…e235` | Pendle linear discount 3.95%/yr | Capped USDT/USD | USDT/USD; time | $0.99842237 |
| PT-srUSDe-25JUN2026 | `0x9f33…cc96` | Pendle linear discount 4.6061%/yr | Capped USDT/USD | USDT/USD; time | $0.99190788 |
| syrupUSDT | `0x982a…e70d` | CAPO: base × Maple `convertToExitAssets`, cap +8.45%/yr | Capped USDT/USD | USDT/USD; Maple's accounting | $1.12400884 |
| sDAI | `0xf83b…f236` | CAPO: base × Pot `chi`, cap +9.69%/yr | DAI / USD | DAI/USD; the DSR | $1.17473226 |
| USDC, USDT, DAI, PYUSD | `0x3f73…`, `0x2603…`, `0x5c66…`, `0x3696…` | stable cap at $1.04 over the feed | the asset's own Chainlink feed | the feed (cap binds only upward) | $0.9998176, $1.0004, $1.0001533, $0.99996068 |
| USDtb | `0x8802…d6c0` "ONE USD" | constant | none | nothing | $1 |
| rsETH (contrast) | `0x7292…39c3` | CAPO: ETH/USD × rsETH ratio, cap +9.83%/yr | ETH / USD | ETH/USD; the ratio (flat at 1.069610 all window) | $2,526.7563881 |

Full addresses, getters, code sizes and code sha256 are in `oracle_reads` and `q1.oracle`.

### T2. The ten-plus lowest HFs (hourly `getUserAccountData` reads, all 214 loops)

| loop | collateral → debt | e-mode (LT) | HF start | lowest HF (hour) | price + accrual terms at that hour | owner actions (residual) | at the end |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `7f0470dd` | sUSDe+USDe → USDtb+USDC | 24 (92%) | 1.007882 | 1.007405 (04-29 19:35Z) | −4.73 bps | 0 | collateral changed |
| `1ff99f01` | sUSDe+USDe → USDT | 2 (92%) | 1.010254 | 1.008480 (05-10 00:11Z) | −17.58 bps | 0 | held |
| `e8af5510` | sUSDe+USDe → USDT+USDC | 2 (92%) | 1.051832 | 1.008710 (04-25 02:35Z) | −11.27 bps | −407.35 bps | debt down |
| `a4911ee6` | sUSDe+USDe+USDT → PYUSD+USDC | 0 (account LT 75%) | 1.068144 | 1.009212 (04-27 22:35Z) | −11.48 bps | −556.04 bps | debt up |
| `4f9100ff` | sUSDe+USDe → USDT | 2 (92%) | 1.009894 | 1.009450 (04-21 02:35Z) | −4.40 bps | 0 | closed 04-21 03:35Z |
| `5ebb3c17` | sUSDe+USDe → USDT | 2 (92%) | 1.022053 | 1.009704 (04-20 11:35Z) | −3.26 bps | −118.30 bps | closed 04-22 14:35Z |
| `b263b361` | sUSDe+USDe+PYUSD → USDT | 2 (92%) | 1.024613 | 1.009725 (04-23 18:35Z) | −9.40 bps | −135.88 bps | closed 04-23 19:35Z |
| `5c4c139f` | sUSDe+USDe → USDT+USDC | 2 (92%) | 1.024946 | 1.009994 (04-24 16:35Z) | −10.78 bps | −136.17 bps | closed 04-25 02:35Z |
| `4da09cb5` | sUSDe+USDe → USDT | 2 (92%) | 1.033305 | 1.009997 (04-19 06:35Z) | −0.89 bps | −227.26 bps | closed 04-19 07:35Z |
| `b5aaf46a` | sUSDe+USDe → USDT | 2 (92%) | 1.024290 | 1.009998 (04-20 11:35Z) | −3.26 bps | −137.26 bps | closed 04-23 22:35Z |
| `e80038c5` | sUSDe+USDe → USDT | 2 (92%) | 1.011690 | 1.009999 (04-20 15:35Z) | −3.56 bps | −13.18 bps | closed 04-22 10:35Z |
| `b14b9c53` | sUSDe+USDe → USDC+USDT | 2 (92%) | 2.244772 | 1.010000 (04-18 21:35Z) | −1.13 bps | −7,985.41 bps | closed 04-19 09:35Z |

Source: `q1.accounts.closest_read` (also `closest_held`: the lowest HFs of the held-position model, led by `7f0470dd`
1.007405, `4f9100ff` 1.008129 and `1ff99f01` 1.008480).

### T3. The 10 E3 calls (delayed_w04, M = 90%, same_ltv, 1x, TM-unbound, CuratorVault b0; the DV split of §6.1)

| member | venue | leg | fill | block (UTC) | R_cure | asked | DV idle USDC | venue paid | DV CDT stranded | delivered E | fees from collateral + Transmuter | landing LTV |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `473e5c7b` | Aave Core USDC | master | back | 24,910,079 (04-18 23:35:35) | $1,174.89 | $3,754,900.80 | $98,813.18 | $3,656,087.62 | $0.00 | $3,717,351.79 | $10,545.90 + $37,549.01 | 0.0537 |
| `473e5c7b` | Aave Core USDC | carry | back | same | $1,174.89 | $3,754,900.80 | $98,813.18 | $3,656,087.62 | $0.00 | $3,754,900.80 | $10,545.90 + $0.00 | 0.0451 |
| `473e5c7b` | steakUSDC | master | back | same | $1,174.89 | $3,754,900.80 | $98,813.18 | $3,656,087.62 | $0.00 | $3,717,351.79 | $10,545.90 + $37,549.01 | 0.0537 |
| `473e5c7b` | Aave Core USDC | master | front | same | $1,174.89 | $3,754,900.80 | $98,813.18 | $3,656,087.62 | $0.00 | $3,717,351.79 | $10,545.90 + $37,549.01 | 0.0537 |
| `473e5c7b` | Aave Core USDC | master | prorata | same | $1,174.89 | $3,754,900.80 | $98,813.18 | $3,656,087.62 | $0.00 | $3,717,351.79 | $10,545.90 + $37,549.01 | 0.0537 |
| `50835ba8` | Aave Core USDC | master | back | 24,934,010 (04-22 07:35:35) | $17.38 | $191,760.19 | $5,046.32 | $186,713.87 | $0.00 | $189,842.59 | $543.33 + $1,917.60 | 0.0537 |
| `50835ba8` | Aave Core USDC | carry | back | same | $17.38 | $191,760.19 | $5,046.32 | $186,713.87 | $0.00 | $191,760.19 | $543.33 + $0.00 | 0.0451 |
| `50835ba8` | steakUSDC | master | back | same | $17.38 | $191,760.19 | $5,046.32 | $186,713.87 | $0.00 | $189,842.59 | $543.33 + $1,917.60 | 0.0537 |
| `50835ba8` | Aave Core USDC | master | front | same | $17.38 | $22,779.77 | $5,046.32 | $0.00 | $5,046.32 | $4,995.86 | $70.39 + $50.46 | 0.8781 |
| `50835ba8` | Aave Core USDC | master | prorata | same | $17.38 | $191,760.19 | $5,046.32 | $186,713.87 | $0.00 | $189,842.59 | $543.33 + $1,917.60 | 0.0537 |

Only the front row asks less ($22,779.77): under front the DV's view of the venue is $13,886.07, so the vault probe is
0.95 × ($5,046.32 + $5,046.32 + $13,886.07). In every row the CuratorVault CDT buffer and idle USDC are $0.00 (variant
b0) and X, the collateral sold, is $0. Columns: `q2.calls[*]`. Filter for the committed rows: `data/replays.csv.gz`, `event_id = EV-3`,
`n_calls > 0`, `policy_scenario = baseline` (52 rows, 10 engine runs, 2 members).

### T4. Core USDC around block 24,934,010 (`q2.fill_rule_block.vub_path`, end-of-block available liquidity)

| block | UTC | event(s) | available at the block end |
| --- | --- | --- | --- |
| 24,934,008 | 07:35:11 | withdraw $41.28 | $7,484.09 |
| 24,934,010 | 07:35:35 | repay $180,483.60 (the call block) | $187,967.69 |
| 24,934,011 | 07:35:47 | supply $1,938.34; withdraw $4.13 | $189,901.90 |
| 24,934,012 | 07:35:59 | withdraw $26,157.13 | $163,744.78 |
| 24,934,016 | 07:36:47 | withdraw $150,000.00 | $13,744.78 |
| 24,934,026 | 07:38:47 | repay $336,973.80 | $344,713.22 |
| 24,934,029 | 07:39:23 | withdraw $300,000.00 | $44,713.22 |

In the lock, liquidity arrives as repays and supplies and leaves within a few blocks as withdrawals. A withdrawal
succeeds only if it lands between the two.

### T5. The same 10 calls under the to-B ask (`q2.calls_to_b`; recall_to_B, the owner's direction of 2026-10-05, OQ-18; not built)

| member | venue | leg | fill | Step 1.5 target: full debt → to B | asked | DV idle USDC | venue paid | delivered E | fees from collateral + Transmuter | landing LTV | vault claim left (full-debt ask) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `473e5c7b` | Aave Core USDC | master | back | $3,952,527.16 → $132,886.64 | $132,886.64 | $98,813.18 | $34,073.46 | $131,557.77 | $1,374.68 + $1,328.87 | 0.8706 | $3,819,640.52 ($197,626.36) |
| `473e5c7b` | Aave Core USDC | carry | back | same | $132,886.64 | $98,813.18 | $34,073.46 | $132,886.64 | $1,388.37 + $0.00 | 0.8703 | $3,819,640.52 ($197,626.36) |
| `473e5c7b` | steakUSDC | master | back | same | $132,886.64 | $98,813.18 | $34,073.46 | $131,557.77 | $1,374.68 + $1,328.87 | 0.8706 | $3,819,640.52 ($197,626.36) |
| `473e5c7b` | Aave Core USDC | master | front | same | $132,886.64 | $98,813.18 | $34,073.46 | $131,557.77 | $1,374.68 + $1,328.87 | 0.8706 | $3,819,640.52 ($197,626.36) |
| `473e5c7b` | Aave Core USDC | master | prorata | same | $132,886.64 | $98,813.18 | $34,073.46 | $131,557.77 | $1,374.68 + $1,328.87 | 0.8706 | $3,819,640.52 ($197,626.36) |
| `50835ba8` | Aave Core USDC | master | back | $201,852.83 → $6,745.23 | $6,745.23 | $5,046.32 | $1,698.91 | $6,677.78 | $87.35 + $67.45 | 0.8706 | $195,107.60 ($10,092.64) |
| `50835ba8` | Aave Core USDC | carry | back | same | $6,745.23 | $5,046.32 | $1,698.91 | $6,745.23 | $88.03 + $0.00 | 0.8703 | $195,107.60 ($10,092.64) |
| `50835ba8` | steakUSDC | master | back | same | $6,745.23 | $5,046.32 | $1,698.91 | $6,677.78 | $87.35 + $67.45 | 0.8706 | $195,107.60 ($10,092.64) |
| `50835ba8` | Aave Core USDC | master | front | same | $6,745.23 | $5,046.32 | $1,698.91 | $6,677.78 | $87.35 + $67.45 | 0.8706 | $195,107.60 ($191,760.19) |
| `50835ba8` | Aave Core USDC | master | prorata | same | $6,745.23 | $5,046.32 | $1,698.91 | $6,677.78 | $87.35 + $67.45 | 0.8706 | $195,107.60 ($10,092.64) |

No DV CDT is stranded and X = $0 in every row. The vault claim left is the borrower's claim on the CuratorVault after
the call (CuratorVault.owner claimUsd): the principal still deployed; under the full-debt ask (in brackets) the call
spends almost all of it. Columns: `q2.calls_to_b[*]`, and `q2.calls[*].vault_claim_end` in brackets. Filter for the
committed rows: `data/replays.csv.gz`, `event_id = EV-3`, `n_calls > 0`, `policy_scenario = recall_to_B` (52 rows, 10
engine runs, 2 members).

## Reproduce

```sh
# offline: rebuild the JSON from committed files and the recorded reads (≈ 10 s), or check it is current
node --experimental-strip-types --no-warnings analysis/scripts/buildE3Mechanism.ts
node --experimental-strip-types --no-warnings analysis/scripts/buildE3Mechanism.ts --check
node --experimental-strip-types --no-warnings --test test/analysis.e3Mechanism.test.ts

# live (writes analysis/e3-chain-reads.json.gz; needs the container proxy)
NODE_USE_ENV_PROXY=1 node --experimental-strip-types --no-warnings analysis/scripts/e3ChainReads.ts
```

The recorded reads (`analysis/e3-chain-reads.json.gz`, `inputs.chain_reads` in the JSON): block-pinned `eth_call`s at
blocks 24,908,285, 25,061,022 and the 512 hourly tick blocks of `src/replay/e3.ts` (`loadE3Inputs().ticks`), plus one
`eth_getLogs` for every Pool LiquidationCall in blocks 24,908,285–25,061,022. Endpoint: the public pool of
`src/sources/rpc.ts` (rpc.mevblocker.io served 136,433 calls; tenderly 181; drpc 4). Each read's serving host is in the
file for each static read, and as counts for the series. Wallets are recorded by position key only.

The scripts: `analysis/scripts/e3Common.ts` (assets, ticks), `e3ChainReads.ts` (live reader), `e3Q1.ts` (oracle
structure, formula check, HF paths and decomposition, drops, lock mechanics), `e3Q2.ts` (the 10 calls re-run with the
vault and fill in reach, the same calls under recall_to_B, the fill-rule block, the sensitivity and the
counterfactuals), `e3Mechanism.ts` and `buildE3Mechanism.ts` (assembly, stress proposal).

## Claim constraints applied (spec §14)

- Code base named on every Membrane number: master `32056e97`, or carry = master `32056e97` liquidation with the Carry
  `236cdf97` return leg, bonds and rates (not one system on any branch yet).
- Exposed slice and fees in dollars beside each result: X = $0 in all 10 calls; fees per call in T3 and C10.
- A recall that cures still pays the keeper and protocol fee from collateral (C10).
- Recall de-levers rather than restores: landing LTV 0.0537 / 0.0451, not M (C10). The to-B ask (C13, T5) is the
  owner's direction of 2026-10-05 (OQ-18), not built: it restores to about B (0.8706) and is pre-fee with no dMin floor
  (OQ-18 (a), (b) open). Never quote it as today's Membrane behaviour.
- A mid-window partial recall is rolled back on today's code. No call here was mid-window: each cured on its first call.
- B = M − 3 points is not a borrow limit on master; both members start above it (C11).
- The Transmuter fee is named: master 1–5% on the recall conversion (1% here), carry 0; the DV buffer pre-conversion
  fee on both is not charged in these rows; the probe haircuts 5% on both (B15).
- No DEX return leg exists on either code base; the Curve USDe price here is an oracle input only.
- membrane_core is the spec §8.2 P0 proxy, always safe, `bound_best`; its halt or unsafe states are not modeled.
- E3 is a scenario, not a probability. Nothing here says the spread cannot go negative or that a bond pays one.

## Gaps found

- **E3 calls are on hourly ticks.** `src/replay/e3.ts:84` (`E3_TICK_STEP_S = 3600`) puts each call on the last USDC
  state-changing block before the hour after the breach tick, so the keeper latency is up to 3,600 s, not the
  `k_first_s = 600` the rows carry; the E3 runner does not add the `coarse_tick_call` label that `src/replay/e4.ts:695`
  adds (MANIFEST `label_counts.coarse_tick_call` = 928, all E4). The comments at `e3.ts:83-86` ("no Membrane position
  breaches") are stale. The sensitivity (C6, C8) runs every block instead.
- **The release's incumbent evidence was partial.** RESULTS.md counts "0 observed LiquidationCalls" from
  `data/chain/e3/flows`, which holds Core USDC events only; the all-asset LiquidationCall logs recorded here confirm 0 of
  212 (C4). The release's HF model omits aToken income on supplied stables and holds non-USDC/USDT debt flat (min 1.0065
  against 1.0074 read on chain).
- **Spec §6.3 wording.** "front / pro-rata / back" are called bounds, but they are positions in the block; they bracket
  the outcome only in blocks whose flows all have one sign (C8).
- **Not measured.** Intra-hour HF lows; the collateral of the e-mode 0 USDC borrowers; the cost to Aave suppliers whose
  withdrawals a back-rule recall displaces; a second-endpoint cross-check of the new reads.
