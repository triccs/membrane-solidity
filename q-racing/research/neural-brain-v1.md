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

## Open items carried forward

- Dud definition for NN kinds at sub-reference budgets conflates
  "still learning" with "failed seed" — the 560 sweep is the honest gate.
- alphaPpm for NN kinds is currently set by the CALLER (PocketGP tutor
  upgrade values are tabular-tuned); production wiring should map upgrade
  tiers to a per-kind alpha table before NN brains reach venues.
- demo/engine.js JS twin does not yet mirror NN brains (UI heatmaps can use
  `nnQRow`/`getNNBrain` directly meanwhile).
