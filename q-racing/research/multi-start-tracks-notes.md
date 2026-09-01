# Notes for: Design multi-start tracks for racing-line diversity

Measured groundwork from 2026-08-29 (scripts: `demo/analysis/starts.js`,
`starts2.js` — rerunnable). Start here; don't re-derive.

## The one result that constrains everything

**Start geometry decides multi-car races outright under fixed slot assignment.**
4 *equal* converged brains, fixed slots:

| setup | win% by slot |
|---|---|
| pocket starts (current tiers), seed 211 | **90**/0/0/10 |
| pocket starts, seed 13 | 0/0/0/**100** |
| spread starts, all EXACTLY equidistant (11,11,11,11) | **100**/0/0/0 |

Equal BFS distance does **not** equalize outcomes — merge order (who reaches the
first corridor junction) and the corner RPS duel dominate. On seed 13 the
*farther* pocket start wins 100%. So "fair by construction" placement is
unachievable; fairness must come from the slot draw.

## What is already fixed (build on it, don't duplicate)

**D10, shipped in both engines** (`QRaceEngine.sol` runRace + `demo/engine.js`):
seeded Fisher-Yates shuffle of start slots per race, deterministic in the race
seed. Measured effect: brain-win spread goes 100/0/0/0 → 38/17/12/33 (60 races,
noise σ≈5.6%). The player previously ALWAYS sat slot 0 (entrant order), so every
race carried a hidden per-track edge/handicap — exploitable once betting went
live. Any new multi-start layout inherits this shuffle automatically.

**Time-trial comparator** (measured 33/20/20/27, the fairest): every car runs
the SAME start solo, fewest steps wins, seeded tie-break. Candidate mode for
wager duels (pure brain-vs-brain, no collision lottery) — designed, not built.

## Placement recipe that works (and its trap)

Ring-spawn (in `starts2.js`): compute BFS from the finish, take the **deepest
distance band containing ≥4 usable tiles** (open, non-finish/goo/boost), pick 4
by greedy max-spread (maximize min Manhattan distance to already-picked). This
produces visually-spread, exactly-equidistant starts and built fine on tier
seeds.

**Trap 1 — learnability changes with start placement.** Seed 13's ring variant
broke convergence: 3 of 4 brains became duds on a maze whose walls were
IDENTICAL to the healthy original — only the starts moved. Moving starts deeper
changes which states training visits. Therefore: the convergence search
(≥7/8 independent streams solving at budget — see README learnability section)
must be re-run on the FINAL layout, starts included. `Learnability.aliasPct`
alone is not sufficient for multi-start layouts; it doesn't model start-
dependent exploration.

**Trap 2 — naive corner placement.** A corner-walk placer produced a start at
BFS distance 1 (instant win). Any placer must assert equidistance explicitly.

## Open questions worth the session's time

1. **Does start diversity IMPROVE learnability on some maps?** Multiple starts
   = training visits more states per budget. Untested either way; the seed-13
   regression shows it can hurt, but spread-shallow bands might help.
2. **Per-start racing lines**: with ring spawns, do brains learn one shared
   line or genuinely different lines per start? (Policy overlay in the UI can
   show this; bimodality suggests one line per start-region.) Real "racing-line
   diversity" means the daily/workshop chart could surface line maps.
3. **TrackManager currently accepts any ≥1 start count**; the engine assigns
   `starts[perm[i] % numStarts]` — more starts than cars is fine, fewer means
   sharing (collision at t=0? — untested, check before allowing 2-start maps
   in 4-car races).
4. **Builder UX**: the BUILD tab lets players paint starts anywhere — should it
   enforce equidistance (show per-start BFS distance live, warn on spread >1)?
   Recommended: warn, don't block, but the fairness metric (4-equal-brain win
   spread) could be simulated client-side like the aliasing check.

## Fairness measurement protocol (reuse, don't reinvent)

4 independently-trained converged brains (budget per tier README), ≥60 races,
record wins by BRAIN (not slot), seeded slot shuffle ON. Fair = each ~25% ± 2σ
(σ ≈ √(0.25·0.75/60) ≈ 5.6%). Script: `demo/analysis/starts2.js`.
