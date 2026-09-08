# Neural Brain Spike (Stage 0) — measured 2026-09-03

Can the tabular Q-table evolve into a quantized MLP without blowing the 24M
self-imposed race budget (`test/TrackCeiling.t.sol`)? **Yes — measured.**

Prompted by danielvf's 2026-09-02 demo (neural net trained in the EVM, 200K
gas inference / ~340K gas training step *under Monad's MIP-8 page-warm
storage*). Our model is small enough that vanilla-EVM storage costs don't
bite: a whole brain is 17 contiguous words — smaller than one well-explored
tabular brain, and it fits a single MIP-8 4KB page ~7x over if we ever
deploy there.

## Artifacts

- `src/QBrainNet.sol` — the kernel. 28→16→4 int8 MLP over the engine's exact
  sensor alphabet (4 dirs U/D/L/R × 7 flags Wall/Sticky/Boost/Finish/Normal/
  Opponent/Paint, one-hot). Layer 1 exploits the one-hot structure: no
  matmul, just 4 weight-row sums + bias. Forward + TD(0) backprop in
  pointer-walking assembly; TD semantics mirror `applyQUpdates`
  (`alphaPpm`, `GAMMA_PPM = 900_000`). NOT wired into QRaceEngine.
- `test/NeuralBrainSim.t.sol` — gas report + learning sanity harness.
  `FOUNDRY_PROFILE=sims forge test --match-contract NeuralBrainSim -vv`

## Measured (solc 0.8.26, via_ir, optimizer 200 runs)

| operation                                   | gas       |
|---------------------------------------------|-----------|
| brain mint (`initWeights`, 17 words)        | 103,904   |
| weight load (17 cold SLOADs + unpack)       | 58,843    |
| **forward pass** (avg of 64, varied states) | **10,137**|
| **TD train step** (both forwards + backprop)| **34,080**|
| weight flush (17 cold SSTOREs + pack)       | 134,733   |
| train-race analogue (load + 100 steps + flush) | 3,604,193 |

Projected added race gas if wired into `simulateTick` with the existing
per-state in-race cache (forward only on first visit of a state per car,
same shape as `car.cacheQ`), 4 cars, weight loads included:

| unique states/car | added gas |
|-------------------|-----------|
| 20                | 1.05M     |
| 60                | 2.67M     |
| 100 (= no-cache 400 forwards) | 4.29M |

Against today's measured baselines (~9M cold non-training race, 12.3M
worst-case cold training race, 24M budget): **non-training races land at
~10–13.3M, training races at ~13–16M** — inside budget with headroom, before
counting the tabular Q-write gas the NN path would *remove* (per-state
`qTable` SSTOREs are replaced by the flat 135K flush).

## Learning sanity (int8 TD backprop actually learns)

Synthetic single-step task: reward keyed to the chosen direction's flag
(Finish +1000, Boost +300, Wall −1000, Sticky −300, else 0), random behavior
policy, greedy eval on 500 fresh states:

- before training: 208/500 (41.6%, argmax-tie chance level)
- after 3,000 steps @ alpha 0.1: **382/500 (76.4%)**

The int8 envelope + step clamp (±32/update) did not stall learning; layer-1
gradients survive integer division at reward scale 1000 (they round to zero
at scale 100 — reward calibration is load-bearing, noted below).

## Stage-1 open questions (in rough order of risk)

1. **Q-scale calibration.** Net outputs live in unnormalized "q units"; the
   engine's rewards/clamps assume int8 Q. Reward scaling must keep layer-1
   integer gradient steps ≥1 (measured stall at reward magnitude ~100).
2. **Multi-step credit.** Sanity check is single-step terminal; racing is a
   100-tick episode with the reverse-pass TD walk. Convergence behavior
   under bootstrap + int8 quantization is unmeasured.
3. **Dud-rate / skill-tracking.** The whole learnability apparatus
   (line-spread tracks, equidistant starts, aliasing measurements) was
   calibrated for tabular dynamics and must re-run against the NN brain.
4. **Breeding.** Q-row crossover (`breedBrains`) is meaningless on weights;
   replacement is mutation + hidden-neuron-granularity swaps
   (neuroevolution — arguably a better PocketGP fit).
5. **Brain viewer.** `getBrain` dumps literal per-state Q; the UI needs a
   policy-heatmap rendering (client-side forward pass per cell) instead.
6. Commit-reveal brain freeze carries over unchanged: `brainCommitted`
   freezes 17 words instead of Q-rows.

## Staged plan

- **Stage 0 (this): DONE** — kernel measured, learning demonstrated.
- Stage 1: linear Q head first (`Q(s,a) = W[a]·φ(s)`, 112 params) as the
  cheapest generalizing brain; benchmark against the 65.7% sense-off
  baseline on real tracks.
- Stage 2: this MLP behind a brain-kind flag in `chooseAction`/
  `applyQUpdates`, gated on dud-rate + skill-tracking parity.
- Stage 3 (if Monad/MIP-8): bigger nets — richer inputs (opponent velocity,
  tool/economy state), recurrence, per-opponent adaptation.
