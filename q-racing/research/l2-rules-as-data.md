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
  DRIFT RISK CLOSED (2026-09-06, cleanup pass): the `Learnability`
  library (MazeGen.sol) no longer keeps a private copy of the tile
  semantics. Its stateHash ladder now reads TileTable rows
  (isWall/isSticky/speed>=DEFAULT_BOOST_SPEED/isFinish/isPaint) — a
  byte-exact mirror of QRaceEngine.stateHash minus the crate/hurdle
  prefix (class bytes are authored nowhere in a generated maze) — and
  aliasPct's wall/finish reads route the same way; the four duplicated
  flag constants (F_WALL/F_STICKY/F_FINISH/DEFAULT_BOOST_SPEED) are
  DELETED from Learnability. The ladder ORDER + flag ALPHABET (0..6)
  stay engine truth (the sense encoder), as ruled — only the per-row
  predicates became table reads. STILL LOCAL, deliberately: (a)
  aliasCap's NORMAL_ROAD (0x10) / PAINT_ROAD (0x00) byte markers are an
  AUTHORING heuristic ("does this track carry both a plain-road and a
  paint tile"), not tile-class identity — TileTable has no such row and
  isPaint(b) (b>>4==0) would BROADEN the 0x00-exact match, so routing it
  would change behavior; (b) the MazeGen GENERATOR library (its own
  F_WALL/F_STICKY/F_FINISH/F_START at the top of the file) is the tile
  WRITE-path encoder — it authors the byte encoding via set()/bytes1(),
  generation-specific by construction, and its constants are needed for
  those writes. Neither is a read-side duplicate of the engine's
  observation semantics, so neither is a drift risk.
- Workshop.sol:308 counts finish tiles with an inline `& 4` —
  authoring-side publish gate, same class. CLOSED (2026-09-06): now
  `TileTable.isFinish(...)` (Workshop imports TileTable).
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

## MEASURED (2026-09-06, L2 step 2a — deathmatch as mode config): the
## first MODE is now DATA — deathmatch reads a per-race ModeSpec, racing
## is winCondition row zero, byte-exact + flat gas

Migration plan v2 step 2 (deathmatch half) is DONE. The deathmatch
plumbing no longer branches on the implicit `cfg.dmHp > 0` flag; it
reads a per-race MODE SPEC derived from RaceCfg at init. Racing is
winCondition FINISH_ORDER with an empty event table — row zero, as
ruled. Scope was 2a only: harvest/PLOT (2b) and creator registration
(step 4) are untouched; RaceCfg keeps its external shape (zero ABI /
storage / caller change).

(1) THE MODESPEC SHAPE (QRaceEngine.sol:576-623). An internal struct
built ONCE per race by `buildMode(RaceCfg) pure` (:612) and stored in
`Sim.mode` (:657); wired at race init right after the cfg defaults
(runRace :2088). It bundles THREE of the four L2 tables:
  - WIN-CONDITION: `winCondition` FINISH_ORDER|ELIMINATION — the
    finish/allDone rule.
  - the (FIRE,CAR) ENTITY row toggle `entityFireRow` + CAR/ENTITY
    PARAMS `carHp` (starting HP/car).
  - EVENT-REWARD rows, re-keyed from the shipped seam: SMASH (<-
    crateReward/crateRewardTeam, {amount, payee ACTOR|TEAM}) and HIT
    (<- hitReward, ACTOR-only in v1), plus `hitPenalty` (the dodge
    defensive credit). `amount == 0` is the DISARMED early-out that
    keeps every legacy replay byte-exact — identical to the old
    crateReward/hitReward == 0 checks.
The mapping is 1:1 and total: `dm = dmHp>0`; winCondition = dm ?
ELIMINATION : FINISH_ORDER; carHp = dmHp; entityFireRow = dm;
smashReward = crateReward, smashPayee = crateRewardTeam ? TEAM : ACTOR;
hitReward = hitReward, hitPayee = ACTOR; hitPenalty = hitPenalty. So
every mode read below is provably byte-exact with the `cfg.dmHp > 0` /
`cfg.crateReward` check it replaces.

(2) DM BRANCH SITES RE-ROUTED — 18 executable reads, 0 that could not
be expressed as mode config:
  - 9 `cfg.dmHp > 0` gates -> `s.mode.entityFireRow` (fire/sense/
    legality/dodge) or a win/param read: dodge-threat sense :767,
    cone DM-target sense :775, legalMask9 fire legality :1114,
    legalMask10 dodge legality :1223, dodge-stun :1588, deferred DM
    fire intent :1657, seed-rotated fire resolution :1710; hp seed
    `carHp>0`/`carHp` :2162-2163; DM readout `winCondition ==
    ELIMINATION` :2243.
  - the finish/allDone loop now reads winCondition (:2198-2201): a car
    is done if finished, or — under ELIMINATION — eliminated. Byte-
    exact because dmOut can ONLY be set under an entityFireRow-gated
    pass, so the `elim &&` term never changes the result.
  - the reward seam: smashCredit + hitCredit COLLAPSED into one
    generic `eventReward(s, car, i, eventClass)` (:1927) keyed off the
    mode's event table — EV_SMASH reads smashReward/smashPayee
    (+smashPerTick|histCrate), EV_HIT reads hitReward (+histHit); the
    four call sites (NN + tabular reward folds) now pass EV_SMASH/
    EV_HIT (:2006-2008, :2033-2034). `defCredit` re-keyed to read
    `mode.hitPenalty` (:1946). The 4 allocation gates in runRace
    (histCrate :2152, histHit/histDef :2162-2165, smashPerTick :2188)
    read the mode too, so allocation and fold stay consistent.

(3) WHAT COULD NOT BE MODE CONFIG — stays ENGINE TRUTH, and that is
CORRECT per the memo's "geometries stay engine truth" rule (each is a
DELIVERY GEOMETRY / status mechanism the mode only TOGGLES, never
defines):
  - the cone scan geometry AND its car-before-crate priority
    (coneTargetDm called before coneTarget, :1657) — a delivery
    geometry + scan-priority, engine truth. The mode decides only
    WHETHER the (FIRE,CAR) row is enabled (entityFireRow), not how the
    cone reaches a target.
  - the seed-rotated fire-resolution rotation `mixSeed(seed,tick)%n`
    (:1710) — the FAIRNESS PRIMITIVE (#45/#46). It is a resolution-
    ordering geometry, not table data; entityFireRow gates whether it
    runs, but the rotation math is engine truth (comment added at the
    site).
  - the DODGE verb + its STUN status effect (kind-4 kernels, threat
    sense, 1-tick stun) — a new verb geometry + a status effect. The
    L2 status-effect table is the deferred 5th table (memo "ONE TABLE
    AWAY"); until it lands, dodge/stun stay engine code. hitPenalty
    (the dodge reward) IS in the mode, but the stun mechanic is not.
    Consistent with dodge being BENCHED (#46, no operating point).
  - the hp decrement / dmOut freeze itself is the (FIRE,CAR) row's
    EFFECT transition; carHp is the param. Enabled by the mode, but
    the transition logic is engine code (the states[]/transitions
    column that would formalize it is deferred with the crate overlay,
    per step 1).
  - `dmStunNoHist` (a stun-history measurement knob) left reading cfg
    directly — a measurement axis, not a mode-config axis, and part of
    the deferred status-table surface.

(4) GAS (same stash-swap method as step 1: sum of the 30 Diff+Crates+
Kind3 tests, same seeds): 2,095,809,147 -> 2,096,295,449 = +0.0232%.
Comparable to step 1's +0.030%. The cost is the one per-race buildMode
call + the ModeSpec allocation (a per-RACE struct, NOT the per-cell
memory struct step 1 rejected). Worst single test +0.45% (the
16.4M-gas full-race trace test_dump_trace, small absolute); the two
~955M-gas promote sweeps moved +0.020%/+0.021%. Flat, as predicted for
a one-struct-per-race derivation. NB step 1's "after" total is this
run's baseline verbatim (2,095,809,147) — method parity confirmed.

BYTE-EXACTNESS: full default suite 254/254 green (41 suites, 0 failed,
0 skipped). No default-suite test asserts a stored replayHash constant
(Diff/test_dump_trace is a trace DUMP, not a hash assert); the enforced
bar is the behavioral suite — Crates/Kind3 assert concrete race
outcomes, positions, and rewards, and all pass. The pbp/rps replay
stream is untouched by construction: no geometry, chooseAction,
writeSnapshot, or reward VALUE changed — only the SOURCE of the dm
gates moved from cfg to the 1:1-derived mode. The deathmatch sims that
encode the measured dynamics (DeathmatchDuelSim/DodgeSim/CurrSim/Sim,
all `*Sim.t.sol`) are in the DEFAULT-EXCLUDED set and were NOT run
(machine fragility; they OOM under the sims profile) — their semantics
are preserved by the same 1:1 equivalence, not re-measured here.

ARCHITECTURE NOTE: the ModeSpec lives in QRaceEngine.sol (co-located
with RaceCfg/Sim) rather than a ModeTable.sol library, deliberately —
it is INTERNAL, per-race, and derived, so a cross-file library would
add via_ir inlining surprises for zero gain at this step. When creator
registration lands (step 4) and modes become externally-supplied data,
this is the struct that graduates into the WorldRegistry-facing table.

## MEASURED (2026-09-06, L2 step 2b — harvest on the tables): the FIRST
## tile class with a STATE MACHINE + TIMER, and the EVENT_COUNT win
## condition — real plots, byte-exact legacy, division of labor reproduced

Migration plan v2 step 2 is COMPLETE. Deathmatch became config in 2a;
harvest is now built ON the tables too — the PLOT tile class carries the
states[]/transitions + timerClass columns the step-1 memo reserved, the
HARVEST event routes through the 2a generic eventReward seam, and the
EVENT_COUNT win condition ships. Scope was 2b only: creator registration
(step 4) is untouched; RaceCfg stays additive (zero-value = byte-exact).

(1) THE PLOT ROW + OVERLAY + TIMER. The default tile-class table gains a
CONTACT class: PLOT byte 0xD0 (TileTable.sol:44, isPlot :64). Same
encoding family as CRATE/HURDLE (all flag bits clear, unused speed
nibble), authored nowhere in existing tracks -> byte-exact. It is
NON-BLOCKING by construction (movementBlocking(0xD0) already false:
F_WALL clear, not traversable), so the BFS treats it as passable with NO
TrackManager change (same as crates). The SPEED row special-cases it to
road (TileTable.speed :93 returns 1 for a plot, so its 0xD nibble never
reads as a boost pad and applyTileEffects lands it at speed 1). The race-
local STATE overlay extends the crate-overlay pattern (QRaceEngine.Sim:
plotState bytes + plotTendTick uint16[], seeded by ONE tile scan MERGED
into the crate scan in runRace so a plot-free race still pays a single
grid pass). States: untended(0)/tended(1)/ripe(2)/harvested(3). The
TIMER is LAZY — RIPE is DERIVED, never stored: plotStateAt (QRaceEngine.
sol) reads a tended plot as ripe once mode.ripenTicks ticks have elapsed
since plotTendTick, so there is NO per-tick cell scan (the crate-overlay
discipline: act only on contact/observe). Transitions: (CONTACT,
untended)->tended (records tendTick); tended -TIMER-> ripe (lazy);
(CONTACT, ripe)->harvested (emits EV_HARVEST). CONTACT fires on ENTRY
only (position changed) in the simulateTick apply loop — a camped car
does NOT re-trigger, so the ripen delay forces routing away and back.
Non-blocking, so unlike the crate contact-smash the move is not reverted.

(2) THE HARVEST EVENT + EVENT_COUNT WIN CONDITION. HARVEST is a new
eventClass EV_HARVEST=2 keyed into the 2a eventReward seam (QRaceEngine.
eventReward): TEAM payee per the finding-#41 ruling, amount from
mode.harvestReward, TEAM basis Sim.harvestPerTick[tick] (the exact shape
of smashPerTick), ACTOR basis Car.histHarvest. Folded in BOTH reward
loops (NN + tabular) beside EV_SMASH/EV_HIT; amount 0 is the DISARMED
early-out (no fold, no allocation) so a plot-free race is byte-exact. The
WIN-CONDITION table gains WIN_EVENT_COUNT=2 (ModeSpec.winCondition +
winEventClass/winTeamSum): the race runs the FULL maxTicks (no all-done
early break) and the winner is the event tally at the limit (rankCars
EVENT_COUNT branch ranks by Car.harvests desc; getLastRaceHarvest
readout). Under EVENT_COUNT a finish tile is a BFS/progress ANCHOR only,
NOT a racing goal (applyTileEffects gains a noFinish param = winCondition
== WIN_EVENT_COUNT, so a pet never freezes on it and farms the clock) —
harvest's tend+come-back cycle is intrinsically incompatible with one-way
FINISH_ORDER racing, so EVENT_COUNT is the natural win condition for it.
FINISH_ORDER content stays byte-exact: no existing track authors a plot,
every plot/harvest path is gated on plotState.length / harvestReward, and
rankCars/applyTileEffects branches are dead unless winCondition changes.

(3) THE SENSE BINDING + BUDGET SPEND. Plots ride the SAME 4-directional
route channel crates/walls use (raceStateHash): an actionable plot ahead
lights flag value 7. "Actionable" is AFFORDANCE-shaped — untended OR ripe
(the two CONTACT-transitionable states) merged into one sense
(plotActionable), exactly as the fire cone senses say "fireable in cone"
not "crate in cone"; a tended-unripe or harvested plot reads as plain
road (flag 4). BUDGET SPEND: ZERO NN ext columns (the ~6 reserved verb-
frontier sense cols are untouched) — the cost is ONE flag-alphabet value
(7, previously unused; the alphabet was 0..6) in the EXISTING channel.
This is the faithful analog of #41's crate proxy, which used the same
tabular route channel (intact crate = wall flag 0, smashed = road flag 4);
the plot sense is the same channel, one new value, and a farm-trained (or
future certified) tabular brain sees plots through the observation stream
it already reads. (nnObserve also excludes plots from the tierA tile-speed
bucket for robustness, though a plot's road speed already emitted 0.)

(4) THE #41 REPLICATION ON REAL PLOTS (test/Farm2Sim.t.sol, sims profile,
budget 2400, ticks 30, ripen 2, harvestReward 25; 10 plots in two 1-wide
wall-bounded dead-end lanes off a top corridor, no idle bay; 2 co-trained
tabular pets; harvests decoded from replay bit3, lane by x). The crate
PROXY is gone — these are real plots with the full tend->ripen->harvest
cycle. Results (max 40 = 10 plots x 4 eval races; ownership = both pets
productive AND opposite dominant lanes; spec = harvests in each pet's own
lane):

| Arm | rep | totalHarvests | ownership | specialization |
|---|---|---|---|---|
| A INDIV | 0 | 38/40 | YES | 38/38 (100%) |
| A INDIV | 1 | 40/40 | YES | 40/40 (100%) |
| B TEAM  | 0 | 23/40 | no  | 20/23 |
| B TEAM  | 1 | 38/40 | YES | 38/38 (100%) |

VERDICT: division of labor is REPRODUCED on the real plot machinery —
TEAM credit gives clean role-splitting (rep1: 38/40, lane ownership, 100%
specialization). The load-bearing qualitative result is STRONGER than a
single arm: whenever both pets are productive, specialization is ~100%
and they own OPPOSITE lanes — the 1-wide dead-end lane STRUCTURALLY
forbids the both-in-one-lane pile-up, so there is no "pile-up" failure
mode at all; the only variance is whether the second pet stays productive
(a co-training-collapse artifact that hits BOTH arms, e.g. TEAM rep0's
23/40 and INDIV was clean only because direct credit resists it better).

INVERSION vs the crate proxy (a real finding, not a regression): #41
found TEAM strong / INDIVIDUAL fragile (pile-up). On real plots INDIVIDUAL
is the ROBUST arm and TEAM is the fragile one. The cause is structural,
not a credit-model change: #41's crates BLOCKED the lane, so two pets on
one lane QUEUED (visible pile-up penalty) — that penalty is what made
individual fragile and taught team to split. Non-blocking dead-end plot
lanes remove the pile-up entirely (collisions already keep one pet per
1-wide lane), so individual credit is clean; and without FINISH_ORDER
racing pressure (which harvest's come-back rules out) team credit's
free-rider tendency surfaces as the second pet occasionally atrophying.
NET: the coop-credit hook works identically on real plots; the field
geometry, not the credit rule, decides which failure mode is live.

(5) GAS (stash-swap, sum of the 30 Diff+Crates+Kind3 tests, same seeds):
2,096,295,449 -> 2,110,081,084 = +0.66%. Higher than step 1 (+0.03%) /
2a (+0.023%) because 2b is a FEATURE, not a pure refactor: the cost is the
third per-step eventReward (EV_HARVEST) fold in the reward loops plus the
per-tick plotState.length gate on the hot training path (raceStateHash /
apply loop), amplified by the ~960M-gas kind-3 promote sweeps. The plot
tile scan was MERGED into the existing crate scan (one grid pass, not two)
— a naive separate scan measured +0.72%; the merge recovered ~1.4M gas.
NB the baseline 2,096,295,449 equals the 2a "after" total verbatim, so the
method matches step 1/2a exactly.

(6) BYTE-EXACTNESS / FULL SUITE: full default suite 254/254 green (41
suites, 0 failed, 0 skipped) on the final tree. No default-suite test
authors a plot, so every plot/harvest/EVENT_COUNT branch is dead there
and the behavioral suite (Crates/Kind3 assert concrete outcomes) is
unchanged; the Diff trace test's gas is run-to-run identical. Farm2Sim is
a *Sim research harness (excluded from default, included in sims) — the
filename deliberately ends "Sim.t.sol" (a "FarmSim2" name would NOT match
the `test/*Sim.t.sol` glob and would leak the 25-billion-gas sim into the
default regression suite; caught and fixed during this pass).

ARCHITECTURE NOTE: the plot STATE overlay + LAZY timer live in the engine
(race-local, replay-self-contained), exactly as the crate overlay does —
the step-1 memo's reserved states[]/transitions/timerClass columns are
realized as engine-truth race state, NOT table data, because they are the
per-race MUTABLE store the (immutable) tile-class row points at. When
creator registration lands (step 4), the PLOT row's {ripenTicks, event,
transition set} graduate into the WorldRegistry-facing table; the overlay
machinery stays engine truth (the crate/plot pattern is the store, the
table is the schema).

## OWNER RULINGS (2026-09-06) — step-4 gates resolved

1. TILE CLASSES: launch ALL reserved rows (HAZARD, DIGGABLE, BELT,
   PICKUP-ITEM, FLAMMABLE/BURNING, CONDUCTIVE, BOULDER). Rationale:
   a pet's skillset reads as SLOTS THAT FILL — with branching,
   training a skill that goes unused costs a lineage little; creator
   usage decides which skills earn the space. Engineering note that
   makes this cheap: step 2b proved a class can bind to the EXISTING
   route-flag alphabet at zero new channels (PLOT = flag 7); spend a
   dedicated Tier-C channel only where a class truly needs one.
2. NO WORLD FEES: registration fees dropped (the 5 CDT placeholder
   dies). Creator revenue = a WAGER RAKE instead: world + race
   creator take ~3% of any wager/tournament pot; the % is
   volume-tunable by owner ruling.
3. WAGERS ARE AN ESCROW, NOT A WORLD FEATURE: any two agreed parties
   can run a wagered match on any content/mode — a P2P escrow system
   (commit-reveal + frozen-clone invariants carry over from
   WorldLoops/PocketGP). Worlds don't gate wagers; they earn rake
   from them.
4. ENTRY COSTS: none for modes/worlds (deathmatch, harvest, dailies).
   Entry costs exist ONLY inside wagered tournaments.
5. VERBS: adopt EVERYTHING viable — maximize creator optionality.
   Tier-1 (RAM, CARRY, DRAFT) measurement lanes greenlit, RAM first;
   Tier-2 reservations proceed as gates clear.

RULING ADDENDUM (2026-09-06): the ~3% wager rake splits EVENLY
between world creator and race/track creator. Creatorless content
(base tracks, protocol worlds) routes its rake share to the
protocol RevenueDistributor.

RULING ADDENDUM (2026-09-27, SUPERSEDES the creatorless routing above):
the rake goes ONLY to creators, never the protocol. A creatorless side's
half is simply NOT TAKEN — it stays in the pot for the winners; if both
sides are creatorless the rake is 0. SHIPPED in WagerEscrow._payRake
(returns the amount actually taken; revDistributor + setRevDistributor
and the constructor's 5th argument removed). The 3% itself is under
owner re-examination (rakeBps is owner-settable to 0, no code change).
Also 2026-09-27: 8-pet paid races = a WagerEscrow tournament on the
measured venues, whose operating point (maxTicks, contentionMode, duel
game) is a WRITE-ONCE per-track venue preset that overrides the pot's
Content at propose/create (Content gained `contentionMode`).

## SHIPPED (2026-09-06, wager escrow): the creator-revenue spine —
## q-racing/src/WagerEscrow.sol + test/WagerEscrow.t.sol

The rulings above are BUILT. WagerEscrow is a P2P ESCROW (not a World
feature): any two agreed parties, or an N-entrant field, run a wagered
match on ANY content/mode; worlds don't gate wagers, they earn rake.
Entry costs exist ONLY here (a tournament's entry stakes ARE the pot);
modes/worlds/dailies stay free. It reuses — does not reinvent — the
WorldLoops/Wagers/PocketGP machinery.

(1) CONTRACT SURFACE (WagerEscrow.sol).
  1v1 escrow (states None->Open->Locked->Settled/Void):
   - propose(Content,stake,opponent,car,commit) — burns stake, commits
     the immutable modeSpec, snapshots the rake payees, fixes the
     proposer's seed-secret. opponent==0 = open to anyone.
   - accept(id,car,commit) — burns the matching stake, FREEZES BOTH
     brains into commit-scoped clones, fixes a FUTURE seed block.
   - reveal(id,secret) — either party, any order (BadReveal on mismatch).
   - settle(id) — permissionless; both reveals + mined seed block; races
     the two frozen clones, reads the winner MODE-AWARE, pays pot-rake;
     re-arms if the blockhash aged out; refunds both on a tie.
   - claimForfeit(id) — past targetBlock+COMMIT_TTL: the lone revealer
     wins by forfeit; if neither revealed, void + refund both.
   - cancel(id) (proposer, Open) / expire(id) (anyone, Open past
     PROPOSAL_TTL) — refund the proposer.
  N-entrant tournament (single up-to-8-car race, ladder by placement):
   - createTournament(Content,stake,maxEntrants) / enterTournament
     (burn stake + freeze a per-entry clone, one entry/wallet) /
     startTournament (creator, >=2 entrants, fix seed block) /
     settleTournament (permissionless; rank mode-aware; pay the top
     half by a linear ladder; re-arm on stale hash) / cancelTournament
     / expireTournament (refund every entry).
  Admin: setRakeBps (<= MAX_RAKE_BPS=1000, i.e. 10% code cap;
  DEFAULT_RAKE_BPS=300), setRevDistributor, transferOwnership — the
  owner can touch NOTHING but the bounded rake param + the rev address.
  INVARIANTS: stakes escrowed by BURN, minted only on payout/refund; no
  stuck-funds path (every Open cancellable/expirable, every Locked 1v1
  resolvable, every tournament refundable-while-open and settle-always);
  reentrancy-guarded + CEI (status flipped before any mint); modeSpec
  immutable once accepted; frozen clone carIds keccak-disjoint
  ("WE.frozen"/"WE.tour").

(2) COMMIT-REVEAL + BRAIN-FREEZE CARRIED OVER (the load-bearing money-
    race invariants; WorldLoops proved SEED HIDING ALONE IS
    INSUFFICIENT).
  - FUTURE-BLOCKHASH: accept (1v1) / start (tournament) fixes
    targetBlock = block.number + SETTLE_DELAY; the seed folds
    blockhash(targetBlock), unknowable to everyone until mined; stale
    hash RE-ARMS to a fresh block (mirror Wagers.settle /
    WorldLoops.settleWorldGhost).
  - COMMIT-REVEAL (1v1): each party commits keccak256(secret) and
    reveals at settle; the seed folds BOTH secrets with the blockhash,
    so no secret can steer a known seed, and forfeit-on-non-reveal makes
    revealing the dominant strategy (payoffs equal an honest race). The
    tournament's N-car single race is blockhash-seeded (nobody can steer
    it), so per-entrant secrets add no security and are omitted by
    design.
  - BRAIN-FREEZE via CLONE: at accept/entry each brain is copied into a
    frozen clone (breedBrains(car,car,clone,seed,0,100) — the exact-copy
    idiom, WorldLoops.sol:288) and the CLONE races at settle; the clone
    is a carId no one trains, so once the seed is public the raced brain
    can't be re-ground. VERIFIED discriminatingly (test): after accept
    the live original is wiped to empty, and the frozen clone STILL wins
    — settle raced the snapshot, not the mutated original.

(3) RAKE FLOW (taken off the top, BEFORE payout):
    pot = sum(stakes, all burned at commit)
      -> rake = pot * rakeBps / 10_000            (default 3%, cap 10%)
           -> worldShare = rake/2  -> world creator  (WorldRegistry
              .worldSpec) OR RevenueDistributor if creatorless
           -> trackShare = rake-worldShare -> track creator (Workshop
              .publisherOf) OR RevenueDistributor if creatorless
              (both creatorless => ONE mint of the whole rake to the
               RevenueDistributor = the base-content BYTES sink)
      -> distributable = pot - rake
           -> 1v1: minted to the winner (or split back as stakes on a tie)
           -> tournament: linear placement ladder over the top ceil(n/2)
              places (weights n,n-1,...; dust unminted; n==2 =>
              winner-take-all)
    THE BURN QUESTION (decided): there is NO separate burn on top. For
    base/protocol content the WHOLE rake leaves player circulation to
    the RevenueDistributor — the same sink the legacy Wagers rake-BURN
    preserved — and for creator content that same rake becomes creator
    revenue. Rake IS the sink/revenue, per the ruling. Creators are
    snapshotted at propose/create (immutable payees, wager-integrity).

(4) MODE-AWARE OUTCOME. FINISH_ORDER: runRace subject rank (rank 0 =
    car A). ELIMINATION (dmHp>0): getLastRaceDm's `alive` bitfield (NOT
    rank — rank reflects track progress at elimination, not survival;
    tournament ladder scores survivors > dead, then hits / later
    out-tick). EVENT_COUNT (winCond==2): getLastRaceHarvest tallies.
    Ties (equal tally / both survive) return each stake, no rake.
    Content validation rejects winCond==1 (engine-internal), EVENT_COUNT
    with harvestReward==0 (undecidable), and an out-of-range trackId.

(5) TEST INVENTORY (test/WagerEscrow.t.sol, default profile, mocked
    Workshop/WorldRegistry so creator vs creatorless is controllable;
    strong+empty WorldCampaign buds give deterministic FINISH_ORDER):
    1v1 happy-path strong-wins; freeze-clone-races-snapshot (wipe
    original, clone still wins); commit-reveal seed hardening (no settle
    without both reveals / bad reveal / single settle); settle-before-
    seed-block; re-arm past window; forfeit (lone revealer wins);
    void-refund (neither reveals); cancel + expire refunds; tie via
    EVENT_COUNT (plotless => 0/0) and via ELIMINATION (both survive);
    rake split x3 (both creators / creatorless-world / both-creatorless);
    rake bounds + owner gate; content validation; tournament ladder+rake
    (4 entrants, top-half paid, value conserved); tournament cancel
    refund; tournament guards (bounds/one-entry/full/too-few). 19 new
    tests, all green. FULL DEFAULT SUITE: 295 tests across 43 suites,
    0 failed, 0 skipped (276 existing + 19 new; the baseline grew past
    the memo's 254 via concurrent L2 lanes).

    Coverage note: decisive ELIMINATION/EVENT_COUNT outcomes (shooter
    kills, real harvests) are measured by the engine's own mode sims
    (DeathmatchDuelSim/Farm2Sim); the escrow tests verify the winner-
    READING wiring per mode + the tie rule, not the engine mechanics.

DELIBERATE v1 SIMPLIFICATIONS (follow-ons, none a defect): (a) no
PetNFT ownership / health / scoutable gate on the fielded car — the
clone race is non-destructive and the rake targets CONTENT creators not
pet owners, so the Wagers scouting-consent gate is orthogonal; graft it
later if consent is wanted. (b) tournament fields cap at 8 (engine car
limit) — larger fields would need a bracket (Tournament.sol exists).
(c) BYTES routed to the RevenueDistributor sit there as protocol
revenue; a BYTES-aware distributor / conversion is a launch item (see
runbook).

## SHIPPED (2026-09-06, L2 step 4 — creator modeSpec registration)

Migration plan v2 step 4 is DONE: modeSpec is open to creator
registration in WorldRegistry. The engine (steps 1-2b) already runs the
modes; this pass added ONLY the registration + validation layer, per
plan. Uncommitted on feat/qracing-gas-ceiling.

(1) REGISTRATION SURFACE + SPEC SHAPE — WORLD-LEVEL, not per-rung.
`registerModeWorld(rungs, trial, barX10, dnf, maxTicks, name, ModeSpec)`
(WorldRegistry.sol) registers a world WITH an immutable creator
ModeSpec; plain `registerWorld` is unchanged and stores no spec
(hasMode=false, all-zero spec == FINISH_ORDER racing — default-absent
is byte-exact legacy). WORLD-level was chosen over per-rung because a
world is ONE certification curriculum: every rung trains the same mode
the trial certifies — a per-rung mode could certify ELIMINATION at a
trial whose rungs taught FINISH_ORDER, which is incoherent; and the
wager lane prices a world by ONE mode. The registry ModeSpec
{winCondition, carHp, smash/hit/harvest reward+payee, hitPenalty,
ripenTicks, winEventClass/winEventTeam, tileClasses bytes} maps 1:1
onto the RaceCfg fields QRaceEngine.buildMode consumes. IMMUTABILITY is
by construction: no setter exists; re-registration mints a new worldId
(wager integrity — a spec can never change under an open pot). Views:
`worldModeSpec(worldId) -> (bool hasMode, ModeSpec)` for the app +
wager lane; `WorldModeRegistered` event for indexers. All pre-existing
surfaces (worldSpec, trialTrackOf, creatorAdvantageWarning,
publisherOf-based integrity) are untouched/additive-only.

(2) VALIDATION RULE INVENTORY (the law-of-verbs gate,
WorldRegistry._validateMode, runs BEFORE any external call):
  - winCondition ∈ {FINISH_ORDER 0, ELIMINATION 1, EVENT_COUNT 2}
    (the three shipped selectors) else BadWinCondition.
  - carHp: ELIMINATION requires 1..MAX_CAR_HP=128 (shipped playable
    range: duels hp 40-64, practice 100); any other mode requires 0
    (an HP with no elimination rule would mis-derive the engine's dm
    branch) else BadCarHp.
  - |smashReward|,|hitReward|,|hitPenalty|,|harvestReward| <=
    MAX_EVENT_REWARD=1024 (~40x the largest shipped value: crate 8,
    hit 8, harvest 25 — Farm2Sim HREWARD) else BadReward.
  - ripenTicks <= MAX_RIPEN_TICKS=64 (shipped: 2; engine default 3;
    0 allowed = engine default) else BadRipenTicks.
  - EVENT_COUNT requires maxTicks != 0 (the tally needs a finite
    clock; the engine runs the FULL budget under EVENT_COUNT) and
    winEventClass ∈ {EV_SMASH, EV_HIT, EV_HARVEST}; non-EVENT_COUNT
    modes must leave winEventClass/winEventTeam zero, else
    BadEventCount.
  - tileClasses: <= MAX_CUSTOM_TILE_CLASSES=4 distinct bytes (memo
    bound), no duplicates, and EVERY byte must pass
    TileTable.registerableClass — affordance-bound (fireable/
    traversable/plot) OR reserved-launch-enabled; else
    TooManyTileClasses / DuplicateTileClass / UnboundTileClass. An
    unplayable-by-construction spec cannot register.

(3) INERT-DEGRADE FOR NOT-YET-BUILT CLASSES (the owner's "all reserved
rows launch-enabled" ruling made safe): TileTable gains the eight
reserved class bytes BOULDER 0x50, CONDUCTIVE 0x60, BURNING 0x70,
FLAMMABLE 0x80, PICKUP_ITEM 0x90, BELT 0xA0, DIGGABLE 0xB0, HAZARD
0xC0 — the free high-nibble gap between the authored speeds (<= 0x30)
and the shipped classes (0xD0/0xE0/0xF0), LOW NIBBLE ZERO so every
flag bit is clear. `reservedClass(b)` is a single range test;
`registerableClass(b)` = affordance-bound OR reserved. The degrade
contract: movementBlocking is already false (F_WALL clear, not
traversable) and — the one behavior change — `speed()` clamps a
reserved byte to 1 (road), because WITHOUT the clamp 0x50..0xC0 would
read as speed 5..12 SUPER-BOOST pads (the gap that had to be closed;
a "wall" failure was never possible, a boost-exploit was). A reserved
tile therefore observes as NORMAL road (flag 4) to every pet and
plays as road until its engine row ships. Byte-exact: those bytes are
authored nowhere (grep-verified across src/test/script — all hits are
bitmasks/seeds, not tiles). Workshop.publish does not restrict tile
bytes, so creators can place reserved bytes TODAY and the tracks stay
playable-by-construction.

(4) FEE REMOVAL + ANTI-SPAM: REGISTER_CDT_FEE and its transferFrom are
DELETED (owner ruling: no world fees; creator revenue = wager rake,
built by the wager lane). The fee was NOT load-bearing for anti-spam:
registration already requires every rung AND the trial to be
Workshop-published BY msg.sender, and Workshop.publish enforces the
daily-publish cap + size ceiling + structural/learnability validation
per track — a squatter pays real compute and the daily cap for every
track in a world, which is a stronger gate than 5 CDT. The
cdt/revDistributor constructor args are RETAINED (deploy scripts
unchanged; revDistributor doubles as the canonical creatorless-rake
sink the ruling addendum names for the wager lane). worldCount is
uncapped, as before — a registry entry with no wager volume is inert.

(5) PLUMBING INTO RACE CONFIG: `ModeCfgLib.applyMode(RaceCfg, ModeSpec)
-> RaceCfg` (WorldRegistry.sol, free library) is the total, additive
1:1 mapping onto the fields buildMode consumes: ELIMINATION sets
cfg.dmHp=carHp (the engine derives ELIMINATION from dmHp>0, winCond
stays 0=auto); EVENT_COUNT sets cfg.winCond/winEventClass/winEventTeam;
rewards/ripenTicks copy straight across. Applying an all-zero spec is
a no-op (byte-exact legacy), so a consumer may call it unconditionally.
The current runners (WorldLoops.claimDaily :213 / ghost :335,
WorldCampaign.train :273 / trial :313) build RaceCfg inline and read
WorldCampaign's OWNER-registered worlds — they are not wired to
WorldRegistry at all (pre-existing, out of this lane's ownership), so
the one-line integration for the future community-campaign consumer is
documented in campaign-launch-runbook.md rather than edited in.

(6) TESTS + SUITE: test/WorldRegistryMode.t.sol, 22 tests — plain-world
default-absent (hasMode false, zero spec), ELIMINATION + EVENT_COUNT +
reserved-class happy paths, immutability (re-registration = new world,
original frozen), all 10 validation rejections (bad winCondition, zero/
over/misplaced carHp, ±reward bounds, ripen bound, EVENT_COUNT zero-
maxTicks + stray event fields, unbound/duplicate/too-many tile
classes), the inert-degrade property for all 8 reserved bytes (not
blocking, not bound to any verb, speed clamps to road) + a guard that
the clamp does not touch boost pads or shipped classes, and 3
ModeCfgLib mapping tests (ELIMINATION, EVENT_COUNT, zero-spec no-op).
test/WorldRegistry.t.sol fee tests flipped to the fee-free contract
(no CDT balance moves; an unfunded never-approved account registers).
Full default suite: 276/276 green (43 suites) = 254 existing + 22 new;
zero failed, zero skipped.

RULING ADDENDUM (2026-09-06, tournament payouts): paid places by
field size — 8 entrants pay top 3; 6 pay top 2; 4 and 2 pay top 1
(winner-take-all). Interpolation for odd sizes (coordinator default,
flag if wrong): 7 -> top 3, 5 -> top 2, 3 -> top 1. Replaces the
v1 top-half ladder.
