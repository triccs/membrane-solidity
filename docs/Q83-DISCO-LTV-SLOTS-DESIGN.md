# Disco LTV slots — design-review memo (Q83, defect R57)

**Date:** 2026-11-13 · **Repo:** membrane-solidity, branch `fix/q83-disco-ltv-slots`
off `feat/curator-incentives-integration` @ `ef15d94` · **Author:** Claude (cloud session).

**Scope:** make LTV Disco stake set an asset's maximum LTV, as the owner's model
says, and make the stakers who voted an LTV carry the first loss for it.

**Status:** memo → code in the same PR. The PR is NOT merged. Section 9 lists the
owner decisions. Nothing is deployed, so there is no migration.

**Owner ruling this implements:** 2026-11-13, "Disco obviously needs to be fixed,
we'll handle size limits as the last step" (board, OWNER RULINGS Q80–Q85; defect R57).

---

## 1. Facts read in the code (before any design)

Solidity lines are the base, `ef15d94`. `contracts/LtvDisco.sol` is byte-identical
at `bc943889`, the reference worktree. Rust is `membrane-core` `new-age-cdp` @ `c87c2ff`,
committed tree only. Quint is `specs/quint/organs/ltv_disco.qnt` in this repo.

| # | Mechanism | Rust (`contracts/ltv_disco/src/`) | Quint | Solidity base |
|---|---|---|---|---|
| 1 | Slots | One `Slot` per whole percent from `max_ltv` down to `min_ltv`, highest first. Each holds `total_deposit_tokens`, `total_vault_tokens`, `bad_debt` (`execute.rs:211-287`; type `packages/membrane/src/ltv_disco.rs:437-448`) | `Slot = {ltv, total_vault_tokens, total_deposit_tokens, active}` (`:52-57`) | No slot storage. `AssetQueue` holds a range "for off-chain indexer use" (`LtvDisco.sol:215-225`) |
| 2 | A deposit chooses a slot | `submit_deposit` validates the slot (`execute.rs:55-63`, `:399`). Vault tokens are minted at the slot's rate (`:403-407`) | `SubmitDeposit(slot_ltv)` (`:297-355`) | `slot` is any `uint256`. It is hashed into the key (`:711`) and emitted (`:774`). Nothing reads it. One share pool per asset (`:690-706`) |
| 3 | The LTV reading | `query_average_ltvs` = Σ(slot.max_ltv × slot deposits) ÷ Σ(slot deposits) over active, non-empty slots. 0 with no deposits (`query.rs:613-647`) | `querier_current_ltv` (`:243-257`) | `queryAverageLTV` = `assetTotalMbrn ÷ assetTotalVT`, capped at 90 % (`:1699-1718`). That is 90 % for any asset slashed by less than 10 % |
| 4 | Move to a higher slot | `move_deposit` moves base tokens between slot totals. No delay (`execute.rs:923-1108`) | Immediate (`:533-572`) | `moveDeposit` emits an event and writes nothing (`:1129-1138`) |
| 5 | Move to a lower slot | Same as row 4. Rust has no delay. `ltv_switching_period` does not exist in committed Rust | `RequestLowerLTVMove` → 14 days → `ExecuteLowerLTVMove` in a 2-day window. The deposit counts at its old slot until then, for the LTV and for losses (`:13-20`, `:243-257`, `:1181-1261`). The spec does not model the slot change itself (`:1241`) | The intent is stored. `executeLowerLTVMove` deletes it and emits. No stake moves (`:1141-1181`) |
| 6 | Who loses on bad debt | `add_bad_debt` walks slots from the highest LTV down and empties each before the next (`execute.rs:1789-1807`) | "users with pending LOWER-LTV intents still lose at their ORIGINAL (higher) slot" (`:789-790`) | One `depositLossIndex` per asset. Every staker loses the same fraction (`:1592-1596`). `specs/BAD_DEBT_WATERFALL.md` §2.2 records that as the port design |
| 7 | Who earns | A slot's weight is 1 ÷ √(deposits in higher slots + average slot size), normalised (`execute.rs:133-204`). `add_revenue` pays each slot its weight (`:1230-1283`) | Abstract (`:677-683`) | Pro-rata by vault tokens over the asset (`:1201-1210`, `:1265-1266`) |
| 8 | MBRN yield from the auction | Pro-rata to slot deposits (`execute.rs:1328-1351`) | Abstract | Added to the asset total (`:1426-1438`) |
| 9 | Supply floor | None | None | `MIN_DISCO_LTV_SUPPLY` = 1,000 MBRN. Below it the reading is 0 and Collateral uses `temp_ltv` (`:1701-1709`, `lib/Constants.sol:198`) |
| 10 | The 90-day hand-off | No Rust consumer of the average exists: the CDP reads a static, owner-set LTV (`contracts/cdp/src/query.rs:795-797`) | — | `Collateral.currentMaxLTV` returns `temp_ltv` inside the window, then the Disco reading, or `temp_ltv` when Disco reports 0 (`Collateral.sol:376-392`). The CDP copies it into each position at deposit and withdraw (`Cdp.sol:1567`, `:4846-4856`) |
| 11 | Borrow LTV | "derived … as max_LTV − ltv_borrow_distance" (`ltv_disco.rs:375-381`) | — | `max_LTV − BORROW_LTV_GAP` (3 pp) (`Cdp.sol:1571-1573`) |

**Consequence of rows 2–3 (defect R57):** a staker cannot move an asset's LTV. An
autonomous asset starts at a `temp_ltv` of at most 40 % and reads 90 % the moment its
window ends and 1,000 MBRN is staked (Q82 numbered this R70).

**A second defect in the same lines (board task Q4, open):** the loss index is additive.
`newIdx = depositLossIndex + mbrnAmount / snapshot` (`:1593-1594`). On a second auction
the snapshot is already post-slash, so stakers lose more than was sold and the difference
is stranded. The regression test in this PR reproduces it on the base.

## 2. Was the minimal port intentional? (the stop check)

| Source | What it says | Kind |
|---|---|---|
| `audit/LtvDisco-parity.md:170`, `specs/verbose/02-tranche-disco-revenue.md:73-76`, `LtvDisco.sol:216-219` | "slot data lives off-chain, port plan decision #4" | An agent port plan (2026-05). No owner date, no owner words |
| `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` | No entry rules the slot omission by design. The DiscoCapVoting entry (`:256-262`) only cites decision #4 as a reason for a separate contract | Register |
| `specs/BAD_DEBT_WATERFALL.md:283-284`, `:536` | "Loss is socialized across all depositors of the asset". Its Rust column says Disco deposits are "untouched on bad debt", which the committed Rust contradicts (`execute.rs:1789-1807`) | Canonical port spec, agent-written, no owner date |
| Board 2026-09-21, "LTV-CHANGE PARITY AUDIT" | Already found: "Stake does NOT move the LTV" | Agent audit |
| Board 2026-11-13 | "Disco must be fixed (R57) … Check every other 'minimal port'" | **Owner ruling, newest** |

**Result:** no owner ruling made the minimal port intentional. The newest owner ruling
orders the fix. I did not stop. Two things are reported, not resolved silently:

- **Conflict C-1.** `BAD_DEBT_WATERFALL.md` §2.2 (pro-rata loss) conflicts with the brief
  for this task and with the playbook rule "the same stakers lose first". This PR builds
  the slot-ordered loss and rewrites §2.2. It is owner decision D-2 below.
- **Conflict C-2.** The base line of this PR does not have the owner-ruled Collateral LTV
  glide (2026-09-22, 5 pp per 14 days). `master` has it. See section 7.

## 3. The design in one page

A deposit's `slot` is its LTV vote in whole percent, 1 to 100 (R134, owner ruling
2026-11-17. It was 1 to 90 until 2026-11-23).

1. **Each (asset, slot) is its own share pool** (`mbrn`, `vt`), as in Rust. Vault tokens
   are minted and redeemed at the slot's rate.
2. **The reading** is Σ(slot × MBRN in slot) ÷ Σ(MBRN), one division. The numerator is
   kept in step with every slot change.
3. **The reading is rate-limited.** It moves towards the stake-weighted target by at most
   5 pp per 14 days, both directions. A stake placed, moved or removed in a block changes
   the reading by 0 in that block.
4. **Up-moves are immediate, down-moves wait.** A move to a higher slot is at once. A move
   to a lower slot needs the intent, 14 days, and a 2-day window. Until it executes the
   stake stays in the old slot for the LTV and for losses.
5. **A slash empties the highest slot first.** Each auction fill takes MBRN from the
   highest occupied slot down. A wiped slot restarts at a 1:1 rate (an epoch counter voids
   the old vault tokens).
6. **Revenue is split over slots by first-loss depth** (section 6).
7. **The supply floor stays.** Below 1,000 MBRN there is no reading.
8. **Bounded gas.** No loop over deposits of other users. Loops are over at most 90 slots
   (slash, revenue split) or at most 100 deposits of one user (stake and revenue reads).

## 4. Storage added to `LtvDisco`

| Name | Type | Purpose |
|---|---|---|
| `_slots[asset][slot]` | `SlotPool {mbrn, vt, revPerVt, lastRate, epoch}` | The slot pool |
| `slotBitmap[asset]` | `uint256` | Bit s is set when slot s holds MBRN. Skips empty slots |
| `ltvWeightedMbrn[asset]` | `uint256` | Σ(slot × mbrn), the LTV numerator |
| `depositSlotOf[key]` | `{uint8 slot, uint64 epoch}` | The deposit's live slot. `BackingDeposit` is unchanged, so every 7-field reader still decodes |
| `_depositRevSnap[key]` | `uint256` | Slot revenue accumulator at the deposit's last settlement |
| `depositPendingVt[key]` | `uint256` | Vault tokens reserved by the deposit's unstake requests |
| `_epochEndRevPerVt[asset][slot][epoch]` | `uint256` | Accumulator when an epoch was wiped, so a wiped deposit still claims what it earned |
| `_ltvTrack[asset]` | `{uint128 applied, uint64 checkpointAt, bool seeded}` | The rate-limited reading |
| `completedUnstakePayout[requestKey]` | `uint256` | Exact MBRN a completed unstake paid (for wrapper vaults) |

**Deleted:** `depositLossIndex`, `lastVTRate`, `_userVtTotal`.
**Constants added:** `DISCO_SLOT_STEP` (1e16), `MAX_DISCO_SLOT` (90; raised to 100 by R134 on 2026-11-23),
`MAX_LTV_MOVE_PER_PERIOD` (5e16), `LTV_GLIDE_PERIOD_S` (14 days). The last two have the
same names and values as on `master`.

## 5. Every consumer and what changes

| Consumer | Before | After |
|---|---|---|
| `Collateral.currentMaxLTV` (`:376-392`) | Reads 90 % for any covered asset | No code change. It reads the stake-weighted, rate-limited slot average. `LtvDisco` calls it once per asset to seed the reading at the value the asset already had |
| Cdp borrow, withdraw, solvency (`Cdp.sol:1567`, `:4846-4856`) | Position line = 90 % (borrow line 87 %) for a covered asset | No code change. A position's stored line follows what stakers voted, at 5 pp per 14 days. It is refreshed at deposit and withdraw, as before |
| Cdp liquidation | Reads the stored line | No code change. A position borrowed at a line that later glides down is liquidatable only after its line is refreshed (pre-existing behaviour, board 2026-09-21 row 5b; `master` fixes it) |
| Bad-debt cascade, Disco step (`Cdp._absorbBadDebt` → `queueAuction` → `Auction` → `sendMBRNForSale`) | Pro-rata index | Same calls, same caps, same freeze. The fill now walks slots from the highest down. Q4 is fixed by construction |
| Revenue (`RevenueDistributor` → `addExcessYield`; `addRevenue`) | `pool × userVt ÷ totalVt − claimed` | Split over slots at booking time, then per-deposit accumulators. Same interface |
| Oracle-route votes and quote votes (`_voterStake`) | Asset-level vault tokens × (1 − index) | Σ over the voter's deposits of effective MBRN, net of pending unstakes. A raw vault-token sum is no longer a stake measure |
| `DiscoCapVoting.committedWeight` | Raw vault tokens − pending | Effective MBRN per committed deposit (`depositVotingBalanceOf`) |
| `DiscoVault` (curator wrapper) | Priced completed unstakes with `depositLossIndex` | Reads the exact payout the disco recorded. Slot moves are now real |
| `FrontendLens.previewClaimRevenue` | Rebuilt the claim from three getters | Reads `pendingRevenueOf`, the same walk the claim settles |
| `Acquisition.submitDeposit` (`:421`, passes slot 0) | Slot ignored | `depositOnBehalf` maps slot 0 to the asset's current average slot, so the deposit does not move the reading. Acquisition itself is unchanged |
| `MBRNSentForSale` event | 4th field = loss index | 4th field = asset MBRN after the slash |

## 6. Revenue per slot — one deliberate change from Rust

Rust weights a **slot** by 1 ÷ √(deposits above + average slot size), whatever the slot
holds. A minimum deposit alone in a slot above everyone takes a full slot weight.

Worked example, three honest slots of 1,000 MBRN at 60, 61 and 62 %:

| Case | Rust formula | This PR |
|---|---|---|
| No attacker: shares of slots 62 / 61 / 60 | 43.8 % / 31.0 % / 25.3 % | 57.7 % / 23.9 % / 18.4 % |
| 1 MBRN alone at slot 90 | takes **31.5 %** of revenue | takes 1.8 % |
| 1 MBRN in each of 21 empty slots (70–90) | takes **93.1 %** | takes 8.3 % |

This PR keeps the Rust curve (pay ∝ 1 ÷ √ of the stake slashed before you) and applies
it per token. A slot is paid the integral of the curve over the depth it occupies:

```
share(slot) = (√(above + mbrn) − √(above)) ÷ √(total)
```

- The terms telescope, so shares sum to at most the amount.
- A share depends only on where the stake sits in the loss order. Splitting stake over
  slots or merging slots changes nothing, so dust slots earn dust.
- One occupied slot gets everything, which is the old pro-rata result.
- The first-loss stake is still paid much more per token than the last. In the example,
  21 MBRN at the top earns 8.3 % of revenue with 0.7 % of the stake, and is wiped by the
  first 21 MBRN of bad debt.

This is a capital-distribution rule among opted-in stakers. It is owner decision D-1.
The Rust flaw should be fixed in Rust too if that contract is ever used again.

## 7. The reading is rate-limited — and why it lives in `LtvDisco` on this line

**Owner ruling 2026-09-22:** an asset's LTV may move at most 5 pp per 14 days, both
directions ("It should be a 5% change cap"). That glide is built in `Collateral` on
`master` (`pokeLtv`, `targetMaxLTV`). **It is not on `feat/curator-incentives-integration`.**
The two lines have no common commit in this clone, and `Collateral.sol` is 593 lines here
and 984 on `master`.

Without a bound, the fix would let a stake raise or cut an asset's LTV in one block. So
on this line the bound is inside the reading:

- `queryAverageLTV` returns `applied` moved towards the target by at most
  `5 pp × elapsed ÷ 14 days`.
- Every action that changes the target checkpoints first. So the target is constant
  between checkpoints, the view is exact without a poke, and idle time banks nothing.
- The first reading of an asset is seeded at what `Collateral.currentMaxLTV` returns at
  that moment (`temp_ltv`). So the first 1,000 MBRN cannot jump the asset either.
- Inside the 90-day onboarding window Collateral ignores Disco, so the glide does not run
  there. The checkpoint is set to the window end (`_ltvReseat`, `_ltvPinToOnboarding`).
  The reading starts to move at the window end, from `temp_ltv`, at 5 pp per 14 days.
  Without the hold the reading would bank 5 pp × 90 ÷ 14 ≈ 32 pp that no borrower saw,
  and the asset would step by that much in the block the window ends (defect R70).
  Stakers that gave an asset a reading before Collateral knew it are pinned to the
  onboarding line when the asset is onboarded.
- The seed read is a plain call behind a `code.length` check. There is no `try`: a wired
  Collateral that cannot answer for an asset it registered must fail loudly.
- It uses the owner's numbers (5 pp, 14 days). It does not copy the window and
  direction-lock rules of the `master` glide.

When the lines are joined, the `master` glide and this one stack: same slope, about one
window more lag. That is safe. Keeping one of them is owner decision D-3.

**Limits that this PR does not fix on this line (they exist today):**

- When stake falls below the floor the reading drops to 0 and Collateral returns
  `temp_ltv` at once.
- A position's stored line is refreshed only at deposit and withdraw.

## 8. Manipulation analysis

Direction an attacker wants: **LTV up** before a borrow against bad collateral. **LTV
down** to liquidate borrowers. **Loss order**: out of the first-loss slot before a slash.
**Revenue**: a large share for small stake.

| Attack | What stops it | Test |
|---|---|---|
| Flash stake at slot 90, borrow, leave | The reading moves 0 in the block and at most 5 pp per 14 days. The stake is locked for the unstake period and is first-loss the whole time | `test_Manipulation_flashStakeCannotRaiseLtv` |
| Flash stake at slot 1 to cut the LTV and liquidate | Same bound, other direction | `test_Manipulation_flashStakeCannotCutLtv` |
| A step at the 90-day hand-off (R70) | The reading is held at `temp_ltv` until the window ends, then moves 5 pp per 14 days | `test_Onboarding_readingIsHeldUntilTheWindowEnds`, `test_Onboarding_stakeBeforeRegistrationIsPinnedAtBootstrap` |
| Dust: 1 wei or 1 MBRN to set the LTV | Supply floor: no reading below 1,000 MBRN. The first reading starts at `temp_ltv` | `test_SupplyFloor_*`, `test_Seed_firstReadingStartsAtTempLtv` |
| Vote high, step down just before the loss | Down-move needs a 14-day intent. The stake is slashed in the old slot until the move executes. Execution is blocked while an auction is active | `test_LowerMove_stillFirstLossUntilExecuted` |
| Vote high with someone else's money at risk | The slash takes the highest slot first. A low voter loses only after every higher slot is empty | `test_Slash_highestSlotLosesFirst` |
| Lying `isLowerLTV = false` on a down-move | The direction is read from the stored slot | `test_MoveDeposit_lowerDirectForbidden` |
| Cheap vote weight: deposit into a 99 %-slashed slot for many vault tokens | Votes and cap votes count effective MBRN, not vault tokens | `test_VoteStake_isEffectiveMbrnAcrossSlots` |
| Dust slot above everyone to take revenue (the Rust flaw) | Section 6 | `test_Revenue_dustSlotEarnsDust` |
| Fresh deposit claims old revenue | Per-deposit snapshot of the slot accumulator | existing `test_submitDeposit_C2_*` |
| Auction buyer leaves 1 wei in a slot to inflate vault tokens | A slot below 1 MBRN per 1e9 vault tokens is wiped; inflation per epoch is bounded | `test_Slash_rateFloorWipesSlot` |

**Who loses when the LTV is voted too high:** bad debt reaches Disco after the reserve
and Disco's pending revenue. Then the highest slot is emptied, then the next. Stakers
who voted lowest lose last. Only then junior and senior tranches. A staker cannot leave
a slot faster than 14 days (down-move) or the unstake period, and both are public.

**Residual risk, stated plainly:** stake can still move an asset's LTV to 90 % given
time. A group with a large stake can do it over months. The tranches behind Disco did not
vote. The playbook's entry-and-exit test applies to them: they can see the glide for
weeks and exit. That is the owner's model; it is not a new exposure of this PR, which
lowers today's reading (90 % for every covered asset).

## 9. Owner decisions (each with context)

**D-1. Revenue weights between slots.** *What it is:* how one asset's Disco revenue is
divided between stakers in different LTV slots. *Today:* pro-rata to stake; the slot does
not matter. *Rust:* per-slot weights that a dust slot can capture (section 6). *This PR:*
the Rust curve applied per token. *Options:* (a) keep this PR's rule; (b) pro-rata, which
pays nothing for first-loss, so each staker's best move is the lowest slot; (c) the exact
Rust rule, which is capturable. The rule is one function (`_distributeRevenue`).

**D-2. Loss order inside Disco.** *What it is:* which stakers of an asset lose when its
bad debt reaches Disco. *Today, and `BAD_DEBT_WATERFALL.md` §2.2:* all lose the same
fraction. *Rust, and this PR:* the highest LTV slot first. *Cost of this PR's choice:*
a per-slot pool, a loop over at most 90 slots per auction fill, and a top slot can be
wiped by a small loss. *Cost of pro-rata:* a 50 % voter pays for a 90 % vote.

**D-3. Two glides after the lines join.** *What it is:* `master` rate-limits the LTV in
`Collateral`; this PR rate-limits the Disco reading because this line lacks that code.
*Options:* keep both (safe, slower), or drop the Disco one when the `master` glide lands
here. Also decide which line is the one to keep building on: `master` has the LTV glide,
the per-listing `max_ltv_cap` and the 96 % no-delay class, and this line does not.

**D-4. Acquisition deposits.** *What it is:* `Acquisition.submitDeposit` forwards MBRN to
Disco with slot 0. *This PR:* slot 0 from Acquisition means "no opinion" and joins the
asset's current average slot. *Alternative:* give Acquisition a slot input.

**D-5. Default band.** *What it is:* the slots an asset accepts when no queue exists
(`createQueue` is owner-only and dies at renounce; Q82 numbered this R71). *This PR:*
slots 1 to 90 (1 to 100 since R134, 2026-11-23). *Alternative:* a band set at onboarding, for example around `temp_ltv`.

## 10. What is not ported, and why

| Rust or Quint | Not ported | Reason |
|---|---|---|
| Partial `move_deposit` (new deposit id for the moved part) | Moves take the whole deposit | The key stays stable for wrapper vaults (`DiscoVault` books by key) |
| `update_queue` (expand or contract the band) | Not built | The port has no owner after launch. A band is set once by `createQueue` or is the default |
| Inactive (out-of-band) slots earn nothing | Stake outside a later-created band keeps counting; the reading is clamped to the band | No path creates that state after launch |
| Top-up of an existing deposit (`deposit_id`) | Not built (was not built before) | A new deposit in the same slot is equivalent |
| Per-event revenue ledger, compound swap | One accumulator per slot; no compound | Same payout, O(1); compound was already out (port plan #2) |
| Average over several assets in one query | One asset per call | The only consumer reads one asset |
| §4 averaging with the lending-pool ratio (`AUTONOMOUS_COLLATERAL.md` §4) | Not built | No lending-pool ratio exists in the code (Q82, R72). Out of scope here |

## 11. Invariants (two-sided; attacker direction named)

| Invariant | Attacker wants |
|---|---|
| Σ slot `mbrn` == `assetTotalMbrn` (equality) | Above: phantom stake raises votes. Below: stranded MBRN |
| Σ slot × `mbrn` == `ltvWeightedMbrn` (equality) | Above: LTV up without stake |
| Bit s of `slotBitmap` set ⇔ slot s holds MBRN | A hidden slot escapes the slash |
| min occupied slot ≤ target ≤ max occupied slot | Above the max: an LTV nobody voted |
| MBRN balance ≥ `assetTotalMbrn` summed over assets | Below: insolvent exits |
| CDT balance ≥ Σ pending revenue | Below: last claimer unpaid |
| Reading moves ≤ 5 pp per 14 days, both ways | Faster: flash vote |

Three predicates are appended to `InvariantId` (append-only): `LD_slot_mbrn_sums_to_asset_total`,
`LD_ltv_numerator_matches_slots`, `LD_ltv_target_within_occupied_slots`.

## 12. Sources

- Solidity `ef15d94` / `bc943889`: `contracts/LtvDisco.sol`, `contracts/Collateral.sol`,
  `contracts/Cdp.sol`, `contracts/DiscoCapVoting.sol`, `contracts/vaults/DiscoVault.sol`,
  `contracts/lens/FrontendLens.sol`, `contracts/Acquisition.sol`.
- Rust `c87c2ff`: `contracts/ltv_disco/src/{execute,query,state}.rs`,
  `packages/membrane/src/ltv_disco.rs`, `contracts/cdp/src/query.rs`.
- Quint: `specs/quint/organs/ltv_disco.qnt`. Specs: `specs/AUTONOMOUS_COLLATERAL.md` §1–§8,
  `specs/BAD_DEBT_WATERFALL.md` §2.
- Board: defect R57 (2026-11-12), owner rulings 2026-11-13, NOTE Q82 (2026-11-13), task
  Q4, LTV-change parity audit (2026-09-21), owner ruling 2026-09-22 (LTV change cap).
- `master` @ `af303f7`: `contracts/Collateral.sol` (glide), `contracts/lib/Constants.sol`.
