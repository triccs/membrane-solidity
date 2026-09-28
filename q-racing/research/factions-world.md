# Factions World — a persistent team-battle world (design memo v2, 2026-09-28)

Owner idea (2026-09-28): "a separate multiplayer world as a substrate for
factions etc, where farming gets you food and people battle etc, like
Minecraft factions/skyblock."

v2 (same day) folds in the owner's answers to v1's D1-D9 and the direction
that factions are a GENERAL primitive. The primitive — create/join/roles,
and the map of where team play plugs into existing loops — now lives in
**research/factions.md**. This memo is the battle world, ONE consumer of it.

Why this world exists: co-op farming is approved (OPEN-QUESTIONS.md ruling
#10) and built as a mode (PLOT 0xD0, EV_HARVEST, EVENT_COUNT), but "A FREE
co-op race venue does not exist yet" (coop-farming.md:137-140).

**Status: DESIGN ONLY. Nothing here is built or measured.** Tags: MEASURED
(finding/test), CODE (file:line as of 2026-09-28 — another lane is editing
contracts; re-grep before quoting), ASSUMED (reasoned; each needs a gate).

---

## 0. TL;DR

- **Map of regions.** Each region = a TrackManager track (<= 8 pets, engine
  cap) + a persistent tile-state overlay (plots, dug cells) + a claim. One
  epoch of one region = one resumable, non-training race of frozen clones.
- **Pets act; players teach and command.** Players certify specialists in
  campaign/community worlds and issue standing deployment orders. Deployment
  costs gas only (D1).
- **Food** is a non-transferable per-faction ledger earned only from harvest
  events. It pays upkeep and rations, and — if PocketGP hunger survives —
  feeds pets (D2, both branches in §3.2). Never tokens, never bought.
- **Prize-less.** No crank bounty, no pot, no wagers (D4, D7). Cranking is
  done by participants who want their region to advance; nothing is locked.
- **Role pipeline is only 1/3 honest today:** FARMER has a registered world
  (W6). RAIDER is partly covered (plot raiding = farming; hauling ≈ W5
  Delivery with caveats). **GUARD has NO certification path** — no deathmatch
  world is registered. A guard/arena world must be registered first (§1.3).
- **Engine work approved (design):** final tile-state readout (D8), registry
  harvest + HP (D9). Still needed: teams[] / friendly-fire mask in a v2
  module (G1) — friendly fire stays ON in v1 (D6).
- **Science risk:** combat vs strangers may not transfer (D12 stranger result
  53.9% < sense-off 65.7%, scuffle-and-state-expansion.md §3b). Gated in
  Phase 0.

---

## 1. Core loop, fantasy, and roles

### 1.1 Fantasy

A shared, persistent map of small regions — fields, granaries, chokepoints.
Your faction's pets live there: farmers shuttle between plots, guards hold
chokepoints behind hurdle cover, raiders slip in to harvest an enemy's ripe
field. You never touch the stick. You control WHO is there, what they were
TAUGHT, and where you SEND them. When a raid fails you don't click harder —
you build a curriculum that beats that fort (its track is public), certify a
bud on it, and redeploy. The map is the exam; your breeding program is the
answer — the "players are teachers" thesis (evolution-tree.md "INVERTED
GHOST"; training-levers.md principle 1), now played as a team.

### 1.2 What players DO

| Action | When | Reuses |
|---|---|---|
| Certify specialists (bud, train, trial) | any time, off-world | WorldCampaign / CommunityCampaign |
| Mirror-train on an enemy region (tracks are public) | any time | Workshop publish + registerEntryWorld |
| Deploy a frozen clone into the faction's roster | any time (takes effect at next epoch lock) | CampaignLib.cloneFrozen (CampaignLib.sol:92) |
| Set STANDING orders: unit -> region, stance FARM / HOLD / RAID | any time; persist across epochs | new |
| Spend food: upkeep, rations, planting (later: fortify) | any time | new |
| Crank a region (or a batch) | whenever the region is crankable | WagerEscrow.crankTournament shape |
| Divide labor in the faction: who breeds farmers, who teaches guards | social | Factions roles (factions.md) |

Stance is not steering: it selects the region and how the WORLD scores the
unit's events. The pet plays its frozen policy.

### 1.3 Role pipeline — honest status (fact-checked 2026-09-28)

Registered campaign worlds (script/RegisterWorlds.s.sol): W1 Movement, W2
Venturi, W3 Jumping, W4 Shooting (fires at CRATES, not cars), W5 Delivery
(CARRY), W6 Farm. **There is no deathmatch world.**

| Role | Certified by | Fit | Needs a new world? |
|---|---|---|---|
| FARMER | **W6 Farm** (bar 20, coop-farming.md "Trial bar v2") | GOOD — the world's core harvest loop is exactly W6's verb | no |
| RAIDER (plot raid) | **W6 Farm** — raiding a claimed field is harvesting someone else's plots; the verb is identical | GOOD for the verb; untested under guard pressure | no (a raid-curriculum ENTRY world is recommended, §5.4) |
| RAIDER (haul) | **W5 Delivery** — pickup on PICKUP_ITEM 0x90, drop on BELT 0xA0 deposit (w5-delivery-world.md §b) | PARTIAL — see caveats below | a raid entry world under W5 |
| GUARD | **none registered.** W4 certifies crate-fire; fire-at-CAR needs its own engagement curriculum (deathmatch.md Verdict; the M-DM1b TARGET bootcamp cleared the 50% propensity bar in sims, deathmatch.md:194-209) | NO PATH TODAY | **YES — "W7 Arena"** |
| DIGGER (phase 3) | none; DIGGABLE 0xB0 has no engine row | NO PATH | yes, after the DIGGABLE row |

W5-as-raider caveats (CODE / w5-delivery-world.md):
1. Harvest does not create an ITEM — it emits EV_HARVEST. For hauling to mean
   stealing, stored food must be MATERIALIZED as item tiles: a region's
   GRANARY cells render the holder's food stock as PICKUP_ITEM overlay; a
   raider picking one up and delivering to its own deposit moves one food.
   That is new overlay semantics (v2 module), not v1.
2. Items do not respawn in v1 ("item consumed (v1 = no respawn)",
   QRulesV1.sol:1196) — fine for a granary (it IS a finite stock).
3. CARRY v1 is TABULAR-only: NN brains are blind to their holding bit (NN
   carry sense DEFERRED, w5-delivery-world.md §e). Haulers are tabular pets.
4. Carry worlds ship `opponentSense` OFF; the NN carry column would alias the
   Tier-C opponent column (w5-delivery-world.md §e HAZARD). A W5-certified
   hauler has never seen an opponent; contested hauling is untested.
Verdict: W5 gives the haul VERB; contested stealing needs a raid curriculum
and the granary mechanic. Plot raiding (W6) is the MVP raid.

**W7 Arena (guard world) — what registering it takes.** Deathmatch semantics
are settled: nearest-car auto-aim (coneTargetDm, QRulesV1.sol:531-551);
target choice is addable later as an action head via rules modules
(`registerKind` + `promoteHeads`, rules-modules.md §4). The registry already
accepts ELIMINATION specs (`WorldRegistry` validate, carHp 1..128). Missing:
(a) authored rungs = the M-DM1b TARGET bootcamp -> #45 duel pen (box 5-7,
hp 40-64, fairness ON, dodge OFF) -> a chokepoint rung; (b) a MEASURED Trial
bar by the #32 blind/intended window protocol (the W5/W6 method); (c) a
decision whether W7 roots from W4 (shooters branch in) — recommended.

---

## 2. Persistent world state on-chain

### 2.1 Why persistence breaks the race-scoped model (CODE)

- Race state is memory-only; overlays are "Fresh per runRace call" and "the
  storage tile grid is NEVER mutated" (QRaceEngine.sol:655, :677, :694).
- Tracks are immutable after `addTrack` (TrackManager.sol:101, :109); <= 4096
  cells (:77).
- LastRace readouts are per-car tallies only (QRaceEngine.sol:909-955).
- <= 100 ticks (QRaceBase.sol:34); <= 8 cars (QRaceRunner.sol:385).

Precedent that fits: the DUEL OVERLAY — loaded from BrainStore on first use,
mutated in-race, committed after the race (rules-modules.md §2). The world
overlay is the same shape keyed by (world, region).

### 2.2 Design (D8 approved: engine tile-state readout)

- **Seed:** a v2 rules module, at tick 0, STATICCALL-reads the region's
  overlay from a `WorldStateStore` (modules may read any contract,
  rules-modules.md §3) and initializes its class overlays in-image. The
  runner already checkpoints class overlays between chunks (QRaceCkpt,
  rules-modules.md §7 item 4).
- **Readout (D8):** `getLastRaceOverlay(caller)` — the final plot-state /
  item / dug overlays of the caller's last race, one SSTORE2 blob (<= 4096
  B). A runner/engine edit (not a permissionless module), owner-approved.
- **Commit:** the world contract writes the blob back to WorldStateStore.
- Rejected: track-per-epoch (plot sub-states are not tile-expressible;
  addTrack+BFS every epoch unmeasured); optimistic state roots (the fraud
  proof is a whole race; pointless while races fit in chunks).

### 2.3 Harvest + HP in one spec (D9 approved)

CODE: the engine already arms both (`buildMode` sets `m.carHp = cfg.dmHp`
independent of EVENT_COUNT, QRaceRunner.sol:38-51); only the registry rejects
carHp outside ELIMINATION (WorldRegistry.sol:651-660). D9 design: allow
`carHp > 0` with `winCondition == EVENT_COUNT` (knocked-out cars stop
scoring; rank by tally). Gated by G-COMBO (§6) before the validator relaxes.

### 2.4 Epochs, pacing, cranking — prize-less (D4, D5)

```
region r:  [standing orders] --lock(e)--> snapshot roster, seed = f(world, r, e)
           --crank*--> beginRaceRules -> stepRace(<=20)* -> finishRace
           --> tallies -> food ledgers; readout -> WorldStateStore; claim update
           --> region crankable again after MIN_EPOCH_INTERVAL (D-W1)
```

- **Resumable races exist and fit** (QRaceEngine.sol:790-825; bit-identical
  at any chunk size, test/ResumableRace.t.sol incl. a plot EVENT_COUNT field).
  Non-training only and brains frozen while open — deployed units are frozen
  clones, so both hold by construction.
- **Only the beginning caller may step/finish**, so the world contract is the
  engine caller and exposes permissionless `crank(region, maxTicks)` and
  `crankMany(regions[], maxTicks)` (batching amortizes the tx overhead;
  chunking keeps each tx <= ~11M).
- **Who cranks with no bounty (D4):** the parties who want the region to move
  — a raider with units parked there (its harvests only count when cranked),
  a challenger that out-tallied the holder, a farmer whose rations are due.
  Note: WagerEscrow now carries an in-flight per-match cranker tip
  (`tipBps`, WagerEscrow.sol:150-160, :557) — pot-funded, so irrelevant to a
  prize-less world; do not port it.
- **Griefing by NOT cranking:** the holder benefits from a frozen region. Fix:
  **claims decay by wall-clock, not by epochs** — a claim lapses if the
  region has not completed an epoch within CLAIM_TTL (e.g. 3 x
  MIN_EPOCH_INTERVAL). Anyone can crank; stalling a region only costs the
  staller its claim. Nothing is locked (no money), so a dead region is inert.
- **Seed** = pure f(world, region, epoch) (the dailies idiom, inverted-ghost.md
  §9): the cranker cannot grind outcomes, and WHO cranks cannot change them.
- **Pacing / fairness of "as often as cranked" (D5):**
  - Risk: an always-online faction cranks constantly; orders take effect only
    at lock, so the faction online at 3am reacts to a raid while the
    defender sleeps (timezone asymmetry).
  - Mitigations: (1) **standing orders** — every unit plays every epoch
    whether its owner is online or not; being offline never removes you from
    the board; (2) **per-region MIN_EPOCH_INTERVAL** (proposed 1 h) so a
    region runs at most 24 epochs/day and redeployment has a reaction window;
    (3) **order latency**: an order placed during epoch e applies at lock
    e+2, so a crank-and-redeploy combo cannot hit a region twice before the
    other side can respond. (D-W1: the owner said "as often as cranked"; the
    interval is flagged, not assumed.)
- **Liveness:** a region stuck mid-race (begun, not finished) can be finished
  by anyone later — the checkpoint is stable and outcome is crank-independent.

### 2.5 Gas budget (real numbers)

MEASURED: 8-NN-car GOOWEAVE (17x15 = 255 cells), 100 ticks: **31.9M one-shot**;
20-tick chunks -> 5 steps, largest **11.2M**; ~3M fixed per step
(rules-modules.md §7 item 4). 8-car venues 30.2/34.7/19.4M; 4-NN-car heats
13.1/13.5/8.5M (DEV-NOTES.md "Chunked tournament settlement"). Worst cold
4-car on 4096 cells < 24M at 100 ticks (QRaceBase.sol:26-33). v>=2 modules
capped at 30M per STATICCALL (QRaceRunner.sol:671).

DERIVED: ~40k gas per NN car-tick (31.9M / 800, upper bound incl. setup;
heats give ~33k). One 8-unit region epoch ~32M; chunked total <= 5 x 11.2M =
56M (sum unreported — measure). Max 8 units per region per epoch.

| Regions | Units/epoch | Gas per full-map epoch |
|---:|---:|---|
| 4 x 4-unit (MVP) | 16 | ~52M (4 x 13M heat) |
| 16 x 8-unit | 128 | 0.5B .. 0.9B |
| 64 x 8-unit | 512 | 2.0B .. 3.6B |

With D4 (no bounty) and D1 (gas only), every epoch is paid by a player
cranker: a 4-unit region epoch (~13M, one tx) is the realistic unit of
voluntary cranking. **Big maps are affordable only because each region is
cranked independently by those who care about it** — dead regions cost
nothing. MIN_EPOCH_INTERVAL bounds the maximum spend per region per day.
8-car regions larger than ~255 cells are UNMEASURED (G-GAS).

---

## 3. Resources and economy

### 3.1 Resources

| Resource | Faucet (events only) | Sinks | Form |
|---|---|---|---|
| FOOD | EV_HARVEST tallies of a faction's units (CampaignLib.eventTally, CampaignLib.sol:216) | region upkeep; unit rations; planting; pet feeding (branch H) | per-faction ledger, non-transferable |
| MATERIAL (phase 3) | DIGGABLE burrow (JUMP on 0xB0, l2-rules-as-data.md verb model) | fortify orders (overlay WALL/HURDLE on held cells) | per-faction ledger |
| HAZARD / fire (phase 4) | map features: HAZARD 0xC0, FLAMMABLE 0x80 / BURNING 0x70 | destroys plots / fortifications | overlay state |

Reserved bytes are registerable today and play as road until their row ships
("INERT-DEGRADE", `speed()` clamps to 1, l2-rules-as-data.md ~:790-807) — maps
can be authored with them now.

### 3.2 Food and PocketGP hunger (D2 — both branches)

CODE today: `feed` burns BYTES (PocketGP.sol:483-487); mood -> race eps
(`_raceEpsPct`); "Care = hunger/mood only, and it never gates play"
(README.md:485). The owner is unsure hunger survives.

**Branch H — hunger stays.** Then hunger must be farmable, and this world is
one farm:
- `PocketGP.feedWithFood(petId)` (or a `FoodFeeder` writer PocketGP trusts)
  refreshes satiation by spending RATION points a member claims from its
  faction ledger (officers set a per-member ration allowance). A solo player
  is a faction of one (factions.md §2.3), so no one is locked out.
- It REPLACES a BYTES snack burn (SNACK_PRICE, PocketGP.sol:50) — a BYTES sink
  bypass. Bound it: <= 1 food-feed per pet per satiation window, and food
  feeds give base satiation only (no upgrade multiplier). BYTES feeding stays.
- Hunger still never gates play.

**Branch N — hunger removed.** Food is purely strategic, in-world:
- upkeep (holds claims), rations (a unit's in-world nerves: fed / peckish /
  starving -> that car's `RaceCfg.raceEps` entry, the D5 per-car nerves — the
  exact PocketGP mood->eps mapping, relocated into the world), planting
  (pre-tend plots via the overlay), and later fortification.
- A starving unit still plays, just shakier — same philosophy.

Both branches share the same ledger; only the export hook differs. Build the
ledger first; decide the hook when hunger's fate is ruled (D-W2).

### 3.3 Tokens (rulings honored)

- Deployment: gas only (D1). The world charges nothing and pays nothing.
- No BYTES minting (community pots never mint, inverted-ghost.md §9;
  CommunityLoops.sol:15); food never converts to any token.
- Never wagered (D7). In-world economies are an L2 ANTI-GOAL as a grief
  surface in wagered races (l2-rules-as-data.md:206) — kept unwagered, food
  only buys in-world things.
- Creator-registered faction worlds (D3) carry no fees either; a creator's
  reward is players, like any community world without dailies.

### 3.4 Anti-sybil and pay-to-win (no fees available)

- Units must be CERTIFIED frozen clones of the role's world (W6 / W5 / W7);
  certification costs real training races + the 1 USDC bud fee.
- Per-wallet unit cap (e.g. 3) and per-faction per-region cap; `memberSince`
  before lock (factions.md §2.4).
- Admission when > 8 units order into a region: holder first, then one slot
  per faction round-robin in seeded order, then seeded lottery.
- Food non-transferable; leaving a faction forfeits contribution.
- No paid input touches an epoch race: PocketGP's focus chip / tonics must
  NOT apply to world units; world nerves come only from world rations.

---

## 4. Factions in the world

### 4.1 Enforced vs social

Membership, roles, cooldowns come from Factions.sol (factions.md §2). The
world adds: roster (units), standing orders, ledgers, claims, and an optional
mutual `ally(a,b)` flag used only for admission (allies don't take each
other's seats) and scoring (allied harvests in your region are not raids).
Officers (Factions role) spend food and set rations. Diplomacy is social.

### 4.2 Claims, raids, defense

- **Claim:** highest harvest tally in the region's last completed epoch AND
  upkeep paid; lapses by CLAIM_TTL wall-clock (§2.4).
- **Contest:** with harvest + HP (D9), a knocked-out unit stops scoring for
  that epoch — battles matter without a new win condition; the world scores
  from per-car tallies after `finishRace`, not the engine's rank.
- **Raid:** a non-holder's harvests in a claimed region are credited to the
  raider (stolen yield); later, granary hauls move stored food (§1.3).
- **Defense:** persistent overlay (holder's plots carry tended/ripe state),
  guards, later fortifications. Mirror-training cuts both ways by design.

### 4.3 Friendly fire and teams (D6 ON in v1; G1 for v2)

CODE: TEAM payee pays every car in the race (QRaceEngine.sol:484-487);
teams[] is reserved-unbuilt (QRaceRunner.sol:98-102); the dm cone targets any
live car (QRulesV1.sol:543-551). v1 accepts this: friendly fire ON, ACTOR
payee, faction attribution in the world contract. v2 module: per-car team
byte (looked up by the module from the world store by carId), cone skips
same-team, ally/enemy sense.

---

## 5. Brains

### 5.1 Senses and actions

| Need | Substrate | New? |
|---|---|---|
| Plots | PLOT on the route-flag alphabet (flag 7, zero channels) | no |
| Haul | CARRY holding bit (tabular-only) | no (NN sense deferred) |
| Shoot | move+FIRE cols 4..7, nearest-car cone | no |
| Cover / flank | hurdles block fire; JUMP | no |
| See rivals | D12 opponent flag 5 | no |
| Ally vs enemy | reserved "teammate-adjacent" Tier-C ch (verb-frontier.md sense-bus sketch) | 1 ch (v2) |
| Own territory | none | 1-2 ch, or bind to the flag alphabet (v2) |
| Low-HP retreat | reserved internal-meter ch | 1 ch (v2) |

**No new action columns.** Retreat/defend/patrol are policies over MOVE
(verb-frontier.md "free-verb discovery"). Target choice for guards is the one
candidate head, later (§1.3). Sense use stays inside the ~10 already-reserved
Tier-C channels; none of the last ~6 unreserved.

### 5.2 New senses enter through buds only (CODE + ASSUMED)

`initModel` fills every W1 row, including inactive columns, with random
[-8,7] (QBrainLib.sol:164-181). Lighting a new column under a certified brain
injects untrained weights (ASSUMED harm). Rules: bind new affordances to
existing channels where possible (X-AFF: affordance reuse was byte-identical,
l2-rules-as-data.md); otherwise the sense is on only in v2 curriculum worlds,
so buds learn it in a youth arc. The plasticity law (#19) forbids retraining
adults anyway.

### 5.3 Rules modules

- World ModeSpec pins `rulesVersion` (rules-modules.md §7.1). MVP: v1. Full:
  v2 `QRulesFactions` (seeded overlay, granary items, teams, new senses).
- Buds-only writes: a v2 world binds only fresh buds/clones (`bindRules`,
  QRaceEngine.sol:755; `isFresh`, BrainStore.sol:243); a v2 race never writes
  a v1 pet (`test_other_version_never_writes_a_v1_pet`). World epochs are
  non-training, so they write nothing but bound duel overlays.
- v2 roles are trained in v2-pinned curriculum worlds (CommunityCampaign pins
  per world). If v2 keeps the v1 image layout and reward rows, the linked
  BrainLearner may suffice; otherwise `setLearner` (BrainStore.sol:169).

### 5.4 Role curricula

| Role | Curriculum | Basis |
|---|---|---|
| FARMER | W6 rungs -> faction farm rungs, plots on the route (#41 content law) | W6 bar 20; per-bud means 26-40 |
| FARMER-under-fire | + SCRIPTED harasser ghost (kind 255, rules-modules.md §6) | UNMEASURED (P1-B) |
| RAIDER (plot) | W6 bud -> raid entry world: enemy field + SCRIPTED guard patrol | UNMEASURED |
| RAIDER (haul) | W5 bud -> granary entry world (needs v2 granary) | W5 bar 12 (uncontested) |
| GUARD | W4 shooter -> **W7 Arena** (TARGET bootcamp -> #45 pen -> chokepoint) | M-DM1b propensity cleared in sims; no Trial bar |

SCRIPTED adversaries give reproducible opponents without D12 mutual
adaptation (sparring partners learn each other, §3b).

---

## 6. Exists vs missing

| Piece | Status |
|---|---|
| Plots/harvest/EVENT_COUNT; DM HP + nearest-car cone; CARRY/RAM/DRAFT | EXISTS |
| Per-car tally readouts; resumable chunked races; rules modules + pin | EXISTS |
| Frozen clones; buds; bind-while-fresh; SCRIPTED kind | EXISTS |
| Reserved tile classes (inert-degrade) | EXISTS |
| W6 Farm, W5 Delivery worlds | REGISTERED |
| **Factions.sol** | MISSING — factions.md |
| **W7 Arena (guard) world** | MISSING — content + measured bar |
| **FactionWorld** (map, roster, orders, ledgers, claims, cranks) | MISSING |
| **WorldStateStore** | MISSING |
| **Final-overlay readout** (D8) | MISSING, approved |
| **Registry harvest + HP** (D9) | MISSING, approved; gated by G-COMBO |
| **v2 module**: teams, granary items, senses, DIGGABLE/HAZARD rows | MISSING |
| PocketGP food hook (branch H only) | MISSING, conditional |

---

## 7. Phased plan (gates stated before running; sims = FOUNDRY_PROFILE=sims)

Prerequisites from factions.md: F0 (Factions.sol) and F2 (free co-op venue,
whose race loop the battle world reuses).

### Phase 0 — measurements, no contracts

- **G-GAS:** 8 frozen NN units, 100 ticks, plots + dm armed, on 255 / 576 /
  1024 cells. PASS iff largest 20-tick chunk <= 15M and one-shot <= 60M at 576.
- **G-COMBO (D9):** harvest + dmHp on v1. PASS iff bit-identical across chunk
  sizes 1/7/all AND a knocked-out car's tally is frozen at dmOut.
- **G-W7 (guard world bar):** W7 Arena content; #32 protocol, >= 5 buds/arm x
  40 seeds. PASS iff blind worst < intended per-bud minima (a grind-proof bar
  exists) AND fire-at-car propensity >= 50% of aligned ticks on the trial.
- **G-STRANGER:** raiders trained vs SCRIPTED guards, then vs never-met W7
  guards. PASS iff harvests vs strangers >= 50% of harvests vs the scripted
  guard (>= 8 buds x 40 seeds). FAIL -> defenders are posted ghosts (R1).

### Phase 1 — "Four Fields" MVP (v1 rules + D9 registry; no overlay yet)

4 regions (<= 255 cells), 4 units each (one tx/epoch ~13M), standing orders,
MIN_EPOCH_INTERVAL, claim TTL, ACTOR payee, friendly fire ON, food ledger
(branch-neutral). Persistence = ledgers + claims only; plots reset per epoch.
- **P1-A farmer under raid:** PASS iff farmer harvests/epoch >= 60% of its
  no-raider baseline AND raider mean >= 1 (40 seeded epochs). >= 95% = raids
  cosmetic (redesign geometry); < 30% = farming unviable.
- **P1-B curriculum pays:** harasser-trained farmers beat plain W6 farmers by
  >= 20% per-bud mean under the same raider.
- **P1-C guards matter:** FARMER+GUARD holds vs 2 raiders in >= 60% of
  epochs; FARMER+FARMER in <= 40%.
- **P1-D economy closes:** 30-epoch, 4-faction agent sim — no faction stock
  > 10x upkeep; every active faction pays upkeep in >= 70% of epochs.
- **P1-E pacing:** replay a 7-day epoch log with one faction cranking at
  MIN_EPOCH_INTERVAL and one cranking once/day with standing orders only.
  PASS iff the once/day faction's harvest share is >= 40% given equal rosters
  (online-ness must not dominate).

### Phase 2 — persistence + teams (v2 module; D8 readout)

- **P2-A safety:** v1 worlds/pets byte-identical with v2 registered (DemoParity
  8/8; RulesModules + RulesPinning green); seed -> race -> readout -> seed
  round-trips bit-identical at chunk sizes 1/7/20/all.
- **P2-B persistence matters:** carry-over holder out-harvests a reset holder
  by >= 25%, else cut the overlay (keep ledgers).
- **P2-C ally sense:** team-masked 4v4, ally channel on vs off (>= 5 buds/arm):
  friendly-fire hits drop >= 50% and team harvests rise.
- **P2-D granary haul:** a W5-rooted hauler on the raid entry world moves
  >= 1 food/epoch against a SCRIPTED guard in >= 50% of epochs.
- **P2-E gas:** 16-region epoch <= 16 x G-GAS budget x 1.1.

### Phase 3 — materials + fortification; creator-registered worlds (D3)

- **P3-A:** a DIGGER bud certifies on a DIGGABLE world (blind/intended window).
- **P3-B:** fortified choke cuts raiders trained on the UNFORTIFIED copy by
  >= 30%, and mirror-trained raiders by <= 15% (counterplay exists).
- **P3-C creator worlds:** `registerFactionWorld(regions[], spec)` reuses
  Workshop publish gates (the anti-spam that replaced world fees,
  l2-rules-as-data.md fee-removal note). PASS iff a creator map passes the
  G-GAS region bound at registration (reject oversize regions on-chain).

### Phase 4 — hazards, fire, seasons

- **P4-A:** RAM line-denial re-measured with HAZARD (verb-frontier.md "RAM x
  DM" gate); adopt iff P1-C claim hold moves >= 10pp.
- **P4-B:** testnet season (>= 30 epochs, >= 4 real factions): no faction holds
  > 60% of regions for > 50% of the season.

---

## 8. Risks

- **R1 stranger combat** does not transfer (§3b) -> ghost defenders fallback.
- **R2 fire-at-car rarity** outside a bootcamp curriculum (deathmatch.md
  Verdict); contact verbs are no-ops vs ranged win conditions
  (verb-frontier.md:508-518). Geometry must force engagement.
- **R3 snowball** — upkeep scales with regions held; claim TTL; seasons.
- **R4 voluntary cranking dies** on a quiet map. Acceptable: nothing is
  locked; a dead region is inert. Watch the fraction of regions cranked/day.
- **R5 team-credit free-riding** (#47) — keep ACTOR payee.
- **R6 random-weight injection** from new senses (§5.2).
- **R7 economy creep** toward the L2 anti-goal; food buys only in-world
  things (+ base feeding in branch H).
- **R8 throw-epochs collusion** — non-transferable food and round-robin
  admission limit it; not eliminated.
- **R9 timezone asymmetry** under crank-driven epochs (§2.4; P1-E).
- **R10 W5 haulers are tabular and never saw opponents** (§1.3).

---

## 9. Owner decisions

RULED (2026-09-28): D1 deploy = gas only · D2 food may feed hunger; hunger's
survival undecided -> both branches designed (§3.2) · D3 both protocol-run and
creator-registered faction worlds · D4 no crank funding · D5 epochs advance as
cranked · D6 friendly fire ON in v1 · D7 never wagered · D8 tile-state
readout approved · D9 registry harvest + HP approved.

STILL OPEN:
- **D-W1 MIN_EPOCH_INTERVAL** per region (proposed 1 h) + order latency
  (proposed lock e+2) — refines D5; P1-E measures the need.
- **D-W2 PocketGP hunger: keep (branch H) or remove (branch N).**
- **D-W3 Register W7 Arena** as a protocol campaign world (rooted from W4)?
  Required for any guard role.
- **D-W4 Granary mechanic** (food as PICKUP_ITEM stock) — the only way W5
  hauling means stealing.
- **D-W5 Claim TTL** (proposed 3 x MIN_EPOCH_INTERVAL).
- **D-W6 Per-wallet unit cap** (proposed 3) and admission order (§3.4).
- **D-W7 Creator faction worlds' limits** — max regions, allowed ModeSpec
  rows, whether creators may pin their own v2 modules.
- Faction-primitive decisions D-F1..D-F5: see research/factions.md §6.

---

## 10. References

README.md (:485 care rule) · research/factions.md · research/coop-farming.md
(#41, #47, W6 v2 bar, :137-140) · research/w5-delivery-world.md (§b content,
§e NN carry sense + opponent alias) · research/deathmatch.md (Verdict, M-DM1b,
#45) · research/l2-rules-as-data.md (verb model, four tables, :206 anti-goal,
:587 ruling 4, inert-degrade) · research/rules-modules.md (§2-§4a, §6, §7,
§7.1) · research/verb-frontier.md · research/scuffle-and-state-expansion.md
(§3b) · research/evolution-tree.md · research/training-levers.md ·
research/inverted-ghost.md (§4, §9) · research/DEV-NOTES.md ·
research/OPEN-QUESTIONS.md · script/RegisterWorlds.s.sol · src/QRaceEngine.sol,
QRaceRunner.sol, QRaceBase.sol, QRulesV1.sol, QBrainLib.sol, BrainStore.sol,
WorldRegistry.sol, CampaignLib.sol, CommunityCampaign.sol, CommunityLoops.sol,
PocketGP.sol, TrackManager.sol, WagerEscrow.sol, Standings.sol.
