# Design memo: an abstract tool system (foundation for gunplay & team death)

2026-08-30. Owner direction: "an abstract tool based system that could be
used as the foundation for gunplay and teamdeath", alongside the accepted
Duel Pit. Status: DESIGN, nothing implemented.

## The pattern already exists in the engine

The RPS collision duel is not a special case — it is the first instance of a
general shape the engine already proves out end-to-end:

```
TRIGGER (world predicate)  →  CHOICE (small per-car Q-bandit)  →  EFFECT (car-state mutation)
collision: same target cell   rpsQ[car][oppLastThrow] int8[3]     loser stays put (+1 step)
(simulateTick)                20% explore, learns fast (α=0.25)   W/L/D recorded, UI-visible
```

Everything a "tool" needs is one row of that table: a trigger predicate
evaluated per tick, a small learnable choice keyed by a compact context, and
an effect expressed through EXISTING car state. That last constraint is the
compactness rule that kept D12 cheap, applied to actions: **effects reuse
`stuck` / `speed` / `finished` / steps — no new physics.**

## Why NOT to widen the movement action space

The main Q-table is `int8[4]` keyed by the 4-dir observation; `chooseAction`,
`bestTie`, `applyQUpdates`, breeding, and every trained brain assume 4
actions. Widening to 8 (move + tool slots) forks all of it, doubles table
width for a mostly-empty column set, invalidates every brain, and — the
generalization lesson from opponent sense (53.9% vs strangers) — mixes
opponent-dependent decisions into the navigation table where they poison
transfer. Keep navigation and combat in SEPARATE brains, like RPS already is.

## Proposed shape: ToolKit (D14, sketch)

A per-game-mode registry of tools; each tool is:

- **trigger**: predicate over (car, opponent, track) evaluated in
  `simulateTick` after moves resolve. Examples: `sameTargetCell` (= today's
  collision), `lineOfSight(range k)` (same row/col, no wall between, within
  k), `adjacent`, `beingTailed(n ticks)`.
- **context state**: ≤8 values, opponent-history-keyed like RPS's
  `oppLastThrow` (what did this opponent do last time this trigger fired).
  Opponent-history keying is why RPS generalizes where flag-5 didn't: the
  state IS the opponent's revealed behavior, so strangers start at the
  no-history state instead of a misfitted policy.
- **choice**: `int8[K]` bandit per (car, tool, context), K ≤ 4 throws/
  stances. Trained online during races like `rpsLearn` (works in
  non-training races — combat skill accrues per encounter, which is exactly
  the rivalry-book dynamic that measured 87.7%).
- **effect**: mutation of existing car state, bounded: `stuck = true` (a
  "hit" = one lost tick — already priced by the steps invariant),
  `speed = 1` (boost-strip), or for team-death modes an HP counter whose
  depletion sets `finished` with rank-by-progress (DNF semantics already
  exist for unfinished cars).

### Gunplay on this skeleton

"Gun" = tool with `lineOfSight(range 3)` trigger; choice = {fire, hold,
juke}; opponent simultaneously picks {run, juke, return-fire} from its own
bandit — resolve as a 3×3 payoff (a re-skinned RPS with asymmetric stakes);
hit effect = `stuck` (flinch) or HP−1. All deterministic, seeded, replayable
in the existing pbp byte stream (add a tool-event log like the `rps` bytes).

### Team death on this skeleton

- HP per car (2-3). HP 0 ⇒ eliminated (finished=false forever, ranked by
  progress — existing rankCars handles it).
- Teams = partition of carIds supplied by the caller (Wagers/Tournament
  already own matchmaking); team rank = best surviving member's rank.
  Friendly fire off = trigger predicate filters same-team opponents.
- The arena is just a track with no finish tile... which `addTrack` rejects
  ("no finish") — an arena mode would relax that or use unreachable-finish
  + maxTicks scoring. Flag: ONE TrackManager change needed for pure arenas.

## Fit with the measured constraints

- Navigation brains stay 4-action, 2401-state, untouched — no migration.
- Combat learning is per-opponent-history ⇒ rivalry-native, stranger-safe
  (starts neutral instead of misfiring).
- Duel Pit = the degenerate mode (one tool, `always` trigger, no track) —
  ship it first; it exercises the ToolKit registry with zero movement code.
- Effects priced in steps/ticks keep the ranking invariant intact
  (test/RankTick.t.sol still holds).

## Open design questions (for the owner)

1. Should tool bandits learn during MONEY races (like RPS does today) or
   only in training/sparring? Learning-during-money means brains evolve
   mid-series — great for rivalry arcs, but the commit-reveal seed hardening
   assumed frozen brains (see q-racing-seed-hardening memory: the
   brain-freeze gate is load-bearing). Tool learning would need the same
   freeze treatment during staked matches.
2. HP and elimination change the wager surface (bet on kills? survival?) —
   parimutuel design needed before team-death ships.
3. Gas: per-tick trigger evaluation is O(tools × cars²) worst case; fine at
   n≤8 cars, but line-of-sight wall checks add tile reads — budget before
   committing to range>3.
