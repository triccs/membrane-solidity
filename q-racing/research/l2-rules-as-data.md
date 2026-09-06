# L2 — Rules as Data (the mod layer) — design memo v1 (2026-09-05)

Owner ruling (recorded): external creators should be able to build
creative modes (deathmatch-like, harvest-like) the way Minecraft has
mods. Agreed approach: NOT arbitrary code hooks (gas, wager-grief,
and the sense bus forbids it) and NOT hand-cutting every mode —
promote the three seams every shipped mode needed into
creator-configurable DATA, exposed through WorldRegistry.
Prerequisite met: two modes (deathmatch #42, harvest #41) exist on
hand-cut seams, so the abstraction is measured, not speculative.
Companion memo: verb-frontier.md (which tile classes and senses to
reserve; the action/sense budgets).

## The layer boundaries (what creators can and cannot touch)

- L1 CONTENT (already permissionless): Workshop tracks, WorldRegistry
  worlds, realm appearance. Unchanged.
- L2 RULES-AS-DATA (this memo): tile-class behavior, event rewards,
  win conditions, car params — chosen from ENGINE VOCABULARY, never
  extending it.
- L3 CODE (rejected, recorded): no external calls in the tick loop,
  ever. Reasons: per-tick gas; a mod contract can grief or steer
  WAGERED races; the law of verbs means arbitrary rules are
  unplayable by frozen brains anyway (no sense channel = no play).
- VERBS stay curated protocol additions (head columns + sense +
  legality + training law each — hard-fork grade). L2 lets creators
  REUSE verbs on new tile classes, not invent verbs.

## The four tables (a world's modeSpec)

1. TILE-CLASS TABLE — rows of:
   (tileByte, states[], transition: {trigger: CONTACT|FIRE|JUMP|TIMER,
    from, to, delayTicks}, respawnTicks, emits: eventClass)
   Shipped instances it must express: crate (intact -FIRE-> smashed,
   race-local overlay), hurdle (stateless barrier + jump edge), plot
   (untended -CONTACT-> tended -TIMER(k)-> ripe -CONTACT-> harvested).
   Reserved rows (verb-frontier): HAZARD(placed), DIGGABLE, BELT,
   PICKUP-ITEM, FLAMMABLE/BURNING, CONDUCTIVE, BOULDER.

2. EVENT-REWARD TABLE — rows of:
   (eventClass, payee: ACTOR|TEAM|SPLIT, amount int16)
   Shipped instances: crateReward/crateRewardTeam (#41 — TEAM credit
   is what teaches roles), hitReward (#42, same seam). This table is
   the generalization of that one seam; zero rows = byte-exact
   legacy, the shipped invariant.

3. WIN-CONDITION SELECTOR — one of:
   FINISH_ORDER (racing, default) | EVENT_COUNT(eventClass, per-car
   or team-sum: harvest, most-hits) | ELIMINATION (last alive/team:
   deathmatch) | plus maxTicks. Nothing else until a mode needs it.

4. CAR PARAMS — (dmHp, teams[], startRotation). Everything else
   about cars stays engine truth.

## Sense binding (the constraint that makes it playable)

Every tile class a creator uses must BIND to a sense the engine
already computes: the tile-type nibble family, the verb senses (cone
cols 28-30, hurdle 31-32), or a reserved Tier-C channel from the
verb-frontier sketch. Registration REJECTS a modeSpec whose tiles
have no bound sense — unplayable-by-construction content is refused
at the gate, not discovered by players. (This is the law of verbs as
a validation rule.)

## Wager integrity + determinism rules

- modeSpec is committed at world registration and IMMUTABLE (same
  reasoning as the commit-reveal seed hardening: nothing about a
  race's rules may change after money enters).
- All table values bounded (rewards within the Q8.8 shaping range
  used by shipped modes; state counts, respawn ticks, tile-class
  count per world capped small — 3-4 classes, per the co-op lane's
  combinatorial warning).
- Replay stays the proof: tile-state overlays are race-local (the
  crate pattern), so replays remain self-contained and hashable.
- Creator-advantage disclosure (WorldRegistry.creatorAdvantageWarning)
  extends to modes: fresh modeSpecs surface a freshness warning.

## Migration plan (the proof of the abstraction)

1. Refactor deathmatch onto the tables: dmHp -> car params; hitReward
   -> event-reward row (HIT, ACTOR, x); elimination -> win-cond. The
   dm cone-targeting itself stays engine truth (it's verb behavior).
2. Build harvest ON the tables from day one: plot = the first
   TIMER-transition tile class; harvest scoring = EVENT_COUNT.
3. Only then open modeSpec in WorldRegistry registration. Two modes
   running on the tables = the abstraction is load-bearing before any
   external creator touches it.

## Open (owner) questions

- Fee/royalty for mode-bearing worlds (flat 5 CDT is the placeholder;
  royalty ruling still open).
- Which reserved tile classes ship enabled at launch vs. later
  (each needs its sense channel spent — verb-frontier budget).
- Whether wagerable WorldLoops ghosts allow modeSpec worlds at launch
  or racing-only first (conservative default: racing-only wagers
  until modes have TTK-style measurement histories).
