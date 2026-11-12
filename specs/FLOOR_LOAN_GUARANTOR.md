# Floor loan and guarantor rules (FG-1 … FG-15)

**Status:** PRE-CODE rule register, revision 2 (2026-11-12, board Q75). No floor-loan or
guarantor code exists in any `triccs/membrane-solidity` branch. Revision 1 (2026-11-09,
board Q58) held FG-1 … FG-11. Revision 2 applies the owner rulings of 2026-11-09 to
2026-11-12 and the research results Q63, Q69, Q71, Q73 and Q75, and adds FG-12 … FG-15.

**Owner instruction (2026-11-09, board Q58):** "Set the Guarantor rules in the
contracts somewhere so that future agents double check them as if they are
invariants."

**What this file is.** The one canonical list of the rules for the two modules: the
fixed-rate floor loan and the guarantor market that covers it. Each rule has a stable
ID, its source and its evidence class. The executable predicates are in
`contracts/invariants/FloorGuarantorInvariants.sol` (pure library). They are exercised
in both directions by `test/invariants/FloorGuarantorInvariants.t.sol`.

**Precedence.** Where this file and `triccs/membrane-board` `design/FLOOR_LOAN_DESIGN.md`
(v2) disagree, this file wins: it is newer and carries the later owner rulings. The
design file remains the source for app requirements and for the re-check fixes F1–F15.

**Who must read it.**

| When | Obligation |
|---|---|
| Before writing any floor-loan, guarantor, bucket, auction, quote or vault code | Read every FG rule. Map each rule to the function that enforces it. |
| When a module lands | Call the matching `FloorGuarantorInvariants.inv_*` predicate at the tail of each state-changing function, or from a Foundry `invariant_*` handler. Append `FG_*` entries to `InvariantId` in `contracts/invariants/Invariants.sol` (append-only). |
| Every audit or review pass that touches floor code | Check each FG rule as a hard invariant. A violation is a finding. |
| A design change that would break an FG rule | Stop. It needs a new dated owner ruling, recorded here and on the board, before any code. |

IDs are stable. Deprecate with `[deprecated]`. Never reuse or renumber.

## Evidence classes

| Mark | Meaning |
|---|---|
| **[owner]** | A dated owner ruling or direction. |
| **[registered]** | A research result scored against pass lines that were fixed before the run. |
| **[post-hoc]** | A research result chosen or measured after held-out data was seen, or not scored by a registered line. Treat it as a lead. |
| **[construction]** | True by the rule text and arithmetic. No model is needed. |
| **[PENDING Dn]** | The text is the builder default. Owner decision Dn in "Open decisions" can change it. |

## Terms

| Term | Meaning |
|---|---|
| Floor loan | A fixed-rate, fixed-term CDT loan against BTC or ETH with no price liquidation during the term. |
| Asset | The collateral denom of the loan (BTC or ETH). It is also the key of the Transmuter tranches that hold the stake (`specs/BAD_DEBT_WATERFALL.md`, "the `asset` key is a COLLATERAL denom"). |
| Seat | The tranche a stake sits in: junior or senior. |
| Stake | Transmuter tranche shares of the asset, at their current value: `shares × total_staked / vault_token_supply`. Stake stays in the tranche. It earns the tranche's revenue and takes the asset's ordinary bad debt. |
| Ordinary bad debt | Bad debt of variable loans, absorbed by the cascade in `specs/BAD_DEBT_WATERFALL.md` (reserve, Disco, junior, senior). |
| Guarantor | A tranche depositor, a person or a contract, who opted in to sell floor cover. |
| Backer | A tranche depositor who opted in to back one named guarantor, up to an amount it commits. |
| Guarantor vault | A guarantor contract that sells cover with its depositors' stake under a curator (FG-15). |
| Delegate | An address a guarantor lets post or cancel its quotes inside bounds the guarantor set (FG-12). |
| Bucket | Loans keyed by (asset, LTV band, maturity month). |
| Book | The unit that settles together. An auction book is all cover sold in one auction clearing of one bucket. A standing book is one standing fill. |
| Seller | A guarantor that sold cover in a book. In an auction book every filled guarantor is a seller, pro rata to cover sold. In a standing book the quoting guarantor is the only seller. |
| Escrow | The premium of a book, held in CDT by the floor module until the book settles. A tranche slash cannot touch it. |
| Maximum shortfall | `debt × (1 + F × T)`: what a loan can owe at maturity when its collateral is worth nothing. F is the fixed all-in rate and T the term in years. |
| Cover lock | For each loan, value equal to its maximum shortfall, made of escrow, the seller's own stake and its backers' stake. A lock stops the stake from leaving. It does not exempt the stake from any loss. |
| Floor shortfall | What a matured loan still owes after its collateral was sold (FG-11). |
| Floor deficit | The part of a floor shortfall that the sellers' escrow, stake and backers cannot pay because ordinary bad debt reduced that stake after the fill. |

## Rules

| ID | Rule | Source and evidence | Predicate |
|---|---|---|---|
| **FG-1** | **Opt-in only.** No stake pays a floor loss unless its owner opted in for it: as a guarantor for the cover it sold, as a backer of the named guarantor that sold it, or as a depositor of the guarantor vault that sold it. A tranche depositor with no such record pays no floor loss, in any state. | **[owner]** ruling 2 (2026-11-06), board Q42. **[owner]** ruling 2026-11-12 16:57 (the backing rule covers all leveraged coverage). Revision 2 removes "tranche lenders who did not opt in carry layer 5": it changes owner ruling 3 of 2026-11-06. | `inv_coverage_requires_opt_in`, `inv_floor_loss_waterfall` (`paidNonOpted == 0`) |
| **FG-2** | **Market-set premium per bucket.** A bucket's auction premium is the clearing price of that bucket's guarantor auction for the current roll. It is re-rated at every rollover. Every guarantor filled in the auction receives, and every borrower filled in it pays, that one price. | **[owner]** direction 2026-11-01 (queue and auction per bucket), board Q42. **[registered]** board Q55 (2026-11-09). | `inv_premium_is_current_clearing_price` |
| **FG-3** | **No formula pricing.** No volatility, price or option formula sets a premium, a minimum premium, an auction reserve, a backing fee or a curator fee. The protocol names no reference price and ranks no guarantor by price. | **[registered]** board Q55 (a formula was within ±25 % of the Deribit put on 15–18 % of held-out days). **[owner]** frame 2026-11-12 13:10 (every price needs a supply side, a demand side and a discovery mechanism). | STRUCTURAL (review gate) |
| **FG-4** | **Standing fills use live quotes.** Between auctions a borrower fills only against a quote that its guarantor posted and can still revise or cancel, at that quote's price. The protocol carries no price forward: a past clearing price is never a quote. The protocol sets no quote lifetime, no fill cap and no minimum premium. Each is a setting the guarantor may choose (FG-12). | **[owner]** ruling 2026-11-12 (Q64–Q69 entry): "FG-4 stays." **[registered]** board Q63 (no carried-price toggle is safe; bots take 80–100 % of carried volume). **[owner]** frame 13:10 and ruling 15:58 (no limits where only the chooser is at risk). The protocol limits proposed in Q69 (`MAX_QUOTE_LIFETIME`, a daily fill cap) are NOT adopted: under FG-14 a stale quote can only cost people who opted in. | `inv_standing_fill_against_live_quote` |
| **FG-5** | **Stake lock, and no fence.** Stake under a cover lock cannot leave until the books it covers settle. Leave means: withdraw, transfer, exit the tranche, switch seat, be drawn as a LiqQueue bid, or be locked for another loan. The lock is counted in value. After a tranche slash the lock applies to all the stake its owner still holds in that asset, up to the locked value. Locked stake stays in the tranche and takes ordinary bad debt exactly like every other share of its tranche. No stake is held by the floor module and no stake is exempt from any loss. | **[owner]** ruling 2026-11-06 (later; lock all guarantor stake). **[owner]** ruling 2026-11-12 16:57 ("there is no ring-fenced stake … there's nothing to fence"). **[registered]** board Q75: exempting locked stake from ordinary bad debt (rule K1) raises the other depositors' share of that bad debt by 11 % to more than 10× and fails the registered line. The "ring-fenced, held by the floor module" text of Q71 and Q73 is rejected. | `inv_stake_lock`, `inv_locked_stake_takes_ordinary_loss` |
| **FG-6** | **Premium conservation.** The premium of a fill goes to the book's escrow in full. When the book settles, what the escrow did not pay is split between the sellers and their backers by the fee each seller declared (FG-14). The parts sum exactly to the premium. The protocol takes no slice and sets no split. | **[owner]** direction 2026-11-01 (escrow until maturity). **[owner]** frame 13:10 (no fixed constant where a market can set it). Revision 2 removes the 10 % floor-reserve slice and the "about 80/20" layer split: see "Earlier rulings that revision 2 changes". **[PENDING D1]** for the reserve. | `inv_premium_split_conserves` |
| **FG-7** | **Loss order.** A floor shortfall is charged to the sellers of that loan's book, each for its pro-rata share of cover sold, and to nobody else. Each seller's share is paid in this order: (1) its escrow in that book; (2) its own stake in the asset, at its value at settlement (for a guarantor vault: the curator's stake, then the depositors, FG-15); (3) the stake of the backers who opted in to that seller, pro rata to their commitments, each at most its commitment; (4) what is left is recorded as that seller's floor deficit (FG-8). A layer pays only after the earlier layers of that seller are exhausted. One seller never pays another seller's share. Disco, MBRN, the floor module's other books and every depositor with no opt-in record pay nothing. | **[owner]** ruling 2026-11-12 16:57 (escrow, own stake, opted-in backers; depositors who did not opt in never pay). **[registered]** board Q73 (a bond cannot replace opted-in backing), Q75 (who pays after a slash). Step (4) is **[PENDING D1]**. Changes owner ruling 3 of 2026-11-06 and the 2026-11-01 loss stack. | `inv_floor_loss_waterfall` |
| **FG-8** | **Full cover at the fill; no hidden bad debt after it.** A fill reverts unless its cover lock is whole (FG-13, FG-14). At settlement the amounts paid by layers 1–3 plus the recorded floor deficit equal the shortfall exactly. A floor deficit may exist only when layers 1–3 of that seller are exhausted. A floor shortfall never goes through `recordPendingBadDebt` (that path charges Disco first, then every tranche depositor). While a seller has an open deficit its fills revert, and premiums released to it and to its backers repay the deficit first. | **[owner]** ruling 2026-11-06 (shortfall to the floor stack, not `recordPendingBadDebt`); **[owner]** ruling 2026-11-12 16:57 (a fill that cannot lock full cover reverts). **[registered]** board Q75: with stake in the tranche a deficit is possible, so "the unallocated residual is zero" (revision 1) cannot be promised together with FG-1 and FG-5. Measured size: see "What Q75 measured". Deficit handling is **[PENDING D1]**. | `inv_cover_lock`, `inv_floor_loss_waterfall` (sum and deficit checks) |
| **FG-9** | **Borrower rate fully fixed.** The borrower pays the all-in rate F fixed at the fill for the whole term. A change in the floating rate A never changes the borrower's payment. The revenue split receives A on floor debt. The sellers receive F − A, and pay A − F when A is above F, from a gap account they fund at the fill. What the revenue split receives above F is capped at the funded amount. The cap never moves cost to the borrower. | **[owner]** direction 2026-11-01 (option B) and ruling 4 of 2026-11-06. Gap-account sizing has no source of truth: **[PENDING D3]**. | `inv_borrower_rate_fixed`, `inv_rate_gap_on_guarantors` |
| **FG-10** | **Launch terms.** BTC: LTV at origination ≤ 45 %, term ≤ 6 months. ETH: LTV ≤ 40 %, term ≤ 3 months. Maturities are monthly buckets. Only BTC and ETH. One collateral asset and one fixed debt per floor position. | **[owner]** design §3 (Q42), confirmed 2026-11-09. | `inv_launch_terms` |
| **FG-11** | **Walked collateral is sold, not held.** Walked collateral is sold through the LiquidationEngine and the LiqQueue. Sellers receive stables and never hold BTC or ETH. | **[owner]** ruling 2026-11-06 (walk settlement, final). | STRUCTURAL (review gate) |
| **FG-12** | **Delegated quoter.** A guarantor may authorise any address (a bot, a vault, a keeper) as a delegate for a bucket key, with scope `CANCEL` (cancel the guarantor's quotes) or `QUOTE` (post, revise and cancel them). The delegate acts only inside bounds that the guarantor stored on chain: a minimum premium, a maximum size per quote, a maximum quote lifetime and a maximum fill per 24 hours. A bound of zero means "no bound" for the lifetime and the fill cap. The protocol sets no value for any bound. A delegate cannot move, withdraw, lock or re-assign stake, change a bound, change a backing term, or bid in a bucket auction. The guarantor can revoke a delegate and cancel every quote it posted in one transaction, effective in the same block. The protocol runs no delegate and pays none. | **[owner]** ruling 2026-11-12 (Q64–Q69 entry: no founder-run quote bot; third parties may build one) and the Q75 task ruling 2. **[registered]** board Q69 (the hourly delegated quoter is the one flow that passed; a minimum premium is a weak bound, the fill cap and revocation are the strong ones). **[post-hoc]** Q69 D2 (the cancel-only keeper), confirmed by a registered Q71 run. | `inv_delegate_within_bounds` |
| **FG-13** | **Self-backed cover.** A guarantor may supply the whole cover lock from its escrow and its own stake. The protocol sets no daily limit, no quote lifetime, no fill cap and no minimum premium for it. The stake stays in the tranche (FG-5). The whole premium belongs to that guarantor after settlement. | **[owner]** ruling 2026-11-12 15:58 ("ship self-backed without the limit"). **[registered]** board Q71 (self-backed loans add no loss for others; cost about 90 % of capital efficiency) and Q73 (the miss without the daily limit is about 1 % of the book at risk or less, and is not the self-backed seller's loans). **[registered]** board Q75: with stake in the tranche the "zero by construction" claim of Q71 no longer holds. See "What Q75 measured". | `inv_cover_lock`, `inv_fill_counts_net_stake` |
| **FG-14** | **Opt-in backing for all leveraged cover.** Cover that is not self-backed is leveraged cover. Its lock may come from three sources only: the book's escrow, the seller's own stake, and stake of backers who opted in to that seller, each up to the amount it committed. A fill that cannot lock the maximum shortfall reverts. This holds for every seller: a by-hand quote, a delegate's quote, an auction bid and a vault alike. The protocol sets no multiple, no minimum own stake, no bond, no backing fee and no limit on backers. Before a backer opts in, the seller declares on chain: the minimum of escrow plus own stake per unit of debt, the fee it pays its backers, and any limit it sets on its own fills. A declared term changes only for cover sold after the backer's next exit point. Stake is counted at its value net of the tranche's pending bad debt at the fill. | **[owner]** ruling 2026-11-12 16:57 (all leveraged coverage; no fixed multiple cap; no bond-for-leverage). **[registered]** board Q73: a bond cannot scale leverage (every grid point fails); with opted-in backing the non-opted loss from these loans is zero and the multiple sets itself at about 2–5. **[post-hoc]** Q73 D3: the universal form was argued from the rule text and not scored; the owner has since ruled it. **[registered]** board Q75: the net count removes under 4 % of the measured shortfall; it is kept because it costs one read and stops fills against stake that is already known to be lost. | `inv_cover_lock`, `inv_backing_opt_in`, `inv_declared_minimum`, `inv_fill_counts_net_stake` |
| **FG-15** | **Guarantor vaults.** A guarantor vault is a guarantor contract minted by the vault factory. Its depositors opt in by depositing. The vault holds their stake in the asset's tranche (FG-5). A curator sets its quotes and bids. At creation the curator declares, immutably: the asset, the seat, the sale mode (`AUCTION_ONLY` or `QUOTING`), the fee rate, the minimum share of the vault that is the curator's own stake, and the release pace (the largest share of free stake the vault may offer per auction or per 24 hours). The curator's own stake pays the vault's floor losses before any depositor's stake. The fee is a share of a book's settled profit. It is never taken on premium volume and never on a book that settled at a loss. A depositor's stake covers only books opened while it was in the vault, and leaves when those books have settled. The protocol sets no fee, no curator stake size and no release pace, and runs no vault. | **[owner]** frame 2026-11-12 13:10 ("add a curator for guarantors"; passive and active users are both first-class). **[registered]** board Q71 (in a self-backed vault a lower price buys no volume, so under-pricing lowers the realised return: 3.7 % honest, 3.0 % at 25 % under, 2.1 % malicious). **[post-hoc]** Q71 D4 (curator classes) and Q73 (a curator selling its vault's cover to itself at a premium of zero takes 59–232 bp of risk-neutral value per unit of debt, BTC 6 m). Vintage accounting is from Q71 (not simulated). | `inv_curator_first_loss`, `inv_vault_fee_on_settled_profit`, `inv_vintage_isolation`, `inv_release_within_setting` |

## The loss order, before and after

| Step | Revision 1 (FG-7 of 2026-11-09) | Revision 2 |
|---|---|---|
| 1 | The bucket's escrowed premium | The seller's escrow in that book |
| 2 | The floor reserve (10 % of premiums) | The seller's own stake in the asset's tranches, at its value at settlement. In a vault: the curator's stake, then the depositors |
| 3 | First-loss stake, by cover sold. Pooled first-loss stake after that | Stake of the backers who opted in to that seller, up to their commitments |
| 4 | Second-loss stake | The seller's floor deficit, recorded. **[PENDING D1]** |
| 5 | The asset's junior tranche, then its senior tranche: every depositor, opted in or not | Removed. A depositor with no opt-in record never pays |
| Never | Disco, MBRN | Disco, MBRN, other sellers, the ordinary bad-debt cascade |

Three facts make the new order consistent with "nothing to fence":

1. Ordinary bad debt arrives first in time and is taken pro rata by every share of the
   tranche, locked or not. The floor claim is then paid from what each seller still holds.
2. The floor claim reaches all the stake the seller still holds in that asset, not only
   the part that was locked. That is the only "seniority": the floor claim ranks before
   the seller's own withdrawals, not before anybody else's loss.
3. A payment from stake removes the seller's shares and the same value from
   `total_staked`. The share price of every other depositor is unchanged. This is the
   accounting of `Transmuter.drawForLiquidation` (`contracts/Transmuter.sol`, `bc943889`),
   not of `absorbFromJunior` / `absorbFromSenior`, which lower every holder's share price.

## Earlier rulings that revision 2 changes

| Earlier ruling or rule | What changes | By which later ruling |
|---|---|---|
| Owner ruling 3 of 2026-11-06: "Layer 5 is the normal junior-then-senior tranche bad-debt flow." | Removed. Depositors who did not opt in never pay a floor loss. Tranche lenders still earn base interest on floor debt. | Owner ruling 2026-11-12 16:57 |
| Owner direction 2026-11-01 (later): loss stack "bucket escrow, first-loss guarantors, a floor reserve from a slice of every premium, opt-in second-loss guarantors, then the Transmuter senior haircut-and-refill ledger". | The pooled first-loss layer, the reserve slice, the second-loss layer and the senior ledger step are replaced by: escrow, the seller's own stake, that seller's opted-in backers. A backer is the second-loss party of one named seller. | Owner ruling 2026-11-12 16:57 names three sources only. The reserve is an inference from that list: **[PENDING D1]** |
| Owner direction 2026-11-01 (later): layers "split the premium like the revenue split (for example 80/20)". | No protocol split. The seller and its backers agree the fee. | Owner frame 2026-11-12 13:10 |
| Owner direction 2026-11-01 (later): "Multiples: chosen by guarantors. The code bounds each bid by a stress rule that uses live volatility. A volatility-scaled pool drawdown pauses new fills." | No stress rule on the multiple and no drawdown brake. The full cover lock replaces both. | Owner rulings 2026-11-12 15:58 and 16:57 (no fixed multiple cap; no limit where only the chooser is at risk) |
| Owner ruling 1 of 2026-11-06: the R3T volatility estimator is the floor volatility input. | Not reversed. It has no use left in the floor modules: the limits that read it (the multiple bound, the brake, the reserve target) are gone. | Consequence of the rows above |
| Design v2 §7: bucket cap and first-loss minimum against pooled first-loss stake (review H6, M6). | Removed. There is no pooled stake. Each loan is fully locked by its own sellers. | Owner ruling 2026-11-12 16:57 |
| Owner ruling 2 of 2026-11-06 ("no stake lock"), already replaced on 2026-11-06 (later) by "lock all guarantor stake". | Unchanged: the lock stays. Revision 2 states it in value and adds that a lock is not a loss exemption. | Owner ruling 2026-11-12 16:57 |
| Q71 FG-13 text and Q73 placement P1: "locked stake is ring-fenced, held by the floor module, and takes no other loss". | Rejected. | Owner ruling 2026-11-12 16:57 |
| Q69 FG-4 amendment (`MAX_QUOTE_LIFETIME` = 6 h, a per-guarantor daily fill cap as a protocol rule) and Q71 `CURATOR_MAX_MULTIPLE`, Class L, the 3.6 % daily clause. | Not adopted as protocol rules. They are settings a guarantor, a delegate bound or a vault may choose. | Owner frame 13:10, rulings 15:58 and 16:57 |

Unchanged owner rulings: opt-in (2 of 2026-11-06), base interest through the normal revenue
split (4), crash conversion (5), the 8-hour grace, walk settlement through the
LiquidationEngine, the launch terms, option B rates, monthly buckets, FG-4.

## What Q75 measured (stake in the tranche, no fence)

Source: `triccs/membrane-board` `design/Q75_GUARANTOR_SPEC_PREREG.md` (registered before
the scored runs), `design/q75-sim/`, `knowledge/q75-guarantor-fixed-loan-spec.md`.
Ordinary bad debt is a scenario input: a slash of the tranche at each historical stress
window. Nothing here says how likely a slash is.

- **A loan is short only when a slash and a near-total collateral loss coincide
  [construction].** With cover locked at the maximum shortfall, a slash of fraction s
  leaves a shortfall only if the collateral ends below about s × 0.46 of its price at the
  fill (BTC) or s × 0.41 (ETH): below 4–5 % of the fill price for a 10 % slash, 10–12 % for
  25 %, 21–24 % for 50 %.
- **Actual price paths [registered].** Shortfall is zero in every run for a junior slash
  up to 25 %. At 50 % it is 0 / 0 / 0.2–0.6 bp of floor debt (BTC 6 m / BTC 3 m / ETH 3 m,
  2021–2023) and zero in 2024–2026. With the junior tranche wiped out and all backing stake
  in junior it is 31–34 / 19–21 / 61–64 bp of floor debt in 2021–2023 (2.5–5.9 % of the debt
  is short) and zero in 2024–2026.
- **Worst historical crash imposed at each stress window [registered].** Zero up to a 10 %
  slash. At 25 %: 0 / 0 / 1.1–1.2 % of the debt open in the window (two slashes in two
  months compound; 2022 windows only). At 50 %: 18 / 9 / 20–21 % (2022 windows; zero in
  the 2024–2026 windows). Junior wiped out: 30–42 / 21–32 / 37–47 %.
- **Senior-seated stake [registered].** Zero shortfall in every run until the senior
  tranche itself is slashed.
- **Who pays under revision 1 [construction].** FG-7 layer 5: the junior tranche, then the
  senior tranche, every depositor. With junior gone that is senior depositors who did
  not opt in.
- **Rules compared [registered].** Seniority by exemption (K1): no shortfall, but the other
  depositors' share of ordinary bad debt rises by 11 % to more than 10×: FAIL. Net count
  at the fill with a re-check (K2): removes under 4 % of the shortfall; the payer does not
  change: FAIL alone. Opted-in pool with a recorded deficit (K3): depositors who did not
  opt in pay zero floor loss and exactly their no-floor share of ordinary bad debt. The
  unpaid amount is zero on every actual path and imposed crash up to a 25 % junior slash,
  and up to a wiped-out junior tranche when at least half the backing stake is senior. With
  all backing stake in junior a 50 % slash leaves up to 17 % of the window's debt unpaid
  in the imposed 2022 crash.
- **One registered line fails for every rule, the fence included.** After a crash that
  makes stake pay floor losses, the tranche is smaller. A later ordinary loss then costs
  each remaining junior depositor 0.4–2.3 % more (worst historical crash imposed) when floor debt is 10 % of tranche stake,
  and 3–23 % more at 50–90 % (line: 0.5 %). A stake held outside the tranche (the rejected
  fence) is worse on the same measure: 11 % to more than 10×.

## Auction and quote rules

| ID | Rule | Source and evidence |
|---|---|---|
| A-1 | **Monthly bucket auction.** Each bucket opens with a commit window. Borrowers post an amount, a term and a maximum all-in premium, with collateral escrowed. Guarantors post sealed bids: cover offered, minimum premium, number of terms. At the deadline both sides freeze. The bucket clears at the lowest premium at which cover offered meets demand (FG-2). The full bid book is published after clearing. | **[owner]** direction 2026-11-01; design v2 §4 (review M1) |
| A-2 | **Rollover.** Loans that roll take part in the new bucket's auction at its clearing price. They receive cover before new borrowers. A loan rolls only if its LTV is at or under the FG-10 maximum at two separate oracle reads. If cover is short the loan converts (L-6). | Design v2 §4.9 (review H5, H9) |
| A-3 | **Standing quotes.** Between auctions a guarantor, its delegate or its vault posts quotes. A borrower pulls a fill in O(1). No push hook. (FG-4, FG-12.) | **[owner]** FG-4 stays; design v2 §4.4 (review M2) |
| A-4 | **Interim auctions.** A bucket may hold a uniform-price auction between monthly rolls, on a fixed clock, cleared by any caller. A guarantor offers stake to it with an optional reserve. **[PENDING D5]**: built at launch or not, and the clock. | **[owner]** frame 13:10 (live auctions are preferred). **[registered]** board Q69: with no reserve and no size cap a passive seller gets the bidders' price (0.8 × fair value with competing bots, near zero with one). Q69 variant 1d-D (reserve and a small slice per auction) did 2–3 points better than live quoting. Q71 Part 4 (reported, no pass line): the price stays attached when at most 3.6 % of a stake is offered per day and there are 5 bidders, or 2 bidders with friction ≤ 10 % |
| A-5 | **Release pace is the seller's setting.** A guarantor or a vault may set the largest share of its free stake that can be offered per auction and filled per 24 hours. The protocol enforces the stored setting against the guarantor's delegate and the vault's curator. The protocol sets no value. The app default is 3.6 % of the stake per day. | **[owner]** rulings 13:10 and 15:58 (no limit where only the chooser is at risk). **[registered]** Q71 rule (b) and Q69 **[post-hoc]** D1 for the 3.6 % figure. Under FG-14 the pace protects only people who opted in, so it is not a protocol rule |
| A-6 | **No protocol reference price.** The app may show a reference (the Deribit put, the last clearing price and its age, the quote ladder, each curator's record). No such value is an on-chain input to a premium, a reserve or a fill (FG-3). | **[registered]** Q55; Q71 "what the app may show" |

## Fixed-rate loan terms (FG-9, FG-10)

| ID | Rule | Source |
|---|---|---|
| L-1 | **Origination.** The borrower mints CDT at the fill. The whole premium for the term is charged up front in CDT into the book's escrow. Minimum loan size is the market-wide minimum debt. | Design v2 §3, §4.3 (review H1, H8) |
| L-2 | **During the term.** No price liquidation. Blocked: collateral withdrawal, `increaseDebt`, venue registration, collateral swaps, the carry-spine discount and `SystemDiscounts`. Allowed: adding collateral, repaying. A floor position never holds variable debt or a second collateral asset. | **[owner]** FG-10; design v2 §3 (review H1, H4, M9) |
| L-3 | **Early repayment.** Allowed. Refund of unused premium = remaining term × the lower of the original premium and the bucket's current clearing premium. | Design v2 §4.6 (review H4) |
| L-4 | **Maturity.** Each loan matures on its own date. The app offers repay or walk as two normal choices. | **[owner]** ruling 2026-11-06 |
| L-5 | **Grace: 8 hours**, then a permissionless settlement call. | **[owner]** ruling 2026-11-06 (later) |
| L-6 | **Settlement.** If the LTV is below the standard maximum borrow LTV, the loan converts to a standard variable loan. Otherwise the collateral is sold through the LiquidationEngine and the LiqQueue (FG-11). Surplus above the debt goes to the borrower. The shortfall goes to FG-7. A settlement call always completes. | **[owner]** rulings 5 of 2026-11-06 and 2026-11-06 (later); design v2 §4.8 (review H8, M7). The design's "minus a margin" has no value and no source: see "Constants audit" |
| L-7 | **No oracle price at maturity.** Maturity extends until a price exists. A loan never defaults to walk or convert. | Design v2 §4.10 (review H9) |
| L-8 | **Rates.** FG-9. The floating rate A is a per-asset cumulative index of the Cdp adaptive rate, updated on touch. No such index exists today. | **[owner]** option B; design v2 §5 (review H1). **[PENDING D3]** |
| L-9 | **Recall reserve.** Cover locked in an asset's tranches must leave a share r of tranche inventory unlocked for recall conversion. It is an origination cap. Design value: r = min(1, 0.55 × C/K), C = deployed carry debt, K = tranche inventory. | Design v2 §7 (review M4), `recall_overlap_sim.md`. The 0.55 is a fitted constant: see "Constants audit" |
| L-10 | **Cover counts the CDT leg of the tranche only** while the USDC breaker (T25) is closed. | Design v2 §7 (review M3) |

## Constants audit

Owner frame (2026-11-12 13:10): a fixed number with no supply side, demand side and
discovery mechanism is a defect to flag. "Chooser" means the party at risk sets it.

| Number | Value | Set by a market or a chooser? | If not: why fixed, or what is wrong |
|---|---|---|---|
| Premium | — | Market: bucket auction, live quotes | — |
| Backing fee | — | Market: seller and backer agree | — |
| Curator fee, curator own-stake share | — | Chooser: declared by the curator, accepted by depositors | — |
| Multiple (debt per unit of own stake) | — | Market: it follows from how much backing a seller attracts | — |
| Quote lifetime, fill cap per 24 h, minimum premium, quote size | — | Chooser: guarantor bounds (FG-12) | — |
| Release pace | App default 3.6 % a day | Chooser (A-5) | The 3.6 % is an app default, not a protocol constant |
| Maximum shortfall factor | 1 + F × T | Derived from the loan's own rate and term | Not a free constant |
| LiqQueue discount at the walk | — | Market: LiqQueue bids | — |
| Maximum LTV | BTC 45 %, ETH 40 % | No | **[owner]**. It fixes the product and the put's strike. FLAG: with full cover locks a higher LTV band costs only people who opted in, so the cap is a candidate to become a bucket key priced by the auction. The walk still sells through the shared LiqQueue, which is the reason to keep a cap |
| Maximum term | BTC 6 months, ETH 3 months | No | **[owner]**. Same flag as the LTV |
| Bucket width | One calendar month | No | **[owner]**. A shared clock: bids must meet in one bucket |
| Grace | 8 hours | No | **[owner]**. Equal to the liquidation timer, so one clock serves both |
| Commit window and reveal window | Not set | No | Clocks. No value and no source exist. Must be fixed before deploy |
| Late-cancel fee (design §4.2: "a cancel after the deadline pays a fee") | Not set | No | DEFECT: a fee with no payer-payee rule. Proposed: the cancelling side forfeits its own bid deposit to the other side of the book. Needs a ruling before code |
| Skip cutoff before a roll | 7 days | No | A clock (design §8). It equals the Transmuter switching-period floor |
| Rollover: two oracle reads | Spacing not set | No | A clock against a one-block price. No value exists |
| Conversion margin (design §4.8) | Not set | No | DEFECT: the design says "minus a margin" with no number. L-6 uses no margin. A margin would need a source |
| Floor-reserve slice | 10 % until a σ-scaled target | No | Removed in revision 2. It was a fixed slice with no market. **[PENDING D1]** can bring a reserve back as the deficit payer |
| Layer split | About 80/20 | — | Removed. Replaced by the declared backing fee |
| Recall reserve factor | 0.55 | No | FLAG: fitted in one simulation. It protects carry borrowers' recall conversion, who did not opt in to floors, so a rule is justified. The number needs an owner ruling before deploy, or a formula on live recall data |
| Gap-account size (FG-9) | "A stated rate stress" | No | DEFECT: no value, no setter and no market. It decides how much floating interest tranche lenders can lose on floor debt. **[PENDING D3]** |
| Stress rule on the multiple, drawdown brake, bucket cap, first-loss minimum | σ-scaled | — | Removed (see "Earlier rulings that revision 2 changes") |
| `MAX_QUOTE_LIFETIME` (Q69), `CURATOR_MAX_MULTIPLE` (Q71), 3.6 % daily clause (Q71) | 6 h, 3 or 5, 3.6 % | — | Not adopted. Each protected the tranches under the old layer 5. Under FG-14 they protect only choosers |
| Interim auction clock (A-4) | Not set | No | A clock. **[PENDING D5]** |
| Premium tick of the auction | Not set | No | A gas bound: clearing walks the ticks. Fix it from a gas measurement, as board Q68 did for the LiqQueue grid |

## Open decisions for the owner

Each decision says what the thing is, what exists today, what would change, and what each
option costs. The full text with the numbers is in `triccs/membrane-board`
`knowledge/q75-guarantor-fixed-loan-spec.md`.

| ID | Decision | Builder default in this file |
|---|---|---|
| D1 | Who pays a floor shortfall that the seller's escrow, stake and backers cannot pay because ordinary bad debt slashed that stake first | A recorded floor deficit of that seller. Nobody without an opt-in record pays |
| D2 | How the floor modules reach stake and floor positions inside the Transmuter and the Cdp, which are over the code-size limit and will be immutable | Hooks in both, built after the size campaign |
| D3 | The lender leg of the fixed rate: option B with a floating index and a gap account whose size nobody sets, or the draw-time rate | Option B as ruled; the gap-account size is unset |
| D4 | Whether junior-seated stake may count as cover | Both seats count; the seat is recorded per lock |
| D5 | Whether interim auctions are built at launch, and their clock | Not built at launch: the monthly auction and live quotes only |

## Interaction with other rules

- **Bad-debt waterfall.** `specs/BAD_DEBT_WATERFALL.md` is unchanged. Floor losses never
  enter it. Guarantor and backer stake takes its cascade like any tranche stake.
- **Other opt-ins on the same stake.** A depositor may also opt in to LiqQueue legs. A
  LiqQueue draw (`Transmuter.drawForLiquidation`) must respect the cover lock (FG-5).
- **Smoothing and floating index.** The floating rate A (FG-9) reads the Cdp adaptive rate.
  FG-9 holds for any smoothing value.

## Sources

- Board (`triccs/membrane-board`): Q42 (2026-11-01 task, owner directions, the 2026-11-06
  rulings); Q55 (2026-11-09); Q58 (2026-11-09 owner instruction); Q63 (2026-11-10); Q69, Q71,
  Q73 (2026-11-12); owner entries of 2026-11-12 (Q64–Q69 rulings; 13:10 frame; 15:58
  rulings; 16:57 rulings); Q75 (registration and result, 2026-11-12).
- `triccs/membrane-board` `design/FLOOR_LOAN_DESIGN.md` §2–§10;
  `knowledge/q55-floor-premium.md`, `q63-fg4-carryover.md`, `q69-guarantor-flows.md`,
  `q71-guarantor-isolation.md`, `q73-guarantor-leverage.md`,
  `q75-guarantor-fixed-loan-spec.md`.
- `triccs/membrane-solidity` at `bc943889` (read-only): `contracts/Transmuter.sol`
  (`absorbFromJunior`, `absorbFromSenior`, `drawForLiquidation`, `exitVault`),
  `specs/BAD_DEBT_WATERFALL.md`, `audit/size-baseline.txt`.
