# Platformer direction — design memo (2026-09-03)

**Owner direction (2026-09-03):** richer block types, distance-to-corner
senses ("a true drag race setup, not just a block hopper"), then tools —
shoot obstacles (old crates) out of the way, jump to new platforms — a full
platformer. This memo maps that vision onto the engine's three extension
axes with honest costs, so the build order follows the cheap-to-expensive
gradient. No implementation here; P1 scoping happens after the NN-first
promotion gate (research/neural-brain-v1.md) closes.

## The three axes and what they cost

| axis | examples | cost | why |
|---|---|---|---|
| **1. Senses** | distance-to-obstacle rays, corner shape, new block *visibility* | **CHEAP** | the sensor ABI was built for this — column groups append, kernels never change (QBrainLib active-column design) |
| **2. Mutable world** | crates that break, switches, one-shot ramps | **MEDIUM** | tiles are already a race-local memory copy — mutations are per-race, reset naturally, replay-deterministic; no storage, no new fairness surface |
| **3. Actions** | shoot, jump, lane-change | **EXPENSIVE** | OUT=4 is baked into Q-row packing, kernels, bestTie/epsPick, duel/contention wiring; expanding it touches everything and needs its own parity-gated staging |

## P1 — drag-race senses + NN-visible blocks (rides the capability-gap work)

- **Distance rays:** per direction, ray-cast to the first blocking tile,
  log-bucketed {1, 2, 3-4, 5-8, 9+} → 20 new columns. This is the drag-race
  sense: a straightaway reads as "9+ ahead" and rewards committing to speed;
  an approaching corner reads as shrinking forward distance with an opening
  side — corner anticipation *emerges* from the per-dir pattern without a
  bespoke "corner detector."
- **New block types:** the tile flag nibble has room (flags 7-15 unused = up
  to 9 new types: crate, ramp, platform-edge, ...). Key design move, per the
  build-for-NNs ruling: **new blocks present canonically to tabular brains**
  (crate → Wall; ramp → Boost) **and full-fidelity to NN brains** (each new
  type gets appended columns). The appearance-map idea from realms returns
  as a base-game mechanism — legacy brains stay playable everywhere, NN
  brains actually *see* the new world. This is what "the harder content IS
  the NN's justification" looks like in practice.

## P2 — crates without new actions

Contact-smash: driving into a crate breaks it and costs a tick (vs a wall's
bounce). A mutable-world mechanic with zero action-space change — the brain
learns "smash through or route around" purely from existing movement
actions + P1 senses (crate column + distance rays). Cheap to ship, and it
already creates the routing-tradeoff gameplay (short blocked line vs long
clear line) that makes tracks feel authored.

## P3 — true tools (shoot, jump): the action-space staging

Real platformer verbs mean growing OUT beyond 4. Inventory of what that
touches: Q-row int8[4] packing in qTable words (a uint256 fits 8 actions +
seen bit — room exists), QBrainLib OUT constant + kernel loops, bestTie/
epsPick, replay action nibble (4 bits = 15 actions — room exists), duel/
contention interactions (does shooting pre-empt a duel?), and breeding
spans. All mechanical, none blocked — but it is the expensive axis and the
one that changes game feel most, so it gates on: (a) NN-first promotion
passing, (b) P1/P2 shipping and proving the sense-driven content loop.
Jump's top-down form: a 2-cell hop over one blocking tile (verticality
abstracted, platform-edge block type from P1 marks legal landings).

## Composition with realms

Everything here flows to realm authors automatically: new block types are
canonical tiles (realm-usable day one), P1 sense columns are engine-fed,
and realm ext-plane channels remain the author-defined layer on top. A
realm can be a pure drag strip, a crate maze, or (post-P3) a jump gauntlet
— the specialist-niche world the read-only-swarm ruling anticipates.
