# Floor loan and guarantor rules (FG-1 … FG-18)

**Status:** PRE-CODE rule register, revision 4 (2026-11-13, board Q81). Revision 4 applies the owner rulings of
2026-11-13 15:35 (`triccs/membrane-board` `knowledge/owner-rulings-register.md` section 16) and the research result Q81.
It rewrites FG-9 (sellers never pay the rate gap). It records the rulings on per-seller layers, the capacity-share
tail fee, junior-seated stake and market records. It adds the tail book (FG-18) and the attachment rule (M-6), which
AWAIT OWNER APPROVAL, and the measured constants of the called auction (A-4). Earlier text follows.
Revision 3 (2026-11-12, board Q77): No floor-loan or
guarantor code exists in any `triccs/membrane-solidity` branch. Revision 1 (2026-11-09,
board Q58) held FG-1 … FG-11. Revision 2 (2026-11-12, board Q75) applied the owner rulings
of 2026-11-09 to 2026-11-12 16:57 and added FG-12 … FG-15. Revision 3 applies the owner
rulings of 2026-11-12 20:19 and the research result Q77. It puts the tail of a floor loss
back on the asset's junior tranche, then its senior tranche, paid and bounded (FG-7, FG-16,
FG-17). It removes the recorded deficit. It answers D1, D2, D3 and D5 and adds the stake
wrapper rules W-1 … W-8. It rewrites FG-10 as launch market records and adds the market
rules M-1 … M-5 (owner direction 2026-11-12 20:48), which AWAIT OWNER APPROVAL.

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
| **[design]** | A mechanism specified from the code and the rulings. It was not simulated and not built. |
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
| Seller layers | The escrow of a book, the seller's own stake, and the stake of the backers who opted in to that seller. |
| Tail | The part of a floor shortfall that the seller layers do not pay. The asset's junior tranche takes it, then its senior tranche (FG-7). |
| Tail cover | For one loan: its maximum shortfall minus the seller layers locked for it at the fill. It is the most the tail of that loan can be if no slash happens. It is counted at a collateral price of zero, so it needs no model. |
| Tail fee | What a fill pays the tranches for its tail cover (FG-16). |
| Tail escrow | The tail fees of a book, held in CDT by the floor module until the book settles. It pays that book's tail before any tranche does. |
| Tail bound | The largest total tail cover that may be open in one asset: a share x of that asset's junior tranche capital (FG-17). |
| Attachment fall (D) | For one loan: the fall in the sale proceeds of its collateral, from the collateral value at origination, at which its tail starts. The seller layers pay every loss before that point. Tail cover per unit of debt is then at most `(1 − D) ÷ LTV at origination`. It reads no price history and no volatility (M-6). |
| Tail book | Stake that its owner pledged, through the stake wrapper, to take the tails of one asset at one attachment tier for a fee it asked. A pledge is locked for each book it backs until that book settles (FG-18). |
| Tier | One value of the attachment fall on a fixed ladder. A tier is a place where pledges and fills meet. It is not a risk setting of the protocol. |
| Cover lock | For each loan, value equal to its maximum shortfall, made of the seller layers and tail cover. A lock stops locked stake from leaving. It does not exempt the stake from any loss. |
| Floor shortfall | What a matured loan still owes after its collateral was sold (FG-11). |
| Slash gap | The part of a floor shortfall that the seller layers cannot pay because ordinary bad debt reduced that stake after the fill. It is paid as tail (owner ruling 2026-11-12 20:19). |
| Floor deficit | `[deprecated]` Revision 2 recorded the slash gap as a debt of the seller. Revision 3 removes it. |

## Rules

| ID | Rule | Source and evidence | Predicate |
|---|---|---|---|
| **FG-1** | **Who pays a floor loss.** The seller layers pay first, and only for cover they sold or opted in to back (FG-7 steps 1–3). After them the asset's junior tranche pays the tail, then its senior tranche, pro rata inside each tranche like any bad debt. Tranche depositors who did not opt in are paid for the tail (FG-16) and the tail is bounded (FG-17). Disco, MBRN, the reserve, other assets' tranches and other sellers pay nothing. | **[owner]** ruling 2 (2026-11-06), board Q42 (opt-in for guarantors). **[owner]** ruling 3 of 2026-11-06, restored by **[owner]** ruling 2026-11-12 20:19: "I would like losses beyond the guarantor to go to junior and senior", on the condition that those lenders are paid or the risk is "not insane". Revision 3 reverses the revision 2 text "a tranche depositor with no opt-in record pays no floor loss, in any state". | `inv_coverage_requires_opt_in`, `inv_floor_loss_waterfall` |
| **FG-2** | **Market-set premium per bucket.** A bucket's auction premium is the clearing price of that bucket's guarantor auction for the current roll. It is re-rated at every rollover. Every guarantor filled in the auction receives, and every borrower filled in it pays, that one price. | **[owner]** direction 2026-11-01 (queue and auction per bucket), board Q42. **[registered]** board Q55 (2026-11-09). | `inv_premium_is_current_clearing_price` |
| **FG-3** | **No formula pricing.** No volatility, price or option formula sets a premium, a minimum premium, an auction reserve, a backing fee or a curator fee. The protocol names no reference price and ranks no guarantor by price. The tail fee (FG-16) is not a formula price: it is a share of the bucket's own clearing premium, fixed by the share of the loss capacity that the tranches supply. It reads no volatility, no oracle price and no external reference. | **[registered]** board Q55 (a formula was within ±25 % of the Deribit put on 15–18 % of held-out days). **[owner]** frame 2026-11-12 13:10 (every price needs a supply side, a demand side and a discovery mechanism). The last three sentences are new in revision 3 (board Q77). | STRUCTURAL (review gate) |
| **FG-4** | **Standing fills use live quotes.** Between auctions a borrower fills only against a quote that its guarantor posted and can still revise or cancel, at that quote's price. The protocol carries no price forward: a past clearing price is never a quote. The protocol sets no quote lifetime, no fill cap and no minimum premium. Each is a setting the guarantor may choose (FG-12). | **[owner]** ruling 2026-11-12 (Q64–Q69 entry): "FG-4 stays." **[registered]** board Q63 (no carried-price toggle is safe; bots take 80–100 % of carried volume). **[owner]** frame 13:10 and ruling 15:58 (no limits where only the chooser is at risk). The protocol limits proposed in Q69 (`MAX_QUOTE_LIFETIME`, a daily fill cap) are NOT adopted: under FG-14 a stale quote can only cost people who opted in. | `inv_standing_fill_against_live_quote` |
| **FG-5** | **Stake lock, and no fence.** Stake under a cover lock cannot leave until the books it covers settle. Leave means: withdraw, transfer, exit the tranche, switch seat, be drawn as a LiqQueue bid, or be locked for another loan. The lock is counted in value. After a tranche slash the lock applies to all the stake its owner still holds in that asset, up to the locked value. Locked stake stays in the tranche and takes ordinary bad debt exactly like every other share of its tranche. No stake is held by the floor module and no stake is exempt from any loss. | **[owner]** ruling 2026-11-06 (later; lock all guarantor stake). **[owner]** ruling 2026-11-12 16:57 ("there is no ring-fenced stake … there's nothing to fence"). **[registered]** board Q75: exempting locked stake from ordinary bad debt (rule K1) raises the other depositors' share of that bad debt by 11 % to more than 10× and fails the registered line. The "ring-fenced, held by the floor module" text of Q71 and Q73 is rejected. | `inv_stake_lock`, `inv_locked_stake_takes_ordinary_loss` |
| **FG-6** | **Premium conservation.** The premium of a fill goes to escrow in full: the tail fee of the fill (FG-16) to the book's tail escrow, the rest to the book's escrow. When the book settles, what the escrow did not pay is split between the sellers and their backers by the fee each seller declared (FG-14). The parts sum exactly to the premium. The protocol takes no slice. | **[owner]** direction 2026-11-01 (escrow until maturity). **[owner]** frame 13:10 (no fixed constant where a market can set it). Revision 2 removed the 10 % floor-reserve slice and the "about 80/20" layer split. Revision 3 adds the tail-fee part (board Q77). | `inv_premium_split_conserves`, `inv_tail_escrow_conserves` |
| **FG-7** | **Loss order.** A floor shortfall is charged to the sellers of that loan's book, each for its pro-rata share of cover sold. Each seller's share is paid in this order: (1) its escrow in that book; (2) its own stake in the asset, at its value at settlement (for a guarantor vault: the curator's stake, then the depositors, FG-15); (3) the stake of the backers who opted in to that seller, pro rata to their commitments, each at most its commitment; (4) the book's tail escrow; (5) the asset's junior tranche; (6) the asset's senior tranche. A layer pays only after the earlier layers are exhausted. One seller's layers 1–3 never pay another seller's share (**[owner]** 2026-11-13 15:35: no pooled first-loss stake). Steps 5 and 6 include the slash gap. Disco, MBRN and the reserve pay nothing. What is left after the whole senior tranche is the senior haircut hole of `specs/BAD_DEBT_WATERFALL.md` §5. | **[owner]** ruling 2026-11-12 20:19 (tail to junior, then senior, "including the gap when ordinary bad debt cut the backing stake"). **[owner]** ruling 3 of 2026-11-06 (the normal junior-then-senior flow; Disco and MBRN take no floor loss). **[owner]** ruling 2026-11-12 16:57 (escrow, own stake, opted-in backers come first). **[registered]** board Q73, Q75, Q77. Step 4 is **[registered]** Q77 (the fee of a book pays that book's tail first, so nobody is paid and then hit). Revision 3 removes the recorded deficit of revision 2. | `inv_floor_loss_waterfall` |
| **FG-8** | **A whole cover lock at the fill; every shortfall has a payer.** A fill reverts unless its cover lock is whole: seller layers plus tail cover equal the maximum shortfall, the tail fee is paid (FG-16) and the tail bound holds (FG-17). At settlement the amounts paid by steps 1–6 of FG-7 plus the senior haircut equal the shortfall exactly. No deficit is recorded against a seller. A floor shortfall never goes through `recordPendingBadDebt`: that path charges the reserve and Disco first. Steps 5 and 6 use the Transmuter slash functions (`absorbFromJunior`, `absorbFromSenior`). They are `onlyCdp` at `bc943889`, so the Cdp needs one floor entry that calls them and skips the reserve and Disco steps. | **[owner]** ruling 2026-11-06 (shortfall to the floor stack, not `recordPendingBadDebt`). **[owner]** ruling 2026-11-12 20:19. **[registered]** board Q75 (with stake in the tranche a slash gap is possible) and Q77 (its size with the tail on the tranches). Code fact: `contracts/Transmuter.sol:876-879`, `:932`, `:970`; `contracts/Cdp.sol:2931-3040` (`bc943889`). | `inv_cover_lock`, `inv_floor_loss_waterfall` |
| **FG-9** | **Borrower rate fully fixed; lenders earn the lower of fixed and floating; sellers receive the excess and never pay.** The borrower pays the all-in rate fixed at the fill for the whole term: the fixed base rate B and the premium. A change in the floating rate A never changes the borrower's payment. Floor debt accrues interest in the Cdp at A, from a per-asset cumulative index of the adaptive rate. The legs settle once per loan, at repayment or settlement. If the borrower's fixed base interest is more than the accrued floating interest, the revenue split receives the floating interest and the excess goes to the book's escrow for the sellers. If it is less, the revenue split receives the fixed base interest and the rest of the floating interest is written off the interest ledger. Sellers are never charged the difference. The borrower is never charged it. No tranche is slashed for it. Lenders therefore carry the shortfall when the floating rate is above the fixed rate: see "What Q81 measured" and decision D10. | **[owner]** ruling 2026-11-13 15:35: "I'm not sure guarantors should be paying the difference of the floating rate; they just don't get paid any extra, so if fixed is ever under floating, it all goes to the normal revenue distributor. If it's ever over, the excess goes to the guarantors." It replaces the "guarantors pay the gap" half of **[owner]** direction 2026-11-01 (option B) and revision 3 FG-9. **[owner]** ruling 2026-11-12 20:19 (lender earnings on fixed-rate debt are built into the Cdp before deploy) stands. Its second half ("six months of rate risk on lenders is not acceptable") is not met by this rule: **[registered]** board Q81 measured the shortfall. Settlement once per loan is **[design]** (Q81): it nets a loan's good and bad periods before any excess is paid. Code facts (`bc943889`): no Cdp segment is re-rated after its draw (`contracts/Cdp.sol:1903-1915`, `:5141-5153`); the write-off path exists (`settleRevenue`). **[PENDING D10]** | `inv_borrower_rate_fixed`, `inv_rate_leg_owner_rule` (`inv_rate_leg` is deprecated) |
| **FG-10** | **Launch market records.** A floor loan belongs to one market. A market is an immutable record: (collateral asset, maximum LTV at origination, maximum term, backing tranche asset). The floor module reads a loan's limits from its market record, never from a constant. Two records exist at launch: (BTC, 45 %, 6 months, BTC tranches) and (ETH, 40 %, 3 months, ETH tranches). Maturities are monthly buckets. One collateral asset and one fixed debt per floor position. New records are created under M-1 … M-5. | **[owner]** design §3 (Q42), confirmed 2026-11-09, for the two launch records. **[owner]** direction 2026-11-12 20:48: "I would like to be able to add other floor-loan terms in the future, likely through the curators." The record form is **[design]** (board Q77 deviation D1, `knowledge/dynamism-playbook.md`). **[owner]** 2026-11-13 15:35: terms are market records, and wider terms must not be capped by the launch records for ever. The rule that admits wider terms to tail cover (M-6) AWAITS OWNER APPROVAL. | `inv_market_terms`, `inv_launch_records`, `inv_tail_eligible` |
| **FG-11** | **Walked collateral is sold, not held.** Walked collateral is sold through the LiquidationEngine and the LiqQueue. Sellers receive stables and never hold BTC or ETH. | **[owner]** ruling 2026-11-06 (walk settlement, final). | STRUCTURAL (review gate) |
| **FG-12** | **Delegated quoter.** A guarantor may authorise any address (a bot, a vault, a keeper) as a delegate for a bucket key, with scope `CANCEL` (cancel the guarantor's quotes) or `QUOTE` (post, revise and cancel them). The delegate acts only inside bounds that the guarantor stored on chain: a minimum premium, a maximum size per quote, a maximum quote lifetime and a maximum fill per 24 hours. A bound of zero means "no bound" for the lifetime and the fill cap. The protocol sets no value for any bound. A delegate cannot move, withdraw, lock or re-assign stake, change a bound, change a backing term, or bid in a bucket auction. The guarantor can revoke a delegate and cancel every quote it posted in one transaction, effective in the same block. The protocol runs no delegate and pays none. | **[owner]** ruling 2026-11-12 (Q64–Q69 entry: no founder-run quote bot; third parties may build one) and the Q75 task ruling 2. **[registered]** board Q69 (the hourly delegated quoter is the one flow that passed; a minimum premium is a weak bound, the fill cap and revocation are the strong ones). **[post-hoc]** Q69 D2 (the cancel-only keeper), confirmed by a registered Q71 run. | `inv_delegate_within_bounds` |
| **FG-13** | **Self-backed cover.** A guarantor may supply the whole cover lock from its escrow and its own stake. Its tail cover is zero, so it pays no tail fee and uses none of the tail bound. The protocol sets no daily limit, no quote lifetime, no fill cap and no minimum premium for it. The stake stays in the tranche (FG-5). The whole premium belongs to that guarantor after settlement. A slash gap on self-backed cover is paid as tail (FG-7). | **[owner]** ruling 2026-11-12 15:58 ("ship self-backed without the limit"). **[owner]** ruling 20:19 (the slash gap goes to the tranches). **[registered]** board Q71, Q73, Q75. **[registered]** board Q77: with the worst historical term return imposed and a junior slash of up to 50 % the slash gap of self-backed cover is zero; with the junior tranche wiped out it is 32–47 % of the open floor debt. | `inv_cover_lock`, `inv_fill_counts_net_stake` |
| **FG-14** | **Leveraged cover.** Cover that is not self-backed is leveraged cover. Its lock has four sources: the book's escrow, the seller's own stake, stake of backers who opted in to that seller (each up to its commitment), and tail cover from the asset's tranches. Tail cover is allowed only with its fee (FG-16) and inside the bound (FG-17). A fill that cannot make the lock whole reverts. This holds for every seller: a by-hand quote, a delegate's quote, an auction bid and a vault alike. The protocol sets no multiple, no minimum own stake, no bond, no backing fee and no limit on backers. Before a backer opts in, the seller declares on chain: the minimum of escrow plus own stake per unit of debt, the fee it pays its backers, and any limit it sets on its own fills. A declared term changes only for cover sold after the backer's next exit point. Stake is counted at its value net of the tranche's pending bad debt at the fill. Stake of an opted-in guarantor counts as a seller layer in either seat, junior or senior. | **[owner]** ruling 2026-11-13 15:35 (junior-seated stake of opted-in guarantors counts as cover; no pooled first-loss stake, because it creates moral hazard: per-seller layers stand). **[owner]** ruling 2026-11-12 16:57 (opted-in backing; no fixed multiple cap; no bond-for-leverage). **[owner]** ruling 20:19 (the tranches are again the last layer; backed loans must scale beyond peer-to-peer). **[registered]** board Q73 (a bond cannot scale leverage; with a free tail a seller who is also the borrower takes 26–35 % of its stake a year at multiple 10). **[registered]** board Q77: measured tail losses at multiple 10 are 0.03 to 0.31 % of floor debt a year per loan, and zero when first-loss stake is pooled across open buckets, so a full lock from opted-in stake was never required by the loss data; it was required only by the line "zero for non-opted depositors at a collateral price of zero". | `inv_cover_lock`, `inv_backing_opt_in`, `inv_declared_minimum`, `inv_fill_counts_net_stake` |
| **FG-15** | **Guarantor vaults.** A guarantor vault is a guarantor contract minted by the vault factory. Its depositors opt in by depositing. The vault holds their stake in the asset's tranche through the stake wrapper (W-1 … W-8, FG-5). A curator sets its quotes and bids. At creation the curator declares, immutably: the asset, the seat, the sale mode (`AUCTION_ONLY` or `QUOTING`), the fee rate, the minimum share of the vault that is the curator's own stake, and the release pace (the largest share of free stake the vault may offer per auction or per 24 hours). The curator's own stake pays the vault's floor losses before any depositor's stake. The fee is a share of a book's settled profit. It is never taken on premium volume and never on a book that settled at a loss. A depositor's stake covers only books opened while it was in the vault, and leaves when those books have settled. The protocol sets no fee, no curator stake size and no release pace, and runs no vault. | **[owner]** frame 2026-11-12 13:10 ("add a curator for guarantors"; passive and active users are both first-class). **[registered]** board Q71. **[post-hoc]** Q71 D4 (curator classes) and Q73 (a curator selling its vault's cover to itself at a premium of zero takes 59–232 bp of risk-neutral value per unit of debt, BTC 6 m). Vintage accounting is from Q71 (not simulated). | `inv_curator_first_loss`, `inv_vault_fee_on_settled_profit`, `inv_vintage_isolation`, `inv_release_within_setting` |
| **FG-16** | **Paid tail.** At a fill with tail cover C on a loan with maximum shortfall S, the fill pays a tail fee of at least `clearing premium of the bucket for the term × C / S` into the book's tail escrow. The clearing premium is the bucket's current auction price (FG-2), not the fill's own premium, so a seller who is also the borrower cannot set its own fee. The tail escrow pays that book's tail first (FG-7 step 4). When the book settles, what is left is released as tranche revenue of the asset: 80 % to junior and 20 % to senior, the ratio of their shares of the revenue split. Disco receives none of it. The fee is a floor: when the tail bound is full, fills that offer a higher tail fee are served first. | **[owner]** ruling 2026-11-12 20:19 (the tranches are paid for the tail). **[construction]** a put price is convex in its strike and zero at strike zero, so the value of the tail is at most `C / S` of the value of the whole put: the fee never under-pays the tail while the clearing premium is at least the value of the put. **[registered]** board Q77: pay ÷ risk-neutral tail value was 1.36 to 17 on dev and held-out at multiples 2 to 10; a seller who is also the borrower loses 3–32 % of its stake a year; with this fee a risk-neutral seller chooses leverage only when the premium is 1.4–2.7 × fair value. **[post-hoc]** the 80 : 20 release and the higher-fee-first rule were not scored. Release uses `Transmuter.addRevenue` (`contracts/Transmuter.sol:2978`, `bc943889`). **[owner]** 2026-11-13 15:35: the tail fee by construction (capacity share) is fine. **[registered]** board Q81: at this fee 0 % of fills at multiples 2 and 3, and 0.1–2.3 % at multiples 5 and 10, would choose tail cover over self-backing. So the fee is a safe floor and it does not let the people who take the tail set its price. FG-18 adds that. | `inv_tail_fee`, `inv_tail_escrow_conserves` |
| **FG-17** | **Bounded tail.** The total tail cover open in an asset is at most x × that asset's junior tranche capital, checked at every fill that adds tail cover. x is at most 1, so at a collateral price of zero for every open loan the tails of leveraged loans cannot reach the senior tranche unless a slash also happened. Tail cover is counted at a collateral price of zero: the rule reads no volatility and no price. A fall in junior capital after a fill stops new leveraged fills. It does not close open loans. | **[owner]** ruling 2026-11-12 20:19 ("we have to ensure that the risk the non-opted-in lenders are taking is not insane"). **[construction]** the bound is an identity at the fill. **[registered]** board Q77: no fee covers a crash replay above multiple 2 (the worst historical term return costs up to 16 % of open floor debt at multiple 3 and up to 39 % at multiple 10, against 2–15 % of fees in 12 months), so above multiple 2 the tail is bounded, not paid for; with x = 0.25 / 0.5 / 1 that replay costs the junior tranche at most 4 / 8 / 17 % of its capital at multiple 2 and 13 / 26 / 53 % at multiple 10. **[registered]** board Q81: the bound holds at the fill only. A junior exit pays `total_staked ÷ supply` with no mark for a loss that is expected and not yet absorbed (`contracts/Transmuter.sol:1707-1716`, `bc943889`), and an armed depositor exits at once (`:3521-3566`). In crash replays a depositor who stayed lost more than 1.25 times its no-exit share in 132 of 149 dev cases, and up to 9.4 times, and exits put up to 46 % of senior capital at loss that no-exit would not. A mark at the current price did not stop it (95 of 149 cases fail). Only a lock for the term of the book does. **[owner]** 2026-11-13 15:35 asks why junior tails need a bound. The value of x is **[PENDING D6]**. Proposed replacement: FG-18. | `inv_tail_bound` |
| **FG-18** | **Tail book. AWAITING OWNER APPROVAL.** Tail cover of a fill is taken first from the tail book of its asset. A depositor pledges junior or senior stake to a tier (an attachment fall D) through the stake wrapper (W-2) and states the fee it asks per unit of tail cover per term. A fill may use a tier only if its attachment fall is at least the tier's (M-6). Pledges with the lowest ask are used first, and each is paid its own ask. A pledge that backs a book is locked until that book settles (FG-5). The cover open in a tier is at most the value locked to it. A depositor leaves a tier by removing its pledge for new books, and its pay stops with its exposure. What a tail book cannot pay, because a slash cut the pledged stake, goes to the asset's junior tranche, then its senior tranche (FG-7 steps 5 and 6). The protocol sets no tier value, no fee and no limit on pledges. The tier ladder is a fixed grid of places, as the LiqQueue premium slots are. | **[owner]** 2026-11-13 15:35: a group that is paid or bounded for a risk "needs an entry and exit mechanism to price that risk:reward ratio"; "why do we need to bound junior tails?". **[registered]** board Q81: it is the one design that passed the price line (pay per unit of tail cover rises by more than 100 % when a quarter of the capacity leaves, for a fee with no formula floor), the run line and the no-spill line with no Transmuter change. It is opt-in backing (FG-14) pooled across sellers by asset and tier. It narrows owner ruling 2026-11-12 20:19 (tail to junior, then senior) to the remainder: that conflict is decision D11. Code: only a wrapper can lock stake (`contracts/Transmuter.sol:1640-1674` has no lock hook). | `inv_tail_book_backed`, `inv_tail_fee_at_ask`, `inv_attachment`, `inv_stake_lock` |

## The loss order, by revision

| Step | Revision 1 (2026-11-09) | Revision 2 (Q75) | Revision 3 (Q77, current) |
|---|---|---|---|
| 1 | The bucket's escrowed premium | The seller's escrow in that book | The seller's escrow in that book |
| 2 | The floor reserve (10 % of premiums) | The seller's own stake, at its value at settlement | The seller's own stake, at its value at settlement. In a vault: the curator's stake, then the depositors |
| 3 | First-loss stake, by cover sold. Pooled first-loss stake after that | Opted-in backers of that seller | Opted-in backers of that seller, up to their commitments |
| 4 | Second-loss stake | A recorded deficit of the seller | The book's tail escrow (the tail fees of that book) |
| 5 | Junior tranche, then senior: unpaid and unbounded | Removed | The asset's junior tranche, paid (FG-16) and bounded (FG-17) |
| 6 | — | — | The asset's senior tranche. Then the senior haircut hole of `specs/BAD_DEBT_WATERFALL.md` §5 |
| Never | Disco, MBRN | Disco, MBRN, other sellers, every non-opted depositor | Disco, MBRN, the reserve, other sellers' layers 1–3, other assets' tranches |

Four facts make the order consistent with "there's nothing to fence":

1. Ordinary bad debt arrives first in time and is taken pro rata by every share of the
   tranche, locked or not. The floor claim is then paid from what each seller still holds.
2. The floor claim reaches all the stake the seller still holds in that asset, not only
   the part that was locked.
3. A payment from a seller's or a backer's stake removes that depositor's shares and the
   same value from `total_staked`. The share price of every other depositor is unchanged.
   This is the accounting of `Transmuter.drawForLiquidation` (`contracts/Transmuter.sol:2725`,
   `bc943889`).
4. A payment by the junior or senior tranche (steps 5 and 6) lowers `total_staked` and
   leaves the share supply unchanged. Every share of that tranche loses the same fraction,
   the sellers' own remaining shares included. This is the accounting of `absorbFromJunior`
   and `absorbFromSenior` (`contracts/Transmuter.sol:932`, `:970`).

## Earlier rulings that revisions 2 and 3 change

| Earlier ruling or rule | What changes | By which later ruling |
|---|---|---|
| Owner ruling 3 of 2026-11-06: "Layer 5 is the normal junior-then-senior tranche bad-debt flow." | Revision 2 removed it. Revision 3 restores it, after the seller layers and the tail escrow, paid and bounded. Tranche lenders also earn base interest on floor debt. | Revision 2: its reading of owner ruling 2026-11-12 16:57. Revision 3: owner ruling 2026-11-12 20:19 |
| Revision 2 (board Q75): FG-1 "a depositor with no opt-in record pays no floor loss, in any state", the recorded floor deficit, and decision D1. | Reversed. The tail and the slash gap go to junior, then senior. | Owner ruling 2026-11-12 20:19 |
| Revision 2 FG-9 and decision D3 option (b), "the draw-time rate". | Rejected. Lenders earn the floating rate on floor debt from a Cdp index. | Owner ruling 2026-11-12 20:19 |
| Owner direction 2026-11-01 (later): loss stack "bucket escrow, first-loss guarantors, a floor reserve from a slice of every premium, opt-in second-loss guarantors, then the Transmuter senior haircut-and-refill ledger". | The pooled first-loss layer, the reserve slice and the second-loss layer are replaced by: escrow, the seller's own stake, that seller's opted-in backers, the book's tail escrow. A backer is the second-loss party of one named seller. The tranche layer is back as steps 5 and 6. | Owner rulings 2026-11-12 16:57 (three seller sources) and 20:19 (the tranche tail) |
| Owner direction 2026-11-01 (later): layers "split the premium like the revenue split (for example 80/20)". | No protocol split between a seller and its backers: they agree the fee. The tranches' part is the tail fee of FG-16. | Owner frame 2026-11-12 13:10; owner ruling 20:19 |
| Owner direction 2026-11-01 (later): "Multiples: chosen by guarantors. The code bounds each bid by a stress rule that uses live volatility. A volatility-scaled pool drawdown pauses new fills." | No stress rule on the multiple and no drawdown brake. The full cover lock replaces both. | Owner rulings 2026-11-12 15:58 and 16:57 (no fixed multiple cap; no limit where only the chooser is at risk) |
| Owner ruling 1 of 2026-11-06: the R3T volatility estimator is the floor volatility input. | Not reversed. It has no use left in the floor modules: the limits that read it (the multiple bound, the brake, the reserve target) are gone. | Consequence of the rows above |
| Design v2 §7: bucket cap and first-loss minimum against pooled first-loss stake (review H6, M6). | Not restored. They never had values (re-check fix F14). The tail bound of FG-17 replaces them: it limits what reaches the tranches directly. Seller layers stay per seller, not pooled across sellers. | Owner ruling 2026-11-12 16:57; board Q77 |
| Owner direction 2026-11-01 (option B) and revision 3 FG-9: guarantors receive fixed minus floating "and pay the gap". | Guarantors receive the excess and never pay. Lenders carry the shortfall. | Owner ruling 2026-11-13 15:35 |
| Board Q77 rule M-3: tail cover only at terms no wider than a launch record. | Stays the builder default. Ruled out as a permanent state. M-6 is proposed. | Owner ruling 2026-11-13 15:35 |
| Owner ruling 2 of 2026-11-06 ("no stake lock"), already replaced on 2026-11-06 (later) by "lock all guarantor stake". | Unchanged: the lock stays. Revision 2 states it in value and adds that a lock is not a loss exemption. | Owner ruling 2026-11-12 16:57 |
| Q71 FG-13 text and Q73 placement P1: stake held by the floor module that takes no other loss. | Rejected. No rule in this file fences any stake. | Owner ruling 2026-11-12 16:57 |
| Q69 FG-4 amendment (`MAX_QUOTE_LIFETIME` = 6 h, a per-guarantor daily fill cap as a protocol rule) and Q71 `CURATOR_MAX_MULTIPLE`, Class L, the 3.6 % daily clause. | Not adopted as protocol rules. They are settings a guarantor, a delegate bound or a vault may choose. | Owner frame 13:10, rulings 15:58 and 16:57 |

Unchanged owner rulings: opt-in for guarantors and backers (2 of 2026-11-06), base interest
through the normal revenue split (4), crash conversion (5), the 8-hour grace, walk settlement
through the LiquidationEngine, the launch terms, option B rates, monthly buckets, FG-4.

## What Q75 measured (stake in the tranche, no fence; the payer of the gap changed in revision 3)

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

## What Q77 measured (the tail on the tranches)

Source: `triccs/membrane-board` `design/Q77_PAID_TRANCHE_TAIL_PREREG.md` (registered before
the scored runs), `design/q77-sim/`, `knowledge/q77-paid-tranche-tail.md`. Values are
BTC 45 %/6 m / BTC 45 %/3 m / ETH 40 %/3 m. "Multiple" M is debt covered per unit of the
seller's own stake. Premiums before 2026-10 are a model. There is one price history.

- **Loss per year is low [measured].** Gross floor loss was 0.75 / 0.22 / 1.04 % of debt a
  year over 2017-08 to 2026-10. The median year is zero. The worst years were 2018 and 2022:
  2.5–3.4 / 0.8–1.1 / 4.2–5.0 % of outstanding floor debt. 4.0 / 0.7 / 2.4 % of loans end in
  a walk, and a walk costs 8–11 % of the loan.
- **Almost none of it passes the first-loss stake [measured].** Per loan with no pooling,
  the tail was zero up to multiple 3, 0–0.06 % of floor debt a year at multiple 5 and
  0.16 / 0.03 / 0.31 % at multiple 10. With the first-loss stake pooled across open buckets
  (design v2 §6) it was zero at every multiple up to 20.
- **It is high only in imposed crashes [registered].** The worst historical term return
  imposed on every open loan costs up to 48 / 33 / 49 % of open floor debt before any layer. The tail is
  then zero at multiple 2 (7–9 % in one stacked 2018 window), up to 16 % at multiple 3, up
  to 29 % at multiple 5 and up to 39 % at multiple 10. At a collateral price of zero it is
  52 / 68 / 82 / 92 % at multiples 2 / 3 / 5 / 10.
- **Bootstrap of the yearly tail [model].** Mean 0.005–0.08 % of floor debt a year at
  multiple 10 with pooled stake (0.1–0.55 % per loan). 99th-percentile year: 0–1.6 %
  (2.6–10 % per loan). Worst of 20,000 simulated years: 13–32 %.
- **Pay rules [registered].** A free tail fails. The capacity-share fee (FG-16) passes
  the expectation lines and the self-dealing line at every multiple. A fee at the modelled
  market price of the tail also passes them, but no on-chain market for that price exists.
  No fee passes the crash-replay line above multiple 2, on dev and on held-out alike.
- **Slash gap [registered].** With the worst historical term return and a 25 % junior slash
  the tail grows by 0–10 % of open floor debt at multiple 2. Self-backed cover has no gap
  up to a 50 % slash.

## What Q81 measured (who prices the tail, wide terms, the rate rule, called auctions)

Source: `triccs/membrane-board` `design/Q81_FLOOR_LOANS_V3_PREREG.md` (registered before the scored
runs), `design/q81-sim/`, `knowledge/q81-floor-loans-v3.md`. Fair value before 2026-10 is a model. There
is one price history. The floor market may be thin.

- **Exits do not price the tail [registered].** With no bound, pay and exposure per unit of junior
  capital both scale with 1 ÷ junior capital, so pay per unit of exposure does not move when
  depositors leave. A fee can respond only where capacity depends on the capital of the people who
  take the tail.
- **Exits concentrate the tail [registered].** A floor loss is visible months before it is absorbed
  at maturity. The junior exit notice is 14 days at deploy (`script/DeployFullSystem.s.sol:553`) and
  can be armed in advance (`contracts/Transmuter.sol:3521-3566`). In replays of the actual path and
  of the worst historical term path, a depositor who stayed lost up to 9.4 times its no-exit share
  under exits at par and up to 8.9 times under exits marked at the current price.
- **Whose capital [measured].** At multiple 10 with floor debt at 45 % of tranche capital and half
  the tranche junior: the guarantor's own stake loses 1.9–7.1 % a year on average and 100 % in the
  worst replay; every junior share (the guarantor's remaining shares and depositors who did not opt
  in alike) loses 0.02–0.28 % a year on average and 36–48 % in the worst replay; senior loses nothing.
- **Rates [registered, on a proxy].** See D10. Guarantors received 0.16–0.23 % of floor debt a year
  under FG-9. Under the earlier rule their worst loan cost them 0.7–1.7 % of the debt.
- **Called auctions [registered].** See A-4.

## Auction and quote rules

| ID | Rule | Source and evidence |
|---|---|---|
| A-1 | **Monthly bucket auction.** Each bucket opens with a commit window. Borrowers post an amount, a term and a maximum all-in premium, with collateral escrowed. Guarantors post sealed bids: cover offered, minimum premium, number of terms. At the deadline both sides freeze. The bucket clears at the lowest premium at which cover offered meets demand (FG-2). The full bid book is published after clearing. | **[owner]** direction 2026-11-01; design v2 §4 (review M1) |
| A-2 | **Rollover.** Loans that roll take part in the new bucket's auction at its clearing price. They receive cover before new borrowers. A loan rolls only if its LTV is at or under the FG-10 maximum at two separate oracle reads. If cover is short the loan converts (L-6). | Design v2 §4.9 (review H5, H9) |
| A-3 | **Standing quotes.** Between auctions a guarantor, its delegate or its vault posts quotes. A borrower pulls a fill in O(1). No push hook. (FG-4, FG-12.) | **[owner]** FG-4 stays; design v2 §4.4 (review M2) |
| A-4 | **Called auctions, no interim clock.** Between monthly rolls any borrower or guarantor may call an interim uniform-price auction of a bucket by committing an order. The auction clears after one commit window and one reveal window if both sides have orders. Passive stake joins only up to its stored release pace (A-5). The protocol sets no interim cadence. | **[owner]** ruling 2026-11-12 20:19 (more often than monthly only if it has measurable value to users). **[registered]** board Q69: a fixed weekly or daily auction with no reserve sells passive stake 18–20 points under fair value and adds 0.007 availability; with a reserve it adds 0.13; an hourly delegated quoter adds 0.26. Board Q77: refreshing the tail reference weekly or daily changes pay ÷ tail value by under 0.02. **[registered]** board Q81 simulated it in the Q69 bot world. A caller is a borrower with unfilled demand or a bot. With a seller reserve at the last clearing price and a release pace of 1.25 % of capacity a day, held-out: passive sellers sell 2–5 points under live quoting, half of that volume goes to bots, and the share of borrower demand filled in 24 hours rises by 0.22–0.24 for a minimum interval of 1 to 24 hours and by 0.09 for 72 hours. With no reserve bots call the auction and passive cover sells 14–17 points under fair value, 75–80 points with one bot. No called-auction setting beat an hourly delegate with a daily cap (5–9 points better than live quoting, robust in every scenario). Rules that follow: the caller's order is binding and at least the market minimum debt; a bucket is not called again inside a minimum interval (a clock of at most 24 hours costs 0.02 of availability against 1 hour and cuts calls from 141 to 19 a month); passive stake joins only with the reserve and the pace its owner stored (A-5). **[PENDING D5]** (the value of the minimum interval) |
| A-5 | **Release pace is the seller's setting.** A guarantor or a vault may set the largest share of its free stake that can be offered per auction and filled per 24 hours. The protocol enforces the stored setting against the guarantor's delegate and the vault's curator. The protocol sets no value. The app default is 3.6 % of the stake per day. | **[owner]** rulings 13:10 and 15:58 (no limit where only the chooser is at risk). **[registered]** Q71 rule (b) and Q69 **[post-hoc]** D1 for the 3.6 % figure. Under FG-14 the pace protects only people who opted in, so it is not a protocol rule |
| A-6 | **No protocol reference price.** The app may show a reference (the Deribit put, the last clearing price and its age, the quote ladder, each curator's record). No such value is an on-chain input to a premium, a reserve or a fill (FG-3). | **[registered]** Q55; Q71 "what the app may show" |

## Market rules (M-1 … M-6)

Owner direction 2026-11-12 20:48 (terms must be addable later, likely through curators;
"the Disco choosing risk params and our deployment vaults allow permissionless evolution").
All rows are **[design]** from board Q77 deviation D1 and board Q81. **[owner]** 2026-11-13 15:35 approved terms as market records and ruled that wider terms must not be capped by the launch records for ever. M-6 is the proposed rule for that and AWAITS OWNER APPROVAL. Until it is approved, M-3 is the builder default.

| ID | Rule | Source and evidence |
|---|---|---|
| M-1 | **Markets come from a factory.** Anyone may create a market record through the floor-market factory. A record is immutable and its id is the hash of its fields. The factory approves no terms and ranks no market. | Pattern 4 of `knowledge/dynamism-playbook.md`; code precedent `DeploymentVaultFactory.createVault` (`contracts/vaults/DeploymentVaultFactory.sol:138`, `bc943889`) |
| M-2 | **Any terms with opted-in capital only.** In any market a fill whose tail cover is zero is allowed: its whole lock is escrow, the seller's stake and opted-in backers. The protocol sets no limit on such a market's LTV or term, with one exception that protects ordinary borrowers and the shared LiqQueue: the record's maximum LTV is at most the asset's `Collateral.currentMaxLTV` at creation and at each fill, so a floor loan never starts above what an ordinary loan may borrow. A slash gap in such a market still falls on the backing tranche (FG-7). | **[owner]** frame 13:10 (no limit where only the chooser is at risk). Code: `contracts/Collateral.sol:376-392`. **[registered]** Q77 terms grid: gross loss is 0.2–1.0 % of debt a year at the launch records and 4–24 % at 60–75 % LTV, so wide terms must not reach people who did not choose them |
| M-3 | **Tail cover only inside the envelope.** A fill may use tail cover (FG-14) only in a tail-eligible market. A market is tail-eligible if a launch record of the same asset and the same backing tranche has a maximum LTV and a maximum term that are both at least its own. Its tail fee per unit of tail cover per year is at least that of the launch record's current bucket (FG-16), also when its own auction cleared lower. | **[construction]** at an equal term a lower maximum LTV makes the tail worth less per unit of tail cover: a put is worth less at a lower strike. For a shorter term the same holds only as a measurement on the Q77 terms grid (BTC 45 %/3 m against 45 %/6 m), not by construction. **[registered]** Q77 terms grid (deviation D1): at multiple 2 the measured tail is zero for BTC up to 60 %/6 m, but 0.3–1.1 % of floor debt a year for ETH at 45–60 %/6 m and up to 2.5 % at 12 months, against zero at the launch records |
| M-4 | **The tail bound is per asset.** FG-17 counts the tail cover of every tail-eligible market of an asset together. | FG-17 |
| M-5 | **Widening the envelope.** Under M-3 it is not possible. **[owner]** 2026-11-13 15:35 rules that out as a permanent state. M-6 replaces M-3 when approved. **[PENDING D11]** | Board Q77 deviation D1 (a Disco-style staked vote fails: Disco stakers take no floor loss, register row G17). Board Q81 (M-6) |
| M-6 | **Attachment rule. AWAITING OWNER APPROVAL.** In any market, a fill may use tail cover only if the seller layers pay every loss until the sale proceeds of the collateral are below `(1 − D)` of the collateral value at origination: `tail cover ≤ (1 − D) × debt ÷ LTV at origination`. D is the tier of the tail book that supplies the cover (FG-18). It is chosen by the depositors who take that tail, per asset, and they also choose the longest term they back. The rule needs no launch record, no price history and no volatility. With it the tail per unit of tail cover is the same at every LTV: a wider LTV needs more seller stake, not a deeper tier. | **[construction]** the tail of a loan is `max(0, (1 − D) × collateral value − proceeds)`: a put on the collateral struck at `(1 − D)`, whatever the LTV. **[registered]** board Q81, grid of BTC and ETH at 30–75 % LTV and 3–12 months: measured tail per unit of tail cover is equal across LTV to four digits. No single D passed every cell: BTC needs D of 75 % at 3 and 6 months and 90 % at 12 months; ETH needs 85 % at 3 months and more than 90 % at 6 and 12 months. So D cannot be one protocol constant. The launch records imply D of 75–79 % at multiple 2 and 57–62 % at multiple 10. With no rule a seller at 75 % LTV and multiple 10 to 20 passes a tail worth 54–283 % of its own stake a year to the tranches (risk-neutral; 72–257 % measured). Eight other assets: at D of 75 % three of eight exceed 0.25 % of floor debt a year; at 85 % none does |

## Stake wrapper rules (W-1 … W-8)

Owner ruling 2026-11-12 20:19: "I would add a wrapper for the Transmuter just to start the
ability to basically stack risk. That should be a primitive." All rows are **[design]**
(board Q77 part C): specified from the Transmuter at `bc943889`, not built and not tested.

| ID | Rule | Source |
|---|---|---|
| W-1 | **The wrapper is the tranche depositor.** A stake wrapper holds tranche shares of one asset and one seat in its own name and keeps a share ledger for its holders. The stake stays in the tranche, earns the tranche's revenue and takes the tranche's ordinary bad debt: a slash lowers the value of every wrapper share with no call to the wrapper. | **[owner]** rulings 16:57 (no fence) and 20:19. Code: `contracts/vaults/TrancheVault.sol:14-21` ("the wrapper IS the depositing tranche user"); `contracts/Transmuter.sol:932-963` |
| W-2 | **Pledges.** A holder may pledge value of its wrapper shares to a registered consumer (the floor module, a backer registry, a later product). A pledge is `HARD` (the consumer may lock it and draw it) or `SOFT` (the consumer may draw only value that no `HARD` pledge holds). One stake may carry several pledges: that is the risk stacking. | **[owner]** ruling 20:19. Code precedent: one stake backs several LiqQueue legs in full (`contracts/Transmuter.sol:2607-2636`) |
| W-3 | **No double pledge.** The sum of a holder's `HARD` locks is at most the value of its shares at the time of each new lock, net of the tranche's pending bad debt. A second `HARD` lock on value that is already locked reverts. | FG-5, FG-14; `inv_wrapper_hard_locks` |
| W-4 | **No exit under a lock.** Withdraw, transfer, a seat switch and a `SOFT` draw revert if they would leave the holder's share value below its `HARD` locks. Wrapper shares do not transfer while any pledge is open. | FG-5; `inv_stake_lock`. Code: the Transmuter has no lock hook (`contracts/Transmuter.sol:1640-1672`, `:3246`), so the lock lives in the wrapper |
| W-5 | **No escape from a slash.** The wrapper holds nothing outside the tranche except what a consumer drew. It cannot move stake out of the tranche while a pledge is open, and it has no path that pays a holder ahead of a tranche slash. After a slash a lock is worth less; the lock does not rank before the slash. | **[owner]** ruling 16:57; FG-5; `inv_locked_stake_takes_ordinary_loss` |
| W-6 | **Consumer draw.** A consumer draws a holder's pledged value by a wrapper call that exits the tranche for exactly that value, burns that holder's wrapper shares and pays the consumer. The share price of every other holder and of every other tranche depositor does not move. A junior exit needs an executed exit budget. The wrapper keeps an executed budget at least as large as its `HARD` locks, and a new `HARD` lock on junior-seated stake is allowed only against stake that already has budget. The wrapper uses that budget at once only for a consumer draw, which pays a loss. A holder's own exit waits the wrapper's own notice period, which is at least the Transmuter switching period, so a wrapper holder never leaves faster than a direct junior depositor. | Code: `exitVault` caller rule and intent gate (`contracts/Transmuter.sol:1653-1672`, `:3936-3962`); an executed intent credits `intentBudget` with no expiry (`:3544-3565`); 7-day floor (`contracts/lib/Constants.sol:108`). No Transmuter change is needed. FLAG: the same code lets any junior depositor pre-arm a standing exit budget today, which empties the 7-day gate. Not tested; reported on the board (Q77) |
| W-7 | **Never blocks the cascade.** No wrapper state is read by `absorbFromJunior`, `absorbFromSenior`, `assignBadDebt` or the Cdp cascade. A wrapper cannot revert, delay or reorder a slash. | Code: the slash functions touch only `total_staked` (`contracts/Transmuter.sol:932-1018`); `Cdp._absorbBadDebt` wraps each absorber in try/catch (`contracts/Cdp.sol:2931-3040`) |
| W-8 | **Open to builders.** Anyone may deploy a wrapper from the factory template and register a consumer for its own holders. A consumer can reach only value that a holder pledged to it. The protocol approves no product, sets no fee and runs no wrapper. Per-user Transmuter features (LiqQueue legs, refill claims, points) are passed through by the wrapper to its holders pro rata. | **[owner]** ruling 20:19 ("that should allow other people to learn how to wrap Transmuter stake"); frame 13:10 |

What the Transmuter exposes today (`bc943889`), which is enough for W-1 to W-8 with no
Transmuter change: `enterVault`, `exitVault` (the wrapper is the user), `requestTrancheUpdate`,
`requestSwitch` / `executeSwitch` and the `intentBudget` they credit, `userTranches`,
`userStakeCdt` (`:2684`), `previewSettledBalance` (`:2246`), `trancheTotalStaked` (`:1030`),
`addRevenue` (`:2978`), `claimRefill` (`:1211`), `toggleLqBid` (`:2637`). What the floor
tail needs and the wrapper cannot give: a caller of `absorbFromJunior` and `absorbFromSenior`
other than the cascade. That is the Cdp floor entry of FG-8.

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
| L-8 | **Rates.** FG-9. The floating rate A of an asset is a cumulative index of the Cdp adaptive rate. The Cdp advances it inside the rate refresh with the rate that applied since the last refresh. All debt accrues from that index, except the fixed leg of a floor loan. No such index exists at `bc943889`. | **[owner]** ruling 2026-11-13 15:35: "all debt floats, except fixed-rate loans"; a loan that keeps its draw-day rate for life is a defect (board R58). **[owner]** option B and ruling 2026-11-12 20:19; design v2 §5; re-check 2026-11-06 fix F2. **[design]** board Q77 |
| L-9 | **Recall reserve.** Cover locked in an asset's tranches must leave a share r of tranche inventory unlocked for recall conversion. It is an origination cap. Design value: r = min(1, 0.55 × C/K), C = deployed carry debt, K = tranche inventory. Tail cover counts as locked for this rule. | Design v2 §7 (review M4), `recall_overlap_sim.md`. The 0.55 is a fitted constant: see "Constants audit" |
| L-10 | **Cover counts the CDT leg of the tranche only** while the USDC breaker (T25) is closed. | Design v2 §7 (review M3) |

## Constants audit

Owner frame (2026-11-12 13:10): a fixed number with no supply side, demand side and
discovery mechanism is a defect to flag. "Chooser" means the party at risk sets it.

| Number | Value | Set by a market or a chooser? | If not: why fixed, or what is wrong |
|---|---|---|---|
| Premium | — | Market: bucket auction, live quotes | — |
| Backing fee | — | Market: seller and backer agree | — |
| Curator fee, curator own-stake share | — | Chooser: declared by the curator, accepted by depositors | — |
| Multiple (debt per unit of own stake) | — | Market: it follows from the backing a seller attracts and the tail fee it will pay | — |
| Tail fee | Clearing premium × tail cover ÷ maximum shortfall | By construction, from a market price: the bucket's own clearing premium | Not a free constant. It over-pays the tail by 1.4 to 17 times in the Q77 runs. That makes leverage self-limiting. A market price for the tail would need a second market (a ladder of lower LTV bands); see D7 |
| Tail bound x | Not set | No | FLAG. Board Q81: it protects at the fill only, because junior stake can leave before a visible loss is absorbed. **[owner]** 2026-11-13 questions it. Proposed replacement: the tail book (FG-18), in which each pledger sets its own exposure. **[PENDING D6]** |
| Attachment tier ladder (FG-18, M-6) | Not set | The pledgers choose a tier. The ladder itself is a grid | A grid of places, like the LiqQueue premium slots. Fix its step from a gas measurement. No tier value is a protocol risk setting |
| Tail-book ask | — | Market: each pledger's ask, lowest first, pay-as-ask | — |
| Called-auction minimum interval (A-4) | Not set | No | A clock against repeated calls. Board Q81: any value up to 24 hours costs at most 0.02 of availability. Needs a value before deploy |
| Tail-fee release | 80 % junior, 20 % senior | Derived from the revenue split (junior 64, senior 16) | Not scored. It follows who is hit first |
| Quote lifetime, fill cap per 24 h, minimum premium, quote size | — | Chooser: guarantor bounds (FG-12) | — |
| Release pace | App default 3.6 % a day | Chooser (A-5) | The 3.6 % is an app default, not a protocol constant |
| Maximum shortfall factor | 1 + F × T | Derived from the loan's own rate and term | Not a free constant |
| LiqQueue discount at the walk | — | Market: LiqQueue bids | — |
| Maximum LTV | BTC 45 %, ETH 40 % in the launch records | The creator of a market record (M-1), inside M-2 and M-3 | **[owner]** for the launch records. Under M-1 … M-5 (awaiting approval) it is a field of a market record, and the launch values bound only the markets that use tail cover |
| Maximum term | BTC 6 months, ETH 3 months in the launch records | Same | Same |
| Bucket width | One calendar month | No | **[owner]**. A shared clock: bids must meet in one bucket |
| Grace | 8 hours | No | **[owner]**. Equal to the liquidation timer, so one clock serves both |
| Commit window and reveal window | Not set | No | Clocks. No value and no source exist. Must be fixed before deploy |
| Late-cancel fee (design §4.2: "a cancel after the deadline pays a fee") | Not set | No | DEFECT: a fee with no payer-payee rule. Proposed: the cancelling side forfeits its own bid deposit to the other side of the book. Needs a ruling before code |
| Skip cutoff before a roll | 7 days | No | A clock (design §8). It equals the Transmuter switching-period floor |
| Rollover: two oracle reads | Spacing not set | No | A clock against a one-block price. No value exists |
| Conversion margin (design §4.8) | Not set | No | DEFECT: the design says "minus a margin" with no number. L-6 uses no margin. A margin would need a source |
| Floor-reserve slice | 10 % until a σ-scaled target | No | Removed in revision 2. It was a fixed slice with no market. The tail escrow of FG-16 is the only premium-funded layer after the escrow |
| Layer split | About 80/20 | — | Removed. Replaced by the declared backing fee |
| Recall reserve factor | 0.55 | No | FLAG: fitted in one simulation. It protects carry borrowers' recall conversion, who did not opt in to floors, so a rule is justified. The number needs an owner ruling before deploy, or a formula on live recall data |
| Gap-account size (FG-9) | Removed | — | Revision 4: sellers never pay the rate gap, so no account exists. Lenders carry the shortfall (D10) |
| Stress rule on the multiple, drawdown brake, bucket cap, first-loss minimum | σ-scaled | — | Removed (see "Earlier rulings that revisions 2 and 3 change") |
| `MAX_QUOTE_LIFETIME` (Q69), `CURATOR_MAX_MULTIPLE` (Q71), 3.6 % daily clause (Q71) | 6 h, 3 or 5, 3.6 % | — | Not adopted. Each protected the tranches under the old layer 5. Under FG-14 they protect only choosers |
| Interim auction clock (A-4) | None | Participants | Revision 3 has no interim clock: an auction is called by a participant (A-4) |
| Premium tick of the auction | Not set | No | A gas bound: clearing walks the ticks. Fix it from a gas measurement, as board Q68 did for the LiqQueue grid |

## Decisions

Each open decision says what the thing is, what exists today, what would change, and what
each option costs. The full text with the numbers is in `triccs/membrane-board`
`knowledge/q77-paid-tranche-tail.md`.

**Answered by the owner on 2026-11-12 20:19 (board entry "OWNER RULINGS + PROCESS FAULT Q76–Q78").**

| ID | Decision | Answer | Where it is in this file |
|---|---|---|---|
| D1 | Who pays a floor shortfall that the seller layers cannot pay | The asset's junior tranche, then its senior tranche, also for the slash gap. The tranches are paid for it, or the risk is bounded | FG-1, FG-7, FG-8, FG-16, FG-17 |
| D2 | How the floor modules reach stake and loans inside the Transmuter and the Cdp | A wrapper for Transmuter stake as a general primitive for stacking risk on lender stake. The Cdp gets the floor hook, with the size work | W-1 … W-8, L-8, FG-8 |
| D3 | The lender leg of the fixed rate | Built into the Cdp before deploy. Six months of rate risk on lenders is not acceptable | FG-9, L-8 |
| D5 | Interim auctions | More often than monthly only if it has measurable value to users. Code size is not the constraint | A-4 (the measured value is small; the default is a called auction with no clock) |

**Answered by the owner on 2026-11-13 15:35 (board entry "OWNER RULINGS Q80–Q85").**

| ID | Decision | Answer | Where it is in this file |
|---|---|---|---|
| D4 | Junior-seated stake as a seller layer | It counts | FG-14 |
| D7 | The tail fee rule | The capacity share is fine | FG-16 |
| D8 | Whether ordinary variable debt floats | All debt floats, except fixed-rate loans | L-8 |
| D9 (part) | Market records and the envelope | Terms are market records. Wider terms must not be capped by the launch records for ever | FG-10, M-5, M-6 |
| — | Pooled or per-seller first-loss stake | Per seller. Pooled stake creates moral hazard | FG-7, FG-14 |
| — | Who pays when the fixed rate is below the floating rate | Not the guarantors | FG-9 |

**Open.**

| ID | Decision | Builder default in this file |
|---|---|---|
| D5 | The minimum interval of a called auction (A-4). Board Q81 gives the cost of 1, 6, 24 and 72 hours | Not set. 24 hours is the measured upper end with no loss of availability |
| D6 | The tail bound x of FG-17 and who may change it | No value. Board Q77 gives the junior loss in the worst replay for x = 0.25, 0.5 and 1 |
| D10 | The lender shortfall under FG-9. When the floating rate is above the fixed rate, lenders receive the fixed rate on floor debt. Board Q81 on a rate proxy smoothed at the Cdp's speed: 0.4–0.9 % of floor debt a year on average, and in the worst half-year lenders receive 80–88 % of the floating interest on that debt (0.5–1.0 % of the floor debt; 0.05 / 0.2 / 0.5 % of tranche capital when floor debt is 5 / 20 / 50 % of it). Options: accept it; a buffer that holds the sellers' excess and tops lenders up first; a fixed rate above the floating rate at the fill by a spread the auction sets | The rule as ruled, settled once per loan. No buffer |
| D11 | The tail book (FG-18) and the attachment rule (M-6), as one decision. It moves most of the tail from every junior depositor to depositors who pledge to a tier, and leaves the remainder on junior then senior. It replaces M-3 and makes FG-17 unnecessary | Not adopted. FG-16, FG-17 and M-3 stay the builder default |

## Interaction with other rules

- **Bad-debt waterfall.** `specs/BAD_DEBT_WATERFALL.md` is unchanged for ordinary bad debt.
  A floor tail enters at its junior step, after the seller layers and the tail escrow, and
  skips the reserve and Disco steps (FG-7, FG-8). Guarantor and backer stake takes the
  ordinary cascade like any tranche stake.
- **Other opt-ins on the same stake.** A depositor may also opt in to LiqQueue legs. A
  LiqQueue draw (`Transmuter.drawForLiquidation`) must respect the cover lock (FG-5).
- **Smoothing and floating index.** The floating rate A (FG-9) reads the Cdp adaptive rate.
  FG-9 holds for any smoothing value. The index must be advanced inside the Cdp rate refresh
  with the old rate, or a late touch books the whole interval at the new rate (re-check
  2026-11-06, N2).
- **Revenue split while a senior hole is open.** All revenue then refills the hole first
  (`specs/BAD_DEBT_WATERFALL.md` §5.2). Tail-fee releases through `addRevenue` do not pass
  the RevenueDistributor. Whether they should also refill a hole first is not decided.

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

- Board (`triccs/membrane-board`): Q42 (2026-11-01 task, owner directions, the 2026-11-06
  rulings); Q55 (2026-11-09); Q58 (2026-11-09 owner instruction); Q63 (2026-11-10); Q69, Q71,
  Q73 (2026-11-12); owner entries of 2026-11-12 (Q64–Q69 rulings; 13:10 frame; 15:58
  rulings; 16:57 rulings; 20:19 rulings); Q75 and Q77 (registration and result, 2026-11-12);
  owner entry of 2026-11-13 15:35 (register section 16); Q81 (registration and result, 2026-11-13);
  `knowledge/owner-rulings-register.md` rows G5 to G21.
- `triccs/membrane-board` `design/FLOOR_LOAN_DESIGN.md` §2–§10;
  `knowledge/q55-floor-premium.md`, `q63-fg4-carryover.md`, `q69-guarantor-flows.md`,
  `q71-guarantor-isolation.md`, `q73-guarantor-leverage.md`,
  `q75-guarantor-fixed-loan-spec.md`, `q77-paid-tranche-tail.md`;
  `design/Q77_PAID_TRANCHE_TAIL_PREREG.md`, `design/q77-sim/report.txt`.
- `triccs/membrane-solidity` at `bc943889` (read-only): `contracts/Transmuter.sol`
  (`absorbFromJunior`, `absorbFromSenior`, `drawForLiquidation`, `exitVault`, `addRevenue`),
  `contracts/Cdp.sol` (`_absorbBadDebt`, the rate segments, `_refreshAdaptiveRate`),
  `contracts/vaults/TrancheVault.sol`, `specs/BAD_DEBT_WATERFALL.md`,
  `audit/size-baseline.txt`.
