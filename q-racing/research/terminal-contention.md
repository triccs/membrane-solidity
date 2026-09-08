# Terminal contention: merit-priority vs finish-zone no-contact (D14/D15)

2026-08-30. Follow-up to research/scuffle-and-state-expansion.md §3c, which
measured that 194-195/200 four-car races on the QUADSTART tracks end in a
finish-adjacent RPS duel — a lead earned over the whole race voided by the
seeded RPS bandit at the last tile — and left it as an open geometry problem
(QUADSTART-M's mid-race pair-merge did not reduce it).

## What was built

Two engine flags, both defaulting to legacy behavior (QRaceEngine.sol header,
entries D14/D15; conflict block in `simulateTick`):

- **D14 merit-priority** (`cfg.contentionMode = 1`): a contested tile goes to
  the car whose *current* cell has strictly higher BFS progress (closer to the
  finish); the seeded RPS duel resolves only exact dead heats. The loser still
  stays in place and eats the step, so the RankTick step-pricing invariant is
  untouched. Merit-resolved contentions skip the RPS bandit entirely (no
  throws, no learning, no counters). Strictly *more* deterministic given
  cfg.seed; no new block-env reads.
- **D15 finish-zone no-contact** (`cfg.noContactTiles = N`): conflicts whose
  contested tile lies within N tiles of the finish are not resolved at all —
  both cars move and may overlap; no duel, no event.
- **meritTrace** (`cfg.meritTrace`, diagnostics only): stamps two bits into
  the rps event stream's unused high bits (winner byte |= 0x80 when the duel
  had a progress asymmetry; loser byte |= 0x80 when the higher-progress car
  won), so decisiveness is measurable even under legacy resolution. Off by
  default — the legacy stream stays byte-exact (asserted in the harness).

Note on the mission's "fewer steps-so-far" merit variant: it is vacuous.
`Car.steps` increments every tick a car is unfinished (`applyTileEffects`), so
all unfinished cars carry identical steps at every tick — steps only
differentiate at the finish. BFS progress of the current cell is the real
merit signal, and it is already in track memory (`progressAt`).

## Measured (test/ContentionSim.t.sol, QUADSTART-M, par 10, 6/6 brains converged, 200 races/cell, paired seeds)

One brain pool trained under legacy contention (training is solo — contention
flags cannot affect training), then the same 4-brain field raced under three
arms. LEGACY numbers reproduce the prior session within noise.

| arm | equal-field wins e0..e3 | late-duel races | terminal decisiveness | topTies | weakLast | weakWins |
|---|---|---|---|---|---|---|
| LEGACY (mode 0) | 34/51/63/52 | 192/200 | 23/52 = **44%** | 1 | 83/200 (41.5%) | 29/200 (14.5%) |
| MERIT (mode 1) | **49/51/49/51** | 191/200 | 51/51 = **100%** | 0 | 81/200 (40.5%) | 31/200 (15.5%) |
| NOCONT (zone 3) | 48/45/49/58 | **1/200** | n/a (no terminal duels) | **149** | 98/200 (49%) | 24/200 (12%) |

- *Terminal decisiveness* = among duels at tick ≥ par−2 where the two cars
  differed in progress, the share won by the higher-progress car.
- *topTies* = races where rank 0 and rank 1 finished on equal steps, i.e. the
  win was decided by the seeded-PRNG rank tie-break (D8), not by racing.

## Findings

1. **Merit-priority delivers the two metrics dice was corrupting.** Terminal
   decisiveness goes 44% → 100% (target was >90%), and the equal-field win
   spread collapses from 34–63 to 49–51 per entrant — a textbook 25±1%. The
   prior session's unexplained 64-slot bias in QUADSTART-M fairness
   (43/43/50/64) is thereby explained: it was duel-dice noise, not a start-slot
   asymmetry. Success metric 3 is now passed with margin.
2. **The weak-car metrics do not move under merit-priority — and the trace
   shows why.** Only 62 of 860 duels (52 of the ~192 terminal ones) had any
   progress asymmetry for merit to convert. On a par-10 track with
   equidistant arms, clean runs tie *exactly*: the residual terminal duels are
   genuine dead heats, which D14 deliberately leaves to RPS ("genuine ties
   stay dramatic"). An eps-12 car still runs clean par ~0.88^10 ≈ 28% of
   races, so its ~15% win rate is mostly skill-implied par-quantization, not
   stolen dice wins. The lever for weakLast is track design (unequal-length /
   texture-distinct lines, the line-spread result), not contention rules.
3. **Finish-zone no-contact is disqualified by its own mechanism.** It kills
   the terminal duel (192 → 1 late-duel races) and lifts weakLast to 49% —
   but 149/200 races then end with the top two on equal steps, silently
   coin-flipped by the D8 rank tie-break. The lottery isn't removed; it is
   relocated somewhere invisible and undramatic. This was the pre-registered
   disqualifier (C4).
4. **Capacity-k tiles (fix C) were not built — the NOCONT measurement
   dominates the design.** Any mechanism that lets contenders pass cost-free
   (shared-slot tiles at the merge included) converts terminal contention into
   same-step co-finishes and hands the decision to D8. It would need a
   merit-based rank tie-break on top, which touches pinned D8/RankTick
   behavior for no gain over D14. Same reasoning shelves fix D (speed
   differentiation) — unnecessary given metric 1+3 pass, and it opens the
   pay-to-win surface flagged in photo-finish-live.md.

## Recommendation — shipped

**Ship D14 merit-priority for tier races; leave D15 off.** Wired: `Tier
.contentionMode` in PocketGP.sol (read at the 4-car tier-race site), set to 1
for all five tiers in script/Deploy.s.sol. The 2-car money venues (ghost
wager settle, daily) stay legacy pending an owner ruling — changing
wager-settlement physics is a product decision, and the head-to-head duel IS
the drama there. `trainRival`/`train`/`_trainGhost` are solo and unaffected.

Verification: RankTick/Rps pins green immediately after the engine change;
full suite green (85/85 including the new ContentionSim, which asserts the
D14 merit property and legacy byte-exactness); deploy dry-run re-run with the
new tier field. Dud rate untouched by construction (training is solo) and
measured 6/6 converged in the harness.

## Addendum 2026-08-30: D16 best-of-3 duels (owner follow-up)

Owner asked whether legacy duels are skill-based and what best-of-3 changes.
Audit of `rpsDuel` found the docs were wrong: despite D3 saying "best-of-3",
the implementation was a SINGLE throw — and a drawn throw settled the entire
duel by seeded coin. Measured (test/DuelSkill.t.sol, 60 sloppy 4-car ROOKIE
races, fresh brains, paired seeds):

| format | duels | coin-decided | throws/duel |
|---|---|---|---|
| single (legacy) | 3,401 | 1,206 = **35.5%** | 1.00 |
| D16 best-of-3 | 3,402 | ~0 (7-round cap only) | **3.95** |

So over a third of all duels carried zero skill content. On the skill question
itself: the RPS bandit's edge is game-theoretically bounded — against a blank
brain (uniform random) no policy beats 50/50; the learnable part is
trained-vs-trained exploitation via the 4-state last-opponent-throw key. Bo3
does not create edge vs uniform, but it (a) removes the 35% draw-coin share,
(b) amplifies any real per-round edge p to p²(3−2p), and (c) gives ~4x the
per-duel learning, so brains sharpen faster without duel-spam grinding.

Race-level A/B (ContentionSim MERITB3 arm, same field): decisiveness 54/54 =
100%, topTies 0, fairness 51/41/60/48 (χ² p≈0.29, noise), weakLast 85/200,
weakWins 33/200 — all within noise of MERIT-single, as expected: dead-heat
duelists are equally trained, so amplification moves luck out of the duel
without shifting race outcomes.

**Shipped**: `cfg.bo3Duels` (D16, default false = legacy for pinned tests),
hardwired `true` at every non-training multi-car race site — PocketGP tier
race, ghost settle, daily; Wagers pvp settle; Workshop race. GhostPack sites
are solo/training (no duels possible) and were left alone. Note duels also
still train the brains in merit mode: 735/795 contentions in the MERIT arm
were genuine dead heats that dueled, so the RPS mini-game stays live.

## Open

- weakLast on QUADSTART-M sits at ~41% under merit (random 25%). Closing the
  rest is a track-geometry problem: par-quantized equidistant arms make clean
  runs tie exactly. A quad track with texture-distinct near-equal alternate
  lines (line-spread recipe: 76% skill-tracking on 2-car) is the natural next
  experiment.
- Whether the ghost-wager and daily venues should also run merit-priority —
  owner call. Mechanically it is one field write each (PocketGP.sol sites at
  the ghost settle and `_runDaily`).

## Superseded note 2026-08-30

The D16 bo3 venue wiring described in the Addendum was replaced by the D17
Lane Blotto ruling: all five non-training venue sites now set
`cfg.duelGame = 1` instead of `cfg.bo3Duels = true`
(research/duel-game-search.md). D14 merit-priority wiring is unchanged.
