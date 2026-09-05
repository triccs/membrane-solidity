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
