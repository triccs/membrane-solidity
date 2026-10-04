# Dailies difficulty, shared items, and certified daily ghosts (2026-09-29)

Owner asks (DEV-NOTES "World + community dailies v2" flags 1, 3, 6, 8):
1. Calibrate each campaign world's daily (W1-W6): the SOLO daily (base tier)
   should be achievable by certified pets; the GHOST race should be
   MEANINGFULLY HARDER but still a skill check (not a coin flip, not
   impossible). Tune the DailyMazeSpec / tick budget where it is not.
2. W5 Delivery / W6 Farm share items/plots between bud and ghost. Is the
   ghost race still a skill check?
3. Certified NN daily ghosts for every world (W5/W6 have none; nor do W1-W4),
   exported as data + registration script + test.

OWNER PRIORITY: neural-net brains (kind 2+) are the product. Every primary arm
below is an NN brain raised on the real product path: Genesis founder line
(script/data/genesis-stars.json) -> starter (Genesis.mintStarter op: bud of
the line, mutate 15) -> WorldCampaign bud -> train on the world's rungs ->
WorldCampaign.trial. Tabular is not measured (secondary, not cheap enough to
be worth it here).

Harness: `test/DailyDifficultySim.t.sol` (sims profile). Status tags follow
house style: MEASURED (a number from a run named here), READ FROM CODE (a
fact verified in source, not a measurement), ASSUMED.

## 0. Pre-registration (written BEFORE any measurement run)

Only a gas/timing pilot (`test_pilot`: one maze per world, one race) had run
when this section was written.

### 0.1 Facts read from code that shape the design

- The daily race (`WorldLoops.claimDaily` -> `DailyRaceLib`) is: today's
  maze (rolled once per world per day), bud car 0 at eps 4, ghost car 1 at
  eps 3, CONTACT ON, Lane Blotto duels, noLearnMask 3, seed
  `keccak("WL.daily", world, day, track)`. One race per (bud, day): a retry
  replays identically, so each (bud, day) has exactly one outcome.
- With a daily ghost registered, the base tier is scored IN the head-to-head
  race (contact on). "Solo" below therefore means two things, both measured:
  S = the race with no ghost registered (what W5/W6 run today), and
  B = base tier achieved inside the head-to-head race.
- `claimDaily` requires only that the bud EXISTS in the world, not that it
  is certified.
- READ FROM CODE — product gap: `WorldCampaign._bud` copies the parent's
  brain KIND. Genesis lines are kind 2 (4 move actions: no jump, no fire).
  No contract exposes `promoteBrain` (kind 2 -> 3) to players, so on the
  current product path NO NN bud can ever jump or shoot: W3 Jumping and
  W4 Shooting cannot be certified by any NN pet (their trials are jump- /
  crate-required, measured "movement-only 1000 x40"). The W3/W4 dailies can
  still be CLAIMED by an uncertified kind-2 bud.
- READ FROM CODE: NN brains see the carry/plot "work ahead" route flag
  (value 7 in the 4-direction key) but not the CARRY holding bit (NN carry
  sense deferred, w5-delivery-world.md (e)). W5's bar (12) and W6's bar (20)
  were measured on TABULAR brains only.
- No world has a daily ghost or wager ghost registered by any script today:
  every campaign daily currently runs SOLO.

### 0.2 Arms (per world)

- CERT_<line>: certified NN buds from each Genesis line that can certify,
  raised by a fixed "player" protocol (trial first — trials are free — then
  train 40-race blocks round-robin over the world's rungs, re-trialing every
  block, until certified or the race budget is spent). Non-rootable worlds
  branch in (`budFromBud`) from a certified W1 bud of the same line.
- UNTRAINED: the same branch-in bud with ZERO training in this world (W1: a
  founder starter's bud, untrained).
- BLANK: a random-init kind-2 brain (floor; not a product path).
- OFFWORLD: a bud certified on a different world, branched into this one
  untrained is UNTRAINED; OFFWORLD is the certified bud of ANOTHER world
  raced directly on this world's daily (W1<->W2, W5<->W6, W3/W4 <- W1/W2).
- COLLAPSED: an over-trained bud (only if cheap).
- Days: 20 measurement days (DAY0..DAY0+19); the ghost is picked on 10
  SEPARATE calibration days so the ghost pick does not overfit the
  measurement mazes.

### 0.3 Pass/fail expectations (the criteria the tuning is judged by)

Per world, with S / B / G the certified arms' solo finish, base-in-h2h, and
ghost-beat rates over (buds x 20 days):

- SOLO ACHIEVABLE: certified S >= 70%. Too hard if S < 50%.
- SOLO IS A SKILL CHECK: certified S - UNTRAINED S >= 20 points (else the
  daily pays for showing up).
- GHOST MEANINGFULLY HARDER: certified G <= S - 20 points, and G in
  [15%, 60%]. G < 10% = impossible; G > 70% = not harder.
- GHOST IS A SKILL CHECK: certified G - UNTRAINED G >= 15 points and
  certified G > OFFWORLD G (two-proportion z >= 2 where n allows). A race
  where the ghost-beat rate does not move with bud skill is a coin.
- Shared items (W5/W6): equal-strength mirror (two certified buds, both
  car orders) within 50 +- 12%; a stronger bud (certified vs untrained) wins
  >= 65% as car 0 AND as car 1. If the item split alone (who got more
  pickups/plots) predicts the winner in >= 90% of decided races AND the
  certified-vs-untrained gap is < 15 points, sharing makes it luck ->
  recommend per-car items.

### 0.4 Predictions

- P1: the ladder line certifies W1 frozen (as §11 measured); ring and
  balanced do NOT certify W1 within a 1600-race budget.
- P2: W1 is a transfer test (open 11x11 maze vs ladder rungs); certified
  solo S in 40-80%.
- P3: W2 (13x13, venturi) is the hardest racing daily; certified S < W1's.
- P4: no NN pet certifies W3/W4 (product gap above); kind-2 buds finish the
  W3 daily >= 30% (braided detours around hurdles) and the W4 daily <= 20%
  (crates on the line block a non-shooter).
- P5: NN buds certify W6 (the plot flag is visible to NN); W5 NN
  certification is uncertain (no holding sense) — predict < 50% of NN buds
  certify W5 within 2400 races.
- P6: contact-on head-to-head vs an eps-3 certified ghost: certified G in
  20-45% on racing worlds.
- P7: shared items: equal-strength mirror ~50%; the pickup majority decides
  >= 80% of decided W5 races.

## 1. Results

Harness runs (all MEASURED, sims profile, 2026-09-29): stage 1
`test_raise_{ladder,ring,balanced}` (4 starters per line, budgets W1/W2/W6
1600, W5 2400 races); stage 2 `test_race_w1..w6` (20 measurement days, ghost
picked on 10 calibration days); `test_sweep` (spec tuning); `test_family`
(family-draw alternative); `test_fair_w5/w6` (shared items). Parity:
`test_parity_claimDaily` pins the harness race == `WorldLoops.claimDaily`
(base and ghost tier, 4 days). Logs are regenerated by the runs (all
deterministic); analysis `scripts/dailies-analyze.py`, brains json
`scripts/dailies-brains.py` (writes the gitignored `cache/dd-brains.json`).

### 1.1 Who certifies where (NN, the product path)

| world | certified / tried | training races to certify | notes |
|---|---|---|---|
| W1 Movement | ladder 3/4, ring 3/4, balanced 1/4 | ladder 0 (frozen, trial 520-530); ring 120-960; balanced 240 | the 5 others never certify in 1600 races and end at trial mean 1000 (all DNF): training DESTROYED them (finding #18/#19 shape). P1 refuted for ring. |
| W2 Venturi | 6/7 (branched from W1-certified) | 80-520 | |
| W3 Jumping | 0 — impossible | — | READ FROM CODE: a bud copies its parent's kind (2); no player-facing promote exists; jump needs kind 3. |
| W4 Shooting | 0 — impossible | — | same (fire needs kind 3). |
| W5 Delivery | **0/7** | 2400 each; trial mean 0-3 (x10) vs bar 12 | §1.5: an NN SENSOR BUG, not a budget problem. |
| W6 Farm | 7/7 | ladder 0 (frozen, trial 20-22 at bar 20); ring/balanced 40-120 (trial 41-50) | the tabular-measured bar 20 lets UNTRAINED NN ladder buds through: FLAG. |

### 1.2 BEFORE: the registered daily mazes are unwinnable by certified NN pets

Stage 2, current `script/DailySpecs.sol` presets, 20 days, contact-on
head-to-head vs the calibration-picked ghost (S solo finish / >= 1 event, B
base tier inside the head-to-head, G ghost-beat; the certified arm excludes
the ghost itself):

| world | ghost | CERT S / B / G | UNTR S / G | OFF S / G | BLANK S | ghost meets its own objective |
|---|---|---|---|---|---|---|
| W1 | W1.CERT.balanced.1 | 4.2 / 4.2 / 4.2 % (6 buds) | 0 / 0 | W2-cert 0.8 / 0.8 | 0 | 0% |
| W2 | W2.CERT.balanced.1 | 0 / 0 / 0 % (5 buds) | 0.7 / 0.7 | W1-cert 0 / 0 | 0 | 0.2% |
| W3 | W1.CERT.ring.3 (no W3 cert can exist) | — | 0 / 0 | W1 0 / W2 0.8 | 0 | 5% |
| W4 | W1.CERT.balanced.1 | — | 0.7 / 0.7 | W1 0.8 / W2 0 | 0 | 0% |
| W5 | W5.FAIL.ladder.3 (no cert exists) | FAIL arm 3.3 / 0.8 / 0.8 % | 1.4 / 0 | W6-cert 7.9 / 6.4 | 1.2 | 0% |
| W6 | W6.CERT.ring.2 | 14.2 / 10.8 / 10.0 % | 9.3 / 5.0 | W1-cert 9.3 / 4.3 | 5.0 | 18.6% |

Every pre-registered criterion FAILS on every world. Solo is not achievable
(max 14%; P2 predicted 40-80% on W1). Where anything scores it is barely
above BLANK (W6: CERT 14% vs BLANK 5%, z(CERT vs UNTR) 1.2). Buds that do
finish finish fast (W1 mean 40 steps), so the maze is not a tick-budget
problem: the frozen policies loop. Mechanism (consistent with every arm):
the certified population is raised on ladders / venturi rings / corridors;
an open generated maze is a different state distribution (junction states no
curriculum teaches). `DailyMazeSpec.maxTicks` is capped at 100 (the engine
bound), so a longer budget is not available anyway.

### 1.3 Tuning inside the spec bounds cannot fix it (sweep)

`test_sweep`, W1, 20 fresh days per spec, own ghost pick per spec (S / G %):

| W1 spec (w,h,open,goo,boosts) | CERT S | CERT G | OFF(W2) S | BLANK S |
|---|---|---|---|---|
| 11,11,40,3,2 (registered) | 0.0 | 0.0 | 0.0 | 0.0 |
| 7,7,25,0,0 | 1.7 | 2.5 | 10.0 | 0.0 |
| 7,7,40,0,0 | 1.7 | 2.5 | 7.5 | 1.2 |
| 7,7,60,0,0 | 1.7 | 3.3 | 11.7 | 3.8 |
| 9,9,25 / 9,9,40 (goo 1, boost 1) / 9,9,60 | 0.0 / 0.0 / 0.0 | 0 | 2.5 / 1.7 / 2.5 | <= 1.2 |
| 11,11,60 / 11,11,25 / 13,13,60 | 0.0 / 0.8 / 0.0 | <= 1.7 | <= 0.8 | 0 |

W6 (CERT S vs BLANK S): registered 11x11 open 40, 5 plots, 40 ticks 12.5 vs
6.2; 7x7 open 60, 3 plots, 40 t 15.8 vs 10.0; 7x7 open 60, 5 plots, 100 t
26.7 vs 20.0; 9x9 open 60, 6 plots, 100 t 10.8 vs 16.2; 11x11 open 40, 8
plots, 100 t 19.2 vs 20.0. No W6 geometry separates certified from BLANK.
(7x7 open 25 + 4 plots and 9x9 open 40 + 8 plots fail to place: the roll
fails.)

Verdict: no `DailyMazeSpec` preset inside the validated bounds makes any
world's maze daily achievable for certified NN pets. The DailySpecs presets
are left UNCHANGED — changing them does not move the numbers.

### 1.4 AFTER: a FAMILY-DRAW daily works (measured alternative, not built)

`test_family`: the daily track is a FRESH draw of the world's own track
generator per day (never a registered rung/trial salt), raced with the exact
daily cfg (contact on, eps 4 vs 3, engine-default 100 ticks), 20 days.

**W1 = `buildLeadLadder(nJ 6..8, day salt, 4)`** (the W1 Trial's family):

| ghost | CERT S / B / G | UNTR S / G | OFF(W2) S / G | BLANK | ghost finishes |
|---|---|---|---|---|---|
| calibration pick W1.CERT.ladder.3 | 80.8 / 80.0 / 15.8 | 32.9 / 10.4 | 5.0 / 0 | 0 | 100% |
| W1.CERT.ring.0 | 77.5 / 80.8 / 48.3 | 35.4 / 22.5 | 3.3 / 0 | 0 | 100% |
| **W1.CERT.ladder.0 (SHIPPED)** | **79.2 / 81.7 / 34.2** | **35.4 / 15.8** | 3.3 / 1.7 | 0 | 82.5% |

With the shipped ghost every pre-registered criterion PASSES: S 79% >= 70;
S minus UNTR S = 44 >= 20; G 34% is in [15, 60] and <= S - 20; G minus UNTR G
= 18 >= 15 (z 3.96); CERT G > OFF G. Per line (S / G): ladder 90 / 42.5,
ring 66.7 / 26.7, balanced 95 / 40. NB the W1 UNTR arm is a Genesis bud before
any W1 training: the ladder line's untrained buds are certification-grade
frozen (UNTR ladder S 93.8, G 43.8 — the §11 "founder certifies frozen"
result); ring and balanced untrained buds are not (S 2.5 / 10, G 0 / 2.5).
The gradient is where the skill is.

**W2 = `_buildVenturi(day salt)`**, ghost W2.CERT.ladder.0 (calibration pick,
SHIPPED): CERT S 73.0 / G 28.0; UNTR 7.1 / 0.0 (z 10.6 / 6.7); OFF(W1) 4.3 /
0.7; BLANK 0; ghost finishes 96%. Every criterion passes — BUT FLAG (READ
FROM CODE): the venturi generator has only 6 distinct outputs (1 goo bit x 3
start rows) and W2's 4 rungs + Trial already use that family, so a "fresh"
venturi draw is nearly always a track the bud trained on. W2 needs a wider
venturi generator (ring size / lane positions) before a family daily is a
real transfer test.

**Recommendation (not built — a contract change for the dailies lane):** add
a `family` byte to `DailyMazeSpec` (0 = today's maze; 1 = lead-in ladder
draw; 2 = venturi draw once widened) and a pure tile-bytes port of the
WorldBuilder painters into WorldMazeGen, branched in `WorldDailyMaze.roll`
(the solvable / alias gate stays). Appending the field keeps every stored
spec and the demo's maze port byte-exact for family 0. The other fix —
teach mazes in the curriculum (maze rungs before the Trial) — is unmeasured.

W3-W6 have no family generator (hand-authored rungs), and their blockers are
upstream: W3/W4 cannot be certified by NN (§1.1), W5/W6 need the NN
plot/carry sense fix (§1.5).

### 1.5 An NN sensor bug blocks W5 (and blunts W6) — READ FROM CODE

The plot / carry "work ahead" sense writes flag value 7 into the 4-nibble
route key (QRulesV1, plot and carry blocks of the key builder). The NN
decoder maps a direction's flag to column `d*7 + flag`
(`QBrainLib.activeFromHash` / `activeFrom`), which has room for flags 0..6
only. Flag 7 in direction d therefore activates `(d+1)*7 + 0` = **the WALL
column of the next direction** (for d = 3: column 28, a world channel), and
direction d loses its own flag column. An NN pet sees "item / plot / deposit
ahead UP" as "wall DOWN". (The holding bit, key bit 16, is ignored by the NN
decoder: known, deferred in w5-delivery-world.md (e).) Measured symptom: 0/7
NN buds certify W5 after 2400 races each (trial 0-3 vs bar 12; tabular
INTENDED scores 16-20); W6 NN certification is weak-bar frozen luck for the
ladder line and the W6 maze daily is BLANK-level. Fix (owner decision): give
flag 7 its own column (for example the direction's road column plus a
dedicated "work" column from the reserved 57-71 band). It changes NN
behavior on plot/carry tracks, so it must ship as a pinned rules version
(research/rules-modules.md §7.1) to keep existing worlds and the demo
byte-exact. Not built.

### 1.6 Shared items / plots (owner question 2)

On the registered mazes the question does not bind yet: 82-98% of the W5/W6
head-to-heads are 0-0 ties (nobody scores). It was measured where buds DO
score: each world's never-trained Trial track, raced with the exact daily
cfg, both car orders, 20 seeds (`test_fair_w5/w6`).

**W6 Farm (NN, shared plots).** Solo harvests/race: CERT 3.61 (ladder 2.1,
ring/balanced 4.2-5.0), UNTR 1.11, OFF(W1) 1.24, BLANK 0.

| pairing | car0 wins | car1 wins | ties |
|---|---|---|---|
| CERT vs CERT (equal class, both orders) | 42.9% | 42.4% | 14.8% |
| CERT (car0) vs UNTR | 74.7% | 22.4% | 2.9% |
| UNTR (car0) vs CERT | 25.3% | 71.3% | 3.4% |
| CERT vs BLANK, either order | 100% for CERT | | |

The stronger bud (solo gap >= 0.25) wins 86.7% of decided races. Against the
shipped W6 ghost (ring.2) as car 1: CERT 28.3%, UNTR 15.7%, BLANK 0%. Every
pre-registered sharing criterion passes: shared plots are a skill check.

**W5 Delivery (TABULAR reference — no NN pet scores, §1.5).** 6 buds raised
engine-direct on R0/R1/R2 (300/1100/1100, the W5DeliverySim INTENDED split)
from blank tabular brains; 4 reach the bar (trial 17-20), 2 do not (10).

| pairing | car0 wins | car1 wins | ties | pickup majority = winner |
|---|---|---|---|---|
| CERT vs CERT | 42.9% | 57.1% | 0% | 240/240 |
| CERT (solo 1.94/race) vs FAIL (1.00), both orders | CERT 45.6% as car0 | CERT 54.4% as car1 | 0% | 320/320 |
| CERT vs UNTR, either order | CERT 96.7-99.2% | | | 443/470 |

Sharing turns W5 into a RACE TO THE ITEMS, not a delivery-skill check: a
certified bud that delivers twice as much solo is a coin against a
half-skilled one (the 45.6 / 54.4 split is the car-order effect only — car 1
runs at the ghost's eps 3), and the pickup majority decides 100% of decided
races. It still separates "can deliver" from "cannot" (97-99%).

**Recommendation.** KEEP SHARED plots on W6 (measured skill-preserving). W5:
PER-CAR ITEMS. Engine design (describe, not build): `itemPresent` becomes per
car (`nCars x cells`, allocated only when carryEnabled; a pickup clears only
the picker's layer); the carry route sense reads the observer's own layer;
replay / snapshot write the per-car layers; deposits stay shared (never
consumed). Each car then runs its own delivery loop and the tally compares
delivery skill, as W6 measured. Ship as a pinned rules version (it alters
carry races).

## 2. Ghosts (owner ask 3)

Picked on calibration days disjoint from the measurement days, exported with
`scripts/dailies-ghosts.py` to `script/data/daily-ghosts.json`, registered by
`script/RegisterGhosts.s.sol` (core `script/GhostImport.sol`; carId
0x6D6C0000 + world index; `registerDailyGhost` only — wagering is economics
and refuses mode worlds anyway). `test/RegisterGhosts.t.sol` (default
profile, 2 tests, green): import after deploy, byte-exact words,
dailyGhostOf set, absent worlds stay solo, a real `claimDaily` races the
imported ghost head-to-head and leaves its brain unmutated.

| world | ghost (NN kind 2, certified) | recommended family daily | today's maze |
|---|---|---|---|
| W1 | W1.CERT.ladder.0 (ladder line, certified frozen, trial 520) | CERT G 34% vs S 79%; UNTR G 16% | ~0 (nothing finishes) |
| W2 | W2.CERT.ladder.0 (520 W2 races, trial 307) | CERT G 28% vs S 73%; UNTR G 0% | 0 |
| W6 | W6.CERT.ring.2 (120 races, trial 41) | Trial arena: CERT 28%, UNTR 16%, BLANK 0 | CERT G 10% (BLANK-level) |
| W3 / W4 | none — no NN pet can certify (kind 2) | | |
| W5 | none — no NN pet can certify (§1.5) | | |

Before this lane NO campaign world had a daily or wager ghost registered by
any script (every daily ran solo). W3/W4/W5 stay solo on purpose: a ghost
that never finishes / never scores makes the ghost tier pay for the base
objective (any finisher "beats" it).

## 3. Pre-registration scorecard

- P1 (ring/balanced do not certify W1): REFUTED for ring (3/4); balanced 1/4.
- P2 (W1 certified solo 40-80% on the maze): REFUTED, 4.2%. Family draw: 79%.
- P3 (W2 hardest racing daily): confirmed on the maze (0%).
- P4 (no NN certifies W3/W4): confirmed, structural. Kind-2 finishes the W3
  maze >= 30%: REFUTED (0-0.8%). W4 <= 20%: confirmed (0.7%).
- P5 (NN certifies W6; < 50% certify W5): confirmed (7/7; 0/7); mechanism
  found (§1.5).
- P6 (certified G 20-45% on racing worlds): maze REFUTED (0-4%); family draw
  W1 34%, W2 28%.
- P7 (equal mirror ~50%; pickup majority decides >= 80% on W5): W6 43/42 +
  15% ties, W5 43/57; majority decides 100%. Confirmed.

Declared deviations: the COLLAPSED (over-trained) arm was not run (the W1
FAIL arm shows the collapse anyway: 5 buds trained to all-DNF). W5's
fairness population is tabular (no NN pet scores on W5). The W1 ghost was
chosen among three candidates AFTER the first family run (the calibration
pick gave G 15.8%, at the edge of the band); all three are reported.

## 4. Owner flags

1. The dailies v2 mazes are unwinnable for the certified NN population on
   every world (0-14%), and no spec inside the bounds fixes it. Do not set
   daily rewards from the maze dailies. Adopt the family-draw daily (W1
   measured; W2 needs a wider generator) or teach mazes in the curriculum.
2. W3/W4 cannot be certified by any NN pet: no player-facing promote (kind
   2 -> 3) exists. Their Trials, dailies and ghosts are closed to the
   product population.
3. The NN flag-7 decoder alias (§1.5) blocks W5 NN certification and
   degrades W6. It needs a rules-version-pinned sensor fix.
4. The W6 bar 20 (tabular-measured) passes untrained NN ladder buds frozen
   (trial 20-22). An NN re-measure of the W6 bar is due.
5. Shared items make the W5 ghost race a race to the items; per-car items
   recommended (§1.6). W6 shared plots are fine.
6. Training can destroy a frozen-certifiable ladder bud (5 W1 buds went to
   all-DNF in 1600 races); a "trial first" UI nudge matters.

## 5. After the fixes (2026-09-30): sensor fix, per-car items, family-draw dailies

Owner priority unchanged: NN brains (kind 2+) on the real product path.
Nothing is deployed, so the fixes change rules v1 directly (no new pinned
version); DemoParity stays byte-exact with every change mirrored in
demo/engine.js.

### 5.0 Pre-registration (written BEFORE any §5 measurement run)

Only builds and the regression / parity tests (§5.1) had run when this was
written.

Engine changes (READ FROM CODE once landed; §5.1):
- WORK sense: route flag 7 now decodes (QBrainLib.activeFromHash / activeFrom)
  to the direction's Normal column d*7+4 PLUS a per-direction WORK column
  59 + 4d (the flag-5-only Tier-C bucket-3 slot of the same direction —
  exclusive by construction). No longer aliases onto the next direction's
  wall column.
- HOLD sense: the carry holding bit (hash bit 16) lights col 57 for NN brains.
- PER-CAR ITEMS: under ACTOR deliver credit each car has its own copy of the
  items (one tile layer per car); TEAM credit keeps one shared layer. Solo
  races are byte-identical.
- FAMILY-DRAW DAILIES: DailyMazeSpec w == 1 marks a family draw, h = family
  (1 ladder, 2 widened venturi, 3 hurdle ladder, 4 crate ladder/wall,
  5 delivery corridor, 6 farm field); WorldFamilyGen draws a fresh track per
  (world, day); the campaign presets (DailySpecs.registerAll) switch to them.

Predictions / pass criteria (judged by the §0.3 criteria where they apply):
- Q1 Genesis invariance: the three Genesis lines' starters drive W1/W2
  byte-identically before and after (replayHash digest over a training block
  + Trials + head-to-heads). PASS = identical digest.
- Q2 W5 certification: >= 90% of the NN buds of all 3 lines (W1-certified,
  branched into W5 on the product path) certify W5 at bar 12 within 2400
  races. Prediction: PASS for all lines (the sense was the blocker). If
  < 90%: tune the W5 curriculum (rung order / budget) or bar, measured.
- Q3 W5 bar with NN (#32 grind, 40 rotating-seed Trials per arm): a bar
  exists at which every trained arm passes >= 38/40 and every control
  (UNTR branch-in, BLANK, MEM = R0-only memorizer, OFF = W6-certified) passes
  0/40. Prediction: 12 still separates (NN trained 14-20, controls <= 5).
- Q4 W6 bar with NN: bar 20 passes untrained NN buds (§1.1 flag 4);
  prediction: after the sense fix trained NN buds score >= 35 and a bar in
  (untrained max, trained min) exists, likely 28-32.
- Q5 per-car items, W5 head-to-head (Trial track + the family daily, both
  car orders): SELF mirror (a brain vs its own clone) 50 +- 12% of decided
  races; certified vs untrained >= 80% for the certified car in either seat;
  certified vs certified: the higher-solo bud wins >= 60% of decided races;
  the pickup majority no longer decides ~100%.
- Q6 family-draw dailies, certified NN arms (per world; W3/W4 excluded until
  kind-3 promotion reaches the product path): S >= 70% (W1/W2 finish;
  W5/W6 >= 1 event), S - UNTR S >= 20 points, G in [15, 60] and <= S - 20,
  G - UNTR G >= 15. Prediction: W1 reproduces §1.4 (S ~80, G ~34); widened
  venturi W2 S 55-75 (bigger / mirrored rings are partly new states),
  G 20-35; W5 S >= 85, G 20-45; W6 S >= 70, G 20-40.

### 5.1 Engine changes as landed (READ FROM CODE)

Rules v1 was changed in place (nothing is deployed). Every change is mirrored
in demo/engine.js, and DemoParity stays byte-exact: 8/8, plus the world-maze
parity over 12 presets (6 mazes + 6 families x 40 days).

- **Sensor fix** (QBrainLib.activeFromHash / activeFrom): flag 7 -> d*7+4
  (Normal) + WORK col 59+4d; hash bit 16 (holding) -> HOLD col 57, de-duped
  against Tier C. test/SenseFix.t.sol checks decode invariance exhaustively
  over every non-flag-7 hash. The **Genesis W1/W2 digest is identical before
  and after** (`0xe6287c1d...58f6b`, recorded on the pre-fix engine) — Q1 PASS.
- **Per-car items** (QRaceRunner alloc, QRulesV1.itemLayer / itemsLeft):
  one item layer per car under ACTOR credit, one shared layer under TEAM.
  Solo races are byte-identical.
- **WORK DONE** (QRulesV1): a car with empty hands and an empty item layer
  finishes, and the loop breaks when every car is done. QRaceRunner._allDone
  (chunked races) matches it (test_resumable_matches_runRace_carry_work_done).
- **Pickup hindsight credit** (BrainLearner / TDLearner.pickupCredit): a
  delivered item pays deliverReward/2 to its pickup step (ACTOR credit).
- **P1 stamp** (p1Wall): kinds 0-2 drop the final-tick hitWall stamp in
  EVENT_COUNT races. The stamp was the destabiliser: the JS proto certifies
  24/24 and 48/48 without it, and erratically with it.
- **Delivery tie-break** (rankCars, DailyRaceLib.score): on equal deliveries
  the car that was done first ranks higher, and an equal non-zero count beats
  the ghost.
- **Kind-3 masked training** (QBrainLib._senseRowsOnly, trainStepMLP9): a
  FROZEN action's TD error trains only the verb-sense W1 rows (cols 28-32).
  This is the W3 fix (§5.5). The promote-time prior that was asked for was
  built and measured first, and it does NOT work (§5.5).
- **Family-draw dailies** (DailyMazeSpec FAMILY_W = 1, h = family 1..6;
  WorldFamilyGen): WorldDailyMaze keeps the first solvable family candidate.
  The encoding is in-band, so there is no struct or ABI change. After the
  2436aa9a merge the families draw the worlds' CURRENT generators:

  | family | generator | world |
  |---|---|---|
  | 1 | FlowTracks KIND_TRIAL | W1 |
  | 2 | venturiTiles | W2 |
  | 3 | KIND_HTRIAL | W3 |
  | 4 | KIND_CTRIAL | W4 |
  | 5 | lane ladder | W5 |
  | 6 | farm field | W6 |

  PocketGP's DailyMazeGolden is unchanged.
- **W5 content** (WorldBuilder._buildW5Lane, WorldFamilyGen.laneLadder):
  necked speed-ladder lanes, with the item / deposit on the fast or slow lane
  head. The rungs are R0 + 4 lanes, the Trial is an explicit lane ladder, and
  the **bar is 14**. The old fork content was unlearnable for NN (0/7 even
  after the sense fix).
- **W6 bar 32** (ContentBuilder.FARM_TRIAL_BAR_X10).

Sizes (`forge build --sizes`, runtime bytes against the 24,576 limit; none
is over):

| contract | runtime | margin |
|---|---|---|
| QRulesV1 | 23,930 | 646 |
| BrainStore | 23,510 | 1,066 |
| WorldLoops | 21,540 | 3,036 |
| WorldDailyMaze | 20,819 | 3,757 |
| WorldCampaign | 20,059 | 4,517 |
| QRaceRunner | 19,570 | 5,006 |
| TDLearner | 12,012 | 12,564 |
| BrainLearner | 10,906 | 13,670 |

### 5.2 W5 / W6 certification and bars (NN, product path)

- **W5 certification.**
  - Pre-merge population (raise4): **7/7** NN buds certify at bar 14
    (ladder 3, ring 3, balanced 1), in 120-920 races.
  - Post-merge (raise5, gated W1, K = 4 per line): **9/9** W1-certified buds
    certify W5.
  - Q2 PASS at bar 14 on the new content. DEVIATION: the content and the bar
    changed after pre-registration, which assumed the old fork content at
    bar 12.
- **W5 grind** (#32, 40 rotating-seed Trials per arm) — Q3 PASS at 14, not 12
  (the bar was re-set mid-gap):

  | arm | mean x10 | at bar 14 |
  |---|---|---|
  | certified | 17-20 | **40/40** |
  | controls (UNTR, BLANK, MEM, OFF, fixed-budget TRN) | max 11-12 | **0/40** |

- **W6 grind** — Q4 PASS (predicted 28-32):

  | arm | score | at bar 20 (old) | at bar 32 |
  |---|---|---|---|
  | controls | max 28 (untrained ring.3 scores 20-28) | untrained ring.3 passes **40/40** | **0/40** |
  | skilled | min 36 (cluster 41-50) | — | **40/40** |

### 5.3 Per-car items / plots: fairness (Q5)

Trial arena, both seats (raise4 population):

| matchup | result | criterion |
|---|---|---|
| SELF twin (a brain vs its own clone) | car0 beats 48.9% | PASS |
| CERT vs CERT | car0 beats 43.8-45.1% | — |
| CERT vs UNTR | CERT beats 96.9-97.3% as car0; UNTR beats CERT 1.4-1.7% as car0 | PASS |
| higher-solo bud vs lower | wins 99.8% of decided races | PASS |
| W6 shared plots: SELF | 40% beats, 11% ties | — |
| W6 shared plots: CERT vs UNTR | 73% vs 5% | — |
| W6 shared plots: stronger vs weaker | wins 92.5% of decided races | — |

W5 family DAILY (raise5, 20 days):

| matchup | result |
|---|---|
| CERT(car0) vs UNTR | CERT beats 77.8% (25% ties) |
| UNTR(car0) vs CERT | UNTR beats 13.9% |
| CERT vs CERT | car0 beats 45.6% |
| pickup majority == winner | 112/135 (was ~100% with shared items) |

The "certified >= 80% in either seat" criterion is MET on the Trial arena. It
is MISSED narrowly on the daily (77.8%); ties account for the gap.

### 5.4 Family-draw dailies, post-merge (Q6)

The raise5 population comes from DailyDifficultySim stage 1 with the gated
protocol: train 16 + probe until graduated, a per-rung budget, then up to 5
Trials; K = 4 per line, DD_B1 = 800.

| world | W1 | W2 | W3 | W4 | W5 | W6 |
|---|---|---|---|---|---|---|
| certified | 9/12 | 9/9 | 6/9 | 8/9 | 9/9 | 9/9 |

The W3 count has no lives in the harness; §5.5 has the campaign numbers.
Stage 2 races 20 days per world on the REGISTERED family presets
(DailySpecs.registerAll), both solo (S) and against the ghost (G).

| world (family) | ghost | CERT S / G | UNTR S / G | OFF S / G | verdict |
|---|---|---|---|---|---|
| W1 flow Trial | ring.0 | 100 / 18.8 | 7.5 / 0 | W2 0 / 0 | PASS |
| W2 venturiTiles | ring.1 | 97.5 / 35.6 | 0 / 0 | W1 0 / 0 | PASS |
| W3 hurdle flow (HTRIAL) | ring.2 (kind 3) | 99.0 / 42.0 | 22.2 / 8.9 | W1 0 / 0 | PASS (small family) |
| W4 crate flow (CTRIAL) | balanced.3 (kind 3) | 100 / 36.4 | 86.1 / 35.0 | W1 74.4 / 31.1 | **FAIL: not skill-selective** |
| W5 lane ladder | ladder.0 | 90.0 / 20.0 | 56.1 / 3.9 | W6 15.6 / 1.1 | PASS (G gap 16.1) |
| W6 farm field | ring.1 | 100 / 35.6 | 15.6 / 0.6 | W5 16.1 / 2.2 | PASS |

BLANK is 0 / 0 on every world.

W1 ghost DEVIATION. The pre-registered pick (the best certified solo on
calibration days, balanced.0) gives G 10.6, below 15. W1-certified buds
finish in near-identical steps, so beating the best one takes a strict step
win. The alternatives:
- ring.0 (one calibration DNF): G 18.8.
- ladder.2: G 58.8.

ring.0 shipped: it is the harder pick that meets every criterion.

W4 is not skill-selective. An untrained W1-certified bud, and a W1 CERT
racing off-world, already drive the crate flow family at 74-86%. They beat
the ghost as often as a W4-certified bud does, because the crates can be
driven around within 40 ticks. This is content-lane work (the W4 family is
used as-is). The shipped ghost is still a certified W4 bud.

Family sizes: HTRIAL has only 18 distinct layouts and CTRIAL 36, so the W3 /
W4 dailies largely replay Trial-pool draws.

### 5.5 W3 through the gated curriculum (coordinator ask)

- **Promote-time verb prior (the ask):** built in test/JumpPriorSim.t.sol and
  MEASURED INSUFFICIENT, so it is not shipped. Neither variant made greedy
  jump:
  - an elementwise-max JUMP head prior gave jump q ~80k against movement
    132k at the pre-hurdle dead end;
  - sense-row priors were wrong-signed or not dominant.
- **Learner fix instead** (kind-3 masked training, §5.1): a frozen action's
  TD error still trains the verb-sense rows, so the dead-end observation's
  value falls to the jump's value. In JumpPriorSim, R0 goes from DNF to 4
  steps and W1 driving is unchanged (the frozen heads are byte-exact).
- **CampaignPathSim** (on-chain gated curriculum, 3 lines x 3 seeds, W1 ->
  W3 / W4 on as-is content):

  | world | certified | notes |
  |---|---|---|
  | W1 | **9/9** | 1-6 lives |
  | W3 | **8/9** | 48-96 races, 1 life; one balanced seed fails rung 0 in all 9 lives |
  | W4 | **9/9** | |

- **raise5** (no lives): W3 6/9, W4 8/9.

### 5.6 Scorecard vs the pre-registration

| Q | result |
|---|---|
| Q1 Genesis invariance | PASS (identical digest) |
| Q2 W5 >= 90% | PASS 7/7 and 9/9 — after the content + bar change (deviation) |
| Q3 W5 bar | PASS at 14, not 12 |
| Q4 W6 bar | PASS at 32 (predicted 28-32) |
| Q5 fairness | PASS on the Trial arena; daily CERT-vs-UNTR 77.8% (just under 80) |
| Q6 dailies | W1 / W2 / W5 / W6 PASS (+ W3); W4 FAIL (content) |

Deviations:
- The W5 content (lane ladders), the W5 bar of 14, and the WORK DONE, pickup
  credit and P1 rules were added after pre-registration, because the sense
  fix alone left W5 at 0/7.
- The W1 ghost pick rule changed as described in §5.4.

### 5.7 Flags

1. Family dailies are encoded in-band (w == 1, h = family) rather than as a
   struct field. This avoids changing every registration selector and UI
   tuple. The encoding is safe to reserve because a w == 1 maze was never
   valid.
2. WorldFamilyGen (src) imports script/FlowTracks.sol, which crosses layers.
   It stays that way so the dailies draw exactly the curriculum generator.
3. The W4 crate daily does not separate skill (§5.4).
4. The W3 / W4 daily families are small (18 and 36 layouts).
5. One balanced seed fails W3 rung 0.
6. The kind-4 masked path is unchanged.
7. The W5 UI copy says "strictly more events" and needs the tie-break
   wording ("equal deliveries: first done wins").
8. The kind-3 ghosts (W3 / W4) race frozen, so ghost import needs no mask.

## 6. 2026-10-02 content lane: new W2-W4 families, ghosts re-picked, dailies re-measured

The family dailies now draw the new curriculum families (`WorldFamilyGen`):
- family 2 = `FlowTracks.KIND_STRIAL`, the W2 speed Trial family, about
  3,000 layouts;
- family 3 = `KIND_HTRIAL2`, 1,053 layouts (was 18);
- family 4 = `KIND_CTRIAL2`, 1,512 layouts (was 36).

This resolves flag 4 above. Families 1, 5 and 6 are unchanged. The demo
mirrors are in `demo/engine.js` (`flowProgram2`, familyGen 2/3/4); 3,300
draws gave 0 mismatches, and the FlowTracks twin pins are in
`test/FlowTracks.t.sol`.

**Pre-registration** (written before any run; scratch `w26/PREREG.txt`):
- **Pick:** on calibration days 20800-20809 with the calibration
  population (PathSim seeds 0-39). Candidates are the first 4 certified
  buds per line. Rule: ghost solo >= 80%, UNTR G <= 5%, OFF G <= 10%, then
  CERT G closest to 30%.
- **Confirmation:** on held-out days 20810-20829 with the held-out
  population (seeds 300-339; W2: 500-539).
- **Target band:** CERT G 20-40%, UNTR G <= 5%, OFF G <= 10%, CERT S
  >= 85%. A world whose UNTR S >= 50% is flagged as a non-skill solo daily.
- **Arms:** CERT is certified in the world. UNTR is the W1-certified parent
  budded in untrained (W1: a Genesis starter). OFF for W1 is W2-certified;
  for W2-W4 it is the W1-certified parent; for W5 it is W6-certified; for
  W6 it is W5-certified. BLANK is a random kind 2.

**Held-out results** (S = solo claimDaily %, G = beat-the-ghost %):

| world | ghost | CERT S / G | UNTR S / G | OFF S / G | BLANK S / G |
|---|---|---|---|---|---|
| W1 | W1.CERT.ladder.1 | 99.9 / 26.0 | 18.5 / 0.2 | 100 / 49.2 | 0 / 0 |
| W2 | W2.CERT.ladder.2 | 97.8 / 32.2 | 81.2 / 4.5 | 81.0 / 3.5 | 0 / 0 |
| W3 | W3.CERT.balanced.2 (kind 3) | 97.3 / 50.3 | 3.5 / 1.5 | 0 / 0 | 0 / 0 |
| W4 | W4.CERT.ladder.2 (kind 3, fallback) | 98.5 / 32.6 | 11.2 / 10.7 | 1.3 / 11.3 | 0.5 / 0 |
| W5 | W5.CERT.balanced.5 (fallback) | 100 / 28.6 | 73.2 / 6.2 | 13.5 / 0.3 | 0 / 0 |
| W6 | W6.CERT.balanced.1 | 99.6 / 43.7 | 10.7 / 4.7 | 9.7 / 1.3 | 10.5 / 0 |

Every ghost had 100% solo on held-out days. The calibration-day candidate
tables are in research/campaign-trials.md §20, and the data is in
`script/data/daily-ghosts.json`. `test/RegisterGhosts.t.sol` is
data-driven, so it needed no code change.

**Verdicts.**
- **CERT S >= 85%:** every world passes.
- **CERT G in 20-40%:** W1, W2, W4 and W5 are in band. W3 (50%) and W6
  (44%) are above it. For W3, every calibration candidate was at 44-53%.
  For W6, CERT G drifted +14 points from calibration to held-out.
- **UNTR G <= 5%:** W4 (10.7%) and W5 (6.2%) fail. No calibration
  candidate met the rule in either world, so both ghosts are declared
  fallbacks: the lowest UNTR G with CERT G in band. In W4, an untrained
  bud follows the ghost through crates the ghost shot.
- **OFF G <= 10%:** W4 fails (11.3%). W1's OFF arm is not off-world under
  lineage retention, because W2 buds keep W1 by design. W1's OFF filter
  was dropped as a declared deviation.
- **Non-skill solo dailies:** W2 (UNTR S 81%) and W5 (73%). There only
  the ghost tier separates skill.

## 7. Lane ghosts-dailies (2026-10-04): every ghost re-picked on the integrated tree, skill-testing solo dailies — PRE-REGISTRATION

Written before any ghost-pick, design-search or held-out run of this lane
(commit order is the audit trail). Base: the integrated tree bcbb737a (W1b,
W2 SPEED, W3/W4 v2 with the C11 learner, W5/W6 on the flow convention with
W1 retention armed). Every world's certification, content or learner moved
since §6, so all six ghosts are re-picked.

### 7.0 What ran before this section (declared)

- **Populations** (twin = scratch `gd/`: the `w56` harness, line-identical
  to CampaignPathSim, on this worktree's demo/engine.js). W1-certified
  parents: calibration PathSim seeds 0-39 per line (120/120 certified; the
  `w26/pop/calib.json` brains, re-derived byte-identically on this tree for
  3 seeds), held-out seeds 700-739 (119/120; `w56/pop/h7.json`, likewise).
  Each parent is raised on the real product path (budFromBud with W1
  lineage, the documented player: train 16 + probe, CAP 800, 8 lives,
  retain(W1) where armed, <= 5 Trials):

  | world | calibration certified (l / r / b of 40) | held-out certified | training races to certify (cal q25 / med / q75, range) |
  |---|---|---|---|
  | W2 | 39 / 38 / 38 | 39 / 37 / 36 (of 40 / 40 / 39) | 480 / 736 / 1,200 (96-4,928) |
  | W3 | 38 / 39 / 38 | 39 / 40 / 35 | 48 / 80 / 144 (48-944) |
  | W4 | 35 / 36 / 36 | 33 / 38 / 33 | 80 / 96 / 176 (48-2,624) |
  | W5 | 40 / 39 / 37 | 39 / 40 / 37 | 256 / 608 / 1,552 (64-5,840) |
  | W6 | 18 / 25 / 10 | 22 / 26 / 6 | 496 / 1,008 / 1,728 (16-5,968) |

  The W5 / W6 held-out counts equal campaign-trials.md §24.2 bud for bud
  (same seeds, same engine path).
- **A current-state SOLO diagnostic on CALIBRATION only** (days 21000-21029,
  the registered family dailies, no target; arms as in §7.1):

  | world | CERT S | UNTR S | OFF S | MEM S (per rung) | BLANK S |
  |---|---|---|---|---|---|
  | W1 | 99.7 | 4.1 (Genesis starter) | — | 0.3 / 13.6 / 11.1 | 0 |
  | W2 | 98.0 | **62.2** | **54.4** | 12.8 / 10.6 | 0 |
  | W3 | 93.4 | 0.0 | 0.0 | 72.8 / 59.4 / 80.0 | 0 |
  | W4 | 99.5 | 8.1 | 8.6 | 46.1 / 78.3 / 74.2 | 0 |
  | W5 | 95.3 | **38.3** | **38.1** | 23.3 / 33.3 | 0 |
  | W6 | 99.8 | 9.9 | **21.3** | 18.6 | 0 |

  While reading it I also SAW (declared): the W2 time-multiple grid of §7.3
  on the current family (CERT 79.4 / UNTR 12.4 at 1.3x, 92.8 / 28.4 at
  1.4x), a per-day W2 breakdown (certified buds miss 1.3x mostly on days
  whose 13-stride boost-vs-road junction has its boost lane EAST — the
  campaign-trials.md §16 C4 transfer gap; ~95% on the other days), and W6
  at a 2-harvest minimum (CERT 95.4 / UNTR 0.2 / OFF 6.4). No ghost was
  raced, and nothing ran on held-out seeds or days.

### 7.1 Arms, days, populations

- **CERT**: the world's certified buds (all of them), loaded under their
  real WC.bud carIds. **UNTR**: the W1-certified parent budded in (product
  `budFromBud`, promoted to kind 3 on W3 / W4), never trained (W1: a
  Genesis starter budded into W1). **OFF**: certified buds of a world that
  is neither this one nor an ancestor — W2 <- W5 + W6, W3 <- W4, W4 <- W3,
  W5 <- W6, W6 <- W5. W1 has NO off-world arm: every later world keeps W1
  by design (retention), so "off W1" does not exist (§6 note 1). **MEM**:
  single-rung memorizers — the UNTR branch-in drilled 2,400 races on ONE
  rung (engine-direct train on that lesson), 4 per line per rung.
  **BLANK**: a random kind-2 brain budded in (kind 3 on W3 / W4), 4 per
  line. UNTR / OFF: 10 per line (per source world).
- **Days**: CALIBRATION 21000-21029, HELD-OUT 21100-21129 (30 each, never
  used by any lane). Calibration arms come from the calibration population,
  held-out arms from the held-out population.
- **Races** (twin, byte-exact engine): SOLO = WorldLoops.claimDaily's race
  (bud eps 4, the day's family track, the world's mode and tick budget,
  seed keccak("WL.daily", world, day, ·)); G = the daily WAGER's settle race
  (the bud's frozen clone at its chain carId "WL.dwager" as car 0, eps 4,
  vs the ghost at 0x6D6C0000 + world, eps 3, contact on, Lane Blotto,
  noLearnMask 3), beat = DailyRaceLib.score; the per-bud seed stands in for
  the future blockhash.

### 7.2 Pass criteria, judged on HELD-OUT (all six worlds)

Solo daily (S = the registered solo objective, target included):
- **S1** CERT S >= 85%.
- **S2** UNTR S <= 20% and OFF S <= 20% (each pooled over lines).
- **S3** BLANK S <= 5%.
- **S4** (reported, flagged not failed) MEM S per rung arm; flag at >= 50%.
  Prior: W3 / W4 memorizers are verb generalists (campaign-trials.md §17,
  §22.12 flag 5), so W3 / W4 flags are expected.

Ghost race (G = beat-the-ghost rate of the daily wager race):
- **G1** CERT G in [20, 40].
- **G2** UNTR G <= 5.
- **G3** OFF G <= 10 (W1: no OFF arm).
- **G4** BLANK G <= 2.
- **G5** the ghost meets the solo objective on >= 80% of held-out days.
- Reported: MEM G, per-line CERT G, the ghost's training depth.

### 7.3 Solo design search (CALIBRATION only; worlds failing S1-S2 there: W2, W5, W6)

W1, W3 and W4 pass S1-S3 on calibration with the current daily and keep it
unchanged. For the others, every candidate below is scored on calibration;
feasible = CERT S >= 90, UNTR S <= 15, OFF S <= 15, BLANK S <= 5 (5-point
margins under S1 / S2); objective = max CERT S - max(UNTR S, OFF S); within
2 points the earlier-listed candidate wins (least change). If nothing is
feasible: the objective's best, shipped with an owner flag.

- **Mechanism, racing worlds: a solo TIME TARGET** — CommunityLoops' creator
  option (targetMultBps) mirrored in WorldLoops for campaign worlds: the
  solo daily counts only if the bud finishes within ceil(optimalTicks x
  mult / 10,000) of the day's track (CurriculumLib.optimalTicks, the Trial's
  bar function). EVENT_COUNT worlds: the same setting is the per-race event
  MINIMUM (WorldCampaign's EVENT_COUNT probe convention). The ghost wager is
  unchanged.
- **W2** (racing): family x multiple, multiples {1.10, 1.15, 1.20, 1.25,
  1.30, 1.40, 1.50, 1.75, 2.00}x; families F2a = the registered STRIAL
  daily; F2b = SDAILY: the STRIAL program with every 13-stride
  boost-vs-road junction's boost lane on the WEST (the side the W2 lesson
  teaches; §16 C4: certified buds do not read the east side). Within 2
  points the larger multiple wins, then F2a.
- **W5** (EVENT_COUNT delivery, one item per draw, so a minimum above 1 is
  impossible): families at >= 1 delivery, 44 ticks: F5a = DTRIAL (current,
  each head on a random lane); F5b = DMIX: the DTRIAL program with the item
  and the deposit on OPPOSITE lane types (fast-lane head / road-lane head,
  which at random) — neither "always fast" nor "always road" delivers, only
  reading the lit lane does; F5c = DROAD: both heads on the road lane.
- **W6** (EVENT_COUNT harvest): minimum harvests {1, 2} on the registered
  FTRIAL daily (2 = both plots of the draw).

### 7.4 Ghost pick (CALIBRATION days, CALIBRATION population; after 7.3 is fixed)

- **Candidate pool: EVERY certified calibration bud of the world** — all
  three lines, every training depth (certified after 16 to ~6,000 training
  races), 53-120 per world (§6 used 4 per line).
- **Rule:** ghost meets the solo objective on >= 80% of calibration days;
  UNTR G <= 3; OFF G <= 5; BLANK G <= 2 (margins under G2-G4); then CERT G
  (the candidate excluded from the CERT arm) closest to 30; within 1 point,
  the lower max(UNTR G, OFF G). If none passes the filters (declared
  fallback): minimize (UNTR G - 3)+ + (OFF G - 5)+, then |CERT G - 30|.
- Reported per world: CERT G by training-depth tercile of the candidates.

### 7.5 Chain confirmation

- **C1** (sims profile): a subset of the held-out races (every world's
  ghost vs CERT / UNTR / OFF buds, solo + G, >= 100 races per world) run on
  chain with the twin's car ids and seeds: 100% identical per-race outcomes.
- **C2** (default profile): WorldLoops.claimDaily under a registered target
  pays iff the objective is met within the target (both sides of the bar),
  the registration path (DailySpecs / DailiesSetup / RegisterDailies)
  registers it, and RegisterGhosts imports the new ghosts byte-exact.
- Invariants: DemoParity 8/8 + world maze byte-exact; every runtime
  < 24,576 B; the default suite green.

### 7.6 Predictions

- W2: no multiple on F2a is feasible (CERT reaches 90 only above ~1.38x,
  where UNTR is above 25); F2b at 1.3x is feasible (CERT ~95, UNTR ~10).
- W5: F5b feasible (UNTR <= 10), F5c weaker (untrained buds sometimes take
  a lit road lane: campaign-trials.md §24.2, W5 OFF passed DSLOW probes).
- W6: minimum 2 feasible.
- Ghosts: a filtered candidate exists on W1, W2, W3, W5, W6; W4 likely
  fallback (an untrained bud follows the ghost through crates it shot, §6).

### 7.7 Addendum 1 (design search, calibration; written before any further run)

The §7.3 search ran (calibration only, commit 415b07be first):

| world / candidate | CERT S | UNTR S | OFF S | BLANK S | feasible | objective |
|---|---|---|---|---|---|---|
| W2 F2a STRIAL, best multiple (1.30x) | 79.4 | 12.4 | 3.9 | 0 | no (CERT < 90 below 1.40x; UNTR 28.4 at 1.40x) | 67.0 |
| W2 F2b SDAILY 1.20x | 89.3 | 0.7 | 0.4 | 0 | no (CERT) | 88.6 |
| **W2 F2b SDAILY 1.25x** | **92.1** | **3.8** | **1.2** | 0 | **yes** | **88.3** |
| W2 F2b SDAILY 1.30x | 93.7 | 9.4 | 3.8 | 0 | yes | 84.3 |
| W2 F2b SDAILY 1.40x | 95.3 | 21.6 | 8.7 | 0 | no (UNTR) | 73.7 |
| W5 F5a DTRIAL >= 1 | 95.3 | 38.3 | 38.1 | 0 | no | 57.0 |
| W5 F5b DMIX >= 1 | 97.0 | 33.7 | 35.1 | 0 | no | 61.9 |
| W5 F5c DROAD >= 1 | 97.8 | 72.8 | 80.7 | 0 | no | 17.1 |
| W6 >= 1 harvest | 99.8 | 9.9 | 21.3 | 0 | no (OFF) | 78.5 |
| **W6 >= 2 harvests** | **95.4** | **0.2** | **6.4** | 0 | **yes** | **89.0** |

**W2 pick: F2b SDAILY at 1.25x. W6 pick: minimum 2 harvests.** Both are the
rule's picks.

**W5: no pre-registered candidate is feasible**, and the prediction for DMIX
(UNTR <= 10) is REFUTED. Diagnosis (calibration): untrained W1 branch-ins
are not lane-type drivers — on DROAD 20 of 30 deliver on ~every day (they
take a LIT road lane), on DMIX every untrained bud delivers on 0-17 of 30
days (side / lane habits that happen to match), and their deliveries are
as fast as certified ones (done tick / optimal: median 0.97 vs 0.94), so
no time bar helps. One item per draw caps the minimum at 1. NEW CANDIDATES
(declared, added after seeing the search; the §7.3 rule is unchanged):
TWO deliveries per draw, a minimum of 2, so a non-reader's luck has to hold
four times:
- **F5d DMIX2**: lead-in, then item / deposit / item / deposit on four
  carry junctions (FlowTracks carry textures, stride 5 / 7), 1-2 jogs, no
  W1 junction; within each pair the item and the deposit sit on OPPOSITE
  lane types (the item's lane at random).
- **F5e DLANE2**: the same, every head on a random lane.
- Both at >= 2 deliveries; the tick budget rises to **64** (two pairs:
  optimal 33-49 ticks on the calibration days vs 26-43 for DTRIAL; 64 =
  1.3x the longest). Reported but not eligible: the same families at >= 1.
- If neither is feasible, the §7.3 fallback applies (the objective's best,
  owner flag).

### 7.8 Addendum 2 — the picks (calibration; written before any held-out run)

**W5 design (§7.7 candidates, calibration):** F5d DMIX2 >= 2: CERT 94.1 /
UNTR 14.9 / OFF 14.3 / BLANK 0 — feasible (objective 79.2); F5e DLANE2
>= 2: 94.6 / 18.6 / 18.2 — not feasible (UNTR). **W5 pick: DMIX2, minimum
2 deliveries, 64 ticks.** (At >= 1 both are 60-68% for untrained buds.)
Final solo designs: W1 / W3 / W4 unchanged; W2 SDAILY + 1.25x time target;
W5 DMIX2 + 2 deliveries + 64 ticks; W6 FTRIAL + 2 harvests. Built in commit
"feat(qracing): solo daily skill targets + W2 SDAILY / W5 DMIX2 daily
families" (WorldLoops.dailyTarget, FlowTracks kinds 27 / 28).

**Ghost picks** (§7.4 rule, calibration days 21000-21029, every certified
calibration bud a candidate, CERT G excludes the candidate):

| world | ghost | trained (races) | candidates / pass the filters | ghost solo | CERT G (l / r / b) | UNTR G | OFF G | MEM G | BLANK G | candidates' CERT G range | CERT G by depth tercile |
|---|---|---|---|---|---|---|---|---|---|---|---|
| W1 | W1.CERT.balanced.30 | 624 | 120 / 120 | 100 | **28.7** (27.3 / 30.5 / 28.4) | 0 | — | 2.1 | 0 | 21.5-79.9 | 42.6 / 39.8 / 42.4 |
| W3 | W3.CERT.balanced.24 (kind 3) | 160 | 115 / 115 | 100 | **39.2** (40.6 / 39.7 / 37.3) | 0 | 0.1 | 30.8 | 0 | **39.2**-64.0 | 42.5 / 43.3 / 48.5 |
| W4 | W4.CERT.ring.35 (kind 3) | 96 | 107 / **0 — declared FALLBACK** | 100 | **29.9** (28.6 / 27.3 / 33.7) | **11.3** | **10.4** | 20.0 | 0 | 29.3-81.0 | 44.7 / 47.3 / 45.4 |
| W6 | W6.CERT.ring.23 | 1,856 | 53 / 53 | 96.7 | **29.8** (28.1 / 31.4 / 29.0) | 0 | 2.8 | 2.8 | 0 | 27.9-39.4 | 32.5 / 31.7 / 34.5 |

- W3: the HARDEST of 115 certified W3 buds is beaten 39.2% of the time; no
  W3 ghost reaches the band's centre (the certified population is uniform
  on the short hurdle tracks). Picked by the rule; held-out may exceed 40.
- W4: no candidate has UNTR G <= 3 (minimum 11.3) or OFF G <= 5 (minimum
  10.4) while untrained buds finish the SOLO daily only 8.1% — the ghost's
  shots open the crate rows for the bud behind it (crates are shared race
  state). The fallback minimizes the excess. Predicted held-out G2 / G3
  FAIL for W4.
- Training depth does not make a harder ghost on any world (the terciles'
  mean CERT G are within 6 points; W3's deepest tercile is the EASIEST).
- W2 and W5 picks follow in the next addendum (their runs are still going);
  the held-out runs of W1, W3, W4, W6 start after this commit.

**W2 ghost pick** (addendum 3, before W2's held-out run): W2.CERT.ring.19
(768 training races); 115 candidates, 96 pass the filters; ghost solo
(1.25x target) 93.3; CERT G **30.1** (32.4 / 29.9 / 27.9); UNTR G 2.7; OFF
G 1.7; MEM G 0.7; BLANK G 0; candidates' CERT G 30.1-65.1; by depth tercile
42.7 / 43.9 / 40.9.

**W5 ghost pick** (addendum 4, before W5's held-out run): no candidate
passes the filters (116 candidates; the lowest UNTR G is 6.0 — an untrained
bud beats the ghost when the ghost drops a pair and it does not, or on an
equal count done first). Declared FALLBACK by the rule: W5.CERT.ring.28
(2,592 training races), ghost solo (2-delivery minimum) 96.7, CERT G
**22.1** (22.9 / 23.7 / 19.6), UNTR G 6.0, OFF G 4.0, MEM G 5.1, BLANK G 0;
candidates' CERT G 22.1-70.3; by depth tercile 38.7 / 45.4 / 42.5.
Predicted held-out: G2 borderline (UNTR ~5-7).

### 7.9 Results — held-out (days 21100-21129, populations of seeds 700-739)

Pre-registration §7.0-§7.4 (commit 415b07be), design picks §7.7-§7.8 and
every ghost pick committed before its world's held-out run. Twin = scratch
`gd/` on this tree's demo/engine.js. S = the solo daily as registered (W2
1.25x time target, W5 2 deliveries, W6 2 harvests); G = beat the ghost in
the daily-wager race.

**Solo dailies:**

| world (daily) | CERT S (l / r / b) | UNTR S | OFF S | BLANK S | MEM S per rung (flag >= 50) | S1-S3 |
|---|---|---|---|---|---|---|
| W1 (flow Trial family) | **99.8** (100 / 99.7 / 99.7) | 6.3 | — | 0 | 0 / 3.1 / 9.4 | PASS |
| W2 (**SDAILY, 1.25x target**) | **93.0** (92.6 / 94.0 / 92.4) | **4.8** | **1.5** | 0 | 4.7 / 5.8 | PASS |
| W3 (HTRIAL2) | **96.7** (96.8 / 96.8 / 96.5) | 0 | 0 | 0 | **89.4 / 62.8 / 70.0** (flag) | PASS |
| W4 (CTRIAL2) | **99.1** (99.5 / 99.3 / 98.5) | 11.7 | 12.3 | 0 | 37.5 / **75.3 / 80.8** (flag) | PASS |
| W5 (**DMIX2, 2 deliveries, 64 ticks**) | **94.2** (94.1 / 96.5 / 91.9) | **12.1** | **10.5** | 0 | 19.7 / 14.7 | PASS |
| W6 (FTRIAL, **2 harvests**) | **95.1** (94.1 / 96.5 / 92.8) | 3.6 | 0.4 | 0 | 6.9 | PASS |

Before this lane (§6, other populations / days): W2 UNTR S 81.2%, W5 73.2%;
on this lane's calibration days with the old dailies: W2 62.2 / OFF 54.4,
W5 38.3 / 38.1, W6 OFF 21.3. **All six solo dailies now pass S1-S3.**

**Ghost races:**

| world | ghost | CERT G (l / r / b) | UNTR G | OFF G | BLANK G | MEM G | ghost solo | verdict |
|---|---|---|---|---|---|---|---|---|
| W1 | W1.CERT.balanced.30 | **29.7** (29.8 / 25.9 / 33.7) | 0 | — | 0 | 0.6 | 100 | **PASS** |
| W2 | W2.CERT.ring.19 | **27.1** (28.7 / 29.2 / 23.1) | 2.0 | 1.3 | 0 | 1.8 | 96.7 | **PASS** |
| W3 | W3.CERT.balanced.24 (kind 3) | **42.6** (41.8 / 44.3 / 41.5) | 0 | 0 | 0 | 32.2 | 100 | **G1 FAIL** (> 40) |
| W4 | W4.CERT.ring.35 (kind 3, fallback) | **34.0** (32.9 / 32.5 / 37.0) | **9.9** | **11.1** | 0 | 19.4 | 100 | **G2 / G3 FAIL** |
| W5 | W5.CERT.ring.28 (fallback) | **24.5** (24.2 / 26.7 / 22.5) | **5.2** | 3.2 | 0 | 4.9 | 100 | **G2 FAIL** (by 0.2) |
| W6 | W6.CERT.ring.23 | **31.1** (29.7 / 32.6 / 30.0) | 0.3 | 0.6 | 0 | 1.1 | 90 | **PASS** |

Before (§6): W3 G 50.3, W6 43.7 (too easy); W4 UNTR / OFF G 10.7 / 11.3; W5
UNTR G 6.2. Now W1, W2, W6 pass every criterion; W3 is 2.6 points above
the band (was 10.3); W5 misses G2 by 0.2 points; W4 is unchanged in kind.

**Calibration vs held-out** (the picked design / ghost):

| world | S cal -> held (CERT / UNTR / OFF) | G cal -> held (CERT / UNTR / OFF) |
|---|---|---|
| W1 | 99.7 / 4.1 / — -> 99.8 / 6.3 / — | 28.7 / 0 / — -> 29.7 / 0 / — |
| W2 | 92.1 / 3.8 / 1.2 -> 93.0 / 4.8 / 1.5 | 30.1 / 2.7 / 1.7 -> 27.1 / 2.0 / 1.3 |
| W3 | 93.4 / 0 / 0 -> 96.7 / 0 / 0 | 39.2 / 0 / 0.1 -> 42.6 / 0 / 0 |
| W4 | 99.5 / 8.1 / 8.6 -> 99.1 / 11.7 / 12.3 | 29.9 / 11.3 / 10.4 -> 34.0 / 9.9 / 11.1 |
| W5 | 94.1 / 14.9 / 14.3 -> 94.2 / 12.1 / 10.5 | 22.1 / 6.0 / 4.0 -> 24.5 / 5.2 / 3.2 |
| W6 | 95.4 / 0.2 / 6.4 -> 95.1 / 3.6 / 0.4 | 29.8 / 0 / 2.8 -> 31.1 / 0.3 / 0.6 |

The largest drift is 4 points (W3 G, W4 G); the §6 W6 drift (+14) came from
10 calibration days and a 4-per-line pool.

**Mechanisms behind the misses** (held-out, measured):
- **W4 (shared crates):** 75 of the 89 untrained wins (84%) and 78 of 100
  off-world wins come on days that bud does not finish ALONE (solo 11.7 /
  12.3%); for certified buds it is 8 of 1,062. The ghost's shots open the
  crate rows for the bud behind it, so no ghost choice reaches UNTR G <= 5
  (calibration minimum over 107 candidates: 11.3). Fix lane: per-car crates
  in head-to-head races (the per-car items idiom, §1.6 / §5.1) — an engine
  rule, owner call.
- **W5:** 40 of the 47 untrained wins come on days the untrained bud makes
  both deliveries itself (12% of its days) — the untrained population is not
  skill-free on DMIX2, and per-car items leave no shared state to exploit.
  No candidate reaches UNTR G <= 3 (minimum 6.0).
- **W3:** the hardest certified W3 bud is beaten 39-43% (calibration
  minimum 39.2 over 115 candidates): on the short hurdle tracks certified
  buds are near-uniform; a harder W3 ghost needs a harder daily (longer
  HTRIAL2 draws or a time target), not a different bud.

**Training depth (owner ask: candidates of several depths):** depth does
not buy a harder ghost — by tercile of training races to certify, the
candidates' mean CERT G differs by <= 6 points on every world (W1 42.6 /
39.8 / 42.4; W3 42.5 / 43.3 / 48.5 — the deepest are the EASIEST; W6 32.5 /
31.7 / 34.5). The picks span the range: 96 (W4) to 2,592 (W5) races.

**Chain confirmation (§7.5):** C1 — see §7.10; C2 — test/DailyTarget.t.sol
4/4 (registration, setter bounds, both sides of the time bar with a
slower-than-optimal W1 brain on a rootable W2 copy, the event minimum on a
rootable W5 copy); RegisterGhosts imports the new ghosts byte-exact.

### 7.10 Verification (code, chain, invariants)

- **C1 chain = twin, race for race:** run on the final ghost set, see §7.15
  (972 / 972 races identical).
- **C2:** test/DailyTarget.t.sol 4/4 (above); gas (final tree): the first timed W2 claim of
  a day 5.60M, the max first W5 claim (roll + 64-tick race) 7.43M.
  test/RegisterGhosts.t.sol 3/3 (the new data imports byte-exact, every
  ghost is the §7.8 pick, a W1 daily wager races the imported ghost and
  leaves it unmutated).
- **DemoParity:** 9/9 on chain, then `node test/demo-parity.js`: all 8
  scenarios byte-exact, world maze 792 candidates byte-exact (the 12
  presets incl. the W2 SDAILY and W5 DMIX2 family draws, 40 days each).
  FlowTracks 6/6 (new pins for kinds 27 / 28 and the two family properties).
  `node test/demo-wager.js` / `node test/demo-fielding.js` pass.
- **Default suite** (sparse groups): see §7.15.
- **Sims:** WagerHouseEdgeSim 2 / 2 on the final ghosts and re-measured
  rates (§7.15).
- **Sizes** (runtime bytes, the built artifacts): WorldLoops 19,674 (was
  17,903; 4,902 margin), WorldFamilyGen 21,840 (was 21,417; 2,736),
  FamilyTracks 13,671, WorldDailyMaze 12,197 (unchanged), CurriculumLib
  4,012; untouched: WorldCampaign 24,167 (f609ae8a), PocketGP 24,164, QRulesV1 24,086,
  WagerEscrow 24,089, BrainStore 23,510. All < 24,576.

### 7.11 Deviations (declared) and owner flags

Deviations:
1. Before the pre-registration, calibration-only diagnostics ran and were
   read (§7.0), including the W2 multiple grid on the old family, the W2
   per-day breakdown that motivated SDAILY, and W6 at 2 harvests.
2. W5: the pre-registered families (DTRIAL / DMIX / DROAD) were all
   infeasible; two-delivery candidates (DMIX2 / DLANE2, 64 ticks) were added
   in addendum 1 (§7.7) after seeing that, before running them.
3. OFF arms differ from §6: truly off-world certified buds (W2 <- W5 + W6,
   W3 <-> W4, W5 <-> W6) instead of the W1-certified parent; W1 has none.
4. The twin's solo seed folds track id 0 (the chain folds the day's track
   id) and the wager seed stands in for the future blockhash: statistics are
   distributional; C1 replays chain races exactly.
5. W4 and W5 ghosts are the rule's declared fallbacks (no candidate passed
   the filters on calibration).
6. demo/campaign-data.js was patched with exactly the fields the dump script
   now reads (W5 daily 64 ticks, `dailyTarget`), not re-dumped from an anvil
   deploy; no anvil rehearsal of the deploy scripts was run (RegisterDailies
   / DeployDailies cover the registration path in-test).
7. test/DailyTarget.t.sol exercises the target on test-only ROOTABLE copies
   of W2 / W5 (the shipped W2 / W5 are not rootable).

Owner flags:
1. **W4 ghost race leaks through shared crates** (untrained 9.9%, off-world
   11.1%; 84% of those wins on days the bud cannot finish alone). No ghost
   fixes it; per-car crates in head-to-head races (the per-car items idiom)
   would — an engine rule (rules v1 in place or pinned v2), owner call.
2. **W3 ghost is beaten 42.6%** (band 20-40; wager p 41.9%, H1 FAIL,
   §7.14): no certified W3 bud is harder on HTRIAL2, also out of 226 (§7.13). A harder W3 ghost needs a harder W3 daily (a time
   target, longer draws) — not measured here.
3. **W5 ghost is a fallback** with untrained 5.2% (criterion 5); re-picked
   on f609ae8a as W5.CERT.ladder.39, same untrained rate (§7.14).
4. **The W2 daily (SDAILY) puts every 13-stride boost-vs-road lane on the
   west**, the side the W2 lesson teaches, because certified W2 buds do not
   read the east side (campaign-trials.md §16 C4: 9/16 fresh draws). The
   daily tests the skill W2 certifies; if the content lane teaches the east
   read, return the daily to STRIAL and re-measure.
5. **Memorizers on the verb worlds:** single-rung W3 / W4 drillers pass the
   solo daily 38-89% and beat the ghost 19-32% (they learn the verb, §17 /
   §22.12 flag 5). Elsewhere memorizers are <= 20% solo and <= 5% G.
6. ~~script/data/wager-rates.json predates these ghosts~~ — RESOLVED in
   §7.14: re-measured on the shipped ghosts (certified p 26.6-41.9%, tail
   <= 1.7%, the house-edge gate passes).
7. The W5 daily is now 64 ticks (two deliveries): claimDaily / wager gas
   rises accordingly (C2 above).
8. Training depth does not make a harder ghost (terciles within 6 points).

### 7.12 Addendum 5 — rebase onto f609ae8a + the wager house-edge constraints (PRE-REGISTRATION, written before any run of this addendum)

**Why.** §7.0-§7.11 ran on bcbb737a. This lane's base is now f609ae8a
(merged into the lane branch): W5's rungs became DSLOW, DLANE, DTRIAL
(campaign-trials.md §25); the diff bcbb737a..f609ae8a touches no engine,
learner or other world (WorldBuilder W5 rung list, WorldCampaign's
`pool.length != 0` check, docs). So the W1-W4 and W6 populations, arms and
results of §7.9 stand; STALE: the W5 population, every W5 arm, the W5
ghost, the W5 solo numbers, and the OFF arms of W2 (sources W5 + W6) and W6
(source W5). Separately, research/wager-house-edge.md (now on this branch)
makes both ghost wagers double-or-nothing: the house wins only while the
certified bettors' win rate is < 50%, and it flags the per-bud TAIL
(`budMeans.over50`, P3) as well as the mean.

What had run when this was written: nothing on f609ae8a; no per-bud
multi-seed wager rate on any of this lane's ghosts. Known: §7.8 / §7.9's
single-seed CERT G (cal / held) per world.

**Instrument.** The `gd` twin (scratch `gd2/`, this worktree's
demo/engine.js) with W5 configured as shipped (`W5CFG
dslow:0,dlane:0,dtrial:0`). Check I-W5: the re-raised held-out W5
population (seeds 700-739) certifies exactly §25.4's 29 / 27 / 31 per line;
otherwise stop and report. Wager rates: `scripts/wager-rates.js` gains a
`gd` harness mode (this lane's arms and days); per (bud, day) K = 32 seeds
for CERT (16 SELECT / 16 EVAL), 16 for controls; arms CERT, PART (3 per
line, held-out only, as the wager memo), UNTR, OFF, MEM, BLANK; trial-track
wager on W1-W4 as the wager memo.

**New pass criteria (judged on HELD-OUT, every world, on top of §7.2):**
- **H1** pooled CERT daily-wager p <= 40% and its bud-cluster bootstrap 95%
  upper bound < 45% ("comfortably below 50": the G1 band top).
- **H2** per-bud tail: <= 5% of certified buds have an EVAL-half mean > 50%
  (`budMeans.over50`).
- **H3** `scripts/wager-house-edge.py` exits 0 on the held-out rates (A1,
  not stale) and `test/WagerHouseEdgeSim.t.sol` passes on the regenerated
  fixture (I2 + the A1 gate).
- Reported, not gating: P3, P4, P4b, P4h, the trial-track wager (W1-W4).

**Pick rule extension (CALIBRATION only).** For each world, walk the §7.4
order (the filtered candidates by |CERT G - 30| with its tie rule; the
fallback order where §7.4 fell back) and score each candidate with K = 16
seeds per (bud, day) against every certified calibration bud: **h1** pooled
p <= 38%, **h2** over50 <= 3% (2-point margins under H1 / H2). The first
candidate passing both is the ghost; at most the first 15 in order are
scored. If the §7.8 ghost passes, it stays and its held-out §7.9 numbers
stand (only the wager rates are new). If none of 15 passes: ENLARGE the pool
(owner ask: a larger candidate pool) with a second calibration population,
PathSim seeds 40-79 per line (W1 path, then the world's path, as §7.0),
re-run the §7.4 screen on the union and walk again (15 more). If still none:
the scored candidate with the lowest over50, then the lowest p, ships with
an owner flag. Certified buds cannot train further (WorldCampaign.train
reverts `BudIsCertified`), so "training depth" stays depth-to-certify.

**W5 (stale world) protocol:** re-raise calibration (0-39) and held-out
(700-739) W5 populations; rebuild W5 arms (MEM per rung: now 3 rungs); the
§7.3 feasibility check of the shipped solo design (DMIX2, >= 2 deliveries,
64 ticks) on calibration — kept if feasible, otherwise kept AND flagged (no
new design search in this addendum); the §7.4 screen of every certified
calibration W5 bud, then the extension above; held-out S1-S3, G1-G5,
H1-H3. W2 / W6: OFF arms rebuilt with the new W5 buds (same construction),
held-out OFF S / G re-reported against S2 / G3.

**Predictions:** I-W5 holds. W1, W2, W4, W6: the §7.8 ghost passes h1 / h2
(CERT G 22-31 single-seed). W3: no candidate passes h1 (§7.8's minimum is
39.2 over 115) and the enlarged pool does not reach 38 on held-out either:
W3 FAILS H1 (flag), passes H2 marginally. W5: a filtered candidate still
does not exist (UNTR G >= 5); the fallback ghost passes h1 / h2.

### 7.13 Addendum 6 — §7.12 calibration results and picks (written before W5's held-out run and before any held-out wager rate)

- **I-W5 PASS:** the re-raised held-out W5 population certifies 29 / 27 /
  31 (of 40 / 40 / 39), = campaign-trials.md §25.4. Calibration (0-39):
  30 / 27 / 29.
- **W5 solo (shipped DMIX2, >= 2 deliveries, 64 ticks), calibration on the
  new population:** CERT 94.3 / UNTR 14.9 / OFF 14.3 / BLANK 0; MEM 15.6 /
  21.9 / 5.3 (DSLOW / DLANE / DTRIAL-lesson drillers). FEASIBLE (§7.3
  margins): kept. (>= 1 delivery, reported: UNTR 61.4, OFF 60.2.)
- **W5 §7.4 screen:** 86 candidates, none passes the filters (lowest UNTR G
  6.0): declared FALLBACK **W5.CERT.ladder.39** (8,256 training races),
  ghost solo 96.7, CERT G 29.6 (31.1 / 29.5 / 28.2), UNTR G 6.0, OFF G 3.9,
  MEM G 4.0, BLANK 0; candidates' CERT G 29.3-80.9; by depth tercile 45.9 /
  39.4 / 41.8.
- **h1 / h2 screen (K = 16, calibration; p / over50 / per-bud max / P3):**

  | world | ghost (§7.4 order #) | p | over50 | per-bud max | P3 (best SELECT bud, EVAL) | verdict |
  |---|---|---|---|---|---|---|
  | W1 | W1.CERT.balanced.30 (#0) | 29.1 | 2.5% | 52.9 | 46.7 | pass: KEPT |
  | W2 | W2.CERT.ring.19 (#0) | 29.8 | 0% | 44.2 | 30.8 | pass: KEPT |
  | W3 | — (#0-#14 scored) | 40.4-41.1 | 1.8-5.3% | | | **none of 15** |
  | W4 | W4.CERT.ring.35 (#0, fallback order) | 29.7 | 2.8% | 54.2 | 49.6 | pass: KEPT |
  | W5 | **W5.CERT.ladder.39** (#0, fallback order) | 29.3 | 0% | 45.0 | 39.2 | pass: NEW |
  | W6 | W6.CERT.ring.23 (#0) | 29.0 | 0% | 35.4 | 34.6 | pass: KEPT |

- **W3:** none of the first 15 (incl. the §7.8 ghost, p 40.4) passes h1, as
  predicted. The pool is enlarged per §7.12: calibration seeds 40-79 per
  line raised (W1 120 / 120 certified; W3 36 / 38 / 37 certified), the CERT
  arm is the union (115 + 111 = 226), and the §7.4 screen + the h1 / h2
  walk re-run on the union (result in the next addendum, before W3's
  held-out wager run).
- W2 / W6 held-out OFF arms were rebuilt with the new W5 buds and re-run
  (the ghosts unchanged; results in §7.14).

**W3 on the enlarged pool (addendum 7, before W3's held-out wager run):**
the §7.4 screen on the 226-bud union: every candidate passes the filters
(UNTR / OFF G ~0), CERT G 39.5-64.9; the hardest is again
W3.CERT.balanced.24 (39.5); by depth tercile (48-64 / 64-96 / 96-3,408
races) 42.3 / 43.7 / 48.6 — the deepest is the easiest again. The h1 / h2
walk of the first 15 (K = 16 vs all 226): p 40.6-40.9, over50 3.1-4.0%;
none passes h1 (several candidates race identically on the short hurdle
draws: four distinct brains score p 40.91 / over50 4.0 to the digit). The
§7.12 last resort (lowest over50, then lowest p) is
**W3.CERT.balanced.24** (p 40.63, over50 3.1%): the §7.8 ghost stays, and
ships with an owner flag (H1 expected to FAIL on held-out).

### 7.14 Results on f609ae8a — W5 held-out, W2 / W6 OFF, the wager gate (held-out)

**W5 (the shipped 3-rung W5; ghost W5.CERT.ladder.39), held-out days
21100-21129, seeds 700-739 (87 certified buds):**

| | CERT (l / r / b) | UNTR | OFF | BLANK | MEM per rung (DSLOW / DLANE / DTRIAL lesson) | ghost solo | verdict |
|---|---|---|---|---|---|---|---|
| S (DMIX2, >= 2 deliveries, 64 ticks) | **93.1** (92.9 / 96.7 / 90.1) | 12.1 | 10.5 | 0 | 19.7 / 14.7 / 6.7 | | S1-S3 PASS |
| G | **27.4** (27.5 / 26.8 / 27.7) | **5.2** | 3.2 | 0 | 4.1 (pooled) | 100 | G1, G3-G5 PASS; **G2 FAIL by 0.2** |

Calibration -> held-out: S 94.3 / 14.9 / 14.3 -> 93.1 / 12.1 / 10.5; G 29.6
/ 6.0 / 3.9 -> 27.4 / 5.2 / 3.2. UNTR and OFF are the same buds as §7.9
(untrained W1 branch-ins and W6-certified buds do not depend on W5's
rungs), and the new ghost's UNTR G equals the old one's (5.2): the §7.9
mechanism (most untrained wins come on days the untrained bud makes both
deliveries itself) is a property of the daily, not of the ghost. §7.9's W5
rows (2-rung population, ghost W5.CERT.ring.28) are superseded.

**W2 / W6 with the rebuilt OFF arms (held-out):** W2 OFF S 2.1, G 1.6 (was
1.5 / 1.3); W6 OFF S 3.6, G 2.0 (was 0.4 / 0.6). Both still pass S2 / G3;
every other W2 / W6 number is unchanged (same arms, same ghosts).

**The wager gate (H1-H3), `scripts/wager-rates.js` gd mode, K = 32 per
(certified bud, day), 16 for controls; held-out (calibration in brackets):**

| world | ghost | CERT p [bud-bootstrap 95%] | over50 | per-bud max | P3 best bud | P4 selective: share / p | trial-track CERT p / P3 | H1 | H2 |
|---|---|---|---|---|---|---|---|---|---|
| W1 | balanced.30 | **29.2** [27.4, 31.1] (29.4) | 1.7% (5.0%) | 50.6 | 49.8 | 19.4% / **59.0** | 24.9 / **93.8** | PASS | PASS |
| W2 | ring.19 | **26.6** [25.7, 27.6] (30.1) | 0% (0%) | 41.9 | 41.9 | 8.9% / 43.1 | 9.7 / 37.5 | PASS | PASS |
| W3 | balanced.24 | **41.9** [41.2, 42.7] (40.6) | 0.9% (0.4%) | 51.0 | 49.6 | 21.6% / 45.5 | 41.6 / 50.0 | **FAIL** (> 40) | PASS |
| W4 | ring.35 | **33.3** [31.7, 35.0] (29.8) | 0% (0%) | 48.3 | 45.6 | 12.0% / 43.9 | 34.0 / 25.0 | PASS | PASS |
| W5 | ladder.39 | **27.3** [25.4, 29.1] (29.2) | 0% (0%) | 43.3 | 40.0 | 6.2% / 41.6 | — | PASS | PASS |
| W6 | ring.23 | **30.1** [29.3, 30.8] (28.5) | 0% (0%) | 36.5 | 36.0 | 3.5% / 30.7 | — | PASS | PASS |

- **H3 (script):** `python3 scripts/wager-house-edge.py` exits 0 on
  held-out and on calibration: A1 PASS on every world and both wagers, the
  rates not stale. P1 net burn per max-stake wager (x R): daily W1 +0.415,
  W2 +0.467, W3 +0.161, W4 +0.334, W5 +0.455, W6 +0.399 (wager-house-edge.md
  §1.3 had W3 +0.042, W6 +0.106 on the old ghosts); trial W1 +0.503, W2
  +0.806, W3 +0.168, W4 +0.321. P2 (mixed) burns everywhere.
  WagerHouseEdgeSim: §7.15.
- **The tail:** at most 1.7% of certified buds (W1: 2 of 119) beat their
  ghost more often than not on held-out (the wager memo measured 33-36% on
  the old W3 / W6 ghosts). The best certified bud is <= 51% on every world.
- **Instrument:** the wager runs reproduce §7.9's single-seed G exactly (I0
  CERT G held-out 29.7 / 27.1 / 42.6 / 34.0 / 27.4 / 31.1), and the K = 32
  pooled rates are within 1 point of it. I1 (twin trial tracks = chain
  trial tracks, W1-W4): PASS.
- **Still open** (wager memo flags 2-3; no ghost choice changes them): a
  bettor who pre-simulates the public matchup (P4) wins 59% of the W1 daily
  wagers it chooses to place (19% of bud-days), and the W1 TRIAL-TRACK
  wager's best certified bud wins 93.8% (a fixed track).

### 7.15 Verification on the final tree (f609ae8a + this lane)

- **C1 chain = twin, race for race** (sims profile,
  `DailyDifficultySim.test_confirm` on `cache/dd-confirm.json`: per world
  the final ghost vs 2 CERT per line, 3 UNTR, 3 OFF, 1 MEM, 1 BLANK held-out
  buds on 6 held-out days, solo + ghost race; then `confirm_check.js` replays
  every chain race on the twin with the chain's car ids, seeds and track
  ids): **972 / 972 races identical** (W1 132, W2-W6 168 each) and 36 / 36
  day tracks tile-identical.
- **WagerHouseEdgeSim 2 / 2** (sims profile): the A1 gate on the
  re-measured script/data/wager-rates.json (not stale vs
  daily-ghosts.json, every certified p < 50%) and I2 on the regenerated
  test/fixtures/wager-parity.json (72 wagers on chain = twin: 48 daily on
  W1-W6, 24 trial-track on W1-W4, held-out bettors incl. each world's P3 best
  bud).
- **Default suite** (10 sparse groups of explicit files, excluding
  `*Sim.t.sol`): 81 suites, **538 tests, 0 failed** (529 in the groups +
  DemoParity's 9 re-run after creating the missing `test/parity/out/`
  directory; the first run failed only on vm.writeFile into the absent
  directory). test/ForwardKernel.t.sol, an untracked file of another lane
  left in this worktree, was not run.
- **DemoParity 9 / 9**, then `node test/demo-parity.js`: all 8 scenarios
  byte-exact, world maze 792 candidates byte-exact. `node
  test/demo-wager.js`, `node test/demo-fielding.js` pass.
- **test/DailyTarget.t.sol 4 / 4** (gas: first timed W2 claim 5.60M, max
  first W5 claim 7.43M); **test/RegisterGhosts.t.sol** passes with the new
  W5 tag.
- **Sizes** (runtime bytes, built artifacts): WorldCampaign 24,167 (409
  headroom), PocketGP 24,164, WagerEscrow 24,089, QRulesV1 24,086,
  BrainStore 23,510, CommunityCampaign 22,223, CommunityLoops 22,206,
  WorldFamilyGen 21,840, WorldRegistry 19,869, WorldLoops 19,674,
  QRaceRunner 19,570, FamilyTracks 13,671, WorldDailyMaze 12,197,
  CurriculumLib 4,012. All < 24,576; no Solidity source changed in this
  resumption (data, tests, scripts, docs only).

Deviations of the resumption (declared):
1. The lane's held-out results, data and docs (§7.9-§7.11) were recovered
   verbatim from the interrupted worktree's uncommitted files and committed
   before any new run (commit fd562593).
2. The W3 calibration h1 / h2 walk on the enlarged pool scored the first 15
   of the union order afresh (round 1's scores were against the 115-bud
   population); the last-resort choice is made within the union walk.
3. Wager rates use this lane's days (cal 21000-21029, held 21100-21129) and
   populations, not the wager memo's §6 sets; the W3 calibration rates use
   the 226-bud union.
4. A mis-pointed job script ran one W5 calibration screen in the OLD scratch
   harness (`gd/`, killed, results discarded, the old `gd/r/pick_w5_*`
   files overwritten); the shipped numbers come from `gd2/` only.
5. demo/campaign-data.js: f609ae8a's dump with this lane's two patched
   fields re-applied (W5 daily 64 ticks, dailyTarget) — still not re-dumped
   from an anvil deploy; no anvil rehearsal in this resumption.

