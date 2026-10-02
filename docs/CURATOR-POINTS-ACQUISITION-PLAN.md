# Curator Points v2 + Lender Acquisition Re-entry — Implementation Plan

**Date:** 2026-10-02 · **Repo:** membrane-solidity (`claude/clever-davinci-twexno`)
**Source design:** "Curator Points & Lender Acquisition Model" (@Trey, 2026-09-30).
**Scope:** how to move `PointsSystem.sol` from the 100K/month thirds model to the
400K/period four-bucket model, and how to bring lender acquisition back without
reviving the old `Acquisition.sol`.

**Status:** plan + first unblocked slices landed (see "Progress" below). Items
marked **OWNER** need a ruling before the code that depends on them is written.

## Owner rulings (2026-10-02)

| # | Ruling | Effect on this plan |
|---|---|---|
| R1 | **Disco stakers earn from the curator pile.** LtvDisco depositors set LTVs — they ARE the risk curators. | `LtvDisco._claimRevenueInternal`'s `awardLenderRevenue` leg moves to the curator buckets (liquid `r` + vested `r·w`). Their realized revenue is `r`. §5's "ask" on Disco stakers is closed. |
| R2 | **Fee sacrifice stays.** Therefore lender **revenue** points stay; acquisition sits **on top of** lending-revenue points. | Transmuter tranche-appreciation points + `settleSacrifice` are kept. §5's "drop" proposals for the Transmuter and sacrifice are withdrawn. |
| R3 | **Affiliates keep points on lending revenue.** | Lender-class affiliate legs (Transmuter, LtvDisco) stay. |
| R4 | **The slash asset is MBRN** for the Disco deposit and for vested rewards. | `S` and `U` are commensurable, so the §3 C5 unit concern is closed. The mirror fires from the Disco slash path. |
| R5 | **The points price is a config conversion** (1 MBRN per point, or 1 MBRN per $, kept low; may need checking; dynamic not obviously needed). | §4 A5 uses that conversion constant for the fake-demand cost bound. It needs no oracle. |
| R6 | **Acquisition fills the Transmuter.** Transmuter utilization is the trigger. | §4 A2 is closed. |
| R7 | **Recycler model accepted** (2026-10-02, "that's how other lending protocols work"). **And a step-by-step rate hike on debt that is NOT deployed** is still required. | §4 A3' is adopted. §4 A6 adds an undeployed-debt rate step-up. That reverses HP-22's bump retirement **for undeployed debt only**. |
| R8 | **Points have different jobs.** Curator points retain talent. Lender points (acquisition) make supplying liquidity economic. Points as a whole exist so that **fee sacrifice can split fees to boost regular revenue**. The points→MBRN **conversion rate must therefore be adjustable**: at 1:1, the break-even is where large capital flips wholesale into sacrifice. | §1b (new). The A5 cost bound uses the same conversion. |

Why lenders were getting points "in the Disco" (owner question): LtvDisco's
revenue claim calls `awardLenderRevenue` for **Disco depositors**
(`LtvDisco.sol` `_claimRevenueInternal` STEP 5), under the 2026-08-19 ruling
"depositors get points based on revenue". They were filed in the `Lender`
class only because the three-class split had no better home. R1 reclassifies
them as curators.

### Still open after R1–R6

| # | Question | Why it blocks |
|---|---|---|
| Q1 | **Lender budget.** Do lending-revenue points and acquisition points share the 50K lender bucket? If they share it, what is the split? Or is acquisition an extra 50K (450K total)? | Sets PointsSystem's Lender budget and LenderAcquisition's cap. |
| Q2 | **Vault curators** (Tranche/Venue/Disco **vault** curators, `awardCuratorFee`). Do they share the same curator pile as Disco stakers? Is their `r` the fee or the gross revenue of the vault they curate? Do L1 (skin floor/multiplier) and L3 (loss discount) survive? | Defines the second feeder into the curator buckets. |
| Q3 | **Vault-curator loss.** Vault bonds slash CDT, not MBRN. Does a vault realized loss also mirror into unvested points? Proposal: mirror only on the Disco MBRN slash (R4), and drop L2 forfeiture. | Decides who calls `applySlashMirror`. |
| Q4 | **The conversion constant.** `PointsSystem` has no points→MBRN conversion today: a claim mints MBRN directly as a share of the fixed bucket, so 1 point = 1 MBRN already. The A5 cost bound needs MBRN-per-$ (what $1 of fake borrow interest buys in points). Is "1 MBRN per $" a **conservative price assumption for the bound** (i.e. MBRN assumed worth ≥ $1)? | Sets `k`, the emission per unit of unmet demand. |
| Q5 | Disco loss is **pooled** (`addBadDebt` lowers an asset's MBRN/VT rate for every depositor). The mirror needs a per-curator `s` and `S`. Proposal: a lazy adapter reads the per-asset loss index (as `DiscoVault.depositLossIndex` does) and applies the mirror on the curator's next Disco touch. | Design of the slasher that calls `applySlashMirror`. Not an owner number; noted so the hook isn't assumed to exist. |

## Progress

| Step | State |
|---|---|
| `CuratorVestingLedger.sol`: per-tranche linear 4y, mint-on-release, slash mirror `min(s·U,S)`, conservation ledger | Landed, with tests. Not yet wired: PointsSystem v2 calls `addTranche` (blocked on Q1/Q2). The slasher is blocked on Q5. |
| `lib/CuratorTenure.sol`: step weight 1.2→2.0 as tabled | Landed, with tests. |
| §4 A1: delete the dead Acquisition organ and its Transmuter/LtvDisco branches | Landed. Runtime bytes: LtvDisco 46,869 → 44,710 (−2,159); Transmuter 52,195 → 51,716 (−479). Both are still over EIP-170. |

## Verdict

**Points v2: feasible as a redeploy of `PointsSystem` plus one new ledger
contract.** Pre-mainnet, so no migration is needed. Every consumer wires
`PointsSystem` once at deploy (`Cdp.setPointsSystem`, `Transmuter.setPointsSystem`,
`LtvDisco` init, `CuratorRegistry.setPointsSystem`), so only the deploy script
changes on the wiring side.

**Acquisition: build it fresh as `LenderAcquisition.sol`. Do not revive
`contracts/Acquisition.sol`.** The old organ ports a different model: owner-opened
deposit windows, a cliff with clawback, and a `bump_rate` that pushed into CDP
rates (HP-22 retired it, `Cdp.sol` "acquisition bump retired"). It also has two
known defects: it never takes custody of deposits, and
`sendAcquisitionRewardsToDisco` mints to itself without forwarding
(`script/DeployFullSystem.s.sol`, "ACQUISITION REMOVED" block). It is not
deployed, and nothing in it maps onto demand-triggered windows.

## 1. Current state vs. target

| Axis | Today (`PointsSystem.sol`) | Target (design doc) |
|---|---|---|
| Emission per period | `EMISSIONS_PER_EPOCH = 100_000e18`, 30-day epochs | 400K cap per period |
| Split | Thirds: Borrower / Lender / RiskManager (`CLASS_BUDGET`) | Curator-vested 200K, curator-liquid 100K, Borrower 50K, Lender-acquisition 50K |
| Mint semantics | Pro-rata on closed epochs; zero-activity epochs never mint | Same ("ceiling, not pre-mint"). **Keep as is.** |
| Curator weight | `awardCuratorFee` = curator **net fee** × L1 skin × L3 discount × sacrifice | `r_i` = **revenue curated**. Liquid: `r_i`. Vested: `r_i · w_i(tenure)` |
| Curator vesting | L2: whole epoch claimable after `OWNER_TBD_VESTING_EPOCHS = 3`. All-or-nothing. | Each accrual is a tranche with its own 4-year linear timer |
| Loss consequence | L2 forfeits every unvested epoch on `reportCuratorLoss` | **Slash mirror:** burn `M = min(s·U, S)` of unvested. Nothing else forfeits. |
| Departure | No concept | Departure forfeits nothing; it stops new tranches and resets tenure |
| Lender points | `awardLenderRevenue` from LtvDisco + Transmuter, every epoch | **Only** acquisition windows. No revenue-based lender points. |
| Acquisition | Dead organ, not deployed | New demand-triggered contract, 50K cap |

## 1b. Conversion rate (R8) — why fixed-pie isn't enough, and what replaces it

**Sacrifice economics.** Giving up `r·F` of fee `F` earns `r·F` extra points. With `c` MBRN per
point and MBRN at `P`, the sacrificer pays `r·F` dollars for `r·F·c` MBRN. That is buying MBRN at
`1/c` dollars each.

- If `c·P > 1`, sacrificing beats keeping the fee. Large capital then flips wholesale, regular
  fee revenue collapses, and emissions go to whoever has the most fees to forgo.
- If `c·P < 1`, sacrifice is a premium purchase. Only holders who value MBRN above market do it,
  and their forgone fees boost everyone else's revenue. That is the intended split.

**Today's PointsSystem has no conversion at all.** A claim mints `BUDGET · w / W`, so
MBRN-per-point floats with total weight. The flip threshold `BUDGET·P/W = 1` moves with
participation and price. Nobody controls it, and a wave of sacrificers dilutes non-sacrificers
before the system can react.

**Proposal: rate-based emission, capped by the bucket.**
```
mint(user, epoch, bucket) = w_user · c_e        while  W · c_e ≤ CAP_bucket
                          = CAP_bucket · w_user / W   otherwise (pro-rata, cap binds)
c_e = conversion for epoch e, FIXED at epoch start (no in-epoch manipulation)
```
Keep `c_e · P` at a target **margin `m < 1`**, so sacrifice stays a premium purchase.

| Option | How `c_e` is set | Pro | Con |
|---|---|---|---|
| **G** (recommended to start) | Governance sets `c` through the timelock, within code-immutable bounds `[c_min, c_max]` | Simple, no oracle, matches "change the conversion rate sometimes" | Lags price; a fast MBRN rally opens a flip window until governance acts |
| **T** | `c_e = m / TWAP(P_MBRN)` at epoch start, clamped to `[c_min, c_max]`, with governance setting `m` | Self-tracking: the flip threshold never moves | Oracle dependency. A depressed TWAP raises `c` for a whole epoch, so a long TWAP and the clamp are mandatory |

**Scope (OWNER):**
- `c` applies to every **fee-backed** weight, i.e. anything sacrificeable: lender revenue, Disco
  curator revenue, vault curator fees, affiliates.
- The curator **vested** layer could stay share-based ("reason in share" for retention), but then
  its sacrifice multiplier needs its own answer.
- Borrower weight is not fee-backed, so it stays share-based.

**Ruling impact:** PointsSystem currently has no owner and no tunables (rulings 2026-08-19).
Option G needs a governance setter, and both options need a `CAPITAL_LOSS_SURFACE` row (N2)
before the handler. The row is emission-inflation exposure, mitigated by TL + CAP (hard
`c_max`).

## 2. Architecture

```
                 ┌──────────────── PointsSystem v2 (no owner) ────────────────┐
Cdp ─onDebtAction──▶ Borrower bucket (50K)      vol-window flow, unchanged       │
Aligned vaults ─awardCuratorRevenue──▶ CuratorLiquid (100K)  weight r            │
                 │                    CuratorVested (200K)   weight r·w(tenure) ─┼─▶ CuratorVestingLedger
                 │  tenure registry (firstCurationEpoch, lastActiveEpoch)        │     (tranches, linear 4y,
                 └───────────────────────────────────────────────────────────────┘      slash mirror burn)
Transmuter (view only) ◀─reads util/TVL── LenderAcquisition (50K cap, own MINTER_ROLE)
Lenders ─deposit──▶ AcquisitionVault wrapper ─▶ Transmuter tranche (normal path)
```

Three contracts, each enforcing its own per-period mint cap:

1. **`PointsSystem` v2.** Same skeleton: epoch clock, pro-rata `claim`, the
   borrower window machine, sacrifice. The `Class` enum is replaced by a
   `Bucket` enum: `Borrower`, `CuratorLiquid`, `CuratorVested`.
2. **`CuratorVestingLedger`** (new, PORT-ONLY). Holds the tranches. Claiming
   the `CuratorVested` bucket for an epoch does not mint. It writes a tranche
   `(startTs, amount, released)` into the ledger. The ledger mints on release.
   Unvested points therefore never exist as tokens: they can't be deposited into
   Disco, and the slash mirror is a "cancel-mint" with no token movement. This
   satisfies "Unvested tranches aren't deposited into Disco" and "burned, never
   sold" by construction. A separate contract keeps PointsSystem clear of
   EIP-170.
3. **`LenderAcquisition`** (new, PORT-ONLY) plus a thin **`AcquisitionVault`**
   wrapper over Transmuter tranche deposits. Detail in §4.

The 400K cap is the sum of four per-contract constants (200K + 100K + 50K in
PointsSystem, 50K in LenderAcquisition). Add a cross-contract invariant test
that minted-per-period across all three ≤ 400K.

## 3. Curator points — workstream C

### C1. Budget constants (PointsSystem)
- Replace `EMISSIONS_PER_EPOCH` / `CLASS_BUDGET` with `BUDGET_CURATOR_VESTED = 200_000e18`,
  `BUDGET_CURATOR_LIQUID = 100_000e18` and `BUDGET_BORROWER = 50_000e18`.
  `EPOCH_DURATION_S` stays 30 days unless the owner says "period" means something else.
- `claim(epoch, bucket)` keeps `budget[bucket] * w / total` (`PointsSystem.sol` `claim`).
  The cap-by-formula argument carries over unchanged.
- The constants stay hard-coded, consistent with the "no owner, no tunables"
  ruling. No CAPITAL_LOSS_SURFACE row is needed.

### C2. Revenue-curated feed (one call, two ledgers)
- Rename or replace `awardCuratorFee(curator, dollarValue, skin, gain)` with
  `awardCuratorRevenue(curator, revenueCurated)`. In one call it accrues:
  - `userWeight[e][CuratorLiquid][curator] += r`
  - `userWeight[e][CuratorVested][curator] += r · w(curator) / 1e18`
- Callers: `AlignedVaultBase` settle path (`awardCuratorFee` call site) and
  `DiscoVault` (its own `awardCuratorFee` site). Both currently pass `curatorNet`,
  the fee. The design splits by **revenue curated**, so the caller passes the
  gross revenue the vault realized, not the curator's cut. **OWNER:** "revenue
  curated" across risk vs. venue curators (open decision 4). Until that ruling,
  the plan assumes the gross realized revenue of the curated vault in CDT-value
  units, which is the same unit the Lender/Borrower feeds already use.
- **OWNER — the fate of L1/L3/sacrifice on the curator path.** The design doc
  doesn't mention them. Proposal:
  - Drop L3. The slash mirror replaces it as the loss consequence.
  - Keep the L1 floor-to-earn as a 0/1 gate only, so a no-skin vault earns
    nothing. Drop the multiplier, because tenure is now the boost.
  - Drop sacrifice on the curator path. Points are now on revenue curated, not
    on the curator's own fee, so there is no fee for them to give up.

  Each choice deletes code (size win). Each needs a dated ruling.

### C3. Tenure registry (PointsSystem)
- Storage: `firstCurationEpoch[curator]` and `lastActiveEpoch[curator]`. Both
  are written in `awardCuratorRevenue`.
- `w(curator)`: `years = (e − firstCurationEpoch) / 12`. Weight interpolates
  linearly from 1.2e18 to 2.0e18 over years 0 to 3 and holds at 2.0e18 from year
  3 on. That reproduces the table (Y1 1.2, Y2 1.47, Y3 1.73, Y4+ 2.0). **OWNER:**
  step (as tabled) vs. continuous per-epoch ramp. The table reads as step.
- Reset: if `e − lastActiveEpoch > GAP_EPOCHS`, set `firstCurationEpoch = e`.
  **OWNER:** gap length (open decision 2). Placeholder `OWNER_TBD_TENURE_GAP_EPOCHS = 3`.
- Tenure is keyed by **curator address**, not vault. A curator running several
  vaults shares one tenure. A fresh address starts at 1.2, which is the
  intended penalty for churning.
- Weight is read at accrual time. The tranche's size is fixed when it is
  claimed, so a later tenure change never rewrites history.

### C4. Tranches (CuratorVestingLedger)
- `PointsSystem.claim(epoch, CuratorVested)` computes `amount` as today. Instead
  of `Tokenfactory.mint` it calls `ledger.addTranche(curator, amount)`. Only
  PointsSystem may call `addTranche`.
- Tranche: `{uint64 start; uint128 amount; uint128 released}`. Linear over
  `VEST_DURATION = 4 * 365 days`. Start time is the claim time, which gives
  per-tranche timers. **OWNER:** linear vs. cliff (open decision 1). The plan
  assumes linear.
- `release()` is permissionless for self. It walks the curator's tranches and
  mints the vested-minus-released amount. Bounded at about 48 live tranches
  (12/yr × 4). Fully released tranches are swap-popped.
- **Unclaimed vested epochs:** add a permissionless
  `claimFor(curator, epoch, CuratorVested)`. A tranche only becomes a tranche
  when claimed, so a third party (or the vault on settle) must be able to start
  the curator's timer. Otherwise a curator could delay the claim to shift the
  timer. This is harmless, but it should be explicit.
- Departure: nothing to do. A curator with no new revenue accrues no new
  tranches. Old tranches keep vesting. Tenure resets via C3.

### C5. Slash mirror
- Hook: the existing loss bridge. `AlignedVaultBase._handleRealizedLoss` →
  `reportCuratorLoss(curator, lossRatioWad)`, and `CuratorRegistry.slash` →
  `reportCuratorLoss`. DiscoVault's `settleLoss` already routes through
  `_handleRealizedLoss`, so a curator's Disco-side loss already reaches this
  hook.
- Change the signature to `reportCuratorLoss(curator, s, S)`:
  - `s` = fraction slashed (WAD), as the vaults pass today.
  - `S` = amount slashed, in **MBRN/points units**.
- Ledger: `U = Σ(amount − vested(t))` over live tranches. Burn
  `M = min(s·U/1e18, S)` pro-rata across live tranches by scaling each tranche's
  `amount` (and `released` basis). The remaining vesting schedule keeps its
  shape. Nothing is minted or sold.
- Delete L2's eager `userWeight` zeroing loop and the `ForfeitMarker` claim
  gate. The mirror replaces them. Also delete `OWNER_TBD_VESTING_EPOCHS`.
- **OWNER — unit mismatch.** `S` is denominated in the slashed asset:
  - DiscoVault slashes MBRN, so `S` is directly commensurable with `U`.
  - TrancheVault, VenueVault and CuratorRegistry bonds slash CDT/stable value.
    Converting needs an MBRN price (TwalOracle), and the design doc's "reason in
    share, not price" says to avoid that.

  Options:
  - (a) Apply the mirror only to MBRN-denominated slashes.
  - (b) Cap with `s·U` only for non-MBRN slashes.
  - (c) Convert via TWAP.

  Recommend (b). It drops the `S` cap and keeps the 2x bound in spirit only for
  MBRN, so record it as a KNOWN-BY-DESIGN entry.
- **OWNER — open decision 5** (unvested < mirror amount). Under `min(s·U, S)`,
  `M ≤ s·U ≤ U` always holds, so "burn to zero" can't trigger and no
  future-tranche draw is needed. That decision only becomes live if the owner
  wants a flat `S` burn. Recommend closing it as "moot under the formula."

## 4. Lender acquisition — workstream A

### A1. Delete the dead surface first (size win, prerequisite)
- `Transmuter`:
  - Remove `acquisition_contract` from `TConfig`.
  - Remove the `isAcquisitionPath` branch in `enterVault`.
  - Remove `acquisitionDepositTotalValue` and `acquisitionDepositTotal()`.
  - Remove the `NotAcquisition` / `sender == acquisition_contract` exit and
    transfer-ownership bypasses.
  - Keep `vaultInfoForAcquisition()` (renamed `utilizationInfo()`) as the
    trigger read.

  Transmuter is one of the EIP-170 trio, so these are free bytes.
- `LtvDisco`: remove `depositOnBehalf` and its sibling (gated on
  `acquisitionContract`, unreachable since removal).
- Delete `contracts/Acquisition.sol`, `contracts/invariants/AcquisitionInvariants.sol`,
  `test/Acquisition.t.sol` and `test/invariants/AcquisitionInvariants.t.sol`.
- Mark the SPEC_MAP `AQ.*` rows and the `TR.inv_exit_user_is_sender` /
  `TR.inv_transfer_ownership_auth` acquisition clauses `[deprecated]`. Never
  renumber them.
- `specs/quint/organs/acquisition.qnt` goes historical. A new spec replaces it (§6).
- Update the archaeology note in `DeployFullSystem.s.sol` to point at this memo.

### A2. Which pool, which demand — OWNER
"Lenders" in this protocol are Transmuter tranche depositors. Their capital is
the PSM inventory. The existing utilization measure is
`1 − pairedBalance / totalTrancheStaked` (`Transmuter.vaultInfoForAcquisition`).

**OWNER:** confirm that the acquisition pool is the Transmuter. The alternative
is per-venue vaults, which would mean one window per venue and a per-vault
trigger. The plan assumes the Transmuter, global or per paired asset.

### A3. Recycling — why "new supply" can't be paid a premium (2026-10-02 rework)

The owner wants recyclers removed (2026-10-02), not priced in. The old mechanism accepted them.
A recycler withdraws an existing Transmuter position and redeposits it, usually from a fresh
address, so the redeposit looks like new supply.

**Impossibility.** Without identity, a recycled deposit is observationally identical to a new
one: same token, same amount, a fresh address, and a time of the attacker's choosing. Any payout
rule that pays a deposit more for being *new* therefore pays the recycler the same premium. The
earlier caps don't change this:
- Capping total rewards by **net** new pool supply bounds the pot.
- Measuring against a lookback high-water mark does the same.

Neither changes who shares the pot. The recycler's deposit takes a pro-rata cut of the premium
that honest newcomers generated. Their payoff is `d · P / D_gross > 0` whenever any real new
capital arrived. So the recycler still profits, and honest newcomers are diluted.

The rational equilibrium of any new-only premium is that every incumbent recycles. That pays
roughly all supply anyway, plus gas, churn and a self-inflicted withdrawal wave during the very
crunch the window exists to fix.

There are only two levers that actually remove the incentive:
1. **Stop distinguishing new from old.** Converting old to new then gains exactly zero.
2. **Make conversion cost more than the premium.** Exiting must forfeit something only an
   existing position holds.

The model below uses (1) as the base and (2) as the tiebreak, so recycling is strictly negative.

### A3'. Model: scarcity yield on continuous supply

| Element | Mechanism | Row of the design's assurance table it satisfies |
|---|---|---|
| **Who earns** | **Every** enrolled Transmuter LP position, old and new alike, time-weighted by its CDT-value balance while a window is open. No new/old distinction exists, so there is nothing to recycle *into*. | Recycling deposits, self-dealing via sybils (splitting addresses is weight-neutral) |
| **Recycling tiebreak** | Accrual releases per position on a rolling 7-day delay: points accrued at `t` release at `t + 7d`. **Any** balance decrease forfeits that position's unreleased accrual pro-rata to the amount removed. A recycler forfeits up to 7 days on the old position and restarts the clock on the new one, so the payoff is ≤ 0. | Recycling (strictly negative), JIT deposits |
| **Synchronized exit** | Release is per position and rolling, with no epoch-end release. | Synchronized exit |
| **Trigger** | TWAP of Transmuter utilization `u = 1 − paired/TVL` (R6). It opens at `u ≥ OPEN` and closes at `u < CLOSE < OPEN` once `MIN_WINDOW` has elapsed. | Trigger manipulation, trigger flapping |
| **Rate** | `emission/s = min(CAP/period, k · (u_twap − CLOSE) · TVL)`. Emission is proportional to **excess** utilization (unmet demand), not a flat on/off amount. | Rate, inflation creep |
| **Manipulation bound** | Pushing utilization up by `Δu` costs borrow interest `r_b · Δu · TVL`. The pusher's gain is at most `k · Δu · TVL · P_pt`, where `P_pt` is the configured points→$ conversion (R5). This holds even when the pusher owns 100% of supply. Requiring **`k · P_pt < r_b,min`** makes faking demand unprofitable at every margin. Because emission is linear in excess utilization, there is no cheap cliff at the threshold. | Trigger manipulation, self-dealing |
| **Cap** | ≤ the lender acquisition cap per period (Q1); nothing accrues while the window is closed; nothing carries forward. | Inflation creep |
| **Rates** | Read-only on the Transmuter. Points never enter a rate. | Rate-system interference |
| **Retention metric** | At window close, record enrolled supply; at close + 30 days, a permissionless checkpoint records the fraction still there. | Paying for capital that won't stay |

What changes versus the design doc: acquisition points pay **supply present** during scarcity,
not **supply added**. That is the incentive shape of a utilization-kink rate, paid in points
outside the rate system. Newcomers still see the full scarcity yield the moment they deposit,
which is the acquisition signal. Incumbents are paid not to leave during the crunch, which
covers the same unmet demand from the other side. Per point, it costs about what the old
mechanism cost in its recycling equilibrium, but with no churn and no honest-newcomer dilution.

**OWNER:** confirm that "supply present during scarcity" replaces "supply added during the
window" as the acquisition target.

### A4. Custody: why the acquisition contract should be the entrypoint but not the custodian

Owner direction (2026-10-02): deposits go through the acquisition contract itself, with no
separate wrapper. Agreed for the **entry path**. Under A3' it must **not** take custody, for
three reasons:

1. **New-entrant exclusion bypass.** `seniorJoinedAtEpoch` is set only when it is 0
   (`Transmuter.sol` `_creditTranche`, `if (seniorJoinedAtEpoch[asset][effRec] == 0)`). A pooled
   custodian joins once. Every later depositor through it would then inherit the custodian's old
   join epoch and claim senior refill for haircuts that predate them
   (BAD_DEBT_WATERFALL §5.3 exclusion defeated).
2. **Per-user semantics collapse onto one address.** These features are all keyed by the
   Transmuter-level user, so with a custodian they would key on the contract:
   - lender revenue points (`awardLenderRevenue(user, …)`)
   - fee sacrifice
   - affiliates
   - exit intents

   R2/R3 keep all of them per user.
3. **Incumbents would have to exit to enroll.** That is a recycle, which forfeits under A3'.

**Design.** The acquisition contract is a **router + observer**:
- **Deposit:** `deposit(...)` pulls funds and calls `Transmuter.enterVault(recipient = user, …)`.
  The user owns the shares, so all per-user semantics are preserved.
- **Incumbents:** `enroll()` registers an existing position with no exit.
- **Tracking:** the Transmuter fires one best-effort `onLpBalanceChange(user)` hook (try/catch,
  as with the PointsSystem hooks) at **every** writer of a user's stake. By N14 that includes
  increases as well as decreases:
  - `enterVault` (`_creditTranche`)
  - `exitVault`
  - `drawForLiquidation`
  - `repayUserDebt`
  - `transferDepositOwnership` (both sides)
  - `requestTrancheUpdate` (both legs)
- **Size:** the hook's bytes must be measured against the Transmuter's −479 B from A1.

**Pre-existing hole to close first.** `transferDepositOwnership` moves shares but **not**
`userPrincipalBase`. Only `enterVault`, `exitVault`, `drawForLiquidation` and `repayUserDebt`
write it. Any per-user CDT-value base used for accrual must therefore come from share value, or
the transfer must move the base. Otherwise the sender keeps accruing on capital it gave away.

### A5. Cost bound — uses the R8 conversion

`k · c_e · P < r_b,min`. Under §1b the conversion targets `c_e·P ≈ m`, so this is
**`k · m < r_b,min`**: the per-$-of-excess-utilization emission, valued at the target margin,
stays below the minimum borrow rate. Still open: `k`, `OPEN`/`CLOSE`, `MIN_WINDOW`, the TWAP
window and `r_b,min`.

### A6. Undeployed-debt rate step-up (R7)

**Where it slots in.** `Cdp._accruePosition` STEP 1b already charges interest only on the
**uncovered** (undeployed) fraction of debt. It uses `min(coverage now, coverage at the last
accrual)`, so a mid-window deposit can't retro-zero-rate (CS-1, `docs/CARRY-SPINE-DESIGN.md` §2).
The step-up is a surcharge on that same uncovered base. Deployed carry debt is untouched.

**Mechanism (O(1) per accrual):**
- `LenderAcquisition` owns a stepped surcharge `bump`:
  - While a window is open it rises by `BUMP_STEP` every `BUMP_INTERVAL`, up to `BUMP_MAX`.
  - After the window closes it decays at `BUMP_DECAY` per interval.
- It also keeps a cumulative index `bumpIndex = ∫ bump dt`.
- The Cdp stores `bumpIndexAtLastAccrual` per position and charges
  `uncoveredDebt · (bumpIndex_now − bumpIndex_last)` at accrual.

  Because the surcharge is computed at accrual, it reaches **existing** variable-rate segments
  too, not only new borrows. That is what pushes idle debt to repay or deploy. Segment rates stay
  as they are.
- The surcharge is interest, so it flows through the normal interest-revenue path to lenders.
  Real yield therefore rises with the scarcity. Points stay outside the rate, as the design says.

**Parameters (OWNER):**
- `BUMP_STEP`, `BUMP_INTERVAL`, `BUMP_DECAY`.
- `BUMP_MAX`. The deleted organ used a 9% base cap, rising to 100% at ≥ 10M TVL and > 90%
  utilization.
- Whether the step-up shares the A3' trigger (recommended: one window, one TWAP).

**Cost:**
- Cdp is 57,070 B runtime, ~32 KB over EIP-170. The hook is one view read plus one stored index
  per position.
- `CAPITAL_LOSS_SURFACE` row for `BUMP_MAX` (borrower-cost exposure; CAP + TL).
- Recorded as the reversal of the HP-22 bump retirement, for undeployed debt only (SOLIDITY_PORT_GUIDE
  adjudication note + SPEC_MAP `TRP.port` row).

## 5. Lender revenue points — RESOLVED by R1–R3 (2026-10-02)

*(The 2026-10-02 draft proposed dropping lender-revenue points. Superseded.)*

| Feeder | Outcome |
|---|---|
| LtvDisco depositor revenue (`awardLenderRevenue` from LtvDisco) | **Moves to the curator buckets** (R1). Same call site, new bucket. |
| Transmuter tranche appreciation (`awardLenderRevenue` from the Transmuter) | **Kept**, Lender bucket (R2). |
| Lender-class affiliate legs (Transmuter, LtvDisco) | **Kept** (R3). The LtvDisco affiliate leg rides in the class of the activity, so it becomes curator-class with R1. Confirm with Q2. |
| Borrower-class affiliate leg (Cdp) | Kept, Borrower bucket. Not touched by this plan. |
| Fee sacrifice | **Kept** (R2). Its `(1+r)` multiplier applies to whichever bucket the fee lands in. |

Acquisition points are an additional Lender-side stream on top of revenue
points. The budget split between the two is Q1.

## 6. Spec, verification and docs obligations

| Artifact | Action |
|---|---|
| `specs/quint/shared/points_system.qnt` | Amend: bucket budgets, tenure weight, tranche ledger, slash-mirror action. New invariants: `inv_bucket_claimed_le_budget`, `inv_tranche_released_le_vested`, `inv_mirror_le_min_sU_S`, `inv_tenure_weight_bounds` (1.2 ≤ w ≤ 2.0). |
| `specs/quint/organs/lender_acquisition.qnt` (new) | Window open/close hysteresis, baseline, eligible = min(wrapper, net-new), cap, per-deposit release/forfeit. |
| Lean | `w(t)` monotone and bounded. The pro-rata sum is ≤ budget (reuse the existing class-budget lemma if present). |
| `contracts/invariants/PointsSystemInvariants.sol` + new `LenderAcquisitionInvariants.sol` | Mirror the Quint invariants. Foundry handlers for both. |
| `specs/SPEC_MAP.md` | New `TRP.port.*` rows. Points v2 and LenderAcquisition are PORT-ONLY. Deprecate the `AQ.*` rows. |
| `specs/README.md` | `Amendment N` entry. |
| `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` | Entries: forfeited acquisition points never mint; slash mirror is MBRN-only, fired from the Disco slash (R4); unvested points are not tokens; direct Transmuter depositors earn no acquisition points. |
| `scripts/selector-conformance.json` | Classify the new interfaces (`awardCuratorRevenue`, `reportCuratorLoss` 3-arg, `addTranche`, Transmuter `utilizationInfo`). |
| `specs/verbose/03-auxiliary-economic.md` | Via **sync-verbose-specs**. |
| `docs/CURATOR-INCENTIVE-ALIGNMENT.md` | Mark L2/L3 (and the L1 multiplier, if dropped) superseded by this plan, with the date. |
| Deploy | `DeployFullSystem`: deploy the ledger and LenderAcquisition + wrapper; grant both MINTER_ROLE; wire PointsSystem→ledger; extend `_assertConformance`. |

Tests to add, with balance-delta asserts, not events:
- Tranche linear release at t = 0, 1y, 4y, 5y
- Tenure ramp at each year boundary, and reset after a gap
- Slash mirror against `min(s·U, S)` at both arms
- Cross-contract ≤ 400K/period fuzz
- Acquisition:
  - JIT deposit/withdraw inside 7d → 0 minted
  - Recycle-into-window → 0 eligible
  - Flapping util → no reopen before `MIN_WINDOW`
  - Self-dealing borrow-to-trigger: emission < interest paid at the ruled price bound
  - Staggered release

## 7. Sequencing

| # | Step | Blocks on |
|---|---|---|
| 0 | Owner rulings: §3 C2 (L1/L3/sacrifice fate), §5 (lender revenue, Disco stakers, sacrifice), §4 A2 (pool), §4 A5 (price bound), §3 C5 (slash units) | — |
| 1 | A1 deletions (Acquisition organ, Transmuter/LtvDisco acquisition branches) + `forge build --sizes` before/after | none, can start now |
| 2 | Quint amendments for points v2 + lender_acquisition, with invariants | 0 |
| 3 | PointsSystem v2: buckets, `awardCuratorRevenue`, tenure, `awardLenderRevenue` → no-op | 0, 2 |
| 4 | CuratorVestingLedger + slash mirror; rewire vault loss bridge callers | 3 |
| 5 | LenderAcquisition + AcquisitionVault (reusing TrancheVault share math) | 0, 1, 2 |
| 6 | Invariant harnesses, kill tests, mutation pass on the three contracts | 3–5 |
| 7 | Deploy script + conformance gate + docs/KNOWN-BY-DESIGN/SPEC_MAP | 3–5 |
| 8 | Follow-up size pass: delete orphaned Lender-class call sites and sacrifice plumbing per the §5 rulings | 0, 7 |

**The single most important open decision (post-R1–R6):** Q1, the lender budget split. It is the last number PointsSystem v2's bucket table needs. Q2 is next: it defines the vault-curator feeder.

## Open decisions from the source doc → where they land

| Source-doc decision | Plan location | Default assumed |
|---|---|---|
| Vesting shape | C4 | Linear 4y per tranche |
| Tenure measurement / gap | C3 | Continuous from first curation; reset after 3 idle epochs (placeholder) |
| Tenure ramp | C3 | Step per year as tabled |
| Revenue curated scale | C2 | Gross realized vault revenue, CDT-value units |
| Slash mirror when U small | C5 | Moot under `min(s·U, S)` |
| Acquisition trigger/hysteresis/TWAP | A3 | `OWNER_TBD_` constants, no values assumed |
| Acquisition delay | A3 | 7 days, per deposit |
| Borrower 50K sufficiency | C1 | 50K constant; borrower flow logic unchanged |
