# Production findings — current `contracts/Cdp.sol` (2026-06-09)

Source: the L8 `audit-recall` **precision control** (auditing unmutated production source) surfaced
these; each was cross-checked against the Rust source-of-truth in `membrane-core`. These are about
**current code**, not seed mutants. Severity is the proposed rating; confirm before acting.

Status: **ALL IMPLEMENTED + tested (2026-06-10).** Each fix shipped with regression tests; full
suite green (Cdp 107, LiquidationEngine 46, Auction 79, PartialLiquidation 8, Cdp/LE invariants
24+29). Summary:
- **F1** — partial-liquidation parity: engine targets only the repay amount (Rust `get_repay_quantities`),
  bad debt decided post-cascade from collateral actually remaining, CDP reduces-not-zeroes the position
  (reduce collateral + LIFO debt drain, keeps it open) or closes when collateral is exhausted.
- **F2** — `withdraw` now requires ALL collateral price-safe, not just withdrawn denoms.
- **F3** — `deposit` rejects unregistered collateral (no phantom credit).
- **F4** — `deposit` credits the balance-delta received (fee-on-transfer safe).
- Plus (same session): **peg-debt Critical** (`peg_rate_segments` now drained everywhere),
  **AUC-D-01** (held proceeds sweep to RevDist on wire), **Min-2** (keeper fee routes to the real
  liquidator via 3-arg `liquidate`), and **LE-D-12** (fell out of F1's `residualDustValue`).

Original plan retained below for reference.

| ID | Title | Severity | Fix risk |
|---|---|---|---|
| F1 | `liquidate` fully closes the position regardless of what the engine seized | **Major** | High (engine ABI + cascade) |
| F2 | `withdraw` price-safety checks only withdrawn denoms, not all collateral | **Major** | Low |
| F3 | `deposit` credits collateral for unregistered denoms without pulling tokens | **Major** | Low–Med |
| F4 | `deposit` credits nominal amount, not balance delta (fee-on-transfer) | Minor | Low |

---

## F1 — `liquidate` assumes full closure; ignores partial seizure → borrower residual-collateral loss

**Location:** `contracts/Cdp.sol:1632-1696` (STEP 4.5). **Self-flagged in-code** at 1648-1651
("residual-collateral accounting, Major").

**What it does now.** After `liquidationEngine.liquidate()`, STEP 4.5 unconditionally `delete
p.rate_segments`, `delete p.collateral_assets`, decrements `creditMinted` /
`totalBorrowedAgainstAsset` / `supplyCaps[].debt_total` by the FULL pre-liquidation debt, decrements
`collateralRateAssurance` / `supplyCaps[].current` by the FULL stored asset amounts, and sets
`p.exists = false`. It never reads how much the engine actually seized or repaid.

**Source-of-truth (Rust).** `cdp/src/liquidations.rs:38-454` + `reply.rs:115-272`: liquidation is
**partial** — `get_repay_quantities` (liquidations.rs:457) computes only enough debt to restore the
position to `max_borrow_LTV`; the engine seizes only the matching collateral; `reply.rs:188-206`
reduces debt proportionally from `rate_segments`, and **the position stays open with residual
collateral + residual debt**. Full closure happens only when LTV > 100% (liquidations.rs:472-497) or
the residual debt would fall below `debt_minimum`.

**Why it's a finding.** The engine (`LiquidationEngine.sol:613`) supports partial seizure and tracks
`totalRepaid` internally (qnt:628 `add_repaid`), but the only thing it reports back to CDP is
*residual bad debt* via `recordPendingBadDebt`. So a borrower who is liquidated while still holding
recoverable equity has their **entire** residual collateral erased from CDP's books and never
returned — direct loss of borrower funds, and a parity divergence (port collapsed partial+full
liquidation into always-full).

**Proposed fix (high-touch — stage carefully):**
1. **Surface the seizure result from the engine.** Extend the engine→CDP feedback so the engine
   reports, per liquidation: the per-asset collateral actually seized and the total debt actually
   repaid. Two viable shapes:
   - (a) a new callback `ICdp.recordLiquidationResult(positionId, SeizedAsset[] seized, uint256 repaid)`
     the engine invokes alongside `recordPendingBadDebt` (the engine already computes both); or
   - (b) have the engine write the result into `repayPropagation` (already a CDP storage struct with a
     `totalRepaid` field, currently initialized to 0 and never updated) plus a per-asset seized map,
     which CDP reads after the call returns.
2. **Reduce, don't zero, in STEP 4.5.** Replace the delete-all with: reduce each collateral asset by
   its seized amount (splice only fully-drained entries), reduce debt by `repaid` proportionally
   across `rate_segments` (mirror `reply.rs:188-206` and the existing `repay` LIFO drain), and
   decrement the ledgers by the ACTUAL seized/repaid amounts.
3. **Close only on the Rust conditions.** Set `p.exists = false` / delete only when the post-seizure
   position is fully consumed: residual collateral == 0, OR residual debt < `debtMinimum`, OR it was
   fully insolvent (LTV > 100%). Otherwise leave it open.
4. **Preserve replay protection differently.** Today closure is what prevents re-liquidation. For a
   partially-liquidated open position, the guard becomes: it's only liquidatable again if still
   insolvent (the normal `liquidate` solvency gate already enforces this). Add a test that a
   just-partially-liquidated, now-solvent position reverts on immediate re-liquidate.

**Verification:** L6 differential replay against Rust liquidation traces (partial + full + dust-floor
+ >100% paths). This coordinates with the existing `Min-2` remediation TODO at 1622-1623.

---

## F2 — `withdraw` enforces price-safety only on withdrawn denoms

**Location:** `contracts/Cdp.sol:962` (STEP 1 gates only `funds[i].denom`) vs the post-withdraw
solvency check at `1017` using `_resolvePrices(p)` (reads ALL collateral via `oracle.getPrice` with
**no** `isPriceSafe` gate — `_resolvePrices` at 2640-2653).

**Source-of-truth (Rust).** `positions.rs:413-420` runs `check_assets_not_frozen` over the **entire**
`collateral_assets`; `query_prices` (query.rs:521-609) enforces `oracle_time_limit` for all assets.
`increaseDebt` (1610-1612) and `liquidate` (STEP 3) already loop the full collateral set — `withdraw`
is the asymmetric one.

**Why it's a finding.** If a *non-withdrawn* collateral asset has an unsafe-but-still-returned price
(stale / circuit-breaker-worthy), the final solvency check uses it unguarded, so a withdrawal can be
approved on prices the protocol elsewhere considers unsafe.

**Proposed fix (low-risk):** before STEP 5, loop ALL `p.collateral_assets` and call
`_requirePriceSafe(asset_denom)` (identical to the `increaseDebt`/`liquidate` loops). Keep the
existing per-withdrawn-denom gate in STEP 1 (it also enforces the onboarding-window lock). Add a test:
withdraw reverts when an untouched collateral asset is price-unsafe.

---

## F3 — `deposit` credits unregistered denoms without pulling tokens (phantom collateral)

**Location:** `contracts/Cdp.sol:884` — `Tokenfactory.pull` runs only `if (assetToken[denom] != 0)`;
otherwise the transfer is skipped but `collateral_assets`, `collateralRateAssurance`, and
`supplyCaps[].current` are still credited (884-923). Deposit is permissionless.

**Source-of-truth (Rust).** `risk_engine.rs:15-40` (`assert_basket_assets`) rejects any asset not in
the basket's configured `collateral_types` with `InvalidCollateral`. There is **no** credit-without-
transfer path; `setAssetToken` is separate owner-only config.

**Why it's a finding.** The port added an "accounting-only / bootstrap" liberty (per the in-code
comment) that the source-of-truth does not have. In the window before a collateral's ERC20 is
registered, anyone can deposit a phantom balance and (if LTV reads non-zero) borrow against it.

**Proposed fix (low–med risk):** require a registered token for every deposited denom —
`IERC20 token = assetToken[f.denom]; if (address(token) == address(0)) revert UnregisteredCollateral(f.denom);`
— matching Rust's `InvalidCollateral`. **Before changing:** confirm no deploy/bootstrap script relies
on the accounting-only path; if a genuine bootstrap need exists, gate it behind an explicit owner-only
allowlist rather than silent permissionless credit.

---

## F4 — `deposit` credits nominal amount, not received balance (fee-on-transfer)

**Location:** `contracts/Cdp.sol:890` (`Tokenfactory.pull` → `safeTransferFrom`) then 913/918 credit
`f.amount` with no pre/post balance delta.

**Why it's a finding (Minor).** A fee-on-transfer ERC20 delivers less than `f.amount`; the position is
over-credited vs. what the vault holds → accounting drift. Gated by governance onboarding of
collateral, so low likelihood, but the mechanism is real and the fix is cheap.

**Proposed fix (low-risk):** measure `received = token.balanceOf(address(this))` after minus before the
pull, and credit `received` (not `f.amount`) to `collateral_assets` / `collateralRateAssurance` /
`supplyCaps`. Document as defense-in-depth for the onboarding policy.

---

## Suggested sequencing

1. **F2 + F4 first** — small, local, low-risk; land with unit tests.
2. **F3** — small change, but gated on confirming no bootstrap flow depends on the accounting-only path.
3. **F1 last** — design the engine→CDP seizure-result feedback, then the reduce-don't-zero rewrite,
   gated on L6 differential parity with Rust liquidation traces. Highest value (real fund loss) and
   highest risk; do not rush it into the F2/F4 PR.
