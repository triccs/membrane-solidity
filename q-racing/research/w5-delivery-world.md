# World 5 — Delivery (design + measurement memo, 2026-09-06)

The fifth campaign world and the first STATEFUL-VERB world (movement,
jumping, and shooting are all stateless per-tick decisions; CARRY is
the first skill that requires remembering "am I holding something"
across ticks — verb-frontier.md's "first internal-state sense").
Teaches CARRY (finding #49, research/verb-frontier.md:229-330,
measured via test/CarrySim.t.sol) as an owner-directed world: "Why not
all that we can — give creators optionality" (OWNER RULING 2026-09-06,
verb-frontier.md:133), which greenlit CARRY as a Tier-1 measurement
lane alongside RAM. Uncommitted on feat/qracing-gas-ceiling: WorldBuilder.sol's
W5 track builders + registration block, RegisterWorlds.s.sol's W5
block, and test/W5DeliverySim.t.sol (the grind harness) all currently
sit unstaged.

Training shape is SEQUENTIAL-SOLO after movement certification: a bud
branches into W5 from a certified movement bud (budFromBud, the same
branch-in-and-raise path W3 Jumping and W4 Shooting use — never
rootable, never budFromPet) and raises R0 -> R1 -> R2 in order, one
rung fully before the next, same as every other new-verb world.
Credit is INDIVIDUAL by default (finding #47's ruling: geometry
decides the credit failure mode, and individual is the safe default
for a single-pet delivery loop; TEAM remains available as config for
contested multi-pet geometries — see M-CAR2, verb-frontier.md:313).

Verbs-as-bloodline (verb-frontier.md:108, "the bloodline pattern"):
CARRY access is a trait of a certified lineage, not a global unlock.
Once a bud clears the W5 Trial it becomes a root of the CARRY
bloodline — its descendants (via budFromBud) inherit a head start on
the pickup/deliver loop the same way branch newborns already raise
3-10x faster on movement (movement-curriculum.md's "Bloodline hook").
A pet with no carry-certified ancestor starts the loop from zero.

## (b) THE CONTENT

Four tracks, all hand-painted via `_set` in script/WorldBuilder.sol
(no keccak salting for this verb family — CARRY geometry is authored,
not generated, same as CarrySim's own source tracks). Tile bytes:
`#` wall (0x11, CarrySim's own WALL byte, not the ladder family's
0x01 — this family stays byte-identical to the measured CarrySim
source where it is a direct port), `.` road (0x10), `S` start (0x18),
`F` finish (0x14), `I` pickup item (0x90, TileTable.PICKUP_ITEM),
`D` deposit (0xA0, TileTable.BELT). Grids below are rendered
row-major top-to-bottom exactly as `_set(t, w, x, y, byte)` lays them
out (x = column, y = row); every cell not listed is wall.

### R0 "porter corridor" (script/WorldBuilder.sol:405-421, w=7 h=9)

The CARRY-verb intro rung: a 1-wide corridor, one item then one
deposit on the driving line, no fork — the simplest possible
pickup-then-deliver loop (same R0 idiom as JumpSim's single-hurdle
corridor / ShootingSim's single-crate corridor).

```
#######
###S###
###.###
###I###
###.###
###.###
###D###
###.###
###F###
```

### R1 "shuttle" (script/WorldBuilder.sol:430-444, w=3 h=8)

Byte-for-byte port of CarrySim's M-CAR1 — the measured 24/24 perfect
loop (verb-frontier.md:299-311). A 1-wide vertical dead-end lane:
deposit bay at the top, start just below it, three items down the
lane, finish ANCHOR at the dead end. Descending toward the items is
+progress; the walk back up to the deposit bay pays a small
-progress that the +40 deliverReward dominates — the whole loop is a
there-and-back trip with the reward gradient pointing the wrong way
on the return leg unless the pet has actually learned to chase the
deposit while holding.

```
###
#D#
#S#
#I#
#I#
#I#
#F#
###
```

### R2 "fork" (script/WorldBuilder.sol:461-489, w=7 h=8)

NEW geometry (not a CarrySim port): two fork/merge segments where the
efficient line depends on carrying state. Each fork row opens all
three columns (reachable by a single horizontal step, never walled),
gating content in one lane; the very next row re-merges to all three
columns; the two forks are separated by a 1-wide gap. Fork 1 gates an
ITEM in the left lane (the efficient route while empty); fork 2 gates
the DEPOSIT in the right lane (the efficient route while holding). A
wrong branch never walls the pet — it only forfeits that segment's
delivery-reward opportunity, the "tempo loss" finding #37's content
law calls for (targets sit ON the driving line, never require a
detour to reach; see script/WorldBuilder.sol:457's own flag that the
fork lanes are equal length, so the loss is a missed opportunity, not
an explicit extra tick — GUESS flagged for the integrator there).

```
#######
###S###
##I..##
##...##
###.###
##..D##
##...##
###F###
```

### TRIAL "delivery run" (script/WorldBuilder.sol:498-528, w=7 h=10)

FRESH geometry, never a rung — certification is transfer, same rule
every other world's Trial obeys. Combines both rungs' idioms: a
fork-gated item (R2's shape), a second item directly on the line with
no fork (R0's shape), then a fork-gated deposit.

```
#######
###S###
##I..##
##...##
###.###
###I###
###.###
##..D##
##...##
###F###
```

## (c) THE SEAM

Registration path (all uncommitted, script/WorldBuilder.sol:634-677):

- `WorldRegistry.ModeSpec` (src/WorldRegistry.sol:193-212) carries the
  CARRY v1 fields appended at the end of the struct so a legacy
  all-zero spec is untouched: `carryEnabled`, `deliverReward`,
  `deliverTeam`. W5's spec sets `winCondition = MS_WIN_EVENT_COUNT`
  (2), `winEventClass = MS_EV_DELIVER` (3), `winEventTeam = false`,
  `carryEnabled = true`, `deliverReward = 40` (CarrySim's measured
  DREWARD — the value that dominates the small finish-progress
  gradient), `deliverTeam = false` (individual credit, finding #47),
  `tileClasses = hex"90a0"` (the two CARRY tile bytes).
- `ModeSpecLib.validate` (src/WorldRegistry.sol:457-521) is the ONE
  law-of-verbs gate shared by both registration surfaces
  (WorldRegistry.registerModeWorld and WorldCampaign.registerWorldMode
  below) — no drift between the open-era path and the owner-campaign
  path. The CARRY-specific gates: `winEventClass == MS_EV_DELIVER`
  requires `carryEnabled` (else `CarryRequired()`,
  src/WorldRegistry.sol:499-501), and independently any nonzero
  `deliverReward` requires `carryEnabled` (src/WorldRegistry.sol:508)
  — a deliver reward with no carry mechanic armed is meaningless by
  construction. EVENT_COUNT also requires a nonzero `trialMaxTicks`
  (src/WorldRegistry.sol:497) since the tally needs a finite clock; W5
  registers at 44 ticks (CarrySim's own TICKS budget).
- `WorldCampaign.registerWorldMode` (src/WorldCampaign.sol:175-187)
  is the owner-campaign entry point: it calls `ModeSpecLib.validate`
  itself, then `_register`s the world and freezes `worlds[worldId].mode
  = m` — no setter exists, so a re-register mints a fresh worldId
  rather than mutating a live spec (wager integrity).
- **EVENT_COUNT trial scoring is INVERTED versus every other campaign
  world — call this out, it is the one place W5 breaks the pattern
  every reader of W1-W4 will have absorbed.** `WorldCampaign.trial`
  (src/WorldCampaign.sol:328-374) runs `TRIAL_RACES = 8` eval races
  and for a plain FINISH_ORDER world takes `meanX10 = totalSteps*10/8`,
  certifying when `meanX10 <= trialBarX10` (LOWER is better — fewer
  steps to finish). For an EVENT_COUNT world it instead reads
  `engine.getLastRaceCarry(msg.sender)` (src/QRaceEngine.sol:2878-2884,
  returns per-car `pickups[]`/`delivers[]`) and sums `delivers[0]`
  per race into `total`, so `meanX10 = totalDeliveries*10/8` and
  certification is `meanX10 >= trialBarX10` — HIGHER is better
  (src/WorldCampaign.sol:359-371). The measured `trialBarX10 = 12`
  (see (d) below) therefore means "average >= 1.2 deliveries/race",
  not "average <= 1.2 finish steps x10" the way it would read on a
  racing world. Anyone editing W5's bar without noticing the inversion
  will set a target in the wrong direction.

## (d) MEASURED (2026-09-06, W5 Trial bar)

**STATUS: MEASURED.** WorldBuilder.sol ships `trialBarX10 = 12`
(script/WorldBuilder.sol:649-658, RegisterWorlds.s.sol:74), replacing
the old `= 20` MEASURE placeholder that had shipped deliberately low
so it could not accidentally gate real players before the real number
landed — W5 now joins W3's 600 and W4's 700 as MEASURED.

Protocol (test/W5DeliverySim.t.sol, the #32-protocol grind harness,
same shape as JumpSim/ShootingSim/WorldCampaignSim's grind runs):
three arms, each a movement-certified tabular line branched into W5
via `budFromBud`, each run through 40 `wc.trial()` attempts on the
never-trained "delivery run" Trial track with seeds rotating
automatically per `WorldCampaign.trial()`'s own per-attempt
derivation (`seedBase + r*977`). Arms:

- **INTENDED** — raised R0 -> R1 -> R2 in order via `wc.train`,
  CarrySim-scale total budget (~2500 races, chunked <= 16/tx per
  `TRAIN_CAP_PER_TX`).
- **BLIND** — the same movement-certified line, branched into W5 with
  ZERO carry training: the floor, does movement-only competence
  stumble into deliveries at all.
- **MEMORIZER** — the same line, branched in and trained ONLY on R0
  (same total race budget, narrowed to one track) — the #32
  protocol's standard narrow-content control.

Distribution across the 40-attempt grind, all three arms (measured
2026-09-06 via the #32 grind, test/W5DeliverySim.t.sol's
test_w5_grind; a deterministic re-run at bar 12 reproduced an
identical distribution):

- **INTENDED** (R0/R1/R2 raised in order via `wc.train`, 300/1100/1100
  races): min 16 / median 18 / max 20 / mean 18.5 — 40/40 pass.
  Histogram: 16x3, 17x6, 18x15, 20x16.
- **BLIND** (movement-certified branch-in, zero W5 training): min 0 /
  max 2 / mean 0.28 — 0/40 pass.
- **MEMORIZER** (R0-only, 2500 races): min 0 / median 1 / max 7 / mean
  1.68 — 0/40 pass. Histogram: 0x10, 1x11, 2x9, 3x7, 5x2, 7x1.

Perfect-separation window is (7, 16] — the same rule W3/W4's bars were
set by (INTENDED clears it 40/40, BLIND and MEMORIZER do not).

**trialBarX10 = 12** — bar set mid-gap: margin 4 under the INTENDED
floor (16), 5 over the MEMORIZER ceiling (7), 10 over the BLIND
ceiling (2).

Movement-star fixture check (the `_raiseTabularStar` lottery all three
arms branch from before entering W5): the +50%-scaled budgets
360/360/1200/3600 certified on the FIRST attempt of each lottery
(trial mean 482 < 750), and the 300/1100/1100 INTENDED split
validated as-is — no geometry changes were needed; all four tracks
passed TrackManager BFS and the Trial is solvable well inside its
44-tick budget.

Verdict: SHIP bar 12 — the certified-trained arm (INTENDED) passes
40/40, both untrained controls (BLIND, MEMORIZER) fail 0/40, the #32
grind-proof condition. 12 replaces the 20 placeholder in
WorldBuilder.sol's w5Mode and RegisterWorlds.s.sol.

TRAPS (for whoever next touches this bar):

- The old placeholder of 20 was never a calibrated target — it was
  the THEORETICAL CEILING (2 trial items x 8 races, items don't
  respawn; QRaceEngine.sol:2197). Even the fully-trained INTENDED arm
  only reached it 16/40 times; a bar of 20 would have failed the
  certified-trained population most of the time.
- EVENT_COUNT bars are geometry-bound (item count x races), not
  time-bound, so they never resemble the finish-time magnitudes
  W1-W4's bars use (650/600/600/700 respectively). Don't eyeball a W5
  bar against those.
- Single-race per-rung delivery probes are noisy; judge rungs, and any
  future bar change, by the 40-attempt trial distribution, not a
  lucky or unlucky one-off race.

## (e) NN CARRY SENSE — DEFERRED, RECIPE RECORDED

> **SUPERSEDED 2026-09-30 — BUILT** (research/sensor-abi-v1.md "Route flag 7
> (WORK) and the holding bit", research/dailies-difficulty.md §5). The HOLD
> sense lights col 57 as recorded below, but it is read from the state hash's
> bit 16 (no ext bit spent, works with ext == 0), and the route flag 7 alias
> (§1.5 of the dailies memo — flag 7 decoded onto the next direction's wall
> column) was fixed in the same change: flag 7 -> Normal column + WORK column
> 59 + 4d. W5 multi-car races now give every car its own item copy under
> ACTOR credit (per-car items). The recipe below is kept for history.

CARRY v1 ships TABULAR-only: the holding bit lives in the tabular
state-hash key (`CARRY_HOLD_BIT`, src/QRaceEngine.sol:960-961) and the
NN column decoder never sees it, so an NN brain is blind to its own
holding state on a carry world — verb-frontier.md:270-273 already
flagged this and reserved the slot ("reserve ext bit 29 / col 57, per
RAM's 'reserve before spend'"). Not built. The scout recipe, recorded
here so a future lane can pick it up without re-deriving it:

- **Wiring**: QBrainLib gains `EXT_CARRY = uint32(1) << 29` and
  `W1_CARRY_COL = 57` as constants near src/QBrainLib.sol:122-123
  (immediately after the existing `W1_DODGE_COL = 56` /
  `EXT_DMTHREAT = uint32(1) << 28` pair — same naming and bit-position
  pattern, next column and next free ext bit). `activeFrom`'s output
  array grows from `new uint256[](22)` to `new uint256[](23)`
  (src/QBrainLib.sol:360) and gains one decode line mirroring the
  DMTHREAT precedent at src/QBrainLib.sol:379 (`if (ext & EXT_DMTHREAT
  != 0) active[n++] = W1_DODGE_COL;`) — i.e. `if (ext & EXT_CARRY != 0)
  active[n++] = W1_CARRY_COL;`.
- **Emitter**: QRaceEngine's `nnObserve` needs a new block reading
  `s.mode.carryEnabled` and `car.carrying`, mirroring the TABULAR
  route-sense + holding-bit block at src/QRaceEngine.sol:944-960 (the
  one that ORs `CARRY_HOLD_BIT` into the tabular key) but setting
  `ext |= QBrainLib.EXT_CARRY` instead.
- **No stored-brain hazard**: col 57 already sits inside the FIXED
  `N_IN = 72` (src/QBrainLib.sol:45) input width for all four brain
  kinds — this is ACTIVATION wiring (which columns light up this
  tick), not a layout change (how many columns/weights exist). Unlike
  the #46 OUT-widening trap (growing kind 3's action count 9->10
  required a NEW kind, kind 4, because it reshapes `MLP9_PARAMS` /
  `MLP9_WORDS` / the W2 row-major stride and would silently misdecode
  every already-stored kind-3 brain), an INPUT activation change like
  this one is safe for every existing stored brain: `activeFrom`
  already tolerates a wider `active[]` array by construction (`ext ==
  0` still returns the v1 flags-only observation bit-exact), so no
  brain needs migrating.
- **HAZARD**: col 57 sits inside the `COL_OPPSPD` band (56-71,
  src/QBrainLib.sol:63), the same band `W1_DODGE_COL = 56` already
  borrows from under the DMTHREAT precedent
  (src/QRaceEngine.sol:1043-1050). That precedent enforces exclusivity
  only by AUTHORING CONVENTION, not by construction — DMTHREAT is
  "kind-4 dm only; opponent-speed (tierC) is off in dodge mode so col
  56 is otherwise-inactive" (src/QRaceEngine.sol:1048-1049), a
  world-design promise, not a code guarantee. The same trap applies
  here: `carryEnabled && opponentSense` on the same world would alias
  the holding bit with the opponent-at-bucket-1 Tier-C decode of col
  57 (`COL_OPPSPD + d*4 + speedBucket`, src/QBrainLib.sol:372) — two
  unrelated senses writing the same input column. A carry world must
  either ship with `opponentSense` off (matching CARRY v1's tabular
  precedent — carry worlds are solo/cooperative delivery loops, not
  contested ones, so this costs nothing today) or the emitter needs an
  explicit mutual-exclusion check before this ships to a world that
  might combine the two.
- **Ship gate**: an M-CAR1-style three-arm NN measurement (TRAINED /
  UNTRAINED / NO-SIGNAL, exactly the WHICH-HALF diagnosis
  verb-frontier.md:299-311 ran for the tabular case) proving the SENSE
  — not incidental movement — is what moves the delivery rate, before
  this is trusted. This is the same lesson the #46 dodge sense
  (kind-4, benched with no operating point) already paid for: a wired
  sense with no measurement proving it drives the target behavior is
  not a shippable feature, it's an unverified hypothesis with a column
  number.

## (f) FOLLOW-UPS

1. **DRAFT verb lane** — the next Tier-1 verb per the OWNER RULING
   2026-09-06 sequencing (RAM shipped, CARRY shipped, DRAFT next).
2. **WorldLoops** — `registerDaily(worldId, rewardBytes)` +
   `registerWorldGhost(worldId, certifiedGhostCarId)` for World 5, same
   owner-judgment economics/ghost-stock pattern as W1-W4
   (research/campaign-launch-runbook.md's deploy-sequence step 4).
3. **UI mode badge** — `worldModeSpec(worldId)` is already the single
   read the app needs to render an EVENT_COUNT world's badge
   (research/campaign-launch-runbook.md's L2 step 4 follow-on #4); W5
   is the first live world that exercises the INVERTED-bar badge case,
   so the UI copy needs to say "deliveries" not "steps to finish".

## (g) 2026-10-02 RIGOR RE-RUN on the final content (owner ruling #3)

Full protocol, pre-registrations and deviations: research/campaign-trials.md
§18. NN brains on the product path, all three Genesis lines.

**(g.1) Ungated W5 (as shipped before 2026-10-02), on the 4-rung W1.** R0 +
four lane-ladder rungs, the single lane-ladder Trial (S 5,7,5,7, fast
L,R,R,L), bar 14. Certification 117/117 on both calibration (seeds 0-39) and
held-out (300-339) populations. Bar 14 holds against every NON-reader
control (BLANK, GEN, R0 memorizers, untrained branch-ins that do not read lit
lanes: all <= 12). Two problems:
- **Transfer.** Only 63-64% of certified buds reach 14 on 64 fresh lane
  ladders. The single Trial track can be passed by a partial reader.
- **Single-rung memorizers pass.** 18 of 120 held-out lane-rung memorizers
  (and 1/30 untrained branch-ins) passed the 40-Trial grind. Their
  fresh-ladder scores range from 8 to 20 (median 14). Some read lit lanes in
  general and some know only the Trial layout. No single-Trial bar removes
  them.

**(g.2) The EVENT_COUNT gate (shipped 2026-10-02, on W1b with the
curriculum lane's mechanism).** The Trial track and bar are unchanged. Each
rung now graduates on probes of 8 FRESH family draws, and each draw must
deliver at least `W5_MIN_DELIVERIES` = 2 per race. R0's pool is porter
corridors. Lk's pool is that rung's on-fast pattern on fresh strides and
sides. The Trial unlocks only after every rung graduates.
- **Certification.** Held-out (seeds 300-319 per line): 19/20, 18/20, 13/20
  (95 / 90 / **65%**). Calibration: 60/72 on seeds 0-23. Neither MIN 1 nor
  MIN 2 reached 90% per line. MIN 2 was picked because it scored higher, a
  declared deviation. Failures never graduate the fresh pools within 8 lives.
- **Transfer (fixed).** Every certified bud passes the Trial rule on >= 15 of
  16 fresh ladders (50/50 held-out, 24/24 calibration). Before the gate, 63%
  did.
- **Controls via the gate path (6 per line per arm, 40-attempt grind).**
  UNTR, BLANK, GEN and the R0 / L0 / L1 / L2 memorizers: 0 graduated, 0
  certified. L3 memorizers: 1 of 18 graduated and certified (0.9% of all
  memorizer attempts). Without the lock, a memorizer can still pass the
  single Trial track (26-40/40), so the gate is what stops them.
- **No lineage retention.** With W1 rehearsal 1-in-8 plus 8 retain draws,
  certification fell to 8/24 on calibration, and prior-mode rehearsal did
  not help. Retention is therefore not armed. The cost is that only 9 of 50
  certified W5 buds still pass every fresh W1 family (owner flag).

## (h) 2026-10-03 REBUILT ON THE W1 FLOW CONVENTION, W1 retention armed

Full protocol, pre-registration and results: research/campaign-trials.md
§23 / §24. Owner ruling: build on each world; pets must keep W1.

- **2026-10-04 correction (campaign-trials §25).** The §23.2 pick rule
  selects DSLOW, DLANE, DTRIAL, not DSLOW, DLANE; W5 now ships three rungs
  (the third is the DTRIAL family's seed-0 lesson). The held-out numbers
  below are the DSLOW, DLANE config; §25 has the shipped config's.
- **Content.** The lane ladders are gone from the campaign. Rungs are two
  FlowTracks lessons on the W1 flow convention (down / east): DSLOW (the item
  and the deposit each on the head of a fast / road junction's SLOW lane)
  then DLANE (either lane). The Trial is a pooled EVENT_COUNT Trial (new
  mechanism: `setTrialPool` on an EVENT_COUNT world, `multBps` = the per-race
  minimum): 16 DTRIAL draws (an item junction, a deposit junction, one unlit
  W1 junction, 1-2 jogs), >= 1 delivery in 6 of 8. Probes: the shared gate
  (6 races on the rung's 8-draw fresh pool + 8 review races; 5 review races
  since campaign-trials §26.9, the per-call gas budget), >= 1 delivery
  per race. 44 ticks, deliverReward 40, individual
  credit (unchanged). Sources W1 only; rehearsal 1 in 8, retain 8 W1 draws.
- **Held-out (seeds 700-739).** Certification 97.5 / 100 / 94.9% per line
  (K1 PASS). W1 kept: KEEP retain(W1) 80 / 84 / 60%, every fresh W1 family
  69 / 83 / 43% (K2 FAIL; was 18% before). Fresh Trial-family draws: median
  16 / 16 per line. Controls: one DSLOW driller of 24 certifies (3.6% of
  attempts, K3 FAIL by the letter); OFF / BLANK / GEN 0.
- **Why flow.** With the ladders and retention armed, lives failed rung
  graduation and retain(W1) failed on the first W1 draw (§23.1). The flow
  lessons put the item / deposit on the head of a junction lane, a cell W1
  already reads; the carry skill becomes "take the lit lane".
- **Dailies.** Family 5 draws the DTRIAL family (44 ticks). The W5 daily
  ghost in script/data/daily-ghosts.json was picked on the ladder family and
  must be re-picked (owner flag).
