# P3 Staging — shoot & jump (greenlit 2026-09-04)

Owner: P3 now; campaign gets >2 worlds — World 3 = SHOOTING, World 4 =
JUMPING next. Decisions below are fixed by the surgery map (agent
sweep 2026-09-04, all file:line verified) + the measured record.

## Decisions (settled by the code shape)

1. **New brain kind 3 (OUT=6 MLP), never extend kind 2.** load/flush
   hard-requires w.length == MLP_WORDS (QBrainLib.sol:176,204) — a
   kind-2 OUT bump bricks every trained brain; forwardMLP's assembly
   hardcodes byte-literal offsets (QBrainLib.sol:325,349-350). Kind
   dispatch is already per-kind branches at ~8 engine sites; kind 3 =
   one more branch each. NOTE chooseAction treats "not kind 1" as kind
   2 (QRaceEngine.sol:505-511) — kind 3 needs an explicit branch or
   its weights get misread as kind-2 layout.
2. **Actions: 4 movement + SHOOT(4) + JUMP(5), heading-relative.**
   Both act along the car's current heading (lastAction direction) —
   no payload needed, which matters because the replay format has
   exactly 1 spare bit: the action nibble (bits 4-7, unmasked) fits
   OUT<=16 as-is, but a target index does not fit. Targets derive
   implicitly (direction/adjacency), the collision-duel pattern.
3. **Bug fixes required BEFORE any OUT>4** (latent aliasing):
   - dirDelta + calcNewPos edge-clamp fall through to RIGHT for any
     action >= 3 (QRaceEngine.sol:259-265, 579-582) — must become
     explicit dispatch with unknown-action no-op/revert.
   - ui/app.js:2642 decodes lastAction with &3 — must be &0xF or
     replays alias actions 4+ (silent corruption).
4. **JUMP = deliberate 2-cell hop over one blocker** (the memo's
   top-down form). The latent speed>=2 wall-cross (calcNewPos checks
   only the destination cell, QRaceEngine.sol:571-590) is the
   accidental cousin — JUMP formalizes "skip one cell" as a chosen
   action; the latent behavior stays as-is (production, replay-locked).
5. **SHOOT v1 = ranged crate-smash** (no car targets in W3; shooting
   cars interacts with duels/deathmatch — a later owner decision).
   Which means P2 CRATES ARE THE PREREQUISITE and the stage-1 build.

## P2 crates — stage 1 spec

Measured constraint: nothing mutable-tile exists (full grep: zero
infrastructure; tiles write-once in addTrack; only car state mutates
per race). Build:
- New canonical crate tile type; INTACT crate observes as WALL to the
  canonical/tabular senses (P1 principle: new blocks look canonical),
  full-fidelity crate column to NN ext senses later.
- RACE-LOCAL overlay in the Sim struct (crates reset every race; the
  tile grid in storage is never mutated) — a bytes overlay seeded
  from the tile scan at race start.
- Contact-smash: moving into an intact crate cell smashes it (overlay
  bit clears; cell becomes road) and costs the move (car stays put
  that tick, like a wall bounce but consuming the crate).
- HARD REGRESSION BAR: tracks without crates must be byte-exact on
  the replay stream (the replay-hash suites prove it); default suite
  stays green.

## SKILL STACKING (owner ruling 2026-09-04: the idea is a brain that
STACKS skills — W3 pets should carry W1+W2)

Two mechanisms, matched to skill type by the measured laws:
1. **Same-verb skills stack in ONE BROAD YOUTH** (M4c: ladders +
   venturi in one arc = both generalities in one brain, priced in
   races). Sequential world-raising does NOT stack — the plasticity
   law predicts the W2 raise cannibalizes W1 movement (retention
   measurement in WorldCampaignSim test_w2_retention). Campaign
   consequence: offer the BROAD-YOUTH path — a W1+W2 combined arc
   with DUAL-Trial certification — as the route to a stacked
   movement+venturi brain; sequential conquest makes specialist
   NODES, not stacked brains. Both paths stay valid gameplay.
2. **New-verb skills stack ADDITIVELY via kind-3 promotion**: the
   PROMOTE op freezes the old brain wholesale (features + all 4
   movement columns) and only the new action columns ever train.
   Immutable-by-construction beats the plasticity law. S2 design
   change: not a bool nnHeadOnly but a PER-ACTION-COLUMN TRAIN MASK
   (cfg.nnTrainMask, uint8 bitmask) — W3 trains only SHOOT's column,
   W4 trains only JUMP's (shoot column frozen too by then). One
   kind-3 brain ends the campaign with movement + venturi (youth) +
   shoot (W3) + jump (W4), each protected by construction.

## Stages

- S1: P2 crates (above) + the two latent bug fixes. No action-space
  change. Ships alone.
- S2: kind 3 (OUT=6) — QBrainLib constants/kernels for OUT=6 (new
  derived constants: MLP6_PARAMS/WORDS etc.), engine kind-3 branches,
  setBrainKind kind<=3, SHOOT/JUMP dispatch in calcNewPos/dirDelta,
  breeding kind-3 unit granularity, PROMOTE op (kind-2 parent ->
  kind-3 bud: copy W1 + 4 head columns, fresh SHOOT/JUMP columns),
  and the PER-ACTION-COLUMN TRAIN MASK (cfg.nnTrainMask replaces the
  nnHeadOnly bool as its generalization: bit a => column a trains;
  W1-features frozen whenever mask != full) — the skill-stacking
  substrate.
### S2 implementation decisions (2026-09-04, build spec)

- **Kind-3 layout REVISED (owner 2026-09-04: exclusive verbs can't
  make a shooter — fire must be CONCURRENT with movement)**: OUT=9
  COMPOSITE verbs, single head (argmax/TD/breed/mask machinery
  unchanged): actions 0-3 move d (as today); 4-7 STRAFE-FIRE — fire
  along the PRE-move heading, THEN move d (heading updates to d
  after; d==heading = run-and-gun, d!=heading = true strafing); 8 =
  JUMP along heading (exclusive — jump IS movement). N_IN=72, HID=16,
  OUT9=9, Q8.8 int16 lanes: W1 72x16=1152 (identical to kind 2), b1
  16 (frozen 0), W2 16x9=144, b2 9 (frozen 0) -> MLP9_PARAMS=1321,
  MLP9_WORDS=83 (ceil 1321/16), OFF9_B1=1152, OFF9_W2=1168,
  OFF9_B2=1312. Fire resolution = the SHOOT semantics below (nearest
  intact crate <=3 cells along the firing heading, wall-blocked),
  applied BEFORE the move; the move then proceeds normally (blocked
  by intact crates as usual — you can shoot the crate you're driving
  at and still be blocked this tick if it was the destination: the
  smash lands next tick, deferred-clear as shipped).
- **Solidity reference kernels first**: forwardMLP6/trainStepMLP6 in
  plain Solidity (the kind-2 assembly's byte-literal offsets don't
  transfer; correctness + testability first, assembly gas pass later
  once W3 content proves out). Same math as kind 2: leaky ReLU 1/8,
  >>15 Q8.8 forward scaling, >>11 hidden grad, STEP_CLAMP*SUB.
- **nnTrainMask (uint16) replaces nnHeadOnly** in RaceCfg and
  trainStepMLP*: 0 = legacy full TD (default, byte-compatible);
  nonzero = ONLY columns with set bits train AND W1/features are
  frozen. W3 raising uses 0x1F0 (the four strafe-fire columns + jump
  stays frozen: 0x0F0 if jump is W4-only — W3 mask = 0x0F0, W4 mask
  = 0x100). Movement columns 0-3 frozen in both.
- **Heading state**: new car field `heading` (0-3), updated ONLY by
  movement actions (0-3), initialized to 1 (down — ladders descend).
  SHOOT/JUMP act along heading. lastAction still records the raw
  action (replay nibble carries 4/5 fine; crateSmash is bit3, actions
  are bits 4-7 — no collision).
- **FIRE (within actions 4-7) — FINAL (owner 2026-09-05: not omni —
  auto-aim WITHIN THE VISIBILITY CONE)**: fire destroys the NEAREST
  intact crate within SHOOT_RANGE=3 cells across the FORWARD CONE
  relative to the PRE-move heading: the heading axis plus the two
  perpendicular axes — BACKWARD IS EXCLUDED (you cannot clear what is
  behind you; turning around is a real decision, facing stays
  meaningful). Per-axis scan outward: walls block, smashed crates
  pass the shot through; nearest-by-range wins across the cone, ties
  broken heading-first then left then right. The combo actions 4-7
  are move-d + cone-fire; the cone is computed on the PRE-move
  heading, then the move happens and heading updates to d.
  Rationale: full omni removes facing from the game and 4x4
  directional columns dilute exploration (finding #34) — cone
  auto-aim keeps the fire decision binary and learnable while
  positioning AND facing remain the skills. Fire resolves BEFORE the
  move; smash lands next tick (deferred-clear, shooter gets the
  crateSmash replay bit). LEGALITY: fire actions 4-7 legal iff any
  CONE axis has an intact crate in range — otherwise masked out
  (crate-free tracks reduce kind-3 to its exact movement policy).
- **JUMP (action 8) — REVISED (owner 2026-09-05: walls stay absolute;
  a distinct jumpable tile scopes everything)**: move exactly 2 cells
  along heading, crossing the intermediate cell ONLY if it is a HURDLE
  tile (new canonical tile, 0xE0 family — flag bits clear like crates,
  isHurdle full-byte check); a WALL intermediate bounces (walls are
  never jumpable — authors can trust containment forever). Destination
  checked as before (in-bounds, not wall/intact-crate/hurdle). JUMP is
  LEGAL (legality mask) only when the intermediate is a HURDLE — jump
  is the hurdle verb, not a general dash (no racing-balance leak, no
  exploration dilution). Each verb owns a tile: SHOOT<->crates,
  JUMP<->hurdles; the mask reads off the tile and IS the brain's
  signal. Speed does not multiply a jump (always 2 cells).
  TRACK SYSTEM: hurdle cells are non-enterable (wall-like) for
  movement/observation, but TrackManager's BFS + progress map gain
  jump EDGES over hurdle tiles (A -> over H -> B, collinear). No
  existing track contains the hurdle byte, so all existing
  BFS/par/progress/replays are untouched automatically — the tile is
  the scope, no per-track flag. Jump-required gauntlets become
  authorable (W4's signature content + Trial); crate rows remain the
  early jump-ADVANTAGED rungs. NOTE this supersedes the earlier
  hop-over-anything intermediate semantics implemented in S2 — the S2
  jump path must be tightened to hurdle-or-bounce.
- **PROMOTE op**: engine.promoteBrain(parentId, childId, seed) —
  parent must be kind 2; child becomes kind 3 with W1 copied verbatim,
  old 4 W2 columns copied into the kind-3 column layout, SHOOT/JUMP
  columns zero-initialized, biases 0. Caller-gated like breedBrains.
  Movement argmax must be EXACTLY preserved (test bar). breedBrains
  gains the kind-3 unit-granular path (same neuron granularity).
- **Kind 0/1 untouched**: tabular stays 4-action (movement-only
  brains never emit 4/5); kind-3 is the only 6-action brain.
- **Regression bar**: default suite green INCLUDING replay-hash
  suites (no kind-3/no-crate content = byte-exact), Crates.t.sol
  green, sims profile builds.

- S3: W3 shooting world content (crate gauntlets; curriculum per the
  measured laws — likely a QUALITY-gated rung for shoot-vs-route
  choice, it is a concept-flavored skill) + W4 jumping world (hop
  gauntlets; platform-edge senses). Trials per world; Ghost fiction.

## Open (owner, later)

- Shooting cars (deathmatch): duel-preemption semantics.
- Ammo/cooldown economics for SHOOT (v1: none — a tick is the cost).
- W3/W4 Trial bars: calibrate per world once content exists (the
  #21/#32 protocol: fixed-seed calibration then grind-hardening).
