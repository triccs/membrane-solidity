# Line-spread tracks: making skill differentiate on q-racing geometry

2026-08-29. Follow-up to the fairness-sim appendix in `photo-finish-live.md`
(finding: on any fixed track every converged brain finds the SAME line —
LEGEND min-greedy exactly 20 for all 7 convergers, healthy-vs-healthy = 44-53%
coin flip). Question: can track geometry (or start assignment) create MULTIPLE
near-optimal lines so converged brains spread over step counts / line choices
and win rates track brain quality?

Harness: `test/LineSpreadSim.t.sol` (research sim, not a regression test) —
4 arms, 28 brains, reference legend budget (560 episodes, eps 90→15 decay),
60-race duels at eps 4/4, pre-registered pass/fail written before the first
run. Candidate tracks frozen in `script/TrackDataCandidates.sol`, conformance
in `test/TrackCandidates.t.sol`.

## Why one line dominates (mechanism, from source — do not re-derive)

1. **The Q-state is a local-texture observation, not a position.**
   `stateHash` packs 4 direction flags (Wall/Sticky/Boost/Finish/Normal) at
   speed-scaled offsets into ≤5⁴=625 states; x/y never enter the key
   (`QRaceEngine.sol:141-158`, table keyed `(carId, hash)` at `:54`). A brain
   doesn't learn a line — it learns a policy over local tile patterns. Same
   maze texture ⇒ same states ⇒ same greedy policy ⇒ one shared trajectory.
2. **Corollary: two corridors with identical local texture are the SAME
   state.** If their optimal actions differ, no deterministic policy can be
   right at both. A symmetric untextured ring is *unlearnable* — every
   vertical segment shares one state, and the two fork directions demand
   contradictory actions at it. This alias-conflict mechanism is a prime
   suspect for the ~1-in-5 dud baseline on MazeGen dailies (braided loops
   mass-produce identical-texture corridors; `MazeGen.sol:121-153` braids
   every dead end and opens 40% of remaining walls with no texture variety).
3. **Progress shaping points along the BFS-shortest line everywhere.**
   Per-step reward uses `progress = max(0, minStart − distToFinish)`
   (`TrackManager.sol:77-93`; reward deltas in `QRaceEngine.sol:463-490`), so
   a strictly-longer alternate line eats −1/backward penalties near the start
   (its early cells clamp to progress 0). Alternates must be near-equal in
   BFS length to remain attractors.
4. **Training only ever sees starts[0].** All training call sites race solo
   (`PocketGP.sol:367-368,381,387`, `GhostPack.sol:109-110,186-187`), and for
   n=1 the D10 start-slot shuffle (`QRaceEngine.sol:560-578`) is the
   identity, so every brain trains exclusively from the first F_START tile in
   row-major scan order (`TrackManager.sol:84`). Races DO shuffle slots per
   seed (D10), so extra starts are reachable in races but untrained.

**Design rule that falls out:** every alternate line must be texture-distinct
(goo/boost/width/finish-visibility) so it owns its Q-rows, and near-equal in
BFS length so shaping doesn't suppress it.

## Arms and results (n=60/pair ⇒ ±6pp noise; single budget, single engine config)

| arm | brains | duds | distinct minG | distinct lines | faster wins, gap≥1 | equal-pair wins |
|---|---|---|---|---|---|---|
| LEGEND (baseline) | 6 | 2 | 1 (20) | 1 | 63/120 = 53% | 125/240 = 52% |
| VENTURI | 10 | **0** | **2 (19, 21)** | **2** | **1465/1920 = 76%** | 371/780 = 48% |
| TWINSTART frozen | 6 | 0 | 3 (13-15) | 3 | 391/720 = 54% | 100/180 = 56% |
| TWINSTART rotated | 6 | 0 | 2 (13, 15) | 2 | **421/600 = 70%** | 138/300 = 46% |

### VENTURI (13x13, 1 start, par 19) — PASSES all pre-registered criteria

Two fully-learnable lines: north 19 steps (up the goo-lined start column,
across the top, down a goo-lined descent), south 21 steps (down, across the
bottom, up a plain-walled ascent). The goo stripes exist purely to give each
segment a unique observation — goo is never ON a line, only beside it.

- Population split 7 north-liners (minG 19) / 3 south-liners (minG 21), two
  distinct greedy trajectory fingerprints. The fork is ONE state
  (`(U4,D4,L0,R1)`, unique to the start column); which action it settles is
  seed-dependent training history — a genuine per-brain "line choice".
- Cross-line duels run 85-96% for the north-liner; within-line pairs stay at
  the coin flip (48%). Aggregate gap≥1: 76% — the win-rate curve finally has
  a slope among healthy brains.
- 0/10 duds vs LEGEND 2/6 with the same budget: the texture-distinct layout
  is MORE learnable, evidence for the alias-conflict dud theory (§2 above).

### TWINSTART (13x13, 2 equidistant starts, par 13) — owner's-hypothesis arms

Two disjoint corridors from starts (1,3)/(1,9) merging at the finish; goo
beside the top descent makes the two final approaches distinct states.

- **Frozen (engine/training as-is):** the untrained second corridor's last
  3 states are unseen ⇒ pseudo-random flailing there. Brains vary widely in
  how well their pattern-policy transfers (minG from start B: 13,13,14,15,17,
  20 — transfer robustness is real and per-brain) but duels DON'T reward it:
  54% ≈ noise, because the per-race start draw (D10) is a lottery that swamps
  the skill gap. Multi-start tracks with today's training make fairness
  WORSE, not better.
- **Rotated (game-side fix, no engine change):** train alternating on
  single-start VARIANTS of the same tiles (same geometry, one F_START each).
  All 6 brains master corridor B (minGB=13); a two-tier split appears
  (2 complete 13/13 brains vs 4 partial 15/13) and duels track it: 70%
  aggregate, 72-78% for complete-vs-partial pairs. Multi-corridor mastery
  becomes a real skill axis. The variant trick works because F_START is not
  in the observation (`stateHash` flags only wall/sticky/boost/finish) and
  progress fields differ only by the minStart clamp.

## Recommendations

1. **Adopt the texture-distinct multi-line design rule** for authored tier
   tracks (candidates in `script/TrackDataCandidates.sol`, promotion is a
   game-design call). VENTURI-style forks give line diversity, step spread,
   and a 76% skill-tracking win rate with ZERO measured dud cost.
2. **Do not ship multi-start tracks without rotation training.** Frozen
   training + extra starts = per-race lottery (54%). If multi-start is
   wanted, add rotation game-side: `PocketGP._trainOnce` (and ghost/pack
   training) alternates across per-start track variants — no engine change
   required. An engine alternative (seeded start offset for n=1 in D10)
   would also work but touches replay determinism.
3. **MazeGen dailies:** the braid/open passes create alias-conflicted loops
   with no texture variety — likely both the dud driver and the one-line
   collapse on dailies. A cheap upgrade worth testing: have MazeGen drop goo
   stripes along one side of loop corridors (texture-differentiate the
   braids), which this data predicts would cut duds AND create line spread.
4. **REFUTED (2026-08-29, same day): the "rank-by-steps ignores delays"
   quirk does not exist.** A finish-tick ranking fix was implemented and its
   PoC immediately disproved the premise: `applyTileEffects` charges
   `steps++` every tick a car is unfinished — wall bounces, sticky
   skip-turns, and RPS collision losses all cost exactly one step while the
   car stays in place, so `steps == ticks-alive` and steps-ranking already
   prices every delay (goo-crossing lines are slower BY steps; the start-cell
   scuffle's loser carries +1 step into the ranking, no D8 coin involved).
   The fix was reverted; the invariant is pinned by `test/RankTick.t.sol`
   and documented at the `rankCars` comment. Do not re-fight.

## Caveats

Single training budget (560) and schedule; 6-10 brains/arm; n=60/pair.
Line-split ratios (7/3) are seed-dependent binomials, not stable constants.
The 2-step VENTURI gap is deliberately large; whether a 1-step gap (20 vs 21)
still yields >60% needs a follow-up. Collision dynamics beyond 2-car duels
(4-car fields, livelock) untested on these geometries. Re-run after any
engine constant change, per the fairness-sim caveat.
