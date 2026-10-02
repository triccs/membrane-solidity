# World 3 — Shooting (design draft, 2026-09-04)

S3 groundwork (p3-staging.md): the first new-VERB world. Requires S2
(kind 3, SHOOT action, nnTrainMask) — shipped/building. Every design
choice below applies a measured curriculum law; nothing is guessed.

## The skill

SHOOT (action 4): destroy the nearest intact crate within 3 cells
along heading; costs the tick. The skill being taught is the
SHOOT-vs-ROUTE-vs-SMASH decision: when is clearing a crate at range
worth a tick vs detouring (route) vs driving through it (contact-smash
costs a tick AND requires adjacency)? Shooting pays when the crate
sits deeper than the detour is long, and pays best on crates 2-3 cells
out (contact-smash needs you adjacent; shoot reaches ahead).

## Why a raised bud can learn it without losing movement (the S2 bet)

W3 buds are PROMOTED kind-3 brains raised with nnTrainMask = 0x10:
only the SHOOT column trains; W1 features and movement columns are
frozen — the pet drives on its stacked movement policy while learning
WHEN to shoot. The plasticity law cannot touch frozen weights. The
learning problem is a single-column linear-in-features credit
assignment — the easiest TD problem this substrate has ever faced.
OPEN MEASUREMENT (first S3 experiment): single-column arising rate —
expect far better than the 1/5 youth lottery since nothing can churn.

## Track families (crate gauntlets)

All generator-driven (keccak-salted), canonical tiles (crates are
canonical 0xF0 — realm-usable day one):

- **G1 "crate gates"**: ladder idiom, but junction mouths are crated —
  a crate blocks the FAST side's entry (1 cell deep). Teaches: shoot
  the gate open at range vs take the slow side. The junction-choice
  skill (frozen, inherited) still picks the side; SHOOT unlocks it.
- **G2 "crate walls"**: corridor sections closed by full crate rows
  2-3 deep at varying distances. Contact-smash costs N ticks serially;
  shooting clears the line ahead while approaching. Teaches range use.
- **G3 "mixed gauntlet"**: G1 + G2 idioms + open detours, randomized —
  the family where shoot/route/smash all appear and the tick-optimal
  mix varies per draw.

## Curriculum (per the laws)

- LAW 3 (concept rungs need quality gates): the shoot decision is
  concept-flavored — an all-finish gate is blind-passable (a pet can
  contact-smash everything and still finish). W3 rungs are
  TIME-SCORED: gate = mean <= par + margin on a fresh draw, where par
  assumes correct shooting. The blind smash-everything strategy is
  slower by construction (crate rows cost serial ticks) and fails the
  gate.
- Rung ladder: R0 single crate, point blank (learn the action exists —
  eps exploration must discover a 1/6 action; structured-init note:
  the SHOOT column starts zero so early Q is neutral, exploration
  finds it) -> R1 crate at range 2-3 (shoot beats approach+smash) ->
  R2 crate gates (G1, shoot-vs-side-choice) -> R3 crate walls (G2) ->
  R4 mixed gauntlet pool (G3 x4, LAW-2-funded budget).
- LAW 2 (breadth priced in races): W3 pool = 4 G3 tracks + rungs; fund
  the gate era accordingly (start 3200, tune).
- Trial: fresh G3 draw, never trained, time-scored bar calibrated by
  the #21/#32 protocol (fixed-seed calibration then 40-attempt grind
  hardening) once content exists.
- Probe cadence 40-80 races (the twice-confirmed wander lesson).

## Dailies & Ghost fiction

Daily = fresh G-family draw, params escalate (crate density, range
mix). The W3 Ghost is a crate fortress; its fiction: a boss that
hides behind walls you must shoot through. Beating it certifies the
shoot decision generalized — and the certified node carries movement
+ (if broad-youth) venturi + shooting.

## Measured (2026-09-05 overnight)

- Curriculum measurement (ShootingSim test_w3_curriculum, 6 promoted
  children, masked 0x0F0, R0 -> gates -> mixed pool, 1360 races): all
  6 improve; best band 522-680 on held-out G-draws, weak tail
  855-958. The shoot-certified band separates at roughly <=700-750;
  Trial calibration (rotating-seed strong-vs-untrained arms) running —
  bar DRAFT pending its gap. Movement preservation exact throughout
  (the legality-mask lock). Raw-vs-curriculum: the rung ladder buys
  the best cases (522-611) over flat training's 673-820 tops.

## Open before build

- S2 lands (kind 3 + SHOOT + mask) — building now.
- Single-column arising measurement (the first S3 experiment).
- Par computation for time-scored gates (generator must emit par with
  correct-shooting assumption — extend the builder).
- Crate-sense columns for the NN (S2 deferred them): does the frozen
  W1 see crates AS walls well enough to learn ranged shooting, or does
  W3 need a crate column activated? Measure before adding (Tier-A
  lesson: senses cost convergence unless decision-relevant).

## 2026-10-02 update: shipped as World 4 "Shooting", v2 crate families

The shipped crate world is **W4**. Its content now comes from
`FlowTracks` kinds `crun` / `cjunc` / `cjog` / `ctrial2`. Every crate row or
wall spans the route, so a W1-certified non-shooter cannot finish any draw.
- **Lessons:** R0 + `cjunc` 0 + `cjog` 4.
- **Trial:** 16 `ctrial2` draws (1,512 layouts).
- **Held-out results:** certification 80 / 78 / 92% per line; untrained,
  blank and Genesis controls 0; Trial gas 25.4M.

See research/campaign-trials.md §17.
