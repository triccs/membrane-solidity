# Breeding & Pet-NFT Stables — design of record

Owner decisions locked 2026-08-30. Every constant below is measured
(`demo/analysis/breed.js`, `molt.js`, `younglings.js`) or a cited PFL fact
(`research/photo-finish-live.md`).

## Decisions

1. **Pets are ERC-721 NFTs; wallets own stables.** A brain's id becomes the
   tokenId (not the owner address). This is the structural refactor — see
   migration stages below.
2. **Stud market**: an owner lists a pet at stud for a self-chosen BYTES fee
   (paid TO the owner — same philosophy as the 30% fielding share: strong
   brains earn passively). The requester additionally pays a flat CDT charge
   routed to the RevenueDistributor, like the mint — anti-spam + protocol
   revenue in one act. (PFL comparison: 20% rake on their stud market.)
3. **Retire-to-breed, racing only, no breed cap.** First breeding permanently
   retires the pet from racing entries (league/wagers/tournaments); it remains
   breedable indefinitely and its history/scouting stay visible. This is PFL's
   verified pattern ("already-retired, breed-only" horses — can breed, can
   never race, no documented breed cap) and answers the owner's supply
   concern: population does NOT halve per breed — each breeding is +1 child,
   and each bloodline founder exits the racing pool exactly once. Stud pricing
   is the ongoing throttle; a per-pet breed cooldown is an optional soft brake.
4. **Young-brain discount: 40% inheritance.** Child inherits each state of the
   parents' crossover with p=0.4 (then standard 15% mutation). Measured: 0%
   race-ready at birth (training still matters), 63% converged after 80
   training races vs fresh brains' 38% @80 and ~160-race budget — lineage
   halves the road, training finishes it.
   DUEL brains (owner ruling 2026-09-28): the child also inherits the RPS +
   Lane Blotto duel brains — each of the 13 duel rows from one parent by a
   seeded coin, then standard mutation. The win/loss/draw record is not
   inherited. `BrainStore._inheritDuel`.
   Young-brain row drop on duel brains too (owner ruling 2026-09-29): each
   duel row is KEPT with p = inheritPct/100 (the same rule the movement brain
   uses, salt `seed ^ 0xD0E3`, keyed by the row index); a dropped row is reset
   to BLANK (all zero) and is not mutated. It applies to every brain kind —
   duel brains are tabular even under an NN movement brain, whose weights
   ignore inheritPct. So a bred foal (inheritPct 40) keeps ~40% of its duel
   rows, while exact clones (inheritPct 100, mutatePct 0: GhostPack clones,
   frozen wager snapshots, IG / daily ghost snapshots) stay byte-exact copies
   and buds (inheritPct 100, mutatePct 15) keep every row. Mirrored in
   `demo/engine.js` `ENGINE.chain.breedBrains`; pinned by
   `test/BrainStorePlug.t.sol::test_breed_inherits_duel_brains` and the
   DemoParity dumps (`_dumpDuel` of the 40% tabular and NN children).

## Critical implementation constraint (measured)

**Bred pets start on a COOLED training schedule** (ε floor ~15–20%), not the
from-scratch 90% ramp. Full or partial inherited brains are CORRUPTED by the
high-ε restart (100%-inheritance children degraded from 88% race-ready to
0–25% after "training"). Schedule keys off a `bred` flag, not trainRaces.

## What already exists (do not rebuild)

- `QRaceEngine.breedBrains(parentA, parentB, childId, seed, mutatePct)` —
  wipes child, crossover + mutation, mutatePct 0 = clone. Production-tested by
  the Ghost pack. Needs ONE extension: an inheritance-fraction parameter
  (p=0.4 row-drop) — or implement the drop in the Breeding contract by
  post-pruning... no: rows live in engine storage; add `inheritPct` param.
- Probation pattern (GhostPack.molt): children can be broken (~17–25% at full
  inheritance); at 40% the child is unrated by design and the HEALTH BADGE
  (healthOf) is the natural probation — newborns are Unrated until they build
  a record, and cannot enter wagers until Healthy. No extra machinery.
- 70/30 fielder/owner split, scouting consent, health gating — all compose
  with tokenIds unchanged in spirit.

## Migration stages (each lands green independently)

1. **PetNFT.sol** (ERC-721, tokenIds from 1) + PocketGP pet storage rekeyed
   address→tokenId with a legacy shim: existing address-keyed pets migrate via
   `claimToken()` minting tokenId to the owner and moving state. Engine carIds
   become tokenIds (uint256 already — no engine change). Views gain tokenId
   variants; address variants resolve owner→primary token during transition.
2. **Downstream rekey**: healthOf/recentFinish, scouting/fielding (field a
   TOKEN), Standings rows, Wagers carA/carB, Tournament entries, GhostPack
   untouched (its ids never were addresses). UI: stable view in GARAGE
   (list of owned pets, active-pet selector), scout drawer by token.
3. **Breeding.sol**: stud listings (list/delist/price), breed(tokenA, tokenB)
   = burn BYTES stud fee to owner + CDT to RevenueDistributor + retire-check +
   engine.breedBrains(..., inheritPct=40) + mint child NFT to the requester +
   set bred-flag (cooled schedule) + retire parents' racing on first breed.
4. **UI/demo**: breeding parlor (browse studs, pedigree view, generation
   lore), demo mirror with bot studs.

## Amendment — PLAYABLE-BUT-INERT (owner ruling 2026-08-30)

Refines decision #3. Retirement no longer *fully bars* a pet from the fun
venues — it makes retired pets **economically + cognitively inert** while
keeping venue ACCESS for fun (PFL substitute-value research). Rules:

1. **Zero BYTES payouts.** Ghost challenge, the free daily, and Workshop races
   pay a retired pet nothing. Circuits/league/wagers/tournaments stay barred
   outright (already gated by `healthOfToken == HEALTHY`). The **wagered daily
   reverts** (`PetRetired`) — a wager needs a payout path, so retirees don't
   stake. The ghost challenge is allowed as an exhibition: the stake is **not
   burned** and nothing is paid. Workshop authors still earn `AUTHOR_SHARE`
   from other racers — that is track revenue, unaffected. Feeding/care/
   cosmetics unchanged.
2. **Brain frozen forever.** `train` / `trainBatch` / `clearHead` revert
   (`PetRetired`) for a retired pet — a stud is a purchasable PRODUCT and its
   Q-table IS the bloodline (`breedBrains` inherits it); training-after-retire
   is stud-fee pumping on a moving target, and wiping it would rug lineage
   buyers. Venue races run in **no-learn** mode: the movement Q-table is
   already frozen by `cfg.training == false`, and a new `RaceCfg.noLearnMask`
   bit freezes the duel (Lane Blotto) brain too, so a retiree's brain hash is
   byte-identical before and after any venue run. Same invariant as the ghost
   commit-reveal brain-freeze, extended permanently.
3. **Progeny surface.** `Breeding.childCount(tokenId)` counts a pet's foals
   (both parents, per breed) as a cheap badge; the UI enumerates the actual
   children by scanning the `Bred(child, stud, dam, generation, studFeePaid)`
   event (stud = indexed topic2, dam = indexed topic3). Stud cards show
   progeny count + a winning-progeny count — the PFL-proven driver of a rising
   stud fee.

## PFL facts relied on

- Retired horses breed without a cap; retirement gates racing only. [V 2-1]
- ZED RUN uncapped breeding → 420k horses → death spiral; PFL Gen-0 hard cap
  5,000. Genesis-cohort caps protect early owners; CDT pricing is our soft
  cap — consider an epoch cap on fresh (non-bred) mints later.
- Breeding fees were a top-3 sink and grew 6× 2024→2025 in PFL's own numbers.
