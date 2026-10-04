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
