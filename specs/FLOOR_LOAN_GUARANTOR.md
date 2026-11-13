# Floor-loan guarantor invariants (FG-1 … FG-11)

**Status:** PRE-CODE invariant register. No floor-loan or guarantor code exists in
any `triccs/membrane-solidity` branch as of 2026-11-09 (all 95 remote branch trees
searched for `floor|guarant` paths; the only hits are unrelated: the LE debt floor,
the vault reward-sale floor and a 2026-10-19 Transmuter research memo). The build
design lives in `triccs/membrane-board` `design/FLOOR_LOAN_DESIGN.md` (v2) and its
re-check `knowledge/evidence/q42-floor-loan-v2-recheck-2026-11-06.md`.

**Owner instruction (2026-11-09, board Q58):** "Set the Guarantor rules in the
contracts somewhere so that future agents double check them as if they are
invariants."

**What this file is.** The canonical list of guarantor rules, each with a stable
ID and a check note. The executable predicates are in
`contracts/invariants/FloorGuarantorInvariants.sol` (pure library) and are
exercised in both directions by `test/invariants/FloorGuarantorInvariants.t.sol`.

**Who must read it.**

| When | Obligation |
|---|---|
| Before writing any floor-loan, guarantor, bucket, auction or floor-reserve code | Read every FG rule. Map each rule to the function that enforces it. |
| When the floor module lands | Call the matching `FloorGuarantorInvariants.inv_*` predicate at the tail of each state-changing function, or from a Foundry `invariant_*` handler. Append `FG_*` entries to `InvariantId` in `contracts/invariants/Invariants.sol` (append-only, never re-order). |
| Every audit or review pass that touches floor code | Check each FG rule as a hard invariant. A violation is a finding, not a design choice. |
| A design change that would break an FG rule | Stop. It needs a new dated owner ruling, recorded here and on the board, before any code. |

IDs are stable. Deprecate with `[deprecated]`; never reuse or renumber.

## Rules

| ID | Rule | Source (dated) | Predicate | Check note |
|---|---|---|---|---|
| **FG-1** | **Opt-in only.** No stake carries floor risk (layers 2–4 below) unless its owner opted in to that layer for that bucket. Tranche lenders who did not opt in carry only layer 5. | Owner ruling 2 (2026-11-06), board Q42; design §2, §8 | `inv_coverage_requires_opt_in` | Every write that assigns coverage to a stake must read an opt-in record written by the stake owner. Test: a stake with no opt-in can never be filled or charged a layer-2–4 loss. |
| **FG-2** | **Market-set premium per bucket.** A bucket's premium is the clearing price of that bucket's live guarantor auction for the current roll. It is re-rated at every rollover. Every filled guarantor receives, and every filled borrower pays, that one clearing price. | Owner direction 2026-11-01 (queue and auction per bucket), board Q42; board Q55 result 2026-11-09 | `inv_premium_is_current_clearing_price` | The premium is written only by the clearing function. A rollover re-runs clearing. No premium carries from a prior roll. |
| **FG-3** | **No formula pricing.** No hard-coded volatility, price or option formula may set a premium, a minimum premium or an auction reserve price. A volatility input (R3T σ) may bound risk limits only: the per-bid multiple, the fill brake and the floor-reserve target. | Board Q55 result 2026-11-09 (formula within ±25 % of the Deribit put on 15–18 % of held-out days; formula reserve blocks 3–100 % of fills); design §7 | STRUCTURAL (no runtime predicate) | Review gate: grep the module for every σ, price and oracle read. Each must feed a limit, never a price. A `require(premium >= f(σ))` is a violation. |
| **FG-4** | **Standing matches use live quotes.** Between auctions a borrower fills only against a live guarantor quote that the guarantor can still revise or cancel. A reused (stale) clearing price is not a quote. | Board Q55 result 2026-11-09 (reused monthly clearing price within ±25 % on only 37–44 % of days). Supersedes design §4.4 "standing clearing price". | `inv_standing_fill_against_live_quote` | The standing-fill path reads a quote record, not the last clearing price. The quote is unexpired, uncancelled and revisable, and the fill price equals the quote price. |
| **FG-5** | **Stake lock.** Stake that backs a bucket (first-loss or second-loss) cannot leave until every bucket it backs settles. Leave means withdraw, transfer, exit the tranche or switch layer. | Owner ruling 2026-11-06 (later), board Q42; design §8 | `inv_stake_lock` | `withdrawable + lockedForOpenBuckets <= stake`. The floor module enforces it itself, because Transmuter senior exits need no intent. |
| **FG-6** | **Premium conservation and split.** Each premium splits into the floor reserve slice, the first-loss share and the second-loss share. The parts sum exactly to the premium. The layer split is set by opt-in, like the revenue split (about 80/20 first/second-loss). The reserve is a slice of premiums (design: 10 % until a σ-scaled target). | Owner direction 2026-11-01 (later), board Q42; design §6 | `inv_premium_split_conserves` | No wei is created or lost in the split. The split ratio is not a hard-coded constant: yield settles it. |
| **FG-7** | **Loss order.** A bucket shortfall is paid in this order: (1) the bucket's escrowed premium, (2) the floor reserve, (3) first-loss stake, (4) second-loss stake, (5) the asset's Transmuter junior tranche, then its senior tranche. A layer pays only after every earlier layer is exhausted for that bucket. Disco and MBRN never pay a floor loss. | Owner direction 2026-11-01; owner ruling 3 (2026-11-06); design v2 §6 (reserve before first-loss, review M5) | `inv_floor_loss_waterfall` | Settlement records the amount each layer paid and what it had available. Disco and MBRN balances do not change in any floor settlement. |
| **FG-8** | **No unbacked bad debt.** Every floor shortfall is fully allocated to layers 1–5. The unallocated residual is zero. A floor shortfall never goes through `recordPendingBadDebt` (that path charges Disco first). Origination limits (bucket cap, first-loss minimum, recall reserve) must keep layers 1–5 able to cover the worst case. | Owner direction 2026-11-01 and ruling 2026-11-06 (walked collateral residual to the floor stack, not `recordPendingBadDebt`); owner instruction 2026-11-09 | `inv_floor_loss_waterfall` (sum check) | Settlement asserts `sum(layer payments) == shortfall`. Over-allocation (charging layers more than the loss) is also a violation. |
| **FG-9** | **Borrower rate fully fixed.** The borrower pays the all-in rate F fixed at fill for the whole term. A change in the floating rate A never changes the borrower's payment. The revenue split receives A. Guarantors receive F − A, and pay A − F when A is above F. | Owner direction 2026-11-01 (option B), board Q42; design §5 | `inv_borrower_rate_fixed`, `inv_rate_gap_on_guarantors` | The gap-account cap (design §5, review H7) limits what the revenue split receives above the funded cap. It never moves cost to the borrower. |
| **FG-10** | **Launch terms.** BTC: LTV at origination ≤ 45 %, term ≤ 6 months. ETH: LTV ≤ 40 %, term ≤ 3 months. Maturities are monthly buckets. Only BTC and ETH. | Owner, design §3 (Q42); confirmed by owner instruction 2026-11-09 | `inv_launch_terms` | Any change needs a new owner ruling. Terms are counted in whole maturity months. |
| **FG-11** | **Walked collateral is sold, not held.** Walked collateral is sold through the LiquidationEngine and LiqQueue. Guarantors receive stables and never hold BTC or ETH. | Owner ruling 2026-11-06 (walk settlement, final) | STRUCTURAL | The settlement path calls the LiquidationEngine. No guarantor claim is denominated in the collateral asset. |

## Interaction with other rules

- **Volatility input.** Owner ruling 1 (2026-11-06) selects the R3T lazy hourly EWMA as the
  volatility input. FG-3 limits where that input may be used. Both hold.
- **Design §4.4 vs FG-4.** Design v2 lets a borrower fill "at the standing clearing price".
  Q55 (2026-11-09) is newer and measured that rule. FG-4 governs. Re-confirm with the owner
  if a builder wants the old rule.
- **Smoothing and floating index.** The floating rate A (FG-9) reads the Cdp adaptive rate.
  Its smoothing constant is still under owner design (board Q53, Q58). FG-9 holds for any value.

## FG-9 and the owner ruling of 2026-11-13 (reported conflict, board Q85 and Q81)

FG-9 above says guarantors "pay A − F when A is above F", from the owner direction of
2026-11-01 (option B). The owner ruled on 2026-11-13: "guarantors don't pay the difference…
if fixed is ever under floating, it all goes to the normal revenue distributor; if it's ever
over, the excess goes to the guarantors." The newer ruling governs.

- **What is built (board Q85, `docs/Q85-FLOATING-DEBT-DESIGN.md` §5).** The Cdp fixed-rate
  hook follows the 2026-11-13 ruling. The borrower's interest is the fixed rate only (FG-9,
  first two sentences hold). On a cash interest payment the fixed-over-floating excess goes to
  the fixed-rate module and the rest goes to the normal revenue distributor. Guarantors are
  never charged.
- **What this changes in FG-9.** "The revenue split receives A" holds only while F is at or
  above A. When A is above F the revenue split receives F. The shortfall per position is
  readable on-chain: `Cdp.fixedRateGapOf` → `max(floatingAccrued − fixedAccrued, 0)`.
- **What is not decided.** Who carries that shortfall is open (board Q81). The predicate
  `inv_rate_gap_on_guarantors` and its test still encode the 2026-11-01 rule. They are NOT
  changed here, because their final form depends on Q81. The design §5 gap account and
  "the lender leg is capped at the funded amount" are superseded in the same way.
- **Stress surcharge.** A fixed-rate borrower pays no liquidity-stress surcharge (Q85
  decision D4, from "the borrower pays the all-in rate F").

## Sources

- Board (`triccs/membrane-board`): Q42 (2026-11-01 task, owner directions and the
  2026-11-06 rulings), Q55 (2026-11-09 result), Q58 (2026-11-09 owner instruction).
- `triccs/membrane-board` `design/FLOOR_LOAN_DESIGN.md` §2–§10; `knowledge/q55-floor-premium.md`;
  `knowledge/borrower-10x-product-map.md`.
