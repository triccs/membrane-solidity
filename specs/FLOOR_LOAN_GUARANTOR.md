# Floor loan and guarantor rules (FG-1 … FG-30)

**Status:** PRE-CODE rule register, revision 6 (2026-11-17, board Q91). Revision 6 applies the owner rulings of
2026-11-17 21:06 (`triccs/membrane-board` `knowledge/owner-rulings-register.md` section 18) and the research result Q91.
The owner ruled: no new fixed-rate draw while stress is on (FG-28), and a fixed-rate router is wanted only as "someone can
add a fixed-rate loan mechanism that could rival ours", never as a way to give oneself a cheap loan (FG-29). Board Q91 read
PR #39 and found that nothing in the Cdp bounds the fixed rate from below, so the lower-of-fixed-and-floating rule of FG-9
lets a borrower that backs its own loan fix a rate of 1 wei a year. FG-29 (the router and its two modes) and FG-30 (the
draw floor) close that. **The details of FG-29 and FG-30 are a design from Q91 and AWAIT OWNER APPROVAL.** FG-28 is ruled.
No Solidity was edited for revision 6: the predicates named in FG-28 to FG-30 are not written yet. Earlier text follows.
Revision 5 (2026-11-15, board Q86) applied the owner rulings of
2026-11-15 14:34 (`triccs/membrane-board` `knowledge/owner-rulings-register.md` section 17) and the research result Q86.
The owner ruled: stake that backs a loan is locked for the loan (FG-21); its revenue is held to the end of the period
(FG-22); a secondary market may open for locked positions (FG-25); the layers "first loss, backers, tail book" become one
Disco-like risk ladder (FG-19, FG-20, FG-23); an uncovered tail never reaches the Disco MBRN flow (FG-24); fixed-over-floating
interest is split pro rata on each payment (FG-9); the capacity-share tail fee is not worth offering (FG-16); lenders
receiving 80–88 % of floating interest in the worst half-year is acceptable (D10). The details of FG-19, FG-20, FG-23,
FG-25, FG-26 and FG-27 are a design from Q86 and AWAIT OWNER APPROVAL: each row says which part is ruled and which is not.
Until they are approved, FG-7 steps 2 to 4 and FG-14 stay the builder default for who sells cover. Earlier text follows.
Revision 4 (2026-11-13, board Q81) applied the owner rulings of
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
| Start value | The oracle value of a loan's collateral at origination: `debt ÷ LTV at origination`. |
| Band | Band k of a loan is the slice of its possible loss that is paid when the sale proceeds of its collateral are between (k − 1) % and k % of the start value. The bands of a loan run from 1 up to `owed ÷ start value`, and they sum to the maximum shortfall. |
| Rung | Rung k of an asset's ladder is where stake that covers band k of that asset's loans stands. Its floor LTV is k %. Its attachment fall is D = 1 − k %. One ladder per collateral asset (FG-19). |
| Span | Adjacent rungs that one stake covers with the same dollars of cover in each. |
| Position | Stake filled for one loan on one span: its lock, its held revenue and its duty to pay. It is the unit that settles and the unit that can change owner (FG-25). |
| Ask | The pay a staker requires per dollar of cover per year (FG-27). |
| Held revenue | The ask paid for a position, and its share of the rate excess, kept in CDT by the floor module until the loan settles (FG-22). |
| Sink | Where a loss goes that the rungs of a loan cannot pay: the asset's junior tranche, then its senior tranche (FG-24). |
| Rate taker | A depositor who opted in to carry the gap between the fixed and the floating rate of a loan, with a locked margin (FG-26). |
| Router | The one contract wired into the Cdp as its fixed-rate module. It holds no pricing. Books register in it (FG-29). |
| Book | One fixed-rate loan mechanism that draws through the router: the floor module of this file, or one that a third party added (FG-29). |
| Mode H, mode W | The two rate-leg modes of a position, fixed at its draw. H: the house rule of FG-9, lenders carry the gap. W: whole pool, the book's margin pays the gap (FG-29). |
| Gap owed | For one position: floating interest accrued − fixed interest accrued + excess already paid to the router − gap already paid to the pool, floored at zero (FG-29). |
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
| **FG-9** | **Borrower rate fully fixed; lenders earn the lower of fixed and floating; sellers receive the excess and never pay.** The borrower pays the all-in rate fixed at the fill for the whole term: the fixed base rate B and the premium. A change in the floating rate A never changes the borrower's payment. Floor debt accrues interest in the Cdp at A, from a per-asset cumulative index of the adaptive rate. The legs settle once per loan, at repayment or settlement. If the borrower's fixed base interest is more than the accrued floating interest, the revenue split receives the floating interest and the excess goes to the book's escrow for the sellers. If it is less, the revenue split receives the fixed base interest and the rest of the floating interest is written off the interest ledger. Sellers are never charged the difference. The borrower is never charged it. No tranche is slashed for it. Lenders therefore carry the shortfall when the floating rate is above the fixed rate: see "What Q81 measured" and decision D10. **Revision 5 ([owner] 2026-11-15):** the excess is split pro rata on EACH interest payment, not once per loan: "fixed 5, floating 4: four fifths to the pool, one fifth to guarantors". With fixed at or under floating the whole payment goes to the pool. Fixed-rate debt pays no stress surcharge. The guarantors' part is held revenue (FG-22). PR #39 as built pays the pool first on a partial payment (`contracts/Cdp.sol:4188-4199` at `113d4e2`): that is to be changed. Under the ladder the excess is shared by the loan's positions pro rata to their cover **[design, PENDING D13]**, or goes to rate takers if FG-26 is adopted. | **[owner]** ruling 2026-11-13 15:35: "I'm not sure guarantors should be paying the difference of the floating rate; they just don't get paid any extra, so if fixed is ever under floating, it all goes to the normal revenue distributor. If it's ever over, the excess goes to the guarantors." It replaces the "guarantors pay the gap" half of **[owner]** direction 2026-11-01 (option B) and revision 3 FG-9. **[owner]** ruling 2026-11-12 20:19 (lender earnings on fixed-rate debt are built into the Cdp before deploy) stands. Its second half ("six months of rate risk on lenders is not acceptable") is not met by this rule: **[registered]** board Q81 measured the shortfall. Settlement once per loan is **[design]** (Q81): it nets a loan's good and bad periods before any excess is paid. Code facts (`bc943889`): no Cdp segment is re-rated after its draw (`contracts/Cdp.sol:1903-1915`, `:5141-5153`); the write-off path exists (`settleRevenue`). **[PENDING D10]** | `inv_borrower_rate_fixed`, `inv_rate_leg_pro_rata` (per payment, revision 5), `inv_rate_leg_owner_rule` (the same rule over a whole loan; `inv_rate_leg` is deprecated) |
| **FG-10** | **Launch market records.** A floor loan belongs to one market. A market is an immutable record: (collateral asset, maximum LTV at origination, maximum term, backing tranche asset). The floor module reads a loan's limits from its market record, never from a constant. Two records exist at launch: (BTC, 45 %, 6 months, BTC tranches) and (ETH, 40 %, 3 months, ETH tranches). Maturities are monthly buckets. One collateral asset and one fixed debt per floor position. New records are created under M-1 … M-5. | **[owner]** design §3 (Q42), confirmed 2026-11-09, for the two launch records. **[owner]** direction 2026-11-12 20:48: "I would like to be able to add other floor-loan terms in the future, likely through the curators." The record form is **[design]** (board Q77 deviation D1, `knowledge/dynamism-playbook.md`). **[owner]** 2026-11-13 15:35: terms are market records, and wider terms must not be capped by the launch records for ever. The rule that admits wider terms to tail cover (M-6) AWAITS OWNER APPROVAL. | `inv_market_terms`, `inv_launch_records`, `inv_tail_eligible` |
| **FG-11** | **Walked collateral is sold, not held.** Walked collateral is sold through the LiquidationEngine and the LiqQueue. Sellers receive stables and never hold BTC or ETH. | **[owner]** ruling 2026-11-06 (walk settlement, final). | STRUCTURAL (review gate) |
| **FG-12** | **Delegated quoter.** A guarantor may authorise any address (a bot, a vault, a keeper) as a delegate for a bucket key, with scope `CANCEL` (cancel the guarantor's quotes) or `QUOTE` (post, revise and cancel them). The delegate acts only inside bounds that the guarantor stored on chain: a minimum premium, a maximum size per quote, a maximum quote lifetime and a maximum fill per 24 hours. A bound of zero means "no bound" for the lifetime and the fill cap. The protocol sets no value for any bound. A delegate cannot move, withdraw, lock or re-assign stake, change a bound, change a backing term, or bid in a bucket auction. The guarantor can revoke a delegate and cancel every quote it posted in one transaction, effective in the same block. The protocol runs no delegate and pays none. | **[owner]** ruling 2026-11-12 (Q64–Q69 entry: no founder-run quote bot; third parties may build one) and the Q75 task ruling 2. **[registered]** board Q69 (the hourly delegated quoter is the one flow that passed; a minimum premium is a weak bound, the fill cap and revocation are the strong ones). **[post-hoc]** Q69 D2 (the cancel-only keeper), confirmed by a registered Q71 run. | `inv_delegate_within_bounds` |
| **FG-13** | **Self-backed cover.** A guarantor may supply the whole cover lock from its escrow and its own stake. Its tail cover is zero, so it pays no tail fee and uses none of the tail bound. The protocol sets no daily limit, no quote lifetime, no fill cap and no minimum premium for it. The stake stays in the tranche (FG-5). The whole premium belongs to that guarantor after settlement. A slash gap on self-backed cover is paid as tail (FG-7). | **[owner]** ruling 2026-11-12 15:58 ("ship self-backed without the limit"). **[owner]** ruling 20:19 (the slash gap goes to the tranches). **[registered]** board Q71, Q73, Q75. **[registered]** board Q77: with the worst historical term return imposed and a junior slash of up to 50 % the slash gap of self-backed cover is zero; with the junior tranche wiped out it is 32–47 % of the open floor debt. | `inv_cover_lock`, `inv_fill_counts_net_stake` |
| **FG-14** | **Leveraged cover.** Cover that is not self-backed is leveraged cover. Its lock has four sources: the book's escrow, the seller's own stake, stake of backers who opted in to that seller (each up to its commitment), and tail cover from the asset's tranches. Tail cover is allowed only with its fee (FG-16) and inside the bound (FG-17). A fill that cannot make the lock whole reverts. This holds for every seller: a by-hand quote, a delegate's quote, an auction bid and a vault alike. The protocol sets no multiple, no minimum own stake, no bond, no backing fee and no limit on backers. Before a backer opts in, the seller declares on chain: the minimum of escrow plus own stake per unit of debt, the fee it pays its backers, and any limit it sets on its own fills. A declared term changes only for cover sold after the backer's next exit point. Stake is counted at its value net of the tranche's pending bad debt at the fill. Stake of an opted-in guarantor counts as a seller layer in either seat, junior or senior. | **[owner]** ruling 2026-11-13 15:35 (junior-seated stake of opted-in guarantors counts as cover; no pooled first-loss stake, because it creates moral hazard: per-seller layers stand). **[owner]** ruling 2026-11-12 16:57 (opted-in backing; no fixed multiple cap; no bond-for-leverage). **[owner]** ruling 20:19 (the tranches are again the last layer; backed loans must scale beyond peer-to-peer). **[registered]** board Q73 (a bond cannot scale leverage; with a free tail a seller who is also the borrower takes 26–35 % of its stake a year at multiple 10). **[registered]** board Q77: measured tail losses at multiple 10 are 0.03 to 0.31 % of floor debt a year per loan, and zero when first-loss stake is pooled across open buckets, so a full lock from opted-in stake was never required by the loss data; it was required only by the line "zero for non-opted depositors at a collateral price of zero". | `inv_cover_lock`, `inv_backing_opt_in`, `inv_declared_minimum`, `inv_fill_counts_net_stake` |
| **FG-15** | **Guarantor vaults.** A guarantor vault is a guarantor contract minted by the vault factory. Its depositors opt in by depositing. The vault holds their stake in the asset's tranche through the stake wrapper (W-1 … W-8, FG-5). A curator sets its quotes and bids. At creation the curator declares, immutably: the asset, the seat, the sale mode (`AUCTION_ONLY` or `QUOTING`), the fee rate, the minimum share of the vault that is the curator's own stake, and the release pace (the largest share of free stake the vault may offer per auction or per 24 hours). The curator's own stake pays the vault's floor losses before any depositor's stake. The fee is a share of a book's settled profit. It is never taken on premium volume and never on a book that settled at a loss. A depositor's stake covers only books opened while it was in the vault, and leaves when those books have settled. The protocol sets no fee, no curator stake size and no release pace, and runs no vault. | **[owner]** frame 2026-11-12 13:10 ("add a curator for guarantors"; passive and active users are both first-class). **[registered]** board Q71. **[post-hoc]** Q71 D4 (curator classes) and Q73 (a curator selling its vault's cover to itself at a premium of zero takes 59–232 bp of risk-neutral value per unit of debt, BTC 6 m). Vintage accounting is from Q71 (not simulated). | `inv_curator_first_loss`, `inv_vault_fee_on_settled_profit`, `inv_vintage_isolation`, `inv_release_within_setting` |
| **FG-16** | **Paid tail. `[superseded when FG-19 is approved]`** **[owner]** 2026-11-15: the capacity-share fee "removes the leverage and pays the guarantor less than 1:1, so it is not worth offering"; supply and demand should price the tail. Under the ladder every rung is paid its own ask (FG-27) and this rule has no use. Text of revision 4: At a fill with tail cover C on a loan with maximum shortfall S, the fill pays a tail fee of at least `clearing premium of the bucket for the term × C / S` into the book's tail escrow. The clearing premium is the bucket's current auction price (FG-2), not the fill's own premium, so a seller who is also the borrower cannot set its own fee. The tail escrow pays that book's tail first (FG-7 step 4). When the book settles, what is left is released as tranche revenue of the asset: 80 % to junior and 20 % to senior, the ratio of their shares of the revenue split. Disco receives none of it. The fee is a floor: when the tail bound is full, fills that offer a higher tail fee are served first. | **[owner]** ruling 2026-11-12 20:19 (the tranches are paid for the tail). **[construction]** a put price is convex in its strike and zero at strike zero, so the value of the tail is at most `C / S` of the value of the whole put: the fee never under-pays the tail while the clearing premium is at least the value of the put. **[registered]** board Q77: pay ÷ risk-neutral tail value was 1.36 to 17 on dev and held-out at multiples 2 to 10; a seller who is also the borrower loses 3–32 % of its stake a year; with this fee a risk-neutral seller chooses leverage only when the premium is 1.4–2.7 × fair value. **[post-hoc]** the 80 : 20 release and the higher-fee-first rule were not scored. Release uses `Transmuter.addRevenue` (`contracts/Transmuter.sol:2978`, `bc943889`). **[owner]** 2026-11-13 15:35: the tail fee by construction (capacity share) is fine. **[registered]** board Q81: at this fee 0 % of fills at multiples 2 and 3, and 0.1–2.3 % at multiples 5 and 10, would choose tail cover over self-backing. So the fee is a safe floor and it does not let the people who take the tail set its price. FG-18 adds that. | `inv_tail_fee`, `inv_tail_escrow_conserves` |
| **FG-17** | **Bounded tail. `[superseded when FG-19 is approved]`** Under FG-20 no loan opens with an uncovered band, so nothing is left to bound. Text of revision 4: The total tail cover open in an asset is at most x × that asset's junior tranche capital, checked at every fill that adds tail cover. x is at most 1, so at a collateral price of zero for every open loan the tails of leveraged loans cannot reach the senior tranche unless a slash also happened. Tail cover is counted at a collateral price of zero: the rule reads no volatility and no price. A fall in junior capital after a fill stops new leveraged fills. It does not close open loans. | **[owner]** ruling 2026-11-12 20:19 ("we have to ensure that the risk the non-opted-in lenders are taking is not insane"). **[construction]** the bound is an identity at the fill. **[registered]** board Q77: no fee covers a crash replay above multiple 2 (the worst historical term return costs up to 16 % of open floor debt at multiple 3 and up to 39 % at multiple 10, against 2–15 % of fees in 12 months), so above multiple 2 the tail is bounded, not paid for; with x = 0.25 / 0.5 / 1 that replay costs the junior tranche at most 4 / 8 / 17 % of its capital at multiple 2 and 13 / 26 / 53 % at multiple 10. **[registered]** board Q81: the bound holds at the fill only. A junior exit pays `total_staked ÷ supply` with no mark for a loss that is expected and not yet absorbed (`contracts/Transmuter.sol:1707-1716`, `bc943889`), and an armed depositor exits at once (`:3521-3566`). In crash replays a depositor who stayed lost more than 1.25 times its no-exit share in 132 of 149 dev cases, and up to 9.4 times, and exits put up to 46 % of senior capital at loss that no-exit would not. A mark at the current price did not stop it (95 of 149 cases fail). Only a lock for the term of the book does. **[owner]** 2026-11-13 15:35 asks why junior tails need a bound. The value of x is **[PENDING D6]**. Proposed replacement: FG-18. | `inv_tail_bound` |
| **FG-18** | **Tail book. `[superseded by FG-19]`** **[owner]** 2026-11-15: "a tail book is just another layer behind senior guarantors … the tail book becomes the 'D Disco'". The tail book is the deep rungs of the ladder. Text of revision 4: Tail cover of a fill is taken first from the tail book of its asset. A depositor pledges junior or senior stake to a tier (an attachment fall D) through the stake wrapper (W-2) and states the fee it asks per unit of tail cover per term. A fill may use a tier only if its attachment fall is at least the tier's (M-6). Pledges with the lowest ask are used first, and each is paid its own ask. A pledge that backs a book is locked until that book settles (FG-5). The cover open in a tier is at most the value locked to it. A depositor leaves a tier by removing its pledge for new books, and its pay stops with its exposure. What a tail book cannot pay, because a slash cut the pledged stake, goes to the asset's junior tranche, then its senior tranche (FG-7 steps 5 and 6). The protocol sets no tier value, no fee and no limit on pledges. The tier ladder is a fixed grid of places, as the LiqQueue premium slots are. | **[owner]** 2026-11-13 15:35: a group that is paid or bounded for a risk "needs an entry and exit mechanism to price that risk:reward ratio"; "why do we need to bound junior tails?". **[registered]** board Q81: it is the one design that passed the price line (pay per unit of tail cover rises by more than 100 % when a quarter of the capacity leaves, for a fee with no formula floor), the run line and the no-spill line with no Transmuter change. It is opt-in backing (FG-14) pooled across sellers by asset and tier. It narrows owner ruling 2026-11-12 20:19 (tail to junior, then senior) to the remainder: that conflict is decision D11. Code: only a wrapper can lock stake (`contracts/Transmuter.sol:1640-1674` has no lock hook). | `inv_tail_book_backed`, `inv_tail_fee_at_ask`, `inv_attachment`, `inv_stake_lock` |
| **FG-19** | **The risk ladder ("D Disco"). Direction [owner]; details AWAITING OWNER APPROVAL.** Each collateral asset has one ladder. Rung k (k = 1 … the asset's maximum LTV in percent) covers band k of every floor loan of that asset. The highest rung of a loan is its first loss. The lowest rungs are what "senior" and the tail book were. A staker places Transmuter tranche stake, through the stake wrapper, on a rung or on a span of adjacent rungs, with an ask (FG-27) and the longest term it backs. It states the rung in one of two ways: as a floor LTV (k %), or as a share r of the asset's maximum LTV (`Collateral.currentMaxLTV`). Both name the same rung at the statement: `k = ⌊r × maxLTV ÷ 1 %⌋`, with r stored rounded up in WAD. **The pin.** Free stake stays pinned to what its owner stated. Stake stated as a share is read again at each fill with the maximum LTV of that block, so it follows the Disco reading with no action by its owner. Stake stated as a floor LTV does not move. Stake that is locked for a loan is always pinned to the bands of that loan and never moves. The protocol sets no rung, no ask and no limit on a rung. | **[owner]** 2026-11-15 14:34: "instead of junior and senior tranches for the guarantors … we enable something closer to the Disco that allows users to price their risk intricately by moving up and down a waterfall that is larger than just first and last"; "the tail book becomes the 'D Disco', where higher-risk choices get more yield for their ladder placement"; "if BTC's LTV is 85 %, the D voter should be able to vote as 45 % LTV OR as 52.9 % under the LTV, both votes on the same risk ladder, just translated differently". **[construction]** a band is a put spread on the collateral struck at k % and (k − 1) % of its start value, whatever the loan's LTV: board Q86 line L1 (62 bands compared across 45, 60 and 75 % LTV, difference 0). **[registered]** board Q86 lines L2 and L3: the two statements map to the same rung in 54,072 of 54,072 cases, and after a 5 pp move of the maximum LTV a share-pinned stake moves at most 5 rungs. Code: the Disco reading moves at most 5 pp per 14 days and by 0 in the block of a stake (PR #40 `contracts/LtvDisco.sol:2070-2078`, `:2117-2125`). The pin, the 1 % step and the span are **[design]**. | `inv_ladder_translation`, `inv_ladder_pin` |
| **FG-20** | **Attachment: a loan opens only on a whole ladder. AWAITING OWNER APPROVAL.** A loan with start value V that owes O at the end needs cover of 1 % of V in every rung from 1 up to its top band `⌈O ÷ V ÷ 1 %⌉` (the top band is cut at O). A fill reverts unless held revenue plus locked stake equals the band in every one of those rungs. The sum is the maximum shortfall O. No rung above the top band is charged. A rung serves a loan only if the staker's longest term covers the loan's term. This replaces the multiple, the tail cover of FG-14, the attachment rule M-6, the envelope M-3 and the bound FG-17: a wider LTV simply needs more rungs. The one limit left protects ordinary borrowers and the shared LiqQueue: LTV at origination ≤ `Collateral.currentMaxLTV` (M-2). | **[owner]** 2026-11-15: "attachment rule needing the tail book to choose D sounds like the perfect spot to place the risk waterfall"; "any tail that doesn't get covered needs to go somewhere". **[registered]** board Q86: with a whole ladder and no slash, the loss with no rung behind it is 0 on every origination of BTC, ETH and eight other assets, at 45 and 75 % LTV and at a collateral price of zero (line M1). The alternative, rungs down to a fall D\* and the unlocked junior tranche below it, failed the exit-run line at D\* = 60 % (100 of 104 cases) and D\* = 75 % (6 of 9), and showed no loss below D\* = 90 % in this price history. **[owner]** ruling 2026-11-12 20:19 (losses beyond the guarantors go to junior, then senior) then applies only to the slash gap (FG-24): that narrowing is decision D12. | `inv_ladder_cover_whole`, `inv_cover_lock` |
| **FG-21** | **Lock for the loan.** Stake filled for a loan is locked, in value, until that loan settles. It cannot be withdrawn, switch seat, be drawn as a LiqQueue bid or be locked a second time. It changes owner only as a whole position (FG-25). The stake stays in its tranche and takes ordinary bad debt like every share (FG-5). Free stake moves to any rung at once, in whole or in part, and its owner can take it off the ladder at once. Leaving the wrapper for the tranche or for cash waits the wrapper's notice, which is at least the Transmuter switching period and has a 2-day execution window (W-6). | **[owner]** 2026-11-15: "the decision made at the auction to back the loan has to deal with its consequences, otherwise it's not really a bet. And the guarantor can simply always leave when they are going to lose money." **[registered]** board Q81 (stayers lost up to 9.4 times their share with exits at par) and board Q86: with revenue held and no lock, non-opted junior depositors lost up to 100 % in 92 of 122 cases, because rung stakers left; with the lock and a whole ladder the loss of non-opted depositors was 0 in 144 of 144 cases with no slash. PR #40's rule "a move to a safer slot waits 14 days and stays liable" is not needed for free stake here: the lock already holds everything that is liable. Partial moves: **[owner]** 2026-11-15 ("enable partial moves"). | `inv_position_locked_until_settle`, `inv_stake_lock`, `inv_locked_stake_takes_ordinary_loss` |
| **FG-22** | **Held revenue.** The ask of a position is paid by the borrower at the fill, in CDT, into the floor module. The position's share of the rate excess (FG-9) is added as it arrives. Nothing is paid out before the loan settles. At settlement the held revenue of a position pays that position's own loss first, and the rest is paid to its owner. The period is the loan: one pay-out per loan, at its settlement (for a monthly bucket: once a month per bucket). A slash cannot touch held revenue. | **[owner]** 2026-11-15: "we'll need to hold back the revenue from the fixed-rate lending until the end of each period so that people can't get a free lunch". **[owner]** direction 2026-11-01 (escrow until maturity). The period "the loan" is **[design]** (board Q86): a shorter period would pay a staker before its loss is known. **[registered]** board Q86: holding the revenue without the lock does not stop the run (FG-21). | `inv_held_revenue`, `inv_premium_split_conserves` |
| **FG-23** | **Loss walk: the highest rung first. The walk-down form is AWAITING OWNER APPROVAL.** A floor shortfall of a loan is charged to the positions of that loan only, from its highest rung down, pro rata inside a rung. Each position pays from its held revenue, then from its locked stake at its value at settlement. **Walk-down (builder default):** a position pays up to everything it holds for that loan, so a deeper rung pays for a higher rung whose stake a slash cut, as a Disco slash empties the highest slot and continues down. With no slash this is the same as "each rung pays its own band". A position never pays for another loan. Disco, MBRN and the reserve pay nothing. | **[owner]** 2026-11-15 (the highest slot loses first, as in Rust; the ladder is Disco-like); **[owner]** 2026-11-13 (no pooled first-loss stake: per-seller layers stand) — a loss is charged per loan and per position, never across loans. Code precedent: PR #40 `contracts/LtvDisco.sol:1911-1948`. **[registered]** board Q86 line M2: with band-capped rungs a 25 % junior slash at each stress window leaves a gap of 2.5 to 5.9 % of floor debt a year at 75 % LTV (at 45 % LTV: 0.06 to 0.26 % for BTC and 0.55 to 1.9 % for ETH, 3 and 6 months), and that gap grows with the LTV a seller chooses: a moral hazard on depositors who did not opt in. **[post-hoc]** with the walk-down the same gap is 0 for BTC up to 6 months at 45 and 75 % LTV, 0 to 0.3 % for ETH up to 6 months, and 0.04 to 1.7 % for 12-month loans. Cost of the walk-down: a deeper rung attaches earlier after a slash, by the slashed share of the cover above it. Its stakers must price that. **[PENDING D14]** | `inv_ladder_walk` |
| **FG-24** | **The sink.** What the positions of a loan cannot pay goes to the asset's junior tranche, then its senior tranche, pro rata inside each, and then to the senior haircut hole of `specs/BAD_DEBT_WATERFALL.md` §5. It enters through one Cdp floor entry that calls `absorbFromJunior` and `absorbFromSenior` and nothing else. It never goes through `recordPendingBadDebt`. Consequence for the build: walked collateral is sold through the LiquidationEngine (FG-11), and the engine sends its residual to `recordPendingBadDebt` (`contracts/LiquidationEngine.sol:2137-2146`, `bc943889`), so the floor sale needs its own settlement path in the engine or the module must repay the position before the engine books a residual. | **[owner]** 2026-11-15: "any tail that doesn't get covered needs to go somewhere, otherwise it hits our bad-debt flow, which hits Disco MBRN that it shouldn't". **[owner]** ruling 2026-11-12 20:19 (junior, then senior, also for the gap after a slash). Code (`bc943889`): the only bad-debt entry runs the reserve (`contracts/Cdp.sol:2934-2948`), Disco revenue (`:2972-2975`) and the Disco MBRN auction (`:2977-2987`, `contracts/LtvDisco.sol:1455-1458`) before any tranche; the tranche slashes are `onlyCdp` (`contracts/Transmuter.sol:876-879`). | `inv_sink`, `inv_floor_loss_waterfall` |
| **FG-25** | **Secondary market for locked positions. Direction [owner]; details AWAITING OWNER APPROVAL.** A position changes owner whole: its stake, its lock, its held revenue and its duty to pay move together in one call. The seller keeps no claim. Nothing leaves the tranche and no lock is released. The stake must be worth at least the lock at the transfer: a seller whose stake a slash cut tops it up first, so a short position cannot be handed to an empty address. The wrapper's exit notice is bound to the shares, not to the owner: a buyer waits what the seller would have waited. The price is whatever buyer and seller agree. The protocol runs no order book, names no price and never reads a secondary price. Anyone may buy. | **[owner]** 2026-11-15: "let a secondary market open for locked liquidity". **[owner]** ruling E5 (2026-11-08: no protocol order book; others can build one). **[construction]** the stake pays, not the person, so a transfer cannot remove the payer. Code: `transferDepositOwnership` moves tranche shares with no check (`contracts/Transmuter.sol:3246-3294`), so the position lives in the wrapper (W-9). Defect R49 (board, 2026-10-16) is the precedent for "the wait binds the owner, not the shares". **[design]** board Q86. | `inv_position_transfer` |
| **FG-26** | **Rate takers: a separate market for rate risk. AWAITING OWNER APPROVAL; can be added after deploy.** A depositor may opt in to carry the gap between a loan's fixed base rate and the floating rate, in both directions. It locks a margin per dollar of fixed-rate debt and bids the fixed base rate it will stand behind. It receives the excess when fixed is above floating. When floating is above fixed it tops lenders up, from what it has earned on that loan and then from its margin. Lenders carry only what is beyond the margin. Without rate takers FG-9 stands as ruled. **Revision 6:** a rate-taker book is a mode W consumer of the router (FG-29). The two conditions named in the next column are met by FG-29. | **[owner]** 2026-11-15: "it does seem like naturally we'll want separate markets for different forms of risk, especially the ones we specifically enable like this rate risk". **[registered]** board Q86 on a rate proxy smoothed at the Cdp's speed: with a margin of 0.5 % of the debt (3 months) or 1 % (6 months) lenders receive at least 95 % of floating interest in the worst half-year (88 / 80 % with no takers); the spread over the floating rate at which takers break even on dev is 0.5 / 0.95 points; on held-out the takers then earned 0.96 / 1.91 % of the debt a year, and their worst loan cost 0.6 / 1.2 % of the debt. Code (PR #39 `113d4e2`): the hook is enough. The module sets each loan's fixed rate (`contracts/Cdp.sol:1958-1970`), the Cdp exposes the fixed and floating ledgers (`:2018-2031`) and sends the excess to the module (`:4117-4120`). Two conditions, both outside the Cdp: the one set-once module (`:1360-1365`) must have a slot for a rate-leg consumer, and a top-up needs `RevenueDistributor.recordRevenue`, which is open only to owner-allowlisted sources (`contracts/RevenueDistributor.sol:492-499`, `:1136-1141`), so the module must be allowlisted before renounce or the open revenue entry of board Q87 must exist. | `inv_rate_taker` |
| **FG-27** | **A price per rung: pay-as-bid asks. AWAITING OWNER APPROVAL (conflicts with FG-2 as written).** Each stake carries an ask. A loan takes, in each rung it needs, the cheapest asks first, and each position is paid its own ask. The borrower's premium is the sum over its rungs. At a monthly roll and at a called auction the same book is used; rollovers are served first (A-2). No formula splits a premium between rungs. | **[owner]** 2026-11-15 ("let the juniors/seniors price it through supply and demand"). Code precedent: the LiqQueue is pay-as-bid (register row L2). **[registered, model world]** board Q86 R2: see "What Q86 measured". FG-2 ("one clearing price" per bucket, **[owner]** 2026-11-01) was written for cover sold as one good. A ladder has one good per rung. The choice between pay-as-bid and one clearing price per rung is decision D15. | `inv_tail_fee_at_ask` (a position is paid at least its ask) |
| **FG-28** | **No fixed-rate draw while the stress gate is open.** A draw of fixed-rate debt reverts while the liquidity stress gate is open. Fixed principal pays no stress surcharge (FG-9), so without this rule a one-day "fixed" loan drawn in stress is a free way out of the surcharge. Repayment, conversion to floating, settlement and liquidation never read the gate. If the gate cannot be read, the draw reverts: a draw may fail, and no other flow depends on the read. | **[owner]** ruling 2026-11-17 21:06: "No new fixed-rate draws while stress is on." Code (PR #39 `113d4e2`): `increaseDebtFixed` reads no gate (`contracts/Cdp.sol:1958-1970`). The exemption is at `:5383-5387`. Not built. | `inv_no_fixed_draw_in_stress` (not written) |
| **FG-29** | **The fixed-rate module wired into the Cdp is a neutral router with two modes. AWAITING OWNER APPROVAL (the direction is ruled, the design is not).** The Cdp accepts one fixed-rate module, set once (PR #39 `contracts/Cdp.sol:1360-1365`). That address is a router. Any loan mechanism (a *book*) registers in it without a vote. A position owner approves each book in the router: the Cdp's operator approval of the router alone must never let a second book draw. A position holds fixed debt of one book at a time. **Mode H (house rule)** is open to the floor module of this file only, by an address fixed at the router's deploy: FG-9 applies, lenders carry the gap, and FG-30 bounds the rate at the draw. **Mode W (whole pool)** is the only mode for every other book and the mode of a rate-taker book (FG-26): the pool must receive the floating interest. The book locks a margin in the router for each position. Anyone may call `settle`: the router pays the pool `floating accrued − fixed accrued + excess already paid − gap already paid` from the excess it holds for that position and then from the margin. If that does not cover the amount owed, the same call converts the position to floating. Anyone may also convert after the maturity the book declared at the draw. The excess of a mode W position is held until its fixed principal is zero. The router never calls a book: every flow is a pull, so a hostile book cannot stop a repayment, a liquidation, a settlement or a conversion. The floor module passes a rate-leg consumer with each fill. Zero means mode H. A taker book means mode W. So rate takers can be added to floor loans later with no change to the Cdp, the router or the floor module. | **[owner]** ruling 2026-11-17 21:06: the router is wanted only as "someone can add a fixed-rate loan mechanism that could rival ours", and it "must not let someone give themselves a cheap loan". **[owner]** 2026-11-17: every hook needs a fallback so that a hostile hook cannot brick a transaction. **[design]** board Q91 (the modes, the margin rule, the approval map). Code facts (PR #39 `113d4e2`): the pool receives the lower of fixed and floating and nobody is charged the difference (`contracts/Cdp.sol:4108-4123`, `:4188-4200`); the excess is a plain transfer and the module is never called (`:4117-4120`); only the module may convert (`:1981-2004`); the ledger is per position (`:2018-2031`). A top-up needs `RevenueDistributor.recordRevenue`, open only to the Cdp and owner-listed sources (`bc943889` `contracts/RevenueDistributor.sol:492-499`, `:1136-1141`): the router must be listed before the owner renounces, or the open revenue entry of board Q87 must exist. **[PENDING D18, D19]** | `inv_router_pool_whole`, `inv_router_book_approval`, `inv_router_one_book` (not written) |
| **FG-30** | **Draw floor under the house rule. AWAITING OWNER APPROVAL.** A mode H draw reverts when its fixed base rate is below the Cdp's floating rate for that asset in the same block. Reason: FG-13 lets a guarantor back its own loan with no minimum premium, and PR #39 accepts any rate above zero (`contracts/Cdp.sol:1964-1967`). A borrower that is its own guarantor can therefore fix a base rate of 1 wei a year, and under FG-9 lenders then receive almost nothing on that debt for the term. With the floor, lenders are short only when the floating rate rises after the draw, which is the case measured in board Q81 and Q86 and accepted on 2026-11-15 (D10). A mode W draw needs no floor: its backers pay the gap. | **[design]** board Q91. No owner words. Code fact as cited. **[PENDING D20]** | `inv_house_draw_floor` (not written) |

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

## The loss order under the ladder (revision 5; replaces FG-7 steps 2 to 5 when FG-19 is approved)

| Step | Who pays | What it replaces |
|---|---|---|
| 1 | The positions on the loan's highest rung: held revenue, then locked stake | The seller's escrow and own stake (FG-7 steps 1 and 2) |
| 2 … n | The positions on each next rung down, in order. With the walk-down each pays up to all it holds for that loan | Opted-in backers (step 3), the tail escrow (step 4), the tail book (FG-18), the junior tranche as tail taker (step 5) |
| n + 1 | The sink: the asset's junior tranche, then its senior tranche, then the senior haircut hole. Only a slash gap can reach it | FG-7 steps 5 and 6, for the gap only |
| Never | Disco, MBRN, the reserve, a position of another loan, another asset's tranches | Unchanged |

What the old words mean on the ladder. A *self-backed guarantor* holds every rung of a loan. A *first-loss guarantor at multiple M* holds the top `1 ÷ M` of the stack: at 45 % LTV, one full rung carries 45 dollars of debt per dollar of stake and the top five rungs carry 9.4. A *backer* holds the rungs under it and chooses a rung, not a person. The *tail book* is the deep rungs. A *guarantor vault* (FG-15) is a staker that places its depositors' stake on rungs. The multiple is no longer a setting: it is the width of the span a staker chose.

```
ONE LOAN ON THE LADDER: 45,000 CDT for 6 months against $100,000 of BTC
It owes 46,800 at the end. Each rung covers $1,000 (1 % of $100,000).

 rung     pays when the BTC      cover     risk-neutral    what it means
 (LTV)    sells for less than    locked    cost a year     in the old words
 -------  ---------------------  --------  --------------  ------------------
 47       $46,800                    800   5.8 % of cover  first loss
 43-46    $46,000 … $43,000        4,000   5.1 %           first loss
 38-42    $42,000 … $38,000        5,000   5.3 %           first loss / backer
 28-37    $37,000 … $28,000       10,000   2.5 %           backer
 18-27    $27,000 … $18,000       10,000   0.3 %           tail book
  1-17    $17,000 … $1,000        17,000   0.0 %           tail book / "senior"
                                  ------
                                  46,800  = everything the loan can lose
 then     only a slash gap        junior tranche, then senior (never Disco)

Example: BTC ends down 60 %. The collateral sells for $38,800.
Loss = 46,800 - 38,800 = 8,000. Rung 47 pays 800, rungs 46 to 40 pay
1,000 each, rung 39 pays 200. Rungs 1 to 38 pay nothing.
```

The risk-neutral costs are a model (the 2026-10-12 options surface). Measured loss over 2017 to 2026 was 5.5 % of cover a year on the top five rungs and zero below rung 28.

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

## What Q86 measured (the ladder, the lock, moral hazard, rung prices, rate takers)

Source: `triccs/membrane-board` `design/Q86_RISK_LADDER_PREREG.md` (registered before the scored runs; deviations D1 to
D5), `design/q86-sim/`, `knowledge/q86-risk-ladder.md`. Fair value before 2026-10 is a model. There is one price history.
The floor market may be thin. The rung-price runs are a model world.

- **A band is the same risk at every LTV [construction, registered line L1].** The bands of a loan sum to its loss to
  1e-15 per unit of debt on every origination. The measured gross loss is 0.75 / 0.22 / 1.04 % of debt a year (BTC 45 %/6 m,
  BTC 45 %/3 m, ETH 40 %/3 m), as in Q77.
- **Risk by rung [measured and model].** BTC 45 %/6 m: the top five rungs lost 5.5 % of their cover a year in 2017 to 2026
  (risk-neutral 5.2 %; 43 % at the 95th-percentile volatility); rungs 28 to 37 lost 0.07 % a year; rungs 1 to 27 lost nothing.
  In the crash replay rungs 38 to 47 are lost in full, rungs 28 to 37 lose 92 %, rungs 18 to 27 lose 35 % and rungs 1 to 17 nothing.
- **What a borrower pays [model].** Fair asks with no lock cost: 1.76 / 1.21 / 1.63 % of debt a year. Each 1 % a year that
  stakers ask for being locked adds 1.02 to 1.04 points, because about one dollar is locked per dollar of debt.
- **The lock closes the run only on a whole ladder [registered].** Revenue held and no lock: rung stakers leave, and
  non-opted junior depositors lose up to 100 % (92 of 122 cases fail). Rungs down to a 60 % or 75 % fall with the junior
  tranche below by rule: 100 of 104 and 6 of 9 cases fail. Whole ladder, locked, no slash: 0 loss for non-opted depositors
  in 144 of 144 cases. The Transmuter exit-right expiry alone (nobody armed, everyone waits 14 days) still fails in 139 of 182.
- **Moral hazard [registered].** No value reaches a party that posted no ask, at any LTV, multiple or asset (line M1), and a
  seller who is also the borrower gains nothing against fair asks (M3). The slash gap is the one residual (M2 fails): see
  FG-23 and D14.
- **Rung prices [model world, registered lines not met].** With stakers who chase the single best rung no market forms:
  a loan needs every rung, so the scarcest rung sets capacity. With stakers who spread over rungs (post-hoc): pay-as-bid
  asks cost the borrower 1.14 to 1.48 times the competitive cost in every base and deep cell and kept filling after a
  crash, but the premium cycles with the loan term (median coefficient of variation 0.15; line 0.20 in 80 % of cells, met in
  65 %). The Disco weight formula was steadier (0.08) and cost 1.6 to 2.6 times the competitive cost. No rule passed every
  registered line. Stake on spans is what keeps every rung filled.
- **Rate takers [registered, on a proxy].** See FG-26.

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
| W-4 | **No exit under a lock.** Withdraw, transfer, a seat switch and a `SOFT` draw revert if they would leave the holder's share value below its `HARD` locks. Wrapper shares do not transfer while any pledge is open, with one exception in revision 5: a locked position changes owner whole under W-9. | FG-5; `inv_stake_lock`. Code: the Transmuter has no lock hook (`contracts/Transmuter.sol:1640-1672`, `:3246`), so the lock lives in the wrapper |
| W-5 | **No escape from a slash.** The wrapper holds nothing outside the tranche except what a consumer drew. It cannot move stake out of the tranche while a pledge is open, and it has no path that pays a holder ahead of a tranche slash. After a slash a lock is worth less; the lock does not rank before the slash. | **[owner]** ruling 16:57; FG-5; `inv_locked_stake_takes_ordinary_loss` |
| W-6 | **Consumer draw. Revision 5: the standing budget below cannot be kept once the Transmuter exit right expires (owner 2026-11-15); see W-10 and decision D16.** A consumer draws a holder's pledged value by a wrapper call that exits the tranche for exactly that value, burns that holder's wrapper shares and pays the consumer. The share price of every other holder and of every other tranche depositor does not move. A junior exit needs an executed exit budget. The wrapper keeps an executed budget at least as large as its `HARD` locks, and a new `HARD` lock on junior-seated stake is allowed only against stake that already has budget. The wrapper uses that budget at once only for a consumer draw, which pays a loss. A holder's own exit waits the wrapper's own notice period, which is at least the Transmuter switching period, so a wrapper holder never leaves faster than a direct junior depositor. | Code: `exitVault` caller rule and intent gate (`contracts/Transmuter.sol:1653-1672`, `:3936-3962`); an executed intent credits `intentBudget` with no expiry (`:3544-3565`); 7-day floor (`contracts/lib/Constants.sol:108`). No Transmuter change is needed. FLAG: the same code lets any junior depositor pre-arm a standing exit budget today, which empties the 7-day gate. Not tested; reported on the board (Q77) |
| W-7 | **Never blocks the cascade.** No wrapper state is read by `absorbFromJunior`, `absorbFromSenior`, `assignBadDebt` or the Cdp cascade. A wrapper cannot revert, delay or reorder a slash. | Code: the slash functions touch only `total_staked` (`contracts/Transmuter.sol:932-1018`); `Cdp._absorbBadDebt` wraps each absorber in try/catch (`contracts/Cdp.sol:2931-3040`) |
| W-8 | **Open to builders.** Anyone may deploy a wrapper from the factory template and register a consumer for its own holders. A consumer can reach only value that a holder pledged to it. The protocol approves no product, sets no fee and runs no wrapper. Per-user Transmuter features (LiqQueue legs, refill claims, points) are passed through by the wrapper to its holders pro rata. | **[owner]** ruling 20:19 ("that should allow other people to learn how to wrap Transmuter stake"); frame 13:10 |
| W-9 | **Positions (revision 5, FG-25).** The wrapper keeps a ledger of positions: holder, shares, lock, loan, span, seat. `transferPosition(id, to)` moves a position whole. It reverts if the stake is worth less than the lock, if the consumer that holds the lock does not confirm the new holder, or if any part would leave the tranche. The consumer moves the held revenue to the new holder in the same call. The notice clock of the shares moves with them. | **[owner]** 2026-11-15 (secondary market for locked liquidity). `inv_position_transfer`. Not built |
| W-10 | **Exit rights expire (revision 5).** A right to leave the tranche, the wrapper's own notice included, can be used only inside its execution window of 2 days, only up to the amount requested, and only one right is live for a holder, asset and seat. A new request while one is live replaces it and restarts the notice. Without the last rule a depositor who files a request every 2 days is always inside some window, and the expiry does nothing. The same holds for the Transmuter (`contracts/Transmuter.sol:3521-3566`, `bc943889`): its executed budget has no expiry (board defect R25, confirmed by execution on `master` `82d6ba69`). Consequence: the wrapper cannot keep the standing budget of W-6. A consumer draw that pays a loss from junior-seated stake then needs either a draw entry in the Transmuter for a set-once stake consumer, with the accounting of `drawForLiquidation` (`:2725`), or an exit intent that the wrapper requests one notice period before each loan's maturity. **[PENDING D16]** | **[owner]** 2026-11-15: "all our unstaking is supposed to have a 2-day expiry to explicitly disable this arming loophole". `inv_exit_right`. The contract-test specification is in `triccs/membrane-board` `knowledge/q86-risk-ladder.md` part H |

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

**Answered by the owner on 2026-11-15 14:34 (board entry "OWNER RULINGS Q86–Q89", register section 17).**

| ID | Decision | Answer | Where it is in this file |
|---|---|---|---|
| D10 | The lender shortfall under FG-9 | Lenders receiving 80–88 % of floating interest in the worst half-year is acceptable. Separate markets for separate risks are expected | FG-9, FG-26 |
| D11 | The tail book and the attachment rule | The tail book becomes a Disco-like risk ladder for all guarantor stake. The attachment rule is where the ladder sits | FG-19, FG-20 |
| D6 | The tail bound x | Not needed: supply and demand price the tail, on the condition that the guarantor side has no moral hazard | FG-17 (superseded), FG-23 |
| D7 | The tail fee rule | The capacity-share fee is not worth offering | FG-16 (superseded), FG-27 |
| — | Lock or hold | Lock the capital for the loan. Hold the revenue to the end of the period. A secondary market for locked positions | FG-21, FG-22, FG-25 |
| — | Uncovered tail | It must go somewhere that is not the Disco MBRN flow | FG-24 |
| — | Partial interest payments | Fixed over floating is split pro rata on each payment. Fixed-rate debt pays no stress surcharge | FG-9 |
| — | Exit intents | Every unstake or exit intent expires after 2 days | W-10 |

**Open.**

| ID | Decision | Builder default in this file |
|---|---|---|
| D5 | The minimum interval of a called auction (A-4). Board Q81 gives the cost of 1, 6, 24 and 72 hours | Not set. 24 hours is the measured upper end with no loss of availability |
| D10 | `[answered 2026-11-15: acceptable]` The lender shortfall under FG-9. When the floating rate is above the fixed rate, lenders receive the fixed rate on floor debt. Board Q81 on a rate proxy smoothed at the Cdp's speed: 0.4–0.9 % of floor debt a year on average, and in the worst half-year lenders receive 80–88 % of the floating interest on that debt (0.5–1.0 % of the floor debt; 0.05 / 0.2 / 0.5 % of tranche capital when floor debt is 5 / 20 / 50 % of it). Options: accept it; a buffer that holds the sellers' excess and tops lenders up first; a fixed rate above the floating rate at the fill by a spread the auction sets | The rule as ruled, settled once per loan. No buffer |
| D11 | `[answered 2026-11-15: a ladder, FG-19]` The tail book (FG-18) and the attachment rule (M-6), as one decision. It moves most of the tail from every junior depositor to depositors who pledge to a tier, and leaves the remainder on junior then senior. It replaces M-3 and makes FG-17 unnecessary | Not adopted. FG-16, FG-17 and M-3 stay the builder default |
| D12 | **Whole ladder or tranche by rule (FG-20).** What it is: whether a loan may open when some of its bands have no stake. Today: PR #38 revision 4 let the junior tranche take the tail, paid by a formula and capped (FG-16, FG-17). Options: (a) a loan opens only on a whole ladder, and the tranches take only the slash gap; cost: about one dollar of locked, chosen stake per dollar of floor debt, and no loan when a deep rung is empty. (b) rungs down to a fall D\* and the junior tranche below it by rule; cost: junior depositors who did not opt in are not locked, so the Q81 run returns (board Q86: 100 of 104 cases fail at D\* = 60 %, 6 of 9 at 75 %, none at 90 % in this price history), and D\* is a number someone must set. (c) option (b) with the junior tranche locked while floor debt is open; cost: a Transmuter change before deploy, and depositors who did not choose the risk are locked for months | (a) |
| D13 | **Who receives the rate excess under the ladder (FG-9).** Today: "guarantors". Options: the loan's positions pro rata to cover (default), pro rata to the asks they were paid, or rate takers only (FG-26) | Pro rata to cover |
| D14 | **Loss walk after a slash (FG-23).** What it is: ordinary bad debt cuts junior-seated stake after a fill. Options: (a) walk-down: the loan's deeper rungs pay for the cut; cost: deeper rungs attach earlier after a slash and must price it. (b) band-capped: each rung pays only its band and the cut goes to the tranches; cost: board Q86 measured 0.06 to 5.9 % of floor debt a year on depositors who did not opt in, in the scenario of a 25 % junior slash at each stress window, rising with LTV. (c) only senior-seated stake counts as rung cover; cost: it reverses the ruling of 2026-11-13 that junior-seated stake counts, and rung stakers earn the senior revenue share (16 % against 64 %). The gap is then zero until the senior tranche itself is slashed | (a) |
| D15 | **Price per rung (FG-27 against FG-2).** Options: (a) pay-as-bid asks, as the LiqQueue; (b) one clearing price per rung at each roll, and live asks between rolls; (c) one premium per loan split by the Disco weight formula. Board Q86 R2 gives the measured difference in a model world | (a) |
| D16 | **How a loss is drawn from junior-seated stake once exit rights expire (W-10).** Options: (a) a draw entry in the Transmuter for a set-once stake consumer; cost: a base-layer hook that must exist before deploy, beside the Cdp floor entry of FG-24. (b) the wrapper requests an exit intent 14 days before each loan's maturity; cost: no base change, but a settlement that misses the 2-day window waits another 14 days, and the "one live right" rule must then allow one right per maturity | (a) |
| D17 | **Rate takers (FG-26).** Options: (a) not at launch; keep the hook conditions (a consumer slot in the fixed-rate module and an allowlisted or open revenue entry) so it can be added later; (b) build it with the floor module | (a) |
| D18 | **Is the wired fixed-rate module a router (FG-29)?** What it is: the Cdp accepts one fixed-rate module for ever. Today: PR #39 wires one address; the plan was the floor module itself. Options: (a) wire a router; cost: one new contract, estimated 4 to 8 KB, no Cdp bytes, one line in the deploy script to list it as a revenue source. A rival book and a rate-taker book can then be added after deploy. (b) wire the floor module; cost: nothing now, and no second fixed-rate mechanism and no rate takers can ever be added | (a) |
| D19 | **May a book other than the floor module use the house rule (mode H)?** What it is: under FG-9 lenders give fixed-rate borrowers a free cap on their rate. Options: (a) no: every other book is mode W and its backers pay the gap; cost: a rival's borrowers pay about 0.5 to 0.95 points more than floor-loan borrowers on the board Q86 proxy, so the floor module keeps an edge that lenders fund. (b) yes, with the draw floor and a term limit; cost: a plain fixed loan needs no cover, so every borrower can take the free cap, and lenders then receive the lower of fixed and floating on all debt. (c) no book uses mode H, the floor module included: rate takers at launch; cost: floor-loan borrowers pay the same 0.5 to 0.95 points more, and fixed loans need taker margin of 0.5 to 1 % of the debt from day one | (a) |
| D20 | **The draw floor (FG-30).** Today: any fixed rate above zero is accepted. Options: (a) a mode H draw cannot be below the floating rate of that block; cost: a guarantor cannot subsidize a borrower's rate below floating. (b) no floor; cost: a self-backed borrower can fix 1 wei a year and lenders fund the loan for the term | (a) |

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
  owner entry of 2026-11-15 14:34 (register section 17); Q86 (registration, deviations D1 to D5 and result, 2026-11-15);
  defects R25 and R49 (2026-10-16);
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
  `audit/size-baseline.txt`. Revision 5 also read `contracts/LiquidationEngine.sol:2137-2146`,
  `contracts/Cdp.sol:2900-3040`, `contracts/LtvDisco.sol:1455-1499`, `contracts/RevenueDistributor.sol:492-499`.
- `triccs/membrane-solidity` PR #40 `3b7c95d` (`contracts/LtvDisco.sol`: slots, the 5 pp glide, the slash order) and
  PR #39 `113d4e2` (`contracts/Cdp.sol`, `contracts/interfaces/IFixedRateDebt.sol`: the fixed-rate hook). Neither is merged.
- Revision 6: owner entry of 2026-11-17 21:06 (register section 18); board Q91 (registration and result, 2026-11-17),
  `knowledge/q91-formula-band-and-rate-slots.md`, `design/Q91_FORMULA_BAND_PREREG.md`. PR #39 `113d4e2` read again:
  `contracts/Cdp.sol:1360-1365, 1958-2031, 4108-4123, 4188-4200, 5340-5352, 5383-5417`, `test/FixedRateHook.t.sol`.
