# Verb Frontier — the ahead-of-time verb reservation memo (2026-09-05)

Owner directive: before the L2 rules-as-data pass ("Minecraft mod layer"),
sweep the game canon for verbs worth reserving columns/senses/tiles for.
Five parallel genre sweeps ran (racing, arena combat, grid tactics, co-op
sandbox, creature games + RL literature); this memo is the synthesis. Every
candidate below was pre-filtered through the law of verbs (finding #36):
sense + legality + tile/entity pairing + own-transition credit +
deterministic per-tick effect. Source URLs live in the sweep transcripts;
conclusions only here.

## The budget (measured constraints, from the RL literature lane)

- Sample cost is LINEAR in action count (Li et al. 2021, minimax bound);
  overestimation bias grows with more actions.
- Action MASKING absorbs the exploration cost of a bigger nominal space
  almost completely (Huang & Ontanon) — but only filters ILLEGALITY; it
  does not reduce value-noise among simultaneously-legal verbs.
- "Large action space" in the literature = hundreds+. Our range is
  "moderate, watch it."
- Factored verb-per-tile design is directly endorsed over flat lists
  (Q-PAMDP; factored Q-decomposition, NeurIPS 2022).
- NO published ceiling for tiny nets; degradation tracks EFFECTIVE
  PER-STATE LEGAL BRANCHING, not nominal count.

**THE CEILING: ~12-15 nominal actions for the 16-hidden TD(0) net, iff
legality keeps the per-state legal set <= 6-7.** We are at OUT=9 → nominal
headroom of ~3-6 action slots, ever. The scarcer resource is the SENSE BUS:
16 free Tier-C channels (cols 56-71). Spend both budgets like they're the
last ones — because they are.

**The real learnability axis is not action count.** The hazards are:
(1) legality that fires on most ticks (dilutes masking's benefit), and
(2) DELAYED, OPPONENT-MEDIATED credit (reward lands when a rival does
something later) — the exact shape the plasticity law punishes.

## The free-verb discovery (the sweep's biggest synthesis win)

Many top candidates need ZERO new head columns, because they are not
actions — they are resolution rules, contact rules, or legality extensions
of existing actions:

- **Move-modifiers** (DRAFT): a bonus condition on MOVE, sensed not chosen.
- **Contact verbs** (PICKUP/DROP-on-tile): drive onto the tile — the whole
  harvest mode already works this way.
- **Resolution rules** (RAM-as-rule): MOVE into an occupied cell shoves if
  the cell behind is free — Into the Breach's entire tactical layer is
  this one rule ("the ground deals the damage").
- **Legality extensions** (BURROW): JUMP's exact proven shape pointed at a
  new tile family — new sense + tile, zero new columns.

Head columns are for verbs that are genuinely a CHOICE against an
alternative each tick. Everything else rides free.

## Tier 1 — ADOPT-NOW (reserve senses + tiles; measure next)

| Verb | Form | Cost | Convergence |
|---|---|---|---|
| RAM / SHOVE | resolution rule on MOVE (v1); dedicated action only if choice matters | 1-2 sense ch (enemy-adjacent — partially shared w/ fire cone) | 3 lanes independently (#1 in racing, arena, tactics) |
| CARRY / HAND-OFF | contact pickup/drop (v1, zero actions); PASS-to-teammate as the one possible new action | 2-3 sense ch (holding bit, item-type, teammate-adjacent) | co-op lane #1; unlocks CTF/delivery/Overcooked as pure L2 config |
| DRAFT / SLIPSTREAM | move-modifier: +1 cell when tucked behind a rival within K on heading | 1 sense ch (reuses fire-cone geometry) | racing #1; near-zero risk, pure racing depth |

- RAM notes: needs a deterministic simultaneous-ram tie-break (lower carId
  or speed-priority); SHOVE-INTO-HAZARD (push onto hazard/hurdle = heavy
  damage in dm) is a free upgrade once RAM + S-DM exist. Measure WITH the
  S-DM data — RAM is deathmatch-adjacent.
- CARRY notes: the "holding" bit is our first INTERNAL-STATE sense channel
  (all current senses are world-relative) — small encoder addition,
  reserve it early. Belt tile (DEPOSIT-ON-ROUTE) puts all routing in tile
  logic: the net learns one deposit, the map does the rest — ideal L2 fit.

## Tier 2 — RESERVE in the L2 tables (build later, gates named)

| Verb | Gate before build |
|---|---|
| MINE / BOMB (placed, fused hazard) | 4-lane convergence BUT delayed opponent-mediated credit = the named hazard. Gate: a shaped-credit experiment (small immediate reward for a legal on-route drop, per the W3 content law) must show TD learns it. Reserve: HAZARD tile class + fuse-ahead sense ch. |
| BURROW (JUMP shape on DIGGABLE tile) | none scientific — it's JUMP's certified shape. Gate is content demand: build with the world that needs it. Reserve: DIGGABLE tile class. |
| SWAP PLACES (adjacent car, instant exchange) | rivalry/duel scope only (D12: opponent-verbs don't generalize to open matchmaking). Zero new tiles; 1 action. Gate: a duel-mode home for it. |
| BLOCK (negate inbound fire; legal only when a live shot is on your line) | M-DM1/M-DM2 TTK data (the standing dodge/parry ruling). Tick-honest: senses an already-fired bullet, not intent. Parry/REFLECT rejected (sub-tick timing). |

## Tier 3 — DEFER (shapes noted, no reservation)

- Resource meters (BOOST BURN, ammo/RELOAD, PIT/RECOVER): all need an
  internal meter channel + pickup tiles; degenerate to "always burn"
  without scarcity/cost coupling. Revisit when venue economics want a
  spend decision.
- IGNITE (flammable→burning tile flip): clean tile-directed area denial;
  a future world's verb, not a reservation.
- STUN (cone stun iff target on conductive tile): senses another entity's
  cell = new indirection + D12 rivalry-scope. Duel-content only.
- TANDEM-CARRY (two pets, same heavy object, same tick): deepest co-op in
  the canon, hardest coordination signal we'd ever ask of TD. Prototype
  LAST, behind a shared "ready-to-lift" tile glow.

## REJECTED (with reasons, so nobody re-litigates)

- Parry/reflect: sub-tick timing flattened to uselessness on a tick engine.
- BRACE / telegraphed threats: Into the Breach's real genius, but it's an
  ENGINE REDESIGN (expose next-tick enemy commitments pre-resolution),
  not a verb. Note for a far-future mode, not the verb list.
- Continuous-aim THROW (Pikmin form): prohibited class; the discrete
  cone-throw variant collapses into CARRY+fire-cone machinery anyway.
- BRAKE/overspeed: genre-authentic but there is nothing to brake FOR
  (hurdles have no speed-failure state); only revisit if one is added.
- Factorio throughput logic: even Factorio simplified it; belts enter as
  the dumb DEPOSIT-ON-ROUTE tile only.

## The bloodline pattern (economy hook, 3 independent precedents)

Digimon armor-evolution lines, Monster Rancher breed-gated technique
inheritance, Pokemon badge/egg-move gating — all three converge on: A VERB
IS AN INHERITABLE TRAIT OF A CERTIFIED LINEAGE. This maps 1:1 onto our
"evolution flows through Ghosts" rule: author each new verb as expressible
only by budding from a certified ancestor that has it. Verb access becomes
a scarce, tradeable bloodline property — the sweep's best economy finding.
(Owner decision at each verb launch: founder-seeded like genesis, or
world-earned like W3/W4.)

## Sense-bus reservation sketch (of the 16 free Tier-C cols 56-71)

enemy-adjacent/ram (2) · holding+item-type (2) · teammate-adjacent (1) ·
draft-ahead (1) · fuse/hazard-ahead (2) · inbound-shot (1) · internal
meter (1) · diggable-ahead shares the tile-family encoding → ~10 spoken
for, ~6 unreserved. Do NOT spend the last 6 in the L2 pass.

## Hand-off to the L2 memo

The L2 tile-class table gains reserved rows: HAZARD(placed), DIGGABLE,
BELT, PICKUP-ITEM, FLAMMABLE/BURNING, CONDUCTIVE, BOULDER. Reserving the
enum slots + sense channels now is cheap; retrofitting them after external
creators build on L2 is not. That is the whole point of this memo.

## OWNER RULING (2026-09-06): adopt all viable verbs

"Why not all that we can — give creators optionality." Tier-1 (RAM,
CARRY, DRAFT) measurement lanes greenlit, RAM first (3-genre pick,
deathmatch-adjacent, near-free). Tier-2 proceeds as its named gates
clear (MINE shaped-credit experiment, BURROW content demand, SWAP
duel home, BLOCK stays benched with dodge). The skill-slot framing:
pets' skill space fills by training; branching makes unused skills
cheap; creator usage decides which verbs earn permanent space.
