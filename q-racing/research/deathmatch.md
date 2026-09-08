# Deathmatch — design + experiment plan (2026-09-05)

Owner rulings (recorded): DAMAGE model — shots deal damage; TTK
(shots-to-kill) is an experimental dial calibrated by measurement
(hard-to-hit => higher TTK tolerable, vice versa); dodge/parry is a
candidate second verb WITH a mandatory tradeoff (e.g. 1-turn stun);
hurdles = COVER (shots blocked by hurdles — already engine truth).

## What already exists for this mode

- SHOOT with cone auto-aim + legality (kind-3, shipped) — v1 fires at
  CRATES only; deathmatch extends the target set to CARS.
- Hurdle cover: the fire scan stops at hurdles (shipped) — cover is
  free, and jump-over-cover creates flanking (shipped).
- 8-car races with contention + skill preservation (measured, #30).
- The race-scoped EVENT-REWARD hook (crateReward — being built for
  the co-op experiment) — hit-credit is the same seam: hitReward paid
  to the shooter per hit.
- Duel systems (RPS/Blotto) for tile collisions — deathmatch shots
  must NOT collide with these: a hit is ranged, resolved in the fire
  path, never entering the collision-duel machinery (the
  duel-preemption question dissolves: shots and collision-duels are
  different events; a shot never "pre-empts" a duel, it happens
  before contact ever occurs).

## Engine additions needed (S-DM, in order)

1. **Car HP + hit resolution**: cfg.dmMode with per-car hp (e.g. 3);
   the fire scan, in dmMode, targets the nearest CAR in the cone
   (walls/hurdles block — cover works) before crates; a hit decrements
   hp; hp 0 = OUT (car freezes, like finished-but-dead; replay flag
   needed — bits are tight: reuse a nibble trick or extend the pbp
   format for dm races only, decide at build).
2. **Hit event-reward**: hitReward via the same seam as crateReward
   (shooter credit; team variant for team deathmatch later).
3. **Respawn or elimination**: v1 = elimination (last team standing
   or most hits at tick cap). Respawn is v2.
4. **Dodge/parry (deferred until TTK data)**: a candidate action 9 —
   negates hits for k ticks, then 1-tick stun. ONLY if TTK
   measurement says hits land too easily; the tradeoff keeps it from
   dominating. Costs a head column + legality rule (legal when... a
   threat sense? needs the opponent-in-cone sense — Tier C columns
   56-71 exist and are unused).

## The measurement ladder (all decision-free once S-DM lands)

- **M-DM1 hit-rate baseline**: two movement-certified kind-3 pets,
  one trained to fire at cars (mask 0x0F0 on a duel pen with the car-
  target scan), one passive: hits per 100 ticks by geometry class
  (open pen / hurdle-cover pen / crate-maze pen). This sets the
  natural hit rate.
- **M-DM2 TTK sweep**: hp 1-5 vs measured hit rates -> expected match
  length; pick hp so matches end in a satisfying band (target: most
  1v1s decided in 30-80 ticks — tune to feel).
- **M-DM3 cover value**: same pets, pen with vs without hurdles —
  quantify how much cover extends TTK (the cover meta is real only if
  this number is meaningful).
- **M-DM4 learnability**: does a pet learn to USE cover (survival
  time under fire, with movement frozen and no new verbs — cover use
  is pure routing) — likely free, worth confirming.
- **M-DM5 dodge decision**: only if M-DM1/2 show low TTK.

## Modes

- 1v1 duel pens (Duel Pit fiction), team 4v4 (the 8-car cap),
  free-for-all 8 (elimination order = payout ladder, venue economics
  per the creator-set BYTES ruling).

## Fiction

The arena world: hurdle forts, crate walls that get shot away over
the match (destructible cover — crates + smash overlay already do
this!), pets that flank over hurdles. The arena is the first world
where EVERY P3 system appears in one place.

## MEASURED (2026-09-05, S-DM v1): engine SHIPPED, the gate is fire-at-CAR curriculum

S-DM landed as a zero-cost-default engine addition + the DeathmatchSim
harness. Bytecode paths with dmMode off are byte-exact (full default
suite 254/254 green, both before and after). See the engine seam below.

Engine (RaceCfg.dmHp / hitReward; Car.hp/dmOut/hits/outTick/histHit;
getLastRaceDm): dmHp>0 turns the mode on. The fire scan (coneTargetDm)
targets the nearest LIVE rival car in the cone (range 3, walls +
hurdles + intact crates block — cover) BEFORE crates; a hit decrements
hp; hp 0 = OUT (freezes, non-blocking, non-collidable, non-targetable).
Hits resolve entirely in the fire path (never a duel). hitReward is
folded via the crate-smash seam (shooter-paid). Replay is NOT extended
for v1 — a hit sets crateSmash bit3; per-car hits/alive/elim-tick are
read off-path via getLastRaceDm (dm replay rendering deferred).

Apparatus: kind-2 movement star -> promoteBrain -> kind-3 shooter,
fire columns raised (mask 0x0F0) on W3 crates THEN in dmMode vs a
throwaway sparring mover (hitReward=8). Eval target = the pristine
star (a passive mover, never fires). Pens are two 1-wide walled lanes
(x=1, x=3) with a shootable gap at x=2: OPEN (road gap) / COVER
(hurdle gap, alternating rows) / MAZE (crate gap). 8 rotating-seed
evals each. pbp decoded for fires + same-row (aligned) ticks.

M-DM1 hit-rate (hp=200, 20-tick window, per 8 evals = 160 ticks):
  OPEN  hits/100=3  fires=6   alignedTicks=40  accuracy(hits/fires)=100%
  COVER hits/100=3  fires=5   alignedTicks=60  accuracy=100%
  MAZE  hits/100=3  fires=58  alignedTicks=6   accuracy(car)=100%
The MECHANIC is perfect: every fire at an in-cone car HITS (auto-aim,
0 misses across all runs). The low hits/100 is NOT the mechanic and
NOT accuracy — the trained shooter UNDER-FIRES at a bare car (6 of 40
aligned ticks in OPEN). It fires readily at CRATES (MAZE 58 fires),
because its fire columns learned crate-contexts; the perpendicular
geometry yields too few aligned ticks to reinforce firing at a bare
car, and this did NOT improve with stronger reward (8->20) or budget
(800->1600) — the signal, not the incentive, is the cap. A single-file
CHASE-corridor training attempt made it WORSE (fires->0): constant
rear-end collisions drove fire+move net-negative and collapsed the
columns.

M-DM3 cover value: OPEN=COVER=3, MAZE=1-3 — no clean cover delta at
this fire propensity (too few car-fires to resolve LOS blocking). The
"alignedTicks" metric (same row, LOS-agnostic) rises under cover
(60 vs 40) only because cover STALLS the movers, not because it helps.

M-DM2 TTK sweep (hp 1..40, kills-of-8 / avg elim tick): BIMODAL.
  hp=1 -> 4-5/8 kills at tick ~1 (the OPENING exchange: both cars
          start row-aligned, the first fire lands).
  hp>=2 -> ~0 kills in OPEN/COVER within 100 ticks (MAZE reaches hp=3
          at tick 6-7 because crate-fire keeps the shooter trigger-
          happy). NOTHING in 1..40 lands the AVERAGE match in 30-80.
TTK is not a smooth curve here: it is "opening hit OR stalemate,"
gated by sustained fire-at-car, not by HP.

M-DM4 (cover-use learnability): not separately run — the passive
mover's survival is dominated by the shooter's under-firing, not by
routing, so it is not yet measurable. Deferred until fire propensity
is fixed.

Mechanic CEILING (derived): accuracy=100% and aligned≈25% of ticks
(OPEN), so a shooter that fired every aligned tick would score
~25 hits/100 and TTK(hp)≈4·hp — i.e. hp≈10-20 would put matches in
the 30-80 band. The engine can hit the target band; the trained
policy cannot yet exploit it.

### Verdict

- **Engine: DONE for v1.** HP, car-target cone (100% accurate),
  elimination, hitReward, and the read-out accessor all work and are
  byte-exact-default. No further engine work is needed to START tuning.
- **M-DM5 (dodge/parry): NOT warranted.** The memo's trigger is "TTK
  too low / hits land too easily." The measurement shows the OPPOSITE
  for a bare car — hits are RARE, not easy; only the opening (pre-
  aligned) exchange lands. Adding a defensive verb would make an
  already-scarce hit scarcer. Do not build dodge yet.
- **The real gate is a fire-at-CAR curriculum + an engagement
  geometry that keeps duelists in-cone.** The shooter must learn to
  fire at a bare car the way it fires at crates. Candidates: (a) a
  crate-baited arena that keeps the pet trigger-happy while a rival
  crosses its cone; (b) a chase geometry with SEPARATE lanes (no rear-
  end collision) so fire+move stays net-positive; (c) a cone-sense/aim
  aid (e.g. the Tier-C opponent-in-cone columns, memo item 4). Re-run
  M-DM1/2/3 once fire-at-car propensity clears ~50% of aligned ticks;
  only THEN is HP (predicted 10-20) and dodge worth deciding.
- **Content law confirmed:** targets must sit on the driving line, and
  cover only reads once the shooter reliably engages.

Run: `FOUNDRY_PROFILE=sims forge test --match-contract DeathmatchSim -vv`
(test/DeathmatchSim.t.sol). Engine seam: src/QRaceEngine.sol
(coneTargetDm, the dmMode branches in legalMask9 / nnObserve /
simulateTick fire path, hitCredit, getLastRaceDm).

## MEASURED (2026-09-05, M-DM1b engagement curriculum)

The named gate from #42 — teach a kind-3 pet to FIRE AT BARE CARS, then re-run
the TTK ladder. New harness test/DeathmatchCurrSim.t.sol (a *Sim.t.sol so the
default suite still excludes it). NO engine change — dmHp=0 stays byte-exact;
full default suite green (see run note). One correction to the #42 mental model
found in the seam first: a FIRE is a COMPOSITE move-and-fire (actions 4-7 fire on
the pre-move heading THEN move; "firing is never a lost tick", src line ~1378).
So firing does NOT desync alignment — the #42 under-firing is purely that the
crate-trained fire columns lose the 9-wide argmax to plain movement when a bare
car (not a crate) is in the cone.

Apparatus: one movement star raised, promoted+crate-fire-trained ONCE into BASE
(the shipped phase-a end state), then CLONED (getNNBrain/setNNBrainWeights) per
arm so only the dm-engagement geometry differs. Eval = the #42 OPEN/COVER/MAZE
pens vs the pristine passive star, 8 rotating seeds, window 20 (so numbers
compare). Propensity = fires / same-row(in-cone) ticks. A plain-track
before/after movement check (meanX10 vs the star; #42 lacked one) was added.

M-DM1b PROPENSITY by arm (OPEN eval; star ref meanX10 mini/pool0 = 218/438):
  ARM                              OPEN prop%  OPEN hits/100  COVER prop%  move pool0
  A baseline (OPEN-pen dm 800)       15% (6/40)      3            8%        490  DEGRADED
  B corridor-only (2-wide chan 800)   n/a (aligned 0) 5           n/a        561  WRECKED
  C staged (corridor 400 -> OPEN 400) 15% (6/40)      3            8%        410  preserved
  D bootcamp (6-car 4-wide chan 800) 115% (46/40)    28           58%        457  -4% (mild)
The control (A) re-derives #42 EXACTLY (6/40 = 15%). Only ARM D — the DENSE-
TARGET bootcamp (a 6-car channel so the cone is rarely empty) — clears the 50%
gate, and clears it to the MECHANIC CEILING: hits/100=28 vs #42's derived ~25.
Corridor-alone (B) WRECKED movement (pool0 561, +28%) and desynced so badly the
cars never share a row in eval (aligned=0). Staging corridor->OPEN (C) preserved
movement but the OPEN finish stage ERASED the corridor gains back to the 15%
basin. hits/100 is the clean headline (prop% >100% is an artifact: with slightly
perturbed movement the shooter also catches forward-cone shots, so fires can
exceed same-row ticks).

MOVEMENT-PRESERVATION check: masked strafe-fire training (nnTrainMask 0x0F0) is
NOT movement-neutral even though promote freezes columns 0-3 — the fire-column
gradients perturb the SHARED MLP hidden layer, so plain-track pace drifts. The
drift scales with how movement-like the fire signal is: corridor forward-chase
(fire+move-down heavily reinforced) is worst (+28%), OPEN perpendicular sparring
barely moves it (C even got faster), the crowded bootcamp is mild (+4%, all pets
still finish). D's gate verdict: propensity CLEARED decisively, movement mildly
taxed (~4%, not wrecked) — the unavoidable cost of the transfer.

M-DM2 TTK (winner = ARM D bootcamp shooter). A 24-tall pen lets the target
ESCAPE by finishing before hp>~9 worth of hits land, so TTK was swept in a TALL
(80) pen. Two readings:
  M-DM2a ASYMMETRIC (shooter vs passive aligned star) — the achievable curve:
    OPEN  TTK ~= 1.0 * hp   (hp 4/8/12/16/24/32 -> elim tick 4/8/12/16/24/32)
    COVER TTK ~= 2.0 * hp   (hp 4/8/12/16/24/32 -> elim tick 7/15/23/31/47/63)
  Against an aligned target the shooter fires ~every tick (1 hp/tick); COVER
  roughly DOUBLES TTK (hurdles block ~half the shots) — cover now RESOLVES.
  M-DM2b SYMMETRIC duel (BOTH cars the trained policy — the real mode):
    0/8 resolved at EVERY hp (4..32), each car lands ~1 hit per match.
  Two trained shooters DISENGAGE after the opening exchange (mirror desync), so
  the real 1v1 STALEMATES — #42's "opening hit OR stalemate" returns, now from
  mutual disengagement, not under-firing.

M-DM3 cover delta (winner, real fire volume): OPEN hits/100=40 vs COVER 27 — a
clean ~33% reduction (and ~2x TTK in M-DM2a). Cover is now a REAL, measurable
meta, exactly as the memo predicted once the shooter reliably engages.

M-DM5 verdict refresh: dodge/parry STILL NOT warranted. The trigger is "TTK too
low / hits land too easily." In the REAL (symmetric) mode hits do NOT land easily
— the fight does not resolve AT ALL. A defensive verb would make a non-resolving
fight strictly worse. The mechanic CAN kill (asymmetric TTK proves it), but the
POLICY, not the HP, is the bottleneck.

Recommended hp (conditional): from the achievable asymmetric curve, hp ~= 24-32
lands the 30-80 band across both pens (hp=32 -> OPEN 32 / COVER 63; hp=24 ->
OPEN 24 / COVER 47). This becomes actionable ONLY once symmetric engagement is
solved.

### Laws

- **DENSITY, not incentive or line-geometry, transfers fire-at-car.** #42 already
  showed reward (8->20) and budget (800->1600) do not move propensity. This adds:
  a single sparring partner does not either — even in a dense corridor where it
  sits on the driving line. What worked was a CROWDED arena (many rivals in-cone
  at once). Crate-fire generalizes to bare cars only when the cone is almost
  never empty during training.
- **The last dense stage wins.** An OPEN-sparring finish (C) erased the corridor's
  gains and regressed to the 15% basin. Propensity is set by the dominant/last
  engagement geometry, so the dense stage must be last (or the whole run).
- **Masked verb-training is not free of the frozen skill.** Strafe-fire gradients
  leak through the shared hidden layer and tax plain-track movement in proportion
  to how movement-like the fire signal is (chase +28%, crowd +4%, perpendicular
  ~0). Keep dm curricula perpendicular/crowded, not single-file chase.
- **Propensity != engagement.** Fixing fire-at-car (vs a mover) does NOT fix a
  1v1: two mirror shooters disengage after the opening shot. The next gate is
  SUSTAINED MUTUAL ENGAGEMENT — candidates: a no-finish ARENA (remove the race
  incentive that pulls duelists apart), shooter-vs-shooter dm-training (both
  firing, so holding the lock is rewarded), or a bounded pen they cannot escape.
  Only after that is the hp recommendation (24-32) worth committing.

Run: `FOUNDRY_PROFILE=sims forge test --match-contract DeathmatchCurrSim -vv`
(test/DeathmatchCurrSim.t.sol): test_dm_arms (A/B/C), test_dm_arm_d (bootcamp),
test_dm_ttk (winner propensity + M-DM2a/2b + M-DM3). ~5-6 min each (star raise
dominates).

## MEASURED (2026-09-05, M-DM1c symmetric engagement)

The named gate from #43 — find the training/geometry arm that makes a SYMMETRIC
1v1 (both cars the ARM-D bootcamp policy) actually RESOLVE, then finalize hp and
the dodge verdict. New harness test/DeathmatchDuelSim.t.sol (a *Sim.t.sol, so the
default suite still excludes it). NO engine change — dmHp=0 stays byte-exact; the
X-AFF isFireable(0xF0|0xF1) predicate was left untouched. The shooter is ARM D
reproduced verbatim (same star, crate-fire BASE, 6-car 4-wide channel bootcamp,
same seeds/budget); arms E/G are pure eval-GEOMETRY changes on the identical
trained policy (no retrain), cloned into a mirror id for the duel.

DIAGNOSIS FIRST (decode the symmetric duel's pbp in the exact M-DM2b OPEN tall
lane pen, hp=8). The per-tick dump is decisive: at the OPENING tick t=1 both cars
fire (act0=6, act1=5) and both land their one hit — but they are ALREADY one row
apart (y0=1, y1=2) though both spawned on row 1. The two MIRRORED fire actions
have different net-y displacement, so the opening exchange itself splits them by a
row. From t=2 on both just descend (act=1) in lockstep, permanently offset by one
row: aligned=0 for all 8 seeds, lastAlign=0, each car lands exactly 1 hit, both
finish at y=78 (tick 77). CAUSE = (b) GEOMETRY starves re-engagement, and
specifically a 1-DOF corridor: a straight 1-wide lane can never re-close a row
offset because both cars descend monotonically at identical speed. It is NOT (a)
racing-to-finish (the cars were disengaged at t=2, the finish is at t=77 — a
consequence, not the cause) and NOT (c) active avoidance (no lateral DOF; they
march, they don't flee).

ARMS (symmetric duel, EVALS=8 rotating seeds, maxTicks=100, hp swept 4..80):
  ARM                              resolved/8 (every hp)   firstElim min/avg/max   note
  baseline (#43 OPEN tall lane)    0/8                     —                       1 hit each, then row-lock
  E  large box (interior 11x11)    0/8                     —                       ~<1 hit/race; too much space
  G  small box (interior 5x5)      8/8                     hp / hp / hp            1 hp/tick; car0 always wins
  (mid box, interior 7x7)          8/8                     hp / hp / hp            identical to G
The GATE (>=6/8 within 100 ticks at some hp) is CLEARED by ARM G at EVERY hp
(8/8), and the mid box matches it. ARM F (shooter-vs-shooter dm-training, damage
on) was NOT run — the constraint is to stop early when an arm clears, and the
GEOMETRY alone solved it with the existing D shooter. ARM E FAILS exactly like the
open lane (0/8, ~6 total hits across 8 races): removing the finish pull (realized
as a large box, since TrackManager.addTrack REQUIRES a reachable finish —
`revert "no finish"` / `"start unreachable"`) does nothing, because the finish was
never the disengager. The true variable is ARENA SIZE / available cone alignment.

Movement-preservation: N/A for E/G — no retraining occurred (they reuse the exact
ARM-D shooter, whose +4% plain-track tax was already measured in #43). Only ARM F
would have needed a fresh check, and F was not run.

RESOLUTION-TICK DISTRIBUTION (small/mid box): degenerate-clean. firstElim = hp
EXACTLY on every one of 8 seeds at every hp (firsts=[hp x8]), dbl=0, and car0
(entrant 0) wins every match with hits0 = hits1 + 8races (one extra hit/tick).
i.e. TTK = 1 hp/tick: both cars fire and HIT every tick from t=1, and the winner
is decided purely by WITHIN-TICK FIRE ORDER (the engine resolves the fire path in
car-index order, so car0's killing hit lands before car1 can fire that tick — a
mutual kill is structurally impossible, dbl=0 always).

M-DM3 cover delta (interior-7 box). In the SYMMETRIC duel a cover box is BYTE-FOR-
BYTE the open box (8/8, firstElim=hp, hits0/1 identical) — because the cars spawn
adjacent (columns cx-1, cx+1) and lock into a STAND-STILL STAREDOWN on the
coverless top rows, trading fire every tick, never descending into the hurdle
field. Cover is inert when nobody moves. But the ASYMMETRIC delta (shooter chasing
a passive star THROUGH the field) is enormous: OPEN hits/100=79 vs COVER 10 — an
~87% reduction. Cover is a strong, real meta, but it is TRAVERSAL-GATED: it only
reads when a car must move through it.

Recommended hp + geometry (real mode): a SMALL bounded box (interior 5-7) is the
engagement geometry — it resolves 8/8. TTK is linear, 1 hp/tick, and cover-
INVARIANT in the duel (the staredown never enters cover), so hp directly sets
match length: hp ~= 40-64 lands the average duel in the 30-80 tick band (hp=40 ->
40, hp=48 -> 48, hp=64 -> 64). Caveat: with adjacent spawns the fight is a
start-line staredown; to make cover and positioning matter you must spawn the cars
apart so a traversal phase exists (but that reopens the large-box disengagement
risk — an unsolved tension, flagged for design).

M-DM5 dodge/parry verdict: NOW WARRANTED — this INVERTS the #42/#43 "not
warranted". Those verdicts rested on "hits are RARE" (under-firing, then mutual
disengagement). With engagement SOLVED, the opposite regime appears in the
engaging geometry: hits land EVERY tick (1 hp/tick — the maximum possible rate),
the duel is a deterministic within-tick-order race with ZERO maneuvering, and
cover is inert. That is precisely the memo's dodge trigger ("TTK too low / hits
land too easily"). A dodge (negate hits for k ticks, then 1-tick stun) is the
mechanism that (i) interrupts the every-tick hit stream and (ii) breaks the
car0-always-wins turn-order determinism by letting the trailing car time an
interrupt. Recommend building action-9 dodge next, gated on the opponent-in-cone
threat sense (Tier-C columns 56-71), with the stun tradeoff to keep it from
dominating.

### Laws

- **Bounded SIZE, not finish removal, drives sustained mutual engagement.** A
  large box (interior 11) disengages exactly like the open lane (0/8); a small box
  (interior 5-7) resolves 8/8. The finish/progress pull was never the disengager
  (diagnosis: cars split at t=2, finish at t=77). What matters is whether the
  arena keeps both cars in each other's cone by construction.
- **In a 1-DOF corridor a row offset is permanent, and the opening fire creates
  it.** Two mirrored shooters fire different-displacement actions on the first
  tick, split by one row, and a straight lane (both descending at equal speed) can
  never re-close it. Engagement geometry must offer 2 DOF (a box), not 1 (a lane).
- **Solving engagement INVERTS the dodge verdict.** Sparse engagement made hits
  rare (#42/#43: dodge not warranted); dense engagement makes them free every tick
  (dodge warranted). The defensive verb's trigger is a property of the engagement
  geometry, not of HP.
- **Cover is traversal-gated.** Hurdles cut asymmetric hits ~87% (79->10) but are
  BYTE-inert in a symmetric box duel, because optimal play against every-tick free
  hits is to stand still at spawn and trade — the hurdle field below is never
  entered. Cover reads only when the arena forces movement through it.
- **Symmetric fire resolves in car-index order (dbl=0 always).** The engine's
  fire path runs index-ascending, so entrant 0's killing hit pre-empts entrant 1's
  same-tick shot; mirror duels are won by turn order, not policy. The real mode
  must randomize entrant order (or resolve fire simultaneously, or ship dodge) or
  the "player is entrant 0" seat wins every 1v1.

Run: `FOUNDRY_PROFILE=sims forge test --match-contract DeathmatchDuelSim -vv`
(test/DeathmatchDuelSim.t.sol): test_dm_diagnose_and_boxes (diagnosis + ARM E/G +
mid box), test_dm_final (hp sweep + M-DM3 cover delta), test_dm_arm_f (the
damage-on retrain — kept wired but NOT NEEDED; geometry cleared the gate). ~6-8
min each (star raise dominates).

## MEASURED (2026-09-05, S-DM2 dodge + fairness)

The named gate from #45 — build (A) entrant-order FAIRNESS and (B) the DODGE verb,
then measure whether dodge restores maneuvering to the solved-but-degenerate
symmetric duel. Engine: new brain kind 4 (OUT=10) = kind 3 + DODGE at column 9;
dmHp=0 stays byte-exact and every kind-3 (83-word) brain still loads unchanged
(full default suite 254/254). New harness test/DeathmatchDodgeSim.t.sol (a *Sim so
the default suite excludes it). Shooter = ARM D bootcamp reproduced verbatim.

KIND DECISION. Kind 4, NOT a widened kind 3. Widening OUT9 9->10 would change
MLP9_PARAMS (1321->1338), MLP9_WORDS (83->84) and the W2 row stride (j*OUT9), so
every stored 83-word kind-3 brain would fail load()'s length check and decode under
the wrong stride — not byte-exact. Kind 4 adds parallel kernels (forwardMLP10 /
trainStepMLP10 / toQRow10 / _breedMLP10 / promote3to4) and leaves kind 3 literally
untouched. promote3to4 copies W1 + the nine kind-3 W2 columns verbatim and zeroes
column 9, so a certified shooter's every movement/fire/jump argmax is preserved
EXACTLY (probe: 0 mismatches / 400 hashes, test_kind4_promote_exact). Sense/legality
for dodge: a Tier-C threat channel — col 56 (ext bit 28 EXT_DMTHREAT), set only for
kind-4 dm cars when threatened() fires (an enemy has YOU in its auto-aim cone this
tick, from live positions/headings). Dodge is LEGAL only when threatened; its W1
row (col 56) trains under the same masked-alpha x8 / clamp x4 / own-transition
laws as the fire/jump senses (#36). Dodge effect: negate ALL incoming hits the
tick it is played, then a 1-tick STUN (no move, no fire) — the owner's mandatory
tradeoff.

(A) FAIRNESS. The dm fire path no longer resolves inline in car-index order.
simulateTick now RECORDS each shooter's target during loop1 and APPLIES the hits
in a per-tick SEED-DERIVED rotation (off = mixSeed(seed, tick) % n): a shooter
killed earlier in the order can't land its shot, so the killing hit is no longer
owned by entrant 0. dmHp==0 skips the whole pass (byte-exact).

M-DM6 arm 0 (fairness alone, no dodge, kind-3 mirror, small box interior 7, 8
rotating seeds, hp 16..80). firstElim = hp EXACTLY at every hp (TTK still 1
hp/tick, dbl=0, resolves 8/8, alignFlips=0 — the #45 staredown is intact). WIN
SPLIT car0/car1 by hp: 4/4, 3/5, 5/3, 6/2, 4/4 = 22/18 aggregate — seed-dependent
and roughly balanced. This BREAKS #45's "entrant 0 wins every mirror duel" (was
8/0 at every hp): the seat no longer decides the fight. Fairness fix SHIPS.

(B) DODGE learnability. Movement + fire PRESERVED: meanX10 on the plain mini
ladder reads SH_D(k3)/promoted-k4/dodge-trained-k4 = 211/315/315 — promoted ==
trained, so dodge training (mask 0x200) changes NOTHING on plain tracks; the
211-vs-315 gap is purely the id-seeded explore/tie-break RNG differing between car
ids (not a real regression), and OPEN fire hits/100 = 76 -> 76 unchanged. The
mechanic WORKS end-to-end (arm 1b below fires it 376x/8 races and hits are
negated). BUT under an honest break-even reward the verb is never chosen:

  ARM (small box int=7, symmetric, 8 seeds)      dodges/8races   resolved   TTK
  1  dodge-trained, stun BACK-PRESSED (+P avoid   0 / 0 (all hp) 8/8 every  = hp
     on dodge tick, -P taken on the stun tick)                              (== arm0)
  1b dodge-trained, stun NOT back-pressed          376 / 376     8/8 hp<=48 ~1.8*hp
     (dodge over-valued)                           (per 8 races) 0/8 hp>=64 STALL

Arm 1 == arm 0 exactly (dodge0/1 = 0 at every hp): with the stun tick charged the
symmetric −hitPenalty it avoided, dodge is break-even and loses the argmax to
firing (+hitReward), so it is never used and the duel is unchanged. Arm 1b removes
the stun back-pressure to prove the verb functions and to find the other edge: the
dodge column is then heavily selected (376 dodges / 8 races = ~47% of the 800 live
ticks), which STRETCHES TTK to ~1.8*hp (firstElim 26/58/90 at hp 16/32/48, hits
roughly halved) and at hp>=64 STALLS the fight outright (0/8 resolved, one car
locks into a dodge loop). Critically, alignFlips = 0 in EVERY arm: dodge is a
STATIONARY block, so it interrupts the temporal hit-stream but never makes the cars
reposition — the spatial staredown remains a staredown.

ARM 2 (dodge-trained k4 car0 vs dodge-naive k3 car1): dodge0 = 0 at every hp — the
break-even dodger never dodges even against a non-dodger, so dodge confers NO
advantage (the mild car0 win edge, 25/15 aggregate, is not attributable to dodge:
its dodge rate is 0).

VERDICT: dodge does NOT restore maneuvering to the small-box staredown. The verb
sits on a knife-edge with no useful middle: back-pressed it is never used (duel
unchanged), over-valued it dominates and stalls (regresses the #45 resolution
gate), and in neither regime does spatial maneuvering (alignFlips) appear, because
a negate-in-place dodge has no positional payoff in an every-tick staredown. The
root cause is sensing + geometry, not the mechanic: (i) dodge value depends on the
dodger's OWN HP (dodging a lethal blow at hp=1 is worth far more than wasting a
turn at hp>1), but there is no own-hp internal sense channel, so the policy cannot
time a clutch survival dodge; and (ii) a stationary negate cannot create an opening
in a bounded staredown — dodge only pays if the arena rewards repositioning, which
reopens the #45 large-box disengagement tension.

RECOMMENDED FINAL DUEL CONFIG (unchanged from #45, now fairness-safe): small
bounded box interior 5-7, hp 40-64 (TTK = 1 hp/tick puts the average duel in the
30-80 band), FAIRNESS ON (seed-rotated fire resolution — mandatory, else the player
seat wins every 1v1), DODGE OFF. Ship dodge only after (a) an own-hp internal sense
channel and (b) a spawn-apart traversal geometry where dodging buys a
re-position — until then it is inert-or-degenerate.

### Laws

- **Kind, not width, for a new verb.** A widened OUT breaks the stored-brain word
  count and W2 stride; a new kind with a zero-init promote path keeps every prior
  brain byte-exact and preserves the parent's argmax exactly (0/400 probe).
- **Seed-rotated fire resolution is the fairness primitive.** Recording targets in
  loop1 and applying hits in a mixSeed(seed,tick) rotation converts #45's
  car-index kill-order (entrant 0 wins 8/0) into a seed-balanced split (22/18) with
  ZERO change to non-dm content.
- **A negate-in-place dodge with a mandatory stun has no useful operating point in
  a staredown.** Back-pressed -> never used (break-even vs firing); over-valued ->
  stall; neither yields maneuvering (alignFlips=0). Defensive verbs need own-state
  sensing (hp) and a repositioning payoff (geometry), not just a threat sense.
- **id-seeded RNG makes cross-id meanX10 an invalid preservation check.** Compare
  the SAME car id before/after (promoted vs trained = 315/315), never parent-id vs
  child-id (211 vs 315 is RNG, not regression).

Run: `FOUNDRY_PROFILE=sims forge test --match-contract DeathmatchDodgeSim -vv`
(test/DeathmatchDodgeSim.t.sol): test_kind4_promote_exact (fast, no star raise —
promote/forward parity), test_dm6_all (star raise + arms 0/1/1b/2, ~7 min). Note:
on a memory-tight machine the sims profile OOMs under via_ir with all *Sim files
present; compile/run this one in isolation (temporarily move the other *Sim.t.sol
out, `--threads 1 --optimizer-runs 1`) — optimizer runs are behavior-neutral so the
measured dynamics are unaffected.

## OWNER RULING (2026-09-06): go-live economics

No entry costs for deathmatch games or worlds — entry costs exist
only in wagered tournaments (see the wager-escrow ruling in
l2-rules-as-data.md: P2P escrow, creator rake ~3%). The measured
final config (box 5-7, hp 40-64, fairness ON, dodge OFF) ships as-is;
go-live is content registration only.
