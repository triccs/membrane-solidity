# Gas optimization for mainnet training (lane gas-opt, 2026-10-04)

Owner decision 2026-10-04: the game runs on Ethereum MAINNET (the Membrane
chain). Optimistic / off-chain training is rejected. Goal: cut on-chain training
gas per pet per world by >= 30x (stretch 100x) and make every per-call cost fit
a 30M block comfortably. Prices below are at 0.3 gwei, in ETH
(`gas * 0.3e-9`), no ETH price assumed.

## 1. Profile (Phase 1, written before any optimization)

### 1.1 Method

- `test/GasProfileSim.t.sol` (sims profile): the REAL product content
  (WorldBuilder W1-W4, Genesis founder weights from
  `script/data/genesis-stars.json`). `test_product_w1` drives
  WorldCampaign.budFromPet / train / probe; `test_races` drives engine-direct
  races built with the campaign's own cfg builders (CampaignLib.trainCfg /
  trialCfg + the world's ModeSpec and trainMask), i.e. exactly the races
  `train()` and `probe()` run, minus the campaign bookkeeping. Rung = the
  world's 2nd rung (1st when it has one). 8 races per row, means.
- `-vvvv` traces of one race give the call split (track read, brain read,
  rules-module STATICCALL, BrainStore.learn).
- Inside the two STATICCALL / DELEGATECALL frames, scratch-only `gasleft()`
  probes (console2 logs; never committed — applied by a scratch script and
  reverted) split the tick and the TD pass. The probes themselves cost ~1.5-2k
  per log, so the per-section numbers below are the probe DELTAS (clean); the
  frame totals are taken from the uninstrumented runs.

Commands: `FOUNDRY_PROFILE=sims GP_RACES=8 forge test --offline --match-path
test/GasProfileSim.t.sol -vv` (rows), `GP_RACES=1 ... --match-test test_one
-vvvv` with `GP_WORLD` / `GP_KIND` / `GP_CARS` (single-race traces).

### 1.2 Per-race totals (uninstrumented, mean of 8 races, kind/cars/mode)

| world | kind | cars | race | mean ticks | gas / race |
|---|---|---|---|---|---|
| W1 (2nd rung, J3) | 2 (NN) | 1 | train | 95 | **17.76M** |
| W1 | 2 | 1 | eval (Trial cfg) | 100 | 4.44M |
| W1 | 0 (tabular) | 1 | train | 100 | 3.63M |
| W1 | 0 | 1 | eval | 100 | 2.74M |
| W1 | 2 | 4 | train | 100 | 74.05M |
| W1 | 2 | 4 | eval | 100 | 17.17M |
| W2 (2nd rung) | 2 | 1 | train | 99 | 16.51M |
| W2 | 2 | 1 | eval | 100 | 4.35M |
| W3 (jump lesson, mask 0x100) | 3 (promoted) | 1 | train | 40 | 12.45M |
| W3 | 3 | 1 | eval | 13 | 2.07M |
| W4 (shoot lesson, mask 0x0F0) | 3 | 1 | train | 48 | 16.26M |
| W4 | 3 | 1 | eval | 26 | 4.23M |

Product path (W1 rung 0 = TURNS, line ladder): `train(n=1)` 15.5-18.3M per
call; **`train(n=16)` 269.5M** (one tx, 16.8M / race — over any 30-45M
block); a probe that stops at its first race 4.43M.

### 1.3 Where a kind-2 training race goes (W1 J3, a 66-tick finish, solo; trace + probes)

| section | gas | share | per unit |
|---|---|---|---|
| **TD pass (BrainStore.learn -> BrainLearner)** | 9.26M | **71%** | 140k / history step |
| - QBrainLib.trainStepMLP (2 forward passes + W2/W1 updates) | 8.42M | 64% | **127.5k / step** |
| - activeFrom (decode 2 observations / step) | 0.46M | 3.5% | 7.0k / step |
| - rewards, reverse-walk bookkeeping | ~0.2M | 1.5% | ~3k / step |
| - flush (78 brain words, SSTORE) | 0.19M | 1.5% | once / race |
| - image receive (calldatacopy 85.8 KB) | 0.035M | 0.3% | once / race |
| **tick loop (QRulesV1.loop STATICCALL)** | 2.89M | **22%** | 43.8k / tick |
| - chooseAction (cache scan + forwardMLP + toQRow + eps pick) | 1.30M | 10% | 19.7k / tick |
| - raceStateHash (4-dir tile flags) | 0.43M | 3.3% | 6.6k / tick |
| - nnObserve (Tier-A ext word) | 0.43M | 3.3% | 6.5k / tick |
| - writeSnapshot (replay bytes) | 0.08M | 0.6% | 1.2k / tick |
| - movement, collisions, history, per-tick allocations | ~0.4M | 3% | ~6k / tick |
| runner (build: getTrack 43.5k cold / 5.5k warm, getNNBrain 22.6k, loadWords; post: rank, LastRace SSTOREs, RaceReplay LOG, keccak) | ~0.4M | 3% | once / race |

Kind-0 tabular training (W1, 100 ticks): loop 2.86M (choose 10.0k incl. a
qWord STATICCALL, hash 6.6k), TD pass 0.90M (SLOAD/SSTORE per visited row).

### 1.4 Kind 3 (W3 / W4): the plain-Solidity 9-wide kernels

| section | W3 train (53 ticks) | W4 train (61 ticks) |
|---|---|---|
| chooseAction (forwardMLP9 + legalMask9 + toQRow9 + pick) | **102k / tick** | **128k / tick** |
| raceStateHash / nnObserve | 6.2k / 7.6k | 11.3k / 16.2k (crate overlay, cone scan) |
| TD step (trainStepMLP9) | **161k / step** | **163k / step** |

`forwardMLP9` / `forwardMLP10` / `trainStepMLP9` / `trainStepMLP10` are the
"reference kernels, an assembly pass is a later optimization" of
`QBrainLib`: bounds-checked `m[...]` reads, checked arithmetic in the
`_bump16c` helper. And under a train mask (every shipped kind-3 world), a step
whose action is masked out and that has no verb-sense row active is a **no-op
— but both forward passes are still computed**: in W3 (mask 0x100, JUMP only)
nearly every step of a race is such a no-op.

### 1.5 Multi-car (4 kind-2 cars)

Training 74M (tick 189k = 47k / car; TD 124k / step x 400 steps); eval 17.2M.
Multi-car TRAINING is not a product path on the campaign (WorldCampaign
trains solo; PocketGP / GhostPack venues train solo or 2-car). Multi-car EVAL
(tier races, wager settle with up to 8 entrants) costs ~4.3M / car.

### 1.6 Storage, memory, calldata, replay

- Brain words: 78 (kind 2) / 83 (kind 3) / 84 (kind 4) packed int16 words.
  Per race: 1 `getNNBrain` (cold 78 x 2,100 = 164k on the tx's first race,
  ~8k warm afterwards) + 1 `flush` (78 SSTOREs: ~194k on the first race —
  nonzero -> nonzero 2,900 + cold — then 100 / word on later races of the same
  tx, the slots being already dirty). Total < 3% of a race; **batching races
  per tx already amortizes storage**; storage is not the problem.
- Memory image handed to the rules module and the learner: 85.5 KB for a solo
  kind-2 training race (the unpacked int256 model alone is 39.5 KB: 1,236
  params x 32 B), 5.3 KB eval. Copy + expansion ~35k / handoff: < 1%.
- RaceReplay event (pbp 3 B / car / tick + rps) + LastRace: ~25-40k / race:
  < 0.5%.
- Track reads: `getTrack` 43.5k cold, 5.5k warm (per race; < 0.5%).

### 1.7 Reading

The training race is **compute-bound in two Solidity kernels**: the TD
step (64% of a kind-2 race; 127.5k gas for ~2 x 210 MACs + ~160 clamped
weight bumps) and, for kind 3, the 9-wide forward (~90k / call). Per-tick
sensing (hash + observe) is a further ~13k / tick. Storage, memory, calldata
and replay emission together are < 6%. So the byte-exact lever is kernel
code, not the data layout, and the per-race floor after kernels is roughly
(ticks x per-tick sim) + (steps x TD step).

Per pet per world BEFORE (W1, median training races 592 / 272 / 1,136 per
line ladder / ring / balanced, campaign-trials.md §11): at 16.8M / race ->
**~10.0B / 4.6B / 19.1B gas = 3.0 / 1.4 / 5.7 ETH at 0.3 gwei**, plus probes
(~4.4M per probe race).

## 2. Plan (Phase 2: byte-exact)

Ordered by measured share; each must keep DemoParity 8/8 + world maze byte-exact
and the replay hashes identical.

1. Assembly TD-step kernels (`trainStepMLP` / `MLP9` / `MLP10` /
   `_senseRowsOnly`), exact integer semantics (sdiv truncation, SAR, the same
   clamps in the same order). Expected: 127k -> ~20k / step.
2. Assembly 9-/10-wide forward (`forwardMLP9` / `MLP10`, one OUT-generic
   kernel; kind 2 already has one). Expected: ~90k -> ~8k / call.
3. Skip the two forward passes of a masked no-op TD step (kinds 3/4): the
   step's result is discarded, so the outcome is identical. Expected: most of
   the W3/W4 TD pass.
4. Cheaper sensing (raceStateHash / nnObserve tile reads) if the residual
   still warrants it.
5. Re-measure; then decide the per-tx race cap that fits a 30M block.
