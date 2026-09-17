# Lite bucket CDP — design memo (for owner ruling; nothing here is built)

Date 2026-09-17. Branch `proposal/liquidation-gas-behavioral`. Companion to `GAS_DECISIONS.md` (rows G3/G5, D16/D17).

## 1. The problem, restated with the owner's constraints

Owner direction (2026-09-17): keep the pure Euler %-of-debt fee (`f = L/M − 1`); no keeper stipend, no static
keeper buffer; keep the 8h delay / 4% window (so the two-transaction keeper flow stays); get minimum debt and
capital cost as low as possible so people can try the protocol; probably a separate, simpler position contract.

Consequence of a pure % fee: a keeper is paid `fee% × repaid debt`, so a liquidation is worth doing only when the
*unit being liquidated* is large. Measured path cost is 600–760k gas (≈ $3–4 at 1.5 gwei, ≈ $110–140 at 50 gwei,
ETH ≈ $3,600). At the band breach the fee is ≈ 4% and a partial liquidation repays roughly a third of the debt, so
even if the keeper received the WHOLE fee (it does not — LiqQueue bidders take the tier premium out of the same
discount, and the caller fee is capped) it would earn ≈ 1.3% of the unit's debt. The table is therefore a LOWER
bound on the unit size; the exact keeper share needs to be read off the engine before calibrating:

| basefee | unit debt needed for a keeper to break even (lower bound) |
|---|---|
| 1.5 gwei | ≈ $250–300 |
| 50 gwei | ≈ $8–10k |
| 450 gwei (2025-10-10 peak) | ≈ $75–95k |

No per-user minimum can satisfy the bottom rows. **So the liquidatable unit must not be the user.** Pool users into
buckets; the bucket is the unit the engine sees; the user's minimum becomes a rounding/UX number ($1 works).

## 2. Mechanism: a bucket is one position with a fixed liquidation price

```text
bucket b = one position { collateral C, debt D, shares S }   (single collateral asset)

join(b, c):   d = floor(c · D / C)      mint d CDT to user, shares += floor(c · S / C)
exit(b, s):   repay ceil(s · D / S),    withdraw floor(s · C / S)
liquidate(b): engine partial-liquidates the ONE position to borrowable LTV → C↓ D↓, S unchanged
```

* Joins and exits are pro-rata, so they never change the bucket's `D/C`. The bucket's **liquidation price
  `D / (C · maxLTV)` is therefore invariant** under joins, exits and price moves; it only creeps up with interest and
  drops after a liquidation. Users pick a liquidation price ("liquidate me at $2,400"), which the UI can also show
  as today's LTV.
* A liquidation deleverages everyone pro-rata with **zero per-user writes** — share accounting absorbs it.
* One timer arm covers every user in the bucket (engine timers are keyed `(owner, positionId)`,
  `contracts/LiquidationEngine.sol:2608`), so the two-tx keeper flow is amortised across the pool.
* **Spam bound (answers the uncapped-bad-debt concern):** new buckets may be created only on a coarse
  liquidation-price grid (e.g. 5–10% steps, one live bucket per tick). An attacker can no longer create N
  unliquidatable units — the number of units is bounded by `assets × ticks`, not by the attacker.
* Stablecoin ruling composes for free: a bucket is single-collateral, so stable buckets skip the delay and volatile
  buckets keep it, with no mixing possible.

What users give up (the "fewer knobs"): no individual top-up or individual LTV (move buckets instead — exit + join,
or a `move` helper), no multi-collateral, no deployment venues, shared fate inside the bucket.

## 3. Architecture: A (vault on Cdp) vs B (separate minimal position contract)

Coupling facts (verified at the cited lines):

* `Debt.cdpContract` is `immutable`, single address, sole caller of mint/burn/accrual (`contracts/Debt.sol:127,217`).
* `LiquidationEngine` reaches the position contract only through interfaces, but each is a single one-shot slot
  (`positionView`, `badDebtSink`, `feeExtractor`; `initialize` at `:773`); timers live in the engine.
* `LiqQueue.positionsContract` is a single address and is wired to the **engine**, not Cdp
  (`script/DeployFullSystem.s.sol:662`); escrow and LqProfileRegistry know only the queue.
* Supply caps and the open-time `debtMinimum` live **inside Cdp** (`contracts/Cdp.sol:344,432`), not in Collateral.
* No existing "many users → one Cdp position" wrapper exists in the repo.

```text
A — BucketVault on top of Cdp                  B — LiteCdp beside Cdp
users → BucketVault ──owner of──▶ Cdp pos      users → LiteCdp (2-slot bucket, shares)
                         │                                │ implements ILiquidationPositionView,
                 Debt / Engine / LiqQueue                 │ ICdpBadDebtSink, ICollateralFeeExtractor
                 (UNCHANGED)                     Engine#2 (same bytecode, new instance) ──▶ LiqQueue (2nd caller)
                                                 Debt (2nd authorised minter)
```

| | A: vault on Cdp | B: separate LiteCdp |
|---|---|---|
| Core contracts touched | none | `Debt` (second minter), `LiqQueue` (second liquidate caller); second engine **instance**, no engine code change |
| Liquidation gas | unchanged (Cdp's ≈178k self gas stays) | est. −130–150k (two-slot position, no venues/multi-collateral) → smaller viable bucket |
| User join/exit gas | full Cdp deposit + borrow through a wrapper (unmeasured; likely 300–500k) | est. 120–180k (one bucket slot pair + share mint + CDT mint) |
| Caps / debt ceiling | shared automatically (Cdp's counters) | global CDT debt cap shared via Debt; per-asset supply cap must be re-implemented or moved to a shared place |
| Bad-debt waterfall | inherited | must implement `recordPendingBadDebt` and the fee-extractor surface and be wired into the cascade |
| New audit surface | one wrapper contract | one position contract + two auth changes in audited contracts |

**Recommendation.** Pooling — not the contract split — is what removes the minimum-debt floor, and A delivers
pooling with zero changes to audited core. But once pooled, the binding cost for a "$20 to try it" user is **their
own join/exit gas**, and only B lowers that (and lowers the viable bucket size). So: **measure A's join/exit gas
first** (one new gas scenario, cheap). If a join is ≲ 250k, ship A. If it is 400k+, build B with the minimal
surgery above (second engine instance rather than a dispatch registry inside the engine). Either way the share
math, grid and bucket rules below are identical, so A is not throwaway work.

## 4. Decisions needed from the owner (all behaviour; none built)

1. **A, B, or measure-then-decide** (recommended).
2. **How a bucket reaches liquidatable size without a stipend.** A $5 first joiner makes a $5 bucket. Options:
   (a) treasury seeds each live tick with a real position of bucket-minimum size (capital, not subsidy — it keeps
   its collateral exposure); (b) "forming" buckets take collateral but allow draws only once pooled debt would be
   ≥ bucket minimum; (c) a global cap on debt held in sub-minimum buckets (bounded, explicit bad-debt exposure).
   Recommended: coarse grid + (a), with (c) as the backstop.
3. **Grid step and bucket minimum** (proposed: 5–10% price steps; minimum sized for ≈ 50 gwei, i.e. ≈ $10k with
   today's gas, less after D15/B).
4. **Shrinking buckets.** Exits are repayments and should never be blocked, but they can take a bucket below the
   keeper break-even. Accept (bounded by the grid and 2c), or let sub-minimum buckets be force-migrated?
   Note: merging two buckets with different `D/C` is *not* risk-neutral for either side, so this memo does not
   propose merging.
5. **Post-liquidation buckets** sit off-grid (their liquidation price dropped). Proposed: they stay joinable at
   their actual ratio; the grid governs only creation.
6. **Does the stipend get removed from the main engine too**, or only absent from the lite path? (Today the
   stipend and the gas-indexed chunk floor `dMin = max(liqDebtMinimum, 50 × stipend)` are engine-level,
   `contracts/LiquidationEngine.sol:430,2577`, so a lite contract inherits them unless the engine changes.)

## 5. Known hazards to design against (not yet tested — no claims)

* ERC-4626-style share inflation / donation on the first join → virtual or dead shares; rounding always against the
  actor (debt minted down, debt repaid up, collateral out down).
* Join/exit around an armed timer: joining before a liquidation only buys the joiner a penalty; exiting shrinks the
  unit the keeper was waiting for (see decision 4).
* Interest accrual raises every bucket's liquidation price slowly; the UI must show the live value.
* B only: timer keys do not include the position contract, so B must use its own engine instance (or the key must
  change); `LtvDisco.liquidationEngineContract` is a single address and its role with a second engine is unread.
* Two-repo spec impact (Quint/Rust) as with any new organ.

## 6. Proposed sequence after a ruling

1. Gas scenario: Cdp open + borrow + repay + withdraw through a minimal wrapper (decides A vs B).
2. Share-math library + invariant suite (conservation, ratio invariance under join/exit, rounding direction,
   inflation attack) — identical for A and B.
3. The chosen shell (A wrapper or B LiteCdp + auth changes), liquidation differential against a solo position of
   the same size, stress-gas bucket-minimum calibration.
