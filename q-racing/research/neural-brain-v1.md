# Neural Brain v1 — integration + training-dynamics findings (2026-09-03)

Stage 1-2 of the staging in research/neural-brain-spike.md: tabular Q evolved
to NN brains behind a brain-kind flag. Sensor ABI: research/sensor-abi-v1.md.
Harness: test/NNParitySim.t.sol (sims profile).

## What shipped

- `QBrainLib.sol` — column-modular int8 kernels (N_IN=72 layout sized for the
  full staging: flags + world channels + Tier A + Tier C columns; encoder
  activates a subset, kernels never change when senses are added).
- Engine integration: `brainKind`/`setBrainKind`/`getNNBrain`/`nnQRow`
  (UI heatmap read path), NN branches in `chooseAction` (same in-race cache,
  same bestTie/epsPick over int8 rows) and `applyQUpdates` (same reverse
  walk + rewards, TD steps on the in-memory model, one flat flush).
  Unit-granular NN breeding in `breedBrains` (whole hidden neurons / input
  columns; weight-space row crossover is meaningless under permutation
  symmetry). Default suite stays green (156/156).

## The five findings (each measured, each with a mechanism)

1. **Display quantization can erase the policy.** Q-rows for action choice
   must be RELATIVE and adaptively quantized (best action pinned to 127,
   step = ceil(span/255)): trained action preferences are often a few
   q-units apart, and any fixed-step display collapsed rows to flat 127x4 —
   bestTie then coin-flipped a fully-trained policy.
2. **Hard ReLU dies on maze rewards.** LEGEND's early random-policy rewards
   are predominantly negative (D7 leave-tile charge), TD sweeps push all
   hidden pre-activations below zero, and a hard ReLU gate freezes layer 1
   permanently (net collapses to output bias). Leaky ReLU (slope 1/8, both
   kernels) keeps units recoverable.
3. **Trainable biases dominate one-hot inputs.** b1/b2 receive gradients
   every step; a weight column only when its flag is active (~18x rarer).
   The net becomes a state-independent action prior. With exactly-4-hot
   inputs biases add zero representational power — frozen at 0 permanently.
4. **Per-layer learning rate.** The true hidden grad (delta*w2)>>7 rounds to
   0 at engine reward scale (the Stage-0 "reward >= ~1000" stall in
   production form): layer 1 froze at 14/39 changed words over 25k steps.
   >>3 (a 16x layer-1 LR) unfreezes it; STEP_CLAMP=4 bounds each step
   (at 32, one race's ~100 correlated reverse-pass updates could drag any
   weight across a quarter of the int8 range — measured trajectory-dominance
   collapse to a constant action).
5. **Per-representation alpha — the big one.** Tabular's alpha=0.1 is
   catastrophically high for shared-weight TD (deadly-triad instability):
   rookie discriminator measured 0.1 -> DNF vs 0.0125 -> optimal 11 steps.
   NN brains train at alphaPpm 12_500. Consequence: the MLP needs the full
   560-race reference schedule (at 250 it is still mid-learning), while
   tabular gets 2/4 convergence at 250.

## Gate measurements (LEGEND, 4 seeds, reference schedule)

- Tabular @250: 2/4 converge, mx10 207-218, ming 20; @560: see sweep below.
- Linear head (kind 1): 4/4 duds at every alpha/budget tried — CAPACITY
  verdict, not a bug: a direction-factored linear Q cannot represent
  junction-specific routing (100%-aliased by construction). It is the
  measured floor and stays available as a reference kind.
- MLP (kind 2) @560, alpha 12_500: converges to mx10 211 / ming 20 —
  indistinguishable from converged tabular (n=1 spot check; the 4-seed
  sweep is the gate table recorded below).
- Gas: MLP training race ~8.1-9.0M (vs tabular 3.0-3.4M cold / 0.7M
  converged; the NN pays forward+backprop per tick but a flat 39-word
  weight I/O vs per-state SSTOREs). Eval race ~2.4-2.5M mid-training,
  ~1.8-2.1M converged (vs tabular 0.5M converged) — all far under the 24M
  budget. NOTE eval gas is dominated by race length until convergence.

### Gate table (LEGEND, reference schedule, 4 seeds/cell)

| kind        | budget | converged | converged skill (mx10/ming) | dud |
|-------------|--------|-----------|------------------------------|-----|
| tabular     | 250    | 2/4       | 207-218 / 20                 | 2/4 |
| tabular     | 560    | 1/4       | 208 / 20                     | 3/4 |
| linear      | any    | 0/4       | —                            | 4/4 (capacity) |
| MLP a=12.5k | 560    | 1/4 (+1/1 spot seed) | 207-211 / 20      | 3/4 |

**Verdict:** converged-skill parity CONFIRMED — every converged brain of
either representation lands at mx10 207-218 / ming 20; the representations
are indistinguishable when they converge. Dud-rate parity INCONCLUSIVE at
n=4 (both show the known bimodal dud behavior; tabular itself moved 2/4 to
3/4 between budgets on the same seeds). A wider sweep is the obvious next
measurement when machine budget allows. Converged-brain gas: MLP 2.8M
train / 0.85M eval vs tabular 0.77M / 0.56M — modest overhead, ~8x under
the 24M ceiling.

## Tier A measurement (2026-09-03)

Tile-speed + own-speed columns (cfg.nnExtInputs) SHIPPED and regression-
covered (NNRealm.t.sol exercises the ext path; default suite green). Delta
sweep on LEGEND @560: **0/4 converge with Tier A on vs 1/4 off (same
seeds)** — the D12 lesson in NN form: added observation dimensions cost
convergence budget and only pay when the signal is decision-relevant on the
racing line. Recommendation: keep nnExtInputs OFF at venues; revisit with
speed-textured tracks (line-spread principle) or longer schedules.

## On-chain realms (2026-09-03)

Shipped: `TrackManager.addRealmTrack` (canonical tiles + 2-byte/cell
extension plane; worlds are DATA, physics engine-owned), `trackExt` read
path, `isRealm` flag (the venue-config check — money venues stay canonical
per owner ruling), `Workshop.publishRealm` (same daily/size/structural gates,
painted-tier alias cap), and the engine world-channel observation (ext plane
bytes -> reserved columns 28-35, extended cache keys so no state aliasing).
Regression-covered end-to-end by test/NNRealm.t.sol (MLP trains + races on a
realm track). Open: a learnability demo — a realm whose channel-0 plane marks
the racing line should reproduce the line-spread convergence win; good first
community-facing example when realms open.

## Tier C probe (2026-09-03) — INCONCLUSIVE at reduced scale

Capability shipped: opponent-speed columns (56-71) ride the ext word when
cfg.opponentSense && cfg.nnExtInputs; exercised end-to-end by
test/NNScuffleSim.t.sol (2-car co-training + duels on TWINSTART). The
D12 question (does NN generalization fix the 53.9% stranger failure?)
CANNOT be answered by the reduced probe: two runs with disjoint seeds gave
opposite patterns (20/20-vs-0/20 then 1/20-vs-14/20) — results are dominated
by which brains happened to converge (the known dud lottery), not by the
sense condition. Protocol for the real answer, when machine budget allows:
train a pool per condition, SCREEN each brain for solo convergence (ming
< 999), then duel only converged brains, >=8 pairs per condition, and add
the round-robin condition from the D12 original. Until then Tier C stays
OFF at venues (same posture as D12's tabular sense).

## Engine tick-loop gas pass (2026-09-03)

Two byte-exact assembly rewrites, chosen by worst-case relevance: `cacheFind`
(the per-tick linear scan that grows to ~2x maxTicks entries at the
contention worst case) and `writeSnapshot` (6 bounds-checked byte stores per
car per tick). GasProbe after vs the gas-ceiling commit's documented
baseline: **87.6K/tick non-training (was ~89K), 115.3K/tick training (was
~118K)**, max-track cold-train worst 12.40M (documented band 12.29-12.7M),
addTrack unchanged. 162/162 default tests green including replay-hash
suites, so the replay byte stream is proven identical. The known adversarial
eps0 clone-field contention case (~43M, size-independent) is unchanged —
still the documented ceiling threat, owned by the contention design, not the
tick loop.

## Owner rulings 2026-09-03 (post-ship)

1. **Realms run brains READ-ONLY** — confirmed, with the product framing
   that makes it a feature: players clone their base brain into a SWARM of
   realm copies, each adapting to a different environment, while the base
   brain is trained only by the main game. The clone is the mechanic, not a
   limitation. **Owner nuance (same date): read-only is partly sequencing —
   the aspiration is training your brain as a SPECIALIST in something, but
   the game world isn't big enough for that yet.** Specialization requires
   niches: today the world has one skill axis (navigate fast), so
   "specialist" collapses to "converged." Niches arrive exactly via the
   capability-gap pipeline below — sense-exploiting tracks (speed-texture
   readers, contention brawlers, realm-channel natives) make distinct
   policies excel in distinct places. When that exists, the swarm becomes a
   specialist PORTFOLIO (per-realm/per-niche copies), and the parked
   bridge-back decision is where a proven specialist would meet canonical
   play. (Bridge-back remains a separate future decision.)
2. **Tier D economy inputs DEFERRED** — because the NNs are not optimized
   yet (see economy-inputs-design.md verdict).
3. **BUILD FOR THE NNs** — direction, not just a parameter fix: the target
   end-state is NN brains as THE brain (tabular = legacy compatibility),
   conditional on NNs proving they work, because the payoff is
   expressiveness — harder/more complex tracks and tasks. The tutor-alpha
   question resolves accordingly: progression retunes around the NN base
   (12_500 ppm) with a per-kind table for legacy tabular, plus an
   engine-side NN alpha cap so no venue config can brick paid training.

### What "NNs work" must mean (the promotion gate for NN-first)

1. Parity on classic tracks — DONE (converged-skill parity, this doc).
2. Dud rate at scale — **MEASURED 2026-09-03: FAIL.** 20 seeds/kind @560 on
   LEGEND: tabular 7/20 duds (35%; converged band mx10 203-220/ming 20);
   MLP **19/20 duds (95%)** — only seed 7 converged (mx10 211/ming 20,
   exact parity when it lands). The earlier parity result was a lucky
   brain-init draw (init seed 77 vs the pool's seedBase-derived inits).
   Training gas 94.4B vs 21.7B total (~4.4x/race). At 95% duds the
   probation/re-imprint loop is a slot machine (~14 re-rolls per success) —
   not shippable. Failure hypotheses for the optimization round, in test
   order: (a) init sensitivity — small-random init + frozen biases + leaky
   ReLU leaves most nets in basins the reduced layer-1 LR can't escape;
   try structured inits (e.g., per-flag column priors seeded from the
   canonical flag ordering) and init-quality screening at mint; (b) alpha
   12_500 was chosen to stop rookie divergence but may be too cold for
   LEGEND restructuring in 560 races — try a decaying alpha schedule
   (hot early, cold late, mirroring the eps walk); (c) the eps schedule
   itself is tabular-tuned; (d) HID=16 may be under capacity for LEGEND's
   junction structure. NN-first promotion is BLOCKED until a config passes
   this pool at tabular-or-better dud rate.

   **Optimization ladder (2026-09-03, 20 seeds each @560):** A screened
   inits 19/20 duds — AND the screen itself was unpassable (59/60 re-rolls
   exhausted: 60 rookie races cannot learn what 400 provably can); B alpha
   decay 25K->6.25K 18/20 (only config that moved); C long-explore 19/20;
   D HID=32 **20/20** (more params at cold alpha = slower still). Unified
   diagnosis: **int8 shared-weight TD learns ~4-8x slower than tabular** —
   init, schedule, and capacity are not the binding constraint; BUDGET is.
   **OPT E/F results (2026-09-03): the budget hypothesis is WRONG and the
   real mechanism is POLICY CHURN.** E (2000 races, flat 12.5K): 20/20 duds
   — worse than 560. Decisive evidence: seed 7's first 560 races were
   bit-identical to its converged @560 run (same init, same walk), so it
   WAS converged and races 560-2000 destroyed it. F (2000 races, alpha
   25K->6.25K): **17/20 — best yet**, and seed 7 SURVIVED to 2000 under the
   near-zero late alpha. Training-dynamics finding #6: with function
   approximation, on-chain TD does not converge-and-stay — it drifts
   THROUGH good policies; continued training past convergence is actively
   destructive, and the damage rate scales with late-phase alpha. Tabular
   is immune (per-state cells don't interfere). Consequence: the fix is a
   STOPPING RULE, not more training — probe greedy finish per training
   chunk, freeze on pass (OPT G, running). This converts the gate metric
   from P(good at race N) to P(ever good), and doubles as the product
   checkpoint mechanic (probation probe = stop signal). Tutored-tabular
   control: max tutor alpha 200K gives the SAME 7/20 duds as base — tabular
   duds are exploration luck, alpha-invariant; the 7/20 bar stands.

   **OPT G result (2026-09-03): GATE #2 PASSED — 0/20 duds.** Probe-and-
   freeze (train in 40-race chunks at flat alpha 12_500, probe greedy
   finish after each chunk, stop on pass, cap 2000): every seed converged
   into the converged-tabular quality band (mx10 202-216, ming 20), avg
   stop at race 796 (range 160-1760). Against best-conditions tabular
   (7/20 duds at ANY tutor alpha), the NN protocol is strictly better:
   **0% duds vs 35%**, identical final skill, ~1.4x tabular's reference
   race count. Training-dynamics finding #7: P(ever good within 2000
   races) = 100% on this pool even though P(good at any FIXED race count)
   is ~5-15% — the wandering net passes through goodness reliably; the
   protocol's job is to catch it there. REQUIREMENT this creates: NN
   training in PocketGP (trainBatch) MUST ship with the probe-and-freeze
   loop — chunked training with a greedy-probe stop rule, never an open
   training tap. That wiring is the next implementation item before NN
   pets reach venues. Gate #3 (capability gap) is now unblocked.

   **OWNER RULING 2026-09-03: CONFIRMED — alpha-selling tutors retired.**
   Implemented same day in PocketGP: per-kind fixed alpha (tabular 100K /
   NN 12_500), probe-and-freeze graduation wired into trainBatch (greedy
   probe of the target tier every PROBE_EVERY[tutor] races; Graduated
   event; train/trainBatch revert PetGraduated afterward), resumeTraining
   as the informed opt-out, tutor upgrade repurposed to probe cadence
   [10,8,6,4]. Original proposal follows for provenance:

   **Proposed ruling — retire alpha-selling tutors (2026-09-03, confirmed
   above):** the measured record shows the ALPHA_PPM tutor sells a PLACEBO
   to tabular (dud rate + skill alpha-invariant: 7/20 / ming 20 at 100K
   and 200K alike) and POISON to NN (any tutor level diverges the brain).
   Principle: training reliability is the core experience and must never
   be the paid tier — probe-and-freeze ships free and default in
   trainBatch so every pet is guaranteed to graduate. Upgrades sell pace
   and texture, never outcome: (a) convenience — larger chunks per tx,
   higher probe cadence (real gas/time savings, zero skill delta); (b)
   content — specialist curricula, harder tracks (realms/platformer axis);
   (c) ceremony — graduation moments, brain-viewer cosmetics, lineage.
   Supersedes the earlier "per-kind alpha table" framing: there is no
   alpha knob worth selling for either kind.

   **Gate #3 campaign log (2026-09-03):** v1 speed-ladder metric FLAWED
   (min-over-probes rewarded the seeded tie-break lottery; fixed to
   mean-of-8). v2 speed-ladder track LEAKS: tabular hit perfect 25.0 12/12
   with no speed sense — finding: own-speed is indirectly observable
   through D9's speed-scaled lookahead (different geometry sampled at
   speed 2), and calcNewPos wall-checks only the DESTINATION, so speed>=2
   cars jump 1-cell walls (latent P3 JUMP mechanic, noted in
   platformer-direction.md). Consequence: NO speed texture can isolate a
   sense — speed entangles with dynamics; on speed tracks tabular BEAT the
   NN (250 flat 12/12 vs 250 on 6/12). v3 signpost-ladder (physics-inert
   realm channel marks the correct side of aliased junctions, wrong side
   +2 ticks): BOTH kinds sat at the identical 350 fixed-turn ceiling — the
   NN never used the channel. Training-dynamics finding #8: **int8 TD has
   a minimum learnable reward differential**; a 2-tick advantage
   quantizes to no gradient at QSCALE 16. v4 dead-end: **0/12 BOTH kinds**
   — reward too sparse to learn from at all; finding #8 revised to a
   TWO-SIDED window (differential > int8 floor AND environment completable
   under exploration). v6 sticky (+4-5t, hidden one cell deep, dense):
   tabular 37.7 avg (sticky is CANONICAL — it probes one cell and backs
   out for ~2t, compressing the channel's exclusive value under the floor
   again); NN 1/12 converge, the one at 39.0 — no gap. G5 8-junction
   varied speed ladder (owner scaling hypothesis): tabular 45.0 FLAT
   12/12; NN 1/12 (460) — the generalization advantage is GATED BEHIND
   convergence on long/corridor tracks, untestable until that's solved.
   QSCALE 64 probe (worktree): v3 1/12 (worse than stock 5/12), v6 1/12 —
   the documented saturation cliff; the scale knob trades resolution for
   range and stock 16 is near-optimal. **GATE #3 VERDICT: NOT CLOSED —
   blocked on training dynamics, not representation.** Corridor-ladder
   discriminator geometry is convergence-hostile for the flag-MLP (nearly
   all cells alias, shared weights absorb contradictory targets far beyond
   LEGEND's maze distribution), and every design that survives tabular's
   canonical-sense mitigation leaves <=2-4 ticks of exclusive advantage —
   under the structural int8 floor. Ranked next frontier: (1) CURRICULUM
   training (short->long; carry LEGEND-class convergence onto ladders);
   (2) a finer update path (int16 accumulators / eligibility traces
   instead of raw QSCALE); (3) discriminators on OPEN maze geometry where
   the MLP demonstrably converges — e.g., LEGEND with channel-marked
   shortcut doors — instead of corridor ladders.

   **Frontier #1 MEASURED (2026-09-03, CurriculumSim): positive but
   insufficient — finding #10.** Rookie(200) -> 3-junction mini(600) ->
   full G5 ladder(1200), same seeds/budget/metric as the direct baseline:
   **3/12 converge vs 1/12 direct**, and the two solid finishers (460,
   475) converged EARLY in phase 3 (races 880/1080, right after transfer)
   — the transfer effect is real, tripling convergence, but corridor
   convergence remains majority-blocked. Curriculum stays in the eventual
   recipe (nearly free: PocketGP trainBatch's tier rotation IS a built-in
   curriculum), but the int16-accumulator / eligibility-trace update path
   is PROMOTED to frontier #1: the arithmetic, not the schedule, is
   starving credit assignment on long corridors.

   **THE TRAINING PROBLEM: BEATEN (2026-09-03, iteration-2 campaign).**
   Final recipe, every component measured-in and every alternative
   measured-out (findings #11-#13):
   1. Q8.8 sub-resolution kernel (int16 lanes, same +-128 envelope; 78
      words/brain) — raw form REGRESSED everything (finding #11: the int8
      zero-floor was a load-bearing noise gate) but enabled:
   2. the calm clock, alpha 6_250 — impossible below the old int8 floor;
      restores LEGEND to 1/20 duds (vs 0/20 stock, FASTER: stop race 698)
      and preserves the corridor credit gain;
   3. gated curriculum — rookie -> 1-junction -> 3-junction -> target,
      each rung trained until the graduation probe passes (fixed-length
      phases undertrain: 6/12 seeds failed ROOKIE at fixed 200 races);
   4. re-imprint on stall (finding #12: rung speed predicts target success
      almost perfectly — GXL split 4/4 fast vs 0/7 slow) at ANY stage;
   5. structured init (finding #13: random init = ~20% viable-imprint
      lottery; hidden unit j born attending to direction j%4 with
      double-range weights raises the rate ~2x; LEGEND unaffected, 1/20).
   RESULTS: 20-seed pool 18/20 (90%) converged at the 450-467 band
   (= blind-tabular ceiling quality); combined 32-seed 26/32 (81%);
   eliminated en route: capacity (HID-32 worse under BOTH arithmetics),
   QSCALE-64 (saturation), fast-alpha gating (1/12 — churn beats the gate).
   The recipe is executable ENTIRELY with shipped product surface:
   setBrainKind re-imprint + trainBatch probe-and-freeze + tier
   progression; PocketGP NN_ALPHA_PPM updated 12_500 -> 6_250 (REQUIRED
   with the Q8.8 kernel — 12_500 is the churn rate there, measured 8/20).
   The science and the game converged on one loop:
   train tier -> probe -> graduate-or-re-imprint -> next tier.
   OPEN (unchanged): quality equals but does not beat blind tabular on
   speed ladders — the capability gap (gate #3) remains the next frontier,
   now finally testable on a reliably-converging substrate.

   **GATE #3 VERDICT ON THE BEATEN SUBSTRATE (2026-09-04, finding #14):
   capability DEMONSTRATED at single-junction; does NOT compose.** The
   physics-inert signpost family (realm channel 0 marks the correct side;
   wrong side +2-tick detour; junctions flag-aliased) on the Q8.8/gated
   substrate:
   - THE PURE RESULT: mirror-pair flash cards (correct-LEFT vs correct-
     RIGHT 1-junction, identical except channel) — certified NN readers
     score 102/102 at production nerves (eps 4). A blind/tabular brain
     CANNOT pass both: the fixed-turn policy scores ~102 on its favored
     mirror and ~120 (the +2 detour) on the other. Reading the author's
     channel is the ONLY way to ace both -> this is a capability tabular
     provably lacks. Reproduced across independent draws.
   - THE BOUNDARY: it does not compose. The exact certified 102/102 reader
     (id 95_004), FROZEN, scores 878 on 3 junctions and 973 on 8 (blind
     wall 695) — worse than blind. Frozen transfer is draw-dependent: one
     probe draw hit tri 280 (perfect), but the full 12-seed x 6-imprint
     dual-lottery pipeline (fresh weights AND walk per imprint) landed
     0/12 under the <680 bar. Continued training past the mirror gate also
     destroys the reading (churn, finding #6 again). So the channel-reading
     basin is BRITTLE in two directions at once: it neither survives more
     training nor generalizes zero-shot to junction sequences.
   - eps-0 eval was a confound (flattered the never-looping tabular
     baseline vs loop-prone frozen readers); all gate-3 numbers above are
     eps-4 production nerves. Blind wall re-measured 695 (686-703).
   INTERPRETATION: gate #3's claim — "NN brains read senses tabular cannot"
   — is TRUE and measured at the atomic scale (the mirror pair). The
   stronger claim — "a single frozen brain out-races blind tabular on a
   full sense-exploiting track" — is NOT achieved on this v1 int8/Q8.8
   substrate; the reading is real but too brittle to carry 8 junctions.
   NEXT (not run, ranked): (1) per-junction value bootstrapping — train the
   tri rung WITH channel + probe-freeze the moment tri gates, accepting the
   churn risk the mirror-only recipe avoided; (2) eligibility traces to
   propagate the channel signal across the junction sequence; (3) a wider
   hidden layer now that Q8.8 removed the saturation cliff. The atomic
   capability is banked; robust composition is the open frontier.

   **PRODUCT AUTONOMY + COMPOSITION TRENDLINE (2026-09-04, findings
   #15-#16, owner product-first directive).**
   #15 — REPRESENTATION TRADE-OFF, measured (ProductRaceSim): frozen pets
   on 5 UNSEEN 6-8-junction complex speed tracks: TABULAR finishes 25/25
   at competent means (340-630) — the "autonomous on new content" product
   claim is TRUE TODAY on tabular; NN loses all 25 pairs (many DNFs).
   Mechanism: tabular degrades gracefully on unseen local patterns
   (neutral init row -> wander -> recover) while shared NN weights
   extrapolate CONFIDENT WRONG answers -> loops. Diversity-training the
   final rung (3-track rotation) softens but does not fix (870-1000).
   Complex races SHIP NOW on tabular pets; the NN is the CONCEPT brain.
   #16 — SEAM COVERAGE MONOTONICALLY BUYS COMPOSITION (Gate3FinalSim
   test_g3seams): frozen 8-junction exam scores by training coverage:
   mirror-only 973 -> lucky-seam draw 878 -> seam-trained duo cards 713
   (wall 695, perfect ~590). The abstraction (finding #14's 102/102) is
   intact; composition improves stepwise with each connective-tissue class
   in training. Not yet across the wall: duo-gate arising ~1/12 x 4
   imprints. v2 path is precise: trio-card rotation (next seam class),
   arising-rate work, THEN the wall. eps-4 throughout.

   **NN-FIRST TRANSFER CAMPAIGN (2026-09-04, finding #17, owner ruling:
   "I rather perfect the NN" — do not fall back to tabular).**
   First: on tracks BOTH brains master, they TIE exactly (finding #13's
   convergence identity, mx10 211/ming 20) — tabular never beats a
   converged NN; its only edge is unseen-content degradation. So the
   NN-first gap is transfer, and it was attacked as a training-coverage
   problem across 8 dose points (ProductRaceSim pool/recipe/infinite
   tests, 5-20 seeds each, eps-4, same 5 unseen 6-8J eval tracks):
   - Pool breadth: P=3 0/5 transfer; P=6 1/5 FULL (first frozen NN ever
     to finish all 5 unseen: 345-768); P=12 0/5 but the floor RISES
     (762-990, no hard DNF walls) — breadth spreads competence thinner
     but wider.
   - Budget 2x at P=12: no change — the budget is never spent; the
     sentinel gate (3-of-P) freezes brains first. The GATE, not the
     budget, decides trained-ness at freeze.
   - Strict all-pool gate (P=6): 1/5 strong, and the star is TABULAR-BAND
     (336-561 across all 5 unseen) — the best frozen NN transfer ever.
   - Arising rate at 20 seeds: 2/20 strong per-seed; per-IMPRINT the
     strong rate is ~1-3% (77 recipe imprints -> 1 acceptance).
   - PROBE-CERTIFIED GRADUATION WORKS: gating acceptance on 2 held-out
     never-trained tracks (<=650) accepted 1/10 pets (imprint 5) whose
     unseen means (446/526/572/752/872) confirm real transfer — ZERO
     false accepts in 77 imprints. Selection is solved; creation is not.
   - INFINITE-TRACK training (fresh generated track every 40-race block,
     memorization impossible, gate = 3 never-trained probes): all 5
     graduate the weak gate, 0/5 strong (817-1000) — same uniform-
     moderate floor as P=12. Variety does NOT create stars.
   INTERPRETATION: strong generalization on this 72->16->4 substrate is
   an INIT property (~1-3% of imprints), modestly amplified by strict
   gates, UNMOVED by pool breadth, budget, or memorization-proof track
   regeneration. The product recipe (probe-certified freeze + re-imprint)
   is mechanically proven but needs ~30-80 imprints per certified pet —
   viable as a rare "prodigy" event, not the default path. NEXT (ranked):
   (1) BREED FROM CERTIFIED — breedBrains crossover of two certified
   generalizers; if transfer inherits even partially, the game's own
   breeding loop becomes the arising-rate amplifier (game-native, zero
   new mechanism); (2) init-family search — measure arising rate per
   structured-init variant (the one lever finding #12 already proved
   moves lottery odds); (3) architecture (wider hidden now that Q8.8
   removed saturation; eligibility traces). Harness: ProductRaceSim
   test_product_pool6/pool12, test_pool12_budget, test_pool6_gateall,
   test_pool6_arising, test_recipe_a/b, test_pool_infinite.

   **GENESIS-BRAIN GATES (2026-09-04, finding #18, owner ruling: run the
   init lottery in the FACTORY; every player starts from a certified
   generalizer clone and trains it themselves).** Three gate experiments
   (ProductRaceSim test_genesis_breed/retrain/gentle; parents are
   deterministic single-seed replays of the two known certified stars —
   replay verified bit-for-bit, parent means reproduce exactly):
   - CLONE: breedBrains(A, A, child, seed, 0, 100) is an exact copy —
     the distribution op exists today, zero new engine code. (Eval means
     shift slightly across ids because car id keys race randomness; the
     policy is identical.)
   - BREED-FROM-CERTIFIED: TRANSFER INHERITS. 12 children of the two
     certified stars, evaluated FROZEN with zero post-breed training:
     4/12 in/near the strong band (child 11, 15% mutation: 367-600 on
     ALL five unseen — parent-grade), 1 dud, rest moderate. That is
     ~10-30x the ~1-3% fresh-imprint arising rate at zero training cost.
     Factory loop: 2 certified parents -> 12 frozen children -> transfer
     probe -> ~3-4 newly certified, seconds of compute, fully game-native.
   - RETRAIN-SURVIVAL: FAILS IN EVERY REGIME. Gradient training of an
     adopted certified clone on 3 new world tracks: open tap (rookie
     eps-90 schedule) destroys ALL transfer in 80 races and never
     recovers by 800; probe-freeze guardrail still degrades 348-660 ->
     826-947; GENTLE regimes (eps 15 fixed, alpha 6250 AND 1562) also
     destroy everything within 80 races — after 800 races the clone
     cannot finish even the worlds it is training ON (worse than
     scratch). Mechanism is a shared-weights catch-22: high eps churns
     the learned structure (finding #7/#14); low eps reinforces
     confidently-wrong priors on unfamiliar content with no exploration
     signal. TD fine-tuning of adopted brains is DEAD on this substrate.
   VERDICT: the genesis model ships with "training" = SELECTION. Brains
   are read-only in play (aligns with the realms read-only ruling);
   weight changes happen ONLY via (a) factory scratch-training
   (curriculum + probe certification) and (b) breeding + probe. The
   player loop: race your lineage in worlds (races are the fitness
   probe), breed the winners, certify — evolution as gameplay. Worlds
   and regimes differentiate WHICH traits the probe selects, so "train
   it yourself through different worlds" survives as selection pressure,
   not gradient descent.

   **THE PLASTICITY LAW (2026-09-04, finding #19, owner pushback:
   "training is one of the core of the game loop — I don't love
   freezing").** Seven continued-training regimes on deterministically
   replayed certified stars, ALL destructive (ProductRaceSim
   test_genesis_retrain/gentle/lifelong/rehearsal/headonly/generational):
   - open tap (eps-90 restart): all transfer dead in 80 races;
   - probe-freeze guardrail: froze at 520, still degraded 348->870;
   - gentle eps-15 at alpha 6250 AND 1562: dead in 80 races, and by 800
     races cannot finish even the worlds being trained on;
   - gated no-dwell rungs (the lifelong-curriculum shape): dead after
     one world rung — refutes the post-convergence-DWELL hypothesis;
   - 50/50 old-pool rehearsal interleave: dead after one rung;
   - HEAD-ONLY (new nnHeadOnly kernel flag, W1 frozen, linear TD on a
     fixed basis): partial hold one rung (628-917) then dead — 16
     shared hidden features leave no capacity for locality, even head
     updates interfere globally;
   - raising bred newborns (full youth curriculum on inherited weights):
     all 4 graduate FAST (160/400/560/1120 races vs ~1500-3000 fresh —
     bloodlines learn 3-10x faster) but inherited generalization is
     destroyed (776-976 unseen).
   THE LAW: on this 72->16->4 substrate, TD training MASTERS the content
   it trains on (reliably, cheaply, faster with bred weights) but CANNOT
   retain generalization through further updates — there is no stable
   attractor at a generalizing policy (finding #7's churn, now closed);
   BREEDING transmits generalization (4/12 frozen) but only if the child
   is never TD-trained afterward. Two operators, two conserved
   quantities. GAME SHAPE: two pet archetypes — RAISED pets (the core
   training loop, intact: curriculum/dailies/Ghost bosses produce
   content-masters, 90%+ on trained tracks) and BORN pets (frozen
   prodigies from lineage, the generalizers, certified by racing a Ghost
   they never trained on). Training stays core for mastery + speed
   (bloodline acceleration); generalization is bred and certified, never
   gradient-trained. nnHeadOnly ships default-off (legacy byte-exact);
   kept as the P3 substrate lever (new action heads on frozen features).

   **EVOLUTION BRANCHING GATED (2026-09-04, finding #20, owner ruling:
   replace two-parent progression breeding — an exponential capital
   grind — with tree branching: stake a pet in a world, it pops out
   versions you train; keep ~3 per world; campaign-scoped).** Measured
   (ProductRaceSim test_evolution_branch/mut/depth, star replayed):
   - SELF-BRANCH INHERITANCE IS ~LOSSLESS: 28/28 branches across
     mutatePct 0/15/30 land in the parent's strong band frozen (342-708
     vs parent 336-561; two grazes at ~707 @ mut30). Compare 2-parent
     crossover 4/12 — pairing mixes two weight-basins destructively;
     budding keeps one coherent brain + variation. The owner's asexual
     model is ~3x more reliable than pairing AND needs one pet.
     mutatePct up to 30 is safe -> generous sibling variation.
   - RAISE SPEED comes from the PARENT'S GENERALITY, not from lineage
     per se: branch-of-certified-star conquered a 3-world set in 480
     races (fresh baseline 1520); but branch-of-that-conqueror (gen3)
     took 1760 on the next set — no advantage (the conqueror had traded
     its transfer for world mastery, finding #19, so its branches carry
     nothing general). Also: raising branches through a SHORTENED arc
     (rookie -> worlds, no mid rungs) was unreliable for everyone
     (branches 1/3, fresh 2/3, n=3) — curriculum structure dominates.
   DESIGN RULES: (1) EVOLUTION FLOWS THROUGH GHOSTS — branch only from
   Ghost-certified (generalizing) nodes; world-conquerors are leaves.
   (2) Every world needs its full rung ladder (movement-curriculum.md
   pattern); shortcut arcs fail even good blood. (3) Branch mutatePct
   default 15, safe to 30. Memos: evolution-tree.md (staking flow, K=3
   storage, open-world worldId registry), movement-curriculum.md
   (M0-M7 + Ghost).

   **LIMIT TEST 1 + GHOST BAR (2026-09-04, finding #21, both
   decision-free parallel runs).**
   - MAP CEILING (test_limit_maps, frozen certified star vs frozen
     tabular star, meanLong DNF=400): the certification INVERTS finding
     #15's tabular edge — the generalizer beats tabular on extended and
     out-of-distribution maps: 10J 612-vs-957, 8J wild-strides(11/13,
     never trained past 9) 521-vs-993, 12J-wild 922-vs-1681; 12J
     borderline (1091-vs-816); 16J breaks both (3621/2038). Campaign
     rule: dailies can escalate to ~10-12 junctions AND beyond the
     training stride distribution (the abstraction covers OOD strides);
     16J+ is endgame content needing its own rung, not free
     extrapolation. Finding #15's "tabular wins on unseen" was about
     MEMORIZER NNs — certified generalizers win.
   - GHOST BAR (test_ghost_bar): 6 generalizer branches vs 3 memorizer
     NNs (raised single-track), each on 6 fresh never-trained ghost
     draws: generalizers 327-700 (worst 700), memorizers 890-1000 (best
     890) — a 190-wide clean gap, zero overlap in 54 evals. BUILD
     CONSTANT: Ghost certification = mean-of-8 at eps-4 <= 750 on a
     fresh draw (2 draws for anti-luck robustness). K=9 saved branches
     per world RULED (owner, ~1.6M gas per elective save).

   **CAMPAIGN E2E VALIDATED ON SHIPPED CODE (2026-09-04, finding #22,
   WorldCampaignSim test_campaign_e2e).** The full genesis loop runs
   through the production WorldCampaign contract and reproduces the
   research findings exactly:
   - Certified star cloned into a real PetNFT pet (the genesis
     distribution op) -> 9 buds via budFromPet -> Trialed FROZEN via
     wc.trial: 9/9 CERTIFIED (means 482-562 vs bar 750) — finding #20's
     ~lossless self-branch inheritance through product code.
   - A bud raised via the shipped wc.train rung path graduates the
     rungs but FAILS its Trial (945) — finding #19's plasticity law
     through product code: on same-family content, buds certify frozen
     and training costs certification.
   - The BAD-ROOT arm (memorizer root, first run): 0/9 frozen AND 0/6
     raised — raised buds re-converge to the root's basin (bad blood
     ANCHORS, consistent with #20's gen3 result). LAUNCH RULE: starter
     pets MUST be certified stock; a memorizer root cannot bootstrap a
     tree from any direction. The 9 slots are the player's parallel
     experiment board only when the root is worth experimenting on.
   Deploy wiring shipped (Deploy.s.sol + DeployMainnet.s.sol: deploy +
   setCaller + manifest + ownership assertion).

   **THE SECOND ACT IS REAL (2026-09-04, finding #23, WorldCampaignSim
   test_campaign_world2 / test_campaign_world2ls, both on shipped code
   incl. registerWorldFull's per-world Trial protocol):**
   - Long-haul worlds (10-14J ladders, 12J trial, 400-tick budget) are
     IN-FAMILY: a frozen movement-certified bud certifies outright
     (608 vs bar 1000, finishing 12J in ~61 steps) — the #21 OOD
     inversion through the shipped Trial. Long maps = bonus content
     for certified lines, not skill worlds. (The v1 trial() hardcoding
     bar 750/DNF 100 made long worlds mathematically uncertifiable —
     fixed in v1.1: per-world bar/DNF/maxTicks.)
   - Line-spread venturi worlds ARE out-of-family: frozen movement
     buds fail the venturi Trial (1000/1000, bar 600) — the Trial
     discriminates families correctly. And raising is genuinely HARD:
     a crude 3-rung raise via wc.train mastered the middle rung
     (212-316) but wobbled elsewhere (828-966) and failed re-Trial
     (896-1000). Conquering a new family needs a family-tuned
     curriculum — the second act is real gameplay (and exactly the
     skill the inverted-Ghost mode competes on). M4's from-scratch
     venturi arc data is the input for designing World 2's real
     curriculum.

   **M4 VALIDATED — COVERAGE CROSSES FAMILIES (2026-09-04, finding #24,
   CurriculumM4Sim, 6 seeds/arm).** Arm A (M0-M3 ladders only): 6/6
   graduate in 160-760 races but line-spread transfer is 0/6 (flat
   1000s) — venturi is fully out-of-family for ladder-trained pets.
   Arm B (same arc + 2 venturi tracks in the youth pool, all-8 gate):
   5/6 graduate at 2-3x the races (640-1920, 1-3 imprints; 1 seed
   capped), and line-spread unseen transfer appears: 2 strong (262,
   303) + 3 moderate (847-898), with ladder generality UNCHANGED
   (711-976 vs 693-1000). Finding #16's coverage law extends ACROSS
   FAMILIES: putting a family in the youth pool buys its generality at
   no cost to the others, paid for in training races and a slightly
   harder graduation. Curriculum consequence: M4 earns its rung
   (movement-curriculum.md), and breadth-first youth ("prodigy
   curricula") is the alternative to second-act raising for
   multi-family generalizers — raise breadth in youth, or raise
   narrowly and branch into family worlds later; both are real paths
   and they trade races for slots.

   **WORLD 2 CONQUERED (2026-09-04, finding #25, test_campaign_world2ls_v2
   on shipped code): the branch-and-raise path WORKS.** Finding #23's
   crude-raise failure was recipe, not substrate: with tight rung gates
   (allFinish checked every 3 blocks) and the GRR rebirth escape hatch
   (4 lives/slot), a movement-certified bud branched into the venturi
   world conquered it on life 2 — rungs in 192/144/192 races, Trial
   ACED at 201 vs bar 600 (mastery; ~20-step finishes). Life-by-life:
   1000 -> 902 -> 201, and rung speed predicted the winning life again
   (finding #12, third confirmation). The full two-act campaign is now
   beaten end-to-end through WorldCampaign: act 1 genesis (9/9 frozen
   certify) + act 2 new-family conquest (rebirth discipline + free
   Trials). Both player paths to multi-family generalizers are now
   proven: breadth-first youth (#24) and branch-and-raise (#25).
   CONQUEST RATE (addendum, test_campaign_conquest_rate): 3 more
   independent slots, same discipline -> 1/3 conquered (slot 3 life 3,
   Trial 208 — mastery again). Pooled: 2/4 slots conquer in <=4 lives;
   per trial-reaching life ~2/12 successes (the ~1/5-ish arising rate
   in W2 form). Outcomes are BIMODAL: failed lives plateau 820-1000,
   winners ace 201/208 — conquest is earned per slot (~50% at 4
   lives, ~2-3.5k races) and near-certain across the 9-slot board.
   LAW-DRIVEN CURRICULUM (W2D, 4 venturi rungs + 1600-race budgets per
   LAW 2): 2/3 conquered (aces 213/207) AND the failing slot improved
   MONOTONICALLY across lives (808 -> 787 -> 706 vs the baseline's
   900-1000 plateaus) — funded curricula turn failure into a visible
   trendline toward the bar. Curriculum quality is a real lever on
   conquest economics, exactly the inverted-Ghost competitive surface.

   **M5 NEGATIVE — CONCEPT RUNGS NEED QUALITY GATES (2026-09-04,
   finding #26, CurriculumM5Sim, 6 paired seeds).** Adding 2
   mirror/signpost realm tracks to the youth pool (the M4 recipe)
   creates ZERO signpost reading: 0/6 arm-B seeds show both-mirror
   competence on unseen pairs (all 622-1000 near-DNF, with classic
   blind fixed-turn asymmetries), though all graduate the all-8 gate
   and ladder generality is unharmed (B ladder means ~774 vs A ~899).
   MECHANISM: the all-finish gate is BLIND-PASSABLE — the wrong-side
   detour still finishes (+2 ticks/junction), so pool membership never
   forces binding to the realm channel; finding #14's 102/102 readers
   required the flash-card protocol (alternating true mirrors under a
   QUALITY gate, both <=115, re-imprint on non-readers). CURRICULUM
   LAW: rung mechanics differ by skill type — navigation families
   work as pool membership (M4, #24); CONCEPT families need
   discrimination gates where the blind strategy FAILS (time-scored
   dailies, quality bars). M5 becomes a dedicated flash-card stage,
   not pool tracks; in product terms the mirror rung's daily is scored
   on TIME, not finishing.

   **M4b — YOUTH BREADTH HAS A BUDGET (2026-09-04, finding #27,
   CurriculumM4Sim arm C, paired seeds).** The venturi dose-response is
   NONMONOTONE: 6 ladders + 2 venturi graduates 5/6 (finding #24);
   6 + 4 venturi COLLAPSES to 0/6 — every seed exhausts all 4 imprints
   (~2600-2900 races) without ever holding all 10 tracks
   simultaneously, and frozen evals are flat 1000 everywhere. Two
   extra-family youth tracks is the measured sweet spot at this
   substrate (72->16->4). Open discriminator: capacity vs gate-budget
   (M4c runs the same pool at doubled final-era budget). Curriculum
   consequence either way: family additions to a youth pool are a
   PRECIOUS resource — the curriculum designer's real currency — and
   the inverted-Ghost meta inherits it (breadth allocation IS the
   strategy). M4c DISCRIMINATOR: BUDGET-BOUND, NOT CAPACITY-BOUND —
   at doubled gate-era budget (4800) the same 10-track pool graduates
   3/3 (1560/280/1960 races, 1-4 imprints), with among the BEST
   transfer numbers of any curriculum run (s30 ladders 348/367/422;
   s31 linespread 307/305) and per-seed family specialization. The
   substrate holds broad multi-family youth; each added family costs
   its share of gate-era RACES. Breadth currency = training races,
   linear-ish, not a capacity wall.

   **M6 NEGATIVE (weak-companion form) — NO OCCUPIED-SPACE GAP EXISTS
   (2026-09-04, finding #28, CurriculumM6Sim, 6 paired seeds).** A
   solo-trained pet already handles a wandering untrained companion at
   ZERO penalty (arm A: traffic 893.0 vs solo 892.4 mean over the 5
   unseen ladders) — a weak body on a 7-wide ladder never blocks the
   fast line, so there is nothing for traffic training to buy. Training
   WITH the companion + opponentSense (arm T) bought nothing and cost a
   small noisy generality tax (+19.5 solo / +25.2 traffic, seed-mixed)
   — D12's "sense without rivalry is state bloat" reconfirmed in
   curriculum form. M6 as a pool-era traffic rung is NOT earned against
   weak companions; the open discriminator is T2 (pre-trained BLOCKING
   companion — does a real gap appear, and does traffic training close
   it?). Until T2 says otherwise, the curriculum keeps opponentSense
   OFF in youth and M6 pends. T2 ADDENDUM (pre-trained pool-certified
   companion, 3 paired seeds): the PREMISE is refuted, not just the
   treatment — arm A's traffic-vs-solo gap is +3.6 x10-steps (~0.4%,
   sign-flipping): even a competent companion never blocks on ladder
   geometry (7-wide + speed-2: separate immediately or resolve in one
   contention tick), so there is nothing to train. T2 training bought
   nothing (+6.1 noise) and reproduced the sense-tax (seed 32 solo
   843->965). M6 IS CUT from curriculum v1; to ever earn a slot the
   gap must first be demonstrated via forced-contention geometry
   (1-wide chokepoints, merit-priority blocking leaders) — which is
   duel/venue content, not ladder racing.

   **M7 CUT — POSITION INDEPENDENCE IS ARCHITECTURALLY FREE
   (2026-09-04, finding #29, CurriculumM7Sim, 6 paired seeds).**
   stateHash carries no absolute coordinates (QRaceEngine.sol:292-309:
   four neighbour flags at lookahead=speed), so a shifted start is just
   a different opening texture: the fixed-start baseline finished ALL
   60 novel-shifted evals (0 DNF) and was ~13% FASTER on them than the
   start-variety arm (pooled 763 vs 864); variety youth was mildly
   counterproductive on standard starts too (+63) — pure training
   dilution. Solo eval start never varies (startOff only under
   training && multi-start && equidistant, engine:1112-1121). M7 cut
   from the solo curriculum; the skill it targeted lives in MULTI-CAR
   fielding (D13 rotation, multi-start-lineup research), not in the
   youth arc. CURRICULUM v1 IS NOW FULLY MEASURED: M0-M3 spine + M4
   (+2 family tracks, races-budgeted) + M5 flash-card stage + Ghost;
   M6/M7 cut with mechanisms. Two rungs cut, one respecified, one
   earned — the validation sweep paid for itself in avoided dead
   content.

   **8-PET RACES FEASIBLE (2026-09-04, finding #30, EightPetSim
   probe).** The engine's hard cap is ALREADY exactly 8
   (QRaceEngine.sol:1086 require n<=8); the 2026-08-30 contention
   buffer (n-1 conflicts/tick, :1145) scales correctly; no per-field
   fixed arrays. Two authored 8-start equidistant tracks accepted by
   TrackManager (DIAMOND 11x11, OPEN8 13x15). GAS: realistic resolving
   8-car worst case 12.58M (fits 24M with +11.4M headroom, 2.4x the
   4-car cost — super-linear via contention); pathological single-tile
   8-way convergence 24.36M (OVER budget) — the hazard is contention
   shape, not car count. SKILL PRESERVED at n=8 under D13 rotation:
   trained champ finishes first 42% vs 12.5% random, avg rank 2.7/8 —
   field-position-invert does NOT recur. DESIGN LAW: 8-pet money
   venues need purpose-built resolving tracks (staggered merges,
   finish rows, no 8-way single-tile convergence) + optional ~90-tick
   cap and D15 noContactTiles as gas backstops. Venue-track candidate
   authoring underway.

   **8-CAR VENUE CANDIDATES AUTHORED (2026-09-04, finding #31,
   EightPetVenueSim, 3 tracks, all bars passed).** A GOOWEAVE (17x15,
   goo-trench dodge, full finish row) and B BOOSTGLIDE (boost-pad
   speed-ladder idiom, pad lands exactly on the finish row) promote
   AS-IS: worst-case 8-car gas 2.6-3.2M trained / 12.6-14.1M all-dud
   grind, learnable in <=100 races, champ 12/12 firsts under rotation.
   C PAIRMERGE v2 (staggered pairwise merges into 3-wide goo-slalom
   boxes, per-pair finishes) is the ELITE TIER, gated on venue
   maxTicks=60 (14.0M grind): the only candidate whose finish order
   discriminates AMONG trained brains (champ-600 vs semi-100 field:
   5/12 firsts, avg rank 1.41 vs ~3.5 lottery on A/B, which any
   100-race brain saturates). Iteration recorded: v1's 1-wide merges
   were a dud-grind gas bomb (27.5M) and a skill lottery; 3-wide boxes
   fixed both. SYSTEMIC: 8-car gas hazard is exclusively shared-space
   dud contention (lane-isolated geometry self-bounds ~14M; any shared
   box needs a tick cap). Engine facts exploited: finish detected on
   LANDING tile only, boost teleports intermediates unchecked
   (engine:571-601) — the pad-to-finish-row trick.

   **TRIAL GRIND HARDENING (2026-09-04, finding #32, WorldCampaignSim
   test_trial_grind/_dist).** Trial seeds rotate per attempt and
   attempts are free — so the bar must be grind-proof. Measured over 40
   rotating-seed attempts each: a memorizer bud passed the 750 bar 4/40
   (luck tail; #21's calibration used FIXED seeds and missed it) while
   a generalizer bud passed 40/40. Full distributions: memorizer floor
   695, generalizer ceiling 620 — bar 650 gives 0/40 vs 40/40, perfect
   separation restored under adversarial grinding (2-consecutive@750
   also worked, 0/39 vs 39/39, but the constant is simpler). SHIPPED:
   TRIAL_BAR_X10 750 -> 650 (WorldCampaign). Unit suite green. Note
   the venturi world's explicit 600 bar already sat below its winners'
   ~200-213 aces — unaffected.

   **SEQUENTIAL RAISING IS A SKILL SWAP — TOTAL (2026-09-04, finding
   #33a, WorldCampaignSim test_w2_retention).** A movement-certified
   bud branched into the venturi world and raised to CONQUEST (venturi
   Trial passed) scores FLAT 1000 — all-DNF — on all 5 unseen ladders
   AND the W1 Trial: the W2 raise erased W1 movement completely, not
   partially. The plasticity law's harshest form, measured through the
   shipped product path. Confirms stacking path 1 (p3-staging.md):
   same-verb skills stack ONLY in one broad youth; sequential worlds
   produce specialists. The dual-youth positive arm (one 8-track
   LAW-2-funded arc -> both Trials) is #33b.

   **DUAL-YOUTH: SPECIALIZATION, NOT DUAL MASTERY — OPEN (2026-09-04,
   finding #33b, test_dual_youth v2 + M4c pooled).** With the probe
   cadence fixed to 80 (v1's 240-cadence was a harness flaw — the
   wander law struck a THIRD time; 1/3 memorizer-band vs 3/3 after the
   fix), broad 8-track youth graduates reliably — but NO seed passed
   BOTH Trials: one aced venturi (211) at 900-movement; pooled with
   M4c that is 0/6 dual-certified. At HID=16 broad youth yields ONE
   strong family + moderate other — per-seed SPECIALIZATION (already
   seen in M4c) is the mode. The stacked same-verb brain has not
   arisen in 6 attempts; untried levers: seed count (rate hunt),
   bigger gate budgets, HID width (eliminated for single-family
   convergence, but breadth may need capacity). Same-verb stacking
   stays OPEN; the specialist tree (proven) remains the shipping path,
   and NEW-VERB stacking via frozen additive columns (S2) is
   unaffected — it is construction, not lottery.

   **COMPOSITE COLUMNS COMPETE — LEGALITY MASKING REQUIRED (2026-09-05,
   finding #34, ShootingSim + JumpSim first runs).** The S2 composite-
   verb design's "additive by construction" claim FAILED its first
   measurement: after masked fire-column training (0x0F0, movement
   columns + features frozen), movement on plain unseen ladders
   degraded 343-657 -> 896-911. Mechanism: strafe-fire columns carry
   their own MOVE direction; once trained in crate contexts they
   COMPETE in the 9-wide argmax on crate-free tracks and misroute the
   pet — weight freezing does not protect BEHAVIOR when new columns
   embed old verbs. Fire also failed to learn (eval ~1000; exploration
   diluted over always-legal pointless fires; plus the frozen star
   DNFs crate-gate tracks outright — crates observe as walls, and
   walls where its texture memory says road make it loop). FIX (in
   build): LEGAL-ACTION MASKING at kind-3 chooseAction — fire legal
   only with an intact crate in range along heading, jump legal only
   with a valid landing; argmax and exploration restricted to legal
   actions. Restores movement-preservation by construction on
   crate-free tracks and concentrates exploration where the verb
   matters. ALSO: TrackManager's BFS cannot jump — jump-REQUIRED
   geometry is unbuildable ("start unreachable"); hurdle content must
   be jump-ADVANTAGED (full CRATE rows: BFS-passable, grind-through
   slow, hop-over fast). The measure-before-content discipline caught
   both before any W3/W4 content was authored.

   **W3 DIAGNOSIS — THE PET IS BLIND TO ITS TARGETS (2026-09-05
   overnight, finding #35, ShootingSim curriculum/calibration/variance
   runs).** The composite-verb substrate works (fire arising 4/4,
   movement preservation byte-exact — the S2.1 validation), and the
   W3 rung ladder trains SOMETHING — but production-protocol evals
   expose it: (1) fixed-seed holdout evals FLATTERED (0x85: 611 fixed
   vs 888-965 rotating — the #32 lesson now applied to research
   evals; all W3 evals must rotate seeds from here on); (2) per-draw
   variance is real and bimodal by draw CLASS (0xEB consistently
   mastered at 500-630 rotating; 0xBA consistently failed 957-1000);
   (3) ROOT CAUSE: cone targets are NOT in the input — stateHash
   observes adjacent/lookahead cells only, so a crate 2-3 out in the
   cone is invisible; the legality mask offers the verb but the brain
   cannot see why; it learns per-texture fire statistics, hence
   draw-class dependence. FIX (S2.2, dispatched): feed engine-computed
   cone-crate-at-range flags into the RESERVED world-channel input
   columns 28-30 (the sensor ABI's designed extension point) for
   kind-3 on canonical tracks; extend nnTrainMask to also train the
   W1 rows of those columns during masked verb training — the star
   never trained with cols 28-35 active (canonical tracks only), so
   their W1 rows are frozen INIT noise, movement-irrelevant: training
   them cannot move movement behavior anywhere. Then rerun the W3
   ladder. Jump remains blocked on its own bug hunt (in flight).

   **THE MASKED-VERB STACK COMPLETE — W3 PROVEN (2026-09-05 overnight,
   finding #36).** Jump's weight-level autopsy found THREE compounding
   starvations in masked verb training, all fixed kind-3-scoped
   (ed1ab045): (1) CREDIT — the ported reward pairing paid step i for
   step i-1's move, so a masked verb's own +progress landed on
   masked-out steps and was DISCARDED, while P1's final-tick hitWall
   stamped -8 onto every jump sample of a DNF race; kind-3 now pays
   each action for its own transition with true per-step hitWall.
   (2) EXPLORATION — epsPick9 under a mask now draws from mask-int-
   legal (non-masked explores train nothing). (3) RATE — a
   1-sample/race column at full-network alpha 6250 crawls ~300
   qu/sample toward a 177k target and never crosses the ~55k frozen
   argmax; masked training now runs frozen-basis LMS at x8 alpha,
   clamp 16 (2x under the measured collapse clamp). R0 jump: 1000 ->
   42. PLUS S2.2 senses: every verb needs its SENSE — cone-crate
   flags feed reserved world-channel cols 28-30 (the same coneTarget
   scan as legality/resolution, so sense and verb cannot disagree),
   and masked training also trains those W1 rows (init-noise rows the
   star never activated — movement untouchable, still byte-locked).
   W3 RESULT with the full stack: 5/6 children at 508-717 across ALL
   THREE holdouts incl. the formerly-hardest crate-wall draw
   (previously 855-958 tails) — cross-draw shoot generality achieved.
   Jump's hurdle-ahead sense (col 31, same pattern) in flight — jump
   on ladders was still blind (hurdles observe as generic WALL).
   THE LAW OF VERBS: a learnable verb needs SEE (its sense), OFFER
   (legality), FOCUSED EXPLORE, OWN-TRANSITION CREDIT, and a
   FROZEN-BASIS RATE. Every piece was found by a measured failure.
   2026-10-03 ADDENDUM (research/campaign-trials.md §22): a sixth piece,
   an UNCAPPED TARGET — a verb that RELOCATES the car (JUMP) bootstraps
   off the frozen heads at a cell they never reached, aliased with a W1
   start cell (~45-60 whatever the truth), so its value tied with the
   movement values; the masked JUMP step now trains toward max(TD
   target, realised return). W3 certification 59-75% -> see §22.

   **W3 CONTENT LAW — CRATES MUST SIT ON THE DRIVING LINE (2026-09-05
   overnight, finding #37, ShootingSim breadth + G1' discriminator).**
   Breadth funding (10-track pool, 2400 races) did NOT break the
   draw-class split: every child mastered the same 2/8 classes and
   failed the same 6 — the split is intrinsic to GATE GEOMETRY, not
   coverage. Junction-mouth crates sit off the driving line and never
   enter the cone on approach: they are detour puzzles, not shoot
   puzzles (the wall-family's in-lane crates trained well all along).
   G1' (same generator, crate moved to mid-stride IN the fast lane):
   strong children jump to 4/8 classes at bar 750 best-of-3 (388-591
   on passers). LAW: the shoot skill engages only where targets are
   cone-approachable on the driving line — a GENERATOR parameter, not
   a training problem. Remaining classes = S3 curriculum/content
   iteration with a known direction. Jump analog (S2.3): senses took
   hurdle-ladder arising to 4/4 improving (760-855); full convergence
   = W4 curriculum scope. W3/W4 Trial protocol per these numbers:
   multi-draw (2-of-3 fresh draws) once content reaches cross-class
   robustness; pathological draws (e.g. 0xBA) become tagged
   elite/boss content.

   **VERB-WORLD STRUCTURE — THE FOUR-ARM MATRIX (2026-09-05, finding
   #38, JumpSim combined/sequential/capstone runs).** At matched
   budgets (~1840-2640 races): (1) combined-from-scratch training
   (0x1F0 on mixed content) STARVES both verbs (742-970 vs solo bands
   508-717 fire / 760-855 jump); (2) sequential solo phases are the
   efficient path and stack losslessly by construction (frozen
   columns); (3) zero-shot composition on mixed gauntlets does NOT
   emerge (843-983 — mixed content is a THIRD context whose compound
   observations the solo columns never saw); (4) an 800-race mixed
   POLISH after sequential phases barely converts (777-790 ->
   761-790). MIXED-CONTENT PLATEAU: ~700-900 under every structure —
   solo families reach 400-600; compound contexts are the current
   frontier of the 16-unit frozen basis. CAMPAIGN CONSEQUENCE:
   sequential verb worlds (W3 fire -> W4 jump) ship the stacked brain
   efficiently; mixed gauntlets are ENDGAME content (like 16J maps) —
   playable, hard, plateau-scored — until a capstone recipe or wider
   basis moves the plateau. Movement stayed preserved in every arm.
   FUNDED-JUMP ADDENDUM: doubling the ladder phase (240+1600 races,
   3-track rotation) converts jump's mastered class to TRIAL-GRADE —
   410-477 (was 760-855) — while the unfavorable class stays 851-931.
   The per-draw-class split is UNIFORM ACROSS VERBS: funding converts
   reachable classes; class COVERAGE (content authored per the
   driving-line law + budget) is the shared frontier for W3 and W4.

   **W-JUMP TRIAL BAR MEASURED — 600, THE CLEANEST GATE IN THE GAME
   (2026-09-05, finding #39, JumpSim test_jump_trial_calibration, #32
   protocol).** Funded jumper: 395-552 across 40 rotating-seed
   attempts on the 0xBA trial track (40/40 at bar 600; 550 would
   falsely clip 2). Movement-only promoted pet: flat 1000 x40 —
   jump-required geometry is PHYSICALLY ungrindable (no luck tail, a
   wall: a non-jumper cannot finish, ever). Gap width 448 — the
   widest certification margin measured. Bar 600 shipped to the W3
   registration. Composes with the capability-gating ruling: the
   Trial IS the capability proof.

   **TEAM CREDIT TEACHES ROLES (2026-09-05, finding #41, FarmSim — the
   cooperative-credit gating experiment).** Race-scoped event-reward
   hook shipped (RaceCfg.crateReward + crateRewardTeam; kind-agnostic
   seam in applyQUpdates via per-step histCrate / per-tick
   smashPerTick; crateReward=0 allocates nothing = byte-exact legacy;
   deathmatch hit-rewards reuse the identical shape). Experiment
   (11x10 twin-lane crate field, 2 co-trained tabular pets, 800
   races/arm, 2 seed replications): TEAM credit converged to PERFECT
   lane-splitting in both reps — each pet owns a lane, 5/5 crates
   each, 100% field productivity, zero free-riding. INDIVIDUAL credit
   was the fragile arm (rep 0: pile-up, both pets one lane, half the
   field unharvested). MECHANISM: team credit internalizes the
   partner's externality — following through a cleared lane generates
   no smash events, so the pet's own credit stream is maximized by
   working the other lane; role-splitting is REWARD-ALIGNED, not
   fought for. Content law echoed a third time: v1 open-center field
   got 0 smashes (optional side-work loses to racing reward) — crops,
   like crates and hurdles, must sit ON the route. VERDICT: build
   co-op farming on TEAM credit.

   Economics note if the budget direction wins: NN training cost becomes
   ~3.5x races x ~2.6x gas/race over tabular's reference — mainnet training
   economics (what the tutor sells, how training amortizes over daily play)
   need their own design pass before NN pets reach paid venues; this
   composes with the already-open per-kind tutor-alpha item.
3. **Capability gap** — PENDING, the decisive one: a track whose optimal
   play REQUIRES senses tabular cannot afford. Key subtlety: on identical
   inputs, a full table is per-state MORE expressive than a 1.2K-param net —
   the NN's edge is generalization speed and RICHER INPUTS. So the gap
   experiment is a speed-textured track (raw tile-speed nibbles matter;
   tabular collapses them to Boost/Normal and provably cannot distinguish)
   where MLP+nnExtInputs converges and tabular ceilings — plus a realm
   world-channel track for the same demonstration in the realms layer. This
   is also the doorway to the harder-tracks/tasks pipeline: author content
   that exploits senses only NNs can carry.

## Open items carried forward

- Dud definition for NN kinds at sub-reference budgets conflates
  "still learning" with "failed seed" — the 560 sweep is the honest gate.
- alphaPpm for NN kinds is currently set by the CALLER (PocketGP tutor
  upgrade values are tabular-tuned); production wiring should map upgrade
  tiers to a per-kind alpha table before NN brains reach venues.
- demo/engine.js JS twin does not yet mirror NN brains (UI heatmaps can use
  `nnQRow`/`getNNBrain` directly meanwhile).
