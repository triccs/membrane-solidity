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
