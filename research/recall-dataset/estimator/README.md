# Recall coverage estimator

`estimator.js` estimates what happens to **one position** in **one stress scenario**:

1. Membrane's liquidation path on **master `32056e97`** (or a **carry line**: master `32056e97` liquidation with the
   Carry `236cdf97` return leg, bonds and rates; not one system on any branch yet), with recall through a
   `CuratorVault` → its `DeploymentVault` (DV) → the external venue.
2. The incumbent rule liquidators, **Aave v3** and **Morpho Blue**, on the same position and the same price path.

The recall ask is an input, `askSizing` (spec OQ-18, §8.2 "Recall sizing"):

| `askSizing` | What Step 1.5 asks each venue for | Status | Package engine policy |
| --- | --- | --- | --- |
| `full_debt` (default) | min(retrievable, D − repaid): up to the whole debt (LiquidationEngine.sol:1314-1320, :1451-1454) | master `32056e97` today | `baseline` |
| `to_B` | min(retrievable, (D − B·C) − repaid) at the call's pre-recall state: the debt a recall must repay to bring L down to B with C unchanged; pre-fee, no dMin floor | **the owner's direction of 2026-10-05 (OQ-18), not built** | `recall_to_B` |
| `to_cure` | the least recall that lands the position at M after the recall-only lane's fees, in CDT before the Transmuter fee (on master the vault delivers about 1% less, so the cure lands just above M) | counterfactual lower bound, not built. Spec §8.2 sizes `recall_to_cure` to R_cure; this target is larger, so it is not the smallest ask that cures at the call (a recorded deviation, data/MANIFEST.json `shared_schema_gaps`) | `recall_to_cure` |

Only the Step 1.5 target changes. Everything after it is master's code: the recall-only cure lane when L′ ≤ M, its fee
base min(R_liq, E) (:1653-1654), TimerActive, the sale lane on the post-recall state, the monotone check. A recall leaves
C in place, so landing at B needs D − B·C = D(L − B)/L; a sale needs D(L − B)/(L(1 − B)) because it sells collateral as
it repays. The `to_B` target adds no fee and has no dMin floor because OQ-18 (a) and (b) are open. This is a labelled
modelling choice, not a ruling. It matches master's sale target, which ignores fees (:2700-2702). The cure test reads
L′ = (D − E)/C before the fees (:1623) and Step 9 then takes them from collateral (:1922-1931), so a delivered to-B
target lands at B·C/(C − fees): about B on a large position, but above M (still liquidatable, called again) once the
fees exceed C(M − B)/M, which the $20 stipend alone does below about M × $20/(M − B) of collateral ($587 at M = 0.88).
When the vault delivers less than the ask (DV CDT stranded, B7; a venue over-ask paying $0, B1) the cure text and the
page's landing label name that shortfall instead (`landingLabel`).

It is one plain-JavaScript ES module with no imports and no dependencies. The same file runs in Node and in a browser.
The spec is `docs/RESEARCH-RECALL-COVERAGE-DATASET.md` (§3.2, §4.1–§4.3 are the rules it follows).

## Use it

```js
// Node (package root): node --input-type=module -e "..."
import { readFileSync } from 'node:fs';
import { estimate, resolvePresets, withPreset } from './estimator/estimator.js';

// 1. Your own scenario: a $1M position at LTV 0.95, a 2% oracle drop at t = 60 s, the venue frozen.
const out = estimate({ collateralUsd: 1_000_000, ltv: 0.95, price: { dropPct: 2, atS: 60 }, venue: { liquidUsd: 0 } });
console.log(out.membrane.summary, out.incumbent, out.why, out.conclusions);

// 2. A historical preset with your position.
const presets = resolvePresets(JSON.parse(readFileSync('./estimator/presets.json', 'utf8')));
const e3 = presets.find((p) => p.id === 'E3-USDe');
const out2 = estimate(withPreset(e3, { collateralUsd: 500_000, ltv: 0.895, windowClass: 'delayed_w04', M: 0.9 }));

// 3. The same position with the owner's to-B ask (OQ-18, not built); counterfactuals.fullDebtAsk is master's ask.
const out3 = estimate({ collateralUsd: 1_000_000, ltv: 0.95, price: { dropPct: 2, atS: 60 }, askSizing: 'to_B' });
console.log(out3.why[1], out3.counterfactuals.fullDebtAsk);
```

```html
<!-- Browser: serve estimator.js and presets.json from the same folder -->
<script type="module">
  import { estimate, resolvePresets, withPreset } from './estimator.js';
  const presets = resolvePresets(await (await fetch('./presets.json')).json());
  const out = estimate(withPreset(presets[0], { collateralUsd: 100000, ltv: 0.885, windowClass: 'delayed_w04', M: 0.9 }));
  document.body.textContent = out.why.join('\n');
</script>
```

Exports: `estimate(input, {counterfactuals})`, `simulate(input)` (the engine and incumbents with no explanation
layer), `resolvePresets(file)`, `withPreset(preset, input)`, `resolveInput`, the rule helpers (`repayQuantities`,
`rLiq`, `rCure`, `rampRate`, `computeFees`, `recallToBTarget`, `recallToCureSize`, `lockBandLtv`, `morphoLif`,
`morphoRule`, `aaveRule`), `landingLabel(result)` (the page's landing-LTV label for a cured run, read from what the curing
call delivered) and the constant tables (`PARAMS`, `WINDOW_CLASSES`, `ASK_SIZING`, `INCUMBENT_PARAMS`,
`DEFAULTS`, `CLAIM_CONSTRAINTS`, `PRESET_FORM_GROUPS`). `ESTIMATOR_VERSION` is `1.2.0` (1.2.0 added `askSizing`).

`withPreset(preset, overrides)` merges nested objects one level deep, with one exception: a venue, sale or price
override that names any key of a competing form replaces the preset's form (`PRESET_FORM_GROUPS`). So
`{venue: {liquidUsd: 0}}` drops the preset's venue `series` (otherwise the series, which `resolveInput` reads first,
would still run), `{sale: {discountPct: 5}}` drops a preset `curve`, and `{price: {dropPct: 10, atS: 60}}` drops the
preset `path` and its `incumbentPath`. An override that names no form key (for example `{venue: {shareOfVenue: 0.5}}`)
keeps the preset's form.

## Inputs

Every input that you leave out takes the default below. `output.defaultsUsed` lists each default a run used and its
source. Money is USD at CDT = $1. LTVs are fractions. Times are seconds from the scenario start.

| Input | Meaning | Default and source |
| --- | --- | --- |
| `collateralUsd` | C at the start price (required) | — |
| `debtUsd` or `ltv` | D, or L0 = D/C (one is required) | — |
| `windowClass` | `no_delay`, `delayed_w04`, `delayed_w95`, `delayed_optin_instant` | `no_delay` (spec §3.1: USD collateral is no-delay at the 96% cap on master launch) |
| `M` | the liquidation line | the class's headline point: no_delay 0.96 (0.88 is the other grid point), delayed_w04 0.90 (0.86), delayed_w95 0.40 (`MAX_STARTING_LTV`, Constants.sol:189) |
| `deployedUsd` | P, the owner's principal in the CuratorVault | D (spec §11 step 3) |
| `returnLeg` | `master` or `carry` | `master` |
| `askSizing` | `full_debt`, `to_B` or `to_cure`: the Step 1.5 recall ask (table above) | `full_debt` (master `32056e97` today; LiquidationEngine.sol:1314-1320, :1451-1454). `to_B` is the owner's direction of 2026-10-05 (OQ-18) and `to_cure` a counterfactual: neither is built |
| `dv` | `{usdcIdleUsd, cdtBufferUsd}`: the DV's buffer | 2.5% of P each (`bufferBps = 500`, half pre-converted to CDT, DeploymentVaultBase.sol:254-255) |
| `cvUsdcIdleUsd` | the CuratorVault's own idle USDC | 0 (synthetic vault variant b0, spec §6.1) |
| `venue` | `{liquidUsd}` constant, `{atBreachUsd, atExpiryUsd}`, or `{series: [{t, usd}]}`; `shareOfVenue`; `probeExcessUsd` (number or series) | unlimited liquidity, share 1, excess 0. `atExpiryUsd` applies from the first episode's t_breach + k_first + W (the expiry of a timer armed by the first call; a recovered wick before that breach does not count) |
| `transmuter` | `TM-unbound`, `TM-launch-1`, `TM-launch-10`, or `{usageFee, lpDepositedUsd, lpSwappedInUsd, cdtInventoryUsd, seniorRefillEscrowUsd}` | `TM-unbound` (spec §6.1: caps never bind; the master fee is 1% at u = 0) |
| `price` | `{dropPct, atS}` or `{path: [{t, pxRatio, mktRatio}]}`; optional `incumbentPath: [{t, pxRatio}]` | required. pxRatio is the oracle price over its start value (> 0 and finite: a zero price is refused, since Membrane treats it as unpriceable but the incumbents would liquidate at it); mktRatio is the market price over the oracle (> 0; the sell wall sells at the market); a path is a step function; `atS` ≥ 0 (the path starts at pxRatio 1 at t = 0) |
| `sale` | `{discountPct}` or `{curve: [{usd, discountPct}]}` (linear in size); `refuseWindows: [{fromS, toS}]` (finite fromS, toS > fromS) | 0.5% (src/replay/e3.ts `E3_SALE_DISCOUNT_PROXY`, bound_best) |
| `keeper` | `{kFirstS, kExpS}` | 12 s and 12 s (spec §4.1 grid: one block) |
| `params` | overrides: `liqFee`, `stipendUsd` or `basefeeGwei`, `liqDebtMinimum`, `rampCap`, `gap`, `w`, `delayS`, `chunkGasMult` | master deploy values: liqFee 1%, stipend $20 at 5 gwei, liqDebtMinimum 2,000, ramp cap 20%, gap 0.03, delay 8 h (params.ts cites each line) |
| `clock` | `{tickS, horizonS, anchorTs}` | tickS 12; `tickS: 0` evaluates only at the path points (a breach at the last point then gets no call: the `no_call` outcome says so). Horizon: the last path point + k_first + 2·W + k_exp + 2 ticks. At most `MAX_TICKS` = 400,000 ticks per run. `anchorTs` (unix s) adds UTC times to the text |
| `incumbent` | `{morpho: {lltv, fraction} \| false, aave: {lt, bonus, protocolFee, maxCallsPerTick} \| false, borrowAprPct}` | Morpho LLTV 0.915 (the E4 market), fraction null (full close; else in (0, 1], as morphoBlue.ts requires); Aave LT 0.92, bonus 1.04 (e-mode 2 "sUSDe Stablecoins", data/chain/e3/emodes_start.jsonl), protocol fee 10% (data/chain/e1/aave_params.jsonl), 1 call per tick; borrow APR 0 (a number, or a non-empty `[{t, aprPct}]` series; finite and ≥ 0) |

## Outputs

| Field | Content |
| --- | --- |
| `codeBase` | the code base the Membrane line models (always quote it). Under `to_B` or `to_cure` it adds the ask and "not built" |
| `input` | the resolved inputs: `askSizing` and `askSizingDetail` (the `ASK_SIZING` row: engine policy, rule, status, label), L0, M, B = M − gap, T = M(1 + w), dMin, the lock band `lockBandLtv` (with E = 0, the smallest L where ramp + liqFee per repaid dollar reach 1/L − 1: (1 + ref)/(2 + liqFee) while the ramp is below its cap, 1/(1 + rampCap + liqFee) once the cap binds, 1/(1 + liqFee) when ref is above that; the stipend and the sale discount lower it further), `startsAboveB`, `startsAboveM`, the vault split |
| `membrane.summary` | `outcome`: `no_breach` (L ≤ M at every tick), `no_call` (a breach, but no keeper call: the price recovered by t_breach + k_first, a recovered wick, or the clock ended first), `cured`, `sold`, `full_close`, `locked` (every attempt reverted LiquidationRaisedLtv and L > M at the horizon), `locked_recovered` (the same lock, then the price recovered to L ≤ M), `armed_open`, `open`; `breachT` (the first episode's breach, null with no call) and `firstBreachT` (the first tick with L > M, earlier when a recovered wick comes first), arm / sale times, calls, E recalled, recall rolled back, cured, X sold (code form, spec §4.3) and the consistent form, RC = E/(E + X), fees (keeper ramp, stipend, protocol, Transmuter), sale discount cost, landing LTV, the monotone-lock flag, bad debt, stranded DV CDT, the end state and the owner's remaining vault claim |
| `membrane.replay` | the spec §7.1 `replays` outcome columns, with the same names as `src/membrane/episode.ts` |
| `membrane.calls` | every sent call: why it was sent, who sent it, the lane, the Step 1.5 target `recallTargetUsd` (D under `full_debt`), the ask, the probe and its parts, the vault flows (DV idle, venue, stranded CDT, Transmuter fee), L′, the sale, the fees, the monotone check |
| `incumbent.morpho`, `incumbent.aave` | liquidated?, the first time, repaid, seized, the incentive or bonus cost `bonusCostOracleUsd` (seized − repaid, gross of bad debt), bad debt, every event. `borrowerLossOracleUsd` is seized − repaid − bad debt (the package field): it is negative on an underwater close, so the text never calls it an incentive; the borrower_cost conclusion puts every line on the gross basis with bad debt as its own leg |
| `counterfactuals` | the same run with no recall (P = 0), with the external venue at $0, on the other return leg, under `to_B` or `to_cure` with master's full-debt ask (`fullDebtAsk`), and (after a lock) with the fee legs at 0. Each keeps the run's own `askSizing` unless it is `fullDebtAsk` |
| `why` | the run step by step, in plain words. Under `to_B` or `to_cure` the second step states the ask, master's rule, and why the ask is smaller; each call states its target and ask; the last Membrane step puts the full-debt ask beside this run in dollars (E, X, fees, Transmuter fee, landing LTV, the owner's vault claim) |
| `conclusions` | each as `{claim, how, evidence, refute, scope}`: the claim, the mechanism with its contract lines, the call that shows it, what would show it false, what it does not show. Where a refutation depends on what a shortfall would do (a cure's "less recall", a refused sale), the estimator re-runs that call as a dry run from the same state with the changed input and quotes the result, instead of assuming a sale. Under `to_B` or `to_cure`, `ask_sizing` compares the ask with master's full-debt ask from the same first-call state, and names a B1 over-ask or B7 stranding that only the larger ask meets. `later_episodes` names a lock that ends a later episode |
| `claimConstraints` | the spec §14 rules for any sentence quoted from the output |

Unlimited values (an unlimited venue) are `Infinity` in the object and `null` after `JSON.stringify`.

## What it models

The engine, the keeper schedule and the vault are a line-by-line port of the package's own code. Each rule cites
master `32056e97` in that code:

- the Cdp gate L > M (strict) and unpriceable ticks (`src/membrane/engine.ts`; CdpInternal.sol:323-330);
- recall up to the Step 1.5 target (the whole debt under `full_debt`; D − B·C under `to_B`; the cure-after-fees size under
  `to_cure`, engine.ts `recallToBTarget` / `recallToCureSize`), capped by the probe
  `min(principal, CDT buffer + min(0.95 × min(Ĝ, LP room), TM CDT))`, with the 5% haircut on both return legs (B15) and a
  DV view that counts its CDT buffer (B7);
- the DV's payout order (idle USDC, then the venue, then its CDT buffer, which the USDC vault does not credit) and the
  all-or-nothing venue withdraw capped at the DV's own view (B1);
- the master Transmuter fee `usage_fee + (5% − usage_fee)·u²` and the LP floor; carry's fee-free conversion and its
  uncaught failure (a ban);
- the recall-only cure lane (L′ ≤ M) with its fee base `min(R_liq, E)`; TimerActive (a mid-window call that does not
  cure reverts and its recall rolls back); arm, break, expiry, stale-timer amnesty; the 1-day venue ban;
- the sale target `D·(L′ − B)/(L′(1 − B))` with the three-branch `dMin` rule; the keeper ramp from M (instant) or T
  (delayed); the stipend; liqFee; the fee cap; the full close at ≤ $1 of collateral; the monotone check;
- the keeper rules of `src/membrane/episode.ts` (`KEEPER_RULES`): first call at t_breach + k_first, paid cure and
  break calls when they would commit, hourly mid-window calls sent by the borrower or a bot, the expiry call, retries;
- the Morpho rule liquidator (full close at the first HF < 1, LIF = min(1.15, 1/(0.3·LLTV + 0.7))) and the Aave rule
  liquidator (50% close factor while HF > 0.95 and both sides ≥ $2,000, else 100%; bonus; the $1,000 dust rule).

## What it does not model

- **One position.** The CuratorVault holds only this position's principal: no other depositor, lender, redemption or
  breached position draws on it (spec §4.4 size lines are not modelled). Other withdrawers at the external venue
  appear only through `venue.shareOfVenue` (they take their share of each block's liquidity before the call, the fill
  rule `back`).
- **One DV queue entry**, no gas metering (the probe's gas cuts never fire), no LiqQueue bids (all of X goes to the
  sell wall, spec §3.5).
- **No interest inside the event.** The engine holds Membrane debt flat. The incumbents accrue only the
  `incumbent.borrowAprPct` input.
- **The price path is the oracle.** The estimator does not build an oracle (no TWAP, no ESA band, no halt). A preset
  carries the dataset's own oracle path.
- **The sale discount is a model** (a constant or a size curve), not an order book.
- **Not modelled**: the DV's buffer pre-conversion fee (`rebalanceBuffer`, DeploymentVaultBase.sol:711), carry bonds
  and fee liabilities (taken as 0), SALR and borrow-rate scenarios (spec §4.5, §4.6), the policy counterfactuals of
  spec §8.2 other than the two recall asks (committed partial recall, restore to M, …), the 12 h carry ban.
- **The open OQ-18 variants.** The `to_B` ask is pre-fee and has no dMin floor. A fee-inclusive ask (OQ-18 (a)) and a
  dMin-floored ask (OQ-18 (b)) are not modelled. A ruling on either raises the ask; on a small position a floor would
  remove the cure-lane lock that a $16 ask meets (see "How it is checked").
- **The incumbent sees the same (C, D).** The estimator runs the same position through each protocol. A position above
  the incumbent's own line is liquidated at once there. The dataset's `same_buffer` map compares the same distance to
  each line instead (spec §11 step 3).
- **Rule liquidators**, not observed liquidations: every liquidatable tick is taken (no gas, no MEV, no partial
  strategy).

## How it is checked

**Claim.** `estimate` returns what the package engine (`runEpisode` with a `CuratorVault`) and the incumbent rule
liquidators return, for the same inputs, under each of the three recall asks (`askSizing` = engine policy `baseline`,
`recall_to_B`, `recall_to_cure`).

- **How / why.** The core is a port of `src/membrane/engine.ts`, `episode.ts`, `curatorVault.ts` and `transmuter.ts`
  with the same order of float operations, and of `src/incumbents/morphoBlue.ts` `morphoRuleLiquidator` and
  `aaveV3.ts` `aaveRuleLiquidator`. `test/estimator.engine.test.ts` builds every case twice from the same numbers: the
  estimator input, and the package objects (a `CuratorVault` with one DV entry, a venue function and a sale model
  written in the test itself, not taken from the estimator). The engine side runs the case's policy through
  `makeConfig` and the `CuratorVault`, as the replay grid does (src/replay/membraneRun.ts).
- **Evidence.** 2,000 seeded random cases for each ask, 6,000 in all (all four window classes, both legs, the three
  Transmuter scenarios and custom ones, constant / two-point / series venues, probe excess, share of venue, drops and
  random walks, sale curves and refusals, fee overrides; the same seed for each ask, so every sized-ask case is paired
  with the full-debt case). Every `replays` field, every call's reason, kind, time, lane, Step 1.5 target, venue ask
  and skip, E, rollback, X (both forms), landing LTV, bad debt, Transmuter fee, stranded CDT and fee legs, the episode
  count, the end state and the incumbents' totals and events agree within 1e-9 × max(1, |a|, |b|). Each ask reaches
  every lane at least 20 times (cure, sale, lock, bad debt, rollback, arm, ban, stranded CDT). On every call the target
  equals the engine helper at the call's pre-recall state and the ask equals min(probe, target). Paired with the
  full-debt ask, the sized ask's first ask is never larger; where the probe is at or below the sized target, the first
  call is the full-debt call field for field. Under `to_B` the cases reach a target below dMin 739 times, a cure-lane
  lock 24 times and a different outcome from the full-debt ask 49 times (`RCD_ESTIMATOR_TALLY=1` prints the tallies).
  Named cases (baseline): exactly at M, a cure by $1 (and a sale at −$1), a sale at the 2,000 minimum (and all of D
  below 4,000), the lock band (1 + M)/(2 + liqFee), L ≥ 1 full close, zero venue, carry vs master fee, the TimerActive
  rollback, the B1 over-ask, the Aave close factor and the Morpho LIF. Named ask cases, each against the engine with
  hand-derived numbers:
  - **Worked example** (spec §4.3; C $1M, D $962,000, M 0.96). `to_B` asks $32,000 and lands at B before fees, with
    fees $406.53 against $5,541.83 under the full-debt ask. On master the 1% Transmuter fee leaves E at $31,680.
    `to_cure` lands at M after fees.
  - **Partial venues.** A probe below D − B·C makes the run the full-debt run (a sale or a cure). Behind the
    DeploymentVault, the smaller ask strands $17,000 of DV CDT against $27,750 (B7). With the B1 probe excess, the
    full-debt ask over-asks the venue and gets $0, while the to-B need of $4,150 is paid.
  - **The dMin floor.** A $1,600 to-B ask below the $2,000 dMin is not floored. On a $500 position the $16 ask's $20.19
    fee exceeds E/L = $16.63, so the cure reverts LiquidationRaisedLtv where the full-debt ask cures. A sale after a
    partial recall keeps master's dMin rule.
  - **Delayed class.** A partial to-B recall arms, the mid-window pokes revert TimerActive and roll back, and expiry
    sells, all identical to the full-debt run. When the venue refills inside the window, the cure call asks
    D − B·C and lands at B.
  - **`to_cure` on master.** E falls 1% short of the CDT target, so each cure lands just above M. The position
    re-breaches five times, and then the ~$19.58 ask locks on the $20 stipend.

  Mutants die. The comparison fails when the estimator runs a $21 stipend, a 1.1% liqFee, $1 more venue, a 0.6%
  discount, another class, the other leg, another Aave bonus, or any other ask than the engine's. Code mutants of
  `estimator.js` also fail the file: a to-B ask set back to the full debt (8 tests fail), a dMin floor added to the
  to-B ask (3), and to-cure without the stipend (7). `ASK_SIZING` equals the engine's policies and its
  `RECALL_TO_B_SIZING`, `RECALL_TO_B_STATUS` and `RECALL_TO_CURE_SIZING` labels. `recallToBTarget` and `recallToCureSize`
  equal the engine helpers exactly on 5,000 random points, over both branches and both clamps.
- **Refuted if.** Any seed or named case where a field differs by more than the tolerance (`npm test` fails).
- **Scope.** It shows that the estimator and the package engine agree. It does not show that the package engine
  matches the contracts (that is the dataset's own tests and audits).

`test/estimator.asksizing.test.ts` checks the explanation layer under each ask:

- The default output has no ask step, no `fullDebtAsk` counterfactual and no `ask_sizing` conclusion.
- Under a sized ask, `why` states the target, master's rule and why the ask is smaller. Every call states its ask.
- Every preset under `to_B` and `to_cure` keeps the five-part claim form and the §14 phrasing. Its code base and every
  Membrane scope say "not built".
- 600 seeded `estimate` runs (200 per ask) produce no exception and no `undefined` or `NaN` in the text.

`PARAMS` equals `src/membrane/params.ts` value by value (tested), so a change of a deploy constant there fails the test
until it is made here too.

## Presets

`presets.json` is built by `build-presets.ts` from committed tables only (`data/chain/<event>/`, verified against each
`provenance.json` sha256 by the loaders, and the block reads recorded in `src/replay/e1morpho.ts`). No RPC.

```sh
node --experimental-strip-types --no-warnings estimator/build-presets.ts           # rebuild presets.json
node --experimental-strip-types --no-warnings estimator/build-presets.ts --check   # fail if it is stale (a test runs this too)
```

Arrays of 8 or more points are stored once in `series` and referenced as `{"$series": name}`; `resolvePresets`
expands them. Ratios and rates are stored to 12 significant digits, USD to the cent. Each preset lists its source
tables (with sha256), the filter and the reduction in `sources`, and an example position in `example`.

| Preset | Scenario | Price path | Venue | Sale | Clock |
| --- | --- | --- | --- | --- | --- |
| `E4` | Aug 25 2026 PT-reUSD dip | the Morpho market oracle at every EV-4 tick (`EV-4\|incumbent` of src/replay/paths.ts), Pendle spot as the market | bbqUSDC queue walk at every block t0 … t0 + 600, held after (bound_best) | Pendle AMM discount by size, the largest over EV-4; refusal windows where even $1,000 is refused | the EV-4 grid |
| `E4-venue-zero-after-pull` | the same, worst side | same | $0 after the last pulled block (bound_worst, spec §7.2) | same | same |
| `E4-stress-frozen-venue` | **HYPOTHETICAL** | same | $0 from t0 | same | same |
| `E3-USDe`, `E3-sUSDe` | Apr 18 – May 10 2026, the Core USDC lock | membrane_core oracle (NAV × the 3,600 s USDe TWAP), hourly E3 ticks; Aave's own oracle path for the incumbent | Core USDC virtualUnderlyingBalance at each tick block; the B1 view excess | 0.5% constant | hourly, k_first 600 s, k_exp 3,600 s |
| `E3-member-…` (2) | the two Aave loops whose counterparts called in the dataset (delayed 0.90, same LTV) | their basket's path | as E3 | as E3 | as E3 |
| `E3-stress-USDe-3pct-at-lock` | **HYPOTHETICAL**: the lock plus a 3% drop at the first ≥ 99.9% block | USDe × 0.97 from the full lock | as E3 | as E3 | as E3 |
| `E3-stress-frozen-3pct` | **HYPOTHETICAL**: the same with the venue at $0 throughout | same | $0 | as E3 | as E3 |
| `E1-sUSDe-USDT` | Oct 10 2025, the Morpho sUSDe/USDT 0.915 market | the market oracle's price() at every block | none pulled: give your own | 0% (census parity, bound_best) | every block |
| `E1-ETH-USD` | Oct 10 2025 | Chainlink ETH/USD rounds | none pulled | 0.5% | every block |
| `E1-stress-ETH-frozen-venue` | **HYPOTHETICAL** | same | $0 | 0.5% | every block |

## What the presets show

Each finding below is checked by `test/estimator.presets.test.ts` (findings 1–4) or `test/estimator.asksizing.test.ts`
(findings 5–6), named in brackets. Every Membrane line is master `32056e97`; findings 5 and 6 change only the Step 1.5
ask, to the owner's not-built direction. Every event is a scenario, not a probability.

### 1. In the E3 lock, recall cured the sUSDe/USDe member from the DeploymentVault's idle USDC

- **Claim.** The counterpart of the sUSDe/USDe Aave loop (collateral = its $224,419.89 equity at LTV 0.899443,
  delayed class, M = 0.90, P = D = $201,852.83) breaches inside the Core USDC lock and its first call cures it with no
  sale (X = $0). The cure does not need Aave: the DV's own idle USDC covers the cure need 287 times.
- **How / why.** The call asks the CuratorVault for up to the whole debt (LiquidationEngine.sol:1314-1320). The DV pays
  its idle USDC first (DeploymentVaultBase._payout :729-756), here $5,046.32 (2.5% of P, DeploymentVaultBase.sol:254-255).
  After the 1% Transmuter fee that is $4,995.86 of CDT, against a cure need R_cure = D − M·C = $17.38. Any E ≥ R_cure
  puts L′ ≤ M, and the recall-only lane cures without a sale (LiquidationEngine.sol:1603-1657).
- **Evidence.** Preset `E3-member-sUSDe+USDe`, `membrane.calls[0]`: 2026-04-22T07:35:35Z, L 0.9001, R_cure $17.38,
  DV idle used $5,046.32. On the observed venue (Core USDC virtualUnderlyingBalance $187,967.69 at the tick block, the
  back side) Aave paid $186,713.87, E = $189,842.59, landing LTV 0.0537, fees $543.33 from collateral and $1,917.60 of
  Transmuter fee. `counterfactuals.zeroVenue` (the venue at $0): still cured, E $4,995.86, landing LTV 0.8781.
  [E3 sUSDe+USDe member]
- **Refuted if.** The DV's idle USDC at that call were below R_cure / 0.99 = $17.56 with Aave paying $0: the call
  would arm the timer instead. Or a re-run of the preset whose first call is not at 07:35:35Z, or whose R_cure or DV
  idle differ.
- **Scope.** One position in a synthetic vault that holds only its principal (no other claimant on the DV's idle);
  the venue is the hourly reduction of the state-changing-block series (a call before a same-block repay, the dataset's
  `front` fill, can find less); debt is flat inside the event. Recall de-levers rather than restores: on the observed
  venue it pulled $189,842.59 for a $17.38 need.

### 2. A probe view above executable liquidity makes the DV's venue withdraw pay $0 (B1)

- **Claim.** In the hypothetical 3% USDe drop at the full lock, the first call (2026-04-19T06:35:35Z) got $0 from
  Aave although Aave held $169,152.49 of executable USDC; recall came only from the DV's idle USDC and still cured.
- **How / why.** The DV caps its venue withdraw at its own view, `USDC.balanceOf(aToken)`, then calls a fixed-amount
  withdraw that pays all or nothing (DeploymentVaultAaveV3.sol:43-56). The view exceeds the executable
  virtualUnderlyingBalance by $6,401.98 (B1), so the DV asked for $175,554.47, the withdraw failed, and it paid $0.
  The DV then paid $22,000 of the ask from its CDT buffer, which the USDC vault does not credit (B7).
- **Evidence.** Preset `E3-stress-USDe-3pct-at-lock` (HYPOTHETICAL), `membrane.calls[0].vault`: venueRequested
  $175,554.47, venuePaid $0, venueOverAskReverted true, DV idle $22,000, stranded $22,000; E = $21,780 ≥ R_cure
  $7,513.42; fees $423.76 from collateral and $220 of Transmuter fee; landing LTV 0.8857. The owner's vault claim fell
  from $880,000 to $836,000: $21,780 of debt written off + $220 fee + $22,000 stranded. The engine test case
  "the B1 probe defect" shows the same mechanism, and the same preset with `probeExcessUsd: 0` is paid by Aave.
  [README finding 2]
- **Refuted if.** A run of the same call with `probeExcessUsd: 0` in which Aave still pays $0, or one where the
  DV's request is at or below the executable liquidity and the withdraw fails.
- **Scope.** The 3% drop is hypothetical (the USDe TWAP stayed within −0.109% … +0.034% in E3). It shows the code path,
  not how often it happens.

### 3. On E4, the bbqUSDC venue never bound a recall, and a frozen venue still cures from the DV buffer

- **Claim.** For a $100,000 position at L0 0.8849 on the delayed line M = 0.90, the PT oracle dip breaches it at
  04:44:11Z and the first call (04:44:23Z) cures with no sale; with the venue frozen (hypothetical) it still cures, but
  lands at LTV 0.8786 instead of 0.0537. Morpho at LLTV 0.915 does not liquidate this position.
- **How / why.** The oracle fell 2.79% below t0 (src/replay/paths.ts, the observed price()), so L rose to 0.9103 > M
  but stayed below 0.915. bbqUSDC's walk held $9.89M or more at every pulled block, far above the recall; with the
  venue at $0 the DV's idle USDC ($2,212.25 → E $2,190.13 after the fee) still exceeds R_cure = $47.04.
- **Evidence.** Preset `E4`, `membrane.calls[0]`: venue $10.59M at the call, E $83,224.85, X $0, fees $262.64 from
  collateral and $840.66 of Transmuter fee, landing 0.0537. Preset `E4-stress-frozen-venue`: E $2,190.13, X $0, fees
  $43.07, landing 0.8786. `incumbent.morpho.liquidated` = false. [README finding 3]
- **Refuted if.** A pulled block where the walk is below the recall ask, or a re-run where the frozen preset sells.
- **Scope.** After t0 + 600 blocks the walk is held (bound_best); `E4-venue-zero-after-pull` is the worst side. The
  sale discount curve is the AMM-only Pendle sale (the SY leg at NAV, bound_best).

### 4. The E1 sUSDe/USDT preset reproduces the dataset's E1 line point

- **Claim.** With no recall (P = 0), the looper's counterpart (its $19,294.87 equity at LTV 0.911942, no_delay,
  M = LLTV 0.915) sells X = $5,285.02 at 2025-10-10T22:04:35Z, pays $82.43 of keeper and protocol fees and lands at
  LTV 0.8903, as the dataset's E1 Morpho row does ($5,285, $82, 0.8903 in data/RESULTS.md).
- **How / why.** The market oracle's price() at every block (E1M_BLOCK_READS) first puts L above 0.915 at 22:04:23Z;
  the call one block later sells the code-form target `D·(L′ − B)/(L′(1 − B))` with B = 0.885 at the oracle value
  (0% discount, the dataset's E1 sale).
- **Evidence.** Preset `E1-sUSDe-USDT`, `membrane.summary`. [E1 sUSDe/USDT preset]
- **Refuted if.** The preset's sale time, X or landing LTV differs from the dataset row.
- **Scope.** E = 0: it tests the liquidation path alone (no venue was pulled for E1). The sale at the oracle value is
  bound_best.

### 5. Under the to-B ask (owner direction, not built), the E3 sUSDe/USDe member cures with 3.5% of the recall

- **Claim.** On the same call as finding 1 (2026-04-22T07:35:35Z), the to-B ask (the owner's direction of 2026-10-05,
  OQ-18; not built) asks the vault for $6,745.23. Master's full-debt ask asks for $191,760 from the same state. Both
  cure with X = $0. Under the to-B ask the run pays $87.35 of fees from collateral and $67.45 of Transmuter fee and
  lands at LTV 0.8706. The full-debt ask pays $543.33 and $1,917.60 and lands at 0.0537. The owner's vault claim ends at
  $195,107.60 of P $201,852.83, against $10,092.64.
- **How / why.** The to-B target is D − B·C = $201,852.83 − 0.87 × $224,261.61 = $6,745.23 (B = M − 0.03 = 0.87). The DV
  pays its $5,046.32 of idle USDC, then $1,698.91 from Aave. The Transmuter converts $6,745.23 at 1%, so E = $6,677.78
  and L′ = 0.8703 ≤ M. The recall-only lane cures on the fee base min(R_liq, E) = E (LiquidationEngine.sol:1653-1654), so
  the protocol fee is 1% of $6,677.78 and not 1% of $51,886. Only the Step 1.5 target differs from master
  (:1314-1320).
- **Evidence.** Preset `E3-member-sUSDe+USDe` with `askSizing: 'to_B'`: `membrane.calls[0]` (target, ask, vault flows,
  fees, landing), `summary.final.claimUsd`, and `counterfactuals.fullDebtAsk`. [README finding 5]
- **Refuted if.** The to-B call asks more than D − B·C, or does not cure, or the full-debt run of the same input differs
  from finding 1 (E $189,842.59, fees $543.33).
- **Scope.** The ask is not built; it is pre-fee and has no dMin floor (OQ-18 (a), (b) open). The scope of finding 1
  applies. The principal left deployed earns nothing in this run (SALR, spec §4.5, is not computed here).

### 6. In the hypothetical 3% stress, the to-B ask stays inside executable liquidity, so B1 does not fire

- **Claim.** In the HYPOTHETICAL `E3-stress-USDe-3pct-at-lock` (finding 2), the to-B ask (not built) is $36,596.30. The
  DV pays $22,000 of idle USDC and asks Aave for $14,596.30, which Aave pays. E = $36,230.34, nothing is stranded, fees
  are $691.64 from collateral and $365.96 of Transmuter fee, and the landing LTV is 0.8710. Master's full-debt ask asks
  for $208,577 and over-asks Aave (B1). It gets only the DV's $22,000 of idle USDC (E = $21,780 after the 1% fee), and
  the DV strands $22,000 of its CDT buffer. Under the smaller ask the owner's vault claim ends at $843,403.70 instead of
  $836,000.
- **How / why.** The DV caps its venue withdraw at its own view, then withdraws all or nothing
  (DeploymentVaultAaveV3.sol:43-56). The view exceeds executable liquidity by $6,401.98 (B1). The full-debt need sends
  $175,554.47 to the venue, above the $169,152.49 it can pay, so it gets $0. The to-B need of $14,596.30 is inside what
  Aave can pay. Fees are higher under the to-B ask here because E is larger.
- **Evidence.** Preset `E3-stress-USDe-3pct-at-lock` with `askSizing: 'to_B'`: `membrane.calls[0].vault`,
  `counterfactuals.fullDebtAsk`, and the `ask_sizing` conclusion. [README finding 6]
- **Refuted if.** The to-B call's venue request reverts, or the full-debt run is paid by Aave with the B1 excess in
  place. (With `probeExcessUsd: 0` the full-debt ask is paid, as finding 2 shows.)
- **Scope.** The 3% drop is hypothetical, and the ask is not built. This shows the code path, not how often it occurs.

## Claim constraints (spec §14) for anything quoted from the estimator

`output.claimConstraints` carries them; `test/estimator.presets.test.ts` checks the generated text against them.

- Name the code base: master `32056e97`; a carry line is master `32056e97` liquidation with the Carry `236cdf97`
  return leg, bonds and rates (not one system on any branch yet).
- Give the exposed slice X and the fees in dollars beside any headline. A cure still pays the keeper and protocol fee
  from collateral.
- Never say the spread cannot go negative. No bond pays a borrower's negative spread, on either code base.
- On today's code a mid-window partial recall is rolled back (TimerActive). A committed partial recall is not built.
- B = M − 3pp (93% at M = 96%) is the sale's restore target, not a borrow limit (OQ-16).
- There is no DEX return leg on either code base.
- Events are scenarios, not probabilities. On master `32056e97` today recall de-levers rather than restores.
- `askSizing: 'to_B'` is the owner's direction of 2026-10-05 (OQ-18), not built. `to_cure` is a counterfactual lower
  bound (spec §8.2), not built. Never quote either as today's Membrane behaviour. The to-B ask is pre-fee with no dMin
  floor (OQ-18 (a), (b) open).
