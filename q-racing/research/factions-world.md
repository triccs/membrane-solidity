# Factions World — a persistent multiplayer substrate (design memo v1, 2026-09-28)

Owner idea (2026-09-28): "a separate multiplayer world as a substrate for
factions etc, where farming gets you food and people battle etc, like
Minecraft factions/skyblock."

Why now: co-op farming is approved (OPEN-QUESTIONS.md ruling #10, 2026-09-27)
and BUILT as a mode (PLOT 0xD0, EV_HARVEST, EVENT_COUNT — coop-farming.md
"MEASURED 2026-09-06, L2 step 2b"), but it has no free multiplayer home:
"WorldCampaign/WorldLoops are SOLO; the only multi-pet surface is a paid
WagerEscrow tournament. A FREE co-op race venue does not exist yet"
(coop-farming.md:137-140). Tournaments are 1v1/8-pet brackets; W6 only trains
and certifies farmers. This memo proposes the home.

**Status: DESIGN ONLY. Nothing here is built or measured.** Claims are tagged
MEASURED (with the source finding / test), CODE (read from source, file:line),
or ASSUMED (reasoned, unmeasured — each needs a gate before it is relied on).
Line numbers are as of 2026-09-28; another lane is editing contracts
concurrently, so re-grep before quoting.

---

## 0. TL;DR

- The world is a **map of regions**. Each region is an ordinary TrackManager
  track (<= 8 pets, the engine hard cap) plus a **persistent overlay** (plot
  states, dug cells, claims) that survives between **epochs**. One epoch of
  one region = one **resumable, non-training race** of frozen clones, cranked
  permissionlessly in chunks.
- **Pets act; players teach and command.** Players never steer; they breed
  and certify specialists elsewhere (W6 farmers, deathmatch fighters, carry
  runners), then issue **deployment orders** between epochs (which frozen
  clone goes to which region). The world is an EVAL arena; learning happens
  in curriculum worlds. This is exactly the "players are teachers" thesis
  (evolution-tree.md "INVERTED GHOST"; training-levers.md principle 1).
- **Food is an in-world, non-transferable ledger** earned only by EV_HARVEST
  events; it pays region upkeep and pet "nerves" (race eps), never mints
  BYTES, and is never buyable. That keeps it out of the sybil/pay-to-win
  surface the owner has already fenced (inverted-ghost.md §9; DEV-NOTES.md:371).
- **Three hard engine gaps** block anything beyond an MVP: (G1) there is no
  first-class team — TEAM payee means "every car in the race" and the dm cone
  targets ANY live car; (G2) overlays are race-local and cannot be seeded from
  or read back to persistent state; (G3) the registry forbids harvest + HP in
  one ModeSpec. All three are rules-module / runner work, not BrainStore work.
- The single biggest science risk: **fighting strangers**. D12 sparring skill
  measured WORSE than sense-off against never-met opponents (53.9% vs 65.7%,
  scuffle-and-state-expansion.md §3b), and fire-at-CAR is rare without a
  curriculum (deathmatch.md "Verdict"). Raid/defense brains may not transfer.
  Phase 1 is gated on measuring exactly that.
- Budget: a full 8-NN-car, 100-tick region epoch is ~31.9M one-shot / 5 chunks
  of <= 11.2M (MEASURED, rules-modules.md §7 item 4). A 64-region world is
  ~2-3.6B gas per epoch. Epochs must be slow (daily) or regions few.

---

## 1. Core loop and fantasy

### 1.1 The fantasy in one paragraph

A shared, persistent map of small regions — fields, quarries, forts. Your
faction's pets live there: farmers shuttle between plots, guards hold
chokepoints behind hurdle cover, raiders dash in to harvest an enemy's ripe
field and get out. You never touch the stick. What you control is WHO is
there, what they were TAUGHT, and where you SEND them next. When your raid
fails you do not click harder; you go build a curriculum that teaches a pet
to beat that specific fort, certify a bud on it, and redeploy. The map is the
exam; your breeding program is the answer.

### 1.2 What players actually DO (the verb list for humans)

| Player action | When | On-chain? | Reuses |
|---|---|---|---|
| Breed/bud a specialist, train it on a curriculum, certify it | any time, off-world | yes | CommunityCampaign bud/train/trial; W6 Farm, deathmatch worlds; entry worlds |
| **Mirror-train against enemy terrain**: publish a copy of a region's track (tracks are public) as a rung and train on it | any time | yes | Workshop publish + registerEntryWorld |
| Deploy a frozen clone into a faction slot | between epochs | yes | CampaignLib.cloneFrozen (CampaignLib.sol:92) |
| Issue orders: assign unit -> region, stance (FARM / HOLD / RAID) | before an epoch's order cutoff | yes | new FactionWorld contract |
| Spend food/materials on region orders (upkeep, fortify, plant) | between epochs | yes | new |
| Found/join a faction, set members, propose alliances | any time | membership yes, diplomacy social | new |
| Crank an epoch | any time after cutoff | yes, permissionless | WagerEscrow.crankTournament pattern |
| Watch replays, read tallies, diagnose, retrain | always | off-chain UI | RaceReplay events |

Stance is not steering. It selects which region's race the unit enters and,
at most, which mode row applies to it (ASSUMED design: a stance maps to a
per-car reward row the brain ignores at eval — it only changes WORLD scoring,
because eval races do not train). The pet plays its frozen policy.

### 1.3 Roles are breeds, not emergent behavior

Coop-farming measured that division of labor CAN emerge under team credit
(#41) but is geometry-fragile: on open non-blocking fields team credit
free-rides and individual credit is the robust arm (#47; owner ruling
2026-09-06 "DEFAULT CREDIT = INDIVIDUAL", coop-farming.md). So the world does
NOT rely on in-race role emergence. Roles are **certified specializations**
(evolution-tree.md "evolution flows through Ghosts"; verb-frontier.md "The
bloodline pattern"):

| Role | Certified where | Verbs used | Kind |
|---|---|---|---|
| FARMER | W6 Farm (bar 20, coop-farming.md "Trial bar v2") | CONTACT on PLOT (tend/harvest), movement | 2+ |
| GUARD | a deathmatch world (#45 config: box 5-7, hp 40-64, fairness ON) | move+FIRE at CAR, hurdle cover | 3/4 |
| RAIDER | a carry/CTF world (EV_DELIVER, CARRY v1) + fire | CARRY pickup/deliver, move+FIRE, JUMP | 3/4 |
| DIGGER (phase 3) | a DIGGABLE world (not yet built) | JUMP on DIGGABLE = burrow | 3/4 |

A faction's "army composition" is its breeding strategy. This is the
existing game, pointed at a map.

---

## 2. Persistent world state on-chain

### 2.1 Why a persistent map breaks the race-scoped model (CODE)

- **Races are ephemeral memory sims.** `Sim` is memory-only; every overlay is
  "Fresh per runRace call" and "the storage tile grid is NEVER mutated"
  (QRaceEngine.sol:655, :677, :694). Crates respawn, plots reset to untended,
  every race.
- **Tracks are immutable.** TrackManager.addTrack is authoring-gated
  (TrackManager.sol:101, :109) and stores tiles + BFS progress once; there is
  no tile-write path. Max 4096 cells (TrackManager.sol:77, :114).
- **No readout of end-of-race world state.** LastRace readouts are per-car
  tallies only: getLastRaceDm / Harvest / Rams / Carry / Drafts
  (QRaceEngine.sol:922-955). A world can learn "car 3 harvested 4" but not
  "cell (5,2) is now harvested".
- **A race is <= 100 ticks** (MAX_RACE_TICKS_BOUND, QRaceBase.sol:34) and
  **<= 8 cars** (`require(n >= 1 && n <= 8, "cars")`, QRaceRunner.sol:385).

So "persistent" must be built as: persistent overlay store + per-epoch race
that seeds from it + a commit of the new overlay afterwards. There is a clean
precedent inside the engine: the **duel overlay** is loaded from BrainStore on
first use, mutated in-race, and committed after the race only for writable
ids (rules-modules.md §2 "In-race duel learning without writes"). A world
overlay is the same shape, keyed by (world, region) instead of carId.

### 2.2 Options

| Option | Mechanism | Engine change | Cost / risk |
|---|---|---|---|
| **A. Track-per-epoch** | Bake region state into tile bytes; publish a NEW track each epoch (dug cell -> road, fort -> WALL/HURDLE) | none | addTrack of a region + BFS every epoch (UNMEASURED); plot sub-states (tended/ripe) are NOT tile-expressible today — plots always start untended |
| **B. Module-seeded overlay** (recommended) | A v2 rules module, at tick 0, STATICCALL-reads a `WorldStateStore` view (modules may read any contract, rules-modules.md §3) and seeds its class overlays in-image; the runner already checkpoints class overlays between chunks (QRaceCkpt, rules-modules.md §7 item 4) | runner: one new LastRace readout of FINAL class overlays (<= 4096 B, SSTORE2) | module-only for the seed; the readout is a runner edit (owner-grade review — runner is not permissionless) |
| C. Optimistic state commitment | Keeper posts new state root + blob; anyone can challenge by re-running the deterministic race on-chain | none in engine | the fraud proof IS a full race (31.9M); adds a dispute window + bond; overkill while races fit in chunks |

Recommend **B**, with A as the MVP fallback (no engine edits) for topology-only
changes. C is only worth it if regions outgrow chunked settlement.

### 2.3 Epochs, cranking, and orders

```
epoch e:  [ORDERS open] --cutoff--> [LOCK: snapshot units, seed = f(world, e)]
            --crank*--> per region: beginRaceRules -> stepRace(20)* -> finishRace
            --> commit: tallies -> resource ledger; final overlay -> WorldStateStore
            --> upkeep/decay applied lazily on first touch in epoch e+1
```

- **Resumable races exist** (CODE: beginRace/beginRaceRules/stepRace/finishRace,
  QRaceEngine.sol:790-825) and are bit-identical to runRace at any chunk size
  (MEASURED, test/ResumableRace.t.sol, incl. a crate + plot EVENT_COUNT field).
  Constraints that fit this design exactly: NON-training only
  (`ResumableTraining`), and brains must not change while a race is open —
  "holds for frozen clones" (rules-modules.md §7 item 4). Deployed units ARE
  frozen clones, so both hold by construction.
- **Only the beginning caller may step/finish** (QRaceEngine.sol:789), so the
  FactionWorld contract is the engine caller and exposes a permissionless
  `crankRegion(region, maxTicks)` wrapper — the WagerEscrow.crankTournament
  shape (WagerEscrow.sol:686), whose docstring already argues "WHO cranks and
  in how many chunks cannot change the outcome".
- **Cranker tip: MISSING.** grep finds no tip/bounty anywhere in src/.
  WagerEscrow relies on the interested party cranking. A shared world needs a
  paid crank or it stalls: a per-epoch crank bounty funded from the world's
  fee pool, paid per completed chunk. (OWNER DECISION D4.)
- **Seed** is a pure function of (world, region, epoch) — the dailies idiom
  (inverted-ghost.md §9 "The seed is a pure function of (world, day, track)").
  No block-hash dependence, so no cranker can grind outcomes.
- **Liveness:** if an epoch is not cranked by cutoff+T, the region's epoch is
  VOID (no tallies, no upkeep charged) and the next epoch proceeds from the
  last committed state. Never block the world on one region.

### 2.4 Gas budget (real numbers)

MEASURED inputs:
- 8-NN-car GOOWEAVE (17x15 = 255 cells, neural-brain-v1.md:739), 100 ticks:
  **31.9M one-shot**; 20-tick chunks -> 5 steps, largest **11.2M**; 25-tick
  largest 12.6M; ~3M fixed overhead per step (rules-modules.md §7 item 4).
- 8-car venue races 30.2 / 34.7 / 19.4M (GOOWEAVE / BOOSTGLIDE / PAIRMERGE);
  4-NN-car heats 13.1 / 13.5 / 8.5M (DEV-NOTES.md "Chunked tournament
  settlement").
- Worst cold 4-car race on the largest admissible track (4096 cells) stays
  under 24M at 100 ticks; cost ~linear in ticks (QRaceBase.sol:26-33,
  test/GasCeiling.t.sol).
- v>=2 modules run under a 30M STATICCALL cap (QRaceRunner.sol:671).

DERIVED (arithmetic on the above, not separately measured):
- Marginal cost ~= 31.9M / (8 cars x 100 ticks) ~= **40k gas per NN car-tick**
  (an upper bound — it includes setup); the 4-car heat gives ~33k.
- One region epoch (8 NN units, 100 ticks) ~= 32M; chunked total is
  <= 5 x 11.2M = 56M (the sum of chunks is not reported; bound it, then
  measure).
- **Max pets per region per epoch = 8** (hard cap). World capacity per epoch
  = 8 x regions.

| Regions | Units/epoch | Gas/epoch (one-shot .. chunked bound) |
|---:|---:|---|
| 4 (MVP) | 32 | 128M .. 224M |
| 16 | 128 | 0.5B .. 0.9B |
| 64 | 512 | 2.0B .. 3.6B |

ASSUMED cost framing: the dollar cost is gasPrice x the above and belongs to
whoever cranks. At a daily epoch this is a per-day world-level cost; at an
hourly epoch it is 24x. **Epoch cadence is the main cost dial.** Region size
beyond ~255 cells with 8 cars is UNMEASURED (the 4096-cell ceiling was
measured for 4 cars); gate G-GAS in §7 measures it before any map is authored.

A cheaper arm worth measuring: **4-unit regions** (2v2 or 4 farmers):
~13M per epoch one-shot (the heat number) fits in one tx with no chunking.

---

## 3. Resources and economy

### 3.1 Resources

| Resource | Faucet (earned only by events) | Sinks | Form |
|---|---|---|---|
| FOOD | EV_HARVEST tallies of the faction's units in a region epoch (CampaignLib.eventTally reads them, CampaignLib.sol:216) | region upkeep per epoch; per-unit rations (nerves); plant orders | in-world ledger, per faction, NON-transferable |
| MATERIAL (phase 3) | a DIGGABLE (0xB0) burrow event — JUMP on DIGGABLE (l2-rules-as-data.md "The verb model"; verb-frontier.md Tier 2) | fortify orders (overlay WALL/HURDLE on claimed cells) | in-world ledger |
| HAZARD/fire (phase 4) | none — BURNING 0x70 / FLAMMABLE 0x80 / HAZARD 0xC0 are map features and raid tools | destroys plots/fortifications in the overlay | overlay state |

Reserved class bytes exist and are registerable today but play as road until
their engine row ships ("INERT-DEGRADE", l2-rules-as-data.md ~:790-807:
`speed()` clamps a reserved byte to 1). So a map can be authored with DIGGABLE
and HAZARD cells NOW and gain behavior when the v2 module lands — no re-author.

### 3.2 Food <-> pet hunger (the PocketGP link)

CODE: PocketGP `feed` burns BYTES (`token.burn(player, SNACK_PRICE[...])`,
PocketGP.sol:483-487); mood maps to race epsilon ("nerves", PocketGP.sol
`_raceEpsPct`), and "Care = hunger/mood only, and it never gates play"
(README.md:485; PocketGP.sol:23).

Design: **in-world hunger mirrors PocketGP exactly and stays in-world.** A
unit's ration state (fed / peckish / starving from the faction's food
ledger) sets that car's entry in `RaceCfg.raceEps` (the D5 per-car nerves
array) for the epoch race. Starving units still deploy and play — just
shakier, which matches the owner's no-energy-meter rule. Food never gates
play; it tilts it.

Cross-feeding PocketGP from world food (food -> satiation without burning
BYTES) is tempting but creates a BYTES sink bypass and a cross-contract write
into PocketGP. **OWNER DECISION D2.** Recommendation: keep world food
world-local in v1.

### 3.3 Where BYTES / CDT / USDC fit (rulings honored)

Rulings in force:
- Protocol game fees are **USDC -> Treasury -> TransmuterSenioritySink**
  (DEV-NOTES.md:320-329; Treasury.crank, Treasury.sol:142).
- Community worlds charge **CDT or BYTES** fees and **never mint BYTES**
  ("Community worlds must never mint BYTES: free, unlimited buds would make any
  faucet a sybil farm", inverted-ghost.md §9; CommunityLoops.sol:15).
- **No entry costs for modes/worlds**; entry costs exist only inside wagered
  tournaments (l2-rules-as-data.md:587, owner ruling 4, 2026-09-06; deathmatch
  go-live ruling repeats it).
- Rake goes only to creators (l2-rules-as-data.md ruling addendum 2026-09-27).

Consequences for this world:
1. **No BYTES faucet from food.** Food never converts to BYTES. The world
   mints nothing. (If a season prize exists, it is a funded pot, the
   CommunityLoops shape — measured receipt in, bounded slice out.)
2. **Ruling 4 conflicts with any deployment fee.** A protocol faction world
   that is free to enter has NO fee-based sybil gate. Options: (a) free, gated
   by certification + per-wallet unit caps only; (b) a small USDC deploy fee
   to Treasury (overrides ruling 4 for this world type); (c) a community
   world type with a CDT/BYTES deploy fee into a season pot (the IG /
   CommunityLoops pattern). **OWNER DECISION D1.**
3. **Crank bounty funding** (§2.3) needs SOME pool. Under D1(a) it can only
   come from Treasury yield or be absent. D4 depends on D1.

### 3.4 Anti-sybil

- **Units are certified frozen clones.** A FARMER slot requires a W6-certified
  lineage; a GUARD slot a deathmatch-certified one. Certification costs real
  training races + the 1 USDC bud fee (DEV-NOTES.md:320) — the existing gate.
- **Per-wallet and per-faction unit caps** (e.g. <= 3 units per wallet per
  epoch, <= 8 per faction). Sybil wallets must each own certified lineages.
- **Food is non-transferable and faction-scoped**, so a sybil farm cannot
  funnel food; leaving a faction forfeits your contribution (no exit
  liquidity to farm).
- **Region entrant selection is deterministic**: when > 8 units order into a
  region, admit by (claim holder first, then seeded lottery over factions,
  one slot per faction before any second slot). Spamming units buys lottery
  tickets, not guaranteed seats. (ASSUMED policy; tunable.)
- Residual: a whale with many certified lineages can field more units. That
  is skill-bought (training), not coin-bought — acceptable by the game's
  thesis, and capped per faction.

### 3.5 Avoiding pay-to-win

Nothing sold for money affects an epoch race: no buyable food, no buyable
HP, no stat upgrades (PocketGP's focus chip lowers eps, PocketGP.sol
`_raceEpsPct` — **it must NOT apply to world units**; world nerves come only
from world food). The only paid inputs are the ones every mode already has
(hatch/bud fees). Wagers on world epochs are **out of scope**: the L2
Minecraft audit lists in-world economies as an ANTI-GOAL precisely as a grief
surface in wagered races (l2-rules-as-data.md:206). Keep the world unwagered.

---

## 4. Factions

### 4.1 On-chain vs social

| Thing | On-chain (enforced) | Social (off-chain / emergent) |
|---|---|---|
| Membership | faction id -> member set; founder; join/leave with a cooldown (>= 1 epoch) | recruiting, reputation |
| Units | each unit = (owner wallet, faction, cloneId, role, region order) | which pets to breed |
| Claims | region -> holder faction; claim rule below | borders, "spheres" |
| Treasury | food/material ledgers; spend orders need a founder/officer | who gets rations |
| Alliances | a mutual `ally(a,b)` flag used ONLY for entrant selection (allies do not take each other's seats) and scoring (allied units' events are not "raids") | treaties, betrayals |
| Friendly fire | whatever the engine does (see G1) | — |
| Raids | a RAID-stance unit in a region claimed by a non-ally; its harvests there score for its own faction | declaring war |

Deliberate minimalism: diplomacy is social; the chain enforces only what the
race and the ledgers need. No voting, no taxes, no on-chain treaties in v1.

### 4.2 Claims, raids, defense (the rules)

- **Claim:** a faction holds a region if it had the highest EV_HARVEST tally
  there in the last committed epoch AND paid that epoch's upkeep in food.
  (Farming = holding. Guards defend by killing/zoning raiders so they cannot
  harvest.)
- **Contest:** under ELIMINATION-capable rules, a unit knocked out (dmOut)
  stops scoring for the rest of the epoch — its harvests stop. That is how
  battles matter without a new win condition: the world scores on per-car
  tallies read back after finishRace, not on the engine's rank order.
- **Raid:** harvests by a non-holder in a claimed region are stolen yield —
  credited to the raider's faction ledger (they were on the holder's plots).
- **Defense:** the holder's advantage is the persistent overlay: its plots
  are pre-tended/ripening (requires option B, §2.2), and phase-3 fortifications
  shape the geometry its own guards were trained on (the mirror-training loop
  cuts both ways: attackers can train on the same public track).
- **Decay:** an unpaid-upkeep region reverts to unclaimed next epoch.

### 4.3 Engine gap G1: there are no teams (CODE)

- `PAYEE_TEAM` pays "EVERY car in the race" (QRaceEngine.sol:484-487); in a
  mixed-faction region that pays enemies for your harvests.
- `winTeamSum` is stored but "Team-sum is a scoring interpretation over these
  per-car counts; a first-class teams[] split is the reserved CAR/ENTITY
  PARAMS table, out of 2b scope" (QRaceRunner.sol:98-102).
- The dm cone targets any live car (`if (j == shooter) continue;` then the
  first car on the cell, QRulesV1.sol:543-551) — allies shoot allies.

Mitigations:
- v1 (no engine change): **ACTOR payee only** (already the owner default,
  #47 ruling) and the world contract does faction attribution itself from
  per-car tallies. Friendly fire stays ON and is a feature of mixed regions
  (and a reason regions are small).
- v2 (rules module): a `team` byte per car in the image (the reserved
  CAR/ENTITY PARAMS `teams[]` row, l2-rules-as-data.md "The four tables" item
  4); cone skips same-team cars; an ALLY/ENEMY distinction in the sense
  encoder (§5). Needs a new runner input or a module-side lookup of carId ->
  team from the world store (module STATICCALL, like §2.2 B).

---

## 5. Brains

### 5.1 What a unit needs to sense and do

| Need | Existing substrate | New? |
|---|---|---|
| Find/tend/harvest plots | PLOT on the route-flag alphabet, "PLOT = flag 7, zero new channels" (l2-rules-as-data.md ruling 1 note) | no |
| Carry stolen crop home | CARRY holding bit (first internal-state sense, verb-frontier.md CARRY v1) | no |
| Shoot enemies | move+FIRE cols 4..7, cone auto-aim (QBrainLib.sol kind 3/4) | no |
| Take cover / flank | hurdles block fire + JUMP (deathmatch.md "What already exists") | no |
| See rivals | D12 opponent flag 5 (scuffle-and-state-expansion.md §2) | no |
| Tell ally from enemy | reserved "teammate-adjacent (1)" Tier-C channel (verb-frontier.md sense-bus sketch) | YES (1 ch) |
| Know own territory / home plots | none | YES (1-2 ch, or bind to the flag alphabet like PLOT) |
| Retreat when low HP | internal meter channel (reserved, 1 ch) | YES (1 ch) |
| Dig | JUMP on DIGGABLE (burrow = JUMP's certified shape) | tile row only |

**No new action columns are needed.** RETREAT, DEFEND and PATROL are
policies over MOVE, not verbs — the verb-frontier "free verb" argument
(verb-frontier.md "The free-verb discovery"). Kinds 3/4 (OUT 9/10) cover the
world. That preserves the ~3-6 remaining head slots (verb-frontier.md "THE
CEILING") for verbs a later world genuinely needs. New sense channels: ~3-4
of the 16 Tier-C columns (56-71), all already inside the ~10 "spoken for"
reservations — **zero of the last ~6 unreserved channels.**

### 5.2 The random-weight trap for new senses (CODE + ASSUMED)

`initModel` initializes EVERY W1 row, including currently-inactive columns,
to random [-8,7] (QBrainLib.sol:164-181); inactive columns are never trained.
So lighting a new column under an already-certified brain injects untrained
random weights into its hidden layer (ASSUMED harm; not measured). Rules:
1. Prefer binding new affordances to EXISTING channels (the PLOT/flag-7 trick,
   X-AFF showed affordance-shaped reuse is byte-identical, l2-rules-as-data.md
   "MEASURED X-AFF").
2. Where a new channel is unavoidable, units enter as **BUDS that train a
   youth arc with the sense on** (the branch = fresh youth, evolution-tree.md
   "Why raising a branch works"), never by switching the sense on for an
   existing pet. Plasticity law #19: post-certification training destroys,
   so there is no "retrain the adult" path anyway.

### 5.3 Mapping onto rules modules (rules-modules.md)

- The world pins a rules version in its ModeSpec (`rulesVersion`,
  WorldRegistry.sol ModeSpec; rules-modules.md §7.1). MVP: **v1** (no new
  senses, no teams, ACTOR payee). Full: **v2 `QRulesFactions`** (teams, ally/
  enemy sense, territory sense, seeded overlay, combined harvest + HP).
- **Buds-only writes protect every existing pet.** A v2 world binds only fresh
  buds/clones (`bindRules`, QRaceEngine.sol:755; `isFresh`, BrainStore.sol:243);
  the write gate means a v2 race never writes a v1 pet
  (`test_other_version_never_writes_a_v1_pet`). World epochs are non-training,
  so they write nothing except the duel overlay — and only for bound ids.
- **Training for a v2 faction role happens in v2 curriculum worlds**
  (CommunityCampaign pins the world's version for bud/train/trial,
  rules-modules.md §7.1). Resumable races refuse training, so the world
  itself can never be a training venue — which is the right shape.
- A v2 learner is only needed if v2 changes the reward model or image layout
  (`setLearner`, BrainStore.sol:169; rules-modules.md §4a). If v2 only adds
  senses + team masking on the v1 image layout, the linked BrainLearner may
  suffice (ASSUMED; verify in the v2 build — the learner reads v1 reward rows,
  rules-modules.md §4a item 2).
- Promotion: if a later phase does add a verb (e.g. SWAP or BLOCK), the path
  is `registerKind` + `setKindOps` + `promoteHeads` (BrainStore.sol:158, :178,
  :335) — trunk and existing columns byte-exact, new column 0.

### 5.4 Role curricula (what players build)

| Role | Curriculum shape | Measured basis |
|---|---|---|
| FARMER | W6 rungs -> faction farm rungs with plots on the route (content law: "crops must sit on the route", coop-farming.md #41) | W6 bar 20, intended per-bud means 26-40 (coop-farming.md v2 table) |
| FARMER-under-fire | farm rungs with a SCRIPTED harasser ghost (kind 255, rules-modules.md §6) crossing the field | UNMEASURED — gate P1-B |
| GUARD | dm pen (box 5-7) -> crate-baited arena -> chokepoint rung | fire-at-CAR is the gate (deathmatch.md Verdict; M-DM1b) |
| RAIDER | CTF/carry rungs (EV_DELIVER) with guards as scripted ghosts | CARRY v1 closes the pickup->deliver loop |

The SCRIPTED kind is the key tool: it gives curriculum authors a
reproducible adversary without the D12 "mutual adaptation" trap (sparring
partners learn EACH OTHER, §3b).

---

## 6. What exists vs what is missing

| Piece | Status | Where |
|---|---|---|
| Plots + harvest + EVENT_COUNT | EXISTS | QRaceBase.sol P_* / EV_HARVEST; coop-farming.md |
| DM HP, car-target cone, elimination, dodge | EXISTS | deathmatch.md; QRulesV1.sol coneTargetDm |
| RAM, CARRY, DRAFT | EXISTS | verb-frontier.md MEASURED sections |
| Per-car tally readouts | EXISTS | QRaceEngine.sol:909-955 |
| Resumable chunked races | EXISTS (non-training) | QRaceEngine.sol:790-825; test/ResumableRace.t.sol |
| Permissionless rules modules + world pin | EXISTS | QRaceEngine.sol:731; WorldRegistry ModeSpec.rulesVersion |
| Frozen clones, buds, bind-while-fresh | EXISTS | CampaignLib.sol:84-100; BrainStore.isFresh |
| SCRIPTED adversaries | EXISTS | rules-modules.md §6 |
| Reserved tile classes (inert) | EXISTS | TileTable reserved 0x50-0xC0 |
| Fee pots (CDT/BYTES, no mint) | EXISTS | CommunityLoops.sol; InvertedGhost.sol |
| **FactionWorld contract** (map, epochs, orders, ledgers, claims, factions) | MISSING | new, engine caller |
| **WorldStateStore** (per-region overlay) | MISSING | new |
| **Final-overlay readout** after finishRace | MISSING | runner/engine edit (G2) |
| **Cranker bounty** | MISSING | FactionWorld (D4) |
| **teams[] / friendly-fire mask / ally sense** | MISSING | v2 module (G1) |
| **Harvest + HP in one ModeSpec** | FORBIDDEN by registry: non-ELIMINATION modes must have carHp 0 (WorldRegistry.sol:651-660) | registry extension or FactionWorld builds RaceCfg directly (G3) |
| DIGGABLE / HAZARD / BURNING engine rows | MISSING (inert-degrade) | v2 module |
| Region entrant admission policy | MISSING | FactionWorld |

G3 detail (CODE): the engine's `buildMode` sets `m.carHp = cfg.dmHp` and
`entityFireRow = dm` independently of `winCond == EVENT_COUNT`
(QRaceRunner.sol:38-51), so a RaceCfg with both harvest and HP is
expressible at the engine; only the registry validator rejects it. Whether
the v1 rules behave sensibly with both armed is UNMEASURED. The FactionWorld
can build its RaceCfg directly (it is an engine caller, like WagerEscrow)
rather than via a registry ModeSpec — but then it bypasses registry
validation and must carry its own bounds.

---

## 7. Phased plan (each phase has a falsifiable gate, stated BEFORE running)

Every gate below is a *Sim harness (FOUNDRY_PROFILE=sims), rotating seeds,
the #32 grind protocol where a bar is set. Numbers in the gates are the
pass/fail lines; if a gate fails, the phase stops and the memo records the
retirement (membrane-research-methodology: retirement is a result).

### Phase 0 — measurements only, no contracts (sims)

- **G-GAS:** 8 frozen NN units, 100 ticks, on candidate region sizes 255 /
  576 / 1024 cells, rules v1, plots + dm armed. PASS iff the largest 20-tick
  chunk <= 15M and the one-shot <= 60M at 576 cells. Sets the max region size.
- **G-COMBO (G3):** the engine's harvest + dmHp combination on v1. PASS iff
  the replay is deterministic across chunk sizes 1/7/all (ResumableRace
  referee) AND knocked-out cars stop harvesting (tally frozen at dmOut).
- **G-STRANGER (the science gate):** GUARD buds (dm-certified) vs RAIDER buds
  trained against SCRIPTED guards, then matched against NEVER-MET learned
  opponents. PASS iff raider harvests under a stranger guard are >= 50% of
  harvests under the scripted guard it trained against, over >= 8 buds x 40
  seeds. FAIL means D12's generalization failure (§3b) extends to combat and
  the world must use SCRIPTED/ghost defenders only (see Risks R1).

### Phase 1 — MVP: "Four Fields" (v1 rules, no engine edits)

Scope: FactionWorld with 4 regions (GOOWEAVE-scale, <= 255 cells), 4 units per
region (2 factions x 2, one tx per epoch, no chunking: ~13M per the heat
number), daily epochs, ACTOR payee, food ledger, upkeep, claims, orders,
permissionless crank. Region state via option A (track-per-epoch) only if
topology must change; otherwise stateless plots (reset each epoch) — the
persistence in MVP is the LEDGER and the CLAIM, not the map.

- **P1-A (farmer sustains under raid):** a W6-certified FARMER alone in its
  region vs one learned RAIDER. PASS iff the farmer's mean harvests/epoch
  >= 60% of its no-raider baseline over 40 seeded epochs AND the raider's
  mean >= 1 (both roles matter). If the farmer is unaffected (>= 95%), raids
  are cosmetic -> redesign region geometry; if < 30%, farming is unviable.
- **P1-B (farmer-under-fire curriculum pays):** buds trained with the SCRIPTED
  harasser curriculum vs plain W6 buds, same raider. PASS iff the
  harasser-trained arm's per-bud mean harvests beat the plain arm by >= 20%
  (the teacher thesis: a curriculum choice must be worth making).
- **P1-C (guards matter):** holder fields FARMER + GUARD vs FARMER + FARMER
  against 2 raiders. PASS iff the guard arm holds the claim (>= highest tally)
  in >= 60% of epochs and the double-farmer arm in <= 40%. If double-farmer
  wins, combat is irrelevant and the world is just farming.
- **P1-D (economy closes):** a 30-epoch agent sim of 4 factions with the
  proposed upkeep. PASS iff food supply is neither monotone-exploding (no
  faction's stock > 10x upkeep by epoch 30) nor extinct (every active faction
  can pay upkeep in >= 70% of epochs).

### Phase 2 — persistence + teams (v2 rules module `QRulesFactions`)

Scope: option B seeded overlays + final-overlay readout (G2), team byte +
friendly-fire mask + ally/enemy sense (G1), 8-unit regions, chunked cranking
with bounty (D4), 16 regions.

- **P2-A (byte-exact safety):** v1 worlds and pets byte-identical with v2
  registered (DemoParity 8/8; RulesModules + RulesPinning suites green);
  overlay seed -> race -> readout -> seed round-trips bit-identical across
  chunk sizes 1/7/20/all.
- **P2-B (persistence matters):** a holder whose plots carry over tended/ripe
  state vs one starting untended. PASS iff the carry-over holder's harvests
  per epoch exceed the reset holder's by >= 25% (otherwise persistence is
  cost without gameplay — cut it and keep ledgers only).
- **P2-C (ally sense teaches coordination):** mixed 4v4 with team masking,
  buds trained with the ally channel on vs off. PASS iff friendly-fire hits
  drop >= 50% and team harvests rise, over >= 5 buds per arm.
- **P2-D (gas):** 16-region epoch sum <= the G-GAS budget x 16 x 1.1.

### Phase 3 — materials + fortification

Scope: DIGGABLE burrow event -> MATERIAL; fortify orders place WALL/HURDLE in
the overlay on held cells (movement-blocking from overlay = v2 module).

- **P3-A:** a DIGGER bud certifies on a DIGGABLE world (bar set by the
  blind/intended window protocol, coop-farming.md v2 method).
- **P3-B (fortification is real):** a hurdle-fortified choke reduces raider
  harvests by >= 30% vs the unfortified map against raiders trained on the
  UNFORTIFIED copy, and by <= 15% against raiders mirror-trained on the
  fortified copy (the counterplay loop exists — fortifying is not a win
  button).

### Phase 4 — hazards, fire, seasons

Scope: HAZARD shove-into-hazard (which also unblocks RAM line-denial,
verb-frontier.md "RAM x DM" laws), FLAMMABLE/BURNING plot destruction by
FIRE, season resets + funded season pot (D1-dependent).

- **P4-A:** re-measure RAM line-denial with HAZARD per verb-frontier.md's own
  gate; adopt only if it moves claims (P1-C metric) by >= 10pp.
- **P4-B:** a season of >= 30 epochs on testnet with >= 4 real factions:
  PASS iff no single faction holds > 60% of regions for > 50% of the season
  (the map does not snowball).

---

## 8. Risks and open questions

### Risks

- **R1 Stranger combat does not transfer.** D12: sparring skill vs never-met
  opponents 53.9% (< sense-off 65.7%) (scuffle-and-state-expansion.md §3b).
  If G-STRANGER fails, learned-vs-learned combat is noise and factions reduce
  to "who bred better farmers". Fallback: defenders are posted SCRIPTED/BRAIN
  ghosts (the InvertedGhost GhostSpec idiom) and raiders train against them —
  a PvE-shaped defense with PvP-shaped offense.
- **R2 Fire-at-car is rare.** Bare-car hits are scarce without an engagement
  curriculum (deathmatch.md Verdict); the #45 duel is a fire-trade staredown,
  and contact verbs are no-ops against a ranged win condition
  (verb-frontier.md :508-518). Battles may be boring in open fields —
  geometry (chokepoints, plots on the line of fire) must force engagement.
- **R3 Snowballing.** Held regions yield food, food pays upkeep, upkeep keeps
  claims. Counter: upkeep scales with regions held; raids steal yield;
  seasons reset (P4-B measures it).
- **R4 Gas/liveness.** 64 regions ~2-3.6B gas per epoch (§2.4). Without a
  bounty nobody cranks. Epoch cadence + region count must be chosen from
  G-GAS, not from ambition.
- **R5 Team credit free-riding.** #47: on open non-blocking geometry team
  credit collapses to free-riders. Keep ACTOR payee; attribute to factions in
  the world contract.
- **R6 Random-weight injection** when a new sense column lights (§5.2).
- **R7 Economy creep.** Every "let food buy X" request pulls toward the
  in-world economy the L2 audit calls an ANTI-GOAL (l2-rules-as-data.md:206).
  Food buys only upkeep, rations, plantings, fortifications. Never tokens.
- **R8 Grief/collusion.** Alt-factions can "lose" to feed a main (throwing
  epochs). Non-transferable food + per-region one-slot-per-faction-first
  admission limit it; it is not eliminated.
- **R9 Mirror-training asymmetry.** Region tracks are public, so attackers
  can always train on the defender's terrain. That is intended (teacher
  thesis) but means the defender's only edge is persistence + fortification
  — P2-B / P3-B must show that edge is real.

### OWNER DECISIONS

- **D1 — Entry cost vs ruling 4.** Ruling 4 (2026-09-06): no entry costs for
  modes/worlds. A faction world with deploy fees overrides it. Options: (a)
  free, certification + unit caps as the only sybil gate; (b) USDC deploy fee
  -> Treasury (protocol world); (c) community world type with CDT/BYTES
  deploy fee -> season pot (CommunityLoops shape, never mints). *Recommend (a)
  for MVP, (c) if creators may host faction worlds.*
- **D2 — Does world food feed PocketGP hunger?** Cross-feeding bypasses the
  BYTES snack sink (PocketGP.sol:483-487). *Recommend no: world-local nerves
  only.*
- **D3 — Protocol-run or creator-registrable world type?** A registrable type
  puts creator rake / owner-fee questions back on the table (rake only to
  creators, 2026-09-27; IG ownerFeeBps uncapped). *Recommend protocol-run MVP
  with one map; open the type after P1 passes.*
- **D4 — Crank bounty source.** None exists in src/. Treasury yield, a world
  fee pool (needs D1 b/c), or no bounty (players who care crank). *Recommend a
  small per-chunk bounty from whatever pool D1 creates; void epochs otherwise.*
- **D5 — Epoch cadence.** Daily (aligns with dailies, cheapest) vs hourly
  (livelier, 24x gas). *Recommend daily.*
- **D6 — Friendly fire in v1.** Engine has no teams (G1). Accept friendly fire
  in MVP (mixed regions small, factions separated by admission), or delay
  combat until v2 teams. *Recommend accept; it is honest to the engine.*
- **D7 — Wagering world epochs.** *Recommend never* (L2 anti-goal, R7).
- **D8 — Engine edits.** G2 (final-overlay readout) is a runner/engine edit,
  not a permissionless module. Approve the edit lane before Phase 2.
- **D9 — Registry extension for harvest + HP (G3)**, or let FactionWorld
  build RaceCfg directly with its own bounds. *Recommend the latter until a
  second consumer wants the combo.*

### Open questions (research, no owner input needed)

1. Does a unit's reliability under raid pressure (P1-A) correlate with its
   W6 Trial score? If yes, certification is a sufficient admission filter.
2. Is there a stable mixed strategy (farmer:guard ratio) per region
   geometry? If P1-C shows one, geometry is the design surface for balance.
3. Can division of labor emerge WITHIN a faction's units in one region under
   ACTOR credit on blocking geometry (#41 conditions)? Nice-to-have, not
   load-bearing.
4. Is the linked v1 BrainLearner sufficient for v2 curriculum training if v2
   only adds senses + team masking (§5.3)?
5. addTrack + BFS gas for a 255- and 1024-cell region (option A cost).

---

## 9. References (read for this memo)

README.md (architecture; "Game-design notes"; :485 care rule) ·
research/coop-farming.md (#41, #47, W6 bar v2, :137-140 no free venue) ·
research/deathmatch.md (Verdict; #45 config; go-live ruling) ·
research/l2-rules-as-data.md (verb model; four tables; Minecraft audit :192-222;
owner rulings :568-600; inert-degrade reserved classes) ·
research/rules-modules.md (§2-§4a, §6 SCRIPTED, §7 resumable races, §7.1
pinning) · research/verb-frontier.md (budget, free verbs, Tier 1/2, sense-bus
sketch, RAM x DM laws) · research/scuffle-and-state-expansion.md (§2 D12,
§3b stranger failure) · research/evolution-tree.md · research/training-levers.md ·
research/economy-inputs-design.md (stake sense DEFERRED) ·
research/inverted-ghost.md (§4 pot, §9 dailies, no-mint rule) ·
research/DEV-NOTES.md (2026-09-27 rulings; gas numbers) ·
research/OPEN-QUESTIONS.md (rulings #7-#11) ·
src/QRaceEngine.sol, src/QRaceRunner.sol, src/QRaceBase.sol, src/QRulesV1.sol,
src/QBrainLib.sol, src/BrainStore.sol, src/WorldRegistry.sol,
src/CampaignLib.sol, src/CommunityCampaign.sol, src/CommunityLoops.sol,
src/PocketGP.sol, src/TrackManager.sol, src/Bytes.sol, src/Treasury.sol.
