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

## MEASURED (2026-09-05, X-AFF affordance generalization): PASS — and
## stronger than predicted: BYTE-IDENTICAL replays, not just parity

The memo's load-bearing claim (a fire-certified brain cannot
distinguish a novel fireable class from a crate) is CONFIRMED, in a
stronger form than the prediction: replays on the novel class are
byte-identical, seed for seed, to the crate replays. Harness:
test/XAffSim.t.sol (sims profile, test_xaff_fire_affordance).

THE SEAM (isFireable): the engine already routed every crate-byte
read through isCrate(), so the affordance predicate landed as a
2-line delegation — isFireable(b) = (b==0xF0 || b==0xF1) with
isCrate delegating to it (QRaceEngine.sol:168-169). That single edit
converted all 11 isCrate call sites (stateHash :367, overlay flip
:573, nnObserve skip :617, coneTarget :886, coneTargetDm :936,
jump-legality :994, landing speed :1105, jump-exec :1391,
contact-smash :1452, overlay seed :1799/:1802) to affordance-typed
at once. ZERO sites had to stay identity-specific.

One structural wrinkle, NOT a sense leak: 0xF1 carries bit0 (F_WALL),
which 0xF0 does not, so the six GENERIC wall checks that a crate cell
can reach needed a fireable-exclusion (`& F_WALL != 0 &&
!isFireable(b)`): engine calcNewPos :1082/:1091, jump landing
legality :998, jump exec :1394; TrackManager BFS step :146 and
jump-edge :138 (smashable => reachable, as 0xF0 already is). All six
are byte-exact for existing content (0xF0 already fails `& F_WALL`;
0xF1 is authored nowhere). Lesson for the tile-class table: "fireable"
must IMPLY "not a movement wall" at the affordance level — the table
should derive the movement row from the affordance bits, not from the
byte's flag nibble.

APPARATUS: ShootingSim recipe reused byte-for-byte — kind-2 movement
star (gateall seed 3) -> promoteBrain -> kind-3 shooter, fire columns
raised masked 0x0F0 on 0xF0-ONLY content (R0 point-blank ->
gate ladders 0x71/0x7A -> +crate walls 0x8E/0x97, 1360 races; the
shooter NEVER saw 0xF1). Eval: fresh salt 0xC3 (never trained), one
geometry painted three ways — all-0xF0 twin, all-0xF1 twin, mixed
(alternating junctions) — 8 rotating-seed evals each, pbp-decoded
(fires = lastAction 4-7, smashes = flags bit3).

THE PARITY TABLE (8 evals per arm, identical seeds):

| Arm | fires | smashes | finish mean x10 | finishes | spread |
|---|---|---|---|---|---|
| 0xF0 twin | 25 | 25 | 991 | 2/8 | [94,100] |
| 0xF1 twin | 25 | 25 | 991 | 2/8 | [94,100] |
| mixed     | 25 | 25 | 991 | 2/8 | [94,100] |

replayHash equality: F0==F1 on all 8 seeds, F0==MIXED on all 8 seeds.
Zero deviation on every metric — not "within the seed spread" but
EXACTLY the same races. This is the mechanism the memo predicted made
visible: no code path downstream of the isFireable predicate ever
reads the tile byte (senses light on coneTarget RANGE, stateHash maps
crate->flag, the overlay stores 0/1), so the brain's entire
input stream is identical between classes and the policy replays
verbatim. Certified lineages play novel fireable content not just
"as well" but IDENTICALLY. (The 2/8 finish rate is the known fresh-
draw variance of salt 0xC3 — irrelevant to parity, which compares
arms on the same draw.)

Full default suite (from q-racing/, after the seam): 254/254 green
(41 suites, 0 failed, 0 skipped) — the no-0xF1-content byte-exactness
bar holds; with no 0xF1 tile authored, isFireable is byte-exact with
the old `b == CRATE` and every legacy replay is unchanged.

Bonus JUMP/0xE1 parity: SKIPPED (coordinator ruling 2026-09-05,
machine fragility — fireable-parity only).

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

## MEASURED (2026-09-06, L2 engine pass step 1): the base game now
## RUNS ON the default tile-class table — byte-exact, flat gas

Migration plan v2 step 1 is DONE. The default TILE-CLASS TABLE exists
and every tile-identity/flag read on the engine's rule path routes
through it; racing is row zero, as ruled.

THE TABLE (q-racing/src/TileTable.sol): a library of internal pure
ROW functions — the "constant function" table form. Rows shipped:
affordances {fireable (CRATE 0xF0 + NOVA 0xF1), traversable (HURDLE
0xE0), movementBlocking}, flag rows {isWall/isSticky/isFinish/
isStart}, the speed row (high nibble, 0 -> 1 road), and the paint row
(D12 zero-nibble). The memory/fixed-array per-race form was REJECTED:
inlined pure functions compile to the same bytecode shape as the old
inline checks — zero storage reads, zero allocation — which is what
held the flat-gas bar. Reserved columns (states[]/transitions,
timerClass, emitsEvent, creator registration) stay step-2+ scope.

THE X-AFF LESSON IS NOW STRUCTURAL: movementBlocking is DERIVED from
the affordance bits — (F_WALL && !fireable) || traversable
(TileTable.sol:68) — so "fireable => not a movement wall" holds BY
CONSTRUCTION and the six hand-placed `& F_WALL != 0 && !isFireable`
exclusions are DELETED: engine calcNewPos x2 (QRaceEngine.sol:1230,
:1239), jump-landing legality (:1079), jump exec (:1564), TrackManager
BFS step (:158) and jump-edge (:148) — each is now one
movementBlocking() lookup. The cone shot-block checks (:974, :1019)
route through the same row (byte-exact: their isCrate branch runs
first, so the !fireable term is inert there).

SITE INVENTORY: 28 identity/flag sites in QRaceEngine.sol + 7 in
TrackManager.sol now route through the table; 0 sites could not.
The affordance predicates themselves delegate (isFireable/isCrate/
isHurdle QRaceEngine.sol:174-195; TrackManager.sol:41-62), which
converted all 11 isCrate sites and every hurdle site at once (the
X-AFF seam, reused); the stateHash flag ladder (:391-395),
applyTileEffects (:1253-1255), the actionReward sticky penalty
(:1832), nnObserve (:661), and the BFS finish/start seeds
(TrackManager.sol:122, :169) read flag/speed/paint rows. Grep-
verified: ZERO raw `& F_x` / `== 0xF0|0xF1|0xE0` / `>> 4 == 0`
checks remain on any engine or TrackManager code path.

OUT-OF-SCOPE COPIES (findings, deliberate, none a defect):
- MazeGen.sol duplicates the flag constants AND a copy of the
  stateHash observation ladder (MazeGen.sol:263-329) for authoring-
  time maze scoring — after this pass it is the ONLY unrouted copy of
  the tile semantics, i.e. the drift risk is now concentrated there.
  Queue for a later pass.
- Workshop.sol:308 counts finish tiles with an inline `& 4` —
  authoring-side publish gate, same class.
- The observation flag ALPHABET (0..6) and the ladder ORDER in
  stateHash stay engine code: that is the sense encoder, engine truth
  per this memo. Only its per-row predicates are table reads.
- The crate overlay state machine (Sim.crateIntact seeding/flip)
  stays engine code — it is the race-local state store the table's
  states[]/transitions column will formalize in step 2.

GAS (stash-swap before/after, the 30 Diff+Crates+Kind3 tests, same
seeds): total 2,095,173,301 -> 2,095,809,147 = +0.030%; worst single
test +0.42% (a 380k-gas fixture); the full-race replay trace
test_dump_trace went DOWN 36,103 (-0.22%) to 16,407,038. Flat.

BYTE-EXACTNESS: full default suite 254/254 green TWICE (41 suites,
0 failed, 0 skipped) — once mid-build after the core routing, once as
the final gate including the paint row. The Diff replay-hash test is
unchanged and its gas is run-to-run identical across the refactor —
the replay stream is untouched byte for byte.
