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

## 3. Phase 2 results: byte-exact changes (shipped)

Every item keeps behavior identical. Evidence for each commit: DemoParity then
`node test/demo-parity.js` — all 8 scenarios byte-exact + world maze 792
byte-exact (fresh dumps every time); the kernels are fuzzed against a FROZEN
copy of the pre-optimization library (`test/ref/QBrainLibRef.sol`, via
`test/QBrainKernelEquiv.t.sol`: forward, chained TD steps, kernel-word upkeep
and flush, for kinds 2 / 3 / 4, 2-3k runs each, plus 20k runs of the in-place
observation decode); and on chain the full product path of one bud
(CampaignPathSim, line 0 seed 1, W1 -> W3: 62 PROBE / RETAIN / LIFE / TRIAL /
DONE lines) is **line-for-line identical** before and after (only the gas
column differs).

| # | change (file) | W1 kind-2 train race | eval race |
|---|---|---|---|
| 0 | baseline f609ae8a | 17.76M | 4.44M |
| 1 | assembly forward for kinds 3/4 + assembly TD weight updates; a masked-out TD step skips its two forward passes (QBrainLib) | 12.88M | 4.44M |
| 2 | **packed-W1 SIMD kernels**: W1 row c IS storage word c, so h = a SIMD sum of sign-biased packed words (even / odd lanes widened to 32 bits); W1 trained with a per-lane saturating SIMD add; `Car.modelW` carries the packed words; next-state columns reused from the previous step (QBrainLib, BrainLearner, QRulesV1, QRaceRunner, QRaceEngine) | 8.48M | 4.36M |
| 3 | chooseAction reuses the tick's own observation (it re-ran raceStateHash + nnObserve for the same car at the same instant); unchecked 4-cell scans; assembly NN cache scan (QRulesV1, QRaceBase) | 6.88M | 2.67M |
| 4 | **spread-W2 output layer** (W2 + 2^15 in 64-bit lanes, 4 actions per multiply, exact bias correction with per-action column sums kept in step by the learner) + learner forward / full-TD update **unrolled** per hidden unit (generated: `scripts/gen-qbrain-unroll.py`), each emitted once | 6.48M | 2.68M |
| 5 | one 10-wide kind-3/4 action body (a kind-3 legal set never has bit 9) — QRulesV1 24,451 -> 22,972 B; skip unarmed event-reward lookups | 6.48M | 2.68M |
| 6 | reuse each tick's scratch memory in the rules loop (no quadratic memory growth) | 6.29M | 2.60M |
| 7 | in-place observation decode into two alternating buffers in the reverse pass | 6.15M | 2.60M |
| 8 | fused 4-cell sense scan for plain NN races (no overlay possible: raceStateHash == stateHash, nnObserve == Tier-A buckets of the same cells) | **5.92M** | **2.36M** |

All rows: GasProfileSim engine-direct means (8 races; the train mean is 95
ticks, eval 100). Kind 3 (W3 / W4, masked head-only training): train 12.45M ->
2.75M / 16.26M -> 4.10M; eval 2.07M -> 0.96M / 4.23M -> 1.99M.

Where a W1 kind-2 training race goes now (66-tick finish, trace): rules loop
1.46M (22k / tick: sense ~5k, choose ~4.5k, movement / history / snapshot
~12k), TD pass 2.43M (36k / step: two forwards ~5.4k each, update ~10.6k,
step glue ~7k, decode + reward ~4k), runner + handoffs 0.53M (image 88.5 KB
copied to the module and back and to the learner; build / post / LastRace /
RaceReplay). Per-race fit (W1 kind 2, solo): **train ~= 1.10M + 50.3k x
ticks** (was 1.30M + 172k x ticks), **eval ~= 0.30M + 20.6k x ticks** (was
0.33M + 41k x ticks).

Sizes (runtime bytes, `forge build --sizes`; EIP-170 = 24,576): QRulesV1
23,806 (was 24,086), BrainLearner 19,738 (was 10,974), BrainStore 23,335 (was
23,510), QRaceRunner 19,890, QRaceEngine 11,250, TDLearner 11,920, QRaceCkpt
4,368, QRulesV1Duel 4,247. (The first unrolled draft inlined the unrolled
kernels at five call sites and made BrainLearner 58 KB — caught by the size
check; every unrolled kernel now has exactly one call site.)

Not done (measured too small or blocked):
- dropping the unpacked `Car.model` (40 KB of the image) from v1 races: ~100k /
  race (~1.7%); it is the documented image ABI for third-party modules.
- NN caches out of the training image: ~40k / race.
- a kind-3/4 forward memo inside a race (W3 / W4 choose is ~31-40k / tick):
  those worlds are a small share of a pet's gas (W3 median 80-128 races at
  ~2.8M); QRulesV1 has ~770 B left.
- the fused scan for carry / plot races (W5 / W6 run ~27k / tick): needs
  QRulesV1 bytes.

## 4. Phase 3: behavior-changing levers (explored, none shipped)

Exploration (declared, CALIBRATION seeds 0-9 per Genesis line = 30 buds,
the byte-exact JS engine twin through the real gated W1 campaign — scratch
`gasopt/` = the w26 harness with env hooks; one variable at a time; gas per
pet from the race / tick totals under the §3 per-race fit):

| variant | cert l / r / b | median races l / r / b | median gas / pet l / r / b |
|---|---|---|---|
| **baseline (shipped protocol)** | 10 / 10 / 10 | 560 / 248 / 816 | 3.1B / 1.4B / 4.7B |
| training tick cap 60 | 10 / 10 / 10 | 880 / 280 / 1,608 | worse on l / b |
| training tick cap 80 | 9 / 10 / 10 | 784 / 264 / 1,168 | worse |
| Monte-Carlo target (lambda 1, no bootstrap forward) | 10 / 10 / 9 | 1,376 / 600 / 3,424 | 2-4x worse |
| lambda-return 0.5 | 10 / 10 / 10 | 832 / 232 / 976 | worse on l / b |
| NN alpha x2 (12,500 / 6,250 after graduation) | 10 / 10 / 10 | 2,536 / 936 / 3,256 | 3-5x worse |
| NN alpha x0.72 (4,500 / 2,250) | 10 / 10 / 9 | 504 / 224 / 768 | ~0.9x (noise-level) |
| eps cooling x2.5 faster | 10 / 9 / 10 | 544 / 272 / 1,816 | worse on b |
| eps floor 10% | 10 / 10 / 10 | 456 / 336 / 1,248 | mixed / worse |
| eps floor 25% | 10 / 10 / 10 | 608 / 288 / 2,304 | worse |

Reading: the shipped protocol sits at (or very near) a local optimum of the
cheap knobs — shorter training races, Monte-Carlo / lambda targets, faster
cooling and a bigger step all cost MORE races than they save per race. Only
alpha x0.72 is not worse, and it is inside seed noise at n = 10 (and lost a
balanced bud). No candidate earned a held-out pre-registration, so nothing
behavioral ships and the twins / demo engine are untouched (byte-exact
optimizations need no mirror change). The alpha / eps / tick knobs live in
CampaignLib.trainCfg (outside this lane's files): flagged for the campaign
workflow, with the prediction that alpha x0.72 is at best a ~10% lever.

Training is 96-98% of a pet's per-world gas (probes and Trials are the rest),
and the race count, not the per-race cost, is what the cheap knobs could not
move.

### 4.1 Phase 3, round 2: k-step stride TD, a frozen target, the gate (2026-10-04, exploration, none shipped)

Same twin and harness as §4 (scratch `gasopt/`; engine copy with env hooks,
default path checked line-identical to the shipped engine on 30 buds), now
CALIBRATION seeds 0-59 per line (180 buds), plus seeds 60-179 for the two
closest candidates. New hooks (kind 2, training races only):

- `STRIDE=k`: the reverse pass trains only steps i = phase (mod k), phase =
  `cfg.seed % k` (alternates race to race), with the k-step target
  `sum_{t<k} g^t r_{i+t} + g^k maxQ(s_{i+k})` — no reward is dropped, and
  the bootstrap state is the previous trained step's own state, so a chain
  version needs one decode and two forwards per k steps. TD cost per tick
  ~3k + 33k / k (vs 36k); `NSTEP` sets the horizon separately.
- `STRIDE_POST`: the stride used once a rung graduated (alpha 3,125).
- `FROZEN=1`: bootstrap from the race-start weights (a target network; on
  chain it would be the max of the forward chooseAction already ran).
- `PMULT`: the probe multiple (a gate constant; campaign lane, tested only to
  understand the interaction).

Gas per pet below uses the §3 fit with the TD term scaled by 1 / stride
(train = 1.10M + ticks x (17.3k + 33k / k); eval = 0.30M + 20.6k x ticks).

| variant (seeds 0-59) | cert l / r / b of 60 | median races l / r / b | median gas / pet l / r / b |
|---|---|---|---|
| **shipped (TD(0), every step)** | 60 / 60 / 60 | 616 / 272 / 1,144 | 3.36B / 1.50B / 6.54B |
| stride 2, 2-step (every race) | 56 / 57 / 59 | 328 / 192 / 544 | 1.28B / 0.74B / 2.26B |
| stride 2, 1-step (pure subsample) [n=10] | 10 / 10 / 8 | 1,184 / 328 / 504 | worse on l |
| stride 2, 3-step | 57 / 60 / 56 | 440 / 160 / 456 | 1.90B / 0.62B / 1.83B |
| stride 3, 3-step | 54 / 58 / 49 | 568 / 184 / 400 | 2.17B / 0.65B / 1.47B |
| 2-step on every step (no stride) [n=10] | 10 / 10 / 9 | 416 / 192 / 1,416 | worse on b |
| stride 2 + alpha after graduation 2,250 | 57 / 60 / 54 | 296 / 144 / 400 | |
| stride 2 + alpha after graduation 4,500 | 57 / 56 / 56 | 376 / 288 / 664 | |
| stride 2 + alpha after graduation 6,250 | 60 / 60 / 54 | 360 / 256 / 800 | |
| stride 2 + youth alpha 4,500 | 56 / 59 / 52 | 304 / 208 / 544 | |
| **stride 2 before the first graduation only** | 60 / 59 / 58 | 504 / 248 / 632 | 2.75B / 1.23B / 3.26B |
| same, seeds 60-179 (shipped: 119 / 120 / 115) | 119 / 120 / 115 of 120 | 528 / 256 / 640 (shipped 560 / 272 / 1,136) | |
| stride 3 / 4 before the first graduation only | 56 / 60 / 59; 59 / 60 / 57 | 576 / 240 / 624; 592 / 256 / 432 | |
| frozen target (race-start weights), alpha x1 / x2 | **0 / 0 / 0** (both) | 6,400+ (every life used) | |
| shipped learner, probe 1.4x | 47 / 57 / 32 | 4,320 / 2,024 / 7,600 | 6-7x worse |
| stride 2, probe 1.45x / 1.4x / 1.3x | 59/56/54; 59/60/58; 59/60/58 | 336/208/544; 936/1,104/1,632; 976/1,112/1,776 | |

What the runs show (one mechanism for all of them):

1. **Where the races go.** Under the shipped learner 15 / 28 / 43% of a
   bud's training races are spent before its FIRST rung graduates (TURNS);
   the rest run after it at alpha 3,125 with 1-in-4 rehearsal. A 2-step,
   stride-2 learner graduates that first rung in ~10x fewer races (balanced:
   ~490 -> ~40), which is the whole of the "stride 2 before the first
   graduation" gain (L2 1,144 -> 632 races; L0 / L1 within noise).
2. **Why no stride variant keeps certification.** Every failure of every
   stride arm is the same event: the bud graduates all three rungs (probe
   1.5x, 6 + 8 draws) and then fails the pooled Trial (1.3x, 7 of 8) on all
   five attempts — e.g. ladder seed 36 graduates GOO 16 races after J3 and
   scores meanX10 460-613 on its Trials. A learner that reaches 1.5x faster
   reaches it with less polish, and a graduated rung cannot be trained
   again, so the bud is stuck. With the probe at 1.4x the stride learner
   certifies 59 / 60 / 58 — but needs MORE races than shipped on ladder and
   ring; the shipped learner at 1.4x collapses. The 1.5x probe is tuned to
   the TD(0) learner's convergence profile.
3. **The reverse sweep is the credit-propagation mechanism.** Bootstrapping
   from race-start weights (a frozen target, which would also have saved the
   next-state forward on chain) certifies 0 of 180: inside one race the
   reverse walk carries the finish reward back through every step; with a
   frozen target it moves one step per race.

Decision: nothing behavioral ships. The closest candidate (stride 2 before
the first graduation: gas / pet 1.2x / 1.2x / 2.0x lower) loses 3 buds at
seeds 0-59 and ties at 60-179; it does not meet "certification per line no
worse" on the calibration population, so it was not pre-registered for a
held-out run. Owner / campaign-lane flag: a stride learner plus a stricter
graduation is the only route the twin shows to fewer races without a
certification loss, and on these numbers it is not cheaper.

## 5. Phase 4: measured costs (2026-10-04, branch lane/gas-opt)

Before = f609ae8a (the integration base), after = 0f4f5490 (the last code
commit; later commits are docs). Every behavior is byte-exact (§3), so the
race counts per pet are the shipped ones. ETH at 0.3 gwei (`gas x 0.3e-9`).

### 5.1 Per call

| call | before gas | after gas | x | after ETH |
|---|---|---|---|---|
| W1 kind-2 training race (engine-direct mean, 95 ticks) | 17.76M | 5.92M | 3.00 | 0.00178 |
| W1 `train(n=1)` (product call, 4 calls) | 15.5-18.3M | 5.49-6.37M | 2.9 | 0.0016-0.0019 |
| W1 `train(n=16)` | 269.5M | 91.3M (5.70M / race) | 2.95 | 0.0274 |
| W2 / W5 / W6 training race | 16.51 / 18.95 / 18.01M | 5.67 / 7.02 / 6.78M | 2.9 / 2.7 / 2.7 | |
| W3 / W4 kind-3 training race (head-only) | 12.45 / 16.26M | 2.75 / 4.10M | 4.5 / 4.0 | |
| W1 eval race (Trial cfg, 100 ticks) | 4.44M | 2.36M | 1.88 | 0.00071 |
| W2 / W3 / W4 / W5 / W6 eval race | 4.35 / 2.07 / 4.23 / 4.92 / 4.64M | 2.31 / 0.96 / 1.99 / 2.95 / 2.85M | 1.6-2.2 | |
| probe, stops at its first race | 4.43M | 2.42M | 1.83 | 0.00073 |
| W1 probe, mean / max (CampaignPathSim ladder seed 1) | 5.80 / 22.12M | 3.32 / 13.73M | 1.75 / 1.61 | max 0.0041 |
| W3 probe, mean / max | 7.86 / 16.26M | 3.29 / 7.31M | 2.39 / 2.22 | |
| W5 probe, mean / max (same path, 413 probes) | — | 2.49 / 18.94M | | max 0.0057 |
| W1 pooled Trial | 21.28M | 12.67M | 1.68 | 0.0038 |
| W3 Trial (max) / W5 Trial | 22.31M / — | 9.76M / 12.47M | 2.28 | |
| retain() (W3) | 11.44M | 4.77M | 2.40 | |
| settleDailyWager (NN head-to-head, 7x7) | 5.09M | 2.83M | 1.80 | 0.00085 |
| commitDailyWager (NN clone + maze roll; no race) | 4.35M | 4.35M | 1.00 | 0.0013 |
| solo daily claim, maze rolled / DNF worst / delivery | 0.50 / 2.99 / 0.75M | 0.36 / 1.99 / 0.58M | 1.4 / 1.5 / 1.3 | DNF 0.00060 |
| solo daily claim, first of day (incl. the maze roll) | 3.26M | 3.12M | 1.04 | 0.00094 |
| NN 8-car one-shot race (venue 0) | 34.66M | 17.03M | 2.04 | 0.0051 |
| NN 1v1 match race / 8-entrant bracket settleMatch (max) | 5.00 / 5.28M | 2.81 / 3.24M | 1.8 / 1.6 | |
| PAIRMERGE 8-dud race (preset 60) | 12.87M | 8.08M | 1.59 | |
| 4 kind-2 cars, training / eval race | 74.05 / 17.17M | 24.33 / 8.98M | 3.0 / 1.9 | |

The maze roll (WorldLoops / DailySpecs, not this lane's files) and the
wager commit are not on the race path and did not move.

**Training races per tx in a 30M block.** A W1 training race is at most
1.10M + 99 x 50.3k = 6.1M (a 99-tick DNF): `train(n <= 4)` stays <= ~25M
on W1-W4 (W3 / W4 head-only ~2.8-4.1M: n <= 6); W5 / W6 races (~7.0M,
100 ticks) fit n <= 3 (~21M), n = 4 is ~28M. Before: n = 1 (17.8M), n = 2
did not fit. Every probe, Trial, retain, settle and claim measured above is
<= 19M (before: up to 29.3M on W5 probes, §25.4).

### 5.2 Per pet per world

W1 (the twin's race and tick totals for the shipped protocol, seeds 0-179
per line, under the before / after per-race fits; certification 179 / 180 /
175, median 592 / 272 / 1,136 training races):

| line | before: median gas / ETH (mean ETH) | after: median gas / ETH (mean ETH) | x |
|---|---|---|---|
| ladder | 9.46B / 2.84 (3.61) | 3.26B / 0.98 (1.24) | 2.9 |
| ring | 4.28B / 1.28 (1.39) | 1.48B / 0.44 (0.49) | 2.9 |
| balanced | 18.81B / 5.64 (7.19) | 6.43B / 1.93 (2.44) | 2.9 |

Training is 95-97% of it after (97-98% before); probes and Trials the rest.
Other worlds, median training races (campaign-trials.md) x the per-race
cost: W5 (shipped pick, certified buds 2,480 / 1,488 / 2,096) ~17B / 10B /
15B = 5.2 / 3.1 / 4.4 ETH (before ~47B / 28B / 40B = 14.1 / 8.5 / 11.9 ETH);
W6 (2,672 / 1,200 / 4,176) ~18B / 8B / 28B = 5.4 / 2.4 / 8.5 ETH (before
~14.4 / 6.5 / 22.6 ETH); W3 (80-128 head-only races) ~0.2-0.35B = 0.07-0.11
ETH.

**Against the goal: ~2.9x per pet per world, not the >= 30x asked.** Every
per-call cost now fits a 30M block with room; the per-pet training bill does
not shrink 30x because it is (races) x (cost per race), the per-race cost
fell 3x and the race count is set by the curriculum gate, which the learner
levers above could not move without a certification loss.

### 5.3 Re-measured after the merge into lane/rulings-1004 (2026-10-04)

The gas-opt lane (bc4b7333) merged into the integrated tree as 1e9195cf on
top of d1c133b5 (ghosts-dailies + w4-trial-gas-v2: W5 3 rungs, re-picked
daily ghosts, solo-daily targets). Same harnesses on both trees
(`FOUNDRY_PROFILE=sims`, `GP_RACES=8`): GasProfileSim (engine-direct, 8
races per row), CallGasSim (the REAL stack, certified NN buds, every player
call; 8 days of dailies per world) and the CampaignPathSim W1 / W3 product
path (ladder seed 1; its outcome lines are identical on both trees, gas
aside — 442 lines, 132 W1 + 281 W3 probes).

| call | before merge (d1c133b5) | after merge (1e9195cf) | x |
|---|---|---|---|
| W1 kind-2 training race (mean, 95 ticks) | 16.01M | 5.76M | 2.78 |
| W2 / W5 / W6 training race | 14.78 / 17.14 / 16.27M | 5.52 / 6.84 / 6.62M | 2.7 / 2.5 / 2.5 |
| W3 / W4 kind-3 training race (head-only) | 5.38 / 7.74M | 2.62 / 3.93M | 2.1 / 2.0 |
| W1 tabular training race | 3.56M | 2.58M | 1.38 |
| W1 4-car kind-2 training / eval race | 67.15 / 16.62M | 23.89 / 8.54M | 2.8 / 1.9 |
| W1 eval race (100 ticks) | 4.22M | 2.20M | 1.91 |
| W2 / W3 / W4 / W5 / W6 eval race | 4.13 / 1.09 / 2.62 / 4.72 / 4.46M | 2.16 / 0.83 / 1.83 / 2.77 / 2.70M | 1.3-1.9 |
| `train(1)` max, W1 kind 2 / W4 kind 3 | 16.36 / 5.02M | 5.91 / 2.63M | 2.8 / 1.9 |
| `train(16)` W1 / W4 | 235.2 / 44.1M | 85.2 / 23.8M | 2.8 / 1.9 |
| probe max per call (CallGasSim) W1 / W2 / W3 / W4 / W5 / W6 | 18.6 / 16.0 / 5.9 / 11.1 / 19.9 / 11.7M | 11.4 / 10.4 / 4.8 / 8.2 / 13.3 / 7.7M | 1.2-1.6 |
| probe mean / max, CampaignPathSim W1 (132) / W3 (281) | 5.71 / 18.85M, 3.42 / 8.45M | 3.16 / 11.34M, 2.45 / 6.30M | 1.7 / 1.4 |
| Trial max (CallGasSim) W1 / W2 / W3 / W4 / W5 / W6 | 18.5 / 17.1 / 9.8 / 15.1 / 15.2 / 18.0M | 10.7 / 10.4 / 7.4 / 10.8 / 10.2 / 11.6M | 1.3-1.7 |
| Trial max, CampaignPathSim W1 / W3 | 17.17 / 12.02M | 10.12 / 8.88M | 1.7 / 1.4 |
| retain max W2-W6 | 10.3 / 5.8 / 6.1 / 11.2 / 10.7M | 6.3 / 4.2 / 4.4 / 6.7 / 6.4M | 1.4-1.7 |
| claimDaily max (W1-W6, 8 days) | 2.5 / 4.0 / 1.6 / 3.0 / 3.4 / 2.7M | 1.4 / 2.9 / 1.2 / 2.1 / 2.2 / 1.7M | 1.3-1.8 |
| settleDailyWager max (the day's maze, pre-ruling) | 6.0 / 6.0 / 3.1 / 6.1 / 6.9 / 5.4M | 3.8 / 3.6 / 2.3 / 4.2 / 4.5 / 3.5M | 1.5-1.6 |
| rollDaily / commitDailyWager max | 5.2 / 3.3M | 5.2 / 3.3M | 1.0 (off the race path) |

The merge is byte-exact on the product path (CampaignPathSim outcome lines
identical), so these are pure cost changes. Every player call now fits
under ~13.3M (the W5 probe); the per-call budget (24M) has >= 10M headroom
on every world.

**After the 2026-10-04 rulings (this lane's final tree, the wager track drawn
at settle):** `settleDailyWager` max W1-W6
6.85 / 7.26 / 3.98 / 5.39 / 8.20 / 5.12M (mean 5.29 / 6.20 / 2.97 / 4.42 /
6.89 / 4.69M): the race plus the settle-time family draw (WorldFamilyGen +
addTrack, ~1.5-3.7M over the pre-ruling settle on the day's maze).
`commitDailyWager` max 3.25M (W1; no track work at commit). Probe, Trial,
retain, claim and train rows are unchanged (identical CallGasSim lines).
Every player call stays under ~13.3M.

## 6. What a further 10x would take (not done here)

1. **Per race, ~3x more (a new rules version + a fused learner).** A
   66-tick W1 training race is now 4.42M: rules loop 1.46M (22k / tick:
   sense ~5k, choose ~4.5k, movement / history / snapshot ~12k), TD pass
   2.43M (36.8k / step), runner + handoffs 0.53M. A solo-NN assembly fast
   path for the tick (~6k / tick) and one fused assembly TD step (decode +
   2 forwards + update, ~12-15k) would bring it to ~1.5M. QRulesV1 has
   ~770 B left and is pinned per world, so the tick fast path means a
   QRulesV2 for new worlds (existing brains stay on v1); the learner has
   ~4.8 KB. Dropping the unpacked `Car.model` from the image (~100k / race)
   needs an image-ABI version bump for third-party modules.
2. **Per pet, ~3-5x fewer races (game design, campaign lane).** 85-95% of
   W1 training is post-first-graduation polishing at alpha 3,125 with
   rehearsal; the race count is a property of the gate (probe 1.5x over
   6 + 8 draws, pooled Trial 1.3x 7 of 8, rung count) more than of the
   learner. Levers the twin can test but this lane must not ship: fewer /
   shorter rungs, smaller probe pools, a stride learner with a stricter
   graduation (§4.1), shorter tracks (cost is ~linear in ticks).
3. Together (1) and (2) are ~10-15x on top of today's ~3x, i.e. ~30-45x vs
   the baseline; 100x would additionally need training races that are
   much shorter than eval races (e.g. sub-track lessons of 20-30 ticks).
