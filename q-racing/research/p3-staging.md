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
- S3: W3 shooting world content (crate gauntlets; curriculum per the
  measured laws — likely a QUALITY-gated rung for shoot-vs-route
  choice, it is a concept-flavored skill) + W4 jumping world (hop
  gauntlets; platform-edge senses). Trials per world; Ghost fiction.

## Open (owner, later)

- Shooting cars (deathmatch): duel-preemption semantics.
- Ammo/cooldown economics for SHOOT (v1: none — a tick is the cost).
- W3/W4 Trial bars: calibrate per world once content exists (the
  #21/#32 protocol: fixed-seed calibration then grind-hardening).
