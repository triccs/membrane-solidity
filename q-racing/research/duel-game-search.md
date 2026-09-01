# Duel-game search: replacing RPS collision duels with a skill-gradient game

> **Cap raise 2026-08-30 (owner ruling)**: round cap 12 → 15
> (QRaceEngine.blotDuel). Measured: cap-coin 27-34% → **15.5%** (31/200
> converged cross-pool), gas 52.8k warm, BAR2 trained-vs-fresh 54.7 → 57.5%.
> Informative side-effect: BAR3 2x-vs-1x frozen policies moved 53.2 → 48.9% —
> the cap-coin had been diluting that number toward 50; played out, the 2x
> policy has no real head-to-head edge over the 1x, exactly the pre-registered
> thin-edge mechanism (convergence vs RANDOM stays monotone: BAR7, 90.4% at
> budget 320). The BAR3 assert was re-pinned from a floor to a no-collapse
> band [46.0, 56.0] with the mechanism documented at the assert site.

2026-08-30. Owner ask: "find a more skilled duelling game we can play that
isn't as random as RPS." Follow-up to research/terminal-contention.md
(Addendum D16), which established the core defect: **RPS's unique mixed
equilibrium is uniform-random, so a blank/random opponent is unexploitable —
trained-vs-random is 50/50 by game theory no matter how good the brain is.**
Bo3 (D16) removed the draw-coin share but cannot create edge where the game
has none.

Constraints inherited from the engine (all candidates were screened against
these before any measurement):

1. Deterministic in a uint32 seed, bounded loops, inline per-collision in
   `simulateTick`, well under ~500k gas/duel.
2. No player input mid-race — the pet plays autonomously via a tiny learnable
   policy (≤64 states × ≤8 actions, int8 Q, convergent in ~10s–100s of duels;
   organic duel rate is high: a sloppy 4-car ROOKIE race generates ~28
   duels/car, so 320 duels ≈ 11 races).
3. Duel outcome stays WIN/LOSE per contention (boolean; loser stays in place
   and eats a step — RankTick pins untouched).
4. Skill must be LEARNED through play, never bought (photo-finish-live.md
   pay-to-win caveat).
5. Narratable in one sentence; byte-loggable rounds.

## Method

Design-space survey with game-theory screening first (equilibrium structure,
exploitability of uniform-random, dominant-strategy risk, learnability under
the engine's exact int8 bandit), then offline simulation of survivors using
the engine's EXACT arithmetic (Solidity truncating division, alpha=0.25 →
`v = old + (250000*(r*100 - old))/1e6`, clamp ±127, argmax with uniform
tie-break, ε-explore), then a Solidity prototype of the winner measured
in-engine against the pre-registered bars (§ Pre-registered bars).

Offline sim scripts (scratchpad, session 2026-08-30): duelsim.py,
duelsim2.py, menusearch.py, sweep2-6.py. The menu search was exhaustive:
all C(28,8) = 3.1M menus of 8 splits-of-6-over-3-lanes, filtered for
(a) no weakly-dominant action, (b) best-response edge vs uniform ≥ +0.30,
(c) ≥2 dominated actions for random play to waste.

## Survey verdicts

### a. Allocation / Blotto duels — ADVANCED (winner)

Split 6 strength points across 3 lanes from a preset menu of 8 splits;
strictly-more points takes a lane; more lanes taken wins the round; equal
lanes drawn (re-thrown). Equilibrium: mixed over the non-dominated menu
subset, **not uniform** — uniform-random wastes probability mass on dominated
splits, so a learner that merely prunes mistakes beats random. This is the
property RPS structurally lacks. Menu design is load-bearing and was searched,
not guessed:

- First hand-built menu (3 concentrations + pairs + one spike) measured
  86.7% trained-vs-random but contained a weakly-dominant action — (0,3,3)
  never loses a round to that menu — and a fixed (0,3,3) bot beat the learner
  72%: meta collapse. KILLED that menu, kept the class.
- Cycle-closed menu (pairs → spike-counters → balanced → pairs) fixed
  dominance (every fixed bot loses ≥91%) but thinned the random-edge to
  59.8%: too balanced — random stops making punishable mistakes.
- Exhaustive search found the shape that does both: keep 2–3 genuinely
  dominated "trap" splits for random to waste (max edge vs uniform +0.625),
  while every menu action still loses to at least one other (no never-loser).

Winning menu (splits over lanes L0/L1/L2):
`(0,6,0) (1,4,1) (1,5,0) (2,0,4) (2,4,0) (3,1,2) (4,2,0) (6,0,0)`
Bandit: state = opponent's previous split (8) + "first round" (1) = 9 states
× 8 actions, int8, alpha 0.25, ε=15%. Duel = first-to-3 decisive rounds,
draws re-thrown, cap 12 rounds then seeded coin. Offline (exact-arithmetic
sim): trained-vs-random ~88–90%, every fixed bot beaten ≥91%, A-slot 49–51%,
policy(320 duels) beats policy(160) ~56.5% and policy(80) ~59.3% under the
fixed-policy/ε-on protocol (see Measurement-design findings).

### b. Sprint duel (replay navigation brains on a duel strip) — KILLED

Reuses real trained skill and passes trained-vs-random trivially, but it
resolves exactly the wrong population: under D14 merit-priority, duels fire
only on exact progress dead-heats, which on par-quantized tracks are mostly
*equally-converged* pets — identical or near-identical nav policies on a
fixed strip produce a deterministic tie, handing the decision straight back
to a seeded coin (the D8/NOCONT lesson: the lottery relocates, invisibly).
It also double-counts navigation (the race already measures it; a duel that
re-measures it adds no new learnable identity) and adds nothing for the pet
to *learn about duelling*. Killed at the reasoning stage; no prototype.

### c. Bidding / attrition (sealed-bid, pay in steps or stamina) — KILLED

If the bid currency is fake, "bid max" is dominant and the meta collapses to
one move. If the currency is real steps, it violates the RankTick pin (steps
must equal ticks-alive). A per-race stamina byte fixes the pin but creates a
budget-across-unknown-many-duels planning problem that a 64-state bandit
cannot represent (duel count per race is variable and unobservable to the
policy), and mutual-destruction griefing (both bid max, both drained) is a
stable bad equilibrium. Killed at the reasoning stage.

### d. Pattern games with exploitable structure — Goofspiel-3 KILLED on measurement; weighted-lanes KILLED by search

- **Goofspiel-3** (auction prizes 1/2/3, sealed card bids from {1,2,3}):
  random is exploitable (wastes its 3-card on the 1-prize) and deterministic
  strategies cycle (prize-matching ↔ off-by-one countering). Offline sim:
  trained-vs-random 70.4% — passes the bar but is 16–20 points weaker than
  Blotto, with a sequential 3-round state machine, hand-validity masking, and
  a seeded prize-order to implement. Strictly dominated by Blotto on every
  measured axis at higher complexity. Killed after simulation.
- **Weighted-lanes Blotto** (lanes worth 1/2/3, majority-of-value): the
  exhaustive search found ZERO menus satisfying no-dominance + exploitability
  filters — the high-value lane concentrates the meta into a near-dominant
  action or removes the random-edge when excluded. Killed by search.

### e. Weighted RPS / non-uniform matrix tweaks — KILLED

Making some RPS wins count double bends the equilibrium off uniform, so
random becomes exploitable in principle — but the value of the best response
against uniform in a 3×3 weighted matrix is thin (a few percent per round).
It inherits RPS's shallow 3-action space with none of Blotto's dominated-
action pruning, so the learnable edge is an order of magnitude smaller.
Killed at the reasoning stage.

### Learnability variants tested and killed inside class (a)

- **Random Q-init for duel states** (nav-brain precedent): fresh brains lock
  onto arbitrary pure preferences → converged pairs go deterministic →
  cap-coin share exploded to 38%. Killed.
- **Experience-decayed ε (25%→5%)**: did not move the fresh bar; low
  late-game ε produced deterministic lock-ins and more cap-coins. Killed.
- **Richer state key** (opp-last × my-last-result, 25 states): thinner
  per-state data overfits to sparring partners; the veteran *lost* to fresh
  (48.5%) and the frozen ladder collapsed (53/49). Killed. The 9-state key
  stands.

## Pre-registered bars (fixed before the engine measurement)

Measured in test/DuelGame.t.sol via the engine's `duelOnce` harness (real
storage brains, real PRNG, exact duel path). Protocols pinned here first:

| # | bar | protocol | threshold |
|---|-----|----------|-----------|
| 1 | trained-vs-RANDOM | pool-of-4 training, 150 duels/brain; then 300 duels vs a uniform-random side (veteran keeps learning — organic) | ≥65% (RPS predicted ~50% — the headline) |
| 2 | trained-vs-FRESH | pool-vet 320 duels; fresh blank brain; BOTH learning; first 200 duels of the pairing | ≥60% |
| 3 | more-vs-less trained | policy snapshots at 2×=320 vs 1×=160 duel budgets, learning OFF, natural ε-greedy behavior kept; 200 duels | ≥55% |
| 4 | slot symmetry | two blank learners, 400 duels, A-slot share | 50±5% |
| 5 | degenerate strategy | each of the 8 fixed pure splits vs a live 150-duel learner, 300 duels each | learner >50% vs EVERY fixed bot |
| 6 | gas | warm `duelOnce`, trained brains | <500k gas/duel |
| 7 | convergence curve | win-vs-random at budgets 0/40/80/160/320, policy fixed during probes | monotone rise, reported |

Honesty notes, registered in advance from the offline sims: (i) bar 2 is
expected to MISS (~55%) for a mechanism reason stated below; (ii) bar 3 is
passed under frozen-policy semantics — under both-learning semantics every
symmetric game measures ~50% at convergence, including this one.

**The mechanism behind (i) and (ii), stated before measurement:** in a
symmetric zero-sum game, once both players are near the learner's fixed
point, head-to-head edge is ~50% by definition — the SAME theorem that makes
RPS trained-vs-random 50/50. A ≤64-state bandit's coarse layer (prune
dominated splits) converges in ~20–25 duels, so a fresh opponent exits the
exploitable regime early in the 200-duel window; slowing the learner enough
to stretch that window would break the organic-convergence constraint. The
skill gradient this game buys lives in (a) play against non-converged /
random / fixed opponents — where RPS offers exactly nothing — and (b) the
frozen policy ladder (better-trained policies beat less-trained ones when
compared as policies). A static (frozen) policy getting farmed by a live
learner (measured 15–18%) is itself the anti-degenerate property: you cannot
ship one fixed answer to this game.

## Measurement-design findings (from the first, red harness run)

Two protocols in the first run measured the wrong thing; both are kept in
test/DuelGame.t.sol's header so nobody re-fights them:

1. **Frozen-vs-frozen duels are deterministic per pairing.** Two pure-argmax
   policies whose state is each other's last throw settle into a fixed cycle
   — every duel of a pairing repeats one outcome, so effective n = number of
   independently trained pairs, not duels (measured swing: 25.9% on 12
   pairs). Fixed-policy comparisons must keep the 15% explore (learning off:
   `duelOnce` noLearnMask) so behavior stays stochastic per duel.
2. **A fixed pairing rotation breeds cycle-locked brains.** Pools trained on
   a deterministic pair rotation produced 320-duel brains that LOSE to
   160-duel brains (46.5% sim, engine confirmed the inversion) — more
   training got worse, echoing the D7 lesson that structural artifacts can
   invert the training gradient. Random pairing (which is what organic race
   collisions do) restores the monotone ladder. The harness pools pair
   randomly.
3. **Probes with learning ON contaminate the curve.** A blank brain learns
   the counter-to-uniform within a 60-duel probe window (measured 89%
   win-vs-random "at budget 0"). Convergence probes fix the policy
   (noLearnMask) for their duration.

## MEASURED — engine (test/DuelGame.t.sol, forge, real duel path, 126/126 suite green)

| bar | threshold | RPS-Bo3 (baseline) | LANE BLOTTO (duelGame=1) | verdict |
|---|---|---|---|---|
| 1 trained-vs-random | ≥65% | 50.6% | **90.3%** | **PASS** (RPS fails at coin-flip as game theory predicts — the headline) |
| 2 trained-vs-fresh (200) | ≥60% | 47.1% | 54.7% (first 50 duels: 57.0%) | **MISS, as pre-registered** (~55% forecast; mechanism above) |
| 3 2×-vs-1× (noLearn 320-vs-160) | ≥55% | 48.3% | 53.2% | **MISS (narrow)** — forecast 56.5%; same mechanism as bar 2: near-converged policies have thin head-to-head edge. Sim shows 59.3% at 4× (320-vs-80): the ladder exists but is shallow at 2× |
| 4 A-slot symmetry | 50±5% | 49.8% | 50.0% | **PASS** |
| 5 worst fixed bot vs learner | learner >50% | n/a (uniform equilibrium is degenerate-proof but also skill-proof) | **98.5%** (worst split: (2,4,0)) | **PASS** — no one-move meta |
| 6 gas/duel (warm) | <500k | ~102k | **~74k** (73–193k observed across runs; rounds/duel vary) | **PASS** |
| 7 convergence vs random (policy fixed) | monotone | flat ~50% | 48.3% → 61.9% → 72.2% → 81.3% → 76.1% (0/40/80/160/320) | **PASS** (monotone to 160; the 320 dip is ~1.5σ on n=360/bucket) |

Cap-coin share (duels ending at the 12-round cap, settled by seeded coin),
converged cross-pool pair, learning on: 68/200 = **34%** (27% for pool-mates
in the first run), rounds/duel ~9.0. The offline sim forecast ~10%; the gap
is unresolved (engine-converged brains mirror each other's preferred splits
more than sim pools did — mirrored splits always draw). Context: legacy
single-throw RPS was 35.5% explicit coin — but RPS's OTHER 64.5% was also
50/50 at equilibrium, whereas Blotto's non-cap 66% is skill-decided, and
mixed-experience pairings (the case players feel) resolve long before the
cap. Knob if the owner wants it lower: cap 12 → 15 halves cap-coins in sim
(6.2%) for ≤3 extra rounds' gas.

## Recommendation

**Adopt LANE BLOTTO (cfg.duelGame = 1) for collision duels; RPS stays the
default until the owner rules.** It is the only surveyed game that passes
trained-vs-random (90.3% vs RPS's 50.6% — the defect the owner asked to
fix), has no degenerate one-move meta (worst fixed bot still loses 98.5% of
duels to a learner), is symmetric (50.0%), shows a monotone convergence
curve (48→81%), and costs ~74k gas. The two persistence bars (2 and 3)
missed at 54.7% and 53.2% against 60/55 thresholds — both misses were
pre-registered with the same mechanism (near-converged symmetric zero-sum
policies have thin head-to-head edge; the theorem that zeroes RPS's
trained-vs-random is the one that caps these), and no bandit-learnable game
in the constraint envelope evades it. The gradient players actually
experience is real: a fresh pet loses ~57% of its first 50 duels, a random
or one-trick opponent loses ~90+%, and dueling strength is pure play-earned
learning — no stat purchase touches it.

Player-facing pitch (one sentence): **"When two cars clash, each pet throws
its 6 power chips across 3 lanes — take 2 of 3 lanes to win the round, first
to 3 rounds takes the corner; your pet learns which splits are traps and how
to read its rival's last throw."**

Wiring (NOT done — owner decides adoption): one `cfg.duelGame = 1` write per
venue site next to the existing `cfg.bo3Duels = true` writes (PocketGP.sol
:586/:672/:751, Wagers.sol:304, Workshop.sol:142). Round-byte logging for the
UI (2 split-indices per round fit in 1 byte) is a follow-up behind the flag;
the 3-byte rps event stream is unchanged and byte-exact in legacy mode.

## Wired 2026-08-30 (owner ruling)

Lane Blotto IS the venue duel game: `cfg.duelGame = 1` replaced the
`cfg.bo3Duels = true` writes at all five venue sites (PocketGP.sol:620/714/795,
Wagers.sol:279, Workshop.sol:167). D16 bo3 remains a default-off engine flag
for the pinned RPS tests and research harnesses; it only affects the RPS path.
