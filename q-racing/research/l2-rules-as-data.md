# L2 — Rules as Data (the mod layer) — design memo v2 (2026-09-05)

Owner rulings (recorded):
1. External creators build creative modes as DATA, never code (v1).
2. NEW (v2): the layer must be abstract enough that THE BASE GAME
   ITSELF is built on it — the tables are not a compatibility shim
   for modes, they are the engine's own rule representation. Row
   zero is racing.
3. NEW (v2): verbs must be abstract enough that EMERGENT ACTIONS
   compose from them — a verb is not "fire-at-crate"; it is a
   delivery mechanism whose effect is defined by what it hits.

Prerequisites met: deathmatch (#42) and harvest (#41) exist on
hand-cut seams; verb-frontier.md holds the budgets and reserved
classes. Companion finding that makes ruling 3 cheap: the sweep's
"free verbs" — BURROW is literally JUMP pointed at a new tile row,
IGNITE is FIRE pointed at one. The abstraction already wanted out.

## The verb model (ruling 3 made precise)

A VERB is three things, none of which mention a tile class:
- a DELIVERY GEOMETRY: how the action reaches a target
- an AFFORDANCE SENSE: input channel(s) saying "a valid target for
  this geometry is present"
- a LEGALITY rule: offered iff the affordance sense fires

The shipped verb set, restated abstractly:

| Verb | Geometry | Affordance sense (shipped) |
|---|---|---|
| MOVE/CONTACT | enter a cell | tile-speed/wall family |
| FIRE | cone, range 3, blocked by solids | "target in cone" (cols 28-30) |
| JUMP | traverse over the next cell | "traversable-barrier ahead" (31-32) |

An EFFECT is a table lookup: effect = transition[(geometry, tileClass
or entityClass)]. "Smash a crate" is not a rule in the engine; it is
the (FIRE, CRATE) row. "Deathmatch damage" is the (FIRE, CAR) row
with car params. Emergent actions are new rows, not new code:
(FIRE, FLAMMABLE) = ignite; (JUMP, DIGGABLE) = burrow; (CONTACT,
PLOT) = tend; (CONTACT, CAR) = ram when the ram row is enabled.

## The payoff that makes this the right architecture: affordance
## senses = emergent content is ALREADY PLAYABLE

The shipped senses are affordance-shaped, not identity-shaped: the
cone sense says "a fireable target is in the cone," not "a crate is
in the cone." Consequence, by construction: a fire-certified brain
CANNOT DISTINGUISH a novel fireable tile class from a crate — every
certified lineage in existence can play a creator's new FLAMMABLE
world with ZERO retraining, because its senses fire on the same
channels. Creators get an installed base of skilled players on day
one; players' bloodlines appreciate as content grows. This is the
single strongest economic argument for ruling 2+3.

MUST-VERIFY (experiment X-AFF, queued behind M-DM1b since the engine
files are busy): bind a second byte to the crate row (a new fireable
class the brain never saw), run a certified fire brain, measure
engagement parity with crates. Predicted pass by construction; if it
fails, the sense encoding has identity leakage and that leak — not
the table design — is the bug to fix.

## The four tables (a modeSpec; the BASE GAME is the default one)

1. TILE-CLASS TABLE — (tileByte, states[], transitions[{geometry:
   CONTACT|FIRE|JUMP|TIMER, from, to, delayTicks}], respawnTicks,
   affordances: {fireable, traversable, contactTransition},
   emits: eventClass). The DEFAULT table ships rows: track-speed
   tiles (CONTACT, engine-native), WALL, CRATE (FIRE: intact->
   smashed), HURDLE (JUMP: traversable), PLOT (CONTACT+TIMER chain).
   Reserved rows: HAZARD(placed), DIGGABLE, BELT, PICKUP-ITEM,
   FLAMMABLE/BURNING, CONDUCTIVE, BOULDER.
2. EVENT-REWARD TABLE — (eventClass, payee ACTOR|TEAM|SPLIT, amount
   int16). Generalizes the shipped crateReward/hitReward seam; empty
   = byte-exact legacy (the shipped invariant).
3. WIN-CONDITION — FINISH_ORDER | EVENT_COUNT(class, car|team) |
   ELIMINATION, + maxTicks. Racing's FINISH_ORDER is row zero, not a
   special case.
4. CAR/ENTITY PARAMS — (hp, teams[], startRotation). Cars are the
   one entity class; (FIRE, CAR) and (CONTACT, CAR) rows read these.

## What stays engine truth (never table-driven)

Delivery geometries themselves (cone math, jump edges, movement
physics), the sense encoder, TD kernels, collision-duel machinery,
commit-reveal, and the affordance channel assignments. Creators
compose geometries x classes; they never define a geometry. New
GEOMETRIES (a 4th verb) stay hard-fork-grade curated additions —
each costs head columns + a sense + the training law (verb-frontier
budget: ~3-6 action slots ever, ~6 unspent sense cols).

## Wager integrity + determinism (unchanged from v1, now hardened)

modeSpec immutable at registration; all values bounded (Q8.8 shaping
range, 3-4 custom tile classes/world, capped states and respawns);
tile-state overlays race-local (the crate pattern) so replays stay
self-contained and hashable; creatorAdvantageWarning extends to
modes; unplayable-by-construction specs (a tile with no affordance
binding) REJECTED at registration — the law of verbs as a gate.

## Migration plan v2 (inverted from v1 per ruling 2)

1. ENGINE PASS: introduce the default tile-class table and route the
   SHIPPED classes through it (crate, hurdle, plot-when-built). The
   regression bar is absolute: byte-identical replay hashes, full
   suite green. The table is memory-resident per race (one storage
   read), so gas should be flat — verify with GasProbe.
2. Deathmatch + harvest become table configurations (dm = car-hp
   params + (FIRE,CAR) row + ELIMINATION; harvest = PLOT rows +
   TEAM event rewards + EVENT_COUNT).
3. X-AFF experiment (affordance generalization) — the architecture's
   load-bearing claim, measured.
4. Only then open modeSpec to WorldRegistry registration.

## Open (owner) questions

- Fee/royalty for mode-bearing worlds (5 CDT placeholder; royalty
  ruling still open).
- Which reserved tile classes ship ENABLED at launch (each spends a
  sense channel from the frontier budget).
- Wagered WorldLoops ghosts: allow modeSpec worlds at launch or
  racing-only first (recommend racing-only until modes accumulate
  measurement history).

## The Minecraft boundary audit (owner probe, 2026-09-05)

Owner: "ensure it's adequately moddable — what in Minecraft couldn't
we do?" The honest line, and why each gap is or isn't a loss:

CAN (table-expressible): blocks-with-behavior (tile-class rows),
dimensions (worlds), world-gen (Workshop), visual mods (realms/
paints), win conditions (3 selectors). ONE TABLE AWAY (deferred by
owner ruling until demand): status effects (5th entity-status table
— poison/stun/slow/shield/burn as rows; the dodge 1-turn-stun would
be its first consumer); item depth beyond the carry bit.

CAN'T, and why it's fine:
- Crafting/item systems: off-genre; no loss.
- In-world creator economies: ANTI-GOAL (grief surface in wagered
  races); platform economy only.
- Redstone/tile computation + scripted NPC AI: two structural roots
  — (1) no-code L3 rejection (gas, wager grief), and (2) the players
  are frozen brains: a mechanic outside the sense bus + verb
  geometries is invisible and unusable regardless of engine support.
  The boundary in one line: SENSED-TILE BEHAVIOR + EVENTS + SCORING
  IS MODDABLE; NEW PERCEPTION OR NEW CHOICE IS PROTOCOL-GRADE.
- Scripted mobs get a BETTER substitute Minecraft lacks: creators
  stock worlds with certified GHOST brains — real trained behavior,
  no scripting language, feeds the breeding economy.

THE ONE WATCH-ITEM: objective scripting. EVENT_COUNT is single-step;
quest-shaped worlds ("do A then B then C") are inexpressible. Cheap
closure if creator demand appears: an EVENT-SEQUENCE win condition
(ordered eventClass list) — still data, sense-bound, bounded. Out of
v2 scope deliberately, like the status table: demand proves tables.
