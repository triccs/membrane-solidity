# Scuffle fix + compact state expansion (D12): opponent sense and paint

2026-08-29. Follow-up to `line-spread-tracks.md`. Owner problem statement:
single-start races are "less a race, more a scuffle", and the state needs to
handle multi-lane/complex tracks while staying compact.

## 1. The scuffle, mechanically

Both cars spawn on the one start cell; tick 1 they pick the same greedy move
and collide; the RPS bandit (`rpsDuel`, `QRaceEngine.sol:330-346`) picks a
loser who stays put and — invariant, see below — eats exactly +1 step. On a
width-1 line between equal brains that duel IS the race. Opponents are
invisible to the observation, so the trailing car can neither see nor react.

**Refuted en route (do not re-fight):** the "rank-by-steps ignores
goo/collision delays" quirk reported in `line-spread-tracks.md` §rec-4 does
not exist. `applyTileEffects` charges `steps++` every tick a car is
unfinished — bounces, sticky skips, and collision losses included — so
`steps == ticks-alive` and steps-ranking already prices every delay. A
finish-tick fix was implemented, disproved by its own PoC (loser had 20 steps
to the winner's 19), and reverted. Invariant pinned: `test/RankTick.t.sol`;
documented at the `rankCars` comment.

## 2. D12: the compact state expansion (shipped, gated, backward-compatible)

The observation stays 4 dirs x one nibble; the flag ALPHABET grows from 5 to
7 values (`QRaceEngine.sol` D12 header note):

```
0 Wall  1 Sticky  2 Boost  3 Finish  4 Normal     (legacy, 5^4 = 625 states)
5 Opponent — live unfinished car on the looked-at cell; gated by
             cfg.opponentSense (default OFF = bit-identical legacy hashes);
             overlaid by raceStateHash, applied in chooseAction AND the
             training history (observations snapshotted before anyone moves)
6 Paint    — tile with a ZERO speed nibble (0x00): road physics, visible-only;
             lets authors texture-distinguish lanes without goo penalties or
             boost physics
                                                   max 7^4 = 2401 states
```

Key property: nibble values 5/6 never occur under legacy inputs, so existing
brains keep every learned row and simply encounter new states — no migration,
no reset. Full suite (68 tests) green with sense off. Rejected alternatives:
opponent-reads-as-wall (conflates: on width-1 the best "non-wall" action is
often backward, and it forecloses learning contact play); progress-compass in
the state (BFS-gradient descent IS the optimal path, so it solves navigation
for every brain and collapses the differentiation the line-spread work just
created).

## 3. Measured: sparring turns the scuffle into racecraft

Harness `test/ScuffleSim.t.sol`: MULTILANE track (single start, two parallel
connected lanes, outer lane paint-marked, one step longer). Quality gap
manufactured by race eps (fast=4 vs slow=12). OFF pairs: solo-trained only,
duels with sense off. ON pairs: same solo training + 500 sparring episodes
(2-car training, sense on, eps 50→10), duels with sense on. 3 independent
pairs per arm, 100 races each.

| | fast wins | duels/100 | fast lost start | comebacks after lost start |
|---|---|---|---|---|
| sense OFF (pooled) | 197/300 = **65.7%** | 108/119/122 | 46/48/49 | 16+13+19 = 34% |
| sense ON (pooled) | 263/300 = **87.7%** | 92 / 215 / 26 | 25/48/4 | 1 / **47** / 0 |

Pre-registered P2 (win rate +8pp or more) passes at **+22pp**. The per-pair
columns are the real finding — with opponents visible, pairs converged to
*different* racecraft:

- pairs 0 & 2 learned **avoidance**: divergent first moves (an emergent
  qualifying grid — lost-start incidents 46→25 and 49→4), duels collapse,
  the fast car's speed advantage expresses cleanly.
- pair 1 learned **contact**: duels nearly double (119→215) and the fast
  brain won 47 of its 48 lost-start races — a learned comeback-through-
  traffic policy.

Two pre-registered predictions failed informatively: duels/race did not
uniformly drop ≥30% (P3) — contact play is a strategy, not a failure mode —
and overtaking was not the universal mechanism (P4): avoidance dominated in
2 of 3 pairs.

Caveats: one post-spar solo regression observed (a brain's solo minG 10→12),
so sparring schedules need a solo-refresher tail; single track, 2-car fields
only.

### 3b. Generalization: MEASURED AND FAILED (same day)

The open question was closed by two follow-up arms (same harness):

| matchup (sense on, both sides sparred) | fast wins |
|---|---|
| within co-sparred pair | 263/300 = **87.7%** |
| cross-pair (never met) | 431/800 = **53.9%** |
| round-robin-trained (3 partners) vs held-out pair | 474/800 = **59.3%** |
| (reference: sense OFF baseline) | 65.7% |

Against a never-seen opponent, sparring-learned flag-5 rows are actively
HARMFUL — below the sense-off baseline. Partner diversity (round-robin over
3 partners) recovers only ~5pp. Mechanism: the observation encodes an
opponent's *presence*, but the correct response depends on the opponent's
*policy* (will it yield, divert, or push?), which is opponent-specific and
non-stationary across strangers. So the 87.7% within-pair figure is mutual
adaptation — two brains learning each other — not transferable racecraft.

## 3c. Multi-start lineup + D13 (2026-08-30, owner-directed)

Owner: "I want all the multi-start tracks in the lineup and possibly more
than 2 [starts]." Shipped:

- **D13 (engine):** training episodes round-robin the start via
  `seed % numStarts` — but ONLY on tracks where every start is exactly par
  (`TrackManager.equidistantStarts`, computed at addTrack). Unconditional
  rotation broke ROOKIE at its searched budget (hashed draw: 0/10 finishes;
  even balanced round-robin left seed-dependent duds at 160 — including the
  fixed pet seed of Features.t.sol's alice). Legacy unequal-start tracks
  keep fastest-line training; calibration pinned in `test/D13Probe.t.sol`
  (which also recorded an OVERTRAINING collapse: budget 640 dudded where
  160/320 converged — open item, pre-existing, unrelated to D13).
- **QUADSTART / QUADSTART-M** (script/TrackData.sol): 13x13, 4 corner
  starts, par 10, authored with the paint **direction-parity rule** (all
  leftward/upward segments paint, rightward/downward plain) — this is what
  makes rotationally symmetric geometry learnable at all. v1 arms merge at
  the center (NE gets 2 equal routes); M pair-merges north/south mid-race.
- **Measured (test/QuadSim.t.sol, 6 brains, 200-race fields):**

  | track | converge | start fairness (wins/slot) | weak-car-last | late-duel races |
  |---|---|---|---|---|
  | LEGEND (single-start, 4-car baseline) | — | n/a (stacked) | **0/200** | — |
  | QUADSTART | 5/6 | 43/51/48/58 | 77/200 | 195/200 |
  | QUADSTART-M | 6/6 | 43/43/50/64 | 74/200 | 194/200 |

  The baseline is the headline: on a single-start 4-car field the weak car
  NEVER finishes last — the start pile **inverts** skill (hesitation avoids
  the collision cascade while RPS losers eat steps). The quad tracks take
  weak-car-last from 0% to ~37% (random = 25%) and make start slots fair.
  Terminal contention (~all races end with a line duel) caps further gains;
  pair-merging did not reduce it (the column winners still meet at the
  line). RESOLVED later the same day at the ENGINE layer, not geometry:
  D14 merit-priority contention (contested tile goes to the car closer to
  the finish; seeded RPS only for exact dead heats) — decisiveness
  44%→100%, wired into all tiers; see research/terminal-contention.md.
- **Lineup (script/Deploy.s.sol):** STREET → QUADSTART-M, PRO → QUADSTART;
  ROOKIE/ELITE/LEGEND unchanged; displaced STREET/PRO mazes + TWINSTART
  stay registered for other venues (TWINSTART is the 2-car wager/daily
  shape). Conformance: `test/TrackCandidates.t.sol` (par, start count,
  equidistance — the D13 contract — plus rookie's legacy-training pin).
  NOTE: rival brains for re-pointed tiers must be retrained
  (scripts/train-rivals.sh) on redeploy.

## 4. Recommendations

(revised after §3b — the original rec-3 "sparring-certified open matchmaking"
is DEAD on the generalization data)

1. Ship D12 as-is (gated off) — it is invisible until a game mode opts in.
2. **Opponent sense is a RIVALRY feature, not a matchmaking feature.** The
   87.7% only exists between brains that trained against each other. Product
   shapes that fit the data: grudge/rivalry wager series (repeat matchups
   where both brains carry their mutual book), GhostPack packs that
   round-robin internally, best-of-N series where sparring accumulates
   BETWEEN games. Open-field races keep sense OFF (65.7% baseline skill
   expression via line quality still applies).
3. Never enable sense for brains that haven't sparred at all (v1: 60% vs
   67% — worse than neither), and never for stranger matchups (§3b).
4. Multi-lane authored tracks: use paint (0x00) to texture-split lanes wider
   than 2 (a 2-lane with walls on opposite sides is already distinct; 3+
   interior lanes need paint).
5. If transferable racecraft is ever wanted, the observation needs opponent
   *behavior*, not presence — e.g. a relative-speed/heading nibble — at
   real state-space cost. Park until a rivalry product proves demand.
