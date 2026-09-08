# The Movement Curriculum — youth arc v1 (draft, 2026-09-04)

Owner direction: training maps must teach VALUABLE GENERALIZED skills, as
a full curriculum in movement of all forms; dailies escalate over time;
the Ghost is the final movement boss. Per-skill worlds follow (World 2 =
shooting, etc.), each with its own daily + Ghost.

Design constraints from the measured record (neural-brain-v1.md):

- **One continuous arc.** A pet's curriculum is a single youth arc; the
  Ghost sits at its END. Post-certification TD always destroys
  generalization (finding #19, seven regimes) — new worlds are new arcs
  raised by branches of the line (evolution-tree.md).
- **Gated rungs, never dwell.** Advance the moment a rung's probe
  passes (the GRR recipe, finding #13 — "the recipe IS the game loop").
- **Coverage pays forward monotonically** (finding #16): every movement
  idiom covered in training closes part of the unseen-content gap.
  The curriculum's breadth IS the pet's future generality.
- **Breadth is priced in RACES, not capped by capacity** (findings
  #27 + M4c): a 10-track two-family pool collapses at the standard
  2400-race gate era but graduates 3/3 at 4800 — each family added to
  the youth pool costs its share of gate-era races. Curriculum design
  = allocating a races budget across families.
- **Gate types must match skill types** (findings #24/#26/#28):
  navigation families work as pool membership under all-finish gates;
  CONCEPT families need quality gates where the blind strategy fails
  (M5 flash cards, time-scored); interaction rungs must first prove a
  gap exists (M6 cut — occupied-space is free on ladder geometry).
- **Variety within a rung** comes free: tracks are keccak-generated
  families; a daily is a fresh draw from the current rung's family.
- **The Ghost = the transfer probe made diegetic** (finding #17: zero
  false accepts): a generated track the pet has NEVER trained on.
  Beating it certifies the skill actually generalized.

## The movement forms (rung ladder)

Each rung is a track FAMILY (generator + parameter ranges), a
graduation probe (allFinish on a fresh draw), and a daily (fresh draw,
escalating params). All families exist in the engine today; no new
mechanics are required for M0-M7.

| Rung | Form | Family / generator | Teaches |
|------|------|--------------------|---------|
| M0 | Corridor driving | ROOKIE + straight corridors | forward progress, wall avoidance, finish-seeking |
| M1 | The junction | 1-junction speed ladder | reading tile-speed, choosing the fast side |
| M2 | Composition | 3-junction ladders, mixed strides | junction SEQUENCES, re-orienting after a choice |
| M3 | Stride & pattern variety | 6-8J pool, randomized strides + fast-side patterns (the P=6 rotation, finding #17) | junctions as an ABSTRACTION, not layouts |
| M4 | Alternate lines | line-spread tracks, texture-distinct near-equal lines (line-spread memory) | route preference, committing to a line |
| M5 | Signs & mirrors | mirror FLASH-CARD stage (finding #26: pool membership does NOT teach reading — blind-passable gates): alternating true mirrors under a QUALITY gate (both <=115, time-scored), re-imprint on non-readers; per finding #14 readers arise ~8-25%/walk | reading the WORLD'S language — the concept rung, with its OWN rung mechanics |
| M6 | ~~Traffic~~ CUT (finding #28+T2: no occupied-space gap exists on ladder geometry even vs competent companions; sense-in-youth is a generality tax) | would need forced-contention geometry (1-wide chokepoints) to demonstrate a gap first — duel/venue content, not youth curriculum | — |
| M7 | ~~Starts & symmetry~~ CUT (finding #29: position independence is architecturally FREE — stateHash has no coordinates; start-variety youth is pure dilution, baseline beat it ~13% on novel starts) | multi-car start fairness lives in D13 rotation/fielding, not the youth arc | — |
| **GHOST** | **The movement boss** | generated 6-8J complex track, NEVER trained, production nerves (eps-4), strong band bar | **certification: movement generalized** |

CURRICULUM v1 FINAL (all rungs measured 2026-09-04, findings
#24-#29): the shipping arc is M0-M3 spine -> M4 (+2 line-spread
tracks in the pool, gate-era budget raised per LAW 2) -> M5 flash-card
stage (quality-gated) -> GHOST. M6 and M7 are CUT with measured
mechanisms (occupied-space and position-independence are both free on
this substrate); their skills belong to venue/fielding content. Two
rungs cut, one respecified, one earned — validation-before-content
paid for itself.

## Dailies

- The daily is a fresh generator draw from the pet's CURRENT rung
  family; params escalate within the family as the rung ages
  (junction count, stride spread, pattern entropy).
- Rung graduation is probe-gated (a fresh draw must pass), so a pet
  can't out-level its actual skill; the daily never repeats a layout,
  so memorization is worthless by construction.
- The Ghost is attemptable at any time from M3 onward — early attempts
  are the "am I a prodigy yet?" beat, and they cost nothing (eval races
  are read-only; probing never mutates weights).

## Anti-brick rules (hard, from finding #19)

1. Training races only while the pet is IN its arc (pre-Ghost).
2. Rungs advance on probe pass — the tutor never parks a converged pet
   in training (probe cadence [10,8,6,4] is what the tutor sells).
3. Beating the Ghost (or the owner electing to retire) FREEZES the pet:
   adult life is racing, branching, and staking — all read-only.
4. Re-imprint (fresh weights) remains the escape hatch for a stalled
   arc — it restarts the arc; it is not "more training".

## Bloodline hook

Branch newborns raise 3-10x faster (finding #19: 160-1120 races vs
1500-3000 fresh). The curriculum is therefore not a fixed grind: deep
lines clear the same rungs faster — lineage quality is FELT in the
core loop, not just in frozen stats.

## Addendum (2026-09-06): beyond movement, World 5 Delivery

The per-skill worlds this file's intro promised (line 5-6) now run
through World 5. W5 DELIVERY is branch-in only (never rootable, same
budFromBud path as W3 Jumping / W4 Shooting) — a pet trains CARRY only
AFTER clearing the movement Ghost above, never as its first arc. Its
certification bar is EVENT_COUNT and INVERTED versus this file's
finish-time rungs: more deliveries is better, not fewer steps. Content,
the registration seam, and the measurement protocol are canonical in
research/w5-delivery-world.md — this file stays the record of the
movement arc (M0-GHOST) only.
